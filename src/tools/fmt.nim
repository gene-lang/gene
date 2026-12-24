## Human-friendly source formatter for `gene fmt`.
##
## Unlike the canonical printer (printer.nim — one line per form, fully
## desugared, used by `gene parse` and serde), this module targets people:
##
## - forms wrap at a max width with 2-space indentation and special-form
##   aware layouts (fn/if/match/type/... bodies indent under a head line);
## - reader sugar prints back as sugar: slash paths (`a/b`), quasiquote
##   (`` `x ``) / unquote (`%x`), and `gene/to_str` calls as `$"a${b}c"`;
## - strings containing newlines print as raw multiline strings;
## - comments and blank lines BETWEEN top-level forms are preserved; a form
##   whose span contains interior comments is emitted verbatim (the reader
##   drops comments, so reformatting such a form would delete them).
##
## Formatted output preserves the meaning of the input. Legacy executable
## file imports with a standalone selection vector are printed flat.

import std/[strutils, tables]
import ../gene/[clause_syntax, import_syntax, reader, types, printer]
import ./lsp/analysis as span
import ./source_index

const MaxWidth = 100

# ---------------------------------------------------------------------------
# Raw-span helpers (comment detection + form extents in the original text)
# ---------------------------------------------------------------------------

proc skipStringRaw(src: string, start: int): int =
  var i = start
  if src.continuesWith("\"\"\"", i):
    i += 3
    while i < src.len:
      if src.continuesWith("\"\"\"", i): return i + 3
      inc i
    return src.len
  inc i
  while i < src.len:
    case src[i]
    of '\\': i += 2
    of '"': return i + 1
    else: inc i
  src.len

proc hasInteriorComment(src: string, a, b: int): bool =
  ## Any `# ...` / `#< >#` / `#_` comment strictly inside [a, b)?
  var i = a
  while i < b and i < src.len:
    case src[i]
    of '"': i = skipStringRaw(src, i)
    of '$':
      if i + 1 < src.len and src[i + 1] == '"':
        let endIdx = span.skipInterpolatedString(src, i + 1)
        # Preserve interior comments inside `${...}` / `$(...)` expressions too.
        var j = i + (if src.continuesWith("\"\"\"", i + 1): 4 else: 2)
        let stop = min(endIdx, b)
        while j < stop:
          if src[j] == '\\':
            j += 2
          elif src[j] == '$' and j + 1 < stop and src[j + 1] in {'{', '('}:
            let closeExpr = span.matchingCloseOffset(src, j + 1)
            if hasInteriorComment(src, j + 2, min(closeExpr - 1, stop)):
              return true
            j = closeExpr
          else:
            inc j
        i = endIdx
      else: inc i
    of '\'':
      # char literal: skip up to closing quote on the same line
      var j = i + 1
      if j < src.len and src[j] == '\\': inc j
      while j < src.len and src[j] notin {'\'', '\n'}: inc j
      i = (if j < src.len and src[j] == '\'': j + 1 else: i + 1)
    of '#':
      if i + 1 < src.len and src[i + 1] == '"': i = skipStringRaw(src, i + 1)
      elif i + 1 < src.len and src[i + 1] == 'B':
        # #B# / #B16# / #B64# byte literal; its '#' is not a comment start.
        let e = span.hashBytesLiteralEnd(src, i)
        i = (if e > 0: e else: i + 1)
      elif i + 1 < src.len and src[i + 1] in {'(', '[', '{'}: inc i
      elif i + 1 < src.len and src[i + 1] == '@': i += 2
      else:
        # Reserved '#' forms are read errors in the reader; this raw span
        # helper stays error-tolerant and treats them like comments.
        return true
    else: inc i
  false

proc formSpan(src: string, startOff: int): int =
  ## Offset just past a top-level form starting at startOff.
  var i = startOff
  while i < src.len and src[i] in {'`', '%'}: inc i
  if i < src.len and src[i] in {'(', '[', '{'}:
    return span.matchingCloseOffset(src, i)
  if i + 1 < src.len and src[i] == '#' and src[i + 1] in {'(', '[', '{'}:
    return span.matchingCloseOffset(src, i)
  if i + 1 < src.len and src[i] == '$' and src[i + 1] == '"':
    return span.skipInterpolatedString(src, i + 1)
  if i + 1 < src.len and src[i] == '#' and src[i + 1] == '"':
    i = skipStringRaw(src, i + 1)
    while i < src.len and src[i] in {'A'..'Z', 'a'..'z'}: inc i
    return i
  if i < src.len and src[i] == '"':
    return skipStringRaw(src, i)
  if i < src.len and src[i] == '\'':
    var j = i + 1
    if j < src.len and src[j] == '\\': inc j
    while j < src.len and src[j] notin {'\'', '\n', '\r'}: inc j
    return (if j < src.len and src[j] == '\'': j + 1 else: src.len)
  while i < src.len and src[i] notin {'(', ')', '[', ']', '{', '}', ' ',
      '\t', '\n', '\r', ',', ';', '"'}:
    inc i
  i

# ---------------------------------------------------------------------------
# Sugar-aware single-line rendering
# ---------------------------------------------------------------------------

