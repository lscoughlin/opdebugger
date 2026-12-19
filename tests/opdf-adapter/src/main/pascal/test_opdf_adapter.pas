{
  OPDF Adapter Unit Tests

  Copyright (c) 2026 Graeme Geldenhuys

  SPDX-License-Identifier: BSD-3-Clause

  Writes OPDF files with TOPDFWriter (a header, a recGlobalVarEx with
  LocationExpr 6, a recFibreTable) to a temporary directory and loads them
  through TOPDFReaderAdapter.Load.  Checks that the fibre-local variable is
  found by name with LocationExpr 6, that FindFibreTableLocator returns the
  four locator addresses with the load slide applied (zero addresses stay
  zero), that a locator of an unknown version is ignored and the first
  known one wins, and that a file without the records gives False.  Exit
  code 0 when every check passes.
}
program test_opdf_adapter;

uses
  SysUtils, IO.Files, Streams, opdf_types, opdf_io, pdr_ports, pdr_opdf_adapter;

var
  Passed: Int = 0;
  Failed: Int = 0;
  GTempDir: String;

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

{ Write Bytes to GTempDir + BaseName + Ext }
procedure WriteFixture(const BaseName, Ext: String; const Bytes: String);
begin
  WriteFile(GTempDir + BaseName + Ext, Bytes);
end;

