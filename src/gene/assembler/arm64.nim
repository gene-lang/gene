## The arm64 assembler behind `asm`: instructions as Gene data, to bytes.
##
## Every instruction here is in the base Armv8.0 architecture, so it runs on
## any 64-bit Arm CPU. `(word 0x...)` writes one that is not.

import std/[math, strutils, tables]
import ../[printer, types]
import ./common

type
  OpndKind = enum
    okReg          ## x0, w0, xzr, sp
    okFp           ## b0, h0, s0, d0, q0
    okVec          ## v0.4s
    okLane         ## (lane v0.s 1)
    okImm, okFloat, okName, okMem, okTable

  MemMode = enum mmOffset, mmPre, mmPost, mmIndex

  Opnd = object
    kind: OpndKind
    num: int
    wide: bool               ## of okReg: x, not w
    isSp: bool
    size: int                ## log2 of the bytes, of okFp; of an element, of okVec and okLane
    full: bool               ## of okVec: 16 bytes, not 8
    index: int               ## of okLane
    count: int               ## of okTable
    imm: int64
    unsigned: bool           ## of okImm: past int64, held as its bits
    float: float
    name: string
    mode: MemMode            ## of okMem, whose base is `num`
    offset: int64
    idx: int
    option: uint32           ## how the index register is extended
    scaled: bool
    shift: int

  Asm = object
    code: seq[uint8]
    labels: Labels
    regs: Table[string, string]
    fixups: seq[tuple[at: int, name: string, form: Value]]
    form: Value              ## the instruction being encoded
    ops: seq[Opnd]
    name: string

  Extra = object             ## a trailing `lsl 3` or `sxtw 2`
    kind: string
    amount: int

const
  Conditions = ["eq", "ne", "hs", "lo", "mi", "pl", "vs", "vc",
                "hi", "ls", "ge", "lt", "gt", "le", "al"]
  Shifts = ["lsl", "lsr", "asr", "ror"]
  Extends = ["uxtb", "uxth", "uxtw", "uxtx", "sxtb", "sxth", "sxtw", "sxtx"]

proc bad(a: Asm, message: string) {.noreturn.} = failAsm(message, a.form)

proc badOperands(a: Asm) {.noreturn.} =
  a.bad("operands do not fit " & a.name)

proc put(a: var Asm, word: uint32) = a.code.put(word, 4)

# --- Operands ----------------------------------------------------------------

proc parseRegister(name: string, o: var Opnd): bool =
  case name
  of "sp": o = Opnd(kind: okReg, num: 31, wide: true, isSp: true); return true
  of "wsp": o = Opnd(kind: okReg, num: 31, isSp: true); return true
  of "xzr": o = Opnd(kind: okReg, num: 31, wide: true); return true
  of "wzr": o = Opnd(kind: okReg, num: 31); return true
  of "lr": o = Opnd(kind: okReg, num: 30, wide: true); return true
  of "fp": o = Opnd(kind: okReg, num: 29, wide: true); return true
  else: discard
  if name.len < 2: return false
  case name[0]
  of 'x', 'w':
    let number = suffixNumber(name, 1, 31)
    if number < 0: return false
    o = Opnd(kind: okReg, num: number, wide: name[0] == 'x')
    true
  of 'b', 'h', 's', 'd', 'q':
    let number = suffixNumber(name, 1, 32)
    if number < 0: return false
    o = Opnd(kind: okFp, num: number, size: "bhsdq".find(name[0]))
    true
  of 'v':
    let dot = name.find('.')
    if dot < 0: return false
    let number = suffixNumber(name[0 ..< dot], 1, 32)
    if number < 0: return false
    o = Opnd(kind: okVec, num: number)
    case name[dot + 1 .. ^1]
    of "8b": o.size = 0
    of "16b": o.size = 0; o.full = true
    of "4h": o.size = 1
    of "8h": o.size = 1; o.full = true
    of "2s": o.size = 2
    of "4s": o.size = 2; o.full = true
    of "1d": o.size = 3
    of "2d": o.size = 3; o.full = true
    else: return false
    true
  else: false

proc isRegisterName*(name: string): bool =
  var o: Opnd
  parseRegister(name, o) or
    (name.startsWith('v') and suffixNumber(name, 1, 32) >= 0)

proc resolved(a: Asm, name: string): string = a.regs.getOrDefault(name, name)

proc register(a: Asm, value: Value, o: var Opnd): bool =
  if value.kind != vkSymbol or not parseRegister(a.resolved(value.symVal), o):
    return false
  if o.kind == okReg and o.num == 18:
    a.bad("x18 belongs to the operating system")
  true

proc baseRegister(a: Asm, value: Value): int =
  var o: Opnd
  if not a.register(value, o) or o.kind != okReg or not o.wide or
      (o.num == 31 and not o.isSp):
    a.bad("an address starts with an x register or sp")
  o.num

proc parseMem(a: Asm, items: openArray[Value]): Opnd =
  ## [x1], [x1 8], [x1 x2], [x1 x2 lsl 3] or [x1 w2 sxtw 2].
  result = Opnd(kind: okMem, num: a.baseRegister(items[0]))
  if items.len == 1: return
  var index: Opnd
  if not a.register(items[1], index):
    if items.len != 2: a.bad("an address is [base], [base offset] or [base index]")
    result.offset = intOf(items[1], a.form)
    return
  if index.kind != okReg or index.isSp: a.bad("an index is an x or w register")
  result.mode = mmIndex
  result.idx = index.num
  result.option = 3
  if items.len == 2:
    if not index.wide: a.bad("a w index needs uxtw or sxtw")
    return
  if items.len > 4 or items[2].kind != vkSymbol: a.bad("bad index in address")
  case items[2].symVal
  of "lsl", "sxtx":
    if not index.wide: a.bad("a w index needs uxtw or sxtw")
    if items[2].symVal == "sxtx": result.option = 7
    elif items.len != 4: a.bad("lsl needs an amount")
  of "uxtw", "sxtw":
    if index.wide: a.bad(items[2].symVal & " needs a w index")
    result.option = if items[2].symVal == "uxtw": 2 else: 6
  else: a.bad("bad index in address")
  if items.len == 4:
    result.scaled = true
    result.shift = int(intOf(items[3], a.form))

proc operand(a: Asm, value: Value): Opnd =
  case value.kind
  of vkInt:
    result = Opnd(kind: okImm)
    result.imm = intOf(value, a.form, result.unsigned)
    return
  of vkFloat: return Opnd(kind: okFloat, float: value.floatVal)
  of vkSymbol:
    if a.register(value, result): return
    return Opnd(kind: okName, name: value.symVal)
  of vkList:
    let items = value.listItems
    if items.len == 0: a.bad("an address needs a register")
    var first: Opnd
    if a.register(items[0], first) and first.kind == okVec:
      for i, item in items:
        var next: Opnd
        if not a.register(item, next) or next.kind != okVec or next.size != 0 or
            not next.full or next.num != (first.num + i) mod 32 or i > 3:
          a.bad("a table is one to four consecutive registers, as v1.16b")
      return Opnd(kind: okTable, num: first.num, count: items.len)
    return a.parseMem(items)
  of vkNode:
    if value.head.kind == vkSymbol and value.props.len == 0 and
        value.body.len == 2:
      case value.head.symVal
      of "pre", "post":
        return Opnd(kind: okMem, num: a.baseRegister(value.body[0]),
                    mode: (if value.head.symVal == "pre": mmPre else: mmPost),
                    offset: intOf(value.body[1], a.form))
      of "lane":
        if value.body[0].kind == vkSymbol:
          let text = value.body[0].symVal
          let size = if text.len > 2: "bhsd".find(text[^1]) else: -1
          if text.startsWith('v') and size >= 0 and text[^2] == '.':
            let number = suffixNumber(text[0 ..< ^2], 1, 32)
            let index = intOf(value.body[1], a.form)
            if number >= 0:
              if index < 0 or index >= 16 shr size: a.bad("lane is out of range")
              return Opnd(kind: okLane, num: number, size: size, index: int(index))
        a.bad("a lane is written (lane v0.s 1)")
      else: discard
  else: discard
  a.bad("not an operand: " & value.print())

# --- Checks ------------------------------------------------------------------

proc need(a: Asm, count: int) =
  if a.ops.len != count:
    a.bad(a.name & " takes " & $count & " operand(s), got " & $a.ops.len)

proc reg(a: Asm, i: int, wide: bool, sp = false): uint32 =
  ## Register `i`, which must be this wide. Number 31 is sp only where `sp`.
  let o = a.ops[i]
  if o.kind != okReg or o.wide != wide: a.badOperands
  if o.num == 31 and o.isSp != sp:
    a.bad((if o.isSp: "sp" else: "the zero register") & " cannot be used here")
  uint32(o.num)

