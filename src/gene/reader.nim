## Lexer & core parser for Gene (design §2.2)
import std/[base64, strutils, unicode, tables, parseutils]
import ./types

type
  ReadContextFrame* = object
    ## A delimited form that was open when a read error occurred. Frames are
    ## ordered outermost to innermost, so consumers can render or inspect the
    ## complete nesting without parsing the error message.
    sourceName*: string
    opener*, expectedCloser*: string
    line*, col*: int

  TokenKind* = enum
    tkEof,
    tkLParen, tkRParen,      # ( )
    tkLBracket, tkRBracket,  # [ ]
    tkLBrace, tkRBrace,      # { }
    tkHashMapStart,             # {{
    tkHashLParen,            # #(
    tkHashLBracket,          # #[
    tkHashLBrace,            # #{
    tkRef, tkDeref,          # #Ref #Deref
    tkWrap,                 # #@ head argument -> (head argument)
    tkCaret, tkCaretCaret, tkCaretBang,   # ^ ^^ ^!
    tkAt, tkAtAt, tkAtBang,  # @ @@ @!
    tkTilde,                 # removed spaced ~ surface; the parser rejects it
    tkArrow,                 # -> value-pipeline delimiter
    tkFatArrow,              # => per-item value-pipeline delimiter
    tkDotDotDot,             # ...
    tkString, tkBytes, tkRegex, tkInt, tkFloat, tkDate, tkTime, tkDateTime,
    tkSymbol, tkChar,
    tkComma, tkColon, tkEqual, tkSemi, tkSlash, tkPercent,
    tkBacktick, tkDollar, tkGeneMember, tkUnderscore,
    tkLineComment, tkBlockComment

  Token* = object
    kind*: TokenKind
    interpId: int32
    lexeme*: string
    flags*: string
    line*, col*: int

  InterpPartKind = enum
    ipText, ipExpr

  InterpPart = object
    kind: InterpPartKind
    text: string
    line, col: int

  SpannedToken* = object
    kind*: TokenKind
    lexeme*: string
    flags*: string
    line*, col*: int
    startByte*, endByte*: int

  ReadOptions* = object
    maxDepth*: int              # 0 means unlimited
    rejectDuplicateProps*: bool

  WrapSyntax* = object
    ## Authored operands before ordinary node normalization. Tooling-only
    ## provenance: the runtime form is just the corresponding ordinary node.
    head*, argument*: Value
    expanded*: Value # keeps occurrence identity alive even in a discarded datum

  ReadContextEntry = object
    kind: TokenKind
    line, col: int

  ReadContextStack = object
    ## Keep the common shallow case inline: successful reads should not
    ## allocate merely to support diagnostics produced only on failure.
    inline: array[16, ReadContextEntry]
    overflow: seq[ReadContextEntry]
    depth: int

  Reader* = object
    src*: string
    sourceName*: string
    options*: ReadOptions
    pos*: int
    line*, col*: int
    tokens: seq[Token]
    tokIdx: int
    parseDepth: int
    context: ReadContextStack
    locs: Table[uint64, SourceLoc]
    wraps: Table[uint64, WrapSyntax]
    captureTrivia: bool
    spannedTokens: seq[SpannedToken]
    spanStart: int               # start of the token being scanned by tooling
    pendingInterpolation: bool
    interpLexDepth: int
    interpParts: seq[seq[InterpPart]]
    readChunk: proc(): string {.closure.} # empty string signals EOF
    inputEnded: bool
    discardedBytes, recordStart, maxRecordBytes: int

  ReadError* = object of CatchableError
    sourceName*: string
    line*, col*: int
    contextFrames*: seq[ReadContextFrame]
  ReadIncompleteError* = object of ReadError

  SourceUnit* = object
    sourceName*: string
    ## The text the forms were read from. Kept so a consumer that must
    ## reproduce a *slice* of the original — an embedded block's own source,
    ## for a client-only source map — can take the exact characters the author
    ## wrote instead of re-printing the tree and losing every column.
    source*: string
    forms*: seq[Value]
    formLocs*: seq[SourceLoc]
    locs*: Table[uint64, SourceLoc]
    wraps*: Table[uint64, WrapSyntax]

proc sourceLoc(tok: Token, sourceName: string): SourceLoc =
  SourceLoc(sourceName: sourceName, line: tok.line, col: tok.col)

proc snapshot(stack: ReadContextStack,
              sourceName: string): seq[ReadContextFrame] =
  result = newSeq[ReadContextFrame](stack.depth)
  let inlineCount = min(stack.depth, stack.inline.len)
  for i in 0 ..< stack.depth:
    let entry =
      if i < inlineCount: stack.inline[i]
      else: stack.overflow[i - stack.inline.len]
    let delimiters =
      case entry.kind
      of tkLParen: ("(", ")")
      of tkLBracket: ("[", "]")
      of tkLBrace: ("{", "}")
      of tkHashMapStart: ("{{", "}}")
      of tkHashLParen: ("#(", ")")
      of tkHashLBracket: ("#[", "]")
      of tkHashLBrace: ("#{", "}")
      else: ("?", "?")
    result[i] = ReadContextFrame(
      sourceName: sourceName,
      opener: delimiters[0], expectedCloser: delimiters[1],
      line: entry.line, col: entry.col)

proc frameLocation(frame: ReadContextFrame): string =
  let location = $frame.line & ":" & $frame.col
  if frame.sourceName.len > 0:
    frame.sourceName & ":" & location
  else:
    location

proc withReadContext(message: string,
                     frames: openArray[ReadContextFrame]): string =
  result = message
  if frames.len == 0:
    return
  for i in countdown(frames.high, 0):
    let frame = frames[i]
    result.add "\n  while reading '" & frame.opener & "' opened at " &
               frame.frameLocation & "; expected '" & frame.expectedCloser & "'"

proc raiseReadErrorAt(sourceName: string, line, col: int,
                      message: string,
                      contextFrames: openArray[ReadContextFrame] = []) {.noReturn.} =
  var e: ref ReadError
  new(e)
  e.msg = message.withReadContext(contextFrames)
  e.sourceName = sourceName
  e.line = line
  e.col = col
  e.contextFrames = @contextFrames
  raise e

proc raiseReadIncompleteAt(sourceName: string, line, col: int,
                           message: string,
                           contextFrames: openArray[ReadContextFrame] = []) {.noReturn.} =
  var e: ref ReadIncompleteError
  new(e)
  e.msg = message.withReadContext(contextFrames)
  e.sourceName = sourceName
  e.line = line
  e.col = col
  e.contextFrames = @contextFrames
  raise e

proc raiseReadError(r: Reader, message: string) {.noReturn.} =
  raiseReadErrorAt(r.sourceName, r.line, r.col, message,
                   r.context.snapshot(r.sourceName))

proc raiseReadErrorAt(r: Reader, tok: Token, message: string) {.noReturn.} =
  raiseReadErrorAt(r.sourceName, tok.line, tok.col, message,
                   r.context.snapshot(r.sourceName))

proc raiseReadIncomplete(r: Reader, message: string) {.noReturn.} =
  raiseReadIncompleteAt(r.sourceName, r.line, r.col, message,
                        r.context.snapshot(r.sourceName))

proc isIntLexeme(lexeme: string): bool =
  if lexeme.len == 0:
    return false
  var i = 0
  if lexeme[0] == '-':
    if lexeme.len == 1:
      return false
    i = 1
  while i < lexeme.len:
    if lexeme[i] < '0' or lexeme[i] > '9':
      return false
    inc i
  true

proc initReader(src: string, sourceName = "",
                options: ReadOptions = ReadOptions(),
                captureTrivia = false): Reader =
  Reader(src: src, sourceName: sourceName, options: options, line: 1, col: 1,
         tokens: newSeqOfCap[Token](min(src.len + 1, 4096)),
         locs: initTable[uint64, SourceLoc](), captureTrivia: captureTrivia)

const
  streamReadMaxDepth* = 512
  streamReadMaxBytes* = 16 * 1024 * 1024

proc initStreamReader*(sourceName: string, options: ReadOptions,
                       maxRecordBytes: int): Reader =
  result = initReader("", sourceName, options)
  result.maxRecordBytes = maxRecordBytes

proc refillTo(r: var Reader, index: int): bool =
  while index >= r.src.len and not r.inputEnded:
    let input = r.readChunk()
    if input.len == 0:
      r.inputEnded = true
    else:
      r.src.add input
  index < r.src.len

template hasByte(r: var Reader, index: int): bool =
  index < r.src.len or (r.readChunk != nil and r.refillTo(index))

proc matchesAt(r: var Reader, literal: string, start: int): bool =
  if r.readChunk == nil:
    return r.src.continuesWith(literal, start)
  for i, c in literal:
    if not r.hasByte(start + i) or r.src[start + i] != c:
      return false
  true

proc compactInput(r: var Reader) =
  if r.pos >= 65536 and r.pos >= r.src.len div 2:
    r.discardedBytes += r.pos
    r.src = r.src[r.pos .. ^1]
    r.pos = 0

proc isSymbolChar(c: char): bool =
  c notin {'(', ')', '[', ']', '{', '}', ' ', '\t', '\n', '\r', ',', ';', '\"', '\'', '`', '#'}

proc isHexDigit(c: char): bool =
  c in {'0'..'9', 'a'..'f', 'A'..'F'}

proc isBase64Char(c: char): bool =
  c in {'A'..'Z', 'a'..'z', '0'..'9', '+', '/', '='}

proc isBytesDigit(prefix, c: char): bool =
  ## Internal prefix char: '!' binary, 'x' hex, '#' base64 (design §2.2
  ## byte literal dispatch).
  case prefix
  of '!': c in {'0', '1'}
  of 'x': isHexDigit(c)
  of '#': isBase64Char(c)
  else: false

proc isHexIntLexeme(lexeme: string): bool =
  ## A complete `0x` hex-digit run, with an optional leading `-` exactly as
  ## `isIntLexeme` allows for decimal. Check the whole atom so `0x1fg`
  ## fails instead of splitting into `0x1f` and `g` and changing call arity.
  var i = 0
  if lexeme.len > 0 and lexeme[0] == '-':
    i = 1
  if lexeme.len < i + 3 or lexeme[i] != '0' or lexeme[i + 1] != 'x':
    return false
  for j in i + 2 ..< lexeme.len:
    if not isHexDigit(lexeme[j]):
      return false
  true

proc isDigit(c: char): bool {.inline.} =
  c in {'0'..'9'}

proc canEndTemporal(r: var Reader): bool =
  not r.hasByte(r.pos) or not isSymbolChar(r.src[r.pos])

proc hexValue(c: char): int
proc nextChar(r: var Reader): char
proc advance(r: var Reader)
proc advanceBytes(r: var Reader, count: int)

proc tryScanHashBytesLexeme(r: var Reader, lexeme: var string): bool =
  ## r.pos is just past a '#' (next char is 'B'). Recognizes the three byte
  ## spellings #B#, #B16#, #B64# (design §2.2 / §7.5) and scans the body,
  ## including `~` continuations. Returns false without consuming anything
  ## when the prefix is not a byte literal, leaving the form reserved.
  let hashPos = r.pos - 1
  var prefix = '\0'
  var bodyStart = 0
  if r.matchesAt("B#", r.pos):
    prefix = '!'
    bodyStart = r.pos + 2
  elif r.matchesAt("B16#", r.pos):
    prefix = 'x'
    bodyStart = r.pos + 4
  elif r.matchesAt("B64#", r.pos):
    prefix = '#'
    bodyStart = r.pos + 4
  else:
    return false
  # The ordered dispatch requires a digit right after the prefix.
  if not r.hasByte(bodyStart) or not isBytesDigit(prefix, r.src[bodyStart]):
    return false
  lexeme = r.src[hashPos ..< bodyStart]
  r.advanceBytes(bodyStart - r.pos)
  while r.hasByte(r.pos):
    let c = r.nextChar()
    if isBytesDigit(prefix, c):
      lexeme.add c
      r.advance()
    elif c == '~':
      r.advance()
      while r.hasByte(r.pos) and r.nextChar() in {' ', '\t', '\r', '\n'}:
        r.advance()
      if not r.hasByte(r.pos) or not isBytesDigit(prefix, r.nextChar()):
        r.raiseReadIncomplete("byte literal continuation requires another byte group")
    else:
      break
  true

proc scanNDigits(r: var Reader, lexeme: var string, count: int): bool =
  for i in 0 ..< count:
    if not r.hasByte(r.pos + i) or not isDigit(r.src[r.pos + i]):
      return false
  for _ in 0 ..< count:
    lexeme.add r.nextChar()
    r.advance()
  true

