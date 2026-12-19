{ pdr-dap fibre test: the context of a thread Blaise did not start, and of a
  TThread.

  A raw pthread_create thread calls back into ForeignBody.  Its first
  fibre-local access attaches a root context to that foreign thread.  A TThread
  runs Execute on a thread Blaise started.  Each of them stores its own value
  in the fibre-local Counter, reads its own entry in the fibre table (OwnEntry)
  and stops at the breakpoint on its 'Marker :=' line.  The adapter must
  report the stop on the fibre the table lists for that thread and read
  Counter from that fibre's slot. }
program dap_foreign_thread;

uses
  Classes, runtime.thread, runtime.fibretable;

type
  TProbeThread = class(TThread)
  protected
    procedure Execute; override;
  end;

threadvar
  Counter: Int = 0;

var
  MainId: Int;
  MainFlags: Int;
  ForeignId: Int;
  ForeignFlags: Int;
  WorkerId: Int;
  WorkerFlags: Int;
  Marker: Int;

{ The id and flags of the fibre table entry that runs on this OS thread }
procedure OwnEntry(var AId: Int; var AFlags: Int);
var
  Index: Int;
  Entry: PFibreEntry;
  Tid: UInt64;
begin
  AId := 0;
  AFlags := -1;
  Tid := FibreOsThreadId();
  for Index := 0 to Int(g_fibre_table.EntryCount) - 1 do
  begin
    Entry := PFibreEntry(Pointer(UInt64(g_fibre_table.Entries) + UInt64(Index) * 128));
    if (Entry^.Id <> 0) and (Entry^.CurOsThread = Tid) and (Entry^.State = FST_RUNNING) then
    begin
      AId := Int(Entry^.Id);
      AFlags := Int(Entry^.Flags);
    end;
  end;
end;

procedure ForeignBody(Arg: Pointer);
begin
  Counter := 41;
  OwnEntry(ForeignId, ForeignFlags);
  Marker := 1;
end;

procedure TProbeThread.Execute;
begin
  Counter := 42;
  OwnEntry(WorkerId, WorkerFlags);
  Marker := 2;
end;

var
  Handle: Int64;
  Probe: TProbeThread;
begin
  Counter := 7;
  OwnEntry(MainId, MainFlags);
  Handle := 0;
  pthread_create(@Handle, nil, Pointer(@ForeignBody), nil);
  pthread_join(Handle, nil);
  Probe := TProbeThread.Create(False);
  Probe.WaitFor();
  Probe.Free();
end.
