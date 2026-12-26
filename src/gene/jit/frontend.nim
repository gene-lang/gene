## From Gene bytecode to `ir`: decides whether a function can be compiled,
## infers the kind of every value in it, and translates it.
##
## 1. `decode` rewrites the bytecode, fused instructions included, into a small
##    set of stack operations. Any instruction outside that set, and so any
##    effect but a write to a Buffer, rejects the function for good.
## 2. `infer` runs those operations over `JitKind`s until nothing changes.
##    Parameter kinds come from the arguments of the call that asked for the
##    compile, so an unannotated function compiles as well as an annotated one.
##    A callee is inferred with the kinds it is passed, once per combination.
## 3. `translate` emits `ir`, with every operand's kind known.
##
## The kind of a value read from a List, a Map or an instance is not in the
## bytecode, so inference looks at the objects the code is about to run on: each
## heap kind carries a sample, one such object. The code checks what it reads
## and bails when a value is of another kind than the sample's.
##
## A unit can also start at a loop header, for a loop that is already running:
## its inputs are the function's locals at that moment, and it runs to the
## function's return.
##
## Or it can be a region: a stretch of a chunk's instructions that leaves one
## value, as `($jit e)` marks. Its inputs are the variables it reads, wherever
## they live, and it hands back the ones it assigns.
##
## What the compiled code assumes about the world outside it, the functions it
## calls and the outer variables it read as constants, is returned as `JitDep`s
## for the caller to check on each entry.

import std/[strutils, tables]
import ../[gir, types]
import ./ir

type
  JitRefKind* = enum
    jrkNone, jrkFunction, jrkValue

  JitRef* = object
    ## What an outer slot holds: a function, or a scalar. `jrkNone` with
    ## `found` is any other value.
    kind*: JitRefKind
    found*: bool
    up*: int                 ## how far above the unit's scope the function's
                             ## defining scope is
    proto*: FunctionProto
    value*: Value            ## borrowed by the compile, never kept
    declared*: Value         ## the slot's declared type, or nil

  JitResolver* = proc (depth, slot: int): JitRef
    ## Reads a slot `depth` scopes above the unit's: the defining scope of the
    ## function being compiled, or the scope a region runs in.

  JitBuiltinCheck* = proc (chunk: Chunk, site: int, name: string, up: int): bool
    ## Whether the instruction at `site` gets the builtin it seems to: the
    ## operator `name`, `$range` when that is empty, or the function whose path
    ## it is, such as "$size". `up` leads to a scope of the chunk's module.

  JitMessages* = proc (head: Value, name: string): JitRef
    ## The function a send of `name` to an instance of the type `head` reaches,
    ## if compiled code can call it.

  JitFits* = proc (annotation: Value, up: int, owner: Value, kind: JitKind,
                   head: Value): bool
    ## Whether every value of `kind`, for an instance of the type `head`, passes
    ## an annotation unchanged. It is read in the scope `up`, or as that of a
    ## field of the type `owner`.

  JitNames* = proc (up: int, name: string): int
    ## The slot that holds `name` in the scope `up`, when that is a module's own,
    ## where nothing nearer can come to hide it. Else -1.

  JitMade* = object
    ## An instance compiled code hands back in pieces.
    typ*: uint64             ## the bits of its type
    names*: seq[string]
    fields*: seq[tuple[kind: JitKind, made: int]]

  JitRange* = object
    ## A range a loop is running over; its stop and next value are inputs. Or a
    ## List, itself an input with the next index.
    overList*: bool
    step*: int64
    inclusive*: bool

  JitCallback* = object
    ## A parameter or local specialized to a concrete callback FunctionProto.
    slot*: int
    proto*: FunctionProto
    up*: int

  JitDep* = object
    depth*, slot*: int       ## a depth from `ForeignScope` on is in another
                             ## module: that many times it, less one, is which
    refers*: JitRef
    chunk*: Chunk            ## for a use of a builtin at instruction `slot`
    name*: string            ## that builtin, as in `JitBuiltinCheck`

  JitReject* = object of CatchableError
    permanent*: bool         ## no other argument or binding would help
    loc*: SourceLoc          ## the code it is about, when that is known

  JitVariable* = object
    ## A variable of the scopes around a region that the region uses.
    depth*, slot*: int
    name*: string
    kind*: JitKind           ## on entry; jkNone where undefined
    sample: uint64
    declared: JitKind
    declares*: Value         ## a type the region declares for it, or nil
    what: string             ## its value, in words, when no kind fits
    written: bool
    output*: JitKind         ## jkNone unless it is handed back
    home: int                ## its slot in the unit
    fresh*: bool             ## what it holds on entry does not matter

  JitUnit* = object
    functions*: seq[IrFunction]
    deps*: seq[JitDep]
    variables*: seq[JitVariable]  ## of a region; from word `JitResultWords` on
    reads*: bool             ## compiled for the values some object held
    sends*: bool             ## calls messages found by a type
    writes*: bool            ## writes to a Buffer
    checksArgs*: bool        ## the caller must check them against the
                             ## parameter types
    made*: seq[JitMade]      ## what a result of `newKinds` is; the last is it
    keys*: seq[Value]        ## names the code compares against by address: it
                             ## holds them, as the intern table does not

  JitStart* = object
    ## Where compiled code takes over a running activation.
    ip*: int                 ## a loop header
    slots*: seq[JitKind]     ## by local: jkNone where undefined, jkMixed where
                             ## the value is not one the JIT holds
    samples*: seq[uint64]    ## by local: the bits of a heap value
    ranges*: seq[JitRange]   ## of the `for` loops it is in, outermost first:
                             ## all the operand stack holds there
    rangeSamples*: seq[uint64]

  OpKind = enum
    skNop, skConst, skLoad, skDefine, skRedefine, skSet, skPop, skBin, skNot
    skJump, skBrFalse, skAnd, skOr, skLoadOuter
    skCallStack              ## the callee is below its arguments
    skCallOuter, skCallSelf, skCallLocal
    skRet, skCheck, skDeclare, skLoopEnter, skLoopExit
    skRangeFn                ## `$range`
    skMake                   ## type, fields named by `names` -> an instance
    skCallRange              ## start stop [step] -> range, next value
    skRangeNext              ## bind slot `b` to the next value, or go to `a`
    skRead                   ## through `keys`, one after another
    skSelect                 ## the same with `argc` keys from the stack
    skSizeFn                 ## `$size`
    skMathFn                 ## a builtin that is an instruction; `why` has its path
    skSend                   ## receiver -> function, receiver
    skForList                ## List -> List, next index
    skPresent                ## keep the top and go to `a`, or pop a nil
    skFold                   ## an arithmetic builtin called by name
    skRegionEnd              ## the region's value is on the stack
    skReject                 ## `why`, if control gets here
    skBail                   ## always bails to the interpreter (e.g. fail/panic)
    skForget                 ## slots a ..< a + b start a new block undefined
    skBrNotKind              ## pop target; jump to `a` unless its kind is JitKind(`b`)
    skBrNotListLen           ## pop target; jump to `a` unless List of len `b`
    skSetField               ## pop value, pop local jkNew; update field `value` in place

  Op = object
    kind: OpKind
    a, b: int                ## slot, target, depth/slot, loop, argument count
    argc: int
    tail: bool
    value: Value
    bin: NativeFastKind
    step: int64
    chunk: Chunk
    keys: seq[Value]
    names: seq[string]
    why: string              ## for skReject; else a variable's name
    blockId, ip: int32       ## the instruction it came from

  StackKind = object
    kind: JitKind
    proto: int               ## for jkFunc: index into `Builder.protos`
    range: JitRange          ## for jkRange
    shape: int               ## for `newKinds`: index into `Builder.shapes`
    origin: int              ## slot + 1 when loaded directly from a local, else 0
    sample: uint64           ## for a heap kind, an object like it; for jkInt
                             ## and jkStr the constant it is, or 0; for
                             ## jkType the type

  Shape = object
    ## What an instance held as its fields is made of.
    typ: Value               ## kept alive by the slot it came from
    keys: seq[Value]         ## in the order they were given
    fields: seq[StackKind]
    copied: bool             ## maybe a copy, which must not be handed back in
                             ## place of the instance it was made from

  State = object
    reached: bool
    stack: seq[StackKind]
    surely, maybe: uint64    ## slots defined on every, on some path to here
    typed: uint64            ## slots whose type was declared on every path to here

  Instance = object
    ## One function for one combination of parameter kinds.
    proto: int
    params: seq[StackKind]
    unchecked: bool          ## has parameter types only the VM can check
    start: int               ## op index; above 0 for a loop header
    ops: seq[Op]
    isTarget: seq[bool]
    states: seq[State]
    slotKinds: seq[StackKind]
    declared: seq[JitKind]   ## jkNone when a slot has no declared type, jkMixed
    declaredTypes: seq[Value]  ## when it is this, which only `fits` can tell
    loopDepth: seq[int]      ## operand depth at each skLoopEnter
    ret: StackKind
    retDeclared: JitKind     ## jkMixed when it is retType
    retType: Value
    takesOver: bool          ## starts at a loop header
    isRegion: bool
    mutatedSlots: uint64     ## local jkNew slots updated by skSetField
    escapedSlots: uint64     ## local slots whose value was aliased or passed out

  Decoded = object
    ops: seq[Op]
    slots: int               ## the function's own, then those of its blocks
    at: seq[int]             ## the function's bytecode index -> op index
    loops: seq[tuple[id, first, stop: int, overRange: bool]]
                             ## the function's own, outermost first
    chunks: seq[Chunk]       ## by blockId

  Decoder = object
    proto: FunctionProto
    done: Decoded
    at: seq[seq[int]]        ## per block: bytecode index -> op index
    fixes: seq[tuple[op, blockId, target: int]]
    loops: int
    ip: int
    region: bool
    whole: bool              ## the region is a function's body
    variables: seq[JitVariable]
    peek: JitResolver

  LoopTarget = tuple[id, blockId, stop, next: int]

  Builder = object
    protos: seq[FunctionProto]
    ups: seq[int]            ## how far above the unit's scope each is defined
    decoded: seq[Decoded]
    instances: seq[Instance]
    deps: seq[JitDep]
    resolve: JitResolver
    isBuiltin: JitBuiltinCheck
    owner: FunctionProto     ## of the chunk a region is in, or nil
    whole: bool              ## the region is all of that function's body
    reads, sends, writes: bool
    messages: JitMessages
    fitsType: JitFits
    slotNamed: JitNames
    shapes: seq[Shape]
    variables: seq[JitVariable]
    keys: seq[Value]
    changed: bool

const
  ForeignScope* = 1 shl 16
  CallbackScopeBase* = 1 shl 24
  MaxInstances = 64
  MaxShapeDepth = 3
  MaxShapeFields = 16
  MaxOps = 4000
  MaxSlots = 64
  MaxStack = 24
  MaxParams = 8
  opaqueKinds = {jkFunc, jkType, jkRangeFn, jkSizeFn, jkGetFn, jkLenFn,
                 jkStrLenFn, jkMapLenFn, jkEmptyFn, jkPresentFn, jkAbsentFn,
                 jkAssertFn, jkSqrtFn, jkFloorFn, jkCeilFn, jkTruncFn, jkAbsFn,
                 jkSignFn, jkMinFn, jkMaxFn, jkClampFn, jkToIntFn, jkToFloatFn,
                 jkBitAndFn, jkBitOrFn, jkBitXorFn, jkBitNotFn, jkBitShlFn,
                 jkBitShrFn, jkBitSarFn, jkBitRotlFn, jkBitRotrFn,
                 jkBitPopcountFn, jkBitClzFn, jkBitCtzFn,
                 jkBitTestFn, jkBitSetFn, jkBitClearFn,
                 jkStrStartsWithFn, jkStrEndsWithFn,
                 jkSetFn, jkRange}
  unplacedKinds = opaqueKinds - {jkRange} + {jkMixed, jkNone}
    ## Operands that are in no register.
  passableOps = {opLoadName, opLoadNativeFast,
    opCallName0, opCallName1, opCallNameN,
    opCallSplice, opMakeList, opMakeListSplice,
    opMakeMap, opMakeHashMap, opMakeNode, opMatchBind, opMatchBindReplace,
    opApplySelector, opApplySelectorTop, opSetPath,
    opResolveMessage, opSend, opPlaceSendReceiver, opNew, opForEach, opJumpIfAbsent}
    ## Instructions the JIT does not compile but that may lie on a path the
    ## compiled code never takes, such as before the loop it starts at or inside
    ## an error branch that always fails. None can give anything else hold of
    ## the activation's scope: a closure made before the loop would go on
    ## reading locals that now change in registers.

var
  # The instruction being worked on, for the location of a rejection. Not
  # counted: the chunk outlives the compile.
  atChunk {.threadvar.}: pointer
  atIp {.threadvar.}: int

proc reject(why: string, permanent = true) {.noreturn.} =
  var error = newException(JitReject, why)
  error.permanent = permanent
  if atChunk != nil:
    let chunk {.cursor.} = cast[Chunk](atChunk)
    if atIp >= 0 and atIp < chunk.instructionLocs.len:
      error.loc = chunk.instructionLocs[atIp]
  raise error

proc spoken(name: string): string =
  ## A local's name as the source has it.
  let at = name.rfind(':')
  "`" & (if name.startsWith(BlockBindingPrefix) and at >= 0: name[at + 1 .. ^1]
         else: name) & "`"

proc isCompilerName(name: string): bool =
  ## A binding nothing can read before the code that makes it runs again: a
  ## loop's own counters, and the variables of a block inside a loop.
  name.startsWith(BlockBindingPrefix) or name.startsWith("__gene_repeat_")

proc inWords(v: Value): string =
  case v.kind
  of vkInt: "an Int too large for the JIT"
  of vkString: "a Str"
  of vkFunction: "a function the JIT cannot call"
  of vkNativeFn: "a native function"
  else: "a " & ($v.kind)[2 .. ^1]

proc activity(chunk: Chunk, at: int): string =
  ## What the instruction at `at`, which the JIT does not compile, is for.
  let inst = chunk.instructions[at]
  case inst.op
  of opLoadStdlibPath:
    var path = ""
    for part in chunk.constants[inst.intArg].body:
      if path.len > 0: path.add "/"
      path.add part.strVal
    "uses $" & path
  of opCallName0, opCallName1, opCallNameN: "calls `" & inst.name & "`"
  of opLoadName: "looks up `" & inst.name & "` by name"
  of opCallLocal0, opCallLocal1, opCallLocalN:
    "calls the local function " & spoken(inst.name)
  of opMakeList, opMakeListSplice: "makes a List"
  of opMakeMap, opMakeHashMap: "makes a Map"
  of opMakeNode, opNew: "makes an instance"
  of opMakeFn: "makes a function"
  of opLoadLocalField, opApplySelector, opApplySelectorTop, opGetPath,
     opMakeSelector: "reads through a path that is more than names and indexes"
  of opSetPath, opSetStaticPath: "changes a field or an item"
  of opResolveMessage, opSend: "sends ." & inst.name
  of opSendLocal, opSendOuterLocal: "sends ." & chunk.instructions[at + 1].name
  of opForEach: "loops over something other than a plain $range"
  of opTry: "uses try"
  of opMatch, opMatchBind, opMatchBindReplace: "uses match"
  of opFail, opPanic: "raises an error"
  of opAwait, opSpawn, opTaskScope, opSupervisor: "uses tasks"
  of opYield: "yields"
  of opJumpIfAbsent: "uses an optional send"
  else: "uses " & $inst.op

proc kindOf*(v: Value): JitKind =
  ## The kind compiled code can hold `v` as, or jkMixed.
  case v.kind
  of vkInt: (if v.isSmallInt: jkInt else: jkMixed)
  of vkFloat: jkFloat
  of vkBool: jkBool
  of vkNil: jkNil
  of vkSymbol: jkSym
  of vkChar: jkChar
  of vkList: (if layout.valid: jkList else: jkMixed)
  of vkMap: (if layout.valid and v.isPropMap: jkMap else: jkMixed)
  of vkNode: (if layout.valid and v.isNodeValue: jkNode else: jkMixed)
  of vkString: (if layout.strings: jkStr else: jkMixed)
  of vkBuffer:
    let storage = v.bufferStorageKind
    if layout.buffers and storage != bskValues:
      JitKind(ord(jkBufI8) + ord(storage) - ord(bskI8))
    else: jkMixed
  else: jkMixed

proc mathFn(name: string): JitKind =
  ## A builtin function compiled inline by the JIT, or jkNone.
  case name
  of "math/sqrt": jkSqrtFn
  of "math/floor": jkFloorFn
  of "math/ceil": jkCeilFn
  of "math/trunc": jkTruncFn
  of "math/abs": jkAbsFn
  of "math/sign": jkSignFn
  of "math/min": jkMinFn
  of "math/max": jkMaxFn
  of "math/clamp": jkClampFn
  of "to_int": jkToIntFn
  of "to_float": jkToFloatFn
  of "present?": jkPresentFn
  of "absent?": jkAbsentFn
  of "assert": jkAssertFn
  of "str/byte_size": jkStrLenFn
  of "str/starts_with?": jkStrStartsWithFn
  of "str/ends_with?": jkStrEndsWithFn
  of "map_size": jkMapLenFn
  of "bit/and": jkBitAndFn
  of "bit/or": jkBitOrFn
  of "bit/xor": jkBitXorFn
  of "bit/not": jkBitNotFn
  of "bit/shl": jkBitShlFn
  of "bit/shr": jkBitShrFn
  of "bit/sar": jkBitSarFn
  of "bit/rotl": jkBitRotlFn
  of "bit/rotr": jkBitRotrFn
  of "bit/popcount": jkBitPopcountFn
  of "bit/leading_zeros": jkBitClzFn
  of "bit/trailing_zeros": jkBitCtzFn
  of "bit/test?": jkBitTestFn
  of "bit/set": jkBitSetFn
  of "bit/clear": jkBitClearFn
  else: jkNone

proc mathFnOf*(v: Value): JitKind =
  ## The same for a value, such as an imported `sqrt` or `bit/and`.
  if v.kind == vkNativeFn and (v.nativeImpl != nil or v.nativeCallImpl != nil):
    mathFn(v.nativeFnName)
  else: jkNone

proc inWords(kind: JitKind): string =
  case kind
  of jkInt: "an Int"
  of jkFloat: "a Float"
  of jkBool: "a Bool"
  of jkNil: "nil"
  of jkSym: "a Sym"
  of jkChar: "a Char"
  of jkList: "a List"
  of jkMap: "a Map"
  of instanceKinds: "an instance"
  of jkStr: "a Str"
  of bufferKinds: "a Buffer"
  else: "something else"

proc plainKeys(chunk: Chunk, at: int): seq[Value] =
  ## The names and positions of the constant Path loaded at `at`; empty when it
  ## is not one of those alone.
  let path = chunk.constants[chunk.instructions[at].intArg]
  if path.kind != vkNode or path.head.kind != vkSymbol or
      path.head.symVal != "Path" or path.props.len != 0:
    return
  for part in path.body:
    if not (part.isSmallInt or part.kind == vkString and part.isInternedStr):
      return @[]
    result.add part

proc annotationKind(annotation: Value): JitKind =
  ## The one kind an annotation admits unchanged; jkNone when it constrains
  ## nothing, jkMixed when only the interpreter's boundary check can tell.
  if annotation.kind == vkNil: return jkNone
  if annotation.kind != vkSymbol: return jkMixed
  case annotation.symVal
  of "Any": jkNone
  of "Int", "Integer": jkInt
  of "Float", "F64": jkFloat
  of "Bool": jkBool
  of "Str", "String": jkStr
  of "Sym", "Symbol": jkSym
  of "Char": jkChar
  else: jkMixed

# --- Decoding ----------------------------------------------------------------

proc variable(d: var Decoder, depth, slot: int, name: string): int =
  ## The unit's own slot for a variable around the region.
  for i, known in d.variables:
    if known.depth == depth and known.slot == slot: return known.home
  if d.done.slots >= MaxSlots: reject "uses too many variables"
  let held = d.peek(depth, slot)
  var made = JitVariable(depth: depth, slot: slot, name: name,
                         home: d.done.slots, declares: NIL)
  if held.found:
    made.kind = kindOf(held.value)
    if made.kind == jkMixed: made.what = inWords(held.value)
    if made.kind in heapKinds + bufferKinds: made.sample = held.value.bits
  made.declared = annotationKind(held.declared)
  d.variables.add made
  inc d.done.slots
  made.home

proc loadAround(d: var Decoder, depth, slot: int, name: string): Op =
  ## Read a variable around the region: a function is called where it is, and
  ## anything else is an input.
  let held = d.peek(depth, slot)
  if held.kind == jrkFunction or held.kind == jrkValue and
      (mathFnOf(held.value) != jkNone or held.value.kind == vkType):
    Op(kind: skLoadOuter, a: depth, b: slot, why: name)
  else:
    Op(kind: skLoad, a: d.variable(depth, slot, name), why: name)

proc listElemKindByte(annotation: Value): uint8 =
  ## Expected `GeneList.itemsKind` byte for `(List T)` of a bare scalar `T`,
  ## or 0 when `annotation` does not require a List item kind guard.
  if annotation.kind != vkNode or annotation.props.len != 0 or
      annotation.head.kind != vkSymbol or annotation.head.symVal != "List" or
      annotation.body.len != 1 or annotation.body[0].kind != vkSymbol:
    return 0
  case annotation.body[0].symVal
  of "Int", "Integer": uint8(ord(vkInt)) + 1
  of "Float", "F64": uint8(ord(vkFloat)) + 1
  of "Bool": uint8(ord(vkBool)) + 1
  of "Str", "String": uint8(ord(vkString)) + 1
  of "Sym", "Symbol": uint8(ord(vkSymbol)) + 1
  of "Char": uint8(ord(vkChar)) + 1
  of "Nil": uint8(ord(vkNil)) + 1
  else: 0

