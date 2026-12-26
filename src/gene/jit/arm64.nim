## The AArch64 backend: `ir` to machine code.
##
## Conventions inside a unit. Arguments arrive in x0-x7 and d0-d7, counted per
## class, and the result leaves in x0 or d0. x16, x17, d30 and d31 are scratch.
## x27 holds the lowest stack address compiled code may use, and x28 the
## `JitContext`. To bail, any function branches to one address that restores the
## stack pointer the entry saved and returns 1, dropping every frame between.

import ../types
import ./[abi, ir, regalloc]

type
  Asm = object
    code: seq[uint32]
    fixups: seq[tuple[at, label: int]]
    labels: seq[int]          ## label -> code index, or -1

const
  MaxRegArgs = 8
  Scratch0 = 16
  Scratch1 = 17
  FScratch0 = 30
  FScratch1 = 31
  LimitReg = 27
  ContextReg = 28
  FP = 29
  LR = 30
  SP = 31
  ZR = 31
  EntryFrame = 176
  LogTopAt = 152             ## of the `JitContext`; its end follows
  FunctionAlign = 16         ## instructions, a 64-byte line

let registers = RegFile(
  callerSaved: [rcInt: @[9, 10, 11, 12, 13, 14, 15],
                rcFloat: @[16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29]],
  calleeSaved: [rcInt: @[19, 20, 21, 22, 23, 24, 25, 26],
                rcFloat: @[8, 9, 10, 11, 12, 13, 14, 15]])

# --- Encoding ----------------------------------------------------------------

proc put(a: var Asm, word: uint32) {.inline.} = a.code.add word

proc newLabel(a: var Asm): int =
  a.labels.add -1
  a.labels.high

proc bindLabel(a: var Asm, label: int) = a.labels[label] = a.code.len

proc rrr(a: var Asm, base: uint32, d, n, m: int) =
  a.put base or uint32(m) shl 16 or uint32(n) shl 5 or uint32(d)

