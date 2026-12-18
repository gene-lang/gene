## Standalone WASI command. The Emscripten text host in gene_wasm.nim keeps
## its own entry point and result ABI.

when not (defined(geneWasi) and defined(geneWasm)):
  {.error: "build this command with tools/build_wasi.gene".}

import std/os
import gene/[compiler, printer, types, vm]

proc runEntry(path: string, args: openArray[string]): int =
  let app = newApplicationForEntryFile(path)
  defer: app.waitApplicationIoCleanup()
  let scope = app.loadFileModule(path).moduleRootNamespace.nsScope
  var entry: Value
  if not scope.lookupOptional("main", entry): return 0
  var positional: seq[Value]
  if entry.kind != vkFunction or entry.fnParams.len != 0:
    var arguments: seq[Value]
    for arg in args: arguments.add newStr(arg)
    positional.add newList(arguments)
  let status = entry.call(positional, @[], @[], scope)
  if status.kind == vkNil: return 0
  if status.kind != vkInt or not status.intFitsInt64 or
      status.intVal < 0 or status.intVal > 255:
    raise newException(GeneError, "main must return nil or an exit status from 0 to 255")
  int(status.intVal)

proc main(args: seq[string]): int =
  if args == @["--help"]:
    echo "usage: gene-wasi eval SOURCE | run FILE [ARG ...]"
    return 0
  try:
    if args.len == 2 and args[0] == "eval":
      let app = newApplication()
      let scope = newGlobalScope(app)
      try:
        echo run(compileSource(args[1]), scope).print()
      except GeneError as e:
        stderr.writeLine errorDiagnosticMessage(e, scope)
        return 1
      finally:
        app.waitApplicationIoCleanup()
      return 0
    if args.len >= 2 and args[0] == "run":
      let first = if args.len > 2 and args[2] == "--": 3 else: 2
      return runEntry(args[1], args[first .. ^1])
  except CatchableError as e:
    stderr.writeLine e.msg
    return 1
  stderr.writeLine "usage: gene-wasi eval SOURCE | run FILE [ARG ...]"
  2

when isMainModule:
  quit(main(commandLineParams()))
