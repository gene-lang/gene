## Fast paths at typed boundaries. None of them may change what a program
## observes, so every expected value here was taken from the runtime before
## the fast path existed.
import gene/[compiler, gir, printer, types, vm]
import std/[strutils, unittest]

template fastCk(src, expected: string) =
  check run(compileSource(src), newGlobalScope()).print() == expected

proc protoNamed(chunk: Chunk, name: string): FunctionProto =
  for proto in chunk.functions:
    if proto.name == name:
      return proto
  nil

suite "typed node push checks only the new item when that is exact":
  test "an alias that broke a container field is still reported":
    fastCk """
      (type B ^props {^xs (List Int)} ^body [Int...])
      (let xs [1]) (let b (B ^xs xs)) (b .push 1) (xs .push "bad")
      [(try (b .push 2) catch TypeFault $err/where) b]""",
      """["field 'xs' for B" ((type B) ^xs [1 "bad"] 1)]"""

  test "an alias that broke a pushed container item is still reported":
    # The node was checked while empty; pushing a List kept the mark, so the
    # next push skipped the validation that reports the List changed behind
    # it. The expected value is the base runtime's.
    fastCk """
      (alias IntList (List Int))
      (type L ^props {^n Int} ^body [IntList...])
      (let n (L ^n 1)) (let a [1]) (n .push a) (a .push "bad")
      [(try (n .push [2]) catch TypeFault $err/where) n]""",
      """["body field 0 for L" ((type L) ^n 1 [1 "bad"])]"""

  test "a rejected item leaves the node as it was and later pushes work":
    fastCk """
      (type Bag ^props {^x Int} ^body [Int...])
      (let bag (Bag ^x 1)) (bag .push 1) (bag .push 2)
      (let rejected (try (bag .push "no") catch TypeFault $err/where))
      (let pushed (bag .push 3))
      [rejected pushed bag]""",
      """["body field 2 for Bag" 3 ((type Bag) ^x 1 1 2 3)]"""

  test "a field write between pushes":
    fastCk """
      (type Bag ^props {^x Int} ^body [Int...])
      (let bag (Bag ^x 1)) (bag .push 1) (set bag/x 5) (bag .push 2)
      (let rejected (try (set bag/x "s") catch TypeFault $err/where))
      (bag .push 3)
      [rejected bag]""",
      """["field 'x' for Bag" ((type Bag) ^x 5 1 2 3)]"""

  test "fixed body items, a rest type, and an Any field that changes":
    fastCk """
      (type F ^props {^n Any} ^body [Str Float...])
      (let anyv [1 2])
      (let f (F ^n anyv "head"))
      (let rejected (try (f .push 1) catch TypeFault $err/where))
      (f .push 1.5) (anyv .push "x") (f .push 2.5)
      [rejected f]""",
      """["body field 1 for F" ((type F) ^n [1 2 "x"] "head" 1.5 2.5)]"""

  test "a frozen node, a fixed-length body, and an optional field":
    fastCk """
      (type Bag ^props {^x Int} ^body [Int...])
      (type Fixed ^props {^x Int} ^body [Int Int])
      (type Opt ^props {^x Int ^y Int?} ^body [Int...])
      (let frozen ($freeze (Bag ^x 1 7)))
      (let fx (Fixed ^x 1 2 3))
      (let o (Opt ^x 1)) (o .push 1) (o .push 2)
      [(try (frozen .push 8) catch Fault $err/.message)
       (try (frozen .push "s") catch TypeFault $err/where)
       (try (fx .push 4) catch Fault $err/.message)
       o]""",
      """["cannot mutate immutable Node" "body field 1 for Bag" """ &
      """"Fixed expects 2 body item(s), got 3" ((type Opt) ^x 1 1 2)]"""

  test "many pushes keep every item":
    fastCk """
      (type Bag ^props {^x Int} ^body [Int...])
      (let bag (Bag ^x 1))
      (repeat i in 5000 (bag .push i))
      (var total 0)
      (repeat i in 5000 (set total (+ total bag/%i)))
      [total bag/4999 bag/x]""", "[12497500 4999 1]"

suite "locals on the scopeless calling convention":
  const locals = """
    (fn chain [x] (let y (* x 2)) (let z (+ y 1)) (+ y z))
    (fn reassign [x] (var y 1) (set y (+ y x)) y)
    (fn cond [x] (if (> x 0) (let y 1) (+ x y) else x))
    (fn pair [x] (let y [x x]) (let z {^a y}) z/a)
    (fn bad [x] (let y (+ x "s")) y)
    (fn outer [x] (chain x))
    (fn typed [x] (let y : Int 3) (+ x y))
    (fn set_param [x] (set x 1) x)
    (fn looped [n] (var t 0) (repeat i in n (set t (+ t i))) t)
    (fn mk [x] (let y x) (fn [] y))
    (fn branchvar [flag] (if flag (var x 1) else nil) x)
    (fn both [flag] (if flag (var x 1) else (var x 2)) x)
    """

  test "a leaf whose locals are defined on every path to their uses gets one":
    let chunk = compileSource(locals & " nil")
    for name in ["chain", "reassign", "cond", "pair", "bad", "both"]:
      checkpoint name
      check chunk.protoNamed(name).scopelessChunk != nil
    # A typed local, a parameter assigned, a loop, a closure, and a local
    # read on a path that may not have defined it keep the call scope.
    for name in ["typed", "set_param", "looped", "mk", "branchvar"]:
      checkpoint name
      check chunk.protoNamed(name).scopelessChunk == nil

  test "results, errors, tail calls and calls from a native are unchanged":
    # Expected values are the classic convention's.
    fastCk locals & """
      [(chain 3) (reassign 4) (cond 5) (cond -1) (pair 3)
       (try (bad 1) catch Fault $err/.message) (outer 2) ([1 2] .map chain)
       (typed 1) (set_param 9) (looped 4) ((mk 7))
       (branchvar true) (try (branchvar false) catch Fault 0) (both true) (both false)]""",
      """[13 5 6 -1 [3 3] "+ expects numbers, got vkString" 9 [5 9] 4 1 6 7 1 0 1 2]"""

