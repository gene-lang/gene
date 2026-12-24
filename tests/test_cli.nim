import std/[algorithm, json, monotimes, net, os, osproc, sequtils, streams,
            strutils, times, unittest]
when defined(posix):
  import std/posix
when defined(posix) and not defined(emscripten) and not defined(geneWasm):
  import gene/ext/term/pty_process
when defined(macosx):
  const SigWinch = 28
import gene/[digest, package, printer, reader, repl, vm, web]

# The no-follow source profile requires a physical fixture root. On macOS,
# getTempDir() commonly starts with the /var symlink.
let cliDir = expandFilename(getTempDir()) / "gene_cli_tests"
let geneExe = cliDir / "gene-test-bin"
let cliArtifactStore = cliDir / "artifact_store"
var cliBuilt = false

proc buildGeneCli() =
  if cliBuilt:
    return
  createDir(cliDir)
  if dirExists(cliArtifactStore):
    makeMaterializedTreeWritable(cliArtifactStore)
    removeDir(cliArtifactStore)
  let build = execCmdEx("nim c -d:geneDebug --path:src --hints:off " &
    "--nimcache:" & (cliDir / "nimcache-gene") & " -o:" & geneExe &
    " src/gene.nim")
  if build.exitCode != 0:
    checkpoint build.output
  check build.exitCode == 0
  # `gene fmt|lsp|view` exec a sibling binary resolved from getAppDir(), so the
  # tools must sit next to geneExe for those subcommands to work here. Building
  # them means the delegation path itself is under test, not stubbed.
  for (module, exe) in [("gene_fmt", "gene-fmt"), ("gene_lsp", "gene-lsp"),
                        ("gene_viewer", "gene-viewer"), ("gene_doc", "gene-doc")]:
    let toolBuild = execCmdEx("nim c -d:geneDebug --path:src --hints:off " &
      "--nimcache:" & (cliDir / ("nimcache-" & module)) & " -o:" &
      (cliDir / exe) & " src/" & module & ".nim")
    if toolBuild.exitCode != 0:
      checkpoint toolBuild.output
    check toolBuild.exitCode == 0
  cliBuilt = true

proc writeCliProgram(name, src: string): string =
  createDir(cliDir)
  result = cliDir / name
  writeFile(result, src)

proc shellQuote(arg: string): string =
  if arg.len == 0:
    return "''"
  result = "'"
  for ch in arg:
    if ch == chr(39):
      result.add "'\\''"
    else:
      result.add ch
  result.add "'"

proc geneQuote(arg: string): string =
  result = "\""
  for ch in arg:
    case ch
    of '\\': result.add "\\\\"
    of '"': result.add "\\\""
    else: result.add ch
  result.add '"'

proc execCmdOnce(cmd: string): tuple[output: string, exitCode: int] =
  ## Keep process execution behind one helper so command-heavy CLI tests use
  ## the same capture behavior without masking crashes through retries.
  execCmdEx(cmd)

proc runGene(args: openArray[string], workingDir = "",
             env: openArray[(string, string)] = []):
    tuple[output: string, exitCode: int] =
  buildGeneCli()
  var command = shellQuote(geneExe)
  for arg in args:
    command.add " " & shellQuote(arg)
  let hadStore = existsEnv("GENE_ARTIFACT_STORE")
  let savedStore = getEnv("GENE_ARTIFACT_STORE")
  var savedEnv: seq[(string, string, bool, string)]
  for (key, value) in env:
    savedEnv.add((key, getEnv(key), existsEnv(key), value))
    putEnv(key, value)
  putEnv("GENE_ARTIFACT_STORE", cliArtifactStore)
  try:
    result = execCmdEx(command, workingDir = workingDir)
  finally:
    if hadStore: putEnv("GENE_ARTIFACT_STORE", savedStore)
    else: delEnv("GENE_ARTIFACT_STORE")
    for (key, oldValue, had, value) in savedEnv:
      if had: putEnv(key, oldValue)
      else: delEnv(key)

proc runGeneInput(args: openArray[string],
                  input: string, workingDir = ""): tuple[output: string, exitCode: int] =
  buildGeneCli()
  var command = shellQuote(geneExe)
  for arg in args:
    command.add " " & shellQuote(arg)
  let hadStore = existsEnv("GENE_ARTIFACT_STORE")
  let savedStore = getEnv("GENE_ARTIFACT_STORE")
  putEnv("GENE_ARTIFACT_STORE", cliArtifactStore)
  try:
    result = execCmdEx(command, input = input, workingDir = workingDir)
  finally:
    if hadStore: putEnv("GENE_ARTIFACT_STORE", savedStore)
    else: delEnv("GENE_ARTIFACT_STORE")

proc agentStateRecordPath(root, key: string): string =
  ## Agent checkpoints publish a generation atomically. Tests inspect the
  ## authoritative generation selected by CURRENT, never loose legacy keys.
  let current = root / "CURRENT"
  if not fileExists(current):
    return root / "generations" / "missing" / (key & ".gene")
  root / "generations" / readFile(current).strip() / (key & ".gene")

