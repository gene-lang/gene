## Analysis of Paths for the web profile. Included by web_backend.nim.
## Plain reads still use wekPath; any step that needs a cursor, or a Path
## escaping as a value, uses the same segment plan as the write operations.

const webPathMarkers = ["children", "props", "descendants"]
const webPathTools = ["Predicate", "head", "not", "and", "or", "match",
                      "as_key", "exists?", "traversal", "children", "props", "descendants"]

proc webPathType(): WebType =
  WebType(kind: wtkCallback, name: "Path", params: @[webType(wtkAny)],
          returnType: webType(wtkAny))

proc isWebPath(typ: WebType): bool =
  typ != nil and typ.kind == wtkCallback and typ.name == "Path"

proc pathToolName(analysis: WebAnalysis, form: Value): string =
  if form.kind == vkSymbol: return analysis.pathImports.getOrDefault(form.symVal)
  if form.kind == vkNode and form.head.isSym("path") and form.body.len == 3 and
      form.body[0].isSym("gene") and form.body[1].isSym("path") and
      form.body[2].kind == vkSymbol:
    return form.body[2].symVal

proc isPathImport(form: Value): bool =
  if form.body.len == 0: return false
  let target = form.body[0]
  target.kind == vkNode and target.head.isSym("path") and target.body.len >= 2 and
    target.body[0].isSym("gene") and target.body[1].isSym("path")

proc registerPathImport(analysis: WebAnalysis, form: Value, loc: SourceLoc) =
  let spec = try: parseImportSpec(form, loc)
             except GeneError as error: raise webError(loc, error.msg)
  if spec.fromModule or spec.nsSegments != @["gene", "path"] or spec.wildcard or
      spec.alias.len > 0 or spec.reexport:
    raise webError(loc, "import the required $path members by name")
  for item in spec.selections:
    if item.name notin webPathTools:
      raise webError(loc, "unknown $path member: " & item.name)
    if analysis.pathImports.hasKey(item.local):
      raise webError(loc, "duplicate $path import: " & item.local)
    analysis.pathImports[item.local] = item.name

proc pathOp(name: string, loc: SourceLoc, typ: WebType = nil,
            children: seq[WebExpr] = @[]): WebExpr =
  WebExpr(kind: wekPathOp, loc: loc, text: name, children: children,
          typ: (if typ == nil: webType(wtkAny) else: typ))

proc pathArgument(analysis: WebAnalysis, form: Value,
                  bindings: var Table[string, WebBinding], arity = 1): WebExpr =
  # Infer unannotated callbacks in the same way as $map and $filter. An
  # annotated function keeps its own (possibly narrower) contracts.
  if form.kind == vkNode and form.head.isSym("fn"):
    let hint = WebType(kind: wtkCallback, name: "callable context",
      params: newSeqWith(arity, webType(wtkAny)), returnType: webType(wtkAny))
    return analysis.analyzeExpr(form, bindings, hint)
  if form.kind == vkNode and form.head.isSym("msg") and form.body.len == 2 and
      form.body[0].isSym("Self") and form.body[1].kind == vkSymbol and
      analysis.currentTypeName.len == 0:
    return WebExpr(kind: wekSym, typ: webType(wtkSym), loc: SourceLoc(),
                   text: "." & form.body[1].symVal)
  analysis.analyzeExpr(form, bindings)

proc analyzePathTool(analysis: WebAnalysis, name: string, value: Value,
                     bindings: var Table[string, WebBinding], loc: SourceLoc): WebExpr =
  if name notin webPathTools: raise webError(loc, "unknown $path member: " & name)
  let typ = case name
    of "exists?": webType(wtkBool)
    of "traversal": webType(wtkPropMap)
    of "children", "props", "descendants": webType(wtkList, webType(wtkAny))
    else: webType(wtkAny)
  result = pathOp("tool:" & name, loc, typ)
  if name == "Predicate" and value.props.hasKey("callback") and
      value.props.len == 1 and value.body.len == 0:
    result.children.add analysis.pathArgument(value.props["callback"], bindings)
    return
  if value.props.len > 0 or (name == "exists?" and value.body.len != 2) or
      (name notin ["exists?", "and", "or"] and value.body.len != 1):
    raise webError(loc, "invalid arguments for $path/" & name)
  for arg in value.body: result.children.add analysis.pathArgument(arg, bindings)

