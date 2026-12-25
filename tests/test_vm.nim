import gene/[compiler, equality, execution_limits, gir, gir_codec, printer,
             reader, types, vm]
import std/[json, os, strutils, tables, unittest]

template ck(src, expected: string) =
  ## Compile and run a program string, then compare its printed result.
  check run(compileSource(src), newGlobalScope()).print() == expected

template runStr(src: string): Value =
  run(compileSource(src), newGlobalScope())

template withoutGeneWorkers(body: untyped) =
  when compileOption("threads") and defined(gcAtomicArc):
    let previousWorkers = getEnv("GENE_WORKERS")
    putEnv("GENE_WORKERS", "0")
    try:
      body
    finally:
      putEnv("GENE_WORKERS", previousWorkers)
  else:
    body

proc collectSpawnFlags(chunk: Chunk, flags: var seq[bool]) =
  if chunk == nil:
    return
  for inst in chunk.instructions:
    if inst.op == opSpawn:
      flags.add inst.flag
  for body in chunk.subchunks:
    collectSpawnFlags(body, flags)
  for loop in chunk.forLoops:
    collectSpawnFlags(loop.body, flags)
  for match in chunk.matches:
    for clause in match.clauses:
      collectSpawnFlags(clause.body, flags)
    collectSpawnFlags(match.elseBody, flags)
  for attempt in chunk.tries:
    collectSpawnFlags(attempt.body, flags)
    for clause in attempt.catches:
      collectSpawnFlags(clause.body, flags)
    collectSpawnFlags(attempt.ensureBody, flags)
  for proto in chunk.functions:
    collectSpawnFlags(proto.chunk, flags)
    for defaultValue in proto.paramDefaults:
      if defaultValue.optional and defaultValue.defaultChunk != nil:
        collectSpawnFlags(defaultValue.defaultChunk, flags)
    for param in proto.namedParams:
      if param.defaultValue.optional and param.defaultValue.defaultChunk != nil:
        collectSpawnFlags(param.defaultValue.defaultChunk, flags)

proc nativeEnvelopeEcho(args: openArray[Value], call: ptr NativeCall): Value {.nimcall.} =
  if call == nil:
    raise newException(GeneError, "native envelope missing")
  var items = @[newStr(call[].calleeName), newInt(args.len),
                newInt(call[].namedNames.len)]
  if call[].namedNames.len > 0:
    items.add newSym(call[].namedNames[0])
    items.add call[].namedValues[0]
  if args.len > 0:
    items.add args[0]
  newList(items)

var retainedIterationScopes: seq[Scope]
var observedIterationScopes: seq[pointer]

proc nativeIdentity(args: openArray[Value]): Value {.nimcall.} =
  if args.len != 1:
    raise newException(GeneError, "identity expects one argument")
  args[0]

proc nativePack(args: openArray[Value]): Value {.nimcall.} =
  newList(@args)

proc nativeReenter(args: openArray[Value]): Value {.nimcall.} =
  if args.len != 2:
    raise newException(GeneError, "reenter expects a function and an argument")
  call(args[0], @[args[1]])

var nativeBridgeTarget: Value
var nativeBridgeScope: Scope

proc nativeBridge(args: openArray[Value]): Value {.nimcall.} =
  # Exercise a plain NativeProc forwarding to an envelope-aware native. It
  # can raise either a timer suspension or a bytecode-frame request.
  call(nativeBridgeTarget, @args, @[], @[], nativeBridgeScope)

proc nativeParameterX(args: openArray[Value], call: ptr NativeCall): Value {.nimcall.} =
  if call == nil or call.dispatchScope == nil:
    raise newException(GeneError, "missing parameter scope")
  if args.len > 0:
    call.dispatchScope.assign("x", args[0])
  call.dispatchScope.lookup("x")

proc testNamespace(name, value: string): Value =
  let space = newScope()
  space.define("value", newStr(value))
  newNamespace(name, space)

proc testStdlibRoot(value: string): Scope =
  result = newScope(newGlobalScope())
  result.moduleRoot = true
  let geneScope = newScope()
  geneScope.define("math", testNamespace("math", value))
  result.define("gene", newNamespace("gene", geneScope))

proc retainIterationScope(args: openArray[Value], call: ptr NativeCall): Value {.nimcall.} =
  retainedIterationScopes.add call[].dispatchScope
  NIL

proc observeIterationScope(args: openArray[Value], call: ptr NativeCall): Value {.nimcall.} =
  # Never retain the Scope: that would disable the optimization being tested.
  observedIterationScopes.add cast[pointer](call[].dispatchScope)
  NIL

proc temporaryNamespace(): Value =
  let scope = newScope()
  scope.define("answer", newStr("a heap-owned answer"))
  newNamespace("temporary", scope)

proc namespaceScopeAfterOwnerRelease(): Value =
  var namespace = temporaryNamespace()
  let retained = namespace.nsScope
  when defined(gcOrc):
    # Fail before releasing the owner if this proc-local became a cursor.
    doAssert not retained.scopeIsUniquelyOwned
  namespace = NIL
  GC_fullCollect()
  retained.lookup("answer")

proc namespaceScopeFromTemporary(): Value =
  let retained = temporaryNamespace().nsScope
  GC_fullCollect()
  retained.lookup("answer")

proc aliasedNamespaceLookup(): Value =
  var container = temporaryNamespace()
  doAssert container.nsScope.lookupOptional("answer", container)
  GC_fullCollect()
  # Reading heap data here detects a prematurely released lookup result.
  doAssert container.strVal == "a heap-owned answer"
  container

proc observeLoopScopeReuse() =
  let scope = newGlobalScope()
  scope.define("observe_iteration", newNativeCallFn("observe_iteration", observeIterationScope))
  let chunk = compileSource("(for item in [1 2 3 4] (observe_iteration))")
  doAssert chunk.forLoops[0].reuseScope
  observedIterationScopes.setLen(0)
  discard run(chunk, scope)
  doAssert observedIterationScopes.len == 4

var pooledMetadataObservations: seq[tuple[address: pointer, inherited, simple: bool]]

proc observePooledMetadata(args: openArray[Value], call: ptr NativeCall): Value {.nimcall.} =
  let scope {.cursor.} = call[].dispatchScope
  let parent {.cursor.} = scope.parent
  pooledMetadataObservations.add (cast[pointer](scope),
    scope.moduleRefs == parent.moduleRefs and
    scope.sandboxGenerationId == parent.sandboxGenerationId and
    scope.application == parent.application and
    scope.moduleBase == parent.moduleBase and
    scope.evalBudget == parent.evalBudget and
    scope.borrowedCallerEnv == parent.borrowedCallerEnv, scope.simpleCallScope)
  NIL

