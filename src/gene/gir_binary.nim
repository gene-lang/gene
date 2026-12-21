## Deterministic binary serialization for the executable GIR artifact.
##
## The layout is specified in archive/docs/proposals/gir-binary-format.md. It
## carries exactly what `gir_codec`'s JSON payload carries, and `gir_codec` stays
## the oracle for it: decoding this payload and encoding the result as JSON must
## give the bytes the original bundle's JSON gives.
##
## Objects are written by reflection, like the JSON codec's `jsonutils`, so a
## field added to a chunk is covered without touching this file. Each object is a
## presence mask followed by the fields that differ from their default; strings
## are interned in one table; integers are LEB128 varints. Only what cannot be
## reflected has code of its own: `Value`, the shared macro graph, and the fields
## that are runtime state.

import std/[algorithm, sets, strutils, tables]
import ./[gir, gir_codec, printer, reader, types]

const
  GirBinaryFormat* = 49
  girMagic = "GENEGIR\0"
  maxDepth = 2000
  maxMaskWords = 8
  chunkSkipped = ",owner,dispatchCache,fastLoopJumps,spawnPublished," &
    "spawnPublishedSuperBits,plainLoopBody,borrowsScope,macroRuntimeLease,"
  functionSkipped = ",bindPlans,smallIntLeafEligible,"

type
  BinWriter = object
    buf: string
    strings: Table[string, int]
    stringList: seq[string]
    definitionIds: Table[pointer, int]
    contextIds: Table[pointer, int]

  BinReader = object
    data: string
    pos, limit: int
    strings: seq[string]
    definitions: seq[MacroDef]
    pendingDefinitions: HashSet[int]
    contexts: seq[MacroDefinitionContext]
    pendingContexts: HashSet[int]
    depth: int
    nilDefinitionAllowed: bool

  EncodedMacroContext = object
    sourceName: string
    moduleIdentity: string
    moduleSourcePath: string
    forms: seq[Value]
    importedMacros: Table[string, Table[string, MacroDef]]
    importedSyntaxFns: Table[string, seq[string]]
    importedInterfaces: Table[string, CompileNamespaceInterface]

proc fail(message: string) {.noreturn.} =
  raise newException(ValueError, "malformed binary GIR: " & message)

# --- Primitives -------------------------------------------------------------

proc putByte(w: var BinWriter, value: uint8) {.inline.} =
  w.buf.add char(value)

proc putVar(w: var BinWriter, value: uint64) =
  var rest = value
  while rest >= 0x80'u64:
    w.buf.add char(uint8(rest and 0x7F) or 0x80)
    rest = rest shr 7
  w.buf.add char(uint8(rest))

proc putZig(w: var BinWriter, value: int64) =
  w.putVar(if value >= 0: uint64(value) shl 1
           else: (uint64(not value) shl 1) or 1)

proc internString(w: var BinWriter, value: string): int =
  result = w.strings.getOrDefault(value, -1)
  if result < 0:
    result = w.stringList.len
    w.stringList.add value
    w.strings[value] = result

proc putString(w: var BinWriter, value: string) =
  w.putVar(uint64(w.internString(value)))

proc remaining(r: BinReader): int {.inline.} = r.limit - r.pos

proc getByte(r: var BinReader): uint8 =
  if r.pos >= r.limit: fail("truncated")
  result = uint8(r.data[r.pos])
  inc r.pos

proc getVar(r: var BinReader): uint64 =
  var shift = 0
  while true:
    let byte = r.getByte()
    if shift == 63 and byte > 1: fail("varint overflows 64 bits")
    result = result or (uint64(byte and 0x7F) shl shift)
    if byte < 0x80:
      if byte == 0 and shift > 0: fail("overlong varint")
      return
    shift += 7
    if shift > 63: fail("varint overflows 64 bits")

proc getZig(r: var BinReader): int64 =
  let raw = r.getVar()
  if (raw and 1) == 0: int64(raw shr 1) else: not int64(raw shr 1)

proc getCount(r: var BinReader): int =
  ## A count is never larger than the bytes left to hold that many items, so a
  ## forged count cannot make a reader allocate.
  let count = r.getVar()
  if count > uint64(r.remaining): fail("count exceeds the remaining bytes")
  int(count)

proc getString(r: var BinReader): string =
  let index = r.getVar()
  if index >= uint64(r.strings.len): fail("string reference out of range")
  r.strings[int(index)]

