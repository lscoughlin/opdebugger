{
  PDR Debugger - Fibre Table Reader

  Copyright (c) 2026 Graeme Geldenhuys

  SPDX-License-Identifier: BSD-3-Clause

  TFibreTableReader implements IFibreTable (pdr_ports.pas): it reads the
  fibre table and the per-thread table that the Blaise runtime publishes in
  process memory, using only IProcessController.ReadMemory.  The layouts are
  those of the Blaise runtime ABI document (docs/runtime-abi.adoc in the
  Blaise repository): table header, version 1, 64 bytes; fibre table entry,
  version 1, 128 bytes; per-thread entry, 32 bytes; slot context header,
  64 bytes, whose SlotBlock is at offset 8.

  Contract
    * Never raises.  A missing locator address, unreadable memory, a wrong
      magic, a version this reader does not know, an absurd entry size or
      count, an out-of-range index: each gives an empty result and a status
      (ftsNoTable or ftsUnsupportedVersion) with a message.
    * Reads are lazy.  The header is read on the first query, an entry on
      the first request for its index, the per-thread table on the first
      thread query.  Everything is cached until Invalidate; the engine calls
      Invalidate on every resume of the debuggee.
    * The reader trusts no pointer.  It never reads past the published
      HeaderSize, EntrySize or EntryCapacity, and it clamps them (the
      entry count to the capacity and to MAX_FIBRE_ENTRIES).
    * ThreadCount and ThreadEntry list the in-use per-thread entries (an
      entry with OsThreadId 0 is unused and is skipped).  They read the
      per-thread table once, on the first call, until Invalidate.
    * Single-threaded: the debugger is one thread, the debuggee is stopped.

  TFakeFibreTable and TFakeProcessMemory are test support: a builder that
  writes both tables and their slot contexts into a memory buffer in the
  real layout, and an IProcessController that serves that buffer and
  counts its reads.  Other pdr cards use them to test without a running
  Blaise program.  They are not used by pdr itself.  TFakeProcessMemory also
  serves a register set (Regs, HaveRegs) and a stop thread id (StopTid),
  and can be made to accept Attach (AttachOk) so an engine can be put in
  its paused state over it; TFakeFibreTable adds stack regions and stack
  bounds (AddRegion, SetStack) for call stack tests.
}
unit pdr_fibres;

interface

uses
  Classes, SysUtils, opdf_types, pdr_ports;

const
  { Table header (both tables) }
  FIBRE_HEADER_SIZE = 64;
  FIBRE_ENTRY_SIZE = 128;
  THREAD_ENTRY_SIZE = 32;
  CONTEXT_HEADER_SIZE = 64;
  FIBRE_TABLE_VERSION = 1;
  THREAD_TABLE_VERSION = 1;
  { Upper bound the reader accepts for an entry count (a bad header must
    not make it allocate without limit) }
  MAX_FIBRE_ENTRIES = 4194304;
  MAX_FIBRE_NAME = 255;

  { TFibreEntry.State values (runtime ABI, "States") }
  FIBRE_STATE_FREE = 0;
  FIBRE_STATE_READY = 1;
  FIBRE_STATE_RUNNING = 2;
  FIBRE_STATE_SLEEPING = 3;
  FIBRE_STATE_BLOCKED = 4;
  FIBRE_STATE_DONE = 5;
  FIBRE_STATE_FAILED = 6;
  FIBRE_STATE_CANCELLED = 7;
  FIBRE_STATE_SWITCHED = 8;

  { TFibreEntry.Flags bits }
  FIBRE_FLAG_ROOT = 1;
  FIBRE_FLAG_BOUND = 2;
  FIBRE_FLAG_CANCEL_PENDING = 4;

