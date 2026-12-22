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
## What the compiled code assumes about the world outside it, the functions it
## calls and the outer variables it read as constants, is returned as `JitDep`s
## for the caller to check on each entry.

import ../[gir, types]
import ./ir

type
  JitRefKind* = enum
    jrkNone, jrkFunction, jrkValue

  JitRef* = object
    ## What an outer slot holds: a function of the same defining scope, or a
    ## scalar.
    kind*: JitRefKind
    proto*: FunctionProto
    value*: Value

  JitResolver* = proc (depth, slot: int): JitRef
    ## Reads a slot `depth` scopes above the defining scope of the function
    ## being compiled.

  JitRangeCheck* = proc (chunk: Chunk, site: int): bool
    ## Whether the standard library path loaded at `site` is the builtin
    ## `$range`.

  JitRange* = object
    ## A range a loop is running over; its stop and next value are inputs.
    step*: int64
    inclusive*: bool

  JitDep* = object
    depth*, slot*: int
    refers*: JitRef
    chunk*: Chunk            ## for a use of `$range` at instruction `slot`

  JitReject* = object of CatchableError
    permanent*: bool         ## no other argument or binding would help

  JitUnit* = object
    functions*: seq[IrFunction]
    deps*: seq[JitDep]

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
    why: string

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

  Decoded = object
    ops: seq[Op]
    slots: int               ## the function's own, then those of its blocks
    at: seq[int]             ## the function's bytecode index -> op index
    loops: seq[tuple[id, first, stop: int, overRange: bool]]
                             ## the function's own, outermost first

  Decoder = object
    proto: FunctionProto
    done: Decoded
    at: seq[seq[int]]        ## per block: bytecode index -> op index
    fixes: seq[tuple[op, blockId, target: int]]
    loops: int

  LoopTarget = tuple[id, blockId, stop, next: int]

  Builder = object
    protos: seq[FunctionProto]
    decoded: seq[Decoded]
    instances: seq[Instance]
    deps: seq[JitDep]
    resolve: JitResolver
    isRange: JitRangeCheck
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

proc reject(why: string, permanent = true) {.noreturn.} =
  var error = newException(JitReject, why)
  error.permanent = permanent
  raise error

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

