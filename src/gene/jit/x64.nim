## The x86-64 backend: `ir` to machine code, for the System V calling
## convention (Linux, macOS, the BSDs).
##
## Conventions inside a unit. rax, rcx, rdx, rsi and rdi hold nothing between
## instructions: they are scratch, and pass a call's first integer arguments;
## xmm0-xmm5 are the same for floats. Arguments past those go through
## `JitContext.overflow`. The result leaves in rax or xmm0. r15 holds the
## `JitContext`. No xmm register survives a call. To bail, any function jumps to
## one address that restores the stack pointer the entry saved and returns 1,
## dropping every frame between.

import ../types
import ./[abi, ir, regalloc]

type
  Asm = object
    code: seq[uint8]
    fixups: seq[tuple[at, label: int]]   ## a rel32 at `at`
    labels: seq[int]                     ## label -> offset, or -1

  CC = enum                              ## the condition's encoding
    ccO, ccNo, ccB, ccAe, ccE, ccNe, ccBe, ccA,
    ccS, ccNs, ccP, ccNp, ccL, ccGe, ccLe, ccG

const
  RAX = 0
  RCX = 1
  RDX = 2
  RBX = 3
  RSP = 4
  RBP = 5
  RSI = 6
  RDI = 7
  ContextReg = 15
  IntArgs = [RDI, RSI, RDX, RCX, RAX]
  FloatArgs = 6                          ## xmm0 and on
  FScratch0 = 0
  FScratch1 = 1
  FunctionAlign = 32
  EntrySaved = [RBX, RBP, 12, 13, 14, 15]
  SavedSpAt = 0
  StackLimitAt = 8
  InputsAt = 16
  OverflowAt = 24
  FloatOverflowAt = OverflowAt + 8 * 8
  LogTopAt = OverflowAt + 16 * 8         ## and its end after it

let registers = RegFile(
  callerSaved: [rcInt: @[8, 9, 10, 11],
                rcFloat: @[6, 7, 8, 9, 10, 11, 12, 13, 14, 15]],
  calleeSaved: [rcInt: @[RBX, RBP, 12, 13, 14], rcFloat: @[]])

# --- Encoding ----------------------------------------------------------------

proc put(a: var Asm, bytes: varargs[uint8]) =
  for b in bytes: a.code.add b

proc put32(a: var Asm, value: int32) =
  let bits = cast[uint32](value)
  for i in 0 .. 3: a.code.add uint8((bits shr (8 * i)) and 0xFF)

proc put64(a: var Asm, value: int64) =
  let bits = cast[uint64](value)
  for i in 0 .. 7: a.code.add uint8((bits shr (8 * i)) and 0xFF)

proc fits32(value: int64): bool = value >= low(int32) and value <= high(int32)

proc newLabel(a: var Asm): int =
  a.labels.add -1
  a.labels.high

proc bindLabel(a: var Asm, label: int) = a.labels[label] = a.code.len

proc rex(a: var Asm, wide: bool, reg, index, base: int, force = false) =
  let bits = (if wide: 8 else: 0) or (if reg >= 8: 4 else: 0) or
    (if index >= 8: 2 else: 0) or (if base >= 8: 1 else: 0)
  if bits != 0 or force: a.put uint8(0x40 or bits)

proc modReg(a: var Asm, reg, rm: int) =
  a.put uint8(0xC0 or (reg and 7) shl 3 or (rm and 7))

proc modMem(a: var Asm, reg, base, offset: int) =
  ## [base + offset]. rsp and r12 as a base need the extra byte.
  let small = offset >= -128 and offset <= 127
  a.put uint8((if small: 0x40 else: 0x80) or (reg and 7) shl 3 or (base and 7))
  if (base and 7) == RSP: a.put 0x24
  if small: a.put cast[uint8](int8(offset)) else: a.put32 int32(offset)

proc rr(a: var Asm, op: uint8, reg, rm: int) =
  ## A 64-bit instruction between registers.
  a.rex(true, reg, 0, rm)
  a.put op
  a.modReg(reg, rm)

proc rm(a: var Asm, op: uint8, reg, base, offset: int) =
  a.rex(true, reg, 0, base)
  a.put op
  a.modMem(reg, base, offset)

proc movReg(a: var Asm, d, n: int) =
  if d != n: a.rr(0x8B, d, n)

proc load(a: var Asm, d, base, offset: int) = a.rm(0x8B, d, base, offset)
proc save(a: var Asm, n, base, offset: int) = a.rm(0x89, n, base, offset)

proc loadImm(a: var Asm, d: int, value: int64) =
  ## Leaves the flags alone.
  if value >= 0 and value <= int64(high(uint32)):
    a.rex(false, 0, 0, d)                                # mov r32, imm32
    a.put uint8(0xB8 or (d and 7))
    a.put32 cast[int32](uint32(value))
  elif value.fits32:
    a.rex(true, 0, 0, d)                                 # mov r64, simm32
    a.put 0xC7
    a.modReg(0, d)
    a.put32 int32(value)
  else:
    a.rex(true, 0, 0, d)                                 # mov r64, imm64
    a.put uint8(0xB8 or (d and 7))
    a.put64 value

type ImmOp = enum              ## the /digit of the immediate group
  immAdd = 0, immAnd = 4, immSub = 5, immCmp = 7

proc withImm(a: var Asm, op: ImmOp, d: int, value: int32) =
  a.rex(true, 0, 0, d)
  if value >= -128 and value <= 127:
    a.put 0x83
    a.modReg(ord(op), d)
    a.put cast[uint8](int8(value))
  else:
    a.put 0x81
    a.modReg(ord(op), d)
    a.put32 value

proc shiftLeft(a: var Asm, d, by: int) =
  a.rex(true, 0, 0, d)
  a.put 0xC1
  a.modReg(4, d)
  a.put uint8(by)

proc shiftRight(a: var Asm, d, by: int, signed = false) =
  a.rex(true, 0, 0, d)
  a.put 0xC1
  a.modReg((if signed: 7 else: 5), d)
  a.put uint8(by)

proc test(a: var Asm, n: int) = a.rr(0x85, n, n)

proc inverse(cc: CC): CC = CC(ord(cc) xor 1)

proc jump(a: var Asm, label: int) =
  a.put 0xE9
  a.fixups.add (a.code.len, label)
  a.put32 0

proc call(a: var Asm, label: int) =
  a.put 0xE8
  a.fixups.add (a.code.len, label)
  a.put32 0

proc jumpIf(a: var Asm, cc: CC, label: int) =
  a.put 0x0F, uint8(0x80 or ord(cc))
  a.fixups.add (a.code.len, label)
  a.put32 0

