import gene/[types, compiler, vm, printer, gir, jit]
import std/[os, random, strutils, unittest]

template withHotWork(work: int, body: untyped) =
  ## Compile after `work` calls and iterations. A low number moves the point
  ## where a running loop is taken over to its first iterations.
  let savedWork = jitHotWork
  jitHotWork = int32(work)
  try: body
  finally: jitHotWork = savedWork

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

proc phasesAt(work: int, source: string): seq[JitPhase] =
  withHotWork(work): result = phases(source)

proc agrees(source: string): bool =
  let interpreted = outcome(source, false)
  result = true
  for work in [1, 2, 3, 7, 40]:
    var compiled: string
    withHotWork(work): compiled = outcome(source, true)
    if compiled != interpreted:
      checkpoint source
      checkpoint "jit after " & $work & ": " & compiled
      checkpoint "interpreter:  " & interpreted
      return false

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
        let turns = g.r.rand(1 .. 4)
        let step = g.r.sample([1, 1, 2, -1, -3])
        let first = g.r.rand(-3 .. 3)
        result.add (case g.r.rand(2)
          of 0: "(repeat " & index & " in " & $turns & "\n"
          of 1: "(for " & index & " in ($range " & $first & " " &
            $(first + turns) & ")\n"
          else: "(for " & index & " in ($range " & $first & " " &
            $(first + turns * step) & " " & $step & ")\n") &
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