proc analyzePathMethod(analysis: WebAnalysis, receiver: WebExpr, name: string,
                       args: seq[Value], bindings: var Table[string, WebBinding],
                       expected: WebType, loc: SourceLoc): WebExpr =
  let count = case name
    of "segments", "size", "last", "parent", "singular?", "selector?": 0
    of "first", "all", "has?", "delete", "concat": 1
    of "create", "set", "update", "set_with", "update_with": 2
    of "append": -1
    else: raise webError(loc, "Path has no message " & name)
  if count >= 0 and args.len != count:
    raise webError(loc, "Path/" & name & " expects " & $count & " arguments")
  let typ = case name
    of "all":
      if expected != nil and expected.kind == wtkStream: expected
      else: webType(wtkStream, webType(wtkAny))
    of "has?", "singular?", "selector?": webType(wtkBool)
    of "size": webType(wtkInt)
    of "segments": webType(wtkList, webType(wtkAny))
    of "parent", "append", "concat": webPathType()
    else: (if expected != nil: expected else: webType(wtkAny))
  result = pathOp("method:" & name, loc, typ, @[receiver])
  for i, arg in args:
    result.children.add analysis.pathArgument(arg, bindings,
      if i == 1 and name in ["set_with", "update_with"]: 2 else: 1)

proc analyzePathPart(analysis: WebAnalysis, part: Value,
                     bindings: var Table[string, WebBinding], loc: SourceLoc,
                     inList = false, allowUnquote = false): WebExpr =
  if part.kind == vkNode and part.head.isSym("unquote"):
    if not allowUnquote:
      raise webError(loc, "unquote (%) is only allowed in quasiquote and slash paths")
    if part.body.len != 1: raise webError(loc, "Path splice expects one value")
    return analysis.pathArgument(part.body[0], bindings)
  if part.kind == vkList:
    if inList: raise webError(loc, "a List of Path segments cannot be nested")
    result = WebExpr(kind: wekList, loc: loc, typ: webType(wtkList, webType(wtkAny)))
    for item in part.listItems:
      if not item.isSym(","):
        result.children.add analysis.analyzePathPart(item, bindings, loc, true, allowUnquote)
    return
  if inList and part.kind == vkSymbol:
    return WebExpr(kind: wekStr, text: part.symVal, typ: webType(wtkStr), loc: loc)
  analysis.pathArgument(part, bindings)

proc quotedSymName(part: Value): string =
  if part.kind == vkNode and
      (part.head.isSym("quote") or part.head.isSym("quasiquote")) and
      part.body.len == 1 and part.body[0].kind == vkSymbol:
    return part.body[0].symVal

proc analyzeSelector(analysis: WebAnalysis, parts: openArray[Value],
                     bindings: var Table[string, WebBinding], loc: SourceLoc,
                     path: Value = NIL, expected: WebType = nil,
                     fromSlash = false): WebExpr =
  let typ = webPathType()
  if expected != nil and expected.kind in {wtkCallback, wtkCallable}:
    typ.params = expected.params
    typ.returnType = expected.returnType
  result = WebExpr(kind: wekSelector, typ: typ, loc: loc)
  if path.kind == vkNode:
    for name, val in path.props:
      case name
      of "strict": result.boolValue = true # retired: fault on use, as on the VM
      of "default":
        result.propCount = 1
        result.children.add analysis.analyzeExpr(val, bindings)
      else: raise webError(loc, "unknown Path option: ^" & name)
  var plural = false
  for part in parts:
    let sym = quotedSymName(part)
    if part.kind in {vkList, vkRegex, vkRange} or sym == "*":
      plural = true
    if plural and sym == "!":
      raise webError(loc, BangAfterPluralError)
    result.children.add analysis.analyzePathPart(part, bindings, loc,
                                                 allowUnquote = fromSlash)

