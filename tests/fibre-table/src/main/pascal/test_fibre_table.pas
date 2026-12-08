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
  unchanged.  Exit code 0 when every check passes.
}
program test_fibre_table;

uses
  SysUtils, opdf_types, pdr_ports, pdr_fibres, pdr_typesys;

type
  { A debug-info reader that knows one variable (Known: 'Counter' in the
    tests, TypeID 1, an Integer) and one type.  Every other query finds
    nothing.  Only the queries TTypeSystem makes for a variable matter. }
  TFakeDebugInfo = class(TObject, IDebugInfoReader)
  public
    Known: TVariableInfo;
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

function TFakeDebugInfo.FindLineByAddress(Address: UInt64; out LineInfo: TLineInfo): Boolean;
begin
  Result := False;
end;

function TFakeDebugInfo.GetFileLineEntries(const FileName: String): TLineInfoArray;
begin
  SetLength(Result, 0);
end;

function TFakeDebugInfo.FindFunctionByAddress(Address: UInt64; out FuncInfo: TFunctionInfo): Boolean;
begin
  Result := False;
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
  Result := False;
end;

function TFakeDebugInfo.FindFibreTableLocator(out Locator: TFibreTableLocator): Boolean;
begin
  Result := False;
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

begin
  WriteLn('Fibre table reader tests');
  TestFewFibres();
  TestManyFibresLazy();
  TestUnknownVersion();
  TestMissingHeader();
  TestBadThreadTable();
  TestInvalidate();
  TestFibreLocal();
  WriteLn();
  WriteLn(Passed, ' passed, ', Failed, ' failed');
  if Failed > 0 then
    Halt(1);
end.