suite "cli — gene run":
  test "version reports the explicit debug test build and enabled checks":
    let ran = runGene(["--version"])
    check ran.exitCode == 0
    check ran.output.startsWith("Gene ")
    check "(debug; " in ran.output
    check "Nim " in ran.output
    check "; mm=orc; " in ran.output
    check "; nim-opt=none; " in ran.output
    check "; bounds=true; overflow=true)" in ran.output
    check runGene(["version"]).output == ran.output

  test "CLI build policy defaults to portable release":
    # Exercise config.nims with the CLI's project name and real build-info code,
    # without optimizing/linking the entire VM just to read its build settings.
    createDir(cliDir)
    let probe = cliDir / "build-mode-probe"
    let built = execCmdEx("nim c -r --path:src --hints:off --nimcache:" &
      shellQuote(cliDir / "build-mode-cache") & " -o:" & shellQuote(probe) &
      " tests/fixtures/build_mode/gene.nim")
    checkpoint built.output
    check built.exitCode == 0
    check "(release; " in built.output
    check "; nim-opt=speed; " in built.output
    check "; bounds=true; overflow=true)" in built.output

  test "incremental package builds reuse warm binaries and relink after mode changes":
    let root = cliDir / "incremental-build-mode"
    createDir(root / "src")
    copyFile("config.nims", root / "config.nims")
    copyFile("nim.cfg", root / "nim.cfg")
    copyFile("tests/fixtures/build_mode/gene.nim", root / "src" / "gene.nim")
    let executable = addFileExt(root / "probe", ExeExt)
    let command = "nim c -r -d:NimblePkgVersion=0.1.0 --hints:off --path:" &
      shellQuote(absolutePath("src")) & " --out:" & shellQuote(executable)
    proc buildMode(flags = ""): string =
      let built = execCmdEx(command & " " & flags & " " &
        shellQuote(root / "src" / "gene.nim"), workingDir = root)
      checkpoint built.output
      check built.exitCode == 0
      built.output
    check "(release; " in buildMode()
    let cache = root / "build" / "nimcache" / "gene-ic"
    check fileExists(cache / "ic.version")
    let linked = getFileInfo(executable)
    check "(release; " in buildMode()
    check getFileInfo(executable).id == linked.id
    check getLastModificationTime(executable) == linked.lastWriteTime
    for flags in ["-d:geneDebug", "--ic:off -d:geneDebug"]:
      check "(debug; " in buildMode(flags)
      check "(release; " in buildMode()

  test "missing source paths report file not found":
    for path in ["nonexistent.gene", "missing/program.gene"]:
      let ran = runGene(["run", path])
      check ran.exitCode == 1
      check ("Error: file not found: " & path) in ran.output
      check "package.gene" notin ran.output

  test "os exit returns an explicit status without unwinding Gene ensure":
    let ran = runGene(["eval",
      "(try ($println \"before\") ($os/exit 75) ensure ($println \"unwound\"))"])
    check ran.exitCode == 75
    check ran.output.strip() == "before"
    let invalid = runGene(["eval", "($os/exit 256)"])
    check invalid.exitCode != 0
    check "os/exit status must be within 0..255" in invalid.output

  setup:
    createDir(cliDir)

  test "main return convention controls process exit":
    let nilMain = writeCliProgram("nil_main.gene", "(fn main [] nil)")
    var ran = runGene(["run", nilMain])
    check ran.exitCode == 0

    let intMain = writeCliProgram("int_main.gene", "(fn main [] 7)")
    ran = runGene(["run", intMain])
    check ran.exitCode == 7

  test "main receives command-line arguments":
    let argMain = writeCliProgram("arg_main.gene",
      "(fn main [args] (if (== args/0 \"ok\") 0 else 4))")
    let ran = runGene(["run", argMain, "ok"])
    check ran.exitCode == 0

  test "main receives its arguments as a (List Str)":
    let listMain = writeCliProgram("list_arg_main.gene",
      "(fn main [args : (List Str)] " &
      "(if (== args [\"a\" \"b,\" \"c d\"]) 0 else 4))")
    var ran = runGene(["run", listMain, "a", "b,", "c d"])
    check ran.exitCode == 0
    let emptyMain = writeCliProgram("empty_arg_main.gene",
      "(fn main [args : (List Str)] (if (== args []) 0 else 4))")
    ran = runGene(["run", emptyMain])
    check ran.exitCode == 0

  test "run reports tail-call fallback reasons once per source site":
    let program = writeCliProgram("tail_fallback.gene",
      "(fn typed_bounce [f n] : Str " &
      "  (if (== n 0) \"done\" else (f f (- n 1)))) " &
      "(fn main [] (typed_bounce typed_bounce 5) nil)")
    let quiet = runGene(["run", program])
    check quiet.exitCode == 0
    check "Tail-call fallback" notin quiet.output

    let reported = runGene(["run", "--report_tail_fallbacks", program])
    check reported.exitCode == 0
    check reported.output.count("Tail-call fallback [return_type]") == 1
    check "tail_fallback.gene" in reported.output

  test "a macro body that uses only $ names does not rerun the defining file":
    # `$name` is `gene/name`, and `gene` can be bound nowhere, so it needs no
    # compile-time copy of the defining module. Only a bare name does.
    let dollarOnly = writeCliProgram("macro_dollar_only.gene",
      "($println \"top level ran\") " &
      "(macro m [x] (do ($println \"body\") x)) " &
      "($println (m 1))")
    var ran = runGene(["run", dollarOnly])
    check ran.exitCode == 0
    check ran.output.count("top level ran") == 1
    check ran.output.count("body") == 1

    let gensymSwap = writeCliProgram("macro_gensym_once.gene",
      "($println \"top level ran\") " &
      "(macro swap [a b] (let tmp ($gensym \"tmp\")) " &
      "  `(do (var %tmp %a) (set %a %b) (set %b %tmp))) " &
      "(var tmp 1) (var y 2) (swap tmp y) ($println [tmp y])")
    ran = runGene(["run", gensymSwap])
    check ran.exitCode == 0
    check ran.output.count("top level ran") == 1
    check ran.output.contains("[2 1]")

    let bareName = writeCliProgram("macro_bare_name.gene",
      "($println \"top level ran\") " &
      "(fn helper [x] x) " &
      "(macro m [x] (helper x)) " &
      "($println (m 1))")
    ran = runGene(["run", bareName])
    check ran.exitCode == 0
    # A bare name still needs the definition module's bindings, so the file
    # runs once more in the compile-time copy (documented limit).
    check ran.output.count("top level ran") == 2

  test "gensym names are the same on every build of one module":
    let program = writeCliProgram("gensym_names.gene",
      "(macro names [] " &
      "  (let a ($gensym \"tmp\")) (let b ($gensym \"tmp\")) " &
      "  `(quote [%a %b])) " &
      "($println (names))")
    let first = runGene(["run", program])
    let second = runGene(["run", program])
    check first.exitCode == 0
    check first.output == second.output
    check first.output.contains("_0_1 ") or first.output.contains("_0_1")

  test "gene harness recovery nucleus has no plugin imports":
    for path in [
      "examples/gene-harness/src/kernel.gene",
      "examples/gene-harness/src/plugin_api.gene",
      "examples/gene-harness/src/storage/state.gene"
    ]:
      for line in readFile(path).splitLines:
        let stripped = line.strip
        if stripped.startsWith("(import"):
          check "plugins/" notin stripped

  test "filesystem checkpoint generation claims are cross-process exclusive":
    let root = cliDir / "harness_store_process_cas"
    if dirExists(root): removeDir(root)
    createDir(root)
    let contender = writeCliProgram("harness_store_contender.gene", """
(import $store/fs/[open:store_open Store StoreError])
(import $fs/[write_text exists?])
(fn main [args]
  (var root args/0)
  (var id args/1)
  (write_text $"${root}/ready-${id}" "ready")
  (while (! (&& (exists? $"${root}/ready-a")
                (exists? $"${root}/ready-b"))) nil)
  (var store (store_open ^root root))
  (try
    (store .Store:checkpoint 1 {^state {^winner id}})
    ($println $"committed ${id}")
  catch StoreError
    ($println $"${$err/kind} ${id}")))
""")
    let first = startProcess(geneExe,
      args = ["run", contender, root, "a"],
      options = {poStdErrToStdOut})
    let second = startProcess(geneExe,
      args = ["run", contender, root, "b"],
      options = {poStdErrToStdOut})
    let firstCode = first.waitForExit(10000)
    let secondCode = second.waitForExit(10000)
    let firstOutput = first.outputStream.readAll()
    let secondOutput = second.outputStream.readAll()
    first.close()
    second.close()
    check firstCode == 0
    check secondCode == 0
    let combined = firstOutput & secondOutput
    check combined.count("committed ") == 1
    check combined.count("conflict ") == 1

    let reader = writeCliProgram("harness_store_reader.gene", """
(import $store/fs/[open:store_open Store])
(fn main [args]
  (var store (store_open ^root args/0))
  (var loaded (store .Store:load_checkpoint))
  ($println loaded/generation loaded/records/state/winner))
""")
    let loaded = runGene(["run", reader, root])
    if loaded.exitCode != 0: checkpoint loaded.output
    check loaded.exitCode == 0
    check loaded.output.strip in ["1 a", "1 b"]

  test "run loads explicit structured logging config before the entry module":
    let logDir = cliDir / "configured_logs"
    createDir(logDir)
    let logPath = logDir / "events.jsonl"
    removeFile(logPath)
    let configPath = cliDir / "logging_config.gene"
    writeFile(configPath, """
{^level "warn"
 ^sinks {^main {^type "file" ^path "configured_logs/events.jsonl"
                 ^format "jsonl" ^flush "close"}}
 ^targets []
 ^loggers {{"app" : {^level "info" ^targets ["main"]}}}}
""")
    let fixture = writeCliProgram("logging_configured.gene", """
(import $log/[new_logger])
(var logger (new_logger "app/cli" ^payload {^service "test"}))
(logger .info "started" ^payload {^token "secret" ^count 2})
""")
    let ran = runGene(["run", "--log-config", configPath, fixture])
    if ran.exitCode != 0: checkpoint ran.output
    check ran.exitCode == 0
    check fileExists(logPath)
    let logged = readFile(logPath)
    check "\"logger\":\"app/cli\"" in logged
    check "\"message\":\"started\"" in logged
    check "\"service\":\"test\"" in logged
    check "\"token\":\"[redacted]\"" in logged

  test "invalid logging config fails before entry-module execution":
    let marker = cliDir / "bad_logging_marker"
    removeFile(marker)
    let configPath = cliDir / "bad_logging_config.gene"
    writeFile(configPath,
      "{^sinks {^console {^type \"console\"}} ^targets [\"missing\"]}")
    let fixture = writeCliProgram("bad_logging_entry.gene",
      "(import $fs/[write_text WriteDir]) " &
      "(write_text " & geneQuote(marker) & " \"ran\")")
    let ran = runGene(["run", "--log-config", configPath, fixture])
    check ran.exitCode == 1
    check "unknown sink 'missing'" in ran.output
    check not fileExists(marker)

  test "main parameter boundary errors include source location":
    let typedMain = writeCliProgram("typed_arg_main.gene",
      "(fn main [args : (List Int)] nil)")
    let ran = runGene(["run", typedMain, "x"])
    check ran.exitCode == 1
    check "parameter 'args' expected (List Int), got (List Str)" in ran.output
    check ("at " & normalizedPath(absolutePath(typedMain)) & ":1:1") in ran.output

  test "runurl runs a remote module graph with URL-relative imports":
    # design §15.9 (experimental): the entry URL redirects, so the relative
    # import must resolve against the final URL after redirects.
    buildGeneCli()
    let serverScript = cliDir / "urlmod_server.py"
    writeFile(serverScript, """
import http.server
import socketserver

ROUTES = {
    "/real/entry.gene":
        b'(import util_fn ^from "./util") ($println (+ (util_fn) 1))',
    "/real/util.gene": b'(fn util_fn [] 41)',
}


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/entry.gene":
            self.send_response(302)
            self.send_header("Location", "/real/entry.gene")
            self.end_headers()
            return
        body = ROUTES.get(self.path)
        if body is None:
            self.send_response(404)
            self.end_headers()
            return
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


with socketserver.TCPServer(("127.0.0.1", 0), Handler) as srv:
    print(f"PORT {srv.server_address[1]}", flush=True)
    srv.serve_forever()
""")
    let server = startProcess("python3", args = [serverScript],
                              options = {poUsePath, poStdErrToStdOut})
    try:
      let portLine = server.outputStream.readLine()
      check portLine.startsWith("PORT ")
      let port = portLine.split(' ')[1]
      let ran = runGene(["runurl",
                         "http://127.0.0.1:" & port & "/entry.gene"])
      checkpoint ran.output
      check ran.exitCode == 0
      check "42" in ran.output
    finally:
      server.terminate()
      server.close()

  test "runurl rejects non-localhost http before any fetch":
    let ran = runGene(["runurl", "http://example.invalid/x.gene"])
    check ran.exitCode == 1
    check "module URLs require https" in ran.output

  test "gene run cannot import URL modules":
    let fixture = writeCliProgram("url_import.gene",
      "(import x ^from \"https://127.0.0.1:1/x.gene\")")
    let ran = runGene(["run", fixture])
    check ran.exitCode == 1
    check "URL module imports require a 'gene runurl' entry" in ran.output

  test "gene view rejects non-TTY use before changing terminal mode":
    buildGeneCli()
    let fixture = writeCliProgram("view_non_tty.gene", "(server ^port 8080)\n")
    let ran = execCmdOnce(shellQuote(geneExe) & " view --readonly " &
                          shellQuote(fixture))
    check ran.exitCode == 1
    check "interactive terminal required" in ran.output

  test "gene view navigates in a pseudo-terminal and restores it":
    when defined(macosx):
      buildGeneCli()
      let fixture = writeCliProgram("view_tui.gene",
        "(server ^host \"127.0.0.1\" ^port 8080 ^routes [[GET] [POST]])\n")
      let outputFile = cliDir / "view_tui.out"
      removeFile(outputFile)
      let inner = "exec /usr/bin/env TERM=xterm-256color " &
                  shellQuote(geneExe) & " view --readonly " & shellQuote(fixture)
      let command = "/usr/bin/script -q /dev/null /bin/sh -c " &
                    shellQuote(inner) & " > " & shellQuote(outputFile) & " 2>&1"
      let terminal = startProcess("/bin/sh", args = ["-c", command],
                                  options = {poUsePath, poStdErrToStdOut})
      defer:
        if terminal.running: terminal.terminate()
        terminal.close()
      sleep(250)
      terminal.inputStream.write("jjjl\e[Bq")
      terminal.inputStream.flush()
      terminal.inputStream.close()
      let exitCode = terminal.waitForExit(5000)
      let output = readFile(outputFile)
      if exitCode != 0: checkpoint output
      check exitCode == 0
      check "Path: routes" in output
      check "GET" in output
      check "POST" in output

  test "gene view suspends and resumes around an external editor":
    when defined(macosx):
      buildGeneCli()
      let fixture = writeCliProgram("view_editor.gene", "(server ^port 8080)\n")
      let outputFile = cliDir / "view_editor.out"
      removeFile(outputFile)
      let inner = "exec /usr/bin/env TERM=xterm-256color " &
                  shellQuote(geneExe) & " view --editor /usr/bin/true " &
                  shellQuote(fixture)
      let command = "/usr/bin/script -q /dev/null /bin/sh -c " &
                    shellQuote(inner) & " > " & shellQuote(outputFile) & " 2>&1"
      let terminal = startProcess("/bin/sh", args = ["-c", command],
                                  options = {poUsePath, poStdErrToStdOut})
      defer:
        if terminal.running: terminal.terminate()
        terminal.close()
      sleep(250)
      terminal.inputStream.write("e")
      terminal.inputStream.flush()
      sleep(250)
      terminal.inputStream.write("q")
      terminal.inputStream.flush()
      terminal.inputStream.close()
      let exitCode = terminal.waitForExit(5000)
      let output = readFile(outputFile)
      if exitCode != 0: checkpoint output
      check exitCode == 0
      check "reloaded" in output
      check "\e[?1049l" in output

  test "public curses events are cancellable, Unicode-safe, and resize-aware":
    when defined(macosx):
      buildGeneCli()
      let fixture = writeCliProgram("curses_events.gene", """
(import $curses/[open close dimensions next_event])
(import $json/[stringify])
(var screen (open))
(try
  (do
    (var dims (dimensions screen))
    (var abandoned (next_event screen))
    (abandoned .cancel)
    ($sleep 50)
    (var text_event (await (next_event screen)))
    (var resize_event (await (next_event screen)))
    (close screen)
    ($println $"CURSES-EVENTS:${(stringify {^dims dims
                                           ^text text_event
                                           ^resize resize_event})}"))
  ensure
    (close screen))
""")
      let pidFile = cliDir / "curses_events.pid"
      let outputFile = cliDir / "curses_events.out"
      removeFile(pidFile)
      removeFile(outputFile)
      let inner = "echo $$ > " & shellQuote(pidFile) &
                  "; exec /usr/bin/env TERM=xterm-256color " &
                  shellQuote(geneExe) & " run " & shellQuote(fixture)
      let command = "/usr/bin/script -q /dev/null /bin/sh -c " &
                    shellQuote(inner) & " > " & shellQuote(outputFile) &
                    " 2>&1"
      let terminal = startProcess("/bin/sh", args = ["-c", command],
                                  options = {poUsePath, poStdErrToStdOut})
      defer:
        if terminal.running: terminal.terminate()
        terminal.close()
      let pidDeadline = getMonoTime() + initDuration(seconds = 3)
      while not fileExists(pidFile) and getMonoTime() < pidDeadline: sleep(10)
      check fileExists(pidFile)
      sleep(200)
      terminal.inputStream.write("é")
      terminal.inputStream.flush()
      sleep(200)
      check kill(Pid(parseInt(readFile(pidFile).strip())), SigWinch) == 0
      terminal.inputStream.close()
      let exitCode = terminal.waitForExit(5000)
      let output = readFile(outputFile)
      if exitCode != 0: checkpoint output
      check exitCode == 0
      check "CURSES-EVENTS:" in output
      check "\"type\":\"text\"" in output
      check "\"text\":\"é\"" in output
      check "\"type\":\"resize\"" in output
      check "\"rows\":" in output
      check "\"cols\":" in output
      check "\e[?1049l" in output

  test "public curses events decode editor control sequences":
    when defined(macosx):
      buildGeneCli()
      let fixture = writeCliProgram("curses_control_events.gene", """
(import $curses/[open close next_event])
(import $json/[stringify])
(var screen (open))
(try
  (do
    (var paste_start (await (next_event screen)))
    (var text_event (await (next_event screen)))
    (var pasted_enter (await (next_event screen)))
    (var paste_end (await (next_event screen)))
    (var newline (await (next_event screen)))
    (var page_up (await (next_event screen)))
    (var pane_previous (await (next_event screen)))
    (var pane_next (await (next_event screen)))
    (var complete (await (next_event screen)))
    (var reverse_search (await (next_event screen)))
    (var edit (await (next_event screen)))
    (var interrupt (await (next_event screen)))
    (var escape (await (next_event screen)))
    (var queued_text (await (next_event screen)))
    (close screen)
    ($println $"CURSES-CONTROLS:${(stringify [paste_start text_event
                                             pasted_enter paste_end newline
                                             page_up pane_previous pane_next
                                             complete reverse_search edit
                                             interrupt escape
                                             queued_text])}"))
  ensure
    (close screen))
""")
      let outputFile = cliDir / "curses_control_events.out"
      removeFile(outputFile)
      let inner = "exec /usr/bin/env TERM=xterm-256color " &
                  shellQuote(geneExe) & " run " & shellQuote(fixture)
      let command = "/usr/bin/script -q /dev/null /bin/sh -c " &
                    shellQuote(inner) & " > " & shellQuote(outputFile) &
                    " 2>&1"
      let terminal = startProcess("/bin/sh", args = ["-c", command],
                                  options = {poUsePath, poStdErrToStdOut})
      defer:
        if terminal.running: terminal.terminate()
        terminal.close()
      sleep(300)
      terminal.inputStream.write(
        "\e[200~x\n\e[201~\e[13;2u\e[5~\e[5;5~\e[6;5~\t\x12\x05\x03")
      terminal.inputStream.flush()
      sleep(100)
      # A printable byte already queued behind standalone Escape must be
      # pushed back rather than consumed as an unsupported Alt sequence.
      terminal.inputStream.write("\ep")
      terminal.inputStream.flush()
      terminal.inputStream.close()
      let exitCode = terminal.waitForExit(5000)
      let output = readFile(outputFile)
      if exitCode != 0: checkpoint output
      check exitCode == 0
      check "CURSES-CONTROLS:" in output
      check "\"type\":\"paste_start\"" in output
      check "\"text\":\"x\"" in output
      check "\"type\":\"enter\"" in output
      check "\"type\":\"paste_end\"" in output
      check "\"type\":\"newline\"" in output
      check "\"type\":\"page_up\"" in output
      check "\"type\":\"pane_previous\"" in output
      check "\"type\":\"pane_next\"" in output
      check "\"type\":\"complete\"" in output
      check "\"type\":\"reverse_search\"" in output
      check "\"type\":\"edit\"" in output
      check "\"type\":\"interrupt\"" in output
      check "\"type\":\"escape\"" in output
      check "\"text\":\"p\"" in output

  test "public curses ownership suppresses only diagnostic console output":
    when defined(macosx):
      buildGeneCli()
      let fixture = writeCliProgram("curses_log_suppression.gene", """
(import $curses/[open close draw])
(import $log/[new_logger log_warn])
(var logger (new_logger "app/curses_test"))
(var screen (open))
(try
  (do
    (draw screen ^output "screen active" ^output_scroll 0)
    (log_warn logger "hidden while screen owns terminal")
    (close screen)
    ($println "CURSES-LOG-SUPPRESSION:ok"))
  ensure
    (close screen))
""")
      let outputFile = cliDir / "curses_log_suppression.out"
      removeFile(outputFile)
      let inner = "exec /usr/bin/env TERM=xterm-256color " &
                  shellQuote(geneExe) & " run " & shellQuote(fixture)
      let command = "/usr/bin/script -q /dev/null /bin/sh -c " &
                    shellQuote(inner) & " > " & shellQuote(outputFile) &
                    " 2>&1"
      let terminal = startProcess("/bin/sh", args = ["-c", command],
                                  options = {poUsePath, poStdErrToStdOut})
      defer:
        if terminal.running: terminal.terminate()
        terminal.close()
      terminal.inputStream.close()
      let exitCode = terminal.waitForExit(5000)
      let output = readFile(outputFile)
      if exitCode != 0: checkpoint output
      check exitCode == 0
      check "CURSES-LOG-SUPPRESSION:ok" in output
      check "hidden while screen owns terminal" notin output
      check "\e[?1049l" in output

  test "public curses editor handles resize and bracketed Unicode paste":
    when defined(macosx):
      buildGeneCli()
      let fixture = writeCliProgram("curses_paste.gene", """
(import $curses/[open close read_input])
(var screen (open))
(try
  (do
    (var input (read_input screen ^prompt "" ^^multiline))
    (close screen)
    ($println $"CURSES-PASTE:${input}"))
  ensure
    (close screen))
""")
      let pidFile = cliDir / "curses_paste.pid"
      let outputFile = cliDir / "curses_paste.out"
      removeFile(pidFile)
      removeFile(outputFile)
      let inner = "echo $$ > " & shellQuote(pidFile) &
                  "; exec /usr/bin/env TERM=xterm-256color " &
                  shellQuote(geneExe) & " run " & shellQuote(fixture)
      let command = "/usr/bin/script -q /dev/null /bin/sh -c " &
                    shellQuote(inner) & " > " & shellQuote(outputFile) &
                    " 2>&1"
      let terminal = startProcess("/bin/sh", args = ["-c", command],
                                  options = {poUsePath, poStdErrToStdOut})
      defer:
        if terminal.running: terminal.terminate()
        terminal.close()
      let pidDeadline = getMonoTime() + initDuration(seconds = 3)
      while not fileExists(pidFile) and getMonoTime() < pidDeadline: sleep(10)
      check fileExists(pidFile)
      sleep(200)
      check kill(Pid(parseInt(readFile(pidFile).strip())), SigWinch) == 0
      sleep(100)
      terminal.inputStream.write("\e[200~hello\né\e[201~\n")
      terminal.inputStream.flush()
      terminal.inputStream.close()
      let exitCode = terminal.waitForExit(5000)
      let output = readFile(outputFile)
      if exitCode != 0: checkpoint output
      check exitCode == 0
      check "CURSES-PASTE:hello\né" in output.replace("\r\n", "\n")
      check "\e[?1049l" in output

  test "public curses editor browses submitted input history":
    when defined(macosx):
      buildGeneCli()
      let fixture = writeCliProgram("curses_history.gene", """
(import $curses/[open close read_input])
(var screen (open))
(try
  (do
    (var input
      (read_input screen ^prompt "" ^^multiline
                  ^history ["first command" "second command"]))
    (close screen)
    ($println $"CURSES-HISTORY:${input}"))
  ensure
    (close screen))
""")
      let outputFile = cliDir / "curses_history.out"
      removeFile(outputFile)
      let inner = "exec /usr/bin/env TERM=xterm-256color " &
                  shellQuote(geneExe) & " run " & shellQuote(fixture)
      let command = "/usr/bin/script -q /dev/null /bin/sh -c " &
                    shellQuote(inner) & " > " & shellQuote(outputFile) &
                    " 2>&1"
      let terminal = startProcess("/bin/sh", args = ["-c", command],
                                  options = {poUsePath, poStdErrToStdOut})
      defer:
        if terminal.running: terminal.terminate()
        terminal.close()
      sleep(300)
      # Type once, then browse newest -> oldest -> newest and submit. Each
      # event redraws the editor, but only initial ncurses setup may clear the
      # physical screen.
      terminal.inputStream.write("x\e[A\e[A\e[B\n")
      terminal.inputStream.flush()
      terminal.inputStream.close()
      let exitCode = terminal.waitForExit(5000)
      let output = readFile(outputFile)
      if exitCode != 0: checkpoint output
      check exitCode == 0
      check "CURSES-HISTORY:second command" in output
      check "[SCROLL +" notin output
      check output.count("\e[H\e[2J") <= 1
      check "\e[?1049l" in output

  test "public curses editor renders extension panes beside the transcript":
    when defined(macosx):
      buildGeneCli()
      let fixture = writeCliProgram("curses_panes.gene", """
(import $curses/[open close read_input])
(var screen (open))
(try
  (do
    (var input
      (read_input screen ^prompt "" ^^multiline
        ^output "MAIN-TRANSCRIPT"
        ^panes [{^title "ext 1" ^output "EXTENSION-ONE\nready"}
                {^title "ext 2" ^output "EXTENSION-TWO\ndone"}]))
    (close screen)
    ($println $"CURSES-PANES:${input}"))
  ensure
    (close screen))
""")
      let outputFile = cliDir / "curses_panes.out"
      removeFile(outputFile)
      let inner = "stty rows 18 cols 80; exec /usr/bin/env TERM=xterm-256color " &
                  shellQuote(geneExe) & " run " & shellQuote(fixture)
      let command = "/usr/bin/script -q /dev/null /bin/sh -c " &
                    shellQuote(inner) & " > " & shellQuote(outputFile) &
                    " 2>&1"
      let terminal = startProcess("/bin/sh", args = ["-c", command],
                                  options = {poUsePath, poStdErrToStdOut})
      defer:
        if terminal.running: terminal.terminate()
        terminal.close()
      sleep(300)
      terminal.inputStream.write("pane input\n")
      terminal.inputStream.flush()
      terminal.inputStream.close()
      let exitCode = terminal.waitForExit(5000)
      let output = readFile(outputFile)
      if exitCode != 0: checkpoint output
      check exitCode == 0
      check "MAIN-TRANSCRIPT" in output
      check "ext 1" in output
      check "EXTENSION-ONE" in output
      check "ext 2" in output
      check "EXTENSION-TWO" in output
      check "CURSES-PANES:pane input" in output
      check "\e[?1049l" in output

  test "public curses editor renders scrolled extension panes":
    when defined(macosx):
      buildGeneCli()
      let fixture = writeCliProgram("curses_pane_scroll.gene", """
(import $curses/[open close read_input])
(var screen (open))
(try
  (do
    (var input
      (read_input screen ^prompt "" ^^multiline
        ^output "MAIN-TRANSCRIPT"
        ^panes [{^title "ext"
                 ^output "PANE-SCROLL-TOP\nline-01\nline-02\nline-03\nline-04\nline-05\nline-06\nline-07\nline-08\nline-09\nline-10\nline-11\nline-12\nline-13\nline-14\nline-15\nline-16\nline-17\nline-18\nline-19\nline-20\nline-21\nline-22\nline-23\nline-24\nline-25\nline-26\nline-27\nline-28\nPANE-SCROLL-BOTTOM"
                 ^scroll 20}]))
    (close screen)
    ($println $"CURSES-PANE-SCROLL:${input}"))
  ensure
    (close screen))
""")
      let outputFile = cliDir / "curses_pane_scroll.out"
      removeFile(outputFile)
      let inner = "stty rows 18 cols 80; exec /usr/bin/env TERM=xterm-256color " &
                  shellQuote(geneExe) & " run " & shellQuote(fixture)
      let command = "/usr/bin/script -q /dev/null /bin/sh -c " &
                    shellQuote(inner) & " > " & shellQuote(outputFile) &
                    " 2>&1"
      let terminal = startProcess("/bin/sh", args = ["-c", command],
                                  options = {poUsePath, poStdErrToStdOut})
      defer:
        if terminal.running: terminal.terminate()
        terminal.close()
      sleep(300)
      terminal.inputStream.write("\n")
      terminal.inputStream.flush()
      terminal.inputStream.close()
      let exitCode = terminal.waitForExit(5000)
      let output = readFile(outputFile)
      if exitCode != 0: checkpoint output
      check exitCode == 0
      check "PANE-SCROLL-TOP" in output
      check "[SCROLL +" in output
      check "CURSES-PANE-SCROLL:" in output
      check "\e[?1049l" in output

  test "public curses renders the focused pane full-width on narrow terminals":
    when defined(macosx):
      buildGeneCli()
      let fixture = writeCliProgram("curses_focused_narrow.gene", """
(import $curses/[open close read_input])
(var screen (open))
(try
  (do
    (var input
      (read_input screen ^prompt "" ^^multiline
        ^output "MAIN-HIDDEN"
        ^panes [{^title "shell" ^output "FOCUSED-NARROW"
                 ^^focused}]))
    (close screen)
    ($println $"CURSES-FOCUSED:${input}"))
  ensure
    (close screen))
""")
      let outputFile = cliDir / "curses_focused_narrow.out"
      removeFile(outputFile)
      let inner = "stty rows 12 cols 40; exec /usr/bin/env TERM=xterm-256color " &
                  shellQuote(geneExe) & " run " & shellQuote(fixture)
      let command = "/usr/bin/script -q /dev/null /bin/sh -c " &
                    shellQuote(inner) & " > " & shellQuote(outputFile) &
                    " 2>&1"
      let terminal = startProcess("/bin/sh", args = ["-c", command],
                                  options = {poUsePath, poStdErrToStdOut})
      defer:
        if terminal.running: terminal.terminate()
        terminal.close()
      sleep(300)
      terminal.inputStream.write("\n")
      terminal.inputStream.flush()
      terminal.inputStream.close()
      let exitCode = terminal.waitForExit(5000)
      let output = readFile(outputFile)
      if exitCode != 0: checkpoint output
      check exitCode == 0
      check "FOCUSED-NARROW" in output
      check "CURSES-FOCUSED:" in output
      check "\e[?1049l" in output

  test "curses standalone Escape detection preserves queued typing":
    when defined(macosx):
      buildGeneCli()
      let fixture = writeCliProgram("curses_escape.gene", """
(import $curses/[open close read_input escape_pressed?])
(var screen (open))
(var found false)
(try
  (do
    (while (! found)
      ($sleep 25)
      (set found (escape_pressed? screen)))
    (var input (read_input screen ^prompt "" ^^multiline
                           ^history ["old "]))
    (close screen)
    ($println $"CURSES-ESCAPE:${found}:${input}"))
  ensure
    (close screen))
""")
      let outputFile = cliDir / "curses_escape.out"
      removeFile(outputFile)
      let inner = "exec /usr/bin/env TERM=xterm-256color " &
                  shellQuote(geneExe) & " run " & shellQuote(fixture)
      let command = "/usr/bin/script -q /dev/null /bin/sh -c " &
                    shellQuote(inner) & " > " & shellQuote(outputFile) &
                    " 2>&1"
      let terminal = startProcess("/bin/sh", args = ["-c", command],
                                  options = {poUsePath, poStdErrToStdOut})
      defer:
        if terminal.running: terminal.terminate()
        terminal.close()
      sleep(300)
      terminal.inputStream.write("\e[Aabc\e")
      terminal.inputStream.flush()
      sleep(300)
      terminal.inputStream.write("\n")
      terminal.inputStream.flush()
      terminal.inputStream.close()
      let exitCode = terminal.waitForExit(5000)
      let output = readFile(outputFile)
      if exitCode != 0: checkpoint output
      check exitCode == 0
      check "CURSES-ESCAPE:true:old abc" in output
      check "\e[?1049l" in output

  test "Escape cancels a tracked active task":
    when defined(macosx):
      buildGeneCli()
      let fixture = writeCliProgram("agent_escape_cancel.gene", """
(import $os/[begin_interrupt take_interrupt end_interrupt])
(import $curses/[open close escape_pressed?])
(var screen (open))
(var running ($cell true))
(var cancelled ($cell false))
(var done ($channel ^capacity 1))
(var task
  (spawn
    (try
      (do
        ($sleep 5000)
        ($println "too late"))
    ensure
      (done .close))))
(var armed (begin_interrupt))
(var watcher
  (spawn
    (while (running .get)
      ($sleep 25)
      (if (|| (take_interrupt) (escape_pressed? screen))
        (cancelled .set true)
        (task .cancel)
      else
        nil))))
(try (done .recv) catch ChannelClosed nil)
(running .set false)
(watcher .cancel)
(if armed (end_interrupt) else nil)
(close screen)
(if (cancelled .get)
  ($println "turn cancelled; enter steering to continue")
  else nil)
($println "AGENT-ESCAPE-DONE")
""")
      let outputFile = cliDir / "agent_escape_cancel.out"
      removeFile(outputFile)
      let inner = "exec /usr/bin/env TERM=xterm-256color " &
                  shellQuote(geneExe) & " run " & shellQuote(fixture)
      let command = "/usr/bin/script -q /dev/null /bin/sh -c " &
                    shellQuote(inner) & " > " & shellQuote(outputFile) &
                    " 2>&1"
      let terminal = startProcess("/bin/sh", args = ["-c", command],
                                  options = {poUsePath, poStdErrToStdOut})
      defer:
        if terminal.running: terminal.terminate()
        terminal.close()
      sleep(400)
      let cancelledAt = getMonoTime()
      terminal.inputStream.write("\e")
      terminal.inputStream.flush()
      terminal.inputStream.close()
      let exitCode = terminal.waitForExit(3000)
      let output = readFile(outputFile)
      if exitCode != 0: checkpoint output
      check exitCode == 0
      check (getMonoTime() - cancelledAt).inMilliseconds < 2000
      check "turn cancelled; enter steering to continue" in output
      check "AGENT-ESCAPE-DONE" in output
      check "too late" notin output
      check "\e[?1049l" in output

  test "public curses editor scrolls transcript with page keys":
    when defined(macosx):
      buildGeneCli()
      let fixture = writeCliProgram("curses_scroll.gene", """
(import $curses/[open close read_input])
(var screen (open))
(try
  (do
    (var input
      (read_input screen ^prompt "" ^^multiline
        ^output "SCROLL-TOP\nline-01\nline-02\nline-03\nline-04\nline-05\nline-06\nline-07\nline-08\nline-09\nline-10\nline-11\nline-12\nline-13\nline-14\nline-15\nline-16\nline-17\nline-18\nline-19\nline-20\nline-21\nline-22\nline-23\nline-24\nline-25\nline-26\nline-27\nline-28\nSCROLL-BOTTOM"))
    (close screen)
    ($println $"CURSES-SCROLL:${input}"))
  ensure
    (close screen))
""")
      let outputFile = cliDir / "curses_scroll.out"
      removeFile(outputFile)
      let inner = "exec /usr/bin/env TERM=xterm-256color " &
                  shellQuote(geneExe) & " run " & shellQuote(fixture)
      let command = "/usr/bin/script -q /dev/null /bin/sh -c " &
                    shellQuote(inner) & " > " & shellQuote(outputFile) &
                    " 2>&1"
      let terminal = startProcess("/bin/sh", args = ["-c", command],
                                  options = {poUsePath, poStdErrToStdOut})
      defer:
        if terminal.running: terminal.terminate()
        terminal.close()
      sleep(300)
      terminal.inputStream.write("\e[5~\n")
      terminal.inputStream.flush()
      terminal.inputStream.close()
      let exitCode = terminal.waitForExit(5000)
      let output = readFile(outputFile)
      if exitCode != 0: checkpoint output
      check exitCode == 0
      check "SCROLL-TOP" in output
      check "[SCROLL +" in output
      check "CURSES-SCROLL:" in output
      check "\e[?1049l" in output

  test "public curses editor captures mouse wheel transcript scrolling":
    when defined(macosx):
      buildGeneCli()
      let fixture = writeCliProgram("curses_mouse_scroll.gene", """
(import $curses/[open close read_input])
(var screen (open))
(try
  (do
    (var input
      (read_input screen ^prompt "" ^^multiline
        ^output "MOUSE-SCROLL-TOP\nline-01\nline-02\nline-03\nline-04\nline-05\nline-06\nline-07\nline-08\nline-09\nline-10\nline-11\nline-12\nline-13\nline-14\nline-15\nline-16\nline-17\nline-18\nline-19\nline-20\nline-21\nline-22\nline-23\nline-24\nline-25\nline-26\nline-27\nline-28\nMOUSE-SCROLL-BOTTOM"))
    (close screen)
    ($println $"CURSES-MOUSE-SCROLL:${input}"))
  ensure
    (close screen))
""")
      let outputFile = cliDir / "curses_mouse_scroll.out"
      removeFile(outputFile)
      let inner = "exec /usr/bin/env TERM=xterm-256color " &
                  shellQuote(geneExe) & " run " & shellQuote(fixture)
      let command = "/usr/bin/script -q /dev/null /bin/sh -c " &
                    shellQuote(inner) & " > " & shellQuote(outputFile) &
                    " 2>&1"
      let terminal = startProcess("/bin/sh", args = ["-c", command],
                                  options = {poUsePath, poStdErrToStdOut})
      defer:
        if terminal.running: terminal.terminate()
        terminal.close()
      sleep(300)
      # SGR mouse protocol: wheel up/down at column 1, row 1. Scrolling down
      # must return to the live tail even on macOS' ncurses mouse protocol v1.
      terminal.inputStream.write(
        repeat("\e[<64;1;1M", 5) & repeat("\e[<65;1;1M", 5) & "\n")
      terminal.inputStream.flush()
      terminal.inputStream.close()
      let exitCode = terminal.waitForExit(5000)
      let output = readFile(outputFile)
      if exitCode != 0: checkpoint output
      check exitCode == 0
      check "\e[?1000h" in output
      check "\e[?1006h" in output
      check "MOUSE-SCROLL-TOP" in output
      check "[SCROLL +" in output
      check output.rfind("MOUSE-SCROLL-BOTTOM") > output.rfind("[SCROLL +")
      check "CURSES-MOUSE-SCROLL:" in output
      check "\e[?1000l" in output

  test "public curses editor word-wraps transcript visual rows":
    when defined(macosx):
      buildGeneCli()
      let fixture = writeCliProgram("curses_word_wrap.gene", """
(import $curses/[open close read_input])
(var screen (open))
(try
  (do
    (var input
      (read_input screen ^prompt "" ^^multiline
        ^output "assistant|WRAP-BEGIN alpha beta gamma delta epsilon zeta eta theta WRAP-END"))
    (close screen)
    ($println $"CURSES-WRAP:${input}"))
  ensure
    (close screen))
""")
      let outputFile = cliDir / "curses_word_wrap.out"
      removeFile(outputFile)
      let inner = "stty rows 12 cols 32; exec /usr/bin/env TERM=xterm-256color " &
                  shellQuote(geneExe) & " run " & shellQuote(fixture)
      let command = "/usr/bin/script -q /dev/null /bin/sh -c " &
                    shellQuote(inner) & " > " & shellQuote(outputFile) &
                    " 2>&1"
      let terminal = startProcess("/bin/sh", args = ["-c", command],
                                  options = {poUsePath, poStdErrToStdOut})
      defer:
        if terminal.running: terminal.terminate()
        terminal.close()
      sleep(300)
      terminal.inputStream.write("\n")
      terminal.inputStream.flush()
      terminal.inputStream.close()
      let exitCode = terminal.waitForExit(5000)
      let output = readFile(outputFile)
      if exitCode != 0: checkpoint output
      check exitCode == 0
      check "WRAP-BEGIN" in output
      check "WRAP-END" in output
      check "CURSES-WRAP:" in output
      check "\e[?1049l" in output

  test "invalid main return is a boundary TypeFault":
    let badMain = writeCliProgram("bad_main.gene", "(fn main [] \"bad\")")
    let ran = runGene(["run", badMain])
    check ran.exitCode == 1
    check "TypeFault" in ran.output
    check "main return expected Nil or Int" in ran.output

  test "oversized main return is a boundary TypeFault":
    let bigMain = writeCliProgram("big_main.gene",
      "(fn main [] 9223372036854775808)")
    let ran = runGene(["run", bigMain])
    check ran.exitCode == 1
    check "TypeFault" in ran.output
    check "main return Int must fit in int64" in ran.output

