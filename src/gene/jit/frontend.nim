## From Gene bytecode to `ir`: decides whether a function can be compiled,
## infers the kind of every value in it, and translates it.
##
## 1. `decode` rewrites the bytecode, fused instructions included, into a small
##    set of stack operations. Any instruction outside that set, and so
##    anything with a side effect, rejects the function for good.
## 2. `infer` runs those operations over `JitKind`s until nothing changes.
##    Parameter kinds come from the arguments of the call that asked for the
##    compile, so an unannotated function compiles as well as an annotated one.
##    A callee is inferred with the kinds it is passed, once per combination.
## 3. `translate` emits `ir`, with every operand's kind known.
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
    value*: Value
    declared*: Value         ## the slot's declared type, or nil

  JitResolver* = proc (depth, slot: int): JitRef
    ## Reads a slot `depth` scopes above the unit's: the defining scope of the
    ## function being compiled, or the scope a region runs in.

  JitBuiltinCheck* = proc (chunk: Chunk, site: int, name: string): bool
    ## Whether the instruction at `site` gets the builtin it seems to: the
    ## operator `name`, or `$range` when that is empty.

  JitRange* = object
    ## A range a loop is running over; its stop and next value are inputs.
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

  JitStart* = object
    ## Where compiled code takes over a running activation.
    ip*: int                 ## a loop header
    slots*: seq[JitKind]     ## by local: jkNone where undefined, jkMixed where
                             ## the value is not a scalar
    ranges*: seq[JitRange]   ## of the `for` loops it is in, outermost first:
                             ## all the operand stack holds there

  OpKind = enum
    skNop, skConst, skLoad, skDefine, skRedefine, skSet, skPop, skBin, skNot
    skJump, skBrFalse, skAnd, skOr, skLoadOuter
    skCallStack              ## the callee is below its arguments
    skCallOuter, skCallSelf
    skRet, skCheck, skDeclare, skLoopEnter, skLoopExit
    skRangeFn                ## `$range`
    skCallRange              ## start stop [step] -> range, next value
    skRangeNext              ## bind slot `b` to the next value, or go to `a`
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
    why: string              ## for skReject; else a variable's name
    blockId, ip: int32       ## the instruction it came from

  StackKind = object
    kind: JitKind
    proto: int               ## for jkFunc: index into `Builder.protos`
    range: JitRange          ## for jkRange

  State = object
    reached: bool
    stack: seq[StackKind]
    surely, maybe: uint64    ## slots defined on every, on some path to here

  Instance = object
    ## One function for one combination of parameter kinds.
    proto: int
    params: seq[JitKind]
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
    variables: seq[JitVariable]
    changed: bool

const
  MaxInstances = 16
  MaxOps = 4000
  MaxSlots = 64
  MaxStack = 24
  MaxParams = 8
  opaqueKinds = {jkFunc, jkRangeFn, jkRange}
  passableOps = {opLoadName, opLoadNativeFast,
    opLoadLocalField, opCallName0, opCallName1, opCallNameN, opCallLocal0,
    opCallLocal1, opCallLocalN, opMakeList, opMakeMap, opMakeSelector,
    opApplySelector, opApplySelectorTop, opGetPath, opSetPath, opSetStaticPath,
    opResolveMessage, opSend, opSendLocal, opSendOuterLocal,
    opPlaceSendReceiver, opNew, opForEach,
    opJumpIfPresentOrPop, opJumpIfAbsent}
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
     opMakeSelector: "reads a field or an item"
  of opSetPath, opSetStaticPath: "changes a field or an item"
  of opResolveMessage, opSend: "sends ." & inst.name
  of opSendLocal, opSendOuterLocal: "sends ." & chunk.instructions[at + 1].name
  of opForEach: "loops over something other than a plain $range"
  of opTry: "uses try"
  of opMatch, opMatchBind, opMatchBindReplace: "uses match"
  of opFail, opPanic: "raises an error"
  of opAwait, opSpawn, opTaskScope, opSupervisor: "uses tasks"
  of opYield: "yields"
  of opJumpIfPresentOrPop, opJumpIfAbsent: "uses ?? or an optional send"
  else: "uses " & $inst.op

proc kindOf*(v: Value): JitKind =
  ## The kind compiled code can hold `v` as, or jkMixed.
  case v.kind
  of vkInt: (if v.isSmallInt: jkInt else: jkMixed)
  of vkFloat: jkFloat
  of vkBool: jkBool
  of vkNil: jkNil
  else: jkMixed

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
  made.declared = annotationKind(held.declared)
  d.variables.add made
  inc d.done.slots
  made.home

