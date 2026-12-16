## Path evaluation: segment classification and validation, the branching
## walker behind the first and all query modes, and the `$path` namespace
## (docs/archive/path-design.md §3, §5, §7, §10).
##
## Included by vm.nim just before `applySelector`, so it sees every helper the
## single-value lookup (`staticLookup`) uses and shares one meaning for a name,
## an Int, and a message with it.

type
  PathSegKind = enum
    pskKey          ## a name: Map key, Node prop, namespace export, ...
    pskInt          ## a position
    pskAsKey        ## `($path/as_key x)`: always a key
    pskMessage      ## `.m`
    pskOptMessage   ## `?.m`
    pskHeldMessage  ## a held message value `P:m`
    pskCallStage    ## `($filter f)` and friends
    pskCallable     ## a one-argument callable: a singular transform
    pskGenerator    ## a `^^generator` function: a plural transform
    pskMatch        ## `($path/match re)`: a transform that can miss
    pskGuardOpt     ## `?`
    pskGuardBang    ## `!`
    pskPredicate    ## a `$path/Predicate`: a guard
    pskChildren     ## `*` and `$path/children`
    pskProps        ## `$path/props`
    pskDescendants  ## `$path/descendants`
    pskList         ## a List of segments: a plural selector
    pskRange        ## a Range: a slice of positions
    pskRegex        ## a Regex: keys that match
    pskNested       ## a nested Path (spliced before evaluation)

proc isPathCallableValue(v: Value): bool =
  v.kind in {vkFunction, vkNativeFn, vkFfiCallable, vkCallableView, vkPipeline}

proc isPathMarker(seg, marker: Value): bool {.inline.} =
  marker.kind == vkNativeFn and seg.kind == vkNativeFn and seg.bits == marker.bits

proc pathSegText(seg: Value): string =
  if seg.kind == vkString: seg.strVal else: seg.symVal

proc isPredicateNode(v: Value): bool =
  v.kind == vkNode and v.head.kind == vkType and gPredicateType.kind == vkType and
    v.head.bits == gPredicateType.bits

proc isPathMatchNode(v: Value): bool =
  v.kind == vkNode and v.head.isSymbol("path_match") and v.body.len == 1

proc classifyPathSegment(seg: Value): PathSegKind =
  ## What a segment is, from the segment value alone. A segment that cannot be
  ## interpreted raises, so a typo or a deferred kind is never read as a miss.
  case seg.kind
  of vkInt, vkFloat:
    pskInt
  of vkString, vkSymbol:
    let text = seg.pathSegText
    if text.len >= 1 and text[0] == '.':
      pskMessage
    elif text.len >= 2 and text[0] == '?' and text[1] == '.':
      pskOptMessage
    elif text == "?":
      pskGuardOpt
    elif text == "!":
      pskGuardBang
    elif text == "*":
      pskChildren
    else:
      pskKey
  of vkList: pskList
  of vkRange: pskRange
  of vkRegex: pskRegex
  of vkProtocolMessage: pskHeldMessage
  of vkFunction:
    if FunctionProto(seg.fnCode).isGenerator: pskGenerator else: pskCallable
  of vkNativeFn:
    if seg.isPathMarker(gPathChildren): pskChildren
    elif seg.isPathMarker(gPathProps): pskProps
    elif seg.isPathMarker(gPathDescendants): pskDescendants
    else: pskCallable
  of vkFfiCallable, vkCallableView, vkPipeline:
    pskCallable
  of vkNode:
    if seg.head.isSymbol("unquote"):
      raise newException(GeneError, "Path contains an unresolved dynamic segment")
    elif seg.isSelectorKeySegment: pskAsKey
    elif seg.isSelectorCallStage: pskCallStage
    elif seg.isPathMatchNode: pskMatch
    elif seg.isSelector: pskNested
    elif seg.isPredicateNode: pskPredicate
    else:
      raiseUnsupportedPathSegment(seg)
      pskKey
  else:
    raiseUnsupportedPathSegment(seg)
    pskKey

proc pathKindIsPlural(kind: PathSegKind): bool =
  kind in {pskGenerator, pskChildren, pskProps, pskDescendants, pskList,
           pskRange, pskRegex}

proc pathKindIsSelector(kind: PathSegKind): bool =
  kind in {pskKey, pskInt, pskAsKey, pskChildren, pskProps, pskDescendants,
           pskList, pskRange, pskRegex}