suite "cli — gene eval":
  test "a forgotten interpolation prefix warns":
    let ran = runGene(["eval", "(let name 1) \"hi ${name}\""])
    check ran.exitCode == 0
    check "Warning: missing interpolation prefix" in ran.output

  test "unused lazy pipelines warn without running their callbacks":
    let ran = runGene(["eval", "([1 2] => $println)"])
    check ran.exitCode == 0
    check "Warning: unused lazy pipeline" in ran.output
    check "(stream)" in ran.output
    check "\n1\n2\n" notin ran.output
    let path = writeCliProgram("lazy_pipeline_warning.gene",
      "([1 2] => $println)\n")
    let executed = runGene(["run", path])
    check executed.exitCode == 0
    check "Warning: unused lazy pipeline" in executed.output

  setup:
    createDir(cliDir)

  test "evaluates source strings and prints the final value":
    let ran = runGene(["eval", "(var x 2) (+ x 3)"])
    check ran.exitCode == 0
    check ran.output.strip == "5"

  test "evaluates piped source as a single module from cwd":
    let root = cliDir / "eval_stdin"
    createDir(root)
    writeFile(root / "helper.gene", "(let answer 40)")
    let source = "(import answer ^from \"./helper\")\n(+ answer\n 2)\n"
    for args in [@["eval"], @["eval", "--errors-mode=dynamic", "-"]]:
      let ran = runGeneInput(args, source, workingDir = root)
      check ran.exitCode == 0
      check ran.output == "42\n"
    let err = runGeneInput(["eval"], "\n(missing)\n", workingDir = root)
    check err.exitCode == 1
    check "at <stdin>:2:1" in err.output

  test "explicit eval source leaves the pipe available to the program":
    let ran = runGeneInput(["eval", "($os/read_line)"], "data\n")
    check ran.exitCode == 0
    check ran.output == "\"data\"\n"

  test "imports from cwd with the ordinary module loader":
    let root = cliDir / "eval_imports"
    createDir(root)
    createDir(root / "nested")
    writeFile(root / "helper.gene",
      "(var answer 42) (fn plus_one [value] (+ value 1)) " &
      "(macro twice [value] `(+ %value %value))")
    writeFile(root / "nested" / "child.gene",
      "(import plus_one ^from \"../helper\") " &
      "(fn plus_two [value] (plus_one (plus_one value)))")
    for (source, expected) in [
      ("(import answer ^from \"./helper\") answer", "42"),
      ("(import * ^from \"./helper\") (plus_one answer)", "43"),
      ("(import *:helper ^from \"./helper\") helper/answer", "42"),
      ("(import twice ^from \"./helper\") (twice 21)", "42"),
      ("(import plus_two ^from \"./nested/child\") (plus_two 40)", "42"),
      ("(import $str/[join]) (join [\"a\" \"b\"] \"-\")", "\"a-b\"")
    ]:
      let ran = runGene(["eval", source], workingDir = root)
      check ran.exitCode == 0
      check ran.output.strip == expected
    var virtualFiles = 0
    for _ in walkFiles(root / ".gene-eval-*.gene"):
      inc virtualFiles
    check virtualFiles == 0

  test "cwd is the eval module's package boundary":
    let root = cliDir / "eval_boundary"
    createDir(root)
    writeFile(cliDir / "eval_outside.gene", "(var secret 1)")
    let ran = runGene(["eval",
      "(import secret ^from \"../eval_outside\") secret"],
      workingDir = root)
    check ran.exitCode == 1
    check "module path escapes package root" in ran.output

  test "eval errors include source location":
    let ran = runGene(["eval", "(missing)"])
    check ran.exitCode == 1
    check "undefined symbol: missing" in ran.output
    check "at <eval>:1:1" in ran.output

when defined(posix) and not defined(emscripten) and not defined(geneWasm):
  proc replPty(extra: openArray[(string, string)] = [],
               command: seq[string] = @[]): PtyProcess =
    buildGeneCli()
    var environment = sanitizedTerminalEnvironment().filterIt(
      not (it.startsWith("VISUAL=") or it.startsWith("EDITOR=") or
           it.startsWith("GENE_USER_PACKAGES=")))
    environment.add "GENE_USER_PACKAGES=" & (cliDir / "repl-user-packages")
    for (key, value) in extra:
      environment.add key & "=" & value
    spawnPty(if command.len > 0: command else: @[geneExe, "repl"],
             cwd = cliDir, cols = 120, environment = environment)

  proc awaitReplPty(child: PtyProcess, marker: string): string =
    let deadline = getMonoTime() + initDuration(seconds = 5)
    while getMonoTime() < deadline:
      result.add child.readAvailable().data
      if marker in result: return
      if child.pollExit():
        result.add child.readAvailable().data
        if marker in result: return
        break
      sleep(5)
    raise newException(IOError, "expected REPL output " & marker.escape &
      ", got " & result.escape)

  proc sendReplPty(child: PtyProcess, keys: string) =
    let deadline = getMonoTime() + initDuration(seconds = 5)
    var offset = 0
    while offset < keys.len and getMonoTime() < deadline:
      let written = child.writeAvailable(keys[offset .. ^1])
      offset += written
      if written == 0: sleep(5)
    if offset < keys.len:
      raise newException(IOError, "timed out writing REPL input")

  const replReady = "\e[?2004h"

  proc replPtyExit(child: PtyProcess): int =
    let deadline = getMonoTime() + initDuration(seconds = 5)
    while getMonoTime() < deadline:
      if child.pollExit(): return child.exitStatus
      sleep(5)
    raise newException(IOError, "timed out waiting for the REPL to exit")

suite "cli — gene repl":
  setup:
    createDir(cliDir)

  test "runReplSession can be driven programmatically":
    let app = initModuleContext(cliDir)
    let scope = newGlobalScope(app)
    var inputs = @["(var x 2)", "(+ x 4)", ":quit"]
    var index = 0
    var outText = ""
    var errText = ""
    let reader = proc(line: var string): bool =
      if index >= inputs.len:
        return false
      line = inputs[index]
      inc index
      true
    let writeOut = proc(text: string) =
      outText.add text
    let writeErr = proc(text: string) =
      errText.add text

    let code = runReplSession(scope, reader, writeOut, writeErr)

    check code == 0
    check outText.strip.splitLines == @["2", "6"]
    check errText == ""

  test "runReplSession writes newline on interactive eof":
    let app = initModuleContext(cliDir)
    let scope = newGlobalScope(app)
    var outText = ""
    var errText = ""
    let reader = proc(line: var string): bool =
      false
    let writeOut = proc(text: string) =
      outText.add text
    let writeErr = proc(text: string) =
      errText.add text

    let code = runReplSession(scope, reader, writeOut, writeErr,
                              ReplOptions(interactive: true, prompt: "gene> "))

    check code == 0
    check outText == "gene> \n"
    check errText == ""

  test "retains declarations across input lines":
    let ran = runGeneInput(["repl"], "(var x 2)\n(+ x 3)\n")
    check ran.exitCode == 0
    check ran.output.strip.splitLines == @["2", "5"]

  test "warns when a lazy pipeline is discarded in the repl":
    let ran = runGeneInput(["repl"], "([1 2] => $println)\n")
    check ran.exitCode == 0
    check "Warning: unused lazy pipeline" in ran.output

  test "continues reading after incomplete input":
    let ran = runGeneInput(["repl"], "(+ 1\n2)\n")
    check ran.exitCode == 0
    check ran.output.strip == "3"

  test "reports incomplete input on eof":
    let ran = runGeneInput(["repl"], "(+ 1\n")
    check ran.exitCode == 0
    check "Read error: unexpected EOF: unclosed '('" in ran.output

  test "interactive incomplete input uses continuation prompt":
    let app = initModuleContext(cliDir)
    let scope = newGlobalScope(app)
    var inputs = @["(+ 1", "2)", ":quit"]
    var index = 0
    var outText = ""
    var errText = ""
    let reader = proc(line: var string): bool =
      if index >= inputs.len:
        return false
      line = inputs[index]
      inc index
      true
    let writeOut = proc(text: string) =
      outText.add text
    let writeErr = proc(text: string) =
      errText.add text

    let code = runReplSession(scope, reader, writeOut, writeErr,
                              ReplOptions(interactive: true, prompt: "gene> "))

    check code == 0
    check outText == "gene> ....> 3\ngene> "
    check errText == ""

  when defined(posix) and not defined(emscripten) and not defined(geneWasm):
    test "TTY suggests keywords and lets the user pick a live completion":
      let child = replPty()
      defer: child.close()
      discard child.awaitReplPty(replReady & "gene> ")
      child.sendReplPty("(mac")
      discard child.awaitReplPty("\e[2m macro")
      child.sendReplPty("\x03(let repl_alpha 61) (let repl_beta 72)\r")
      discard child.awaitReplPty(replReady & "gene> ")
      child.sendReplPty("repl_")
      discard child.awaitReplPty("\e[2m repl_beta")
      child.sendReplPty("\t\e[B")
      discard child.awaitReplPty("\e[7m repl_beta")
      child.sendReplPty("\r")
      discard child.awaitReplPty("gene> repl_beta")
      child.sendReplPty("\r")
      check "\r\n72\r\n" in child.awaitReplPty(replReady)
      child.sendReplPty("\x04")
      check child.replPtyExit() == 0

    test "TTY completes live names and members at the UTF-8 cursor":
      let child = replPty()
      defer: child.close()
      discard child.awaitReplPty(replReady & "gene> ")
      child.sendReplPty("(let account {^name \"Élodie\" ^roles [1 2]})\r")
      check "{^name \"Élodie\" ^roles [1 2]}\r\n" in child.awaitReplPty(replReady)
      child.sendReplPty("\t")
      discard child.awaitReplPty("account  ")
      child.sendReplPty("account/\t")
      discard child.awaitReplPty("name  roles\r")
      child.sendReplPty("naé\e[D\t")
      discard child.awaitReplPty("gene> account/name")
      child.sendReplPty("\r")
      check "\r\n\"Élodie\"\r\n" in child.awaitReplPty(replReady)
      child.sendReplPty("\x04")
      discard child.awaitReplPty("\e[?2004l")
      check child.replPtyExit() == 0

    test "TTY edits continuation lines, recalls whole drafts, and searches history":
      let child = replPty()
      defer: child.close()
      discard child.awaitReplPty(replReady & "gene> ")
      child.sendReplPty("(+ 10\r")
      discard child.awaitReplPty("....> ")
      child.sendReplPty("9)\e[A\e[F\x7f\x7f20\r")
      check "\r\n29\r\n" in child.awaitReplPty(replReady)

      child.sendReplPty("(+ 50 1)\e[D\e[D\e[A")
      discard child.awaitReplPty("....> 9)")
      child.sendReplPty("\e[B")
      discard child.awaitReplPty("gene> (+ 50 1)")
      child.sendReplPty("2\r")
      check "\r\n71\r\n" in child.awaitReplPty(replReady)

      child.sendReplPty("\x12unmatched")
      discard child.awaitReplPty("(no match) unmatched>")
      child.sendReplPty("\x07\x12(+\x12")
      discard child.awaitReplPty("(+ 20 ↵ 9)")
      child.sendReplPty("\r")
      let selected = child.awaitReplPty("....> 9)")
      check "\r\n29\r\n" notin selected
      child.sendReplPty("\r")
      check "\r\n29\r\n" in child.awaitReplPty(replReady)

      child.sendReplPty("\e[200~(+ 70\n 3)\e[201~")
      let pasted = child.awaitReplPty("....>  3)")
      check "\r\n73\r\n" notin pasted
      child.sendReplPty("\r")
      check "\r\n73\r\n" in child.awaitReplPty(replReady)

      child.sendReplPty("(var side_effect 42) (+\r")
      discard child.awaitReplPty("....> ")
      child.sendReplPty("\x03side_effect\r")
      check "undefined symbol: side_effect" in child.awaitReplPty(replReady)
      child.sendReplPty(")\r")
      check "Read error:" in child.awaitReplPty(replReady)
      child.sendReplPty("(while true nil)\r")
      discard child.awaitReplPty("\e[?2004l")
      child.sendReplPty("\x03")
      check "interrupted" in child.awaitReplPty(replReady)
      child.sendReplPty("\x04")
      discard child.awaitReplPty("\e[?2004l")
      check child.replPtyExit() == 0

    test "TTY Ctrl-E round-trips the full draft and restores terminal modes":
      let editor = writeCliProgram("repl-test-editor", """#!/bin/sh
if [ "$(cat "$1")" = "$(printf '(+ 1\n 2')" ]; then
  printf '(+ 30\n 4)' > "$1"
elif [ "$(cat "$1")" = '(+ 80 1)' ]; then
  printf '(+ 1 1)' > "$1"
  exit 3
else
  rm "$1" "$0"
fi
""")
      setFilePermissions(editor, {fpUserRead, fpUserWrite, fpUserExec})
      let command = "before=$(stty -g) && " & shellQuote(geneExe) &
        " repl && echo CHECK_TERMINAL && IFS= read -r probe && after=$(stty -g); " &
        "if [ \"$probe\" = termios-probe ] && [ \"$after\" = \"$before\" ]; then " &
        "echo RESTORED; else echo \"before $before, after $after\"; exit 1; fi"
      let child = replPty([("EDITOR", shellQuote(editor))], @["/bin/sh", "-c", command])
      defer: child.close()
      discard child.awaitReplPty(replReady & "gene> ")
      child.sendReplPty("(+ 1\r")
      discard child.awaitReplPty("....> ")
      child.sendReplPty(" 2\x05")
      let updated = child.awaitReplPty("....>  4)")
      check "\r\n34\r\n" notin updated
      child.sendReplPty("\r")
      check "\r\n34\r\n" in child.awaitReplPty(replReady)

      child.sendReplPty("(+ 80 1)\x05")
      check "editor exited with status 3" in child.awaitReplPty(replReady)
      child.sendReplPty("\r")
      check "\r\n81\r\n" in child.awaitReplPty(replReady)

      child.sendReplPty("(+ 90 1)\x05")
      check "Could not edit draft" in child.awaitReplPty(replReady)
      child.sendReplPty("\r")
      check "\r\n91\r\n" in child.awaitReplPty(replReady)

      child.sendReplPty("(+ 97 1)\x05")
      check "Could not edit draft" in child.awaitReplPty(replReady)
      child.sendReplPty("\r")
      check "\r\n98\r\n" in child.awaitReplPty(replReady)
      child.sendReplPty("\x04")
      # The first canonical read clears macOS's transient PENDIN flag.
      discard child.awaitReplPty("CHECK_TERMINAL")
      child.sendReplPty("termios-probe\r")
      discard child.awaitReplPty("RESTORED")
      check child.replPtyExit() == 0

  test "rejects unknown repl options":
    let ran = runGene(["repl", "--bogus"])
    check ran.exitCode == 1
    check "unknown repl option: --bogus" in ran.output

  test "REPL imports persist and resolve relative to cwd":
    let root = cliDir / "repl-import-cwd"
    createDir(root / "lib")
    writeFile(root / "lib" / "values.gene", "(mod values) (var value 41)")
    writeFile(root / "sample.gene", "(mod sample) " &
      "(import value ^from \"./lib/values\") (fn answer [] (+ value 1))")
    let ran = runGeneInput(["repl"],
      "(import $math/[max])\n" &
      "(import answer ^from \"./sample\")\n" &
      "[(answer) (max 7 9)]\n:quit\n", workingDir = root)
    check ran.exitCode == 0
    check "[42 9]" in ran.output
    check "Error:" notin ran.output

  test "a missing REPL import reports an error and leaves the session usable":
    let ran = runGeneInput(["repl"], "(import x ^from \"./missing\")\n(+ 1 2)\n")
    check ran.exitCode == 0
    check "Error:" in ran.output
    check ran.output.strip.splitLines[^1] == "3"

  test "REPL cwd remains the import base inside a package subdirectory":
    let root = cliDir / "repl-package-cwd"
    createDir(root / "nested")
    writeFile(root / "package.gene",
      "{^format 1 ^name \"test/repl_cwd\" ^version \"0.1.0\"}")
    writeFile(root / "sample.gene", "(mod sample) (var value 7)")
    writeFile(root / "nested" / "sample.gene", "(mod sample) (var value 42)")
    let ran = runGeneInput(["repl"],
      "(import value ^from \"./sample\")\nvalue\n:quit\n",
      workingDir = root / "nested")
    check ran.exitCode == 0
    check ran.output.strip.splitLines[^1] == "42"

  test "REPL_ON_ERROR enters repl after eval errors":
    buildGeneCli()
    let command = "env REPL_ON_ERROR=1 " & shellQuote(geneExe) &
                  " eval " & shellQuote("(var x 2) missing")
    let ran = execCmdEx(command, input = "x\n:quit\n")
    check ran.exitCode == 1
    check "Error: undefined symbol: missing" in ran.output
    check "REPL_ON_ERROR=1: entering Gene REPL" in ran.output
    check "\n2\n" in ran.output

  test "REPL_ON_ERROR enters module repl after run errors":
    let path = writeCliProgram("run_error_repl.gene",
      "(var x 41) (fn main [] missing)")
    buildGeneCli()
    let command = "env REPL_ON_ERROR=1 " & shellQuote(geneExe) &
                  " run " & shellQuote(path)
    let ran = execCmdEx(command, input = "x\n:quit\n")
    check ran.exitCode == 1
    check "Error: undefined symbol: missing" in ran.output
    check "REPL_ON_ERROR=1: entering Gene REPL" in ran.output
    check "\n41\n" in ran.output

