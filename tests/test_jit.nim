import gene/[types, compiler, vm, printer, gir, gir_binary, gir_codec, jit]
import std/[os, random, strutils, tables, unittest]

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
    # The type as well: two failures can share a message.
    result = "error: " & error.msg
    if error.hasErrVal and error.errVal.kind == vkNode:
      result.add " (" & error.errVal.head.print() & ")"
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
  jitWarningSink = proc (text: string) {.gcsafe, raises: [].} = discard
  defer: jitWarningSink = nil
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
  Kind = enum kInt, kFloat, kBool, kStr, kInst
  Gen = object
    r: Rand
    vars: seq[tuple[name: string, kind: Kind, settable: bool]]
    helpers: seq[tuple[name: string, params: seq[Kind], ret: Kind]]
    fresh: int
    data: bool               ## functions take `d`, one of `dataForms`
    marks: bool              ## wrap some statements in `$jit`
    insts: bool              ## make, read and pass instances of the type `I`

const
  intEdges = ["0", "1", "-1", "2", "7", "4095", "4096", "-4096", "65536",
    "140737488355327", "-140737488355328", "3037000500", "-3037000499",
    "99999999999"]
  floatEdges = ["0.0", "1.0", "-1.5", "0.1", "1e300", "-1e300", "1e-300", "3.25"]

  # Around the eight bytes compiled code compares at a time.
  strEdges = ["\"\"", "\"a\"", "\"b\"", "\"é\"", "\"abcdefg\"", "\"abcdefgh\"",
    "\"abcdefgX\"", "\"Xbcdefgh\"", "\"abcdefghi\"", "\"abcdefghijklmnop\"",
    "\"abcdefghijklmnoX\"", "\"abcdefghijklmnopq\"", "\"abcdefghijklmnopX\"",
    "\"abcdefgXijklmnopq\""]
  strArgs = ["($str/repeat \"a\" 1)", "($str/repeat \"\" 3)",
    "($to_str \"abcd\" \"efgh\")", "($to_str \"abcdefgh\" \"ijklmnop\")",
    "($to_str \"abcdefghijklmno\" \"pq\")"]
    ## The same texts, in objects of their own.

const dataForms = [
  # The same names, holding other kinds, other orders, or nothing.
  "{^bi ($buffer I32 [5 -7 70000 2]) ^bf ($buffer F32 [0.5 -2.25]) ^s \"abcdefgh\" ^strs [\"a\" \"abcdefgh\" \"\"] ^ints [3 -1 7 2] ^floats [0.5 -2.0 3.25] ^flags [true false] ^p (P ^x 5 ^y 1.5) ^grid [[1 2] [3 4] [5 6]] ^rows [{^a 1 ^b 2} {^a 5 ^b 3} {^b 4 ^a -9}]}",
  "{^bf ($buffer F64 [1e300 -0.0 3.5]) ^bi ($buffer I32 [-1 2147483647]) ^strs [($to_str \"abcd\" \"efgh\")] ^s ($to_str \"abcdefghijklmno\" \"pq\") ^grid [[9] [8 7] [6]] ^rows [{^a 4 ^c 1} {^a 3} {^a 2 ^c 5}] ^p (P ^y -0.0 ^x -4) ^flags [false] ^floats [1.0 2.0] ^ints [140737488355327 1 2]}",
  "{^bi ($buffer I64 [9223372036854775807 -9223372036854775808 3]) ^bf ($buffer F32 [1.5]) ^s \"\" ^strs [\"é\" \"b\"] ^ints [1 2 3] ^floats [1.0 2.0] ^flags [true false] ^p {^y 2.5 ^x 6} ^grid [[1 2] [3 4] [5]] ^rows [{^a 1 ^b nil} {^b 2 ^a 7} {^a 0}]}",
  "{^bi ($buffer U64 [18446744073709551615 1]) ^bf ($buffer F64 [0.1]) ^s 5 ^strs [\"a\" 1] ^ints [1 2.5 3] ^floats [1.0 2] ^flags [nil true] ^p (Q ^z 0 ^y 2.0 ^x 3) ^grid [[1 2.0] [3 4]] ^rows [{^a 1.5}]}",
  "{^bi ($buffer U8 []) ^bf ($buffer F32 []) ^s \"a\" ^strs [] ^ints [] ^floats [] ^flags [] ^p {^x 1 ^y 2.0} ^grid [] ^rows []}",
  "{^bi [1 2] ^bf ($buffer I8 [-5]) ^s nil ^strs [nil] ^ints [100000000000000000000 1] ^floats [1.0] ^flags [true] ^p nil ^grid [[] [1]] ^rows [{}] }"]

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
  of kStr: g.r.sample(strEdges)
  of kInst: "(I ^x " & g.leaf(kInt) & " ^y " & g.leaf(kFloat) & ")"

proc expr(g: var Gen, kind: Kind, depth: int): string =
  if depth <= 0: return g.leaf(kind)
  template sub(k: Kind): string = g.expr(k, depth - 1)
  if g.data and g.r.rand(3) == 0:
    # Some indexes run from the end, and a few past it.
    let n = $g.fresh
    inc g.fresh
    case kind
    of kInt:
      case g.r.rand(13)
      of 11: return "(?? (d/bi .get " & $g.r.rand(-4 .. 4) & ") 6)"
      of 12: return "(d/bi .len)"
      of 13: return "(do (var sum" & n & " 0) (for i" & n & " in ($range 0 (d/bi .len)) (set sum" & n & " (// (+ sum" & n & " (d/bi .get i" & n & ")) 1000003))) sum" & n & ")"
      of 0: return "d/p/x"
      of 9: return "(d/p .sum " & sub(kInt) & ")"
      of 10: return "(+ (d/ints .get 0) (d/ints .size))"
      of 1: return "d/ints/" & $g.r.rand(-2 .. 2)
      of 2: return "($size d/ints)"
      of 3: return "($size d/grid/0)"
      of 4: return "(?? d/rows/" & $g.r.rand(-1 .. 2) & "/b " & sub(kInt) & ")"
      of 5: return "(do (let at" & n & " (// " & sub(kInt) & " 3)) (let row" & n & " d/rows/0) (+ row" & n & "/a (?? d/ints/%at" & n & " 6)))"
      of 6: return "(do (let at" & n & " (// " & sub(kInt) & " 3)) d/grid/%at" & n & "/0)"
      of 7: return "(do (var sum" & n & " 0) (for item" & n & " in d/ints (set sum" & n & " (+ sum" & n & " item" & n & "))) (// sum" & n & " 1000003))"
      else: return "(do (var sum" & n & " 0) (for line" & n & " in d/grid (for item" & n & " in line" & n & " (if (> item" & n & " 5) (break)) (set sum" & n & " (+ sum" & n & " item" & n & ")))) sum" & n & ")"
    of kFloat:
      return g.r.sample(["d/p/y", "(d/p .scaled)", "d/floats/0", "d/floats/-1", "(+ d/p/y d/floats/0)",
        "(d/bf .get 0)", "(d/bf .get -1)", "($math/sqrt d/p/y)"])
    of kBool:
      return g.r.sample(["d/flags/0", "(! d/flags/-1)", "(== d/p nil)",
        "(== d/rows/0/b nil)", "(if d/rows/0/b true else false)",
        "(== d/s d/strs/-1)", "(!= d/s nil)"])
    of kStr:
      return g.r.sample(["d/s", "d/strs/0", "(d/strs .get -1)", "(?? d/nothing d/s)"])
    of kInst: discard
  if g.helpers.len > 0 and g.r.rand(7) == 0:
    let helper = g.r.sample(g.helpers)
    if helper.ret == kind:
      result = "(" & helper.name
      for p in helper.params: result.add " " & sub(p)
      if g.data: result.add " d"
      return result & ")"
  if g.insts and kind in {kInt, kFloat} and g.r.rand(4) == 0:
    let field = if kind == kInt: "x" else: "y"
    var names: seq[string]
    for v in g.vars:
      if v.kind == kInst: names.add v.name
    if names.len > 0 and g.r.rand(1) == 0:
      return g.r.sample(names) & "/" & field
    return "(" & sub(kInst) & " ." & field & "_of)"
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
    if g.r.rand(7) == 0:
      return "($math/" & g.r.sample(["floor", "sqrt"]) & " (+ " & sub(kFloat) & " 0.0))"
    if g.r.rand(9) == 0: return "(/ " & sub(kFloat) & " " & sub(kFloat) & ")"
    "(" & g.r.sample(["+", "-", "*"]) & " " &
      (if mixed == 0: sub(kInt) else: sub(kFloat)) & " " &
      (if mixed == 1: sub(kInt) else: sub(kFloat)) & ")"
  of kInst:
    case g.r.rand(4)
    of 0: "(I ^x " & sub(kInt) & " ^y " & sub(kFloat) & ")"
    of 1: "(I ^y " & sub(kFloat) & " ^x " & sub(kInt) & ")"
    of 2: "(" & sub(kInst) & " .plus " & sub(kInst) & ")"
    of 3: "(pair (// " & sub(kInt) & " 4096) " & sub(kFloat) & ")"
    else: g.leaf(kInst)
  of kStr: "(if " & sub(kBool) & " " & g.leaf(kStr) & " else " & g.leaf(kStr) & ")"
  of kBool:
    if g.r.rand(4) == 0:
      # Now and then against another kind.
      return "(" & g.r.sample(["==", "!="]) & " " & sub(kStr) & " " &
        (if g.r.rand(7) == 0: sub(kInt) else: sub(kStr)) & ")"
    case g.r.rand(5)
    of 0: "(&& " & sub(kBool) & " " & sub(kBool) & ")"
    of 1: "(|| " & sub(kBool) & " " & sub(kBool) & ")"
    of 2: "(! " & sub(kBool) & ")"
    else:
      let left = g.r.sample([kInt, kInt, kFloat])
      let right = g.r.sample([left, left, kInt])
      "(" & g.r.sample(["<", ">", "<=", ">=", "==", "!="]) & " " &
        sub(left) & " " & sub(right) & ")"

proc kinds(g: Gen, some: openArray[Kind]): seq[Kind] =
  result = @some
  if g.insts: result.add [kInst, kInst]

proc body(g: var Gen, depth: int, inLoop: bool): string =
  for _ in 0 .. g.r.rand(1 .. 3):
    let started = result.len
    defer:
      if g.marks and result.len > started and g.r.rand(2) == 0:
        result = result[0 ..< started] & "($jit " &
          result[started .. ^1].strip & ")\n"
    if g.marks and g.insts and g.r.rand(2) == 0:
      # A region that assigns variables around it and gives an instance.
      var sets = ""
      for v in g.vars:
        # An Int may not fit, and an instance made there cannot be assigned.
        if v.settable and v.kind in {kFloat, kBool, kStr} and g.r.rand(3) > 0:
          sets.add "(set " & v.name & " " & g.leaf(v.kind) & ") "
      let name = "v" & $g.fresh
      inc g.fresh
      result.add "(var " & name & " ($jit (do " & sets & "(I ^x " &
        $g.r.rand(9) & " ^y " & g.leaf(kFloat) & "))))\n"
      g.vars.add (name, kInst, true)
      continue
    case g.r.rand(7)
    of 0, 1:
      let kind = g.r.sample(g.kinds([kInt, kInt, kFloat, kBool, kStr]))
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
      if g.data and g.r.rand(5) == 0:
        # Some are past the end, or do not fit.
        result.add(if g.r.rand(2) > 0:
            "(d/bi .set " & $g.r.sample([0, 0, 0, -1, -1, 1, -4]) & " (// " & g.expr(kInt, 2) & " 1000))\n"
          else: "(d/bf .set 0 " & g.expr(kFloat, 2) & ")\n")
      elif inLoop and g.r.rand(2) == 0:
        result.add "(if " & g.expr(kBool, 1) & " (" &
          g.r.sample(["break", "continue"]) & "))\n"
      elif g.r.rand(4) == 0:
        result.add "(if " & g.expr(kBool, 1) & " (return RESULT))\n"
  if result.len == 0: result = "nil\n"

proc function(g: var Gen, name: string, wide: bool): string =
  const names: array[Kind, string] = ["Int", "Float", "Bool", "Str", "I"]
  g.vars = @[]
  g.fresh = 0
  var params: seq[Kind]
  let typed = g.r.rand(1) == 0
  var header = ""
  for i in 0 ..< (if g.r.rand(4) == 0: g.r.rand(5 .. 7) else: g.r.rand(1 .. 4)):
    let kind = g.r.sample(g.kinds([kInt, kInt, kFloat, kBool, kStr]))
    params.add kind
    header.add " p" & $i
    if typed: header.add " : " & names[kind]
    g.vars.add ("p" & $i, kind, true)
  if g.data: header.add " d"
  let ret = g.r.sample(g.kinds([kInt, kInt, kFloat, kFloat, kBool, kStr]))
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
    of kStr: "\"early\""
    of kInst: "(I ^x 3 ^y 0.5)"
  text = text.replace("RESULT", atReturn)
  var final = g.expr(ret, 3)
  if wide and ret in {kInt, kFloat}:
    for i in 0 ..< 24:
      if (i mod 3 == 0) == (ret == kFloat):
        final = "(- " & final & " w" & $i & ")"
  if ret == kInt: final = "(// " & final & " 99999999977)"
  result = "(fn " & (if g.marks and g.r.rand(2) == 0: "^^jit " else: "") &
    name & " [" & header.strip & "]" &
    (if typed: " : " & names[ret] else: "") & "\n" & text & final & ")\n"
  g.helpers.add (name, params, ret)

proc program(seed: int): string =
  ## The three features are independent, so that each meets the others.
  var g = Gen(r: initRand(seed), marks: seed mod 2 == 0,
              data: seed mod 3 == 0, insts: seed div 2 mod 4 == 1)
  if g.insts:
    result.add "(type I ^props {^x Int ^y Float} (message x_of [] self/x) (message y_of [] self/y) " &
      "(message plus [o : I] : I (I ^x (// (+ self/x o/x) 3) ^y (- self/y o/y))))\n" &
      "(fn pair [a, b] (I ^x a ^y b))\n" &
      "(let pool [(I ^x 1 ^y 2.0) (I ^y -0.5 ^x 7) (I ^x -3 ^y 1e300)])\n"
  if g.data:
    result.add "(type P ^props {^x Int ^y Float} (message sum [k] (+ (* self/x k) 1)) (message scaled [] (* self/y self/x))) " &
      "(type Q ^props {^x Int ^y Float ^z Int} (message sum [k] (- self/x k)) (message scaled [] self/y))\n"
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
        of kBool: g.r.sample(["true", "false"])
        of kStr: (if g.r.rand(2) == 0: g.r.sample(strArgs) else: g.r.sample(strEdges))
        of kInst: "pool/" & $g.r.rand(2))
    if g.data:
      # Mostly one shape, so that code compiled for it is also used.
      result.add " " & (if g.r.rand(9) > 0: dataForms[(seed div 3) mod 3]
                       else: g.r.sample(dataForms))
    result.add "))))\n"
    if target.ret == kInst:
      # Whether it is one of `pool` or like one shows in what comes after.
      result.add "(if (!= out/-1 \"failed\") (set out/-1/x (// (+ out/-1/x 1) 1000)))\n"
  result.add (if g.insts: "[out pool]" else: "out")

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
  # More arguments than a machine has registers for, through calls, tail calls
  # and recursion, with some of them in memory on both sides.
  "(fn f [a b c d e g h i] (if (== a 0) (+ (* b 2) (* c 3) (* d 5) (* e 7) (* g 11) (* h 13) (* i 17)) else (f (- a 1) i b c d e g h))) [(f 0 1 2 3 4 5 6 7) (f 9 1 2 3 4 5 6 7) (f 100000 1 2 3 4 5 6 7)]",
  "(fn f [a b c d e g h i] (if (< a 1.0) (+ (* b 2.0) (* c 3.0) (* d 5.0) (* e 7.0) (* g 11.0) (* h 13.0) (* i 17.0)) else (f (- a 1.0) i b c d e g h))) [(f 0.0 1.5 2.5 3.5 4.5 5.5 6.5 7.5) (f 9.0 1.5 2.5 3.5 4.5 5.5 6.5 7.5)]",
  "(fn g [a b c d e f h i] (- (+ (* a 2) (* b 3) (* c 5) (* d 7)) (+ (* e 11) (* f 13) (* h 17) (* i 19)))) (fn f [n] (var t 0) (repeat i in n (set t (// (+ t (g i t (+ i 1) (- t 1) (* i 2) (+ t i) 7 (g t i 1 2 3 4 5 6))) 1000003))) t) [(f 3) (f 60)]",
  "(fn g [a b c d e f h] (+ a (* b 2.0) c (* d 3.0) e (* f 4.0) h)) (fn r [n] (if (< n 2) 1 else (+ (r (- n 1)) (r (- n 2)) (g n 0.5 n 1.5 n 2.5 n)))) (r 12)",
  # A divisor of -1 found at run time, and the one quotient past 64 bits.
  "(fn f [a b] (repeat i in 1 nil) [(/ a b)]) (fn q [a b] (repeat i in 1 nil) (/ a b)) (fn m [a b] (repeat i in 1 nil) (// a b)) [(q 7 -1) (m 7 -1) (q -140737488355328 -1) (m -7 3) (m 7 -3) (q 0 -5) (m 0 -1)]",
  "(fn q [n k] (var a -1) (repeat i in n (set a (* a 2))) (+ (/ a k) 0)) (fn m [n k] (var a -1) (repeat i in n (set a (* a 2))) (// a k)) [(q 63 -1) (m 63 -1) (q 62 -1) (q 63 1) (m 63 1) (m 63 3)]",
  # NaN on either side of every comparison, tested and as a value.
  "(fn nan [] (- (* 1e300 1e300) (* 1e300 1e300))) (fn f [x] (let n (- (* x x) (* x x))) (var t 0) (repeat i in 1 (if (< n x) (set t (+ t 1))) (if (> n x) (set t (+ t 2))) (if (<= n x) (set t (+ t 4))) (if (>= n x) (set t (+ t 8))) (if (== n x) (set t (+ t 16))) (if (!= n x) (set t (+ t 32))) (if (== n n) (set t (+ t 64))) (if (! (< x n)) (set t (+ t 128))) (if (! (>= n x)) (set t (+ t 256)))) t) [(f 1e200) (f 1.0)]",
  "(fn f [x k] (let n (- (* x x) (* x x))) (repeat i in 1 nil) (if (== k 0) (< n x) else (if (== k 1) (>= n x) else (if (== k 2) (== n x) else (if (== k 3) (!= n x) else (<= x n)))))) [(f 1e200 0) (f 1e200 1) (f 1e200 2) (f 1e200 3) (f 1e200 4) (f 1.0 0) (f 1.0 1) (f 1.0 2) (f 1.0 3) (f 1.0 4)]",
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