const loopPrograms = [
  # An effect before the loop happens once, whether the loop is taken over or
  # then leaves compiled code again.
  "(let log []) (fn f [n] (log .push n) (var r 1) (repeat i in n (set r (* r 3))) r) [(f 20) (f 60) (f 20) (f 90) log]",
  "(let log []) (fn f [n] (var t 0) (repeat i in n (set t (+ t i))) (log .push t) t) [(f 50) (f 60) log]",
  # A loop with an effect, then one without, and the reverse.
  "(fn f [n] (let xs []) (repeat i in n (xs .push i)) (var t 0) (repeat i in n (set t (+ t i))) t) [(f 50) (f 60)]",
  "(fn f [n] (var t 0) (repeat i in n (set t (+ t i))) (let xs []) (repeat i in n (xs .push t)) ($size xs)) [(f 50) (f 60)]",
  # A closure made before the loop reads its locals live.
  "(fn f [n] (var t 0) (let read (fn [] t)) (repeat i in n (set t (+ t i))) [t (read)]) [(f 50) (f 60)]",
  "(let kept []) (fn f [n] (var t 0) (kept .push (fn [] t)) (repeat i in n (set t (+ t i))) t) [(f 50) (f 60) ((kept .get 0)) ((kept .get 1))]",
  # Taken over inside the inner of two loops, and between them.
  "(fn f [n] (var t 0) (repeat i in n (set t (+ t 1)) (repeat j in 3 (set t (+ (* t 2) j)) (set t (// t 1000003))) (set t (- t i))) t) [(f 5) (f 50)]",
  "(fn f [n] (var t 0) (repeat i in n (repeat j in i (if (== j 5) (break)) (if (== (// j 2) 0) (continue)) (set t (+ t j))) (if (> t 100) (return (- 0 t)))) t) [(f 4) (f 50)]",
  # A local that is not a scalar, unread by the loop; one read after it.
  "(fn f [n s] (var t 0) (repeat i in n (set t (+ t i))) t) [(f 50 \"a\") (f 50 [1])]",
  "(fn f [n s] (var t 0) (repeat i in n (set t (+ t i))) (if (> t 0) s else t)) [(f 50 \"a\") (f 0 [1])]",
  # Declared types bind across the takeover.
  "(fn f [n] : Int (var t : Int 0) (repeat i in n (set t (+ t (if (< i 30) 1 else 0.5)))) t) (f 50)",
  "(fn f [n : Int] : Float (var t : Float 0.0) (repeat i in n (set t (+ t i))) t) [(f 50) (f 5)]",
  "(fn f [n : Int] : Nil (var t 0) (repeat i in n (set t (+ t i))) t) (f 50)",
  # An error in the loop keeps its message; one before it is not repeated.
  "(let log []) (fn f [n] (log .push 1) (var t 0) (repeat i in n (set t (+ t (/ 100 (- 20 i))))) t) [(try (f 50) catch Throwable \"failed\") log]",
  # A loop in a block with a scope of its own.
  "(fn f [n] (if (> n 1) (var t 0) (repeat i in n (set t (+ t i))) t else 0)) [(f 50) (f 1)]",
  # The loop sits in a call: operands of the caller stay where they are.
  "(fn f [n] (var t 0) (repeat i in n (set t (+ t i))) t) (fn g [n] (+ (* 2 (f n)) (- (f n) (f 3)))) [(g 50) (g 60)]",
  "(fn f [n] (var t 0) (repeat i in n (set t (+ t i))) t) (let xs []) (repeat i in 60 (xs .push (f i))) xs",
  # Ranges: bounds, steps, both directions, and what is out of the JIT's reach.
  "(fn f [a b] (var t 0) (for i in ($range a b) (set t (+ (* t 3) i)) (set t (// t 1000003))) t) [(f 0 50) (f 5 5) (f 9 3) (f -4 4)]",
  "(fn f [n] (var t 0) (for i in ($range n 0 -3) (set t (+ t i))) (for i in ($range 0 n 7) (set t (- t (* i 2)))) t) [(f 50) (f 100) (f 0)]",
  "(fn f [n] (var t 0) (for i in ($range 0 n ^^include_end) (set t (+ t i))) t) [(f 50) (f 60)]",
  "(fn f [n] (var t 0) (for i in ($range 0 n ^!include_start) (set t (+ t i))) t) [(f 50) (f 60)]",
  "(fn f [n s] (var t 0) (for i in ($range 0 n s) (set t (+ t i))) t) [(f 50 1) (f 60 3) (f 50 -1) (try (f 5 0) catch Throwable \"failed\")]",
  "(fn f [n c] (var t 0) (for i in ($range 0 n (if c 1 else 2)) (set t (+ t i))) t) [(f 50 true) (f 50 false) (f 50 true)]",
  "(fn f [a] (var t 0) (for i in ($range a 9223372036854775807) (set t (+ t 1))) t) [(f 9223372036854775800) (f 9223372036854775806)]",
  "(fn f [n] (var t 0) (for i in ($range 0 n 4611686018427387000) (set t (+ t 1))) t) [(f 50) (f 9223372036854775807)]",
  "(fn f [n] (var t 0) (for i in ($range 0 n) (set t (+ t i))) t) [(f 50) (try (f 2.5) catch Throwable \"failed\") (f 50)]",
  "(fn f [n] (var t 0) (for i in ($range 0 n) (if (== i 3) (continue)) (var k (* i 2)) (if (> k 60) (break)) (set t (+ t k))) t) [(f 5) (f 90)]",
  "(fn f [n] (var t 0) (for i in ($range 0 n) (for j in ($range i 0 -2) (repeat k in 2 (set t (+ t (* i j)))) (if (> j 20) (break)) (if (== j 7) (continue)) (set t (- t k9))) ) t) (var k9 1) [(f 5) (f 40)]",
  "(fn f [n] (var t 0) (for i in ($range 0 n) (var j 0) (while (< j i) (set j (+ j 1)) (if (== j 30) (return t)) (set t (+ t j)))) (- 0 t)) [(f 9) (f 50)]",
  "(fn f [n] (var t 0) (for i in ($range 0 n) (set i (+ i 5)) (set t (+ t i))) t) [(f 9) (f 50)]",
  "(fn f [xs n] (var t 0) (for x in xs (for i in ($range 0 n) (set t (+ t (* x i))))) t) [(f [1 2 3] 40) (f [1.5] 40)]",
  "(fn f [n] (var t 0) (let r ($range 0 n)) (for i in r (set t (+ t i))) t) [(f 40) (f 50)]",
  # Self calls count as work.
  "(fn f [n] (if (< n 2) n else (+ (f (- n 1)) (f (- n 2))))) [(f 15) (f 20)]",
  "(fn f [n] (if (== n 0) 1 else (* n (f (- n 1))))) [(f 15) (f 30)]"]