suite "cli — gene parse/fmt/compile":
  test "formatter help prints usage successfully":
    for option in ["--help", "-h"]:
      let ran = runGene(["fmt", option])
      check ran.exitCode == 0
      check "Usage: gene-fmt [<file.gene>|-]" in ran.output
      check "file not found" notin ran.output

  test "wrapping println returns nil and formatting keeps the prefix":
    let evaluated = runGene(["eval", "#@$println 42"])
    check evaluated.exitCode == 0
    check evaluated.output.strip() == "42\nnil"
    let path = writeCliProgram("reader_wrap.gene", "(let x #@tap (+ 1 2))\n")
    let formatted = runGene(["fmt", path])
    check formatted.exitCode == 0
    check formatted.output == "(let x #@ tap (+ 1 2))\n"

  setup:
    createDir(cliDir)

  test "parse, fmt, and compile accept piped source":
    let source = "(var x   1)\n[ x 2 ]\n"
    let parsed = runGeneInput(["parse"], source)
    check parsed.exitCode == 0
    check parsed.output == "(var x 1)\n[x 2]\n"
    let formatted = runGeneInput(["fmt", "-"], source)
    check formatted.exitCode == 0
    check formatted.output == parsed.output
    let compiled = runGeneInput(["compile"], "(panic \"compile should not run\")\n")
    check compiled.exitCode == 0
    check "opPanic" in compiled.output
    let compiledC = runGeneInput(["compile", "--target", "c", "-"],
      "(fn add64 [x : I64 y : I64] : I64 (+ x y))\n")
    check compiledC.exitCode == 0
    check "GeneNativeStatus gene_native_add64(" in compiledC.output
    for cmd in ["parse", "fmt", "compile"]:
      let invalid = runGeneInput([cmd, "-"], "(\n")
      check invalid.exitCode == 1
      check "<stdin>" in invalid.output

  test "parse prints canonical multi-form source":
    let path = writeCliProgram("parse_subject.gene",
      "(var x   1)\n" &
      "[x   2]\n")
    let ran = runGene(["parse", path])
    check ran.exitCode == 0
    check ran.output.strip.splitLines == @[
      "(var x 1)",
      "[x 2]"
    ]

  test "fmt is human-friendly: sugar restored, comments kept, forms wrapped":
    let path = writeCliProgram("fmt_subject.gene",
      "# header comment\n" &
      "\n" &
      "(var x (path a b))\n" &
      "(fn f [t] (if (== (path t done) 0) (quasiquote (li (unquote t))) " &
      "else \"a really really really really really long string to force a wrap\"))\n")
    let ran = runGene(["fmt", path])
    check ran.exitCode == 0
    let outText = ran.output
    check "# header comment" in outText          # comments preserved
    check "(var x a/b)" in outText               # slash-path resugared
    check "`(li %t)" in outText                  # quasiquote/unquote resugared
    check "\n  (if (== t/done 0)" in outText     # fn body wrapped + indented

    let lexical = writeCliProgram("fmt_lexical_dispatch.gene",
      "#\"a#b\"im # after regex\n" &
      "$\"\"\"hello ${name}\"\"\" # after interpolation\n" &
      "'a' # after char\n" &
      "#B64#SGk= # after bytes\n" &
      "2026-07-04T09:30Z # after datetime\n")
    let lexicalFmt = runGene(["fmt", lexical])
    check lexicalFmt.exitCode == 0
    check lexicalFmt.output.count("# after ") == 5
    check "#\"a#b\"im" in lexicalFmt.output

    let conversion = writeCliProgram("fmt_to_str.gene",
      "($to_str \"hello \" name)\n(let $ (fn [a b] (+ a b)))\n($ 1 2)\n")
    let conversionFmt = runGene(["fmt", conversion])
    check conversionFmt.exitCode == 0
    check conversionFmt.output ==
      "$\"hello ${name}\"\n(let $ (fn [a b] (+ a b)))\n($ 1 2)\n"
    check readAll(conversionFmt.output).mapIt(it.print()) ==
      readAll(readFile(conversion)).mapIt(it.print())

    let dollars = writeCliProgram("fmt_dollars.gene",
      "$\"\\${a} \\$(b) $5 $${c}\"\n")
    let dollarsFmt = runGene(["fmt", dollars])
    check dollarsFmt.exitCode == 0
    check dollarsFmt.output == readFile(dollars)

    let pipeline = writeCliProgram("fmt_pipeline.gene",
      "(source -> parse options => validate schema -> save db _)\n")
    let pipelineFmt = runGene(["fmt", pipeline])
    check pipelineFmt.exitCode == 0
    check pipelineFmt.output ==
      "(source\n" &
      "  -> parse options\n" &
      "  => validate schema\n" &
      "  -> save db _)\n"

    let typeHeader = writeCliProgram("fmt_type_parent.gene",
      "(type Child ^props {} : Parent)\n")
    let typeHeaderFmt = runGene(["fmt", typeHeader])
    check typeHeaderFmt.exitCode == 0
    check typeHeaderFmt.output == "(type Child : Parent ^props {})\n"

  test "fmt retains preferred qualified zero-argument path sends":
    let source = "a/.x\n(db .Db:close)\n(session/db .Db:close)\n" &
      "(db .Db:exec \"select 1\")\n((open_db) .Db:close)\n" &
      "(super .Read:x)\n(quote (db .Db:close))\n#(db .Db:close)\n"
    let path = writeCliProgram("fmt_zero_arg_sends.gene", source)
    let formatted = runGene(["fmt", path])
    check formatted.exitCode == 0
    check formatted.output == "a/.x\ndb/.Db:close\nsession/db/.Db:close\n" &
      "(db .Db:exec \"select 1\")\n((open_db) .Db:close)\n" &
      "(super .Read:x)\n(quote db/.Db:close)\n#(db .Db:close)\n"
    check readAll(formatted.output).mapIt(it.print()) ==
      readAll(source).mapIt(it.print())
    let second = writeCliProgram("fmt_zero_arg_sends_again.gene", formatted.output)
    check runGene(["fmt", second]).output == formatted.output

  test "fmt renders grouped selectors and compact aliases with comments":
    buildGeneCli()
    let source = """
(import a/ [b:bb c/ [d e:ee]] ^from "mod")
(import a/[
  b
  # c contains the last two selections
  c/d e:ee]
  ^from "mod")
(import [u:v w] ^from "old")
(quote (import [u:v w] ^from "old"))
(import [] ^from "setup")
(quote (import [] ^from "setup"))
(import a/[b c])
(import a/b/ [c d])
(import $str/[join trim])
(import gene/str/[trim:clean])
(import local/name)
(import local/[one two])
"""
    let file = writeCliProgram("fmt_imports.gene", source)
    let formatted = runGene(["fmt", file])
    checkpoint formatted.output
    check formatted.exitCode == 0
    check "(import a/[b:bb c/[d e:ee]] ^from \"mod\")" in formatted.output
    check "# c contains the last two selections" in formatted.output
    check "(import u:v w ^from \"old\")" in formatted.output
    check "(import ^from \"setup\")" in formatted.output
    check "(import a/[b c])" in formatted.output
    check "(import a/b/[c d])" in formatted.output
    check "(import $str/[join trim])" in formatted.output
    check "(import $str/[trim:clean])" in formatted.output
    check "(import local/name)" in formatted.output
    check "(import local/[one two])" in formatted.output
    let input = readAll(source)
    let output = readAll(formatted.output)
    for i in [0, 1, 3, 5, 6, 7, 8, 9, 10, 11]:
      check input[i].print() == output[i].print()
    let second = writeCliProgram("fmt_imports_again.gene", formatted.output)
    check runGene(["fmt", second]).output == formatted.output

  test "fmt puts the source after selectors and wraps long imports":
    buildGeneCli()
    let source = """
(import ^from "x" alpha beta)
(import ^from "y" alpha_one alpha_two alpha_three alpha_four alpha_five alpha_six alpha_seven alpha_eight)
(import ^from "z" alpha_one alpha_two alpha_three alpha_four alpha_five alpha_six alpha_seven alpha_eight alpha_nine alpha_ten alpha_eleven alpha_twelve)
"""
    let file = writeCliProgram("fmt_import_source_last.gene", source)
    let formatted = runGene(["fmt", file])
    checkpoint formatted.output
    check formatted.exitCode == 0
    check formatted.output ==
      "(import alpha beta ^from \"x\")\n" &
      "(import alpha_one alpha_two alpha_three alpha_four alpha_five " &
      "alpha_six alpha_seven alpha_eight\n" &
      "  ^from \"y\")\n" &
      "(import\n" &
      "  alpha_one\n" &
      "  alpha_two\n" &
      "  alpha_three\n" &
      "  alpha_four\n" &
      "  alpha_five\n" &
      "  alpha_six\n" &
      "  alpha_seven\n" &
      "  alpha_eight\n" &
      "  alpha_nine\n" &
      "  alpha_ten\n" &
      "  alpha_eleven\n" &
      "  alpha_twelve\n" &
      "  ^from \"z\")\n"
    let input = readAll(source)
    let output = readAll(formatted.output)
    for i in 0 .. 2:
      check input[i].print() == output[i].print()
    let second = writeCliProgram("fmt_import_source_last_again.gene", formatted.output)
    check runGene(["fmt", second]).output == formatted.output

  test "fmt output is parse-equivalent and idempotent on the todo app":
    buildGeneCli()
    let f1 = execCmdEx(shellQuote(geneExe) & " fmt examples/todo_app/src/main.gene")
    check f1.exitCode == 0
    let fmtPath = writeCliProgram("todo_fmt.gene", f1.output)
    # Same canonical forms as the original source.
    let p0 = execCmdEx(shellQuote(geneExe) & " parse examples/todo_app/src/main.gene")
    let p1 = execCmdEx(shellQuote(geneExe) & " parse " & shellQuote(fmtPath))
    check p0.exitCode == 0
    check p1.exitCode == 0
    check p0.output == p1.output
    # Formatting a second time changes nothing.
    let f2 = execCmdEx(shellQuote(geneExe) & " fmt " & shellQuote(fmtPath))
    check f2.exitCode == 0
    check f2.output == f1.output
    # Interior comments survive verbatim (the reader drops them; fmt keeps
    # the original span for forms that contain them).
    let commented = writeCliProgram("fmt_interior.gene",
      "(fn g [x]\n  # interior comment\n  x)\n")
    let f3 = runGene(["fmt", commented])
    check f3.exitCode == 0
    check "# interior comment" in f3.output

  test "style guide is the byte-exact formatter contract":
    buildGeneCli()
    let source = readFile("examples/style_guide.gene")
    let formatted = execCmdEx(
      shellQuote(geneExe) & " fmt examples/style_guide.gene")
    check formatted.exitCode == 0
    check formatted.output == source

    let paramFmtPath = writeCliProgram("fmt_params.gene",
      "(fn slice [xs : (List Int) ^from:start : Int = 0 ^to:stop : Int = 10] : (List Int)\n" &
      "  xs)\n")
    let paramFmt = runGene(["fmt", paramFmtPath])
    check paramFmt.exitCode == 0
    check paramFmt.output ==
      "(fn slice [xs : (List Int), ^from:start : Int = 0, ^to:stop : Int = 10] : (List Int)\n" &
      "  xs)\n"

    let path = writeCliProgram("fmt_style_layout.gene",
      "(fn layout [cond]\n" &
      "    (var value\n" &
      "        (build_value cond))\n" &
      "    (if cond\n" &
      "        (record value)\n" &
      "        (publish value))\n" &
      "    (if cond\n" &
      "      (record value)\n" &
      "      (publish value)\n" &
      "      else\n" &
      "      (discard value))\n" &
      "    (if cond (accept value)\n" &
      "      else (reject value))\n" &
      "    #(item ^value value))\n")
    let layout = runGene(["fmt", path])
    check layout.exitCode == 0
    check layout.output ==
      "(fn layout [cond]\n" &
      "  (var value (build_value cond))\n" &
      "  (if cond\n" &
      "    (record value)\n" &
      "    (publish value))\n" &
      "  (if cond\n" &
      "    (record value)\n" &
      "    (publish value)\n" &
      "  else\n" &
      "    (discard value))\n" &
      "  (if cond (accept value) else (reject value))\n" &
      "  #(item ^value value))\n"

  test "compile prints bytecode without executing forms":
    let path = writeCliProgram("compile_subject.gene",
      "(panic \"compile should not run\")")
    let ran = runGene(["compile", path])
    check ran.exitCode == 0
    check "opPanic" in ran.output
    check "Panic:" notin ran.output

  test "compile loads macro artifacts without running dependency top levels":
    discard writeCliProgram("compile_macro_dep.gene",
      "(macro twice [x] `(+ %x %x))\n" &
      "(panic \"dependency runtime should not run\")\n")
    let path = writeCliProgram("compile_macro_user.gene",
      "(import twice ^from \"./compile_macro_dep\")\n" &
      "(var answer (twice 21))\n")
    let ran = runGene(["compile", path])
    check ran.exitCode == 0
    check "twice" notin ran.output
    check "Panic:" notin ran.output

  test "compile exports a self-contained checked C header without a source file":
    let ran = runGene(["compile", "--c-header"])
    check ran.exitCode == 0
    check "typedef struct GeneNativeError" in ran.output
    check "typedef struct GeneNativeInt" in ran.output
    check "#include \"native_integer.h\"" notin ran.output
    check runGene(["compile", "--c-header", "extra.gene"]).exitCode != 0

  test "compile target c prints experimental typed_native C":
    let path = writeCliProgram("compile_c_subject.gene",
      "(fn add64 [x : I64 y : I64] : I64 (+ x y)) " &
      "(ffi/fn strlen ^library libc ^symbol \"strlen\" [s : C/CStr] : C/Size) " &
      "(fn main [] (panic \"compile c should not run\"))")
    let ran = runGene(["compile", "--target", "c", path])
    check ran.exitCode == 0
    check "#include <stdint.h>" in ran.output
    check "GeneNativeStatus gene_native_add64(GeneNativeError *" in ran.output
    check "const GeneAotModuleFunction gene_aot_module[] GENE_MAYBE_UNUSED = {" in ran.output
    # Manifest rows carry an entry_symbol between the C symbol and the repr;
    # it is empty for a function without ^native_entry.
    check "{\"add64\", \"gene_native_add64\", \"\", \"I64\", 2, &gene_frame_add64}," in
      ran.output
    check "extern size_t GENE_FFI_CDECL strlen(const char * s);" in ran.output
    check "GeneStatus gene_ffi_strlen" in ran.output
    check "Panic:" notin ran.output

  test "compile target c lowers scalar kernels with locals, loops, and math":
    # The shape numeric Gene is actually written in: a module `let` constant, a
    # `$math/...` call, division by that constant, un-annotated locals, a
    # `while` loop, and a nested call as an argument. Every one of these used to
    # push a function back to the interpreter, and together they meant no
    # ordinary numeric kernel lowered at all.
    let path = writeCliProgram("compile_c_kernel.gene",
      "(let two32 4294967296.0)\n" &
      "(fn wrap32 [v : F64] : F64\n" &
      "  (- v (* ($math/floor (/ v two32)) two32)))\n" &
      "(fn mix32 [h : F64] : F64 (wrap32 (+ (* h 1664525.0) 1013904223.0)))\n" &
      "(fn drive [n : F64] : F64\n" &
      "  (var acc 0.0)\n" &
      "  (var i 0.0)\n" &
      "  (while (< i n)\n" &
      "    (set acc (+ acc (mix32 (wrap32 i))))\n" &
      "    (set i (+ i 1.0)))\n" &
      "  acc)\n" &
      "(fn main [] (panic \"compile c should not run\"))")
    let ran = runGene(["compile", "--target", "c", path])
    check ran.exitCode == 0
    # The module constant is inlined, so the emitted C never names it.
    check "= floor(" in ran.output
    check "4294967296.0" in ran.output
    check "two32" notin ran.output
    # Un-annotated locals get their representation inferred.
    check "GeneNativeStatus gene_native_drive(GeneNativeError *" in ran.output
    check "while (true)" in ran.output
    # A nested call as a call argument.
    check "= gene_native_wrap32(" in ran.output
    check "= gene_native_mix32(" in ran.output
    # Gene rounds every float operation separately, so the compiled form must
    # not be allowed to contract a multiply-add into an FMA.
    check "#pragma STDC FP_CONTRACT OFF" in ran.output
    check "Panic:" notin ran.output

  test "compile target c refuses division by a non-constant divisor":
    # Gene raises on division by zero; C yields an infinity and says nothing.
    # The current lowering requires a provably non-zero divisor; otherwise
    # the function stays interpreted.
    let path = writeCliProgram("compile_c_divzero.gene",
      "(fn ratio [a : F64 b : F64] : F64 (/ a b))\n" &
      "(fn main [] nil)")
    let ran = runGene(["compile", "--target", "c", path])
    check ran.exitCode == 0
    check "gene_native_ratio" notin ran.output

  # A dedicated root, because `gene build` leaves package state beside its
  # input; sharing `cliDir` with the workspace-build tests made those resolve
  # against it and fail.
  proc writeGlProgram(name, src: string): string =
    let root = cliDir / "web_gl_root"
    createDir(root)
    result = root / name
    writeFile(result, src)

  test "build target web emits WebGL2 calls with compile-time enums":
    let path = writeGlProgram("web_gl.gene",
      "(mod web_gl ^profile web)\n" &
      "(fn upload [gl : Gl verts : (Buffer F32)] : Gl/Buffer\n" &
      "  (var vbo ($gl/create_buffer gl))\n" &
      "  ($gl/bind_buffer gl \"array\" vbo)\n" &
      "  ($gl/buffer_data gl \"array\" verts \"static\")\n" &
      "  ($gl/draw_elements gl \"triangles\" 36.0 \"u16\" 0.0)\n" &
      "  vbo)\n")
    let outDir = cliDir / "web_gl_root" / "out"
    let ran = runGene(["build", "--target", "web", path, "--out-dir", outDir])
    check ran.exitCode == 0
    let emitted = readFile(outDir / "web_gl.mjs")
    # Enum arguments are resolved to WebGL constants at compile time, so no
    # Gene-side spelling survives into the output.
    check "gl.bindBuffer(gl.ARRAY_BUFFER, vbo)" in emitted
    check "gl.bufferData(gl.ARRAY_BUFFER, verts, gl.STATIC_DRAW)" in emitted
    check "gl.drawElements(gl.TRIANGLES, 36.0, gl.UNSIGNED_SHORT, 0.0)" in emitted
    check "\"array\"" notin emitted
    check "\"static\"" notin emitted
    # `createBuffer` returns `WebGLBuffer | null`; Gene's type says non-null,
    # so the null is refused where it happens rather than at the draw call.
    check "$gene_gl_require(gl.createBuffer()" in emitted

  test "build target web rejects an unknown WebGL enum at compile time":
    let path = writeGlProgram("web_gl_bad.gene",
      "(mod web_gl_bad ^profile web)\n" &
      "(fn go [gl : Gl] : Nil ($gl/enable gl \"depth_testing\"))\n")
    let ran = runGene(["build", "--target", "web", path,
                       "--out-dir", cliDir / "web_gl_root" / "bad_out"])
    check ran.exitCode == 1
    check "unknown WebGL enum: depth_testing" in ran.output

  test "compile rejects reserved native targets explicitly":
    let path = writeCliProgram("compile_reserved_target.gene",
      "(fn main [] nil)")
    let ran = runGene(["compile", "--target", "llvm", path])
    check ran.exitCode == 1
    check "unsupported compile target: llvm" in ran.output

  test "build target web emits runnable ESM, TypeScript, declarations, and a source map":
    let path = writeCliProgram("web_slice.gene",
      "(mod web_slice ^profile web)\n" &
      "(fn choose [flag : Bool a : Str b : Str] : Str\n" &
      "  (if flag a else b))\n")
    let outDir = cliDir / "web_slice_out"
    createDir(outDir)
    let ran = runGene(["build", "--target", "web", "--out-dir", outDir, path])
    checkpoint ran.output
    check ran.exitCode == 0
    let jsPath = outDir / "web_slice.mjs"
    let tsPath = outDir / "web_slice.ts"
    let dtsPath = outDir / "web_slice.d.ts"
    let mapPath = outDir / "web_slice.mjs.map"
    let tsMapPath = outDir / "web_slice.ts.map"
    check fileExists(jsPath)
    check fileExists(tsPath)
    check fileExists(dtsPath)
    check fileExists(mapPath)
    check fileExists(tsMapPath)
    if fileExists(jsPath):
      let js = readFile(jsPath)
      check "export function choose(flag, a, b)" in js
      check "sourceMappingURL=web_slice.mjs.map" in js
      check "eval(" notin js
      check "Function(" notin js
    if fileExists(dtsPath):
      check "export declare function choose(flag: boolean, a: string, b: string): string;" in
        readFile(dtsPath)
    if fileExists(mapPath):
      let sourceMapText = readFile(mapPath)
      let sourceMap = parseJson(sourceMapText)
      # The map names its source by file name and embeds the text, so the same
      # module emits the same bytes in any checkout.
      check sourceMap["sources"][0].getStr() == extractFilename(path)
      check normalizedPath(absolutePath(path)) notin sourceMapText
      check "web_slice ^profile web" in sourceMap["sourcesContent"][0].getStr()
      check sourceMap["mappings"].getStr().contains(';')
      check sourceMap["mappings"].getStr() != "AAAA"
    if fileExists(jsPath):
      let executed = execCmdEx(
        "node --input-type=module -e " & shellQuote(
          "import { choose } from " & jsPath.absolutePath.escape() &
          "; console.log(choose(true, 'left', 'right'));"))
      checkpoint executed.output
      check executed.exitCode == 0
      check executed.output.strip == "left"

  test "web names are mangled injectively into legal JavaScript identifiers":
    check mangleWebName("ready?") == "ready$q"
    check mangleWebName("ready$q") == "ready$$q"
    check mangleWebName("ready?") != mangleWebName("ready$q")
    check mangleWebName("class") == "$r$class"
    check mangleWebName("2d") == "$n$2d"

  test "web list literals preserve shallow mutability":
    let path = writeCliProgram("web_list_mutability.gene",
      "(mod web_list_mutability ^profile web)\n" &
      "(fn mutable [] : (List Int) [1 2])\n" &
      "(fn immutable [] : (List Int) #[1 2])\n")
    let outDir = cliDir / "web_list_mutability_out"
    createDir(outDir)
    let ran = runGene(["build", "--target", "web", "--out-dir", outDir, path])
    checkpoint ran.output
    check ran.exitCode == 0
    let jsPath = outDir / "web_list_mutability.mjs"
    if fileExists(jsPath):
      let js = readFile(jsPath)
      check "return [1n, 2n];" in js
      check "return Object.freeze([1n, 2n]);" in js
      let executed = execCmdEx(
        "node --input-type=module -e " & shellQuote(
          "import { mutable, immutable } from " & jsPath.absolutePath.escape() &
          "; console.log(Object.isFrozen(mutable()), Object.isFrozen(immutable()))"))
      checkpoint executed.output
      check executed.exitCode == 0
      check executed.output.strip == "false true"

  test "build target web rejects VM-only forms with a profile reason":
    let path = writeCliProgram("web_rejected.gene",
      "(mod web_rejected ^profile web)\n" &
      "(fn raw! [x] x)\n")
    let outDir = cliDir / "web_rejected_out"
    createDir(outDir)
    let ran = runGene(["build", "--target", "web", "--out-dir", outDir, path])
    check ran.exitCode == 1
    check "fexpr 'raw!' is outside the web profile" in ran.output

  test "build target web reserves trailing bang for fexpr calls":
    let path = writeCliProgram("web_bang_message.gene",
      "(mod web_bang_message ^profile web)\n" &
      "(type Box ^props {}\n" &
      "  (message mutate! [] : Int 1))\n" &
      "(fn main [] : Int 0)\n")
    let outDir = cliDir / "web_bang_message_out"
    createDir(outDir)
    let ran = runGene(["build", "--target", "web", "--out-dir", outDir, path])
    check ran.exitCode == 1
    check "message names may not end in !" in ran.output

  test "web macro diagnostics point at the expansion call site":
    let path = writeCliProgram("web_macro_diagnostic.gene",
      "(mod web_macro_diagnostic ^profile web)\n" &
      "(macro broken [value] `(missing_web_fn %value))\n" &
      "\n" &
      "(fn run [] : Int (broken 1))\n")
    let outDir = cliDir / "web_macro_diagnostic_out"
    createDir(outDir)
    let ran = runGene(["build", "--target", "web", "--out-dir", outDir, path])
    check ran.exitCode == 1
    check "web_macro_diagnostic.gene:4:" in ran.output
    check "missing_web_fn" in ran.output

  test "web JS extern rejects an import name that cannot form ESM syntax":
    let path = writeCliProgram("web_bad_js_import.gene",
      "(mod web_bad_js_import ^profile web)\n" &
      "(js/fn host ^from \"./host.mjs\" ^import \"not-an-id\" [] : Nil)\n")
    let outDir = cliDir / "web_bad_js_import_out"
    createDir(outDir)
    let ran = runGene(["build", "--target", "web", "--out-dir", outDir, path])
    check ran.exitCode == 1
    check "js/fn ^import must be a JavaScript identifier" in ran.output

  test "build target web follows a closed graph of unconditional relative imports":
    discard writeCliProgram("web_dep.gene",
      "(mod web_dep ^profile web)\n" &
      "(fn invert [value : Bool] : Bool (! value))\n")
    let path = writeCliProgram("web_importer.gene",
      "(mod web_importer ^profile web)\n" &
      "(import invert ^from \"./web_dep.gene\")\n" &
      "(fn result [] : Bool (invert false))\n")
    let outDir = cliDir / "web_import_out"
    createDir(outDir)
    let ran = runGene(["build", "--target", "web", "--out-dir", outDir, path])
    checkpoint ran.output
    check ran.exitCode == 0
    check fileExists(outDir / "web_dep.mjs")
    check fileExists(outDir / "web_importer.mjs")
    if fileExists(outDir / "web_importer.mjs"):
      check "import { invert } from \"./web_dep.mjs\";" in
        readFile(outDir / "web_importer.mjs")
      let executed = execCmdEx(
        "node --input-type=module -e " & shellQuote(
          "import { result } from " &
          (outDir / "web_importer.mjs").absolutePath.escape() &
          "; console.log(result());"))
      checkpoint executed.output
      check executed.exitCode == 0
      check executed.output.strip == "true"

  test "web ABI checks exported calls, JS imports, and callbacks in both directions":
    writeFile(cliDir / "web_host.mjs",
      "export function upper(value, callback) {\n" &
      "  return callback(value.toUpperCase());\n" &
      "}\n")
    let path = writeCliProgram("web_interop.gene",
      "(mod web_interop ^profile web)\n" &
      "(js/fn host_upper ^from \"./web_host.mjs\" ^import \"upper\" " &
      "  [value : Str callback : (Fn [Str] Str)] : Str)\n" &
      "(fn decorate [value : Str] : Str ($to_str \"<\" value))\n" &
      "(fn run [value : Str] : Str (host_upper value decorate))\n" &
      "(fn run_with [value : Str callback : (Fn [Str] Str)] : Str " &
      "  (host_upper value callback))\n")
    let ran = runGene(["build", "--target", "web", "--out-dir", cliDir, path])
    checkpoint ran.output
    check ran.exitCode == 0
    let jsPath = cliDir / "web_interop.mjs"
    if fileExists(jsPath):
      let js = readFile(jsPath)
      check "from \"./web_host.mjs\"" in js
      check "$gene_check_str" in js
      check "$gene_check_callback" in js
      let executed = execCmdEx(
        "node --input-type=module -e " & shellQuote(
          "import { run, run_with } from " & jsPath.absolutePath.escape() &
          "; console.log(run('ada')); try { run(1) } catch (e) { console.log(e.name) }" &
          "; try { run_with('ada', () => 7) } catch (e) { console.log(e.name) }"))
      checkpoint executed.output
      check executed.exitCode == 0
      check executed.output.strip.splitLines ==
        @["<ADA", "TypeFault", "TypeFault"]

  test "file runtime errors include source location and snippet":
    let path = writeCliProgram("located_runtime_error.gene",
      "(var x 1)\n(+ x missing)\n")
    let ran = runGene(["run", path])
    check ran.exitCode == 1
    check "undefined symbol: missing" in ran.output
    check ("at " & normalizedPath(absolutePath(path)) & ":2:1") in ran.output
    check "2 | (+ x missing)" in ran.output

  test "serde references, instances, hooks, and value-refs round-trip across modules":
    ## Stages 3-4 (archive/docs/stdlib.md): type/enum/variant/
    ## protocol/fn refs to an imported module round-trip by identity; typed
    ## instances round-trip via direct construction (ctor never runs on
    ## read-back); serde/read resolves against loaded modules WITHOUT executing
    ## a module that only appears in a reference (no-code-execution property).
    discard writeCliProgram("serde_geometry.gene", """
(mod serde-geometry)
(type Point ^props {^x Int ^y Int})
(type Line ^props {^a Point ^b Point})
(enum Shape circle square triangle)
(enum Result (ok Any) (err Str))
(protocol Drawable (message draw [] : Str))
(fn area [p : Point] : Int (* p/x p/y))
(type Counter ^props {^n Int}
  (ctor [start] ($println "COUNTER-CTOR-RAN") (self .put `n start)))
(type Conn ^props {^host Str ^live Bool}
  (message serde_state [self] {^host self/host})
  (message serde_restore [state] (Conn ^host state/host ^^live)))
(type Handle ^repr native_wrapper ^props {^host Str}
  (ctor [host : Str] (set self/host host))
  (message serde_state [self] {^host self/host})
  (message serde_restore [state] (new Handle state/host)))
(type Opaque ^repr native_wrapper ^props {^host Str}
  (ctor [host : Str] (set self/host host)))
(type Registry ^props {^label Str ^marker Int?})
(impl SerdeRef for Registry)
(var REGISTRY (Registry ^label "the-one"))
""")
    discard writeCliProgram("serde_sidefx.gene", """
(mod serde-sidefx)
($println "SIDEFX-RAN")
(type Widget ^props {^n Int})
""")
    let prog = writeCliProgram("serde_refs.gene", """
(import $serde/[write read write_data SerdePolicy SerdeError])
(import $str/[contains? join])
(import Point Line Shape Result Drawable area Counter Conn Handle Opaque REGISTRY ^from "./serde_geometry")
(fn check [label ok] ($println (join [label (if ok "ok" else "FAIL")] " ")))
# stage 3: references
(check "type" (== Point (read (write Point))))
(check "enum" (== Shape (read (write Shape))))
(check "variant" (== Shape/circle (read (write Shape/circle))))
(check "protocol" (== Drawable (read (write Drawable))))
(var a2 (read (write area)))
(check "fn" (== 12 (a2 (Point ^x 3 ^y 4))))
(var imported-area area)
(var a3 (read (write imported-area)))
(check "fn-alias" (== 30 (a3 (Point ^x 5 ^y 6))))
(var t (write Point))
(check "ref-shape" (&& (contains? t "serde_type_ref") (contains? t "Point")))
(check "no-exec"
  (try (do (read "(serde_v1 (serde_type_ref ^module \"serde-sidefx\" ^path \"Widget\"))") false)
       catch SerdeError (contains? $err/.message "not loaded")))
# stage 4: typed instances via direct construction
(var p (Point ^x 3 ^y 4))
(check "inst" (== p (read (write p))))
(check "inst-nested"
  (== (Line ^a (Point ^x 1 ^y 2) ^b (Point ^x 5 ^y 6))
     (read (write (Line ^a (Point ^x 1 ^y 2) ^b (Point ^x 5 ^y 6))))))
(check "inst-variant-payload" (== (Result/ok 42) (read (write (Result/ok 42)))))
(check "inst-wd-reject"
  (try (do (write_data p) false) catch SerdeError (contains? $err/.message "not data")))
(check "inst-unknown-field"
  (try (do (read "(serde_v1 (serde_inst (serde_type_ref ^module \"serde_geometry\" ^path \"Point\") (serde_map false [\"x\" 1 \"y\" 2 \"z\" 9]) []))") false)
       catch SerdeError (contains? $err/.message "no field")))
# ctor must NOT run on read-back (`new` runs it once, printing the marker)
(var c (new Counter 7))
(var c2 (read (write c)))
(check "inst-no-ctor" (&& (== c c2) (== 7 c2/n)))
# stage 5: Serde hooks behind ^allow_restore
(var conn (Conn ^host "db" ^!live))
(var ht (write conn))
(check "hooked-form" (&& (contains? ht "serde_hooked") (! (contains? ht "live"))))
(check "hooked-no-allow"
  (try (do (read ht) false) catch SerdeError (contains? $err/.message "allow_restore")))
(var conn2 (read ht ^policy (SerdePolicy ^^allow_restore)))
(check "hooked-restore" (&& (== "db" conn2/host) (== true conn2/live)))
# native wrappers (design §16.6): reopened by their own restore hook, never
# reconstructed as data — and a blob can never forge one
(var handle (new Handle "db"))
(var wt (write handle))
(check "wrapper-hooked-form" (contains? wt "serde_hooked"))
(var handle2 (read wt ^policy (SerdePolicy ^^allow_restore)))
(check "wrapper-hooked-restore" (== "db" handle2/host))
(check "wrapper-no-hook-reject"
  (try (do (write (new Opaque "db")) false)
       catch SerdeError (contains? $err/.message "native wrapper")))
(check "wrapper-inst-blob-reject"
  (try (do (read "(serde_v1 (serde_inst (serde_type_ref ^module \"serde_geometry\" ^path \"Opaque\") (serde_map false [\"host\" \"forged\"]) []))") false)
       catch SerdeError (contains? $err/.message "native wrapper")))
# stage 6: SerdeRef module singleton -> identity value_ref
(check "value-ref-form" (contains? (write REGISTRY) "serde_value_ref"))
(var reg2 (read (write REGISTRY)))
(reg2 .put `marker 99)
(check "value-ref-identity" (== 99 REGISTRY/marker))
# a non-SerdeRef module instance serializes by value, not as a value_ref
(check "plain-by-value" (! (contains? (write (Point ^x 1 ^y 2)) "value_ref")))
""")
    let ran = runGene(["run", prog])
    check ran.exitCode == 0
    check "type ok" in ran.output
    check "enum ok" in ran.output
    check "variant ok" in ran.output
    check "protocol ok" in ran.output
    check "fn ok" in ran.output
    check "fn-alias ok" in ran.output
    check "ref-shape ok" in ran.output
    check "no-exec ok" in ran.output
    check "inst ok" in ran.output
    check "inst-nested ok" in ran.output
    check "inst-variant-payload ok" in ran.output
    check "inst-wd-reject ok" in ran.output
    check "inst-unknown-field ok" in ran.output
    check "inst-no-ctor ok" in ran.output
    check "hooked-form ok" in ran.output
    check "hooked-no-allow ok" in ran.output
    check "hooked-restore ok" in ran.output
    check "wrapper-hooked-form ok" in ran.output
    check "wrapper-hooked-restore ok" in ran.output
    check "wrapper-no-hook-reject ok" in ran.output
    check "wrapper-inst-blob-reject ok" in ran.output
    check "value-ref-form ok" in ran.output
    check "value-ref-identity ok" in ran.output
    check "plain-by-value ok" in ran.output
    check "FAIL" notin ran.output
    check "SIDEFX-RAN" notin ran.output
    # The ctor ran exactly once (from `new`), never during read-back.
    check ran.output.count("COUNTER-CTOR-RAN") == 1

