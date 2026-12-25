import gene/[compiler, types, vm, printer]
import std/[os, strutils, tempfiles, unittest]

template ck(src, expected: string) =
  check run(compileSource(src), newGlobalScope()).print() == expected

template runStr(src: string): Value =
  run(compileSource(src), newGlobalScope())

suite "match — scalars and selection":
  test "first matching clause wins":
    ck "(match 2 when 1 \"one\" when 2 \"two\" else \"other\")", "\"two\""
  test "else runs when nothing matches":
    ck "(match 5 when 1 \"one\" else \"other\")", "\"other\""
  test "non-exhaustive match needs an explicit opt-out":
    expect GeneError: discard compileSource("(match 9 when 1 \"one\")")
    expect MatchFault:
      discard runStr("(match 9 ^!exhaustive when 1 \"one\")")
    ck "(match 1 ^!exhaustive when 1 \"one\")", "\"one\""
    ck "(match ^!exhaustive 1 when 1 \"one\")", "\"one\""
    expect GeneError:
      discard compileSource("(match 1 ^exhaustive 1 else 1)")
    expect GeneError:
      discard compileSource("(match 1 ^^unknown else 1)")
    expect GeneError:
      discard compileSource("(match 1 else 1 when 2 2)")
  test "bare name binds the whole value":
    ck "(match 7 when x (* x x))", "49"
  test "when _ is rejected in favor of else":
    for src in [
      "(match 42 when _ \"yes\")",
      "(match 2 when 1 \"one\" when _ \"other\")",
      "(macro emit_match [pat] `(match 42 when %pat \"yes\")) (emit_match _)"
    ]:
      try:
        discard compileSource(src)
        fail()
      except GeneError as e:
        check "when _" in e.msg
        check "(match x ... else ...)" in e.msg
    ck "(match 42 else \"yes\")", "\"yes\""
    ck "(match [1 2] when [1 _] \"yes\" else \"no\")", "\"yes\""
  test "%name compares to a lexical value":
    ck "(var k 3) (match 3 when %k \"hit\" else \"miss\")", "\"hit\""
    ck "(var k 3) (match 4 when %k \"hit\" else \"miss\")", "\"miss\""

suite "match — structural patterns":
  test "list pattern binds positionally":
    ck "(match [1 2 3] ^!exhaustive when [a b c] (+ a b c))", "6"
  test "list arity must match without a rest":
    ck "(match [1 2] when [a b c] \"3\" else \"no\")", "\"no\""
  test "rest pattern captures the tail":
    ck "(match [1 2 3 4] ^!exhaustive when [head rest...] rest)", "[2 3 4]"
    ck "(match [1 2 3 4] ^!exhaustive when [head rest...] head)", "1"
  test "map pattern is open and binds fields":
    ck "(match {^type \"circle\" ^r 5} ^!exhaustive when {^type \"circle\" ^r r} r)", "5"
  test "map pattern fails on a missing key":
    ck "(match {^a 1} when {^b b} \"yes\" else \"no\")", "\"no\""
  test "ordinary node patterns ignore meta":
    ck "(match (quote (x @line 7 ^a 1)) ^!exhaustive when (x ^a a) a)", "1"
  test "meta patterns match explicit node meta":
    ck "(match (quote (x @line 7 ^name \"Ada\")) ^!exhaustive " &
       "when (@ {^line l} (x ^name n)) [l n])",
       "[7 \"Ada\"]"
    ck "(match (quote (x @line 7)) " &
       "when (@ {^line 8} x) \"bad\" else \"ok\")",
       "\"ok\""
  test "meta patterns treat scalars as empty meta":
    ck "(match 42 ^!exhaustive when (@ {} n) n)", "42"
  test "meta patterns require meta and value patterns":
    expect GeneError: discard runStr("(match 1 when (@ {}) 1)")

suite "match — typed patterns":
  test "typed patterns bind only matching values":
    ck "(match \"hi\" when (s : Str) s else \"no\")", "\"hi\""
    ck "(match 1 when (s : Str) s else \"no\")", "\"no\""
    ck "(match \"hi\" when (_ : Str) \"str\" else \"no\")", "\"str\""
  test "typed patterns adapt streams lazily":
    ck "(try (match ($to_stream [\"bad\"]) ^!exhaustive " &
       "       when (s : (Stream Int Never)) (s .next)) " &
       "catch TypeFault $err/where)",
       "\"Stream/next item\""
  test "catch clauses match error types":
    ck "(try (fn f [x : Int] x) (f \"bad\") " &
       "catch TypeFault $err/where)",
       "\"parameter 'x'\""
  test "typed patterns require exactly one type":
    expect GeneError: discard runStr("(match 1 when (x :) x)")

