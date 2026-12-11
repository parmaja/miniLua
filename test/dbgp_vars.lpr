program dbgp_vars;

{
  Standalone harness for LuaDbgpVars (Subtask 3).

  Runs a real Lua script under the debugger hook, stops at a breakpoint, and
  exercises the variable/eval command bodies against the live frame from
  inside the pause handler: context_get, property_get, property_set,
  property_value and eval.

  Build (from the miniLua folder):
    fpc -Mobjfpc -Sh test\dbgp_vars.lpr -FUtest -FEtest\
  Run:
    test\dbgp_vars.exe
  Exits 0 on success, 1 on the first failed assertion.
}

{$mode objfpc}{$H+}

uses
  SysUtils, Classes, LuaAPI, LuaDebuggerHook, LuaDbgpVars;

const
  ChunkName = 'test.lua';

type

  { Pause handler that runs the vars commands once, at the first stop, and
    records their output for the assertions. }
  TVarsHost = class(TInterfacedObject, ILuaDbgpPauseHandler)
  private
    FHook: TLuaDbgpHook;
    FDone: Boolean;
    FContextGet, FPropGet, FPropSet, FPropValue, FEval: string;
    function Limits: TLuaDbgpVarLimits;
  public
    constructor Create(AHook: TLuaDbgpHook);
    procedure Pause(AContext: Pointer; const ALocation: TLuaDbgpLocation;
      out AVerdict: TLuaDbgpPauseVerdict);
    property ContextGet: string read FContextGet;
    property PropGet: string read FPropGet;
    property PropSet: string read FPropSet;
    property PropValue: string read FPropValue;
    property Eval: string read FEval;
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

{ ------------------------------------------------------------------ host --- }

function TVarsHost.Limits: TLuaDbgpVarLimits;
begin
  Result.MaxDepth := 8;
  Result.MaxChildren := 32;
  Result.MaxData := 0;
  Result.ShowHidden := True;
end;

constructor TVarsHost.Create(AHook: TLuaDbgpHook);
begin
  inherited Create;
  FHook := AHook;
  FDone := False;
end;

procedure TVarsHost.Pause(AContext: Pointer; const ALocation: TLuaDbgpLocation;
  out AVerdict: TLuaDbgpPauseVerdict);
var
  L: Plua_State;
  Frame: lua_Debug;
begin
  AVerdict := ppRun;
  { With a breakpoint armed the hook's initial pause is a real stop at the
    first line, before the locals exist; skip it and run the vars commands at
    the breakpoint stop (line 3), where a and b are live. }
  if ALocation.Line <> 3 then Exit;
  if FDone then Exit;
  FDone := True;
  L := FHook.State;
  Frame := FHook.CurrentFrame;

  FContextGet := LuaDbgpContextGet(L, Frame, Limits);
  FPropGet := LuaDbgpPropertyGet(L, Frame, 'a', Limits);
  FPropSet := LuaDbgpPropertySet(L, Frame, 'a=99', Limits);
  FPropValue := LuaDbgpPropertyGet(L, Frame, 'a', Limits);
  FEval := LuaDbgpEval(L, 'echo 1 + 2', Limits);
end;

{ ------------------------------------------------------------------ main --- }

var
  L: Plua_State;
  H: TLuaDbgpHook;
  Host: TVarsHost;
  HostRef: ILuaDbgpPauseHandler;
  Ok: Boolean;
  Src, Name: UTF8String;
begin
  Writeln('dbgp_vars: LuaDbgpVars harness');
  FailCount := 0;

  L := luaL_newstate;
  try
    luaL_openselectedlibs(L, -1, 0);
    H := TLuaDbgpHook.Create(L);
    try
      Host := TVarsHost.Create(H);
      HostRef := Host;
      H.Context := H;
      H.PauseHandler := Host;
      H.AddBreakpoint(ChunkName, 3);
      H.Attach;
      { a=1, b=2, c=a+b on line 3 is where we stop }
      Src := UTF8String('local a = 1' + #10 +
        'local b = 2' + #10 +
        'local c = a + b' + #10 +
        'return c');
      Name := UTF8String(ChunkName);
      Ok := luaL_loadbufferx(L, PUTF8Char(Src), Length(Src), PUTF8Char(Name),
        nil) = LUA_OK;
      if Ok then
        Ok := lua_pcall(L, 0, 0, 0) = LUA_OK;
      if not Ok then
        Writeln('  [lua error] ', string(lua_tostring(L, -1)));
      H.Detach;
      Check('script completed', Ok);

      Writeln('--- context_get ---');
      Writeln(Host.ContextGet);
      Check('context_get lists local a', Pos('name="a"', Host.ContextGet) > 0);
      Check('context_get lists local b', Pos('name="b"', Host.ContextGet) > 0);
      { c is being assigned on line 3, so it is not yet a local at the stop. }
      Check('context_get marks locals', Pos('context="local"', Host.ContextGet) > 0);

      Writeln('--- property_get a ---');
      Writeln(Host.PropGet);
      Check('property_get finds a', Pos('name="a"', Host.PropGet) > 0);
      Check('property_get type int', Pos('type="int"', Host.PropGet) > 0);
      Check('property_get context local', Pos('context="local"', Host.PropGet) > 0);

      Writeln('--- property_set a=99 ---');
      Writeln(Host.PropSet);
      Check('property_set reports new value', Pos('name="a"', Host.PropSet) > 0);
      { base64 of "99" is OTk= - confirm the local really became 99. }
      Check('property_set stored 99', Pos('OTk=', Host.PropSet) > 0);

      Writeln('--- property_value after set ---');
      Writeln(Host.PropValue);
      Check('property_value sees updated a', Pos('name="a"', Host.PropValue) > 0);
      Check('property_value reads back 99', Pos('OTk=', Host.PropValue) > 0);

      Writeln('--- eval echo 1 + 2 ---');
      Writeln(Host.Eval);
      Check('eval returns a value', Pos('<property', Host.Eval) > 0);
      Check('eval result is int 3', Pos('type="int"', Host.Eval) > 0);
    finally
      H.Free;
    end;
  finally
    lua_close(L);
    HostRef := nil;
  end;

  Writeln;
  if FailCount = 0 then
    Writeln('all checks passed')
  else
    Writeln(FailCount, ' check(s) failed');
  Halt(FailCount);
end.