suite "cli — gene doc":
  setup:
    createDir(cliDir)

  test "prints module metadata and declarations without calling main":
    let path = writeCliProgram("doc_subject.gene",
      "(mod docs @doc \"module docs\") " &
      "(var answer 42) " &
      "(fn helper [] answer) " &
      "(fn main [] (panic \"doc should not call main\"))")
    let ran = runGene(["doc", path])
    check ran.exitCode == 0
    let lines = ran.output.strip.splitLines
    check lines[0] == "Module: docs"
    check lines[1] == "Path: " & normalizedPath(absolutePath(path))
    check lines[2] == "Doc: module docs"
    check lines[3] == "Declarations:"
    check lines[4 .. ^1] == @[
      "- answer : Int",
      "- helper : Fn",
      "- main : Fn"
    ]
    check "this_mod" notin ran.output

  test "lists macro declarations from compiler metadata":
    let path = writeCliProgram("doc_macros.gene",
      "(mod docs) (macro twice [x] `(+ %x %x)) " &
      "(ns tools (macro identity [x] `%x)) " &
      "(fn main [] (panic \"doc should not call main\"))")
    let ran = runGene(["doc", path])
    check ran.exitCode == 0
    check "- twice : Macro" in ran.output
    check "Namespace tools:" in ran.output
    check "- identity : Macro" in ran.output
    check "- tools/identity" notin ran.output

  test "prints namespace declarations recursively":
    let path = writeCliProgram("doc_namespaces.gene",
      "(mod docs) " &
      "(ns util " &
      "  (var answer 42) " &
      "  (fn double [x] (+ x x)) " &
      "  (ns nested (var flag true)))")
    let ran = runGene(["doc", path])
    check ran.exitCode == 0
    let lines = ran.output.strip.splitLines
    check lines == @[
      "Module: docs",
      "Path: " & normalizedPath(absolutePath(path)),
      "Declarations:",
      "- util : Namespace",
      "Namespaces:",
      "Namespace util:",
      "- answer : Int",
      "- double : Fn",
      "- nested : Namespace",
      "Namespace util/nested:",
      "- flag : Bool"
    ]

  test "prints normalized import targets":
    let depPath = writeCliProgram("dep_for_doc.gene",
      "(var dep 1)")
    let path = writeCliProgram("doc_imports.gene",
      "(mod docs) " &
      "(import dep:local-dep ^from \"./dep_for_doc\") " &
      "(ns source (var item 2)) " &
      "(import source/[item:local-item]) " &
      "(var done true)")
    let ran = runGene(["doc", path])
    check ran.exitCode == 0
    let lines = ran.output.strip.splitLines
    check lines == @[
      "Module: docs",
      "Path: " & normalizedPath(absolutePath(path)),
      "Imports:",
      "- from \"./dep_for_doc\" -> " & normalizedPath(absolutePath(depPath)) &
        " [dep : local-dep]",
      "- source [item : local-item]",
      "Declarations:",
      "- done : Bool",
      "- source : Namespace",
      "Namespaces:",
      "Namespace source:",
      "- item : Int"
    ]

  test "reads the file without compiling or running it":
    let marker = cliDir / "doc_side_effect.txt"
    if fileExists(marker): removeFile(marker)
    let path = writeCliProgram("doc_no_run.gene",
      "(mod docs) " &
      "(import gone ^from \"./no_such_module\") " &
      "($println \"TOP-LEVEL-RAN\") " &
      "($fs/write_text " & "\"" & marker & "\" \"x\") " &
      "(var computed (undefined_name 1)) " &
      "(var typed : Str (undefined_name 2)) " &
      "(let ratio 1.5) " &
      "(fn helper ^private true [] 1) " &
      "(fn quoted! [x] x) " &
      "(fn main [] (panic \"doc should not call main\"))")
    let ran = runGene(["doc", path])
    check ran.exitCode == 0
    check "TOP-LEVEL-RAN" notin ran.output
    check not fileExists(marker)
    let lines = ran.output.strip.splitLines
    check lines == @[
      "Module: docs",
      "Path: " & normalizedPath(absolutePath(path)),
      "Imports:",
      "- from \"./no_such_module\" -> unresolved: module not found: " &
        "./no_such_module [gone]",
      "Declarations:",
      "- computed : var",
      "- helper : Fn",
      "- main : Fn",
      "- quoted! : Fexpr",
      "- ratio : Float",
      "- typed : Str"
    ]

  test "a file that does not read is an error":
    let path = writeCliProgram("doc_broken.gene", "(fn broken [")
    let ran = runGene(["doc", path])
    check ran.exitCode == 1
    check "read_error" in ran.output
    check "Declarations:" notin ran.output

  test "gene doc build writes the corpus and the lookup reads it":
    let root = cliDir / "doc_build"
    if dirExists(root): removeDir(root)
    createDir(root / "src")
    createDir(root / "docs" / "book")
    writeFile(root / "package.gene",
      "{^format 1 ^name \"test/doc_build\" ^version \"0.0.0\" " &
      "^library {^entry \"src/main.gene\"}}\n")
    writeFile(root / "src/main.gene",
      "(mod main @doc \"Built by the CLI.\")\n" &
      "(fn twice [x : Int] : Int @doc \"Double `x`.\" (* x 2))\n")
    writeFile(root / "docs/index.gene",
      "{^format 1 ^book [\"overview\"] " &
      "^reference [{^title \"Fixture\" ^namespaces [\"main\"]}] ^packages []}\n")
    writeFile(root / "docs/book/overview.md",
      "# Overview\n\nThe test book.\n\n## Start\n\nA page.\n")
    var ran = runGene(["doc", "build"], workingDir = root)
    check ran.exitCode == 0
    check "modules: 1" in ran.output
    check "entries: 1" in ran.output
    check "with @doc: 1" in ran.output
    check "pages: " in ran.output
    let docsDir = root / "build" / "docs"
    let data = docsDir / "modules" / "main.gene"
    check fileExists(data)
    if fileExists(data):
      let text = readFile(data)
      check "^module \"main\"" in text
      check "^id \"lib/main/twice\"" in text
    check fileExists(docsDir / "llms.txt")
    check fileExists(docsDir / "manifest.gene")
    check fileExists(docsDir / "names.gene")
    check fileExists(docsDir / "gene-docs.sqlite")
    check fileExists(docsDir / "md" / "lib" / "main" / "twice.md")
    check fileExists(docsDir / "md" / "book" / "overview.md")

    # `--out` writes the corpus elsewhere and leaves the package's build
    # directory alone, for a package that cannot be written to.
    let outDir = cliDir / "doc_build_out"
    if dirExists(outDir): removeDir(outDir)
    removeDir(root / "build")
    let relocated = runGene(["doc", "build", "--out", outDir], workingDir = root)
    check relocated.exitCode == 0
    check not dirExists(root / "build")
    check fileExists(outDir / "llms.txt")
    check fileExists(outDir / "md" / "lib" / "main" / "twice.md")
    check fileExists(outDir / "heads.gene")
    let fromOut = runGene(["doc", "show", "main/twice", "--corpus", outDir],
                          workingDir = root)
    check fromOut.exitCode == 0
    check "Double `x`." in fromOut.output
    ran = runGene(["doc", "build"], workingDir = root)
    check ran.exitCode == 0

    let show = runGene(["doc", "show", "main/twice", "--corpus", root],
                       workingDir = root)
    check show.exitCode == 0
    check "# main/twice" in show.output
    check "twice [x : Int] : Int" in show.output
    let showAlias = runGene(["doc", "show", "lib/main/twice",
                             "--corpus", root], workingDir = root)
    check showAlias.exitCode == 0
    check "# main/twice" in showAlias.output
    let missing = runGene(["doc", "show", "twic", "--corpus", root],
                          workingDir = root)
    check missing.exitCode == 0
    check "Nearest ids" in missing.output
    let index = runGene(["doc", "index", "--corpus", root], workingDir = root)
    check index.exitCode == 0
    check "# test/doc_build documentation" in index.output
    let listed = runGene(["doc", "ls", "lib/main", "--corpus", root],
                         workingDir = root)
    check listed.exitCode == 0
    check "lib/main/twice" in listed.output
    let searched = runGene(["doc", "search", "twice", "--corpus", root],
                           workingDir = root)
    check searched.exitCode == 0
    check "lib/main/twice" in searched.output
    let other = runGene(["doc", "index", "--corpus", root])
    check other.exitCode == 0
    check "# test/doc_build documentation" in other.output
    let bad = runGene(["doc", "show", "$str/join", "--corpus",
                       root / "missing-corpus"], workingDir = root)
    check bad.exitCode != 0
    check "no documentation corpus found" in bad.output

    let docsShow = runGene(["eval", "($docs/show \"main/twice\")"],
                           workingDir = root,
                           env = [("GENE_DOCS_ROOT", root)])
    check docsShow.exitCode == 0
    check "# main/twice" in docsShow.output
    let docsIndex = runGene(["eval", "($docs/index)"], workingDir = root,
                            env = [("GENE_DOCS_ROOT", root)])
    check docsIndex.exitCode == 0
    check "# test/doc_build documentation" in docsIndex.output
    let docsSearch = runGene(["eval", "($docs/search \"twice\")"],
                             workingDir = root,
                             env = [("GENE_DOCS_ROOT", root)])
    check docsSearch.exitCode == 0
    check "lib/main/twice" in docsSearch.output

    # A fatal builder failure does not run the generator or replace a corpus.
    let fatal = cliDir / "doc_build_fatal"
    if dirExists(fatal): removeDir(fatal)
    createDir(fatal / "src")
    createDir(fatal / "docs" / "book")
    createDir(fatal / "build" / "docs")
    writeFile(fatal / "package.gene",
      "{^format 1 ^name \"test/doc_fatal\" ^version \"0.0.0\" " &
      "^library {^entry \"src/main.gene\"}}\n")
    writeFile(fatal / "src/main.gene", "(mod main)\n(fn twice [] 1)\n")
    writeFile(fatal / "docs/index.gene",
      "{^format 1 ^book [\"overview\"] ^reference [] ^packages []}\n")
    writeFile(fatal / "docs/book/overview.md", "# Overview\n\n## Start\n\nx\n")
    writeFile(fatal / "build" / "docs" / "modules", "not a directory")
    let fatalRun = runGene(["doc", "build"], workingDir = fatal)
    check fatalRun.exitCode != 0
    check "Failed to create" in fatalRun.output or "modules" in fatalRun.output
    check not fileExists(fatal / "build" / "docs" / "llms.txt")

    # A source that does not read still writes the corpus, and the command
    # reports the failure.
    writeFile(root / "src" / "broken.gene", "(fn broken [\n")
    let broken = runGene(["doc", "build"], workingDir = root)
    check broken.exitCode != 0
    check "read_error" in broken.output or "file(s) did not read" in broken.output
    check fileExists(docsDir / "md" / "lib" / "main" / "twice.md")