suite "match — combinators":
  test "alternation matches any branch":
    ck "(match 3 when (| 1 2 3) \"small\" else \"big\")", "\"small\""
    ck "(match 9 when (| 1 2 3) \"small\" else \"big\")", "\"big\""
  test "alternation branches must bind the same names":
    ck "(match [2 7] ^!exhaustive when (| [1 a] [2 a]) a)", "7"
    expect GeneError: discard runStr("(match [1] when (| [a] [b]) a)")
    expect GeneError: discard runStr("(match [1] when (| [a] [_]) a)")
  test "conjunction requires all and binds":
    ck "(match 5 ^!exhaustive when (& x (| 4 5 6)) x)", "5"
  test "negation matches the complement":
    ck "(match 7 when (not 0) \"nonzero\" else \"zero\")", "\"nonzero\""
  test "negation must not bind names":
    expect GeneError: discard runStr("(match 1 when (not x) \"no\" else \"ok\")")
    expect GeneError: discard runStr("(match 1 when (| _ (not x)) \"no\")")

suite "match — branch scope":
  test "pattern bindings are local to the selected branch":
    expect GeneError: discard runStr("(match [1 2] when [a b] (+ a b)) a")
  test "branch body declarations are local":
    expect GeneError:
      discard runStr("(match 1 when x (var y x) y) y")
  test "branch bodies can update outer bindings":
    ck "(var total 0) (match [1 2] ^!exhaustive when [a b] (set total (+ a b))) total", "3"