proc formattingView(value: Value, wraps: Table[uint64, WrapSyntax]): Value =
  ## A source-only rendering tree. Never mutate the canonical reader result or
  ## put a spelling marker into runtime metadata. Captured operands also retain
  ## #@ around forms normalized by the ordinary reader, such as message sends.
  if wraps.len == 0: return value
  if wraps.hasKey(value.bits):
    let syntax = wraps[value.bits]
    return newNode(newSym("#@"), body = @[
      formattingView(syntax.head, wraps), formattingView(syntax.argument, wraps)])
  case value.kind
  of vkNode:
    var props, meta = initPropTable()
    var body: seq[Value]
    for key, item in value.props: props[key] = formattingView(item, wraps)
    for key, item in value.meta: meta[key] = formattingView(item, wraps)
    for item in value.body: body.add formattingView(item, wraps)
    newNode(formattingView(value.head, wraps), props, body, meta,
            immutable = value.nodeImmutable)
  of vkList:
    var items: seq[Value]
    for item in value.listItems: items.add formattingView(item, wraps)
    newList(items, value.listImmutable)
  of vkMap:
    var entries = initPropTable()
    for key, item in value.mapEntries: entries[key] = formattingView(item, wraps)
    newMap(entries, value.mapImmutable)
  of vkHashMap:
    var entries: seq[HashMapEntry]
    for entry in value.hashMapEntries:
      entries.add HashMapEntry(key: formattingView(entry.key, wraps),
                               val: formattingView(entry.val, wraps))
    newHashMap(entries)
  of vkPipeline:
    var stages: seq[PipelineStage]
    for stage in value.pipelineStages:
      var copied = stage
      copied.head = formattingView(stage.head, wraps)
      copied.props = initPropTable()
      copied.meta = initPropTable()
      copied.body = @[]
      for key, item in stage.props: copied.props[key] = formattingView(item, wraps)
      for key, item in stage.meta: copied.meta[key] = formattingView(item, wraps)
      for item in stage.body: copied.body.add formattingView(item, wraps)
      stages.add copied
    newPipeline(formattingView(value.pipelineInitial, wraps), stages,
                value.pipelineImmutable)
  else:
    value

proc oneLine(v: Value): string

proc isSym(v: Value, s: string): bool =
  v.kind == vkSymbol and v.symVal == s

proc pathSegment(v: Value): string =
  ## "" when the segment cannot ride in a slash path.
  case v.kind
  of vkSymbol:
    if '/' in v.symVal or v.symVal.len == 0:
      ""
    elif v.symVal.len > 2 and v.symVal.startsWith("?~"):
      "?." & v.symVal[2 .. ^1]
    elif v.symVal.len > 1 and v.symVal[0] == '~':
      "." & v.symVal[1 .. ^1]
    else:
      v.symVal
  of vkInt: print(v)
  of vkNode:
    if v.head.isSym("unquote") and v.body.len == 1 and v.props.len == 0:
      let inner = pathSegment(v.body[0])
      if inner.len > 0: "%" & inner else: ""
    else: ""
  else: ""

proc resugarPath(v: Value): string =
  ## (path a b c) -> a/b/c, or "" when any segment resists.
  if v.props.len > 0 or v.meta.len > 0 or v.body.len < 2: return ""
  var parts: seq[string]
  for item in v.body:
    let seg = pathSegment(item)
    if seg.len == 0: return ""
    parts.add seg
  # `(path gene x ...)` is what `$x` reads as, so print the sugar back —
  # otherwise a formatted file would no longer round-trip (design §2.1).
  if parts.len >= 2 and parts[0] == "gene":
    return "$" & parts[1 .. ^1].join("/")
  parts.join("/")

proc resugarInterp(v: Value): string =
  ## ($to_str "a" b "c") -> $"a${b}c", or "" when unsafe. A literal `${` or
  ## `$(` is written `\${` or `\$(`, so it does not re-parse as interpolation.
  if v.props.len > 0 or v.meta.len > 0 or v.body.len == 0: return ""
  var sawStr = false
  for item in v.body:
    if item.kind == vkString:
      sawStr = true
      if '\n' in item.strVal or '\r' in item.strVal or '\0' in item.strVal: return ""
  if not sawStr: return ""
  var sb = "$\""
  proc startsOpening(index: int): bool =
    ## Whether the text from part `index` on starts with a `{` or a `(`.
    for i in index ..< v.body.len:
      if v.body[i].kind != vkString: return false
      if v.body[i].strVal.len > 0: return v.body[i].strVal[0] in {'{', '('}
  for index, item in v.body:
    if item.kind == vkString:
      let text = item.strVal
      for i, ch in text:
        case ch
        of '$':
          # The last `$` of a part may meet the text of a following part.
          let opens =
            if i + 1 < text.len: text[i + 1] in {'{', '('}
            else: startsOpening(index + 1)
          sb.add(if opens: "\\$" else: "$")
        of '"': sb.add "\\\""
        of '\\': sb.add "\\\\"
        else: sb.add ch
    else:
      let expression = oneLine(item)
      if '\n' in expression:
        return ""
      sb.add "${" & expression & "}"
  sb.add '"'
  sb

proc declarationPrefixCount(head: string, body: openArray[Value]): int =
  ## Body items which conventionally precede declaration props/meta. Runtime
  ## nodes store props separately, so their original source position is not
  ## available after reading; the formatter chooses the language convention.
  case head
  of "mod", "ns", "enum", "protocol":
    if body.len > 0 and body[0].kind == vkSymbol: 1 else: 0
  of "type":
    if body.len == 0 or body[0].kind != vkSymbol:
      return 0
    if body.len >= 3 and body[1].isSym(":"): 3 else: 1
  of "fn", "asm", "macro", "message", "ctor":
    var n = 0
    if head != "ctor" and n < body.len and body[n].kind == vkSymbol: inc n
    if n < body.len and body[n].kind == vkList: inc n
    if n + 1 < body.len and body[n].isSym(":"): n += 2
    n
  of "derive":
    if body.len > 0 and body[0].kind == vkList: 1 else: 0
  else:
    0

