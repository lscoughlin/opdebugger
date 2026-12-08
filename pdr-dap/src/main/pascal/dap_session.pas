{
  PDR Debugger - Debug Adapter Protocol session

  Copyright (c) 2026 Graeme Geldenhuys

  SPDX-License-Identifier: BSD-3-Clause

  Turns DAP requests into IDebugBackend calls and answers with responses
  and events.  Without a fibre table one thread ("main", id 1); a frame's id is its index; the
  Locals scope of frame N has variablesReference N + 1, its Arguments scope
  (its parameters, apart from its other locals) ArgumentsReference + N,
  and the Globals scope GlobalsReference.

  Launch flow: initialize, launch (the program starts paused at its entry
  point), "initialized" event, setBreakpoints..., configurationDone (the
  program runs unless stopOnEntry).  Execution requests block until the
  program stops; meanwhile the reader thread hands requests to
  HandleWhileRunning, which answers pause at once.

  Threads.  Without a fibre table (or when the table lists no thread or
  fibre) the threads request answers one thread, id 1, name "main", as it
  always has.  With a fibre table, the threads request lists:
    * every running fibre (table state Running);
    * every OS thread that runs no fibre (its per-thread table entry has
      ActiveCtx 0);
    * parked fibres (Ready, Sleeping, Blocked, Switched) up to the cap,
      in table order.  The cap is the launch argument "threadCap" (default
      100, a negative value is 0);
    * when fibres were left out, a last entry with id 0 whose name says
      how many.
  Thread id ranges (reserved so that they never collide):
    * 1 .. OsThreadIdBase - 1: a fibre's table Id (never 0, a counter that
      is never reused, so the id is stable while the fibre exists);
    * 0: the summary entry, not a thread;
    * OsThreadIdBase + n: an OS thread that runs no fibre, where n is its
      position in the per-thread table.  The id holds while the program
      stays stopped; the next stop may renumber it.
  The stopped event carries the id of the thread the program stopped on:
  the fibre whose context is active on the stop thread (matched through
  the per-thread entry's active context and the fibre entry's Context);
  OsThreadIdBase + position when the stop thread runs no fibre; 1 when
  there is no fibre table, the stop thread is unknown, or it matches
  nothing.
  A step that ended because the fibre it followed exited or was cancelled
  before the step completed (IDebugBackend's StopInfo.StepMessage) sends an
  output event, category console, with the message, before its stopped
  event; that stopped event's text is the message too.  Other stops send
  no output event.

  Requests stackTrace, scopes, variables and evaluate on a thread:
    * stackTrace takes threadId.  The stop thread (and an absent threadId)
      uses the frames of the current selection, with frame ids as before
      (the index).  Any other fibre or OS thread selects its fibre through
      IDebugBackend.SelectFibre (an OS thread that is not the stop thread
      has no registers, so it has no frames) and restores the previous
      selection afterwards.  Its frames get ids from ForeignFrameBase up,
      one per frame, recorded with their thread until the next stop.
    * scopes, variables and evaluate take no threadId in DAP.  A frame id
      from ForeignFrameBase up names its thread and index in that record;
      the references of such a frame's scopes start at ForeignRefBase, three
      per frame (Locals, Arguments, Globals).  Other frame ids keep their
      meaning.
    * an unknown thread id (or id 0) is an error response; a fibre that
      SelectFibre refuses gives an empty frame list (totalFrames 0), an
      empty scope list is not sent, and its variables are empty.
    * without a fibre table threadId is ignored, as before.

  Custom request pdrFibres (fibre table only; "no fibre table" otherwise).
  Arguments, all optional:
    state    one of ready, running, sleeping, blocked, switched, done,
             failed, cancelled; absent means every fibre in use
    offset   index of the first match to return (default 0)
    limit    matches to return, 1 to 1000 (default: the threadCap value)
  Response body:
    fibres   array of objects with the fields id, name, state and index
             (id is the thread id)
    total    number of fibres that match the state filter
    offset, limit   the values used
}
unit dap_session;

interface

uses
  Classes, SysUtils, Generics.Collections, Json.Types, Json.Reader, pdr_ports,
  pdr_fibres, dap_backend;

