## A just-in-time compiler for Gene functions whose effects can be taken back.
##
## It compiles a function whose whole effect is its result, or that writes to
## Buffers, which a log of the old values undoes: arithmetic,
## comparisons, branches and loops over Int, Float, Bool and nil, and calls to
## other such functions, and reads of Lists, Maps and instances. Anything else stays interpreted, and a compiled
## function gives exactly the interpreter's results and errors, because code
## that meets a case it cannot do exactly gives up and the interpreter runs the
## call again.
##
## `jit/frontend` decides and infers, `jit/regalloc` and a backend,
## `jit/arm64` or `jit/x64`, generate.
## This module ties them together; `vm` decides when to call it.

import ./[gir, types]
import ./jit/[abi, codemem, frontend, ir]
when defined(arm64): import ./jit/arm64
elif defined(amd64): import ./jit/x64
export ir.JitKind, frontend.JitRef, frontend.JitRefKind, frontend.JitDep,
  frontend.JitResolver, frontend.JitStart, frontend.JitRange,
  frontend.JitCallback, frontend.CallbackScopeBase,
  frontend.JitBuiltinCheck, frontend.JitMessages, frontend.JitVariable, frontend.JitFits, frontend.JitNames, frontend.JitMade, frontend.ForeignScope, frontend.constructible, frontend.kindOf, frontend.mathFnOf, frontend.wantsEagerCompile, frontend.protoCanExposeScope,
  abi.JitContext, abi.JitWrite, abi.JitLogFull, ir.heapKinds, ir.bufferKinds, ir.addressKinds, ir.newKinds, ir.JitResultWords

when defined(geneJitStats): export codemem.liveCodeBlocks

const jitSupported* =
  (defined(arm64) or defined(amd64)) and codeMemorySupported and not defined(geneNoJit)
  ## Whether this build has a backend for its machine.

type
  JitCaptureGuard* = object
    ## An immutable scalar captured by a specialized callback closure.
    depth*, slot*: int
    bits*: uint64

  JitCallbackGuard* = object
    ## Guard for a parameter or local specialized to a concrete callback proto.
    slot*: int
    protoId*: uint64
    captures*: seq[JitCaptureGuard]

  JitCode* = ref object of JitSlot
    ## One compiled function, for one combination of parameter kinds.
    entry*: JitEntry
    memory: CodeBlock
    params*: seq[JitKind]    ## of a loop entry: every local, by slot
    start*: int              ## the loop header it enters at, or 0
    resumeIp*: int           ## >= 0 for a loop-exit region; -1 returns from frame
    ranges*: seq[JitRange]   ## the ranges it takes over there
    variables*: seq[JitVariable]  ## of a region: its words from
                                  ## `JitResultWords` on
    ret*: JitKind
    deps*: seq[JitGuard]
    callbacks*: seq[JitCallbackGuard]
    reads*: bool             ## compiled for the values some object held
    checksArgs*: bool        ## see `JitUnit`
    keys: seq[Value]         ## see `JitUnit`
    made*: seq[JitMade]      ## see `JitUnit`
    foreign*: seq[pointer]   ## root scopes of other modules it calls into, by
                             ## `ForeignScope`; good for its epoch
    cbRoots*: seq[pointer]   ## module roots for specialized callbacks
    sends*: bool
    writes*: bool            ## needs a log of what it writes
    logRoom*: int            ## entries the last run that ran out needed
    epoch*: uint64           ## when it sends: the dispatch epoch it is good for
    credit*: int             ## bails left before the code is dropped
    misses*: int             ## entries refused in a row, by kind or by guard

  JitGuard* = object
    ## An outer slot the code was compiled against. For a builtin `depth` leads
    ## to the module that uses it.
    depth*, slot*: int
    isFunction*: bool
    chunk*: Chunk            ## set for a builtin: a chunk of its own with just
                             ## the instruction that uses it, at `slot`
    name*: string            ## that operator, or empty for `$range`
    up*: int                 ## where a function's defining scope is
    bits*: uint64            ## the scalar, or the function's `jitId`

  JitOutcome* = object
    code*: JitCode
    why*: string             ## the reason, when `code` is nil
    loc*: SourceLoc          ## what the reason is about, when known
    permanent*: bool
    bytes*, functions*: int

