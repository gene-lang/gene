import gene/[types, compiler, vm, printer, gir, jit]
import std/[os, random, strutils, unittest]

proc outcome(source: string, enabled: bool): string =
  ## What `source` evaluates to, or the message it fails with, with the JIT on
  ## or off.
  let saved = jitEnabled
  jitEnabled = enabled
  try:
    result = run(compileSource(source), newGlobalScope()).print()
  except GeneError as error:
    result = "error: " & error.msg
  finally:
    jitEnabled = saved

proc phases(source: string): seq[JitPhase] =
  ## Where each function of `source`, in order, stands after it has run.
  let chunk = compileSource(source)
  jitReport = existsEnv("GENE_JIT_REPORT")
  try: discard run(chunk, newGlobalScope())
  except GeneError: discard
  for fn in chunk.functions: result.add fn.jit.phase

proc agrees(source: string): bool =
  let compiled = outcome(source, true)
  let interpreted = outcome(source, false)
  result = compiled == interpreted
  if not result:
    checkpoint source
    checkpoint "jit:         " & compiled
    checkpoint "interpreter: " & interpreted

# --- Random programs ---------------------------------------------------------

type
  Kind = enum kInt, kFloat, kBool
  Gen = object
    r: Rand
    vars: seq[tuple[name: string, kind: Kind, settable: bool]]
    helpers: seq[tuple[name: string, params: seq[Kind], ret: Kind]]
    fresh: int

const
  intEdges = ["0", "1", "-1", "2", "7", "4095", "4096", "-4096", "65536",
    "140737488355327", "-140737488355328", "3037000500", "-3037000499",
    "99999999999"]
  floatEdges = ["0.0", "1.0", "-1.5", "0.1", "1e300", "-1e300", "1e-300", "3.25"]

proc expr(g: var Gen, kind: Kind, depth: int): string

proc leaf(g: var Gen, kind: Kind): string =
  var names: seq[string]
  for v in g.vars:
    if v.kind == kind: names.add v.name
  if names.len > 0 and g.r.rand(9) < 7: return g.r.sample(names)
  case kind
  of kInt: g.r.sample(intEdges)
  of kFloat: g.r.sample(floatEdges)
  of kBool: g.r.sample(["true", "false"])

proc expr(g: var Gen, kind: Kind, depth: int): string =
  if depth <= 0: return g.leaf(kind)
  template sub(k: Kind): string = g.expr(k, depth - 1)
  if g.helpers.len > 0 and g.r.rand(7) == 0:
    let helper = g.r.sample(g.helpers)
    if helper.ret == kind:
      result = "(" & helper.name
      for p in helper.params: result.add " " & sub(p)
      return result & ")"
  if g.r.rand(6) == 0:
    return "(if " & sub(kBool) & " " & sub(kind) & " else " & sub(kind) & ")"
  case kind
  of kInt:
    if g.r.rand(4) == 0:
      # A constant divisor, or any at all now and then: zero ends the call.
      "(" & g.r.sample(["/", "//"]) & " " & sub(kInt) & " " &
        (if g.r.rand(9) == 0: sub(kInt)
         else: g.r.sample(["1", "-1", "2", "3", "-7", "10", "4096", "65537"])) & ")"
    else:
      "(" & g.r.sample(["+", "-", "*"]) & " " & sub(kInt) & " " & sub(kInt) & ")"
  of kFloat:
    let mixed = g.r.rand(4)
    if g.r.rand(9) == 0: return "(/ " & sub(kFloat) & " " & sub(kFloat) & ")"
    "(" & g.r.sample(["+", "-", "*"]) & " " &
      (if mixed == 0: sub(kInt) else: sub(kFloat)) & " " &
      (if mixed == 1: sub(kInt) else: sub(kFloat)) & ")"
  of kBool:
    case g.r.rand(5)
    of 0: "(&& " & sub(kBool) & " " & sub(kBool) & ")"
    of 1: "(|| " & sub(kBool) & " " & sub(kBool) & ")"
    of 2: "(! " & sub(kBool) & ")"
    else:
      let left = g.r.sample([kInt, kInt, kFloat])
      let right = g.r.sample([left, left, kInt])
      "(" & g.r.sample(["<", ">", "<=", ">=", "==", "!="]) & " " &
        sub(left) & " " & sub(right) & ")"