const regionPrograms = [
  # The value, the variables the body makes, and the ones it assigns.
  "(var n 50) (var x ($jit (do (var t 0) (for i in ($range 0 n) (set t (+ t i))) t))) [x t n]",
  "(var t 5) (let r ($jit (repeat i in 40 (set t (+ t i))))) [t r]",
  "(var a 1) (var b 2.5) (var c true) ($jit (do (set a (+ a 1)) (set b (* b 2)) (set c (! c)))) [a b c]",
  "(var t 0) (fn f [n] ($jit (set t (+ t n))) t) [(f 1) (f 2) (f 3) t]",
  "(var t 0) (fn f [n] (if (> n 0) (var k 1) ($jit (do (set k (+ k n)) (set t (+ t k)))) k else 0)) [(f 1) (f 0) (f 5) t]",
  # In a loop: the body's own variables start over, the outer ones do not.
  "(let xs []) (var s 0) (repeat i in 6 (var k 0) ($jit (repeat j in i (set k (+ k j)) (set s (+ s 1)))) (xs .push k)) [xs s]",
  "(fn f [n] (let xs []) (for i in ($range 0 n) (var k i) ($jit (if (> i 2) (set k (* k 10)))) (xs .push k)) xs) (f 6)",
  # Calls: a function here, one further out, itself, and a pair.
  "(fn fib [n] (if (< n 2) n else (+ (fib (- n 1)) (fib (- n 2))))) [($jit (fib 15)) ($jit (+ (fib 5) (fib 6) 1))]",
  "(fn sq [x] (* x x)) (fn f [n] (var t 0) ($jit (repeat i in n (set t (+ t (sq i))))) t) [(f 5) (f 30)]",
  "(fn f [n] ($jit (if (< n 2) n else (+ (f (- n 1)) (f (- n 2)))))) [(f 1) (f 15)]",
  "(fn f [n] ($jit (if (< n 1) 0 else (f (- n 1))))) (f 5000)",
  "(fn f [n] (fn g [x] (+ x 1)) ($jit (g n))) [(f 1) (f 2)]",
  # A called function reads what the body assigns.
  "(var k 1) (fn g [x] (+ x k)) [($jit (do (set k 5) (g 1))) k ($jit (g 1))]",
  "(var g (fn [x] (+ x 1))) (fn f [n] ($jit (g n))) (let a (f 1)) (set g (fn [x] (* x 10))) [a (f 1) (f 2)]",
  # Kinds that change, and values that are not scalars.
  "(fn f [q] ($jit (+ q 1))) [(f 1) (f 1.5) (f 1) (f 100000000000000000000) (try (f \"a\") catch Throwable \"failed\") (f 2)]",
  "(var x 1) ($jit (set x 2.5)) (let a x) ($jit (set x (+ x 1))) [a x]",
  "(fn f [s] ($jit (if (== 1 1) s else 2))) [(f 1) (f \"a\") (f nil)]",
  # Declared types, before and inside.
  "(var x : Int 1) (let r (try ($jit (set x 2.5)) catch Throwable \"failed\")) [r x]",
  "($jit (var y : Int 3)) (let r (try (set y 1.5) catch Throwable \"failed\")) [y r]",
  # Paths that leave a variable alone, or make it only sometimes.
  "(var x 1) (fn f [c] ($jit (if c (set x (+ x 1)) else 0))) [(f true) x (f false) x]",
  "(fn f [c] ($jit (if c (var z 1) else (var z 2))) z) [(f true) (f false)]",
  # Giving up: past 64 bits, division by zero, with nothing half done.
  "(var r 1) (fn f [n] ($jit (repeat i in n (set r (* r 3)))) r) [(f 10) (f 60) (f 1)]",
  "(var t 0) (fn f [d] ($jit (do (set t (+ t 1)) (/ 10 d)))) [(f 2) (try (f 0) catch Throwable \"failed\") t]",
  # What is not compiled still runs, once.
  "(let log []) (let x ($jit (do (log .push 1) 5))) [x log]",
  "(fn f [n] ($jit (if (> n 3) (return 9))) 1) [(f 1) (f 5)]",
  "(fn f [n] (var t 0) (repeat i in n ($jit (if (== i 3) (break) else (set t (+ t i))))) t) [(f 2) (f 9)]",
  "(fn f [n] ($jit (do (var a n) (fn [] a)))) ((f 3))",
  "(let g ($jit (fn [x] (+ x 1)))) (g 2)",
  # One inside another, and in an argument.
  "[1 ($jit (+ 1 ($jit (* 2 3)))) (+ ($jit 2) ($jit 3))]",
  "(fn f [a b] (- a b)) (f ($jit (* 3 4)) ($jit 5))",
  "[($jit true) ($jit nil) ($jit 1.5) ($jit (&& true false)) ($jit (do))]",
  # Arithmetic builtins called by name.
  "(var a 1) (var b 2.5) [($jit (+ a 2 3)) ($jit (+ a b 3)) ($jit (- a)) ($jit (- b)) ($jit (* a 2 3)) ($jit (- 10 a 2)) ($jit (/ 100 3 a)) ($jit (* a b 2)) ($jit (/ 10 b 2))]",
  "(var z -0.0) [($jit (- z)) ($jit (+ z z z)) ($jit (* z 1 1)) ($jit (- z 0 0))]",
  "(var a 4611686018427387904) [($jit (+ 140737488355327 1 1)) (try ($jit (/ 1 1 0)) catch Throwable \"failed\")]"]

const markedPrograms = [
  "(fn ^^jit f [n : Int] : Int (var t 0) (repeat i in n (set t (+ t i))) t) [(f 3) (f 50)]",
  "(fn ^^jit f [n] (if (< n 2) n else (+ (f (- n 1)) (f (- n 2))))) [(f 1) (f 15)]",
  "(fn f ^^jit [n acc] (if (== n 0) acc else (f (- n 1) (+ acc n)))) (f 100000 0)",
  "(let f (fn ^^jit [x] (* x 2))) [(f 2) (f 2.5) (try (f \"a\") catch Throwable \"failed\") (f 3)]",
  # Every way of calling: from a native, with named and optional arguments, a rest.
  "(fn ^^jit f [x] (+ (* x x) 1)) ($map [1 2 3.5] f)",
  "(fn ^^jit f [x ^by : Int = 2] (* x by)) [(f 3) (f 3 ^by 5)]",
  "(fn ^^jit f [x y = 7] (+ x y)) [(f 1) (f 1 2)]",
  "(fn ^^jit f [x rest...] (+ x 1)) [(f 1) (f 1 2 3)]",
  # Returns, early and in loops, and what the result type makes of them.
  "(fn ^^jit f [n ^k = 1] (repeat i in n (for j in ($range 0 i) (if (== (+ i j) 7) (return (* k j))))) (- 0 1)) [(f 3) (f 9) (f 9 ^k 2)]",
  "(fn ^^jit f [n ^k = 1] : Nil (if (> n 3) (return)) (+ n k)) [(f 1) (f 9)]",
  "(fn ^^jit f [n ^k = 1] : Int (* n 1.5)) (f 3)",
  "(fn ^^jit f [n] : Float ^errors [] (if (> n 3) (return 1.0)) 2.0) [(f 1) (f 5)]",
  # Assigning a variable outside, which only the body's own compile can do.
  "(fn ^^jit f [n ^k = 1] (if (> n 3) (return 1.5)) k) [(f 1) (f 9) (f 1 ^k 2)]",
  "(fn ^^jit f [n ^k = 1] (if (> n 3) (return)) k) [(f 1) (f 9)]",
  "(var t 0) (fn ^^jit f [n] (set t (+ t n)) (if (> t 5) (return 0)) t) [(f 2) (f 3) (f 4) t]",
  # What does not compile runs as it did, tail calls and effects included.
  "(let log []) (fn ^^jit f [n] (log .push n) (if (== n 0) log else (f (- n 1)))) (f 5)",
  "(fn ^^jit f [n s] (if (== n 0) s else (f (- n 1) s))) (f 100000 \"done\")",
  "(fn ^^jit ^^generator f [n] (repeat i in n (yield i))) ($into (f 3) [])",
  "(type P ^props {^x Int} (message twice ^^jit [] (* self/x 2)) (message add ^^jit [a b] (+ a b))) (let p (P ^x 4)) [(p .twice) (p .add 1 2)]",
  "(fn ^^jit f [n] (var r 1) (repeat i in n (set r (* r 3))) r) [(f 10) (f 90) (f 10)]",
  "(fn ^^jit f [n] ($jit (+ n 1))) [(f 1) (f 2)]",
  "(fn ^^jit f []) (f)",
  "(fn ^jit false f [n] n) (f 1)"]

const sendPrograms = [
  "(type P ^props {^x Int} (message norm [] (* self/x 2)) (message add [a b] (+ self/x a b)) (message both [o] (+ (self .norm) (o .add 1 2)))) (fn ^^jit f [ps] (var t 0) (for p in ps (set t (+ t (p .norm) (p .add t 1) (p .both p)))) t) [(f [(P ^x 1) (P ^x 2)]) (f [])]",
  # Two types at one place, by turns, and a type that inherits.
  "(type A ^props {^n Int} (message v [] self/n)) (type B : A) (type C ^props {^n Int} (message v [] (- self/n))) (fn ^^jit f [xs] (var t 0) (for x in xs (set t (+ (* t 3) (x .v)))) t) (let a (A ^n 1)) (let b (B ^n 2)) (let c (C ^n 3)) [(f [a a]) (f [a b c]) (f [c c]) (f [b b]) (f [a c]) (f [c a])]",
  "(type T ^props {^l Any ^r Any ^v Int} (message sum [] (+ self/v (if self/l (self/l .sum) else 0) (if self/r (self/r .sum) else 0)))) (let leaf (T ^l nil ^r nil ^v 1)) (let t (T ^l (T ^l leaf ^r leaf ^v 2) ^r (T ^l leaf ^r leaf ^v 3) ^v 4)) (var out []) (repeat i in 600 (t .sum)) (out .push (t .sum)) (out .push (leaf .sum)) out",
  "(type P ^props {^x Int} (message down [n] (if (== n 0) self/x else (self .down (- n 1))))) ((P ^x 7) .down 5000)",
  # Not there, not callable, raising, writing.
  "(type P ^props {^x Int}) (fn ^^jit f [p] (p .nope)) [(try (f (P ^x 1)) catch Throwable \"failed\")]",
  "(type P ^props {^x Int} (message inc [] (set self/x (+ self/x 1)))) (fn ^^jit f [p] (p .inc) (p .inc)) (let p (P ^x 1)) [(f p) p/x]",
  "(type P ^props {^x Int} (message div [n] (/ 10 n))) (fn ^^jit f [p n] (p .div n)) [(f (P ^x 1) 2) (try (f (P ^x 1) 0) catch Throwable \"failed\")]",
  "(type P ^props {^x Int} (message twice [n : Int] : Int (* n 2))) (fn ^^jit f [p n] (p .twice n)) [(f (P ^x 1) 2) (try (f (P ^x 1) 2.5) catch Throwable \"failed\")]",
  "(type P ^props {^x Int} (message opt [n = 5] (* n self/x))) (fn ^^jit f [p] (+ (p .opt) (p .opt 1))) (f (P ^x 3))",
  # A type of the same name later on, and one made in a function.
  "(fn make [k] (type L ^props {^x Int} (message v [] (* self/x 10))) (L ^x k)) (fn ^^jit f [o] (o .v)) (var out []) (repeat i in 30 (out .push (f (make i)))) out",
  # A type defined after the code that sends was compiled.
  "(type A ^props {^n Int} (message v [] self/n)) (fn ^^jit f [x] (x .v)) (let a (f (A ^n 1))) (type D ^props {^n Int} (message v [] (* self/n 100))) (protocol Q (message q [])) (impl Q for A (message q [] 5)) [a (f (D ^n 2)) (f (A ^n 3)) (f (D ^n 4))]",
  # The built-in types' messages.
  "(fn ^^jit f [xs i] (+ (xs .size) (?? (xs .get i) 100))) [(f [1 2 3] 0) (f [1 2 3] 2) (f [1 2 3] 3) (try (f [1 2 3] -1) catch Throwable \"failed\") (try (f [1 2 3] -9) catch Throwable \"failed\")]",
  "(fn ^^jit f [m] (+ (m .get \"a\") (?? (m .get \"b\") 5))) [(f {^a 1}) (f {^b 2 ^a 3}) (try (f {^b 1}) catch Throwable \"failed\")]"]