suite "scalar annotations on the scopeless calling convention":
  const calls = """
    (fn id_int [a : Int] a)
    (fn add_p [a : Int b : Int] (+ a b))
    (fn addf [a : Float b : Float] (+ a b))
    (fn mixed [a : Str b c : Bool] [a b c])
    (fn ret_any [a : Int] : Any a)
    (fn ret_const [a : Str] : Int 5)
    (fn ret_checked [a : Str] : Int a)
    (fn deep [n : Int] (id_int (id_int n)))
    (fn down [n : Int] (if (< n 1) 0 else (+ n (down (- n 1)))))
    (fn named_like [Int : Str] Int)
    """

  test "the admitted shapes get a scopeless chunk, the others do not":
    let chunk = compileSource(calls & " nil")
    for name in ["id_int", "add_p", "addf", "mixed", "ret_any", "ret_const"]:
      checkpoint name
      check chunk.protoNamed(name).scopelessChunk != nil
      check not chunk.protoNamed(name).scopelessChecked
    # The frame checks a declared result the compiler cannot prove.
    check chunk.protoNamed("ret_checked").scopelessChunk != nil
    check chunk.protoNamed("ret_checked").scopelessChecked

  test "arguments that satisfy the annotations":
    fastCk calls & """
      [(id_int 5) (add_p 2 3) (addf 1.5 2.0) (mixed "s" [1] true)
       (ret_any 3) (ret_const "x") (deep 4) (down 100) (named_like "x")]""",
      """[5 5 3.5 ["s" [1] true] 3 5 4 5050 "x"]"""

  test "an argument the scan rejects takes the classic convention":
    # A big integer is an Int that is not a small one; the classic binder
    # accepts it.
    fastCk calls & "(id_int 99999999999999999999999)", "99999999999999999999999"

  test "mismatches raise the same errors as before":
    fastCk calls & """
      [(try (id_int "s") catch TypeFault $err/.message)
       (try (add_p 2 "x") catch TypeFault $err/.message)
       (try (add_p 2 1.5) catch TypeFault $err/.message)
       (try (addf 1 2) catch TypeFault $err/.message)
       (try (addf 1.5 2) catch TypeFault $err/.message)
       (try (mixed "s" [1] 1) catch TypeFault $err/.message)
       (try (mixed nil 1 true) catch TypeFault $err/.message)
       (try (ret_const 1) catch TypeFault $err/.message)
       (try (ret_checked "s") catch TypeFault $err/.message)
       (try (id_int 1 2) catch Fault $err/.message)
       (try (id_int) catch Fault $err/.message)]""",
      """["parameter 'a' expected Int, got Str" """ &
      """"parameter 'b' expected Int, got Str" """ &
      """"parameter 'b' expected Int, got Float" """ &
      """"parameter 'a' expected Float, got Int" """ &
      """"parameter 'b' expected Float, got Int" """ &
      """"parameter 'c' expected Bool, got Int" """ &
      """"parameter 'a' expected Str, got Nil" """ &
      """"parameter 'a' expected Str, got Int" """ &
      """"return from 'ret_checked' expected Int, got Str" """ &
      """"function 'id_int' expects 1..1 argument(s), got 2" """ &
      """"function 'id_int' expects 1..1 argument(s), got 0"]"""

  test "calls through a value and through a native":
    fastCk calls & """
      (var f id_int)
      [(f 6) (try (f (quote sym)) catch TypeFault $err/.message) ([1 2 3] .map id_int)]""",
      """[6 "parameter 'a' expected Int, got Sym" [1 2 3]]"""

