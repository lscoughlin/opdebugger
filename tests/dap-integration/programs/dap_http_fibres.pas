{ pdr-dap fibre test: more parked fibres than the thread cap.

  Eight Connection fibres park in FiberSleep, each with its own fibre-local
  ConnId, as the connections of an HTTP server wait for their clients.  Probe
  runs after all of them have parked and stops at the breakpoint on
  'Reached := 1'.  The sleeps outlast the test session. }
program dap_http_fibres;

uses Async.Fibers;

threadvar
  ConnId: Int = 0;

var
  Reached: Int;

procedure Connection(Arg: Pointer);
begin
  ConnId := Int(Arg);
  FiberSleep(400);
  ConnId := ConnId + 1000;
end;

procedure Probe(Arg: Pointer);
begin
  Reached := 1;
end;

var
  Index: Int;
begin
  for Index := 1 to 8 do
    SpawnFiber(@Connection, Pointer(Index));
  SpawnFiber(@Probe, nil);
  RunScheduler();
end.
