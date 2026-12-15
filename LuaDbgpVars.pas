unit LuaDbgpVars;

{
  LuaDbgpVars - the Lua-dependent variable / eval layer of the DBGp client
  (Subtask 3).

  LuaDebugger.pas is transport-only and knows nothing about a live lua_State;
  LuaDebuggerHook.pas owns the hook and the current stop position. This unit
  fills the gap: given a live state and the lua_Debug of the frame we are
  stopped in, it reads/writes locals and upvalues, enumerates globals, and
  evaluates expressions - the command families miniEdit drives while the
  debuggee is paused:

    context_get    -> locals of the current frame + the global table
    property_get   -> one named variable (local, then upvalue, then global)
    property_set   -> assign to a named variable (local, then upvalue)
    property_value -> same lookup as property_get, used by watches
    eval           -> compile + run an expression, report its value

  Everything is built on the Lua 5.5 C API (lua_getlocal/setlocal,
  lua_getupvalue, lua_getfield, luaL_loadstring + lua_pcall). Values are
  rendered as DBGp XML: scalars become base64 CDATA, tables become <property>
  children bounded by max_children / max_depth.

  No socket, no protocol, no XML framing here - the caller (the hook / host)
  wraps the returned inner XML into a <response>. That keeps this unit reusable
  by any Lua host, exactly like LuaDebugger.pas and LuaDebuggerHook.pas.
}

{$ifdef FPC}
{$mode Delphi}{$H+}
{$endif}

interface

uses
  SysUtils, Classes, LuaAPI;

type

  { Bounds for table recursion, mirroring the DBGp feature_set knobs. }
  TLuaDbgpVarLimits = record
    MaxDepth: Integer;    { how deep to recurse into tables }
    MaxChildren: Integer; { how many children to emit per table }
    MaxData: Integer;     { max bytes of scalar data; 0 = unlimited }
    ShowHidden: Boolean;  { include underscore-prefixed names }
  end;

{ ---- helpers ------------------------------------------------------------- }

function LuaDbgpBase64(const Data: string): string;
function LuaDbgpAttrEscape(const S: string): string;
function LuaDbgpTypeName(AType: Integer): string;

{ Render the value at stack index AIdx as DBGp XML. Scalars become
  <property ...><contents>base64</contents></property>; tables recurse up to
  ADepth. AContextName/AFullName name the property. }
function LuaDbgpValueXml(L: Plua_State; AIdx: Integer; const AContextName,
  AName, AFullName: string; ALimits: TLuaDbgpVarLimits; ADepth: Integer): string;

{ ---- lookups ------------------------------------------------------------ }

{ Resolve a variable name in the current frame: local first (by lua_getlocal),
  then upvalue (by lua_getupvalue), then global. On success the value is left
  on the stack and AContextName receives 'local'/'upvalue'/'global'; returns
  the stack index of the value, or 0 when not found. }
function LuaDbgpLookup(L: Plua_State; const AFrame: lua_Debug;
  const AName: string; out AContextName: string): Integer;

{ Assign a value (already pushed on the stack at AValueIdx) to the named
  variable in the current frame (local, then upvalue). Returns True on
  success. }
function LuaDbgpAssign(L: Plua_State; const AFrame: lua_Debug;
  const AName: string; AValueIdx: Integer): Boolean;

{ ---- command bodies ----------------------------------------------------- }

function LuaDbgpContextGet(L: Plua_State; const AFrame: lua_Debug;
  ALimits: TLuaDbgpVarLimits): string;
function LuaDbgpPropertyGet(L: Plua_State; const AFrame: lua_Debug;
  const AName: string; ALimits: TLuaDbgpVarLimits): string;
function LuaDbgpPropertySet(L: Plua_State; const AFrame: lua_Debug;
  const AData: string; ALimits: TLuaDbgpVarLimits): string;
function LuaDbgpEval(L: Plua_State; const AExpr: string;
  ALimits: TLuaDbgpVarLimits): string;

{ Plain-string value rendering (no XML), for hosts whose editor reads a watch
  value as the response root's own text rather than <contents> children.
  Returns the value as text and reports its DBGp type name via ATypeName. }
function LuaDbgpValueString(L: Plua_State; AIdx: Integer;
  ALimits: TLuaDbgpVarLimits; out ATypeName: string): string;

