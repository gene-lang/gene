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

import std/strutils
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

  JitBuiltinCheck* = proc (chunk: Chunk, site: int, name: string): bool
    ## Whether the instruction at `site` gets the builtin it seems to: the
    ## operator `name`, `$range` when that is empty, or the function whose path
    ## it is, such as "$size".

  JitMessages* = proc (receiver: Value, name: string): JitRef
    ## The function a send of `name` to an instance reaches, if compiled code
    ## can call it, and in `value` the instance's type.

  JitRange* = object
    ## A range a loop is running over; its stop and next value are inputs. Or a
    ## List, itself an input with the next index.
    overList*: bool
    step*: int64
    inclusive*: bool

  JitDep* = object
    depth*, slot*: int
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
    variables*: seq[JitVariable]  ## of a region; word 1 on, in order
    reads*: bool             ## compiled for the values some object held
    sends*: bool             ## calls messages found by a type
    writes*: bool            ## writes to a Buffer
    checksArgs*: bool        ## the caller must check them against the
                             ## parameter types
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
    skCallOuter, skCallSelf
    skRet, skCheck, skDeclare, skLoopEnter, skLoopExit
    skRangeFn                ## `$range`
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
    skForget                 ## slots a ..< a + b start a new block undefined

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
    why: string              ## for skReject; else a variable's name
    blockId, ip: int32       ## the instruction it came from

  StackKind = object
    kind: JitKind
    proto: int               ## for jkFunc: index into `Builder.protos`
    range: JitRange          ## for jkRange
    sample: uint64           ## for a heap kind, an object like it; for jkInt
                             ## and jkStr the constant it is, or 0

  State = object
    reached: bool
    stack: seq[StackKind]
    surely, maybe: uint64    ## slots defined on every, on some path to here
    typed: uint64            ## slots whose type was declared on every path to here

  Instance = object
    ## One function for one combination of parameter kinds.
    proto: int
    params: seq[JitKind]
    slotSamples: seq[uint64]
    retSample: uint64
    unchecked: bool          ## has parameter types only the VM can check
    start: int               ## op index; above 0 for a loop header
    ops: seq[Op]
    isTarget: seq[bool]
    states: seq[State]
    slotKinds: seq[JitKind]
    declared: seq[JitKind]   ## jkNone when a slot has no declared type
    loopDepth: seq[int]      ## operand depth at each skLoopEnter
    ret, retDeclared: JitKind
    takesOver: bool          ## starts at a loop header
    isRegion: bool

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
    variables: seq[JitVariable]
    keys: seq[Value]
    changed: bool

const
  MaxInstances = 16
  MaxOps = 4000
  MaxSlots = 64
  MaxStack = 24
  MaxParams = 8
  opaqueKinds = {jkFunc, jkRangeFn, jkSizeFn, jkGetFn, jkLenFn, jkSqrtFn,
                 jkFloorFn, jkToIntFn, jkSetFn, jkRange}
  unplacedKinds = {jkFunc, jkRangeFn, jkSizeFn, jkGetFn, jkLenFn, jkSqrtFn,
                   jkFloorFn, jkToIntFn, jkSetFn, jkMixed, jkNone}
    ## Operands that are in no register.
  passableOps = {opLoadName, opLoadNativeFast,
    opCallName0, opCallName1, opCallNameN, opCallLocal0,
    opCallLocal1, opCallLocalN, opMakeList, opMakeMap,
    opApplySelector, opApplySelectorTop, opSetPath, opSetStaticPath,
    opResolveMessage, opSend, opPlaceSendReceiver, opNew, opForEach, opJumpIfAbsent}
    ## Instructions the JIT does not compile but that may lie on a path the
    ## compiled code never takes, such as before the loop it starts at. None can
    ## give anything else hold of the activation's scope: a closure made before
    ## the loop would go on reading locals that now change in registers.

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
  ## A builtin function of a number that is an instruction, or jkNone.
  case name
  of "math/sqrt": jkSqrtFn
  of "math/floor": jkFloorFn
  of "to_int": jkToIntFn
  else: jkNone

proc mathFnOf*(v: Value): JitKind =
  ## The same for a value, such as an imported `sqrt`.
  if v.kind == vkNativeFn and v.nativeImpl != nil: mathFn(v.nativeFnName)
  else: jkNone

proc inWords(kind: JitKind): string =
  case kind
  of jkInt: "an Int"
  of jkFloat: "a Float"
  of jkBool: "a Bool"
  of jkNil: "nil"
  of jkList: "a List"
  of jkMap: "a Map"
  of jkNode: "an instance"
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
    if made.kind in heapKinds: made.sample = held.value.bits
  made.declared = annotationKind(held.declared)
  d.variables.add made
  inc d.done.slots
  made.home