proc isWide(a: Asm, i = 0): bool =
  if i >= a.ops.len or a.ops[i].kind != okReg: a.badOperands
  a.ops[i].wide

proc immIn(a: Asm, i: int, low, high: int64): int64 =
  let o = a.ops[i]
  if o.kind != okImm: a.badOperands
  if o.unsigned or o.imm < low or o.imm > high:
    a.bad("immediate " & $o.imm & " is not between " & $low & " and " & $high)
  o.imm

proc sf(wide: bool): uint32 = (if wide: 0x80000000'u32 else: 0)

proc condition(a: Asm, name: string): uint32 =
  let alias = case name
    of "cs": "hs"
    of "cc": "lo"
    else: name
  let at = Conditions.find(alias)
  if at < 0: a.bad("not a condition: " & name)
  uint32(at)

proc condAt(a: Asm, i: int): uint32 =
  if a.ops[i].kind != okName: a.badOperands
  a.condition(a.ops[i].name)

proc invertedAt(a: Asm, i: int): uint32 =
  result = a.condAt(i)
  if result == 14: a.bad("al cannot be used here")
  result = result xor 1

proc takeExtra(a: var Asm, at: int): Extra =
  ## Removes `lsl 3` or `sxtw` from operand `at` on.
  if a.ops.len <= at or a.ops[at].kind != okName: return
  if a.ops[at].name notin Shifts and a.ops[at].name notin Extends: a.badOperands
  result.kind = a.ops[at].name
  if a.ops.len == at + 2: result.amount = int(a.immIn(at + 1, 0, 63))
  elif a.ops.len > at + 2 or result.kind in Shifts: a.badOperands
  a.ops.setLen(at)

# --- Integer -----------------------------------------------------------------

proc addSub(a: var Asm, subtract, flags: bool) =
  ## Operands: d, n, then a register or an immediate, then a shift.
  let extra = a.takeExtra(3)
  a.need(3)
  let wide = a.isWide
  var base = sf(wide)
  if flags: base = base or 0x20000000'u32
  var sub = subtract
  if a.ops[2].kind == okImm:
    var value = a.ops[2].imm
    if a.ops[2].unsigned: a.bad("immediate does not fit " & a.name)
    if value < -0xFFFFFF or value > 0xFFFFFF:
      a.bad("immediate " & $value & " does not fit " & a.name &
        "; move it into a register")
    if value < 0:
      value = -value
      sub = not sub
    var high = 0'u32
    if extra.kind.len > 0:
      if extra.kind != "lsl" or extra.amount notin [0, 12]: a.badOperands
      high = uint32(extra.amount div 12)
    elif value > 0xFFF and (value and 0xFFF) == 0:
      value = value shr 12
      high = 1
    if value < 0 or value > 0xFFF:
      a.bad("immediate " & $a.ops[2].imm &
        " does not fit " & a.name & "; move it into a register")
    let d = if a.ops[0].num == 31 and not flags: a.reg(0, wide, sp = true)
            else: a.reg(0, wide)
    let n = if a.ops[1].kind == okReg and a.ops[1].num == 31:
              a.reg(1, wide, sp = true)
            else: a.reg(1, wide)
    if sub: base = base or 0x40000000'u32
    a.put base or 0x11000000'u32 or high shl 22 or uint32(value) shl 10 or
      n shl 5 or d
    return
  if sub: base = base or 0x40000000'u32
  let usesSp = a.ops[0].isSp or a.ops[1].isSp
  if usesSp or extra.kind in Extends:
    let d = if a.ops[0].num == 31 and not flags: a.reg(0, wide, sp = true)
            else: a.reg(0, wide)
    let n = if a.ops[1].num == 31: a.reg(1, wide, sp = true) else: a.reg(1, wide)
    var option = if wide: 3'u32 else: 2'u32
    if extra.kind in Extends: option = uint32(Extends.find(extra.kind))
    elif extra.kind.len > 0 and extra.kind != "lsl": a.badOperands
    if extra.amount > 4: a.bad("the shift here is at most 4")
    let m = a.reg(2, wide and (option and 3) == 3)
    a.put base or 0x0B200000'u32 or m shl 16 or option shl 13 or
      uint32(extra.amount) shl 10 or n shl 5 or d
    return
  if extra.kind == "ror": a.badOperands
  let shift = uint32(max(0, Shifts.find(extra.kind)))
  if not wide and extra.amount > 31: a.bad("shift is out of range")
  a.put base or 0x0B000000'u32 or shift shl 22 or a.reg(2, wide) shl 16 or
    uint32(extra.amount) shl 10 or a.reg(1, wide) shl 5 or a.reg(0, wide)

proc bitmask(value: uint64, wide: bool, fields: var uint32): bool =
  ## The N, immr and imms fields of a logical immediate: a run of ones,
  ## rotated, repeated over the register.
  var value = value
  if not wide:
    if (value shr 32) != 0: return false
    value = value or value shl 32
  if value == 0 or value == high(uint64): return false
  var size = 64
  while size > 2:
    let half = size div 2
    let mask = (1'u64 shl half) - 1
    if (value and mask) != ((value shr half) and mask): break
    size = half
  let mask = if size == 64: high(uint64) else: (1'u64 shl size) - 1
  let element = value and mask
  var ones = 0
  for i in 0 ..< size: ones += int((element shr i) and 1)
  let run = (1'u64 shl ones) - 1
  for rotate in 0 ..< size:
    let turned = if rotate == 0: run
                 else: ((run shr rotate) or (run shl (size - rotate))) and mask
    if turned == element:
      let n = if size == 64: 1'u32 else: 0'u32
      let imms = (not uint32(size * 2 - 1) and 0x3F) or uint32(ones - 1)
      fields = n shl 22 or uint32(rotate) shl 16 or
        ((if size == 64: uint32(ones - 1) else: imms) and 0x3F) shl 10
      return true

proc immediateBits(a: Asm, i: int, wide: bool): uint64 =
  let value = a.ops[i].imm
  if wide: return cast[uint64](value)
  if a.ops[i].unsigned or value < int64(low(int32)) or value > int64(high(uint32)):
    a.bad("immediate does not fit a w register: " & $value)
  cast[uint64](value) and 0xFFFFFFFF'u64

proc logical(a: var Asm, opc: uint32, invert: bool) =
  let extra = a.takeExtra(3)
  a.need(3)
  let wide = a.isWide
  if a.ops[2].kind == okImm:
    if extra.kind.len > 0: a.badOperands
    var bits = a.immediateBits(2, wide)
    if invert: bits = if wide: not bits else: (not bits) and 0xFFFFFFFF'u64
    var fields: uint32
    if not bitmask(bits, wide, fields):
      a.bad("immediate " & $a.ops[2].imm & " has no encoding in " & a.name &
        "; move it into a register")
    let d = if a.ops[0].num == 31 and opc != 3: a.reg(0, wide, sp = true)
            else: a.reg(0, wide)
    a.put sf(wide) or 0x12000000'u32 or opc shl 29 or fields or
      a.reg(1, wide) shl 5 or d
    return
  if extra.kind in Extends: a.badOperands
  if not wide and extra.amount > 31: a.bad("shift is out of range")
  a.put sf(wide) or 0x0A000000'u32 or opc shl 29 or
    uint32(max(0, Shifts.find(extra.kind))) shl 22 or
    (if invert: 1'u32 shl 21 else: 0) or a.reg(2, wide) shl 16 or
    uint32(extra.amount) shl 10 or a.reg(1, wide) shl 5 or a.reg(0, wide)

proc bitfield(a: var Asm, base: uint32, wide: bool, d, n: uint32,
              immr, imms: int) =
  a.put sf(wide) or base or (if wide: 1'u32 shl 22 else: 0) or
    uint32(immr) shl 16 or uint32(imms) shl 10 or n shl 5 or d

const
  Sbfm = 0x13000000'u32
  Bfm = 0x33000000'u32
  Ubfm = 0x53000000'u32

proc shiftOp(a: var Asm, which: int) =
  a.need(3)
  let wide = a.isWide
  let bits = if wide: 64 else: 32
  let d = a.reg(0, wide)
  let n = a.reg(1, wide)
  if a.ops[2].kind == okReg:
    a.put sf(wide) or 0x1AC02000'u32 or a.reg(2, wide) shl 16 or
      uint32(which) shl 10 or n shl 5 or d
    return
  let by = int(a.immIn(2, 0, int64(bits - 1)))
  case which
  of 0: a.bitfield(Ubfm, wide, d, n, (bits - by) mod bits, bits - 1 - by)
  of 1: a.bitfield(Ubfm, wide, d, n, by, bits - 1)
  of 2: a.bitfield(Sbfm, wide, d, n, by, bits - 1)
  else:
    a.put sf(wide) or 0x13800000'u32 or (if wide: 1'u32 shl 22 else: 0) or
      n shl 16 or uint32(by) shl 10 or n shl 5 or d

proc bitfieldOp(a: var Asm, base: uint32, insert: bool) =
  ## ubfx and friends take a field out; ubfiz and friends put one in.
  a.need(4)
  let wide = a.isWide
  let bits = if wide: 64 else: 32
  let first = int(a.immIn(2, 0, int64(bits - 1)))
  let width = int(a.immIn(3, 1, int64(bits - first)))
  if insert:
    a.bitfield(base, wide, a.reg(0, wide), a.reg(1, wide),
               (bits - first) mod bits, width - 1)
  else:
    a.bitfield(base, wide, a.reg(0, wide), a.reg(1, wide), first, first + width - 1)

proc extend(a: var Asm, base: uint32, last: int) =
  a.need(2)
  let wide = a.isWide
  if base == Ubfm and wide: a.bad(a.name & " writes a w register")
  if last == 31 and not wide: a.bad(a.name & " writes an x register")
  a.bitfield(base, wide, a.reg(0, wide), a.reg(1, false), 0, last)

proc fpMoveImmediate(value: float, bits: var uint32): bool =
  ## The eight bits of (-1)^s * (16 + m)/16 * 2^e, with e from -3 to 4.
  if value == 0: return false
  for e in -3 .. 4:
    for m in 0 .. 15:
      if abs(value) == (16 + m).float / 16 * pow(2.0, e.float):
        let exponent = if e >= 1: uint32(e - 1) else: uint32(e + 3) or 4
        bits = (if value < 0: 0x80'u32 else: 0) or exponent shl 4 or uint32(m)
        return true

proc vectorMove(a: var Asm)

proc moveWide(a: var Asm, base: uint32) =
  let extra = a.takeExtra(2)
  a.need(2)
  let wide = a.isWide
  if (extra.kind.len > 0 and extra.kind != "lsl") or extra.amount mod 16 != 0 or
      extra.amount > (if wide: 48 else: 16):
    a.badOperands
  a.put sf(wide) or base or uint32(extra.amount div 16) shl 21 or
    uint32(a.immIn(1, 0, 0xFFFF)) shl 5 or a.reg(0, wide)

proc move(a: var Asm) =
  a.need(2)
  if a.ops[0].kind != okReg or a.ops[1].kind == okLane:
    a.vectorMove
    return
  let wide = a.isWide
  if a.ops[1].kind == okReg:
    if a.ops[0].isSp or a.ops[1].isSp:
      let d = a.reg(0, wide, sp = a.ops[0].num == 31)
      let n = a.reg(1, wide, sp = a.ops[1].num == 31)
      a.put sf(wide) or 0x11000000'u32 or n shl 5 or d
    else:
      a.put sf(wide) or 0x2A0003E0'u32 or a.reg(1, wide) shl 16 or a.reg(0, wide)
    return
  if a.ops[1].kind != okImm: a.badOperands
  let bits = a.immediateBits(1, wide)
  let parts = if wide: 4 else: 2
  for i in 0 ..< parts:
    if (bits and not (0xFFFF'u64 shl (16 * i))) == 0:
      a.put sf(wide) or 0x52800000'u32 or uint32(i) shl 21 or
        uint32((bits shr (16 * i)) and 0xFFFF) shl 5 or a.reg(0, wide)
      return
  let inverted = if wide: not bits else: (not bits) and 0xFFFFFFFF'u64
  for i in 0 ..< parts:
    if (inverted and not (0xFFFF'u64 shl (16 * i))) == 0:
      a.put sf(wide) or 0x12800000'u32 or uint32(i) shl 21 or
        uint32((inverted shr (16 * i)) and 0xFFFF) shl 5 or a.reg(0, wide)
      return
  var fields: uint32
  if bitmask(bits, wide, fields):
    a.put sf(wide) or 0x32000000'u32 or fields or 31'u32 shl 5 or a.reg(0, wide)
    return
  a.bad("mov cannot write " & $a.ops[1].imm &
    " in one instruction; use movz and movk")

proc threeReg(a: var Asm, base: uint32) =
  a.need(3)
  let wide = a.isWide
  a.put sf(wide) or base or a.reg(2, wide) shl 16 or a.reg(1, wide) shl 5 or
    a.reg(0, wide)

proc mulAdd(a: var Asm, base: uint32, accumulate: bool) =
  a.need(if accumulate: 4 else: 3)
  let wide = a.isWide
  let extra = if accumulate: a.reg(3, wide) else: 31'u32
  a.put sf(wide) or base or a.reg(2, wide) shl 16 or extra shl 10 or
    a.reg(1, wide) shl 5 or a.reg(0, wide)

proc mulLong(a: var Asm, base: uint32, accumulate = false) =
  a.need(if accumulate: 4 else: 3)
  let extra = if accumulate: a.reg(3, true) else: 31'u32
  a.put base or a.reg(2, false) shl 16 or extra shl 10 or
    a.reg(1, false) shl 5 or a.reg(0, true)

proc select(a: var Asm, base: uint32) =
  a.need(4)
  let wide = a.isWide
  a.put sf(wide) or base or a.reg(2, wide) shl 16 or a.condAt(3) shl 12 or
    a.reg(1, wide) shl 5 or a.reg(0, wide)

proc selectSame(a: var Asm, base: uint32) =
  ## cinc and friends: one source and the opposite condition.
  a.need(3)
  let wide = a.isWide
  let n = a.reg(1, wide)
  a.put sf(wide) or base or n shl 16 or a.invertedAt(2) shl 12 or n shl 5 or
    a.reg(0, wide)

proc setOn(a: var Asm, base: uint32) =
  a.need(2)
  let wide = a.isWide
  a.put sf(wide) or base or 31'u32 shl 16 or a.invertedAt(1) shl 12 or
    31'u32 shl 5 or a.reg(0, wide)

proc condCompare(a: var Asm, base: uint32) =
  a.need(4)
  let wide = a.isWide
  let second = if a.ops[1].kind == okImm: uint32(a.immIn(1, 0, 31)) shl 16 or 0x800
               else: a.reg(1, wide) shl 16
  a.put sf(wide) or base or second or a.condAt(3) shl 12 or
    a.reg(0, wide) shl 5 or uint32(a.immIn(2, 0, 15))

proc oneSource(a: var Asm, base: uint32) =
  a.need(2)
  let wide = a.isWide
  a.put sf(wide) or base or a.reg(1, wide) shl 5 or a.reg(0, wide)

# --- Memory ------------------------------------------------------------------

proc memoryAccess(a: var Asm, base: uint32, scale: int, t: uint32,
                  unscaled = false) =
  ## `base` holds the size, class and direction fields.
  let m = a.ops[1]
  if m.kind != okMem: a.badOperands
  let n = uint32(m.num) shl 5
  case m.mode
  of mmIndex:
    if unscaled: a.badOperands
    if m.scaled and m.shift != 0 and m.shift != scale:
      a.bad("this access can shift its index by 0 or " & $scale)
    let s = if m.scaled and m.shift == scale and scale > 0: 0x1000'u32 else: 0
    a.put base or 0x38200800'u32 or uint32(m.idx) shl 16 or m.option shl 13 or
      s or n or t
  of mmPre, mmPost:
    if unscaled: a.badOperands
    if m.offset < -256 or m.offset > 255:
      a.bad("the step is not between -256 and 255")
    a.put base or 0x38000400'u32 or (if m.mode == mmPre: 0x800'u32 else: 0) or
      (cast[uint32](int32(m.offset)) and 0x1FF) shl 12 or n or t
  of mmOffset:
    let unit = 1'i64 shl scale
    if not unscaled and m.offset >= 0 and m.offset mod unit == 0 and
        m.offset div unit <= 0xFFF:
      a.put base or 0x39000000'u32 or uint32(m.offset div unit) shl 10 or n or t
    elif m.offset >= -256 and m.offset <= 255:
      a.put base or 0x38000000'u32 or
        (cast[uint32](int32(m.offset)) and 0x1FF) shl 12 or n or t
    else: a.bad("offset " & $m.offset & " cannot be reached from here")

proc loadStore(a: var Asm, load: bool, unscaled = false) =
  a.need(2)
  let r = a.ops[0]
  if r.kind == okFp:
    let opc = (if load: 1'u32 else: 0) or (if r.size == 4: 2'u32 else: 0)
    a.memoryAccess(uint32(r.size and 3) shl 30 or 0x04000000'u32 or opc shl 22,
                   r.size, uint32(r.num), unscaled)
    return
  let wide = a.isWide
  a.memoryAccess((if wide: 3'u32 else: 2'u32) shl 30 or
                 (if load: 1'u32 shl 22 else: 0),
                 (if wide: 3 else: 2), a.reg(0, wide), unscaled)

proc narrowAccess(a: var Asm, scale: int, load, signed: bool, unscaled = false) =
  a.need(2)
  let wide = a.isWide
  if not signed and wide: a.bad(a.name & " takes a w register")
  if scale == 2 and not wide: a.bad(a.name & " takes an x register")
  let opc = if not load: 0'u32 elif not signed: 1'u32 elif wide: 2'u32 else: 3'u32
  a.memoryAccess(uint32(scale) shl 30 or opc shl 22, scale, a.reg(0, wide), unscaled)

proc pair(a: var Asm, load: bool) =
  a.need(3)
  var base: uint32
  var scale: int
  let r = a.ops[0]
  var first, second: uint32
  if r.kind == okFp:
    if a.ops[1].kind != okFp or a.ops[1].size != r.size or r.size < 2: a.badOperands
    scale = r.size
    base = uint32(r.size - 2) shl 30 or 0x04000000'u32
    first = uint32(r.num)
    second = uint32(a.ops[1].num)
  else:
    let wide = a.isWide
    scale = if wide: 3 else: 2
    base = if wide: 0x80000000'u32 else: 0
    first = a.reg(0, wide)
    second = a.reg(1, wide)
  let m = a.ops[2]
  if m.kind != okMem or m.mode == mmIndex: a.badOperands
  if load and first == second: a.bad("ldp needs two different registers")
  let unit = 1'i64 shl scale
  if m.offset mod unit != 0 or m.offset div unit < -64 or m.offset div unit > 63:
    a.bad("offset " & $m.offset & " does not fit " & a.name)
  let mode = case m.mode
    of mmPost: 1'u32
    of mmPre: 3'u32
    else: 2'u32
  a.put base or 0x28000000'u32 or mode shl 23 or
    (if load: 1'u32 shl 22 else: 0) or
    (cast[uint32](int32(m.offset div unit)) and 0x7F) shl 15 or second shl 10 or
    uint32(m.num) shl 5 or first

# --- Branches ----------------------------------------------------------------

proc target(a: var Asm, i: int, word: uint32) =
  if a.ops[i].kind != okName: a.bad(a.name & " goes to a label")
  a.fixups.add (a.code.len, a.ops[i].name, a.form)
  a.put word

proc resolve(a: var Asm) =
  for (at, name, form) in a.fixups:
    let bytes = a.labels.find(name, form) - at
    let word = a.code.word32(at)
    template field(bits, shift: int): uint32 =
      let distance = bytes div 4
      if distance < -(1 shl (bits - 1)) or distance >= 1 shl (bits - 1):
        failAsm("label is too far away: " & name, form)
      (cast[uint32](int32(distance)) and ((1'u32 shl bits) - 1)) shl shift
    let patched =
      if (word and 0x7C000000'u32) == 0x14000000'u32: field(26, 0)
      elif (word and 0x7E000000'u32) == 0x36000000'u32: field(14, 5)
      elif (word and 0x9F000000'u32) == 0x10000000'u32:
        if bytes < -(1 shl 20) or bytes >= 1 shl 20:
          failAsm("label is too far away: " & name, form)
        let bits = cast[uint32](int32(bytes))
        (bits and 3) shl 29 or ((bits shr 2) and 0x7FFFF) shl 5
      else: field(19, 5)
    a.code.patch32(at, word or patched)

# --- Floating point ----------------------------------------------------------

proc fp(a: Asm, i: int, size: int): uint32 =
  if a.ops[i].kind != okFp or a.ops[i].size != size: a.badOperands
  uint32(a.ops[i].num)

proc fpType(a: Asm, i = 0): tuple[size: int, bits: uint32] =
  if i >= a.ops.len or a.ops[i].kind != okFp or a.ops[i].size notin 2 .. 3:
    a.badOperands
  (a.ops[i].size, uint32(a.ops[i].size - 2) shl 22)

proc isVector(a: Asm, i = 0): bool = a.ops.len > i and a.ops[i].kind == okVec

proc vec(a: Asm, i: int, like: Opnd): uint32 =
  let o = a.ops[i]
  if o.kind != okVec or o.size != like.size or o.full != like.full: a.badOperands
  uint32(o.num)

proc arrangement(a: Asm, i = 0): Opnd =
  if i >= a.ops.len or a.ops[i].kind != okVec: a.badOperands
  a.ops[i]

proc q(o: Opnd): uint32 = (if o.full: 0x40000000'u32 else: 0)

proc vectorThree(a: var Asm, base: uint32, sizes: set[0 .. 3], fixed = -1) =
  ## Three registers of one arrangement. `fixed` replaces the size field.
  a.need(3)
  let t = a.arrangement
  if t.size notin sizes or (t.size == 3 and not t.full): a.badOperands
  let size = if fixed >= 0: uint32(fixed) else: uint32(t.size)
  a.put base or q(t) or size shl 22 or a.vec(2, t) shl 16 or
    a.vec(1, t) shl 5 or a.vec(0, t)

proc vectorFloat(a: var Asm, base: uint32, byLane = 0'u32) =
  a.need(3)
  let t = a.arrangement
  if t.size < 2 or (t.size == 3 and not t.full): a.badOperands
  let sz = uint32(t.size - 2) shl 22
  if a.ops[2].kind == okLane and byLane != 0:
    let m = a.ops[2]
    if m.size != t.size: a.badOperands
    let index = if m.size == 2: uint32(m.index and 1) shl 21 or
                                uint32(m.index shr 1) shl 11
                else: uint32(m.index) shl 11
    a.put byLane or q(t) or sz or index or uint32(m.num) shl 16 or
      a.vec(1, t) shl 5 or a.vec(0, t)
    return
  a.put base or q(t) or sz or a.vec(2, t) shl 16 or a.vec(1, t) shl 5 or a.vec(0, t)

proc vectorTwo(a: var Asm, base: uint32, sizes: set[0 .. 3], fixed = -1) =
  a.need(2)
  let t = a.arrangement
  if t.size notin sizes or (t.size == 3 and not t.full): a.badOperands
  let size = if fixed >= 0: uint32(fixed) else: uint32(t.size)
  a.put base or q(t) or size shl 22 or a.vec(1, t) shl 5 or a.vec(0, t)

proc vectorFloatTwo(a: var Asm, base: uint32) =
  a.need(2)
  let t = a.arrangement
  if t.size < 2 or (t.size == 3 and not t.full): a.badOperands
  a.put base or q(t) or uint32(t.size - 2) shl 22 or a.vec(1, t) shl 5 or a.vec(0, t)

proc floatThree(a: var Asm, opcode, vector: uint32, byLane = 0'u32) =
  if a.isVector:
    if vector == 0: a.badOperands
    a.vectorFloat(vector, byLane)
    return
  a.need(3)
  let t = a.fpType
  a.put 0x1E200800'u32 or t.bits or opcode shl 12 or a.fp(2, t.size) shl 16 or
    a.fp(1, t.size) shl 5 or a.fp(0, t.size)

proc floatOne(a: var Asm, opcode, vector: uint32) =
  if a.isVector:
    if vector == 0: a.badOperands
    a.vectorFloatTwo(vector)
    return
  a.need(2)
  let t = a.fpType
  a.put 0x1E204000'u32 or t.bits or opcode shl 15 or a.fp(1, t.size) shl 5 or
    a.fp(0, t.size)

proc floatFused(a: var Asm, base: uint32) =
  a.need(4)
  let t = a.fpType
  a.put base or t.bits or a.fp(2, t.size) shl 16 or a.fp(3, t.size) shl 10 or
    a.fp(1, t.size) shl 5 or a.fp(0, t.size)

proc floatCompare(a: var Asm, signal: uint32) =
  a.need(2)
  let t = a.fpType
  let zero = a.ops[1].kind in {okImm, okFloat}
  if zero and (a.ops[1].imm != 0 or a.ops[1].float != 0):
    a.bad(a.name & " compares with a register or 0")
  a.put 0x1E202000'u32 or t.bits or signal or
    (if zero: 8'u32 else: a.fp(1, t.size) shl 16) or a.fp(0, t.size) shl 5

proc convertTo(a: var Asm, base: uint32, vector: uint32) =
  ## A float from an integer register.
  if a.isVector:
    a.vectorFloatTwo(vector)
    return
  a.need(2)
  let t = a.fpType
  let wide = a.isWide(1)
  a.put sf(wide) or base or t.bits or a.reg(1, wide) shl 5 or a.fp(0, t.size)

proc convertFrom(a: var Asm, base: uint32, vector: uint32) =
  if a.isVector:
    if vector == 0: a.badOperands
    a.vectorFloatTwo(vector)
    return
  a.need(2)
  let t = a.fpType(1)
  let wide = a.isWide
  a.put sf(wide) or base or t.bits or a.fp(1, t.size) shl 5 or a.reg(0, wide)

proc convertFloat(a: var Asm) =
  a.need(2)
  let (d, n) = (a.ops[0], a.ops[1])
  if d.kind != okFp or n.kind != okFp or d.size notin 1 .. 3 or
      n.size notin 1 .. 3 or d.size == n.size:
    a.badOperands
  const kinds = [0'u32, 3, 0, 1]
  a.put 0x1E224000'u32 or kinds[n.size] shl 22 or kinds[d.size] shl 15 or
    uint32(n.num) shl 5 or uint32(d.num)

proc floatMove(a: var Asm) =
  a.need(2)
  let (d, n) = (a.ops[0], a.ops[1])
  if n.kind in {okFloat, okImm}:
    let value = if n.kind == okFloat: n.float else: n.imm.float
    var bits: uint32
    if not fpMoveImmediate(value, bits):
      a.bad("fmov cannot write " & $value & (if value == 0: "; use movi or fmov from xzr" else: ""))
    if d.kind == okVec:
      if d.size < 2 or (d.size == 3 and not d.full): a.badOperands
      a.put 0x0F00F400'u32 or q(d) or (if d.size == 3: 0x20000000'u32 else: 0) or
        (bits shr 5) shl 16 or (bits and 31) shl 5 or uint32(d.num)
      return
    let t = a.fpType
    a.put 0x1E201000'u32 or t.bits or bits shl 13 or uint32(d.num)
    return
  if d.kind == okFp and n.kind == okFp:
    a.floatOne(0, 0)
  elif d.kind == okFp and n.kind == okReg:
    let t = a.fpType
    if (t.size == 3) != n.wide: a.badOperands
    a.put sf(n.wide) or 0x1E270000'u32 or t.bits or a.reg(1, n.wide) shl 5 or
      uint32(d.num)
  elif d.kind == okReg and n.kind == okFp:
    let t = a.fpType(1)
    if (t.size == 3) != d.wide: a.badOperands
    a.put sf(d.wide) or 0x1E260000'u32 or t.bits or uint32(n.num) shl 5 or
      a.reg(0, d.wide)
  else: a.badOperands

proc floatSelect(a: var Asm) =
  a.need(4)
  let t = a.fpType
  a.put 0x1E200C00'u32 or t.bits or a.fp(2, t.size) shl 16 or
    a.condAt(3) shl 12 or a.fp(1, t.size) shl 5 or a.fp(0, t.size)

# --- Vectors -----------------------------------------------------------------

proc laneField(size, index: int): uint32 =
  (uint32(index) shl (size + 1)) or 1'u32 shl size

proc vectorMove(a: var Asm) =
  ## mov between vectors, lanes and general registers.
  let (d, n) = (a.ops[0], a.ops[1])
  if d.kind == okVec and n.kind == okVec:
    if d.size != 0 or n.size != 0 or d.full != n.full: a.badOperands
    a.put 0x0EA01C00'u32 or q(d) or uint32(n.num) shl 16 or
      uint32(n.num) shl 5 or uint32(d.num)
  elif d.kind == okLane and n.kind == okReg:
    if n.wide != (d.size == 3): a.badOperands
    a.put 0x4E001C00'u32 or laneField(d.size, d.index) shl 16 or
      a.reg(1, n.wide) shl 5 or uint32(d.num)
  elif d.kind == okLane and n.kind == okLane:
    if d.size != n.size: a.badOperands
    a.put 0x6E000400'u32 or laneField(d.size, d.index) shl 16 or
      uint32(n.index shl n.size) shl 11 or uint32(n.num) shl 5 or uint32(d.num)
  elif d.kind == okReg and n.kind == okLane:
    if n.size < 2 or d.wide != (n.size == 3): a.badOperands
    a.put 0x0E003C00'u32 or (if d.wide: 0x40000000'u32 else: 0) or
      laneField(n.size, n.index) shl 16 or uint32(n.num) shl 5 or a.reg(0, d.wide)
  elif d.kind == okFp and n.kind == okLane:
    if d.size != n.size: a.badOperands
    a.put 0x5E000400'u32 or laneField(n.size, n.index) shl 16 or
      uint32(n.num) shl 5 or uint32(d.num)
  else: a.badOperands

proc laneToReg(a: var Asm, signed: bool) =
  a.need(2)
  let wide = a.isWide
  let n = a.ops[1]
  if n.kind != okLane: a.badOperands
  if signed:
    if n.size == 3 or (n.size == 2 and not wide): a.badOperands
  elif wide != (n.size == 3): a.badOperands
  a.put (if signed: 0x0E002C00'u32 else: 0x0E003C00'u32) or
    (if wide: 0x40000000'u32 else: 0) or laneField(n.size, n.index) shl 16 or
    uint32(n.num) shl 5 or a.reg(0, wide)

proc duplicate(a: var Asm) =
  a.need(2)
  let d = a.arrangement
  if d.size == 3 and not d.full: a.badOperands
  let n = a.ops[1]
  if n.kind == okLane:
    if n.size != d.size: a.badOperands
    a.put 0x0E000400'u32 or q(d) or laneField(n.size, n.index) shl 16 or
      uint32(n.num) shl 5 or uint32(d.num)
  else:
    a.put 0x0E000C00'u32 or q(d) or laneField(d.size, 0) shl 16 or
      a.reg(1, d.size == 3) shl 5 or uint32(d.num)

proc moveImmediate(a: var Asm, invert: bool) =
  let extra = a.takeExtra(2)
  a.need(2)
  let d = a.arrangement
  if extra.kind.len > 0 and extra.kind != "lsl": a.badOperands
  var cmode, op: uint32
  var bits: uint32
  case d.size
  of 0:
    if invert or extra.amount != 0: a.badOperands
    bits = uint32(a.immIn(1, 0, 255))
    cmode = 14
  of 1, 2:
    if extra.amount mod 8 != 0 or extra.amount > (if d.size == 1: 8 else: 24):
      a.badOperands
    bits = uint32(a.immIn(1, 0, 255))
    cmode = uint32(extra.amount div 8) shl 1 or (if d.size == 1: 8'u32 else: 0)
    if invert: op = 1
  else:
    ## Each byte is all zeros or all ones.
    if invert or not d.full or extra.amount != 0 or a.ops[1].kind != okImm:
      a.badOperands
    let value = cast[uint64](a.ops[1].imm)
    for i in 0 .. 7:
      case (value shr (8 * i)) and 0xFF
      of 0: discard
      of 0xFF: bits = bits or 1'u32 shl i
      else: a.bad("each byte of a 2d immediate is 0 or 0xff")
    cmode = 14
    op = 1
  a.put 0x0F000400'u32 or q(d) or op shl 29 or (bits shr 5) shl 16 or
    cmode shl 12 or (bits and 31) shl 5 or uint32(d.num)

proc vectorShift(a: var Asm, base: uint32, left: bool) =
  a.need(3)
  let t = a.arrangement
  if t.size == 3 and not t.full: a.badOperands
  let bits = 8 shl t.size
  let field = if left: bits + int(a.immIn(2, 0, int64(bits - 1)))
              else: 2 * bits - int(a.immIn(2, 1, int64(bits)))
  a.put base or q(t) or uint32(field) shl 16 or a.vec(1, t) shl 5 or a.vec(0, t)

proc widen(a: var Asm, base: uint32, high, shifted: bool) =
  ## sshll and ushll, and sxtl and uxtl, which shift by nothing.
  a.need(if shifted: 3 else: 2)
  let (d, n) = (a.arrangement, a.arrangement(1))
  if n.size > 2 or d.size != n.size + 1 or not d.full or n.full != high:
    a.badOperands
  let bits = 8 shl n.size
  let by = if shifted: int(a.immIn(2, 0, int64(bits - 1))) else: 0
  a.put base or q(n) or uint32(bits + by) shl 16 or uint32(n.num) shl 5 or
    uint32(d.num)

proc narrow(a: var Asm, base: uint32, high: bool) =
  a.need(2)
  let (d, n) = (a.arrangement, a.arrangement(1))
  if d.size > 2 or n.size != d.size + 1 or not n.full or d.full != high:
    a.badOperands
  a.put base or q(d) or uint32(d.size) shl 22 or uint32(n.num) shl 5 or uint32(d.num)

proc narrowShift(a: var Asm, base: uint32, high: bool) =
  a.need(3)
  let (d, n) = (a.arrangement, a.arrangement(1))
  if d.size > 2 or n.size != d.size + 1 or not n.full or d.full != high:
    a.badOperands
  let bits = 8 shl d.size
  a.put base or q(d) or uint32(2 * bits - int(a.immIn(2, 1, int64(bits)))) shl 16 or
    uint32(n.num) shl 5 or uint32(d.num)

proc vectorLong(a: var Asm, base: uint32, high: bool, wideFirst = false) =
  ## Two narrow sources and a result twice as wide.
  a.need(3)
  let (d, n, m) = (a.arrangement, a.arrangement(1), a.arrangement(2))
  if m.size > 2 or d.size != m.size + 1 or not d.full or m.full != high:
    a.badOperands
  if wideFirst:
    if n.size != d.size or not n.full: a.badOperands
  elif n.size != m.size or n.full != m.full: a.badOperands
  a.put base or q(m) or uint32(m.size) shl 22 or uint32(m.num) shl 16 or
    uint32(n.num) shl 5 or uint32(d.num)

proc pairwiseLong(a: var Asm, base: uint32) =
  a.need(2)
  let (d, n) = (a.arrangement, a.arrangement(1))
  if n.size > 2 or d.size != n.size + 1 or d.full != n.full: a.badOperands
  a.put base or q(n) or uint32(n.size) shl 22 or uint32(n.num) shl 5 or uint32(d.num)

proc across(a: var Asm, base: uint32, long: bool) =
  a.need(2)
  let n = a.arrangement(1)
  if n.size > 2 or (n.size == 2 and not n.full): a.badOperands
  a.put base or q(n) or uint32(n.size) shl 22 or uint32(n.num) shl 5 or
    a.fp(0, n.size + (if long: 1 else: 0))

proc floatAcross(a: var Asm, base: uint32) =
  a.need(2)
  let n = a.arrangement(1)
  if n.size != 2 or not n.full: a.badOperands
  a.put base or uint32(n.num) shl 5 or a.fp(0, 2)

proc floatPair(a: var Asm, scalar, vector: uint32) =
  if a.ops.len == 2:
    let n = a.arrangement(1)
    if n.size < 2 or n.full != (n.size == 3): a.badOperands
    a.put scalar or uint32(n.size - 2) shl 22 or uint32(n.num) shl 5 or a.fp(0, n.size)
  else: a.vectorFloat(vector)

proc permute(a: var Asm, base: uint32) = a.vectorThree(base, {0 .. 3})

proc extract(a: var Asm) =
  a.need(4)
  let t = a.arrangement
  if t.size != 0: a.badOperands
  a.put 0x2E000000'u32 or q(t) or a.vec(2, t) shl 16 or
    uint32(a.immIn(3, 0, if t.full: 15 else: 7)) shl 11 or a.vec(1, t) shl 5 or
    a.vec(0, t)

proc tableLookup(a: var Asm, base: uint32) =
  a.need(3)
  let t = a.arrangement
  if t.size != 0 or a.ops[1].kind != okTable: a.badOperands
  a.put base or q(t) or a.vec(2, t) shl 16 or uint32(a.ops[1].count - 1) shl 13 or
    uint32(a.ops[1].num) shl 5 or a.vec(0, t)

proc compareVector(a: var Asm, three, zero: uint32) =
  if a.ops.len == 3 and a.ops[2].kind in {okImm, okFloat}:
    if a.ops[2].imm != 0 or a.ops[2].float != 0 or zero == 0: a.badOperands
    a.ops.setLen(2)
    a.vectorTwo(zero, {0 .. 3})
  else:
    if three == 0: a.badOperands
    a.vectorThree(three, {0 .. 3})

proc systemRegister(a: Asm, i: int): uint32 =
  if a.ops[i].kind != okName: a.badOperands
  case a.ops[i].name
  of "cntvct_el0": 0x1BE040'u32
  of "cntfrq_el0": 0x1BE000'u32
  of "tpidr_el0": 0x1BD040'u32
  of "nzcv": 0x1B4200'u32
  of "fpcr": 0x1B4400'u32
  of "fpsr": 0x1B4420'u32
  else: a.bad("system register is not one asm knows: " & a.ops[i].name)

proc barrier(a: var Asm, op: uint32) =
  a.need(1)
  if a.ops[0].kind != okName: a.badOperands
  let kind = case a.ops[0].name
    of "sy": 15'u32
    of "st": 14
    of "ld": 13
    of "ish": 11
    of "ishst": 10
    of "ishld": 9
    of "nsh": 7
    else: a.bad("not a barrier: " & a.ops[0].name)
  a.put 0xD5033000'u32 or kind shl 8 or op

# --- Dispatch ----------------------------------------------------------------

proc zeroOperand(a: Asm, at: int): Opnd =
  Opnd(kind: okReg, num: 31, wide: a.isWide(at))

proc encode(a: var Asm) =
  const
    Ints = {0 .. 3}
    Small = {0 .. 2}
  let vector = a.isVector
  let name = a.name
  if name.startsWith("b."):
    a.need(1)
    a.target(0, 0x54000000'u32 or a.condition(name[2 .. ^1]))
    return
  case name
  of "add":
    if vector: a.vectorThree(0x0E208400'u32, Ints) else: a.addSub(false, false)
  of "sub":
    if vector: a.vectorThree(0x2E208400'u32, Ints) else: a.addSub(true, false)
  of "adds": a.addSub(false, true)
  of "subs": a.addSub(true, true)
  of "cmp", "cmn":
    if a.ops.len < 2: a.need(2)
    a.ops.insert(a.zeroOperand(0), 0)
    a.addSub(name == "cmp", true)
  of "neg", "negs":
    if vector:
      if name == "negs": a.bad("negs takes registers, not vectors")
      a.vectorTwo(0x2E20B800'u32, Ints)
      return
    if a.ops.len < 2: a.need(2)
    if a.ops[1].kind != okReg: a.badOperands
    a.ops.insert(a.zeroOperand(0), 1)
    a.addSub(true, name == "negs")
  of "and":
    if vector: a.vectorThree(0x0E201C00'u32, {0}, 0) else: a.logical(0, false)
  of "bic":
    if vector: a.vectorThree(0x0E201C00'u32, {0}, 1) else: a.logical(0, true)
  of "orr":
    if vector: a.vectorThree(0x0E201C00'u32, {0}, 2) else: a.logical(1, false)
  of "orn":
    if vector: a.vectorThree(0x0E201C00'u32, {0}, 3) else: a.logical(1, true)
  of "eor":
    if vector: a.vectorThree(0x2E201C00'u32, {0}, 0) else: a.logical(2, false)
  of "bsl": a.vectorThree(0x2E201C00'u32, {0}, 1)
  of "bit": a.vectorThree(0x2E201C00'u32, {0}, 2)
  of "bif": a.vectorThree(0x2E201C00'u32, {0}, 3)
  of "eon": a.logical(2, true)
  of "ands": a.logical(3, false)
  of "bics": a.logical(3, true)
  of "tst":
    if a.ops.len < 2: a.need(2)
    a.ops.insert(a.zeroOperand(0), 0)
    a.logical(3, false)
  of "mvn", "not":
    if vector: a.vectorTwo(0x2E205800'u32, {0}, 0); return
    if name == "not": a.bad("not takes vectors; use mvn")
    if a.ops.len < 2: a.need(2)
    a.ops.insert(a.zeroOperand(0), 1)
    a.logical(1, true)
  of "mov": a.move
  of "movn": a.moveWide(0x12800000'u32)
  of "movz": a.moveWide(0x52800000'u32)
  of "movk": a.moveWide(0x72800000'u32)
  of "lsl": a.shiftOp(0)
  of "lsr": a.shiftOp(1)
  of "asr": a.shiftOp(2)
  of "ror": a.shiftOp(3)
  of "ubfx": a.bitfieldOp(Ubfm, false)
  of "sbfx": a.bitfieldOp(Sbfm, false)
  of "bfxil": a.bitfieldOp(Bfm, false)
  of "ubfiz": a.bitfieldOp(Ubfm, true)
  of "sbfiz": a.bitfieldOp(Sbfm, true)
  of "bfi": a.bitfieldOp(Bfm, true)
  of "sxtb": a.extend(Sbfm, 7)
  of "sxth": a.extend(Sbfm, 15)
  of "sxtw": a.extend(Sbfm, 31)
  of "uxtb": a.extend(Ubfm, 7)
  of "uxth": a.extend(Ubfm, 15)
  of "extr":
    a.need(4)
    let wide = a.isWide
    a.put sf(wide) or 0x13800000'u32 or (if wide: 1'u32 shl 22 else: 0) or
      a.reg(2, wide) shl 16 or
      uint32(a.immIn(3, 0, if wide: 63 else: 31)) shl 10 or
      a.reg(1, wide) shl 5 or a.reg(0, wide)
  of "mul":
    if vector: a.vectorThree(0x0E209C00'u32, Small) else: a.mulAdd(0x1B000000'u32, false)
  of "mneg": a.mulAdd(0x1B008000'u32, false)
  of "madd": a.mulAdd(0x1B000000'u32, true)
  of "msub": a.mulAdd(0x1B008000'u32, true)
  of "smull":
    if vector: a.vectorLong(0x0E20C000'u32, false) else: a.mulLong(0x9B200000'u32)
  of "umull":
    if vector: a.vectorLong(0x2E20C000'u32, false) else: a.mulLong(0x9BA00000'u32)
  of "smaddl": a.mulLong(0x9B200000'u32, true)
  of "umaddl": a.mulLong(0x9BA00000'u32, true)
  of "smulh", "umulh":
    if not a.isWide: a.badOperands
    a.need(3)
    a.put (if name == "smulh": 0x9B407C00'u32 else: 0x9BC07C00'u32) or
      a.reg(2, true) shl 16 or a.reg(1, true) shl 5 or a.reg(0, true)
  of "udiv": a.threeReg(0x1AC00800'u32)
  of "sdiv": a.threeReg(0x1AC00C00'u32)
  of "adc": a.threeReg(0x1A000000'u32)
  of "adcs": a.threeReg(0x3A000000'u32)
  of "sbc": a.threeReg(0x5A000000'u32)
  of "sbcs": a.threeReg(0x7A000000'u32)
  of "csel": a.select(0x1A800000'u32)
  of "csinc": a.select(0x1A800400'u32)
  of "csinv": a.select(0x5A800000'u32)
  of "csneg": a.select(0x5A800400'u32)
  of "cinc": a.selectSame(0x1A800400'u32)
  of "cinv": a.selectSame(0x5A800000'u32)
  of "cneg": a.selectSame(0x5A800400'u32)
  of "cset": a.setOn(0x1A800400'u32)
  of "csetm": a.setOn(0x5A800000'u32)
  of "ccmp": a.condCompare(0x7A400000'u32)
  of "ccmn": a.condCompare(0x3A400000'u32)
  of "rbit":
    if vector: a.vectorTwo(0x2E205800'u32, {0}, 1) else: a.oneSource(0x5AC00000'u32)
  of "rev16":
    if vector: a.vectorTwo(0x0E201800'u32, {0}) else: a.oneSource(0x5AC00400'u32)
  of "rev":
    a.oneSource(if a.isWide: 0x5AC00C00'u32 else: 0x5AC00800'u32)
  of "rev32":
    if vector: a.vectorTwo(0x2E200800'u32, {0, 1}); return
    if not a.isWide: a.badOperands
    a.oneSource(0x5AC00800'u32)
  of "rev64": a.vectorTwo(0x0E200800'u32, Small)
  of "clz":
    if vector: a.vectorTwo(0x2E204800'u32, Small) else: a.oneSource(0x5AC01000'u32)
  of "cls":
    if vector: a.vectorTwo(0x0E204800'u32, Small) else: a.oneSource(0x5AC01400'u32)
  # Memory
  of "ldr": a.loadStore(true)
  of "str": a.loadStore(false)
  of "ldur": a.loadStore(true, true)
  of "stur": a.loadStore(false, true)
  of "ldrb": a.narrowAccess(0, true, false)
  of "ldrh": a.narrowAccess(1, true, false)
  of "strb": a.narrowAccess(0, false, false)
  of "strh": a.narrowAccess(1, false, false)
  of "ldrsb": a.narrowAccess(0, true, true)
  of "ldrsh": a.narrowAccess(1, true, true)
  of "ldrsw": a.narrowAccess(2, true, true)
  of "ldp": a.pair(true)
  of "stp": a.pair(false)
  # Branches
  of "b": a.need(1); a.target(0, 0x14000000'u32)
  of "bl": a.need(1); a.target(0, 0x94000000'u32)
  of "br": a.need(1); a.put 0xD61F0000'u32 or a.reg(0, true) shl 5
  of "blr": a.need(1); a.put 0xD63F0000'u32 or a.reg(0, true) shl 5
  of "ret":
    if a.ops.len == 0: a.put 0xD65F03C0'u32
    else:
      a.need(1)
      a.put 0xD65F0000'u32 or a.reg(0, true) shl 5
  of "cbz", "cbnz":
    a.need(2)
    let wide = a.isWide
    a.target(1, sf(wide) or
      (if name == "cbz": 0x34000000'u32 else: 0x35000000'u32) or a.reg(0, wide))
  of "tbz", "tbnz":
    a.need(3)
    let wide = a.isWide
    let bit = uint32(a.immIn(1, 0, if wide: 63 else: 31))
    a.target(2, (if name == "tbz": 0x36000000'u32 else: 0x37000000'u32) or
      (bit shr 5) shl 31 or (bit and 31) shl 19 or a.reg(0, wide))
  of "adr": a.need(2); a.target(1, 0x10000000'u32 or a.reg(0, true))
  of "nop": a.need(0); a.put 0xD503201F'u32
  of "yield": a.need(0); a.put 0xD503203F'u32
  of "isb": a.need(0); a.put 0xD5033FDF'u32
  of "dmb": a.barrier(0xBF)
  of "dsb": a.barrier(0x9F)
  of "brk": a.need(1); a.put 0xD4200000'u32 or uint32(a.immIn(0, 0, 0xFFFF)) shl 5
  of "mrs":
    a.need(2)
    a.put 0xD5200000'u32 or a.systemRegister(1) or a.reg(0, true)
  of "msr":
    a.need(2)
    if a.ops[0].kind == okName and a.ops[0].name notin ["nzcv", "fpcr", "fpsr"]:
      a.bad("cannot write " & a.ops[0].name)
    a.put 0xD5000000'u32 or a.systemRegister(0) or a.reg(1, true)
  # Floating point
  of "fadd": a.floatThree(2, 0x0E20D400'u32)
  of "fsub": a.floatThree(3, 0x0EA0D400'u32)
  of "fmul": a.floatThree(0, 0x2E20DC00'u32, 0x0F809000'u32)
  of "fdiv": a.floatThree(1, 0x2E20FC00'u32)
  of "fmax": a.floatThree(4, 0x0E20F400'u32)
  of "fmin": a.floatThree(5, 0x0EA0F400'u32)
  of "fmaxnm": a.floatThree(6, 0x0E20C400'u32)
  of "fminnm": a.floatThree(7, 0x0EA0C400'u32)
  of "fnmul": a.floatThree(8, 0)
  of "fmla": a.vectorFloat(0x0E20CC00'u32, 0x0F801000'u32)
  of "fmls": a.vectorFloat(0x0EA0CC00'u32, 0x0F805000'u32)
  of "fabd": a.vectorFloat(0x2EA0D400'u32)
  of "fabs": a.floatOne(1, 0x0EA0F800'u32)
  of "fneg": a.floatOne(2, 0x2EA0F800'u32)
  of "fsqrt": a.floatOne(3, 0x2EA1F800'u32)
  of "frintn": a.floatOne(8, 0x0E218800'u32)
  of "frintp": a.floatOne(9, 0x0EA18800'u32)
  of "frintm": a.floatOne(10, 0x0E219800'u32)
  of "frintz": a.floatOne(11, 0x0EA19800'u32)
  of "frinta": a.floatOne(12, 0x2E218800'u32)
  of "fmadd": a.floatFused(0x1F000000'u32)
  of "fmsub": a.floatFused(0x1F008000'u32)
  of "fnmadd": a.floatFused(0x1F200000'u32)
  of "fnmsub": a.floatFused(0x1F208000'u32)
  of "fcmp": a.floatCompare(0)
  of "fcmpe": a.floatCompare(0x10)
  of "fcsel": a.floatSelect
  of "fmov": a.floatMove
  of "fcvt": a.convertFloat
  of "scvtf": a.convertTo(0x1E220000'u32, 0x0E21D800'u32)
  of "ucvtf": a.convertTo(0x1E230000'u32, 0x2E21D800'u32)
  of "fcvtzs": a.convertFrom(0x1E380000'u32, 0x0EA1B800'u32)
  of "fcvtzu": a.convertFrom(0x1E390000'u32, 0x2EA1B800'u32)
  of "fcvtns": a.convertFrom(0x1E200000'u32, 0x0E21A800'u32)
  of "fcvtms": a.convertFrom(0x1E300000'u32, 0x0E21B800'u32)
  of "fcvtps": a.convertFrom(0x1E280000'u32, 0x0EA1A800'u32)
  of "fcvtas": a.convertFrom(0x1E240000'u32, 0x0E21C800'u32)
  of "faddp": a.floatPair(0x7E30D800'u32, 0x2E20D400'u32)
  of "fmaxp": a.floatPair(0x7E30F800'u32, 0x2E20F400'u32)
  of "fminp": a.floatPair(0x7EB0F800'u32, 0x2EA0F400'u32)
  of "fmaxv": a.floatAcross(0x6E30F800'u32)
  of "fminv": a.floatAcross(0x6EB0F800'u32)
  of "fcmeq": a.vectorFloat(0x0E20E400'u32)
  of "fcmge": a.vectorFloat(0x2E20E400'u32)
  of "fcmgt": a.vectorFloat(0x2EA0E400'u32)
  # Integer vectors
  of "mla": a.vectorThree(0x0E209400'u32, Small)
  of "mls": a.vectorThree(0x2E209400'u32, Small)
  of "addp":
    if a.ops.len == 2:
      let n = a.arrangement(1)
      if n.size != 3 or not n.full: a.badOperands
      a.put 0x5EF1B800'u32 or uint32(n.num) shl 5 or a.fp(0, 3)
    else: a.vectorThree(0x0E20BC00'u32, Ints)
  of "smax": a.vectorThree(0x0E206400'u32, Small)
  of "umax": a.vectorThree(0x2E206400'u32, Small)
  of "smin": a.vectorThree(0x0E206C00'u32, Small)
  of "umin": a.vectorThree(0x2E206C00'u32, Small)
  of "smaxp": a.vectorThree(0x0E20A400'u32, Small)
  of "umaxp": a.vectorThree(0x2E20A400'u32, Small)
  of "sminp": a.vectorThree(0x0E20AC00'u32, Small)
  of "uminp": a.vectorThree(0x2E20AC00'u32, Small)
  of "sabd": a.vectorThree(0x0E207400'u32, Small)
  of "uabd": a.vectorThree(0x2E207400'u32, Small)
  of "uhadd": a.vectorThree(0x2E200400'u32, Small)
  of "urhadd": a.vectorThree(0x2E201400'u32, Small)
  of "sqadd": a.vectorThree(0x0E200C00'u32, Ints)
  of "uqadd": a.vectorThree(0x2E200C00'u32, Ints)
  of "sqsub": a.vectorThree(0x0E202C00'u32, Ints)
  of "uqsub": a.vectorThree(0x2E202C00'u32, Ints)
  of "sshl": a.vectorThree(0x0E204400'u32, Ints)
  of "ushl": a.vectorThree(0x2E204400'u32, Ints)
  of "cmeq": a.compareVector(0x2E208C00'u32, 0x0E209800'u32)
  of "cmgt": a.compareVector(0x0E203400'u32, 0x0E208800'u32)
  of "cmge": a.compareVector(0x0E203C00'u32, 0x2E208800'u32)
  of "cmhi": a.compareVector(0x2E203400'u32, 0)
  of "cmhs": a.compareVector(0x2E203C00'u32, 0)
  of "cmlt": a.compareVector(0, 0x0E20A800'u32)
  of "cmle": a.compareVector(0, 0x2E209800'u32)
  of "cmtst": a.compareVector(0x0E208C00'u32, 0)
  of "abs": a.vectorTwo(0x0E20B800'u32, Ints)
  of "cnt": a.vectorTwo(0x0E205800'u32, {0})
  of "shl": a.vectorShift(0x0F005400'u32, true)
  of "sshr": a.vectorShift(0x0F000400'u32, false)
  of "ushr": a.vectorShift(0x2F000400'u32, false)
  of "ssra": a.vectorShift(0x0F001400'u32, false)
  of "usra": a.vectorShift(0x2F001400'u32, false)
  of "sshll", "sshll2": a.widen(0x0F00A400'u32, name == "sshll2", true)
  of "ushll", "ushll2": a.widen(0x2F00A400'u32, name == "ushll2", true)
  of "sxtl", "sxtl2": a.widen(0x0F00A400'u32, name == "sxtl2", false)
  of "uxtl", "uxtl2": a.widen(0x2F00A400'u32, name == "uxtl2", false)
  of "shrn", "shrn2": a.narrowShift(0x0F008400'u32, name == "shrn2")
  of "xtn", "xtn2": a.narrow(0x0E212800'u32, name == "xtn2")
  of "sqxtn", "sqxtn2": a.narrow(0x0E214800'u32, name == "sqxtn2")
  of "uqxtn", "uqxtn2": a.narrow(0x2E214800'u32, name == "uqxtn2")
  of "sqxtun", "sqxtun2": a.narrow(0x2E212800'u32, name == "sqxtun2")
  of "smull2": a.vectorLong(0x0E20C000'u32, true)
  of "umull2": a.vectorLong(0x2E20C000'u32, true)
  of "smlal", "smlal2": a.vectorLong(0x0E208000'u32, name == "smlal2")
  of "umlal", "umlal2": a.vectorLong(0x2E208000'u32, name == "umlal2")
  of "saddl", "saddl2": a.vectorLong(0x0E200000'u32, name == "saddl2")
  of "uaddl", "uaddl2": a.vectorLong(0x2E200000'u32, name == "uaddl2")
  of "ssubl", "ssubl2": a.vectorLong(0x0E202000'u32, name == "ssubl2")
  of "usubl", "usubl2": a.vectorLong(0x2E202000'u32, name == "usubl2")
  of "saddw", "saddw2": a.vectorLong(0x0E201000'u32, name == "saddw2", true)
  of "uaddw", "uaddw2": a.vectorLong(0x2E201000'u32, name == "uaddw2", true)
  of "saddlp": a.pairwiseLong(0x0E202800'u32)
  of "uaddlp": a.pairwiseLong(0x2E202800'u32)
  of "sadalp": a.pairwiseLong(0x0E206800'u32)
  of "uadalp": a.pairwiseLong(0x2E206800'u32)
  of "addv": a.across(0x0E31B800'u32, false)
  of "smaxv": a.across(0x0E30A800'u32, false)
  of "umaxv": a.across(0x2E30A800'u32, false)
  of "sminv": a.across(0x0E31A800'u32, false)
  of "uminv": a.across(0x2E31A800'u32, false)
  of "saddlv": a.across(0x0E303800'u32, true)
  of "uaddlv": a.across(0x2E303800'u32, true)
  of "dup": a.duplicate
  of "umov": a.laneToReg(false)
  of "smov": a.laneToReg(true)
  of "ins":
    a.need(2)
    if a.ops[0].kind != okLane: a.badOperands
    a.vectorMove
  of "movi": a.moveImmediate(false)
  of "mvni": a.moveImmediate(true)
  of "ext": a.extract
  of "zip1": a.permute(0x0E003800'u32)
  of "zip2": a.permute(0x0E007800'u32)
  of "uzp1": a.permute(0x0E001800'u32)
  of "uzp2": a.permute(0x0E005800'u32)
  of "trn1": a.permute(0x0E002800'u32)
  of "trn2": a.permute(0x0E006800'u32)
  of "tbl": a.tableLookup(0x0E000000'u32)
  of "tbx": a.tableLookup(0x0E001000'u32)
  else: a.bad("arm64 has no instruction asm knows as " & name)

proc argumentRegisters*(params: openArray[AsmParam]): Table[string, string] =
  var ints, floats = 0
  for param in params:
    case param.typ.kind
    of akF32, akF64:
      result[param.name] = (if param.typ.kind == akF32: "s" else: "d") & $floats
      inc floats
    else:
      result[param.name] = "x" & $ints
      inc ints

proc assemble*(forms: openArray[Value], params: openArray[AsmParam]): seq[uint8] =
  var a = Asm(regs: argumentRegisters(params), form: NIL)
  var last = ""
  for form in forms:
    a.form = form
    a.name = form.opName
    case a.name
    of "label": a.labels.define(form, a.code.len)
    of "word":
      if form.body.len == 0: a.bad("word needs a value")
      for item in form.body: a.code.put(dataWord(item, 4, form), 4)
      last = a.name
    else:
      a.ops.setLen(0)
      for item in form.body: a.ops.add a.operand(item)
      a.encode
      last = a.name
  if last notin ["ret", "b", "br", "word"]:
    failAsm("code must end in ret, or a jump; this one runs past its end",
            if forms.len > 0: forms[^1] else: NIL)
  a.resolve
  a.code