proc scanChar(r: var Reader, lexeme: var string, ch: char): bool =
  if not r.hasByte(r.pos) or r.nextChar() != ch:
    return false
  lexeme.add ch
  r.advance()
  true

proc scanFraction(r: var Reader, lexeme: var string): bool =
  if not r.hasByte(r.pos) or r.nextChar() != '.':
    return true
  lexeme.add '.'
  r.advance()
  if not r.hasByte(r.pos) or not isDigit(r.nextChar()):
    return false
  while r.hasByte(r.pos) and isDigit(r.nextChar()):
    lexeme.add r.nextChar()
    r.advance()
  true

proc scanBracketedTimezone(r: var Reader, lexeme: var string): bool =
  if not r.hasByte(r.pos) or r.nextChar() != '[':
    return true
  lexeme.add '['
  r.advance()
  var closed = false
  while r.hasByte(r.pos):
    let c = r.nextChar()
    lexeme.add c
    r.advance()
    if c == ']':
      closed = true
      break
    if c in {'\n', '\r'}:
      return false
  closed

proc scanTimezoneSuffix(r: var Reader, lexeme: var string): bool =
  if not r.hasByte(r.pos):
    return true
  let c = r.nextChar()
  if c == 'Z':
    lexeme.add c
    r.advance()
    return r.scanBracketedTimezone(lexeme)
  if c == '+' or c == '-':
    lexeme.add c
    r.advance()
    if not r.scanNDigits(lexeme, 2): return false
    if not r.scanChar(lexeme, ':'): return false
    if not r.scanNDigits(lexeme, 2): return false
    return r.scanBracketedTimezone(lexeme)
  if c == '[':
    return r.scanBracketedTimezone(lexeme)
  true

proc scanTimeBody(r: var Reader, lexeme: var string): bool =
  if not r.scanNDigits(lexeme, 2): return false
  if not r.scanChar(lexeme, ':'): return false
  if not r.scanNDigits(lexeme, 2): return false
  if r.hasByte(r.pos) and r.nextChar() == ':':
    lexeme.add ':'
    r.advance()
    if not r.scanNDigits(lexeme, 2): return false
  if not r.scanFraction(lexeme): return false
  r.scanTimezoneSuffix(lexeme)

proc tryScanTemporalLexeme(r: var Reader, lexeme: var string,
                           kind: var TokenKind): bool =
  if not r.hasByte(r.pos) or not isDigit(r.nextChar()):
    return false

  let startPos = r.pos
  let startLine = r.line
  let startCol = r.col
  template resetAndReturnFalse(): untyped =
    r.pos = startPos
    r.line = startLine
    r.col = startCol
    lexeme.setLen(0)
    return false

  if r.hasByte(r.pos + 1) and isDigit(r.src[r.pos + 1]) and
      r.hasByte(r.pos + 2) and r.src[r.pos + 2] == ':' and
      r.hasByte(r.pos + 3) and isDigit(r.src[r.pos + 3]) and
      r.hasByte(r.pos + 4) and isDigit(r.src[r.pos + 4]):
    if not r.scanTimeBody(lexeme): resetAndReturnFalse()
    if not r.canEndTemporal: resetAndReturnFalse()
    kind = tkTime
    return true

  if r.hasByte(r.pos + 1) and isDigit(r.src[r.pos + 1]) and
      r.hasByte(r.pos + 2) and isDigit(r.src[r.pos + 2]) and
      r.hasByte(r.pos + 3) and isDigit(r.src[r.pos + 3]) and
      r.hasByte(r.pos + 4) and r.src[r.pos + 4] == '-':
    if not r.scanNDigits(lexeme, 4): resetAndReturnFalse()
    if not r.scanChar(lexeme, '-'): resetAndReturnFalse()
    if not r.scanNDigits(lexeme, 2): resetAndReturnFalse()
    if not r.scanChar(lexeme, '-'): resetAndReturnFalse()
    if not r.scanNDigits(lexeme, 2): resetAndReturnFalse()
    if r.hasByte(r.pos) and r.nextChar() == 'T':
      lexeme.add 'T'
      r.advance()
      if not r.scanTimeBody(lexeme): resetAndReturnFalse()
      if not r.canEndTemporal: resetAndReturnFalse()
      kind = tkDateTime
      return true
    if not r.canEndTemporal: resetAndReturnFalse()
    kind = tkDate
    return true

  false

proc parseBytesLiteral(r: var Reader, lexeme: string): Value =
  ## lexeme is one of the #B family: #B# bits, #B16# hex, #B64# base64.
  ## The reader accepts all three spellings; the printer emits #B16# hex.
  if lexeme.startsWith("#B#"):
    let bitStart = 3
    let bitLen = lexeme.len - bitStart
    if bitLen mod 8 != 0:
      r.raiseReadError("bit byte literal must contain a multiple of 8 bits")
    var data = newString(bitLen div 8)
    for byteIdx in 0 ..< data.len:
      var b = 0
      for bitIdx in 0 ..< 8:
        b = (b shl 1) or
            (if lexeme[bitStart + byteIdx * 8 + bitIdx] == '1': 1 else: 0)
      data[byteIdx] = char(b)
    newBytes(data)
  elif lexeme.startsWith("#B16#"):
    let hexStart = 5
    let hexLen = lexeme.len - hexStart
    if hexLen mod 2 != 0:
      r.raiseReadError("hex byte literal must contain an even number of digits")
    var data = newString(hexLen div 2)
    for i in 0 ..< data.len:
      data[i] = char((hexValue(lexeme[hexStart + i * 2]) shl 4) or
                     hexValue(lexeme[hexStart + 1 + i * 2]))
    newBytes(data)
  elif lexeme.startsWith("#B64#"):
    var encoded = lexeme[5 .. ^1]
    let pad = encoded.len mod 4
    if pad != 0:
      encoded.add repeat("=", 4 - pad)
    try:
      newBytes(base64.decode(encoded))
    except ValueError:
      r.raiseReadError("invalid base64 byte literal")
  else:
    r.raiseReadError("invalid byte literal")

proc parseDigits(lexeme: string, start, count: int): int =
  for i in 0 ..< count:
    result = result * 10 + (ord(lexeme[start + i]) - ord('0'))

proc parseFractionMicros(lexeme: string, pos: var int): int =
  if pos >= lexeme.len or lexeme[pos] != '.':
    return 0
  inc pos
  let start = pos
  while pos < lexeme.len and isDigit(lexeme[pos]):
    inc pos
  let digits = pos - start
  if digits == 0:
    raise newException(ValueError, "fraction requires at least one digit")
  var micros = 0
  let used = min(digits, 6)
  for i in 0 ..< used:
    micros = micros * 10 + (ord(lexeme[start + i]) - ord('0'))
  for _ in used ..< 6:
    micros *= 10
  micros

proc parseZoneName(lexeme: string, pos: var int): string =
  if pos >= lexeme.len or lexeme[pos] != '[':
    return ""
  inc pos
  let start = pos
  while pos < lexeme.len and lexeme[pos] != ']':
    inc pos
  if pos >= lexeme.len:
    raise newException(ValueError, "unterminated timezone name bracket")
  result = lexeme[start ..< pos]
  inc pos
  if '/' notin result:
    raise newException(ValueError,
      "IANA timezone name must contain '/': " & result)

proc parseTimezone(lexeme: string, pos: var int,
                   allowNameOnly: bool): tuple[hasOffset: bool,
                                               offsetMinutes: int,
                                               timezoneName: string] =
  if pos >= lexeme.len:
    return (false, 0, "")
  case lexeme[pos]
  of 'Z':
    inc pos
    result = (true, 0, "UTC")
    let zone = parseZoneName(lexeme, pos)
    if zone.len > 0:
      result.timezoneName = zone
  of '+', '-':
    let sign = if lexeme[pos] == '-': -1 else: 1
    inc pos
    if pos + 5 > lexeme.len or lexeme[pos + 2] != ':':
      raise newException(ValueError, "invalid timezone offset")
    let hour = parseDigits(lexeme, pos, 2)
    pos += 3
    let minute = parseDigits(lexeme, pos, 2)
    pos += 2
    if hour > 23 or minute > 59:
      raise newException(ValueError, "invalid timezone offset")
    result = (true, sign * (hour * 60 + minute), "")
    result.timezoneName = parseZoneName(lexeme, pos)
  of '[':
    if not allowNameOnly:
      raise newException(ValueError,
        "DateTime literal requires offset or Z before [Zone/Name]")
    result = (false, 0, parseZoneName(lexeme, pos))
  else:
    return (false, 0, "")

proc expectEnd(lexeme: string, pos: int) =
  if pos != lexeme.len:
    raise newException(ValueError, "unexpected trailing characters")

proc parseTemporalLiteral(r: var Reader, kind: TokenKind,
                          lexeme: string): Value =
  try:
    case kind
    of tkDate:
      let year = parseDigits(lexeme, 0, 4)
      let month = parseDigits(lexeme, 5, 2)
      let day = parseDigits(lexeme, 8, 2)
      result = newDate(year, month, day)
    of tkTime:
      var pos = 0
      let hour = parseDigits(lexeme, pos, 2)
      pos += 3
      let minute = parseDigits(lexeme, pos, 2)
      pos += 2
      var second = 0
      if pos < lexeme.len and lexeme[pos] == ':':
        inc pos
        second = parseDigits(lexeme, pos, 2)
        pos += 2
      let microsecond = parseFractionMicros(lexeme, pos)
      let tz = parseTimezone(lexeme, pos, allowNameOnly = true)
      expectEnd(lexeme, pos)
      result = newTime(hour, minute, second, microsecond, tz.hasOffset,
                       tz.offsetMinutes, tz.timezoneName)
    of tkDateTime:
      let year = parseDigits(lexeme, 0, 4)
      let month = parseDigits(lexeme, 5, 2)
      let day = parseDigits(lexeme, 8, 2)
      var pos = 11
      let hour = parseDigits(lexeme, pos, 2)
      pos += 3
      let minute = parseDigits(lexeme, pos, 2)
      pos += 2
      var second = 0
      if pos < lexeme.len and lexeme[pos] == ':':
        inc pos
        second = parseDigits(lexeme, pos, 2)
        pos += 2
      let microsecond = parseFractionMicros(lexeme, pos)
      let tz = parseTimezone(lexeme, pos, allowNameOnly = false)
      expectEnd(lexeme, pos)
      result = newDateTime(year, month, day, hour, minute, second,
                           microsecond, tz.hasOffset, tz.offsetMinutes,
                           tz.timezoneName)
    else:
      r.raiseReadError("internal: unsupported temporal token")
  except GeneError as e:
    r.raiseReadError(e.msg)
  except ValueError as e:
    r.raiseReadError(e.msg)

proc parseRegexLiteral(r: var Reader): tuple[pattern, flags: string] =
  if r.nextChar() != '"':
    r.raiseReadError("internal: regex literal must start with a quote")
  r.advance() # consume opening quote
  if r.matchesAt("\"\"", r.pos):
    r.advance()
    r.advance()
    var closed = false
    while r.hasByte(r.pos):
      if r.matchesAt("\"\"\"", r.pos):
        r.advanceBytes(3)
        closed = true
        break
      result.pattern.add r.nextChar()
      r.advance()
    if not closed:
      r.raiseReadIncomplete("unterminated regex literal")
  else:
    var closed = false
    while r.hasByte(r.pos):
      let c = r.nextChar()
      if c == '\\':
        result.pattern.add c
        r.advance()
        if not r.hasByte(r.pos):
          r.raiseReadIncomplete("unterminated regex literal")
        result.pattern.add r.nextChar()
        r.advance()
      elif c == '"':
        r.advance()
        closed = true
        break
      else:
        result.pattern.add c
        r.advance()
    if not closed:
      r.raiseReadIncomplete("unterminated regex literal")

  while r.hasByte(r.pos) and r.nextChar() in {'A'..'Z', 'a'..'z'}:
    result.flags.add r.nextChar()
    r.advance()
  try:
    discard newRegex(result.pattern, result.flags)
  except GeneError as e:
    r.raiseReadError(e.msg)

proc nextChar(r: var Reader): char =
  if r.hasByte(r.pos):
    result = r.src[r.pos]
  else:
    result = '\0'

