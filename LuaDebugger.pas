unit LuaDebugger;

{
  LuaDebugger - a transport-agnostic DBGp (Xdebug) client for Lua.

  Implements the *debuggee* side of DBGp so any project embedding Lua (via
  miniLua) can be debugged from a DBGp-capable editor (miniEdit). Deliberately
  free of socket / Lua dependencies:

    * Transport is injected through ILuaDbgpTransport (byte-level Read/Write);
      the host supplies the concrete transport (Tyro uses MiniSockets).
    * No Lua API is used. Commands needing a live Lua state (stack_get,
      context_get, property_get/set, property_value, eval, breakpoint matching)
      are stubbed here and filled in by the Lua integration layers
      (see tyro/roadmap/DEBUG.md, subtasks 2-3).

  Wire protocol (matches miniEdit source/lib/dbgpServers.pas):
    * Commands (editor -> debuggee): ONE NULL-terminated text message:
        "<command> -i <txn>" optionally followed by " -- <data>".
      (TdbgpAction.SendCommand: WriteString(cmd + ' -i ' + id + [' -- ' + data] + #0).)
    * Messages (debuggee -> editor): the editor reads a *pair* of
      NULL-terminated chunks and parses the SECOND as XML (ReadRespond does two
      ReadUntil(#0) calls, gating the first on "matched and non-empty"). So
      every message is emitted as:
        "<?xml ...?>" #0  <root-element> #0
      The first chunk is a gate the editor discards. A single-chunk write would
      make the editor block on its second read and then parse garbage.

  Hand-built XML only: no fcl-xml / minilib dependency, so the unit stays lean.
}

{$ifdef FPC}
{$mode Delphi}{$H+}
{$endif}

interface

uses
  SysUtils, Classes;

const
  DBGpProtocolVersion = '1.0';
  DBGpNamespace       = 'urn:debugger_protocol_v1';

type

  { Injected byte-level transport. Implemented by the host (Tyro uses a
    MiniSockets adapter; tests use an in-memory pipe). }

  ILuaDbgpTransport = interface
    ['{7C1A6B42-1E5A-4A6A-9C3D-5B0E2F7A8101}']
    function Connect(const AHost: string; APort: Integer): Boolean;
    function Read(var ABuffer; ACount: Integer): Integer;
    function Write(const ABuffer; ACount: Integer): Integer;
    function Close: Boolean;
    function IsConnected: Boolean;
  end;

  TLuaDbgpState = (dsDisconnected, dsConnected, dsRunning, dsStopped, dsDetached);
  TLuaDbgpStepKind = (skNone, skInto, skOver, skOut);

  TLuaDbgpBreakpoint = record
    Id: Integer;
    FileName: string;
    Line: Integer;
    TypeName: string;
    Enabled: Boolean;
    HitCount: Integer;
  end;

  { One parsed editor command. }
  TLuaDbgpCommand = class
  public
    Name: string;
    TransactionId: Integer;
    HasData: Boolean;
    Data: string;        { raw payload after " -- " (eval, etc.) }
    Options: TStringList; { "name=value" pairs, option name without leading '-' }
    constructor Create;
    destructor Destroy; override;
    function GetOption(const AName: string; out AValue: string): Boolean;
  end;

  TLuaDbgpNotifyEvent = procedure(ASender: TObject; const ACommand: TLuaDbgpCommand) of object;

  { DBGp client / debuggee. }

  TLuaDebugger = class
  private
    FTransport: ILuaDbgpTransport;
    FState: TLuaDbgpState;
    FStepKind: TLuaDbgpStepKind;
    FRecvBuf: string;          { bytes received, not yet consumed }
    FRecvPos: Integer;
    FBreakpoints: array of TLuaDbgpBreakpoint;
    FNextBreakpointId: Integer;
    FMaxDepth: Integer;
    FMaxChildren: Integer;
    FShowHidden: Boolean;
    FMaxData: Integer;
    FFileUri: string;
    FEngineVersion: string;
    FAppId: string;
    FIdeKey: string;
    FOnCommand: TLuaDbgpNotifyEvent;

    function ReadChunk(out AChunk: string): Boolean;
    procedure WriteChunk(const AText: string);
    procedure WriteMessage(const AXml: string);
    procedure FreeCommand(var ACommand: TLuaDbgpCommand);
    function FindBreakpoint(AId: Integer): Integer;
    function BuildStackXml(const AFile, AFilename: string; ALevel, AFrameno: Integer;
      AWhere: string): string;
  public
    constructor Create(ATransport: ILuaDbgpTransport);
    destructor Destroy; override;

    function ConnectAndInit(const AHost: string; APort: Integer;
      const AFileName: string): Boolean;
    { Read + dispatch one command. Returns False when the session is over
      (detached or transport closed). }
    function ProcessNextCommand: Boolean;
    { Loop ProcessNextCommand until the session ends. }
    procedure Run;

    property State: TLuaDbgpState read FState;
    property StepKind: TLuaDbgpStepKind read FStepKind;
    property OnCommand: TLuaDbgpNotifyEvent read FOnCommand write FOnCommand;
    { Feature knobs the host reads back when building its var limits. }
    property MaxDepth: Integer read FMaxDepth;
    property MaxChildren: Integer read FMaxChildren;
    property MaxData: Integer read FMaxData;
    property ShowHidden: Boolean read FShowHidden;
    { Command readers/senders the host pause handler reuses. }
    function ReadCommand(out ACommand: TLuaDbgpCommand): Boolean;
    procedure SendResponse(const ACommandName, ATransactionId: string;
      const AStatus, AExtraAttrs, AInner: string);
    procedure SendComplete(const ACommandName, ATransactionId: string);
    { Announces a stop to the editor (a notification, not a response). The hook
      calls the host's pause handler on every stop; the host sends this once so
      the editor learns execution halted and can issue stack_get/step/etc. }
    procedure SendStop(const AReason: string; AFilename: string;
      ALine: Integer);
    { Sends an unsolicited DBGp <message> packet (xdebug's log channel) so the
      editor can show debug output in its message list. The host calls this from
      a running script (e.g. tyro's debug.log). It is a notification, not a
      response: it carries no transaction_id and does not resume the script.
      No-op when not connected. }
    procedure SendMessage(const AText: string);
    { Answers a breakpoint_set with the id the host assigned. }
    procedure SendBreakpointId(const ACmd: TLuaDbgpCommand; AId: Integer);
    { Handlers the host pause handler drives for the commands it owns. }
    procedure HandleFeatureGet(const ACmd: TLuaDbgpCommand);
    procedure HandleFeatureSet(const ACmd: TLuaDbgpCommand);
    procedure HandleBreakpointSet(const ACmd: TLuaDbgpCommand);
    procedure HandleBreakpointGet(const ACmd: TLuaDbgpCommand);
    procedure HandleBreakpointRemove(const ACmd: TLuaDbgpCommand);
    procedure HandleRun(const ACmd: TLuaDbgpCommand);
    procedure HandleStep(const ACmd: TLuaDbgpCommand; AKind: TLuaDbgpStepKind);
    procedure HandleStop(const ACmd: TLuaDbgpCommand);
    procedure HandleDetach(const ACmd: TLuaDbgpCommand);
    procedure HandleUnknown(const ACmd: TLuaDbgpCommand);
    function BreakpointCount: Integer;
  end;

{ minimal URI helpers (no fcl-xml / fcl-web dependency) }

function LuaDbgpUriEncode(const S: string; const AKeep: TSysCharSet =
  ['A'..'Z','a'..'z','0'..'9','-','_','.','~','/',':','@','$',',',';','=','+','&','?']): string;
function LuaDbgpUriDecode(const S: string): string;
{ Convert a file URI (file:///...) to a local path: drop the scheme and
  percent-decode. Editors send breakpoint -f as such a URI (miniEdit
  FileNameToURI). A string that is not a file URI is returned unchanged. }
function LuaDbgpUriToPath(const URI: string): string;
function LuaDbgpXmlEscape(const S: string): string;

implementation

function Lc(const S: string): string;
var
  I: Integer;
begin
  SetLength(Result, Length(S));
  for I := 1 to Length(S) do
    if (S[I] >= 'A') and (S[I] <= 'Z') then
      Result[I] := Chr(Ord(S[I]) + 32)
    else
      Result[I] := S[I];
end;

{ ------------------------------------------------------------------ URI/XML }

function LuaDbgpUriEncode(const S: string; const AKeep: TSysCharSet =
  ['A'..'Z','a'..'z','0'..'9','-','_','.','~','/',':','@','$',',',';','=','+','&','?']): string;
var
  I: Integer;
  B: Byte;
  Hex: string;
begin
  Result := '';
  I := 1;
  while I <= Length(S) do
  begin
    B := Ord(S[I]);
    if B < 128 then
    begin
      if Chr(B) in AKeep then
        Result := Result + S[I]
      else
      begin
        Hex := IntToHex(B, 2);
        Result := Result + '%' + UpperCase(Hex);
      end;
      Inc(I);
    end
    else if B < $E0 then
    begin
      { 2-byte UTF-8 sequence }
      Result := Result + '%' + IntToHex(B, 2);
      if I + 1 <= Length(S) then
        Result := Result + '%' + IntToHex(Ord(S[I+1]), 2);
      Inc(I, 2);
    end
    else
    begin
      { 3-byte UTF-8 sequence }
      Result := Result + '%' + IntToHex(B, 2);
      if I + 1 <= Length(S) then
        Result := Result + '%' + IntToHex(Ord(S[I+1]), 2);
      if I + 2 <= Length(S) then
        Result := Result + '%' + IntToHex(Ord(S[I+2]), 2);
      Inc(I, 3);
    end;
  end;
end;

function LuaDbgpUriDecode(const S: string): string;
var
  I: Integer;
  B: Byte;
  HexCh: Char;
  function HexVal(C: Char): Integer;
  begin
    if C in ['0'..'9'] then Result := Ord(C) - Ord('0')
    else if UpCase(C) in ['A'..'F'] then Result := Ord(UpCase(C)) - Ord('A') + 10
    else Result := 0;
  end;
begin
  Result := '';
  I := 1;
  while I <= Length(S) do
  begin
    if (S[I] = '%') and (I + 2 <= Length(S)) then
    begin
      HexCh := S[I+1];
      B := HexVal(HexCh) * 16;
      HexCh := S[I+2];
      B := B + HexVal(HexCh);
      Result := Result + Chr(B);
      Inc(I, 3);
    end
    else if S[I] = '+' then
    begin
      Result := Result + ' ';
      Inc(I);
    end
    else
    begin
      Result := Result + S[I];
      Inc(I);
    end;
  end;
end;

function LuaDbgpUriToPath(const URI: string): string;
begin
  if Copy(URI, 1, 8) = 'file:///' then
    Result := LuaDbgpUriDecode(Copy(URI, 9, MaxInt))
  else if Copy(URI, 1, 7) = 'file://' then
    Result := LuaDbgpUriDecode(Copy(URI, 8, MaxInt))
  else if Copy(URI, 1, 5) = 'file:' then
    Result := LuaDbgpUriDecode(Copy(URI, 6, MaxInt))
  else
    Result := URI;
end;

function LuaDbgpXmlEscape(const S: string): string;
var
  I: Integer;
begin
  Result := '';
  for I := 1 to Length(S) do
    case S[I] of
      '&': Result := Result + '&amp;';
      '<': Result := Result + '&lt;';
      '>': Result := Result + '&gt;';
      '"': Result := Result + '&quot;';
      #13: { skip };
      #10: Result := Result + '&#10;';
      #9:  Result := Result + '&#9;';
    else
      Result := Result + S[I];
    end;
end;

{ ----------------------------------------------------------- TLuaDbgpCommand }

constructor TLuaDbgpCommand.Create;
begin
  inherited Create;
  TransactionId := -1;
  HasData := False;
  Options := TStringList.Create;
end;

destructor TLuaDbgpCommand.Destroy;
begin
  Options.Free;
  inherited Destroy;
end;

function TLuaDbgpCommand.GetOption(const AName: string; out AValue: string): Boolean;
var
  I: Integer;
begin
  Result := False;
  AValue := '';
  if Options = nil then Exit;
  for I := 0 to Options.Count - 1 do
    if Copy(Options[I], 1, Length(AName) + 1) = AName + '=' then
    begin
      AValue := Copy(Options[I], Length(AName) + 2, MaxInt);
      Exit(True);
    end;
end;

{ ------------------------------------------------------------ TLuaDebugger }

constructor TLuaDebugger.Create(ATransport: ILuaDbgpTransport);
begin
  inherited Create;
  FTransport := ATransport;
  FState := dsDisconnected;
  FRecvPos := 1;
  FNextBreakpointId := 1;
  FMaxDepth := 64;         { DBGp recommended default }
  FMaxChildren := 128;
  FShowHidden := False;
  FMaxData := 0;           { 0 = unlimited }
  FEngineVersion := 'Tyro/1.0';
  FAppId := 'tyro';
end;

destructor TLuaDebugger.Destroy;
begin
  if FTransport <> nil then
    FTransport.Close;
  inherited Destroy;
end;

{ ---- low-level framing ---- }

function TLuaDebugger.ReadChunk(out AChunk: string): Boolean;
{ Extract one NULL-terminated chunk from the receive buffer, filling the
  buffer from the transport as needed. Returns False on disconnect/EOF. }
var
  NulPos: Integer;
  Buf: array[0..1023] of Byte;
  Got: Integer;
begin
  Result := False;
  AChunk := '';
  while True do
  begin
    NulPos := Pos(#0, Copy(FRecvBuf, FRecvPos, MaxInt));
    if NulPos > 0 then
    begin
      AChunk := Copy(FRecvBuf, FRecvPos, NulPos - 1);
      FRecvPos := FRecvPos + NulPos;
      Exit(True);
    end;
    if FRecvPos > 4096 then
    begin
      Delete(FRecvBuf, 1, FRecvPos - 1);
      FRecvPos := 1;
    end;
    if (FTransport = nil) or (not FTransport.IsConnected) then Exit(False);
    Got := FTransport.Read(Buf, SizeOf(Buf));
    if Got <= 0 then Exit(False);
    { Append the Got bytes read into Buf to the receive buffer. FRecvBuf is a
      managed string, so its character data starts at PAnsiChar(FRecvBuf)
      (= FRecvBuf[1]); NativeUInt(FRecvBuf) would point at the string header,
      not the data. SetLength first, then Move into the tail. }
    SetLength(FRecvBuf, Length(FRecvBuf) + Got);
    { PAnsiChar(FRecvBuf) points at FRecvBuf[1], so the 0-based pointer offset
      for the 1-based index Length-Got+1 is Length-Got. }
    Move(Buf, PAnsiChar(FRecvBuf)[Length(FRecvBuf) - Got], Got);
  end;
end;

procedure TLuaDebugger.WriteChunk(const AText: string);
begin
  if (FTransport = nil) or (not FTransport.IsConnected) then Exit;
  if AText <> '' then
    FTransport.Write(PByte(@AText[1])^, Length(AText));
  FTransport.Write(#0#$0[1], 1);
end;

procedure TLuaDebugger.WriteMessage(const AXml: string);
begin
  { miniEdit reads a pair of NULL-terminated chunks and parses the second:
    chunk 1 = non-empty gate (XML declaration), chunk 2 = the element. }
  WriteChunk('<?xml version="1.0" encoding="iso-8859-1"?>');
  WriteChunk(AXml);
end;

procedure TLuaDebugger.SendMessage(const AText: string);
begin
  { Unsolicited <message> packet (xdebug log channel). Same two-chunk framing as
    every other packet, so the editor's ReadRespond consumes it like a response
    but dispatches on the <message> root instead of <response>. }
  if (FTransport = nil) or (not FTransport.IsConnected) then
    Exit;
  WriteMessage('<message xmlns="' + DBGpNamespace + '">' +
    LuaDbgpXmlEscape(AText) + '</message>');
end;

procedure TLuaDebugger.SendResponse(const ACommandName, ATransactionId: string;
  const AStatus, AExtraAttrs, AInner: string);
var
  S: string;
begin
  S := '<response command="' + LuaDbgpXmlEscape(ACommandName) +
       '" transaction_id="' + LuaDbgpXmlEscape(ATransactionId) + '"';
  if AStatus <> '' then
    S := S + ' status="' + LuaDbgpXmlEscape(AStatus) + '"';
  if AExtraAttrs <> '' then
    S := S + ' ' + AExtraAttrs;
  S := S + '>';
  if AInner <> '' then
    S := S + AInner + '</response>'
  else
    S := S + '/>';
  WriteMessage(S);
end;

procedure TLuaDebugger.SendComplete(const ACommandName, ATransactionId: string);
begin
  SendResponse(ACommandName, ATransactionId, '', '', '');
end;

procedure TLuaDebugger.SendBreakpointId(const ACmd: TLuaDbgpCommand; AId: Integer);
begin
  SendResponse(ACmd.Name, IntToStr(ACmd.TransactionId), '',
    'id="' + IntToStr(AId) + '"', '');
end;

procedure TLuaDebugger.SendStop(const AReason: string; AFilename: string;
  ALine: Integer);
{ DBGp stop notification: same two-chunk framing as a response, root <stop>.
  The editor reads it as a notification (no transaction_id) and then drives the
  stopped script with stack_get / step / run / detach. }
var
  S: string;
begin
  S := '<stop xmlns="' + DBGpNamespace + '" reason="' + LuaDbgpXmlEscape(AReason) + '"';
  if AFilename <> '' then
    S := S + ' filename="' + LuaDbgpXmlEscape(AFilename) + '"';
  if ALine > 0 then
    S := S + ' lineno="' + IntToStr(ALine) + '"';
  S := S + '/>';
  WriteMessage(S);
end;

{ ---- command reading / parsing ---- }

function TLuaDebugger.ReadCommand(out ACommand: TLuaDbgpCommand): Boolean;
var
  Msg: string;
  I, Sep: Integer;
  InQuote: Boolean;
  OptPart: string;
  Tokens: TStringList;
  Tok: string;
  Name, Value: string;
begin
  Result := False;
  ACommand := TLuaDbgpCommand.Create;
  try
    if not ReadChunk(Msg) then
      Exit(False);
    Msg := Trim(Msg);
    if Msg = '' then
      Exit(False);

    { find the " -- " data separator outside double quotes }
    Sep := -1;
    InQuote := False;
    for I := 1 to Length(Msg) do
    begin
      if Msg[I] = '"' then
        InQuote := Not InQuote
      else if (not InQuote) and (I + 3 <= Length(Msg)) then
        if (Msg[I] = ' ') and (Msg[I+1] = '-') and (Msg[I+2] = '-') and (Msg[I+3] = ' ') then
        begin
          Sep := I;
          Break;
        end;
    end;
    if Sep > 0 then
    begin
      OptPart := Copy(Msg, 1, Sep - 1);
      ACommand.Data := Copy(Msg, Sep + 4, MaxInt);
      ACommand.HasData := True;
    end
    else
      OptPart := Msg;

    { tokenize, honoring double quotes }
    Tokens := TStringList.Create;
    try
      Tok := '';
      InQuote := False;
      for I := 1 to Length(OptPart) do
        if OptPart[I] = '"' then
          InQuote := Not InQuote
        else if (OptPart[I] = ' ') and (not InQuote) then
        begin
          if Tok <> '' then Tokens.Add(Tok);
          Tok := '';
        end
        else
          Tok := Tok + OptPart[I];
      if Tok <> '' then Tokens.Add(Tok);

      if Tokens.Count = 0 then Exit(False);
      ACommand.Name := Tokens[0];
      I := 1;
      while I <= Tokens.Count - 1 do
      begin
        if (Tokens[I] <> '') and (Tokens[I][1] = '-') and (Length(Tokens[I]) > 1) then
        begin
          Name := Copy(Tokens[I], 2, MaxInt);
          if I + 1 <= Tokens.Count - 1 then
          begin
            Value := Tokens[I + 1];
            Inc(I);
          end
          else
            Value := '';
          if SameText(Name, 'i') then
            ACommand.TransactionId := StrToIntDef(Value, -1)
          else
            ACommand.Options.Add(Lc(Name) + '=' + Value);
        end;
        Inc(I);
      end;
    finally
      Tokens.Free;
    end;
    Result := True;
  finally
    if not Result then
      ACommand.Free;
  end;
end;

procedure TLuaDebugger.FreeCommand(var ACommand: TLuaDbgpCommand);
begin
  ACommand.Free;
  ACommand := nil;
end;

{ ---- breakpoints ---- }

function TLuaDebugger.FindBreakpoint(AId: Integer): Integer;
var
  I: Integer;
begin
  Result := -1;
  for I := 0 to High(FBreakpoints) do
    if FBreakpoints[I].Id = AId then Exit(I);
end;

procedure TLuaDebugger.HandleBreakpointSet(const ACmd: TLuaDbgpCommand);
var
  SFile, SLine, SType, SSkip: string;
  Bp: TLuaDbgpBreakpoint;
begin
  ACmd.GetOption('t', SType);
  ACmd.GetOption('n', SLine);
  ACmd.GetOption('f', SFile);
  ACmd.GetOption('s', SSkip);
  if (SType = '') or (SLine = '') then
  begin
    SendResponse(ACmd.Name, IntToStr(ACmd.TransactionId), 'error', '', '');
    Exit;
  end;

  if (SFile <> '') and (CompareText(Copy(SFile, 1, 5), 'file:') = 0) then
    SFile := LuaDbgpUriDecode(Copy(SFile, 6, MaxInt));

  Bp.Id := FNextBreakpointId;
  Inc(FNextBreakpointId);
  Bp.FileName := SFile;
  Bp.Line := StrToIntDef(SLine, 0);
  Bp.TypeName := SType;
  Bp.Enabled := not SameText(SSkip, '1');
  Bp.HitCount := 0;

  SetLength(FBreakpoints, Length(FBreakpoints) + 1);
  FBreakpoints[High(FBreakpoints)] := Bp;

  { miniEdit requires the id attribute on breakpoint_set responses }
  SendResponse(ACmd.Name, IntToStr(ACmd.TransactionId), 'ok',
    'id="' + IntToStr(Bp.Id) + '"', '');
end;

procedure TLuaDebugger.HandleBreakpointGet(const ACmd: TLuaDbgpCommand);
var
  SId: string;
  Idx: Integer;
begin
  if not ACmd.GetOption('d', SId) then
  begin
    SendResponse(ACmd.Name, IntToStr(ACmd.TransactionId), 'error', '', '');
    Exit;
  end;
  Idx := FindBreakpoint(StrToIntDef(SId, -1));
  if Idx < 0 then
  begin
    SendResponse(ACmd.Name, IntToStr(ACmd.TransactionId), 'does not exist', '', '');
    Exit;
  end;
  { TODO subtask 2: emit real breakpoint XML (type/lineno/state) }
  SendResponse(ACmd.Name, IntToStr(ACmd.TransactionId), '',
    'id="' + IntToStr(FBreakpoints[Idx].Id) + '"', '');
end;

procedure TLuaDebugger.HandleBreakpointRemove(const ACmd: TLuaDbgpCommand);
var
  SId: string;
  Idx: Integer;
begin
  if not ACmd.GetOption('d', SId) then
  begin
    SendResponse(ACmd.Name, IntToStr(ACmd.TransactionId), 'error', '', '');
    Exit;
  end;
  Idx := FindBreakpoint(StrToIntDef(SId, -1));
  if Idx >= 0 then
  begin
    Delete(FBreakpoints, Idx, 1);
    SendComplete(ACmd.Name, IntToStr(ACmd.TransactionId));
  end
  else
    SendResponse(ACmd.Name, IntToStr(ACmd.TransactionId), 'does not exist', '', '');
end;

{ ---- features ---- }

procedure TLuaDebugger.HandleFeatureGet(const ACmd: TLuaDbgpCommand);
var
  SName: string;
  Val: string;
begin
  ACmd.GetOption('n', SName);
  Val := '0';
  if SameText(SName, 'show_hidden') then
    Val := BoolToStr(FShowHidden, True)
  else if SameText(SName, 'max_children') then
    Val := IntToStr(FMaxChildren)
  else if SameText(SName, 'max_data') then
    Val := IntToStr(FMaxData)
  else if SameText(SName, 'max_depth') then
    Val := IntToStr(FMaxDepth);
  SendResponse(ACmd.Name, IntToStr(ACmd.TransactionId), '',
    'property name="' + LuaDbgpXmlEscape(Lc(SName)) + '" value="' + Val + '"', '');
end;

procedure TLuaDebugger.HandleFeatureSet(const ACmd: TLuaDbgpCommand);
var
  SName, SValue: string;
begin
  ACmd.GetOption('n', SName);
  ACmd.GetOption('v', SValue);
  if SameText(SName, 'show_hidden') then
    FShowHidden := SameText(SValue, '1') or SameText(SValue, 'true')
  else if SameText(SName, 'max_children') then
    FMaxChildren := StrToIntDef(SValue, FMaxChildren)
  else if SameText(SName, 'max_data') then
    FMaxData := StrToIntDef(SValue, FMaxData)
  else if SameText(SName, 'max_depth') then
    FMaxDepth := StrToIntDef(SValue, FMaxDepth);
  SendComplete(ACmd.Name, IntToStr(ACmd.TransactionId));
end;

{ ---- run / step / stop / detach ---- }

procedure TLuaDebugger.HandleRun(const ACmd: TLuaDbgpCommand);
begin
  FStepKind := skNone;
  FState := dsRunning;
  SendComplete(ACmd.Name, IntToStr(ACmd.TransactionId));
end;

procedure TLuaDebugger.HandleStep(const ACmd: TLuaDbgpCommand; AKind: TLuaDbgpStepKind);
begin
  FStepKind := AKind;
  FState := dsRunning;
  SendComplete(ACmd.Name, IntToStr(ACmd.TransactionId));
end;

procedure TLuaDebugger.HandleStop(const ACmd: TLuaDbgpCommand);
begin
  FState := dsStopped;
  FStepKind := skNone;
  SendResponse(ACmd.Name, IntToStr(ACmd.TransactionId), 'stopping', '', '');
end;

procedure TLuaDebugger.HandleDetach(const ACmd: TLuaDbgpCommand);
begin
  FState := dsDetached;
  SendResponse(ACmd.Name, IntToStr(ACmd.TransactionId), 'stopping', '', '');
end;

procedure TLuaDebugger.HandleUnknown(const ACmd: TLuaDbgpCommand);
begin
  { TODO subtasks 2-3: stack_get / context_get / property_get / property_set /
    property_value / eval are implemented by the Lua integration layer. }
  SendResponse(ACmd.Name, IntToStr(ACmd.TransactionId), 'error', '', '');
end;

function TLuaDebugger.BuildStackXml(const AFile, AFilename: string; ALevel, AFrameno: Integer;
  AWhere: string): string;
begin
  Result := '<stack><frame filename="' + LuaDbgpXmlEscape(AFilename) +
    '" lineno="0" cs="0" type="file" classname="" function="" ' +
    'where="' + AWhere + '"/></stack>';
end;

{ ---- public ---- }

function TLuaDebugger.ConnectAndInit(const AHost: string; APort: Integer;
  const AFileName: string): Boolean;
var
  S: string;
begin
  Result := False;
  if (FTransport = nil) or (not FTransport.Connect(AHost, APort)) then Exit;
  FState := dsConnected;
  FFileUri := 'file:///' + LuaDbgpUriEncode(StringReplace(AFileName, '\', '/', [rfReplaceAll]));
  if FIdeKey = '' then FIdeKey := 'tyro';

  { init packet: gate chunk + init element, each NULL-terminated }
  S := '<init xmlns="' + DBGpNamespace + '" fileuri="' + LuaDbgpXmlEscape(FFileUri) +
       '" language="Lua" appid="' + LuaDbgpXmlEscape(FAppId) +
       '" idekey="' + LuaDbgpXmlEscape(FIdeKey) +
       '" engine_version="' + LuaDbgpXmlEscape(FEngineVersion) + '"/>';
  WriteMessage(S);
  Result := True;
end;

function TLuaDebugger.ProcessNextCommand: Boolean;
var
  Cmd: TLuaDbgpCommand;
begin
  Result := True;
  if not ReadCommand(Cmd) then
  begin
    if FState <> dsDetached then FState := dsDisconnected;
    Exit(False);
  end;
  try
    if Assigned(FOnCommand) then FOnCommand(Self, Cmd);
    if SameText(Cmd.Name, 'feature_get') then HandleFeatureGet(Cmd)
    else if SameText(Cmd.Name, 'feature_set') then HandleFeatureSet(Cmd)
    else if SameText(Cmd.Name, 'breakpoint_set') then HandleBreakpointSet(Cmd)
    else if SameText(Cmd.Name, 'breakpoint_get') then HandleBreakpointGet(Cmd)
    else if SameText(Cmd.Name, 'breakpoint_remove') then HandleBreakpointRemove(Cmd)
    else if SameText(Cmd.Name, 'run') then HandleRun(Cmd)
    else if SameText(Cmd.Name, 'step_into') then HandleStep(Cmd, skInto)
    else if SameText(Cmd.Name, 'step_over') then HandleStep(Cmd, skOver)
    else if SameText(Cmd.Name, 'step_out') then HandleStep(Cmd, skOut)
    else if SameText(Cmd.Name, 'stop') then HandleStop(Cmd)
    else if SameText(Cmd.Name, 'detach') then HandleDetach(Cmd)
    else HandleUnknown(Cmd);
  finally
    FreeCommand(Cmd);
  end;
  Result := (FState <> dsDetached);
end;

procedure TLuaDebugger.Run;
begin
  while ProcessNextCommand do
    ;
end;

function TLuaDebugger.BreakpointCount: Integer;
begin
  Result := Length(FBreakpoints);
end;

end.