suite "checked signatures on the scopeless calling convention":
  # Every program runs as compiled and with its scopeless bodies removed, in a
  # loop `fastLoop` can run and as single calls, each from the first call on.
  const prelude = """
    (type V ^props {^x Float ^y Float}
      (message dot [b : V] : Float (+ (* self/x b/x) (* self/y b/y)))
      (message scale [k : Float] : V (vec (* self/x k) (* self/y k)))
      (message bump [d : Int] : Nil (set self/x (+ self/x 1.0)))
      (message lie [d] : Int (set self/x (+ self/x 1.0)) self/x))
    (type W : V)
    (type Other ^props {^x Float ^y Float})
    (fn vec [x : Float, y : Float] : V (V ^x x ^y y))
    (fn first [xs : (List V)] : V xs/0)
    (fn all [xs : (List V)] : (List V) xs)
    (fn maybe [v : V?] : V? v)
    (fn wrong [x] : V x)
    (fn count [x] : Int x)
    (fn either [x : (| Int Str)] : (| Int Str) x)
    (fn nothing [x] : Nil x)
    (fn zero [] : V (vec 0.0 0.0))
    (let a (V ^x 1.0 ^y 2.0))
    (let w (W ^x 3.0 ^y 4.0))
    (let o (Other ^x 5.0 ^y 6.0))
    (fn attempt [f] (try (f) catch TypeFault $err/.message))
    """
  const programs = [
    "[(a .dot w) (w .dot a) (w .scale 2.0) (first [w a]) (maybe nil) (maybe a) (zero)]",
    "[(attempt (fn [] (a .dot o))) (attempt (fn [] (a .dot nil))) (attempt (fn [] (a .dot 1))) (attempt (fn [] (a .scale 2)))]",
    "[(wrong a) (attempt (fn [] (wrong o))) (attempt (fn [] (wrong nil))) (count 3) (attempt (fn [] (count 3.5))) (count 99999999999999999999)]",
    "[(all [a w]) (attempt (fn [] (all [a 1]))) (attempt (fn [] (all a))) (first [a]) (attempt (fn [] (first [a 1]))) (attempt (fn [] (first []))) (attempt (fn [] (first [1])))]",
    "[(either 1) (either \"s\") (attempt (fn [] (either 1.5))) (nothing 5) (attempt (fn [] (maybe 1)))]",
    # In a loop, with a failure part way.
    "(var t 0.0) (repeat i in 20 (set t (+ t (a .dot w)))) t",
    "(fn go [items] (var n 0) (for x in items (count x) (set n (+ n 1))) n) [(go [1 2 3]) (attempt (fn [] (go [1 2 \"x\" 4])))]",
    "(fn go [items] (var t 0.0) (for x in items (set t (+ t (a .dot x)))) t) [(go [a w a]) (attempt (fn [] (go [a w o])))]",
    # A write is made once, though the result then fails its check.
    "(fn go [n] (repeat i in n (a .bump i))) (go 5) (attempt (fn [] (a .lie 1))) (fn bad [] (repeat 3 (a .lie 1))) [(attempt bad) a]",
    # A type's name that comes to mean another, and one the body shadows.
    "(var T V) (fn f [x : T] : T x) [(f a) (do (set T Other) (attempt (fn [] (f a)))) (f o)]",
    "(fn f [V : Int] : Int V) (fn g [x : Int] : Int (let V x) (+ V 1)) [(f 1) (g 1)]",
    "(fn make [k] (type L ^props {^n Int}) (fn id [x : L] : L x) (id (L ^n k))) [(make 1) (make 2)]",
    # Tail calls keep the check of each frame.
    "(fn inner [x] x) (fn outer [x] : Int (inner x)) [(outer 1) (attempt (fn [] (outer \"a\")))]",
    "(fn down [n : Int, acc : V] : V (if (== n 0) acc else (down (- n 1) acc))) (down 200 a)",
    "(fn even [n : Int] : Bool (if (== n 0) true else (odd (- n 1)))) (fn odd [n : Int] : Bool (if (== n 0) false else (even (- n 1)))) [(even 100) (even 7)]",
    # Through values, natives, and too few or many arguments.
    "[([a w] .map wrong) (try (vec 1.0) catch Fault $err/.message) (try (vec 1.0 2.0 3.0) catch Fault $err/.message) ((fn [v : V] : Float v/x) a)]",
    # Names defined later, by the body of a message and in calls.
    "(type P ^props {^n Int} (message next [] : P (later self/n)) (message self_made [] : P (P ^n 0))) (fn later [n : Int] : P (P ^n (+ n 1))) [((P ^n 1) .next) ((P ^n 5) .self_made)]",
    "(fn f [n] (missing n)) (try (f 1) catch Throwable $err/.message)",
    "(fn f [g x y] (g x y)) (f (fn [p q] [p q]) 1 2)",
  ]

  proc outcome(source: string, scopeless: bool): string =
    let savedBodies = scopelessBodiesEnabled
    let savedJit = jitEnabled
    scopelessBodiesEnabled = scopeless
    jitEnabled = false
    try: result = run(compileSource(source), newGlobalScope()).print()
    except GeneError as error: result = "error: " & error.msg
    finally:
      scopelessBodiesEnabled = savedBodies
      jitEnabled = savedJit

  test "they agree with the classic convention":
    for source in programs:
      checkpoint source
      let program = prelude & source
      check outcome(program, scopeless = true) == outcome(program, scopeless = false)

  test "which signatures are admitted":
    let chunk = compileSource(prelude & "(fn shadowed [V : V] V) " &
      "(fn local [x : T] (let T 1) x) (fn (generic T) [x : T] : T x) " &
      "(fn defaulted [x : V = a] x) nil")
    for name in ["vec", "all", "maybe", "wrong", "count", "either", "zero"]:
      checkpoint name
      check chunk.protoNamed(name).scopelessChecked
      check chunk.protoNamed(name).scopelessInDefining
    for name in ["shadowed", "local", "generic", "defaulted"]:
      checkpoint name
      check chunk.protoNamed(name).scopelessChunk == nil

  test "a default's failed result still names its caller and conformance":
    const source = """
      (protocol Shape (message size [] : Int self/side))
      (type Square ^props {^side Str}) (impl Shape for Square)
      (try ((Square ^side "big") .Shape:size) catch TypeFault $err/.message)"""
    check "expected Int, got Str" in outcome(source, scopeless = true)
    check outcome(source, scopeless = true) == outcome(source, scopeless = false)