const
  vecType = "(type V ^props {^x Float ^y Float} (message add [b] (vec (+ self/x b/x) (+ self/y b/y))) (message scale [k] (vec (* self/x k) (* self/y k))) (message dot [b] (+ (* self/x b/x) (* self/y b/y))) (message unit [] (self .scale (/ 1.0 ($math/sqrt (self .dot self)))))) (fn vec [x, y] (V ^x x ^y y)) "
  typedVec = "(type V ^props {^x Float ^y Float} (message add [b : V] : V (vec (+ self/x b/x) (+ self/y b/y))) (message scale [k : Float] : V (vec (* self/x k) (* self/y k))) (message dot [b : V] : Float (+ (* self/x b/x) (* self/y b/y))) (message unit [] : V (self .scale (/ 1.0 ($math/sqrt (self .dot self)))))) (fn vec [x : Float, y : Float] : V (V ^x x ^y y)) "

  # Compiled whole, `f` ready after its first call.
  instancePrograms = [
    # Made, returned, sent to, and held in variables of loops.
    vecType & "(fn ^^jit f [a, b] ((a .add b) .unit)) [(f (vec 1.0 2.0) (vec 3.0 4.0)) (f (vec 1.0 0.0) (vec 0.0 0.0))]",
    vecType & "(fn ^^jit f [n] (var at (vec 0.0 0.0)) (repeat i in n (set at (at .add (vec 1.0 (* 0.5 i))))) at) [(f 0) (f 1) (f 9)]",
    vecType & "(fn ^^jit f [n] (var t 0.0) (for i in ($range 0 n) (let p ((vec (* 1.0 i) 1.0) .scale 0.5)) (set t (+ t (p .dot p)))) t) [(f 0) (f 7)]",
    typedVec & "(fn ^^jit f [a : V, b : V] : V (let c : V (a .add b)) (c .unit)) [(f (vec 1.0 2.0) (vec 3.0 4.0)) (f (V ^y 1.0 ^x 0.0) (vec 0.0 0.0))]",
    # Fields in another order come back in the type's.
    "(type P ^props {^x Int ^y Float}) (fn ^^jit f [n] (P ^y 0.5 ^x n)) [(f 1) (f 2)]",
    # One inside another, taken apart and put together.
    "(type A ^props {^n Int}) (type B ^props {^a A ^k Float}) (fn ^^jit f [n] (let b (B ^a (A ^n n) ^k 1.5)) (B ^a (A ^n (+ b/a/n 1)) ^k (* b/k 2.0))) [(f 1) (f 5)]",
    # Nil or an instance.
    "(type P ^props {^x Int}) (fn ^^jit f [n] (var best nil) (for i in ($range 0 n) (if (|| (! best) (> (// (* i 7) 5) best/x)) (set best (P ^x (// (* i 7) 5))))) (if best best/x else -1)) [(f 0) (f 1) (f 20)]",
    "(type P ^props {^x Int}) (fn ^^jit f [n] (if (> n 1) (P ^x n) else nil)) [(f 0) (f 1) (f 2) (f 3)]",
    # An owned one in some turns and none in others.
    "(type P ^props {^x Int ^w Float}) (let ps [(P ^x 3 ^w 0.5) (P ^x 1 ^w 2.0) (P ^x 2 ^w 9.0)]) (fn ^^jit f [k] (var best 100) (var found nil) (for p in ps (if (&& (< p/x best) (> p/x k)) (set best p/x) (set found p))) (if found (* found/w 2.0) else 0.0)) [(f 0) (f 1) (f 2) (f 3)]",
    # Reads of nil the calls do and do not come to.
    "(fn ^^jit f [n] (let p nil) (if (> n 1) p/x else n)) [(f 0) (try (f 2) catch Throwable \"failed\") (f 1)]",
    # A module's names defined after the code that uses them.
    "(fn ^^jit f [n] (let p (make n)) (+ p/x later)) (type P ^props {^x Int}) (fn make [n] (P ^x n)) (let later 10) [(f 1) (f 2)]",
    # A `return` within loops over a List and a range.
    "(fn ^^jit f [xs, k] (for x in xs (if (> x k) (return x))) -1) [(f [1 5 9] 4) (f [1 5 9] 10) (f [] 0)]",
    "(type P ^props {^x Int}) (fn ^^jit f [xs, k] (repeat i in 3 (for x in xs (for y in ($range 0 x) (if (== (+ y i) k) (return (P ^x (* 100 x))))))) (P ^x k)) [(f [1 5 9] 4) (f [1 5 9] 11) (f [] 0)]"]

  # Agree too, but may be left to the interpreter.
  instanceOthers = [
    "(type P ^props {^x Int ^s Str ^on Bool ^xs List}) (fn ^^jit f [n s xs] (P ^x n ^s s ^on (> n 1) ^xs xs)) (let xs [1]) (let p (f 1 \"a\" xs)) (xs .push 2) [p (f 2 \"b\" [])]",
    # The caller's own instance is handed back, not one like it.
    "(type P ^props {^x Int}) (let p (P ^x 1)) (fn ^^jit f [p] p) (let q (f p)) (set q/x 5) [p q]",
    # A copy of an argument is not to be taken for the argument.
    "(type P ^props {^x Int}) (fn ^^jit f [p, k] (var q (P ^x 0)) (if (> k 0) (set q p)) q) (let p (P ^x 1)) (let a (f p 1)) (set a/x 7) (let b (f p 0)) (set b/x 8) [p a b]",
    "(type A ^props {^n Int}) (type B ^props {^a A}) (fn ^^jit f [a, k] (var c (A ^n 0)) (if k (set c a)) (B ^a c)) (let a (A ^n 1)) (let b (f a true)) (set b/a/n 7) [a b (f a false)]",
    "(type A ^props {^n Int}) (type B ^props {^a A}) (fn ^^jit f [a] (B ^a a)) (let a (A ^n 1)) (let b (f a)) (set b/a/n 7) [a b]",
    "(type P ^props {^x Int}) (fn ^^jit f [n] (let p (P ^x n)) (let q p) (set q/x 9) [p q (== p q)]) [(f 1)]",
    "(type P ^props {^x Int}) (fn ^^jit f [p, n] (== p (P ^x n))) (let p (P ^x 1)) [(f p 1) (f p 2) (f p 1)]",
    "(type A ^props {^n Int}) (type B ^props {^l A ^r A}) (fn ^^jit f [n] (let a (A ^n n)) (B ^l a ^r a)) (let b (f 1)) (set b/l/n 5) b",
    # Missing, unknown, optional, defaulted, mistyped and too many fields.
    "(type P ^props {^x Int}) (fn ^^jit f [n] (P ^y n)) (try (f 1) catch Throwable \"failed\")",
    "(type P ^props {^x Int}) (fn ^^jit f [n] (P ^x n ^y 2)) (try (f 1) catch Throwable \"failed\")",
    "(type P ^props {^x Int}) (fn ^^jit f [n] (let p (P ^x n)) p/y) (try (f 1) catch Throwable \"failed\")",
    "(type P ^props {^x Int ^y Int?}) (fn ^^jit f [n] (let p (P ^x n)) [p p/y (P ^x n ^y n) (P ^x n ^y nil)]) (f 1)",
    "(type P ^props {^x Int ^y Int?}) (fn ^^jit f [n] (P ^x n)) (fn ^^jit g [n] (let p (P ^x n ^y n)) (+ p/x (?? p/y 5))) [(f 1) (g 1)]",
    "(type P ^props {^x Float}) (fn ^^jit f [n] (P ^x n)) [(f 1.5) (try (f 1) catch Throwable \"failed\") (try (f nil) catch Throwable \"failed\")]",
    "(type P ^props {^x Int} (ctor [n] (P ^x (* n 2)))) (fn ^^jit f [n] (P n)) (try (f 1) catch Throwable \"failed\")",
    "(type P ^props {^x Int} ^body [Int]) (fn ^^jit f [n] (P ^x n 4)) (try (f 1) catch Throwable \"failed\")",
    "(type P ^props {^a Int ^b Int ^c Int ^d Int ^e Int ^f Int ^g Int}) (fn ^^jit f [n] (P ^a n ^b 1 ^c 2 ^d 3 ^e 4 ^f 5 ^g 6)) (f 0)",
    # Inherited types, by the name of the parent and of the child.
    "(type A ^props {^n Int} (message v [] self/n)) (type B : A ^props {^m Int}) (fn take [a : A] : Int (a .v)) (fn ^^jit f [n] (+ (take (B ^n n ^m 1)) (take (A ^n 5)))) [(f 1) (f 2)]",
    "(type A ^props {^n Int}) (type B : A ^props {^m Int}) (fn take [b : B] : Int b/m) (fn ^^jit f [n] (take (A ^n n))) (try (f 1) catch Throwable \"failed\")",
    "(type A ^props {^n Int}) (fn make [n] : A? (if (> n 0) (A ^n n) else nil)) (fn ^^jit f [n] (let a (make n)) (if a a/n else 0)) [(f 1) (f 0) (f 2)]",
    "(type A ^props {^n Int}) (fn make [n] : A (if (> n 0) (A ^n n) else nil)) (fn ^^jit f [n] (let a (make n)) (if a a/n else 0)) [(f 1) (try (f 0) catch Throwable \"failed\") (f 2)]",
    # Giving up after instances were made.
    vecType & "(fn ^^jit f [k] (let a (vec k 1.0)) (a .scale (/ 1.0 k))) [(f 2.0) (try (f 0.0) catch Throwable \"failed\") (f 4.0)]",
    vecType & "(fn ^^jit f [a] (a .unit)) [(f (vec 3.0 4.0)) (try (f (vec 0.0 0.0)) catch Throwable \"failed\") (try (f nil) catch Throwable \"failed\") (try (f {^x 3.0 ^y 4.0}) catch Throwable \"failed\")]",
    # What a name stands for changes.
    "(type P ^props {^x Int}) (var make (fn [n] (P ^x n))) (fn ^^jit f [n] (let p (make n)) p/x) (var out []) (repeat i in 30 (if (== i 15) (set make (fn [n] (P ^x (* n 100))))) (out .push (f i))) out",
    # A tail call, and one deep enough to give up.
    "(type P ^props {^x Int}) (fn ^^jit f [n p] (if (== n 0) p else (f (- n 1) (P ^x (+ p/x n))))) [(f 0 (P ^x 1)) (f 10 (P ^x 1)) (f 5000 (P ^x 1))]",
    "(type P ^props {^x Int}) (fn ^^jit f [n] (if (== n 0) (P ^x 0) else (do (let p (f (- n 1))) (P ^x (+ p/x 1))))) [(f 0) (f 3) (f 2000)]",
    # Regions.
    vecType & "(var at (vec 1.0 1.0)) (var t 0.0) (repeat i in 9 ($jit (do (let p (at .scale 0.5)) (set t (+ t p/x))))) t",
    vecType & "(var at (vec 1.0 1.0)) (repeat i in 9 ($jit (set at (at .scale 0.5)))) at"]

const strPrograms = [
  # Equality, by address, by length and by every byte, tested and as a value.
  "(fn ^^jit f [a b] (if (== a b) (if (!= a b) 1 else 2) else (if (!= a b) 3 else 4))) (let texts [\"\" \"a\" \"b\" \"abcdefg\" \"abcdefX\" \"abcdefgh\" \"abcdefgX\" \"Xbcdefgh\" \"abcdefghi\" \"abcdefghijklmnopqrstuvwx\" \"abcdefghijklmnopqrstuvwX\" \"abcdefghijklmnoXqrstuvwx\" \"é\" \"è\"]) (var out []) (for a in texts (for b in texts (out .push (f a b)) (out .push (f a ($to_str b \"\"))) (out .push (f ($str/repeat a 2) ($str/repeat b 2))))) out",
  "(fn ^^jit f [s] [(== s \"abc\")]) (fn ^^jit g [s] (== s \"abc\")) (fn ^^jit h [s] (!= \"abc\" s)) [(g \"abc\") (g ($to_str \"ab\" \"c\")) (g \"abd\") (g 5) (g nil) (g 1.5) (h \"abc\") (h true) (f \"abc\")]",
  "(fn ^^jit f [s] (== s `abc)) [(f \"abc\") (f `abc)]",
  # Passed on, returned, chosen, and kept past the call.
  "(fn pick [c a b] (if c a else b)) (fn ^^jit f [n] (pick (> n 3) \"big\" (pick (> n 1) \"mid\" \"small\"))) [(f 5) (f 2) (f 0)]",
  "(fn ^^jit f [s] s) (var out []) (repeat i in 9 (out .push (f ($str/repeat \"ab\" i)))) out",
  "(fn ^^jit f [n s] (if (== n 0) s else (f (- n 1) s))) (f 100000 \"done\")",
  "(fn ^^jit f [s : Str] : Str (if (== s \"\") \"empty\" else s)) [(f \"\") (f \"x\") (try (f 5) catch Throwable \"failed\")]",
  "(fn ^^jit f [n] : Str (if (> n 1) \"a\" else n)) [(f 2) (try (f 1) catch Throwable \"failed\")]",
  "(fn ^^jit f [n : Int] : Nil \"dropped\") (f 2)",
  "(fn ^^jit f [s] (if s 1 else 2)) [(f \"\") (f \"a\") (f nil)]",
  "(fn ^^jit f [a b] (?? a b)) [(f nil \"x\") (f \"y\" \"x\")]",
  # The same function, called with one constant and then another.
  "(fn get [m k] (m .get k)) (fn ^^jit f [m] (+ (get m \"a\") (get m \"b\"))) (f {^a 1 ^b 20})",
  "(fn is_a [s] (== s \"a\")) (fn ^^jit f [] (if (is_a \"a\") (if (is_a \"b\") 1 else 2) else 3)) (f)",
  # Read from data, by names given in every way.
  "(fn ^^jit f [xs] (var n 0) (for x in xs (if (== x \"hit\") (set n (+ n 1)))) n) [(f [\"hit\" \"miss\" ($to_str \"h\" \"it\")]) (f []) (f [\"hit\" 5 \"hit\"])]",
  "(type P ^props {^name Str ^n Int}) (fn ^^jit f [ps who] (for p in ps (if (== p/name who) (return p/n))) -1) (let ps [(P ^name \"a\" ^n 1) (P ^name \"bb\" ^n 2)]) [(f ps \"bb\") (f ps \"zz\") (f ps ($to_str \"b\" \"b\"))]",
  "(fn ^^jit f [m] (if (== (m .get \"kind\") \"on\") (m .get \"a_name_long_enough_to_differ\") else 0)) [(f {^kind \"on\" ^a_name_long_enough_to_differ 7}) (f {^kind \"off\"})]",
  "(let k \"a\") (fn ^^jit f [m] m/%k) [(f {^a 1}) (f {^a 2 ^b 3})]",
  "(var k \"a\") (fn f [m] m/%k) (repeat i in 700 (f {^a 1})) (var out [(f {^a 1 ^b 2})]) (set k \"b\") (out .push (f {^a 1 ^b 2})) (set k ($to_str \"a\" \"\")) (out .push (f {^a 1 ^b 2})) (set k nil) (out .push (try (f {^a 1}) catch Throwable \"failed\")) out",
  "(let k ($to_str \"long_\" \"name\")) (fn ^^jit f [m] (+ (m .get k) m/%k)) [(f {^long_name 1}) (f {^b 1 ^long_name 2.5}) (try (f {}) catch Throwable \"failed\")]",
  "(let i 1) (fn ^^jit f [xs] xs/%i) [(f [1 2.5]) (f [1 \"b\"]) (f [1])]",
  "(fn ^^jit f [m k] m/%k) [(f {^a 1 ^b 2} \"b\") (f {^a 1 ^b 2} \"a\")]",
  # Variables: assigned in loops, typed, of the scope around, and handed back.
  "(fn f [n] (var s \"start\") (repeat i in n (if (== s \"even\") (set s \"odd\") else (set s \"even\"))) s) [(f 0) (f 1) (f 900) (f 901)]",
  "(fn f [n] (var s : Str \"a\") (repeat i in n (set s \"b\")) s) [(f 0) (f 900)]",
  "(fn f [n] (var s : Str \"a\") (repeat i in n (if (> i 800) (set s 5))) s) [(f 9) (try (f 900) catch Throwable \"failed\")]",
  "(var a ($to_str \"x\" 1)) (var b ($to_str \"y\" 2)) (repeat i in 3 ($jit (do (let t a) (set a b) (set b t)))) [a b]",
  "(var mode \"on\") (fn f [n] (if (== mode \"on\") n else (- n))) (repeat i in 700 (f i)) (var out [(f 3)]) (set mode \"off\") (out .push (f 3)) (set mode ($to_str \"o\" \"n\")) (out .push (f 3)) out",
  "(fn f [n] (var s 1) (repeat i in n (set s \"x\")) s) [(f 0) (f 1) (f 900)]",
  # Ordering and joining are the interpreter's.
  "(fn ^^jit f [a b] (< a b)) [(f \"a\" \"b\") (f \"b\" \"a\") (f 1 2)]",
  "(fn ^^jit f [a] (+ a 1)) [(f 1) (try (f \"a\") catch Throwable \"failed\")]"]

const mathPrograms = [
  "(fn ^^jit f [x] ($math/sqrt x)) [(f 2.0) (f 0.0) (f -0.0) (f 9) (f 1e300) (f (* 1e300 1e300)) (try (f -1.0) catch Throwable \"failed\") (try (f -4) catch Throwable \"failed\") (try (f \"a\") catch Throwable \"failed\") (try (f nil) catch Throwable \"failed\")]",
  "(fn ^^jit f [x] ($math/floor x)) (var out []) (for x in [0.0 -0.0 0.5 -0.5 1.0 -1.0 1.5 -1.5 2.9999999999999996 -2.9999999999999996 1e-300 -1e-300 4503599627370495.5 -4503599627370495.5 9007199254740993.0 9223372036854774784.0 9223372036854775808.0 -9223372036854775808.0 -9223372036854777856.0 1e300 -1e300 (* 1e300 1e300) (* -1e300 1e300) 7 -7] (out .push (f x))) out",
  "(fn nan [] (- (* 1e300 1e300) (* 1e300 1e300))) (fn ^^jit f [x] (+ ($math/sqrt x) ($math/floor x))) (let r (f (nan))) (== r r)",
  # Imported, held in a variable, called from a region, and replaced.
  "(import $math/[sqrt floor:down]) (fn ^^jit f [x y] (+ (sqrt (+ (* x x) (* y y))) (down x))) [(f 3.0 4.0) (f 3 4)]",
  "(import $math/sqrt) (var t 0.0) (repeat i in 9 ($jit (set t (+ t (sqrt i))))) t",
  "(var g $math/sqrt) (fn f [x] (g x)) (repeat i in 700 (f 4.0)) (var out [(f 4.0)]) (set g $math/floor) (out .push (f 4.5)) (set g (fn [x] (* x 10))) (out .push (f 4.5)) (set g $math/ceil) (out .push (f 4.5)) out",
  "(fn f [n] (var t 0.0) (repeat i in n (set t (+ t ($math/sqrt i) ($math/floor (/ i 7.0))))) t) [(f 9) (f 900)]",
  "(fn ^^jit f [g x] (g x)) [(f $math/sqrt 4.0) (f $math/floor 4.5)]",
  "(fn ^^jit f [x] ($math/sqrt x 1)) (try (f 4.0) catch Throwable \"failed\")"]