type
  TDapSend = procedure(const AJson: String) of object;

  { What EnterThread found for a thread: selected, selected but without
    frames (a fibre SelectFibre refuses), or no such thread }
  TThreadEntry = (teReady, teEmpty, teUnknown);

  TDapSession = class
  private
    FBackend: IDebugBackend;
    FSend: TDapSend;
    FSeq: Int;
    FStopOnEntry: Boolean;
    FThreadCap: Int;
    FLaunched: Boolean;
    FFinished: Boolean;
    { Breakpoint handles per source path, replaced by each setBreakpoints. }
    FBreakpoints: TDictionary<string, TList<Int>>;
    FLock: TCriticalSection;
    { The thread and index of each frame given a foreign frame id since the
      last stop; the position is the frame id minus ForeignFrameBase }
    FForeignTid: TList<Int>;
    FForeignIdx: TList<Int>;
    procedure Send(AMessage: TJSONObject);
    procedure Respond(ARequest: TJSONObject; ABody: TJSONObject);
    procedure Fail(ARequest: TJSONObject; const AMessage: String);
    procedure Event(const AName: String; ABody: TJSONObject);
    procedure ReportStop(const AStop: TStopInfo);
    procedure DoInitialize(R: TJSONObject);
    procedure DoLaunch(R: TJSONObject);
    procedure DoSetBreakpoints(R: TJSONObject);
    procedure DoConfigurationDone(R: TJSONObject);
    procedure DoThreads(R: TJSONObject);
    procedure DoPdrFibres(R: TJSONObject);
    procedure DoStackTrace(R: TJSONObject);
    procedure DoScopes(R: TJSONObject);
    procedure DoVariables(R: TJSONObject);
    procedure DoEvaluate(R: TJSONObject);
    procedure DoExecution(R: TJSONObject; const ACommand: String);
    procedure DoDisconnect(R: TJSONObject);
    procedure DoSetExceptionBreakpoints(R: TJSONObject);
    procedure DoPause(R: TJSONObject);
    function TableReady: Boolean;
    function StopThread: Int;
    function EnterThread(ATid: Int; out APrev: UInt64; out AError: String): TThreadEntry;
    procedure LeaveThread(APrev: UInt64);
    function ForeignFrameId(ATid, AIndex: Int): Int;
    function ForeignPosition(AFrameId: Int): Int;
    function FramesOfThread(ATid: Int; out AFrames: TStackFrameArray; out AError: String): Boolean;
    function LocalsOfThread(ATid, AIndex: Int; AGlobals: Boolean; out AVars: TVariableValueArray;
      out AError: String): Boolean;
    function EvaluateOfThread(ATid, AIndex: Int; const AExpr: String; out AValue: TVariableValue;
      out AError: String): Boolean;
  public
    constructor Create(ABackend: IDebugBackend; ASend: TDapSend);
    destructor Destroy; override;
    { Handle one request (a JSON object). }
    procedure Handle(const ARequest: String);
    { Called on the reader thread while another request may be running:
      handles ARequest now and returns True when it is a pause, else
      returns False and leaves it for Handle. }
    function HandleWhileRunning(const ARequest: String): Boolean;
    { A disconnect or terminate request has been handled. }
    property Finished: Boolean read FFinished;
  end;

{ The threads list for a fibre table, as the threads response gives it
  (see the unit comment).  AOmitted is the number of parked fibres left
  out by ACap; the summary entry is appended when it is above 0.  The
  caller frees the array. }
function FibreThreads(ATable: IFibreTable; ACap: Int; out AOmitted: Int): TJSONArray;

implementation

const
  GlobalsReference = 1000000;
  ArgumentsReference = 2000000;
  DefaultThreadCap = 100;
  MaxFibrePage = 1000;
  SummaryThreadId = 0;
  { First id of the OS-thread range (see the unit comment) }
  OsThreadIdBase = 1073741824;
  { First frame id of a frame on a thread other than the stop thread, and
    the first variables reference of such a frame (three per frame) }
  ForeignFrameBase = 4000000000;
  ForeignRefBase = 8000000000;

function Args(R: TJSONObject): TJSONObject;
var
  D: TJSONData;
begin
  D := R.Find('arguments');
  if (D <> nil) and (D.JSONType = jtObject) then
    Result := TJSONObject(D)
  else
    Result := nil;
end;

function JStr(O: TJSONObject; const AName: String): String;
var
  D: TJSONData;
begin
  Result := '';
  if O = nil then
    Exit;
  D := O.Find(AName);
  if (D <> nil) and (D.JSONType = jtString) then
    Result := D.AsString;
end;

function JInt(O: TJSONObject; const AName: String; ADefault: Int): Int;
var
  D: TJSONData;
begin
  Result := ADefault;
  if O = nil then
    Exit;
  D := O.Find(AName);
  if (D <> nil) and (D.JSONType = jtNumber) then
    Result := D.AsInt64;
end;

function JBool(O: TJSONObject; const AName: String): Boolean;
var
  D: TJSONData;
begin
  Result := False;
  if O = nil then
    Exit;
  D := O.Find(AName);
  if (D <> nil) and (D.JSONType = jtBoolean) then
    Result := D.AsBoolean;
end;

{ True when the fibre table entry is in use }
function InUse(const E: TFibreEntry): Boolean;
begin
  Result := (E.Id <> 0) and (E.State <> FIBRE_STATE_FREE);
end;

{ True for the states that are listed as parked threads }
function IsParked(const E: TFibreEntry): Boolean;
begin
  Result := InUse(E) and ((E.State = FIBRE_STATE_READY) or
    (E.State = FIBRE_STATE_SLEEPING) or (E.State = FIBRE_STATE_BLOCKED) or
    (E.State = FIBRE_STATE_SWITCHED));
end;