proc loadAround(d: var Decoder, depth, slot: int, name: string): Op =
  ## Read a variable around the region: a function is called where it is, and
  ## anything else is an input.
  let held = d.peek(depth, slot)
  if held.kind == jrkFunction or
      held.kind == jrkValue and mathFnOf(held.value) != jkNone:
    Op(kind: skLoadOuter, a: depth, b: slot, why: name)
  else:
    Op(kind: skLoad, a: d.variable(depth, slot, name), why: name)

proc decodeBlock(d: var Decoder, chunk: Chunk, frames: seq[int],
                 enclosing: seq[LoopTarget], first = 0, stop = -1) =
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
      if inst.flag: reject "a try with locals of its own"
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
      d.decodeBlock(inner, frames & first, loops)
    of opReturn, opReturnBareInt, opReturnIntAdd2:
      if inst.op == opReturnIntAdd2: binary ord(nfkAdd)
      if frames.len == 1 and d.region:
        # The add of a sum that is the region's value and the function's.
        if inst.op != opReturnIntAdd2 or i != ends - 1: reject "returns"
      elif frames.len == 1: emitOp Op(kind: skRet)
      else: jump(skJump, count)          # a block's value is left on the stack
    of opExplicitReturn:
      if d.region:
        if not d.whole: reject "returns from the function around it"
        emitOp Op(kind: skRegionEnd)
        continue
      emitOp Op(kind: skRet)
    of opReturnLocalIfIntLtConst, opReturnLocalIfIntLtImm:
      # Runs in place of itself and the four instructions after it.
      if frames.len > 1: reject "a return guard in a block"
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
      if frames.len > 1: reject "a recursion opcode in a block"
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
      if held(1): reject "calls a local function"
      outward(skCallOuter, 1, inst.intArg,
              ord(inst.op == opCallParentLocal1), inst.tail)
    of opCallOuterLocal0, opCallOuterLocal1:
      if held(inst.depth): reject "calls a local function"
      outward(skCallOuter, inst.depth, inst.intArg,
              ord(inst.op == opCallOuterLocal1), inst.tail)
    of opCall0, opCall1, opCall2, opCall:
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

proc decode(proto: FunctionProto): Decoded =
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
      proto.namedRest.len != 0 or proto.requiredPositional != proto.params.len:
    reject "optional, rest or named parameters"
  if proto.params.len > MaxParams: reject "too many parameters"
  if proto.localNames.len > MaxSlots: reject "too many locals"
  if proto.frameNeedsImplValidation: reject "declares implementations"
  if proto.positionalSlots.len != proto.params.len: reject "parameter layout"
  var d = Decoder(proto: proto, done: Decoded(slots: proto.localNames.len))
  d.decodeBlock(proto.chunk, @[0], @[])
  for (op, blockId, target) in d.fixes:
    if target < 0 or target >= d.at[blockId].len:
      reject "a jump out of the function"
    d.done.ops[op].a = d.at[blockId][target]
  for op in d.done.ops:
    if op.kind in {skLoad, skDefine, skRedefine, skSet} and
        (op.a < 0 or op.a >= d.done.slots):
      reject "a slot out of range"
  d.done.at = d.at[0]
  d.done

proc decodeRegion(chunk: Chunk, first, stop: int, whole: FunctionProto,
                  peek: JitResolver,
                  variables: var seq[JitVariable]): Decoded =
  var d = Decoder(region: true, whole: whole != nil, peek: peek)
  d.decodeBlock(chunk, @[0], @[], first, stop)
  if stop < chunk.instructions.len and chunk.instructions[stop].op == opPop or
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

proc join(a: var JitKind, b: JitKind): bool =
  ## Whether `a` changed.
  if b == jkNone or a == b or a == jkMixed: return false
  a = if a == jkNone: b else: jkMixed
  true

type Truth = enum
  tkUnknown, tkTested, tkFalse, tkTrue

proc truthOf(kind: JitKind): Truth =
  case kind
  of jkNone: tkUnknown
  of jkBool: tkTested
  of jkNil: tkFalse
  of jkInt, jkFloat, jkFunc, jkList, jkMap, jkNode, jkStr, bufferKinds: tkTrue
  of jkRangeFn, jkSizeFn, jkGetFn, jkLenFn, jkSqrtFn, jkFloorFn, jkToIntFn, jkSetFn,
     jkRange, jkMixed:
    reject("a test of a value of more than one kind", false)

proc isComparison(kind: NativeFastKind): bool =
  kind in {nfkLt, nfkGt, nfkLe, nfkGe, nfkEq, nfkNe}

