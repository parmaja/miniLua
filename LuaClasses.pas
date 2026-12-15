unit LuaClasses;
{**
 *  This file is part of the "Tyro"
 *
 * @license   MIT
 *
 * @author    Zaher Dirkey
 *
 *
 *  TODO  http://docwiki.embarcadero.com/RADStudio/Rio/en/Supporting_Properties_and_Methods_in_Custom_Variants
 *}

{$ifdef fpc}
{$mode delphi}
{$else}
{$RTTI EXPLICIT METHODS([vcPublic, vcProtected, vcPublished])}
{$endif}
{$H+}{$M+}
{$MINENUMSIZE 4}

interface

uses
  Classes, SysUtils, Rtti, SyncObjs,
  LuaAPI;

type
  { Re-exported Lua types so callers can use LuaClasses without depending on LuaAPI directly }
  Plua_State = LuaAPI.Plua_State;
  lua_CFunction = LuaAPI.lua_CFunction;
  lua_Debug = LuaAPI.lua_Debug;
  Plua_Debug = LuaAPI.Plua_Debug;
  lua_Hook = LuaAPI.lua_Hook;
  lua_Integer = LuaAPI.lua_Integer;

  TLuaStatus = (luaNone, luaReady, luaRunning, luaTerminated);

  { TLuaObject }

  TLuaObject = class abstract(TObject)
  private
  protected
    function Setter(L: PLua_State): integer; virtual;
    function Getter(L: PLua_State): integer; virtual;
    procedure EnumMethods;
    procedure RegisterMethod(const AName: string; AParams: TStringList); virtual;
  public
    function __setter(L: PLua_State): integer; cdecl;
    function __getter(L: PLua_State): integer; cdecl;
  public
    //Name: string;
    procedure Register(L: PLua_State); virtual;
    constructor Create;
  published
  end;

  TLua = record
  private
    FVersion: Double;
    function GetStatus: TLuaStatus;
    procedure SetStatus(AStatus: TLuaStatus);
  public
    State: Plua_State;
    procedure Init(SafeMode: Boolean = True; HookCount: Integer = 100);
    procedure Close;
    procedure SetReady;
    procedure SetTerminated;
    property Version: Double read FVersion;
    property Status: TLuaStatus read GetStatus write SetStatus;
  end;

  { TLuaParam }

  TLuaMethod = function(L: Plua_State): integer of object cdecl;
  TLuaFunction = lua_CFunction;

  { TLuaChunk }

  { A chunk compiled and kept in the registry. Ref is LUA_NOREF when the
    compilation failed, and Error then holds the syntax message. Pass it to
    TLuaHelper.UnloadString to release the registry slot. }
  TLuaChunk = record
    Name: string;
    Ref: Integer;
    Error: string;
    function Ok: Boolean;
  end;

  { TLuaHelper }

  { Every string in TLuaHelper is declared as plain `string` so the same code
    compiles for both FPC and Delphi: `string` is AnsiString under FPC and
    UnicodeString under Delphi. The UTF8String conversion happens once, at
    each LuaApi call site, instead of leaking UTF8String through the public
    API and forcing every caller to convert by hand. }
  TLuaHelper = record helper for lua_State
  private
  public

    function FunctionExists(const FunctionName: string): Boolean;

    //Call the global function AName. The AArgs arguments must already be on the
    //top of the stack; they are consumed either way. An absent or non-function
    //global is ignored (the arguments are dropped) and counts as a successful
    //no-op. When the call raises, Output gets the error message and the result
    //is False. Used for the engine's main-thread update()/draw() callbacks.
    function CallGlobal(const Name: string; AArgs: Integer; out Output: string): Boolean;

    procedure RegisterGlobal(const Name: string; LuaFunction: TLuaFunction); overload;
    procedure RegisterGlobal(const Name: string; Method: TLuaMethod); overload;
    procedure RegisterGlobal(const Name: string; Value: string); overload;
    procedure RegisterGlobal(const Name: string; Value: Integer); overload;
    procedure RegisterGlobal(const Name: string; Value: Double); overload;

    procedure Register(const Name: string; Value: string); overload;
    procedure Register(const Name: string; Value: Integer); overload;
    procedure Register(const Name: string; Value: Double); overload;
{
    RegisterMethod_1 gives the C callback access to the actual Lua table, not just the underlying C/Delphi object.
    RegisterMethod_2 only knows the C object.

    Here is why a callback needs the Lua table:

    The benefit is that RegisterMethod_1 gives the C callback access to the actual Lua table, not just the underlying C/Delphi object.
    RegisterMethod_2 only knows the C object. RegisterMethod_1 knows both.

    * Lua-side state: To read or write fields stored directly in the Lua table (e.g., custom properties not exposed to C).
    * Wrapper identity: If multiple Lua tables wrap the same underlying C object, the callback knows exactly which Lua table to interact with.
    * C-to-Lua callbacks: If the method registers an event (like "on animation finish"), the C code needs the Lua table reference to call back into Lua later.
    * Garbage Collection: Holding the table as an upvalue prevents the Lua table from being garbage-collected while the closure exists.

    Summary: Use RegisterMethod_2 for pure C-side logic. Use RegisterMethod_1 when the method needs to interact with the Lua-side wrapper.
}
    //RegisterMethod_1
    procedure Register(const Name: string; Method: TLuaMethod); overload;

    procedure RegisterMethod(const Name: string; Method: TLuaMethod); overload;
    //
    //RegisterMethod_2
    procedure Register(const Table, Name: string; AObject:TObject; Method: TLuaMethod; AToMeta: Boolean = False); overload;
    procedure Register(const Name: string; LuaFunction: TLuaFunction); overload;
    //Must be last one after object fields
    procedure Register(const Table: string; AObject: TLuaObject); overload;
    //Set a method into the table that is just below the top of the stack (no self table injected); used for metamethods
    procedure RegisterMeta(const Name: string; Method: TLuaMethod); overload;

    //Low-level stack access used by the C callbacks; keeps the callers independent of LuaAPI
    function ToString(Index: Integer): string; overload;
    function ToString(Index: Integer; const Name: string): string; overload;
    //Convert any value to its string representation, pushing and popping the
    //temporary copy Lua makes (the old luaL_tolstring + lua_pop pair).
    function ToStringOf(Index: Integer): string;

    function ToNumber(Index: Integer): Double;
    function ToBoolean(Index: Integer): Boolean;
    function ToInteger(Index: Integer): Integer; overload;
    function ToInt64(Index: Integer): Int64; overload;
    function ToInteger(Index: Integer; const Name: string): Integer; overload;
    function ToPointer(Index: Integer): Pointer;

    function PopString: string;
    function PopInteger: Integer; overload;

    //Type checks
    function IsInteger(Index: Integer): Boolean;
    function IsNumber(Index: Integer): Boolean;
    function IsNil(Index: Integer): Boolean;
    function IsString(Index: Integer): Boolean;
    function IsFunction(Index: Integer): Boolean;
    function IsBoolean(Index: Integer): Boolean;
    function IsNoneOrNil(Index: Integer): Boolean;
    function IsTable(Index: Integer): Boolean;

    function GetType(Index: Integer): Integer;

    procedure PushBoolean(Value: Boolean);
    procedure PushInteger(Value: lua_Integer);
    procedure PushNumber(Value: Double);
    procedure PushAnsiString(const Value: AnsiString); overload;
    procedure PushString(const Value: string); overload;
    procedure PushStringData(Data: Pointer; Len: Integer);
    procedure PushNil;
    procedure PushValue(Index: Integer);

    procedure Pop(Count: Integer = 1);

    //Low-level stack helpers; they mirror the Lua API so callers do not need
    //to include LuaAPI directly.
    function StackCount: Integer;

    {* SetTop
    • Shrinking the stack: If index is smaller than the current stack top, elements above index are discarded.
    • Growing the stack: If index is larger than the current stack top, new slots are pushed and filled with nil.
    • Emptying the stack: Calling lua_settop(L, 0) removes all elements from the stack.
    • Negative indices: Negative values set the stack top relative to the current top. For example, lua_settop(L, -1) leaves the stack unchanged.
    *}
    procedure SetTop(Index: Integer);
    procedure Insert(Index: Integer);
    procedure Replace(Index: Integer);
    function AbsIndex(Index: Integer): Integer;
    procedure PushGlobalTable;
    function RawLength(Index: Integer): Integer;
    function TypeName(Index: Integer): string;
    function TypeNameOfType(AType: Integer): string;
    procedure CreateTable(Narr, Nrec: Integer);

    //Tables and globals
    function GetGlobal(const Name: string): Integer;
    procedure SetGlobal(const Name: string);
    function GetTable(Index: Integer): Integer;
    procedure SetTable(Index: Integer);
    function GetMetaTable(Index: Integer): Integer;
    function RawGet(Index: Integer): Integer;
    procedure RawSet(Index: Integer);
    function RawGetI(Index, N: Integer): Integer;
    procedure RawSetI(Index, N: Integer);
    function RawGetP(Index: Integer; P: Pointer): Integer;
    procedure RawSetP(Index: Integer; P: Pointer);
    function RawEqual(Index1, Index2: Integer): Boolean;
    function Next(Index: Integer): Integer;

    //Protected calls and errors (PCall)
    function PCall(NArgs, NResults: Integer; ErrFunc: Integer = 0): Integer; overload;
    function ProtectedCall(NArgs, NResults: Integer; ErrFunc: Integer = 0): Boolean;
    function Error(const Msg: string): Integer;
    procedure Traceback(const Msg: string; Level: Integer = 0);

    //Registry references
    function Ref: Integer;
    procedure Unref(Aref: Integer);

    function GetRegistry(const Name: string): Integer;
    procedure SetRegistry(const Name: string);
    function GetRegistryRef(Aref: Integer): Integer;
    procedure SetRegistryRef(Aref: Integer);
    function GetRegistryPointer(P: Pointer): Integer;
    procedure SetRegistryPointer(P: Pointer);

    //Debug hooks
    procedure SetHook(AFunc: lua_Hook; AMask, ACount: Integer);
    function GetHook: lua_Hook;
    function GetHookMask: Integer;
    function GetHookCount: Integer;

    procedure NewTable;
    procedure BeginTable;
    procedure SetMetaTable(Index: Integer);
    procedure EndTableGlobal(Table: string; AObject: TLuaObject = nil);

    function GetField(Index: Integer; const Name: string): Integer;
    procedure SetField(Index: Integer; const Name: string);

    procedure Remove(Index: Integer);

    function GetStack(Level: Integer; var AInfo: lua_Debug): Boolean;
    function GetInfo(const What: string; var AInfo: lua_Debug): Boolean;

    procedure RegisterTable(Table: string);

    //Run
    //Compile Script and leave the function on the stack. On failure Error gets
    //the syntax message and the stack is balanced again.
    function LoadBuffer(const Script, ChunkName: string; out Error: string): Boolean;
    //Compile FileName and leave the function on the stack.
    function LoadFile(const FileName: string; out Error: string): Boolean;
    //Compile Script and return it as a TLuaChunk holding its registry
    //reference. On failure Ref is LUA_NOREF and Error has the syntax message.
    function LoadString(const Script, ChunkName: string): TLuaChunk; overload;
    //Release the registry reference held by a loaded chunk.
    procedure UnloadString(var AChunk: TLuaChunk);

    //Same ProtectedCall but return boolean
    function Run(NArgs, NResults: Integer): Boolean; overload;

    function Run(Ref: Integer; out Output: string): Boolean; overload;

    function RunString(Script: string; ChunkName: string; out Output: string): Boolean;
    function RunFile(FileName: string; out Output: string): Boolean;

  end;