proc headerBodyCount(head: string, body: openArray[Value]): int =
  ## Number of positional items kept on the opening line of a broken form.
  case head
  of "if", "if_not", "while", "match", "case", "let", "var", "const", "set",
     "spawn":
    1
  of "for", "map_for", "repeat":
    if body.len >= 3 and body[1].isSym("in"): 3 else: 1
  of "if_present":
    # The name and the tested expression stay on the opening line.
    2
  of "impl":
    if body.len >= 3 and body[1].isSym("for"): 3 else: 1
  of "do", "try", "loop", "supervisor":
    0
  of "fn", "asm", "macro", "message", "ctor", "mod", "ns", "type",
     "enum", "protocol":
    declarationPrefixCount(head, body)
  else:
    # Message send keeps `x .msg` on the head line.
    if body.len >= 2 and (body[0].isSym("~") or body[0].isSym("?~")): 2
    else: 0

proc attributePrefixCount(v: Value, head: string): int =
  result = declarationPrefixCount(head, v.body)
  # Data nodes conventionally place metadata after a leading symbolic name.
  if result == 0 and v.meta.len > 0 and v.body.len > 0 and
      v.body[0].kind == vkSymbol:
    result = 1

proc addProps(sb: var string, props: PropTable, sigil: string) =
  for rawKey, val in props:
    # Only `^` props have a quoted-key spelling; `@` meta keys print as is.
    let k = if sigil == "^": propKeyText(rawKey) else: rawKey
    sb.add ' '
    if val.kind == vkBool:
      sb.add sigil & (if val.boolVal: sigil else: "!") & k
    else:
      sb.add sigil & k & " " & oneLine(val)

proc joinItems(items: openArray[Value]): string =
  ## Space-joined, with `^` / `@` glued to the following key.
  var sb = ""
  var glueNext = false
  for item in items:
    if item.isSym("^") or item.isSym("@"):
      if sb.len > 0: sb.add ' '
      sb.add oneLine(item)
      glueNext = true
    else:
      if sb.len > 0 and not glueNext: sb.add ' '
      sb.add oneLine(item)
      glueNext = false
  sb

proc paramListIndex(v: Value): int =
  ## Index of the parameter list in `v.body`, or -1 when `v` is not a
  ## callable declaration with a parameter vector.
  if v.kind != vkNode or v.nodeImmutable:
    return -1
  if v.head.kind == vkSymbol:
    case v.head.symVal
    of "fn", "asm":
      if v.body.len >= 2 and v.body[0].kind == vkSymbol and v.body[1].kind == vkList:
        return 1
      if v.body.len >= 1 and v.body[0].kind == vkList:
        return 0
    of "macro", "message":
      if v.body.len >= 2 and v.body[0].kind == vkSymbol and v.body[1].kind == vkList:
        return 1
    of "ctor", "derive":
      if v.body.len >= 1 and v.body[0].kind == vkList:
        return 0
    else:
      discard
  elif v.head.kind == vkNode and v.head.head.isSym("path") and
      v.head.body.len == 2 and v.head.body[0].isSym("ffi") and
      v.head.body[1].kind == vkSymbol and
      v.head.body[1].symVal in ["fn", "callback", "signature"]:
    if v.body.len >= 2 and v.body[0].kind == vkSymbol and v.body[1].kind == vkList:
      return 1
  -1

proc formatParamName(v: Value): string =
  if v.kind == vkNode and v.head.isSym("msg") and
      v.props.len == 0 and v.meta.len == 0 and not v.nodeImmutable and
      v.body.len == 2 and
      v.body[0].kind == vkSymbol and v.body[1].kind == vkSymbol:
    return v.body[0].symVal & ":" & v.body[1].symVal
  oneLine(v)

proc formatParamList(v: Value): string =
  ## Format a parameter vector with `, ` separating parameters.
  if v.kind != vkList:
    return oneLine(v)
  let items = v.listItems
  var params: seq[string]
  var i = 0
  while i < items.len:
    var part = ""
    if items[i].isSym("^") or items[i].isSym("^^"):
      part = items[i].symVal
      inc i
      if i < items.len:
        part.add formatParamName(items[i])
        let isMacroPatternAlias =
          items[i].kind == vkSymbol and items[i].symVal.endsWith(":") and
          items[i].symVal.len > 1 and
          i + 1 < items.len and items[i + 1].kind in {vkList, vkMap, vkNode}
        inc i
        if isMacroPatternAlias:
          part.add oneLine(items[i])
          inc i
    else:
      part = oneLine(items[i])
      inc i
    while i < items.len and (items[i].isSym(":") or items[i].isSym("=")):
      let marker = items[i].symVal
      inc i
      if i < items.len:
        part.add " " & marker & " " & oneLine(items[i])
        inc i
      else:
        part.add " " & marker
    params.add part
  (if v.listImmutable: "#[" else: "[") & params.join(", ") & "]"

proc sendDescriptor(callee: Value, optional: bool): string =
  result = if optional: "?." else: "."
  if callee.kind == vkNode and callee.head.isSym("msg") and
      callee.body.len == 2 and callee.body[1].kind == vkSymbol:
    let qualifier =
      if callee.body[0].kind == vkNode and callee.body[0].head.isSym("path"):
        let path = resugarPath(callee.body[0])
        if path.len > 0: path else: oneLine(callee.body[0])
      else:
        oneLine(callee.body[0])
    result.add qualifier & ":" & callee.body[1].symVal
  elif callee.kind == vkNode and callee.head.isSym("unquote") and
      callee.body.len == 1:
    result.add '%'
    if callee.body[0].kind == vkSymbol:
      result.add callee.body[0].symVal
    else:
      result.add oneLine(callee.body[0])
  elif callee.kind == vkSymbol:
    result.add callee.symVal
  else:
    result.add '%' & oneLine(callee)

