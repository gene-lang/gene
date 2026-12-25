import gene/[types, compiler, gir, gir_codec, vm, printer]
import std/unittest

# Answers for call shapes that a change to how functions are entered must keep:
# recursion, nested calls of zero to three arguments, typed parameters, errors
# raised in a callee, a fexpr that reads its non-leaf caller's locals through
# caller_env (the case a scope-register change breaks first), tail calls, names resolved through module bindings,
# rebinding, closures in the caller. Each expected value is what main prints;
# the cases are not about speed. Written ahead of the non-leaf scopeless call
# work (tmp/performance-claude.md item 6), which runs bodies with their defining
# scope as the scope register and so must leave every one of these unchanged.

const cases = [
    ("recursion", "(fn fib [n] (if (< n 2) n else (+ (fib (- n 1)) (fib (- n 2))))) (fib 15)",
     "610"),
    ("gcd", "(fn gcd [a b] (if (== b 0) a else (gcd b (// a b)))) [(gcd 48 18) (gcd 17 5) (gcd 0 9)]",
     "[6 1 9]"),
    ("mutual", "(fn ev [n] (if (== n 0) true else (od (- n 1)))) (fn od [n] (if (== n 0) false else (ev (- n 1)))) [(ev 10) (od 7) (ev 7)]",
     "[true true false]"),
    ("nested_args", "(fn a0 [] 1) (fn a1 [x] (+ x 1)) (fn a2 [x y] (+ x y)) (fn a3 [x y z] (+ x (+ y z))) (fn top [n] (+ (a3 n (a2 n (a1 n)) (a0)) (a1 (a0)))) [(top 3) (top 10)]",
     "[13 34]"),
    ("typed", "(fn t1 [x : Int] : Int (+ x 1)) (fn t2 [a : Int b : Int] : Int (+ (t1 a) b)) (fn top [n : Int] : Int (t2 (t1 n) (t1 (t1 n)))) [(top 2) (top -5)]",
     "[8 -6]"),
    ("typed_mismatch", "(fn t1 [x : Int] : Int (+ x 1)) (fn top [n] (t1 (+ n 0.5))) (try (top 1) catch TypeFault \"type fault\")",
     "\"type fault\""),
    ("module_names", "(var base 100) (fn plus [x] (+ x base)) (fn top [n] (plus (plus n))) [(top 1) (do (set base 5) (top 1))]",
     "[201 11]"),
    ("closure_in_caller", "(fn add [x] (+ x 1)) (fn top [n] (let f (fn [y] (add y))) (f (add n))) (top 4)",
     "6"),
    ("callee_error", "(fn boom [x] (fail (Error ^_msg \"boom\"))) (fn mid [x] (+ 1 (boom x))) (fn top [x] (mid x)) (try (top 1) catch Error $err/.message)",
     "\"boom\""),
    ("tail_call", "(fn count [n acc] (if (== n 0) acc else (count (- n 1) (+ acc 1)))) (count 5000 0)",
     "5000"),
    ("shadowing", "(fn f [x] (+ x 1)) (fn g [f] (+ f 10)) (fn top [x] (g (f x))) (top 1)",
     "12"),
    ("returns_value_kinds", "(fn s [x] \"s\") (fn l [x] [x x]) (fn m [x] {^k x}) (fn top [n] [(s n) (l n) (m n)]) (top 3)",
     "[\"s\" [3 3] {^k 3}]"),
    ("fexpr_reads_caller_local",
     "(fn run_it! [form] (eval form ^in caller_env)) (fn top [n] (let k (+ n 1)) (run_it! (+ k 10))) [(top 1) (top 5)]",
     "[12 16]"),
    ("fexpr_through_a_second_call",
     "(fn run_it! [form] (eval form ^in caller_env)) (fn viaCallee [n] (let m (* n 2)) (run_it! m)) (viaCallee 4)",
     "8"),
    ("rebinding", "(fn a [x] (+ x 1)) (fn b [x] (+ x 100)) (var cur a) (fn top [n] (cur n)) [(top 1) (do (set cur b) (top 1))]",
     "[2 101]"),
    ("closure_reads_two_scopes",
     "(fn add [x] (+ x 1)) (fn make [k] (fn [y] (+ (add y) k))) (let g (make 10)) [(g 1) (g 2)]",
     "[12 13]"),
    ("locals_between_calls",
     "(fn g1 [x] (+ x 1)) (fn f3 [a b c] (let t (+ a b)) (let u (g1 t)) (let w (g1 u)) (+ w c)) [(f3 1 2 3) (f3 10 20 30)]",
     "[8 62]"),
    ("deep_non_tail_mutual",
     "(fn a [n] (if (== n 0) 0 else (+ 1 (b (- n 1))))) (fn b [n] (if (== n 0) 0 else (+ 1 (a (- n 1))))) (a 5000)",
     "5000"),
    ("rebinding_between_calls",
     "(fn a [x] (+ x 1)) (fn b [x] (+ x 100)) (var cur a) (fn top [n] (+ (cur n) (cur n))) [(top 1) (do (set cur b) (top 1))]",
     "[4 202]"),
    ("calls_in_branches",
     "(fn lo [x] (- x 1)) (fn hi [x] (+ x 1)) (fn pick [n] (if (< n 0) (+ (lo n) 0) else (+ (hi n) 0))) [(pick -3) (pick 3)]",
     "[-4 4]"),
    ("argument_kinds",
     "(fn id [x] x) (fn top [x] (+ 0 (id x))) [(top 1) (try (top \"a\") catch Fault \"fault\") (top 2.5)]",
     "[1 \"fault\" 2.5]"),
    ("native_method_in_body",
     "(fn top [xs] (+ (xs .size) 1)) (top [1 2 3])",
     "4"),
    ("typed_calls_in_body",
     "(fn t1 [x : Int] : Int (+ x 1)) (fn top [n : Int] : Int (+ (t1 n) 1)) [(top 2) (try (top 2.5) catch TypeFault \"tf\")]",
     "[4 \"tf\"]"),
    ("zero_arg_calls_in_body",
     "(fn z [] 7) (fn top [] (+ (z) 1)) (fn top2 [] (let a (z)) (+ a a)) [(top) (top2)]",
     "[8 14]"),
    ("tail_mutual_deep",
     "(fn ev [n] (if (== n 0) true else (od (- n 1)))) (fn od [n] (if (== n 0) false else (ev (- n 1)))) [(ev 300000) (od 100001) (ev 100001)]",
     "[true true false]"),
    ("tail_to_leaf_and_classic",
     "(fn leaf [x] (+ x 1)) (fn cl [x] (let y (+ x 1)) (if (< y 0) (cl y) else y)) (fn t1 [n] (leaf n)) (fn t2 [n] (cl n)) [(t1 1) (t2 1)]",
     "[2 2]"),
    ("tail_two_step",
     "(fn count [n acc] (if (== n 0) acc else (step n acc))) (fn step [n acc] (count (- n 1) (+ acc 1))) (count 300000 0)",
     "300000"),
    ("tail_with_cells",
     "(fn sum [n acc] (let a (+ acc n)) (let b (- n 1)) (if (== n 0) acc else (sum2 b a))) (fn sum2 [n acc] (let c (+ acc 0)) (sum n c)) (sum 100000 0)",
     "5000050000"),
    ("tail_with_map_argument",
     "(fn a [box] (if (== box/n 0) 0 else (b {^n (- box/n 1)}))) (fn b [box] (a box)) (a {^n 10000})",
     "0"),
    ("tail_with_list_argument",
     "(fn hold [xs n] (if (== n 0) (xs .size) else (hold2 xs (- n 1)))) (fn hold2 [xs n] (hold xs n)) (hold [1 2 3] 100000)",
     "3"),
    ("callee_error_unwinds_frame",
     "(fn boom [x] (fail (Error ^_msg \"boom\"))) (fn mid [x] (let y (+ x 1)) (+ y (boom x))) (fn top [x] (try (mid x) catch Error $err/.message)) [(top 1) (top 2)]",
     "[\"boom\" \"boom\"]"),
]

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

