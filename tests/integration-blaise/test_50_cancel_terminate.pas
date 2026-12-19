program test_50_cancel_terminate;

{ Break-on-raise and real fibre cancellation.  Two fibres park in FiberSleep.
  A third ends the first through IThread.Terminate: the sleeping fibre wakes
  and the runtime raises EFiberCancelled in it.  pdr skips that raise by
  default, so the first stop is the ordinary EKaboom the third fibre raises
  afterwards.  After 'catchcancel' the cancellation of the second sleeper
  stops too, inside the sleeper's own FiberSleep.  Both exceptions are caught,
  so the program runs on and prints which fibres were cancelled. }

uses
  SysUtils, Async.Fibers, Async.Thread;

type
  EKaboom = class(Exception)
  end;

var
  VictimA: IThread;
  VictimB: IThread;
  Outcome: Int;

procedure SleeperA(Arg: Pointer);
begin
  VictimA := CurrentThread();
  try
    FiberSleep(60000);
  except
    on E: EFiberCancelled do
      Outcome := Outcome + 1;
  end;
end;

procedure SleeperB(Arg: Pointer);
begin
  VictimB := CurrentThread();
  try
    FiberSleep(60000);
  except
    on E: EFiberCancelled do
      Outcome := Outcome + 2;
  end;
end;

procedure Killer(Arg: Pointer);
begin
  VictimA.Terminate();
  FiberYield();
  try
    raise EKaboom.Create('boom');
  except
    on E: EKaboom do
      Outcome := Outcome + 10;
  end;
  VictimB.Terminate();
end;

begin
  Outcome := 0;
  SpawnFiber(@SleeperA, nil);
  SpawnFiber(@SleeperB, nil);
  SpawnFiber(@Killer, nil);
  RunScheduler();
  WriteLn('outcome ', Outcome);
end.
