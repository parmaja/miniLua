program dbgp_hook;

{
  Standalone harness for LuaDebuggerHook (Subtask 2).

  Runs real Lua scripts under the composed dispatcher hook and asserts that
  breakpoints stop at the right line, that stepping moves the way DBGp expects,
  and that the stack report describes the live call stack.

  The pause callback is an interface (ILuaDbgpPauseHandler), so the "editor"
  side is a class implementing it. Verdicts are queued up front with Expect and
  consumed one per stop; anything past the queue is ppRun (free run).

  Build (from the miniLua folder):
    fpc -Mobjfpc -Sh test\dbgp_hook.lpr -FUtest -FEtest\
  Run:
    test\dbgp_hook.exe
  Exits 0 on success, 1 on the first failed assertion.
}

{$mode objfpc}{$H+}

uses
  SysUtils, Classes, LuaAPI, LuaDebuggerHook;

const
  { Chunk name the scripts are loaded under; breakpoints match on this. }
  ChunkName = 'test.lua';

type

  TStopRecord = record
    Source: string;
    Line: Integer;
    Kind: string;
  end;

  { One scripted pause: where the stop is expected and what the "editor" does
    when it arrives. The line is advisory - it is recorded for diagnostics but
    the stop is driven by breakpoints/stepping, not by this value. }
  TExpect = record
    Line: Integer;
    Verdict: TLuaDbgpPauseVerdict;
  end;

  { Stand-in for the host (Tyro in production). Implements the pause handler,
    records where the script actually stopped and hands back the queued verdict
    for each stop. Its lifetime is managed by the test, never by the hook. }
  TLuaDbgpHost = class(TInterfacedObject, ILuaDbgpPauseHandler)
  private
    FStops: array of TStopRecord;
    FExpect: array of TExpect;
    FExpectPos: Integer;
    FStackXml: string;
    function NextVerdict: TLuaDbgpPauseVerdict;
    function GetStop(I: Integer): TStopRecord;
  public
    procedure Pause(AContext: Pointer; const ALocation: TLuaDbgpLocation;
      out AVerdict: TLuaDbgpPauseVerdict);
    { Queues one verdict per expected stop. }
    procedure Expect(ALine: Integer; AVerdict: TLuaDbgpPauseVerdict);
    function StopCount: Integer;
    property Stops[I: Integer]: TStopRecord read GetStop; default;
    property StackXml: string read FStackXml;
  end;

  { Hook-only probe used by the stack test: grabs BuildStackXml at the first
    stop, then lets the script run. }
  TProbe = class(TInterfacedObject, ILuaDbgpPauseHandler)
  public
    Xml: string;
    procedure Pause(AContext: Pointer; const ALocation: TLuaDbgpLocation;
      out AVerdict: TLuaDbgpPauseVerdict);
  end;

  { Drives one script under the debugger. }
  TDriver = class
  private
    FHook: TLuaDbgpHook;
    FHost: TLuaDbgpHost;          { concrete view for the tests; not owned }
    FHostRef: ILuaDbgpPauseHandler; { owns the host's lifetime }
    FLastError: string;
    function RunScript(const AScript: string): Boolean;
  public
    constructor Create;
    destructor Destroy; override;
    { Runs AScript. Returns False on a Lua error; AError receives the message.
      Breakpoints must be added to Hook before calling. }
    function Execute(const AScript: string; out AError: string): Boolean;
    property Hook: TLuaDbgpHook read FHook;
    property Host: TLuaDbgpHost read FHost;
  end;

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

{ --------------------------------------------------------------- host ----- }

procedure TLuaDbgpHost.Expect(ALine: Integer; AVerdict: TLuaDbgpPauseVerdict);
var
  N: Integer;
begin
  N := Length(FExpect);
  SetLength(FExpect, N + 1);
  FExpect[N].Line := ALine;
  FExpect[N].Verdict := AVerdict;
end;

function TLuaDbgpHost.NextVerdict: TLuaDbgpPauseVerdict;
begin
  if FExpectPos < Length(FExpect) then
  begin
    Result := FExpect[FExpectPos].Verdict;
    Inc(FExpectPos);
  end
  else
    Result := ppRun;
end;

function TLuaDbgpHost.GetStop(I: Integer): TStopRecord;
begin
  Result.Source := '';
  Result.Line := -1;
  Result.Kind := '';
  if (I >= 0) and (I < Length(FStops)) then
    Result := FStops[I];
end;

function TLuaDbgpHost.StopCount: Integer;
begin
  Result := Length(FStops);
end;

procedure TLuaDbgpHost.Pause(AContext: Pointer;
  const ALocation: TLuaDbgpLocation; out AVerdict: TLuaDbgpPauseVerdict);
var
  N: Integer;
begin
  N := Length(FStops);
  SetLength(FStops, N + 1);
  FStops[N].Source := ALocation.Source;
  FStops[N].Line := ALocation.Line;
  FStops[N].Kind := ALocation.Kind;
  AVerdict := NextVerdict;
end;

{ --------------------------------------------------------------- probe ---- }

procedure TProbe.Pause(AContext: Pointer; const ALocation: TLuaDbgpLocation;
  out AVerdict: TLuaDbgpPauseVerdict);
begin
  Xml := TLuaDbgpHook(AContext).BuildStackXml;
  AVerdict := ppRun;
end;

{ -------------------------------------------------------------- driver ---- }

constructor TDriver.Create;
begin
  inherited Create;
  FHook := TLuaDbgpHook.Create(luaL_newstate);
  FHost := TLuaDbgpHost.Create;
  FHostRef := FHost; { take an interface reference so the host outlives FHost }
end;

destructor TDriver.Destroy;
begin
  { Detach first (it touches the Lua state), then close the state, then free
    the hook. The host is owned by FHostRef, which goes nil here and releases
    it exactly once - no manual Free, no double free. }
  FHook.Detach;
  lua_close(FHook.State);
  FHook.Free;
  FHostRef := nil;
  inherited Destroy;
end;

function TDriver.RunScript(const AScript: string): Boolean;
var
  Status: Integer;
  Src: UTF8String;
  Name: UTF8String;
begin
  Src := UTF8String(AScript);
  Name := UTF8String(ChunkName);
  Status := luaL_loadbufferx(FHook.State, PUTF8Char(Src), Length(Src),
    PUTF8Char(Name), nil);
  if Status <> LUA_OK then
  begin
    FLastError := string(lua_tostring(FHook.State, -1));
    lua_pop(FHook.State, 1);
    Exit(False);
  end;
  Status := lua_pcall(FHook.State, 0, 0, 0);
  if Status <> LUA_OK then
  begin
    FLastError := string(lua_tostring(FHook.State, -1));
    lua_pop(FHook.State, 1);
    Exit(False);
  end;
  Result := True;
end;

function TDriver.Execute(const AScript: string; out AError: string): Boolean;
begin
  luaL_openselectedlibs(FHook.State, -1, 0);
  FHook.Context := FHost;
  FHook.PauseHandler := FHost;
  FHook.Attach;
  try
    Result := RunScript(AScript);
  finally
    FHook.Detach;
  end;
  if Result then
    AError := ''
  else
    AError := FLastError;
end;

{ ---------------------------------------------------------------- tests --- }

procedure TestBreakpointStops;
var
  Driver: TDriver;
  Error: string;
begin
  Writeln('breakpoint: stop at the configured line');
  Driver := TDriver.Create;
  try
    Driver.Hook.AddBreakpoint(ChunkName, 3);
    { With a breakpoint armed the initial pause is a real stop (BreakOnFirstLine),
      then the breakpoint itself stops again on line 3. }
    Driver.Host.Expect(1, ppRun);
    Driver.Host.Expect(3, ppRun);
    Driver.Execute(
      'local a = 1' + #10 +
      'local b = 2' + #10 +
      'local c = a + b' + #10 +
      'return c', Error);
    Check('script ran to completion', (Error = '') and (Driver.Host.StopCount = 2));
    if Driver.Host.StopCount = 2 then
    begin
      Check('stopped in the expected chunk',
        Driver.Host.Stops[1].Source = ChunkName);
      Check('stopped at the breakpoint line (3)', Driver.Host.Stops[1].Line = 3);
      Check('stopped on a Lua frame, not a C frame',
        (Driver.Host.Stops[1].Kind = 'Lua') or (Driver.Host.Stops[1].Kind = 'main'));
    end;
  finally
    Driver.Free;
  end;
end;

procedure TestNoBreakpointRunsFree;
var
  Driver: TDriver;
  Error: string;
begin
  Writeln('breakpoint: no breakpoint means no stop');
  Driver := TDriver.Create;
  try
    Driver.Execute('local a = 1' + #10 + 'local b = 2' + #10 + 'return a + b',
      Error);
    { The initial pause always fires the handler so the editor can send its
      init commands, so a breakpoint-free script still has exactly that one
      stop - and it is not a breakpoint stop. }
    Check('script completed with only the initial pause',
      (Error = '') and (Driver.Host.StopCount = 1));
  finally
    Driver.Free;
  end;
end;

procedure TestStepInto;
var
  Driver: TDriver;
  Error: string;
begin
  Writeln('step: step_into lands on the next line');
  Driver := TDriver.Create;
  try
    Driver.Hook.AddBreakpoint(ChunkName, 1);
    { initial pause stops at line 1, then step_into lands on line 2. }
    Driver.Host.Expect(1, ppStepInto);
    Driver.Host.Expect(2, ppRun);
    Driver.Execute(
      'local a = 1' + #10 +
      'local b = 2' + #10 +
      'return a + b', Error);
    Check('two stops recorded', Driver.Host.StopCount = 2);
    if Driver.Host.StopCount = 2 then
    begin
      Check('first stop line 1', Driver.Host.Stops[0].Line = 1);
      Check('stepped into line 2', Driver.Host.Stops[1].Line = 2);
    end;
    Check('script completed after stepping', Error = '');
  finally
    Driver.Free;
  end;
end;

procedure TestStepOverSkipsCallee;
var
  Driver: TDriver;
  Error: string;
  I: Integer;
  SawCallee: Boolean;
begin
  Writeln('step: step_over skips a Lua callee');
  Driver := TDriver.Create;
  try
    { the call is on line 4; stepping over it must not stop in the callee.
      With a breakpoint armed the initial pause is a real stop at line 1. }
    Driver.Hook.AddBreakpoint(ChunkName, 4);
    Driver.Host.Expect(1, ppRun);
    Driver.Host.Expect(4, ppStepOver);
    Driver.Host.Expect(5, ppRun);
    Driver.Execute(
      'local function helper()' + #10 +
      '  return 41 + 1' + #10 +
      'end' + #10 +
      'local x = helper()' + #10 +
      'return x', Error);
    SawCallee := False;
    for I := 0 to Driver.Host.StopCount - 1 do
      if Driver.Host.Stops[I].Line = 2 then
        SawCallee := True;
    Check('no stop inside the callee body', not SawCallee);
    Check('stepped over to the line after the call',
      (Driver.Host.StopCount >= 3) and (Driver.Host.Stops[2].Line = 5));
    Check('script completed after stepping over', Error = '');
  finally
    Driver.Free;
  end;
end;

procedure TestStepOut;
var
  Driver: TDriver;
  Error: string;
begin
  Writeln('step: step_out returns to the caller');
  Driver := TDriver.Create;
  try
    { With a breakpoint armed the initial pause is a real stop at line 1, then
      step_into into the callee (line 2), then step_out back to the caller. }
    Driver.Hook.AddBreakpoint(ChunkName, 2);
    Driver.Host.Expect(1, ppStepInto);
    Driver.Host.Expect(2, ppStepOut);
    Driver.Host.Expect(4, ppRun);
    Driver.Execute(
      'local function helper()' + #10 +
      '  return 1 + 1' + #10 +
      'end' + #10 +
      'local x = helper()' + #10 +
      'return x', Error);
    Check('script completed after stepping out', Error = '');
    if Driver.Host.StopCount >= 3 then
    begin
      Check('stopped inside the callee first', Driver.Host.Stops[1].Line = 2);
      Writeln('       step_out landed on line ', Driver.Host.Stops[2].Line);
      Check('stepped out to the caller line', Driver.Host.Stops[2].Line = 5);
    end;
  finally
    Driver.Free;
  end;
end;

procedure TestStackXml;
var
  L: Plua_State;
  H: TLuaDbgpHook;
  Probe: TProbe;
  ProbeRef: ILuaDbgpPauseHandler;
  Ok: Boolean;
  Src, Name: UTF8String;
begin
  Writeln('stack: BuildStackXml describes the live frame');
  Probe := TProbe.Create;
  ProbeRef := Probe; { owns the probe's lifetime via refcounting }
  L := luaL_newstate;
  try
    luaL_openselectedlibs(L, -1, 0);
    H := TLuaDbgpHook.Create(L);
    try
      H.Context := H;
      H.PauseHandler := Probe;
      H.AddBreakpoint(ChunkName, 1);
      H.Attach;
      Src := UTF8String('return 1');
      Name := UTF8String(ChunkName);
      Ok := luaL_loadbufferx(L, PUTF8Char(Src), Length(Src), PUTF8Char(Name),
        nil) = LUA_OK;
      if Ok then
        Ok := lua_pcall(L, 0, 0, 0) = LUA_OK;
      H.Detach;
      Check('script completed', Ok);
      Check('stack xml has a stack element', Pos('<stack', Probe.Xml) > 0);
      Check('stack xml names the chunk', Pos(ChunkName, Probe.Xml) > 0);
      Check('stack xml carries a line number', Pos('lineno="1"', Probe.Xml) > 0);
    finally
      H.Free;
    end;
  finally
    lua_close(L);
    ProbeRef := nil; { releases the probe exactly once }
  end;
end;

procedure TestDetachRestoresHook;
var
  L: Plua_State;
  H: TLuaDbgpHook;
  OldHook: lua_Hook;
  OldMask: Integer;
begin
  Writeln('hook: detach restores the previous hook');
  L := luaL_newstate;
  try
    luaL_openselectedlibs(L, -1, 0);
    OldHook := lua_gethook(L);
    OldMask := lua_gethookmask(L);
    lua_sethook(L, nil, LUA_MASKCOUNT, 100);
    H := TLuaDbgpHook.Create(L);
    try
      H.Attach;
      Check('hook installed while attached', lua_gethook(L) <> nil);
      H.Detach;
      Check('previous hook restored on detach', lua_gethook(L) = OldHook);
      Check('previous mask restored on detach', lua_gethookmask(L) = OldMask);
    finally
      H.Free;
    end;
  finally
    lua_close(L);
  end;
end;

begin
  Writeln('dbgp_hook: LuaDebuggerHook harness');
  TestBreakpointStops;
  TestNoBreakpointRunsFree;
  TestStepInto;
  TestStepOverSkipsCallee;
  TestStepOut;
  TestStackXml;
  TestDetachRestoresHook;
  Writeln;
  if FailCount = 0 then
    Writeln('all checks passed')
  else
    Writeln(FailCount, ' check(s) failed');
  Halt(FailCount);
end.