suite "JIT":
  test "known programs give the interpreter's results and errors":
    for source in programs: check agrees(source)

  test "taking over a running loop changes nothing":
    for source in loopPrograms: check agrees(source)

  test "random programs give the interpreter's results":
    let count = when defined(geneJitFuzz): 20000 else: 400
    var compiled, finished, failed = 0
    for seed in 1 .. count:
      let source = program(seed)
      if not agrees(source):
        checkpoint "seed " & $seed
        fail()
        break
      if jitSupported and jpReady in phasesAt(1, source): inc compiled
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
    when jitSupported: check phasesAt(1, source)[0] == jpReady

  when jitSupported:
    test "what is compiled, and what is not":
      const loop = "(repeat i in n nil)"
      check phasesAt(1, "(fn f [n : Int] : Int " & loop & " n) (f 3)") == @[jpReady]
      check phasesAt(1, "(fn f [n] " & loop & " n) (f 3)") == @[jpReady]
      check phasesAt(1, "(fn f [a] (+ (* a a) 1.5)) (f 3)") == @[jpReady]
      # Side effects and values with an identity are the interpreter's.
      check phasesAt(1, "(fn f [n] ($println \"\") " & loop & " n) (f 0)") == @[jpNever]
      check phasesAt(1, "(fn f [n] " & loop & " [n]) (f 3)") == @[jpNever]
      check phasesAt(1, "(var k 0) (fn f [n] " & loop & " (set k n)) (f 3)") == @[jpNever]

    test "a function called a few times is not compiled":
      const add = "(fn f [a] (+ (* a a) 1.5)) (repeat i in "
      check phases(add & "3 (f i))") == @[jpCold]
      check phases(add & "400 (f i))") == @[jpCold]
      check phases(add & "600 (f i))") == @[jpReady]
      # Entering compiled code costs more than a body this small.
      check phases("(fn f [a] a) (repeat i in 600 (f i))") == @[jpNever]
      const small = "(fn f [n] (var t 0) (repeat i in n (set t (+ t i))) t) "
      check phases(small & "(f 10) (f 10)") == @[jpCold]
      # Iterations add up over calls.
      check phases(small & "(repeat i in 80 (f 10))") == @[jpReady]
      check phases("(fn f [n] (if (< n 2) n else (+ (f (- n 1)) (f (- n 2))))) (f 5)") ==
        @[jpCold]
      check phases("(fn f [n] (if (< n 2) n else (+ (f (- n 1)) (f (- n 2))))) (f 20)") ==
        @[jpReady]

    test "a long loop is taken over in its first call":
      proc loopTaken(source: string): bool =
        let chunk = compileSource(source)
        discard run(chunk, newGlobalScope())
        chunk.functions[0].jit.loopCode != nil
      const sum = "(var t 0) (repeat i in n (set t (+ t i))) t)"
      check loopTaken("(fn f [n] " & sum & " (f 1000)")
      check not loopTaken("(fn f [n] " & sum & " (f 100)")
      check loopTaken("(let log []) (fn f [n] (log .push n) " & sum & " (f 1000)")
      # The interpreter's own loop, which `fastLoop` does not run.
      check loopTaken("(fn f [n] (var t 0) (repeat i in n (if (== i 5) (continue)) " &
        "(set t (+ t i))) t) (f 1000)")
      # Ranges, one inside the other.
      check loopTaken("(fn f [n] (var t 0) (for i in ($range 0 n) " &
        "(for j in ($range 0 3) (set t (+ t j)))) t) (f 1000)")
      check phasesAt(1, "(fn f [n] (var t 0) (for i in ($range 0 n) " &
        "(set t (+ t i))) t) (f 9)") == @[jpReady]
      # A closure over the locals keeps the loop interpreted.
      check not loopTaken("(fn f [n] (var t 0) (let g (fn [] t)) (repeat i in n " &
        "(set t (+ t i))) (g)) (f 1000)")

    test "a function that keeps leaving compiled code is dropped":
      const power = "(fn f [n] (var r 1) (repeat i in n (set r (* r 3))) r) "
      check phasesAt(1, power & "(repeat i in 100 (f 90))") == @[jpNever]
      check phasesAt(1, power & "(f 90) (repeat i in 100 (f 9))") == @[jpReady]

    test "a function whose arguments change kind is compiled again":
      let chunk = compileSource(
        "(fn f [a] (+ a a)) (f 1) (repeat i in 100 (f 1.5))")
      withHotWork(1): discard run(chunk, newGlobalScope())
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
