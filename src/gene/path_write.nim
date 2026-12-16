## In-place writes through a Path: create, update, set, delete, and the
## computed `update_with` / `set_with` (docs/archive/path-design.md §8).
##
## A write splits the Path into a parent part and a last selector. The parent
## part is read with the same walker a query uses; the last selector names the
## slot, or slots, to write in each parent. Every container mutation goes
## through the one checked seam, `setMutableChild`, so a write cannot skip a
## gate a plain `set` enforces. Persistent writes are deferred (§12).
##
## Included by vm.nim after path_eval.nim.

type
  WriteOp = enum
    wopCreate, wopUpdate, wopSet, wopUpdateWith, wopSetWith, wopDelete

  WriteTarget = object
    isIndex: bool
    index: int64     ## a non-negative position
    key: string      ## the name, when not an index

proc writeOpName(op: WriteOp): string =
  case op
  of wopCreate: "create"
  of wopUpdate: "update"
  of wopSet: "set"
  of wopUpdateWith: "update_with"
  of wopSetWith: "set_with"
  of wopDelete: "delete"

proc raisePathExists(path: Value, key: string, scope: Scope) =
  ## `create` over a key that is already present, even one holding nil.
  let message = "Path create: the key '" & key & "' already exists"
  var props = initPropTable()
  props["_msg"] = newStr(message)
  props["path"] = path
  props["key"] = newStr(key)
  var e: ref GeneError
  new(e)
  e.msg = message
  e.errVal = newNode(builtInTypeHead(scope, "PathExists"), props = props)
  e.hasErrVal = true
  raise e

proc acceptsTwoArguments(fn: Value): bool =
  ## The `(fn [seg v] ...)` callback of `update_with` and `set_with`: callable
  ## with exactly two positional arguments. A callable whose shape is not known
  ## is accepted.
  case fn.kind
  of vkFunction:
    let proto = FunctionProto(fn.fnCode)
    if proto.requiredPositional > 2 or
        (proto.params.len < 2 and proto.restParam.len == 0):
      return false
    for parameter in proto.namedParams:
      if not parameter.defaultValue.optional:
        return false
    true
  of vkNativeFn, vkFfiCallable, vkCallableView, vkPipeline:
    true
  else:
    false

proc containerSize(parent: Value): int64 =
  ## The number of positions a write can address in `parent`, or -1 when it has
  ## none.
  case parent.kind
  of vkList: int64(parent.listItems.len)
  of vkNode:
    if parent.isIndexedValue: parent.indexedSize else: int64(parent.body.len)
  else: -1

proc resolveIndex(parent: Value, raw: Value): int64 =
  ## A position as a non-negative index, or -1 when it is out of range.
  let size = containerSize(parent)
  if size < 0:
    raisePathNotIndexable(parent, raw)
  var n: int64
  if not raw.tryIntVal(n):
    return -1
  if n < 0: n += size
  if n < 0 or n >= size: -1 else: n

proc targetSegment(t: WriteTarget): Value =
  if t.isIndex: newInt(t.index) else: newStr(t.key)

proc targetPresent(parent: Value, t: WriteTarget): bool =
  if t.isIndex:
    not readIndexedValue(parent, newInt(t.index)).isMissing
  else:
    not staticLookup(parent, newStr(t.key)).isMissing

proc targetValue(parent: Value, t: WriteTarget): Value =
  ## The current child, or nil when there is none.
  let found =
    if t.isIndex: readIndexedValue(parent, newInt(t.index))
    else: staticLookup(parent, newStr(t.key))
  if found.isMissing: NIL else: found