proc advance(r: var Reader) =
  if r.hasByte(r.pos):
    if r.src[r.pos] == '\n':
      r.line += 1
      r.col = 1
    else:
      r.col += 1
    r.pos += 1
    if r.maxRecordBytes > 0 and
        r.discardedBytes + r.pos - r.recordStart > r.maxRecordBytes:
      r.raiseReadError("Gene input exceeds the byte limit for a record")

proc advanceBytes(r: var Reader, count: int) =
  for _ in 0 ..< count:
    r.advance()

proc hexValue(c: char): int =
  case c
  of '0'..'9': ord(c) - ord('0')
  of 'a'..'f': ord(c) - ord('a') + 10
  of 'A'..'F': ord(c) - ord('A') + 10
  else: -1

proc isUnicodeScalar(code: int): bool =
  code >= 0 and code <= 0x10ffff and not (code >= 0xd800 and code <= 0xdfff)

proc parseFixedUnicodeEscape(r: var Reader, digits: int): Rune =
  var code = 0
  for _ in 0 ..< digits:
    if not r.hasByte(r.pos):
      r.raiseReadIncomplete("unterminated Unicode character escape")
    let value = hexValue(r.nextChar())
    if value < 0:
      r.raiseReadError("invalid Unicode character escape")
    code = code * 16 + value
    r.advance()
  if not isUnicodeScalar(code):
    r.raiseReadError("Unicode character escape is not a scalar value")
  Rune(int32(code))

proc parseBracedUnicodeEscape(r: var Reader): Rune =
  r.advance() # consume {
  var code = 0
  var digits = 0
  while r.hasByte(r.pos) and r.nextChar() != '}':
    let value = hexValue(r.nextChar())
    if value < 0:
      r.raiseReadError("invalid Unicode character escape")
    code = code * 16 + value
    digits += 1
    if digits > 6:
      r.raiseReadError("Unicode character escape is too large")
    r.advance()
  if not r.hasByte(r.pos) or r.nextChar() != '}':
    r.raiseReadIncomplete("unterminated Unicode character escape")
  r.advance() # consume }
  if digits == 0 or not isUnicodeScalar(code):
    r.raiseReadError("Unicode character escape is not a scalar value")
  Rune(int32(code))

proc parseEscapeRune(r: var Reader, context: string): Rune =
  if not r.hasByte(r.pos):
    r.raiseReadIncomplete("unterminated " & context)
  let esc = r.nextChar()
  r.advance()
  case esc
  of 'n': Rune(int32(ord('\n')))
  of 'r': Rune(int32(ord('\r')))
  of 't': Rune(int32(ord('\t')))
  of '0': Rune(0)
  of '\\': Rune(int32(ord('\\')))
  of '\'': Rune(int32(ord('\'')))
  of '"': Rune(int32(ord('"')))
  of 'u':
    if r.hasByte(r.pos) and r.nextChar() == '{':
      r.parseBracedUnicodeEscape()
    else:
      r.parseFixedUnicodeEscape(4)
  of 'U':
    r.parseFixedUnicodeEscape(8)
  else:
    r.raiseReadError("unknown character escape")

proc addPlainRun(r: var Reader, text: var string) =
  ## Appends the buffered bytes up to the next `"` or `\` in one copy. Leaves
  ## the position on that byte, or at the end of the buffer.
  let start = r.pos
  var i = start
  var lastNewline = -1
  while i < r.src.len:
    case r.src[i]
    of '"', '\\': break
    of '\n':
      r.line += 1
      lastNewline = i
    else: discard
    inc i
  if i == start: return
  let used = text.len
  text.setLen(used + i - start)
  copyMem(addr text[used], unsafeAddr r.src[start], i - start)
  if lastNewline >= 0: r.col = i - lastNewline
  else: r.col += i - start
  r.pos = i

proc parseCharEscape(r: var Reader): Rune =
  r.parseEscapeRune("character literal")

proc parseCharLiteral(r: var Reader): string =
  r.advance() # consume opening '
  if not r.hasByte(r.pos):
    r.raiseReadIncomplete("unterminated character literal")
  if r.nextChar() == '\'':
    r.raiseReadError("empty character literal")

  let ch =
    if r.nextChar() == '\\':
      r.advance()
      r.parseCharEscape()
    else:
      if r.nextChar() in {'\n', '\r'}:
        r.raiseReadError("unterminated character literal")
      let width = runeLenAt(r.src, r.pos)
      if r.readChunk != nil and not r.hasByte(r.pos + width - 1):
        r.raiseReadIncomplete("unterminated character literal")
      let decoded = runeAt(r.src, r.pos)
      r.advanceBytes(width)
      decoded

  if not r.hasByte(r.pos) or r.nextChar() != '\'':
    if not r.hasByte(r.pos):
      r.raiseReadIncomplete("unterminated character literal")
    r.raiseReadError("character literal must contain one Unicode scalar value")
  r.advance()
  ch.toUTF8()

type InterpolationCloserStack = object
  inline: array[16, TokenKind]
  overflow: seq[TokenKind]
  depth: int

proc push(stack: var InterpolationCloserStack, kind: TokenKind) =
  if stack.depth < stack.inline.len:
    stack.inline[stack.depth] = kind
  else:
    let overflowIndex = stack.depth - stack.inline.len
    if overflowIndex < stack.overflow.len:
      stack.overflow[overflowIndex] = kind
    else:
      stack.overflow.add kind
  inc stack.depth

proc top(stack: InterpolationCloserStack): TokenKind =
  if stack.depth <= stack.inline.len:
    stack.inline[stack.depth - 1]
  else:
    stack.overflow[stack.depth - stack.inline.len - 1]

proc pop(stack: var InterpolationCloserStack) =
  dec stack.depth

proc trackInterpolationCloser(interpolationClosers: var InterpolationCloserStack,
                              tokKind: TokenKind): bool =
  ## Kept out of the tokenizer body so normal reads do not carry closer-stack
  ## code in their instruction-cache working set.
  case tokKind
  of tkLParen, tkHashLParen: interpolationClosers.push tkRParen
  of tkLBracket, tkHashLBracket: interpolationClosers.push tkRBracket
  of tkLBrace, tkHashLBrace: interpolationClosers.push tkRBrace
  of tkHashMapStart:
    interpolationClosers.push tkRBrace
    interpolationClosers.push tkRBrace
  of tkRParen, tkRBracket, tkRBrace:
    if interpolationClosers.depth > 0 and tokKind == interpolationClosers.top:
      interpolationClosers.pop()
      return interpolationClosers.depth == 0
  else: discard
  false

proc raiseReservedHashForm(r: var Reader, c2: char,
                           startLine, startCol: int) {.noReturn.} =
  ## '#' followed by something that is not a recognized continuation: that
  ## lexical space is reserved for future reader syntax (design §2.2).
  var snippet = "#"
  var j = r.pos
  while j < r.src.len and snippet.len < 13 and isSymbolChar(r.src[j]):
    snippet.add r.src[j]
    inc j
  if snippet.len == 1:
    snippet.add c2
  raiseReadErrorAt(r.sourceName, startLine, startCol,
    "unknown '#' form \"" & snippet & "\": '#' starts a comment only " &
    "when followed by whitespace or '!'; other '#' forms are reserved. " &
    "Write \"# " & snippet[1 .. ^1] & "\" for a comment")

proc tokenizeImpl(r: var Reader,
                  interpolationClosers: ptr InterpolationCloserStack,
                  interpolationClosed: var bool,
                  captureSpans: static bool = false,
                  singleToken: static bool = false)

proc scanInterpolatedString(r: var Reader, triple: bool,
                            parts: var seq[InterpPart],
                            collectParts: bool): string =
  inc r.interpLexDepth
  defer: dec r.interpLexDepth
  let maxLexDepth =
    if r.options.maxDepth > 0: max(256, r.options.maxDepth + 16)
    else: 256
  if r.interpLexDepth > maxLexDepth:
    r.raiseReadError("interpolation nesting depth exceeded")
  let rawStart = r.pos
  var textBuf = ""
  var closed = false
  while r.hasByte(r.pos):
    if triple:
      if r.matchesAt("\"\"\"", r.pos):
        let rawEnd = r.pos
        r.advanceBytes(3)
        if collectParts and textBuf.len > 0:
          parts.add InterpPart(kind: ipText, text: move(textBuf))
        closed = true
        if collectParts or r.captureTrivia:
          return r.src[rawStart ..< rawEnd]
        return ""
    else:
      if r.nextChar() == '\"':
        let rawEnd = r.pos
        r.advance()
        if collectParts and textBuf.len > 0:
          parts.add InterpPart(kind: ipText, text: move(textBuf))
        closed = true
        if collectParts or r.captureTrivia:
          return r.src[rawStart ..< rawEnd]
        return ""
    let c2 = r.nextChar()
    if c2 == '\\':
      r.advance()
      # `\$` keeps a `${` or `$(` literal. Only an interpolated string gives
      # `$` a meaning, so only it has the escape.
      var decoded = "$"
      if r.hasByte(r.pos) and r.nextChar() == '$':
        r.advance()
      else:
        decoded = r.parseEscapeRune(
          if triple: "triple-quoted string literal"
          else: "string literal").toUTF8()
      if collectParts:
        textBuf.add decoded
    elif c2 == '$' and r.hasByte(r.pos + 1) and r.src[r.pos + 1] in {'{', '('}:
      if collectParts and textBuf.len > 0:
        parts.add InterpPart(kind: ipText, text: move(textBuf))
        textBuf = ""
      let interpLine = r.line
      let interpCol = r.col
      r.advance() # consume '$'
      let opener = r.nextChar()
      let exprStart = r.pos
      let exprLine = r.line
      let exprCol = r.col
      var closers: InterpolationCloserStack
      var exprClosed = false
      tokenizeImpl(r, addr closers, exprClosed,
                   captureSpans = false, singleToken = false)
      if not exprClosed:
        raiseReadIncompleteAt(r.sourceName, interpLine, interpCol,
          "unterminated interpolation '" & $opener & "...'",
          r.context.snapshot(r.sourceName))
      if collectParts:
        let exprText =
          if opener == '{': r.src[exprStart + 1 ..< r.pos - 1]
          else: r.src[exprStart ..< r.pos]
        let startCol = if opener == '{': exprCol + 1 else: exprCol
        parts.add InterpPart(kind: ipExpr, text: exprText,
                             line: exprLine, col: startCol)
    else:
      if collectParts:
        textBuf.add c2
      r.advance()
  if not closed:
    r.raiseReadIncomplete(
      if triple: "unterminated triple-quoted string literal"
      else: "unterminated string literal")

