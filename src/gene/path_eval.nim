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

proc validatePathParts(body: openArray[Value], plural: var bool) =
  ## Nested Paths splice into the same walk. A plural segment on either
  ## side of a splice rules out every subsequent assertion.
  for i, seg in body:
    let kind = classifyPathSegment(seg)
    if kind.pathKindIsPlural: plural = true
    if plural and kind == pskGuardBang:
      raise newException(GeneError, BangAfterPluralError)
    case kind
    of pskCallable, pskGenerator:
      if seg.kind == vkFunction and not seg.acceptsOneArgument:
        raise newException(GeneError,
          "Path segment " & $(i + 1) & " (" & seg.print() &
          ") must accept one argument")
    of pskList:
      # A List of selectors belongs to one family: positional (Ints and
      # Ranges) or named (names and Regexes). Mixing within a family is free;
      # mixing families is a mistake even on a Node, whose body and props are
      # addressed apart.
      var positional = false
      var named = false
      for element in seg.listItems:
        let inner = classifyPathSegment(element)
        case inner
        of pskInt, pskRange: positional = true
        of pskKey, pskAsKey, pskRegex: named = true
        else:
          raise newException(GeneError,
            "Path segment " & $(i + 1) & ": a List of segments holds Ints and " &
            "Ranges, or names and Regexes, not " & element.print())
      if positional and named:
        raise newException(GeneError,
          "Path segment " & $(i + 1) & ": a List of segments is all positions " &
          "(Ints, Ranges) or all names (Strs, Symbols, Regexes), not both: " &
          seg.print())
    of pskNested:
      validatePathParts(seg.body, plural)
    else:
      discard

proc validatePathSegments(body: openArray[Value]) =
  var plural = false
  validatePathParts(body, plural)

proc raisePathMissingAt(path: Value, at: int, found: string, scope: Scope,
                        detail = "") {.noreturn.} =
  ## A required value is nil or missing: a `!` guard, or a write whose target or
  ## parent is absent. PathMissing is an Error, not a Fault: the usual case is
  ## outside data a caller wants to handle. The type is read through `scope`,
  ## so it is the running application's own.
  let message =
    if detail.len > 0: detail
    else: "Path ! guard failed at segment " & $(at + 1) & ": the value is " &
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

proc raiseWriteParentMissing(path: Value, at: int, scope: Scope, nilParent: bool,
                             operation = "set") {.noreturn.} =
  if nilParent:
    raisePathMissingAt(path, at, "nil", scope,
      "Path " & operation & ": the parent of segment " & $(at + 1) & " is nil")
  raisePathMissingAt(path, at, "missing", scope,
    "Path write: segment " & $(at + 1) & " found nothing; the parent of a " &
    "write must exist (guard it with ? to skip)")

proc setPathSelector(parts: openArray[Value]): Value =
  # Direct writes use interned Symbols; public Path segments use Str names.
  var body = newSeq[Value](parts.len)
  for i, part in parts:
    body[i] = if part.isSymbolValue: newStr(part.symVal) else: part
  newNode(newSym("Path"), body = body)

proc raiseSetPathMissing(parts: openArray[Value], at: int, nilParent: bool) {.noreturn.} =
  raiseWriteParentMissing(setPathSelector(parts), at, pathReadScope(), nilParent)

# ---------------------------------------------------------------------------
# The walker
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# Targets: the concrete slots a selector names in one parent
# ---------------------------------------------------------------------------

type
  PathTarget = object
    ## One slot of a parent. A position is normalized against the parent's size
    ## when the segment is entered; an index that does not name a slot is a
    ## `miss`, never encoded as another position.
    isIndex: bool
    miss: bool
    index: int64     ## a non-negative position, when not a miss
    key: string      ## the name, for a key target
    raw: string      ## the position as written, for a miss's message
    hashEntry: int   ## entry offset for a HashMap, whose keys retain their type

proc isIndexedValue(v: Value): bool =
  v.kind == vkNode and v.isIndexedNode