proc concreteTargets(parent: Value, kind: PathSegKind, seg: Value,
                     targets: var seq[WriteTarget]) =
  ## The concrete slots a last selector names in one parent.
  case kind
  of pskInt:
    let index = resolveIndex(parent, seg)
    if index >= 0:
      targets.add WriteTarget(isIndex: true, index: index)
    else:
      # An out-of-range position is still a target: `set` and `update` report
      # it, `delete` skips it. Keep the raw position for the message.
      var n: int64
      discard seg.tryIntVal(n)
      targets.add WriteTarget(isIndex: true, index: -1 - n)
  of pskKey:
    targets.add WriteTarget(key: seg.pathSegText)
  of pskAsKey:
    let k = seg.body[0]
    if k.kind notin {vkString, vkSymbol}:
      raise newException(GeneError,
        "a write through $path/as_key needs a name, got " & pathTypeLabel(k))
    targets.add WriteTarget(key: k.pathSegText)
  of pskRange:
    let size = containerSize(parent)
    if size < 0: raisePathNotIndexable(parent, seg)
    for i in sliceIndices(seg, size):
      targets.add WriteTarget(isIndex: true, index: i)
  of pskRegex:
    case parent.kind
    of vkMap:
      for key, _ in parent.mapEntries:
        if regexKeyMatches(seg, key): targets.add WriteTarget(key: key)
    of vkNode:
      for key, _ in parent.props:
        if regexKeyMatches(seg, key): targets.add WriteTarget(key: key)
      if parent.isMapLikeNode:
        for key in parent.mapLikeKeys:
          if not parent.props.hasKey(key) and regexKeyMatches(seg, key):
            targets.add WriteTarget(key: key)
    else:
      raise newException(GeneError,
        pathTypeLabel(parent) & " has no keys, so a Regex segment cannot " &
        "select from it")
  of pskList:
    for element in seg.listItems:
      concreteTargets(parent, classifyPathSegment(element), element, targets)
  else:
    raise newException(GeneError,
      "a write Path must end in a selector, not " & seg.print())

proc deleteTarget(parent: Value, t: WriteTarget): Value =
  ## Remove one slot and return what was there, or nil. A missing child is a
  ## no-op.
  if t.isIndex:
    if t.index < 0: return NIL
    case parent.kind
    of vkList:
      return parent.deleteListItem(int(t.index))
    of vkNode:
      if parent.nodeImmutable:
        raise newException(GeneError, "cannot mutate immutable Node")
      if parent.isIndexedValue:
        # A user ListLike removes the position itself.
        let removed = invokeIndexedWitness(
          parent.head.coreWitnessOrNil(cvDelete), [parent, newInt(t.index)],
          "ListLike:delete")
        return (if removed.isMissing: NIL else: removed)
      let old = parent.body[int(t.index)]
      var body = copyItems(parent.body)
      body.delete(int(t.index))
      discard biNodeSetBodyBang([parent, newList(body)])
      return old
    else:
      raisePathNotIndexable(parent, newInt(t.index))
  case parent.kind
  of vkMap:
    parent.deleteMapEntry(t.key)
  of vkNode:
    if parent.isMapLikeNode and not parent.props.hasKey(t.key) and
        not parent.head.typeDeclaresFieldName(t.key):
      if parent.nodeImmutable:
        raise newException(GeneError, "cannot mutate immutable Node")
      let removed = invokeIndexedWitness(
        parent.head.coreWitnessOrNil(cvMapDelete), [parent, newStr(t.key)],
        "MapLike:delete")
      if removed.isMissing: NIL else: removed
    else:
      deleteCheckedNodeProp(parent, t.key)
  else:
    raise newException(GeneError,
      "delete cannot remove a key from " & pathTypeLabel(parent) &
      " through a path")

proc writeTarget(op: WriteOp, path, parent: Value, t: WriteTarget,
                 payload: Value, scope: Scope, at: int): Value =
  ## Apply one write to one slot.
  let present = targetPresent(parent, t)
  case op
  of wopCreate:
    if t.isIndex:
      raise newException(GeneError,
        "create needs a name; to add to a List use insert")
    if present: raisePathExists(path, t.key, scope)
  of wopUpdate, wopUpdateWith:
    if not present:
      raisePathMissingAt(path, at, "missing", scope,
        "Path " & op.writeOpName & ": there is no " &
        (if t.isIndex: "position " & $t.index else: "key '" & t.key & "'") &
        " to update; use set to create it")
  of wopSet, wopSetWith:
    if t.isIndex and not present:
      raise newException(GeneError,
        "set index out of range: " & $(if t.index < 0: -1 - t.index else: t.index))
  of wopDelete:
    discard
  if op == wopDelete:
    return deleteTarget(parent, t)
  var value = payload
  if op in {wopUpdateWith, wopSetWith}:
    var callArgs = [t.targetSegment, targetValue(parent, t)]
    value = applyCall(payload, callArgs, NamedArgs(), scope)
  let stored =
    if value.isManaged: strengthenStoredValue(value) else: value
  result = setMutableChild(parent, t.targetSegment, stored)
  if result.isManaged:
    noteFunctionStore(parent, result)