proc tokenizeImpl(r: var Reader,
                  interpolationClosers: ptr InterpolationCloserStack,
                  interpolationClosed: var bool,
                  captureSpans: static bool = false,
                  singleToken: static bool = false) =
  ## The normal tokenizer passes nil. Interpolation supplies a closer stack;
  ## only delimiter tokens consult it, so ordinary token emission remains the
  ## original hot path.
  template addToken(reader: var Reader, tokKind: TokenKind, tokLexeme: string,
                    tokLine, tokCol, tokStart: int,
                    tokFlags: string = "", tokInterpId: int32 = 0) =
    when captureSpans:
      reader.spannedTokens.add SpannedToken(kind: tokKind, lexeme: tokLexeme,
        flags: tokFlags, line: tokLine, col: tokCol,
        startByte: tokStart, endByte: reader.pos)
    else:
      # Interpolation scanning needs only the lexical position and balanced
      # delimiters, not a token stream.
      if interpolationClosers == nil:
        reader.tokens.add Token(kind: tokKind, interpId: tokInterpId,
                                lexeme: tokLexeme, flags: tokFlags,
                                line: tokLine, col: tokCol)
        when singleToken: return

  template trackDelimiter(tokKind: TokenKind) =
    if interpolationClosers != nil and
        trackInterpolationCloser(interpolationClosers[], tokKind):
      interpolationClosed = true
      return

  while r.hasByte(r.pos):
    when singleToken: r.compactInput()
    let c = r.nextChar()
    let startLine = r.line
    let startCol = r.col
    let startByte = r.pos
    when captureSpans:
      r.spanStart = startByte

    case c
    of ' ', '\t', '\r', '\n':
      r.advance()
      continue
    of '#':
      r.advance()
      let c2 = r.nextChar()
      case c2
      of '(':
        r.advance(); r.addToken(tkHashLParen, "#(", startLine, startCol, startByte)
        trackDelimiter(tkHashLParen)
      of '[':
        r.advance(); r.addToken(tkHashLBracket, "#[", startLine, startCol, startByte)
        trackDelimiter(tkHashLBracket)
      of '{':
        r.advance(); r.addToken(tkHashLBrace, "#{", startLine, startCol, startByte)
        trackDelimiter(tkHashLBrace)
      of '_': r.advance(); r.addToken(tkUnderscore, "#_", startLine, startCol, startByte)
      of '@':
        r.advance()
        r.addToken(tkWrap, "#@", startLine, startCol, startByte)
      of 'R':
        if r.matchesAt("Ref", r.pos) and
            (not r.hasByte(r.pos + 3) or not isSymbolChar(r.src[r.pos + 3])):
          for _ in 0 ..< 3: r.advance()
          r.addToken(tkRef, "#Ref", startLine, startCol, startByte)
        else:
          r.raiseReservedHashForm(c2, startLine, startCol)
      of 'D':
        if r.matchesAt("Deref", r.pos) and
            (not r.hasByte(r.pos + 5) or not isSymbolChar(r.src[r.pos + 5])):
          for _ in 0 ..< 5: r.advance()
          r.addToken(tkDeref, "#Deref", startLine, startCol, startByte)
        else:
          r.raiseReservedHashForm(c2, startLine, startCol)
      of '"':
        let literal = r.parseRegexLiteral()
        r.addToken(tkRegex, literal.pattern, startLine, startCol, startByte,
                   canonicalRegexFlags(literal.flags))
      of '<':
        # Block comment #< ... >#
        r.advance()
        var depth = 1
        while r.hasByte(r.pos) and depth > 0:
          if r.matchesAt("#<", r.pos):
            depth += 1
            r.advance(); r.advance()
          elif r.matchesAt(">#", r.pos):
            depth -= 1
            r.advance(); r.advance()
          else:
            r.advance()
        if depth > 0:
          r.raiseReadIncomplete("unterminated block comment")
        if r.captureTrivia:
          r.addToken(tkBlockComment, r.src[startByte ..< r.pos],
                     startLine, startCol, startByte)
      of 'B':
        # #B# / #B16# / #B64# byte literals (design §2.2 / §7.5).
        var bytesLexeme = ""
        if r.tryScanHashBytesLexeme(bytesLexeme):
          r.addToken(tkBytes, bytesLexeme, startLine, startCol, startByte)
        else:
          # '#B…' without a valid byte-literal prefix is reserved.
          r.raiseReservedHashForm(c2, startLine, startCol)
      of ' ', '\t', '\r', '\n', '\0', '!':
        # Line comment: '#' followed by whitespace, end of line/input, or '!'
        # ('#!' stays a plain line comment so a first-line shebang works).
        # '\0' is nextChar's end-of-input sentinel: a bare trailing '#'.
        while r.hasByte(r.pos) and r.nextChar() != '\n':
          r.advance()
        if r.captureTrivia:
          r.addToken(tkLineComment, r.src[startByte ..< r.pos],
                     startLine, startCol, startByte)
      else:
        # Every other '#' form is reserved for future reader syntax
        # (design §2.2). Rejecting here keeps '#comment'-without-space a
        # loud error instead of a silent comment or symbol.
        r.raiseReservedHashForm(c2, startLine, startCol)
    of '(':
      r.advance(); r.addToken(tkLParen, "(", startLine, startCol, startByte)
      trackDelimiter(tkLParen)
    of ')':
      r.advance(); r.addToken(tkRParen, ")", startLine, startCol, startByte)
      trackDelimiter(tkRParen)
    of '[':
      r.advance(); r.addToken(tkLBracket, "[", startLine, startCol, startByte)
      trackDelimiter(tkLBracket)
    of ']':
      r.advance(); r.addToken(tkRBracket, "]", startLine, startCol, startByte)
      trackDelimiter(tkRBracket)
    of '{':
      r.advance()
      if r.nextChar() == '{':
        r.advance()
        r.addToken(tkHashMapStart, "{{", startLine, startCol, startByte)
        trackDelimiter(tkHashMapStart)
      else:
        r.addToken(tkLBrace, "{", startLine, startCol, startByte)
        trackDelimiter(tkLBrace)
    of '}':
      r.advance(); r.addToken(tkRBrace, "}", startLine, startCol, startByte)
      trackDelimiter(tkRBrace)
    of ',': r.advance(); r.addToken(tkComma, ",", startLine, startCol, startByte)
    of ':': r.advance(); r.addToken(tkColon, ":", startLine, startCol, startByte)
    of ';': r.advance(); r.addToken(tkSemi, ";", startLine, startCol, startByte)
    of '~':
      # Canonical/generated trees may contain compact `~name` path markers, and
      # `~name` remains a legal user symbol. Keep a glued tilde in one token.
      # A spaced tilde gets the pipeline-delimiter token below.
      if r.hasByte(r.pos + 1) and r.src[r.pos + 1].isSymbolChar:
        let lexStart = r.pos
        r.advance()
        while r.hasByte(r.pos) and r.src[r.pos].isSymbolChar:
          r.advance()
        r.addToken(tkSymbol, r.src[lexStart ..< r.pos],
                   startLine, startCol, startByte)
      else:
        r.advance()
        r.addToken(tkTilde, "~", startLine, startCol, startByte)
    of '%': r.advance(); r.addToken(tkPercent, "%", startLine, startCol, startByte)
    of '`': r.advance(); r.addToken(tkBacktick, "`", startLine, startCol, startByte)
    of '$':
      # `$x` is sugar for the `gene/x` member path, so the stdlib is reachable
      # without occupying a bare name (design §2.1). A `"` is not a symbol
      # char, so `$"..."` interpolation falls through to the dollar token.
      # A bare `$` is an ordinary symbol with no built-in binding.
      if r.hasByte(r.pos + 1) and r.src[r.pos + 1].isSymbolChar:
        r.advance()
        let lexStart = r.pos
        while r.hasByte(r.pos) and r.src[r.pos].isSymbolChar:
          r.advance()
        r.addToken(tkGeneMember, r.src[lexStart ..< r.pos],
                   startLine, startCol, startByte)
      else:
        let interpolated = r.hasByte(r.pos + 1) and r.src[r.pos + 1] == '"'
        r.advance()
        if interpolated:
          r.pendingInterpolation = true
        r.addToken(if interpolated: tkDollar else: tkSymbol,
                   "$", startLine, startCol, startByte)
    of '^':
      r.advance()
      if r.nextChar() == '^':
        r.advance()
        r.addToken(tkCaretCaret, "^^", startLine, startCol, startByte)
      elif r.nextChar() == '!':
        # `^!k` is false-flag sugar. A key that itself starts with `!` is
        # written `^"!k"`.
        r.advance()
        r.addToken(tkCaretBang, "^!", startLine, startCol, startByte)
      else:
        r.addToken(tkCaret, "^", startLine, startCol, startByte)
    of '@':
      r.advance()
      if r.nextChar() == '@':
        r.advance()
        r.addToken(tkAtAt, "@@", startLine, startCol, startByte)
      elif r.nextChar() == '!':
        # `@!k` is false-flag sugar for meta, as `^!k` is for props.
        r.advance()
        r.addToken(tkAtBang, "@!", startLine, startCol, startByte)
      else:
        r.addToken(tkAt, "@", startLine, startCol, startByte)
    of '.':
      if r.matchesAt("...", r.pos):
        r.advance(); r.advance(); r.advance()
        r.addToken(tkDotDotDot, "...", startLine, startCol, startByte)
      else:
        # Fallback to symbol if it's just a dot or something else
        let start = r.pos
        while r.hasByte(r.pos) and isSymbolChar(r.nextChar()):
          r.advance()
        let lexeme = r.src[start ..< r.pos]
        r.addToken(tkSymbol, lexeme, startLine, startCol, startByte)
    of '\"':
      # String literal (plain or interpolated following `$`).
      let isInterp = r.pendingInterpolation
      r.pendingInterpolation = false
      r.advance()
      let isTriple = r.matchesAt("\"\"", r.pos)
      if isTriple:
        r.advance(); r.advance()
      if isInterp:
        var parts: seq[InterpPart]
        let collectParts = interpolationClosers == nil and not captureSpans
        let lexeme = r.scanInterpolatedString(isTriple, parts, collectParts)
        var interpId: int32 = 0
        if collectParts:
          r.interpParts.add move(parts)
          interpId = int32(r.interpParts.len)
        # `$` remains its own token so semantic parsing keeps the current
        # desugaring. The string token owns only the quoted source span; tooling
        # combines the adjacent pair into one interpolation occurrence.
        r.addToken(tkString, lexeme, startLine, startCol, startByte,
                   tokInterpId = interpId)
      else:
        var lexeme = ""
        # A record byte limit is checked as each byte is consumed.
        let copyRuns = r.maxRecordBytes <= 0
        if isTriple:
          var closed = false
          while r.hasByte(r.pos):
            if copyRuns:
              r.addPlainRun(lexeme)
              if not r.hasByte(r.pos): break
            if r.matchesAt("\"\"\"", r.pos):
              r.advanceBytes(3)
              closed = true
              break
            let c2 = r.nextChar()
            if c2 == '\\':
              r.advance()
              lexeme.add r.parseEscapeRune("triple-quoted string literal").toUTF8()
            else:
              lexeme.add c2
              r.advance()
          if not closed:
            r.raiseReadIncomplete("unterminated triple-quoted string literal")
        else:
          var closed = false
          while r.hasByte(r.pos):
            if copyRuns:
              r.addPlainRun(lexeme)
              if not r.hasByte(r.pos): break
            let c2 = r.nextChar()
            if c2 == '\"':
              r.advance()
              closed = true
              break
            if c2 == '\\':
              r.advance()
              lexeme.add r.parseEscapeRune("string literal").toUTF8()
            else:
              lexeme.add c2
              r.advance()
          if not closed:
            r.raiseReadIncomplete("unterminated string literal")
        r.addToken(tkString, lexeme, startLine, startCol, startByte)
    of '\'':
      let lexeme = r.parseCharLiteral()
      r.addToken(tkChar, lexeme, startLine, startCol, startByte)
    else:
      var temporalLexeme = ""
      var temporalKind = tkDate
      if r.tryScanTemporalLexeme(temporalLexeme, temporalKind):
        r.addToken(temporalKind, temporalLexeme, startLine, startCol, startByte)
        continue

      # Atoms: numbers, symbols
      let start = r.pos
      while r.hasByte(r.pos) and isSymbolChar(r.nextChar()):
        r.advance()
      if r.pos == start:
        r.advance() # Should not happen with isSymbolChar
        continue
      if interpolationClosers != nil:
        continue
      let lexeme = r.src[start ..< r.pos]

      # Check if it's a number or symbol.
      var valFloat: float
      if lexeme.isHexIntLexeme or lexeme.isIntLexeme:
        r.addToken(tkInt, lexeme, startLine, startCol, startByte)
      elif parseutils.parseFloat(lexeme, valFloat) == lexeme.len:
        r.addToken(tkFloat, lexeme, startLine, startCol, startByte)
      elif isDigit(lexeme[0]) or
          (lexeme.len > 1 and lexeme[0] in {'+', '-'} and isDigit(lexeme[1])):
        raiseReadErrorAt(r.sourceName, startLine, startCol,
          "invalid numeric or temporal literal '" & lexeme & "'",
          r.context.snapshot(r.sourceName))
      elif lexeme == "->":
        # Only the whole atom is a delimiter, so `->name`, `a->b`, and `-->`
        # stay ordinary symbols without a spacing rule of their own.
        r.addToken(tkArrow, lexeme, startLine, startCol, startByte)
      elif lexeme == "=>":
        r.addToken(tkFatArrow, lexeme, startLine, startCol, startByte)
      else:
        r.addToken(tkSymbol, lexeme, startLine, startCol, startByte)

  r.addToken(tkEof, "", r.line, r.col, r.pos)

proc tokenize(r: var Reader, captureSpans: static bool = false) =
  var interpolationClosed = false
  tokenizeImpl(r, nil, interpolationClosed, captureSpans)