suite "cli — example runner":
  proc exampleCliRoot(): string =
    result = cliDir / "example_runner"
    if dirExists(result): removeDir(result)
    createDir(result / "tests")

  proc writeExampleFixture(root, name, source: string) =
    createDir(parentDir(root / name))
    writeFile(root / name, source)

  proc runExamplesIn(root: string, args: openArray[string]):
      tuple[output: string, exitCode: int] =
    buildGeneCli()
    let saved = getCurrentDir()
    setCurrentDir(root)
    try: result = runGene(args)
    finally: setCurrentDir(saved)

  test "default discovery is recursive and ordered without calling main":
    let root = exampleCliRoot()
    writeExampleFixture(root, "tests/z_spec.gene", """
      (import $test/[describe it])
      (describe "z" (it "last" [] ($assert true)))
      (fn main [] (panic "main must not run"))
    """)
    writeExampleFixture(root, "tests/nested/a_spec.gene", """
      (import $test/[describe it])
      (describe "a" (it "first" [] ($assert true)))
    """)
    writeExampleFixture(root, "tests/helper.gene", "(panic \"not a spec\")")
    let ran = runExamplesIn(root, ["test"])
    check ran.exitCode == 0
    check "2 passed, 0 failed, 0 errors, 0 skipped" in ran.output
    check ran.output.find("a first") < ran.output.find("z last")

  test "explicit files and overlapping directories register once":
    let root = exampleCliRoot()
    let source = "(import $test/[describe it]) " &
      "(describe \"one\" (it \"example\" [] nil))"
    writeExampleFixture(root, "tests/one_spec.gene", source)
    writeExampleFixture(root, "manual.gene", source)
    var ran = runExamplesIn(root, ["test", "tests", "tests/one_spec.gene", "tests/."])
    check ran.exitCode == 0
    check "1 passed" in ran.output
    ran = runExamplesIn(root, ["test", "manual.gene"])
    check ran.exitCode == 0
    check "1 passed" in ran.output
    when defined(posix):
      createSymlink(root / "tests/one_spec.gene", root / "tests/alias_spec.gene")
      ran = runExamplesIn(root, ["test", "tests"])
      check ran.exitCode == 0
      check "1 passed" in ran.output
      createSymlink(root / "manual.gene", root / "tests/manual_spec.gene")
      ran = runExamplesIn(root, ["test", "tests"])
      check ran.exitCode == 0
      check "2 passed" in ran.output

  test "name filtering follows collection and matches nested descriptions":
    let root = exampleCliRoot()
    writeExampleFixture(root, "tests/math_spec.gene", """
      (import $test/[describe context it])
      (describe "math"
        (context "integers"
          (it "adds" [] ($assert true))
          (it "fails" [] ($assert false))))
    """)
    writeExampleFixture(root, "tests/other_spec.gene", """
      (import $test/[describe it])
      ($println "other module loaded")
      (describe "other" (it "unselected" [] ($assert false)))
    """)
    let ran = runExamplesIn(root, ["test", "tests", "--name", "math integers adds"])
    check ran.exitCode == 0
    check "other module loaded" in ran.output
    check "1 passed" in ran.output
    check "[passed] math integers adds" in ran.output

  test "failures print operands and source while cleanup and later examples run":
    let root = exampleCliRoot()
    writeExampleFixture(root, "tests/failure_spec.gene", """
(import $test/[describe it after_each assert_equal])
(describe "failure"
  (after_each [] ($println "cleaned"))
  (it "values" []
    (assert_equal 1 2))
  (it "next" [] ($assert true)))
""")
    let ran = runExamplesIn(root, ["test"])
    check ran.exitCode == 1
    check "expected: 2" in ran.output
    check "actual: 1" in ran.output
    check "failure_spec.gene:5:" in ran.output
    check ran.output.count("cleaned") == 2
    check "1 passed, 1 failed, 0 errors" in ran.output

  test "load failure prevents execution of the collected subset":
    let root = exampleCliRoot()
    writeExampleFixture(root, "tests/a_spec.gene", """
      (import $test/[describe it])
      (describe "ready" (it "deferred" [] ($println "BODY RAN")))
    """)
    writeExampleFixture(root, "tests/z_spec.gene", "(unclosed")
    let ran = runExamplesIn(root, ["test"])
    check ran.exitCode == 1
    check "BODY RAN" notin ran.output
    check "collection:" in ran.output
    check "0 passed" in ran.output

  test "run during module collection and invalid registration fail":
    let root = exampleCliRoot()
    for source in [
      "(import $test/[describe it run]) " &
        "(describe \"g\" (it \"e\" [] ($println \"BODY RAN\"))) (run)",
      "(import $test/[it]) (it \"outside\" [] nil)"]:
      writeExampleFixture(root, "tests/bad_spec.gene", source)
      let ran = runExamplesIn(root, ["test"])
      check ran.exitCode == 1
      check "BODY RAN" notin ran.output

  test "empty selection and invalid command usage return two":
    let root = exampleCliRoot()
    for args in [@["test"], @["test", "--unknown"], @["test", "--name"],
                 @["test", "missing.gene"],
                 @["test", "--package-root", "missing-directory"]]:
      let ran = runExamplesIn(root, args)
      check ran.exitCode == 2
    writeExampleFixture(root, "tests/one_spec.gene",
      "(import $test/[describe it]) (describe \"one\" (it \"example\" [] nil))")
    let empty = runExamplesIn(root, ["test", "--name=missing"])
    check empty.exitCode == 2
    check "No examples selected" in empty.output

  test "all skipped succeeds and direct gene run uses the same report":
    let root = exampleCliRoot()
    writeExampleFixture(root, "tests/skip_spec.gene", """
      (import $test/[describe it run])
      (describe "later" (it "skipped" [] ^skip "waiting" ($assert false)))
      (fn main [args] : Int (let result (run)) result/exit_code)
    """)
    for args in [@["test"], @["run", "tests/skip_spec.gene"]]:
      let ran = runExamplesIn(root, args)
      check ran.exitCode == 0
      check "0 passed, 0 failed, 0 errors, 1 skipped" in ran.output
      check "waiting" in ran.output

  test "modules and imported helpers use normal package resolution":
    let root = exampleCliRoot()
    writeExampleFixture(root, "src/math.gene", "(fn twice [n] (* n 2))")
    writeExampleFixture(root, "tests/math_spec.gene", """
      (import twice ^from "../src/math.gene")
      (import $test/[describe:suite it:example])
      (suite "math" (example "twice" [] ($assert (== (twice 3) 6))))
    """)
    let ran = runExamplesIn(root, ["test", "tests/math_spec.gene"])
    check ran.exitCode == 0
    check "1 passed" in ran.output