{ A binary file that is not any known format, so the adapter takes the
  external .opdf file next to it.  Returns the binary's path. }
function WriteBinary(const BaseName: String): String;
begin
  Result := GTempDir + BaseName + '.bin';
  WriteFile(Result, #0#17#34#51#68#85);
end;

{ Raw recFibreTable record with an explicit LocatorVersion, for a version
  this reader does not know. }
procedure WriteRawFibreTable(AStream: TMemoryOutputStream; AVersion: Byte);
var
  RecHeader: TOPDFRecordHeader;
  Payload: TDefFibreTable;
begin
  RecHeader.RecType := Ord(recFibreTable);
  RecHeader.RecSize := SizeOf(TDefFibreTable);
  Payload.LocatorVersion := AVersion;
  Payload.FibreTableAddr := $7000;
  Payload.ThreadTableAddr := $7100;
  Payload.SwitchRoutineAddr := $7200;
  Payload.TlsTemplateAddr := $7300;
  AStream.Write(@RecHeader, SizeOf(RecHeader));
  AStream.Write(@Payload, SizeOf(Payload));
end;

{ The fixture: a header, one fibre-local global (kind 6, link-time address
  $1000), and one table locator with the given addresses. }
function BuildFixtureBytes(ATls: UInt64): String;
var
  S: TMemoryOutputStream;
  W: TOPDFWriter;
begin
  S := TMemoryOutputStream.Create();
  try
    W := TOPDFWriter.Create(S, archX86_64, 8);
    try
      W.WriteHeader();
      W.WriteGlobalVarEx('gTls', 77, 6, $1000);
      W.WriteFibreTable($2000, $3000, $4000, ATls);
      W.Finalize();
    finally
      W.Free();
    end;
    Result := S.ToString();
  finally
    S.Free();
  end;
end;

function LoadAdapter(const BinPath: String): TOPDFReaderAdapter;
begin
  Result := TOPDFReaderAdapter.Create();
  if not Result.Load(BinPath) then
    WriteLn('        (Load failed for ', BinPath, ')');
end;

procedure TestFullFixtureAndSlide;
var
  A: TOPDFReaderAdapter;
  V: TVariableInfo;
  L: TFibreTableLocator;
  DiffBefore: Int64;
begin
  WriteFixture('full', '.opdf', BuildFixtureBytes($1100));
  A := LoadAdapter(WriteBinary('full'));
  try
    Check('full: variable found by name', A.FindVariable('gTls', V));
    Check('full: LocationExpr is 6', V.LocationExpr = 6, 'got ' + IntToStr(V.LocationExpr));
    Check('full: LocationData before slide', V.LocationData = $1000,
      'got ' + IntToStr(V.LocationData));
    Check('full: Address is 0', V.Address = 0);
    DiffBefore := V.LocationData - Int64($1100);

    Check('full: locator found', A.FindFibreTableLocator(L));
    Check('full: locator version', L.LocatorVersion = FIBRE_TABLE_LOCATOR_VERSION);
    Check('full: locator addresses before slide',
      (L.FibreTableAddr = $2000) and (L.ThreadTableAddr = $3000) and
      (L.SwitchRoutineAddr = $4000) and (L.TlsTemplateAddr = $1100));

    A.SetSlide($10000);
    { FindVariable returns a copy: look the variable up again after the slide }
    Check('full: variable found after slide', A.FindVariable('gTls', V));
    Check('full: LocationData slid by the load slide', V.LocationData = $11000,
      'got ' + IntToStr(V.LocationData));
    Check('full: locator addresses slid',
      A.FindFibreTableLocator(L) and
      (L.FibreTableAddr = $12000) and (L.ThreadTableAddr = $13000) and
      (L.SwitchRoutineAddr = $14000) and (L.TlsTemplateAddr = $11100));
    Check('LocationData - TlsTemplateAddr is slide-independent',
      (V.LocationData - Int64(L.TlsTemplateAddr)) = DiffBefore,
      'before ' + IntToStr(DiffBefore) + ' after ' +
      IntToStr(V.LocationData - Int64(L.TlsTemplateAddr)));
  finally
    A.Free();
  end;
end;

procedure TestZeroTlsStaysZero;
var
  A: TOPDFReaderAdapter;
  L: TFibreTableLocator;
begin
  WriteFixture('zerotls', '.opdf', BuildFixtureBytes(0));
  A := LoadAdapter(WriteBinary('zerotls'));
  try
    A.SetSlide($10000);
    Check('zero TlsTemplateAddr: locator found', A.FindFibreTableLocator(L));
    Check('zero TlsTemplateAddr: stays zero (absent)', L.TlsTemplateAddr = 0);
    Check('zero TlsTemplateAddr: other addresses slid', L.FibreTableAddr = $12000);
  finally
    A.Free();
  end;
end;

procedure TestUnknownVersionIgnored;
var
  S: TMemoryOutputStream;
  W: TOPDFWriter;
  A: TOPDFReaderAdapter;
  L: TFibreTableLocator;
  V: TVariableInfo;
begin
  S := TMemoryOutputStream.Create();
  try
    W := TOPDFWriter.Create(S, archX86_64, 8);
    try
      W.WriteHeader();
      W.WriteGlobalVarEx('gTls', 77, 6, $1000);
      WriteRawFibreTable(S, FIBRE_TABLE_LOCATOR_VERSION + 1);
      W.Finalize();
    finally
      W.Free();
    end;
    WriteFixture('unknownver', '.opdf', S.ToString());
  finally
    S.Free();
  end;
  A := LoadAdapter(WriteBinary('unknownver'));
  try
    Check('unknown locator version: no locator', not A.FindFibreTableLocator(L));
    Check('unknown locator version: zeroed result', L.FibreTableAddr = 0);
    Check('unknown locator version: variable still loads', A.FindVariable('gTls', V));
  finally
    A.Free();
  end;
end;

procedure TestFirstKnownLocatorWins;
var
  S: TMemoryOutputStream;
  W: TOPDFWriter;
  A: TOPDFReaderAdapter;
  L: TFibreTableLocator;
begin
  S := TMemoryOutputStream.Create();
  try
    W := TOPDFWriter.Create(S, archX86_64, 8);
    try
      W.WriteHeader();
      WriteRawFibreTable(S, 99);
      W.WriteFibreTable($2000, $3000, $4000, $1100);
      W.WriteFibreTable($5000, $6000, $7000, $8100);
      W.Finalize();
    finally
      W.Free();
    end;
    WriteFixture('firstwins', '.opdf', S.ToString());
  finally
    S.Free();
  end;
  A := LoadAdapter(WriteBinary('firstwins'));
  try
    Check('first wins: locator found', A.FindFibreTableLocator(L));
    Check('first wins: unknown version skipped, first known kept',
      L.FibreTableAddr = $2000, 'got ' + IntToStr(L.FibreTableAddr));
  finally
    A.Free();
  end;
end;

procedure TestNoRecords;
var
  S: TMemoryOutputStream;
  W: TOPDFWriter;
  A: TOPDFReaderAdapter;
  L: TFibreTableLocator;
  V: TVariableInfo;
begin
  S := TMemoryOutputStream.Create();
  try
    W := TOPDFWriter.Create(S, archX86_64, 8);
    try
      W.WriteHeader();
      W.Finalize();
    finally
      W.Free();
    end;
    WriteFixture('norecs', '.opdf', S.ToString());
  finally
    S.Free();
  end;
  A := LoadAdapter(WriteBinary('norecs'));
  try
    Check('no records: locator returns False', not A.FindFibreTableLocator(L));
    Check('no records: variable not found', not A.FindVariable('gTls', V));
  finally
    A.Free();
  end;
end;

begin
  GTempDir := GetTempDir() + 'opdf_adapter_test_' + IntToStr(GetProcessID()) + DirectorySeparator;
  ForceDirectories(GTempDir);

  WriteLn('OPDF adapter tests');
  TestFullFixtureAndSlide();
  TestZeroTlsStaysZero();
  TestUnknownVersionIgnored();
  TestFirstKnownLocatorWins();
  TestNoRecords();

  DeleteTree(GTempDir);
  WriteLn();
  WriteLn(Passed, ' passed, ', Failed, ' failed');
  if Failed > 0 then
    Halt(1);
end.