proc tokenKindName*(kind: TokenKind): string =
  case kind
  of tkEof: "eof"
  of tkLParen: "l_paren"
  of tkRParen: "r_paren"
  of tkLBracket: "l_bracket"
  of tkRBracket: "r_bracket"
  of tkLBrace: "l_brace"
  of tkRBrace: "r_brace"
  of tkHashMapStart: "hash_map_start"
  of tkHashLParen: "hash_l_paren"
  of tkHashLBracket: "hash_l_bracket"
  of tkHashLBrace: "hash_l_brace"
  of tkRef: "ref"
  of tkDeref: "deref"
  of tkWrap: "wrap"
  of tkCaret: "caret"
  of tkCaretCaret: "caret_caret"
  of tkCaretBang: "caret_bang"
  of tkAt: "at"
  of tkAtAt: "at_at"
  of tkAtBang: "at_bang"
  of tkTilde: "tilde"
  of tkArrow: "arrow"
  of tkFatArrow: "fat_arrow"
  of tkDotDotDot: "dot_dot_dot"
  of tkString: "string"
  of tkBytes: "bytes"
  of tkRegex: "regex"
  of tkInt: "int"
  of tkFloat: "float"
  of tkDate: "date"
  of tkTime: "time"
  of tkDateTime: "datetime"
  of tkSymbol: "symbol"
  of tkGeneMember: "gene_member"
  of tkChar: "char"
  of tkComma: "comma"
  of tkColon: "colon"
  of tkEqual: "equal"
  of tkSemi: "semi"
  of tkSlash: "slash"
  of tkPercent: "percent"
  of tkBacktick: "backtick"
  of tkDollar: "dollar"
  of tkUnderscore: "underscore"
  of tkLineComment: "line_comment"
  of tkBlockComment: "block_comment"

proc lexAll*(src: string, includeEof = false, sourceName = "",
             includeTrivia = false): seq[Token] =
  ## Tokenize source into reader tokens. Ordinary comments are omitted unless
  ## `includeTrivia` is set; datum comments are always returned as the
  ## `underscore` token because they affect the parser stream.
  var r = initReader(src, sourceName, captureTrivia = includeTrivia)
  r.tokenize()
  result = r.tokens
  if not includeEof and result.len > 0 and result[^1].kind == tkEof:
    result.setLen(result.len - 1)

proc lexAllSpanned*(src: string, includeEof = false,
                    sourceName = "", includeTrivia = false): seq[SpannedToken] =
  ## Tooling token stream with exact raw byte spans. Normal semantic reads and
  ## `lexAll` retain the compact Token layout and do not write span fields.
  var r = initReader(src, sourceName, captureTrivia = includeTrivia)
  r.tokenize(captureSpans = true)
  result = r.spannedTokens
  if not includeEof and result.len > 0 and result[^1].kind == tkEof:
    result.setLen(result.len - 1)

proc lexEditBuffer*(src: string): tuple[tokens: seq[SpannedToken], stoppedAt: int] =
  ## An unfinished literal or bad token can follow otherwise usable tokens.
  ## Keep the valid prefix and its boundary without relaxing the source reader.
  var r = initReader(src, captureTrivia = true)
  result.stoppedAt = -1
  try:
    r.tokenize(captureSpans = true)
  except ReadError:
    result.stoppedAt = r.spanStart
  result.tokens = move(r.spannedTokens)
  if result.tokens.len > 0 and result.tokens[^1].kind == tkEof:
    result.tokens.setLen(result.tokens.len - 1)

proc ensureToken(r: var Reader, index: int) =
  if r.readChunk != nil:
    while index >= r.tokens.len and
        (r.tokens.len == 0 or r.tokens[^1].kind != tkEof):
      var interpolationClosed = false
      r.tokenizeImpl(nil, interpolationClosed, singleToken = true)

proc peek(r: var Reader, ahead = 0): Token =
  let index = r.tokIdx + ahead
  if index >= r.tokens.len:
    r.ensureToken(index)
  if index < r.tokens.len:
    result = r.tokens[index]
  else:
    result = Token(kind: tkEof)

proc peekKind(r: var Reader): TokenKind =
  if r.tokIdx >= r.tokens.len:
    r.ensureToken(r.tokIdx)
  if r.tokIdx < r.tokens.len:
    r.tokens[r.tokIdx].kind
  else:
    tkEof

proc next(r: var Reader): Token =
  result = r.peek()
  if r.tokIdx < r.tokens.len:
    r.tokIdx += 1
    if r.readChunk != nil and r.tokIdx >= 1024:
      # Keep the last consumed token for compound suffix diagnostics.
      r.tokens = r.tokens[r.tokIdx - 1 .. ^1]
      r.tokIdx = 1

proc parseForm(r: var Reader): Value

proc pushReadContext(r: var Reader, tok: Token) =
  let frame = ReadContextEntry(kind: tok.kind, line: tok.line, col: tok.col)
  if r.context.depth < r.context.inline.len:
    r.context.inline[r.context.depth] = frame
  else:
    r.context.overflow.add frame
  inc r.context.depth

proc restoreReadContext(r: var Reader, depth: int) =
  r.context.depth = depth
  let overflowLen = max(0, depth - r.context.inline.len)
  if r.context.overflow.len > overflowLen:
    r.context.overflow.setLen(overflowLen)

proc hasStableSourceIdentity(v: Value): bool =
  v.kind in {vkBytes, vkRegex, vkDate, vkTime, vkDateTime, vkTimezone,
             vkDuration, vkList, vkMap, vkSet, vkHashMap, vkNode, vkPipeline}

proc recordSourceLoc(r: var Reader, value: Value, tok: Token) =
  if value.hasStableSourceIdentity:
    let loc = tok.sourceLoc(r.sourceName)
    r.locs[value.bits] = loc

proc skipDatumComments(r: var Reader) =
  ## Datum comments (`#_`) are spacing (design §2.2 `datum_comment`): each `#_`
  ## discards the following form and yields no AST node. Runs of `#_` stack,
  ## since `parseForm` itself skips leading datum comments before its datum.
  while r.peekKind() == tkUnderscore:
    let marker = r.next()
    let k = r.peekKind()
    if k == tkEof:
      r.raiseReadIncomplete("#_ datum comment requires a following form")
    if k in {tkRParen, tkRBracket, tkRBrace}:
      r.raiseReadError("#_ datum comment requires a following form")
    if r.options.maxDepth > 0 and r.parseDepth >= r.options.maxDepth:
      r.raiseReadErrorAt(marker, "reader max_depth exceeded (" &
                         $r.options.maxDepth & ")")
    inc r.parseDepth
    try: discard r.parseForm()
    finally: dec r.parseDepth

proc parsePropKey(r: var Reader): string =
  r.skipDatumComments()
  # A quoted key, `^"a b"`, names the same key as the bare symbol would and is
  # how a key that is not a plain symbol is written.
  if r.peekKind() in {tkSymbol, tkString}:
    let idx = r.tokIdx
    r.tokIdx += 1
    return internName(r.tokens[idx].lexeme)
  r.raiseReadErrorAt(r.peek(), "property key must be a symbol or a string")

proc qualifiedMessageSplit*(lexeme: string): int =
  ## Index of a structural `:` in `lexeme`, or -1. `:` qualifies a protocol
  ## message (`Proto:msg`, design §3) only when it is glued between two symbol
  ## characters, so the delimited uses — `x : T`, `open : alias`, `{{a : 1}}` —
  ## and a trailing `^key:` are untouched.
  result = -1
  for i in 1 ..< lexeme.len - 1:
    if lexeme[i] == ':' and lexeme[i - 1] != ':' and lexeme[i + 1] != ':':
      return i

proc dotSendPrefix(name: string): tuple[found, optional: bool, rest: string]

proc desugarPath*(lexeme: string, sourceName = "", line = 0, col = 0): Value =
  ## `sourceName`/`line`/`col` locate the diagnostic for a rejected segment;
  ## they are only read on the error path, so callers with no token in hand
  ## may leave them defaulted.
  if lexeme == "/": return newSym("/")
  # `//` is the remainder operator (design §7.4), not a Path: a Path
  # shorthand needs at least one segment, so `//` stays the operator rather
  # than the identity `(Path)`. Paths with an interior `//` (`a//b`)
  # keep collapsing the empty segment below.
  if lexeme == "//": return newSym("//")
  if '/' notin lexeme: return newSym(lexeme)

  let parts = lexeme.split('/')
  var body = newSeq[Value]()
  for p in parts:
    if p.len == 0: continue # leading or trailing slash
    if p.startsWith("~") or p.startsWith("?~"):
      raiseReadErrorAt(sourceName, line, col,
        "tilde message sends were removed; use '/." &
        (if p.startsWith("?~"): p[2 .. ^1] else: p[1 .. ^1]) & "'")
    let dotSend = dotSendPrefix(p)
    if dotSend.found:
      if dotSend.rest.len == 0 or dotSend.rest == "%":
        raiseReadErrorAt(sourceName, line, col,
          "message path segment requires a message name")
      if lexeme.startsWith("/"):
        if dotSend.rest.startsWith("%"):
          if dotSend.optional:
            body.add newNode(newSym("quote"), body = @[newSym("?")])
          let inner = dotSend.rest[1 .. ^1]
          let escaped =
            if inner.startsWith("$") and inner.len > 1:
              desugarPath("gene/" & inner[1 .. ^1], sourceName, line, col)
            else:
              newSym(inner)
          body.add escaped
        elif qualifiedMessageSplit(dotSend.rest) > 0:
          if dotSend.optional:
            body.add newNode(newSym("quote"), body = @[newSym("?")])
          let at = qualifiedMessageSplit(dotSend.rest)
          let qualifier = desugarPath(dotSend.rest[0 ..< at], sourceName, line, col)
          body.add newNode(newSym("msg"),
            body = @[qualifier, newSym(dotSend.rest[at + 1 .. ^1])])
        else:
          body.add newNode(newSym("quote"),
            body = @[newSym((if dotSend.optional: "?." else: ".") & dotSend.rest)])
      else:
        body.add newSym((if dotSend.optional: "?~" else: "~") &
                        dotSend.rest)
    elif p.startsWith("%"):
      # `%x` escapes to a lexical value; `%$x` escapes to a standard-library
      # one, so `$` means `gene/` wherever a name is legal.
      let inner = p[1..^1]
      if inner.len == 0:
        # A bare `%` segment has nothing to escape to. Design §2.1 already
        # declares this short syntax invalid -- a complex stage must use the
        # `(Path ...)` long form -- and accepting it is actively harmful in
        # two ways: it yields an unquoted *empty* symbol, which the printer
        # cannot write back out (`(unquote )` rereads as a body-less
        # `(unquote)`), and the following form is silently swallowed as a
        # separate argument, because `%(` ends the symbol lexeme.
        # `(!= xs/%(- i 1) "\n")` would read as a three-argument `!=` whose
        # second argument is the index expression -- a wrong program that
        # raises nothing. Checked here, inside the segment walk that already
        # exists, so no symbol token pays an extra pass over its lexeme.
        raiseReadErrorAt(sourceName, line, col,
          "'%' path segment needs a name; a computed stage must use the " &
          "long form, e.g. (Path xs stage) (design §2.1)")
      let escaped =
        if inner.startsWith("$") and inner.len > 1:
          desugarPath("gene/" & inner[1..^1], sourceName, line, col)
        else:
          newSym(inner)
      if lexeme.startsWith("/"):
        body.add escaped
      else:
        body.add newNode(newSym("unquote"), body = @[escaped])
    else:
      if p.isHexIntLexeme:
        body.add newIntFromHex(p)
      elif p.isIntLexeme:
        body.add newIntFromDecimal(p)
      elif lexeme.startsWith("/"):
        if p in ["*", "?", "!"]:
          body.add newNode(newSym("quote"), body = @[newSym(p)])
        else:
          body.add newStr(p)
      else:
        body.add newSym(p)

  if lexeme.startsWith("/"):
    return newNode(newSym("Path"), body = body)
  else:
    # Context-neutral path node; the compiler resolves it as an access chain
    # or static qualified name according to context (design §2.1).
    return newNode(newSym("path"), body = body)

proc parseList(r: var Reader, closing: TokenKind, immutable = false): Value =
  var items = newSeq[Value]()
  while true:
    r.skipDatumComments()
    let k = r.peekKind()
    if k == closing or k == tkEof: break
    if k == tkComma:
      r.raiseReadErrorAt(r.peek(), "unexpected ',' in list")
    items.add r.parseForm()
    r.skipDatumComments()
    if r.peekKind() == tkComma:
      discard r.next()
  if r.peekKind() == tkEof:
    r.raiseReadIncomplete("unexpected EOF: unclosed '['")
  discard r.next() # consume closing
  result = newList(items, immutable)

type DotSendDescriptor = object
  found: bool
  optional: bool
  computed: bool
  callee: Value

proc dotSendPrefix(name: string): tuple[found, optional: bool, rest: string] =
  if name.len > 2 and name.startsWith("?."):
    return (true, true, name[2 .. ^1])
  if name.len > 1 and name[0] == '.' and not name.startsWith(".."):
    return (true, false, name[1 .. ^1])

