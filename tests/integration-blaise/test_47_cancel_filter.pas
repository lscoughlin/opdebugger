program test_47_cancel_filter;

{ pdr does not stop on a raise of EFiberCancelled by default, so the first stop
  is the ordinary exception.  After 'catchcancel' the next EFiberCancelled
  raise stops too.  Both exceptions are caught, so the program runs on. }

uses
  SysUtils, Async.Fibers;

type
  EKaboom = class(Exception)
  end;

procedure Cancel;
begin
  raise EFiberCancelled.Create('cancelled');
end;

procedure Detonate;
begin
  raise EKaboom.Create('boom');
end;

var
  Caught: Int;
begin
  Caught := 0;
  try
    Cancel();
  except
    on E: EFiberCancelled do
      Caught := 1;
  end;
  try
    Detonate();
  except
    on E: EKaboom do
      Caught := Caught + 2;
  end;
  try
    Cancel();
  except
    on E: EFiberCancelled do
      Caught := Caught + 4;
  end;
  WriteLn('caught ', Caught);
end.