suite "match — enum exhaustiveness":
  test "unit and backed enums are exhaustive when all variants are covered":
    ck "(enum Color red green blue) " &
       "(fn label [c] (match c when Color/red \"r\" when Color/green \"g\" when Color/blue \"b\")) " &
       "[(label Color/red) (label Color/green) (label Color/blue)]",
       "[\"r\" \"g\" \"b\"]"
    ck "(enum Filter ^backing Str (all \"all\") (active \"active\") (done \"done\")) " &
       "(fn label [f : Filter] (match f when Filter/all 0 when Filter/active 1 when Filter/done 2)) " &
       "[(label Filter/all) (label Filter/active) (label Filter/done)]",
       "[0 1 2]"

  test "payload enums and parenthesized unit variants are exhaustive with irrefutable binders":
    ck "(enum Shape (circle Int) (rect Int Int) point) " &
       "(fn area [s : Shape] " &
       "  (match s " &
       "    when (Shape/circle r) (* 3 r r) " &
       "    when (Shape/rect w h) (* w h) " &
       "    when (Shape/point) 0)) " &
       "[(area (Shape/circle 2)) (area (Shape/rect 3 4)) (area Shape/point)]",
       "[12 12 0]"
    ck "(enum Opt [T] (some T) none) " &
       "(fn unwrap_or_zero [o] " &
       "  (match o " &
       "    when (Opt/some 0) 100 " &
       "    when (Opt/some v) v " &
       "    when Opt/none 0)) " &
       "[(unwrap_or_zero (Opt/some 0)) (unwrap_or_zero (Opt/some 7)) (unwrap_or_zero Opt/none)]",
       "[100 7 0]"

  test "combinators, nullable enums, local enums, forward refs, and namespaces work":
    ck "(enum Color red green blue) " &
       "(fn warm [c] (match c when (| Color/red Color/green) true when Color/blue false)) " &
       "[(warm Color/red) (warm Color/blue)]",
       "[true false]"
    ck "(enum Status ok (err Str)) " &
       "(fn show [s] (match s when (& whole Status/ok) whole when (& _ (Status/err m)) m)) " &
       "[(show Status/ok) (show (Status/err \"boom\"))]",
       "[Status/ok \"boom\"]"
    ck "(enum Color red green blue) " &
       "(fn opt_label [c] (match c when Color/red \"r\" when Color/green \"g\" when Color/blue \"b\" when nil \"none\")) " &
       "[(opt_label Color/green) (opt_label nil)]",
       "[\"g\" \"none\"]"
    ck "(fn f [c] (match c when Color/red 1 when Color/blue 2)) " &
       "(enum Color red blue) " &
       "[(f Color/red) (f Color/blue)]",
       "[1 2]"
    ck "(fn local_enum [] " &
       "  (enum Bit zero one) " &
       "  (match Bit/one when Bit/zero 0 when Bit/one 1)) " &
       "(local_enum)",
       "1"
    ck "(ns palette (enum Color red blue)) " &
       "(match palette/Color/blue when palette/Color/red 1 when palette/Color/blue 2)",
       "2"

  test "built-in enums are exhaustive without ^!exhaustive":
    ck "(let ch ($channel ^capacity 1)) " &
       "(ch .send 9) " &
       "(fn pull [] (match (ch .try_recv) when (TryRecv/value v) v when TryRecv/empty -1)) " &
       "[(pull) (pull)]",
       "[9 -1]"
    ck "(let s ($to_stream [4])) " &
       "(fn step [] (match (s .try_next) when (TryNext/value v) v when TryNext/exhausted 0 when (TryNext/error _) -1)) " &
       "[(step) (step)]",
       "[4 0]"
    ck "(fn describe_outcome [o] " &
       "  (match o " &
       "    when (TaskOutcome/ok v) v " &
       "    when (TaskOutcome/error _) \"err\" " &
       "    when (TaskOutcome/fault _) \"fault\" " &
       "    when (TaskOutcome/cancelled) \"cancelled\")) " &
       "(describe_outcome TaskOutcome/cancelled)",
       "\"cancelled\""

  test "imported enums are exhaustive across modules":
    let root = createTempDir("gene-match-enum-import-", "")
    defer: removeDir(root)
    writeFile(root / "colors.gene", """
      (mod colors)
      (enum Color red green blue)
    """)
    writeFile(root / "main.gene", """
      (mod main)
      (import Color ^from "./colors.gene")
      (import Color:Hue ^from "./colors.gene")
      (import *:c ^from "./colors.gene")
      (let a (match Color/red when Color/red 1 when Color/green 2 when Color/blue 3))
      (let b (match Hue/green when Hue/red 1 when Hue/green 2 when Hue/blue 3))
      (let d (match c/Color/blue when c/Color/red 1 when c/Color/green 2 when c/Color/blue 3))
      (let out [a b d])
    """)
    let app = newApplication(root)
    let module = app.loadFileModule(root / "main.gene")
    check module.moduleRootNamespace.nsScope.lookup("out").print() == "[1 2 3]"

  test "incomplete, refutable, wrong-arity, shadowed, and mixed enum matches fail to compile":
    try:
      discard compileSource(
        "(enum Color red green blue) " &
        "(match Color/red when Color/red 1 when Color/green 2)")
      fail()
    except GeneError as e:
      check "match is not exhaustive" in e.msg
      check "Color/blue" in e.msg
    try:
      discard compileSource(
        "(enum Opt (some Int) none) " &
        "(match Opt/none when (Opt/some 0) 1 when Opt/none 2)")
      fail()
    except GeneError as e:
      check "match is not exhaustive" in e.msg
      check "Opt/some" in e.msg
    expect GeneError:
      discard compileSource(
        "(enum Opt (some Int) none) " &
        "(match Opt/none when Opt/some 1 when Opt/none 2)")
    expect GeneError:
      discard compileSource(
        "(enum Shape (rect Int Int) point) " &
        "(match Shape/point when (Shape/rect w) w when Shape/point 0)")
    expect GeneError:
      discard compileSource(
        "(enum Color red blue) " &
        "(fn bad [Color x] (match x when Color/red 1 when Color/blue 2))")
    expect GeneError:
      discard compileSource(
        "(enum Color red blue) " &
        "(match Color/red when Color/red 1 when Color/blue 2 when 99 3)")
    expect MatchFault:
      discard runStr(
        "(enum Color red blue) " &
        "(fn f [x] (match x when Color/red 1 when Color/blue 2)) " &
        "(f 42)")

suite "destructuring — var":
  test "list destructuring":
    ck "(var [x y] [10 20]) (+ x y)", "30"
  test "nested list destructuring":
    ck "(var [a [b c]] [1 [2 3]]) (+ a b c)", "6"
  test "rest in var":
    ck "(var [first rest...] [1 2 3 4]) rest", "[2 3 4]"
  test "map destructuring":
    ck "(var {^name n ^age a} {^name \"Ada\" ^age 36}) (+ a 0)", "36"
  test "destructuring failure raises MatchFault":
    expect MatchFault: discard runStr("(var [a b c] [1 2])")