proc stripDotQualifier(value: Value):
    tuple[found, optional: bool, qualifier: Value] =
  if value.kind == vkSymbol:
    let prefix = dotSendPrefix(value.symVal)
    if prefix.found and prefix.rest.len > 0 and prefix.rest[0] != '%':
      return (true, prefix.optional, newSym(prefix.rest))
    return
  if value.kind == vkNode and value.head.kind == vkSymbol and
      value.head.symVal == "path" and
      value.body.len > 0 and value.body[0].kind == vkSymbol:
    let name = value.body[0].symVal
    var prefix: tuple[found, optional: bool, rest: string]
    if name.len > 2 and name.startsWith("?~"):
      prefix = (true, true, name[2 .. ^1])
    elif name.len > 1 and name[0] == '~':
      prefix = (true, false, name[1 .. ^1])
    else:
      prefix = dotSendPrefix(name)
    if prefix.found and prefix.rest.len > 0 and prefix.rest[0] != '%':
      var parts = newSeq[Value](value.body.len)
      for i, part in value.body:
        parts[i] = if i == 0: newSym(prefix.rest) else: part
      return (true, prefix.optional,
              newNode(newSym("path"), body = parts))

proc dotSendDescriptor(value: Value): DotSendDescriptor =
  if value.kind == vkSymbol:
    let prefix = dotSendPrefix(value.symVal)
    if not prefix.found:
      return
    result.found = true
    result.optional = prefix.optional
    if prefix.rest == "%":
      result.computed = true
    elif prefix.rest.len > 1 and prefix.rest[0] == '%':
      let held = prefix.rest[1 .. ^1]
      let binding =
        if held.len > 1 and held[0] == '$':
          desugarPath("gene/" & held[1 .. ^1])
        else:
          newSym(held)
      result.callee = newNode(newSym("unquote"), body = @[binding])
    elif prefix.rest.len > 0:
      result.callee = newSym(prefix.rest)
    else:
      result.found = false
    return
  if value.kind == vkNode and value.head.kind == vkSymbol and
      value.head.symVal == "path" and value.body.len > 1 and
      value.body[0].kind == vkSymbol:
    let first = value.body[0].symVal
    var optional = false
    var rest: string
    if first.len > 3 and first.startsWith("?~%"):
      optional = true
      rest = first[3 .. ^1]
    elif first.len > 2 and first.startsWith("~%"):
      rest = first[2 .. ^1]
    if rest.len > 0:
      var parts: seq[Value]
      if rest.len > 1 and rest[0] == '$':
        parts.add newSym("gene")
        parts.add newSym(rest[1 .. ^1])
      else:
        parts.add newSym(rest)
      for i in 1 ..< value.body.len:
        parts.add value.body[i]
      let binding =
        if parts.len == 1: parts[0]
        else: newNode(newSym("path"), body = parts)
      result.found = true
      result.optional = optional
      result.callee = newNode(newSym("unquote"), body = @[binding])
      return
  if value.kind == vkNode and value.head.kind == vkSymbol and
      value.head.symVal == "msg" and
      value.body.len == 2 and value.body[1].kind == vkSymbol:
    let qualifier = stripDotQualifier(value.body[0])
    if qualifier.found:
      result.found = true
      result.optional = qualifier.optional
      result.callee = newNode(newSym("msg"),
        body = @[qualifier.qualifier, value.body[1]])

proc normalizeDotQualifiedPathMessage(value: Value): Value =
  ## `x/.Proto:msg` is tokenized as one qualified-message lexeme whose
  ## qualifier path contains the send marker. Split at the final send marker
  ## so earlier message stages, such as `.get`, stay in the receiver path.
  if value.kind != vkNode or value.head.kind != vkSymbol or
      value.head.symVal != "msg" or
      value.body.len != 2 or value.body[0].kind != vkNode or
      value.body[0].head.kind != vkSymbol or
      value.body[0].head.symVal != "path":
    return NIL
  let path = value.body[0].body
  var marker = -1
  var prefix: tuple[found, optional: bool, rest: string]
  for i in countdown(path.high, 1):
    if path[i].kind == vkSymbol:
      let name = path[i].symVal
      var candidate: tuple[found, optional: bool, rest: string]
      if name.len > 2 and name.startsWith("?~"):
        candidate = (true, true, name[2 .. ^1])
      elif name.len > 1 and name[0] == '~':
        candidate = (true, false, name[1 .. ^1])
      else:
        candidate = dotSendPrefix(name)
      if candidate.found:
        marker = i
        prefix = candidate
        break
  if marker < 1 or prefix.rest.len == 0 or prefix.rest[0] == '%':
    return NIL
  var receiverParts = newSeq[Value](marker)
  for i in 0 ..< marker:
    receiverParts[i] = path[i]
  let receiver =
    if receiverParts.len == 1: receiverParts[0]
    else: newNode(newSym("path"), body = receiverParts)
  var qualifierParts = newSeq[Value](path.len - marker)
  qualifierParts[0] = newSym(prefix.rest)
  for i in marker + 1 ..< path.len:
    qualifierParts[i - marker] = path[i]
  let qualifier =
    if qualifierParts.len == 1: qualifierParts[0]
    else: newNode(newSym("path"), body = qualifierParts)
  let callee = newNode(newSym("msg"), body = @[qualifier, value.body[1]])
  newNode(receiver,
          body = @[newSym(if prefix.optional: "?~" else: "~"), callee])

proc normalizeDotSend*(head: Value, props: PropTable, body: seq[Value],
                       meta: PropTable, immutable: bool): Value =
  let leading = dotSendDescriptor(head)
  if leading.found:
    var args: seq[Value]
    var callee = leading.callee
    if leading.computed:
      if body.len == 0:
        raise newException(ReadError,
          "computed message send .% expects an expression")
      callee = newNode(newSym("unquote"), body = @[body[0]])
      if body.len > 1: args = body[1 .. ^1]
    else:
      args = body
    return newNode(newSym(if leading.optional: "?~" else: "~"),
                   props = props, body = @[callee] & args, meta = meta,
                   immutable = immutable)
  if body.len > 0:
    let infix = dotSendDescriptor(body[0])
    if infix.found:
      var args: seq[Value]
      var callee = infix.callee
      if infix.computed:
        if body.len < 2:
          raise newException(ReadError,
            "computed message send .% expects an expression")
        callee = newNode(newSym("unquote"), body = @[body[1]])
        if body.len > 2: args = body[2 .. ^1]
      elif body.len > 1:
        args = body[1 .. ^1]
      return newNode(head, props = props,
                     body = @[newSym(if infix.optional: "?~" else: "~"),
                              callee] & args,
                     meta = meta, immutable = immutable)
  newNode(head, props, body, meta, immutable)

proc finishNodeSegment(head: Value, props: PropTable, body: seq[Value],
                       meta: PropTable, immutable: bool): Value =
  # Dot send syntax lowers to the existing canonical send node. Dispatch,
  # protocol resolution, TCO, and tooling consume one representation.
  normalizeDotSend(head, props, body, meta, immutable)

proc finishPipelineInitial(r: var Reader, head: Value, props: PropTable,
                           body: seq[Value], meta: PropTable,
                           tok: Token): Value =
  ## The incoming value is a single form, never an implicitly wrapped segment.
  ## `(a b -> f c)` would have to guess that `a b` means `(a b)`, which reads
  ## as a call the author never wrote; the explicit `((a b) -> f c)` says it.
  if body.len > 0 or props.len > 0 or meta.len > 0:
    r.raiseReadErrorAt(tok,
      "the value before '" & tok.lexeme & "' must be a single form; " &
      "wrap the call in its own parentheses")
  head

proc isDirectPipelineSlot(value: Value): bool =
  value.kind == vkSymbol and value.symVal == "_"

proc detectPipelineSlot*(head: Value, props: PropTable,
                         body: openArray[Value]): tuple[
                           slot: PipelineSlot, count: int] =
  result.slot = PipelineSlot(kind: pskDefault, index: -1)
  if head.isDirectPipelineSlot:
    result.slot = PipelineSlot(kind: pskHead, index: -1)
    inc result.count
  for i, item in body:
    if item.isDirectPipelineSlot:
      result.slot = PipelineSlot(kind: pskBody, index: i)
      inc result.count
  for name, value in props:
    if value.isDirectPipelineSlot:
      result.slot = PipelineSlot(kind: pskProp, index: -1, name: name)
      inc result.count

proc finishPipelineStage(r: var Reader, kind: PipelineStageKind,
                         head: Value, props: PropTable,
                         body: seq[Value], meta: PropTable,
                         loc: SourceLoc): PipelineStage =
  let detected = detectPipelineSlot(head, props, body)
  if detected.count > 1:
    raiseReadErrorAt(r.sourceName, loc.line, loc.col,
      "a pipeline stage accepts at most one direct '_' slot")
  PipelineStage(kind: kind, head: head, props: props, body: body, meta: meta,
                sourceLoc: loc, slot: detected.slot)

proc materializePipelineStage*(stage: PipelineStage, replacement: Value,
                               immutable = false): Value =
  let head =
    if stage.slot.kind == pskHead: replacement
    else: stage.head
  var props = initPropTable()
  for name, value in stage.props:
    if stage.slot.kind == pskProp and name == stage.slot.name:
      props[name] = replacement
    else:
      props[name] = value
  var body = newSeqOfCap[Value](stage.body.len +
    (if stage.slot.kind == pskDefault: 1 else: 0))
  if stage.slot.kind == pskDefault:
    body.add replacement
  for i, item in stage.body:
    if stage.slot.kind == pskBody and i == stage.slot.index:
      body.add replacement
    else:
      body.add item
  var meta = initPropTable()
  for name, value in stage.meta:
    meta[name] = value
  normalizeDotSend(head, props, body, meta, immutable)

proc geneMemberPath*(name: string): Value =
  ## `$name`, the reader's spelling for a `gene` root member (design §2.1).
  newNode(newSym("path"), body = @[newSym("gene"), newSym(name)])

proc materializeIterateCallback*(stage: PipelineStage, itemName: string,
                                 immutable = false): Value =
  ## The callback half of an iterate stage. Kept separate from its driver so
  ## the compiler can close over eagerly evaluated stage components without
  ## leaving those components in a long-lived module/REPL frame.
  let item = newSym(itemName)
  let call = materializePipelineStage(stage, item, immutable)
  if call.head.kind == vkNode and call.head.head.kind == vkSymbol and
      call.head.head.symVal == "fn" and call.props.len == 0 and
      call.body.len == 1 and call.body[0].bits == item.bits:
    # A direct lambda already is the required callback. Keeping it here also
    # lets profiles infer its parameter from the upstream item type.
    return call.head
  newNode(newSym("fn"), body = @[newList(@[item]), call])

proc materializeIterateDriver*(receiver, callback: Value): Value =
  ## Every `=>` is lazy, including the final stage. Consumers are explicit.
  # `to_stream` is the identity on a `Stream`, so this normalizes an unknown
  # receiver into the lazy tier without branching on its runtime kind.
  newNode(geneMemberPath("map"),
          body = @[newNode(geneMemberPath("to_stream"), body = @[receiver]),
                   callback])

proc materializeIterateStage*(stage: PipelineStage, receiver: Value,
                              itemName: string,
                              immutable = false): Value =
  let callback = materializeIterateCallback(stage, itemName, immutable)
  materializeIterateDriver(receiver, callback)

proc spreadSymbolOperand*(value: Value): Value =
  ## Only expression contexts interpret a suffixed symbol as a spread.
  if value.kind != vkSymbol or value.symVal.len <= 3 or
      not value.symVal.endsWith("..."):
    return NIL
  let name = value.symVal[0 .. ^4]
  if name.len > 1 and name[0] == '$':
    return desugarPath("gene/" & name[1 .. ^1])
  desugarPath(name)

proc isSpreadNode(value: Value): bool =
  value.kind == vkNode and value.head.kind == vkSymbol and
    value.head.symVal == "..." and value.body.len == 1 and
    value.props.len == 0 and value.meta.len == 0

proc needsIterateHoist(value: Value): bool =
  ## A binding read is an evaluation too. Backends may separately prove a
  ## particular immutable head safe to leave in place.
  case value.kind
  of vkNode: not value.isSpreadNode
  of vkSymbol, vkPipeline, vkList, vkMap, vkSet, vkHashMap: true
  else: false