const
  { Re-exported constants; callers no longer need LuaAPI in their uses clause. }
  LUA_REGISTRYINDEX = LuaAPI.LUA_REGISTRYINDEX;
  LUA_RIDX_GLOBALS = LuaAPI.LUA_RIDX_GLOBALS;
  LUA_NOREF = LuaAPI.LUA_NOREF;
  LUA_REFNIL = LuaAPI.LUA_REFNIL;
  LUA_OK = LuaAPI.LUA_OK;
  LUA_MULTRET = LuaAPI.LUA_MULTRET;
  LUA_MASKCOUNT = LuaAPI.LUA_MASKCOUNT;
  LUA_TNONE = LuaAPI.LUA_TNONE;
  LUA_TNIL = LuaAPI.LUA_TNIL;
  LUA_TBOOLEAN = LuaAPI.LUA_TBOOLEAN;
  LUA_TLIGHTUSERDATA = LuaAPI.LUA_TLIGHTUSERDATA;
  LUA_TNUMBER = LuaAPI.LUA_TNUMBER;
  LUA_TSTRING = LuaAPI.LUA_TSTRING;
  LUA_TTABLE = LuaAPI.LUA_TTABLE;
  LUA_TFUNCTION = LuaAPI.LUA_TFUNCTION;
  LUA_TUSERDATA = LuaAPI.LUA_TUSERDATA;
  LUA_TTHREAD = LuaAPI.LUA_TTHREAD;