suite "field writes by key id":
  const fieldPrelude = """
    (type P ^props {^x Int ^y Float ^name Str? ^tags (List Str) ^any Any})
    (let p (P ^x 1 ^y 2.0 ^tags ["a"] ^any nil))
    """

  test "writes through a path and put with a string (rejecting a symbol)":
    fastCk fieldPrelude & """
      (set p/x 5) (set p/y 1.5) (set p/name "n") (set p/any [1 2])
      (let a (p .put "x" 7))
      (let err (try (p .put (quote x) 8) catch Fault $err/.message))
      (let c (set p/x 9))
      [a err c p]""",
      """[7 "Node/put expects a Str key, got Sym" 9 ((type P) ^x 9 ^y 1.5 ^tags ["a"] ^any [1 2] ^name "n")]"""

  test "a value the field rejects, and a field that does not exist":
    fastCk fieldPrelude & """
      [(try (set p/x "s") catch TypeFault $err/.message)
       (try (set p/y 1) catch TypeFault $err/.message)
       (try (set p/tags [1]) catch TypeFault $err/.message)
       (try (set p/x nil) catch TypeFault $err/.message)
       (try (p .put "x" 1.5) catch TypeFault $err/.message)
       (try (set p/zzz 1) catch Fault $err/.message)
       (try (p .put "nope" 1) catch Fault $err/.message)
       p]""",
      """["field 'x' for P expected Int, got Str" """ &
      """"field 'y' for P expected Float, got Int" """ &
      """"field 'tags' for P expected (List Str), got (List Int)" """ &
      """"field 'x' for P expected Int, got Nil" """ &
      """"field 'x' for P expected Int, got Float" """ &
      """"P has no field 'zzz'" "P has no field 'nope'" """ &
      """((type P) ^x 1 ^y 2.0 ^tags ["a"] ^any nil)]"""

  test "an optional field takes nil and an Int field takes a big integer":
    fastCk fieldPrelude & """
      (set p/name "n") (set p/name nil) (set p/x 99999999999999999999999)
      [p/name p/x]""", "[nil 99999999999999999999999]"

  test "a frozen typed node and an untyped node":
    fastCk fieldPrelude & """
      (let frozen ($freeze p))
      (let plain (quote (data ^a 1)))
      (set plain/a 2) (set plain/b "new")
      [(try (set frozen/x 2) catch Fault $err/.message) plain]""",
      """["cannot mutate immutable Node" (data ^a 2 ^b "new")]"""

  test "unmanaged values of each kind, an inherited field and other heads":
    fastCk """
      (type Q ^props {^b Bool ^c Char ^f Float ^s Symbol ^a Any ^n Int})
      (type R : Q ^props {^m Int})
      (let q (Q ^b true ^c 'a' ^f 1.0 ^s (quote x) ^a 1 ^n 2))
      (set q/b false) (set q/c 'z') (set q/f 2.5) (set q/s (quote y))
      (set q/a nil) (set q/a 'c') (set q/n -3)
      (let r (R ^b true ^c 'a' ^f 1.0 ^s (quote x) ^a 1 ^n 2 ^m 4))
      (set r/n 7) (set r/m 8)
      (let h (quote ("head" ^a 1))) (set h/a 2)
      [q r h
       (try (set q/b 1) catch TypeFault $err/.message)
       (try (set q/c true) catch TypeFault $err/.message)
       (try (set r/m 1.5) catch TypeFault $err/.message)]""",
      """[((type Q) ^!b ^c 'z' ^f 2.5 ^s y ^a 'c' ^n -3) """ &
      """((type R) ^^b ^c 'a' ^f 1.0 ^s x ^a 1 ^n 7 ^m 8) ("head" ^a 2) """ &
      """"field 'b' for Q expected Bool, got Int" """ &
      """"field 'c' for Q expected Char, got Bool" """ &
      """"field 'm' for R expected Int, got Float"]"""

  test "a message that writes its own field":
    fastCk """
      (type C ^props {^n Int} (message inc [d] (set self/n (+ self/n d))))
      (let c (C ^n 0)) (repeat i in 1000 (c .inc 1))
      c/n""", "1000"

suite "a range in an inlined for loop":
  const rangePrelude = """
    (fn collect [r] (var out []) (for i in r (out .push i)) out)
    """

  test "the items a range yields":
    fastCk rangePrelude & """
      [(collect ($range 0 5)) (collect ($range 5 5)) (collect ($range 5 0))
       (collect ($range 0 10 3)) (collect ($range 10 0 -3))
       (collect ($range 1 4 1 ^^include_end))]""",
      "[[0 1 2 3 4] [] [] [0 3 6 9] [10 7 4 1] [1 2 3 4]]"

  test "break, continue, return, nesting, and bindings in the body":
    fastCk """
      (fn sum_to [n] (var t 0) (for i in ($range 0 n) (set t (+ t i))) t)
      (fn with_break [n] (var t 0) (for i in ($range 0 n) (if (> i 5) (break)) (set t (+ t i))) t)
      (fn with_continue [n] (var t 0) (for i in ($range 0 n) (if (== (// i 2) 0) (continue)) (set t (+ t i))) t)
      (fn nested [n] (var t 0) (for i in ($range 0 n) (for j in ($range 0 i) (set t (+ t j)))) t)
      (fn body_var [n] (var out []) (for i in ($range 0 n) (var sq (* i i)) (out .push sq)) out)
      (fn value_of [] (for i in ($range 0 3) i))
      (fn returns_early [n] (for i in ($range 0 n) (if (== i 3) (return i))) -1)
      (fn closures [] (var fs []) (for i in ($range 0 3) (fs .push (fn [] i))) (fs .map (fn [f] (f))))
      [(sum_to 100000) (with_break 100) (with_continue 10) (nested 20)
       (body_var 5) (value_of) (returns_early 10) (closures)]""",
      "[4999950000 15 25 1140 [0 1 4 9 16] nil 3 [0 1 2]]"

  test "values at the integer limits match the stream":
    # The stream closes itself as it produces a value whose successor would
    # overflow, which drops that value. The inlined loop keeps that.
    fastCk rangePrelude & """
      [(collect ($range 9223372036854775805 9223372036854775807 1 ^^include_end))
       (collect ($range -9223372036854775806 -9223372036854775808 -1 ^^include_end))
       (collect ($range 0 9223372036854775807 4611686018427387904))]""",
      "[[9223372036854775805 9223372036854775806] " &
      "[-9223372036854775806 -9223372036854775807] [0]]"