proc loadAround(d: var Decoder, depth, slot: int, name: string): Op =
  ## Read a variable around the region: a function is called where it is, and
  ## anything else is an input.
  if d.peek(depth, slot).kind == jrkFunction:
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
    if inst.op in passableOps:
      emitOp Op(kind: skReject, why: chunk.activity(i))
      continue
    while loops.len > 0 and loops[^1].blockId == blockId and i >= loops[^1].stop:
      discard loops.pop
    case inst.op
    of opNoop, opLoopLeave, opJitRegion: emitOp Op(kind: skNop)
    of opPushConst: emitOp Op(kind: skConst, value: constant(inst.intArg))
    of opLoadLocal, opLoadLocalFast, opCompareLocalsJumpIfFalse:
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
    of opLoadOuterLocal:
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
      else:
        emitOp Op(kind: skReject, why: chunk.activity(i))
    of opForInlineBegin:
      if makesRange(i - 1): emitOp Op(kind: skNop)
      else: emitOp Op(kind: skReject, why: "a for loop over a collection")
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
  of jkInt, jkFloat, jkFunc: tkTrue
  of jkRangeFn, jkRange, jkMixed:
    reject("a test of a value of more than one kind", false)

proc isComparison(kind: NativeFastKind): bool =
  kind in {nfkLt, nfkGt, nfkLe, nfkGe, nfkEq, nfkNe}