proc indexedSize(v: Value): int64 =
  let sizeFn = v.head.readyCoreWitness(cvSize)
  let size = indexReadSize(v, sizeFn)
  var n: int64
  if not size.tryIntVal(n): n = 0
  n

proc containerSize(parent: Value): int64 =
  ## The number of positions a Path can address in `parent`, or -1 when it has
  ## none.
  case parent.kind
  of vkList: int64(parent.listItems.len)
  of vkNode:
    if parent.isIndexedValue: parent.indexedSize else: int64(parent.body.len)
  else: -1

proc indexTarget(size: int64, raw: Value): PathTarget =
  ## A position as a target, normalized the way a read normalizes it: negative
  ## counts from the end, a whole Float is its Int, and anything else that does
  ## not name an item is a miss.
  let n = normalizeNumericIndex(raw, newInt(size), false)
  if n.isMissing:
    return PathTarget(isIndex: true, miss: true, raw: raw.print())
  PathTarget(isIndex: true, index: n.intVal)

proc visibleMapLikeKeys(node: Value): seq[string] =
  ## The entries a Path sees in a user `MapLike`: the protocol's keys without
  ## the type's declared fields, which are its storage, not its entries.
  var seen = initHashSet[string]()
  for field in node.head.typeFields: seen.incl field.name
  for key in node.mapLikeKeys:
    if not seen.containsOrIncl(key): result.add key

type
  PathSlice = object
    pos, stop, step: int64

  TargetCursor = object
    ## One selector on one parent. A List opens each alternative only when
    ## the previous one runs out. Only overlapping alternatives need a set.
    segment: Value
    kind: PathSegKind
    part: int
    size: int64
    slice: PathSlice
    regex: Value
    keyPos: int
    keys: seq[string] # protocol and namespace keys have no indexed accessor
    seenIndexes: HashSet[int64]
    seenNames: HashSet[string]