proc pathKindIsGuard(kind: PathSegKind): bool =
  kind in {pskGuardOpt, pskGuardBang, pskPredicate}

proc pathKindIsReadOnly(kind: PathSegKind): bool =
  ## Kinds a write cannot go through yet (path-design.md §8.6).
  kind in {pskChildren, pskProps, pskDescendants, pskPredicate}

proc acceptsOneArgument(fn: Value): bool =
  ## Whether `fn` can be called with exactly one positional argument: at most
  ## one required positional parameter, at least one positional slot, and no
  ## required named parameter. A callable whose shape is not known (a native
  ## without the published hint, a pipeline, a view) is accepted.
  case fn.kind
  of vkFunction:
    let proto = FunctionProto(fn.fnCode)
    if proto.requiredPositional > 1 or
        (proto.params.len == 0 and proto.restParam.len == 0):
      return false
    for parameter in proto.namedParams:
      if not parameter.defaultValue.optional:
        return false
    true
  else:
    true

proc flattenPathSegments(body: openArray[Value], segs: var seq[Value]) =
  ## Splice nested Paths into one flat sequence. A nested Path that stands for
  ## an optional message (`?.m` built by the constructor) becomes `?` followed
  ## by the message.
  for seg in body:
    if seg.kind == vkNode and seg.isSelector:
      if seg.props.hasKey("optional"):
        segs.add newStr("?")
      flattenPathSegments(seg.body, segs)
    else:
      segs.add seg

proc validatePathSegments(body: openArray[Value]) =
  ## The checks a Path gets when it is built, each naming the segment.
  for i, seg in body:
    let kind = classifyPathSegment(seg)
    case kind
    of pskCallable, pskGenerator:
      if seg.kind == vkFunction and not seg.acceptsOneArgument:
        raise newException(GeneError,
          "Path segment " & $(i + 1) & " (" & seg.print() &
          ") must accept one argument")
    of pskList:
      for element in seg.listItems:
        let inner = classifyPathSegment(element)
        if inner notin {pskKey, pskInt, pskAsKey, pskRegex, pskRange}:
          raise newException(GeneError,
            "Path segment " & $(i + 1) & ": a List of segments holds only " &
            "Ints, names, Regexes, and Ranges, not " & element.print())
    of pskNested:
      validatePathSegments(seg.body)
    else:
      discard

proc raisePathMissingAt(path: Value, at: int, found: string, scope: Scope,
                        detail = "") {.noreturn.} =
  ## A required value is nil or missing: a `!` guard, or a write whose target or
  ## parent is absent. PathMissing is an Error, not a Fault: the usual case is
  ## outside data a caller wants to handle. The type is read through `scope`,
  ## so it is the running application's own.
  let message =
    if detail.len > 0: detail
    else: "Path ! guard failed at segment " & $at & ": the value is " &
      (if found == "nil": "nil" else: "missing")
  var props = initPropTable()
  props["_msg"] = newStr(message)
  props["path"] = path
  props["at"] = newInt(at)
  props["found"] = newStr(found)
  var e: ref GeneError
  new(e)
  e.msg = message
  e.errVal = newNode(builtInTypeHead(scope, "PathMissing"), props = props)
  e.hasErrVal = true
  raise e

proc raiseSetPathMissing(segment: Value) {.noreturn.} =
  ## `(set a/b/c v)` where `a/b` is absent: the parent must exist.
  raisePathMissingAt(NIL, 0, "missing", pathReadScope(),
    "set path segment '" & segment.print() & "' is missing")

# ---------------------------------------------------------------------------
# The walker
# ---------------------------------------------------------------------------

type
  PathFrame = object
    i: int            ## the segment the values below feed into
    vals: seq[Value]
    pos: int
    src: Value        ## a Stream pulled lazily instead of `vals`, or NIL

  PathCursor = ref object of RootObj
    path: Value       ## the Path being walked, for error values
    segs: seq[Value]
    kinds: seq[PathSegKind]
    frames: seq[PathFrame]
    scope: Scope

proc newPathCursor(path, root: Value, scope: Scope): PathCursor =
  # A literal Path (`(Path "a" [0 [1 2]])`) is built at compile time, so its
  # build checks run here, before the first segment is read.
  validatePathSegments(path.body)
  result = PathCursor(path: path, scope: scope)
  flattenPathSegments(path.body, result.segs)
  for seg in result.segs:
    result.kinds.add classifyPathSegment(seg)
  result.frames.add PathFrame(i: 0, vals: @[root], pos: 0, src: NIL)