proc pathWriteInPlace(op: WriteOp, selector, root: Value, payload: Value,
                      scope: Scope): Value =
  ## Write through `selector` in `root`. Returns the value written or removed
  ## for a singular Path, and a List of the per-location results for a plural
  ## one; `nil` when a `?` made the write conditional and it did nothing.
  var segs: seq[Value]
  flattenPathSegments(selector.body, segs)
  var kinds: seq[PathSegKind]
  for seg in segs: kinds.add classifyPathSegment(seg)
  if segs.len == 0:
    raise newException(GeneError, op.writeOpName & " needs a non-empty Path")
  for i, kind in kinds:
    if kind.pathKindIsReadOnly:
      raise newException(GeneError,
        "a write cannot go through " & segs[i].print() & " yet: `*`, " &
        "$path/children, $path/props, $path/descendants, and Predicates are " &
        "read-only; write through a Range, a List of segments, or a Regex")
  if op in {wopUpdateWith, wopSetWith} and
      not (payload.isPathCallableValue and payload.acceptsTwoArguments):
    raise newException(GeneError,
      op.writeOpName & " expects a callback that accepts two arguments: " &
      "(fn [seg v] ...)")
  # The last selector, and the guards that follow it.
  var last = -1
  for i in countdown(kinds.high, 0):
    if kinds[i].pathKindIsSelector:
      last = i
      break
  if last < 0:
    raise newException(GeneError,
      "set path segment must be a name, an Int, a List, a Range, or a Regex " &
      "(a write Path must end in a selector), not " & segs[^1].print())
  for i in last + 1 ..< kinds.len:
    if not kinds[i].pathKindIsGuard:
      raise newException(GeneError,
        "a write Path must end in a selector, not " & segs[i].print())
  let singular = block:
    var one = true
    for kind in kinds:
      if kind.pathKindIsPlural: one = false
    one
  # The parent part is read like a query.
  let parentPath = newNode(newSym("Path"), body = copyItems(segs[0 ..< last]))
  var parents: seq[Value]
  var conditional = false
  for i in 0 ..< last:
    if kinds[i] == pskGuardOpt: conditional = true
  if last == 0:
    parents.add root
  else:
    let cursor = newPathCursor(parentPath, root, scope)
    defer: cursor.closeAll()
    var found: Value
    while cursor.next(found): parents.add found
  if parents.len == 0:
    if conditional: return NIL
    raisePathMissingAt(selector, last, "missing", scope,
      "Path " & op.writeOpName & ": the parent of segment " & $(last + 1) &
      " does not exist")
  var results: seq[Value]
  for parent in parents:
    if parent.isAbsent:
      if conditional: continue
      raisePathMissingAt(selector, last, "nil", scope,
        "Path " & op.writeOpName & ": the parent of segment " & $(last + 1) &
        " is nil")
    var targets: seq[WriteTarget]
    concreteTargets(parent, kinds[last], segs[last], targets)
    if op == wopDelete:
      # Positions resolve against the container before any removal, then go
      # highest-first, so `[0 1]` removes the first two items.
      var indexes: seq[int64]
      for t in targets:
        if t.isIndex and t.index >= 0 and t.index notin indexes:
          indexes.add t.index
      indexes.sort(order = SortOrder.Descending)
      var removed = initTable[int64, Value]()
      for index in indexes:
        removed[index] = deleteTarget(parent, WriteTarget(isIndex: true, index: index))
      for t in targets:
        if t.isIndex:
          results.add (if removed.hasKey(t.index): removed[t.index] else: NIL)
        else:
          results.add deleteTarget(parent, t)
      continue
    for t in targets:
      # Guards after the last selector test the current value first.
      var skip = false
      for i in last + 1 ..< kinds.len:
        let current = targetValue(parent, t)
        let present = targetPresent(parent, t) and not current.isAbsent
        case kinds[i]
        of pskGuardBang:
          if not present:
            raisePathMissingAt(selector, i,
              (if targetPresent(parent, t): "nil" else: "missing"), scope)
        of pskGuardOpt:
          if not present: skip = true
        else: discard
      if skip: continue
      results.add writeTarget(op, selector, parent, t, payload, scope, last)
  if singular and results.len == 1: results[0]
  elif singular and results.len == 0: NIL
  else: newList(results)