proc setIf(a: var Asm, cc: CC, d: int) =
  ## The low byte of rax or rcx.
  a.put 0x0F, uint8(0x90 or ord(cc))
  a.modReg(0, d)

# Scalar doubles.

proc sse(a: var Asm, prefix, op: uint8, reg, rm: int, wide = false) =
  if prefix != 0: a.put prefix
  a.rex(wide, reg, 0, rm)
  a.put 0x0F, op
  a.modReg(reg, rm)

proc sseMem(a: var Asm, op: uint8, reg, base, offset: int) =
  a.put 0xF2
  a.rex(false, reg, 0, base)
  a.put 0x0F, op
  a.modMem(reg, base, offset)

proc fmovReg(a: var Asm, d, n: int) =
  if d != n: a.sse(0, 0x28, d, n)                        # movaps
proc fload(a: var Asm, d, base, offset: int) = a.sseMem(0x10, d, base, offset)
proc fsave(a: var Asm, n, base, offset: int) = a.sseMem(0x11, n, base, offset)
proc fmovFromInt(a: var Asm, d, n: int) = a.sse(0x66, 0x6E, d, n, wide = true)
proc intFromFmov(a: var Asm, d, n: int) = a.sse(0x66, 0x7E, n, d, wide = true)
proc fzero(a: var Asm, d: int) = a.sse(0, 0x57, d, d)    # xorps
proc compareFloats(a: var Asm, n, m: int) = a.sse(0x66, 0x2E, n, m) # ucomisd

proc resolve(a: var Asm): bool =
  for (at, label) in a.fixups:
    let distance = a.labels[label] - (at + 4)
    if not int64(distance).fits32: return false
    let bits = cast[uint32](int32(distance))
    for i in 0 .. 3: a.code[at + i] = uint8((bits shr (8 * i)) and 0xFF)
  true

# --- Functions ---------------------------------------------------------------

type FnState = object
  fn: IrFunction
  alloc: Allocation
  labelBase: int
  bodyLabel, bailLabel, fullLabel: int
  frame: int                 ## bytes below the return address
  slotBase: int

proc slotOffset(s: FnState, slot: int): int = s.slotBase + slot * 8

proc intTo(a: var Asm, s: FnState, o: Opnd, d: int) =
  ## Put `o` in the register `d`.
  case o.kind
  of okImm: a.loadImm(d, o.imm)
  of okReg:
    let home = s.alloc.homes[o.reg]
    if home.kind == hkReg: a.movReg(d, home.index)
    else: a.load(d, RSP, s.slotOffset(home.index))
  of okNone: a.loadImm(d, 0)

proc intIn(a: var Asm, s: FnState, o: Opnd, scratch: int): int =
  ## The register that holds `o`, loading a constant or a spill into `scratch`.
  if o.kind == okReg and s.alloc.homes[o.reg].kind == hkReg:
    return s.alloc.homes[o.reg].index
  a.intTo(s, o, scratch)
  scratch

proc floatTo(a: var Asm, s: FnState, o: Opnd, d: int) =
  let home = s.alloc.homes[o.reg]
  if home.kind == hkReg: a.fmovReg(d, home.index)
  else: a.fload(d, RSP, s.slotOffset(home.index))

proc floatIn(a: var Asm, s: FnState, o: Opnd, scratch: int): int =
  let home = s.alloc.homes[o.reg]
  if home.kind == hkReg: return home.index
  a.fload(scratch, RSP, s.slotOffset(home.index))
  scratch

proc keepInt(a: var Asm, s: FnState, r: VReg, held: int) =
  ## The result of an instruction, computed in `held`, to where it lives.
  let home = s.alloc.homes[r]
  case home.kind
  of hkReg: a.movReg(home.index, held)
  of hkSlot: a.save(held, RSP, s.slotOffset(home.index))
  of hkNone: discard

proc keepFloat(a: var Asm, s: FnState, r: VReg, held: int) =
  let home = s.alloc.homes[r]
  case home.kind
  of hkReg: a.fmovReg(home.index, held)
  of hkSlot: a.fsave(held, RSP, s.slotOffset(home.index))
  of hkNone: discard

proc destination(s: FnState, r: VReg, scratch: int): int =
  let home = s.alloc.homes[r]
  if home.kind == hkReg: home.index else: scratch

proc isFloat(s: FnState, o: Opnd): bool =
  o.kind == okReg and s.fn.classes[o.reg] == rcFloat

proc moveArgs(a: var Asm, s: FnState, args: openArray[Opnd]) =
  ## No home is an argument register, so the moves cannot overwrite a source.
  ## Those that go through memory are first, while rax and xmm0 are free.
  for inRegisters in [false, true]:
    var ints, floats = 0
    for arg in args:
      if s.isFloat(arg):
        if floats < FloatArgs:
          if inRegisters: a.floatTo(s, arg, floats)
        elif not inRegisters:
          a.fsave(a.floatIn(s, arg, FScratch0), ContextReg,
                  FloatOverflowAt + 8 * (floats - FloatArgs))
        inc floats
      else:
        if ints < IntArgs.len:
          if inRegisters: a.intTo(s, arg, IntArgs[ints])
        elif not inRegisters:
          a.save(a.intIn(s, arg, RAX), ContextReg,
                 OverflowAt + 8 * (ints - IntArgs.len))
        inc ints

proc takeParams(a: var Asm, s: FnState, params: openArray[VReg]) =
  ## The other side of `moveArgs`: registers first, which frees rax.
  for inRegisters in [true, false]:
    var ints, floats = 0
    for r in params:
      if s.fn.classes[r] == rcFloat:
        if floats < FloatArgs:
          if inRegisters: a.keepFloat(s, r, floats)
        elif not inRegisters:
          let d = s.destination(r, FScratch0)
          a.fload(d, ContextReg, FloatOverflowAt + 8 * (floats - FloatArgs))
          a.keepFloat(s, r, d)
        inc floats
      else:
        if ints < IntArgs.len:
          if inRegisters: a.keepInt(s, r, IntArgs[ints])
        elif not inRegisters:
          let d = s.destination(r, RAX)
          a.load(d, ContextReg, OverflowAt + 8 * (ints - IntArgs.len))
          a.keepInt(s, r, d)
        inc ints

proc prologue(a: var Asm, s: FnState) =
  if s.frame > 0: a.withImm(immSub, RSP, int32(s.frame))
  if s.alloc.hasCalls:
    # Only a function that calls can be part of a deep recursion.
    a.rm(0x3B, RSP, ContextReg, StackLimitAt)            # cmp rsp, limit
    a.jumpIf(ccB, s.bailLabel)
  for i, r in s.alloc.saved[rcInt]: a.save(r, RSP, i * 8)