proc closeAll(c: PathCursor) =
  for frame in c.frames:
    if frame.src.kind == vkStream:
      try: frame.src.closeStream()
      except CatchableError: discard
  c.frames.setLen(0)

proc missLookahead(c: PathCursor, at: int) =
  ## A branch ended in a miss before segment `at`. A later `!` makes the miss
  ## an error; a `?` first just ends the branch.
  for j in at ..< c.segs.len:
    case c.kinds[j]
    of pskGuardBang:
      raisePathMissingAt(c.path, j, "missing", c.scope)
    of pskGuardOpt:
      return
    else:
      discard

proc pathNoChildren(target: Value, what: string) =
  raise newException(GeneError,
    pathTypeLabel(target) & " has no " & what & " for a path to select" &
    (if what == "children":
       "; `*` reads the children of a Node, a List, or a Stream"
     elif what == "props": "; props reads the props of a Node"
     else: ""))

proc isIndexedValue(v: Value): bool =
  v.kind == vkNode and v.isIndexedNode

proc indexedSize(v: Value): int64 =
  let sizeFn = v.head.readyCoreWitness(cvSize)
  let size = indexReadSize(v, sizeFn)
  var n: int64
  if not size.tryIntVal(n): n = 0
  n

proc collectChildren(v: Value, outs: var seq[Value], gen: var Value) =
  case v.kind
  of vkNil:
    discard
  of vkList:
    for item in v.listItems: outs.add item
  of vkNode:
    if v.isIndexedValue:
      let n = v.indexedSize
      var i = 0'i64
      while i < n:
        outs.add readIndexedValue(v, newInt(i))
        inc i
    else:
      for item in v.body: outs.add item
  of vkStream:
    gen = v
  else:
    pathNoChildren(v, "children")

proc collectProps(v: Value, outs: var seq[Value]) =
  case v.kind
  of vkNil:
    discard
  of vkNode:
    for _, val in v.props: outs.add val
  else:
    pathNoChildren(v, "props")

proc childValues(v: Value, kids: var seq[Value]) =
  ## The containers `descendants` walks through: Lists, Maps, HashMaps, and
  ## Nodes (props, then body). Everything else is a leaf.
  case v.kind
  of vkList:
    for item in v.listItems: kids.add item
  of vkMap:
    for _, val in v.mapEntries: kids.add val
  of vkHashMap:
    for entry in v.hashMapEntries: kids.add entry.val
  of vkNode:
    for _, val in v.props: kids.add val
    for item in v.body: kids.add item
  else:
    discard

proc collectDescendants(v: Value, outs: var seq[Value]) =
  if v.kind == vkNil: return
  var seen = initHashSet[uint64]()
  var stack: seq[Value]
  var kids: seq[Value]
  if v.kind notin {vkList, vkMap, vkHashMap, vkNode}:
    return
  seen.incl v.bits
  kids.setLen(0)
  childValues(v, kids)
  for i in countdown(kids.high, 0): stack.add kids[i]
  while stack.len > 0:
    let item = stack.pop()
    outs.add item
    if item.kind in {vkList, vkMap, vkHashMap, vkNode}:
      if seen.containsOrIncl(item.bits): continue
      kids.setLen(0)
      childValues(item, kids)
      for i in countdown(kids.high, 0): stack.add kids[i]