proc pathWriteArgs(name: string, args: openArray[Value], arity: int) =
  if args.len != arity or not args[0].isSelector:
    raise newException(GeneError,
      name & " expects a Path receiver and " & $(arity - 1) & " argument(s)")

proc biPathCreate(args: openArray[Value], call: ptr NativeCall): Value {.nimcall.} =
  pathWriteArgs("Path/create", args, 3)
  pathWriteInPlace(wopCreate, args[0], args[1], args[2], pathScopeOf(call))

proc biPathUpdate(args: openArray[Value], call: ptr NativeCall): Value {.nimcall.} =
  pathWriteArgs("Path/update", args, 3)
  pathWriteInPlace(wopUpdate, args[0], args[1], args[2], pathScopeOf(call))

proc biPathSet(args: openArray[Value], call: ptr NativeCall): Value {.nimcall.} =
  pathWriteArgs("Path/set", args, 3)
  pathWriteInPlace(wopSet, args[0], args[1], args[2], pathScopeOf(call))

proc biPathUpdateWith(args: openArray[Value], call: ptr NativeCall): Value {.nimcall.} =
  pathWriteArgs("Path/update_with", args, 3)
  pathWriteInPlace(wopUpdateWith, args[0], args[1], args[2], pathScopeOf(call))

proc biPathSetWith(args: openArray[Value], call: ptr NativeCall): Value {.nimcall.} =
  pathWriteArgs("Path/set_with", args, 3)
  pathWriteInPlace(wopSetWith, args[0], args[1], args[2], pathScopeOf(call))

proc biPathDelete(args: openArray[Value], call: ptr NativeCall): Value {.nimcall.} =
  pathWriteArgs("Path/delete", args, 2)
  pathWriteInPlace(wopDelete, args[0], args[1], NIL, pathScopeOf(call))

proc installPathWriteMessages(methods: var Table[string, Value]) =
  methods["create"] = builtinNativeCallFn("Path/create", biPathCreate,
                                          acceptsNamed = false)
  methods["update"] = builtinNativeCallFn("Path/update", biPathUpdate,
                                          acceptsNamed = false)
  methods["set"] = builtinNativeCallFn("Path/set", biPathSet,
                                       acceptsNamed = false)
  methods["update_with"] = builtinNativeCallFn("Path/update_with",
                                               biPathUpdateWith,
                                               acceptsNamed = false)
  methods["set_with"] = builtinNativeCallFn("Path/set_with", biPathSetWith,
                                            acceptsNamed = false)
  methods["delete"] = builtinNativeCallFn("Path/delete", biPathDelete,
                                          acceptsNamed = false)

proc pathSegmentNeedsWriteEngine(seg: Value): bool =
  ## A `set` segment the plain key/position writer cannot take.
  case seg.kind
  of vkInt, vkFloat: false
  of vkString: seg.strVal.isSpecialPathText
  of vkSymbol: seg.symVal.isSpecialPathText
  else: true

proc runSetPathThroughEngine(stack: var seq[Value], baseIndex,
                             segCount: int): Value =
  ## `(set data/a/%r/b v)` where a segment is a guard, a Range, a List, a
  ## Regex, or another non-plain kind.
  var segs: seq[Value]
  for i in 0 ..< segCount:
    segs.add stack[baseIndex + 1 + i]
  let path = newNode(newSym("Path"), body = segs)
  validatePathSegments(segs)
  pathWriteInPlace(wopSet, path, stack[baseIndex], stack[baseIndex + segCount + 1],
                   (if activeVmScope != nil: activeVmScope[]
                    else: currentApplication().builtinsScope()))