function FibreStateName(AState: UInt32): String;
begin
  case AState of
    FIBRE_STATE_FREE: Result := 'free';
    FIBRE_STATE_READY: Result := 'ready';
    FIBRE_STATE_RUNNING: Result := 'running';
    FIBRE_STATE_SLEEPING: Result := 'sleeping';
    FIBRE_STATE_BLOCKED: Result := 'blocked';
    FIBRE_STATE_DONE: Result := 'done';
    FIBRE_STATE_FAILED: Result := 'failed';
    FIBRE_STATE_CANCELLED: Result := 'cancelled';
    FIBRE_STATE_SWITCHED: Result := 'switched';
  else
    Result := 'unknown';
  end;
end;

{ The state number for a pdrFibres state name; False when unknown }
function FibreStateCode(const AName: String; out AState: UInt32): Boolean;
var
  I: UInt32;
begin
  Result := False;
  for I := FIBRE_STATE_FREE to FIBRE_STATE_SWITCHED do
    if FibreStateName(I) = AName then
    begin
      AState := I;
      Result := True;
      Exit;
    end;
end;

function FibreThreadObj(ATable: IFibreTable; const E: TFibreEntry): TJSONObject;
var
  Name: String;
begin
  Name := ATable.FibreName(E);
  if Name = '' then
    Name := 'fibre ' + IntToStr(Int(E.Id));
  Result := TJSONObject.Create();
  Result.Add('id', Int(E.Id));
  Result.Add('name', Name);
end;

function FibreThreads(ATable: IFibreTable; ACap: Int; out AOmitted: Int): TJSONArray;
var
  I, N, Shown: Int;
  E: TFibreEntry;
  B: TJSONObject;
  OsThread, Ctx: UInt64;
begin
  Result := TJSONArray.Create();
  AOmitted := 0;
  Shown := 0;
  N := ATable.FibreCount();
  for I := 0 to N - 1 do
    if ATable.GetFibre(I, E) and InUse(E) and (E.State = FIBRE_STATE_RUNNING) then
      Result.Add(FibreThreadObj(ATable, E));
  for I := 0 to ATable.ThreadCount() - 1 do
    if ATable.ThreadEntry(I, OsThread, Ctx) and (Ctx = 0) then
    begin
      B := TJSONObject.Create();
      B.Add('id', OsThreadIdBase + I);
      B.Add('name', 'OS thread ' + IntToStr(Int(OsThread)));
      Result.Add(B);
    end;
  for I := 0 to N - 1 do
    if ATable.GetFibre(I, E) and IsParked(E) then
    begin
      if Shown < ACap then
      begin
        Result.Add(FibreThreadObj(ATable, E));
        Shown := Shown + 1;
      end
      else
        AOmitted := AOmitted + 1;
    end;
  if AOmitted > 0 then
  begin
    B := TJSONObject.Create();
    B.Add('id', SummaryThreadId);
    B.Add('name', IntToStr(AOmitted) + ' more parked fibres not listed; ' +
      'request pdrFibres to list them');
    Result.Add(B);
  end;
end;

constructor TDapSession.Create(ABackend: IDebugBackend; ASend: TDapSend);
begin
  inherited Create();
  FBackend := ABackend;
  FSend := ASend;
  FThreadCap := DefaultThreadCap;
  FBreakpoints := TDictionary<string, TList<Int>>.Create();
  FLock := TCriticalSection.Create();
  FForeignTid := TList<Int>.Create();
  FForeignIdx := TList<Int>.Create();
end;

destructor TDapSession.Destroy;
begin
  FForeignTid.Free();
  FForeignIdx.Free();
  FBreakpoints.Free();
  FLock.Free();
  inherited Destroy();
end;

procedure TDapSession.Send(AMessage: TJSONObject);
begin
  { The reader thread answers pause while the main thread may be sending. }
  FLock.Enter();
  try
    Inc(FSeq);
    AMessage.Add('seq', FSeq);
    FSend(AMessage.AsJSON());
  finally
    FLock.Leave();
    AMessage.Free();
  end;
end;

procedure TDapSession.Respond(ARequest: TJSONObject; ABody: TJSONObject);
var
  M: TJSONObject;
begin
  M := TJSONObject.Create();
  M.Add('type', 'response');
  M.Add('request_seq', JInt(ARequest, 'seq', 0));
  M.Add('success', True);
  M.Add('command', JStr(ARequest, 'command'));
  if ABody <> nil then
    M.Add('body', ABody);
  Send(M);
end;

procedure TDapSession.Fail(ARequest: TJSONObject; const AMessage: String);
var
  M: TJSONObject;
begin
  M := TJSONObject.Create();
  M.Add('type', 'response');
  M.Add('request_seq', JInt(ARequest, 'seq', 0));
  M.Add('success', False);
  M.Add('command', JStr(ARequest, 'command'));
  M.Add('message', AMessage);
  Send(M);
end;

procedure TDapSession.Event(const AName: String; ABody: TJSONObject);
var
  M: TJSONObject;