suite "loops — while":
  test "while accumulates until the condition is false":
    ck "(var i 0) (var s 0) (while (< i 5) (set s (+ s i)) (set i (+ i 1))) s", "10"
  test "while with a false condition runs zero times":
    ck "(var s 99) (while false (set s 0)) s", "99"
  test "while evaluates to nil":
    ck "(while false 1)", "nil"
  test "while supports break and continue":
    ck "(var i 0) (var s 0) " &
       "(while true " &
       "  (set i (+ i 1)) " &
       "  (if (== i 2) (continue)) " &
       "  (if (> i 4) (break)) " &
       "  (set s (+ s i))) " &
       "[s i]",
       "[8 5]"
  test "loop supports break and continue":
    ck "(var i 0) (var s 0) " &
       "(loop " &
       "  (set i (+ i 1)) " &
       "  (if (== i 2) (continue)) " &
       "  (if (> i 4) (break)) " &
       "  (set s (+ s i))) " &
       "[s i]",
       "[8 5]"
  test "repeat supports break and continue":
    ck "(var i 0) (var s 0) " &
       "(repeat 6 " &
       "  (set i (+ i 1)) " &
       "  (if (== i 2) (continue)) " &
       "  (if (> i 4) (break)) " &
       "  (set s (+ s i))) " &
       "[s i]",
       "[8 5]"
  test "indexed repeat provides a zero-based index":
    ck "(var s 0) " &
       "(repeat i in 5 " &
       "  (set s (+ s i))) " &
       "s",
       "10"
  test "indexed repeat supports break and continue":
    ck "(var s 0) " &
       "(repeat i in 6 " &
       "  (if (== i 2) (continue)) " &
       "  (if (> i 4) (break)) " &
       "  (set s (+ s i))) " &
       "s",
       "8"
  test "repeat evaluates count once":
    ck "(var n 0) (repeat (do (set n (+ n 1)) 3) nil) n", "1"
    ck "(var n 0) (repeat i in (do (set n (+ n 1)) 3) nil) n", "1"
  test "repeat non-positive count runs zero times":
    ck "(var n 0) (repeat 0 (set n 1)) (repeat -1 (set n 2)) " &
       "(repeat i in 0 (set n 3)) (repeat j in -1 (set n 4)) n",
       "0"
  test "loop and repeat validate shape":
    expect GeneError: discard runStr("(loop)")
    expect GeneError: discard runStr("(repeat)")
    expect GeneError: discard runStr("(repeat [i] in 3 nil)")

suite "loops — for":
  test "for over a list":
    ck "(var s 0) (for x in [1 2 3 4] (set s (+ s x))) s", "10"
  test "for with a destructuring pattern":
    ck "(var s 0) (for [a b] in [[1 2] [3 4]] (set s (+ s (* a b)))) s", "14"
  test "for over a map yields key/value pairs":
    ck "(var pair nil) (map_for [k v] in {^a 1} (set pair [k v])) pair", "[a 1]"
  test "for over a stream pulls items lazily":
    ck "(var hits ($cell 0)) " &
       "(var source ($map ($to_stream [1 2 3]) " &
       "  (fn [x] (hits .update (fn [n] (+ n 1))) x))) " &
       "(var first-hits 0) " &
       "(for x in source " &
       "  (if (== x 1) (set first-hits (hits .get)))) " &
       "first-hits",
       "1"
  test "for closes stream on destructuring failure":
    ck "(var hits ($cell 0)) " &
       "(var source ($map ($to_stream [1 2 3]) " &
       "  (fn [x] (hits .update (fn [n] (+ n 1))) x))) " &
       "(try (for [a b] in source nil) catch MatchFault nil) " &
       "[(hits .get) (source .has_next)]",
       "[1 false]"
  test "for closes stream on body error":
    ck "(var hits ($cell 0)) " &
       "(var source ($map ($to_stream [1 2 3]) " &
       "  (fn [x] (hits .update (fn [n] (+ n 1))) x))) " &
       "(try (for x in source (/ 1 0)) catch Fault nil) " &
       "[(hits .get) (source .has_next)]",
       "[1 false]"
  test "for supports break and continue":
    ck "(var s 0) " &
       "(for x in [1 2 3 4 5] " &
       "  (if (== x 2) (continue)) " &
       "  (if (> x 4) (break)) " &
       "  (set s (+ s x))) " &
       "s",
       "8"
  test "for break closes streams":
    ck "(var hits ($cell 0)) " &
       "(var source ($map ($to_stream [1 2 3]) " &
       "  (fn [x] (hits .update (fn [n] (+ n 1))) x))) " &
       "(for x in source (break)) " &
       "[(hits .get) (source .has_next)]",
       "[1 false]"
  test "for over a string yields chars":
    ck "(var out [nil nil]) (var i 0) " &
       "(for ch in \"Aé\" " &
       "  (set out (out .assoc i ch)) " &
       "  (set i (+ i 1))) " &
       "out",
       "['A' 'é']"
  test "for evaluates to nil":
    ck "(for x in [1 2 3] x)", "nil"
  test "for over nil iterates zero times":
    ck "(var s 0) (for x in nil (set s 1)) s", "0"
  test "for requires in":
    expect GeneError: discard runStr("(for x [1] x)")
  test "break and continue require a loop":
    expect GeneError: discard runStr("(break)")
    expect GeneError: discard runStr("(continue)")