const
  JitCredit* = 8
  JitReadCredit* = 2
    ## For code that also bails when an object holds something new. It is then
    ## compiled again, so there is less to gain from trying it on.

when jitSupported:
  proc lone(chunk: Chunk, site: int): Chunk =
    ## A chunk with only the instruction at `site`, for a guard to look its
    ## builtin up through and to cache the answer in. A guard that held `chunk`
    ## itself would keep it alive for good: the chunk, or a function in it,
    ## holds the code that holds the guard.
    var inst = chunk.instructions[site]
    result = Chunk()
    if inst.op == opLoadStdlibPath:
      result.constants = @[chunk.constants[inst.intArg]]
      inst.intArg = 0
      inst.depth = 0                       # where its cache entries start
    result.instructions = @[inst]

  proc assemble(unit: JitUnit, code: JitCode): JitOutcome =
    let bytes = generate(unit.functions)
    if bytes.len == 0:
      return JitOutcome(why: "too large", permanent: true)
    code.memory = newCodeBlock(bytes)
    if code.memory.base == nil:
      return JitOutcome(why: "no executable memory", permanent: true)
    code.entry = cast[JitEntry](code.memory.base)
    code.ret = unit.functions[0].ret
    code.variables = unit.variables
    code.reads = unit.reads
    code.checksArgs = unit.checksArgs
    code.sends = unit.sends
    code.writes = unit.writes
    code.keys = unit.keys
    code.made = unit.made
    code.credit = if unit.reads: JitReadCredit else: JitCredit
    for dep in unit.deps:
      if dep.chunk != nil:
        code.deps.add JitGuard(chunk: lone(dep.chunk, dep.slot), depth: dep.depth,
                                name: dep.name)
        continue
      if dep.depth >= CallbackScopeBase:
        # Guarded via `code.callbacks` against the live callback argument.
        continue
      code.deps.add JitGuard(depth: dep.depth, slot: dep.slot,
        isFunction: dep.refers.kind == jrkFunction, up: dep.refers.up,
        bits: (if dep.refers.kind == jrkFunction: dep.refers.proto.ensureJitId
               else: dep.refers.value.bits))
    JitOutcome(code: code, bytes: bytes.len, functions: unit.functions.len)

template attempt(body: untyped): JitOutcome =
  when jitSupported:
    try: body
    except JitReject as error:
      JitOutcome(why: error.msg, permanent: error.permanent, loc: error.loc)
  else:
    JitOutcome(why: "no backend for this machine", permanent: true)

proc compileJit*(proto: FunctionProto, params: seq[JitKind],
                 resolve: JitResolver, isBuiltin: JitBuiltinCheck,
                 messages: JitMessages, fits: JitFits, names: JitNames, start = JitStart(),
                 samples: seq[uint64] = @[],
                 callbacks: seq[JitCallback] = @[]): JitOutcome =
  attempt:
    assemble(buildUnit(proto, params, resolve, isBuiltin, messages, fits, names,
                       start, samples, callbacks),
             JitCode(params: (if start.slots.len > 0: start.slots else: params),
                     start: start.ip, resumeIp: -1, ranges: start.ranges))

proc compileJitRegion*(chunk: Chunk, first, stop: int, owner: FunctionProto,
                       whole: bool, resolve: JitResolver,
                       isBuiltin: JitBuiltinCheck,
                       messages: JitMessages, fits: JitFits,
                       names: JitNames, loopExit = false): JitOutcome =
  ## The instructions `first ..< stop` of `chunk`, a `$jit` body, a loop-exit
  ## region, or, when `whole`, all of `owner`'s.
  attempt:
    assemble(buildRegion(chunk, first, stop, owner, whole, resolve, isBuiltin,
                         messages, fits, names, loopExit = loopExit),
             JitCode(start: (if loopExit: first else: 0),
                     resumeIp: (if loopExit: stop else: -1)))