proc matchScalarType(pat: Value): tuple[ok: bool, bindName: string, kind: JitKind] =
  ## `(name : T)` or `(_ : T)` where `T` is a bare scalar builtin type or `Any`.
  if pat.kind != vkNode or pat.props.len != 0 or pat.head.kind != vkSymbol or
      pat.body.len != 2 or pat.body[0].kind != vkSymbol or pat.body[0].symVal != ":" or
      pat.body[1].kind != vkSymbol:
    return
  let wanted =
    case pat.body[1].symVal
    of "Any": jkNone
    of "Int", "Integer": jkInt
    of "Float", "F64": jkFloat
    of "Bool": jkBool
    of "Str", "String": jkStr
    of "Sym", "Symbol": jkSym
    of "Char": jkChar
    of "Nil": jkNil
    else: jkMixed
  if wanted == jkMixed: return
  (true, (if pat.head.symVal == "_": "" else: pat.head.symVal), wanted)

proc isRestItem(pat: Value): bool =
  if pat.kind == vkSymbol: pat.symVal.len > 3 and pat.symVal.endsWith("...")
  elif pat.kind == vkNode and pat.head.kind == vkSymbol and pat.head.symVal == "...":
    true
  else: false

proc isSimpleAtomPattern(pat: Value): bool =
  ## A non-binding pattern that matches by equality or scalar kind (`1`, `"x"`, `%K`, `_`, `(_ : Sym)`).
  case pat.kind
  of vkInt, vkFloat, vkBool, vkNil, vkString, vkChar:
    kindOf(pat) != jkMixed
  of vkSymbol:
    pat.symVal == "_"
  of vkNode:
    if pat.head.kind == vkSymbol and pat.head.symVal == "unquote" and
        pat.props.len == 0 and pat.body.len == 1 and pat.body[0].kind == vkSymbol:
      return true
    let st = matchScalarType(pat)
    st.ok and st.bindName.len == 0
  else:
    false

proc isSimpleListItemPattern(pat: Value, seen: var seq[string]): bool =
  if pat.isRestItem: return false
  if pat.isSimpleAtomPattern: return true
  if pat.kind == vkSymbol:
    if pat.symVal in seen: return false
    seen.add pat.symVal
    return true
  let st = matchScalarType(pat)
  if st.ok:
    if st.bindName.len > 0:
      if st.bindName in seen: return false
      seen.add st.bindName
    return true
  false

proc isSimpleMatchPattern(pat: Value): bool =
  if pat.isSimpleAtomPattern: return true
  if pat.kind == vkSymbol: return true
  if matchScalarType(pat).ok: return true
  if pat.kind == vkList:
    var seen: seq[string]
    for sub in pat.listItems:
      if not isSimpleListItemPattern(sub, seen): return false
    return true
  if pat.kind == vkNode and pat.head.kind == vkSymbol and pat.head.symVal == "|" and
      pat.props.len == 0 and pat.body.len >= 1:
    for sub in pat.body:
      if not sub.isSimpleAtomPattern: return false
    return true
  false

proc canDecodeMatch(mp: MatchProto): bool =
  if mp == nil: return false
  for cl in mp.clauses:
    if not cl.pattern.isSimpleMatchPattern: return false
  true

proc decodeBlock(d: var Decoder, chunk: Chunk, frames: seq[int],
                 frameChunks: seq[Chunk], enclosing: seq[LoopTarget],
                 first = 0, stop = -1, subBody = false, inTry = false) =
  ## Append `chunk`: the function's own when `frames` has one entry, else a
  ## lexical block inside it. `frames` gives the first slot of each scope from
  ## the function in, so a block's locals and its enclosing ones all become
  ## slots of one activation. In a region, whose instructions are
  ## `first ..< stop`, the first of `frames` stands for the scope it runs in,
  ## and `variable` gives that scope's slots.
  let blockId = d.at.len
  let count = chunk.instructions.len
  let base = frames[^1]
  if count == 0: reject "empty"
  if d.done.ops.len + count > MaxOps: reject "too large"
  d.at.add newSeq[int](count + 1)
  d.done.chunks.add chunk
  var loops = enclosing
  let ends = if stop >= 0: stop else: count
  template emitOp(op: Op) =
    d.done.ops.add op
    d.done.ops[^1].blockId = int32(blockId)
    d.done.ops[^1].ip = int32(d.ip)
  template around(depth: int): bool = d.region and depth >= frames.len - 1
    ## Whether a scope `depth` up is the region's own or further out.
  template constant(index: int): Value = chunk.constants[index]
  template jump(op: OpKind, destination: int) =
    d.fixes.add (d.done.ops.len, blockId, destination)
    emitOp Op(kind: op)
  template binary(which: int) =
    emitOp Op(kind: skBin, bin: NativeFastKind(which))
  template local(slot: int): int =
    (if around(0): d.variable(0, slot, chunk.localNames[slot])
     elif slot < 0 or slot >= chunk.localNames.len and frames.len > 1 or
        base + slot >= d.done.slots: reject "a slot out of range"
     else: base + slot)
  template held(depth: int): bool = depth < frames.len and not around(depth)
    ## Whether a scope `depth` up is still part of this activation.
  template outward(op: OpKind, up, slot: int, args = 0, isTail = false) =
    if d.region:
      emitOp Op(kind: op, a: up - (frames.len - 1), b: slot, argc: args,
                why: chunk.instructions[d.ip].name)
      continue
    if not d.proto.needsCallScope or up < frames.len:
      reject "an outer slot without a call scope"
    emitOp Op(kind: op, a: up - frames.len, b: slot, argc: args, tail: isTail,
              why: chunk.instructions[d.ip].name)
  template makesRange(at: int): bool =
    ## A plain call whose result an inlined `for` takes at once.
    at >= 0 and at + 1 < count and
      chunk.instructions[at + 1].op == opForInlineBegin and
      not chunk.instructions[at + 1].flag and
      (chunk.instructions[at].op == opCall2 or
       (chunk.instructions[at].op == opCall and
        chunk.instructions[at].intArg == 3 and
        chunk.instructions[at].names.len == 0))
  for i in first ..< ends:
    let inst = chunk.instructions[i]
    d.at[blockId][i] = d.done.ops.len
    d.ip = i
    atChunk = cast[pointer](chunk)
    atIp = i
    if inst.op in {opCallName0, opCallName1, opCallNameN}:
      # `(+ a b c)` and `(- a)` have no instruction of their own.
      let argc = case inst.op
        of opCallName0: 0
        of opCallName1: 1
        else: inst.depth
      let kind = case inst.name
        of "+": nfkAdd
        of "-": nfkSub
        of "*": nfkMul
        of "/": nfkDiv
        else: nfkNone
      if kind != nfkNone and (argc > 1 or argc == 1 and kind == nfkSub):
        emitOp Op(kind: skFold, bin: kind, argc: argc, chunk: chunk, a: i,
                  why: inst.name)
        if inst.tail and not d.region: emitOp Op(kind: skRet)
        continue
    if d.region and around(0) and
        inst.op in {opCallLocal0, opCallLocal1, opCallLocalN}:
      outward(skCallOuter, 0, inst.intArg, (case inst.op
        of opCallLocal0: 0
        of opCallLocal1: 1
        else: inst.depth))
    if inst.op in {opCallLocal0, opCallLocal1, opCallLocalN}:
      if inst.names.len != 0:
        emitOp Op(kind: skReject, why: chunk.activity(i))
      else:
        emitOp Op(kind: skCallLocal, a: local(inst.intArg),
                  argc: (case inst.op
                         of opCallLocal0: 0
                         of opCallLocal1: 1
                         else: inst.depth),
                  tail: inst.tail and not d.region, why: inst.name)
      continue
    if inst.names.len == 0 and
        inst.op in {opLoadName, opCallName0, opCallName1, opCallNameN}:
      if inTry and inst.op == opLoadName:
        # An unowned `try` body shares the enclosing scope and looks up its
        # locals by name. Resolve enclosing slots before falling back to module.
        var found = false
        for fIdx in countdown(frames.high, 0):
          let names = if fIdx == 0 and not d.region: d.proto.localNames
                      else: frameChunks[fIdx].localNames
          let slot = names.find(inst.name)
          if slot >= 0:
            if fIdx == 0 and d.region:
              emitOp d.loadAround(0, slot, inst.name)
            else:
              emitOp Op(kind: skLoad, a: frames[fIdx] + slot)
            found = true
            break
        if found: continue
      # Something defined further down in the module: `inferOnce` finds it.
      emitOp Op(kind: (if inst.op == opLoadName: skLoadOuter else: skCallOuter),
                a: -1, why: inst.name, tail: inst.tail and not d.region,
                argc: (case inst.op
                       of opCallName1: 1
                       of opCallNameN: inst.depth
                       else: 0))
      continue
    template atApply(index: int): bool =
      index < ends and chunk.instructions[index].op == opApplySelectorTop and
        not chunk.instructions[index].flag
    if inst.op == opPushConst and atApply(i + 1) and plainKeys(chunk, i).len > 0:
      emitOp Op(kind: skNop)               # the read is the next instruction's
      continue
    if inst.op == opApplySelectorTop and i > first and atApply(i):
      let before = chunk.instructions[i - 1]
      if before.op == opPushConst and plainKeys(chunk, i - 1).len > 0:
        emitOp Op(kind: skRead, keys: plainKeys(chunk, i - 1))
        continue
      if before.op == opMakeSelector:
        emitOp Op(kind: skNop)             # done by the one before
        continue
    if inst.op == opMakeSelector and inst.intArg > 0 and atApply(i + 1):
      emitOp Op(kind: skSelect, argc: inst.intArg)
      continue
    if inst.op == opGetPath and not inst.flag and plainKeys(chunk, i).len > 0:
      emitOp Op(kind: skRead, keys: plainKeys(chunk, i))
      continue
    if inst.op in {opSend, opResolveMessage} and inst.intArg == 0:
      emitOp Op(kind: skSend, why: inst.name)
      continue
    if inst.op == opSetPath and inst.intArg == 1:
      emitOp Op(kind: skSetField, a: 1)
      continue
    if inst.op == opSetStaticPath:
      let keys = plainKeys(chunk, i)
      if keys.len == 1 and keys[0].kind == vkString:
        emitOp Op(kind: skSetField, a: 0, value: keys[0])
      else:
        emitOp Op(kind: skReject, why: chunk.activity(i))
      continue
    if inst.op in passableOps + {opGetPath, opMakeSelector}:
      emitOp Op(kind: skReject, why: chunk.activity(i))
      continue
    while loops.len > 0 and loops[^1].blockId == blockId and i >= loops[^1].stop:
      discard loops.pop
    case inst.op
    of opNoop, opLoopLeave, opJitRegion: emitOp Op(kind: skNop)
    of opPushConst: emitOp Op(kind: skConst, value: constant(inst.intArg))
    of opLoadLocal, opLoadLocalFast, opCompareLocalsJumpIfFalse,
       opLoadLocalField, opSendLocal:
      # The fused comparison runs as its first load; the rest follow in place.
      if around(0): emitOp d.loadAround(0, inst.intArg, inst.name)
      else: emitOp Op(kind: skLoad, a: local(inst.intArg))
    of opDefineLocal: emitOp Op(kind: skDefine, a: local(inst.intArg))
    of opRedefineLocal: emitOp Op(kind: skRedefine, a: local(inst.intArg))
    of opSetLocal, opSetLocalPop:
      # The opPop that opSetLocalPop covers follows in place.
      emitOp Op(kind: skSet, a: local(inst.intArg))
    of opSetOuterLocal:
      if around(inst.depth):
        emitOp Op(kind: skSet,
          a: d.variable(inst.depth - (frames.len - 1), inst.intArg, inst.name))
        continue
      if not held(inst.depth): reject "assigns an outer variable"
      emitOp Op(kind: skSet, a: frames[^(1 + inst.depth)] + inst.intArg)
    of opPop: emitOp Op(kind: skPop)
    of opNot: emitOp Op(kind: skNot)
    of opNativeFast2, opIntFast2: binary inst.intArg
    of opIntAdd2: binary ord(nfkAdd)
    of opIntSub2: binary ord(nfkSub)
    of opIntMul2: binary ord(nfkMul)
    of opIntLt2: binary ord(nfkLt)
    of opIntGt2: binary ord(nfkGt)
    of opIntLe2: binary ord(nfkLe)
    of opIntGe2: binary ord(nfkGe)
    of opNativeFastConst, opIntFastConst, opCompareConstJumpIfFalse,
       opIntAddConst, opIntSubConst, opIntMulConst, opIntLtConst,
       opIntGtConst, opIntLeConst, opIntGeConst:
      emitOp Op(kind: skConst, value: constant(inst.depth))
      binary (case inst.op
              of opIntAddConst: ord(nfkAdd)
              of opIntSubConst: ord(nfkSub)
              of opIntMulConst: ord(nfkMul)
              of opIntLtConst: ord(nfkLt)
              of opIntGtConst: ord(nfkGt)
              of opIntLeConst: ord(nfkLe)
              of opIntGeConst: ord(nfkGe)
              else: inst.intArg)
    of opJump: jump(skJump, inst.intArg)
    of opJumpIfFalse: jump(skBrFalse, inst.intArg)
    of opJumpIfFalseOrPop: jump(skAnd, inst.intArg)
    of opJumpIfTrueOrPop: jump(skOr, inst.intArg)
    of opJumpIfPresentOrPop: jump(skPresent, inst.intArg)
    of opLoopEnter:
      loops.add (d.loops, blockId, inst.intArg, inst.depth)
      emitOp Op(kind: skLoopEnter, b: d.loops)
      if blockId == 0 and not d.region:
        d.done.loops.add (d.loops, i + 1, inst.intArg,
          i + 1 < count and chunk.instructions[i + 1].op == opForInlineNext)
      inc d.loops
    of opLoopBreak, opLoopContinue:
      if loops.len == 0: reject "a loop exit outside an inline loop"
      let target = loops[^1]
      d.fixes.add (d.done.ops.len, target.blockId,
        (if inst.op == opLoopBreak: target.stop else: target.next))
      emitOp Op(kind: skLoopExit, b: target.id)
    of opBlockScope:
      let inner = chunk.subchunks[inst.intArg]
      let first = d.done.slots
      d.done.slots += inner.localNames.len
      if d.done.slots > MaxSlots: reject "too many locals"
      emitOp Op(kind: skForget, a: first, b: inner.localNames.len)
      if inst.name.len > 0:
        let slot = inner.localNames.find(inst.name)
        if slot < 0: reject "a block value with no slot"
        emitOp Op(kind: skDefine, a: first + slot)
        emitOp Op(kind: skPop)
      d.decodeBlock(inner, frames & first, frameChunks & inner, loops,
                    subBody = true)
    of opTry:
      let tp = chunk.tries[inst.intArg]
      if tp == nil or tp.ensureBody != nil:
        emitOp Op(kind: skReject, why: "uses try")
        continue
      # On the happy path no exception is raised; any error in compiled code
      # bails and rolls back so the interpreter runs the catch clauses.
      d.decodeBlock(tp.body, frames, frameChunks, loops, subBody = true,
                    inTry = true)
      d.ip = i
      atChunk = cast[pointer](chunk)
      atIp = i
    of opFail, opPanic:
      emitOp Op(kind: skBail)
    of opMatch:
      let mp = chunk.matches[inst.intArg]
      if not canDecodeMatch(mp):
        emitOp Op(kind: skReject, why: "uses match")
        continue
      if d.done.slots >= MaxSlots: reject "too many locals"
      let targetSlot = d.done.slots
      inc d.done.slots
      emitOp Op(kind: skRedefine, a: targetSlot)
      emitOp Op(kind: skPop)
      var endJumps: seq[int]
      var irrefutable = false
      template emitUnquote(name: string) =
        var found = false
        for fIdx in countdown(frames.high, 0):
          let names = if fIdx == 0 and not d.region: d.proto.localNames
                      else: frameChunks[fIdx].localNames
          let slot = names.find(name)
          if slot >= 0:
            if fIdx == 0 and d.region:
              emitOp d.loadAround(0, slot, name)
            else:
              emitOp Op(kind: skLoad, a: frames[fIdx] + slot)
            found = true
            break
        if not found:
          emitOp Op(kind: skLoadOuter, a: -1, why: name)
      template emitAtomEq(atom: Value) =
        emitOp Op(kind: skLoad, a: targetSlot)
        if atom.kind == vkNode:
          emitUnquote(atom.body[0].symVal)
        else:
          emitOp Op(kind: skConst, value: atom)
        emitOp Op(kind: skBin, bin: nfkEq)
      for cl in mp.clauses:
        let pat = cl.pattern
        var missJumps: seq[int]
        var hitJumps: seq[int]
        var bindName = ""
        var listBinds: seq[tuple[idx: int, name: string]]
        let st = matchScalarType(pat)
        if pat.kind == vkSymbol:
          irrefutable = true
          if pat.symVal != "_": bindName = pat.symVal
        elif st.ok:
          bindName = st.bindName
          if st.kind == jkNone:
            irrefutable = true
          else:
            emitOp Op(kind: skLoad, a: targetSlot)
            missJumps.add d.done.ops.len
            emitOp Op(kind: skBrNotKind, b: ord(st.kind))
        elif pat.kind == vkList:
          emitOp Op(kind: skLoad, a: targetSlot)
          missJumps.add d.done.ops.len
          emitOp Op(kind: skBrNotListLen, b: pat.listItems.len)
          for idx, sub in pat.listItems:
            let itemType = matchScalarType(sub)
            if sub.kind == vkSymbol:
              if sub.symVal != "_": listBinds.add (idx, sub.symVal)
            elif itemType.ok:
              if itemType.kind != jkNone:
                emitOp Op(kind: skLoad, a: targetSlot)
                emitOp Op(kind: skRead, keys: @[newInt(idx)])
                missJumps.add d.done.ops.len
                emitOp Op(kind: skBrNotKind, b: ord(itemType.kind))
              if itemType.bindName.len > 0:
                listBinds.add (idx, itemType.bindName)
            else:
              emitOp Op(kind: skLoad, a: targetSlot)
              emitOp Op(kind: skRead, keys: @[newInt(idx)])
              if sub.kind == vkNode:
                emitUnquote(sub.body[0].symVal)
              else:
                emitOp Op(kind: skConst, value: sub)
              emitOp Op(kind: skBin, bin: nfkEq)
              missJumps.add d.done.ops.len
              emitOp Op(kind: skBrFalse)
        elif pat.kind == vkNode and pat.head.kind == vkSymbol and pat.head.symVal == "|":
          for sIdx, sub in pat.body:
            let subType = matchScalarType(sub)
            if (sub.kind == vkSymbol and sub.symVal == "_") or
                (subType.ok and subType.kind == jkNone):
              irrefutable = true
              hitJumps.add d.done.ops.len
              emitOp Op(kind: skJump)
              break
            if subType.ok:
              emitOp Op(kind: skLoad, a: targetSlot)
              if sIdx < pat.body.high:
                let missIdx = d.done.ops.len
                emitOp Op(kind: skBrNotKind, b: ord(subType.kind))
                hitJumps.add d.done.ops.len
                emitOp Op(kind: skJump)
                d.done.ops[missIdx].a = d.done.ops.len
              else:
                missJumps.add d.done.ops.len
                emitOp Op(kind: skBrNotKind, b: ord(subType.kind))
            else:
              emitAtomEq(sub)
              if sIdx < pat.body.high:
                emitOp Op(kind: skNot)
                hitJumps.add d.done.ops.len
                emitOp Op(kind: skBrFalse)
              else:
                missJumps.add d.done.ops.len
                emitOp Op(kind: skBrFalse)
        else:
          emitAtomEq(pat)
          missJumps.add d.done.ops.len
          emitOp Op(kind: skBrFalse)
        let armStart = d.done.ops.len
        for idx in hitJumps: d.done.ops[idx].a = armStart
        let armBase = d.done.slots
        d.done.slots += cl.body.localNames.len
        if d.done.slots > MaxSlots: reject "too many locals"
        if cl.body.localNames.len > 0:
          emitOp Op(kind: skForget, a: armBase, b: cl.body.localNames.len)
        if bindName.len > 0:
          let slot = cl.body.localNames.find(bindName)
          if slot >= 0:
            emitOp Op(kind: skLoad, a: targetSlot)
            emitOp Op(kind: skDefine, a: armBase + slot)
            emitOp Op(kind: skPop)
        for (idx, bname) in listBinds:
          let slot = cl.body.localNames.find(bname)
          if slot >= 0:
            emitOp Op(kind: skLoad, a: targetSlot)
            emitOp Op(kind: skRead, keys: @[newInt(idx)])
            emitOp Op(kind: skDefine, a: armBase + slot)
            emitOp Op(kind: skPop)
        d.decodeBlock(cl.body, frames & armBase, frameChunks & cl.body, loops,
                      subBody = true)
        d.ip = i
        atChunk = cast[pointer](chunk)
        atIp = i
        endJumps.add d.done.ops.len
        emitOp Op(kind: skJump)
        let nextClause = d.done.ops.len
        for idx in missJumps: d.done.ops[idx].a = nextClause
        if irrefutable: break
      if not irrefutable:
        if mp.elseBody != nil:
          let elseBase = d.done.slots
          d.done.slots += mp.elseBody.localNames.len
          if d.done.slots > MaxSlots: reject "too many locals"
          if mp.elseBody.localNames.len > 0:
            emitOp Op(kind: skForget, a: elseBase, b: mp.elseBody.localNames.len)
          d.decodeBlock(mp.elseBody, frames & elseBase,
                        frameChunks & mp.elseBody, loops, subBody = true)
          d.ip = i
          atChunk = cast[pointer](chunk)
          atIp = i
          endJumps.add d.done.ops.len
          emitOp Op(kind: skJump)
        else:
          emitOp Op(kind: skBail)
      let afterMatch = d.done.ops.len
      for idx in endJumps: d.done.ops[idx].a = afterMatch
    of opReturn, opReturnBareInt, opReturnIntAdd2:
      if inst.op == opReturnIntAdd2: binary ord(nfkAdd)
      if frames.len == 1 and not subBody and d.region:
        # The add of a sum that is the region's value and the function's.
        if inst.op != opReturnIntAdd2 or i != ends - 1: reject "returns"
      elif frames.len == 1 and not subBody: emitOp Op(kind: skRet)
      else: jump(skJump, count)          # a block's value is left on the stack
    of opExplicitReturn:
      if d.region:
        if not d.whole: reject "returns from the function around it"
        emitOp Op(kind: skRegionEnd)
        continue
      emitOp Op(kind: skRet)
    of opReturnLocalIfIntLtConst, opReturnLocalIfIntLtImm:
      # Runs in place of itself and the four instructions after it.
      if frames.len > 1 or subBody: reject "a return guard in a block"
      emitOp Op(kind: skLoad, a: local(inst.intArg))
      emitOp Op(kind: skConst, value:
        (if inst.op == opReturnLocalIfIntLtImm: newInt(inst.depth)
         else: constant(inst.depth)))
      binary ord(nfkLt)
      jump(skBrFalse, i + 5)
      emitOp Op(kind: skLoad, a: local(inst.intArg))
      # What is returned here is the region's value: it ends at the return.
      if d.region: jump(skJump, ends)
      else: emitOp Op(kind: skRet)
    of opRecur1, opRecur1LocalIntSubConst, opRecur1LocalIntSubImm,
       opRecur1LocalIntSubConstSameScope, opRecur1LocalIntSubImmSameScope:
      if frames.len > 1 or subBody: reject "a recursion opcode in a block"
      if inst.op != opRecur1:
        # Runs in place of itself and the two instructions after it.
        emitOp Op(kind: skLoad, a: local(inst.intArg))
        emitOp Op(kind: skConst, value:
          (if inst.op in {opRecur1LocalIntSubImm, opRecur1LocalIntSubImmSameScope}:
             newInt(inst.depth)
           else: constant(inst.depth)))
        binary ord(nfkSub)
      emitOp Op(kind: skCallSelf, argc: 1, tail: inst.tail and not d.region)
      if inst.op != opRecur1: jump(skJump, i + 3)
    of opLoadOuterLocal, opSendOuterLocal:
      if around(inst.depth):
        emitOp d.loadAround(inst.depth - (frames.len - 1), inst.intArg, inst.name)
      elif held(inst.depth):
        emitOp Op(kind: skLoad, a: frames[^(1 + inst.depth)] + inst.intArg)
      else:
        outward(skLoadOuter, inst.depth, inst.intArg)
    of opCallParentLocal0, opCallParentLocal1:
      if held(1):
        emitOp Op(kind: skCallLocal, a: frames[^2] + inst.intArg,
                  argc: ord(inst.op == opCallParentLocal1),
                  tail: inst.tail and not d.region, why: inst.name)
      else:
        outward(skCallOuter, 1, inst.intArg,
                ord(inst.op == opCallParentLocal1), inst.tail)
    of opCallOuterLocal0, opCallOuterLocal1:
      if held(inst.depth):
        emitOp Op(kind: skCallLocal, a: frames[^(1 + inst.depth)] + inst.intArg,
                  argc: ord(inst.op == opCallOuterLocal1),
                  tail: inst.tail and not d.region, why: inst.name)
      else:
        outward(skCallOuter, inst.depth, inst.intArg,
                ord(inst.op == opCallOuterLocal1), inst.tail)
    of opCall0, opCall1, opCall2, opCall:
      if inst.names.len != 0 and inst.op == opCall and inst.intArg == 0:
        let site = chunk.callSites.getOrDefault(i, NIL)
        if site.kind == vkNode and site.nodeImmutable:
          emitOp Op(kind: skReject, why: "makes an immutable instance")
        else: emitOp Op(kind: skMake, names: inst.names)
        continue
      if inst.names.len != 0:
        emitOp Op(kind: skReject, why: "a call with named arguments")
        continue
      if makesRange(i):
        var step = 1'i64
        if inst.op == opCall:
          let given = d.done.ops[^1]
          # The constant is the step only when no other path leads to the call,
          # as the branches of an `if` in its place do.
          var joined = false
          for other in chunk.instructions:
            if other.op in {opJump, opJumpIfFalse, opJumpIfFalseOrPop,
                            opJumpIfTrueOrPop, opJumpIfPresentOrPop,
                            opJumpIfAbsent} and other.intArg == i:
              joined = true
          if joined or given.kind != skConst or not given.value.isSmallInt or
              given.value.smallIntVal == 0:
            emitOp Op(kind: skReject, why: "a range step that is not a constant")
            continue
          step = given.value.smallIntVal
        emitOp Op(kind: skCallRange, argc: (if inst.op == opCall: 3 else: 2),
                  step: step)
        continue
      emitOp Op(kind: skCallStack, tail: inst.tail and not d.region,
                argc: (case inst.op
                       of opCall0: 0
                       of opCall1: 1
                       of opCall2: 2
                       else: inst.intArg))
    of opLoadStdlibPath:
      let path = constant(inst.intArg)
      if path.kind == vkNode and path.props.len == 0 and path.body.len == 1 and
          path.body[0].kind == vkString and path.body[0].strVal == "range":
        emitOp Op(kind: skRangeFn, a: i, chunk: chunk)
      elif path.kind == vkNode and path.props.len == 0 and path.body.len == 1 and
          path.body[0].kind == vkString and path.body[0].strVal == "size":
        emitOp Op(kind: skSizeFn, a: i, chunk: chunk)
      elif path.kind == vkNode and path.props.len == 0 and path.body.len == 1 and
          path.body[0].kind == vkString and
          mathFn(path.body[0].strVal) != jkNone:
        emitOp Op(kind: skMathFn, a: i, chunk: chunk, why: path.body[0].strVal)
      elif path.kind == vkNode and path.props.len == 0 and path.body.len == 2 and
          path.body[0].kind == vkString and path.body[1].kind == vkString and
          mathFn(path.body[0].strVal & "/" & path.body[1].strVal) != jkNone:
        emitOp Op(kind: skMathFn, a: i, chunk: chunk,
                  why: path.body[0].strVal & "/" & path.body[1].strVal)
      else:
        emitOp Op(kind: skReject, why: chunk.activity(i))
    of opForInlineBegin:
      if makesRange(i - 1): emitOp Op(kind: skNop)
      elif inst.flag: emitOp Op(kind: skReject, why: "uses map_for")
      else: emitOp Op(kind: skForList)
    of opForInlineNext:
      let slot = local(inst.intArg)
      jump(skRangeNext, inst.depth)
      d.done.ops[^1].b = slot
      if inst.names.len > 0:
        # The body's own bindings, in the slots after the loop variable's.
        for offset in 1 .. inst.names.len:
          emitOp Op(kind: skForget, a: local(inst.intArg + offset), b: 1)
    of opCheckType: emitOp Op(kind: skCheck, value: constant(inst.intArg))
    of opDeclareType:
      let names = if frames.len == 1 and not d.region: d.proto.localNames
                  else: chunk.localNames
      let slot = names.find(inst.name)
      if slot < 0: reject "a declared type on an unknown local"
      let home = local(slot)
      if around(0):
        for known in d.variables.mitems:
          if known.home == home: known.declares = constant(inst.intArg)
      emitOp Op(kind: skDeclare, a: home, value: constant(inst.intArg))
    else:
      reject chunk.activity(i)
  d.at[blockId][ends] = d.done.ops.len