proc checkPooledMetadata(generalCall: bool) =
  # The general pooled path is the one a parameter the body rebinds takes: a
  # typed parameter the body leaves alone now binds through its resolved check
  # plans, which pool a simple entry (as the Int fast binder already did).
  let params = if generalCall: "[x : Int] " else: "[x] "
  let body =
    if generalCall: "(set x (+ x 1)) (observe_metadata) x"
    else: "(observe_metadata) x"
  let chunk = compileSource("(fn inspect " & params & body & ") (inspect 1)")
  doAssert chunk.functions[0].poolCallScope
  doAssert chunk.functions[0].simpleCall == not generalCall
  pooledMetadataObservations.setLen(0)
  for generation in [101'u64, 202'u64, 0'u64]:
    let root = newGlobalScope()
    root.sandboxGenerationId = generation
    root.moduleRefs = if generation == 0: nil else: ModuleRefTable()
    root.define("observe_metadata", newNativeCallFn("observe_metadata", observePooledMetadata))
    discard run(chunk, root)
    # A pooled function acquired an entry before releasing it, so this entry
    # is still owned by the pool. Read it without creating another owner.
    let idle {.cursor.} = cast[Scope](pooledMetadataObservations[^1].address)
    doAssert idle.moduleRefs == nil
    doAssert idle.sandboxGenerationId == 0
  doAssert pooledMetadataObservations.len == 3
  for observation in pooledMetadataObservations:
    doAssert observation.inherited
    doAssert observation.simple == not generalCall
    # No intervening Gene calls: each invocation must take the same pool entry.
    doAssert observation.address == pooledMetadataObservations[0].address

proc nativePendingReference(args: openArray[Value], call: ptr NativeCall): Value {.nimcall.} =
  newPendingModuleRef("pending")

proc checkPooledPendingReference(generalCall: bool) =
  # Seed the pool from a root with no module-reference table.
  let seed = newGlobalScope()
  seed.moduleRefs = nil
  discard run(compileSource("(fn identity [x : Int] x) (identity 0)"), seed)
  let root = newGlobalScope()
  root.moduleRoot = true
  root.define("pending_reference", newNativeCallFn("pending_reference", nativePendingReference))
  let params = if generalCall: "[x : Int] " else: "[x] "
  let body =
    if generalCall: "(set x (+ x 1)) (let pending (pending_reference)) pending"
    else: "(let pending (pending_reference)) pending"
  let chunk = compileSource("(fn " & params & body & ")")
  doAssert chunk.functions[0].poolCallScope
  doAssert chunk.functions[0].simpleCall == not generalCall
  let reader = run(chunk, root)
  root.moduleRefs = ModuleRefTable(pendingStructural: 1)
  root.moduleRefs.entries["pending"] = ModuleRefEntry(
    name: "pending", state: mrsUnresolved, structuralPending: true)
  # A native constructs the internal marker so the caller cannot materialize
  # it first. Loading the local in the pooled function must raise immediately.
  var raised = false
  try:
    discard call(reader, @[newInt(0)])
  except GeneError as error:
    doAssert "module reference is not resolved: pending" in error.msg
    raised = true
  doAssert raised, "a pooled call must not return an unresolved reference marker"

suite "VM — scope ownership and reuse":
  test "optional scope state stays absent on reads and empty writes":
    let parent = newScope()
    let child = newScope(parent)
    check child.vars.len == 0
    check child.impls.len == 0
    child.strictErrorLease = nil
    child.slotTypes = @[]
    child.moduleExecutionPolicy = nil
    check not child.hasScopeExtras

    parent.define("answer", newInt(42))
    check parent.hasScopeExtras
    check child.lookup("answer") == newInt(42)
    check not child.hasScopeExtras
    child.define("answer", newInt(7))
    check child.hasScopeExtras
    check child.lookup("answer") == newInt(7)
    check parent.lookup("answer") == newInt(42)

  test "simple pooled calls inherit new module and generation metadata":
    checkPooledMetadata(false)

  test "general pooled calls inherit new module and generation metadata":
    checkPooledMetadata(true)

  test "simple pooled calls materialize pending references in their own module":
    checkPooledPendingReference(false)

  test "general pooled calls materialize pending references in their own module":
    checkPooledPendingReference(true)

  test "eligible iterations reuse storage only with supported refcounts":
    observeLoopScopeReuse()
    for i in 1 ..< observedIterationScopes.len:
      # The fresh path allocates the next scope while the previous one is
      # still live, so adjacent equal addresses prove actual scope reuse.
      when defined(gcOrc) and not (defined(nimArcDebug) or defined(nimArcIds) or
                                  defined(nimOrcLeakDetector)):
        check observedIterationScopes[i] == observedIterationScopes[i - 1]
      else:
        check observedIterationScopes[i] != observedIterationScopes[i - 1]

  when defined(geneScopeReuseTests):
    proc nativePooledContext(args: openArray[Value]): Value {.nimcall.} =
      newInt(pooledCallScopesHoldingContext())

    proc nativeRetireThenPooled(args: openArray[Value]): Value {.nimcall.} =
      # Any trial deletion starts by dropping what the pool keeps.
      discard retireEvaluationScope(newScope())
      newInt(pooledCallScopesHoldingContext())

    test "pooled call scopes keep a loaded module's context only within a run":
      let root = getTempDir() / "gene-pooled-context"
      createDir(root)
      let path = root / "pooled.gene"
      # Typed locals keep both bodies off the scopeless convention, so their
      # calls take pooled call scopes.
      writeFile(path, "(type Item ^props {^n Int} " &
        "(message direct [] (let k : Int 1) (* self/n k))) " &
        "(fn add1 [x] (let y : Int 1) (+ x y)) (var item (Item ^n 7))")
      let app = newApplication(root)
      let moduleScope = app.loadFileModule(path).moduleRootNamespace.nsScope
      let scope = newGlobalScope(app)
      scope.define("item", moduleScope.lookup("item"))
      scope.define("add1", moduleScope.lookup("add1"))
      scope.define("pooled", newNativeFn("pooled", nativePooledContext))
      scope.define("retire_then_pooled",
                   newNativeFn("retire_then_pooled", nativeRetireThenPooled))
      # Calls of the module's own functions and messages leave their scopes
      # holding its context while the run lasts; a call under a plain run
      # root, which takes the same pooled scope next, leaves it holding none.
      # Trial deletion, and the run's return, drop what is held.
      check run(compileSource(
          "(fn local [x] (let z : Int 2) (+ x z)) " &
          "[(add1 1) (pooled) (item .direct) (pooled) (local 1) (pooled) " &
          " (add1 2) (retire_then_pooled) (add1 3)]"),
        scope).print() == "[2 1 7 1 3 0 3 0 4]"
      check pooledCallScopesHoldingContext() == 0
      # A message's Self type is never seen by the next, unrelated call.
      check run(compileSource(
          "[(item .direct) (try ((fn [] (let s : Self 1) s)) catch Fault $err/.message)]"),
        scope).print() ==
        "[7 \"Self requires a declaring receiver type \u2014 inside a message or ctor body\"]"

    test "a failed runtime refcount layout probe disables iteration reuse":
      withUnsupportedScopeRefcounts:
        let soleOwner = newScope()
        check not soleOwner.scopeIsUniquelyOwned
        observeLoopScopeReuse()
        for i in 1 ..< observedIterationScopes.len:
          check observedIterationScopes[i] != observedIterationScopes[i - 1]

  test "proc locals retain namespace scopes after their owners are released":
    check namespaceScopeAfterOwnerRelease().strVal == "a heap-owned answer"
    check namespaceScopeFromTemporary().strVal == "a heap-owned answer"

  test "namespace lookup preserves an aliased heap-valued output":
    check aliasedNamespaceLookup().strVal == "a heap-owned answer"
    let retained = temporaryNamespace().nsScope
    var missing = newStr("unchanged")
    check not retained.lookupOptional("absent", missing)
    check missing.strVal == "unchanged"

suite "VM — proper tail calls":
  when defined(geneScopeReuseTests):
    test "a failed refcount layout probe keeps the tail capture walk":
      let scope = newScope()
      if scope.scopeIsUniquelyOwned:
        check scope.scopeCanSkipCaptureWalk
      withUnsupportedScopeRefcounts:
        check not scope.scopeCanSkipCaptureWalk

  test "a tail argument can reach its caller through a namespace born weak":
    proc installNamespace(args: openArray[Value], call: ptr NativeCall): Value {.nimcall.} =
      let owner {.cursor.} = call[].dispatchScope
      owner.define("answer", newInt(7))
      owner.define("owned_ns", newScopeOwnedNamespace("tail-test", owner))
      NIL

    let root = newGlobalScope()
    root.define("install_namespace", newNativeCallFn("install_namespace", installNamespace))
    # The local type keeps outer on the non-pooled call path.
    let chunk = compileSource("""
      (fn read [space] (space .lookup "answer"))
      (fn outer []
        (type Marker)
        (install_namespace)
        (read owned_ns))
      (outer)
    """)
    beginTailCallStats()
    let answer = run(chunk, root)
    let stats = finishTailCallStats()
    check answer == newInt(7)
    check stats.fallbackByReason[tfrCapturedScope] >= 1

  test "tail chains whose arguments are maps or lists keep physical frames flat":
    # Both functions run on their defining scope, so each call could keep its
    # argument on the operand stack; a map or list that might hold a scope must
    # not make the transfer give up its frame.
    for source in [
        "(fn a [box] (if (== box/n 0) 0 else (b {^n (- box/n 1)}))) " &
        "(fn b [box] (a box)) (a {^n 10000})",
        "(fn a [xs] (if (== xs/0 0) 0 else (b [(- xs/0 1)]))) " &
        "(fn b [xs] (a xs)) (a [10000])",
        # A frame that owns its scope (a function literal keeps it classic)
        # calling one that does not.
        "(fn a [box] (let hold (fn [] 0)) " &
        "  (if (== box/n 0) 0 else (b {^n (- box/n 1)}))) " &
        "(fn b [box] (a box)) (a {^n 10000})"]:
      beginTailCallStats()
      let value = runStr(source)
      let stats = finishTailCallStats()
      check value == newInt(0)
      check stats.transfers >= 9_000
      check stats.fallbacks == 0
      check stats.maxPhysicalFrames <= 2

  test "mutual and higher-order tail chains keep physical frames flat":
    beginTailCallStats()
    let mutual = runStr(
      "(fn is_even [n] (if (== n 0) true else (is_odd (- n 1)))) " &
      "(fn is_odd [n] (if (== n 0) false else (is_even (- n 1)))) " &
      "(is_even 20000)")
    let mutualStats = finishTailCallStats()
    check mutual == TRUE
    check mutualStats.transfers >= 19_000
    check mutualStats.maxPhysicalFrames <= 2

    beginTailCallStats()
    let higherOrder = runStr(
      "(fn bounce [f n] (if (== n 0) 0 else (f f (- n 1)))) " &
      "(bounce bounce 20000)")
    let higherOrderStats = finishTailCallStats()
    check higherOrder == newInt(0)
    check higherOrderStats.transfers >= 19_000
    check higherOrderStats.maxPhysicalFrames <= 2

    beginTailCallStats()
    let spliceValue = runStr(
      "(fn bounce_splice [f n] " &
      "  (if (== n 0) 0 else (f [f (- n 1)]...))) " &
      "(bounce_splice bounce_splice 10000)")
    let spliceStats = finishTailCallStats()
    check spliceValue == newInt(0)
    check spliceStats.transfers >= 9_000
    check spliceStats.maxPhysicalFrames <= 2

    beginTailCallStats()
    let namedValue = runStr(
      "(fn bounce_named [n ^step] " &
      "  (if (== n 0) 0 " &
      "    else (bounce_named ^step step (- n step)))) " &
      "(bounce_named ^step 1 10000)")
    let namedStats = finishTailCallStats()
    check namedValue == newInt(0)
    check namedStats.transfers >= 9_000
    check namedStats.maxPhysicalFrames <= 2

  test "tail match arms collapse expression frames":
    beginTailCallStats()
    let value = runStr(
      "(fn consume [xs n] " &
      "  (match xs " &
      "    when [] (if (== n 0) 0 else (consume [n] (- n 1))) " &
      "    else (consume [] n))) " &
      "(consume [] 10000)")
    let stats = finishTailCallStats()
    check value == newInt(0)
    check stats.transfers >= 19_000
    check stats.collapsedExpressionFrames >= 19_000
    check stats.maxPhysicalFrames <= 3

    beginTailCallStats()
    let nestedValue = runStr(
      "(fn nested_match [n] " &
      "  (match n " &
      "    when 0 0 " &
      "    else (match n " &
      "      else (nested_match (- n 1))))) " &
      "(nested_match 5000)")
    let nestedStats = finishTailCallStats()
    check nestedValue == newInt(0)
    check nestedStats.transfers >= 4_000
    check nestedStats.collapsedExpressionFrames >= 8_000
    check nestedStats.maxPhysicalFrames <= 4

  test "a return out of a callee's block leaves the caller's loop running":
    # The loop is a frame loop over a stream: its body is not one that inlines.
    for call in ["(leave p != !=)", "(leave 1 2 3)", "(leave_typed 1)"]:
      check runStr(
        "(fn leave [a b c] (if (>= 1 4095) 0 else (var v 0) (return a))) " &
        "(fn leave_typed [a : Int] : Int (if (>= 1 4095) 0 else (var v 0) (return a))) " &
        "(fn count [z p] (var n 0) " &
        "  (for i in ($range 0 4) (let k (fn [] i)) (set n (+ n 1)) " & call & ") n) " &
        "(count 0 1)") == newInt(4)
    let log = runStr(
      "(let log []) " &
      "(fn leave [a b c] (if (>= 1 4095) 0 else (var v) (return))) " &
      "(fn loops [p] (for i in ($range 0 3) (log .push i) (leave p != !=))) " &
      "(loops 0) log")
    check log.print() == "[0 1 2]"

  test "proven exact typed returns remain tail-elidable":
    beginTailCallStats()
    let value = runStr(
      "(fn count_down [n] : F64 " &
      "  (if (== n 0) 0.0 else (count_down (- n 1)))) " &
      "(count_down 10000)")
    let stats = finishTailCallStats()
    check value == newFloat(0.0)
    check stats.transfers >= 9_000
    check stats.maxPhysicalFrames <= 2

    beginTailCallStats()
    let scalars = runStr(
      "(fn bool_down [n] : Bool " &
      "  (if (== n 0) true else (bool_down (- n 1)))) " &
      "(fn str_down [n] : Str " &
      "  (if (== n 0) \"done\" else (str_down (- n 1)))) " &
      "(fn nil_down [n] : Nil " &
      "  (if (== n 0) nil else (nil_down (- n 1)))) " &
      "[(bool_down 2000) (str_down 2000) (nil_down 2000)]")
    let scalarStats = finishTailCallStats()
    check scalars.print() == "[true \"done\" nil]"
    check scalarStats.transfers >= 5_000
    check scalarStats.maxPhysicalFrames <= 2

  test "dynamic return policies fall back without changing semantics":
    beginTailCallStats()
    let value = runStr(
      "(fn typed_bounce [f n] : Str " &
      "  (if (== n 0) \"done\" else (f f (- n 1)))) " &
      "(typed_bounce typed_bounce 100)")
    let stats = finishTailCallStats()
    check value.print() == "\"done\""
    check stats.fallbacks >= 90
    check stats.fallbackByReason[tfrReturnType] >= 90
    check stats.maxPhysicalFrames >= 90

    beginTailCallStats()
    let checked = runStr(
      "(fn checked_count ^errors [] [n] " &
      "  (if (== n 0) 0 else (checked_count (- n 1)))) " &
      "(checked_count 100)")
    let checkedStats = finishTailCallStats()
    check checked == newInt(0)
    check checkedStats.fallbacks >= 90
    check checkedStats.fallbackByReason[tfrCheckedErrors] >= 90
    check checkedStats.maxPhysicalFrames >= 90

    beginTailCallStats()
    let structured = runStr(
      "(fn identity [x] x) " &
      "(fn guarded [x] " &
      "  (try (return (identity x)) catch Error 0)) " &
      "(guarded 7)")
    let structuredStats = finishTailCallStats()
    check structured == newInt(7)
    check structuredStats.fallbackByReason[tfrStructuredFrame] >= 1

  test "a passed closure keeps its captured pooled caller scope alive":
    # `x` is rebound, so `inner` reads it live and holds the caller's scope.
    beginTailCallStats()
    let value = runStr(
      "(var saved nil) " &
      "(fn retain [f] (set saved f) 0) " &
      "(fn outer [x] " &
      "  (var inner (fn [] x)) " &
      "  (set x (+ x 0)) " &
      "  (retain inner)) " &
      "(outer 7) (saved)")
    let stats = finishTailCallStats()
    check value == newInt(7)
    check stats.fallbacks >= 1
    check stats.fallbackByReason[tfrCapturedScope] >= 1

    # A closure that copies `x` holds no caller scope, so the call transfers.
    beginTailCallStats()
    let copied = runStr(
      "(var saved nil) " &
      "(fn retain [f] (set saved f) 0) " &
      "(fn outer [x] " &
      "  (var inner (fn [] x)) " &
      "  (retain inner)) " &
      "(outer 7) (saved)")
    let copiedStats = finishTailCallStats()
    check copied == newInt(7)
    check copiedStats.fallbackByReason[tfrCapturedScope] == 0

    beginTailCallStats()
    let armValue = runStr(
      "(var saved nil) " &
      "(fn retain [f] (set saved f) 0) " &
      "(fn outer [x] " &
      "  (match true ^!exhaustive " &
      "    when true " &
      "      (var inner (fn [] x)) " &
      "      (set x (+ x 0)) " &
      "      (retain inner))) " &
      "(outer 9) (saved)")
    let armStats = finishTailCallStats()
    check armValue == newInt(9)
    check armStats.fallbackByReason[tfrStructuredFrame] >= 1
    check armStats.collapsedExpressionFrames == 0

  test "tail capture checks reach closures beyond cyclic containers and node heads":
    beginTailCallStats()
    let cyclic = runStr("""
      (var saved nil)
      (fn retain [value] (set saved value) 0)
      (let nodes [])
      (repeat i in 40 (nodes .push [i]))
      (repeat j in 39
        (let next (+ j 1))
        (nodes/%j .push nodes/%next))
      (nodes/39 .push nodes/0)
      (fn outer [x root last]
        (last .push (fn [] x))
        (set x (+ x 1))
        (retain root))
      (outer 7 nodes/0 nodes/39)
      (var last saved)
      (repeat step in 39 (set last last/1))
      (let answer (last/2))
      (last .set 1 nil)
      (last .set 2 nil)
      answer
    """)
    let cyclicStats = finishTailCallStats()
    check cyclic == newInt(8)
    check cyclicStats.fallbackByReason[tfrCapturedScope] >= 1

    beginTailCallStats()
    let headed = runStr("""
      (var saved nil)
      (fn retain [value] (set saved value) 0)
      (fn outer [x]
        (retain ($node/rebuild (quote (held))
          ^head (fn [] (set x (+ x 1)) x))))
      (outer 11)
      [(($head saved)) (($head saved))]
    """)
    let headStats = finishTailCallStats()
    check headed.print() == "[12 13]"
    check headStats.fallbackByReason[tfrCapturedScope] >= 1

  test "defensive eligibility guards preserve malformed internal GIR":
    let operandChunk = compileSource(
      "(fn target [] 1) (fn caller [] [0 (target)]) (caller)")
    for inst in operandChunk.functions[1].chunk.instructions.mitems:
      if inst.name == "target":
        inst.tail = true
    # The damage is to the classic body; the derived scopeless one is intact
    # and would run instead, so leave only the damaged body to run.
    operandChunk.functions[1].scopelessChunk = nil
    beginTailCallStats()
    let operandValue = run(operandChunk, newGlobalScope())
    let operandStats = finishTailCallStats()
    check operandValue.print() == "[0 1]"
    check operandStats.fallbackByReason[tfrOperandRegion] >= 1

    let validationChunk = compileSource(
      "(fn target [] 1) (fn caller [] (target)) (caller)")
    validationChunk.functions[1].frameNeedsImplValidation = true
    validationChunk.functions[1].scopelessChunk = nil
    beginTailCallStats()
    let validationValue = run(validationChunk, newGlobalScope())
    let validationStats = finishTailCallStats()
    check validationValue == newInt(1)
    check validationStats.fallbackByReason[tfrImplValidation] >= 1

  test "user Callable bytecode participates in tail transfer":
    beginTailCallStats()
    let value = runStr(
      "(type Bounce ^props {}) " &
      "(impl Callable for Bounce " &
      "  (message apply [self call] " &
      "    (var n (/0 call)) " &
      "    (if (== n 0) 0 else (self (- n 1))))) " &
      "(var bounce (Bounce)) (bounce 10000)")
    let stats = finishTailCallStats()
    check value == newInt(0)
    check stats.transfers >= 9_000
    check stats.maxPhysicalFrames <= 2

  test "tail sends and bound protocol messages share call entry":
    beginTailCallStats()
    let sendValue = runStr(
      "(type Box ^props {^n Int} " &
      "  (ctor [n] (self .put \"n\" n)) " &
      "  (message down [] " &
      "    (if (== self/n 0) 0 " &
      "      else ((new Box (- self/n 1)) .down)))) " &
      "((new Box 5000) .down)")
    let sendStats = finishTailCallStats()
    check sendValue == newInt(0)
    check sendStats.transfers >= 4_000
    check sendStats.maxPhysicalFrames <= 3

    beginTailCallStats()
    let qualifiedValue = runStr(
      "(protocol Down (message down [n])) " &
      "(type QualifiedWalker ^props {}) " &
      "(impl Down for QualifiedWalker " &
      "  (message down [n] " &
      "    (if (== n 0) 0 else (self .Down:down (- n 1))))) " &
      "((QualifiedWalker) .Down:down 5000)")
    let qualifiedStats = finishTailCallStats()
    check qualifiedValue == newInt(0)
    check qualifiedStats.transfers >= 4_000
    check qualifiedStats.maxPhysicalFrames <= 3

    beginTailCallStats()
    let superValue = runStr(
      "(type ParentWalker ^props {} " &
      "  (message down [n] " &
      "    (if (== n 0) 0 else (self .down (- n 1))))) " &
      "(type ChildWalker : ParentWalker ^props {} " &
      "  (message down [n] ^^override (super .down n))) " &
      "((ChildWalker) .down 5000)")
    let superStats = finishTailCallStats()
    check superValue == newInt(0)
    check superStats.transfers >= 9_000
    check superStats.maxPhysicalFrames <= 3

    beginTailCallStats()
    let optionalValue = runStr(
      "(type OptionalWalker ^props {} " &
      "  (message down [n] " &
      "    (if (== n 0) 0 else (self ?.down (- n 1))))) " &
      "((OptionalWalker) .down 5000)")
    let optionalStats = finishTailCallStats()
    check optionalValue == newInt(0)
    check optionalStats.transfers >= 4_000
    check optionalStats.maxPhysicalFrames <= 3

    beginTailCallStats()
    let messageValue = runStr(
      "(protocol Step (message step [n])) " &
      "(type Walker ^props {} " &
      "  (impl Step " &
      "    (message step [n] " &
      "      (if (== n 0) 0 else (next self (- n 1)))))) " &
      "(var next Step:step) (next (Walker) 5000)")
    let messageStats = finishTailCallStats()
    check messageValue == newInt(0)
    check messageStats.transfers >= 4_000
    check messageStats.maxPhysicalFrames <= 3

  test "explicit return tail calls transfer from plain functions":
    beginTailCallStats()
    let value = runStr(
      "(fn finish_a [n] " &
      "  (if (== n 0) 0 else (return (finish_b (- n 1))))) " &
      "(fn finish_b [n] " &
      "  (if (== n 0) 0 else (return (finish_a (- n 1))))) " &
      "(finish_a 10000)")
    let stats = finishTailCallStats()
    check value == newInt(0)
    check stats.transfers >= 9_000
    check stats.maxPhysicalFrames <= 2

  test "tail trace history is bounded and reports elision":
    var caught: ref GeneError
    try:
      discard runStr(
        "(fn explode [] (var value : Int \"bad\") value) " &
        "(fn left [n] (if (== n 0) (explode) else (right (- n 1)))) " &
        "(fn right [n] (if (== n 0) (explode) else (left (- n 1)))) " &
        "(left 500)")
    except GeneError as error:
      caught = error
    check caught != nil
    check caught.hasErrVal
    check caught.errVal.errorProperties().hasKey("trace")
    let trace = caught.errVal.errorProperties()["trace"]
    check trace.kind == vkList
    check trace.listItems.len <= 67
    check trace.print().contains("tail calls elided")

  test "fiber suspension preserves bounded tail continuation state":
    beginTailCallStats()
    let value = runStr(
      "(fn is_even [n] (if (== n 0) true else (is_odd (- n 1)))) " &
      "(fn is_odd [n] (if (== n 0) false else (is_even (- n 1)))) " &
      # Tail-call counters are thread-local. Keep this continuation on the
      # observing lane so the atomicArc worker build measures the same fiber
      # whose stats are read below.
      "(scope (var task (spawn ^lane root (is_even 10000))) (await task))")
    let stats = finishTailCallStats()
    check value == TRUE
    check stats.transfers >= 9_000
    check stats.maxPhysicalFrames <= 4

suite "compiler — GIR emission":
  test "for scope reuse is conservative and survives GIR cloning":
    let simple = compileSource("(for x in [1 2] (+ x 1))")
    check simple.forLoops[0].reuseScope
    check cloneCompiledChunk(simple).forLoops[0].reuseScope
    for source in [
        "(for x in [1 2] (fn [] x))",
        "(for x in [1 2] (env))",
        "(for x in [1 2] (for y in [3] (fn [] y)))",
        "(for x in [1 2] (for y in [3] (try y ensure nil)))",
        "(for x in [1 2] (try x ensure nil))",
        "(for x in [1 2] (spawn x))"]:
      let chunk = compileSource(source)
      check not chunk.forLoops[0].reuseScope
    # A nested loop is no reason by itself: its iterations are children of the
    # outer scope and are gone when it ends, unless its own body can hold one.
    let nested = compileSource("(for x in [1 2] (for y in [3] (+ x y)))")
    check nested.forLoops[0].reuseScope
    check nested.forLoops[0].body.forLoops[0].reuseScope
    check cloneCompiledChunk(nested).forLoops[0].reuseScope

  test "tail-position proof reaches calls, match arms, and callable bodies":
    let chunk = compileSource(
      "(fn g [x] x) (fn h [x] x) (fn k [x] x) " &
      "(fn f [x] (if x (g x) else (h (k x)))) " &
      "(fn walk [xs] (match xs when [] 0 else (walk []))) " &
      "(type T ^props {} (ctor [] (g 1)) (message m [] (g 1))) " &
      "(g 1)")
    var f: FunctionProto
    var loopFn: FunctionProto
    for proto in chunk.functions:
      if proto.name == "f": f = proto
      elif proto.name == "walk": loopFn = proto
    check f != nil
    var callTail = initTable[string, bool]()
    for inst in f.chunk.instructions:
      if inst.name in ["g", "h", "k"]:
        callTail[inst.name] = inst.tail
    check callTail["g"]
    check callTail["h"]
    check not callTail["k"]

    check loopFn != nil
    check loopFn.chunk.matches.len == 1
    check loopFn.chunk.matches[0].tailResult
    var sawTailLoop = false
    for inst in loopFn.chunk.matches[0].elseBody.instructions:
      if inst.name == "walk":
        sawTailLoop = inst.tail
    check sawTailLoop

    let typeProto = chunk.typeProtos[0]
    var ctorTail = false
    for inst in typeProto.ctorFn.chunk.instructions:
      if inst.name == "g": ctorTail = inst.tail
    var messageTail = false
    for inst in typeProto.messages[0].fn.chunk.instructions:
      if inst.name == "g": messageTail = inst.tail
    check not ctorTail
    check messageTail

    var topLevelTail = false
    for inst in chunk.instructions:
      if inst.name == "g": topLevelTail = inst.tail
    check not topLevelTail

  test "tail context propagates only through the documented control forms":
    proc findNamedCall(chunk: Chunk, name: string): tuple[found, tail: bool] =
      if chunk == nil:
        return
      for inst in chunk.instructions:
        if inst.name == name and inst.op in {
            opCall0, opCall1, opCall2, opCall, opCallSplice,
            opCallName0, opCallName1, opCallNameN,
            opCallLocal0, opCallLocal1, opCallLocalN,
            opCallParentLocal0, opCallParentLocal1,
            opCallOuterLocal0, opCallOuterLocal1}:
          return (true, inst.tail)
      for match in chunk.matches:
        for clause in match.clauses:
          let found = findNamedCall(clause.body, name)
          if found.found: return found
        let found = findNamedCall(match.elseBody, name)
        if found.found: return found
      for attempt in chunk.tries:
        let bodyFound = findNamedCall(attempt.body, name)
        if bodyFound.found: return bodyFound
        for clause in attempt.catches:
          let catchFound = findNamedCall(clause.body, name)
          if catchFound.found: return catchFound
        let ensureFound = findNamedCall(attempt.ensureBody, name)
        if ensureFound.found: return ensureFound

    for body in [
      "(do 1 (g))",
      "(if true (g))",
      "(if_not false (g))",
      "(&& true (g))",
      "(|| false (g))",
      "(?? nil (g))",
      "(return (g))"
    ]:
      let root = compileSource("(fn g [] 1) (fn f [] " & body & ")")
      let found = findNamedCall(root.functions[1].chunk, "g")
      check found.found
      check found.tail

    let protected = compileSource(
      "(fn g [] 1) " &
      "(fn f [] (try (g) catch Error 0)) " &
      "(fn w [] (while false (g)))")
    let tryCall = findNamedCall(protected.functions[1].chunk, "g")
    let loopCall = findNamedCall(protected.functions[2].chunk, "g")
    check tryCall.found
    check not tryCall.tail
    check loopCall.found
    check not loopCall.tail

  test "GIR round-trips tail metadata and rejects the previous format":
    let chunk = compileSource(
      "(fn walk [xs] (match xs when [] 0 else (walk [])))")
    let iface = CompileNamespaceInterface(
      entries: initTable[string, CompileInterfaceEntry]())
    let artifact = ExecutableGir(entryIdentity: "test/module",
      modules: @[CompiledModule(identity: "test/module", chunk: chunk,
        macroExports: initTable[string, MacroDef](), syntaxFnExports: @[],
        compileInterface: iface)])
    let payload = encodeExecutableGir(artifact)
    let formatMarker = "\"gir_format\":" & $GirArtifactFormat
    check formatMarker in payload
    let decoded = decodeExecutableGir(payload)
    expect ValueError:
      discard decodeExecutableGir(
        payload.replace(formatMarker, "\"gir_format\":" & $(GirArtifactFormat - 1)))
    let loopFn = decoded.modules[0].chunk.functions[0]
    check loopFn.chunk.matches[0].tailResult
    var sawTailCall = false
    for inst in loopFn.chunk.matches[0].elseBody.instructions:
      sawTailCall = sawTailCall or inst.tail
    check sawTailCall

  test "GIR restoration takes the scope-ownership flag from the validated alternate only":
    let chunk = compileSource(
      "(fn f [x] (+ x 1)) (fn top [n] (+ (f n) 1)) (top 1)")
    let artifact = ExecutableGir(entryIdentity: "test/borrows",
      modules: @[CompiledModule(identity: "test/borrows", chunk: chunk,
        macroExports: initTable[string, MacroDef](), syntaxFnExports: @[],
        compileInterface: CompileNamespaceInterface(
          entries: initTable[string, CompileInterfaceEntry]()))])
    let payload = encodeExecutableGir(artifact)
    # The writer never emits the flag set; a hostile payload that does must not
    # make an ordinary body (or a leaf alternate) run as one that owns no scope.
    check "\"borrowsScope\":false" in payload
    let forged = payload.replace("\"borrowsScope\":false", "\"borrowsScope\":true")
    let decoded = decodeExecutableGir(forged).modules[0].chunk
    check not decoded.borrowsScope
    for fn in decoded.functions:
      check not fn.chunk.borrowsScope
      if fn.scopelessChunk != nil:
        check fn.scopelessChunk.borrowsScope == fn.scopelessInDefining
    let top = decoded.functions[1]
    check top.scopelessChunk != nil
    check top.scopelessInDefining
    check top.scopelessChunk.borrowsScope
    check not decoded.functions[0].scopelessChunk.borrowsScope
    check run(decoded, newGlobalScope()).print() == "3"

  test "GIR retains standalone and inline impl source locations":
    let chunk = compileSource(
      "(protocol P (message m [] : Str))\n" &
      "(type T ^props {} (impl P (message m [] : Str \"inline\")))\n" &
      "(type U ^props {})\n" &
      "(impl P for U (message m [] : Str \"standalone\"))",
      sourceName = "impls.gene")
    let artifact = ExecutableGir(entryIdentity: "test/impl-locations",
      modules: @[CompiledModule(identity: "test/impl-locations", chunk: chunk,
        macroExports: initTable[string, MacroDef](), syntaxFnExports: @[],
        compileInterface: CompileNamespaceInterface(
          entries: initTable[string, CompileInterfaceEntry]()))])
    let restored = decodeExecutableGir(encodeExecutableGir(artifact))
    let decoded = restored.modules[0].chunk
    check decoded.implProtos[0].loc.sourceName == "impls.gene"
    check decoded.implProtos[0].loc.line == 4
    check decoded.typeProtos[0].inlineImpls[0].loc.line == 2

  test "GIR preserves the missing-lookup branch of a path send":
    let chunk = compileSource("""
      (fn read [data] (try data/value/.size catch Fault "fault"))
      [(read {}) (read {^value nil}) (read {^value [1 2]})]
    """)
    let artifact = ExecutableGir(entryIdentity: "test/path-lookup",
      modules: @[CompiledModule(identity: "test/path-lookup", chunk: chunk,
        compileInterface: CompileNamespaceInterface(
          entries: initTable[string, CompileInterfaceEntry]()))])
    let restored = decodeExecutableGir(encodeExecutableGir(artifact))
    check run(restored.modules[0].chunk, newGlobalScope()).print() == "[nil \"fault\" 2]"

  test "GIR rejects runtime Self binding state at encoding and decoding":
    for field in ["annotationSelfBits", "contractResolved", "signatureHadSelf"]:
      let chunk = compileSource("(fn f [x] x)")
      let artifact = ExecutableGir(entryIdentity: "test/runtime-state",
        modules: @[CompiledModule(identity: "test/runtime-state", chunk: chunk,
          macroExports: initTable[string, MacroDef](), syntaxFnExports: @[],
          compileInterface: CompileNamespaceInterface(
            entries: initTable[string, CompileInterfaceEntry]()))])
      let encoded = parseJson(encodeExecutableGir(artifact))
      let proto = chunk.functions[0]
      case field
      of "annotationSelfBits":
        proto.annotationSelfBits = 1
        encoded["modules"][0]["chunk"]["functions"][0][field] = %1
      of "contractResolved":
        proto.contractResolved = true
        encoded["modules"][0]["chunk"]["functions"][0][field] = %true
      else:
        proto.signatureHadSelf = true
        encoded["modules"][0]["chunk"]["functions"][0][field] = %true
      expect ValueError:
        discard encodeExecutableGir(artifact)
      expect ValueError:
        discard decodeExecutableGir($encoded)

  test "GIR values round-trip quoted pipeline syntax":
    let chunk = compileSource(
      "(fn syntax [x] `(1 -> + %x)) (quote (1 -> + 2 => * 3))")
    let iface = CompileNamespaceInterface(
      entries: initTable[string, CompileInterfaceEntry]())
    let artifact = ExecutableGir(entryIdentity: "test/pipeline",
      modules: @[CompiledModule(identity: "test/pipeline", chunk: chunk,
        macroExports: initTable[string, MacroDef](), syntaxFnExports: @[],
        compileInterface: iface)])
    let decoded = decodeExecutableGir(encodeExecutableGir(artifact))
    check decoded.modules[0].chunk.functions[0].chunk.pipelineBuilds.len == 1
    var found = false
    for value in decoded.modules[0].chunk.constants:
      if value.kind == vkPipeline:
        found = true
        check value.print() == "(1 -> + 2 => * 3)"
    check found

  test "GIR preserves constructed symbols inside syntax containers":
    let raw = newSym("a/b")
    var props = initPropTable()
    props["key"] = newSym("true")
    var meta = initPropTable()
    meta["note"] = newSym("$err")
    let chunk = newChunk()
    chunk.constants = @[
      raw, newSym(""), newSym("a b"),
      newList(@[raw], immutable = true), newMap(props, immutable = true),
      newNode(raw, props, @[newSym("a:b")], meta, immutable = true),
      newSet(@[raw]), newHashMap(@[HashMapEntry(key: raw, val: newSym("nil"))]),
      newPipeline(raw, @[PipelineStage(head: raw, props: props, body: @[raw], meta: meta)],
        immutable = true)]
    let copied = cloneCompiledChunk(chunk)
    check copied.constants.len == chunk.constants.len
    for i, value in copied.constants:
      check equal(value, chunk.constants[i])
    check copied.constants[3].listImmutable
    check copied.constants[4].mapImmutable
    check copied.constants[5].nodeImmutable
    check copied.constants[5].meta["note"].kind == vkSymbol
    check copied.constants[5].meta["note"].symVal == "$err"
    check copied.constants[8].pipelineImmutable
    check copied.constants[8].pipelineStages[0].meta["note"].kind == vkSymbol

  test "GIR rejects invalid private-slot metadata":
    for slots in [@[-1], @[1], @[0, 0]]:
      let chunk = newChunk()
      chunk.localNames = @["x"]
      chunk.privateLocalSlots = slots
      expect ValueError:
        discard cloneCompiledChunk(chunk)

  test "GIR rejects invalid runtime macro instruction metadata":
    for opcode in [opDefineRuntimeMacro, opInvokeRuntimeMacro,
                   opExecuteRuntimeMacro, opRuntimePipelineStage]:
      let chunk = newChunk()
      chunk.instructions = @[Instruction(op: opcode, intArg: 0)]
      expect ValueError:
        discard cloneCompiledChunk(chunk)

  test "compiler-owned pipeline locals stay out of reflected bindings":
    let scope = newGlobalScope()
    discard run(compileSource(
      "(fn twice [n] (* n 2)) (fn wrap [n] [n]) " &
      "((1 -> + 2) -> wrap => twice)"), scope)
    scope.materializeMirroredVars()
    let scopeVars {.cursor.} = scope.vars
    for name, _ in scopeVars:
      check not name.startsWith("\x00gene_pipeline_")
      check not name.startsWith("\x00gene_iterate_")
      check not name.startsWith("\x00gene_item_")

  test "top-level pipeline scratch does not retain values after evaluation":
    let chunk = compileSource(
      "(fn choose [] (fn [a b] (+ a b))) " &
      "(var stream ([1 2 3] => (choose) _ 10 -> (fn [x] x)))")
    let scope = newGlobalScope()
    discard run(chunk, scope)
    var sawPipelineTemp = false
    for i, name in chunk.localNames:
      if name.startsWith("\x00gene_pipeline_"):
        sawPipelineTemp = true
        check scope.slots[i].kind == vkNil
      check not name.startsWith("\x00gene_iterate_")
    check sawPipelineTemp

    var stream: Value
    check scope.lookupOptional("stream", stream)
    check stream.streamHasNext
    check stream.streamNext == newInt(11)
    check stream.streamCallable.kind == vkFunction
    stream.closeStream()
    check stream.streamCallable.kind == vkNil

  test "emits a callable-first bytecode sequence":
    let chunk = compileSource("(+ 1 2)")
    check chunk.instructions.len == 3
    check chunk.instructions[0].op == opPushConst
    check chunk.constants[chunk.instructions[0].intArg].intVal == 1
    check chunk.instructions[1].op == opIntAddConst
    check chunk.instructions[1].name == "+"
    check chunk.constants[chunk.instructions[1].depth].intVal == 2
    check chunk.instructions[2].op == opReturn

  test "ordinary callees evaluate argument bytecode eagerly":
    let dynamic = compileSource("(fn hof [f] (f 1))").functions[0].chunk
    check dynamic.instructions[0].op == opLoadLocal
    check dynamic.instructions[1].op == opPushConst
    check dynamic.instructions[2].op == opCall1

    let ambient = compileSource("(external 1)")
    check ambient.instructions[0].op == opLoadName
    check ambient.instructions[1].op == opPushConst
    check ambient.instructions[2].op == opCall1

    let typed = compileSource("(fn hof [f : Fn] (f 1))").functions[0].chunk
    check typed.instructions[0].op == opPushConst
    check typed.instructions[1].op == opCallLocal1

  test "emits nested function prototypes":
    let chunk = compileSource("(fn inc [x] (+ x 1))")
    check chunk.functions.len == 1
    check chunk.instructions.len == 3
    check chunk.instructions[0].op == opMakeFn
    check chunk.instructions[1].op == opDefineLocal
    check chunk.instructions[1].name == "inc"
    check chunk.localNames == @["inc"]
    check chunk.instructions[2].op == opReturn

    let proto = chunk.functions[0]
    check proto.name == "inc"
    check proto.params == @["x"]
    check proto.requiredPositional == 1
    check proto.simpleCall
    check proto.restParam == ""
    check proto.namedParams.len == 0
    check proto.chunk.instructions.len == 3
    check proto.chunk.instructions[0].op == opLoadLocal
    check proto.chunk.instructions[1].op == opNativeFastConst
    check proto.chunk.instructions[1].name == "+"
    check proto.chunk.constants[proto.chunk.instructions[1].depth].intVal == 1
    check proto.chunk.instructions[^1].op == opReturn

  test "marks trivial functions as not requiring a call scope":
    let trivial = compileSource("(fn [] 7)")
    check trivial.functions.len == 1
    check trivial.functions[0].simpleCall
    check not trivial.functions[0].needsCallScope
    check not trivial.functions[0].poolCallScope

    let withLocal = compileSource("(fn [x] x)")
    check withLocal.functions.len == 1
    check withLocal.functions[0].simpleCall
    check withLocal.functions[0].needsCallScope
    check withLocal.functions[0].poolCallScope

    # A closure that copies what it reads holds no call scope, so the scope
    # pools; one reading a rebound or not-yet-bound local holds it.
    let withClosure = compileSource("(fn [x] (fn [] x))")
    check withClosure.functions.len == 1
    check withClosure.functions[0].simpleCall
    check withClosure.functions[0].needsCallScope
    check withClosure.functions[0].poolCallScope
    let rebound = compileSource("(fn [x] (var g (fn [] x)) (set x 2) g)")
    check not rebound.functions[0].poolCallScope
    let later = compileSource(
      "(fn [] (var g (fn [] (h))) (fn h [] 1) g)")
    check not later.functions[0].poolCallScope

  test "emits generic function type parameters":
    let chunk = compileSource("(fn (identity item) [x : item] : item x)")
    let proto = chunk.functions[0]
    check proto.name == "identity"
    check proto.typeParams == @["item"]
    check proto.params == @["x"]
    check proto.requiredPositional == 1
    check not proto.simpleCall
    check not proto.fastBindUnaryInt
    check not proto.fastBindPositionalInt
    check proto.paramTypes[0].print() == "item"
    check proto.returnType.print() == "item"

  test "caches typed Int call fast-bind metadata":
    let unary = compileSource("(fn [x : Int] : Int x)").functions[0]
    check unary.fastBindUnaryInt
    check unary.fastBindPositionalInt

    let positional = compileSource(
      "(fn [a : Int b : Int c : Int d : Int] : Int a)").functions[0]
    check not positional.fastBindUnaryInt
    check positional.fastBindPositionalInt

    let named = compileSource("(fn [x ^scale] (+ x scale))").functions[0]
    check named.fastBindRequiredNamed

    let optionalNamed = compileSource("(fn [x ^scale = 1] (+ x scale))").functions[0]
    check not optionalNamed.fastBindRequiredNamed

  test "records generic monomorphization requests":
    let chunk = compileSource("(fn (identity item) [x : item] : item x) " &
                              "(identity ^types [Int] 1)")
    check chunk.monomorphizations.len == 1
    check chunk.monomorphizations[0].functionName == "identity"
    check chunk.monomorphizations[0].typeArgs[0].print() == "Int"
    check "monomorphizations:" in chunk.disassemble()

  test "records direct protocol call dependencies":
    let chunk = compileSource("(to_name ^protocol ToName ^receiver User user)")
    check chunk.directProtocolCalls.len == 1
    check chunk.directProtocolCalls[0].messageName == "to_name"
    check chunk.directProtocolCalls[0].protocolExpr.print() == "ToName"
    check chunk.directProtocolCalls[0].receiverExpr.print() == "User"
    check "direct-protocol-calls:" in chunk.disassemble()

    let flipped = compileSource("(fn f [self] " &
                                "  (.to_name ^protocol ToName ^receiver User))")
    check flipped.functions[0].chunk.directProtocolCalls.len == 1
    check flipped.functions[0].chunk.directProtocolCalls[0].messageName == "to_name"

  test "marks simple typed Int arithmetic as native compiled":
    let chunk = compileSource("(fn add [x : Int y : Int] : Int (+ x y))")
    let proto = chunk.functions[0]
    check proto.nativeOp == ncoIntAdd
    check "native=int_add" in chunk.disassemble()

    let identityChunk = compileSource("(fn id [x : Int] : Int x)")
    check identityChunk.functions[0].nativeOp == ncoIntIdentity
    check identityChunk.functions[0].nativeParamIndex == 0
    check "native=int_identity" in identityChunk.disassemble()

    let pickChunk = compileSource(
      "(fn pick [a : Int b : Int c : Int] : Int b)")
    check pickChunk.functions[0].nativeOp == ncoIntIdentity
    check pickChunk.functions[0].nativeParamIndex == 1

    let i64Chunk = compileSource("(fn add64 [x : I64 y : I64] : I64 (+ x y))")
    check i64Chunk.functions[0].nativeOp == ncoI64Add
    check "native=i64_add" in i64Chunk.disassemble()

    let f64Chunk = compileSource("(fn mul64 [x : F64 y : F64] : F64 (* x y))")
    check f64Chunk.functions[0].nativeOp == ncoF64Mul
    check "native=f64_mul" in f64Chunk.disassemble()

    let dynamicChunk = compileSource("(fn add [x : Int y : Int] : Int (+ y x))")
    check dynamicChunk.functions[0].nativeOp == ncoNone

    let aotChunk = compileSource("(fn add64 [x : I64 y : I64] : I64 (+ x y)) " &
                                 "(fn add64_twice [x : I64 y : I64] : I64 " &
                                 "  (add64 (add64 x y) y))")
    check aotChunk.functions[0].aotExpr.kind != vkNil
    check aotChunk.functions[1].aotExpr.kind != vkNil
    check aotChunk.functions[0].aotFrameKind == afkTypedNative
    check not aotChunk.functions[0].aotFrameCanSuspend
    check "aot=c frame=typed_native" in aotChunk.disassemble()
    check "typed-module-aot:" in aotChunk.disassemble()
    check "add64 repr=I64 arity=2 frame=typed_native" in aotChunk.disassemble()

    let awaitChunk = compileSource("(fn wait [t : (Task Int Never)] : Int (await t))")
    check awaitChunk.functions[0].taskFrameKind == tfkVm
    check "task-frame=vm" in awaitChunk.disassemble()

    let yieldChunk = compileSource("(fn ^^generator ints [] : (Stream Int Never) (yield 1))")
    check yieldChunk.functions[0].taskFrameKind == tfkGenerator
    check "task-frame=generator" in yieldChunk.disassemble()

  test "emits local slots for function parameters and locals":
    let chunk = compileSource("(fn f [x ^scale:s rest...] " &
                              "  (var y (+ x s)) " &
                              "  (set y (+ y 1)) " &
                              "  [y rest])")
    let proto = chunk.functions[0]
    check proto.localNames == @["x", "s", "rest", "y"]
    check proto.positionalSlots == @[0]
    check proto.namedSlots == @[1]
    check proto.restSlot == 2

    var sawLoadX = false
    var sawDefineY = false
    var sawSetY = false
    for inst in proto.chunk.instructions:
      if inst.op == opLoadLocal and inst.name == "x" and inst.intArg == 0:
        sawLoadX = true
      if inst.op == opDefineLocal and inst.name == "y" and inst.intArg == 3:
        sawDefineY = true
      if inst.op in {opSetLocal, opSetLocalPop} and inst.name == "y" and
          inst.intArg == 3:
        sawSetY = true
    check sawLoadX
    check sawDefineY
    check sawSetY

  test "rewrites stable recursive var-bound closures to recur":
    let chunk = compileSource("(var fib (fn [n] (if (< n 2) n else (fib (- n 1)))))")
    check chunk.localNames == @["fib"]
    let proto = chunk.functions[0]
    var sawRecur = false
    for inst in proto.chunk.instructions:
      if inst.op in {opRecur1LocalIntSubConst, opRecur1LocalIntSubImm,
                     opRecur1LocalIntSubConstSameScope,
                     opRecur1LocalIntSubImmSameScope}:
        sawRecur = true
    check sawRecur

  test "keeps mutable recursive var-bound calls callable-first":
    let chunk = compileSource(
      "(var fib (fn [n] (if (< n 2) n else (fib (- n 1))))) " &
      "(set fib (fn [n] n))")
    let proto = chunk.functions[0]
    check proto.chunk.instructions[5].op == opLoadOuterLocal
    check proto.chunk.instructions[5].name == "fib"
    check proto.chunk.instructions[8].op == opCall1

  test "marks worker-candidate spawns without outer mutation":
    let readOnly = compileSource(
      "(scope (var x 1) (spawn (+ x 1)))").disassemble()
    check readOnly.contains("opSpawn body=0 worker-candidate=true")

    let mutating = compileSource(
      "(scope (var x 1) (spawn (set x 2)))").disassemble()
    check mutating.contains("opSpawn body=0")
    check not mutating.contains("worker-candidate=true")

    var nestedFlags: seq[bool]
    collectSpawnFlags(
      compileSource("(scope (spawn (scope (var t (spawn 1)) (await t))))"),
      nestedFlags)
    check nestedFlags.len == 2
    check nestedFlags[0] == false
    check nestedFlags[1] == true

    let explicitRoot = compileSource(
      "(scope (var x 1) (spawn ^lane root (+ x 1)))").disassemble()
    check explicitRoot.contains("opSpawn body=0")
    check not explicitRoot.contains("worker-candidate=true")

  test "spawn validates explicit lane placement":
    expect GeneError:
      discard compileSource("(spawn ^lane worker 1)")
    expect GeneError:
      discard compileSource("(spawn ^^unknown 1)")

  test "emits slots for match branch bindings and outer updates":
    let chunk = compileSource(
      "(var total 0) (match [1 2] ^!exhaustive when [a b] (set total (+ a b)))")
    check chunk.localNames == @["total"]
    let body = chunk.matches[0].clauses[0].body
    check body.localNames == @["a", "b"]
    var sawLoadA = false
    var sawSetTotal = false
    for inst in body.instructions:
      if inst.op == opLoadLocal and inst.name == "a" and inst.intArg == 0:
        sawLoadA = true
      if inst.op == opSetOuterLocal and inst.name == "total" and
          inst.depth == 1 and inst.intArg == 0:
        sawSetTotal = true
    check sawLoadA
    check sawSetTotal

  test "emits slots for var destructuring bindings":
    let chunk = compileSource("(var [a b] [1 2]) (+ a b)")
    check chunk.localNames == @["a", "b"]
    var sawLoadA = false
    var sawLoadB = false
    for inst in chunk.instructions:
      if inst.op == opLoadLocal and inst.name == "a" and inst.intArg == 0:
        sawLoadA = true
      if inst.op == opLoadLocal and inst.name == "b" and inst.intArg == 1:
        sawLoadB = true
    check sawLoadA
    check sawLoadB

  test "emits one branch slot for typed pattern binders":
    let chunk = compileSource("(match \"hi\" ^!exhaustive when (s : Str) s)")
    let body = chunk.matches[0].clauses[0].body
    check body.localNames == @["s"]
    check body.instructions[0].op == opLoadLocal
    check body.instructions[0].name == "s"

  test "emits slots for for and catch child scopes":
    let loopChunk = compileSource(
      "(var total 0) (for [a b] in [[1 2]] (set total (+ total a b)))")
    let loopBody = loopChunk.forLoops[0].body
    check loopBody.localNames == @["a", "b"]

    let tryChunk = compileSource("(try 1 catch Error $err/_msg)")
    let catchBody = tryChunk.tries[0].catches[0].body
    check catchBody.localNames == @["$err"]
    check catchBody.instructions[0].op in {opLoadLocal, opLoadLocalField}
    check catchBody.instructions[0].name == "$err"

  test "normalizes checked error rows":
    let neverChunk = compileSource("(fn f ^errors [Never Never] [] 1)")
    check neverChunk.functions[0].checksErrors
    check neverChunk.functions[0].errorTypeCount == 0

    let dedupeChunk = compileSource("(fn f ^errors [Boom Never Boom] [] 1)")
    check dedupeChunk.functions[0].checksErrors
    check dedupeChunk.functions[0].errorTypeCount == 1

  test "emits slots for imported bindings":
    let selectedChunk = compileSource(
      "(import foo bar:baz ^from \"./lib\") (fn use [] [foo baz])")
    check selectedChunk.localNames == @["foo", "baz", "use"]
    let selectedProto = selectedChunk.functions[0]
    var sawFoo = false
    var sawBaz = false
    for inst in selectedProto.chunk.instructions:
      if inst.op == opLoadOuterLocal and inst.name == "foo" and
          inst.depth == 1 and inst.intArg == 0:
        sawFoo = true
      if inst.op == opLoadOuterLocal and inst.name == "baz" and
          inst.depth == 1 and inst.intArg == 1:
        sawBaz = true
    check sawFoo
    check sawBaz

    let aliasChunk = compileSource(
      "(import gene/stream:stream) (fn use [] stream)")
    check aliasChunk.localNames == @["stream", "use"]
    check aliasChunk.functions[0].chunk.instructions[0].op == opLoadOuterLocal
    check aliasChunk.functions[0].chunk.instructions[0].name == "stream"
    check aliasChunk.functions[0].chunk.instructions[0].intArg == 0

  test "emits slots for namespace declarations and captures":
    let chunk = compileSource(
      "(var base 1) (ns math (fn get [] base)) (fn use [] math)")
    check chunk.localNames == @["base", "math", "use"]

    let nsChunk = chunk.subchunks[0]
    check nsChunk.localNames == @["get"]
    var sawBaseCapture = false
    for inst in nsChunk.functions[0].chunk.instructions:
      if inst.op == opLoadOuterLocal and inst.name == "base" and
          inst.depth == 2 and inst.intArg == 0:
        sawBaseCapture = true
    check sawBaseCapture

    let useProto = chunk.functions[0]
    check useProto.chunk.instructions[0].op == opLoadOuterLocal
    check useProto.chunk.instructions[0].name == "math"
    check useProto.chunk.instructions[0].depth == 1
    check useProto.chunk.instructions[0].intArg == 1

  test "protocol messages get no scope slots; sends resolve by name":
    # Message names are not bound in the enclosing scope (archive/docs/spec/protocols.md);
    # a send compiles to opResolveMessage, here fused as opSend, with the
    # message name.
    let chunk = compileSource(
      "(protocol P (message ping [x])) (fn use [x] (x .ping))")
    check chunk.localNames == @["P", "use"]

    let useProto = chunk.functions[0]
    var sawPing = false
    for inst in useProto.chunk.instructions:
      if inst.op in {opResolveMessage, opSend} and inst.name == "ping":
        sawPing = true
    check sawPing

  test "emits call prop names and named parameter specs":
    let callChunk = compileSource("(draw ^color (+ 1 2) \"circle\")")
    check callChunk.instructions[^2].op == opCall
    check callChunk.instructions[^2].intArg == 1
    check callChunk.instructions[^2].names == @["color"]

    let fnChunk = compileSource("(fn draw [shape ^color:c] [shape c])")
    let proto = fnChunk.functions[0]
    check proto.params == @["shape"]
    check proto.namedParams.len == 1
    check proto.namedParams[0].arg == "color"
    check proto.namedParams[0].local == "c"

  test "emits rest parameter specs":
    let fnChunk = compileSource("(fn collect [head tail...] [head tail])")
    let proto = fnChunk.functions[0]
    check proto.params == @["head"]
    check proto.restParam == "tail"
    check proto.namedParams.len == 0

  test "emits runtime construction for dynamic selectors":
    let chunk = compileSource("/%field")
    check chunk.instructions.len == 3
    check chunk.instructions[0].op == opLoadName
    check chunk.instructions[0].name == "field"
    check chunk.instructions[1].op == opMakeSelector
    check chunk.instructions[1].intArg == 1
    check chunk.instructions[2].op == opReturn

  test "emits runtime construction for quasiquote nodes":
    let chunk = compileSource("`(tag ^class %cls $body)")
    var sawMakeNode = false
    for inst in chunk.instructions:
      if inst.op == opMakeNode:
        sawMakeNode = true
    check sawMakeNode

  test "emits runtime construction for quasiquote list splices":
    let chunk = compileSource("`[(unquote (... xs)) tail]")
    var sawMakeListSplice = false
    for inst in chunk.instructions:
      if inst.op == opMakeListSplice:
        sawMakeListSplice = true
    check sawMakeListSplice

  test "emits runtime construction for value-position spreads":
    let callChunk = compileSource("(f xs... 3)")
    var sawCallSplice = false
    for inst in callChunk.instructions:
      if inst.op == opCallSplice:
        sawCallSplice = true
        check callChunk.listBuilds[inst.intArg].splices == @[true, false]
    check sawCallSplice

    let postfixCallChunk = compileSource("(f [1 2]... 3)")
    sawCallSplice = false
    for inst in postfixCallChunk.instructions:
      if inst.op == opCallSplice:
        sawCallSplice = true
        check postfixCallChunk.listBuilds[inst.intArg].splices == @[true, false]
    check sawCallSplice

    let listChunk = compileSource("[1 xs... 4]")
    var sawListSplice = false
    for inst in listChunk.instructions:
      if inst.op == opMakeListSplice:
        sawListSplice = true
        check listChunk.listBuilds[inst.intArg].splices == @[false, true, false]
    check sawListSplice

  test "emits optional and default parameter specs":
    let fnChunk = compileSource(
      "(fn f [x, y : Int? = nil, ^scale = (+ x 1), ^opt : Str?] [x y scale opt])")
    let proto = fnChunk.functions[0]
    check proto.params == @["x", "y"]
    check proto.paramDefaults.len == 2
    check proto.paramDefaults[0].optional == false
    check proto.paramDefaults[1].optional == true
    check proto.paramDefaults[1].defaultChunk != nil
    check proto.namedParams.len == 2
    check proto.namedParams[0].arg == "scale"
    check proto.namedParams[0].defaultValue.optional == true
    check proto.namedParams[0].defaultValue.defaultChunk != nil
    # ^opt : Str? — a nil-admitting type without a default stays required.
    check proto.namedParams[1].arg == "opt"
    check proto.namedParams[1].defaultValue.optional == false
    check proto.namedParams[1].defaultValue.defaultChunk == nil
    check proto.requiredPositional == 1
    check not proto.simpleCall

  test "emits typed var boundary checks":
    let chunk = compileSource("(var x : Int 1)")
    check chunk.localNames == @["x"]
    check chunk.instructions[0].op == opPushConst
    check chunk.instructions[1].op == opCheckType
    check chunk.instructions[1].name == "var 'x'"
    check chunk.constants[chunk.instructions[1].intArg].print() == "Int"
    check chunk.instructions[2].op == opDefineLocal
    check chunk.instructions[2].name == "x"
    check chunk.instructions[3].op == opDeclareType
    check chunk.instructions[3].name == "x"
    check chunk.constants[chunk.instructions[3].intArg].print() == "Int"

  test "compile errors use the runtime error channel":
    expect GeneError: discard compileSource("(var)")
    expect GeneError: discard compileSource("(var x :)")
    expect GeneError: discard compileSource("(fn missing-params 1)")
    expect GeneError: discard compileSource("(fn bad [^])")
    expect GeneError: discard compileSource("(fn bad [xs... y] y)")
    expect GeneError: discard compileSource("(fn bad [xs... ^scale] scale)")
    expect GeneError: discard compileSource("(fn bad [x? y] y)")
    expect GeneError: discard compileSource("(fn bad [x? ys...] ys)")
    expect GeneError: discard compileSource("(fn bad [xs... = 1] xs)")
    expect GeneError: discard compileSource("(fn bad [x =] x)")
    expect GeneError: discard compileSource("(fn (bad 1) [x] x)")
    expect GeneError: discard compileSource("(fn (bad t t) [x] x)")

  test "leading flipped calls require lexical self":
    expect GeneError: discard compileSource("(.+ 1)")
    # D6: `(.msg)` dispatches on self's type; use a real message, not a
    # lexical function like `+` (Int has no `+` message).
    ck "(type Box ^props {^n Int} (message plus1 [self] (+ self/n 1))) " &
       "(fn run [self] (.plus1)) (run (Box ^n 2))", "3"

suite "module references":
  test "all reader and runtime forms share one module table":
    ck "#Ref shared [1 2] " &
       "[(same? #Deref shared ($deref shared)) " &
       " (same? #Deref shared (gene/deref shared))]", "[true true]"
    ck "($ref shared [1 2]) " &
       "[(same? #Deref shared ($deref shared)) " &
       " (same? #Deref shared (gene/deref shared))]", "[true true]"
    ck "#Ref shared [1 2] (fn get_shared [] #Deref shared) " &
       "(same? (get_shared) ($deref shared))", "true"
    ck "(fn get_missing [] " &
       "  (try #Deref missing catch UnknownRef $err/name)) " &
       "(get_missing)", "\"missing\""

  test "reference namespace is separate from lexical bindings":
    ck "(var shared 10) #Ref shared [1 2] " &
       "[shared ($size #Deref shared)]", "[10 2]"

  test "identity-bearing values are shared and scalar values compare by value":
    ck "#Ref shared [1] " &
       "(var a #Deref shared) (var b ($deref shared)) " &
       "(a .set 0 9) [(same? a b) (b .first)]", "[true 9]"
    ck "#Ref answer 42 [#Deref answer ($deref answer)]", "[42 42]"
    ck "#Ref flag true [#Deref flag ($deref flag)]", "[true true]"
    ck "#Ref absent nil [#Deref absent ($deref absent)]", "[nil nil]"
    ck "#Ref skipped nil [#Deref skipped ($deref skipped)]", "[nil nil]"
    ck "#Ref text \"hello\" [#Deref text ($deref text)]",
       "[\"hello\" \"hello\"]"

  test "structural dereferences support forward definitions":
    ck "(var x #Deref shared) #Ref shared [1 2] " &
       "(same? x ($deref shared))", "true"
    ck "(var x #Deref config) ($ref config [3 4]) " &
       "(same? x ($deref config))", "true"
    ck "(var pair [#Deref later #Deref later]) #Ref later [7] " &
       "(same? (pair .first) (pair .last))", "true"
    ck "(type App ^props {^config (List Int)}) " &
       "(var app (App ^config #Deref config)) #Ref config [1 2] " &
       "[(same? app/config ($deref config)) ($size app/config)]",
       "[true 2]"
    expect GeneError:
      discard runStr("(type App ^props {^config (List Int)}) " &
                     "(var app (App ^config #Deref config)) " &
                     "#Ref config [1 \"bad\"]")
    ck "#Ref cycle ($cell #Deref cycle) " &
       "(same? (($deref cycle) .get) ($deref cycle))", "true"
    ck "(macro define_shared [] `#Ref shared [1]) " &
       "(define_shared) (($deref shared) .first)", "1"

  test "runtime errors are typed and initializers can retry after failure":
    ck "(try ($deref missing) " &
       " catch UnknownRef $err/name)", "\"missing\""
    ck "(var pending #Deref later) " &
       "(try pending catch RefNotResolved $err/name) " &
       "#Ref later 1", "1"
    ck "(var holder {^value #Deref later}) " &
       "(var observed (try holder/value " &
       " catch RefNotResolved $err/name)) " &
       "#Ref later 1 observed", "\"later\""
    ck "#Ref once 1 " &
       "(try ($ref once 2) catch RefAlreadyResolved $err/name)",
       "\"once\""
    ck "(var caught (try ($ref circular ($deref circular)) " &
       " catch CircularRefResolution $err/name)) " &
       "($ref circular 1) caught", "\"circular\""
    ck "(try ($ref retry (fail (MatchFault ^_msg \"no\"))) " &
       " catch MatchFault nil) ($ref retry 9) ($deref retry)", "9"

  test "invalid definitions and unresolved completed units fail":
    expect GeneError:
      discard runStr("(fn bad [] ($ref local 1))")
    expect GeneError:
      discard runStr("(var pending #Deref never)")
    expect GeneError:
      discard runStr("(macro leave_pending [] `#Deref never) " &
                     "(leave_pending)")
    expect GeneError:
      discard runStr("(var values (Set #Deref item 1)) " &
                     "#Ref item 1 values")
    expect GeneError:
      discard runStr("(var values (Set #Deref item)) " &
                     "#Ref item [1] values")
    ck "(var caught (try #Ref cycle [#Deref cycle] " &
       " catch InvalidRefDefinition $err/name)) " &
       "($ref cycle 1) caught", "\"cycle\""

suite "gir — disassembly":
  test "prints constants and instructions":
    let dump = compileSource("(+ 1 2)").disassemble()
    check dump.contains("constants:")
    check dump.contains("[0] 1")
    check dump.contains("[1] 2")
    check dump.contains("1: opIntAddConst name=+ const=1")
    check dump.contains("2: opReturn")

  test "prints nested function chunks":
    let dump = compileSource("(fn inc [x] (+ x 1))").disassemble()
    check dump.contains("functions:")
    check dump.contains("[0] inc params=[x]")
    check dump.contains("0: opMakeFn fn=0")
    check dump.contains("1: opNativeFastConst name=+ const=0")

  test "prints typed integer fast ops":
    let dump = compileSource("(fn add [x : Int y : Int] : Int (+ x y))").disassemble()
    check dump.contains("0: opLoadLocalFast slot=0 name=x")
    check dump.contains("1: opLoadLocalFast slot=1 name=y")
    check dump.contains("2: opIntAdd2 name=+")

  test "prints same-scope typed integer recur ops":
    let dump = compileSource(
      "(var fib (fn [n : Int] : Int " &
      "  (if (< n 2) n else (+ (fib (- n 1)) (fib (- n 2))))))").disassemble()
    check dump.contains("opRecur1LocalIntSubImmSameScope slot=0 name=n imm=1")
    check dump.contains("opRecur1LocalIntSubImmSameScope slot=0 name=n imm=2")
    check dump.contains("opReturnIntAdd2 name=+")

  test "a constant base case still returns past the fused add-return":
    # Unlike fib's `n`, a constant base case leaves a jump to the function's
    # return, which the fused add-return must not have replaced.
    let src =
      "(fn ways [n : Int] : Int " &
      "  (if (< n 2) 1 else (+ (ways (- n 1)) (ways (- n 2))))) " &
      "[(ways 0) (ways 1) (ways 5) (ways 10)]"
    check compileSource(src).disassemble().contains("opReturnIntAdd2 name=+")
    ck src, "[1 1 8 89]"

  test "a for body without calls runs inline in its function":
    let dump = compileSource(
      "(fn total [xs] (var t 0) (for x in xs (set t (+ t x))) t)").disassemble()
    check dump.contains("opForInlineBegin")
    check dump.contains("opForInlineNext")
    # An ordinary send is a call whose result cannot hold the iteration's
    # activation, so it now inlines like any other call.
    check compileSource(
      "(fn total [xs] (var t []) (for x in xs (t .push x)) t)"
    ).disassemble().contains("opForInlineBegin")
    # A closure can hold the iteration's activation and keeps the frame loop.
    let framed = compileSource(
      "(fn total [xs] (for x in xs (let f (fn [] x))) nil)").disassemble()
    check not framed.contains("opForInlineBegin")
    check framed.contains("opForEach")
    # A plain field read is a static lookup; a send segment is a call.
    check compileSource(
      "(fn total [rows] (var t 0) (for r in rows (set t (+ t r/amount))) t)"
    ).disassemble().contains("opForInlineBegin")
    check not compileSource(
      "(fn total [rows] (var t 0) (for r in rows (set t (+ t r/.size))) t)"
    ).disassemble().contains("opForInlineBegin")

  test "an inlined for keeps for-loop semantics":
    ck "(fn total [xs] (var t 0) (for x in xs (set t (+ t x))) t) " &
       "[(total [1 2 3]) (total []) (total [5])]", "[6 0 5]"
    # break, continue and return leave the right loop.
    ck "(fn f [xs] (var t 0) " &
       "  (for x in xs (if (== x 3) (break)) (if (== x 1) (continue)) " &
       "    (set t (+ t x))) t) (f [1 2 3 4])", "2"
    ck "(fn find [xs] (for x in xs (if (> x 2) (return x))) nil) " &
       "[(find [1 5 3]) (find [1 2])]", "[5 nil]"
    # Nested loops, a body-local binding, and the loop's value.
    ck "(fn f [xs ys] (var t 0) " &
       "  (for x in xs (for y in ys (let p (* x y)) (set t (+ t p)))) t) " &
       "(f [1 2] [10 20])", "90"
    ck "(fn f [] (for x in [1 2] (+ x 1))) (f)", "nil"
    # The loop variable is block-local: an outer binding of the same name is
    # untouched, and two loops in one function do not collide.
    ck "(fn f [] (var x 100) (var t 0) (for x in [1 2] (set t (+ t x))) " &
       "  (for x in [3] (set t (+ t x))) [x t]) (f)", "[100 6]"
    ck "(fn total [rows] (var t 0) (for r in rows (set t (+ t r/amount))) t) " &
       "(total [{^amount 2} {^amount 3}])", "5"
    ck "(fn f [xs] (var t 0) (for x in xs (if (> x 1) (set t (+ t x)) " &
       "  else (set t (- t 1)))) t) (f [1 2 3])", "4"
    # Map entries are read by the map family; strings iterate characters.
    ck "(fn f [m] (var n 0) (map_for kv in m (set n (+ n 1))) n) (f {^a 1 ^b 2})", "2"
    ck "(fn f [s] (var n 0) (for c in s (set n (+ n 1))) n) (f \"abc\")", "3"

  test "control bodies own declarations, not writes to outer variables":
    let source = """
      (let x 10)
      (var total 0)
      (if true (let x (+ x 2)) (set total x) else (let x 3))
      (if_not false (var x 4) (set total (+ total x)))
      (while true (let x 5) (set total (+ total x)) (break))
      (loop (let x 6) (set total (+ total x)) (break))
      (repeat 2 (let x 1) (set total (+ total x)))
      (do (let grouped 7))
      [x total grouped (if (do (let x 20) true) x) (match [2] when [x] x else 0)]
    """
    for slots in [true, false]:
      check run(compileSource(source, useLocalSlots = slots), newGlobalScope()).print() ==
        "[10 29 7 10 2]"
    check not compileSource("(fn f [b] (if b (let x 1) x else 0))").disassemble().contains("opBlockScope")
    check compileSource("(fn f [b] (if b (let x 1) (fn [] x)))").disassemble().contains("opBlockScope")

  test "match chooses storage independently for each arm":
    let code = compileSource("(match [3] when 1 2 when [x] x else 0)")
    for chunk in [code, cloneCompiledChunk(code)]:
      let plan = chunk.matches[0]
      check plan.clauses[0].borrowScope and plan.elseBorrowsScope
      check not plan.clauses[1].borrowScope
      check run(chunk, newGlobalScope()).print() == "3"
    ck "(fn f [x] (match x when 1 2 else 3)) [(f 1) (f 2)]", "[2 3]"

  test "try declarations remain visible through recovery and cleanup only":
    ck """
      (let x 99)
      (var log [])
      (try
        (var x : Int 1)
        (let y : Int (fail "stop"))
        (let z 3)
        catch Error
          (log .push [x y z])
          (set x 2)
          (let z 4)
        ensure (log .push [x y z]))
      [log x (try y catch Fault "gone")]
    """, "[[[1 nil nil] [2 nil nil]] 99 \"gone\"]"
    ck """
      (var log [])
      (try (try (let x 4) (fail "stop") (let y 5)
        unwind (let x 6) (log .push [x y])
        ensure (log .push [x y])) catch Error nil)
      log
    """, "[[6 nil] [4 nil]]"
    ck "(var log []) (fn f [] (try (let x 1) (return x) (let y 2) " &
       "ensure (log .push [x y]))) [(f) log]", "[1 [[1 nil]]]"
    expect GeneError:
      discard compileSource("(try (let x 1) ensure (set x 2))")

  test "iteration closures share a mutable local only within the same pass":
    ck """
      (var fs [])
      (repeat i in 2
        (var n i)
        (fs .push (fn [] (set n (+ n 1)) n))
        (fs .push (fn [] n)))
      [(fs/0) (fs/0) (fs/1) (fs/3) (fs/2)]
    """, "[1 2 2 1 2]"

  test "a skipped declaration cannot expose the previous iteration's slot":
    expect GeneError:
      discard runStr("(repeat i in 2 (&& (== i 0) (let x 9)) (+ x 1))")
    ck "(fn ^^generator f [] (for n in [1 2] (yield (fn [] n)))) " &
       "(let stream (f)) (let a (stream .next)) (let b (stream .next)) [(a) (b)]", "[1 2]"

  test "a repeat index belongs to its loop, as a for variable does":
    # Two loops in a function or at the top level may reuse an index name.
    ck "(fn f [] (var xs []) (repeat i in 2 (xs .push i)) " &
       "  (repeat i in 3 (xs .push i)) xs) (f)", "[0 1 0 1 2]"
    ck "(var xs []) (repeat i in 2 (xs .push i)) (repeat i in 1 (xs .push i)) xs",
       "[0 1 0]"
    # The index shadows an outer binding for the loop only, `let` included.
    ck "(fn f [] (let i 99) (var t 0) (repeat i in 3 (set t (+ t i))) [i t]) (f)",
       "[99 3]"
    ck "(fn f [] (var i 5) (repeat i in 2 (set i (+ i 10))) i) (f)", "5"
    expect GeneError:
      discard compileSource("(fn f [] (let i 1) (repeat i in 2 nil) (set i 3)) (f)")
    # The index and declarations made by the body both end with the iteration.
    ck "(fn f [] (repeat i in 2 nil) (try i catch Fault \"unbound\")) (f)",
       "\"unbound\""
    ck "(fn f [] (repeat i in 2 (var last i)) (try last catch Fault nil)) (f)", "nil"
    # A captured index belongs to its iteration.
    ck "(fn f [] (var fs []) (repeat i in 3 (fs .push (fn [] i))) " &
       "  [((fs .get 0)) ((fs .get 2))]) (f)", "[0 2]"
    ck "(fn f [] (var t []) (repeat i in 2 (repeat j in 2 (t .push [i j]))) t) (f)",
       "[[0 0] [0 1] [1 0] [1 1]]"
    # A body that reaches names at run time keeps the index visible by name.
    ck "(fn f [] (var t []) (repeat i in 2 (try (t .push i) catch Fault nil)) " &
       "  (repeat i in 1 (try (t .push i) catch Fault nil)) t) (f)", "[0 1 0]"
    ck "(fn f [] (var t []) (macro m [] `i) (repeat i in 2 (t .push (m))) t) (f)",
       "[0 1]"
    ck "(fn f [] (var t []) (repeat i in 2 (t .push (eval (quote i) ^in (env)))) t) (f)",
       "[0 1]"
    ck "(fn f [] (let i 9) (repeat i in 2 (try i catch Fault nil)) i) (f)", "9"
    # Name-resolved code (the REPL, eval) also isolates the index.
    let scope = newGlobalScope()
    discard run(compileSource("(var xs []) (repeat i in 2 (xs .push i))",
      useLocalSlots = false), scope)
    check run(compileSource("(repeat i in 1 (xs .push i)) xs",
      useLocalSlots = false), scope).print() == "[0 1 0]"

  test "a repeat leaves no operand-stack residue":
    # Regression: the count and index bindings stayed on the operand stack. A
    # call whose callee was already pushed then read the count as its callee,
    # and a repeat run inside a loop grew the frame once per iteration.
    ck "($to_str (repeat i in 3 i))", "\"nil\""
    ck "($to_str (repeat 3 \"x\"))", "\"nil\""
    ck "(fn f [a b] [a b]) (f 1 (repeat i in 3 i))", "[1 nil]"
    ck "(fn f [a] a) ($to_str (f (repeat i in 2 \"x\")))", "\"nil\""
    ck "(fn f [a] a) (f (repeat i in 3 i))", "nil"
    ck "(fn f [a] a) (f (repeat 2 \"x\"))", "nil"
    # The loop's effects still run before the call that consumes its nil.
    ck "(var t 0) (fn f [a b] [a b]) " &
       "(f (repeat i in 3 (set t (+ t i))) (repeat j in 2 (set t (+ t 10)))) t",
       "23"
    # Each prologue binding is popped, not left for the enclosing call.
    let chunk = compileSource("(repeat i in 2 nil)")
    var sawLimit = false
    var sawIndex = false
    for i, inst in chunk.instructions:
      case inst.op
      of opRedefineLocal:
        if inst.name.contains("repeat_limit"):
          check i + 1 < chunk.instructions.len
          check chunk.instructions[i + 1].op == opPop
          sawLimit = true
        # The visible index is initialized on each iteration, not just once.
        if inst.name.endsWith(":i"):
          check i + 1 < chunk.instructions.len
          check chunk.instructions[i + 1].op == opPop
          sawIndex = true
      else: discard
    check sawLimit
    check sawIndex

  test "an inlined for starts each item without the body's bindings":
    # A frame loop runs each item in a fresh scope, so a binding the body made
    # for one item is undefined for the next, after a continue, and on the
    # loop's next run. Outside an if arm, the outer binding wins.
    let dump = compileSource(
      "(fn f [] (var t 0) (for x in [1 2] (if (== x 1) (let y 10)) " &
      "  (set t (+ t y))) t)").disassemble()
    check dump.contains("opForInlineBegin")
    check dump.contains("clears=1")
    ck "(fn f [] (var t 0) " &
       "  (for x in [1 2] (if (== x 1) (let y 10)) (set t (+ t y))) t) " &
       "(fn g [] (var t 0) " &
       "  (for x in [1 2 3] (if (== x 1) (let y 10) (continue)) " &
       "    (set t (+ t y))) t) " &
       "(fn h [] (var y 1) (var t 0) " &
       "  (for x in [1 2] (if (== x 1) (let y 10)) (set t (+ t y))) t) " &
       "(fn k [] (var i 0) (var t 0) " &
       "  (while (< i 2) (for x in [1] (if (== i 0) (let y 10)) " &
       "    (set t (+ t y))) (set i (+ i 1))) t) " &
       "(fn m [] (var t 0) " &
       "  (for x in [1 2] (for z in [1 2] (if (== z 1) (let p (* x 10))) " &
       "    (set t (+ t p)))) t) " &
       "(fn n [] (var t 0) " &
       "  (for x in [1 2] (var i 0) (while (< i 2) " &
       "    (if (&& (== x 1) (== i 0)) (let w 5)) (set t (+ t w)) " &
       "    (set i (+ i 1)))) t) " &
       "(fn s [] (var t 0) " &
       "  (for x in [1 2] (if (== x 1) (var y 0)) (set y 5) (set t (+ t y))) t) " &
       "[(try (f) catch Fault $err/.message) (try (g) catch Fault $err/.message) " &
       " (try (h) catch Fault $err/.message) (try (k) catch Fault $err/.message) " &
       " (try (m) catch Fault $err/.message) (try (n) catch Fault $err/.message) " &
       " (try (s) catch Fault $err/.message)]",
       "[\"undefined symbol: y\" \"undefined symbol: y\" " &
       "2 \"undefined symbol: y\" " &
       "\"undefined symbol: p\" \"undefined symbol: w\" " &
       "\"set of undefined symbol: y\"]"
    # A binding each item makes before using it still works on every item.
    ck "(fn f [] (var t 0) " &
       "  (for x in [1 2 3] (let p (* x 2)) (var q (+ p 1)) (set t (+ t q))) t) " &
       "(f)", "15"

  test "an inlined for over a stream still closes it on break":
    ck "(var closed false) " &
       "(fn ^^generator items [] (try (yield 1) (yield 2) ensure (set closed true))) " &
       "(fn first [] (var seen 0) (for x in (items) (set seen x) (break)) seen) " &
       "[(first) closed]", "[1 true]"
    ck "(fn f [n] (var t 0) (for i in ($range 0 n) (set t (+ t i))) t) (f 4)", "6"

  test "a for body that cannot run inline leaves no stale call sites":
    # A rejected inline form must not leave call-site nodes behind at
    # instruction indexes the frame loop and later code reuse.
    let chunk = compileSource(
      "(fn g [] 1) " &
      "(fn f [xs] (var t 0) (for x in xs (set t (+ t x 1))) (g) (g)) " &
      "(fn h [xs] (var t 0) (for x in xs (set t (+ t x))) [(g) (g)])")
    for fn in chunk.functions:
      for at, site in fn.chunk.callSites:
        check at < fn.chunk.instructions.len
        let op = fn.chunk.instructions[at].op
        check ($op).startsWith("opCall") or op in {opSyntaxCall, opInvokeRuntimeMacro}
    ck "(fn g [] 1) (fn f [xs] (var t 0) (for x in xs (set t (+ t x 1))) (+ t (g))) " &
       "(f [1 2])", "6"

  test "an inlined for round-trips through GIR":
    let chunk = compileSource(
      "(fn total [xs] (var t 0) (for x in xs (let d (* x 2)) (set t (+ t d))) t)")
    let iface = CompileNamespaceInterface(
      entries: initTable[string, CompileInterfaceEntry]())
    let artifact = ExecutableGir(entryIdentity: "test/module",
      modules: @[CompiledModule(identity: "test/module", chunk: chunk,
        macroExports: initTable[string, MacroDef](), syntaxFnExports: @[],
        compileInterface: iface)])
    let decoded = decodeExecutableGir(encodeExecutableGir(artifact))
    let dump = decoded.modules[0].chunk.functions[0].chunk.disassemble()
    check dump.contains("opForInlineNext")
    check dump.contains("clears=1")
    # The bindings it clears must be the slots after the loop variable's.
    for inst in chunk.functions[0].chunk.instructions.mitems:
      if inst.op == opForInlineNext:
        inst.names = @["t"]
    expect ValueError:
      discard decodeExecutableGir(encodeExecutableGir(artifact))

  test "runs same-scope tail recursion through recur ops":
    let src =
      "(var countdown (fn [n] (if (< n 1) n else (countdown (- n 1))))) " &
      "(countdown 128)"
    let dump = compileSource(src).disassemble()
    check dump.contains("opRecur1LocalIntSubImmSameScope slot=0 name=n imm=1")
    check dump.contains("8: opReturn")
    ck src, "0"

  test "runs simple tail-call wrappers":
    let src =
      "(var id (fn [x] x)) " &
      "(var wrap (fn [x] (id x))) " &
      "(wrap 9)"
    let dump = compileSource(src).disassemble()
    check dump.contains("opCallParentLocal1 slot=0 name=id argc=1")
    check dump.contains("2: opReturn")
    ck src, "9"

  test "prints direct local zero-arg calls":
    let dump = compileSource("(var call_once (fn [] nil)) (call_once)").disassemble()
    check dump.contains("opCallLocal0 slot=0 name=call_once argc=0")
    let parentDump = compileSource(
      "(var call_once (fn [] nil)) ((fn [] (call_once)))").disassemble()
    check parentDump.contains("opCallParentLocal0 slot=0 name=call_once argc=0")
    let outerDump = compileSource(
      "(var call_once (fn [] nil)) ((fn [] ((fn [] (call_once)))))").disassemble()
    check outerDump.contains("opCallOuterLocal0 depth=2 slot=0 name=call_once argc=0")

  test "prints direct local multi-arg calls":
    let dump = compileSource(
      "(var call_four (fn [a b c d] nil)) (call_four 1 2 3 4)").disassemble()
    check dump.contains("opCallLocalN slot=0 name=call_four argc=4")
    let globalDump = compileSource("(call_four 1 2 3 4)").disassemble()
    check globalDump.contains("opLoadName name=call_four")
    check not globalDump.contains("opSyntaxGuard")
    check globalDump.contains("opCall argc=4")

suite "vm — literals and self-evaluation":
  test "scalars evaluate to themselves":
    ck "42", "42"
    ck "3.5", "3.5"
    ck "\"hi\"", "\"hi\""
    ck "true", "true"
    ck "nil", "nil"
    ck "'a'", "'a'"
  test "empty program is nil":
    ck "", "nil"
  test "vector evaluates its elements":
    ck "[1 (+ 1 2) 3]", "[1 3 3]"
  test "value-position spread flattens lists and nodes":
    ck "(var xs [2 3]) (+ 1 xs... 4)", "10"
    ck "(var xs [2 3]) [1 xs... 4]", "[1 2 3 4]"
    ck "(var xs #[2 3]) #[1 xs...]", "#[1 2 3]"
    ck "(var n (quote (pair 2 3))) [1 n... 4]", "[1 2 3 4]"
    ck "(var xs [[2 3]]) [1 xs/0... 4]", "[1 2 3 4]"
    ck "(let xs [2 3]) ([1 2] => + xs... -> $into [])", "[6 7]"
    ck "(let a {^b [2 3]}) [(+ a/b...) a/b]", "[5 [2 3]]"
    ck "(let a {^b [2 3]}) `[1 %a/b... 4]", "[1 2 3 4]"
    ck "[1 [2 3]... 4]", "[1 2 3 4]"
    ck "(var f (fn [x ^scale, ys...] [x scale ys])) " &
       "(f ^scale 9 [1 2]... 3)",
       "[1 9 [2 3]]"
    expect GeneError:
      discard runStr("(var x 1) (+ x...)")
    expect GeneError:
      discard runStr("(+ ... [1])")
  test "map evaluates its values":
    ck "{^a (+ 1 1) ^b 3}", "{^a 2 ^b 3}"
  test "general map evaluates keys and values":
    ck "(var k \"a\") ({{k : (+ 1 2)}} .get \"a\")", "3"
    ck "{{\"a\" : 1 \"a\" : 2}}", "{{\"a\" : 2}}"
    ck "{{\"a\" : 1 \"a\" : nil}}", "{{\"a\" : nil}}"
    expect GeneError:
      discard runStr("{{[1] : 2}}")
  test "set constructor deduplicates hash-stable values":
    ck "(Set 1 2 1)", "(Set 1 2)"
    ck "($set_has? (Set \"a\" \"b\") \"b\")", "true"
    ck "($size (Set 1 2 1))", "2"
    expect GeneError:
      discard runStr("(Set [1])")
    ck "(Set #[1])", "(Set #[1])"
  test "bulk Sets preserve order and distinguish integer, symbol and string keys":
    ck """(let keys [])
          (repeat i in 40 (keys .push (// i 5)))
          (keys .push (quote x))
          (let s (Set keys...))
          (keys .push "x")
          (let mixed (Set keys...))
          [(s .into []) ($set_has? s 0) (s .contains? 5)
           ($set_has? s (quote x)) (s .contains? "x") (mixed .contains? "x")
           (try ($set_has? s []) catch TypeFault true)]""",
       "[[0 1 2 3 4 x] true false true false true true]"
  test "copies retain the index for large immediate Sets":
    let copies = runStr("""(let keys [])
                           (repeat i in 40 (keys .push i))
                           (let s (Set keys...))
                           [s ($freeze_shallow s) ($freeze s) ($thaw s)
                            ($filter s (fn [item] true))]""")
    for copy in copies.listItems:
      var found = false
      check copy.setItems.len == 40
      check copy.setItems[0].intVal == 0
      check copy.setItems[^1].intVal == 39
      check copy.tryImmediateSetContains(newInt(32), found)
      check found
      check copy.tryImmediateSetContains(newInt(40), found)
      check not found

  test "the index cutoff uses distinct keys":
    let deduplicated = runStr("""(let keys [])
                                  (repeat i in 40 (keys .push (// i 5)))
                                  (Set keys...)""")
    var found = false
    check deduplicated.setItems.len == 5
    check not deduplicated.tryImmediateSetContains(newInt(4), found)
    check equal(deduplicated, runStr("(Set 0 1 2 3 4)"))

  test "bytes literals are self-evaluating":
    ck "[#B#01000001 #B16#4869 #B64#SGk=]",
       "[#B16#41 #B16#4869 #B16#4869]"
  test "regex literals and constructor are self-evaluating":
    ck "[#\"\\d+\" (Regex \"\\\\d+\") (Regex ^flags \"mi\" \"abc\")]",
       "[#\"\\d+\" #\"\\d+\" #\"abc\"im]"
    ck "((fn [r : Regex] true) #\"x\")", "true"
  test "regex match returns a typed Match node":
    ck "(var m (#\"(?<word>\\w+)-(\\d+)\" .match \"ab-12 zz\")) " &
       "[m/text m/groups (m/named .get \"word\") m/start m/end]",
       "[\"ab-12\" #[\"ab\" \"12\"] \"ab\" 0 5]"
    ck "(#\"z+\" .match \"abc\")", "nil"
  test "regex find_all returns a stream":
    ck "(var xs ($into (#\"\\d+\" .find_all \"a12b3\") [])) " &
       "[xs/0/text xs/0/start xs/0/end xs/1/text xs/1/start xs/1/end]",
       "[\"12\" 1 3 \"3\" 4 5]"
  test "regex omitted captures stay nil while matched empty captures stay empty":
    ck "(var m (#\"(?<first>a)(?<last>b)?\" .match \"a\")) " &
       "[m/groups (m/named .get \"last\")]",
       "[#[\"a\" nil] nil]"
    ck "(var m (#\"()(b)?\" .match \"a\")) m/groups", "#[\"\" nil]"
    ck "(var xs ($into (#\"(a)(b)?\" .find_all \"a ab\") [])) " &
       "[xs/0/groups xs/1/groups]", "[#[\"a\" nil] #[\"a\" \"b\"]]"
    ck "(#\"(a)(b)?\" .replace_all \"a ab\" \"\\\\2\")", "\" b\""
  test "regex replace and split":
    ck "(#\"(\\w+)=(\\d+)\" .replace \"a=1 b=22\" \"\\\\2/\\\\1\")",
       "\"1/a b=22\""
    ck "(#\"(\\w+)=(?<n>\\d+)\" .replace_all \"a=1 b=22\" \"\\\\k<n>\")",
       "\"1 22\""
    ck "(#\"\\s*,\\s*\" .split \"a, b,c\")", "[\"a\" \"b\" \"c\"]"
  test "map and node storage keeps nil props":
    ck "{^a nil ^b 1}", "{^a nil ^b 1}"
    ck "(quote (x ^a nil ^b 1 @m nil @n 2))", "(x @m nil @n 2 ^a nil ^b 1)"
  test "quote suppresses evaluation":
    ck "(quote (+ 1 2))", "(+ 1 2)"
    ck "(quote (.f a))", "(.f a)"

suite "vm — strings and interpolation":
  test "to_str converts values to display text":
    ck "[($to_str \"Ada\") ($to_str (quote (user ^name \"Ada\")))]",
       "[\"Ada\" \"(user ^name \\\"Ada\\\")\"]"

  test "strings iterate explicitly by chars and bytes":
    ck "[($chars \"Aé\") ($bytes \"Aé\")]", "[['A' 'é'] [65 195 169]]"
    ck "(try ($chars 1) catch Fault $err/.message)", "\"chars expects a Str\""
    ck "(try ($bytes) catch Fault $err/.message)",
       "\"bytes expects 1 argument, got 0\""

  test "graphemes group combining scalars":
    let s = "e\u0301x"
    ck "(var s \"" & s & "\") [($chars s) ($graphemes s) ($bytes s)]",
       "[['e' '\u0301' 'x'] [\"e\u0301\" \"x\"] [101 204 129 120]]"
    ck "(try ($graphemes 1) catch Fault $err/.message)",
       "\"graphemes expects a Str\""

  test "to_str is an ordinary variadic callable":
    ck "(var concat $to_str) (concat \"name=\" \"Ada\" \" score=\" 10)",
       "\"name=Ada score=10\""
    ck "[($to_str) (gene/to_str \"a\" 1 true nil nil) " &
       " (same? $to_str gene/to_str)]", "[\"\" \"a1truenilnil\" true]"

  test "bare dollar has no builtin behavior and accepts an ordinary binding":
    expect GeneError:
      discard run(compileSource("($ 1 2)"), newGlobalScope())
    ck "(let $ (fn [a b] (- a b))) ($ 9 4)", "5"

  test "interpolated strings execute through gene/to_str":
    ck "(var name \"Ada\") $\"hello ${name}\"", "\"hello Ada\""
    ck "(var name \"Ada\") $\"\"\"hello \"${name}\\\"\"\"\"",
       "\"hello \\\"Ada\\\"\""
    ck "$\"sum = $(+ 1 2)\"", "\"sum = 3\""
    ck "$\"\"", "\"\""

suite "vm — quasiquote templates":
  test "quasiquote evaluates unquoted body values":
    ck "(var name \"Ada\") `(hello %name)", "(hello \"Ada\")"

  test "quasiquote evaluates unquoted heads, props, and map values":
    ck "(var h (quote button)) (var cls \"primary\") " &
       "`(%h ^class %cls {^label %cls})",
       "(button ^class \"primary\" {^label \"primary\"})"
  test "quasiquote keeps nil props and map entries":
    ck "(var skip nil) `(x ^a %skip ^b 1 {^a %skip ^b 1})",
       "(x ^a nil ^b 1 {^a nil ^b 1})"

  test "nested quasiquote preserves inner unquote depth":
    ck "(var x 1) `(outer `(inner %x) %x)",
       "(outer (quasiquote (inner (unquote x))) 1)"

  test "quasiquote splices list values into node bodies":
    ck "(var xs [1 2]) `(items %xs... 3)", "(items 1 2 3)"

  test "quasiquote splices map and node anatomy into nodes":
    ck "(var attrs {^class \"red\" ^id \"x\"}) `(div %attrs... \"hi\")",
       "(div ^class \"red\" ^id \"x\" \"hi\")"
    ck "(var child (quote (span ^role \"item\" \"a\" \"b\"))) `(div %child...)",
       "(div ^role \"item\" \"a\" \"b\")"

  test "quasiquote splices list values into list literals":
    ck "(var xs [1 2]) `[(unquote (... xs)) 3]", "[1 2 3]"

  test "vector unquote spellings evaluate and splice through nested containers":
    ck "(let x 5) (let xs [6 7]) `[1 %x %xs... 9]", "[1 5 6 7 9]"
    ck "(let x 5) `#{^items #[%x]}", "#{^items #[5]}"
    ck "(let x 5) `[1 `[2 %x] %x]",
       "[1 (quasiquote [2 (unquote x)]) 5]"
    ck "(let a 1) (match [1 2] when [%a b] b when _ \"no\")", "2"
    ck "(let a 3) (match [1 2] when [%a b] b when _ \"no\")", "\"no\""

  test "nested quasiquote preserves inner splice depth":
    ck "(var xs [1 2]) `(outer `(inner %xs...))",
       "(outer (quasiquote (inner (unquote xs...))))"

  test "quasiquote rejects scalar splices":
    expect GeneError: discard runStr("(var x 1) `(items %x...)")

  test "eval executes generated template nodes":
    ck "(var x 7) (var t `(+ %x 5)) (eval t ^in (env))", "12"

  test "malformed template forms are compile errors":
    expect GeneError: discard compileSource("(quasiquote)")
    expect GeneError: discard compileSource("(quasiquote (unquote))")

suite "vm — macros":
  test "cached macro bodies evaluate fresh syntax arguments and lexical definitions":
    ck "(macro emit [x] `(+ %x 1)) [(emit 2) (emit 8) (emit 2)]", "[3 9 3]"
    ck "(fn helper [x] `(+ %x 1)) (macro emit [x] (helper x)) " &
       "[(emit 2) (emit 8) (emit 2)]", "[3 9 3]"
    ck "(ns first (fn helper [x] `(+ %x 1)) " &
       "(macro emit [x] (helper x))) " &
       "(ns second (fn helper [x] `(* %x 2)) " &
       "(macro emit [x] (helper x))) " &
       "[(first/emit 3) (second/emit 3) (first/emit 7) (second/emit 7)]",
       "[4 6 8 14]"

  test "runtime compiler preparations remain inert across artifact round trips":
    let source = "(fn work [n] (macro emit [x] `(+ %x n)) (emit 3)) " &
      "[(work 2) (work 8)]"
    let compiled = compileSource(source)
    check run(compiled, newGlobalScope()).print() == "[5 11]"
    check run(cloneCompiledChunk(compiled), newGlobalScope()).print() == "[5 11]"
    let module = CompiledModule(identity: "app::entry", chunk: compiled,
      compileInterface: buildCompileInterface(readAll(source)))
    check run(cloneModuleExecutionTemplate(module).chunk, newGlobalScope()).print() == "[5 11]"

  test "local macro bodies expand against each live function invocation":
    ck "(let n 100) (fn f [n] (macro m [] (+ n 1)) (m)) [(f 2) (f 9)]", "[3 10]"
    ck "(fn f [n] (macro m [] n) (set n (+ n 1)) (m)) (f 2)", "3"
    ck "(fn f [n] (macro computed [] (+ n 1)) (macro emitted [] `(+ n 1)) " &
       "(fn caller [n] [(computed) (emitted)]) (caller 100)) " &
       "[(f 2) (f 9)]", "[[3 101] [10 101]]"

  test "local macro expansion follows runtime branches and repeated calls":
    ck "(fn f [] (var calls 0) (macro m [] (set calls (+ calls 1)) calls) " &
       "(if false (m)) [(m) (m) calls]) (f)", "[1 2 2]"
    ck "(fn f [n] (macro add [value] `(+ %value %n)) " &
       "(let value 40) (add value)) (f 2)", "42"

  test "runtime macro results retain caller mutation return and loop targets":
    ck "(fn f [n] (macro update [] `(set n (+ n 1))) (update) n) (f 2)", "3"
    ck "(fn f [n] (macro finish [] `(do (let local 7) (return (+ n local)))) " &
       "(finish) 99) (f 2)", "9"
    ck "(fn f [] (var n 0) (macro stop [] (if (== n 2) `(break) else nil)) " &
       "(repeat i in 5 (set n (+ n 1)) (stop)) n) (f)", "2"

  test "runtime macro environments retain definition values after the function returns":
    ck "(fn make [n] (macro body [] n) (macro emitted [] `n) (env)) " &
       "(let saved (make 2)) (let n 100) " &
       "(eval (quote [(body) (emitted)]) ^in saved)", "[2 100]"
    ck "(fn capture! [] (caller_env .snapshot [\"body\"])) " &
       "(fn make [n] (macro body [] n) (capture!)) " &
       "(let saved (make 7)) (eval (quote (body)) ^in saved)", "7"

  test "runtime macros keep syntax matching defaults and suspension":
    ck "(fn f [n] (macro m [x = `%n] x) (m)) (f 7)", "7"
    ck "(fn f [n] (macro m [[a b] ^extra:c] `(+ %a %b %c n)) " &
       "(m [1 2] ^extra 3)) (f 4)", "10"
    ck "(fn f [n] (macro m [] (await (spawn (+ n 1)))) (m)) (f 2)", "3"
    ck "(fn ^^generator f [n] (macro emit [] `(yield n)) (emit)) ($into (f 2) [])", "[2]"

  test "runtime macro definitions retain identity through GIR cloning and namespaces":
    let source = "(fn f [n] (macro m [] (+ n 1)) (m)) [(f 2) (f 9)]"
    check run(cloneCompiledChunk(compileSource(source)), newGlobalScope()).print() == "[3 10]"
    ck "(fn f [n] (ns tools (macro m [] (+ n 1))) (tools/m)) " &
       "[(f 2) (f 9)]", "[3 10]"
    let pipeline = "(fn pair [a b] [a b]) (fn f [n] (macro slot [] `_) " &
      "(n -> pair 0 (slot))) (f 7)"
    check run(cloneCompiledChunk(compileSource(pipeline)), newGlobalScope()).print() == "[0 7]"

  test "runtime pipeline macros classify slots after their bodies execute":
    ck "(fn pair [a b] [a b]) (fn f [n] (macro slot [] `_) " &
       "(n -> pair 0 (slot))) (f 7)", "[0 7]"
    ck "(fn pair [a b] [a b]) (fn f [n] (macro slot [] (await (spawn `_))) " &
       "(n -> pair 0 (slot))) (f 7)", "[0 7]"
    ck "(fn pair [a b] [a b]) (fn f [n] (macro slot [] `_) " &
       "(macro next [] `(slot)) (n -> pair 0 (next))) (f 7)", "[0 7]"
    ck "(fn triple [a b c] [a b c]) (fn f [n] " &
       "(macro local [] `(do (let n 1) n)) (0 -> triple (local) n)) (f 100)",
       "[0 1 100]"
    ck "(fn f [n] (macro stages [] `(1 -> + n)) " &
       "(stages) (stages)) (f 2)", "3"

  test "runtime macro recursion is bounded within an expansion":
    ck "(fn f [] (macro again [] `(again)) " &
       "(try (again) catch Fault ($str/contains? $err/.message \"expansion depth\"))) (f)", "true"

  test "runtime macro mutation invalidates caller value and capture assumptions":
    ck "(fn f [] (var n 1) (let read_n (fn [] n)) " &
       "(macro change [] `(set n 7)) (change) [(read_n) n]) (f)", "[7 7]"
    ck "(fn f [] (var g (fn [] 1)) (macro change [] `(set g (fn [] 7))) " &
       "(change) (g)) (f)", "7"
    ck "(fn f [+] (macro m [] `(+ 1 2)) (m)) (f (fn [a b] (* a b)))", "2"
    ck "(fn f [+] (macro m [] `(fn [a : Int b : Int] : Int (+ a b))) " &
       "((m) 2 3)) (f (fn [a b] (* a b)))", "6"

  test "runtime macro syntax errors retain call and definition locations":
    let source = "(fn f []\n  (macro broken [] `(let))\n  (broken))\n(f)"
    var failed = false
    try:
      discard run(compileSource(source, sourceName = "runtime_macro.gene"), newGlobalScope())
    except GeneError as error:
      failed = true
      check "macro 'broken' expanded at runtime_macro.gene:3" in error.msg
      check "defined at runtime_macro.gene:2" in error.msg
    check failed

  test "runtime macros preserve per-iteration binding lifetimes":
    ck "(var saved []) (repeat n in 3 (macro m [] n) " &
       "(saved .push (fn [] (m)))) [(saved/0) (saved/1) (saved/2)]",
       "[0 1 2]"
    ck "(var saved []) (repeat n in 3 (do ^^macro_result (let value n) " &
       "(macro m [] value) (saved .push (fn [] (m))))) " &
       "[(saved/0) (saved/1) (saved/2)]",
       "[0 1 2]"
    ck "(fn f [n] (try (macro m [] n) (m) ensure nil)) [(f 3) (f 8)]", "[3 8]"

  test "namespace macros are callable in their defining unit":
    ck "(ns tools (macro thrice [x] `(+ %x %x %x))) " &
       "(tools/thrice 3)", "9"
    ck "(ns tools (ns nested (macro twice [x] `(+ %x %x)))) " &
       "(tools/nested/twice 3)", "6"
    ck "(ns tools (macro twice [x] `(+ %x %x))) " &
       "(fn f [tools] (tools/twice 3)) " &
       "[(f {^twice (fn [x] (* x 10))}) (tools/twice 3)]", "[30 6]"

  test "eval uses the selected environment's macro context":
    ck "(macro twice [x] `(+ %x %x)) " &
       "(eval (quote (twice 3)) ^in (env))", "6"
    ck "(fn run! [form] (eval form ^in caller_env)) " &
       "(fn f [] (macro twice [x] `(+ %x %x)) (run! (twice 3))) (f)", "6"
    ck "(macro twice [x] `(+ %x %x)) " &
       "(fn f [twice] (eval (quote (twice 3)) ^in (env ^bindings {^twice twice}))) " &
       "(f (fn [x] (* x 10)))", "30"
    ck "(macro twice [x] `(+ %x %x)) " &
       "(fn capture! [] (caller_env .snapshot [\"twice\"])) " &
       "(let saved (capture!)) (eval (quote (twice 3)) ^in saved)", "6"
    ck "(macro twice [x] `(+ %x %x)) " &
       "(fn capture! [] (caller_env .snapshot [])) " &
       "(let saved (capture!)) " &
       "(try (eval (quote (twice 3)) ^in saved) catch Fault \"isolated\")", "\"isolated\""
    ck "(macro identity [x] `%x) " &
       "(fn f [] (try (eval (quote (identity (return 7))) ^in (env)) " &
       "catch CompileError \"no-target\")) (f)", "\"no-target\""
    ck "(macro twice [x] `(+ %x %x)) " &
       "(fn capture! [] (caller_env .snapshot [])) " &
       "(let closed (capture!)) (let child (closed .extend {^x 1})) " &
       "(try (eval (quote (twice 3)) ^in child) catch Fault \"isolated\")", "\"isolated\""

  test "Env macro metadata cannot hide borrowed caller authority":
    let scope = newGlobalScope()
    let borrowed = newCallerEnv(scope)
    let context = MacroBindings()
    context.definitions["hidden"] = MacroDef(body: @[borrowed])
    let environment = newEnv(initTable[string, Value]())
    environment.setEnvCompilerMacros(context)
    scope.define("metadata_env", environment)
    try:
      expect GeneError:
        discard run(compileSource("($cell metadata_env)"), scope)
    finally:
      environment.setEnvCompilerMacros(nil)

  test "borrowed authority scan reaches cyclic graphs beyond inline visitation":
    let scope = newGlobalScope()
    let borrowed = newCallerEnv(scope)
    var nodes: seq[Value]
    for i in 0 ..< 40:
      nodes.add newList(@[newStr("ordinary leaf"), newInt(i)])
    for i in 0 ..< nodes.high:
      nodes[i].pushListItem(nodes[i + 1])
    nodes[^1].pushListItem(nodes[0])
    try:
      # A legal cycle terminates; revisiting it must not hide a later sibling.
      requireNativeRootable(nodes[0])
      let hidden = newMap()
      hidden.putMapEntry("hidden", borrowed)
      nodes[^1].pushListItem(hidden)
      expect GeneError:
        requireNativeRootable(nodes[0])
    finally:
      nodes[^1].setListItem(2, NIL)

  test "for activations preserve bindings snapshots and exits":
    ck "(fn run [] (var total 0) (for x in [1 2 3] " &
       "(var local x) (set local (+ local 10)) (set total (+ total local))) total) (run)", "36"
    ck "(fn capture! [] (caller_env .snapshot [\"x\"])) " &
       "(var snapshots []) (for x in [1 2 3] (snapshots .push (capture!))) " &
       "[(eval (quote x) ^in snapshots/0) (eval (quote x) ^in snapshots/1) " &
       " (eval (quote x) ^in snapshots/2)]", "[1 2 3]"
    ck "(var total 0) (for _ in [1 2 3] (set total (+ total 1))) total", "3"
    ck "(var total 0) (for [a b] in [[1 2] [3 4]] " &
       "(set total (+ total a b))) total", "10"
    ck "(fn run [] (var total 0) (for x in [1 2 3 4] " &
       "(if (== x 2) (continue)) (if (== x 4) (break)) " &
       "(set total (+ total x))) total) (run)", "4"
    ck "(fn run [] (for x in [1 2 3] (if (== x 2) (return x))) 9) (run)", "2"
    ck "(var hs []) (for x in [1 2 3] " &
       "(var y x) (hs .push (fn [] (set y (+ y 1)) y))) " &
       "[(hs/0) (hs/1) (hs/2) (hs/0)]", "[2 3 4 3]"

  test "native retention overrides the compiler's iteration reuse proof":
    let scope = newGlobalScope()
    scope.define("retain_iteration", newNativeCallFn("retain_iteration", retainIterationScope))
    let chunk = compileSource("(for item in [1 2 3] (retain_iteration))")
    check chunk.forLoops[0].reuseScope
    retainedIterationScopes.setLen(0)
    try:
      discard run(chunk, scope)
      check retainedIterationScopes.len == 3
      for i, retained in retainedIterationScopes:
        check retained.lookup("item") == newInt(i + 1)
    finally:
      retainedIterationScopes.setLen(0)

  test "escaping closed snapshots retain helpers and their selected macros":
    ck "(fn capture! [] (caller_env .snapshot [\"helper\" \"twice\"])) " &
       "(fn make [] (let offset 40) (fn helper [x] (+ offset x)) " &
       "(macro twice [x] `(+ %x %x)) (capture!)) " &
       "(let saved (make)) (let hidden 99) " &
       "(eval (quote [(helper 2) (twice 3) " &
       "(try hidden catch Fault \"isolated\")]) ^in saved)", "[42 6 \"isolated\"]"

  test "compiled macro environments survive deterministic artifact cloning":
    let source = "(macro twice [x] `(+ %x %x)) " &
      "(eval (quote (twice 3)) ^in (env))"
    let first = compileSource(source, "macro_artifact.gene")
    let second = compileSource(source, "macro_artifact.gene")
    let firstArtifact = ExecutableGir(entryIdentity: "app::entry",
      modules: @[CompiledModule(identity: "app::entry", chunk: first,
        compileInterface: buildCompileInterface(readAll(source)))])
    let secondArtifact = ExecutableGir(entryIdentity: "app::entry",
      modules: @[CompiledModule(identity: "app::entry", chunk: second,
        compileInterface: buildCompileInterface(readAll(source)))])
    check encodeExecutableGir(firstArtifact) == encodeExecutableGir(secondArtifact)
    check run(cloneCompiledChunk(first), newGlobalScope()).print() == "6"

  test "macro artifacts preserve shared definitions without recursive duplication":
    var source = ""
    for i in 0 ..< 30:
      source.add "(macro m" & $i & " [] " & $i & ") "
    source.add "(eval (quote [(m0) (m29)]) ^in (env))"
    let compiled = compileSource(source, "macro_graph.gene")
    let artifact = ExecutableGir(entryIdentity: "app::entry",
      modules: @[CompiledModule(identity: "app::entry", chunk: compiled,
        compileInterface: buildCompileInterface(readAll(source)))])
    let encoded = encodeExecutableGir(artifact)
    check encoded.len < 200_000
    let decoded = decodeExecutableGir(encoded).modules[0].chunk
    let definitions = decoded.finalMacroContext.definitions
    check definitions["m29"].lexicalMacros["m0"] == definitions["m0"]
    check definitions["m29"].context == definitions["m0"].context
    check run(decoded, newGlobalScope()).print() == "[0 29]"
    ck "(macro value [x = `(quote default)] `%x) " &
       "[(value) (value 7)]", "[default 7]"

  test "REPL macros commit after compilation and survive runtime failures":
    var lines = @[
      "(fn helper [x] (* x 10))",
      "(macro scaled [x] (helper x))",
      "(scaled 3)",
      "(macro discarded [] 1) (let)",
      "(try (discarded) catch Fault \"missing\")",
      "(macro retained [] 42) (var persisted 1) missing",
      "[(retained) persisted (scaled 3)]",
      "(fn call_it [scaled] (scaled 3))",
      "(call_it (fn [x] (+ x 1)))",
      ":quit"]
    var index = 0
    var output = ""
    var errors = ""
    let reader = proc(line: var string): bool =
      if index >= lines.len: return false
      line = lines[index]
      inc index
      true
    let writeOut = proc(text: string) = output.add text
    let writeErr = proc(text: string) = errors.add text
    check runReplSession(newGlobalScope(), reader, writeOut, writeErr) == 0
    check "30\n" in output
    check "\"missing\"\n" in output
    check "[42 1 30]\n" in output
    check output.endsWith("4\n")
    check "requires a name" in errors

  test "marked results confine bindings and retain ordinary shadowing":
    ck "(let tmp 100) (macro add_one [value] " &
       "`(do (let tmp 1) (+ tmp %value))) " &
       "[(add_one tmp) tmp]", "[2 100]"
    ck "(macro with_value [name value body...] " &
       "`(do (let %name %value) %body...)) " &
       "[(with_value answer 42 (* answer 2)) " &
       " (try answer catch Fault \"hidden\")]", "[84 \"hidden\"]"
    ck "[(do ^^macro_result (let x 1) x) " &
       " (do ^^macro_result (let x 2) x) " &
       " (try x catch Fault \"hidden\")]", "[1 2 \"hidden\"]"
    ck "(do ^!macro_result (let x 1)) " &
       "(do ^macro_result 7 (let y 2)) (+ x y)", "3"
    ck "(macro identity [x] `%x) " &
       "[(identity [(let inside 1) inside]) " &
       " (try inside catch Fault \"hidden\")]", "[[1 1] \"hidden\"]"

  test "binding-only macro scopes retain direct caller local slots":
    let chunk = compileSource("(macro add [value] " &
      "`(do (let one 1) (+ %value one))) " &
      "(fn f [x : Int] (add x))")
    let function = chunk.functions[0]
    check function.chunk.subchunks.len == 0
    var sawDirect = false
    for instruction in function.chunk.instructions:
      if instruction.op == opLoadLocalFast and instruction.intArg == 0:
        sawDirect = true
      check instruction.op != opLoadOuterLocal
    check sawDirect

  test "internal block slot labels cannot capture constructed caller names":
    let source = "(macro make [] " &
      "(let name ($to_sym \"\\u0000gene_block:1:tmp\")) " &
      "`(fn [] (do ^^macro_result (let tmp 1) tmp) (let %name 100) " &
      "[(eval (quote %name) ^in (env)) %name])) (let f (make)) (f)"
    let compiled = compileSource(source)
    check compiled.functions[0].chunk.privateLocalSlots.len == 1
    check run(compiled, newGlobalScope()).print() == "[100 100]"
    check run(cloneCompiledChunk(compiled), newGlobalScope()).print() == "[100 100]"
    let hidden = "(fn f [] (do ^^macro_result (let tmp 1) tmp) " &
      "(try (eval ($to_sym \"\\u0000gene_block:1:tmp\") ^in (env)) " &
      "catch Fault \"hidden\")) (f)"
    ck hidden, "\"hidden\""

  test "macro-local annotation values retain their lexical scope":
    ck "(macro local [] `(do (let T Int) (let x : T 7) x)) (local)", "7"
    ck "(let T Str) (macro local [] `(do (let T Int) (var x : T 7) " &
       "(set x 8) x)) [(local) T]", "[8 (type Str)]"

  test "repeated expansions retain distinct mutable captures":
    ck "(macro counter [start] `(do (var current %start) " &
       "(fn [] (set current (+ current 1)) current))) " &
       "(fn make [] (let counters []) " &
       "(repeat i in 3 (counters .push (counter i))) counters) " &
       "(let counters (make)) " &
       "[(counters/0) (counters/1) (counters/2) (counters/0)]", "[1 2 3 2]"

  test "expression macros and grouping preserve typed identity fast paths":
    let chunk = compileSource("(macro id [x] `%x) " &
      "(fn direct [x : Int] : Int x) " &
      "(fn expanded [x : Int] : Int (id x)) " &
      "(fn grouped [x : Int] : Int (do x))")
    for function in chunk.functions:
      check function.returnKnownBareInt
      check function.nativeOp == ncoIntIdentity
      check function.scopelessChunk != nil
    ck "(macro wrong [] `(do (let x \"wrong\") x)) " &
       "(fn f [x : Int] : Int (wrong)) " &
       "(try (f 1) catch TypeFault \"checked\")", "\"checked\""

  test "expansion scopes preserve function-body bindings and escaped closures":
    ck "(macro make_square [] `(fn [x] (let y (* x x)) y)) " &
       "(let sq (make_square)) (sq 4)", "16"
    ck "(macro capture [name value body...] " &
       "`(do (let %name %value) %body...)) " &
       "(let get (capture answer 42 (fn [] answer))) (get)", "42"
    ck "(macro finish [] `(do (let local 9) (return local))) " &
       "(fn f [] (finish) 42) (f)", "9"

  test "runtime macro blocks preserve caller loop exits and cleanup":
    let scoped = "(macro scoped [body...] `(do " &
      "(let temp 1) (let keep (fn [] temp)) %body...)) "
    ck scoped & "(fn run [] (var total 0) (var cleaned 0) " &
       "(repeat i in 6 (scoped (try " &
       "(if (== i 1) (continue)) (if (== i 4) (break)) " &
       "(set total (+ total i)) ensure (set cleaned (+ cleaned 1))))) " &
       "[total cleaned]) (run)", "[5 5]"
    ck scoped & "(fn run [] (var total 0) (var cleaned 0) " &
       "(for i in [1 2 3 4 5] (scoped (try " &
       "(if (== i 2) (continue)) (if (== i 4) (break)) " &
       "(set total (+ total i)) ensure (set cleaned (+ cleaned 1))))) " &
       "[total cleaned]) (run)", "[4 4]"
    ck scoped & "(var n 0) [7 (do (loop (set n (+ n 1)) " &
       "[8 (scoped (scoped (if (== n 2) (break))))]) n) 9]", "[7 2 9]"
    ck scoped & "(fn ^^generator items [] (repeat i in 5 " &
       "(scoped (yield i) (if (== i 2) (break))))) " &
       "($into (items) [])", "[0 1 2]"
    ck scoped & "(scope (var n 0) (loop (scoped (set n (+ n 1)) " &
       "(if (== n 2) (break)))) n)", "2"

  test "impl-only macro results have local implementation visibility":
    ck "(protocol Label (message label [] : Str)) " &
       "(macro with_label [body...] " &
       "`(do (impl Label for Int (message label [] : Str \"int\")) %body...)) " &
       "[(with_label (5 .Label:label)) " &
       " (try (5 .Label:label) catch Fault \"hidden\")]", "[\"int\" \"hidden\"]"
    ck "(protocol Label (message label [] : Str)) " &
       "(macro with_label [body...] " &
       "`(do (impl Label for Int (message label [] : Str \"int\")) %body...)) " &
       "(let get (with_label (fn [] (5 .Label:label)))) (get)", "\"int\""

  test "marked locals preserve 300000-deep tail recursion":
    beginTailCallStats()
    ck "(macro step [next] `(do (let temp %next) (count_down temp))) " &
       "(fn count_down [n : Int] (if (== n 0) 0 else (step (- n 1)))) " &
       "(count_down 300000)", "0"
    let stats = finishTailCallStats()
    check stats.maxPhysicalFrames < 10

  test "marked impls preserve 300000-deep tail recursion":
    beginTailCallStats()
    ck "(protocol Label (message label [self] : Str)) (type Item) " &
       "(macro step [next] `(do " &
       "(impl Label for Item (message label [self] : Str \"local\")) " &
       "(count_down %next))) " &
       "(fn count_down [n : Int] (if (== n 0) 0 else (step (- n 1)))) " &
       "(count_down 300000)", "0"
    let stats = finishTailCallStats()
    check stats.maxPhysicalFrames < 10

  test "macro bodies execute ordinary Gene code over syntax arguments":
    ck "(macro add_one [x] (+ x 1)) (add_one 2)", "3"
    ck "(macro computed [x] (let n (+ x 1)) `(+ %n %(* n 2))) " &
       "(computed 2)", "9"
    ck "(macro choose [x] (if x `(quote yes) else `(quote no))) " &
       "[(choose true) (choose false)]", "[yes no]"
    ck "(macro stop [x] (return x) 99) (stop 7)", "7"
    expect GeneError:
      discard runStr("(macro add_one [x] (+ x 1)) (let n 2) (add_one n)")

  test "eval policies bound executable macro bodies":
    ck "(macro spin [] (while true nil)) " &
       "(try (eval (quote (spin)) ^in (env ^policy {^timeout_ms 20})) " &
       "catch Error ($str/contains? $err/.message \"timeout\"))", "true"
    ck "(fn f [] (macro spin [] (while true nil)) " &
       "(try (eval (quote (spin)) ^in (env ^policy {^timeout_ms 20})) " &
       "catch Error ($str/contains? $err/.message \"timeout\"))) (f)", "true"
    ck "(fn f [] (macro spin [] (while true nil)) " &
       "(try (eval (quote (1 -> + (spin))) ^in (env ^policy {^timeout_ms 20})) " &
       "catch Error ($str/contains? $err/.message \"timeout\"))) (f)", "true"

  test "macro body helpers use the definition environment":
    ck "(fn helper [x] (* x 100)) " &
       "(macro computed [x] (helper x)) " &
       "(macro emitted [x] `(helper %x)) " &
       "(fn caller [helper] [(computed 2) (emitted 2)]) " &
       "(caller (fn [x] (+ x 1)))", "[200 3]"
    ck "(ns tools (fn helper [x] (* x 100)) " &
       "(macro computed [x] (helper x)) " &
       "(fn run [] (computed 2))) (tools/run)", "200"
    ck "(fn + [a b] 99) (macro computed [] (+ 2 3)) (computed)", "99"
    ck "(ns tools (fn + [a b] 99) " &
       "(macro computed [] (+ 2 3))) (tools/computed)", "99"
    ck "(fn to_str [x] \"custom\") " &
       "(macro computed [] (to_str 2)) (computed)", "\"custom\""

  test "macro templates construct vectors and residual pin syntax":
    ck "(macro pair [a b] `[%a %b]) (pair 1 2)", "[1 2]"
    ck "(macro lam [p body] `(fn [%p] %body)) ((lam n (* n 2)) 4)", "8"
    ck "(macro is_same [x y] " &
       "`(do (let a %x) (match %y " &
       "when %(quote (unquote a)) true when _ false))) " &
       "(is_same 1 2)", "false"
    ck "(macro make_adder [n] " &
       "`(do (macro add_n [x] `(+ %x %%n)) (add_n 2))) " &
       "[(make_adder 3) (try add_n catch Fault \"hidden\")]", "[5 \"hidden\"]"

  test "ordinary lexical bindings shadow outer macros in calls and values":
    ck "(macro twice [x] `(+ %x %x)) " &
       "(fn call_it [twice] (twice 3)) " &
       "[(call_it (fn [x] (* x 10))) (twice 3)]", "[30 6]"
    ck "(macro twice [x] `(+ %x %x)) " &
       "(fn get_value [twice] twice) (get_value 9)", "9"
    ck "(macro twice [x] `(+ %x %x)) " &
       "(fn f [] (let twice (fn [x] (* x 10))) (twice 3)) " &
       "[(f) (twice 3)]", "[30 6]"
    ck "(macro twice [x] `(+ %x %x)) " &
       "(for twice in [7] twice)", "nil"
    ck "(macro twice [x] `(+ %x %x)) " &
       "(fn f [twice] (twice 3)) " &
       "(try (f 9) catch Fault \"not-callable\")", "\"not-callable\""
    ck "(macro twice [x] `(+ %x %x)) " &
       "(fn f [] (macro twice [x] `(* %x 10)) (twice 3)) " &
       "[(f) (twice 3)]", "[30 6]"

  test "shared expansion artifact preserves source and macro provenance":
    let source = "(macro choose_unless [condition yes no] " &
      "`(if (! %condition) %yes else %no))\n" &
      "(choose_unless false \"expanded\" \"wrong\")"
    let artifact = expandSourceUnitMacros(
      readAllWithLocs(source, "macro_provenance.gene"))
    check artifact.original.forms.len == 2
    check artifact.expanded.forms.len == 1
    check artifact.macroExports.hasKey("choose_unless")
    check artifact.expanded.forms[0].print() ==
      "(do ^^macro_result (if (! false) \"expanded\" else \"wrong\"))"
    var sawCallSite = false
    for _, provenance in artifact.provenance:
      if provenance.macroName == "choose_unless" and
          provenance.sourceLoc.sourceName == "macro_provenance.gene" and
          provenance.sourceLoc.line == 2:
        sawCallSite = true
    check sawCallSite
    check run(compileSource(source), newGlobalScope()).print() == "\"expanded\""

  test "result marking preserves shared argument syntax and node annotations":
    let unit = readAllWithLocs("(macro identity [x] x) " &
      "(identity #(do ^!macro_result ^label 7 @note kept (quote (do 1))))")
    let argument = unit.forms[1].body[0]
    let before = argument.print()
    let expanded = expandSourceUnitMacros(unit).expanded.forms[0]
    check argument.print() == before
    check not argument.props["macro_result"].boolVal
    check expanded.nodeImmutable
    check expanded.props["macro_result"].boolVal
    check expanded.props["label"].intVal == 7
    check expanded.meta["note"].print() == "kept"
    check expanded.body[0].print() == "(quote (do 1))"

  test "shared expansion respects function binders and quoted data":
    let source = "(macro twice [x] `(+ %x %x)) " &
      "(fn f [twice] (twice 3)) (quote (twice 3)) `(twice 3)"
    let artifact = expandSourceUnitMacros(readAllWithLocs(source))
    check artifact.expanded.forms[0].print() == "(fn f [twice] (twice 3))"
    check artifact.expanded.forms[1].print() == "(quote (twice 3))"
    check artifact.expanded.forms[2].print() == "(quasiquote (twice 3))"
    let pipelineSource = "(macro one [] 1) `(0 -> + %(one))"
    let pipeline = expandSourceUnitMacros(readAllWithLocs(pipelineSource))
    check run(compileSource(pipelineSource), newGlobalScope()).print() ==
      run(compileForms(pipeline.expanded.forms), newGlobalScope()).print()
    # A macro in an arm body is an expression: it expands after the arms are
    # split, and it may itself produce a complete flat conditional.
    check run(compileSource(
      "(macro twice [x] `(* 2 %x)) (if false 1 else (twice 3))"),
      newGlobalScope()).print() == "6"
    check run(compileSource(
      "(macro pick [a b] `(if true %a else %b)) " &
      "(match 1 when 2 2 else (pick 3 4))"),
      newGlobalScope()).print() == "3"
    let expandedIf = expandSourceUnitMacros(readAllWithLocs(
      "(macro choose [c a b] `(if %c %a else %b)) (choose false 1 2)"))
    check run(compileForms(expandedIf.expanded.forms),
              newGlobalScope()).print() == "2"

  test "parameters shadow macros in executable defaults on both frontends":
    let source = "(macro twice [x] `(+ %x %x)) " &
      "(fn invoke [twice value = (twice 3)] value) " &
      "(invoke (fn [x] (* x 10)))"
    check run(compileSource(source), newGlobalScope()).print() == "30"
    let expanded = expandSourceUnitMacros(readAllWithLocs(source))
    check run(compileForms(expanded.expanded.forms), newGlobalScope()).print() == "30"
    let rest = expandSourceUnitMacros(readAllWithLocs(
      "(macro twice [x] `(+ %x %x)) (fn f [twice... : Int] twice)"))
    check rest.expanded.forms[0].print() == "(fn f [twice... : Int] twice)"

  test "shared expansion distinguishes declaration data from executable bodies":
    let source = "(macro field [x] `(List %x)) (macro some [x] 99) " &
      "(macro one [] 1) " &
      "(alias Fields (field Int)) " &
      "(enum Choice none (some Int)) " &
      "(type Box ^props {^value (field Int)} " &
      "(message value [self] : Int (one))) " &
      "(protocol Numbered (message number [self] : Int (one))) " &
      "(impl Numbered for Box (message number [self] : Int (one)))"
    let expanded = expandSourceUnitMacros(readAllWithLocs(source)).expanded.forms
    check expanded[0].print() == "(alias Fields (field Int))"
    check expanded[1].print() == "(enum Choice none (some Int))"
    check expanded[2].props["props"].mapEntries["value"].print() == "(field Int)"
    check expanded[2].body[1].body[^1].print() == "(do ^^macro_result 1)"
    check expanded[3].body[1].body[^1].print() == "(do ^^macro_result 1)"
    check expanded[4].body[3].body[^1].print() == "(do ^^macro_result 1)"
    let marker = expandSourceUnitMacros(readAllWithLocs(
      "(macro flag [] true) (do ^macro_result (flag) (let x 1)) x"))
    check marker.expanded.forms[0].props["macro_result"].print() == "(flag)"
    for form in ["(type Box (member))", "(protocol Box (member))", "(impl Box for Int (member))"]:
      let bad = "(macro member [] `(message value [self] : Int 1)) " & form
      expect GeneError: discard compileSource(bad)
      expect GeneError: discard expandSourceUnitMacros(readAllWithLocs(bad))
    ck "(let value 90) [(match (quote (quote 4)) ^!exhaustive " &
       "when (quote value) value) value]", "[4 90]"
    let metadata = "(macro explode [] (panic \"metadata was executed\")) " &
      "(+ 1 2 @note (explode)) (1 -> + 2 @note (explode)) " &
      "(ffi/library lib ^macos (explode))"
    let preserved = expandSourceUnitMacros(readAllWithLocs(metadata))
    check preserved.expanded.forms[0].meta["note"].print() == "(explode)"
    check preserved.expanded.forms[1].pipelineStages[0].meta["note"].print() == "(explode)"
    check preserved.expanded.forms[2].props["macos"].print() == "(explode)"

  test "pipeline macro results preserve slots and confine declarations":
    ck "(fn pair [a b] [a b]) (macro slot [] `_) " &
       "(1 -> pair 0 (slot))", "[0 1]"
    ck "(macro temporary [] `(do (let pipeline_local 3) pipeline_local)) " &
       "[(0 -> + (temporary)) (try pipeline_local catch Fault \"hidden\")]", "[3 \"hidden\"]"

  test "macro calls bind named syntax props":
    ck "(macro scaled [value ^by:n] `(+ %value %n)) " &
       "(scaled ^by 3 7)",
       "10"
    ck "(macro scaled [value ^by:amount] `(+ %value %amount)) " &
       "(scaled ^by 4 9)",
       "13"
    ck "(macro tagged [value ^tag:t] `(quote (%t %value))) " &
       "(tagged ^tag item 7)",
       "(item 7)"
    expect GeneError:
      discard runStr("(macro scaled [value ^by:n] `(+ %value %n)) " &
                     "(scaled 7)")
    expect GeneError:
      discard runStr("(macro scaled [value ^by:n] `(+ %value %n)) " &
                     "(scaled ^other 3 7)")

  test "macro parameters destructure syntax patterns":
    for signature in ["[x x]", "[x ^value:x]", "[x x...]"]:
      expect GeneError:
        discard compileSource("(macro duplicate " & signature & " `%x)")
    ck "(macro second [[_ value]] `%value) " &
       "(second [ignored (+ 1 2)])",
       "3"
    ck "(macro pick_prop [{^value v}] `%v) " &
       "(pick_prop {^value (+ 2 3)})",
       "5"
    ck "(macro call_arg [(call ^arg v)] `%v) " &
       "(call_arg (call ^arg (+ 4 5)))",
       "9"
    ck "(macro rest_items [[head tail...]] `(quote %tail)) " &
       "(rest_items [1 2 3])",
       "[2 3]"
    ck "(macro eval_node [(form : Node)] `%form) " &
       "(eval_node (+ 1 2))",
       "3"
    ck "(macro eval_flat [form : Node] `%form) " &
       "(eval_flat (+ 2 3))",
       "5"
    ck "(macro keep_syms [(items : (List Sym))] `(quote %items)) " &
       "(keep_syms [a b])",
       "[a b]"
    ck "(macro keep_entry [^entry:item : (List Sym)] `(quote %item)) " &
       "(keep_entry ^entry [a b])",
       "[a b]"
    expect GeneError:
      discard runStr("(macro eval_node [(form : Node)] `%form) " &
                     "(eval_node 1)")
    expect GeneError:
      discard runStr("(macro eval_flat [form : Node] `%form) " &
                     "(eval_flat 1)")
    expect GeneError:
      discard runStr("(macro keep_syms [(items : (List Sym))] `(quote %items)) " &
                     "(keep_syms [a 1])")
    ck "(macro named_pair [^entry:[k v]] `(+ %k %v)) " &
       "(named_pair ^entry [2 3])",
       "5"
    expect GeneError:
      discard runStr("(macro second [[_ value]] `%value) " &
                     "(second [only-one])")
    ck "(macro default_value [x = 7] `%x) " &
       "[(default_value) (default_value 9)]",
       "[7 9]"
    ck "(macro second_or_first [x y = x] `%y) " &
       "[(second_or_first (+ 1 2)) (second_or_first 1 4)]",
       "[3 4]"
    ck "(macro named_default [^value:v = (+ 2 3)] `%v) " &
       "[(named_default) (named_default ^value 8)]",
       "[5 8]"
    ck "(macro optional [x = nil] `%x) (optional)", "nil"
    expect GeneError:
      discard compileSource("(macro bad [x = 1 y] `%y)")

suite "vm — arithmetic":
  test "addition":
    ck "(+ 1 2 3)", "6"
  test "native fast loads respect shadowing":
    ck "(var + (fn [a b] a)) (+ 1 2)", "1"
    ck "(var make (fn [] (var + (fn [a b] b)) (fn [x] (+ x 9)))) ((make) 4)", "9"
  test "subtraction and negation":
    ck "(- 10 3 2)", "5"
    ck "(- 7)", "-7"
  test "multiplication":
    ck "(* 2 3 4)", "24"
  test "integer division":
    ck "(/ 12 3 2)", "2"
  test "integer arithmetic promotes beyond int64":
    ck "(+ 9223372036854775807 1)", "9223372036854775808"
    ck "(+ 9223372036854775808 -9223372036854775808)", "0"
    ck "(- -9223372036854775808 1)", "-9223372036854775809"
    ck "(- -9223372036854775808)", "9223372036854775808"
    ck "(* 100000000000000000000 100000000000000000000)",
       "10000000000000000000000000000000000000000"
    ck "(* -9223372036854775808 -1)", "9223372036854775808"
    ck "(/ 10000000000000000000000000000000000000000 " &
       "   100000000000000000000)",
       "100000000000000000000"
    ck "(/ -100000000000000000000 3)", "-33333333333333333333"
    ck "(/ 100000000000000000000 -3)", "-33333333333333333333"
    ck "(/ -9223372036854775808 -1)", "9223372036854775808"
  test "float contagion":
    ck "(+ 1 2.5)", "3.5"
    ck "(/ 7.0 2)", "3.5"
  test "division by zero raises":
    expect GeneError: discard runStr("(/ 1 0)")
  test "non-numbers raise":
    expect GeneError: discard runStr("(+ 1 \"x\")")

suite "vm — comparison and logic":
  test "dense integer field sort is stable, returns a new list and keeps row identity":
    when defined(geneFastLoopTests):
      let before = denseFieldSorts
    ck """(let rows [])
      (repeat i in 64 (rows .push {^id i ^k (- (// i 4) 2)}))
      (let sorted ($order/sort_by rows /k))
      (set sorted/1/id 99)
      [sorted/0/id sorted/2/id sorted/16/id sorted/63/id rows/1/id rows/4/id]""",
      "[0 8 1 63 1 99]"
    when defined(geneFastLoopTests): check denseFieldSorts == before + 1

  test "sparse keys, callbacks and comparators retain ordinary sort behavior":
    when defined(geneFastLoopTests):
      let before = denseFieldSorts
    ck """(let rows [])
      (repeat i in 40 (rows .push {^id i ^k (// i 2)}))
      (let descending ($order/sort_by rows /k ^compare (fn [a b] (- b a))))
      (var calls 0)
      (let by_fn ($order/sort_by rows (fn [row] (set calls (+ calls 1)) row/k)))
      (set rows/39/k -140737488355328)
      (let sparse ($order/sort_by rows /k))
      [descending/0/id by_fn/1/id calls sparse/0/id]""", "[1 2 40 39]"
    when defined(geneFastLoopTests): check denseFieldSorts == before

  test "ordering is chained":
    ck "(< 1 2 3)", "true"
    ck "(< 9223372036854775808 9223372036854775809)", "true"
    ck "(== (+ 9223372036854775807 1) 9223372036854775808)", "true"
    ck "(< 1 3 2)", "false"
    ck "(>= 3 3 1)", "true"
  test "structural equality":
    ck "(== 2 2)", "true"
    ck "(== [1 2] [1 2])", "true"
    ck "(== 1 2)", "false"
  test "hash follows stable structural equality":
    ck "(== ($hash #[1 2]) ($hash ($freeze [1 2])))", "true"
    ck "(== ($hash (quote #(x @line 1 ^a 2))) " &
       "   ($hash (quote #(x @line 99 ^a 2))))", "true"
    ck "(try ($hash [1 2]) catch Fault $err/.message)",
       "\"hash expects a hash-stable value\""
    ck "(try ($hash #[($cell 1)]) catch Fault $err/.message)",
       "\"hash expects a hash-stable value\""
    expect GeneError: discard runStr("($hash)")
  test "same compares scalar values and heap identity":
    ck "(same? 2 2)", "true"
    ck "(same? \"x\" \"x\")", "true"
    ck "(same? [1 2] [1 2])", "false"
    ck "(var xs [1 2]) (same? xs xs)", "true"
    expect GeneError: discard runStr("(same? 1)")
  test "freeze and thaw convert container mutability explicitly":
    ck "($freeze_shallow [1 [2]])", "#[1 [2]]"
    ck "($freeze [1 {^a [2]}])", "#[1 #{^a #[2]}]"
    ck "($thaw ($freeze [1 {^a [2]}]))", "[1 {^a [2]}]"
    ck "(try ($freeze [($cell 1)]) catch Fault $err/.message)",
       "\"freeze cannot freeze Cell\""
    expect GeneError: discard runStr("($freeze)")
  test "not":
    ck "(not false)", "true"
    ck "(not nil)", "true"
    ck "(not 1)", "false"

suite "vm — special forms":
  test "derive is reserved for protocol-local use only":
    expect GeneError:
      discard compileSource("(derive [t req] nil)")

  test "task scopes, spawn, and await produce completed Task values":
    ck "(scope (var a (spawn (+ 1 2))) (await a))", "3"
    ck "(scope (var t : (Task Int Never) (spawn 1)) t)", "(task)"
    ck "(scope (var t (spawn 1)) (t .cancel))", "nil"

  test "task scope and spawn bodies are branch-local":
    expect GeneError:
      discard runStr("(scope (var local 1) local) local")
    expect GeneError:
      discard runStr("(supervisor ^strategy stop (var local 1) local) local")
    expect GeneError:
      discard runStr("(scope (var t (spawn (do (var child 1) child))) " &
                     "(await t) child)")
    ck "(var scope 3) scope", "3"
    ck "(var spawn 1) spawn", "1"
    ck "(var await 2) await", "2"
    ck "(var supervisor 4) supervisor", "4"

  test "await propagates recoverable task errors":
    ck "(type Boom : Error) " &
       " " &
       "(scope (var t (spawn (fail (Boom ^_msg \"x\")))) " &
       "  (try (await t) catch Boom $err/.message))",
       "\"x\""

  test "do returns last":
    ck "(do 1 2 3)", "3"
    ck "(do)", "nil"
  test "if compact form":
    ck "(if true 1 else 2)", "1"
    ck "(if false 1 else 2)", "2"
    ck "(if nil 1 else 2)", "2"
    ck "(if nil 1 else 2)", "2"
    ck "(if 0 1 else 2)", "1"     # 0 is truthy; only false and nil are falsy
    ck "(if false 1)", "nil"
  test "if full form with then/elif/else":
    ck "(if (< 2 1) 10 elif (< 1 2) 20 else 30)", "20"
    ck "(if (< 2 1) 10 else 30)", "30"
    ck "(if (< 1 2) 10 else 30)", "10"
  test "var binds and returns the value":
    ck "(var x 5) x", "5"
    ck "(var x 5) (+ x 1)", "6"
  test "typed var checks gradual boundaries":
    ck "(var x : Int 5) (+ x 1)", "6"
    ck "(var maybe : (? Int)) maybe", "nil"
    ck "(try (var x : Int \"no\") x catch TypeFault $err/where)",
       "\"var 'x'\""
    ck "(type Request ^props {^path Str}) " &
       "(fn app [raw] (var req : Request raw) req/path) " &
       "(app (Request ^path \"/\"))",
       "\"/\""
    ck "(try (var s : (Stream Int Never) ($to_stream [\"bad\"])) " &
       "     (s .next) " &
       "catch TypeFault $err/where)",
       "\"Stream/next item\""
  test "set reassigns an existing binding":
    ck "(var x 1) (set x 99) x", "99"
  test "set checks typed binding boundaries":
    ck "(var x : Int 1) (set x 2) x", "2"
    ck "(try (var x : Int 1) (set x \"bad\") x " &
       "catch TypeFault $err/where)",
       "\"set 'x'\""
    ck "(try (fn f [x : Int] (set x \"bad\") x) (f 1) " &
       "catch TypeFault $err/where)",
       "\"set 'x'\""
    ck "(try (fn f [^x : Int] (set x \"bad\") x) (f ^x 1) " &
       "catch TypeFault $err/where)",
       "\"set 'x'\""
    ck "(try (fn (f item) [x : item] (set x \"bad\") x) (f 1) " &
       "catch TypeFault $err/where)",
       "\"set 'x'\""
    ck "(try (fn outer [] (var x : Int 1) (fn [] (set x \"bad\"))) " &
       "     ((outer)) " &
       "catch TypeFault $err/where)",
       "\"set 'x'\""
  test "conditional locals never escape the selected arm":
    expect GeneError:
      discard runStr("((fn [flag] (if flag (var x 1) else nil) x) true)")
    expect GeneError:
      discard runStr("((fn [flag] (if flag (var x 1) else nil) x) false)")
  test "set on an undefined name raises":
    expect GeneError: discard runStr("(set nope 1)")
  test "undefined symbol raises":
    expect GeneError: discard runStr("nope")
  test "duplicate bindings in one scope are rejected":
    expect GeneError: discard runStr("(var x 1) (var x 2)")
    expect GeneError: discard runStr("(fn f [] 1) (fn f [] 2)")
    expect GeneError: discard runStr("(repeat 1 (var x 1) (var x 2))")
    ck "(var x 1) (set x 2) x", "2"

suite "vm — functions and closures":
  test "anonymous function application":
    ck "((fn [x] (+ x 1)) 41)", "42"
  test "named function in scope":
    ck "(var add (fn [a b] (+ a b))) (add 3 4)", "7"
  test "named function declarations bind in scope":
    ck "(fn add [a b] (+ a b)) (add 3 4)", "7"
  test "arity mismatch raises":
    expect GeneError: discard runStr("((fn [x] x) 1 2)")
  test "duplicate parameter bindings are rejected":
    expect GeneError: discard runStr("(fn [x x] x)")
    expect GeneError: discard runStr("(fn [x ^scale:x] x)")
    expect GeneError: discard runStr("(fn [x x...] x)")
  test "closures capture their environment":
    ck "(var adder (fn [a] (fn [b] (+ a b)))) ((adder 10) 5)", "15"
  test "lexical capture is by reference to the defining scope":
    ck "(var x 1) (var get (fn [] x)) (set x 2) (get)", "2"
  test "closures see updates to slot-backed locals":
    ck "(fn outer [x] (var get (fn [] x)) (set x 2) (get)) (outer 1)", "2"
  test "closures copy stable values from the activations they are created in":
    # A closure over loop, match, and function locals that are never rebound
    # holds copies linked to the module scope instead of those activation
    # scopes (vm-reliability.md, VM-2). Each iteration's closure keeps its own
    # value; a module binding and a later local definition are still live.
    ck "(fn run [] (var hs []) (for x in [1 2 3] (hs .push (fn [] x))) " &
       "  [(hs/0) (hs/1) (hs/2)]) (run)", "[1 2 3]"
    ck "(fn run [n] (var acc []) (for x in [1 2] (for y in [10 20] " &
       "  (acc .push (fn [] (+ n x y))))) (acc .map (fn [f] (f)))) (run 100)",
       "[111 121 112 122]"
    ck "(fn outer [a] (fn [b] (fn [] (+ a b)))) (((outer 1) 2))", "3"
    ck "(fn run [] (match [5 6] ^!exhaustive when [a b] (fn [] (* a b)))) ((run))", "30"
    ck "(var top 10) (fn run [a] (var g nil) " &
       "  (for x in [1] (set g (fn [] (+ top a x)))) g) " &
       "(var h (run 5)) (set top 20) (h)", "26"
    ck "(fn run [] (var g (fn [] (later))) (fn later [] 42) (g)) (run)", "42"
    ck "(fn run [] (var hs []) (try (for x in [1 2] (hs .push (fn [] x))) " &
       "  catch Error nil) [(hs/0) (hs/1)]) (run)", "[1 2]"
    ck "(fn run [] (fn helper [n] (* n 2)) (var g (fn [] (helper 5))) (g)) " &
       "(run)", "10"

  test "a pooled call scope a closure falls back on outlives its activation":
    # Short-circuiting can skip a declaration in the same lexical body.
    # When x is unbound, the closure must retain the pooled activation.
    let src = "(fn f [c n] (&& c (var x 1)) (fn [] (if c x else n))) "
    check compileSource(src).functions[0].poolCallScope
    ck src & "(var g (f false 5)) (f false 6) (f true 7) [(g) ((f true 8))]",
       "[5 1]"
    ck src & "(fn run [] (var g (f false 5)) (f false 6) (g)) (run)", "5"
    # A native-invoked call releases its pooled scope itself.
    ck "(var gs ([0 5 6] .map (fn [n] (&& (== n 0) (var x 1)) " &
       "  (fn [] (if (== n 0) x else n))))) [(gs/0) (gs/1) (gs/2)]",
       "[1 5 6]"
    # A tail call from the activation that now holds its scope.
    ck "(var saved nil) (fn retain [f] (set saved f) 0) " &
       "(fn f [c n] (&& c (var x 1)) (retain (fn [] (if c x else n)))) " &
       "(f false 5) (f false 6) (saved)", "6"

  test "capture plans copy only bindings that are never rebound":
    let unit = compileSource(
      "(fn a [] (var f nil) (for x in [2] (set f (fn [] x))) f) " &
      "(fn b [] (var q 1) (var g (fn [] q)) (set q 2) g)")
    check unit.functions[0].chunk.forLoops[0].body.functions[0].capturePlan != nil
    check unit.functions[1].chunk.functions[0].capturePlan == nil
  test "values returned to the owner of their functions keep identity":
    # Heap values compare by reference. A caller that still owns a function's
    # captured scope must receive the same function and containers, not copies.
    ck "(type Box ^props {^f Any ^n Int}) (fn pass [x] x) " &
       "(fn run [] (fn local [] nil) (var box (Box ^f local ^n 1)) " &
       "  (var passed (pass box)) (set passed/n 42) " &
       "  [(same? passed box) box/n (same? (pass local) local)]) " &
       "(run)", "[true 42 true]"
    ck "(type Box ^props {^f Any}) " &
       "(fn copy_map [source] (var out ($thaw #{})) " &
       "  (map_for [k v] in source (out .put k v)) out) " &
       "(fn run [] (fn local [] nil) (var box (Box ^f local)) " &
       "  (same? ((copy_map {^p box}) .get \"p\") box)) " &
       "(run)", "true"
    ck "(fn top [] nil) (fn pass [x] x) " &
       "(fn run [] (var held top) [(same? held top) (same? (pass top) top)]) " &
       "(run)", "[true true]"
  test "a mutable container escaping its function's scope keeps identity":
    ck "(type Box ^props {^f Any ^n Int}) " &
       "(fn make [cell] (fn local [] 7) (var box (Box ^f local ^n 1)) " &
       "  (cell .set box) box) " &
       "(var cell ($cell nil)) (var made (make cell)) (set made/n 42) " &
       "(var stored (cell .get)) (var f stored/f) " &
       "[(same? made stored) stored/n (f)]", "[true 42 7]"
  test "a function stored into a cell outlives its defining call":
    # The stored function captures `x`, so calling it after `make` returns
    # needs make's scope alive rather than a dangling back-reference.
    ck "(fn make [c] (var x 41) (fn local [] (+ x 1)) (c .set local) nil) " &
       "(var c ($cell nil)) (make c) (var f (c .get)) (f)", "42"
  test "storing a cyclic container terminates":
    # Stores walk the stored value for weak functions; a cycle must end the
    # walk, with or without a function to strengthen inside it.
    ck "(var a ($thaw #[])) (var b ($thaw #[])) (a .push b) (b .push a) " &
       "(var c ($thaw #[])) (c .push a) (var m ($thaw #{})) (m .put \"a\" a) " &
       "(var cell ($cell nil)) (cell .set a) " &
       "[(same? c/0 a) (same? a/0/0 a) (same? (m .get \"a\") a) (same? (cell .get) a)]",
       "[true true true true]"
    ck "(fn run [] (fn local [] 7) (var a ($thaw #[])) (var b ($thaw #[])) " &
       "  (a .push local) (a .push b) (b .push a) (var c ($cell nil)) (c .set a) c) " &
       "(var stored ((run) .get)) (var f stored/0) [(f) (same? stored/1/0 stored)]",
       "[7 true]"
  test "returning a cyclic container terminates":
    ck "(fn make [] (var a ($thaw #[])) (var b ($thaw #[])) (a .push b) (b .push a) a) " &
       "(var r (make)) (same? r/0/0 r)", "true"
    ck "(fn make [] (fn local [] 7) (var a ($thaw #[])) (var b ($thaw #[])) " &
       "  (a .push local) (a .push b) (b .push a) a) " &
       "(var r (make)) (var f r/0) [(f) (same? r/1/0 r)]", "[7 true]"
  test "storing a value that shares substructure visits it once":
    # 64 levels of [x x] reach 2^64 paths; the walk must not follow each one.
    ck "(var x []) (repeat 64 (set x [x x])) (var c ($cell nil)) (c .set x) " &
       "(fn pass [v] v) (same? (pass (c .get)) x)", "true"
  test "default expressions see earlier slot-backed parameters":
    ck "((fn [x y = x] y) 7)", "7"
  test "recursion via a var-bound self reference":
    ck "(var fib (fn [n] (if (< n 2) n else (+ (fib (- n 1)) (fib (- n 2)))))) (fib 10)", "55"
  test "recursion via a named function declaration":
    ck "(fn fib [n] (if (< n 2) n else (+ (fib (- n 1)) (fib (- n 2))))) (fib 10)", "55"
  test "deep non-tail recursion runs on the heap frame stack, not the Nim stack":
    # Pre-trampoline this recursed one Nim frame per call and overflowed the
    # OS stack. Now simple calls push heap Frames, so deep call chains succeed.
    ck "(fn count [n] (if (== n 0) 0 else (+ 1 (count (- n 1))))) (count 200000)",
       "200000"
  test "deep recursion through a typed (general-path) function uses heap frames":
    # Typed params / return types take the general call path; it is now on the
    # frame stack too, so deep recursion through it no longer grows the Nim stack.
    ck "(fn count [n : Int] : Int (if (== n 0) 0 else (+ 1 (count (- n 1))))) " &
       "(count 200000)", "200000"
  test "deep recursion through an ^errors function uses heap frames":
    # ^errors functions also push heap frames now; the loop's exception handler
    # applies the undeclared-error boundary on unwind, so deep recursion through
    # a checked function no longer grows the Nim stack on the success path.
    ck "(fn count ^errors [] [n] (if (== n 0) 0 else (+ 1 (count (- n 1))))) " &
       "(count 200000)", "200000"
  test "recoverable errors expose bytecode frame traces":
    ck "(fn outer [] (inner)) " &
       "(fn inner [] (var x : Int \"bad\") x) " &
       "(try (outer) catch TypeFault " &
       "  [$err/trace/0/name $err/trace/0/kind " &
       "   $err/trace/1/name $err/trace/1/kind])",
       "[\"inner\" \"bytecode\" \"outer\" \"bytecode\"]"
  test "native-compiled typed Int arithmetic uses dynamic boundary adapters":
    ck "(fn add [x : Int y : Int] : Int (+ x y)) (add 20 22)", "42"
    ck "(fn sub [x : Int y : Int] : Int (- x y)) (sub 20 7)", "13"
    ck "(fn mul [x : Int y : Int] : Int (* x y)) (mul 6 7)", "42"
    ck "(fn add64 [x : I64 y : I64] : I64 (+ x y)) (add64 20 22)", "42"
    ck "(fn mul64 [x : F64 y : F64] : F64 (* x y)) (mul64 3.5 2.0)", "7.0"
    ck "(fn add [x : Int y : Int] : Int (+ x y)) " &
       "(try (add \"bad\" 1) catch TypeFault $err/where)",
       "\"parameter 'x'\""
    ck "(fn pick [a : Int b : Int c : Int] : Int b) " &
       "(try (pick 1 2 \"bad\") catch TypeFault $err/where)",
       "\"parameter 'c'\""
    ck "(fn outer [] (add \"bad\" 1)) " &
       "(fn add [x : Int y : Int] : Int (+ x y)) " &
       "(try (outer) catch TypeFault " &
       "  [$err/trace/0/name $err/trace/0/kind " &
       "   $err/trace/1/name $err/trace/1/kind])",
       "[\"add\" \"typed_native\" \"outer\" \"bytecode\"]"
    ck "(fn add64 [x : I64 y : I64] : I64 (+ x y)) " &
       "(try (add64 9223372036854775807 1) " &
       "catch TypeFault $err/where)",
       "\"return from 'add64'\""
  test "calling a non-callable raises":
    expect GeneError: discard runStr("(1 2 3)")

suite "vm — optimized typed boundaries":
  test "scalar definitions and stores retain their contracts for every spelling":
    for (annotation, initial, next, wrong, expected) in [
        ("Int", "1", "2", "\"bad\"", "2"),
        ("Integer", "1", "2", "\"bad\"", "2"),
        ("Float", "1.0", "2.0", "1", "2.0"),
        ("F64", "1.0", "2.0", "1", "2.0"),
        ("Str", "\"a\"", "\"b\"", "1", "\"b\""),
        ("String", "\"a\"", "\"b\"", "1", "\"b\""),
        ("Bool", "true", "false", "1", "false"),
        ("Sym", "`a", "`b", "1", "b"),
        ("Symbol", "`a", "`b", "1", "b"),
        ("Char", "'a'", "'b'", "\"b\"", "'b'")]:
      let declaration = "(var x : " & annotation & " " & initial & ") "
      check runStr(declaration & "(set x " & next & ") x").print() == expected
      check runStr(declaration & "(try (set x " & wrong &
        ") catch TypeFault $err/where)").print() == "\"set 'x'\""
      check runStr("(try (var x : " & annotation & " " & wrong &
        ") catch TypeFault $err/where)").print() == "\"var 'x'\""

  test "Any keeps object identity and authored function annotations":
    let chunk = compileSource("(fn keep [x : Any] : Any x)")
    check chunk.functions[0].paramTypes[0].kind == vkSymbol
    check chunk.functions[0].paramTypes[0].symVal == "Any"
    check chunk.functions[0].returnType.kind == vkSymbol
    check chunk.functions[0].returnType.symVal == "Any"
    ck """
      (fn keep [x : Any] : Any x)
      (let original ($cell 1))
      (var value : Any (keep original))
      (value .set 2)
      (set value [1 2])
      (set value nil)
      [original/.get value]
    """, "[2 nil]"

  test "refinements aliases optional types and Cell adaptation stay checked":
    ck """
      (try (var x : I8 128) catch TypeFault $err/where)
    """, "\"var 'x'\""
    ck """
      (alias Narrow I8)
      (var x : Narrow 1)
      (try (set x 128) catch TypeFault $err/where)
    """, "\"set 'x'\""
    ck """
      (var x : F64? nil)
      (try (set x "bad") catch TypeFault $err/where)
    """, "\"set 'x'\""
    try:
      discard runStr("""
        (var x : (Cell Int) ($cell 1))
        (x .set "bad")
      """)
      check false
    except GeneError as error:
      check "Cell/set value expected Int, got Str" in error.msg

  test "parameter and assignment failures keep their complete diagnostics":
    ck """
      (fn text [x : Str] (if (== x "") "empty" else x))
      (try (text 7) catch TypeFault
        [$err/where $err/expected $err/actual $err/.message])
    """, "[\"parameter 'x'\" \"Str\" \"Int\" \"parameter 'x' expected Str, got Int\"]"
    ck """
      (try (var text : Str "ok") (set text 7) catch TypeFault
        [$err/where $err/expected $err/actual $err/.message])
    """, "[\"set 'text'\" \"Str\" \"Int\" \"set 'text' expected Str, got Int\"]"

  test "return labels survive bytecode calls and native callbacks":
    ck """
      (fn text [x] : Str (if x 7 else "ok"))
      (try (text true) catch TypeFault [$err/where $err/.message])
    """, "[\"return from 'text'\" \"return from 'text' expected Str, got Int\"]"
    ck """
      (fn text [x] : Str (if x 7 else "ok"))
      (try ($map [true] text) catch TypeFault [$err/where $err/.message])
    """, "[\"return from 'text'\" \"return from 'text' expected Str, got Int\"]"
    ck """
      (try ((fn [x] : Str (if x 7 else "ok")) true)
        catch TypeFault $err/where)
    """, "\"return from ''\""

  test "lazy parameter labels preserve stream guidance":
    ck """
      (fn number [x : Int] (if (> x 0) x else 0))
      (try (number ($to_stream [1])) catch TypeFault $err/.message)
    """, "\"parameter 'x' expected Int, got Stream; if this function should receive individual items, use '=>' in the pipeline\""

  test "field labels keep their declaring type and index":
    ck """
      (type Record ^props {^name Str})
      (try (Record ^name 7) catch TypeFault $err/where)
    """, "\"field 'name' for Record\""
    ck """
      (type Record ^props {^name Str})
      (let record (Record ^name "ok"))
      (try (set record/name 7) catch TypeFault $err/where)
    """, "\"field 'name' for Record\""
    ck """
      (type Pair ^body [Int Str])
      (try (Pair 1 7) catch TypeFault $err/where)
    """, "\"body field 1 for Pair\""

suite "compiler — Path guard order":
  test "literal ! cannot follow a plural segment, even across a send":
    for source in ["data/users/*/email/!", "data/users/*/.size/!", "/users/*/!",
                   "(set data/users/*/email/! 1)", "(Path [0] `!)",
                   "(Path #\"^a\" `? `!)"]:
      try:
        discard compileSource(source)
        fail()
      except GeneError as error:
        check BangAfterPluralError in error.msg
    for source in ["data/users/!/*/email", "data/users/*/email/?", "data/!/0/!"]:
      discard compileSource(source)

suite "vm — static path instructions":
  test "a simple path or run after a send uses one constant operand":
    for source in ["data/a/0/b/1", "data/.test/0/b"]:
      let chunk = compileSource(source)
      check chunk.instructions[^2].op == opGetPath
      let path = chunk.constants[chunk.instructions[^2].intArg]
      check path.body.len == (if source == "data/a/0/b/1": 4 else: 2)
      for part in path.body: check part.isStaticPathSegment
    for source in ["/a/0/b/1", "data/a/%i/b", "data/a/?/b", "data/a/*/b",
                   "(set data/a/%i/b 1)", "(set data/a/?/b 1)"]:
      for inst in compileSource(source).instructions:
        check inst.op notin {opGetPath, opSetStaticPath}

  test "static reads and writes roundtrip and preserve missing versus stored nil":
    let chunk = compileSource("""
      (let data {^rows [{^items nil}]})
      (let absent data/rows/1/items/.size)
      (let present (try data/rows/0/items/.size catch Fault "fault"))
      (set data/rows/-1/items [1 2])
      [absent present data/rows/0/items/.size]
    """)
    let artifact = ExecutableGir(entryIdentity: "test/static-path",
      modules: @[CompiledModule(identity: "test/static-path", chunk: chunk,
        compileInterface: CompileNamespaceInterface(
          entries: initTable[string, CompileInterfaceEntry]()))])
    let restored = decodeExecutableGir(encodeExecutableGir(artifact))
    check run(restored.modules[0].chunk, newGlobalScope()).print() == "[nil \"fault\" 2]"
    var write = -1
    for inst in chunk.instructions:
      if inst.op == opSetStaticPath: write = inst.intArg
    require write >= 0
    chunk.constants[write] = newNode(newSym("Path"), body = @[newSym("rows"), newSym("*")])
    expect ValueError:
      discard decodeExecutableGir(encodeExecutableGir(artifact))

suite "vm — fused stdlib paths":
  test "static paths fuse while dynamic message and special paths keep their forms":
    let chunk = compileSource("$math/pi")
    check chunk.instructions[0].op == opLoadStdlibPath
    check chunk.stdlibCacheSlots == 3
    for source in ["$this_mod", "$this_pkg", "($math/.size)",
                   "(let key \"pi\") $math/%key"]:
      let other = compileSource(source)
      for inst in other.instructions:
        check inst.op != opLoadStdlibPath

  test "one chunk respects separate module roots and host-local shadowing":
    let chunk = compileSource("$math/value")
    let first = testStdlibRoot("first")
    let second = testStdlibRoot("second")
    check run(chunk, first).print() == "\"first\""
    check run(chunk, second).print() == "\"second\""
    check run(chunk, first).print() == "\"first\""
    let child = newScope(first)
    let localGene = newScope()
    localGene.define("math", testNamespace("math", "shadow"))
    child.define("gene", newNamespace("gene", localGene))
    check run(chunk, child).print() == "\"shadow\""
    check run(chunk, first).print() == "\"first\""

  test "member and intermediate namespace replacement invalidate borrowed entries":
    let root = testStdlibRoot("first")
    let chunk = compileSource("$math/value")
    check run(chunk, root).print() == "\"first\""
    let geneScope = root.lookup("gene").nsScope
    geneScope.lookup("math").nsScope.assign("value", newStr("second"))
    check run(chunk, root).print() == "\"second\""
    geneScope.assign("math", testNamespace("math", "replacement"))
    GC_fullCollect()
    check run(chunk, root).print() == "\"replacement\""
    let middle = newScope()
    middle.define("leaf", testNamespace("leaf", "deep"))
    geneScope.define("nested", newNamespace("nested", middle))
    let deep = compileSource("$nested/leaf/value")
    check run(deep, root).print() == "\"deep\""
    middle.assign("leaf", testNamespace("leaf", "deep replacement"))
    GC_fullCollect()
    check run(deep, root).print() == "\"deep replacement\""
    root.assign("gene", testStdlibRoot("new root").lookup("gene"))
    GC_fullCollect()
    check run(chunk, root).print() == "\"new root\""
    when compileOption("threads") and defined(gcAtomicArc):
      check chunk.dispatchCache.len == 0

  test "slot writes and missing names remain visible":
    let root = newGlobalScope()
    discard run(compileSource("(ns example (var value \"first\"))"), root)
    let example = root.lookup("example")
    let isolated = testStdlibRoot("unused")
    isolated.lookup("gene").nsScope.assign("math", example)
    let chunk = compileSource("$math/value")
    check run(chunk, isolated).print() == "\"first\""
    let stamp = example.nsScope.namesGen
    example.nsScope.assign("value", newStr("second"))
    check example.nsScope.namesGen == stamp
    check run(chunk, isolated).print() == "\"second\""
    let missing = compileSource("$math/later")
    check run(missing, isolated).kind == vkNil
    example.nsScope.define("later", newStr("added"))
    check run(missing, isolated).print() == "\"added\""

  test "non-namespace members and missing-call argument errors keep ordinary traversal":
    let root = testStdlibRoot("unused")
    var fields = initPropTable()
    fields["value"] = newStr("map member")
    root.lookup("gene").nsScope.assign("math", newMap(fields))
    check run(compileSource("$math/value"), root).print() == "\"map member\""
    ck """
      (try ($math/nope ($parse/parse_int "bad"))
        catch ParseError "argument failed first")
    """, "\"argument failed first\""

  test "fused and expanded loads preserve results under a deadline":
    let fused = compileSource("$math/pi")
    let expanded = cloneCompiledChunk(fused)
    expanded.instructions.setLen(0)
    expanded.instructionLocs.setLen(0)
    expanded.stdlibCacheSlots = 0
    for i, inst in fused.instructions:
      if inst.op == opLoadStdlibPath:
        for part in [newInstruction(opLoadName, name = "gene"),
                     Instruction(op: opPushConst, intArg: inst.intArg),
                     Instruction(op: opApplySelectorTop)]:
          expanded.instructions.add part
          expanded.instructionLocs.add fused.instructionLocs[i]
      else:
        expanded.instructions.add inst
        expanded.instructionLocs.add fused.instructionLocs[i]
    for timeout in [0'i64, 1000'i64]:
      var outcomes: seq[string]
      for code in [fused, expanded]:
        let scope = newGlobalScope()
        scope.evalBudget = newExecutionBudget(-1, timeout)
        try: outcomes.add run(code, scope).print()
        except GeneError as error: outcomes.add error.msg
      check outcomes[0] == outcomes[1]

  test "GIR roundtrips extra cache layout and rejects corrupt offsets":
    let chunk = compileSource("[$math/pi $math/abs]")
    let artifact = ExecutableGir(entryIdentity: "test/stdlib",
      modules: @[CompiledModule(identity: "test/stdlib", chunk: chunk,
        macroExports: initTable[string, MacroDef](), syntaxFnExports: @[],
        compileInterface: CompileNamespaceInterface(
          entries: initTable[string, CompileInterfaceEntry]()))])
    let decoded = decodeExecutableGir(encodeExecutableGir(artifact))
    check decoded.modules[0].chunk.stdlibCacheSlots == chunk.stdlibCacheSlots
    check decoded.modules[0].chunk.dispatchCache.len == 0
    inc chunk.instructions[0].depth
    expect ValueError:
      discard decodeExecutableGir(encodeExecutableGir(artifact))

  test "a loop of fused loads still yields for cancellation and cleanup":
    withoutGeneWorkers:
      let scope = newGlobalScope()
      var cancelled = false
      try:
        discard run(compileSource("""
          (var started ($cell false))
          (var cleaned ($cell 0))
          (scope
            (let task (spawn ^lane root
              (try
                (started .set true)
                (while true ($math/abs -1))
                ensure (cleaned .set (+ cleaned/.get 1)))))
            (spawn ^lane root
              (do (while (! started/.get) ($sleep 0)) (task .cancel)))
            (await task))
        """), scope)
      except GeneCancel:
        cancelled = true
      check cancelled
      check scope.lookup("started").cellValue.boolVal
      check scope.lookup("cleaned").cellValue.intVal == 1

proc visitChunkTree(chunk: Chunk, visit: proc(chunk: Chunk)) =
  if chunk == nil:
    return
  visit(chunk)
  for body in chunk.subchunks: visitChunkTree(body, visit)
  for loop in chunk.forLoops: visitChunkTree(loop.body, visit)
  for match in chunk.matches:
    for clause in match.clauses: visitChunkTree(clause.body, visit)
    visitChunkTree(match.elseBody, visit)
  for attempt in chunk.tries:
    visitChunkTree(attempt.body, visit)
    for clause in attempt.catches: visitChunkTree(clause.body, visit)
    visitChunkTree(attempt.ensureBody, visit)
  for fn in chunk.functions: visitChunkTree(fn.chunk, visit)

proc countOps(chunk: Chunk, op: OpCode): int =
  var count = 0
  visitChunkTree(chunk, proc(body: Chunk) =
    for inst in body.instructions:
      if inst.op == op: inc count)
  count

proc expandFusedLocals(chunk: Chunk) =
  ## The rest of each fused sequence is still in place, so restoring the
  ## first instruction gives the unfused program.
  visitChunkTree(chunk, proc(body: Chunk) =
    for inst in body.instructions.mitems:
      case inst.op
      of opSetLocalPop: inst.op = opSetLocal
      of opCompareLocalsJumpIfFalse: inst.op = opLoadLocal
      of opCompareConstJumpIfFalse: inst.op = opNativeFastConst
      of opLoadLocalField: inst.op = opLoadLocal
      of opSend: inst.op = opResolveMessage
      of opSendLocal: inst.op = opLoadLocal
      of opSendOuterLocal: inst.op = opLoadOuterLocal
      else: discard)

suite "vm — fused local sequences":
  const fusedProgram = """
    (var trace [])
    (fn count_to [n]
      (var i 0)
      (var total 0)
      (var half (/ n 2))
      (while (< i n)
        # The then branch jumps to the opPop kept after the else branch's set.
        (if (>= i half) (set total (+ total i)) else (set total (- total 1)))
        (if (!= i half) (trace .push i) else nil)
        # A comparison with a constant, on a computed operand.
        (if (== (// i 2) 0) (set total (+ total 100)) else nil)
        (set i (+ i 1)))
      total)
    (fn floats [x]
      # Float operands take the unfused path one instruction at a time.
      (var y 0.5)
      (while (< y x) (set y (+ y 1.0)))
      (if (> y 1.0) y else 0.0))
    (fn wide [v]
      # So does a big Int compared with a constant.
      (if (> (* v v) 0) "positive" else "other"))
    (fn store [value]
      (var k : Int 0)
      (set k value)
      k)
    (type Point ^props {^x Int ^y Int ^missing Int?})
    (fn fields [p row]
      # One-key reads of an instance and a Map, and a missing key of each:
      # the instance's (an omitted optional field) takes the general path.
      [(+ p/x p/y) row/amount ($absent? row/missing) ($absent? p/missing)])
    [(count_to 6) (floats 2.0) (wide 9223372036854775807)
     (try (store "text") "unreached" catch Fault "store failed")
     (fields (Point ^x 3 ^y 4) {^amount 5})
     trace]
  """

  test "loops, branches, field reads and dropped stores compile to fused sequences":
    let chunk = compileSource(fusedProgram)
    check chunk.countOps(opSetLocalPop) >= 4
    check chunk.countOps(opCompareLocalsJumpIfFalse) >= 3
    check chunk.countOps(opCompareConstJumpIfFalse) >= 3
    check chunk.countOps(opLoadLocalField) >= 4
    check "opCompareLocalsJumpIfFalse slot=" in disassemble(chunk)
    check run(chunk, newGlobalScope()).print() ==
      "[309 2.5 \"positive\" \"store failed\" [7 5 true true] [0 1 2 4 5]]"

  test "fused and expanded sequences preserve results and traces under a deadline":
    let fused = compileSource(fusedProgram)
    let expanded = cloneCompiledChunk(fused)
    expanded.expandFusedLocals()
    check expanded.countOps(opSetLocalPop) == 0
    check expanded.countOps(opCompareLocalsJumpIfFalse) == 0
    check expanded.countOps(opCompareConstJumpIfFalse) == 0
    check expanded.countOps(opLoadLocalField) == 0
    for timeout in [0'i64, 1000'i64]:
      var outcomes: seq[string]
      for code in [fused, expanded]:
        let scope = newGlobalScope()
        scope.evalBudget = newExecutionBudget(-1, timeout)
        var outcome = ""
        try:
          outcome = run(code, scope).print()
        except GeneError as error:
          outcome = error.msg & " at " & $error.loc.line & ":" & $error.loc.col
        var traced = "undefined"
        try: traced = scope.lookup("trace").print()
        except GeneError: discard
        outcomes.add outcome & " trace " & traced
      check outcomes[0] == outcomes[1]

  test "GIR keeps fused sequences and rejects one without its tail":
    let chunk = compileSource(fusedProgram)
    var artifact = ExecutableGir(entryIdentity: "test/fused",
      modules: @[CompiledModule(identity: "test/fused", chunk: chunk,
        macroExports: initTable[string, MacroDef](), syntaxFnExports: @[],
        compileInterface: CompileNamespaceInterface(
          entries: initTable[string, CompileInterfaceEntry]()))])
    let decoded = decodeExecutableGir(encodeExecutableGir(artifact))
    check decoded.modules[0].chunk.countOps(opCompareLocalsJumpIfFalse) ==
      chunk.countOps(opCompareLocalsJumpIfFalse)
    check run(decoded.modules[0].chunk, newGlobalScope()).print() ==
      "[309 2.5 \"positive\" \"store failed\" [7 5 true true] [0 1 2 4 5]]"
    for fused in [opSetLocalPop, opCompareLocalsJumpIfFalse,
                  opCompareConstJumpIfFalse, opLoadLocalField]:
      let corrupt = cloneCompiledChunk(chunk)
      var broken = false
      visitChunkTree(corrupt, proc(body: Chunk) =
        for i, inst in body.instructions:
          if not broken and inst.op == fused:
            body.instructions[i + 1].op = opNoop
            broken = true)
      check broken
      artifact.modules[0].chunk = corrupt
      expect ValueError:
        discard decodeExecutableGir(encodeExecutableGir(artifact))

  test "a fused loop still yields for cancellation and cleanup":
    withoutGeneWorkers:
      let scope = newGlobalScope()
      var cancelled = false
      let chunk = compileSource("""
        (var started ($cell false))
        (var cleaned ($cell 0))
        (fn spin [n]
          (var i 0)
          (while (< i n) (set i (+ i 1)))
          i)
        (scope
          (let task (spawn ^lane root
            (try
              (started .set true)
              (spin 1000000000)
              ensure (cleaned .set (+ cleaned/.get 1)))))
          (spawn ^lane root
            (do (while (! started/.get) ($sleep 0)) (task .cancel)))
          (await task))
      """)
      check chunk.countOps(opSetLocalPop) >= 1
      check chunk.countOps(opCompareLocalsJumpIfFalse) >= 1
      try:
        discard run(chunk, scope)
      except GeneCancel:
        cancelled = true
      check cancelled
      check scope.lookup("started").cellValue.boolVal
      check scope.lookup("cleaned").cellValue.intVal == 1

suite "vm — fused sends":
  const sendProgram = """
    (type Point ^props {^x Int ^y Int ^missing Int?})
    (type Counter ^props {^value Int}
      (message add [amount] (+ self/value amount)))
    (fn plain_args [n]
      # Local, constant, outer-local and one-key-read arguments, a zero-argument
      # send in both spellings, and a send with three arguments.
      (let xs [])
      (let m {})
      (let row {^key "k" ^amount 2})
      (repeat i in n
        (xs .push i)
        (m .put "a" i)
        (m .put row/key row/amount))
      (var seen [])
      (for x in xs (seen .push n))
      (let ys [9 9 9 9])
      (ys .set 1 n)
      (let double (fn [v] (* v 2)))
      [xs/.size (xs .size) (m .get "a") (m .get row/key) seen ys (xs .map double)])
    (fn instance_args [p]
      # An instance field argument, and an omitted optional one, which is read
      # by the general path.
      (let out [])
      (out .push p/x)
      (out .push p/missing)
      out)
    (fn method_send [n]
      # A Gene message body is not a native: the send runs unfused.
      (let c (Counter ^value 10))
      (var total 0)
      (repeat i in n (set total (+ total (c .add i))))
      total)
    (fn callback [n]
      # A native that calls back into Gene code, which rebinds the receiver's
      # variable while the native runs.
      (var box ($cell 0))
      (let held box)
      (let step (fn [v] (set box ($cell -1)) (+ v n)))
      (repeat i in 3 (held .update step))
      [(held .get) (box .get)])
    (fn undefined_arg [flag]
      # The resolution runs first, so an unknown message is reported before an
      # argument whose slot was never defined.
      (let xs [1])
      (if flag (var y 1))
      (try (xs .bogus y) catch MessageFault "message" catch Fault "argument"))
    (fn native_error [xs]
      # A native that fails reports the call's location.
      (xs .set 7 0))
    (fn optional_send [xs]
      # The absence guard runs before the resolution and jumps past the whole
      # fused sequence.
      (let none nil)
      [(none ?.push 1) (xs ?.push 2) xs])
    [(plain_args 3) (instance_args (Point ^x 3 ^y 4)) (method_send 4)
     (callback 5) (undefined_arg false) (undefined_arg true)
     (try (native_error [1 2]) catch Fault $err/.message) (optional_send [1])]
  """
  const sendResult =
    "[[3 3 2 2 [3 3 3] [9 3 9 9] [0 2 4]] [3 nil] 46 [15 -1] \"message\" " &
    "\"message\" \"List/set index out of range: 7\" [nil 2 [1 2]]]"

  test "sends with plain-read arguments compile to fused sends":
    let chunk = compileSource(sendProgram)
    check chunk.countOps(opSend) >= 12
    check chunk.countOps(opSendLocal) >= 3
    check chunk.countOps(opSendOuterLocal) >= 1
    check "opSend name=push" in disassemble(chunk)
    check run(chunk, newGlobalScope()).print() == sendResult

  test "sends borrow only operands whose slots nothing nested can assign":
    proc borrowed(source: string): int =
      let chunk = compileSource(source)
      chunk.countOps(opSendLocal) + chunk.countOps(opSendOuterLocal)
    # A let, a var the function itself assigns, a parameter, a constant, and
    # an outer local read from a loop body.
    check borrowed("(fn f [n] (let xs []) (var k 1) (set k 2) " &
                   "(xs .push k) (xs .push n) (xs .push \"a\") xs)") == 3
    # The loop is inline now, so its send exists once in the inline body and
    # once in the stream fallback; both are borrowed.
    check borrowed("(fn f [xs] (for x in [1 2] (xs .push x)) xs)") == 2
    # A closure, a task or a loop body that assigns the receiver or an
    # argument, a by-name reach into the scope, and a module-level receiver.
    check borrowed("(fn f [] (var xs []) (let g (fn [] (set xs []))) " &
                   "(xs .push 1) g)") == 0
    check borrowed("(fn f [] (var k 1) (let xs []) " &
                   "(for x in [1 2] (set k ($to_str x))) (xs .push k))") == 0
    check borrowed("(fn f [] (var xs []) (spawn (set xs [])) (xs .push 1))") == 0
    check borrowed("(fn f [] (let xs []) (let e (env)) (xs .push 1))") == 0
    check borrowed("(let xs []) (xs .push 1)") == 0
    # A one-key read argument is not borrowed; the send stays fused.
    let fieldArg = compileSource(
      "(fn f [row] (let xs []) (xs .push row/key))")
    check fieldArg.countOps(opSendLocal) == 0
    check fieldArg.countOps(opSend) == 1

  test "a send with a computed argument or named arguments stays unfused":
    for source in ["(fn f [n] (let xs []) (xs .push (+ n 1)))",
                   "(fn f [n] (let m {}) (m .put \"a\" ($to_str n)))",
                   "(type T ^props {} (message m [^k] k)) ((T) .m ^k 1)"]:
      check compileSource(source).countOps(opSend) == 0

  test "fused and expanded sends preserve results, errors and deadlines":
    let fused = compileSource(sendProgram)
    let expanded = cloneCompiledChunk(fused)
    expanded.expandFusedLocals()
    check expanded.countOps(opSend) == 0
    for timeout in [0'i64, 1000'i64]:
      var outcomes: seq[string]
      for code in [fused, expanded]:
        let scope = newGlobalScope()
        scope.evalBudget = newExecutionBudget(-1, timeout)
        var outcome = ""
        try:
          outcome = run(code, scope).print()
        except GeneError as error:
          outcome = error.msg & " at " & $error.loc.line & ":" & $error.loc.col
        outcomes.add outcome
      check outcomes[0] == outcomes[1]
    # An uncaught native failure is located at the send in both forms.
    let failing = compileSource("(fn f [xs] (xs .set 7 0))\n(f [1 2])")
    let failingExpanded = cloneCompiledChunk(failing)
    failingExpanded.expandFusedLocals()
    var locations: seq[string]
    for code in [failing, failingExpanded]:
      try:
        discard run(code, newGlobalScope())
        locations.add "no error"
      except GeneError as error:
        locations.add error.msg & " at " & $error.loc.line & ":" & $error.loc.col
    check locations[0] == locations[1]
    check locations[0] != "no error"

  test "GIR keeps fused sends and rejects one without its tail":
    let chunk = compileSource(sendProgram)
    var artifact = ExecutableGir(entryIdentity: "test/sends",
      modules: @[CompiledModule(identity: "test/sends", chunk: chunk,
        macroExports: initTable[string, MacroDef](), syntaxFnExports: @[],
        compileInterface: CompileNamespaceInterface(
          entries: initTable[string, CompileInterfaceEntry]()))])
    let decoded = decodeExecutableGir(encodeExecutableGir(artifact))
    check decoded.modules[0].chunk.countOps(opSend) == chunk.countOps(opSend)
    check run(decoded.modules[0].chunk, newGlobalScope()).print() == sendResult
    let corrupt = cloneCompiledChunk(chunk)
    var broken = false
    visitChunkTree(corrupt, proc(body: Chunk) =
      for i, inst in body.instructions:
        if not broken and inst.op == opSend:
          let call = body.instructions.fusedSendCall(i)
          body.instructions[call].op = opNoop
          broken = true)
    check broken
    artifact.modules[0].chunk = corrupt
    expect ValueError:
      discard decodeExecutableGir(encodeExecutableGir(artifact))

  test "GIR re-derives borrowed sends instead of trusting them":
    # `box` is reassigned by a closure, so its sends must not borrow it. A
    # payload that marks one anyway is decoded with the mark removed.
    let chunk = compileSource(sendProgram)
    let borrowedCount = chunk.countOps(opSendLocal) + chunk.countOps(opSendOuterLocal)
    check borrowedCount >= 3
    let forged = cloneCompiledChunk(chunk)
    var marked = 0
    visitChunkTree(forged, proc(body: Chunk) =
      for i, inst in body.instructions:
        if inst.op == opLoadLocal and i + 1 < body.instructions.len and
            body.instructions[i + 1].op == opSend and
            body.instructions.fusedSequenceFollows(i, opSendLocal):
          body.instructions[i].op = opSendLocal
          inc marked)
    check marked >= 1
    var artifact = ExecutableGir(entryIdentity: "test/borrow",
      modules: @[CompiledModule(identity: "test/borrow", chunk: forged,
        macroExports: initTable[string, MacroDef](), syntaxFnExports: @[],
        compileInterface: CompileNamespaceInterface(
          entries: initTable[string, CompileInterfaceEntry]()))])
    let decoded = decodeExecutableGir(encodeExecutableGir(artifact)).modules[0].chunk
    check decoded.countOps(opSendLocal) + decoded.countOps(opSendOuterLocal) ==
      borrowedCount
    check run(decoded, newGlobalScope()).print() == sendResult

  test "the GIR codec rejects live StrBuilder constants":
    var original = CompiledModule(identity: "test/strbuilder-codec",
      chunk: newChunk())
    original.chunk.constants.add newStrBuilder("hello")
    expect ValueError:
      discard cloneCompiledModule(original)

  test "cloned chunks and modules keep their borrowed sends":
    # Restoring a copy clears every borrow mark, then derives them again.
    proc borrowedSends(chunk: Chunk): int =
      chunk.countOps(opSendLocal) + chunk.countOps(opSendOuterLocal)
    let chunk = compileSource(sendProgram)
    let expected = chunk.borrowedSends()
    check expected >= 3
    let module = CompiledModule(identity: "test/clone", chunk: chunk,
      macroExports: initTable[string, MacroDef](), syntaxFnExports: @[],
      compileInterface: CompileNamespaceInterface(
        entries: initTable[string, CompileInterfaceEntry]()))
    let copies = [cloneCompiledChunk(chunk), cloneCompiledModule(module).chunk,
                  cloneModuleExecutionTemplate(module).chunk]
    for copy in copies:
      check copy.borrowedSends() == expected
    check run(copies[0], newGlobalScope()).print() == sendResult

  test "closures and spawned tasks borrow only their own slots":
    proc borrowed(source: string): int =
      let chunk = compileSource(source)
      chunk.countOps(opSendLocal) + chunk.countOps(opSendOuterLocal)
    # Each can run while its maker is suspended, and resume it: a closure a
    # generator yields, here, pulls that generator, which assigns `xs`.
    check borrowed("(fn f [] (let xs [1 2 3]) (spawn xs/.size))") == 0
    check borrowed("(fn f [] (let c ($cell 0)) (fn [] (c .get)))") == 0
    check borrowed("(fn ^^generator g [] (var xs [1]) " &
                   "(yield (fn [s] (s .into xs))) (set xs []) (yield 2))") == 0
    # Their own slots, read from their own loop bodies, are borrowed.
    check borrowed("(fn f [] (fn [] (let xs []) " &
                   "(for x in [1 2] (xs .push x)) xs))") == 2
    check borrowed("(fn f [] (spawn (do (let xs []) " &
                   "(for x in [1 2] (xs .push x)) xs)))") == 2

  test "the capture walkers read a fused outer-local receiver":
    # opSendOuterLocal reads the slot its opLoadOuterLocal did. The compiler
    # no longer marks one that reaches past a closure or a task, but the
    # walkers do not depend on that: marked by hand, the receiver is still
    # captured by the spawned task and still makes the closure not Send.
    proc markOuterReceivers(chunk: Chunk): int =
      var marked = 0
      visitChunkTree(chunk, proc(body: Chunk) =
        for i in 0 ..< body.instructions.len:
          if body.instructions[i].op == opLoadOuterLocal and
              body.instructions.fusedSequenceFollows(i, opSendOuterLocal):
            body.instructions[i].op = opSendOuterLocal
            inc marked)
      marked
    let spawned = compileSource(
      "(fn f [] (let xs [1 2 3]) (await (spawn xs/.size))) (f)")
    check spawned.markOuterReceivers() == 1
    check run(spawned, newGlobalScope()).print() == "3"
    let closure = compileSource("""
      (fn make [] (let c ($cell 0)) (fn [] (c .get)))
      (let channel ($channel))
      (try (channel .try_send (make)) catch TypeFault "not Send")
    """)
    check closure.markOuterReceivers() == 1
    check run(closure, newGlobalScope()).print() == "\"not Send\""

proc callProtos(chunk: Chunk): seq[FunctionProto] =
  ## Every function and type-direct message compiled in `chunk`'s tree.
  let found = new seq[FunctionProto]
  visitChunkTree(chunk, proc(body: Chunk) =
    for fn in body.functions: found[].add fn
    for typ in body.typeProtos:
      for message in typ.messages: found[].add message.fn)
  found[]

suite "vm — send cache and types declared in functions":
  # The per-site send cache compares the receiver type's address. A type or enum
  # declared inside a function is freed with the call, and the next call's
  # declaration can take its address, so a cached entry would match a different
  # type and call a callee the old one owned ("function has no VM code").
  test "a type declared in a function and sent to at one site, call after call":
    ck """(fn raise_local []
            (type Local : Error
              (message message [] : Str ^errors [] ^^override self/_msg))
            (fail (Local ^_msg "local")))
          (var n 0)
          (repeat 60 (try (raise_local) catch Error (do $err/.message (set n (+ n 1)))))
          n""", "60"

  test "a type with an ordinary message declared in a function":
    ck """(fn make [k]
            (type Box ^props {^v Int} (message get [] self/v))
            (Box ^v k))
          (var total 0)
          (repeat 60 (set total (+ total ((make 2) .get))))
          total""", "120"

  test "an enum declared in a function and sent to at one site":
    ck """(fn degrees []
            (enum Direction north east
              (message degrees [self] : Int (* (self .ordinal) 90)))
            (Direction/east .degrees))
          (var n 0)
          (repeat 60 (set n (+ n (degrees))))
          n""", "5400"

suite "vm — small integer closures":
  test "closures sharing code read their own captures and preserve numeric promotion":
    ck """(fn scale [k] (fn [x] (* x k)))
          (let a (scale 3))
          (let b (scale 7))
          (let choices [a b])
          [(a 4) (b 4) (choices/0 0.5) (a 140737488355327)
           ((scale 140737488355327) 140737488355327)]""",
       "[12 28 1.5 422212465065981 19807040628565802923409276929]"

  test "fallback runs effects once and reports the ordinary division error":
    ck """(fn logged [k log] (fn [x] (let y (+ k x)) (log .push x) y))
          (let log [])
          (let f (logged 7 log))
          [(f 3) log]""", "[10 [3]]"
    expect GeneError:
      discard runStr("""(fn make_rem [d] (fn [x] (// x d)))
                        (let f (make_rem 0))
                        (+ 1 (f 42))""")

  when defined(geneFastLoopTests):
    test "eligible closures stay fast through GIR cloning":
      const source = """(fn scale [k] (fn [x] (+ (* x k) 1)))
                        (let f (scale 3))
                        (let choices [f])
                        [(f 4) (choices/0 6) (f 0.5) (f 140737488355327)]"""
      let original = compileSource(source)
      let cloned = cloneCompiledChunk(original)
      for chunk in [original, cloned]:
        let before = smallIntClosureAttempts
        check run(chunk, newGlobalScope()).print() == "[13 19 2.5 422212465065982]"
        check smallIntClosureAttempts - before == 3
      # A semantically equal body the leaf derivation rejects answers the same
      # through the ordinary path, and never enters the helper.
      let ordinary = compileSource("""(fn scale [k] (fn [x] (let one 1) (+ (* x k) one)))
                                       (let f (scale 3))
                                       (let choices [f])
                                       [(f 4) (choices/0 6) (f 0.5) (f 140737488355327)]""")
      let before = smallIntClosureAttempts
      check run(ordinary, newGlobalScope()).print() == "[13 19 2.5 422212465065982]"
      check smallIntClosureAttempts == before

    test "ineligible code and non-small arguments skip helper entry":
      let before = smallIntClosureAttempts
      ck """(fn branching [k]
              (fn [x] (if (< x k) (+ x k) else (- x k))))
            (fn scale [k] (fn [x] (* x k)))
            (let branch (branching 3))
            (let fast (scale 3))
            [(branch 5) (fast 0.5)]""", "[2 1.5]"
      check smallIntClosureAttempts == before

suite "vm — scopeless field reads":
  const fieldProgram = """
    (type Point ^props {^x Int ^y Int ^z Int?})
    (type Counter ^props {^value Int ^missing Int?}
      (message add [amount] (+ self/value amount))
      (message left [] self/missing))
    (fn sum [p] (+ p/x p/y))
    (fn get_key [m] m/key)
    (fn missing [p] p/z)
    (fn member [ns] ns/inner)
    (ns box (let inner 5))
    (fn loop_calls [n]
      (let p (Point ^x 3 ^y 4))
      (let c (Counter ^value 10))
      (var total 0)
      (repeat i in n (set total (+ total (+ (sum p) (c .add i)))))
      total)
    [(loop_calls 5) (get_key {^key "k"}) (get_key {}) (missing (Point ^x 1 ^y 2))
     ((Counter ^value 1) .left) (member box)
     (try (sum {^x 1 ^y "a"}) catch Fault $err/.message)]
  """
  const fieldResult =
    "[95 \"k\" nil nil nil 5 \"+ expects numbers, got vkString\"]"

  test "bodies that read one-key fields of their parameters run scopeless":
    let chunk = compileSource(fieldProgram)
    var admitted: seq[string]
    for proto in chunk.callProtos:
      if proto.scopelessChunk != nil and proto.scopelessReadsFields:
        admitted.add proto.name
    check admitted.len >= 5
    for name in ["sum", "get_key", "missing", "member", "add"]:
      check name in admitted
    # A message segment, a longer path, or a send keeps the scope.
    for source in ["(fn f [p] p/.size)", "(fn f [p] p/a/b)",
                   "(fn f [p] (p .get \"a\"))"]:
      for proto in compileSource(source).callProtos:
        check proto.scopelessChunk == nil

  test "scopeless and scoped field reads give the same results":
    let scopeless = compileSource(fieldProgram)
    let scoped = cloneCompiledChunk(scopeless)
    for proto in scoped.callProtos:
      proto.scopelessChunk = nil
    var outcomes: seq[string]
    for code in [scopeless, scoped]:
      try:
        outcomes.add run(code, newGlobalScope()).print()
      except GeneError as error:
        outcomes.add error.msg
    check outcomes[0] == outcomes[1]
    check outcomes[0] == fieldResult

suite "vm — scalar call binding":
  test "compiler admits only the supported calling shapes":
    for source in [
      "(fn f [x : F64] : F64 (if (> x 0.0) x else 0.0))",
      "(fn f [x : Str] (if (== x \"\") \"empty\" else x))",
      "(fn f [x : Any] : Any (if ($absent? x) nil else x))",
      "(fn f [x : Int] (if (> x 0) x else 0))",
      "(fn f [] : Str (if true \"a\" else \"b\"))"]:
      let proto = compileSource(source).functions[^1]
      check proto.fastBindPositionalScalars
      check not proto.simpleCall
    for source in [
      "(fn f [x : I8] x)",
      "(fn f [x : Str = \"a\"] x)",
      "(fn f [^x : Str] x)",
      "(fn f [xs... : Str] xs)",
      "(fn (f item) [x : item] x)",
      "(fn f ^^generator [x : Int] (yield x))"]:
      check not compileSource(source).functions[^1].fastBindPositionalScalars

  test "GIR retains and validates the scalar binding proof":
    let chunk = compileSource("(fn f [x : Str] : Str (if (== x \"\") \"a\" else x)) (f \"ok\")")
    let artifact = ExecutableGir(entryIdentity: "test/scalar",
      modules: @[CompiledModule(identity: "test/scalar", chunk: chunk,
        macroExports: initTable[string, MacroDef](), syntaxFnExports: @[],
        compileInterface: CompileNamespaceInterface(
          entries: initTable[string, CompileInterfaceEntry]()))])
    let decoded = decodeExecutableGir(encodeExecutableGir(artifact))
    check decoded.modules[0].chunk.functions[0].fastBindPositionalScalars
    check run(decoded.modules[0].chunk, newGlobalScope()).print() == "\"ok\""
    chunk.functions[0].paramTypes[0] = newSym("I8")
    expect ValueError:
      discard encodeExecutableGir(artifact)

  test "captured parameter setters keep the activation contract":
    ck """
      (fn setter [x : Str] : Any (fn [value] (set x value) x))
      (let write (setter "first"))
      (let valid (write "second"))
      (let failure (try (write 7) catch TypeFault $err/where))
      [valid failure (write "third")]
    """, "[\"second\" \"set 'x'\" \"third\"]"

  test "host scope access sees parameter names and enforces typed updates":
    let scope = newGlobalScope()
    scope.define("parameter_x", newNativeCallFn("parameter_x", nativeParameterX))
    check run(compileSource("""
      (fn read [x : Str] : Str (parameter_x))
      (fn update [x : Str] : Str (parameter_x "changed"))
      (fn reject [x : Str] : Str (parameter_x 7))
      [(read "initial") (update "initial")
       (try (reject "initial") catch TypeFault $err/where)
       (read "last")]
    """), scope).print() ==
      "[\"initial\" \"changed\" \"set 'x'\" \"last\"]"

  test "host scope access from every kind of call in a typed body":
    let scope = newGlobalScope()
    scope.define("parameter_x", newNativeCallFn("parameter_x", nativeParameterX))
    check run(compileSource("""
      (type T ^props {^n Int})
      (let known parameter_x)
      (fn slot0 [x : T] : T (known) x)
      (fn slot1 [x : T, y : T] : T (known y) x)
      (fn many [x : T, y : T] : T (known y y) x)
      (fn local [x : Int] : Int (let k (+ x 1)) (known k) (+ x k))
      (fn bad [x : T] : T (known 5) x)
      (let a (T ^n 1)) (let b (T ^n 2))
      [(slot0 a) (slot1 a b) (many a b) (local 5)
       (try (bad a) catch TypeFault $err/where) a]
    """), scope).print() ==
      "[((type T) ^n 1) ((type T) ^n 2) ((type T) ^n 2) 12 \"set 'x'\" ((type T) ^n 1)]"

  test "direct outer computed spread and callback calls share scalar checks":
    ck """
      (fn number [x : F64] : F64 (if (> x 0.0) (+ x 1.0) else 0.0))
      (fn outer [] : F64 (number 2.0))
      [(number 1.0) (outer) ((if true number else nil) 3.0)
       (number [4.0]...) ($map [5.0 6.0] number)
       (try (number 1) catch TypeFault $err/where)]
    """, "[2.0 3.0 4.0 5.0 [6.0 7.0] \"parameter 'x'\"]"

  test "pooled scalar and Any calls do not retain another call's contract":
    ck """
      (fn text [x : Str] : Str (if (== x "") "empty" else x))
      (fn dynamic [x : Any] : Any (set x [x]) x)
      (fn integer [x : Int] (if (> x 0) x else 0))
      (var last nil)
      (repeat i in 100
        (text "ok")
        (integer 1)
        (set last (dynamic "value")))
      [last (try (text 1) catch TypeFault $err/where) (integer 2)]
    """, "[[\"value\"] \"parameter 'x'\" 2]"

suite "vm — plain native dispatch":
  test "zero local outer computed and variadic calls keep returned heap values":
    let scope = newGlobalScope()
    scope.define("identity", newNativeFn("identity", nativeIdentity))
    scope.define("pack", newNativeFn("pack", nativePack))
    check run(compileSource("""
      (let zero pack)
      (let outer identity)
      (fn invoke []
        (let local identity)
        [(zero) (local ["one"]) (outer ["outer"])
         ((if true identity else pack) ["computed"])
         (pack "x" 2 true) ((if true pack else identity) "a" 2)])
      [(zero) (invoke)]
    """), scope).print() ==
      "[[] [[] [\"one\"] [\"outer\"] [\"computed\"] [\"x\" 2 true] [\"a\" 2]]]"

  test "arity errors leave the stack usable and named calls keep their validation":
    let scope = newGlobalScope()
    scope.define("identity", newNativeFn("identity", nativeIdentity))
    check run(compileSource("""
      (try (identity) catch Fault nil)
      (identity "ok")
    """), scope).print() == "\"ok\""
    expect GeneError:
      discard run(compileSource("(identity ^extra 1 \"ignored\")"), scope)

  test "plain natives can reenter Gene callbacks":
    let scope = newGlobalScope()
    scope.define("reenter", newNativeFn("reenter", nativeReenter))
    check run(compileSource("""
      (fn increment [x] (if (> x 0) (+ x 1) else 0))
      [(reenter increment 41) ((if true reenter else nil) increment 9)]
    """), scope).print() == "[42 10]"

  test "plain-native bridges preserve timer suspension and frame requests":
    withoutGeneWorkers:
      let scope = newGlobalScope()
      scope.define("bridge", newNativeFn("bridge", nativeBridge))
      nativeBridgeScope = scope
      try:
        nativeBridgeTarget = scope.lookup("gene").nsScope.lookup("sleep")
        check run(compileSource("""
          (let job (spawn (do (bridge 1) 42)))
          (await job)
        """), scope).print() == "42"
        let mappedScope = newGlobalScope()
        mappedScope.define("bridge", newNativeFn("bridge", nativeBridge))
        nativeBridgeScope = mappedScope
        nativeBridgeTarget = mappedScope.lookup("gene").nsScope.lookup("map")
        check run(compileSource("""
          (let mapped (spawn
            ((if true bridge else nil) [1 2]
              (fn [x] ($sleep 1) (+ x 1)))))
          (await mapped)
        """), mappedScope).print() == "[2 3]"
      finally:
        nativeBridgeTarget = NIL
        nativeBridgeScope = nil

suite "vm — named arguments":
  test "function calls bind node props to named parameters":
    ck "(var draw (fn [shape ^color] [shape color])) (draw ^color \"red\" \"circle\")",
       "[\"circle\" \"red\"]"
  test "named argument values are evaluated":
    ck "(var draw (fn [shape ^color] [shape color])) (draw ^color (+ 1 2) 5)",
       "[5 3]"
  test "named parameters can bind to a custom local":
    ck "(var draw (fn [shape ^color:c] [shape c])) (draw ^color \"blue\" \"square\")",
       "[\"square\" \"blue\"]"
  test "missing and unexpected named arguments raise":
    expect GeneError: discard runStr("(var draw (fn [shape ^color] [shape color])) (draw \"circle\")")
    expect GeneError: discard runStr("(var draw (fn [shape ^color] [shape color])) (draw ^width 2 \"circle\")")
  test "native functions reject named arguments":
    expect GeneError: discard runStr("(+ ^base 1 2)")
  test "native call envelope carries named arguments":
    let scope = newGlobalScope()
    scope.define("native-envelope",
                 newNativeCallFn("native-envelope", nativeEnvelopeEcho))
    check run(compileSource("(native-envelope ^scale 3 4)"), scope).print() ==
      "[\"native-envelope\" 1 1 scale 3 4]"

suite "vm — rest parameters":
  test "rest parameter gathers extra positional args":
    ck "(var collect (fn [head tail...] [head tail])) (collect 1 2 3 4)",
       "[1 [2 3 4]]"
  test "rest parameter can gather zero args":
    ck "(var collect (fn [head tail...] [head tail])) (collect 1)",
       "[1 []]"
  test "rest-only functions gather all positional args":
    ck "(var all (fn [items...] items)) (all 1 (+ 1 1) 3)",
       "[1 2 3]"
  test "rest parameters still require fixed positional args":
    expect GeneError: discard runStr("(var collect (fn [head tail...] [head tail])) (collect)")
  test "rest and named parameters compose when named params come first":
    ck "(var f (fn [head ^scale, tail...] [head scale tail])) (f ^scale 9 1 2 3)",
       "[1 9 [2 3]]"

suite "vm — optional and default parameters":
  test "optional positional parameters use defaults":
    ck "(var f (fn [x : Int? = nil] x)) (f)", "nil"
    ck "(var f (fn [x : Int? = nil] x)) (f 7)", "7"
  test "positional defaults are evaluated at call time":
    ck "(var f (fn [x = 4] x)) (f)", "4"
    ck "(var f (fn [x = 4] x)) (f 9)", "9"
  test "positional defaults can reference earlier parameters":
    ck "(var f (fn [x y = (+ x 1)] y)) (f 4)", "5"
  test "defaults see the call-time captured scope":
    ck "(var base 1) (var f (fn [x = base] x)) (set base 2) (f)", "2"
  test "a nil-admitting named parameter is optional only with a default":
    ck "(var f (fn [^width : Int? = nil] width)) (f)", "nil"
    ck "(var f (fn [^width : Int?] width)) (f ^width 8)", "8"
    expect GeneError: discard runStr("(var f (fn [^width : Int?] width)) (f)")
  test "named defaults are evaluated at call time":
    ck "(var f (fn [base ^width = (+ base 1)] width)) (f 4)", "5"
    ck "(var f (fn [base ^width = (+ base 1)] width)) (f ^width 10 4)", "10"
  test "custom local named defaults bind the local":
    ck "(var f (fn [^width:w = 2] w)) (f)", "2"
  test "too many positional arguments still raise":
    expect GeneError: discard runStr("(var f (fn [x = 1] x)) (f 1 2)")

suite "vm — Paths":
  test "Path literals are first-class values":
    ck "/name", "(Path \"name\")"
    ck "(var get-name /name) (get-name {^name \"Ada\"})", "\"Ada\""
  test "expression paths apply static Paths to lexical values":
    ck "(var user {^name \"Ada\" ^age 37}) user/name", "\"Ada\""
    ck "(var user {^address {^city \"Raleigh\"}}) user/address/city", "\"Raleigh\""
  test "missing Path lookup propagates nil":
    ck "(var user {^name \"Ada\"}) user/missing/name", "nil"
    ck "(var user {^name nil}) user/name", "nil"
  test "Path options handle missing lookups explicitly":
    ck "(var fallback \"unknown\") " &
       "((Path ^default fallback \"name\") {^age 37})",
       "\"unknown\""
    ck "((Path ^default \"unknown\" \"name\") {^name nil})", "nil"
    # `^strict` was retired: a `!` guard says the same where it is written.
    ck "(try ((Path ^^strict \"name\") {^age 37}) catch Fault $err/.message)",
       "\"Path ^strict was retired; end the path with ! to require a value\""
    ck "(try ((Path \"name\" `!) {^age 37}) catch PathMissing $err/found)",
       "\"missing\""
    ck "(try ((Path \"name\" `!) {^name nil}) catch PathMissing $err/found)",
       "\"nil\""
  test "Paths read list indexes and path sends expose list behavior":
    ck "(var xs [10 20 30]) xs/1", "20"
    ck "(var xs [10 20 30]) xs/-1", "30"
    expect GeneError: discard runStr("(var xs [10 20 30]) xs/size")
    ck "(var xs [10 20 30]) [xs/.size xs/.empty? xs/.first xs/.last]",
       "[3 false 10 30]"
    ck "(var xs []) [xs/.empty? xs/.first xs/.last]", "[true nil nil]"
    ck "(fn size [xs] xs/.size) (size [1 2 3])", "3"
  test "Paths read node props, body indexes, and projections":
    ck "(var n (quote (user ^name \"Ada\" 10 20))) n/name", "\"Ada\""
    ck "(var n (quote (user ^name \"Ada\" 10 20))) n/1", "20"
    # A plain name reads a prop, never anatomy; the anatomy is explicit.
    ck "(var n (quote (user ^name \"Ada\" 10 20))) [n/head n/body]", "[nil nil]"
    ck "(var n (quote (user ^name \"Ada\" 10 20))) [n/%$head n/.body]",
       "[user [10 20]]"
  test "Path calls validate their call envelope":
    expect GeneError: discard runStr("(/name)")
    expect GeneError: discard runStr("(/name ^unused 1 {^name \"Ada\"})")

  test "a Path reads a stream's items only through an explicit $map stage":
    ck "(var users [{^name \"Ada\"} {^age 37} {^name \"Bob\"}]) " &
       "(var names ((Path $to_stream ($map /name)) users)) " &
       "[(names .next) (names .next) (names .has_next)]",
       "[\"Ada\" nil true]"
    expect GeneError:
      discard runStr("(var users [{^name \"Ada\"}]) users/%$to_stream/name")

  test "first-class Paths map over streams with $map":
    ck "(var get-name /name) " &
       "(var names ($map ($to_stream [{^name \"Ada\"} {^name \"Bob\"}]) get-name)) " &
       "[(names .next) (names .next) (names .has_next)]",
       "[\"Ada\" \"Bob\" false]"
    expect GeneError:
      discard runStr("(var get-name /name) (get-name ($to_stream [{^name \"Ada\"}]))")

suite "vm — dynamic Paths":
  test "dynamic Path keys are evaluated":
    ck "(var field \"name\") (var user {^name \"Ada\"}) user/%field", "\"Ada\""
    expect GeneError:
      discard runStr("(var field (quote name)) (var user {^name \"Ada\"}) user/%field")
  test "dynamic segments are captured before path message traversal":
    ck "(var field \"value\") " &
       "(type Carrier ^props {} " &
       "  (message child [] (set field \"other\") {^value 7 ^other 9})) " &
       "(let carrier (Carrier)) " &
       "[carrier/.child/%field field]", "[7 \"other\"]"
  test "dynamic Path indexes are evaluated":
    ck "(var i 1) (var xs [10 20 30]) xs/%i", "20"
  test "Path values capture dynamic segments":
    ck "(var field \"name\") (var get /%field) (set field \"age\") (get {^name \"Ada\" ^age 37})",
       "\"Ada\""
  test "explicit Path construction evaluates ordinary expressions":
    ck "(var field \"name\") (var get (Path field)) (get {^name \"Ada\"})",
       "\"Ada\""
    ck "(var star \"*\") (var dot \".size\") (var d {^\"*\" 7 ^\".size\" 9}) " &
       "[((Path \"*\") d) ((Path star) d) ((Path \".size\") d) ((Path dot) d) " &
       " ((Path `.size) d) ((Path `?.size) nil) ($into ((Path `*) .all [1 2]) [])]",
       "[7 7 9 9 2 nil [1 2]]"
    expect GeneError:
      discard runStr("(var field \"name\") (Path %field)")
  test "callable dynamic segments act as Path stages":
    ck "(var stage not) (var s /%stage) (s false)", "true"
  test "dynamic Path keys can be forced explicitly":
    ck "(var field \"name\") " &
       "(var get (Path ($key field))) " &
       "(get {^name \"Ada\"})",
       "\"Ada\""
    ck "(var plus +) " &
       "[((Path plus) 4) ((Path ($key plus)) 4)]",
       "[4 nil]"
    ck "(var field \"name\") " &
       "(var users [{^name \"Ada\"} {^age 37} {^name \"Bob\"}]) " &
       "(var names ((Path $to_stream ($map (Path ($key field)))) users)) " &
       "[(names .next) (names .next) (names .has_next)]",
       "[\"Ada\" nil true]"
  test "complex selector stages adapt stream helpers":
    ck "(var users [{^name \"Ada\" ^^adult} " &
       "            {^name \"Tim\" ^!adult} " &
       "            {^name \"Bob\" ^^adult}]) " &
       "(var names ((Path $to_stream ($filter /adult) ($map /name)) users)) " &
       "[(names .next) (names .next) (names .has_next)]",
       "[\"Ada\" \"Bob\" false]"
    ck "(var users [{^name \"Ada\"} {^name \"Bob\"} {^name \"Cy\"}]) " &
       "((Path $to_stream ($map /name) ($take 2) ($into [])) users)",
       "[\"Ada\" \"Bob\"]"

suite "vm — node projection built-ins":
  test "projection built-ins expose value anatomy":
    ck "($head 42)", "(type Int)"
    ck "($head [1 2])", "(type List)"
    ck "($head {^a 1})", "(type Map)"
    ck "($head (quote (user ^name \"Ada\" 10 20)))", "user"
    ck "($props {^name \"Ada\"})", "{^name \"Ada\"}"
    ck "($props (quote (user ^name \"Ada\" 10 20)))", "{^name \"Ada\"}"
    ck "($body 42)", "[42]"
    ck "($body [10 20])", "[10 20]"
    ck "($body {^a 1})", "[]"
    ck "($body (quote (user ^name \"Ada\" 10 20)))", "[10 20]"
    ck "($meta (quote (user @line 7 ^name \"Ada\")))", "{^line 7}"
  test "projection built-ins work as dynamic selector stages":
    ck "(var user (quote (user @line 7 ^name \"Ada\" 10 20))) user/%$head",
       "user"
    ck "(var user (quote (user @line 7 ^name \"Ada\" 10 20))) user/%$props/name",
       "\"Ada\""
    ck "(var user (quote (user @line 7 ^name \"Ada\" 10 20))) user/%$body/1",
       "20"
    ck "(var user (quote (user @line 7 ^name \"Ada\" 10 20))) user/%$meta/line",
       "7"
  test "projection built-ins validate arity":
    expect GeneError: discard runStr("($props)")
    expect GeneError: discard runStr("($body 1 2)")
  test "projection containers are detached shallow snapshots":
    ck "(var child [1]) " &
       "(var n `(user @note %child ^data %child %child)) " &
       "(var ps ($props n)) (var bs ($body n)) (var ms ($meta n)) " &
       "(ps .put \"extra\" 2) " &
       "(bs .set 0 3) " &
       "(ms .put \"other\" 4) " &
       "[($absent? n/extra) n/0 ($absent? n/%$meta/other)]",
       "[true [1] true]"
    ck "(var child [1]) " &
       "(var n `(user @note %child ^data %child %child)) " &
       "(var projected ($props n)) " &
       "(projected/data .set 0 9) " &
       "[n/data/0 n/0/0 n/%$meta/note/0]",
       "[9 9 9]"

suite "vm — functional Path updates":
  test "assoc_in updates maps without mutating the original":
    ck "(var user {^name \"Ada\" ^age 37}) (var user2 ($assoc_in user /age 38)) (+ (* user/age 100) user2/age)",
       "3738"
    ck "($assoc_in {^name \"Ada\"} /city \"Raleigh\")",
       "{^name \"Ada\" ^city \"Raleigh\"}"
  test "assoc_in updates lists and node bodies":
    ck "($assoc_in [10 20 30] /1 99)", "[10 99 30]"
    ck "($assoc_in [10 20 30] /-1 99)", "[10 20 99]"
    ck "($assoc_in (quote (user ^name \"Ada\" 10 20)) /1 99)",
       "(user ^name \"Ada\" 10 99)"
  test "assoc_in preserves immutable container class":
    ck "($assoc_in #{^age 37} /age 38)", "#{^age 38}"
    ck "($assoc_in #[10 20] /1 99)", "#[10 99]"
  test "assoc_in stores nil and dissoc_in removes":
    ck "($assoc_in {^name \"Ada\" ^age 37} /age nil)", "{^name \"Ada\" ^age nil}"
    ck "($dissoc_in {^name \"Ada\" ^age 37} /age)", "{^name \"Ada\"}"
    ck "($assoc_in (quote (user ^name \"Ada\" 10 20)) /0 nil)",
       "(user ^name \"Ada\" nil 20)"
    ck "($assoc_in [10 20] /1 nil)", "[10 nil]"
  test "assoc_in updates nested existing paths":
    ck "(var user {^address {^city \"Durham\"}}) ($assoc_in user /address/city \"Raleigh\")",
       "{^address {^city \"Raleigh\"}}"
    ck "(var user (quote (user ^address (addr ^city \"Durham\")))) ($assoc_in user /address/city \"Raleigh\")",
       "(user ^address (addr ^city \"Raleigh\"))"
  test "update_in applies a callable to the selected value":
    ck "(var user {^score 2}) ($update_in user /score (fn [x] (+ x 1)))",
       "{^score 3}"
    ck "(var n (quote (user ^name \"Ada\"))) ($update_in {^n n} /n /name)",
       "{^n \"Ada\"}"
  test "functional updates reject unsupported paths":
    expect GeneError: discard runStr("($assoc_in {^name \"Ada\"} /address/city \"Raleigh\")")
    expect GeneError: discard runStr("($assoc_in [1] /2 9)")
    expect GeneError: discard runStr("($assoc_in 1 /x 2)")
    expect GeneError: discard runStr("($update_in {^score 1} /score 1)")
    expect GeneError:
      discard runStr("(var s (Path ($map /name))) " &
                     "($assoc_in {^name \"Ada\"} s \"Bob\")")

suite "vm — container update built-ins":
  test "List/assoc returns an updated copy":
    ck "(var xs #[1 2 3]) (var ys (xs .assoc 1 20)) [xs ys]",
       "[#[1 2 3] #[1 20 3]]"
    ck "([1 2] .assoc 1 nil)", "[1 nil]"

  test "List/set mutates mutable lists":
    ck "(var xs [1 2]) [(xs .set 1 9) xs]", "[9 [1 9]]"
    ck "(var xs [1 2]) [(xs .set 0 nil) xs]", "[nil [nil 2]]"
    expect GeneError:
      discard runStr("(#[1] .set 0 2)")

  test "List/push grows mutable lists in place":
    ck "(var xs [1]) [(xs .push 2) xs]", "[2 [1 2]]"
    ck "(var xs []) [(xs .push nil) xs]", "[nil [nil]]"
    expect GeneError:
      discard runStr("(#[1] .push 2)")

  test "List/push supports linear accumulator growth":
    ck "(var xs []) (var i 0) " &
       "(while (< i 20000) (xs .push i) (set i (+ i 1))) " &
       "[($size xs) ($first xs) ($last xs)]",
       "[20000 0 19999]"

  test "Map/put mutates mutable maps":
    ck "(var m {^a 1}) [(m .put \"b\" 2) (/b m)]", "[2 2]"
    ck "(var m {^a 1}) [(m .put \"a\" nil) (/a m)]", "[nil nil]"
    expect GeneError:
      discard runStr("(#{^a 1} .put \"a\" 2)")
  test "Map/delete removes an entry and returns what was there":
    ck "(var m {^a 1 ^b 2}) [(m .delete \"a\") m]", "[1 {^b 2}]"
    # Absent key is `void`, so a caller can tell "removed something" from
    # "there was nothing" without a second lookup.
    ck "(var m {^a 1}) [(m .delete \"zz\") m]", "[nil {^a 1}]"
    # Property-map keys are Str-only; map_for yields Str keys directly.
    expect GeneError:
      discard runStr("(var m {^a 1 ^b 2}) (m .delete (quote a))")
    ck "(var m {^a 1 ^b 2}) (map_for [k v] in {^a 1} (m .delete k)) m", "{^b 2}"
    expect GeneError:
      discard runStr("(#{^a 1} .delete \"a\")")
    expect GeneError:
      discard runStr("([1] .delete \"a\")")

  test "to_sym is the inverse of to_str for names":
    ck "[($to_sym \"a\") ($to_str ($to_sym \"a\")) ($to_sym ($to_sym \"a\"))]",
       "[a \"a\" a]"
    ck "(== ($to_sym \"a\") (quote a))", "true"
    # `==` stays type-respecting — it does not coerce Sym to Str any more than
    # it coerces Int to Float — so conversion is explicit.
    ck "[(== (quote a) \"a\") (== 1 1.0)]", "[false false]"
    expect GeneError: discard runStr("($to_sym 1)")

  test "Map/assoc returns an updated copy":
    ck "(var m #{^a 1}) (var n (m .assoc \"b\" 2)) [m n]",
       "[#{^a 1} #{^a 1 ^b 2}]"
    ck "({^a 1} .dissoc \"a\")", "{}"
    expect GeneError: discard runStr("([1] .assoc \"a\" 2)")
  test "Map/get reads entries without selector staging":
    ck "(var m {^a 1}) [(m .get \"a\") (m .get \"missing\")]",
       "[1 nil]"
    expect GeneError: discard runStr("(var m {^a 1}) (m .get (quote a))")
    expect GeneError: discard runStr("([1] .get \"a\")")

  test "Node/put mutates mutable node props":
    ck "(var n (quote (user ^name \"Ada\"))) " &
       "[(n .put \"name\" \"Bob\") (/name n)]",
       "[\"Bob\" \"Bob\"]"
    ck "(var n (quote (user ^name \"Ada\"))) " &
       "[(n .put \"name\" nil) (/name n)]",
       "[nil nil]"
    expect GeneError:
      discard runStr("(#(user ^name \"Ada\") .put \"name\" \"Bob\")")

suite "vm — entrypoint support":
  test "top-level bindings can be looked up and called after run":
    let scope = newGlobalScope()
    discard run(compileSource("(fn main [args] args/0)"), scope)
    var mainBinding: Value
    check scope.lookupOptional("main", mainBinding)
    check mainBinding.call(@[newList(@[newStr("Gene")])]).print() == "\"Gene\""

  test "optional lookup reports missing bindings without raising":
    let scope = newGlobalScope()
    var missing: Value
    check not scope.lookupOptional("main", missing)

  test "undefined symbols identify their containing top-level form":
    try:
      discard run(compileSource("(var ok 1)\nout", "broken.gene"),
                  newGlobalScope())
      check false
    except GeneError as e:
      check "undefined symbol: out" in e.msg
      check "in top-level form opened at broken.gene:2:1: out" in e.msg

suite "vm — namespaces":
  test "ns declares a namespace and binds it":
    ck "(ns math (var pi 3)) math", "(ns math)"
  test "qualified access reads namespace exports":
    ck "(ns math (var pi 3) (fn square [x] (* x x))) math/pi", "3"
    ck "(ns math (var pi 3) (fn square [x] (* x x))) (math/square 5)", "25"
  test "nested namespaces resolve through a qualified path":
    ck "(ns a (ns b (var x 42))) a/b/x", "42"
  test "ns body sees outer bindings and built-ins":
    ck "(var base 100) (ns m (var total (+ base 1))) m/total", "101"
  test "ns rejects duplicate local bindings only":
    expect GeneError: discard runStr("(ns m (var x 1) (var x 2))")
    ck "(var x 1) (ns m (var x 2)) [x (/x m)]", "[1 2]"
  test "a missing namespace member is nil":
    ck "(ns n (var a 1)) n/nope", "nil"
  test "namespace exports do not leak into the enclosing scope":
    expect GeneError: discard runStr("(ns m (var secret 1)) secret")
  test "namespaces compare by identity":
    ck "(ns m (var a 1)) (== m m)", "true"
  test "namespace reflection exposes bindings and lookup":
    ck "(ns m (var b 2) (var a 1)) [(m .lookup \"a\") (m .lookup \"missing\")]",
       "[1 nil]"
    ck "(ns m (var b 2) (var a 1)) (m .bindings)",
       "{^a 1 ^b 2}"
  test "declarations exposes namespace bindings as a stream":
    ck "(ns m (var b 2) (var a 1)) " &
       "(var names ((Path $declarations ($map /name)) m)) " &
       "[(names .next) (names .next) (names .has_next)]",
       "[\"a\" \"b\" false]"
    ck "(ns m (var a 1)) (var ds (m .declarations)) (ds .next)",
       "(Declaration ^name \"a\" ^kind \"Int\" ^value 1)"
  test "namespace reflection operations require namespaces":
    expect GeneError: discard runStr("($declarations [1])")
    expect GeneError: discard runStr("([1] .bindings)")
    expect GeneError: discard runStr("([1] .lookup \"a\")")
  test "qualified fn declarations extend an existing namespace":
    ck "(ns n (fn a [] 1)) (fn n/b [] 2) (n/b)", "2"
    ck "(ns n (fn a [] 1)) (fn n/b [] (n/a)) (n/b)", "1"
  test "dynamic final names install the evaluated member name":
    ck "(ns n (fn a [] 1)) (let name \"b\") (fn n/%name [] 2) [(n/b) ($to_str (n .lookup \"b\"))]",
       "[2 \"(fn b)\"]"
  test "dynamic target segments are resolved as namespace keys":
    ck "(ns a (ns b (fn x [] 7))) (let k \"b\") (let f \"y\") " &
       "(fn a/%k/%f [] ($ns/x)) (a/b/y)", "7"
  test "a qualified function captures its own target namespace":
    ck "(ns a (fn x [] 1)) (ns b (fn x [] 2)) " &
       "(fn a/fa [] ($ns/x)) (fn b/fb [] ($ns/x)) [(a/fa) (b/fb)]",
       "[1 2]"
  test "module root $ns resolves to the root namespace":
    ck "(fn top [] 41) (var f ($ns .lookup \"top\")) (f)", "41"
  test "a qualified declaration captures its target per execution":
    ck "(ns a (fn value [] 1)) (ns b (fn value [] 2)) " &
       "(var target a) (var i 0) " &
       "(while (< i 2) " &
       "  (let name (if (== i 0) \"fa\" else \"fb\")) " &
       "  (fn target/%name [] ($ns/value)) " &
       "  (set target b) (set i (+ i 1))) " &
       "[((a .lookup \"fa\")) ((b .lookup \"fb\"))]",
       "[1 2]"
  test "module root $ns and functions capturing it are not Send":
    ck "(let payload (StrBuilder \"private\")) " &
       "(fn uses_root [] ($ns .lookup \"payload\")) " &
       "(let first ($channel ^capacity 1)) " &
       "(let second ($channel ^capacity 1)) " &
       "[(try (first .try_send $ns) \"sent\" catch TypeFault \"rejected\") " &
       " (try (second .try_send uses_root) \"sent\" catch TypeFault \"rejected\")]",
       "[\"rejected\" \"rejected\"]"
  test "namespace context exists during macro phase initialization":
    ck "(ns n (fn a [] 7) (fn b [] ($ns/a))) " &
       "(macro answer [] (n/b)) (answer)", "7"
  test "only a used $ns target makes an installed function non-Send":
    ck "(ns n) " &
       "(fn n/uses [] ($ns .lookup \"uses\")) " &
       "(fn n/plain [] 1) " &
       "(let ch ($channel ^capacity 1)) " &
       "[(try (ch .try_send n/uses) \"sent\" catch TypeFault \"rejected\") " &
       " (try (ch .try_send n/plain) \"sent\" catch TypeFault \"rejected\")]",
       "[\"rejected\" \"sent\"]"
  test "namespace extension rejects duplicates and invalid names":
    expect GeneError: discard runStr("(ns n (fn a [] 1)) (fn n/a [] 2)")
    expect GeneError: discard runStr("(ns n) (let bad \"a!\") (fn n/%bad [] 1)")
  test "namespace extension rejects non-namespace targets and built-ins":
    expect GeneError: discard runStr("(var n 1) (fn n/x [] 1)")
    expect GeneError: discard runStr("(fn gene/str/foo [] 1)")
  test "qualified declaration survives GIR cloning":
    let chunk = compileSource("(ns n (fn a [] 1)) (fn n/b [] 2) (n/b)")
    let module = CompiledModule(identity: "test/namespace-extension",
      chunk: chunk, macroExports: initTable[string, MacroDef](),
      syntaxFnExports: @[], compileInterface: CompileNamespaceInterface(
        entries: initTable[string, CompileInterfaceEntry]()))
    check run(cloneCompiledModule(module).chunk,
              newGlobalScope()).print() == "2"

suite "vm — named rest and property spread":
  test "named rest collects unmatched named arguments":
    ck "(fn f [^attrs...] attrs) (f ^a 1 ^b 2)",
       "{^a 1 ^b 2}"
    ck "(fn f [^attrs...] attrs) (f)", "{}"
    ck "(fn f [x ^attrs...] [x attrs]) (f 1 ^a 2)",
       "[1 {^a 2}]"
    ck "(fn f [^name ^attrs...] [name attrs]) (f ^name \"Ada\" ^role \"admin\")",
       "[\"Ada\" {^role \"admin\"}]"
    ck "(fn f [^attrs... body...] [attrs body]) (f ^a 1 \"p\" \"q\")",
       "[{^a 1} [\"p\" \"q\"]]"

  test "named rest annotations and defaults are enforced":
    ck "(fn f [^opts... : Int] opts) (f ^a 1 ^b 2)", "{^a 1 ^b 2}"
    ck "(fn f [^opts... : Int] opts) " &
       "(try (f ^a \"bad\") catch TypeFault \"type-error\")",
       "\"type-error\""
    expect GeneError: discard runStr("(fn f [^opts... = 1] opts)")
    expect GeneError: discard runStr("(fn f [^a... ^b...] 1)")

  test "single-argument and mixed call splices use the splice path":
    ck "(fn f [^a] a) (let attrs {^a 42}) (f attrs...)", "42"
    ck "(fn f [a ^opts...] [a opts]) (let attrs {^a 42}) (f 1 attrs...)",
       "[1 {^a 42}]"
    ck "(fn f [^a] a) (f {^a 42}...)", "42"

  test "spread maps merge with last-wins replacement before binding":
    ck "(fn take [^x : Int] : Int x) (let override {^x 2}) " &
       "(take ^x \"discarded\" override...)", "2"
    ck "(fn take [^x : Int] : Int x) " &
       "(take ^x \"discarded\" {^x 2}...)", "2"
    ck "(fn take [^x : Int] : Int x) (let checked : " &
       "(Callable [] Int ^named {^x Int}) take) (let override {^x 2}) " &
       "[(take ^x \"discarded\" override...) " &
       " (checked ^x \"discarded\" override...)]",
       "[2 2]"
    ck "(fn take [^opts... : Int] opts) (let override {^x 2}) " &
       "(take ^x \"discarded\" override...)", "{^x 2}"

  test "spread expressions evaluate once even when overwritten":
    ck "(var calls 0) (fn make [] (set calls (+ calls 1)) {^x 2}) " &
       "(fn take [^x] x) [(take (make)...) calls]",
       "[2 1]"
    ck "(var calls 0) (fn make [] (set calls (+ calls 1)) \"bad\") " &
       "(fn take [^x : Int] : Int x) (let override {^x 2}) " &
       "[(take ^x (make) override...) calls]",
       "[2 1]"
    ck "(var calls 0) (fn make [] (set calls (+ calls 1)) (fail \"boom\")) " &
       "(fn take [^x : Int] : Int x) (let override {^x 2}) " &
       "[(try (take ^x (make) override...) catch Error \"caught\") calls]",
       "[\"caught\" 1]"

  test "general maps spread as named arguments and reject bad keys":
    ck "(fn f [^a ^b] [a b]) (let m {{\"a\": 1 \"b\": 2}}) (f m...)",
       "[1 2]"
    ck "(fn f [^a] a) " &
       "(try (f {{[1]: 2}}...) catch Fault \"key-error\")",
       "\"key-error\""

  test "named rest works for messages and data construction":
    ck "(type T ^props {}) " &
       "(protocol P (message m [self ^opts...] : Any opts)) " &
       "(impl P for T (message m [self ^opts...] : Any opts)) " &
       "(let t (T)) (t .P:m ^a 1 ^b 2)",
       "{^a 1 ^b 2}"
    ck "(type D ^props {^a Int ^b Int}) (let attrs {^a 1 ^b 2}) " &
       "(let d (D attrs...)) [d/a d/b]",
       "[1 2]"
    ck "(type C ^props {^a Int} " &
       "(ctor [^opts...] (self .put \"a\" opts/a))) " &
       "(let c (new C ^a 5)) c/a",
       "5"

  test "map_for survives GIR cloning":
    let chunk = compileSource(
      "(var out []) (map_for [k v] in {^a 1} (out .push [k v])) out")
    let module = CompiledModule(identity: "test/map-for",
      chunk: chunk, macroExports: initTable[string, MacroDef](),
      syntaxFnExports: @[], compileInterface: CompileNamespaceInterface(
        entries: initTable[string, CompileInterfaceEntry]()))
    check run(cloneCompiledModule(module).chunk,
              newGlobalScope()).print() == "[[\"a\" 1]]"

  test "named rest survives GIR cloning":
    let chunk = compileSource(
      "(fn f [^attrs...] attrs) " &
      "(let attrs {^a 1}) (f attrs...)")
    let module = CompiledModule(identity: "test/named-rest",
      chunk: chunk, macroExports: initTable[string, MacroDef](),
      syntaxFnExports: @[], compileInterface: CompileNamespaceInterface(
        entries: initTable[string, CompileInterfaceEntry]()))
    check run(cloneCompiledModule(module).chunk,
              newGlobalScope()).print() == "{^a 1}"

suite "vm — env and eval":
  test "fexpr caller environments expose pooled frame parameters and locals":
    ck "(fn show! [e] (eval e ^in caller_env)) " &
       "(fn f [x] (let y 2) (show! (+ x y))) (f 5)", "7"
    ck "(fn show! [e] (eval e ^in caller_env)) " &
       "(fn f [x : Int] (show! (+ x 1))) [(f 5) (f 9)]", "[6 10]"
    ck "(fn show! [e] (eval e ^in caller_env)) " &
       "(fn f [x] (fn inner [y] (show! (+ x y))) (inner 2)) (f 5)", "7"
    ck "(fn capture! [] (caller_env .snapshot [\"x\"])) " &
       "(fn f [x] (capture!)) (eval (quote x) ^in (f 5))", "5"

  test "env values are opaque display values":
    ck "(env)", "(env)"

  test "eval compiles and executes a quoted node inside env bindings":
    ck "(var e (env ^bindings {^x 10})) (eval (quote (+ x 5)) ^in e)", "15"

  test "eval inherits the scope it is written in, and Env bindings add to it":
    # Evaluated code runs under the target environment's lexical bindings
    # *and* the evaluator's: an Env adds names to the surrounding scope rather
    # than hiding it.
    ck "(var visible \"seen\") (var e (env ^bindings {^x 1})) " &
       "[(eval (quote visible) ^in e) (eval (quote x) ^in e)]",
       "[\"seen\" 1]"

  test "a caller_env snapshot stays closed over the evaluating scope":
    # The one Env that does *not* inherit: a snapshot promises exactly the names
    # it captured, so a window onto the live scope would defeat naming them.
    ck "(var x 1) (var secret 9) " &
       "(fn capture! [] (caller_env .snapshot [\"x\"])) " &
       "(var saved (capture!)) " &
       "[(eval (quote x) ^in saved) " &
       " (try (eval (quote secret) ^in saved) catch Fault \"absent\")]",
       "[1 \"absent\"]"

  test "env parent bindings are visible to eval":
    ck "(var base (env ^bindings {^x 10})) " &
       "(var child (env ^parent base ^bindings {^y 20})) " &
       "[(eval (quote x) ^in child) (eval (quote y) ^in child)]",
       "[10 20]"

  test "env child bindings shadow parent bindings":
    ck "(var base (env ^bindings {^x 10})) " &
       "(var child (env ^parent base ^bindings {^x 20})) " &
       "(eval (quote x) ^in child)",
       "20"

  test "eval policy limits execution by time and memory":
    ck "(eval (quote (+ 1 2)) ^in (env ^policy {^timeout_ms 20}))",
       "3"
    ck "(type EvalPolicy ^props {^timeout_ms Int " &
       "                         ^allow_ffi Bool? " &
       "                         ^allow_native_compile Bool?}) " &
       "(var p (EvalPolicy ^timeout_ms 20 " &
       "                   ^!allow_ffi " &
       "                   ^!allow_native_compile)) " &
       "(eval (quote (+ 1 2)) ^in (env ^policy p))",
       "3"
    ck "(try (eval (quote (while true nil)) " &
       "           ^in (env ^policy {^timeout_ms 20})) " &
       "catch Error $err/.message)",
       "\"eval timeout exceeded\""
    ck "(try (eval (quote (eval (quote (while true nil)) ^in (env))) " &
       "           ^in (env ^policy {^timeout_ms 40})) " &
       "catch Error $err/.message)",
       "\"eval timeout exceeded\""
    # A deadline is transitive across an ordinary call. The callee's bound
    # scope descends from its own lexical scope, so without this the first call
    # out of the evaluated form silently left the limit behind.
    ck "(fn spin [n : Int] (while true (set n (+ n 1))) n) " &
       "(try (eval (quote (spin 1)) ^in (env ^policy {^timeout_ms 200})) " &
       "catch Error $err/.message)",
       "\"eval timeout exceeded\""
    # Time and allocator state are sampled during policy-controlled execution.
    ck "(try (eval (quote (while true nil)) " &
       "           ^in (env ^policy {^timeout_ms 50})) " &
       "catch Error $err/.message)",
       "\"eval timeout exceeded\""
    ck "(try (eval (quote (do (var xs ($thaw #[])) " &
       "                      (while true (xs .push ($str/join [\"x\"] \"\"))))) " &
       "           ^in (env ^policy {^max_memory_mb 1})) " &
       "catch Error $err/.message)",
       "\"eval memory limit exceeded\""
    ck "(eval (quote (+ 1 2)) " &
       "      ^in (env ^policy {^timeout_ms 5000 " &
       "                        ^max_memory_mb 128}))",
       "3"
    expect GeneError:
      discard runStr("(env ^policy [1])")
    expect GeneError:
      discard runStr("(env ^policy {^max_memory_mb \"bad\"})")
    expect GeneError:
      discard runStr("(env ^policy {^max_memory_mb -1})")
    expect GeneError:
      discard runStr("(env ^policy {^timeout_ms \"bad\"})")
    expect GeneError:
      discard runStr("(env ^policy {^timeout_ms -1})")
    expect GeneError:
      discard runStr("(env ^policy {^^allow_ffi})")
    expect GeneError:
      discard runStr("(env ^policy {^^allow_native_compile})")
    expect GeneError:
      discard runStr("(env ^policy {^allow_ffi 1})")
    expect GeneError:
      discard runStr("(env ^policy {^max-step 20})")

  test "eval compile failures are typed CompileError values":
    ck "(try (eval (quote (var)) ^in (env)) " &
       "catch CompileError $err/.message)",
       "\"var requires a name or pattern\""

  test "Env annotations accept env values":
    ck "(fn run-it [e : Env] (eval (quote (+ 1 2)) ^in e)) (run-it (env))",
       "3"

  test "functions returned from eval retain their evaluation scope":
    ck "(var e (env ^bindings {^x 10})) " &
       "(var f (eval (quote (fn [] x)) ^in e)) (f)",
       "10"

  test "eval impls stay in the retained overlay":
    let scope = newGlobalScope()
    check run(compileSource(
      "(protocol P (message value [self] : Str)) " &
      "(type T ^props {}) " &
      "(var e (env ^bindings {^P P ^T T})) " &
      "(var f (eval " &
      "  (quote (do " &
      "    (impl P for T (message value [self] : Str \"local\")) " &
      "    (fn [] ((T) .P:value)))) " &
      "  ^in e)) " &
      "(f)"), scope).print() == "\"local\""
    # The function retains the eval scope and its impl. The sibling program
    # scope sees the same explicit P/T values but not the overlay registration.
    expect GeneError:
      discard run(compileSource("((T) .P:value)"), scope)

suite "vm — cells":
  test "cell values are opaque display values":
    ck "($cell 0)", "(cell)"

  test "cell get and set mutate the referenced value":
    ck "(var c ($cell 0)) [(c .get) (c .set 10) (c .get)]",
       "[0 10 10]"

  test "cell swap returns the old value":
    ck "(var c ($cell \"a\")) [(c .swap \"b\") (c .get)]",
       "[\"a\" \"b\"]"

  test "cell update applies a callable and stores the result":
    ck "(var c ($cell 1)) [(c .update (fn [x] (+ x 1))) (c .get)]",
       "[2 2]"

  test "cells compare by identity":
    ck "(var a ($cell 1)) (var b ($cell 1)) [(== a a) (== a b)]",
       "[true false]"

  test "Cell annotations accept cells only":
    ck "(fn read [c : Cell] (c .get)) (read ($cell 3))", "3"
    expect GeneError:
      discard runStr("(fn read [c : Cell] c) (read 3)")

  test "env eval can mutate explicitly passed cells":
    ck "(var c ($cell 0)) (var e (env ^bindings {^c c})) " &
       "(eval (quote (c .set 5)) ^in e) (c .get)",
       "5"

  test "cell operations require cells":
    expect GeneError: discard runStr("(1 .get)")
    expect GeneError: discard runStr("(($cell 1) .set)")

suite "vm — atomic cells":
  test "atomic cell values are opaque display values":
    ck "($atomic_cell 0)", "(atomic_cell)"

  test "atomic cell load, store, and swap mutate the referenced value":
    ck "(var a ($atomic_cell 0)) " &
       "[(a .load) (a .store 10) " &
       " (a .swap 20) (a .load)]",
       "[0 10 10 20]"

  test "atomic compare_exchange stores when the expected value matches":
    ck "(var a ($atomic_cell 2)) " &
       "[(a .compare_exchange 2 3) " &
       " (a .load) " &
       " (a .compare_exchange 2 4) " &
       " (a .load)]",
       "[true 3 false 3]"

  test "atomic cells compare by identity":
    ck "(var a ($atomic_cell 1)) (var b ($atomic_cell 1)) [(== a a) (== a b)]",
       "[true false]"

  test "AtomicCell annotations accept atomic cells only":
    ck "(fn read [a : AtomicCell] (a .load)) (read ($atomic_cell 3))",
       "3"
    expect GeneError:
      discard runStr("(fn read [a : AtomicCell] a) (read ($cell 3))")

  test "atomic cell operations require atomic cells":
    # `AtomicCell` is a type, so the receiver check is reached through a send.
    # `(AtomicCell/load 1)` no longer reaches the native at all — it is the
    # decision-4 "not a callable path" error — so asserting on it would stop
    # testing what this test is named for.
    expect GeneError: discard runStr("(1 .AtomicCell:load)")
    expect GeneError: discard runStr("(($atomic_cell 1) .store)")

suite "vm — channels":
  test "channel values are opaque display values":
    ck "($channel)", "(channel)"

  test "channels send and receive FIFO values":
    ck "(var ch ($channel ^capacity 2)) " &
       "(ch .send 1) " &
       "(ch .send 2) " &
       "[(ch .recv) (ch .recv)]",
       "[1 2]"

  test "try_send and try_recv are non-blocking":
    ck "(var ch ($channel ^capacity 1)) " &
       "[(ch .try_send 1) " &
       " (ch .try_send 2) " &
       " (ch .recv) " &
       " (match (ch .try_recv) ^!exhaustive " &
       "   when TryRecv/empty true " &
       "   when (TryRecv/value _) false)]",
       "[true false 1 true]"

  test "try_recv distinguishes empty, Nil, Nil, and ordinary payloads":
    ck "(var ch ($channel ^capacity 3)) " &
       "(var empty-result (ch .try_recv)) " &
       "(ch .send nil) " &
       "(ch .send nil) " &
       "(ch .send 7) " &
       "[(match empty-result ^!exhaustive when TryRecv/empty `empty) " &
       " (match (ch .try_recv) ^!exhaustive when (TryRecv/value v) v) " &
       " (match (ch .try_recv) ^!exhaustive when (TryRecv/value v) v) " &
       " (match (ch .try_recv) ^!exhaustive when (TryRecv/value v) v)]",
       "[empty nil nil 7]"

  test "closed channels drain buffered values before ChannelClosed":
    ck "(var ch ($channel ^capacity 1)) " &
       "(ch .send 9) " &
       "(ch .close) " &
       "[(ch .recv) " &
       " (try (ch .recv) catch ChannelClosed $err/.message)]",
       "[9 \"channel is closed\"]"
    ck "(var ch ($channel)) " &
       "(ch .close) " &
       "(try (ch .send 1) catch ChannelClosed $err/.message)",
       "\"channel is closed\""

  test "typed channels check items on send":
    ck "(var ch : (Channel Int) ($channel)) " &
       "(try (ch .send \"bad\") catch TypeFault $err/where)",
       "\"Channel/send item\""
    ck "(var ch : (Channel Int) ($channel)) " &
       "(ch .send 7) " &
       "(ch .recv)",
       "7"
    ck "(var raw ($channel)) " &
       "(raw .send \"bad\") " &
       "(var ch : (Channel Int) raw) " &
       "(try (ch .recv) catch TypeFault $err/where)",
       "\"Channel/recv item\""

  test "channel sends require Send values":
    ck "(var ch ($channel)) " &
       "(ch .send #[1 #{^a 2}]) " &
       "(ch .recv)",
       "#[1 #{^a 2}]"
    ck "(var ch ($channel)) " &
       "(var captured #[1 #{^a 2}]) " &
       "(var f (fn [] captured)) " &
       "(ch .send f) " &
       "(var g (ch .recv)) " &
       "(g)",
       "#[1 #{^a 2}]"
    ck "(var ch ($channel)) " &
       "(var f (fn [x y = x] y)) " &
       "(ch .send f) " &
       "(var g (ch .recv)) " &
       "(g 7)",
       "7"
    ck "(var ch ($channel ^capacity 1)) " &
       "(var t (spawn 7)) " &
       "(ch .send t) " &
       "(await (ch .recv))",
       "7"
    ck "(var ch ($channel ^capacity 1)) " &
       "(var inner ($channel ^capacity 1)) " &
       "(inner .send 7) " &
       "(ch .send inner) " &
       "((ch .recv) .recv)",
       "7"
    ck "(var ch ($channel ^capacity 1)) " &
       "(var a ($atomic_cell 7)) " &
       "(ch .send a) " &
       "((ch .recv) .load)",
       "7"
    ck "(var ch ($channel)) " &
       "(try (ch .send [1]) catch TypeFault $err/expected)",
       "\"Send\""
    ck "(var ch ($channel)) " &
       "(try (ch .send #[($cell 1)]) catch TypeFault $err/where)",
       "\"Channel/send item\""
    ck "(var ch ($channel)) " &
       "(var captured ($cell 1)) " &
       "(var f (fn [] (captured .get))) " &
       "(try (ch .send f) catch TypeFault $err/expected)",
       "\"Send\""
    ck "(var ch ($channel)) " &
       "(var captured 1) " &
       "(var f (fn [] (set captured (+ captured 1)))) " &
       "(try (ch .send f) catch TypeFault $err/expected)",
       "\"Send\""
    ck "(type Msg ^props {^x Int} ^impl [Send]) " &
       "(impl Send for Msg) " &
       "(var ch ($channel)) " &
       "(ch .send (Msg ^x 7)) " &
       "(var msg (ch .recv)) " &
       "msg/x",
       "7"

  test "channel operations require channels":
    expect GeneError: discard runStr("($channel ^capacity 0)")
    expect GeneError: discard runStr("(1 .send 2)")
    expect GeneError: discard runStr("(1 .recv)")

suite "vm — cooperative scheduler":
  test "a resumed fiber's function name survives a capture in a deeper call":
    # Frames borrow their function name. After a resume the outer frame's
    # name used to borrow the fiber's saved copy, which the next capture from
    # a function with a longer name freed; returning to the outer frame and
    # suspending again then read freed memory. The sanitizer run of this
    # suite is what notices; the result is right either way.
    ck "(fn inner_step_with_a_name_much_longer_than_the_outer_one [] ($sleep 1) 1) (fn outer [] ($sleep 1) (var a (inner_step_with_a_name_much_longer_than_the_outer_one)) ($sleep 1) (var b (inner_step_with_a_name_much_longer_than_the_outer_one)) ($sleep 1) (+ a b)) (var tasks []) (var i 0) (while (< i 4) (tasks .push (spawn ^lane root (outer))) (set i (+ i 1))) (var total 0) (for t in tasks (set total (+ total (await t)))) total", "8"

  test "a task blocked on recv is woken by a sender task":
    # The consumer parks on an empty channel; the producer's send wakes it and the
    # whole task resumes — real cooperative suspension across the frame stack.
    ck "(scope (var ch ($channel ^capacity 1)) " &
       "  (var c (spawn (ch .recv))) " &
       "  (var p (spawn (ch .send 7))) " &
       "  (await c))", "7"
  test "a producer that fills the channel parks until the root drains it":
    # send on a full channel parks the producer fiber; each root recv frees space
    # and wakes it to push the next value.
    ck "(scope (var ch ($channel ^capacity 1)) " &
       "  (var p (spawn (do (ch .send 1) (ch .send 2) 99))) " &
       "  (var a (ch .recv)) (var b (ch .recv)) " &
       "  [a b (await p)])", "[1 2 99]"
  test "multiple producers blocked on a full channel are all drained":
    ck "(scope (var ch ($channel ^capacity 1)) " &
       "  (var p1 (spawn (ch .send 10))) " &
       "  (var p2 (spawn (ch .send 20))) " &
       "  (+ (ch .recv) (ch .recv)))", "30"
  test "suspension preserves a deep call chain across the channel block":
    # The recv happens inside a nested call; resuming restores the whole frame
    # stack, so the caller continues correctly after the value arrives.
    ck "(scope (var ch ($channel ^capacity 1)) " &
       "  (fn get-one [c] (+ 1 (c .recv))) " &
       "  (var t (spawn (get-one ch))) " &
       "  (var p (spawn (ch .send 41))) " &
       "  (await t))", "42"
  test "suspension preserves match, for, and catch sub-bodies":
    ck "(scope (var ch ($channel ^capacity 1)) " &
       "  (var t (spawn (match 1 ^!exhaustive " &
       "                  when 1 (ch .recv)))) " &
       "  (spawn (ch .send 7)) " &
       "  (await t))", "7"
    ck "(scope (var ch ($channel ^capacity 1)) " &
       "  (var out ($cell 0)) " &
       "  (var t (spawn (for x in [1] " &
       "                  (out .set (ch .recv))))) " &
       "  (spawn (ch .send 8)) " &
       "  (await t) " &
       "  (out .get))", "8"
    ck "(scope (var ch ($channel ^capacity 1)) " &
       "  (var t (spawn (try (fail (Error ^_msg \"x\")) " &
       "                  catch Error (ch .recv)))) " &
       "  (spawn (ch .send 9)) " &
       "  (await t))", "9"
  test "suspension preserves scope, supervisor, eval, and namespace sub-bodies":
    ck "(scope (var ch ($channel ^capacity 1)) " &
       "  (var t (spawn (scope (ch .recv)))) " &
       "  (spawn (ch .send 7)) " &
       "  (await t))", "7"
    ck "(scope (var ch ($channel ^capacity 1)) " &
       "  (var t (spawn (supervisor ^strategy stop " &
       "                  (ch .recv)))) " &
       "  (spawn (ch .send 8)) " &
       "  (await t))", "8"
    ck "(scope (var ch ($channel ^capacity 1)) " &
       "  (var e (env ^bindings {^ch ch})) " &
       "  (var t (spawn (eval (quote (ch .recv)) ^in e))) " &
       "  (spawn (ch .send 9)) " &
       "  (await t))", "9"
    ck "(scope (var ch ($channel ^capacity 1)) " &
       "  (var t (spawn (ns m (var x (ch .recv))))) " &
       "  (spawn (ch .send 10)) " &
       "  ((await t) .lookup (quote x)))", "10"
  test "await with no way to make progress is a deadlock error":
    expect GeneError:
      discard runStr("(scope (var ch ($channel ^capacity 1)) " &
                     "  (var c (spawn (ch .recv))) " &
                     "  (await c))")
  test "a task awaiting another parks until it settles":
    # `doubler` awaits `producer` while producer is still blocked on recv; it parks
    # on the task (does not busy-pump) and resumes once producer completes.
    ck "(scope (var ch ($channel ^capacity 1)) " &
       "  (var producer (spawn (do (ch .recv) 5))) " &
       "  (var doubler (spawn (* 2 (await producer)))) " &
       "  (ch .send 1) " &
       "  (await doubler))", "10"
  test "a chain of awaiting tasks resolves in order":
    ck "(scope (var ch ($channel ^capacity 1)) " &
       "  (var a (spawn (do (ch .recv) 1))) " &
       "  (var b (spawn (+ 10 (await a)))) " &
       "  (var c (spawn (+ 100 (await b)))) " &
       "  (ch .send 0) " &
       "  (await c))", "111"

  test "spawn queues child work instead of running inline":
    ck "(scope (var out ($cell 0)) " &
       "  (var t (spawn (out .set 1))) " &
       "  [(out .get) (await t) (out .get)])",
       "[0 1 1]"

  test "worker-candidate spawns snapshot sendable captures":
    ck "(scope (var x 1) " &
       "  (var t (spawn x)) " &
       "  (set x 2) " &
       "  (await t))",
       "1"
    ck "(scope (var x 1) " &
       "  (fn read [n] (+ x n)) " &
       "  (var t (spawn (read 2))) " &
       "  (set x 10) " &
       "  (await t))",
       "3"
    ck "(scope " &
       "  (var fib (fn [n : Int] : Int " &
       "    (if (< n 2) n else (+ (fib (- n 1)) (fib (- n 2)))))) " &
       "  (var t (spawn (fib 5))) " &
       "  (set fib (fn [n : Int] : Int 0)) " &
       "  (await t))",
       "5"
    ck "(scope (var x 41) " &
       "  (var t (spawn (fn [] (+ x 1)))) " &
       "  ((await t)))",
       "42"

  test "non-worker-safe spawns keep cooperative shared captures":
    ck "(scope (var c ($cell 0)) " &
       "  (var t (spawn (c .get))) " &
       "  (c .set 2) " &
       "  (await t))",
       "2"
    ck "(scope (var c ($cell 7)) (var t (spawn c)) " &
       "  (same? (await t) c))",
       "true"

  test "applications keep scheduler queues isolated":
    withoutGeneWorkers:
      let app1 = newApplication()
      let scope1 = newGlobalScope(app1)
      let ch = run(compileSource("($channel ^capacity 1)"), scope1)
      scope1.define("ch", ch)
      let pending = run(compileSource("(spawn (ch .send 1))"), scope1)
      check pending.kind == vkTask
      check not pending.taskDone
      check ch.channelLen == 0

      let app2 = newApplication()
      let scope2 = newGlobalScope(app2)
      expect GeneError:
        discard run(compileSource(
          "(var ch ($channel ^capacity 1)) (ch .recv)"), scope2)

      check ch.channelLen == 0
      check not pending.taskDone
      scope1.define("pending", pending)
      check run(compileSource("(await pending)"), scope1).kind == vkNil
      check pending.taskDone
      check ch.channelLen == 1

  test "CPU-bound fibers yield at scheduler safepoints":
    ck "(scope (var out ($cell 0)) " &
       "  (var slow (spawn (do " &
       "    (var i 0) " &
       "    (while (< i 5000) (set i (+ i 1))) " &
       "    (out .set 1)))) " &
       "  (var fast (spawn (out .set 2))) " &
       "  (await fast) " &
       "  [(out .get) (await slow) (out .get)])",
       "[2 1 1]"

  test "sleep parks only the current task":
    ck "(scope (var out ($cell 0)) " &
       "  (var slow (spawn (do ($sleep 5) (out .set 1)))) " &
       "  (var fast (spawn (out .set 2))) " &
       "  (await fast) " &
       "  [(out .get) (await slow) (out .get)])",
       "[2 1 1]"

  test "sleep zero yields one scheduler turn":
    ck "(var out ($cell 0)) " &
       "(spawn (out .set 1)) " &
       "[(out .get) ($sleep 0) (out .get)]",
       "[0 nil 1]"

  test "$fs/read_bytes is the read half fs/write_bytes was missing":
    # The bytes here are the point: 0x80 and 0xFF are not valid UTF-8 on their
    # own, so `read_text` would mangle them. A binary format needs the pair
    # (design.md §D7.3), and until now only the write half existed.
    let root = expandFilename(getTempDir())
    let path = root / "gene-read-bytes-test.bin"
    defer:
      if fileExists(path):
        removeFile(path)
    let app = newApplication(root)
    let scope = newGlobalScope(app)
    scope.define("path", newStr(path))
    check run(compileSource(
        "(var payload ($binary/from_list [0 127 128 255 10])) " &
        "($fs/write_bytes path payload) " &
        "(== ($binary/to_list ($fs/read_bytes path)) " &
        "    ($binary/to_list payload))"),
      scope).print() == "true"

  test "root channel waits can be unblocked by sleeping tasks":
    ck "(scope (var ch ($channel ^capacity 1)) " &
       "  (spawn (do ($sleep 5) (ch .send 7))) " &
       "  (ch .recv))", "7"
  test "zero-argument path sends retain operands across suspension":
    ck "(scope " &
       "  (let ch ($channel ^capacity 1)) " &
       "  (let nested {^channel ch}) " &
       "  (let reader (spawn ^lane root nested/channel/.recv)) " &
       "  (spawn ^lane root (do ($sleep 1) (ch .send 7))) " &
       "  (await reader))", "7"
    ck "(scope " &
       "  (let ch ($channel ^capacity 1)) " &
       "  (let nested {^channel ch}) (let key \"channel\") " &
       "  (let reader (spawn ^lane root nested/%key/.recv)) " &
       "  (spawn ^lane root (do ($sleep 1) (ch .send 7))) " &
       "  (await reader))", "7"
    ck "(let entered ($cell 0)) " &
       "(type Receiver ^props {^input Any} " &
       "  (message read [] (entered .set (+ entered/.get 1)) self/input/.recv)) " &
       "(scope (let ch ($channel ^capacity 1)) " &
       "  (let nested {^receiver (Receiver ^input ch)}) " &
       "  (let reader (spawn ^lane root nested/receiver/.read)) " &
       "  (spawn ^lane root (do ($sleep 1) (ch .send 7))) " &
       "  [(await reader) entered/.get])", "[7 1]"

  test "path message calls stop at a miss and dispatch on a found nil":
    ck "(let data {}) data/missing/.size", "nil"
    ck "(let data {^value nil}) " &
       "(try data/value/.size catch MessageFault \"fault\")",
       "\"fault\""
    ck "(let calls ($cell 0)) " &
       "(type Stop ^props {} " &
       "  (message first [] nil) " &
       "  (message second [] (calls .set 1) 7)) " &
       "(let value (Stop)) " &
       "[(try value/.first/.second catch MessageFault \"fault\") " &
       "value/.first/?.second calls/.get]", "[\"fault\" nil 0]"

  test "closing a channel wakes parked receivers and senders":
    ck "(scope (var ch ($channel ^capacity 1)) " &
       "  (var t (spawn (try (ch .recv) " &
       "                  catch ChannelClosed $err/.message))) " &
       "  (spawn (ch .close)) " &
       "  (await t))",
       "\"channel is closed\""
    ck "(scope (var ch ($channel ^capacity 1)) " &
       "  (ch .send 1) " &
       "  (var t (spawn (try (ch .send 2) " &
       "                  catch ChannelClosed $err/.message))) " &
       "  (spawn (ch .close)) " &
       "  (await t))",
       "\"channel is closed\""
    ck "(scope (var ch ($channel ^capacity 1)) " &
       "  (var a (spawn (try (ch .recv) " &
       "                  catch ChannelClosed $err/.message))) " &
       "  (var b (spawn (try (ch .recv) " &
       "                  catch ChannelClosed $err/.message))) " &
       "  (spawn (ch .close)) " &
       "  [(await a) (await b)])",
       "[\"channel is closed\" \"channel is closed\"]"
    ck "(scope (var ch ($channel ^capacity 1)) " &
       "  (ch .send 1) " &
       "  (var a (spawn (try (ch .send 2) " &
       "                  catch ChannelClosed $err/.message))) " &
       "  (var b (spawn (try (ch .send 3) " &
       "                  catch ChannelClosed $err/.message))) " &
       "  (spawn (ch .close)) " &
       "  [(await a) (await b)])",
       "[\"channel is closed\" \"channel is closed\"]"
  test "cancelling a pending task makes await observe cancellation":
    expect GeneCancel:
      discard runStr("(scope (var ch ($channel ^capacity 1)) " &
                     "  (var t (spawn (ch .recv))) " &
                     "  (t .cancel) " &
                     "  (await t))")
  test "cancelling a sleeping task wakes it for cleanup":
    expect GeneCancel:
      discard runStr("(scope " &
                     "  (var t (spawn ($sleep 1000))) " &
                     "  (t .cancel) " &
                     "  (await t))")
  test "a running root task cancels itself only after its cleanup settles":
    ck "(scope (let holder ($cell nil)) (let cleaned ($cell false)) " &
       "(let t (spawn ^lane root " &
       "  (try (let self (holder .get)) (self .cancel) ($sleep 0) nil " &
       "   ensure ($sleep 10) (cleaned .set true)))) " &
       "(holder .set t) (t .join) (cleaned .get))", "true"
  test "cancelling a task wakes fibers awaiting it":
    expect GeneCancel:
      discard runStr("(scope (var ch ($channel ^capacity 1)) " &
                     "  (var t (spawn (ch .recv))) " &
                     "  (var w (spawn (await t))) " &
                     "  (t .cancel) " &
                     "  (await w))")
  test "cancelled task fibers do not resume when their blocker clears":
    ck "(scope (var ch ($channel ^capacity 1)) " &
       "  (var out ($cell 0)) " &
       "  (var t (spawn (do (ch .recv) (out .set 1)))) " &
       "  (t .cancel) " &
       "  (ch .send 99) " &
       "  (out .get))", "0"
  test "task scope normal exit waits for live child tasks":
    ck "(var out ($cell 0)) " &
       "(scope (var ch ($channel ^capacity 1)) " &
       "  (spawn (do (ch .recv) (out .set 7))) " &
       "  (spawn (ch .send 1)) " &
       "  nil) " &
       "(out .get)", "7"
  test "task scope normal exit reports deadlocked child tasks":
    expect GeneError:
      discard runStr("(scope (var ch ($channel ^capacity 1)) " &
                     "  (spawn (ch .recv)) " &
                     "  nil)")
    ck "(var ch ($channel ^capacity 1)) " &
       "(var out ($cell 0)) " &
       "(try (scope " &
       "       (spawn (do (ch .recv) (out .set 1))) " &
       "       nil) " &
       "  catch Fault $err/.message) " &
       "(ch .send 1) " &
       "($sleep 1) " &
       "(out .get)", "0"
  test "task scope error exit cancels pending child tasks":
    ck "(type Boom : Error) " &
       " " &
       "(var ch ($channel ^capacity 1)) " &
       "(var out ($cell 0)) " &
       "(try " &
       "  (scope " &
       "    (spawn (do (ch .recv) (out .set 1))) " &
       "    (fail (Boom ^_msg \"stop\"))) " &
       "  catch Boom nil) " &
       "(ch .send 1) " &
       "(scope nil) " &
       "(out .get)", "0"
  test "task scope error exit waits for child cancellation cleanup":
    ck "(type Boom : Error) " &
       " " &
       "(var ch ($channel ^capacity 1)) " &
       "(var out ($cell 0)) " &
       "(try " &
       "  (scope " &
       "    (spawn (try (ch .recv) " &
       "                ensure (out .set 9))) " &
       "    ($sleep 1) " &
       "    (fail (Boom ^_msg \"stop\"))) " &
       "  catch Boom nil) " &
       "(out .get)", "9"

  test "task cancellation cleanup can suspend before await observes cancellation":
    let scope = newGlobalScope()
    expect GeneCancel:
      discard run(compileSource("(var out ($cell 0)) " &
                                "(scope (var ch ($channel ^capacity 1)) " &
                                "  (var t (spawn " &
                                "    (try (ch .recv) " &
                                "         ensure " &
                                "           (do ($sleep 1) " &
                                "               (out .set 9))))) " &
                                "  ($sleep 1) " &
                                "  (t .cancel) " &
                                "  (await t))"),
                  scope)
    check scope.lookup("out").cellValue.intVal == 9

  test "detached tasks are not awaited on normal scope exit":
    ck "(var out ($cell 0)) " &
       "(scope " &
       "  (var t (spawn (do ($sleep 5) (out .set 1)))) " &
       "  (t .detach) " &
       "  nil) " &
       "[(out .get) ($sleep 10) (out .get)]",
       "[0 nil 1]"

  test "detached tasks are not cancelled on scope error exit":
    ck "(type Boom : Error) " &
       " " &
       "(var out ($cell 0)) " &
       "(try " &
       "  (scope " &
       "    (var t (spawn (do ($sleep 5) (out .set 9)))) " &
       "    (t .detach) " &
       "    (fail (Boom ^_msg \"stop\"))) " &
       "  catch Boom nil) " &
       "[(out .get) ($sleep 10) (out .get)]",
       "[0 nil 9]"

  test "detached eval tasks retain pooled lexical ancestors and task context":
    ck """
      (let tasks ($cell []))
      (let lines ($cell []))
      (fn start []
        (let site (env ^bindings {^save (fn [task] (tasks .get; .push task))}))
        ($runtime/with_context {^output (fn [text] (lines .get; .push text))}
          (fn []
            (let name "detached")
            (eval (quote (scope
              (let task (spawn ^lane root (do ($sleep 10) ($println name))))
              (task .detach)
              (save task))) ^in site))))
      (let parent (spawn ^lane root (start)))
      (parent .join)
      (let pending (tasks .get))
      (let result (pending/0 .join))
      [(== ($head result) TaskOutcome/ok) (lines .get)]
    """, "[true [\"detached\\n\"]]"

  test "an actor handler can suspend on a channel mid-message":
    # The handler recvs from a channel while processing a message: its fiber parks,
    # the scheduler runs a producer task to feed the channel, and the handler
    # resumes and finishes the message. Proves actor handlers run as fibers.
    ck "(var out ($cell 0)) " &
       "(var ch ($channel ^capacity 1)) " &
       "(fn handle [ctx state msg] " &
       "  (var got (ch .recv)) " &
       "  (out .set (+ msg got)) " &
       "  ($actor/continue state)) " &
       "(var a ($actor/spawn ^init (fn [] 0) ^handle handle)) " &
       "(var p (spawn (ch .send 100))) " &
       "(a .send 5) " &
       "(out .get)", "105"
  test "an actor handler can suspend on a timer mid-message":
    ck "(var out ($cell 0)) " &
       "(fn handle [ctx state msg] " &
       "  ($sleep 5) " &
       "  (out .set msg) " &
       "  ($actor/continue state)) " &
       "(var a ($actor/spawn ^init (fn [] 0) ^handle handle)) " &
       "(a .send 42) " &
       "(out .get)", "42"
  test "actor ask returns a pending task instead of driving synchronously":
    ck "(type Get ^props {^reply (ReplyTo Int)}) " &
       "(impl Send for Get) " &
       "(var ch ($channel ^capacity 1)) " &
       "(fn handle [ctx state msg] " &
       "  (var got (ch .recv)) " &
       "  (match msg ^!exhaustive " &
       "    when (Get ^reply reply) " &
       "      (reply .send (+ state got)) " &
       "      ($actor/continue state))) " &
       "(var a ($actor/spawn ^init (fn [] 40) ^handle handle)) " &
       "(var pending (a .ask (fn [reply] (Get ^reply reply)))) " &
       "(ch .send 2) " &
       "(await pending)", "42"
  test "actor ask awaited inside a fiber parks until the reply is sent":
    ck "(type Get ^props {^reply (ReplyTo Int)}) " &
       "(impl Send for Get) " &
       "(scope " &
       "  (var a ($actor/spawn ^init (fn [] 41) " &
       "    ^handle (fn [ctx state msg] " &
       "      (match msg ^!exhaustive " &
       "        when (Get ^reply reply) " &
       "          (reply .send state) " &
       "          ($actor/continue state))))) " &
       "  (var t (spawn (await (a .ask (fn [reply] (Get ^reply reply)))))) " &
       "  (await t))", "41"

  test "actor ask timeout fails pending request and ignores late reply":
    ck "(type Get ^props {^reply (ReplyTo Int)}) " &
       "(impl Send for Get) " &
       "(var ch ($channel ^capacity 1)) " &
       "(var out ($cell 0)) " &
       "(fn handle [ctx state msg] " &
       "  (var (Get ^reply reply) msg) " &
       "  (var got (ch .recv)) " &
       "  (reply .send got) " &
       "  (out .set got) " &
       "  ($actor/continue state)) " &
       "(var a ($actor/spawn ^init (fn [] 0) ^handle handle)) " &
       "(var pending (a .ask ^timeout_ms 5 (fn [reply] (Get ^reply reply)))) " &
       "(var err (try (await pending) catch ActorError $err/.message)) " &
       "(ch .send 7) " &
       "[err ($sleep 1) (out .get)]",
       "[\"actor/ask timed out\" nil 7]"
    ck "(scope " &
       "  (type Get ^props {^reply (ReplyTo Int)}) " &
       "(impl Send for Get) " &
       "(var saved ($cell nil)) " &
       "(var ch ($channel ^capacity 1)) " &
       "(fn handle [ctx state msg] " &
       "  (var (Get ^reply reply) msg) " &
       "  (var got (ch .recv)) " &
       "  (try (reply .send got) catch Fault $err/.message) " &
       "  ($actor/continue state)) " &
       "(var a ($actor/spawn ^init (fn [] 0) ^handle handle)) " &
       "(var pending (a .ask ^timeout_ms 5 " &
       "  (fn [reply] (saved .set reply) (Get ^reply reply)))) " &
       "(var err (try (await pending) catch ActorError $err/.message)) " &
       "(var first-late (try ((saved .get) .send 9) " &
       "                  catch Fault $err/.message)) " &
       "(var second-late (try ((saved .get) .send 10) " &
       "                   catch Fault $err/.message)) " &
       "[err first-late second-late])",
       "[\"actor/ask timed out\" nil \"reply has already been sent\"]"

  test "a cancelled actor ask task is not completed by a late reply":
    expect GeneCancel:
      discard runStr("(type Get ^props {^reply (ReplyTo Int)}) " &
                     "(impl Send for Get) " &
                     "(type Tick ^impl [Send]) " &
                     "(impl Send for Tick) " &
                     "(var ch ($channel ^capacity 1)) " &
                     "(fn handle [ctx state msg] " &
                     "  (match msg ^!exhaustive " &
                     "    when (Get ^reply reply) " &
                     "      (var got (ch .recv)) " &
                     "      (reply .send got) " &
                     "      ($actor/continue state) " &
                     "    when (Tick) ($actor/continue state))) " &
                     "(var a ($actor/spawn ^init (fn [] 0) ^handle handle)) " &
                     "(var pending (a .ask (fn [reply] (Get ^reply reply)))) " &
                     "(pending .cancel) " &
                     "(ch .send 7) " &
                     "(a .send (Tick)) " &
                     "(await pending)")
    ck "(scope " &
       "  (type Get ^props {^reply (ReplyTo Int)}) " &
       "(impl Send for Get) " &
       "(var saved ($cell nil)) " &
       "(var ch ($channel ^capacity 1)) " &
       "(fn handle [ctx state msg] " &
       "  (var (Get ^reply reply) msg) " &
       "  (var got (ch .recv)) " &
       "  (try (reply .send got) catch Fault $err/.message) " &
       "  ($actor/continue state)) " &
       "(var a ($actor/spawn ^init (fn [] 0) ^handle handle)) " &
       "(var pending (a .ask " &
       "  (fn [reply] (saved .set reply) (Get ^reply reply)))) " &
       "(pending .cancel) " &
       "(var first-late (try ((saved .get) .send 9) " &
       "                  catch Fault $err/.message)) " &
       "(var second-late (try ((saved .get) .send 10) " &
       "                   catch Fault $err/.message)) " &
       "[first-late second-late])",
       "[nil \"reply has already been sent\"]"

  test "closing an owned actor cancels a scheduled ask reply":
    expect GeneCancel:
      discard runStr("(type Get ^props {^reply (ReplyTo Int)}) " &
                     "(impl Send for Get) " &
                     "(var pending nil) " &
                     "(scope " &
                     "  (var a ($actor/spawn ^init (fn [] 41) " &
                     "    ^handle (fn [ctx state msg] " &
                     "      (match msg ^!exhaustive " &
                     "        when (Get ^reply reply) " &
                     "          (reply .send state) " &
                     "          ($actor/continue state))))) " &
                     "  (set pending (a .ask " &
                     "    (fn [reply] (Get ^reply reply)))) " &
                     "  nil) " &
                     "(await pending)")

  test "closing an owned actor removes blocked handler fibers":
    ck "(var out ($cell 0)) " &
       "(var ch ($channel ^capacity 1)) " &
       "(scope " &
       "  (var a ($actor/spawn ^init (fn [] 0) " &
       "    ^handle (fn [ctx state msg] " &
       "      (var got (ch .recv)) " &
       "      (out .set got) " &
       "      ($actor/continue state)))) " &
       "  (a .send 1) " &
       "  nil) " &
       "(ch .send 7) " &
       "(var gate ($channel ^capacity 1)) " &
       "(var t (spawn (gate .recv))) " &
       "(gate .send 1) " &
       "(await t) " &
       "(out .get)", "0"

  test "try_send in a fiber wakes a peer parked in recv":
    # Regression: biChannelTrySend was missing wakeChannelWaiters.
    # The receiver fiber runs first (schedRunQueue ordering), parks on the empty
    # channel, and the try_send fiber runs second. Without the fix, the receiver
    # stays in schedWaiters after try_send and the await deadlocks.
    ck "(scope (var ch ($channel ^capacity 1)) " &
       "  (var t (spawn (ch .recv))) " &
       "  (spawn (ch .try_send 42)) " &
       "  (await t))", "42"

  test "try_recv in a fiber wakes a peer parked in send":
    # Regression: biChannelTryRecv was missing wakeChannelWaiters.
    # Fill the channel at root, spawn a sender (parks when it runs), then spawn a
    # try_recv (runs second, pops the item). Without the fix, the parked sender
    # stays in schedWaiters after try_recv and the await deadlocks.
    ck "(scope (var ch ($channel ^capacity 1)) " &
       "  (ch .send 1) " &
       "  (var t (spawn (ch .send 2))) " &
       "  (spawn (ch .try_recv)) " &
       "  (await t) " &
       "  (ch .recv))", "2"

suite "vm — actors":
  test "actor values are opaque display values":
    ck "($actor/spawn ^init (fn [] 0) " &
       "             ^handle (fn [ctx state msg] ($actor/continue state)))",
       "(actor)"

  test "actor send processes messages sequentially":
    ck "(var out ($cell 0)) " &
       "(fn handle [ctx state msg] : (ActorStep Int) " &
       "  (var next (+ state msg)) " &
       "  (out .set next) " &
       "  ($actor/continue next)) " &
       "(var counter : (ActorRef Int) " &
       "  ($actor/spawn ^init (fn [] 0) ^handle handle)) " &
       "(counter .send 2) " &
       "(counter .send 5) " &
       "(out .get)",
       "7"

  test "actor try_send returns before running the handler":
    ck "(var gate ($channel ^capacity 1)) " &
       "(var seen ($cell 0)) " &
       "(var a ($actor/spawn ^init (fn [] 0) " &
       "  ^handle (fn [ctx state msg] " &
       "    (gate .recv) " &
       "    (seen .set msg) " &
       "    ($actor/continue msg)))) " &
       "(var before [(a .try_send 7) (seen .get)]) " &
       "(gate .send 1) " &
       "($sleep 0) " &
       "before",
       "[true 0]"
    ck "(var gate ($channel ^capacity 1)) " &
       "(var seen ($cell 0)) " &
       "(var a ($actor/spawn ^init (fn [] 0) " &
       "  ^handle (fn [ctx state msg] " &
       "    (gate .recv) " &
       "    (seen .set msg) " &
       "    ($actor/continue msg)))) " &
       "(a .try_send 7) " &
       "(gate .send 1) " &
       "($sleep 0) " &
       "(seen .get)",
       "7"

  test "actor stop closes the actor":
    ck "(var a : (ActorRef Int) " &
       "  ($actor/spawn ^init (fn [] 0) " &
       "    ^handle (fn [ctx state msg] ($actor/stop)))) " &
       "(a .send 1) " &
       "(try (a .send 2) catch ActorClosed $err/.message)",
       "\"actor is closed\""
    ck "(var a : (ActorRef Int) " &
       "  ($actor/spawn ^init (fn [] 0) " &
       "    ^handle (fn [ctx state msg] ($actor/stop)))) " &
       "(a .send 1) " &
       "(a .try_send 2)",
       "false"

  test "actor sends check message type and Send":
    ck "(var a : (ActorRef Int) " &
       "  ($actor/spawn ^init (fn [] 0) " &
       "    ^handle (fn [ctx state msg] ($actor/continue state)))) " &
       "(try (a .send \"bad\") catch TypeFault $err/where)",
       "\"actor/send message\""
    ck "(var a ($actor/spawn ^init (fn [] 0) " &
       "  ^handle (fn [ctx state msg] ($actor/continue state)))) " &
       "(try (a .send [1]) catch TypeFault $err/expected)",
       "\"Send\""

  test "actor message type is explicit inferred or Any":
    ck "(type Msg ^props {^n Int}) (impl Send for Msg) " &
       "(var a ($actor/spawn ^init (fn [] 0) " &
       "  ^handle (fn [ctx state msg : Msg] ($actor/continue state)))) " &
       "(fn use [x : (ActorRef Msg)] true) (use a)",
       "true"
    ck "(type Msg ^props {^n Int}) (impl Send for Msg) " &
       "(var a ($actor/spawn ^type Msg ^init (fn [] 0) " &
       "  ^handle (fn [ctx state msg : Int] ($actor/continue state)))) " &
       "(fn use [x : (ActorRef Msg)] true) (use a)",
       "true"
    ck "(var a ($actor/spawn ^init (fn [] 0) " &
       "  ^handle (fn [ctx state msg] ($actor/continue state)))) " &
       "(fn use [x : (ActorRef Any)] true) (use a)",
       "true"
    expect GeneError:
      discard runStr("(var a : (ActorRef Int) " &
        "($actor/spawn ^type Any ^init (fn [] 0) " &
        "  ^handle (fn [ctx state msg] ($actor/continue state))))")

  test "actor refs are Send values":
    ck "(var a ($actor/spawn ^init (fn [] 0) " &
       "  ^handle (fn [ctx state msg] ($actor/continue state)))) " &
       "(var ch ($channel)) " &
       "(ch .send a) " &
       "(ch .recv)",
       "(actor)"

  test "actor ask returns a task with a one-shot reply":
    ck "(type Get ^props {^reply (ReplyTo Int)}) " &
       "(impl Send for Get) " &
       "(fn handle [ctx state msg] : (ActorStep Int) " &
       "  (match msg ^!exhaustive " &
       "    when (Get ^reply reply) " &
       "      (reply .send state) " &
       "      ($actor/continue state))) " &
       "(var a : (ActorRef Get) " &
       "  ($actor/spawn ^init (fn [] 41) ^handle handle)) " &
       "(await (a .ask (fn [reply] (Get ^reply reply))))",
       "41"
    ck "(type Get ^props {^reply (ReplyTo Int)}) " &
       "(impl Send for Get) " &
       "(scope " &
       "  (var a : (ActorRef Get) " &
       "    ($actor/spawn ^init (fn [] 41) " &
       "      ^handle (fn [ctx state msg] " &
       "        (match msg ^!exhaustive " &
       "          when (Get ^reply reply) " &
       "            (reply .send state) " &
       "            ($actor/continue state))))) " &
       "  (fn (choose result err) [t : (Task result err) fallback : result] " &
       "    fallback) " &
       "  (try (choose (a .ask (fn [reply] (Get ^reply reply))) \"bad\") " &
       "       catch TypeFault $err/expected))",
       "\"Int\""

  test "actor ask enforces ReplyTo result type and reports missing replies":
    ck "(type Get ^props {^reply (ReplyTo Int)}) " &
       "(impl Send for Get) " &
       "(var a : (ActorRef Get) " &
       "  ($actor/spawn ^init (fn [] 0) " &
       "    ^handle (fn [ctx state msg] " &
       "      (match msg ^!exhaustive " &
       "        when (Get ^reply reply) " &
       "          (reply .send \"bad\") " &
       "          ($actor/continue state))))) " &
       "(try (await (a .ask (fn [reply] (Get ^reply reply)))) " &
       "catch TypeFault $err/where)",
       "\"ReplyTo/send value\""
    ck "(type Get ^props {^reply (ReplyTo Int)}) " &
       "(impl Send for Get) " &
       "(var a : (ActorRef Get) " &
       "  ($actor/spawn ^init (fn [] 0) " &
       "    ^handle (fn [ctx state msg] ($actor/continue state)))) " &
       "(try (await (a .ask (fn [reply] (Get ^reply reply)))) " &
       "catch ActorError $err/.message)",
       "\"actor/ask did not receive a reply\""

  test "task scopes close owned actors on exit":
    ck "(var a (scope " &
       "  ($actor/spawn ^init (fn [] 0) " &
       "    ^handle (fn [ctx state msg] ($actor/continue state))))) " &
       "(a .try_send 1)",
       "false"
    ck "(type Boom : Error) " &
       " " &
       "(var a nil) " &
       "(try " &
       "  (scope " &
       "    (set a ($actor/spawn ^init (fn [] 0) " &
       "      ^handle (fn [ctx state msg] ($actor/continue state)))) " &
       "    (fail (Boom ^_msg \"x\"))) " &
       "catch Boom $err/.message) " &
       "(a .try_send 1)",
       "false"

  test "supervisors own actors and apply failure strategies":
    ck "(var a (supervisor ^strategy stop " &
       "  ($actor/spawn ^init (fn [] 0) " &
       "    ^handle (fn [ctx state msg] ($actor/continue state))))) " &
       "(a .try_send 1)",
       "false"
    ck "(type Boom : Error) " &
       " " &
       "(var seen ($cell 0)) " &
       "(supervisor ^strategy restart " &
       "  (var a ($actor/spawn ^init (fn [] 10) " &
       "    ^handle (fn [ctx state msg] " &
       "      (if (== msg 1) " &
       "        (fail (Boom ^_msg \"bad\")) " &
       "        else (do " &
       "          (seen .set state) " &
       "          ($actor/continue (+ state msg))))))) " &
       "  (a .send 1) " &
       "  (a .send 5) " &
       "  (seen .get))",
       "10"

  test "supervisor failure retries are bounded FIFO with observable drops":
    ck "(type Boom : Error) " &
       " " &
       "(var events ($channel ^capacity 1)) " &
       "(supervisor ^strategy restart ^events events " &
       "  (var i 0) (var a nil) " &
       "  (while (< i 66) " &
       "    (set a ($actor/spawn ^init (fn [] 0) " &
       "      ^handle (fn [ctx state msg] " &
       "        (fail (Boom ^_msg \"bad\"))))) " &
       "    (spawn (a .send i)) " &
       "    (set i (+ i 1))) " &
       "  (var attempts 0) " &
       "  (var stats ($runtime/gc_stats)) " &
       "  (while (< attempts 1000) " &
       "    (if (> stats/supervisor_retry_drops 0) (break)) " &
       "    ($sleep 1) " &
       "    (set attempts (+ attempts 1)) " &
       "    (set stats ($runtime/gc_stats))) " &
       "  (var first (events .recv)) " &
       "  (var second (events .recv)) " &
       "  (var drained 0) " &
       "  (while (< drained 62) " &
       "    (events .recv) " &
       "    (set drained (+ drained 1))) " &
       "  [stats/supervisor_retry_pending " &
       "   stats/supervisor_retry_capacity " &
       "   stats/supervisor_retry_high_water " &
       "   stats/supervisor_retry_drops " &
       "   first/failed_message second/failed_message])",
       "[64 64 64 1 0 1]"

  test "supervisor failure delivery uses event and dead_letter channels":
    ck "(type Boom : Error) " &
       " " &
       "(var events ($channel ^capacity 4)) " &
       "(var seen ($cell 0)) " &
       "(supervisor ^strategy restart ^events events " &
       "  (var a ($actor/spawn ^mailbox 4 ^init (fn [] 10) " &
       "    ^handle (fn [ctx state msg] " &
       "      (if (== msg 1) " &
       "        (fail (Boom ^_msg \"bad\")) " &
       "        else (do " &
       "          (seen .set state) " &
       "          ($actor/continue (+ state msg))))))) " &
       "  (spawn (a .send 1)) " &
       "  (spawn (a .send 5)) " &
       "  ($sleep 1) " &
       "  (var event (events .recv)) " &
       "  (var tries 0) " &
       "  (while (< tries 100) " &
       "    (if (== (seen .get) 0) " &
       "      ($sleep 1) (set tries (+ tries 1)) " &
       "      else (set tries 100))) " &
       "  [(seen .get) " &
       "   (match event ^!exhaustive " &
       "     when (ActorFailure ^failed_message failed " &
       "                         ^error (Boom ^_msg m) " &
       "                         ^panic p ^strategy s) " &
       "       [failed m p s])])",
       "[10 [1 \"bad\" false restart]]"
    ck "(type Boom : Error) " &
       " " &
       "(var events ($channel ^capacity 1)) " &
       "(var dead ($channel ^capacity 2)) " &
       "(events .send \"busy\") " &
       "(supervisor ^strategy restart ^events events ^dead_letter dead " &
       "  (var a ($actor/spawn ^init (fn [] 0) " &
       "    ^handle (fn [ctx state msg] " &
       "      (fail (Boom ^_msg \"bad\"))))) " &
       "  (a .send 1) " &
       "  ($sleep 1) " &
       "  (var event (dead .recv)) " &
       "  (var busy (events .recv)) " &
       "  [busy " &
       "   (match event ^!exhaustive " &
       "     when (ActorFailure ^failed_message failed " &
       "                         ^error (Boom ^_msg m) " &
       "                         ^strategy s) " &
       "       [failed m s])])",
       "[\"busy\" [1 \"bad\" restart]]"
    ck "(type Boom : Error) " &
       " " &
       "(var events ($channel ^capacity 1)) " &
       "(var dead ($channel ^capacity 1)) " &
       "(events .send \"busy\") " &
       "(dead .send \"dead-busy\") " &
       "(supervisor ^strategy restart ^events events ^dead_letter dead " &
       "  (var a ($actor/spawn ^init (fn [] 0) " &
       "    ^handle (fn [ctx state msg] " &
       "      (fail (Boom ^_msg \"bad\"))))) " &
       "  (a .send 4) " &
       "  ($sleep 1) " &
       "  (var dead-busy (dead .recv)) " &
       "  (var event (dead .recv)) " &
       "  (var busy (events .recv)) " &
       "  [busy dead-busy " &
       "   (match event ^!exhaustive " &
       "     when (ActorFailure ^failed_message failed " &
       "                         ^error (Boom ^_msg m) " &
       "                         ^strategy s) " &
       "       [failed m s])])",
       "[\"busy\" \"dead-busy\" [4 \"bad\" restart]]"
    ck "(type Boom : Error) " &
       " " &
       "(var events ($channel ^capacity 1)) " &
       "(events .send \"busy\") " &
       "(supervisor ^strategy restart ^events events " &
       "  (var a ($actor/spawn ^init (fn [] 0) " &
       "    ^handle (fn [ctx state msg] " &
       "      (fail (Boom ^_msg \"bad\"))))) " &
       "  (a .send 3) " &
       "  (var busy (events .recv)) " &
       "  (var event (events .recv)) " &
       "  [busy " &
       "   (match event ^!exhaustive " &
       "     when (ActorFailure ^failed_message failed " &
       "                         ^error (Boom ^_msg m) " &
       "                         ^strategy s) " &
       "       [failed m s])])",
       "[\"busy\" [3 \"bad\" restart]]"
    ck "(type Boom : Error) " &
       " " &
       "(var events ($channel ^capacity 1)) " &
       "(var dead ($channel ^capacity 1)) " &
       "(events .close) " &
       "(supervisor ^strategy restart ^events events ^dead_letter dead " &
       "  (var a ($actor/spawn ^init (fn [] 0) " &
       "    ^handle (fn [ctx state msg] " &
       "      (fail (Boom ^_msg \"bad\"))))) " &
       "  (a .send 2) " &
       "  ($sleep 1) " &
       "  (var event (dead .recv)) " &
       "  (match event ^!exhaustive " &
       "    when (ActorFailure ^failed_message failed " &
       "                        ^error (Boom ^_msg m) " &
       "                        ^strategy s) " &
       "      [failed m s]))",
       "[2 \"bad\" restart]"
    ck "(type Boom : Error) " &
       " " &
       "(var events : (Channel Int) ($channel ^capacity 1)) " &
       "(var dead ($channel ^capacity 1)) " &
       "(supervisor ^strategy restart ^events events ^dead_letter dead " &
       "  (var a ($actor/spawn ^init (fn [] 0) " &
       "    ^handle (fn [ctx state msg] " &
       "      (fail (Boom ^_msg \"bad\"))))) " &
       "  (a .send 6) " &
       "  ($sleep 1) " &
       "  (var event (dead .recv)) " &
       "  (match event ^!exhaustive " &
       "    when (ActorFailure ^failed_message failed " &
       "                        ^error (Boom ^_msg m) " &
       "                        ^strategy s) " &
       "      [failed m s]))",
       "[6 \"bad\" restart]"
    ck "(type Boom : Error) " &
       " " &
       "(var events ($channel ^capacity 1)) " &
       "(var dead ($channel ^capacity 1)) " &
       "(events .close) " &
       "(dead .close) " &
       "(var seen ($cell 0)) " &
       "(supervisor ^strategy restart ^events events ^dead_letter dead " &
       "  (var a ($actor/spawn ^mailbox 4 ^init (fn [] 10) " &
       "    ^handle (fn [ctx state msg] " &
       "      (if (== msg 1) " &
       "        (fail (Boom ^_msg \"bad\")) " &
       "        else (do " &
       "          (seen .set state) " &
       "          ($actor/continue (+ state msg))))))) " &
       "  (a .send 1) " &
       "  (a .send 5) " &
       "  ($sleep 1) " &
       "  (seen .get))",
       "10"
    ck "(type Boom : Error) " &
       " " &
       "(var a nil) " &
       "[(try " &
       "   (supervisor ^strategy escalate " &
       "     (set a ($actor/spawn ^init (fn [] 0) " &
       "       ^handle (fn [ctx state msg] " &
       "         (fail (Boom ^_msg \"bad\"))))) " &
       "     (a .send 1)) " &
       "   catch Boom $err/.message) " &
       " (a .try_send 2)]",
       "[\"bad\" false]"
    ck "(type Boom : Error) " &
       " " &
       "(type Get ^props {^reply (ReplyTo Int)}) " &
       "(impl Send for Get) " &
       "(try " &
       "  (supervisor ^strategy escalate " &
       "    (var a ($actor/spawn ^init (fn [] 0) " &
       "      ^handle (fn [ctx state msg] " &
       "        (fail (Boom ^_msg \"bad\"))))) " &
       "    (var pending (a .ask (fn [reply] (Get ^reply reply)))) " &
       "    ($sleep 1) " &
       "    \"after\") " &
       "  catch Boom $err/.message)",
       "\"bad\""
    ck "(type Boom : Error) " &
       " " &
       "(var parent-events ($channel ^capacity 2)) " &
       "(var outcome " &
       "  (try " &
       "    (supervisor ^strategy stop ^events parent-events " &
       "      (supervisor ^strategy escalate " &
       "        (var a ($actor/spawn ^init (fn [] 0) " &
       "          ^handle (fn [ctx state msg] " &
       "            (fail (Boom ^_msg \"bad\"))))) " &
       "        (a .send 7))) " &
       "    catch Boom $err/.message)) " &
       "(var event (parent-events .recv)) " &
       "[outcome " &
       " (match event ^!exhaustive " &
       "   when (ActorFailure ^failed_message failed " &
       "                       ^error (Boom ^_msg m) " &
       "                       ^strategy s) " &
       "     [failed m s])]",
       "[\"bad\" [7 \"bad\" escalate]]"
    # A handler's Panic goes through the strategy: the actor stops, the ask
    # fails with the Panic, and the supervisor body carries on.
    check runStr("(type Get ^props {^reply (ReplyTo Int)}) " &
                 "(impl Send for Get) " &
                 "(supervisor ^strategy stop " &
                 "  (var a ($actor/spawn ^init (fn [] 0) " &
                 "    ^handle (fn [ctx state msg] " &
                 "      (panic \"halt\")))) " &
                 "  (var pending (a .ask (fn [reply] (Get ^reply reply)))) " &
                 "  ($sleep 1) " &
                 "  [(try (await pending) \"none\" catch Panic \"panic\") \"after\"])").print() ==
      "[\"panic\" \"after\"]"
    expect GeneCancel:
      discard runStr("(type Boom : Error) " &
                     " " &
                     "(type Get ^props {^reply (ReplyTo Int)}) " &
                     "(impl Send for Get) " &
                     "(supervisor ^strategy stop " &
                     "  (var a ($actor/spawn ^mailbox 4 ^init (fn [] 0) " &
                     "    ^handle (fn [ctx state msg] " &
                     "      (fail (Boom ^_msg \"bad\"))))) " &
                     "  (var first (a .ask (fn [reply] (Get ^reply reply)))) " &
                     "  (var second (a .ask (fn [reply] (Get ^reply reply)))) " &
                     "  ($sleep 1) " &
                     "  (await second))")
    expect GeneError:
      discard runStr("(supervisor nil)")
    expect GeneError:
      discard runStr("(supervisor ^strategy unknown nil)")
    expect GeneError:
      discard runStr("(supervisor ^strategy stop ^events 1 nil)")
    expect GeneError:
      discard runStr("(supervisor ^strategy stop ^dead_letter 1 nil)")

  test "actor handler must return an ActorStep":
    ck "(var a : (ActorRef Int) " &
       "  ($actor/spawn ^init (fn [] 0) " &
       "    ^handle (fn [ctx state msg] 99))) " &
       "(try (a .send 1) catch TypeFault $err/where)",
       "\"actor handler return\""

  test "actor operations require actors":
    expect GeneError:
      discard runStr("($actor/spawn ^handle (fn [ctx state msg] ($actor/stop)))")
    expect GeneError: discard runStr("(1 .send 2)")
    expect GeneError: discard runStr("(1 .ReplyTo:send 2)")

suite "vm — streams":
  test "read_one and read_all expose parsed forms":
    ck "($read_one \"(+ 1 2)\")", "(+ 1 2)"
    ck "(eval ($read_one \"(+ 1 2)\") ^in (env))", "3"
    ck "($read_one \"#_ (ignored)\")", "nil"
    ck "(var s ($read_all \"(a) #_ (ignored) (b 2)\")) " &
       "[(s .next) (s .next) (s .has_next)]",
       "[(a) (b 2) false]"
    ck "(try ($read_one \"(a\") catch Error $err/.message)",
       "\"read_one: unexpected EOF: unclosed '('\\n  while reading '(' opened at 1:1; expected ')'\""
    ck "(try ($read_one \"(a\") catch ParseError $err/.message)",
       "\"read_one: unexpected EOF: unclosed '('\\n  while reading '(' opened at 1:1; expected ')'\""
    expect GeneError: discard runStr("($read_one 1)")
    expect GeneError: discard runStr("($read_all 1)")
    expect GeneError: discard runStr("($read_one \"1 2\")")

  test "lex_all exposes typed reader tokens":
    ck "(var s ($lex_all \"(+ 1)\")) " &
       "(var t (s .next)) " &
       "(var k t/kind) (var x t/lexeme) (var l t/line) (var c t/col) " &
       "[k x l c]",
       "[l_paren \"(\" 1 1]"
    ck "(fn first-token [s : (Stream Token Never)] (s .next)) " &
       "(var t (first-token ($lex_all \"name\"))) " &
       "(var k t/kind) (var x t/lexeme) [k x]",
       "[symbol \"name\"]"
    ck "(try ($lex_all \"\\\"\") catch LexError $err/.message)",
       "\"lex_all: unterminated string literal\""
    expect GeneError: discard runStr("($lex_all 1)")

  test "stream values are opaque display values":
    ck "($to_stream [1 2])", "(stream)"

  test "stream has_next, peek, next, and close pull values":
    ck "(var s ($to_stream [1 2])) " &
       "[(s .has_next) " &
       " (s .peek) " &
       " (s .next) " &
       " (s .peek) " &
       " (s .next) " &
       " (s .has_next) " &
       " (s .close) " &
       " (s .has_next)]",
       "[true 1 1 2 2 false nil false]"

  test "streams emit nil items":
    ck "(var s ($to_stream [1 nil 2])) " &
       "[(s .next) (s .next) (s .has_next)]",
       "[1 nil true]"

  test "map pairs can be streamed":
    ck "(var s ($to_pairs_stream {^a 1 ^b 2})) " &
       "[(s .next) (s .next) (s .has_next)]",
       "[[\"a\" 1] [\"b\" 2] false]"
    ck "(var s ($to_pairs_stream {^a 1})) " &
       "(var pair (s .next)) " &
       "(fn key [x : Str] x) (key pair/0)",
       "\"a\""

  test "stream map transforms pulled values":
    ck "(var s ($map ($to_stream [1 2 3]) (fn [x] (* x 2)))) " &
       "[(s .next) (s .next) (s .next) " &
       " (s .has_next)]",
       "[2 4 6 false]"

  test "stream map emits nil results":
    ck "(var s ($map ($to_stream [1 2]) (fn [x] (if (== x 1) nil else x)))) " &
       "[(s .next) (s .has_next) (s .next) (s .has_next)]",
       "[nil true 2 false]"

  test "stream map is lazy":
    ck "(var hits ($cell 0)) " &
       "(var s ($map ($to_stream [1 2 3]) " &
       "            (fn [x] (hits .update (fn [n] (+ n 1))) (* x 2)))) " &
       "[(hits .get) " &
       " (s .next) (hits .get) " &
       " (s .next) (hits .get)]",
       "[0 2 1 4 2]"

  test "stream filter keeps truthy predicate results":
    ck "(var s ($filter ($to_stream [1 2 3]) (fn [x] (> x 1)))) " &
       "[(s .next) (s .next) (s .has_next)]",
       "[2 3 false]"

  test "stream filter is lazy":
    ck "(var hits ($cell 0)) " &
       "(var s ($filter ($to_stream [1 2 3]) " &
       "               (fn [x] (hits .update (fn [n] (+ n 1))) (> x 1)))) " &
       "[(hits .get) " &
       " (s .next) (hits .get) " &
       " (s .next) (hits .get)]",
       "[0 2 2 3 3]"

  test "stream take limits pulled values":
    ck "(var s ($take ($to_stream [1 2 3]) 2)) " &
       "[(s .next) (s .next) (s .has_next)]",
       "[1 2 false]"

  test "stream take does not over-pull upstream":
    ck "(var hits ($cell 0)) " &
       "(var source ($map ($to_stream [1 2 3]) " &
       "                 (fn [x] (hits .update (fn [n] (+ n 1))) x))) " &
       "(var s ($take source 1)) " &
       "[(hits .get) " &
       " (s .next) (hits .get) " &
       " (s .has_next) (hits .get)]",
       "[0 1 1 false 1]"

  test "naturally exhausted take detaches and leaves upstream resumable":
    ck "(var source ($to_stream [1 2 3])) " &
       "(for x in ($take source 2) x) " &
       "[(source .has_next) (source .next)]",
       "[true 3]"

  test "producer errors are terminal and close owned upstream once":
    ck "(type Boom : Error) " &
       " " &
       "(var calls ($cell 0)) " &
       "(var closes ($cell 0)) " &
       "(fn ^^generator source [] : (Stream Int Never) " &
       "  (try (yield 1) (yield 2) " &
       "   ensure (closes .update (fn [n] (+ n 1))))) " &
       "(var s ($map (source) " &
       "  (fn [x] (calls .update (fn [n] (+ n 1))) " &
       "          (fail (Boom ^_msg \"boom\"))))) " &
       "(var first (try (s .has_next) " &
       "  catch Boom $err/.message)) " &
       "(var after (s .has_next)) " &
       "(var terminal (try (s .next) " &
       "  catch EndOfStream $err/.message)) " &
       "[first after terminal (calls .get) (closes .get)]",
       "[\"boom\" false \"end of stream\" 1 1]"
    ck "(type PredBoom : Error) " &
       " " &
       "(var calls ($cell 0)) " &
       "(var s ($filter ($to_stream [1 2]) " &
       "  (fn [x] (calls .update (fn [n] (+ n 1))) " &
       "          (fail (PredBoom ^_msg \"predicate\"))))) " &
       "(var first (try (s .next) " &
       "  catch PredBoom $err/.message)) " &
       "[first (s .has_next) (calls .get)]",
       "[\"predicate\" false 1]"

  test "generator close unwinds nested ensures in LIFO order":
    ck "(var log ($cell [])) " &
       "(fn note [x] (log .update (fn [xs] [xs... x]))) " &
       "(fn ^^generator gen [] : (Stream Int Never) " &
       "  (try " &
       "    (try (yield 1) (yield 2) ensure (note `inner)) " &
       "   ensure (note `outer))) " &
       "(var s (gen)) " &
       "(s .next) " &
       "(s .close) " &
       "(s .close) " &
       "[(log .get) (s .has_next)]",
       "[[inner outer] false]"

  test "generator close preserves the first cleanup error and finishes ensures":
    ck "(type Cleanup : Error) " &
       " " &
       "(var outer-ran ($cell false)) " &
       "(fn ^^generator gen ^errors [Cleanup] [] : (Stream Int Cleanup) " &
       "  (try " &
       "    (try (yield 1) " &
       "     ensure (fail (Cleanup ^_msg \"first\"))) " &
       "   ensure " &
       "     (outer-ran .set true) " &
       "     (fail (Cleanup ^_msg \"second\")))) " &
       "(var s (gen)) " &
       "(s .next) " &
       "(var message (try (s .close) " &
       "  catch Cleanup $err/.message)) " &
       "[message (outer-ran .get) (s .has_next)]",
       "[\"first\" true false]"

  test "task cancellation closes an active generator and runs ensure once":
    let scope = newGlobalScope()
    var cancelled = false
    try:
      discard run(compileSource(
        "(var closes ($cell 0)) " &
        "(fn ^^generator gen [] : (Stream Int Never) " &
        "  (try (while true (yield 1)) " &
        "   ensure (closes .update (fn [n] (+ n 1))))) " &
        "(scope " &
        "  (var t (spawn (for x in (gen) ($sleep 10)))) " &
        "  ($sleep 0) " &
        "  (t .cancel) " &
        "  (await t))"), scope)
    except GeneCancel:
      cancelled = true
    check cancelled
    check scope.lookup("closes").cellValue.intVal == 1

  test "return exits functions and terminates generators without an item":
    ck "(fn choose [yes] (if yes (return 7)) 9) " &
       "[(choose true) (choose false)]",
       "[7 9]"
    ck "(var cleaned ($cell 0)) " &
       "(fn stop [] " &
       "  (try (return 8) " &
       "   ensure (cleaned .update (fn [n] (+ n 1))))) " &
       "[(stop) (cleaned .get)]",
       "[8 1]"
    ck "(fn outer [] " &
       "  (fn inner [] (return 1) 99) " &
       "  [(inner) 2]) " &
       "(outer)",
       "[1 2]"
    ck "(var cleaned ($cell 0)) " &
       "(fn inner [] (return 3) 99) " &
       "(fn outer [] " &
       "  (try (var value (inner)) (+ value 4) " &
       "   ensure (cleaned .update (fn [n] (+ n 1))))) " &
       "[(outer) (cleaned .get)]",
       "[7 1]"
    ck "(var closes ($cell 0)) " &
       "(fn ^^generator source [] : (Stream Int Never) " &
       "  (try (yield 4) (yield 5) " &
       "   ensure (closes .update (fn [n] (+ n 1))))) " &
       "(fn first [s] " &
       "  (for x in s (return x)) " &
       "  0) " &
       "(var s (source)) " &
       "[(first s) (closes .get) (s .has_next)]",
       "[4 1 false]"
    ck "(fn ^^generator gen [] : (Stream Int Never) " &
       "  (yield 1) (return) (yield 2)) " &
       "(var s (gen)) " &
       "[(s .next) (s .has_next) " &
       " (try (s .peek) catch EndOfStream $err/.message)]",
       "[1 false \"end of stream\"]"
    expect GeneError:
      discard compileSource("(fn ^^generator bad [] : (Stream Int Never) " &
                            "  (yield 1) (return 2))")

  test "stream into materializes list and map targets":
    ck "[($into ($to_stream [2 3]) [1]) " &
       " ($into ($to_pairs_stream {^b 2}) {^a 1})]",
       "[[1 2 3] {^a 1 ^b 2}]"

  test "stream next and peek raise EndOfStream shape":
    ck "(try (var s ($to_stream [])) (s .next) " &
       "catch EndOfStream $err/.message)",
       "\"end of stream\""
    ck "(try (var s ($to_stream [])) (s .peek) " &
       "catch EndOfStream $err/.message)",
       "\"end of stream\""

  test "Stream annotations accept streams only":
    ck "(fn first [s : Stream] (s .next)) (first ($to_stream [3]))", "3"
    ck "(fn first [s : (Stream Int Never)] (s .next)) " &
       "(first ($to_stream [4]))", "4"
    ck "(fn accept [s : (Stream Int Never)] 7) " &
       "(accept ($to_stream [\"bad\"]))", "7"
    ck "(try (fn first [s : (Stream Int Never)] (s .next)) " &
       "     (first ($to_stream [\"bad\"])) " &
       "catch TypeFault $err/where)",
       "\"Stream/next item\""
    ck "(try (fn typed [s] : (Stream Int Never) s) " &
       "     (var s (typed ($to_stream [\"bad\"]))) " &
       "     (s .next) " &
       "catch TypeFault $err/expected)",
       "\"Int\""
    expect GeneError:
      discard runStr("(fn first [s : Stream] s) (first [1])")

  test "stream operations require streams":
    expect GeneError: discard runStr("([1] .next)")
    expect GeneError: discard runStr("($to_stream {^a 1})")
    expect GeneError: discard runStr("($to_pairs_stream [1])")
    expect GeneError: discard runStr("($take ($to_stream [1]) -1)")
    expect GeneError: discard runStr("($into ($to_stream [1]) {})")
    # The generic collection operations dispatch on the receiver (design §6.2):
    # eager kinds answer in their own kind, and a receiver whose type declares
    # no such method raises the send path's MessageFault (§9) from both the
    # send and the function spelling.
    expect GeneError: discard runStr("($map 42 (fn [x] x))")
    expect GeneError: discard runStr("(42 .filter (fn [x] true))")
    ck "($map [1 2] (fn [x] (* x 10)))", "[10 20]"
    ck "($take [1 2 3] 2)", "[1 2]"
    ck "($into [1] [])", "[1]"

suite "vm — printer view of callables":
  test "functions print a display form":
    ck "(fn [x] x)", "(fn)"                  # anonymous
    ck "(fn double [x] (* x 2))", "(fn double)"  # named form sets the name
    check runStr("+").print() == "(native-fn +)"
  test "namespaces print a display form":
    ck "(ns math (var pi 3))", "(ns math)"

suite "vm — Str-only PropMap keys and Path segments":
  test "PropMap iteration yields Str keys equal to string literals":
    ck "(var out []) (map_for [k v] in {^name \"Ada\" ^role \"admin\"} " &
       "  (out .push [(== k \"name\") k v])) out",
       "[[true \"name\" \"Ada\"] [false \"role\" \"admin\"]]"
    ck "($map_keys {^a 1 ^b 2})", "[\"a\" \"b\"]"
    ck "($into ($to_pairs_stream {^a 1 ^b 2}) [])", "[[\"a\" 1] [\"b\" 2]]"
    ck "($into ($to_pairs_stream {^a 1 ^b 2}) {})", "{^a 1 ^b 2}"

  test "PropMap operations reject Sym keys":
    expect GeneError: discard runStr("({^a 1} .get (quote a))")
    expect GeneError: discard runStr("({} .set (quote a) 1)")
    expect GeneError: discard runStr("({} .put (quote a) 1)")
    expect GeneError: discard runStr("({^a 1} .delete (quote a))")
    expect GeneError: discard runStr("({^a 1} .assoc (quote b) 2)")
    expect GeneError: discard runStr("({^a 1} .dissoc (quote a))")
    expect GeneError: discard runStr("($has_key? {^a 1} (quote a))")
    expect GeneError: discard runStr("($into ($to_stream [[(quote a) 1]]) {})")

  test "Path segments reject Sym while static keys, dynamic Str, and HashMap as_key work":
    ck "(let d {^a 1}) (let k \"a\") [d/a d/%k ((Path \"a\") d)]", "[1 1 1]"
    ck "(let hm {{(quote a) : 1 \"a\" : 2}}) " &
       "[((Path ($path/as_key (quote a))) hm) ((Path ($path/as_key \"a\")) hm) hm/a]",
       "[1 2 2]"
    expect GeneError: discard runStr("(let d {^a 1}) (let s (quote a)) d/%s")
    expect GeneError: discard runStr("(Path (quote a))")
    expect GeneError: discard runStr("(Path [(quote a)])")
    expect GeneError: discard runStr("(var d {^a 1}) (let s (quote a)) (set d/%s 2)")