begin
  M := TJSONObject.Create();
  M.Add('type', 'event');
  M.Add('event', AName);
  if ABody <> nil then
    M.Add('body', ABody);
  Send(M);
end;

procedure TDapSession.ReportStop(const AStop: TStopInfo);
var
  B: TJSONObject;
begin
  { Frame ids given out before this stop are not valid after it }
  FForeignTid.Clear();
  FForeignIdx.Clear();
  { The engine's explanation of a step that ended early goes to the console
    first, so it precedes the stopped event it explains (or the exit) }
  if AStop.StepMessage <> '' then
  begin
    B := TJSONObject.Create();
    B.Add('category', 'console');
    B.Add('output', AStop.StepMessage + #10);
    Event('output', B);
  end;
  if AStop.Reason = srExited then
  begin
    B := TJSONObject.Create();
    B.Add('exitCode', AStop.ExitCode);
    Event('exited', B);
    Event('terminated', nil);
    Exit;
  end;
  B := TJSONObject.Create();
  case AStop.Reason of
    srEntry: B.Add('reason', 'entry');
    srBreakpoint: B.Add('reason', 'breakpoint');
    srStep: B.Add('reason', 'step');
    srException: B.Add('reason', 'exception');
    srPause: B.Add('reason', 'pause');
  end;
  if AStop.Text <> '' then
    B.Add('text', AStop.Text)
  else if AStop.StepMessage <> '' then
    B.Add('text', AStop.StepMessage);
  B.Add('threadId', StopThread());
  B.Add('allThreadsStopped', True);
  Event('stopped', B);
end;

procedure TDapSession.DoInitialize(R: TJSONObject);
var
  B, F: TJSONObject;
  L: TJSONArray;
begin
  B := TJSONObject.Create();
  B.Add('supportsConfigurationDoneRequest', True);
  B.Add('supportsConditionalBreakpoints', True);
  B.Add('supportsEvaluateForHovers', True);
  B.Add('supportsTerminateRequest', True);
  F := TJSONObject.Create();
  F.Add('filter', 'raised');
  F.Add('label', 'Raised exceptions');
  F.Add('default', True);
  L := TJSONArray.Create();
  L.Add(F);
  B.Add('exceptionBreakpointFilters', L);
  Respond(R, B);
end;

procedure TDapSession.DoLaunch(R: TJSONObject);
var
  A: TJSONObject;
  D: TJSONData;
  ProgArgs: array of String;
  I: Int;
  Err: String;
begin
  A := Args(R);
  if JStr(A, 'program') = '' then
  begin
    Fail(R, 'launch needs a "program"');
    Exit;
  end;
  SetLength(ProgArgs, 0);
  if A <> nil then
  begin
    D := A.Find('args');
    if (D <> nil) and (D.JSONType = jtArray) then
    begin
      SetLength(ProgArgs, D.Count);
      for I := 0 to D.Count - 1 do
        ProgArgs[I] := TJSONArray(D).Items[I].AsString;
    end;
  end;
  FStopOnEntry := JBool(A, 'stopOnEntry');
  FThreadCap := JInt(A, 'threadCap', DefaultThreadCap);
  if FThreadCap < 0 then
    FThreadCap := 0;
  if not FBackend.Launch(JStr(A, 'program'), ProgArgs, JStr(A, 'cwd'), Err) then
  begin
    Fail(R, Err);
    Exit;
  end;
  FLaunched := True;
  Respond(R, nil);
  Event('initialized', nil);
end;

procedure TDapSession.DoSetBreakpoints(R: TJSONObject);
var
  A, Src, Bp, Out_: TJSONObject;
  D: TJSONData;
  Path: String;
  I, H: Int;
  Handles: TList<Int>;
  Res: TBreakpointResult;
  List: TJSONArray;
  B: TJSONObject;
begin
  A := Args(R);
  Src := nil;
  if A <> nil then
  begin
    D := A.Find('source');
    if (D <> nil) and (D.JSONType = jtObject) then
      Src := TJSONObject(D);
  end;
  Path := JStr(Src, 'path');
  if Path = '' then
  begin
    Fail(R, 'setBreakpoints needs source.path');
    Exit;
  end;
  { Replace the file's breakpoints. }
  Handles := nil;
  if FBreakpoints.TryGetValue(Path, Handles) then
  begin
    for I := 0 to Handles.Count - 1 do
      FBackend.ClearBreakpoint(Handles[I]);
    Handles.Clear();
  end
  else
  begin
    Handles := TList<Int>.Create();
    FBreakpoints.Add(Path, Handles);
  end;
  List := TJSONArray.Create();
  D := nil;
  if A <> nil then
    D := A.Find('breakpoints');
  if (D <> nil) and (D.JSONType = jtArray) then
    for I := 0 to D.Count - 1 do
    begin
      if TJSONArray(D).Items[I].JSONType <> jtObject then
        Continue;
      Bp := TJSONObject(TJSONArray(D).Items[I]);
      Res := FBackend.SetBreakpoint(Path, JInt(Bp, 'line', 0), JStr(Bp, 'condition'));
      Out_ := TJSONObject.Create();
      Out_.Add('verified', Res.Verified);
      Out_.Add('line', Res.Line);
      if Res.Verified then
      begin
        H := Res.Handle;
        Out_.Add('id', H);
        Handles.Add(H);
      end;
      if Res.Message <> '' then
        Out_.Add('message', Res.Message);
      List.Add(Out_);
    end;
  B := TJSONObject.Create();
  B.Add('breakpoints', List);
  Respond(R, B);
end;

procedure TDapSession.DoConfigurationDone(R: TJSONObject);
begin
  Respond(R, nil);
  if not FLaunched then
    Exit;
  if FStopOnEntry then
    ReportStop(StopInfo(srEntry))
  else
    ReportStop(FBackend.Resume());
end;

procedure TDapSession.DoThreads(R: TJSONObject);
var
  B, T: TJSONObject;
  L: TJSONArray;
  Table: IFibreTable;
  Omitted: Int;
begin
  L := nil;
  Table := FBackend.FibreTable();
  if (Table <> nil) and (Table.Status() = ftsOk) then
  begin
    L := FibreThreads(Table, FThreadCap, Omitted);
    if L.Count = 0 then
    begin
      L.Free();
      L := nil;
    end;
  end;
  if L = nil then
  begin
    T := TJSONObject.Create();
    T.Add('id', 1);
    T.Add('name', 'main');
    L := TJSONArray.Create();
    L.Add(T);
  end;
  B := TJSONObject.Create();
  B.Add('threads', L);
  Respond(R, B);
end;

procedure TDapSession.DoPdrFibres(R: TJSONObject);
var
  Table: IFibreTable;
  A, B, O: TJSONObject;
  L: TJSONArray;
  StateName: String;
  Filter: Boolean;
  WantState: UInt32;
  Offset, Limit, I, Matched: Int;
  E: TFibreEntry;
begin
  Table := FBackend.FibreTable();
  if (Table = nil) or (Table.Status() <> ftsOk) then
  begin
    Fail(R, 'no fibre table');
    Exit;
  end;
  A := Args(R);
  StateName := JStr(A, 'state');
  Filter := StateName <> '';
  if Filter and not FibreStateCode(StateName, WantState) then
  begin
    Fail(R, 'unknown fibre state: ' + StateName);
    Exit;
  end;
  Offset := JInt(A, 'offset', 0);
  if Offset < 0 then
    Offset := 0;
  Limit := JInt(A, 'limit', DefaultThreadCap);
  if Limit < 1 then
    Limit := 1;
  if Limit > MaxFibrePage then
    Limit := MaxFibrePage;
  L := TJSONArray.Create();
  Matched := 0;
  for I := 0 to Table.FibreCount() - 1 do
    if Table.GetFibre(I, E) and InUse(E) and ((not Filter) or (E.State = WantState)) then
    begin
      if (Matched >= Offset) and (L.Count < Limit) then
      begin
        O := FibreThreadObj(Table, E);
        O.Add('state', FibreStateName(E.State));
        O.Add('index', E.Index);
        L.Add(O);
      end;
      Matched := Matched + 1;
    end;
  B := TJSONObject.Create();
  B.Add('fibres', L);
  B.Add('total', Matched);
  B.Add('offset', Offset);
  B.Add('limit', Limit);
  Respond(R, B);
end;

{ True when a fibre table is attached and readable }
function TDapSession.TableReady: Boolean;
var
  T: IFibreTable;
begin
  T := FBackend.FibreTable();
  Result := (T <> nil) and (T.Status() = ftsOk);
end;

{ The thread id of the stop (see the unit comment): a fibre whose context
  is active on the stop thread, else the OS thread's range id, else 1 }
function TDapSession.StopThread: Int;
var
  Table: IFibreTable;
  Tid, Ctx, OsT, Ctx2: UInt64;
  I, N: Int;
  E: TFibreEntry;
begin
  Result := 1;
  if not TableReady() then
    Exit;
  Table := FBackend.FibreTable();
  Tid := FBackend.StopThreadId();
  if Tid = 0 then
    Exit;
  Ctx := Table.CurrentContextOfThread(Tid);
  if Ctx = 0 then
  begin
    for I := 0 to Table.ThreadCount() - 1 do
      if Table.ThreadEntry(I, OsT, Ctx2) and (OsT = Tid) then
      begin
        Result := OsThreadIdBase + I;
        Exit;
      end;
    Exit;
  end;
  N := Table.FibreCount();
  for I := 0 to N - 1 do
    if Table.GetFibre(I, E) and InUse(E) and (E.Context = Ctx) then
    begin
      Result := Int(E.Id);
      Exit;
    end;
end;

{ Select the frames of thread ATid: a fibre id, or an OS-thread range id.
  The previous selection is returned in APrev and must be given back to
  LeaveThread. }
function TDapSession.EnterThread(ATid: Int; out APrev: UInt64; out AError: String): TThreadEntry;
var
  Table: IFibreTable;
  E: TFibreEntry;
  OsT, Ctx: UInt64;
  Pos: Int;
begin
  Result := teUnknown;
  AError := 'unknown thread id ' + IntToStr(ATid);
  APrev := FBackend.SelectedFibreId();
  Table := FBackend.FibreTable();
  if ATid >= OsThreadIdBase then
  begin
    Pos := ATid - OsThreadIdBase;
    if not Table.ThreadEntry(Pos, OsT, Ctx) or (Ctx <> 0) then
      Exit;
    AError := '';
    { The stop thread's own frames: the default selection }
    if (OsT <> 0) and (OsT = FBackend.StopThreadId()) then
    begin
      if FBackend.SelectFibre(UInt64(0)) then
        Result := teReady;
    end
    else
      Result := teEmpty;
    Exit;
  end;
  if (ATid > 0) and Table.EntryByID(UInt64(ATid), E) and InUse(E) then
  begin
    AError := '';
    if FBackend.SelectFibre(UInt64(ATid)) then
      Result := teReady
    else
      Result := teEmpty;
  end;
end;

{ Give back the selection that EnterThread replaced }
procedure TDapSession.LeaveThread(APrev: UInt64);
begin
  if not FBackend.SelectFibre(APrev) then
    FBackend.SelectFibre(UInt64(0));
end;

{ The frame id of frame AIndex of thread ATid; the frame is recorded }
function TDapSession.ForeignFrameId(ATid, AIndex: Int): Int;
begin
  FForeignTid.Add(ATid);
  FForeignIdx.Add(AIndex);
  Result := ForeignFrameBase + FForeignTid.Count - 1;
end;

{ The record position of a foreign frame id, or -1 when it is not one }
function TDapSession.ForeignPosition(AFrameId: Int): Int;
begin
  Result := -1;
  if (AFrameId >= ForeignFrameBase) and (AFrameId - ForeignFrameBase < FForeignTid.Count) then
    Result := AFrameId - ForeignFrameBase;
end;

{ The frames of thread ATid; ATid -1 is the current selection.  False with
  AError for an unknown thread. }
function TDapSession.FramesOfThread(ATid: Int; out AFrames: TStackFrameArray;
  out AError: String): Boolean;
var
  Prev: UInt64;
  Entry: TThreadEntry;
begin
  Result := True;
  AFrames := nil;
  AError := '';
  if (ATid < 0) or not TableReady() then
  begin
    AFrames := FBackend.Frames();
    Exit;
  end;
  Entry := EnterThread(ATid, Prev, AError);
  if Entry = teUnknown then
    Exit(False);
  try
    if Entry = teReady then
      AFrames := FBackend.Frames();
  finally
    LeaveThread(Prev);
  end;
end;

{ The locals, or the globals, seen from frame AIndex of thread ATid; ATid
  -1 is the current selection.  False with AError for an unknown thread. }
function TDapSession.LocalsOfThread(ATid, AIndex: Int; AGlobals: Boolean;
  out AVars: TVariableValueArray; out AError: String): Boolean;
var
  Prev: UInt64;
  Entry: TThreadEntry;
begin
  Result := True;
  AVars := nil;
  AError := '';
  if (ATid < 0) or not TableReady() then
  begin
    if AGlobals then
      AVars := FBackend.Globals()
    else
      AVars := FBackend.Locals(AIndex);
    Exit;
  end;
  Entry := EnterThread(ATid, Prev, AError);
  if Entry = teUnknown then
    Exit(False);
  try
    if Entry = teReady then
    begin
      if AGlobals then
        AVars := FBackend.Globals()
      else
        AVars := FBackend.Locals(AIndex);
    end;
  finally
    LeaveThread(Prev);
  end;
end;

{ Evaluate in frame AIndex of thread ATid; ATid -1 is the current
  selection.  False with AError for an unknown thread. }
function TDapSession.EvaluateOfThread(ATid, AIndex: Int; const AExpr: String;
  out AValue: TVariableValue; out AError: String): Boolean;
var
  Prev: UInt64;
  Entry: TThreadEntry;
begin
  Result := True;
  AError := '';
  AValue.IsValid := False;
  if (ATid < 0) or not TableReady() then
  begin
    AValue := FBackend.Evaluate(AIndex, AExpr);
    Exit;
  end;
  Entry := EnterThread(ATid, Prev, AError);
  if Entry = teUnknown then
    Exit(False);
  try
    if Entry = teReady then
      AValue := FBackend.Evaluate(AIndex, AExpr);
  finally
    LeaveThread(Prev);
  end;
end;

procedure TDapSession.DoStackTrace(R: TJSONObject);
var
  Frames: TStackFrameArray;
  L: TJSONArray;
  F, Src, B: TJSONObject;
  I, Tid: Int;
  Err: String;
begin
  { threadId is used only with a fibre table; the stop thread keeps the
    default frame ids }
  Tid := -1;
  if TableReady() then
  begin
    Tid := JInt(Args(R), 'threadId', -1);
    if Tid = StopThread() then
      Tid := -1;
  end;
  if not FramesOfThread(Tid, Frames, Err) then
  begin
    Fail(R, Err);
    Exit;
  end;
  L := TJSONArray.Create();
  for I := 0 to High(Frames) do
  begin
    F := TJSONObject.Create();
    if Tid >= 0 then
      F.Add('id', ForeignFrameId(Tid, I))
    else
      F.Add('id', I);
    F.Add('name', Frames[I].FunctionName);
    if Frames[I].HasLine then
    begin
      Src := TJSONObject.Create();
      Src.Add('name', ExtractFileName(Frames[I].FileName));
      Src.Add('path', Frames[I].FileName);
      F.Add('source', Src);
      F.Add('line', Frames[I].LineNumber);
    end
    else
      F.Add('line', 0);
    F.Add('column', 1);
    F.Add('instructionPointerReference', '0x' + IntToHex(Frames[I].Address, 16));
    L.Add(F);
  end;
  B := TJSONObject.Create();
  B.Add('stackFrames', L);
  B.Add('totalFrames', Length(Frames));
  Respond(R, B);
end;

procedure TDapSession.DoScopes(R: TJSONObject);
var
  S, B: TJSONObject;
  L: TJSONArray;
  Frame, Pos, ArgsRef, LocalsRef, GlobalsRef: Int;
begin
  Frame := JInt(Args(R), 'frameId', 0);
  if Frame >= ForeignFrameBase then
  begin
    Pos := ForeignPosition(Frame);
    if Pos < 0 then
    begin
      Fail(R, 'unknown frame id ' + IntToStr(Frame));
      Exit;
    end;
    LocalsRef := ForeignRefBase + 3 * Pos;
    ArgsRef := LocalsRef + 1;
    GlobalsRef := LocalsRef + 2;
  end
  else
  begin
    ArgsRef := ArgumentsReference + Frame;
    LocalsRef := Frame + 1;
    GlobalsRef := GlobalsReference;
  end;
  L := TJSONArray.Create();
  S := TJSONObject.Create();
  S.Add('name', 'Arguments');
  S.Add('presentationHint', 'arguments');
  S.Add('variablesReference', ArgsRef);
  S.Add('expensive', False);
  L.Add(S);
  S := TJSONObject.Create();
  S.Add('name', 'Locals');
  S.Add('presentationHint', 'locals');
  S.Add('variablesReference', LocalsRef);
  S.Add('expensive', False);
  L.Add(S);
  S := TJSONObject.Create();
  S.Add('name', 'Globals');
  S.Add('variablesReference', GlobalsRef);
  S.Add('expensive', False);
  L.Add(S);
  B := TJSONObject.Create();
  B.Add('scopes', L);
  Respond(R, B);
end;

procedure TDapSession.DoVariables(R: TJSONObject);
var
  Ref, I, Pos, Tid, Index, Kind: Int;
  Arguments, Globals, Ok: Boolean;
  Vars: TVariableValueArray;
  L: TJSONArray;
  V, B: TJSONObject;
  Err: String;
begin
  Ref := JInt(Args(R), 'variablesReference', 0);
  L := TJSONArray.Create();
  Vars := nil;
  Arguments := False;
  Globals := False;
  Ok := True;
  if Ref >= ForeignRefBase then
  begin
    Pos := (Ref - ForeignRefBase) div 3;
    Kind := (Ref - ForeignRefBase) mod 3;
    if (Pos < 0) or (Pos >= FForeignTid.Count) then
    begin
      L.Free();
      Fail(R, 'unknown variables reference ' + IntToStr(Ref));
      Exit;
    end;
    Tid := FForeignTid[Pos];
    Index := FForeignIdx[Pos];
    Arguments := Kind = 1;
    Globals := Kind = 2;
    Ok := LocalsOfThread(Tid, Index, Globals, Vars, Err);
  end
  else if Ref > 0 then
  begin
    { A frame's parameters (Arguments) and its other locals (Locals) are
      one list from the engine, split by IsParameter. }
    Arguments := Ref >= ArgumentsReference;
    Globals := Ref = GlobalsReference;
    if Globals then
      Vars := FBackend.Globals()
    else if Arguments then
      Vars := FBackend.Locals(Ref - ArgumentsReference)
    else
      Vars := FBackend.Locals(Ref - 1);
  end;
  if not Ok then
  begin
    L.Free();
    Fail(R, Err);
    Exit;
  end;
  for I := 0 to High(Vars) do
  begin
    if Globals or (Vars[I].IsParameter = Arguments) then
    begin
      V := TJSONObject.Create();
      V.Add('name', Vars[I].Name);
      if Vars[I].IsValid then
        V.Add('value', Vars[I].Value)
      else
        V.Add('value', '<unavailable>');
      V.Add('type', Vars[I].TypeName);
      V.Add('variablesReference', 0);
      L.Add(V);
    end;
  end;
  B := TJSONObject.Create();
  B.Add('variables', L);
  Respond(R, B);
end;

procedure TDapSession.DoEvaluate(R: TJSONObject);
var
  V: TVariableValue;
  B: TJSONObject;
  Frame, Pos: Int;
  Expr, Err: String;
begin
  Frame := JInt(Args(R), 'frameId', 0);
  Expr := JStr(Args(R), 'expression');
  if Frame >= ForeignFrameBase then
  begin
    Pos := ForeignPosition(Frame);
    if Pos < 0 then
    begin
      Fail(R, 'unknown frame id ' + IntToStr(Frame));
      Exit;
    end;
    if not EvaluateOfThread(FForeignTid[Pos], FForeignIdx[Pos], Expr, V, Err) then
    begin
      Fail(R, Err);
      Exit;
    end;
  end
  else
    V := FBackend.Evaluate(Frame, Expr);
  if not V.IsValid then
  begin
    Fail(R, 'cannot evaluate ' + Expr);
    Exit;
  end;
  B := TJSONObject.Create();
  B.Add('result', V.Value);
  B.Add('type', V.TypeName);
  B.Add('variablesReference', 0);
  Respond(R, B);
end;

procedure TDapSession.DoExecution(R: TJSONObject; const ACommand: String);
var
  B: TJSONObject;
begin
  if ACommand = 'continue' then
  begin
    B := TJSONObject.Create();
    B.Add('allThreadsContinued', True);
    Respond(R, B);
    ReportStop(FBackend.Resume());
  end
  else
  begin
    Respond(R, nil);
    if ACommand = 'next' then
      ReportStop(FBackend.StepOver())
    else if ACommand = 'stepIn' then
      ReportStop(FBackend.StepIn())
    else
      ReportStop(FBackend.StepOut());
  end;
end;

procedure TDapSession.DoSetExceptionBreakpoints(R: TJSONObject);
var
  D: TJSONData;
  I: Int;
  Catch: Boolean;
begin
  Catch := False;
  if Args(R) <> nil then
  begin
    D := Args(R).Find('filters');
    if (D <> nil) and (D.JSONType = jtArray) then
      for I := 0 to D.Count - 1 do
        if TJSONArray(D).Items[I].AsString = 'raised' then
          Catch := True;
  end;
  FBackend.SetCatchExceptions(Catch);
  Respond(R, nil);
end;

procedure TDapSession.DoPause(R: TJSONObject);
begin
  FBackend.Pause();
  Respond(R, nil);
end;

function TDapSession.HandleWhileRunning(const ARequest: String): Boolean;
var
  D: TJSONData;
begin
  Result := False;
  try
    D := GetJSON(ARequest);
  except
    on E: Exception do
      Exit;
  end;
  try
    if (D.JSONType = jtObject) and (JStr(TJSONObject(D), 'type') = 'request')
      and (JStr(TJSONObject(D), 'command') = 'pause') then
    begin
      DoPause(TJSONObject(D));
      Result := True;
    end;
  finally
    D.Free();
  end;
end;

procedure TDapSession.DoDisconnect(R: TJSONObject);
begin
  if FLaunched then
    FBackend.Terminate();
  FLaunched := False;
  Respond(R, nil);
  FFinished := True;
end;

procedure TDapSession.Handle(const ARequest: String);
var
  D: TJSONData;
  R: TJSONObject;
  Cmd: String;
begin
  try
    D := GetJSON(ARequest);
  except
    on E: Exception do
      Exit;
  end;
  try
    if D.JSONType <> jtObject then
      Exit;
    R := TJSONObject(D);
    if JStr(R, 'type') <> 'request' then
      Exit;
    Cmd := JStr(R, 'command');
    try
      if Cmd = 'initialize' then DoInitialize(R)
      else if Cmd = 'launch' then DoLaunch(R)
      else if Cmd = 'setBreakpoints' then DoSetBreakpoints(R)
      else if Cmd = 'setExceptionBreakpoints' then DoSetExceptionBreakpoints(R)
      else if Cmd = 'pause' then DoPause(R)
      else if Cmd = 'configurationDone' then DoConfigurationDone(R)
      else if Cmd = 'threads' then DoThreads(R)
      else if Cmd = 'pdrFibres' then DoPdrFibres(R)
      else if Cmd = 'stackTrace' then DoStackTrace(R)
      else if Cmd = 'scopes' then DoScopes(R)
      else if Cmd = 'variables' then DoVariables(R)
      else if Cmd = 'evaluate' then DoEvaluate(R)
      else if (Cmd = 'continue') or (Cmd = 'next') or (Cmd = 'stepIn') or (Cmd = 'stepOut') then
        DoExecution(R, Cmd)
      else if (Cmd = 'disconnect') or (Cmd = 'terminate') then DoDisconnect(R)
      else
        Fail(R, 'unsupported request: ' + Cmd);
    except
      on E: Exception do
        Fail(R, E.ClassName + ': ' + E.Message);
    end;
  finally
    D.Free();
  end;
end;

end.