proc slashParts(form: Value): seq[Value] =
  for i in 1 ..< form.body.len:
    let part = form.body[i]
    if part.kind != vkSymbol:
      result.add part
    elif part.symVal in ["*", "?", "!"]:
      result.add newNode(newSym("quote"), body = @[part])
    elif part.symVal.startsWith("?~%") or part.symVal.startsWith("~%"):
      let optional = part.symVal.startsWith("?~%")
      let rest = part.symVal[(if optional: 3 else: 2) .. ^1]
      if optional:
        result.add newNode(newSym("quote"), body = @[newSym("?")])
      result.add newSym(rest)
    elif part.symVal.startsWith("?~") or part.symVal.startsWith("~"):
      let optional = part.symVal.startsWith("?~")
      let rest = part.symVal[(if optional: 2 else: 1) .. ^1]
      let at = qualifiedMessageSplit(rest)
      if at > 0:
        if optional:
          result.add newNode(newSym("quote"), body = @[newSym("?")])
        result.add newNode(newSym("msg"),
          body = @[newSym(rest[0 ..< at]), newSym(rest[at + 1 .. ^1])])
      else:
        result.add newNode(newSym("quote"),
          body = @[newSym((if optional: "?." else: ".") & rest)])
    else: result.add newStr(part.symVal)

proc needsPathWalk(form: Value, bindings: Table[string, WebBinding]): bool =
  # Keep direct JS loads for plain keys and typed numeric indices. Unknown
  # splices may contain a selector, transform or guard, not just a key.
  for i in 1 ..< form.body.len:
    let part = form.body[i]
    if part.kind == vkSymbol:
      if part.symVal in ["!", "?", "*"]: return true
      if part.symVal.startsWith("~") or part.symVal.startsWith("?~"):
        if i == 1 and form.body.len == 2 and part.symVal in ["~message", "?~message"]:
          return false # Preserve Throwable typing and Any dispatch.
        if i < form.body.high or part.symVal.startsWith("~%") or
            part.symVal.startsWith("?~%"): return true
        if form.body[0].kind == vkSymbol and bindings.hasKey(form.body[0].symVal):
          let base = bindings[form.body[0].symVal].typ
          if base.kind == wtkAny or (i > 1 and base.kind in {wtkPropMap, wtkMap, wtkList}):
            return true
    elif part.kind == vkNode and part.head.isSym("unquote"):
      if part.body.len != 1 or part.body[0].kind != vkSymbol: return true
      let name = part.body[0].symVal
      if not bindings.hasKey(name) or bindings[name].typ.kind notin {wtkInt, wtkF64, wtkStr}:
        return true

proc analyzePathRange(analysis: WebAnalysis, value: Value,
                      bindings: var Table[string, WebBinding], loc: SourceLoc): WebExpr =
  if value.body.len notin [2, 3]:
    raise webError(loc, "web range expects start, stop, and optional step")
  result = WebExpr(kind: wekRange, typ: webType(wtkRange), loc: loc)
  for arg in value.body:
    result.children.add analysis.analyzeExpr(arg, bindings, webType(wtkInt))
  if result.children.len == 2:
    result.children.add WebExpr(kind: wekInt, typ: webType(wtkInt), loc: loc, text: "1")
  for name, flag in value.props:
    if name notin ["include_start", "include_end", "inclusive"] or flag.kind != vkBool:
      raise webError(loc, "web range expects boolean ^include_start and ^include_end")
    if name == "include_start": result.startExcluded = not flag.boolVal
    else: result.boolValue = flag.boolVal