proc body(g: var Gen, depth: int, inLoop: bool): string =
  for _ in 0 .. g.r.rand(1 .. 3):
    case g.r.rand(7)
    of 0, 1:
      let kind = g.r.sample([kInt, kInt, kFloat, kBool])
      let name = "v" & $g.fresh
      inc g.fresh
      result.add "(var " & name & " " & g.expr(kind, 2) & ")\n"
      g.vars.add (name, kind, true)
    of 2 .. 4:
      var settable: seq[int]
      for i, v in g.vars:
        if v.settable: settable.add i
      if settable.len > 0:
        let v = g.vars[g.r.sample(settable)]
        # In a loop, repeated squaring would build an Int of a million digits.
        # What is left is still wide enough for a product to pass 64 bits.
        let value = g.expr(v.kind, 3)
        result.add "(set " & v.name & " " &
          (if inLoop and v.kind == kInt:
             "(// " & value & " " & g.r.sample(["1000003", "99999999977"]) & ")"
           else: value) & ")\n"
    of 5:
      if depth > 0:
        let known = g.vars
        result.add "(if " & g.expr(kBool, 2) & "\n" & g.body(depth - 1, inLoop)
        g.vars = known
        if g.r.rand(1) == 0:
          result.add " else\n" & g.body(depth - 1, inLoop)
          g.vars = known
        result.add ")\n"
    of 6:
      if depth > 0:
        let known = g.vars
        let index = "i" & $g.fresh
        inc g.fresh
        g.vars.add (index, kInt, false)
        result.add "(repeat " & index & " in " & $g.r.rand(1 .. 4) & "\n" &
          g.body(depth - 1, true) & ")\n"
        g.vars = known
    else:
      if inLoop and g.r.rand(2) == 0:
        result.add "(if " & g.expr(kBool, 1) & " (" &
          g.r.sample(["break", "continue"]) & "))\n"
      elif g.r.rand(4) == 0:
        result.add "(if " & g.expr(kBool, 1) & " (return RESULT))\n"
  if result.len == 0: result = "nil\n"

proc function(g: var Gen, name: string, wide: bool): string =
  const names: array[Kind, string] = ["Int", "Float", "Bool"]
  g.vars = @[]
  g.fresh = 0
  var params: seq[Kind]
  let typed = g.r.rand(1) == 0
  var header = ""
  for i in 0 ..< g.r.rand(1 .. 4):
    let kind = g.r.sample([kInt, kInt, kFloat, kBool])
    params.add kind
    header.add " p" & $i
    if typed: header.add " : " & names[kind]
    g.vars.add ("p" & $i, kind, true)
  let ret = g.r.sample([kInt, kFloat, kBool])
  var text = ""
  if wide:
    # More live values than either register file holds.
    for i in 0 ..< 24:
      let kind = if i mod 3 == 0: kFloat else: kInt
      text.add "(var w" & $i & " " & g.expr(kind, 1) & ")\n"
      g.vars.add ("w" & $i, kind, true)
  text.add g.body(3, false)
  # `return` may only name what is defined wherever it stands.
  let atReturn = case ret
    of kInt: "17"
    of kFloat: "2.5"
    of kBool: "false"
  text = text.replace("RESULT", atReturn)
  var final = g.expr(ret, 3)
  if wide and ret != kBool:
    for i in 0 ..< 24:
      if (i mod 3 == 0) == (ret == kFloat):
        final = "(- " & final & " w" & $i & ")"
  if ret == kInt: final = "(// " & final & " 99999999977)"
  result = "(fn " & name & " [" & header.strip & "]" &
    (if typed: " : " & names[ret] else: "") & "\n" & text & final & ")\n"
  g.helpers.add (name, params, ret)

proc program(seed: int): string =
  var g = Gen(r: initRand(seed))
  let count = g.r.rand(1 .. 3)
  for i in 0 ..< count: result.add g.function("f" & $i, g.r.rand(5) == 0)
  let target = g.helpers[^1]
  # Enough calls to compile a function that has no loop, over edge values.
  result.add "(let out [])\n(fn go [thunk] (try (thunk) catch Throwable \"failed\"))\n"
  for call in 0 ..< 60:
    result.add "(out .push (go (fn [] (" & target.name
    for kind in target.params:
      result.add " " & (case kind
        of kInt: g.r.sample(intEdges)
        of kFloat: g.r.sample(floatEdges)
        of kBool: g.r.sample(["true", "false"]))
    result.add "))))\n"
  result.add "out"

