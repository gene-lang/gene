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

proc deleteTarget(parent: Value, t: PathTarget): Value =
  ## Remove one slot and return what was there, or nil. A missing child is a
  ## no-op, and so is a position that earlier removals have moved out of range.
  if t.miss: return NIL
  if t.isIndex:
    if t.index >= containerSize(parent): return NIL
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

proc writeTarget(op: WriteOp, path, parent: Value, t: PathTarget,
                 payload: Value, scope: Scope, at: int): Value =
  ## Apply one write to one slot. A delete never reads the slot first.
  if op == wopDelete:
    return deleteTarget(parent, t)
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
        "Path " & op.writeOpName & ": there is no " & t.targetLabel &
        " to update; use set to create it")
  of wopSet, wopSetWith:
    if t.isIndex and not present:
      raise newException(GeneError,
        "set index out of range: " & (if t.miss: t.raw else: $t.index))
  of wopDelete:
    discard
  var value = payload
  if op in {wopUpdateWith, wopSetWith}:
    var callArgs = [t.targetSegment, targetValue(parent, t)]
    value = applyCall(payload, callArgs, NamedArgs(), scope)
  let stored =
    if value.isManaged: strengthenStoredValue(value) else: value
  result = setMutableChild(parent, t.targetSegment, stored)
  if result.isManaged:
    noteFunctionStore(parent, result)

proc selectorHasRegex(kind: PathSegKind, seg: Value): bool =
  if kind == pskRegex: return true
  if kind == pskList:
    for element in seg.listItems:
      if classifyPathSegment(element) == pskRegex: return true
  false

proc selectorShifts(kind: PathSegKind, seg: Value): bool =
  ## A final selector that removes several positions, or a Range of them. Each
  ## removal shifts the later items down, so a later position can name another
  ## item or fall outside the list.
  case kind
  of pskRange: true
  of pskList:
    var positions = 0
    for element in seg.listItems:
      case classifyPathSegment(element)
      of pskRange: return true
      of pskInt: inc positions
      else: discard
    positions > 1
  else: false

proc pathWriteInPlace(op: WriteOp, selector, root: Value, payload: Value,
                      scope: Scope, allowShift = false): Value =
  ## Write through `selector` in `root`. Returns the value written or removed
  ## for a singular Path, and a List of the per-slot results for a plural one.
  ## A `?` that skips every parent leaves nothing to write: nil for a singular
  ## Path, an empty List for a plural one.
  ##
  ## The parent part is read with the same walker a query uses, in strict mode:
  ## a parent that is missing or nil is an error unless a `?` guards it, while
  ## a Range or Regex that selects nothing selects no parents and writes
  ## nothing. Writes apply in path order, each against the container as the
  ## earlier ones left it.
  validatePathSegments(selector.body)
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
  if op == wopCreate:
    for i, kind in kinds:
      if selectorHasRegex(kind, segs[i]):
        raise newException(GeneError,
          "create adds a named key, and a Regex names no key: " & segs[i].print() &
          "; use set to write the keys it matches")
  if op == wopDelete and not allowShift and
      selectorShifts(kinds[last], segs[last]):
    raise newException(GeneError,
      "delete through " & segs[last].print() & " removes several positions, " &
      "and each removal shifts the later items down; delete one position, or " &
      "pass ^^allow_shift and list the positions descending (or use a " &
      "reversed Range) when the original positions matter")
  let singular = block:
    var one = true
    for kind in kinds:
      if kind.pathKindIsPlural: one = false
    one
  # Parents are pulled one at a time and written at once, so a failure at a
  # later parent leaves the earlier writes in place (§8.6).
  var cursor: PathCursor = nil
  if last > 0:
    let parentPath = newNode(newSym("Path"), body = copyItems(segs[0 ..< last]))
    cursor = newPathCursor(parentPath, root, scope, strict = true)
  defer:
    if cursor != nil: cursor.closeAll()
  var results: seq[Value]
  var rootDone = false
  while true:
    var parent: Value
    if last == 0:
      if rootDone: break
      rootDone = true
      parent = root
    elif not cursor.next(parent):
      break
    if parent.isAbsent:
      raisePathMissingAt(selector, last, "nil", scope,
        "Path " & op.writeOpName & ": the parent of segment " & $(last + 1) &
        " is nil")
    var targets: seq[PathTarget]
    buildTargets(parent, kinds[last], segs[last], targets)
    for t in targets:
      # Guards after the last selector test the current value of each slot
      # first, whatever the operation, so a guard also protects a delete.
      var skip = false
      for i in last + 1 ..< kinds.len:
        let current = targetRead(parent, t)
        let present = not current.isMissing and not current.isAbsent
        case kinds[i]
        of pskGuardBang:
          if not present:
            raisePathMissingAt(selector, i,
              (if current.isMissing: "missing" else: "nil"), scope)
        of pskGuardOpt:
          if not present:
            skip = true
            break
        else: discard
      if skip: continue
      results.add writeTarget(op, selector, parent, t, payload, scope, last)
  if singular:
    if results.len == 1: results[0] else: NIL
  else:
    newList(results)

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
  var allowShift = false
  if call != nil:
    for i, name in call.namedNames:
      if name != "allow_shift":
        raise newException(GeneError,
          "Path/delete got unexpected named argument: " & name)
      let value = call.namedValues[i]
      if value.kind != vkBool:
        raise newException(GeneError, "Path/delete ^allow_shift expects a Bool")
      allowShift = value.boolVal
  pathWriteInPlace(wopDelete, args[0], args[1], NIL, pathScopeOf(call),
                   allowShift)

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
  methods["delete"] = builtinNativeCallFn("Path/delete", biPathDelete)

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