proc sendParts(v: Value): tuple[found, leading, optional: bool,
                                  receiver, callee: Value, argsStart: int] =
  if v.kind != vkNode:
    return
  if v.head.kind == vkSymbol and v.head.symVal in ["~", "?~"] and
      v.body.len > 0:
    return (true, true, v.head.symVal == "?~", NIL, v.body[0], 1)
  if v.body.len > 1 and v.body[0].kind == vkSymbol and
      v.body[0].symVal in ["~", "?~"]:
    return (true, false, v.body[0].symVal == "?~", v.head, v.body[1], 2)

proc sendOneLine(v: Value): string =
  let send = sendParts(v)
  if not send.found:
    return
  # Qualified path sends read back as ordinary send nodes. Restore their
  # preferred spelling when it preserves the complete reader value. Bare
  # path sends already pass through resugarPath below.
  if not send.leading and not send.optional and not v.nodeImmutable and
      v.body.len == send.argsStart and v.props.len == 0 and v.meta.len == 0 and
      send.callee.kind == vkNode and send.callee.head.isSym("msg"):
    var receiver = ""
    if send.receiver.kind == vkSymbol and not send.receiver.isSym("super"):
      receiver = send.receiver.symVal
    elif send.receiver.kind == vkNode and send.receiver.head.isSym("path"):
      receiver = resugarPath(send.receiver)
    if receiver.len > 0:
      let short = receiver & "/" & sendDescriptor(send.callee, false)
      try:
        let parsed = readAll(short)
        if parsed.len == 1 and print(parsed[0]) == print(v):
          return short
      except ReadError:
        discard
  result = if v.nodeImmutable: "#(" else: "("
  if not send.leading:
    result.add oneLine(send.receiver)
    addProps(result, v.meta, "@")
    addProps(result, v.props, "^")
    result.add ' '
  result.add sendDescriptor(send.callee, send.optional)
  if send.leading:
    addProps(result, v.meta, "@")
    addProps(result, v.props, "^")
  if v.body.len > send.argsStart:
    result.add ' ' & joinItems(v.body[send.argsStart .. ^1])
  result.add ')'

proc renderPipelineStage(stage: seq[Value]): string =
  if stage.len >= 2 and stage[0].kind == vkSymbol and
      stage[0].symVal in ["~", "?~"]:
    result = sendDescriptor(stage[1], stage[0].symVal == "?~")
    if stage.len > 2:
      result.add ' ' & joinItems(stage[2 .. ^1])
  else:
    result = joinItems(stage)

proc valuePipelineStageLine(stage: PipelineStage): string =
  result = oneLine(stage.head)
  addProps(result, stage.meta, "@")
  addProps(result, stage.props, "^")
  if stage.body.len > 0:
    result.add ' ' & joinItems(stage.body)

proc valuePipelineOneLine(value: Value): string =
  result = if value.pipelineImmutable: "#(" else: "("
  let isFunction = value.pipelineIsFunction
  if not isFunction:
    result.add oneLine(value.pipelineInitial)
  for i, stage in value.pipelineStages:
    if not isFunction or i > 0:
      result.add ' '
    result.add pipelineDelimiter(stage.kind) & " " &
      valuePipelineStageLine(stage)
  result.add ')'

proc pipelineParts(v: Value): tuple[base: Value, stages: seq[seq[Value]]] =
  ## Reader pipe folding and explicitly nested receiver sends have the same
  ## value shape. Canonical human style uses pipe sugar for chains of at least
  ## two sends; a single receiver send remains `(value .message ...)`.
  var current = v
  var reversed: seq[seq[Value]]
  while current.kind == vkNode and not current.nodeImmutable and
      current.props.len == 0 and current.meta.len == 0 and
      current.body.len >= 2 and
      (current.body[0].isSym("~") or current.body[0].isSym("?~")):
    reversed.add current.body
    current = current.head
  result.base = current
  if reversed.len >= 2:
    for i in countdown(reversed.high, 0):
      result.stages.add reversed[i]

proc pipelineOneLine(v: Value): string =
  let parts = pipelineParts(v)
  if parts.stages.len < 2:
    return ""
  result = "(" & oneLine(parts.base)
  for i, stage in parts.stages:
    result.add (if i == 0: " " else: "; ")
    result.add renderPipelineStage(stage)
  result.add ')'

proc renderImport(v: Value, indent: int, multiline: bool,
                  sortSelectors = false): string =
  ## `^from` follows the selectors. When the selectors still fit on the head
  ## line, a long source property moves to a continuation line; a long
  ## selector list wraps one selector per line instead.
  var head = "(import"
  addProps(head, v.meta, "@")
  var props: string
  addProps(props, v.props, "^")
  let items = renderImportItems(v.body, oneLine,
                                namespaceSource = not v.props.hasKey("from"),
                                sortSelectors = sortSelectors)
  if not multiline or items.len == 0:
    result = head
    for item in items:
      result.add " " & item
    result.add props & ")"
    return
  let pad = repeat(' ', indent + 2)
  let headWithItems = head & " " & items.join(" ")
  if indent + headWithItems.len <= MaxWidth:
    result = headWithItems
  else:
    result = head
    for item in items:
      result.add "\n" & pad & item
  if props.len > 0:
    result.add "\n" & pad & props[1 .. ^1]
  result.add ')'