type
  TByteBuf = array[0..1048575] of Byte;
  PByteBuf = ^TByteBuf;

  TFibreTableReader = class(TObject, IFibreTable)
  private
    FMemory: IProcessController;
    FLocator: TFibreTableLocator;
    FAttached: Boolean;
    FHeaderRead: Boolean;
    FStatus: TFibreTableStatus;
    FStatusText: String;
    FVersion: UInt32;
    FEntrySize: UInt32;
    FEntryCount: Int;
    FEntryCapacity: Int;
    FEntriesAddr: UInt64;
    { Cache of read entries: FSlot[Index] is 0 (not read) or position + 1
      in FEntries, which grows by append. }
    FSlot: array of Int32;
    FEntries: array of TFibreEntry;
    FEntriesUsed: Int;
    FThreadTableRead: Boolean;
    FThreadTableOk: Boolean;
    FThreadIds: array of UInt64;
    FThreadCtx: array of UInt64;
    procedure ResetCache;
    procedure EnsureHeader;
    procedure EnsureThreadTable;
    function ReadBytes(Address: UInt64; Size: UInt32; Buffer: Pointer): Boolean;
  public
    constructor Create;
    procedure Attach(AMemory: IProcessController; const ALocator: TFibreTableLocator);
    procedure Invalidate;
    function Status: TFibreTableStatus;
    function StatusText: String;
    function Version: UInt32;
    function FibreCount: Int;
    function GetFibre(Index: Int; out Entry: TFibreEntry): Boolean;
    function EntryByID(Id: UInt64; out Entry: TFibreEntry): Boolean;
    function CurrentContextOfThread(Tid: UInt64): UInt64;
    function ThreadCount: Int;
    function ThreadEntry(Index: Int; out OsThread, ActiveContext: UInt64): Boolean;
    function SlotBlockBase(Context: UInt64): UInt64;
    function FibreName(const Entry: TFibreEntry): String;
  end;

  { An IProcessController over one flat byte buffer at a base address.
    Only ReadMemory, WriteMemory and GetCpuArch do anything; the rest
    report failure.  ReadCount counts ReadMemory calls. }
  TFakeProcessMemory = class(TObject, IProcessController)
  public
    Base: UInt64;
    Data: array of Byte;
    ReadCount: Int;
    { What GetRegisters returns (HaveRegs False: it fails) and what
      GetStopThreadId returns }
    Regs: TRegisters;
    HaveRegs: Boolean;
    StopTid: UInt64;
    { Attach and Detach succeed when this is True (an engine can then be
      put in its paused state over this fake) }
    AttachOk: Boolean;
    constructor Create(ABase: UInt64; ASize: Int);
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
    { Plain buffer access by address (no read counting) }
    procedure PutU64(Address: UInt64; Value: UInt64);
    procedure PutU32(Address: UInt64; Value: UInt32);
    function GetU64(Address: UInt64): UInt64;
  end;

  { Builds a fibre table, a per-thread table and slot contexts in a
    TFakeProcessMemory, in the real version 1 layout.  Capacities are fixed
    at Create.  The memory is at base address FAKE_BASE; the addresses of
    the tables, contexts and slot blocks are real addresses inside it, so a
    kind 6 resolution can read the slot blocks back. }
  TFakeFibreTable = class(TObject)
  private
    FFibreCap: Int;
    FThreadCap: Int;
    FFibreHdr: UInt64;
    FFibreEntries: UInt64;
    FThreadHdr: UInt64;
    FThreadEntries: UInt64;
    FContexts: UInt64;
    FSlots: UInt64;
    FNames: UInt64;
    FSlotSize: Int;
    FCount: Int;
    FThreadCount: Int;
  public
    Memory: TFakeProcessMemory;
    TlsTemplate: UInt64;
    constructor Create(AFibreCapacity, AThreadCapacity, ASlotSize: Int);
    destructor Destroy; override;
    { Add a fibre entry with its own context and slot block.  Returns the
      entry index.  Gen is 0 (even); change it with SetGen. }
    function AddFibre(Id: UInt64; State, Flags: UInt32;
      const Name: String): Int;
    procedure SetSaved(Index: Int; SP, PC, FP: UInt64);
    procedure SetThreads(Index: Int; Cur, Last, Bound: UInt64);
    { The entry's stack base and size }
    procedure SetStack(Index: Int; Base: UInt64; Size: Int64);
    procedure SetState(Index: Int; State: UInt32);
    procedure SetGen(Index: Int; Gen: UInt64);
    { The entry's context header address / slot block address }
    function ContextOf(Index: Int): UInt64;
    function SlotBlockOf(Index: Int): UInt64;
    { Add a per-thread table entry }
    procedure AddThread(Tid, ActiveCtx, RootCtx: UInt64; Flags: UInt32);
    procedure SetThreadActive(Tid, ActiveCtx: UInt64);
    { Corrupt the fibre table header for the negative tests }
    procedure SetVersion(V: UInt32);
    procedure BreakMagic;
    procedure SetEntryCount(N: Int64);
    procedure SetEntrySize(N: UInt32);
    { Append a zeroed region of Size bytes to the buffer and return its
      address (for stacks and other memory a test needs beside the table) }
    function AddRegion(Size: Int): UInt64;
    { The locator for this table (addresses as the reader takes them) }
    function Locator: TFibreTableLocator;
  end;

const
  FAKE_BASE = $100000;

implementation

const
  FIBRE_MAGIC = 'BLFIBTBL';
  THREAD_MAGIC = 'BLTHRTBL';

{ TFibreTableReader }

constructor TFibreTableReader.Create;
begin
  inherited Create();
  FAttached := False;
  FStatus := ftsNotAttached;
  FStatusText := '';
  FHeaderRead := False;
  FMemory := nil;
end;

procedure TFibreTableReader.ResetCache;
begin
  FHeaderRead := False;
  FStatus := ftsNotAttached;
  FStatusText := '';
  FVersion := 0;
  FEntrySize := 0;
  FEntryCount := 0;
  FEntryCapacity := 0;
  FEntriesAddr := 0;
  FEntriesUsed := 0;
  SetLength(FSlot, 0);
  SetLength(FEntries, 0);
  FThreadTableRead := False;
  FThreadTableOk := False;
  SetLength(FThreadIds, 0);
  SetLength(FThreadCtx, 0);
end;

procedure TFibreTableReader.Attach(AMemory: IProcessController;
  const ALocator: TFibreTableLocator);
begin
  FMemory := AMemory;
  FLocator := ALocator;
  FAttached := (AMemory <> nil) and (ALocator.FibreTableAddr <> 0);
  ResetCache();
end;

procedure TFibreTableReader.Invalidate;
begin
  ResetCache();
end;

function TFibreTableReader.ReadBytes(Address: UInt64; Size: UInt32;
  Buffer: Pointer): Boolean;
begin
  Result := False;
  if (FMemory = nil) or (Address = 0) then
    Exit;
  Result := FMemory.ReadMemory(Address, Size, Buffer);
end;

procedure TFibreTableReader.EnsureHeader;
var
  Buf: array of Byte;
  I: Int;
  MagicOk: Boolean;
  HdrSize: UInt32;
  Cnt, Cap: Int64;
  Expected: String;
begin
  if FHeaderRead then
    Exit;
  FHeaderRead := True;
  FStatus := ftsNoTable;
  FStatusText := 'no fibre table';
  if not FAttached then
  begin
    FStatus := ftsNotAttached;
    FStatusText := '';
    Exit;
  end;
  SetLength(Buf, FIBRE_HEADER_SIZE);
  if not ReadBytes(FLocator.FibreTableAddr, FIBRE_HEADER_SIZE, @Buf[0]) then
    Exit;
  Expected := FIBRE_MAGIC;
  MagicOk := True;
  for I := 0 to 7 do
    if Buf[I] <> Ord(Expected[I]) then
      MagicOk := False;
  if not MagicOk then
    Exit;
  FVersion := PUInt32(@Buf[8])^;
  if FVersion <> FIBRE_TABLE_VERSION then
  begin
    FStatus := ftsUnsupportedVersion;
    FStatusText := 'fibre table version ' + IntToStr(FVersion) + ' is not supported';
    Exit;
  end;
  HdrSize := PUInt32(@Buf[12])^;
  FEntrySize := PUInt32(@Buf[16])^;
  Cnt := PInt64(@Buf[24])^;
  Cap := PInt64(@Buf[32])^;
  FEntriesAddr := PUInt64(@Buf[40])^;
  { A version 1 reader needs the 128-byte layout: a smaller published entry
    size cannot hold the fields, and a header smaller than the fields read
    above is not this version's header. }
  if (HdrSize < FIBRE_HEADER_SIZE) or (FEntrySize < FIBRE_ENTRY_SIZE) or
     (FEntrySize > 65536) or (FEntriesAddr = 0) then
    Exit;
  if (Cnt < 0) or (Cap < 0) then
    Exit;
  if Cnt > Cap then
    Cnt := Cap;
  if Cnt > MAX_FIBRE_ENTRIES then
    Cnt := MAX_FIBRE_ENTRIES;
  FEntryCount := Int(Cnt);
  FEntryCapacity := Int(Cap);
  SetLength(FSlot, FEntryCount);
  FStatus := ftsOk;
  FStatusText := '';
end;

function TFibreTableReader.Status: TFibreTableStatus;
begin
  EnsureHeader();
  Result := FStatus;
end;

function TFibreTableReader.StatusText: String;
begin
  EnsureHeader();
  Result := FStatusText;
end;

function TFibreTableReader.Version: UInt32;
begin
  EnsureHeader();
  Result := FVersion;
end;

function TFibreTableReader.FibreCount: Int;
begin
  EnsureHeader();
  Result := 0;
  if FStatus = ftsOk then
    Result := FEntryCount;
end;

function TFibreTableReader.GetFibre(Index: Int; out Entry: TFibreEntry): Boolean;
var
  Buf: array of Byte;
  E: TFibreEntry;
  Pos: Int;
begin
  Result := False;
  Entry := E;
  EnsureHeader();
  if (FStatus <> ftsOk) or (Index < 0) or (Index >= FEntryCount) then
    Exit;
  if FSlot[Index] <> 0 then
  begin
    Entry := FEntries[FSlot[Index] - 1];
    Result := True;
    Exit;
  end;
  SetLength(Buf, FIBRE_ENTRY_SIZE);
  if not ReadBytes(FEntriesAddr + UInt64(Index) * UInt64(FEntrySize),
                   FIBRE_ENTRY_SIZE, @Buf[0]) then
    Exit;
  E.Index := Index;
  E.Gen := PUInt64(@Buf[0])^;
  E.Id := PUInt64(@Buf[8])^;
  E.State := PUInt32(@Buf[16])^;
  E.Flags := PUInt32(@Buf[20])^;
  E.SavedSP := PUInt64(@Buf[24])^;
  E.SavedPC := PUInt64(@Buf[32])^;
  E.SavedFP := PUInt64(@Buf[40])^;
  E.CurOsThread := PUInt64(@Buf[48])^;
  E.LastOsThread := PUInt64(@Buf[56])^;
  E.SwitchCount := PUInt64(@Buf[64])^;
  E.SlotBlock := PUInt64(@Buf[72])^;
  E.SlotSize := PInt64(@Buf[80])^;
  E.BoundOsThread := PUInt64(@Buf[88])^;
  E.StackBase := PUInt64(@Buf[96])^;
  E.StackSize := PInt64(@Buf[104])^;
  E.NameAddr := PUInt64(@Buf[112])^;
  E.Context := PUInt64(@Buf[120])^;
  { Saved registers are valid in the parked states with an even Gen }
  E.SavedValid := ((E.Gen and 1) = 0) and
    ((E.State = FIBRE_STATE_READY) or (E.State = FIBRE_STATE_SLEEPING) or
     (E.State = FIBRE_STATE_BLOCKED) or (E.State = FIBRE_STATE_SWITCHED));
  Pos := FEntriesUsed;
  SetLength(FEntries, Pos + 1);
  FEntries[Pos] := E;
  FEntriesUsed := Pos + 1;
  FSlot[Index] := Pos + 1;
  Entry := E;
  Result := True;
end;

function TFibreTableReader.EntryByID(Id: UInt64; out Entry: TFibreEntry): Boolean;
var
  I: Int;
  E: TFibreEntry;
begin
  Result := False;
  Entry := E;
  if Id = 0 then
    Exit;
  for I := 0 to FibreCount() - 1 do
    if GetFibre(I, E) and (E.State <> FIBRE_STATE_FREE) and (E.Id = Id) then
    begin
      Entry := E;
      Result := True;
      Exit;
    end;
end;

procedure TFibreTableReader.EnsureThreadTable;
var
  Buf: array of Byte;
  Ent: array of Byte;
  I, J, N: Int;
  MagicOk: Boolean;
  Expected: String;
  HdrSize, EntSize: UInt32;
  Cnt, Cap: Int64;
  EntriesAddr: UInt64;
begin
  if FThreadTableRead then
    Exit;
  FThreadTableRead := True;
  FThreadTableOk := False;
  if not FAttached or (FLocator.ThreadTableAddr = 0) then
    Exit;
  SetLength(Buf, FIBRE_HEADER_SIZE);
  if not ReadBytes(FLocator.ThreadTableAddr, FIBRE_HEADER_SIZE, @Buf[0]) then
    Exit;
  Expected := THREAD_MAGIC;
  MagicOk := True;
  for I := 0 to 7 do
    if Buf[I] <> Ord(Expected[I]) then
      MagicOk := False;
  if (not MagicOk) or (PUInt32(@Buf[8])^ <> THREAD_TABLE_VERSION) then
    Exit;
  HdrSize := PUInt32(@Buf[12])^;
  EntSize := PUInt32(@Buf[16])^;
  Cnt := PInt64(@Buf[24])^;
  Cap := PInt64(@Buf[32])^;
  EntriesAddr := PUInt64(@Buf[40])^;
  if (HdrSize < FIBRE_HEADER_SIZE) or (EntSize < THREAD_ENTRY_SIZE) or
     (EntSize > 65536) or (EntriesAddr = 0) or (Cnt < 0) or (Cap < 0) then
    Exit;
  if Cnt > Cap then
    Cnt := Cap;
  if Cnt > MAX_FIBRE_ENTRIES then
    Cnt := MAX_FIBRE_ENTRIES;
  N := Int(Cnt);
  SetLength(Ent, THREAD_ENTRY_SIZE);
  J := 0;
  SetLength(FThreadIds, N);
  SetLength(FThreadCtx, N);
  for I := 0 to N - 1 do
  begin
    if not ReadBytes(EntriesAddr + UInt64(I) * UInt64(EntSize),
                     THREAD_ENTRY_SIZE, @Ent[0]) then
      Continue;
    if PUInt64(@Ent[0])^ = 0 then
      Continue;
    FThreadIds[J] := PUInt64(@Ent[0])^;
    FThreadCtx[J] := PUInt64(@Ent[8])^;
    J := J + 1;
  end;
  SetLength(FThreadIds, J);
  SetLength(FThreadCtx, J);
  FThreadTableOk := True;
end;

function TFibreTableReader.CurrentContextOfThread(Tid: UInt64): UInt64;
var
  I: Int;
begin
  Result := 0;
  if Tid = 0 then
    Exit;
  EnsureThreadTable();
  if not FThreadTableOk then
    Exit;
  for I := 0 to Length(FThreadIds) - 1 do
    if FThreadIds[I] = Tid then
    begin
      Result := FThreadCtx[I];
      Exit;
    end;
end;

function TFibreTableReader.ThreadCount: Int;
begin
  EnsureThreadTable();
  Result := 0;
  if FThreadTableOk then
    Result := Length(FThreadIds);
end;

function TFibreTableReader.ThreadEntry(Index: Int; out OsThread,
  ActiveContext: UInt64): Boolean;
begin
  Result := False;
  OsThread := 0;
  ActiveContext := 0;
  if (Index < 0) or (Index >= ThreadCount()) then
    Exit;
  OsThread := FThreadIds[Index];
  ActiveContext := FThreadCtx[Index];
  Result := True;
end;

function TFibreTableReader.SlotBlockBase(Context: UInt64): UInt64;
var
  Buf: array of Byte;
begin
  Result := 0;
  if (Context = 0) or not FAttached then
    Exit;
  SetLength(Buf, 8);
  if not ReadBytes(Context + 8, 8, @Buf[0]) then
    Exit;
  Result := PUInt64(@Buf[0])^;
end;

function TFibreTableReader.FibreName(const Entry: TFibreEntry): String;
var
  B: array of Byte;
  I: Int;
  Len: Int;
  Str: String;
begin
  Result := '';
  if (Entry.NameAddr = 0) or not FAttached then
    Exit;
  SetLength(B, 1);
  Len := 0;
  while Len < MAX_FIBRE_NAME do
  begin
    if not ReadBytes(Entry.NameAddr + UInt64(Len), 1, @B[0]) then
      Break;
    if B[0] = 0 then
      Break;
    Len := Len + 1;
  end;
  if Len = 0 then
    Exit;
  SetLength(Str, Len);
  for I := 0 to Len - 1 do
  begin
    ReadBytes(Entry.NameAddr + UInt64(I), 1, @B[0]);
    Str[I] := B[0];
  end;
  Result := Str;
end;

{ TFakeProcessMemory }

constructor TFakeProcessMemory.Create(ABase: UInt64; ASize: Int);
begin
  inherited Create();
  Base := ABase;
  SetLength(Data, ASize);
  ReadCount := 0;
end;

function TFakeProcessMemory.Launch(const BinaryPath: String): Boolean;
begin
  Result := False;
end;

function TFakeProcessMemory.Attach(PID: Int): Boolean;
begin
  Result := AttachOk;
end;

function TFakeProcessMemory.Detach: Boolean;
begin
  Result := AttachOk;
end;

function TFakeProcessMemory.Resume: Boolean;
begin
  Result := False;
end;

function TFakeProcessMemory.Step: Boolean;
begin
  Result := False;
end;

function TFakeProcessMemory.ReadMemory(Address: UInt64; Size: UInt32;
  Buffer: Pointer): Boolean;
var
  Off: UInt64;
  I: Int;
  P: PByteBuf;
begin
  ReadCount := ReadCount + 1;
  Result := False;
  if (Address < Base) or (Size = 0) then
    Exit;
  Off := Address - Base;
  if Off + UInt64(Size) > UInt64(Length(Data)) then
    Exit;
  P := PByteBuf(Buffer);
  for I := 0 to Int(Size) - 1 do
    P^[I] := Data[Int(Off) + I];
  Result := True;
end;

function TFakeProcessMemory.WriteMemory(Address: UInt64; Size: UInt32;
  Buffer: Pointer): Boolean;
var
  Off: UInt64;
  I: Int;
  P: PByteBuf;
begin
  Result := False;
  if (Address < Base) or (Size = 0) then
    Exit;
  Off := Address - Base;
  if Off + UInt64(Size) > UInt64(Length(Data)) then
    Exit;
  P := PByteBuf(Buffer);
  for I := 0 to Int(Size) - 1 do
    Data[Int(Off) + I] := P^[I];
  Result := True;
end;

function TFakeProcessMemory.GetCpuArch(): TCpuArch;
begin
  Result := caX86_64;
end;

function TFakeProcessMemory.KillProcess(): Boolean;
begin
  Result := False;
end;

function TFakeProcessMemory.GetRegisters(out ARegs: TRegisters): Boolean;
begin
  ARegs := Regs;
  Result := HaveRegs;
end;

function TFakeProcessMemory.SetRegisters(const ARegs: TRegisters): Boolean;
begin
  Result := False;
end;

function TFakeProcessMemory.SetBreakpoint(Address: UInt64): Boolean;
begin
  Result := False;
end;

function TFakeProcessMemory.RemoveBreakpoint(Address: UInt64): Boolean;
begin
  Result := False;
end;

function TFakeProcessMemory.GetCurrentAddress: UInt64;
begin
  Result := 0;
end;

function TFakeProcessMemory.GetFrameBasePointer: UInt64;
begin
  Result := 0;
end;

function TFakeProcessMemory.GetLastBreakpointAddress: UInt64;
begin
  Result := 0;
end;

function TFakeProcessMemory.GetLastBreakpointRBP: UInt64;
begin
  Result := 0;
end;

function TFakeProcessMemory.SetCommandLineArgs(const Args: array of String): Boolean;
begin
  Result := False;
end;

function TFakeProcessMemory.SetWatchpoint(Address: UInt64; Size: Byte;
  WatchType: TWatchpointType): Int;
begin
  Result := -1;
end;

function TFakeProcessMemory.ClearWatchpoint(Slot: Int): Boolean;
begin
  Result := False;
end;

function TFakeProcessMemory.GetFiredWatchpoint: Int;
begin
  Result := -1;
end;

function TFakeProcessMemory.InjectCall(MethodAddr, SelfPtr: UInt64;
  ManagedReturn: Boolean; out RetValue: UInt64): Boolean;
begin
  RetValue := 0;
  Result := False;
end;

function TFakeProcessMemory.SendInterrupt: Boolean;
begin
  Result := False;
end;

function TFakeProcessMemory.GetLoadBase(const BinaryPath: String): UInt64;
begin
  Result := 0;
end;

function TFakeProcessMemory.GetTLSBase: UInt64;
begin
  Result := 0;
end;

function TFakeProcessMemory.GetStopThreadId: UInt64;
begin
  Result := StopTid;
end;

procedure TFakeProcessMemory.PutU64(Address: UInt64; Value: UInt64);
var
  V: UInt64;
begin
  V := Value;
  WriteMemory(Address, 8, @V);
end;

procedure TFakeProcessMemory.PutU32(Address: UInt64; Value: UInt32);
var
  V: UInt32;
begin
  V := Value;
  WriteMemory(Address, 4, @V);
end;

function TFakeProcessMemory.GetU64(Address: UInt64): UInt64;
var
  V: UInt64;
  Off: UInt64;
  I: Int;
  P: PByteBuf;
begin
  V := 0;
  Off := Address - Base;
  P := PByteBuf(@V);
  for I := 0 to 7 do
    P^[I] := Data[Int(Off) + I];
  Result := V;
end;

{ TFakeFibreTable }

constructor TFakeFibreTable.Create(AFibreCapacity, AThreadCapacity, ASlotSize: Int);
var
  Total: Int;
  Off: Int;
  I: Int;
  M: String;
begin
  inherited Create();
  FFibreCap := AFibreCapacity;
  FThreadCap := AThreadCapacity;
  FSlotSize := ASlotSize;
  FCount := 0;
  FThreadCount := 0;
  Off := 0;
  FFibreHdr := UInt64(FAKE_BASE + Off);
  Off := Off + FIBRE_HEADER_SIZE;
  FFibreEntries := UInt64(FAKE_BASE + Off);
  Off := Off + AFibreCapacity * FIBRE_ENTRY_SIZE;
  FThreadHdr := UInt64(FAKE_BASE + Off);
  Off := Off + FIBRE_HEADER_SIZE;
  FThreadEntries := UInt64(FAKE_BASE + Off);
  Off := Off + AThreadCapacity * THREAD_ENTRY_SIZE;
  FContexts := UInt64(FAKE_BASE + Off);
  Off := Off + AFibreCapacity * CONTEXT_HEADER_SIZE;
  FSlots := UInt64(FAKE_BASE + Off);
  Off := Off + AFibreCapacity * ASlotSize;
  FNames := UInt64(FAKE_BASE + Off);
  Off := Off + AFibreCapacity * 32;
  Total := Off;
  { The TLS template start: a link-time-looking address outside the buffer }
  TlsTemplate := $400000;
  Memory := TFakeProcessMemory.Create(FAKE_BASE, Total);

  M := FIBRE_MAGIC;
  for I := 0 to 7 do
    Memory.Data[Int(FFibreHdr - FAKE_BASE) + I] := Ord(M[I]);
  Memory.PutU32(FFibreHdr + 8, FIBRE_TABLE_VERSION);
  Memory.PutU32(FFibreHdr + 12, FIBRE_HEADER_SIZE);
  Memory.PutU32(FFibreHdr + 16, FIBRE_ENTRY_SIZE);
  Memory.PutU32(FFibreHdr + 20, 1);
  Memory.PutU64(FFibreHdr + 24, 0);
  Memory.PutU64(FFibreHdr + 32, UInt64(AFibreCapacity));
  Memory.PutU64(FFibreHdr + 40, FFibreEntries);
  Memory.PutU64(FFibreHdr + 48, 0);
  Memory.PutU64(FFibreHdr + 56, TlsTemplate);

  M := THREAD_MAGIC;
  for I := 0 to 7 do
    Memory.Data[Int(FThreadHdr - FAKE_BASE) + I] := Ord(M[I]);
  Memory.PutU32(FThreadHdr + 8, THREAD_TABLE_VERSION);
  Memory.PutU32(FThreadHdr + 12, FIBRE_HEADER_SIZE);
  Memory.PutU32(FThreadHdr + 16, THREAD_ENTRY_SIZE);
  Memory.PutU64(FThreadHdr + 24, 0);
  Memory.PutU64(FThreadHdr + 32, UInt64(AThreadCapacity));
  Memory.PutU64(FThreadHdr + 40, FThreadEntries);
end;

destructor TFakeFibreTable.Destroy;
begin
  Memory := nil;
  inherited Destroy();
end;

function TFakeFibreTable.ContextOf(Index: Int): UInt64;
begin
  Result := FContexts + UInt64(Index) * CONTEXT_HEADER_SIZE;
end;

function TFakeFibreTable.SlotBlockOf(Index: Int): UInt64;
begin
  Result := FSlots + UInt64(Index) * UInt64(FSlotSize);
end;

function TFakeFibreTable.AddFibre(Id: UInt64; State, Flags: UInt32;
  const Name: String): Int;
var
  E, C, N: UInt64;
  I, L: Int;
begin
  Result := FCount;
  if FCount >= FFibreCap then
    Exit;
  E := FFibreEntries + UInt64(FCount) * FIBRE_ENTRY_SIZE;
  C := ContextOf(FCount);
  Memory.PutU64(E + 0, 0);
  Memory.PutU64(E + 8, Id);
  Memory.PutU32(E + 16, State);
  Memory.PutU32(E + 20, Flags);
  Memory.PutU64(E + 72, SlotBlockOf(FCount));
  Memory.PutU64(E + 80, UInt64(FSlotSize));
  Memory.PutU64(E + 120, C);
  if Name <> '' then
  begin
    N := FNames + UInt64(FCount) * 32;
    L := Length(Name);
    if L > 31 then
      L := 31;
    for I := 0 to L - 1 do
      Memory.Data[Int(N - FAKE_BASE) + I] := Ord(Name[I]);
    Memory.PutU64(E + 112, N);
  end;
  { Slot context header: SlotPointer, SlotBlock, SlotSize, Version, Flags,
    Id, Entry }
  Memory.PutU64(C + 0, SlotBlockOf(FCount));
  Memory.PutU64(C + 8, SlotBlockOf(FCount));
  Memory.PutU64(C + 16, UInt64(FSlotSize));
  Memory.PutU32(C + 24, 1);
  Memory.PutU32(C + 28, Flags and 1);
  Memory.PutU64(C + 32, Id);
  Memory.PutU64(C + 40, E);
  FCount := FCount + 1;
  Memory.PutU64(FFibreHdr + 24, UInt64(FCount));
  Memory.PutU64(FFibreHdr + 48, UInt64(FCount));
end;

procedure TFakeFibreTable.SetSaved(Index: Int; SP, PC, FP: UInt64);
var
  E: UInt64;
begin
  E := FFibreEntries + UInt64(Index) * FIBRE_ENTRY_SIZE;
  Memory.PutU64(E + 24, SP);
  Memory.PutU64(E + 32, PC);
  Memory.PutU64(E + 40, FP);
end;

procedure TFakeFibreTable.SetStack(Index: Int; Base: UInt64; Size: Int64);
var
  E: UInt64;
begin
  E := FFibreEntries + UInt64(Index) * FIBRE_ENTRY_SIZE;
  Memory.PutU64(E + 96, Base);
  Memory.PutU64(E + 104, UInt64(Size));
end;

procedure TFakeFibreTable.SetThreads(Index: Int; Cur, Last, Bound: UInt64);
var
  E: UInt64;
begin
  E := FFibreEntries + UInt64(Index) * FIBRE_ENTRY_SIZE;
  Memory.PutU64(E + 48, Cur);
  Memory.PutU64(E + 56, Last);
  Memory.PutU64(E + 88, Bound);
end;

procedure TFakeFibreTable.SetState(Index: Int; State: UInt32);
begin
  Memory.PutU32(FFibreEntries + UInt64(Index) * FIBRE_ENTRY_SIZE + 16, State);
end;

procedure TFakeFibreTable.SetGen(Index: Int; Gen: UInt64);
begin
  Memory.PutU64(FFibreEntries + UInt64(Index) * FIBRE_ENTRY_SIZE, Gen);
end;

procedure TFakeFibreTable.AddThread(Tid, ActiveCtx, RootCtx: UInt64; Flags: UInt32);
var
  E: UInt64;
begin
  if FThreadCount >= FThreadCap then
    Exit;
  E := FThreadEntries + UInt64(FThreadCount) * THREAD_ENTRY_SIZE;
  Memory.PutU64(E + 0, Tid);
  Memory.PutU64(E + 8, ActiveCtx);
  Memory.PutU64(E + 16, RootCtx);
  Memory.PutU32(E + 24, Flags);
  FThreadCount := FThreadCount + 1;
  Memory.PutU64(FThreadHdr + 24, UInt64(FThreadCount));
end;

procedure TFakeFibreTable.SetThreadActive(Tid, ActiveCtx: UInt64);
var
  I: Int;
  E: UInt64;
begin
  for I := 0 to FThreadCount - 1 do
  begin
    E := FThreadEntries + UInt64(I) * THREAD_ENTRY_SIZE;
    if Memory.GetU64(E) = Tid then
      Memory.PutU64(E + 8, ActiveCtx);
  end;
end;

procedure TFakeFibreTable.SetVersion(V: UInt32);
begin
  Memory.PutU32(FFibreHdr + 8, V);
end;

procedure TFakeFibreTable.BreakMagic;
begin
  Memory.Data[Int(FFibreHdr - FAKE_BASE)] := Ord('X');
end;

procedure TFakeFibreTable.SetEntryCount(N: Int64);
begin
  Memory.PutU64(FFibreHdr + 24, UInt64(N));
end;

procedure TFakeFibreTable.SetEntrySize(N: UInt32);
begin
  Memory.PutU32(FFibreHdr + 16, N);
end;

function TFakeFibreTable.AddRegion(Size: Int): UInt64;
var
  Old: Int;
begin
  Old := Length(Memory.Data);
  SetLength(Memory.Data, Old + Size);
  Result := UInt64(FAKE_BASE + Old);
end;

function TFakeFibreTable.Locator: TFibreTableLocator;
begin
  Result.LocatorVersion := 1;
  Result.FibreTableAddr := FFibreHdr;
  Result.ThreadTableAddr := FThreadHdr;
  Result.SwitchRoutineAddr := 0;
  Result.TlsTemplateAddr := TlsTemplate;
end;

end.