implementation

function lua_table_method_callback(L: Plua_State): integer; cdecl;
var
  Method: TMethod;
begin
  Method.Data := lua_topointer(L, lua_upvalueindex(1));
  Method.Code := lua_topointer(L, lua_upvalueindex(2));
  if Method.Data = nil then
    raise Exception.Create('Lua: cannot execute object method!');
  Result := TLuaMethod(Method)(L);
end;

procedure lua_register_global_method(L: Plua_State; Name: string; Method: TLuaMethod);
begin
  lua_pushlightuserdata(L, TMethod(method).Data);
  lua_pushlightuserdata(L, TMethod(method).Code);
  lua_pushcclosure(L, @lua_table_method_callback, 2);
  lua_setglobal(L, PUTF8Char(UTF8String(Name)));
end;

procedure lua_push_method(L: Plua_State; Name: string; method: TLuaMethod);
begin
  lua_pushlightuserdata(L, TMethod(method).Data);
  lua_pushlightuserdata(L, TMethod(method).Code);
  lua_pushcclosure(L, @lua_table_method_callback, 2);
  lua_setfield(L, -2, PUTF8Char(UTF8String(Name)));
end;

//Fetch the global table by name, pushing it. When the global is absent or holds
//a non-table value (nil/string/number), the old value is discarded and a fresh
//table is pushed instead. Returns True when the table was just created.
//The stack is balanced on exit (exactly the table, nothing else), so callers
//cannot leak the nil that lua_getglobal pushes for a missing global.
function lua_get_or_create_table(L: Plua_State; const table: string): Boolean;
begin
  lua_getglobal(L, PUTF8Char(UTF8String(table)));
  if lua_type(L, -1) = LUA_TTABLE then
    Result := False
  else
  begin
    lua_pop(L, 1); //discard the non-table value (or nil)
    lua_newtable(L);
    Result := True;
  end;
end;

procedure lua_register_table(L: Plua_State; table: string);
begin
  //table
  lua_newtable(L);
  //metatable
  lua_newtable(L); //Yes again
  lua_setmetatable(L, -2);
  //end metatable
  lua_setglobal(L, PUTF8Char(UTF8String(table))); //set table name
  //end table
end;

procedure lua_register_table_index(L: Plua_State; table: string; obj: TLuaObject);
begin
  //table
  lua_get_or_create_table(L, table); //push the table

  //metatable
  lua_newtable(L);

  lua_push_method(L, '__index', obj.__getter);
  lua_push_method(L, '__newindex', obj.__setter);

  lua_setmetatable(L, -2);
  //end metatable

  lua_setglobal(L, PUTF8Char(UTF8String(table))); //set table name; pops the table
end;

procedure lua_register_table_method(L: Plua_State; table: string; Name: string; obj: TObject; method: TLuaMethod; AToMeta: Boolean);
begin
  lua_get_or_create_table(L, table); //push the table
  if AToMeta then
  begin
    if lua_getmetatable(L, -1) = 0 then
    begin
      lua_pop(L, 1);
      lua_newtable(L);
      lua_setmetatable(L, -2);
      lua_getmetatable(L, -1);
    end;
  end;
  lua_push_method(L, Name, method);

  if AToMeta then
    lua_pop(L, 2) //pop table and metatable from stack
  else
    lua_setglobal(L, PUTF8Char(UTF8String(table))); //set table name; pops the table
end;

procedure lua_register_table_value(L: Plua_State; table, Name: string; Value: integer);
begin
  lua_get_or_create_table(L, table); //push the table
  lua_pushinteger(L, Value);
  lua_setfield(L, -2, PUTF8Char(UTF8String(Name)));
  lua_setglobal(L, PUTF8Char(UTF8String(table))); //set table name; pops the table
end;

procedure lua_register_string(L: Plua_State; Name: string; Value: string);
begin
  lua_pushstring(L, PUTF8Char(UTF8String(Value)));
  lua_setfield(L, -2, PUTF8Char(UTF8String(Name)));
