## Opt-in loop coverage counters. Built with `-d:geneVmCoverage`; the same
## file compiles away in the ordinary test set.
when defined(geneVmCoverage):
  import std/[strutils, unittest]
  import gene/[compiler, coverage, printer, types, vm]

  proc runNamed(name, src: string): string =
    try:
      result = run(compileSource(src, name), newGlobalScope()).print()
    except CatchableError as error:
      result = "error: " & error.msg
    except Defect as error:
      result = "defect: " & error.msg

  proc reportFor(name: string): seq[string] =
    for line in coverageReport().splitLines:
      if name in line: result.add line

  proc hasLine(name, fragment: string): bool =
    for line in reportFor(name):
      if fragment in line: return true
    false

  suite "VM loop coverage":
    setup:
      configureCoverage({cgLoops, cgCalls, cgScopes})
      fastLoopEnabled = true
      fastLoopCallsEnabled = true
      fastLoopTrustedEnabled = true
      smallIntClosuresEnabled = true
      scopeReuseEnabled = true
      fastLoopResumeEnabled = false

    teardown:
      configureCoverage({})
      fastLoopEnabled = true
      fastLoopResumeEnabled = false

    test "a completed while loop counts one entry and its iterations":
      discard runNamed("cov-while.gene",
        "(fn f [] (var t 0) (var i 0) (while (< i 3) (set t (+ t i)) (set i (+ i 1))) t) (f)")
      check hasLine("cov-while.gene", "verdict=verified")
      check hasLine("cov-while.gene", "attempts=1 entries=1(plain=0,calls=0,verified=1)")
      check hasLine("cov-while.gene", "iterations=3 productive=1 exits=1 {erNaturalEnd=1}")

    test "a loop that exits on its first store reports zero iterations":
      check runNamed("cov-bail.gene",
        "(fn f [] (var x : F64 0.0) (var i 0) (while (< i 5) (set x 1) (set i (+ i 1))) x) (f)")
        .startsWith("error: set 'x' expected F64")
      check hasLine("cov-bail.gene", "verdict=verified")
      check hasLine("cov-bail.gene", "iterations=0 productive=0 exits=1 {erTypedMismatch=1}")
      check hasLine("cov-bail.gene", "exitOp=opSetLocalPop")

    test "a loop rejected by the scan names the offending op and location":
      discard runNamed("cov-reject.gene",
        "(fn id [x] x) (fn f [] (var i 0) (var t 0) (while (< i 2) (for x in [1 2] (set t (+ t (id x)))) (set i (+ i 1))) t) (f)")
      check hasLine("cov-reject.gene", "verdict=rejected")
      check hasLine("cov-reject.gene", "nonfast-op:opMakeList @cov-reject.gene:1")
      check hasLine("cov-reject.gene", "attempts=1 entries=0(plain=0,calls=0,verified=0)")
      check hasLine("cov-reject.gene", "rejected=1")

    test "calls inside a loop report the path that ran":
      discard runNamed("cov-inline.gene",
        "(fn add1 [x] (+ x 1)) (fn f [n] (var i 0) (var t 0) (while (< i n) (set t (add1 t)) (set i (+ i 1))) t) (f 300)")
      check hasLine("cov-inline.gene", "callAttempts=300")
      check hasLine("cov-inline.gene", "callOk(smallInt=0,native=0,inline=300)")
      check hasLine("cov-inline.gene", "iterations=300")
      discard runNamed("cov-closure.gene",
        "(fn make [k] (fn [x] (+ x k))) (fn f [n] (var g (make 3)) (var t 0) (var i 0) (while (< i n) (set t (g t)) (set i (+ i 1))) t) (f 100)")
      check hasLine("cov-closure.gene", "callOk(smallInt=100,native=0,inline=0)")

    test "a call that cannot be inlined leaves the loop with the call miss":
      discard runNamed("cov-nocall.gene",
        "(fn loud [x] (+ x ($size \"abc\"))) (fn f [n] (var t 0) (var i 0) (while (< i n) (set t (loud t)) (set i (+ i 1))) t) (f 3)")
      check hasLine("cov-nocall.gene", "iterations=0 productive=0 exits=1 {erCallEligibility=1}")
      check hasLine("cov-nocall.gene", "callAttempts=1")
      check hasLine("cov-nocall.gene", "callMiss{cmNotEligible=1}")

    test "framed for loops report entries, items and scope reuse":
      discard runNamed("cov-for.gene",
        "(fn f [xs] (var t nil) (for x in xs (set t {{\"a\" : x}})) t) (f [1 2 3])")
      check hasLine("cov-for.gene", "verdict=for-frame")
      check hasLine("cov-for.gene", "forEntries=1 forItems=3")
      check hasLine("cov-for.gene", "reuse(plain=2,reset=0,fresh=1")

    test "a for loop with a plain call runs inline":
      discard runNamed("cov-for-inline.gene",
        "(fn f [xs] (let id (fn [x] x)) (var t 0) (for x in xs (set t (+ t (id x)))) t) (f [1 2 3])")
      check hasLine("cov-for-inline.gene", "verdict=calls")
      check hasLine("cov-for-inline.gene", "iterations=3")

    test "a for loop with builtin sends runs inline":
      discard runNamed("cov-for-send.gene",
        "(fn f [xs] (let t []) (for x in xs (t .push x)) t) (f [1 2 3])")
      check hasLine("cov-for-send.gene", "verdict=calls")
      check hasLine("cov-for-send.gene", "iterations=3")
      check hasLine("cov-for-send.gene", "callOk(smallInt=0,native=3,inline=0)")

    test "path calls, map literals and nested for loops inline without frames":
      fastLoopResumeEnabled = true
      discard runNamed("cov-for-path.gene",
        "(fn f [xs] (var t 0) (for x in xs " &
        "(set t (+ t 1)) (set t (+ t 1)) (set t (+ t 1)) (set t (+ t 1)) " &
        "(set t (+ t 1)) (set t (+ t 1)) (set t (+ t 1)) (set t (+ t 1)) " &
        "(set t (+ t ($size x)))) t) (f [[1 2] [3]])")
      check hasLine("cov-for-path.gene", "verdict=partial-calls")
      check not hasLine("cov-for-path.gene", "verdict=for-frame")
      discard runNamed("cov-for-map.gene",
        "(fn f [xs] (let ms []) (var t 0) (for x in xs " &
        "(set t (+ t 1)) (set t (+ t 1)) (set t (+ t 1)) (set t (+ t 1)) " &
        "(set t (+ t 1)) (set t (+ t 1)) (set t (+ t 1)) (set t (+ t 1)) " &
        "(ms .push {^v x})) ms) (f [1 2])")
      check hasLine("cov-for-map.gene", "verdict=partial-calls")
      check not hasLine("cov-for-map.gene", "verdict=for-frame")
      discard runNamed("cov-for-partial.gene",
        "(fn f [xs] (var t 0) (for x in xs " &
        "(set t (+ t 1)) (set t (+ t 1)) (set t (+ t 1)) (set t (+ t 1)) " &
        "(set t (+ t 1)) (set t (+ t 1)) (let m {^v x}) " &
        "(set t (+ t m/v))) t) (f [1 2 3])")
      check hasLine("cov-for-partial.gene", "verdict=partial")
      check hasLine("cov-for-partial.gene", "iterations=3")
      check not hasLine("cov-for-partial.gene", "verdict=partial-calls")
      discard runNamed("cov-for-nested.gene",
        "(fn f [rows] (var t 0) (for row in rows (for v in row (set t (+ t v)))) t) (f [[1 2] [3 4]])")
      check hasLine("cov-for-nested.gene", "verdict=verified")
      check not hasLine("cov-for-nested.gene", "verdict=for-frame")

    test "short partial candidates stay in runLoop":
      fastLoopResumeEnabled = true
      discard runNamed("cov-for-short.gene",
        "(fn f [xs] (var t 0) (for x in xs (set t (+ t ($size x)))) t) (f [[1 2] [3]])")
      check hasLine("cov-for-short.gene", "verdict=rejected")
      check not hasLine("cov-for-short.gene", "verdict=partial")

    test "message-heavy partial candidates stay out of fast regions":
      fastLoopResumeEnabled = true
      discard runNamed("cov-for-many-sends.gene",
        "(fn f [xs] (let m {}) (var t 0) " &
        "(for x in xs (m .put \"a\" x) (m .get \"a\") " &
        "(m .put \"b\" x) (m .get \"b\") (set t (+ t ($size x)))) t) " &
        "(f [[1] [2]])")
      check hasLine("cov-for-many-sends.gene", "verdict=rejected")
      check not hasLine("cov-for-many-sends.gene", "verdict=partial")

    test "partial regions are skipped while off and counted when on":
      let source = "(fn f [xs] (var t 0) (for x in xs " &
        "(set t (+ t 1)) (set t (+ t 1)) (set t (+ t 1)) (set t (+ t 1)) " &
        "(set t (+ t 1)) (set t (+ t 1)) (let m {^v x}) " &
        "(set t (+ t m/v))) t) (f [1 2 3])"
      fastLoopResumeEnabled = false
      check runNamed("cov-partial-off.gene", source) == "24"
      check hasLine("cov-partial-off.gene", "verdict=partial")
      check hasLine("cov-partial-off.gene",
        "skipped(disabled=1,budget=0,rejected=0)")
      check hasLine("cov-partial-off.gene", "interpreted=3")
      check not hasLine("cov-partial-off.gene", "resumes=")
      fastLoopResumeEnabled = true
      check runNamed("cov-partial-on.gene", source) == "24"
      check hasLine("cov-partial-on.gene", "partial=1 resumes=3")
      check hasLine("cov-partial-on.gene", "iterations=3")

    test "iterations runLoop completes are counted per loop":
      # The call cannot run in place, so fastLoop leaves on the first item and
      # runLoop completes all three iterations.
      check runNamed("cov-interp.gene",
        "(fn loud [x] (+ x ($size [1 2 3]))) (fn f [n] (var t 0) (var i 0) (while (< i n) (set t (loud t)) (set i (+ i 1))) t) (f 3)") == "9"
      checkpoint reportFor("cov-interp.gene").join("\n")
      check hasLine("cov-interp.gene", "iterations=0 productive=0 exits=1 {erCallEligibility=1} interpreted=3")
      fastLoopEnabled = false
      discard runNamed("cov-interp-off.gene",
        "(fn f [n] (var i 0) (while (< i n) (set i (+ i 1))) i) (f 4)")
      check hasLine("cov-interp-off.gene", "interpreted=4")
      fastLoopEnabled = true

    test "inline for loops count iterations in fastLoop":
      discard runNamed("cov-forrange.gene",
        "(fn f [n] (var t 0) (for i in ($range 0 n) (set t (+ t i))) t) (f 5)")
      check hasLine("cov-forrange.gene", "verdict=verified")
      check hasLine("cov-forrange.gene", "iterations=5 productive=1")

    test "source lines separate loops and carry the owner":
      discard runNamed("cov-lines.gene",
        "(fn f []\n  (var i 0)\n  (while (< i 2) (set i (+ i 1)))\n  (while (< i 4) (set i (+ i 1)))\n  i)\n(f)")
      check hasLine("cov-lines.gene", "cov-lines.gene:3:")
      check hasLine("cov-lines.gene", "cov-lines.gene:4:")
      check hasLine("cov-lines.gene", "[f#")

    test "switches change the counters without changing the result":
      let plain = runNamed("cov-switch-base.gene",
        "(fn f [n] (var i 0) (var t 0) (while (< i n) (set t (+ t i)) (set i (+ i 1))) t) (f 3)")
      check plain == "3"
      fastLoopEnabled = false
      let disabled = runNamed("cov-switch-off.gene",
        "(fn f [n] (var i 0) (var t 0) (while (< i n) (set t (+ t i)) (set i (+ i 1))) t) (f 3)")
      check disabled == plain
      check hasLine("cov-switch-off.gene", "attempts=1 entries=0(plain=0,calls=0,verified=0)")
      check hasLine("cov-switch-off.gene", "skipped(disabled=1,budget=0,rejected=0)")
      fastLoopEnabled = true

      fastLoopCallsEnabled = false
      discard runNamed("cov-switch-nocalls.gene",
        "(fn add1 [x] (+ x 1)) (fn f [n] (var i 0) (var t 0) (while (< i n) (set t (add1 t)) (set i (+ i 1))) t) (f 3)")
      check hasLine("cov-switch-nocalls.gene", "exits=1 {erCallDisabled=1}")
      check hasLine("cov-switch-nocalls.gene", "callMiss{cmDisabled=1}")
      fastLoopCallsEnabled = true

      smallIntClosuresEnabled = false
      discard runNamed("cov-switch-nosmalli.gene",
        "(fn make [k] (fn [x] (+ x k))) (fn f [n] (var g (make 3)) (var t 0) (var i 0) (while (< i n) (set t (g t)) (set i (+ i 1))) t) (f 3)")
      check hasLine("cov-switch-nosmalli.gene", "exits=1 {erCallDisabled=1}")
      check hasLine("cov-switch-nosmalli.gene", "callMiss{cmDisabled=1}")
      smallIntClosuresEnabled = true

      scopeReuseEnabled = false
      discard runNamed("cov-switch-noreuse.gene",
        "(fn f [xs] (var t nil) (for x in xs (set t {{\"a\" : x}})) t) (f [1 2 3])")
      check hasLine("cov-switch-noreuse.gene", "disabled=2")
      check hasLine("cov-switch-noreuse.gene", "fresh=3")
      scopeReuseEnabled = true

      fastLoopTrustedEnabled = false
      discard runNamed("cov-switch-notrusted.gene",
        "(fn f [n] (var i 0) (var t 0) (while (< i n) (set t (+ t i)) (set i (+ i 1))) t) (f 3)")
      check hasLine("cov-switch-notrusted.gene", "entries=1(plain=1,calls=0,verified=0)")
      fastLoopTrustedEnabled = true

    test "coverage off records nothing and results do not change":
      configureCoverage({})
      let a = runNamed("cov-off.gene",
        "(fn f [n] (var i 0) (var t 0) (while (< i n) (set t (+ t i)) (set i (+ i 1))) t) (f 5)")
      check not hasLine("cov-off.gene", "verdict=")
      configureCoverage({cgLoops})
      let b = runNamed("cov-on.gene",
        "(fn f [n] (var i 0) (var t 0) (while (< i n) (set t (+ t i)) (set i (+ i 1))) t) (f 5)")
      check a == b
      check hasLine("cov-on.gene", "verdict=verified")