{ Look AName up in the frame (local, then upvalue, then global) and render its
  value with LuaDbgpValueString. Returns False when the name is not found. }
function LuaDbgpLookupValue(L: Plua_State; const AFrame: lua_Debug;
  const AName: string; ALimits: TLuaDbgpVarLimits;
  out AValue: string; out ATypeName: string): Boolean;

{ Compile + run AExpr (a leading "echo " is stripped, as miniEdit sends it) and
  render the result with LuaDbgpValueString. Returns False on a compile/run error. }
function LuaDbgpEvalValue(L: Plua_State; const AExpr: string;
  ALimits: TLuaDbgpVarLimits;
  out AValue: string; out ATypeName: string): Boolean;

implementation

{ ---------------------------------------------------------------- base64 --- }

function LuaDbgpBase64(const Data: string): string;
const
  Alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
var
  I: Integer;
  B0, B1, B2: Byte;
  Group: Integer;
begin
  Result := '';
  I := 1;
  while I <= Length(Data) do
  begin
    B0 := Byte(Data[I]);
    B1 := 0;
    B2 := 0;
    if I + 1 <= Length(Data) then B1 := Byte(Data[I + 1]);
    if I + 2 <= Length(Data) then B2 := Byte(Data[I + 2]);
    Group := (B0 shr 2) and $3F;
    Result := Result + Alphabet[Group + 1];
    Group := ((B0 and $03) shl 4) or ((B1 shr 4) and $0F);
    Result := Result + Alphabet[Group + 1];
    if I + 1 <= Length(Data) then
    begin
      Group := ((B1 and $0F) shl 2) or ((B2 shr 6) and $03);
      Result := Result + Alphabet[Group + 1];
    end
    else
      Result := Result + '=';
    if I + 2 <= Length(Data) then
    begin
      Group := B2 and $3F;
      Result := Result + Alphabet[Group + 1];
    end
    else
      Result := Result + '=';
    Inc(I, 3);
  end;
end;

{ ------------------------------------------------------------ attr escape --- }

function LuaDbgpAttrEscape(const S: string): string;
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
      #13: ;
      #10: Result := Result + '&#10;';
      #9: Result := Result + '&#9;';
    else
      Result := Result + Ch;
    end;
  end;
end;

{ ------------------------------------------------------------ type names --- }

function LuaDbgpTypeName(AType: Integer): string;
begin
  case AType of
    LUA_TNIL: Result := 'nil';
    LUA_TBOOLEAN: Result := 'bool';
    LUA_TLIGHTUSERDATA: Result := 'lightuserdata';
    LUA_TNUMBER: Result := 'float';
    LUA_TSTRING: Result := 'string';
    LUA_TTABLE: Result := 'table';
    LUA_TFUNCTION: Result := 'function';
    LUA_TUSERDATA: Result := 'userdata';
    LUA_TTHREAD: Result := 'thread';
  else
    Result := 'unknown';
  end;
end;

function LuaDbgpNumberTypeName(L: Plua_State; AIdx: Integer): string;
var
  IsNum: LongBool;
  IsInt: LongBool;
