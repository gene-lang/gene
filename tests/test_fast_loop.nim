import gene/[types, compiler, vm, printer, gir]
import std/[strutils, unittest]

proc fastLoopOutcome(source: string, enabled: bool): string =
  ## What `source` prints, or the message it fails with, with `fastLoop` on or
  ## off (vm.nim `fastLoopEnabled`).
  let saved = fastLoopEnabled
  fastLoopEnabled = enabled
  try:
    result = run(compileSource(source), newGlobalScope()).print()
  except GeneError as error:
    result = "error: " & error.msg
  finally:
    fastLoopEnabled = saved

const fieldReadLoop = """(fn f [n]
  (let box {^start 7})
  (var total 0)
  (repeat i in n
    (if (== i 0) (set total box/start))
    (set total (+ total i)))
  total)
[(f 0) (f 10)]"""

const indexLoop = """(fn f [xs n] (var t 0)
  (repeat i in n (set t (+ t xs/%i))) t)
[(f [10 20 30] 1) (f [10 20 30] 3)]"""

const managedForLoop = """(fn f [rows] (var t 0)
  (for row in rows (set t (+ t row/v))) t)
[(f []) (f [{^v 1} {^v 2}]) (f [{^v 1} {^v 2.5}])]"""

const inlineCallLoop = """(fn make [k] (fn [x] (+ x k)))
(fn f [n]
  (let handlers [])
  (repeat i in 8 (handlers .push (make i)))
  (var total 0)
  (var index 0)
  (for number in [0 1 2 3 4]
    (let handler_index (// index 8))
    (let handler handlers/%handler_index)
    (set total (+ total (handler number)))
    (set index (+ index 1)))
  total)
(f 0)"""

const selectedClosureLoop = """(fn make [k]
  (fn [x] (- (* x (+ k 1)) (+ k (// x 3)))))
(fn f [handlers]
  (var sum 0)
  (for i in [0 1 -1 0 1]
    (let selected handlers/%i)
    (set sum (+ sum (selected 5))))
  sum)
(f [(make 1) (make 4) (make 7)])"""

const closureBodyLoop = """(fn f []
  (var total 0)
  (for x in [1 2 3]
    (let g (fn [] x))
    (set total (+ total (g))))
  total)
(f)"""

const builtinSendLoop = """(fn f [rows]
  (let selected [])
  (let groups {})
  (for row in rows
    (if row/active
      (selected .push row)
      (groups .put row/group (+ (?? (groups .get row/group) 0) row/amount))))
  [($size selected) (?? (groups .get "a") 0)])
(f [{^active true ^group "a" ^amount 1}
    {^active false ^group "a" ^amount 2}
    {^active true ^group "b" ^amount 3}
    {^active false ^group "a" ^amount 4}])"""

const groupedRowsLoop = """(fn f [rows]
  (let sums {^x nil})
  (for row in rows
    (if row/active
      (sums .set row/group (+ (?? (sums .get row/group) 5) row/amount))))
  [sums/x sums/y])
(f [{^active true ^group "x" ^amount 3}
    {^active false ^group "x" ^amount 100}
    {^group "x" ^amount 100}
    {^active 0 ^group "x" ^amount -2}
    {^active "" ^group "y" ^amount 1}
    {^active true ^group "y" ^amount 3}])"""

const nestedSendLoop = """(fn f [lines]
  (let counts {})
  (var total 0)
  (for line in lines
    (for word in ($str/split line " ")
      (counts .put word (+ (?? (counts .get word) 0) 1))
      (set total (+ total 1))))
  total)
(f ["a b" "a c"])"""

const countWordsLoop = """(fn f [lines]
  (let counts {^a nil ^b 9})
  (for line in lines
    (for word in ($str/split line " ")
      (counts .set word (+ (?? (counts .get word) 0) 1))))
  [counts/a counts/b counts/c (counts .get "")])
(f ["a b c" "a  b c" "a a"])"""

const adjustFieldsLoop = """(fn f [events]
  (let account {^value 10 ^revision 0})
  (let alias account)
  (for event in events
    (account .put "value" (- alias/value event/amount))
    (account .set "revision" (+ account/revision 1)))
  [account/value alias/revision])
(f [{^amount 2} {^amount 3} {^amount -1}])"""

const mapLiteralLoop = """(fn f [xs]
  (let ms [])
  (for x in xs (ms .push {^v x}))
  (var t 0)
  (for m in ms (set t (+ t m/v)))
  t)
(f [1 2 3])"""

const absentCallLoop = """(fn f [xs]
  (var count 0)
  (var warm 0)
  (for x in xs
    (set warm (+ warm 1))
    (set warm (+ warm 1))
    (set warm (+ warm 1))
    (set warm (+ warm 1))
    (set warm (+ warm 1))
    (set warm (+ warm 1))
    (set warm (+ warm 1))
    (set warm (+ warm 1))
    (if ($absent? x)
      (set count (+ count 1))))
  count)
(f [1 nil 2])"""

const partialContinueLoop = """(fn f [xs]
  (var t 0)
  (var warm 0)
  (for x in xs
    (set warm (+ warm 1))
    (set warm (+ warm 1))
    (set warm (+ warm 1))
    (set warm (+ warm 1))
    (set warm (+ warm 1))
    (set warm (+ warm 1))
    (set warm (+ warm 1))
    (set warm (+ warm 1))
    (if (== ($size x) 2) (continue))
    (set t (+ t ($size x))))
  t)
(f [[1 2] [3]])"""

const partialBreakLoop = """(fn f [xs]
  (var t 0)
  (var warm 0)
  (for x in xs
    (set warm (+ warm 1))
    (set warm (+ warm 1))
    (set warm (+ warm 1))
    (set warm (+ warm 1))
    (set warm (+ warm 1))
    (set warm (+ warm 1))
    (set warm (+ warm 1))
    (set warm (+ warm 1))
    (if (== ($size x) 3) (break))
    (set t (+ t ($size x))))
  t)
(f [[1] [2 3] [4 5 6]])"""

const partialFrameLoop = """(fn helper [x]
  (let box {^v x})
  (box .get "v"))
(fn f [xs]
  (let h helper)
  (var t 0)
  (var warm 0)
  (for x in xs
    (set warm (+ warm 1))
    (set warm (+ warm 1))
    (set warm (+ warm 1))
    (set warm (+ warm 1))
    (set warm (+ warm 1))
    (set warm (+ warm 1))
    (set warm (+ warm 1))
    (set warm (+ warm 1))
    (set t (+ t (h x)))
    (set t (+ t ($size xs))))
  t)
(f [1 2 3])"""