proc pathSlice(rng: Value, n: int64): PathSlice =
  ## The positions a Range selects among `n` items, by the slice rules of
  ## JSONPath RFC 9535 §2.3.4: negative bounds count from the end, bounds are
  ## clipped to the size, a negative step walks backward, a zero step selects
  ## nothing. `^^include_end` includes the stop position, and an excluded
  ## start is stepped over after the written start is resolved.
  let step = rng.rangeStep
  if step == 0: return
  template norm(x: int64): int64 =
    (if x >= 0: x else: n + x)
  var start = norm(rng.rangeOriginalStart)
  if rng.rangeStartExcluded:
    if (step > 0 and start > high(int64) - step) or
        (step < 0 and start < low(int64) - step):
      return
    start += step
  var stop = norm(rng.rangeStop)
  if rng.rangeInclusive:
    if step > 0:
      if stop < high(int64): inc stop
    else:
      if stop > low(int64): dec stop
  result.step = step
  if step > 0:
    result.pos = min(max(start, 0'i64), n)
    result.stop = min(max(stop, 0'i64), n)
  else:
    result.pos = min(max(start, -1'i64), n - 1)
    result.stop = min(max(stop, -1'i64), n - 1)

proc nextPosition(s: var PathSlice, t: var PathTarget): bool =
  if s.step == 0 or (if s.step > 0: s.pos >= s.stop else: s.pos <= s.stop):
    return false
  t = PathTarget(isIndex: true, index: s.pos)
  if s.step > 0 and s.pos > high(int64) - s.step:
    s.pos = s.stop
  else:
    # A selected position is non-negative, so a negative step cannot underflow.
    s.pos += s.step
  true

proc startRegex(c: var TargetCursor, parent, re: Value) =
  c.regex = re
  c.keyPos = 0
  case parent.kind
  of vkMap, vkHashMap: discard
  of vkNode:
    if parent.isMapLikeNode: c.keys = parent.visibleMapLikeKeys
  of vkNamespace, vkModule:
    c.keys = replMemberNames(parent)
  else:
    raise newException(GeneError,
      pathTypeLabel(parent) & " has no keys, so a Regex segment cannot select " &
      "from it; to match a string write ($path/match re)")

proc nextRegexTarget(c: var TargetCursor, parent: Value, t: var PathTarget): bool =
  while true:
    let i = c.keyPos
    var key: string
    if parent.kind == vkMap:
      if i >= parent.mapEntries.len: return false
      key = parent.mapEntries.propKeyAtCopy(i)
    elif parent.kind == vkNode and not parent.isMapLikeNode:
      if i >= parent.props.len: return false
      key = parent.props.propKeyAtCopy(i)
    elif parent.kind == vkHashMap:
      if i >= parent.hashMapEntries.len: return false
      let k = parent.hashMapEntries[i].key
      if k.kind != vkString:
        inc c.keyPos
        continue
      key = k.strVal
    else:
      if i >= c.keys.len: return false
      key = c.keys[i]
    inc c.keyPos
    if regexFindBounds(c.regex, key, 0).found:
      t = PathTarget(key: key, hashEntry: i)
      return true

proc hashKeyTarget(parent, key: Value): PathTarget =
  ## Use the actual entry for both lookup and deduplication. An escaped
  ## Symbol and a Str with the same text can name different entries.
  beginKeyOperation(parent)
  defer: endKeyOperation()
  let entry = if key.isHashStable:
                findHashMapEntry(parent, key, semanticHash(key))
              else:
                findHashMapKey(parent.hashMapEntries, key)
  PathTarget(hashEntry: entry, miss: entry < 0,
             key: (if key.kind == vkString: key.strVal else: ""))

proc initTargets(kind: PathSegKind, seg: Value): TargetCursor =
  TargetCursor(kind: kind, segment: seg, size: -1, regex: NIL)

proc nextCandidate(c: var TargetCursor, parent: Value, t: var PathTarget): bool =
  while true:
    if c.slice.nextPosition(t): return true
    if c.regex.kind == vkRegex:
      if c.nextRegexTarget(parent, t): return true
      c.regex = NIL
    var kind = c.kind
    var seg = c.segment
    if kind == pskList:
      if c.part >= seg.listItems.len: return false
      seg = seg.listItems[c.part]
      kind = classifyPathSegment(seg)
    elif c.part > 0:
      return false
    inc c.part
    case kind
    of pskInt, pskRange:
      if c.size < 0:
        c.size = containerSize(parent)
        if c.size < 0: raisePathNotIndexable(parent, seg)
      if kind == pskRange:
        c.slice = pathSlice(seg, c.size)
      else:
        t = indexTarget(c.size, seg)
        return true
    of pskKey, pskAsKey:
      let k = if kind == pskAsKey: seg.body[0] else: seg
      if parent.kind == vkHashMap:
        let key = if kind == pskKey and k.kind == vkSymbol: newStr(k.symVal) else: k
        t = hashKeyTarget(parent, key)
      elif k.kind in {vkString, vkSymbol}:
        t = PathTarget(key: k.pathSegText)
      else:
        raise newException(GeneError,
          "a Path through $path/as_key needs a name here, got " & pathTypeLabel(k))
      return true
    of pskRegex:
      c.startRegex(parent, seg)
    else:
      raise newException(GeneError,
        "a Path segment that selects slots must be a name, an Int, a List, a " &
        "Range, or a Regex, not " & seg.print())

proc nextTarget(c: var TargetCursor, parent: Value, t: var PathTarget): bool =
  while c.nextCandidate(parent, t):
    if c.kind != pskList: return true
    if t.miss and parent.kind == vkHashMap:
      return true
    elif t.miss:
      if not c.seenNames.containsOrIncl(t.raw): return true
    elif parent.kind == vkHashMap:
      if not c.seenIndexes.containsOrIncl(int64(t.hashEntry)): return true
    elif t.isIndex:
      if not c.seenIndexes.containsOrIncl(t.index): return true
    elif not c.seenNames.containsOrIncl(t.key):
      return true
  false

proc buildTargets(parent: Value, kind: PathSegKind, seg: Value,
                  targets: var seq[PathTarget]) =
  ## Writes snapshot each parent's slots before mutation can shift them.
  var cursor = initTargets(kind, seg)
  var t: PathTarget
  while cursor.nextTarget(parent, t):
    targets.add t

proc targetSegment(t: PathTarget): Value =
  if t.isIndex: newInt(t.index) else: newStr(t.key)

proc targetRead(parent: Value, t: PathTarget): Value =
  ## The value in a slot, or MISSING.
  if t.miss: return MISSING
  if parent.kind == vkHashMap: return parent.hashMapEntries[t.hashEntry].val
  if t.isIndex: readIndexedValue(parent, newInt(t.index))
  else: staticLookup(parent, newStr(t.key))

proc targetPresent(parent: Value, t: PathTarget): bool =
  not targetRead(parent, t).isMissing

proc targetValue(parent: Value, t: PathTarget): Value =
  ## The current child, or nil when there is none.
  let found = targetRead(parent, t)
  if found.isMissing: NIL else: found

proc targetLabel(t: PathTarget): string =
  if t.isIndex: "position " & (if t.miss: t.raw else: $t.index)
  else: "key '" & t.key & "'"

# ---------------------------------------------------------------------------
# Lazy selector frames
# ---------------------------------------------------------------------------

type
  LazyKind = enum
    lkChildren      ## a List or a Node's body (or an indexed type), by position
    lkStream        ## a Stream, pulled as the walker asks
    lkStreamRange   ## a Range over a Stream: a forward read to the stop bound
    lkDescendants   ## every descendant, depth first
    lkTargets       ## the slots a List, Range, or Regex selector names

  Lazy = ref object
    ## A selector's results, produced one at a time. First mode stops pulling
    ## at the first value that completes the Path, so nothing after it is read,
    ## called, or pulled.
    kind: LazyKind
    parent: Value
    i: int
    n: int64
    stream: Value
    start, stop, step, index: int64
    stack: seq[Value]
    targets: TargetCursor

  PathFrame = object
    i: int            ## the segment the values below feed into
    vals: seq[Value]  ## a snapshot, for results with no cost to produce
    pos: int
    lazy: Lazy

  PathCursor = ref object of RootObj
    path: Value       ## the Path being walked, for error values
    segs: seq[Value]
    kinds: seq[PathSegKind]
    frames: seq[PathFrame]
    scope: Scope
    writeOp: string   ## nonempty for a strict walk of a write's parent

proc newPathCursor(path, root: Value, scope: Scope,
                   parentEnd = -1, writeOp = ""): PathCursor =
  # A literal Path (`(Path "a" [0 [1 2]])`) is built at compile time, so its
  # build checks run here, before the first segment is read.
  validatePathSegments(path.body)
  result = PathCursor(path: path, scope: scope, writeOp: writeOp)
  flattenPathSegments(path.body, result.segs)
  # Walk only the parent prefix, but report the original Path on failure.
  if parentEnd >= 0: result.segs.setLen(parentEnd)
  for seg in result.segs:
    result.kinds.add classifyPathSegment(seg)
  result.frames.add PathFrame(i: 0, vals: @[root], pos: 0)

proc closeLazy(lz: Lazy) =
  if lz != nil and lz.stream.kind == vkStream:
    try: lz.stream.closeStream()
    except CatchableError: discard

proc closeAll(c: PathCursor) =
  for frame in c.frames: closeLazy(frame.lazy)
  c.frames.setLen(0)

proc missLookahead(c: PathCursor, at: int, nilParent = false) =
  ## A branch ended in a miss before segment `at`. A later `?` just ends the
  ## branch. Otherwise a `!` makes the miss an error, and so does a write's
  ## parent walk: the parent of a write must exist.
  for j in at ..< c.segs.len:
    case c.kinds[j]
    of pskGuardBang:
      raisePathMissingAt(c.path, j, "missing", c.scope)
    of pskGuardOpt:
      return
    else:
      discard
  if c.writeOp.len > 0:
    raiseWriteParentMissing(c.path, at - 1, c.scope, nilParent, c.writeOp)

proc pathNoChildren(target: Value, what: string) =
  raise newException(GeneError,
    pathTypeLabel(target) & " has no " & what & " for a path to select" &
    (if what == "children":
       "; `*` reads the children of a Node, a List, or a Stream"
     elif what == "props": "; props reads the props of a Node"
     else: ""))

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

proc isDescendantContainer(v: Value): bool =
  v.kind in {vkList, vkMap, vkHashMap, vkNode}

proc lazyNext(lz: Lazy, v: var Value): bool =
  ## The next value of a lazy selector, or false when it is spent.
  case lz.kind
  of lkChildren:
    case lz.parent.kind
    of vkList:
      if lz.i >= lz.parent.listItems.len: return false
      v = lz.parent.listItems[lz.i]
    of vkNode:
      if lz.parent.isIndexedValue:
        if int64(lz.i) >= lz.n: return false
        let item = readIndexedValue(lz.parent, newInt(lz.i))
        v = if item.isMissing: NIL else: item
      else:
        if lz.i >= lz.parent.body.len: return false
        v = lz.parent.body[lz.i]
    else:
      return false
    inc lz.i
    true
  of lkStream:
    if not lz.stream.streamHasNext(): return false
    v = checkedStreamNext(lz.stream, "Path")
    true
  of lkStreamRange:
    # A normally exhausted slice leaves its borrowed source resumable.
    # Detach on the last yield too, since first mode never asks again.
    while lz.index < lz.stop and lz.stream.streamHasNext():
      let item = checkedStreamNext(lz.stream, "Path range")
      let at = lz.index
      inc lz.index
      if lz.index == lz.stop: lz.stream = NIL
      if at >= lz.start and (at - lz.start) mod lz.step == 0:
        v = item
        return true
    if lz.index >= lz.stop: lz.stream = NIL
    false
  of lkDescendants:
    if lz.stack.len == 0: return false
    let item = lz.stack.pop()
    v = item
    # Each stack entry is a location, even when two entries share a container.
    if item.isDescendantContainer:
      var kids: seq[Value]
      childValues(item, kids)
      for i in countdown(kids.high, 0): lz.stack.add kids[i]
    true
  of lkTargets:
    var t: PathTarget
    if not lz.targets.nextTarget(lz.parent, t): return false
    v = targetRead(lz.parent, t)
    true

proc childrenLazy(v: Value): Lazy =
  ## `*` and `$path/children`; nil has none.
  case v.kind
  of vkNil:
    nil
  of vkList:
    Lazy(kind: lkChildren, parent: v)
  of vkNode:
    Lazy(kind: lkChildren, parent: v,
         n: (if v.isIndexedValue: v.indexedSize else: 0'i64))
  of vkStream:
    Lazy(kind: lkStream, stream: v)
  else:
    pathNoChildren(v, "children")
    nil

proc descendantsLazy(v: Value): Lazy =
  if not v.isDescendantContainer: return nil
  result = Lazy(kind: lkDescendants)
  var kids: seq[Value]
  childValues(v, kids)
  for i in countdown(kids.high, 0): result.stack.add kids[i]

proc rangeLazy(v: Value, rng: Value): Lazy =
  case v.kind
  of vkNil:
    nil
  of vkStream:
    let start = rng.rangeOriginalStart
    let step = rng.rangeStep
    var stop = rng.rangeStop
    if start < 0 or stop < 0 or step <= 0:
      raise newException(GeneError,
        "a Range over a Stream reads forward: its bounds and step must not be negative")
    if rng.rangeInclusive and stop < high(int64): inc stop
    if rng.rangeStart >= stop: return nil
    Lazy(kind: lkStreamRange, stream: v, start: rng.rangeStart, stop: stop, step: step)
  else:
    Lazy(kind: lkTargets, parent: v, targets: initTargets(pskRange, rng))

proc drainLazy(lz: Lazy, outs: var seq[Value]) =
  if lz == nil: return
  var v: Value
  while lz.lazyNext(v): outs.add v
  closeLazy(lz)

proc collectProps(v: Value, outs: var seq[Value]) =
  case v.kind
  of vkNil:
    discard
  of vkNode:
    for _, val in v.props: outs.add val
  else:
    pathNoChildren(v, "props")

proc lookupAsKey(v, key: Value): Value =
  ## `($path/as_key x)`: the entry whose key is `x`, never a message, a guard,
  ## or `*`. A HashMap compares the key itself, so a Symbol key is not the Str
  ## key with the same text; any other container reads a name by its text. A
  ## key of a kind no container can hold is a miss.
  if v.kind == vkHashMap:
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

proc expand(c: PathCursor, i: int, v: Value, outs: var seq[Value],
            lazy: var Lazy) =
  ## Feed `v` to segment `i`: its results go to `outs`, or a lazy selector to
  ## `lazy`. No results from a selector is a miss.
  let seg = c.segs[i]
  let kind = c.kinds[i]
  case kind
  of pskKey, pskInt:
    let r = staticLookup(v, seg)
    if r.isMissing: c.missLookahead(i + 1, v.isAbsent)
    else: outs.add r
  of pskAsKey:
    let r = lookupAsKey(v, seg.body[0])
    if r.isMissing: c.missLookahead(i + 1, v.isAbsent)
    else: outs.add r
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
    if produced.kind == vkStream: lazy = Lazy(kind: lkStream, stream: produced)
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
    lazy = childrenLazy(v)
  of pskProps:
    collectProps(v, outs)
  of pskDescendants:
    lazy = descendantsLazy(v)
  of pskList, pskRegex:
    if v.isAbsent:
      c.missLookahead(i + 1)
    else:
      lazy = Lazy(kind: lkTargets, parent: v, targets: initTargets(kind, seg))
  of pskRange:
    lazy = rangeLazy(v, seg)
  of pskNested:
    discard   # spliced away by flattenPathSegments

proc next(c: PathCursor, found: var Value): bool =
  ## The next value that completes the Path, depth-first in written order. It
  ## pulls one value at a time, so the walk stops reading at the first answer.
  while c.frames.len > 0:
    let top = c.frames.high
    var v: Value
    var got = false
    let lz = c.frames[top].lazy
    if lz != nil:
      got = lz.lazyNext(v)
      if not got: closeLazy(lz)
    elif c.frames[top].pos < c.frames[top].vals.len:
      v = c.frames[top].vals[c.frames[top].pos]
      inc c.frames[top].pos
      got = true
    if not got:
      c.frames.setLen(top)
      continue
    let i = c.frames[top].i
    if lz != nil and lz.kind == lkTargets and v.isMissing:
      # Empty patterns open no branches. An explicit key or index that
      # missed is a branch, subject to the same guards as a single lookup.
      c.missLookahead(i)
      continue
    if i == c.segs.len:
      found = v
      return true
    var outs: seq[Value]
    var produced: Lazy = nil
    c.expand(i, v, outs, produced)
    if produced != nil:
      c.frames.add PathFrame(i: i + 1, lazy: produced)
    elif outs.len > 0:
      c.frames.add PathFrame(i: i + 1, vals: outs, pos: 0)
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
  validatePathSegments(body)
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
  drainLazy(childrenLazy(args[0]), outs)
  newList(outs)

proc biPathPropsFn(args: openArray[Value]): Value {.nimcall.} =
  requireOne("path/props", args)
  var outs: seq[Value]
  collectProps(args[0], outs)
  newList(outs)

proc biPathDescendantsFn(args: openArray[Value]): Value {.nimcall.} =
  requireOne("path/descendants", args)
  var outs: seq[Value]
  drainLazy(descendantsLazy(args[0]), outs)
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
      # The entries a Path sees: the protocol's keys without the declared
      # fields. This can differ from the protocol's own `size`.
      mapSize = int64(v.visibleMapLikeKeys.len)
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
  pathBuildCheck = validatePathSegments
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