proc hoistIterateStage*(stage: PipelineStage, freshName: proc(): string,
                       stableHead: proc(value: Value): bool = nil):
    tuple[stage: PipelineStage, hoisted: seq[(string, Value)]] =
  ## Replace every separately evaluated stage component with a name bound once
  ## outside the callback. `hoisted` lists those bindings in evaluation order.
  var lifted: seq[(string, Value)]

  proc lift(value: Value): Value =
    let operand = value.spreadSymbolOperand
    if operand.kind != vkNil:
      return newNode(newSym("..."), body = @[lift(operand)])
    if value.isSpreadNode:
      # The spread itself is call syntax, so only its operand is lifted.
      let inner = lift(value.body[0])
      if inner.bits == value.body[0].bits: return value
      return newNode(value.head, body = @[inner])
    if not value.needsIterateHoist: return value
    let name = freshName()
    lifted.add (name, value)
    newSym(name)

  let call = materializePipelineStage(stage, newSym("_"))
  result.stage = stage
  result.stage.head = call.head
  if not call.head.isDirectPipelineSlot and
      not (stableHead != nil and stableHead(call.head)):
    result.stage.head = lift(call.head)
  result.stage.body = @[]
  var argsStart = 0
  if call.body.len > 1 and call.body[0].kind == vkSymbol and
      call.body[0].symVal in ["~", "?~"]:
    argsStart = 2
    result.stage.body.add call.body[0]
    let message = call.body[1]
    if message.kind == vkSymbol:
      result.stage.body.add message
    elif message.kind == vkNode and message.head.kind == vkSymbol and
        message.head.symVal == "msg":
      # Static protocol names have identity in the web profile. Dynamic
      # protocol qualifiers are rejected by that profile's ordinary analysis.
      result.stage.body.add message
    elif message.kind == vkNode and message.head.kind == vkSymbol and
        message.head.symVal == "unquote":
      result.stage.body.add newNode(message.head,
        body = @[lift(message.body[0])])
    else:
      result.stage.body.add lift(message)
  result.stage.props = initPropTable()
  for key, value in call.props:
    result.stage.props[key] =
      if value.isDirectPipelineSlot or key in ["types", "protocol", "receiver"]: value
      else: lift(value)
  for i in argsStart ..< call.body.len:
    let value = call.body[i]
    result.stage.body.add(
      if value.isDirectPipelineSlot: value
      else: lift(value))
  result.stage.slot = detectPipelineSlot(result.stage.head,
    result.stage.props, result.stage.body).slot
  result.hoisted = lifted

proc pipelineFunctionForm*(pipeline: Value, parameterName: string): Value =
  let parameter = newSym(parameterName)
  let body = newPipeline(parameter, pipeline.pipelineStages,
                         pipeline.pipelineImmutable)
  newNode(newSym("fn"), body = @[newList(@[parameter]), body])

proc parseNode(r: var Reader, closing: TokenKind, immutable = false): Value =
  var head = NIL
  var props = initPropTable()
  var meta = initPropTable()
  var body = newSeq[Value]()

  var first = true
  var inPipe = false
  var inPipeline = false
  var pipelineFunction = false
  var pipelineInitial = NIL
  var pipelineStages: seq[PipelineStage]
  var pendingStageKind = pstCall
  var segmentLoc = SourceLoc()
  while true:
    r.skipDatumComments()
    let k = r.peekKind()
    if k == closing or k == tkEof: break
    let tok = r.peek()
    case tok.kind
    of tkCaret, tkCaretCaret, tkCaretBang:
      if not segmentLoc.hasSourceLoc:
        segmentLoc = sourceLoc(tok, r.sourceName)
      discard r.next()
      let keyTok = r.peek()
      let key = r.parsePropKey()
      var val: Value
      if tok.kind == tkCaretCaret:
        val = TRUE
      elif tok.kind == tkCaretBang:
        val = FALSE
      else:
        let afterKey = r.peekKind()
        if afterKey in {closing, tkRParen, tkRBracket, tkRBrace, tkEof,
                        tkCaret, tkCaretCaret, tkCaretBang, tkAt, tkAtAt, tkAtBang, tkComma, tkSemi,
                        tkTilde, tkArrow, tkFatArrow}:
          r.raiseReadErrorAt(keyTok,
            "property '^" & key & "' requires a value")
        val = r.parseForm()
      if props.hasKey(key) and r.options.rejectDuplicateProps:
        r.raiseReadErrorAt(keyTok, "duplicate property '^" & key & "'")
      props[key] = val
    of tkAt, tkAtAt, tkAtBang:
      if not segmentLoc.hasSourceLoc:
        segmentLoc = sourceLoc(tok, r.sourceName)
      if r.peek(1).kind != tkSymbol:
        discard r.next()
        let form = newSym(tok.lexeme)
        if first:
          head = form
          first = false
        else:
          body.add form
      else:
        discard r.next()
        let keyTok = r.peek()
        let key = r.parsePropKey()
        var val: Value
        if tok.kind == tkAtAt:
          val = TRUE
        elif tok.kind == tkAtBang:
          val = FALSE
        else:
          let afterKey = r.peekKind()
          if afterKey in {closing, tkRParen, tkRBracket, tkRBrace, tkEof,
                          tkCaret, tkCaretCaret, tkCaretBang, tkAt, tkAtAt, tkAtBang, tkComma, tkSemi,
                          tkTilde, tkArrow, tkFatArrow}:
            r.raiseReadErrorAt(keyTok,
              "meta property '@" & key & "' requires a value")
          val = r.parseForm()
        if r.options.rejectDuplicateProps and meta.hasKey(key):
          r.raiseReadErrorAt(keyTok, "duplicate meta property '@" & key & "'")
        meta[key] = val
    of tkSemi:
      # Pipe folding: (a; b) folds to ((a) b)
      if inPipeline:
        r.raiseReadErrorAt(tok,
          "cannot mix ';' head folding and '->'/'=>' value pipelines in one " &
          "form; nest one operation in its own parentheses")
      discard r.next()
      if first:
        r.raiseReadErrorAt(tok, "';' requires a preceding segment")
      let prevNode = finishNodeSegment(head, props, body, meta, immutable)
      head = prevNode
      props = initPropTable()
      meta = initPropTable()
      body = @[]
      segmentLoc = SourceLoc()
      first = false
      inPipe = true
    of tkArrow, tkFatArrow:
      if inPipe:
        r.raiseReadErrorAt(tok,
          "cannot mix ';' head folding and '->'/'=>' value pipelines in one " &
          "form; nest one operation in its own parentheses")
      if first:
        if inPipeline or props.len > 0 or meta.len > 0:
          r.raiseReadErrorAt(tok,
            "'" & tok.lexeme & "' requires a preceding pipeline segment")
        pipelineFunction = true
      elif not inPipeline:
        pipelineInitial = r.finishPipelineInitial(
          head, props, body, meta, tok)
      else:
        pipelineStages.add r.finishPipelineStage(
          pendingStageKind, head, props, body, meta, segmentLoc)
      discard r.next()
      inPipeline = true
      pendingStageKind =
        if tok.kind == tkFatArrow: pstIterate else: pstCall
      head = NIL
      props = initPropTable()
      meta = initPropTable()
      body = @[]
      segmentLoc = SourceLoc()
      first = true
    of tkComma:
      r.raiseReadErrorAt(tok,
        "unexpected ',': commas are only allowed as separators in lists and maps")
    else:
      if not segmentLoc.hasSourceLoc:
        segmentLoc = sourceLoc(tok, r.sourceName)
      let form = r.parseForm()
      if first:
        head = form
        first = false
      else:
        body.add form

  if r.peekKind() == tkEof:
    r.raiseReadIncomplete("unexpected EOF: unclosed '('")
  discard r.next()

  if inPipeline:
    if first:
      r.raiseReadError("a value pipeline requires a stage after its last " &
        "'->' or '=>'")
    pipelineStages.add r.finishPipelineStage(
      pendingStageKind, head, props, body, meta, segmentLoc)
    result =
      if pipelineFunction: newPipelineFunction(pipelineStages, immutable)
      else: newPipeline(pipelineInitial, pipelineStages, immutable)
  elif inPipe:
    result = finishNodeSegment(head, props, body, meta, immutable)
  else:
    result = finishNodeSegment(head, props, body, meta, immutable)

proc parseMap(r: var Reader, closing: TokenKind, immutable = false): Value =
  var items = initPropTable()
  while true:
    r.skipDatumComments()
    let k = r.peekKind()
    if k == closing or k == tkEof: break
    let tok = r.peek()
    if tok.kind == tkComma:
      r.raiseReadErrorAt(tok, "unexpected ',' in map")
    if tok.kind notin {tkCaret, tkCaretCaret, tkCaretBang}:
      r.raiseReadErrorAt(tok,
        "prop map entries must start with '^', '^^' or '^!'")
    discard r.next()
    let keyTok = r.peek()
    let key = r.parsePropKey()
    if tok.kind in {tkCaretCaret, tkCaretBang}:
      # `^^k` and `^!k` are flag sugar, same as in node props; they consume no
      # value.
      if r.options.rejectDuplicateProps and items.hasKey(key):
        r.raiseReadErrorAt(keyTok, "duplicate map property '^" & key & "'")
      items[key] = (if tok.kind == tkCaretCaret: TRUE else: FALSE)
      r.skipDatumComments()
      if r.peekKind() == tkComma: discard r.next()
      continue
    var val: Value
    if r.peekKind() == tkColon:
      discard r.next()
    let afterKey = r.peekKind()
    if afterKey in {closing, tkRParen, tkRBracket, tkRBrace, tkEof,
                    tkCaret, tkCaretCaret, tkCaretBang, tkAt, tkAtAt, tkAtBang, tkComma, tkSemi}:
      r.raiseReadErrorAt(keyTok,
        "map property '^" & key & "' requires a value")
    val = r.parseForm()
    if r.options.rejectDuplicateProps and items.hasKey(key):
      r.raiseReadErrorAt(keyTok, "duplicate map property '^" & key & "'")
    items[key] = val
    r.skipDatumComments()
    if r.peekKind() == tkComma: discard r.next()
  if r.peekKind() == tkEof:
    r.raiseReadIncomplete("unexpected EOF: unclosed '{'")
  discard r.next()
  result = newMap(items, immutable)

proc parseHashMap(r: var Reader): Value =
  var entries: seq[HashMapEntry]
  while true:
    r.skipDatumComments()
    let k = r.peekKind()
    if k == tkEof: break
    if k == tkRBrace:
      if r.peek(1).kind == tkRBrace:
        break
      r.raiseReadIncomplete("unexpected EOF: unclosed '{{'")
    if k == tkComma:
      r.raiseReadErrorAt(r.peek(), "unexpected ',' in map")
    let key = r.parseForm()
    if r.peekKind() != tkColon:
      r.raiseReadError("general map entries require ':' between key and value")
    discard r.next()
    if r.peekKind() in {tkRBrace, tkEof}:
      r.raiseReadError("general map entry requires a value")
    let val = r.parseForm()
    entries.add HashMapEntry(key: key, val: val)
    r.skipDatumComments()
    if r.peekKind() == tkComma: discard r.next()
  if r.peekKind() == tkEof:
    r.raiseReadIncomplete("unexpected EOF: unclosed '{{'")
  discard r.next()
  discard r.next()
  result = newHashMap(entries)

proc read*(src: string, sourceName = "",
           options: ReadOptions = ReadOptions()): Value

proc readInterpolationForm(src, sourceName: string, line, col, startDepth: int,
                           options: ReadOptions,
                           locs: var Table[uint64, SourceLoc],
                           wraps: var Table[uint64, WrapSyntax]): Value =
  var inner = initReader(src, sourceName, options)
  inner.line = line
  inner.col = col
  inner.parseDepth = startDepth
  inner.tokenize()
  inner.skipDatumComments()
  result = if inner.peekKind() == tkEof: NIL else: inner.parseForm()
  for key, loc in inner.locs:
    locs[key] = loc
  for key, syntax in inner.wraps:
    wraps[key] = syntax

proc parseInterpolatedParts(parts: seq[InterpPart], sourceName: string,
                            startDepth: int, options: ReadOptions,
                            locs: var Table[uint64, SourceLoc],
                            wraps: var Table[uint64, WrapSyntax]): Value =
  var body = newSeqOfCap[Value](parts.len)
  for part in parts:
    case part.kind
    of ipText:
      body.add newStr(part.text)
    of ipExpr:
      body.add readInterpolationForm(part.text, sourceName, part.line, part.col,
                                     startDepth, options, locs, wraps)
  newNode(geneMemberPath("to_str"), body = body)

