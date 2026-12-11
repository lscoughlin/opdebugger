program test_49_next_over_yield;

{ 'next' over a call that yields.  Two fibres run the same routine on one
  worker.  A temporary breakpoint stops fibre 1 at its first yield.  'next'
  must run fibre 2 while fibre 1 is parked and end on the next line of
  fibre 1, not on a line of fibre 2: Me stays 1 and Trace shows that fibre 2
  ran in between.  A second 'next' does the same over the second yield. }

uses Async.Fibers;

var
  Trace: Int;

procedure Walker(Arg: Pointer);
var
  Me: Int;
begin
  Me := Int(Arg);
  Trace := Trace + 1;
  FiberYield();
  Trace := Trace * 2;
  FiberYield();
  Trace := Trace + 3;
end;

begin
  Trace := 0;
  SpawnFiber(@Walker, Pointer(1));
  SpawnFiber(@Walker, Pointer(2));
  RunScheduler();
  WriteLn('[PROG] Trace: ', Trace);
end.
