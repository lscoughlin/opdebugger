{
  Fibre Table Reader Unit Tests

  Copyright (c) 2026 Graeme Geldenhuys

  SPDX-License-Identifier: BSD-3-Clause

  Builds fibre tables in memory with TFakeFibreTable (the real version 1
  layout) and checks TFibreTableReader: fibres in different states, lazy
  reads of thousands of fibres (the reads are counted), the per-thread
  table, slot block bases, an unknown version, a missing or damaged header,
  a locator with no table address, and invalidation.  Also checks the
  fibre-local (OPDF LocationExpr = 6) resolution in TTypeSystem against the
  fake table: the current context of a thread, a selected parked fibre, the
  no-context text, a missing table or template address, the slide
  independence of the offset, and that a LocationExpr = 4 variable is
  unchanged.  Also checks the engine's call stack from a register set
  (TDebuggerEngine, with a fake controller, debug-info reader and x86-64
  architecture adapter): a parked fibre's saved frame chain, the stop at the
  entry trampoline and at the fibre's stack bounds, a fibre that never ran,
  a running fibre on the stop thread, the refusals of SelectFibre, kind 6
  variables through the engine, the unchanged stack of the stopped thread,
  and the stop thread id.  The step tests (TestStepOverPark) drive
  StepLine, StepOut and StepInto over a scripted controller: a step over a
  parking call skips a stop in another fibre, stops in the fibre it started
  in on another OS thread, reports a fibre that ended, and behaves as before
  without a table.  The watchpoint tests (TestWatchFibreSlot) check which
  watched bytes lie in a fibre's slot block (the block ends are exact), that
  SetWatch warns only for a fibre-local watch inside a block, and that
  nothing is checked or read without a table.  Exit code 0 when every check
  passes.
}
program test_fibre_table;

uses
  SysUtils, opdf_types, pdr_ports, pdr_fibres, pdr_typesys, pdr_engine;

type
  { A debug-info reader that knows one variable (Known: 'Counter' in the
    tests, TypeID 1, an Integer) and one type.  Every other query finds
    nothing.  Only the queries TTypeSystem makes for a variable matter. }
  TFakeDebugInfo = class(TObject, IDebugInfoReader)
  public
    Known: TVariableInfo;
    { Routines FindFunctionByAddress knows: [Lo, Hi) and a name }
    FuncLo: array[0..7] of UInt64;
    FuncHi: array[0..7] of UInt64;
    FuncName: array[0..7] of String;
    FuncCount: Int;
    HasLocator: Boolean;
    Loc: TFibreTableLocator;
    { Source lines of one routine: LineAddr[i] starts line LineNo[i];
      they cover [LineLo, LineHi) of file 'w.pas' }
    LineAddr: array[0..7] of UInt64;
    LineNo: array[0..7] of UInt32;
    LineCount: Int;
    LineLo, LineHi: UInt64;
    { The address FindRuntimeHelper gives for the raise hook (0: none) }
    RaiseAddr: UInt64;
    procedure AddLine(AAddr: UInt64; ANo: UInt32);
    procedure AddFunc(ALo, AHi: UInt64; const AName: String);
    function Load(const BinaryPath: String): Boolean;
    function FindVariable(const Name: String; out VarInfo: TVariableInfo): Boolean;
    function FindVariableWithScope(const Name: String; RIP: UInt64;
      out VarInfo: TVariableInfo): Boolean;
    function FindType(TypeID: TTypeID; out TypeInfo: TTypeInfo): Boolean;
    function GetGlobalVariables: TStringArray;
    function GetTargetArch: TTargetArch;
    function GetPointerSize: Byte;
    function DynArrayLen32: Boolean;
    function DynArrayLen64: Boolean;
    function FindAddressByLine(const FileName: String; LineNum: UInt32;
      out Address: UInt64): Boolean;
    function FindLineByAddress(Address: UInt64; out LineInfo: TLineInfo): Boolean;
    function GetFileLineEntries(const FileName: String): TLineInfoArray;
    function FindFunctionByAddress(Address: UInt64; out FuncInfo: TFunctionInfo): Boolean;
    function GetScopeLocals(RIP: UInt64): TVariableInfoArray;
    function GetScopeLocalsWithParents(RIP: UInt64): TVariableInfoArray;
    function FindFunctionByName(const Name: String;
      out FuncInfo: TFunctionInfo): Boolean;
    function FindConstant(const Name: String; out ConstInfo: TConstantInfo): Boolean;
    function FindTypeByName(const Name: String; out TypeInfo: TTypeInfo): Boolean;
    procedure SetSlide(ASlide: UInt64);
    function FindUnwindEntry(Address: UInt64; out Entry: TUnwindEntry): Boolean;
    function FindRuntimeHelper(Kind: TRuntimeHelperKind;
      out Address: UInt64): Boolean;
    function FindFibreTableLocator(out Locator: TFibreTableLocator): Boolean;
  end;

function TFakeDebugInfo.Load(const BinaryPath: String): Boolean;
begin
  Result := True;
end;

function TFakeDebugInfo.FindVariable(const Name: String; out VarInfo: TVariableInfo): Boolean;
begin
  Result := CompareText(Name, Known.Name) = 0;
  if Result then
    VarInfo := Known;
end;

function TFakeDebugInfo.FindVariableWithScope(const Name: String; RIP: UInt64;
  out VarInfo: TVariableInfo): Boolean;
begin
  Result := FindVariable(Name, VarInfo);
end;

function TFakeDebugInfo.FindType(TypeID: TTypeID; out TypeInfo: TTypeInfo): Boolean;
begin
  Result := TypeID = 1;
  if Result then
  begin
    TypeInfo.TypeID := 1;
    TypeInfo.Name := 'Integer';
    TypeInfo.Size := 4;
    TypeInfo.IsSigned := True;
    TypeInfo.SubKind := 0;
    TypeInfo.Category := tcPrimitive;
  end;
end;

function TFakeDebugInfo.GetGlobalVariables: TStringArray;
begin
  SetLength(Result, 0);
end;

function TFakeDebugInfo.GetTargetArch: TTargetArch;
begin
  Result := TTargetArch(0);
end;

function TFakeDebugInfo.GetPointerSize: Byte;
begin
  Result := 8;
end;

function TFakeDebugInfo.DynArrayLen32: Boolean;
begin
  Result := False;
end;

function TFakeDebugInfo.DynArrayLen64: Boolean;
begin
  Result := False;
end;

function TFakeDebugInfo.FindAddressByLine(const FileName: String; LineNum: UInt32;
  out Address: UInt64): Boolean;
begin
  Address := 0;
  Result := False;
end;

procedure TFakeDebugInfo.AddLine(AAddr: UInt64; ANo: UInt32);
begin
  LineAddr[LineCount] := AAddr;
  LineNo[LineCount] := ANo;
  Inc(LineCount);
end;

function TFakeDebugInfo.FindLineByAddress(Address: UInt64; out LineInfo: TLineInfo): Boolean;
var
  I, Best: Int;
begin
  Result := False;
  if (Address < LineLo) or (Address >= LineHi) then
    Exit;
  Best := -1;
  for I := 0 to LineCount - 1 do
    if (LineAddr[I] <= Address) and ((Best < 0) or (LineAddr[I] > LineAddr[Best])) then
      Best := I;
  if Best < 0 then
    Exit;
  LineInfo.Address := LineAddr[Best];
  LineInfo.FileName := 'w.pas';
  LineInfo.LineNumber := LineNo[Best];
  LineInfo.ColumnNumber := 0;
  Result := True;
end;

function TFakeDebugInfo.GetFileLineEntries(const FileName: String): TLineInfoArray;
var
  I: Int;
begin
  SetLength(Result, LineCount);
  for I := 0 to LineCount - 1 do
  begin
    Result[I].Address := LineAddr[I];
    Result[I].FileName := 'w.pas';
    Result[I].LineNumber := LineNo[I];
    Result[I].ColumnNumber := 0;
  end;
end;

procedure TFakeDebugInfo.AddFunc(ALo, AHi: UInt64; const AName: String);
begin
  FuncLo[FuncCount] := ALo;
  FuncHi[FuncCount] := AHi;
  FuncName[FuncCount] := AName;
  Inc(FuncCount);
end;

function TFakeDebugInfo.FindFunctionByAddress(Address: UInt64; out FuncInfo: TFunctionInfo): Boolean;
var
  I: Int;
begin
  Result := False;
  for I := 0 to FuncCount - 1 do
    if (Address >= FuncLo[I]) and (Address < FuncHi[I]) then
    begin
      FuncInfo.Name := FuncName[I];
      FuncInfo.LowPC := FuncLo[I];
      FuncInfo.HighPC := FuncHi[I];
      Result := True;
      Exit;
    end;
end;

function TFakeDebugInfo.GetScopeLocals(RIP: UInt64): TVariableInfoArray;
begin
  SetLength(Result, 0);
end;

function TFakeDebugInfo.GetScopeLocalsWithParents(RIP: UInt64): TVariableInfoArray;
begin
  SetLength(Result, 0);