const partialMathLoop = """(fn f [xs]
  (var t 0)
  (for x in xs
    (set t (+ t 1))
    (set t (+ t 1))
    (set t (+ t 1))
    (set t (+ t 1))
    (set t (+ t 1))
    (set t (+ t 1))
    (let m {^v x})
    (set t (+ t m/v)))
  t)
(f [1 2 3])"""

const fastLoopPrograms = [
  # The while and repeat kernels.
  """(fn f [n] (var i 0) (var total 0)
       (while (< i n) (set total (+ total (// (* i 7) 13))) (set i (+ i 1)))
       total)
     (f 1000)""",
  """(fn f [n] (var total 0) (repeat i in n (set total (+ total i))) total)
     (f 1000)""",
  # Small Ints that leave the small range: the fast path hands them back.
  """(fn f [] (var x 1) (repeat i in 70 (set x (+ x x))) x) (f)""",
  """(fn f [] (var x 0) (repeat i in 5 (set x (- x 140737488355327))) x) (f)""",
  """(fn f [] (var x 3) (repeat i in 30 (set x (* x 7))) x) (f)""",
  # Floats, mixed with Ints, and Ints past the small range through constants.
  """(fn f [] (var t 0.5) (repeat i in 10 (set t (+ t 1))) t) (f)""",
  """(fn f [n] (var x 0.0) (repeat i in n (set x (+ (* x 0.999) 1.5))) x)
     (f 1000)""",
  """(fn f [] (var x 0.0) (var i 0)
       (while (< x 10.5) (set x (+ x 0.75)) (set i (+ i 1)))
       [x i])
     (f)""",
  """(fn f [] (var x 1.5) (var y 7) (var c 0)
       (while (> y x) (set y (- y 1)) (set c (+ c 1)))
       [x y c])
     (f)""",
  """(fn f [] (var x 2) (repeat i in 40 (set x (* x 3))) x) (f)""",
  """(fn f [] (var x 2.5) (var c 0)
       (repeat i in 20 (if (>= x 100.0) (set c (+ c 1))) (set x (* x 1.5)))
       [x c])
     (f)""",
  # `for` over a range: steps, an empty range, a body with its own binding,
  # a List, and a range that ends at the top of the Int range.
  """(fn f [n] (var total 0) (for i in ($range 0 n) (set total (+ total i))) total)
     (f 1000)""",
  """(fn f [] (var t 0) (for i in ($range 10 0 -3) (set t (+ (* t 10) i))) t) (f)""",
  """(fn f [] (var t 0) (for i in ($range 5 5) (set t (+ t 1))) t) (f)""",
  """(fn f [] (var t 0) (for i in ($range 0 6) (let d (* i 2)) (set t (+ t d))) t)
     (f)""",
  """(fn f [] (var t 0) (for i in [3 4 5] (set t (+ t i))) t) (f)""",
  # Hand the current item back to runLoop after earlier items ran in fastLoop.
  """(fn f [xs] (var t 0) (for x in xs (set t (+ t x))) t)
     [(f []) (f #[1 2 3]) (f [1 2 3.5 4]) (f [1 2 9223372036854775807 4])]""",
  """(fn f [] (var c 0)
       (for i in ($range 9223372036854775800 9223372036854775807)
         (set c (+ c 1)))
       c)
     (f)""",
  # A division by zero inside the loop.
  """(fn f [] (var r 0) (repeat i in 3 (set r (// 7 (- 1 i)))) r) (f)""",
  """(fn f [] (var r 0) (repeat i in 3 (set r (/ 7 (- 1 i)))) r) (f)""",
  # Truthiness of nil and Bools, `!`, `&&` and `||`.
  """(fn f [] (var c 0) (var flag nil)
       (repeat i in 6 (if flag (set c (+ c 1))) (set flag (! flag)))
       c)
     (f)""",
  """(fn f [] (var k 0)
       (repeat i in 8
         (if (&& (> i 1) (< i 5)) (set k (+ k i)))
         (if (|| (== i 0) (== i 7)) (set k (+ k 100))))
       k)
     (f)""",
  # A typed local and a typed function.
  """(fn f [] (var x : Int 0) (repeat i in 5 (set x (+ x i))) x) (f)""",
  """(fn f [n : Int] : Int (var t 0) (var i 0)
       (while (< i n) (set t (+ t (* i 3))) (set i (+ i 1)))
       t)
     (f 100)""",
  # One annotated slot must not drag the others out of the fast loop, and a
  # store that already satisfies its scalar slot stays in it.
  """(fn f [n] (let seed : F64 0.0) (var value seed) (var i 0)
       (while (< i n) (set value (+ value 1.5)) (set i (+ i 1)))
       value)
     (f 1000)""",
  """(fn f [n] (let seed 0.0) (var value : F64 seed) (var i 0)
       (while (< i n) (set value (+ value 1.5)) (set i (+ i 1)))
       value)
     (f 1000)""",
  """(fn f [n] (var total : Int 0) (var i 0)
       (while (< i n) (set total (+ total i)) (set i (+ i 1)))
       total)
     (f 100)""",
  # A typed slot still checks the value it is given.
  """(fn f [] (var x : F64 0.0) (set x "bad") x) (f)""",
  """(fn f [] (var x : F64 0.0) (set x 1) x) (f)""",
  """(fn f [] (var x : Int 0) (set x [1]) x) (f)""",
  # A closure sees a captured typed local it mutates.
  """(fn f [] (var total : Int 0) (var add (fn [n] (set total (+ total n))))
       (add 2) (add 3) total)
     (f)""",
  """(fn f [] (var total : Int 0) (var add (fn [n] (set total n)))
       ($to_str (try (add "bad") catch TypeFault "type fault") " " total))
     (f)""",
  # An inner local shadows a typed outer one; the outer contract stays its own.
  """(fn f [] (let x : Int 1)
       (fn inner [] (var x 2) (set x (+ x 3)) x)
       [x (inner)]) (f)""",
  """(fn f [] (let x : Int 1)
       (fn inner [] (var x : F64 2.0) (set x (+ x 1.5)) x)
       [x (inner)]) (f)""",
  # A typed accumulator that leaves the small-Int range hands back, and a
  # fixed-width I64 store keeps its overflow rule.
  """(fn f [] (var t : Int 1) (repeat i in 60 (set t (+ t t))) t) (f)""",
  """(fn add64 [a : I64 b : I64] : I64 (+ a b))
     (fn f [] (var x : I64 1) (repeat i in 3 (set x (add64 x 1))) x)
     (f)""",
  """(fn add64 [a : I64 b : I64] : I64 (+ a b))
     (fn f [] (var x : I64 9223372036854775807) (set x (add64 x 1)) x)
     (f)""",
  # Comparisons with constants, negative remainders, == and !=.
  """(fn f [] (var c 0) (var i -10)
       (while (< i 10)
         (if (>= i 5) (set c (+ c (// i 3))))
         (if (<= i -5) (set c (- c (// i 4))))
         (set i (+ i 1)))
       c)
     (f)""",
  """(fn f [] (var c 0)
       (repeat i in 10
         (if (== (// i 2) 0) (set c (+ c 1)))
         (if (!= i 3) (set c (+ c 10))))
       c)
     (f)""",
  # Nested loops, an outer variable, `break`, and a loop at module level.
  """(fn f [] (var t 0) (repeat i in 10 (repeat j in 10 (set t (+ t (* i j))))) t)
     (f)""",
  """(var outer 0) (fn f [] (repeat i in 5 (set outer (+ outer i))) outer) (f)""",
  """(fn f [] (var i 0) (while true (if (> i 5) (break)) (set i (+ i 1))) i) (f)""",
  """(var total 0) (repeat i in 100 (set total (+ total i))) total""",
  # Calls to small-Int closures from a loop: a callee in the parent scope, in
  # the loop's own scope, one reading an outer local, a callee that leaves the
  # small range or raises mid-loop, and one that is not a leaf at all.
  """(fn add1 [x] (+ x 1))
     (fn f [n] (var t 0) (repeat i in n (set t (add1 t))) t)
     (f 1000)""",
  """(fn add1 [x] (+ x 1)) (var t 0) (repeat i in 100 (set t (add1 t))) t""",
  """(var k 5) (fn addk [x] (+ x k))
     (fn f [n] (var t 0) (repeat i in n (set t (addk t))) t)
     (f 100)""",
  """(fn dbl [x] (+ x x))
     (fn f [] (var t 1) (repeat i in 70 (set t (dbl t))) t)
     (f)""",
  """(fn inv [x] (// 7 x))
     (fn f [] (var t 0) (repeat i in 4 (set t (+ t (inv (- 2 i))))) t)
     (f)""",
  """(fn bump [x] (if (> x 3) (return 10)) (+ x 1))
     (fn f [] (var t 0) (while (< t 10) (set t (bump t))) t)
     (f)""",
  """(fn id [x] x)
     (fn f [n] (var t 0) (var i 0) (while (< i n) (set t (+ t (id i))) (set i (+ i 1))) t)
     (f 50)""",
  # A float argument, a callee that is rebound mid-loop, and a nested loop.
  """(fn add1 [x] (+ x 1))
     (fn f [] (var t 0) (repeat i in 5 (set t (add1 (+ t 0.5)))) t)
     (f)""",
  """(fn a [x] (+ x 1)) (fn b [x] (+ x 100))
     (var g a) (var t 0)
     (repeat i in 6 (if (== i 3) (set g b)) (set t (g t)))
     t""",
  """(fn add1 [x] (+ x 1))
     (fn f [] (var t 0) (repeat i in 10 (repeat j in 10 (set t (add1 t)))) t)
     (f)""",
  """(fn mix [a b] (let c (* a 2)) (+ c b))
     (fn f [n] (var t 0) (repeat i in n (set t (mix i t))) t) (f 50)""",
  """(fn mix [a b] (let c (* a 2)) (+ c b))
     (fn f [n] (var t 0) (repeat i in n (set t (mix i t))) t) (f 5000)""",
  # A callee held two scopes up, one passed in and one held in a list.
  """(fn add1 [x] (+ x 1))
     (fn outer [] (fn inner [n] (var t 0) (repeat i in n (set t (add1 t))) t) (inner 30))
     (outer)""",
  """(fn add1 [x] (+ x 1))
     (fn f [g n] (var t 0) (repeat i in n (set t (g t))) t)
     [(f add1 40) (f (fn [x] (* x 2)) 3)]""",
  """(fn add1 [x] (+ x 1)) (fn sub1 [x] (- x 1))
     (fn f [fs n] (var t 0) (repeat i in n (set t ((fs/0) t)) (set t ((fs/1) t))) t)
     (f [(fn [] add1) (fn [] sub1)] 20)""",
  """(fn add3 [a b c] (+ a (+ b c)))
     (fn f [n] (var t 0) (repeat i in n (set t (add3 t i 1))) t) (f 40)""",
  """(fn zero [] 0) (fn f [n] (var t 0) (repeat i in n (set t (+ t (zero)))) t)
     (f 40)""",
  # The general call: three and four arguments, typed ones, a named argument.
  """(fn u3 [a b c] (+ a (+ b c)))
     (fn f [n] (var t 0) (repeat i in n (set t (+ t (u3 i 1 2)))) t) (f 60)""",
  """(fn u4 [a b c d] (let e (* a d)) (+ e (+ b c)))
     (fn f [n] (var t 0) (repeat i in n (set t (+ t (u4 i 1 2 3)))) t) (f 60)""",
  """(fn t3 [a : Int b : Int c : Int] : Int (+ a (+ b c)))
     (fn f [n] (var t 0) (repeat i in n (set t (+ t (t3 i 1 2)))) t) (f 60)""",
  """(fn t3 [a : Int b : Int c : Int] : Int (+ a (+ b c)))
     (fn f [] (var t 0) (repeat i in 3 (set t (+ t (t3 i 1.5 2)))) t) (f)""",
  """(fn k3 [a b c ^k] (+ a (+ b (+ c k))))
     (fn f [n] (var t 0) (repeat i in n (set t (+ t (k3 i 1 2 ^k 7)))) t) (f 20)""",
  """(fn u3 [a b c] (+ a (+ b c)))
     (fn f [] (var t 0) (repeat i in 70 (set t (u3 t t 1))) t) (f)""",
  # Typed arithmetic compiled to a native op: add, subtract, multiply, an
  # overflowing add and multiply, a Float argument, a mismatched annotation.
  """(fn add [a : Int b : Int] : Int (+ a b))
     (fn f [n] (var t 0) (repeat i in n (set t (add t i))) t) (f 200)""",
  """(fn sub [a : Int b : Int] : Int (- a b))
     (fn f [n] (var t 0) (repeat i in n (set t (sub t i))) t) (f 200)""",
  """(fn mul [a : Int b : Int] : Int (* a b))
     (fn f [] (var t 3) (repeat i in 40 (set t (mul t 3))) t) (f)""",
  """(fn add [a : Int b : Int] : Int (+ a b))
     (fn f [] (var t 1) (repeat i in 60 (set t (add t t))) t) (f)""",
  """(fn add [a : Int b : Int] : Int (+ a b))
     (fn f [] (var t 0) (repeat i in 3 (set t (add t (if (== i 1) 1.5 else 2)))) t)
     (f)""",
  """(fn add [a : Float b : Float] : Float (+ a b))
     (fn f [] (var t 0.5) (repeat i in 5 (set t (add t 1.25))) t) (f)""",
  """(fn zero [] 7) (fn f [n] (var t 0) (repeat i in n (set t (+ t (zero)))) t)
     (f 100)""",
  """(fn pick [a b] (if (> a b) a else b))
     (fn f [n] (var t 0) (repeat i in n (set t (+ t (pick i 25)))) t) (f 50)""",
  """(fn big [x] (* x 1000000007))
     (fn f [] (var t 3) (repeat i in 8 (set t (big t))) t) (f)""",
  """(fn show [x] x) (fn f [] (var t nil) (repeat i in 3 (set t (show "s"))) t) (f)""",
  """(fn typed [x : Int] : Int (+ x 1))
     (fn f [n] (var t 0) (repeat i in n (set t (typed t))) t) (f 100)""",
  """(fn typed [x : Int] : Int (+ x 1))
     (fn f [] (var t 0) (repeat i in 3 (set t (typed (if (== i 1) 1.5 else t)))) t)
     (f)""",
  """(fn make [k] (fn [x] (+ x k)))
     (fn f [n] (var g (make 3)) (var t 0) (repeat i in n (set t (g t))) t)
     (f 100)""",
  fieldReadLoop,
  indexLoop,
  managedForLoop,
  inlineCallLoop,
  selectedClosureLoop,
  closureBodyLoop,
  builtinSendLoop,
  groupedRowsLoop,
  # A different read key must not be replaced by the write key.
  """(fn f [rows] (let m {^a 10 ^b 100})
       (for r in rows (m .put r/to (+ (?? (m .get r/from) 0) r/value))) m)
     (f [{^from "a" ^to "b" ^value 2} {^from "b" ^to "a" ^value 3}])""",
  # The first hit is a small Int, then overflow and a float need full arithmetic.
  """(fn f [rows] (let m {^a 140737488355325 ^b 2})
       (for r in rows (m .put r/k (+ (?? (m .get r/k) 0) r/v))) m)
     (f [{^k "a" ^v 1} {^k "a" ^v 2} {^k "b" ^v 0.5}])""",
  nestedSendLoop,
  countWordsLoop,
  adjustFieldsLoop,
  """(fn f [m] (for k in ["a" "a" "b"]
       (m .put k (+ (?? (m .get k) 0) 1))) m)
     (f {^a 140737488355326 ^b false})""",
  """(fn f [m] (for k in ["a" "b" "c"]
       (m .put k (+ (?? (m .get "a") 0) 1))) m)
     (f {^a 1 ^b 10 ^c 20})""",
  mapLiteralLoop,
  absentCallLoop,
  partialContinueLoop,
  partialBreakLoop,
  partialFrameLoop,
  partialMathLoop,
]