const writePrograms = [
  # Every packing, at its edges and past them, from both ends.
  "(fn ^^jit f [b i v] (b .set i v)) (var out []) (for b in [($buffer I8 [0 0 0]) ($buffer U8 [0 0 0]) ($buffer I16 [0 0 0]) ($buffer U16 [0 0 0]) ($buffer I32 [0 0 0]) ($buffer U32 [0 0 0]) ($buffer I64 [0 0 0]) ($buffer U64 [0 0 0])] (for v in [0 1 -1 127 128 -128 -129 255 256 32767 32768 -32768 -32769 65535 65536 2147483647 2147483648 -2147483648 -2147483649 4294967295 4294967296 140737488355327] (for i in [0 -1 1 3 -4] (out .push (try (f b i v) catch Throwable \"failed\")))) (out .push b/.to_list)) out",
  "(fn ^^jit f [b i v] (b .set i v)) (var out []) (for b in [($buffer F32 [0.0 0.0]) ($buffer F64 [0.0 0.0]) ($buffer C/Float [0.0])] (for v in [0.1 -0.0 1.5 3.4028234663852886e38 3.4028235e38 -3.41e38 1e300 1e-300 (* 1e300 1e300) (* -1e300 1e300)] (out .push (try (f b 0 v) catch Throwable \"failed\")) (out .push b/.to_list)) (out .push (try (f b 0 1) catch Throwable \"failed\"))) out",
  # Giving up takes every write back, and the interpreter makes them again.
  "(let b ($buffer I32 [1 2 3 4])) (fn ^^jit f [n] (for i in ($range 0 n) (b .set i (* (b .get i) 10))) (b .get 0)) [(f 2) b/.to_list (try (f 9) catch Throwable \"failed\") b/.to_list (f 4) b/.to_list]",
  "(let b ($buffer U8 [1 2 3 4 5])) (fn ^^jit f [d] (b .set 1 9) (b .set 1 8) (b .set 2 7) (b .set -1 6) (/ 10 d)) [(f 5) b/.to_list (b .set 1 2) (try (f 0) catch Throwable \"failed\") b/.to_list]",
  "(let b ($buffer I64 [1])) (fn ^^jit f [n] (var r 1) (repeat i in n (b .set 0 (+ (b .get 0) 1)) (set r (* r 3))) r) [(f 5) (b .get 0) (f 60) (b .get 0)]",
  # More writes than the first log holds, and a failure after them.
  "(let b ($buffer I32 100)) (fn ^^jit f [n d] (repeat i in n (b .set (// i 100) (+ (b .get (// i 100)) 1))) (/ 100 d)) [(f 20000 1) (b .get 7) (try (f 30000 0) catch Throwable \"failed\") (b .get 7) (f 70000 2) (b .get 99)]",
  # In loops taken over, functions called, regions, and held in data.
  "(let b ($buffer F64 50)) (fn f [n] (for i in ($range 0 n) (b .set i (+ (b .get i) (* i 0.5)))) nil) (f 50) (f 50) (f 3) b/.to_list",
  "(fn put [b i v] (b .set i v) nil) (fn ^^jit f [b n] (repeat i in n (put b i (- n i))) (b .len)) (let b ($buffer I16 6)) [(f b 6) b/.to_list]",
  "(let m {^b ($buffer U8 4)}) (var at 0) (repeat i in 4 ($jit (do (m/b .set at (* i 3)) (set at (+ at 1))))) [at (m/b .to_list)]",
  "(fn ^^jit f [a b] (a .set 0 1) (b .set 0 2) (a .get 0)) (let x ($buffer U8 [0])) [(f x x) (f x ($buffer U8 [5])) (x .get 0)]",
  "(fn ^^jit f [b] (+ (b .set 0 5) (b .set 1 6))) (let b ($buffer U8 2)) [(f b) b/.to_list]",
  # Kinds that do not fit, and what is not a Buffer.
  "(fn ^^jit f [b v] (b .set 0 v)) [(try (f ($buffer F64 1) 1) catch Throwable \"failed\") (try (f ($buffer I32 1) 1.0) catch Throwable \"failed\") (f ($buffer Int [1]) 5) (f ($buffer Str [\"a\"]) \"b\") (f [1] 5)]",
  "(fn ^^jit f [b i] (b .set i 1)) (let b ($buffer U8 3)) [(f b 1.0) (try (f b 1.5) catch Throwable \"failed\") b/.to_list]",
  # $to_int
  "(fn ^^jit f [x] ($to_int x)) (var out []) (for x in [0.0 -0.0 0.9 -0.9 1.5 -1.5 1e15 -1e15 9223372036854774784.0 9223372036854775808.0 -9223372036854775808.0 -9223372036854777856.0 1e300 -1e300 (* 1e300 1e300) (- (* 1e300 1e300) (* 1e300 1e300)) 7 -7 nil \"a\"] (out .push (try (f x) catch Throwable \"failed\"))) out"]

const bufferPrograms = [
  # Every packing, at its edges, from both ends and past them.
  "(fn ^^jit f [b] (var t 0) (for i in ($range 0 (b .len)) (set t (+ t (b .get i)))) t) [(f ($buffer I8 [-128 127 3])) (f ($buffer U8 [255 0 7])) (f ($buffer I16 [-32768 32767])) (f ($buffer U16 [65535 1])) (f ($buffer I32 [-2147483648 2147483647 5])) (f ($buffer U32 [4294967295 1])) (f ($buffer I64 [-9223372036854775808 9223372036854775807 9])) (f ($buffer U64 [9223372036854775807])) (f ($buffer U64 [])) (f ($buffer F32 [0.1 -2.5 3.4e38])) (f ($buffer F64 [0.1 1e300 -0.0]))]",
  "(fn ^^jit f [b i] (b .get i)) (var out []) (for b in [($buffer I8 [-1 2 -3]) ($buffer U8 [200 2 3]) ($buffer I16 [-1 2 -300]) ($buffer U16 [40000 2 3]) ($buffer I32 [-1 2 -70000]) ($buffer U32 [4000000000 2 3]) ($buffer I64 [-1 140737488355328 3]) ($buffer U64 [18446744073709551615 2 9223372036854775808]) ($buffer F32 [0.1 -0.0 1.5]) ($buffer F64 [0.1 -0.0 1e-300])] (for i in ($range -5 5) (out .push (f b i)))) out",
  "(fn ^^jit f [b] [(b .get 0)]) (fn ^^jit g [b] (+ (b .get 0) (b .get -1) (b .len))) [(g ($buffer U16 [1 2 3])) (g ($buffer C/UInt8 [9])) (g ($buffer C/Double [1.5 2.5])) (try (g ($buffer I8 [])) catch Throwable \"failed\")]",
  # Items that are not packed stay the interpreter's.
  "(fn ^^jit f [b] (b .get 0)) [(f ($buffer Int [7])) (f ($buffer Str [\"a\"])) (f ($buffer Bool [true])) (f ($buffer U8 [7])) (f [5]) (f {})]",
  # Written between runs.
  "(fn ^^jit f [b] (b .get 1)) (let b ($buffer F64 [1.0 2.0])) (var out []) (repeat i in 5 (b .set 1 (* i 1.5)) (out .push (f b))) out",
  # Passed on, held in data and variables, around a region, and typed.
  "(fn at [b i] (b .get i)) (fn ^^jit f [x y] (var t 0.0) (for i in ($range 0 (x .len)) (set t (+ t (* (at x i) (at y i))))) t) (f ($buffer F32 [1.0 2.0 3.0]) ($buffer I16 [4 5 6]))",
  "(fn ^^jit f [m i] (+ (m/b .get i) ((m/bs .get 1) .get i))) [(f {^b ($buffer U8 [1 2]) ^bs [0 ($buffer I32 [10 20])]} 1) (f {^b ($buffer U8 [1 2]) ^bs [($buffer I32 [1 2]) ($buffer I32 [10 20])]} 1) (f {^b ($buffer U8 [1 2]) ^bs [($buffer I32 [1 2]) ($buffer U32 [10 20])]} 0) (f {^b [1 2] ^bs [1 [3 4]]} 0)]",
  "(let b ($buffer I32 [3 4 5])) (var t 0) (repeat i in 3 ($jit (set t (+ (* t 10) (b .get i))))) t",
  "(var a ($buffer U8 [1])) (var b ($buffer U8 [2])) (repeat i in 3 ($jit (do (let t a) (set a b) (set b t)))) [(a .get 0) (b .get 0)]",
  "(fn f [b : (Buffer F32) i : Int] : Float (* (b .get i) 2.0)) (let b ($buffer F32 [1.25])) (repeat i in 700 (f b 0)) [(f b 0) (try (f ($buffer F64 [1.0]) 0) catch Throwable \"failed\") (try (f ($buffer C/Float [1.0]) 0) catch Throwable \"failed\")]",
  "(fn f [n b] (var t 0) (repeat i in n (set t (+ t (b .get (// i 3))))) t) (let b ($buffer I64 [1 2 3])) [(f 900 b) (f 9 b)]",
  # Wrong keys and messages, truth, and equality.
  "(fn ^^jit f [b k] (b .get k)) [(f ($buffer U8 [1 2]) 1.0) (try (f ($buffer U8 [1 2]) \"a\") catch Throwable \"failed\")]",
  "(fn ^^jit f [b] b/0) [(try (f ($buffer U8 [1])) catch Throwable \"failed\") (f [3])]",
  "(fn ^^jit f [b] ($size b)) [(try (f ($buffer U8 [1])) catch Throwable \"failed\") (f [3])]",
  "(fn ^^jit f [b] (b .size)) [(try (f ($buffer U8 [1])) catch Throwable \"failed\") (f [3])]",
  "(fn ^^jit f [b] (b .len)) [(f ($buffer U8 [1])) (try (f [3]) catch Throwable \"failed\")]",
  "(fn ^^jit f [b] (b .len 1)) (try (f ($buffer U8 [1])) catch Throwable \"failed\")",
  "(fn ^^jit f [b] (b .get 0 1)) (try (f ($buffer U8 [1])) catch Throwable \"failed\")",
  "(fn ^^jit f [b] (var t 0) (for x in b (set t (+ t x))) t) (try (f ($buffer U8 [1])) catch Throwable \"failed\")",
  "(fn ^^jit f [a b] (if a (== a b) else 0)) (let b ($buffer U8 [1])) [(f b b) (f b ($buffer U8 [1])) (f b 1)]",
  "(fn ^^jit f [c a b] (if c a else b)) (let b ($buffer U8 [4])) ((f true b b) .get 0)"]

const readPrograms = [
  # Fields of instances and Maps, and items, by constant and computed keys.
  "(type P ^props {^x Int ^y Float}) (fn ^^jit f [p] (* p/x p/y)) [(f (P ^x 2 ^y 1.5)) (f {^y 2.0 ^x 3}) (f (P ^y 4.0 ^x 5))]",
  "(fn ^^jit f [xs i] xs/%i) [(f [1 2 3] 0) (f [1 2 3] -1) (f [1 2 3] 3) (f [1 2 3] -4) (f [] 0) (f [\"a\"] 0)]",
  "(fn ^^jit f [g i j] (+ g/%i/%j g/-1/0)) [(f [[1 2] [3 4]] 1 -1) (f [[1 2] [3 4]] 0 1) (try (f [[1]] 0 5) catch Throwable \"failed\")]",
  "(fn ^^jit f [s i] (let row s/rows/%i) (+ row/a (?? row/b 100))) [(f {^rows [{^a 1} {^a 2 ^b 3}]} 0) (f {^rows [{^a 1} {^a 2 ^b 3}]} 1)]",
  "(fn ^^jit f [m] (?? m/a/b 7)) [(f {^a {^b 1}}) (f {^a {}}) (f {^a nil}) (f {})]",
  # A Map past the size where it gets an index.
  "(let m {}) (repeat i in 40 (m .put $\"k${i}\" i)) (fn ^^jit f [m] (+ m/k0 m/k17 m/k39)) [(f m) (f {^k39 1 ^k17 2 ^k0 3})]",
  # Kinds: each read is checked.
  "(fn ^^jit f [xs] (var t 0) (for x in xs (set t (+ t x))) t) [(f [1 2]) (f []) (f [1 2.5]) (f [1.5 2]) (f [100000000000000000000 1]) (try (f [1 nil]) catch Throwable \"failed\")]",
  "(fn ^^jit f [xs] (var n 0) (for x in xs (if x (set n (+ n 1)))) n) [(f [true false true]) (f [nil 1 false]) (f [[] {} 0])]",
  "(fn ^^jit f [m] [m/a]) [(f {^a 1})]",
  "(var out []) (fn f [m] (+ m/a 1)) (for v in [1 2.5 1 -0.0 0.0 1e300 -1] (repeat i in 9 (out .push (f {^a v})))) out",
  "(fn ^^jit f [m] (- m/a)) [(f {^a 0.0}) (f {^a -0.0}) (f {^a 5}) (f {^a -140737488355328})]",
  # Missing, undeclared, and the errors they give.
  "(type P ^props {^x Int ^n Int?}) (fn ^^jit f [p] p/n) (fn ^^jit g [p] p/zz) [(f (P ^x 1)) (f (P ^x 1 ^n 4)) (try (g (P ^x 1)) catch Throwable \"failed\") (g {})]",
  "(fn ^^jit f [n] n/x) [(try (f 5) catch Throwable \"failed\") (f nil)]",
  # Parameter and result types are still checked.
  "(type P ^props {^x Int}) (type Q ^props {^x Int}) (fn f [p : P] : Int (* p/x 2)) (repeat i in 700 (f (P ^x i))) [(f (P ^x 4)) (try (f (Q ^x 4)) catch Throwable \"failed\") (try (f {^x 4}) catch Throwable \"failed\")]",
  "(fn f [xs : (List Int)] (+ xs/0 1)) (repeat i in 700 (f [i])) [(f [4]) (try (f [2.5]) catch Throwable \"failed\") (try (f [1 \"a\"]) catch Throwable \"failed\")]",
  "(type P ^props {^x Int}) (fn f [p : P n] (if (== n 0) p/x else (f p (- n 1)))) (f (P ^x 3) 900)",
  # Heap values between functions, in variables, and handed back.
  "(fn inner [m] m/in) (fn ^^jit f [m] (let a (inner m)) (+ a/v ($size a/xs))) (f {^in {^v 4 ^xs [1 2 3]}})",
  "(let data [[1 2] [3 4]]) (fn ^^jit f [i] data/%i/0) [(f 0) (f 1)]",
  "(var data [1 2]) (fn f [i] data/%i) (var out []) (repeat i in 700 (f 0)) (out .push (f 1)) (set data [7 8]) (out .push (f 1)) (data .push 9) (out .push (f 2)) out",
  "(var cur {^v 1 ^next {^v 2 ^next {^v 3 ^next nil}}}) (var t 0) ($jit (while cur (set t (+ t cur/v)) (set cur cur/next))) [t cur]",
  "(var xs [[1 [2]] 5]) (var y 0) ($jit (do (set y xs/0) (set xs y/1))) [xs y]",
  "(fn f [xs] ($jit xs/0)) (let a (f [[1 2] 3])) (a .push 9) a",
  "(fn f [xs i] (let r (if (> i 0) xs/0 else xs/1)) ($size r)) (repeat i in 700 (f [[1] [2 3]] i)) [(f [[1] [2 3]] 0) (f [[1] [2 3]] 1)]",
  # Loops over Lists: control, nesting, taken over while running.
  "(fn f [xs] (var t 0) (for x in xs (if (== x 3) (continue)) (if (> x 6) (break)) (set t (+ t x))) t) [(f [1 2 3 4]) (f [1 9 2])]",
  "(fn f [xs] (var t 0) (for a in xs (for b in xs (if (> b a) (break)) (set t (+ t (* a b)))) (for i in ($range 0 a) (set t (- t i)))) t) (f [1 2 3 4 5 6 7 8 9 10 11 12])",
  "(let log []) (fn f [xs] (log .push ($size xs)) (var t 0) (for x in xs (set t (+ t x/v))) t) (let rows []) (repeat i in 60 (rows .push {^v i})) [(f rows) (f rows) log]",
  "(fn f [xs] (var t 0) (for x in xs (set x (+ x 1)) (set t (+ t x))) t) (f [1 2 3 4 5])",
  "(fn f [m] (var t 0) (for x in m (set t (+ t 1))) t) [(try (f 5) catch Throwable \"failed\") (f [1])]",
  # Writes between runs are seen; writes inside keep a function interpreted.
  "(let m {^a 1}) (fn ^^jit f [m] (* m/a 2)) (var out []) (repeat i in 5 (set m/a i) (out .push (f m))) out",
  "(fn ^^jit f [m] (set m/a (+ m/a 1)) m/a) (let m {^a 1}) [(f m) (f m) m/a]",
  # `?? `, truth and equality.
  "(fn ^^jit f [a b] (?? a b)) [(f 1 2) (f nil 2) (f false 2) (f nil nil)]",
  "(fn ^^jit f [m] (if m 1 else 2)) [(f {}) (f []) (f nil) (f 0)]",
  "(fn ^^jit f [a b] (== a b)) [(f [1] [1]) (f [1] 1) (f nil [1]) (f {} {}) (f {} [])]",
  # Messages read their receiver.
  "(type P ^props {^x Int ^y Int} (message norm [] (+ (* self/x self/x) (* self/y self/y))) (message at [i] (if (== i 0) self/x else self/y))) (let p (P ^x 3 ^y 4)) (var t 0) (repeat i in 700 (set t (+ t (p .norm) (p .at (// i 2))))) t"]

