## Standalone WASI command. The Emscripten text host in gene_wasm.nim keeps
## its own entry point and result ABI.

when not (defined(geneWasi) and defined(geneWasm)):
  {.error: "build this command with tools/build_wasi.gene".}

import std/[algorithm, json, os, posix, tables]
import gene/[compiler, package, printer, types, vm]

when defined(geneWasiHarness):
  import gene_wasi_harness_bundle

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

proc valueList(values: openArray[string]): Value =
  var items: seq[Value]
  for value in values: items.add newStr(value)
  newList(items)

when defined(geneWasiHarness):
  proc wasiIngressSleep(timeoutMs: int): bool {.nimcall.} =
    ## Wait for stdin readability or the next Gene timer. The completion poll
    ## itself only completes the pending line task; Harness callbacks run on
    ## the scheduler lane afterward, never inside this wait.
    var pfd = TPollfd(fd: STDIN_FILENO,
                      events: cshort(POLLIN or POLLHUP or POLLERR),
                      revents: 0)
    let waitMs = if timeoutMs < 0: -1.cint
                 else: cint(min(timeoutMs, int(high(cint))))
    let ready = posix.poll(addr pfd, 1, waitMs)
    ready > 0

  proc embeddedProvenance(bundle: JsonNode, graph: MaterializedGraph,
                          entry: string): Value =
    var keys = initTable[string, string]()
    var pending = @[(id: graph.activePackageId, route: newSeq[string]())]
    var position = 0
    while position < pending.len:
      let item = pending[position]
      inc position
      if keys.hasKey(item.id): continue
      var routeValues: seq[string]
      for segment in item.route: routeValues.add segment
      keys[item.id] = canonicalDigest(valueList(routeValues))
      if not graph.packagesById.hasKey(item.id): continue
      let pkg = graph.packagesById[item.id]
      var aliases: seq[string]
      for alias in pkg.dependencyEdges.keys: aliases.add alias
      aliases.sort()
      for alias in aliases:
        pending.add (graph.packagesById[item.id].dependencyEdges[alias],
                     item.route & @[alias])
    var ordered: seq[tuple[key: string, value: Value]]
    for id, pkg in graph.packagesById:
      if not keys.hasKey(id): continue
      var fields = initPropTable()
      fields["name"] = newStr(pkg.name)
      fields["version"] = newStr(pkg.version)
      fields["source_digest"] = newStr(pkg.treeDigest)
      var featureValues: seq[string]
      for feature in pkg.selectedFeatures: featureValues.add feature
      fields["features"] = valueList(featureValues)
      fields["key"] = newStr(keys[id])
      var edges: seq[Value]
      var aliases: seq[string]
      for alias in pkg.dependencyEdges.keys: aliases.add alias
      aliases.sort()
      for alias in aliases:
        let target = pkg.dependencyEdges[alias]
        if not keys.hasKey(target): continue
        var edge = initPropTable()
        edge["alias"] = newStr(alias)
        edge["package"] = newStr(keys[target])
        edges.add newMap(edge)
      fields["dependencies"] = newList(edges)
      fields["artifacts"] = newList(newSeq[Value]())
      let node = newMap(fields)
      ordered.add (canonicalDigest(node), node)
    ordered.sort(proc(a, b: tuple[key: string, value: Value]): int =
      cmp(a.key, b.key))
    var packages: seq[Value]
    for item in ordered: packages.add item.value
    var inputs = initPropTable()
    inputs["root"] = newStr(keys.getOrDefault(graph.activePackageId, ""))
    inputs["entry"] = newStr(entry)
    inputs["packages"] = newList(packages)
    var record = initPropTable()
    record["format"] = newInt(1)
    record["runtime_digest"] = newStr(bundle["runtime_digest"].getStr())
    record["host_inputs"] = newMap(inputs)
    newMap(record)

  proc runHarness(args: seq[string]): int =
    var workspace = "/workspace"
    var i = 0
    while i < args.len:
      case args[i]
      of "--workspace":
        if i + 1 >= args.len:
          stderr.writeLine "gene-harness: --workspace needs a directory"
          return 2
        inc i
        workspace = args[i]
      of "--recover-owner":
        discard
      of "--help":
        echo "usage: gene-harness.wasm [--workspace DIR] [--recover-owner]"
        echo "Reads JSON-line commands on stdin and writes ordered JSON events on stdout."
        return 0
      else:
        stderr.writeLine "gene-harness: unknown option " & args[i]
        return 2
      inc i
    if not dirExists(workspace):
      stderr.writeLine "gene-harness: workspace directory does not exist: " & workspace
      return 1
    installNativeIngressSleepHook(wasiIngressSleep)
    setCurrentDir(workspace)
    let bundle = parseJson(embeddedBundle)
    let rootId = bundle["root_id"].getStr()
    let root = normalizedPath(absolutePath(workspace))
    var packages = initTable[string, Package]()
    let packageNodes = bundle["packages"]
    for index in 0 ..< packageNodes.len:
      let node = packageNodes[index]
      let id = node["id"].getStr()
      let packageRoot = node["root"].getStr()
      let manifestPath = node["manifest"].getStr()
      if not bundle["files"].hasKey(manifestPath):
        raise newException(GeneError,
          "embedded package manifest missing: " & manifestPath)
      let manifest = bundle["files"][manifestPath].getStr()
      var pkg = parseManifest(manifest, manifestPath, packageRoot, poEntry,
                              validateFiles = false)
      pkg.id = id
      pkg.realRoot = normalizedPath(absolutePath(packageRoot))
      pkg.treeDigest = node["tree_digest"].getStr()
      var edges = initTable[string, string]()
      if node["dependencies"].kind == JObject:
        for alias in node["dependencies"].keys:
          edges[alias] = node["dependencies"][alias].getStr()
      pkg.dependencyEdges = edges
      packages[id] = pkg
    let graph = MaterializedGraph(
      workspaceRoot: root,
      lockDigest: "",
      activePackageId: rootId,
      developmentPackageId: rootId,
      rootPackageIds: @[rootId],
      packagesById: packages,
      includeDevelopment: false,
      includeBuild: false)
    let app = newApplication(graph, root)
    defer: app.waitApplicationIoCleanup()
    for path in bundle["files"].keys:
      app.installEmbeddedSource(path, bundle["files"][path].getStr())
    let entry = bundle["entry"].getStr()
    let entryRoot = packages[rootId].root
    app.setExecutionProvenance(embeddedProvenance(bundle, graph, entry),
                               entryRoot)
    let scope = app.loadFileModule(entryRoot / entry).moduleRootNamespace.nsScope
    var mainValue: Value
    if not scope.lookupOptional("main", mainValue):
      raise newException(GeneError, "embedded Harness entry has no main")
    var mainArgs: seq[Value]
    for arg in args: mainArgs.add newStr(arg)
    let status = mainValue.call(@[newList(mainArgs)], @[], @[], scope)
    if status.kind == vkNil: return 0
    if status.kind != vkInt or not status.intFitsInt64 or
        status.intVal < 0 or status.intVal > 255:
      raise newException(GeneError,
        "Harness main must return nil or an exit status from 0 to 255")
    int(status.intVal)

proc main(args: seq[string]): int =
  when defined(geneWasiHarness):
    if args.len == 0 or args[0] == "harness" or
        args[0] == "--workspace" or args[0] == "--recover-owner" or
        args[0] == "--help":
      if args.len > 0 and args[0] == "harness": return runHarness(args[1 .. ^1])
      return runHarness(args)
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