proc binaryKind(op: NativeFastKind, a, b: JitKind): JitKind =
  if jkMixed in {a, b}: reject("arithmetic on a value of more than one kind", false)
  if ({a, b} * opaqueKinds) != {}: reject("arithmetic on a function", false)
  if op in {nfkEq, nfkNe}: return jkBool
  if jkNone in {a, b}: return (if op.isComparison: jkBool else: jkNone)
  if a notin {jkInt, jkFloat} or b notin {jkInt, jkFloat}:
    reject("arithmetic on a value that is not a number", false)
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
                 start = JitStart()): int =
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
  var loops = 0
  for op in made.ops:
    if op.kind in {skJump, skBrFalse, skAnd, skOr, skLoopExit, skRangeNext}:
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
    if annotation == jkMixed: reject "a parameter type the JIT does not know"
    made.declared[slot] = annotation
    if start.slots.len > 0: continue
    if annotation != jkNone and params[i] != annotation:
      reject("an argument that does not match its annotation", false)
    made.slotKinds[slot] = params[i]
    defined = defined or (1'u64 shl slot)
  if start.slots.len > 0:
    made.takesOver = true
    made.start = b.decoded[proto].at[start.ip]
    made.isTarget[made.start] = true
    for slot, kind in start.slots:
      made.slotKinds[slot] = kind
      if kind != jkNone: defined = defined or (1'u64 shl slot)
    var stack: seq[StackKind]
    for r in start.ranges:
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
  var loops = 0
  for op in made.ops:
    if op.kind in {skJump, skBrFalse, skAnd, skOr, skLoopExit, skRangeNext}:
      made.isTarget[op.a] = true
    if op.kind == skLoopEnter: inc loops
  made.loopDepth = newSeq[int](loops)
  var defined = 0'u64
  for known in b.variables:
    made.slotKinds[known.home] = known.kind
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
    reject((if name.len > 0: "`" & name & "`" else: "$range") &
           " is not the builtin")
  b.deps.add JitDep(chunk: chunk, slot: site, name: name)

proc outerKind(b: var Builder, op: Op, up: int): StackKind =
  ## What `op` reads, in a function defined `up` scopes above the unit's.
  let found = b.outerRef(up + op.a, op.b, op.why)
  if found.kind == jrkFunction:
    StackKind(kind: jkFunc, proto: b.protoIndex(found.proto, found.up))
  else:
    StackKind(kind: kindOf(found.value))

proc callKind(b: var Builder, proto: int, args: openArray[StackKind]): JitKind =
  if args.len != b.protos[proto].params.len:
    reject("a call with the wrong number of arguments", false)
  var kinds: seq[JitKind]
  for arg in args:
    if arg.kind == jkNone: return jkNone     # not inferred yet
    if arg.kind in opaqueKinds + {jkMixed}:
      reject("an argument that is not one kind of scalar", false)
    kinds.add arg.kind
  b.instances[b.instanceFor(proto, kinds)].ret

proc noteReturn(b: var Builder, index: int, kind: JitKind) =
  template fn: untyped = b.instances[index]
  if kind in opaqueKinds: reject("returns a function", false)
  if kind == jkMixed: reject("returns more than one kind", false)
  if fn.retDeclared == jkNil: return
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
          elif join(old.stack[i].kind, st.stack[i].kind):
            changed = true
        let surely = old.surely and st.surely
        let maybe = old.maybe or st.maybe
        if surely != old.surely or maybe != old.maybe:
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
    template push(k: JitKind) = st.stack.add StackKind(kind: k)
    if st.stack.len > MaxStack: reject "a deep operand stack"
    let bit = if op.kind in {skLoad, skDefine, skRedefine, skSet}:
                1'u64 shl op.a
              else: 0'u64
    var falls = true
    template called(kind: JitKind) =
      if op.tail:
        # The frame is replaced: the callee's result is this one's.
        b.noteReturn(index, kind)
        falls = false
      else:
        push kind
    case op.kind
    of skNop: discard
    of skReject: reject op.why
    of skForget:
      for slot in op.a ..< op.a + op.b:
        st.surely = st.surely and not (1'u64 shl slot)
        st.maybe = st.maybe and not (1'u64 shl slot)
    of skLoopEnter: fn.loopDepth[op.b] = st.stack.len
    of skConst:
      let kind = kindOf(op.value)
      if kind == jkMixed: reject "a constant that is not a scalar"
      push kind
    of skLoad:
      if (st.surely and bit) == 0: reject "a local that may be undefined"
      if fn.isRegion and fn.slotKinds[op.a] == jkMixed:
        for known in b.variables:
          if known.home == op.a and known.what.len > 0:
            reject("reads " & spoken(known.name) & ", which is " & known.what,
                   false)
        reject("reads a variable that holds values of more than one kind", false)
      push fn.slotKinds[op.a]
    of skDefine, skRedefine, skSet:
      if op.kind == skDefine and (st.maybe and bit) != 0:
        reject "a local that may be defined twice"
      if op.kind == skSet and (st.surely and bit) == 0:
        reject "a local that may be undefined"
      if st.stack.len == 0: reject "an operand stack underflow"
      let kind = st.stack[^1].kind
      if kind in opaqueKinds: reject("a function in a local", false)
      let declared = fn.declared[op.a]
      if declared != jkNone and kind notin {jkNone, declared}:
        reject("a store that does not match its declared type", false)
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
      let truth = truthOf(st.stack[^1].kind)
      let keeps = if op.kind == skAnd: tkFalse else: tkTrue
      if truth in {tkTested, keeps}: flow(op.a, st)
      falls = truth != tkUnknown and truth != keeps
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
      if st.stack.len < 2 or st.stack[^2].kind != jkRange or
          st.stack[^1].kind != jkInt:
        reject "a for loop over a collection"
      flow(op.a, st)
      if fn.declared[op.b] notin {jkNone, jkInt}:
        reject("a store that does not match its declared type", false)
      if join(fn.slotKinds[op.b], jkInt): b.changed = true
      st.surely = st.surely or (1'u64 shl op.b)
      st.maybe = st.maybe or (1'u64 shl op.b)
    of skRet:
      b.noteReturn(index, pop().kind)
      falls = false
    of skCheck:
      let wanted = annotationKind(op.value)
      if wanted == jkMixed: reject "a local's type the JIT does not know"
      if st.stack.len == 0: reject "an operand stack underflow"
      if wanted != jkNone and st.stack[^1].kind notin {jkNone, wanted}:
        reject("a value that does not match its declared type", false)
    of skDeclare:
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
  if entry.kind in {jkFunc, jkRangeFn, jkMixed, jkNone}: return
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
      if entry.kind notin {jkFunc, jkRangeFn, jkMixed, jkNone}:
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
      else:
        case kindOf(found.value)
        of jkInt: t.push(jkInt, imm(found.value.smallIntVal))
        of jkFloat: t.push(jkFloat, t.floatConst(found.value.floatVal))
        of jkBool: t.push(jkBool, imm(ord(found.value.boolVal)))
        else: t.push(jkNil, imm(0))
    of skCallOuter, skCallSelf, skCallStack:
      let first = t.stack.len - op.argc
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
  # The constants, ahead of everything. A self tail call re-enters above them.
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
    if fn.ret == jkNone: reject("never returns", false)
  for i in 0 ..< b.instances.len: result.functions.add b.translate(i)
  result.deps = b.deps
  result.variables = b.variables

proc buildUnit*(proto: FunctionProto, params: seq[JitKind],
                resolve: JitResolver, isBuiltin: JitBuiltinCheck,
                start = JitStart()): JitUnit =
  ## `proto`, and every function it reaches, for arguments of these kinds; the
  ## first function is the entry. With `start.slots`, that entry is the loop
  ## header `start.ip` and `params` is ignored. Raises `JitReject`.
  atChunk = nil
  defer: atChunk = nil
  var b = Builder(resolve: resolve, isBuiltin: isBuiltin)
  if start.slots.len > 0:
    if start.slots.len != proto.localNames.len: reject "locals out of step"
    discard b.instanceFor(b.protoIndex(proto, 0), start.slots, start)
  else:
    for kind in params:
      if kind in {jkNone, jkMixed, jkFunc}:
        reject("an argument that is not a scalar", false)
    discard b.instanceFor(b.protoIndex(proto, 0), params)
  b.finish()

proc buildRegion*(chunk: Chunk, first, stop: int, owner: FunctionProto,
                  whole: bool, resolve: JitResolver,
                  isBuiltin: JitBuiltinCheck): JitUnit =
  ## The instructions `first ..< stop` of `chunk`, which leave one value, and
  ## every function they reach. `owner` is the function `chunk` is the body of,
  ## if it is one, and `whole` says that the instructions are all of it. Raises `JitReject`.
  atChunk = nil
  defer: atChunk = nil
  var b = Builder(resolve: resolve, isBuiltin: isBuiltin, owner: owner,
                  whole: whole)
  let decoded = decodeRegion(chunk, first, stop, (if whole: owner else: nil),
                             resolve, b.variables)
  b.addRegion(decoded)
  b.finish()
