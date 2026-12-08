{
  pdr-dap protocol tests

  Copyright (c) 2026 Graeme Geldenhuys

  SPDX-License-Identifier: BSD-3-Clause

  Framing round trips, and DAP sessions driven against a scripted backend:
  the launch handshake, breakpoints replaced per file, stops and exits,
  stack frames, locals and evaluate, failures, the thread list with a fibre
  table, and stack frames, scopes, variables and stopped events by thread.
  Exit code 0 when every check passes.
}
program test_dap;

uses
  Classes, SysUtils, Streams, Json.Types, Json.Reader, pdr_ports, pdr_fibres, dap_wire,
  dap_backend, dap_session;

type
  TFakeBackend = class(IDebugBackend)
  public
    Log: TStringList;
    Stops: array of TStopInfo;
    NextStop: Int;
    LaunchFails: Boolean;
    NextHandle: Int;
    { The fibre table the backend reports; nil for a program without one }
    Table: IFibreTable;
    { The OS thread the program stopped on, and the fibre selected by
      SelectFibre (0 for none) }
    StopTid: UInt64;
    Selected: UInt64;
    constructor Create;
    destructor Destroy; override;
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
    procedure Pause;
    procedure SetCatchExceptions(ACatch: Boolean);
    function FibreTable: IFibreTable;
    function SelectFibre(AId: UInt64): Boolean;
    function SelectedFibreId: UInt64;
    function StopThreadId: UInt64;
    function Take: TStopInfo;
  end;

  TCapture = class
  public
    Messages: TStringList;
    constructor Create;
    destructor Destroy; override;
    procedure Send(const AJson: String);
    function Message(I: Int): TJSONObject;
    function Find(const AType, AName: String): TJSONObject;
  end;

var
  Failures, Checks: Int;

procedure Check(ACond: Boolean; const AWhat: String);
begin
  Inc(Checks);
  if not ACond then
  begin
    Inc(Failures);
    WriteLn('FAIL: ', AWhat);
  end;
end;

procedure CheckEquals(const AExpected, AActual, AWhat: String);
begin
  Check(AExpected = AActual, AWhat + ': expected "' + AExpected + '", got "' + AActual + '"');
end;

{ TFakeBackend }

constructor TFakeBackend.Create;
begin
  Log := TStringList.Create();
  NextHandle := 1;
end;

destructor TFakeBackend.Destroy;
begin
  Log.Free();
  inherited Destroy();
end;

function TFakeBackend.Launch(const AProgram: String; const AArgs: array of String; const ACwd: String;
  out AError: String): Boolean;
var
  I: Int;
  S: String;
begin
  S := 'launch ' + AProgram;
  for I := 0 to High(AArgs) do
    S := S + ' ' + AArgs[I];
  if ACwd <> '' then
    S := S + ' in ' + ACwd;
  Log.Add(S);
  AError := 'cannot load ' + AProgram;
  Result := not LaunchFails;
end;

function TFakeBackend.SetBreakpoint(const APath: String; ALine: Int; const ACondition: String): TBreakpointResult;
begin
  Log.Add(Format('break %s:%d %s', [ExtractFileName(APath), ALine, ACondition]));
  Result.Line := ALine;
  Result.Message := '';
  Result.Verified := ALine <> 999;
  if not Result.Verified then
    Result.Message := 'no code at line 999';
  Result.Handle := NextHandle;
  Inc(NextHandle);
end;

procedure TFakeBackend.ClearBreakpoint(AHandle: Int);
begin
  Log.Add('clear ' + IntToStr(AHandle));
end;

function TFakeBackend.FibreTable: IFibreTable;
begin
  Result := Table;
end;

{ Like the engine: a running fibre is selectable only on the stop thread,
  a parked one only when its saved registers are valid }
function TFakeBackend.SelectFibre(AId: UInt64): Boolean;
var
  E: TFibreEntry;
begin
  Result := False;
  if AId = 0 then
  begin
    Selected := 0;
    Log.Add('select 0');
    Exit(True);
  end;
  if (Table = nil) or not Table.EntryByID(AId, E) then
    Exit;
  if (E.CurOsThread <> 0) and (E.CurOsThread <> StopTid) then
    Exit;
  if (E.CurOsThread = 0) and not E.SavedValid then
    Exit;
  Selected := AId;
  Log.Add('select ' + IntToStr(Int(AId)));
  Result := True;
end;

function TFakeBackend.SelectedFibreId: UInt64;
begin
  Result := Selected;
end;

function TFakeBackend.StopThreadId: UInt64;
begin
  Result := StopTid;
end;

function TFakeBackend.Take: TStopInfo;
begin
  if NextStop < Length(Stops) then
  begin
    Result := Stops[NextStop];
    Inc(NextStop);
  end
  else
    Result := StopInfo(srExited, '', 0);
end;

function TFakeBackend.Resume: TStopInfo;
begin
  Log.Add('resume');
  Result := Take();
end;

function TFakeBackend.StepOver: TStopInfo;
begin
  Log.Add('over');
  Result := Take();
end;

function TFakeBackend.StepIn: TStopInfo;
begin
  Log.Add('in');
  Result := Take();