end;

procedure lua_register_integer(L: Plua_State; Name: string; Value: integer);
begin
  lua_pushinteger(L, Value);
  lua_setfield(L, -2, PUTF8Char(UTF8String(Name)));
end;

procedure lua_register_number(L: Plua_State; Name: string; Value: Double);
begin
  lua_pushnumber(L, Value);
  lua_setfield(L, -2, PUTF8Char(UTF8String(Name)));
end;

procedure lua_register_global_integer(L: Plua_State; Name: string; Value: integer);
begin
  lua_pushinteger(L, Value);
  lua_setglobal(L, PUTF8Char(UTF8String(Name)));
end;

procedure lua_register_global_number(L: Plua_State; Name: string; Value: double);
begin
  lua_pushnumber(L, Value);
  lua_setglobal(L, PUTF8Char(UTF8String(Name)));
end;

procedure lua_register_global_string(L: Plua_State; Name: string; Value: string);
begin
  lua_pushstring(L, PUTF8Char(UTF8String(Value)));
  lua_setglobal(L, PUTF8Char(UTF8String(Name)));
end;

function LuaAlloc({%H-}ud, ptr: Pointer; {%H-}osize, nsize: size_t): Pointer; cdecl;
begin
  //C realloc contract used by Lua:
  //  ptr=nil, nsize>0  -> allocate               (ReallocMem(nil, n) allocates)
  //  ptr<>nil, nsize>0 -> grow/shrink in place   (may move)
  //  nsize=0           -> free and return nil    (Lua never keeps a result on free)
  //Any failure signals Lua by returning nil.
  Result := nil;
  try
    if nsize = 0 then
    begin
      if ptr <> nil then
        FreeMem(ptr);
      Exit;
    end;
    Result := ptr;
    ReallocMem(Result, nsize);
  except
    Result := nil;
  end;
end;

type
  TLuaExtraSpace = class(TObject)
  public
    Status: TLuaStatus;
  end;
  PLuaExtraSpace = ^TLuaExtraSpace;

function LuaStatusPointer(L: Plua_State): TLuaExtraSpace; inline;
begin
  Result := TLuaExtraSpace(PPointer(lua_getextraspace(L))^);
end;

procedure HookCallback(L: Plua_State; ar: Plua_Debug); cdecl;
var
  AExtraSpace: TLuaExtraSpace;
begin
  AExtraSpace := LuaStatusPointer(L);
  if (AExtraSpace <> nil) then
  begin
    if (TInterlocked.Add(Integer(AExtraSpace.Status), 0) = Ord(luaTerminated)) then
      luaL_error(L, PUTF8Char('Terminated by user!'));
  end;
end;

{ TLuaObject }

function TLuaObject.__setter(L: PLua_State): integer; cdecl;
begin
  Result := Setter(L);
end;

function TLuaObject.__getter(L: PLua_State): integer; cdecl;
begin
  Result := Getter(L);
end;

function TLuaObject.Setter(L: PLua_State): integer;
begin
  Result := 0;
end;

function TLuaObject.Getter(L: PLua_State): integer;
begin
  Result := 0;
end;

procedure TLuaObject.EnumMethods;
var
  aContext: TRttiContext;
  aMethods: TArray<TRttiMethod>;
  procedure EnumParams(aMethod: TRttiMethod);
  var
    //aType: TRttiType;
    aParams: TStringList;
    aMethodParameter: TRttiParameter;
    aMethodParameters: TArray<TRttiParameter>;
  begin
    aParams := TStringList.Create;
    try
      aParams.NameValueSeparator := ':';
      aMethodParameters := aMethod.GetParameters;
      for aMethodParameter in aMethodParameters do
      begin
        aParams.AddPair(aMethodParameter.Name, aMethodParameter.ParamType.Name);
      end;
      RegisterMethod(aMethod.Name, aParams);
    finally
      aParams.Free;
    end;
  end;
var
  aType: TRttiType;
  aMethod: TRttiMethod;
begin
  aContext := TRttiContext.Create;
  try
    aType := aContext.GetType(ClassType);
    if aType <> nil then
    begin
      aMethods := aType.GetMethods;
      for aMethod in aMethods do
        EnumParams(aMethod);
    end;
  finally
    aContext.Free;
  end;
end;

procedure TLuaObject.RegisterMethod(const AName: string; AParams: TStringList);
begin

end;

procedure TLuaObject.Register(L: PLua_State);
begin
end;

constructor TLuaObject.Create;
begin
  inherited Create;
//  EnumMethods; not yet
end;

{ TLua }

function TLua.GetStatus: TLuaStatus;
var
  AExtraSpace: TLuaExtraSpace;
begin
  if State = nil then
    Exit(luaNone);
  AExtraSpace := LuaStatusPointer(State);
  if AExtraSpace = nil then
    Exit(luaNone);
  Result := TLuaStatus(TInterlocked.Add(Integer(AExtraSpace.Status), 0));
end;

procedure TLua.SetStatus(AStatus: TLuaStatus);
var
  AExtraSpace: TLuaExtraSpace;
begin
  if State = nil then
    Exit;
  AExtraSpace := LuaStatusPointer(State);
  if AExtraSpace <> nil then
    TInterlocked.Exchange(Integer(AExtraSpace.Status), Ord(AStatus));
end;

procedure TLua.SetReady;
begin
  SetStatus(luaReady);
end;

procedure TLua.SetTerminated;
begin
  SetStatus(luaTerminated);
end;

procedure TLua.Init(SafeMode: Boolean; HookCount: Integer);
var
  AExtraSpace: TLuaExtraSpace;