end;

function TFakeDebugInfo.FindFunctionByName(const Name: String;
  out FuncInfo: TFunctionInfo): Boolean;
begin
  Result := False;
end;

function TFakeDebugInfo.FindConstant(const Name: String; out ConstInfo: TConstantInfo): Boolean;
begin
  Result := False;
end;

function TFakeDebugInfo.FindTypeByName(const Name: String; out TypeInfo: TTypeInfo): Boolean;
begin
  Result := False;
end;

procedure TFakeDebugInfo.SetSlide(ASlide: UInt64);
begin
end;

function TFakeDebugInfo.FindUnwindEntry(Address: UInt64; out Entry: TUnwindEntry): Boolean;
begin
  Result := False;
end;

function TFakeDebugInfo.FindRuntimeHelper(Kind: TRuntimeHelperKind;
  out Address: UInt64): Boolean;
begin
  Address := 0;
  if (Kind = rhkRaise) and (RaiseAddr <> 0) then
  begin
    Address := RaiseAddr;
    Result := True;
  end
  else
    Result := False;
end;

function TFakeDebugInfo.FindFibreTableLocator(out Locator: TFibreTableLocator): Boolean;
begin
  Result := HasLocator;
  if HasLocator then
    Locator := Loc;
end;

type
  { The x86-64 architecture adapter reduced to what the stack walk asks }
  TFakeArch = class(TObject, IArchAdapter)
  public
    { What GetReturnAddress gives (0: it fails) and what IsCallInto reports
      (CallRet 0: no call) }
    RetAddr: UInt64;
    CallRet, CallSP: UInt64;
    { Argument 0 of a routine stopped at its entry (0: it fails) }
    Arg0: UInt64;
    function GetArch(): TCpuArch;
    function GetPointerSize(): Byte;
    function GetWordSize(): Byte;
    function ReadPointer(Address: UInt64; out Ptr: UInt64): Boolean;
    function GetDefaultCallingConvention(): TCallingConvention;
    function GetFramePointer(const Regs: TRegisters): UInt64;
    function GetArgument(const Regs: TRegisters; N: Int; out Value: UInt64): Boolean;
    function GetReturnAddress(const Regs: TRegisters; AtEntry: Boolean;
      out Addr: UInt64): Boolean;
    function GetCallerAtEntry(const Regs: TRegisters; AStep: Int;
      var AStackPtr: UInt64; out RetAddr: UInt64): Boolean;
    function GetEntryStepLimit(): Int;
    function PopFrame(var Regs: TRegisters; AValue: Int64;
      AHasValue: Boolean): Boolean;
    function IsCallInto(const ABefore, AAfter: TRegisters;
      out AReturnAddr, AReturnSP: UInt64): Boolean;
    function FormatRegisters(const Regs: TRegisters): TStringArray;
  end;

function TFakeArch.GetArch(): TCpuArch;
begin
  Result := caX86_64;
end;

function TFakeArch.GetPointerSize(): Byte;
begin
  Result := 8;
end;

function TFakeArch.GetWordSize(): Byte;
begin
  Result := 8;
end;

function TFakeArch.ReadPointer(Address: UInt64; out Ptr: UInt64): Boolean;
begin
  Ptr := 0;
  Result := False;
end;

function TFakeArch.GetDefaultCallingConvention(): TCallingConvention;
begin
  Result := TCallingConvention(0);
end;

function TFakeArch.GetFramePointer(const Regs: TRegisters): UInt64;
begin
  Result := Regs.R[X86_RBP];
end;

function TFakeArch.GetArgument(const Regs: TRegisters; N: Int; out Value: UInt64): Boolean;
begin
  Value := Arg0;
  Result := (N = 0) and (Arg0 <> 0);
end;

function TFakeArch.GetReturnAddress(const Regs: TRegisters; AtEntry: Boolean;
  out Addr: UInt64): Boolean;
begin
  Addr := RetAddr;
  Result := RetAddr <> 0;
end;

function TFakeArch.GetCallerAtEntry(const Regs: TRegisters; AStep: Int;
  var AStackPtr: UInt64; out RetAddr: UInt64): Boolean;
begin
  RetAddr := 0;
  Result := False;
end;

function TFakeArch.GetEntryStepLimit(): Int;
begin
  Result := 1;
end;

function TFakeArch.PopFrame(var Regs: TRegisters; AValue: Int64;
  AHasValue: Boolean): Boolean;
begin
  Result := False;
end;

function TFakeArch.IsCallInto(const ABefore, AAfter: TRegisters;
  out AReturnAddr, AReturnSP: UInt64): Boolean;
begin
  AReturnAddr := CallRet;
  AReturnSP := CallSP;
  Result := CallRet <> 0;
end;

function TFakeArch.FormatRegisters(const Regs: TRegisters): TStringArray;
begin
  SetLength(Result, 0);
end;

var
  Passed: Int = 0;
  Failed: Int = 0;

procedure Check(const AName: String; ACondition: Boolean; const ADetail: String = '');
begin
  if ACondition then
  begin
    Inc(Passed);
    WriteLn('  PASS  ', AName);
  end
  else
  begin
    Inc(Failed);
    WriteLn('  FAIL  ', AName);
    if ADetail <> '' then
      WriteLn('        ', ADetail);
  end;
end;

function NewReader(T: TFakeFibreTable): TFibreTableReader;
var
  R: TFibreTableReader;
begin
  R := TFibreTableReader.Create();
  R.Attach(T.Memory, T.Locator());
  Result := R;
end;

procedure TestFewFibres;
var
  T: TFakeFibreTable;
  R: TFibreTableReader;
  E: TFibreEntry;
  F: IFibreTable;
  Ctx: UInt64;
begin
  WriteLn('few fibres in different states');
  T := TFakeFibreTable.Create(8, 4, 64);
  T.AddFibre(100, FIBRE_STATE_RUNNING, FIBRE_FLAG_ROOT, 'main');
  T.AddFibre(101, FIBRE_STATE_READY, 0, 'worker');
  T.AddFibre(102, FIBRE_STATE_BLOCKED, FIBRE_FLAG_BOUND, '');
  T.AddFibre(103, FIBRE_STATE_DONE, 0, 'done');
  T.SetSaved(1, $7000, $4010, $7020);
  T.SetThreads(0, 501, 501, 0);
  T.SetThreads(2, 0, 502, 502);
  T.SetGen(2, 3);
  T.AddThread(501, T.ContextOf(0), T.ContextOf(0), 0);
  T.AddThread(502, T.ContextOf(1), 0, 1);
  R := NewReader(T);
  F := R;
  Check('status ok', F.Status() = ftsOk);
  Check('version 1', F.Version() = 1);
  Check('count 4', F.FibreCount() = 4);
  Check('entry 0', F.GetFibre(0, E) and (E.Id = 100) and (E.State = FIBRE_STATE_RUNNING)
    and ((E.Flags and FIBRE_FLAG_ROOT) <> 0) and (E.CurOsThread = 501));
  Check('entry 0 not saved-valid (running)', not E.SavedValid);
  Check('entry 0 name', F.FibreName(E) = 'main');
  Check('entry 1 saved registers', F.GetFibre(1, E) and E.SavedValid
    and (E.SavedSP = $7000) and (E.SavedPC = $4010) and (E.SavedFP = $7020));
  Check('entry 1 name', F.FibreName(E) = 'worker');
  Check('entry 2 odd gen is not saved-valid', F.GetFibre(2, E) and (not E.SavedValid)
    and (E.BoundOsThread = 502) and ((E.Flags and FIBRE_FLAG_BOUND) <> 0));
  Check('entry 2 has no name', F.FibreName(E) = '');
  Check('entry 3 done', F.GetFibre(3, E) and (E.State = FIBRE_STATE_DONE));
  Check('index out of range', not F.GetFibre(4, E));
  Check('negative index', not F.GetFibre(-1, E));
  Check('EntryByID 101', F.EntryByID(UInt64(101), E) and (E.Index = 1));
  Check('EntryByID unknown', not F.EntryByID(UInt64(999), E));
  Check('EntryByID 0', not F.EntryByID(UInt64(0), E));
  Check('thread 501 context', F.CurrentContextOfThread(UInt64(501)) = T.ContextOf(0));
  Check('thread 502 context', F.CurrentContextOfThread(UInt64(502)) = T.ContextOf(1));
  Check('unknown thread', F.CurrentContextOfThread(UInt64(777)) = 0);
  Ctx := F.CurrentContextOfThread(UInt64(502));
  Check('slot block of context', F.SlotBlockBase(Ctx) = T.SlotBlockOf(1));
  Check('slot block of context 0', F.SlotBlockBase(UInt64(0)) = 0);
  Check('slot block of unreadable context', F.SlotBlockBase(UInt64($10)) = 0);
  F := nil;
  T.Free();
end;

procedure TestManyFibresLazy;
var
  T: TFakeFibreTable;
  R: TFibreTableReader;
  F: IFibreTable;
  E: TFibreEntry;
  I, N, Before: Int;