proc oneLine(v: Value): string =
  case v.kind
  of vkPipeline:
    valuePipelineOneLine(v)
  of vkNode:
    if v.head.isSym("#@") and v.body.len == 2:
      return "#@ " & oneLine(v.body[0]) & " " & oneLine(v.body[1])
    let pipeline = pipelineOneLine(v)
    if pipeline.len > 0:
      return pipeline
    let send = sendOneLine(v)
    if send.len > 0:
      return send
    if not v.nodeImmutable and v.head.kind == vkNode and
        v.head.head.isSym("path") and v.head.body.len == 2 and
        v.head.body[0].isSym("gene") and v.head.body[1].isSym("to_str"):
      let interpolated = resugarInterp(v)
      if interpolated.len > 0: return interpolated
    if not v.nodeImmutable and v.head.kind == vkSymbol:
      case v.head.symVal
      of "#Ref":
        if v.body.len == 2:
          return "#Ref " & oneLine(v.body[0]) & " " & oneLine(v.body[1])
      of "#Deref":
        if v.body.len == 1: return "#Deref " & oneLine(v.body[0])
      of "path":
        let p = resugarPath(v)
        if p.len > 0: return p
      of "import":
        return renderImport(v, 0, false)
      of "quasiquote":
        if v.body.len == 1 and v.props.len == 0:
          return "`" & oneLine(v.body[0])
      of "unquote":
        if v.body.len == 1 and v.props.len == 0:
          return "%" & oneLine(v.body[0])
      of "...":
        if v.body.len == 1 and v.props.len == 0:
          return oneLine(v.body[0]) & "..."
      else: discard
    var sb = (if v.nodeImmutable: "#(" else: "(") & oneLine(v.head)
    let head = if v.head.kind == vkSymbol: v.head.symVal else: ""
    let start = attributePrefixCount(v, head)
    let paramIdx = paramListIndex(v)
    for i in 0 ..< start:
      sb.add " " & (if i == paramIdx: formatParamList(v.body[i]) else: oneLine(v.body[i]))
    addProps(sb, v.meta, "@")
    addProps(sb, v.props, "^")
    if v.body.len > start:
      if paramIdx >= start:
        for i in start ..< v.body.len:
          sb.add " " & (if i == paramIdx: formatParamList(v.body[i]) else: oneLine(v.body[i]))
      else:
        sb.add " " & joinItems(v.body[start .. ^1])
    sb & ")"
  of vkList:
    (if v.listImmutable: "#[" else: "[") & joinItems(v.listItems) & "]"
  of vkMap:
    var sb = if v.mapImmutable: "#{" else: "{"
    var first = true
    for k, val in v.mapEntries:
      if not first: sb.add ' '
      first = false
      if val.kind == vkBool: sb.add (if val.boolVal: "^^" else: "^!") & propKeyText(k)
      else: sb.add "^" & propKeyText(k) & " " & oneLine(val)
    sb & "}"
  of vkHashMap:
    var entries: seq[string]
    for entry in v.hashMapEntries:
      entries.add oneLine(entry.key) & " : " & oneLine(entry.val)
    "{{" & entries.join(" ") & "}}"
  else:
    print(v)

proc hasMultilineString(v: Value): bool =
  case v.kind
  of vkString: '\n' in v.strVal
  of vkNode:
    if hasMultilineString(v.head): return true
    for _, p in v.props:
      if hasMultilineString(p): return true
    for item in v.body:
      if hasMultilineString(item): return true
    false
  of vkPipeline:
    if hasMultilineString(v.pipelineInitial): return true
    for stage in v.pipelineStages:
      if hasMultilineString(stage.head): return true
      for _, item in stage.props:
        if hasMultilineString(item): return true
      for item in stage.body:
        if hasMultilineString(item): return true
      for _, item in stage.meta:
        if hasMultilineString(item): return true
    false
  of vkList:
    for item in v.listItems:
      if hasMultilineString(item): return true
    false
  of vkMap:
    for _, p in v.mapEntries:
      if hasMultilineString(p): return true
    false
  of vkHashMap:
    for entry in v.hashMapEntries:
      if hasMultilineString(entry.key) or hasMultilineString(entry.val): return true
    false
  else: false

# ---------------------------------------------------------------------------
# Multiline layout
# ---------------------------------------------------------------------------

proc fmtValue(v: Value, indent: int): string

proc rawStr(s: string): string =
  ## Prefer the language's explicit triple-quoted spelling for multiline text.
  if '\n' in s and '\0' notin s and '\r' notin s and
      "\"\"\"" notin s and not s.endsWith('"'):
    # Triple strings still interpret escapes. Keep literal backslashes and
    # avoid raw CR bytes or a trailing quote merging into the closing delimiter.
    return "\"\"\"" & s.replace("\\", "\\\\") & "\"\"\""
  ## Fallback for one-line text or content containing a triple delimiter.
  var sb = "\""
  for ch in s:
    case ch
    of '"': sb.add "\\\""
    of '\\': sb.add "\\\\"
    of '\n': sb.add '\n'
    of '\t': sb.add "\\t"
    of '\r': sb.add "\\r"
    of '\0': sb.add "\\0"
    else: sb.add ch
  sb & "\""

proc fits(v: Value, indent: int): bool =
  not hasMultilineString(v) and indent + oneLine(v).len <= MaxWidth

proc armBodyPreferMultiline(forms: openArray[Value]): bool =
  if forms.len > 1:
    return true
  if forms.len == 1 and forms[0].kind == vkNode and
      forms[0].head.kind == vkSymbol and forms[0].head.symVal == "do" and
      forms[0].body.len > 1:
    return true
  false