begin
  //Both in-tree call sites keep the record in a zeroed class field, but a
  //record that already owns a Lua state must release it first: Self :=
  //Default(TLua) below would otherwise just drop the pointer (leaking the
  //state, its extraspace status and every allocate).
  if State <> nil then
    Close;
  Self := Default(TLua);
  AExtraSpace := TLuaExtraSpace.Create;
  AExtraSpace.Status := luaNone;
  State := lua_newstate(@LuaAlloc, nil, 0);
  if State = nil then
  begin
    AExtraSpace.Free;
    raise Exception.Create('Unable to create Lua state');
  end;
  PPointer(lua_getextraspace(State))^ := AExtraSpace;
  FVersion := lua_version(State);
  //All libraries
  luaL_openselectedlibs(State, -1, 0);
  //Remove direct file system access through io and os: openfile() is the only
  //way a script gets at a file, and it refuses anything outside the workspace
  lua_pushnil(State);
  if SafeMode then
  begin
    lua_setglobal(State, PUTF8Char('io'));
    lua_pushnil(State);
    lua_setglobal(State, PUTF8Char('os'));
    //Close the loaders that would walk around that guard: dofile and loadfile run
    //any Lua file on disk and require can pull in a native module. require itself
    //is put back by the script class with a loader that only reads inside the
    //workspace and the app folder; see TLuaScript.Require_func.
    lua_pushnil(State);
    lua_setglobal(State, PUTF8Char('dofile'));
    lua_pushnil(State);
    lua_setglobal(State, PUTF8Char('loadfile'));
    lua_pushnil(State);
    lua_setglobal(State, PUTF8Char('require'));
    //package and debug go too: package.loadlib can still pull in a native
    //module and debug reaches the registry and the call stack, which would
    //walk straight around every guard above. require does not need either --
    //TLuaScript.Require_func keeps its cache in the registry, not in
    //package.loaded.
    lua_pushnil(State);
    lua_setglobal(State, PUTF8Char('package'));
    lua_pushnil(State);
    lua_setglobal(State, PUTF8Char('debug'));
  end;
  SetReady;
  if HookCount > 0 then
    lua_sethook(State, @HookCallback, LUA_MASKCOUNT, HookCount);
end;

procedure TLua.Close;
var
  AExtraSpace: TLuaExtraSpace;
begin
  if State = nil then
    Exit;
  AExtraSpace := LuaStatusPointer(State);
  lua_close(State);
  State := nil;
  if AExtraSpace <> nil then
    AExtraSpace.Free;
end;

{ TLuaHelper }

procedure TLuaHelper.RegisterGlobal(const Name: string; Method: TLuaMethod);
begin
  lua_register_global_method(@Self, Name, Method);
end;

procedure TLuaHelper.RegisterGlobal(const Name: string; LuaFunction: TLuaFunction);
begin
  lua_reg_global_function(@Self, PUTF8Char(UTF8String(Name)), LuaFunction);
end;

procedure TLuaHelper.RegisterGlobal(const Name: string; Value: string);
begin
  lua_register_global_string(@Self, Name, Value);
end;

procedure TLuaHelper.RegisterGlobal(const Name: string; Value: Integer);
begin
  lua_register_global_integer(@Self, Name, Value);
end;

procedure TLuaHelper.RegisterGlobal(const Name: string; Value: Double);
begin
  lua_register_global_number(@Self, Name, Value);
end;

procedure TLuaHelper.Register(const Name: string; Value: string);
begin
  lua_register_string(@Self, Name, Value);
end;

procedure TLuaHelper.Register(const Name: string; Value: Integer);
begin
  lua_register_integer(@Self, Name, Value);
end;

procedure TLuaHelper.Register(const Name: string; Value: Double);
begin
  lua_register_number(@Self, Name, Value);
end;

function lua_method_callback(L: Plua_State): integer; cdecl;
var
  Method: TMethod;
begin
  Method.Data := lua_topointer(L, lua_upvalueindex(1));
  Method.Code := lua_topointer(L, lua_upvalueindex(2));
  if Method.Data = nil then
    raise Exception.Create('Lua: cannot execute object method!');
  Result := TLuaMethod(Method)(L);
end;

function lua_method_callback_index(L: Plua_State): integer; cdecl;
var
  Method: TMethod;
begin
  Method.Data := lua_topointer(L, lua_upvalueindex(1));
  Method.code := lua_topointer(L, lua_upvalueindex(2));
  lua_pushvalue(L, lua_upvalueindex(3));
  lua_insert(L, 1);
  if Method.Data = nil then
    raise Exception.Create('Lua: cannot execute object method!');
  Result := TLuaMethod(Method)(L);
end;

procedure TLuaHelper.Register(const Name: string; Method: TLuaMethod);
begin
  lua_pushlightuserdata(@Self, TMethod(method).Data);
  lua_pushlightuserdata(@Self, TMethod(method).Code);
  lua_pushvalue(@Self, -3);
  lua_pushcclosure(@Self, @lua_method_callback_index, 3);
  lua_setfield(@Self, -2, PUTF8Char(UTF8String(Name)));
end;

procedure TLuaHelper.RegisterMethod(const Name: string; Method: TLuaMethod);
begin
  lua_pushlightuserdata(@Self, TMethod(method).Data);
  lua_pushlightuserdata(@Self, TMethod(method).Code);
  lua_pushcclosure(@Self, @lua_method_callback, 2);
  lua_setfield(@Self, -2, PUTF8Char(UTF8String(Name)));
end;

procedure TLuaHelper.Register(const Table, Name: string; AObject: TObject; Method: TLuaMethod; AToMeta: Boolean);
begin
  lua_register_table_method(@Self, Table, Name, AObject, Method, AToMeta);