const forRangeKernel = """(fn f [n] (var total 0)
  (for i in ($range 0 n) (set total (+ total i))) total) (f 1000)"""

proc resumeOutcome(source: string): string =
  ## `fastLoopOutcome` with partial fast regions switched on.
  let saved = fastLoopResumeEnabled
  fastLoopResumeEnabled = true
  try:
    result = fastLoopOutcome(source, true)
  finally:
    fastLoopResumeEnabled = saved

proc inlineForOutcome(source: string, inline: bool): string =
  ## What `source` prints, or the message it fails with, when eligible `for`
  ## loops compile inline (`inline`) or as one frame per item. The fastLoop
  ## switches cannot show this difference: both settings compile inline.
  let saved = inlineForEnabled
  inlineForEnabled = inline
  try:
    result = fastLoopOutcome(source, true)
  finally:
    inlineForEnabled = saved

const inlineForPrograms = [
  # A return out of one loop, of nested ones, of a call's operands, through an
  # `ensure`, to a declared type, and by a tail call.
  """(fn f [xs k] (for x in xs (if (> x k) (return x))) -1)
     [(f [1 5 9] 4) (f [1 5 9] 10) (f [] 0) (f [7] 0)]""",
  """(fn f [k] (for x in [1 2 3] (for y in ($range 0 x) (repeat i in 2
       (if (== (+ x y i) k) (return [x y i]))))) (return))
     [(f 1) (f 3) (f 6) (f 60) (+ 1 (?? (f 60) 5))]""",
  """(fn f [xs] : Int (for x in xs (if x (return x))) 0)
     [(f [nil 4]) (f [nil]) (try (f ["a"]) catch Throwable "failed")]""",
  # The same from a body that needs the frame loop anyway.
  """(fn f [xs] : Int (for x in xs (let g (fn [] x)) (return x)) 0)
     [(f [4]) (f []) (try (f ["a"]) catch Throwable "failed")]""",
  """(fn f [log] (try (for x in [1 2] (log .push x) (return x)) ensure (log .push "end")) 9)
     (let log []) [(f log) log]""",
  """(fn down [n] (for x in [1] (if (== n 0) (return "end")) (return (down (- n 1))))) (down 3000)""",
  """(fn f [] : Nil (for x in [1 2 3] (if (== x 2) (return)))) (f)""",
  """(fn g [a b] [a b]) (fn f [xs] (g 1 (do (for x in xs (if (> x 1) (return x))) 5))) [(f [1]) (f [1 2])]""",
  # Sends to what an expression gives, and calls with named arguments.
  """(type P ^props {^x Int} (message up [n] (P ^x (+ self/x n))) (message get [] self/x))
     (fn f [n] (var p (P ^x 0)) (let all []) (for i in ($range 0 n)
       (set p ((p .up i) .up 1)) (all .push (P ^x (* ((P ^x i) .get) 2)))) [p all]) (f 4)""",
  """(type P ^props {^x Int}) (fn f [xs] (let out []) (for x in xs (out .push (P ^x x))) out)
     [(f [1 2]) (try (f [1 "a"]) catch Throwable "failed")]""",
  """(fn g [a ^k = 1] (* a k)) (fn f [xs] (var t 0) (for x in xs (set t (+ t (g x ^k t) (g 1)))) t) (f [1 2 3])""",
  """(fn m! [^k x] [k x]) (fn f [] (let out []) (for i in [1 2] (out .push (m! i ^k (+ i 1)))) out) (f)""",
  # Mutating the iterated List: the loop walks its snapshot.
  """(fn f [] (let xs [1 2]) (var n 0)
       (for x in xs (xs .push x) (set n (+ n 1))) [n xs]) (f)""",
  # A failure inside a call, a send to nil, a typed store, a bad Map key.
  """(fn boom [x] (fail "boom")) (fn f [xs] (for x in xs (boom x))) (f [1])""",
  """(fn f [xs] (for x in xs (x .push 1))) (f [[] nil])""",
  """(fn f [] (var t : Int 0) (for x in [1 2 "a"] (set t x)) t) (f)""",
  """(fn f [m] (for x in [1 2] (m .put x 1))) (f {})""",
  # Body locals start each item undefined; closures made by a call keep
  # their own capture.
  """(fn f [] (var t 0) (for x in [1 2 3] (var y x) (set y (+ y 1))
       (set t (+ t y))) t) (f)""",
  """(fn make [k] (fn [x] (+ x k)))
     (fn f [] (let fs []) (for x in [1 2 3] (fs .push (make x)))
       (var t 0) (for g in fs (set t (+ t (g 10)))) t) (f)""",
  # Ranges, nested inline loops and a destructuring inner frame loop.
  """(fn f [n] (var t 0) (for i in ($range 0 n) (set t (+ t ($size [i])))) t)
     (f 5)""",
  """(fn f [rows] (var t 0)
       (for r in rows (for [a b] in r (set t (+ t a b)))) t)
     (f [[[1 2] [3 4]] [[5 6]]])""",
  """(fn f [rows] (var t 0) (for r in rows (for v in r (set t (+ t v)))) t)
     (f [[1 2] [3 4]])""",
  # break and continue from an inline body that calls.
  """(fn f [xs] (var t 0) (for x in xs (if (== ($size x) 2) (continue))
       (if (== ($size x) 3) (break)) (set t (+ t ($size x)))) t)
     (f [[1] [2 3] [4] [5 6 7] [8]])""",
]

