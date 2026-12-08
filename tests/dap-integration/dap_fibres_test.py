#!/usr/bin/env python3
#
# pdr-dap fibre sessions: three Blaise programs built with OPDF, driven over
# the Debug Adapter Protocol.  Each scenario launches its own adapter.
#
#   parked   dap_parked_fibre: the call stack of a parked fibre and a
#            fibre-local variable (threadvar) read from its frames.
#   http     dap_http_fibres: eight parked fibres against a thread cap of five;
#            the threads list, pdrFibres, and the stack of a listed fibre.
#   foreign  dap_foreign_thread: a stop on a raw pthread (a root context the
#            runtime attached to a thread Blaise did not start) and a stop in
#            a TThread; each shows the fibre the runtime's table lists for that
#            thread, with its own threadvar slot.
#
# Usage: dap_fibres_test.py <pdr-dap> <workdir> <programs-dir>
#   <workdir> holds the built programs (named like their sources, without the
#   extension); <programs-dir> holds the sources.
# Exit code 0 when every check passes.
#
# Copyright (c) 2026 Graeme Geldenhuys
# SPDX-License-Identifier: BSD-3-Clause

import json
import os
import queue
import re
import subprocess
import sys
import threading

adapter, workdir, progdir = sys.argv[1], sys.argv[2], sys.argv[3]

# Start of the OS-thread id range; fibre ids are below it.
OS_THREAD_BASE = 1073741824

failures = 0
checks = 0


def check(cond, what):
    global failures, checks
    checks += 1
    if not cond:
        failures += 1
        print("FAIL:", what)