const programs = [
  # Int past the small range, past 64 bits, and back.
  "(fn f [n] (var r 1) (repeat i in n (set r (* r 3))) r) [(f 10) (f 39) (f 40) (f 90)]",
  "(fn f [n] (var r 140737488355327) (repeat i in n (set r (+ r r))) r) [(f 1) (f 15) (f 16) (f 17) (f 40)]",
  "(fn f [n] (var r -1) (repeat i in n (set r (- r 4611686018427387904))) r) [(f 1) (f 2) (f 3)]",
  # Division: truncation, zero, and its message.
  "(fn f [a b] (var t 0) (repeat i in 1 (set t (+ (/ a b) (// a b)))) t) [(f 7 2) (f -7 2) (f 7 -2) (f -7 -2) (f 5 -1)]",
  "(fn f [a b] (repeat i in 1 nil) (/ a b)) (f 1 0)",
  "(fn f [a b] (repeat i in 1 nil) (/ a b)) (f 1.0 0.0)",
  "(fn f [a b] (repeat i in 1 nil) (// a b)) (f 1 0)",
  # Tail calls run in constant space; other recursion may leave for the heap.
  "(fn f [n acc] (if (== n 0) acc else (f (- n 1) (+ acc n)))) (f 1000000 0)",
  "(fn f [n] (if (== n 0) 0 else (+ 1 (f (- n 1))))) [(f 10) (f 300000) (f 10)]",
  "(fn even [n] (if (== n 0) true else (odd (- n 1)))) (fn odd [n] (if (== n 0) false else (even (- n 1)))) [(even 1000000) (odd 7)]",
  # Kinds: equality across them, truth of numbers and nil, a kind that changes.
  "(fn f [a b] (repeat i in 1 nil) (== a b)) [(f 1 1) (f 1 1.0) (f 1.0 1.0) (f true true) (f nil nil) (f nil false)]",
  "(fn f [a] (repeat i in 1 nil) (if a 1 else 2)) [(f 0) (f 0.0) (f false) (f nil) (f true)]",
  "(fn f [a] (var t 0) (repeat i in 3 (set t (+ t a))) t) [(f 1) (f 2.5) (f 1) (f 100000000000000000000)]",
  "(fn f [n] (var x 1) (repeat i in n (set x 1.5)) x) [(f 0) (f 1)]",
  # Declared types keep their errors.
  "(fn f [n : Int] : Int (var t : Int 0) (repeat i in n (set t (+ t 0.5))) t) (f 2)",
  "(fn f [n : Int] : Int (repeat i in n nil) 1.5) (f 2)",
  "(fn f [n : Int] : Int (repeat i in n nil) n) [(f 2) (try (f 2.0) catch Error \"refused\")]",
  "(fn f [n : Int] : Nil (repeat i in n nil) n) (f 2)",
  # An outer constant and an outer function that are assigned later.
  "(var k 2) (fn f [n] (var t 0) (repeat i in n (set t (+ t k))) t) (let a (f 5)) (set k 3) (let b (f 5)) (set k 2.5) [a b (f 5) (f 5)]",
  "(var g (fn [x] (+ x 1))) (fn f [n] (var t 0) (repeat i in n (set t (g t))) t) (let a (f 5)) (set g (fn [x] (+ x 2))) [a (f 5) (f 5)]",
  # Closures share a prototype but not what they captured.
  "(fn make [k] (fn [n] (var t 0) (repeat i in n (set t (+ t k))) t)) (let a (make 1)) (let b (make 10)) [(a 3) (b 3) (a 3) (b 3) ((make 2.5) 2)]",
  # Loop control.
  "(fn f [n] (var t 0) (repeat i in n (if (== i 3) (continue)) (if (> i 6) (break)) (set t (+ t i))) t) [(f 0) (f 5) (f 100)]",
  "(fn f [n] (var t 0) (repeat i in n (repeat j in n (if (> j i) (break)) (if (== t 50) (return t)) (set t (+ t 1)))) (- 0 t)) [(f 3) (f 40)]",
  # NaN: every ordering is false, so both branches of its negation matter.
  "(fn f [a] (repeat i in 1 nil) (let n (- (* a 1e300) (* a 1e300))) [(< n n)]) (f 1e300)",
  "(fn lt [a b] (repeat i in 1 nil) (if (< (- (* a a) (* a a)) b) 1 else 2)) (fn ge [a b] (repeat i in 1 nil) (if (>= (- (* a a) (* a a)) b) 1 else 2)) (fn ne [a] (repeat i in 1 nil) (!= (- (* a a) (* a a)) 0.0)) [(lt 1e200 1.0) (ge 1e200 1.0) (ne 1e200)]"]