end;

function TFakeBackend.StepOut: TStopInfo;
begin
  Log.Add('out');
  Result := Take();
end;

function TFakeBackend.Frames: TStackFrameArray;
var
  I: Int;
begin
  if Selected <> 0 then
  begin
    { A selected fibre has three frames of its own }
    SetLength(Result, 3);
    for I := 0 to 2 do
    begin
      Result[I].Index := I;
      Result[I].FunctionName := 'F' + IntToStr(Int(Selected)) + '.' + IntToStr(I);
      Result[I].FileName := '';
      Result[I].LineNumber := 0;
      Result[I].Address := UInt64($7000) + UInt64(I);
      Result[I].HasFunction := True;
      Result[I].HasLine := False;
    end;
    Exit;
  end;
  SetLength(Result, 2);
  Result[0].Index := 0;
  Result[0].FunctionName := 'Level2';
  Result[0].FileName := '/src/demo.pas';
  Result[0].LineNumber := 12;
  Result[0].Address := $1000;
  Result[0].HasFunction := True;
  Result[0].HasLine := True;
  Result[1].Index := 1;
  Result[1].FunctionName := '<unknown>';
  Result[1].FileName := '';
  Result[1].LineNumber := 0;
  Result[1].Address := $2000;
  Result[1].HasFunction := False;
  Result[1].HasLine := False;
end;

function TFakeBackend.Locals(AFrame: Int): TVariableValueArray;
begin
  Log.Add('locals ' + IntToStr(AFrame));
  SetLength(Result, 2);
  Result[0].Name := 'A';
  Result[0].TypeName := 'Int32';
  Result[0].Value := '5';
  Result[0].IsValid := True;
  Result[0].IsParameter := True;
  Result[1].Name := 'N';
  Result[1].TypeName := 'Int32';
  Result[1].Value := '42';
  Result[1].IsValid := True;
  Result[1].IsParameter := False;
end;

function TFakeBackend.Globals: TVariableValueArray;
begin
  Log.Add('globals');
  SetLength(Result, 1);
  Result[0].Name := 'Total';
  Result[0].TypeName := 'Int64';
  Result[0].Value := '9';
  Result[0].IsValid := True;
end;

function TFakeBackend.Evaluate(AFrame: Int; const AExpr: String): TVariableValue;
begin
  Log.Add(Format('eval %d %s', [AFrame, AExpr]));
  Result.Name := AExpr;
  Result.TypeName := 'Int32';
  Result.Value := '7';
  Result.IsValid := AExpr <> 'nope';
end;

procedure TFakeBackend.Terminate;
begin
  Log.Add('terminate');
end;

procedure TFakeBackend.Pause;
begin
  Log.Add('pause');
end;

procedure TFakeBackend.SetCatchExceptions(ACatch: Boolean);
begin
  Log.Add('catch ' + BoolToStr(ACatch, 'yes', 'no'));
end;

{ TCapture }

constructor TCapture.Create;
begin
  Messages := TStringList.Create();
end;

destructor TCapture.Destroy;
begin
  Messages.Free();
  inherited Destroy();
end;

procedure TCapture.Send(const AJson: String);
begin
  Messages.Add(AJson);
end;

function TCapture.Message(I: Int): TJSONObject;
begin
  Result := TJSONObject(GetJSON(Messages[I]));
end;

