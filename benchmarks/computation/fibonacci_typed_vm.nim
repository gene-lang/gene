## Recursive Fibonacci benchmark for typed Gene functions on the bytecode VM.
##
## This mirrors the default Fibonacci VM benchmark and keeps the recursive
## function annotated as Int -> Int so type-boundary fast paths are visible in
## perf runs.

import ../../src/gene/[compiler, printer, types, vm]
import std/[os, strformat, strutils, times]

proc fibNumber(n: int): int64 =
  var a = 0'i64
  var b = 1'i64
  for _ in 0 ..< n:
    let next = a + b
    a = b
    b = next
  a

proc fibCallCount(n: int): int64 =
  ## Naive recursive fib(n) makes 2 * fib(n + 1) - 1 calls.
  2'i64 * fibNumber(n + 1) - 1'i64

proc main() =
  loadVmSwitches()
  var n = 28
  let args = commandLineParams()
  if args.len > 0:
    try:
      n = parseInt(args[0])
    except ValueError:
      quit("Error: n must be an integer", 1)
  if n < 0:
    quit("Error: n must be non-negative", 1)

  let source = fmt"""
(var fib (fn [n : Int] : Int
  (if (< n 2)
    n
    else (+ (fib (- n 1)) (fib (- n 2))))))
(fib {n})
"""
  let chunk = compileSource(source)
  let scope = newGlobalScope()

  let start = cpuTime()
  let result = run(chunk, scope)
  let duration = cpuTime() - start

  let intResult =
    case result.kind
    of vkInt:
      result.intVal
    of vkFloat:
      result.floatVal.int64
    else:
      echo "Unexpected result kind: ", result.kind, "; value: ", result.print()
      0'i64

  echo fmt"Result: typed fib({n}) = {intResult}"
  echo fmt"Time: {duration:.6f} seconds"
  echo "Mode: bytecode-vm"

  if duration > 0.0:
    let calls = fibCallCount(n)
    let callsPerSecond = calls.float / duration
    let roundedCallsPerSecond = int64(callsPerSecond + 0.5)
    echo fmt"Fib calls: {calls}"
    echo fmt"Performance: {roundedCallsPerSecond} typed fib calls/second"

main()