proc chunkCanExposeScope(chunk: Chunk): bool =
  ## Whether `chunk` or any nested child chunk (including skipped catch,
  ## ensure, match, or loop bodies) can retain a live reference to the
  ## activation's scope. Loop takeover must refuse such functions because
  ## modified locals live in native registers rather than the call scope.
  if chunk == nil: return false
  for inst in chunk.instructions:
    case inst.op
    of opMakeFn:
      let fnProto = chunk.functions[inst.intArg]
      if fnProto == nil or fnProto.capturePlan == nil or
          fnProto.capturePlan.activationLevels > 0:
        return true
    of opMakeEnv, opEval, opSyntaxCall, opSpawn, opTaskScope, opSupervisor,
       opDefineRuntimeMacro, opInvokeRuntimeMacro, opExecuteRuntimeMacro,
       opRuntimePipelineStage, opYield:
      return true
    else: discard
  for sub in chunk.subchunks:
    if sub.chunkCanExposeScope: return true
  for fl in chunk.forLoops:
    if fl != nil and fl.body.chunkCanExposeScope: return true
  for mp in chunk.matches:
    if mp == nil: continue
    for cl in mp.clauses:
      if cl.body.chunkCanExposeScope: return true
    if mp.elseBody.chunkCanExposeScope: return true
  for tp in chunk.tries:
    if tp == nil: continue
    if tp.body.chunkCanExposeScope: return true
    for c in tp.catches:
      if c.body.chunkCanExposeScope: return true
    if tp.ensureBody.chunkCanExposeScope: return true
  false

proc protoCanExposeScope*(proto: FunctionProto): bool =
  if proto == nil: return true
  if proto.chunk.chunkCanExposeScope: return true
  for pd in proto.paramDefaults:
    if pd.defaultChunk.chunkCanExposeScope: return true
  for np in proto.namedParams:
    if np.defaultValue.defaultChunk.chunkCanExposeScope: return true
  false

proc collapseMustBail(ops: var seq[Op]) =
  ## Any instruction from which every path leads to `skBail` can bail at once,
  ## so a cold error branch (such as `(if bad (fail ...))`) does not stop the
  ## rest of the function from compiling.
  let n = ops.len
  var mustBail = newSeq[bool](n)
  for i, op in ops:
    if op.kind == skBail: mustBail[i] = true
  var changed = true
  while changed:
    changed = false
    for i in countdown(n - 1, 0):
      if mustBail[i]: continue
      let op = ops[i]
      let bails =
        case op.kind
        of skRet, skRegionEnd, skLoopEnter: false
        of skJump, skLoopExit:
          op.a >= 0 and op.a < n and mustBail[op.a]
        of skBrFalse, skAnd, skOr, skPresent, skRangeNext,
           skBrNotKind, skBrNotListLen:
          i + 1 < n and mustBail[i + 1] and
            op.a >= 0 and op.a < n and mustBail[op.a]
        of skCallOuter, skCallSelf, skCallStack, skCallLocal:
          not op.tail and i + 1 < n and mustBail[i + 1]
        else:
          i + 1 < n and mustBail[i + 1]
      if bails:
        mustBail[i] = true
        changed = true
  for i in 0 ..< n:
    if mustBail[i]:
      ops[i] = Op(kind: skBail, blockId: ops[i].blockId, ip: ops[i].ip)

proc collapsePartialBail(ops: var seq[Op], entryOp: int, loopEntry = false) =
  ## Convert cold unsupported branch arms (`skReject`) into `skBail` when
  ## `entryOp` still has a non-bailing path to a return/region-end and no loop
  ## body bails unconditionally on every iteration. Otherwise leave `skReject`
  ## intact so diagnostics name the real reason.
  let n = ops.len
  if entryOp < 0 or entryOp >= n: return
  var hasReject = false
  for op in ops:
    if op.kind == skReject:
      hasReject = true
      break
  if not hasReject: return
  var canFinish = newSeq[bool](n)
  for i, op in ops:
    if op.kind in {skRet, skRegionEnd} or
        (op.kind in {skCallOuter, skCallSelf, skCallStack, skCallLocal} and
         op.tail):
      canFinish[i] = true
  var changed = true
  while changed:
    changed = false
    for i in countdown(n - 1, 0):
      if canFinish[i]: continue
      let op = ops[i]
      if op.kind in {skBail, skReject}: continue
      let reaches =
        case op.kind
        of skJump, skLoopExit:
          op.a >= 0 and op.a < n and canFinish[op.a]
        of skBrFalse, skAnd, skOr, skPresent, skRangeNext,
           skBrNotKind, skBrNotListLen:
          (i + 1 < n and canFinish[i + 1]) or
            (op.a >= 0 and op.a < n and canFinish[op.a])
        else:
          i + 1 < n and canFinish[i + 1]
      if reaches:
        canFinish[i] = true
        changed = true
  if not canFinish[entryOp]: return
  # Do not compile a loop whose body unconditionally bails on every iteration:
  # entering that loop with count > 0 would always bail immediately.
  template loopBodyBails(startIdx: int): bool =
    block:
      var k = startIdx
      while k < n and ops[k].kind notin {skBrFalse, skRangeNext, skJump,
                                         skRet, skRegionEnd, skLoopEnter}:
        inc k
      k < n and ops[k].kind in {skBrFalse, skRangeNext} and
        k + 1 < n and not canFinish[k + 1]
  if loopEntry and loopBodyBails(entryOp): return
  for i, op in ops:
    if op.kind == skLoopEnter and loopBodyBails(i + 1):
      return
  for i in 0 ..< n:
    if not canFinish[i]:
      ops[i] = Op(kind: skBail, blockId: ops[i].blockId, ip: ops[i].ip)

proc decode(proto: FunctionProto, allowOptional = false): Decoded =
  if proto.chunk == nil: reject "no bytecode"
  if proto.interpretOnly:
    # Compiled code calls only what is compiled with it, so this keeps a caller
    # interpreted too.
    reject "calls " & (if proto.name.len > 0: "`" & proto.name & "`"
                       else: "a function") & ", which is marked ^!jit"
  if proto.isGenerator or proto.isSyntaxFn or proto.isMacroBody:
    reject "not an ordinary function"
  if proto.typeParams.len != 0: reject "generic"
  if proto.restParam.len != 0 or proto.namedParams.len != 0 or
      proto.namedRest.len != 0 or
      (not allowOptional and proto.requiredPositional != proto.params.len):
    reject "optional, rest or named parameters"
  if proto.params.len > MaxParams: reject "too many parameters"
  if proto.localNames.len > MaxSlots: reject "too many locals"
  if proto.frameNeedsImplValidation: reject "declares implementations"
  if proto.positionalSlots.len != proto.params.len: reject "parameter layout"
  var d = Decoder(proto: proto, done: Decoded(slots: proto.localNames.len))
  d.decodeBlock(proto.chunk, @[0], @[proto.chunk], @[])
  for (op, blockId, target) in d.fixes:
    if target < 0 or target >= d.at[blockId].len:
      reject "a jump out of the function"
    d.done.ops[op].a = d.at[blockId][target]
  collapseMustBail(d.done.ops)
  for op in d.done.ops:
    if op.kind in {skLoad, skDefine, skRedefine, skSet} and
        (op.a < 0 or op.a >= d.done.slots):
      reject "a slot out of range"
  d.done.at = d.at[0]
  d.done

proc decodeRegion(chunk: Chunk, first, stop: int, whole: FunctionProto,
                  peek: JitResolver,
                  variables: var seq[JitVariable],
                  loopExit = false): Decoded =
  var d = Decoder(region: true, whole: whole != nil, peek: peek)
  var enclosing: seq[LoopTarget]
  if loopExit:
    if first <= 0 or chunk.instructions[first - 1].op != opLoopEnter:
      reject "not an inline loop"
    enclosing.add (0, 0, stop, chunk.instructions[first - 1].depth)
    d.loops = 1
  d.decodeBlock(chunk, @[0], @[chunk], enclosing, first, stop)
  if loopExit:
    d.done.ops.add Op(kind: skConst, value: NIL, ip: int32(first))
  elif stop < chunk.instructions.len and chunk.instructions[stop].op == opPop or
      whole != nil and whole.returnType.kind == vkSymbol and
        whole.returnType.symVal == "Nil":
    # A statement, or a `: Nil` function: nothing sees its value, which may differ from path to path.
    d.done.ops.add Op(kind: skPop, ip: int32(first))
    d.done.ops.add Op(kind: skConst, value: NIL, ip: int32(first))
  d.done.ops.add Op(kind: skRegionEnd, ip: int32(first))
  for (op, blockId, target) in d.fixes:
    if target < 0 or target >= d.at[blockId].len or
        (blockId == 0 and (target < first or target > stop)):
      reject "leaves the body"
    d.done.ops[op].a = d.at[blockId][target]
  collapseMustBail(d.done.ops)
  for op in d.done.ops:
    if op.kind in {skDefine, skRedefine, skSet, skRangeNext}:
      for known in d.variables.mitems:
        if known.home == (if op.kind == skRangeNext: op.b else: op.a):
          known.written = true
  for known in d.variables.mitems:
    # A loop's counter, or a variable of a loop's body, that the region makes
    # before anything else: what an earlier run left there is not an input.
    if not known.name.isCompilerName: continue
    for op in d.done.ops:
      if op.kind == skRangeNext and op.b == known.home or
          op.kind == skRedefine and op.a == known.home:
        known.fresh = true
        known.kind = jkNone
        break
      if op.kind in {skLoad, skDefine, skSet} and op.a == known.home: break
  variables = d.variables
  d.done

proc wantsEagerCompile(chunk: Chunk, inBlock: bool): bool =
  if chunk == nil: return false
  for inst in chunk.instructions:
    case inst.op
    of opLoopEnter:
      if inBlock: return true
    of opBlockScope:
      if chunk.subchunks[inst.intArg].wantsEagerCompile(true): return true
    else: discard
  false

proc wantsEagerCompile*(proto: FunctionProto): bool =
  ## Whether to compile at the first call. A running loop can be taken over
  ## only when it is the function's own, not one inside a lexical block with a
  ## scope of its own; a function with such a loop has to be ready before it.
  proto.chunk.wantsEagerCompile(false)

# --- Inference ---------------------------------------------------------------

proc constructible*(typ: Value): bool =
  ## Whether `(T ^x ...)` only checks and stores its fields.
  typ.kind == vkType and not typ.isEnumType and not typ.isTypeAlias and
    not typ.typeContractPending and not typ.typeIsTransient and
    typ.typeNativeCtor.kind == vkNil and not typ.isNativeWrapperType and
    typ.borrowedTypeBodyFields.len == 0

proc fieldCount(b: Builder, kind: StackKind): int =
  ## How many registers a value of `kind` takes.
  case kind.kind
  of newKinds:
    result = ord(kind.kind == jkNewOrNil)
    for field in b.shapes[kind.shape].fields: result += b.fieldCount(field)
  of jkNil: discard
  else: result = 1

proc classesOf(b: Builder, kind: StackKind): seq[RegClass] =
  ## Their classes, in order. A nil needs none within an instance.
  if kind.kind in newKinds:
    if kind.kind == jkNewOrNil: result.add rcInt
    for field in b.shapes[kind.shape].fields:
      if field.kind != jkNil: result.add b.classesOf(field)
  else: result.add classOf(kind.kind)

proc depthOf(b: Builder, kind: StackKind): int =
  if kind.kind in newKinds:
    for field in b.shapes[kind.shape].fields:
      result = max(result, b.depthOf(field))
    inc result

proc plain(kind: StackKind): StackKind =
  ## Without the constant it may be: what a variable or a field remembers.
  result = kind
  result.origin = 0
  if kind.kind notin heapKinds + bufferKinds + {jkNodeOrNil}: result.sample = 0

proc shapeFor(b: var Builder, wanted: Shape): int =
  ## The index of `wanted`; -1 when it is more than registers should hold.
  for i, known in b.shapes.mpairs:
    if known.typ.bits != wanted.typ.bits or known.copied != wanted.copied or
        known.keys.len != wanted.keys.len:
      continue
    var same = true
    for at in 0 ..< known.keys.len:
      if known.keys[at].bits != wanted.keys[at].bits or
          known.fields[at].kind != wanted.fields[at].kind or
          known.fields[at].shape != wanted.fields[at].shape:
        same = false
        break
    if not same: continue
    for at in 0 ..< known.fields.len:
      if known.fields[at].sample == 0 and wanted.fields[at].sample != 0:
        known.fields[at].sample = wanted.fields[at].sample
        b.changed = true
    return i
  b.shapes.add wanted
  let made = StackKind(kind: jkNew, shape: b.shapes.high)
  if b.depthOf(made) > MaxShapeDepth or b.fieldCount(made) > MaxShapeFields:
    b.shapes.setLen b.shapes.len - 1
    return -1
  made.shape

proc join(b: var Builder, a: var StackKind, x: StackKind): bool

proc joinShapes(b: var Builder, x, y: int): int =
  ## The shape both can be turned into, or -1.
  if x == y: return x
  if x < 0 or y < 0: return -1
  var made = b.shapes[x]
  let other = b.shapes[y]
  if made.typ.bits != other.typ.bits or made.keys.len != other.keys.len:
    return -1
  made.copied = made.copied or other.copied
  for i in 0 ..< made.keys.len:
    if made.keys[i].bits != other.keys[i].bits: return -1
    discard b.join(made.fields[i], other.fields[i])
    if made.fields[i].kind == jkMixed: return -1
  b.shapeFor(made)