proc clausesPreferMultiline(arms: openArray[ClauseArm],
                            elseBody: openArray[Value]): bool =
  for arm in arms:
    if armBodyPreferMultiline(arm.body):
      return true
  armBodyPreferMultiline(elseBody)

proc bodyPairPreferMultiline(body, elseBody: openArray[Value]): bool =
  armBodyPreferMultiline(body) or armBodyPreferMultiline(elseBody)

proc prefersMultiline(v: Value): bool =
  if v.kind == vkPipeline:
    return v.pipelineStages.len >= 2
  if v.kind != vkNode:
    return false
  if pipelineParts(v).stages.len >= 2:
    return true
  if v.head.kind != vkSymbol:
    return false
  let head = v.head.symVal
  let bodyCount = v.body.len
  case head
  of "fn", "macro", "message", "ctor":
    bodyCount > headerBodyCount(head, v.body)
  of "protocol", "impl", "ns":
    bodyCount > headerBodyCount(head, v.body)
  of "if":
    let split = tryDecodeIf(v)
    if not split.valid:
      return bodyCount >= 3
    clausesPreferMultiline(split.clauses.arms, split.clauses.elseBody)
  of "if_not":
    bodyCount > 2
  of "if_present":
    let split = tryDecodeIfPresent(v)
    if not split.valid:
      return bodyCount > 3
    bodyPairPreferMultiline(split.clauses.body, split.clauses.elseBody)
  of "match":
    let split = tryDecodeMatch(v)
    if not split.valid:
      return bodyCount > 1
    var multiline = false
    for arm in split.clauses.arms:
      multiline = multiline or arm.body.len > 1
    multiline or split.clauses.elseBody.len > 1
  of "try":
    bodyCount > 1
  of "for", "map_for":
    bodyCount > headerBodyCount(head, v.body)
  of "while", "repeat", "scope", "loop", "do":
    bodyCount > headerBodyCount(head, v.body)
  else:
    false

proc breakFlatIf(v: Value, indent: int, clauses: IfClauses): string =
  ## Flat `if`: arm bodies indent one level; `elif` and `else` align with the
  ## opening paren.
  let pad = repeat(' ', indent + 2)
  var sb = (if v.nodeImmutable: "#(" else: "(") & oneLine(v.head)
  addProps(sb, v.meta, "@")
  addProps(sb, v.props, "^")
  sb.add " " & oneLine(clauses.condition)
  if clauses.arms.len == 0 and clauses.hasElse:
    # Else-only keeps `else` on the opening line, as in `(if x else ...)`.
    sb.add " else"
    for form in clauses.elseBody:
      sb.add "\n" & pad & fmtValue(form, indent + 2)
    return sb & ")"
  for index, arm in clauses.arms:
    if index > 0:
      sb.add "\n" & repeat(' ', indent) & "elif " &
        fmtValue(arm.header, indent + 5)
    for form in arm.body:
      sb.add "\n" & pad & fmtValue(form, indent + 2)
  if clauses.hasElse:
    sb.add "\n" & repeat(' ', indent) & "else"
    for form in clauses.elseBody:
      sb.add "\n" & pad & fmtValue(form, indent + 2)
  sb & ")"

proc breakFlatIfPresent(v: Value, indent: int,
                        clauses: PresentClauses): string =
  let pad = repeat(' ', indent + 2)
  var sb = (if v.nodeImmutable: "#(" else: "(") & oneLine(v.head)
  addProps(sb, v.meta, "@")
  addProps(sb, v.props, "^")
  sb.add " " & oneLine(clauses.binder) & " " & oneLine(clauses.tested)
  for form in clauses.body:
    sb.add "\n" & pad & fmtValue(form, indent + 2)
  if clauses.hasElse:
    sb.add "\n" & repeat(' ', indent) & "else"
    for form in clauses.elseBody:
      sb.add "\n" & pad & fmtValue(form, indent + 2)
  sb & ")"

proc breakFlatMatch(v: Value, indent: int, clauses: MatchClauses): string =
  ## Flat `match`: `when`/`else` arms indent one level and their bodies one
  ## level further, as in the language reference.
  let armPad = repeat(' ', indent + 2)
  let bodyPad = repeat(' ', indent + 4)
  var sb = (if v.nodeImmutable: "#(" else: "(") & oneLine(v.head)
  addProps(sb, v.meta, "@")
  addProps(sb, v.props, "^")
  sb.add " " & oneLine(clauses.value)
  for arm in clauses.arms:
    sb.add "\n" & armPad & "when " & fmtValue(arm.header, indent + 7)
    for form in arm.body:
      sb.add "\n" & bodyPad & fmtValue(form, indent + 4)
  if clauses.hasElse:
    sb.add "\n" & armPad & "else"
    for form in clauses.elseBody:
      sb.add "\n" & bodyPad & fmtValue(form, indent + 4)
  sb & ")"

proc breakAsm(v: Value, indent: int): string =
  ## One instruction to a line, with each section's brackets around them.
  let pad = repeat(' ', indent + 2)
  result = "(asm"
  let paramIdx = paramListIndex(v)
  for i, item in v.body:
    result.add " " & (if i == paramIdx: formatParamList(item) else: oneLine(item))
  addProps(result, v.meta, "@")
  for key, value in v.props:
    if value.kind == vkBool:
      result.add (if value.boolVal: " ^^" else: " ^!") & propKeyText(key)
  for key, value in v.props:
    if value.kind == vkBool: continue
    result.add "\n" & pad
    if value.kind == vkList and not value.listImmutable:
      result.add "^" & propKeyText(key) & " ["
      for item in value.listItems: result.add "\n" & pad & "  " & fmtValue(item, indent + 4)
      result.add "\n" & pad & "]"
    else: result.add "^" & propKeyText(key) & " " & fmtValue(value, indent + 2)
  result.add "\n" & repeat(' ', indent) & ")"