begin
  WriteLn('thousands of fibres, lazy reads');
  N := 5000;
  T := TFakeFibreTable.Create(N, 2, 16);
  for I := 0 to N - 1 do
    T.AddFibre(UInt64(1000 + I), FIBRE_STATE_READY, 0, '');
  R := NewReader(T);
  F := R;
  Check('count', F.FibreCount() = N);
  Check('header only so far', T.Memory.ReadCount = 1,
    'reads=' + IntToStr(T.Memory.ReadCount));
  Check('entry 4321', F.GetFibre(4321, E) and (E.Id = 5321));
  Check('one more read for one entry', T.Memory.ReadCount = 2,
    'reads=' + IntToStr(T.Memory.ReadCount));
  Before := T.Memory.ReadCount;
  Check('entry 4321 again', F.GetFibre(4321, E) and (E.Id = 5321));
  Check('cached: no read', T.Memory.ReadCount = Before);
  for I := 0 to N - 1 do
    if not F.GetFibre(I, E) then
      Check('read all', False, 'index ' + IntToStr(I));
  Check('all read once', T.Memory.ReadCount = 1 + N,
    'reads=' + IntToStr(T.Memory.ReadCount));
  Check('last entry', F.GetFibre(N - 1, E) and (E.Id = UInt64(1000 + N - 1)));
  Check('EntryByID in cache', F.EntryByID(UInt64(1000 + 2500), E) and (E.Index = 2500));
  Check('EntryByID made no read', T.Memory.ReadCount = 1 + N);
  F := nil;
  T.Free();
end;

procedure TestUnknownVersion;
var
  T: TFakeFibreTable;
  R: TFibreTableReader;
  F: IFibreTable;
  E: TFibreEntry;
begin
  WriteLn('unknown version');
  T := TFakeFibreTable.Create(4, 2, 16);
  T.AddFibre(1, FIBRE_STATE_READY, 0, '');
  T.AddThread(9, T.ContextOf(0), 0, 0);
  T.SetVersion(7);
  R := NewReader(T);
  F := R;
  Check('status', F.Status() = ftsUnsupportedVersion);
  Check('message', F.StatusText() = 'fibre table version 7 is not supported', F.StatusText());
  Check('version reported', F.Version() = 7);
  Check('count 0', F.FibreCount() = 0);
  Check('no fibre', not F.GetFibre(0, E));
  Check('no by id', not F.EntryByID(UInt64(1), E));
  Check('slot block still readable', F.SlotBlockBase(T.ContextOf(0)) = T.SlotBlockOf(0));
  F := nil;
  T.Free();
end;

procedure TestMissingHeader;
var
  T: TFakeFibreTable;
  R: TFibreTableReader;
  F: IFibreTable;
  E: TFibreEntry;
  L: TFibreTableLocator;
begin
  WriteLn('missing or damaged header');
  T := TFakeFibreTable.Create(4, 2, 16);
  T.AddFibre(1, FIBRE_STATE_READY, 0, '');
  T.BreakMagic();
  R := NewReader(T);
  F := R;
  Check('wrong magic', F.Status() = ftsNoTable);
  Check('message', F.StatusText() = 'no fibre table', F.StatusText());
  Check('count 0', F.FibreCount() = 0);
  Check('no fibre', not F.GetFibre(0, E));
  F := nil;
  T.Free();

  T := TFakeFibreTable.Create(4, 2, 16);
  L := T.Locator();
  L.FibreTableAddr := $1234;
  R := TFibreTableReader.Create();
  R.Attach(T.Memory, L);
  F := R;
  Check('unreadable address', F.Status() = ftsNoTable);
  Check('no thread context', F.CurrentContextOfThread(UInt64(1)) = 0);
  F := nil;

  L.FibreTableAddr := 0;
  R := TFibreTableReader.Create();
  R.Attach(T.Memory, L);
  F := R;
  Check('zero address: not attached', F.Status() = ftsNotAttached);
  Check('zero address: count 0', F.FibreCount() = 0);
  F := nil;

  R := TFibreTableReader.Create();
  F := R;
  Check('never attached: status', F.Status() = ftsNotAttached);
  Check('never attached: no fibre', not F.GetFibre(0, E));
  Check('never attached: no thread', F.CurrentContextOfThread(UInt64(5)) = 0);
  Check('never attached: slot block', F.SlotBlockBase(UInt64($100000)) = 0);
  F := nil;
  T.Free();

  T := TFakeFibreTable.Create(4, 2, 16);
  T.AddFibre(1, FIBRE_STATE_READY, 0, '');
  T.SetEntrySize(8);
  R := NewReader(T);
  F := R;
  Check('entry size too small', F.Status() = ftsNoTable);
  F := nil;
  T.Free();

  T := TFakeFibreTable.Create(4, 2, 16);
  T.AddFibre(1, FIBRE_STATE_READY, 0, '');
  T.SetEntryCount(1000000);
  R := NewReader(T);
  F := R;
  Check('count clamped to capacity', (F.Status() = ftsOk) and (F.FibreCount() = 4));
  T.SetEntryCount(-5);
  F.Invalidate();
  Check('negative count', F.Status() = ftsNoTable);
  F := nil;
  T.Free();
end;

procedure TestBadThreadTable;
var
  T: TFakeFibreTable;
  R: TFibreTableReader;
  F: IFibreTable;
  L: TFibreTableLocator;
begin
  WriteLn('thread table absent or unreadable');
  T := TFakeFibreTable.Create(4, 2, 16);
  T.AddFibre(1, FIBRE_STATE_RUNNING, 1, '');
  L := T.Locator();
  L.ThreadTableAddr := 0;
  R := TFibreTableReader.Create();
  R.Attach(T.Memory, L);
  F := R;
  Check('fibres still read', F.FibreCount() = 1);
  Check('no thread table: no context', F.CurrentContextOfThread(UInt64(1)) = 0);
  F := nil;
  L.ThreadTableAddr := $77;
  R := TFibreTableReader.Create();
  R.Attach(T.Memory, L);
  F := R;
  Check('bad thread table: no context', F.CurrentContextOfThread(UInt64(1)) = 0);
  F := nil;
  T.Free();
end;

procedure TestInvalidate;
var
  T: TFakeFibreTable;
  R: TFibreTableReader;
  F: IFibreTable;
  E: TFibreEntry;
  Reads: Int;
begin
  WriteLn('invalidation re-reads');
  T := TFakeFibreTable.Create(8, 2, 16);
  T.AddFibre(1, FIBRE_STATE_READY, 0, '');
  T.AddThread(40, T.ContextOf(0), 0, 0);
  R := NewReader(T);
  F := R;
  Check('state before', F.GetFibre(0, E) and (E.State = FIBRE_STATE_READY));
  Check('context before', F.CurrentContextOfThread(UInt64(40)) = T.ContextOf(0));
  Check('count before', F.FibreCount() = 1);
  T.SetState(0, FIBRE_STATE_RUNNING);
  T.AddFibre(2, FIBRE_STATE_READY, 0, '');
  T.SetThreadActive(40, T.ContextOf(1));
  Check('stale state without Invalidate', F.GetFibre(0, E) and (E.State = FIBRE_STATE_READY));
  Check('stale count without Invalidate', F.FibreCount() = 1);
  Check('stale context without Invalidate', F.CurrentContextOfThread(UInt64(40)) = T.ContextOf(0));
  Reads := T.Memory.ReadCount;
  F.Invalidate();
  Check('Invalidate reads nothing by itself', T.Memory.ReadCount = Reads);
  Check('state after', F.GetFibre(0, E) and (E.State = FIBRE_STATE_RUNNING));
  Check('count after', F.FibreCount() = 2);
  Check('new fibre after', F.GetFibre(1, E) and (E.Id = 2));
  Check('context after', F.CurrentContextOfThread(UInt64(40)) = T.ContextOf(1));
  { a table that was bad becomes good after the debuggee changes }
  T.SetVersion(9);
  F.Invalidate();
  Check('bad after version change', F.Status() = ftsUnsupportedVersion);
  T.SetVersion(1);
  F.Invalidate();
  Check('good again', F.Status() = ftsOk);
  F := nil;
  T.Free();
end;

function MakeFibreVar(const AName: String; AExpr: Byte; AData: Int64): TVariableInfo;
begin
  Result := EmptyVariableInfo();
  Result.Name := AName;
  Result.TypeID := 1;
  Result.LocationExpr := AExpr;
  Result.LocationData := AData;
end;

procedure TestFibreLocal;
var
  T: TFakeFibreTable;
  Tbl: IFibreTable;
  Fake: TFakeDebugInfo;
  TS: TTypeSystem;
  V, V4: TVariableValue;
  FI: TVariableInfo;
  Found: Boolean;
  Err: String;
  Tls, Slide, Base0, Base1: UInt64;
  NoCtx: String;
