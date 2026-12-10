unit LuaDebuggerHook;

{
  LuaDebuggerHook - the Lua-side half of the DBGp client (Subtask 2).

  LuaDebugger.pas is deliberately free of any Lua dependency; everything that
  needs a live lua_State (hook, breakpoint matching, stepping, stack_get) lives
  here, so any project embedding Lua can reuse it.

  Hook composition (tyro/roadmap/DEBUG.md, "Hook composition"):

  Lua allows ONE hook per state and the slot is already used by:
    * the miniLua termination hook (TLua.Init installs HookCallback with
      LUA_MASKCOUNT to abort runaway scripts), and
    * the Tyro callback watchdog (swaps its own hook in around engine calls).

  So the debugger installs ONE composed dispatcher as the base hook while it is
  active and routes on ar.event:
    LUA_HOOKCALL / LUA_HOOKRET -> call-depth bookkeeping (step over/out)
    LUA_HOOKLINE               -> breakpoint match / step completion, then pause
    LUA_HOOKCOUNT              -> script termination (and, later, the callback
                                  deadline) check - absorbs HookCallback's role

  When the debugger is inactive the previous hook (termination-only) is put back
  untouched, so non-debug builds behave exactly as before.

  Pausing: a stop BLOCKS inside the hook. The host's ILuaDbgpPauseHandler.Pause
   is invoked repeatedly - once per request served (stack_get, context_get,
   breakpoint_* ...) - and returns the verdict:
    ppResume  -> answer given, keep serving the same stop
    ppRun     -> continue; the next Lua line is NOT a stop (plain `run`)
    ppStep*   -> continue; stop at the next Lua line of the requested kind
    ppStop    -> terminate the script through the normal error channel
    ppDetach  -> terminate the script and leave debugging mode
   The host supplies the handler (Subtask 4 wires it to TLuaDebugger + the
   socket). Until then it can be stubbed, so this unit is testable on its own.

  Stepping notes (Lua 5.5):
    * step_into stops at the next Lua line anywhere, including into a callee.
    * step_over needs the call depth to skip callees, so the dispatcher also
      masks LUA_MASKCALL/LUA_MASKRET while it is installed. C functions get a
      depth of -1 and are stepped over (you cannot step into engine code).
    * step_out stops when the depth drops below the depth at the pause.
    * Tail calls make `what` report 'tail'; depth bookkeeping treats them as a
      plain call so depth stays consistent.
}

{$mode objfpc}{$H+}

interface

uses
  SysUtils, Classes, LuaAPI;