end;

procedure TLuaHelper.RegisterMeta(const Name: string; Method: TLuaMethod);
begin
  lua_push_method(@Self, Name, Method);
end;

function TLuaHelper.ToString(Index: Integer): string;
var
  Len: size_t;
  P: PUTF8Char;
begin
  //lua_tostring's PChar stops at the first NUL, which silently truncated
  //binary strings (WAV headers built with string.char). Ask Lua for the
  //length and copy the bytes verbatim - UTF-8 text is byte-identical, and
  //embedded NULs now survive the trip into a Pascal AnsiString.
  P := lua_tolstring(@Self, Index, @Len);
  if P = nil then
    Result := ''
  else
    SetString(Result, PAnsiChar(P), Integer(Len));
end;

function TLuaHelper.ToInteger(Index: Integer): Integer;
begin
  Result := Integer(lua_tointeger(@Self, Index));
end;

function TLuaHelper.ToInt64(Index: Integer): Int64;
begin
  Result := Int64(lua_tointeger(@Self, Index));
end;

function TLuaHelper.ToNumber(Index: Integer): Double;
begin
  Result := lua_tonumber(@Self, Index);
end;

function TLuaHelper.ToString(Index: Integer; const Name: string): string;
begin
  GetField(Index, Name);
  Result := PopString;
end;

function TLuaHelper.ToBoolean(Index: Integer): Boolean;
begin
  Result := lua_toboolean(@Self, Index);
end;

function TLuaHelper.ToInteger(Index: Integer; const Name: string): Integer;
begin
  GetField(Index, Name);
  Result := PopInteger;
end;

function TLuaHelper.IsInteger(Index: Integer): Boolean;
begin
  Result := lua_isinteger(@Self, Index);
end;

function TLuaHelper.IsNil(Index: Integer): Boolean;
begin
  Result := lua_isnil(@Self, Index);
end;

function TLuaHelper.IsNumber(Index: Integer): Boolean;
begin
  Result := lua_isnumber(@Self, Index);
end;

function TLuaHelper.IsString(Index: Integer): Boolean;
begin
  Result := lua_isstring(@Self, Index);
end;

function TLuaHelper.IsTable(Index: Integer): Boolean;
begin
  Result := lua_istable(@Self, Index);
end;

function TLuaHelper.GetType(Index: Integer): Integer;
begin
  Result := lua_type(@Self, Index);
end;

procedure TLuaHelper.PushBoolean(Value: Boolean);
begin
  lua_pushboolean(@Self, Value);
end;

procedure TLuaHelper.PushInteger(Value: lua_Integer);
begin
  lua_pushinteger(@Self, Value);
end;

procedure TLuaHelper.PushNumber(Value: Double);
begin
  lua_pushnumber(@Self, Value);
end;

procedure TLuaHelper.PushNil;
begin
  lua_pushnil(@Self);
end;

procedure TLuaHelper.PushValue(Index: Integer);
begin
  lua_pushvalue(@Self, Index);
end;

procedure TLuaHelper.Pop(Count: Integer);
begin
  lua_pop(@Self, Count);
end;

function TLuaHelper.PopInteger: Integer;
begin
  Result := ToInteger(-1);
  Pop(1);
end;

function TLuaHelper.PopString: string;
begin
  Result := ToString(-1);
  Pop(1);
end;

function TLuaHelper.StackCount: Integer;
begin
  Result := lua_gettop(@Self);
end;

procedure TLuaHelper.SetTop(Index: Integer);
begin
  lua_settop(@Self, Index);
end;

procedure TLuaHelper.Insert(Index: Integer);
begin
  lua_insert(@Self, Index);
end;

procedure TLuaHelper.Replace(Index: Integer);
begin
  lua_replace(@Self, Index);
end;

function TLuaHelper.AbsIndex(Index: Integer): Integer;
begin
  Result := lua_absindex(@Self, Index);
end;

procedure TLuaHelper.PushGlobalTable;
begin
  lua_pushglobaltable(@Self);
end;

procedure TLuaHelper.PushAnsiString(const Value: AnsiString);
begin
  lua_pushlstring(@Self, PAnsiChar(Value), Length(Value));
end;

procedure TLuaHelper.PushString(const Value: string);
var
  S: UTF8String;
begin
  //lua_pushlstring dosn't take empty strings
  if (Value = '') then
    lua_pushstring(@Self, '')
  else
  begin
    S := UTF8String(Value);
    lua_pushlstring(@Self, PUTF8Char(S), Length(S));
  end;
end;

procedure TLuaHelper.PushStringData(Data: Pointer; Len: Integer);
begin
  if (Data = nil) or (Len <= 0) then
    lua_pushstring(@Self, '')
  else
    lua_pushlstring(@Self, PUTF8Char(Data), Len);
end;

function TLuaHelper.ToPointer(Index: Integer): Pointer;
begin
  Result := lua_topointer(@Self, Index);
end;

function TLuaHelper.RawLength(Index: Integer): Integer;
begin
  Result := Integer(lua_rawlen(@Self, Index));
end;

function TLuaHelper.TypeName(Index: Integer): string;
begin
  Result := string(UTF8String(lua_typename(@Self, GetType(Index))));
end;

function TLuaHelper.TypeNameOfType(AType: Integer): string;
begin
  Result := string(UTF8String(lua_typename(@Self, AType)));
end;

procedure TLuaHelper.CreateTable(Narr, Nrec: Integer);
begin
  lua_createtable(@Self, Narr, Nrec);
end;

function TLuaHelper.GetGlobal(const Name: string): Integer;
begin
  Result := lua_getglobal(@Self, PUTF8Char(UTF8String(Name)));
end;