# --- Generic objects --------------------------------------------------------

proc putBin[T](w: var BinWriter, x: T)
proc getBin[T](r: var BinReader, x: var T)

proc isDefault[T](x: T): bool =
  when T is bool: not x
  elif T is Value: x.bits == 0
  elif T is Scope or T is pointer: x == nil
  elif T is CompilerPreparationCache: false
  elif T is SomeInteger: x == T(0)
  elif T is SomeFloat: cast[uint64](float64(x)) == 0
  elif T is enum: ord(x) == 0
  elif T is string or T is seq: x.len == 0
  elif T is Table: x.len == 0
  elif T is set: x == {}
  elif T is ref: x == nil
  elif T is array:
    result = true
    for item in x:
      if not isDefault(item): return false
  elif T is object or T is tuple:
    result = true
    for _, field in fieldPairs(x):
      if not isDefault(field): return false
  else: {.error: "GIR binary codec: unsupported type " & $T.}

proc putObject[T](w: var BinWriter, x: T, skipped: static string) =
  var fields = 0
  for name, _ in fieldPairs(x):
    when ("," & name & ",") notin skipped: inc fields
  let words = max(1, (fields + 63) div 64)
  doAssert words <= maxMaskWords
  var mask: array[maxMaskWords, uint64]
  var index = 0
  for name, field in fieldPairs(x):
    when ("," & name & ",") notin skipped:
      let present =
        when field is bool: field
        else: not isDefault(field)
      if present: mask[index shr 6] = mask[index shr 6] or (1'u64 shl (index and 63))
      inc index
  for word in 0 ..< words: w.putVar(mask[word])
  index = 0
  for name, field in fieldPairs(x):
    when ("," & name & ",") notin skipped:
      let present = (mask[index shr 6] and (1'u64 shl (index and 63))) != 0
      if present:
        when field is bool: discard
        else: w.putBin(field)
      inc index

proc getObject[T](r: var BinReader, x: var T, skipped: static string) =
  var fields = 0
  for name, _ in fieldPairs(x):
    when ("," & name & ",") notin skipped: inc fields
  let words = max(1, (fields + 63) div 64)
  doAssert words <= maxMaskWords
  var mask: array[maxMaskWords, uint64]
  for word in 0 ..< words: mask[word] = r.getVar()
  var index = 0
  for name, field in fieldPairs(x):
    when ("," & name & ",") notin skipped:
      let present = (mask[index shr 6] and (1'u64 shl (index and 63))) != 0
      if present:
        when field is bool: field = true
        else:
          when T is RuntimeMacroCall and name == "definition":
            r.nilDefinitionAllowed = true
            r.getBin(field)
            r.nilDefinitionAllowed = false
          else: r.getBin(field)
      inc index
  # A bit past the last field would be data this reader cannot place.
  let spare = fields and 63
  if spare != 0 and (mask[words - 1] shr spare) != 0: fail("presence bit past the last field")
  when T is RuntimeMacroCall:
    if x.pipeline != (x.definition == nil):
      fail("pipeline macro call and its definition disagree")

# --- Values -----------------------------------------------------------------

const
  tagText = 0'u8
  tagSymbol = 1'u8
  tagList = 2'u8
  tagMap = 3'u8
  tagNode = 4'u8
  tagSet = 5'u8
  tagHashMap = 6'u8
  tagPipeline = 7'u8
  tagStub = 8'u8

proc putSyntax(w: var BinWriter, value: Value, active: var HashSet[uint64])

proc putSyntaxItems(w: var BinWriter, items: openArray[Value],
                    active: var HashSet[uint64]) =
  w.putVar(uint64(items.len))
  for item in items: w.putSyntax(item, active)

proc putSyntaxProps(w: var BinWriter, props: PropTable, active: var HashSet[uint64]) =
  var count = 0
  for _, _ in props: inc count
  w.putVar(uint64(count))
  for name, value in props:
    w.putString(name)
    w.putSyntax(value, active)

proc putSyntax(w: var BinWriter, value: Value, active: var HashSet[uint64]) =
  let composite = value.kind in {vkNode, vkList, vkMap, vkSet, vkHashMap, vkPipeline}
  if composite and active.containsOrIncl(value.bits):
    raise newException(ValueError, "executable GIR cannot encode cyclic constructed syntax")
  defer:
    if composite: active.excl value.bits
  case value.kind
  of vkSymbol:
    w.putByte tagSymbol
    w.putString value.symVal
  of vkList:
    w.putByte tagList
    w.putSyntaxItems(value.listItems, active)
    w.putByte uint8(value.listImmutable)
  of vkMap:
    w.putByte tagMap
    w.putSyntaxProps(value.mapEntries, active)
    w.putByte uint8(value.mapImmutable)
  of vkNode:
    w.putByte tagNode
    w.putSyntax(value.head, active)
    w.putSyntaxProps(value.props, active)
    w.putSyntaxItems(value.body, active)
    w.putSyntaxProps(value.meta, active)
    w.putByte uint8(value.nodeImmutable)
  of vkSet:
    w.putByte tagSet
    w.putSyntaxItems(value.setItems, active)
  of vkHashMap:
    w.putByte tagHashMap
    w.putVar(uint64(value.hashMapEntries.len))
    for entry in value.hashMapEntries:
      w.putSyntax(entry.key, active)
      w.putSyntax(entry.val, active)
  of vkPipeline:
    w.putByte tagPipeline
    w.putSyntax(value.pipelineInitial, active)
    w.putVar(uint64(value.pipelineStages.len))
    for stage in value.pipelineStages:
      w.putBin(stage.kind)
      w.putSyntax(stage.head, active)
      w.putSyntaxProps(stage.props, active)
      w.putSyntaxItems(stage.body, active)
      w.putSyntaxProps(stage.meta, active)
      w.putBin(stage.sourceLoc)
      w.putBin(stage.slot)
    w.putByte uint8(value.pipelineImmutable)
  else:
    w.putByte tagText
    w.putString value.print()

proc putValue(w: var BinWriter, value: Value) =
  ## The same three forms the JSON codec writes: reader text, a structural tree
  ## for what has no reader spelling, and the stub of an ffi declaration.
  if value.kind == vkNativeFn:
    let metadata = value.nativeErrorMetadata
    if value.nativeImpl != nil or value.nativeCallImpl != nil or
        value.nativeAcceptsNamed or value.nativeFastKind != nfkNone or
        metadata.identity.len > 0 or metadata.version.len > 0 or
        value.nativeFnName.len == 0 or value.nativeFnName.len > 256:
      raise newException(ValueError, "executable GIR contains an active native function")
    w.putByte tagStub
    w.putString value.nativeFnName
    return
  var seen = initHashSet[uint64]()
  value.validateInertValue(seen)
  seen.clear()
  if needsSyntaxTree(value, seen):
    seen.clear()
    w.putSyntax(value, seen)
  else:
    w.putByte tagText
    w.putString value.print()

proc enter(r: var BinReader) =
  inc r.depth
  if r.depth > maxDepth: fail("nesting is too deep")

proc leave(r: var BinReader) {.inline.} = dec r.depth

proc getSyntax(r: var BinReader): Value

proc getSyntaxItems(r: var BinReader): seq[Value] =
  let count = r.getCount()
  for _ in 0 ..< count: result.add r.getSyntax()

proc getSyntaxProps(r: var BinReader): PropTable =
  result = initPropTable()
  let count = r.getCount()
  for _ in 0 ..< count:
    let name = r.getString()
    if result.hasKey(name): fail("duplicated syntax property")
    result[name] = r.getSyntax()

proc getSyntax(r: var BinReader): Value =
  r.enter()
  defer: r.leave()
  case r.getByte()
  of tagText:
    result = read(r.getString(), "<artifact.gir>", ReadOptions(rejectDuplicateProps: true))
  of tagSymbol:
    result = newSym(r.getString())
  of tagList:
    let items = r.getSyntaxItems()
    result = newList(items, r.getByte() != 0)
  of tagMap:
    let props = r.getSyntaxProps()
    result = newMap(props, r.getByte() != 0)
  of tagNode:
    let head = r.getSyntax()
    let props = r.getSyntaxProps()
    var body = r.getSyntaxItems()
    if head.isSymbolValue and head.symVal == "Path":
      for i in 0 ..< body.len:
        if body[i].kind == vkString and not body[i].strVal.isSpecialPathText:
          body[i] = internStrValue(body[i])
    let meta = r.getSyntaxProps()
    result = newNode(head, props, body, meta, r.getByte() != 0)
  of tagSet:
    result = newSet(r.getSyntaxItems())
  of tagHashMap:
    var entries: seq[HashMapEntry]
    let count = r.getCount()
    for _ in 0 ..< count:
      let key = r.getSyntax()
      entries.add HashMapEntry(key: key, val: r.getSyntax())
    result = newHashMap(entries)
  of tagPipeline:
    let initial = r.getSyntax()
    var stages: seq[PipelineStage]
    let count = r.getCount()
    for _ in 0 ..< count:
      var stage: PipelineStage
      r.getBin(stage.kind)
      stage.head = r.getSyntax()
      stage.props = r.getSyntaxProps()
      stage.body = r.getSyntaxItems()
      stage.meta = r.getSyntaxProps()
      r.getBin(stage.sourceLoc)
      r.getBin(stage.slot)
      stages.add stage
    result = newPipeline(initial, stages, r.getByte() != 0)
  of tagStub:
    let name = r.getString()
    if name.len == 0 or name.len > 256:
      fail("native stub name is invalid")
    result = newNativeFn(name, nil)
  else:
    fail("unknown value tag")

proc getValue(r: var BinReader): Value =
  result = r.getSyntax()
  if result.kind == vkNativeFn: return  # a declaration stub, checked on read
  var seen = initHashSet[uint64]()
  result.validateInertValue(seen)

# --- The shared macro graph -------------------------------------------------

proc putMacroDefinition(w: var BinWriter, definition: MacroDef) =
  if definition == nil:
    w.putByte 0
    return
  let key = cast[pointer](definition)
  if w.definitionIds.hasKey(key):
    w.putByte 2
    w.putVar(uint64(w.definitionIds[key]))
    return
  let id = w.definitionIds.len + 1
  w.definitionIds[key] = id
  w.putByte 1
  w.putBin(definition[])

proc getMacroDefinition(r: var BinReader, definition: var MacroDef) =
  case r.getByte()
  of 0:
    if not r.nilDefinitionAllowed: fail("macro definition is missing")
    definition = nil
  of 2:
    let id = r.getVar()
    if id == 0 or id > uint64(r.definitions.len) or int(id) in r.pendingDefinitions:
      fail("invalid or cyclic macro definition reference")
    definition = r.definitions[int(id) - 1]
  of 1:
    let id = r.definitions.len + 1
    new(definition)
    r.definitions.add definition
    r.pendingDefinitions.incl id
    r.getBin(definition[])
    r.pendingDefinitions.excl id
  else:
    fail("unknown macro definition tag")

proc putMacroContext(w: var BinWriter, context: MacroDefinitionContext) =
  if context == nil:
    w.putByte 0
    return
  let key = cast[pointer](context)
  if w.contextIds.hasKey(key):
    w.putByte 2
    w.putVar(uint64(w.contextIds[key]))
    return
  w.contextIds[key] = w.contextIds.len + 1
  w.putByte 1
  # `locs` is keyed by in-process Value identities, so it is never persisted;
  # MacroDef.sourceLoc carries the portable definition location.
  w.putBin(EncodedMacroContext(sourceName: context.sourceName, forms: context.forms,
    moduleIdentity: context.moduleIdentity, moduleSourcePath: context.moduleSourcePath,
    importedMacros: context.importedMacros,
    importedSyntaxFns: context.importedSyntaxFns,
    importedInterfaces: context.importedInterfaces))

proc getMacroContext(r: var BinReader, context: var MacroDefinitionContext) =
  case r.getByte()
  of 0:
    context = nil
  of 2:
    let id = r.getVar()
    if id == 0 or id > uint64(r.contexts.len) or int(id) in r.pendingContexts:
      fail("invalid or cyclic macro context reference")
    context = r.contexts[int(id) - 1]
  of 1:
    let id = r.contexts.len + 1
    context = MacroDefinitionContext()
    r.contexts.add context
    r.pendingContexts.incl id
    var decoded: EncodedMacroContext
    r.getBin(decoded)
    validateModuleSourcePath(decoded.moduleSourcePath)
    context[] = MacroDefinitionContext(sourceName: decoded.sourceName,
      moduleIdentity: decoded.moduleIdentity,
      moduleSourcePath: decoded.moduleSourcePath, forms: decoded.forms,
      importedMacros: decoded.importedMacros,
      importedSyntaxFns: decoded.importedSyntaxFns,
      importedInterfaces: decoded.importedInterfaces)[]
    r.pendingContexts.excl id
  else:
    fail("unknown macro context tag")

# --- The generic dispatch ---------------------------------------------------

proc putBin[T](w: var BinWriter, x: T) =
  when T is Value: w.putValue(x)
  elif T is Scope or T is pointer:
    if x != nil:
      raise newException(ValueError, "executable GIR cannot serialize a live scope")
  elif T is CompilerPreparationCache: discard
  elif T is MacroDef: w.putMacroDefinition(x)
  elif T is MacroDefinitionContext: w.putMacroContext(x)
  elif T is bool: w.putByte uint8(x)
  elif T is string: w.putString(x)
  elif T is SomeUnsignedInt: w.putVar(uint64(x))
  elif T is SomeSignedInt: w.putZig(int64(x))
  elif T is SomeFloat:
    let bits = cast[uint64](float64(x))
    for shift in 0 ..< 8: w.putByte uint8((bits shr (8 * shift)) and 0xFF)
  elif T is enum: w.putVar(uint64(ord(x)))
  elif T is seq:
    w.putVar(uint64(x.len))
    for item in x: w.putBin(item)
  elif T is array:
    for item in x: w.putBin(item)
  elif T is set:
    var count = 0
    for _ in x: inc count
    w.putVar(uint64(count))
    for element in x: w.putVar(uint64(ord(element)))
  elif T is Table:
    ## In key order, so the bytes do not depend on insertion history.
    var keys: seq[typeof(x.keys)]
    for key in x.keys: keys.add key
    keys.sort()
    w.putVar(uint64(keys.len))
    for key in keys:
      w.putBin(key)
      w.putBin(x[key])
  elif T is ref:
    if x == nil:
      w.putByte 0
    else:
      when T is FunctionProto: validateUnlinkedFunction(x)
      w.putByte 1
      when T is Chunk: w.putObject(x[], chunkSkipped)
      elif T is FunctionProto: w.putObject(x[], functionSkipped)
      else: w.putObject(x[], "")
  elif T is Instruction: w.putObject(x.toLegacy, "")
  elif T is object or T is tuple: w.putObject(x, "")
  else: {.error: "GIR binary codec: unsupported type " & $T.}

proc getBin[T](r: var BinReader, x: var T) =
  when T is Value: x = r.getValue()
  elif T is Scope or T is pointer:
    fail("a live scope cannot be decoded")
  elif T is CompilerPreparationCache: x = CompilerPreparationCache()
  elif T is MacroDef: r.getMacroDefinition(x)
  elif T is MacroDefinitionContext: r.getMacroContext(x)
  elif T is bool:
    case r.getByte()
    of 0: x = false
    of 1: x = true
    else: fail("boolean out of range")
  elif T is string: x = r.getString()
  elif T is SomeUnsignedInt:
    let value = r.getVar()
    if value > uint64(high(T)): fail("integer out of range")
    x = T(value)
  elif T is SomeSignedInt:
    let value = r.getZig()
    if value < int64(low(T)) or value > int64(high(T)): fail("integer out of range")
    x = T(value)
  elif T is SomeFloat:
    var bits = 0'u64
    for shift in 0 ..< 8: bits = bits or (uint64(r.getByte()) shl (8 * shift))
    x = T(cast[float64](bits))
  elif T is enum:
    let value = r.getVar()
    if value > uint64(ord(high(T))): fail("enum ordinal out of range")
    x = T(int(value))
  elif T is seq:
    let count = r.getCount()
    x = newSeq[typeof(x[0])](count)
    r.enter()
    for index in 0 ..< count: r.getBin(x[index])
    r.leave()
  elif T is array:
    r.enter()
    for index in low(x) .. high(x): r.getBin(x[index])
    r.leave()
  elif T is set:
    x = {}
    var previous = -1
    let count = r.getCount()
    for _ in 0 ..< count:
      let value = r.getVar()
      if value > uint64(ord(high(typeof(x.items)))) or int(value) <= previous:
        fail("set element out of order or range")
      previous = int(value)
      x.incl typeof(x.items)(int(value))
  elif T is Table:
    x = initTable[typeof(x.keys), typeof(x.values)]()
    r.enter()
    let count = r.getCount()
    var previous: typeof(x.keys)
    for index in 0 ..< count:
      var key: typeof(x.keys)
      r.getBin(key)
      if index > 0 and not (previous < key): fail("table keys out of order")
      previous = key
      var value: typeof(x.values)
      r.getBin(value)
      x[key] = value
    r.leave()
  elif T is ref:
    case r.getByte()
    of 0: x = nil
    of 1:
      r.enter()
      new(x)
      when T is Chunk: r.getObject(x[], chunkSkipped)
      elif T is FunctionProto: r.getObject(x[], functionSkipped)
      else: r.getObject(x[], "")
      r.leave()
    else: fail("reference marker out of range")
  elif T is Instruction:
    # Operand names are process-local ids in memory; decode the strings.
    var legacy: LegacyInstruction
    r.enter()
    r.getObject(legacy, "")
    r.leave()
    x = legacy.fromLegacy
  elif T is object or T is tuple:
    r.enter()
    r.getObject(x, "")
    r.leave()
  else: {.error: "GIR binary codec: unsupported type " & $T.}

# --- The artifact -----------------------------------------------------------

proc checkBundle(modules: openArray[CompiledModule], entryIdentity: string,
                 ordered: bool) =
  var seen = initHashSet[string]()
  var foundEntry = false
  var previous = ""
  for index, compiled in modules:
    validateModuleSourcePath(compiled.sourcePath)
    if compiled.identity.len == 0 or compiled.chunk == nil or
        compiled.compileInterface == nil or
        seen.containsOrIncl(compiled.identity) or
        (ordered and index > 0 and compiled.identity <= previous):
      raise newException(ValueError,
        "GIR artifact module identities must be unique and ordered")
    previous = compiled.identity
    if compiled.identity == entryIdentity: foundEntry = true
  if entryIdentity.len == 0 or not foundEntry:
    raise newException(ValueError, "GIR artifact entry is absent from its module bundle")

proc encodeExecutableGirBinary*(artifact: ExecutableGir): string =
  if artifact.entryIdentity.len == 0 or artifact.modules.len == 0:
    raise newException(ValueError, "cannot encode an empty GIR artifact")
  var modules = artifact.modules
  modules.sort(proc (a, b: CompiledModule): int = cmp(a.identity, b.identity))
  checkBundle(modules, artifact.entryIdentity, ordered = false)
  var w = BinWriter()
  var bodies: seq[string]
  for compiled in modules:
    w.buf = ""
    w.putBin(compiled)
    bodies.add move(w.buf)
  let entry = w.internString(artifact.entryIdentity)
  w.buf = girMagic
  w.putVar(uint64(GirBinaryFormat))
  w.putVar(uint64(w.stringList.len))
  for text in w.stringList:
    w.putVar(uint64(text.len))
    w.buf.add text
  w.putVar(uint64(entry))
  w.putVar(uint64(bodies.len))
  for body in bodies:
    w.putVar(uint64(body.len))
    w.buf.add body
  result = move(w.buf)

proc decodeExecutableGirBinary*(payload: string): ExecutableGir =
  var r = BinReader(data: payload, limit: payload.len)
  if payload.len < girMagic.len or payload[0 ..< girMagic.len] != girMagic:
    fail("bad magic")
  r.pos = girMagic.len
  if r.getVar() != uint64(GirBinaryFormat): fail("unsupported format")
  let stringCount = r.getCount()
  r.strings = newSeq[string](stringCount)
  for index in 0 ..< stringCount:
    let length = r.getVar()
    if length > uint64(r.remaining): fail("string exceeds the remaining bytes")
    r.strings[index] = payload[r.pos ..< r.pos + int(length)]
    r.pos += int(length)
  result.entryIdentity = r.getString()
  let moduleCount = r.getCount()
  result.modules = newSeq[CompiledModule](moduleCount)
  for index in 0 ..< moduleCount:
    let size = r.getVar()
    if size > uint64(r.remaining): fail("module exceeds the remaining bytes")
    let finish = r.pos + int(size)
    let outer = r.limit
    r.limit = finish
    r.getBin(result.modules[index])
    if r.pos != finish: fail("module body does not fill its size")
    r.limit = outer
  if r.pos != r.limit: fail("trailing bytes")
  checkBundle(result.modules, result.entryIdentity, ordered = true)
  for compiled in result.modules:
    compiled.chunk.restoreChunkOwners()
