{ pdr-dap fibre test: a parked fibre's call stack and its threadvar.

  Parker stores 100 in the fibre-local Counter, adds 1 in Inner and parks there
  (FiberYield).  Watcher runs on the same worker, stores 200 and stops at the
  breakpoint on 'Probe := Counter'.  The adapter must show Parker's stack
  (Inner, Outer, Parker, ...) and read Counter as 101 in Parker's frames and
  200 in Watcher's. }
program dap_parked_fibre;

uses Async.Fibers;

threadvar
  Counter: Int = 0;

var
  Probe: Int;

procedure Inner;
begin
  Counter := Counter + 1;
  FiberYield();
  Counter := Counter + 1;
end;

procedure Outer;
begin
  Counter := 100;
  Inner();
end;

procedure Parker(Arg: Pointer);
begin
  Outer();
end;

procedure Watcher(Arg: Pointer);
begin
  Counter := 200;
  Probe := Counter;
end;

begin
  SpawnFiber(@Parker, nil);
  SpawnFiber(@Watcher, nil);
  RunScheduler();
end.