proc breakNode(v: Value, indent: int): string =
  if v.head.kind == vkSymbol:
    case v.head.symVal
    of "asm":
      if not v.nodeImmutable: return breakAsm(v, indent)
    of "import":
      if not v.nodeImmutable: return renderImport(v, indent, true)
    of "if":
      let split = tryDecodeIf(v)
      if split.valid:
        return breakFlatIf(v, indent, split.clauses)
    of "if_present":
      let split = tryDecodeIfPresent(v)
      if split.valid:
        return breakFlatIfPresent(v, indent, split.clauses)
    of "match":
      let split = tryDecodeMatch(v)
      if split.valid:
        return breakFlatMatch(v, indent, split.clauses)
    else:
      discard
  let pad = repeat(' ', indent + 2)
  let pipeline = pipelineParts(v)
  if pipeline.stages.len >= 2:
    var sb = "(" & oneLine(pipeline.base)
    for index, stage in pipeline.stages:
      sb.add "\n" & pad
      if index > 0: sb.add "; "
      sb.add renderPipelineStage(stage)
    return sb & ")"
  let send = sendParts(v)
  if send.found:
    var sb = if v.nodeImmutable: "#(" else: "("
    if not send.leading:
      sb.add oneLine(send.receiver)
      addProps(sb, v.meta, "@")
      addProps(sb, v.props, "^")
      sb.add ' '
    sb.add sendDescriptor(send.callee, send.optional)
    if send.leading:
      addProps(sb, v.meta, "@")
      addProps(sb, v.props, "^")
    for i in send.argsStart ..< v.body.len:
      sb.add "\n" & pad & fmtValue(v.body[i], indent + 2)
    return sb & ")"
  var sb = (if v.nodeImmutable: "#(" else: "(") & oneLine(v.head)
  let head = if v.head.kind == vkSymbol: v.head.symVal else: ""
  let start = attributePrefixCount(v, head)
  let paramIdx = paramListIndex(v)
  for index in 0 ..< start:
    sb.add " " & (if index == paramIdx: formatParamList(v.body[index]) else: oneLine(v.body[index]))
  addProps(sb, v.meta, "@")
  addProps(sb, v.props, "^")
  let body = v.body
  var i = start
  let inline = max(headerBodyCount(head, body), start)
  while i < body.len and i < inline:
    sb.add " " & (if i == paramIdx: formatParamList(body[i]) else: oneLine(body[i]))
    inc i
  if head == "try":
    # catch/ensure align with `try`; their bodies remain one level inside.
    let markerPad = repeat(' ', indent)
    while i < body.len:
      if body[i].isSym("catch") and i + 1 < body.len:
        sb.add "\n" & markerPad & "catch " & oneLine(body[i + 1])
        i += 2
      elif body[i].isSym("ensure"):
        sb.add "\n" & markerPad & "ensure"
        inc i
      else:
        sb.add "\n" & pad & fmtValue(body[i], indent + 2)
        inc i
  else:
    # A lone remaining string rides the head line — the common
    # `(db .exec "multiline sql")` / `(var css "...")` shape.
    if i == body.len - 1 and body[i].kind == vkString:
      sb.add " " & (if '\n' in body[i].strVal: rawStr(body[i].strVal)
                    else: fmtValue(body[i], indent + 2))
    else:
      while i < body.len:
        sb.add "\n" & pad & fmtValue(body[i], indent + 2)
        inc i
  sb & ")"

proc fmtValue(v: Value, indent: int): string =
  if fits(v, indent) and not prefersMultiline(v):
    return oneLine(v)
  case v.kind
  of vkString:
    rawStr(v.strVal)
  of vkNode:
    if v.head.isSym("#@") and v.body.len == 2:
      return "#@ " & fmtValue(v.body[0], indent + 3) & "\n" &
        repeat(' ', indent + 2) & fmtValue(v.body[1], indent + 2)
    if v.head.isSym("#Ref") and v.body.len == 2:
      return "#Ref " & oneLine(v.body[0]) & "\n" &
        repeat(' ', indent + 2) & fmtValue(v.body[1], indent + 2)
    # Sugar wrappers stay glued to their (possibly multiline) inner form.
    if not v.nodeImmutable and v.head.kind == vkSymbol and
        v.props.len == 0 and v.body.len == 1:
      case v.head.symVal
      of "quasiquote": return "`" & fmtValue(v.body[0], indent + 1)
      of "unquote": return "%" & fmtValue(v.body[0], indent + 1)
      of "...": return fmtValue(v.body[0], indent) & "..."
      else: discard
    breakNode(v, indent)
  of vkPipeline:
    let pad = repeat(' ', indent + 2)
    var sb = if v.pipelineImmutable: "#(" else: "("
    let isFunction = v.pipelineIsFunction
    if not isFunction:
      sb.add oneLine(v.pipelineInitial)
    for i, stage in v.pipelineStages:
      if not isFunction or i > 0:
        sb.add "\n" & pad
      sb.add pipelineDelimiter(stage.kind) & " " &
        valuePipelineStageLine(stage)
    sb & ")"
  of vkList:
    let pad = repeat(' ', indent + 2)
    var sb = if v.listImmutable: "#[" else: "["
    for item in v.listItems:
      sb.add "\n" & pad & fmtValue(item, indent + 2)
    sb & "]"
  of vkMap:
    let pad = repeat(' ', indent + 2)
    var sb = if v.mapImmutable: "#{" else: "{"
    for k, p in v.mapEntries:
      sb.add "\n" & pad
      if p.kind == vkBool: sb.add (if p.boolVal: "^^" else: "^!") & propKeyText(k)
      else: sb.add "^" & propKeyText(k) & " " & fmtValue(p, indent + 2 + k.len + 2)
    sb & "}"
  else:
    oneLine(v)