suite "cli — Gene package builds":
  proc buildCliRoot(): string =
    result = cliDir / "package_build"
    if dirExists(result):
      removeDir(result)
    createDir(result)

  proc writeBuildFixture(path, source: string) =
    createDir(parentDir(path))
    writeFile(path, source)

  proc runBuildGeneIn(dir: string,
                      args: openArray[string]): tuple[output: string,
                                                      exitCode: int] =
    buildGeneCli()
    let saved = getCurrentDir()
    setCurrentDir(dir)
    try:
      result = runGene(args)
    finally:
      setCurrentDir(saved)

  test "build selects products, writes views, and explains no-op reuse":
    let root = buildCliRoot()
    writeBuildFixture(root / "package.gene", """
{^format 1 ^name "acme/app" ^version "1.0.0"
 ^applications [
   (application "cli" ^entry "src/cli.gene")
   (application "admin" ^entry "src/admin.gene")]}
""")
    writeBuildFixture(root / "src/cli.gene", "(fn main [] 0)")
    writeBuildFixture(root / "src/admin.gene", "(fn main [] 0)")

    var ran = runGene(["build", "--package-root", root, "cli", "--explain"])
    if ran.exitCode != 0: checkpoint ran.output
    check ran.exitCode == 0
    check "Built acme/app:cli -> " in ran.output
    check "rebuilt 1 derivation" in ran.output
    check fileExists(root / "package.gene.lock")

    ran = runGene(["build", "--package-root", root, "cli", "--locked",
                   "--explain"])
    if ran.exitCode != 0: checkpoint ran.output
    check ran.exitCode == 0
    check "cache hit" in ran.output

  test "run --snapshot of an application entry reuses its built bundle":
    let root = buildCliRoot()
    writeBuildFixture(root / "package.gene", """
{^format 1 ^name "acme/snap" ^version "1.0.0"
 ^applications [(application "cli" ^entry "src/main.gene")]}
""")
    writeBuildFixture(root / "src/main.gene",
      "(import label ^from \"./label\") (fn main [] ($println (label)))")
    writeBuildFixture(root / "src/label.gene", "(fn label [] \"snap-ok\")")
    writeBuildFixture(root / "src/other.gene", "(fn main [] ($println \"other-ok\"))")
    proc storedBundles(): int =
      for path in walkDirRec(cliArtifactStore / "objects"):
        if path.endsWith("artifact.gir"): inc result
    let before = storedBundles()
    var ran = runGene(["run", "--snapshot", "--package-root", root,
                       root / "src/main.gene"])
    if ran.exitCode != 0: checkpoint ran.output
    check ran.exitCode == 0
    check ran.output.strip == "snap-ok"
    # The run stored its compiled bundle ...
    let stored = storedBundles()
    check stored > before
    # ... and a second start loads it instead of compiling again.
    ran = runGene(["run", "--snapshot", "--package-root", root,
                   root / "src/main.gene"])
    check ran.exitCode == 0
    check ran.output.strip == "snap-ok"
    check storedBundles() == stored
    # An entry that is not a declared application still runs from the capture.
    ran = runGene(["run", "--snapshot", "--package-root", root,
                   root / "src/other.gene"])
    if ran.exitCode != 0: checkpoint ran.output
    check ran.exitCode == 0
    check ran.output.strip == "other-ok"

  test "selected resources are readable from the pinned package":
    let root = buildCliRoot()
    writeBuildFixture(root / "package.gene", """
{^format 1 ^name "acme/report" ^version "1.0.0"
 ^applications [(application "cli" ^entry "src/main.gene" ^uses ["assets"])]
 ^files {^include ["package.gene" "src/**" "data/**"]}
 ^build [(resources "assets" ^files ["data/schema.json"])]}
""")
    writeBuildFixture(root / "src/main.gene",
      "(fn main [args] ($println ($pkg/read_text this_pkg \"data/schema.json\")))")
    writeBuildFixture(root / "data/schema.json", "{\"name\":\"Ada\"}")
    var ran = runGene(["run", "--package-root", root, "cli"])
    if ran.exitCode != 0: checkpoint ran.output
    check ran.exitCode == 0
    check ran.output.strip == "{\"name\":\"Ada\"}"
    ran = runGene(["build", "--package-root", root, "cli", "--locked",
                   "--explain"])
    if ran.exitCode != 0: checkpoint ran.output
    check ran.exitCode == 0
    check "cache hit" in ran.output

  test "materialized resources repair cache bytes and release leases":
    let root = buildCliRoot()
    let cache = cliDir / "resource_cache"
    if dirExists(cache): removeDir(cache)
    writeBuildFixture(root / "package.gene", """
{^format 1 ^name "acme/materialize" ^version "1.0.0"
 ^applications [(application "cli" ^entry "src/main.gene" ^uses ["assets"])]
 ^files {^include ["package.gene" "src/**" "data/**"]}
 ^build [(resources "assets" ^files ["data/value.txt"])]}
""")
    writeBuildFixture(root / "src/main.gene", """
(fn main [args]
  (let first ($pkg/materialize this_pkg "data/value.txt"))
  (let path (first .path))
  (let before (/materialized_resource_leases ($runtime/gc_stats)))
  (first .close)
  ($fs/write_text path "corrupt")
  (let second ($pkg/materialize this_pkg "data/value.txt"))
  (let restored ($fs/read_text (second .path)))
  (let reopened (/materialized_resource_leases ($runtime/gc_stats)))
  (second .close)
  ($println [before restored reopened
             (/materialized_resource_leases ($runtime/gc_stats))
             (try (second .path) false catch PackageResourceError true)]))
""")
    writeBuildFixture(root / "data/value.txt", "verified")
    let hadCache = existsEnv("GENE_USER_PACKAGES")
    let oldCache = getEnv("GENE_USER_PACKAGES")
    putEnv("GENE_USER_PACKAGES", cache)
    try:
      let ran = runGene(["run", "--package-root", root, "cli"])
      if ran.exitCode != 0: checkpoint ran.output
      check ran.exitCode == 0
      check ran.output.strip == "[1 \"verified\" 1 0 true]"
    finally:
      if hadCache: putEnv("GENE_USER_PACKAGES", oldCache)
      else: delEnv("GENE_USER_PACKAGES")

  test "native_binary selects a verified target and rejects ABI mismatches":
    let root = buildCliRoot()
    let cCompiler = findExe("cc")
    if cCompiler.len == 0:
      skip()
    let source = root / "native/demo.c"
    let binary = root / "native/demo.bin"
    writeBuildFixture(source,
      "#include <stdint.h>\nint64_t native_answer(int64_t value) { return value + 1; }\n")
    let flags = when defined(macosx): @["-dynamiclib", "-fPIC"]
                else: @["-shared", "-fPIC"]
    let compiler = startProcess(cCompiler, args = flags &
      @[source, "-o", binary], options = {poStdErrToStdOut})
    let compilerOutput = compiler.outputStream.readAll()
    check compiler.waitForExit() == 0
    if not fileExists(binary): checkpoint compilerOutput
    compiler.close()
    let goodDigest = "sha256:" & sha256File(binary)
    let target = hostCPU & "-" & hostOS
    proc manifest(variantTarget, digest, kind: string,
                  version: int): string =
      "{^format 1 ^name \"acme/native\" ^version \"1.0.0\" " &
      "^applications [(application \"cli\" ^entry \"src/main.gene\" " &
      "^uses [\"demo\"])] " &
      "^files {^include [\"package.gene\" \"src/**\" \"native/**\"]} " &
      "^build [(native_binary \"demo\" ^variants [" &
      "{^target \"" & variantTarget & "\" ^file \"native/demo.bin\" " &
      "^digest \"" & digest & "\" ^abi_kind " & kind &
      " ^abi_version " & $version & "}])]}"
    writeBuildFixture(root / "src/main.gene", """
(fn main [args]
  (let lease ($pkg/native_binary this_pkg "demo"))
  (let lib ($ffi/open (lease .path)))
  (let answer ($ffi/bind lib "native_answer" [C/Int64] C/Int64))
  (let value (answer 41))
  ($ffi/Library/close lib)
  (lease .close)
  ($println [value (/materialized_resource_leases ($runtime/gc_stats))]))
""")
    writeBuildFixture(root / "package.gene",
      manifest(target, goodDigest, "c_abi", 1))
    var ran = runGene(["run", "--package-root", root, "cli"])
    if ran.exitCode != 0: checkpoint ran.output
    check ran.exitCode == 0
    check ran.output.strip == "[42 0]"
    when defined(posix):
      let prefix = cliDir / "native_binary_install"
      if dirExists(prefix): removeDir(prefix)
      ran = runGene(["install", "cli", "--prefix", prefix,
                     "--package-root", root])
      if ran.exitCode != 0: checkpoint ran.output
      check ran.exitCode == 0
      let hidden = root & ".hidden"
      if dirExists(hidden): removeDir(hidden)
      moveDir(root, hidden)
      try:
        let launched = startProcess(prefix / "bin" / "cli", getTempDir(),
                                    options = {poStdErrToStdOut})
        let output = launched.outputStream.readAll()
        check launched.waitForExit() == 0
        launched.close()
        check output.strip == "[42 0]"
      finally:
        moveDir(hidden, root)
    writeBuildFixture(root / "package.gene",
      manifest("foreign-cpu-foreign-os", goodDigest, "c_abi", 1))
    ran = runGene(["build", "--package-root", root, "cli"])
    check ran.exitCode != 0
    check "no unique variant" in ran.output
    writeBuildFixture(root / "package.gene",
      manifest(target, goodDigest, "gene_api", 99))
    ran = runGene(["build", "--package-root", root, "cli"])
    check ran.exitCode != 0
    check "GeneApi/runtime identity is incompatible" in ran.output
    writeBuildFixture(root / "package.gene",
      manifest(target, "sha256:" & repeat('0', 64), "c_abi", 1))
    ran = runGene(["build", "--package-root", root, "cli"])
    check ran.exitCode != 0
    check "native binary digest mismatch" in ran.output
    writeBuildFixture(root / "package.gene",
      "{^format 1 ^name \"acme/native\" ^version \"1.0.0\" " &
      "^applications [(application \"cli\" ^entry \"src/main.gene\" " &
      "^uses [\"demo\"])] " &
      "^files {^include [\"package.gene\" \"src/**\" \"native/**\"]} " &
      "^system_dependencies {^missing (system_library " &
      "^name \"gene-native-test-library-that-does-not-exist\" " &
      "^version \">=1.0\" ^providers [pkg_config] ^linkage dynamic)} " &
      "^build [(native_binary \"demo\" ^variants [" &
      "{^target \"" & target & "\" ^file \"native/demo.bin\" " &
      "^digest \"" & goodDigest & "\" ^abi_kind c_abi " &
      "^abi_version 1 ^system [\"missing\"]}])]}" )
    ran = runGene(["build", "--package-root", root, "cli"])
    check ran.exitCode != 0
    check "SYSTEM_DEPENDENCY_" in ran.output

  test "c_library compiles a verified native sidecar":
    let root = buildCliRoot()
    let target = hostCPU & "-" & hostOS
    writeBuildFixture(root / "package.gene",
      "{^format 1 ^name \"acme/source_native\" ^version \"1.0.0\" " &
      "^applications [(application \"cli\" ^entry \"src/main.gene\" " &
      "^uses [\"demo\"])] " &
      "^files {^include [\"package.gene\" \"src/**\" \"native/**\"]} " &
      "^build [(c_library \"demo\" ^sources [\"native/demo.c\"] " &
      "^cflags [\"-DDELTA=1\"] ^linkage shared " &
      "^targets [\"" & target & "\"])]}")
    writeBuildFixture(root / "native/demo.c", """
#include <stdint.h>
#ifndef DELTA
#error DELTA must be set by the recipe
#endif
int64_t native_answer(int64_t value) { return value + DELTA; }
""")
    writeBuildFixture(root / "src/main.gene", """
(fn main [args]
  (let lease ($pkg/native_binary this_pkg "demo"))
  (let lib ($ffi/open (lease .path)))
  (let answer ($ffi/bind lib "native_answer" [C/Int64] C/Int64))
  (let value (answer 41))
  ($ffi/Library/close lib)
  (lease .close)
  ($println [value (/materialized_resource_leases ($runtime/gc_stats))]))
""")
    var ran = runGene(["run", "--package-root", root, "cli"])
    if ran.exitCode != 0: checkpoint ran.output
    check ran.exitCode == 0
    check ran.output.strip == "[42 0]"
    ran = runGene(["build", "--package-root", root, "cli", "--locked",
                   "--explain"])
    if ran.exitCode != 0: checkpoint ran.output
    check ran.exitCode == 0
    check "cache hit" in ran.output
    let oldInstalledArtifacts = getEnv("GENE_INSTALLED_ARTIFACTS")
    let hadInstalledArtifacts = existsEnv("GENE_INSTALLED_ARTIFACTS")
    let oldEvidence = getEnv("GENE_C_COMPILER_EVIDENCE")
    let hadEvidence = existsEnv("GENE_C_COMPILER_EVIDENCE")
    putEnv("GENE_INSTALLED_ARTIFACTS", cliDir / "missing-installed-artifacts")
    putEnv("GENE_C_COMPILER_EVIDENCE", "pinned-test-evidence")
    try:
      let rebuilt = runGene(["build", "--package-root", root, "cli",
                             "--locked", "--rebuild"])
      check rebuilt.exitCode != 0
      check "installed compiler evidence cannot authorize a native rebuild" in
        rebuilt.output
    finally:
      if hadInstalledArtifacts:
        putEnv("GENE_INSTALLED_ARTIFACTS", oldInstalledArtifacts)
      else: delEnv("GENE_INSTALLED_ARTIFACTS")
      if hadEvidence: putEnv("GENE_C_COMPILER_EVIDENCE", oldEvidence)
      else: delEnv("GENE_C_COMPILER_EVIDENCE")
    when defined(posix):
      let prefix = cliDir / "c_library_install"
      let emptyCache = cliDir / "c_library_empty_cache"
      if dirExists(prefix):
        makeMaterializedTreeWritable(prefix)
        removeDir(prefix)
      if dirExists(emptyCache):
        makeMaterializedTreeWritable(emptyCache)
        removeDir(emptyCache)
      ran = runGene(["install", "cli", "--prefix", prefix,
                     "--package-root", root])
      if ran.exitCode != 0: checkpoint ran.output
      check ran.exitCode == 0
      let hidden = root & ".hidden"
      if dirExists(hidden): removeDir(hidden)
      moveDir(root, hidden)
      let hadStore = existsEnv("GENE_ARTIFACT_STORE")
      let oldStore = getEnv("GENE_ARTIFACT_STORE")
      let hadCompiler = existsEnv("GENE_C_COMPILER")
      let oldCompiler = getEnv("GENE_C_COMPILER")
      putEnv("GENE_ARTIFACT_STORE", emptyCache)
      putEnv("GENE_C_COMPILER", cliDir / "missing-cc")
      try:
        let launched = startProcess(prefix / "bin" / "cli", getTempDir(),
                                    options = {poStdErrToStdOut})
        let output = launched.outputStream.readAll()
        check launched.waitForExit() == 0
        launched.close()
        check output.strip == "[42 0]"
        let generation = canonicalPath(prefix / "apps" /
          "acme_source_native-cli" / "current")
        for path in walkDirRec(generation / "sources"):
          check "/.gene/build/" notin path
        var installedIndex = ""
        for path in walkDirRec(generation / "artifacts" / "derivations"):
          if path.endsWith("index.gene"):
            installedIndex = path
            break
        check installedIndex.len > 0
        if installedIndex.len > 0:
          let saved = readFile(installedIndex)
          removeFile(installedIndex)
          putEnv("GENE_ARTIFACT_STORE", cliArtifactStore)
          let rejectedIndex = startProcess(prefix / "bin" / "cli", getTempDir(),
                                           options = {poStdErrToStdOut})
          let missingOutput = rejectedIndex.outputStream.readAll()
          check rejectedIndex.waitForExit() != 0
          rejectedIndex.close()
          check "required installed artifact is missing" in missingOutput
          writeFile(installedIndex, saved)
          putEnv("GENE_ARTIFACT_STORE", emptyCache)
        var installedSidecar = ""
        for path in walkDirRec(generation / "artifacts" / "objects"):
          if path.endsWith(".bin") and "/native/" in path:
            installedSidecar = path
            break
        check installedSidecar.len > 0
        if installedSidecar.len > 0:
          setFilePermissions(installedSidecar, {fpUserRead, fpUserWrite})
          writeFile(installedSidecar, "corrupt-installed")
          let rejected = startProcess(prefix / "bin" / "cli", getTempDir(),
                                      options = {poStdErrToStdOut})
          let errorOutput = rejected.outputStream.readAll()
          check rejected.waitForExit() != 0
          rejected.close()
          check "built native artifact failed content verification" in
            errorOutput
      finally:
        if hadStore: putEnv("GENE_ARTIFACT_STORE", oldStore)
        else: delEnv("GENE_ARTIFACT_STORE")
        if hadCompiler: putEnv("GENE_C_COMPILER", oldCompiler)
        else: delEnv("GENE_C_COMPILER")
        moveDir(hidden, root)
    var sidecar = ""
    let currentSourceDigest = sourceTreeDigest(loadPackageAt(root, poEntry))
    for path in walkDirRec(cliArtifactStore / "objects"):
      if not path.endsWith("metadata.gene"): continue
      let metadata = readFile(path)
      if "^package_name \"acme/source_native\"" notin metadata or
          "^profile dev" notin metadata or
          "^source_digest \"" & currentSourceDigest & "\"" notin metadata:
        continue
      for candidate in walkDirRec(parentDir(path) / "native"):
        if candidate.endsWith(".bin"):
          sidecar = candidate
          break
      if sidecar.len > 0: break
    check sidecar.len > 0
    if sidecar.len > 0:
      setFilePermissions(sidecar, {fpUserRead, fpUserWrite})
      writeFile(sidecar, "corrupt")
      ran = runGene(["build", "--package-root", root, "cli", "--locked"])
      check ran.exitCode != 0
      check "built native artifact failed content verification" in ran.output
    let staticManifest = readFile(root / "package.gene").replace(
      "^linkage shared", "^linkage static")
    writeBuildFixture(root / "package.gene", staticManifest)
    ran = runGene(["build", "--package-root", root, "cli"])
    if ran.exitCode != 0: checkpoint ran.output
    check ran.exitCode == 0
    let missingSystem = staticManifest.replace(
      "^linkage static", "^linkage shared ^system [\"missing\"]").replace(
      "^build [", "^system_dependencies {^missing (system_library " &
      "^name \"gene-c-library-that-does-not-exist\" ^version \">=1.0\" " &
      "^providers [pkg_config] ^linkage dynamic)} ^build [")
    writeBuildFixture(root / "package.gene", missingSystem)
    ran = runGene(["build", "--package-root", root, "cli"])
    check ran.exitCode != 0
    check "SYSTEM_DEPENDENCY_" in ran.output

  test "undeclared and excluded resources are rejected":
    let root = buildCliRoot()
    writeBuildFixture(root / "package.gene", """
{^format 1 ^name "acme/report" ^version "1.0.0"
 ^applications [(application "cli" ^entry "src/main.gene")]
 ^files {^include ["package.gene" "src/**" "data/**"]}
 ^build [(resources "assets" ^files ["data/schema.json"])]}
""")
    writeBuildFixture(root / "src/main.gene",
      "(fn main [args] ($pkg/read_text this_pkg \"data/schema.json\"))")
    writeBuildFixture(root / "data/schema.json", "{}")
    var ran = runGene(["run", "--package-root", root, "cli"])
    check ran.exitCode != 0
    check "PackageResourceError" in ran.output
    check "not selected" in ran.output
    writeBuildFixture(root / "package.gene", """
{^format 1 ^name "acme/report" ^version "1.0.0"
 ^applications [(application "cli" ^entry "src/main.gene" ^uses ["assets"])]
 ^files {^include ["package.gene" "src/**"]}
 ^build [(resources "assets" ^files ["data/schema.json"])]}
""")
    ran = runGene(["build", "--package-root", root, "cli"])
    check ran.exitCode != 0
    check "resource is excluded" in ran.output

  when defined(posix):
    test "install selects a complete offline generation and keeps the prior one":
      let root = buildCliRoot()
      let prefix = cliDir / "install prefix's"
      if dirExists(prefix): removeDir(prefix)
      writeBuildFixture(root / "package.gene", """
{^format 1 ^name "acme/report" ^version "1.0.0"
 ^applications [(application "cli" ^entry "src/main.gene" ^uses ["assets"])]
 ^files {^include ["package.gene" "src/**" "data/**"]}
 ^build [(resources "assets" ^files ["data/message.txt"])]}
""")
      writeBuildFixture(root / "src/main.gene",
        "(fn main [args] ($println ($pkg/read_text this_pkg \"data/message.txt\")))")
      writeBuildFixture(root / "data/message.txt", "first")
      var ran = runGene(["build", "--package-root", root, "cli"])
      if ran.exitCode != 0: checkpoint ran.output
      check ran.exitCode == 0
      ran = runGene(["install", "cli", "--prefix", prefix,
                     "--package-root", root])
      if ran.exitCode != 0: checkpoint ran.output
      check ran.exitCode == 0
      let launcher = prefix / "bin" / "cli"
      let firstRun = startProcess(launcher, getTempDir(),
                                  options = {poStdErrToStdOut})
      let firstOutput = firstRun.outputStream.readAll()
      check firstRun.waitForExit() == 0
      firstRun.close()
      check firstOutput.strip == "first"
      let current = prefix / "apps" / "acme_report-cli" / "current"
      let oldTarget = expandSymlink(current)
      writeBuildFixture(root / "data/message.txt", "second")
      ran = runGene(["pkg", "resolve", "--package-root", root])
      if ran.exitCode != 0: checkpoint ran.output
      check ran.exitCode == 0
      ran = runGene(["install", "cli", "--prefix", prefix,
                     "--package-root", root])
      if ran.exitCode != 0: checkpoint ran.output
      check ran.exitCode == 0
      check expandSymlink(current) != oldTarget
      check dirExists(prefix / "apps" / "acme_report-cli" / oldTarget)
      let hidden = root & ".hidden"
      if dirExists(hidden): removeDir(hidden)
      moveDir(root, hidden)
      try:
        let launched = startProcess(launcher, getTempDir(),
                                    options = {poStdErrToStdOut})
        let output = launched.outputStream.readAll()
        let status = launched.waitForExit()
        launched.close()
        if status != 0: checkpoint output
        check status == 0
        check output.strip == "second"
      finally:
        moveDir(hidden, root)

    test "uninstall retains a generation while its launcher is running":
      let root = buildCliRoot()
      let prefix = cliDir / "install_lease_prefix"
      if dirExists(prefix): removeDir(prefix)
      writeBuildFixture(root / "package.gene", """
{^format 1 ^name "acme/lease" ^version "1.0.0"
 ^applications [(application "cli" ^entry "src/main.gene")]}
""")
      writeBuildFixture(root / "src/main.gene",
        "(fn main [args] ($os/exec \"/bin/sleep\" \"2\" " &
        "^timeout_ms 5000) ($println \"done\"))")
      var ran = runGene(["pkg", "resolve", "--package-root", root])
      if ran.exitCode != 0: checkpoint ran.output
      check ran.exitCode == 0
      ran = runGene(["install", "cli", "--prefix", prefix,
                     "--package-root", root])
      if ran.exitCode != 0: checkpoint ran.output
      check ran.exitCode == 0
      let launcher = prefix / "bin" / "cli"
      let appBase = prefix / "apps" / "acme_lease-cli"
      let generation = appBase / expandSymlink(appBase / "current")
      let child = startProcess(launcher, getTempDir(),
                               options = {poStdErrToStdOut})
      defer: child.close()
      var observed = false
      for _ in 0 ..< 100:
        for _, _ in walkDir(generation / "leases"):
          observed = true
        if observed: break
        sleep(10)
      check observed
      ran = runGene(["uninstall", "acme/lease:cli", "--prefix", prefix])
      if ran.exitCode != 0: checkpoint ran.output
      check ran.exitCode == 0
      check "1 still in use" in ran.output
      check dirExists(generation)
      check not fileExists(launcher)
      check child.outputStream.readAll().strip() == "done"
      check child.waitForExit() == 0
      ran = runGene(["uninstall", "acme/lease:cli", "--prefix", prefix])
      if ran.exitCode != 0: checkpoint ran.output
      check ran.exitCode == 0
      check "0 still in use" in ran.output
      check not dirExists(generation)

  test "build all includes independent co-lived workspace products":
    let root = buildCliRoot()
    writeBuildFixture(root / "package.gene", """
{^format 1 ^name "acme/app" ^version "1.0.0"
 ^workspace {^members ["packages/*"]}
 ^applications [(application "app" ^entry "src/main.gene")]}
""")
    writeBuildFixture(root / "src/main.gene", "(fn main [] 0)")
    writeBuildFixture(root / "packages/tool/package.gene", """
{^format 1 ^name "acme/tool" ^version "1.0.0"
 ^library {^entry "src/index.gene"}
 ^applications [(application "tool" ^entry "src/main.gene")]}
""")
    writeBuildFixture(root / "packages/tool/src/index.gene", "(var answer 42)")
    writeBuildFixture(root / "packages/tool/src/main.gene", "(fn main [] 0)")

    let ran = runGene(["build", "--package-root", root, "--all"])
    if ran.exitCode != 0: checkpoint ran.output
    check ran.exitCode == 0
    check "Built acme/app:app -> " in ran.output
    check "Built acme/tool:library -> " in ran.output
    check "Built acme/tool:tool -> " in ran.output

  test "run builds a named project application before executing it":
    let root = buildCliRoot()
    writeBuildFixture(root / "package.gene", """
{^format 1 ^name "acme/app" ^version "1.0.0"
 ^applications [(application "cli" ^entry "src/main.gene")]}
""")
    writeBuildFixture(root / "src/main.gene",
      "(fn main [args] ($println args/0))")
    let ran = runGene(["run", "--package-root", root, "cli", "hello"])
    if ran.exitCode != 0: checkpoint ran.output
    check ran.exitCode == 0
    check ran.output.strip == "hello"
    check dirExists(root / ".gene/build")
    let cached = runGene(["run", "--package-root", root, "cli", "again"])
    if cached.exitCode != 0: checkpoint cached.output
    check cached.exitCode == 0
    check cached.output.strip == "again"

  test "test discovers, builds, and runs isolated Gene test entries":
    let root = buildCliRoot()
    writeBuildFixture(root / "package.gene", """
{^format 1 ^name "acme/app" ^version "1.0.0"
 ^library {^entry "src/index.gene"}
 ^tests {^root "tests"}}
""")
    writeBuildFixture(root / "src/index.gene", "(var answer 42)")
    writeBuildFixture(root / "tests/one.gene", "(fn main [] nil)")
    writeBuildFixture(root / "tests/two.gene", "(fn main [] nil)")
    let ran = runBuildGeneIn(root, ["test", "--package", "one"])
    if ran.exitCode != 0: checkpoint ran.output
    check ran.exitCode == 0
    check "[OK] tests/one.gene" in ran.output
    check "tests/two.gene" notin ran.output

