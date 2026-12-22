## A just-in-time compiler for scalar Gene functions.
##
## It compiles a function whose whole effect is its result: arithmetic,
## comparisons, branches and loops over Int, Float, Bool and nil, and calls to
## other such functions. Anything else stays interpreted, and a compiled
## function gives exactly the interpreter's results and errors, because code
## that meets a case it cannot do exactly gives up and the interpreter runs the
## call again.
##
## `jit/frontend` decides and infers, `jit/regalloc` and `jit/arm64` generate.
## This module ties them together; `vm` decides when to call it.

import ./[gir, types]
import ./jit/[arm64, codemem, frontend, ir]
export ir.JitKind, frontend.JitRef, frontend.JitRefKind, frontend.JitDep,
  frontend.JitResolver, frontend.JitStart, frontend.JitRange,
  frontend.JitRangeCheck, frontend.kindOf, frontend.wantsEagerCompile,
  arm64.JitContext

const jitSupported* =
  defined(arm64) and codeMemorySupported and not defined(geneNoJit)
  ## Whether this build has a backend for its machine.

type
  JitCode* = ref object of JitSlot
    ## One compiled function, for one combination of parameter kinds.
    entry*: JitEntry
    memory: CodeBlock
    params*: seq[JitKind]    ## of a loop entry: every local, by slot
    start*: int              ## the loop header it enters at, or 0
    ranges*: seq[JitRange]   ## the ranges it takes over there
    ret*: JitKind
    deps*: seq[JitGuard]
    credit*: int             ## bails left before the code is dropped
    misses*: int             ## entries refused in a row, by kind or by guard

  JitGuard* = object
    ## An outer slot the code was compiled against.
    depth*, slot*: int
    isFunction*: bool
    chunk*: Chunk            ## set for `$range`, loaded at instruction `slot`
    bits*: uint64            ## the scalar, or the function's `jitId`

  JitOutcome* = object
    code*: JitCode
    why*: string             ## the reason, when `code` is nil
    permanent*: bool
    bytes*, functions*: int

const JitCredit* = 8

proc compileJit*(proto: FunctionProto, params: seq[JitKind],
                 resolve: JitResolver, isRange: JitRangeCheck,
                 start = JitStart()): JitOutcome =
  when jitSupported:
    try:
      let unit = buildUnit(proto, params, resolve, isRange, start)
      let words = generate(unit.functions)
      if words.len == 0:
        return JitOutcome(why: "too large", permanent: true)
      let code = JitCode(params: (if start.slots.len > 0: start.slots else: params),
                         start: start.ip, ranges: start.ranges, ret: unit.functions[0].ret,
                         memory: newCodeBlock(words), credit: JitCredit)
      if code.memory.base == nil:
        return JitOutcome(why: "no executable memory", permanent: true)
      code.entry = cast[JitEntry](code.memory.base)
      for dep in unit.deps:
        if dep.chunk != nil:
          code.deps.add JitGuard(chunk: dep.chunk, slot: dep.slot)
          continue
        code.deps.add JitGuard(depth: dep.depth, slot: dep.slot,
          isFunction: dep.refers.kind == jrkFunction,
          bits: (if dep.refers.kind == jrkFunction: dep.refers.proto.ensureJitId
                 else: dep.refers.value.bits))
      JitOutcome(code: code, bytes: words.len * 4, functions: unit.functions.len)
    except JitReject as error:
      JitOutcome(why: error.msg, permanent: error.permanent)
  else:
    JitOutcome(why: "no backend for this machine", permanent: true)
