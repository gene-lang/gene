## `asm` functions: machine code written as Gene data, one section per CPU.
##
## The compiler parses the form and assembles every section, so a mistake in
## one is reported whichever machine compiles it. `ffi/machine_code` makes the
## bytes for this machine callable, and `callMachineCode` calls them.

import std/tables
import ./types
import ./assembler/common
from ./assembler/arm64 import nil
from ./assembler/x64 import nil
import ./jit/codemem

export common.MaxAsmInts, common.MaxAsmFloats, common.AsmError, common.AsmKind, common.AsmType, common.AsmParam,
  common.parseAsmType, common.failAsm, common.isFloat, common.`$`

const
  AsmCpus* = ["arm64", "x86_64"]
  asmHostCpu* =
    when not codeMemorySupported: ""
    elif defined(arm64): "arm64"
    elif defined(amd64): "x86_64"
    else: ""
    ## The section this build runs, or nothing when it can run none.

proc parseAsmParams*(params: Value): seq[AsmParam] =
  let items = params.listItems
  var i = 0
  var ints, floats = 0
  while i < items.len:
    if items[i].kind != vkSymbol or items[i].symVal.len == 0:
      failAsm("asm parameter must be a name", items[i])
    let name = items[i].symVal
    if i + 2 >= items.len or items[i + 1].kind != vkSymbol or
        items[i + 1].symVal != ":":
      failAsm("asm parameter '" & name & "' needs a type, as in [" & name & " : I64]")
    if arm64.isRegisterName(name) or x64.isRegisterName(name):
      failAsm("asm parameter '" & name & "' has the name of a register")
    for earlier in result:
      if earlier.name == name: failAsm("asm repeats parameter '" & name & "'")
    let typ = parseAsmType(items[i + 2], "asm parameter '" & name & "'")
    if typ.kind.isFloat: inc floats else: inc ints
    result.add AsmParam(name: name, typ: typ)
    i += 3
  if ints > MaxAsmInts or floats > MaxAsmFloats:
    failAsm("asm takes at most " & $MaxAsmInts & " integers and buffers and " &
      $MaxAsmFloats & " floats, all passed in registers")

proc assembleFor*(cpu: string, code: Value, params: openArray[AsmParam]): seq[uint8] =
  if code.kind != vkList:
    failAsm("asm ^" & cpu & " must be a list of instructions")
  if cpu == "arm64": arm64.assemble(code.listItems, params)
  else: x64.assemble(code.listItems, params)

# --- Calling -----------------------------------------------------------------

type
  MachineCode* = ref object of MachineCodeSlot
    memory: CodeBlock
    params*: seq[AsmParam]
    ret*: AsmType

  # Every register argument, always. Both conventions count integers and
  # floats apart, and a function does not look at registers it was not promised,
  # so one shape calls every signature. A float32 travels in the low half of
  # its register, where a double's bits are.
  IntCall = proc (a, b, c, d, e, f: uint64,
                  s, t, u, v, w, x, y, z: float64): uint64 {.cdecl, gcsafe, raises: [].}
  FloatCall = proc (a, b, c, d, e, f: uint64,
                    s, t, u, v, w, x, y, z: float64): float64 {.cdecl, gcsafe, raises: [].}

proc newMachineCode*(code: string, params: seq[AsmParam], ret: AsmType): MachineCode =
  ## nil when the system gives no executable memory.
  let memory = newCodeBlock(code.toOpenArrayByte(0, code.high))
  if memory.base == nil: return nil
  MachineCode(memory: memory, params: params, ret: ret)

proc invoke*(code: MachineCode, ints: array[MaxAsmInts, uint64],
             floats: array[MaxAsmFloats, float64]): uint64 =
  ## The result's bits.
  template run(kind: typedesc): untyped =
    cast[kind](code.memory.base)(ints[0], ints[1], ints[2], ints[3], ints[4],
      ints[5], floats[0], floats[1], floats[2], floats[3], floats[4],
      floats[5], floats[6], floats[7])
  if code.ret.kind.isFloat: cast[uint64](run(FloatCall)) else: run(IntCall)
