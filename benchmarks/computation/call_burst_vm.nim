## Function call burst benchmark for the current bytecode VM.
##
## The benchmark compiles each Gene program once, then measures VM execution.
##
## The first cases make their calls from a program's top level, which is
## interpreted, to functions too small for the JIT to compile by themselves:
## they are the interpreter's baseline. The cases "in a loop" make one call per
## iteration of a loop inside a function, which the JIT compiles together with
## what it calls. Their times include the loop, which "empty loop" gives alone.

import ../../src/gene/[compiler, gir, types, vm]
import std/[os, strformat, strutils, times]

proc parsePositiveInt(raw: string, label: string): int =
  try:
    result = parseInt(raw)
  except ValueError:
    quit("Error: " & label & " must be an integer", 1)
  if result <= 0:
    quit("Error: " & label & " must be positive", 1)

proc callBlock(callLine: string, callsPerRepeat: int): string =
  var lines: seq[string] = @[]
  for _ in 0 ..< callsPerRepeat:
    lines.add("  " & callLine)
  lines.join("\n")

proc report(label, mode: string, repeats, callsPerRepeat: int, duration: float) =
  let totalCalls = repeats * callsPerRepeat
  let callsPerSecond =
    if duration > 0.0: totalCalls.float / duration
    else: 0.0
  echo fmt"{label}:"
  echo fmt"  mode: {mode}"
  echo fmt"  repeat count: {repeats}"
  echo fmt"  calls per repeat: {callsPerRepeat}"
  echo fmt"  total calls: {totalCalls}"
  echo fmt"  duration: {duration:.6f} seconds"
  echo fmt"  calls/sec: {int64(callsPerSecond + 0.5)}"
  echo ""

proc modeName(compiled: bool): string =
  if compiled: "jit" else: "bytecode-vm"

proc runBenchmark(source, label: string, repeats, callsPerRepeat: int) =
  let chunk = compileSource(source)
  let scope = newGlobalScope()

  let start = cpuTime()
  discard run(chunk, scope)
  let duration = cpuTime() - start

  # What the calls ran: machine code once they are hot, unless GENE_VM_JIT=0.
  # The loop around them is a program's top level, which is interpreted.
  report(label, modeName(chunk.functions[0].jit.phase == jpReady),
         repeats, callsPerRepeat, duration)

proc runLoopBenchmark(label, expression: string, repeats, callsPerRepeat: int) =
  ## Time `expression`, whose value is 1, once per iteration of a loop inside a
  ## function. It may use the functions below and `p`, a `P`.
  let totalCalls = repeats * callsPerRepeat
  let chunk = compileSource(fmt"""
(type P ^props {{^x Int ^y Int}}
  (message getx [] self/x)
  (message add [k] (+ (* self/x k) self/y)))
(fn any_arg [x] x)
(fn int_arg [x : Int] : Int x)
(fn any_point [p] p/x)
(fn typed_point [p : P] : Int p/x)
(fn run_calls [n p]
  (var total 0)
  (for i in ($range 0 n) (set total (+ total {expression})))
  total)
(run_calls {totalCalls} (P ^x 1 ^y -2))
""")
  let scope = newGlobalScope()

  let start = cpuTime()
  let total = run(chunk, scope)
  let duration = cpuTime() - start

  if total.kind != vkInt or total.intVal != totalCalls:
    quit("Error: " & label & " gave a wrong total", 1)
  var compiled = false
  for proto in chunk.functions:
    if proto.name == "run_calls":
      compiled = proto.jit.phase == jpReady or proto.jit.loopCode != nil
  report(label, modeName(compiled), repeats, callsPerRepeat, duration)

proc loopProgram(fnDef, callLine: string, repeats, callsPerRepeat: int): string =
  fmt"""
{fnDef}
(var i 0)
(while (< i {repeats})
{callBlock(callLine, callsPerRepeat)}
  (set i (+ i 1)))
"""

proc main() =
  loadVmSwitches()
  var repeats = 10_000
  var callsPerRepeat = 1_000

  let args = commandLineParams()
  if args.len > 0:
    repeats = parsePositiveInt(args[0], "repeat count")
  if args.len > 1:
    callsPerRepeat = parsePositiveInt(args[1], "calls per repeat")

  runBenchmark(
    loopProgram("(var call_once (fn [] nil))", "(call_once)",
                repeats, callsPerRepeat),
    "zero-arg function call",
    repeats,
    callsPerRepeat)

  runBenchmark(
    loopProgram("(var call_once (fn [x] x))", "(call_once 1)",
                repeats, callsPerRepeat),
    "one-arg function call",
    repeats,
    callsPerRepeat)

  runBenchmark(
    loopProgram("(var call_once (fn [x : Int] : Int x))", "(call_once 1)",
                repeats, callsPerRepeat),
    "typed one-arg Int function call",
    repeats,
    callsPerRepeat)

  runBenchmark(
    loopProgram("(var call_four (fn [a b c d] nil))",
                "(call_four 1 2 3 4)", repeats, callsPerRepeat),
    "four-arg function call",
    repeats,
    callsPerRepeat)

  runBenchmark(
    loopProgram("(var call_four (fn [a : Int b : Int c : Int d : Int] : Int a))",
                "(call_four 1 2 3 4)", repeats, callsPerRepeat),
    "typed four-arg Int function call",
    repeats,
    callsPerRepeat)

  for (label, expression) in {
      "empty loop": "1",
      "one-arg function call in a loop": "(any_arg 1)",
      "typed one-arg Int function call in a loop": "(int_arg 1)",
      "function call with an instance in a loop": "(any_point p)",
      "typed function call with an instance in a loop": "(typed_point p)",
      "zero-arg message call in a loop": "(p .getx)",
      "one-arg message call in a loop": "(p .add 3)",
      "instance made and read in a loop": "(do (let q (P ^x 1 ^y i)) q/x)"}:
    runLoopBenchmark(label, expression, repeats, callsPerRepeat)

main()