const storeAndMessagePrograms = [
  # Plain stores: typed, untyped and Map targets, nested and dynamic paths.
  """(type P ^props {^x Int ^y Any})
(fn f [n] (let p (P ^x 0 ^y 0)) (let m {^a 0 ^in [{^v 0}]}) (let k "dyn")
  (repeat i in n (set p/x i) (set p/y (* i 2)) (set m/a i)
    (set m/in/0/v i) (set m/%k i))
  [p/x p/y m/a m/in/0/v m/dyn])
(f 20)""",
  # A value the field refuses part-way, after earlier stores took.
  """(type P ^props {^x Int})
(let p (P ^x 0))
(fn f [vs] (for v in vs (set p/x v)))
(let got (try (f [1 2 true 4]) catch Error "refused"))
[got p/x]""",
  # Undeclared field, immutable Map, missing parent.
  """(type P ^props {^x Int})
(fn f [n] (let p (P ^x 0)) (repeat i in n (set p/zz i))) (f 3)""",
  """(fn f [n] (let m {^a {^b 1}}) (repeat i in n (set m/c/b i))) (f 3)""",
  # Managed values and a big Int leave the loop and still arrive.
  """(fn f [vs] (let m {^a 0}) (let seen [])
  (for v in vs (set m/a v) (seen .push m/a)) seen)
(f [1 "s" 2.5 [1] nil 4611686018427387904 7])""",
  # Messages: a store, a read, arguments, and a typed parameter.
  """(type C ^props {^n Int}
  (message inc [d] (set self/n (+ self/n d)))
  (message add [d : Int] (set self/n (+ self/n d)))
  (message value [] self/n))
(fn f [n] (let c (C ^n 0)) (var t 0)
  (repeat i in n (c .inc i) (c .add 1) (set t (+ t (c .value))))
  [c/n t])
(f 50)""",
  # The message's own miss, after calls that wrote: never applied twice.
  """(type C ^props {^n Any}
  (message inc [d] (set self/n (+ self/n d))))
(fn f [ds] (let c (C ^n 0)) (for d in ds (c .inc d)) c/n)
[(f [1 2 0.5 3]) (f [1 4611686018427387903 1]) (f [140737488355327 1 1])]""",
  # Two stores in one body, a store then arithmetic, a store in a branch.
  """(type C ^props {^a Int ^b Int}
  (message both [d] (set self/a (+ self/a d)) (set self/b (+ self/b self/a)))
  (message then [d] (set self/a (+ self/a d)) (+ self/a d))
  (message pick [d] (if (> d 2) (set self/a d) else (set self/b d))))
(fn f [n] (let c (C ^a 0 ^b 0)) (var t 0)
  (repeat i in n (c .both i) (set t (+ t (c .then i))) (c .pick i))
  [c/a c/b t])
(f 12)""",
  # One site, two types and an inherited message.
  """(type A ^props {^n Int} (message bump [d] (set self/n (+ self/n d))))
(type B ^is A)
(type D ^props {^n Int} (message bump [d] (set self/n (- self/n d))))
(fn f [xs k] (repeat i in k (for x in xs (x .bump 1))))
(let a (A ^n 0)) (let b (B ^n 0)) (let d (D ^n 0))
(f [a b d] 10) [a/n b/n d/n]""",
  # A missing message, and a body that fails after stores by earlier calls.
  """(type C ^props {^n Int}) (fn f [n] (let c (C ^n 0)) (repeat i in n (c .nope i))) (f 3)""",
  """(type C ^props {^n Int} (message put_it [v] (set self/n v)))
(let c (C ^n 0))
(fn f [vs] (for v in vs (c .put_it v)))
(let got (try (f [1 2 "x" 9]) catch Error "refused")) [got c/n]""",
  # Field-reading accessors, including a field that holds a function.
  """(fn items_of [s] s/items) (fn call_of [s] s/run)
(fn f [n s] (var t 0) (let m {})
  (repeat i in n (m .put "last" (items_of s)) (set t (+ t ((call_of s) i))))
  [t m/last])
(f 5 {^items [1 2] ^run (fn [x] (+ x 1))})""",
  # Nested reads through Lists and Maps, present and absent.
  """(fn f [n d] (var t 0) (repeat i in n (set t (+ t d/child/0/field))) t)
(f 5 {^child [{^field 7}]})""",
  """(fn f [n d] (var t []) (repeat i in n (t .push d/child/3/field)) t)
(f 3 {^child [{^field 7}]})""",
  # `+` of several operands: small, mixed, overflowing, and rebound.
  """(fn f [vs] (var t 0) (for v in vs (set t (+ t v 1 2))) t)
[(f [1 2 3]) (f [1 2.5]) (f [140737488355326 1]) (f [4611686018427387903 5])]""",
  """(fn f [vs] (var t 0) (for v in vs (set t (+ t v 1))) t) (f [1 "a"])""",
  """(fn f [n + ] (var t 0) (repeat i in n (set t (+ t i 1))) t)
(f 4 (fn [a b c] (- (- a b) c)))"""]

