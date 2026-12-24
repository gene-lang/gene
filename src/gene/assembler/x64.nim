## The x86-64 assembler behind `asm`: instructions as Gene data, to bytes.
##
## Operands are in Intel order. Every instruction here is in the base x86-64
## architecture, SSE2 included, so it runs on any such CPU. `(byte 0x...)`
## writes one that is not.

import std/[strutils, tables]
import ../[printer, types]
import ./common

type
  OpndKind = enum okReg, okXmm, okMem, okImm, okName

  Opnd = object
    kind: OpndKind
    num: int
    size: int                ## bytes, of okReg and of okMem when written
    imm: int64
    unsigned: bool           ## of okImm: past int64, held as its bits
    name: string             ## of okName, and of an okMem that is a label
    base, index: int         ## of okMem, or -1
    scale: int
    disp: int64

  Asm = object
    code: seq[uint8]
    labels: Labels
    regs: Table[string, string]
    fixups: seq[tuple[at, stop: int, name: string, form: Value]]
      ## A distance from `stop`, the end of its instruction.
    form: Value
    ops: seq[Opnd]
    name: string

const
  Names64 = ["rax", "rcx", "rdx", "rbx", "rsp", "rbp", "rsi", "rdi"]
  Names32 = ["eax", "ecx", "edx", "ebx", "esp", "ebp", "esi", "edi"]
  Names16 = ["ax", "cx", "dx", "bx", "sp", "bp", "si", "di"]
  Names8 = ["al", "cl", "dl", "bl", "spl", "bpl", "sil", "dil"]
  IntArguments = ["rdi", "rsi", "rdx", "rcx", "r8", "r9"]
  SizeNames = {"byte": 1, "word": 2, "dword": 4, "qword": 8}.toTable

  Conditions = {
    "o": 0, "no": 1, "b": 2, "c": 2, "nae": 2, "ae": 3, "nb": 3, "nc": 3,
    "e": 4, "z": 4, "ne": 5, "nz": 5, "be": 6, "na": 6, "a": 7, "nbe": 7,
    "s": 8, "ns": 9, "p": 10, "pe": 10, "np": 11, "po": 11, "l": 12, "nge": 12,
    "ge": 13, "nl": 13, "le": 14, "ng": 14, "g": 15, "nle": 15}.toTable

  Arithmetic = ["add", "or", "adc", "sbb", "and", "sub", "xor", "cmp"]
  Shifts = ["rol", "ror", "rcl", "rcr", "shl", "shr", "", "sar"]
  Unary = {"not": 2, "neg": 3, "mul": 4, "div": 6, "idiv": 7}.toTable

  # Instructions of the shape `op xmm, xmm/mem`: the mandatory prefix, or 0,
  # and the opcode after 0F.
  Sse = {
    "addps": (0, 0x58), "addpd": (0x66, 0x58), "addss": (0xF3, 0x58), "addsd": (0xF2, 0x58),
    "mulps": (0, 0x59), "mulpd": (0x66, 0x59), "mulss": (0xF3, 0x59), "mulsd": (0xF2, 0x59),
    "subps": (0, 0x5C), "subpd": (0x66, 0x5C), "subss": (0xF3, 0x5C), "subsd": (0xF2, 0x5C),
    "minps": (0, 0x5D), "minpd": (0x66, 0x5D), "minss": (0xF3, 0x5D), "minsd": (0xF2, 0x5D),
    "divps": (0, 0x5E), "divpd": (0x66, 0x5E), "divss": (0xF3, 0x5E), "divsd": (0xF2, 0x5E),
    "maxps": (0, 0x5F), "maxpd": (0x66, 0x5F), "maxss": (0xF3, 0x5F), "maxsd": (0xF2, 0x5F),
    "sqrtps": (0, 0x51), "sqrtpd": (0x66, 0x51), "sqrtss": (0xF3, 0x51), "sqrtsd": (0xF2, 0x51),
    "andps": (0, 0x54), "andpd": (0x66, 0x54), "andnps": (0, 0x55), "andnpd": (0x66, 0x55),
    "orps": (0, 0x56), "orpd": (0x66, 0x56), "xorps": (0, 0x57), "xorpd": (0x66, 0x57),
    "ucomiss": (0, 0x2E), "ucomisd": (0x66, 0x2E), "comiss": (0, 0x2F), "comisd": (0x66, 0x2F),
    "unpcklps": (0, 0x14), "unpcklpd": (0x66, 0x14),
    "unpckhps": (0, 0x15), "unpckhpd": (0x66, 0x15),
    "cvtss2sd": (0xF3, 0x5A), "cvtsd2ss": (0xF2, 0x5A), "cvtps2pd": (0, 0x5A),
    "cvtpd2ps": (0x66, 0x5A), "cvtdq2ps": (0, 0x5B), "cvtps2dq": (0x66, 0x5B),
    "cvttps2dq": (0xF3, 0x5B), "cvtdq2pd": (0xF3, 0xE6),
    "paddb": (0x66, 0xFC), "paddw": (0x66, 0xFD), "paddd": (0x66, 0xFE), "paddq": (0x66, 0xD4),
    "psubb": (0x66, 0xF8), "psubw": (0x66, 0xF9), "psubd": (0x66, 0xFA), "psubq": (0x66, 0xFB),
    "paddsb": (0x66, 0xEC), "paddsw": (0x66, 0xED), "paddusb": (0x66, 0xDC), "paddusw": (0x66, 0xDD),
    "psubsb": (0x66, 0xE8), "psubsw": (0x66, 0xE9), "psubusb": (0x66, 0xD8), "psubusw": (0x66, 0xD9),
    "pmullw": (0x66, 0xD5), "pmulhw": (0x66, 0xE5), "pmulhuw": (0x66, 0xE4),
    "pmuludq": (0x66, 0xF4), "pmaddwd": (0x66, 0xF5), "psadbw": (0x66, 0xF6),
    "pavgb": (0x66, 0xE0), "pavgw": (0x66, 0xE3),
    "pminub": (0x66, 0xDA), "pmaxub": (0x66, 0xDE), "pminsw": (0x66, 0xEA), "pmaxsw": (0x66, 0xEE),
    "pcmpeqb": (0x66, 0x74), "pcmpeqw": (0x66, 0x75), "pcmpeqd": (0x66, 0x76),
    "pcmpgtb": (0x66, 0x64), "pcmpgtw": (0x66, 0x65), "pcmpgtd": (0x66, 0x66),
    "pand": (0x66, 0xDB), "pandn": (0x66, 0xDF), "por": (0x66, 0xEB), "pxor": (0x66, 0xEF),
    "punpcklbw": (0x66, 0x60), "punpcklwd": (0x66, 0x61), "punpckldq": (0x66, 0x62),
    "punpckhbw": (0x66, 0x68), "punpckhwd": (0x66, 0x69), "punpckhdq": (0x66, 0x6A),
    "punpcklqdq": (0x66, 0x6C), "punpckhqdq": (0x66, 0x6D),
    "packsswb": (0x66, 0x63), "packuswb": (0x66, 0x67), "packssdw": (0x66, 0x6B)}.toTable

  # The same with a trailing byte.
  SseImm = {
    "shufps": (0, 0xC6), "shufpd": (0x66, 0xC6), "pshufd": (0x66, 0x70),
    "pshuflw": (0xF2, 0x70), "pshufhw": (0xF3, 0x70), "cmpps": (0, 0xC2),
    "cmppd": (0x66, 0xC2), "cmpss": (0xF3, 0xC2), "cmpsd": (0xF2, 0xC2)}.toTable

  # Moves: the prefix, and the opcodes that load and that store. An opcode of
  # -1 is a direction the instruction lacks.
  SseMoves = {
    "movups": (0, 0x10, 0x11), "movupd": (0x66, 0x10, 0x11),
    "movaps": (0, 0x28, 0x29), "movapd": (0x66, 0x28, 0x29),
    "movss": (0xF3, 0x10, 0x11), "movsd": (0xF2, 0x10, 0x11),
    "movdqa": (0x66, 0x6F, 0x7F), "movdqu": (0xF3, 0x6F, 0x7F),
    "movntps": (0, -1, 0x2B), "movntdq": (0x66, -1, 0xE7),
    "movlps": (0, 0x12, 0x13), "movhps": (0, 0x16, 0x17),
    "movlpd": (0x66, 0x12, 0x13), "movhpd": (0x66, 0x16, 0x17)}.toTable

  # Vector shifts: the opcode by a register, then the opcode and digit by a
  # constant.
  SseShifts = {
    "psrlw": (0xD1, 0x71, 2), "psrld": (0xD2, 0x72, 2), "psrlq": (0xD3, 0x73, 2),
    "psraw": (0xE1, 0x71, 4), "psrad": (0xE2, 0x72, 4),
    "psllw": (0xF1, 0x71, 6), "pslld": (0xF2, 0x72, 6), "psllq": (0xF3, 0x73, 6),
    "psrldq": (-1, 0x73, 3), "pslldq": (-1, 0x73, 7)}.toTable

  # No operands.
  Plain = {
    "ret": @[0xC3'u8], "nop": @[0x90'u8], "cqo": @[0x48'u8, 0x99],
    "cdq": @[0x99'u8], "cdqe": @[0x48'u8, 0x98], "rdtsc": @[0x0F'u8, 0x31],
    "cpuid": @[0x0F'u8, 0xA2], "mfence": @[0x0F'u8, 0xAE, 0xF0],
    "lfence": @[0x0F'u8, 0xAE, 0xE8], "sfence": @[0x0F'u8, 0xAE, 0xF8],
    "pause": @[0xF3'u8, 0x90], "ud2": @[0x0F'u8, 0x0B], "int3": @[0xCC'u8],
    "clc": @[0xF8'u8], "stc": @[0xF9'u8], "cld": @[0xFC'u8]}.toTable

proc bad(a: Asm, message: string) {.noreturn.} = failAsm(message, a.form)

proc badOperands(a: Asm) {.noreturn.} = a.bad("operands do not fit " & a.name)

proc fits8(value: int64): bool = value >= -128 and value <= 127
proc fits32(value: int64): bool =
  value >= int64(low(int32)) and value <= int64(high(int32))

# --- Operands ----------------------------------------------------------------

proc parseRegister(name: string, o: var Opnd): bool =
  template named(list, bytes: untyped) =
    let at = list.find(name)
    if at >= 0:
      o = Opnd(kind: okReg, num: at, size: bytes)
      return true
  named(Names64, 8)
  named(Names32, 4)
  named(Names16, 2)
  named(Names8, 1)
  if name.startsWith("xmm"):
    let number = suffixNumber(name, 3, 16)
    if number < 0: return false
    o = Opnd(kind: okXmm, num: number)
    return true
  if name.len >= 2 and name[0] == 'r':
    var digits = name
    var size = 8
    case name[^1]
    of 'd': size = 4
    of 'w': size = 2
    of 'b': size = 1
    else: discard
    if size != 8: digits.setLen(name.len - 1)
    let number = suffixNumber(digits, 1, 16)
    if number < 8: return false
    o = Opnd(kind: okReg, num: number, size: size)
    return true

proc isRegisterName*(name: string): bool =
  var o: Opnd
  parseRegister(name, o) or name in ["ah", "bh", "ch", "dh", "rip"]

proc register(a: Asm, value: Value, o: var Opnd): bool =
  value.kind == vkSymbol and
    parseRegister(a.regs.getOrDefault(value.symVal, value.symVal), o)

proc parseMem(a: Asm, items: openArray[Value]): Opnd =
  ## [rdi], [rdi + 8], [rdi + rcx * 8 - 16], or [table], a label.
  result = Opnd(kind: okMem, base: -1, index: -1, scale: 1)
  if items.len == 0: a.bad("an address needs a register")
  var i = 0
  var sign = 1'i64
  while true:
    if i >= items.len: a.bad("address ends in an operator")
    var o: Opnd
    if a.register(items[i], o):
      if sign < 0: a.bad("a register cannot be subtracted in an address")
      if o.kind != okReg or o.size != 8: a.bad("an address uses 64-bit registers")
      inc i
      if i < items.len and items[i].kind == vkSymbol and items[i].symVal == "*":
        if i + 1 >= items.len: a.bad("address ends in an operator")
        let scale = intOf(items[i + 1], a.form)
        if scale notin [1'i64, 2, 4, 8]: a.bad("a scale is 1, 2, 4 or 8")
        if result.index >= 0: a.bad("an address has one scaled register")
        result.index = o.num
        result.scale = int(scale)
        i += 2
      elif result.base < 0: result.base = o.num
      elif result.index < 0: result.index = o.num
      else: a.bad("an address has at most two registers")
    elif items[i].kind == vkInt:
      let value = intOf(items[i], a.form)
      if not value.fits32 or not result.disp.fits32:
        a.bad("offset does not fit 32 bits")
      result.disp += sign * value
      inc i
    elif items[i].kind == vkSymbol and items.len == 1:
      result.name = items[i].symVal
      return
    else: a.bad("not part of an address: " & items[i].print())
    if i >= items.len: break
    if items[i].kind != vkSymbol or items[i].symVal notin ["+", "-"]:
      a.bad("write + or - between the parts of an address")
    sign = if items[i].symVal == "-": -1 else: 1
    inc i
  if not result.disp.fits32: a.bad("offset does not fit 32 bits")
  if result.index == 4:
    if result.scale != 1 or result.base == 4: a.bad("rsp cannot be an index")
    swap(result.base, result.index)

proc operand(a: Asm, value: Value): Opnd =
  case value.kind
  of vkInt:
    result = Opnd(kind: okImm)
    result.imm = intOf(value, a.form, result.unsigned)
    return
  of vkSymbol:
    if a.register(value, result): return
    if value.symVal in ["ah", "bh", "ch", "dh"]:
      a.bad("asm does not take " & value.symVal & "; shift the wider register")
    return Opnd(kind: okName, name: value.symVal)
  of vkList: return a.parseMem(value.listItems)
  of vkNode:
    if value.head.kind == vkSymbol and SizeNames.hasKey(value.head.symVal) and
        value.props.len == 0 and value.body.len == 1 and
        value.body[0].kind == vkList:
      result = a.parseMem(value.body[0].listItems)
      result.size = SizeNames[value.head.symVal]
      return
  else: discard
  a.bad("not an operand: " & value.print())

proc need(a: Asm, count: int) =
  if a.ops.len != count:
    a.bad(a.name & " takes " & $count & " operand(s), got " & $a.ops.len)

proc commonSize(a: Asm): int =
  ## The operand size, which registers give and memory may repeat.
  for o in a.ops:
    if o.kind == okXmm: a.badOperands
    if o.kind in {okReg, okMem} and o.size != 0:
      if result != 0 and result != o.size: a.bad("operands differ in size")
      result = o.size
  if result == 0:
    a.bad("the size is not known; write (dword [rdi]), or byte, word or qword")

# --- Encoding ----------------------------------------------------------------

proc put(a: var Asm, bytes: varargs[int]) =
  for b in bytes: a.code.add uint8(b and 0xFF)

proc modrm(a: var Asm, reg: int, rm: Opnd) =
  let field = (reg and 7) shl 3
  if rm.kind in {okReg, okXmm}:
    a.put 0xC0 or field or (rm.num and 7)
    return
  if rm.name.len > 0:                    # relative to the next instruction
    a.put 0x05 or field
    a.fixups.add (a.code.len, 0, rm.name, a.form)
    a.put 0, 0, 0, 0
    return
  let scale = case rm.scale
    of 2: 1
    of 4: 2
    of 8: 3
    else: 0
  if rm.base < 0:                        # no base: always 32-bit offset
    a.put 0x04 or field
    a.put scale shl 6 or (if rm.index < 0: 4 else: rm.index and 7) shl 3 or 5
    a.code.put(cast[uint64](rm.disp), 4)
    return
  let shape = if rm.disp == 0 and (rm.base and 7) != 5: 0x00
              elif rm.disp.fits8: 0x40
              else: 0x80
  if rm.index >= 0 or (rm.base and 7) == 4:
    a.put shape or field or 4
    a.put scale shl 6 or (if rm.index < 0: 4 else: rm.index and 7) shl 3 or
      (rm.base and 7)
  else: a.put shape or field or (rm.base and 7)
  if shape == 0x40: a.put int(rm.disp)
  elif shape == 0x80: a.code.put(cast[uint64](rm.disp), 4)

proc instruction(a: var Asm, prefix, size: int, opcode: openArray[int],
                 reg: int, rm: Opnd, byteReg = false) =
  ## `size` is the operand size: 2 takes a prefix and 8 a REX bit.
  ## `byteReg` says that `reg` is a byte register too.
  if size == 2: a.put 0x66
  if prefix != 0: a.put prefix
  var rex = 0
  if size == 8: rex = rex or 0x48
  if reg >= 8: rex = rex or 0x44
  if rm.kind == okMem:
    if rm.index >= 8: rex = rex or 0x42
    if rm.base >= 8: rex = rex or 0x41
  elif rm.num >= 8: rex = rex or 0x41
  if (rm.kind == okReg and rm.size == 1 and rm.num in 4 .. 7) or
      (byteReg and reg in 4 .. 7):
    rex = rex or 0x40                    # spl, bpl, sil, dil
  if rex != 0: a.put rex
  a.put opcode
  a.modrm(reg, rm)

proc immediate(a: var Asm, value: int64, size: int) =
  a.code.put(cast[uint64](value), min(size, 4))

proc checkImmediate(a: Asm, o: Opnd, size: int): int64 =
  ## `o` as the sign-extended constant an instruction of `size` holds.
  let value = o.imm
  if o.unsigned and size < 8: a.bad("immediate does not fit " & $(size * 8) & " bits")
  case size
  of 1:
    if value < -128 or value > 255: a.bad("immediate does not fit a byte: " & $value)
    int64(cast[int8](value and 0xFF))
  of 2:
    if value < -32768 or value > 65535: a.bad("immediate does not fit 16 bits: " & $value)
    int64(cast[int16](value and 0xFFFF))
  of 4:
    if value < int64(low(int32)) or value > int64(high(uint32)):
      a.bad("immediate does not fit 32 bits: " & $value)
    int64(cast[int32](value and 0xFFFFFFFF'i64))
  else:
    if not value.fits32:
      a.bad("immediate does not fit 32 bits: " & $value &
        "; move it into a register")
    value

proc arithmetic(a: var Asm, digit: int) =
  a.need(2)
  let size = a.commonSize
  let wide = if size == 1: 0 else: 1
  let (d, n) = (a.ops[0], a.ops[1])
  if n.kind == okImm and d.kind in {okReg, okMem}:
    let value = a.checkImmediate(n, size)
    if size > 1 and value.fits8:
      a.instruction(0, size, [0x83], digit, d)
      a.put int(value)
    elif d.kind == okReg and d.num == 0:
      if size == 2: a.put 0x66
      if size == 8: a.put 0x48
      a.put digit * 8 + 4 + wide
      a.immediate(value, size)
    else:
      a.instruction(0, size, [0x80 + wide], digit, d)
      a.immediate(value, size)
  elif n.kind == okReg and d.kind in {okReg, okMem}:
    a.instruction(0, size, [digit * 8 + wide], n.num, d, size == 1)
  elif n.kind == okMem and d.kind == okReg:
    a.instruction(0, size, [digit * 8 + 2 + wide], d.num, n, size == 1)
  else: a.badOperands

proc move(a: var Asm) =
  a.need(2)
  let size = a.commonSize
  let wide = if size == 1: 0 else: 1
  let (d, n) = (a.ops[0], a.ops[1])
  if n.kind == okImm and d.kind == okReg:
    if size == 8 and not n.imm.fits32:
      a.put 0x48 or (if d.num >= 8: 1 else: 0), 0xB8 or (d.num and 7)
      a.code.put(cast[uint64](n.imm), 8)
      return
    let value = a.checkImmediate(n, size)
    if size == 8:
      a.instruction(0, 8, [0xC7], 0, d)
    else:
      if size == 2: a.put 0x66
      if d.num >= 8: a.put 0x41
      elif size == 1 and d.num >= 4: a.put 0x40
      a.put (if size == 1: 0xB0 else: 0xB8) or (d.num and 7)
    a.immediate(value, size)
  elif n.kind == okImm and d.kind == okMem:
    let value = a.checkImmediate(n, size)
    a.instruction(0, size, [0xC6 + wide], 0, d)
    a.immediate(value, size)
  elif n.kind == okReg and d.kind in {okReg, okMem}:
    a.instruction(0, size, [0x88 + wide], n.num, d, size == 1)
  elif n.kind == okMem and d.kind == okReg:
    a.instruction(0, size, [0x8A + wide], d.num, n, size == 1)
  else: a.badOperands

proc test(a: var Asm) =
  a.need(2)
  let size = a.commonSize
  let wide = if size == 1: 0 else: 1
  let (d, n) = (a.ops[0], a.ops[1])
  if n.kind == okImm and d.kind in {okReg, okMem}:
    let value = a.checkImmediate(n, size)
    if d.kind == okReg and d.num == 0:
      if size == 2: a.put 0x66
      if size == 8: a.put 0x48
      a.put 0xA8 + wide
    else: a.instruction(0, size, [0xF6 + wide], 0, d)
    a.immediate(value, size)
  elif n.kind == okReg and d.kind in {okReg, okMem}:
    a.instruction(0, size, [0x84 + wide], n.num, d, size == 1)
  else: a.badOperands

proc oneOperand(a: var Asm, opcode, digit: int) =
  a.need(1)
  let size = a.commonSize
  if a.ops[0].kind notin {okReg, okMem}: a.badOperands
  a.instruction(0, size, [opcode + (if size == 1: 0 else: 1)], digit, a.ops[0])

proc shift(a: var Asm, digit: int) =
  a.need(2)
  let count = a.ops[1]
  a.ops.setLen(1)
  let size = a.commonSize
  let wide = if size == 1: 0 else: 1
  let d = a.ops[0]
  if d.kind notin {okReg, okMem}: a.badOperands
  if count.kind == okImm:
    if count.imm < 0 or count.imm >= size * 8: a.bad("shift is out of range")
    if count.imm == 1: a.instruction(0, size, [0xD0 + wide], digit, d)
    else:
      a.instruction(0, size, [0xC0 + wide], digit, d)
      a.put int(count.imm)
  elif count.kind == okReg and count.size == 1 and count.num == 1:
    a.instruction(0, size, [0xD2 + wide], digit, d)
  else: a.bad(a.name & " shifts by a constant or by cl")

proc multiply(a: var Asm) =
  if a.ops.len == 1:
    a.oneOperand(0xF6, 5)
    return
  if a.ops.len == 2 and a.ops[1].kind == okImm: a.ops.insert(a.ops[0], 1)
  if a.ops.len notin 2 .. 3: a.need(2)
  let size = a.commonSize
  let d = a.ops[0]
  let n = a.ops[1]
  if size == 1 or d.kind != okReg or n.kind notin {okReg, okMem}: a.badOperands
  if a.ops.len == 2:
    a.instruction(0, size, [0x0F, 0xAF], d.num, n)
    return
  if a.ops[2].kind != okImm: a.badOperands
  let value = a.checkImmediate(a.ops[2], size)
  if value.fits8:
    a.instruction(0, size, [0x6B], d.num, n)
    a.put int(value)
  else:
    a.instruction(0, size, [0x69], d.num, n)
    a.immediate(value, size)

proc regFromAny(a: var Asm, opcode: openArray[int], prefix = 0) =
  ## `op reg, reg/mem` of one size, 16 bits or more.
  a.need(2)
  let size = a.commonSize
  if size == 1 or a.ops[0].kind != okReg or a.ops[1].kind notin {okReg, okMem}:
    a.badOperands
  a.instruction(prefix, size, opcode, a.ops[0].num, a.ops[1])

proc extend(a: var Asm, opcode: int) =
  a.need(2)
  let (d, n) = (a.ops[0], a.ops[1])
  if d.kind != okReg or n.kind notin {okReg, okMem}: a.badOperands
  if n.size == 0: a.bad("the size is not known; write (byte [rdi]) or (word [rdi])")
  if n.size > 2 or d.size <= n.size: a.badOperands
  a.instruction(0, d.size, [0x0F, opcode + n.size - 1], d.num, n)

proc exchange(a: var Asm) =
  a.need(2)
  let size = a.commonSize
  let (d, n) = (a.ops[0], a.ops[1])
  let wide = if size == 1: 0 else: 1
  if d.kind == okReg and n.kind in {okReg, okMem}:
    if n.kind == okReg and size > 1 and (d.num == 0 or n.num == 0) and
        not (size == 4 and d.num == 0 and n.num == 0):
      let other = if d.num == 0: n.num else: d.num
      if size == 2: a.put 0x66
      let rex = (if size == 8: 0x48 else: 0) or (if other >= 8: 0x41 else: 0)
      if rex != 0: a.put rex
      a.put 0x90 or (other and 7)
    elif n.kind == okReg: a.instruction(0, size, [0x86 + wide], d.num, n, size == 1)
    else: a.instruction(0, size, [0x86 + wide], d.num, n, size == 1)
  elif d.kind == okMem and n.kind == okReg:
    a.instruction(0, size, [0x86 + wide], n.num, d, size == 1)
  else: a.badOperands

proc jump(a: var Asm, opcode: openArray[int]) =
  a.need(1)
  if a.ops[0].kind != okName: a.bad(a.name & " goes to a label")
  a.put opcode
  a.fixups.add (a.code.len, 0, a.ops[0].name, a.form)
  a.put 0, 0, 0, 0

proc jumpOrCall(a: var Asm, near, digit: int) =
  a.need(1)
  let o = a.ops[0]
  if o.kind == okName: a.jump([near])
  elif o.kind == okReg and o.size == 8: a.instruction(0, 4, [0xFF], digit, o)
  elif o.kind == okMem and o.size in [0, 8]: a.instruction(0, 4, [0xFF], digit, o)
  else: a.badOperands

proc stack(a: var Asm, base: int) =
  a.need(1)
  let o = a.ops[0]
  if o.kind != okReg or o.size != 8: a.bad(a.name & " takes a 64-bit register")
  if o.num >= 8: a.put 0x41
  a.put base or (o.num and 7)

# --- SSE ---------------------------------------------------------------------

proc xmm(a: Asm, i: int): int =
  if a.ops[i].kind != okXmm: a.badOperands
  a.ops[i].num

proc accessSize(name: string): int =
  ## How many bytes an SSE instruction reads or writes in memory.
  case name
  of "cvtsd2ss", "cvtps2pd", "cvtdq2pd", "movlps", "movhps", "movlpd", "movhpd",
     "cvttsd2si", "cvtsd2si": 8
  of "cvtss2sd", "cvttss2si", "cvtss2si": 4
  else:
    if name.endsWith("ss"): 4
    elif name.endsWith("sd"): 8
    else: 16

proc checkAccess(a: Asm, o: Opnd) =
  ## A size written on an address must be the instruction's own.
  if o.kind == okMem and o.size != 0 and o.size != accessSize(a.name):
    a.bad(a.name & " reaches " & $accessSize(a.name) & " bytes of memory, not " &
      $o.size)

proc xmmOrMem(a: Asm, i: int): Opnd =
  if a.ops[i].kind notin {okXmm, okMem}: a.badOperands
  a.checkAccess(a.ops[i])
  a.ops[i]

proc byteAt(a: Asm, i: int): int =
  if a.ops[i].kind != okImm: a.badOperands
  if a.ops[i].imm < 0 or a.ops[i].imm > 255: a.bad("immediate does not fit a byte")
  int(a.ops[i].imm)

proc sse(a: var Asm, prefix, opcode, reg: int, rm: Opnd, size = 4) =
  a.instruction(prefix, size, [0x0F, opcode], reg, rm)

proc sseMove(a: var Asm, move: (int, int, int)) =
  a.need(2)
  let (prefix, load, store) = move
  if a.ops[0].kind == okXmm and load >= 0:
    let n = a.xmmOrMem(1)
    if a.name[3] in {'l', 'h'} and n.kind != okMem: a.badOperands
    a.sse(prefix, load, a.ops[0].num, n)
  elif a.ops[0].kind == okMem and store >= 0:
    a.checkAccess(a.ops[0])
    a.sse(prefix, store, a.xmm(1), a.ops[0])
  else: a.badOperands

proc moveBits(a: var Asm, size: int) =
  ## movd and movq, between a vector and a register or memory.
  a.need(2)
  let (d, n) = (a.ops[0], a.ops[1])
  proc other(a: Asm, o: Opnd) =
    if o.kind notin {okReg, okMem} or (o.size != size and
        (o.kind == okReg or o.size != 0)):
      a.badOperands
  if size == 8 and d.kind == okXmm and n.kind in {okXmm, okMem}:
    if n.kind == okMem: a.other(n)
    a.sse(0xF3, 0x7E, d.num, n)
  elif size == 8 and d.kind == okMem and n.kind == okXmm:
    a.other(d)
    a.sse(0x66, 0xD6, n.num, d)
  elif d.kind == okXmm:
    a.other(n)
    a.sse(0x66, 0x6E, d.num, n, size)
  elif n.kind == okXmm:
    a.other(d)
    a.sse(0x66, 0x7E, n.num, d, size)
  else: a.badOperands

proc fromInteger(a: var Asm, prefix: int) =
  a.need(2)
  let n = a.ops[1]
  if n.kind notin {okReg, okMem}: a.badOperands
  if n.size notin [4, 8]: a.bad("the integer is a 32-bit or 64-bit one")
  a.sse(prefix, 0x2A, a.xmm(0), n, n.size)

proc toInteger(a: var Asm, prefix, opcode: int) =
  a.need(2)
  let d = a.ops[0]
  if d.kind != okReg or d.size notin [4, 8]: a.badOperands
  a.sse(prefix, opcode, d.num, a.xmmOrMem(1), d.size)

proc mask(a: var Asm, prefix, opcode: int) =
  a.need(2)
  if a.ops[0].kind != okReg or a.ops[0].size != 4: a.bad(a.name & " writes a 32-bit register")
  discard a.xmm(1)
  a.sse(prefix, opcode, a.ops[0].num, a.ops[1])

proc sseShift(a: var Asm, shift: (int, int, int)) =
  a.need(2)
  let (byReg, byImm, digit) = shift
  if a.ops[1].kind == okImm:
    discard a.xmm(0)
    let count = a.byteAt(1)
    a.sse(0x66, byImm, digit, a.ops[0])
    a.put count
  else:
    if byReg < 0: a.badOperands
    a.sse(0x66, byReg, a.xmm(0), a.xmmOrMem(1))

# --- Dispatch ----------------------------------------------------------------

proc encode(a: var Asm) =
  let name = a.name
  let group = Arithmetic.find(name)
  if group >= 0: a.arithmetic(group); return
  let shiftDigit = Shifts.find(name)
  if shiftDigit >= 0: a.shift(shiftDigit); return
  if Plain.hasKey(name):
    a.need(0)
    a.code.add Plain[name]
    return
  if Unary.hasKey(name): a.oneOperand(0xF6, Unary[name]); return
  if Sse.hasKey(name):
    a.need(2)
    let (prefix, opcode) = Sse[name]
    a.sse(prefix, opcode, a.xmm(0), a.xmmOrMem(1))
    return
  if SseImm.hasKey(name):
    a.need(3)
    let (prefix, opcode) = SseImm[name]
    let last = a.byteAt(2)
    a.sse(prefix, opcode, a.xmm(0), a.xmmOrMem(1))
    a.put last
    return
  if SseMoves.hasKey(name): a.sseMove(SseMoves[name]); return
  if SseShifts.hasKey(name): a.sseShift(SseShifts[name]); return
  case name
  of "mov": a.move
  of "test": a.test
  of "inc": a.oneOperand(0xFE, 0)
  of "dec": a.oneOperand(0xFE, 1)
  of "sal": a.shift(4)
  of "imul": a.multiply
  of "lea":
    a.need(2)
    let d = a.ops[0]
    if d.kind != okReg or d.size == 1 or a.ops[1].kind != okMem or
        a.ops[1].size != 0:
      a.badOperands
    a.instruction(0, d.size, [0x8D], d.num, a.ops[1])
  of "movzx": a.extend(0xB6)
  of "movsx": a.extend(0xBE)
  of "movsxd":
    a.need(2)
    let (d, n) = (a.ops[0], a.ops[1])
    if d.kind != okReg or d.size != 8 or n.kind notin {okReg, okMem} or
        n.size notin (if n.kind == okMem: @[0, 4] else: @[4]):
      a.badOperands
    a.instruction(0, 8, [0x63], d.num, n)
  of "xchg": a.exchange
  of "bswap":
    a.need(1)
    let o = a.ops[0]
    if o.kind != okReg or o.size < 4: a.badOperands
    let rex = (if o.size == 8: 0x48 else: 0) or (if o.num >= 8: 0x41 else: 0)
    if rex != 0: a.put rex
    a.put 0x0F, 0xC8 or (o.num and 7)
  of "bsf": a.regFromAny([0x0F, 0xBC])
  of "bsr": a.regFromAny([0x0F, 0xBD])
  of "push": a.stack(0x50)
  of "pop": a.stack(0x58)
  of "jmp": a.jumpOrCall(0xE9, 4)
  of "call": a.jumpOrCall(0xE8, 2)
  of "movhlps", "movlhps":
    a.need(2)
    discard a.xmm(1)
    a.sse(0, if name == "movhlps": 0x12 else: 0x16, a.xmm(0), a.ops[1])
  of "movd": a.moveBits(4)
  of "movq": a.moveBits(8)
  of "movmskps": a.mask(0, 0x50)
  of "movmskpd": a.mask(0x66, 0x50)
  of "pmovmskb": a.mask(0x66, 0xD7)
  of "cvtsi2ss": a.fromInteger(0xF3)
  of "cvtsi2sd": a.fromInteger(0xF2)
  of "cvttss2si": a.toInteger(0xF3, 0x2C)
  of "cvttsd2si": a.toInteger(0xF2, 0x2C)
  of "cvtss2si": a.toInteger(0xF3, 0x2D)
  of "cvtsd2si": a.toInteger(0xF2, 0x2D)
  of "pextrw":
    a.need(3)
    if a.ops[0].kind != okReg or a.ops[0].size != 4: a.badOperands
    discard a.xmm(1)
    let lane = a.byteAt(2)
    a.sse(0x66, 0xC5, a.ops[0].num, a.ops[1])
    a.put lane
  of "pinsrw":
    a.need(3)
    let n = a.ops[1]
    if n.kind notin {okReg, okMem} or (n.kind == okReg and n.size != 4) or
        (n.kind == okMem and n.size notin [0, 2]):
      a.badOperands
    let lane = a.byteAt(2)
    a.sse(0x66, 0xC4, a.xmm(0), n)
    a.put lane
  else:
    if name.len > 1 and name[0] == 'j' and Conditions.hasKey(name[1 .. ^1]):
      a.jump([0x0F, 0x80 + Conditions[name[1 .. ^1]]])
    elif name.startsWith("set") and Conditions.hasKey(name[3 .. ^1]):
      a.need(1)
      let o = a.ops[0]
      if o.kind notin {okReg, okMem} or o.size notin
          (if o.kind == okMem: @[0, 1] else: @[1]):
        a.bad(name & " writes a byte, such as al")
      a.instruction(0, 1, [0x0F, 0x90 + Conditions[name[3 .. ^1]]], 0, o)
    elif name.startsWith("cmov") and Conditions.hasKey(name[4 .. ^1]):
      a.regFromAny([0x0F, 0x40 + Conditions[name[4 .. ^1]]])
    else: a.bad("x86_64 has no instruction asm knows as " & name)

proc argumentRegisters*(params: openArray[AsmParam]): Table[string, string] =
  var ints, floats = 0
  for param in params:
    if param.typ.kind.isFloat:
      result[param.name] = "xmm" & $floats
      inc floats
    else:
      result[param.name] = IntArguments[ints]
      inc ints

proc assemble*(forms: openArray[Value], params: openArray[AsmParam]): seq[uint8] =
  var a = Asm(regs: argumentRegisters(params), form: NIL)
  var last = ""
  for form in forms:
    a.form = form
    a.name = form.opName
    case a.name
    of "label": a.labels.define(form, a.code.len)
    of "byte", "word", "dword", "qword":
      if form.body.len == 0: a.bad(a.name & " needs a value")
      let bytes = SizeNames[a.name]
      for item in form.body: a.code.put(dataWord(item, bytes, form), bytes)
      last = "data"
    else:
      a.ops.setLen(0)
      for item in form.body: a.ops.add a.operand(item)
      let first = a.fixups.len
      a.encode
      for i in first ..< a.fixups.len: a.fixups[i].stop = a.code.len
      last = a.name
  if last notin ["ret", "jmp", "data"]:
    failAsm("code must end in ret, or a jump; this one runs past its end",
            if forms.len > 0: forms[^1] else: NIL)
  for (at, stop, name, form) in a.fixups:
    a.code.patch32(at, cast[uint32](int32(a.labels.find(name, form) - stop)))
  a.code
