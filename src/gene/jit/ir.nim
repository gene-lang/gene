## The JIT's intermediate representation: three-address code over typed
## virtual registers, with no knowledge of Gene bytecode or of a CPU.
##
## `frontend` builds it from bytecode, `regalloc` places the registers, and a
## backend (`arm64`, `x64`) turns it into machine code. A new CPU needs a new backend
## and nothing else.
##
## Every function here is free of side effects. An instruction that cannot give
## the exact Gene result (an Int past 64 bits, a zero divisor, a stack that has
## grown too deep) *bails*: the whole activation, callers included, is dropped
## and the interpreter runs the outermost call again from its arguments.

import std/strutils
import ../types

let layout* = heapLayout()
  ## Measured once, at startup.

type
  JitKind* = enum
    ## What is known about a value. `jkNone` is "nothing yet" and `jkMixed`
    ## "more than one kind": the bottom and top of the inference lattice.
    ## A List, a Map and an instance are held as the bits of their value,
    ## uncounted: nothing changes or frees anything while compiled code runs.
    ## A Str and a packed Buffer are held the same way. There is a kind for each
    ## way a Buffer packs its items, in the order of `BufferStorageKind`, so
    ## that reading one checks nothing about its type.
    ## `jkNodeOrNil` is an instance or nil, whose bits are 0. `jkNew` is an
    ## instance held as its fields, each in a register of its own: one that
    ## compiled code makes, or a copy of one it was given. `jkNewOrNil` has one
    ## more register ahead of them, 0 for nil.
    ## The kinds from `jkFunc` on are only ever operands of a call, a read or a
    ## loop, never results.
    jkNone, jkInt, jkFloat, jkBool, jkNil, jkSym, jkChar,
    jkList, jkMap, jkNode, jkNodeOrNil, jkStr,
    jkBufI8, jkBufU8, jkBufI16, jkBufU16, jkBufI32, jkBufU32, jkBufI64, jkBufU64,
    jkBufF32, jkBufF64,
    jkNew, jkNewOrNil,
    jkFunc, jkType, jkRangeFn, jkSizeFn, jkGetFn, jkLenFn, jkStrLenFn, jkMapLenFn,
    jkEmptyFn, jkPresentFn, jkAbsentFn, jkAssertFn,
    jkSqrtFn, jkFloorFn, jkCeilFn, jkTruncFn, jkAbsFn, jkSignFn,
    jkMinFn, jkMaxFn, jkClampFn, jkToIntFn, jkToFloatFn,
    jkBitAndFn, jkBitOrFn, jkBitXorFn, jkBitNotFn,
    jkBitShlFn, jkBitShrFn, jkBitSarFn, jkBitRotlFn, jkBitRotrFn,
    jkBitPopcountFn, jkBitClzFn, jkBitCtzFn,
    jkBitTestFn, jkBitSetFn, jkBitClearFn,
    jkStrStartsWithFn, jkStrEndsWithFn,
    jkSetFn, jkRange, jkMixed

  RegClass* = enum
    rcInt      ## Int, Bool (0 or 1), nil (0), and heap values and Strs (their bits)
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
    # Reads of heap values. What they give is a value's bits, which an irUnbox
    # turns into the kind the code was compiled for, or bails.
    irSize         ## dst = length of the List a
    irItem         ## dst = item b of the List a; bails out of range
    irField        ## dst = entry `key` of a, a Map or an instance; bails if absent
    irNoField      ## bails if a has an entry `key`
    irBufLen       ## dst = length of the Buffer a
    irStrLen       ## dst = byte length of the Str a
    irMapLen       ## dst = entry count of the Map a
    irBufItem      ## dst = item b of the Buffer a, of the kind `heap`; bails out
                   ## of range, and for a U64 past int64
    irBufSet       ## item b of the Buffer a, of the kind `heap`, = args[0]; bails
                   ## out of range, and for a value the packing does not hold
    irCheckType    ## bails unless a, an instance, is of the type `key`
    irCheckBufElem ## bails unless a, a Buffer, has element type `key`
    irCheckListKind ## bails unless a, a List, has itemsKind == `key`
    irUnboxInt, irUnboxFloat, irUnboxBool
    irUnboxNil     ## only checks a
    irUnboxHeap    ## dst = a, of the kind `heap` (also checks Sym and Char)
    irBail
    irIntToFloat
    irAdd, irSub, irMul      ## bail when the result leaves int64
    irDiv, irRem             ## truncating; bail on a zero divisor
    irBitAnd, irBitOr, irBitXor, irBitNot
    irBitShl, irBitShr, irBitSar  ## bail unless shift count b is in 0..63
    irBitRotl, irBitRotr          ## bail unless rotate count b is in 0..63
    irBitPopcnt, irBitClz, irBitCtz
    irFAdd, irFSub, irFMul
    irFDiv                   ## bails on a zero divisor
    irFSqrt                  ## dst = the root of a; bails below zero
    irFFloor, irFCeil, irFTrunc, irFAbs
    irFloatToInt             ## truncates; bails for a NaN and past int64
    irCmp, irFCmp            ## dst = a <cond> b, as 0 or 1
    irStrCmp                 ## the same for two Strs; `cond` is cEq or cNe
    irStrAffix               ## starts_with? (cEq) or ends_with? (cNe) on two Strs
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
    args*: seq[Opnd]   ## also of an irRet that gives an instance's fields
    outs*: seq[VReg]   ## of an irCall that gives them, in place of dst
    heap*: JitKind     ## of irField's and irNoField's a, and irUnboxHeap's
    key*: uint64
    hint*: int32       ## where `key` was in the value the compiler looked at

  IrFunction* = object
    name*: string
    code*: seq[IrInst]
    classes*: seq[RegClass]    ## by VReg
    params*: seq[VReg]
    ret*: JitKind
    retClasses*: seq[RegClass] ## of an instance's fields, or empty
    labels*: int