proc sliceIndices(rng: Value, n: int64): seq[int64] =
  ## The positions a Range selects among `n` items, by the slice rules of
  ## JSONPath RFC 9535 §2.3.4: negative bounds count from the end, bounds are
  ## clipped to the size, a negative step walks backward, a zero step selects
  ## nothing. `^^include_end` includes the stop position.
  let step = rng.rangeStep
  if step == 0: return
  template norm(x: int64): int64 =
    (if x >= 0: x else: n + x)
  let start = norm(rng.rangeStart)
  var stop = norm(rng.rangeStop)
  if rng.rangeInclusive:
    if step > 0:
      if stop < high(int64): inc stop
    else:
      if stop > low(int64): dec stop
  if step > 0:
    let lower = min(max(start, 0'i64), n)
    let upper = min(max(stop, 0'i64), n)
    var i = lower
    while i < upper:
      result.add i
      if step > high(int64) - i: break
      i += step
  else:
    let upper = min(max(start, -1'i64), n - 1)
    let lower = min(max(stop, -1'i64), n - 1)
    var i = upper
    while lower < i:
      result.add i
      if i < low(int64) - step: break
      i += step

proc collectRange(v: Value, rng: Value, outs: var seq[Value]) =
  case v.kind
  of vkNil:
    discard
  of vkList:
    for i in sliceIndices(rng, int64(v.listItems.len)):
      outs.add v.listItems[int(i)]
  of vkNode:
    if v.isIndexedValue:
      for i in sliceIndices(rng, v.indexedSize):
        outs.add readIndexedValue(v, newInt(i))
    else:
      for i in sliceIndices(rng, int64(v.body.len)):
        outs.add v.body[int(i)]
  of vkStream:
    let start = rng.rangeStart
    var stop = rng.rangeStop
    let step = rng.rangeStep
    if start < 0 or stop < 0 or step <= 0:
      raise newException(GeneError,
        "a Range over a Stream reads forward: its bounds and step must not be negative")
    if rng.rangeInclusive: inc stop
    var index = 0'i64
    while index < stop and v.streamHasNext():
      let item = checkedStreamNext(v, "Path range")
      if index >= start and (index - start) mod step == 0:
        outs.add item
      inc index
  else:
    raisePathNotIndexable(v, rng)

proc regexKeyMatches(re: Value, key: string): bool =
  regexFindBounds(re, key, 0).found

proc collectRegex(v: Value, re: Value, outs: var seq[Value]) =
  case v.kind
  of vkNil:
    discard
  of vkMap:
    for key, val in v.mapEntries:
      if regexKeyMatches(re, key): outs.add val
  of vkNode:
    for key, val in v.props:
      if regexKeyMatches(re, key): outs.add val
    if v.isMapLikeNode:
      for key in v.mapLikeKeys:
        if not v.props.hasKey(key) and regexKeyMatches(re, key):
          let found = v.mapLikeLookup(key)
          if not found.isMissing: outs.add found
  of vkHashMap:
    for entry in v.hashMapEntries:
      if entry.key.kind == vkString and regexKeyMatches(re, entry.key.strVal):
        outs.add entry.val
  of vkNamespace, vkModule:
    let ns = if v.kind == vkModule: v.moduleRootNamespace else: v
    for name in replMemberNames(v):
      if regexKeyMatches(re, name):
        let member = ns.exportedBinding(name)
        if not member.isMissing: outs.add member
  else:
    raise newException(GeneError,
      pathTypeLabel(v) & " has no keys, so a Regex segment cannot select " &
      "from it; to match a string write ($path/match re)")

proc lookupAsKey(v, key: Value): Value =
  ## `($path/as_key x)`: the entry whose key is `x`, never a message, a guard,
  ## or `*`. A name is the Str key; a HashMap also answers an exact-value key.
  ## A key of a kind no container can hold is a miss.
  if v.kind == vkHashMap and key.kind notin {vkString, vkSymbol}:
    for entry in v.hashMapEntries:
      if semanticEqual(entry.key, key): return entry.val
    return MISSING
  case key.kind
  of vkString:
    staticLookup(v, key)
  of vkSymbol:
    staticLookup(v, newStr(key.symVal))
  of vkInt, vkFloat:
    staticLookup(v, key)
  else:
    MISSING

proc pathMessageSegment(seg: Value): Value =
  if seg.kind == vkString: seg else: newStr(seg.symVal)

proc expandOne(c: PathCursor, kind: PathSegKind, seg, v: Value,
               outs: var seq[Value]): bool =
  ## Apply a singular selector or a transform. False means a miss.
  case kind
  of pskKey, pskInt:
    let r = staticLookup(v, if seg.kind == vkSymbol: seg else: seg)
    if r.isMissing: return false
    outs.add r
  of pskAsKey:
    let r = lookupAsKey(v, seg.body[0])
    if r.isMissing: return false
    outs.add r
  else:
    discard
  true

proc expandSelectorList(c: PathCursor, list, v: Value, outs: var seq[Value]) =
  for element in list.listItems:
    let kind = classifyPathSegment(element)
    case kind
    of pskRange: collectRange(v, element, outs)
    of pskRegex: collectRegex(v, element, outs)
    else: discard expandOne(c, kind, element, v, outs)

proc expand(c: PathCursor, i: int, v: Value, outs: var seq[Value],
            gen: var Value) =
  ## Feed `v` to segment `i`: its results go to `outs`, or a lazily pulled
  ## Stream to `gen`. No results from a selector is a miss.
  let seg = c.segs[i]
  let kind = c.kinds[i]
  case kind
  of pskKey, pskInt, pskAsKey:
    if not c.expandOne(kind, seg, v, outs):
      c.missLookahead(i + 1)
  of pskMessage:
    outs.add applyPathMessageSegment(seg.pathMessageSegment, v, c.scope)
  of pskOptMessage:
    if not v.isAbsent:
      outs.add applyPathMessageSegment(seg.pathMessageSegment, v, c.scope)
  of pskHeldMessage:
    outs.add applyPathHeldMessage(seg, v, c.scope)
  of pskCallStage:
    outs.add applySelectorCallStage(seg, v)
  of pskCallable:
    var callArgs = [v]
    outs.add applyCall(seg, callArgs, NamedArgs(), c.scope)
  of pskGenerator:
    var callArgs = [v]
    let produced = applyCall(seg, callArgs, NamedArgs(), c.scope)
    if produced.kind == vkStream: gen = produced
    else: outs.add produced
  of pskMatch:
    if v.kind != vkString:
      raise newException(GeneError,
        "$path/match expects a Str, got " & pathTypeLabel(v))
    let matched = regexMatchValue(seg.body[0], v.strVal, 0,
                                  builtInTypeHead(c.scope, "Match"))
    if matched.found: outs.add matched.value
    else: c.missLookahead(i + 1)
  of pskGuardOpt:
    if not v.isAbsent: outs.add v
  of pskGuardBang:
    if v.isAbsent: raisePathMissingAt(c.path, i, "nil", c.scope)
    outs.add v
  of pskPredicate:
    var callArgs = [v]
    let verdict = applyCall(seg.props["callback"], callArgs, NamedArgs(), c.scope)
    if verdict.kind != vkBool:
      raise newException(GeneError,
        "a Predicate callback must answer a Bool, got " & pathTypeLabel(verdict))
    if verdict.boolVal: outs.add v
  of pskChildren:
    collectChildren(v, outs, gen)
  of pskProps:
    collectProps(v, outs)
  of pskDescendants:
    collectDescendants(v, outs)
  of pskList:
    c.expandSelectorList(seg, v, outs)
  of pskRange:
    collectRange(v, seg, outs)
  of pskRegex:
    collectRegex(v, seg, outs)
  of pskNested:
    discard   # spliced away by flattenPathSegments

proc next(c: PathCursor, found: var Value): bool =
  ## The next value that completes the Path, depth-first in written order.
  while c.frames.len > 0:
    let top = c.frames.high
    var v: Value
    if c.frames[top].src.kind == vkStream:
      let stream = c.frames[top].src
      if not stream.streamHasNext():
        c.frames.setLen(top)
        continue
      v = checkedStreamNext(stream, "Path")
    elif c.frames[top].pos < c.frames[top].vals.len:
      v = c.frames[top].vals[c.frames[top].pos]
      inc c.frames[top].pos
    else:
      c.frames.setLen(top)
      continue
    let i = c.frames[top].i
    if i == c.segs.len:
      found = v
      return true
    var outs: seq[Value]
    var gen = NIL
    c.expand(i, v, outs, gen)
    if gen.kind == vkStream:
      c.frames.add PathFrame(i: i + 1, src: gen)
    elif outs.len > 0:
      c.frames.add PathFrame(i: i + 1, vals: outs, pos: 0, src: NIL)
  false

proc pathSegmentSimple(seg: Value): bool =
  ## A segment the single-value loop in `applySelector` handles on its own.
  case seg.kind
  of vkInt, vkFloat, vkProtocolMessage, vkFfiCallable:
    true
  of vkString:
    let text = seg.strVal
    not (text.len == 1 and text[0] in {'?', '!', '*'})
  of vkSymbol:
    not seg.symVal.isSpecialPathText
  of vkFunction:
    not FunctionProto(seg.fnCode).isGenerator
  of vkNativeFn:
    not (seg.isPathMarker(gPathChildren) or seg.isPathMarker(gPathProps) or
         seg.isPathMarker(gPathDescendants))
  of vkNode:
    if seg.isSelectorKeySegment or seg.isSelectorCallStage: true
    elif seg.isSelector:
      var simple = true
      for inner in seg.body:
        if not inner.pathSegmentSimple:
          simple = false
          break
      simple
    else: false
  else:
    false

proc pathNeedsEngine(selector: Value): bool =
  for seg in selector.body:
    if not seg.pathSegmentSimple:
      return true
  false

proc pathFirst(selector, root: Value, scope: Scope): Value =
  ## The first value that completes the Path, or MISSING.
  let cursor = newPathCursor(selector, root, scope)
  defer: cursor.closeAll()
  var found: Value
  if cursor.next(found): found else: MISSING

proc pullPathCursor(stream: Value): StreamPullResult {.nimcall.} =
  let cursor = PathCursor(stream.streamInputState)
  var found: Value
  if cursor.next(found):
    StreamPullResult(has: true, item: found)
  else:
    StreamPullResult(has: false, item: NIL)

proc closePathCursor(stream: Value) {.nimcall.} =
  let cursor = PathCursor(stream.streamInputState)
  if cursor != nil: cursor.closeAll()

proc pathAll(selector, root: Value, scope: Scope): Value =
  ## Every result as a lazy Stream.
  let cursor = newPathCursor(selector, root, scope)
  newLazyStream(NIL, pullPathCursor, close = closePathCursor,
                inputState = cursor)

# ---------------------------------------------------------------------------
# Messages on a Path value
# ---------------------------------------------------------------------------

proc requirePathReceiver(name: string, args: openArray[Value], arity: int) =
  if args.len != arity or not args[0].isSelector:
    raise newException(GeneError,
      name & " expects a Path receiver and " & $(arity - 1) & " argument(s)")

proc pathScopeOf(call: ptr NativeCall): Scope =
  if call != nil and call.dispatchScope != nil: call.dispatchScope
  elif activeVmScope != nil: activeVmScope[]
  else: currentApplication().builtinsScope()

proc biPathFirst(args: openArray[Value], call: ptr NativeCall): Value {.nimcall.} =
  requirePathReceiver("Path/first", args, 2)
  applySelector(args[0], args[1], pathScopeOf(call))

proc biPathAll(args: openArray[Value], call: ptr NativeCall): Value {.nimcall.} =
  requirePathReceiver("Path/all", args, 2)
  pathAll(args[0], args[1], pathScopeOf(call))

proc biPathHas(args: openArray[Value], call: ptr NativeCall): Value {.nimcall.} =
  requirePathReceiver("Path/has?", args, 2)
  newBool(not pathFirst(args[0], args[1], pathScopeOf(call)).isMissing)

proc biPathSegments(args: openArray[Value]): Value {.nimcall.} =
  if args.len != 1 or not args[0].isSelector:
    raise newException(GeneError, "Path/segments expects a Path receiver")
  newList(copyItems(args[0].body))

proc biPathSize(args: openArray[Value]): Value {.nimcall.} =
  if args.len != 1 or not args[0].isSelector:
    raise newException(GeneError, "Path/size expects a Path receiver")
  newInt(args[0].body.len)

proc newPathLike(path: Value, body: seq[Value]): Value =
  newNode(newSym("Path"), props = copyEntries(path.props), body = body)

proc biPathParent(args: openArray[Value]): Value {.nimcall.} =
  if args.len != 1 or not args[0].isSelector:
    raise newException(GeneError, "Path/parent expects a Path receiver")
  let body = args[0].body
  newPathLike(args[0], (if body.len == 0: @[] else: copyItems(body[0 ..< body.len - 1])))

proc biPathLast(args: openArray[Value]): Value {.nimcall.} =
  if args.len != 1 or not args[0].isSelector:
    raise newException(GeneError, "Path/last expects a Path receiver")
  if args[0].body.len == 0: NIL else: args[0].body[^1]

proc biPathAppend(args: openArray[Value]): Value {.nimcall.} =
  if args.len < 1 or not args[0].isSelector:
    raise newException(GeneError, "Path/append expects a Path receiver")
  var body = copyItems(args[0].body)
  for i in 1 ..< args.len: body.add args[i]
  validatePathSegments(body)
  newPathLike(args[0], body)

proc biPathConcat(args: openArray[Value]): Value {.nimcall.} =
  if args.len != 2 or not args[0].isSelector or not args[1].isSelector:
    raise newException(GeneError, "Path/concat expects two Paths")
  var body = copyItems(args[0].body)
  for seg in args[1].body: body.add seg
  newPathLike(args[0], body)

proc pathSegmentKinds(path: Value): seq[PathSegKind] =
  var segs: seq[Value]
  flattenPathSegments(path.body, segs)
  for seg in segs: result.add classifyPathSegment(seg)

proc biPathSingular(args: openArray[Value]): Value {.nimcall.} =
  if args.len != 1 or not args[0].isSelector:
    raise newException(GeneError, "Path/singular? expects a Path receiver")
  for kind in pathSegmentKinds(args[0]):
    if kind.pathKindIsPlural: return FALSE
  TRUE

proc biPathSelector(args: openArray[Value]): Value {.nimcall.} =
  ## Every segment is a selector or a guard, and none is read-only, so the Path
  ## can be written.
  if args.len != 1 or not args[0].isSelector:
    raise newException(GeneError, "Path/selector? expects a Path receiver")
  for kind in pathSegmentKinds(args[0]):
    if not (kind.pathKindIsSelector or kind.pathKindIsGuard) or
        kind.pathKindIsReadOnly:
      return FALSE
  TRUE

proc installPathMessages(methods: var Table[string, Value]) =
  methods["first"] = builtinNativeCallFn("Path/first", biPathFirst,
                                         acceptsNamed = false)
  methods["all"] = builtinNativeCallFn("Path/all", biPathAll,
                                       acceptsNamed = false)
  methods["has?"] = builtinNativeCallFn("Path/has?", biPathHas,
                                        acceptsNamed = false)
  methods["segments"] = builtinNativeFn("Path/segments", biPathSegments)
  methods["size"] = builtinNativeFn("Path/size", biPathSize)
  methods["parent"] = builtinNativeFn("Path/parent", biPathParent)
  methods["last"] = builtinNativeFn("Path/last", biPathLast)
  methods["append"] = builtinNativeFn("Path/append", biPathAppend)
  methods["concat"] = builtinNativeFn("Path/concat", biPathConcat)
  methods["singular?"] = builtinNativeFn("Path/singular?", biPathSingular)
  methods["selector?"] = builtinNativeFn("Path/selector?", biPathSelector)

# ---------------------------------------------------------------------------
# The `$path` namespace
# ---------------------------------------------------------------------------

proc biPathChildrenFn(args: openArray[Value], call: ptr NativeCall): Value
    {.nimcall.} =
  ## `($path/children v)`: the children of `v` as a List, so the segment also
  ## works as an ordinary function.
  requireOne("path/children", args)
  var outs: seq[Value]
  var gen = NIL
  collectChildren(args[0], outs, gen)
  if gen.kind == vkStream:
    while gen.streamHasNext(): outs.add checkedStreamNext(gen, "path/children")
  newList(outs)

proc biPathPropsFn(args: openArray[Value]): Value {.nimcall.} =
  requireOne("path/props", args)
  var outs: seq[Value]
  collectProps(args[0], outs)
  newList(outs)

proc biPathDescendantsFn(args: openArray[Value]): Value {.nimcall.} =
  requireOne("path/descendants", args)
  var outs: seq[Value]
  collectDescendants(args[0], outs)
  newList(outs)

proc biPathMatchSegment(args: openArray[Value]): Value {.nimcall.} =
  ## `($path/match re)`: a transform segment that yields the Match of `re` on a
  ## Str, or a miss.
  requireOne("path/match", args)
  if args[0].kind != vkRegex:
    raise newException(GeneError, "$path/match expects a Regex")
  newNode(newSym("path_match"), body = @[args[0]])

proc biPathExists(args: openArray[Value], call: ptr NativeCall): Value {.nimcall.} =
  ## `($path/exists? path value)`: true when `path` finds a value, even a stored
  ## `nil` or `false`.
  if args.len != 2:
    raise newException(GeneError,
      "path/exists? expects 2 arguments, got " & $args.len)
  if not args[0].isSelector:
    raise newException(GeneError, "$path/exists? expects a Path and a value")
  newBool(not pathFirst(args[0], args[1], pathScopeOf(call)).isMissing)

proc biPathTraversal(args: openArray[Value]): Value {.nimcall.} =
  ## `($path/traversal v)`: what a Path can do with `v`, read from the two
  ## traversal protocols. `^list` and `^map` say whether it is reached by
  ## position or by name; the sizes are `-1` when unknown, and absent when the
  ## value has no such view.
  requireOne("path/traversal", args)
  let v = args[0]
  var props = initPropTable()
  var list = false
  var map = false
  var listSize = -1'i64
  var mapSize = -1'i64
  case v.kind
  of vkList:
    list = true
    listSize = int64(v.listItems.len)
  of vkMap:
    map = true
    mapSize = int64(v.mapEntries.len)
  of vkHashMap:
    map = true
    mapSize = int64(v.hashMapEntries.len)
  of vkNode:
    list = true
    map = true
    listSize = (if v.isIndexedValue: v.indexedSize else: int64(v.body.len))
    mapSize = int64(v.props.len)
    if v.isMapLikeNode:
      mapSize = int64(v.mapLikeKeys.len)
  of vkStream:
    list = true
  of vkRange:
    list = true
    var n: int64
    if rangeCountValue(v).tryIntVal(n): listSize = n
  of vkNamespace, vkModule:
    map = true
    mapSize = int64(replMemberNames(v).len)
  else:
    discard
  props["list"] = newBool(list)
  props["map"] = newBool(map)
  if list: props["list_size"] = newInt(listSize)
  if map: props["map_size"] = newInt(mapSize)
  newMap(props)

proc biPredicateConstruct(args: openArray[Value], call: ptr NativeCall): Value
    {.nimcall.} =
  var callback = NIL
  var given = false
  if args.len == 1:
    callback = args[0]
    given = true
  elif args.len > 1:
    raise newException(GeneError,
      "Predicate expects one callback, got " & $args.len & " arguments")
  if call != nil:
    for i, name in call.namedNames:
      if name != "callback":
        raise newException(GeneError,
          "Predicate got unexpected named argument: " & name)
      if given:
        raise newException(GeneError,
          "Predicate got the callback both positionally and by name")
      callback = call.namedValues[i]
      given = true
  if not given:
    raise newException(GeneError,
      "Predicate requires a callback: (Predicate f) or (Predicate ^callback f)")
  if not callback.isPathCallableValue or not callback.acceptsOneArgument:
    raise newException(GeneError,
      "a Predicate callback must be a function that accepts one argument")
  var props = initPropTable()
  props["callback"] = strengthenStoredValue(callback)
  newNode(gPredicateType, props = props)

proc registerPathBuiltins(root: Scope) =
  ## `$path`: the Path built-ins, and the Predicate type with its combinators
  ## (written in Gene, lib/path_lib.gene).
  let pathScope = newScope(root)
  gPathChildren = sharedBuiltinNative("path/children",
    builtinNativeCallFn("path/children", biPathChildrenFn, acceptsNamed = false,
                        acceptsOnePositional = true))
  gPathProps = sharedBuiltinNative("path/props",
    builtinNativeFn("path/props", biPathPropsFn, acceptsOnePositional = true))
  gPathDescendants = sharedBuiltinNative("path/descendants",
    builtinNativeFn("path/descendants", biPathDescendantsFn,
                    acceptsOnePositional = true))
  # `sharedBuiltinNative` takes the surface lock itself, so the constructor is
  # made before this block takes it.
  let predicateCtor = sharedBuiltinNative("Predicate/construct",
    builtinNativeCallFn("Predicate/construct", biPredicateConstruct))
  withBuiltinSurfaceLock:
    if gBuiltinTypeSingletons.hasKey("Predicate"):
      gPredicateType = gBuiltinTypeSingletons["Predicate"]
    else:
      let ctor = predicateCtor
      gPredicateType = newType("Predicate", NIL, @[], @[], nil)
      gPredicateType.setTypeNativeCtor(ctor)
      gBuiltinTypeSingletons["Predicate"] = gPredicateType
      gBuiltinSurfaceTypes.incl gPredicateType.bits
  pathScope.define("children", gPathChildren)
  pathScope.define("props", gPathProps)
  pathScope.define("descendants", gPathDescendants)
  pathScope.define("as_key", builtinNativeFn("path/as_key", biSelectorKey))
  pathScope.define("match", builtinNativeFn("path/match", biPathMatchSegment))
  pathScope.define("traversal", builtinNativeFn("path/traversal", biPathTraversal))
  pathScope.define("exists?", builtinNativeCallFn("path/exists?", biPathExists,
                                                  acceptsNamed = false))
  pathScope.define("Predicate", gPredicateType)
  # The combinators build Predicates from Predicates and need closures, which a
  # native function cannot carry, so they are Gene.
  let libImpl = newScope(root)
  libImpl.define("Predicate", gPredicateType)
  let libChunk = compileSource(embeddedModuleSource("gene/path_lib"),
    "<builtin gene/path_lib>", useLocalSlots = false)
  discard run(libChunk, libImpl)
  for (exported, internal) in [("head", "head"), ("not", "negate"),
                               ("and", "all_of"), ("or", "any_of")]:
    var value: Value
    if libImpl.lookupOptional(internal, value):
      pathScope.define(exported, value)
  root.define("path", newNamespace("path", pathScope))