const
  { Registry slot holding the hook context. Address of this var is the key;
    the registry is per-state, so several Lua states can be debugged. }
  LuaDbgpContextKey: Pointer = nil;

  { Same meaning as miniLua's termination interval (TLua.Init HookCount). }
  LuaDbgpHookCount = 100;

type

  TLuaDbgpPauseVerdict = (ppResume, ppRun, ppStepInto, ppStepOver, ppStepOut,
    ppStop, ppDetach);

  { Where a stop happened. }
  TLuaDbgpLocation = record
    Source: string;      { ar.short_src, i.e. the chunk name as Lua sees it }
    Line: Integer;       { 0 when unknown }
    FuncName: string;    { best-effort function name, '' for a main chunk }
    Kind: string;        { 'main', 'Lua' or 'C' (ar.what) }
  end;

  { One frame of a DBGp stack_get response. }
  TLuaDbgpStackFrame = record
    Level: Integer;
    Location: TLuaDbgpLocation;
    Where: string;       { DBGp frame type: 'file', 'link' or 'eval' }
  end;

  { Served once per request while the debuggee is stopped. Implemented by the
    host (Tyro, or the test harness); AContext is the pointer handed to the
    hook via the Context property, so a host can reach its own state without a
    global. An interface (not a procedural type) is used because FPC's objfpc
    mode rejects direct procedural assignment on this toolchain, and an
    interface is the one callback form that is portable to both FPC and Delphi. }
  ILuaDbgpPauseHandler = interface(IInterface)
    ['{9E1D2A47-6C31-4B58-9F0A-2D77C4E61B53}']
    procedure Pause(AContext: Pointer; const ALocation: TLuaDbgpLocation;
      out AVerdict: TLuaDbgpPauseVerdict);
  end;

  TLuaDbgpHookBreakpoint = record
    Id: Integer;
    FileName: string;    { compared case-insensitively against ar.short_src }
    Line: Integer;
    Enabled: Boolean;
  end;

  TLuaDbgpStepKindLocal = (slkNone, slkInto, slkOver, slkOut);

  TLuaDbgpHook = class
  private
    FState: Plua_State;
    FOldHook: lua_Hook;
    FOldMask: Integer;
    FOldCount: Integer;
    FInstalled: Boolean;
    FDepth: Integer;
    FBreakpoints: array of TLuaDbgpHookBreakpoint;
    FNextId: Integer;
    FStepKind: TLuaDbgpStepKindLocal;
    FStepDepth: Integer;
    FStepLine: Integer;
    FTerminated: Boolean;
    FPauseHandler: ILuaDbgpPauseHandler;
    FContext: Pointer;
    FCurrentFrame: lua_Debug; { lua_Debug of the current stop, for vars/eval }
    FHasFrame: Boolean;
    function MatchesBreakpoint(const ASource: string; ALine: Integer): Boolean;
    procedure Install;
    procedure Restore;
    procedure RaiseTerminated(const AMessage: string);
  protected
    procedure DbgpDispatch(L: Plua_State; ar: Plua_Debug);
    procedure HandleCall;
    procedure HandleReturn;
    procedure HandleLine(L: Plua_State; ar: lua_Debug);
    procedure HandleCount;
    { Current position, filled from the lua_Debug the hook was given. }
    procedure GetLocation(const ar: lua_Debug; out ALocation: TLuaDbgpLocation);
  public
    { Attach/detach the dispatcher. The Lua state must already be created;
      nothing here touches the state's libraries or lifecycle. }
    property State: Plua_State read FState;
    { Host-supplied pause handler; see ILuaDbgpPauseHandler. }
    property PauseHandler: ILuaDbgpPauseHandler read FPauseHandler
      write FPauseHandler;
    { Passed back to PauseHandler so a host can reach its own state. }
    property Context: Pointer read FContext write FContext;
    property Terminated: Boolean read FTerminated;
    property Installed: Boolean read FInstalled;

    constructor Create(ALuaState: Plua_State); virtual;
    destructor Destroy; override;

    { Installs the dispatcher, saving whatever hook was there. Safe to call
      twice; Detach restores the saved hook. }
    procedure Attach; virtual;
    procedure Detach; virtual;

    function AddBreakpoint(const AFileName: string; ALine: Integer): Integer;
    procedure RemoveBreakpoint(AId: Integer);
    procedure ClearBreakpoints;
    function BreakpointCount: Integer;

    { Walks the live stack. Returns the number of frames filled into AFrames. }
    function GetStack(out AFrames: array of TLuaDbgpStackFrame): Integer;

    { DBGp <stack> XML for the current position (Subtask 2 scope: one frame -
      the stop itself). Full multi-frame output arrives with Subtask 3/4. }
    function BuildStackXml: string;

    { The lua_Debug of the current stop, valid only while a pause handler is
      being served (HasFrame). Used by the vars/eval layer (LuaDbgpVars). }
    property CurrentFrame: lua_Debug read FCurrentFrame;
    property HasFrame: Boolean read FHasFrame;
  end;

implementation

{ ---------------------------------------------------------------- helpers --- }

function DbgpText(const P: PUTF8Char): string;
begin
  if P = nil then
    Result := ''
  else
    Result := string(P);
end;

{ The hook's lua_Debug only carries event + currentline on this Lua build
  (Pluto); what/source/short_src/name are nil. lua_getinfo fills them, but
  only when it is given the live CallInfo (i_ci) - the leading level-digit
  form ("0l...") is not supported here and crashes. So we copy i_ci from the
  frame we already have and ask for the fields we need. }
procedure DbgpFillInfo(L: Plua_State; const AFrame: lua_Debug;
  out AInfo: lua_Debug);
begin
  FillChar(AInfo, SizeOf(AInfo), 0);
  AInfo.i_ci := AFrame.i_ci;
  lua_getinfo(L, 'lSfln', AInfo);
end;

function DbgpUriEncode(const S: string): string;
const
  Hex = '0123456789ABCDEF';
var
  I: Integer;
  B: Byte;
begin
  { Same rules as the (Lua-free) client: keep unreserved characters, escape
    everything else as %XX, and treat the script as UTF-8. }
  Result := '';
  for I := 1 to Length(S) do
  begin
    B := Byte(S[I]);
    if (B in [$30..$39, $41..$5A, $61..$7A, $2D, $2E, $5F, $7E]) then
      Result := Result + Chr(B)
    else
      Result := Result + '%' + Hex[(B shr 4) + 1] + Hex[(B and $0F) + 1];
  end;
end;

function LuaDbgpXmlEscape(const S: string): string;
var
  I: Integer;
  Ch: Char;
begin
  Result := '';
  for I := 1 to Length(S) do
  begin
    Ch := S[I];
    case Ch of
      '&': Result := Result + '&amp;';
      '<': Result := Result + '&lt;';
      '>': Result := Result + '&gt;';
      '"': Result := Result + '&quot;';
      '''': Result := Result + '&apos;';
    else
      Result := Result + Ch;
    end;
  end;
end;

function LuaDbgpUri(const ASource: string): string;
begin
  if (ASource <> '') and (ASource[1] = '@') then
    { Lua string chunk (load of a string); no file to point the editor at. }
    Result := ''
  else
    Result := 'file:///' + DbgpUriEncode(StringReplace(ASource, '\', '/', [rfReplaceAll]));
end;

{ ------------------------------------------------------------- context i/o --- }

type
  PLuaDbgpHookContext = ^TLuaDbgpHook;

procedure LuaDbgpSetContext(L: Plua_State; AHook: TLuaDbgpHook);
begin
  if LuaDbgpContextKey = nil then
    LuaDbgpContextKey := @LuaDbgpContextKey;
  lua_pushlightuserdata(L, PLuaDbgpHookContext(AHook));
  lua_rawsetp(L, LUA_REGISTRYINDEX, LuaDbgpContextKey);
end;

function LuaDbgpGetContext(L: Plua_State): TLuaDbgpHook;
begin
  { lua_rawgetp pushes the stored value (or nil) and returns void in the C
    API, so the return value must not be inspected; always pop the slot. }
  Result := nil;
  if LuaDbgpContextKey = nil then
    Exit;
  lua_rawgetp(L, LUA_REGISTRYINDEX, LuaDbgpContextKey);
  if lua_islightuserdata(L, -1) then
    Result := TLuaDbgpHook(lua_touserdata(L, -1));
  lua_pop(L, 1);
end;

{ ------------------------------------------------------------------ hook --- }

procedure TLuaDbgpHookDbgpHook(L: Plua_State; ar: Plua_Debug); cdecl;
var
  Self_: TLuaDbgpHook;
begin
  Self_ := LuaDbgpGetContext(L);
  if Self_ = nil then
  begin
    { Context gone (detached mid-run): fall back to nothing and let Lua run. }
    Exit;
  end;
  Self_.DbgpDispatch(L, ar);
end;

procedure TLuaDbgpHook.DbgpDispatch(L: Plua_State; ar: Plua_Debug);
begin
  if ar = nil then
    Exit;
  case ar^.event of
    LUA_HOOKCALL, LUA_HOOKTAILCALL:
      HandleCall;
    LUA_HOOKRET:
      HandleReturn;
    LUA_HOOKLINE:
      HandleLine(L, ar^);
    LUA_HOOKCOUNT:
      HandleCount;
  end;
end;

procedure TLuaDbgpHook.HandleCall;
begin
  Inc(FDepth);
end;

procedure TLuaDbgpHook.HandleReturn;
begin
  if FDepth > 0 then
    Dec(FDepth);
end;

procedure TLuaDbgpHook.GetLocation(const ar: lua_Debug; out ALocation: TLuaDbgpLocation);
begin
  { ar.source is the chunk name (string chunks) or the file name (file chunks);
    ar.short_src is the same wrapped in [string "..."] for display, so use
    source for matching and reporting. }
  ALocation.Source := DbgpText(ar.source);
  ALocation.Line := ar.currentline;
  ALocation.FuncName := '';
  ALocation.Kind := DbgpText(ar.what);
end;

procedure TLuaDbgpHook.HandleLine(L: Plua_State; ar: lua_Debug);
var
  Info: lua_Debug;
  Loc: TLuaDbgpLocation;
  Verdict: TLuaDbgpPauseVerdict;
begin
  { The hook frame only guarantees event + currentline; resolve what/source/
    name through lua_getinfo so breakpoint matching and the stack have real
    values. }
  DbgpFillInfo(L, ar, Info);

  { Lines inside C functions (engine callbacks) are not Lua lines: skip them so
    step_over steps across native calls instead of stopping inside them. }
  if (Info.what <> nil) and (string(Info.what) = 'C') then
    Exit;

  GetLocation(Info, Loc);

  { Remember the resolved frame so the pause handler (and the vars/eval layer)
    can inspect locals/upvalues/globals while we are stopped. }
  FCurrentFrame := Info;
  FHasFrame := True;

  case FStepKind of
    slkNone:
      if not MatchesBreakpoint(Loc.Source, Loc.Line) then
        Exit;
    slkInto:
      ; { any next Lua line }
    slkOver:
      { Stop once we are back at the depth we stepped from. Deeper frames are
        callees; a shallower depth means the function itself returned. }
      if FDepth > FStepDepth then
        Exit;
    slkOut:
      if FDepth >= FStepDepth then
        Exit;
  end;

  FTerminated := False;
  repeat
    Verdict := ppResume;
    if Assigned(FPauseHandler) then
      FPauseHandler.Pause(FContext, Loc, Verdict)
    else
      Verdict := ppRun;
    case Verdict of
      ppResume:
        ; { keep serving this stop }
      ppRun:
        FStepKind := slkNone;
      ppStepInto:
        begin
          FStepKind := slkInto;
          FStepDepth := FDepth;
          FStepLine := Loc.Line;
        end;
      ppStepOver:
        begin
          FStepKind := slkOver;
          FStepDepth := FDepth;
          FStepLine := Loc.Line;
        end;
      ppStepOut:
        begin
          FStepKind := slkOut;
          FStepDepth := FDepth;
          FStepLine := Loc.Line;
        end;
      ppStop:
        begin
          FStepKind := slkNone;
          RaiseTerminated('Debugger: stopped by the editor');
        end;
      ppDetach:
        begin
          FStepKind := slkNone;
          RaiseTerminated('Debugger: detached');
        end;
    end;
  until Verdict <> ppResume;

  FHasFrame := False; { the stop is over; the frame is no longer valid }

  if FStepKind <> slkNone then
    Exit; { a step is armed: the next matching line stops again }
end;

procedure TLuaDbgpHook.HandleCount;
begin
  { Stands in for the termination hook while the debugger owns the slot. }
  if FTerminated then
    RaiseTerminated('Terminated by user!');
end;

procedure TLuaDbgpHook.RaiseTerminated(const AMessage: string);
begin
  FTerminated := True;
  luaL_error(FState, PUTF8Char(UTF8String(AMessage)));
end;

{ --------------------------------------------------------------- breakpoints --- }

function TLuaDbgpHook.MatchesBreakpoint(const ASource: string; ALine: Integer): Boolean;
var
  I: Integer;
begin
  Result := False;
  if ALine <= 0 then
    Exit;
  for I := 0 to High(FBreakpoints) do
    if FBreakpoints[I].Enabled and (FBreakpoints[I].Line = ALine) and
      SameText(FBreakpoints[I].FileName, ASource) then
      Exit(True);
end;

function TLuaDbgpHook.AddBreakpoint(const AFileName: string; ALine: Integer): Integer;
var
  N: Integer;
begin
  Inc(FNextId);
  N := Length(FBreakpoints);
  SetLength(FBreakpoints, N + 1);
  FBreakpoints[N].Id := FNextId;
  FBreakpoints[N].FileName := AFileName;
  FBreakpoints[N].Line := ALine;
  FBreakpoints[N].Enabled := True;
  Result := FNextId;
end;

procedure TLuaDbgpHook.RemoveBreakpoint(AId: Integer);
var
  I: Integer;
begin
  for I := 0 to High(FBreakpoints) do
    if FBreakpoints[I].Id = AId then
    begin
      Delete(FBreakpoints, I, 1);
      Exit;
    end;
end;

procedure TLuaDbgpHook.ClearBreakpoints;
begin
  SetLength(FBreakpoints, 0);
end;

function TLuaDbgpHook.BreakpointCount: Integer;
begin
  Result := Length(FBreakpoints);
end;

{ ------------------------------------------------------------------ stack --- }

function TLuaDbgpHook.GetStack(out AFrames: array of TLuaDbgpStackFrame): Integer;
var
  Level: Integer;
  arStack, arInfo: lua_Debug;
  Loc: TLuaDbgpLocation;
begin
  Result := 0;
  if FState = nil then
    Exit;
  Level := 0;
  while lua_getstack(FState, Level, arStack) = 1 do
  begin
    { lua_getstack gives the frame's CallInfo; lua_getinfo resolves the
      what/source/name fields the hook frame would otherwise leave nil. }
    DbgpFillInfo(FState, arStack, arInfo);
    GetLocation(arInfo, Loc);
    { A C frame has no line to break on; skip it rather than emit lineno=0. }
    if (arInfo.what <> nil) and (string(arInfo.what) = 'C') then
    begin
      Inc(Level);
      Continue;
    end;
    if Result >= Length(AFrames) then
      Break;
    AFrames[Result].Level := Result;
    AFrames[Result].Location := Loc;
    AFrames[Result].Where := 'file';
    Inc(Result);
    Inc(Level);
  end;
end;

function TLuaDbgpHook.BuildStackXml: string;
var
  Frames: array of TLuaDbgpStackFrame;
  Count: Integer;
  I: Integer;
  Uri: string;
begin
  SetLength(Frames, 16);
  Count := GetStack(Frames);
  if Count = 0 then
    Exit('<stack/>');
  Result := '';
  for I := 0 to Count - 1 do
  begin
    Uri := LuaDbgpUri(Frames[I].Location.Source);
    Result := Result + '<stack level="' + IntToStr(Frames[I].Level) +
      '" type="' + Frames[I].Where + '"';
    if Uri <> '' then
      Result := Result + ' filename="' + LuaDbgpXmlEscape(Frames[I].Location.Source) +
        '" fileuri="' + LuaDbgpXmlEscape(Uri) + '"';
    Result := Result + ' lineno="' + IntToStr(Frames[I].Location.Line) +
      '" function="' + LuaDbgpXmlEscape(Frames[I].Location.FuncName) + '"/>';
  end;
end;

{ ------------------------------------------------------------- lifecycle --- }

constructor TLuaDbgpHook.Create(ALuaState: Plua_State);
begin
  inherited Create;
  FState := ALuaState;
  FDepth := 0;
  FNextId := 0;
  FStepKind := slkNone;
  FStepDepth := -1;
  FStepLine := -1;
  FTerminated := False;
  FContext := nil;
  FHasFrame := False;
end;

destructor TLuaDbgpHook.Destroy;
begin
  Detach;
  inherited Destroy;
end;

procedure TLuaDbgpHook.Install;
var
  H: lua_Hook;
begin
  if FInstalled then
    Exit;
  FOldHook := lua_gethook(FState);
  FOldMask := lua_gethookmask(FState);
  FOldCount := lua_gethookcount(FState);
  LuaDbgpSetContext(FState, Self);
  H := @TLuaDbgpHookDbgpHook;
  lua_sethook(FState, H,
    LUA_MASKCALL or LUA_MASKRET or LUA_MASKLINE or LUA_MASKCOUNT,
    LuaDbgpHookCount);
  FInstalled := True;
end;

procedure TLuaDbgpHook.Restore;
begin
  if not FInstalled then
    Exit;
  lua_sethook(FState, FOldHook, FOldMask, FOldCount);
  lua_pushlightuserdata(FState, nil);
  lua_rawsetp(FState, LUA_REGISTRYINDEX, LuaDbgpContextKey);
  FInstalled := False;
  FDepth := 0;
  FStepKind := slkNone;
end;

procedure TLuaDbgpHook.Attach;
begin
  if FState = nil then
    raise Exception.Create('LuaDebuggerHook: no Lua state');
  Install;
end;

procedure TLuaDbgpHook.Detach;
begin
  Restore;
end;

end.