procedure TLuaHelper.SetGlobal(const Name: string);
begin
  lua_setglobal(@Self, PUTF8Char(UTF8String(Name)));
end;

function TLuaHelper.GetTable(Index: Integer): Integer;
begin
  Result := lua_gettable(@Self, Index);
end;

procedure TLuaHelper.SetTable(Index: Integer);
begin
  lua_settable(@Self, Index);
end;

function TLuaHelper.GetMetaTable(Index: Integer): Integer;
begin
  Result := lua_getmetatable(@Self, Index);
end;

function TLuaHelper.RawGet(Index: Integer): Integer;
begin
  Result := lua_rawget(@Self, Index);
end;

procedure TLuaHelper.RawSet(Index: Integer);
begin
  lua_rawset(@Self, Index);
end;

function TLuaHelper.RawGetI(Index, N: Integer): Integer;
begin
  Result := lua_rawgeti(@Self, Index, N);
end;

procedure TLuaHelper.RawSetI(Index, N: Integer);
begin
  lua_rawseti(@Self, Index, N);
end;

function TLuaHelper.RawGetP(Index: Integer; P: Pointer): Integer;
begin
  Result := lua_rawgetp(@Self, Index, P);
end;

procedure TLuaHelper.RawSetP(Index: Integer; P: Pointer);
begin
  lua_rawsetp(@Self, Index, P);
end;

function TLuaHelper.RawEqual(Index1, Index2: Integer): Boolean;
begin
  Result := lua_rawequal(@Self, Index1, Index2);
end;

function TLuaHelper.Next(Index: Integer): Integer;
begin
  Result := lua_next(@Self, Index);
end;

function TLuaHelper.PCall(NArgs, NResults: Integer; ErrFunc: Integer): Integer;
begin
  Result := lua_pcall(@Self, NArgs, NResults, ErrFunc);
end;

function TLuaHelper.ProtectedCall(NArgs, NResults: Integer; ErrFunc: Integer): Boolean;
begin
  Result := PCall(NArgs, NResults, ErrFunc) = LUA_OK;
end;

function TLuaHelper.Run(NArgs, NResults: Integer): Boolean;
begin
  Result := ProtectedCall(NArgs, NResults);
end;

function TLuaHelper.Error(const Msg: string): Integer;
begin
  Result := luaL_error(@Self, PUTF8Char(UTF8String(Msg)));
end;

procedure TLuaHelper.Traceback(const Msg: string; Level: Integer);
begin
  luaL_traceback(@Self, @Self, PUTF8Char(UTF8String(Msg)), Level);
end;

function TLuaHelper.IsFunction(Index: Integer): Boolean;
begin
  Result := lua_isfunction(@Self, Index);
end;

function TLuaHelper.IsBoolean(Index: Integer): Boolean;
begin
  Result := lua_isboolean(@Self, Index);
end;

function TLuaHelper.IsNoneOrNil(Index: Integer): Boolean;
begin
  Result := lua_isnoneornil(@Self, Index);
end;

function TLuaHelper.Ref: Integer;
begin
  Result := luaL_ref(@Self, LUA_REGISTRYINDEX);
end;

procedure TLuaHelper.Unref(Aref: Integer);
begin
  luaL_unref(@Self, LUA_REGISTRYINDEX, Aref);
end;

function TLuaHelper.GetRegistry(const Name: string): Integer;
begin
  Result := lua_getfield(@Self, LUA_REGISTRYINDEX, PUTF8Char(UTF8String(Name)));
end;

procedure TLuaHelper.SetRegistry(const Name: string);
begin
  lua_setfield(@Self, LUA_REGISTRYINDEX, PUTF8Char(UTF8String(Name)));
end;

function TLuaHelper.GetRegistryRef(Aref: Integer): Integer;
begin
  Result := lua_rawgeti(@Self, LUA_REGISTRYINDEX, Aref);
end;

procedure TLuaHelper.SetRegistryRef(Aref: Integer);
begin
  lua_rawseti(@Self, LUA_REGISTRYINDEX, Aref);
end;

function TLuaHelper.GetRegistryPointer(P: Pointer): Integer;
begin
  Result := lua_rawgetp(@Self, LUA_REGISTRYINDEX, P);
end;

procedure TLuaHelper.SetRegistryPointer(P: Pointer);
begin
  lua_rawsetp(@Self, LUA_REGISTRYINDEX, P);
end;

procedure TLuaHelper.SetHook(AFunc: lua_Hook; AMask, ACount: Integer);
begin
  lua_sethook(@Self, AFunc, AMask, ACount);
end;

function TLuaHelper.GetHook: lua_Hook;
begin
  Result := lua_gethook(@Self);
end;

function TLuaHelper.GetHookMask: Integer;
begin
  Result := lua_gethookmask(@Self);
end;

function TLuaHelper.GetHookCount: Integer;
begin
  Result := lua_gethookcount(@Self);
end;

function TLuaHelper.ToStringOf(Index: Integer): string;
var
  P: PUTF8Char;
begin
  P := luaL_tolstring(@Self, Index, nil);
  Result := string(UTF8String(P));
  Pop(1); //luaL_tolstring pushes its conversion onto the stack
end;

procedure TLuaHelper.NewTable;
begin
  lua_newtable(@Self);
end;

function TLuaHelper.GetField(Index: Integer; const Name: string): Integer;
begin
  Result := lua_getfield(@Self, Index, PUTF8Char(UTF8String(Name)));
end;

procedure TLuaHelper.SetField(Index: Integer; const Name: string);
begin
  lua_setfield(@Self, Index, PUTF8Char(UTF8String(Name)));
end;

procedure TLuaHelper.SetMetaTable(Index: Integer);
begin
  lua_setmetatable(@Self, Index);
end;

