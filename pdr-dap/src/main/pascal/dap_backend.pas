{
  PDR Debugger - Debug Adapter Protocol backend port

  Copyright (c) 2026 Graeme Geldenhuys

  SPDX-License-Identifier: BSD-3-Clause

  What the DAP session needs from a debugger, so the protocol logic can be
  tested without a debuggee: TEngineBackend implements it over
  TDebuggerEngine, the tests implement it with a script.  Lines are
  1-based, frames are numbered from the innermost (0).
}
unit dap_backend;

interface

uses
  SysUtils, pdr_ports;

type
  TStopReason = (srEntry, srBreakpoint, srStep, srException, srPause, srExited);

  TStopInfo = record
    Reason: TStopReason;
    { Exception class and message, for srException. }
    Text: String;
    { For a step that ended because the fibre it followed exited or was
      cancelled before the step completed: the engine's message, else ''.
      It belongs to this stop only, so it is reported once. }
    StepMessage: String;
    ExitCode: Int;
  end;

  TBreakpointResult = record
    Handle: Int;
    Verified: Boolean;
    Line: Int;
    Message: String;
  end;

  IDebugBackend = interface
    { Load AProgram and start it, paused at its entry point. }
    function Launch(const AProgram: String; const AArgs: array of String; const ACwd: String;
      out AError: String): Boolean;
    function SetBreakpoint(const APath: String; ALine: Int; const ACondition: String): TBreakpointResult;
    procedure ClearBreakpoint(AHandle: Int);
    function Resume: TStopInfo;
    function StepOver: TStopInfo;
    function StepIn: TStopInfo;
    function StepOut: TStopInfo;
    function Frames: TStackFrameArray;
    function Locals(AFrame: Int): TVariableValueArray;
    function Globals: TVariableValueArray;
    function Evaluate(AFrame: Int; const AExpr: String): TVariableValue;
    procedure Terminate;
    { Interrupt the running program; the blocked Resume or step returns
      srPause.  Called on another thread while Resume or a step runs. }
    procedure Pause;
    { Stop when the program raises an exception (the default). }
    procedure SetCatchExceptions(ACatch: Boolean);
    { The program's fibre table, or nil when the program has none or is not
      loaded.  The same reader is returned on every call until Launch; it
      is invalidated at each resume, so its reads show the stopped program. }
    function FibreTable: IFibreTable;
    { Select the fibre whose stack Frames, Locals and Evaluate see, or clear
      the selection with 0.  False when the fibre is unknown, or runs on an
      OS thread other than the stop thread (its registers are not readable);
      the selection is then unchanged. }
    function SelectFibre(AId: UInt64): Boolean;
    { The fibre selected by SelectFibre, 0 for none }
    function SelectedFibreId: UInt64;
    { The OS thread the program stopped on; 0 when unknown }
    function StopThreadId: UInt64;
  end;

function StopInfo(AReason: TStopReason; const AText: String = ''; AExitCode: Int = 0): TStopInfo;

implementation

function StopInfo(AReason: TStopReason; const AText: String; AExitCode: Int): TStopInfo;
begin
  Result.Reason := AReason;
  Result.Text := AText;
  Result.StepMessage := '';
  Result.ExitCode := AExitCode;
end;

end.