suite "JIT":
  test "the interpreter runs at all, so that agreeing with it means something":
    check outcome("(+ 1 2)", false) == "3"
    check outcome("(let xs [1]) (xs .push 2) xs", false) == "[1 2]"

  test "a region hands back its variables beside an instance's fields":
    const head = "(type P ^props {^a Int ^b Int}) (type F ^props {^a Float ^b Float ^c Float}) " &
      "(type M ^props {^s Str ^x Float ^n Int ^y Float}) (type N ^props {^p P ^k Int}) "
    for (source, expected) in {
        "(var x 1) (let p ($jit (do (set x 42) (P ^a 3 ^b 7)))) [x p/a p/b]": "[42 3 7]",
        "(var x 1) (var y 2.5) (let p ($jit (do (set x 42) (set y 0.5) (F ^a 1.5 ^b 2.5 ^c 3.5)))) [x y p/a p/b p/c]":
          "[42 0.5 1.5 2.5 3.5]",
        "(var s \"a\") (var t \"b\") (let p ($jit (do (set s \"long enough\") (set t s) (M ^s \"m\" ^x 1.5 ^n 9 ^y 2.5)))) [s t p/s p/x p/n p/y]":
          "[\"long enough\" \"long enough\" \"m\" 1.5 9 2.5]",
        "(var x 1) (var y 2) (var z 3) (let p ($jit (do (set x 4) (set y 5) (set z 6) (N ^p (P ^a 7 ^b 8) ^k 9)))) [x y z p/p/a p/p/b p/k]":
          "[4 5 6 7 8 9]",
        "(var out []) (var x 0) (repeat i in 3 (let p ($jit (do (set x (+ x 10)) (if (== i 1) nil else (P ^a i ^b x))))) (out .push [x (?? p/b -1)])) out":
          "[[10 10] [20 -1] [30 30]]",
        "(fn f [n] (var x n) (let p ($jit (do (set x (* x 2)) (P ^a x ^b 7)))) [x p/a p/b]) [(f 1) (f 5)]":
          "[[2 2 7] [10 10 7]]"}.items:
      check outcome(head & source, false) == expected
      check outcome(head & source, true) == expected
      when defined(geneJitStats) and jitSupported:
        let before = jitEntries
        discard outcome(head & source, true)
        check jitEntries > before

  test "code goes when its program does":
    when defined(geneJitStats) and jitSupported:
      const sources = [
        "($jit (do (var t 0) (for i in ($range 0 9) (set t (+ t i))) t))",
        "(fn ^^jit f [xs] (+ ($size xs) (+ 1 2 3))) (f [1 2])",
        "(fn even [n] (if (== n 0) (+ 1 2 3) else (odd (- n 1)))) " &
          "(fn odd [n] (var t 0) (for i in ($range 0 2) (set t i)) (if (== n 0) t else (even (- n 1)))) [(even 9) (odd 9)]"]
      for source in sources:
        let before = liveCodeBlocks
        let entries = jitEntries
        for _ in 0 ..< 20:
          withHotWork(1): discard outcome(source, true)
        check jitEntries > entries
        # A thread's caches may keep the last program.
        check liveCodeBlocks <= before + 2

  test "code other threads may run is not compiled, whatever it contains":
    # The type inside keeps the publication walk from settling the chunk.
    when jitSupported:
      jitWarningSink = proc (text: string) {.gcsafe, raises: [].} = discard
      defer: jitWarningSink = nil
      let chunk = compileSource("(fn work [n] (type Q ^props {^x Int}) ($jit (+ n 1))) " &
        "(let before (scope (await (spawn (work 1))))) [before (work 2)]")
      check run(chunk, newGlobalScope()).print() == "[2 3]"
      let body = chunk.functions[0].chunk
      check body.jitShared
      check not body.spawnPublished
      check body.jitRegions.len == 0
      check chunk.functions[0].jit.heat == 0

  test "known programs give the interpreter's results and errors":
    for source in programs: check agrees(source)

  test "taking over a running loop changes nothing":
    for source in loopPrograms: check agrees(source)

  test "reads of Lists, Maps and instances agree":
    for source in readPrograms: check agrees(source)

  test "Strs: equality, constants, variables and results":
    for source in strPrograms: check agrees(source)
    when jitSupported:
      for source in [
          "(fn f [a b] (== a b)) (f \"abc\" \"abd\")",
          "(fn f [s : Str] : Str (if (== s \"\") \"empty\" else s)) (f \"\")",
          "(fn f [n] (var s \"a\") (repeat i in n (if (== s \"a\") (set s \"b\") else (set s \"a\"))) s) (f 9)",
          "(fn f [m] (== m/kind \"on\")) (f {^kind \"on\"})"]:
        checkpoint source
        check phasesAt(1, source.replace("(fn f", "(fn ^^jit f")) == @[jpReady]
      # A name from outside, and both spellings of the type.
      check phasesAt(1, "(let k \"a\") (fn ^^jit f [m] m/%k) (f {^a 1})") == @[jpReady]
      check phasesAt(1, "(let k ($str/repeat \"ab\" 9)) (let m {}) (m .put k 5) (fn ^^jit f [m] (m .get k)) (f m)") == @[jpReady]
      check phasesAt(1, "(fn is [s : String] (== s \"a\")) (fn ^^jit f [n] (if (is \"a\") n else 0)) (f 1)")[1] == jpReady

  test "writes to Buffers, and taking them back":
    for source in writePrograms: check agrees(source)
    when jitSupported:
      check phasesAt(1, "(fn ^^jit f [b x] (b .set 0 ($to_int x)) nil) (f ($buffer U8 1) 2.5)") == @[jpReady]
      # A Buffer is as it was when nothing makes the writes again.
      let source = "(fn f [b d] (b .set 0 9) (/ 1 d)) (let b ($buffer U8 [1])) (repeat i in 700 (f b 1)) (b .set 0 1) (try (f b 0) catch Throwable nil) (b .get 0)"
      check agrees(source)

  test "square roots and floors":
    for source in mathPrograms: check agrees(source)
    when jitSupported:
      check phasesAt(1, "(fn ^^jit f [x] ($math/sqrt ($math/floor x))) (f 2.5)") == @[jpReady]
      check phasesAt(1, "(import $math/sqrt) (fn ^^jit f [x] (sqrt x)) (f 2.5)") == @[jpReady]

  test "Buffers: every packing, bounds and places to hold one":
    for source in bufferPrograms: check agrees(source)
    when jitSupported:
      for kind in ["I8", "U8", "I16", "U16", "I32", "U32", "I64", "U64", "F32", "F64"]:
        let item = if kind[0] == 'F': "1.0" else: "1"
        let zero = if kind[0] == 'F': "0.0" else: "0"
        let source = "(fn ^^jit f [b n] (var t " & zero & ") (for i in ($range 0 n) (set t (+ t (b .get i) (b .len)))) t) " &
          "(f ($buffer " & kind & " [" & item & " " & item & "]) 2)"
        checkpoint source
        check phasesAt(1, source) == @[jpReady]

  test "instances: made, passed, returned, and told from their copies":
    for source in instancePrograms:
      check agrees(source)
      when jitSupported:
        checkpoint source
        let chunk = compileSource(source)
        withHotWork(1): discard run(chunk, newGlobalScope())
        for fn in chunk.functions:
          if fn.name == "f": check fn.jit.phase == jpReady
    for source in instanceOthers: check agrees(source)

  test "types and functions of another module":
    let dir = getTempDir() / ("gene_jit_modules_" & $getCurrentProcessId())
    createDir dir
    defer: removeDir dir
    writeFile dir / "vectors.gene", typedVec & "(let origin (vec 0.0 1.0)) (let all [(vec 1.0 2.0) (vec 3.0 4.0)]) (fn bad [k] (/ 1 k))"
    let source = "(import V vec origin all bad ^from \"./vectors\") " &
      "(fn ^^jit f [a : V, k] : V (var t origin) (for v in all (set t (t .add (v .scale k)))) (t .add (a .unit))) " &
      "(fn ^^jit g [k] (+ (bad k) 1)) " &
      "[(f (vec 3.0 4.0) 2.0) (f (vec 1.0 0.0) 0.5) (g 1) (try (g 0) catch Throwable \"failed\")]"
    proc result(enabled: bool): tuple[printed: string, compiled: int] =
      let saved = jitEnabled
      jitEnabled = enabled
      defer: jitEnabled = saved
      let chunk = compileSource(source)
      result.printed = run(chunk, newGlobalScope(newApplication(dir))).print()
      for fn in chunk.functions: result.compiled += ord(fn.jit.phase == jpReady)
    let interpreted = result(false)
    let compiled = result(true)
    check interpreted.printed == compiled.printed
    check interpreted.compiled == 0
    when jitSupported: check compiled.compiled == 2

  test "a loop fastLoop runs in part is taken over too":
    when jitSupported:
      # The nested send has no fast path: every item leaves fastLoop for it.
      let source = vecType & "(fn f [n] (var t 0.0) (for y in ($range 0 n) (for x in ($range 0 n) (let c (vec (* 1.0 x) 2.0)) (set t (+ t (c .dot ((vec 1.0 0.5) .scale 0.25)))))) t) (f 60)"
      check agrees(source)
      let chunk = compileSource(source)
      withHotWork(50): discard run(chunk, newGlobalScope())
      check chunk.functions[^1].jit.loopCode != nil

  test "message sends agree":
    for source in sendPrograms: check agrees(source)

  test "a Map's .get by a literal name compiles":
    when jitSupported:
      let source = "(fn ^^jit f [m] (+ (m .get \"a\") (?? (m .get \"b\") 5))) " &
        "[(f {^a 1 ^b 2}) (f {^b 3 ^a 4})]"
      check phasesAt(1, source) == @[jpReady]
      check outcome(source, true) == "[3 7]"
      # The code alone holds the name once no Map does.
      check agrees("(fn ^^jit f [m] (?? (m .get \"only_here\") 5)) (var out []) " &
        "(repeat i in 20 (out .push (f {^other 1})) " &
        "(out .push (f ($json/parse \"{\\\"only_here\\\": 7}\")))) out")

  test "a compiled ^^jit function that gives up once is not reported":
    when jitSupported:
      var warnings {.global.}: int
      warnings = 0
      resetJitWarnings()
      jitWarningSink = proc (text: string) {.gcsafe, raises: [].} =
        {.cast(gcsafe).}: inc warnings
      defer: jitWarningSink = nil
      let source = "(type P ^props {^x Int ^y Int?}) (fn ^^jit f [p] (?? p/y 42)) " &
        "[(f (P ^x 1 ^y 10)) (f (P ^x 1)) (f (P ^x 1 ^y 11))]"
      check outcome(source, true) == "[10 42 11]"
      check warnings == 0

  test "parameters nothing reads do not disturb the ones that are":
    check agrees("(fn ^^jit f [a b c d] (- (* c 2) 1)) [(f 1 2 3 4) (f 1.5 2 3 nil)]")
    check agrees("(fn ^^jit f [a b c d] (if (== b 0) d else (f 7 (- b 1) 9 (+ d b)))) (f 1 50 2 3)")
    check agrees("(fn ^^jit f [a b c d e g h i] (if (== h 0) (+ i d) else (f 1.5 b 2 (+ d 1) 3 4 (- h 1) i))) (f 1.0 2 3 4 5 6 70 8)")

  test "float constants survive a self tail call":
    check agrees("(fn ^^jit f [n x] (if (== n 0) (+ x 2.5) else " &
      "(do (var y (* x 0.5)) (var z (+ y 1.25)) (f (- n 1) (- (* z 1.75) (/ y 3.5)))))) (f 40 1.0)")

  test "a loop in a scope of its own leaves the function's standing alone":
    check agrees("(let log []) (fn f [n] (repeat k in 2 (var t 0) (let g (fn [] t)) " &
      "(repeat i in n (set t (+ t i))) (log .push (g))) log) [(f 60) (f 3)]")

  test "a $jit body is what it would be without the mark":
    for source in regionPrograms:
      check agrees(source)
      let bare = source.multiReplace(("($jit ", "(do "))
      check outcome(source, true) == outcome(bare, false)
      # As the body of a function rather than a module.
      check agrees("(fn wrapped [] " & source & ") (wrapped)")

  test "a ^^jit function is what it would be without the mark":
    for source in markedPrograms:
      check agrees(source)
      check outcome(source, true) ==
        outcome(source.multiReplace(("^^jit ", "")), false)
      # Only this one is meant to fail as a whole.
      check outcome(source, false).startsWith("error") ==
        ("(* n 1.5)" in source)

  test "^^jit is refused where it cannot work":
    check "a constructor cannot be ^^jit" in
      outcome("(type P (ctor ^^jit [] nil))", true)
    check "a fexpr cannot be ^^jit" in outcome("(fn ^^jit f! [x] x)", true)
    check "^jit requires a literal Bool" in outcome("(fn ^jit 3 f [x] x)", true)

  test "$jit as a value is a function that returns its argument":
    check outcome("(let f $jit) [(f 3) (f \"a\")]", true) == "[3 \"a\"]"

  test "$jit takes one expression":
    for source in ["($jit)", "($jit 1 2)", "($jit ^a 1 2)"]:
      check "$jit takes one expression" in outcome(source, true)

  when jitSupported:
    test "a ^^jit function compiles at its first call":
      check phases("(fn ^^jit f [n] (+ n 1)) (f 1)") == @[jpReady]
      check phases("(fn ^^jit f [n] n) (f 1)") == @[jpReady]
      check phases("(fn ^^jit f [n] (+ n 1))") == @[jpCold]
      check phases("(fn f [n] (+ n 1)) (f 1)") == @[jpCold]

    test "a $jit body that is not compiled says why, once":
      var warnings {.global.}: seq[string]
      proc warningsOf(source: string): seq[string] =
        warnings = @[]
        resetJitWarnings()
        jitWarningSink = proc (text: string) {.gcsafe, raises: [].} =
          {.cast(gcsafe).}: warnings.add text
        defer: jitWarningSink = nil
        discard outcome(source, true)
        warnings
      template reason(source, wanted: string) =
        let got = warningsOf(source)
        checkpoint source
        checkpoint $got
        check got.len == 1
        if got.len == 1: check wanted in got[0]
      for source in ["($jit (+ 1 2))",
          "(var n 9) (var x ($jit (do (var t 0) (for i in ($range 0 n) (set t (+ t i))) t)))",
          "(var a 1) (var b 2.0) ($jit (+ a b 3))",
          "(fn f [n] (var t 0) (repeat i in n ($jit (if (> i 2) (set t (+ t i))))) t) (f 9)",
          "(fn f [n] (let xs []) (repeat i in n (var s 0) ($jit (repeat j in n (set s (+ s j)))) (xs .push s)) xs) (f 20)",
          "(fn f [n] ($jit (if (< n 2) n else (+ (f (- n 1)) (f (- n 2)))))) (f 12)"]:
        checkpoint source
        check warningsOf(source) == newSeq[string]()
      reason("(repeat i in 3 ($jit (do ($println \"\") 1)))", "uses $println")
      reason("(var s #B16#ff) ($jit (== s 1))", "reads `s`, which is a Bytes")
      reason("(let m {^s #B16#ff}) ($jit (== m/s 1))", "reads field `s`, which is a Bytes")
      reason("(let xs [#B16#ff]) ($jit (for x in xs (== x 1)))", "reads an item, which is a Bytes")
      reason("(var s \"a\") ($jit (< s \"b\"))", "orders a Str")
      reason("(fn ^^jit f [m] (for x in m 1)) (f {})", "loops over a Map")
      reason("(fn ^^jit f [m] (+ m/a 1)) (for i in ($range 0 90) (f {^a (if (== (// i 2) 0) 1 else 2.5)}))",
             "keep changing")
      reason("($jit [1 2])", "makes a List")
      reason("(let xs []) ($jit (xs .push 1))", "sends .push")
      reason("(let m {^a 1}) ($jit (set m/a 1))", "changes a field or an item")
      reason("(fn f [] ($jit (return 1))) (f)", "returns from the function around it")
      reason("(fn f [n] ($jit (for i in ($range 0 n) (if (> i 2) (return i)))) 0) (f 9)",
             "stays interpreted")
      reason("(var k 1) (fn g [x] (+ x k)) ($jit (do (set k 5) (g 1)))",
             "assigns `k`, which a function it calls uses")
      reason("(var r 0) (repeat i in 40 (set r 1) ($jit (repeat j in 90 (set r (* r 3)))))",
             "it kept meeting an Int past 64 bits")
      reason("(var k 0) (fn g [x] (+ x k)) (repeat i in 40 (set k i) ($jit (g 1)))",
             "keep changing")
      for source in ["(fn ^^jit f [n] (+ n 1)) (f 1) (f 2.5)",
          "(fn ^^jit f [x ^by : Int = 2] (* x by)) (f 3 ^by 4)",
          "(fn ^^jit f [n]  : Nil (if (> n 3) 1)) (f 1)",
          "(fn ^^jit f [n] (+ n 1)) ($map [1 2] f)",
          "(fn ^^jit f [n s] (+ n 1)) (f 1 \"unused\")",
          "(fn ^^jit f [n] ($println n))"]:
        checkpoint source
        check warningsOf(source) == newSeq[string]()
      reason("(fn ^^jit f [n] ($println n)) (f 1) (f 2)",
             "the ^^jit function `f` stays interpreted: uses $println")
      reason("(fn ^^jit f [n] (+ n 1)) (try (f \"a\") catch Throwable 1)",
             "arithmetic on a Str")
      reason("(fn ^^jit ^^generator f [] (yield 1)) ($into (f) [])", "yields")
      reason("(let g (fn ^^jit [x] [x])) (g 1)", "makes a List")
      reason("(type P ^props {^x Int} (message bump ^^jit [] (set self/x 2))) ((P ^x 1) .bump)",
             "changes a field or an item")
      reason("(fn ^^jit f [n] (var r 1) (repeat i in n (set r (* r 3))) r) (repeat i in 40 (f 90))",
             "it kept meeting an Int past 64 bits")
      # Later lines are named.
      reason("($jit (do 1\n2\n[3]))", "(line 3)")
      # Interpreting everything on request is not worth a warning.
      let saved = jitEnabled
      jitEnabled = false
      jitWarningSink = proc (text: string) {.gcsafe, raises: [].} =
        {.cast(gcsafe).}: warnings.add text
      warnings = @[]
      discard run(compileSource("($jit [1])"), newGlobalScope())
      check warnings.len == 0
      jitWarningSink = nil
      jitEnabled = saved

  test "a $jit body survives a build artifact":
    let source = "(var n 9) (var x ($jit (do (var t 0) (repeat i in n (set t (+ t i))) t))) [x t]"
    let chunk = compileSource(source)
    check run(chunk, newGlobalScope()).print() == "[36 36]"
    # After a run, so that the machine code is there to be left out.
    let decoded = decodeExecutableGirBinary(
      encodeExecutableGirBinary(ExecutableGir(entryIdentity: "m",
        modules: @[CompiledModule(identity: "m", sourcePath: "m.gene", chunk: chunk,
          compileInterface: CompileNamespaceInterface())]))).modules[0].chunk
    check decoded.jitRegions.len == 0
    check run(decoded, newGlobalScope()).print() == "[36 36]"

  test "random programs give the interpreter's results":
    let count = when defined(geneJitFuzz): 20000 else: 400
    let entriesBefore = when defined(geneJitStats): jitEntries else: 0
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
    check failed < finished div 3
    when defined(geneJitStats): check (jitEntries - entriesBefore) > finished div 2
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

    test "a function marked ^!jit is never compiled, however it is reached":
      proc compiledNothing(source: string): bool =
        ## Whatever is hot in `source`, no function or loop of it has code.
        let chunk = compileSource(source)
        when defined(geneJitStats):
          let before = jitEntries
        withHotWork(1): discard run(chunk, newGlobalScope())
        when defined(geneJitStats):
          if jitEntries != before: return false
        for fn in chunk.functions:
          if fn.jit.code != nil or fn.jit.loopCode != nil: return false
        true
      const slow = "(fn ^!jit slow [n] (if (< n 2) n else (+ (slow (- n 1)) (slow (- n 2))))) "
      for source in [
          slow & "(slow 15)",
          "(fn ^!jit f [n] (var s 0) (for i in ($range 0 n) (set s (+ s i))) s) (f 900) (f 900)",
          "(fn ^!jit f [n] (var s 0) (while (< s n) (set s (+ s 1))) s) (f 900) (f 900)",
          # Code that would call it, from a function, a running loop, or a send.
          slow & "(fn g [n] (+ 1 (slow n))) (repeat i in 40 (g 5))",
          slow & "(fn g [n] (var s 0) (for i in ($range 0 n) (set s (+ s (slow 5)))) s) (g 900)",
          "(type P ^props {^x Int} (message twice ^!jit [] (* 2 self/x))) " &
            "(fn g [p] (+ 1 (p .twice))) (let p (P ^x 4)) (repeat i in 40 (g p))",
          "(let f (fn ^!jit [x] (if (> x 1) (* x 2) else x))) (repeat i in 40 (f i))"]:
        checkpoint source
        check compiledNothing(source)
        check agrees(source)
      # Without the mark the same shapes do compile.
      check not compiledNothing(slow.replace("^!jit ", "") & "(slow 15)")
      # The mark is one function's: neither those it calls nor those in it.
      let chunk = compileSource("(fn sq [x] (if (> x 0) (* x x) else 0)) " &
        "(fn ^!jit f [n] (var s 0) (repeat i in n (set s (+ s (sq i)))) s) (f 300)")
      withHotWork(1): discard run(chunk, newGlobalScope())
      check chunk.functions[0].jit.phase == jpReady
      check chunk.functions[1].jit.code == nil

    test "a caller of a ^!jit function says why it is interpreted":
      var warnings: seq[string]
      resetJitWarnings()
      jitWarningSink = proc (text: string) {.gcsafe, raises: [].} =
        {.cast(gcsafe).}: warnings.add text
      defer: jitWarningSink = nil
      check outcome("(fn ^!jit f [x] (if (> x 1) x else 0)) ($jit (+ 1 (f 4)))", true) == "5"
      check warnings.len == 1
      if warnings.len == 1:
        check "stays interpreted: calls `f`, which is marked ^!jit" in warnings[0]

  test "^!jit is kept in a build artifact, and refuses $jit within":
    let chunk = compileSource("(fn ^!jit f [n] n) (fn g [n] n)")
    check chunk.functions[0].interpretOnly
    check not chunk.functions[1].interpretOnly
    let artifact = ExecutableGir(entryIdentity: "jit",
      modules: @[CompiledModule(identity: "jit", chunk: chunk,
        macroExports: initTable[string, MacroDef](),
        compileInterface: newCompileNamespaceInterface())])
    for decoded in [decodeExecutableGirBinary(encodeExecutableGirBinary(artifact)),
                    decodeExecutableGir(encodeExecutableGir(artifact))]:
      check decoded.modules[0].chunk.functions[0].interpretOnly
      check not decoded.modules[0].chunk.functions[1].interpretOnly
    check "marked ^!jit" in outcome("(fn ^!jit f [n] ($jit (+ n 1))) (f 1)", true)
    check "marked ^!jit" in outcome("(fn ^!jit f! [x] ($jit (+ 1 2))) (f! 1)", true)
    check outcome("(fn ^!jit f [n] ((fn [m] ($jit (+ m 1))) n)) (f 1)", true) == "2"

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

  test "typed Buffer and Map annotations compile and guard element types":
    const bufTyped = [
      "(fn helper [b : (Buffer U8) i : Int] : Int (b .get i)) " &
        "(fn ^^jit f [b : (Buffer U8) n : Int] : Int (var t 0) (for i in ($range 0 n) (set t (+ t (helper b i)))) t) " &
        "[(f ($str/to_utf8 \"abc\") 3) (f ($buffer U8 [10 20 30]) 3) (try (f ($buffer C/UInt8 [1 2 3]) 3) catch Throwable \"failed\") (try (f ($buffer I32 [1 2 3]) 3) catch Throwable \"failed\")]",
      # Unannotated caller passing a Buffer into an annotated helper must still guard elemType.
      "(fn helper [b : (Buffer U8)] : Int (b .get 0)) " &
        "(fn ^^jit f [b] (helper b)) " &
        "[(f ($str/to_utf8 \"A\")) (f ($buffer U8 [66])) (try (f ($buffer C/UInt8 [67])) catch Throwable \"failed\") (try (f ($buffer I32 [68])) catch Throwable \"failed\")]",
      "(fn ^^jit f [b : (Buffer F32) out : (Buffer F32)] : Float (for i in ($range 0 (b .len)) (out .set i (* (b .get i) 2.0))) (out .get 0)) " &
        "(let a ($buffer F32 [1.5 2.5])) (let o ($buffer F32 2)) [(f a o) o/.to_list (try (f ($buffer F64 [1.0]) o) catch Throwable \"failed\")]",
      "(fn ^^jit f [b : Buffer] : Int (b .len)) [(f ($buffer U8 [1 2])) (f ($buffer I32 [1 2 3])) (f ($buffer C/UInt8 [1])) (try (f [1 2]) catch Throwable \"failed\")]",
      "(fn ^^jit f [b : (Buffer Any)] : Int (b .len)) [(f ($buffer I64 [1 2 3 4])) (f ($str/to_utf8 \"xy\"))]",
      "(fn ^^jit f [m : Map] : Int (+ (m .size) (?? (m .get \"a\") 0))) [(f {^a 5 ^b 1}) (f {}) (try (f 1) catch Throwable \"failed\")]",
      "(fn ^^jit f [m : PropMap] : Int (m .size)) [(f {^a 1 ^b 2}) (f {}) (try (f {{ \"a\": 1 }}) catch Throwable \"failed\")]"
    ]
    for source in bufTyped:
      checkpoint source
      check agrees(source)
    when jitSupported:
      let entrySrc = "(fn helper [b : (Buffer U8) i : Int] : Int (b .get i)) " &
        "(fn ^^jit f [b : (Buffer U8)] : Int (var t 0) (for i in ($range 0 (b .len)) (set t (+ t (helper b i)))) t) " &
        "(let s ($str/to_utf8 \"hello\")) [(f s) (f s) (f s)]"
      check agrees(entrySrc)
      check phasesAt(1, entrySrc)[1] == jpReady
      when defined(geneJitStats):
        let before = jitEntries
        discard outcome(entrySrc, true)
        # First call builds bindPlans, subsequent calls enter compiled code.
        check jitEntries >= before + 2
      # Switching from $str/to_utf8 (Sym U8) to ($buffer U8) (Type U8) recompiles cleanly.
      let switchSrc = "(fn helper [b : (Buffer U8) i : Int] : Int (b .get i)) " &
        "(fn ^^jit f [b : (Buffer U8)] : Int (var t 0) (for i in ($range 0 (b .len)) (set t (+ t (helper b i)))) t) " &
        "(let s ($str/to_utf8 \"hello\")) (let u ($buffer U8 [1 2 3])) [(f s) (f s) (f u) (f u) (f u) (f u)]"
      check agrees(switchSrc)
      check phasesAt(1, switchSrc)[1] == jpReady
      check phasesAt(1, "(fn ^^jit f [m : Map] : Int (m .size)) (f {^a 1}) (f {^a 1})") == @[jpReady]
      check phasesAt(1, "(fn ^^jit f [b : Buffer] : Int (b .len)) (f ($buffer I32 [1 2])) (f ($buffer I32 [3]))") == @[jpReady]

  test "Sym and Char: constants, parameters, returns, equality, and instances":
    const symCharPrograms = [
      "(let A `foo) (let B `bar) (fn ^^jit f [s : Sym] : Bool (== s A)) [(f `foo) (f `bar) (f B)]",
      "(fn ^^jit f [s : Symbol] : Sym (if (== s `a) `b else s)) [(f `a) (f `c) (try (f \"a\") catch Throwable \"failed\")]",
      "(fn ^^jit f [c : Char] : Char (if (== c 'a') 'z' elif (== c 'é') '😀' else c)) [(f 'a') (f 'b') (f 'é') (try (f 97) catch Throwable \"failed\")]",
      "(fn ^^jit f [c] (+ (if (== c 'a') 1 else 0) (if (!= c 'b') 2 else 0) (if (== c 97) 4 else 0) (if (== c \"a\") 8 else 0) (if c 16 else 0))) [(f 'a') (f 'b')]",
      "(fn ^^jit f [xs] (var n 0) (for c in xs (if (== c 'x') (set n (+ n 1)))) n) [(f ['x' 'y' 'x' 'z']) (f ['a'])]",
      "(fn ^^jit f [m] (== m/tag `ok)) [(f {^tag `ok}) (f {^tag `err}) (f {^tag 1})]",
      "(type Tok ^props {^kind Sym ^ch Char ^pos Int}) (fn ^^jit f [k : Sym c : Char i : Int] : Tok (Tok ^kind k ^ch c ^pos (+ i 1))) [(f `id 'a' 4) (f `num '0' 9)]"
    ]
    for source in symCharPrograms:
      checkpoint source
      check agrees(source)
    when jitSupported:
      check phasesAt(1, "(fn ^^jit f [s : Sym] : Sym (if (== s `a) `b else s)) (f `a)") == @[jpReady]
      check phasesAt(1, "(fn ^^jit f [c : Char] : Char (if (== c 'a') 'z' else c)) (f 'a')") == @[jpReady]
      check phasesAt(1, "(type Tok ^props {^kind Sym ^ch Char}) (fn ^^jit f [k : Sym c : Char] : Tok (Tok ^kind k ^ch c)) (f `id 'a')") == @[jpReady]

  test "must-bail error branches compile and roll back cleanly":
    const errorBranchPrograms = [
      "(type BadInput : Error ^props {^val Int}) " &
        "(fn ^^jit f [x : Int] : Int (if (< x 0) (fail (BadInput ^val x ^msg $\"bad ${x}\"))) (* x 2)) " &
        "[(f 5) (f 0) (try (f -3) catch BadInput e [e/val e/.message])]",
      "(fn ^^jit f [x : Int] : Int (if (== x 0) (panic \"zero\")) (/ 100 x)) " &
        "[(f 4) (f 5) (try (f 0) catch Throwable e \"panicked\")]",
      # Buffer writes before an error branch must roll back and run once in interpreter.
      "(fn ^^jit f [b : (Buffer I32) x : Int] : Int (b .set 0 (+ (b .get 0) 1)) (if (< x 0) (fail \"neg\")) (b .set 1 x) x) " &
        "(let b ($buffer I32 [0 0])) [(f b 5) b/.to_list (try (f b -1) catch Throwable \"failed\") b/.to_list]",
      # Always-failing function stays interpreted and gives exact error.
      "(fn ^^jit f [x : Int] (fail \"always\")) (try (f 1) catch Throwable e e/.message)",
      # Error branch inside a loop with string interpolation.
      "(fn ^^jit f [xs] (var s 0) (for x in xs (if (< x 0) (fail $\"neg ${x}\")) (set s (+ s x))) s) " &
        "[(f [1 2 3]) (try (f [1 -2 3]) catch Throwable e e/.message)]"
    ]
    for source in errorBranchPrograms:
      checkpoint source
      check agrees(source)
    when jitSupported:
      check phasesAt(1, "(fn ^^jit f [x : Int] : Int (if (< x 0) (fail $\"bad ${x}\")) (* x 2)) (f 5)") == @[jpReady]
      check phasesAt(1, "(fn ^^jit f [x : Int] (fail \"always\")) (try (f 1) catch Throwable nil)") == @[jpNever]
      var warnings {.global.}: seq[string]
      warnings = @[]
      resetJitWarnings()
      jitWarningSink = proc (text: string) {.gcsafe, raises: [].} =
        {.cast(gcsafe).}: warnings.add text
      defer: jitWarningSink = nil
      check outcome("(let x 5) ($jit (do (if (< x 0) (fail $\"neg ${x}\")) (* x 3)))", true) == "15"
      check warnings.len == 0

  test "simple match compiles with exact interpreter parity":
    const matchPrograms = [
      # Int literals, alternations, wildcard, else.
      "(fn ^^jit f [x : Int] : Int (match x when 0 10 when (| 1 2 3) (* x 10) when 4 400 else -1)) " &
        "[(f 0) (f 1) (f 2) (f 3) (f 4) (f 5) (f -1)]",
      # Plain binder and lexical shadowing.
      "(let n 100) (fn ^^jit f [x : Int] : Int (match x when 0 0 when n (+ n 1))) [(f 0) (f 5) n]",
      # Unquote %CONST (module constant and local variable).
      "(let A 10) (let B 20) (fn ^^jit f [x : Int k : Int] : Int (match x when %A 1 when (| %B %k) 2 else 3)) " &
        "[(f 10 99) (f 20 99) (f 99 99) (f 7 99)]",
      # Strings, Chars, Bools, Nil, Syms.
      "(fn ^^jit f [s : Str] : Int (match s when \"a\" 1 when (| \"b\" \"c\") 2 else 0)) " &
        "[(f \"a\") (f \"b\") (f \"c\") (f \"d\")]",
      "(fn ^^jit f [c : Char] : Int (match c when '+' 1 when (| '-' '*') 2 else 0)) " &
        "[(f '+') (f '-') (f '*') (f 'x')]",
      "(let S_OK `ok) (let S_ERR `err) (fn ^^jit f [s : Sym] : Int (match s when %S_OK 1 when %S_ERR -1 else 0)) " &
        "[(f `ok) (f `err) (f `other)]",
      "(fn ^^jit f [x : Float] : Int (match x when 0.0 1 when 1.5 2 else 0)) " &
        "(let nan (- (* 1e300 1e300) (* 1e300 1e300))) [(f 0.0) (f -0.0) (f 1.5) (f nan) (f 2.0)]",
      # Match with must-bail else arm and non-exhaustive match ^!exhaustive.
      "(fn ^^jit f [x : Int] : Int (match x when 1 10 when 2 20 else (fail $\"unexpected ${x}\"))) " &
        "[(f 1) (f 2) (try (f 3) catch Throwable e e/.message)]",
      "(fn ^^jit f [x : Int] : Int (match ^!exhaustive x when 1 10 when 2 20)) " &
        "[(f 1) (f 2) (try (f 3) catch MatchFault \"no match\")]",
      # Match inside loop with break, continue, return, and mutating outer local.
      "(fn ^^jit f [xs] (var total 0) (for x in xs (match x when 0 (continue) when 99 (break) when 42 (return -1) when v (set total (+ total v)))) total) " &
        "[(f [1 0 2 3]) (f [1 2 99 100]) (f [1 42 3])]",
      # Tail-recursive match.
      "(fn ^^jit f [n : Int acc : Int] : Int (match n when 0 acc when 1 (+ acc 1) else (f (- n 1) (+ acc n)))) " &
        "[(f 0 0) (f 1 0) (f 10 0)]",
      # Match inside a $jit region.
      "(let x 2) ($jit (match x when 1 10 when (| 2 3) 20 else 30))",
      # Complex destructuring match (rest pattern) stays interpreted and agrees.
      "(fn ^^jit f [xs] (match xs when [a b...] a else 0)) [(f [3 4]) (f [1])]"
    ]
    for source in matchPrograms:
      checkpoint source
      check agrees(source)
    when jitSupported:
      check phasesAt(1, "(fn ^^jit f [x : Int] : Int (match x when 0 10 when (| 1 2) 20 else -1)) (f 1)") == @[jpReady]
      check phasesAt(1, "(let A 10) (fn ^^jit f [x : Int] : Int (match x when %A 1 else (fail \"bad\"))) (f 10)") == @[jpReady]
      check phasesAt(1, "(fn ^^jit f [xs] (match xs when [a b...] a else 0)) (f [1 2])") == @[jpNever]

  test "math, bitwise, presence, assert, Str, and Map builtins compile":
    const builtinPrograms = [
      # ceil, trunc, abs, sign (each in its own compiled function so JIT actually runs!)
      "(fn ^^jit fceil [x] ($math/ceil x)) (fn ^^jit ftrunc [x] ($math/trunc x)) " &
        "(fn ^^jit fabs [x] ($math/abs x)) (fn ^^jit fsign [x] ($math/sign x)) " &
        "(let nan (- (* 1e300 1e300) (* 1e300 1e300))) " &
        "(var out []) (for x in [0.0 -0.0 0.5 -0.5 1.5 -1.5 -2.9999999999999996 4503599627370495.5 -4503599627370495.5 1e300 -1e300 (* 1e300 1e300) (* -1e300 1e300) nan] " &
        "(let a (fceil x)) (let b (ftrunc x)) (let c (fabs x)) (let d (fsign x)) " &
        "(out .push [(if (== a a) a else \"nan\") (if (== b b) b else \"nan\") (if (== c c) c else \"nan\") d])) out",
      "(fn ^^jit iceil [x : Int] ($math/ceil x)) (fn ^^jit itrunc [x : Int] ($math/trunc x)) " &
        "(fn ^^jit iabs [x : Int] ($math/abs x)) (fn ^^jit isign [x : Int] ($math/sign x)) " &
        "(var out []) (for x in [0 7 -7 9223372036854775807 -9223372036854775808] " &
        "(out .push [(iceil x) (itrunc x) (iabs x) (isign x)])) out",
      # min, max, clamp, to_float
      "(fn ^^jit f [a b] ($math/min a b)) (let nan (- (* 1e300 1e300) (* 1e300 1e300))) " &
        "[(f 3 5) (f 5 3) (f 3 5.0) (f 5.0 3) (f 1.5 2.5) (f nan 1.0) (let r (f 1.0 nan)) (== r r)]",
      "(fn ^^jit f [a b] ($math/max a b)) (let nan (- (* 1e300 1e300) (* 1e300 1e300))) " &
        "[(f 3 5) (f 5 3) (f 3 5.0) (f 5.0 3) (f 1.5 2.5) (f nan 1.0) (let r (f 1.0 nan)) (== r r)]",
      "(fn ^^jit f [x lo hi] ($math/clamp x lo hi)) " &
        "[(f 5 0 10) (f -5 0 10) (f 15 0 10) (f 9007199254740993 9007199254740992 9007199254740992) " &
        "(try (f 5 10 0) catch Throwable \"failed\") " &
        "(f 0.5 0.0 1.0) (f -0.5 0.0 1.0) (f 1.5 0.0 1.0) (try (f 0.5 2.0 1.0) catch Throwable \"failed\") " &
        "(f 5 0.0 10)]",
      "(fn ^^jit f [x] ($to_float x)) [(f 0) (f -42) (f 1.5) (try (f \"a\") catch Throwable \"failed\")]",
      # present?, absent?
      "(type P ^props {^x Int}) (fn ^^jit f [x] (+ (if ($present? x) 1 else 0) (if ($absent? x) 10 else 0))) " &
        "[(f nil) (f false) (f 0) (f \"\") (f 'a') (f `sym) (f (P ^x 1))]",
      "(type P ^props {^x Int}) (fn ^^jit f [n : Int] (let p (if (> n 0) (P ^x n) else nil)) (+ (if ($present? p) 1 else 0) (if ($absent? p) 10 else 0))) " &
        "[(f 0) (f 1)]",
      # assert (pass, fail, rollback, bad message type)
      "(fn ^^jit f [b : (Buffer I32) x : Int] : Int (b .set 0 (+ (b .get 0) 1)) ($assert (> x 0) \"must be positive\") (+ x 1)) " &
        "(let b ($buffer I32 [0])) [(f b 5) (b .get 0) (try (f b 0) catch Throwable \"failed\") (b .get 0)]",
      "(fn ^^jit f [x : Bool m] ($assert x m)) [(f true nil) (f true \"ok\") (try (f false \"nope\") catch Throwable \"failed\") (try (f true 123) catch Throwable \"failed\")]",
      # Str byte_size/empty?, List empty?, Map size/map_size/empty?/map_empty?
      "(fn ^^jit f [s : Str] : Int (+ ($str/byte_size s) (s .byte_size) (if (s .empty?) 100 else 0))) " &
        "[(f \"\") (f \"abc\") (f \"é😀\")]",
      "(fn ^^jit f [xs] (xs .empty?)) [(f []) (f [1 2])]",
      "(fn ^^jit f [m : Map] : Int (+ ($map_size m) (m .size) (m .map_size) (if (m .empty?) 10 else 0) (if (m .map_empty?) 100 else 0))) " &
        "[(f {}) (f {^a 1 ^b 2})]",
      # Bitwise operations (via $bit/... and imported)
      "(import $bit/[and or xor not shl shr sar test? set clear]) " &
        "(fn ^^jit f [a : Int b : Int c : Int] : Int " &
        "(+ (and) (and a) (and a b) (and a b c) (or) (or a) (or a b c) (xor) (xor a) (xor a b c) (not a))) " &
        "[(f 0 0 0) (f 255 15 7) (f -1 12345 -6789)]",
      "(fn ^^jit f [v : Int n : Int] : Int ($bit/shl v n)) " &
        "[(f 1 0) (f 1 62) (f 1 63) (f -1 4) (try (f 1 -1) catch Throwable \"failed\") (try (f 1 64) catch Throwable \"failed\")]",
      "(fn ^^jit f [v : Int n : Int] : Int ($bit/shr v n)) " &
        "[(f -1 0) (f -1 1) (f -1 63) (f 256 4) (try (f 1 -1) catch Throwable \"failed\") (try (f 1 64) catch Throwable \"failed\")]",
      "(fn ^^jit f [v : Int n : Int] : Int ($bit/sar v n)) " &
        "[(f -1 0) (f -1 1) (f -1 63) (f -16 2) (f 256 4) (try (f 1 -1) catch Throwable \"failed\") (try (f 1 64) catch Throwable \"failed\")]",
      "(fn ^^jit f [v : Int n : Int] : Int (+ (if ($bit/test? v n) 1 else 0) ($bit/set v n) ($bit/clear v n))) " &
        "[(f 5 0) (f 5 1) (f 5 2) (f -1 63) (try (f 5 -1) catch Throwable \"failed\") (try (f 5 64) catch Throwable \"failed\")]"
    ]
    for source in builtinPrograms:
      checkpoint source
      check agrees(source)
    when jitSupported:
      for source in [
          "(fn ^^jit f [x : Float] : Float (+ ($math/ceil x) ($math/trunc x) ($math/abs x) ($math/sign x))) (f -1.5)",
          "(fn ^^jit f [x : Int y : Int] : Int ($math/clamp ($math/min x y) 0 ($math/max x y))) (f 3 7)",
          "(fn ^^jit f [x : Int] : Float ($to_float x)) (f 3)",
          "(fn ^^jit f [x : Int] : Bool (&& ($present? x) (! ($absent? x)))) (f 3)",
          "(fn ^^jit f [x : Int] : Int ($assert (> x 0) \"ok\") x) (f 3)",
          "(fn ^^jit f [s : Str] : Int (if (s .empty?) 0 else (s .byte_size))) (f \"hi\")",
          "(fn ^^jit f [m : Map] : Int (if (m .empty?) 0 else (m .size))) (f {^a 1})",
          "(fn ^^jit f [xs] : Bool (xs .empty?)) (f [1])",
          "(fn ^^jit f [a : Int b : Int n : Int] : Int ($bit/clear ($bit/set ($bit/xor ($bit/or ($bit/and a b) ($bit/not a)) ($bit/shr ($bit/shl a n) 1)) n) 0)) (f 15 7 2)"]:
        checkpoint source
        check phasesAt(1, source) == @[jpReady]

  test "happy-path try/catch and destructuring before loops compile":
    const tryPrograms = [
      # Unowned try/catch (shares enclosing scope, like genex/tensor's `store`).
      "(fn ^^jit f [b : (Buffer F32) i : Int v : Float] : Float (try (b .set i v) catch TypeFault -1.0)) " &
        "(let b ($buffer F32 [0.0 0.0])) [(f b 0 2.5) (f b 1 1e40) b/.to_list]",
      # Owned try/catch with locals inside try body, plus buffer rollback when catch runs.
      "(fn ^^jit f [b : (Buffer I32) a : Int d : Int] : Int " &
        "(b .set 0 (+ (b .get 0) 1)) " &
        "(try (let q (/ a d)) (+ q 10) catch Throwable -99)) " &
        "(let b ($buffer I32 [0])) [(f b 20 4) (b .get 0) (f b 20 0) (b .get 0)]",
      # try with ensure stays interpreted and still runs ensure on normal exit!
      "(var log 0) (fn ^^jit f [x : Int] : Int (try (+ x 1) ensure (set log (+ log 1)))) " &
        "[(f 5) log (f 10) log]",
      # try with unwind stays interpreted and agrees.
      "(var log 0) (fn ^^jit f [x : Int] : Int (try (/ 10 x) unwind (set log (+ log 1)))) " &
        "[(f 2) log (try (f 0) catch Throwable -1) log]",
      # Destructuring `let [a b]` before a hot loop allows loop takeover!
      "(fn f [pair : (List Int)] : Int (let [lo hi] pair) (var s 0) (for i in ($range lo hi) (set s (+ s i))) s) " &
        "[(f [0 1000]) (f [10 20])]"
    ]
    for source in tryPrograms:
      checkpoint source
      check agrees(source)
    when jitSupported:
      check phasesAt(1, "(fn ^^jit f [b : (Buffer F32) i : Int v : Float] : Float (try (b .set i v) catch TypeFault -1.0)) (f ($buffer F32 [0.0]) 0 1.5)") == @[jpReady]
      check phasesAt(1, "(fn ^^jit f [a : Int d : Int] : Int (try (let q (/ a d)) (+ q 1) catch Throwable -1)) (f 10 2)") == @[jpReady]
      check phasesAt(1, "(var log 0) (fn ^^jit f [x : Int] : Int (try (+ x 1) ensure (set log (+ log 1)))) (f 5)") == @[jpNever]
      let loopSrc = "(fn f [pair : (List Int)] : Int (let [lo hi] pair) (var s 0) (for i in ($range lo hi) (set s (+ s i))) s) (f [0 1000])"
      let chunk = compileSource(loopSrc)
      discard run(chunk, newGlobalScope())
      check chunk.functions[0].jit.loopCode != nil

  test "loop takeover never leaves escaped closures with stale locals":
    const closureCases = [
      # Capturing closure in catch, ensure, match, and direct body.
      "(let out []) (fn f [n] (var t 0) (try (fail \"x\") catch Throwable (out .push (fn [] t))) (repeat i in n (set t (+ t 1))) t) [(f 2000) (out/0)]",
      "(let out []) (fn f [n] (var t 0) (try 1 ensure (out .push (fn [] t))) (repeat i in n (set t (+ t 1))) t) [(f 2000) (out/0)]",
      "(let out []) (fn f [n] (var t 0) (match [1] when [x] (out .push (fn [] t)) else nil) (repeat i in n (set t (+ t 1))) t) [(f 2000) (out/0)]",
      "(let out []) (fn f [n] (var t 0) (out .push (fn [] t)) (repeat i in n (set t (+ t 1))) t) [(f 2000) (out/0)]",
      # Escaped closure reading a slot after early return and after a bailout (div by 0).
      "(let out []) (fn f [n] (var t 0) (try (fail \"x\") catch Throwable (out .push (fn [] t))) (repeat i in n (set t (+ t 1)) (if (== t 700) (return t))) t) [(f 2000) (out/0)]",
      "(let out []) (fn f [n] (var t 0) (try (fail \"x\") catch Throwable (out .push (fn [] t))) (repeat i in n (set t (+ t 1)) (if (== t 700) (/ 1 0))) t) [(try (f 2000) catch Throwable \"err\") (out/0)]"
    ]
    for source in closureCases:
      checkpoint source
      check agrees(source)
      for threshold in [1, 50, 500]:
        withHotWork(threshold):
          let want = outcome(source, false)
          check outcome(source, true) == want
      when jitSupported:
        let chunk = compileSource(source)
        discard run(chunk, newGlobalScope())
        for fn in chunk.functions:
          if fn.name == "f": check fn.jit.loopCode == nil
    # Control: a non-capturing catch before the loop STILL compiles via takeover.
    let controlSrc = "(fn f [n] (var t 0) (try (fail \"x\") catch Throwable nil) (repeat i in n (set t (+ t 1))) t) (f 2000)"
    check agrees(controlSrc)
    when jitSupported:
      let chunk = compileSource(controlSrc)
      discard run(chunk, newGlobalScope())
      check chunk.functions[0].jit.loopCode != nil

  test "cold unsupported branches bail and replay without losing effects":
    const coldPrograms = [
      # Side effect + buffer write before cold branch: buffer rolls back and runs once.
      "(let log []) (let b ($buffer I32 [0])) " &
        "(fn ^^jit f [x : Int] : Int (b .set 0 (+ (b .get 0) 1)) (if (< x 0) (do (log .push x) 0)) (+ x 2)) " &
        "[(f 5) (f 10) (f -3) (f 1) log (b .get 0)]",
      # Cold branch returning a List while hot branch returns an Int.
      "(fn ^^jit f [x : Int] (if (< x 0) [x] else (+ x 10))) [(f 1) (f 2) (f -5) (f 3)]",
      # Cold unsupported branch inside a hot loop.
      "(let log []) (fn ^^jit f [n : Int hit : Int] : Int (var s 0) (repeat i in n (if (== i hit) (log .push i)) (set s (+ s i))) s) " &
        "[(f 20 100) (f 20 5) log]"
    ]
    for source in coldPrograms:
      checkpoint source
      check agrees(source)
    when jitSupported:
      let hotCold = "(fn ^^jit f [x : Int] : Int (if (< x 0) ($println \"bad\")) (+ x 2)) [(f 1) (f 2) (f 3)]"
      check phasesAt(1, hotCold) == @[jpReady]
      when defined(geneJitStats):
        let before = jitEntries
        check outcome(hotCold, true) == "[3 4 5]"
        check jitEntries - before >= 3
      # Unconditional unsupported op inside a loop body must NOT compile.
      check phasesAt(1, "(fn ^^jit f [n : Int] : Int (repeat i in n ($println i)) n) (f 0)") == @[jpNever]

  test "optional parameters, loop-exit regions, and per-header suppression":
    const loopExitPrograms = [
      # Optional positional parameter + allocation after loop (like tensor/sum).
      "(fn sum_wrap [b : (Buffer F32) scale : Float = 1.0] (var s 0.0) (repeat i in (b .len) (set s (+ s (* scale (b .get i))))) [s]) " &
        "(let b ($buffer F32 ($list/fill 1000 1.5))) [(sum_wrap b) (sum_wrap b 2.0)]",
      # Loop-exit region with break and continue, followed by heap allocation.
      "(fn f [n : Int] (var s 0) (repeat i in n (if (== i 10) (continue)) (if (== i 800) (break)) (set s (+ s i))) [s]) (f 1200)",
      # Loop-exit region bailing mid-loop rolls back buffer writes and resumes cleanly.
      "(fn f [b : (Buffer I32) n : Int fail_at : Int] (var s 0) (repeat i in n (b .set 0 (+ (b .get 0) 1)) (if (== i fail_at) (/ 1 0)) (set s (+ s i))) [s (b .get 0)]) " &
        "(let b ($buffer I32 [0])) [(f b 800 -1) (try (f b 800 600) catch Throwable \"err\") (b .get 0)]",
      # Rejected first loop (push) must not suppress compiling second loop (read).
      "(fn f [n : Int] (var xs []) (repeat i in n (xs .push (* i 2))) (var s 0) (repeat i in n (set s (+ s xs/%i))) s) (f 1000)"
    ]
    for source in loopExitPrograms:
      checkpoint source
      check agrees(source)
    when jitSupported:
      let sumSrc = "(fn sum_wrap [b : (Buffer F32) scale : Float = 1.0] (var s 0.0) (repeat i in (b .len) (set s (+ s (* scale (b .get i))))) [s]) (let b ($buffer F32 ($list/fill 1000 1.5))) (sum_wrap b)"
      let beforeLoopExit = when defined(geneJitStats): jitLoopExitEntries else: 0
      let chunk = compileSource(sumSrc)
      discard run(chunk, newGlobalScope())
      check chunk.functions[0].jit.loopCode != nil
      when defined(geneJitStats): check jitLoopExitEntries > beforeLoopExit
      # First loop header permanently rejected, second loop header compiles.
      let twoLoops = "(fn f [n : Int] (var xs []) (repeat i in n (xs .push i)) (var s 0) (repeat i in n (set s (+ s xs/%i))) s) (f 1000)"
      let chunk2 = compileSource(twoLoops)
      discard run(chunk2, newGlobalScope())
      check chunk2.functions[0].jit.loopCode != nil

  test "callback and scalar-closure specialization with polymorphic caching":
    const callbackPrograms = [
      # Alternating callbacks at one whole-function site and one loop site.
      "(fn ^^jit apply2 [op a : Float b : Float] : Float (op a b)) " &
        "(let fadd (fn [x y] (+ x y))) (let fsub (fn [x y] (- x y))) (let fmul (fn [x y] (* x y))) " &
        "(var out []) (repeat i in 6 (out .push (apply2 fadd 6.0 2.0)) (out .push (apply2 fsub 6.0 2.0)) (out .push (apply2 fmul 6.0 2.0))) out",
      # Loop takeover with freshly constructed capture-free callbacks (like tensor/combine).
      "(fn combine_buf [a : (Buffer F32) b : (Buffer F32) out : (Buffer F32) op] " &
        "(repeat i in (a .len) (out .set i (op (a .get i) (b .get i)))) (out .get 0)) " &
        "(let a ($buffer F32 ($list/fill 700 3.0))) (let b ($buffer F32 ($list/fill 700 2.0))) (let o ($buffer F32 700)) " &
        "[(combine_buf a b o (fn [x y] (+ x y))) (combine_buf a b o (fn [x y] (- x y))) (combine_buf a b o (fn [x y] (* x y))) (combine_buf a b o (fn [x y] (+ x y)))]",
      # Immutable scalar-capture closures sharing a prototype with different values!
      "(fn make_adder [k : Int] (fn [x : Int] : Int (+ x k))) " &
        "(fn run_add [n : Int k : Int] (let add (make_adder k)) (var total 0) (repeat i in n (set total (add total))) total) " &
        "[(run_add 700 3) (run_add 700 5) (run_add 700 3) (run_add 700 -1)]",
      # Mutable captured var closure must stay interpreted and never return stale values.
      "(fn make_counter [] (var c 0) (fn [x] (set c (+ c x)) c)) " &
        "(fn run_c [n] (let inc_c (make_counter)) (var t 0) (repeat i in n (set t (inc_c 1))) t) (run_c 700)"
    ]
    for source in callbackPrograms:
      checkpoint source
      check agrees(source)
    when jitSupported and defined(geneJitStats):
      let polySrc = "(fn ^^jit apply2 [op a : Float b : Float] : Float (op a b)) " &
        "(let fadd (fn [x y] (+ x y))) (let fsub (fn [x y] (- x y))) (let fmul (fn [x y] (* x y))) " &
        "(var s 0.0) (repeat i in 10 (set s (+ s (apply2 fadd 6.0 2.0) (apply2 fsub 6.0 2.0) (apply2 fmul 6.0 2.0)))) s"
      let before = jitCallEntries
      check outcome(polySrc, true) == "240.0"
      check jitCallEntries - before >= 27
      let closureSrc = "(fn make_adder [k : Int] (fn [x : Int] : Int (+ x k))) " &
        "(fn run_add [n : Int k : Int] (let add (make_adder k)) (var total 0) (repeat i in n (set total (add total))) total) " &
        "[(run_add 700 3) (run_add 700 5)]"
      let beforeLoop = jitLoopEntries
      check outcome(closureSrc, true) == "[2100 3500]"
      check jitLoopEntries - beforeLoop >= 2

  test "scalar type and fixed List match, typed Lists, Str predicates, remaining bit ops, and local field mutation":
    const extraPrograms = [
      # Scalar type match (like reader.gene's scalar? and sym?) + multi-type arms.
      "(fn ^^jit scalar? [v] : Bool (match v when (_ : Sym) true when (_ : Int) true when (_ : Str) true else false)) " &
        "[(scalar? `a) (scalar? 1) (scalar? \"x\") (scalar? 1.5) (scalar? nil) (scalar? 'c')]",
      "(fn ^^jit describe [v] : Int (match v when (n : Int) (+ n 10) when (s : Str) (s .byte_size) when (_ : Sym) 99 when (_ : Nil) -1 else 0)) " &
        "[(describe 5) (describe \"hello\") (describe `ok) (describe nil) (describe true)]",
      "(fn ^^jit alt_type [v] : Bool (match v when (| (_ : Sym) (_ : Char)) true else false)) " &
        "[(alt_type `a) (alt_type 'z') (alt_type 1)]",
      # Fixed List match: empty, fixed, literals, heterogeneous, non-List, Node.
      "(fn ^^jit pair [xs] : Int (match xs when [] 0 when [a] a when [1 b] (* b 10) when [a b] (+ a b) else -1)) " &
        "[(pair []) (pair [7]) (pair [1 5]) (pair [3 4]) (pair [1 2 3]) (pair 42)]",
      "(fn ^^jit hetero [xs] : Int (match xs when [(n : Int) (s : Str)] (+ n (s .byte_size)) else -1)) " &
        "[(hetero [10 \"abc\"]) (hetero [\"abc\" 10]) (hetero [10])]",
      "(fn ^^jit node_match [v] (match v when [a b] (+ a b) else -1)) [(node_match `(f 3 4)) (node_match [3 4])]",
      # Typed List helper (bench_list_param) + mutation invalidation!
      "(fn len_typed [xs : (List Int)] : Int ($size xs)) " &
        "(fn ^^jit call_typed [xs] (len_typed xs)) " &
        "(let xs [1 2 3]) (let a (call_typed xs)) (let b (call_typed xs)) " &
        "(xs .set 1 \"bad\") (let c (try (call_typed xs) catch TypeFault \"type_err\")) [a b c]",
      # Str starts_with? / ends_with? (namespace and receiver).
      "(fn ^^jit sw [s : Str p : Str] : Bool (&& ($str/starts_with? s p) (s .starts_with? p))) " &
        "(fn ^^jit ew [s : Str p : Str] : Bool (&& ($str/ends_with? s p) (s .ends_with? p))) " &
        "[(sw \"hello\" \"\") (sw \"hello\" \"he\") (sw \"hello\" \"hello\") (sw \"hello\" \"hello!\") (sw \"hello\" \"hi\") (sw \"é😀x\" \"é\") " &
        "(ew \"hello\" \"\") (ew \"hello\" \"lo\") (ew \"hello\" \"hello\") (ew \"hello\" \"!hello\") (ew \"hello\" \"la\") (ew \"é😀x\" \"😀x\")]",
      # Remaining bit ops: rotl, rotr, popcount, leading_zeros, trailing_zeros.
      "(fn ^^jit frotl [v : Int n : Int] : Int ($bit/rotl v n)) " &
        "(fn ^^jit frotr [v : Int n : Int] : Int ($bit/rotr v n)) " &
        "(fn ^^jit fpop [v : Int] : Int ($bit/popcount v)) " &
        "(fn ^^jit fclz [v : Int] : Int ($bit/leading_zeros v)) " &
        "(fn ^^jit fctz [v : Int] : Int ($bit/trailing_zeros v)) " &
        "[(frotl 1 0) (frotl 1 1) (frotl 1 63) (frotl -1 7) (frotl -9223372036854775808 1) " &
        "(try (frotl 1 -1) catch Throwable \"err\") (try (frotl 1 64) catch Throwable \"err\") " &
        "(frotr 1 0) (frotr 1 1) (frotr 1 63) (frotr -9223372036854775808 63) " &
        "(try (frotr 1 -1) catch Throwable \"err\") (try (frotr 1 64) catch Throwable \"err\") " &
        "(fpop 0) (fpop 1) (fpop -1) (fpop 0x5555555555555555) (fpop -9223372036854775808) " &
        "(fclz 0) (fclz 1) (fclz -1) (fclz -9223372036854775808) (fclz 256) " &
        "(fctz 0) (fctz 1) (fctz -1) (fctz -9223372036854775808) (fctz 256)]",
      # Unaliased local jkNew field mutation (whole-function) vs aliased (must stay exact).
      "(type Pt ^props {^x Int ^y Int}) " &
        "(fn ^^jit f [n : Int] : Int (let p (Pt ^x 1 ^y 2)) (var total 0) (repeat i in n (set p/x (+ p/x 1)) (set total (+ total p/x p/y))) total) " &
        "[(f 0) (f 10) (f 100)]",
      "(type Pt ^props {^x Int ^y Int}) " &
        "(fn ^^jit f [n : Int] : Pt (let p (Pt ^x 0 ^y 5)) (repeat i in n (set p/x (+ p/x i))) p) (f 10)",
      # Aliased local instance MUST observe mutation through alias!
      "(type Pt ^props {^x Int ^y Int}) " &
        "(fn ^^jit f [n : Int] : Int (let p (Pt ^x 1 ^y 2)) (let q p) (set p/x n) q/x) (f 99)",
      # Local instance passed to helper that mutates field MUST stay interpreted & observe mutation!
      "(type Pt ^props {^x Int ^y Int}) " &
        "(fn mutate [a] (set a/x 99)) " &
        "(fn ^^jit f [] : Int (let p (Pt ^x 1 ^y 2)) (mutate p) p/x) (f)"
    ]
    for source in extraPrograms:
      checkpoint source
      check agrees(source)
    when jitSupported:
      check phasesAt(1, "(fn ^^jit sym? [v] : Bool (match v when (_ : Sym) true else false)) (sym? `a)") == @[jpReady]
      check phasesAt(1, "(fn ^^jit pair [xs] : Int (match xs when [a b] (+ a b) else -1)) (pair [3 4])") == @[jpReady]
      check phasesAt(1, "(fn ^^jit sw [s : Str p : Str] : Bool (&& (s .starts_with? p) (s .ends_with? p))) (sw \"ab\" \"a\")") == @[jpReady]
      check phasesAt(1, "(fn ^^jit b [v : Int n : Int] : Int (+ ($bit/rotl v n) ($bit/rotr v n) ($bit/popcount v) ($bit/leading_zeros v) ($bit/trailing_zeros v))) (b 15 3)") == @[jpReady]
      check phasesAt(1, "(type Pt ^props {^x Int ^y Int}) (fn ^^jit f [n : Int] : Int (let p (Pt ^x 1 ^y 2)) (repeat i in n (set p/x (+ p/x 1))) p/x) (f 10)") == @[jpReady]
      check phasesAt(1, "(type Pt ^props {^x Int ^y Int}) (fn ^^jit f [n : Int] : Int (let p (Pt ^x 1 ^y 2)) (let q p) (set p/x n) q/x) (f 99)") == @[jpNever]
      when defined(geneJitStats):
        let listParamSrc = "(fn len_typed [xs : (List Int)] : Int 1) (fn f [n : Int xs] : Int (var t 0) (repeat i in n (set t (+ t (len_typed xs)))) t) (let xs [1 2 3]) (f 600 xs) (f 10 xs)"
        let before = jitEntries
        check outcome(listParamSrc, true) == "10"
        check jitEntries > before

  test "worker threads using Buffer writes tear down cleanly":
    let source = """
      (fn ^^jit fill [b : (Buffer I32) v : Int] : Int
        (for i in ($range 0 (b .len)) (b .set i (+ i v)))
        (b .get (- (b .len) 1)))
      (let warm ($buffer I32 16))
      (fill warm 1)
      (scope
        (var tasks [])
        (repeat k in 8
          (tasks .push (spawn (do
            (let buf ($buffer I32 64))
            (fill buf k)))))
        (var total 0)
        (for t in tasks (set total (+ total (await t))))
        total)
    """
    check agrees(source)