procedure TLuaHelper.Remove(Index: Integer);
begin
  lua_remove(@Self, Index);
end;

function TLuaHelper.GetStack(Level: Integer; var AInfo: lua_Debug): Boolean;
begin
  Result := lua_getstack(@Self, Level, AInfo) > 0;
end;

function TLuaHelper.GetInfo(const What: string; var AInfo: lua_Debug): Boolean;
begin
  Result := lua_getinfo(@Self, PUTF8Char(UTF8String(What)), AInfo) > 0;
end;

procedure TLuaHelper.Register(const Name: string; LuaFunction: TLuaFunction);
begin
  lua_reg_function(@Self, PUTF8Char(UTF8String(Name)), LuaFunction);
end;

procedure TLuaHelper.Register(const Table: string; AObject: TLuaObject);
begin
  lua_register_table_index(@Self, Table, AObject); //Should be last one for window
end;

procedure TLuaHelper.RegisterTable(Table: string);
begin
  lua_register_table(@Self, Table);
end;

function TLuaHelper.LoadBuffer(const Script, ChunkName: string; out Error: string): Boolean;
var
  S: UTF8String;
begin
  Error := '';
  S := UTF8String(Script);
  Result := luaL_loadbuffer(@Self, PUTF8Char(S), Length(S), PUTF8Char(UTF8String(ChunkName))) = LUA_OK;
  if not Result then
  begin
    if IsString(-1) then
      Error := ToString(-1)
    else
      Error := '(syntax error)';
    Pop(1);
  end;
end;

function TLuaHelper.LoadFile(const FileName: string; out Error: string): Boolean;
begin
  Error := '';
  Result := luaL_loadfile(@Self, PUTF8Char(UTF8String(FileName))) = LUA_OK;
  if not Result then
  begin
    if IsString(-1) then
      Error := ToString(-1)
    else
      Error := '(syntax error)';
    Pop(1);
  end;
end;

function TLuaChunk.Ok: Boolean;
begin
  Result := Ref <> LUA_NOREF;
end;

function TLuaHelper.LoadString(const Script, ChunkName: string): TLuaChunk;
var
  Msg: string;
begin
  Result.Name := ChunkName;
  if LoadBuffer(Script, ChunkName, Msg) then
  begin
    Result.Ref := Ref;
    Result.Error := '';
  end
  else
  begin
    Result.Ref := LUA_NOREF;
    Result.Error := Msg;
  end;
end;

procedure TLuaHelper.UnloadString(var AChunk: TLuaChunk);
begin
  if AChunk.Ref <> LUA_NOREF then
    Unref(AChunk.Ref);
  AChunk.Ref := LUA_NOREF;
  AChunk.Error := '';
end;

function TLuaHelper.Run(Ref: Integer; out Output: string): Boolean;
begin
  GetRegistryRef(Ref); // push compiled chunk
  Result := Run(0, LUA_MULTRET);
  if Result then
    Output := ''
  else
  begin
    if IsString(-1) then
      Output := ToString(-1)
    else
      Output := '(unknown error)';
    Pop(1);
  end;
end;

function TLuaHelper.RunString(Script: string; ChunkName: string; out Output: string): Boolean;
var
  Msg: string;
begin
  Output := '';
  //A fixed chunk name keeps errors as "@tyro_script:LINE: message". The old
  //luaL_loadstring used the whole source as the chunk name, so a string like
  //":12:" inside the script could fool the engine's line-number parser.
  if not LoadBuffer(Script, ChunkName, Output) then
    Exit(False);
  Result := Run(0, LUA_MULTRET);
  if not Result then
  begin
    if IsString(-1) then
      Msg := ToString(-1)
    else
      Msg := '(unknown error)';
    Pop(1);
    //A stack trace answers "who called this?" for errors raised inside
    //timers, tweens and event handlers, where the raw message has no clue.
    Traceback(Msg, 0);
    if IsString(-1) then
      Output := ToString(-1)
    else
      Output := Msg;
    Pop(1);
  end;
end;

function TLuaHelper.RunFile(FileName: string; out Output: string): Boolean;
var
  Error: string;
begin
  Result := False;
  if FileName = '' then
    Exit;
  if not LoadFile(FileName, Error) then
  begin
    Output := Error;
    Exit;
  end;
  Result := Run(0, LUA_MULTRET);
  if Result then
    Output := ''
  else
  begin
    Output := ToString(-1);
    Pop(1);
  end;
end;

function TLuaHelper.FunctionExists(const FunctionName: string): Boolean;
begin
  GetGlobal(FunctionName);
  Result := IsFunction(-1);
  Pop(1);
end;

function TLuaHelper.CallGlobal(const Name: string; AArgs: Integer; out Output: string): Boolean;
begin
  Output := '';
  lua_getglobal(@Self, PUTF8Char(UTF8String(Name))); //[args..., func]
  if not lua_isfunction(@Self, -1) then
  begin
    lua_pop(@Self, 1 + AArgs); //discard the non-function and the caller args
    Exit(True); //absent handler: nothing to call, not an error
  end;
  if AArgs > 0 then
    lua_insert(@Self, -(AArgs + 1)); //[func, args...]
  if lua_pcall(@Self, AArgs, 0, 0) <> LUA_OK then
  begin
    Output := ToString(-1);
    Pop(1);
    Exit(False);
  end;
  Result := True;
end;

procedure TLuaHelper.BeginTable;
begin
  lua_newtable(@Self);
end;

procedure TLuaHelper.EndTableGlobal(Table: string; AObject: TLuaObject);
begin
  lua_setglobal(@Self, PUTF8Char(UTF8String(Table)));
  if AObject <> nil then
    Register(Table, AObject); //Should be last one
end;

end.

