## The JIT's intermediate representation: three-address code over typed
## virtual registers, with no knowledge of Gene bytecode or of a CPU.
##
## `frontend` builds it from bytecode, `regalloc` places the registers, and a
## backend (`arm64`) turns it into machine code. A new CPU needs a new backend
## and nothing else.
##
## Every function here is free of side effects. An instruction that cannot give
## the exact Gene result (an Int past 64 bits, a zero divisor, a stack that has
## grown too deep) *bails*: the whole activation, callers included, is dropped
## and the interpreter runs the outermost call again from its arguments.

import std/strutils

type
  JitKind* = enum
    ## What is known about a value. `jkNone` is "nothing yet" and `jkMixed`
    ## "more than one kind": the bottom and top of the inference lattice.
    ## `jkFunc`, `jkRangeFn` and `jkRange` are only ever operands of a call or
    ## a loop, never results.
    jkNone, jkInt, jkFloat, jkBool, jkNil, jkFunc, jkRangeFn, jkRange, jkMixed

  RegClass* = enum
    rcInt      ## Int, Bool (0 or 1) and nil (0)
    rcFloat

  VReg* = int32

  OpndKind* = enum
    okNone, okReg, okImm

  Opnd* = object
    kind*: OpndKind
    reg*: VReg
    imm*: int64

  Cond* = enum
    cEq, cNe, cLt, cGt, cLe, cGe

  IrOp* = enum
    irLabel        ## `target` is the label's number
    irMov          ## dst = a (either class; an immediate is an Int)
    irFConst       ## dst = the float64 whose bits are a.imm
    irInput        ## dst = word a.imm of the entry's arguments, of dst's class
    irOutput       ## word b.imm of the entry's arguments = a
    irIntToFloat
    irAdd, irSub, irMul      ## bail when the result leaves int64
    irDiv, irRem             ## truncating; bail on a zero divisor
    irFAdd, irFSub, irFMul
    irFDiv                   ## bails on a zero divisor
    irCmp, irFCmp            ## dst = a <cond> b, as 0 or 1
    irJmp
    irBrTrue, irBrFalse      ## on a
    irBrCmp, irBrFCmp        ## to `target` when a <cond> b holds
    irBrNotCmp, irBrNotFCmp  ## to `target` when it does not (NaN: does not)
    irCall                   ## dst = functions[callee](args)
    irTailCall
    irRet

  IrInst* = object
    op*: IrOp
    cond*: Cond
    dst*: VReg         ## -1 when there is none
    a*, b*: Opnd
    target*: int32
    callee*: int32
    args*: seq[Opnd]

  IrFunction* = object
    name*: string
    code*: seq[IrInst]
    classes*: seq[RegClass]    ## by VReg
    params*: seq[VReg]
    ret*: JitKind
    labels*: int

const
  irDefs* = {irMov, irFConst, irInput, irIntToFloat, irAdd, irSub, irMul, irDiv, irRem,
    irFAdd, irFSub, irFMul, irFDiv, irCmp, irFCmp, irCall}
  irBranches* = {irJmp, irBrTrue, irBrFalse, irBrCmp, irBrFCmp, irBrNotCmp,
    irBrNotFCmp}
  irEnds* = {irJmp, irRet, irTailCall}
    ## Control never continues at the next instruction.

proc classOf*(kind: JitKind): RegClass {.inline.} =
  if kind == jkFloat: rcFloat else: rcInt

proc reg*(r: VReg): Opnd {.inline.} = Opnd(kind: okReg, reg: r)
proc imm*(v: int64): Opnd {.inline.} = Opnd(kind: okImm, imm: v)

iterator uses*(inst: IrInst): VReg =
  if inst.a.kind == okReg: yield inst.a.reg
  if inst.b.kind == okReg: yield inst.b.reg
  for arg in inst.args:
    if arg.kind == okReg: yield arg.reg

proc `$`*(o: Opnd): string =
  case o.kind
  of okNone: "_"
  of okReg: "v" & $o.reg
  of okImm: $o.imm

proc `$`*(inst: IrInst): string =
  if inst.op == irLabel:
    return "L" & $inst.target & ":"
  result = "  "
  if inst.op in irDefs: result.add "v" & $inst.dst & " = "
  result.add ($inst.op)[2 .. ^1].toLowerAscii
  if inst.op in {irCmp, irFCmp, irBrCmp, irBrFCmp, irBrNotCmp, irBrNotFCmp}:
    result.add "." & ($inst.cond)[1 .. ^1].toLowerAscii
  if inst.op in {irCall, irTailCall}:
    result.add " f" & $inst.callee
    for arg in inst.args: result.add " " & $arg
  if inst.a.kind != okNone: result.add " " & $inst.a
  if inst.b.kind != okNone: result.add " " & $inst.b
  if inst.op in irBranches: result.add " -> L" & $inst.target

proc `$`*(fn: IrFunction): string =
  result = fn.name & "(" & fn.params.join(" ") & ") : " &
    ($fn.ret)[2 .. ^1] & "\n"
  for inst in fn.code: result.add $inst & "\n"