{ AName's string value in AObj; empty when it is absent or not a string. }
function StrMember(AObj: TJSONObject; const AName: string): string;
var
  D: TJSONData;
begin
  Result := '';
  D := AObj.Find(AName);
  if (D <> nil) and (D.JSONType = jtString) then
    Result := D.AsString;
end;

{ The last message of AType ('response' or 'event') named AName. }
function TCapture.Find(const AType, AName: String): TJSONObject;
var
  I: Int;
  M: TJSONObject;
  Key: String;
begin
  if AType = 'event' then Key := 'event' else Key := 'command';
  for I := Messages.Count - 1 downto 0 do
  begin
    M := Message(I);
    if (StrMember(M, 'type') = AType) and (StrMember(M, Key) = AName) then
      Exit(M);
    M.Free();
  end;
  Result := nil;
end;

{ Helpers }

var
  Seq: Int = 0;

function Req(const ACommand, AArgs: String): String;
begin
  Inc(Seq);
  Result := Format('{"seq": %d, "type": "request", "command": "%s"', [Seq, ACommand]);
  if AArgs <> '' then
    Result := Result + ', "arguments": ' + AArgs;
  Result := Result + '}';
end;

procedure NewSession(out B: TFakeBackend; out C: TCapture; out S: TDapSession);
begin
  B := TFakeBackend.Create();
  C := TCapture.Create();
  S := TDapSession.Create(B, @C.Send);
end;

procedure Launch(S: TDapSession; const AExtra: String);
begin
  S.Handle(Req('initialize', '{"adapterID": "pdr"}'));
  S.Handle(Req('launch', '{"program": "/bin/demo", "args": ["a", "b c"], "cwd": "/work"' + AExtra + '}'));
end;

{ Tests }

procedure TestFraming;
var
  W: TMemoryOutputStream;
  R: TMemoryInputStream;
  Body: string;
begin
  W := TMemoryOutputStream.Create();
  WriteDapMessage(W, '{"a":1}');
  WriteDapMessage(W, '{"b":"' + #233 + '"}');
  R := TMemoryInputStream.Create(W.ToString());
  Check(ReadDapMessage(R, Body), 'framing: first message');
  CheckEquals('{"a":1}', Body, 'framing: first body');
  Check(ReadDapMessage(R, Body), 'framing: second message');
  CheckEquals('{"b":"' + #233 + '"}', Body, 'framing: UTF-8 body by byte length');
  Check(not ReadDapMessage(R, Body), 'framing: end of stream');
end;

procedure TestFramingIgnoresOtherHeaders;
var
  R: TMemoryInputStream;
  Body: string;
begin
  R := TMemoryInputStream.Create('Content-Type: x' + #13#10 + 'Content-Length: 2' + #13#10#13#10 + '{}');
  Check(ReadDapMessage(R, Body), 'headers: read');
  CheckEquals('{}', Body, 'headers: body');
end;

procedure TestLaunchHandshake;
var
  B: TFakeBackend;
  C: TCapture;
  S: TDapSession;
  M: TJSONObject;
begin
  NewSession(B, C, S);
  Launch(S, '');
  M := C.Find('response', 'initialize');
  Check((M <> nil) and M.Booleans['success'], 'initialize succeeds');
  Check((M <> nil) and M.Objects['body'].Booleans['supportsConfigurationDoneRequest'],
    'initialize: configurationDone supported');
  CheckEquals('launch /bin/demo a b c in /work', B.Log[0], 'launch reaches the backend');
  M := C.Find('response', 'launch');
  Check((M <> nil) and M.Booleans['success'], 'launch succeeds');
  Check(C.Find('event', 'initialized') <> nil, 'initialized event after launch');
  { configurationDone runs the program; the fake exits at once. }
  S.Handle(Req('configurationDone', ''));
  CheckEquals('resume', B.Log[B.Log.Count - 1], 'configurationDone resumes');
  M := C.Find('event', 'exited');
  Check((M <> nil) and (M.Objects['body'].Integers['exitCode'] = 0), 'exited event');
  Check(C.Find('event', 'terminated') <> nil, 'terminated event');
end;

procedure TestStopOnEntry;
var
  B: TFakeBackend;
  C: TCapture;
  S: TDapSession;
  M: TJSONObject;
begin
  NewSession(B, C, S);
  Launch(S, ', "stopOnEntry": true');
  S.Handle(Req('configurationDone', ''));
  M := C.Find('event', 'stopped');
  Check(M <> nil, 'stopped on entry');
  if M <> nil then
    CheckEquals('entry', M.Objects['body'].Strings['reason'], 'reason entry');
  Check(B.Log.IndexOf('resume') < 0, 'not resumed');
end;

procedure TestLaunchFailure;
var
  B: TFakeBackend;
  C: TCapture;
  S: TDapSession;
  M: TJSONObject;
begin
  NewSession(B, C, S);
  B.LaunchFails := True;
  Launch(S, '');
  M := C.Find('response', 'launch');
  Check((M <> nil) and not M.Booleans['success'], 'launch fails');
  if M <> nil then
    CheckEquals('cannot load /bin/demo', M.Strings['message'], 'failure message');
  Check(C.Find('event', 'initialized') = nil, 'no initialized event');
end;

procedure TestBreakpointsReplacedPerFile;
var
  B: TFakeBackend;
  C: TCapture;
  S: TDapSession;
  M: TJSONObject;
  L: TJSONArray;
begin
  NewSession(B, C, S);
  Launch(S, '');
  S.Handle(Req('setBreakpoints', '{"source": {"path": "/src/demo.pas"}, "breakpoints": [{"line": 12}, ' +
    '{"line": 999}, {"line": 20, "condition": "N > 3"}]}'));
  M := C.Find('response', 'setBreakpoints');
  L := M.Objects['body'].Arrays['breakpoints'];
  Check(L.Count = 3, 'three results');
  Check(TJSONObject(L[0]).Booleans['verified'], 'line 12 verified');
  Check(not TJSONObject(L[1]).Booleans['verified'], 'line 999 not verified');
  CheckEquals('no code at line 999', TJSONObject(L[1]).Strings['message'], 'unverified message');
  CheckEquals('break demo.pas:20 N > 3', B.Log[3], 'condition passed on');
  { The second request for the file clears the verified ones first. }
  S.Handle(Req('setBreakpoints', '{"source": {"path": "/src/demo.pas"}, "breakpoints": [{"line": 14}]}'));
  Check(B.Log.IndexOf('clear 1') >= 0, 'old breakpoint 1 cleared');
  Check(B.Log.IndexOf('clear 3') >= 0, 'old breakpoint 3 cleared');
  Check(B.Log.IndexOf('clear 2') < 0, 'unverified one was never set');
end;

procedure TestStopsAndSteps;
var
  B: TFakeBackend;
  C: TCapture;
  S: TDapSession;
  M: TJSONObject;
begin
  NewSession(B, C, S);
  SetLength(B.Stops, 3);
  B.Stops[0] := StopInfo(srBreakpoint);
  B.Stops[1] := StopInfo(srStep);
  B.Stops[2] := StopInfo(srException, 'EDivByZero: Division by zero');
  Launch(S, '');
  S.Handle(Req('configurationDone', ''));
  M := C.Find('event', 'stopped');
  CheckEquals('breakpoint', M.Objects['body'].Strings['reason'], 'stopped at a breakpoint');
  Check(M.Objects['body'].Integers['threadId'] = 1, 'thread 1');
  S.Handle(Req('next', '{"threadId": 1}'));
  CheckEquals('over', B.Log[B.Log.Count - 1], 'next steps over');
  M := C.Find('event', 'stopped');
  CheckEquals('step', M.Objects['body'].Strings['reason'], 'stopped after a step');
  S.Handle(Req('continue', '{"threadId": 1}'));
  M := C.Find('event', 'stopped');
  CheckEquals('exception', M.Objects['body'].Strings['reason'], 'stopped on an exception');
  CheckEquals('EDivByZero: Division by zero', M.Objects['body'].Strings['text'], 'exception text');
  M := C.Find('response', 'continue');
  Check(M.Objects['body'].Booleans['allThreadsContinued'], 'continue response');
  S.Handle(Req('stepIn', '{"threadId": 1}'));
  CheckEquals('in', B.Log[B.Log.Count - 1], 'stepIn');
  Check(C.Find('event', 'exited') <> nil, 'then exits');
end;

{ Index in C of the last event named AName; -1 when there is none. }
function LastEventIndex(C: TCapture; const AName: String): Int;
var
  I: Int;
  M: TJSONObject;
begin
  Result := -1;
  for I := C.Messages.Count - 1 downto 0 do
  begin
    M := C.Message(I);
    if (StrMember(M, 'type') = 'event') and (StrMember(M, 'event') = AName) then
    begin
      M.Free();
      Exit(I);
    end;
    M.Free();
  end;
end;

{ A step whose fibre was cancelled before the step completed: the engine's
  message goes out as a console output event, before the stopped event of
  that step, and the stopped event's text is the message. }
procedure TestStepMessage;
var
  B: TFakeBackend;
  C: TCapture;
  S: TDapSession;
  M: TJSONObject;
  Msg: String;
begin
  NewSession(B, C, S);
  Msg := 'fibre 7 exited or was cancelled before the step completed; stopped in another fibre';
  SetLength(B.Stops, 2);
  B.Stops[0] := StopInfo(srBreakpoint);
  B.Stops[1] := StopInfo(srStep);
  B.Stops[1].StepMessage := Msg;
  Launch(S, '');
  S.Handle(Req('configurationDone', ''));
  S.Handle(Req('next', '{"threadId": 1}'));
  Check(LastEventIndex(C, 'output') >= 0, 'step message: output event sent');
  Check(LastEventIndex(C, 'output') < LastEventIndex(C, 'stopped'),
    'step message: output before the stopped event');
  M := C.Find('event', 'output');
  CheckEquals('console', M.Objects['body'].Strings['category'], 'step message: console category');
  CheckEquals(Msg + #10, M.Objects['body'].Strings['output'], 'step message: output text');
  M := C.Find('event', 'stopped');
  CheckEquals('step', M.Objects['body'].Strings['reason'], 'step message: stopped after the step');
  CheckEquals(Msg, M.Objects['body'].Strings['text'], 'step message: stopped text');
end;

{ A step with no message sends no output event and no stopped text. }
procedure TestStepWithoutMessage;
var
  B: TFakeBackend;
  C: TCapture;
  S: TDapSession;
  M: TJSONObject;
begin
  NewSession(B, C, S);
  SetLength(B.Stops, 2);
  B.Stops[0] := StopInfo(srBreakpoint);
  B.Stops[1] := StopInfo(srStep);
  Launch(S, '');
  S.Handle(Req('configurationDone', ''));
  S.Handle(Req('next', '{"threadId": 1}'));
  Check(C.Find('event', 'output') = nil, 'no step message: no output event');
  Check(LastEventIndex(C, 'output') < 0, 'no step message: no output event sent');
  M := C.Find('event', 'stopped');
  CheckEquals('step', M.Objects['body'].Strings['reason'], 'no step message: stopped after the step');
  Check(M.Objects['body'].Find('text') = nil, 'no step message: no stopped text');
end;

procedure TestStackScopesVariablesEvaluate;
var
  B: TFakeBackend;
  C: TCapture;
  S: TDapSession;
  M, F: TJSONObject;
  L: TJSONArray;
begin
  NewSession(B, C, S);
  SetLength(B.Stops, 1);
  B.Stops[0] := StopInfo(srBreakpoint);
  Launch(S, '');
  S.Handle(Req('configurationDone', ''));
  S.Handle(Req('threads', ''));
  M := C.Find('response', 'threads');
  CheckEquals('main', TJSONObject(M.Objects['body'].Arrays['threads'][0]).Strings['name'], 'one thread');
  S.Handle(Req('stackTrace', '{"threadId": 1}'));
  M := C.Find('response', 'stackTrace');
  L := M.Objects['body'].Arrays['stackFrames'];
  Check(L.Count = 2, 'two frames');
  F := TJSONObject(L[0]);
  CheckEquals('Level2', F.Strings['name'], 'frame name');
  CheckEquals('/src/demo.pas', F.Objects['source'].Strings['path'], 'frame path');
  Check(F.Integers['line'] = 12, 'frame line');
  Check(TJSONObject(L[1]).Find('source') = nil, 'no source without line info');
  S.Handle(Req('scopes', '{"frameId": 1}'));
  M := C.Find('response', 'scopes');
  L := M.Objects['body'].Arrays['scopes'];
  CheckEquals('Arguments', TJSONObject(L[0]).Strings['name'], 'arguments scope');
  CheckEquals('arguments', TJSONObject(L[0]).Strings['presentationHint'],
    'arguments presentation hint');
  CheckEquals('Locals', TJSONObject(L[1]).Strings['name'], 'locals scope');
  Check(TJSONObject(L[1]).Integers['variablesReference'] = 2,
    'frame 1 locals reference');
  CheckEquals('Globals', TJSONObject(L[2]).Strings['name'], 'globals scope');
  S.Handle(Req('variables', Format('{"variablesReference": %d}',
    [TJSONObject(L[0]).Integers['variablesReference']])));
  CheckEquals('locals 1', B.Log[B.Log.Count - 1], 'arguments of frame 1');
  M := C.Find('response', 'variables');
  Check(M.Objects['body'].Arrays['variables'].Count = 1, 'only the parameter');
  CheckEquals('A', TJSONObject(M.Objects['body'].Arrays['variables'][0]).Strings['name'], 'a parameter');
  S.Handle(Req('variables', Format('{"variablesReference": %d}',
    [TJSONObject(L[2]).Integers['variablesReference']])));
  CheckEquals('globals', B.Log[B.Log.Count - 1], 'globals asked for');
  M := C.Find('response', 'variables');
  CheckEquals('Total', TJSONObject(M.Objects['body'].Arrays['variables'][0]).Strings['name'], 'a global');
  S.Handle(Req('variables', '{"variablesReference": 2}'));
  CheckEquals('locals 1', B.Log[B.Log.Count - 1], 'locals of frame 1');
  M := C.Find('response', 'variables');
  Check(M.Objects['body'].Arrays['variables'].Count = 1, 'the locals without the parameter');
  F := TJSONObject(M.Objects['body'].Arrays['variables'][0]);
  CheckEquals('N', F.Strings['name'], 'variable name');
  CheckEquals('42', F.Strings['value'], 'variable value');
  CheckEquals('Int32', F.Strings['type'], 'variable type');
  S.Handle(Req('evaluate', '{"expression": "N + 1", "frameId": 0}'));
  M := C.Find('response', 'evaluate');
  CheckEquals('7', M.Objects['body'].Strings['result'], 'evaluate result');
  S.Handle(Req('evaluate', '{"expression": "nope", "frameId": 0}'));
  M := C.Find('response', 'evaluate');
  Check(not M.Booleans['success'], 'evaluate failure');
end;

procedure TestDisconnectAndUnknown;
var
  B: TFakeBackend;
  C: TCapture;
  S: TDapSession;
  M: TJSONObject;
begin
  NewSession(B, C, S);
  Launch(S, '');
  S.Handle(Req('frobnicate', ''));
  M := C.Find('response', 'frobnicate');
  Check((M <> nil) and not M.Booleans['success'], 'unknown request fails');
  S.Handle('not json at all');
  S.Handle(Req('disconnect', '{"terminateDebuggee": true}'));
  Check(B.Log.IndexOf('terminate') >= 0, 'disconnect terminates the debuggee');
  Check(S.Finished, 'session finished');
end;

procedure TestSequenceNumbers;
var
  B: TFakeBackend;
  C: TCapture;
  S: TDapSession;
  I: Int;
  M: TJSONObject;
begin
  NewSession(B, C, S);
  Launch(S, '');
  for I := 0 to C.Messages.Count - 1 do
  begin
    M := C.Message(I);
    Check(M.Integers['seq'] = I + 1, 'outgoing seq ' + IntToStr(I + 1));
    M.Free();
  end;
  M := C.Find('response', 'launch');
  Check(M.Integers['request_seq'] > 0, 'request_seq echoed');
end;

procedure TestExceptionFilters;
var
  B: TFakeBackend;
  C: TCapture;
  S: TDapSession;
  M: TJSONObject;
  F: TJSONArray;
begin
  NewSession(B, C, S);
  Launch(S, '');
  M := C.Find('response', 'initialize');
  F := M.Objects['body'].Arrays['exceptionBreakpointFilters'];
  Check((F <> nil) and (F.Count = 1), 'one exception filter');
  CheckEquals('raised', TJSONObject(F[0]).Strings['filter'], 'the raised filter');
  Check(TJSONObject(F[0]).Booleans['default'], 'on by default');
  S.Handle(Req('setExceptionBreakpoints', '{"filters": []}'));
  CheckEquals('catch no', B.Log[B.Log.Count - 1], 'no filters: do not stop on raise');
  M := C.Find('response', 'setExceptionBreakpoints');
  Check((M <> nil) and M.Booleans['success'], 'setExceptionBreakpoints succeeds');
  S.Handle(Req('setExceptionBreakpoints', '{"filters": ["raised"]}'));
  CheckEquals('catch yes', B.Log[B.Log.Count - 1], 'raised: stop on raise');
end;

procedure TestPause;
var
  B: TFakeBackend;
  C: TCapture;
  S: TDapSession;
  M: TJSONObject;
begin
  NewSession(B, C, S);
  SetLength(B.Stops, 1);
  B.Stops[0] := StopInfo(srPause);
  Launch(S, '');
  { While continue blocks, the reader thread hands pause over at once. }
  Check(not S.HandleWhileRunning(Req('next', '{"threadId": 1}')), 'next waits its turn');
  Check(B.Log.IndexOf('over') < 0, 'next not run early');
  Check(S.HandleWhileRunning(Req('pause', '{"threadId": 1}')), 'pause is handled at once');
  CheckEquals('pause', B.Log[B.Log.Count - 1], 'pause interrupts the program');
  M := C.Find('response', 'pause');
  Check((M <> nil) and M.Booleans['success'], 'pause succeeds');
  S.Handle(Req('configurationDone', ''));
  M := C.Find('event', 'stopped');
  CheckEquals('pause', M.Objects['body'].Strings['reason'], 'stopped because paused');
end;

{ Stack frames, scopes, variables and stopped events by fibre.  The stop
  thread runs fibre 3 (context 2); OS thread 200 runs no fibre; OS thread
  100 runs fibre 1 and OS thread 300 runs fibre 3.  Fibre 2 is parked. }
procedure TestFibreFrames;
var
  B: TFakeBackend;
  C: TCapture;
  S: TDapSession;
  Fake: TFakeFibreTable;
  Rd: TFibreTableReader;
  M: TJSONObject;
  L: TJSONArray;
  F2: Int;
  I: Int;
begin
  Fake := TFakeFibreTable.Create(10, 4, 64);
  Fake.AddFibre(UInt64(1), UInt32(FIBRE_STATE_RUNNING), 0, '');
  Fake.SetThreads(0, UInt64(100), UInt64(100), UInt64(0));
  Fake.AddFibre(UInt64(2), UInt32(FIBRE_STATE_READY), 0, 'parked');
  Fake.SetSaved(1, UInt64($5000), UInt64($6000), UInt64($7000));
  Fake.AddFibre(UInt64(3), UInt32(FIBRE_STATE_RUNNING), 0, '');
  Fake.SetThreads(2, UInt64(300), UInt64(300), UInt64(0));
  Fake.AddThread(UInt64(100), Fake.ContextOf(0), UInt64(0), UInt32(0));
  Fake.AddThread(UInt64(200), UInt64(0), UInt64(0), UInt32(0));
  Fake.AddThread(UInt64(300), Fake.ContextOf(2), UInt64(0), UInt32(0));
  Rd := TFibreTableReader.Create();
  Rd.Attach(Fake.Memory, Fake.Locator());

  NewSession(B, C, S);
  B.Table := Rd;
  B.StopTid := UInt64(300);
  SetLength(B.Stops, 3);
  for I := 0 to 2 do
    B.Stops[I] := StopInfo(srBreakpoint);
  Launch(S, '');
  S.Handle(Req('configurationDone', ''));

  { stopped: the context active on the stop thread is fibre 3 }
  Check(Pos('"threadId":3,', C.Messages[C.Messages.Count - 1]) > 0,
    'stopped: the fibre that hit the stop');

  { the stop thread's fibre: the default frames, ids as before }
  S.Handle(Req('stackTrace', '{"threadId": 3}'));
  M := C.Find('response', 'stackTrace');
  CheckEquals('2', IntToStr(M.Objects['body'].Integers['totalFrames']), 'stop fibre: default frames');
  CheckEquals('0', IntToStr(TJSONObject(M.Objects['body'].Arrays['stackFrames'][0]).Integers['id']),
    'stop fibre: frame id is the index');

  { a parked fibre: its own frames, and the selection is restored }
  S.Handle(Req('stackTrace', '{"threadId": 2}'));
  M := C.Find('response', 'stackTrace');
  Check((M <> nil) and M.Booleans['success'], 'parked fibre: stackTrace succeeds');
  CheckEquals('3', IntToStr(M.Objects['body'].Integers['totalFrames']), 'parked fibre: its frames');
  L := M.Objects['body'].Arrays['stackFrames'];
  CheckEquals('F2.0', TJSONObject(L[0]).Strings['name'], 'parked fibre: frame name');
  Check(B.Log.IndexOf('select 2') >= 0, 'parked fibre: selected');
  CheckEquals('0', IntToStr(Int(B.SelectedFibreId())), 'parked fibre: selection restored');
  F2 := TJSONObject(L[0]).Integers['id'];
  Check(F2 >= 4000000000, 'parked fibre: foreign frame id');

  { scopes and variables of that frame reach the fibre's locals }
  S.Handle(Req('scopes', '{"frameId": ' + IntToStr(F2) + '}'));
  M := C.Find('response', 'scopes');
  Check((M <> nil) and M.Booleans['success'], 'foreign frame: scopes succeed');
  L := M.Objects['body'].Arrays['scopes'];
  S.Handle(Req('variables', '{"variablesReference": ' +
    IntToStr(TJSONObject(L[1]).Integers['variablesReference']) + '}'));
  M := C.Find('response', 'variables');
  CheckEquals('1', IntToStr(M.Objects['body'].Arrays['variables'].Count), 'foreign frame: locals (N, not the parameter)');
  Check(B.Log.IndexOf('locals 0') >= 0, 'foreign frame: locals read');
  CheckEquals('0', IntToStr(Int(B.SelectedFibreId())), 'foreign frame: selection restored after variables');

  { evaluate in that frame }
  S.Handle(Req('evaluate', '{"frameId": ' + IntToStr(F2) + ', "expression": "N"}'));
  M := C.Find('response', 'evaluate');
  Check((M <> nil) and M.Booleans['success'], 'foreign frame: evaluate succeeds');
  Check(B.Log.IndexOf('eval 0 N') >= 0, 'foreign frame: evaluated in the frame');

  { a running fibre on another OS thread has no registers: no frames }
  S.Handle(Req('stackTrace', '{"threadId": 1}'));
  M := C.Find('response', 'stackTrace');
  Check((M <> nil) and M.Booleans['success'], 'refused fibre: success');
  CheckEquals('0', IntToStr(M.Objects['body'].Integers['totalFrames']), 'refused fibre: no frames');

  { OS thread 200 (range position 1) runs no fibre and is not the stop thread }
  S.Handle(Req('stackTrace', '{"threadId": 1073741825}'));
  M := C.Find('response', 'stackTrace');
  CheckEquals('0', IntToStr(M.Objects['body'].Integers['totalFrames']), 'OS thread: no frames');

  { ids that do not exist: errors }
  S.Handle(Req('stackTrace', '{"threadId": 99999}'));
  Check(not C.Find('response', 'stackTrace').Booleans['success'], 'unknown fibre id fails');
  S.Handle(Req('stackTrace', '{"threadId": 0}'));
  Check(not C.Find('response', 'stackTrace').Booleans['success'], 'summary id 0 fails');
  S.Handle(Req('stackTrace', '{"threadId": 1073741826}'));
  Check(not C.Find('response', 'stackTrace').Booleans['success'], 'OS thread with a fibre fails');
  S.Handle(Req('stackTrace', '{"threadId": 1073741827}'));
  Check(not C.Find('response', 'stackTrace').Booleans['success'], 'OS range id past the table fails');
  S.Handle(Req('scopes', '{"frameId": ' + IntToStr(F2 + 50) + '}'));
  Check(not C.Find('response', 'scopes').Booleans['success'], 'unknown foreign frame fails');

  { the stopped event follows the stop thread: OS thread 200 has its range id,
    an unknown thread reports 1 }
  B.StopTid := UInt64(200);
  S.Handle(Req('continue', '{"threadId": 1}'));
  Check(Pos('"threadId":1073741825,', C.Messages[C.Messages.Count - 1]) > 0,
    'stopped: OS thread without a fibre uses its range id');
  B.StopTid := UInt64(999);
  S.Handle(Req('continue', '{"threadId": 1}'));
  Check(Pos('"threadId":1,', C.Messages[C.Messages.Count - 1]) > 0,
    'stopped: unknown stop thread reports 1');
  CheckEquals('0', IntToStr(Int(B.SelectedFibreId())), 'selection clear at the end');
end;

{ The threads array of the last threads response }
function ThreadsArray(C: TCapture): TJSONArray;
var
  M: TJSONObject;
begin
  M := C.Find('response', 'threads');
  Result := TJSONArray(M.Objects['body'].Find('threads'));
end;

{ Threads with a fibre table: 2 running fibres, 5001 parked (5000 Ready, one
  Blocked), one Done fibre that is never listed as a thread, and three OS
  threads: one runs fibre 5001, two run no fibre. }
procedure TestFibreThreads;
var
  B: TFakeBackend;
  C: TCapture;
  S: TDapSession;
  Fake: TFakeFibreTable;
  Rd: TFibreTableReader;
  L: TJSONArray;
  M: TJSONObject;
  I: Int;
begin
  Fake := TFakeFibreTable.Create(5010, 4, 64);
  for I := 1 to 5000 do
    Fake.AddFibre(UInt64(I), UInt32(FIBRE_STATE_READY), 0, '');
  Fake.AddFibre(UInt64(5001), UInt32(FIBRE_STATE_RUNNING), 0, 'worker');
  Fake.AddFibre(UInt64(5002), UInt32(FIBRE_STATE_RUNNING), 0, '');
  Fake.AddFibre(UInt64(5003), UInt32(FIBRE_STATE_BLOCKED), 0, '');
  Fake.AddFibre(UInt64(5004), UInt32(FIBRE_STATE_DONE), 0, '');
  Fake.AddThread(UInt64(100), Fake.ContextOf(5000), 0, UInt32(0));
  Fake.AddThread(UInt64(200), UInt64(0), UInt64(0), UInt32(0));
  Fake.AddThread(UInt64(300), UInt64(0), UInt64(0), UInt32(0));
  Rd := TFibreTableReader.Create();
  Rd.Attach(Fake.Memory, Fake.Locator());

  { Default cap 100: 2 running, 2 OS threads without a fibre, 100 parked,
    one summary entry }
  NewSession(B, C, S);
  B.Table := Rd;
  Launch(S, '');
  S.Handle(Req('threads', ''));
  L := ThreadsArray(C);
  CheckEquals('105', IntToStr(L.Count), 'threads: running, OS threads, 100 parked, summary');
  CheckEquals('1073741825', IntToStr(TJSONObject(L.Items[2]).Integers['id']), 'threads: OS thread id in its range');
  CheckEquals('1073741826', IntToStr(TJSONObject(L.Items[3]).Integers['id']), 'threads: second OS thread');
  CheckEquals('OS thread 200', TJSONObject(L.Items[2]).Strings['name'], 'threads: OS thread name');
  CheckEquals('5001', IntToStr(TJSONObject(L.Items[0]).Integers['id']), 'threads: first running fibre id');
  CheckEquals('worker', TJSONObject(L.Items[0]).Strings['name'], 'threads: named fibre');
  CheckEquals('fibre 5002', TJSONObject(L.Items[1]).Strings['name'], 'threads: unnamed fibre');
  CheckEquals('1', IntToStr(TJSONObject(L.Items[4]).Integers['id']), 'threads: parked in table order');
  CheckEquals('0', IntToStr(TJSONObject(L.Items[104]).Integers['id']), 'threads: summary id is 0');
  CheckEquals('4901 more parked fibres not listed; request pdrFibres to list them',
    TJSONObject(L.Items[104]).Strings['name'], 'threads: summary text');

  { threadCap argument }
  NewSession(B, C, S);
  B.Table := Rd;
  Launch(S, ', "threadCap": 10');
  S.Handle(Req('threads', ''));
  CheckEquals('15', IntToStr(ThreadsArray(C).Count), 'threads: threadCap 10');
  { the page size of pdrFibres defaults to the cap }
  S.Handle(Req('pdrFibres', '{"state": "ready"}'));
  M := C.Find('response', 'pdrFibres');
  CheckEquals('10', IntToStr(M.Objects['body'].Integers['limit']), 'pdrFibres: default limit is threadCap');
  CheckEquals('10', IntToStr(TJSONArray(M.Objects['body'].Find('fibres')).Count), 'pdrFibres: default page size is threadCap');

  { pdrFibres: state filter, offset and limit }
  S.Handle(Req('pdrFibres', '{"state": "blocked"}'));
  M := C.Find('response', 'pdrFibres');
  Check((M <> nil) and M.Booleans['success'], 'pdrFibres succeeds');
  CheckEquals('1', IntToStr(M.Objects['body'].Integers['total']), 'pdrFibres: blocked total');
  CheckEquals('5003', IntToStr(TJSONObject(TJSONArray(M.Objects['body'].Find('fibres')).Items[0]).Integers['id']),
    'pdrFibres: blocked fibre id');
  S.Handle(Req('pdrFibres', '{"state": "ready", "offset": 4998, "limit": 10}'));
  M := C.Find('response', 'pdrFibres');
  CheckEquals('5000', IntToStr(M.Objects['body'].Integers['total']), 'pdrFibres: ready total');
  CheckEquals('2', IntToStr(TJSONArray(M.Objects['body'].Find('fibres')).Count), 'pdrFibres: offset and limit');
  S.Handle(Req('pdrFibres', '{"state": "nosuch"}'));
  M := C.Find('response', 'pdrFibres');
  Check((M <> nil) and not M.Booleans['success'], 'pdrFibres: unknown state fails');

  { No fibre table: the threads response is the main thread, as before }
  NewSession(B, C, S);
  Launch(S, '');
  S.Handle(Req('threads', ''));
  Check(Pos('"body":{"threads":[{"id":1,"name":"main"}]}', C.Messages[C.Messages.Count - 1]) > 0,
    'threads: no table is unchanged');
  S.Handle(Req('pdrFibres', ''));
  M := C.Find('response', 'pdrFibres');
  Check((M <> nil) and not M.Booleans['success'], 'pdrFibres: no table fails');
end;

begin
  Failures := 0;
  Checks := 0;
  TestFraming();
  TestFramingIgnoresOtherHeaders();
  TestLaunchHandshake();
  TestStopOnEntry();
  TestLaunchFailure();
  TestBreakpointsReplacedPerFile();
  TestStopsAndSteps();
  TestStepMessage();
  TestStepWithoutMessage();
  TestStackScopesVariablesEvaluate();
  TestDisconnectAndUnknown();
  TestSequenceNumbers();
  TestExceptionFilters();
  TestPause();
  TestFibreThreads();
  TestFibreFrames();
  WriteLn(Checks - Failures, '/', Checks, ' checks passed');
  if Failures > 0 then
    Halt(1);
end.