suite "a List boundary with a scalar item type":
  const listPrelude = """
    (fn total [xs : (List Int)] ($size xs))
    (fn names [xs : (List Str)] ($size xs))
    (fn floats [xs : (List Float)] ($size xs))
    (fn nested [xs : (List (List Int))] ($size xs))
    (fn anys [xs : (List Any)] ($size xs))
    """

  test "a list checked once is rechecked after a store of another kind":
    fastCk listPrelude & """
      (let xs [1 2 3]) (let first [(total xs) (total xs)])
      (xs .push "s")
      (let ys [1 2]) (total ys) (set ys/0 "a")
      (let es []) (let empty (total es)) (es .push "s")
      [first
       (try (total xs) catch TypeFault $err/.message)
       (try (total ys) catch TypeFault $err/.message)
       empty
       (try (total es) catch TypeFault $err/.message)]""",
      """[[3 3] "parameter 'xs' expected (List Int), got (List Any)" """ &
      """"parameter 'xs' expected (List Int), got (List Any)" 0 """ &
      """"parameter 'xs' expected (List Int), got (List Str)"]"""

  test "stores of the same kind keep the list accepted":
    fastCk listPrelude & """
      (let ms [1 2]) (total ms) (ms .push 3) (ms .push 4)
      (let zs [1 2]) (total zs) (zs .push 99999999999999999999999)
      (let fr ($freeze [1 2]))
      [(total ms) (total zs) (total fr) (total fr)]""", "[4 3 2 2]"

  test "the same list against other item types":
    fastCk listPrelude & """
      (let ws [1 2]) (total ws)
      (let fs [1.5 2.5]) (let ok [(floats fs) (floats fs)]) (fs .push 3)
      [(try (names ws) catch TypeFault $err/.message)
       (try (floats ws) catch TypeFault $err/.message)
       (anys ws) ok
       (try (floats fs) catch TypeFault $err/.message)]""",
      """["parameter 'xs' expected (List Str), got (List Int)" """ &
      """"parameter 'xs' expected (List Float), got (List Int)" 2 [2 2] """ &
      """"parameter 'xs' expected (List Float), got (List Any)"]"""

  test "a nested item type is still checked item by item":
    fastCk listPrelude & """
      (let ns [[1] [2]]) (let ok [(nested ns) (nested ns)])
      (ns/0 .push "x")
      [ok (try (nested ns) catch TypeFault $err/.message)]""",
      """[[2 2] "parameter 'xs' expected (List (List Int)), got (List Any)"]"""

  test "a function pushed into a checked list":
    fastCk listPrelude & """
      (fn outer [] (var q 2) (fn local [] q) (let hs [1]) (total hs) (hs .push local) hs)
      (try (total (outer)) catch TypeFault $err/.message)""",
      """"parameter 'xs' expected (List Int), got (List Any)""""

suite "a (List T) parameter of a scalar T binds like a scalar one":
  const listParams = """
    (fn len_typed [xs : (List Int)] 1)
    (fn reassign [xs : (List Int)] (set xs ["a"]) xs)
    (fn two [a : Int xs : (List Str)] [a ($size xs)])
    (fn anys [xs : (List Any)] 1)
    (fn nested [xs : (List (List Int))] 1)
    """

  test "the scalar binder admits it, and a leaf body gets a scopeless chunk":
    let chunk = compileSource(listParams & " nil")
    for name in ["len_typed", "reassign", "two"]:
      checkpoint name
      check chunk.protoNamed(name).fastBindPositionalScalars
    check chunk.protoNamed("len_typed").scopelessChunk != nil
    for name in ["anys", "nested"]:
      checkpoint name
      check not chunk.protoNamed(name).fastBindPositionalScalars

  test "a checked list, a list that changed, a parameter assignment, errors":
    fastCk listParams & """
      (let ys [1 2 3])
      (let first [(len_typed ys) (len_typed ys) (len_typed ys)])
      (ys .push "s")
      (let zs [1])
      [first
       (try (len_typed ys) catch TypeFault $err/.message)
       (try (reassign zs) catch TypeFault $err/.message)
       (try (reassign zs) catch TypeFault $err/.message)
       (two 1 ["a" "b"]) (two 1 ["a" "b"])
       (try (two 1 [1]) catch TypeFault $err/.message)
       (try (len_typed {^a 1}) catch TypeFault $err/.message)
       (try (len_typed) catch Fault $err/.message)]""",
      """[[1 1 1] "parameter 'xs' expected (List Int), got (List Any)" """ &
      """"set 'xs' expected (List Int), got (List Str)" """ &
      """"set 'xs' expected (List Int), got (List Str)" [1 2] [1 2] """ &
      """"parameter 'xs' expected (List Str), got (List Int)" """ &
      """"parameter 'xs' expected (List Int), got (Map Int)" """ &
      """"function 'len_typed' expects 1..1 argument(s), got 0"]"""

suite "indexed writes into a typed node's body":
  test "a write checks its own position and keeps the rest":
    fastCk """
      (type Pair ^props {^x Int} ^body [Int Str])
      (type Bag ^props {^x Int} ^body [Int...])
      (let p (Pair ^x 1 2 "s"))
      (set p/0 5) (set p/1 "t")
      (let b (Bag ^x 1 0 1 2))
      (let last (set b/-1 99))
      [p last b
       (try (set p/0 "bad") catch TypeFault $err/.message)
       (try (set p/1 5) catch TypeFault $err/.message)
       (try (set p/2 5) catch Fault $err/.message)
       (try (set b/1 "bad") catch TypeFault $err/.message)
       b]""",
      """[((type Pair) ^x 1 5 "t") 99 ((type Bag) ^x 1 0 1 99) """ &
      """"body field 0 for Pair expected Int, got Str" """ &
      """"body field 1 for Pair expected Str, got Int" """ &
      """"set index out of range: 2" """ &
      """"body field 1 for Bag expected Int, got Str" """ &
      """((type Bag) ^x 1 0 1 99)]"""

  test "a field broken through an alias is still reported":
    fastCk """
      (type L ^props {^xs (List Int)} ^body [Int...])
      (let xs [1]) (let l (L ^xs xs 1 2)) (xs .push "bad")
      (try (set l/0 5) catch TypeFault $err/.message)""",
      """"field 'xs' for L expected (List Int), got (List Any)""""

  test "an untyped body keeps the full route, which strengthens its items":
    fastCk """
      (type A ^props {^x Int} ^body [Any...])
      (fn mk [] (var q 4) (fn local [] q) (let a (A ^x 1 local 2)) (set a/1 3) a)
      (let a (mk))
      [(a/0) a/1]""", "[4 3]"

  test "a frozen node, and many writes":
    fastCk """
      (type Bag ^props {^x Int} ^body [Int...])
      (let frozen ($freeze (Bag ^x 1 1 2)))
      (let b (Bag ^x 1))
      (repeat i in 3000 (b .push i))
      (repeat i in 3000 (set b/%i (* i 2)))
      (var total 0)
      (repeat i in 3000 (set total (+ total b/%i)))
      [(try (set frozen/0 1) catch Fault $err/.message) total b/2999]""",
      """["cannot mutate immutable Node" 8997000 5998]"""