proc parseWrapOperand(r: var Reader, marker: Token, label: string): Value =
  r.skipDatumComments()
  if r.peekKind() == tkComma:
    r.raiseReadErrorAt(r.peek(),
      "unexpected ',': commas are only allowed as separators in lists and maps")
  if r.peekKind() == tkEof:
    raiseReadIncompleteAt(r.sourceName, marker.line, marker.col,
      "#@ requires " & label, r.context.snapshot(r.sourceName))
  if r.peekKind() in {tkRParen, tkRBracket, tkRBrace, tkCaret, tkCaretCaret,
      tkCaretBang,
      tkAt, tkAtAt, tkAtBang, tkColon, tkSemi, tkArrow, tkFatArrow, tkDotDotDot}:
    r.raiseReadErrorAt(r.peek(), "#@ requires " & label &
      "; use parentheses for multiple arguments or named properties")
  r.parseForm()

proc parseForm(r: var Reader): Value =
  r.skipDatumComments()
  let tok = r.next()
  if r.options.maxDepth > 0 and r.parseDepth > r.options.maxDepth:
    r.raiseReadErrorAt(tok, "reader max_depth exceeded (" &
                       $r.options.maxDepth & ")")
  let contextDepth = r.context.depth
  inc r.parseDepth
  defer:
    dec r.parseDepth
    if r.context.depth != contextDepth:
      r.restoreReadContext(contextDepth)
  template finish(value: Value): untyped =
    let parsed = value
    if tok.kind in {tkLParen, tkLBracket, tkLBrace, tkHashMapStart,
                    tkHashLParen, tkHashLBracket, tkHashLBrace}:
      # Each compound parser has just consumed its final closing token.
      # Use that token, not the opener or a nested form's closing position.
      let closing = r.tokens[r.tokIdx - 1]
      # In streaming mode an unrelated next token could be arbitrarily long
      # or incomplete. Only an adjacent path or message needs token lookahead.
      let suffix =
        if r.readChunk == nil or r.tokIdx < r.tokens.len or
            (r.hasByte(r.pos) and r.src[r.pos] in {'/', '.', '?'}):
          r.peek()
        else: Token(kind: tkEof)
      if suffix.kind == tkSymbol and suffix.line == closing.line and
          suffix.col == closing.col + 1:
        if suffix.lexeme.startsWith("/") and suffix.lexeme notin ["/", "//"]:
          r.raiseReadErrorAt(suffix,
            "a path cannot follow '" & closing.lexeme &
            "' without whitespace; use a Path call (/a (g)) or bind the value first")
        if dotSendPrefix(suffix.lexeme).found or suffix.lexeme.startsWith("?."):
          r.raiseReadErrorAt(suffix,
            "a message cannot follow '" & closing.lexeme &
            "' without whitespace; write ((g) .size)")
    r.recordSourceLoc(parsed, tok)
    return parsed
  case tok.kind
  of tkInt:
    if tok.lexeme.isHexIntLexeme:
      finish newIntFromHex(tok.lexeme)
    finish newIntFromDecimal(tok.lexeme)
  of tkFloat: finish newFloat(parseFloat(tok.lexeme))
  of tkString: finish newStr(tok.lexeme)
  of tkBytes: finish r.parseBytesLiteral(tok.lexeme)
  of tkRegex: finish newRegex(tok.lexeme, tok.flags)
  of tkDate, tkTime, tkDateTime: finish r.parseTemporalLiteral(tok.kind, tok.lexeme)
  of tkChar: finish newChar(runeAt(tok.lexeme, 0))
  of tkSymbol:
    case tok.lexeme
    of "true": finish TRUE
    of "false": finish FALSE
    of "nil": finish NIL
    else:
      let lex = tok.lexeme
      if lex == "?~":
        r.raiseReadErrorAt(tok,
          "'?~' message sends were removed; use '?.message'")
      let colonAt = qualifiedMessageSplit(lex)
      if lex.startsWith("/") and colonAt > 0:
        # A leading slash always denotes a Path value. `/.P:m` is a Path
        # message segment, while `P:m` without the slash is a message value.
        finish desugarPath(lex, r.sourceName, tok.line, tok.col)
      if colonAt > 0 and '/' notin lex[colonAt + 1 .. ^1]:
        # `Proto:msg` names a message. This is its own node, not `(path P m)`:
        # `/` selects a member and `:` names a message, and the two have to be
        # told apart to give a message value in *value* position a different
        # compilation from a member selection (design §3, decisions 2/4/5).
        # The qualifier may itself be a path: `ns/Proto:msg` names the message
        # `msg` of the protocol reached at `ns/Proto`. Only the last segment is
        # the message name, so `:` still splits exactly once.
        let message = newNode(newSym("msg"),
          body = @[desugarPath(lex[0 ..< colonAt], r.sourceName,
                               tok.line, tok.col),
                   newSym(lex[colonAt + 1 .. ^1])])
        let pathSend = normalizeDotQualifiedPathMessage(message)
        finish (if pathSend.kind == vkNil: message else: pathSend)
      if lex.len > 1 and lex[^1] == '/' and lex != "//":
        # `a/"x"/b`, `a/#"re"`, `a/(f)`: a literal glued after `/` used to be
        # read as a separate form, silently dropping the rest of the path.
        let following = r.peek()
        # `ns/[a b]` is the import list syntax, so `[` and `{` stay legal here.
        if following.line == tok.line and following.col == tok.col + lex.len and
            following.kind in {tkString, tkBytes, tkRegex, tkInt, tkFloat,
                               tkChar, tkDate, tkTime, tkDateTime, tkLParen}:
          r.raiseReadErrorAt(following,
            "a value cannot be glued into a path after '/'; bind it and " &
            "splice it (a/%x), or build the path with (Path ...)")
      # A rest binding, spread, or template splice shares the same spelling.
      if lex.endsWith("..."): finish newSym(lex)
      finish desugarPath(lex, r.sourceName, tok.line, tok.col)
  of tkGeneMember:
    # `$x` / `$str/join` select from the `gene` root, which cannot be shadowed.
    if tok.lexeme.endsWith("..."):
      finish newSym("$" & tok.lexeme)
    finish desugarPath("gene/" & tok.lexeme, r.sourceName, tok.line, tok.col)
  of tkWrap:
    let head = r.parseWrapOperand(tok, "a head and an argument")
    let argument = r.parseWrapOperand(tok, "an argument after its head")
    let wrapped = finishNodeSegment(head, initPropTable(), @[argument],
                                    initPropTable(), false)
    r.wraps[wrapped.bits] = WrapSyntax(head: head, argument: argument,
                                      expanded: wrapped)
    finish wrapped
  of tkRef, tkDeref:
    let nameTok = r.next()
    if nameTok.kind == tkEof:
      r.raiseReadIncomplete("unexpected end of input")
    var validName = nameTok.kind == tkSymbol and nameTok.lexeme.len > 0 and
      nameTok.lexeme[0] in {'a'..'z', '_'}
    if validName:
      for c in nameTok.lexeme:
        if c notin {'a'..'z', '0'..'9', '_'}:
          validName = false
          break
    if not validName:
      r.raiseReadErrorAt(nameTok,
        tok.lexeme & " name must be a simple snake_case symbol")
    let name = newSym(nameTok.lexeme)
    if tok.kind == tkRef:
      let value = r.parseForm()
      finish newNode(newSym("#Ref"), body = @[name, value])
    finish newNode(newSym("#Deref"), body = @[name])
  of tkLParen:
    r.pushReadContext(tok)
    finish r.parseNode(tkRParen)
  of tkLBracket:
    r.pushReadContext(tok)
    finish r.parseList(tkRBracket)
  of tkLBrace:
    r.pushReadContext(tok)
    finish r.parseMap(tkRBrace)
  of tkHashMapStart:
    r.pushReadContext(tok)
    finish r.parseHashMap()
  of tkHashLParen:
    r.pushReadContext(tok)
    finish r.parseNode(tkRParen, immutable = true)
  of tkHashLBracket:
    r.pushReadContext(tok)
    finish r.parseList(tkRBracket, immutable = true)
  of tkHashLBrace:
    r.pushReadContext(tok)
    finish r.parseMap(tkRBrace, immutable = true)
  of tkBacktick:
    let inner = r.parseForm()
    finish newNode(newSym("quasiquote"), body = @[inner])
  of tkPercent:
    let inner = r.parseForm()
    finish newNode(newSym("unquote"), body = @[inner])
  of tkCaret: finish newSym("^")
  of tkCaretCaret: finish newSym("^^")
  of tkCaretBang:
    # Outside a node or map there is no property to set. The usual way to get
    # here is a parameter list, which declares `^name` and takes no flag form.
    r.raiseReadErrorAt(tok,
      "'^!' sets a property to false and is only valid inside a node or " &
      "map; in a parameter list declare '^name' with a default instead")
  of tkAt: finish newSym("@")
  of tkAtAt: finish newSym("@@")
  of tkAtBang: finish newSym("@!")
  of tkColon: finish newSym(":")
  of tkEqual: finish newSym("=")
  of tkComma:
    r.raiseReadErrorAt(tok,
      "unexpected ',': commas are only allowed as separators in lists and maps")
  of tkTilde:
    r.raiseReadErrorAt(tok,
      "spaced '~' has no meaning; '->' is the value-pipeline delimiter and " &
      "'.message' is the send surface")
  of tkArrow, tkFatArrow:
    r.raiseReadErrorAt(tok,
      "'" & tok.lexeme & "' is a value-pipeline delimiter and is only valid " &
      "between segments of one parenthesized form")
  of tkDotDotDot: finish newSym("...")
  of tkDollar:
    let s = r.next()
    if s.interpId > 0:
      let parts = move(r.interpParts[int(s.interpId) - 1])
      finish parseInterpolatedParts(parts, r.sourceName, r.parseDepth,
                                    r.options, r.locs, r.wraps)
    finish newNode(geneMemberPath("to_str"),
                   body = (if s.lexeme.len > 0: @[newStr(s.lexeme)] else: @[]))
  of tkRParen, tkRBracket, tkRBrace:
    r.raiseReadErrorAt(tok, "unexpected closing delimiter '" & tok.lexeme & "'")
  of tkEof:
    r.raiseReadIncomplete("unexpected end of input")
  else: finish NIL

proc read*(src: string, sourceName = "",
           options: ReadOptions = ReadOptions()): Value =
  var r = initReader(src, sourceName, options)
  r.tokenize()
  r.skipDatumComments()
  if r.peekKind() == tkEof: return NIL
  return r.parseForm()

proc readAllWithLocs*(src: string, sourceName = "",
                      options: ReadOptions = ReadOptions()): SourceUnit =
  ## Read all top-level forms from src (program = { form }).
  var r = initReader(src, sourceName, options)
  r.tokenize()
  while true:
    r.skipDatumComments()
    if r.peekKind() == tkEof: break
    let before = r.peek()
    let form = r.parseForm()
    result.forms.add form
    result.formLocs.add before.sourceLoc(sourceName)
  result.sourceName = sourceName
  result.locs = r.locs
  result.wraps = move(r.wraps)
  # Moved, not copied: `initReader` already took a copy of the text and the
  # reader is finished with it here, so carrying the source on the unit costs
  # nothing beyond the copy the read already paid for. Assigning `src` instead
  # measured a consistent ~2.3% loss on `reader.web_demo.read_all`.
  result.source = move(r.src)

proc readAll*(src: string, sourceName = "",
              options: ReadOptions = ReadOptions()): seq[Value] =
  ## Read all top-level forms from src (program = { form }).
  readAllWithLocs(src, sourceName, options).forms

proc readNextForm*(r: var Reader, source: proc(): string {.closure.}):
    tuple[has: bool, value: Value, loc: SourceLoc] =
  ## Pull just enough input for the next form. The caller supplies a chunk
  ## reader per pull, so a retained parser cannot retain the source resource.
  r.readChunk = source
  defer: r.readChunk = nil
  r.recordStart = r.discardedBytes + r.pos
  r.skipDatumComments()
  let token = r.peek()
  if token.kind == tkEof:
    return
  result = (true, r.parseForm(), token.sourceLoc(r.sourceName))
  if r.tokIdx == r.tokens.len:
    r.tokens.setLen(0)
  else:
    r.tokens = r.tokens[r.tokIdx .. ^1]
  r.tokIdx = 0
  r.locs.clear()
  r.wraps.clear()
  r.compactInput()
