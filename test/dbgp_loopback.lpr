program dbgp_loopback;

{
  Loopback harness for the LuaDebugger DBGp client (Subtask 1).

  Verifies the *debuggee* side of the wire protocol without a real editor:
    * an in-memory bidirectional pipe stands in for the socket transport;
    * a miniEditor mimics miniEdit's ReadRespond framing (it reads a PAIR of
      NULL-terminated chunks and parses the SECOND as XML);
    * the test feeds commands, drives TLuaDebugger, and asserts on responses.

  Build (from the miniLua folder):
    fpc -Mobjfpc -Sh test\dbgp_loopback.lpr -FUtest -otest\dbgp_loopback.exe
  Run:
    test\dbgp_loopback.exe
  Exits 0 on success, 1 on the first failed assertion.
}

{$mode objfpc}{$H+}

uses
  SysUtils, Classes, LuaDebugger;

const
  FailTag = 'FAIL';

var
  FailCount: Integer = 0;

procedure Check(const AName: string; ACond: Boolean);
begin
  if ACond then
    Writeln('  ok   - ', AName)
  else
  begin
    Inc(FailCount);
    Writeln('  FAIL - ', AName);
  end;
end;

{ ---------------------------------------------------------------- pipe ---- }

{ A minimal in-memory byte pipe implementing ILuaDbgpTransport. Two buffers:
  ToDebuggee (commands the "editor" writes) and FromDebuggee (responses the
  debuggee writes). Reads block-free: return 0 when empty (EOF) so the command
  loop terminates cleanly in a single-threaded test. }

type
  TLoopbackTransport = class(TInterfacedObject, ILuaDbgpTransport)
  private
    FToDebuggee: string;    { bytes waiting for the debuggee to read }
    FFromDebuggee: string;  { bytes written by the debuggee }
    FPos: Integer;
    FConnected: Boolean;
  public
    function Connect(const AHost: string; APort: Integer): Boolean;
    function Read(var ABuffer; ACount: Integer): Integer;
    function Write(const ABuffer; ACount: Integer): Integer;
    function Close: Boolean;
    function IsConnected: Boolean;
    property Received: string read FFromDebuggee;
  end;

function TLoopbackTransport.Connect(const AHost: string; APort: Integer): Boolean;
begin
  FConnected := True;
  Result := True;
end;

function TLoopbackTransport.Read(var ABuffer; ACount: Integer): Integer;
var
  Avail: Integer;
begin
  Avail := Length(FToDebuggee) - (FPos - 1);
  if Avail <= 0 then
  begin
    Result := 0;
    Exit;
  end;
  if Avail > ACount then Avail := ACount;
  Move(PByte(NativeUInt(FToDebuggee) + FPos - 1)^, ABuffer, Avail);
  Inc(FPos, Avail);
  Result := Avail;
end;

function TLoopbackTransport.Write(const ABuffer; ACount: Integer): Integer;
var
  S: string;
begin
  SetLength(S, ACount);
  if ACount > 0 then Move(ABuffer, PByte(NativeUInt(S))^, ACount);
  FFromDebuggee := FFromDebuggee + S;
  Result := ACount;
end;

function TLoopbackTransport.Close: Boolean;
begin
  FConnected := False;
  Result := True;
end;

function TLoopbackTransport.IsConnected: Boolean;
begin
  Result := FConnected;
end;

{ ------------------------------------------------------------- helpers ---- }

function ExtractChunks(const Data: string): TStringList;
{ Split a NULL-terminated stream into its chunks (like the editor's double
  ReadUntil). Returns all chunks; the caller inspects the relevant ones. }
var
  P: Integer;
  Rest: string;