class Dap:
    def __init__(self):
        self.proc = subprocess.Popen([adapter], stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.messages = queue.Queue()
        self.stderr_lines = []
        self.seq = 0
        threading.Thread(target=self._reader, daemon=True).start()
        threading.Thread(target=self._drain, daemon=True).start()

    def _reader(self):
        out = self.proc.stdout
        while True:
            length = None
            while True:
                line = out.readline()
                if not line:
                    self.messages.put(None)
                    return
                line = line.strip()
                if not line:
                    break
                if line.lower().startswith(b"content-length:"):
                    length = int(line.split(b":")[1])
            self.messages.put(json.loads(out.read(length)))

    def _drain(self):
        for line in self.proc.stderr:
            self.stderr_lines.append(line.decode(errors="replace").rstrip())

    def send(self, command, arguments=None):
        self.seq += 1
        msg = {"seq": self.seq, "type": "request", "command": command}
        if arguments is not None:
            msg["arguments"] = arguments
        body = json.dumps(msg).encode()
        self.proc.stdin.write(b"Content-Length: %d\r\n\r\n" % len(body) + body)
        self.proc.stdin.flush()

    def expect(self, kind, name, timeout=30):
        """The next response or event named NAME (others are skipped)."""
        key = "command" if kind == "response" else "event"
        while True:
            try:
                m = self.messages.get(timeout=timeout)
            except queue.Empty:
                check(False, "timed out waiting for %s %s" % (kind, name))
                return {}
            if m is None:
                check(False, "adapter closed before %s %s" % (kind, name))
                return {}
            if m.get("type") == kind and m.get(key) == name:
                return m

    def call(self, command, arguments=None):
        self.send(command, arguments)
        return self.expect("response", command)

    def start(self, program, source, lines, launch_extra=None):
        r = self.call("initialize", {"adapterID": "pdr", "linesStartAt1": True})
        check(r.get("success"), "initialize")
        args = {"program": program}
        if launch_extra:
            args.update(launch_extra)
        r = self.call("launch", args)
        check(r.get("success"), "launch: %s" % r.get("message"))
        self.expect("event", "initialized")
        r = self.call("setBreakpoints", {"source": {"path": source},
                                         "breakpoints": [{"line": n} for n in lines]})
        bps = r.get("body", {}).get("breakpoints", [])
        check(len(bps) == len(lines) and all(b.get("verified") for b in bps),
              "breakpoints at %s verified: %s" % (lines, bps))
        r = self.call("configurationDone")
        check(r.get("success"), "configurationDone")

    def stopped(self):
        e = self.expect("event", "stopped")
        return e.get("body", {})

    def finish(self):
        r = self.call("continue", {"threadId": 1})
        check(r.get("success"), "continue to the end")
        e = self.expect("event", "exited")
        check("exitCode" in e.get("body", {}), "the program exited")
        self.expect("event", "terminated")
        self.call("disconnect")
        try:
            self.proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            check(False, "adapter did not exit after disconnect")

    def threads(self):
        r = self.call("threads")
        check(r.get("success"), "threads")
        return r.get("body", {}).get("threads", [])

    def fibres(self, state=None, offset=None, limit=None):
        a = {}
        if state is not None:
            a["state"] = state
        if offset is not None:
            a["offset"] = offset
        if limit is not None:
            a["limit"] = limit
        r = self.call("pdrFibres", a)
        check(r.get("success"), "pdrFibres %s: %s" % (a, r.get("message")))
        return r.get("body", {})

    def frames(self, tid):
        r = self.call("stackTrace", {"threadId": tid})
        check(r.get("success"), "stackTrace of thread %s: %s" % (tid, r.get("message")))
        return r.get("body", {}).get("stackFrames", [])

    def evaluate(self, expr, frame_id):
        r = self.call("evaluate", {"expression": expr, "frameId": frame_id})
        if not r.get("success"):
            return "<error: %s>" % r.get("message")
        return r.get("body", {}).get("result")


def names(frames):
    return [f.get("name", "").lower() for f in frames]


def in_order(wanted, have):
    """True when WANTED occurs in HAVE as a subsequence."""
    it = iter(have)
    return all(w in it for w in wanted)


def frame_index(frames, wanted):
    for i, n in enumerate(names(frames)):
        if n == wanted:
            return i
    return -1


def fibre_ids(threads):
    """Ids of the entries that are fibres: not an OS thread, not the summary."""
    return [t["id"] for t in threads if 0 < t["id"] < OS_THREAD_BASE]


# ---------------------------------------------------------------- parked fibre

def scenario_parked():
    print("-- parked fibre")
    src = os.path.join(progdir, "dap_parked_fibre.pas")
    d = Dap()
    d.start(os.path.join(workdir, "dap_parked_fibre"), src, [39])
    body = d.stopped()
    check(body.get("reason") == "breakpoint", "stopped at the breakpoint: %s" % body)
    watcher = body.get("threadId")
    check(isinstance(watcher, int) and 0 < watcher < OS_THREAD_BASE,
          "the stop is reported on a fibre id: %s" % watcher)

    running = d.fibres("running")
    check([f["id"] for f in running.get("fibres", [])] == [watcher],
          "Watcher is the one running fibre: %s" % running)
    ready = d.fibres("ready")
    parked = [f["id"] for f in ready.get("fibres", [])]
    check(len(parked) == 1 and parked[0] != watcher,
          "Parker is the one ready fibre: %s" % ready)
    parker = parked[0] if parked else 0
    check(parker in fibre_ids(d.threads()), "the parked fibre is listed as a thread")

    frames = d.frames(parker)
    check(in_order(["inner", "outer", "parker"], names(frames)),
          "the parked fibre's stack holds Inner, Outer, Parker: %s" % names(frames))
    check(names(frames)[-1:] and names(frames)[-1].endswith("fibertrampoline"),
          "the parked fibre's stack ends at the entry trampoline: %s" % names(frames))
    inner = frame_index(frames, "inner")
    if inner >= 0:
        r = d.evaluate("Counter", frames[inner]["id"])
        check(r == "101", "Counter in the parked fibre's Inner frame is 101: %s" % r)
        outer = frame_index(frames, "outer")
        r = d.evaluate("Counter", frames[outer]["id"])
        check(r == "101", "Counter in the parked fibre's Outer frame is 101: %s" % r)
    r = d.evaluate("Counter", 0)
    check(r == "200", "Counter in the running fibre is 200: %s" % r)
    own = d.frames(watcher)
    check(names(own)[:1] == ["watcher"], "the running fibre's own frames: %s" % names(own))
    r = d.evaluate("Counter", own[0]["id"] if own else 0)
    check(r == "200", "Counter is 200 again after reading the parked fibre: %s" % r)
    d.finish()


# ------------------------------------------------------------------ http fibres

def scenario_http():
    print("-- http fibres")
    src = os.path.join(progdir, "dap_http_fibres.pas")
    d = Dap()
    cap = 5
    d.start(os.path.join(workdir, "dap_http_fibres"), src, [26], {"threadCap": cap})
    body = d.stopped()
    check(body.get("reason") == "breakpoint", "stopped at the breakpoint: %s" % body)
    probe = body.get("threadId")
    running = d.fibres("running")
    check([f["id"] for f in running.get("fibres", [])] == [probe],
          "Probe is the one running fibre: %s" % running)

    threads = d.threads()
    listed = [t for t in threads if 0 < t["id"] < OS_THREAD_BASE and t["id"] != probe]
    check(len(listed) == cap, "%d parked fibres are listed, got %d: %s" % (cap, len(listed), threads))
    check(any(t["id"] == probe for t in threads), "the running fibre is listed")
    last = threads[-1] if threads else {}
    check(last.get("id") == 0 and "pdrFibres" in last.get("name", ""),
          "the last entry summarises the fibres left out and names pdrFibres: %s" % last)

    sleeping = d.fibres("sleeping", limit=1000)
    check(sleeping.get("total") == 8 and len(sleeping.get("fibres", [])) == 8,
          "eight fibres sleep: %s" % sleeping)
    page = d.fibres("sleeping", offset=6, limit=5)
    check(page.get("total") == 8 and len(page.get("fibres", [])) == 2,
          "the last page of sleeping fibres has two: %s" % page)
    default_page = d.fibres("sleeping")
    check(default_page.get("limit") == cap and len(default_page.get("fibres", [])) == cap,
          "the default page size is the thread cap: %s" % default_page)

    sleeping_ids = {f["id"] for f in sleeping.get("fibres", [])}
    pick = [t["id"] for t in listed if t["id"] in sleeping_ids]
    check(len(pick) >= 1, "a sleeping fibre is among the listed ones: %s" % listed)
    values = []
    for tid in pick:
        frames = d.frames(tid)
        check(in_order(["connection"], names(frames)) and
              names(frames)[-1].endswith("fibertrampoline"),
              "the sleeping fibre %d has Connection and the trampoline on its stack: %s"
              % (tid, names(frames)))
        conn = frame_index(frames, "connection")
        if conn >= 0:
            v = d.evaluate("ConnId", frames[conn]["id"])
            values.append(v)
            check(v.isdigit() and 1 <= int(v) <= 8, "ConnId of fibre %d is 1..8: %s" % (tid, v))
    check(len(set(values)) == len(values),
          "each parked fibre has its own ConnId slot: %s" % values)
    d.finish()


# --------------------------------------------------------------- foreign thread

def scenario_foreign():
    print("-- foreign thread")
    src = os.path.join(progdir, "dap_foreign_thread.pas")
    d = Dap()
    d.start(os.path.join(workdir, "dap_foreign_thread"), src, [59, 66])

    # A raw pthread: a root context the runtime attached on first use.
    body = d.stopped()
    check(body.get("reason") == "breakpoint", "stopped at the first breakpoint: %s" % body)
    tid1 = body.get("threadId")
    check(isinstance(tid1, int) and 0 < tid1 < OS_THREAD_BASE,
          "the stop on the pthread is reported on a fibre id: %s" % tid1)
    check(d.evaluate("ForeignId", 0) == str(tid1),
          "the stop's thread is the fibre the table lists for the pthread: %s vs %s"
          % (d.evaluate("ForeignId", 0), tid1))
    check(d.evaluate("ForeignFlags", 0) == "1", "the pthread's fibre is a root context (flags 1)")
    check(d.evaluate("Counter", 0) == "41", "Counter on the pthread is 41, its own slot")
    main_id = d.evaluate("MainId", 0)
    check(main_id.isdigit() and int(main_id) != tid1 and d.evaluate("MainFlags", 0) == "1",
          "the main thread has a root context of its own: %s" % main_id)
    ids = fibre_ids(d.threads())
    check(tid1 in ids and int(main_id) in ids,
          "the pthread's fibre and the main thread's fibre are listed: %s" % ids)
    frames = d.frames(tid1)
    check(names(frames)[:1] == ["foreignbody"], "the pthread's stack starts in the Blaise callback: %s"
          % names(frames))
    check(d.frames(int(main_id)) == [],
          "the main thread's fibre runs on another OS thread: no frames to show")

    # A TThread: its own thread, started by Blaise.
    r = d.call("continue", {"threadId": tid1})
    check(r.get("success"), "continue to the TThread")
    body = d.stopped()
    check(body.get("reason") == "breakpoint", "stopped at the second breakpoint: %s" % body)
    tid2 = body.get("threadId")
    check(isinstance(tid2, int) and 0 < tid2 < OS_THREAD_BASE and tid2 != tid1,
          "the stop in the TThread is reported on its own fibre id: %s" % tid2)
    check(d.evaluate("WorkerId", 0) == str(tid2),
          "the stop's thread is the fibre the table lists for the TThread: %s vs %s"
          % (d.evaluate("WorkerId", 0), tid2))
    check(d.evaluate("WorkerFlags", 0) == "1", "the TThread's fibre is a root context (flags 1)")
    check(d.evaluate("Counter", 0) == "42", "Counter in the TThread is 42, its own slot")
    ids = fibre_ids(d.threads())
    check(tid2 in ids and tid1 not in ids,
          "the pthread's fibre was removed when its thread ended: %s" % ids)
    frames = d.frames(tid2)
    check(any(n.endswith("execute") for n in names(frames)[:2]),
          "the TThread's stack starts in Execute: %s" % names(frames))
    d.finish()


for scenario in (scenario_parked, scenario_http, scenario_foreign):
    scenario()

print("%d/%d checks passed" % (checks - failures, checks))
sys.exit(1 if failures else 0)