proc copyShape(b: var Builder, sample: uint64, like: int): int =
  ## The shape of a copy of an instance like `sample`, to meet the shape
  ## `like`; -1 when copies would not always have the same fields.
  if sample == 0: return -1
  let held = ownedValueFromBits(sample)
  let wanted = b.shapes[like]
  if held.head.bits != wanted.typ.bits or held.nodeConstructing: return -1
  template declared: untyped = wanted.typ.borrowedTypeFields
  if declared.len != wanted.keys.len or held.props.len != wanted.keys.len:
    return -1
  for field in declared:
    if field.optional: return -1
  var made = Shape(typ: wanted.typ, keys: wanted.keys, copied: true)
  for key in wanted.keys:
    if held.props.findKeyBits(key.bits) < 0: return -1
    let value = ownedValueFromBits(held.props.valueBitsByKeyBits(key.bits, 0))
    let kind = kindOf(value)
    if kind == jkMixed: return -1
    made.fields.add StackKind(kind: kind,
      sample: (if kind in heapKinds + bufferKinds: value.bits else: 0))
  b.shapeFor(made)

proc join(b: var Builder, a: var StackKind, x: StackKind): bool =
  ## Make `a` a kind that both can be turned into. Whether it changed.
  if x.kind == jkNone or a.kind == jkMixed: return false
  if a.kind == jkNone:
    a = x.plain
    return true
  const family = instanceKinds + {jkNil}
  if a.kind == x.kind and a.shape == x.shape:
    if a.kind == jkFunc and a.proto != x.proto:
      a = StackKind(kind: jkMixed)
      return true
    if a.sample == 0 and x.plain.sample != 0:
      a.sample = x.sample
      return true
    return false
  if a.kind in family and x.kind in family:
    let orNil = a.kind in {jkNil, jkNodeOrNil, jkNewOrNil} or
      x.kind in {jkNil, jkNodeOrNil, jkNewOrNil}
    let sample = if a.sample != 0: a.sample else: x.sample
    var made: StackKind
    if a.kind notin newKinds and x.kind notin newKinds:
      made = StackKind(kind: (if orNil: jkNodeOrNil else: jkNode), sample: sample)
    else:
      var shape = -1
      if a.kind in newKinds and x.kind in newKinds:
        shape = b.joinShapes(a.shape, x.shape)
      else:
        let known = if a.kind in newKinds: a else: x
        let other = if a.kind in newKinds: x else: a
        shape = if other.kind == jkNil: known.shape
                else: b.joinShapes(known.shape,
                                   b.copyShape(other.sample, known.shape))
      if shape >= 0:
        made = StackKind(kind: (if orNil: jkNewOrNil else: jkNew), shape: shape)
    if made.kind != jkNone:
      result = made.kind != a.kind or made.shape != a.shape or
        made.sample != a.sample
      a = made
      return
  a = StackKind(kind: jkMixed)
  true

proc notNil(kind: StackKind): StackKind =
  ## What is left of `kind` when it is not nil.
  result = kind
  case kind.kind
  of jkNodeOrNil: result.kind = jkNode
  of jkNewOrNil: result.kind = jkNew
  else: discard

proc headOf(b: Builder, kind: StackKind): Value =
  ## The type of an instance like `kind`'s sample, a Buffer's element type, or nil.
  case kind.kind
  of newKinds: b.shapes[kind.shape].typ
  of jkNode, jkNodeOrNil:
    if kind.sample == 0: NIL
    else: ownedValueFromBits(kind.sample).head
  of bufferKinds:
    if kind.sample == 0: NIL
    else: ownedValueFromBits(kind.sample).bufferElemType
  else: NIL

proc fits(b: Builder, annotation: Value, up: int, owner: Value,
          kind: StackKind): bool =
  ## Whether `kind` passes the annotation. For a jkNode this holds of instances
  ## of its sample's type: `checkHead` makes sure of that.
  if kind.kind == jkNone: return true
  let head = b.headOf(kind)
  if kind.kind in instanceKinds and
      (head.kind != vkType or head.typeIsTransient): return false
  b.fitsType(annotation, up, owner, kind.kind, head)

type Truth = enum
  tkUnknown, tkTested, tkFalse, tkTrue

proc truthOf(kind: JitKind): Truth =
  case kind
  of jkNone: tkUnknown
  of jkBool, jkNodeOrNil, jkNewOrNil: tkTested
  of jkNil: tkFalse
  of jkInt, jkFloat, jkSym, jkChar, jkFunc, jkType, jkNew, jkList, jkMap, jkNode,
     jkStr, bufferKinds: tkTrue
  else:
    reject("a test of a value of more than one kind", false)

proc isComparison(kind: NativeFastKind): bool =
  kind in {nfkLt, nfkGt, nfkLe, nfkGe, nfkEq, nfkNe}

proc binaryKind(op: NativeFastKind, a, b: JitKind): JitKind =
  if jkMixed in {a, b}: reject("arithmetic on a value of more than one kind", false)
  if ({a, b} * opaqueKinds) != {}: reject("an operator on a function", false)
  if op in {nfkEq, nfkNe}:
    if a == b and a in heapKinds + bufferKinds or
        a in instanceKinds and b in instanceKinds:
      reject("compares two of " & inWords(a), false)
    return jkBool
  if jkNone in {a, b}: return (if op.isComparison: jkBool else: jkNone)
  for kind in [a, b]:
    if kind notin {jkInt, jkFloat}:
      reject((if op.isComparison: "orders " else: "arithmetic on ") &
             inWords(kind), false)
  if op.isComparison: return jkBool
  if op == nfkRem and jkFloat in {a, b}: reject("a Float remainder", false)
  if op notin {nfkAdd, nfkSub, nfkMul, nfkDiv, nfkRem}:
    reject "an operator the JIT does not know"
  if jkFloat in {a, b}: jkFloat else: jkInt

proc protoIndex(b: var Builder, proto: FunctionProto, up: int,
                allowOptional = false): int =
  for i, known in b.protos:
    if cast[pointer](known) == cast[pointer](proto) and b.ups[i] == up:
      return i
  b.protos.add proto
  b.ups.add up
  b.decoded.add decode(proto, allowOptional = allowOptional)
  b.protos.high

proc sameKinds(a, b: openArray[StackKind]): bool =
  if a.len != b.len: return false
  for i in 0 ..< a.len:
    if a[i].kind != b[i].kind or a[i].shape != b[i].shape: return false
    if a[i].kind == jkFunc and a[i].proto != b[i].proto: return false
  true