begin
  Result := TStringList.Create;
  Rest := Data;
  while True do
  begin
    P := Pos(#0, Rest);
    if P = 0 then Break;
    Result.Add(Copy(Rest, 1, P - 1));
    Rest := Copy(Rest, P + 1, MaxInt);
  end;
end;

function AttrOf(const Chunk, AttrName: string): string;
{ Naive attribute extractor: finds  attrname="..."  and returns the value.
  A leading space is required so 'id' does not match inside 'transaction_id'. }
var
  Key: string;
  P, Q: Integer;
begin
  Result := '';
  Key := ' ' + AttrName + '="';
  P := Pos(Key, Chunk);
  if P = 0 then Exit;
  P := P + Length(Key);
  Q := P;
  while (Q <= Length(Chunk)) and (Chunk[Q] <> '"') do Inc(Q);
  if Q <= Length(Chunk) then
    Result := Copy(Chunk, P, Q - P);
end;

{ --------------------------------------------------------------- main ---- }

var
  Pipe: TLoopbackTransport;
  Dbg: TLuaDebugger;
  Chunks: TStringList;
  TxnId: string;
begin
  Writeln('LuaDebugger loopback test');

  { --- init packet framing --- }
  Pipe := TLoopbackTransport.Create;
  Dbg := TLuaDebugger.Create(Pipe);
  Check('connect + init succeeds', Dbg.ConnectAndInit('127.0.0.1', 9000, 'D:\games\demo.lua'));

  Chunks := ExtractChunks(Pipe.Received);
  Check('init sends two NULL-terminated chunks', Chunks.Count = 2);
  if Chunks.Count >= 2 then
  begin
    Check('init chunk 1 is a non-empty gate', Chunks[0] <> '');
    Check('init chunk 2 is the <init> element', Copy(Chunks[1], 1, 6) = '<init ');
    Check('init carries a fileuri', AttrOf(Chunks[1], 'fileuri') <> '');
    Check('init declares language Lua', AttrOf(Chunks[1], 'language') = 'Lua');
  end;
  Chunks.Free;

  { --- feature_get --- }
  Pipe.FToDebuggee := 'feature_get -n show_hidden -i 1' + #0;
  Pipe.FFromDebuggee := '';
  Pipe.FPos := 1;
  Dbg.ProcessNextCommand;
  Chunks := ExtractChunks(Pipe.Received);
  Check('feature_get returns a response', (Chunks.Count = 2) and (Pos('command="feature_get"', Chunks[1]) > 0));
  Chunks.Free;

  { --- feature_set --- }
  Pipe.FToDebuggee := 'feature_set -n max_depth -v 32 -i 2' + #0;
  Pipe.FFromDebuggee := '';
  Pipe.FPos := 1;
  Dbg.ProcessNextCommand;
  Chunks := ExtractChunks(Pipe.Received);
  Check('feature_set returns a response', (Chunks.Count = 2) and (Pos('command="feature_set"', Chunks[1]) > 0));
  Chunks.Free;

  { --- breakpoint_set (needs an id) --- }
  Pipe.FToDebuggee := 'breakpoint_set -t line -n 10 -f file:///D:/games/demo.lua -i 3' + #0;
  Pipe.FFromDebuggee := '';
  Pipe.FPos := 1;
  Dbg.ProcessNextCommand;
  Chunks := ExtractChunks(Pipe.Received);
  Check('breakpoint_set returns an id', (Chunks.Count = 2) and (AttrOf(Chunks[1], 'id') <> ''));
  TxnId := AttrOf(Chunks[1], 'id');
  Chunks.Free;

  { --- breakpoint_remove --- }
  Pipe.FToDebuggee := 'breakpoint_remove -d ' + TxnId + ' -i 4' + #0;
  Pipe.FFromDebuggee := '';
  Pipe.FPos := 1;
  Dbg.ProcessNextCommand;
  Chunks := ExtractChunks(Pipe.Received);
  Check('breakpoint_remove returns a response', (Chunks.Count = 2) and (Pos('command="breakpoint_remove"', Chunks[1]) > 0));
  Check('breakpoint table now empty', Dbg.BreakpointCount = 0);
  Chunks.Free;

  { --- run --- }
  Pipe.FToDebuggee := 'run -i 5' + #0;
  Pipe.FFromDebuggee := '';
  Pipe.FPos := 1;
  Dbg.ProcessNextCommand;
  Chunks := ExtractChunks(Pipe.Received);
  Check('run returns a response', (Chunks.Count = 2) and (Pos('command="run"', Chunks[1]) > 0));
  Chunks.Free;

  { --- detach (terminates the session) --- }
  Pipe.FToDebuggee := 'detach -i 6' + #0;
  Pipe.FFromDebuggee := '';
  Pipe.FPos := 1;
  Dbg.ProcessNextCommand;
  Chunks := ExtractChunks(Pipe.Received);
  Check('detach returns a response', (Chunks.Count = 2) and (Pos('command="detach"', Chunks[1]) > 0));
  Check('state is detached', Dbg.State = dsDetached);
  Chunks.Free;

  Dbg.Free;
  Pipe := nil;

  Writeln;
  if FailCount = 0 then
  begin
    Writeln('ALL TESTS PASSED');
    Halt(0);
  end
  else
  begin
    Writeln(FailCount, ' test(s) failed');
    Halt(1);
  end;
end.