proc epilogue(a: var Asm, s: FnState) =
  for i, r in s.alloc.saved[rcInt]: a.load(r, RSP, i * 8)
  if s.frame > 0: a.withImm(immAdd, RSP, int32(s.frame))

proc compareInts(a: var Asm, s: FnState, x, y: Opnd) =
  let n = a.intIn(s, x, RAX)
  if y.kind == okImm and y.imm == 0: a.test(n)
  elif y.kind == okImm and y.imm.fits32: a.withImm(immCmp, n, int32(y.imm))
  else: a.rr(0x3B, n, a.intIn(s, y, RCX))

proc intCC(cond: Cond): CC =
  case cond
  of cEq: ccE
  of cNe: ccNe
  of cLt: ccL
  of cGt: ccG
  of cLe: ccLe
  of cGe: ccGe

proc orderFloats(a: var Asm, s: FnState, inst: IrInst): CC =
  ## Compare for an ordering. An unordered pair sets the carry, so the operands
  ## go in the order that makes the condition "above", false for one; its
  ## inverse is then true for it, as branching on "does not hold" needs.
  let x = a.floatIn(s, inst.a, FScratch0)
  let y = a.floatIn(s, inst.b, FScratch1)
  case inst.cond
  of cLt, cLe: a.compareFloats(y, x)
  else: a.compareFloats(x, y)
  if inst.cond in {cLt, cGt}: ccA else: ccAe

proc branchFloats(a: var Asm, s: FnState, inst: IrInst, holds: bool,
                  target: int) =
  if inst.cond notin {cEq, cNe}:
    let cc = a.orderFloats(s, inst)
    a.jumpIf((if holds: cc else: cc.inverse), target)
    return
  a.compareFloats(a.floatIn(s, inst.a, FScratch0),
                  a.floatIn(s, inst.b, FScratch1))
  if (inst.cond == cEq) == holds:
    # Equal: the zero flag, unless the parity flag says unordered.
    let skip = a.newLabel
    a.jumpIf(ccP, skip)
    a.jumpIf(ccE, target)
    a.bindLabel(skip)
  else:
    a.jumpIf(ccNe, target)
    a.jumpIf(ccP, target)

proc setFloats(a: var Asm, s: FnState, inst: IrInst) =
  ## The comparison as 0 or 1 in al.
  if inst.cond notin {cEq, cNe}:
    a.setIf(a.orderFloats(s, inst), RAX)
    return
  a.compareFloats(a.floatIn(s, inst.a, FScratch0),
                  a.floatIn(s, inst.b, FScratch1))
  if inst.cond == cEq:
    a.setIf(ccNp, RAX)
    a.setIf(ccE, RCX)
    a.put 0x20                                           # and al, cl
  else:
    a.setIf(ccP, RAX)
    a.setIf(ccNe, RCX)
    a.put 0x08                                           # or al, cl
  a.modReg(RCX, RAX)

proc arithmetic(a: var Asm, s: FnState, inst: IrInst) =
  ## d = a op b with two-operand instructions; a result past int64 bails.
  var x = inst.a
  var y = inst.b
  let commutes = inst.op != irSub
  if commutes and x.kind == okImm: swap(x, y)
  var d = s.destination(inst.dst, RAX)
  if inst.op != irMul and y.kind == okImm and y.imm.fits32:
    a.intTo(s, x, d)
    a.withImm((if inst.op == irAdd: immAdd else: immSub), d, int32(y.imm))
  else:
    let m = a.intIn(s, y, RCX)
    if m == d:
      # Writing d would lose b.
      if commutes:
        a.intTo(s, x, RAX)
        d = RAX
      else:
        d = RAX
        a.intTo(s, x, d)
    else:
      a.intTo(s, x, d)
    case inst.op
    of irAdd: a.rr(0x03, d, m)
    of irSub: a.rr(0x2B, d, m)
    else:
      a.rex(true, d, 0, m)
      a.put 0x0F, 0xAF                                   # imul
      a.modReg(d, m)
  a.jumpIf(ccO, s.bailLabel)
  a.keepInt(s, inst.dst, d)

proc divide(a: var Asm, s: FnState, inst: IrInst) =
  ## idiv divides rdx:rax and traps on a zero divisor and on low(int64) / -1,
  ## remainder included, so -1 takes a way of its own.
  let constant = inst.b.kind == okImm
  if constant and inst.b.imm == 0:
    a.jump(s.bailLabel)
    return
  let m = a.intIn(s, inst.b, RCX)
  a.intTo(s, inst.a, RAX)
  let done = a.newLabel
  let result = if inst.op == irDiv: RAX else: RDX
  if not constant:
    a.test(m)
    a.jumpIf(ccE, s.bailLabel)
  if not constant or inst.b.imm == -1:
    let ordinary = a.newLabel
    if not constant:
      a.withImm(immCmp, m, -1)
      a.jumpIf(ccNe, ordinary)
    if inst.op == irDiv:
      a.rex(true, 0, 0, RAX)                             # neg rax
      a.put 0xF7
      a.modReg(3, RAX)
      a.jumpIf(ccO, s.bailLabel)
    else:
      a.loadImm(RDX, 0)
    a.jump(done)
    a.bindLabel(ordinary)
  if not constant or inst.b.imm != -1:
    a.put 0x48, 0x99                                     # cqo
    a.rex(true, 0, 0, m)
    a.put 0xF7
    a.modReg(7, m)                                       # idiv
  a.bindLabel(done)
  a.keepInt(s, inst.dst, result)