# ---------------------------------------------------------------------------
# Source-unit formatting with comment preservation
# ---------------------------------------------------------------------------

proc emitGap(sb: var string, gap: string, afterForm: bool) =
  ## Preserve comment lines and (single) blank separations from the raw text
  ## between forms. `afterForm`: the first gap line may hold a trailing
  ## comment belonging to the previous form's last line.
  var lines = gap.split('\n')
  if afterForm:
    let tail = lines[0].strip()
    if tail.len > 0:
      sb.add " " & tail
    lines.delete(0)
  var pendingBlank = false
  for idx, line in lines:
    let t = line.strip()
    if t.len == 0:
      # A blank separation survives (collapsed to one blank line). The final
      # fragment is the next form's own line prefix, not a blank line; and
      # leading blanks at the very top of the file are dropped.
      if idx < lines.high:
        pendingBlank = sb.len > 0
    else:
      if sb.len > 0: sb.add "\n"
      if pendingBlank:
        sb.add "\n"
        pendingBlank = false
      sb.add t
  if pendingBlank:
    sb.add "\n"

proc canonicalImportSource(source, sourceName: string): string =
  if "^from" notin source or '[' notin source:
    return source
  let indexed = indexSource(source, sourceName)
  var brackets: seq[int]
  proc collect(syntax: SyntaxRef) =
    if syntax.immutable or syntax.kind in {skQuasiquote, skComment}:
      return
    let rows = indexed.children(syntax)
    if rows.len > 0 and rows[0].label == "head":
      let head = rows[0].syntax.span
      case source[head.startByte ..< head.endByte]
      of "quote", "quasiquote":
        return
      of "import":
        var operands: seq[SyntaxRef]
        var hasSource = false
        for row in rows:
          if row.label == "from": hasSource = true
          if row.label.len > 0 and row.label[0].isDigit:
            operands.add row.syntax
        if hasSource and operands.len == 1:
          let vector = operands[0]
          if vector.kind == skList and vector.closed:
            brackets.add vector.span.startByte
            brackets.add vector.span.endByte - 1
            if vector.immutable:
              brackets.add vector.span.startByte + 1
        return
      else: discard
    for row in rows:
      collect(row.syntax)
  for form in indexed.topLevel:
    collect(form)
  result = source
  for position in brackets:
    result[position] = ' '

proc formatSource*(source: string, sourceName = "<fmt>"): string =
  ## Human-friendly formatting of a whole source unit. Raises ReadError on
  ## unparseable input (same contract as the canonical path).
  let src = canonicalImportSource(source, sourceName)
  let unit = readAllWithLocs(src, sourceName)
  let starts = span.lineStarts(src)
  var sourceEnds = initTable[int, int]()
  if unit.wraps.len > 0:
    # Prefix forms have no closing delimiter. The reader-backed index knows
    # their complete operand ranges, including nested prefixes and comments.
    let indexed = indexSource(src, sourceName)
    for form in indexed.topLevel:
      sourceEnds[form.span.startByte] = form.span.endByte
  var sb = ""
  var prevEnd = 0
  for i in 0 ..< unit.forms.len:
    let startOff = span.byteOffset(starts, unit.formLocs[i].line,
                                   unit.formLocs[i].col)
    # formSpan is a heuristic over raw text; degenerate token streams (a bare
    # `^` manifest prop is its own form) can make it overshoot the next
    # form's start. Never slice backwards.
    if startOff > prevEnd:
      emitGap(sb, src[prevEnd ..< startOff], afterForm = i > 0)
    if sb.len > 0:
      # Forms that shared a source line stay on one line (manifest-style
      # `^name "value"` token runs).
      if i > 0 and unit.formLocs[i].line == unit.formLocs[i - 1].line:
        sb.add " "
      else:
        sb.add "\n"
    let endOff = max(sourceEnds.getOrDefault(startOff, formSpan(src, startOff)), startOff)
    if hasInteriorComment(src, startOff + 1, max(endOff - 1, startOff + 1)):
      # Reformatting would delete comments the reader dropped: keep verbatim.
      sb.add src[startOff ..< endOff]
    else:
      sb.add fmtValue(formattingView(unit.forms[i], unit.wraps), 0)
    prevEnd = endOff
  if src.len > prevEnd:
    emitGap(sb, src[prevEnd ..< src.len], afterForm = unit.forms.len > 0)
  if sb.len == 0 or sb[^1] != '\n':
    sb.add "\n"
  sb

proc formatForm*(value: Value, indent = 0): string =
  ## Render one form at `indent` without touching the surrounding source.
  ## Migration tooling uses this to canonicalize only the forms it rewrites.
  fmtValue(value, indent)

proc formatForm*(value: Value, wraps: Table[uint64, WrapSyntax],
                 indent = 0): string =
  ## Render one form while restoring reader sugar recorded in `wraps`.
  fmtValue(formattingView(value, wraps), indent)

proc formatImportForm*(value: Value, indent = 0): string =
  ## Render one import with its selectors ordered for canonical imports:
  ## capitalised selectors first, then the rest, alphabetically within each
  ## group. Sorting happens in the renderer, so quoted imports must not use
  ## this entry point.
  if fits(value, indent) and not prefersMultiline(value):
    renderImport(value, 0, false, sortSelectors = true)
  else:
    renderImport(value, indent, true, sortSelectors = true)
