## Included by web_backend.nim. The runtime template is executable JavaScript;
## its inline type comments become annotations only in TypeScript output.
const webPathRuntime = staticRead("web_path_runtime.js")

proc emitPathRuntime(emitter: var WebEmitter) =
  for line in webPathRuntime.splitLines:
    var rendered = ""
    var start = 0
    while true:
      let annotation = line.find("/*:", start)
      if annotation < 0: break
      let finish = line.find("*/", annotation + 3)
      doAssert finish >= 0
      rendered.add line[start ..< annotation]
      if emitter.typescript: rendered.add line[annotation + 2 ..< finish]
      start = finish + 2
    emitter.line(rendered & line[start .. ^1])

proc webRegexPattern(pattern, flags: string): string =
  # ECMAScript lacks PCRE's extended mode. Remove unescaped whitespace and
  # comments outside character classes without changing escaped characters.
  if 'x' notin flags: return pattern
  var inClass, escaped, comment: bool
  for ch in pattern:
    if comment:
      if ch in {'\r', '\n'}: comment = false
      continue
    if escaped: escaped = false
    elif ch == '\\': escaped = true
    elif ch == '[': inClass = true
    elif ch == ']': inClass = false
    elif not inClass and ch == '#':
      comment = true
      continue
    elif not inClass and ch in Whitespace: continue
    result.add ch

proc capturePathOperand(emitter: var WebEmitter, child: WebExpr): string =
  let emitted = emitter.emitExpr(child)
  if child.kind in {wekNil, wekStr, wekInt, wekBool, wekF64, wekSym}: return emitted
  result = emitter.temp()
  emitter.line("const " & result & " = " & emitted & ";")

proc plainPathOperand(part: WebExpr): WebExpr =
  if part.kind == wekInt or (part.kind == wekStr and not part.text.isSpecialPathText):
    return part
  if part.kind == wekPathOp and part.text == "splice" and
      part.children[0].typ.kind in {wtkInt, wtkStr, wtkSym}:
    return part.children[0]

proc emitPlainPath(emitter: var WebEmitter, expr: WebExpr): string =
  # Only eliminate a Path that doesn't escape. Inspect the whole plan before
  # emitting anything, so falling back cannot evaluate a splice twice.
  let direct = expr.kind == wekSetPath or expr.text == "read"
  if not direct and expr.text notin ["method:first", "method:has?", "method:set"]: return
  let selector = expr.children[if direct: 1 else: 0]
  if selector.kind != wekSelector or selector.propCount != 0 or selector.boolValue or
      selector.children.len == 0: return
  for part in selector.children:
    if plainPathOperand(part) == nil: return
  var base: string
  if direct: base = emitter.capturePathOperand(expr.children[0])
  var keys: seq[string]
  for part in selector.children: keys.add emitter.capturePathOperand(plainPathOperand(part))
  if not direct: base = emitter.capturePathOperand(expr.children[1])
  if expr.kind == wekSetPath or expr.text == "method:set":
    let rhs = emitter.capturePathOperand(expr.children[2])
    return "$gene_path_set(" & base & ", [" & keys.join(", ") & "], " & rhs & ")"
  for key in keys: base = "$gene_path_step(" & base & ", " & key & ")"
  if expr.text == "method:has?": return "(" & base & " !== undefined)"
  "(" & base & " ?? null)"

proc emitPathExpr(emitter: var WebEmitter, expr: WebExpr): string =
  let fast = emitter.emitPlainPath(expr)
  if fast.len > 0: return fast
  var args: seq[string]
  for child in expr.children: args.add emitter.capturePathOperand(child)
  if expr.kind == wekSelector:
    let fallback = if expr.propCount == 1: args[0] else: "null"
    let segments = args[expr.propCount .. ^1].join(", ")
    return "$gene_path([" & segments & "], " & fallback &
      (if expr.boolValue: ", true" else: "") & ")"
  if expr.kind == wekSetPath:
    return args[1] & ".set(" & args[0] & ", " & args[2] & ")"
  if expr.text == "read": return args[1] & "(" & args[0] & ")"
  if expr.text == "splice": return "$gene_path_splice(" & args[0] & ")"
  if expr.text == "regex":
    return "new RegExp(" & jsString(webRegexPattern(expr.keys[0], expr.keys[1])) &
      ", " & jsString(expr.keys[1].replace("x", "")) & ")"
  if expr.text.startsWith("method:"):
    let receiver = if emitter.typescript: "(" & args[0] & " as any)" else: args[0]
    return receiver & "[" & jsString(expr.text[7 .. ^1]) & "](" & args[1 .. ^1].join(", ") & ")"
  if expr.text.startsWith("marker:"):
    return "$gene_path_marker(" & jsString(expr.text[7 .. ^1]) & ")"
  doAssert expr.text.startsWith("tool:")
  args.insert(jsString(expr.text[5 .. ^1]), 0)
  "$gene_path_tool(" & args.join(", ") & ")"