proc binaryKind(op: NativeFastKind, a, b: JitKind): JitKind =
  if jkMixed in {a, b}: reject("arithmetic on a value of more than one kind", false)
  if ({a, b} * opaqueKinds) != {}: reject("an operator on a function", false)
  if op in {nfkEq, nfkNe}:
    if a == b and a in heapKinds + bufferKinds: reject("compares two of " & inWords(a), false)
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

proc protoIndex(b: var Builder, proto: FunctionProto, up: int): int =
  for i, known in b.protos:
    if cast[pointer](known) == cast[pointer](proto) and b.ups[i] == up:
      return i
  b.protos.add proto
  b.ups.add up
  b.decoded.add decode(proto)
  b.protos.high

proc instanceFor(b: var Builder, proto: int, params: seq[JitKind],
                 start = JitStart(), samples: seq[uint64] = @[],
                 entry = false): int =
  for i in 0 ..< b.instances.len:
    if start.slots.len == 0 and not b.instances[i].takesOver and
        not b.instances[i].isRegion and
        b.instances[i].proto == proto and b.instances[i].params == params:
      return i
  if b.instances.len >= MaxInstances: reject "too many functions in one unit"
  let source = b.protos[proto]
  var made = Instance(proto: proto, params: params, ops: b.decoded[proto].ops)
  made.states = newSeq[State](made.ops.len + 1)
  made.isTarget = newSeq[bool](made.ops.len + 1)
  made.slotKinds = newSeq[JitKind](b.decoded[proto].slots)
  made.declared = newSeq[JitKind](b.decoded[proto].slots)
  made.slotSamples = newSeq[uint64](b.decoded[proto].slots)
  var loops = 0
  for op in made.ops:
    if op.kind in {skJump, skBrFalse, skAnd, skOr, skLoopExit, skRangeNext,
                   skPresent}:
      made.isTarget[op.a] = true
    if op.kind == skLoopEnter: inc loops
  made.loopDepth = newSeq[int](loops)
  var defined = 0'u64
  for i, slot in source.positionalSlots:
    if slot < 0 or slot >= source.localNames.len: reject "parameter layout"
    let annotation =
      if source.hasParamTypes and i < source.paramTypes.len:
        annotationKind(source.paramTypes[i])
      else: jkNone
    if annotation == jkMixed:
      if entry: made.unchecked = true
      elif start.slots.len == 0:
        reject "calls a function with a parameter type the JIT cannot check"
    # Such a parameter takes no assignment: one that is declared jkMixed never
    # matches.
    made.declared[slot] = annotation
    if start.slots.len > 0: continue
    if annotation notin {jkNone, jkMixed} and params[i] != annotation:
      reject("an argument that does not match its annotation", false)
    made.slotKinds[slot] = params[i]
    if i < samples.len: made.slotSamples[slot] = samples[i]
    defined = defined or (1'u64 shl slot)
  if start.slots.len > 0:
    made.takesOver = true
    made.start = b.decoded[proto].at[start.ip]
    made.isTarget[made.start] = true
    for slot, kind in start.slots:
      made.slotKinds[slot] = kind
      if slot < start.samples.len: made.slotSamples[slot] = start.samples[slot]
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
        if wanted == jkMixed: reject "a local's type the JIT does not know"
        if wanted != jkNone: made.declared[op.a] = wanted
  made.states[made.start].reached = true
  made.states[made.start].surely = defined
  made.states[made.start].maybe = defined
  if source.hasReturnType:
    # `: Nil` discards the body's value.
    made.retDeclared =
      if source.returnType.kind == vkSymbol and source.returnType.symVal == "Nil":
        jkNil
      else: annotationKind(source.returnType)
    if made.retDeclared == jkMixed:
      if not source.returnBoundaryRedundant:
        reject "a return type the JIT does not know"
      made.retDeclared = jkNone
    made.ret = made.retDeclared
  b.instances.add made
  b.changed = true
  b.instances.high

proc addRegion(b: var Builder, decoded: Decoded) =
  ## The region's own instance: its variables are the slots, on entry holding
  ## what they hold now.
  b.protos.add FunctionProto(name: "$jit")
  b.ups.add 0
  b.decoded.add decoded
  var made = Instance(isRegion: true, ops: decoded.ops)
  made.states = newSeq[State](made.ops.len + 1)
  made.isTarget = newSeq[bool](made.ops.len + 1)
  made.slotKinds = newSeq[JitKind](decoded.slots)
  made.declared = newSeq[JitKind](decoded.slots)
  made.slotSamples = newSeq[uint64](decoded.slots)
  var loops = 0
  for op in made.ops:
    if op.kind in {skJump, skBrFalse, skAnd, skOr, skLoopExit, skRangeNext,
                   skPresent}:
      made.isTarget[op.a] = true
    if op.kind == skLoopEnter: inc loops
  made.loopDepth = newSeq[int](loops)
  var defined = 0'u64
  for known in b.variables:
    made.slotKinds[known.home] = known.kind
    made.slotSamples[known.home] = known.sample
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

proc needBuiltin(b: var Builder, chunk: Chunk, site: int, name: string) =
  ## Every use in a unit reads the same binding, so one check stands for all.
  for dep in b.deps:
    if dep.chunk != nil and dep.name == name: return
  if not b.isBuiltin(chunk, site, name):
    reject((if name.len == 0: "$range"
            elif name[0] == '$': name
            else: "`" & name & "`") &
           " is not the builtin")
  b.deps.add JitDep(chunk: chunk, slot: site, name: name)

proc outerKind(b: var Builder, op: Op, up: int): StackKind =
  ## What `op` reads, in a function defined `up` scopes above the unit's.
  let found = b.outerRef(up + op.a, op.b, op.why)
  if found.kind == jrkFunction:
    StackKind(kind: jkFunc, proto: b.protoIndex(found.proto, found.up))
  elif mathFnOf(found.value) != jkNone: StackKind(kind: mathFnOf(found.value))
  else:
    let kind = kindOf(found.value)
    # A guard holds the slot to this very value, so a Str or an Int is a
    # constant here.
    StackKind(kind: kind, sample: (
      if kind in heapKinds + {jkStr, jkInt}: found.value.bits else: 0))

proc callKind(b: var Builder, proto: int, args: openArray[StackKind]): StackKind =
  if args.len != b.protos[proto].params.len:
    reject("a call with the wrong number of arguments", false)
  var kinds: seq[JitKind]
  var samples: seq[uint64]
  for arg in args:
    if arg.kind == jkNone: return StackKind()     # not inferred yet
    if arg.kind in opaqueKinds + {jkMixed}:
      reject("passes a value the JIT does not hold, or one of several kinds", false)
    kinds.add arg.kind
    # A callee is compiled once for these kinds, whatever the constants.
    samples.add(if arg.kind in heapKinds: arg.sample else: 0)
  let callee = b.instanceFor(proto, kinds, samples = samples)
  if b.instances[callee].unchecked:
    reject "calls a function with a parameter type the JIT cannot check"
  StackKind(kind: b.instances[callee].ret, sample: b.instances[callee].retSample)

proc sampleKind(b: var Builder, held: Value, what: string): StackKind =
  let kind = kindOf(held)
  if kind == jkMixed:
    reject("reads " & what & ", which is " & inWords(held), false)
  StackKind(kind: kind, sample: (if kind in heapKinds: held.bits else: 0))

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
  if base.kind in bufferKinds:
    if key.kind != jkInt: reject("reads an item by something other than an Int", false)
    result.kind.kind = itemKind(base.kind)
    return
  b.reads = true
  if base.kind in heapKinds and base.sample == 0: return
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
  of jkMap, jkNode:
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
  if fn.retSample == 0 and got.sample != 0 and kind in heapKinds:
    fn.retSample = got.sample
    b.changed = true
  if join(fn.ret, kind): b.changed = true
  if fn.ret == jkMixed:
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
    let kind = fn.slotKinds[known.home]
    if kind == jkMixed:
      reject(spoken(known.name) & " holds values of more than one kind", false)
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
          else:
            if join(old.stack[i].kind, st.stack[i].kind): changed = true
            # Any sample of a heap kind serves; a constant has to be the same.
            if old.stack[i].kind in heapKinds:
              if old.stack[i].sample == 0 and st.stack[i].sample != 0:
                old.stack[i].sample = st.stack[i].sample
                changed = true
            elif old.stack[i].kind notin opaqueKinds and
                old.stack[i].sample != 0 and
                old.stack[i].sample != st.stack[i].sample:
              old.stack[i].sample = 0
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
        st.stack.add StackKind(kind: kind.kind, sample: (
          if kind.kind in heapKinds: kind.sample else: 0))
    case op.kind
    of skNop: discard
    of skReject: reject op.why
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
        sample: (if kind in {jkInt, jkStr}: op.value.bits else: 0))
    of skLoad:
      if (st.surely and bit) == 0: reject "a local that may be undefined"
      if fn.isRegion and fn.slotKinds[op.a] == jkMixed:
        for known in b.variables:
          if known.home == op.a and known.what.len > 0:
            reject("reads " & spoken(known.name) & ", which is " & known.what,
                   false)
        reject("reads a variable that holds values of more than one kind", false)
      st.stack.add StackKind(kind: fn.slotKinds[op.a],
                             sample: fn.slotSamples[op.a])
    of skDefine, skRedefine, skSet:
      if op.kind == skDefine and (st.maybe and bit) != 0:
        reject "a local that may be defined twice"
      if op.kind == skSet and (st.surely and bit) == 0:
        reject "a local that may be undefined"
      if st.stack.len == 0: reject "an operand stack underflow"
      let kind = st.stack[^1].kind
      if kind in opaqueKinds:
        reject("a variable that holds a function", false)
      let declared = fn.declared[op.a]
      if declared != jkNone and kind notin {jkNone, declared}:
        reject("a store that does not match its declared type", false)
      if fn.slotSamples[op.a] == 0 and kind in heapKinds and
          st.stack[^1].sample != 0:
        fn.slotSamples[op.a] = st.stack[^1].sample
        b.changed = true
      if join(fn.slotKinds[op.a], kind): b.changed = true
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
      let receiver = pop()
      case receiver.kind
      of jkNone: falls = false
      of jkNode:
        b.reads = true
        b.sends = true
        if receiver.sample == 0: reject("sends ." & op.why, false)
        let found = b.messages(ownedValueFromBits(receiver.sample), op.why)
        if found.kind != jrkFunction:
          reject("sends ." & op.why & ", which the JIT cannot call", false)
        st.stack.add StackKind(kind: jkFunc,
                               proto: b.protoIndex(found.proto, found.up))
        st.stack.add receiver
      of jkList, jkMap:
        # Messages of the built-in types never change.
        if op.why == "size" and receiver.kind == jkList: push jkSizeFn
        elif op.why == "get": push jkGetFn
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
      b.needBuiltin(op.chunk, op.a, "$size")
      push jkSizeFn
    of skMathFn:
      b.needBuiltin(op.chunk, op.a, "$" & op.why)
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
      if kind notin {jkNone, jkNil}: flow(op.a, st)
      falls = kind == jkNil
      discard pop()
    of skFold:
      b.needBuiltin(op.chunk, op.a, op.why)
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
      let kind = pop().kind
      if kind in opaqueKinds: reject("its value is a function", false)
      if kind == jkMixed: reject("its value is of more than one kind", false)
      if join(fn.ret, kind): b.changed = true
      # A function's body can end in several places.
      if fn.ret == jkMixed: reject("its value is of more than one kind", false)
      b.handBack(index, st)
      falls = false
    of skLoadOuter: st.stack.add b.outerKind(op, b.ups[fn.proto])
    of skCallOuter, skCallSelf, skCallStack:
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
      if callee.kind in {jkSqrtFn, jkFloorFn, jkToIntFn}:
        if args.len != 1: reject "calls a function of a number with more than one"
        case args[0].kind
        of jkNone: continue
        of jkInt, jkFloat:
          push (case callee.kind
                of jkSqrtFn: jkFloat
                of jkToIntFn: jkInt
                else: args[0].kind)
        else: reject("arithmetic on " & inWords(args[0].kind), false)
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
      let kind = b.callKind(callee.proto, args)
      called kind
    of skRangeFn:
      b.needBuiltin(op.chunk, op.a, "")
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
      if fn.declared[op.b] notin {jkNone, item.kind}:
        reject("a store that does not match its declared type", false)
      if fn.slotSamples[op.b] == 0 and item.sample != 0:
        fn.slotSamples[op.b] = item.sample
        b.changed = true
      if join(fn.slotKinds[op.b], item.kind): b.changed = true
      st.stack[^1].sample = 0
      st.surely = st.surely or (1'u64 shl op.b)
      st.maybe = st.maybe or (1'u64 shl op.b)
    of skRet:
      b.noteReturn(index, pop())
      falls = false
    of skCheck:
      let wanted = annotationKind(op.value)
      if wanted == jkMixed: reject "a local's type the JIT does not know"
      if st.stack.len == 0: reject "an operand stack underflow"
      if wanted != jkNone and st.stack[^1].kind notin {jkNone, wanted}:
        reject("a value that does not match its declared type", false)
    of skDeclare:
      st.typed = st.typed or (1'u64 shl op.a)
      let wanted = annotationKind(op.value)
      if wanted == jkMixed: reject "a local's type the JIT does not know"
      if wanted != jkNone:
        if fn.slotKinds[op.a] notin {jkNone, wanted}:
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

  Translator = object
    ir: IrFunction
    stack: seq[Operand]
    locals: seq[VReg]
    temps: array[RegClass, seq[VReg]]       ## by operand depth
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

proc settle(t: var Translator, at: int) =
  ## Put the operand at stack position `at` in its own register.
  let entry = t.stack[at]
  if entry.kind in unplacedKinds: return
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

proc store(t: var Translator, slot: int) =
  ## Assign the top of the stack to a local; the value stays on the stack.
  let local = t.locals[slot]
  let top = t.stack.high
  if t.stack[top].kind in {jkMixed, jkNone}: return   # never read
  if t.stack[top].opnd.kind == okReg and t.stack[top].opnd.reg == local: return
  var aliased = false
  for at in 0 ..< top:
    if t.stack[at].opnd.kind == okReg and t.stack[at].opnd.reg == local:
      aliased = true
      t.settle at
  let value = t.stack[top].opnd
  if not aliased and value.kind == okReg and t.ir.code.len > 0 and
      t.ir.code[^1].op in irDefs and t.ir.code[^1].dst == value.reg and
      value.reg == t.temp(top, t.ir.classes[local]):
    t.ir.code[^1].dst = local                         # compute it there
  else:
    t.emit IrInst(op: irMov, dst: local, a: value)
  t.stack[top].opnd = reg(local)

proc readPath(t: var Translator, b: var Builder, base: StackKind, held: Opnd,
              keys: openArray[StackKind], indexes: openArray[Opnd]) =
  ## Push what is read from `held`, a value like `base`, through `keys`; or
  ## end in an irBail where the sample has nothing.
  var current = base
  var source = held
  for at, given in keys:
    let key = b.asName(given)
    let next = b.readKind(current, key)
    if next.absent:
      t.emit IrInst(op: irNoField, dst: -1, a: source, heap: jkMap, key: key.sample)
      if at < keys.high: t.emit IrInst(op: irBail, dst: -1)
      else: t.push(jkNil, imm(0))
      return
    if next.kind.kind == jkNone:
      t.emit IrInst(op: irBail, dst: -1)
      return
    if current.kind in bufferKinds:
      t.pushResult(next.kind.kind, IrInst(op: irBufItem, a: source,
                                          b: indexes[at], heap: current.kind))
      return
    let raw = t.newReg(rcInt)
    if current.kind == jkList:
      t.emit IrInst(op: irItem, dst: raw, a: source, b: indexes[at])
    else:
      t.emit IrInst(op: irField, dst: raw, a: source, heap: current.kind,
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
        source = reg(checked)

proc branchFalse(t: var Translator, label: int32) =
  ## Pop a Bool and go to `label` when it is false.
  let cond = t.stack.pop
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
  var t = Translator(ir: IrFunction(name: source.name, ret: fn.ret))
  for kind in fn.slotKinds: t.locals.add t.newReg(classOf(kind))
  for i, slot in source.positionalSlots:
    if fn.takesOver: break
    if classOf(fn.params[i]) != t.ir.classes[t.locals[slot]]:
      reject("a parameter assigned another kind", false)
    t.ir.params.add t.locals[slot]
  t.labels = newSeq[int32](fn.ops.len + 1)
  for i in 0 ..< fn.ops.len:
    if fn.isTarget[i]:
      t.labels[i] = int32(t.ir.labels)
      inc t.ir.labels
  template enter(target: int) =
    ## The stack every path to `target` agrees on.
    t.stack.setLen 0
    for at, entry in fn.states[target].stack:
      var made = Operand(kind: entry.kind, proto: entry.proto, range: entry.range)
      if entry.kind notin unplacedKinds:
        made.opnd = reg(t.temp(at, classOf(entry.kind)))
      t.stack.add made
  var live = true
  if fn.isRegion:
    for i, known in b.variables:
      if known.kind notin {jkNone, jkMixed} and
          classOf(known.kind) == t.ir.classes[t.locals[known.home]]:
        t.emit IrInst(op: irInput, dst: t.locals[known.home], a: imm(i + 1))
  if fn.takesOver:
    for slot, kind in fn.params:           # the locals, by slot
      if kind in {jkNone, jkMixed}: continue
      if classOf(kind) != t.ir.classes[t.locals[slot]]: continue  # never read
      t.emit IrInst(op: irInput, dst: t.locals[slot], a: imm(slot))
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
      if live: t.settleAll
      t.emit IrInst(op: irLabel, target: t.labels[i])
      enter i
    live = true
    case op.kind
    of skReject: reject op.why
    of skNop, skLoopEnter, skCheck, skDeclare, skForget: discard
    of skConst:
      case kindOf(op.value)
      # The chunk this constant is in lives as long as its code.
      of jkStr: t.push(jkStr, imm(cast[int64](op.value.bits)))
      of jkInt: t.push(jkInt, imm(op.value.smallIntVal))
      of jkFloat: t.push(jkFloat, t.floatConst(op.value.floatVal))
      of jkBool: t.push(jkBool, imm(ord(op.value.boolVal)))
      else: t.push(jkNil, imm(0))
    of skLoad:
      let kind = fn.slotKinds[op.a]
      if kind == jkNone: reject("a local of no known kind", false)
      t.push(kind, reg(t.locals[op.a]))
    of skDefine, skRedefine, skSet:
      if fn.slotKinds[op.a] != jkMixed: t.store op.a
    of skPop: discard t.stack.pop
    of skBin: t.binary op.bin
    of skNot:
      let value = t.stack.pop
      case truthOf(value.kind)
      of tkFalse: t.push(jkBool, imm(1))
      of tkTrue: t.push(jkBool, imm(0))
      else:
        t.pushResult(jkBool, IrInst(op: irCmp, cond: cEq, a: value.opnd, b: imm(0)))
    of skJump:
      t.settleAll
      t.emit IrInst(op: irJmp, target: t.labels[op.a])
      live = false
    of skBrFalse:
      case truthOf(t.stack[^1].kind)
      of tkFalse:
        discard t.stack.pop
        t.settleAll
        t.emit IrInst(op: irJmp, target: t.labels[op.a])
        live = false
      of tkTrue: discard t.stack.pop
      else: t.branchFalse t.labels[op.a]
    of skAnd, skOr:
      let truth = truthOf(t.stack[^1].kind)
      let keeps = if op.kind == skAnd: tkFalse else: tkTrue
      if truth == tkTested:
        t.settleAll
        t.emit IrInst(op: (if op.kind == skAnd: irBrFalse else: irBrTrue),
                      a: t.stack[^1].opnd, target: t.labels[op.a])
        discard t.stack.pop
      elif truth == keeps:
        t.settleAll
        t.emit IrInst(op: irJmp, target: t.labels[op.a])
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
      else:
        case kindOf(found.value)
        of jkInt: t.push(jkInt, imm(found.value.smallIntVal))
        of jkFloat: t.push(jkFloat, t.floatConst(found.value.floatVal))
        of jkBool: t.push(jkBool, imm(ord(found.value.boolVal)))
        of jkNil: t.push(jkNil, imm(0))
        # The guard on the slot also says that the object is still alive.
        else: t.push(kindOf(found.value), imm(cast[int64](found.value.bits)))
    of skCallOuter, skCallSelf, skCallStack:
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
      if math in {jkSqrtFn, jkFloorFn, jkToIntFn}:
        let given = t.stack.pop
        if op.kind == skCallStack: discard t.stack.pop
        if math != jkSqrtFn and given.kind == jkInt: t.push(jkInt, given.opnd)
        elif math == jkToIntFn:
          t.pushResult(jkInt, IrInst(op: irFloatToInt, a: given.opnd))
        else:
          let value = t.asFloat(given, t.stack.len)
          t.pushResult(jkFloat, IrInst(
            op: (if math == jkSqrtFn: irFSqrt else: irFFloor), a: value))
        continue
      if op.kind == skCallStack and t.stack[first - 1].kind == jkGetFn:
        let known = fn.states[i].stack
        let key = t.stack.pop
        let list = t.stack.pop
        discard t.stack.pop
        t.readPath(b, known[first], list.opnd, [known[first + 1]], [key.opnd])
        live = t.ir.code[^1].op != irBail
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
      var kinds: seq[JitKind]
      for at in first ..< t.stack.len:
        args.add t.stack[at].opnd
        kinds.add t.stack[at].kind
      t.stack.setLen first
      let proto =
        case op.kind
        of skCallSelf:
          if fn.isRegion: b.protoIndex(b.owner, 1) else: fn.proto
        of skCallOuter: b.outerKind(op, b.ups[fn.proto]).proto
        else: t.stack.pop.proto
      let callee = b.instanceFor(proto, kinds)
      let kind = b.instances[callee].ret
      if op.tail and kind == fn.ret:
        t.emit IrInst(op: irTailCall, dst: -1, callee: int32(callee), args: args)
        live = false
      else:
        # Operands still in a local's register stay valid: a callee has its own.
        t.pushResult(kind, IrInst(op: irCall, callee: int32(callee), args: args))
        if op.tail:                       # a `: Nil` function drops the value
          t.emit IrInst(op: irRet, dst: -1, a: imm(0))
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
      t.readPath(b, known[t.stack.len], base.opnd, keys, indexes)
      live = t.ir.code[^1].op != irBail
    of skSizeFn: t.stack.add Operand(kind: jkSizeFn)
    of skMathFn: t.stack.add Operand(kind: mathFn(op.why))
    of skSend:
      let receiver = t.stack.pop
      let known = fn.states[i].stack[^1]
      if known.kind == jkNode:
        let instance = ownedValueFromBits(known.sample)
        let found = b.messages(instance, op.why)
        t.emit IrInst(op: irCheckType, dst: -1, a: receiver.opnd,
                      key: found.value.bits)
        t.stack.add Operand(kind: jkFunc,
                            proto: b.protoIndex(found.proto, found.up))
      else:
        t.stack.add Operand(kind: (case op.why
                                   of "size": jkSizeFn
                                   of "len": jkLenFn
                                   of "set": jkSetFn
                                   else: jkGetFn))
      t.stack.add receiver
    of skForList: t.push(jkInt, imm(0))
    of skPresent:
      if t.stack[^1].kind == jkNil: discard t.stack.pop
      else:
        t.settleAll
        t.emit IrInst(op: irJmp, target: t.labels[op.a])
        live = false
    of skFold: t.fold(op.bin, op.argc)
    of skRegionEnd:
      let value = t.stack.pop
      for i, known in b.variables:
        if known.output != jkNone:
          t.emit IrInst(op: irOutput, dst: -1, a: reg(t.locals[known.home]),
                        b: imm(i + 1))
      t.emit IrInst(op: irRet, dst: -1, a: value.opnd)
      live = false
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
      if t.stack[^2].kind == jkList:
        t.settleAll
        let list = t.stack[^2].opnd
        let index = t.stack[^1].opnd
        let count = t.newReg(rcInt)
        t.emit IrInst(op: irSize, dst: count, a: list)
        t.emit IrInst(op: irBrNotCmp, cond: cLt, dst: -1, a: index,
                      b: reg(count), target: t.labels[op.a])
        t.readPath(b, fn.states[i].stack[^2], list, [StackKind(kind: jkInt)],
                   [index])
        if t.ir.code[^1].op == irBail:
          live = false
          continue
        if fn.slotKinds[op.b] != jkMixed: t.store op.b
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
      t.store op.b
      let current = t.stack.pop
      # A next value past int64 bails; the interpreter ends the loop there.
      t.pushResult(jkInt, IrInst(op: irAdd, a: current.opnd, b: imm(over.step)))
    of skRet:
      let value = t.stack.pop
      t.emit IrInst(op: irRet, dst: -1,
                    a: (if fn.ret == jkNil: imm(0) else: value.opnd))
      live = false
    of skLoopExit:
      t.stack.setLen min(t.stack.len, fn.loopDepth[op.b])
      t.settleAll
      t.emit IrInst(op: irJmp, target: t.labels[op.a])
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
    if fn.ret == jkNone:
      reject((if b.reads: "the List or field it starts from is empty, so the " &
                "kinds of its values are not known"
              else: "never returns"), false)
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
                messages: JitMessages, start = JitStart(),
                samples: seq[uint64] = @[]): JitUnit =
  ## `proto`, and every function it reaches, for arguments of these kinds; the
  ## first function is the entry. With `start.slots`, that entry is the loop
  ## header `start.ip` and `params` is ignored. Raises `JitReject`.
  atChunk = nil
  defer: atChunk = nil
  var b = Builder(resolve: resolve, isBuiltin: isBuiltin, messages: messages)
  if start.slots.len > 0:
    if start.slots.len != proto.localNames.len: reject "locals out of step"
    discard b.instanceFor(b.protoIndex(proto, 0), start.slots, start)
  else:
    for kind in params:
      if kind in {jkNone, jkMixed, jkFunc}:
        reject("an argument that is not a scalar", false)
    discard b.instanceFor(b.protoIndex(proto, 0), params, samples = samples,
                          entry = true)
  result = b.finish()
  # A frame's return does more for a heap value than hand it over.
  if start.slots.len == 0 and result.functions[0].ret in heapKinds + bufferKinds:
    reject("returns " & inWords(result.functions[0].ret), false)

proc buildRegion*(chunk: Chunk, first, stop: int, owner: FunctionProto,
                  whole: bool, resolve: JitResolver,
                  isBuiltin: JitBuiltinCheck, messages: JitMessages): JitUnit =
  ## The instructions `first ..< stop` of `chunk`, which leave one value, and
  ## every function they reach. `owner` is the function `chunk` is the body of,
  ## if it is one, and `whole` says that the instructions are all of it. Raises `JitReject`.
  atChunk = nil
  defer: atChunk = nil
  var b = Builder(resolve: resolve, isBuiltin: isBuiltin, messages: messages,
                  owner: owner, whole: whole)
  let decoded = decodeRegion(chunk, first, stop, (if whole: owner else: nil),
                             resolve, b.variables)
  b.addRegion(decoded)
  b.finish()