proc decodeBlock(d: var Decoder, chunk: Chunk, frames: seq[int],
                 enclosing: seq[LoopTarget]) =
  ## Append `chunk`: the function's own when `frames` has one entry, else a
  ## lexical block inside it. `frames` gives the first slot of each scope from
  ## the function in, so a block's locals and its enclosing ones all become
  ## slots of one activation.
  let blockId = d.at.len
  let count = chunk.instructions.len
  let base = frames[^1]
  if count == 0: reject "empty"
  if d.done.ops.len + count > MaxOps: reject "too large"
  d.at.add newSeq[int](count + 1)
  var loops = enclosing
  template emitOp(op: Op) = d.done.ops.add op
  template constant(index: int): Value = chunk.constants[index]
  template jump(op: OpKind, destination: int) =
    d.fixes.add (d.done.ops.len, blockId, destination)
    emitOp Op(kind: op)
  template binary(which: int) =
    emitOp Op(kind: skBin, bin: NativeFastKind(which))
  template local(slot: int): int =
    (if slot < 0 or slot >= chunk.localNames.len and frames.len > 1 or
        base + slot >= d.done.slots: reject "a slot out of range"
     else: base + slot)
  template held(depth: int): bool = depth < frames.len
    ## Whether a scope `depth` up is still part of this activation.
  template outward(op: OpKind, up, slot: int, args = 0, isTail = false) =
    if not d.proto.needsCallScope or up < frames.len:
      reject "an outer slot without a call scope"
    emitOp Op(kind: op, a: up - frames.len, b: slot, argc: args, tail: isTail)
  template makesRange(at: int): bool =
    ## A plain call whose result an inlined `for` takes at once.
    at >= 0 and at + 1 < count and
      chunk.instructions[at + 1].op == opForInlineBegin and
      not chunk.instructions[at + 1].flag and
      (chunk.instructions[at].op == opCall2 or
       (chunk.instructions[at].op == opCall and
        chunk.instructions[at].intArg == 3 and
        chunk.instructions[at].names.len == 0))
  for i, inst in chunk.instructions:
    d.at[blockId][i] = d.done.ops.len
    if inst.op in passableOps:
      emitOp Op(kind: skReject, why: "uses " & $inst.op)
      continue
    while loops.len > 0 and loops[^1].blockId == blockId and i >= loops[^1].stop:
      discard loops.pop
    case inst.op
    of opNoop, opLoopLeave: emitOp Op(kind: skNop)
    of opPushConst: emitOp Op(kind: skConst, value: constant(inst.intArg))
    of opLoadLocal, opLoadLocalFast, opCompareLocalsJumpIfFalse:
      # The fused comparison runs as its first load; the rest follow in place.
      emitOp Op(kind: skLoad, a: local(inst.intArg))
    of opDefineLocal: emitOp Op(kind: skDefine, a: local(inst.intArg))
    of opRedefineLocal: emitOp Op(kind: skRedefine, a: local(inst.intArg))
    of opSetLocal, opSetLocalPop:
      # The opPop that opSetLocalPop covers follows in place.
      emitOp Op(kind: skSet, a: local(inst.intArg))
    of opSetOuterLocal:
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
      if blockId == 0:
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
      if frames.len == 1: emitOp Op(kind: skRet)
      else: jump(skJump, count)          # a block's value is left on the stack
    of opExplicitReturn: emitOp Op(kind: skRet)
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
      emitOp Op(kind: skRet)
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
      emitOp Op(kind: skCallSelf, argc: 1, tail: inst.tail)
      if inst.op != opRecur1: jump(skJump, i + 3)
    of opLoadOuterLocal:
      if held(inst.depth):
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
      emitOp Op(kind: skCallStack, tail: inst.tail,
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
        emitOp Op(kind: skReject, why: "uses the standard library")
    of opForInlineBegin:
      if makesRange(i - 1): emitOp Op(kind: skNop)
      else: emitOp Op(kind: skReject, why: "a for loop over a collection")
    of opForInlineNext:
      let slot = local(inst.intArg)
      jump(skRangeNext, inst.depth)
      d.done.ops[^1].b = slot
      if inst.names.len > 0:
        # The body's own bindings, in the slots after the loop variable's.
        discard local(inst.intArg + inst.names.len)
        emitOp Op(kind: skForget, a: slot + 1, b: inst.names.len)
    of opCheckType: emitOp Op(kind: skCheck, value: constant(inst.intArg))
    of opDeclareType:
      let names = if frames.len == 1: d.proto.localNames else: chunk.localNames
      let slot = names.find(inst.name)
      if slot < 0: reject "a declared type on an unknown local"
      emitOp Op(kind: skDeclare, a: base + slot, value: constant(inst.intArg))
    else:
      reject "uses " & $inst.op
  d.at[blockId][count] = d.done.ops.len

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

proc protoIndex(b: var Builder, proto: FunctionProto): int =
  for i, known in b.protos:
    if cast[pointer](known) == cast[pointer](proto): return i
  b.protos.add proto
  b.decoded.add decode(proto)
  b.protos.high

proc instanceFor(b: var Builder, proto: int, params: seq[JitKind],
                 start = JitStart()): int =
  for i in 0 ..< b.instances.len:
    if start.slots.len == 0 and b.instances[i].start == 0 and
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

proc outerRef(b: var Builder, depth, slot: int): JitRef =
  for dep in b.deps:
    if dep.chunk == nil and dep.depth == depth and dep.slot == slot:
      return dep.refers
  result = b.resolve(depth, slot)
  if result.kind == jrkNone:
    reject("an outer variable that is not a function or a scalar", false)
  b.deps.add JitDep(depth: depth, slot: slot, refers: result)

proc needRange(b: var Builder, chunk: Chunk, site: int) =
  ## Every use in a unit reads the same binding, so one check stands for all.
  for dep in b.deps:
    if dep.chunk != nil: return
  if not b.isRange(chunk, site): reject "$range is not the builtin"
  b.deps.add JitDep(chunk: chunk, slot: site)

proc outerKind(b: var Builder, depth, slot: int): StackKind =
  let found = b.outerRef(depth, slot)
  if found.kind == jrkFunction:
    StackKind(kind: jkFunc, proto: b.protoIndex(found.proto))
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
    of skLoadOuter: st.stack.add b.outerKind(op.a, op.b)
    of skCallOuter, skCallSelf, skCallStack:
      if st.stack.len < op.argc: reject "an operand stack underflow"
      let first = st.stack.len - op.argc
      let args = st.stack[first .. ^1]
      st.stack.setLen first
      let callee =
        case op.kind
        of skCallSelf: StackKind(kind: jkFunc, proto: fn.proto)
        of skCallOuter: b.outerKind(op.a, op.b)
        else: pop()
      if callee.kind != jkFunc:
        reject("a call to something that is not a known function", false)
      let kind = b.callKind(callee.proto, args)
      called kind
    of skRangeFn:
      b.needRange(op.chunk, op.a)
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
    if fn.start > 0: break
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
  if fn.start > 0:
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
      let found = b.outerRef(op.a, op.b)
      if found.kind == jrkFunction:
        t.stack.add Operand(kind: jkFunc, proto: b.protoIndex(found.proto))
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
        of skCallSelf: fn.proto
        of skCallOuter: b.outerKind(op.a, op.b).proto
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

proc buildUnit*(proto: FunctionProto, params: seq[JitKind],
                resolve: JitResolver, isRange: JitRangeCheck,
                start = JitStart()): JitUnit =
  ## `proto`, and every function it reaches, for arguments of these kinds; the
  ## first function is the entry. With `start.slots`, that entry is the loop
  ## header `start.ip` and `params` is ignored. Raises `JitReject`.
  var b = Builder(resolve: resolve, isRange: isRange)
  if start.slots.len > 0:
    if start.slots.len != proto.localNames.len: reject "locals out of step"
    discard b.instanceFor(b.protoIndex(proto), start.slots, start)
  else:
    for kind in params:
      if kind in {jkNone, jkMixed, jkFunc}:
        reject("an argument that is not a scalar", false)
    discard b.instanceFor(b.protoIndex(proto), params)
  b.changed = true
  while b.changed:
    b.changed = false
    var i = 0
    while i < b.instances.len:             # inferring may add instances
      b.inferOnce(i)
      inc i
  for fn in b.instances:
    if fn.ret == jkNone: reject("never returns", false)
  for i in 0 ..< b.instances.len: result.functions.add b.translate(i)
  result.deps = b.deps
