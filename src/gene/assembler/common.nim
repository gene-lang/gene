## What the assemblers share: the signature of an `asm` function, the registers
## its parameters live in, labels, and errors that name the instruction.

import std/[parseutils, strutils, tables]
import ../types
import ../printer

type
  AsmError* = object of CatchableError
    form*: Value               ## the instruction it is about, or nil

  AsmKind* = enum
    akI8 = "I8", akI16 = "I16", akI32 = "I32", akI64 = "I64",
    akU8 = "U8", akU16 = "U16", akU32 = "U32", akU64 = "U64",
    akBool = "Bool", akF32 = "F32", akF64 = "F64",
    akNil = "Nil",             ## only as a result
    akBuffer = "Buffer"        ## only as a parameter

  AsmType* = object
    kind*: AsmKind
    elem*: AsmKind             ## of a Buffer

  AsmParam* = object
    name*: string
    typ*: AsmType

const
  MaxAsmInts* = 6
    ## Register arguments every supported convention has: x86-64 System V
    ## passes six integers, 64-bit Arm eight.
  MaxAsmFloats* = 8

proc failAsm*(message: string, form = NIL) {.noreturn.} =
  var error = newException(AsmError, message)
  error.form = form
  raise error

proc isFloat*(kind: AsmKind): bool = kind in {akF32, akF64}

proc `$`*(typ: AsmType): string =
  if typ.kind == akBuffer: "(Buffer " & $typ.elem & ")" else: $typ.kind

proc parseAsmType*(expr: Value, where: string, isResult = false): AsmType =
  if expr.kind == vkSymbol:
    let name = expr.symVal
    case name
    of "Int":
      failAsm(where & " cannot be Int, which has no size limit; use I64")
    of "Float":
      failAsm(where & " cannot be Float; use F64")
    of "Nil":
      if isResult: return AsmType(kind: akNil)
    else:
      for kind in akI8 .. akF64:
        if $kind == name: return AsmType(kind: kind)
  elif expr.kind == vkNode and not isResult and expr.head.kind == vkSymbol and
      expr.head.symVal == "Buffer" and expr.props.len == 0 and
      expr.body.len == 1 and expr.body[0].kind == vkSymbol:
    for kind in akI8 .. akF64:
      if kind != akBool and $kind == expr.body[0].symVal:
        return AsmType(kind: akBuffer, elem: kind)
  failAsm(where & " has a type asm does not take: " & expr.print() &
    "; use a sized type such as I64 or F32, Bool, " &
    (if isResult: "or Nil" else: "or a Buffer of one, such as (Buffer F32)"))

# --- Labels ------------------------------------------------------------------

type
  Labels* = object
    at*: Table[string, int]                  ## label -> byte offset
    uses*: seq[tuple[name: string, form: Value]]

proc define*(labels: var Labels, form: Value, offset: int) =
  if form.props.len != 0 or form.body.len != 1 or
      form.body[0].kind != vkSymbol:
    failAsm("label takes one name", form)
  let name = form.body[0].symVal
  if labels.at.hasKey(name): failAsm("label is defined twice: " & name, form)
  labels.at[name] = offset

proc find*(labels: Labels, name: string, form: Value): int =
  if not labels.at.hasKey(name): failAsm("label is not defined: " & name, form)
  labels.at[name]

# --- Forms -------------------------------------------------------------------

proc opName*(form: Value): string =
  ## The instruction's name, after checking that `form` is one.
  if form.kind != vkNode or form.head.kind != vkSymbol:
    failAsm("an instruction is written (name operand ...), got " &
      form.print(), form)
  if form.props.len != 0:
    failAsm("an instruction takes no named operands", form)
  form.head.symVal

proc intOf*(value: Value, form: Value, unsigned: var bool): int64 =
  ## An integer literal of up to 64 bits. One past int64 keeps its bits and
  ## sets `unsigned`: it is a value only a 64-bit operand can hold.
  unsigned = false
  if value.kind != vkInt: failAsm("expected an integer, got " & value.print(), form)
  if value.tryIntVal(result): return
  let text = value.print()
  var bits: BiggestUInt
  try:
    if text[0] != '-' and parseBiggestUInt(text, bits) == text.len:
      unsigned = true
      return cast[int64](bits)
  except ValueError: discard
  failAsm("integer does not fit 64 bits: " & text, form)

proc intOf*(value: Value, form: Value): int64 =
  var unsigned: bool
  result = intOf(value, form, unsigned)
  if unsigned: failAsm("integer is out of range: " & value.print(), form)

proc dataWord*(value: Value, bytes: int, form: Value): uint64 =
  ## A literal of `bytes` bytes, signed or unsigned.
  var unsigned: bool
  let number = intOf(value, form, unsigned)
  if bytes < 8:
    let bits = bytes * 8
    if unsigned or number < -(1'i64 shl (bits - 1)) or number >= (1'i64 shl bits):
      failAsm("value does not fit " & $bytes & " byte(s): " & value.print(), form)
  cast[uint64](number)

proc put*(code: var seq[uint8], value: uint64, bytes: int) =
  for i in 0 ..< bytes: code.add uint8((value shr (8 * i)) and 0xFF)

proc patch32*(code: var seq[uint8], at: int, value: uint32) =
  for i in 0 .. 3: code[at + i] = uint8((value shr (8 * i)) and 0xFF)

proc word32*(code: seq[uint8], at: int): uint32 =
  for i in 0 .. 3: result = result or uint32(code[at + i]) shl (8 * i)

proc suffixNumber*(name: string, start: int, limit: int): int =
  ## The register number that ends `name`, or -1.
  if start >= name.len or name.len - start > 2: return -1
  for i in start ..< name.len:
    if name[i] notin Digits: return -1
  if name.len - start == 2 and name[start] == '0': return -1
  result = parseInt(name[start .. ^1])
  if result >= limit: result = -1