suite "cli — gene pkg (archive/docs/workflows.md)":
  proc pkgCliDir(): string =
    result = cliDir / "pkg"
    removeDir(result)
    createDir(result)

  proc writePkgFile(path, source: string) =
    createDir(parentDir(path))
    writeFile(path, source)

  proc runGeneIn(dir: string,
                 args: openArray[string]): tuple[output: string,
                                                 exitCode: int] =
    buildGeneCli()
    let saved = getCurrentDir()
    setCurrentDir(dir)
    try:
      result = runGene(args)
    finally:
      setCurrentDir(saved)

  test "pkg init writes a format-1 package and lock":
    let root = pkgCliDir() / "mixed_app"
    createDir(root)
    let initialized = runGeneIn(root, ["pkg", "init", "--mixed"])
    check initialized.exitCode == 0
    check fileExists(root / "package.gene")
    check fileExists(root / "package.gene.lock")
    check "^format 1" in readFile(root / "package.gene")
    check dirExists(root / "packages")
    check fileExists(root / "src/index.gene")
    check fileExists(root / "src/main.gene")

  test "pkg init registers a co-lived package in the enclosing workspace":
    let root = pkgCliDir() / "workspace_init"
    writePkgFile(root / "package.gene", """
{^format 1 ^name "acme/app" ^version "1.0.0"
 ^applications [(application "app" ^entry "src/main.gene")]}
""")
    writePkgFile(root / "src/main.gene", "(fn main [] 0)")
    let initialized = runGeneIn(root,
      ["pkg", "init", "packages/pkg1", "--lib"])
    if initialized.exitCode != 0: checkpoint initialized.output
    check initialized.exitCode == 0
    check fileExists(root / "packages/pkg1/package.gene")
    check "packages/pkg1" in readFile(root / "package.gene")
    check fileExists(root / "package.gene.lock")
    let members = runGeneIn(root / "packages/pkg1", ["pkg", "members"])
    check members.exitCode == 0
    check "local/pkg1 " & canonicalPath(root / "packages/pkg1") in
      members.output

  test "resolve, sync, tree, why, and members share one workspace graph":
    let root = pkgCliDir()
    writePkgFile(root / "app/package.gene", """
{^format 1
 ^name "acme/app"
 ^version "1.0.0"
 ^workspace {^members ["packages/*"]}
 ^applications [(application "app" ^entry "src/main.gene")]
 ^dependencies {
   ^tool (dep "acme/tool" "1.0.0" ^^workspace)}}
""")
    writePkgFile(root / "app/src/main.gene", "(fn main [] 0)")
    writePkgFile(root / "app/packages/tool/package.gene", """
{^format 1
 ^name "acme/tool"
 ^version "1.0.0"
 ^library {^entry "src/index.gene"}}
""")
    writePkgFile(root / "app/packages/tool/src/index.gene", "(var answer 42)")

    let resolved = runGeneIn(root / "app", ["pkg", "resolve"])
    check resolved.exitCode == 0
    check "Resolved 2 package instance(s)" in resolved.output
    check fileExists(root / "app/package.gene.lock")

    let synced = runGeneIn(root / "app", ["pkg", "sync", "--locked", "--offline"])
    check synced.exitCode == 0
    check "Synchronized 2 package instance(s)" in synced.output

    let tree = runGeneIn(root / "app", ["pkg", "tree"])
    check tree.exitCode == 0
    check "acme/app 1.0.0" in tree.output
    check "tool -> workspace:acme/tool@1.0.0#" in tree.output

    let why = runGeneIn(root / "app", ["pkg", "why", "acme/tool"])
    check why.exitCode == 0
    check "acme/app --tool--> acme/tool" in why.output

    let members = runGeneIn(root / "app/packages/tool", ["pkg", "members"])
    check members.exitCode == 0
    check "acme/app " & canonicalPath(root / "app") in members.output
    check "acme/tool " & canonicalPath(root / "app/packages/tool") in
      members.output

  test "pkg add and remove mutate aliases transactionally":
    let root = pkgCliDir()
    writePkgFile(root / "app/package.gene", """
{^format 1
 ^name "acme/app"
 ^version "1.0.0"
 ^workspace {^members ["packages/*"]}
 ^applications [(application "app" ^entry "src/main.gene")]}
""")
    writePkgFile(root / "app/src/main.gene", "(fn main [] 0)")
    writePkgFile(root / "app/packages/tool/package.gene", """
{^format 1
 ^name "acme/tool"
 ^version "1.0.0"
 ^library {^entry "src/index.gene"}}
""")
    writePkgFile(root / "app/packages/tool/src/index.gene", "(var answer 42)")

    let added = runGeneIn(root / "app",
      ["pkg", "add", "tool=acme/tool@1.0.0", "--workspace"])
    check added.exitCode == 0
    let manifest = readFile(root / "app/package.gene")
    check "^tool" in manifest
    check "(dep" in manifest
    check "^^workspace" in manifest
    check "\"acme/tool\"" in manifest
    check fileExists(root / "app/package.gene.lock")

    let removed = runGeneIn(root / "app", ["pkg", "remove", "tool"])
    check removed.exitCode == 0
    check not readFile(root / "app/package.gene").contains("^tool")

  test "prototype pkg commands and manifests are rejected":
    let root = pkgCliDir()
    writePkgFile(root / "package.gene",
      "{^name \"acme/app\" ^version \"1.0.0\"}")
    let oldManifest = runGeneIn(root, ["pkg", "resolve"])
    check oldManifest.exitCode == 1
    check "manifest requires ^format 1" in oldManifest.output
    let oldCommand = runGeneIn(root, ["pkg", "install", root])
    check oldCommand.exitCode == 1
    check "unknown pkg subcommand: install" in oldCommand.output

  test "run discovers a format-1 package from the entry file":
    let root = pkgCliDir()
    writePkgFile(root / "app/package.gene", """
{^format 1
 ^name "acme/app"
 ^version "1.0.0"
 ^applications [(application "app" ^entry "src/main.gene")]}
""")
    writePkgFile(root / "app/src/main.gene",
      "(fn main [] ($println this_pkg/name))")
    createDir(root / "elsewhere")
    let ran = runGeneIn(root / "elsewhere",
      ["run", root / "app/src/main.gene"])
    check ran.exitCode == 0
    check ran.output.strip == "acme/app"

  test "doc build of a package inside the checkout stays in that package":
    let repo = normalizedPath(parentDir(currentSourcePath()) / "..")
    let pkg = repo / "build" / "cli-doc-package"
    if dirExists(pkg): removeDir(pkg)
    createDir(pkg / "src")
    createDir(pkg / "docs" / "book")
    writeFile(pkg / "package.gene", """
{^format 1
 ^name "test/docl"
 ^description "A package documented in the checkout"
 ^version "0.0.0"
 ^library {^entry "src/main.gene"}}
""")
    writeFile(pkg / "src" / "main.gene",
      "(mod main @doc \"A tiny package.\")\n(fn answer [] : Int @doc \"Returns 42.\" 42)\n")
    writeFile(pkg / "docs" / "index.gene", """
{^format 1 ^title "test/docl" ^book ["overview"]
 ^reference [{^title "Reference" ^namespaces ["main"]}]}
""")
    writeFile(pkg / "docs" / "book" / "overview.md",
      "# Overview\n\nA tiny package used to prove that a package build stays in the package.\n")
    let rootIndexPath = repo / "build" / "docs" / "llms.txt"
    let rootBefore = if fileExists(rootIndexPath): readFile(rootIndexPath) else: ""
    let built = runGene(@["doc", "build", "build/cli-doc-package"],
                        workingDir = repo)
    check built.exitCode == 0
    check fileExists(pkg / "build" / "docs" / "llms.txt")
    # The second build walks a `build/docs` left by the first.
    let rebuilt = runGene(@["doc", "build", "build/cli-doc-package"],
                          workingDir = repo)
    check rebuilt.exitCode == 0
    if rootBefore.len > 0:
      check readFile(rootIndexPath) == rootBefore
    var junk = 0
    let md = pkg / "build" / "docs" / "md"
    for path in walkDirRec(md):
      if relativePath(path, md).contains("build/docs"): inc junk
    check junk == 0
    # `--package-root` is not an option of `gene doc build`: the directory
    # names the package.
    let rooted = runGene(@["doc", "build", "--package-root", pkg],
                         workingDir = repo)
    check rooted.exitCode != 0
    check "unknown option: --package-root" in rooted.output
    removeDir(pkg)

suite "cli — gene pipe":
  test "file transforms use the module's final callable and resolve sibling imports":
    discard writeCliProgram("pipe_file_helper.gene", "(fn transform [s] ($str/upper s))")
    let transform = writeCliProgram("pipe_file_transform.gene", """
      (import transform ^from "./pipe_file_helper")
      (fn main [] (fail "unexpected entry call"))
      (var n 0)
      (fn [s] (set n (+ n 1)) [n (transform s)])
    """)
    check runGeneInput(["pipe", "--file", transform], "Ada\nLin") ==
      ("[1 \"ADA\"]\n[2 \"LIN\"]\n", 0)
    let pipeline = writeCliProgram("pipe_file_pipeline.gene", """
      (let limit 1)
      (=> $str/upper -> $take limit -> $into [])
    """)
    check runGeneInput(["pipe", "--file=" & pipeline], "Ada\nLin") ==
      ("[\"ADA\"]\n", 0)
    check runGeneInput(["pipe", "--file", transform, "$str/trim"], "").exitCode == 2
    check runGeneInput(["pipe", "--file"], "").exitCode == 2

  test "line records, per-record calls and once-only closure setup":
    check runGeneInput(["pipe"], "") == ("", 0)
    check runGeneInput(["pipe"], "\nAda\r\nLin") == ("\nAda\nLin\n", 0)
    check runGeneInput(["pipe", "--skip-blank", "$str/trim"],
      "\r\n   \n Ada \r\nLin") == ("Ada\nLin\n", 0)
    let expression = "(do (var n 0) (fn [line] (set n (+ n 1)) [n line]))"
    check runGeneInput(["pipe", expression], "a\nb\n") == ("[1 \"a\"]\n[2 \"b\"]\n", 0)

  test "literal pipelines receive the stream and flags override the mode":
    check runGeneInput(["pipe", "(=> $str/trim => $str/upper -> $take 2)"],
      " ada \n lin \n sam ") == ("ADA\nLIN\n", 0)
    check runGeneInput(["pipe", "(-> $into [])"], "") == ("[]\n", 0)
    check runGeneInput(["pipe", "--each", "(-> $str/upper)"], "ada") == ("ADA\n", 0)
    check runGeneInput(["pipe", "--stream", "(fn [rows] ($into rows []))"],
      "a\nb\n") == ("[\"a\" \"b\"]\n", 0)

  test "skip-first and skip N drop the input prefix before the transform":
    check runGeneInput(["pipe", "--skip-first", "$str/upper"],
      "header\r\nada\nlin") == ("ADA\nLIN\n", 0)
    check runGeneInput(["pipe", "--skip", "2", "--skip-blank", "(-> $into [])"],
      "\nheader\n \nAda\nLin\n") == ("[\"Ada\" \"Lin\"]\n", 0)
    check runGeneInput(["pipe", "--skip=0"], "Ada") == ("Ada\n", 0)
    check runGeneInput(["pipe", "--skip", "4"], "Ada\nLin") == ("", 0)
    check runGeneInput(["pipe", "--gene", "--skip-first"],
      "# leading comment\n{^header [1\n 2]} nil 3") == ("nil\n3\n", 0)
    for args in [@["--skip"], @["--skip", "-1"], @["--skip=word"],
                 @["--skip", "9999999999999999999999999"]]:
      let invalid = runGeneInput(@["pipe"] & args, "")
      check invalid.exitCode == 2
      check "--skip expects a non-negative integer" in invalid.output

  test "Gene records are inert and retain their boundaries":
    let input = "{^name \"Ada\"\n ^score 4} {^name \"Lin\" ^score 7}\n(+ 1 2)"
    check runGeneInput(["pipe", "--gene"], input) ==
      ("{^name \"Ada\" ^score 4}\n{^name \"Lin\" ^score 7}\n(+ 1 2)\n", 0)
    check runGeneInput(["pipe", "--gene", "--out", "text", "/name"],
      "{^name \"Ada\"}\n{^name \"Lin\"}") == ("Ada\nLin\n", 0)
    check runGeneInput(["pipe", "--out", "gene"], "42\n\n") == ("\"42\"\n\"\"\n", 0)
    check runGeneInput(["pipe", "--gene", "--skip-blank"], "\"\"\"a\n\nb\"\"\"") ==
      ("\"a\\n\\nb\"\n", 0)

  test "nil suppression applies only to output records":
    check runGeneInput(["pipe", "--gene", "--skip-nil-out"],
      "nil false 0 \"\" [] [nil]") == ("false\n0\n\"\"\n[]\n[nil]\n", 0)
    check runGeneInput(["pipe", "--gene", "--skip-nil-out", "(-> $take 1)"],
      "nil 1") == ("", 0)
    check runGeneInput(["pipe", "--gene", "--skip-nil-out", "(-> $into [])"],
      "nil 1") == ("[nil 1]\n", 0)
    check runGeneInput(["pipe", "--no-emit", "(=> $println)"], "x\ny") ==
      ("x\ny\n", 0)
    let nested = runGeneInput(["pipe", "--gene", "(fn [x] [($to_stream [x])])"], "1")
    check nested.exitCode == 1
    check "no readable Gene spelling" in nested.output
    let metadata = runGeneInput(["pipe", "--gene",
      "(fn [x] `(record @source %($to_stream [x]) %x))"], "1")
    check metadata.exitCode == 1
    check "no readable Gene spelling" in metadata.output

  test "errors preserve prefix output and reject invalid transforms before input":
    check runGeneInput(["pipe", "--each", "--stream"], "").exitCode == 2
    check runGeneInput(["pipe", "(fn [a b] b)"], "").exitCode == 2
    check runGeneInput(["pipe", "(fn [a ^required] a)"], "").exitCode == 2
    check runGeneInput(["pipe", "4"], "").exitCode == 2
    check runGeneInput(["pipe", "$str/trim $str/upper"], "").exitCode == 2
    let incomplete = runGeneInput(["pipe", "--gene"], "1 [")
    check incomplete.exitCode == 1
    check incomplete.output.startsWith("1\n")
    check "unclosed '['" in incomplete.output
    check "input record 2" in incomplete.output
    let callback = runGeneInput(["pipe", """(fn [x] (if (== x "stop")
      (do ($println "called") (fail "failure")) else x))"""], "first\nstop\nafter\n")
    check callback.exitCode == 1
    check callback.output.count("called\n") == 1
    check callback.output.startsWith("first\ncalled\n")
    check "input record 2" in callback.output

  when defined(posix):
    test "take exits with stdin still open and an incomplete suffix":
      buildGeneCli()
      let child = startProcess(geneExe,
        args = ["pipe", "--gene", "(-> $take 1)"],
        options = {poStdErrToStdOut})
      defer:
        if child.running(): child.terminate()
        child.close()
      child.inputStream.write("1 [")
      child.inputStream.flush()
      check child.waitForExit(2000) == 0
      if not child.running():
        check child.outputStream.readAll() == "1\n"
