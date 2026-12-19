program test_48_fibre_threadvars;

{ A fibre-local threadvar shows each fibre its own value.  Two fibres share one
  worker; each stores a different value, yields, and resumes.  The breakpoint
  at the line after the yield stops in fibre 1 and then in fibre 2.  Counter
  and the local Me are printed in each, and a step shows the value changing in
  that fibre alone.  A last breakpoint in the main program, which runs in the
  worker thread's root context, shows the value the main program stored. }

uses Async.Fibers;

threadvar
  Counter: Int = 0;

procedure Worker(Arg: Pointer);
var
  Me: Int;
begin
  Me := Int(Arg);
  Counter := Me * 100;
  FiberYield();
  Counter := Counter + Me;
  Counter := Counter + Me;
end;

begin
  Counter := 7;
  SpawnFiber(@Worker, Pointer(1));
  SpawnFiber(@Worker, Pointer(2));
  RunScheduler();
  WriteLn('[PROG] main Counter: ', Counter);
end.