proc protos(chunk: Chunk): seq[FunctionProto] =
  let found = new seq[FunctionProto]
  visitChunkTree(chunk, proc(body: Chunk) =
    for fn in body.functions: found[].add fn)
  found[]

proc protoNamed(chunk: Chunk, name: string): FunctionProto =
  for proto in chunk.protos:
    if proto.name == name: return proto
  nil

suite "call shapes":
  for (name, source, expected) in cases:
    test name:
      check run(compileSource(source), newGlobalScope()).print() == expected

suite "call shapes: scopeless frames agree with classic frames":
  # Each program runs as compiled, then with every scopeless body removed so
  # that every call takes the classic convention: the answers must match.
  for (name, source, expected) in cases:
    test name:
      let scopeless = compileSource(source)
      let classic = cloneCompiledChunk(scopeless)
      for proto in classic.protos:
        proto.scopelessChunk = nil
        proto.scopelessInDefining = false
        proto.scopelessChecked = false
      check run(scopeless, newGlobalScope()).print() == expected
      check run(classic, newGlobalScope()).print() == expected

suite "call shapes: which bodies run on their defining scope":
  const admitted = [
    # (source, function, runs on its defining scope)
    ("(fn f [x] (+ x 1)) (fn top [n] (+ (f n) 1))", "top", true),
    ("(fn f [x] (+ x 1)) (fn top [n] (+ (f n) 1))", "f", false),
    ("(var k 5) (fn top [n] (+ n k))", "top", true),
    ("(fn z [] 1) (fn top [] (+ (z) 1))", "top", true),
    ("(fn f [x] (+ x 1)) (fn top [n] (let a (f n)) (+ a a))", "top", true),
    # A call in tail position replaces the frame, as it does in a classic one.
    ("(fn f [x] (+ x 1)) (fn top [n] (f n))", "top", true),
    # Typed, so classic calls cost more: calls of any value, and by name.
    ("(fn top [f x : Int] (+ (f x) 1))", "top", true),
    ("(fn f [x y] (+ x y)) (fn top [n : Int] (f n 1))", "top", true),
    ("(fn top [n : Int] : Int (+ (later n) 1)) (fn later [x] x)", "top", true),
  ]
  const refused = [
    # Self-recursion is its own op, which keeps its activation scope.
    ("(fn fib [n] (if (< n 2) n else (+ (fib (- n 1)) (fib (- n 2)))))", "fib"),
    # A function literal may capture the activation's locals.
    ("(fn add [x] (+ x 1)) (fn top [n] (let f (fn [y] (add y))) (f n))", "top"),
    # eval and caller_env read the activation's locals by name.
    ("(fn top [n] (let k (+ n 1)) (eval (quote k) ^in (env)))", "top"),
    ("(fn run_it! [form] (eval form ^in caller_env)) (fn top [n] (let k (+ n 1)) (+ 1 (run_it! (+ k 10))))", "top"),
    # A fexpr binds caller_env itself.
    ("(fn run_it! [form] (eval form ^in caller_env))", "run_it!"),
    # The callee is a local of the activation: a cell, not a slot of the scope.
    ("(fn top [f x] (+ (f x) 1))", "top"),
  ]
  for (source, name, onDefining) in admitted:
    test "admits " & name & " in " & source:
      let proto = compileSource(source).protoNamed(name)
      check proto != nil
      check proto.scopelessChunk != nil
      check proto.scopelessInDefining == onDefining
  for (source, name) in refused:
    test "keeps " & name & " on the classic convention in " & source:
      let proto = compileSource(source).protoNamed(name)
      check proto != nil
      check proto.scopelessChunk == nil