proc floatArithmetic(a: var Asm, s: FnState, inst: IrInst) =
  let m = a.floatIn(s, inst.b, FScratch1)
  if inst.op == irFDiv:
    # Zero, of either sign, is the one double whose bits double to zero.
    a.intFromFmov(RAX, m)
    a.rr(0x03, RAX, RAX)
    a.jumpIf(ccE, s.bailLabel)
  var d = s.destination(inst.dst, FScratch0)
  if d == m: d = FScratch0
  a.floatTo(s, inst.a, d)
  a.sse(0xF2, (case inst.op
               of irFAdd: 0x58'u8
               of irFSub: 0x5C'u8
               of irFMul: 0x59'u8
               else: 0x5E'u8), d, m)
  a.keepFloat(s, inst.dst, d)

proc rootOf(a: var Asm, s: FnState, inst: IrInst) =
  let n = a.floatIn(s, inst.a, FScratch0)
  a.fzero(FScratch1)
  a.compareFloats(FScratch1, n)
  a.jumpIf(ccA, s.bailLabel)                             # not for a NaN
  let d = s.destination(inst.dst, FScratch0)
  a.sse(0xF2, 0x51, d, n)                                # sqrtsd
  a.keepFloat(s, inst.dst, d)

proc bitwise(a: var Asm, s: FnState, inst: IrInst) =
  var x = inst.a
  var y = inst.b
  if x.kind == okImm: swap(x, y)
  var d = s.destination(inst.dst, RAX)
  let m = a.intIn(s, y, RCX)
  if m == d: d = RAX
  a.intTo(s, x, d)
  a.rr((case inst.op
        of irBitAnd: 0x23'u8
        of irBitOr: 0x0B'u8
        else: 0x33'u8), d, m)
  a.keepInt(s, inst.dst, d)

proc roundOf(a: var Asm, s: FnState, inst: IrInst) =
  ## Through an integer: SSE2 has no rounding instruction.
  let n = a.floatIn(s, inst.a, FScratch0)
  let whole = a.newLabel
  let done = a.newLabel
  let adjusted = a.newLabel
  template convert() =
    a.fzero(FScratch1)
    a.sse(0xF2, 0x2A, FScratch1, RAX, wide = true)       # cvtsi2sd
  a.sse(0xF2, 0x2C, RAX, n, wide = true)                 # cvttsd2si
  # What does not fit gives low(int64): it is whole already, or a NaN.
  a.withImm(immCmp, RAX, 1)
  a.jumpIf(ccO, whole)
  convert()
  if inst.op == irFFloor:
    a.compareFloats(FScratch1, n)
    a.jumpIf(ccBe, adjusted)
    a.withImm(immSub, RAX, 1)
    convert()
  elif inst.op == irFCeil:
    a.compareFloats(FScratch1, n)
    a.jumpIf(ccAe, adjusted)
    a.withImm(immAdd, RAX, 1)
    convert()
  a.bindLabel(adjusted)
  a.intFromFmov(RAX, n)                                  # keep the sign of -0.0
  a.shiftRight(RAX, 63)
  a.shiftLeft(RAX, 63)
  a.fmovFromInt(2, RAX)
  a.sse(0, 0x56, FScratch1, 2)                           # orps
  a.jump(done)
  a.bindLabel(whole)
  a.fmovReg(FScratch1, n)
  a.bindLabel(done)
  a.keepFloat(s, inst.dst, FScratch1)

# --- Heap reads ---------------------------------------------------------------

proc payloadTo(a: var Asm, s: FnState, o: Opnd, d: int) =
  ## The address in a heap value's bits.
  a.intTo(s, o, d)
  a.shiftLeft(d, 64 - layout.tagShift)
  a.shiftRight(d, 64 - layout.tagShift)

proc compareTag(a: var Asm, n: int, tag: uint64) =
  ## Leaves the value's own tag in rdi.
  a.movReg(RDI, n)
  a.shiftRight(RDI, layout.tagShift)
  a.withImm(immCmp, RDI, int32(tag))

proc findField(a: var Asm, s: FnState, inst: IrInst, found, missing: int) =
  ## To `found` with the entry's address in rdx, or to `missing`.
  let table = if inst.heap == jkMap: layout.mapEntries else: layout.nodeProps
  a.payloadTo(s, inst.a, RAX)
  a.load(RCX, RAX, table)                                # length
  a.load(RDX, RAX, table + 8)
  a.loadImm(RSI, cast[int64](inst.key))
  let hint = if inst.hint >= 0 and inst.hint < 64: int(inst.hint) else: 0
  if hint > 0:
    # Where it was when this was compiled, before looking from the start.
    let scan = a.newLabel
    a.withImm(immCmp, RCX, int32(hint))
    a.jumpIf(ccBe, scan)
    a.rm(0x3B, RSI, RDX, 8 + hint * 16)
    a.jumpIf(ccNe, scan)
    a.withImm(immAdd, RDX, int32(8 + hint * 16))
    a.jump(found)
    a.bindLabel(scan)
  a.test(RCX)
  a.jumpIf(ccE, missing)
  a.withImm(immAdd, RDX, 8)
  let top = a.newLabel
  a.bindLabel(top)
  a.rm(0x3B, RSI, RDX, 0)
  a.jumpIf(ccE, found)
  a.withImm(immAdd, RDX, 16)
  a.withImm(immSub, RCX, 1)
  a.jumpIf(ccNe, top)
  a.jump(missing)

proc readField(a: var Asm, s: FnState, inst: IrInst) =
  if inst.op == irField:
    let found = a.newLabel
    a.findField(s, inst, found, s.bailLabel)
    a.bindLabel(found)
    let d = s.destination(inst.dst, RAX)
    a.load(d, RDX, 8)
    a.keepInt(s, inst.dst, d)
  else:
    let absent = a.newLabel
    a.findField(s, inst, s.bailLabel, absent)
    a.bindLabel(absent)

proc itemIndex(a: var Asm, s: FnState, given: Opnd) =
  ## The index `given`, below the length in rcx, to rsi.
  a.intTo(s, given, RSI)
  if given.kind != okImm or given.imm < 0:
    # A negative index counts from the end.
    let positive = a.newLabel
    a.test(RSI)
    a.jumpIf(ccNs, positive)
    a.rr(0x03, RSI, RCX)
    a.bindLabel(positive)
  a.rr(0x3B, RSI, RCX)
  a.jumpIf(ccAe, s.bailLabel)

proc readItem(a: var Asm, s: FnState, inst: IrInst) =
  a.payloadTo(s, inst.a, RAX)
  a.load(RCX, RAX, layout.listItems)                     # length
  a.load(RDX, RAX, layout.listItems + 8)
  a.itemIndex(s, inst.b)
  let d = s.destination(inst.dst, RAX)
  a.rex(true, d, RSI, RDX)                               # mov d, [rdx+rsi*8+8]
  a.put 0x8B, uint8(0x44 or (d and 7) shl 3), uint8(0xC0 or RSI shl 3 or RDX), 8
  a.keepInt(s, inst.dst, d)

proc readBuffer(a: var Asm, s: FnState, inst: IrInst) =
  a.payloadTo(s, inst.a, RAX)
  a.load(RCX, RAX, layout.bufLength)
  a.load(RDX, RAX, layout.bufItems + 8)
  a.itemIndex(s, inst.b)
  let storage = storageOf(inst.heap)
  template item(d, scale: int) =                         # [rdx + rsi*scale + 8]
    a.put uint8(0x44 or (d and 7) shl 3),
          uint8(scale shl 6 or RSI shl 3 or RDX), 8
  if storage in {bskF32, bskF64}:
    let d = s.destination(inst.dst, FScratch0)
    if storage == bskF32: a.fzero(d)
    a.put (if storage == bskF64: 0xF2'u8 else: 0xF3'u8)
    a.rex(false, d, RSI, RDX)
    a.put 0x0F, (if storage == bskF64: 0x10'u8 else: 0x5A'u8) # movsd, cvtss2sd
    item(d, (if storage == bskF64: 3 else: 2))
    a.keepFloat(s, inst.dst, d)
    return
  let d = s.destination(inst.dst, RAX)
  a.rex(storage in {bskI8, bskI16, bskI32, bskI64, bskU64}, d, RSI, RDX)
  case storage
  of bskI8: a.put 0x0F, 0xBE                             # movsx
  of bskU8: a.put 0x0F, 0xB6                             # movzx
  of bskI16: a.put 0x0F, 0xBF
  of bskU16: a.put 0x0F, 0xB7
  of bskI32: a.put 0x63                                  # movsxd
  else: a.put 0x8B
  item(d, (case bufferElementBytes(storage)
           of 1: 0
           of 2: 1
           of 4: 2
           else: 3))
  if storage == bskU64:
    a.test(d)
    a.jumpIf(ccS, s.bailLabel)
  a.keepInt(s, inst.dst, d)

proc writeBuffer(a: var Asm, s: FnState, inst: IrInst) =
  a.payloadTo(s, inst.a, RAX)
  a.load(RCX, RAX, layout.bufLength)
  a.load(RDX, RAX, layout.bufItems + 8)
  a.itemIndex(s, inst.b)
  let storage = storageOf(inst.heap)
  let scale = case bufferElementBytes(storage)
    of 1: 0
    of 2: 1
    of 4: 2
    else: 3
  a.put 0x48, 0x8D, 0x54, uint8(scale shl 6 or RSI shl 3 or RDX), 8 # lea rdx, [..]
  let floats = storage in {bskF32, bskF64}
  var value = if floats: a.floatIn(s, inst.args[0], FScratch0)
              else: a.intIn(s, inst.args[0], RAX)
  case storage
  of bskI8, bskI16, bskI32, bskU8, bskU16, bskU32:
    a.rex(storage != bskU32, RCX, 0, value, force = true)
    case storage
    of bskI8: a.put 0x0F, 0xBE                           # movsx
    of bskU8: a.put 0x0F, 0xB6                           # movzx
    of bskI16: a.put 0x0F, 0xBF
    of bskU16: a.put 0x0F, 0xB7
    of bskI32: a.put 0x63                                # movsxd
    else: a.put 0x8B
    a.modReg(RCX, value)
    a.rr(0x3B, RCX, value)
    a.jumpIf(ccNe, s.bailLabel)
  of bskU64:
    a.test(value)
    a.jumpIf(ccS, s.bailLabel)
  of bskF32:
    # Finite and past the largest float32 is an error, not an infinity.
    let fits = a.newLabel
    a.intFromFmov(RAX, value)
    a.shiftLeft(RAX, 1)
    a.shiftRight(RAX, 1)
    a.loadImm(RCX, cast[int64](F32Largest))
    a.rr(0x3B, RAX, RCX)
    a.jumpIf(ccBe, fits)
    a.loadImm(RCX, cast[int64](Inf))
    a.rr(0x3B, RAX, RCX)
    a.jumpIf(ccB, s.bailLabel)
    a.bindLabel(fits)
    a.sse(0xF2, 0x5A, FScratch1, value)                  # cvtsd2ss
    value = FScratch1
  else: discard
  # The old value, before anything changes.
  a.load(RDI, ContextReg, LogTopAt)
  a.rm(0x3B, RDI, ContextReg, LogTopAt + 8)
  a.jumpIf(ccAe, s.fullLabel)
  case scale
  of 0: a.put 0x0F, 0xB6, uint8(RSI shl 3 or RDX)        # movzx esi, [rdx]
  of 1: a.put 0x0F, 0xB7, uint8(RSI shl 3 or RDX)
  of 2: a.put 0x8B, uint8(RSI shl 3 or RDX)
  else: a.put 0x48, 0x8B, uint8(RSI shl 3 or RDX)
  a.save(RSI, RDI, 8)
  a.loadImm(RSI, int64(scale) shl 56)
  a.rr(0x0B, RSI, RDX)                                   # or
  a.save(RSI, RDI, 0)
  a.withImm(immAdd, RDI, 16)
  a.save(RDI, ContextReg, LogTopAt)
  if floats:
    a.put (if storage == bskF64: 0xF2'u8 else: 0xF3'u8)
    a.rex(false, value, 0, RDX)
    a.put 0x0F, 0x11                                     # movsd, movss
  else:
    if scale == 1: a.put 0x66
    a.rex(scale == 3, value, 0, RDX, force = scale == 0)
    a.put (if scale == 0: 0x88'u8 else: 0x89'u8)
  a.put uint8((value and 7) shl 3 or RDX)

proc checkByte(a: var Asm, s: FnState, offset, wanted: int) =
  ## Bail unless the byte at rdi + offset is `wanted`.
  a.put 0x80                                             # cmp byte [..], imm8
  a.modMem(7, RDI, offset)
  a.put uint8(wanted)
  a.jumpIf(ccNe, s.bailLabel)

proc checkType(a: var Asm, s: FnState, inst: IrInst) =
  a.payloadTo(s, inst.a, RAX)
  a.loadImm(RSI, cast[int64](inst.key))
  a.rm(0x3B, RSI, RAX, layout.nodeHead)
  a.jumpIf(ccNe, s.bailLabel)
  # An instance still under construction takes no messages.
  a.put 0x80                                             # cmp byte [..], 0
  a.modMem(7, RAX, layout.nodeConstructing)
  a.put 0
  a.jumpIf(ccNe, s.bailLabel)

proc checkBufElem(a: var Asm, s: FnState, inst: IrInst) =
  a.payloadTo(s, inst.a, RAX)
  a.loadImm(RSI, cast[int64](inst.key))
  a.rm(0x3B, RSI, RAX, layout.bufElemType)
  a.jumpIf(ccNe, s.bailLabel)

proc unbox(a: var Asm, s: FnState, inst: IrInst) =
  let n = a.intIn(s, inst.a, RAX)
  case inst.op
  of irUnboxInt:
    a.compareTag(n, layout.intTag)
    a.jumpIf(ccNe, s.bailLabel)
    let d = s.destination(inst.dst, RAX)
    a.movReg(d, n)
    a.shiftLeft(d, 64 - layout.tagShift)
    a.shiftRight(d, 64 - layout.tagShift, signed = true)
    a.keepInt(s, inst.dst, d)
  of irUnboxFloat:
    let d = s.destination(inst.dst, FScratch0)
    let stored = a.newLabel
    let done = a.newLabel
    a.test(n)                                            # nil
    a.jumpIf(ccE, s.bailLabel)
    a.compareTag(n, layout.floatLimit)
    a.jumpIf(ccB, stored)
    a.withImm(immCmp, RDI, int32(layout.floatZeroTag))
    a.jumpIf(ccNe, s.bailLabel)
    a.fzero(d)
    a.jump(done)
    a.bindLabel(stored)
    a.fmovFromInt(d, n)
    a.bindLabel(done)
    a.keepFloat(s, inst.dst, d)
  of irUnboxBool:
    a.movReg(RSI, n)
    a.loadImm(RDI, cast[int64](FALSE.bits))
    a.rr(0x2B, RSI, RDI)
    a.withImm(immCmp, RSI, 1)
    a.jumpIf(ccA, s.bailLabel)
    a.keepInt(s, inst.dst, RSI)
  of irUnboxNil:
    a.test(n)
    a.jumpIf(ccNe, s.bailLabel)
  else:
    a.compareTag(n, (case inst.heap
                     of jkList: layout.listTag
                     of jkMap: layout.mapTag
                     of jkStr: layout.strTag
                     of jkSym: layout.symTag
                     of jkChar: layout.charTag
                     of bufferKinds: layout.objectTag
                     else: layout.nodeTag))
    a.jumpIf(ccNe, s.bailLabel)
    if inst.heap in bufferKinds:
      a.movReg(RDI, n)
      a.shiftLeft(RDI, 64 - layout.tagShift)
      a.shiftRight(RDI, 64 - layout.tagShift)
      a.checkByte(s, layout.objKind, layout.bufferObject)
      a.checkByte(s, layout.bufStorage, ord(storageOf(inst.heap)))
    a.keepInt(s, inst.dst, n)

proc indexed(a: var Asm, op: uint8, reg, base, index: int, wide = true) =
  ## An instruction on [base + index], of scratch registers only.
  a.rex(wide, reg, index, base, force = not wide)
  a.put op, uint8(0x04 or (reg and 7) shl 3), uint8((index and 7) shl 3 or (base and 7))

proc compareStrs(a: var Asm, s: FnState, inst: IrInst) =
  ## The same object, or as many bytes and the same ones.
  let same = a.newLabel
  let differ = a.newLabel
  let done = a.newLabel
  a.payloadTo(s, inst.a, RAX)
  a.payloadTo(s, inst.b, RCX)
  a.rr(0x3B, RAX, RCX)
  a.jumpIf(ccE, same)
  a.load(RDX, RAX, layout.strText)                       # length
  a.rm(0x3B, RDX, RCX, layout.strText)
  a.jumpIf(ccNe, differ)
  a.test(RDX)
  a.jumpIf(ccE, same)
  a.load(RAX, RAX, layout.strText + 8)
  a.load(RCX, RCX, layout.strText + 8)
  a.withImm(immAdd, RAX, 8)
  a.withImm(immAdd, RCX, 8)
  let short = a.newLabel
  let words = a.newLabel
  let last = a.newLabel
  a.withImm(immCmp, RDX, 8)
  a.jumpIf(ccB, short)
  # Eight bytes at a time, then the last eight, which may overlap.
  a.withImm(immSub, RDX, 8)
  a.loadImm(RSI, 0)
  a.bindLabel(words)
  a.rr(0x3B, RSI, RDX)
  a.jumpIf(ccAe, last)
  a.indexed(0x8B, RDI, RAX, RSI)
  a.indexed(0x3B, RDI, RCX, RSI)
  a.jumpIf(ccNe, differ)
  a.withImm(immAdd, RSI, 8)
  a.jump(words)
  a.bindLabel(last)
  a.indexed(0x8B, RDI, RAX, RDX)
  a.indexed(0x3B, RDI, RCX, RDX)
  a.jumpIf(ccE, same)
  a.jump(differ)
  a.bindLabel(short)
  a.withImm(immSub, RDX, 1)
  a.indexed(0x8A, RDI, RAX, RDX, wide = false)           # mov dil, [..]
  a.indexed(0x3A, RDI, RCX, RDX, wide = false)           # cmp dil, [..]
  a.jumpIf(ccNe, differ)
  a.test(RDX)
  a.jumpIf(ccNe, short)
  a.bindLabel(same)
  a.loadImm(RAX, ord(inst.cond == cEq))
  a.jump(done)
  a.bindLabel(differ)
  a.loadImm(RAX, ord(inst.cond != cEq))
  a.bindLabel(done)
  a.keepInt(s, inst.dst, RAX)

proc strAffix(a: var Asm, s: FnState, inst: IrInst) =
  ## starts_with? (`cEq`) or ends_with? (`cNe`) on two Strs.
  let matched = a.newLabel
  let missed = a.newLabel
  let done = a.newLabel
  let loop = a.newLabel
  a.payloadTo(s, inst.a, RAX)
  a.payloadTo(s, inst.b, RCX)
  a.load(RSI, RAX, layout.strText)                       # hayLen
  a.load(RDX, RCX, layout.strText)                       # nedLen
  a.test(RDX)
  a.jumpIf(ccE, matched)
  a.rr(0x3B, RSI, RDX)
  a.jumpIf(ccB, missed)
  a.load(RAX, RAX, layout.strText + 8)
  a.load(RCX, RCX, layout.strText + 8)
  a.withImm(immAdd, RAX, 8)
  a.withImm(immAdd, RCX, 8)
  if inst.cond == cNe:                                   # ends_with?
    a.rr(0x2B, RSI, RDX)
    a.rr(0x03, RAX, RSI)
  a.bindLabel(loop)
  a.withImm(immSub, RDX, 1)
  a.indexed(0x8A, RDI, RAX, RDX, wide = false)           # mov dil, [rax + rdx]
  a.indexed(0x3A, RDI, RCX, RDX, wide = false)           # cmp dil, [rcx + rdx]
  a.jumpIf(ccNe, missed)
  a.test(RDX)
  a.jumpIf(ccNe, loop)
  a.bindLabel(matched)
  a.loadImm(RAX, 1)
  a.jump(done)
  a.bindLabel(missed)
  a.loadImm(RAX, 0)
  a.bindLabel(done)
  a.keepInt(s, inst.dst, RAX)

proc emitFunction(a: var Asm, functions: openArray[IrFunction], index: int,
                  entries: openArray[int], bailLabel, fullLabel: int): bool =
  var s = FnState(fn: functions[index], bailLabel: bailLabel,
                  fullLabel: fullLabel)
  s.alloc = s.fn.allocate(registers)
  s.labelBase = a.labels.len
  for _ in 0 ..< s.fn.labels: discard a.newLabel
  s.bodyLabel = a.newLabel
  s.slotBase = s.alloc.saved[rcInt].len * 8
  s.frame = s.slotBase + s.alloc.slots * 8
  if s.frame >= 4096: return false
  while a.code.len mod FunctionAlign != 0: a.put 0xCC    # never run
  a.bindLabel(entries[index])
  a.prologue(s)
  a.bindLabel(s.bodyLabel)
  a.takeParams(s, s.fn.params)
  for i, inst in s.fn.code:
    template label(): int = s.labelBase + int(inst.target)
    case inst.op
    of irLabel: a.bindLabel(label())
    of irMov:
      if s.fn.classes[inst.dst] == rcFloat:
        a.keepFloat(s, inst.dst,
          a.floatIn(s, inst.a, s.destination(inst.dst, FScratch0)))
      else:
        a.keepInt(s, inst.dst,
          a.intIn(s, inst.a, s.destination(inst.dst, RAX)))
    of irFConst:
      let d = s.destination(inst.dst, FScratch0)
      if inst.a.imm == 0: a.fzero(d)
      else: a.fmovFromInt(d, a.intIn(s, inst.a, RAX))
      a.keepFloat(s, inst.dst, d)
    of irInput:
      a.load(RCX, ContextReg, InputsAt)
      if s.fn.classes[inst.dst] == rcFloat:
        let d = s.destination(inst.dst, FScratch0)
        a.fload(d, RCX, int(inst.a.imm) * 8)
        a.keepFloat(s, inst.dst, d)
      else:
        let d = s.destination(inst.dst, RAX)
        a.load(d, RCX, int(inst.a.imm) * 8)
        a.keepInt(s, inst.dst, d)
    of irOutput:
      a.load(RCX, ContextReg, InputsAt)
      if s.isFloat(inst.a):
        a.fsave(a.floatIn(s, inst.a, FScratch0), RCX, int(inst.b.imm) * 8)
      else:
        a.save(a.intIn(s, inst.a, RAX), RCX, int(inst.b.imm) * 8)
    of irSize, irBufLen, irStrLen, irMapLen:
      a.payloadTo(s, inst.a, RAX)
      let d = s.destination(inst.dst, RAX)
      a.load(d, RAX, (case inst.op
                      of irSize: layout.listItems
                      of irBufLen: layout.bufLength
                      of irStrLen: layout.strText
                      else: layout.mapEntries))
      a.keepInt(s, inst.dst, d)
    of irItem: a.readItem(s, inst)
    of irBufItem: a.readBuffer(s, inst)
    of irBufSet: a.writeBuffer(s, inst)
    of irField, irNoField: a.readField(s, inst)
    of irCheckType: a.checkType(s, inst)
    of irCheckBufElem: a.checkBufElem(s, inst)
    of irCheckListKind:
      a.payloadTo(s, inst.a, RDI)
      a.checkByte(s, layout.listItemsKind, int(inst.key))
    of irUnboxInt, irUnboxFloat, irUnboxBool, irUnboxNil, irUnboxHeap:
      a.unbox(s, inst)
    of irBail: a.jump(s.bailLabel)
    of irIntToFloat:
      let n = a.intIn(s, inst.a, RAX)
      let d = s.destination(inst.dst, FScratch0)
      a.fzero(d)                 # cvtsi2sd keeps, and so waits for, the rest
      a.sse(0xF2, 0x2A, d, n, wide = true)
      a.keepFloat(s, inst.dst, d)
    of irAdd, irSub, irMul: a.arithmetic(s, inst)
    of irDiv, irRem: a.divide(s, inst)
    of irBitAnd, irBitOr, irBitXor: a.bitwise(s, inst)
    of irBitNot:
      let d = s.destination(inst.dst, RAX)
      a.intTo(s, inst.a, d)
      a.rex(true, 0, 0, d)
      a.put 0xF7
      a.modReg(2, d)                                     # not d
      a.keepInt(s, inst.dst, d)
    of irBitShl, irBitShr, irBitSar, irBitRotl, irBitRotr:
      a.intTo(s, inst.b, RCX)
      a.withImm(immCmp, RCX, 64)
      a.jumpIf(ccAe, s.bailLabel)
      a.intTo(s, inst.a, RAX)
      a.rex(true, 0, 0, RAX)
      a.put 0xD3
      a.modReg((case inst.op
                of irBitShl: 4
                of irBitShr: 5
                of irBitSar: 7
                of irBitRotl: 0
                else: 1), RAX)
      a.keepInt(s, inst.dst, RAX)
    of irBitClz:
      let done = a.newLabel
      a.intTo(s, inst.a, RCX)
      a.loadImm(RAX, 64)
      a.test(RCX)
      a.jumpIf(ccE, done)
      a.rex(true, RCX, 0, RCX)
      a.put 0x0F, 0xBD                                   # bsr rcx, rcx
      a.modReg(RCX, RCX)
      a.loadImm(RAX, 63)
      a.rr(0x2B, RAX, RCX)
      a.bindLabel(done)
      a.keepInt(s, inst.dst, RAX)
    of irBitCtz:
      let done = a.newLabel
      a.intTo(s, inst.a, RCX)
      a.loadImm(RAX, 64)
      a.test(RCX)
      a.jumpIf(ccE, done)
      a.rex(true, RAX, 0, RCX)
      a.put 0x0F, 0xBC                                   # bsf rax, rcx
      a.modReg(RAX, RCX)
      a.bindLabel(done)
      a.keepInt(s, inst.dst, RAX)
    of irBitPopcnt:
      # Portable baseline x86-64 SWAR popcount (no SSE4.2 POPCNT required).
      a.intTo(s, inst.a, RAX)
      a.movReg(RCX, RAX)
      a.shiftRight(RCX, 1)
      a.loadImm(RDX, 0x5555555555555555'i64)
      a.rr(0x23, RCX, RDX)
      a.rr(0x2B, RAX, RCX)
      a.movReg(RCX, RAX)
      a.shiftRight(RCX, 2)
      a.loadImm(RDX, 0x3333333333333333'i64)
      a.rr(0x23, RAX, RDX)
      a.rr(0x23, RCX, RDX)
      a.rr(0x03, RAX, RCX)
      a.movReg(RCX, RAX)
      a.shiftRight(RCX, 4)
      a.rr(0x03, RAX, RCX)
      a.loadImm(RDX, 0x0F0F0F0F0F0F0F0F'i64)
      a.rr(0x23, RAX, RDX)
      a.loadImm(RDX, 0x0101010101010101'i64)
      a.rex(true, RAX, 0, RDX)
      a.put 0x0F, 0xAF                                   # imul rax, rdx
      a.modReg(RAX, RDX)
      a.shiftRight(RAX, 56)
      a.keepInt(s, inst.dst, RAX)
    of irFAdd, irFSub, irFMul, irFDiv: a.floatArithmetic(s, inst)
    of irFSqrt: a.rootOf(s, inst)
    of irFFloor, irFCeil, irFTrunc: a.roundOf(s, inst)
    of irFAbs:
      let n = a.floatIn(s, inst.a, FScratch0)
      a.intFromFmov(RAX, n)
      a.shiftLeft(RAX, 1)
      a.shiftRight(RAX, 1)
      let d = s.destination(inst.dst, FScratch0)
      a.fmovFromInt(d, RAX)
      a.keepFloat(s, inst.dst, d)
    of irFloatToInt:
      a.sse(0xF2, 0x2C, RAX, a.floatIn(s, inst.a, FScratch0), wide = true)
      a.withImm(immCmp, RAX, 1)                          # low(int64): no fit
      a.jumpIf(ccO, s.bailLabel)
      a.keepInt(s, inst.dst, RAX)
    of irCmp, irFCmp:
      if inst.op == irCmp:
        a.compareInts(s, inst.a, inst.b)
        a.setIf(intCC(inst.cond), RAX)
      else:
        a.setFloats(s, inst)
      a.put 0x0F, 0xB6                                   # movzx eax, al
      a.modReg(RAX, RAX)
      a.keepInt(s, inst.dst, RAX)
    of irStrCmp: a.compareStrs(s, inst)
    of irStrAffix: a.strAffix(s, inst)
    of irJmp:
      if i + 1 >= s.fn.code.len or s.fn.code[i + 1].op != irLabel or
          s.fn.code[i + 1].target != inst.target:
        a.jump(label())
    of irBrTrue, irBrFalse:
      a.test(a.intIn(s, inst.a, RAX))
      a.jumpIf((if inst.op == irBrTrue: ccNe else: ccE), label())
    of irBrCmp, irBrNotCmp:
      a.compareInts(s, inst.a, inst.b)
      let cc = intCC(inst.cond)
      a.jumpIf((if inst.op == irBrCmp: cc else: cc.inverse), label())
    of irBrFCmp, irBrNotFCmp:
      a.branchFloats(s, inst, inst.op == irBrFCmp, label())
    of irCall:
      a.moveArgs(s, inst.args)
      a.call(entries[inst.callee])
      if inst.dst < 0: a.takeParams(s, inst.outs)
      elif s.fn.classes[inst.dst] == rcFloat: a.keepFloat(s, inst.dst, 0)
      else: a.keepInt(s, inst.dst, RAX)
    of irTailCall:
      a.moveArgs(s, inst.args)
      if inst.callee == index:
        a.jump(s.bodyLabel)
      else:
        a.epilogue(s)
        a.jump(entries[inst.callee])
    of irRet:
      if s.fn.ret in newKinds: a.moveArgs(s, inst.args)
      elif s.fn.ret == jkFloat: a.floatTo(s, inst.a, 0)
      else: a.intTo(s, inst.a, RAX)
      a.epilogue(s)
      a.put 0xC3
  true

proc emitEntry(a: var Asm, first: IrFunction, firstLabel, bailLabel, fullLabel: int) =
  ## The C-callable entry (`JitEntry`), and the bail that leaves through it.
  ## Compiled code calls nothing outside itself, so rsp needs no alignment.
  for r in EntrySaved:
    a.rex(false, 0, 0, r)
    a.put uint8(0x50 or (r and 7))                       # push
  a.movReg(ContextReg, RSI)
  a.save(RSP, ContextReg, SavedSpAt)
  a.save(RDI, ContextReg, InputsAt)
  a.movReg(8, RDI)
  # As `moveArgs` leaves them, memory first.
  for inRegisters in [false, true]:
    var ints, floats = 0
    for i, r in first.params:
      if first.classes[r] == rcFloat:
        if floats < FloatArgs:
          if inRegisters: a.fload(floats, 8, i * 8)
        elif not inRegisters:
          a.load(RAX, 8, i * 8)
          a.save(RAX, ContextReg, FloatOverflowAt + 8 * (floats - FloatArgs))
        inc floats
      else:
        if ints < IntArgs.len:
          if inRegisters: a.load(IntArgs[ints], 8, i * 8)
        elif not inRegisters:
          a.load(RAX, 8, i * 8)
          a.save(RAX, ContextReg, OverflowAt + 8 * (ints - IntArgs.len))
        inc ints
  a.call(firstLabel)
  if first.ret in newKinds:
    a.load(8, ContextReg, InputsAt)
    var ints, floats = 0
    for i, class in first.retClasses:
      if class == rcFloat:
        a.fsave(floats, 8, i * 8)
        inc floats
      else:
        a.save(IntArgs[ints], 8, i * 8)
        inc ints
  else:
    a.load(RCX, ContextReg, InputsAt)
    if first.ret == jkFloat: a.fsave(0, RCX, 0) else: a.save(RAX, RCX, 0)
  a.loadImm(RAX, 0)
  let leave = a.newLabel
  a.bindLabel(leave)
  for i in countdown(EntrySaved.high, 0):
    let r = EntrySaved[i]
    a.rex(false, 0, 0, r)
    a.put uint8(0x58 or (r and 7))                       # pop
  a.put 0xC3
  for (label, why) in [(bailLabel, JitBailed), (fullLabel, JitLogFull)]:
    a.bindLabel(label)
    a.load(RSP, ContextReg, SavedSpAt)
    a.loadImm(RAX, why)
    a.jump(leave)

proc generate*(functions: openArray[IrFunction]): seq[uint8] =
  ## Position-independent code whose first instruction is the entry to
  ## `functions[0]`. Empty when a function is too large to encode.
  var a: Asm
  var entries: seq[int]
  for _ in functions: entries.add a.newLabel
  let bail = a.newLabel
  let full = a.newLabel
  a.emitEntry(functions[0], entries[0], bail, full)
  for i in 0 ..< functions.len:
    if not a.emitFunction(functions, i, entries, bail, full): return @[]
  if not a.resolve: return @[]
  a.code