suite "direct construction reads its named arguments in place":
  test "order, optional fields, bodies and immutable construction":
    fastCk """
      (type Pt ^props {^x Int ^y Int})
      (type Opt ^props {^x Int ^y Str?})
      (type B ^props {^n Int} ^body [Int Str...])
      (type Big ^props {^a Int ^b Int ^c Int ^d Int ^e Int ^f Int ^g Int ^h Int ^i Int ^j Int})
      [(Pt ^x 1 ^y 2) (Pt ^y 2 ^x 1) (Opt ^x 1) (B ^n 1 2 "a" "b") #(Pt ^x 1 ^y 2)
       (Big ^j 10 ^a 1 ^b 2 ^c 3 ^d 4 ^e 5 ^f 6 ^g 7 ^h 8 ^i 9)]""",
      """[((type Pt) ^x 1 ^y 2) ((type Pt) ^x 1 ^y 2) ((type Opt) ^x 1) """ &
      """((type B) ^n 1 2 "a" "b") #((type Pt) ^x 1 ^y 2) """ &
      """((type Big) ^a 1 ^b 2 ^c 3 ^d 4 ^e 5 ^f 6 ^g 7 ^h 8 ^i 9 ^j 10)]"""

  test "the same errors as before":
    fastCk """
      (type Pt ^props {^x Int ^y Int})
      (type B ^props {^n Int} ^body [Int Str...])
      [(try (Pt ^x 1) catch Fault $err/.message)
       (try (Pt ^x 1 ^y 2 ^z 3) catch Fault $err/.message)
       (try (Pt ^x 1 ^y "s") catch TypeFault $err/.message)
       (try (B ^n 1) catch Fault $err/.message)
       (try (B ^n 1 2 3) catch TypeFault $err/.message)
       (try (Pt 1 2) catch Fault $err/.message)
       (try (do (let p #(Pt ^x 1 ^y 2)) (set p/x 3)) catch Fault $err/.message)
       (try (do (enum Color red green) (Color)) catch Fault $err/.message)]""",
      """["missing required field 'y' for Pt" "Pt has no field 'z'" """ &
      """"field 'y' for Pt expected Int, got Str" """ &
      """"constructing B expects at least 1 body item(s), got 0" """ &
      """"body field 1 for B expected Str, got Int" """ &
      """"constructing Pt takes named fields only" """ &
      """"cannot mutate immutable Node" """ &
      """"enum Color is not directly constructible; use a variant"]"""

suite "size and empty? of a List skip the override lookup":
  test "a List, a send, a type with its own messages, and other receivers":
    fastCk """
      (type Bag ^props {^n Int} (message size [] 42) (message empty? [] true))
      (var xs []) (repeat i in 5 (xs .push i))
      [($size xs) ($empty? xs) ($size []) ($empty? []) (xs .size) (xs .empty?)
       ($size (Bag ^n 1)) ($empty? (Bag ^n 1))
       (try ($size {^a 1}) catch Fault $err/.message)
       (try ($empty? 3) catch Fault $err/.message)
       (try ($size) catch Fault $err/.message)
       (try ($size (quote (a 1 2))) catch Fault $err/.message)]""",
      """[5 false 0 true 5 false 42 true """ &
      """"no message 'size' on Map; use $map_size for a Map's entries" """ &
      """"empty? expects a list-like value, got Int" """ &
      """"size expects 1 argument, got 0" """ &
      """"no message 'size' on Node; use value/.body for its body items """ &
      """or $map_size for its props"]"""

  test "size and empty? messages count List items and Map entries":
    fastCk """
      (let items [nil false])
      (let props {^missing nil})
      (let entries {{"key": nil "other": false}})
      [items/.size items/.empty? ([] .size) ([] .empty?)
       (props .size) (props .empty?) ({} .size) ({} .empty?)
       entries/.size entries/.empty?
       (try ($empty? props) catch Fault "use map_empty?")]""",
      """[2 false 0 true 1 false 0 true 2 false "use map_empty?"]"""

suite "an indexed read of a List through a local index":
  test "in range, out of range, from the end, and other targets":
    fastCk """
      (var xs []) (repeat i in 1000 (xs .push (* i 2)))
      (fn at [v k] v/%k)
      (let big 99999999999999999999999)
      [(at xs 999) (at xs 1000) (at xs -1) (at xs -1000) (at xs -1001) (at [] 0)
       (at xs 1.0) (at xs big) (at (quote (a 1 2)) 1) (at {^a 1} "a")]""",
      "[1998 nil 1998 0 nil nil 2 nil 2 1]"

# ---------------------------------------------------------------------------
# Resolved check plans and deep type proofs (performance note, items E1/E3)
# ---------------------------------------------------------------------------

proc planRunBoth(src: string): tuple[withPlans, withoutPlans: string] =
  ## Run one program twice: once through the resolved check plans, once with
  ## them switched off (the pre-plan binder and matcher). Fresh compilation
  ## gives fresh function prototypes, so each run builds its own plans. The
  ## switch exists only in a `-d:geneCheckPlanTests` build; elsewhere the run
  ## is the single, plan-enabled one.
  when defined(geneCheckPlanTests):
    checkPlanTestingDisabled = false
    result.withPlans = run(compileSource(src), newGlobalScope()).print()
    checkPlanTestingDisabled = true
    result.withoutPlans = run(compileSource(src), newGlobalScope()).print()
    checkPlanTestingDisabled = false
  else:
    result.withPlans = run(compileSource(src), newGlobalScope()).print()
    result.withoutPlans = result.withPlans

template planCk(src, expected: string) =
  block:
    let both = planRunBoth(src)
    # `withoutPlans` is the pre-plan path, so it is the oracle: a plan may
    # only make the same program faster, never answer differently.
    check both.withoutPlans == expected
    check both.withPlans == expected