const
  irDefs* = {irMov, irFConst, irInput, irIntToFloat, irAdd, irSub, irMul, irDiv, irRem,
    irBitAnd, irBitOr, irBitXor, irBitNot, irBitShl, irBitShr, irBitSar,
    irBitRotl, irBitRotr, irBitPopcnt, irBitClz, irBitCtz,
    irFAdd, irFSub, irFMul, irFDiv, irFSqrt, irFFloor, irFCeil, irFTrunc, irFAbs,
    irFloatToInt, irCmp, irFCmp, irStrCmp, irStrAffix, irBufLen, irStrLen, irMapLen, irBufItem,
    irCall, irSize, irItem, irField, irUnboxInt, irUnboxFloat, irUnboxBool, irUnboxHeap}
  irBranches* = {irJmp, irBrTrue, irBrFalse, irBrCmp, irBrFCmp, irBrNotCmp,
    irBrNotFCmp}
  heapKinds* = {jkList, jkMap, jkNode}
    ## Kinds that say too little by themselves: what is in them is learned from
    ## a sample.
  bufferKinds* = {jkBufI8 .. jkBufF64}
  addressKinds* = heapKinds + bufferKinds + {jkStr, jkNodeOrNil}
  newKinds* = {jkNew, jkNewOrNil}
  instanceKinds* = {jkNode, jkNodeOrNil} + newKinds
  MaxIntResults* = 5         ## what a result may take: an x86-64 passes them so
  MaxFloatResults* = 6
  JitResultWords* = MaxIntResults + MaxFloatResults
    ## The entry writes a result over the first words, one for each field of an
    ## instance. A region's variables start after them, on the way in and out.
  MaxClassArgs* = 8          ## and a call's arguments
    ## Kinds held as the bits of a value someone else owns.
  irEnds* = {irJmp, irRet, irTailCall, irBail}
    ## Control never continues at the next instruction.

proc classOf*(kind: JitKind): RegClass {.inline.} =
  if kind == jkFloat: rcFloat else: rcInt

proc reg*(r: VReg): Opnd {.inline.} = Opnd(kind: okReg, reg: r)
proc imm*(v: int64): Opnd {.inline.} = Opnd(kind: okImm, imm: v)

const F32Largest* = 3.40282346638528859811704183484516925e+38

proc itemKind*(buffer: JitKind): JitKind {.inline.} =
  if buffer in {jkBufF32, jkBufF64}: jkFloat else: jkInt

proc storageOf*(buffer: JitKind): BufferStorageKind {.inline.} =
  BufferStorageKind(ord(buffer) - ord(jkBufI8) + ord(bskI8))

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
  if inst.op in {irCmp, irFCmp, irStrCmp, irBrCmp, irBrFCmp, irBrNotCmp, irBrNotFCmp}:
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