suite "JIT":
  test "known programs give the interpreter's results and errors":
    for source in programs: check agrees(source)

  test "random programs give the interpreter's results":
    let count = when defined(geneJitFuzz): 20000 else: 400
    var compiled, finished, failed = 0
    for seed in 1 .. count:
      let source = program(seed)
      if not agrees(source):
        checkpoint "seed " & $seed
        fail()
        break
      if jitSupported and jpReady in phases(source): inc compiled
      let results = outcome(source, true)
      check not results.startsWith("error")
      failed += results.count("failed")
      finished += 60
    # The comparison means nothing if the programs stay interpreted, or if
    # they mostly fail.
    check failed > 0
    check failed < finished div 4
    when jitSupported:
      check compiled > count div 3

  test "an allocation under pressure spills and keeps every value":
    var source = "(fn f [n x]\n"
    for i in 0 ..< 28: source.add "(var a" & $i & " (+ n " & $i & "))\n"
    for i in 0 ..< 28: source.add "(var b" & $i & " (* x " & $i & ".5))\n"
    source.add "(repeat i in n\n"
    for i in 0 ..< 28: source.add "(set a" & $i & " (+ a" & $((i + 1) mod 28) & " i))\n"
    for i in 0 ..< 28: source.add "(set b" & $i & " (- b" & $((i + 7) mod 28) & " x))\n"
    source.add ")\n(var s 0.0)\n"
    for i in 0 ..< 28: source.add "(set s (+ (* s 1.25) (- a" & $i & " b" & $i & ")))\n"
    source.add "s)\n[(f 1 0.5) (f 9 1.75)]"
    check agrees(source)
    when jitSupported: check phases(source)[0] == jpReady

  when jitSupported:
    test "what is compiled, and what is not":
      const loop = "(repeat i in n nil)"
      check phases("(fn f [n : Int] : Int " & loop & " n) (f 3)") == @[jpReady]
      check phases("(fn f [n] " & loop & " n) (f 3)") == @[jpReady]
      # No loop and no recursion: only once it is hot.
      check phases("(fn f [a] (+ (* a a) 1.5)) (f 3)") == @[jpCold]
      check phases("(fn f [a] (+ (* a a) 1.5)) (repeat i in 100 (f i))") == @[jpReady]
      # Side effects and values with an identity are the interpreter's.
      check phases("(fn f [n] ($println \"\") " & loop & " n) (f 0)") == @[jpNever]
      check phases("(fn f [n] " & loop & " [n]) (f 3)") == @[jpNever]
      check phases("(var k 0) (fn f [n] " & loop & " (set k n)) (f 3)") == @[jpNever]

    test "a function that keeps leaving compiled code is dropped":
      check phases("(fn f [n] (var r 1) (repeat i in n (set r (* r 3))) r) " &
        "(repeat i in 100 (f 90))") == @[jpNever]
      check phases("(fn f [n] (var r 1) (repeat i in n (set r (* r 3))) r) " &
        "(f 90) (repeat i in 100 (f 9))") == @[jpReady]

    test "a function whose arguments change kind is compiled again":
      let chunk = compileSource(
        "(fn f [a] (repeat i in 1 nil) (+ a a)) (f 1) (repeat i in 100 (f 1.5))")
      discard run(chunk, newGlobalScope())
      check chunk.functions[0].jit.phase == jpReady
      check JitCode(chunk.functions[0].jit.code).params == @[jkFloat]

  test "switched off, nothing is compiled":
    let saved = jitEnabled
    jitEnabled = false
    check phases("(fn f [n] (repeat i in n nil) n) (f 3)") == @[jpCold]
    jitEnabled = saved

  test "tail-call diagnostics see every call: compiled code stands aside":
    const source = "(fn f [n] : Int (if (== n 0) 0 else (f (- n 1)))) (f 500)"
    beginTailCallStats()
    check outcome(source, true) == "0"
    check finishTailCallStats().transfers >= 499
    when jitSupported: check phases(source) == @[jpReady]

  test "a budget is honored: compiled code is not entered under one":
    let result = outcome("""
      (fn spin [n] (var i 0) (while (< i n) (set i (- i 0))) i)
      (let run ($runtime/bind_call ^policy {^timeout_ms 50} spin [1]))
      (run)""", true)
    check "timeout" in result.toLowerAscii