begin
  lua_tonumberx(L, AIdx, @IsNum);
  if not IsNum then
    Exit('float');
  { An integer value round-trips through lua_tointegerx; anything else (frac,
    NaN, Inf, out-of-range) is a float. Avoids Trunc's invalid-op on extremes. }
  lua_tointegerx(L, AIdx, @IsInt);
  if IsInt then
    Result := 'int'
  else
    Result := 'float';
end;

{ Render a scalar/contents element for the value at AIdx. }
function LuaDbgpContentsXml(L: Plua_State; AIdx: Integer;
  ALimits: TLuaDbgpVarLimits): string;
var
  S: string;
  Len: size_t;
  P: PUTF8Char;
begin
  case lua_type(L, AIdx) of
    LUA_TBOOLEAN:
      if lua_toboolean(L, AIdx) then S := 'true' else S := 'false';
    LUA_TNUMBER, LUA_TSTRING:
      begin
        P := lua_tolstring(L, AIdx, @Len);
        if P = nil then S := '' else S := string(P);
        if (ALimits.MaxData > 0) and (Length(S) > ALimits.MaxData) then
          SetLength(S, ALimits.MaxData);
      end;
    LUA_TFUNCTION:
      S := 'function';
  else
    S := 'pointer';
  end;
  Result := '<contents xmlns="urn:debugger_protocol_v1" encoding="base64" ' +
    'size="' + IntToStr(Length(S)) + '"><![CDATA[' + LuaDbgpBase64(S) +
    ']]></contents>';
end;

{ A table key rendered as a name: strings/numbers as their text, else ''. }
function LuaDbgpChildName(L: Plua_State; AKeyIdx: Integer): string;
var
  IsNum: LongBool;
  V: lua_Number;
begin
  { lua_tolstring converts the value in place, which would turn a numeric key
    into a string and break the next lua_next. For numbers, read the value and
    format it here instead of touching the stack slot. }
  case lua_type(L, AKeyIdx) of
    LUA_TSTRING:
      Result := string(lua_tostring(L, AKeyIdx));
    LUA_TNUMBER:
      begin
        V := lua_tonumberx(L, AKeyIdx, @IsNum);
        if IsNum then
          Result := FloatToStr(V)
        else
          Result := '';
      end;
  else
    Result := '';
  end;
end;

{ ------------------------------------------------------------- value xml --- }

function LuaDbgpValueXml(L: Plua_State; AIdx: Integer; const AContextName,
  AName, AFullName: string; ALimits: TLuaDbgpVarLimits; ADepth: Integer): string;
var
  T: Integer;
  TypeName: string;
  N, TabIdx, BaseTop: Integer;
  ChildName: string;
begin
  { Whatever path we take, leave the stack exactly as we found it. }
  BaseTop := lua_gettop(L);
  T := lua_type(L, AIdx);
  TypeName := LuaDbgpTypeName(T);
  if T = LUA_TNUMBER then
    TypeName := LuaDbgpNumberTypeName(L, AIdx);

  Result := '<property name="' + LuaDbgpAttrEscape(AName) +
    '" fullname="' + LuaDbgpAttrEscape(AFullName) +
    '" type="' + TypeName + '"';
  if AContextName <> '' then
    Result := Result + ' context="' + AContextName + '"';
  Result := Result + '>';

  if T = LUA_TNIL then
    Result := Result + '<null xmlns="urn:debugger_protocol_v1"/>'
  else if T = LUA_TTABLE then
  begin
    if (ADepth >= ALimits.MaxDepth) or (ALimits.MaxChildren <= 0) then
      Result := Result + '<numchildren xmlns="urn:debugger_protocol_v1">0</numchildren>'
    else
    begin
      { Normalize the table index to absolute so lua_next keeps working after we
        push the traversal key (a negative index would shift under us). }
      if AIdx < 0 then
        TabIdx := lua_gettop(L) + AIdx + 1
      else
        TabIdx := AIdx;
      BaseTop := lua_gettop(L);
      N := 0;
      lua_pushnil(L);
      while (N < ALimits.MaxChildren) and (lua_next(L, TabIdx) <> 0) do
      begin
        Inc(N);
        { After lua_next the key is at -2 and the value at -1. We read the
          child, then pop the value and keep the key for the next iteration. }
        ChildName := LuaDbgpChildName(L, -2);
        if ALimits.ShowHidden or (ChildName = '') or (ChildName[1] <> '_') then
          Result := Result + LuaDbgpValueXml(L, -1, '', ChildName,
            AFullName + '.' + ChildName, ALimits, ADepth + 1);
        lua_settop(L, -2); { pop value, keep key for the next lua_next }
      end;
      { Restore the stack to exactly where we found it, whatever lua_next left
        behind (it pops the exhausted key, but be defensive). }
      if lua_gettop(L) > BaseTop then
        lua_pop(L, lua_gettop(L) - BaseTop);
      Result := Result + '<numchildren xmlns="urn:debugger_protocol_v1">' +
        IntToStr(N) + '</numchildren>';
    end;
  end
  else
    Result := Result + LuaDbgpContentsXml(L, AIdx, ALimits);

  Result := Result + '</property>';

  { Guarantee the stack is balanced no matter which branch ran. }
  if lua_gettop(L) > BaseTop then
    lua_pop(L, lua_gettop(L) - BaseTop);
end;

{ ---- lookups ------------------------------------------------------------ }

{ Push the current frame's function so upvalues can be indexed from it. The
  function ends up at the top of the stack; caller pops it. Returns its index. }
function LuaDbgpPushCurrentFunction(L: Plua_State; const AFrame: lua_Debug): Integer;
var
  Info: lua_Debug;
begin
  FillChar(Info, SizeOf(Info), 0);
  Info.i_ci := AFrame.i_ci;
  lua_getinfo(L, 'f', Info);
  Result := lua_gettop(L);
end;

function LuaDbgpLookup(L: Plua_State; const AFrame: lua_Debug;
  const AName: string; out AContextName: string): Integer;
var
  Name: PUTF8Char;
  N, FuncIdx: Integer;
begin
  Result := 0;
  AContextName := '';

  { locals: lua_getlocal pushes the value and returns its name }
  N := 1;
  while True do
  begin
    Name := lua_getlocal(L, @AFrame, N);
    if Name = nil then Break;
    if string(Name) = AName then
    begin
      AContextName := 'local';
      Exit(lua_gettop(L));
    end;
    lua_pop(L, 1);
    Inc(N);
  end;

  { upvalues of the current function }
  FuncIdx := LuaDbgpPushCurrentFunction(L, AFrame);
  N := 1;
  while True do
  begin
    Name := lua_getupvalue(L, FuncIdx, N);
    if Name = nil then Break;
    if string(Name) = AName then
    begin
      AContextName := 'upvalue';
      Result := lua_gettop(L);
      lua_pop(L, 1); { pop the function }
      Exit(Result);
    end;
    lua_pop(L, 1);
    Inc(N);
  end;
  lua_pop(L, 1); { pop the function }

  { globals }
  lua_pushglobaltable(L);
  lua_getfield(L, -1, PUTF8Char(AName));
  if lua_type(L, -1) <> LUA_TNIL then
  begin
    AContextName := 'global';
    Exit(lua_gettop(L));
  end;
  lua_pop(L, 2); { nil + global table }
end;

function LuaDbgpAssign(L: Plua_State; const AFrame: lua_Debug;
  const AName: string; AValueIdx: Integer): Boolean;
var
  Name: PUTF8Char;
  N, FuncIdx: Integer;
begin
  Result := False;

  { local: lua_setlocal pops the value and returns the name it wrote }
  N := 1;
  while True do
  begin
    Name := lua_getlocal(L, @AFrame, N);
    if Name = nil then Break;
    if string(Name) = AName then
    begin
      lua_pushvalue(L, AValueIdx);
      lua_setlocal(L, @AFrame, N);
      Exit(True);
    end;
    lua_pop(L, 1);
    Inc(N);
  end;

  { upvalue: lua_setupvalue pops the value and returns the name }
  FuncIdx := LuaDbgpPushCurrentFunction(L, AFrame);
  N := 1;
  while True do
  begin
    Name := lua_getupvalue(L, FuncIdx, N);
    if Name = nil then Break;
    if string(Name) = AName then
    begin
      lua_pushvalue(L, AValueIdx);
      lua_setupvalue(L, FuncIdx, N);
      lua_pop(L, 1); { pop the function }
      Exit(True);
    end;
    lua_pop(L, 1);
    Inc(N);
  end;
  lua_pop(L, 1); { pop the function }
end;

{ ---- command bodies ----------------------------------------------------- }

function LuaDbgpContextGet(L: Plua_State; const AFrame: lua_Debug;
  ALimits: TLuaDbgpVarLimits): string;
var
  Name: PUTF8Char;
  N: Integer;
  Ctx: string;
begin
  Result := '';

  { locals of the current frame }
  N := 1;
  while True do
  begin
    Name := lua_getlocal(L, @AFrame, N);
    if Name = nil then Break;
    Ctx := 'local';
    Result := Result + LuaDbgpValueXml(L, lua_gettop(L), Ctx, string(Name),
      string(Name), ALimits, 0);
    lua_pop(L, 1);
    Inc(N);
  end;

  { globals: enumerate the global table, skipping nils and hidden names }
  lua_pushglobaltable(L);
  { stack: [... globals]. Iterate with the standard lua_next idiom: push nil,
    then repeatedly lua_next pops the key and pushes key+value. Key is at -2,
    value at -1; we pop the value each round and keep the key. }
  lua_pushnil(L);
  while lua_next(L, -2) <> 0 do
  begin
    if ALimits.ShowHidden or not ((lua_type(L, -2) = LUA_TSTRING) and
      (Length(lua_tostring(L, -2)) > 0) and (lua_tostring(L, -2)[1] = '_')) then
    begin
      Result := Result + LuaDbgpValueXml(L, -1, 'global',
        lua_tostring(L, -2), lua_tostring(L, -2), ALimits, 0);
    end;
    lua_pop(L, 1); { pop value, keep key for the next lua_next }
  end;
  { lua_next returned 0 and popped the key; pop the global table. }
  lua_pop(L, 1);
end;

function LuaDbgpPropertyGet(L: Plua_State; const AFrame: lua_Debug;
  const AName: string; ALimits: TLuaDbgpVarLimits): string;
var
  Ctx: string;
  Idx: Integer;
begin
  Idx := LuaDbgpLookup(L, AFrame, AName, Ctx);
  if Idx = 0 then
    Exit('');
  Result := LuaDbgpValueXml(L, Idx, Ctx, AName, AName, ALimits, 0);
  lua_pop(L, 1);
end;

function LuaDbgpPropertySet(L: Plua_State; const AFrame: lua_Debug;
  const AData: string; ALimits: TLuaDbgpVarLimits): string;
var
  Eq: Integer;
  Name, Expr: string;
  Status: Integer;
begin
  Eq := Pos('=', AData);
  if Eq <= 1 then
    Exit('');
  Name := Copy(AData, 1, Eq - 1);
  Expr := Copy(AData, Eq + 1, MaxInt);

  { Evaluate the right-hand side as Lua source. luaL_loadstring compiles a
    chunk, not an expression, so wrap it in "return (...)" to get its value. }
  Status := luaL_loadstring(L, PUTF8Char(UTF8String('return (' + Expr + ')')));
  if Status <> LUA_OK then
    Exit('');
  Status := lua_pcall(L, 0, 1, 0);
  if Status <> LUA_OK then
  begin
    lua_pop(L, 1);
    Exit('');
  end;

  if not LuaDbgpAssign(L, AFrame, Name, lua_gettop(L)) then
  begin
    lua_pop(L, 1);
    Exit('');
  end;
  lua_pop(L, 1); { pop the assigned value }

  { Report the new value. }
  Result := LuaDbgpPropertyGet(L, AFrame, Name, ALimits);
end;

function LuaDbgpEval(L: Plua_State; const AExpr: string;
  ALimits: TLuaDbgpVarLimits): string;
var
  Expr: string;
  Status: Integer;
begin
  Expr := AExpr;
  { miniEdit sends "eval -- echo <expr>"; strip the leading "echo ". }
  if Copy(Expr, 1, 5) = 'echo ' then
    Expr := Copy(Expr, 6, MaxInt);

  { luaL_loadstring compiles a chunk, not an expression, so wrap it in
    "return (...)" to capture the expression's value. }
  Status := luaL_loadstring(L, PUTF8Char(UTF8String('return (' + Expr + ')')));
  if Status <> LUA_OK then
    Exit('');
  Status := lua_pcall(L, 0, 1, 0);
  if Status <> LUA_OK then
  begin
    lua_pop(L, 1);
    Exit('');
  end;
  Result := LuaDbgpValueXml(L, lua_gettop(L), '', 'expr', 'expr', ALimits, 0);
  lua_pop(L, 1);
end;

{ ---- plain-string rendering (watch / eval value text) ------------------- }

{ A table as a bounded, shallow "key=value" list. Shallow on purpose: nested
  tables/functions render as their type name, so a self-referential table cannot
  loop. Bounded by MaxChildren so a huge table cannot blow up the response. }
function LuaDbgpTableString(L: Plua_State; AIdx: Integer;
  ALimits: TLuaDbgpVarLimits): string;
var
  TabIdx, N, BaseTop, MaxN: Integer;
  ChildName: string;
  VT: Integer;
  P: PUTF8Char;
  Len: size_t;
begin
  if AIdx < 0 then
    TabIdx := lua_gettop(L) + AIdx + 1
  else
    TabIdx := AIdx;
  BaseTop := lua_gettop(L);
  MaxN := ALimits.MaxChildren;
  if (MaxN <= 0) or (MaxN > 32) then
    MaxN := 32;
  Result := '{';
  N := 0;
  lua_pushnil(L);
  while (N < MaxN) and (lua_next(L, TabIdx) <> 0) do
  begin
    if N > 0 then
      Result := Result + ', ';
    ChildName := LuaDbgpChildName(L, -2);
    if ChildName = '' then
      ChildName := '?';
    Result := Result + '[' + ChildName + ']=';
    VT := lua_type(L, -1);
    case VT of
      LUA_TNIL:
        Result := Result + 'nil';
      LUA_TBOOLEAN:
        if lua_toboolean(L, -1) then
          Result := Result + 'true'
        else
          Result := Result + 'false';
      LUA_TNUMBER, LUA_TSTRING:
        begin
          P := lua_tolstring(L, -1, @Len);
          if P = nil then
            Result := Result + '?'
          else
            Result := Result + string(P);
        end;
      LUA_TTABLE:
        Result := Result + 'table';
      LUA_TFUNCTION:
        Result := Result + 'function';
    else
      Result := Result + 'userdata';
    end;
    Inc(N);
    lua_settop(L, -2); { pop value, keep key for the next lua_next }
  end;
  if lua_gettop(L) > BaseTop then
    lua_pop(L, lua_gettop(L) - BaseTop);
  Result := Result + '}';
end;

function LuaDbgpValueString(L: Plua_State; AIdx: Integer;
  ALimits: TLuaDbgpVarLimits; out ATypeName: string): string;
var
  T: Integer;
  P: PUTF8Char;
  Len: size_t;
begin
  T := lua_type(L, AIdx);
  ATypeName := LuaDbgpTypeName(T);
  if T = LUA_TNUMBER then
    ATypeName := LuaDbgpNumberTypeName(L, AIdx);
  case T of
    LUA_TNIL:
      Result := '';
    LUA_TBOOLEAN:
      if lua_toboolean(L, AIdx) then
        Result := 'true'
      else
        Result := 'false';
    LUA_TNUMBER, LUA_TSTRING:
      begin
        P := lua_tolstring(L, AIdx, @Len);
        if P = nil then
          Result := ''
        else
          Result := string(P);
      end;
    LUA_TTABLE:
      Result := LuaDbgpTableString(L, AIdx, ALimits);
    LUA_TFUNCTION:
      Result := 'function';
  else
    Result := 'pointer';
  end;
  if (ALimits.MaxData > 0) and (Length(Result) > ALimits.MaxData) then
    SetLength(Result, ALimits.MaxData);
end;

function LuaDbgpLookupValue(L: Plua_State; const AFrame: lua_Debug;
  const AName: string; ALimits: TLuaDbgpVarLimits;
  out AValue: string; out ATypeName: string): Boolean;
var
  Ctx: string;
  Idx: Integer;
begin
  AValue := '';
  ATypeName := '';
  Idx := LuaDbgpLookup(L, AFrame, AName, Ctx);
  if Idx = 0 then
    Exit(False);
  AValue := LuaDbgpValueString(L, Idx, ALimits, ATypeName);
  lua_pop(L, 1);
  Exit(True);
end;

function LuaDbgpEvalValue(L: Plua_State; const AExpr: string;
  ALimits: TLuaDbgpVarLimits;
  out AValue: string; out ATypeName: string): Boolean;
var
  Expr: string;
  Status: Integer;
begin
  AValue := '';
  ATypeName := '';
  Expr := AExpr;
  { miniEdit sends "eval -- echo <expr>"; strip the leading "echo ". }
  if Copy(Expr, 1, 5) = 'echo ' then
    Expr := Copy(Expr, 6, MaxInt);
  Status := luaL_loadstring(L, PUTF8Char(UTF8String('return (' + Expr + ')')));
  if Status <> LUA_OK then
    Exit(False);
  Status := lua_pcall(L, 0, 1, 0);
  if Status <> LUA_OK then
  begin
    lua_pop(L, 1);
    Exit(False);
  end;
  AValue := LuaDbgpValueString(L, lua_gettop(L), ALimits, ATypeName);
  lua_pop(L, 1);
  Exit(True);
end;

end.