const planTypes = """
  (type Row ^props {^id Int ^name Str})
  (type Box ^props {^n Int})
  (alias IntList (List Int))
  (fn kinds [i : Int f : Float s : Str b : Bool y : Sym c : Char n : Nil?]
    [i f s b y c n])
  (fn present [v : Present] v)
  (fn anyv [v : Any] v)
  (fn numbers [v : Number] v)
  (fn nominal [r : Row] r/id)
  (fn nominal_opt [r : Row?] (if ($absent? r) -1 else r/id))
  (fn unioned [v : (| Int Str)] v)
  (fn list_rows [xs : (List Row)] ($size xs))
  (fn list_int_list [xs : IntList] ($size xs))
  (fn nested [xs : (List (List Row))] ($size xs))
  (fn list_any [xs : (List Any)] ($size xs))
  (fn set_strs [xs : (Set Str)] ($set_size xs))
  (fn map_rows [m : (Map Str Row)] ($map_size m))
  (fn hashmap_rows [m : (HashMap Str Row)] ($map_size m))
  (fn ret_rows [n] : (List Row)
    (var out [])
    (repeat i in n (out .push (Row ^id i ^name "r")))
    out)
  """

suite "resolved check plans admit exactly what the general matcher admits":
  test "kinds, unions, optional and passthrough annotations":
    planCk planTypes & """
      [(kinds 1 2.5 "s" true (quote y) 'c' nil)
       (present []) (anyv 3) (anyv nil)
       (numbers 1) (numbers 1.5)
       (nominal (Row ^id 7 ^name "a"))
       (nominal_opt (Row ^id 8 ^name "b")) (nominal_opt nil)
       (unioned 1) (unioned "s")]""",
      """[[1 2.5 "s" true y 'c' nil] [] 3 nil 1 1.5 7 8 -1 1 "s"]"""

  test "a rejected value raises the binder's canonical error":
    planCk planTypes & """
      [(try (kinds "x" 2.5 "s" true (quote y) 'c' nil) catch TypeFault $err/.message)
       (try (kinds 1 2 "s" true (quote y) 'c' nil) catch TypeFault $err/.message)
       (try (present nil) catch TypeFault $err/.message)
       (try (nominal (Box ^n 1)) catch TypeFault $err/.message)
       (try (nominal_opt 3) catch TypeFault $err/.message)
       (try (unioned 1.5) catch TypeFault $err/.message)]""",
      """["parameter 'i' expected Int, got Str" """ &
      """"parameter 'f' expected Float, got Int" """ &
      """"parameter 'v' expected Present, got Nil" """ &
      """"parameter 'r' expected Row, got (type Box)" """ &
      """"parameter 'r' expected Row?, got Int" """ &
      """"parameter 'v' expected (| Int Str), got Float"]"""

  test "containers of records: lists, nested lists, sets, maps and hashmaps":
    planCk planTypes & """
      (let rows [(Row ^id 1 ^name "a") (Row ^id 2 ^name "b")])
      (let boxes [(Box ^n 1)])
      (let nested_rows [[(Row ^id 1 ^name "a")] [(Row ^id 2 ^name "b")]])
      (let strs (Set "a" "b"))
      (let m {^a (Row ^id 1 ^name "a")})
      (let hm {{"a" : (Row ^id 1 ^name "a")}})
      [(list_rows rows) (list_rows rows)
       (list_int_list [1 2 3])
       (nested nested_rows)
       (list_any [1 "s"]) (list_any boxes)
       (set_strs strs)
       (map_rows m) (hashmap_rows hm)
       (try (list_rows boxes) catch TypeFault $err/.message)
       (try (nested [boxes]) catch TypeFault $err/.message)
       (try (set_strs (Set 1)) catch TypeFault $err/.message)
       (try (map_rows {^a 1}) catch TypeFault $err/.message)
       (try (hashmap_rows {{"a" : 1}}) catch TypeFault $err/.message)
       (try (list_int_list ["s"]) catch TypeFault $err/.message)
       (try (list_any 3) catch TypeFault $err/.message)]""",
      """[2 2 3 2 2 1 2 1 1 """ &
      """"parameter 'xs' expected (List Row), got (List Box)" """ &
      """"parameter 'xs' expected (List (List Row)), got (List (List Box))" """ &
      """"parameter 'xs' expected (Set Str), got (Set Int)" """ &
      """"parameter 'm' expected (Map Str Row), got (Map Int)" """ &
      """"parameter 'm' expected (HashMap Str Row), got (HashMap Str Int)" """ &
      """"parameter 'xs' expected IntList, got (List Str)" """ &
      """"parameter 'xs' expected (List Any), got Int"]"""

  test "return boundaries use the same plans":
    planCk planTypes & """
      (fn list_ok [] : (List Row) (ret_rows 2))
      (fn list_bad [] : (List Row) [1 2])
      (fn opt_ok [flag] : Row? (if flag (Row ^id 1 ^name "a") else nil))
      (fn nom_ok [] : Row (Row ^id 3 ^name "c"))
      (fn nom_bad [] : Row (Box ^n 1))
      [(list_ok) (list_ok) (nom_ok) (nom_ok)
       (opt_ok true) (opt_ok false)
       (try (list_bad) catch TypeFault $err/.message)
       (try (nom_bad) catch TypeFault $err/.message)]""",
      """[[((type Row) ^id 0 ^name "r") ((type Row) ^id 1 ^name "r")] """ &
      """[((type Row) ^id 0 ^name "r") ((type Row) ^id 1 ^name "r")] """ &
      """((type Row) ^id 3 ^name "c") ((type Row) ^id 3 ^name "c") """ &
      """((type Row) ^id 1 ^name "a") nil """ &
      """"return from 'list_bad' expected (List Row), got (List Int)" """ &
      """"return from 'nom_bad' expected Row, got (type Box)"]"""