suite "fastLoop":
  setup:
    # These programs measure `fastLoop`; the JIT would run some of them whole.
    let jitWasEnabled = jitEnabled
    jitEnabled = false
  teardown:
    jitEnabled = jitWasEnabled

  test "stores, messages and path reads match runLoop":
    for source in storeAndMessagePrograms:
      checkpoint source
      check fastLoopOutcome(source, true) == fastLoopOutcome(source, false)

  when defined(geneFastLoopTests):
    test "field stores and small messages complete in fastLoop":
      fastLoopPathStores = 0
      check fastLoopOutcome("""(type P ^props {^x Int ^y Any})
(fn f [n] (let p (P ^x 0 ^y 0)) (let m {^a 0 ^in [{^v 0}]})
  (repeat i in n (set p/x i) (set p/y (+ i p/x 1)) (set m/a i) (set m/in/0/v i))
  [p/x p/y m/a m/in/0/v])
(f 20)""", true) == "[19 39 19 19]"
      check fastLoopPathStores >= 80
      fastLoopInlineCalls = 0
      check fastLoopOutcome(storeAndMessagePrograms[5], true) == "[1275 22100]"
      check fastLoopInlineCalls >= 150

  test "selected closures use the current capture and preserve arithmetic exits":
    let saved = smallIntClosuresEnabled
    try:
      for source in [selectedClosureLoop,
          """(fn make [k] (fn [x] (* (+ x k) k)))
             (fn f [hs] (let results [])
               (for i in [0 1 2 0] (let h hs/%i) (results .push (h 2))) results)
             (f [(make 3) (make 140737488355327) (make 0.5)])""",
          """(fn make [k] (fn [x] (// x k)))
             (fn f [hs] (for i in [0 1] (let h hs/%i) (h 5)))
             (f [(make 3) (make 0)])"""]:
        smallIntClosuresEnabled = false
        let baseline = fastLoopOutcome(source, false)
        smallIntClosuresEnabled = true
        check fastLoopOutcome(source, true) == baseline
    finally:
      smallIntClosuresEnabled = saved

  test "temporary lists can be snapshots but mutable aliases still copy":
    let xs = newList(@[newInt(1)])
    check xs.listIsPrivateSnapshot
    let owner = newList(@[xs])
    check not xs.listIsPrivateSnapshot
    check owner.listItems.len == 1
    let source = """(fn f [xs] (let alias xs) (let seen [])
      (for x in xs (seen .push x) (set alias/1 99)) [seen xs]) (f [1 2])"""
    check fastLoopOutcome(source, true) == "[[1 2] [1 99]]"

  test "integer map adjustments preserve proofs on a miss and retire them on a hit":
    let m = newMap()
    let key = internStr("count")
    m.putMapEntryByKey(key, newInt(140737488355327'i64))
    m.stampTypeProof(1)
    var updated: Value
    check not m.tryAdjustMapInt(key.bits, newInt(1), false, updated)
    check m.typeProofHit(1)
    check m.tryAdjustMapInt(key.bits, newInt(1), true, updated)
    check not m.typeProofHit(1)
    check updated.intVal == 140737488355326'i64
    check m.mapEntries.getByKeyBits(key.bits).intVal == updated.intVal
    check not newMap(immutable = true).tryAdjustMapInt(key.bits, newInt(1), false, updated)

  test "field arithmetic falls back on mismatched keys, overflow and floats":
    let source = """(fn f [m]
      (repeat i in 3
        (m .put "x" (+ m/y 1))
        (m .put "y" (+ m/y 1))
        (m .put "z" (+ m/z 1)))
      [m/x m/y m/z])
    (f {^x 0 ^y 140737488355326 ^z 0.5})"""
    check fastLoopOutcome(source, false) == "[140737488355329 140737488355329 3.5]"

  test "every program gives the same result with fastLoop on and off":
    for source in fastLoopPrograms:
      checkpoint source
      check fastLoopOutcome(source, true) == fastLoopOutcome(source, false)

  test "every program gives the same result with partial regions on":
    for source in fastLoopPrograms:
      checkpoint source
      check resumeOutcome(source) == fastLoopOutcome(source, false)

  test "inline for loops give the same results as frame loops":
    for source in fastLoopPrograms:
      checkpoint source
      check inlineForOutcome(source, true) == inlineForOutcome(source, false)
    for source in inlineForPrograms:
      checkpoint source
      check inlineForOutcome(source, true) == inlineForOutcome(source, false)

  test "a return from a frame loop's body is checked against the result type":
    check inlineForOutcome("""(fn f [xs] : Int (for x in xs (let g (fn [] x)) (return x)) 0)
      [(f [4]) (try (f ["a"]) catch Throwable "failed")]""", true) == "[4 \"failed\"]"

  test "the inline-for switch selects the frame loop":
    let source = "(fn total [xs] (var t []) (for x in xs (t .push x)) t)"
    check compileSource(source).disassemble().contains("opForInlineBegin")
    let saved = inlineForEnabled
    inlineForEnabled = false
    try:
      check not compileSource(source).disassemble().contains("opForInlineBegin")
    finally:
      inlineForEnabled = saved

  when defined(geneFastLoopTests):
    test "the kernels run in fastLoop when it is on, and not when it is off":
      var before = fastLoopRuns
      discard fastLoopOutcome(fastLoopPrograms[0], true)
      discard fastLoopOutcome(fastLoopPrograms[1], true)
      discard fastLoopOutcome(forRangeKernel, true)
      check fastLoopRuns >= before + 3
      before = fastLoopRuns
      discard fastLoopOutcome(fastLoopPrograms[0], false)
      check fastLoopRuns == before

    test "matching stores to a typed scalar slot run inside fastLoop":
      let source = """(fn f [n] (let seed 0.0) (var value : F64 seed) (var i 0)
        (while (< i n) (set value (+ value 1.5)) (set i (+ i 1))) value)
        (f 100)"""
      let before = fastLoopTypedStores
      check fastLoopOutcome(source, true) == "150.0"
      check fastLoopTypedStores >= before + 100
      check fastLoopOutcome(source, false) == "150.0"

    test "zero-argument calls through local slots run inside fastLoop":
      let source = """(var step (fn [] 7))
        (var i 0) (var total 0)
        (while (< i 100)
          (set total (+ total (step)))
          (set i (+ i 1)))
        total"""
      let runs = fastLoopRuns
      let inlined = fastLoopInlineCalls
      check fastLoopOutcome(source, true) == "700"
      check fastLoopRuns == runs + 1
      check fastLoopInlineCalls == inlined + 100
      check fastLoopOutcome(source, false) == "700"

    test "calls run inside fastLoop, and a loop that cannot is demoted":
      # A scopeless leaf runs in place, without a frame.
      let leaf = """(fn add1 [x] (+ x 1))
        (fn f [n] (var t 0) (repeat i in n (set t (add1 t))) t) (f 1000)"""
      var runs = fastLoopRuns
      var inlined = fastLoopInlineCalls
      check fastLoopOutcome(leaf, true) == "1000"
      check fastLoopRuns == runs + 1           # one entry for the whole loop
      check fastLoopInlineCalls == inlined + 1000
      runs = fastLoopRuns
      inlined = fastLoopInlineCalls
      check fastLoopOutcome(leaf, false) == "1000"
      check fastLoopRuns == runs
      check fastLoopInlineCalls == inlined
      # Two arguments and a local of the callee's own.
      let two = """(fn mix [a b] (let c (* a 2)) (+ c b))
        (fn f [n] (var t 0) (repeat i in n (set t (mix i t))) t) (f 50)"""
      inlined = fastLoopInlineCalls
      check fastLoopOutcome(two, true) == fastLoopOutcome(two, false)
      check fastLoopInlineCalls >= inlined + 50
      # A closure over a captured Int is answered by trySmallIntClosure.
      let closure = """(fn make [k] (fn [x] (+ x k)))
        (fn f [n] (var g (make 3)) (var t 0) (repeat i in n (set t (g t))) t)
        (f 100)"""
      let attempts = smallIntClosureAttempts
      check fastLoopOutcome(closure, true) == "300"
      check smallIntClosureAttempts >= attempts + 100
      let selectedAttempts = smallIntClosureAttempts
      check fastLoopOutcome(selectedClosureLoop, true) == "83"
      check smallIntClosureAttempts == selectedAttempts + 5
      # `bump` branches and returns early, so no scopeless body: the first
      # entry misses, and the loop is not entered again.
      let miss = """(fn bump [x] (if (> x 3) (return 10)) (+ x 1))
        (fn f [] (var t 0) (while (< t 10) (set t (bump t))) t)
        [(f) (f) (f)]"""
      runs = fastLoopRuns
      check fastLoopOutcome(miss, true) == "[10 10 10]"
      check fastLoopRuns <= runs + 1

    test "mirrored loops complete slot writes in fastLoop":
      for source in [
        "(var total 0) (repeat i in 100 (set total (+ total i))) total",
        """(ns totals
             (var total 0)
             (repeat i in 100 (set total (+ total i))))
           totals/total"""
      ]:
        let before = fastLoopMirroredWrites
        check fastLoopOutcome(source, true) == "4950"
        check fastLoopMirroredWrites >= before + 100
        check fastLoopOutcome(source, false) == "4950"

    test "field reads, list indexes and managed items complete in fastLoop":
      var before = fastLoopIterations
      check fastLoopOutcome(fieldReadLoop, true) ==
        fastLoopOutcome(fieldReadLoop, false)
      check fastLoopIterations >= before + 10
      before = fastLoopIterations
      check fastLoopOutcome(indexLoop, true) ==
        fastLoopOutcome(indexLoop, false)
      check fastLoopIterations >= before + 4
      before = fastLoopIterations
      check fastLoopOutcome(managedForLoop, true) ==
        fastLoopOutcome(managedForLoop, false)
      check fastLoopIterations >= before + 4

    test "a loop with calls and body locals completes in fastLoop":
      let before = fastLoopIterations
      check fastLoopOutcome(inlineCallLoop, true) ==
        fastLoopOutcome(inlineCallLoop, false)
      check fastLoopIterations >= before + 5

    test "builtin List and Map sends finish inside fastLoop":
      var before = fastLoopNativeCalls
      check fastLoopOutcome(builtinSendLoop, true) ==
        fastLoopOutcome(builtinSendLoop, false)
      check fastLoopNativeCalls >= before + 6
      before = fastLoopNativeCalls
      check fastLoopOutcome(nestedSendLoop, true) ==
        fastLoopOutcome(nestedSendLoop, false)
      check fastLoopNativeCalls >= before + 8

    when not (compileOption("threads") and defined(gcAtomicArc)):
      test "grouped field updates fuse only for existing integer totals":
        let counts = fusedMapCounts
        check fastLoopOutcome(groupedRowsLoop, true) == "[6 9]"
        check fusedMapCounts == counts + 2

      test "cached count and field arithmetic hit their guarded paths":
        let counts = fusedMapCounts
        check fastLoopOutcome(countWordsLoop, true) == "[4 11 2 1]"
        check fusedMapCounts > counts
        let updates = fusedMapFieldUpdates
        check fastLoopOutcome(adjustFieldsLoop, false) == "[6 3]"
        check fusedMapFieldUpdates == updates + 4

    test "ineligible sends and immutable stores keep runLoop's errors":
      for source in [
        """(fn f [] (let xs #[1 2]) (for x in [3 4] (xs .push x)) xs) (f)""",
        """(fn f [] (let m {}) (var t 0) (for x in [1] (set t (m .get 100))) t) (f)""",
        """(fn f [] (let m #{^a 1}) (for x in [2] (m .put "a" x)) m) (f)"""
      ]:
        check fastLoopOutcome(source, true) == fastLoopOutcome(source, false)

    test "inlined map literals and path calls keep their values":
      check fastLoopOutcome(mapLiteralLoop, true) == "6"
      check fastLoopOutcome(absentCallLoop, true) == "1"

    test "partial regions keep loop control, values and the switch":
      # Partial regions are opt-in; the switch is off by default.
      check not fastLoopResumeEnabled
      let saved = fastLoopResumeEnabled
      fastLoopResumeEnabled = true
      try:
        let before = fastLoopIterations
        check fastLoopOutcome(absentCallLoop, true) == "1"
        check fastLoopIterations >= before + 3
        check fastLoopOutcome(partialContinueLoop, true) == "1"
        check fastLoopOutcome(partialBreakLoop, true) == "3"
        check fastLoopOutcome(partialFrameLoop, true) == "15"
        check fastLoopOutcome(partialMathLoop, true) == "24"
      finally:
        fastLoopResumeEnabled = saved
      # Off, the same loops run in runLoop with the same results.
      let before = fastLoopIterations
      check fastLoopOutcome(absentCallLoop, true) == "1"
      check fastLoopIterations == before
      check fastLoopOutcome(partialMathLoop, true) == "24"

    test "field reads and list index misses keep runLoop's behavior":
      let undeclared = """(type P ^props {^x Int})
        (fn f [p] (var t 0) (repeat i in 2 (set t p/y)) t) (f (P ^x 1))"""
      check fastLoopOutcome(undeclared, true) ==
        fastLoopOutcome(undeclared, false)
      let zeroTrip = """(type P ^props {^x Int})
        (fn f [p] (var t 0) (repeat i in 0 (set t p/y)) t) (f (P ^x 1))"""
      check fastLoopOutcome(zeroTrip, true) == "0"
      check fastLoopOutcome(zeroTrip, false) == "0"
      let indexMiss = """(fn f [xs] (var t 0)
        (repeat i in 2 (set t (+ t xs/%i))) t) (f [1])"""
      check fastLoopOutcome(indexMiss, true) ==
        fastLoopOutcome(indexMiss, false)

  test "a verified loop is trusted, and a malformed one keeps its guards":
    # fastLoopJumps holds one verdict per opLoopEnter: 3 for a loop with a call,
    # 4 for one whose indexes and jump targets were all proved in range, 1 for
    # a plain loop that could not be proved.
    proc verdicts(chunk: Chunk): seq[uint8] =
      for fn in chunk.functions:
        for v in fn.chunk.fastLoopJumps:
          if v != 0: result.add v
    let plain = compileSource(
      "(fn f [n] (var t 0) (repeat i in n (set t (+ t 1))) t) (f 10)")
    check run(plain, newGlobalScope()).print() == "10"
    check verdicts(plain) == @[4'u8]
    let calling = compileSource(
      "(fn g [x] (+ x 1)) (fn f [n] (var t 0) (repeat i in n (set t (g t))) t) " &
      "(f 10)")
    check run(calling, newGlobalScope()).print() == "10"
    check 3'u8 in verdicts(calling)
    # What the verifier accepts, and what it refuses. A damaged chunk is never
    # run: with panics on, an index past a table ends the process.
    proc loopOf(source: string): tuple[chunk: Chunk, first, last: int] =
      let compiled = compileSource(source)
      result.chunk = compiled.functions[0].chunk
      for i, inst in result.chunk.instructions:
        if inst.op == opLoopEnter:
          result.first = i + 1
          result.last = inst.intArg
    let source = "(fn f [n] (var t 0) (repeat i in n (set t (+ t 1))) t) (f 10)"
    var good = loopOf(source)
    check fastLoopVerified(good.chunk, good.first, good.last)
    proc damaged(change: proc (body: Chunk, first, last: int)): bool =
      var loop = loopOf(source)
      change(loop.chunk, loop.first, loop.last)
      fastLoopVerified(loop.chunk, loop.first, loop.last)
    template firstIn(body: Chunk, first, last: int, wanted: OpCode): int =
      var found = -1
      for i in first ..< last:
        if body.instructions[i].op == wanted and found < 0: found = i
      found
    check not damaged(proc (b: Chunk, first, last: int) =
      b.instructions[firstIn(b, first, last, opPushConst)].intArg =
        b.constants.len)
    check not damaged(proc (b: Chunk, first, last: int) =
      b.instructions[firstIn(b, first, last, opJump)].intArg =
        b.instructions.len)
    check not damaged(proc (b: Chunk, first, last: int) =
      b.instructions[firstIn(b, first, last, opJump)].intArg = first - 1)
    check not damaged(proc (b: Chunk, first, last: int) =
      b.instructions[firstIn(b, first, last, opSetLocalPop) + 1].op = opNoop)
    check not damaged(proc (b: Chunk, first, last: int) =
      b.instructions[firstIn(b, first, last, opCompareLocalsJumpIfFalse) + 3]
        .intArg = last + 5)
    check not damaged(proc (b: Chunk, first, last: int) =
      b.instructions[last].op = opJump)       # the loop no longer ends at `last`
    check not fastLoopVerified(good.chunk, good.first, good.chunk.instructions.len)
    check not fastLoopVerified(good.chunk, -1, good.last)

  test "the kernels give their known results":
    check fastLoopOutcome(fastLoopPrograms[1], true) == "499500"
    check fastLoopOutcome(fastLoopPrograms[2], true) == "1180591620717411303424"

  test "a loop under a budget still stops at its deadline":
    let outcome = fastLoopOutcome("""
      (let run ($runtime/bind_call ^policy {^timeout_ms 50}
        (fn [] (var i 0) (while true (set i (+ i 1)))) []))
      (run)
    """, true)
    check outcome.startsWith("error: ")
    check "timeout" in outcome.toLowerAscii