proc movReg(a: var Asm, d, n: int) =
  if d != n: a.rrr(0xAA0003E0'u32, d, 0, n)              # orr d, xzr, n

proc fmovReg(a: var Asm, d, n: int) =
  if d != n: a.rrr(0x1E604000'u32, d, n, 0)

proc fmovFromInt(a: var Asm, d, n: int) = a.rrr(0x9E670000'u32, d, n, 0)

proc addImm(a: var Asm, d, n, value: int) =              # add d, n, #value (sp ok)
  a.put 0x91000000'u32 or uint32(value) shl 10 or uint32(n) shl 5 or uint32(d)

proc subImm(a: var Asm, d, n, value: int) =
  a.put 0xD1000000'u32 or uint32(value) shl 10 or uint32(n) shl 5 or uint32(d)

proc loadImm(a: var Asm, d: int, value: int64) =
  ## As few 16-bit moves as the value needs, from zeros or from ones.
  let bits = cast[uint64](value)
  var zeros, ones = 0
  for i in 0 .. 3:
    let part = (bits shr (16 * i)) and 0xFFFF
    if part == 0: inc zeros
    if part == 0xFFFF: inc ones
  let inverted = ones > zeros
  let filler = if inverted: 0xFFFF'u64 else: 0'u64
  var first = true
  for i in 0 .. 3:
    let part = (bits shr (16 * i)) and 0xFFFF
    if part == filler and not (first and i == 3): continue
    let shift = uint32(i) shl 21
    if first:
      let base = if inverted: 0x92800000'u32 else: 0xD2800000'u32  # movn, movz
      let field = if inverted: part xor 0xFFFF else: part
      a.put base or shift or uint32(field) shl 5 or uint32(d)
      first = false
    else:
      a.put 0xF2800000'u32 or shift or uint32(part) shl 5 or uint32(d)  # movk

proc loadStore(a: var Asm, base: uint32, r, n, offset: int) =
  ## 64-bit, at a multiple of 8 below 32768.
  a.put base or uint32(offset div 8) shl 10 or uint32(n) shl 5 or uint32(r)

proc ldr(a: var Asm, r, n, offset: int) = a.loadStore(0xF9400000'u32, r, n, offset)
proc str(a: var Asm, r, n, offset: int) = a.loadStore(0xF9000000'u32, r, n, offset)
proc fldr(a: var Asm, r, n, offset: int) = a.loadStore(0xFD400000'u32, r, n, offset)
proc fstr(a: var Asm, r, n, offset: int) = a.loadStore(0xFD000000'u32, r, n, offset)

type CC = enum
  ccEq = 0, ccNe = 1, ccHs = 2, ccLo = 3, ccMi = 4, ccPl = 5, ccVs = 6, ccHi = 8,
  ccLs = 9, ccGe = 10, ccLt = 11, ccGt = 12, ccLe = 13

proc inverse(cc: CC): CC = CC(ord(cc) xor 1)

proc intCC(cond: Cond): CC =
  case cond
  of cEq: ccEq
  of cNe: ccNe
  of cLt: ccLt
  of cGt: ccGt
  of cLe: ccLe
  of cGe: ccGe

proc floatCC(cond: Cond): CC =
  ## False for an unordered pair, except `cNe`. The inverse of each is then
  ## true for it, which is what branching on "does not hold" needs.
  case cond
  of cEq: ccEq
  of cNe: ccNe
  of cLt: ccMi
  of cGt: ccGt
  of cLe: ccLs
  of cGe: ccGe

proc jump(a: var Asm, label: int) =
  a.fixups.add (a.code.len, label)
  a.put 0x14000000'u32

proc call(a: var Asm, label: int) =
  a.fixups.add (a.code.len, label)
  a.put 0x94000000'u32

proc jumpIf(a: var Asm, cc: CC, label: int) =
  a.fixups.add (a.code.len, label)
  a.put 0x54000000'u32 or uint32(ord(cc))

proc jumpZero(a: var Asm, r, label: int, zero: bool) =
  a.fixups.add (a.code.len, label)
  a.put (if zero: 0xB4000000'u32 else: 0xB5000000'u32) or uint32(r)

proc cset(a: var Asm, d: int, cc: CC) =                  # csinc d, xzr, xzr, !cc
  a.put 0x9A9F07E0'u32 or uint32(ord(cc.inverse)) shl 12 or uint32(d)

proc resolve(a: var Asm): bool =
  for (at, label) in a.fixups:
    let distance = a.labels[label] - at
    let word = a.code[at]
    if (word and 0x7C000000'u32) == 0x14000000'u32:      # b, bl
      if abs(distance) >= 1 shl 25: return false
      a.code[at] = word or (cast[uint32](int32(distance)) and 0x03FFFFFF'u32)
    else:                                                # b.cond, cbz, cbnz
      if abs(distance) >= 1 shl 18: return false
      a.code[at] = word or
        (cast[uint32](int32(distance)) and 0x7FFFF'u32) shl 5
  true

# --- Functions ---------------------------------------------------------------

type FnState = object
  fn: IrFunction
  alloc: Allocation
  labelBase: int
  bodyLabel, bailLabel, fullLabel: int
  frame: int                 ## bytes, 0 for a frameless leaf
  slotBase: int

proc slotOffset(s: FnState, slot: int): int = s.slotBase + slot * 8

proc intIn(a: var Asm, s: FnState, o: Opnd, scratch: int): int =
  ## The register that holds `o`, loading a constant or a spill into `scratch`.
  case o.kind
  of okImm:
    if o.imm == 0: return ZR
    a.loadImm(scratch, o.imm)
    scratch
  of okReg:
    let home = s.alloc.homes[o.reg]
    if home.kind == hkReg: return home.index
    a.ldr(scratch, SP, s.slotOffset(home.index))
    scratch
  of okNone: ZR

proc baseIn(a: var Asm, s: FnState, o: Opnd, scratch: int): int =
  ## `intIn` for an instruction with an immediate form, where 31 is sp, not
  ## zero.
  result = a.intIn(s, o, scratch)
  if result == ZR:
    a.loadImm(scratch, 0)
    result = scratch

proc floatIn(a: var Asm, s: FnState, o: Opnd, scratch: int): int =
  let home = s.alloc.homes[o.reg]
  if home.kind == hkReg: return home.index
  a.fldr(scratch, SP, s.slotOffset(home.index))
  scratch

proc destination(s: FnState, r: VReg, scratch: int): int =
  let home = s.alloc.homes[r]
  if home.kind == hkReg: home.index else: scratch

proc finish(a: var Asm, s: FnState, r: VReg, held: int) =
  ## Store a result computed in a scratch register to its frame slot.
  let home = s.alloc.homes[r]
  if home.kind == hkSlot:
    if s.fn.classes[r] == rcFloat: a.fstr(held, SP, s.slotOffset(home.index))
    else: a.str(held, SP, s.slotOffset(home.index))

proc moveArgs(a: var Asm, s: FnState, args: openArray[Opnd]) =
  ## No home is an argument register, so the moves cannot overwrite a source.
  var ints, floats = 0
  for arg in args:
    if arg.kind == okReg and s.fn.classes[arg.reg] == rcFloat:
      a.fmovReg(floats, a.floatIn(s, arg, floats))
      inc floats
    else:
      a.movReg(ints, a.intIn(s, arg, ints))
      inc ints

proc takeWords(a: var Asm, s: FnState, regs: openArray[VReg]) =
  ## Arguments, or the fields of a result, from the registers they come in.
  var ints, floats = 0
  for r in regs:
    let home = s.alloc.homes[r]
    if s.fn.classes[r] == rcFloat:
      case home.kind
      of hkReg: a.fmovReg(home.index, floats)
      of hkSlot: a.fstr(floats, SP, s.slotOffset(home.index))
      of hkNone: discard
      inc floats
    else:
      case home.kind
      of hkReg: a.movReg(home.index, ints)
      of hkSlot: a.str(ints, SP, s.slotOffset(home.index))
      of hkNone: discard
      inc ints

proc saveRestore(a: var Asm, s: FnState, save: bool) =
  var offset = 16
  for r in s.alloc.saved[rcInt]:
    if save: a.str(r, SP, offset) else: a.ldr(r, SP, offset)
    offset += 8
  for r in s.alloc.saved[rcFloat]:
    if save: a.fstr(r, SP, offset) else: a.fldr(r, SP, offset)
    offset += 8

proc prologue(a: var Asm, s: FnState) =
  if s.frame == 0: return
  a.subImm(SP, SP, s.frame)
  a.put 0xA9000000'u32 or uint32(LR) shl 10 or uint32(SP) shl 5 or uint32(FP) # stp
  a.addImm(FP, SP, 0)
  if s.alloc.hasCalls:
    # Only a function that calls can be part of a deep recursion.
    a.put 0xEB3B63FF'u32                                 # cmp sp, x27
    a.jumpIf(ccLo, s.bailLabel)
  a.saveRestore(s, true)

proc epilogue(a: var Asm, s: FnState) =
  if s.frame == 0: return
  a.saveRestore(s, false)
  a.put 0xA9400000'u32 or uint32(LR) shl 10 or uint32(SP) shl 5 or uint32(FP) # ldp
  a.addImm(SP, SP, s.frame)

proc compareInts(a: var Asm, s: FnState, x, y: Opnd) =
  let n = a.baseIn(s, x, Scratch0)
  if y.kind == okImm and y.imm >= 0 and y.imm < 4096:
    a.put 0xF100001F'u32 or uint32(y.imm) shl 10 or uint32(n) shl 5
  elif y.kind == okImm and y.imm < 0 and y.imm > -4096:
    a.put 0xB100001F'u32 or uint32(-y.imm) shl 10 or uint32(n) shl 5   # cmn
  else:
    a.rrr(0xEB00001F'u32, 0, n, a.intIn(s, y, Scratch1))

proc compareFloats(a: var Asm, s: FnState, x, y: Opnd) =
  let n = a.floatIn(s, x, FScratch0)
  a.rrr(0x1E602000'u32, 0, n, a.floatIn(s, y, FScratch1))

proc addSub(a: var Asm, s: FnState, inst: IrInst) =
  let d = s.destination(inst.dst, Scratch0)
  var x = inst.a
  var y = inst.b
  var adding = inst.op == irAdd
  if adding and x.kind == okImm: swap(x, y)
  let n = a.baseIn(s, x, Scratch0)
  if y.kind == okImm and y.imm > -4096 and y.imm < 4096:
    if y.imm < 0: adding = not adding
    a.put (if adding: 0xB1000000'u32 else: 0xF1000000'u32) or
      uint32(abs(y.imm)) shl 10 or uint32(n) shl 5 or uint32(d)
  else:
    a.rrr((if adding: 0xAB000000'u32 else: 0xEB000000'u32), d, n,
          a.intIn(s, y, Scratch1))
  a.jumpIf(ccVs, s.bailLabel)
  a.finish(s, inst.dst, d)

proc multiply(a: var Asm, s: FnState, inst: IrInst) =
  let n = a.intIn(s, inst.a, Scratch0)
  let m = a.intIn(s, inst.b, Scratch1)
  let d = s.destination(inst.dst, Scratch0)
  # The high half must be the sign of the low half. It goes to an argument
  # register, which holds nothing between instructions.
  a.rrr(0x9B407C00'u32, 0, n, m)                         # smulh x0
  a.rrr(0x9B007C00'u32, d, n, m)                         # mul
  a.put 0xEB80FC1F'u32 or uint32(d) shl 16               # cmp x0, d, asr #63
  a.jumpIf(ccNe, s.bailLabel)
  a.finish(s, inst.dst, d)

proc divide(a: var Asm, s: FnState, inst: IrInst) =
  let n = a.intIn(s, inst.a, Scratch0)
  let m = a.intIn(s, inst.b, Scratch1)
  let d = s.destination(inst.dst, Scratch0)
  if inst.b.kind != okImm:
    a.jumpZero(m, s.bailLabel, zero = true)
  elif inst.b.imm == 0:
    a.jump(s.bailLabel)
  if inst.op == irDiv:
    if inst.b.kind != okImm or inst.b.imm == -1:
      # The one quotient past int64: low(int64) / -1.
      let safe = a.newLabel
      a.put 0xB100041F'u32 or uint32(m) shl 5            # cmn m, #1
      a.jumpIf(ccNe, safe)
      a.rrr(0xEB00001F'u32, 0, ZR, n)                    # cmp xzr, n
      a.jumpIf(ccVs, s.bailLabel)
      a.bindLabel(safe)
    a.rrr(0x9AC00C00'u32, d, n, m)                       # sdiv
  else:
    a.rrr(0x9AC00C00'u32, 0, n, m)                       # sdiv x0
    a.put 0x9B008000'u32 or uint32(m) shl 16 or uint32(n) shl 10 or uint32(d) # msub
  a.finish(s, inst.dst, d)

# --- Heap reads ---------------------------------------------------------------
# x0-x7 hold nothing between instructions, so a read works in them.

proc shiftRight(a: var Asm, d, n, by: int) =             # lsr
  a.put 0xD340FC00'u32 or uint32(by) shl 16 or uint32(n) shl 5 or uint32(d)

proc payload(a: var Asm, d, n: int) =                    # ubfx d, n, #0, #48
  a.put 0xD340BC00'u32 or uint32(n) shl 5 or uint32(d)

proc compareTag(a: var Asm, n: int, tag: uint64) =
  ## Leaves the value's own tag in x6.
  a.shiftRight(6, n, layout.tagShift)
  a.loadImm(7, int64(tag))
  a.rrr(0xEB00001F'u32, 0, 6, 7)

proc findField(a: var Asm, s: FnState, inst: IrInst, found, missing: int) =
  ## To `found` with the entry's address in x3, or to `missing`.
  let base = a.intIn(s, inst.a, Scratch0)
  let table = if inst.heap == jkMap: layout.mapEntries else: layout.nodeProps
  a.payload(0, base)
  a.ldr(1, 0, table)                                     # length
  a.ldr(3, 0, table + 8)
  a.loadImm(4, cast[int64](inst.key))
  let scan = a.newLabel
  let hint = if inst.hint >= 0 and inst.hint < 64: int(inst.hint) else: 0
  if hint > 0:
    # Where it was when this was compiled, before looking from the start.
    a.put 0xF100001F'u32 or uint32(hint) shl 10 or 1'u32 shl 5     # cmp x1
    a.jumpIf(ccLs, scan)
    a.ldr(5, 3, 8 + hint * 16)
    a.rrr(0xEB00001F'u32, 0, 5, 4)
    a.jumpIf(ccNe, scan)
    a.addImm(3, 3, 8 + hint * 16)
    a.jump(found)
    a.bindLabel(scan)
  a.jumpZero(1, missing, zero = true)
  a.addImm(3, 3, 8)
  let top = a.newLabel
  a.bindLabel(top)
  a.ldr(5, 3, 0)
  a.rrr(0xEB00001F'u32, 0, 5, 4)
  a.jumpIf(ccEq, found)
  a.addImm(3, 3, 16)
  a.put 0xF1000421'u32                                   # subs x1, x1, #1
  a.jumpIf(ccNe, top)
  a.jump(missing)

proc readField(a: var Asm, s: FnState, inst: IrInst) =
  let found = a.newLabel
  if inst.op == irField:
    a.findField(s, inst, found, s.bailLabel)
    a.bindLabel(found)
    let d = s.destination(inst.dst, Scratch0)
    a.ldr(d, 3, 8)
    a.finish(s, inst.dst, d)
  else:
    let absent = a.newLabel
    a.findField(s, inst, s.bailLabel, absent)
    a.bindLabel(absent)

proc itemIndex(a: var Asm, s: FnState, given: Opnd) =
  ## The index `given`, below the length in x1, to x3.
  if given.kind == okImm:
    a.loadImm(3, given.imm)
    if given.imm < 0: a.rrr(0x8B000000'u32, 3, 3, 1)
  else:
    # A negative index counts from the end.
    let index = a.intIn(s, given, Scratch1)
    a.rrr(0x8B000000'u32, 3, index, 1)                   # add
    a.put 0xF100001F'u32 or uint32(index) shl 5          # cmp index, #0
    a.put 0x9A80B000'u32 or uint32(index) shl 16 or 3'u32 shl 5 or 3'u32 # csel lt
  a.rrr(0xEB00001F'u32, 0, 3, 1)
  a.jumpIf(ccHs, s.bailLabel)

proc readItem(a: var Asm, s: FnState, inst: IrInst) =
  a.payload(0, a.intIn(s, inst.a, Scratch0))
  a.ldr(1, 0, layout.listItems)                          # length
  a.ldr(2, 0, layout.listItems + 8)
  a.itemIndex(s, inst.b)
  a.addImm(2, 2, 8)
  let d = s.destination(inst.dst, Scratch0)
  a.put 0xF8607800'u32 or 3'u32 shl 16 or 2'u32 shl 5 or uint32(d) # ldr d,[x2,x3,lsl 3]
  a.finish(s, inst.dst, d)

proc readBuffer(a: var Asm, s: FnState, inst: IrInst) =
  a.payload(0, a.intIn(s, inst.a, Scratch0))
  a.ldr(1, 0, layout.bufLength)
  a.itemIndex(s, inst.b)
  a.ldr(2, 0, layout.bufItems + 8)
  a.addImm(2, 2, 8)
  let storage = storageOf(inst.heap)
  # A load from [x2, x3, lsl #scale], extended to 64 bits.
  template load(base: uint32, t: int) =
    a.put base or 3'u32 shl 16 or 2'u32 shl 5 or uint32(t)
  if storage in {bskF32, bskF64}:
    let d = s.destination(inst.dst, FScratch0)
    if storage == bskF64: load(0xFC607800'u32, d)
    else:
      load(0xBC607800'u32, d)
      a.rrr(0x1E22C000'u32, d, d, 0)                     # fcvt d, s
    a.finish(s, inst.dst, d)
    return
  let d = s.destination(inst.dst, Scratch0)
  load((case storage
        of bskI8: 0x38A07800'u32
        of bskU8: 0x38607800'u32
        of bskI16: 0x78A07800'u32
        of bskU16: 0x78607800'u32
        of bskI32: 0xB8A07800'u32
        of bskU32: 0xB8607800'u32
        else: 0xF8607800'u32), d)
  if storage == bskU64:
    a.put 0xF100001F'u32 or uint32(d) shl 5              # cmp d, #0
    a.jumpIf(ccLt, s.bailLabel)
  a.finish(s, inst.dst, d)

proc shiftedAdd(a: var Asm, d, n, m, by: int) =           # add d, n, m, lsl #by
  a.put 0x8B000000'u32 or uint32(m) shl 16 or uint32(by) shl 10 or
    uint32(n) shl 5 or uint32(d)

proc extendTo(a: var Asm, d, n, bits: int, signed: bool) = # sbfx, ubfx from bit 0
  a.put (if signed: 0x93400000'u32 else: 0xD3400000'u32) or
    uint32(bits - 1) shl 10 or uint32(n) shl 5 or uint32(d)

proc writeBuffer(a: var Asm, s: FnState, inst: IrInst) =
  a.payload(0, a.intIn(s, inst.a, Scratch0))
  a.ldr(1, 0, layout.bufLength)
  a.itemIndex(s, inst.b)
  a.ldr(2, 0, layout.bufItems + 8)
  a.addImm(2, 2, 8)
  let storage = storageOf(inst.heap)
  let bytes = bufferElementBytes(storage)
  let scale = case bytes
    of 1: 0
    of 2: 1
    of 4: 2
    else: 3
  a.shiftedAdd(2, 2, 3, scale)
  template compare(n, m: int) = a.rrr(0xEB00001F'u32, 0, n, m)
  let floats = storage in {bskF32, bskF64}
  var value = if floats: a.floatIn(s, inst.args[0], FScratch0)
              else: a.intIn(s, inst.args[0], Scratch0)
  case storage
  of bskI8, bskI16, bskI32, bskU8, bskU16, bskU32:
    a.extendTo(4, value, bytes * 8, storage in {bskI8, bskI16, bskI32})
    compare(4, value)
    a.jumpIf(ccNe, s.bailLabel)
  of bskU64:
    compare(value, ZR)
    a.jumpIf(ccLt, s.bailLabel)
  of bskF32:
    # Finite and past the largest float32 is an error, not an infinity.
    let fits = a.newLabel
    a.rrr(0x9E660000'u32, 4, value, 0)                   # fmov x4, d
    a.extendTo(4, 4, 63, signed = false)
    a.loadImm(5, cast[int64](F32Largest))
    compare(4, 5)
    a.jumpIf(ccLs, fits)
    a.loadImm(5, cast[int64](Inf))
    compare(4, 5)
    a.jumpIf(ccLo, s.bailLabel)
    a.bindLabel(fits)
    a.rrr(0x1E624000'u32, 0, value, 0)                   # fcvt s0, d
    value = 0
  else: discard
  # The old value, before anything changes.
  a.ldr(5, ContextReg, LogTopAt)
  a.ldr(6, ContextReg, LogTopAt + 8)
  compare(5, 6)
  a.jumpIf(ccHs, s.fullLabel)
  let size = uint32(scale) shl 30
  a.rrr(0x39400000'u32 or size, 7, 2, 0)                 # ldr x7, [x2]
  a.loadImm(6, int64(scale) shl 56)
  a.rrr(0xAA000000'u32, 6, 6, 2)                         # orr
  a.str(6, 5, 0)
  a.str(7, 5, 8)
  a.addImm(5, 5, 16)
  a.str(5, ContextReg, LogTopAt)
  a.rrr((if floats: 0x3D000000'u32 else: 0x39000000'u32) or size, value, 2, 0)

proc checkByte(a: var Asm, s: FnState, offset, wanted: int) =
  ## Bail unless the byte at x0 + offset is `wanted`.
  a.put 0x39400000'u32 or uint32(offset) shl 10 or 5'u32 # ldrb w5, [x0, ..]
  a.put 0xF100001F'u32 or uint32(wanted) shl 10 or 5'u32 shl 5 # cmp x5
  a.jumpIf(ccNe, s.bailLabel)

proc checkType(a: var Asm, s: FnState, inst: IrInst) =
  a.payload(0, a.intIn(s, inst.a, Scratch0))
  a.ldr(5, 0, layout.nodeHead)
  a.loadImm(4, cast[int64](inst.key))
  a.rrr(0xEB00001F'u32, 0, 5, 4)
  a.jumpIf(ccNe, s.bailLabel)
  # An instance still under construction takes no messages.
  a.put 0x39400000'u32 or uint32(layout.nodeConstructing) shl 10 or 5'u32 # ldrb
  a.jumpZero(5, s.bailLabel, zero = false)

proc checkBufElem(a: var Asm, s: FnState, inst: IrInst) =
  a.payload(0, a.intIn(s, inst.a, Scratch0))
  a.ldr(5, 0, layout.bufElemType)
  a.loadImm(4, cast[int64](inst.key))
  a.rrr(0xEB00001F'u32, 0, 5, 4)
  a.jumpIf(ccNe, s.bailLabel)

proc unbox(a: var Asm, s: FnState, inst: IrInst) =
  let n = a.intIn(s, inst.a, Scratch0)
  case inst.op
  of irUnboxInt:
    a.compareTag(n, layout.intTag)
    a.jumpIf(ccNe, s.bailLabel)
    let d = s.destination(inst.dst, Scratch0)
    a.put 0x9340BC00'u32 or uint32(n) shl 5 or uint32(d) # sbfx d, n, #0, #48
    a.finish(s, inst.dst, d)
  of irUnboxFloat:
    let d = s.destination(inst.dst, FScratch0)
    let stored = a.newLabel
    let done = a.newLabel
    a.jumpZero(n, s.bailLabel, zero = true)              # nil
    a.compareTag(n, layout.floatLimit)
    a.jumpIf(ccLo, stored)
    a.loadImm(7, int64(layout.floatZeroTag))
    a.rrr(0xEB00001F'u32, 0, 6, 7)
    a.jumpIf(ccNe, s.bailLabel)
    a.fmovFromInt(d, ZR)
    a.jump(done)
    a.bindLabel(stored)
    a.fmovFromInt(d, n)
    a.bindLabel(done)
    a.finish(s, inst.dst, d)
  of irUnboxBool:
    a.loadImm(7, cast[int64](FALSE.bits))
    a.rrr(0xCB000000'u32, 6, n, 7)                       # sub
    a.put 0xF10004DF'u32                                 # cmp x6, #1
    a.jumpIf(ccHi, s.bailLabel)
    let d = s.destination(inst.dst, Scratch0)
    a.movReg(d, 6)
    a.finish(s, inst.dst, d)
  of irUnboxNil: a.jumpZero(n, s.bailLabel, zero = false)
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
      a.payload(0, n)
      a.checkByte(s, layout.objKind, layout.bufferObject)
      a.checkByte(s, layout.bufStorage, ord(storageOf(inst.heap)))
    let d = s.destination(inst.dst, Scratch0)
    a.movReg(d, n)
    a.finish(s, inst.dst, d)

proc compareStrs(a: var Asm, s: FnState, inst: IrInst) =
  ## The same object, or as many bytes and the same ones.
  let same = a.newLabel
  let differ = a.newLabel
  let done = a.newLabel
  template indexed(base: uint32, t, n, m: int) =
    a.put base or uint32(m) shl 16 or uint32(n) shl 5 or uint32(t)
  template compare(n, m: int) = a.rrr(0xEB00001F'u32, 0, n, m)
  let x = a.intIn(s, inst.a, Scratch0)
  let y = a.intIn(s, inst.b, Scratch1)
  compare(x, y)
  a.jumpIf(ccEq, same)
  a.payload(0, x)
  a.payload(1, y)
  a.ldr(2, 0, layout.strText)                            # lengths
  a.ldr(3, 1, layout.strText)
  compare(2, 3)
  a.jumpIf(ccNe, differ)
  a.jumpZero(2, same, zero = true)
  a.ldr(0, 0, layout.strText + 8)
  a.ldr(1, 1, layout.strText + 8)
  a.addImm(0, 0, 8)
  a.addImm(1, 1, 8)
  let short = a.newLabel
  let words = a.newLabel
  let last = a.newLabel
  a.put 0xF100205F'u32                                   # cmp x2, #8
  a.jumpIf(ccLo, short)
  # Eight bytes at a time, then the last eight, which may overlap.
  a.subImm(3, 2, 8)
  a.loadImm(4, 0)
  a.bindLabel(words)
  compare(4, 3)
  a.jumpIf(ccHs, last)
  indexed(0xF8606800'u32, 5, 0, 4)                       # ldr x5, [x0, x4]
  indexed(0xF8606800'u32, 6, 1, 4)
  a.addImm(4, 4, 8)
  compare(5, 6)
  a.jumpIf(ccEq, words)
  a.jump(differ)
  a.bindLabel(last)
  indexed(0xF8606800'u32, 5, 0, 3)
  indexed(0xF8606800'u32, 6, 1, 3)
  compare(5, 6)
  a.jumpIf(ccEq, same)
  a.jump(differ)
  a.bindLabel(short)
  a.subImm(2, 2, 1)
  indexed(0x38606800'u32, 5, 0, 2)                       # ldrb w5, [x0, x2]
  indexed(0x38606800'u32, 6, 1, 2)
  compare(5, 6)
  a.jumpIf(ccNe, differ)
  a.jumpZero(2, short, zero = false)
  let d = s.destination(inst.dst, Scratch0)
  a.bindLabel(same)
  a.loadImm(d, ord(inst.cond == cEq))
  a.jump(done)
  a.bindLabel(differ)
  a.loadImm(d, ord(inst.cond != cEq))
  a.bindLabel(done)
  a.finish(s, inst.dst, d)

proc strAffix(a: var Asm, s: FnState, inst: IrInst) =
  ## starts_with? (`cEq`) or ends_with? (`cNe`) on two Strs.
  let matched = a.newLabel
  let missed = a.newLabel
  let done = a.newLabel
  let loop = a.newLabel
  template indexed(base: uint32, t, n, m: int) =
    a.put base or uint32(m) shl 16 or uint32(n) shl 5 or uint32(t)
  template compare(n, m: int) = a.rrr(0xEB00001F'u32, 0, n, m)
  let x = a.intIn(s, inst.a, Scratch0)
  let y = a.intIn(s, inst.b, Scratch1)
  a.payload(0, x)
  a.payload(1, y)
  a.ldr(2, 0, layout.strText)                            # hayLen
  a.ldr(3, 1, layout.strText)                            # nedLen
  a.jumpZero(3, matched, zero = true)
  compare(2, 3)
  a.jumpIf(ccLo, missed)
  a.ldr(0, 0, layout.strText + 8)
  a.ldr(1, 1, layout.strText + 8)
  a.addImm(0, 0, 8)
  a.addImm(1, 1, 8)
  if inst.cond == cNe:                                   # ends_with?
    a.rrr(0xCB000000'u32, 2, 2, 3)                       # sub x2, x2, x3
    a.rrr(0x8B000000'u32, 0, 0, 2)                       # add x0, x0, x2
  a.bindLabel(loop)
  a.subImm(3, 3, 1)
  indexed(0x38606800'u32, 5, 0, 3)                       # ldrb w5, [x0, x3]
  indexed(0x38606800'u32, 6, 1, 3)                       # ldrb w6, [x1, x3]
  compare(5, 6)
  a.jumpIf(ccNe, missed)
  a.jumpZero(3, loop, zero = false)
  let d = s.destination(inst.dst, Scratch0)
  a.bindLabel(matched)
  a.loadImm(d, 1)
  a.jump(done)
  a.bindLabel(missed)
  a.loadImm(d, 0)
  a.bindLabel(done)
  a.finish(s, inst.dst, d)

proc emitFunction(a: var Asm, functions: openArray[IrFunction], index: int,
                  entries: openArray[int], bailLabel, fullLabel: int): bool =
  var s = FnState(fn: functions[index], bailLabel: bailLabel,
                  fullLabel: fullLabel)
  s.alloc = s.fn.allocate(registers)
  s.labelBase = a.labels.len
  for _ in 0 ..< s.fn.labels: discard a.newLabel
  s.bodyLabel = a.newLabel
  let savedCount = s.alloc.saved[rcInt].len + s.alloc.saved[rcFloat].len
  if s.alloc.hasCalls or savedCount > 0 or s.alloc.slots > 0:
    s.slotBase = 16 + savedCount * 8
    s.frame = (s.slotBase + s.alloc.slots * 8 + 15) div 16 * 16
    if s.frame >= 4096: return false
  # Where a function starts against the fetch blocks is worth up to 40% to a
  # small recursive one.
  while a.code.len mod FunctionAlign != 0: a.put 0xD503201F'u32    # nop
  a.bindLabel(entries[index])
  a.prologue(s)
  a.bindLabel(s.bodyLabel)
  a.takeWords(s, s.fn.params)
  for i, inst in s.fn.code:
    template label(): int = s.labelBase + int(inst.target)
    case inst.op
    of irLabel: a.bindLabel(label())
    of irMov:
      if s.fn.classes[inst.dst] == rcFloat:
        let d = s.destination(inst.dst, FScratch0)
        a.fmovReg(d, a.floatIn(s, inst.a, d))
        a.finish(s, inst.dst, d)
      else:
        let d = s.destination(inst.dst, Scratch0)
        a.movReg(d, a.intIn(s, inst.a, d))
        a.finish(s, inst.dst, d)
    of irFConst:
      let d = s.destination(inst.dst, FScratch0)
      a.fmovFromInt(d, a.intIn(s, inst.a, Scratch0))
      a.finish(s, inst.dst, d)
    of irInput:
      a.ldr(Scratch1, ContextReg, 16)
      if s.fn.classes[inst.dst] == rcFloat:
        let d = s.destination(inst.dst, FScratch0)
        a.fldr(d, Scratch1, int(inst.a.imm) * 8)
        a.finish(s, inst.dst, d)
      else:
        let d = s.destination(inst.dst, Scratch0)
        a.ldr(d, Scratch1, int(inst.a.imm) * 8)
        a.finish(s, inst.dst, d)
    of irOutput:
      if inst.a.kind == okReg and s.fn.classes[inst.a.reg] == rcFloat:
        let held = a.floatIn(s, inst.a, FScratch0)
        a.ldr(Scratch1, ContextReg, 16)
        a.fstr(held, Scratch1, int(inst.b.imm) * 8)
      else:
        let held = a.intIn(s, inst.a, Scratch0)
        a.ldr(Scratch1, ContextReg, 16)
        a.str(held, Scratch1, int(inst.b.imm) * 8)
    of irSize, irBufLen, irStrLen, irMapLen:
      a.payload(0, a.intIn(s, inst.a, Scratch0))
      let d = s.destination(inst.dst, Scratch0)
      a.ldr(d, 0, (case inst.op
                   of irSize: layout.listItems
                   of irBufLen: layout.bufLength
                   of irStrLen: layout.strText
                   else: layout.mapEntries))
      a.finish(s, inst.dst, d)
    of irItem: a.readItem(s, inst)
    of irBufItem: a.readBuffer(s, inst)
    of irBufSet: a.writeBuffer(s, inst)
    of irField, irNoField: a.readField(s, inst)
    of irCheckType: a.checkType(s, inst)
    of irCheckBufElem: a.checkBufElem(s, inst)
    of irCheckListKind:
      a.payload(0, a.intIn(s, inst.a, Scratch0))
      a.checkByte(s, layout.listItemsKind, int(inst.key))
    of irUnboxInt, irUnboxFloat, irUnboxBool, irUnboxNil, irUnboxHeap:
      a.unbox(s, inst)
    of irBail: a.jump(s.bailLabel)
    of irIntToFloat:
      let d = s.destination(inst.dst, FScratch0)
      a.rrr(0x9E620000'u32, d, a.intIn(s, inst.a, Scratch0), 0)   # scvtf
      a.finish(s, inst.dst, d)
    of irAdd, irSub: a.addSub(s, inst)
    of irMul: a.multiply(s, inst)
    of irDiv, irRem: a.divide(s, inst)
    of irBitAnd, irBitOr, irBitXor:
      let n = a.intIn(s, inst.a, Scratch0)
      let m = a.intIn(s, inst.b, Scratch1)
      let d = s.destination(inst.dst, Scratch0)
      a.rrr((case inst.op
             of irBitAnd: 0x8A000000'u32
             of irBitOr: 0xAA000000'u32
             else: 0xCA000000'u32), d, n, m)
      a.finish(s, inst.dst, d)
    of irBitNot:
      let m = a.intIn(s, inst.a, Scratch0)
      let d = s.destination(inst.dst, Scratch0)
      a.rrr(0xAA200000'u32, d, ZR, m)                    # orn d, xzr, m (mvn)
      a.finish(s, inst.dst, d)
    of irBitShl, irBitShr, irBitSar, irBitRotl, irBitRotr:
      let n = a.intIn(s, inst.a, Scratch0)
      let m = a.intIn(s, inst.b, Scratch1)
      a.put 0xF101001F'u32 or uint32(m) shl 5            # cmp m, #64
      a.jumpIf(ccHs, s.bailLabel)
      let d = s.destination(inst.dst, Scratch0)
      if inst.op == irBitRotl:
        a.rrr(0xCB000000'u32, 0, ZR, m)                  # neg x0, m
        a.rrr(0x9AC02C00'u32, d, n, 0)                   # rorv d, n, x0
      else:
        a.rrr((case inst.op
               of irBitShl: 0x9AC02000'u32               # lslv
               of irBitShr: 0x9AC02400'u32               # lsrv
               of irBitSar: 0x9AC02800'u32               # asrv
               else: 0x9AC02C00'u32), d, n, m)           # rorv
      a.finish(s, inst.dst, d)
    of irBitClz:
      let n = a.intIn(s, inst.a, Scratch0)
      let d = s.destination(inst.dst, Scratch0)
      a.put 0xDAC01000'u32 or uint32(n) shl 5 or uint32(d)  # clz d, n
      a.finish(s, inst.dst, d)
    of irBitCtz:
      let n = a.intIn(s, inst.a, Scratch0)
      let d = s.destination(inst.dst, Scratch0)
      a.put 0xDAC00000'u32 or uint32(n) shl 5 or uint32(Scratch0)   # rbit x16, n
      a.put 0xDAC01000'u32 or uint32(Scratch0) shl 5 or uint32(d)   # clz d, x16
      a.finish(s, inst.dst, d)
    of irBitPopcnt:
      let n = a.intIn(s, inst.a, Scratch0)
      let d = s.destination(inst.dst, Scratch0)
      a.put 0x9E670000'u32 or uint32(n) shl 5 or uint32(FScratch0)         # fmov d30, n
      a.put 0x0E205800'u32 or uint32(FScratch0) shl 5 or uint32(FScratch0) # cnt v30.8b, v30.8b
      a.put 0x0E31B800'u32 or uint32(FScratch0) shl 5 or uint32(FScratch0) # addv b30, v30.8b
      a.put 0x9E660000'u32 or uint32(FScratch0) shl 5 or uint32(d)         # fmov d, d30
      a.finish(s, inst.dst, d)
    of irFAdd, irFSub, irFMul, irFDiv:
      let n = a.floatIn(s, inst.a, FScratch0)
      let m = a.floatIn(s, inst.b, FScratch1)
      let d = s.destination(inst.dst, FScratch0)
      if inst.op == irFDiv:
        a.put 0x1E602008'u32 or uint32(m) shl 5          # fcmp m, #0.0
        a.jumpIf(ccEq, s.bailLabel)
      a.rrr((case inst.op
             of irFAdd: 0x1E602800'u32
             of irFSub: 0x1E603800'u32
             of irFMul: 0x1E600800'u32
             else: 0x1E601800'u32), d, n, m)
      a.finish(s, inst.dst, d)
    of irFSqrt, irFFloor, irFCeil, irFTrunc, irFAbs:
      let n = a.floatIn(s, inst.a, FScratch0)
      let d = s.destination(inst.dst, FScratch0)
      if inst.op == irFSqrt:
        a.put 0x1E602008'u32 or uint32(n) shl 5          # fcmp n, #0.0
        a.jumpIf(ccMi, s.bailLabel)
        a.rrr(0x1E61C000'u32, d, n, 0)
      else:
        a.rrr((case inst.op
               of irFFloor: 0x1E654000'u32               # frintm
               of irFCeil: 0x1E64C000'u32                # frintp
               of irFTrunc: 0x1E65C000'u32               # frintz
               else: 0x1E60C000'u32), d, n, 0)           # fabs
      a.finish(s, inst.dst, d)
    of irFloatToInt:
      let n = a.floatIn(s, inst.a, FScratch0)
      let d = s.destination(inst.dst, Scratch0)
      a.rrr(0x1E602000'u32, 0, n, n)                     # fcmp n, n
      a.jumpIf(ccVs, s.bailLabel)
      a.rrr(0x9E780000'u32, d, n, 0)                     # fcvtzs
      # What does not fit gives the nearest that does.
      for limit in [high(int64), low(int64)]:
        a.loadImm(4, limit)
        a.rrr(0xEB00001F'u32, 0, d, 4)
        a.jumpIf(ccEq, s.bailLabel)
      a.finish(s, inst.dst, d)
    of irCmp, irFCmp:
      let d = s.destination(inst.dst, Scratch0)
      if inst.op == irCmp:
        a.compareInts(s, inst.a, inst.b)
        a.cset(d, intCC(inst.cond))
      else:
        a.compareFloats(s, inst.a, inst.b)
        a.cset(d, floatCC(inst.cond))
      a.finish(s, inst.dst, d)
    of irStrCmp: a.compareStrs(s, inst)
    of irStrAffix: a.strAffix(s, inst)
    of irJmp:
      if i + 1 >= s.fn.code.len or s.fn.code[i + 1].op != irLabel or
          s.fn.code[i + 1].target != inst.target:
        a.jump(label())
    of irBrTrue, irBrFalse:
      a.jumpZero(a.intIn(s, inst.a, Scratch0), label(),
                 zero = inst.op == irBrFalse)
    of irBrCmp, irBrNotCmp:
      a.compareInts(s, inst.a, inst.b)
      let cc = intCC(inst.cond)
      a.jumpIf((if inst.op == irBrCmp: cc else: cc.inverse), label())
    of irBrFCmp, irBrNotFCmp:
      a.compareFloats(s, inst.a, inst.b)
      let cc = floatCC(inst.cond)
      a.jumpIf((if inst.op == irBrFCmp: cc else: cc.inverse), label())
    of irCall:
      a.moveArgs(s, inst.args)
      a.call(entries[inst.callee])
      if inst.dst < 0:
        a.takeWords(s, inst.outs)
        continue
      let home = s.alloc.homes[inst.dst]
      if s.fn.classes[inst.dst] == rcFloat:
        if home.kind == hkReg: a.fmovReg(home.index, 0)
        elif home.kind == hkSlot: a.fstr(0, SP, s.slotOffset(home.index))
      else:
        if home.kind == hkReg: a.movReg(home.index, 0)
        elif home.kind == hkSlot: a.str(0, SP, s.slotOffset(home.index))
    of irTailCall:
      a.moveArgs(s, inst.args)
      if inst.callee == index:
        a.jump(s.bodyLabel)
      else:
        a.epilogue(s)
        a.jump(entries[inst.callee])
    of irRet:
      if s.fn.ret in newKinds: a.moveArgs(s, inst.args)
      elif s.fn.ret == jkFloat: a.fmovReg(0, a.floatIn(s, inst.a, 0))
      else: a.movReg(0, a.intIn(s, inst.a, 0))
      a.epilogue(s)
      a.put 0xD65F03C0'u32                               # ret
  true

proc emitEntry(a: var Asm, first: IrFunction, firstLabel, bailLabel, fullLabel: int) =
  ## The C-callable entry (`JitEntry`), and the bail that leaves through it.
  proc saved(a: var Asm, save: bool) =
    for i in 0 .. 9:
      if save: a.str(19 + i, SP, 16 + i * 8) else: a.ldr(19 + i, SP, 16 + i * 8)
    for i in 0 .. 7:
      if save: a.fstr(8 + i, SP, 96 + i * 8) else: a.fldr(8 + i, SP, 96 + i * 8)
  a.subImm(SP, SP, EntryFrame)
  a.put 0xA9000000'u32 or uint32(LR) shl 10 or uint32(SP) shl 5 or uint32(FP)
  a.addImm(FP, SP, 0)
  a.saved(true)
  a.str(0, SP, 160)
  a.movReg(ContextReg, 1)
  a.str(FP, ContextReg, 0)
  a.str(0, ContextReg, 16)
  a.ldr(LimitReg, ContextReg, 8)
  a.movReg(Scratch0, 0)
  var ints, floats = 0
  for i, r in first.params:
    if first.classes[r] == rcFloat:
      a.fldr(floats, Scratch0, i * 8)
      inc floats
    else:
      a.ldr(ints, Scratch0, i * 8)
      inc ints
  a.call(firstLabel)
  a.ldr(Scratch0, SP, 160)
  if first.ret in newKinds:
    ints = 0
    floats = 0
    for i, class in first.retClasses:
      if class == rcFloat:
        a.fstr(floats, Scratch0, i * 8)
        inc floats
      else:
        a.str(ints, Scratch0, i * 8)
        inc ints
  elif first.ret == jkFloat: a.fstr(0, Scratch0, 0)
  else: a.str(0, Scratch0, 0)
  a.loadImm(0, 0)
  let leave = a.newLabel
  a.bindLabel(leave)
  a.saved(false)
  a.put 0xA9400000'u32 or uint32(LR) shl 10 or uint32(SP) shl 5 or uint32(FP)
  a.addImm(SP, SP, EntryFrame)
  a.put 0xD65F03C0'u32
  for (label, why) in [(bailLabel, JitBailed), (fullLabel, JitLogFull)]:
    a.bindLabel(label)
    a.ldr(Scratch0, ContextReg, 0)
    a.addImm(SP, Scratch0, 0)
    a.loadImm(0, why)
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
  result.setLen a.code.len * 4
  copyMem(addr result[0], addr a.code[0], result.len)