begin
  WriteLn('fibre-local (LocationExpr = 6) variables');
  NoCtx := NO_FIBRE_CONTEXT_TEXT;
  T := TFakeFibreTable.Create(8, 4, 64);
  T.AddFibre(100, FIBRE_STATE_RUNNING, FIBRE_FLAG_ROOT, 'main');   { index 0 }
  T.AddFibre(101, FIBRE_STATE_READY, 0, 'worker');                  { index 1, parked }
  T.AddThread(501, T.ContextOf(0), T.ContextOf(0), 0);
  Base0 := T.SlotBlockOf(0);
  Base1 := T.SlotBlockOf(1);
  T.Memory.PutU32(Base0 + $10, 42);
  T.Memory.PutU32(Base1 + $10, 7);
  Tls := T.Locator().TlsTemplateAddr;
  Tbl := NewReader(T);

  Fake := TFakeDebugInfo.Create();
  Fake.Known := MakeFibreVar('Counter', 6, Int64(Tls + $10));
  TS := TTypeSystem.Create(T.Memory, Fake);
  TS.RegisterEvaluator(TPrimitiveEvaluator.Create());
  TS.FibreTable := Tbl;
  TS.TlsTemplateAddr := Tls;
  TS.StoppedOsThread := 501;

  { the current context of the stopped thread }
  V := TS.EvaluateVariableInfo(Fake.Known);
  Check('current context: address = slot block + offset', V.Address = Base0 + $10,
    'got ' + IntToHex(V.Address, 16));
  Check('current context: value read from the slot block', V.Value = '42', V.Value);
  V := TS.EvaluateVariable('Counter');
  Check('current context: by name', V.Value = '42', V.Value);

  { a selected parked fibre: its entry's slot block }
  TS.SelectedFibre := 101;
  V := TS.EvaluateVariableInfo(Fake.Known);
  Check('selected parked fibre: address', V.Address = Base1 + $10,
    'got ' + IntToHex(V.Address, 16));
  Check('selected parked fibre: value', V.Value = '7', V.Value);
  TS.SelectedFibre := 0;

  { the offset is a difference: adding the same slide to both addresses changes nothing }
  Slide := $5000;
  Fake.Known.LocationData := Int64(Tls + $10 + Slide);
  TS.TlsTemplateAddr := Tls + Slide;
  V := TS.EvaluateVariableInfo(Fake.Known);
  Check('slide cancels in the offset', (V.Address = Base0 + $10) and (V.Value = '42'),
    'got ' + IntToHex(V.Address, 16) + ' ' + V.Value);
  Fake.Known.LocationData := Int64(Tls + $10);
  TS.TlsTemplateAddr := Tls;

  { no context: the thread has no entry in the per-thread table }
  TS.StoppedOsThread := 999;
  V := TS.EvaluateVariableInfo(Fake.Known);
  Check('no context: text', V.Value = NoCtx, V.Value);
  Check('no context: no address', V.Address = 0, 'got ' + IntToHex(V.Address, 16));
  V := TS.EvaluateVariable('Counter.x');
  Check('no context: field access text', V.Value = NoCtx, V.Value);
  Found := TS.ResolveFieldAddress('Counter', 'x', FI, Err);
  Check('no context: ResolveFieldAddress', (not Found) and (Err = NoCtx), Err);
  TS.StoppedOsThread := 501;

  { a selected fibre id with no entry }
  TS.SelectedFibre := 4242;
  V := TS.EvaluateVariableInfo(Fake.Known);
  Check('unknown selected fibre: text', V.Value = NoCtx, V.Value);
  TS.SelectedFibre := 0;

  { no table }
  TS.FibreTable := nil;
  V := TS.EvaluateVariableInfo(Fake.Known);
  Check('no table: text', V.Value = NoCtx, V.Value);
  Check('no table: no address', V.Address = 0, 'got ' + IntToHex(V.Address, 16));
  TS.FibreTable := Tbl;

  { no template address in the locator }
  TS.TlsTemplateAddr := 0;
  V := TS.EvaluateVariableInfo(Fake.Known);
  Check('no template address: text', V.Value = NoCtx, V.Value);
  Check('no template address: no address', V.Address = 0, 'got ' + IntToHex(V.Address, 16));
  TS.TlsTemplateAddr := Tls;

  { LocationExpr = 4 is unchanged: the fake's TLS base is 0, so the read
    fails as it did before kind 6 existed, with or without a table }
  Fake.Known := MakeFibreVar('Counter', 4, $10);
  V := TS.EvaluateVariableInfo(Fake.Known);
  TS.FibreTable := nil;
  V4 := TS.EvaluateVariableInfo(Fake.Known);
  Check('kind 4 unchanged with a table present',
    (V.Address = 0) and (V.Value = '<error: failed to read memory>'), V.Value);
  Check('kind 4 unchanged without a table', (V4.Address = 0) and (V4.Value = V.Value), V4.Value);

  TS.Free();
  T.Free();
end;

{ One frame record: the caller's frame pointer, then the return address }
procedure PutFrame(M: TFakeProcessMemory; FP, PrevFP, RetAddr: UInt64);
begin
  M.PutU64(FP, PrevFP);
  M.PutU64(FP + 8, RetAddr);
end;

function NamesOf(const F: TStackFrameArray): String;
var
  I: Int;
begin
  Result := '';
  for I := 0 to High(F) do
  begin
    if I > 0 then
      Result := Result + ',';
    Result := Result + F[I].FunctionName;
  end;
end;

type
  { An IProcessController that replays a script over a fake process memory:
    each Resume pops the next stop (address, OS thread, the per-thread table
    and the state of one fibre as they are then), each Step pops the next
    register state.  A Resume with the script used up ends the process.
    Breakpoint calls are counted. }
  TScriptProc = class(TObject, IProcessController)
  public
    Mem: TFakeProcessMemory;
    Tbl: TFakeFibreTable;
    RCount, RPos: Int;
    RAddr, RTid, RSp: array[0..7] of UInt64;
    RTid1, RCtx1, RTid2, RCtx2: array[0..7] of UInt64;
    REnd: array[0..7] of Int;
    RState: array[0..7] of UInt32;
    SCount, SPos: Int;
    SPc, SSp: array[0..3] of UInt64;
    ResumeCalls, SetCount, ClearCount: Int;
    LastBp, Cur: UInt64;
    { When True, SetWatchpoint arms (slot 0); otherwise it refuses (-1) }
    WatchOk: Boolean;
    constructor Create(AMem: TFakeProcessMemory; ATbl: TFakeFibreTable);
    { A stop at AAddr on thread ATid with SP ASp.  The per-thread table then
      has ATid1 on ACtx1 and ATid2 on ACtx2 (0: leave it); the fibre at
      table index AEnd (-1: none) gets AState. }
    procedure AddResume(AAddr, ATid, ASp: UInt64; ATid1, ACtx1, ATid2, ACtx2: UInt64;
      AEnd: Int; AState: UInt32);
    procedure AddStep(APc, ASp: UInt64);
    function Launch(const BinaryPath: String): Boolean;
    function Attach(PID: Int): Boolean;
    function Detach: Boolean;
    function Resume: Boolean;
    function Step: Boolean;
    function ReadMemory(Address: UInt64; Size: UInt32; Buffer: Pointer): Boolean;
    function WriteMemory(Address: UInt64; Size: UInt32; Buffer: Pointer): Boolean;
    function GetCpuArch(): TCpuArch;
    function KillProcess(): Boolean;
    function GetRegisters(out ARegs: TRegisters): Boolean;
    function SetRegisters(const ARegs: TRegisters): Boolean;
    function SetBreakpoint(Address: UInt64): Boolean;
    function RemoveBreakpoint(Address: UInt64): Boolean;
    function GetCurrentAddress: UInt64;
    function GetFrameBasePointer: UInt64;
    function GetLastBreakpointAddress: UInt64;
    function GetLastBreakpointRBP: UInt64;
    function SetCommandLineArgs(const Args: array of String): Boolean;
    function SetWatchpoint(Address: UInt64; Size: Byte;
      WatchType: TWatchpointType): Int;
    function ClearWatchpoint(Slot: Int): Boolean;
    function GetFiredWatchpoint: Int;
    function InjectCall(MethodAddr, SelfPtr: UInt64;
      ManagedReturn: Boolean; out RetValue: UInt64): Boolean;
    function SendInterrupt: Boolean;
    function GetLoadBase(const BinaryPath: String): UInt64;
    function GetTLSBase: UInt64;
    function GetStopThreadId: UInt64;
  end;

constructor TScriptProc.Create(AMem: TFakeProcessMemory; ATbl: TFakeFibreTable);
begin
  inherited Create();
  Mem := AMem;
  Tbl := ATbl;
  Cur := Mem.Regs.PC;
end;

procedure TScriptProc.AddResume(AAddr, ATid, ASp: UInt64;
  ATid1, ACtx1, ATid2, ACtx2: UInt64; AEnd: Int; AState: UInt32);
begin
  RAddr[RCount] := AAddr;
  RTid[RCount] := ATid;
  RSp[RCount] := ASp;
  RTid1[RCount] := ATid1;
  RCtx1[RCount] := ACtx1;
  RTid2[RCount] := ATid2;
  RCtx2[RCount] := ACtx2;
  REnd[RCount] := AEnd;
  RState[RCount] := AState;
  Inc(RCount);
end;

procedure TScriptProc.AddStep(APc, ASp: UInt64);
begin
  SPc[SCount] := APc;
  SSp[SCount] := ASp;
  Inc(SCount);
end;

function TScriptProc.Launch(const BinaryPath: String): Boolean;
begin
  Result := False;
end;

function TScriptProc.Attach(PID: Int): Boolean;
begin
  Result := True;
end;

function TScriptProc.Detach: Boolean;
begin
  Result := True;
end;

function TScriptProc.Resume: Boolean;
begin
  Inc(ResumeCalls);
  if RPos >= RCount then
  begin
    Cur := 0;
    LastBp := 0;
    Exit(True);
  end;
  if RTid1[RPos] <> 0 then
    Tbl.SetThreadActive(RTid1[RPos], RCtx1[RPos]);
  if RTid2[RPos] <> 0 then
    Tbl.SetThreadActive(RTid2[RPos], RCtx2[RPos]);
  if REnd[RPos] >= 0 then
    Tbl.SetState(REnd[RPos], RState[RPos]);
  Mem.StopTid := RTid[RPos];
  Mem.Regs.PC := RAddr[RPos];
  Mem.Regs.SP := RSp[RPos];
  Cur := RAddr[RPos];
  LastBp := RAddr[RPos];
  Inc(RPos);
  Result := True;
end;

function TScriptProc.Step: Boolean;
begin
  if SPos >= SCount then
    Exit(False);
  Mem.Regs.PC := SPc[SPos];
  Mem.Regs.SP := SSp[SPos];
  Cur := SPc[SPos];
  LastBp := 0;
  Inc(SPos);
  Result := True;
end;

function TScriptProc.ReadMemory(Address: UInt64; Size: UInt32; Buffer: Pointer): Boolean;
begin
  Result := Mem.ReadMemory(Address, Size, Buffer);
end;

function TScriptProc.WriteMemory(Address: UInt64; Size: UInt32; Buffer: Pointer): Boolean;
begin
  Result := Mem.WriteMemory(Address, Size, Buffer);
end;

function TScriptProc.GetCpuArch(): TCpuArch;
begin
  Result := Mem.GetCpuArch();
end;

function TScriptProc.KillProcess(): Boolean;
begin
  Result := False;
end;

function TScriptProc.GetRegisters(out ARegs: TRegisters): Boolean;
begin
  ARegs := Mem.Regs;
  Result := True;
end;

function TScriptProc.SetRegisters(const ARegs: TRegisters): Boolean;
begin
  Result := False;
end;

function TScriptProc.SetBreakpoint(Address: UInt64): Boolean;
begin
  Inc(SetCount);
  Result := True;
end;

function TScriptProc.RemoveBreakpoint(Address: UInt64): Boolean;
begin
  Inc(ClearCount);
  Result := True;
end;

function TScriptProc.GetCurrentAddress: UInt64;
begin
  Result := Cur;
end;

function TScriptProc.GetFrameBasePointer: UInt64;
begin
  Result := 0;
end;

function TScriptProc.GetLastBreakpointAddress: UInt64;
begin
  Result := LastBp;
end;

function TScriptProc.GetLastBreakpointRBP: UInt64;
begin
  Result := 0;
end;

function TScriptProc.SetCommandLineArgs(const Args: array of String): Boolean;
begin
  Result := False;
end;

function TScriptProc.SetWatchpoint(Address: UInt64; Size: Byte;
  WatchType: TWatchpointType): Int;
begin
  if WatchOk then
    Result := 0
  else
    Result := -1;
end;

function TScriptProc.ClearWatchpoint(Slot: Int): Boolean;
begin
  Result := False;
end;

function TScriptProc.GetFiredWatchpoint: Int;
begin
  Result := -1;
end;

function TScriptProc.InjectCall(MethodAddr, SelfPtr: UInt64;
  ManagedReturn: Boolean; out RetValue: UInt64): Boolean;
begin
  RetValue := 0;
  Result := False;
end;

function TScriptProc.SendInterrupt: Boolean;
begin
  Result := False;
end;

function TScriptProc.GetLoadBase(const BinaryPath: String): UInt64;
begin
  Result := 0;
end;

function TScriptProc.GetTLSBase: UInt64;
begin
  Result := 0;
end;

function TScriptProc.GetStopThreadId: UInt64;
begin
  Result := Mem.StopTid;
end;

{ A fixture for the step tests: fibre 100 (table index 0) runs on thread 501,
  the stop thread, fibre 101 (index 1) on thread 777.  Worker is at
  $5000..$5100 with lines 10, 11 and 12 at $5010, $5020 and $5030; the
  stop thread is in line 10. }
const
  STEP_FN = $5000;
  STEP_L10 = $5010;
  STEP_L11 = $5020;
  STEP_L12 = $5030;
  STEP_RAISE = $5200;

var
  SW_T: TFakeFibreTable;
  SW_Fake: TFakeDebugInfo;
  SW_Arch: TFakeArch;
  SW_Proc: TScriptProc;
  SW_Eng: TDebuggerEngine;

procedure StepWorld(AWithTable: Boolean);
begin
  SW_T := TFakeFibreTable.Create(8, 4, 64);
  SW_T.AddFibre(100, FIBRE_STATE_RUNNING, 0, 'own');
  SW_T.AddFibre(101, FIBRE_STATE_RUNNING, 0, 'other');
  SW_T.AddThread(501, SW_T.ContextOf(0), SW_T.ContextOf(0), 0);
  SW_T.AddThread(777, SW_T.ContextOf(1), SW_T.ContextOf(1), 0);
  SW_T.SetThreads(0, 501, 501, 0);
  SW_T.SetThreads(1, 777, 777, 0);
  SW_Fake := TFakeDebugInfo.Create();
  SW_Fake.AddFunc(STEP_FN, STEP_FN + $100, 'Worker');
  SW_Fake.AddLine(STEP_L10, 10);
  SW_Fake.AddLine(STEP_L11, 11);
  SW_Fake.AddLine(STEP_L12, 12);
  SW_Fake.LineLo := STEP_FN;
  SW_Fake.LineHi := STEP_FN + $100;
  SW_Fake.HasLocator := AWithTable;
  SW_Fake.Loc := SW_T.Locator();
  SW_Fake.RaiseAddr := STEP_RAISE;
  SW_Arch := TFakeArch.Create();
  FillByte(SW_T.Memory.Regs, SizeOf(SW_T.Memory.Regs), 0);
  SW_T.Memory.Regs.PC := STEP_L10 + 4;
  SW_T.Memory.Regs.SP := $7000;
  SW_T.Memory.HaveRegs := True;
  SW_T.Memory.StopTid := 501;
  SW_Proc := TScriptProc.Create(SW_T.Memory, SW_T);
  SW_Eng := TDebuggerEngine.Create(SW_Proc, SW_Fake, SW_Arch);
  { Any existing file: the engine then prepares the process, which sets the
    raise hook the fake debug info names }
  SW_Eng.LoadProgram(ParamStr(0));
  SW_Eng.Attach(1);
  SW_Eng.AttachFibreTable();
  SW_Proc.SetCount := 0;
end;

{ An exception object of class AName in the fake memory: object, vtable,
  typeinfo (parent at +0, class name at +16) and a Blaise string.  Returns
  the object address. }
function MakeExceptionObject(const AName: String): UInt64;
var
  Obj, VT, TI, Nm: UInt64;
  I: Int;
  B: Byte;
begin
  Obj := SW_T.AddRegion(16);
  VT := SW_T.AddRegion(16);
  TI := SW_T.AddRegion(32);
  Nm := SW_T.AddRegion(64);
  SW_T.Memory.PutU64(Obj, VT);
  SW_T.Memory.PutU64(VT, TI);
  SW_T.Memory.PutU64(TI, 0);
  SW_T.Memory.PutU64(TI + 16, Nm + 8);
  SW_T.Memory.PutU64(Nm, UInt64(Length(AName)));
  for I := 0 to Length(AName) - 1 do
  begin
    B := Ord(AName[I]);
    SW_T.Memory.WriteMemory(Nm + 8 + UInt64(I), 1, @B);
  end;
  Result := Obj;
end;

procedure StepWorldFree;
begin
  SW_Eng.Free();
  SW_T.Free();
end;

procedure TestStepOverPark;
var
  Ctx0, Ctx1: UInt64;
begin
  WriteLn('step over a parking call: the step follows its fibre');

  { next: another fibre hits the step's breakpoint first (skipped, the
    breakpoints stay armed), then the fibre itself arrives on another OS
    thread }
  StepWorld(True);
  Ctx0 := SW_T.ContextOf(0);
  Ctx1 := SW_T.ContextOf(1);
  SW_Proc.AddResume(STEP_L11, 777, $9000, 0, 0, 0, 0, -1, 0);
  SW_Proc.AddResume(STEP_L12, 777, $7000, 777, Ctx0, 501, Ctx1, -1, 0);
  Check('next: the step runs', SW_Eng.StepLine());
  Check('next: the foreign stop was skipped, the second stop ended it',
    SW_Proc.ResumeCalls = 2, IntToStr(SW_Proc.ResumeCalls));
  Check('next: stopped on the OS thread the fibre moved to',
    SW_Eng.StopThreadId() = 777, IntToStr(Int64(SW_Eng.StopThreadId())));
  Check('next: no fibre-ended message', SW_Eng.FibreStepMessage = '');
  Check('next: two breakpoints planted and both removed',
    (SW_Proc.SetCount = 2) and (SW_Proc.ClearCount = 2),
    IntToStr(SW_Proc.SetCount) + '/' + IntToStr(SW_Proc.ClearCount));
  Check('next: the process stays paused', SW_Eng.State = dsPaused);
  StepWorldFree();

  { next: the fibre is cancelled before it returns; another fibre hits the
    breakpoint }
  StepWorld(True);
  SW_Proc.AddResume(STEP_L11, 777, $9000, 0, 0, 0, 0, 0, FIBRE_STATE_CANCELLED);
  Check('cancelled: the step ends with True', SW_Eng.StepLine());
  Check('cancelled: it did not wait for a breakpoint that cannot fire',
    SW_Proc.ResumeCalls = 1, IntToStr(SW_Proc.ResumeCalls));
  Check('cancelled: the message names the fibre',
    Pos('fibre 100', SW_Eng.FibreStepMessage) >= 0, SW_Eng.FibreStepMessage);
  Check('cancelled: the step breakpoints are removed', SW_Proc.ClearCount = 2);
  Check('cancelled: stopped where the other fibre was', SW_Eng.StopThreadId() = 777);
  StepWorldFree();

  { next: the fibre finished (done) }
  StepWorld(True);
  SW_Proc.AddResume(STEP_L11, 777, $9000, 0, 0, 0, 0, 0, FIBRE_STATE_DONE);
  Check('done: the step ends', SW_Eng.StepLine());
  Check('done: message set', SW_Eng.FibreStepMessage <> '');
  StepWorldFree();

  { The park itself: the stop thread (501) is switched to another fibre
    while the call is parked, which hits the step's breakpoint (skipped);
    the fibre then resumes on the same thread }
  StepWorld(True);
  Ctx0 := SW_T.ContextOf(0);
  Ctx1 := SW_T.ContextOf(1);
  SW_Proc.AddResume(STEP_L11, 501, $9000, 501, Ctx1, 777, Ctx0, -1, 0);
  SW_Proc.AddResume(STEP_L12, 501, $7000, 501, Ctx0, 777, Ctx1, -1, 0);
  Check('park: the step runs', SW_Eng.StepLine());
  Check('park: the stop in the other fibre on the same thread was skipped',
    SW_Proc.ResumeCalls = 2, IntToStr(SW_Proc.ResumeCalls));
  Check('park: ended on the original thread', SW_Eng.StopThreadId() = 501);
  StepWorldFree();

  { The followed fibre is cancelled: the cancellation raise reaches the raise
    hook on the thread that runs it }
  StepWorld(True);
  SW_Arch.Arg0 := MakeExceptionObject('EFiberCancelled');
  SW_Proc.AddResume(STEP_RAISE, 501, $7000, 0, 0, 0, 0, -1, 0);
  Check('raise cancel, own fibre: the step ends', SW_Eng.StepLine());
  Check('raise cancel, own fibre: message',
    Pos('fibre 100', SW_Eng.FibreStepMessage) >= 0, SW_Eng.FibreStepMessage);
  Check('raise cancel, own fibre: one resume, breakpoints removed',
    (SW_Proc.ResumeCalls = 1) and (SW_Proc.ClearCount = 2));
  StepWorldFree();

  { Another fibre's cancellation is skipped; the step goes on }
  StepWorld(True);
  SW_Arch.Arg0 := MakeExceptionObject('EFiberCancelled');
  SW_Proc.AddResume(STEP_RAISE, 777, $9000, 0, 0, 0, 0, -1, 0);
  SW_Proc.AddResume(STEP_L11, 501, $7000, 0, 0, 0, 0, -1, 0);
  Check('raise cancel, other fibre: the step runs', SW_Eng.StepLine());
  Check('raise cancel, other fibre: skipped, then the step arrived',
    (SW_Proc.ResumeCalls = 2) and (SW_Eng.FibreStepMessage = ''),
    IntToStr(SW_Proc.ResumeCalls));
  StepWorldFree();

  { Another fibre's ordinary exception ends the step, as without fibres }
  StepWorld(True);
  SW_Arch.Arg0 := MakeExceptionObject('EInvalidOp');
  SW_Proc.AddResume(STEP_RAISE, 777, $9000, 0, 0, 0, 0, -1, 0);
  Check('raise other: the step runs', SW_Eng.StepLine());
  Check('raise other: it ends the step', (SW_Proc.ResumeCalls = 1) and
    (SW_Eng.FibreStepMessage = ''));
  StepWorldFree();

  { With catchcancel on, a cancellation raise is an ordinary stop }
  StepWorld(True);
  SW_Eng.BreakOnFiberCancel := True;
  SW_Arch.Arg0 := MakeExceptionObject('EFiberCancelled');
  SW_Proc.AddResume(STEP_RAISE, 501, $7000, 0, 0, 0, 0, -1, 0);
  Check('catchcancel: the step runs', SW_Eng.StepLine());
  Check('catchcancel: the raise ends the step without the fibre message',
    (SW_Proc.ResumeCalls = 1) and (SW_Eng.FibreStepMessage = ''));
  StepWorldFree();

  { A stop that is not the step's (a pause, a user breakpoint) when the
    fibre has already gone }
  StepWorld(True);
  SW_Proc.AddResume($5050, 777, $9000, 0, 0, 0, 0, 0, FIBRE_STATE_DONE);
  Check('other stop, fibre gone: the step runs', SW_Eng.StepLine());
  Check('other stop, fibre gone: message', SW_Eng.FibreStepMessage <> '');
  StepWorldFree();

  { No table: today's behaviour, the first stop at a step breakpoint ends
    the step, whichever thread it is on }
  StepWorld(False);
  SW_Proc.AddResume(STEP_L11, 777, $9000, 0, 0, 0, 0, -1, 0);
  Check('no table: the step runs', SW_Eng.StepLine());
  Check('no table: the first stop ends the step',
    SW_Proc.ResumeCalls = 1, IntToStr(SW_Proc.ResumeCalls));
  Check('no table: no message', SW_Eng.FibreStepMessage = '');
  StepWorldFree();

  { A stop that is not at a step breakpoint ends the step (a user
    breakpoint in another fibre) }
  StepWorld(True);
  SW_Proc.AddResume($5050, 777, $9000, 0, 0, 0, 0, -1, 0);
  Check('other stop: the step runs', SW_Eng.StepLine());
  Check('other stop: it ends the step', SW_Proc.ResumeCalls = 1);
  StepWorldFree();

  { Process exits during the step }
  StepWorld(True);
  Check('exit: the step returns True', SW_Eng.StepLine());
  Check('exit: the engine is terminated', SW_Eng.State = dsTerminated);
  StepWorldFree();

  { step out: return address in the caller }
  StepWorld(True);
  Ctx0 := SW_T.ContextOf(0);
  Ctx1 := SW_T.ContextOf(1);
  SW_Arch.RetAddr := $5105;
  SW_Proc.AddResume($5105, 777, $9000, 0, 0, 0, 0, -1, 0);
  SW_Proc.AddResume($5105, 777, $7000, 777, Ctx0, 501, Ctx1, -1, 0);
  Check('step out: the step runs', SW_Eng.StepOut());
  Check('step out: skipped the other fibre, stopped in its own',
    SW_Proc.ResumeCalls = 2, IntToStr(SW_Proc.ResumeCalls));
  Check('step out: on the OS thread the fibre moved to', SW_Eng.StopThreadId() = 777);
  Check('step out: breakpoint removed', SW_Proc.ClearCount = 1);
  StepWorldFree();

  StepWorld(True);
  SW_Arch.RetAddr := $5105;
  SW_Proc.AddResume($5105, 777, $9000, 0, 0, 0, 0, 0, FIBRE_STATE_CANCELLED);
  Check('step out, cancelled: the step ends', SW_Eng.StepOut());
  Check('step out, cancelled: message', Pos('fibre 100', SW_Eng.FibreStepMessage) >= 0);
  StepWorldFree();

  StepWorld(False);
  SW_Arch.RetAddr := $5105;
  SW_Proc.AddResume($5105, 777, $9000, 0, 0, 0, 0, -1, 0);
  Check('step out, no table: first stop ends it', SW_Eng.StepOut() and
    (SW_Proc.ResumeCalls = 1));
  StepWorldFree();

  { step into a call without debug info (run to its return address, a
    breakpoint on the return address that fires only in this fibre) }
  StepWorld(True);
  Ctx0 := SW_T.ContextOf(0);
  Ctx1 := SW_T.ContextOf(1);
  SW_Arch.CallRet := STEP_L10 + 8;
  SW_Arch.CallSP := $6FF8;
  SW_Proc.AddStep($6000, $6FF0);
  SW_Proc.AddStep(STEP_L12, $7000);
  SW_Proc.AddResume(STEP_L10 + 8, 777, $9000, 0, 0, 0, 0, -1, 0);
  SW_Proc.AddResume(STEP_L10 + 8, 777, $7000, 777, Ctx0, 501, Ctx1, -1, 0);
  Check('step into: the step runs', SW_Eng.StepInto());
  Check('step into: the call ran to its return, skipping the other fibre',
    SW_Proc.ResumeCalls = 2, IntToStr(SW_Proc.ResumeCalls));
  Check('step into: both single steps taken', SW_Proc.SPos = 2);
  Check('step into: the return breakpoint removed', SW_Proc.ClearCount = 1);
  StepWorldFree();

  StepWorld(False);
  SW_Arch.CallRet := STEP_L10 + 8;
  SW_Arch.CallSP := $6FF8;
  SW_Proc.AddStep($6000, $6FF0);
  SW_Proc.AddStep(STEP_L12, $7000);
  SW_Proc.AddResume(STEP_L10 + 8, 777, $7000, 0, 0, 0, 0, -1, 0);
  Check('step into, no table: the step runs', SW_Eng.StepInto());
  Check('step into, no table: one resume', SW_Proc.ResumeCalls = 1);
  StepWorldFree();

  StepWorld(True);
  SW_Arch.CallRet := STEP_L10 + 8;
  SW_Arch.CallSP := $6FF8;
  SW_Proc.AddStep($6000, $6FF0);
  SW_Proc.AddResume(STEP_L10 + 8, 777, $9000, 0, 0, 0, 0, 0, FIBRE_STATE_CANCELLED);
  Check('step into, cancelled: the step ends', SW_Eng.StepInto());
  Check('step into, cancelled: message', Pos('fibre 100', SW_Eng.FibreStepMessage) >= 0);
  Check('step into, cancelled: stopped, not terminated', SW_Eng.State = dsPaused);
  StepWorldFree();
end;

procedure TestEngineStack;
const
  FN_A = $5000;       { Worker: where a parked fibre resumes }
  FN_B = $5100;       { Outer: Worker's caller }
  FN_TRAMP = $5200;   { the fibre entry trampoline }
  FN_BEYOND = $5300;  { above the trampoline: a fibre walk must not reach it }
  FN_MAIN = $5400;    { the stop thread's own code }
  TRAMP_NAME = 'async.fibers.context.FiberTrampoline';
var
  T: TFakeFibreTable;
  Fake: TFakeDebugInfo;
  Arch: TFakeArch;
  Eng: TDebuggerEngine;
  Stack, Stack2, Tls: UInt64;
  F, Plain: TStackFrameArray;
  Lines: TStringArray;
  Regs: TRegisters;
  V: TVariableValue;
  E: TFibreEntry;
begin
  WriteLn('call stack from a register set; fibre selection');
  T := TFakeFibreTable.Create(8, 4, 64);
  T.AddFibre(100, FIBRE_STATE_RUNNING, FIBRE_FLAG_ROOT, 'main');   { 0: on thread 501 }
  T.AddFibre(101, FIBRE_STATE_READY, 0, 'worker');                  { 1: parked }
  T.AddFibre(102, FIBRE_STATE_READY, 0, 'fresh');                   { 2: never ran }
  T.AddFibre(103, FIBRE_STATE_SLEEPING, 0, 'wild');                 { 3: chain leaves its stack }
  T.AddFibre(104, FIBRE_STATE_RUNNING, 0, 'other');                 { 4: on thread 777 }
  T.AddFibre(105, FIBRE_STATE_READY, 0, 'torn');                    { 5: odd Gen }
  T.AddThread(501, T.ContextOf(0), T.ContextOf(0), 0);
  T.AddThread(777, T.ContextOf(4), T.ContextOf(4), 0);
  T.SetThreads(0, 501, 501, 0);
  T.SetThreads(4, 777, 777, 0);
  T.SetGen(5, 1);
  Stack := T.AddRegion(4096);
  Stack2 := T.AddRegion(4096);
  T.SetStack(0, Stack2, 4096);
  T.SetStack(1, Stack, 4096);
  T.SetStack(2, Stack2, 4096);
  T.SetStack(3, Stack2, 4096);

  Fake := TFakeDebugInfo.Create();
  Fake.AddFunc(FN_A, FN_A + $100, 'Worker');
  Fake.AddFunc(FN_B, FN_B + $100, 'Outer');
  Fake.AddFunc(FN_TRAMP, FN_TRAMP + $100, TRAMP_NAME);
  Fake.AddFunc(FN_BEYOND, FN_BEYOND + $100, 'Beyond');
  Fake.AddFunc(FN_MAIN, FN_MAIN + $100, 'MainLoop');
  Tls := T.Locator().TlsTemplateAddr;
  Fake.HasLocator := True;
  Fake.Loc := T.Locator();
  Fake.Known := MakeFibreVar('Counter', 6, Int64(Tls + $10));
  Arch := TFakeArch.Create();

  { Fibre 101, parked: Worker (SavedPC), Outer, the trampoline, and a chain
    that goes on above it }
  PutFrame(T.Memory, Stack + $700, Stack + $800, FN_B + 5);
  PutFrame(T.Memory, Stack + $800, Stack + $900, FN_TRAMP + 9);
  PutFrame(T.Memory, Stack + $900, Stack + $A00, FN_BEYOND + 1);
  T.SetSaved(1, Stack + $600, FN_A + 7, Stack + $700);
  { Fibre 102 never ran: FiberSpawn's synthetic frame, SavedFP 0 }
  T.SetSaved(2, Stack2 + $F00, FN_TRAMP, 0);
  { Fibre 103: its saved frame pointer is inside another stack }
  T.SetSaved(3, Stack2 + $F00, FN_A + 1, Stack + $700);
  { Fibre 105: invalid saved registers }
  T.SetSaved(5, Stack + $600, FN_A + 7, Stack + $700);
  { The stop thread (501) runs fibre 100: MainLoop, Outer, the trampoline
    and, above it, a routine }
  PutFrame(T.Memory, Stack2 + $100, Stack2 + $200, FN_B + 1);
  PutFrame(T.Memory, Stack2 + $200, Stack2 + $300, FN_TRAMP + 2);
  PutFrame(T.Memory, Stack2 + $300, Stack2 + $400, FN_BEYOND + 3);
  FillByte(T.Memory.Regs, SizeOf(T.Memory.Regs), 0);
  T.Memory.Regs.PC := FN_MAIN + 3;
  T.Memory.Regs.SP := Stack2 + $80;
  T.Memory.Regs.R[X86_RBP] := Stack2 + $100;
  T.Memory.HaveRegs := True;
  T.Memory.StopTid := 501;
  T.Memory.AttachOk := True;
  T.Memory.PutU32(T.SlotBlockOf(0) + $10, 42);
  T.Memory.PutU32(T.SlotBlockOf(1) + $10, 7);

  Eng := TDebuggerEngine.Create(T.Memory, Fake, Arch);
  Eng.Attach(1);
  Eng.AttachFibreTable();
  Check('stop thread id comes from the controller', Eng.StopThreadId() = 501,
    IntToStr(Int64(Eng.StopThreadId())));
  Check('the engine builds a fibre table reader', Eng.FibreTable() <> nil);
  Check('the reader sees the six fibres', Eng.FibreTable().FibreCount() = 6);

  { The stopped thread's stack, no selection: unchanged behaviour, the walk
    goes on above the trampoline }
  Plain := Eng.GetStackFrames();
  Check('no selection: the stop thread stack, as before',
    NamesOf(Plain) = 'MainLoop,Outer,' + TRAMP_NAME + ',Beyond', NamesOf(Plain));
  Check('no selection: SelectedFibreId is 0', Eng.SelectedFibreId = 0);

  { Walk from a register set given by the caller }
  Check('GetStackFramesFrom walks the registers it is given',
    NamesOf(Eng.GetStackFramesFrom(T.Memory.Regs)) = NamesOf(Plain));
  Lines := Eng.GetCallStackFrom(T.Memory.Regs, 2);
  Check('GetCallStackFrom formats the same frames',
    (Length(Lines) = 2) and (Pos('#0 MainLoop', Lines[0]) = 0), IntToStr(Length(Lines)));

  { A parked fibre }
  Check('select parked fibre 101', Eng.SelectFibre(101));
  Check('selected id is kept', Eng.SelectedFibreId = 101);
  F := Eng.GetStackFrames();
  Check('parked fibre: saved chain, stops at the trampoline',
    NamesOf(F) = 'Worker,Outer,' + TRAMP_NAME, NamesOf(F));
  Check('parked fibre: frame 0 is the saved PC', (Length(F) > 0) and (F[0].Address = FN_A + 7));
  F := Eng.GetStackFrames(2);
  Check('parked fibre: limit is honoured', Length(F) = 2);
  Lines := Eng.GetCallStack();
  Check('parked fibre: GetCallStack formats the fibre stack',
    (Length(Lines) = 3) and (Pos('#0 Worker', Lines[0]) = 0), IntToStr(Length(Lines)));
  Check('parked fibre: frame 0 selected', Eng.SelectedFrameIndex = 0);
  V := Eng.EvaluateExpression('Counter');
  Check('parked fibre: kind 6 variable reads its own slot block', V.Value = '7', V.Value);

  { Back to the stopped thread }
  Check('select none', Eng.SelectFibre(0));
  Check('select none: selection cleared', Eng.SelectedFibreId = 0);
  Check('select none: stop thread stack again',
    NamesOf(Eng.GetStackFrames()) = NamesOf(Plain));
  V := Eng.EvaluateExpression('Counter');
  Check('select none: kind 6 reads the stop thread''s context', V.Value = '42', V.Value);

  { A fibre that never ran }
  Check('select fibre 102', Eng.SelectFibre(102));
  F := Eng.GetStackFrames();
  Check('never-run fibre: one frame, the trampoline',
    (Length(F) = 1) and (F[0].FunctionName = TRAMP_NAME), NamesOf(F));

  { A chain that leaves the fibre's stack bounds }
  Check('select fibre 103', Eng.SelectFibre(103));
  F := Eng.GetStackFrames();
  Check('out-of-bounds chain: the walk stops at the stack bounds',
    NamesOf(F) = 'Worker', NamesOf(F));

  { A running fibre on the stop thread uses the thread's registers, and
    stops at the trampoline }
  Check('select running fibre 100', Eng.SelectFibre(100));
  F := Eng.GetStackFrames();
  Check('running fibre: the thread''s stack up to the trampoline',
    NamesOf(F) = 'MainLoop,Outer,' + TRAMP_NAME, NamesOf(F));

  { Refusals leave the previous selection alone }
  Check('running fibre on another thread is refused', not Eng.SelectFibre(104));
  Check('unknown fibre id is refused', not Eng.SelectFibre(4242));
  Check('invalid saved registers are refused', not Eng.SelectFibre(105));
  Check('a refusal keeps the selection', Eng.SelectedFibreId = 100);
  Eng.SelectFibre(0);

  { Every resume drops the table's cache (the fake controller refuses to
    resume, which still goes through the engine's resume path) }
  Eng.FibreTable().GetFibre(1, E);
  T.SetSaved(1, Stack + $600, FN_A + 9, Stack + $700);
  Eng.FibreTable().GetFibre(1, E);
  Check('table reads are cached between stops', E.SavedPC = FN_A + 7);
  Eng.Resume();
  Eng.FibreTable().GetFibre(1, E);
  Check('Resume invalidates the table cache', E.SavedPC = FN_A + 9);
  T.SetSaved(1, Stack + $600, FN_A + 11, Stack + $700);
  Eng.Step();
  Eng.FibreTable().GetFibre(1, E);
  Check('Step invalidates the table cache', E.SavedPC = FN_A + 11);
  T.SetSaved(1, Stack + $600, FN_A + 7, Stack + $700);

  { No table: nothing to select }
  Eng.Free();
  Fake.HasLocator := False;
  Eng := TDebuggerEngine.Create(T.Memory, Fake, Arch);
  Eng.Attach(1);
  Eng.AttachFibreTable();
  Check('no locator: no table', Eng.FibreTable() = nil);
  Check('no locator: SelectFibre is refused', not Eng.SelectFibre(101));
  Check('no locator: the stop thread stack is still walked',
    NamesOf(Eng.GetStackFrames()) = NamesOf(Plain));
  V := Eng.EvaluateExpression('Counter');
  Check('no locator: kind 6 shows <no fibre context>', V.Value = NO_FIBRE_CONTEXT_TEXT, V.Value);

  { An adapter that cannot report the thread: no default context }
  Fake.HasLocator := True;
  Eng.Free();
  T.Memory.StopTid := 0;
  Eng := TDebuggerEngine.Create(T.Memory, Fake, Arch);
  Eng.Attach(1);
  Eng.AttachFibreTable();
  Check('unknown stop thread: id is 0', Eng.StopThreadId() = 0);
  V := Eng.EvaluateExpression('Counter');
  Check('unknown stop thread: kind 6 shows <no fibre context>',
    V.Value = NO_FIBRE_CONTEXT_TEXT, V.Value);
  Check('unknown stop thread: a parked fibre can still be selected', Eng.SelectFibre(101));
  V := Eng.EvaluateExpression('Counter');
  Check('unknown stop thread: ... and its variable read', V.Value = '7', V.Value);
  Check('unknown stop thread: a running fibre is refused', not Eng.SelectFibre(100));

  Eng.Free();
  T.Free();
end;

{ Hardware watchpoints in fibre-local slot blocks (E8).  The fake table has
  fibre 100 at block 0 and fibre 101 at block 1, each 64 bytes, back to back. }
procedure TestWatchFibreSlot;
var
  E: TFibreEntry;
  Base0, Base1: UInt64;
  Before: Int;
begin
  WriteLn('watchpoints in fibre-local slot blocks');
  StepWorld(True);
  Base0 := SW_T.SlotBlockOf(0);
  Base1 := SW_T.SlotBlockOf(1);
  Check('inside the block of fibre 100',
    SW_Eng.WatchInFibreSlotBlock(Base0 + 8, 4, E) and (E.Id = 100));
  Check('inside the block of fibre 101',
    SW_Eng.WatchInFibreSlotBlock(Base1 + 8, 4, E) and (E.Id = 101));
  Check('last byte of a block',
    SW_Eng.WatchInFibreSlotBlock(Base0 + 63, 1, E) and (E.Id = 100));
  Check('straddles the start of a block',
    SW_Eng.WatchInFibreSlotBlock(Base0 - 4, 8, E) and (E.Id = 100));
  Check('one byte past the end of block 1: no',
    not SW_Eng.WatchInFibreSlotBlock(Base1 + 64, 1, E));
  Check('one byte before block 0: no',
    not SW_Eng.WatchInFibreSlotBlock(Base0 - 1, 1, E));
  Check('an ordinary address: no',
    not SW_Eng.WatchInFibreSlotBlock(UInt64($9000), 4, E));

  { SetWatch on a fibre-local variable: its address is in the selected
    fibre's block, so the warning names fibre 100 }
  SW_Fake.Known := MakeFibreVar('Counter', 6, Int64(SW_T.Locator().TlsTemplateAddr + $10));
  SW_Proc.WatchOk := True;
  Check('SetWatch arms a fibre-local variable', SW_Eng.SetWatch('Counter', wtWrite));
  Check('warning names the fibre', Pos('fibre 100', SW_Eng.WatchWarning) >= 0,
    SW_Eng.WatchWarning);
  Check('warning says the watch covers only the threads it was armed on',
    Pos('watches only the threads it was armed on', SW_Eng.WatchWarning) >= 0);

  { A watch elsewhere: armed, no warning, and the warning is cleared }
  SW_Fake.Known := MakeFibreVar('Counter', 0, 0);
  SW_Fake.Known.Address := UInt64($9000);
  Check('SetWatch on an ordinary address arms', SW_Eng.SetWatch('Counter', wtWrite));
  Check('no warning outside the blocks', SW_Eng.WatchWarning = '', SW_Eng.WatchWarning);
  StepWorldFree();

  { No table: nothing is checked, nothing is read }
  StepWorld(False);
  SW_Proc.WatchOk := True;
  Base0 := SW_T.SlotBlockOf(0);
  Before := SW_T.Memory.ReadCount;
  Check('no table: no fibre block', not SW_Eng.WatchInFibreSlotBlock(Base0 + 8, 4, E));
  Check('no table: no read made', SW_T.Memory.ReadCount = Before,
    'reads=' + IntToStr(SW_T.Memory.ReadCount));
  SW_Fake.Known := MakeFibreVar('Counter', 0, 0);
  SW_Fake.Known.Address := UInt64($9000);
  Check('no table: SetWatch arms and warns about nothing',
    SW_Eng.SetWatch('Counter', wtWrite) and (SW_Eng.WatchWarning = ''));
  StepWorldFree();
end;

begin
  WriteLn('Fibre table reader tests');
  TestFewFibres();
  TestManyFibresLazy();
  TestUnknownVersion();
  TestMissingHeader();
  TestBadThreadTable();
  TestInvalidate();
  TestFibreLocal();
  TestEngineStack();
  TestStepOverPark();
  TestWatchFibreSlot();
  WriteLn();
  WriteLn(Passed, ' passed, ', Failed, ' failed');
  if Failed > 0 then
    Halt(1);
end.