suite "check plans fall back when the annotation's names changed":
  test "a typed local shadowing a nominal name is resolved by the general path":
    # A typed local keeps the activation's slot names, so the return boundary
    # now resolves `Row` to the local Int and rejects the annotation. The plan
    # compares the binding it recorded and falls back to the same answer.
    planCk """
      (type Row ^props {^id Int})
      (fn shadowed [] : Row (let made (Row ^id 1)) (let Row : Int 5) made)
      (fn normal [] : Row (Row ^id 2))
      [(try (shadowed) catch Fault $err/.message) (normal)]""",
      """["unknown type annotation: Row" ((type Row) ^id 2)]"""

  test "a type declared in a function keeps the general path":
    # A transient type dies with its activation, so a plan never retains one.
    planCk """
      (fn make []
        (type Row ^props {^id Int ^s Str})
        (fn takes [r : Row] r/id)
        [(takes (Row ^id 2 ^s "x")) (takes (Row ^id 3 ^s "y"))])
      (make)""",
      "[2 3]"

  test "a foreign nominal type never matches a recorded plan":
    planCk """
      (type Row ^props {^id Int})
      (fn takes [r : Row] r/id)
      (let first (takes (Row ^id 1)))
      (fn redefine []
        (type Row ^props {^id Int ^n Str})
        (takes (Row ^id 2 ^n "x")))
      [first (try (redefine) catch TypeFault $err/.message)]""",
      """[1 "parameter 'r' expected Row, got (type Row)"]"""

suite "deep type proofs on collection boundaries":
  test "an unchanged container stops being walked":
    when defined(geneCheckPlanTests):
      let before = typeProofHits
      let stamped = typeProofStamps
      checkPlanTestingDisabled = false
      let printed = run(compileSource("""
        (type Row ^props {^id Int})
        (fn check [xs : (List Row)] ($size xs))
        (let rows [(Row ^id 1) (Row ^id 2) (Row ^id 3)])
        [(check rows) (check rows) (check rows) (check rows)]
        """), newGlobalScope()).print()
      check printed == "[3 3 3 3]"
      check typeProofStamps > stamped
      check typeProofHits >= before + 3
    else:
      check true

  test "the planned binder and the return plan are used":
    when defined(geneCheckPlanTests):
      let bindings = plannedBindingCount
      let hits = planHitCount
      checkPlanTestingDisabled = false
      let printed = run(compileSource("""
        (fn size [s : Str] : Int ($str/byte_size s))
        (fn keep [xs : (List Str)] : (List Str) xs)
        [(size "abc") (keep ["a" "b"])]
        """), newGlobalScope()).print()
      check printed == """[3 ["a" "b"]]"""
      check plannedBindingCount > bindings
      check planHitCount > hits
    else:
      check true

  test "a store retires the proof":
    planCk """
      (type Row ^props {^id Int})
      (fn check [xs : (List Row)] ($size xs))
      (let rows [(Row ^id 1)])
      (check rows) (check rows)
      (rows .push 5)
      [(try (check rows) catch TypeFault $err/.message)]""",
      """["parameter 'xs' expected (List Row), got (List Any)"]"""

  test "another type never matches a stored proof":
    planCk """
      (type Row ^props {^id Int})
      (type Box ^props {^n Int})
      (fn check_rows [xs : (List Row)] 1)
      (fn check_boxes [xs : (List Box)] 1)
      (let rows [(Row ^id 1)])
      (check_rows rows) (check_rows rows)
      [(try (check_boxes rows) catch TypeFault $err/.message)]""",
      """["parameter 'xs' expected (List Box), got (List Row)"]"""

  test "maps, hashmaps and sets":
    planCk """
      (type Row ^props {^id Int})
      (fn check_map [m : (Map Str Row)] ($map_size m))
      (fn check_hm [m : (HashMap Str Row)] ($map_size m))
      (fn check_set [s : (Set Str)] ($set_size s))
      (let m {^a (Row ^id 1)})
      (let hm {{"a" : (Row ^id 1)}})
      (let bad_hm {{"a" : 5}})
      (let s (Set "a" "b"))
      (let s2 (Set "c"))
      (let first [(check_map m) (check_map m) (check_hm hm) (check_hm hm)
                  (check_set s) (check_set s)])
      (m .put "b" 5)
      [first
       (try (check_map m) catch TypeFault $err/.message)
       (try (check_map m) catch TypeFault $err/.message)
       (try (check_hm bad_hm) catch TypeFault $err/.message)
       (check_set s) (check_set s2)]""",
      """[[1 1 1 1 2 2] "parameter 'm' expected (Map Str Row), got (Map Any)" """ &
      """"parameter 'm' expected (Map Str Row), got (Map Any)" """ &
      """"parameter 'm' expected (HashMap Str Row), got (HashMap Str Int)" """ &
      """2 1]"""

  test "a nested proof retires when the inner container changes":
    planCk """
      (type Row ^props {^id Int})
      (fn nested [xs : (List (List Row))] ($size xs))
      (let ns [[(Row ^id 1)] [(Row ^id 2)]])
      (nested ns) (nested ns)
      (let inner ns/0) (inner .push 9)
      [(try (nested ns) catch TypeFault $err/.message)]""",
      """["parameter 'xs' expected (List (List Row)), got (List Any)"]"""

  test "a frozen list keeps its proof":
    planCk """
      (type Row ^props {^id Int})
      (fn check [xs : (List Row)] ($size xs))
      (let rows ($freeze [(Row ^id 1) (Row ^id 2)]))
      [(check rows) (check rows)]""",
      "[2 2]"

  test "an inner list whose kind was known still retires the outer proof":
    # The inner list answered from its remembered item kind with a stale
    # stamp; the outer proof must still notice a later push into it.
    planCk """
      (fn ints [xs : (List Int)] ($size xs))
      (fn nested [xs : (List (List Int))] ($size xs))
      (let inner [1])
      (ints inner)
      (type Bump)
      (let outer [inner])
      (nested outer)
      (inner .push "bad")
      [(try (nested outer) catch TypeFault $err/.message)]""",
      """["parameter 'xs' expected (List (List Int)), got (List (List Any))"]"""