proc instanceFor(b: var Builder, proto: int, params: seq[StackKind],
                 start = JitStart(), entry = false): int =
  for i in 0 ..< b.instances.len:
    if start.slots.len == 0 and not b.instances[i].takesOver and
        not b.instances[i].isRegion and
        b.instances[i].proto == proto and
        b.instances[i].params.sameKinds(params):
      return i
  if b.instances.len >= MaxInstances: reject "too many functions in one unit"
  let source = b.protos[proto]
  var made = Instance(proto: proto, params: params, ops: b.decoded[proto].ops)
  made.states = newSeq[State](made.ops.len + 1)
  made.isTarget = newSeq[bool](made.ops.len + 1)
  made.slotKinds = newSeq[StackKind](b.decoded[proto].slots)
  made.declared = newSeq[JitKind](b.decoded[proto].slots)
  made.declaredTypes = newSeq[Value](b.decoded[proto].slots)
  var loops = 0
  for op in made.ops:
    if op.kind in {skJump, skBrFalse, skAnd, skOr, skLoopExit, skRangeNext,
                   skPresent, skBrNotKind, skBrNotListLen}:
      made.isTarget[op.a] = true
    if op.kind in {skLoopEnter, skLoopExit}:
      loops = max(loops, op.b + 1)
  made.loopDepth = newSeq[int](loops)
  var defined = 0'u64
  for i, slot in source.positionalSlots:
    if slot < 0 or slot >= source.localNames.len: reject "parameter layout"
    let annotation =
      if source.hasParamTypes and i < source.paramTypes.len:
        annotationKind(source.paramTypes[i])
      else: jkNone
    if annotation == jkMixed:
      # `callKind` has checked what a compiled call passes.
      if entry: made.unchecked = true
      made.declaredTypes[slot] = source.paramTypes[i]
    made.declared[slot] = annotation
    if start.slots.len > 0: continue
    if annotation notin {jkNone, jkMixed} and params[i].kind != annotation:
      reject("an argument that does not match its annotation", false)
    made.slotKinds[slot] = params[i].plain
    made.escapedSlots = made.escapedSlots or (1'u64 shl slot)
    defined = defined or (1'u64 shl slot)
  if start.slots.len > 0:
    made.takesOver = true
    made.start = b.decoded[proto].at[start.ip]
    made.isTarget[made.start] = true
    for slot, given in params:
      let kind = given.kind
      made.slotKinds[slot] = given.plain
      made.escapedSlots = made.escapedSlots or (1'u64 shl slot)
      if kind != jkNone: defined = defined or (1'u64 shl slot)
    var stack: seq[StackKind]
    for i, r in start.ranges:
      if r.overList:
        stack.add StackKind(kind: jkList, sample: start.rangeSamples[i])
      else:
        stack.add StackKind(kind: jkRange, range: r)
      stack.add StackKind(kind: jkInt)
    # Each loop around the header was entered above the ranges outside it.
    var held = 0
    for loop in b.decoded[proto].loops:
      if start.ip >= loop.first and start.ip < loop.stop:
        if loop.overRange: held += 2
        made.loopDepth[loop.id] = held
    if held != stack.len: reject("operands under a running loop", false)
    made.states[made.start].stack = stack
    # The declarations before the loop have run and still bind their locals.
    for op in made.ops:
      if op.kind == skDeclare:
        let wanted = annotationKind(op.value)
        if wanted == jkMixed: made.declaredTypes[op.a] = op.value
        if wanted != jkNone: made.declared[op.a] = wanted
  made.states[made.start].reached = true
  made.states[made.start].surely = defined
  made.states[made.start].maybe = defined
  collapsePartialBail(made.ops, made.start)
  if source.hasReturnType:
    # `: Nil` discards the body's value.
    made.retDeclared =
      if source.returnType.kind == vkSymbol and source.returnType.symVal == "Nil":
        jkNil
      else: annotationKind(source.returnType)
    if made.retDeclared == jkMixed:
      if source.returnBoundaryRedundant: made.retDeclared = jkNone
      else: made.retType = source.returnType
    else: made.ret.kind = made.retDeclared
  b.instances.add made
  b.changed = true
  b.instances.high

proc addRegion(b: var Builder, decoded: Decoded, loopExit = false) =
  ## The region's own instance: its variables are the slots, on entry holding
  ## what they hold now.
  b.protos.add FunctionProto(name: "$jit")
  b.ups.add 0
  b.decoded.add decoded
  var made = Instance(isRegion: true, ops: decoded.ops)
  made.states = newSeq[State](made.ops.len + 1)
  made.isTarget = newSeq[bool](made.ops.len + 1)
  made.slotKinds = newSeq[StackKind](decoded.slots)
  made.declared = newSeq[JitKind](decoded.slots)
  made.declaredTypes = newSeq[Value](decoded.slots)
  var loops = 0
  for op in made.ops:
    if op.kind in {skJump, skBrFalse, skAnd, skOr, skLoopExit, skRangeNext,
                   skPresent, skBrNotKind, skBrNotListLen}:
      made.isTarget[op.a] = true
    if op.kind in {skLoopEnter, skLoopExit}:
      loops = max(loops, op.b + 1)
  made.loopDepth = newSeq[int](loops)
  collapsePartialBail(made.ops, 0, loopEntry = loopExit)
  var defined = 0'u64
  for known in b.variables:
    made.slotKinds[known.home] = StackKind(kind: known.kind, sample: known.sample)
    if known.declared == jkMixed and known.written:
      reject "assigns " & spoken(known.name) & ", whose type the JIT does not know"
    if known.declared != jkMixed: made.declared[known.home] = known.declared
    if known.kind != jkNone: defined = defined or (1'u64 shl known.home)
  made.states[0] = State(reached: true, surely: defined, maybe: defined)
  b.instances.add made

proc outerRef(b: var Builder, depth, slot: int, name: string): JitRef =
  for dep in b.deps:
    if dep.chunk == nil and dep.depth == depth and dep.slot == slot:
      return dep.refers
  result = b.resolve(depth, slot)
  if result.kind == jrkNone:
    reject("uses " & spoken(name) &
      (if result.found: ", which is " & inWords(result.value)
       else: ", which is not defined yet"), false)
  b.deps.add JitDep(depth: depth, slot: slot, refers: result)

proc needBuiltin(b: var Builder, chunk: Chunk, site: int, name: string,
                 up: int) =
  ## Every use in a module reads the same binding, so one check stands for all.
  let where = up div ForeignScope * ForeignScope
  for dep in b.deps:
    if dep.chunk != nil and dep.name == name and dep.depth == where: return
  if not b.isBuiltin(chunk, site, name, where):
    reject((if name.len == 0: "$range"
            elif name[0] == '$': name
            else: "`" & name & "`") &
           " is not the builtin")
  b.deps.add JitDep(chunk: chunk, depth: where, slot: site, name: name)

proc outerKind(b: var Builder, op: Op, up: int): StackKind =
  ## What `op` reads, in a function defined `up` scopes above the unit's.
  let found = b.outerRef(up + op.a, op.b, op.why)
  if found.kind == jrkFunction:
    StackKind(kind: jkFunc, proto: b.protoIndex(found.proto, found.up))
  elif mathFnOf(found.value) != jkNone: StackKind(kind: mathFnOf(found.value))
  elif found.value.kind == vkType: StackKind(kind: jkType, sample: found.value.bits)
  else:
    let kind = kindOf(found.value)
    # A guard holds the slot to this very value, so scalars stay constants here.
    StackKind(kind: kind, sample: (
      if kind in heapKinds + bufferKinds + {jkStr, jkInt, jkSym, jkChar}: found.value.bits
      else: 0))

proc callKind(b: var Builder, proto: int, args: openArray[StackKind]): StackKind =
  let source = b.protos[proto]
  if source.requiredPositional != source.params.len:
    reject("calls a function with optional parameters", false)
  if args.len != source.params.len:
    reject("a call with the wrong number of arguments", false)
  var kinds: seq[StackKind]
  var ints, floats = 0
  for i, arg in args:
    if arg.kind == jkNone: return StackKind()     # not inferred yet
    if arg.kind in opaqueKinds + {jkMixed}:
      reject("passes a value the JIT does not hold, or one of several kinds", false)
    if source.hasParamTypes and i < source.paramTypes.len and
        annotationKind(source.paramTypes[i]) == jkMixed and
        not b.fits(source.paramTypes[i], b.ups[proto], NIL, arg):
      reject("calls a function with a parameter type the JIT cannot check", false)
    # A callee is compiled once for these kinds, whatever the constants.
    kinds.add arg.plain
    for class in b.classesOf(arg):
      if class == rcFloat: inc floats else: inc ints
  if ints > MaxClassArgs or floats > MaxClassArgs:
    reject("passes more than registers hold", false)
  let callee = b.instanceFor(proto, kinds)
  if b.instances[callee].unchecked:
    reject "calls a function with a parameter type the JIT cannot check"
  b.instances[callee].ret

proc sampleKind(b: var Builder, held: Value, what: string): StackKind =
  let kind = kindOf(held)
  if kind == jkMixed:
    reject("reads " & what & ", which is " & inWords(held), false)
  StackKind(kind: kind, sample: (if kind in heapKinds + bufferKinds: held.bits else: 0))

type Reading = object
  kind: StackKind            ## jkNone: the sample does not say
  absent: bool               ## a Map without the key: nil
  hint: int

proc asName(b: var Builder, key: StackKind): StackKind =
  ## A constant Str as the one a table has for that text: the names in a table
  ## are interned, so compiled code finds one by address, for as long as
  ## something holds it.
  result = key
  if key.kind != jkStr or key.sample == 0: return
  let text = ownedValueFromBits(key.sample)
  if text.isInternedStr: return
  let name = internStrValue(text)
  result.sample = name.bits
  for known in b.keys:
    if known.bits == name.bits: return
  b.keys.add name

proc readKind(b: var Builder, base: StackKind, key: StackKind): Reading =
  ## What reading `key`, which `asName` has seen, from a value like `base`'s
  ## sample gives.
  if base.kind == jkNil:
    # What a variable starts as, before a loop that sets it. If it is never
    # more than that, the read bails.
    return
  if base.kind in newKinds:
    if key.kind != jkStr or key.sample == 0:
      reject("reads an instance by something other than a constant name", false)
    template shape: untyped = b.shapes[base.shape]
    for i in 0 ..< shape.keys.len:
      if shape.keys[i].bits == key.sample:
        result.kind = shape.fields[i]
        result.hint = i
        return
    for field in shape.typ.borrowedTypeFields:
      if field.nameKey.bits == key.sample:     # one that was left out
        result.absent = true
        result.kind.kind = jkNil
        return
    reject("reads a field an instance does not have", false)
  if base.kind in bufferKinds:
    if key.kind != jkInt: reject("reads an item by something other than an Int", false)
    result.kind.kind = itemKind(base.kind)
    return
  b.reads = true
  if base.kind in heapKinds + {jkNodeOrNil} and base.sample == 0: return
  let held = ownedValueFromBits(base.sample)
  case base.kind
  of jkList:
    if key.kind != jkInt: reject("reads an item by something other than an Int", false)
    let count = held.listItems.len
    if count == 0: return
    var at = 0
    if key.sample != 0:
      at = int(ownedValueFromBits(key.sample).smallIntVal)
      if at < 0: at += count
      if at < 0 or at >= count: return
    result.kind = b.sampleKind(held.listItems[at], "an item")
  of jkMap, jkNode, jkNodeOrNil:
    if key.kind != jkStr or key.sample == 0:
      reject("reads " & inWords(base.kind) & " by something other than a constant name", false)
    let table = if base.kind == jkMap: held.mapEntries else: held.props
    result.hint = table.findKeyBits(key.sample)
    if result.hint < 0:
      if base.kind == jkMap:
        result.absent = true
        result.kind.kind = jkNil
      return
    result.kind = b.sampleKind(ownedValueFromBits(
      table.valueBitsByKeyBits(key.sample, 0)),
      "field `" & ownedValueFromBits(key.sample).strVal & "`")
  else:
    reject("reads a field or an item of " & inWords(base.kind), false)

proc keyKind(key: Value): StackKind =
  StackKind(kind: (if key.kind == vkString: jkStr else: jkInt), sample: key.bits)

proc noteReturn(b: var Builder, index: int, got: StackKind) =
  template fn: untyped = b.instances[index]
  let kind = got.kind
  if kind in opaqueKinds: reject("returns a function", false)
  if kind == jkMixed: reject("returns more than one kind", false)
  if fn.retDeclared == jkNil: return
  if fn.retDeclared == jkMixed and
      not b.fits(fn.retType, b.ups[fn.proto], NIL, got):
    reject("returns a value whose declared type the JIT cannot check", false)
  if b.join(fn.ret, got): b.changed = true
  if fn.ret.kind == jkMixed or
      fn.retDeclared notin {jkNone, jkMixed} and fn.ret.kind != fn.retDeclared:
    reject("returns more than one kind, or not its declared one", false)

proc handBack(b: var Builder, index: int, st: State) =
  ## At the end of the region: which variables go back to their scopes.
  template fn: untyped = b.instances[index]
  for known in b.variables.mitems:
    # A function's own variables end with it.
    if not known.written or b.whole and known.depth == 0: continue
    let bit = 1'u64 shl known.home
    if (st.surely and bit) == 0:
      # Set on some paths only. One that nothing can read is left alone.
      if (st.maybe and bit) != 0 and not known.name.isCompilerName:
        reject "defines " & spoken(known.name) & " on some paths only"
      known.output = jkNone
      continue
    if known.declares.kind != vkNil and (st.typed and bit) == 0:
      # The type would bind the variable even where that path was not taken.
      reject "declares the type of " & spoken(known.name) & " on some paths only"
    let kind = fn.slotKinds[known.home].kind
    if kind == jkMixed:
      reject(spoken(known.name) & " holds values of more than one kind", false)
    if kind in newKinds:
      reject("assigns an instance it makes to " & spoken(known.name), false)
    known.output = kind
    for dep in b.deps:
      if dep.chunk == nil and dep.depth == known.depth and dep.slot == known.slot:
        reject("assigns " & spoken(known.name) &
               ", which a function it calls uses", false)

proc inferOnce(b: var Builder, index: int) =
  template fn: untyped = b.instances[index]
  template flow(target: int, st: State) =
    block:
      if target >= fn.ops.len: reject "runs off its end"
      var changed = false
      if not fn.states[target].reached:
        fn.states[target] = st
        fn.states[target].reached = true
        changed = true
      else:
        template old: untyped = fn.states[target]
        if old.stack.len != st.stack.len: reject "an uneven operand stack"
        for i in 0 ..< st.stack.len:
          if old.stack[i].kind in opaqueKinds and
              old.stack[i] != st.stack[i] and
              old.stack[i].kind == st.stack[i].kind:
            old.stack[i].kind = jkMixed
            changed = true
          elif old.stack[i].kind == jkNone and st.stack[i].kind != jkNone:
            old.stack[i] = st.stack[i]
            changed = true
          elif old.stack[i].kind in opaqueKinds or
              st.stack[i].kind in opaqueKinds:
            if old.stack[i].kind != st.stack[i].kind and
                st.stack[i].kind != jkNone and old.stack[i].kind != jkMixed:
              old.stack[i] = StackKind(kind: jkMixed)
              changed = true
          else:
            # Any sample of a heap kind serves; a constant has to be the same.
            if b.join(old.stack[i], st.stack[i]): changed = true
            if old.stack[i].kind in {jkInt, jkStr, jkSym, jkChar} and
                old.stack[i].sample != 0 and
                old.stack[i].sample != st.stack[i].sample:
              old.stack[i].sample = 0
              changed = true
            if old.stack[i].origin != 0 and
                old.stack[i].origin != st.stack[i].origin:
              old.stack[i].origin = 0
              changed = true
        let surely = old.surely and st.surely
        let maybe = old.maybe or st.maybe
        let typed = old.typed and st.typed
        if surely != old.surely or maybe != old.maybe or typed != old.typed:
          old.typed = typed
          old.surely = surely
          old.maybe = maybe
          changed = true
      if changed: b.changed = true
  for i in 0 ..< fn.ops.len:
    if not fn.states[i].reached: continue
    var st = fn.states[i]
    if fn.ops[i].kind in {skLoadOuter, skCallOuter} and fn.ops[i].a < 0:
      let slot = b.slotNamed(b.ups[fn.proto], fn.ops[i].why)
      if slot < 0: reject "looks up `" & fn.ops[i].why & "` by name"
      fn.ops[i].a = 0
      fn.ops[i].b = slot
    let op = fn.ops[i]
    atChunk = cast[pointer](b.decoded[fn.proto].chunks[op.blockId])
    atIp = op.ip
    template pop(): StackKind =
      (if st.stack.len == 0: reject "an operand stack underflow"
       else: st.stack.pop)
    template top(): StackKind =
      (if st.stack.len == 0: reject "an operand stack underflow"
       else: st.stack[^1])
    template push(k: JitKind) = st.stack.add StackKind(kind: k)
    if st.stack.len > MaxStack: reject "a deep operand stack"
    let bit = if op.kind in {skLoad, skDefine, skRedefine, skSet}:
                1'u64 shl op.a
              else: 0'u64
    var falls = true
    template called(kind: StackKind) =
      if op.tail:
        # The frame is replaced: the callee's result is this one's.
        b.noteReturn(index, kind)
        falls = false
      else:
        st.stack.add kind
    template stores(slot: int, value: StackKind) =
      ## Assign to a slot, minding the type it was declared with.
      if fn.slotKinds[slot].kind == jkFunc:
        reject("assigns a callback variable", false)
      let declared = fn.declared[slot]
      if declared == jkMixed:
        if not b.fits(fn.declaredTypes[slot], b.ups[fn.proto], NIL, value):
          reject("a store whose declared type the JIT cannot check", false)
      elif declared != jkNone and value.kind notin {jkNone, declared}:
        reject("a store that does not match its declared type", false)
      var joined = fn.slotKinds[slot]
      if b.join(joined, value):
        b.changed = true
        fn.slotKinds[slot] = joined
    template markEscaped(k: StackKind) =
      if k.origin > 0:
        fn.escapedSlots = fn.escapedSlots or (1'u64 shl (k.origin - 1))
    case op.kind
    of skNop: discard
    of skReject: reject op.why
    of skBail: falls = false
    of skForget:
      for slot in op.a ..< op.a + op.b:
        st.surely = st.surely and not (1'u64 shl slot)
        st.maybe = st.maybe and not (1'u64 shl slot)
        st.typed = st.typed and not (1'u64 shl slot)
    of skLoopEnter: fn.loopDepth[op.b] = st.stack.len
    of skConst:
      let kind = kindOf(op.value)
      if kind == jkMixed: reject("uses " & inWords(op.value))
      if kind in heapKinds: reject("uses a constant that is " & inWords(kind))
      st.stack.add StackKind(kind: kind,
        sample: (if kind in {jkInt, jkStr, jkSym, jkChar}: op.value.bits else: 0))
    of skLoad:
      if (st.surely and bit) == 0: reject "a local that may be undefined"
      if fn.isRegion and fn.slotKinds[op.a].kind == jkMixed:
        for known in b.variables:
          if known.home == op.a and known.what.len > 0:
            reject("reads " & spoken(known.name) & ", which is " & known.what,
                   false)
        reject("reads a variable that holds values of more than one kind", false)
      var loaded = fn.slotKinds[op.a]
      loaded.origin = op.a + 1
      st.stack.add loaded
    of skDefine, skRedefine, skSet:
      if op.kind == skDefine and (st.maybe and bit) != 0:
        reject "a local that may be defined twice"
      if op.kind == skSet and (st.surely and bit) == 0:
        reject "a local that may be undefined"
      if st.stack.len == 0: reject "an operand stack underflow"
      if st.stack[^1].kind in opaqueKinds:
        reject("a variable that holds a function", false)
      if st.stack[^1].origin > 0 and st.stack[^1].origin - 1 != op.a:
        markEscaped(st.stack[^1])
        fn.escapedSlots = fn.escapedSlots or bit
      stores(op.a, st.stack[^1])
      st.surely = st.surely or bit
      st.maybe = st.maybe or bit
    of skPop: discard pop()
    of skBin:
      let right = pop()
      let left = pop()
      push binaryKind(op.bin, left.kind, right.kind)
    of skNot:
      discard truthOf(pop().kind)
      push jkBool
    of skJump:
      flow(op.a, st)
      falls = false
    of skBrFalse:
      let truth = truthOf(pop().kind)
      if truth in {tkTested, tkFalse}: flow(op.a, st)
      falls = truth in {tkTested, tkTrue}
    of skBrNotKind:
      let target = pop()
      let wanted = JitKind(op.b)
      if target.kind == jkNone: falls = false
      elif target.kind == jkMixed or target.kind in opaqueKinds:
        reject("matches a value the JIT does not hold", false)
      elif wanted == jkNone:
        discard                                # Any always matches
      elif wanted == jkNil:
        if target.kind == jkNil: discard
        elif target.kind in {jkNodeOrNil, jkNewOrNil}:
          flow(op.a, st)
        else:
          flow(op.a, st)
          falls = false
      elif target.kind == wanted:
        discard
      else:
        flow(op.a, st)
        falls = false
    of skBrNotListLen:
      let target = pop()
      if target.kind == jkNone: falls = false
      elif target.kind in instanceKinds:
        reject("matches a List pattern against an instance", false)
      elif target.kind == jkList:
        b.reads = true
        flow(op.a, st)
      elif target.kind == jkMixed or target.kind in opaqueKinds:
        reject("matches a value the JIT does not hold", false)
      else:
        flow(op.a, st)
        falls = false
    of skSetField:
      let val = pop()
      let rawKey = if op.a == 1: pop() else: keyKind(op.value)
      let target = pop()
      if target.kind == jkNone or val.kind == jkNone or rawKey.kind == jkNone:
        falls = false
      else:
        if rawKey.kind != jkStr or rawKey.sample == 0 or
            target.kind != jkNew or target.origin <= 0 or
            b.shapes[target.shape].copied:
          let escaped = target.origin <= 0 or
            (fn.escapedSlots and (1'u64 shl (target.origin - 1))) != 0
          reject("changes a field or an item", escaped)
        let key = b.asName(rawKey)
        let shape = b.shapes[target.shape]
        var fieldIdx = -1
        for kIdx, kVal in shape.keys:
          if kVal.bits == key.sample:
            fieldIdx = kIdx
            break
        if fieldIdx < 0:
          reject("changes a field an instance does not have", false)
        var typeField: TypeField
        var foundField = false
        for f in shape.typ.borrowedTypeFields:
          if f.nameKey.bits == key.sample:
            typeField = f
            foundField = true
            break
        if not foundField:
          reject("changes a field an instance does not have", false)
        if val.kind notin {jkInt, jkFloat, jkBool, jkNil, jkStr, jkSym, jkChar} or
            val.kind != shape.fields[fieldIdx].kind:
          reject("changes a field to another kind", false)
        if not b.fits(typeField.typeExpr, b.ups[fn.proto], shape.typ, val):
          reject("changes a field whose type the JIT cannot check", false)
        fn.mutatedSlots = fn.mutatedSlots or (1'u64 shl (target.origin - 1))
        st.stack.add val.plain
    of skAnd, skOr:
      let truth = truthOf(top().kind)
      let keeps = if op.kind == skAnd: tkFalse else: tkTrue
      if truth in {tkTested, keeps}: flow(op.a, st)
      falls = truth != tkUnknown and truth != keeps
      discard pop()
    of skRead, skSelect:
      var keys: seq[StackKind]
      if op.kind == skRead:
        for key in op.keys: keys.add b.asName(keyKind(key))
      else:
        if st.stack.len < op.argc: reject "an operand stack underflow"
        keys = st.stack[st.stack.len - op.argc .. ^1]
        st.stack.setLen st.stack.len - op.argc
      var current = pop()
      var pending = current.kind == jkNone
      for key in keys:
        if key.kind == jkNone: pending = true
        if key.kind notin {jkNone, jkInt, jkStr}:
          reject("reads by something other than a name or an Int", false)
      if pending: falls = false
      else:
        for key in keys:
          if current.kind in bufferKinds: reject("reads a Buffer through a path", false)
          current = b.readKind(current, b.asName(key)).kind
          if current.kind == jkNone: break
        # When the sample has nothing there the code bails: nothing follows.
        if current.kind == jkNone: falls = false
        else: st.stack.add current
    of skSend:
      let rawReceiver = pop()
      if rawReceiver.origin > 0:
        fn.escapedSlots = fn.escapedSlots or (1'u64 shl (rawReceiver.origin - 1))
      let receiver = rawReceiver.notNil
      case receiver.kind
      of jkNone: falls = false
      of jkNode, jkNew:
        if receiver.kind == jkNode: b.reads = true
        b.sends = true
        let head = b.headOf(receiver)
        if head.kind != vkType: reject("sends ." & op.why, false)
        let found = b.messages(head, op.why)
        if found.kind != jrkFunction:
          reject("sends ." & op.why & ", which the JIT cannot call", false)
        st.stack.add StackKind(kind: jkFunc,
                               proto: b.protoIndex(found.proto, found.up))
        st.stack.add receiver
      of jkList:
        # Messages of the built-in types never change.
        if op.why == "size": push jkSizeFn
        elif op.why == "get": push jkGetFn
        elif op.why == "empty?": push jkEmptyFn
        else: reject("sends ." & op.why & " to " & inWords(receiver.kind), false)
        st.stack.add receiver
      of jkMap:
        if op.why == "get": push jkGetFn
        elif op.why in ["size", "map_size"]: push jkMapLenFn
        elif op.why in ["empty?", "map_empty?"]: push jkEmptyFn
        else: reject("sends ." & op.why & " to " & inWords(receiver.kind), false)
        st.stack.add receiver
      of jkStr:
        if op.why == "byte_size": push jkStrLenFn
        elif op.why == "empty?": push jkEmptyFn
        elif op.why == "starts_with?": push jkStrStartsWithFn
        elif op.why == "ends_with?": push jkStrEndsWithFn
        else: reject("sends ." & op.why & " to " & inWords(receiver.kind), false)
        st.stack.add receiver
      of bufferKinds:
        if op.why == "len": push jkLenFn
        elif op.why == "get": push jkGetFn
        elif op.why == "set": push jkSetFn
        else: reject("sends ." & op.why & " to a Buffer", false)
        st.stack.add receiver
      else: reject("sends ." & op.why & " to " & inWords(receiver.kind), false)
    of skSizeFn:
      b.needBuiltin(op.chunk, op.a, "$size", b.ups[fn.proto])
      push jkSizeFn
    of skMathFn:
      b.needBuiltin(op.chunk, op.a, "$" & op.why, b.ups[fn.proto])
      push mathFn(op.why)
    of skForList:
      let over = top().kind
      if over == jkNone: falls = false
      elif over != jkList:
        reject("loops over " & inWords(over) & "; only a List or a plain " &
               "$range will do", false)
      else: push jkInt
    of skPresent:
      let kind = top().kind
      if kind == jkMixed or kind in opaqueKinds:
        reject("?? on a value of more than one kind", false)
      if kind notin {jkNone, jkNil}:
        var present = st
        present.stack[^1] = present.stack[^1].notNil
        flow(op.a, present)
      falls = kind in {jkNil, jkNodeOrNil, jkNewOrNil}
      discard pop()
    of skFold:
      b.needBuiltin(op.chunk, op.a, op.why, b.ups[fn.proto])
      var kind = jkInt
      for _ in 0 ..< op.argc:
        let one = pop().kind
        if one == jkNone:
          if kind != jkMixed: kind = jkNone
        elif one notin {jkInt, jkFloat}:
          reject("arithmetic on a value that is not a number", false)
        elif one == jkFloat and kind == jkInt: kind = jkFloat
      push kind
    of skRegionEnd:
      let given = pop()
      let kind = given.kind
      if kind in opaqueKinds: reject("its value is a function", false)
      if kind == jkMixed: reject("its value is of more than one kind", false)
      if b.join(fn.ret, given): b.changed = true
      # A function's body can end in several places.
      if fn.ret.kind == jkMixed: reject("its value is of more than one kind", false)
      b.handBack(index, st)
      falls = false
    of skLoadOuter: st.stack.add b.outerKind(op, b.ups[fn.proto])
    of skCallOuter, skCallSelf, skCallStack, skCallLocal:
      if st.stack.len < op.argc: reject "an operand stack underflow"
      let first = st.stack.len - op.argc
      let args = st.stack[first .. ^1]
      st.stack.setLen first
      let callee =
        case op.kind
        of skCallSelf:
          if fn.isRegion: StackKind(kind: jkFunc, proto: b.protoIndex(b.owner, 1))
          else: StackKind(kind: jkFunc, proto: fn.proto)
        of skCallOuter: b.outerKind(op, b.ups[fn.proto])
        of skCallLocal:
          if (st.surely and (1'u64 shl op.a)) == 0:
            reject "a local that may be undefined"
          fn.slotKinds[op.a]
        else: pop()
      if callee.kind == jkSizeFn:
        if args.len != 1: reject "calls $size with more than one argument"
        if args[0].kind notin {jkNone, jkList}:
          reject("takes the $size of something other than a List", false)
        b.reads = true
        push jkInt
        flow(i + 1, st)
        continue
      if callee.kind == jkSetFn:
        if args.len != 3: reject "sends .set with other than an index and a value"
        if args[1].kind == jkNone or args[2].kind == jkNone: continue
        if args[1].kind != jkInt:
          reject("sends .set with something other than an Int for an index", false)
        if args[2].kind != itemKind(args[0].kind):
          reject("writes a value to a Buffer whose items are of another kind", false)
        b.writes = true
        push args[2].kind
        flow(i + 1, st)
        continue
      if callee.kind == jkStrLenFn:
        if args.len != 1: reject "calls $str/byte_size with the wrong number of arguments"
        if args[0].kind == jkNone: continue
        if args[0].kind != jkStr:
          reject("takes the byte_size of " & inWords(args[0].kind), false)
        push jkInt
        flow(i + 1, st)
        continue
      if callee.kind == jkMapLenFn:
        if args.len != 1: reject "calls $map_size with the wrong number of arguments"
        if args[0].kind == jkNone: continue
        if args[0].kind != jkMap:
          reject("takes the map_size of " & inWords(args[0].kind), false)
        b.reads = true
        push jkInt
        flow(i + 1, st)
        continue
      if callee.kind == jkEmptyFn:
        if args.len != 1: reject "sends .empty? with an argument"
        if args[0].kind == jkNone: continue
        if args[0].kind notin {jkList, jkMap, jkStr}:
          reject("sends .empty? to " & inWords(args[0].kind), false)
        if args[0].kind in {jkList, jkMap}: b.reads = true
        push jkBool
        flow(i + 1, st)
        continue
      if callee.kind in {jkPresentFn, jkAbsentFn}:
        if args.len != 1: reject "calls a presence test with the wrong number of arguments"
        if args[0].kind == jkNone: continue
        if args[0].kind in opaqueKinds + {jkMixed}:
          reject("tests presence of a value the JIT does not hold", false)
        push jkBool
        flow(i + 1, st)
        continue
      if callee.kind == jkAssertFn:
        if args.len notin 1 .. 2: reject "calls $assert with the wrong number of arguments"
        if args[0].kind == jkNone: continue
        if args.len == 2:
          if args[1].kind == jkNone: continue
          if args[1].kind notin {jkStr, jkNil}:
            reject("calls $assert with a message that is not a Str or nil", false)
        if truthOf(args[0].kind) == tkFalse: continue
        push jkNil
        flow(i + 1, st)
        continue
      if callee.kind in {jkSqrtFn, jkFloorFn, jkCeilFn, jkTruncFn, jkAbsFn,
                         jkSignFn, jkToIntFn, jkToFloatFn}:
        if args.len != 1: reject "calls a function of a number with more than one"
        case args[0].kind
        of jkNone: continue
        of jkInt, jkFloat:
          push (case callee.kind
                of jkSqrtFn, jkToFloatFn: jkFloat
                of jkToIntFn: jkInt
                else: args[0].kind)
        else: reject("arithmetic on " & inWords(args[0].kind), false)
        flow(i + 1, st)
        continue
      if callee.kind in {jkMinFn, jkMaxFn}:
        if args.len != 2: reject "calls $math/min or $math/max with other than two arguments"
        if args[0].kind == jkNone or args[1].kind == jkNone: continue
        if args[0].kind notin {jkInt, jkFloat} or args[1].kind notin {jkInt, jkFloat}:
          reject("arithmetic on a value that is not a number", false)
        push (if jkFloat in {args[0].kind, args[1].kind}: jkFloat else: jkInt)
        flow(i + 1, st)
        continue
      if callee.kind == jkClampFn:
        if args.len != 3: reject "calls $math/clamp with other than three arguments"
        if args[0].kind == jkNone or args[1].kind == jkNone or args[2].kind == jkNone:
          continue
        if args[0].kind == jkInt and args[1].kind == jkInt and args[2].kind == jkInt:
          push jkInt
        elif args[0].kind == jkFloat and args[1].kind == jkFloat and args[2].kind == jkFloat:
          push jkFloat
        else:
          reject("calls $math/clamp with mixed or non-numeric kinds", false)
        flow(i + 1, st)
        continue
      if callee.kind in {jkStrStartsWithFn, jkStrEndsWithFn}:
        if args.len != 2: reject "calls a Str prefix/suffix test with other than two arguments"
        if args[0].kind == jkNone or args[1].kind == jkNone: continue
        if args[0].kind != jkStr or args[1].kind != jkStr:
          reject("calls a Str predicate on a non-Str", false)
        push jkBool
        flow(i + 1, st)
        continue
      if callee.kind in {jkBitNotFn, jkBitPopcountFn, jkBitClzFn, jkBitCtzFn}:
        if args.len != 1: reject "calls a unary bit operation with other than one argument"
        if args[0].kind == jkNone: continue
        if args[0].kind != jkInt:
          reject("bitwise operation on " & inWords(args[0].kind), false)
        push jkInt
        flow(i + 1, st)
        continue
      if callee.kind in {jkBitAndFn, jkBitOrFn, jkBitXorFn}:
        var pending = false
        for arg in args:
          if arg.kind == jkNone: pending = true
          elif arg.kind != jkInt:
            reject("bitwise operation on " & inWords(arg.kind), false)
        if pending: continue
        push jkInt
        flow(i + 1, st)
        continue
      if callee.kind in {jkBitShlFn, jkBitShrFn, jkBitSarFn, jkBitRotlFn,
                         jkBitRotrFn, jkBitTestFn, jkBitSetFn, jkBitClearFn}:
        if args.len != 2: reject "calls a bit operation with other than two arguments"
        if args[0].kind == jkNone or args[1].kind == jkNone: continue
        if args[0].kind != jkInt or args[1].kind != jkInt:
          reject("bitwise operation on a non-Int", false)
        push (if callee.kind == jkBitTestFn: jkBool else: jkInt)
        flow(i + 1, st)
        continue
      if callee.kind == jkLenFn:
        if args.len != 1: reject "sends .len with an argument"
        push jkInt
        flow(i + 1, st)
        continue
      if callee.kind == jkGetFn:
        if args.len != 2: reject "sends .get with a default"
        if args[1].kind == jkNone: continue
        if args[1].kind notin {jkInt, jkStr}:
          reject("sends .get with something other than a name or an Int", false)
        let found = b.readKind(args[0], b.asName(args[1])).kind
        if found.kind != jkNone:
          st.stack.add found
          flow(i + 1, st)
        continue
      if callee.kind == jkRangeFn:
        reject "has a `for` loop whose body returns, or does something else that " &
          "needs the interpreter's form of the loop"
      if callee.kind != jkFunc:
        reject("a call to something that is not a known function", false)
      for arg in args:
        if arg.origin > 0:
          fn.escapedSlots = fn.escapedSlots or (1'u64 shl (arg.origin - 1))
      let kind = b.callKind(callee.proto, args)
      called kind
    of skMake:
      let count = op.names.len
      if st.stack.len <= count: reject "an operand stack underflow"
      let given = st.stack[^count .. ^1]
      st.stack.setLen st.stack.len - count
      for val in given:
        if val.origin > 0:
          fn.escapedSlots = fn.escapedSlots or (1'u64 shl (val.origin - 1))
      let callee = pop()
      if callee.kind != jkType: reject("a call with named arguments", false)
      let typ = ownedValueFromBits(callee.sample)
      if not constructible(typ): reject "makes an instance of a type that does more"
      var made = Shape(typ: typ)
      var pending = false
      var used = 0
      for field in typ.borrowedTypeFields:
        # In the order the type has them, as an instance does.
        let at = op.names.find(field.name)
        if at < 0:
          if not field.optional: reject "makes an instance without a field it needs"
          continue
        inc used
        if given[at].kind == jkNone:
          pending = true
          continue
        if given[at].kind in opaqueKinds + {jkMixed}:
          reject("a field that holds a function, or one of several kinds", false)
        if not b.fits(field.typeExpr, b.ups[fn.proto], typ, given[at]):
          reject("a field `" & field.name & "` whose type the JIT cannot check",
                 false)
        made.keys.add field.nameKey
        made.fields.add given[at].plain
      if used != count: reject "makes an instance with a field its type has not"
      if pending: falls = false
      else:
        let shape = b.shapeFor(made)
        if shape < 0: reject("makes an instance of too many fields", false)
        st.stack.add StackKind(kind: jkNew, shape: shape)
    of skRangeFn:
      b.needBuiltin(op.chunk, op.a, "", b.ups[fn.proto])
      push jkRangeFn
    of skCallRange:
      if op.argc == 3: discard pop()
      let stop = pop().kind
      let first = pop().kind
      if pop().kind != jkRangeFn: reject "a for loop over a collection"
      if first notin {jkNone, jkInt} or stop notin {jkNone, jkInt}:
        reject("a range that is not of Ints", false)
      st.stack.add StackKind(kind: jkRange, range: JitRange(step: op.step))
      push jkInt
    of skRangeNext:
      if st.stack.len < 2 or st.stack[^2].kind notin {jkRange, jkList} or
          st.stack[^1].kind != jkInt:
        reject "a for loop over a collection"
      flow(op.a, st)
      var item = StackKind(kind: jkInt)
      if st.stack[^2].kind == jkList:
        item = b.readKind(st.stack[^2], item).kind
        # An empty List: the code bails at a first item, whatever it is.
        if item.kind == jkNone: continue
      stores(op.b, item)
      st.stack[^1].sample = 0
      st.surely = st.surely or (1'u64 shl op.b)
      st.maybe = st.maybe or (1'u64 shl op.b)
    of skRet:
      b.noteReturn(index, pop())
      falls = false
    of skCheck:
      let wanted = annotationKind(op.value)
      if st.stack.len == 0: reject "an operand stack underflow"
      if wanted == jkMixed:
        if not b.fits(op.value, b.ups[fn.proto], NIL, st.stack[^1]):
          reject("a value whose declared type the JIT cannot check", false)
      elif wanted != jkNone and st.stack[^1].kind notin {jkNone, wanted}:
        reject("a value that does not match its declared type", false)
    of skDeclare:
      st.typed = st.typed or (1'u64 shl op.a)
      let wanted = annotationKind(op.value)
      if wanted == jkMixed: fn.declaredTypes[op.a] = op.value
      if wanted != jkNone:
        if wanted != jkMixed and fn.slotKinds[op.a].kind notin {jkNone, wanted}:
          reject("a value that does not match its declared type", false)
        if fn.declared[op.a] != wanted:
          fn.declared[op.a] = wanted
          b.changed = true
    of skLoopExit:
      st.stack.setLen min(st.stack.len, fn.loopDepth[op.b])
      flow(op.a, st)
      falls = false
    if falls: flow(i + 1, st)

# --- Translation -------------------------------------------------------------

type
  Operand = object
    ## An entry of the operand stack while translating. A constant or a local
    ## stays symbolic until something needs it in a register.
    kind: JitKind
    proto: int
    range: JitRange          ## for jkRange, whose `opnd` is the stop
    opnd: Opnd
    shape: int               ## for `newKinds`, whose registers are `parts`
    origin: int              ## slot + 1 when loaded directly from a local, else 0
    parts: seq[Opnd]

  Translator = object
    ir: IrFunction
    stack: seq[Operand]
    locals: seq[seq[VReg]]                  ## by slot; more than one for an
                                            ## instance held as its fields
    temps: array[RegClass, seq[VReg]]       ## by operand depth
    partTemps: Table[(int, int, RegClass), VReg]  ## by depth and place in it
    labels: seq[int32]                      ## op index -> label
    floats: seq[tuple[bits: uint64, reg: VReg]]

proc newReg(t: var Translator, class: RegClass): VReg =
  t.ir.classes.add class
  VReg(t.ir.classes.high)

proc temp(t: var Translator, depth: int, class: RegClass): VReg =
  ## The register an operand at `depth` has wherever two paths meet.
  while t.temps[class].len <= depth: t.temps[class].add -1
  if t.temps[class][depth] < 0: t.temps[class][depth] = t.newReg(class)
  t.temps[class][depth]

proc emit(t: var Translator, inst: IrInst) = t.ir.code.add inst

proc partTemp(t: var Translator, depth, index: int, class: RegClass): VReg =
  let key = (depth, index, class)
  if key notin t.partTemps: t.partTemps[key] = t.newReg(class)
  t.partTemps[key]

proc moveAll(t: var Translator, into: openArray[VReg], given: openArray[Opnd]) =
  ## Several moves as if at once.
  var held = @given
  for i in 0 ..< held.len:
    if held[i].kind != okReg or held[i].reg == into[i]: continue
    for j in 0 ..< i:
      if into[j] == held[i].reg:          # written before it is read
        let kept = t.newReg(t.ir.classes[held[i].reg])
        t.emit IrInst(op: irMov, dst: kept, a: held[i])
        held[i] = reg(kept)
        break
  for i in 0 ..< held.len:
    if held[i].kind == okReg and held[i].reg == into[i]: continue
    t.emit IrInst(op: irMov, dst: into[i], a: held[i])

proc settle(t: var Translator, at: int) =
  ## Put the operand at stack position `at` in its own registers.
  let entry = t.stack[at]
  if entry.kind in unplacedKinds: return
  if entry.kind in newKinds:
    var homes: seq[VReg]
    for i, part in entry.parts:
      let class = if part.kind == okReg: t.ir.classes[part.reg] else: rcInt
      homes.add t.partTemp(at, i, class)
    t.moveAll(homes, entry.parts)
    for i, home in homes: t.stack[at].parts[i] = reg(home)
    return
  let class = classOf(entry.kind)
  let home = t.temp(at, class)
  if entry.opnd.kind == okReg and entry.opnd.reg == home: return
  t.emit IrInst(op: irMov, dst: home, a: entry.opnd)
  t.stack[at].opnd = reg(home)

proc settleAll(t: var Translator) =
  for at in 0 ..< t.stack.len: t.settle at

proc push(t: var Translator, kind: JitKind, opnd: Opnd) =
  t.stack.add Operand(kind: kind, opnd: opnd)

proc pushResult(t: var Translator, kind: JitKind, inst: IrInst) =
  var made = inst
  made.dst = t.temp(t.stack.len, classOf(kind))
  t.emit made
  t.push(kind, reg(made.dst))

proc floatConst(t: var Translator, value: float64): Opnd =
  ## One register per constant, set on entry, so a loop does not rebuild it.
  let bits = cast[uint64](value)
  for known in t.floats:
    if known.bits == bits: return reg(known.reg)
  let made = t.newReg(rcFloat)
  t.floats.add (bits, made)
  reg(made)

proc asFloat(t: var Translator, entry: Operand, depth: int): Opnd =
  if entry.kind == jkFloat: return entry.opnd
  if entry.opnd.kind == okImm: return t.floatConst(float64(entry.opnd.imm))
  let made = t.temp(depth, rcFloat)
  t.emit IrInst(op: irIntToFloat, dst: made, a: entry.opnd)
  reg(made)

proc asFloatNew(t: var Translator, entry: Operand): Opnd =
  if entry.kind == jkFloat: return entry.opnd
  if entry.opnd.kind == okImm: return t.floatConst(float64(entry.opnd.imm))
  let made = t.newReg(rcFloat)
  t.emit IrInst(op: irIntToFloat, dst: made, a: entry.opnd)
  reg(made)

# An operand can be held in the way of its own kind and be wanted in that of
# another, where two paths meet or a variable holds more than one: an instance
# someone else owns becomes a copy in registers, and nil an instance that is not
# there.

proc newLabel(t: var Translator): int32 =
  result = int32(t.ir.labels)
  inc t.ir.labels

proc isKind(entry: Operand, kind: StackKind): bool =
  entry.kind == kind.kind and
    (entry.kind notin newKinds or entry.shape == kind.shape)

proc held(entry: Operand): seq[Opnd] =
  ## Its registers, as in an instance.
  if entry.kind in newKinds: entry.parts
  elif entry.kind == jkNil: @[]
  else: @[entry.opnd]

proc tested(entry: Operand): Opnd =
  ## What is 0 when the value is nil or false.
  if entry.kind == jkNewOrNil: entry.parts[0] else: entry.opnd

proc operandOf(b: Builder, kind: StackKind, parts: openArray[Opnd]): Operand =
  result = Operand(kind: kind.kind, shape: kind.shape)
  if kind.kind in newKinds: result.parts = @parts
  elif kind.kind == jkNil: result.opnd = imm(0)
  else: result.opnd = parts[0]

proc fieldOf(b: Builder, entry: Operand, index: int): Operand =
  ## A field of an instance held in registers.
  let fields = b.shapes[entry.shape].fields
  var at = ord(entry.kind == jkNewOrNil)
  for i in 0 ..< index: at += b.fieldCount(fields[i])
  b.operandOf(fields[index],
              entry.parts[at ..< at + b.fieldCount(fields[index])])

proc bailIfNil(t: var Translator, entry: Operand) =
  ## For a jkNewOrNil: go on only with an instance.
  let fine = t.newLabel
  t.emit IrInst(op: irBrTrue, dst: -1, a: entry.parts[0], target: fine)
  t.emit IrInst(op: irBail, dst: -1)
  t.emit IrInst(op: irLabel, dst: -1, target: fine)

proc notNil(t: var Translator, entry: Operand): Operand =
  ## `entry` as an instance; bails when it is nil.
  result = entry
  case entry.kind
  of jkNodeOrNil:
    let checked = t.newReg(rcInt)
    t.emit IrInst(op: irUnboxHeap, dst: checked, a: entry.opnd, heap: jkNode)
    result = Operand(kind: jkNode, opnd: reg(checked))
  of jkNewOrNil:
    t.bailIfNil(entry)
    result.kind = jkNew
    result.parts = entry.parts[1 .. ^1]
  else: discard

proc present(entry: Operand): Operand =
  ## The same where it is known not to be nil.
  result = entry
  case entry.kind
  of jkNodeOrNil: result.kind = jkNode
  of jkNewOrNil:
    result.kind = jkNew
    result.parts = entry.parts[1 .. ^1]
  else: discard

proc unboxed(t: var Translator, kind: JitKind, raw: VReg): Operand =
  ## The bits of a value read from an object, checked to be of a scalar or an
  ## address kind.
  result.kind = kind
  case kind
  of jkInt, jkFloat, jkBool:
    let made = t.newReg(classOf(kind))
    t.emit IrInst(dst: made, a: reg(raw), op: (
      case kind
      of jkInt: irUnboxInt
      of jkFloat: irUnboxFloat
      else: irUnboxBool))
    result.opnd = reg(made)
  of jkNil:
    t.emit IrInst(op: irUnboxNil, dst: -1, a: reg(raw))
    result.opnd = imm(0)
  of jkNodeOrNil:
    let fine = t.newLabel
    let made = t.newReg(rcInt)
    t.emit IrInst(op: irBrFalse, dst: -1, a: reg(raw), target: fine)
    t.emit IrInst(op: irUnboxHeap, dst: made, a: reg(raw), heap: jkNode)
    t.emit IrInst(op: irLabel, dst: -1, target: fine)
    result.opnd = reg(raw)
  else:
    let made = t.newReg(rcInt)
    t.emit IrInst(op: irUnboxHeap, dst: made, a: reg(raw), heap: kind)
    result.opnd = reg(made)

proc turned(t: var Translator, b: Builder, entry: Operand,
            kind: StackKind): Operand

proc copied(t: var Translator, b: Builder, source: Opnd, shape: int): seq[Opnd] =
  ## The fields of an instance, checked to be of the type and the kinds that
  ## `shape` has.
  let wanted = b.shapes[shape]
  t.emit IrInst(op: irCheckType, dst: -1, a: source, key: wanted.typ.bits)
  for i, field in wanted.fields:
    let raw = t.newReg(rcInt)
    t.emit IrInst(op: irField, dst: raw, a: source, heap: jkNode,
                  key: wanted.keys[i].bits, hint: int32(i))
    case field.kind
    of jkNew:
      result.add t.turned(b, t.unboxed(jkNode, raw), field).parts
    of jkNewOrNil:
      result.add t.turned(b, t.unboxed(jkNodeOrNil, raw), field).parts
    else: result.add t.unboxed(field.kind, raw).held

proc turned(t: var Translator, b: Builder, entry: Operand,
            kind: StackKind): Operand =
  ## `entry` held as a `kind`, which `join` has found it can be.
  if entry.isKind(kind): return entry
  if kind.kind in {jkMixed, jkNone}: return Operand(kind: kind.kind)
  result = Operand(kind: kind.kind, shape: kind.shape)
  case kind.kind
  of jkNodeOrNil:
    result.opnd = if entry.kind == jkNil: imm(0) else: entry.opnd
  of jkNew:
    if entry.kind == jkNode: result.parts = t.copied(b, entry.opnd, kind.shape)
    else:
      for i, field in b.shapes[kind.shape].fields:
        result.parts.add t.turned(b, b.fieldOf(entry, i), field).held
  of jkNewOrNil:
    let inner = StackKind(kind: jkNew, shape: kind.shape)
    case entry.kind
    of jkNode, jkNew:
      result.parts = imm(1) & t.turned(b, entry, inner).parts
    of jkNewOrNil:
      let body = Operand(kind: jkNew, shape: entry.shape,
                         parts: entry.parts[1 .. ^1])
      result.parts = entry.parts[0] & t.turned(b, body, inner).parts
    else:
      # Nil, or an instance or nil: zeros, then the copy where there is one.
      for class in b.classesOf(kind):
        result.parts.add(if class == rcFloat: t.floatConst(0.0) else: imm(0))
      if entry.kind == jkNodeOrNil:
        var homes: seq[VReg]
        for class in b.classesOf(kind): homes.add t.newReg(class)
        t.moveAll(homes, result.parts)
        let done = t.newLabel
        t.emit IrInst(op: irBrFalse, dst: -1, a: entry.opnd, target: done)
        t.moveAll(homes, imm(1) & t.copied(b, entry.opnd, kind.shape))
        t.emit IrInst(op: irLabel, dst: -1, target: done)
        for i, home in homes: result.parts[i] = reg(home)
  else: reject "a value turned into another kind"

proc settleFor(t: var Translator, b: Builder, wanted: openArray[StackKind]) =
  ## Ready the operands for a place that holds them as `wanted`.
  for at in 0 ..< min(t.stack.len, wanted.len):
    if t.stack[at].kind notin opaqueKinds:
      t.stack[at] = t.turned(b, t.stack[at], wanted[at])
  t.settleAll

proc differs(t: Translator, wanted: openArray[StackKind]): bool =
  for at in 0 ..< min(t.stack.len, wanted.len):
    if t.stack[at].kind notin opaqueKinds and not t.stack[at].isKind(wanted[at]):
      return true

proc checkHead(t: var Translator, b: var Builder, entry: Operand,
               kind: StackKind, annotation: Value = NIL) =
  ## Bail unless an instance, Buffer, or typed List someone else owns has the
  ## type that `fits` looked at.
  if entry.kind == jkList:
    let elemByte = listElemKindByte(annotation)
    if elemByte != 0:
      b.reads = true
      t.emit IrInst(op: irCheckListKind, dst: -1, a: entry.opnd,
                    key: uint64(elemByte))
    return
  if entry.kind in bufferKinds:
    let head = b.headOf(kind)
    if head.kind != vkNil:
      b.reads = true
      t.emit IrInst(op: irCheckBufElem, dst: -1, a: entry.opnd, key: head.bits)
    return
  if entry.kind notin {jkNode, jkNodeOrNil}: return
  let head = b.headOf(kind)
  if entry.kind == jkNode:
    t.emit IrInst(op: irCheckType, dst: -1, a: entry.opnd, key: head.bits)
  else:
    let fine = t.newLabel
    t.emit IrInst(op: irBrFalse, dst: -1, a: entry.opnd, target: fine)
    t.emit IrInst(op: irCheckType, dst: -1, a: entry.opnd, key: head.bits)
    t.emit IrInst(op: irLabel, dst: -1, target: fine)

proc condOf(kind: NativeFastKind): Cond =
  case kind
  of nfkEq: cEq
  of nfkNe: cNe
  of nfkLt: cLt
  of nfkGt: cGt
  of nfkLe: cLe
  else: cGe

proc binary(t: var Translator, op: NativeFastKind) =
  let right = t.stack.pop
  let left = t.stack.pop
  let depth = t.stack.len
  if op in {nfkEq, nfkNe} and jkNil in {left.kind, right.kind} and
      ({left.kind, right.kind} * {jkNodeOrNil, jkNewOrNil}) != {}:
    let value = if left.kind == jkNil: right else: left
    t.pushResult(jkBool, IrInst(op: irCmp, cond: condOf(op), a: value.tested,
                                b: imm(0)))
    return
  if op.isComparison and left.kind != right.kind and op in {nfkEq, nfkNe}:
    # Values of different kinds are never equal, 1 and 1.0 included.
    t.push(jkBool, imm(ord(op == nfkNe)))
    return
  if left.kind == jkStr:
    t.pushResult(jkBool, IrInst(op: irStrCmp, cond: condOf(op), a: left.opnd,
                                b: right.opnd))
    return
  let floats = jkFloat in {left.kind, right.kind}
  let a = if floats: t.asFloat(left, depth) else: left.opnd
  let b = if floats: t.asFloat(right, depth + 1) else: right.opnd
  if op.isComparison:
    t.pushResult(jkBool, IrInst(op: (if floats: irFCmp else: irCmp),
                                cond: condOf(op), a: a, b: b))
    return
  let code =
    if floats:
      case op
      of nfkAdd: irFAdd
      of nfkSub: irFSub
      of nfkMul: irFMul
      else: irFDiv
    else:
      case op
      of nfkAdd: irAdd
      of nfkSub: irSub
      of nfkMul: irMul
      of nfkDiv: irDiv
      else: irRem
  t.pushResult((if floats: jkFloat else: jkInt), IrInst(op: code, a: a, b: b))

proc fold(t: var Translator, op: NativeFastKind, argc: int) =
  ## `(+ a b c ...)` as the builtin computes it: left to right, and in Floats
  ## throughout, from 0.0 or 1.0, when any operand is one.
  let first = t.stack.len - argc
  var floats = false
  for at in first ..< t.stack.len:
    if t.stack[at].kind == jkFloat: floats = true
  var operands: seq[Opnd]
  for at in first ..< t.stack.len:
    operands.add(if floats: t.asFloat(t.stack[at], at) else: t.stack[at].opnd)
  if argc == 1:
    # Only `-`. A zero keeps its sign, which 0.0 - x would lose.
    if floats: operands.add t.floatConst(-1.0)
    else: operands.insert(imm(0), 0)
  elif floats and op == nfkAdd: operands.insert(t.floatConst(0.0), 0)
  let code =
    if floats:
      if argc == 1: irFMul
      else:
        case op
        of nfkAdd: irFAdd
        of nfkSub: irFSub
        of nfkMul: irFMul
        else: irFDiv
    else:
      case op
      of nfkAdd: irAdd
      of nfkSub: irSub
      of nfkMul: irMul
      else: irDiv
  let into = t.temp(first, (if floats: rcFloat else: rcInt))
  var total = operands[0]
  for i in 1 ..< operands.len:
    t.emit IrInst(op: code, dst: into, a: total, b: operands[i])
    total = reg(into)
  t.stack.setLen first
  t.push((if floats: jkFloat else: jkInt), total)

proc store(t: var Translator, b: Builder, slot: int, kind: StackKind) =
  ## Assign the top of the stack to a local, which holds a `kind`; the value
  ## stays on the stack.
  let top = t.stack.high
  if t.stack[top].kind in {jkMixed, jkNone}: return   # never read
  let homes = t.locals[slot]
  let same = t.stack[top].isKind(kind)
  let value = if same: t.stack[top] else: t.turned(b, t.stack[top], kind)
  let parts = if kind.kind in newKinds: value.parts else: @[value.opnd]
  var aliased = false
  for at in 0 ..< top:
    for one in t.stack[at].opnd & t.stack[at].parts:
      if one.kind == okReg and one.reg in homes:
        aliased = true
        t.settle at
        break
  if kind.kind notin newKinds:
    let local = homes[0]
    let from0 = parts[0]
    if from0.kind == okReg and from0.reg == local: discard
    elif not aliased and same and from0.kind == okReg and t.ir.code.len > 0 and
        t.ir.code[^1].op in irDefs and t.ir.code[^1].dst == from0.reg and
        from0.reg == t.temp(top, t.ir.classes[local]):
      t.ir.code[^1].dst = local                       # compute it there
    else:
      t.emit IrInst(op: irMov, dst: local, a: from0)
    if same: t.stack[top].opnd = reg(local)
    return
  if not same:
    # What stays on the stack may be the local's own registers.
    t.settle top
  t.moveAll(homes, parts)
  if same:
    for i, home in homes: t.stack[top].parts[i] = reg(home)

proc readPath(t: var Translator, b: var Builder, base: StackKind, held: Operand,
              keys: openArray[StackKind], indexes: openArray[Opnd]): bool =
  ## Push what is read from `held`, a value like `base`, through `keys`; or
  ## end in an irBail where the sample has nothing. Whether control goes on.
  var current = base
  var entry = held
  for at, given in keys:
    let key = b.asName(given)
    if current.kind in {jkNodeOrNil, jkNewOrNil}:
      entry = t.notNil(entry)
      current = current.notNil
    let next = b.readKind(current, key)
    if next.absent:
      if current.kind == jkMap:
        t.emit IrInst(op: irNoField, dst: -1, a: entry.opnd, heap: jkMap,
                      key: key.sample)
      if at < keys.high: t.emit IrInst(op: irBail, dst: -1)
      else: t.push(jkNil, imm(0))
      return at == keys.high
    if next.kind.kind == jkNone:
      t.emit IrInst(op: irBail, dst: -1)
      return
    if current.kind in newKinds:
      entry = b.fieldOf(entry, next.hint)
      current = next.kind
      if at == keys.high: t.stack.add entry
      elif current.kind in {jkInt, jkFloat, jkBool, jkNil}:
        t.emit IrInst(op: irBail, dst: -1)
        return
      continue
    if current.kind in bufferKinds:
      t.pushResult(next.kind.kind, IrInst(op: irBufItem, a: entry.opnd,
                                          b: indexes[at], heap: current.kind))
      return true
    let raw = t.newReg(rcInt)
    if current.kind == jkList:
      t.emit IrInst(op: irItem, dst: raw, a: entry.opnd, b: indexes[at])
    else:
      t.emit IrInst(op: irField, dst: raw, a: entry.opnd, heap: current.kind,
                    key: key.sample, hint: int32(next.hint))
    current = next.kind
    case current.kind
    of jkInt, jkFloat, jkBool:
      if at < keys.high:
        t.emit IrInst(op: irBail, dst: -1)
        return
      t.pushResult(current.kind, IrInst(a: reg(raw), op:
        (case current.kind
         of jkInt: irUnboxInt
         of jkFloat: irUnboxFloat
         else: irUnboxBool)))
    of jkNil:
      t.emit IrInst(op: irUnboxNil, dst: -1, a: reg(raw))
      if at < keys.high:
        t.emit IrInst(op: irBail, dst: -1)
        return
      t.push(jkNil, imm(0))
    else:
      if at == keys.high:
        t.pushResult(current.kind, IrInst(op: irUnboxHeap, a: reg(raw),
                                          heap: current.kind))
      else:
        let checked = t.newReg(rcInt)
        t.emit IrInst(op: irUnboxHeap, dst: checked, a: reg(raw),
                      heap: current.kind)
        entry = Operand(kind: current.kind, opnd: reg(checked))
  true

proc branchOver(t: var Translator, b: Builder, cond: Opnd, whenTrue: bool,
                label: int32, wanted: openArray[StackKind]) =
  ## Go to `label` when `cond` is `whenTrue`, with the operands as `wanted` there
  ## and as they are here.
  let stay = t.newLabel
  let kept = t.stack
  t.emit IrInst(op: (if whenTrue: irBrFalse else: irBrTrue), dst: -1, a: cond,
                target: stay)
  t.settleFor(b, wanted)
  t.emit IrInst(op: irJmp, dst: -1, target: label)
  t.emit IrInst(op: irLabel, dst: -1, target: stay)
  t.stack = kept

proc branchFalse(t: var Translator, b: Builder, label: int32,
                 wanted: openArray[StackKind]) =
  ## Pop a Bool, or a value or nil, and go to `label` when it is false.
  var cond = t.stack.pop
  cond.opnd = cond.tested
  if t.differs(wanted):
    t.branchOver(b, cond.opnd, false, label, wanted)
    return
  let compared = t.ir.code.high
  let fuses = cond.opnd.kind == okReg and compared >= 0 and
    t.ir.code[compared].op in {irCmp, irFCmp} and
    t.ir.code[compared].dst == cond.opnd.reg and
    cond.opnd.reg == t.temp(t.stack.len, rcInt)
  t.settleAll
  if fuses:
    # Settling wrote only registers of shallower operands, which the
    # comparison does not read.
    var inst = t.ir.code[compared]
    t.ir.code.delete compared
    inst.op = if inst.op == irCmp: irBrNotCmp else: irBrNotFCmp
    inst.target = label
    inst.dst = -1
    t.emit inst
  elif cond.opnd.kind == okImm:
    if cond.opnd.imm == 0: t.emit IrInst(op: irJmp, target: label)
  else:
    t.emit IrInst(op: irBrFalse, a: cond.opnd, target: label)

proc translate(b: var Builder, index: int): IrFunction =
  let fn = b.instances[index]
  let source = b.protos[fn.proto]
  var t = Translator(ir: IrFunction(name: source.name, ret: fn.ret.kind))
  if fn.ret.kind in newKinds: t.ir.retClasses = b.classesOf(fn.ret)
  for kind in fn.slotKinds:
    var regs: seq[VReg]
    for class in b.classesOf(kind): regs.add t.newReg(class)
    t.locals.add regs
  template bringIn(slot: int, given: Operand) =
    ## The value a local starts with, held as the local holds it.
    let wanted = fn.slotKinds[slot]
    if wanted.kind notin {jkMixed, jkNone}:
      let made = t.turned(b, given, wanted)
      t.moveAll(t.locals[slot],
                (if wanted.kind in newKinds: made.parts else: @[made.opnd]))
  for i, slot in source.positionalSlots:
    if fn.takesOver: break
    let given = fn.params[i]
    if given.kind == fn.slotKinds[slot].kind and
        given.shape == fn.slotKinds[slot].shape:
      t.ir.params.add t.locals[slot]
      continue
    # It is also assigned another kind.
    var regs: seq[VReg]
    for class in b.classesOf(given): regs.add t.newReg(class)
    t.ir.params.add regs
    var parts: seq[Opnd]
    for one in regs: parts.add reg(one)
    bringIn(slot, b.operandOf(given, parts))
  t.labels = newSeq[int32](fn.ops.len + 1)
  for i in 0 ..< fn.ops.len:
    if fn.isTarget[i]:
      t.labels[i] = int32(t.ir.labels)
      inc t.ir.labels
  template enter(target: int) =
    ## The stack every path to `target` agrees on.
    t.stack.setLen 0
    for at, entry in fn.states[target].stack:
      var made = Operand(kind: entry.kind, proto: entry.proto, range: entry.range,
                         shape: entry.shape)
      if entry.kind in newKinds:
        for i, class in b.classesOf(entry):
          made.parts.add reg(t.partTemp(at, i, class))
      elif entry.kind notin unplacedKinds:
        made.opnd = reg(t.temp(at, classOf(entry.kind)))
      t.stack.add made
  template readInput(slot: int, held: JitKind, word: int) =
    let into = if fn.slotKinds[slot].kind == held: t.locals[slot][0]
               else: t.newReg(classOf(held))
    t.emit IrInst(op: irInput, dst: into, a: imm(word))
    if fn.slotKinds[slot].kind != held:
      let taken = Operand(kind: held, opnd: reg(into))
      bringIn(slot, taken)
  template stateAt(target: int): untyped = fn.states[target].stack
  template jumpTo(goal: int) =
    t.settleFor(b, stateAt(goal))
    t.emit IrInst(op: irJmp, target: t.labels[goal])
  template assign(slot: int, value: StackKind) =
    if fn.declared[slot] == jkMixed:
      t.checkHead(b, t.stack[^1], value, fn.declaredTypes[slot])
    if fn.slotKinds[slot].kind != jkMixed: t.store(b, slot, fn.slotKinds[slot])
  template giveBack(value: Operand) =
    ## Return `value`, or the nil of a function that gives nothing.
    if fn.ret.kind == jkNil: t.emit IrInst(op: irRet, dst: -1, a: imm(0))
    else:
      let made = t.turned(b, value, fn.ret)
      if fn.ret.kind in newKinds:
        t.emit IrInst(op: irRet, dst: -1, args: made.parts)
      else: t.emit IrInst(op: irRet, dst: -1, a: made.opnd)
  var live = true
  if fn.isRegion:
    for i, known in b.variables:
      if known.kind notin {jkNone, jkMixed}:
        readInput(known.home, known.kind, JitResultWords + i)
  if fn.takesOver:
    for slot, kind in fn.params:           # the locals, by slot
      if kind.kind notin {jkNone, jkMixed, jkFunc}: readInput(slot, kind.kind, slot)
    # The ranges follow the locals: a stop and a next value for each.
    for at in 0 ..< fn.states[fn.start].stack.len:
      t.emit IrInst(op: irInput, dst: t.temp(at, rcInt), a: imm(fn.params.len + at))
    t.emit IrInst(op: irJmp, target: t.labels[fn.start])
    live = false
  for i, op in fn.ops:
    if not fn.states[i].reached:
      live = false
      continue
    if fn.isTarget[i]:
      if live: t.settleFor(b, stateAt(i))
      t.emit IrInst(op: irLabel, target: t.labels[i])
      enter i
    elif t.differs(stateAt(i)):
      for at in 0 ..< t.stack.len:
        if t.stack[at].kind notin opaqueKinds:
          t.stack[at] = t.turned(b, t.stack[at], stateAt(i)[at])
    live = true
    case op.kind
    of skReject: reject op.why
    of skBail:
      t.emit IrInst(op: irBail, dst: -1)
      live = false
    of skNop, skLoopEnter, skDeclare, skForget: discard
    of skCheck:
      if annotationKind(op.value) == jkMixed:
        t.checkHead(b, t.stack[^1], stateAt(i)[^1], op.value)
    of skConst:
      case kindOf(op.value)
      # The chunk this constant is in lives as long as its code.
      of jkStr: t.push(jkStr, imm(cast[int64](op.value.bits)))
      of jkInt: t.push(jkInt, imm(op.value.smallIntVal))
      of jkFloat: t.push(jkFloat, t.floatConst(op.value.floatVal))
      of jkBool: t.push(jkBool, imm(ord(op.value.boolVal)))
      of jkSym, jkChar: t.push(kindOf(op.value), imm(cast[int64](op.value.bits)))
      else: t.push(jkNil, imm(0))
    of skLoad:
      let kind = fn.slotKinds[op.a]
      if kind.kind == jkNone: reject("a local of no known kind", false)
      var made = Operand(kind: kind.kind, shape: kind.shape, origin: op.a + 1)
      if kind.kind in newKinds:
        for one in t.locals[op.a]: made.parts.add reg(one)
      elif kind.kind == jkFunc: made.proto = kind.proto
      else: made.opnd = reg(t.locals[op.a][0])
      t.stack.add made
    of skDefine, skRedefine, skSet: assign(op.a, stateAt(i)[^1])
    of skPop: discard t.stack.pop
    of skBin: t.binary op.bin
    of skNot:
      let value = t.stack.pop
      case truthOf(value.kind)
      of tkFalse: t.push(jkBool, imm(1))
      of tkTrue: t.push(jkBool, imm(0))
      else:
        t.pushResult(jkBool, IrInst(op: irCmp, cond: cEq, a: value.tested, b: imm(0)))
    of skJump:
      jumpTo op.a
      live = false
    of skBrFalse:
      case truthOf(t.stack[^1].kind)
      of tkFalse:
        discard t.stack.pop
        jumpTo op.a
        live = false
      of tkTrue: discard t.stack.pop
      else: t.branchFalse(b, t.labels[op.a], stateAt(op.a))
    of skBrNotKind:
      let entry = t.stack.pop
      let wanted = JitKind(op.b)
      if wanted == jkNone:
        discard
      elif wanted == jkNil:
        if entry.kind == jkNil: discard
        elif entry.kind in {jkNodeOrNil, jkNewOrNil}:
          t.pushResult(jkBool, IrInst(op: irCmp, cond: cEq, a: entry.tested,
                                      b: imm(0)))
          t.branchFalse(b, t.labels[op.a], stateAt(op.a))
        else:
          jumpTo op.a
          live = false
      elif entry.kind == wanted:
        discard
      else:
        jumpTo op.a
        live = false
    of skBrNotListLen:
      let entry = t.stack.pop
      if entry.kind == jkList:
        let lenReg = t.newReg(rcInt)
        t.emit IrInst(op: irSize, dst: lenReg, a: entry.opnd)
        t.pushResult(jkBool, IrInst(op: irCmp, cond: cEq, a: reg(lenReg),
                                    b: imm(op.b)))
        t.branchFalse(b, t.labels[op.a], stateAt(op.a))
      else:
        jumpTo op.a
        live = false
    of skSetField:
      let val = t.stack.pop
      let rawKey = if op.a == 1:
        discard t.stack.pop
        stateAt(i)[^2]
      else:
        keyKind(op.value)
      let target = t.stack.pop
      let targetOrigin = if op.a == 1: stateAt(i)[^3].origin
                         else: stateAt(i)[^2].origin
      let key = b.asName(rawKey)
      let shape = b.shapes[target.shape]
      var fieldIdx = 0
      for kIdx, kVal in shape.keys:
        if kVal.bits == key.sample:
          fieldIdx = kIdx
          break
      var partOffset = 0
      for kIdx in 0 ..< fieldIdx:
        partOffset += b.fieldCount(shape.fields[kIdx])
      if shape.fields[fieldIdx].kind != jkNil:
        let fieldReg = t.locals[targetOrigin - 1][partOffset]
        for at in 0 ..< t.stack.len:
          for one in t.stack[at].opnd & t.stack[at].parts:
            if one.kind == okReg and one.reg == fieldReg:
              t.settle at
              break
        t.emit IrInst(op: irMov, dst: fieldReg, a: val.opnd)
        t.push(val.kind, reg(fieldReg))
      else:
        t.push(jkNil, imm(0))
    of skAnd, skOr:
      let truth = truthOf(t.stack[^1].kind)
      let keeps = if op.kind == skAnd: tkFalse else: tkTrue
      if truth == tkTested:
        if t.differs(stateAt(op.a)):
          t.branchOver(b, t.stack[^1].tested, op.kind == skOr, t.labels[op.a],
                       stateAt(op.a))
        else:
          t.settleAll
          t.emit IrInst(op: (if op.kind == skAnd: irBrFalse else: irBrTrue),
                        a: t.stack[^1].tested, target: t.labels[op.a])
        discard t.stack.pop
      elif truth == keeps:
        jumpTo op.a
        live = false
      else:
        discard t.stack.pop
    of skLoadOuter:
      let found = b.outerRef(b.ups[fn.proto] + op.a, op.b, op.why)
      if found.kind == jrkFunction:
        t.stack.add Operand(kind: jkFunc,
                            proto: b.protoIndex(found.proto, found.up))
      elif mathFnOf(found.value) != jkNone:
        t.stack.add Operand(kind: mathFnOf(found.value))
      elif found.value.kind == vkType: t.stack.add Operand(kind: jkType)
      else:
        case kindOf(found.value)
        of jkInt: t.push(jkInt, imm(found.value.smallIntVal))
        of jkFloat: t.push(jkFloat, t.floatConst(found.value.floatVal))
        of jkBool: t.push(jkBool, imm(ord(found.value.boolVal)))
        of jkNil: t.push(jkNil, imm(0))
        # The guard on the slot also says that the object is still alive.
        else: t.push(kindOf(found.value), imm(cast[int64](found.value.bits)))
    of skCallOuter, skCallSelf, skCallStack, skCallLocal:
      let first = t.stack.len - op.argc
      let math = case op.kind
        of skCallStack: t.stack[first - 1].kind
        of skCallOuter: b.outerKind(op, b.ups[fn.proto]).kind
        else: jkNone
      if math == jkSetFn:
        let value = t.stack.pop
        let index = t.stack.pop
        let buffer = t.stack.pop
        discard t.stack.pop
        t.emit IrInst(op: irBufSet, dst: -1, a: buffer.opnd, b: index.opnd,
                      args: @[(if value.kind == jkInt: value.opnd
                               else: t.asFloat(value, t.stack.len))],
                      heap: buffer.kind)
        t.push(value.kind, value.opnd)
        t.settle t.stack.high
        continue
      if math == jkStrLenFn:
        let s = t.stack.pop
        if op.kind == skCallStack: discard t.stack.pop
        t.pushResult(jkInt, IrInst(op: irStrLen, a: s.opnd))
        continue
      if math == jkMapLenFn:
        let m = t.stack.pop
        if op.kind == skCallStack: discard t.stack.pop
        t.pushResult(jkInt, IrInst(op: irMapLen, a: m.opnd))
        continue
      if math == jkEmptyFn:
        let col = t.stack.pop
        if op.kind == skCallStack: discard t.stack.pop
        let lenReg = t.newReg(rcInt)
        let lenOp = case col.kind
          of jkList: irSize
          of jkMap: irMapLen
          else: irStrLen
        t.emit IrInst(op: lenOp, dst: lenReg, a: col.opnd)
        t.pushResult(jkBool, IrInst(op: irCmp, cond: cEq, a: reg(lenReg),
                                    b: imm(0)))
        continue
      if math in {jkPresentFn, jkAbsentFn}:
        let given = t.stack.pop
        if op.kind == skCallStack: discard t.stack.pop
        let isPresent = math == jkPresentFn
        case given.kind
        of jkNil: t.push(jkBool, imm(ord(not isPresent)))
        of jkNodeOrNil, jkNewOrNil:
          t.pushResult(jkBool, IrInst(op: irCmp,
            cond: (if isPresent: cNe else: cEq), a: given.tested, b: imm(0)))
        else: t.push(jkBool, imm(ord(isPresent)))
        continue
      if math == jkAssertFn:
        if op.argc == 2: discard t.stack.pop
        let cond = t.stack.pop
        if op.kind == skCallStack: discard t.stack.pop
        case truthOf(cond.kind)
        of tkFalse:
          t.emit IrInst(op: irBail, dst: -1)
          live = false
        of tkTrue:
          t.push(jkNil, imm(0))
        else:
          let ok = t.newLabel
          t.emit IrInst(op: irBrTrue, dst: -1, a: cond.tested, target: ok)
          t.emit IrInst(op: irBail, dst: -1)
          t.emit IrInst(op: irLabel, dst: -1, target: ok)
          t.push(jkNil, imm(0))
        continue
      if math in {jkSqrtFn, jkFloorFn, jkCeilFn, jkTruncFn, jkAbsFn, jkSignFn,
                  jkToIntFn, jkToFloatFn}:
        let given = t.stack.pop
        if op.kind == skCallStack: discard t.stack.pop
        case math
        of jkToFloatFn:
          t.push(jkFloat, t.asFloatNew(given))
        of jkToIntFn:
          if given.kind == jkInt: t.push(jkInt, given.opnd)
          else: t.pushResult(jkInt, IrInst(op: irFloatToInt, a: given.opnd))
        of jkSqrtFn:
          t.pushResult(jkFloat, IrInst(op: irFSqrt, a: t.asFloatNew(given)))
        of jkFloorFn, jkCeilFn, jkTruncFn:
          if given.kind == jkInt: t.push(jkInt, given.opnd)
          else:
            let opCode = case math
              of jkFloorFn: irFFloor
              of jkCeilFn: irFCeil
              else: irFTrunc
            t.pushResult(jkFloat, IrInst(op: opCode, a: given.opnd))
        of jkAbsFn:
          if given.kind == jkFloat:
            t.pushResult(jkFloat, IrInst(op: irFAbs, a: given.opnd))
          else:
            let dst = t.newReg(rcInt)
            let done = t.newLabel
            t.emit IrInst(op: irMov, dst: dst, a: given.opnd)
            t.emit IrInst(op: irBrCmp, cond: cGe, dst: -1, a: reg(dst),
                          b: imm(0), target: done)
            t.emit IrInst(op: irSub, dst: dst, a: imm(0), b: reg(dst))
            t.emit IrInst(op: irLabel, dst: -1, target: done)
            t.push(jkInt, reg(dst))
        else:                                   # jkSignFn
          if given.kind == jkInt:
            let dst = t.newReg(rcInt)
            let done = t.newLabel
            t.emit IrInst(op: irMov, dst: dst, a: imm(1))
            t.emit IrInst(op: irBrCmp, cond: cGt, dst: -1, a: given.opnd,
                          b: imm(0), target: done)
            t.emit IrInst(op: irMov, dst: dst, a: imm(-1))
            t.emit IrInst(op: irBrCmp, cond: cLt, dst: -1, a: given.opnd,
                          b: imm(0), target: done)
            t.emit IrInst(op: irMov, dst: dst, a: imm(0))
            t.emit IrInst(op: irLabel, dst: -1, target: done)
            t.push(jkInt, reg(dst))
          else:
            let zero = t.floatConst(0.0)
            let one = t.floatConst(1.0)
            let negOne = t.floatConst(-1.0)
            let dst = t.newReg(rcFloat)
            let done = t.newLabel
            t.emit IrInst(op: irMov, dst: dst, a: one)
            t.emit IrInst(op: irBrFCmp, cond: cGt, dst: -1, a: given.opnd,
                          b: zero, target: done)
            t.emit IrInst(op: irMov, dst: dst, a: negOne)
            t.emit IrInst(op: irBrFCmp, cond: cLt, dst: -1, a: given.opnd,
                          b: zero, target: done)
            t.emit IrInst(op: irMov, dst: dst, a: zero)
            t.emit IrInst(op: irLabel, dst: -1, target: done)
            t.push(jkFloat, reg(dst))
        continue
      if math in {jkMinFn, jkMaxFn}:
        let rhs = t.stack.pop
        let lhs = t.stack.pop
        if op.kind == skCallStack: discard t.stack.pop
        let cond = if math == jkMinFn: cLe else: cGe
        if jkFloat notin {lhs.kind, rhs.kind}:
          let dst = t.newReg(rcInt)
          let done = t.newLabel
          t.emit IrInst(op: irMov, dst: dst, a: lhs.opnd)
          t.emit IrInst(op: irBrCmp, cond: cond, dst: -1, a: lhs.opnd,
                        b: rhs.opnd, target: done)
          t.emit IrInst(op: irMov, dst: dst, a: rhs.opnd)
          t.emit IrInst(op: irLabel, dst: -1, target: done)
          t.push(jkInt, reg(dst))
        else:
          let a = t.asFloatNew(lhs)
          let bVal = t.asFloatNew(rhs)
          let dst = t.newReg(rcFloat)
          let done = t.newLabel
          t.emit IrInst(op: irMov, dst: dst, a: a)
          t.emit IrInst(op: irBrFCmp, cond: cond, dst: -1, a: a, b: bVal,
                        target: done)
          t.emit IrInst(op: irMov, dst: dst, a: bVal)
          t.emit IrInst(op: irLabel, dst: -1, target: done)
          t.push(jkFloat, reg(dst))
        continue
      if math == jkClampFn:
        let hi = t.stack.pop
        let lo = t.stack.pop
        let x = t.stack.pop
        if op.kind == skCallStack: discard t.stack.pop
        let xf = t.asFloatNew(x)
        let lof = t.asFloatNew(lo)
        let hif = t.asFloatNew(hi)
        let ok = t.newLabel
        t.emit IrInst(op: irBrNotFCmp, cond: cGt, dst: -1, a: lof, b: hif,
                      target: ok)
        t.emit IrInst(op: irBail, dst: -1)
        t.emit IrInst(op: irLabel, dst: -1, target: ok)
        let dst = t.newReg(classOf(x.kind))
        let done = t.newLabel
        t.emit IrInst(op: irMov, dst: dst, a: lo.opnd)
        t.emit IrInst(op: irBrFCmp, cond: cLt, dst: -1, a: xf, b: lof,
                      target: done)
        t.emit IrInst(op: irMov, dst: dst, a: hi.opnd)
        t.emit IrInst(op: irBrFCmp, cond: cGt, dst: -1, a: xf, b: hif,
                      target: done)
        t.emit IrInst(op: irMov, dst: dst, a: x.opnd)
        t.emit IrInst(op: irLabel, dst: -1, target: done)
        t.push(x.kind, reg(dst))
        continue
      if math in {jkStrStartsWithFn, jkStrEndsWithFn}:
        let needle = t.stack.pop
        let hay = t.stack.pop
        if op.kind == skCallStack: discard t.stack.pop
        t.pushResult(jkBool, IrInst(op: irStrAffix,
          cond: (if math == jkStrStartsWithFn: cEq else: cNe),
          a: hay.opnd, b: needle.opnd))
        continue
      if math in {jkBitNotFn, jkBitPopcountFn, jkBitClzFn, jkBitCtzFn}:
        let v = t.stack.pop
        if op.kind == skCallStack: discard t.stack.pop
        let code = case math
          of jkBitNotFn: irBitNot
          of jkBitPopcountFn: irBitPopcnt
          of jkBitClzFn: irBitClz
          else: irBitCtz
        t.pushResult(jkInt, IrInst(op: code, a: v.opnd))
        continue
      if math in {jkBitAndFn, jkBitOrFn, jkBitXorFn}:
        var vals: seq[Opnd]
        for at in first ..< t.stack.len: vals.add t.stack[at].opnd
        t.stack.setLen first
        if op.kind == skCallStack: discard t.stack.pop
        if vals.len == 0:
          t.push(jkInt, imm(if math == jkBitAndFn: -1'i64 else: 0'i64))
        elif vals.len == 1:
          t.push(jkInt, vals[0])
        else:
          let code = case math
            of jkBitAndFn: irBitAnd
            of jkBitOrFn: irBitOr
            else: irBitXor
          let into = t.newReg(rcInt)
          var acc = vals[0]
          for j in 1 ..< vals.len:
            t.emit IrInst(op: code, dst: into, a: acc, b: vals[j])
            acc = reg(into)
          t.push(jkInt, acc)
        continue
      if math in {jkBitShlFn, jkBitShrFn, jkBitSarFn, jkBitRotlFn, jkBitRotrFn}:
        let n = t.stack.pop
        let v = t.stack.pop
        if op.kind == skCallStack: discard t.stack.pop
        let code = case math
          of jkBitShlFn: irBitShl
          of jkBitShrFn: irBitShr
          of jkBitSarFn: irBitSar
          of jkBitRotlFn: irBitRotl
          else: irBitRotr
        t.pushResult(jkInt, IrInst(op: code, a: v.opnd, b: n.opnd))
        continue
      if math in {jkBitTestFn, jkBitSetFn, jkBitClearFn}:
        let n = t.stack.pop
        let v = t.stack.pop
        if op.kind == skCallStack: discard t.stack.pop
        let mask = t.newReg(rcInt)
        t.emit IrInst(op: irBitShl, dst: mask, a: imm(1), b: n.opnd)
        case math
        of jkBitTestFn:
          let masked = t.newReg(rcInt)
          t.emit IrInst(op: irBitAnd, dst: masked, a: v.opnd, b: reg(mask))
          t.pushResult(jkBool, IrInst(op: irCmp, cond: cNe, a: reg(masked),
                                      b: imm(0)))
        of jkBitSetFn:
          t.pushResult(jkInt, IrInst(op: irBitOr, a: v.opnd, b: reg(mask)))
        else:
          let inv = t.newReg(rcInt)
          t.emit IrInst(op: irBitNot, dst: inv, a: reg(mask))
          t.pushResult(jkInt, IrInst(op: irBitAnd, a: v.opnd, b: reg(inv)))
        continue
      if op.kind == skCallStack and t.stack[first - 1].kind == jkGetFn:
        let known = fn.states[i].stack
        let key = t.stack.pop
        let list = t.stack.pop
        discard t.stack.pop
        live = t.readPath(b, known[first], list, [known[first + 1]], [key.opnd])
        continue
      if op.kind == skCallStack and t.stack[first - 1].kind == jkSizeFn:
        let list = t.stack.pop
        discard t.stack.pop
        t.pushResult(jkInt, IrInst(op: irSize, a: list.opnd))
        continue
      if op.kind == skCallStack and t.stack[first - 1].kind == jkLenFn:
        let buffer = t.stack.pop
        discard t.stack.pop
        t.pushResult(jkInt, IrInst(op: irBufLen, a: buffer.opnd))
        continue
      var args: seq[Opnd]
      var kinds: seq[StackKind]
      let given = t.stack[first .. ^1]
      for at in first ..< t.stack.len:
        # Two paths can leave a value's kind known no better than its slot's.
        kinds.add stateAt(i)[at].plain
      t.stack.setLen first
      let proto =
        case op.kind
        of skCallSelf:
          if fn.isRegion: b.protoIndex(b.owner, 1) else: fn.proto
        of skCallOuter: b.outerKind(op, b.ups[fn.proto]).proto
        of skCallLocal: fn.slotKinds[op.a].proto
        else: t.stack.pop.proto
      let callee = b.instanceFor(proto, kinds)
      let kind = b.instances[callee].ret
      let target = b.protos[proto]
      for at, arg in given:
        if target.hasParamTypes and at < target.paramTypes.len and
            annotationKind(target.paramTypes[at]) == jkMixed:
          t.checkHead(b, arg, kinds[at], target.paramTypes[at])
        # A nil is passed, though it takes no register within an instance.
        if arg.kind in newKinds: args.add arg.parts else: args.add arg.opnd
      let checked = fn.retDeclared == jkMixed and
        kind.kind in {jkNode, jkNodeOrNil, jkList} + bufferKinds
      if op.tail and kind.kind == fn.ret.kind and kind.shape == fn.ret.shape and
          not checked:
        t.emit IrInst(op: irTailCall, dst: -1, callee: int32(callee), args: args)
        live = false
      else:
        # Operands still in a local's register stay valid: a callee has its own.
        if kind.kind in newKinds:
          var made = Operand(kind: kind.kind, shape: kind.shape)
          var outs: seq[VReg]
          for at, class in b.classesOf(kind):
            outs.add t.partTemp(t.stack.len, at, class)
            made.parts.add reg(outs[^1])
          t.emit IrInst(op: irCall, dst: -1, callee: int32(callee), args: args,
                        outs: outs)
          t.stack.add made
        else:
          t.pushResult(kind.kind, IrInst(op: irCall, callee: int32(callee),
                                         args: args))
        if op.tail:                       # its result is not yet this one's
          let value = t.stack.pop
          if checked: t.checkHead(b, value, kind, fn.retType)
          giveBack value
          live = false
    of skRead, skSelect:
      let known = fn.states[i].stack
      var keys: seq[StackKind]
      var indexes: seq[Opnd]
      if op.kind == skRead:
        for key in op.keys:
          keys.add keyKind(key)
          indexes.add(if key.isSmallInt: imm(key.smallIntVal) else: Opnd())
      else:
        let first = t.stack.len - op.argc
        keys = known[first .. ^1]
        for at in first ..< t.stack.len: indexes.add t.stack[at].opnd
        t.stack.setLen first
      let base = t.stack.pop
      live = t.readPath(b, known[t.stack.len], base, keys, indexes)
    of skSizeFn: t.stack.add Operand(kind: jkSizeFn)
    of skMathFn: t.stack.add Operand(kind: mathFn(op.why))
    of skSend:
      var receiver = t.stack.pop
      let known = fn.states[i].stack[^1].notNil
      if receiver.kind in instanceKinds: receiver = t.notNil(receiver)
      if known.kind in {jkNode, jkNew}:
        let found = b.messages(b.headOf(known), op.why)
        t.checkHead(b, receiver, known)
        t.stack.add Operand(kind: jkFunc,
                            proto: b.protoIndex(found.proto, found.up))
      else:
        let fnKind =
          if known.kind == jkMap and op.why in ["size", "map_size"]: jkMapLenFn
          elif known.kind == jkStr and op.why == "byte_size": jkStrLenFn
          elif known.kind == jkStr and op.why == "starts_with?": jkStrStartsWithFn
          elif known.kind == jkStr and op.why == "ends_with?": jkStrEndsWithFn
          elif op.why in ["empty?", "map_empty?"]: jkEmptyFn
          else:
            case op.why
            of "size": jkSizeFn
            of "len": jkLenFn
            of "set": jkSetFn
            else: jkGetFn
        t.stack.add Operand(kind: fnKind)
      t.stack.add receiver
    of skForList: t.push(jkInt, imm(0))
    of skPresent:
      case t.stack[^1].kind
      of jkNil: discard t.stack.pop
      of jkNodeOrNil, jkNewOrNil:
        let absent = t.newLabel
        let kept = t.stack
        t.emit IrInst(op: irBrFalse, dst: -1, a: t.stack[^1].tested,
                      target: absent)
        t.stack[^1] = t.stack[^1].present
        jumpTo op.a
        t.emit IrInst(op: irLabel, dst: -1, target: absent)
        t.stack = kept
        discard t.stack.pop
      else:
        jumpTo op.a
        live = false
    of skFold: t.fold(op.bin, op.argc)
    of skRegionEnd:
      let value = t.stack.pop
      for i, known in b.variables:
        if known.output != jkNone:
          t.emit IrInst(op: irOutput, dst: -1, a: reg(t.locals[known.home][0]),
                        b: imm(JitResultWords + i))
      giveBack value
      live = false
    of skMake:
      let first = t.stack.len - op.names.len
      let known = stateAt(i)
      let typ = ownedValueFromBits(known[first - 1].sample)
      var wanted = Shape(typ: typ)
      var made = Operand(kind: jkNew)
      for field in typ.borrowedTypeFields:
        let at = op.names.find(field.name)
        if at < 0: continue
        wanted.keys.add field.nameKey
        wanted.fields.add known[first + at].plain
        t.checkHead(b, t.stack[first + at], known[first + at], field.typeExpr)
        made.parts.add t.stack[first + at].held
      made.shape = b.shapeFor(wanted)
      t.stack.setLen first - 1
      t.stack.add made
      t.settle t.stack.high
    of skRangeFn: t.stack.add Operand(kind: jkRangeFn)
    of skCallRange:
      if op.argc == 3: discard t.stack.pop
      let stop = t.stack.pop
      let first = t.stack.pop
      discard t.stack.pop
      # The stop moves down over `$range`; the start is already in its place.
      t.stack.add Operand(kind: jkRange, range: JitRange(step: op.step),
                          opnd: stop.opnd)
      t.push(jkInt, first.opnd)
      t.settle t.stack.high
      t.settle t.stack.high - 1
    of skRangeNext:
      if t.differs(stateAt(op.a)): reject "operands that change around a loop"
      if t.stack[^2].kind == jkList:
        t.settleAll
        let list = t.stack[^2].opnd
        let index = t.stack[^1].opnd
        let count = t.newReg(rcInt)
        t.emit IrInst(op: irSize, dst: count, a: list)
        t.emit IrInst(op: irBrNotCmp, cond: cLt, dst: -1, a: index,
                      b: reg(count), target: t.labels[op.a])
        live = t.readPath(b, fn.states[i].stack[^2],
                          Operand(kind: jkList, opnd: list),
                          [StackKind(kind: jkInt)], [index])
        if not live: continue
        let known = StackKind(kind: jkInt)
        assign(op.b, b.readKind(stateAt(i)[^2], known).kind)
        discard t.stack.pop
        discard t.stack.pop
        t.pushResult(jkInt, IrInst(op: irAdd, a: index, b: imm(1)))
        continue
      let over = t.stack[^2].range
      let cond =
        if over.step > 0: (if over.inclusive: cLe else: cLt)
        else: (if over.inclusive: cGe else: cGt)
      t.settleAll
      t.emit IrInst(op: irBrNotCmp, cond: cond, dst: -1, a: t.stack[^1].opnd,
                    b: t.stack[^2].opnd, target: t.labels[op.a])
      assign(op.b, StackKind(kind: jkInt))
      let current = t.stack.pop
      # A next value past int64 bails; the interpreter ends the loop there.
      t.pushResult(jkInt, IrInst(op: irAdd, a: current.opnd, b: imm(over.step)))
    of skRet:
      let value = t.stack.pop
      if fn.retDeclared == jkMixed: t.checkHead(b, value, stateAt(i)[^1], fn.retType)
      giveBack value
      live = false
    of skLoopExit:
      t.stack.setLen min(t.stack.len, fn.loopDepth[op.b])
      jumpTo op.a
      live = false
  # The constants, ahead of everything. A self tail call re-enters above them:
  # the register allocator does not see that edge, so a constant's register may
  # hold something else by the time of the call.
  var constants: seq[IrInst]
  for known in t.floats:
    constants.add IrInst(op: irFConst, dst: known.reg,
                         a: imm(cast[int64](known.bits)))
  t.ir.code = constants & t.ir.code
  t.ir

proc handedBack(b: Builder, shape: int, made: var seq[JitMade],
                scalars: bool): int =
  ## Describe an instance that leaves compiled code, for the VM to make.
  let source = b.shapes[shape]
  if source.copied:
    reject("returns an instance that may be a copy of another", false)
  var one = JitMade(typ: source.typ.bits)
  var inner = 0
  for i, field in source.fields:
    one.names.add source.keys[i].strVal
    var index = -1
    if field.kind in newKinds:
      # Two could be one and the same.
      inc inner
      if inner > 1: reject("returns an instance that holds two it made", false)
      index = b.handedBack(field.shape, made, scalars)
    elif scalars and field.kind notin {jkInt, jkFloat, jkBool, jkNil, jkStr,
                                       jkSym, jkChar}:
      # A frame's return does more for these than hand them over.
      reject("returns an instance that holds " & inWords(field.kind), false)
    one.fields.add (field.kind, index)
  made.add one
  made.high

proc finish(b: var Builder): JitUnit =
  ## Infer to a fixed point, then translate.
  b.changed = true
  while b.changed:
    b.changed = false
    var i = 0
    while i < b.instances.len:             # inferring may add instances
      b.inferOnce(i)
      inc i
  atChunk = nil
  for fn in b.instances:
    if (fn.mutatedSlots and fn.escapedSlots) != 0:
      reject "changes a field of an instance that may have another name"
    if fn.ret.kind == jkNone:
      let alwaysBails = fn.ops.len > 0 and fn.ops[0].kind == skBail
      reject((if b.reads and not alwaysBails:
                "the List or field it starts from is empty, so the " &
                "kinds of its values are not known"
              else: "never returns"), alwaysBails)
    if fn.ret.kind in newKinds:
      var ints, floats = 0
      for class in b.classesOf(fn.ret):
        if class == rcFloat: inc floats else: inc ints
      if ints > MaxIntResults or floats > MaxFloatResults:
        reject("returns an instance of more fields than registers hold", false)
  for i in 0 ..< b.instances.len: result.functions.add b.translate(i)
  result.deps = b.deps
  result.variables = b.variables
  result.reads = b.reads
  result.sends = b.sends
  result.writes = b.writes
  result.keys = b.keys
  result.checksArgs = b.instances[0].unchecked

proc buildUnit*(proto: FunctionProto, params: seq[JitKind],
                resolve: JitResolver, isBuiltin: JitBuiltinCheck,
                messages: JitMessages, fits: JitFits, names: JitNames, start = JitStart(),
                samples: seq[uint64] = @[],
                callbacks: seq[JitCallback] = @[]): JitUnit =
  ## `proto`, and every function it reaches, for arguments of these kinds; the
  ## first function is the entry. With `start.slots`, that entry is the loop
  ## header `start.ip` and `params` is ignored. Raises `JitReject`.
  atChunk = nil
  defer: atChunk = nil
  var b = Builder(resolve: resolve, isBuiltin: isBuiltin, messages: messages,
                  fitsType: fits, slotNamed: names)
  proc sampled(kinds: seq[JitKind], samples: seq[uint64]): seq[StackKind] =
    for i, kind in kinds:
      result.add StackKind(kind: kind, sample: (
        if i < samples.len and kind in heapKinds + bufferKinds: samples[i] else: 0))
  proc attachCallbacks(kinds: var seq[StackKind]) =
    for cb in callbacks:
      if cb.slot >= 0 and cb.slot < kinds.len and kinds[cb.slot].kind == jkFunc:
        kinds[cb.slot] = StackKind(kind: jkFunc,
                                   proto: b.protoIndex(cb.proto, cb.up))
  if start.slots.len > 0:
    if proto.protoCanExposeScope:
      reject "may expose its activation to a closure"
    if start.slots.len != proto.localNames.len: reject "locals out of step"
    var slotKinds = sampled(start.slots, start.samples)
    attachCallbacks(slotKinds)
    discard b.instanceFor(b.protoIndex(proto, 0, allowOptional = true),
                          slotKinds, start)
  else:
    for i, kind in params:
      if kind == jkFunc:
        var hasCb = false
        for cb in callbacks:
          if cb.slot == i:
            hasCb = true
            break
        if not hasCb: reject("an argument that is not a scalar", false)
      elif kind in {jkNone, jkMixed}:
        reject("an argument that is not a scalar", false)
    var paramKinds = sampled(params, samples)
    attachCallbacks(paramKinds)
    discard b.instanceFor(b.protoIndex(proto, 0), paramKinds, entry = true)
  result = b.finish()
  if result.functions[0].ret in newKinds:
    discard b.handedBack(b.instances[0].ret.shape, result.made,
                         scalars = start.slots.len == 0)
  # A frame's return does more for a heap value than hand it over.
  if start.slots.len == 0 and result.functions[0].ret in heapKinds + bufferKinds + {jkNodeOrNil}:
    reject("returns " & inWords(result.functions[0].ret), false)

proc buildRegion*(chunk: Chunk, first, stop: int, owner: FunctionProto,
                  whole: bool, resolve: JitResolver,
                  isBuiltin: JitBuiltinCheck, messages: JitMessages,
                  fits: JitFits, names: JitNames,
                  loopExit = false): JitUnit =
  ## The instructions `first ..< stop` of `chunk`, which leave one value (or
  ## none when `loopExit`), and every function they reach. `owner` is the
  ## function `chunk` is the body of, if it is one, and `whole` says that the
  ## instructions are all of it. Raises `JitReject`.
  atChunk = nil
  defer: atChunk = nil
  if loopExit and owner != nil and owner.protoCanExposeScope:
    reject "may expose its activation to a closure"
  var b = Builder(resolve: resolve, isBuiltin: isBuiltin, messages: messages,
                  fitsType: fits, slotNamed: names, owner: owner, whole: whole)
  let decoded = decodeRegion(chunk, first, stop, (if whole: owner else: nil),
                             resolve, b.variables, loopExit = loopExit)
  b.addRegion(decoded, loopExit = loopExit)
  result = b.finish()
  if result.functions[0].ret in newKinds:
    discard b.handedBack(b.instances[0].ret.shape, result.made, scalars = false)
