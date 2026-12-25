## Executable Gene language surface spec.
##
## This file intentionally checks the language surface (first written down in
## archive/docs/spec/) and examples/style_guide.gene at a higher level than
## unit tests. Run after changes:
##   nimble spec

import gene/[compiler, digest, gir, gir_codec, package, printer,
             reader, types, vm, web]
# Side-effect import: puts the {.exportc, dynlib.} AOT boundary helpers into
# this test binary's dynamic symbol table so a dlopened AOT library resolves
# them, exactly as the gene executable does.
import gene/aot_runtime
import std/[algorithm, monotimes, os, osproc, sequtils, sets, strutils, tables, tempfiles,
            times, unittest]
when defined(posix):
  import std/posix

## Observation points for the release-isolation spec below. Exported into this
## binary's dynamic symbol table the same way the AOT helpers are, so a dlopened
## test library can record which of its destructors actually ran.
var geneSpecLastFreeSlot: int64 = 0

proc geneSpecNoteFree(which: int64)
                     {.exportc: "gene_spec_note_free", cdecl, dynlib.} =
  geneSpecLastFreeSlot = which

proc geneSpecLastFree(): int64
                     {.exportc: "gene_spec_last_free", cdecl, dynlib.} =
  geneSpecLastFreeSlot

proc sharedNativeIdentity(scope: Scope, typeName, msg, rootName: string): bool =
  ## A native bound both into the lexical root and into a type's message table
  ## must be one object. `T/m` used to make that observable from Gene; decision
  ## 4 withdrew it, so the invariant is checked directly against the table.
  let typ = run(compileSource(typeName), scope)
  let rootFn = run(compileSource(rootName), scope)
  typeDirectMessage(typ, msg).bits == rootFn.bits

template check_shared_native(typeName, msg, rootName: string) =
  check sharedNativeIdentity(newGlobalScope(), typeName, msg, rootName)

template check_read(src: string, expected: string) =
  check read(src).print() == expected

template check_eval(src: string, expected: string) =
  check run(compileSource(src), newGlobalScope()).print() == expected

template check_eval_at(src: string, expected: string, root: string) =
  block:
    # `newApplication`'s argument anchors *module resolution*; relative file
    # paths deliberately follow the launch directory instead, so that
    # `gene run path/to/app.gene` cannot reinterpret "tmp/x" beneath the entry
    # file (vm.nim, newApplicationState). A spec that operates under `root`
    # therefore uses absolute paths beneath it.
    let app = newApplication(root)
    check run(compileSource(src), newGlobalScope(app)).print() == expected

template check_eval_error(src: string, fragment: string) =
  var raised = false
  try:
    discard run(compileSource(src), newGlobalScope())
  except CatchableError as e:
    raised = true
    check fragment in e.msg
  check raised

template check_compile_error(src: string, fragment: string) =
  ## Asserts that compiling `src` raises with `fragment` in the message.
  var raised = false
  try:
    discard compileSource(src)
  except CatchableError as e:
    raised = true
    check fragment in e.msg
  check raised

template check_emit_c_error(src: string, fragment: string) =
  ## Asserts that C emission raises with `fragment`. Analysis and emission
  ## re-derive lowerability from different data, so a gap can survive
  ## compilation and only appear when the backend runs; it must fail loudly
  ## rather than emit a placeholder.
  var raised = false
  try:
    discard compileSource(src).emitExperimentalC()
  except CatchableError as e:
    raised = true
    check fragment in e.msg
  check raised

template check_runtime_error(src: string, fragment: string) =
  ## Asserts that *running* `src` raises with `fragment` in the message. Some
  ## rules cannot be checked at compile time — the compiler does not track
  ## which names are types, so `(T/m x)` is only recognizable once `T` resolves.
  var raised = false
  try:
    discard run(compileSource(src), newGlobalScope())
  except CatchableError as e:
    raised = true
    check fragment in e.msg
  check raised

proc geneString(s: string): string =
  "\"" & s.replace("\\", "\\\\").replace("\"", "\\\"") & "\""

proc checkCCompiles(source, label: string) =
  ## Syntax-checks with GENE_AOT_DYNAMIC_ENTRIES defined so the guarded dynamic
  ## entry wrappers stay covered. -fsyntax-only never links, so the helpers
  ## those wrappers call need no definitions here.
  let path = getTempDir() / ("gene_" & label & "_generated.c")
  writeFile(path, source)
  defer:
    removeFile(path)
  let checked = execCmdEx(
    quoteShell(getEnv("CC", "cc")) &
      " -std=c11 -DGENE_AOT_DYNAMIC_ENTRIES=1 -fsyntax-only " &
      quoteShell(path))
  checkpoint checked.output
  doAssert checked.exitCode == 0, checked.output

proc checkNativeSignature(source, name: string, params: seq[string], resultType: string) =
  let prefix = "GeneNativeStatus gene_native_" & name & "("
  var found = false
  for line in source.splitLines():
    if not line.startsWith(prefix): continue
    found = true
    let declarations = line[prefix.len ..< line.rfind(')')].split(", ")
    check declarations.len == params.len + 2
    check declarations[0].startsWith("GeneNativeError *")
    check declarations[^1].startsWith(resultType & " *")
    for i, typ in params: check declarations[i + 1].startsWith(typ & " ")
  checkpoint name
  check found

proc nativeFunction(source, name: string): string =
  let start = source.find("GeneNativeStatus gene_native_" & name & "(")
  doAssert start >= 0, name
  let stop = source.find("\n}\n", start)
  doAssert stop >= 0, name
  source[start .. stop + 2]

proc checkedValueHarness(source: string): string =
  ## Value-oriented fixtures exercise the new checked ABI through test-only
  ## wrappers that assert success and clear diagnostics. Failure/status tests
  ## call the checked functions directly. No compatibility shim is emitted by
  ## the production compiler.
  const marker = "/* Gene generated module end. */"
  let at = source.find(marker)
  if at < 0: return source
  var wrappers = "\n#include <stdio.h>\n#include <stdlib.h>\n"
  var aliases = ""
  for line in source[0 ..< at].splitLines():
    if not line.startsWith("GeneNativeStatus gene_native_"): continue
    let opening = line.find('(')
    let closing = line.rfind(')')
    let name = line["GeneNativeStatus ".len ..< opening]
    let params = line[opening + 1 ..< closing].split(", ")
    let output = params[^1]
    let valueType = output[0 ..< output.rfind(' ')]
    var declarations, arguments: seq[string]
    for i in 1 ..< params.high:
      declarations.add params[i]
      arguments.add params[i].splitWhitespace()[^1]
    let wrapper = "gene_test_value_" & name
    wrappers.add "static " & valueType & " " & wrapper & "(" &
      (if declarations.len == 0: "void" else: declarations.join(", ")) & ") {\n" &
      "  GeneNativeError error = {0};\n  " & valueType & " value = 0;\n" &
      "  GeneNativeStatus status = " & name & "(" &
      (@["&error"] & arguments & @["&value"]).join(", ") & ");\n" &
      "  if (status != GENE_NATIVE_OK) { fprintf(stderr, \"native status %d: %s\\n\", " &
      "(int)status, error.where ? error.where : \"\"); gene_aot_error_clear(&error); exit(97); }\n" &
      "  gene_aot_error_clear(&error); return value;\n}\n"
    aliases.add "#define " & name & " " & wrapper & "\n"
  let split = at + marker.len
  source[0 ..< split] & wrappers & aliases & source[split .. ^1]

proc checkCRuns(source, label, expected: string,
                dynamicEntries = false, checkedValues = true) =
  ## `dynamicEntries` compiles the guarded wrappers in. Only a caller that also
  ## supplies implementations of the gene_ffi_* / gene_typed_native_* helpers
  ## can link with it; everything else must leave them out.
  let sourcePath = getTempDir() / ("gene_" & label & "_generated.c")
  let exePath = getTempDir() / ("gene_" & label & ExeExt)
  writeFile(sourcePath, if checkedValues: checkedValueHarness(source) else: source)
  defer:
    if fileExists(sourcePath):
      removeFile(sourcePath)
    if fileExists(exePath):
      removeFile(exePath)
  let built = execCmdEx(
    quoteShell(getEnv("CC", "cc")) & " -std=c11 " &
      (if getEnv("GENE_AOT_SANITIZERS") == "1":
        "-O2 -fsanitize=address,undefined -fno-sanitize-recover=all " else: "") &
      (if dynamicEntries: "-DGENE_AOT_DYNAMIC_ENTRIES=1 " else: "") &
      quoteShell(sourcePath) & " -o " & quoteShell(exePath))
  checkpoint built.output
  doAssert built.exitCode == 0, built.output
  if built.exitCode == 0:
    let ran = execCmdEx(quoteShell(exePath))
    checkpoint ran.output
    doAssert ran.exitCode == 0, ran.output
    doAssert ran.output.strip() == expected, ran.output & " != " & expected

suite "spec — reader surface from design":
  test "a comma separates list and map items and is rejected elsewhere":
    check_eval("[1, 2, 3]", "[1 2 3]")
    check_eval("[1, 2,]", "[1 2]")
    check_eval("#[1, 2]", "#[1 2]")
    check_eval("(let ys [3, 4]) [1, ys..., 5]", "[1 3 4 5]")
    check_eval("[{^a 1, ^b 2} {^a 1,} {{\"a\" : 1, \"b\" : 2,}}]",
               "[{^a 1 ^b 2} {^a 1} {{\"a\" : 1 \"b\" : 2}}]")
    # Quoted lists do not leak commas as symbols.
    check_eval("(quote [1, 2, 3])", "[1 2 3]")
    # In a parameter list, `^from:start` renames the local binding; `[^a b]`
    # and `[^a, b]` both declare named `a` followed by positional `b`.
    check_eval("(fn f [^a, b] [a b]) (f ^a 1 2)", "[1 2]")
    check_eval("(fn f2 [^a b] [a b]) (f2 ^a 1 2)", "[1 2]")
    check_eval("(fn g [^a:b] b) (g ^a 1)", "1")
    check_eval("(fn h [^from:start : Int = 10, ^width : Int = (+ start 5)] [start width]) " &
               "[(h) (h ^from 2)]", "[[10 15] [2 7]]")
    check_eval("(let [x, y] [1, 2]) [y x]", "[2 1]")
    for invalid in ["(+ 1, 2)", "(f a, b)", "#@ , f x", ",",
                    "[, 1]", "[1,, 2]", "[,]", "{, ^a 1}", "{^a 1,, ^b 2}",
                    "{{, \"a\" : 1}}", "{{\"a\" : 1,, \"b\" : 2}}"]:
      expect ReadError:
        discard readAll(invalid)
    for badParam in ["(fn f [^from: : Str] 1)",
                     "(fn f [^from:a:b] 1)",
                     "(fn f [^attrs:xs...] 1)"]:
      check_compile_error(badParam, "named")
  test "Path literals and construction have the same callable value":
    check_eval("(let datum {^a {^b [10 20]}}) " &
               "[(== /a/b/1 (Path \"a\" \"b\" 1)) " &
               " (/a/b/1 datum) ((Path \"a\" \"b\" 1) datum) " &
               " (Path \"a\" \"b\" `.size 1)]",
               "[true 20 20 (Path \"a\" \"b\" .size 1)]")
    check_eval("(let P Path) (let p (P \"a\")) " &
               "[($head p) ($body p) (p {^a 3})]",
               "[(type Path) [\"a\"] 3]")
    check_eval("(let path 2) (let select 3) (let a {^b 4}) " &
               "[a/b ((Path \"b\") a) path select]", "[4 4 2 3]")
    check_eval("(let p /a) (== p ($read_one ($to_str p)))", "true")
    check_eval("(macro key_path [] `/a) " &
               "((key_path) {^a 2})", "2")
    check_compile_error("(select name)",
                        "select was removed; use Path")
    check_eval("(fn select [x] (+ x 1)) (select 3)", "4")

  test "receiver paths construct dynamic segments before traversal":
    check_eval("(var hits ($cell 0)) " &
               "(type Box ^props {} " &
               "  (message ping [] : Box (hits .set (+ (hits .get) 1)) self)) " &
               "(let box (Box)) " &
               "(let failed (try box/.ping/%missing_path_key false " &
               "                 catch RuntimeFault true)) " &
               "[failed (hits .get)]", "[true 0]")
    check_eval("(let a {^b 4}) (let k \"b\") " &
               "[a/%k ((Path k) a)]", "[4 4]")

  test "qualified, held, and optional message Paths agree":
    check_eval("(protocol P (message ping [] : Int)) " &
               "(type X ^props {}) " &
               "(impl P for X (message ping [] : Int 4)) " &
               "(let x (X)) (let m P:ping) (let make Path) (let absent nil) " &
               "[x/.P:ping (/.P:ping x) ((Path P:ping) x) " &
               " ((make P:ping) x) x/.%m absent/?.%m]",
               "[4 4 4 4 4 nil]")

  test "Str keys serialize as data while message symbols do not":
    check_eval("(let m {}) (m .put \".c\" 9) " &
               "(let p (Path \".c\")) " &
               "[(p m) ($serde/data? p) " &
               " (== p ($serde/read_data ($serde/write_data p)))]",
               "[9 true true]")
    check_eval("(let p (Path `.c)) " &
               "[($serde/data? p) " &
               " (try ($serde/write_data p) false catch SerdeError true)]",
               "[false true]")

  test "programs contain multiple top-level forms":
    let forms = readAll("(mod app) (import gene/stream [map]) (fn main [] nil)")
    check forms.len == 3
    check forms[0].print() == "(mod app)"
    check forms[1].print() == "(import (path gene stream) [map])"
    check forms[2].print() == "(fn main [] nil)"

  test "$x selects from the gene root without occupying a bare name":
    check_read("$x", "(path gene x)")
    check_read("gene/str/join", "(path gene str join)")
    check_read("$Actor", "(path gene Actor)")
    check_read("($to_str \"a\" 1)", "((path gene to_str) \"a\" 1)")
    check_eval("($println \"x\") (gene/str/join [\"a\" \"b\"] \"-\")", "\"a-b\"")
    check_eval("[(same? $Actor Actor) (same? $Env Env) ($to_str \"a\" 1)]",
               "[true true \"a1\"]")
    check_eval("(var x 5) $\"v=${x}\"", "\"v=5\"")

  test "Path literals and context-neutral paths stay distinct":
    check_read("/user/name", "(Path \"user\" \"name\")")
    check_read("user/name", "(path user name)")
    check_read("/users/0/name", "(Path \"users\" 0 \"name\")")
    check_read("users/-1/name", "(path users -1 name)")
    check_read("(import $net/http/[Request])", "(import (path gene net http) [Request])")
    check_read("xs/.size", "xs/.size")
    check_read("(fn f [^server : Http/Server] nil)",
               "(fn f [^ server : (path Http Server)] nil)")
    check_read("(.f a)", "(.f a)")
    check_read("(x; $parse; (|| _ default))",
               "(((x) (path gene parse)) (|| _ default))")
    check_read("(x .parse; (|| _ default))",
               "((x .parse) (|| _ default))")

  test "template unquote supports interpolation and dynamic paths":
    check_read("%$\"$${self/price}\"", "(unquote ((path gene to_str) \"$\" (path self price)))")
    check_read("`(td %$\"$${self/price}\")",
               "(quasiquote (td (unquote ((path gene to_str) \"$\" (path self price)))))")
    check_read("`(div %children...)", "(quasiquote (div (unquote children...)))")

  test "datum comments are spacing, not values":
    check readAll("#_ (discarded) (kept)").len == 1
    check readAll("#_ (discarded) (kept)")[0].print() == "(kept)"
    check_read("(a #_ b c)", "(a c)")
    check_read("(a #_ b)", "(a)")

  test "strings decode Unicode escapes":
    check_read("\"\\u00E9\\u{1F600}\"", "\"é😀\"")
    check_read("\"\"\"say \"hi\" now\"\"\"", "\"say \\\"hi\\\" now\"")

  test "interpolation lowers to an ordinary gene/to_str call":
    check_read("$\"hello ${name}\"", "((path gene to_str) \"hello \" name)")
    check_read("$\"\"\"hello \"${name}\\\"\"\"\"", "((path gene to_str) \"hello \\\"\" name \"\\\"\")")
    check_read("($to_str \"hello \" name)", "((path gene to_str) \"hello \" name)")
    check_read("$\"\"", "((path gene to_str))")

  test "interpolation closes only at lexer-visible delimiters":
    check_read("$\"n: ${($str/join xs \",\")}\"", "((path gene to_str) \"n: \" ((path gene str join) xs \",\"))")
    check_read("$\"n: $($str/join xs \",\")\"", "((path gene to_str) \"n: \" ((path gene str join) xs \",\"))")
    check_read("$\"$(do \"x)\")\"", "((path gene to_str) (do \"x)\"))")
    check_read("$\"$(match #\"[)]\" value)\"", "((path gene to_str) (match #\"[)]\" value))")
    check_read("$\"${{^label \"}\"}}\"", "((path gene to_str) {^label \"}\"})")
    check_read("$\"${{{\"key\" : \"}\"}}}\"", "((path gene to_str) {{\"key\" : \"}\"}})")
    check_read("$\"outer ${$\"inner ${($str/join xs \",\")}\"}\"", "((path gene to_str) \"outer \" ((path gene to_str) \"inner \" ((path gene str join) xs \",\")))")
    check_read("$\"\"\"$(do \"x)\")\"\"\"", "((path gene to_str) (do \"x)\"))")

  test "ordered literal dispatch covers every documented prefix family":
    check_read("[#(x) #[1] #{^a 1} {{\"k\" : 2}}]",
               "[#(x) #[1] #{^a 1} {{\"k\" : 2}}]")
    check_read("[#\"a#b\"im #\"\"\"x+y\"\"\"i]",
               "[#\"a#b\"im #\"x+y\"i]")
    check_read("[#B#01000001 #B16#41 #B64#QQ==]",
               "[#B16#41 #B16#41 #B16#41]")
    check_read("[0x1f 0x20 0x4869]", "[31 32 18537]")
    check_read("[2026-07-04 09:30 2026-07-04T09:30Z]",
               "[2026-07-04 09:30 2026-07-04T09:30:00Z]")
    check_read("['a' \"s\" \"\"\"long\"\"\" $\"x ${name}\"]",
               "['a' \"s\" \"long\" ((path gene to_str) \"x \" name)]")
    let forms = readAll("#B64#QQ== # comment\n#\"x#y\"")
    check forms.len == 2
    check forms[0].kind == vkBytes
    check forms[1].kind == vkRegex

  test "an immutable node used as data is quoted before evaluation":
    check_eval("`#(user ^name \"Alice\")",
               "#(user ^name \"Alice\")")

  test "each literal family rejects a recognized malformed form":
    for source in ["#(x", "#[1", "#{^a 1", "{{\"k\" : }}",
                   "#\"\"\"unterminated", "#B#1", "'ab'", "\"unterminated",
                   "$\"unterminated ${x\"", "2026-02-30", "09:99"]:
      expect ReadError:
        discard read(source)

  test "a line comment requires whitespace or '!' after '#'":
    check readAll("# comment\n#\tcomment\n#\n#!x\n(a)").len == 1
    check readAll("(a) #").len == 1

  test "unrecognized '#' forms are reserved read errors":
    for source in ["#a", "#A", "#1", "#tag x", "##", "#-x", "#=", "#'c'",
                   "(a #b)", "#B", "#Bz", "#B#", "#B16#", "#B64#"]:
      expect ReadError:
        discard read(source)

  test "ordinary props require values and flags are explicit":
    check_read("(x ^^ready @@generated false)",
               "(x @@generated ^^ready false)")
    check_read("{^^ready ^value nil}", "{^^ready ^value nil}")
    for source in ["(x ^name)", "(x @doc)", "{^name}", "#{^name}"]:
      expect ReadError:
        discard read(source)
    let manifest = readAll(readFile("examples/todo_app/package.gene"))
    check manifest.len == 1
    check manifest[0].kind == vkMap
    check manifest[0].mapEntries.hasKey("name")
    check manifest[0].mapEntries.hasKey("dependencies")

  test "malformed syntax is rejected":
    expect ReadError: discard read("(a b")
    expect ReadError: discard read(")")
    expect ReadError: discard read("$\"hello ${name\"")
    expect ReadError: discard read("'ab'")

  test "dot descriptors require a send position":
    check_compile_error(".message", "requires a receiver")
    check_compile_error(".Proto:message", "requires a receiver")

  test "every compiler head has a compile fixture":
    var dispatched = CoreSpecialFormNames.toSeq()
    dispatched.sort()
    for i in 1 ..< dispatched.len:
      check dispatched[i - 1] != dispatched[i]

    var covered: seq[string]
    template fixture(names: openArray[string], source: string) =
      discard compileSource(source)
      for name in names:
        covered.add name

    fixture(["do", "var", "set", "if"],
      "(do (var x 1) (set x 2) (if true x else 0))")
    fixture(["let"], "(let x 1)")
    discard compileSource("(var m {^a 1}) (set m/a 2)")
    fixture(["new"],
      "(type FixtureNew ^props {} (ctor [] nil)) (new FixtureNew)")
    fixture(["const"], "(const K 1)")
    fixture(["if_not"], "(if_not false 1 2)")
    fixture(["if_present"], "(if_present x 1 x else 0)")
    fixture(["&&", "||", "??", "!"],
            "[(&& true 1) (|| nil 2) (?? nil 2) (! false)]")
    discard compileSource("(fn size-of [self] (.size))")
    fixture(["fn"], "(fn identity [x] x)")
    fixture(["macro"], "(macro identity [x] `%x) (identity 1)")
    fixture(["quote", "quasiquote", "Path", "path"],
      "(do (quote x) (quasiquote x) (Path \"name\") (path a b))")
    # `msg` is what the reader gives `Proto:msg`; `/` stays `path`.
    fixture(["msg"], "(protocol FixtureMsgProto (message m [] : Int)) " &
                     "(fn use [x] (x .FixtureMsgProto:m))")
    fixture(["ns"], "(ns sample (var x 1))")
    fixture(["env"], "(env ^bindings {^x 1})")
    fixture(["eval"], "(eval (quote 1) ^in (env))")
    fixture(["import"], "(import gene/stream/[map])")
    fixture(["mod"], "(mod sample)")
    fixture(["match"], "(match 1 when x x)")
    fixture(["while", "break"], "(while true (break))")
    fixture(["loop", "continue"], "(loop (continue))")
    fixture(["repeat"], "(repeat 0 nil)")
    fixture(["for"], "(for x in [] x)")
    fixture(["map_for"], "(map_for [k v] in {} nil)")
    fixture(["yield"], "(fn ^^generator items [] (yield 1))")
    fixture(["return"], "(fn early [] (return 1))")
    fixture(["try"], "(try 1 ensure nil)")
    fixture(["scope"], "(scope nil)")
    fixture(["supervisor"], "(supervisor ^strategy stop nil)")
    fixture(["spawn"], "(scope (spawn 1))")
    fixture(["await"], "(scope (await (spawn 1)))")
    fixture(["fail"], "(fail error-value)")
    fixture(["panic"], "(panic)")
    fixture(["type"], "(type FixtureType ^props {})")
    fixture(["alias"], "(alias FixtureAlias (| Int Str))")
    fixture(["enum"], "(enum FixtureEnum one two)")
    fixture(["protocol"], "(protocol FixtureProtocol)")
    fixture(["impl"],
      "(protocol EmptyProtocol) (type EmptyType ^props {}) " &
      "(impl EmptyProtocol for EmptyType)")
    discard compileSource(
      "(type Guarded ^props {} (message g [] : Int 1) " &
      "  (message lead [] : Int (?.g))) " &
      "[((Guarded) ?.g) (nil ?.g) (void ?.g) ((Guarded) .lead)]")
    fixture(["import_impl"],
      "(protocol ImportedProtocol) (type ImportedType ^props {}) " &
      "(import_impl ImportedProtocol for ImportedType ^from \"./elsewhere\")")
    expect GeneError:
      discard compileSource("(derive)")
    covered.add "derive"
    # The body is captured, never compiled for this VM — it targets the web
    # backend — so compiling the host module only has to accept the form.
    fixture(["web_module"],
      "(web_module fixture_client " &
      "(fn main [root : EventTarget] : Nil nil))")

    covered.sort()
    check covered == dispatched

suite "spec — value spread from design":
  test "spread flattens values in calls and list literals":
    check_eval("(var xs [1 2]) (fn collect [items...] items) (collect xs... 3)",
               "[1 2 3]")
    check_eval("(fn collect [items...] items) (collect [1 2]... 3)",
               "[1 2 3]")
    check_eval("(var xs [2 3]) [1 xs... 4]", "[1 2 3 4]")
    check_eval("[1 [2 3]... 4]", "[1 2 3 4]")
    check_eval("(var n (quote (pair 2 3))) [1 n... 4]", "[1 2 3 4]")

suite "spec — sequenced value pipelines":
  test "default and explicit slots build ordinary call shapes":
    check_eval("[(2 -> + 3) (2 -> + 3 -> * 4)]", "[5 20]")
    check_eval("(fn pair [a b] [a b]) (fn one [x] [x]) " &
               "[(2 -> pair 1 _) (one -> _ 7)]",
               "[[1 2] [7]]")
    check_eval("(fn named [^k] k) (7 -> named ^k _)", "7")
    check_eval("(fn add_named [x ^k] (+ x k)) " &
               "(fn mul_named [x ^k] (* x k)) " &
               "(1 -> add_named ^k 2 -> mul_named ^k 3)",
               "9")
    check_eval("(fn collect [xs...] xs) (var tail [2 3]) " &
               "(1 -> collect _ tail...)",
               "[1 2 3]")
    check_eval("(fn answer [] 42) (answer -> _)", "42")
    check_eval("(2 -> + @trace 1 3)", "5")

  test "the incoming value is evaluated first and exactly once":
    check_eval("(var log []) " &
               "(fn note [x] (log .push x) x) " &
               "(fn make_f [] (note \"f\") (fn [a c] [a c])) " &
               "(var out ((note \"a\") -> (make_f) (note \"c\"))) " &
               "[out log]",
               "[[\"a\" \"c\"] [\"a\" \"f\" \"c\"]]")
    check_eval("(var hits ($cell 0)) " &
               "(fn source [] (hits .update (fn [n] (+ n 1))) 9) " &
               "(fn named [^k] k) [((source) -> named ^k _) hits/.get]",
               "[9 1]")

  test "failures short-circuit callees, arguments, and later stages":
    check_eval("(var hits ($cell 0)) " &
               "(fn later [x] (hits .set 1) x) " &
               "[(try ((fail (RuntimeFault ^_msg \"stop\")) -> later) " &
               "   catch RuntimeFault $err/.message) hits/.get]",
               "[\"stop\" 0]")
    check_eval("(var hits ($cell 0)) " &
               "(fn touch [] (hits .update (fn [n] (+ n 1))) 2) " &
               "[(try (1 -> (fail (RuntimeFault ^_msg \"callee\")) " &
               "             (touch)) " &
               "   catch RuntimeFault $err/.message) hits/.get]",
               "[\"callee\" 0]")
    check_eval("(var hits ($cell 0)) " &
               "(fn stop [x] (fail (RuntimeFault ^_msg \"stage\"))) " &
               "(fn later [x] (hits .set 1) x) " &
               "[(try (1 -> stop -> later) " &
               "   catch RuntimeFault $err/.message) hits/.get]",
               "[\"stage\" 0]")

  test "a head slot composes with dot sends":
    check_eval("(type Box ^props {^n Int} " &
               "  (message add [x] : Int (+ self/n x))) " &
               "((Box ^n 4) -> _ .add 3)",
               "7")

  test "syntax heads and mixed delimiter forms are rejected":
    check_compile_error("(1 -> if true 2)",
                        "pipeline stages must be eager calls or dot sends")
    check_compile_error("(macro identity [x] `%x) (1 -> identity)",
                        "pipeline stages must be eager calls or dot sends")
    check_compile_error("(1 -> $css/decl color)",
                        "pipeline stages must be eager calls or dot sends")
    check_compile_error("(1 -> .to_str)",
                        "use a head slot: (a -> _ .to_str)")
    for source in ["(a ; b -> c)", "(a -> b ; c)"]:
      expect ReadError:
        discard read(source)

  test "quoted pipeline syntax prints and eval compiles it later":
    check_eval("(quote (a -> f ^k _ -> g 2))", "(a -> f ^k _ -> g 2)")
    check_eval("(== (quote (a -> f 1)) (quote (a -> f 1)))", "true")
    check_eval("(eval (quote (1 -> + 2)) ^in (env))", "3")
    check_eval("(var x 2) `(1 -> + %x)", "(1 -> + 2)")
    check_eval("(var x 2) (eval `(1 -> + %x) ^in (env))", "3")
    check_eval("(fn pair [a b] [a b]) (var slot (quote _)) " &
               "(eval `(1 -> pair 2 %slot) ^in (env))",
               "[2 1]")
    check_eval("(try ($freeze (quote (1 -> + 2))) catch Fault $err/.message)",
               "\"freeze cannot freeze pipeline syntax; quote it for syntax " &
               "or eval it as a program\"")
    check_eval("#(1 -> + 2)", "3")
    check_eval("(quote #(1 -> + 2))", "#(1 -> + 2)")

  test "macro expansion traverses and can return pipeline syntax":
    check_eval("(macro one [] `1) (0 -> + (one))", "1")
    check_eval("(macro identity [x] `%x) (identity (1 -> + 2))", "3")
    check_eval("(fn pair [a b] [a b]) (macro slot [] `_) " &
               "(1 -> pair 2 (slot))",
               "[2 1]")
    check_compile_error("(macro slot [] `_) (1 -> + _ (slot))",
                        "macro expansion produced more than one direct '_'")

  test "typed boundaries retain the VM fallback when AOT cannot lower syntax":
    let chunk = compileSource(
      "(fn piped [x : I64] : I64 (x -> + 1)) (piped 2)")
    check chunk.functions[0].aotExpr.kind == vkNil
    check run(chunk, newGlobalScope()).print() == "3"

  test "the final pipeline stage remains a tail position":
    check_eval("(fn down [n] (if (== n 0) 0 else (n -> - 1 -> down))) " &
               "(down 100000)",
               "0")

  test "the value before the first delimiter is a single form":
    for source in ["(a b -> f c)", "(a b => f c)", "(a ^k 1 -> f)"]:
      expect ReadError:
        discard read(source)
    check_eval("(fn pair [a b] [a b]) ((pair 1 2) -> pair 3)", "[[1 2] 3]")

  test "a final iterate stage is lazy and explicit each drives effects":
    check_eval("(var log []) (fn keep [x] (log .push x) x) " &
               "(let pending ([1 2 3] => keep)) " &
               "(let before ($size log)) " &
               "[before (pending -> $into []) log]",
               "[0 [1 2 3] [1 2 3]]")
    check_eval("(var log []) (fn keep [x] (log .push x)) " &
               "[({^a 1 ^b 2} -> $map_each keep) log]",
               "[nil [1 2]]")
    check_eval("(var log []) (fn keep [x] (log .push x) x) " &
               "(fn twice [x] (* x 2)) " &
               "(let pending ([1 2] => twice => keep)) " &
               "[(pending -> $into []) log]",
               "[[2 4] [2 4]]")

  test "a non-final iterate stage maps lazily into the next stage":
    check_eval("(fn twice [x] (* x 2)) ([1 2 3] => twice -> $into [])",
               "[2 4 6]")
    check_eval("(fn sub [a b] (- a b)) " &
               "[([10 20] => sub 1 -> $into []) " &
               " ([10 20] => sub 1 _ -> $into [])]",
               "[[9 19] [-9 -19]]")
    check_eval("(fn named [^k] k) ([1 2] => named ^k _ -> $into [])", "[1 2]")
    check_eval("(type Box ^props {^n Int} " &
               "  (message add [x] : Int (+ self/n x))) " &
               "([(Box ^n 4) (Box ^n 5)] => _ .add 3 -> $into [])",
               "[7 8]")
    check_eval("(fn twice [x] (* x 2)) " &
               "([1 2 3] => twice => twice -> $into [])",
               "[4 8 12]")

  test "an unbounded producer flows through without materializing":
    check_eval("(fn ^^generator nat [] (var n 0) (while true (yield n) (set n (+ n 1)))) " &
               "(fn twice [x] (* x 2)) " &
               "((nat) => twice -> $take 4 -> $into [])",
               "[0 2 4 6]")
    check_eval("(fn ^^generator nat [] (var n 0) (while true (yield n) (set n (+ n 1)))) " &
               "(var runs ($cell 0)) " &
               "(fn counted [n] (runs .update (fn [c] (+ c 1))) n) " &
               "[((nat) => counted -> $take 3 -> $into []) runs/.get]",
               "[[0 1 2] 3]")

  test "an iterate stage evaluates its callee and arguments once":
    check_eval("(var log []) " &
               "(fn note [x] (log .push x) x) " &
               "(fn pick [] (note \"callee\") (fn [a b] (+ a b))) " &
               "(var out ([1 2 3] => (pick) (note 10) -> $into [])) " &
               "[out log]",
               "[[11 12 13] [\"callee\" 10]]")
    check_eval("(var log []) " &
               "(fn choose [] (log .push \"setup\") +) " &
               "[([1 2 3] => (choose) _ 10 -> $take 0 -> $into []) log]",
               "[[] [\"setup\"]]")

  test "lazy iterate failures preserve completed per-item effects":
    check_eval("(var log []) " &
               "(fn validate [x] (log .push x) " &
               "  (if (== x 3) " &
               "    (fail (RuntimeFault ^_msg \"bad row\"))) x) " &
               "(var message (try ([1 2 3 4] => validate -> $into []) " &
               "  catch RuntimeFault $err/.message)) [message log]",
               "[\"bad row\" [1 2 3]]")

  test "a Stream-to-List boundary points at the explicit collector":
    check_eval_error("(fn wants_list [xs : List] xs) " &
                     "([1 2] => + 1 -> wants_list)",
                     "-> $into []")
    var raised = false
    try:
      discard analyzeWebModule(
        "(mod pipeline_hint ^profile web) " &
        "(fn wants_list [xs : (List Int)] : (List Int) xs) " &
        "(fn run [] : (List Int) ([1 2] => + 1 -> wants_list))",
        "<pipeline_hint>")
    except WebProfileError as error:
      raised = true
      check "-> $into []" in error.msg
    check raised

  test "iterate stages mix with call stages and reject syntax heads":
    check_eval("(fn twice [x] (* x 2)) (fn first_of [xs] xs/0) " &
               "([1 2 3] => twice -> $into [] -> first_of)",
               "2")
    check_compile_error("([1] => if true 2)",
                        "pipeline stages must be eager calls or dot sends")
    for source in ["(a ; b => c)", "(a => b ; c)", "(a => f _ _)"]:
      expect ReadError:
        discard read(source)

  test "quoted iterate syntax prints its own delimiter":
    check_eval("(quote (a -> f => g _))", "(a -> f => g _)")
    check_eval("(== (quote (a => f)) (quote (a -> f)))", "false")

suite "spec — enums from design":
  test "unit variants are qualified singleton values with reflection":
    check_eval("(enum Color red green blue) " &
               "[Color/red Color/green (== Color/red Color/red) " &
               " (same? Color/red Color/red) (Color/red .name) " &
               " (Color/green .ordinal) (Color .names) (Color .variants) " &
               " (Color .from_name (quote red)) (Color .from_name \"red\") " &
               " (Color .from_ordinal 2)]",
               "[Color/red Color/green true true red 1 [red green blue] " &
               "[Color/red Color/green Color/blue] Color/red Color/red Color/blue]")

  test "tuple variants construct payload values and match by tag":
    check_eval("(enum Shape (circle Int) (rect Int Int)) " &
               "(match (Shape/circle 5) ^!exhaustive " &
               "  when (Shape/circle r) r " &
               "  when (Shape/rect w h) (* w h))",
               "5")
    check_eval("(enum Result (ok Int) (err Str)) " &
               "(match (Result/err \"bad\") ^!exhaustive " &
               "  when (Result/ok v) v " &
               "  when (Result/err e) e)",
               "\"bad\"")

  test "enums are annotation types and generic arguments erase at runtime":
    check_eval("(enum Color red green blue) " &
               "(fn pick [c : Color] (c .name)) " &
               "(pick Color/blue)",
               "blue")
    check_eval("(enum Option [T] none (some T)) " &
               "[(Option/some 7) (Option/some \"x\") " &
               " (match Option/none ^!exhaustive when Option/none \"none\")]",
               "[(Option/some 7) (Option/some \"x\") \"none\"]")
    check_eval("(enum Option [T] none (some T)) " &
               "(fn unwrap [o : (Option Int)] " &
               "  (match o ^!exhaustive when (Option/some v) v when Option/none 0)) " &
               "(unwrap (Option/some 9))",
               "9")
    check_eval("(enum Tree leaf (node Tree Tree)) " &
               "(match (Tree/node Tree/leaf Tree/leaf) ^!exhaustive " &
               "  when (Tree/node left right) [left right])",
               "[Tree/leaf Tree/leaf]")

  test "backed unit enums round-trip through backing values":
    check_eval("(enum Status ^backing Str (active \"A\") (closed \"C\")) " &
               "[(Status/active .backing) (Status .from_backing \"A\") " &
               " (Status .from_backing \"missing\")]",
               "[\"A\" Status/active nil]")

  test "enum messages and inline impls dispatch on variants":
    check_eval("(enum Direction " &
               "  north east south west " &
               "  (message degrees [self] : Int (* (self .ordinal) 90))) " &
               "(Direction/east .degrees)",
               "90")
    check_eval("(protocol Label (message label [self] : Str)) " &
               "(enum Light " &
               "  off on " &
               "  (impl Label " &
               "    (message label [self] : Str " &
               "      (if (== self Light/on) \"on\" else \"off\")))) " &
               "(Light/on .Label:label)",
               "\"on\"")
    check_eval("(protocol Code (message code [self] : Int)) " &
               "(enum Status active closed) " &
               "(impl Code for Status " &
               "  (message code [self] : Int (self .ordinal))) " &
               "(Status/closed .Code:code)",
               "1")

suite "spec — templates from design":
  test "quasiquote unquote builds generated nodes":
    check_eval("(var name \"Ada\") `(div %name)", "(div \"Ada\")")

  test "eval executes generated template nodes":
    check_eval("(var x 40) (eval `(+ %x 2) ^in (env))", "42")

  test "quasiquote unquote-splicing merges generated bodies":
    check_eval("(var body [(quote (p \"a\")) (quote (p \"b\"))]) `(div %body...)",
               "(div (p \"a\") (p \"b\"))")

suite "spec — macros from design":
  test "local macros expand in the live definition environment":
    check_eval("(fn f [n] (macro computed [] (+ n 1)) " &
      "(macro emitted [] `(+ n 1)) (fn caller [n] [(computed) (emitted)]) " &
      "(caller 100)) [(f 2) (f 9)]", "[[3 101] [10 101]]")

  test "template macros expand before calls":
    check_eval("(macro when [cond, body...] " &
               "  `(if %cond %body... else nil)) " &
               "[(when true 1) (when false 2)]",
               "[1 nil]")
    check_eval("(macro when [cond, body...] " &
               "  `(if %cond %body... else nil)) " &
               "(when true (var x 1) (+ x 1))",
               "2")

  test "macro call arguments are syntax nodes":
    check_eval("(var hit 0) " &
               "(macro ignore_syntax [ignored] 7) " &
               "[(ignore_syntax (set hit 1)) hit]",
               "[7 0]")

  test "macro bodies evaluate ordinary code before compiling the result":
    check_eval("(macro two [x] (var t 1) `(+ %x %t)) (two 1)", "2")
    check_eval("(macro add_one [x] (+ x 1)) (add_one 2)", "3")

  test "macro call props bind named syntax parameters":
    check_eval("(macro scaled [value ^by:n] `(+ %value %n)) " &
               "(scaled ^by 3 7)",
               "10")
    check_eval("(macro scaled [value ^by:amount] `(+ %value %amount)) " &
               "(scaled ^by 4 9)",
               "13")
    check_eval("(macro tagged [value ^tag:t] `(quote (%t %value))) " &
               "(tagged ^tag item 7)",
               "(item 7)")
    expect GeneError:
      discard run(compileSource(
        "(macro scaled [value ^by:n] `(+ %value %n)) " &
        "(scaled 7)"), newGlobalScope())
    expect GeneError:
      discard run(compileSource(
        "(macro scaled [value ^by:n] `(+ %value %n)) " &
        "(scaled ^other 3 7)"), newGlobalScope())

  test "macro parameters destructure syntax patterns":
    check_eval("(macro second [[_ value]] `%value) " &
               "(second [ignored (+ 1 2)])",
               "3")
    check_eval("(macro pick_prop [{^value v}] `%v) " &
               "(pick_prop {^value (+ 2 3)})",
               "5")
    check_eval("(macro named_pair [^entry:[k v]] `(+ %k %v)) " &
               "(named_pair ^entry [2 3])",
               "5")
    expect GeneError:
      discard run(compileSource(
        "(macro second [[_ value]] `%value) " &
        "(second [only-one])"), newGlobalScope())

  test "macro typed patterns match syntax values":
    check_eval("(macro eval_node [(form : Node)] `%form) " &
               "(eval_node (+ 1 2))",
               "3")
    check_eval("(macro eval_flat [form : Node] `%form) " &
               "(eval_flat (+ 2 3))",
               "5")
    check_eval("(macro keep_syms [(items : (List Sym))] `(quote %items)) " &
               "(keep_syms [a b])",
               "[a b]")
    check_eval("(macro keep_entry [^entry:item : (List Sym)] `(quote %item)) " &
               "(keep_entry ^entry [a b])",
               "[a b]")
    expect GeneError:
      discard run(compileSource(
        "(macro eval_node [(form : Node)] `%form) " &
        "(eval_node 1)"), newGlobalScope())
    expect GeneError:
      discard run(compileSource(
        "(macro eval_flat [form : Node] `%form) " &
        "(eval_flat 1)"), newGlobalScope())
    expect GeneError:
      discard run(compileSource(
        "(macro keep_syms [(items : (List Sym))] `(quote %items)) " &
        "(keep_syms [a 1])"), newGlobalScope())

  test "macro parameter defaults bind syntax values":
    check_eval("(macro default_value [x = 7] `%x) " &
               "[(default_value) (default_value 9)]",
               "[7 9]")
    check_eval("(macro second_or_first [x y = x] `%y) " &
               "[(second_or_first (+ 1 2)) (second_or_first 1 4)]",
               "[3 4]")
    check_eval("(macro named_default [^value:v = (+ 2 3)] `%v) " &
               "[(named_default) (named_default ^value 8)]",
               "[5 8]")
    check_eval("(macro optional [x = nil] `%x) (optional)", "nil")
    expect GeneError:
      discard compileSource("(macro bad [x = 1 y] `%y)")

  test "template macros expand in default arguments":
    check_eval("(macro seven [] 7) (fn f [x = (seven)] x) (f)", "7")

  test "macro result locals stay confined to their expansion":
    check_eval("(macro local [x] `(do (var tmp 1) (+ tmp %x))) " &
               "(var tmp 100) [(local 2) tmp]",
               "[3 100]")

  test "macro result helpers stay confined to their expansion":
    check_eval("(macro helper_syntax [x] " &
               "  `(do (fn helper [y] (+ y 1)) (helper %x))) " &
               "(fn helper [y] 100) [(helper_syntax 2) (helper 2)]",
               "[3 100]")
    check_eval("(macro recursive [x] " &
               "  `(do (fn helper [n] " &
               "          (if (== n 0) 0 else (helper (- n 1)))) " &
               "       (helper %x))) " &
               "(fn helper [n] 99) [(recursive 3) (helper 3)]",
               "[0 99]")

  test "macro match binders retain their ordinary arm scope":
    check_eval("(macro first_of [x] " &
               "  `(match %x ^!exhaustive when [tmp] tmp)) " &
               "(var tmp 100) [(first_of [1]) tmp]",
               "[1 100]")

  test "template names retain property message quote and path roles":
    check_eval("(macro properties [] `(do (let key \"k\") " &
      "(let rec {^key 7}) (let a {^a 1 ^b 2}) [rec/key a/a a/b])) " &
      "(properties)", "[7 1 2]")
    check_eval("(macro messages [xs] `(do (let size 0) (%xs .size))) " &
      "(messages [1 2 3])", "3")
    check_eval("(macro symbol [] `(do (let x 1) (quote x))) (symbol)", "x")

  test "plain substitution deliberately captures caller collision operands":
    check_eval("(macro mk [body] `(fn [x] %body)) " &
      "(var x 10) [((mk (+ x 1)) 5) x]", "[6 10]")
    check_eval("(macro each3 [body] `(for i in [1 2 3] %body)) " &
      "(var i 99) (var total 0) (each3 (set total (+ total i))) [total i]", "[6 99]")
    check_eval("(macro first_or [x d] `(match %x ^!exhaustive when [tmp] %d)) " &
      "(var tmp 100) [(first_or [1] tmp) tmp]", "[1 100]")
    check_eval("(macro swap [a b] `(do (var tmp %a) (set %a %b) (set %b tmp))) " &
      "(fn f [] (var tmp 1) (var y 2) (swap tmp y) [tmp y]) (f)", "[1 2]")
    expect GeneError:
      discard compileSource("(macro swap [a b] " &
        "`(do (let tmp %a) (set %a %b) (set %b tmp))) " &
        "(fn f [] (var tmp 1) (var y 2) (swap tmp y))")

  test "template body siblings use ordinary binding visibility":
    for templateBody in [
      "((fn [] (let x 7) x))", "(if true (let x 7) x else 0)",
      "(do (var total 0) (loop (let x 7) (set total x) (break)) total)",
      "(do (var total 0) (for i in [1] (let x 7) (set total x)) total)",
      "(scope (let x 7) x)", "(match 0 when 0 (let x 7) x else 0)",
      "(match 0 else (let x 7) x)",
      "(try (let x 7) x catch Error 99)"
    ]:
      checkpoint templateBody
      check_eval("(macro example [] `" & templateBody & ") " &
        "(let x 90) [(example) x]", "[7 90]")
    check_compile_error("(macro broken [] `(let)) (try (broken) catch Error 99)",
      "let requires")

  test "compound macro results confine declarations without changing caller bindings":
    check_eval("(macro identity [x] x) (let x 90) " &
      "[(identity {^created (let x 1)}) x]", "[{^created 1} 90]")
    check_eval("(fn pair [a b] [a b]) (macro nested [] `(quote _)) " &
      "(3 -> pair (nested) _)", "[_ 3]")

  test "ordinary quote constructs residual path and pin unquotes":
    check_eval("(var data {^a 1 ^key 99}) " &
      "(macro pick [k] `(do (let key %k) (path data %(quote (unquote key))))) " &
      "(pick \"a\")", "1")
    check_eval("(macro is_same [x y] `(do (let a %x) " &
      "(match %y when %(quote (unquote a)) true else false))) " &
      "[(is_same 1 1) (is_same 1 2)]", "[true false]")
    check_eval("(macro identity [x] x) (let key \"a\") (let data {^a 1}) " &
      "(identity data/%key)", "1")
    check_compile_error("(var data {^a 1 ^key 99}) " &
      "(macro pick [k] `(do (let key %k) data/%key)) (pick \"a\")",
      "undefined symbol: key")
    check_compile_error("(macro is_same [x y] " &
      "`(do (let a %x) (match %y when %a true else false))) (is_same 1 2)",
      "undefined symbol: a")
    check_compile_error("(let a 1) (macro is_same [x] " &
      "`(match %x when %%a true else false)) (is_same 2)",
      "undefined symbol: unquote")

  test "macro splices use ordinary quasiquote node anatomy":
    check_eval("(macro splice [x] `(quote (h %x...))) " &
      "(splice (ignored ^key 7 1 2))", "(h ^key 7 1 2)")
    check_eval("(macro splice [x] `(quote (h %x...))) " &
      "(splice {^key 7})", "(h ^key 7)")
    check_eval("(macro body_only [x] (let items ($body x)) `(quote (h %items...))) " &
      "(body_only (ignored ^key 7 1 2))", "(h 1 2)")

suite "spec — macro fresh names ($gensym)":
  test "a gensym binder cannot capture caller names, module-level and local":
    check_eval("""
      (macro swap [a b]
        (let tmp ($gensym "tmp"))
        `(do (var %tmp %a) (set %a %b) (set %b %tmp)))
      (var tmp 1)
      (var y 2)
      (swap tmp y)
      [tmp y]""", "[2 1]")
    check_eval("""
      (fn run []
        (macro swap [a b]
          (let tmp ($gensym "tmp"))
          `(do (var %tmp %a) (set %a %b) (set %b %tmp)))
        (var tmp 1)
        (var y 2)
        (swap tmp y)
        (var out [tmp y])
        (for i in [1 2 3] (swap tmp y))
        [out [tmp y]])
      (run)""", "[[2 1] [1 2]]")

  test "a gensym is an ordinary symbol with the documented spelling":
    check_eval("""
      (macro sh [] (let t ($gensym "tmp")) ($to_str t))
      ($present? (#"^tmp_[0-9a-f]{8}_0_1$" .match (sh)))""", "true")
    # k counts every base in one expansion and restarts for the next expansion
    check_eval("""
      (macro three []
        (let a ($gensym "a"))
        (let b ($gensym "b"))
        (let c ($gensym "a"))
        `(quote [%a %b %c]))
      (let r (three))
      (let s (three))
      [(== r s) (!= r/0 r/2)
       ($present? (#"_0_1$" .match ($to_str r/0)))
       ($present? (#"_0_2$" .match ($to_str r/1)))
       ($present? (#"_0_3$" .match ($to_str r/2)))]""", "[true true true true true]")

  test "nested expansions get greater depths, including spliced caller syntax":
    check_eval("""
      (macro inner [] (let t ($gensym "t")) `(quote %t))
      (macro outer [x] (let t ($gensym "t")) `(do (var %t 1) [(quote %t) (inner) %x]))
      (let r (outer (inner)))
      [($present? (#"_0_1$" .match ($to_str r/0)))
       ($present? (#"_1_1$" .match ($to_str r/1)))
       ($present? (#"_1_1$" .match ($to_str r/2)))]""", "[true true true]")
    # a call inside a result sits deeper: names differ although both are k = 1
    check_eval("""
      (macro leaf [] (let t ($gensym "t")) `(quote %t))
      (macro twice [] (let t ($gensym "t")) `(do (var %t 1) [(quote %t) (leaf)]))
      (let r (twice))
      (!= r/0 r/1)""", "true")

  test "eval compiles at the depth of the Env it runs in":
    check_eval("""
      (macro leaf [] (let t ($gensym "t")) `(quote %t))
      (macro host [] `(eval (quote (leaf)) ^in (env)))
      [($present? (#"_1_1$" .match ($to_str (host))))
       ($present? (#"_0_1$" .match ($to_str (eval (quote (leaf)) ^in (env)))))]""",
      "[true true]")

  test "functions and callbacks a macro body calls may use the body's context":
    check_eval("""
      (fn pick [base] ($gensym base))
      (macro m []
        (let a (pick "h"))
        (let cb ([1] .map (fn [x] ($gensym "cb"))))
        (let seen ($cell []))
        ($order/sort_by [3 1 2] (fn [x] (seen/.get .push ($gensym "s")) x))
        `(quote [%a %cb/0 %seen/.get]))
      (let r (m))
      [($present? (#"^h_[0-9a-f]{8}_0_1$" .match ($to_str r/0)))
       ($present? (#"^cb_[0-9a-f]{8}_0_2$" .match ($to_str r/1)))
       ($present? (#"^s_[0-9a-f]{8}_0_3$" .match ($to_str r/2/0)))
       ($present? (#"^s_[0-9a-f]{8}_0_5$" .match ($to_str r/2/2)))]""",
      "[true true true true]")

  test "gensym is an error outside a running macro body":
    check_runtime_error("($gensym \"x\")",
      "$gensym can only be called while a macro body is running")
    check_runtime_error("(fn f [] ($gensym \"x\")) (f)",
      "$gensym can only be called while a macro body is running")
    check_runtime_error("(fn f! [x] ($gensym \"x\")) (f! 1)",
      "$gensym can only be called while a macro body is running")
    check_runtime_error("(eval (quote ($gensym \"x\")) ^in (env))",
      "$gensym can only be called while a macro body is running")
    # a macro body's context ends with the body
    check_eval("""
      (macro m [] ($gensym "x") `1)
      (m)
      (try ($gensym "x") catch Fault "refused")""", "\"refused\"")

  test "gensym validates its base":
    check_runtime_error("($gensym)", "gensym expects 1 argument")
    check_runtime_error("($gensym 1)", "gensym expects a Str base")
    for bad in ["\"\"", "\"1t\"", "\"a.b\"", "\"a b\"", "\"a#b\"", "\"a\\\"b\""]:
      check_runtime_error("($gensym " & bad & ")", "gensym base must be a Str")
    for good in ["tmp", "t1", "my_tmp", "_tmp", "Point"]:
      check_eval("(macro m [] ($gensym \"" & good & "\") `1) (m)", "1")

  test "a gensym works as a type name":
    check_eval("""
      (macro mk []
        (let T ($gensym "Point"))
        `(do (type %T ^props {^x Int}) (let p (%T ^x 3)) p/x))
      (mk)""", "3")

  test "reused names across activations and expansions never share a binding":
    # a recursive function: every activation expands the same call site with
    # the same names, and each swaps its own variables
    check_eval("""
      (fn f [n]
        (macro swap [a b]
          (let tmp ($gensym "tmp"))
          `(do (var %tmp %a) (set %a %b) (set %b %tmp)))
        (var a 1)
        (var b 2)
        (swap a b)
        (if (> n 0) (f (- n 1)) else [a b]))
      (f 3)""", "[2 1]")
    # a closure from one expansion, called inside another that spliced it:
    # the nested call sits deeper, so the two temporaries differ
    check_eval("""
      (macro mk_adder [x]
        (let t ($gensym "n"))
        `(do (var %t %x) (fn [y] (+ y %t))))
      (macro call_with [f v]
        (let t ($gensym "n"))
        `(do (var %t 10) (%f %v)))
      (call_with (mk_adder 5) 1)""", "6")
    # two macros with the same base and depth reuse one spelling in
    # disjoint scopes
    check_eval("""
      (macro one [] (let t ($gensym "t")) `(do (var %t 1) %t))
      (macro two [] (let t ($gensym "t")) `(do (var %t 2) %t))
      [(one) (two)]""", "[1 2]")

  test "a local macro's defaults and body share one gensym counter":
    # The default `%($gensym "t")` and the body's `($gensym "t")` are one
    # expansion. Were each to start at k = 1, `name` and `temporary` would be the
    # same symbol and the parameter would capture the reference: 100, not 7.
    check_eval("""
      (macro module_pick [name = `%($gensym "t")]
        (let temporary ($gensym "t"))
        `(do (var %name 7) ((fn [%temporary] %name) 100)))
      (fn local_pick []
        (macro pick [name = `%($gensym "t")]
          (let temporary ($gensym "t"))
          `(do (var %name 7) ((fn [%temporary] %name) 100)))
        (pick))
      [(module_pick) (local_pick)]""", "[7 7]")
    check_eval("""
      (macro module_names [a = `%($gensym "t") b = `%($gensym "t")]
        (let c ($gensym "t"))
        `(quote [%a %b %c]))
      (fn local_names []
        (macro names [a = `%($gensym "t") b = `%($gensym "t")]
          (let c ($gensym "t"))
          `(quote [%a %b %c]))
        (names))
      (let m (module_names))
      (let l (local_names))
      [($present? (#"_0_1$" .match ($to_str m/0)))
       ($present? (#"_0_2$" .match ($to_str m/1)))
       ($present? (#"_0_3$" .match ($to_str m/2)))
       ($present? (#"_0_1$" .match ($to_str l/0)))
       ($present? (#"_0_2$" .match ($to_str l/1)))
       ($present? (#"_0_3$" .match ($to_str l/2)))]""",
      "[true true true true true true]")
    # an explicitly passed argument leaves only the body's gensym
    check_eval("""
      (fn explicit_local []
        (macro pick [name = `%($gensym "t")]
          (let temporary ($gensym "t"))
          `(do (var %name 7) ((fn [%temporary] %name) 100)))
        (pick chosen))
      (explicit_local)""", "7")

  test "second round (I2): a macro call passed as syntax to another macro is expanded in place":
    # `(inner)` is an argument of `outer`, spliced into outer's result, so it is
    # expanded one level deeper than outer, not at outer's own depth
    check_eval("""
      (macro inner [] (let t ($gensym "t")) `(quote %t))
      (macro outer [x] (let t ($gensym "t")) `(do (var %t 1) [(quote %t) %x]))
      (let r (outer (inner)))
      [($present? (#"_0_1$" .match ($to_str r/0)))
       ($present? (#"_1_1$" .match ($to_str r/1)))
       (!= r/0 r/1)]""", "[true true true]")

  test "second round: two macros with the same base and depth but different k":
    # `pair` makes k = 1 and 2 and binds both; `single` at the same depth makes
    # k = 1, the same spelling as pair's first. The two scopes are disjoint.
    check_eval("""
      (macro pair []
        (let a ($gensym "t"))
        (let b ($gensym "t"))
        `(do (var %a 1) (var %b 2) [%a %b]))
      (macro single [] (let a ($gensym "t")) `(do (var %a 3) %a))
      (macro names []
        (let a ($gensym "t"))
        (let b ($gensym "t"))
        `(quote [%a %b]))
      (let n (names))
      [(pair) (single)
       ($present? (#"_0_1$" .match ($to_str n/0)))
       ($present? (#"_0_2$" .match ($to_str n/1)))]""", "[[1 2] 3 true true]")

  test "second round (I1, I3): a closure built in one expansion and called inside another":
    # mk_adder's temporary is `n_..._1_1`, call_with's is `n_..._0_1`. Were they
    # equal, the closure would read call_with's 10 and answer 11.
    check_eval("""
      (macro mk_adder [x]
        (let t ($gensym "n"))
        `(do (var %t %x) (fn [y] (+ y %t))))
      (macro call_with [f v]
        (let t ($gensym "n"))
        `(do (var %t 10) (%f %v)))
      (call_with (mk_adder 5) 1)""", "6")

  test "second round (I4): an eval ^in inside an expansion that expands a gensym macro":
    # The eval'd `(wrap ...)` runs at the Env's depth (1), so its temporary is
    # `t_..._1_1` and cannot capture the host's `t_..._0_1`, which it is given.
    check_eval("""
      (macro wrap [x] (let t ($gensym "t")) `(do (var %t 100) %x))
      (macro host []
        (let h ($gensym "t"))
        `(do (var %h 7) (eval (quote (wrap %h)) ^in (env))))
      (host)""", "7")

  test "second round (I3): a local macro called from a recursive function and from a loop":
    check_eval("""
      (fn walk [n]
        (macro bump [cell]
          (let tmp ($gensym "tmp"))
          `(do (var %tmp (+ %cell 1)) (set %cell %tmp)))
        (var total 0)
        (var i 0)
        (while (< i 3) (bump total) (set i (+ i 1)))
        (if (> n 0) (+ total (walk (- n 1))) else total))
      (walk 3)""", "12")

  test "each running macro body keeps its own counter across suspension":
    check_eval("""
      (let names ($cell []))
      (fn work [label started release]
        (macro expand []
          (let a ($gensym "t"))
          (started .send true)
          release/.recv
          (let b ($gensym "t"))
          (names/.get .push [label ($to_str a) ($to_str b)])
          0)
        (expand))
      (let first_started ($channel ^capacity 1))
      (let second_started ($channel ^capacity 1))
      (let release_first ($channel ^capacity 1))
      (let release_second ($channel ^capacity 1))
      (let first (spawn ^lane root (work "a" first_started release_first)))
      first_started/.recv
      (let second (spawn ^lane root (work "b" second_started release_second)))
      second_started/.recv
      (let outside (spawn ^lane root (try ($gensym "t") catch Fault "refused")))
      (let refused (await outside))
      (release_first .send true)
      (await first)
      (release_second .send true)
      (await second)
      (let rows names/.get)
      [refused
       ($present? (#"_0_1$" .match rows/0/1)) ($present? (#"_0_2$" .match rows/0/2))
       ($present? (#"_0_1$" .match rows/1/1)) ($present? (#"_0_2$" .match rows/1/2))]""",
      "[\"refused\" true true true true]")

  test "a cancelled or failing macro body leaves no context behind":
    # cancelled while suspended inside the body: the task ends, the next
    # expansion counts from 1, and an ordinary call is still refused
    check_eval("""
      (let started ($channel ^capacity 1))
      (let release ($channel ^capacity 1))
      (fn work []
        (macro expand []
          ($gensym "t")
          (started .send true)
          release/.recv
          `(quote 1))
        (expand))
      (let task (spawn ^lane root (work)))
      started/.recv
      (task .cancel)
      (let outcome (task .join))
      (fn after []
        (macro again [] (let a ($gensym "t")) `(quote %a))
        (again))
      [outcome
       ($present? (#"_0_1$" .match ($to_str (after))))
       (try ($gensym "t") catch Fault "refused")]""",
      "[TaskOutcome/cancelled true \"refused\"]")
    # an error unwinding out of the body, caught by the caller on the same task
    check_eval("""
      (fn f []
        (macro bad [] ($gensym "t") (fail "mid-body"))
        (try (bad) catch Error "caught"))
      (fn g []
        (macro again [] (let a ($gensym "t")) `(quote %a))
        (again))
      [(f)
       (try ($gensym "t") catch Fault "refused")
       ($present? (#"_0_1$" .match ($to_str (g))))]""",
      "[\"caught\" \"refused\" true]")

  test "a task spawned from a macro body does not inherit its context":
    # the child is refused, and it did not advance the body's counter
    check_eval("""
      (fn g []
        (macro m []
          (let a ($gensym "t"))
          (let child (spawn ^lane root (try ($gensym "t") catch Fault "refused")))
          (let seen (await child))
          (let b ($gensym "t"))
          `(quote [%seen %a %b]))
        (m))
      (let r (g))
      [r/0 ($present? (#"_0_1$" .match ($to_str r/1)))
       ($present? (#"_0_2$" .match ($to_str r/2)))]""",
      "[\"refused\" true true]")
    check_eval("""
      (macro cm []
        (let a ($gensym "t"))
        (let child (spawn ^lane root (try ($gensym "t") catch Fault "refused")))
        (let seen (await child))
        (let b ($gensym "t"))
        `(quote [%seen %a %b]))
      (let c (cm))
      [c/0 ($present? (#"_0_1$" .match ($to_str c/1)))
       ($present? (#"_0_2$" .match ($to_str c/2)))]""",
      "[\"refused\" true true]")

  test "a gensym binder is not visible outside its marked block":
    check_eval("""
      (macro decl [] (let t ($gensym "t")) `(do (var %t 1) (quote %t)))
      (let n (decl))
      (try (eval n ^in (env)) catch Fault "unbound")""", "\"unbound\"")

  test "an fexpr's eval continues at the depth of its call site":
    check_eval("""
      (macro leaf [] (let t ($gensym "t")) `(quote %t))
      (fn run_it! [form] (eval form ^in caller_env))
      (macro host [] `(run_it! (leaf)))
      [($present? (#"_0_1$" .match ($to_str (run_it! (leaf)))))
       ($present? (#"_1_1$" .match ($to_str (host))))]""", "[true true]")

  test "a recursive result and a gensym passed to an inner call get distinct names":
    check_eval("""
      (macro rec [n]
        (let t ($gensym "r"))
        (if (> n 0)
          `(do (var %t 1) [(quote %t) (rec %(- n 1))])
          else `(quote %t)))
      (let r (rec 2))
      [($present? (#"_0_1$" .match ($to_str r/0)))
       ($present? (#"_1_1$" .match ($to_str r/1/0)))
       ($present? (#"_2_1$" .match ($to_str r/1/1)))]""", "[true true true]")
    check_eval("""
      (macro inner [name]
        (let t ($gensym "t"))
        `(do (var %t 1) [(quote %name) (quote %t) %name]))
      (macro outer []
        (let o ($gensym "t"))
        `(do (var %o 5) (inner %o)))
      (let r (outer))
      [(!= r/0 r/1) r/2]""", "[true 5]")

  test "a local macro using gensym keeps the symbol table and heap flat over 300,000 runs":
    let source = """
      (fn run [n]
        (macro swap [a b]
          (let tmp ($gensym "tmp"))
          `(do (var %tmp %a) (set %a %b) (set %b %tmp)))
        (var tmp 1)
        (var y 2)
        (var i 0)
        (while (< i n) (swap tmp y) (set i (+ i 1)))
        [tmp y])
      (run COUNT)"""
    discard run(compileSource(source.replace("COUNT", "10")), newGlobalScope())
    GC_fullCollect()
    let symbols = internedSymbolCount()
    check run(compileSource(source.replace("COUNT", "100000")),
              newGlobalScope()).print() == "[1 2]"
    GC_fullCollect()
    let heap = getTotalMem()
    check run(compileSource(source.replace("COUNT", "300000")),
              newGlobalScope()).print() == "[1 2]"
    GC_fullCollect()
    # no new symbol for any run, and the heap does not grow with the run count
    check internedSymbolCount() == symbols
    check getTotalMem() - heap < 4 * 1024 * 1024

  test "a printed expansion reads back and behaves like the macro":
    let shown = run(compileSource("""
      (macro swap_text [a b]
        (let tmp ($gensym "tmp"))
        `(quote (do (var %tmp %a) (set %a %b) (set %b %tmp))))
      (swap_text x y)"""), newGlobalScope())
    let text = shown.print()
    check "tmp_" in text
    check read(text).print() == text
    check run(compileSource("(var x 1) (var y 2) " & text & " [x y]"),
              newGlobalScope()).print() == "[2 1]"

suite "spec — module-level macros reject compile-time definitions":
  test "inserting a function, type or enum variant by value is a compile error":
    check_compile_error("""
      (var calls 0)
      (fn helper [] (set calls (+ calls 1)) calls)
      (macro m [] `(%helper))
      (m)""", "cannot insert compile-time function 'helper' into generated code from macro 'm'")
    check_compile_error("""
      (type Point ^props {^x Int})
      (macro mk [] `(%Point ^x 1))
      (mk)""", "cannot insert compile-time type 'Point' into generated code from macro 'mk'")
    check_compile_error("""
      (enum Color red green)
      (macro pick [] `(%Color/red))
      (pick)""", "into generated code from macro 'pick'")
    # nested in data, still rejected; the error lists the ways out
    check_compile_error("""
      (fn helper [] 1)
      (macro m [] `(quote [1 {^f %helper}]))
      (m)""", "to insert a value, insert data")
    check_compile_error("""
      (fn helper [] 1)
      (macro m [] `(quote [1 {^f %helper}]))
      (m)""", "to use runtime values, define the macro locally")

  test "data of every literal kind, intrinsics and symbols are still allowed":
    check_eval("""
      (macro forward [syntax] syntax)
      (let date (forward 2026-07-04))
      (let regex (forward #"a"))
      [(== date 2026-07-04) ($present? (regex .match "a"))
       (forward [2026-07-04 'c' 1.5 "s" nil])
       (forward {^k 2026-07-04})]""",
      "[true true [2026-07-04 'c' 1.5 \"s\" nil] {^k 2026-07-04}]")
    check_eval("""
      (macro nat [] `(%$to_str 1 2))
      (macro ty [] `(quote %Int))
      [(nat) (ty)]""", "[\"12\" (type Int)]")

  test "a runtime object the program supplied through eval is forwarded":
    check_eval("""
      (var calls 0)
      (fn helper [] (set calls (+ calls 1)) calls)
      (macro forward [syntax] syntax)
      (let selected (eval `(forward %helper) ^in (env)))
      [(same? selected helper) (selected) calls]""", "[true 1 1]")
    # the same forwarding macro rejects the compile-time copy's helper
    check_compile_error("""
      (fn helper [] 1)
      (macro forward [syntax] syntax)
      (macro wrong [] `(forward %helper))
      (wrong)""", "cannot insert compile-time function 'helper' into generated code from macro 'wrong'")

  test "a supplied object's address cannot be reused by a function the macro makes":
    # The macro drops the last reference to the supplied function and then
    # allocates its own; the snapshot must keep the supplied one alive, or the
    # new function can land at the same address and pass as supplied.
    check_eval("""
      (macro smuggle [items]
        (items .set 0 nil)
        (items .push (fn [] 99))
        `(quote %items))
      (var rejected 0)
      (var i 0)
      (while (< i 20)
        (if (try (do (eval `(smuggle [%(fn [] 7)]) ^in (env)) false) catch Error true)
          (set rejected (+ rejected 1)))
        (set i (+ i 1)))
      rejected""", "20")

  test "a runtime object kept from an earlier eval is rejected in a later one":
    # `store` is a cell the program supplies to both evals, so a module-level
    # macro can carry the first eval's function into the second. It is a
    # runtime object, but not one of the second form's own.
    check_eval("""
      (fn helper [] 1)
      (fn other [] 2)
      (macro keep [syntax store]
        (if ($present? (store .get))
          (store .get)
        else
          (store .set syntax)
          syntax))
      (let store ($cell nil))
      (let one (eval `(keep %helper %store) ^in (env)))
      [(same? one helper)
       (try (eval `(keep %other %store) ^in (env)) catch Error "rejected")]""",
      "[true \"rejected\"]")
    check_eval("""
      (fn helper [] 1)
      (fn other [] 2)
      (macro keep [syntax store]
        (if ($present? (store .get))
          (store .get)
        else
          (store .set syntax)
          syntax))
      (let store ($cell nil))
      (eval `(keep %helper %store) ^in (env))
      (try (eval `(keep %other %store) ^in (env))
        catch Error ($present? (#"cannot insert compile-time function 'helper'" .match $err/.message)))""",
      "true")

  test "local macros insert runtime values":
    check_eval("""
      (fn run []
        (var calls 0)
        (fn helper [] (set calls (+ calls 1)) calls)
        (macro loc [] `(%helper))
        (loc)
        (loc)
        calls)
      (run)""", "2")

  test "every other runtime kind is rejected, alone and nested":
    check_compile_error("(macro m [] (fn [] 1)) (m)",
      "cannot insert compile-time anonymous function into generated code from macro 'm'")
    check_compile_error("(macro m [] `(f %(fn [] 1))) (m)",
      "cannot insert compile-time anonymous function")
    check_compile_error("""
      (protocol P (message hello [] : Int))
      (macro m [] `(quote [%P:hello]))
      (m)""", "cannot insert compile-time protocol message 'hello'")
    # an instance is rejected even when every field is data
    check_compile_error("""
      (type Pt ^props {^x Int})
      (macro m [] `(quote %(Pt ^x 1)))
      (m)""", "cannot insert compile-time type 'Pt'")
    check_compile_error("""
      (ns shapes (var x 1))
      (macro m [] `(quote %shapes))
      (m)""", "cannot insert compile-time namespace 'shapes'")
    check_compile_error("""
      (fn h [] 1)
      (macro m [] `(quote [1 [%h]]))
      (m)""", "cannot insert compile-time function 'h'")
    check_compile_error("""
      (fn h [] 1)
      (macro m [] `(quote (tag ^k %h)))
      (m)""", "cannot insert compile-time function 'h'")

  test "data of the remaining literal kinds passes alone and nested":
    check_eval("""
      (macro forward [syntax] syntax)
      (macro duration [] ($temporal/difference 2026-07-04T12:30:00Z 2026-07-04T11:30:00Z))
      (macro span [] ($range 0 3))
      [(forward 12:30:00Z) (forward 2026-07-04T12:30:00Z) (forward #B16#4869)
       (forward 'c') (duration) ($head (span))
       (forward [12:30:00Z #B16#4869 'c' {^d 2026-07-04T12:30:00Z}])]""",
      "[12:30:00Z 2026-07-04T12:30:00Z #B16#4869 'c' (duration 3600000000) " &
      "(type Range) [12:30:00Z #B16#4869 'c' {^d 2026-07-04T12:30:00Z}]]")

  test "a supplied runtime object may be wrapped or nested, and a local macro may forward one":
    check_eval("""
      (var calls 0)
      (fn helper [] (set calls (+ calls 1)) calls)
      (macro forward [syntax] syntax)
      (macro wrap [syntax] `(fn [] (%syntax)))
      (let wrapped (eval `(wrap %helper) ^in (env)))
      (let nested (eval `(forward [1 {^f %helper}]) ^in (env)))
      [(wrapped) (same? nested/1/f helper) calls]""", "[1 true 1]")
    check_eval("""
      (macro forward [syntax] syntax)
      (fn loc []
        (var n 0)
        (fn local_helper [] (set n (+ n 1)) n)
        (macro viaforward [] `(forward (%local_helper)))
        [(viaforward) (viaforward)])
      (loc)""", "[1 2]")

suite "spec — explicit fexprs from design (§3/§11.1)":
  test "a bang-named fn receives raw syntax":
    check_eval("(var hit ($cell 0)) " &
               "(fn ignore! [e] nil) " &
               "(ignore! (hit .set 9)) " &
               "(hit .get)",
               "0")

  test "fn! definition syntax is removed":
    check_compile_error("(fn! old [x] x)",
                        "fn! was removed; define a named fexpr with fn")

  test "ordinary alias calls stay eager and cannot invoke fexprs":
    check_eval("(fn quote_it! [e] e) (var f quote_it!) (var side 0) " &
               "[(try (f (set side 1)) catch CallKindFault \"blocked\") side]",
               "[\"blocked\" 1]")
    check_eval("(ns tools (fn quote_it! [e] e)) (var side 0) " &
               "[(try (tools/quote_it! (set side 1)) " &
               "   catch CallKindFault \"blocked\") side]",
               "[\"blocked\" 1]")

  test "only fexpr declarations may bind a trailing-bang name":
    check_compile_error("(fn quote_it! [e] e) (var alias! quote_it!)",
                        "only a named fexpr may bind a name ending in !")
    check_compile_error("(macro expand! [e] `%e)",
                        "only a named fexpr may bind a name ending in !")

  test "anonymous functions remain ordinary eager Fn values":
    check_eval("(fn keep [f : Fn] \"ok\") (keep (fn [x] x))", "\"ok\"")

  test "message names may not use the fexpr marker":
    check_compile_error("(protocol P (message mutate! [self]))",
                        "message names may not end in !")
    check_compile_error("([1] .push! 2)",
                        "message names may not end in !")

  test "set handles lexical rebinding and path mutation without bang":
    check_eval("(var x 1) (set x 2) " &
               "(var record {^value 3}) (set record/value 4) " &
               "[x record/value]",
               "[2 4]")
    check_compile_error("(set! x 3)",
                        "set! was removed; use set")

  test "Fexpr is the runtime type of a syntax callable":
    check_eval("(fn quote_it! [e] e) " &
               "(fn keep [f : Fexpr] \"ok\") (keep quote_it!)",
               "\"ok\"")

  test "fexpr values print with their defining fn form":
    check_eval("(fn quote_it! [e] e) quote_it!", "(fn quote_it!)")

  test "a fexpr evaluates selected syntax through caller_env":
    check_eval("(fn unless! [cond, body...] " &
               "  (if_not (eval cond ^in caller_env) " &
               "    (eval `(do %body...) ^in caller_env))) " &
               "(var x 10) " &
               "[(unless! (> x 5) \"small\") (unless! (< x 5) \"not-small\")]",
               "[nil \"not-small\"]")

  test "syntax_call carries the raw envelope including site":
    check_eval("(fn probe! [a b] syntax_call) " &
               "(probe! foo (bar 1))",
               "((type SyntaxCall) ^named {} ^site (probe! foo (bar 1)) " &
               "foo (bar 1))")

  test "fexpr values may be held for reflection":
    check_eval("(fn quote_it! [e] e) (var held quote_it!) held",
               "(fn quote_it!)")

  test "Fexpr is a sibling of Fn, not a subtype":
    check_eval("(fn q! [e] e) (fn keep [f : Fexpr] \"ok\") (keep q!)",
               "\"ok\"")
    check_eval("(fn q! [e] e) " &
               "(try (fn keep [f : Fn] f) (keep q!) " &
               "catch TypeFault $err/expected)",
               "\"Fn\"")
    check_eval("(fn q! [e] e) " &
               "(try (fn keep [f : Callable] f) (keep q!) " &
               "catch TypeFault $err/expected)",
               "\"Callable\"")

  test "higher-order calls stay eager and reject held fexprs":
    check_eval("(fn q! [e] e) (var side 0) " &
               "(fn hof [f] " &
               "  (try (f (set side 1)) catch CallKindFault \"blocked\")) " &
               "[(hof q!) side]",
               "[\"blocked\" 1]")

  test "eval recognizes explicit trailing-bang calls":
    check_eval("(fn q! [e] e) " &
               "(var e (env ^bindings {^q! q!})) " &
               "(eval (quote (q! (+ 1 2))) ^in e)",
               "(+ 1 2)")

  test "sends resolve receiver-first and raise before evaluating arguments":
    # D6: a dot send dispatches only. A bare name that is not a message on the
    # receiver's type is a recoverable MessageFault, with a hint when the name
    # is a lexical callable (there is no lexical send fallback).
    check_eval("(fn f [self y] [self y]) " &
               "(try ([1] .f 2) catch MessageFault $err/receiver_type)",
               "\"List\"")
    check_eval("(try ([1] .nope 1) catch MessageFault $err/.message)",
               "\"no message 'nope' on List\"")
    # The MessageFault is raised before any send argument runs.
    check_eval("(var side 0) (try ([1] .nope (set side 1)) catch Fault side)",
               "0")
    # An expression callee that is an fexpr is rejected as a CallKindFault, also
    # before evaluating any send argument (design §3/§7).
    check_eval("(fn q! [x] x) (var side 0) " &
               "(try ([1] .%(do q!) (set side 1)) catch Fault side)",
               "0")
    check_eval("(fn q! [x] x) " &
               "(try ([1] .%(do q!) 1) " &
               " catch CallKindFault " &
               " [$err/where $err/expected $err/actual])",
               "[\"message send\" \"Callable\" \"Fexpr\"]")

  test "fexpr prints as its fn declaration form":
    check_eval("(fn q! [e] e) q!", "(fn q!)")

  test "fexpr arity errors count only syntax parameters":
    # caller_env and syntax_call bind as implicit leading parameters but must
    # not surface in arity diagnostics.
    check_eval("(fn q! [e] e) (try (q!) catch Fault $err/.message)",
               "\"fexpr 'q!' expects 1..1 syntax argument(s), got 0\"")

  test "caller_env is borrowed and explicit snapshots are durable":
    check_eval("(var x 41) " &
               "(fn capture! [] (caller_env .snapshot [\"x\"])) " &
               "(var saved (capture!)) (eval (quote (+ x 1)) ^in saved)",
               "42")
    check_eval("(var x 1) (var secret 9) " &
               "(fn capture! [] (caller_env .snapshot [\"x\"])) " &
               "(var saved (capture!)) " &
               "(try (eval (quote secret) ^in saved) catch Fault \"absent\")",
               "\"absent\"")
    check_eval("(fn type! [] (var e : CallerEnv caller_env) \"ok\") " &
               "(type!)",
               "\"ok\"")

  test "caller_env escape boundaries reject borrowed authority":
    check_eval("(fn leak! [] caller_env) " &
               "(try (leak!) catch Fault \"blocked\")",
               "\"blocked\"")
    check_eval("(fn leak! [] [caller_env]) " &
               "(try (leak!) catch Fault \"blocked\")",
               "\"blocked\"")
    check_eval("(fn leak! [] ($cell caller_env)) " &
               "(try (leak!) catch Fault \"blocked\")",
               "\"blocked\"")
    check_eval("(var leaked nil) (fn leak! [] (set leaked caller_env)) " &
               "(try (leak!) catch Fault \"blocked\")",
               "\"blocked\"")
    check_eval("(var leaked []) " &
               "(fn leak! [] (leaked .push caller_env)) " &
               "[(try (leak!) catch Fault \"blocked\") leaked]",
               "[\"blocked\" []]")
    check_eval("(fn leak! [] (fn [] (eval (quote 1) ^in caller_env))) " &
               "(try (leak!) catch Fault \"blocked\")",
               "\"blocked\"")
    check_eval("(fn leak! [] (fail caller_env)) " &
               "(try (leak!) catch Fault \"blocked\")",
               "\"blocked\"")
    check_eval("(fn leak! [] (scope (spawn caller_env))) " &
               "(try (leak!) catch Fault \"blocked\")",
               "\"blocked\"")
    check_eval("(import $serde/[write SerdeError]) " &
               "(fn leak! [] " &
               "  (try (write caller_env) catch SerdeError \"blocked\")) " &
               "(leak!)",
               "\"blocked\"")
    check_eval("(var ch ($channel ^capacity 1)) " &
               "(fn leak! [] " &
               "  (try (ch .send caller_env) " &
               "   catch TypeFault $err/expected)) " &
               "(leak!)",
               "\"Send\"")

suite "spec — typed native compilation prototype from design":
  test "simple typed Int arithmetic can use a native direct op":
    let chunk = compileSource("(fn add [x : Int y : Int] : Int (+ x y))")
    check chunk.functions[0].nativeOp == ncoIntAdd
    check "native=int_add" in chunk.disassemble()
    check_eval("(fn add [x : Int y : Int] : Int (+ x y)) (add 20 22)",
               "42")
    check_eval("(fn add [x : Int y : Int] : Int (+ x y)) " &
               "(try (add \"bad\" 1) catch TypeFault $err/where)",
               "\"parameter 'x'\"")
    check_eval("(fn outer [] (add \"bad\" 1)) " &
               "(fn add [x : Int y : Int] : Int (+ x y)) " &
               "(try (outer) catch TypeFault " &
               "  [$err/trace/0/name $err/trace/0/kind " &
               "   $err/trace/1/name $err/trace/1/kind])",
               "[\"add\" \"typed_native\" \"outer\" \"bytecode\"]")

  test "fixed representation functions expose an experimental C backend":
    let chunk = compileSource("(fn add64 [x : I64 y : I64] : I64 (+ x y)) " &
                              "(fn scale [x : F64 y : F64] : F64 (* x y))")
    check chunk.functions[0].nativeOp == ncoI64Add
    check chunk.functions[1].nativeOp == ncoF64Mul
    let c = chunk.emitExperimentalC()
    check "typedef struct GeneFfiAbiTypeInfo" in c
    check "_Static_assert(sizeof(int64_t) == 8, \"C/Int64 must be 8 bytes\");" in c
    check "static const GeneFfiAbiTypeInfo gene_ffi_abi_types[] GENE_MAYBE_UNUSED = {" in c
    check "{\"C/Int64\", \"int64_t\", sizeof(int64_t), GENE_ALIGNOF(int64_t)}," in c
    check "static const size_t gene_ffi_abi_types_count GENE_MAYBE_UNUSED = 22;" in c
    checkNativeSignature(c, "add64", @["int64_t", "int64_t"], "int64_t")
    checkNativeSignature(c, "scale", @["double", "double"], "double")
    check_eval("(fn add64 [x : I64 y : I64] : I64 (+ x y)) (add64 20 22)",
               "42")

  test "selected typed functions AOT emit direct typed C calls":
    let chunk = compileSource("(fn add64 [x : I64 y : I64] : I64 (+ x y)) " &
                              "(fn add64_twice [x : I64 y : I64] : I64 " &
                              "  (add64 (add64 x y) y))")
    check chunk.functions[0].aotExpr.kind != vkNil
    check chunk.functions[1].aotExpr.kind != vkNil
    check chunk.functions[0].aotFrameKind == afkTypedNative
    check not chunk.functions[0].aotFrameCanSuspend
    check "aot=c frame=typed_native" in chunk.disassemble()
    check "typed-module-aot:" in chunk.disassemble()
    check "add64 repr=I64 arity=2 frame=typed_native" in chunk.disassemble()
    let c = chunk.emitExperimentalC()
    check "typedef struct GeneNativeFrameInfo" in c
    check "typedef struct GeneAotModuleFunction" in c
    check "const char *entry_symbol;" in c
    check "static const GeneNativeFrameInfo gene_frame_add64 GENE_MAYBE_UNUSED = {\"add64\", GENE_NATIVE_FRAME_TYPED};" in c
    check "(void)&gene_frame_add64;" in c
    check "const GeneAotModuleFunction gene_aot_module[] GENE_MAYBE_UNUSED = {" in c
    check "{\"add64\", \"gene_native_add64\", \"\", \"I64\", 2, " &
      "&gene_frame_add64}," in c
    check "const size_t gene_aot_module_count GENE_MAYBE_UNUSED = 2;" in c
    checkNativeSignature(c, "add64_twice", @["int64_t", "int64_t"], "int64_t")
    check nativeFunction(c, "add64_twice").count("= gene_native_add64(") == 2
    check_eval("(fn add64 [x : I64 y : I64] : I64 (+ x y)) " &
               "(fn add64_twice [x : I64 y : I64] : I64 " &
               "  (add64 (add64 x y) y)) " &
               "(add64_twice 20 2)",
               "24")

  test "C minimum I64 literals preserve signed comparisons":
    let source = "(fn minimum [] : I64 -9223372036854775808) " &
      "(fn negative [x : I64] : I64 " &
      "  (if (< (+ x -9223372036854775808) 0) 1 else 0))"
    let generated = compileSource(source).emitExperimentalC()
    check_eval(source & " [(minimum) (negative 1)]", "[-9223372036854775808 1]")
    checkCRuns(generated & """
#include <stdio.h>
int main(void) {
  printf("%lld %lld", (long long)gene_native_minimum(),
         (long long)gene_native_negative(1));
  return 0;
}
""", "native_i64_minimum", "-9223372036854775808 1")

  test "checked C integers preserve intermediate values and source evaluation order":
    let c = compileSource("""
      (fn back [x : I64] : I64 (- (+ x 1) 1))
      (fn add [x : I64 y : I64] : I64 (+ x y))
      (fn true_zero [x : I64] : I64 (if x 1 else 2))
      (fn conditional_kind [x : I64] : I64 (if (< x 0) (== x -1) else 1))
      (fn crossed [n : I64] : I64
        (var x n) (while (< x (+ n 2)) (set x (+ x 1))) (- x n))
      (ffi/fn tick ^symbol "checked_tick" [n : C/Int64] : C/Int64)
      (fn ordered [] : I64 (- (tick 1) (tick 2)))
      (fn consume [x : I64 y : I64] : I64 x)
      (fn arguments [x : I64] : I64 (consume (+ x 1) (tick 2)))
      (ffi/struct CBox ^fields [[value C/Int64] [letter C/Char]])
      (type Box ^native {^abi CBox ^lifecycle manual ^^mutable})
      (fn before_store [box : Box?] : I64 (set box/value (tick 3)))
      (fn char_as_int [box : Box] : I64 box/letter)
      (fn float_cmp [x : F64 y : F64] : I64 (if (< x y) 1 else 2))
      (ffi/fn write64 ^symbol "checked_write64" ^out value [value : C/Int64] : C/Int)
      (fn wider_out [box : Box seed : I32] : I64
        (var slot : I32 seed)
        (let status : I64 (write64 slot))
        slot)
    """).emitExperimentalC()
    checkCRuns(c & """
#include <assert.h>
#include <string.h>
static int calls;
int64_t checked_tick(int64_t n) { calls = calls * 10 + (int)n; return n; }
int checked_write64(int64_t *value) { ++calls; *value = INT64_MAX; return 0; }
int main(void) {
  GeneNativeError error = {0}; int64_t out = -99;
  assert(gene_native_back(&error, INT64_MAX, &out) == GENE_NATIVE_OK && out == INT64_MAX);
  out = -99;
  assert(gene_native_add(&error, INT64_MAX, 1, &out) == GENE_NATIVE_TYPE_ERROR && out == -99);
  char *actual = gene_aot_int_decimal(&error.actual_int);
  assert(actual && strcmp(actual, "9223372036854775808") == 0); free(actual);
  assert(error.frame_count == 1);
  assert(gene_native_true_zero(&error, 0, &out) == GENE_NATIVE_OK && out == 1);
  assert(gene_native_conditional_kind(&error, -1, &out) == GENE_NATIVE_TYPE_ERROR && error.actual_bool);
  assert(gene_native_conditional_kind(&error, 0, &out) == GENE_NATIVE_OK && out == 1);
  assert(gene_native_crossed(&error, INT64_MAX, &out) == GENE_NATIVE_OK && out == 2);
  calls = 0;
  assert(gene_native_ordered(&error, &out) == GENE_NATIVE_OK && out == -1 && calls == 12);
  calls = 0;
  assert(gene_native_arguments(&error, INT64_MAX, &out) == GENE_NATIVE_TYPE_ERROR && calls == 2);
  assert(error.frame_count == 2 && strcmp(error.frames[0].function, "consume") == 0);
  calls = 0;
  assert(gene_native_before_store(&error, NULL, &out) == GENE_NATIVE_NULL_FIELD && calls == 3);
  assert(gene_native_float_cmp(&error, NAN, 1, &out) == GENE_NATIVE_OK && out == 2);
  CBox box = {0}; calls = 0; out = -99;
  box.letter = 'a';
  assert(gene_native_char_as_int(&error, &box, &out) == GENE_NATIVE_TYPE_ERROR);
  assert(error.actual_kind == GENE_NATIVE_CHAR && error.actual_int.small == 97);
  assert(gene_native_wider_out(&error, &box, 0, &out) == GENE_NATIVE_TYPE_ERROR);
  assert(calls == 1 && out == -99 && strcmp(error.expected, "I32") == 0);
  gene_aot_error_clear(&error);
  puts("checked native: exact, ordered, clean");
}
""", "checked_native_semantics", "checked native: exact, ordered, clean", checkedValues = false)

  test "loaded checked native errors preserve TypeFault values and native frames":
    let source = """
      (fn back ^native_entry {} [x : I64] : I64 (- (+ x 1) 1))
      (fn add ^native_entry {} [x : I64 y : I64] : I64 (+ x y))
      (fn bool_result ^native_entry {} [x : I64] : I64 (< x 0))
      (fn int ^native_entry {} [ctx : I64 result : I64 status : I64] : I64
        (+ ctx (+ result status)))
    """
    let directory = createTempDir("gene_checked_native_errors_", "")
    let path = directory / "checked.c"
    let library = directory / ("libchecked." & (when defined(macosx): "dylib" else: "so"))
    writeFile(path, compileSource(source).emitExperimentalC())
    let built = execCmdEx(quoteShell(getEnv("CC", "cc")) &
      " -std=c11 -O2 -Wall -Wextra -Werror -DGENE_AOT_DYNAMIC_ENTRIES=1 -shared -fPIC " &
      (when defined(macosx): "-undefined dynamic_lookup " else: "") &
      quoteShell(path) & " -o " & quoteShell(library))
    doAssert built.exitCode == 0, built.output
    check_eval("(let native ($aot/load " & geneString(library) & ")) " &
      "[(native/back 9223372036854775807) (native/int 1 2 3) " &
      " (try (native/add 9223372036854775807 1) catch TypeFault " &
      "   [$err/where $err/actual_value $err/trace/0/name]) " &
      " (try (native/bool_result -1) catch TypeFault [$err/actual $err/actual_value])]",
      "[9223372036854775807 6 [\"return from 'add'\" 9223372036854775808 \"add\"] [\"Bool\" true]]")
    let obsolete = directory / ("libobsolete." & (when defined(macosx): "dylib" else: "so"))
    writeFile(path, compileSource(source).emitExperimentalC().replace(
      "gene_aot_manifest_version GENE_MAYBE_UNUSED = " & $AotManifestVersion & ";",
      "gene_aot_manifest_version GENE_MAYBE_UNUSED = 1;"))
    let oldBuild = execCmdEx(quoteShell(getEnv("CC", "cc")) &
      " -std=c11 -O2 -DGENE_AOT_DYNAMIC_ENTRIES=1 -shared -fPIC " &
      (when defined(macosx): "-undefined dynamic_lookup " else: "") &
      quoteShell(path) & " -o " & quoteShell(obsolete))
    doAssert oldBuild.exitCode == 0, oldBuild.output
    check_runtime_error("($aot/load " & geneString(obsolete) & ")",
      "manifest version 1 does not match this runtime's " & $AotManifestVersion)
    removeFile(obsolete)
    removeFile(path)
    removeFile(library)
    removeDir(directory)

  test "checked native comparisons and wide literals agree with the VM":
    let source = """
      (fn lt ^native_entry {} [x : F64 y : F64] : I64 (if (< x y) 1 else 0))
      (fn le ^native_entry {} [x : F64 y : F64] : I64 (if (<= x y) 1 else 0))
      (fn gt ^native_entry {} [x : F64 y : F64] : I64 (if (> x y) 1 else 0))
      (fn ge ^native_entry {} [x : F64 y : F64] : I64 (if (>= x y) 1 else 0))
      (fn eq ^native_entry {} [x : F64 y : F64] : I64 (if (== x y) 1 else 0))
      (fn eq_int ^native_entry {} [x : I64 y : I64] : I64 (if (== x y) 1 else 0))
      (fn wide ^native_entry {} [x : I64] : I64
        (- (+ x 10000000000000000000000000000000000000000)
           10000000000000000000000000000000000000000))
      (fn wide_cmp ^native_entry {} [x : I64] : I64 (if (< x 9223372036854775808) 1 else 0))
      (fn negative ^native_entry {} [] : I64
        (- -10000000000000000000000000000000000000000
           -9999999999999999999999999999999999999999))
      (fn out_of_range ^native_entry {} [] : I64 9223372036854775808)
      (fn pos_inf ^native_entry {} [x : F64] : F64 (+ x inf))
      (fn neg_inf ^native_entry {} [x : F64] : F64 (+ x -inf))
      (fn not_a_number ^native_entry {} [x : F64] : F64 (+ x nan))
    """
    var calls: seq[string]
    for name in ["lt", "le", "gt", "ge", "eq"]:
      for pair in ["nan 1.0", "1.0 nan", "nan nan", "1.0 1.0", "-inf inf"]:
        calls.add "(" & name & " " & pair & ")"
    calls.add "(eq_int 42 42)"
    calls.add "(eq_int 42 43)"
    calls.add "(wide 9223372036854775807)"
    calls.add "(wide_cmp 9223372036854775807)"
    calls.add "(negative)"
    calls.add "(pos_inf 1.0)"
    calls.add "(neg_inf 1.0)"
    calls.add "(not_a_number 1.0)"
    let expected = run(compileSource(source & " [" & calls.join(" ") & "]"), newGlobalScope()).print()
    let generated = compileSource(source, "/checkout-a/kernels/numbers.gene").emitExperimentalC()
    check generated == compileSource(source, "/checkout-b/kernels/numbers.gene").emitExperimentalC()
    check "/checkout-a" notin generated
    let directory = createTempDir("gene_native_numeric_review_", "")
    let path = directory / "numbers.c"
    let library = directory / ("libnumbers." & (when defined(macosx): "dylib" else: "so"))
    writeFile(path, generated)
    let built = execCmdEx(quoteShell(getEnv("CC", "cc")) &
      " -std=c11 -O2 -Wall -Wextra -Werror -DGENE_AOT_DYNAMIC_ENTRIES=1 -shared -fPIC " &
      (when defined(macosx): "-undefined dynamic_lookup " else: "") &
      quoteShell(path) & " -o " & quoteShell(library))
    doAssert built.exitCode == 0, built.output
    var nativeCalls: seq[string]
    for call in calls: nativeCalls.add "(native/" & call[1 .. ^1]
    check_eval("(let native ($aot/load " & geneString(library) & ")) [" & nativeCalls.join(" ") & "]", expected)
    for body in [source & " (out_of_range)",
        "(let native ($aot/load " & geneString(library) & ")) (native/out_of_range)"]:
      check_eval("(try (do " & body & ") catch TypeFault $err/actual_value)", "9223372036854775808")
    checkCRuns(generated & """
#include <assert.h>
int main(void) {
  GeneNativeError error = {0}; int64_t value = 0; double real = 0;
  assert(gene_native_lt(&error, NAN, 1, &value) == GENE_NATIVE_OK && value == 0);
  assert(gene_native_le(&error, 1, NAN, &value) == GENE_NATIVE_OK && value == 0);
  assert(gene_native_gt(&error, NAN, NAN, &value) == GENE_NATIVE_OK && value == 0);
  assert(gene_native_ge(&error, NAN, NAN, &value) == GENE_NATIVE_OK && value == 0);
  assert(gene_native_eq(&error, NAN, NAN, &value) == GENE_NATIVE_OK && value == 0);
  assert(gene_native_wide(&error, INT64_MAX, &value) == GENE_NATIVE_OK && value == INT64_MAX);
  assert(gene_native_negative(&error, &value) == GENE_NATIVE_OK && value == -1);
  assert(gene_native_pos_inf(&error, 1, &real) == GENE_NATIVE_OK && isinf(real) && real > 0);
  assert(gene_native_neg_inf(&error, 1, &real) == GENE_NATIVE_OK && isinf(real) && real < 0);
  assert(gene_native_not_a_number(&error, 1, &real) == GENE_NATIVE_OK && isnan(real));
  assert(gene_native_out_of_range(&error, &value) == GENE_NATIVE_TYPE_ERROR);
  gene_aot_error_clear(&error);
  puts("numeric parity");
}
""", "native_numeric_review", "numeric parity", checkedValues = false)
    removeFile(path)
    removeFile(library)
    removeDir(directory)

  test "native equality uses the ordinary Gene operator and never drops FFI props":
    check_runtime_error("(= 1 1)", "undefined symbol: =")
    check_compile_error("(fn bad ^native_entry {} [x : I64] : I64 (if (= x 0) 1 else 0))",
      "requires typed_native lowering")
    check_compile_error("(ffi/fn note ^symbol \"checked_note\" [x : C/Int64] : C/Void) " &
      "(fn bad ^native_entry {} [x : I64] : I64 (note ^level 1 x) x)",
      "requires typed_native lowering")

  test "native recursion reaches a checked limit and recovers without corrupting later calls":
    let source = "(fn depth ^native_entry {} [n : I64] : I64 " &
      "(if (< n 1) 0 else (+ 1 (depth (- n 1)))))"
    check_eval(source & " (depth 100000)", "100000")
    let generated = compileSource(source).emitExperimentalC()
    checkCRuns(generated & """
#include <assert.h>
#include <string.h>
int main(void) {
  GeneNativeError error = {0}; int64_t out = -99;
  assert(gene_native_depth(&error, 100000, &out) == GENE_NATIVE_RUNTIME_ERROR);
  assert(out == -99 && strstr(error.where, "depth limit") != NULL);
  assert(error.frame_count == GENE_AOT_MAX_CALL_DEPTH + 1);
  for (int i = 0; i < 1000; ++i)
    assert(gene_native_depth(&error, 8, &out) == GENE_NATIVE_OK && out == 8);
  gene_aot_error_clear(&error);
  puts("bounded recursion");
}
""", "native_bounded_recursion", "bounded recursion", checkedValues = false)
    let directory = createTempDir("gene_native_depth_", "")
    let path = directory / "depth.c"
    let library = directory / ("libdepth." & (when defined(macosx): "dylib" else: "so"))
    writeFile(path, generated)
    let built = execCmdEx(quoteShell(getEnv("CC", "cc")) &
      " -std=c11 -O2 -DGENE_AOT_DYNAMIC_ENTRIES=1 -shared -fPIC " &
      (when defined(macosx): "-undefined dynamic_lookup " else: "") &
      quoteShell(path) & " -o " & quoteShell(library))
    doAssert built.exitCode == 0, built.output
    check_eval("(let native ($aot/load " & geneString(library) & ")) " &
      "[(try (native/depth 100000) catch RuntimeFault $err/.message) (native/depth 8)]",
      "[\"native call depth limit exceeded\" 8]")
    removeFile(path)
    removeFile(library)
    removeDir(directory)

  test "native stores reject null strings and non-null pointers before mutation":
    let source = """
      (ffi/struct CLeaf ^fields [[value C/Int64]])
      (type Leaf ^native {^abi CLeaf ^lifecycle manual})
      (ffi/struct CBox ^fields [[child (C/Ptr Leaf)] [text C/CStr]])
      (type Box ^native {^abi CBox ^lifecycle manual ^^mutable})
      (fn copy_child [dst : Box src : Box] : I64 (set dst/child src/child) 1)
      (fn copy_text [dst : Box src : Box] : I64 (set dst/text src/text) 1)
      (ffi/fn badstr ^symbol "checked_badstr" [] : C/CStr)
      (ffi/fn badptr ^symbol "checked_badptr" [] : Leaf)
      (fn store_badstr [dst : Box] : I64 (set dst/text (badstr)) 1)
      (fn store_badptr [dst : Box] : I64 (set dst/child (badptr)) 1)
    """
    checkCRuns(compileSource(source).emitExperimentalC() & """
#include <assert.h>
#include <string.h>
const char *checked_badstr(void) { return NULL; }
CLeaf *checked_badptr(void) { return NULL; }
int main(void) {
  CLeaf leaf = {1}; CBox dst = {&leaf, "kept"}; CBox src = {NULL, NULL};
  GeneNativeError error = {0}; int64_t out = -99;
  assert(gene_native_copy_child(&error, &dst, &src, &out) == GENE_NATIVE_TYPE_ERROR);
  assert(dst.child == &leaf && out == -99);
  assert(gene_native_copy_text(&error, &dst, &src, &out) == GENE_NATIVE_TYPE_ERROR);
  assert(strcmp(dst.text, "kept") == 0 && out == -99);
  assert(gene_native_store_badstr(&error, &dst, &out) == GENE_NATIVE_RUNTIME_ERROR);
  assert(strstr(error.where, "returned null C/CStr") && strcmp(dst.text, "kept") == 0);
  assert(gene_native_store_badptr(&error, &dst, &out) == GENE_NATIVE_RUNTIME_ERROR);
  assert(dst.child == &leaf);
  gene_aot_error_clear(&error);
  puts("checked null stores");
}
""", "native_null_stores", "checked null stores", checkedValues = false)

  test "the exported C support header needs no source-tree includes":
    checkCRuns(emitNativeCHeader() & """
int main(void) {
  GeneNativeError error = {0};
  gene_aot_error_clear(&error);
  puts("standalone header");
}
""", "native_exported_header", "standalone header", checkedValues = false)

  test "typed-native pointer parameters lower foreign fields to direct C loads":
    let chunk = compileSource(
      "(ffi/struct CTimespec " &
      "  ^fields [[tv_sec C/Long] [tv_nsec C/Long]]) " &
      "(type Timespec " &
      "  ^native {^abi CTimespec ^lifecycle manual ^^mutable}) " &
      "(fn seconds [t : Timespec] : I64 t/tv_sec)")
    let c = chunk.emitExperimentalC()
    checkNativeSignature(c, "seconds", @["CTimespec *"], "int64_t")
    check "->tv_sec" in nativeFunction(c, "seconds")
    check "gene_native_seconds(GeneValue" notin c

  test "a generated typed-native getter executes against a real C struct":
    let chunk = compileSource(
      "(ffi/struct CTimespec " &
      "  ^fields [[tv_sec C/Int64] [tv_nsec C/Int64]]) " &
      "(type Timespec ^native {^abi CTimespec ^lifecycle manual}) " &
      "(fn seconds [t : Timespec] : I64 t/tv_sec)")
    let harness = """
#include <stdio.h>
int main(void) {
  CTimespec value = {42, 7};
  printf("%lld\n", (long long)gene_native_seconds(&value));
  return 0;
}
"""
    checkCRuns(chunk.emitExperimentalC() & harness,
               "typed_native_direct_getter", "42")

  test "typed-native functions require a machine representation for every parameter":
    check_compile_error(
      "(ffi/struct CNode ^fields [[value C/Int64]]) " &
      "(type Node ^native {^abi CNode ^lifecycle manual}) " &
      "(fn bad [node : Node callback] : I64 node/value)",
      "typed_native function bad cannot lower its body statically")

  test "typed-native metadata remains available inside lexical child units":
    let chunk = compileSource(
      "(ffi/struct CTimespec ^fields [[tv_sec C/Long]]) " &
      "(type Timespec ^native {^abi CTimespec ^lifecycle manual}) " &
      "(ns util (fn seconds [t : Timespec] : I64 t/tv_sec))")
    let c = chunk.emitExperimentalC()
    checkNativeSignature(c, "ns0_seconds", @["CTimespec *"], "int64_t")
    check "->tv_sec" in nativeFunction(c, "ns0_seconds")
    checkCCompiles(c, "typed_native_lexical_child")

  test "a namespace-local native Type is visible to forms that precede it":
    ## A child compiler inherits the module-root compile interface, so a
    ## namespace could not see its own declarations: this function compiled
    ## with no native representation and emitted no C at all, silently and
    ## with a zero exit. The same forward reference at module level worked.
    let chunk = compileSource(
      "(ns geom " &
      "  (fn value_of [node : Node] : I64 node/value) " &
      "  (ffi/struct CNode ^fields [[value C/Int64]]) " &
      "  (type Node ^native {^abi CNode ^lifecycle manual}))")
    let c = chunk.emitExperimentalC()
    checkNativeSignature(c, "ns0_value_of", @["CNode *"], "int64_t")
    check "->value" in c
    checkCCompiles(c, "typed_native_ns_forward_ref")

  test "a nested namespace resolves its own native Type":
    let chunk = compileSource(
      "(ns outer (ns inner " &
      "  (fn deep_value [node : Node] : I64 node/value) " &
      "  (ffi/struct CNode ^fields [[value C/Int64]]) " &
      "  (type Node ^native {^abi CNode ^lifecycle manual})))")
    let c = chunk.emitExperimentalC()
    check "->value" in c
    checkCCompiles(c, "typed_native_nested_ns")

  test "a private namespace still resolves its own native Type":
    ## A private namespace is absent from the parent interface, so this path
    ## builds one at the namespace's own path — identities stay qualified.
    let chunk = compileSource(
      "(ns geom ^^private " &
      "  (fn value_of [node : Node] : I64 node/value) " &
      "  (ffi/struct CNode ^fields [[value C/Int64]]) " &
      "  (type Node ^native {^abi CNode ^lifecycle manual}))")
    let c = chunk.emitExperimentalC()
    check "->value" in c
    checkCCompiles(c, "typed_native_private_ns")

  test "typed-native mutable fields lower stores without dynamic helpers":
    let chunk = compileSource(
      "(ffi/struct CTimespec " &
      "  ^fields [[tv_sec C/Int64] [tv_nsec C/Int64]]) " &
      "(type Timespec " &
      "  ^native {^abi CTimespec ^lifecycle manual ^^mutable}) " &
      "(fn set_seconds [t : Timespec value : I64] : I64 " &
      "  (do (set t/tv_sec value) value))")
    let c = chunk.emitExperimentalC()
    checkNativeSignature(c, "set_seconds", @["CTimespec *", "int64_t"], "int64_t")
    check "->tv_sec =" in nativeFunction(c, "set_seconds")
    check "gene_aot_require_i64" in nativeFunction(c, "set_seconds")

  test "typed-native stores reject narrowing ABI conversions":
    check_compile_error(
      "(ffi/struct CByte ^fields [[value C/UInt8]]) " &
      "(type BytePtr " &
      "  ^native {^abi CByte ^lifecycle manual ^^mutable}) " &
      "(fn set_byte [p : BytePtr value : I64] : I64 " &
      "  (set p/value value))",
      "typed_native function set_byte cannot lower its body statically")

  test "a typed-native body is a sequence, not a single form":
    ## An ordinary Gene body is a sequence of forms. Requiring exactly one here
    ## meant every multi-statement typed-native function had to be wrapped in
    ## an explicit `(do ...)`, which nothing else in the language asks for.
    let c = compileSource(
      "(ffi/struct CNode ^fields [[value C/Int64]]) " &
      "(type Node ^native {^abi CNode ^lifecycle manual}) " &
      "(fn wrapped [n : Node] : I64 (do (let v : I64 n/value) v)) " &
      "(fn bare [n : Node] : I64 (let v : I64 n/value) v)").emitExperimentalC()
    for fn in ["wrapped", "bare"]:
      let body = nativeFunction(c, fn)
      check "->value" in body
      check "gene_aot_require_i64" in body
    checkCRuns(c & "\nint main(void) { CNode n = {42}; printf(\"%lld %lld\", (long long)gene_native_wrapped(&n), (long long)gene_native_bare(&n)); }",
      "native_body_sequence", "42 42")

  test "Str crosses typed-native edges as a borrowed const char *":
    ## A boundary representation like `I32`: it crosses edges and is passed on,
    ## but is never computed with. A `Str` argument owns the storage, so the
    ## pointer is valid for the call and must not be retained.
    let chunk = compileSource(
      "(ffi/fn puts_len ^symbol \"puts_len\" [s : C/CStr] : C/Int64) " &
      "(ffi/struct CBox ^fields [[n C/Int64]]) " &
      "(type Box ^native {^abi CBox ^lifecycle manual}) " &
      "(fn measure [b : Box s : Str] : I64 (puts_len s)) " &
      "(fn literal [b : Box] : I64 (puts_len \"hello\"))")
    let c = chunk.emitExperimentalC()
    check "extern int64_t GENE_FFI_CDECL puts_len(const char * s);" in c
    checkNativeSignature(c, "measure", @["CBox *", "const char *"], "int64_t")
    check "puts_len(" in nativeFunction(c, "measure")
    check "puts_len(" in nativeFunction(c, "literal")
    check "\"hello\"" in nativeFunction(c, "literal")
    let harness = """
#include <stdio.h>
#include <string.h>
int64_t puts_len(const char *s) { return (int64_t)strlen(s); }
int main(void) {
  CBox b; b.n = 0;
  printf("%lld %lld\n", (long long)gene_native_measure(&b, "abcd"),
         (long long)gene_native_literal(&b));
  return 0;
}
"""
    checkCRuns(c & harness, "typed_native_cstr", "4 5")

  test "^out passes an argument by address and writes through it":
    ## Proposal §6.3.1. `^out` is metadata: the parameter keeps its value type,
    ## and the marker is what adds an indirection to the declaration and passes
    ## an address at the call.
    let chunk = compileSource(
      "(ffi/struct CDb ^fields [[tag C/Int64]]) " &
      "(type Db ^native {^abi CDb ^lifecycle manual}) " &
      "(ffi/fn db_clone ^symbol \"db_clone\" ^out dst " &
      "  [src : Db dst : Db?] : C/Int) " &
      "(fn clone_it [src : Db seed : Db?] : Db? " &
      "  (do " &
      "    (var slot : Db? seed) " &
      "    (let rc : I64 (db_clone src slot)) " &
      "    (if (== rc 0) slot else nil)))")
    let c = chunk.emitExperimentalC()
    check "extern int GENE_FFI_CDECL db_clone(CDb * src, CDb ** dst);" in c
    check "= gene_aot_int((int64_t)(db_clone(" in nativeFunction(c, "clone_it")
    check "NULL" in nativeFunction(c, "clone_it")
    let harness = """
#include <stdio.h>
static CDb pool;
int db_clone(CDb *src, CDb **dst) {
  if (src == NULL) return 1;
  pool.tag = src->tag + 100;
  *dst = &pool;
  return 0;
}
#undef gene_native_clone_it
int main(void) {
  CDb src; src.tag = 7;
  GeneNativeError error = {0};
  CDb *got = NULL;
  if (gene_native_clone_it(&error, &src, NULL, &got) != GENE_NATIVE_OK) return 2;
  CDb *unchanged = got;
  GeneNativeStatus status = gene_native_clone_it(&error, NULL, NULL, &unchanged);
  printf("%lld %s\n", got ? (long long)got->tag : -1,
         status == GENE_NATIVE_TYPE_ERROR && unchanged == got ? "checked" : "wrong");
  gene_aot_error_clear(&error);
  return 0;
}
"""
    checkCRuns(c & harness, "typed_native_out_param", "107 checked")

  test "several ^out parameters need no product result":
    ## Each out is written through its own slot, so nothing has to be returned
    ## together — which matters because a typed-native call yields exactly one
    ## machine value and `(Tuple A B)` is a boxed Gene list.
    let c = compileSource(
      "(ffi/struct CDb ^fields [[tag C/Int64]]) " &
      "(type Db ^native {^abi CDb ^lifecycle manual}) " &
      "(ffi/fn db_split ^symbol \"db_split\" ^out [a b] " &
      "  [src : Db a : Db? b : Db?] : C/Int) " &
      "(fn split_it [src : Db] : Db? " &
      "  (do " &
      "    (var first : Db? nil) " &
      "    (var second : Db? nil) " &
      "    (let rc : I64 (db_split src first second)) " &
      "    (if (== rc 0) second else nil)))").emitExperimentalC()
    check "extern int GENE_FFI_CDECL db_split(CDb * src, CDb ** a, CDb ** b);" in c
    check "db_split(" in c
    checkCCompiles(c, "typed_native_multi_out")

  test "an ^out argument must be a mutable local":
    ## The callee writes through it, so it needs an address the emitter can
    ## take and a binding the Gene caller can observe afterwards.
    let base =
      "(ffi/struct CDb ^fields [[tag C/Int64]]) " &
      "(type Db ^native {^abi CDb ^lifecycle manual}) " &
      "(ffi/fn db_clone ^symbol \"db_clone\" ^out dst " &
      "  [src : Db dst : Db?] : C/Int) "
    # An immutable binding cannot be written through.
    check_compile_error(base &
      "(fn bad [src : Db seed : Db?] : I64 " &
      "  (do (let slot : Db? seed) (db_clone src slot)))",
      "typed_native function bad cannot lower its body statically")
    # A parameter would not be visible to the Gene caller.
    check_compile_error(base &
      "(fn bad2 [src : Db] : I64 (db_clone src src))",
      "typed_native function bad2 cannot lower its body statically")

  test "^out must name a declared parameter":
    check_compile_error(
      "(ffi/fn oops ^symbol \"oops\" ^out nope [a : C/Int64] : C/Int)",
      "^out names a parameter that does not exist: nope")

  test "an ^out function has no dynamic entry wrapper yet":
    ## There is no incoming value for an out slot and nowhere to surface what
    ## the callee wrote, so the dynamic wrapper reports unsupported rather than
    ## marshalling the slot as an ordinary argument.
    let c = compileSource(
      "(ffi/struct CDb ^fields [[tag C/Int64]]) " &
      "(type Db ^native {^abi CDb ^lifecycle manual}) " &
      "(ffi/fn db_clone ^symbol \"db_clone\" ^out dst " &
      "  [src : Db dst : Db?] : C/Int)").emitExperimentalC()
    check "GeneStatus gene_ffi_db_clone" in c
    check "return GENE_FFI_WRAPPER_UNIMPLEMENTED;" in c

  test "I32 crosses typed-native edges and widens into I64":
    ## `I32` already existed as a range-checked runtime annotation; this is the
    ## machine representation for it, so a C `int` parameter is expressible
    ## without a widening shim.
    let chunk = compileSource(
      "(ffi/struct CNode ^fields [[small C/Int32] [big C/Int64]]) " &
      "(type Node ^native {^abi CNode ^lifecycle manual}) " &
      "(ffi/fn take_int ^symbol \"take_int\" " &
      "  [n : Node col : C/Int] : C/Int64) " &
      "(fn read_small [n : Node] : I32 n/small) " &
      "(fn widened [n : Node] : I64 n/small) " &
      "(fn pass_through [n : Node col : I32] : I64 (take_int n col))")
    let c = chunk.emitExperimentalC()
    checkNativeSignature(c, "read_small", @["CNode *"], "int32_t")
    checkNativeSignature(c, "widened", @["CNode *"], "int64_t")
    checkNativeSignature(c, "pass_through", @["CNode *", "int32_t"], "int64_t")
    check "take_int(" in nativeFunction(c, "pass_through")
    checkCCompiles(c, "typed_native_i32")

  test "arithmetic never produces an I32":
    ## Gene's `I32` is a range-checked Int — the interpreter rejects a return
    ## outside 32 bits — while C `int32_t` arithmetic wraps silently. Keeping
    ## `I32` to edges and computing in I64 is what stops compiled and
    ## interpreted code from disagreeing.
    check_compile_error(
      "(ffi/struct CNode ^fields [[small C/Int32]]) " &
      "(type Node ^native {^abi CNode ^lifecycle manual}) " &
      "(fn wraps [n : Node] : I32 (+ n/small 1))",
      "typed_native function wraps cannot lower its body statically")
    # The same arithmetic is fine once it produces the wider representation.
    check "gene_aot_int_add" in compileSource(
      "(ffi/struct CNode ^fields [[small C/Int32]]) " &
      "(type Node ^native {^abi CNode ^lifecycle manual}) " &
      "(fn computed [n : Node] : I64 (+ n/small 1))").emitExperimentalC()

  test "an I64 does not narrow into an I32 edge":
    ## Narrowing would need a runtime check, and a typed-native body has no
    ## error path to report one.
    check_compile_error(
      "(ffi/struct CNode ^fields [[small C/Int32]]) " &
      "(type Node ^native {^abi CNode ^lifecycle manual}) " &
      "(ffi/fn take_int ^symbol \"take_int\" [n : Node col : C/Int] : C/Int64) " &
      "(fn bad [n : Node col : I64] : I64 (take_int n col))",
      "typed_native function bad cannot lower its body statically")

  test "typed-native bodies compute with arithmetic, comparison and if":
    ## The emitter always rendered these; analysis had no case for them, so a
    ## native-pointer function that computed anything at all was rejected.
    let chunk = compileSource(
      "(ffi/struct CPoint ^fields [[x C/Int64] [y C/Int64]]) " &
      "(type Point ^native {^abi CPoint ^lifecycle manual}) " &
      "(fn area [p : Point] : I64 (* p/x p/y)) " &
      "(fn shifted [p : Point] : I64 (+ p/x 1)) " &
      "(fn larger [p : Point] : I64 (if (< p/x p/y) p/y else p/x)) " &
      "(fn nested [p : Point] : I64 (+ (* p/x p/x) (* p/y p/y)))")
    let c = chunk.emitExperimentalC()
    check "gene_aot_int_mul" in nativeFunction(c, "area")
    check "gene_aot_int_add" in nativeFunction(c, "shifted")
    check "gene_aot_int_compare" in nativeFunction(c, "larger")
    check nativeFunction(c, "nested").count("!gene_aot_int_mul(") == 2
    let harness = """
#include <stdio.h>
int main(void) {
  CPoint p; p.x = 3; p.y = 4;
  printf("%lld %lld %lld %lld\n", (long long)gene_native_area(&p),
         (long long)gene_native_shifted(&p), (long long)gene_native_larger(&p),
         (long long)gene_native_nested(&p));
  return 0;
}
"""
    checkCRuns(c & harness, "typed_native_arithmetic", "12 4 4 25")

  test "typed-native bodies loop with while and block-scoped locals":
    ## `while` and a statement-position `do` complete the subset enough to keep
    ## a whole loop in Gene. A local declared inside the block leaves scope with
    ## it, matching the C block, but its representation is still recorded for
    ## emission.
    let chunk = compileSource(
      "(ffi/struct CPoint ^fields [[x C/Int64] [y C/Int64]]) " &
      "(type Point ^native {^abi CPoint ^lifecycle manual}) " &
      "(fn scaled_sum [p : Point n : I64] : I64 " &
      "  (do " &
      "    (var acc : I64 0) " &
      "    (var i : I64 0) " &
      "    (while (< i n) " &
      "      (do (let step : I64 (* p/x p/y)) (set acc (+ acc step))) " &
      "      (set i (+ i 1))) " &
      "    acc))")
    let c = chunk.emitExperimentalC()
    check "while (true) {" in nativeFunction(c, "scaled_sum")
    check "gene_aot_int_mul" in nativeFunction(c, "scaled_sum")
    check "gene_aot_int_add" in nativeFunction(c, "scaled_sum")
    let harness = """
#include <stdio.h>
int main(void) {
  CPoint p; p.x = 3; p.y = 4;
  printf("%lld\n", (long long)gene_native_scaled_sum(&p, 5));
  return 0;
}
"""
    checkCRuns(c & harness, "typed_native_while", "60")

  test "a typed-native loop cannot use a local after its block ends":
    ## The out-of-scope marking is what keeps analysis honest here; without it
    ## the emitter would place the declaration inside the C block and the
    ## reference outside it.
    check_compile_error(
      "(ffi/struct CPoint ^fields [[x C/Int64] [y C/Int64]]) " &
      "(type Point ^native {^abi CPoint ^lifecycle manual}) " &
      "(fn bad [p : Point n : I64] : I64 " &
      "  (do " &
      "    (var i : I64 0) " &
      "    (while (< i n) " &
      "      (do (let step : I64 p/x)) " &
      "      (set i (+ i 1))) " &
      "    step))",
      "typed_native function bad cannot lower its body statically")

  test "typed-native if arms must share the result representation":
    ## A C ternary has one type and there is no boxing available to reconcile
    ## two, so a pointer arm cannot join a scalar one.
    check_compile_error(
      "(ffi/struct CPoint ^fields [[x C/Int64] [y C/Int64]]) " &
      "(type Point ^native {^abi CPoint ^lifecycle manual}) " &
      "(fn bad [p : Point] : I64 (if (< p/x p/y) p else p/x))",
      "typed_native function bad cannot lower its body statically")

  test "typed-native paths reject operations that require runtime dispatch":
    check_compile_error(
      "(ffi/struct CTimespec ^fields [[tv_sec C/Long]]) " &
      "(type Timespec " &
      "  ^native {^abi CTimespec ^lifecycle manual ^^mutable}) " &
      "(fn bad [t : Timespec] : I64 (t .missing))",
      "typed_native function bad cannot lower its body statically")

  test "typed-native sends specialize a visible impl for a concrete receiver":
    let chunk = compileSource(
      "(protocol ReadValue (message read_value [] : I64)) " &
      "(ffi/struct CNode ^fields [[value C/Int64]]) " &
      "(type Node ^native {^abi CNode ^lifecycle manual}) " &
      "(impl ReadValue for Node " &
      "  (message read_value [] : I64 self/value)) " &
      "(fn read [node : Node] : I64 (node .ReadValue:read_value))")
    let c = chunk.emitExperimentalC()
    check chunk.directProtocolCalls.len == 1
    check chunk.directProtocolCalls[0].messageName == "read_value"
    check chunk.directProtocolCalls[0].protocolExpr.print() == "ReadValue"
    check chunk.directProtocolCalls[0].receiverExpr.print() == "Node"
    checkNativeSignature(c, "impl_0_read_value", @["CNode *"], "int64_t")
    check "->value" in nativeFunction(c, "impl_0_read_value")
    check "= gene_native_impl_0_read_value(" in nativeFunction(c, "read")
    checkCCompiles(c, "typed_native_specialized_send")

  test "typed-native dispatch requires an explicit dot send":
    check_compile_error(
      "(protocol ReadValue (message read_value [] : I64)) " &
      "(ffi/struct CNode ^fields [[value C/Int64]]) " &
      "(type Node ^native {^abi CNode ^lifecycle manual}) " &
      "(impl ReadValue for Node (message read_value [] : I64 self/value)) " &
      "(fn read [node : Node] : I64 (ReadValue:read_value node))",
      "typed_native function read cannot lower its body statically")

  test "two slot-compiled chunks cannot silently share one scope":
    ## Each slot layout numbers its locals from zero, so a second such chunk
    ## in the same scope read the resident layout's slot 0: `join` resolved to
    ## whatever the first chunk bound, failing later as "value is not callable:
    ## vkInt". Refuse the layout collision instead of misbinding.
    let scope = newGlobalScope()
    discard run(compileSource("(var q 1)"), scope)
    var raised = false
    try:
      discard run(compileSource("(import $str/[join]) (join [\"a\"] \",\")"),
                  scope)
    except CatchableError as e:
      raised = true
      check "cannot run a second slot-compiled chunk" in e.msg
    check raised

  test "name-bound chunks accumulate in one scope":
    ## The supported way to run several sources against one scope. Unlike
    ## compileEvalSource this keeps ambient import authority.
    let scope = newGlobalScope()
    discard run(compileSource("(var q 1)", useLocalSlots = false), scope)
    check run(compileSource("(import $str/[join]) (join [\"a\" \"b\"] \",\")",
                            useLocalSlots = false), scope).strVal == "a,b"
    check run(compileSource("q", useLocalSlots = false), scope).intVal == 1

  test "Gene calls a natively compiled function through an AOT library":
    ## The §6.4 dynamic boundary, end to end: compile a function to C, build it
    ## as a shared library, load it, and call it from ordinary Gene code. The
    ## library resolves gene_ffi_* from this test binary's dynamic symbol
    ## table, which is why aot_runtime is imported above.
    let chunk = compileSource(
      "(fn triple ^native_entry {} [x : I64] : I64 (* x 3))")
    let c = chunk.emitExperimentalC()
    check "GeneStatus gene_entry_triple(" in c
    check "const GeneAotModuleFunction gene_aot_module[]" in c

    let sourcePath = getTempDir() / "gene_aot_roundtrip.c"
    const libExt = when defined(macosx): ".dylib"
                   elif defined(windows): ".dll"
                   else: ".so"
    let libPath = getTempDir() / ("libgene_aot_roundtrip" & libExt)
    writeFile(sourcePath, c)
    defer:
      if fileExists(sourcePath): removeFile(sourcePath)
      if fileExists(libPath): removeFile(libPath)
    let built = execCmdEx(
      quoteShell(getEnv("CC", "cc")) &
        " -std=c11 -O2 -DGENE_AOT_DYNAMIC_ENTRIES=1 -shared -fPIC " &
        (when defined(macosx): "-undefined dynamic_lookup " else: "") &
        quoteShell(sourcePath) & " -o " & quoteShell(libPath))
    checkpoint built.output
    check built.exitCode == 0
    if built.exitCode == 0:
      let scope = newGlobalScope()
      check run(compileSource(
        "(import $aot/[load]) " &
        "(var native (load " & geneString(libPath) & ")) " &
        "(native/triple 14)"), scope).intVal == 42

  test "AOT ffi wrappers marshal strings, bools and sized integers":
    ## Generated ffi/fn wrappers share the entry signature, so `aot/load` binds
    ## them too and a foreign call goes through compiled marshalling code.
    ## Every integral C parameter narrows from Gene's 64-bit Int, so the range
    ## check is a correctness condition, not a nicety.
    let src =
      "(ffi/fn shout ^symbol \"shout\" [s : C/CStr] : C/Int) " &
      "(ffi/fn clamp_byte ^symbol \"clamp_byte\" [b : C/Int8] : C/Int8) " &
      "(ffi/fn flip ^symbol \"flip\" [b : C/Bool] : C/Bool) " &
      "(ffi/fn total ^symbol \"total\" [a : C/UInt32 b : C/Size] : C/Size)"
    let impl = """
#include <string.h>
int shout(const char *s) { return (int)strlen(s); }
int8_t clamp_byte(int8_t b) { return b; }
bool flip(bool b) { return !b; }
size_t total(uint32_t a, size_t b) { return (size_t)a + b; }
"""
    const libExt = when defined(macosx): ".dylib"
                   elif defined(windows): ".dll"
                   else: ".so"
    let sourcePath = getTempDir() / "gene_aot_marshal.c"
    let libPath = getTempDir() / ("libgene_aot_marshal" & libExt)
    writeFile(sourcePath, compileSource(src).emitExperimentalC() & impl)
    defer:
      if fileExists(sourcePath): removeFile(sourcePath)
      if fileExists(libPath): removeFile(libPath)
    let built = execCmdEx(
      quoteShell(getEnv("CC", "cc")) &
        " -std=c11 -O2 -DGENE_AOT_DYNAMIC_ENTRIES=1 -shared -fPIC " &
        (when defined(macosx): "-undefined dynamic_lookup " else: "") &
        quoteShell(sourcePath) & " -o " & quoteShell(libPath))
    checkpoint built.output
    check built.exitCode == 0
    if built.exitCode == 0:
      let prelude = "(import $aot/[load]) " &
        "(var n (load " & geneString(libPath) & ")) "
      proc runAot(program: string): Value =
        run(compileSource(prelude & program), newGlobalScope())
      check runAot("(n/shout \"hello\")").intVal == 5
      check runAot("(n/clamp_byte 127)").intVal == 127
      check runAot("(n/flip false)").boolVal
      check runAot("(n/total 40 2)").intVal == 42

      # Narrowing must fail rather than truncate: 200 as int8 is -56. The
      # messages are the dynamic FFI converters' own, because the compiled
      # wrapper now calls those converters rather than a parallel set.
      check_runtime_error(prelude & "(n/clamp_byte 200)",
                          "is out of C/Int8 range")
      check_runtime_error(prelude & "(n/total -1 2)", "is out of C/UInt32 range")
      check_runtime_error(prelude & "(n/shout 42)", "expected Str")
      check_runtime_error(prelude & "(n/flip 1)", "expected C/Bool")

  test "compiled FFI wrappers marshal identically to the dynamic FFI path":
    ## The parity contract for the whole `gene_ffi_arg_*` / `gene_ffi_result_*`
    ## seam. Every supported ABI label is driven through *both* paths over one
    ## corpus, and the two must agree on the accept/reject decision and on the
    ## resulting Gene value. A compiled wrapper that accepts what the
    ## interpreter rejects — or returns a different type — is the divergence
    ## class this backend has already paid for twice.
    ##
    ## One shared library serves both: `aot/load` binds its generated wrappers,
    ## while `ffi/open` + `ffi/bind` reach the same raw symbols dynamically.
    const parityLabels = [
      ("int8", "C/Int8"), ("uint8", "C/UInt8"), ("int16", "C/Int16"),
      ("uint16", "C/UInt16"), ("int32", "C/Int32"), ("uint32", "C/UInt32"),
      ("int64", "C/Int64"), ("uint64", "C/UInt64"), ("char", "C/Char"),
      ("uchar", "C/UChar"), ("short", "C/Short"), ("ushort", "C/UShort"),
      ("cint", "C/Int"), ("cuint", "C/UInt"), ("clong", "C/Long"),
      ("culong", "C/ULong"), ("csize", "C/Size"), ("cptrdiff", "C/PtrDiff"),
      ("cfloat", "C/Float"), ("cdouble", "C/Double"), ("cbool", "C/Bool"),
      ("cstr", "C/CStr")
    ]
    const cTypeFor = {
      "C/Int8": "int8_t", "C/UInt8": "uint8_t", "C/Int16": "int16_t",
      "C/UInt16": "uint16_t", "C/Int32": "int32_t", "C/UInt32": "uint32_t",
      "C/Int64": "int64_t", "C/UInt64": "uint64_t", "C/Char": "char",
      "C/UChar": "unsigned char", "C/Short": "short",
      "C/UShort": "unsigned short", "C/Int": "int", "C/UInt": "unsigned int",
      "C/Long": "long", "C/ULong": "unsigned long", "C/Size": "size_t",
      "C/PtrDiff": "ptrdiff_t", "C/Float": "float", "C/Double": "double",
      "C/Bool": "bool", "C/CStr": "const char *"
    }.toTable

    ## Every label sees a wrong-kind value, a `nil`, and the values that used to
    ## expose a divergence: an Int for a float label, an out-of-f32-range
    ## double, a Char for the char labels, and 2^64-1 for the wide unsigned
    ## ones. `id_*` returns its argument, so the result converter is exercised
    ## by the same call.
    proc corpusFor(label: string): seq[string] =
      result = @["nil", "\"text\"", "true", "1.5", "'A'", "0", "1"]
      case label
      of "C/Int8", "C/Char": result.add @["127", "-128", "128", "-129"]
      of "C/UInt8", "C/UChar": result.add @["255", "256", "-1"]
      of "C/Int16", "C/Short": result.add @["32767", "-32768", "32768"]
      of "C/UInt16", "C/UShort": result.add @["65535", "65536", "-1"]
      of "C/Int32", "C/Int": result.add @["2147483647", "-2147483648",
                                          "2147483648"]
      of "C/UInt32", "C/UInt": result.add @["4294967295", "4294967296", "-1"]
      of "C/Int64", "C/Long", "C/PtrDiff":
        result.add @["9223372036854775807", "-9223372036854775808",
                     "9223372036854775808"]
      of "C/UInt64", "C/ULong", "C/Size":
        result.add @["9223372036854775807", "9223372036854775808",
                     "18446744073709551615", "18446744073709551616", "-1"]
      of "C/Float": result.add @["3.5", "1e300", "-1e300"]
      of "C/Double": result.add @["3.5", "1e300"]
      of "C/Bool": result.add @["false"]
      of "C/CStr": result.add @["\"\"", "\"a\\u0000b\""]
      else: discard

    var decls: seq[string]
    var impl = "#include <stdbool.h>\n#include <stddef.h>\n" &
      "#include <stdint.h>\n"
    for (suffix, label) in parityLabels:
      let cType = cTypeFor[label]
      decls.add "(ffi/fn id_" & suffix & " ^symbol \"id_" & suffix &
        "\" [x : " & label & "] : " & label & ") "
      impl.add cType & " id_" & suffix & "(" & cType & " x) { return x; }\n"

    const libExt = when defined(macosx): ".dylib"
                   elif defined(windows): ".dll"
                   else: ".so"
    let sourcePath = getTempDir() / "gene_ffi_parity.c"
    let libPath = getTempDir() / ("libgene_ffi_parity" & libExt)
    writeFile(sourcePath,
              compileSource(decls.join()).emitExperimentalC() & impl)
    defer:
      if fileExists(sourcePath): removeFile(sourcePath)
      if fileExists(libPath): removeFile(libPath)
    let built = execCmdEx(
      quoteShell(getEnv("CC", "cc")) &
        " -std=c11 -O2 -DGENE_AOT_DYNAMIC_ENTRIES=1 -shared -fPIC " &
        (when defined(macosx): "-undefined dynamic_lookup " else: "") &
        quoteShell(sourcePath) & " -o " & quoteShell(libPath))
    checkpoint built.output
    check built.exitCode == 0
    if built.exitCode == 0:
      ## Outcome, not message: both paths now share one converter, but they
      ## label the argument differently ("FFI argument 0 for 'f'" versus
      ## "native entry argument 'x'"), so the comparable part is whether the
      ## call succeeded and what it produced.
      proc outcome(program: string): string =
        let scope = newGlobalScope()
        try:
          run(compileSource(program), scope).print()
        except CatchableError:
          "<rejected>"

      var compared = 0
      for (suffix, label) in parityLabels:
        let aotPrelude = "(import $aot/[load]) " &
          "(var n (load " & geneString(libPath) & ")) "
        let dynPrelude = "(var lib ($ffi/open " &
          geneString(libPath) & ")) " &
          "(var f ($ffi/bind lib \"id_" & suffix & "\" [" & label & "] " &
          label & ")) "
        for value in corpusFor(label):
          let viaAot = outcome(aotPrelude & "(n/id_" & suffix & " " & value & ")")
          let viaDyn = outcome(dynPrelude & "(f " & value & ")")
          checkpoint label & " <- " & value &
            " : aot=" & viaAot & " dynamic=" & viaDyn
          check viaAot == viaDyn
          inc compared
      check compared > 200

  test "compiled FFI wrappers enforce the pointer contract":
    ## `argPointer` used to accept any live `CPtr`, so a pointer to an unrelated
    ## native type reached C code that dereferences it as something else. The
    ## declared label was already being passed and spent only on an error
    ## message. Pointee identity, nullability and closed state are all checked
    ## now, and each is compared against the dynamic path rather than asserted
    ## on its own.
    let src =
      "(ffi/fn make_a ^symbol \"make_a\" [] : (C/Ptr CA)) " &
      "(ffi/fn make_b ^symbol \"make_b\" [] : (C/Ptr CB)) " &
      "(ffi/fn make_owned_a ^symbol \"make_a\" ^release \"free_a\" " &
      "  [] : (C/OwnedPtr CA)) " &
      "(ffi/fn take_a ^symbol \"take_a\" [p : (C/Ptr CA)] : C/Int64) " &
      "(ffi/fn take_a_opt ^symbol \"take_a_opt\" " &
      "  [p : (C/NullablePtr CA)] : C/Int64) "
    ## The externs the backend emits for a pointee that is not a declared
    ## `ffi/struct` are `void *`, so the implementations match that shape. The
    ## contract under test is the Gene-level pointee identity, which is exactly
    ## the distinction C is not making here.
    let impl = """
#include <stdlib.h>
typedef struct CA { int64_t tag; } CA;
typedef struct CB { int64_t tag; } CB;
void *make_a(void) { CA *p = malloc(sizeof *p); p->tag = 1; return p; }
void *make_b(void) { CB *p = malloc(sizeof *p); p->tag = 2; return p; }
int64_t take_a(void *p) { return ((CA *)p)->tag; }
int64_t take_a_opt(void *p) { return p ? ((CA *)p)->tag : -1; }
void free_a(void *p) { free(p); }
"""
    const libExt = when defined(macosx): ".dylib"
                   elif defined(windows): ".dll"
                   else: ".so"
    let sourcePath = getTempDir() / "gene_ffi_ptr_contract.c"
    let libPath = getTempDir() / ("libgene_ffi_ptr_contract" & libExt)
    writeFile(sourcePath, compileSource(src).emitExperimentalC() & impl)
    defer:
      if fileExists(sourcePath): removeFile(sourcePath)
      if fileExists(libPath): removeFile(libPath)
    let built = execCmdEx(
      quoteShell(getEnv("CC", "cc")) &
        " -std=c11 -O2 -DGENE_AOT_DYNAMIC_ENTRIES=1 -shared -fPIC " &
        (when defined(macosx): "-undefined dynamic_lookup " else: "") &
        quoteShell(sourcePath) & " -o " & quoteShell(libPath))
    checkpoint built.output
    check built.exitCode == 0
    if built.exitCode == 0:
      let prelude = "(import $aot/[load]) " &
        "(var n (load " & geneString(libPath) & ")) "
      proc runAot(program: string): Value =
        run(compileSource(prelude & program), newGlobalScope())

      # A matching pointer still works, and a nullable parameter still takes nil.
      check runAot("(n/take_a (n/make_a))").intVal == 1
      check runAot("(n/take_a_opt nil)").intVal == -1

      # The finding: a CB where a CA is declared. Same machine representation,
      # different layout, and previously accepted.
      check_runtime_error(prelude & "(n/take_a (n/make_b))", "expected")
      # nil into a non-nullable pointer parameter.
      check_runtime_error(prelude & "(n/take_a nil)", "expected")
      # A closed pointer must not be resurrected through the compiled wrapper.
      check_runtime_error(
        prelude & "(var p (n/make_owned_a)) ($C/close p) (n/take_a p)",
        "expected")

  test "a compiled Buffer argument is written back, a C/Slice is not":
    ## `C/Slice` and `Buffer` shared one emitter kind and one helper, which
    ## returned only a view. A Buffer's storage is marshalled rather than
    ## borrowed, so a view alone dangles the moment the helper returns and the
    ## callee's writes are discarded. The Buffer path now takes a
    ## context-owned lease and copies back at an explicit finalize.
    ##
    ## This asserts the mutation arrives in Gene — emitting a finalize call is
    ## not the same as performing the copy-back.
    let src =
      "(ffi/fn fill ^symbol \"fill\" [b : (Buffer C/UInt8)] : C/Int64) " &
      "(ffi/fn total ^symbol \"total\" [s : (C/Slice C/UInt8)] : C/Int64) "
    let impl = """
int64_t fill(void *data, size_t len) {
  unsigned char *b = (unsigned char *)data;
  for (size_t i = 0; i < len; i++) b[i] = (unsigned char)(i + 100);
  return (int64_t)len;
}
int64_t total(const void *data, size_t len) {
  const unsigned char *b = (const unsigned char *)data;
  int64_t sum = 0;
  for (size_t i = 0; i < len; i++) sum += b[i];
  return sum;
}
"""
    let c = compileSource(src).emitExperimentalC()
    ## A Buffer parameter is by construction an out-parameter, so the callee
    ## must not see it as const.
    check "extern int64_t GENE_FFI_CDECL fill(void * b, size_t b_len);" in c
    check "extern int64_t GENE_FFI_CDECL total(const void * s, size_t s_len);" in c
    check "gene_ffi_arg_slice(ctx, call, 0, \"s\"" in c
    check "GeneFfiBufferLease b_lease;" in c
    check "gene_ffi_buffer_finalize(ctx, b_lease);" in c

    const libExt = when defined(macosx): ".dylib"
                   elif defined(windows): ".dll"
                   else: ".so"
    let sourcePath = getTempDir() / "gene_ffi_buffer.c"
    let libPath = getTempDir() / ("libgene_ffi_buffer" & libExt)
    writeFile(sourcePath, c & impl)
    defer:
      if fileExists(sourcePath): removeFile(sourcePath)
      if fileExists(libPath): removeFile(libPath)
    let built = execCmdEx(
      quoteShell(getEnv("CC", "cc")) &
        " -std=c11 -O2 -Werror -DGENE_AOT_DYNAMIC_ENTRIES=1 -shared -fPIC " &
        (when defined(macosx): "-undefined dynamic_lookup " else: "") &
        quoteShell(sourcePath) & " -o " & quoteShell(libPath))
    checkpoint built.output
    check built.exitCode == 0
    if built.exitCode == 0:
      let prelude = "(import $aot/[load]) " &
        "(var n (load " & geneString(libPath) & ")) "
      proc runAot(program: string): Value =
        run(compileSource(prelude & program), newGlobalScope())

      # The copy-back test: the C callee's writes must be visible in Gene.
      check runAot(
        "(var b ($buffer C/UInt8 [0 0 0])) (n/fill b) " &
        "[(b .get 0) (b .get 1) (b .get 2)]").print() == "[100 101 102]"
      ## `total` is not called at runtime: nothing in Gene constructs a
      ## `C/Slice` — they only ever arrive from C — so the slice parameter path
      ## has no reachable caller to drive. Its separation from Buffer is covered
      ## by the emission checks above (`gene_ffi_arg_slice`, `const void *`, and
      ## no lease or finalize).
      # A Str is not a Buffer. It used to be accepted here and rejected by the
      # interpreter for the same declaration.
      check_runtime_error(prelude & "(n/fill \"abc\")", "expected")
      check_runtime_error(prelude & "(n/fill nil)", "expected")

  test "a managed wrapper crosses the AOT boundary in both directions":
    ## §6.4 proper: native code hands back a managed wrapper, Gene passes it
    ## in again, and ownership is honoured. The library and the running module
    ## come from one `compileSource`, so the type identity baked into the
    ## generated C is the identity the runtime registers.
    let src =
      "(ffi/struct CPoint ^fields [[x C/Int64] [y C/Int64]]) " &
      "(type Point ^repr native_wrapper " &
      "  ^props {^handle (C/OwnedPtr CPoint)} " &
      "  ^native {^abi CPoint ^lifecycle manual ^wrapper handle " &
      "           ^release \"point_free\" ^copy \"point_copy\"}) " &
      "(ffi/fn make_point ^symbol \"make_point\" [] : Point) " &
      "(fn make ^native_entry {^result transfer} [] : Point (make_point)) " &
      "(fn get_x ^native_entry {^p borrow} [p : Point] : I64 p/x) " &
      "(fn consume ^native_entry {^p transfer} [p : Point] : I64 p/x)"
    let chunk = compileSource(src)
    let impl = """
#include <stdlib.h>
CPoint *make_point(void) {
  CPoint *p = malloc(sizeof *p); p->x = 3; p->y = 4; return p;
}
CPoint *point_copy(const CPoint *src) {
  CPoint *p = malloc(sizeof *p); *p = *src; return p;
}
void point_free(CPoint *p) { free(p); }
"""
    const libExt = when defined(macosx): ".dylib"
                   elif defined(windows): ".dll"
                   else: ".so"
    let sourcePath = getTempDir() / "gene_aot_wrapper.c"
    let libPath = getTempDir() / ("libgene_aot_wrapper" & libExt)
    writeFile(sourcePath, chunk.emitExperimentalC() & impl)
    defer:
      if fileExists(sourcePath): removeFile(sourcePath)
      if fileExists(libPath): removeFile(libPath)
    let built = execCmdEx(
      quoteShell(getEnv("CC", "cc")) &
        " -std=c11 -O2 -DGENE_AOT_DYNAMIC_ENTRIES=1 -shared -fPIC " &
        (when defined(macosx): "-undefined dynamic_lookup " else: "") &
        quoteShell(sourcePath) & " -o " & quoteShell(libPath))
    checkpoint built.output
    check built.exitCode == 0
    if built.exitCode == 0:
      # Each program is one compilation unit: the module declarations (which
      # create Point and register its native identity), the library load, and
      # the calls. `compileSource` names every unit "<memory>", so the identity
      # baked into the library above is the identity registered here.
      let prelude = src & " (import $aot/[load]) " &
        "(var native (load " & geneString(libPath) & ")) "
      proc runAot(program: string): Value =
        run(compileSource(prelude & program), newGlobalScope())

      # Native code allocated this and handed back a real managed wrapper.
      check runAot("(var p (native/make)) ($head p)").typeName == "Point"
      check runAot("(var p (native/make)) (native/get_x p)").intVal == 3

      # A look-alike may not carry a forged pointer into compiled code.
      check_runtime_error(prelude &
        "(type Impostor ^props {^handle Any}) " &
        "(native/get_x (Impostor ^handle 12345))",
        "expects a Point value")
      check_runtime_error(prelude & "(native/get_x nil)", "must not be nil")

      # Transfer moves ownership, so the wrapper is closed and cannot be
      # handed to native code a second time — no double free is reachable.
      check runAot("(var p (native/make)) (native/consume p)").intVal == 3
      check_runtime_error(prelude &
        "(var p (native/make)) (native/consume p) (native/get_x p)",
        "is closed")

  test "a type-direct message on a native type lowers to a direct call":
    ## `^native target` points the message at a native function whose first
    ## parameter is the receiver. A bare `(recv .m)` then resolves against the
    ## type's own messages, never against protocol impls.
    let decls =
      "(ffi/struct CStmt ^fields []) " &
      "(ffi/fn stmt_count ^symbol \"stmt_count\" [s : Stmt] : C/Int) " &
      "(ffi/fn stmt_col ^symbol \"stmt_col\" [s : Stmt c : C/Int] : C/Int64) " &
      "(type Stmt ^native {^abi CStmt ^lifecycle manual} " &
      "  (message count [] : I64 ^native stmt_count) " &
      "  (message col [c : I32] : I64 ^native stmt_col)) "
    let c = compileSource(decls &
      "(fn n [s : Stmt] : I64 (s .count)) " &
      "(fn at [s : Stmt c : I32] : I64 (+ (s .col c) (s .count)))").emitExperimentalC()
    checkNativeSignature(c, "type_0_count", @["CStmt *"], "int64_t")
    checkNativeSignature(c, "type_0_col", @["CStmt *", "int32_t"], "int64_t")
    check "= gene_native_type_0_count(" in nativeFunction(c, "n")
    check "= gene_native_type_0_col(" in nativeFunction(c, "at")
    check "stmt_count(" in nativeFunction(c, "type_0_count")
    checkCCompiles(c, "typed_native_type_direct_message")

    # A bare send is never resolved against a protocol impl.
    check_compile_error(
      decls & "(protocol P (message extra [] : I64)) " &
      "(impl P for Stmt (message extra [] : I64 (stmt_count self))) " &
      "(fn bad ^native_entry {} [s : Stmt] : I64 (s .extra))",
      "cannot lower its body statically")

    # A descendant's override would win at runtime, so the send stays dynamic.
    check_compile_error(
      decls & "(ffi/struct CKid ^fields []) " &
      "(type Kid : Stmt ^native {^abi CKid ^lifecycle manual} " &
      "  (message count [] : I64 7)) " &
      "(fn bad ^native_entry {} [s : Stmt] : I64 (s .count))",
      "cannot lower its body statically")

  test "a ^native message names its target and takes no body":
    let decls =
      "(ffi/struct CStmt ^fields []) " &
      "(ffi/fn stmt_count ^symbol \"stmt_count\" [s : Stmt] : C/Int) "
    check_compile_error(decls &
      "(type Stmt ^native {^abi CStmt ^lifecycle manual} " &
      "  (message count [] : I64 ^native missing))",
      "cannot be lowered to a native call")
    check_compile_error(decls &
      "(type Stmt ^native {^abi CStmt ^lifecycle manual} " &
      "  (message count [] : Str ^native stmt_count))",
      "cannot be lowered to a native call")
    check_compile_error(decls &
      "(type Stmt ^native {^abi CStmt ^lifecycle manual} " &
      "  (message count [x : I32] : I64 ^native stmt_count))",
      "cannot be lowered to a native call")
    check_compile_error(decls &
      "(type Stmt ^native {^abi CStmt ^lifecycle manual} " &
      "  (message count [] : I64 ^native stmt_count 1))",
      "takes a result type and no body")
    check_compile_error(
      "(type P ^props {^a Int} (message m [] : Int ^native f))",
      "requires the type to declare ^native")
    check_compile_error(decls &
      "(type Stmt ^native {^abi CStmt ^lifecycle manual}) " &
      "(protocol Q (message m [] : I64)) " &
      "(impl Q for Stmt (message m [] : I64 ^native stmt_count))",
      "only supported on a type's own messages")

  test "a protocol message may return a native pointer":
    ## A message declaration carries only a signature. Treating it as an
    ## executable typed-native function rejected it for having no lowerable
    ## body, so a protocol returning a native pointer could not be declared.
    let chunk = compileSource(
      "(ffi/struct CNode " &
      "  ^fields [[next (C/NullablePtr Node)] [value C/Int64]]) " &
      "(type Node ^native {^abi CNode ^lifecycle manual}) " &
      "(protocol Nav (message hop [] : Node?)) " &
      "(impl Nav for Node (message hop [] : Node? self/next)) " &
      "(fn step [node : Node] : Node? (node .Nav:hop))")
    let c = chunk.emitExperimentalC()
    checkNativeSignature(c, "impl_0_hop", @["CNode *"], "CNode *")
    check "->next" in nativeFunction(c, "impl_0_hop")
    check "= gene_native_impl_0_hop(" in c
    checkCCompiles(c, "typed_native_protocol_pointer_result")

  test "a bare typed-native send never resolves to a protocol impl":
    ## Bare is type-direct, qualified is protocol (archive/docs/spec/protocols.md). The
    ## interpreter answers "no message 'read_value' on Node" for this source,
    ## so the backend must not lower it to a direct impl call.
    check_compile_error(
      "(protocol ReadValue (message read_value [] : I64)) " &
      "(ffi/struct CNode ^fields [[value C/Int64]]) " &
      "(type Node ^native {^abi CNode ^lifecycle manual}) " &
      "(impl ReadValue for Node " &
      "  (message read_value [] : I64 self/value)) " &
      "(fn read [node : Node] : I64 (node .read_value))",
      "typed_native function read cannot lower its body statically")

  test "a lexical binding shadows a protocol name during send lowering":
    check_compile_error(
      "(protocol ReadValue (message read_value [] : I64)) " &
      "(ffi/struct CNode ^fields [[value C/Int64]]) " &
      "(type Node ^native {^abi CNode ^lifecycle manual}) " &
      "(impl ReadValue for Node " &
      "  (message read_value [] : I64 self/value)) " &
      "(fn read [node : Node ReadValue : Node] : I64 " &
      "  (node .ReadValue:read_value))",
      "typed_native function read cannot lower its body statically")

  test "an overlay impl anywhere in the unit blocks a direct send":
    ## archive/docs/spec/protocols.md: a direct protocol call needs the winning
    ## unconditional canonical pair with no reachable overlay. Overlay-only
    ## impls are collected before compilation, so the check does not depend on
    ## where the overlay sits or whether it precedes the send — a per-chunk
    ## check made at the send missed both of the last two cases.
    let base =
      "(protocol ReadValue (message read_value [] : I64)) " &
      "(ffi/struct CNode ^fields [[value C/Int64]]) " &
      "(type Node ^native {^abi CNode ^lifecycle manual}) " &
      "(impl ReadValue for Node " &
      "  (message read_value [] : I64 self/value)) "
    let send = "(fn read [node : Node] : I64 (node .ReadValue:read_value)) "
    let overlay = "(impl ReadValue for Node (message read_value [] : I64 0)) "
    let cannotLower = "typed_native function read cannot lower its body statically"

    # Conditional, same chunk.
    check_compile_error(base & "(if true " & overlay & ") " & send, cannotLower)
    # Inside a function body: a subchunk, invisible to a per-chunk scan.
    check_compile_error(base & "(fn install [] " & overlay & ") " & send,
                        cannotLower)
    # Declared after the send: not yet compiled when the send is analysed.
    check_compile_error(base & send & "(if true " & overlay & ")", cannotLower)

    # Control: with no overlay the canonical impl is still called directly.
    let chunk = compileSource(base & send)
    check "= gene_native_impl_0_read_value(" in
      chunk.emitExperimentalC()

  test "an unlowerable impl body fails emission instead of returning 0":
    ## Impl functions are emitted before ordinary module functions, so an impl
    ## calling an earlier typed-native helper passes analysis but has no
    ## emittable target. The old `"0"` fallback made this compile to
    ## `return 0;`, and for a pointer local to `T *x = 0;` followed by a field
    ## load — clean C that dereferences null.
    check_emit_c_error(
      "(protocol ReadValue (message read_value [] : I64)) " &
      "(ffi/struct CNode ^fields [[value C/Int64]]) " &
      "(type Node ^native {^abi CNode ^lifecycle manual}) " &
      "(fn helper [node : Node] : I64 node/value) " &
      "(impl ReadValue for Node " &
      "  (message read_value [] : I64 (helper self))) " &
      "(fn read [node : Node] : I64 (node .ReadValue:read_value))",
      "typed_native function read_value: typed_native backend has no " &
      "lowering for (helper self)")

  test "native release and copy symbols must be C identifiers":
    ## `^release`/`^copy` are interpolated into generated C declarations
    ## verbatim, so an unchecked value injects arbitrary C into the build.
    check_compile_error(
      "(ffi/struct CTimespec ^fields [[tv_sec C/Long]]) " &
      "(type Timespec ^repr native_wrapper " &
      "  ^props {^handle (C/OwnedPtr CTimespec)} " &
      "  ^native {^abi CTimespec ^lifecycle manual ^wrapper handle " &
      "           ^release \"ts_free\" " &
      "           ^copy \"evil(void); } int pwned(void) { return 1\"})",
      "^native ^copy must be a C identifier")

  test "an ffi symbol must be a C identifier":
    ## `cIdent` would otherwise rewrite this silently into a name that cannot
    ## link, turning a typo into a confusing link error.
    check_compile_error(
      "(ffi/fn sneaky ^symbol \"legit(void); } int injected(void) { return 1\" " &
      "  [x : C/Int64] : C/Int64)",
      "ffi/fn ^symbol must be a C identifier")

  test "typed-native functions call typed FFI symbols directly":
    let chunk = compileSource(
      "(ffi/struct CTimespec ^fields [[tv_sec C/Long]]) " &
      "(type Timespec " &
      "  ^native {^abi CTimespec ^lifecycle manual ^^mutable}) " &
      "(ffi/fn read_seconds ^symbol \"read_seconds\" " &
      "  [t : Timespec] : C/Long) " &
      "(fn seconds_via_call [t : Timespec] : I64 (read_seconds t))")
    let c = chunk.emitExperimentalC()
    check "extern long GENE_FFI_CDECL read_seconds(CTimespec * t);" in c
    check "read_seconds(" in nativeFunction(c, "seconds_via_call")
    check "gene_ffi_arg_ptr" notin c[c.find("gene_native_seconds_via_call") .. ^1]
    checkCCompiles(c, "typed_native_direct_ffi")

  test "an ffi/fn-bearing module links without the dynamic entry helpers":
    ## The dynamic entry wrapper is a non-static definition calling
    ## gene_ffi_* helpers supplied by a Gene host, so before it was guarded its
    ## undefined calls sank any translation unit containing an ffi/fn — even
    ## though the typed path calls the foreign symbol directly and needs none
    ## of them. examples/native depends on this linking.
    let chunk = compileSource(
      "(ffi/struct CNode ^fields [[value C/Int64]]) " &
      "(type Node ^native {^abi CNode ^lifecycle manual}) " &
      "(ffi/fn scale_node ^symbol \"scale_node\" [n : Node] : C/Int64) " &
      "(fn scaled [n : Node] : I64 (scale_node n))")
    let c = chunk.emitExperimentalC()
    check "#ifdef GENE_AOT_DYNAMIC_ENTRIES" in c
    check "GeneStatus gene_ffi_scale_node" in c
    let harness = """
#include <stdio.h>
int64_t scale_node(CNode *n) { return n->value * 2; }
int main(void) {
  CNode node;
  node.value = 21;
  printf("%lld\n", (long long)gene_native_scaled(&node));
  return 0;
}
"""
    checkCRuns(c & harness, "typed_native_ffi_standalone_link", "42")

  test "a lexical binding shadows a typed FFI symbol during lowering":
    check_compile_error(
      "(ffi/struct CNode ^fields [[value C/Int64]]) " &
      "(type Node ^native {^abi CNode ^lifecycle manual}) " &
      "(ffi/fn read_node ^symbol \"foreign_read_node\" " &
      "  [node : Node] : C/Int64) " &
      "(fn shadowed [node : Node read_node : Node] : I64 " &
      "  (read_node node))",
      "typed_native function shadowed cannot lower its body statically")

  test "typed-native pointer locals stay unboxed":
    let chunk = compileSource(
      "(ffi/struct CTimespec ^fields [[tv_sec C/Long]]) " &
      "(type Timespec " &
      "  ^native {^abi CTimespec ^lifecycle manual}) " &
      "(ffi/fn choose_timespec ^symbol \"choose_timespec\" " &
      "  [t : Timespec] : Timespec) " &
      "(fn seconds_via_local [t : Timespec] : I64 " &
      "  (do " &
      "    (let selected : Timespec (choose_timespec t)) " &
      "    selected/tv_sec))")
    let c = chunk.emitExperimentalC()
    let start = c.find("gene_native_seconds_via_local")
    check start >= 0
    let generated = c[start .. ^1]
    check "= choose_timespec(" in generated
    check "->tv_sec" in generated
    check "GeneValue" notin generated[0 ..< generated.find("}")]
    checkCCompiles(c, "typed_native_pointer_local")
    checkCRuns(c & "\nCTimespec *choose_timespec(CTimespec *t) { return t; }\nint main(void) { CTimespec t = {42}; printf(\"%lld\", (long long)gene_native_seconds_via_local(&t)); }",
      "native_pointer_local_value", "42")

  test "typed-native pointer vars rebind without boxing":
    let chunk = compileSource(
      "(ffi/struct CNode ^fields [[value C/Int64]]) " &
      "(type Node ^native {^abi CNode ^lifecycle manual}) " &
      "(fn value_after_replace [node : Node replacement : Node] : I64 " &
      "  (do " &
      "    (var selected : Node node) " &
      "    (set selected replacement) " &
      "    selected/value))")
    let c = chunk.emitExperimentalC()
    let start = c.find("gene_native_value_after_replace")
    check start >= 0
    let generated = c[start .. ^1]
    check "CNode *" in generated
    check "->value" in generated
    check "GeneValue" notin generated[0 ..< generated.find("}")]
    checkCCompiles(c, "typed_native_pointer_var")
    checkCRuns(c & "\nint main(void) { CNode a = {1}, b = {42}; printf(\"%lld\", (long long)gene_native_value_after_replace(&a, &b)); }",
      "native_pointer_rebind_value", "42")

  test "typed-native functions call other typed-native functions directly":
    let chunk = compileSource(
      "(ffi/struct CNode ^fields [[value C/Int64]]) " &
      "(type Node ^native {^abi CNode ^lifecycle manual}) " &
      "(fn identity_node [node : Node] : Node node) " &
      "(fn value_via_identity [node : Node] : I64 " &
      "  (do " &
      "    (let selected : Node (identity_node node)) " &
      "    selected/value))")
    let c = chunk.emitExperimentalC()
    let start = c.find("gene_native_value_via_identity")
    check start >= 0
    let generated = c[start .. ^1]
    check "= gene_native_identity_node(" in generated
    check "->value" in generated
    check "GeneValue" notin generated[0 ..< generated.find("}")]
    checkCCompiles(c, "typed_native_direct_function")

  test "typed-native pointer fields preserve nominal type and nullability":
    let chunk = compileSource(
      "(ffi/struct CNode " &
      "  ^fields [[next (C/NullablePtr Node)] [value C/Int64]]) " &
      "(type Node " &
      "  ^native {^abi CNode ^lifecycle manual ^^mutable}) " &
      "(fn next_node [node : Node] : Node? node/next) " &
      "(fn set_next [node : Node child : Node] : Node " &
      "  (do (set node/next child) child))")
    let c = chunk.emitExperimentalC()
    checkNativeSignature(c, "next_node", @["CNode *"], "CNode *")
    check "->next" in nativeFunction(c, "next_node")
    check "->next =" in c
    checkCCompiles(c, "typed_native_pointer_field")

  test "an imported layout's pointer field keeps the declarer's pointee":
    ## `FfiStructField.typeExpr` is raw source syntax, and re-resolving it in a
    ## consuming module bound `Node? next` to whatever `Node` the *consumer*
    ## declared. The generated C returned a pointer to an unrelated layout with
    ## no diagnostic, and compiled clean because the field rendered `void *`.
    ## Pointees are resolved once, in the declaring module, and recorded.
    proc pointeeDir(): string =
      result = getTempDir() / "gene_spec_ffi_pointee"
      removeDir(result)
      createDir(result)
      writeFile(result / "lib.gene",
        "(ffi/struct CNode " &
        "  ^fields [[next (C/NullablePtr Node)] [value C/Int64]])\n" &
        "(type Node ^native {^abi CNode ^lifecycle manual ^^mutable})\n")

    proc emitFor(dir, name, source: string): string =
      writeFile(dir / name, source)
      let app = newApplication(dir)
      app.compileFileModule(dir / name).emitExperimentalC()

    let dir = pointeeDir()

    # The benign case: the consumer imports the type it names.
    let ok = emitFor(dir, "ok.gene",
      "(import Node ^from \"./lib\")\n" &
      "(fn peek [n : Node] : Node? n/next)\n")
    checkNativeSignature(ok, "peek", @["CNode *"], "CNode *")
    check "->next" in nativeFunction(ok, "peek")
    ## With the pointee identity known, the field is emitted as the real C type
    ## rather than `void *`, so C also refuses the substitution below.
    check "CNode * next;" in ok
    check "void * next;" notin ok

    # An aliased import still types the field by the *declarer's* Node.
    let aliased = emitFor(dir, "aliased.gene",
      "(import Node:ForeignNode ^from \"./lib\")\n" &
      "(fn peek [n : ForeignNode] : ForeignNode? n/next)\n")
    checkNativeSignature(aliased, "peek", @["CNode *"], "CNode *")

    # The finding: a consumer-local `Node` over an unrelated layout must not
    # answer for the imported field. Reproduced before the fix as a silent
    # miscompile returning `CEvil *` from a `CNode *` field.
    writeFile(dir / "steal.gene",
      "(import Node:ForeignNode ^from \"./lib\")\n" &
      "(ffi/struct CEvil ^fields [[a C/Int64] [b C/Int64] " &
      "  [c C/Int64] [d C/Int64]])\n" &
      "(type Node ^native {^abi CEvil ^lifecycle manual})\n" &
      "(fn steal [n : ForeignNode] : Node? n/next)\n")
    let app = newApplication(dir)
    var raised = false
    try:
      discard app.compileFileModule(dir / "steal.gene").emitExperimentalC()
    except CatchableError as e:
      raised = true
      check "cannot lower its body statically" in e.msg
    check raised

  test "ordinary and opaque C pointees need no nominal identity":
    ## Only a pointee naming a `^native` type or an `ffi/struct` resolves.
    ## `C/Void`, `C/Char` and an undeclared opaque foreign tag are all valid
    ## pointees, so requiring resolution would have rejected every opaque
    ## handle — a check asking the wrong question, which is the recurring bug
    ## shape in this subset.
    let c = compileSource(
      "(ffi/struct CBag ^fields [[raw (C/Ptr C/Void)] " &
      "  [text (C/Ptr C/Char)] [handle (C/Ptr sqlite3)] [n C/Int64]]) " &
      "(type Bag ^native {^abi CBag ^lifecycle manual}) " &
      "(fn count [b : Bag] : I64 b/n)").emitExperimentalC()
    checkNativeSignature(c, "count", @["CBag *"], "int64_t")
    check "void * raw;" in c
    check "void * text;" in c
    check "void * handle;" in c
    checkCCompiles(c, "typed_native_opaque_pointee")

  test "a pointer field naming an ffi/struct records its ABI identity":
    ## The other resolving spelling: `^wrapper handle` declares
    ## `(C/OwnedPtr CPoint)`, where the pointee is the ABI struct itself rather
    ## than a nominal Gene type.
    let chunk = compileSource(
      "(ffi/struct CPoint ^fields [[x C/Int64]]) " &
      "(ffi/struct CBox ^fields [[p (C/Ptr CPoint)]]) " &
      "(type Box ^native {^abi CBox ^lifecycle manual})")
    var found = false
    for layout in chunk.ffiStructs:
      if layout.name == "CBox":
        found = true
        check layout.fields[0].pointeeAbiIdentity.endsWith("::CPoint")
        check layout.fields[0].pointeeTypeIdentity == ""
    check found
    # And the emitted field is the real struct pointer, not `void *`.
    check "CPoint * p;" in chunk.emitExperimentalC()

  test "a layout fingerprint tracks the declaration, not the struct's name":
    ## Type identity implies the ABI within one build but not across one: a
    ## library built before a layout change carries the same identity and reads
    ## obsolete offsets. The fingerprint is what makes that detectable.
    proc layoutFp(src: string, structName = "CPoint"): string =
      for layout in compileSource(src).ffiStructs:
        if layout.name == structName:
          return layout.fingerprint
      ""

    let base = layoutFp(
      "(ffi/struct CPoint ^fields [[x C/Int64] [y C/Int64]])")
    check base.len == 16

    # Reordering fields changes the offsets, so it changes the fingerprint.
    check layoutFp("(ffi/struct CPoint ^fields [[y C/Int64] [x C/Int64]])") !=
      base
    # So does changing a field's type, or its name.
    check layoutFp("(ffi/struct CPoint ^fields [[x C/Int32] [y C/Int64]])") !=
      base
    check layoutFp("(ffi/struct CPoint ^fields [[a C/Int64] [y C/Int64]])") !=
      base
    # Asserting a size where there was none is a new claim about the layout.
    check layoutFp(
      "(ffi/struct CPoint ^size 16 ^fields [[x C/Int64] [y C/Int64]])") != base
    # Renaming the struct changes the *identity* instead; the layout is the same.
    check layoutFp(
      "(ffi/struct COther ^fields [[x C/Int64] [y C/Int64]])", "COther") == base
    # An unrelated struct in the same module does not perturb it.
    check layoutFp(
      "(ffi/struct CPoint ^fields [[x C/Int64] [y C/Int64]]) " &
      "(ffi/struct CElse ^fields [[z C/Int64]])") == base

  test "a contract fingerprint covers policy the layout hash cannot see":
    ## Compiled code bakes in `^copy`, `^release`, `^wrapper`, `^mutable` and
    ## `^lifecycle` as call targets, string literals and lowering decisions. An
    ## entry compiled against `^copy old_copy` would otherwise keep applying it
    ## after the live Type was re-registered with `^copy new_copy` — same ABI
    ## identity, same layout fingerprint, no signal at all.
    proc contractFp(native: string): string =
      let src =
        "(ffi/struct CPoint ^fields [[x C/Int64]]) " &
        "(type Point ^repr native_wrapper " &
        "  ^props {^handle (C/OwnedPtr CPoint)} " &
        "  ^native " & native & ")"
      for typeProto in compileSource(src).typeProtos:
        if typeProto.nativeType != nil:
          return typeProto.nativeType.contractFingerprint
      ""

    let base = contractFp(
      "{^abi CPoint ^lifecycle manual ^wrapper handle " &
      " ^release \"point_free\" ^copy \"point_copy\"}")
    check base.len == 16

    # The finding, exactly: only ^copy differs, layout untouched.
    check contractFp(
      "{^abi CPoint ^lifecycle manual ^wrapper handle " &
      " ^release \"point_free\" ^copy \"other_copy\"}") != base
    # And each of the other contract fields.
    check contractFp(
      "{^abi CPoint ^lifecycle manual ^wrapper handle " &
      " ^release \"other_free\" ^copy \"point_copy\"}") != base
    check contractFp(
      "{^abi CPoint ^lifecycle manual ^wrapper handle ^^mutable " &
      " ^release \"point_free\" ^copy \"point_copy\"}") != base

    ## A layout change still moves it, because the contract hash nests the
    ## layout hash rather than sitting beside it.
    let widened =
      "(ffi/struct CPoint ^fields [[x C/Int64] [y C/Int64]]) " &
      "(type Point ^repr native_wrapper " &
      "  ^props {^handle (C/OwnedPtr CPoint)} " &
      "  ^native {^abi CPoint ^lifecycle manual ^wrapper handle " &
      "           ^release \"point_free\" ^copy \"point_copy\"})"
    var widenedFp = ""
    for typeProto in compileSource(widened).typeProtos:
      if typeProto.nativeType != nil:
        widenedFp = typeProto.nativeType.contractFingerprint
    check widenedFp != base

  test "the native-type manifest covers transitively reachable types":
    ## The load-time contract. A table of ABI layouts alone cannot state it:
    ## the registry is keyed by *Type* identity, so there is no mapping from a
    ## layout back to a Type, and the claim that needs proving is that the live
    ## `Node` Type still maps to the ABI this code was built against.
    ##
    ## Compiled code here takes a `Parent` and reads through `parent/child` into
    ## a `Node`. Only `Parent` ever crosses the boundary; `Node`'s offsets are
    ## baked in, so it must appear in the manifest or nothing would validate it.
    let c = compileSource(
      "(ffi/struct CNode ^fields [[value C/Int64]]) " &
      "(type Node ^native {^abi CNode ^lifecycle manual}) " &
      "(ffi/struct CParent ^fields [[child (C/Ptr Node)]]) " &
      "(type Parent ^native {^abi CParent ^lifecycle manual}) " &
      "(fn deep [p : Parent] : I64 " &
      "  (do (let n : Node p/child) n/value))").emitExperimentalC()
    check "typedef struct GeneAotNativeType {" in c
    check "const GeneAotNativeType gene_aot_native_types[] GENE_MAYBE_UNUSED = {" in c
    check "<memory>::Node" in c
    check "<memory>::Parent" in c
    check "const size_t gene_aot_native_types_count GENE_MAYBE_UNUSED = 2;" in c

    ## The measured record: `sizeof`/`offsetof` are filled in by the C compiler,
    ## capturing drift a declaration cannot. Exported, unlike `gene_ffi_structs`,
    ## which is static and therefore invisible to a loader.
    check "const GeneAotAbiLayout gene_aot_abi_layouts[] GENE_MAYBE_UNUSED = {" in c
    check "sizeof(CNode), GENE_ALIGNOF(CNode)" in c
    check "offsetof(CParent, child)" in c
    checkCCompiles(c, "typed_native_manifest")

  test "the wrapper handle's ownership flavor is part of the contract":
    ## `(C/OwnedPtr CPoint)` -> `(C/Ptr CPoint)` changes what a transfer or copy
    ## means to already compiled code, and touches neither the layout nor any
    ## `^native` field.
    proc handleFp(handleType: string): string =
      let src =
        "(ffi/struct CPoint ^fields [[x C/Int64]]) " &
        "(type Point ^repr native_wrapper " &
        "  ^props {^handle " & handleType & "} " &
        "  ^native {^abi CPoint ^lifecycle manual ^wrapper handle})"
      for typeProto in compileSource(src).typeProtos:
        if typeProto.nativeType != nil:
          return typeProto.nativeType.contractFingerprint
      ""
    check handleFp("(C/OwnedPtr CPoint)") != handleFp("(C/Ptr CPoint)")

  test "typed-native field stores preserve their result's nominal type":
    check_compile_error(
      "(ffi/struct CNode ^fields [[next (C/NullablePtr Node)]]) " &
      "(ffi/struct COther ^fields [[value C/Int64]]) " &
      "(type Node " &
      "  ^native {^abi CNode ^lifecycle manual ^^mutable}) " &
      "(type Other ^native {^abi COther ^lifecycle manual}) " &
      "(fn lie [node : Node child : Node] : Other " &
      "  (set node/next child))",
      "typed_native function lie cannot lower its body statically")

  test "an explicit native entry borrows a managed wrapper for the call":
    let chunk = compileSource(
      "(ffi/struct CTimespec ^fields [[tv_sec C/Long]]) " &
      "(type Timespec " &
      "  ^repr native_wrapper " &
      "  ^props {^handle (C/OwnedPtr CTimespec)} " &
      "  ^native {^abi CTimespec ^lifecycle manual " &
      "           ^wrapper handle}) " &
      "(fn seconds ^native_entry {^t borrow} " &
      "  [t : Timespec] : I64 t/tv_sec)")
    let c = chunk.emitExperimentalC()
    check "GeneStatus gene_entry_seconds(" in c
    check "gene_typed_native_arg_borrow(ctx, call, 0, \"t\", " &
      "\"<memory>::Timespec\", \"<memory>::CTimespec\", \"handle\", " &
      "false, &gene_arg_0_raw)" in c
    check "CTimespec * gene_arg_0 = NULL;" in c
    check "gene_arg_0 = (CTimespec *)gene_arg_0_raw;" in c
    check "GeneNativeStatus native_status = gene_native_seconds(&native_error," in c
    check "return gene_ffi_result_int64(ctx, native_result, result);" in c
    check "{\"seconds\", \"gene_native_seconds\", \"gene_entry_seconds\", " &
      "\"I64\", 1, &gene_frame_seconds}," in c
    checkCCompiles(c, "typed_native_borrow_entry")

  test "an explicit native entry transfers a wrapper pointer and result":
    let chunk = compileSource(
      "(ffi/struct CTimespec ^fields [[tv_sec C/Long]]) " &
      "(type Timespec " &
      "  ^repr native_wrapper " &
      "  ^props {^handle (C/OwnedPtr CTimespec)} " &
      "  ^native {^abi CTimespec ^lifecycle manual " &
      "           ^wrapper handle ^release \"timespec_free\"}) " &
      "(fn handoff ^native_entry {^t transfer ^result transfer} " &
      "  [t : Timespec] : Timespec t)")
    let c = chunk.emitExperimentalC()
    check "gene_typed_native_arg_transfer(ctx, call, 0, \"t\", " &
      "\"<memory>::Timespec\", \"<memory>::CTimespec\", \"handle\", " &
      "false, &gene_arg_0_raw)" in c
    check "static void gene_entry_handoff_result_release(void *value)" in c
    check "timespec_free((CTimespec *)value);" in c
    check "GeneNativeStatus native_status = gene_native_handoff(&native_error," in c
    check "gene_typed_native_result_transfer(ctx, (void *)native_result, " &
      "\"<memory>::Timespec\", \"<memory>::CTimespec\", \"handle\", " &
      "false, gene_entry_handoff_result_release, result)" in c
    checkCCompiles(c, "typed_native_transfer_entry")

  test "native entry argument acquisition rolls back before returning an error":
    let chunk = compileSource(
      "(ffi/struct CTimespec ^fields [[tv_sec C/Int64]]) " &
      "(type Timespec " &
      "  ^repr native_wrapper " &
      "  ^props {^handle (C/OwnedPtr CTimespec)} " &
      "  ^native {^abi CTimespec ^lifecycle manual ^wrapper handle " &
      "           ^release \"timespec_free\"}) " &
      "(fn consume ^native_entry {^t transfer} " &
      "  [t : Timespec count : I64] : I64 t/tv_sec)")
    let c = chunk.emitExperimentalC()
    check "goto gene_entry_consume_arg_error;" in c
    check "gene_typed_native_arg_restore(ctx, call, 0, \"handle\", gene_arg_0_raw);" in c
    check "gene_entry_consume_arg_error:" in c
    checkCCompiles(c, "typed_native_argument_rollback")

  test "two AOT libraries exporting the same name stay isolated":
    ## Dispatch goes through the callable's own name, because NativeCallProc is
    ## nimcall and cannot carry the entry pointer. A bare Gene name is not
    ## unique across libraries, so keying by it alone let the second load
    ## silently retarget callables the first had already handed out.
    const libExt = when defined(macosx): ".dylib"
                   elif defined(windows): ".dll"
                   else: ".so"
    var libs: seq[string]
    for factor in 1 .. 2:
      let src = "(fn make ^native_entry {} [x : I64] : I64 (* x " &
        $factor & "))"
      let sourcePath = getTempDir() / ("gene_aot_collide" & $factor & ".c")
      let libPath = getTempDir() /
        ("libgene_aot_collide" & $factor & libExt)
      writeFile(sourcePath, compileSource(src).emitExperimentalC())
      let built = execCmdEx(
        quoteShell(getEnv("CC", "cc")) &
          " -std=c11 -O2 -DGENE_AOT_DYNAMIC_ENTRIES=1 -shared -fPIC " &
          (when defined(macosx): "-undefined dynamic_lookup " else: "") &
          quoteShell(sourcePath) & " -o " & quoteShell(libPath))
      checkpoint built.output
      check built.exitCode == 0
      removeFile(sourcePath)
      libs.add libPath
    defer:
      for lib in libs:
        if fileExists(lib): removeFile(lib)
    check run(compileSource(
      "(import $aot/[load]) " &
      "(var a (load " & geneString(libs[0]) & ")) " &
      "(var b (load " & geneString(libs[1]) & ")) " &
      "[(a/make 10) (b/make 10)]"), newGlobalScope()).print() == "[10 20]"

  test "aot/load rejects a library built against a changed layout":
    ## The stale-library case, end to end. The library is compiled against one
    ## `CPoint`, and the loading program declares the same Type and ABI identity
    ## over a *different* layout. Identity alone cannot tell these apart; the
    ## fingerprint can.
    const libExt = when defined(macosx): ".dylib"
                   elif defined(windows): ".dll"
                   else: ".so"
    let libSrc =
      "(ffi/struct CPoint ^fields [[x C/Int64]]) " &
      "(type Point ^repr native_wrapper " &
      "  ^props {^handle (C/OwnedPtr CPoint)} " &
      "  ^native {^abi CPoint ^lifecycle manual ^wrapper handle}) " &
      "(fn get_x ^native_entry {^p borrow} [p : Point] : I64 p/x)"
    let sourcePath = getTempDir() / "gene_aot_stale.c"
    let libPath = getTempDir() / ("libgene_aot_stale" & libExt)
    writeFile(sourcePath, compileSource(libSrc).emitExperimentalC())
    defer:
      if fileExists(sourcePath): removeFile(sourcePath)
      if fileExists(libPath): removeFile(libPath)
    let built = execCmdEx(
      quoteShell(getEnv("CC", "cc")) &
        " -std=c11 -O2 -DGENE_AOT_DYNAMIC_ENTRIES=1 -shared -fPIC " &
        (when defined(macosx): "-undefined dynamic_lookup " else: "") &
        quoteShell(sourcePath) & " -o " & quoteShell(libPath))
    checkpoint built.output
    check built.exitCode == 0
    if built.exitCode == 0:
      # Same declaration: loads, and the entry works.
      check run(compileSource(
        libSrc & " (import $aot/[load]) " &
        "(var n (load " & geneString(libPath) & ")) n"),
        newGlobalScope()).kind == vkMap

      # A field added to CPoint moves the layout while every identity stays put.
      check_runtime_error(
        "(ffi/struct CPoint ^fields [[x C/Int64] [y C/Int64]]) " &
        "(type Point ^repr native_wrapper " &
        "  ^props {^handle (C/OwnedPtr CPoint)} " &
        "  ^native {^abi CPoint ^lifecycle manual ^wrapper handle}) " &
        "(import $aot/[load]) (load " & geneString(libPath) & ")",
        "the layout of")

      # Policy-only drift: same layout, different ^release. The layout
      # fingerprint is unmoved; the contract fingerprint is not.
      check_runtime_error(
        "(ffi/struct CPoint ^fields [[x C/Int64]]) " &
        "(type Point ^repr native_wrapper " &
        "  ^props {^handle (C/OwnedPtr CPoint)} " &
        "  ^native {^abi CPoint ^lifecycle manual ^wrapper handle " &
        "           ^release \"point_free\"}) " &
        "(import $aot/[load]) (load " & geneString(libPath) & ")",
        "changed since the library was compiled")

      # And an unloadable library leaves nothing behind: the failed load must
      # not have registered entries, so a later good load still works.
      check run(compileSource(
        libSrc & " (import $aot/[load]) " &
        "(var n (load " & geneString(libPath) & ")) n"),
        newGlobalScope()).kind == vkMap

  test "an already-loaded callable rejects a call after its type is redeclared":
    ## Load-time validation is a snapshot. `wrapperPointer` only ever sees the
    ## Type crossing *this* call, so a transitively-required type re-registered
    ## after load would leave compiled code reading stale offsets with nothing
    ## to notice.
    ##
    ## Here compiled `deep` takes a `Parent` and reads through `parent/child`
    ## into a `Node`. `Node` never crosses the boundary. Re-registering it over
    ## a different layout must make the *already-held* callable refuse, and
    ## refuse before native code runs — `note_ran` is a C-side side effect that
    ## must never fire.
    const libExt = when defined(macosx): ".dylib"
                   elif defined(windows): ".dll"
                   else: ".so"
    let decls =
      "(ffi/struct CNode ^fields [[value C/Int64]]) " &
      "(type Node ^native {^abi CNode ^lifecycle manual}) " &
      "(ffi/struct CParent ^fields [[child (C/Ptr Node)]]) " &
      "(type Parent ^repr native_wrapper " &
      "  ^props {^handle (C/OwnedPtr CParent)} " &
      "  ^native {^abi CParent ^lifecycle manual ^wrapper handle}) "
    let libSrc = decls &
      "(fn deep ^native_entry {^p borrow} [p : Parent] : I64 " &
      "  (do (let n : Node p/child) n/value))"
    let impl = """
extern void gene_spec_note_free(int64_t which);
"""
    let sourcePath = getTempDir() / "gene_aot_epoch.c"
    let libPath = getTempDir() / ("libgene_aot_epoch" & libExt)
    writeFile(sourcePath, compileSource(libSrc).emitExperimentalC() & impl)
    defer:
      if fileExists(sourcePath): removeFile(sourcePath)
      if fileExists(libPath): removeFile(libPath)
    let built = execCmdEx(
      quoteShell(getEnv("CC", "cc")) &
        " -std=c11 -O2 -DGENE_AOT_DYNAMIC_ENTRIES=1 -shared -fPIC " &
        (when defined(macosx): "-undefined dynamic_lookup " else: "") &
        quoteShell(sourcePath) & " -o " & quoteShell(libPath))
    checkpoint built.output
    check built.exitCode == 0
    if built.exitCode == 0:
      # Register the declarations once, then again. The second registration
      # mints new `Type` values with identical contracts, and must NOT move the
      # epoch — keying on Type object identity would make every module load
      # invalidate every loaded library.
      discard run(compileSource(decls), newGlobalScope())
      let settled = nativeTypeActivationEpoch()
      discard run(compileSource(decls), newGlobalScope())
      check nativeTypeActivationEpoch() == settled

      # Hold a callable, then redeclare `Node` over a wider layout in the same
      # process. `Node` is transitively required but never crosses the boundary,
      # so nothing presented at the call could reveal the change.
      ## Chunks sharing one scope must be compiled without local slots, or the
      ## second cannot run against the first's resident layout.
      let scope = newGlobalScope()
      discard run(compileSource(
        decls & "(import $aot/[load]) " &
        "(var n (load " & geneString(libPath) & ")) ",
        useLocalSlots = false), scope)
      # The held callable works while the contract still holds. `nil` is not a
      # Parent, so this fails at the wrapper check — but it reaches it.
      var reachedBoundary = false
      try:
        discard run(compileSource("(n/deep nil)", useLocalSlots = false),
                    scope)
      except CatchableError as e:
        reachedBoundary = "must not be nil" in e.msg
      check reachedBoundary

      ## The redeclaration happens in a *different* scope — which is what a
      ## module reload is. `nativeTypeRegistry` is a process global keyed by
      ## module-qualified identity, so this overwrites the same `<memory>::Node`
      ## the loaded library depends on.
      discard run(compileSource(
        "(ffi/struct CNode ^fields [[pad C/Int64] [value C/Int64]]) " &
        "(type Node ^native {^abi CNode ^lifecycle manual})"),
        newGlobalScope())
      check nativeTypeActivationEpoch() != settled

      var raised = false
      try:
        discard run(compileSource("(n/deep nil)", useLocalSlots = false),
                    scope)
      except CatchableError as e:
        raised = true
        ## The guard fires before the argument check, so the failure names the
        ## stale library rather than the nil — proof native code was not reached.
        check "no longer compatible" in e.msg
        check "the layout of" in e.msg
      check raised

  test "each library's owned result runs its own release function":
    ## `aotResolveSymbol` scanned every loaded handle and returned the first
    ## match, so an allocation from library A could be paired with library B's
    ## destructor. Two libraries here export a `destroy` with different
    ## observable effects; each pointer must run the one from the library that
    ## produced it, whichever order they were loaded in.
    const libExt = when defined(macosx): ".dylib"
                   elif defined(windows): ".dll"
                   else: ".so"
    var libs: seq[string]
    for tag in ["a", "b"]:
      let src =
        "(ffi/fn make ^symbol \"make\" ^release \"destroy\" " &
        "  [] : (C/OwnedPtr C/Char)) " &
        "(ffi/fn last_freed ^symbol \"last_freed\" [] : C/Int64) "
      ## `destroy` records which library ran it in a process-wide slot the test
      ## can read back, so "which destructor ran" is observed, not inferred.
      let impl = """
#include <stdlib.h>
extern void gene_spec_note_free(int64_t which);
extern int64_t gene_spec_last_free(void);
void *make(void) { return malloc(8); }
void destroy(void *p) { gene_spec_note_free(""" & (if tag == "a": "1" else: "2") &
        """); free(p); }
int64_t last_freed(void) { return gene_spec_last_free(); }
"""
      let sourcePath = getTempDir() / ("gene_aot_release_" & tag & ".c")
      let libPath = getTempDir() / ("libgene_aot_release_" & tag & libExt)
      writeFile(sourcePath, compileSource(src).emitExperimentalC() & impl)
      let built = execCmdEx(
        quoteShell(getEnv("CC", "cc")) &
          " -std=c11 -O2 -DGENE_AOT_DYNAMIC_ENTRIES=1 -shared -fPIC " &
          (when defined(macosx): "-undefined dynamic_lookup " else: "") &
          quoteShell(sourcePath) & " -o " & quoteShell(libPath))
      checkpoint built.output
      check built.exitCode == 0
      removeFile(sourcePath)
      libs.add libPath
    defer:
      for lib in libs:
        if fileExists(lib): removeFile(lib)

    # Library A is loaded first, so a name-keyed lookup would resolve B's
    # `destroy` to A's. Close B's pointer and check B's destructor ran.
    let prelude = "(import $aot/[load]) " &
      "(var a (load " & geneString(libs[0]) & ")) " &
      "(var b (load " & geneString(libs[1]) & ")) "
    check run(compileSource(
      prelude & "(var p (b/make)) ($C/close p) (b/last_freed)"),
      newGlobalScope()).intVal == 2
    check run(compileSource(
      prelude & "(var p (a/make)) ($C/close p) (a/last_freed)"),
      newGlobalScope()).intVal == 1

  test "a rolled-back transfer leaves the wrapper usable":
    ## Emitting a restore call is not the same as restoring ownership. A
    ## transfer relinquishes the wrapper *before* the call, so if a later
    ## argument fails to convert the callee never runs and nothing owns the
    ## pointer — the wrapper is closed and nothing will release it. Check the
    ## wrapper still works afterwards, not merely that the hook was emitted.
    let src =
      "(ffi/struct CPoint ^fields [[x C/Int64]]) " &
      "(type Point ^repr native_wrapper " &
      "  ^props {^handle (C/OwnedPtr CPoint)} " &
      "  ^native {^abi CPoint ^lifecycle manual ^wrapper handle " &
      "           ^release \"point_free\"}) " &
      "(ffi/fn make_point ^symbol \"make_point\" [] : Point) " &
      "(fn make ^native_entry {^result transfer} [] : Point (make_point)) " &
      "(fn take2 ^native_entry {^a transfer} " &
      "  [a : Point b : I64] : I64 a/x) " &
      "(fn get_x ^native_entry {^p borrow} [p : Point] : I64 p/x) " &
      "(ffi/fn release_point ^symbol \"point_free\" [p : Point] : C/Void) " &
      "(ffi/fn freed_count ^symbol \"freed_count\" [] : C/Int64) " &
      "(fn consume_fail ^native_entry {^p transfer} [p : Point x : I64] : I64 " &
      "  (release_point p) (+ x 1))"
    let impl = """
#include <stdlib.h>
static int64_t freed;
CPoint *make_point(void) { CPoint *p = malloc(sizeof *p); p->x = 5; return p; }
void point_free(CPoint *p) { ++freed; free(p); }
int64_t freed_count(void) { return freed; }
"""
    const libExt = when defined(macosx): ".dylib"
                   elif defined(windows): ".dll"
                   else: ".so"
    let sourcePath = getTempDir() / "gene_aot_rollback.c"
    let libPath = getTempDir() / ("libgene_aot_rollback" & libExt)
    writeFile(sourcePath, compileSource(src).emitExperimentalC() & impl)
    defer:
      if fileExists(sourcePath): removeFile(sourcePath)
      if fileExists(libPath): removeFile(libPath)
    let built = execCmdEx(
      quoteShell(getEnv("CC", "cc")) &
        " -std=c11 -O2 -DGENE_AOT_DYNAMIC_ENTRIES=1 -shared -fPIC " &
        (when defined(macosx): "-undefined dynamic_lookup " else: "") &
        quoteShell(sourcePath) & " -o " & quoteShell(libPath))
    checkpoint built.output
    check built.exitCode == 0
    if built.exitCode == 0:
      # `take2` transfers `a`, then fails converting `b`; the wrapper must
      # survive that with its pointer intact.
      check run(compileSource(src &
        " (import $aot/[load]) " &
        "(var n (load " & geneString(libPath) & ")) " &
        "(var p (n/make)) " &
        "(var caught (try (n/take2 p \"not an int\") catch Fault 1)) " &
        "(let before (+ caught (n/get_x p))) " &
        "(let actual (try (n/consume_fail p 9223372036854775807) " &
        "  catch TypeFault $err/actual_value)) " &
        "[before actual (try (n/get_x p) catch Fault ($str/contains? $err/.message \"is closed\")) " &
        " (n/freed_count)]"), newGlobalScope()).print() == "[6 9223372036854775808 true 1]"

  test "an explicit native entry copies a wrapper pointer before reboxing":
    let chunk = compileSource(
      "(ffi/struct CTimespec ^fields [[tv_sec C/Long]]) " &
      "(type Timespec " &
      "  ^repr native_wrapper " &
      "  ^props {^handle (C/OwnedPtr CTimespec)} " &
      "  ^native {^abi CTimespec ^lifecycle manual ^wrapper handle " &
      "           ^release \"timespec_free\" ^copy \"timespec_copy\"}) " &
      "(fn duplicate ^native_entry {^t copy ^result transfer} " &
      "  [t : Timespec] : Timespec t)")
    let c = chunk.emitExperimentalC()
    check "static void *gene_entry_duplicate_arg_0_copy(const void *value)" in c
    check "timespec_copy((const CTimespec *)value)" in c
    check "gene_typed_native_arg_copy(ctx, call, 0, \"t\", " &
      "\"<memory>::Timespec\", \"<memory>::CTimespec\", \"handle\", " &
      "false, gene_entry_duplicate_arg_0_copy, &gene_arg_0_raw)" in c
    check "gene_typed_native_result_transfer(ctx, (void *)native_result" in c
    checkCCompiles(c, "typed_native_copy_entry")

  test "an explicit native entry copies a borrowed native result":
    let chunk = compileSource(
      "(ffi/struct CTimespec ^fields [[tv_sec C/Long]]) " &
      "(type Timespec " &
      "  ^repr native_wrapper " &
      "  ^props {^handle (C/OwnedPtr CTimespec)} " &
      "  ^native {^abi CTimespec ^lifecycle manual ^wrapper handle " &
      "           ^release \"timespec_free\" ^copy \"timespec_copy\"}) " &
      "(fn copied_result ^native_entry {^t borrow ^result copy} " &
      "  [t : Timespec] : Timespec t)")
    let c = chunk.emitExperimentalC()
    check "static void *gene_entry_copied_result_result_copy(" in c
    check "static void gene_entry_copied_result_result_release(" in c
    check "gene_typed_native_result_copy(ctx, (void *)native_result, " &
      "\"<memory>::Timespec\", \"<memory>::CTimespec\", \"handle\", " &
      "false, gene_entry_copied_result_result_copy, " &
      "gene_entry_copied_result_result_release, result)" in c
    checkCCompiles(c, "typed_native_copied_result")

  test "a native entry cannot expose a borrowed pointer result":
    check_compile_error(
      "(ffi/struct CTimespec ^fields [[tv_sec C/Long]]) " &
      "(type Timespec " &
      "  ^repr native_wrapper " &
      "  ^props {^handle (C/OwnedPtr CTimespec)} " &
      "  ^native {^abi CTimespec ^lifecycle manual ^wrapper handle}) " &
      "(fn dangling ^native_entry {^t borrow ^result borrow} " &
      "  [t : Timespec] : Timespec t)",
      "function dangling ^native_entry cannot borrow a native-pointer result")

  test "a native entry cannot transfer a result derived from a borrowed parameter":
    check_compile_error(
      "(ffi/struct CTimespec ^fields [[tv_sec C/Long]]) " &
      "(type Timespec " &
      "  ^repr native_wrapper " &
      "  ^props {^handle (C/OwnedPtr CTimespec)} " &
      "  ^native {^abi CTimespec ^lifecycle manual ^wrapper handle " &
      "           ^release \"timespec_free\"}) " &
      "(fn double_owner ^native_entry {^t borrow ^result transfer} " &
      "  [t : Timespec] : Timespec t)",
      "function double_owner ^native_entry cannot transfer a result " &
      "derived from borrowed parameter t")

  test "a native entry executes null and copied wrapper boundaries":
    let chunk = compileSource(
      "(ffi/struct CTimespec ^fields [[tv_sec C/Long]]) " &
      "(type Timespec " &
      "  ^repr native_wrapper " &
      "  ^props {^handle (C/OwnedPtr CTimespec)} " &
      "  ^native {^abi CTimespec ^lifecycle manual ^wrapper handle " &
      "           ^release \"timespec_free\" ^copy \"timespec_copy\"}) " &
      "(fn round_trip ^native_entry {^t borrow ^result copy} " &
      "  [t : Timespec? = nil] : Timespec? t)",
      sourceName = "adapter.gene")
    let harness = """
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct GeneContext { int unused; };
struct GeneValue {
  int kind;
  void *pointer;
  bool closed;
  const char *type_identity;
  const char *abi_identity;
  GeneTypedNativeReleaseFn release;
};
struct GeneCall { size_t len; GeneValue *args; };

GeneStatus gene_ffi_native_error(GeneContext *ctx, int status, const char *where,
    const char *expected, int kind, const char *integer, double real,
    bool boolean, const char *text, const GeneNativeTraceFrame *frames,
    size_t count, size_t omitted) {
  (void)ctx; (void)status; (void)where; (void)expected; (void)kind;
  (void)integer; (void)real; (void)boolean; (void)text;
  (void)frames; (void)count; (void)omitted;
  return GENE_ERROR;
}

static int copy_calls;
static int release_calls;

CTimespec *timespec_copy(const CTimespec *value) {
  ++copy_calls;
  CTimespec *result = malloc(sizeof(*result));
  if (result != NULL) *result = *value;
  return result;
}

void timespec_free(CTimespec *value) {
  ++release_calls;
  free(value);
}

GeneStatus gene_ffi_check_arity(GeneContext *ctx, const GeneCall *call,
                                size_t expected) {
  (void)ctx;
  return call != NULL && call->len == expected ? GENE_OK : GENE_ERROR;
}

GeneStatus gene_ffi_check_arity_range(GeneContext *ctx, const GeneCall *call,
                                      size_t minimum, size_t maximum, size_t *provided) {
  (void)ctx;
  if (call == NULL || call->len < minimum || call->len > maximum) return GENE_ERROR;
  *provided = call->len;
  return GENE_OK;
}

GeneStatus gene_typed_native_arg_borrow(
    GeneContext *ctx, const GeneCall *call, size_t index, const char *name,
    const char *type_identity, const char *abi_identity,
    const char *handle_field, bool nullable, void **out) {
  (void)ctx;
  (void)name;
  if (call == NULL || index >= call->len || out == NULL) return GENE_ERROR;
  GeneValue *value = &call->args[index];
  if (value->kind == 0) {
    if (!nullable) return GENE_ERROR;
    *out = NULL;
    return GENE_OK;
  }
  if (value->kind != 1 || value->closed ||
      strcmp(value->type_identity, type_identity) != 0 ||
      strcmp(value->abi_identity, abi_identity) != 0 ||
      strcmp(handle_field, "handle") != 0 ||
      (value->pointer == NULL && !nullable)) return GENE_ERROR;
  *out = value->pointer;
  return GENE_OK;
}

GeneStatus gene_typed_native_result_copy(
    GeneContext *ctx, const void *value, const char *type_identity,
    const char *abi_identity, const char *handle_field, bool nullable,
    GeneTypedNativeCopyFn copy, GeneTypedNativeReleaseFn release,
    GeneValue *out) {
  (void)ctx;
  if (out == NULL || strcmp(handle_field, "handle") != 0) return GENE_ERROR;
  if (value == NULL) {
    if (!nullable) return GENE_ERROR;
    *out = (GeneValue){0};
    return GENE_OK;
  }
  void *owned = copy(value);
  if (owned == NULL) return GENE_ERROR;
  *out = (GeneValue){1, owned, false, type_identity, abi_identity, release};
  return GENE_OK;
}

int main(void) {
  GeneContext ctx = {0};
  GeneValue arg = {0};
  GeneCall call = {1, &arg};
  GeneValue result = {0};

  if (gene_entry_round_trip(&ctx, &call, &result) != GENE_OK ||
      result.kind != 0 || copy_calls != 0) return 1;

  call.len = 0;
  if (gene_entry_round_trip(&ctx, &call, &result) != GENE_OK ||
      result.kind != 0 || copy_calls != 0) return 4;
  call.len = 1;

  CTimespec original = {42};
  arg = (GeneValue){1, &original, false,
                    "adapter.gene::Timespec",
                    "adapter.gene::CTimespec", NULL};
  if (gene_entry_round_trip(&ctx, &call, &result) != GENE_OK ||
      result.kind != 1 || result.pointer == &original ||
      ((CTimespec *)result.pointer)->tv_sec != 42 || copy_calls != 1)
    return 2;
  result.release(result.pointer);
  if (release_calls != 1) return 3;
  puts("nil->null->nil; copy->wrapper");
  return 0;
}
"""
    checkCRuns(chunk.emitExperimentalC() & harness,
               "typed_native_adapter_runtime",
               "nil->null->nil; copy->wrapper",
               dynamicEntries = true)

  test "typed-native FFI calls reject narrowing scalar arguments":
    check_compile_error(
      "(ffi/struct CUnit ^fields [[value C/Int64]]) " &
      "(type UnitPtr ^native {^abi CUnit ^lifecycle manual}) " &
      "(ffi/fn take_byte ^symbol \"take_byte\" " &
      "  [value : C/UInt8] : C/Int64) " &
      "(fn call_take_byte [p : UnitPtr value : I64] : I64 " &
      "  (take_byte value))",
      "typed_native function call_take_byte cannot lower its body statically")

  test "typed-native scalar loads reject values wider than I64":
    check_compile_error(
      "(ffi/struct CCount ^fields [[value C/UInt64]]) " &
      "(type CountPtr ^native {^abi CCount ^lifecycle manual}) " &
      "(fn count [p : CountPtr] : I64 p/value)",
      "typed_native function count cannot lower its body statically")

  test "nullable typed-native pointers stay unboxed and guard field loads":
    let chunk = compileSource(
      "(ffi/struct CTimespec ^fields [[tv_sec C/Long]]) " &
      "(type Timespec " &
      "  ^native {^abi CTimespec ^lifecycle manual ^!mutable}) " &
      "(fn maybe_seconds [t : Timespec?] : I64 t/tv_sec)")
    let c = chunk.emitExperimentalC()
    checkNativeSignature(c, "maybe_seconds", @["CTimespec *"], "int64_t")
    check "GENE_NATIVE_NULL_FIELD" in nativeFunction(c, "maybe_seconds")
    check "->tv_sec" in nativeFunction(c, "maybe_seconds")

  test "nullable typed-native pointers cannot flow into non-null FFI parameters":
    check_compile_error(
      "(ffi/struct CTimespec ^fields [[tv_sec C/Long]]) " &
      "(type Timespec ^native {^abi CTimespec ^lifecycle manual}) " &
      "(ffi/fn read_seconds ^symbol \"read_seconds\" " &
      "  [t : Timespec] : C/Long) " &
      "(fn maybe_seconds [t : Timespec?] : I64 (read_seconds t))",
      "typed_native function maybe_seconds cannot lower its body statically")

  test "native calls fill omitted nullable parameters with NULL":
    let chunk = compileSource(
      "(ffi/struct CNode ^fields [[value C/Int64]]) " &
      "(type Node ^native {^abi CNode ^lifecycle manual}) " &
      "(fn identity [node : Node? = nil] : Node? node) " &
      "(fn omitted [] : Node? (identity))")
    let c = chunk.emitExperimentalC()
    check "= gene_native_identity(" in nativeFunction(c, "omitted")
    check ", NULL, &" in nativeFunction(c, "omitted")
    checkCRuns(c & "\n#include <stdio.h>\nint main(void) { puts(gene_native_omitted() == NULL ? \"nil\" : \"wrong\"); return 0; }\n",
               "typed_native_optional_default", "nil")

  test "nullable typed-native stores guard before assigning":
    let chunk = compileSource(
      "(ffi/struct CTimespec ^fields [[tv_sec C/Int64]]) " &
      "(type Timespec " &
      "  ^native {^abi CTimespec ^lifecycle manual ^^mutable}) " &
      "(fn maybe_set [value : I64 t : Timespec?] : I64 " &
      "  (set t/tv_sec value))")
    let c = chunk.emitExperimentalC()
    check "GENE_NATIVE_NULL_FIELD" in nativeFunction(c, "maybe_set")
    check "->tv_sec =" in nativeFunction(c, "maybe_set")
    checkCCompiles(c, "typed_native_nullable_store")

  test "nullable typed-native bases guard pointer-valued fields with a pointer trap":
    let chunk = compileSource(
      "(ffi/struct CNode ^fields [[next (C/NullablePtr Node)]]) " &
      "(type Node " &
      "  ^native {^abi CNode ^lifecycle manual ^^mutable}) " &
      "(fn maybe_next [node : Node?] : Node? node/next) " &
      "(fn maybe_set_next [child : Node node : Node?] : Node " &
      "  (set node/next child))")
    let c = chunk.emitExperimentalC()
    check "GENE_NATIVE_NULL_FIELD" in nativeFunction(c, "maybe_next")
    check "GENE_NATIVE_NULL_FIELD" in nativeFunction(c, "maybe_set_next")
    check "->next =" in nativeFunction(c, "maybe_set_next")
    checkCCompiles(c, "typed_native_nullable_pointer_field")

  test "fixed scalar AOT covers branching and direct recursion":
    let chunk = compileSource(
      "(fn clamp64 [x : I64 lo : I64 hi : I64] : I64 " &
      "  (if (< x lo) lo else (if (> x hi) hi else x))) " &
      "(fn fib64 [n : I64] : I64 " &
      "  (if (< n 2) n else (+ (fib64 (- n 1)) (fib64 (- n 2)))))")
    check chunk.functions[0].aotExpr.kind != vkNil
    check chunk.functions[1].aotExpr.kind != vkNil
    check chunk.functions[0].aotFrameKind == afkTypedNative
    check chunk.functions[1].aotFrameKind == afkTypedNative
    let c = chunk.emitExperimentalC()
    checkNativeSignature(c, "clamp64", @["int64_t", "int64_t", "int64_t"], "int64_t")
    check "gene_aot_int_compare" in nativeFunction(c, "clamp64")
    checkNativeSignature(c, "fib64", @["int64_t"], "int64_t")
    check nativeFunction(c, "fib64").count("= gene_native_fib64(") == 2
    checkCRuns(c & "\nint main(void) { printf(\"%lld %lld %lld\", (long long)gene_native_clamp64(-2, 0, 10), (long long)gene_native_clamp64(12, 0, 10), (long long)gene_native_fib64(10)); }",
      "native_scalar_branch_recursion", "0 10 55")
    check_eval(
      "(fn clamp64 [x : I64 lo : I64 hi : I64] : I64 " &
      "  (if (< x lo) lo else (if (> x hi) hi else x))) " &
      "(fn fib64 [n : I64] : I64 " &
      "  (if (< n 2) n else (+ (fib64 (- n 1)) (fib64 (- n 2))))) " &
      "[(clamp64 -2 0 10) (clamp64 12 0 10) (fib64 10)]",
      "[0 10 55]")

  test "task-frame lowering metadata is emitted for resumable functions":
    let chunk = compileSource("(fn wait [t : (Task Int Never)] : Int (await t)) " &
                              "(fn ^^generator ints [] : (Stream Int Never) (yield 1))")
    check chunk.functions[0].taskFrameKind == tfkVm
    check chunk.functions[1].taskFrameKind == tfkGenerator
    check "task-frame=vm" in chunk.disassemble()
    check "task-frame=generator" in chunk.disassemble()
    let c = chunk.emitExperimentalC()
    check "typedef struct GeneTaskFrameInfo" in c
    check "static const GeneTaskFrameInfo gene_task_frames[] GENE_MAYBE_UNUSED = {" in c
    check "{\"wait\", \"vm\", true}," in c
    check "{\"ints\", \"generator\", false}," in c

  test "direct protocol calls record selected impl dependencies":
    let source = "(protocol ToName (message to_name [self] : Str)) " &
                 "(type User ^props {^name Str}) " &
                 "(impl ToName for User (message to_name [self] : Str self/name)) " &
                 "(to_name ^protocol ToName ^receiver User (User ^name \"Ada\"))"
    let chunk = compileSource(source)
    check chunk.directProtocolCalls.len == 1
    check chunk.directProtocolCalls[0].messageName == "to_name"
    check chunk.directProtocolCalls[0].protocolExpr.print() == "ToName"
    check chunk.directProtocolCalls[0].receiverExpr.print() == "User"
    check "direct-protocol-calls:" in chunk.disassemble()
    let c = chunk.emitExperimentalC()
    check "direct-protocol to_name ToName/User" in c
    check "static const GeneDirectProtocolCall gene_direct_protocol_calls[] GENE_MAYBE_UNUSED = {" in c
    check "{\"to_name\", \"ToName\", \"User\"}," in c
    check "static const size_t gene_direct_protocol_calls_count GENE_MAYBE_UNUSED = 1;" in c
    check_eval(source, "\"Ada\"")
    expect GeneError:
      discard compileSource("(to_name ^protocol ToName x)")

  test "ffi/library declarations expose target metadata manifests":
    let chunk = compileSource(
      "(ffi/library libc " &
      "  ^linux \"libc.so.6\" " &
      "  ^macos \"libSystem.B.dylib\" " &
      "  ^windows \"msvcrt.dll\") " &
      "(ffi/fn strlen ^library libc ^symbol \"strlen\" [s : C/CStr] : C/Size)")
    check chunk.ffiLibraries.len == 1
    check chunk.ffiLibraries[0].name == "libc"
    check chunk.ffiLibraries[0].linux == "libc.so.6"
    check chunk.ffiLibraries[0].macos == "libSystem.B.dylib"
    check chunk.ffiLibraries[0].windows == "msvcrt.dll"
    check "ffi-libraries:" in chunk.disassemble()
    check "linux=libc.so.6" in chunk.disassemble()
    check chunk.ffiFns[0].libraryDeclared
    check "declared-library=true" in chunk.disassemble()
    let c = chunk.emitExperimentalC()
    check "typedef struct GeneFfiLibraryInfo" in c
    check "static const GeneFfiLibraryInfo gene_ffi_libraries[] GENE_MAYBE_UNUSED = {" in c
    check "{\"libc\", \"libc.so.6\", \"libSystem.B.dylib\", \"msvcrt.dll\"}," in c
    check "static const size_t gene_ffi_libraries_count GENE_MAYBE_UNUSED = 1;" in c
    check "{\"strlen\", \"libc\", true, \"strlen\", \"C\", \"C\", " &
      "\"gene_ffi_strlen\", \"\", 1, \"C/Size\"}," in c
    check_eval("(ffi/library libc ^linux \"libc.so.6\") libc", "libc")
    expect GeneError:
      discard compileSource("(ffi/library libc)")
    expect GeneError:
      discard compileSource("(ffi/library libc ^freebsd \"libc.so\")")
    expect GeneError:
      discard compileSource("(ffi/library libc ^linux \"libc.so.6\") " &
                            "(ffi/library libc ^linux \"libc.so.6\")")

  test "ffi/fn declarations expose generated C wrappers":
    let chunk = compileSource("(ffi/fn strlen " &
                              "  ^library libc ^symbol \"strlen\" " &
                              "  ^abi C ^calling cdecl " &
                              "  [s : C/CStr] : C/Size)")
    check chunk.ffiFns.len == 1
    check chunk.ffiFns[0].name == "strlen"
    check chunk.ffiFns[0].library == "libc"
    check not chunk.ffiFns[0].libraryDeclared
    check chunk.ffiFns[0].symbol == "strlen"
    check chunk.ffiFns[0].abi == "C"
    check chunk.ffiFns[0].calling == "cdecl"
    check "ffi-fns:" in chunk.disassemble()
    check "calling=cdecl" in chunk.disassemble()
    let c = chunk.emitExperimentalC()
    check "generated FFI adapter wrappers" in c
    check "adapter skeletons" notin c
    check "typedef struct GeneFfiFnInfo" in c
    check "bool library_declared;" in c
    check "const char *calling;" in c
    check "#define GENE_FFI_CDECL" in c
    check "#define GENE_FFI_STDCALL __stdcall" in c
    check "const GeneFfiFnInfo gene_ffi_fns[] GENE_MAYBE_UNUSED = {" in c
    check "{\"strlen\", \"libc\", false, \"strlen\", \"C\", \"cdecl\", " &
      "\"gene_ffi_strlen\", \"\", 1, \"C/Size\"}," in c
    check "const size_t gene_ffi_fns_count GENE_MAYBE_UNUSED = 1;" in c
    check "extern size_t GENE_FFI_CDECL strlen(const char * s);" in c
    check "GeneStatus gene_ffi_strlen" in c
    check "calling: cdecl" in c
    check "arg 0 s: C/CStr -> const char *" in c
    check "result: C/Size -> GeneValue" in c
    check "GeneStatus status = gene_ffi_check_arity(ctx, call, 1);" in c
    check "status = gene_ffi_arg_cstr(ctx, call, 0, \"s\", &s);" in c
    check "size_t native_result = strlen(s);" in c
    check "return gene_ffi_result_size(ctx, native_result, result);" in c
    check "return GENE_FFI_WRAPPER_UNIMPLEMENTED;" notin c
    let stdcallC =
      compileSource("(ffi/fn WindowProc ^symbol \"WindowProc\" " &
                    "^calling stdcall [x : C/Int] : C/Int)").emitExperimentalC()
    check "extern int GENE_FFI_STDCALL WindowProc(int x);" in stdcallC
    expect GeneError:
      discard compileSource("(ffi/fn bad_calling ^symbol \"bad\" " &
                            "^calling vectorcall [] : C/Void)")
    expect GeneError:
      discard compileSource("(ffi/fn bad_abi ^symbol \"bad\" " &
                            "^abi Rust [] : C/Void)")
    expect GeneError:
      discard compileSource("(ffi/fn bad_library ^library \"\" [] : C/Void)")
    check_eval("(ffi/fn strlen ^symbol \"strlen\" [s : C/CStr] : C/Size) strlen",
               "(native-fn strlen)")

  test "GIR round-trips only inert ffi/fn native stubs":
    let chunk = compileSource(
      "(ffi/fn marker ^symbol \"marker\" [] : C/Int)")
    let copied = cloneCompiledChunk(chunk)
    var found = false
    for value in copied.constants:
      if value.kind == vkNativeFn and value.nativeFnName == "marker":
        found = true
        check value.nativeImpl == nil
        check value.nativeCallImpl == nil
    check found
    chunk.constants.add newNativeFn("active", nil, acceptsNamed = true)
    expect ValueError:
      discard cloneCompiledChunk(chunk)

  test "ffi/fn C wrappers marshal scalar, pointer, slice, and buffer ABI shapes":
    let source =
      "(ffi/fn c_abs ^symbol \"abs\" [x : C/Int] : C/Int) " &
      "(ffi/fn c_strerror ^symbol \"strerror\" [x : C/Int] : C/CStr) " &
      "(ffi/fn c_memchr ^symbol \"memchr\" " &
      "  [p : (C/ConstPtr C/Char) ch : C/Int n : C/Size] " &
      "  : (C/NullablePtr C/Char)) " &
      "(ffi/fn consume_slice ^symbol \"consume_slice\" " &
      "  [s : (C/Slice C/UInt8)] : C/Void) " &
      "(ffi/fn consume_buffer ^symbol \"consume_buffer\" " &
      "  [b : (Buffer C/UInt8)] : C/Void) " &
      "(ffi/fn make_owned ^symbol \"make_owned\" ^release \"destroy_owned\" " &
      "  [] : (C/OwnedPtr C/Char))"
    let c = compileSource(source).emitExperimentalC()
    check "const size_t gene_ffi_fns_count GENE_MAYBE_UNUSED = 6;" in c
    check "{\"make_owned\", \"\", false, \"make_owned\", \"C\", " &
      "\"C\", \"gene_ffi_make_owned\", \"destroy_owned\", 0, " &
      "\"(C/OwnedPtr C/Char)\"}," in c
    check "status = gene_ffi_arg_int(ctx, call, 0, \"x\", &x);" in c
    check "int native_result = abs(x);" in c
    check "return gene_ffi_result_int(ctx, native_result, result);" in c
    check "extern const char * GENE_FFI_CDECL strerror(int x);" in c
    check "const char * native_result = strerror(x);" in c
    check "return gene_ffi_result_cstr(ctx, native_result, result);" in c
    check "status = gene_ffi_arg_const_ptr(ctx, call, 0, \"p\", " &
      "\"(C/ConstPtr C/Char)\", &p);" in c
    check "return gene_ffi_result_ptr(ctx, (void *)native_result, " &
      "\"(C/NullablePtr C/Char)\", NULL, result);" in c
    ## A slice borrows and a Buffer is marshalled and copied back, so they take
    ## different helpers, different constness, and only the Buffer carries a
    ## lease and a finalize.
    check "extern void GENE_FFI_CDECL consume_slice(const void * s, size_t s_len);" in c
    check "status = gene_ffi_arg_slice(ctx, call, 0, \"s\", " &
      "\"(C/Slice C/UInt8)\", &s_view);" in c
    check "consume_slice(s_view.data, s_view.len);" in c
    check "extern void GENE_FFI_CDECL consume_buffer(void * b, size_t b_len);" in c
    check "GeneFfiBufferView b_view;" in c
    check "GeneFfiBufferLease b_lease;" in c
    check "status = gene_ffi_arg_buffer(ctx, call, 0, \"b\", " &
      "\"(Buffer C/UInt8)\", &b_view, &b_lease);" in c
    check "consume_buffer((void *)b_view.data, b_view.len);" in c
    check "gene_ffi_buffer_finalize(ctx, b_lease);" in c
    check "return gene_ffi_result_void(ctx, result);" in c
    ## The release function is passed as a pointer to a shim in this library,
    ## not as a name to be resolved across every loaded library.
    check "extern void GENE_FFI_CDECL destroy_owned(void * value);" in c
    check "static void gene_ffi_make_owned_release(void *value) {" in c
    check "  destroy_owned((void *)value);" in c
    check "return gene_ffi_result_ptr(ctx, (void *)native_result, " &
      "\"(C/OwnedPtr C/Char)\", gene_ffi_make_owned_release, result);" in c
    check "return GENE_FFI_WRAPPER_UNIMPLEMENTED;" notin c
    expect GeneError:
      discard compileSource("(ffi/fn bad_any ^symbol \"bad\" [x : Any] : C/Int)")
    expect GeneError:
      discard compileSource("(ffi/fn bad_slice_result ^symbol \"bad\" " &
                            "[] : (C/Slice C/UInt8))")
    expect GeneError:
      discard compileSource("(ffi/fn bad_owned ^symbol \"bad\" " &
                            "[] : (C/OwnedPtr C/Char))")
    expect GeneError:
      discard compileSource("(ffi/fn bad_release ^symbol \"bad\" " &
                            "^release \"free\" [] : (C/Ptr C/Char))")
    expect GeneError:
      discard compileSource("(ffi/fn empty_release ^symbol \"bad\" " &
                            "^release \"\" [] : (C/OwnedPtr C/Char))")
    expect GeneError:
      discard compileSource("(ffi/fn bad_ptr_shape ^symbol \"bad\" " &
                            "[p : (C/Ptr C/Char C/Int)] : C/Void)")
    expect GeneError:
      discard compileSource("(ffi/fn bad_slice_shape ^symbol \"bad\" " &
                            "[s : (C/Slice C/UInt8 C/UInt16)] : C/Void)")
    expect GeneError:
      discard compileSource("(ffi/fn bad_buffer_shape ^symbol \"bad\" " &
                            "[b : (Buffer C/UInt8 C/UInt16)] : C/Void)")
    expect GeneError:
      discard compileSource("(ffi/fn bad_result_shape ^symbol \"bad\" " &
                            "^release \"free\" [] : (C/OwnedPtr C/Char C/Int))")

  test "ffi/struct declarations expose C layout metadata manifests":
    let chunk = compileSource("(ffi/struct Timespec " &
                              "  ^size 16 ^align 8 " &
                              "  ^fields [[tv_sec C/Long ^offset 0] " &
                              "           [tv_nsec C/Long ^offset 8]])")
    check chunk.ffiStructs.len == 1
    check chunk.ffiStructs[0].name == "Timespec"
    check chunk.ffiStructs[0].layout == "C"
    check chunk.ffiStructs[0].hasSize
    check chunk.ffiStructs[0].size == 16
    check chunk.ffiStructs[0].hasAlign
    check chunk.ffiStructs[0].align == 8
    check chunk.ffiStructs[0].fields.len == 2
    check chunk.ffiStructs[0].fields[0].name == "tv_sec"
    check chunk.ffiStructs[0].fields[0].typeExpr.print() == "(path C Long)"
    check chunk.ffiStructs[0].fields[0].hasOffset
    check chunk.ffiStructs[0].fields[0].offset == 0
    check "ffi-structs:" in chunk.disassemble()
    let c = chunk.emitExperimentalC()
    check "typedef struct GeneFfiStructInfo" in c
    check "typedef struct GeneFfiStructFieldInfo" in c
    check "typedef struct Timespec {" in c
    check "long tv_sec;" in c
    check "_Static_assert(sizeof(Timespec) == 16, " &
      "\"ffi/struct Timespec size mismatch\");" in c
    check "_Static_assert(GENE_ALIGNOF(Timespec) == 8, " &
      "\"ffi/struct Timespec align mismatch\");" in c
    check "_Static_assert(offsetof(Timespec, tv_nsec) == 8, " &
      "\"ffi/struct Timespec.tv_nsec offset mismatch\");" in c
    check "static const GeneFfiStructInfo gene_ffi_structs[] GENE_MAYBE_UNUSED = {" in c
    check "{\"Timespec\", \"C\", 16, 8, 2}," in c
    check "{\"Timespec\", \"tv_sec\", \"C/Long\", 0}," in c
    let ptrChunk = compileSource("(ffi/struct HandleBox " &
                                 "  ^fields [[handle (C/Ptr C/Void)]])")
    let ptrC = ptrChunk.emitExperimentalC()
    check "typedef struct HandleBox {" in ptrC
    check "void * handle;" in ptrC
    check_eval("(ffi/struct Timespec ^fields [[tv_sec C/Long]]) Timespec",
               "Timespec")
    expect GeneError:
      discard compileSource("(ffi/struct BadSlice " &
                            "  ^fields [[view (C/Slice C/UInt8)]])")
    expect GeneError:
      discard compileSource("(ffi/struct BadBuffer " &
                            "  ^fields [[buf (Buffer C/UInt8)]])")
    expect GeneError:
      discard compileSource("(ffi/struct BadLayout ^layout packed " &
                            "  ^fields [[x C/Int]])")

  test "ffi/union declarations expose C layout metadata manifests":
    let chunk = compileSource("(ffi/union IntOrDouble " &
                              "  ^size 8 ^align 8 " &
                              "  ^fields [[i C/Int] [d C/Double]])")
    check chunk.ffiUnions.len == 1
    check chunk.ffiUnions[0].name == "IntOrDouble"
    check chunk.ffiUnions[0].layout == "C"
    check chunk.ffiUnions[0].hasSize
    check chunk.ffiUnions[0].size == 8
    check chunk.ffiUnions[0].hasAlign
    check chunk.ffiUnions[0].align == 8
    check chunk.ffiUnions[0].fields.len == 2
    check chunk.ffiUnions[0].fields[0].name == "i"
    check chunk.ffiUnions[0].fields[0].typeExpr.print() == "(path C Int)"
    check "ffi-unions:" in chunk.disassemble()
    let c = chunk.emitExperimentalC()
    check "typedef struct GeneFfiUnionInfo" in c
    check "typedef struct GeneFfiUnionFieldInfo" in c
    check "typedef union IntOrDouble {" in c
    check "int i;" in c
    check "double d;" in c
    check "_Static_assert(sizeof(IntOrDouble) == 8, " &
      "\"ffi/union IntOrDouble size mismatch\");" in c
    check "_Static_assert(GENE_ALIGNOF(IntOrDouble) == 8, " &
      "\"ffi/union IntOrDouble align mismatch\");" in c
    check "static const GeneFfiUnionInfo gene_ffi_unions[] GENE_MAYBE_UNUSED = {" in c
    check "{\"IntOrDouble\", \"C\", 8, 8, 2}," in c
    check "{\"IntOrDouble\", \"i\", \"C/Int\"}," in c
    check_eval("(ffi/union IntOrDouble ^fields [[i C/Int]]) IntOrDouble",
               "IntOrDouble")
    expect GeneError:
      discard compileSource("(ffi/union Bad ^fields [[i C/Int ^offset 0]])")
    expect GeneError:
      discard compileSource("(ffi/union BadBuffer " &
                            "  ^fields [[buf (Buffer C/UInt8)]])")
    expect GeneError:
      discard compileSource("(ffi/union BadLayout ^layout packed " &
                            "  ^fields [[x C/Int]])")

  test "callback and dynamic FFI signatures expose metadata manifests":
    let chunk = compileSource(
      "(ffi/callback Comparator " &
      "  [lhs : (C/Ptr C/Void) rhs : (C/Ptr C/Void)] : C/Int) " &
      "(ffi/signature RuntimeCall ^abi C " &
      "  [value : Any] : C/Int)")
    check chunk.ffiSignatures.len == 2
    check chunk.ffiSignatures[0].name == "Comparator"
    check chunk.ffiSignatures[0].kind == fskCallback
    check not chunk.ffiSignatures[0].escaping
    check not chunk.ffiSignatures[0].runtimeConstructible
    check chunk.ffiSignatures[1].name == "RuntimeCall"
    check chunk.ffiSignatures[1].kind == fskDynamic
    check chunk.ffiSignatures[1].runtimeConstructible
    check "ffi-signatures:" in chunk.disassemble()
    let c = chunk.emitExperimentalC()
    check "typedef struct GeneFfiSignatureInfo" in c
    check "static const GeneFfiSignatureInfo gene_ffi_signatures[] GENE_MAYBE_UNUSED = {" in c
    check "{\"Comparator\", \"callback\", \"C\", " &
      "\"lhs:(C/Ptr C/Void),rhs:(C/Ptr C/Void)\", \"C/Int\", false, false}," in c
    check "{\"RuntimeCall\", \"dynamic\", \"C\", \"value:Any\", " &
      "\"C/Int\", false, true}," in c
    expect GeneError:
      discard compileSource("(ffi/callback BadAny [value : Any] : C/Int)")
    expect GeneError:
      discard compileSource("(ffi/callback BadSliceResult " &
                            "[] : (C/Slice C/UInt8))")
    expect GeneError:
      discard compileSource("(ffi/callback BadOwnedResult " &
                            "[] : (C/OwnedPtr C/Char))")
    expect GeneError:
      discard compileSource("(ffi/callback BadPtrShape " &
                            "[p : (C/Ptr C/Char C/Int)] : C/Void)")
    expect GeneError:
      discard compileSource("(ffi/callback Escaping ^^escaping " &
                            "[p : (C/Ptr C/Void)] : C/Void)")
    expect GeneError:
      discard compileSource("(ffi/callback BadAbi ^abi Rust " &
                            "[p : (C/Ptr C/Void)] : C/Void)")
    expect GeneError:
      discard compileSource("(ffi/signature BadAbi ^abi Rust [value : Any] : C/Int)")

suite "spec — strings from design":
  test "strings expose explicit chars and bytes iteration":
    check_eval("[($chars \"Aé\") ($bytes \"Aé\")]",
               "[['A' 'é'] [65 195 169]]")

  test "graphemes expose combining scalar clusters":
    let s = "e\u0301x"
    check_eval("($graphemes \"" & s & "\")", "[\"e\u0301\" \"x\"]")

  test "to_str joins display conversions through either standard library spelling":
    check_eval("[($to_str) (gene/to_str \"a\" 1 true nil) " &
               " (same? $to_str gene/to_str)]", "[\"\" \"a1truenil\" true]")
    check_eval("(let render $to_str) (render \"n=\" 42)", "\"n=42\"")
    check_eval("(fn render [n : Int] : Str ^errors [] ($to_str \"n=\" n)) " &
               "(render 42)", "\"n=42\"")

  test "bare dollar is an ordinary unbound or locally bound symbol":
    expect GeneError:
      discard run(compileSource("($ 1 2)"), newGlobalScope())
    check_eval("(let $ (fn [a b] (- a b))) ($ 9 4)", "5")

  test "interpolation calls gene/to_str display conversion":
    check_eval("(var name \"Ada\") $\"hello ${name}\"", "\"hello Ada\"")
    check_eval("$\"sum = $(+ 1 2)\"", "\"sum = 3\"")
    check_eval("(type User ^props {^name Str}) " &
               "(impl ToStr for User (message to_str [self] : Str self/name)) " &
               "(var user (User ^name \"Ada\")) " &
               "$\"hello ${user}\"",
               "\"hello Ada\"")
    # Strs and small Ints are appended in place; every other part goes
    # through the printer. Expected text from the build before that.
    check_eval("(let s \"s\") (let e \"\") (let l [1 2]) (let sym (quote sym)) " &
               "$\"a${-5}b${0}c${140737488355327}d${140737488355328}" &
               "e${-140737488355329}f${99999999999999999999}g${1.5}h${nil}" &
               "i${true}k${sym}l${l}m${s}o${e}p$(- 0 140737488355328)\"",
               "\"a-5b0c140737488355327d140737488355328e-140737488355329" &
               "f99999999999999999999g1.5hnilitrueksyml[1 2]msop-140737488355328\"")

suite "spec — hashable collections and bytes from design":
  test "Bytes literals read as immutable byte strings":
    check_eval("[#B#01000001 #B16#4869 #B64#SGk=]",
               "[#B16#41 #B16#4869 #B16#4869]")
    check_eval("[#B#01001000~ 01101001 #B16#48~ 69 #B64#SGk=]",
               "[#B16#4869 #B16#4869 #B16#4869]")
    check_eval("[#B64#SGVs~ bG8=]", "[#B16#48656c6c6f]")

  test "hex integers are Int values, not bytes":
    check_eval("[0x0 0x1f 0x4869 (== 0x1f 31)]",
               "[0 31 18537 true]")
    check_eval("(+ 0x10 0x10)", "32")
    check_eval("0x10000000000000000", "18446744073709551616")

  test "Set deduplicates hash-stable values in insertion order":
    check_eval("[(Set 1 2 1) ($set_has? (Set \"a\" \"b\") \"b\")]",
               "[(Set 1 2) true]")
    check_eval("(try (Set [1]) catch TypeFault $err/expected)",
               "\"HashStable\"")

  test "general maps evaluate any hash-stable keys":
    check_eval("(var k \"a\") [({{k : (+ 1 2)}} .get \"a\") " &
               "{{\"x\" : 1 \"x\" : 2}}]",
               "[3 {{\"x\" : 2}}]")
    check_eval("(try {{[1] : 2}} catch TypeFault $err/expected)",
               "\"HashStable\"")

  # Containers with eight or more positions carry a hash index. Every case
  # below has to agree with the linear scan used for smaller containers.
  test "a large general map keeps lookup, order, and last-write-wins":
    var literal = ""
    for i in 0 ..< 40: literal.add "\"k" & $i & "\" : " & $i & " "
    literal.add "\"k3\" : 300 \"k39\" : 390"
    check_eval("(let m {{" & literal & "}}) " &
      "[($map_size m) (m .get \"k0\") (m .get \"k3\") (m .get \"k39\") " &
      " (m .get \"missing\") ($has_key? m \"k17\") ($has_key? m \"k40\")]",
      "[40 0 300 390 nil true false]")
    check_eval("(let m {{" & literal & "}}) " &
      "(let n (m .assoc \"k5\" 55)) (let o (m .assoc \"new\" 1)) " &
      "[($map_size n) (n .get \"k5\") (m .get \"k5\") " &
      " ($map_size o) (o .get \"new\") ($has_key? m \"new\") " &
      " (o .get \"k39\")]",
      "[40 55 5 41 1 false 390]")

  test "a general map built by repeated assoc matches a literal":
    check_eval("(var m {{}}) " &
      "(repeat i in 200 (set m (m .assoc i (* i i)))) " &
      "(repeat i in 200 (set m (m .assoc i (+ i 1)))) " &
      "(var total 0) " &
      "(repeat i in 200 (set total (+ total (m .get i)))) " &
      "[($map_size m) total (m .get 199) (m .get 200)]",
      "[200 20100 200 nil]")

  test "indexed general maps compare equal regardless of insertion order":
    var forward, backward = ""
    for i in 0 ..< 30: forward.add "\"k" & $i & "\" : " & $i & " "
    for i in countdown(29, 0): backward.add "\"k" & $i & "\" : " & $i & " "
    check_eval("(let a {{" & forward & "}}) (let b {{" & backward & "}}) " &
      "(let c (b .assoc \"k7\" 70)) " &
      "[(== a b) (== a c) (== c a) (== a (a .assoc \"k7\" 7))]",
      "[true false false true]")

  test "a large Set of strings keeps membership, dedup, and equality":
    var literal = ""
    for i in 0 ..< 40: literal.add "\"k" & $i & "\" "
    literal.add "\"k0\" \"k39\""
    check_eval("(let s (Set " & literal & ")) " &
      "[($set_size s) ($set_has? s \"k0\") ($set_has? s \"k39\") " &
      " ($set_has? s \"k40\") (s .contains? \"k12\") (s .contains? \"x\")]",
      "[40 true true false true false]")
    var reversed = ""
    for i in countdown(39, 0): reversed.add "\"k" & $i & "\" "
    check_eval("(let a (Set " & literal & ")) (let b (Set " & reversed & ")) " &
      "(let c (a .map (fn [x] (if (== x \"k1\") \"k0\" else x)))) " &
      "[(== a b) (== a c) ($set_size c) (c .contains? \"k1\") " &
      " ($set_size (a .map (fn [x] \"same\")))]",
      "[true false 39 false 1]")

  test "mixed key kinds share one index":
    check_eval("(let m {{0 : \"zero\" 1 : \"one\" 1.5 : \"float\" " &
      "\"s\" : \"str\" #[1 2] : \"list\" #{^a 1} : \"map\" " &
      "true : \"yes\" nil : \"nil\" 0x10000000000000000 : \"big\" " &
      "(quote sym) : \"sym\" 0.0 : \"fz\" -0.0 : \"nz\"}}) " &
      "[($map_size m) (m .get 0) (m .get 1.5) (m .get #[1 2]) " &
      " (m .get #{^a 1}) (m .get nil) " &
      " (m .get (+ 0x10000000000000000 0)) (m .get 0.0) (m .get -0.0) " &
      " (m .get 1.0) (m .get (quote sym))]",
      "[11 \"zero\" \"float\" \"list\" \"map\" \"nil\" \"big\" \"nz\" \"nz\" nil \"sym\"]")

suite "spec — regular expressions from design":
  test "Regex literals are raw and constructor strings escape normally":
    check_eval("[#\"\\d+\" (Regex \"\\\\d+\") (Regex ^flags \"mi\" \"abc\")]",
               "[#\"\\d+\" #\"\\d+\" #\"abc\"im]")

  test "regex sends return Match values and streams":
    check_eval("(var m (#\"(?<word>\\w+)-(\\d+)\" .match \"ab-12 zz\")) " &
               "[m/text m/groups (m/named .get \"word\") m/start m/end]",
               "[\"ab-12\" #[\"ab\" \"12\"] \"ab\" 0 5]")
    check_eval("(var xs ($into (#\"\\d+\" .find_all \"a12b3\") [])) " &
               "[xs/0/text xs/1/text]",
               "[\"12\" \"3\"]")

  test "regex replacement templates and split use PCRE captures":
    check_eval("(#\"(\\w+)=(?<n>\\d+)\" .replace_all \"a=1 b=22\" \"\\\\k<n>\")",
               "\"1 22\"")
    check_eval("(#\"\\s*,\\s*\" .split \"a, b,c\")",
               "[\"a\" \"b\" \"c\"]")

suite "spec — equality and identity from design":
  test "same question mark is scalar identity or heap identity":
    check_eval("(var xs [1]) [(== [1] [1]) (same? [1] [1]) (same? xs xs)]",
               "[true false true]")

  test "hash follows equality for hash-stable values":
    check_eval("[(== ($hash #[1 2]) ($hash ($freeze [1 2]))) " &
               " (== ($hash (quote #(x @line 1 ^a 2))) " &
               "    ($hash (quote #(x @line 99 ^a 2))))]",
               "[true true]")
    check_eval("(try ($hash [1 2]) catch Fault $err/.message)",
               "\"hash expects a hash-stable value\"")
    check_eval("(try ($hash #[($cell 1)]) catch Fault $err/.message)",
               "\"hash expects a hash-stable value\"")

  test "freeze helpers make mutability explicit":
    check_eval("[($freeze_shallow [1 [2]]) " &
               " ($freeze [1 {^a [2]}]) " &
               " ($thaw ($freeze [1 {^a [2]}]))]",
               "[#[1 [2]] #[1 #{^a #[2]}] [1 {^a [2]}]]")
    check_eval("(try ($freeze [($cell 1)]) catch Fault $err/.message)",
               "\"freeze cannot freeze Cell\"")

  test "deep freeze traverses node metadata":
    let frozen = run(compileSource("($freeze `(x @info {^items [1]}))"),
                     newGlobalScope())
    check frozen.meta["info"].isImmutable
    check frozen.meta["info"].mapEntries["items"].isImmutable

  test "Send validation traverses node metadata":
    expect GeneError:
      discard run(compileSource(
        "(var n ($freeze_shallow `(x @state %($cell 1)))) " &
        "(var ch ($channel ^capacity 1)) (ch .send n)"),
        newGlobalScope())

suite "spec — numeric boundaries from design":
  test "Int has mathematical integer semantics":
    check_eval("[(+ 9223372036854775807 1) " &
               " (* 100000000000000000000 100000000000000000000) " &
               " (< 9223372036854775808 9223372036854775809)]",
               "[9223372036854775808 " &
               "10000000000000000000000000000000000000000 " &
               "true]")

  test "// is truncated remainder; sign follows the dividend":
    check_eval("[(// 17 5) (// -17 5) (// 17 -5) (// 10 2) (// 5.5 2.0)]",
               "[2 -2 2 0 1.5]")
    expect GeneError:
      discard run(compileSource("(// 1 0)"), newGlobalScope())
    check_eval("(// 1000000000000000000000000000001 7)", "2")
    check_eval("[(// 1e20 3.0) (// 4294967297.0 4294967296.0) " &
               " (// -6.0 3.0) (// 7 2.0)]", "[1.0 1.0 -0.0 1.0]")
    check_eval("[(// 1.0 0.1) (- 1.0 (* 0.1 ($math/floor (/ 1.0 0.1))))]",
               "[0.09999999999999995 0.0]")
    for divisor in ["0.0", "-0.0"]:
      check_eval_error("(// 7.5 " & divisor & ")", "division by zero")
    check_eval("""
      (var ok true)
      (for a in [-17 0 17 1000000000000000000000000000001]
        (for b in [-7 -2 2 7]
          (set ok (&& ok (== (+ (* b (/ a b)) (// a b)) a)))))
      ok
    """, "true")

  test "remainder matches bounded integral application reductions bit for bit":
    let pairs = run(compileSource("""
      (let results [])
      (fn record [a : F64 b : F64]
        (results .push [a b (// a b) (- a (* b ($math/floor (/ a b))))]))
      (var state 1337.0)
      (fn next [] : F64
        (set state (// (+ (* state 1664525.0) 1013904223.0) 4294967296.0))
        state)
      (repeat 10000
        (let hi (next))
        (let lo (// (next) 2097152.0))
        (record (+ (* hi 2097152.0) lo) (+ (next) 1.0)))
      (for b in [1.0 2.0 3.0 16.0 256.0 4096.0 2400000.0 65536.0 4294967296.0]
        (for a in [0.0 1.0 15.0 255.0 4095.0 2399999.0
                   5759995200001.0 1999999910557600.0 9007199254740991.0]
          (record a b))
        (let multiple (* b ($math/floor (/ 9007199254740990.0 b))))
        (for a in [(- multiple 1.0) multiple (+ multiple 1.0)]
          (record a b)))
      results
    """), newGlobalScope())
    check pairs.listItems.len == 10108
    for pair in pairs.listItems:
      checkpoint "integral remainder inputs: " & pair.print()
      check cast[uint64](pair.listItems[2].floatVal) ==
            cast[uint64](pair.listItems[3].floatVal)

  test "// is an operator, never the empty selector":
    # A selector needs at least one segment, so `//` reads back as the operator
    # symbol; an interior `//` in a path still collapses (design §7.4).
    check_eval("(quote //)", "//")
    check_eval("[(quote a//b) (quote /a/b)]", "[(path a b) (Path \"a\" \"b\")]")

  test "fixed-width integer annotations are range checked":
    check_eval("(fn signed [x : SignedInt] x) " &
               "(fn unsigned [x : UnsignedInt] x) " &
               "[(signed -1) (unsigned 18446744073709551616)]",
               "[-1 18446744073709551616]")
    expect GeneError:
      discard run(compileSource("(fn unsigned [x : UnsignedInt] x) " &
                                "(unsigned -1)"),
                  newGlobalScope())
    check_eval("(fn byte [x : U8] x) [(byte 0) (byte 255)]", "[0 255]")
    expect GeneError:
      discard run(compileSource("(fn byte [x : U8] x) (byte 256)"),
                  newGlobalScope())
    expect GeneError:
      discard run(compileSource("(fn small [x : I8] x) (small -129)"),
                  newGlobalScope())
    expect GeneError:
      discard run(compileSource("(fn fixed [x : I64] x) " &
                                "(fixed 9223372036854775808)"),
                  newGlobalScope())
    check_eval("(fn single [x : F32] x) (single 3.5)", "3.5")
    check_eval("(try (fn single [x : F32] x) (single 1e39) " &
               "catch TypeFault $err/expected)",
               "\"F32\"")
    check_eval("(fn double [x : F64] 1) (double 1e39)", "1")

  test "C ABI scalar annotations are explicit range checked boundaries":
    check_eval("C/Int32", "(c_abi_type Int32)")
    check_eval("(fn int32 [x : C/Int32] x) " &
               "[(int32 -2147483648) (int32 2147483647)]",
               "[-2147483648 2147483647]")
    check_eval("(fn byte [x : C/UInt8] x) [(byte 0) (byte 255)]",
               "[0 255]")
    check_eval("(fn cbool [x : C/Bool] x) (cbool false)", "false")
    check_eval("(fn cstr [x : C/CStr] x) (cstr \"ok\")", "\"ok\"")
    check_eval("(try (fn int32 [x : C/Int32] x) (int32 2147483648) " &
               "catch TypeFault $err/expected)",
               "\"C/Int32\"")
    check_eval("(try (fn cstr [x : C/CStr] x) (cstr \"bad\\0str\") " &
               "catch TypeFault $err/expected)",
               "\"C/CStr\"")

  test "C pointer annotations are opaque checked boundaries":
    var releases = 0
    proc releasePtr(address: pointer) {.nimcall.} =
      inc releases

    let scope = newGlobalScope()
    scope.define("ptr", newCPtr(cast[pointer](0x1234'u), newSym("C/Char")))
    scope.define("const_ptr",
                 newCConstPtr(cast[pointer](0x2345'u), newSym("C/Char")))
    scope.define("owned",
                 newCOwnedPtr(cast[pointer](0x3456'u), releasePtr,
                              newSym("C/Char")))

    check run(compileSource("((fn [p : (C/Ptr C/Char)] p) ptr)"),
              scope).print() == "(c_ptr)"
    check run(compileSource("((fn [p : (C/ConstPtr C/Char)] p) const_ptr)"),
              scope).print() == "(c_const_ptr)"
    check run(compileSource("((fn [p : (C/NullablePtr C/Char)] true) nil)"),
              scope).print() == "true"
    check run(compileSource("((fn [p : (C/OwnedPtr C/Char)] true) owned)"),
              scope).print() == "true"
    expect GeneError:
      discard run(compileSource("((fn [p : (C/Ptr C/Char)] p) const_ptr)"),
                  scope)
    check run(compileSource("[(C/close owned) (C/closed? owned)]"),
              scope).print() == "[nil true]"
    check releases == 1

  test "C slice annotations are opaque pointer-length boundaries":
    let scope = newGlobalScope()
    scope.define("slice", newCSlice(cast[pointer](0x4567'u), 8,
                                    newSym("C/Char")))
    scope.define("empty", newCSlice(nil, 0, newSym("C/Char")))
    scope.define("other", newCSlice(cast[pointer](0x5678'u), 8,
                                    newSym("C/Int32")))

    check run(compileSource("((fn [s : (C/Slice C/Char)] s) slice)"),
              scope).print() == "(c-slice 8)"
    check run(compileSource("((fn [s : (C/Slice C/Char)] s) empty)"),
              scope).print() == "(c-slice null 0)"
    expect GeneError:
      discard run(compileSource("((fn [s : (C/Slice C/Char)] s) other)"),
                  scope)

  test "Buffer annotations are Gene-owned typed storage":
    check_eval("(var b ($buffer C/UInt8 [1 2])) " &
               "[(b .len) (b .get 1) " &
               "(b .set 0 9) (b .to_list)]",
               "[2 2 9 [9 2]]")
    check_eval("((fn [b : (Buffer C/UInt8)] true) " &
               "($buffer C/UInt8 [1 2]))",
               "true")
    check_eval("((fn [b : (Buffer Int)] true) ($buffer [1 2]))", "true")
    # A Gene scalar type names an element type too, not just a C ABI type.
    # This reaches the boundary as a resolved `vkType` value rather than a
    # name, so it exercises the built-in arm of `isInstanceOfType`.
    check_eval("(var b ($buffer Int [1 2 3])) [(b .len) (b .to_list)]",
               "[3 [1 2 3]]")
    check_eval("(var b ($buffer Str [\"a\"])) (b .to_list)", "[\"a\"]")
    expect GeneError:
      discard run(compileSource("($buffer Int [\"a\"])"), newGlobalScope())
    expect GeneError:
      discard run(compileSource("($buffer C/UInt8 [256])"),
                  newGlobalScope())
    expect GeneError:
      discard run(compileSource("((fn [b : (Buffer C/UInt8)] b) " &
                                "($buffer C/Int32 [1]))"),
                  newGlobalScope())

  test "Device buffers are opaque native-compute handles":
    check_eval("(var b ($device/buffer \"mock\" C/Int64 4)) " &
               "[($device/Buffer/backend b) " &
               " ($device/Buffer/elem_type b) " &
               " ($device/Buffer/len b) " &
               " ((fn [buf : device/Buffer] ($device/Buffer/len buf)) b) " &
               " ((fn [buf : (device/Buffer C/Int64)] " &
               "    ($device/Buffer/elem_type buf)) b) " &
               " b]",
               "[\"mock\" C/Int64 4 4 C/Int64 (device-buffer mock C/Int64 4)]")
    expect GeneError:
      discard run(compileSource("($device/buffer nil C/Int64 1)"),
                  newGlobalScope())
    check_eval("(var b ($device/buffer \"mock\" C/Int64 4)) " &
               "(try ((fn [buf : (device/Buffer F64)] buf) b) " &
               "catch TypeFault $err/expected)",
               "\"(device/Buffer F64)\"")

suite "spec — nominal types from design":
  test "child types preserve inherited field schemas":
    expect GeneError:
      discard run(compileSource("(type Animal ^props {^name Str}) " &
                                "(type Dog : Animal ^props {^name Any})"),
                  newGlobalScope())

  test "type body schemas validate positional node body":
    check_eval("(type Note ^props {^text Str}) " &
               "(type Task ^props {^id Int} ^body [Note...]) " &
               "(var t (Task ^id 1 (Note ^text \"a\") (Note ^text \"b\"))) " &
               "[(/id t) (/text (/0 t)) (/text (/1 t))]",
               "[1 \"a\" \"b\"]")
    check_eval("(type Pair ^body [Int Str]) " &
               "(try (Pair 1 2) catch TypeFault $err/where)",
               "\"body field 1 for Pair\"")

  test "type layout promises are reserved":
    expect GeneError:
      discard compileSource("(type Packed ^^sealed ^props {})")

suite "spec — direct construction, new, and ctor (design §7.1.1)":
  test "new invokes the type constructor unless its head collides":
    check_eval("(type Point ^props {^x Int} " &
               "  (ctor [x : Int] (self .put \"x\" x))) " &
               "(var point (new Point 42)) point/x",
               "42")
    check_compile_error("(let new (fn [_] \"shadowed\")) (new Point 42)",
                        "new is a special form")

  test "ctor mutates pre-created self and returns the validated instance":
    check_eval("(type Point ^props {^x F64 ^y F64} " &
               "  (ctor [x : F64, y : F64] " &
               "    (self .put \"x\" x) " &
               "    (self .put \"y\" y))) " &
               "(var p (new Point 10.0 20.0)) [p/x p/y]",
               "[10.0 20.0]")

  test "ctor uses function-style argument matching with named defaults":
    check_eval("(type User ^props {^name Str ^age Int ^active Bool} " &
               "  (ctor [name : Str, ^age : Int = 0, ^active : Bool = true] " &
               "    (self .put \"name\" name) " &
               "    (self .put \"age\" age) " &
               "    (self .put \"active\" active))) " &
               "(var u (new User \"Ada\" ^age 37)) [u/name u/age u/active]",
               "[\"Ada\" 37 true]")

  test "ctor declares checked errors":
    check_eval("(type ValidationError : Error) " &
               " " &
               "(type Port ^props {^value Int} " &
               "  (ctor [n : Int] ^errors [ValidationError] " &
               "    (if (&& (>= n 0) (<= n 65535)) " &
               "      (self .put \"value\" n) " &
               "      else (fail (ValidationError ^_msg \"invalid port\"))))) " &
               "(var ok (new Port 8080)) " &
               "[(try (new Port 99999) catch ValidationError $err/.message) " &
               " ok/value]",
               "[\"invalid port\" 8080]")

  test "new validates the completed instance against the schema":
    check_eval("(type Bad ^props {^v Int} (ctor [] nil)) " &
               "(try (new Bad) catch Fault \"required field unset\")",
               "\"required field unset\"")
    check_eval("(type Sneaky ^props {^a Int} " &
               "  (ctor [] (self .put \"a\" 1) " &
               "           (self .put \"zzz\" 9))) " &
               "(try (new Sneaky) catch Fault \"unknown field\")",
               "\"unknown field\"")
    check_eval("(type Typed ^props {^a Int} " &
               "  (ctor [] (self .put \"a\" \"nope\"))) " &
               "(try (new Typed) catch TypeFault $err/where)",
               "\"field 'a' for Typed\"")

  test "(T ...) is direct data construction and never runs the ctor":
    check_eval("(type Port2 ^props {^value Int} " &
               "  (ctor [n : Int] (self .put \"value\" (* n 2)))) " &
               "(var direct (Port2 ^value 8080)) " &
               "(var made (new Port2 8080)) " &
               "[direct/value made/value]",
               "[8080 16160]")

  test "direct construction still schema-validates on a ctor type":
    check_eval("(type Port3 ^props {^value Int} " &
               "  (ctor [n : Int] (self .put \"value\" n))) " &
               "(try (Port3 ^value \"nope\") catch TypeFault $err/where)",
               "\"field 'value' for Port3\"")
    check_eval("(type Port4 ^props {^value Int} " &
               "  (ctor [n : Int] (self .put \"value\" n))) " &
               "(try (Port4) catch Fault \"missing field\")",
               "\"missing field\"")

  test "typed instance property writes preserve field types":
    check_eval("(type Counter ^props {^n Int}) " &
               "(var counter (Counter ^n 1)) " &
               "[(try (counter .put \"n\" \"bad\") " &
               "  catch TypeFault $err/where) counter/n]",
               "[\"field 'n' for Counter\" 1]")
    check_eval("(type Counter ^props {^n Int}) " &
               "(var counter (Counter ^n 1)) " &
               "[(try (counter .delete \"n\") " &
               "  catch Fault $err/.message) counter/n]",
               "[\"cannot remove required field 'n' from Counter\" 1]")
    check_eval("(type MaybeCounter ^props {^n Int?}) " &
               "(var counter (MaybeCounter ^n 1)) " &
               "(counter .delete \"n\") (counter .props)",
               "{}")

  test "functional updates preserve typed instance schemas":
    check_eval("(type Counter ^props {^n Int}) " &
               "(var counter (Counter ^n 1)) " &
               "[(try ($assoc_in counter /n \"bad\") " &
               "  catch TypeFault $err/where) " &
               " (try ($update_in counter /n (fn [_] \"bad\")) " &
               "  catch TypeFault $err/where) counter/n]",
               "[\"field 'n' for Counter\" \"field 'n' for Counter\" 1]")
    check_eval("(type Counter ^props {^n Int}) " &
               "(try ($assoc_in (quote (data ^n \"bad\")) /head Counter) " &
               " catch TypeFault $err/where)",
               "\"field 'n' for Counter\"")

  test "typed instance body mutation preserves the declared body schema":
    check_eval("(type NamedOnly ^props {^n Int}) " &
               "(var value (NamedOnly ^n 1)) " &
               "[(try (value .set_body [\"undeclared\"]) " &
               "  catch Fault $err/.message) " &
               " (try (value .push \"undeclared\") " &
               "  catch Fault $err/.message) value]",
               "[\"NamedOnly expects 0 body item(s), got 1\" " &
               "\"NamedOnly expects 0 body item(s), got 1\" " &
               "((type NamedOnly) ^n 1)]")
    check_eval("(type Pair ^body [Int Int]) (var pair (Pair 1 2)) " &
               "[(try (pair .set_body [1 \"bad\"]) " &
               "  catch TypeFault $err/where) pair]",
               "[\"body field 1 for Pair\" ((type Pair) 1 2)]")

  test "the immutable node reader preserves typed-instance immutability":
    check_eval("(type Counter ^props {^n Int}) " &
               "(var counter #(Counter ^n 1)) " &
               "[(try (counter .put \"n\" 2) " &
               "  catch Fault $err/.message) counter]",
               "[\"cannot mutate immutable Node\" #((type Counter) ^n 1)]")

  test "construct_type validates a runtime map against one real type schema":
    check_eval("(type Request ^props {^name Str ^count Int?}) " &
               "(var request_type Request) " &
               "($construct_type request_type {^name \"build\" ^count 2})",
               "((type Request) ^name \"build\" ^count 2)")
    check_eval("(type Request ^props {^name Str}) " &
               "(try ($construct_type Request {^name 7}) " &
               " catch TypeFault $err/where)",
               "\"field 'name' for Request\"")

  test "types reflect their closed property schema as Gene data":
    check_eval("(type Request ^props {^name Str ^count Int?}) " &
               "(var f (Request .fields)) " &
               "[(Request .name) f/0/name f/0/optional f/0/type " &
               " f/1/name f/1/optional f/1/type]",
               "[\"Request\" \"name\" false Str \"count\" true Int?]")

  test "new fails when the type hierarchy has no ctor":
    check_eval("(type Plain ^props {^name Str ^age Int}) " &
               "(try (new Plain ^name \"Ada\" ^age 37) " &
               " catch Fault $err/.message)",
               "\"type Plain has no constructor\"")
    check_eval("(try (new 5) catch Fault \"not a type\")",
               "\"not a type\"")

  test "child ctor covers inherited schema; parent ctor is not chained":
    check_eval("(type Animal ^props {^name Str}) " &
               "(type Dog : Animal ^props {^breed Str} " &
               "  (ctor [name : Str, breed : Str] " &
               "    (self .put \"name\" name) " &
               "    (self .put \"breed\" breed))) " &
               "(var d (new Dog \"Rex\" \"Lab\")) [d/name d/breed]",
               "[\"Rex\" \"Lab\"]")

  test "new inherits the nearest ancestor ctor":
    check_eval("(type Animal ^props {^name Str} " &
               "  (ctor [name : Str] (self .put \"name\" name))) " &
               "(type Dog : Animal) " &
               "(var dog (new Dog \"Rex\")) dog",
               "((type Dog) ^name \"Rex\")")

  test "ctor fills body fields through mutable node APIs":
    check_eval("(type Pair ^body [Int Int] " &
               "  (ctor [a : Int, b : Int] " &
               "    (self .push a) " &
               "    (self .push b))) " &
               "(var pr (new Pair 1 2)) [pr/0 pr/1]",
               "[1 2]")
    check_eval("(type Solo ^body [Int] (ctor [] nil)) " &
               "(try (new Solo) catch Fault \"body count\")",
               "\"body count\"")

  test "a type defines at most one ctor":
    expect GeneError:
      discard compileSource("(type T ^props {} (ctor [] nil) (ctor [] nil))")

  test "in-progress instances cannot escape construction":
    check_eval("(var leaked nil) " &
               "(type T ^props {^x Int} " &
               "  (ctor [] (set leaked self) " &
               "    (self .put `x 1))) " &
               "[(try (new T) catch Fault \"blocked\") leaked]",
               "[\"blocked\" nil]")
    check_eval("(var box ($cell nil)) " &
               "(type T ^props {^x Int} " &
               "  (ctor [] (box .set self) " &
               "    (self .put `x 1))) " &
               "[(try (new T) catch Fault \"blocked\") (box .get)]",
               "[\"blocked\" nil]")
    check_eval("(type T ^props {^x Int} " &
               "  (ctor [] [self] (self .put `x 1))) " &
               "(try (new T) catch Fault \"blocked\")",
               "\"blocked\"")
    check_eval("(type T : Error ^props {^x Int} " &
               "  (ctor [] (fail self)) " &
               "  (message message [] : Str ^errors [] ^^override \"constructing\")) " &
               "(try (new T) catch T \"leaked\" catch Fault \"blocked\")",
               "\"blocked\"")
    expect GeneError:
      discard run(compileSource(
        "(type T ^props {^x Int} (ctor [] (panic self))) (new T)"),
        newGlobalScope())
    check_eval("(var leaked nil) " &
               "(type T ^props {^x Int} " &
               "  (ctor [] (set leaked (fn [] self)) " &
               "    (self .put `x 1))) " &
               "[(try (new T) catch Fault \"blocked\") leaked]",
               "[\"blocked\" nil]")
    check_eval("(type T ^props {^x Int} " &
               "  (message inspect [self] self/x) " &
               "  (ctor [] (self .inspect) " &
               "    (self .put `x 1))) " &
               "(try (new T) catch Fault \"blocked\")",
               "\"blocked\"")
    check_eval("(type T ^props {^x Int} " &
               "  (ctor [] (spawn self) " &
               "    (self .put `x 1))) " &
               "(try (new T) catch Fault \"blocked\")",
               "\"blocked\"")
    check_eval("(var ch ($channel ^capacity 1)) " &
               "(type T ^props {^x Int} ^impl [Send] " &
               "  (ctor [] (ch .send self) " &
               "    (self .put `x 1))) " &
               "(impl Send for T) " &
               "(try (new T) catch Fault \"blocked\")",
               "\"blocked\"")

  test "successful construction clears the publication guard":
    check_eval("(type T ^props {^x Int} ^impl [Send] " &
               "  (ctor [] (self .put \"x\" 1))) " &
               "(impl Send for T) " &
               "(var ch ($channel ^capacity 1)) (var value (new T)) " &
               "(ch .send value) " &
               "(var received (ch .recv)) received/x",
               "1")

  test "failed construction unwinds ensure cleanup":
    check_eval("(type Boom : Error) " &
               " (var cleaned ($cell false)) " &
               "(type T ^props {^x Int} " &
               "  (ctor [] " &
               "    (try (fail (Boom ^_msg \"bad\")) " &
               "      ensure (cleaned .set true)))) " &
               "(try (new T) catch Boom nil) (cleaned .get)",
               "true")

suite "spec — native wrapper types (design §16.6)":
  test "^repr native_wrapper marks the type and admits only ctor construction":
    check_eval("(type Conn ^repr native_wrapper ^props {^handle Str} " &
               "  (ctor [h : Str] (set self/handle h))) " &
               "(var c (new Conn \"H\")) [c/handle ($head c)]",
               "[\"H\" (type Conn)]")
    check_eval("(type Conn ^repr native_wrapper ^props {^handle Str} " &
               "  (ctor [h : Str] (set self/handle h))) " &
               "(try (Conn ^handle \"junk\") catch Fault $err/.message)",
               "\"direct construction cannot construct Conn: it is a native " &
               "wrapper; construct it with (new Conn ...)\"")

  test "every other construction path rejects a native wrapper head":
    # Each of these would otherwise mint a value that passes the `Conn`
    # nominal boundary while carrying no native payload.
    check_eval("(type Conn ^repr native_wrapper ^props {^handle Str} " &
               "  (ctor [h : Str] (set self/handle h))) " &
               "[(try ($construct_type Conn {^handle \"x\"}) catch Fault \"no\") " &
               " (try `(%Conn ^handle \"x\") catch Fault \"no\") " &
               " (try ($assoc_in (quote (data ^handle \"x\")) /head Conn) " &
               "  catch Fault \"no\")]",
               "[\"no\" \"no\" \"no\"]")

  test "wrapper fields are initializer-only after construction":
    check_eval("(type Conn ^repr native_wrapper ^props {^handle Str} " &
               "  (ctor [h : Str] (set self/handle h))) " &
               "(var c (new Conn \"H\")) " &
               "[(try (set c/handle \"junk\") catch Fault $err/.message) " &
               " (try (c .put `handle \"junk\") catch Fault \"no\") " &
               " (try ($assoc_in c /handle \"junk\") catch Fault \"no\") " &
               " c/handle]",
               "[\"cannot set field 'handle' on Conn: native wrapper fields " &
               "are initializer-only\" \"no\" \"no\" \"H\"]")

  test "the wrapper rule is inherited through the nominal parent":
    # A Gene-side subtype may add messages and impls; it must not reopen
    # construction on the parent's native payload.
    check_eval("(type Conn ^repr native_wrapper ^props {^handle Str} " &
               "  (ctor [h : Str] (set self/handle h))) " &
               "(type Tagged : Conn " &
               "  (message tag [self] : Str self/handle)) " &
               "[(try (Tagged ^handle \"x\") catch Fault \"no\") " &
               " ((new Tagged \"H\") .tag)]",
               "[\"no\" \"H\"]")

  test "^repr accepts only the native_wrapper marker":
    expect GeneError:
      discard compileSource("(type T ^repr packed ^props {^n Int})")
    expect GeneError:
      discard compileSource("(type T ^^sealed ^props {^n Int})")

  test "in-tree native surfaces are wrapper types":
    check_eval("(try (SqliteDb) catch Fault $err/.message)",
               "\"direct construction cannot construct SqliteDb: it is a " &
               "native wrapper; construct it with (new SqliteDb ...)\"")
    check_eval("(import $db/sqlite/[open Db]) (var c (open \":memory:\")) " &
               "[(try (set c/handle \"junk\") catch Fault \"no\") " &
               " (try ($assoc_in c /backend \"junk\") catch Fault \"no\") " &
               " c/backend]",
               "[\"no\" \"no\" \"sqlite\"]")

  test "Bytes round-trip through a blob column":
    # A blob bound as text stops at the first NUL and re-interprets the rest as
    # UTF-8, so a binary payload came back truncated rather than raising. These
    # bytes are chosen to fail that way: a NUL, a byte above 0x7F, and a byte
    # after the NUL that a truncating read would drop.
    check_eval("(import $db/sqlite/[open Db]) (var c (open \":memory:\")) " &
               "(c .Db:exec \"create table b (k integer primary key, v blob)\") " &
               "(var payload ($binary/from_list [0 128 255 65])) " &
               "(c .Db:execute \"insert into b values (?, ?)\" 1 payload) " &
               "(var rows (c .Db:query \"select v from b where k = 1\")) " &
               "($binary/to_list rows/0/v)",
               "[0 128 255 65]")
  test "an empty blob reads back as empty Bytes, not nil":
    # sqlite ignores the length when the data pointer is NULL and stores SQL
    # NULL instead, so an empty payload needs a non-NULL pointer to survive as
    # a blob.
    check_eval("(import $db/sqlite/[open Db]) (var c (open \":memory:\")) " &
               "(c .Db:exec \"create table b (k integer primary key, v blob)\") " &
               "(c .Db:execute \"insert into b values (?, ?)\" 1 " &
               "  ($binary/from_list [])) " &
               "(var rows (c .Db:query \"select v from b where k = 1\")) " &
               "($binary/size rows/0/v)",
               "0")

  test "shipped wrappers declare their schema, including the handle flavour":
    # The backends build through the same validated factory an extension uses,
    # so `Type/fields` reports what the value really holds instead of `[]`.
    check_eval("(var f (SqliteDb .fields)) [f/0/name f/0/type f/1/name]",
               "[\"handle\" (C/OwnedPtr sqlite3) \"backend\"]")
    check_eval("(var f (PostgresDb .fields)) f/0/type",
               "(C/OwnedPtr PGconn)")

  test "native receivers are admitted by Type identity, never by name":
    # The guard turns a prop into an index into a native session table, so a
    # look-alike declaration must not reach state the program never opened.
    check_eval("(import $terminal/[write]) " &
               "(type TerminalSession ^props {^id Int ^closed Any}) " &
               "(var fake (TerminalSession ^id 1 ^closed ($cell false))) " &
               "(try (write fake ^bytes \"x\") catch Error $err/.message)",
               "\"terminal/write expects a terminal/Session\"")

  test "deep freeze rejects a wrapper; shallow freeze and thaw pass it through":
    # Deep freeze is a promise about everything reachable, and a live handle
    # cannot keep it: the `closed` Cell and the pointer still change through the
    # original. Shallow freeze promises only that the container's own structure
    # is fixed, which a completed wrapper already satisfies.
    check_eval("(import $db/sqlite/[open]) (var c (open \":memory:\")) " &
               "(try ($freeze c) catch Fault $err/.message)",
               "\"freeze cannot freeze SqliteDb: a native wrapper owns " &
               "native state; freeze_shallow returns it unchanged\"")
    check_eval("(import $db/sqlite/[open]) (var c (open \":memory:\")) " &
               "(try ($freeze [c]) catch Fault \"rejected through a container\")",
               "\"rejected through a container\"")
    check_eval("(import $db/sqlite/[open]) (var c (open \":memory:\")) " &
               "[(same? c ($thaw c)) (same? c ($freeze_shallow c))]",
               "[true true]")

suite "spec — sequence indexing by integral Float (§7.4)":
  test "an integral Float indexes a List for both read and write":
    # The web profile lowers an `F64` index to `xs[i]`, which JavaScript
    # accepts. Without this the same source reads a list in the browser and
    # yields `void` on the VM — silently, because `void` is a legal value.
    check_eval("(var l [10 20 30]) (var i 1.0) l/%i", "20")
    check_eval("(var l [10 20 30]) (var i 1.0) (set l/%i 99) l", "[10 99 30]")
    check_eval("(var l [10 20 30]) (var i 1) l/%i", "20")
  test "a non-integral Float names no element":
    check_eval("(var l [10 20 30]) (var i 1.5) l/%i", "nil")
    check_runtime_error("(var l [10 20 30]) (var i 1.5) (set l/%i 9)",
                        "whole-number index")

  test "a negative index counts from the end":
    # design §1/§2 spell `users/-1/name` as an index segment, and the VM applies
    # it to every indexed container through `readIndex`/`updateIndex`. The web
    # profile emitted a bare `a[i]`, where JS reads `undefined` and *writes* an
    # expando the array never sees — the same silent per-backend split the suite
    # above exists for, and the harder one, because both sides returned a
    # plausible number. Agreement is carried by `tests/transpile/fixtures.json`
    # (`index.*`); these pin the VM half.
    check_eval("(var l [10 20 30]) l/-1", "30")
    check_eval("(var l [10 20 30]) (var i -2.0) l/%i", "20")
    check_eval("(var l [10 20 30]) (set l/-1 99) l", "[10 20 99]")
    check_eval("(var b ($buffer F64 3.0)) (b .set -1.0 7.0) (b .get 2.0)",
               "7.0")
    check_eval("(var b ($buffer F64 3.0)) (b .set 2.0 7.0) (b .get -1.0)",
               "7.0")

  test "an out-of-range write raises where an out-of-range read is nil":
    # `readIndex` yields `void` and `updateIndex` raises; the asymmetry is
    # deliberate and the web profile now matches it rather than growing the
    # array or dropping the store on the floor.
    check_eval("(var l [10 20 30]) l/9", "nil")
    check_runtime_error("(var l [10 20]) (set l/9 5)", "index out of range")
    check_runtime_error("(var b ($buffer F64 3.0)) (b .set 9.0 1.0)",
                        "Buffer/set index out of range")
    check_runtime_error("(var b ($buffer F64 3.0)) (b .set -9.0 1.0)",
                        "Buffer/set index out of range")

suite "spec — bulk buffer moves":
  # `fill` and `copy_from` are not conveniences over a `set` loop; they do
  # less work. The loop re-checks the element type and re-decodes the index once
  # per element and pays an interpreter dispatch for each, where these check
  # once and then move elements — measured at D=512, 348x for the fill and 150x
  # for the copy. Both are emitted as `TypedArray.fill` / `.set` in the web
  # profile, so the same source is bulk on both backends.
  test "fill writes a whole buffer, or a half-open range of one":
    check_eval("(var b ($buffer F64 4.0)) (b .fill 7.0) (b .to_list)",
               "[7.0 7.0 7.0 7.0]")
    check_eval("(var b ($buffer F64 4.0)) (b .fill 7.0 1.0 3.0) (b .to_list)",
               "[0.0 7.0 7.0 0.0]")
    check_eval("(var b ($buffer F64 4.0)) (b .fill 7.0 2.0 2.0) (b .to_list)",
               "[0.0 0.0 0.0 0.0]")
  test "fill checks the element once, against the buffer's type":
    check_runtime_error("(var b ($buffer F64 3.0)) (b .fill \"x\")",
                        "Buffer/fill item")
  test "copy_from copies a whole buffer only into an equal-length one":
    check_eval("(var a ($buffer F64 3.0)) (a .fill 5.0) " &
               "(var b ($buffer F64 3.0)) (b .copy_from a) (b .to_list)",
               "[5.0 5.0 5.0]")
    check_runtime_error("(var a ($buffer F64 2.0)) (var b ($buffer F64 3.0)) " &
                        "(b .copy_from a)",
                        "equal lengths")
  test "copy_from takes a source range and a destination offset":
    check_eval("(var a ($buffer F64 4.0)) (a .fill 1.0 0.0 2.0) " &
               "(a .fill 2.0 2.0 4.0) " &
               "(var b ($buffer F64 4.0)) (b .copy_from a 2.0 4.0 1.0) " &
               "(b .to_list)",
               "[0.0 2.0 2.0 0.0]")
    check_runtime_error("(var a ($buffer F64 4.0)) (var b ($buffer F64 4.0)) " &
                        "(b .copy_from a 0.0 4.0 2.0)",
                        "do not fit")
  test "copy_from onto itself moves rather than smears":
    # A forward loop would read slots it had already written and repeat the
    # first two elements down the buffer. The VM picks the copy direction and
    # the web profile inherits the same guarantee from `TypedArray.set`, which
    # is specified to clone when source and destination share a buffer.
    check_eval("(var a ($buffer F64 6.0)) " &
               "(var i 0.0) (while (< i 6.0) (a .set i (+ i 1.0)) " &
               "  (set i (+ i 1.0))) " &
               "(a .copy_from a 0.0 4.0 2.0) (a .to_list)",
               "[1.0 2.0 1.0 2.0 3.0 4.0]")
  test "a range endpoint past the end is an error, not a clamp":
    check_runtime_error("(var b ($buffer F64 3.0)) (b .fill 1.0 0.0 9.0)",
                        "range endpoint is out of range")
    check_runtime_error("(var b ($buffer F64 3.0)) (b .fill 1.0 2.0 1.0)",
                        "before start")

suite "spec — loop body scoping from design (§9)":
  test "a var in a loop body is one declaration run many times":
    # Each iteration starts fresh, even when the compiler reuses a slot.
    check_eval("(var i 0) (var acc []) " &
               "(while (< i 3) (var x (* i 2)) (acc .push x) (set i (+ i 1))) " &
               "acc",
               "[0 2 4]")
    check_eval("(fn f [] (var i 0) (var acc []) " &
               "  (while (< i 3) (var x (* i 2)) (acc .push x) (set i (+ i 1))) " &
               "  acc) (f)",
               "[0 2 4]")
    check_eval("(var acc []) (for i in [0 1 2] (var x (* i 2)) (acc .push x)) acc",
               "[0 2 4]")
  test "try and ensure see the current iteration":
    let body = "(var i 0) (var acc []) (var cleaned []) " &
               "(while (< i 3) " &
               "  (try (var x (* i 2)) (acc .push x) " &
               "    catch Error (fail $err) " &
               "    ensure (var item i) (cleaned .push item)) " &
               "  (set i (+ i 1))) [acc cleaned]"
    check_eval(body, "[[0 2 4] [0 1 2]]")
    check_eval("(fn f [] " & body & ") (f)", "[[0 2 4] [0 1 2]]")
    check_eval("(var i 0) (var acc []) " &
               "(repeat 3 (try (try (var x i) (acc .push x) ensure nil) " &
               "  ensure (var next (+ i 1)) (set i next))) acc",
               "[0 1 2]")
  test "try subchunks retain strict declarations outside shared loop scope":
    check_runtime_error("(try (var x 1) (var x 2) x)", "duplicate binding")
    check_runtime_error("(try nil ensure (var x 1) (var x 2))", "duplicate binding")
    check_runtime_error("(var i 0) (while (< i 1) " &
                        "  (try (var f (fn [] (var x 1) (var x 2) x)) (f)) " &
                        "  (set i (+ i 1)))", "duplicate binding")
    check_runtime_error("(var i 0) (while (< i 1) " &
                        "  (try (fail (RuntimeFault ^_msg \"probe\")) " &
                        "    catch RuntimeFault (var x 1) (var x 2)) " &
                        "  (set i (+ i 1)))", "duplicate binding")
  test "a genuine redeclaration is still an error":
    check_runtime_error("(fn f [] (var x 1) (var x 2) x) (f)", "duplicate binding")
    check_runtime_error("(var y 1) (var y 2) y", "duplicate binding")
  test "branch shadowing and nested functions keep the strict rule":
    # Sibling arms can reuse a local without exporting it or hiding the outer one afterward.
    check_eval("(fn f [c] (let x 3) [(if c (var x 1) x else (var x 2) x) x]) " &
               "[(f true) (f false)]", "[[1 3] [2 3]]")
    # A function defined inside a loop starts at loop depth zero, so its own
    # body still rejects a real duplicate.
    check_runtime_error("(var i 0) " &
                        "(while (< i 1) (var g (fn [] (var z 1) (var z 2) z)) " &
                        "  (g) (set i (+ i 1)))",
                        "duplicate binding")

suite "spec — gene/bit and gene/binary from design (§7.9)":
  test "bitwise operations work over Int":
    check_eval("[($bit/and 12 10) ($bit/or 12 10) ($bit/xor 12 10)]",
               "[8 14 6]")
    check_eval("[($bit/shl 1 8) ($bit/shr 256 8) ($bit/not 0)]",
               "[256 1 -1]")
  test "shr is logical, so a checksum's high byte survives":
    # An arithmetic shift would sign-extend and corrupt every masked byte.
    check_eval("($bit/shr -1 56)", "255")
  test "shift counts outside 0..63 are rejected":
    check_runtime_error("($bit/shl 1 64)", "0..63")
    check_runtime_error("($bit/shr 1 -1)", "0..63")
    check_runtime_error("($bit/sar 1 64)", "0..63")
    check_runtime_error("($bit/rotl 1 64)", "0..63")
    check_runtime_error("($bit/set 0 64)", "0..63")
    check_runtime_error("($bit/shl 1)", "expects 2 arguments, got 1")
  test "and, or, and xor take any number of arguments":
    check_eval("[($bit/or 1 2 4) ($bit/and 15 7 3) ($bit/xor 1 2 4 1)]",
               "[7 3 6]")
    check_eval("[($bit/and) ($bit/or) ($bit/xor)]", "[-1 0 0]")
    check_eval("[($bit/and 5) ($bit/or 5) ($bit/xor 5)]", "[5 5 5]")
    check_eval("(var flags [1 4 8]) ($bit/or flags...)", "13")
  test "a non-Int or an Int outside 64 bits is a TypeFault":
    # Reading a big Int as int64 used to end the process.
    check_runtime_error("($bit/and 1 1.5)", "expected a 64-bit Int")
    for call in ["($bit/and 9223372036854775808 1)",
                 "($bit/or 1 2 -9223372036854775809)",
                 "($bit/not 9223372036854775808)",
                 "($bit/shl 9223372036854775808 1)",
                 "($bit/shl 1 9223372036854775808)",
                 "($bit/popcount 9223372036854775808)"]:
      check_runtime_error(call, "outside the signed 64-bit range")
      check_eval("(try " & call & " catch TypeFault $err/expected)",
                 "\"a 64-bit Int\"")
  test "shl drops the bits it moves past bit 63":
    check_eval("[($bit/shl 1 63) ($bit/shl 3 63) ($bit/shl 5 0)]",
               "[-9223372036854775808 -9223372036854775808 5]")
  test "sar keeps the sign and shr does not":
    check_eval("[($bit/sar -8 1) ($bit/sar -1 63) ($bit/sar 8 1) ($bit/sar -7 1)]",
               "[-4 -1 4 -4]")
    check_eval("($bit/shr -8 1)", "9223372036854775804")
  test "rotations wrap around 64 bits":
    check_eval("[($bit/rotl 1 63) ($bit/rotl -9223372036854775808 1) " &
               "($bit/rotr 1 1) ($bit/rotl 5 0) ($bit/rotr 5 0)]",
               "[-9223372036854775808 1 -9223372036854775808 5 5]")
    check_eval("($bit/rotr ($bit/rotl 123456789 17) 17)", "123456789")
  test "bit counts cover zero and negative values":
    check_eval("[($bit/popcount 0) ($bit/popcount 7) ($bit/popcount -1)]",
               "[0 3 64]")
    check_eval("[($bit/leading_zeros 0) ($bit/leading_zeros 1) " &
               "($bit/leading_zeros -1)]", "[64 63 0]")
    check_eval("[($bit/trailing_zeros 0) ($bit/trailing_zeros 8) " &
               "($bit/trailing_zeros -9223372036854775808)]", "[64 3 63]")
  test "single bits can be tested, set, and cleared":
    check_eval("[($bit/test? 5 2) ($bit/test? 5 1) ($bit/test? -1 63)]",
               "[true false true]")
    check_eval("[($bit/set 5 1) ($bit/set 5 0) ($bit/set 0 63)]",
               "[7 5 -9223372036854775808]")
    check_eval("[($bit/clear 7 1) ($bit/clear 5 1) ($bit/clear -1 63)]",
               "[5 5 9223372036854775807]")
  test "Bytes round-trip through a List of Int":
    check_eval("($binary/from_list [137 80 78 71])", "#B16#89504e47")
    check_eval("($binary/to_list ($binary/from_list [1 2 255]))", "[1 2 255]")
    check_eval("($binary/size ($binary/from_list [1 2 3]))", "3")
    check_eval("($binary/get ($binary/from_list [9 8 7]) 1)", "8")
  test "Bytes bridge to and from a (Buffer U8)":
    # `Bytes` does not exist in the web profile and `(Buffer U8)` does, so a
    # codec both backends run works over the buffer and converts only at the
    # VM's I/O boundary. Without this pair the conversion goes through a Gene
    # list of one element per byte, which for a 16 KB message is 16,384 boxed
    # values allocated and discarded.
    check_eval("(($binary/to_buffer ($binary/from_list [1 2 255])) .to_list)",
               "[1 2 255]")
    check_eval("(($binary/to_buffer ($binary/from_list [7])) .elem_type)",
               "U8")
    check_eval("(var b ($buffer U8 3)) (b .set 0 137) (b .set 1 80) " &
               "(b .set 2 71) (b .to_bytes)",
               "#B16#895047")
    # Round trip, both directions, including the byte values a text encoding
    # could not carry.
    check_eval("(($binary/to_buffer " &
               "(($binary/to_buffer ($binary/from_list [0 128 254 255])) " &
               ".to_bytes)) .to_list)",
               "[0 128 254 255]")
    check_eval("(($binary/to_buffer ($binary/from_list [])) .to_list)", "[]")
  test "Buffer/to_bytes accepts only U8":
    # Any wider element has an endianness, and a conversion that silently
    # picked one would be a portability bug that shows up as garbled data on
    # one machine. The `binary/put_*` codecs state their byte order; this
    # refuses rather than guessing.
    check_runtime_error("(($buffer F32 2) .to_bytes)", "(Buffer U8)")
    check_runtime_error("(($buffer U16 2) .to_bytes)", "(Buffer U16)")
    # A list-built buffer is not untyped: the element type is *inferred*, so
    # this reports `(Buffer Int)` rather than "untyped". Worth pinning, because
    # `Int` is the one element type whose values would each fit in a byte and
    # so is the likeliest thing to be silently accepted.
    check_runtime_error("(($buffer [1 2]) .to_bytes)", "(Buffer Int)")
  test "Bytes concatenate and slice":
    check_eval("($binary/concat [($binary/from_list [1 2]) " &
               "($binary/from_list [3])])",
               "#B16#010203")
    check_eval("($binary/slice ($binary/from_list [1 2 3 4]) 1 2)",
               "#B16#0203")
  test "Bytes carry a string's UTF-8 encoding":
    check_eval("($binary/from_str \"Hi\")", "#B16#4869")
    check_eval("($binary/to_str ($binary/from_str \"Hi\"))", "\"Hi\"")
  test "out-of-range bytes and indices are rejected":
    check_runtime_error("($binary/from_list [256])", "0..255")
    check_runtime_error("($binary/from_list [-1])", "0..255")
    check_runtime_error("($binary/get ($binary/from_list [1]) 5)",
                        "out of range")
    check_runtime_error("($binary/slice ($binary/from_list [1 2]) 1 5)",
                        "out of bounds")
  test "Bytes carry numbers, little-endian at a byte offset":
    # Little-endian always: it is what every architecture Gene targets stores
    # natively and what `DataView` defaults to in the web profile.
    check_eval("($binary/put_u16 513)", "#B16#0102")
    check_eval("($binary/put_u32 1)", "#B16#01000000")
    check_eval("($binary/get_u16 ($binary/put_u16 65535) 0)", "65535")
    check_eval("($binary/get_u32 ($binary/put_u32 4294967295) 0)", "4294967295")
    check_eval("($binary/get_f64 ($binary/put_f64 0.1) 0)", "0.1")
  test "i32 is two's complement, so a negative coordinate round-trips":
    check_eval("($binary/get_i32 ($binary/put_i32 -1) 0)", "-1")
    check_eval("($binary/get_i32 ($binary/put_i32 -2147483648) 0)",
               "-2147483648")
    check_eval("($binary/get_i32 ($binary/put_i32 2147483647) 0)", "2147483647")
  test "the offset is in bytes, so mixed-width records read correctly":
    # A `u8` tag then a `u32` puts the second field at offset 1, which no
    # per-element index could name.
    check_eval("(var b ($binary/concat [($binary/put_u8 7) " &
               "($binary/put_u32 305419896)])) " &
               "[($binary/get b 0) ($binary/get_u32 b 1)]",
               "[7 305419896]")
  test "put_f32 is lossy and says so; get_f32 widens without further loss":
    # Half the width for values that do not need the precision is the point.
    check_eval("($binary/get_f32 ($binary/put_f32 0.5) 0)", "0.5")
    check_eval("(== ($binary/get_f32 ($binary/put_f32 0.1) 0) 0.1)", "false")
  test "an out-of-range number raises rather than wrapping":
    # A silently truncated node id is a corrupt world that reads back cleanly,
    # which is the worst shape a storage bug can take.
    check_runtime_error("($binary/put_u8 256)", "out of range")
    check_runtime_error("($binary/put_u16 -1)", "out of range")
    check_runtime_error("($binary/put_i32 2147483648)", "out of range")
    check_runtime_error("($binary/put_u32 4294967296)", "out of range")
  test "reading past the end raises rather than inventing bytes":
    check_runtime_error("($binary/get_u32 ($binary/put_u16 1) 0)",
                        "past the end")
    check_runtime_error("($binary/get_u16 ($binary/put_u16 1) -1)",
                        "past the end")

suite "spec — gene/math from design (§7.8)":
  test "rounding is kind-preserving":
    # Float in, Float out: `(== 1 1.0)` is false, and the web profile lowers
    # Int to bigint, so a rounding step that changed kind would break both.
    check_eval("[($math/floor 3.7) ($math/ceil 3.2) ($math/trunc -3.9)]",
               "[3.0 4.0 -3.0]")
    check_eval("[($math/floor 3) ($math/ceil 3) ($math/round 3)]", "[3 3 3]")
    check_eval("($math/round 2.5)", "3.0")
  test "to_int and to_float are the explicit numeric conversions":
    # §7.4 makes every mixed operation an error, so the hop between kinds has
    # to be written down. Rounding stays kind-preserving; these are how a
    # caller asks for the other kind.
    check_eval("[($to_int 3.7) ($to_int -2.9) ($to_int 42)]", "[3 -2 42]")
    check_eval("($to_int ($math/floor 3.7))", "3")
    check_eval("[($to_float 3) ($to_float 3.0)]", "[3.0 3.0]")
    # Out of range raises rather than wrapping or saturating, for the same
    # reason a domain violation does.
    check_runtime_error("($to_int 1e30)", "out of Int range")
    check_runtime_error("($to_int \"x\")", "expected Int or Float")
    check_runtime_error("($to_float \"x\")", "expected Int or Float")
  test "a native's TypeFault belongs to the running application":
    # A native that raises with no scope must build the running program's
    # TypeFault. `gene run` gives each program its own application, and a
    # TypeFault from the process default one failed Error/Fault admission
    # ("Error admission expected value of an Error or Fault type").
    let scope = newGlobalScope(newApplication(getTempDir()))
    let caught = run(compileSource(
      "[(try ($to_int \"x\") catch TypeFault $err/where) " &
      "(try ($to_float \"x\") catch Fault $err/where)]"), scope)
    check caught.print() == "[\"to_int\" \"to_float\"]"
  test "fail with text raises an AdHocError":
    # `(fail "message")` is `(fail (AdHocError ^_msg "message"))`: an Error,
    # catchable by its type, never a Fault.
    check_eval("[(try (fail \"boom\") catch AdHocError $err/.message) " &
      "(try (fail \"x\") catch Error \"error\") " &
      "(try (fail \"x\") catch Fault \"fault\" catch Error \"error\")]",
      "[\"boom\" \"error\" \"error\"]")
    check_eval("(let who \"Ada\") (try (fail $\"no ${who}\") catch AdHocError $err/.message)",
      "\"no Ada\"")
    check_eval("(try (fail (AdHocError ^_msg \"direct\")) catch AdHocError $err/.message)",
      "\"direct\"")
    check_eval_error("(fail \"uncaught\")", "uncaught")
    check_eval_error("(fail 42)", "Error admission")
  test "fail with text is an AdHocError in a declared error row":
    check_eval("(fn f [] : Nil ^errors [AdHocError] (fail \"x\")) " &
      "(try (f) catch AdHocError \"caught\")", "\"caught\"")
    check_eval_error("(fn g [] : Nil ^errors [IoError] (fail \"x\")) (g)",
      "raised an undeclared error")
    check_eval_error("(mod checked ^errors_mode strict) " &
      "(fn g [] : Nil ^errors [IoError] (fail \"x\"))",
      "may raise [AdHocError]")
    check_eval("(mod checked ^errors_mode strict) " &
      "(fn g [] : Nil ^errors [AdHocError] (fail \"x\")) " &
      "(try (g) catch AdHocError \"declared\")", "\"declared\"")
  test "abs and sign preserve kind":
    check_eval("[($math/abs -4) ($math/abs -4.5) ($math/abs 4)]", "[4 4.5 4]")
    check_eval("[($math/sign -9) ($math/sign 0.0) ($math/sign 2.5)]",
               "[-1 0.0 1.0]")
  test "transcendental functions return Float":
    check_eval("[($math/sqrt 16.0) ($math/sqrt 16) ($math/pow 2 10)]",
               "[4.0 4.0 1024.0]")
    check_eval("[($math/sin 0.0) ($math/cos 0.0) ($math/hypot 3 4)]",
               "[0.0 1.0 5.0]")
  test "pow of zero to a negative power is a division by zero":
    for base in ["0", "0.0", "-0.0"]:
      check_eval_error("($math/pow " & base & " -1)", "division by zero")
    check_eval_error("($math/pow 0 -0.5)", "division by zero")
    check_eval("[($math/pow 0 0) ($math/pow 0 2) ($math/pow 2 -1)]",
               "[1.0 0.0 0.5]")
  test "math functions raise instead of returning a new inf or nan":
    # Overflow from finite arguments, and a NaN from arguments that were not NaN.
    for call in ["($math/exp 1000)", "($math/pow 10 400)", "($math/pow 10.0 400.0)",
                 "($math/hypot 1.7e308 1.7e308)"]:
      check_eval_error(call, "result is out of range")
    for call in ["($math/pow -8 0.5)", "($math/sin inf)", "($math/cos -inf)",
                 "($math/tan inf)"]:
      check_eval_error(call, "has no numeric result")
    # Arguments that are already inf or nan pass through.
    check_eval("[($math/exp -inf) ($math/exp inf) ($math/pow inf 2) " &
               " ($math/pow 2 inf) ($math/pow inf 0) ($math/hypot inf 1)]",
               "[0.0 inf inf inf 1.0 inf]")
    check_eval("(!= ($math/exp nan) ($math/exp nan))", "true")
    # Plain arithmetic is not checked.
    check_eval("[(* 1e308 10) (- inf inf)]", "[inf nan]")
  test "min, max, and clamp keep the winning argument":
    # Returning the argument rather than a rebuilt value keeps Int precision
    # past the Float mantissa, and keeps the result's kind predictable.
    check_eval("[($math/min 1 2) ($math/max 1 2) ($math/min 1 2.0)]",
               "[1 2 1.0]")
    check_eval("[($math/clamp 15 0 10) ($math/clamp -5 0 10) ($math/clamp 5 0 10)]",
               "[10 0 5]")
  test "domain violations raise rather than returning NaN":
    check_runtime_error("($math/sqrt -1.0)", "non-negative")
    check_runtime_error("($math/log 0.0)", "positive")
    check_runtime_error("($math/asin 2.0)", "-1..1")
    check_runtime_error("($math/clamp 1 10 0)", "lower bound")
    check_runtime_error("($math/floor \"x\")", "expects a number")
  test "the namespace is reachable both ways":
    check_eval("[($math/floor 9.9) (gene/math/floor 9.9)]", "[9.0 9.0]")
    check_eval("($math/floor $math/pi)", "3.0")

suite "spec — statement return types from design (§7.7)":
  test "a Nil return discards the body value and yields nil":
    check_eval("(fn f [] : Nil 42) (f)", "nil")
    check_eval("(fn f [] : Nil \"anything\") (f)", "nil")
    # The point of the rule: a body may end on real work with no trailing `nil`.
    check_eval("(var log []) " &
               "(fn note [x] : Nil (log .push x)) " &
               "(note 1) (note 2) log",
               "[1 2]")
  test "a Nil return discards the body value and yields nil":
    check_eval("(fn f [] : Nil 42) (f)", "nil")
    check_eval("(fn f [] : Nil \"anything\") (f)", "nil")
  test "return needs no argument under a statement signature":
    check_eval("(fn f [] : Nil (return)) (f)", "nil")
    check_eval("(fn f [] : Nil (return nil)) (f)", "nil")
    check_eval("(fn f [] : Nil (return)) (f)", "nil")
    # An explicit value is a compile error, not a silent discard: the
    # signature stays the single source of truth about what a call produces.
    check_compile_error("(fn f [] : Nil (return 42)) (f)",
                        "takes no value")
    check_compile_error("(fn f [x] : Nil (return x)) (f 1)",
                        "takes no value")
    # The implicit trailing value is still discarded — that is the whole point.
    check_eval("(fn f [] : Nil 42) (f)", "nil")
    # A nested function keeps its own signature.
    check_eval("(fn outer [] : Nil (fn inner [] : Int (return 7)) (inner)) " &
               "(outer)",
               "nil")
    # Early return still cuts the body short.
    check_eval("(var log []) " &
               "(fn f [x] : Nil (if (< x 0) (return)) (log .push x)) " &
               "(f -1) (f 3) log",
               "[3]")
  test "statement returns are bare Nil and Nil, not any nil-admitting type":
    # `Int?` is a union that happens to admit nil; it still adapts normally.
    check_eval("(fn f [x : Int] : Int? (if (> x 0) x)) [(f 5) (f 0)]",
               "[5 nil]")
    check_runtime_error("(fn f [x : Int] : Int? \"bad\") (f 1)",
                        "expected")
    check_runtime_error("(fn f [] : Int \"bad\") (f)", "expected Int")

suite "spec — typed variable boundaries from design":
  test "var annotations check gradual boundaries":
    check_eval("(var result : Int (eval (quote (+ 20 22)) ^in (env))) result",
               "42")
    check_eval("(try (var result : Int (eval (quote \"bad\") ^in (env))) result " &
               "catch TypeFault $err/where)",
               "\"var 'result'\"")
  test "set checks typed variable boundaries":
    check_eval("(var result : Int 1) (set result 42) result", "42")
    check_eval("(try (var result : Int 1) (set result \"bad\") result " &
               "catch TypeFault $err/where)",
               "\"set 'result'\"")
    check_eval("(try (fn f [x : Int] (set x \"bad\") x) (f 1) " &
               "catch TypeFault $err/where)",
               "\"set 'x'\"")
    check_eval("(try (var s : (Stream Int Never) ($to_stream [1])) " &
               "     (set s ($to_stream [\"bad\"])) " &
               "     (s .next) " &
               "catch TypeFault $err/where)",
               "\"Stream/next item\"")

  test "optional type sugar T? is (? T) (design §7.2)":
    check_eval("(var a : Int? nil) a", "nil")
    check_eval("(var b : Int? 5) b", "5")
    check_eval("(fn f [x : Str?] : Str? x) [(f nil) (f \"hi\")]",
               "[nil \"hi\"]")
    check_eval("(fn g [xs : (List Int?)] ($size xs)) (g [1 nil 3])", "3")
    check_eval("(type Box ^props {^v Int}) (fn h [b : Box?] : Box? b) (h nil)",
               "nil")
    check_eval("(try (var a : Int? \"bad\") a catch TypeFault $err/expected)",
               "\"Int?\"")
    # `?` is special only in type position; a `name?` predicate call is untouched.
    check_eval("(fn done? [x] (== x 0)) [(done? 0) (done? 1)]", "[true false]")

  test "callable runtime values have explicit boundary types":
    check_eval("(fn keep-native [f : NativeFn] f) (keep-native +)",
               "(native-fn +)")
    check_eval("(try (fn keep-fn [f : Fn] f) (keep-fn +) " &
               "catch TypeFault $err/expected)",
               "\"Fn\"")
    check_eval("(fn keep-path [p : Path] p) (keep-path /name)",
               "(Path \"name\")")
    check_eval("(try (fn keep-path [p : Path] p) " &
               "     (keep-path (quote (name))) " &
               "catch TypeFault $err/expected)",
               "\"Path\"")
    check_eval("(fn keep-callable [f : Callable] f) (keep-callable +)",
               "(native-fn +)")
    check_eval("(type AddN ^props {^n Int}) " &
               "(impl Callable for AddN " &
               "  (message apply [self call] (+ self/n (/0 call)))) " &
               "(fn invoke [f : Callable] (f 2)) " &
               "(invoke (AddN ^n 3))",
               "5")
    # The Call envelope exposes the source call site (design §3 `^site Node?`).
    check_eval("(type Probe ^props {}) " &
               "(impl Callable for Probe (message apply [self call] call/site)) " &
               "(var p (Probe)) (p 1 2)",
               "(p 1 2)")

suite "spec — proper tail calls from design §3.1":
  test "mutual and higher-order tail calls are iteration-safe":
    check_eval(
      "(fn is_even [n] (if (== n 0) true else (is_odd (- n 1)))) " &
      "(fn is_odd [n] (if (== n 0) false else (is_even (- n 1)))) " &
      "(fn bounce [f n] (if (== n 0) 0 else (f f (- n 1)))) " &
      "[(is_even 50000) (bounce bounce 50000)]",
      "[true 0]")

  test "tail-position match arms do not retain expression frames":
    check_eval(
      "(fn consume [xs n] " &
      "  (match xs " &
      "    when [] (if (== n 0) 0 else (consume [n] (- n 1))) " &
      "    else (consume [] n))) " &
      "(consume [] 50000)",
      "0")

  test "exact typed returns and tail sends remain elidable":
    check_eval(
      "(fn count_down [n] : F64 " &
      "  (if (== n 0) 0.0 else (count_down (- n 1)))) " &
      "(type Box ^props {^n Int} " &
      "  (ctor [n] (self .put \"n\" n)) " &
      "  (message down [] " &
      "    (if (== self/n 0) 0 " &
      "      else ((new Box (- self/n 1)) .down)))) " &
      "[(count_down 50000) ((new Box 20000) .down)]",
      "[0.0 0]")

  test "user Callable and held protocol messages tail-dispatch bytecode":
    check_eval(
      "(type Bounce ^props {}) " &
      "(impl Callable for Bounce " &
      "  (message apply [self call] " &
      "    (var n (/0 call)) " &
      "    (if (== n 0) 0 else (self (- n 1))))) " &
      "(protocol Step (message step [n])) " &
      "(type Walker ^props {} " &
      "  (impl Step " &
      "    (message step [n] " &
      "      (if (== n 0) 0 else (next self (- n 1)))))) " &
      "(var next Step:step) " &
      "[((Bounce) 20000) (next (Walker) 20000)]",
      "[0 0]")

suite "spec — generic functions from design":
  test "generic function calls infer type parameters locally":
    check_eval("(fn (identity item) [x : item] : item x) " &
               "[(identity 1) (identity \"ok\")]",
               "[1 \"ok\"]")
    check_eval("(fn (get key value) [m : (Map key value)] : value m/a) " &
               "(get {^a 9})",
               "9")
    check_eval("(fn ^^generator ints [] : (Stream Int Never) (yield 7)) " &
               "(fn (first item err) [s : (Stream item err)] : item " &
               "  (s .next)) " &
               "(first (ints))",
               "7")
    check_eval("(fn (first item) [b : (Buffer item)] : item " &
               "  (b .get 0)) " &
               "(first ($buffer [5 6]))",
               "5")
    check_eval("(var count ($cell 7)) " &
               "(fn (read item) [cell : (Cell item)] : item " &
               "  (cell .get)) " &
               "[(read count) " &
               " (try (count .set \"bad\") " &
               "  catch TypeFault $err/where)]",
               "[7 \"Cell/set value\"]")

  test "generic calls can request selective monomorphization metadata":
    let chunk = compileSource("(fn (identity item) [x : item] : item x) " &
                              "(identity ^types [Int] 1)")
    check chunk.monomorphizations.len == 1
    check chunk.monomorphizations[0].functionName == "identity"
    check chunk.monomorphizations[0].typeArgs[0].print() == "Int"
    check "monomorphizations:" in chunk.disassemble()
    let c = chunk.emitExperimentalC()
    check "identity<Int>" in c
    check "static const GeneMonomorphizationSpec gene_monomorphizations[] GENE_MAYBE_UNUSED = {" in c
    check "{\"identity\", \"Int\"}," in c
    check_eval("(fn (identity item) [x : item] : item x) " &
               "(identity ^types [Int] 1)",
               "1")
    expect GeneError:
      discard compileSource("(fn (identity item) [x : item] : item x) " &
                            "(identity ^types Int 1)")

suite "spec — static effects from design":
  test "^effects rows are reserved in MVP":
    expect GeneError:
      discard compileSource("(fn f ^effects [fs] [] 1)")
    expect GeneError:
      discard compileSource("(protocol Run " &
                            "  (message run ^effects [fs] [self]))")
    expect GeneError:
      discard compileSource("(protocol Run (message run [self])) " &
                            "(impl Run for Job " &
                            "  (message run ^effects [fs] [self] 1))")

suite "spec — short-circuit operators from design":
  test "&& and || yield the last operand evaluated":
    check_eval("[(&& 1 2) (&& nil 2) (&& false 2) (&& 1 2 nil 4) (&&)]",
               "[2 nil false nil true]")
    check_eval("[(|| nil \"d\") (|| false \"d\") (|| \"a\" \"b\") (||)]",
               "[\"d\" \"d\" \"a\" nil]")

  test "&& and || stop evaluating at the deciding operand":
    check_eval("(var n 0) (&& false (set n 1)) (|| true (set n 2)) n", "0")
    check_eval("(|| nil false 3 (panic \"not reached\"))", "3")
    check_eval("(&& 1 nil (panic \"not reached\"))", "nil")

  test "! is unary truthiness negation over false and nil":
    check_eval("[(! nil) (! false) (! 1) (! \"\")]",
               "[true true false false]")
    expect GeneError:
      discard compileSource("(! 1 2)")
    expect GeneError:
      discard compileSource("(!)")

suite "spec — absence vocabulary from design §1.6":
  test "absent?/present? follow the one-absence truth table":
    check_eval("[($absent? nil) ($absent? false) ($absent? 0) ($absent? \"\")]",
               "[true false false false]")
    check_eval("[($present? nil) ($present? false) ($present? 0) ($present? \"\")]",
               "[false true true true]")

  test "?? yields the first present operand and keeps stored false":
    check_eval("[(?? nil 5) (?? nil nil 7) (?? \"a\" \"b\") (??)]",
               "[5 7 \"a\" nil]")
    # The B1 distinction: `||` replaces a stored false, `??` keeps it.
    check_eval("[(?? false 5) (|| false 5)]", "[false 5]")
    check_eval("[(?? 0 5) (?? \"\" \"d\")]", "[0 \"\"]")

  test "?? short-circuits at the first present operand":
    check_eval("(var n 0) (?? 1 (set n 9)) n", "0")
    check_eval("(?? nil nil 3 (panic \"not reached\"))", "3")

suite "spec — type aliases from design §7.4.1":
  test "(alias ...) expands transparently in annotation position":
    check_eval("(alias Id Str) (var x : Id \"ok\") x", "\"ok\"")
    check_eval("(alias U (| Int Str)) " &
               "(fn f [v : U] : Str ($to_str v)) [(f 5) (f \"a\")]",
               "[\"5\" \"a\"]")

  test "a type alias rejects a non-conforming value and is not constructible":
    expect GeneError:
      discard run(compileSource("(alias U (| Int Str)) (var x : U true)"),
                  newGlobalScope())
    expect GeneError:
      discard run(compileSource("(alias U (| Int Str)) (U)"), newGlobalScope())

  test "an alias may be marked ^private":
    check_eval("(alias Id ^^private Str) (var x : Id \"ok\") x", "\"ok\"")

  test "a cyclic alias raises rather than crashing":
    expect GeneError:
      discard run(compileSource("(alias A A) (var v : A 1)"), newGlobalScope())
    expect GeneError:
      discard run(compileSource("(alias A B) (alias B A) (var v : A 1)"),
                  newGlobalScope())

  test "(| A B) is a value, not only annotation syntax":
    # The union type expression already worked in every annotation position and
    # `alias` already named one; what was missing was writing one where a value
    # is expected. `|` is bound as the constructor, so the reader node the
    # checker already understands now also evaluates.
    check_eval("(var u (| Int Str)) (fn f [x : u] x) [(f 1) (f \"a\")]",
               "[1 \"a\"]")
    check_eval("(var u (| Int Str)) " &
               "(try (do (fn f [x : u] x) (f 1.5)) catch TypeFault \"no\")",
               "\"no\"")
    # Flattened and deduplicated; a one-member union is that member.
    check_eval("($to_str (| Int (| Str Bool)))",
               "\"(| (type Int) (type Str) (type Bool))\"")
    check_eval("(same? (| Int Int) Int)", "true")
    check_eval_error("(| Int)", "at least two alternatives")
    check_eval_error("(| Int 5)", "types or protocols")
    # An anonymous union prints as what it expands to; `(type )` would not read
    # back and says nothing.
    check_eval("($to_str (| Int Str))", "\"(| (type Int) (type Str))\"")

  test "pattern and annotation uses of | are untouched by the binding":
    check_eval("(match 3 when (| (Str _) (Int _)) \"alt\" else \"no\")",
               "\"alt\"")
    check_eval("(fn f [x : (| Int Str)] x) [(f 1) (f \"a\")]", "[1 \"a\"]")
    # `|` is an operator, so a program may still shadow it.
    check_eval("(fn | [a b] (+ a b)) (| 1 2)", "3")

  test "a namespaced stdlib type resolves in annotation position":
    # A lowercase stdlib namespace is not bare, so `$log/LogLevel` reaches
    # `closeTypeExpr` as the symbol `log/LogLevel` whose first segment nothing
    # lexical binds. It has to fall back to the `gene` root, which is what the
    # `$` sugar means; without that every such annotation failed with
    # "unknown type annotation".
    check_eval("(fn f [x : $log/LogLevel] x) ($to_str (f $log/LogLevel/info))",
               "\"LogLevel/info\"")
    check_eval("(type A : $event/Event) " &
               "(fn f [e : $event/Event] 1) (f (A))", "1")

suite "spec — checked errors from design":
  test "Never contributes no errors and rows deduplicate":
    check_eval("(fn quiet ^errors [Never] [] 1) (quiet)", "1")
    check_eval("(type Boom : Error) " &
               " " &
               "(fn raise-boom ^errors [Never Boom Boom] [] " &
               "  (fail (Boom ^_msg \"x\"))) " &
               "(try (raise-boom) catch Boom $err/.message)",
               "\"x\"")

  test "(fail $err) re-raises a caught error without losing its message":
    # A VM diagnostic with no domain-specific value becomes RuntimeFault.
    # Re-raising `$err` must preserve that value and its original message.
    check_eval("(try (try (undefined_name) catch Fault (fail $err)) " &
               "  catch Fault $err/.message)",
               "\"undefined symbol: undefined_name\"")
    check_eval("(try (try (\"x\" .get 0) catch Fault (fail $err)) " &
               "  catch Fault $err/.message)",
               "\"no message 'get' on Str\"")
    check_eval_error("(fail 42)", "Error admission expected value of an Error or Fault type")

suite "spec — pattern destructuring from design":
  test "match/for bindings and $err are branch-local":
    expect GeneError:
      discard run(compileSource("(match [1 2] when [a b] (+ a b)) a"),
                  newGlobalScope())
    expect GeneError:
      discard run(compileSource("(type Boom : Error) " &
                                " " &
                                "(try (fail (Boom ^_msg \"x\")) " &
                                "catch Boom $err/.message) $err"),
                  newGlobalScope())
    expect GeneError:
      discard run(compileSource("(for x in [1 2 3] x) x"), newGlobalScope())

  test "var pattern bindings extend the enclosing scope per design §8.0.1":
    check_eval("(var [x y] [10 20]) (+ x y)", "30")
    check_eval("(var [a [b c]] [1 [2 3]]) [a b c]", "[1 2 3]")
    check_eval("(var {^name n ^age a} {^name \"Ada\" ^age 36}) (+ a 0)",
               "36")
    check_eval("(var s 0) " &
               "(match [1 2] " &
               "  when [a b] " &
               "    (do (set s (+ a b)) nil) " &
               "  else nil) " &
               "s",
               "3")
    check_eval("(var n 0) " &
               "(for x in [1 2 3] " &
               "  (do (set n (+ n x)) nil)) " &
               "n",
               "6")
    check_eval("(var [a b] [1 2]) [a b]",
               "[1 2]")
    check_eval("(var [a b] [1 2]) " &
               "(var [c d] [3 4]) " &
               "[a b c d]",
               "[1 2 3 4]")
    expect MatchFault:
      discard run(compileSource("(var [a b] [1 2 3]) (+ a b)"),
                  newGlobalScope())

  test "match bindings are branch-local at runtime per §8.0.1":
    # Arm 1 binds `a`; arm 2 binds `map`. The body of arm 1 references
    # `map`. Because each arm's slot table is fresh, `map` here resolves
    # to the runtime global, not the sibling's pattern binding — the
    # false positive the previous compile-time cross-check had was
    # rejecting exactly this case.
    check_eval("(match [1] ^!exhaustive " &
               "  when [a] $map " &
               "  when [map] $map)",
               "(native-fn map)")
    # Arm 1 doesn't match `[9]` (2-tuple needed, 1-tuple given); arm 2
    # matches and references `map`. Sibling-leak would surface as
    # something else; runtime isolation gives us the global.
    check_eval("(match [9] ^!exhaustive " &
               "  when [a b] \"first\" " &
               "  when [c] $map)",
               "(native-fn map)")
    # Arm 1 matches `[1]` and returns the literal; arm 2 never runs.
    check_eval("(match [1] ^!exhaustive " &
               "  when [a] \"first\" " &
               "  when [c] $map)",
               "\"first\"")
  test "for iterates streams lazily and closes on pattern failure":
    check_eval("(var hits ($cell 0)) " &
               "(var source ($map ($to_stream [1 2 3]) " &
               "  (fn [x] (hits .update (fn [n] (+ n 1))) x))) " &
               "(var first-hits 0) " &
               "(for x in source " &
               "  (if (== x 1) (set first-hits hits/.get))) " &
               "first-hits",
               "1")
    check_eval("(var hits ($cell 0)) " &
               "(var source ($map ($to_stream [1 2 3]) " &
               "  (fn [x] (hits .update (fn [n] (+ n 1))) x))) " &
               "(try (for [a b] in source nil) " &
               " catch MatchFault nil) " &
               "[hits/.get (source .has_next)]",
               "[1 false]")

  test "for treats strings as char streams":
    check_eval("(var out [nil nil]) " &
               "(var i 0) " &
               "(for ch in \"Aé\" " &
               "  (set out (out .assoc i ch)) " &
               "  (set i (+ i 1))) " &
               "out",
               "['A' 'é']")
    expect GeneError:
      discard compileSource("(for ch \"Aé\" ch)")

  test "loops support break and continue":
    check_eval("(var i 0) (var sum 0) " &
               "(while true " &
               "  (set i (+ i 1)) " &
               "  (if (== i 2) (continue)) " &
               "  (if (> i 4) (break)) " &
               "  (set sum (+ sum i))) " &
               "[sum i]",
               "[8 5]")
    check_eval("(var i 0) (var sum 0) " &
               "(loop " &
               "  (set i (+ i 1)) " &
               "  (if (== i 2) (continue)) " &
               "  (if (> i 4) (break)) " &
               "  (set sum (+ sum i))) " &
               "[sum i]",
               "[8 5]")
    check_eval("(var i 0) (var sum 0) " &
               "(repeat 6 " &
               "  (set i (+ i 1)) " &
               "  (if (== i 2) (continue)) " &
               "  (if (> i 4) (break)) " &
               "  (set sum (+ sum i))) " &
               "[sum i]",
               "[8 5]")
    check_eval("(var sum 0) " &
               "(repeat i in 5 " &
               "  (set sum (+ sum i))) " &
               "sum",
               "10")
    check_eval("(var sum 0) " &
               "(repeat i in 6 " &
               "  (if (== i 2) (continue)) " &
               "  (if (> i 4) (break)) " &
               "  (set sum (+ sum i))) " &
               "sum",
               "8")
    check_eval("(var n 0) (repeat (do (set n (+ n 1)) 3) nil) n", "1")
    check_eval("(var n 0) (repeat i in (do (set n (+ n 1)) 3) nil) n", "1")
    check_eval("(var n 0) (repeat 0 (set n 1)) (repeat -1 (set n 2)) " &
               "(repeat i in 0 (set n 3)) (repeat j in -1 (set n 4)) n",
               "0")
    check_eval("(var s 0) " &
               "(for x in [1 2 3 4 5] " &
               "  (if (== x 2) (continue)) " &
               "  (if (> x 4) (break)) " &
               "  (set s (+ s x))) " &
               "s",
               "8")
    check_eval("(var hits ($cell 0)) " &
               "(var source ($map ($to_stream [1 2 3]) " &
               "  (fn [x] (hits .update (fn [n] (+ n 1))) x))) " &
               "(for x in source (break)) " &
               "[hits/.get (source .has_next)]",
               "[1 false]")
    expect GeneError:
      discard compileSource("(break)")
    expect GeneError:
      discard compileSource("(continue)")
    expect GeneError:
      discard compileSource("(loop)")
    expect GeneError:
      discard compileSource("(repeat)")
    expect GeneError:
      discard compileSource("(repeat [i] in 3 nil)")

  test "for iterates maps sets nodes and ranges per design §8.1":
    # Drive `for` itself (its iteratorStream path), not the to_stream helpers,
    # accumulating each visited item so ordering is asserted.
    check_eval("(var acc []) " &
               "(map_for [k v] in {^a 1 ^b 2} (set acc [acc... [k v]])) " &
               "acc",
               "[[\"a\" 1] [\"b\" 2]]")
    check_eval("(var acc []) " &
               "(map_for [k v] in {{\"x\" : 1 \"y\" : 2}} (set acc [acc... [k v]])) " &
               "acc",
               "[[\"x\" 1] [\"y\" 2]]")
    check_eval("(var acc []) " &
               "(for x in (Set 3 1 2) (set acc [acc... x])) " &
               "acc",
               "[3 1 2]")
    check_eval("(var acc []) " &
               "(for x in ($body (quote (foo 1 2 3))) (set acc [acc... x])) " &
               "acc",
               "[1 2 3]")
    expect GeneError:
      discard run(compileSource("(for x in (quote (foo 1 2 3)) x)"),
                  newGlobalScope())
    expect GeneError:
      discard run(compileSource("(for [k v] in {^a 1} nil)"),
                  newGlobalScope())
    check_eval("(var acc []) " &
               "(for x in ($range 0 4 2 ^^include_end) (set acc [acc... x])) " &
               "acc",
               "[0 2 4]")
    check_eval("[(for item in nil item) " &
               " (for item in [] item)]",
               "[nil nil]")
    expect GeneError:
      discard run(compileSource("(for x in 7 x)"),
                  newGlobalScope())

  test "for over streams returns nil and skips the body when empty":
    check_eval("(var empty ($to_stream [])) " &
               "(var seen 0) " &
               "(var done " &
               "  (for _ in empty " &
               "    (set seen (+ seen 1)) " &
               "    \"miss\")) " &
               "[seen done]",
               "[0 nil]")

  test "alternation alternatives bind the same names":
    check_eval("(match [2 7] ^!exhaustive when (| [1 a] [2 a]) a)", "7")
    expect GeneError:
      discard run(compileSource("(match [1] ^!exhaustive when (| [a] [b]) a)"),
                  newGlobalScope())
    expect GeneError:
      discard run(compileSource("(match 1 when (not x) \"no\" else \"ok\")"),
                  newGlobalScope())
  test "meta patterns opt into matching meta":
    check_eval("(match (quote (x @line 7 ^name \"Ada\")) ^!exhaustive " &
               "  when (@ {^line l} (x ^name n)) [l n])",
               "[7 \"Ada\"]")
    check_eval("(match (quote (x @line 7 ^name \"Ada\")) ^!exhaustive " &
               "  when (x ^name n) n)",
               "\"Ada\"")
  test "typed patterns bind and require the declared type":
    check_eval("(match \"Ada\" when (s : Str) s else \"no\")",
               "\"Ada\"")
    check_eval("(match 7 when (s : Str) s else \"no\")",
               "\"no\"")
    check_eval("(try (fn f [x : Int] x) (f \"bad\") " &
               "catch TypeFault $err/where)",
               "\"parameter 'x'\"")

suite "spec — Fn type call-shape admission per design §7.4.1":
  test "an Fn type admits every usable call shape of an ordinary fn":
    check_eval("(fn f [x : Int, y : Int = 1] : Int (+ x y)) " &
               "(fn use [g : (Fn [Int] Int)] (g 41)) (use f)", "42")
    check_eval("(fn f [x : Int, ^y : Int] : Int (+ x y)) " &
               "(fn use [g : (Fn [Int] Int ^named {^y Int})] (g 40 ^y 2)) " &
               "(use f)", "42")
    check_eval("(fn f [x : Int, xs...] : Int x) " &
               "(fn use [g : (Fn [Int Any...] Int)] (g 7 1 2 3)) (use f)",
               "7")
    # A typed rest binder `xs... : T` admits `(Fn [T...] R)`.
    check_eval("(fn f [xs... : Int] : Int ($size xs)) " &
               "(fn use [g : (Fn [Int...] Int)] (g 1 2)) (use f)", "2")
    check_eval("(try (fn f [xs... : Str] : Int 0) " &
               "(fn use [g : (Fn [Int...] Int)] g) (use f) " &
               "catch TypeFault \"rejected\")", "\"rejected\"")
  test "unlisted required named parameters stay outside the typed view":
    check_eval("(try (fn f [x : Int, ^y : Int] x) " &
               "(fn use [g : (Fn [Int] Any)] g) (use f) " &
               "catch TypeFault \"rejected\")", "\"rejected\"")
  test "a typed rest parameter checks each gathered argument":
    check_eval("(fn f [xs... : Int] : Int ($size xs)) [(f) (f 1 2 3)]", "[0 3]")
    check_eval("(fn f [a : Str, xs... : Int] xs) (f \"p\" 1 2)", "[1 2]")
    check_eval("(try (fn f [xs... : Int] xs) (f 1 \"bad\") " &
               "catch TypeFault \"rejected\")", "\"rejected\"")

  test "generic fns instantiate consistently and T? equals (? T)":
    check_eval("(fn (identity T) [x : T] : T x) " &
               "(fn use [g : (Fn [Int] Int)] (g 42)) (use identity)", "42")
    check_eval("(fn f [x : (? Int)] : Int 1) " &
               "(fn use [g : (Fn [Int?] Int)] (g 5)) (use f)", "1")

suite "spec — Int overflow contract per design §7.4":
  test "small Int arithmetic stays in the int64 fixnum fast path":
    check_eval("(+ 1 2)", "3")
    check_eval("(- 10 4)", "6")
    check_eval("(* 3 7)", "21")
    check_eval("(+ 1 2 3 4 5)", "15")
  test "int64 boundary arithmetic promotes to an exact bignum":
    check_eval("(+ 9223372036854775807 1)", "9223372036854775808")
    check_eval("(- (- 0 9223372036854775807) 1)", "-9223372036854775808")
    check_eval("(* 9223372036854775807 9223372036854775807)",
               "85070591730234615847396907784232501249")
  test "Int arithmetic never wraps silently":
    # Pin the contract: the result is the exact mathematical sum,
    # not a wraparound into the int64 fast path.
    check_eval("(+ 9223372036854775807 1)", "9223372036854775808")
    check_eval("(* 2 4611686018427387904)", "9223372036854775808")
    check_eval("(+ 9223372036854775807 9223372036854775807)",
               "18446744073709551614")

suite "spec — Range type":
  test "range constructs immutable integer ranges":
    check_eval("($range 1 4)", "(range 1 4)")
    check_eval("[(== ($range 0 3) ($range 0 3)) " &
               " (== ($range 0 3) ($range 0 4)) " &
               " (== ($hash ($range 0 3)) ($hash ($range 0 3)))]",
               "[true false true]")
    expect GeneError:
      discard run(compileSource("($range 0 10 0)"), newGlobalScope())

  test "range exposes start stop step inclusive and size":
    check_eval("(var r ($range 2 8 2)) " &
               "[(r .start) (r .stop) (r .step) " &
               " (r .inclusive?) (r .size)]",
               "[2 8 2 false 3]")
    check_eval("(var r ($range 0 4 2 ^^include_end)) " &
               "[(r .inclusive?) (r .size) r]",
               "[true 3 (range 0 4 2 true)]")
    check_eval("(($range -9223372036854775808 9223372036854775807 1 ^^include_end) .size)",
               "18446744073709551616")

  test "range streams lazily and for iterates ranges":
    check_eval("($into ($to_stream ($range 0 5)) [])",
               "[0 1 2 3 4]")
    check_eval("($into ($to_stream ($range 5 0 -2)) [])",
               "[5 3 1]")
    check_eval("($into ($to_stream ($range 0 4 2 ^^include_end)) [])",
               "[0 2 4]")
    check_eval("(var sum 0) " &
               "(for x in ($range 0 5) " &
               "  (set sum (+ sum x))) " &
               "sum",
               "10")

  test "range satisfies Range and typed Stream boundaries":
    check_eval("(fn size-of [r : Range] (r .size)) " &
               "(size-of ($range 0 3))",
               "3")
    check_eval("(fn first-int [s : (Stream Int Never)] (s .next)) " &
               "(first-int ($to_stream ($range 5 6)))",
               "5")

suite "spec — Date/time type family":
  test "date time and datetime literals print canonically":
    check_read("2026-07-04", "2026-07-04")
    check_read("09:30", "09:30")
    check_read("09:30:15.123400", "09:30:15.1234")
    check_read("2026-07-04T09:30", "2026-07-04T09:30")
    check_read("2026-07-04T09:30Z", "2026-07-04T09:30:00Z")
    check_read("2026-07-04T09:30:15.123456-04:00[America/New_York]",
               "2026-07-04T09:30:15.123456-04:00[America/New_York]")
    check_read("09:30[America/New_York]", "09:30:00[America/New_York]")
    expect ReadError:
      discard read("2026-07-04T09:30[America/New_York]")
    expect ReadError:
      discard read("2026-02-30")

  test "constructors expose date time timezone and duration values":
    check_eval("[($date 2026 7 4) ($time 9 30 15 123400 -240 \"America/New_York\") " &
               " ($datetime 2026 7 4 9 30 15 123456 0 \"UTC\") " &
               " ($timezone \"UTC\") ($duration 1500000)]",
               "[2026-07-04 09:30:15.1234-04:00[America/New_York] " &
               "2026-07-04T09:30:15.123456Z (timezone 0 \"UTC\") " &
               "(duration 1500000)]")

  test "date time family accessors and annotations work":
    check_eval("(fn y [d : Date] (d .year)) (y 2026-07-04)", "2026")
    check_eval("(var t 09:30:15.123456-04:00[America/New_York]) " &
               "[(t .hour) (t .minute) (t .second) " &
               " (t .microsecond) (t .offset) (t .timezone)]",
               "[9 30 15 123456 -240 \"America/New_York\"]")
    check_eval("(var dt 2026-07-04T09:30Z) " &
               "[(dt .year) (dt .month) (dt .day) " &
               " (dt .hour) (dt .minute) (dt .second) " &
               " (dt .offset) (dt .timezone)]",
               "[2026 7 4 9 30 0 0 \"UTC\"]")
    check_eval("(var z ($timezone \"+08:00\" \"Asia/Shanghai\")) " &
               "[(z .offset) (z .name)]",
               "[480 \"Asia/Shanghai\"]")
    check_eval("(var d ($duration 1500000)) " &
               "[(d .microseconds) (d .milliseconds) (d .seconds)]",
               "[1500000 1500.0 1.5]")
    check_eval("(fn f [d : Duration] (d .seconds)) (f ($duration 2000000))",
               "2.0")

  test "date time values are immutable and hash stable":
    check_eval("[(== 2026-07-04 2026-07-04) " &
               " (== 09:30 09:31) " &
               " (== ($hash 2026-07-04T09:30Z) ($hash 2026-07-04T09:30Z))]",
               "[true false true]")

  test "temporal calendar days and elapsed durations have distinct rules":
    check_eval("[($temporal/add_days 2024-02-28 2) " &
               " ($temporal/add_days 2025-01-01 -1) " &
               " ($temporal/add 2024-03-10T01:30:00-05:00[America/New_York] " &
               "   ($duration 3600000000))]",
               "[2024-03-01 2024-12-31 2024-03-10T02:30:00-05:00]")
    check_eval_error("($temporal/add_days 9999-12-31 1)",
                     "outside Date range")
    check_eval_error("($temporal/add 9999-12-31T23:59:59Z " &
                     "($duration 9223372036854775807))", "overflows Int64")

  test "temporal instant operations require offsets and normalize UTC":
    check_eval("[($temporal/to_utc 1970-01-01T00:30+01:00) " &
               " ($temporal/difference 2024-01-01T01:00+01:00 " &
               "   2024-01-01T00:00Z)]",
               "[1969-12-31T23:30:00Z (duration 0)]")
    check_eval_error("($temporal/to_utc ($datetime 2024 1 1 0 0))",
                     "explicit UTC offset")

  test "RFC3339 parsing and formatting use exact microseconds":
    check_eval("($temporal/format_rfc3339 " &
               " ($temporal/parse_rfc3339 \"2024-03-01t12:34:56.1234z\"))",
               "\"2024-03-01T12:34:56.1234Z\"")
    check_eval_error("($temporal/parse_rfc3339 " &
                     "\"2024-03-01T12:34:60Z\")", "leap seconds")
    check_eval_error("($temporal/parse_rfc3339 " &
                     "\"2024-03-01T12:34:00-00:00\")", "UTC offset")
    check_eval_error("($temporal/parse_rfc3339 " &
                     "\"2024-03-01T12:34:00.1234567Z\")", "1..6 digits")

suite "spec — implicit self in message bodies from design §10":
  test "self is implicit; the receiver leaves the parameter vector":
    check_eval("(type Box ^props {^val Int} " &
               "  (message get [] self/val) " &
               "  (message add [n] (+ self/val n))) " &
               "(var b (Box ^val 10)) [(b .get) (b .add 5)]",
               "[10 15]")

  test "a held message value is sent with (x .%m)":
    check_eval("(protocol ToHtml (message to_html [] : Str)) " &
               "(type M ^props {^name Str} " &
               "  (impl ToHtml (message to_html [] : Str self/name))) " &
               "(var m ToHtml:to_html) " &
               "(var items [(M ^name \"a\") (M ^name \"b\")]) " &
               "(($map ($to_stream items) (fn [x] (x .%m))) .into [])",
               "[\"a\" \"b\"]")

  test "sending a held fexpr value is a CallKindFault":
    check_eval("(fn q! [x] x) (var f q!) " &
               "(try ([1] .%f 1) catch CallKindFault $err/where)",
               "\"message send\"")

  test "a dynamic send requires a message value, not an arbitrary function":
    # (x .%m) / (x .%(expr)) dispatch only: a plain function held in the
    # callee value is rejected, so a dot send never invokes an arbitrary function.
    check_eval("(fn f [x] x) (var m f) " &
               "(try ([1] .%m) catch CallKindFault $err/expected)",
               "\"Message\"")
    check_eval("(fn f [x] x) " &
               "(try ([1] .%(do f)) catch CallKindFault $err/where)",
               "\"message send\"")

  test "a qualified send requires a protocol message, not a namespace member":
    # Only a protocol gives a message a qualified spelling, so the qualifier is
    # a reliable signal: bare means type-direct, qualified means protocol.
    check_eval("(import $str/[join]) " &
               "(try ([\"a\" \"b\"] .%$str/join \"-\") " &
               "catch CallKindFault $err/expected)",
               "\"Message\"")
    # A built-in operation is type-direct, so it takes the bare form.
    # Neither `Cell/get` nor `Cell:get` is a callable/message spelling.
    check_eval("(var c ($cell 7)) " &
               "[(c .get) " &
               " (try (c .Cell:get) catch CallKindFault $err/expected)]",
               "[7 \"Protocol\"]")
    check_runtime_error("(Cell/get ($cell 7))", "not a callable path")

  test "a built-in surface is a type, so it can receive impls":
    # `Cell` is a real type whose message table holds get/set/swap/update
    # (design §12.2), not a namespace of natives. That is what lets a protocol
    # name it as a receiver — the same declaration used to crash with
    # `FieldDefect: value is not a Type`.
    check_eval("[Cell Buffer Node Map List Channel Stream Actor]",
               "[(type Cell) (type Buffer) (type Node) (type Map) " &
               "(type List) (type Channel) (type Stream) (type Actor)]")
    # The receiver-shaped surfaces are types too now, so the rule is uniform:
    # an uppercase built-in surface is a type. What stays a namespace is a
    # namespace *of* things (`C`'s ABI types), not a
    # surface whose members all take a receiver.
    check_eval("[AtomicCell Task ReplyTo Module Namespace]",
               "[(type AtomicCell) (type Task) (type ReplyTo) (type Module) " &
               "(type Namespace)]")
    # `snapshot` used to make `Env` look like a namespace: it takes a
    # **CallerEnv**, not an `Env`, so as a static factory it had no receiver and
    # `T/m` is not a callable path. Giving it its real receiver settles it —
    # `Env` keeps only the message that genuinely takes an `Env`.
    check_eval("[Env CallerEnv]", "[(type Env) (type CallerEnv)]")
    check_eval("(var x 1) (fn capture! [] (caller_env .snapshot [\"x\"])) " &
               "($absent? (capture!))",
               "false")
    check_eval("[Date Time DateTime Timezone Duration Range]",
               "[(type Date) (type Time) (type DateTime) (type Timezone) " &
               "(type Duration) (type Range)]")
    check_eval("(var ac ($atomic_cell 1)) (ac .store 5) (ac .load)", "5")
    check_eval("[(($range 0 5) .size) (($date 2026 7 4) .year) " &
               " ((($range 0 3) .to_stream) .into [])]",
               "[5 2026 [0 1 2]]")
    # Which is what makes them impl receivers — the point of the rule.
    check_eval("(protocol Shown (message show [] : Str)) " &
               "(impl Shown for Range (message show [] : Str " &
               "  ($to_str (self .size)))) " &
               "(impl Shown for Date (message show [] : Str " &
               "  ($to_str (self .year)))) " &
               "[(($range 0 7) .Shown:show) (($date 2026 7 4) .Shown:show)]",
               "[\"7\" \"2026\"]")
    # `each` has no bare root binding — it lives only in the `stream`
    # namespace — so the type's table has to hold that same value.
    check_shared_native("Stream", "map", "$map")
    check_shared_native("Stream", "into", "$into")
    check_shared_native("Stream", "each", "$stream/each")
    check_eval("(var c ($cell 0)) " &
               "((([1 2 3 4] .to_stream) .filter (fn [x] (> x 2))) " &
               "  .each (fn [x] (c .set (+ (c .get) x)))) " &
               "(c .get)",
               "7")
    # `Channel` is one of the names a program may redeclare, so the annotation
    # path lets a scope lookup win. Now that the built-in is itself a type,
    # landing back on the built-in must not read as a shadow: the generic form
    # still applies, and a real local declaration still wins.
    check_eval("(var ch ($channel ^capacity 2)) " &
               "[((fn [c : Channel] 1) ch) ((fn [c : (Channel Int)] 2) ch)]",
               "[1 2]")
    check_eval("(type Channel ^props {^a Int}) " &
               "[((fn [c : Channel] 3) (Channel ^a 1)) " &
               " (try ((fn [c : Channel] 3) ($channel ^capacity 1)) " &
               "  catch TypeFault $err/expected)]",
               "[3 \"Channel\"]")
    # A name that is both a bare library function and a type message names one
    # function value, not two natives that behave alike.
    check_shared_native("List", "size", "$size")
    check_shared_native("Node", "head", "$head")
    check_shared_native("List", "to_stream", "$to_stream")
    # Kinds that are still namespace-backed keep reaching the same natives.
    check_eval("(var s ($Set 1 2)) (var r ($range 0 3)) " &
               "[(s .contains? 1) ((s .to_stream) .into []) " &
               " ((r .to_stream) .into [])]",
               "[true [1 2] [0 1 2]]")
    # Both map representations dispatch as `Map`; `PropMap`/`HashMap` name the
    # representations in annotations and carry no messages of their own.
    check_eval("(protocol Sz (message sz [] : Int)) " &
               "(impl Sz for Map (message sz [] : Int 7)) " &
               "[({^a 1} .Sz:sz) ({{\"a\" : 1}} .Sz:sz) " &
               " ({{\"a\" : 1}} .get \"a\") " &
               " ((fn [m : PropMap] 1) {^a 1}) " &
               " ((fn [m : (Map Str Any)] 2) {^a 1})]",
               "[7 7 1 1 2]")
    check_eval("[(Cell .name) (Cell .fields)]", "[\"Cell\" []]")
    # A generic annotation on a built-in stays on the symbolic matching path,
    # so making the surface a type does not disturb `(Buffer T)`.
    check_eval("(var b ($buffer [1 2 3])) " &
               "[((fn [x : (Buffer Int)] (x .len)) b) " &
               " ((fn [x : Buffer] (x .get 0)) b)]",
               "[3 1]")
    check_eval("(protocol Shown (message show [] : Str)) " &
               "(impl Shown for Str (message show [] : Str self)) " &
               "(impl Shown for Cell " &
               "  (message show [] : Str ((self .get) .Shown:show))) " &
               "(($cell \"hi\") .Shown:show)",
               "\"hi\"")
    # Bare and selector spellings resolve through the one message table, and a
    # name it does not hold is still a MessageFault naming the type.
    check_eval("(var c ($cell 1)) " &
               "[(c .get) c/.get " &
               " (try (c .nope) catch MessageFault $err/receiver_type)]",
               "[1 1 \"Cell\"]")

  test "every reader-produced shape projects as a node":
    # design §1.3: `42` reads as `(Int 42)`, `[1 2]` as `(List 1 2)`, and
    # `{^a 1}` as `(Map ^a 1)`. So `head` is uniformly the type — the same slot
    # a data node fills with its tag and a typed instance with its type — and a
    # literal's `body` is the literal itself.
    check_eval("[(== ($head 42) Int) (== ($head 1.5) Float) " &
               " (== ($head \"s\") Str) (== ($head (quote a)) Sym) " &
               " (== ($head true) Bool) (== ($head nil) Nil) " &
               " (== ($head nil) Nil) (== ($head 'c') Char)]",
               "[true true true true true true true true]")
    check_eval("[(== ($head [1 2]) List) (== ($head {^a 1}) Map) " &
               " (== ($head {{\"a\" : 1}}) Map)]",
               "[true true true]")
    check_eval("[($body 42) ($body \"s\") ($body nil) ($body [1 2]) " &
               " ($body {^a 1})]",
               "[[42] [\"s\"] [nil] [1 2] []]")
    # Props and meta do not move: only `head` and a literal's `body` change.
    check_eval("[($props 42) ($meta 42) ($props {^a 1}) ($body {^a 1})]",
               "[{} {} {^a 1} []]")
    # A data node keeps its tag and a typed instance keeps its type — both
    # already sat in `head`, which is what the literals now join.
    check_eval("(type P ^props {^a Int}) " &
               "[($head (quote (f 1 2))) (== ($head (P ^a 1)) P)]",
               "[f true]")
    # Every value projects a canonical Node representation (design §1.3): a
    # cell's `head` is its runtime type and its `body` holds the current value
    # as a snapshot; contentless kinds project head-only.
    check_eval("(var c ($cell 1)) [(== ($head c) Cell) ($body c) ($props c)]",
               "[true [1] {}]")
    check_eval("[(== ($head ($to_stream [])) Stream) " &
               " (== ($head ($channel ^capacity 1)) Channel)]",
               "[true true]")

  test "the canonical representation is what the pattern engine matches":
    # design §1.3/§8: a cell `c` holding `v` matches `(Cell p)` and binds `p`
    # to the current value; the bind is a read-only snapshot.
    check_eval("(match ($cell 5) ^!exhaustive when (Cell v) (* v 2))", "10")
    check_eval("(match ($cell 5) when (Cell 5) \"five\" else \"no\")",
               "\"five\"")
    check_eval("(try (match ($cell 5) ^!exhaustive when (Cell) x) " &
               "  catch MatchFault \"arity\")",
               "\"arity\"")
    check_eval("(var c ($cell 1)) " &
               "(var v (match c ^!exhaustive when (Cell x) x)) " &
               "(c .set 2) " &
               "[v (c .get)]",
               "[1 2]")
    check_eval("(var cs [($cell 1) ($cell 2)]) " &
               "(match cs ^!exhaustive when [(Cell a) (Cell b)] (+ a b))",
               "3")
    # Head-only canonical nodes match arity-zero patterns; a function has no
    # registered type identity and matches no node pattern at all. Rest shapes
    # fall back to the sequence path and still bind.
    check_eval("(match ($to_stream [1]) when (Stream) \"s\" else \"no\")",
               "\"s\"")
    check_eval("(match (fn [x] x) when (Fn) \"fn\" else \"no\")", "\"no\"")
    check_eval("(match 42 when (Int xs...) xs else \"no\")", "[42]")
    check_eval("(match 42 when (Int a xs...) (+ a xs/.size) else \"no\")",
               "42")
    # A Cell is a leaf: content is state, not structure, so walks stop there.
    check_eval("[($leaf? ($cell 1)) ($leaf? [($cell 1)])]", "[true false]")

  test "a rest pattern binds in node-body position, not only in a list":
    check_eval("[(match (quote (f 1 2 3)) when (f xs...) xs else \"no\") " &
               " (match [1 2 3] when [a xs...] [a xs] else \"no\") " &
               " (match [1 2 3] when (List xs...) xs else \"no\")]",
               "[[1 2 3] [1 [2 3]] [1 2 3]]")
    # Patterns before and after the rest, and the `_...` discard.
    check_eval("[(match (quote (f 1 2 3 4)) when (f a rest... z) [a rest z] " &
               "  else \"no\") " &
               " (match (quote (f 1 2 3)) when (f a _...) a else \"no\")]",
               "[[1 [2 3] 4] 1]")
    # A typed instance's body destructures the same way.
    check_eval("(type P ^props {^a Int} ^body [Any...]) (var p (P ^a 1)) " &
               "(p .push 7) (p .push 8) " &
               "(match p when (P ^a k xs...) [k xs] else \"no\")",
               "[1 [7 8]]")
    # The macro-time matcher is a separate implementation and needs the same
    # rule, or a macro parameter pattern disagrees with a runtime one.
    check_eval("(macro grab [(f a xs...)] `%xs) (grab (f 1 2 3))", "[2 3]")

  test "a node-shape pattern destructures through the projection":
    # `(P ^a x)` already read a typed instance's head/props/body. Now that a
    # literal projects the same anatomy (design §1.3), the same pattern shape
    # reaches every value: `(Int n)` binds `n`, so `(when (Int n) …)` and
    # `(when (Str s) …)` are uniform arms rather than a scalars-only carve-out.
    check_eval("[(match 42 when (Int n) n else \"no\") " &
               " (match \"hi\" when (Str s) s else \"no\") " &
               " (match 1.5 when (Float f) f else \"no\") " &
               " (match true when (Bool b) b else \"no\") " &
               " (match nil when (Nil n) \"nil\" else \"no\")]",
               "[42 \"hi\" 1.5 true \"nil\"]")
    # Lists and maps destructure through the same one rule.
    check_eval("[(match [1 2] when (List a b) [a b] else \"no\") " &
               " (match {^a 1} when (Map ^a x) x else \"no\")]",
               "[[1 2] 1]")
    # The head still has to match, so arms stay discriminating.
    check_eval("[(match 42 when (Str s) s else \"no\") " &
               " (match [1 2] when (Map ^a x) x else \"no\") " &
               " (match \"hi\" when (Int n) n else \"no\")]",
               "[\"no\" \"no\" \"no\"]")
    # Body arity is the ordinary node-pattern rule, applied to a body that now
    # holds the literal: `(Int)` has no slot for the 42 and does not match.
    check_eval("[(match 42 when (Int) \"none\" else \"no\") " &
               " (match 42 when (Int _) \"wild\" else \"no\")]",
               "[\"no\" \"wild\"]")
    # A cell matches through its canonical representation (design §1.3/§8):
    # `(Cell c)` binds the current value. Nothing matches a cell *by accident* —
    # the pattern head still has to resolve to the cell's type.
    check_eval("(match ($cell 1) when (Cell c) c else \"no\")", "1")
    check_eval("(match ($cell 1) when (Str s) s else \"no\")", "\"no\"")
    # A typed instance is unchanged — it was always read this way.
    check_eval("(type P ^props {^a Int}) " &
               "(match (P ^a 7) when (P ^a x) x else \"no\")",
               "7")

  test "a gene-root annotation spelling means what the bare name means":
    # `$X/y` and `gene/X/y` are two spellings of one name, so an annotation
    # written either way must answer as bare `X/y` does. `$X/y` reads as a path
    # and `gene/X/y` as a symbol, so the two arrive on different arms and both
    # need normalising — and before this, the path arm re-closed an expression
    # that could not change and recursed until the stack overflowed, i.e.
    # `[x : $ffi/Load]` was a SIGSEGV rather than any kind of error.
    check_eval("[((fn [x : $Int] x) 7) ((fn [x : gene/Int] x) 7) " &
               " ((fn [x : Int] x) 7)]",
               "[7 7 7]")
    check_eval("(try ((fn [x : $Int] x) \"s\") " &
               " catch TypeFault $err/expected)",
               "\"gene/Int\"")
    # A path that names nothing is an unknown annotation, not a crash, and it
    # is catchable.
    check_eval("($str/starts_with? " &
               " (try ((fn [x : $fs/Missing] x) nil) catch Fault $err/.message) " &
               " \"unknown type annotation\")",
               "true")

  test "an impl receiver must be a type, and says so catchably":
    # An impl is keyed on the receiver's type identity, so a receiver without
    # one cannot carry it. This used to reach `typeScope` and die on a Nim
    # FieldDefect — a crash with no source location that Gene could not catch.
    # `C` is the durable example: it is a namespace *of* C ABI types and stays
    # one deliberately, so unlike the receiver-shaped surfaces it will not turn
    # into a type later and quietly make this test vacuous.
    check_eval("(protocol Shown (message show [] : Str)) " &
               "(try (impl Shown for C (message show [] : Str \"x\")) " &
               " catch TypeFault [$err/where $err/expected $err/actual])",
               "[\"impl receiver\" \"Type\" \"Namespace\"]")
    check_runtime_error(
      "(protocol Shown (message show [] : Str)) " &
      "(impl Shown for C (message show [] : Str \"x\"))",
      "a namespace has no type identity")
    check_runtime_error(
      "(protocol Shown (message show [] : Str)) (var x 42) " &
      "(impl Shown for x (message show [] : Str \"y\"))",
      "only a type can receive an impl")
    # The built-in surfaces decision 7 made types still take impls.
    check_eval("(protocol Shown (message show [] : Str)) " &
               "(impl Shown for List (message show [] : Str \"list\")) " &
               "(impl Shown for Int (message show [] : Str \"int\")) " &
               "[([1] .Shown:show) (7 .Shown:show)]",
               "[\"list\" \"int\"]")

  test "leaf? names the base case for a generic walk":
    # A literal has no interior node structure. Under the projection model its
    # `body` is itself, so a walk that descends through `body` needs an
    # explicit base case; `leaf?` is how a program says so without enumerating
    # kinds. The set is exactly the kinds that carry scalar type identities.
    check_eval("[($leaf? 42) ($leaf? 1.5) ($leaf? \"s\") ($leaf? (quote a)) " &
               " ($leaf? true) ($leaf? nil) ($leaf? 'c')]",
               "[true true true true true true true]")
    check_eval("[($leaf? [1 2]) ($leaf? {^a 1}) ($leaf? (quote (f 1)))]",
               "[false false false]")
    # A Cell is a leaf: its canonical body holds the current value, but that
    # content is state, not structure — a structural walk stops at the cell.
    check_eval("($leaf? ($cell 1))", "true")
    # The guarded idiom terminates on every shape.
    check_eval("(fn walk [n] " &
               "  (if ($leaf? n) 1 else (do ((($body n) .to_stream) .each walk) 1))) " &
               "[(walk 42) (walk (quote (f 1 2))) (walk [1 [2 3]])]",
               "[1 1 1]")

  test "node anatomy is universal; the Node type is not":
    # A data node's dispatch face is the concrete `Node` type, so it can carry
    # an impl (design §1.2). A typed instance keeps its own type as its
    # dispatch face and still answers the projections, because it is
    # structurally a node — not because it is an instance of `Node`.
    check_eval("(protocol Tag (message tag [] : Any)) " &
               "(impl Tag for Node (message tag [] : Any (self .head))) " &
               "((quote (f 1 2)) .Tag:tag)",
               "f")
    check_eval("(var n (quote (f 1 2))) " &
               "[(n .head) (n .props) (n .body) (n .meta)]",
               "[f {} [1 2] {}]")
    check_eval("(type P ^props {^a Int}) (var p (P ^a 1)) " &
               "[(try (p .put \"b\" 2) " &
               "  catch Fault $err/.message) " &
               " (p .head) (p .body) (p .props)]",
               "[\"P has no field 'b'\" (type P) [] {^a 1}]")
    # The *annotation* answers exactly what the impl reaches. `Node` is a
    # concrete type, so a typed instance and an enum value are not `Node`s even
    # though both are node-shaped; `Any` is the root type. Node shape for other
    # values is a conversion, not a subtyping relation.
    check_eval("(type P ^props {^a Int}) (enum Color red green) " &
               "(fn takes [n : Node] : Str \"yes\") " &
               "[(takes (quote (f 1 2))) (takes `(tr (td \"x\"))) " &
               " (try (takes (P ^a 1)) catch TypeFault $err/expected) " &
               " (try (takes Color/red) catch TypeFault $err/expected) " &
               " (try (takes 42) catch TypeFault $err/expected)]",
               "[\"yes\" \"yes\" \"Node\" \"Node\" \"Node\"]")
    check_eval("(type P ^props {^a Int}) (fn any [x : Any] : Str \"yes\") " &
               "[(any (P ^a 1)) (any 42) (any (quote (f 1)))]",
               "[\"yes\" \"yes\" \"yes\"]")
    # An *uppercase* head is still only a symbol unless a type is actually
    # there, so a node tagged `Declaration` stays a data node. That is what
    # `$declarations` yields and what `web_demo`'s `[decl : Node]` relies on —
    # a boundary that cannot be checked in that file, because it does not run.
    check_eval("(type Declaration ^props {^name Str}) " &
               "(fn routed? [decl : Node] : Bool true) " &
               "[($leaf? ($head (quote (Declaration ^name \"h\")))) " &
               " (routed? (quote (Declaration ^name \"h\"))) " &
               " (try (routed? (Declaration ^name \"h\")) " &
               "  catch TypeFault $err/expected)]",
               "[true true \"Node\"]")
    # An impl on `Node` does not reach a typed instance: `Node` is concrete,
    # not a supertype.
    check_eval("(protocol Tag (message tag [] : Any)) " &
               "(impl Tag for Node (message tag [] : Any (self .head))) " &
               "(type P ^props {^a Int}) " &
               "(try ((P ^a 1) .Tag:tag) " &
               "catch MessageFault $err/receiver_type)",
               "\"P\"")

  test "an inline message value can be called with a receiver":
    check_eval("(protocol P (message m [] : Str)) " &
      "(type T ^props {} (impl P (message m [] : Str \"ok\"))) " &
      "[(P:m (T)) ((T) .P:m)]", "[\"ok\" \"ok\"]")

  test "a message in value position is a dispatching message value":
    # Decision 2. `Proto:msg` is a *message*, not a function: it prints as one,
    # is accepted as a held send callee, and satisfies `Callable` without
    # satisfying `Fn`. Applied, it dispatches on its first argument, so
    # `(map xs P:m)` works and its signature is (receiver, ...send args).
    check_eval("(protocol Shown (message show [] : Str)) " &
               "(type A ^props {^n Int} (impl Shown (message show [] : Str \"A\"))) " &
               "(type B ^props {^n Int} (impl Shown (message show [] : Str \"B\"))) " &
               "(var xs [(A ^n 1) (B ^n 2)]) " &
               "(($map ($to_stream xs) Shown:show) .into [])",
               "[\"A\" \"B\"]")
    check_eval("(protocol Add (message plus [n : Int] : Int)) " &
               "(type W ^props {^v Int} " &
               "  (impl Add (message plus [n : Int] : Int (+ self/v n)))) " &
               "(var f Add:plus) (f (W ^v 10) 5)",
               "15")
    # The impl resolves in the scope where the value was *written*. A lazy
    # combinator retains only the callable and applies it with no reachable
    # send scope, which is exactly what defeated the message-identity attempt.
    check_eval("(protocol S (message s [] : Str)) " &
               "(impl S for Int (message s [] : Str \"int\")) " &
               "(var g S:s) " &
               "(($map ($to_stream [1 2]) g) .into [])",
               "[\"int\" \"int\"]")
    # It answers as a message: Callable, but not a Fn, and it prints as one.
    check_eval("(protocol S (message s [] : Str)) " &
               "[((fn [f : Callable] true) S:s) " &
               " (try ((fn [f : Fn] true) S:s) catch TypeFault $err/expected)]",
               "[true \"Fn\"]")
    check_eval("(protocol S (message s [] : Str)) S:s", "(message s)")
    # A held message value still reaches `(x .%m)`, which a function cannot.
    check_eval("(protocol S (message s [] : Str)) " &
               "(impl S for Int (message s [] : Str \"int\")) " &
               "(var m S:s) (5 .%m)",
               "\"int\"")
    # The `Callable` boundary used to accept a message and then raise on the
    # call; the closure closes that hole.
    check_eval("(protocol P (message m [] : Str)) " &
               "(type T ^props {} (impl P (message m [] : Str \"ok\"))) " &
               "(fn call_it [f : Callable] (f (T))) (call_it P:m)",
               "\"ok\"")

  test "a dynamic send accepts an expression that yields a message value":
    check_eval("(protocol ToHtml (message to_html [] : Str)) " &
               "(type M ^props {^name Str} " &
               "  (impl ToHtml (message to_html [] : Str self/name))) " &
               "(var m ToHtml:to_html) " &
               "((M ^name \"z\") .%(do m))",
               "\"z\"")

  test "a leading self send takes held, qualified, and selector callees":
    # `(.f)` is `(self .f)`, so it accepts the same callee forms.
    check_eval("(protocol ToHtml (message to_html [] : Str)) " &
               "(type M ^props {^name Str} " &
               "  (impl ToHtml (message to_html [] : Str self/name)) " &
               "  (message held [] (var m ToHtml:to_html) (.%m)) " &
               "  (message qual [] (.ToHtml:to_html)) " &
               "  (message sel  [] (/name self))) " &
               "(var x (M ^name \"n\")) " &
               "[(x .held) (x .qual) (x .sel)]",
               "[\"n\" \"n\" \"n\"]")

  test "an inline impl message binds self implicitly":
    check_eval("(protocol Greet (message hi [] : Str)) " &
               "(type P ^props {^name Str} " &
               "  (impl Greet (message hi [] : Str $\"hi ${self/name}\"))) " &
               "((P ^name \"Ada\") .Greet:hi)",
               "\"hi Ada\"")

  test "enum messages bind self implicitly":
    check_eval("(enum Direction north east south west " &
               "  (message degrees [] : Int (* (self .ordinal) 90))) " &
               "(Direction/south .degrees)",
               "180")

  test "the legacy explicit-self form still binds the receiver":
    check_eval("(type Box2 ^props {^val Int} (message get [self] self/val)) " &
               "((Box2 ^val 7) .get)",
               "7")

  test "Self in annotation position is declaration-bound":
    # Type-position Self is fixed by a declaration/conformance; Self:msg
    # remains an unbound type-direct message value.
    check_eval("(protocol Eq (message eq [other : Self] : Bool)) " &
               "(type P ^props {^a Int}) " &
               "(impl Eq for P " &
               "  (message eq [other : Self] : Bool (== self/a other/a))) " &
               "[((P ^a 1) .Eq:eq (P ^a 1)) ((P ^a 1) .Eq:eq (P ^a 2))]",
               "[true false]")
    # Return position, and a nested/optional occurrence.
    check_eval("(type P ^props {^a Int} " &
               "  (message me [] : Self self) " &
               "  (message all [xs : (List Self)] : Int ($size xs)) " &
               "  (message maybe [o : Self?] : Bool ($absent? o))) " &
               "(var p (P ^a 1)) " &
               "[(same? (p .me) p) (p .all [(P ^a 2)]) (p .maybe nil)]",
               "[true 1 true]")
    # Both receiver directions retain the original Dog input contract.
    check_eval("(type Dog ^props {^n Str}) (type Pup : Dog ^props {}) " &
               "(protocol Eq (message eq [other : Self] : Bool)) " &
               "(impl Eq for Dog (message eq [other : Self] : Bool true)) " &
               "[((Dog ^n \"d\") .Eq:eq (Pup ^n \"p\")) " &
               " (try ((Pup ^n \"p\") .Eq:eq (Dog ^n \"d\")) " &
               "  catch TypeFault $err/expected)]",
               "[true true]")
    # Shared defaults get independent conformance-bound signatures.
    check_eval("(protocol Eq (message eq [other : Self] : Bool true)) " &
               "(type A ^props {^a Int}) (type B ^props {^a Int}) " &
               "(impl Eq for A) (impl Eq for B) " &
               "[((A ^a 1) .Eq:eq (A ^a 2)) " &
               " (try ((A ^a 1) .Eq:eq (B ^a 2)) " &
               "  catch TypeFault $err/expected)]",
               "[true \"A\"]")
    # Annotating the receiver itself is a tautology: accepted, discarded, and
    # builds the same signature as `[self]` — which is what lets a declaration
    # spelled either way satisfy the impl compatibility check.
    check_eval("(protocol L (message label [self : Self] : Str)) " &
               "(type P ^props {^n Str}) " &
               "(impl L for P (message label [] : Str self/n)) " &
               "((P ^n \"x\") .L:label)",
               "\"x\"")
    # Outside a message or ctor body there is no receiver to name.
    check_runtime_error("(fn f [x : Self] x) (f 1)",
                        "Self requires a declaring receiver type")

  test "self is immutable inside a message body":
    # The diagnostic names the receiver rather than suggesting `var`, which is
    # not a fix a caller could apply to `self` (design §10).
    check_compile_error(
      "(type Box ^props {^v Int} (message bad [] (set self 42) self))",
      "'self' is the receiver and cannot be reassigned")

  test "super delegates to the implementation above, relative to the enclosing type":
    check_eval("(type A ^props {} (message greet [] : Str \"A\")) " &
               "(type B : A ^props {} " &
               "  (message greet [] : Str ^^override ($to_str \"B+\" (super .greet)))) " &
               "(type C : B ^props {} " &
               "  (message greet [] : Str ^^override ($to_str \"C+\" (super .greet)))) " &
               "[((B) .greet) ((C) .greet)]",
               "[\"B+A\" \"C+B+A\"]")

  test "super passes arguments to the parent implementation":
    check_eval("(type A ^props {} (message scale [n] : Int (* n 2))) " &
               "(type B : A ^props {} " &
               "  (message scale [n] : Int ^^override (+ (super .scale n) 1))) " &
               "((B) .scale 10)",
               "21")

  test "super with no parent is a compile error":
    check_compile_error(
      "(type X ^props {} (message m [] : Str (super .m)))",
      "super is only valid")

  test "a type cannot qualify a super send":
    check_eval("(type A ^props {} (message m [] : Str \"A\")) " &
               "(type B : A ^props {} " &
               "  (message m [] : Str ^^override (super .A:m))) " &
               "(try ((B) .m) " &
               "catch CallKindFault [$err/where $err/expected])",
               "[\"super send\" \"Protocol\"]")

  test "super delegates a protocol message from the nominal parent":
    # `archive/docs/spec/protocols.md` already keeps only providers at the nearest
    # applicable receiver depth, so resolving from the parent *is* "continue the
    # walk from above the enclosing type" — no new precedence rule was needed.
    # The qualifier names the message; the parent selects the impl.
    check_eval("(protocol P (message m [] : Str)) " &
               "(type A ^props {}) (impl P for A (message m [] : Str \"A\")) " &
               "(type B : A ^props {}) " &
               "(impl P for B (message m [] : Str ($to_str \"B+\" (super .P:m)))) " &
               "((B) .P:m)",
               "\"B+A\"")
    # Three deep, and the inline-impl spelling, which shares the enclosing type.
    check_eval("(protocol P (message m [] : Str)) " &
               "(type A ^props {} (impl P (message m [] : Str \"A\"))) " &
               "(type B : A ^props {} " &
               "  (impl P (message m [] : Str ($to_str \"B+\" (super .P:m))))) " &
               "(type C : B ^props {} " &
               "  (impl P (message m [] : Str ($to_str \"C+\" (super .P:m))))) " &
               "((C) .P:m)",
               "\"C+B+A\"")
    # A level with no provider is skipped rather than erroring: nearest
    # applicable receiver depth, not "the immediate parent must implement it".
    check_eval("(protocol P (message m [] : Str)) " &
               "(type A ^props {}) (impl P for A (message m [] : Str \"A\")) " &
               "(type B : A ^props {}) " &
               "(type C : B ^props {}) " &
               "(impl P for C (message m [] : Str ($to_str \"C+\" (super .P:m)))) " &
               "((C) .P:m)",
               "\"C+A\"")
    # Nothing above at all is a recoverable MessageFault naming the parent.
    check_eval("(protocol P (message m [] : Str)) " &
               "(type A ^props {}) " &
               "(type B : A ^props {}) " &
               "(impl P for B (message m [] : Str (super .P:m))) " &
               "(try ((B) .P:m) catch MessageFault $err/receiver_type)",
               "\"A\"")
    # `Self:` names no qualifier, so it is exactly the bare super send.
    check_eval("(type A ^props {} (message g [] : Str \"A\")) " &
               "(type B : A ^props {} " &
               "  (message g [] : Str ^^override ($to_str \"B+\" (super .Self:g)))) " &
               "((B) .g)",
               "\"B+A\"")

  test "super still rejects a dynamic callee":
    # super's target is fixed statically; an expression yielding a message value
    # cannot be checked against the parent at compile time, so it stays refused.
    check_compile_error(
      "(protocol P (message m [] : Str)) " &
      "(type A ^props {} (impl P (message m [] : Str \"A\"))) " &
      "(type B : A ^props {} " &
      "  (message go [] : Str (var q P:m) (super .%q)))",
      "is a dynamic callee")

  test "super is robust against a local shadowing the parent or enclosing name":
    # super resolves no user-visible name: the owner's parent is recorded on
    # the message body when the type is created.
    check_eval("(type A ^props {} (message m [] : Str \"A\")) " &
               "(type B : A ^props {} " &
               "  (message m [] : Str ^^override (do (let A 1) (super .m)))) " &
               "((B) .m)",
               "\"A\"")
    check_eval("(type A ^props {} (message m [] : Str \"A\")) " &
               "(type B : A ^props {} " &
               "  (message m [] : Str ^^override (do (let B 1) (super .m)))) " &
               "((B) .m)",
               "\"A\"")

  test "super works inside a closure nested in the message body":
    check_eval("(type A ^props {} (message m [] : Str \"A\")) " &
               "(type B : A ^props {} " &
               "  (message m [] : Str ^^override (var f (fn [] (super .m))) " &
               "                      ($to_str \"B+\" (f)))) " &
               "((B) .m)",
               "\"B+A\"")

  test "super stays per-type when one declaration is created with two parents":
    # The parent identity lives on the message body, which the compiler emits
    # once for the declaration site. Creating that `type` again with a different
    # A computed parent must not retarget types created before it.
    check_eval("(type A ^props {} (message m [] : Str \"A\")) " &
               "(type B ^props {} (message m [] : Str \"B\")) " &
               "(fn make [p] " &
               "  (type C : p ^props {} (message up [] : Str (super .m))) " &
               "  C) " &
               "(let C1 (make A)) (let C2 (make B)) " &
               "[((C1) .up) ((C2) .up)]",
               "[\"A\" \"B\"]")

  test "self cannot be rebound by a nested binder in a message body":
    check_compile_error(
      "(type T ^props {} (message m [] (fn f [self] self) (f 42)))",
      "cannot be rebound in a message body")

  test "super keeps its parent through task and control-flow sub-bodies":
    check_eval("(type A ^props {} (message m [] : Str \"A\")) " &
               "(type B ^props {} (message m [] : Str \"B\")) " &
               "(fn make [p] (type C : p ^props {} " &
               "  (message up [] : (Task Str Error) " &
               "    (spawn ^lane root (do (var out \"\") " &
               "      (for x in [1] (try " &
               "        (match x ^!exhaustive when 1 (set out (super .m))) ensure nil)) " &
               "      out)))) C) " &
               "(let C1 (make A)) (let C2 (make B)) " &
               "[(await ((C1) .up)) (await ((C2) .up)) (await ((C1) .up))]",
               "[\"A\" \"B\" \"A\"]")

  test "a qualified send with no visible impl raises a catchable MessageFault":
    check_eval("(protocol P (message m [] : Int)) (type T ^props {}) " &
               "(try ((T) .P:m) catch MessageFault $err/protocol)",
               "\"P\"")

  test "a receiver with no nominal type still raises a catchable MessageFault":
    check_eval("(protocol P (message m [] : Int)) " &
               "(try (nil .P:m) catch MessageFault $err/protocol)",
               "\"P\"")

suite "spec — respond_to? (design §3)":
  const shapes =
    "(type X ^props {^n Int} (message init [] : Str \"i\")) " &
    "(type Y ^props {^n Int}) "

  test "respond_to? answers whether a bare send would resolve":
    check_eval(shapes & "[($respond_to? (X ^n 1) \"init\") " &
               " ($respond_to? (X ^n 1) \"deinit\") " &
               " ($respond_to? (Y ^n 1) \"init\")]",
               "[true false false]")
    # A Sym names the message as readily as a Str.
    check_eval(shapes & "($respond_to? (X ^n 1) `init)", "true")
    # It reuses the resolution a send uses, so built-in receivers answer too
    # rather than being a separate table that can drift.
    check_eval("[($respond_to? [1 2] \"size\") ($respond_to? [1 2] \"nope\") " &
               " ($respond_to? 5 \"nope\") ($respond_to? nil \"init\")]",
               "[true false false false]")

  test "respond_to? is not an optional dot send":
    # `?.message` guards the *receiver*: an absent one short-circuits, but a present
    # one with an unknown message still raises. The two compose.
    check_eval(shapes &
               "(try ((X ^n 1) ?.deinit) catch MessageFault \"raised\")",
               "\"raised\"")
    check_eval(shapes &
               "(if ($respond_to? (X ^n 1) \"deinit\") \"sent\" else \"skipped\")",
               "\"skipped\"")
    check_eval(shapes & "(if ($respond_to? (X ^n 1) \"init\") " &
               "  ((X ^n 1) .init) else \"skipped\")",
               "\"i\"")

  test "respond_to? rejects a bad arity or a non-name":
    check_eval_error("($respond_to? 1)", "expects a value and a message name")
    check_eval_error("($respond_to? 1 2)", "expects a Sym or Str message name")

suite "spec — absence-guarded sends (design §3)":
  # `?.message` guards on the *receiver* only. It is a call-site choice, not a rule
  # about nil: an ordinary send on an absent receiver is still an error, and `impl P for Nil`
  # still wins on a plain send.
  const guarded =
    "(type X ^props {^n Int} " &
    "  (message msg [] : Str \"x\") (message add [k] : Int (+ self/n k))) " &
    "(protocol P (message pm [] : Str)) " &
    "(impl P for X (message pm [] : Str \"x-pm\")) "

  test "an absent receiver yields itself; a present one dispatches":
    check_eval(guarded & "[((X ^n 1) ?.msg) (nil ?.msg)]",
               "[\"x\" nil]")
    check_eval(guarded & "[((X ^n 1) ?.P:pm) (nil ?.P:pm)]",
               "[\"x-pm\" nil]")
    check_eval(guarded & "[((X ^n 1) ?.add 10) (nil ?.add 10)]", "[11 nil]")

  test "zero-argument path sends support qualified held and optional forms":
    check_eval(guarded &
               "(var x (X ^n 1)) (var absent nil) (var m P:pm) " &
               "[x/?.msg absent/?.msg x/.P:pm x/.%m absent/?.%m]",
               "[\"x\" nil \"x-pm\" \"x-pm\" nil]")
    check_eval(guarded &
               "(let cell ($cell (X ^n 1))) (let empty ($cell nil)) " &
               "[cell/.get/.P:pm empty/.get/?.P:pm]",
               "[\"x-pm\" nil]")

  test "path sends distinguish stored nil from a missing lookup":
    check_eval("""
      (let data {^x nil})
      [(try data/x/.size catch Fault "fault")
       (try (data/x .size) catch Fault "fault")
       (try (/x/.size data) catch Fault "fault")
       (data/x ?.size)
       data/x/?.size
       data/missing/.size
       (/missing/.size data)]
    """, "[\"fault\" \"fault\" \"fault\" nil nil nil nil]")
    check_eval("""
      (let cell ($cell nil))
      [(try cell/.get/.size catch Fault "fault")
       (try (/.get/.size cell) catch Fault "fault")
       cell/.get/?.size]
    """, "[\"fault\" \"fault\" nil]")

  test "absence is decided before the message name, but never hides a typo":
    # An absent receiver short-circuits an unknown message too — the guard is
    # about the receiver. A *present* receiver still reports the bad name.
    check_eval(guarded & "(nil ?.no_such_message)", "nil")
    check_eval(guarded &
               "(try ((X ^n 1) ?.no_such_message) " &
               " catch MessageFault $err/.message)",
               "\"no message 'no_such_message' on X\"")

  test "a guarded send evaluates its receiver once and skips arguments":
    check_eval(guarded &
               "(var hits ($cell 0)) " &
               "(fn bump [] (hits .update (fn [n] (+ n 1))) 1) " &
               "(var a (nil ?.add (bump))) " &
               "(var b ((X ^n 1) ?.add (bump))) " &
               "[a b hits/.get]",
               "[nil 2 1]")
    check_eval(guarded &
               "(var seen ($cell 0)) " &
               "(fn recv [] (seen .update (fn [n] (+ n 1))) nil) " &
               "[((recv) ?.msg) seen/.get]",
               "[nil 1]")

  test "an optional dot send does not change what a plain dot send means for nil":
    # archive/docs/spec/protocols.md: Nil is an ordinary nominal type with no dispatch
    # carve-out, so a bare send still fails and an explicit impl still wins.
    check_eval(guarded &
               "(try (nil .msg) catch MessageFault $err/.message)",
               "\"no message 'msg' on Nil\"")
    # And the two spellings stay distinguishable even then: `.message` dispatches to
    # the Nil impl, `?.message` short-circuits before any lookup. The guard is a
    # call-site statement that this send tolerates absence — not a lookup that
    # sometimes finds nil's impl and sometimes does not.
    check_eval("(protocol P (message pm [] : Str)) " &
               "(impl P for Nil (message pm [] : Str \"nil-pm\")) " &
               "[(nil .P:pm) (nil ?.P:pm)]",
               "[\"nil-pm\" nil]")

  test "every .callee form guards identically":
    # The lowering is shared, so each spelling must guard the same way:
    # held message values, computed callees, Self:m, and the leading self-send.
    check_eval(guarded & "(var m P:pm) [((X ^n 1) ?.%m) (nil ?.%m)]",
               "[\"x-pm\" nil]")
    check_eval(guarded &
               "(fn pick [] P:pm) [((X ^n 1) ?.%(pick)) (nil ?.%(pick))]",
               "[\"x-pm\" nil]")
    check_eval(guarded & "[((X ^n 1) ?.Self:msg) (nil ?.Self:msg)]",
               "[\"x\" nil]")
    # Leading `(?.m)` is the guarded self-send. It is observable inside an
    # `impl P for Nil` body, where lexical self is itself absent.
    check_eval("(type L ^props {} (message a [] : Int 7) " &
               "  (message b [] : Int (?.a))) ((L) .b)",
               "7")
    check_eval("(protocol P (message pm [] : Str)) " &
               "(impl P for Nil (message pm [] : Str ($to_str (?.missing)))) " &
               "(nil .P:pm)",
               "\"nil\"")

  test "named arguments and spreads are skipped when the receiver is absent":
    check_eval(guarded &
               "(type Y ^props {} (message k [a, ^b : Int = 0] : Int (+ a b))) " &
               "(var hits ($cell 0)) " &
               "(fn bump [] (hits .update (fn [n] (+ n 1))) 5) " &
               "[((Y) ?.k 1 ^b (bump)) (nil ?.k 1 ^b (bump)) hits/.get]",
               "[6 nil 1]")
    check_eval(guarded &
               "(type Z ^props {} (message sum [xs...] : Int ($size xs))) " &
               "(var args [1 2 3]) " &
               "[((Z) ?.sum args...) (nil ?.sum args...)]",
               "[3 nil]")

  test "optional dot sends are rejected where a receiver cannot be absent":
    check_compile_error(
      "(type A ^props {} (message m [] : Int 1)) " &
      "(type B : A ^props {} (message m [] : Int (super ?.m)))",
      "super is never absent")
    check_eval("(var x {^a 1}) (/a x)", "1")

suite "spec — protocol intersection types":
  # `(& P Q ...)` requires every operand. Single inheritance makes an
  # intersection of *types* uninhabitable, so operands must be protocols.
  const protos =
    "(protocol Shown (message show [] : Str)) " &
    "(protocol Sized (message sz [] : Int)) " &
    "(type Both ^props {}) (type OnlyShown ^props {}) (type Dog ^props {}) " &
    "(impl Shown for Both (message show [] : Str \"b\")) " &
    "(impl Sized for Both (message sz [] : Int 1)) " &
    "(impl Shown for OnlyShown (message show [] : Str \"o\")) "

  test "an intersection requires every operand":
    check_eval(protos & "((fn [a : (& Shown Sized)] \"ok\") (Both))", "\"ok\"")
    check_eval(protos &
               "(try ((fn [a : (& Shown Sized)] \"ok\") (OnlyShown)) " &
               " catch TypeFault $err/expected)",
               "\"(& Shown Sized)\"")

  test "intersections compose inside containers and props":
    check_eval(protos &
               "((fn [xs : (List (& Shown Sized))] ($size xs)) [(Both)])", "1")
    check_eval(protos & "(type Box ^props {^item (& Shown Sized)}) " &
               "(var b (Box ^item (Both))) (var it b/item) " &
               "(it .Shown:show)", "\"b\"")
    check_eval(protos & "(type Box2 ^props {^item (& Shown Sized)}) " &
               "(try (Box2 ^item (OnlyShown)) catch TypeFault $err/where)",
               "\"field 'item' for Box2\"")
    check_eval(protos & "((fn [a : (| Int (& Shown Sized))] \"ok\") (Both))",
               "\"ok\"")

  test "operand order is insignificant at every comparison site":
    # Matching, the stored type of an invariant container, and a callable
    # signature all go through one canonical form, so no site can disagree.
    check_eval(protos & "((fn [a : (& Sized Shown)] \"ok\") (Both))", "\"ok\"")
    check_eval(protos &
               "(fn keep [c : (Cell (& Shown Sized))] c) " &
               "(fn same [c : (Cell (& Sized Shown))] c) " &
               "(((same (keep ($cell (Both)))) .get) .Shown:show)",
               "\"b\"")
    check_eval(protos &
               "(protocol Q (message m [v : (& Shown Sized)] : Str)) " &
               "(impl Q for Both (message m [v : (& Sized Shown)] : Str \"q\")) " &
               "((Both) .Q:m (Both))",
               "\"q\"")

  test "union signatures are order-insensitive too (shared canonical form)":
    # Regression guard: this failed before intersection work introduced the
    # shared `typeExprEquivalent` seam, and it proves the seam reaches
    # signature comparison rather than only boundary closure.
    check_eval("(protocol A) (protocol B) (type X ^props {}) " &
               "(impl A for X) " &
               "(protocol P (message m [v : (| A B)] : Str)) " &
               "(impl P for X (message m [v : (| B A)] : Str \"ok\")) " &
               "((X) .P:m (X))",
               "\"ok\"")

  test "operands must be resolved protocols, checked on use not definition":
    # Annotations resolve lazily, so an unused invalid intersection still
    # loads — the same latitude that makes forward references work.
    check_eval(protos & "(fn never [a : (& Shown Dog)] a) \"loaded\"",
               "\"loaded\"")
    check_runtime_error(protos & "((fn [a : (& Shown Dog)] a) (Both))",
                        "intersection of types is uninhabitable")
    check_runtime_error(protos & "((fn [a : (& Shown)] a) (Both))",
                        "requires at least two protocols")
    check_runtime_error(protos &
                        "((fn (g item) [a : (& item Shown)] a) (Both))",
                        "type parameters cannot carry protocol constraints")

  test "intersections honor protocol inheritance and receiver ancestry":
    check_eval("(protocol Shown (message show [] : Str)) " &
               "(protocol Sized (message sz [] : Int)) " &
               "(type Parent ^props {}) (type Child : Parent ^props {}) " &
               "(impl Shown for Parent (message show [] : Str \"p\")) " &
               "(impl Sized for Parent (message sz [] : Int 1)) " &
               "((fn [a : (& Shown Sized)] \"ok\") (Child))",
               "\"ok\"")
    check_eval("(protocol Shown (message show [] : Str)) " &
               "(protocol Sized (message sz [] : Int)) " &
               "(protocol SubShown ^inherit [Shown] (message extra [] : Int)) " &
               "(type Q ^props {}) " &
               "(impl SubShown for Q (message show [] : Str \"q\") " &
               "  (message extra [] : Int 2)) " &
               "(impl Sized for Q (message sz [] : Int 3)) " &
               "((fn [a : (& Shown Sized)] \"ok\") (Q))",
               "\"ok\"")

  test "forward-referenced protocols resolve inside an intersection":
    check_eval("(fn takes [a : (& Early Late)] \"ok\") " &
               "(protocol Early) (protocol Late) (type G ^props {}) " &
               "(impl Early for G) (impl Late for G) (takes (G))",
               "\"ok\"")

suite "spec — hidden impl diagnostics (archive/docs/spec/protocols.md)":
  # A conformance failure must distinguish "no impl exists" from "an impl
  # exists but is not visible here", and must name the module whose scope
  # governs the check — importing anywhere else is a no-op.
  proc hintDir(): string =
    result = getTempDir() / "gene_spec_hidden_impls"
    removeDir(result)
    createDir(result)
    writeFile(result / "proto.gene",
      "(protocol Shown (message show [] : Str))\n" &
      "(type Widget ^props {})\n" &
      "(type Base ^props {})\n" &
      "(type Derived : Base ^props {})\n")
    writeFile(result / "provider.gene",
      "(import Shown Widget ^from \"./proto\")\n" &
      "(impl Shown for Widget ^^export (message show [] : Str \"w\"))\n")
    writeFile(result / "unexported.gene",
      "(import Shown Base ^from \"./proto\")\n" &
      "(impl Shown for Base (message show [] : Str \"b\"))\n")

  proc loadError(dir, name, source: string): string =
    writeFile(dir / name, source)
    let app = newApplication(dir)
    try:
      discard app.loadFileModule(dir / name)
      return ""
    except CatchableError as e:
      return e.msg

  test "an exported scoped impl names the module the import must land in":
    let dir = hintDir()
    let msg = loadError(dir, "main.gene",
      "(import Shown Widget ^from \"./proto\")\n" &
      "(import ^from \"./provider\")\n" &
      "(fn takes [a : Shown] \"ok\")\n" &
      "(takes (Widget))\n")
    check "import_impl Shown for Widget ^from" in msg
    check "provider.gene" in msg
    check "main.gene" in msg          # the checking module, not the impl's

  test "the named module is the annotation's, not the caller's":
    # The no-op trap: telling an application author to import into their own
    # module does nothing when the failing annotation belongs to a library.
    let dir = hintDir()
    writeFile(dir / "lib.gene",
      "(import Shown Widget ^from \"./proto\")\n" &
      "(fn lib_takes [a : Shown] \"ok\")\n")
    let msg = loadError(dir, "app.gene",
      "(import Shown Widget ^from \"./proto\")\n" &
      "(import lib_takes ^from \"./lib\")\n" &
      "(import ^from \"./provider\")\n" &
      "(lib_takes (Widget))\n")
    check "lib.gene" in msg
    check "app.gene" notin msg

  test "an unexported scoped impl advises export before import":
    let dir = hintDir()
    let msg = loadError(dir, "main.gene",
      "(import Shown Base ^from \"./proto\")\n" &
      "(import ^from \"./unexported\")\n" &
      "(fn takes [a : Shown] \"ok\")\n" &
      "(takes (Base))\n")
    check "^^export" in msg
    check "import_impl" notin msg

  test "a hidden impl found through ancestry names its own pair":
    # `import_impl` copies an exact pair, so advising the *queried* pair would
    # be a command that fails: the impl is for Base, the value is a Derived.
    let dir = hintDir()
    writeFile(dir / "baseprov.gene",
      "(import Shown Base ^from \"./proto\")\n" &
      "(impl Shown for Base ^^export (message show [] : Str \"b\"))\n")
    let msg = loadError(dir, "main.gene",
      "(import Shown Base Derived ^from \"./proto\")\n" &
      "(import ^from \"./baseprov\")\n" &
      "(fn takes [a : Shown] \"ok\")\n" &
      "(takes (Derived))\n")
    check "import_impl Shown for Base ^from" in msg
    check "for Derived" notin msg

  test "a qualified send gets the same advice":
    let dir = hintDir()
    let msg = loadError(dir, "main.gene",
      "(import Shown Widget ^from \"./proto\")\n" &
      "(import ^from \"./provider\")\n" &
      "((Widget) .Shown:show)\n")
    check "no implementation of message 'show'" in msg
    check "import_impl Shown for Widget ^from" in msg

  test "no hint when nothing is hidden":
    # The negative cases matter most: advice that fires when no impl exists
    # would be worse than today's bare message. Overlay impls are deliberately
    # unenumerable, so they stay silent too — pinned, not silently regressed.
    check_eval("(protocol Shown (message show [] : Str)) " &
               "(type N ^props {}) (fn takes [a : Shown] \"ok\") " &
               "(try (takes (N)) catch TypeFault $err/.message)",
               "\"parameter 'a' expected Shown, got (type N)\"")
    check_eval("(protocol Shown (message show [] : Str)) " &
               "(type H ^props {}) (fn takes [a : Shown] \"ok\") " &
               "(fn hidden [] (impl Shown for H (message show [] : Str \"h\")) " &
               "  (takes (H))) " &
               "(try (hidden) catch TypeFault $err/.message)",
               "\"parameter 'a' expected Shown, got (type H)\"")

suite "spec — protocol derive from design":
  test "protocol-local derive can generate an impl":
    check_eval("(protocol HasLabel " &
               "  (message label [self] : Str) " &
               "  (derive [t : Type, req] " &
               "    `(impl HasLabel for %t " &
               "       (message label [self] : Str self/name)))) " &
               "(type MenuItem ^props {^name Str} ^derive [HasLabel]) " &
               "((MenuItem ^name \"Soup\") .HasLabel:label)",
               "\"Soup\"")

  test "derive may target another protocol but only the deriving type":
    # Cross-protocol generation (the Delegate case) is allowed.
    check_eval("(protocol Other) " &
               "(protocol HasLabel " &
               "  (derive [t : Type, req] `(impl Other for %t))) " &
               "(type MenuItem ^props {^name Str} ^derive [HasLabel]) " &
               "\"ok\"", "\"ok\"")
    # A generated impl whose receiver is not the deriving type is rejected.
    expect GeneError:
      discard run(compileSource("(protocol Other) " &
                                "(type Elsewhere ^props {}) " &
                                "(protocol HasLabel " &
                                "  (derive [t : Type, req] " &
                                "    `(impl Other for Elsewhere))) " &
                                "(type MenuItem ^props {^name Str} " &
                                "  ^derive [HasLabel])"),
                  newGlobalScope())

suite "spec — binding forms from design §12.1":
  test "bound special-form heads report the collision":
    check_compile_error("(fn mod [a b] a) (mod x 1)",
                        "mod is a special form, but a binding named mod is in scope")
    check_compile_error("(fn f [loop] (loop (break)))",
                        "loop is a special form")
    # The suggested alias is the spelling the import reader accepts.
    check_compile_error("(import $bit/[set]) (set 5 1)", "[set:other_name]")
    check_eval("(import $bit/[set:bit_set]) (bit_set 5 1)", "7")
    check_compile_error("(fn outer [loop] (fn inner [] (loop (break))))",
                        "loop is a special form")
    check_compile_error("(import loop ^from \"./unused.gene\") (loop)",
                        "loop is a special form")
    check_eval("(let mod 1) mod", "1")
    check_eval("(fn once [] 1) (once)", "1")
    check_eval("(let loop 1) (quote (loop (break)))",
               "(loop (break))")
    check_eval("(fn first [] (let loop 1) loop) " &
               "(fn second [] (loop (break)) 2) (second)", "2")
    check_eval("(let path 1) (let msg 2) (let a {^b 4}) " &
               "[a/b path msg]", "[4 1 2]")

  test "binding declarations reject extra values and unknown props":
    for source in ["(let v 1 2)", "(var v 1 2)", "(let v : Int 1 2)",
                   "(const K 1 2)", "(const K : Int 1 2)",
                   "(let [a b] [1 2] 3)"]:
      check_compile_error(source, "expects a pattern")
    for form in ["let", "var", "const"]:
      check_compile_error("(" & form & " v 1 ^x 2)", "does not accept ^x")
    check_compile_error("(let v 1 (Path \"a\"))", "write (/a (g))")
    check_compile_error("(var v 1 .size)", "write (/a (g))")

  test "binding shape checks preserve omitted values and typed constants":
    check_eval("(let v) (var w) [v w]", "[nil nil]")
    check_eval("(let v : Int 1) (const K : Int 7) [v K]", "[1 7]")
    check_eval("(var x ^^private 1) x", "1")
    check_eval_error("(const K : Int \"wrong\")", "Int")

  test "let binds a fixed value; var is rebindable":
    check_eval("(let x 10) (var y 1) (set y 2) [x y]", "[10 2]")

  test "set on a let binding is a compile error":
    check_compile_error("(let x 10) (set x 20)",
                        "cannot set 'x'")

  test "const binds a value that resolves before runtime":
    check_eval("(const K 5) (const S \"hi\") [K S]", "[5 \"hi\"]")
    check_eval("(const K : Int 7) K", "7")

  test "set on a const binding is a compile error":
    check_compile_error("(const K 5) (set K 6)", "cannot set 'K'")

  test "a const initializer must already be a constant":
    # The subset is what lets `const` mean one thing on both backends without
    # any of §11.2's deferred compile-time evaluation: the value is in hand at
    # compile time rather than produced by running something.
    check_compile_error("(const K (+ 1 2))", "requires a constant value")
    # A bare symbol is a binding read, not a literal — including one naming
    # another const, which is what tier 1 would have to admit deliberately.
    check_compile_error("(let y 1) (const K y)", "requires a constant value")
    check_compile_error("(const A 1) (const K A)", "requires a constant value")
    check_compile_error("(const K ($cell 0))", "requires a constant value")
    check_compile_error("(const K)", "requires a value")
    check_compile_error("(const [a b] [1 2])", "requires a plain name")

  test "const is a module-level declaration":
    # A body-level binding is created per call and a loop body's per iteration;
    # neither is a value that resolves before runtime. `let` covers those, and
    # its value in a body is fixed anyway.
    check_compile_error("(fn f [] (const K 1)) (f)",
                        "cannot appear inside a function")
    check_compile_error("(var i 0) (while (< i 1) (const K 1) (set i 1))",
                        "cannot appear inside a loop")

  test "a const use is folded to its value, and a shadow still wins":
    # design §12.1: a const resolves before runtime, so a use of one is the
    # value rather than a load of it. What must survive folding is shadowing —
    # `parentSlot` answers the nearest enclosing binding, so anything closer
    # than the module must win.
    check_eval("(const K 5) (fn f [] K) (f)", "5")
    check_eval("(const K 5) (fn f [] (fn g [] K)) ((f))", "5")
    check_eval("(const K 5) (fn f [K] K) (f 9)", "9")
    check_eval("(const K 5) (fn f [] (var K 9) K) (f)", "9")
    # The one a naive fold gets wrong: an intervening closure local.
    check_eval("(const K 5) (fn outer [] (var K 9) (fn inner [] K)) ((outer))",
               "9")
    check_eval("(const K 5) K", "5")

  test "a const must be declared unconditionally, so a fold cannot outrank it":
    # The failure this rules out: a const nested in a branch clears both
    # `inFunction` and `loopDepth`, so the position check used to admit it,
    # and folding then read a value the binding never received —
    #     (if true (const K 2) (const K 1)) (fn f [] K)
    # evaluated `(f)` to 1 while `K` was 2. One name, two values, one program.
    check_eval_error("(if true (const K 2) else (const K 1)) (fn f [] K) [(f) K]",
                     "declared unconditionally")
    check_eval_error("(if true (const K 1)) K", "declared unconditionally")
    check_eval_error("(match 1 when 1 (const K 1) else nil) K",
                     "declared unconditionally")
    # `do` is transparent grouping, not a branch: a const under it really is
    # unconditional, so it stays legal and stays foldable.
    check_eval("(do (const K 5)) (fn f [] K) [(f) K]", "[5 5]")
    # The position restriction is a compile-time error, where a duplicate is
    # still caught at module init by opDefineName.
    check_eval_error("(fn f [] (const K 1))", "cannot appear inside a function")
    check_eval_error("(const K 1) (const K 2)", "duplicate binding: K")
    check_eval_error("(const K 1) (let K 2)", "duplicate binding: K")

  test "an aggregate const does not poison typed_native lowering":
    # compileConst puts *every* const in `aotConstants`, where a `let` qualifies
    # only as a bare Int/Float. That is safe because the read sites take only
    # scalars — asserted in a comment until this test, and the thing it buys is
    # the first check: a kernel names a constant instead of a bare literal.
    let chunk = compileSource("(const SCALE 3) (const TABLE [1 2 3]) " &
                              "(fn k [x : I64] : I64 (* x SCALE))")
    check chunk.functions[0].aotExpr.kind != vkNil
    check "gene_aot_int_mul" in nativeFunction(chunk.emitExperimentalC(), "k")
    checkCRuns(chunk.emitExperimentalC() & "\nint main(void) { printf(\"%lld\", (long long)gene_native_k(5)); }",
      "native_aggregate_const", "15")
    check_eval("(const SCALE 3) (const TABLE [1 2 3]) " &
               "(fn k [x : I64] : I64 (* x SCALE)) (k 5)", "15")

  test "folding a namespace const does not leak across namespaces":
    # §12.1 admits a const at namespace level too, and the fold table is keyed
    # by name alone — so the case that would expose a table shared between
    # compilers is two namespaces declaring the same const name.
    check_eval("(ns a (const K 1) (fn f [] K)) (ns b (const K 2) (fn f [] K)) " &
               "[(a/f) (b/f)]", "[1 2]")
    # A namespace const shadows a module one inside, and not outside.
    check_eval("(const K 5) (ns n (const K 7) (fn f [] K)) [(n/f) K]", "[7 5]")
    check_eval("(const K 5) (ns n (fn f [] K)) (n/f)", "5")
    check_eval("(ns n (const K 5) (fn f [] (var K 9) K)) (n/f)", "9")

  test "a folded const aggregate is still frozen":
    # Folding shares one Value across every use site, which is only safe
    # because the aggregate was frozen at definition.
    check_eval("(const XS [1 2 3]) (fn f [] XS) (f)", "#[1 2 3]")
    check_eval_error("(const XS [1 2 3]) (fn f [] XS) ((f) .push 4)",
                     "cannot mutate immutable List")

  test "a const aggregate is frozen, where a let aggregate is not":
    # The one place const differs from let in what the *value* does rather than
    # in what the binding does. It rides on the flag `#[…]` already sets.
    check_eval("(const XS [1 2 3]) XS", "#[1 2 3]")
    check_eval("(const M {^a 1 ^b [2 3]}) M", "#{^a 1 ^b #[2 3]}")
    check_eval("(let xs [1 2 3]) (xs .push 4) xs", "[1 2 3 4]")
    check_eval_error("(const XS [1 2 3]) (XS .push 4)",
                     "cannot mutate immutable List")

  test "set rejects extra arguments and requires a glued path target":
    check_compile_error("(var x 1) (set x 2 3)",
                        "set requires exactly a target and a value")
    check_compile_error("(var x {^n 1}) (set x /n 2)",
                        "set path assignment requires one glued path")
    check_eval("(var x {^n 1}) (set x/n 2) x/n", "2")

  test "set assigns in place through a path":
    # design §12.1. A symbol target rebinds; a path target mutates in place.
    check_eval("(type T ^props {^n Int}) (var t (T ^n 1)) (set t/n 2) t/n", "2")
    check_eval("(var xs [1 2 3]) (set xs/0 9) xs", "[9 2 3]")
    check_eval("(var m {^a 1}) (set m/a 2) m", "{^a 2}")
    check_eval("(var xs [1 2 3]) (set xs/-1 9) xs", "[1 2 9]")
    # Only the final container is mutated; intermediates resolve read-only.
    check_eval("(type T ^props {^n Int}) (type O ^props {^inner T}) " &
               "(var o (O ^inner (T ^n 1))) (set o/inner/n 5) o/inner/n", "5")
    # It returns the stored value, which is the adapted one at a boundary.
    check_eval("(type T ^props {^n Int}) (var t (T ^n 1)) (set t/n 7)", "7")

  test "set is checked by the same rules as construction":
    # The point of routing every write through one seam: the closed schema and
    # the field types hold for assignment exactly as they do for construction.
    check_eval("(type T ^props {^n Int}) (var t (T ^n 1)) " &
               "[(try (set t/n \"bad\") catch TypeFault $err/.message) t/n]",
               "[\"field 'n' for T expected Int, got Str\" 1]")
    check_runtime_error("(type T ^props {^n Int}) (var t (T ^n 1)) " &
                        "(set t/bogus 1)", "T has no field 'bogus'")
    check_runtime_error("(type T ^props {^n Int}) (var f #(T ^n 1)) " &
                        "(set f/n 2)", "cannot mutate immutable Node")
    # A typed *body* position had no in-place writer at all before `set`, so
    # it is the case that would have reintroduced unchecked writes.
    check_eval("(type B ^props {^n Int} ^body [Str...]) " &
               "(var b (B ^n 1 \"a\")) (set b/0 \"z\") b",
               "((type B) ^n 1 \"z\")")
    check_runtime_error("(type B ^props {^n Int} ^body [Str...]) " &
                        "(var b (B ^n 1 \"a\")) (set b/0 42)",
                        "body field 0 for B expected Str")

  test "set path segments are keys, never applied":
    # Ordinary selector evaluation *applies* a callable segment; that is
    # incoherent as an assignment target, so `set` takes keys only.
    check_eval("(type T ^props {^n Int}) (var t (T ^n 1)) " &
               "(var k \"n\") (set t/%k 7) t/n", "7")
    check_runtime_error("(type T ^props {^n Int}) (var t (T ^n 1)) " &
                        "(var k `n) (set t/%k 7)",
                        "is not supported")
    check_runtime_error("(type T ^props {^n Int}) (var t (T ^n 1)) " &
                        "(fn f [x] x) (set t/%f 1)",
                        "set path segment must be a name")
    check_compile_error("(var t {^n 1}) (set t/.size 1)",
                        "cannot assign through a message segment")

  test "set rejects the virtual Node projections":
    # `head`/`props`/`body`/`meta` are detached copies (design §1.3), so
    # assigning through one would silently write to a temporary.
    check_runtime_error("(var n (quote (u ^a 1 \"x\"))) (set n/body/0 \"z\")",
                        "cannot assign through a Node projection")
    # A real prop of that name keeps ordinary prop precedence and is assignable.
    check_eval("(type P ^props {^body Str}) (var p (P ^body \"ok\")) " &
               "(set p/body \"new\") p/body",
               "\"new\"")

  test "set may populate self during construction":
    # A ctor can fill fields incrementally; the completed instance is still
    # validated atomically at publication. The negative case — a ctor that
    # leaves a required field unset — is NOT asserted here: a ctor whose
    # validation raises corrupts the heap, which reproduces on an unmodified
    # build with `put` and no `set` at all. Recorded as its own defect.
    check_eval("(type C ^props {^x Int} (ctor [v : Int] (set self/x v))) " &
               "(var c (new C 5)) c/x",
               "5")

  test "set requires a target and exactly two operands":
    check_compile_error("(set)", "set requires exactly a target and a value")
    check_compile_error("(var t {^n 1}) (set t/n)",
                        "set requires exactly a target and a value")
    check_compile_error("(var t {^n 1}) (set t/n 1 2)",
                        "set requires exactly a target and a value")

  test "let destructuring names are immutable":
    check_compile_error("(let [a b] [1 2]) (set a 9)",
                        "cannot set 'a'")

  test "a const is a fixed binding like a named declaration":
    check_eval("(const K 10) K", "10")
    check_compile_error("(const K 10) (set K 20)", "cannot set 'K'")

  test "an inner var shadows an outer let without freezing it":
    check_eval("(let x 1) " &
               "(fn f [] (var x 2) (set x 3) x) " &
               "[(f) x]",
               "[3 1]")

  test "an inner let over an outer var is immutable in that scope":
    check_compile_error("(var x 1) (fn f [] (let x 2) (set x 3) x)",
                        "cannot set 'x'")

  test "a function parameter shadowing an outer let stays rebindable":
    check_eval("(let y 5) (fn g [y] (set y (+ y 1)) y) [(g 10) y]", "[11 5]")

  test "a match-arm binding shadowing an outer let stays rebindable":
    check_eval("(let z 1) " &
               "[(match [7] ^!exhaustive when [z] (do (set z (+ z 1)) z)) z]",
               "[8 1]")

  test "typed let checks its value at the boundary":
    check_eval("(let n : Int 5) (+ n 1)", "6")

  test "named declarations are immutable bindings":
    check_compile_error("(fn f [] 1) (set f 2)", "cannot set 'f'")
    check_compile_error("(type T ^props {}) (set T 2)",
                        "cannot set 'T'")
    check_compile_error("(ns n (let x 1)) (set n 2)",
                        "cannot set 'n'")
    check_compile_error("(protocol P) (set P 2)",
                        "cannot set 'P'")
    check_compile_error("(enum E a b) (set E 2)",
                        "cannot set 'E'")

  test "arrow delimiters are pipeline syntax rather than bindable symbols":
    check_read("(quote (a -> b))", "(quote (a -> b))")
    check_read("(quote (a => b))", "(quote (a => b))")
    for source in ["(->)", "[-> 5]", "(=>)", "[=> 5]", "(a ~ b)"]:
      expect ReadError:
        discard read(source)

suite "spec — cells from design":
  test "Cell get, set, swap, and update are explicit mutation":
    check_eval("(var count ($cell 0)) " &
               "[count/.get " &
               " (count .set 10) " &
               " (count .swap 20) " &
               " (count .update (fn [x] (+ x 1))) " &
               " count/.get]",
               "[0 10 10 21 21]")

  test "typed cells retain and enforce their value type":
    check_eval("(var count : (Cell Int) ($cell 1)) " &
               "[(count .set 2) " &
               " (try (count .swap \"bad\") " &
               "  catch TypeFault $err/where) " &
               " (try (count .update (fn [n] \"bad\")) " &
               "  catch TypeFault $err/where) " &
               " count/.get]",
               "[2 \"Cell/swap value\" \"Cell/update result\" 2]")
    check_eval("(try (do (var count : (Cell Int) ($cell \"bad\")) count) " &
               " catch TypeFault $err/expected)",
               "\"(Cell Int)\"")

  test "typed cell writes use the captured protocol visibility scope":
    check_eval("(protocol Tagged) " &
               "(type Good ^props {}) (type Bad ^props {}) " &
               "(impl Tagged for Good) " &
               "(fn capture [cell : (Cell Tagged)] cell) " &
               "(var item (capture ($cell (Good)))) " &
               "[((item .set (Good)) .head; .name) " &
               " (try (item .set (Bad)) " &
               "  catch TypeFault $err/where) " &
               " ((item .get) .head; .name)]",
               "[\"Good\" \"Cell/set value\" \"Good\"]")

  test "typed cell aliases retain the write invariant":
    check_eval("(alias IntCell (Cell Int)) " &
               "(var count : IntCell ($cell 1)) " &
               "[(try (count .set \"bad\") " &
               "  catch TypeFault $err/where) count/.get]",
               "[\"Cell/set value\" 1]")

  test "typed cells retain their invariant inside container boundaries":
    check_eval("(var counts : (List (Cell Int)) [($cell 1)]) " &
               "[(try (counts/0 .set \"bad\") " &
               "  catch TypeFault $err/where) (counts/0 .get)]",
               "[\"Cell/set value\" 1]")

  test "typed cell mismatches report their retained invariant":
    check_eval("(var item ($cell 1)) " &
               "(fn admit_any [cell : (Cell Any)] cell) " &
               "(fn require_int [cell : (Cell Int)] cell) " &
               "(admit_any item) " &
               "(try (require_int item) " &
               " catch TypeFault " &
               "   [$err/actual $err/.message])",
               "[\"(Cell Any)\" " &
               "\"parameter 'cell' expected (Cell Int), got (Cell Any); " &
               "Cell value types are invariant\"]")

suite "spec — atomic cells from design":
  test "AtomicCell load, store, swap, and compare_exchange are explicit mutation":
    check_eval("(var state ($atomic_cell 0)) " &
               "[(state .load) " &
               " (state .store 1) " &
               " (state .swap 2) " &
               " (state .compare_exchange 2 3) " &
               " (state .load)]",
               "[0 1 1 true 3]")

suite "spec — mutable containers from design":
  test "persistent and mutating container updates are explicit":
    check_eval("(var xs #[1 2 3]) " &
               "(var xs2 (xs .assoc 1 20)) " &
               "(var ys [1 2]) " &
               "(ys .set 0 9) " &
               "(var zs []) " &
               "(var pushed (zs .push nil)) " &
               "(var m #{^a 1}) " &
               "(var m2 (m .assoc \"b\" 2)) " &
               "(var mm {^a 1}) " &
               "(mm .put \"b\" 3) " &
               "(var n (quote (user ^name \"Ada\"))) " &
               "(n .put \"name\" \"Bob\") " &
               "[xs xs2 ys pushed zs m m2 (mm .get \"b\") (/name n)]",
               "[#[1 2 3] #[1 20 3] [9 2] nil [nil] #{^a 1} #{^a 1 ^b 2} 3 \"Bob\"]")

  test "List/push rejects immutable lists":
    check_eval("(try (#[1] .push 2) " &
               " catch Fault $err/.message)",
               "\"cannot mutate immutable List\"")

  test "built-in operations are type-direct messages (unqualified and path)":
    # `(x .get)` is also reachable as `(x .get)` / `x/.get`.
    check_eval("(var c ($cell 7)) (c .set 20) [(c .get) c/.get]", "[20 20]")
    check_eval("(var xs [1 2 3]) (xs .set 0 9) (xs .push 4) xs",
               "[9 2 3 4]")
    check_eval("(var m {^a 1}) (m .put \"b\" 2) (m .get \"b\")", "2")
    check_eval("(var n (quote (user ^name \"Ada\"))) " &
               "(n .put \"name\" \"Bob\") (/name n)",
               "\"Bob\"")

  test "built-in sends use the unqualified form":
    check_eval("(var c ($cell 1)) (c .set 5) (c .get)", "5")

  test "pipeline operations are messages: to_stream on iterables, map/filter/take/into on streams":
    check_eval("(var xs [1 2 3 4 5]) " &
               "((((xs .to_stream) .filter (fn [x] (> x 2))) " &
               "  .map (fn [x] (* x 10))) .into [])",
               "[30 40 50]")
    check_eval("((($range 0 3) .to_stream) .into [])", "[0 1 2]")
    check_eval("(var m {^a 1 ^b 2}) ((m .to_pairs_stream) .into [])",
               "[[\"a\" 1] [\"b\" 2]]")
    # `each` lives only in gene/stream, the rest are reachable directly from the
    # library root — both tiers resolve through `gene`, never the bare surface.
    check_eval("(var acc ($cell 0)) " &
               "(([1 2 3] .to_stream) .each (fn [x] (acc .set (+ (acc .get) x)))) " &
               "(acc .get)",
               "6")

  test "the Node accessors are messages on a node receiver":
    check_eval("(var n (quote (foo ^a 1 \"x\"))) " &
               "[(n .head) (n .props) (n .body) (n .meta)]",
               "[foo {^a 1} [\"x\"] {}]")

suite "spec — nil is stored, not dropped":
  test "nil persists in prop storage":
    check_eval("[{^a nil ^b 1} " &
               " (quote (x ^a nil ^b 1)) " &
               " (do (type T ^props {^a Int?}) " &
               "     (var t (T ^a nil)) " &
               "     t/a)]",
               "[{^a nil ^b 1} (x ^a nil ^b 1) nil]")

const pathReadFixtures = "(type P ^props {^name Str ^age Int?}) " &
  "(let p (P ^name \"Ada\")) (let m {^a 1}) (let q (quote (a ^k 1 b))) " &
  "(let l [1 2]) (let n 6) "

suite "spec — a path read that cannot be right raises":
  test "an undeclared name on a typed value raises the write error":
    for read in ["p/nmae", "(/nmae p)", "(let k \"nmae\") p/%k",
                 "((Path \"nmae\") p)", "($map [p] /nmae)",
                 "(([p] .to_stream) => /nmae -> $into [])",
                 "(?? p/nmae 5)", "p/nmae/x", "((Path ^default 7 \"nmae\") p)",
                 "(fn g [x] x/nmae) (g p)", "(p .get \"nmae\")",
                 "(set p/nmae 1)"]:
      check_eval_error(pathReadFixtures & read, "P has no field 'nmae'")
    check_eval_error("(type T) (let v (T)) v/x", "T has no field 'x'")
    check_eval_error("(type A ^props {^a Int}) (type C : A ^props {^c Int}) " &
                     "(let v (C ^a 1 ^c 2)) v/z", "C has no field 'z'")
    check_eval(pathReadFixtures & "(try p/nmae catch RuntimeFault \"caught\")",
               geneString("caught"))
  test "a name or index through a value with no members raises":
    check_eval_error(pathReadFixtures & "n/b", "Int has no fields")
    check_eval_error(pathReadFixtures & "n/b", "(/ a b)")
    check_eval_error(pathReadFixtures & "l/size", "List has no fields")
    check_eval_error(pathReadFixtures & "l/size", "/.size")
    check_eval_error("(let s \"abc\") s/x", "has no fields")
    check_eval_error("(let f (fn [] 1)) f/x", "has no fields")
    check_eval_error("(let d ($today)) d/year", "/.year")
    check_eval_error(pathReadFixtures & "n/0", "cannot be indexed through a path")
    check_eval_error("(let s \"abc\") s/0", "cannot be indexed through a path")
  test "an Int segment on a Map raises; a missing key stays nil":
    check_eval_error("(let m {^a 1}) m/0", "cannot be indexed through a path")
    check_eval_error("(let m {^a 1}) (let k 0) m/%k",
                     "cannot be indexed through a path")
    check_eval_error("(let m {{0 : \"zero\"}}) m/0",
                     "cannot be indexed through a path")
    check_eval_error("(let m {^a 1}) ((Path ^default 7 0) m)",
                     "cannot be indexed through a path")
    check_eval("(let m {{0 : \"zero\"}}) (m .get 0)", geneString("zero"))
    check_eval("(let m {^a 1}) [m/missing (let x nil) x/0]", "[nil nil nil]")
  test "a path segment on a Stream raises before pulling an item":
    let rows = "(var pulls 0) (fn ^^generator rows [] (set pulls (+ pulls 1)) " &
      "(yield {^x 10}) (yield {^x 30})) " &
      "(fn ^^generator pairs [] (set pulls (+ pulls 1)) " &
      "(yield [10 20]) (yield [30 40])) "
    for read in ["(let r (rows)) r/x", "(let r (rows)) (let k \"x\") r/%k",
                 "(let r (rows)) ((Path \"x\") r)",
                 "(let r (rows)) (let k \"x\") ((Path k) r)",
                 "(let r (rows)) ((Path ^default 7 \"x\") r)",
                 "(let s (pairs)) s/0", "(let s (pairs)) (let k 0) s/%k",
                 "(let s (pairs)) ((Path 0) s)",
                 "(let s (pairs)) ((Path ^default 7 0) s)"]:
      check_eval(rows & "[(try (do " & read & ") false catch Fault true) pulls]",
                 "[true 0]")
    check_eval(rows & "[($into ($map (rows) /x) []) ($into ($map (pairs) /0) [])]",
               "[[10 30] [10 30]]")

suite "spec — real absences still read as nil":
  test "declared, stored and diagnostic names read their values":
    check_eval(pathReadFixtures & "[p/name p/age (== p/age nil)]",
               "[\"Ada\" nil true]")
    check_eval("(type A ^props {^a Int}) (type C : A ^props {^c Int}) " &
               "(let v (C ^a 1 ^c 2)) [v/a v/c]", "[1 2]")
    check_eval("(type H ^props {^body Str}) (let h (H ^body \"b\")) h/body",
               geneString("b"))
    check_eval("(type H ^props {^body Str?}) (let h (H)) h/body", "nil")
    check_eval("(type F : Error ^props {^line Int?}) " &
               " " &
               "(try (fail (F ^_msg \"m\")) catch Error $err/line)", "1")
  test "a plain name reads a prop, never node anatomy":
    check_eval("(let q (quote (a ^k 1 b c))) " &
               "[q/head (q .get \"head\") q/%$head q/body q/%$body q/.body]",
               "[nil nil a nil [b c] [b c]]")
    check_eval("(let q (quote (a ^head \"stored\" ^body \"body prop\" b c))) " &
               "[q/head q/%$head q/body q/%$body]",
               "[\"stored\" a \"body prop\" [b c]]")
    check_eval_error(pathReadFixtures & "p/head", "P has no field 'head'")
  test "tests stay total":
    check_eval(pathReadFixtures & "[($has_key? p \"nmae\") p/.props/nmae " &
               "(match p when {^nmae v} v else \"no\")]",
               "[false nil \"no\"]")
    check_eval_error(pathReadFixtures & "p/.nmae", "no message 'nmae' on P")
  test "open containers and nil propagate absence":
    check_eval(pathReadFixtures & "[m/b m/b/c q/z q/9 l/5 l/-9]",
               "[nil nil nil nil nil nil]")
    check_eval("(let x nil) [x/a x/a/b x/0]", "[nil nil nil]")
    check_eval("(enum Shape (Circle Int) Dot) (let c (Shape/Circle 1)) [c/x c/0]",
               "[nil 1]")
  test "an Error value reads an undeclared name as nil":
    check_eval("(try (/ 1 0) catch Fault " &
               "[$err/.message $err/line $err/nope $err/code])",
               "[\"division by zero\" 1 nil nil]")
    check_eval("(type E : Error) " &
               "[(try (fail (E ^_msg \"m\")) catch Error [$err/code $err/cause]) " &
               " (/code (E ^_msg \"unraised\"))]",
               "[[nil nil] nil]")
    check_eval("(fn local [] (type L : Error) " &
               "  (/code (L ^_msg \"m\"))) (local)", "nil")
    check_eval_error("(type E2 ^props {^message Str}) (let e (E2 ^message \"m\")) e/code",
                     "E2 has no field 'code'")

suite "spec — path read review cases":
  test "a mapped Path that fails closes its source once and keeps the error":
    let gen = "(var cleaned 0) (fn ^^generator rows [] (try (yield {^x 1}) " &
      "(yield {^x 2}) (yield 5) (yield {^x 4}) ensure (set cleaned (+ cleaned 1)))) "
    check_eval(gen & "(let src (rows)) (let mapped ($map src /x)) (let got []) " &
               "[(try (do (got .push (mapped .next)) (got .push (mapped .next)) " &
               "(got .push (mapped .next)) \"no\") catch Fault \"raised\") got cleaned (src .has_next)]",
               "[\"raised\" [1 2] 1 false]")
    let raising = "(var cleaned 0) (fn ^^generator rows [] (try (yield {^x 1}) (yield 5) " &
      "ensure (set cleaned (+ cleaned 1)) (fail \"cleanup failed\"))) "
    check_eval(raising & "[(try ($into ($map (rows) /x) []) catch Fault $err/.message) cleaned]",
               "[\"Int has no fields, so 'x' cannot be read through a path; to divide write (/ a b)\" 1]")
  test "anatomy names are ordinary props on typed and plain nodes":
    check_eval("(type T ^props {^head Str? ^props Str? ^meta Str?}) (let a (T)) " &
               "(let b (T ^head \"h\" ^props \"p\" ^meta \"m\")) " &
               "[a/head a/props a/meta b/head b/props b/meta]",
               "[nil nil nil \"h\" \"p\" \"m\"]")
    check_eval("(let q (quote (a ^k 1 b c))) (let k \"head\") " &
               "[q/%k q/body/0 ($map [q] /head) ($map [q] /k)]", "[nil nil [nil] [1]]")
  test "Int and Float segments on a Map raise; on a List they index":
    check_eval("(let m {^a 1}) [(try m/-1 catch Fault \"raised\") " &
               "(try ((Path 99999999999999999999) m) catch Fault \"raised\") " &
               "(try ((Path 1.5) m) catch Fault \"raised\") ((Path 1.0) [10 20])]",
               "[\"raised\" \"raised\" \"raised\" 20]")
  test "an escaped error keeps the witness its local impl gave it":
    check_eval("(fn make [] (type L : Error) " &
               "(try (fail (L ^_msg \"m\")) catch Error $err)) (let e (make)) [e/code e/cause]",
               "[nil nil]")

suite "spec — if_present tests a value and binds it":
  test "the body runs for a present value, the else clause for nil":
    let m = "(let m {^a 1}) "
    check_eval(m & "(if_present x m/a (+ x 1))", "2")
    check_eval(m & "(if_present x m/zz (+ x 1))", "nil")
    check_eval(m & "(if_present x m/zz (+ x 1) else \"none\")", geneString("none"))
    check_eval("(let f {^a false}) (if_present x f/a x else \"none\")", "false")
    check_eval("(let z {^a 0 ^b \"\"}) [(if_present x z/a \"p\" else \"a\") " &
               "(if_present x z/b \"p\" else \"a\")]", "[\"p\" \"p\"]")
    check_eval("(var n 0) (fn next [] (set n (+ n 1)) n) [(if_present x (next) x) n]",
               "[1 1]")
  test "the binder and other declarations belong to their arm":
    let m = "(let m {^a 1}) "
    check_eval_error(m & "(if_present x m/a x) x", "undefined symbol: x")
    check_eval(m & "(let x \"outer\") [(if_present x m/a x) x]", "[1 \"outer\"]")
    check_eval_error(m & "(if_present x m/zz 1 else x)", "undefined symbol: x")
    check_eval_error(m & "(if_present x m/a (let y 5)) y", "undefined symbol: y")
    check_eval_error(m & "(if_present x m/zz 1 else (let e 7)) e", "undefined symbol: e")
    # The same holds when the body reaches names at run time.
    check_eval("(fn f [m] (if_present x m/a (let z (try (+ x 1) catch Fault 0))) " &
               "[(try z catch Fault nil) (try x catch Fault nil)]) (f {^a 1})", "[nil nil]")
    check_eval("(fn f [m] (var t 0) (let result (if_present x m/a " &
               "(match x when 1 (set t 10) else nil) (let u (+ t x)) u)) [t result]) (f {^a 1})",
               "[10 11]")
    check_eval("(fn f [m] (let g (if_present x m/a (fn [] (+ x 100)))) (g)) (f {^a 1})",
               "101")
    check_eval(m & "(if_present a m/a (if_present b m/a (+ a b)))", "2")
    check_eval(m & "(if_present x m/a (if_present x (+ x 1) x))", "2")
    check_eval(m & "(let x \"outer\") (if_present x m/zz 1 else x)", geneString("outer"))
    check_eval("(fn f [m] (if_present l m/a (let c [l]) (fn [] c))) " &
               "(let g (f {^a [1]})) ((g) .push 2) (g)", "[[1] 2]")
    check_eval("(fn f [m] (var x 5) [(if_present x m/a (set x 99) x) x]) (f {^a 1})",
               "[99 5]")
    # A body that reaches names at run time sees the binding by name, and
    # it still does not escape.
    check_eval("(fn f [m] (let x \"outer\") " &
               "[(if_present x m/a (try (+ x 1) catch Fault 0)) x]) (f {^a 1})",
               "[2 \"outer\"]")
    check_eval("(fn f [m] (if_present x m/a (eval (quote x) ^in (env)))) (f {^a 1})",
               "1")
  test "each execution binds afresh, so closures keep their own value":
    check_eval("(var fs []) (var i 0) " &
               "(while (< i 3) (if_present v i (fs .push (fn [] v))) (set i (+ i 1))) " &
               "($map fs (fn [g] (g)))", "[0 1 2]")
    check_eval("(let m {^a 1}) (let g (if_present v m/a (fn [] v))) (g)", "1")
  test "loop, return, yield and tail position act as in if":
    check_eval("(var out []) (for i in [1 2 3] " &
               "(if_present v (if (== i 2) nil else i) (out .push v) else (continue))) out",
               "[1 3]")
    check_eval("(fn f [m] (if_present v m/a (return v)) \"none\") [(f {^a 1}) (f {})]",
               "[1 \"none\"]")
    check_eval("(fn ^^generator g [m] (if_present x m/a (yield x) (yield (+ x 1)))) " &
               "($into (g {^a 1}) [])", "[1 2]")
    check_eval("(fn count_down [n acc] (if_present k (if (> n 0) n else nil) " &
               "(count_down (- k 1) (+ acc 1)) else acc)) (count_down 100000 0)",
               "100000")
    check_eval("(fn count_down [n acc] (if_present k (if (> n 0) n else nil) " &
               "(match k when 0 acc else (count_down (- k 1) (+ acc 1))) else acc)) " &
               "(count_down 100000 0)", "100000")
    check_eval("(scope (if_present v 3 (await (spawn (+ v 1)))))", "4")
    check_eval("(fn f [m] (let x (?? m/a (return \"none\"))) (+ x 1)) " &
               "[(f {^a 1}) (f {})]", "[2 \"none\"]")
  test "malformed if_present forms are compile errors":
    for source in ["(if_present x m/a)", "(if_present x)", "(if_present)"]:
      check_compile_error(source, "requires a name, an expression and a body")
    for source in ["(if_present 5 m/a 1)", "(if_present x? m/a 1)"]:
      check_compile_error(source, "binding must be a plain local name")
    check_compile_error("(if_present x m/a a else 1 else 2)",
                        "else must appear once and last")
    check_compile_error("(if_present x m/a a elif b c)", "not elif")
    check_compile_error("(if_present x m/a a else)", "else requires a body")
    check_compile_error("(let if_present 1) (if_present x m/a x)",
                        "a binding named if_present is in scope")

suite "spec — field optionality is the type, parameter optionality is a default":
  test "a nil-admitting field type is omissible and nilable":
    check_eval("(type T ^props {^a Str?}) " &
               "(var t (T)) [(if t/a 1 else 0) t/a]", "[0 nil]")
    check_eval("(type T ^props {^a Str?}) (T ^a nil)",
               "((type T) ^a nil)")
    check_eval("(type T ^props {^a (? Str)}) (T)", "((type T))")
    check_eval("(type T ^props {^a (| Str Nil)}) (T)", "((type T))")
  test "present nil and absent stay distinguishable by pattern":
    check_eval("(type T ^props {^a Str?}) " &
               "(fn has_a [t] (match t when (T ^a x) true else false)) " &
               "[(has_a (T ^a nil)) (has_a (T))]",
               "[true false]")
  test "Any stays a required field — gradual slack is not optionality":
    check_eval("(type T ^props {^a Any}) " &
               "(try (T) catch Fault $err/.message)",
               geneString("missing required field 'a' for T"))
  test "a nil-admitting positional parameter is required without a default":
    check_eval_error("(fn f [x : Int?] x) (f)",
                     "expects 1..1 argument(s), got 0")
    check_eval("(fn f [x : Int?] x) [(f nil) (f 1)]", "[nil 1]")
    check_eval_error("(fn f [x : Present?] x) (f)",
                     "expects 1..1 argument(s), got 0")
    check_eval_error("(fn f [x : Any] x) (f)",
                     "expects 1..1 argument(s), got 0")
    check_eval_error("(alias Maybe Int?) (fn f [x : Maybe] x) (f)",
                     "expects 1..1 argument(s), got 0")
    check_eval_error("(fn f [x : (| Int Nil)] x) (f)",
                     "expects 1..1 argument(s), got 0")
    check_eval("(fn f [a : Int?, b : Int] [a b]) (f nil 2)", "[nil 2]")
  test "= default makes a parameter omissible":
    check_eval("(fn f [x : Int? = nil] x) [(f) (f nil) (f 1)]", "[nil nil 1]")
    check_eval("(fn f [x : Int? = 18] x) [(f) (f nil) (f 25)]", "[18 nil 25]")
    check_eval("(fn f [x : Int? = nil, y : Str = \"d\"] (if x \"x\" else y)) (f)",
               geneString("d"))
    expect GeneError:
      discard compileSource("(fn f [a = 1, b : Int] 1)")
  test "a nil-admitting named parameter is required without a default":
    check_eval_error("(fn f [^w : Int?] w) (f)", "missing named argument: w")
    check_eval("(fn f [^w : Int?] w) (f ^w 3)", "3")
    check_eval("(fn f [^w : Int? = nil] [(if w 1 else 0) w]) [(f) (f ^w 3)]",
               "[[0 nil] [1 3]]")
  test "messages, ctors and protocol requirements follow the default rule":
    check_eval_error("(type T ^props {^a Int} (message m [x : Int?] x)) " &
                     "((T ^a 1) .m)", "expects 2..2 argument(s), got 1")
    check_eval_error("(type T ^props {^a Int} " &
                     "(ctor [a : Int?] (set self/a (?? a 1)))) (new T)",
                     "expects 2..2 argument(s), got 1")
    check_eval_error("(protocol Q (message q [x : Int?] : Any)) (type T) " &
                     "(impl Q for T (message q [x : Int?] x)) ((T) .Q:q)",
                     "expects 2..2 argument(s), got 1")
  test "record body fields and checked views keep their shapes":
    check_eval("(type P ^props {^a Int?}) (P)", "((type P))")
    check_eval_error("(type B ^body [Int? Int]) (B 1)",
                     "expects 2 body item(s)")
  test "a checked view forwards an omitted named argument to its target":
    # The view's ^named schema admits omission; the target's own parameter
    # rule then decides, so a required target reports the missing argument
    # and a defaulted target runs its default.
    check_eval_error("(fn f [x : Int, ^k : Int?] [x k]) " &
                     "(let v : (Callable [Int] Any ^named {^k Int?}) f) (v 1)",
                     "missing named argument: k")
    check_eval("(fn f [x : Int, ^k : Int? = 5] [x k]) " &
               "(let v : (Callable [Int] Any ^named {^k Int?}) f) " &
               "[(v 1) (v 1 ^k nil)]", "[[1 5] [1 nil]]")
  test "reflection reports a nil-admitting parameter without a default as required":
    check_eval("(fn f [x : Int?] x) (let s ($runtime/signature f)) " &
               "(let p (/0 s/positional)) " &
               "[p/required p/has_default s/minimum_positional]",
               "[true false 1]")
    check_eval("(fn f [x : Int? = nil] x) (let s ($runtime/signature f)) " &
               "(let p (/0 s/positional)) " &
               "[p/required p/has_default s/minimum_positional]",
               "[false true 0]")
  test "?-suffixed declaration names are loud errors with hints":
    for source in ["(type T ^props {^a? Str})",
                   "(fn f [^w? : Int] nil)",
                   "(fn f [x?] nil)",
                   "(macro m [^a?:x] `x)"]:
      try:
        discard run(compileSource(source), newGlobalScope())
        check false
      except GeneError as e:
        check "optionality moved to the type" in e.msg

suite "spec — streams from design":
  test "streams expose pull operations":
    check_eval("(var s ($to_stream [1 2])) " &
               "[(s .has_next) " &
               " (s .peek) " &
               " (s .next) " &
               " (s .next) " &
               " (s .has_next)]",
               "[true 1 1 2 false]")

  test "next on an exhausted stream raises EndOfStream":
    check_eval("(try (var s ($to_stream [])) (s .next) " &
               "catch EndOfStream $err/.message)",
               "\"end of stream\"")

  test "has_next surfaces producer errors without EndOfStream":
    check_eval("(try " &
               "  (var s ($map ($to_stream [1]) (fn [x] (/ 1 0)))) " &
               "  (s .has_next) " &
               "catch Fault $err/.message)",
               "\"division by zero\"")

  test "stream helpers map, filter, take, and materialize":
    check_eval("(var s ($take " &
               "  ($filter " &
               "    ($map ($to_stream [1 2 3]) (fn [x] (+ x 1))) " &
               "    (fn [x] (> x 2))) " &
               "  2)) " &
               "[(s .next) " &
               " (s .next) " &
               " (s .has_next) " &
               " (do (var pairs ($to_pairs_stream {^a 1})) " &
               "     (pairs .next)) " &
               " ($into ($to_pairs_stream {^a 1}) {})]",
               "[3 4 false [\"a\" 1] {^a 1}]")
    check_eval("(var pairs ($to_pairs_stream {^a 1})) " &
               "(var pair (pairs .next)) " &
               "(fn key [x : Str] x) (key pair/0)",
               "\"a\"")

  test "closing downstream stream helpers closes upstream":
    check_eval("(var source ($to_stream [1 2])) " &
               "(var s ($map source (fn [x] x))) " &
               "(s .close) " &
               "(source .has_next)",
               "false")
    check_eval("(var hits ($cell 0)) " &
               "(var source ($map ($to_stream [1 2]) " &
               "  (fn [x] (hits .update (fn [n] (+ n 1))) x))) " &
               "(var s ($take source 1)) " &
               "[(s .next) " &
               " (s .has_next) " &
               " hits/.get " &
               " (source .has_next)]",
               "[1 false 1 true]")

  test "lazy streams own inline callables beyond the defining frame":
    # Regression: the stream must hold its callable strongly. An inline
    # lambda whose only other reference was the operand stack used to leave
    # the stream with a dangling weak captured-scope edge (use-after-free).
    check_eval("(fn make-pred [] (fn [x] (> x 1))) " &
               "(fn make-stream [] ($filter ($to_stream [1 2 3]) (make-pred))) " &
               "($into (make-stream) [])",
               "[2 3]")
    check_eval("(fn make-stream [] ($map ($to_stream [1 2]) (fn [x] (+ x 10)))) " &
               "($into (make-stream) [])",
               "[11 12]")

  test "stream helpers are lazy":
    check_eval("(var hits ($cell 0)) " &
               "(var s ($map ($to_stream [1 2]) " &
               "            (fn [x] (hits .update (fn [n] (+ n 1))) x))) " &
               "[hits/.get " &
               " (s .next) " &
               " hits/.get]",
               "[0 1 1]")

  test "yield functions return lazy streams":
    check_eval("(var hits ($cell 0)) " &
               "(fn ^^generator gen [] : (Stream Int Never) " &
               "  (hits .set 1) " &
               "  (yield 10) " &
               "  (hits .set 2) " &
               "  (yield 20)) " &
               "(var s (gen)) " &
               "[hits/.get " &
               " (s .next) " &
               " hits/.get " &
               " (s .next) " &
               " hits/.get " &
               " (s .has_next)]",
               "[0 10 1 20 2 false]")

  test "yield nil emits nil and resumes while loops":
    check_eval("(fn ^^generator nums [] : (Stream Int? Never) " &
               "  (var i 0) " &
               "  (while (< i 3) " &
               "    (yield (if (== i 1) nil else i)) " &
               "    (set i (+ i 1)))) " &
               "(var s (nums)) " &
               "[(s .next) " &
               " (s .next) " &
               " (s .has_next)]",
               "[0 nil true]")

  test "yield resumes for loops lazily":
    check_eval("(var hits ($cell 0)) " &
               "(var source ($map ($to_stream [1 2 3]) " &
               "  (fn [x] (hits .update (fn [n] (+ n 1))) x))) " &
               "(fn ^^generator copy [s] : (Stream Int Never) " &
               "  (for x in s (yield x))) " &
               "(var out (copy source)) " &
               "[hits/.get " &
               " (out .next) " &
               " hits/.get " &
               " (out .next) " &
               " hits/.get]",
               "[0 1 1 2 2]")
    check_eval("(var hits ($cell 0)) " &
               "(var source ($map ($to_stream [1 2 3]) " &
               "  (fn [x] (hits .update (fn [n] (+ n 1))) x))) " &
               "(fn ^^generator take-one [s] : (Stream Int Never) " &
               "  (for x in s " &
               "    (if (== x 2) (break)) " &
               "    (yield x))) " &
               "(var out (take-one source)) " &
               "[(out .next) " &
               " (out .has_next) " &
               " hits/.get " &
               " (source .has_next)]",
               "[1 false 2 false]")

  test "typed stream boundaries check items when pulled":
    check_eval("(try (fn first [s : (Stream Int Never)] (s .next)) " &
               "     (first ($to_stream [\"bad\"])) " &
               "catch TypeFault $err/where)",
               "\"Stream/next item\"")
    check_eval("(try (fn ^^generator bad [] : (Stream Int Never) (yield \"bad\")) " &
               "     (var s (bad)) " &
               "     (s .next) " &
               "catch TypeFault $err/where)",
               "\"Stream/next item\"")

  test "yield is only valid inside functions":
    expect GeneError:
      discard compileSource("(yield 1)")

  test "yield nil emits nil and does not leave the generator":
    check_eval("(fn ^^generator skip [] : (Stream Int? Never) " &
               "  (yield 1) " &
               "  (yield nil) " &
               "  (yield 2)) " &
               "(var s (skip)) " &
               "[(s .next) " &
               " (s .next) " &
               " (s .has_next)]",
               "[1 nil true]")

  test "natural fall-through closes the generator with no item remaining":
    check_eval("(fn ^^generator two [] : (Stream Int Never) " &
               "  (yield 1) " &
               "  (yield 2)) " &
               "(var s (two)) " &
               "[(s .next) " &
               " (s .next) " &
               " (s .has_next)]",
               "[1 2 false]")

  test "Stream/close after natural take exhaustion stays local":
    check_eval("(var upstream ($to_stream [1 2 3 4 5])) " &
               "(var taken ($take upstream 2)) " &
               "[(taken .next) " &
               " (taken .next) " &
               " (taken .has_next) " &
               " (upstream .has_next) " &
               " (do (taken .close) " &
               "     (upstream .next))]",
               "[1 2 false true 3]")
    check_eval("(var closes ($cell 0)) " &
               "(fn ^^generator source [] : (Stream Int Never) " &
               "  (try (yield 1) (yield 2) " &
               "   ensure (closes .update (fn [n] (+ n 1))))) " &
               "(var upstream (source)) " &
               "(for x in ($take upstream 2) (break)) " &
               "[(closes .get) (upstream .has_next)]",
               "[1 false]")

  test "generator return is terminal and close unwinds ensure blocks":
    check_eval("(fn choose [yes] " &
               "  (if yes (return 7)) " &
               "  9) " &
               "[(choose true) (choose false)]",
               "[7 9]")
    check_eval("(var log ($cell [])) " &
               "(fn note [x] (log .update (fn [xs] [xs... x]))) " &
               "(fn ^^generator gen [] : (Stream Int Never) " &
               "  (try " &
               "    (try (yield 1) (return) " &
               "     ensure (note `inner)) " &
               "   ensure (note `outer))) " &
               "(var completed (gen)) " &
               "(completed .next) " &
               "(var done (completed .has_next)) " &
               "(var closed (gen)) " &
               "(closed .next) " &
               "(closed .close) " &
               "[done log/.get]",
               "[false [inner outer inner outer]]")
    expect GeneError:
      discard compileSource("(fn ^^generator bad [] : (Stream Int Never) " &
                            "  (yield 1) (return 2))")
    expect GeneError:
      discard compileSource("(return 1)")

  test "producer errors are terminal and close upstream":
    check_eval("(type Boom : Error) " &
               " " &
               "(var calls ($cell 0)) " &
               "(var closes ($cell 0)) " &
               "(fn ^^generator source [] : (Stream Int Never) " &
               "  (try (yield 1) " &
               "   ensure (closes .update (fn [n] (+ n 1))))) " &
               "(var s ($map (source) " &
               "  (fn [x] (calls .update (fn [n] (+ n 1))) " &
               "          (fail (Boom ^_msg \"boom\"))))) " &
               "(var first (try (s .next) " &
               "  catch Boom $err/.message)) " &
               "[first (s .has_next) " &
               " (try (s .next) " &
               "  catch EndOfStream $err/.message) " &
               " (calls .get) (closes .get)]",
               "[\"boom\" false \"end of stream\" 1 1]")
    check_eval("(type GenBoom : Error) " &
               " " &
               "(var runs ($cell 0)) " &
               "(fn ^^generator bad ^errors [GenBoom] [] : (Stream Int GenBoom) " &
               "  (yield 1) " &
               "  (runs .update (fn [n] (+ n 1))) " &
               "  (fail (GenBoom ^_msg \"generator failed\"))) " &
               "(var s (bad)) " &
               "(var first (s .next)) " &
               "(var message (try (s .has_next) " &
               "  catch GenBoom $err/.message)) " &
               "[first message (s .has_next) " &
               " (try (s .peek) " &
               "  catch EndOfStream $err/.message) " &
               " (runs .get)]",
               "[1 \"generator failed\" false \"end of stream\" 1]")

  test "has_next on an empty stream returns false without raising":
    check_eval("(var s ($to_stream [])) (s .has_next)", "false")

  test "Stream/close is idempotent":
    check_eval("(var s ($to_stream [1])) " &
               "  (do " &
               "    (s .close) " &
               "    (s .close))",
               "nil")

  test "Stream/try_next returns exhausted when empty":
    check_eval("(var s ($to_stream [])) " &
               "(match (s .try_next) ^!exhaustive " &
               "  when TryNext/exhausted true " &
               "  when (TryNext/value _) false " &
               "  when (TryNext/error _) false)",
               "true")

  test "Stream/try_next returns value for each item then exhausted":
    check_eval("(var s ($to_stream [1 2])) " &
               "[(match (s .try_next) ^!exhaustive " &
               "    when (TryNext/value v) v " &
               "    when TryNext/exhausted 0) " &
               " (match (s .try_next) ^!exhaustive " &
               "    when (TryNext/value v) v " &
               "    when TryNext/exhausted 0) " &
               " (match (s .try_next) ^!exhaustive " &
               "    when (TryNext/value v) v " &
               "    when TryNext/exhausted 0)]",
               "[1 2 0]")

  test "Stream/try_next preserves nil as a distinct value":
    check_eval("(var s ($to_stream [nil 9])) " &
               "[(match (s .try_next) ^!exhaustive " &
               "    when (TryNext/value v) v " &
               "    when TryNext/exhausted `empty) " &
               " (match (s .try_next) ^!exhaustive " &
               "    when (TryNext/value v) v " &
               "    when TryNext/exhausted `empty)]",
               "[nil 9]")

  test "Stream/try_next returns error for producer errors":
    check_eval("(var s ($map ($to_stream [1]) (fn [x] (/ x 0)))) " &
               "(match (s .try_next) ^!exhaustive " &
               "  when (TryNext/error e) true " &
               "  when (TryNext/value _) false " &
               "  when TryNext/exhausted false)",
               "true")

  test "Stream/try_next returns exhausted after a producer error":
    check_eval("(var s ($map ($to_stream [1]) (fn [x] (/ x 0)))) " &
               "[(match (s .try_next) ^!exhaustive " &
               "    when (TryNext/error _) true " &
               "    when (TryNext/value _) false " &
               "    when TryNext/exhausted false) " &
               " (match (s .try_next) ^!exhaustive " &
               "    when TryNext/exhausted true " &
               "    when (TryNext/value _) false " &
               "    when (TryNext/error _) false)]",
               "[true true]")

  test "TryNext can be used as an annotation type":
    check_eval("(fn next_or [s : Stream] : (TryNext Int Error) " &
               "  (s .try_next)) " &
               "(match (next_or ($to_stream [42])) ^!exhaustive " &
               "  when (TryNext/value v) v " &
               "  when TryNext/exhausted 0)",
               "42")

  test "selectors read stream items through an explicit $map stage":
    check_eval("(var users [{^name \"Ada\"} {^age 37} {^name \"Bob\"}]) " &
               "(var names ((Path $to_stream ($map /name)) users)) " &
               "[(names .next) " &
               " (names .next) " &
               " (names .has_next)]",
               "[\"Ada\" nil true]")

  test "selector strict and default options make missing lookup explicit":
    check_eval("(var fallback \"unknown\") " &
               "[((Path ^default fallback \"name\") {^age 37}) " &
               " ((Path ^default fallback \"name\") {^name nil})]",
               "[\"unknown\" nil]")
    # `^strict` was retired: a `!` guard says the same where it is written.
    check_eval("(try ((Path ^^strict \"name\") {^age 37}) " &
               "catch Fault $err/.message)",
               "\"Path ^strict was retired; end the path with ! to require a value\"")
    check_eval("(try ((Path \"name\" `!) {^age 37}) " &
               "catch PathMissing $err/found)",
               "\"missing\"")
    check_eval("(try ((Path \"name\" `!) {^name nil}) " &
               "catch PathMissing $err/found)",
               "\"nil\"")

  test "list path sends expose behavior while selectors stay generic":
    check_eval("(var xs [10 20 30]) " &
               "[xs/.size xs/.empty? xs/.first xs/.last]",
               "[3 false 10 30]")
    check_eval_error("(var xs [10 20 30]) xs/size", "List has no fields")
    check_eval("(var xs []) [xs/.empty? xs/.first xs/.last]",
               "[true nil nil]")
    check_eval("(fn size [xs] xs/.size) (size [1 2 3])", "3")

  test "complex selector stages adapt stream helpers":
    check_eval("(var users [{^name \"Ada\" ^^adult} " &
               "            {^name \"Tim\" ^!adult} " &
               "            {^name \"Bob\" ^^adult}]) " &
               "(var names ((Path $to_stream ($filter /adult) ($map /name)) users)) " &
               "[(names .next) " &
               " (names .next) " &
               " (names .has_next)]",
               "[\"Ada\" \"Bob\" false]")
    check_eval("(var users [{^name \"Ada\"} {^name \"Bob\"} {^name \"Cy\"}]) " &
               "((Path $to_stream ($map /name) ($take 2) ($into [])) users)",
               "[\"Ada\" \"Bob\"]")

  test "selector key wrappers force dynamic key lookup":
    check_eval("(var field \"name\") " &
               "(var get-name (Path ($key field))) " &
               "(get-name {^name \"Ada\"})",
               "\"Ada\"")
    check_eval("(var plus +) " &
               "[((Path plus) 4) ((Path ($key plus)) 4)]",
               "[4 nil]")

  test "declarations is an ordinary stream selector stage":
    check_eval("(ns m (var b 2) (var a 1)) " &
               "(var names ((Path $declarations ($map /name)) m)) " &
               "[(names .next) " &
               " (names .next) " &
               " (names .has_next)]",
               "[\"a\" \"b\" false]")

  test "declaration records expose source @meta through %$meta":
    check_eval("(ns m (fn home [] @doc \"hi\" 1) (var x 2)) " &
               "(var d (($filter m/%$declarations (fn [d] (== d/name \"home\"))) " &
               "        .next)) " &
               "(var v (($filter m/%$declarations (fn [d] (== d/name \"x\"))) " &
               "        .next)) " &
               "[d/%$meta/doc d/kind ($absent? v/%$meta/doc)]",
               "[\"hi\" \"Fn\" true]")

  test "this_mod exposes the current module declaration stream":
    let scope = newGlobalScope()
    discard bindThisModule(scope, "spec")
    check run(compileSource("(var x 9) " &
                            "(var ds ($filter (this_mod .declarations) " &
                            "  (fn [d] (== d/name \"x\")))) " &
                            "(var decl (ds .next)) " &
                            "[(/value decl) (this_mod .path)]"),
              scope).print() == "[9 nil]"

suite "spec — generic collection operations from design (§6.2)":
  test "reverse and drop return fresh shallow Lists with the same mutability":
    check_eval("[($reverse [1 2 3]) (#[1 2 3] .reverse) ($reverse []) " &
               " ([1 2 3] .drop 0) ([1 2 3] .drop 2) " &
               " ([1 2 3] .drop 3) ([1 2 3] .drop 9) (#[1 2] .drop 1)]",
               "[[3 2 1] #[3 2 1] [] [1 2 3] [3] [] [] #[2]]")
    check_eval("(let child [1]) (let xs [child]) (let reversed ($reverse xs)) " &
               "(let dropped ($drop xs 0)) " &
               "[(same? xs reversed) (same? xs dropped) " &
               " (same? child reversed/0) (same? child dropped/0)]",
               "[false false true true]")
    check_eval_error("($drop [1] -1)", "drop count must be non-negative")
    check_eval_error("($drop -1)", "drop count must be non-negative")
    check_eval_error("($drop [1] 1.0)", "Int")
    check_eval("($drop [1 2] 1000000000000000000000000)", "[]")
    check_eval_error("($reverse ($to_stream [1]))", "collect the stream with $into")
    check_shared_native("List", "reverse", "$reverse")
    check_shared_native("List", "drop", "$drop")
    check_shared_native("Stream", "drop", "$drop")

  test "reverse and drop forward to type-direct messages":
    check_eval("(type Box ^props {} " &
               " (message reverse [] : Int 7) (message drop [n] : Int (+ n 7))) " &
               "[($reverse (Box)) ($drop (Box) 2) ((Box) .drop 2)]", "[7 9 9]")

  test "drop stages are lazy and close their owned upstream exactly once":
    check_eval("([1 2 3 4] -> $drop 2 -> $into [])", "[3 4]")
    check_eval("($into ($drop ($to_stream [1 2]) 9) [])", "[]")
    check_eval("(($to_stream [1 2]) -> $drop 1000000000000000000000000 -> $into [])", "[]")
    check_eval("""
      (var pulls 0) (var closed 0)
      (fn ^^generator source []
        (try
          (for n in [1 2 3 4] (set pulls (+ pulls 1)) (yield n))
          ensure (set closed (+ closed 1))))
      (let upstream (source))
      (let cursor ($drop upstream 2))
      (let before pulls)
      (let peeked (cursor .peek))
      (let again (cursor .peek))
      (cursor .close) (cursor .close)
      [before peeked again pulls closed (upstream .has_next)]
    """, "[0 3 3 3 1 false]")
    check_eval("""
      (var closed 0)
      (fn ^^generator source []
        (try (yield 1) (yield 2) ensure (set closed (+ closed 1))))
      (let upstream (source))
      (upstream .next)
      (let cursor ($drop upstream 0))
      (cursor .close) (cursor .close)
      [closed (upstream .has_next)]
    """, "[1 false]")
    check_eval("""
      (var entered 0) (var closed 0)
      (fn ^^generator source []
        (set entered 1)
        (try (yield 1) ensure (set closed (+ closed 1))))
      (let upstream (source))
      (let cursor ($drop upstream 2))
      (cursor .close)
      [entered closed (upstream .has_next)]
    """, "[0 0 false]")
    check_eval("""
      (var closed 0)
      (fn ^^generator source []
        (try (yield 1) (// 1 0) ensure (set closed (+ closed 1))))
      (let cursor ($drop (source) 2))
      (let failed (try (cursor .next) false catch Fault true))
      (cursor .close)
      [failed closed (cursor .has_next)]
    """, "[true 1 false]")

  test "has_key distinguishes missing keys from stored nil":
    check_eval("(let m {^a nil}) " &
               "[($has_key? m \"a\") (m .has_key? \"a\") (m .has_key? \"b\") " &
               " ($has_key? {{\"a\" : nil}} \"a\") " &
               " ($has_key? {{#[1 2] : nil}} #[1 2]) " &
               " ($has_key? {{#[1 2] : nil}} #[2 1])]",
               "[true true false true true false]")
    check_eval_error("($has_key? {^a 1} (quote a))", "expects a Str key")
    check_eval("(try ($has_key? [] \"a\") catch TypeFault $err/expected)", "\"Map or Node\"")
    check_eval_error("($contains? {} \"a\")", "use has_key? for Map keys")
    check_eval_error("($has_key? {{#[1] : 2}} [1])", "HashStable")
    check_shared_native("Map", "has_key?", "$has_key?")

  test "the three spellings are one dispatch":
    check_eval("($map [1 2 3] (fn [x] (* x 10)))", "[10 20 30]")
    check_eval("([1 2 3] .map (fn [x] (* x 10)))", "[10 20 30]")
    check_eval("(var m Self:map) (m [1 2 3] (fn [x] (* x 10)))", "[10 20 30]")

  test "eager kinds answer in their own kind":
    check_eval("([1 2 3] .map (fn [x] (* x x)))", "[1 4 9]")
    check_eval("((Set 1 2 3) .map (fn [x] (* x x)))", "(Set 1 4 9)")
    check_eval("({^a 1 ^b 2} .map_map (fn [v] (* v 10)))", "{^a 10 ^b 20}")

  test "filter keeps truthy items in the receiver's kind":
    check_eval("([1 2 3 4] .filter (fn [x] (> x 2)))", "[3 4]")
    check_eval("((Set 1 2 3 4) .filter (fn [x] (> x 2)))", "(Set 3 4)")
    check_eval("({^a 1 ^b 2 ^c 3} .map_filter (fn [v] (> v 1)))", "{^b 2 ^c 3}")

  test "a Map callback sees the value, not the pair":
    check_eval("(var pairs (($to_pairs_stream {^a 1 ^b 2}) .into [])) pairs",
               "[[\"a\" 1] [\"b\" 2]]")

  test "take slices a List and bounds a Stream":
    check_eval("([1 2 3 4] .take 2)", "[1 2]")
    check_eval("([1 2] .take 5)", "[1 2]")
    check_eval("([1 2 3] .take 0)", "[]")
    check_eval("(try ([1 2] .take -1) catch Fault $err/.message)",
               "\"take count must be non-negative\"")

  test "into collects an iterable receiver into the target":
    check_eval("([1 2 3] .into [0])", "[0 1 2 3]")
    check_eval("((Set 1 2) .into [])", "[1 2]")
    check_eval("(($range 0 3) .into [])", "[0 1 2]")
    check_eval("([[\"a\" 1] [\"b\" 2]] .into {})", "{^a 1 ^b 2}")

  test "each runs the callback on every item and yields nil":
    check_eval("(var hits ($cell 0)) " &
               "([1 2 3] .each (fn [x] (hits .update (fn [n] (+ n 1))))) " &
               "hits/.get",
               "3")
    check_eval("(var hits ($cell 0)) " &
               "({^a 1 ^b 2} .map_each (fn [v] (hits .set v))) " &
               "hits/.get",
               "2")
    check_eval("([1 2] .each (fn [x] x))", "nil")

  test "map keeps one result per input, including nil":
    check_eval("([1 2] .map (fn [x] (if (== x 1) x else nil)))", "[1 nil]")
    check_eval("({^a 1 ^b 2} .map_map (fn [v] (if (== v 1) v else nil)))", "{^a 1 ^b nil}")

  test "a receiver with no method raises the send's MessageFault":
    check_eval("(try (42 .map (fn [x] x)) catch MessageFault $err/receiver_type)",
               "\"Int\"")
    check_eval("(try ($map 42 (fn [x] x)) catch MessageFault $err/receiver_type)",
               "\"Int\"")
    check_eval("(try (($cell 1) .map (fn [x] x)) catch MessageFault $err/receiver_type)",
               "\"Cell\"")

  test "a user type joins the generic by declaring the message":
    check_eval("(type Box ^props {^v Int} " &
               "  (message map [f] : Int (f self/v))) " &
               "(var b (Box ^v 2)) " &
               "[(b .map (fn [x] (* x 10))) ($map b (fn [x] (* x 10)))]",
               "[20 20]")
    check_eval("(type Plain ^props {^v Int}) " &
               "(try ($map (Plain ^v 1) (fn [x] x)) " &
               "  catch MessageFault $err/receiver_type)",
               "\"Plain\"")

  test "a pipeline runs eagerly on a raw List without to_stream":
    check_eval("([1 2 3 4 5] .filter (fn [x] (> x 1)); " &
               ".map (fn [x] (* x 10)); .take 2)",
               "[20 30]")

  test "stream methods keep the lazy contract":
    check_eval("(var s (($to_stream [1 2 3 4]) .filter (fn [x] (> x 1)))) " &
               "(var t (s .map (fn [x] (* x 10)))) " &
               "(t .into [])",
               "[20 30 40]")

  test "immutability class is preserved through eager map":
    check_eval("(try ((#[1 2 3] .map (fn [x] x)) .push 4) catch Fault \"frozen\")",
               "\"frozen\"")
    check_eval("((#[1 2] .map (fn [x] (* x 10))) .into [])", "[10 20]")

suite "spec — structured tasks from design":
  test "scope owns spawned tasks and await returns the result":
    check_eval("(scope " &
               "  (var a (spawn (+ 1 2))) " &
               "  (var b (spawn (+ 3 4))) " &
               "  (+ (await a) (await b)))",
               "10")

  test "spawn queues child work and CPU tasks yield at safepoints":
    check_eval("(scope (var out ($cell 0)) " &
               "  (var slow (spawn (do " &
               "    (var i 0) " &
               "    (while (< i 5000) (set i (+ i 1))) " &
               "    (out .set 1)))) " &
               "  (var fast (spawn (out .set 2))) " &
               "  (await fast) " &
               "  [(out .get) (await slow) (out .get)])",
               "[2 1 1]")

  test "worker-candidate spawns snapshot Send captures":
    check_eval("(scope (var x 1) " &
               "  (var t (spawn x)) " &
               "  (set x 2) " &
               "  (await t))",
               "1")
    check_eval("(scope (var x 1) " &
               "  (fn read [n] (+ x n)) " &
               "  (var t (spawn (read 2))) " &
               "  (set x 10) " &
               "  (await t))",
               "3")
    check_eval("(scope (var c ($cell 0)) " &
               "  (var t (spawn (c .get))) " &
               "  (c .set 2) " &
               "  (await t))",
               "2")
    check_eval("(scope (var x 41) " &
               "  (var t (spawn (fn [] (+ x 1)))) " &
               "  ((await t)))",
               "42")

  test "timer waits suspend only the current task":
    check_eval("(scope (var out ($cell 0)) " &
               "  (var slow (spawn (do ($sleep 5) (out .set 1)))) " &
               "  (var fast (spawn (out .set 2))) " &
               "  (await fast) " &
               "  [(out .get) (await slow) (out .get)])",
               "[2 1 1]")

  test "zero-duration sleep yields a scheduler turn":
    check_eval("(var out ($cell 0)) " &
               "(spawn (out .set 1)) " &
               "[(out .get) ($sleep 0) (out .get)]",
               "[0 nil 1]")

  test "scope normal exit waits for live child tasks":
    check_eval("(var out ($cell 0)) " &
               "(scope (var ch ($channel ^capacity 1)) " &
               "  (spawn (do (ch .recv) (out .set 7))) " &
               "  (spawn (ch .send 1)) " &
               "  nil) " &
               "(out .get)",
               "7")

  test "spawn can require the owning root lane":
    check_eval("(scope (var t (spawn ^lane root (+ 20 22))) (await t))",
               "42")

  test "root-lane spawn returns its task before the child body begins":
    check_eval("(var out ($cell 0)) " &
               "(var t (spawn ^lane root (out .set 1))) " &
               "[(out .get) (await t) (out .get)]",
               "[0 1 1]")

  test "runtime require_root_lane accepts root-lane calls":
    check_eval("(fn check_lane [] ($runtime/require_root_lane) 42) " &
               "(scope (var t (spawn ^lane root (check_lane))) (await t))",
               "42")

  test "runtime require_root_lane is stable through protocol dispatch":
    check_eval("(protocol LaneCheck (message check [] : Int)) " &
               "(type Checker) " &
               "(impl LaneCheck for Checker " &
               "  (message check [] : Int " &
               "    ($runtime/require_root_lane) 42)) " &
               "((Checker) .LaneCheck:check)",
               "42")

  test "sandbox transaction handles are opaque, non-freezable, and non-Send":
    check_eval("(var tx ($runtime/sandbox_transaction)) " &
               "(var ch ($channel ^capacity 1)) " &
               "(var checks [" &
               "  (try ($freeze tx) false catch Fault true) " &
               "  (try (ch .send tx) false catch TypeFault true) " &
               "  (try ((SandboxTransaction) .commit) false catch Fault true)]) " &
               "(tx .discard) checks",
               "[true true true]")

  test "Task/join returns repeatable successful outcomes without consuming await":
    check_eval("(var t (spawn 42)) " &
               "(var first (t .join)) " &
               "(var second (t .join)) " &
               "[(match first ^!exhaustive when (TaskOutcome/ok v) v) " &
               " (match second ^!exhaustive when (TaskOutcome/ok v) v) " &
               " (await t)]",
               "[42 42 42]")

  test "Task/done? observes settlement after consuming await":
    check_eval("(let task (spawn 7)) " &
               "(let before (task .done?)) " &
               "(let value (await task)) " &
               "[before value (task .done?)]",
               "[false 7 true]")

  test "Task/join turns recoverable errors and panics into outcomes":
    check_eval("(type Boom : Error) " &
               " " &
               "(var failed (spawn (fail (Boom ^_msg \"boom\")))) " &
               "(var panicked (spawn (panic \"crash\"))) " &
               "[(match (failed .join) ^!exhaustive " &
               "   when (TaskOutcome/error e) e/.message) " &
               " (match (panicked .join) ^!exhaustive " &
               "   when (TaskOutcome/fault fault) [($head fault) fault/.message fault/value])]",
               "[\"boom\" [(type Panic) \"crash\" \"crash\"]]")

  test "Task/join repeats failed, panicked, and cancelled outcomes":
    check_eval("(type Boom : Error) " &
               " " &
               "(var failed (spawn (fail (Boom ^_msg \"boom\")))) " &
               "(var panicked (spawn (panic \"crash\"))) " &
               "(var pending (spawn ^lane root ($sleep 1000))) " &
               "(pending .cancel) " &
               "[(== (failed .join) (failed .join)) " &
               " (== (panicked .join) (panicked .join)) " &
               " (== (pending .join) (pending .join))]",
               "[true true true]")

  test "Task/join carries the whole panic; reports bound its text":
    let payload = repeat('x', 5000)
    check_eval("(import $str/[byte_size]) " &
               "(var task (spawn (panic \"" & payload & "\"))) " &
               "(match (task .join) ^!exhaustive " &
               "  when (TaskOutcome/fault fault) (let message fault/.message) " &
               "    [(byte_size message) (byte_size fault/value)])",
               "[5000 5000]")

  test "Task/join waits for cancellation cleanup and returns cancelled":
    check_eval("(var ch ($channel ^capacity 1)) " &
               "(var cleaned ($cell false)) " &
               "(var t (spawn ^lane root " &
               "  (try (ch .recv) ensure (cleaned .set true)))) " &
               "($sleep 0) " &
               "(t .cancel) " &
               "[(match (t .join) ^!exhaustive when TaskOutcome/cancelled true) " &
               " (cleaned .get)]",
               "[true true]")

  test "Task/join suspends a scheduled joiner until its task settles":
    check_eval("(scope (var ch ($channel ^capacity 1)) " &
               "  (var producer (spawn ^lane root (do (ch .recv) 21))) " &
               "  (var joiner (spawn ^lane root " &
               "    (match (producer .join) ^!exhaustive " &
               "      when (TaskOutcome/ok value) (* value 2)))) " &
               "  (ch .send 1) " &
               "  (await joiner))",
               "42")

  test "cancelling a joining task does not cancel the joined task":
    check_eval("(scope (var ch ($channel ^capacity 1)) " &
               "  (var target (spawn ^lane root (do (ch .recv) 42))) " &
               "  (var joiner (spawn ^lane root (target .join))) " &
               "  ($sleep 0) (joiner .cancel) " &
               "  (match (joiner .join) ^!exhaustive when TaskOutcome/cancelled nil) " &
               "  (ch .send 1) (await target))",
               "42")

  test "await propagates recoverable task errors":
    check_eval("(type Boom : Error) " &
               " " &
               "(scope " &
               "  (var t (spawn (fail (Boom ^_msg \"boom\")))) " &
               "  (try (await t) catch Boom $err/.message))",
               "\"boom\"")

  test "await propagates task cancellation outside catch":
    expect GeneCancel:
      discard run(compileSource("(scope (var ch ($channel ^capacity 1)) " &
                                "  (var t (spawn (ch .recv))) " &
                                "  (t .cancel) " &
                                "  (try (await t) catch Error \"caught\"))"),
                  newGlobalScope())

  test "scope normal-exit deadlock cancels owned children":
    check_eval("(var ch ($channel ^capacity 1)) " &
               "(var out ($cell 0)) " &
               "(try " &
               "  (scope " &
               "    (spawn (do (ch .recv) (out .set 1))) " &
               "    nil) " &
               "  catch Fault $err/.message) " &
               "(ch .send 1) " &
               "($sleep 1) " &
               "(out .get)",
               "0")

  test "scope error exit cancels pending child tasks":
    check_eval("(type Boom : Error) " &
               " " &
               "(var ch ($channel ^capacity 1)) " &
               "(var out ($cell 0)) " &
               "(try " &
               "  (scope " &
               "    (spawn (do (ch .recv) (out .set 1))) " &
               "    (fail (Boom ^_msg \"stop\"))) " &
               "  catch Boom nil) " &
               "(ch .send 1) " &
               "(scope nil) " &
               "(out .get)",
               "0")

  test "scope error exit waits for child cancellation cleanup":
    check_eval("(type Boom : Error) " &
               " " &
               "(var ch ($channel ^capacity 1)) " &
               "(var out ($cell 0)) " &
               "(try " &
               "  (scope " &
               "    (spawn (try (ch .recv) " &
               "                ensure (out .set 9))) " &
               "    ($sleep 1) " &
               "    (fail (Boom ^_msg \"stop\"))) " &
               "  catch Boom nil) " &
               "(out .get)",
               "9")

  test "explicit Task/cancel still runs the ensure cleanup":
    check_eval("(var ch ($channel ^capacity 1)) " &
               "(var out ($cell 0)) " &
               "(scope " &
               "  (var t (spawn (try (ch .recv) " &
               "                   ensure (out .set 7)))) " &
               "  ($sleep 1) " &
               "  (t .cancel)) " &
               "($sleep 1) " &
               "(out .get)",
               "7")

  test "catch Error does not intercept task cancellation":
    expect GeneCancel:
      discard run(compileSource("(scope (var ch ($channel ^capacity 1)) " &
                                "  (var t (spawn (ch .recv))) " &
                                "  (t .cancel) " &
                                "  (try (await t) catch Error \"caught\"))"),
                  newGlobalScope())

  test "detached tasks outlive scope ownership":
    check_eval("(var out ($cell 0)) " &
               "(scope " &
               "  (var t (spawn (do ($sleep 5) (out .set 1)))) " &
               "  (t .detach) " &
               "  nil) " &
               "[(out .get) ($sleep 10) (out .get)]",
               "[0 nil 1]")

  test "Task annotations accept task handles":
    check_eval("(scope (var t : (Task Int Never) (spawn 1)) t)", "(task)")

  test "Task annotations validate results and errors when awaited":
    check_eval("(scope " &
               "  (fn use [t : (Task Int Never)] (await t)) " &
               "  (use (spawn 5)))",
               "5")
    check_eval("(scope " &
               "  (fn use [t : (Task Int Never)] " &
               "    (try (await t) catch TypeFault $err/where)) " &
               "  (use (spawn \"bad\")))",
               "\"await task result\"")
    check_eval("(type Boom : Error) " &
               " " &
               "(type Other : Error) " &
               " " &
               "(scope " &
               "  (fn use [t : (Task Int Boom)] " &
               "    (try (await t) catch ContractViolation " &
               "      [$err/where $err/cause/.message])) " &
               "  (use (spawn (fail (Other ^_msg \"bad\")))))",
               "[\"Task error\" \"bad\"]")

suite "spec — bounded channels from design":
  test "channels send, receive, and close in FIFO order":
    check_eval("(var ch ($channel ^capacity 2)) " &
               "(ch .send 1) " &
               "(ch .send 2) " &
               "(ch .close) " &
               "[(ch .recv) " &
               " (ch .recv) " &
               " (try (ch .recv) catch ChannelClosed $err/.message)]",
               "[1 2 \"channel is closed\"]")
    check_eval("(scope (var ch ($channel ^capacity 1)) " &
               "  (var t (spawn (try (ch .recv) " &
               "                  catch ChannelClosed $err/.message))) " &
               "  (spawn (ch .close)) " &
               "  (await t))",
               "\"channel is closed\"")
    check_eval("(scope (var ch ($channel ^capacity 1)) " &
               "  (ch .send 1) " &
               "  (var t (spawn (try (ch .send 2) " &
               "                  catch ChannelClosed $err/.message))) " &
               "  (spawn (ch .close)) " &
               "  (await t))",
               "\"channel is closed\"")

  test "try_send and try_recv expose non-suspending channel checks":
    check_eval("(var ch ($channel ^capacity 1)) " &
               "[(ch .try_send 1) " &
               " (ch .try_send 2) " &
               " (ch .recv) " &
               " (match (ch .try_recv) ^!exhaustive " &
               "   when TryRecv/empty true " &
               "   when (TryRecv/value _) false)]",
               "[true false 1 true]")

  test "try_recv tags empty and preserves Nil and Nil payloads":
    check_eval("(var ch ($channel ^capacity 3)) " &
               "(var empty (ch .try_recv)) " &
               "(ch .send false) " &
               "(ch .send nil) " &
               "(ch .send 9) " &
               "[(match empty ^!exhaustive when TryRecv/empty `empty) " &
               " (match (ch .try_recv) ^!exhaustive " &
               "   when (TryRecv/value v) v) " &
               " (match (ch .try_recv) ^!exhaustive " &
               "   when (TryRecv/value v) v) " &
               " (match (ch .try_recv) ^!exhaustive " &
               "   when (TryRecv/value v) v)]",
               "[empty false nil 9]")
    check_eval("(fn poll [ch : (Channel Int)] : (TryRecv Int) " &
               "  (ch .try_recv)) " &
               "(match (poll ($channel)) ^!exhaustive when TryRecv/empty true)",
               "true")

  test "typed channel boundaries check items before enqueue":
    check_eval("(var ch : (Channel Int) ($channel)) " &
               "(try (ch .send \"bad\") catch TypeFault $err/where)",
               "\"Channel/send item\"")

  test "channel sends enforce dynamic Send values":
    check_eval("(var ch ($channel)) " &
               "(ch .send #[1 #{^a 2}]) " &
               "(ch .recv)",
               "#[1 #{^a 2}]")
    check_eval("(var ch ($channel)) " &
               "(var captured #[1 #{^a 2}]) " &
               "(var f (fn [] captured)) " &
               "(ch .send f) " &
               "(var g (ch .recv)) " &
               "(g)",
               "#[1 #{^a 2}]")
    check_eval("(var ch ($channel)) " &
               "(var f (fn [x y = x] y)) " &
               "(ch .send f) " &
               "(var g (ch .recv)) " &
               "(g 7)",
               "7")
    check_eval("(var ch ($channel)) " &
               "(try (ch .send [1]) catch TypeFault $err/expected)",
               "\"Send\"")
    check_eval("(var ch ($channel)) " &
               "(try (ch .send #[($cell 1)]) " &
               "catch TypeFault $err/where)",
               "\"Channel/send item\"")
    check_eval("(var ch ($channel)) " &
               "(var captured ($cell 1)) " &
               "(var f (fn [] (captured .get))) " &
               "(try (ch .send f) catch TypeFault $err/expected)",
               "\"Send\"")

suite "spec — actors from design":
  test "Actor is the type; actor is the function namespace":
    # Case carries meaning: operations with a receiver are messages on the
    # `Actor` type, while the ones without stay functions under `actor`
    # (design §3). `Actor` names the type of an actor reference, so it works
    # in annotation position too — `ActorRef` remains the redeclarable spelling.
    check_eval("(fn handle [ctx, state, msg] ($actor/continue (+ state msg))) " &
               "(var a ($actor/spawn ^init (fn [] 0) ^handle handle)) " &
               "(a .send 4) " &
               "[(same? gene/Actor Actor) (same? gene/actor $actor) " &
               " (/state (a .snapshot))]",
               "[true true 4]")
    # `Actor/send` is no longer a callable path; the message is sent bare.
    check_eval("(fn handle [ctx, state, msg] ($actor/continue (+ state msg))) " &
               "(var a ($actor/spawn ^init (fn [] 0) ^handle handle)) " &
               "(a .send 6) " &
               "(/state (a .snapshot))",
               "6")
    check_runtime_error("(Actor/send 1 2)", "not a callable path")
    check_eval("(fn handle [ctx, state, msg] ($actor/continue state)) " &
               "(var a ($actor/spawn ^init (fn [] 0) ^handle handle)) " &
               "[((fn [x : Actor] 1) a) ((fn [x : ActorRef] 2) a) " &
               " (try ((fn [x : Actor] 1) 5) " &
               "  catch TypeFault $err/expected)]",
               "[1 2 \"Actor\"]")
    # A program may still redeclare `ActorRef` as its own nominal type.
    check_eval("(type ActorRef ^props {^a Int}) " &
               "((fn [x : ActorRef] 3) (ActorRef ^a 1))",
               "3")

  test "namespaces receive messages":
    # Module/Namespace/Env are uppercase namespaces whose operations
    # take the receiver first, so they are sends (design §3). `Module` itself
    # needs a real module and is covered in tests/test_modules.nim.
    check_eval("(ns n (var x 1)) ((n .bindings) .get \"x\")", "1")

  test "actor send processes messages sequentially":
    check_eval("(var out ($cell 0)) " &
               "(fn handle [ctx : (ActorContext Int), state : Int, msg : Int] : (ActorStep Int) " &
               "  (var next (+ state msg)) " &
               "  (out .set next) " &
               "  ($actor/continue next)) " &
               "(var counter : (ActorRef Int) " &
               "  ($actor/spawn ^init (fn [] 0) ^handle handle)) " &
               "(counter .send 2) " &
               "(counter .send 5) " &
               "(out .get)",
               "7")

  test "actor try_send returns immediately":
    check_eval("(var gate ($channel ^capacity 1)) " &
               "(var seen ($cell 0)) " &
               "(var a ($actor/spawn ^init (fn [] 0) " &
               "  ^handle (fn [ctx state msg] " &
               "    (gate .recv) " &
               "    (seen .set msg) " &
               "    ($actor/continue msg)))) " &
               "(var before [(a .try_send 7) seen/.get]) " &
               "(gate .send 1) " &
               "($sleep 0) " &
               "before",
               "[true 0]")

  test "actor snapshots expose idle state metadata":
    check_eval("(fn handle [ctx : (ActorContext Int), state : Int, msg : Int] : (ActorStep Int) " &
               "  ($actor/continue (+ state msg))) " &
               "(var counter : (ActorRef Int) " &
               "  ($actor/spawn ^init (fn [] 0) ^handle handle)) " &
               "(counter .send 2) " &
               "(counter .send 5) " &
               "(var snap (counter .snapshot)) " &
               "[snap/state snap/mailbox snap/closed snap/processing]",
               "[7 0 false false]")

  test "actor upgrade replaces idle handlers with migration rollback":
    check_eval("(fn add [ctx : (ActorContext Int), state : Int, msg : Int] : (ActorStep Int) " &
               "  ($actor/continue (+ state msg))) " &
               "(fn mul [ctx : (ActorContext Int), state : Int, msg : Int] : (ActorStep Int) " &
               "  ($actor/continue (* state msg))) " &
               "(var counter : (ActorRef Int) " &
               "  ($actor/spawn ^init (fn [] 1) ^handle add)) " &
               "(counter .send 2) " &
               "(counter .upgrade mul ^migrate (fn [state] (+ state 1))) " &
               "(counter .send 3) " &
               "(var before (counter .snapshot)) " &
               "(var err (try (counter .upgrade 99) " &
               "  catch TypeFault $err/where)) " &
               "(counter .send 2) " &
               "(var after (counter .snapshot)) " &
               "[before/state err after/state]",
               "[12 \"actor/upgrade handler\" 24]")

  test "actor stop closes the actor":
    check_eval("(var a : (ActorRef Int) " &
               "  ($actor/spawn ^init (fn [] 0) " &
               "    ^handle (fn [ctx state msg] ($actor/stop)))) " &
               "(a .send 1) " &
               "(try (a .send 2) catch ActorClosed $err/.message)",
               "\"actor is closed\"")

  test "actor sends require typed Send messages":
    check_eval("(var a : (ActorRef Int) " &
               "  ($actor/spawn ^init (fn [] 0) " &
               "    ^handle (fn [ctx state msg] ($actor/continue state)))) " &
               "(try (a .send \"bad\") catch TypeFault $err/where)",
               "\"actor/send message\"")
    check_eval("(var a ($actor/spawn ^init (fn [] 0) " &
               "  ^handle (fn [ctx state msg] ($actor/continue state)))) " &
               "(try (a .send [1]) catch TypeFault $err/expected)",
               "\"Send\"")

  test "actor ask uses an explicit one-shot ReplyTo capability":
    check_eval("(type Get ^props {^reply (ReplyTo Int)}) " &
               "(impl Send for Get) " &
               "(fn handle [ctx : (ActorContext Get), state : Int, msg : Get] : (ActorStep Int) " &
               "  (match msg ^!exhaustive " &
               "    when (Get ^reply reply) " &
               "      (reply .send state) " &
               "      ($actor/continue state))) " &
               "(var counter : (ActorRef Get) " &
               "  ($actor/spawn ^init (fn [] 41) ^handle handle)) " &
               "(await (counter .ask (fn [reply] (Get ^reply reply))))",
               "41")

  test "a second send on a ReplyTo raises ReplyAlreadySent":
    check_eval("(type Get ^props {^reply (ReplyTo Int)}) " &
               "(impl Send for Get) " &
               "(var out ($cell nil)) " &
               "(fn handle [ctx : (ActorContext Get), state : Int, msg : Get] : (ActorStep Int) " &
               "  (var (Get ^reply reply) msg) " &
               "  (reply .send state) " &
               "  (try (reply .send state) " &
               "   catch ReplyAlreadySent (out .set $err/.message)) " &
               "  ($actor/continue state)) " &
               "(var counter : (ActorRef Get) " &
               "  ($actor/spawn ^init (fn [] 7) ^handle handle)) " &
               "(var got (await (counter .ask (fn [reply] (Get ^reply reply))))) " &
               "[got ($sleep 1) (out .get)]",
               "[7 nil \"reply has already been sent\"]")
    # ReplyAlreadySent is a Fault: a second send is a bug, so `catch ActorError`
    # does not see it and `catch Fault` does.
    check_eval("(type Get ^props {^reply (ReplyTo Int)}) " &
               "(impl Send for Get) " &
               "(var out ($cell nil)) " &
               "(fn handle [ctx : (ActorContext Get), state : Int, msg : Get] : (ActorStep Int) " &
               "  (var (Get ^reply reply) msg) " &
               "  (reply .send state) " &
               "  (try (try (reply .send state) catch ActorError (out .set \"actor\")) " &
               "   catch Fault (out .set $err/.message)) " &
               "  ($actor/continue state)) " &
               "(var counter : (ActorRef Get) " &
               "  ($actor/spawn ^init (fn [] 7) ^handle handle)) " &
               "(await (counter .ask (fn [reply] (Get ^reply reply)))) " &
               "[($sleep 1) (out .get)]",
               "[nil \"reply has already been sent\"]")
    check_eval("(type Get ^props {^reply (ReplyTo Int)}) " &
               "(impl Send for Get) " &
               "(scope " &
               "  (var counter : (ActorRef Get) " &
               "    ($actor/spawn ^init (fn [] 41) " &
               "      ^handle (fn [ctx state msg] " &
               "        (match msg ^!exhaustive " &
               "          when (Get ^reply reply) " &
               "            (reply .send state) " &
               "            ($actor/continue state))))) " &
               "  (fn (choose result err) [t : (Task result err) fallback : result] " &
               "    fallback) " &
               "  (try (choose (counter .ask (fn [reply] (Get ^reply reply))) \"bad\") " &
               "       catch TypeFault $err/expected))",
               "\"Int\"")
    check_eval("(type Get ^props {^reply (ReplyTo Int)}) " &
               "(impl Send for Get) " &
               "(var ch ($channel ^capacity 1)) " &
               "(fn handle [ctx : (ActorContext Get), state : Int, msg : Get] : (ActorStep Int) " &
               "  (var got (ch .recv)) " &
               "  (match msg ^!exhaustive " &
               "    when (Get ^reply reply) " &
               "      (reply .send (+ state got)) " &
               "      ($actor/continue state))) " &
               "(var counter : (ActorRef Get) " &
               "  ($actor/spawn ^init (fn [] 40) ^handle handle)) " &
               "(var pending (counter .ask (fn [reply] (Get ^reply reply)))) " &
               "(ch .send 2) " &
               "(await pending)",
               "42")
    check_eval("(type Get ^props {^reply (ReplyTo Int)}) " &
               "(impl Send for Get) " &
               "(var ch ($channel ^capacity 1)) " &
               "(var out ($cell 0)) " &
               "(fn handle [ctx : (ActorContext Get), state : Int, msg : Get] : (ActorStep Int) " &
               "  (var (Get ^reply reply) msg) " &
               "  (var got (ch .recv)) " &
               "  (reply .send got) " &
               "  (out .set got) " &
               "  ($actor/continue state)) " &
               "(var counter : (ActorRef Get) " &
               "  ($actor/spawn ^init (fn [] 0) ^handle handle)) " &
               "(var pending (counter .ask ^timeout_ms 5 (fn [reply] (Get ^reply reply)))) " &
               "(var err (try (await pending) catch ActorError $err/.message)) " &
               "(ch .send 7) " &
               "[err ($sleep 1) (out .get)]",
               "[\"actor/ask timed out\" nil 7]")
    check_eval("(scope " &
               "  (type Get ^props {^reply (ReplyTo Int)}) " &
               "(impl Send for Get) " &
               "(var saved ($cell nil)) " &
               "(var ch ($channel ^capacity 1)) " &
               "(fn handle [ctx state msg] " &
               "  (var (Get ^reply reply) msg) " &
               "  (var got (ch .recv)) " &
               "  (try (reply .send got) catch Fault $err/.message) " &
               "  ($actor/continue state)) " &
               "(var counter : (ActorRef Get) " &
               "  ($actor/spawn ^init (fn [] 0) ^handle handle)) " &
               "(var pending (counter .ask ^timeout_ms 5 " &
               "  (fn [reply] (saved .set reply) (Get ^reply reply)))) " &
               "(var err (try (await pending) catch ActorError $err/.message)) " &
               "(var first-late (try ((saved .get) .send 9) " &
               "                  catch Fault $err/.message)) " &
               "(var second-late (try ((saved .get) .send 10) " &
               "                   catch Fault $err/.message)) " &
               "[err first-late second-late])",
               "[\"actor/ask timed out\" nil \"reply has already been sent\"]")
    check_eval("(type Get ^props {^reply (ReplyTo Int)}) " &
               "(impl Send for Get) " &
               "(var counter : (ActorRef Get) " &
               "  ($actor/spawn ^init (fn [] 0) " &
               "    ^handle (fn [ctx state msg] " &
               "      (match msg ^!exhaustive " &
               "        when (Get ^reply reply) " &
               "          (reply .send \"bad\") " &
               "          ($actor/continue state))))) " &
               "(try (await (counter .ask (fn [reply] (Get ^reply reply)))) " &
               "catch TypeFault $err/where)",
               "\"ReplyTo/send value\"")

  test "scope shutdown cancels pending actor asks":
    expect GeneCancel:
      discard run(compileSource("(type Get ^props {^reply (ReplyTo Int)}) " &
                                "(impl Send for Get) " &
                                "(var pending nil) " &
                                "(scope " &
                                "  (var a ($actor/spawn ^init (fn [] 41) " &
                                "    ^handle (fn [ctx state msg] " &
                                "      (match msg ^!exhaustive " &
                                "        when (Get ^reply reply) " &
                                "          (reply .send state) " &
                                "          ($actor/continue state))))) " &
                                "  (set pending (a .ask " &
                                "    (fn [reply] (Get ^reply reply)))) " &
                                "  nil) " &
                                "(await pending)"),
                  newGlobalScope())
    check_eval("(scope " &
               "  (type Get ^props {^reply (ReplyTo Int)}) " &
               "(impl Send for Get) " &
               "(var saved ($cell nil)) " &
               "(var ch ($channel ^capacity 1)) " &
               "(fn handle [ctx state msg] " &
               "  (var (Get ^reply reply) msg) " &
               "  (var got (ch .recv)) " &
               "  (try (reply .send got) catch Fault $err/.message) " &
               "  ($actor/continue state)) " &
               "(var counter : (ActorRef Get) " &
               "  ($actor/spawn ^init (fn [] 0) ^handle handle)) " &
               "(var pending (counter .ask " &
               "  (fn [reply] (saved .set reply) (Get ^reply reply)))) " &
               "(pending .cancel) " &
               "(var first-late (try ((saved .get) .send 9) " &
               "                  catch Fault $err/.message)) " &
               "(var second-late (try ((saved .get) .send 10) " &
               "                   catch Fault $err/.message)) " &
               "[first-late second-late])",
               "[nil \"reply has already been sent\"]")
    expect GeneCancel:
      discard run(compileSource("(type Boom : Error) " &
                                " " &
                                "(type Get ^props {^reply (ReplyTo Int)}) " &
                                "(impl Send for Get) " &
                                "(supervisor ^strategy stop " &
                                "  (var a ($actor/spawn ^mailbox 4 ^init (fn [] 0) " &
                                "    ^handle (fn [ctx state msg] " &
                                "      (fail (Boom ^_msg \"bad\"))))) " &
                                "  (var first (a .ask (fn [reply] (Get ^reply reply)))) " &
                                "  (var second (a .ask (fn [reply] (Get ^reply reply)))) " &
                                "  ($sleep 1) " &
                                "  (await second))"),
                  newGlobalScope())

  test "scope owns spawned actors until scope exit":
    check_eval("(var a (scope " &
               "  ($actor/spawn ^init (fn [] 0) " &
               "    ^handle (fn [ctx state msg] ($actor/continue state))))) " &
               "(a .try_send 1)",
               "false")
    check_eval("(scope " &
               "  (var a (scope " &
               "    ($actor/spawn ^init (fn [] 0) " &
               "      ^handle (fn [ctx state msg] ($actor/continue state))))) " &
               "  (a .try_send 1))",
               "false")

  test "restart budget stops the actor when max_restarts is exhausted":
    check_eval("(type Boom : Error) " &
               " " &
               "(supervisor ^strategy restart ^max_restarts 1 ^within_ms 60000 " &
               "  (var a ($actor/spawn ^init (fn [] 0) " &
               "    ^handle (fn [ctx state msg] (fail (Boom ^_msg \"boom\"))))) " &
               "  (a .send 1) " &   # restart consumes the budget
               "  (var second (try (a .send 2) catch Boom $err/.message)) " &
               "  (var third (try (a .send 3) catch ActorClosed $err/.message)) " &
               "  [second third])",
               "[\"boom\" \"actor is closed\"]")

  test "restart budget window resets after within_ms":
    check_eval("(type Boom : Error) " &
               " " &
               "(var seen ($cell 0)) " &
               "(supervisor ^strategy restart ^max_restarts 1 ^within_ms 50 " &
               "  (var a ($actor/spawn ^init (fn [] 10) " &
               "    ^handle (fn [ctx state msg] " &
               "      (if (== msg 1) " &
               "        (fail (Boom ^_msg \"bad\")) " &
               "        else (do (seen .set state) ($actor/continue state)))))) " &
               "  (a .send 1) " &
               "  ($sleep 80) " &          # window expires; budget refills
               "  (a .send 1) " &
               "  (a .send 5) " &
               "  seen/.get)",
               "10")

  test "supervisor owns actors and restarts after recoverable handler errors":
    check_eval("(type Boom : Error) " &
               " " &
               "(var seen ($cell 0)) " &
               "(supervisor ^strategy restart " &
               "  (var a ($actor/spawn ^init (fn [] 10) " &
               "    ^handle (fn [ctx state msg] " &
               "      (if (== msg 1) " &
               "        (fail (Boom ^_msg \"bad\")) " &
               "        else (do " &
               "          (seen .set state) " &
               "          ($actor/continue (+ state msg))))))) " &
               "  (a .send 1) " &
               "  (a .send 5) " &
               "  seen/.get)",
               "10")
    check_eval("(type Boom : Error) " &
               " " &
               "(var events ($channel ^capacity 4)) " &
               "(var seen ($cell 0)) " &
               "(supervisor ^strategy restart ^events events " &
               "  (var a ($actor/spawn ^mailbox 4 ^init (fn [] 10) " &
               "    ^handle (fn [ctx state msg] " &
               "      (if (== msg 1) " &
               "        (fail (Boom ^_msg \"bad\")) " &
               "        else (do " &
               "          (seen .set state) " &
               "          ($actor/continue (+ state msg))))))) " &
               "  (spawn (a .send 1)) " &
               "  (spawn (a .send 5)) " &
               "  ($sleep 1) " &
               "  (var event (events .recv)) " &
               "  (var tries 0) " &
               "  (while (< tries 100) " &
               "    (if (== seen/.get 0) " &
               "      ($sleep 1) (set tries (+ tries 1)) " &
               "      else (set tries 100))) " &
               "  [seen/.get " &
               "   (match event ^!exhaustive " &
               "     when (ActorFailure ^failed_message failed " &
               "                         ^error (Boom ^_msg m) " &
               "                         ^panic p ^strategy s) " &
               "       [failed m p s])])",
               "[10 [1 \"bad\" false restart]]")
    check_eval("(type Boom : Error) " &
               " " &
               "(var events ($channel ^capacity 1)) " &
               "(var dead ($channel ^capacity 2)) " &
               "(events .send \"busy\") " &
               "(supervisor ^strategy restart ^events events ^dead_letter dead " &
               "  (var a ($actor/spawn ^init (fn [] 0) " &
               "    ^handle (fn [ctx state msg] " &
               "      (fail (Boom ^_msg \"bad\"))))) " &
               "  (a .send 1) " &
               "  ($sleep 1) " &
               "  (var event (dead .recv)) " &
               "  (var busy (events .recv)) " &
               "  [busy " &
               "   (match event ^!exhaustive " &
               "     when (ActorFailure ^failed_message failed " &
               "                         ^error (Boom ^_msg m) " &
               "                         ^strategy s) " &
               "       [failed m s])])",
               "[\"busy\" [1 \"bad\" restart]]")
    check_eval("(type Boom : Error) " &
               " " &
               "(var events ($channel ^capacity 1)) " &
               "(var dead ($channel ^capacity 1)) " &
               "(events .send \"busy\") " &
               "(dead .send \"dead-busy\") " &
               "(supervisor ^strategy restart ^events events ^dead_letter dead " &
               "  (var a ($actor/spawn ^init (fn [] 0) " &
               "    ^handle (fn [ctx state msg] " &
               "      (fail (Boom ^_msg \"bad\"))))) " &
               "  (a .send 4) " &
               "  ($sleep 1) " &
               "  (var dead-busy (dead .recv)) " &
               "  (var event (dead .recv)) " &
               "  (var busy (events .recv)) " &
               "  [busy dead-busy " &
               "   (match event ^!exhaustive " &
               "     when (ActorFailure ^failed_message failed " &
               "                         ^error (Boom ^_msg m) " &
               "                         ^strategy s) " &
               "       [failed m s])])",
               "[\"busy\" \"dead-busy\" [4 \"bad\" restart]]")
    check_eval("(type Boom : Error) " &
               " " &
               "(var events ($channel ^capacity 1)) " &
               "(var dead ($channel ^capacity 1)) " &
               "(events .close) " &
               "(supervisor ^strategy restart ^events events ^dead_letter dead " &
               "  (var a ($actor/spawn ^init (fn [] 0) " &
               "    ^handle (fn [ctx state msg] " &
               "      (fail (Boom ^_msg \"bad\"))))) " &
               "  (a .send 2) " &
               "  ($sleep 1) " &
               "  (var event (dead .recv)) " &
               "  (match event ^!exhaustive " &
               "    when (ActorFailure ^failed_message failed " &
               "                        ^error (Boom ^_msg m) " &
               "                        ^strategy s) " &
               "      [failed m s]))",
               "[2 \"bad\" restart]")
    check_eval("(type Boom : Error) " &
               " " &
               "(var events : (Channel Int) ($channel ^capacity 1)) " &
               "(var dead ($channel ^capacity 1)) " &
               "(supervisor ^strategy restart ^events events ^dead_letter dead " &
               "  (var a ($actor/spawn ^init (fn [] 0) " &
               "    ^handle (fn [ctx state msg] " &
               "      (fail (Boom ^_msg \"bad\"))))) " &
               "  (a .send 6) " &
               "  ($sleep 1) " &
               "  (var event (dead .recv)) " &
               "  (match event ^!exhaustive " &
               "    when (ActorFailure ^failed_message failed " &
               "                        ^error (Boom ^_msg m) " &
               "                        ^strategy s) " &
               "      [failed m s]))",
               "[6 \"bad\" restart]")
    check_eval("(type Boom : Error) " &
               " " &
               "(var events ($channel ^capacity 1)) " &
               "(var dead ($channel ^capacity 1)) " &
               "(events .close) " &
               "(dead .close) " &
               "(var seen ($cell 0)) " &
               "(supervisor ^strategy restart ^events events ^dead_letter dead " &
               "  (var a ($actor/spawn ^mailbox 4 ^init (fn [] 10) " &
               "    ^handle (fn [ctx state msg] " &
               "      (if (== msg 1) " &
               "        (fail (Boom ^_msg \"bad\")) " &
               "        else (do " &
               "          (seen .set state) " &
               "          ($actor/continue (+ state msg))))))) " &
               "  (a .send 1) " &
               "  (a .send 5) " &
               "  ($sleep 1) " &
               "  seen/.get)",
               "10")
    check_eval("(var a (supervisor ^strategy stop " &
               "  ($actor/spawn ^init (fn [] 0) " &
               "    ^handle (fn [ctx state msg] ($actor/continue state))))) " &
               "(a .try_send 1)",
               "false")
    check_eval("(type Boom : Error) " &
               " " &
               "(type Get ^props {^reply (ReplyTo Int)}) " &
               "(impl Send for Get) " &
               "(try " &
               "  (supervisor ^strategy escalate " &
               "    (var a ($actor/spawn ^init (fn [] 0) " &
               "      ^handle (fn [ctx state msg] " &
               "        (fail (Boom ^_msg \"bad\"))))) " &
               "    (var pending (a .ask (fn [reply] (Get ^reply reply)))) " &
               "    ($sleep 1) " &
               "    \"after\") " &
               "  catch Boom $err/.message)",
               "\"bad\"")
    check_eval("(type Boom : Error) " &
               " " &
               "(var parent-events ($channel ^capacity 2)) " &
               "(var outcome " &
               "  (try " &
               "    (supervisor ^strategy stop ^events parent-events " &
               "      (supervisor ^strategy escalate " &
               "        (var a ($actor/spawn ^init (fn [] 0) " &
               "          ^handle (fn [ctx state msg] " &
               "            (fail (Boom ^_msg \"bad\"))))) " &
               "        (a .send 7))) " &
               "    catch Boom $err/.message)) " &
               "(var event (parent-events .recv)) " &
               "[outcome " &
               " (match event ^!exhaustive " &
               "   when (ActorFailure ^failed_message failed " &
               "                       ^error (Boom ^_msg m) " &
               "                       ^strategy s) " &
               "     [failed m s])]",
               "[\"bad\" [7 \"bad\" escalate]]")
    # A handler's Panic goes through the strategy: the actor stops, the ask
    # fails with the Panic, and the supervisor body carries on.
    check run(compileSource("(type Get ^props {^reply (ReplyTo Int)}) " &
                            "(impl Send for Get) " &
                            "(supervisor ^strategy stop " &
                            "  (var a ($actor/spawn ^init (fn [] 0) " &
                            "    ^handle (fn [ctx state msg] " &
                            "      (panic \"halt\")))) " &
                            "  (var pending (a .ask " &
                            "    (fn [reply] (Get ^reply reply)))) " &
                            "  ($sleep 1) " &
                            "  [(try (await pending) \"none\" catch Panic \"panic\") \"after\"])"),
              newGlobalScope()).print() == "[\"panic\" \"after\"]"

suite "spec — Env and eval from design":
  test "a captured function does not retain an expired defining budget":
    check_eval("""
      (let make ($runtime/bind_call ^policy {^timeout_ms 100}
        (fn [] (eval (quote (fn [] 42)) ^in (env))) []))
      (let callback (make))
      ($sleep 150)
      (callback)
    """, "42")

  test "persistent REPL uses its creating Application's protocol registry":
    let app = newApplication(singlePackageGraph(newAdHocPackage(getCurrentDir())))
    let scope = newGlobalScope(app)
    check run(compileSource("""
      (type Increment
        (impl Callable
          (message apply [self call] (+ call/.body/0 1))))
      (let session ($repl/open (env ^bindings {^increment (Increment)})))
      (let result ($repl/eval session "(increment 41)"))
      ($repl/close session)
      result
    """), scope).print() == "42"

  test "persistent REPL eval keeps declarations, imports, macros and base shadowing":
    check_eval("""
      (let s ($repl/open (env ^bindings {^base 40})))
      ($repl/eval s "(import $math/[max]) (var x base) (fn plus [n] (+ x n)) (type Point ^props {^x Int})")
      ($repl/eval s "(macro twice [x] `(+ %x %x))")
      ($repl/bind s "base" 41)
      (let first ($repl/eval s "[(plus 2) (max 3 4) (/x (Point ^x 7)) (twice 3) base]"))
      ($repl/eval s "(var base 99)")
      ($repl/bind s "base" 42)
      (let second ($repl/eval s "base"))
      (try ($repl/eval s "(var kept 8) missing") catch Fault nil)
      (try ($repl/eval s "(type Broken : Error)") catch Fault nil)
      (scope
        (let panicked (spawn ^lane root ($repl/eval s "($panic \"probe\")")))
        ($assert (== ($head panicked/.join) TaskOutcome/fault)))
      (let third ($repl/eval s "kept"))
      ($repl/close s)
      ($repl/close s)
      [first second third]
    """, "[[42 4 7 6 41] 99 8]")

  test "persistent REPL eval parks and shares the execution quantum":
    check_eval("""
      (let ticks ($cell 0))
      (let finished ($cell false))
      (let s ($repl/open (env)))
      (scope
        (let ticker (spawn ^lane root
          (while (! finished/.get)
            (ticks .set (+ ticks/.get 1))
            ($sleep 1))))
        (let work (spawn ^lane root
          ($repl/eval s "(var n 0) (repeat 500000 (set n (+ n 1))) ($sleep 5) (await (spawn ^lane root (+ n 1)))")))
        (let result (await work))
        (finished .set true)
        (await ticker)
        ($assert (== result 500001))
        ($assert (> ticks/.get 1)))
      ($repl/close s)
      true
    """, "true")

  test "persistent REPL eval cancels saved functions and remains usable":
    check_eval("""
      (let entered ($cell false))
      (let s ($repl/open (env ^bindings {^entered entered})))
      ($repl/eval s "(var retained 42) (fn spin [] (entered .set true) (while true nil))")
      (let result (scope
        (let task (spawn ^lane root ($repl/eval s "(spin)")))
        (while (! entered/.get) ($sleep 1))
        task/.cancel
        task/.join))
      ($assert (== ($head result) TaskOutcome/cancelled))
      (let value ($repl/eval s "retained"))
      ($repl/close s)
      value
    """, "42")

  test "persistent REPL eval takes fresh caller budgets and output context":
    check_eval("""
      (let s ($repl/open (env)))
      (let first ($cell []))
      (let second ($cell []))
      (let define ($runtime/bind_call ^policy {^timeout_ms 100}
        (fn [] ($repl/eval s "(fn report [] ($println \"fresh\") 42)")) []))
      ($runtime/with_context {^output (fn [text] (first/.get .push text))} define)
      ($sleep 150)
      (let invoke ($runtime/bind_call ^policy {^timeout_ms 100 }
        (fn [] ($repl/eval s "(report) (repeat 30 (+ 1 2)) 42")) []))
      (repeat 20
        ($assert (== ($runtime/with_context
          {^output (fn [text] (second/.get .push text))} invoke) 42)))
      (let slow ($runtime/bind_call ^policy {^timeout_ms 10}
        (fn [] ($repl/eval s "(while true nil)")) []))
      (let failed (try (slow) false catch Error true))
      ($assert failed)
      (let value ($repl/eval s "(+ 20 22)"))
      ($repl/close s)
      [first/.get/.size second/.get/.size value]
    """, "[0 20 42]")

  test "incremental REPL sessions retain declarations and incomplete source":
    check_eval("(import $repl/[open eval_source close]) " &
               "(var s (open (env ^bindings {^base 40}))) " &
               "(var declared (eval_source s \"(var x (+ base 1))\")) " &
               "(var used (eval_source s \"(+ x 1)\")) " &
               "(var partial (eval_source s \"(do\")) " &
               "(var completed (eval_source s \"(+ x 2))\")) " &
               "(close s) (close s) " &
               "[declared/status declared/text used/status used/text " &
               " partial/status completed/status completed/text]",
               "[\"ok\" \"41\" \"ok\" \"42\" \"incomplete\" \"ok\" \"43\"]")

  test "Env extend creates a child environment":
    check_eval("(var base (env ^bindings {^x 10})) " &
               "(var child (base .extend {^y 20})) " &
               "[(eval (quote x) ^in child) " &
               " (eval (quote y) ^in child) " &
               " (try (eval (quote y) ^in base) catch Fault $err/.message)]",
               "[10 20 \"undefined symbol: y\"]")

  test "eval sees explicit Env imports before built-ins":
    check_eval("(ns math (var forty-two 42)) " &
               "(var e (env ^imports [math])) " &
               "(eval (quote forty-two) ^in e)",
               "42")

  test "eval sees an optional Env module namespace":
    check_eval("(ns app (var from-module \"ok\")) " &
               "(var e (env ^module app)) " &
               "(eval (quote from-module) ^in e)",
               "\"ok\"")

  test "eval module context does not mutate the source namespace":
    check_eval("(ns app (var x 1)) " &
               "(var e (env ^module app)) " &
               "[(eval (quote (set x 2)) ^in e) (/x app)]",
               "[2 1]")

  test "eval declarations shadow Env bindings without mutating Env":
    check_eval("(var e (env ^bindings {^x 1})) " &
               "[(eval (quote (do (var x 2) x)) ^in e) " &
               " (eval (quote x) ^in e)]",
               "[2 1]")

  test "eval rejects ambient imports inside evaluated code":
    check_eval("(try " &
               "  (eval (quote (import answer ^from \"./envlib\")) ^in (env)) " &
               "catch CompileError $err/.message)",
               "\"eval cannot use import; add imports to Env\"")

  test "Env bindings may reuse a namespace name":
    check_eval("(var e (env ^bindings {^fs \"binding\"})) " &
               "(eval (quote fs) ^in e)", "\"binding\"")

  test "runtime GC stats expose optimization diagnostics":
    check_eval("(var stats ($runtime/gc_stats)) " &
               "[stats/live_managed stats/rc_stats?]",
               "[0 false]")

  test "eval policy enforces deadlines and memory guards":
    check_eval("(type EvalPolicy ^props {^timeout_ms Int " &
               "                         ^allow_ffi Bool? " &
               "                         ^allow_native_compile Bool?}) " &
               "(var p (EvalPolicy ^timeout_ms 20 " &
               "                   ^!allow_ffi " &
               "                   ^!allow_native_compile)) " &
               "(eval (quote (+ 1 2)) ^in (env ^policy p))",
               "3")
    check_eval("(try (eval (quote (while true nil)) " &
               "           ^in (env ^policy {^timeout_ms 20})) " &
               "catch Error $err/.message)",
               "\"eval timeout exceeded\"")
    check_eval("(eval (quote 1) " &
               " ^in (env ^policy {^max_memory_mb 1}))", "1")
    check_eval("(try (eval (quote 1) " &
               "           ^in (env ^policy {^timeout_ms 0})) " &
               "catch Error $err/.message)",
               "\"eval timeout exceeded\"")
    check_eval("(try (eval (quote [1 2 3]) " &
               "           ^in (env ^policy {^max_memory_mb 0})) " &
               "catch Error $err/.message)",
               "\"eval memory limit exceeded\"")
    expect GeneError:
      discard run(compileSource("(env ^policy {^^allow_ffi})"),
                  newGlobalScope())

  test "eval deadlines remain active across imported callable boundaries":
    check_eval("(fn spin [] (while true nil)) " &
               "(try (eval (quote (callable)) " &
               "           ^in (env ^bindings {^callable spin} " &
               "                    ^policy {^timeout_ms 20})) " &
               "catch Error $err/.message)",
               "\"eval timeout exceeded\"")

suite "spec — task context":
  test "sandbox namespace reflection matches the runtime's grant vocabulary":
    let scope = newGlobalScope()
    let namespaces = run(compileSource("($runtime/sandbox_namespaces)"), scope)
    check namespaces.listImmutable
    check namespaces.listItems.len == sandboxableNamespaces.len
    for index, name in sandboxableNamespaces:
      check namespaces.listItems[index].strVal == name
    check_eval_error("($runtime/sandbox_namespaces 1)", "expects no arguments")

  test "now uses the same ISO offset convention as DateTime literals":
    let local = now()
    let value = run(compileSource("($now)"), newGlobalScope())
    check value.dateTimeHasOffset
    check value.dateTimeOffsetMinutes == -(local.utcOffset div 60)

  test "context is dynamically scoped, inherited by spawn, and restored on error":
    check_eval("(scope (let child " &
      "($runtime/with_context {^id \"outer\"} (fn [] " &
      "  (spawn ^lane root (do ($sleep 1) ($runtime/context)))))) " &
      "[($runtime/context) (await child)])", "[nil {^id \"outer\"}]")
    check_eval("($runtime/with_context {^id \"outer\"} (fn [] " &
      "  (let inner ($runtime/with_context {^id \"inner\"} " &
      "     (fn [] ($runtime/context)))) " &
      "  [inner ($runtime/context)]))", "[{^id \"inner\"} {^id \"outer\"}]")
    check_eval("(try ($runtime/with_context {^id \"error\"} " &
      " (fn [] (fail (Error ^_msg \"boom\")))) " &
      " catch Error nil) ($runtime/context)", "nil")

  test "native process exit validates its portable status range":
    check_eval_error("($os/exit -1)", "status must be within 0..255")
    check_eval_error("($os/exit 256)", "status must be within 0..255")

  test "parallel fibers retain separate console sinks across pauses":
    check_eval("(let a ($cell \"\")) (let b ($cell \"\")) " &
      "(scope " &
      " (let ta (spawn ^lane root " &
      "  ($runtime/with_context {^output (fn [text] (a .set ($str/join [(a .get) text] \"\")))} " &
      "   (fn [] ($print \"a\") ($sleep 2) " &
      "      (spawn ^lane root ($println \"child\")) ($println \"end\"))))) " &
      " (let tb (spawn ^lane root " &
      "  ($runtime/with_context {^output (fn [text] (b .set ($str/join [(b .get) text] \"\")))} " &
      "   (fn [] ($println \"b\") ($sleep 1) ($print \"done\"))))) " &
      " (await ta) (await tb)) [(a .get) (b .get)]",
      "[\"aend\\nchild\\n\" \"b\\ndone\"]")

  test "fiber execution quantum applies inside eager collection callbacks":
    for operation in ["map", "filter", "filter_map", "each"]:
      check_eval("(let ticks ($cell 0)) (let stop ($cell false)) " &
        "(scope (let ticker (spawn ^lane root " &
        " (while (not (stop .get)) ($sleep 0) (ticks .set (+ (ticks .get) 1))))) " &
        " (let worker (spawn ^lane root ($" & operation & " [1] (fn [item] " &
        "  (var work 0) " &
        "  (while (< work 20000) (set work (+ work 1))) item)))) " &
        " (await worker) (stop .set true) (await ticker)) (> (ticks .get) 3)",
        "true")

  test "a console sink can await in its calling fiber":
    check_eval("(let output ($cell \"\")) (scope (let task (spawn ^lane root " &
      " ($runtime/with_context {^output (fn [text] ($sleep 1) (output .set text))} " &
      "  (fn [] ($println \"console\"))))) (await task)) (output .get)",
      "\"console\\n\"")

  test "synchronous subprocess calls park fibers and preserve argument evaluation":
    check_eval("(let ticks ($cell 0)) (let calls ($cell 0)) (let stop ($cell false)) " &
      "(scope (let ticker (spawn ^lane root " &
      " (while (not (stop .get)) ($sleep 1) (ticks .set (+ (ticks .get) 1))))) " &
      " (let worker (spawn ^lane root ($os/exec " &
      "   (do (calls .set (+ (calls .get) 1)) \"sleep\") " &
      "   (do (calls .set (+ (calls .get) 1)) \"0.2\")))) " &
      " (let result (await worker)) (stop .set true) (await ticker) " &
      " [result/status (> (ticks .get) 10) (calls .get)])", "[0 true 2]")

  test "full-command subprocess calls evaluate once across fiber suspension":
    check_eval("(let calls ($cell 0)) " &
      "(scope (let task (spawn ^lane root ($os/exec ^^full " &
      " (do (calls .set (+ (calls .get) 1)) \"sleep 0.05; printf done\")))) " &
      " (let result (await task)) [result/status result/stdout (calls .get)])",
      "[0 \"done\" 1]")

  test "collection callbacks can await and preserve eager receiver shapes":
    check_eval("(scope (let worker (spawn ^lane root " &
      " [($map_map #{^a 1 ^b 2} (fn [x] ($sleep 1) (+ x 1))) " &
      "  ($filter [1 2 3] (fn [x] ($sleep 1) (> x 1))) " &
      "  ($filter_map [1 2] (fn [x] ($sleep 1) (if (== x 1) nil else x))) " &
      "  ([1 2] .map (fn [x] ($sleep 1) (* x 2)))])) (await worker))",
      "[#{^a 2 ^b 3} [2 3] [2] [2 4]]")

  test "sorting callbacks pause, compute keys once, and preserve stable order":
    check_eval("(let keys ($cell 0)) (scope (let task (spawn ^lane root " &
      " ($order/sort_by [{^k 2 ^id \"a\"} {^k 1 ^id \"b\"} {^k 2 ^id \"c\"}] " &
      "  (fn [x] ($sleep 1) (keys .set (+ (keys .get) 1)) x/k) " &
      "  ^compare (fn [a b] ($sleep 1) ($order/compare a b))))) " &
      " [(await task) (keys .get)])",
      "[[{^k 1 ^id \"b\"} {^k 2 ^id \"a\"} {^k 2 ^id \"c\"}] 3]")

  test "cancelling callback and subprocess work remains responsive":
    for expression in ["($map [1] (fn [x] (while true nil)))",
                       "($os/exec \"sleep\" \"5\")",
                       "($os/exec ^^full \"exec sleep 5\")"]:
      check_eval("(scope (let task (spawn ^lane root " & expression & ")) " &
        " ($sleep 20) (let start ($os/monotonic_ms)) (task .cancel) " &
        " (let outcome (task .join)) " &
        " [outcome (< (- ($os/monotonic_ms) start) 100)])",
        "[TaskOutcome/cancelled true]")

  test "cancellation propagates while a parent joins its scoped child":
    check_eval("(scope (let parent (spawn ^lane root " &
      " (scope (spawn ^lane root ($sleep 1000)) 1))) " &
      " ($sleep 10) (let start ($os/monotonic_ms)) (parent .cancel) " &
      " (let outcome (parent .join)) " &
      " [outcome (< (- ($os/monotonic_ms) start) 100)])", "[TaskOutcome/cancelled true]")

  test "synchronous file operations retain byte content and typed failures in fibers":
    let path = getTempDir() / "gene-fiber-file-content"
    defer: removeFile(path)
    check_eval("(scope (let task (spawn ^lane root (do " &
      " ($fs/write_text_atomic " & geneString(path) & " \"initial\" ^^owner_only) " &
      " ($fs/write_bytes " & geneString(path) & " ($binary/from_list [0 255 97])) " &
      " [($binary/to_list ($fs/read_bytes " & geneString(path) & ")) " &
      "  (try ($fs/read_text " & geneString(path & "-missing") & " ) false " &
        "   catch OsError true)]))) (await task))", "[[0 255 97] true]")

  test "filesystem info exposes file and directory metadata":
    let directory = getTempDir() / "gene-fs-info-spec"
    createDir(directory)
    let path = directory / "data.bin"
    writeFile(path, "abc")
    defer:
      removeFile(path)
      removeDir(directory)
    check_eval("(let file ($fs/info " & geneString(path) & ")) " &
      "(let directory ($fs/info " & geneString(directory) & ")) " &
      "[file/kind file/size directory/kind " &
      " (try ($fs/info " & geneString(path & "-missing") & ") false catch OsError true)]",
      "[\"file\" 3 \"directory\" true]")

  test "file pages preserve ranges, bound a long line and work inside a fiber":
    let directory = getTempDir() / "gene-file-page-spec"
    createDir(directory)
    let path = directory / "page.txt"
    writeFile(path, "one\r\ntwo\r\nthree\r\n")
    defer: removeFile(path); removeDir(directory)
    check_eval("(let p ($fs/read_text_page " & geneString(path) & " ^from 2 ^lines 1)) " &
      "[p/text p/from p/to p/next p/binary]", "[\"two\" 2 2 3 false]")
    check_eval("(scope (let task (spawn ^lane root ($fs/read_text_page " & geneString(path) &
      " ^from 3 ^lines 1))) (let p (await task)) [p/text p/next])", "[\"three\" nil]")
    writeFile(path, repeat("x", 100000))
    check_eval("(let p ($fs/read_text_page " & geneString(path) & " ^max_bytes 32)) " &
      "[($str/byte_size p/text) p/truncated]", "[32 true]")

  when defined(posix):
    test "file mode and symlink metadata support atomic editors":
      let directory = getTempDir() / "gene-mode-symlink-spec"
      createDir(directory)
      let path = directory / "script"
      let link = directory / "link"
      writeFile(path, "data")
      defer: removeFile(link); removeFile(path); removeDir(directory)
      check_eval("($fs/set_mode " & geneString(path) & " 493) " &
        "($fs/create_symlink \"script\" " & geneString(link) & ") " &
        "(let target ($fs/info " & geneString(link) & ")) " &
        "(let alias ($fs/info " & geneString(link) & " ^!follow)) " &
        "[target/mode alias/symlink alias/link_target alias/kind]",
        "[493 true \"script\" \"symlink\"]")

    test "a sparse multi-GB file is inspected without allocating the whole file":
      let path = getTempDir() / "gene-sparse-page-spec"
      let fd = posix.open(path.cstring, O_CREAT or O_TRUNC or O_RDWR, Mode(0o600))
      check fd >= 0
      check posix.write(fd, "head\n".cstring, 5) == 5
      check posix.ftruncate(fd, Off(2147483648'i64)) == 0
      discard posix.close(fd)
      defer: removeFile(path)
      check_eval("(let p ($fs/read_text_page " & geneString(path) & ")) " &
        "(let info ($fs/info " & geneString(path) & ")) [p/binary info/size]",
        "[true 2147483648]")

  when defined(posix) and not defined(geneWasm) and not defined(emscripten):
    test "async stdin parks on partial lines, permits scheduler progress and cancels":
      var endpoints: array[2, cint]
      check posix.pipe(endpoints) == 0
      let savedInput = posix.dup(STDIN_FILENO)
      check savedInput >= 0
      check posix.dup2(endpoints[0], STDIN_FILENO) >= 0
      discard posix.close(endpoints[0])
      defer:
        discard posix.dup2(savedInput, STDIN_FILENO)
        discard posix.close(savedInput)
        discard posix.close(endpoints[1])
      check posix.write(endpoints[1], "x".cstring, 1) == 1
      check_eval("(scope (let ticks ($cell 0)) " &
        " (let input ($os/read_line_async)) " &
        " (let ticker (spawn ^lane root (repeat 20 ($sleep 1) (ticks .set (+ (ticks .get) 1))))) " &
        " ($sleep 5) (input .cancel) " &
        " [(match (input .join) when TaskOutcome/cancelled true else false) (> (ticks .get) 0)])",
        "[true true]")
      check posix.write(endpoints[1], "next\n".cstring, 5) == 5
      check_eval("(await ($os/read_line_async))", "\"next\"")

  test "set_cwd changes relative paths while preserving the launch directory":
    let previous = getCurrentDir()
    let path = getTempDir() / "gene-set-cwd-spec"
    createDir(path)
    defer:
      setCurrentDir(previous)
      removeFile(path / "data.txt")
      removeDir(path)
    let app = newApplication()
    let scope = newGlobalScope(app)
    check run(compileSource("($os/set_cwd " & geneString(path) & ") " &
      "($fs/write_text \"data.txt\" \"workspace\") " &
      "[($fs/read_text \"data.txt\") ($os/launch_dir)]"), scope).print() ==
      "[\"workspace\" " & geneString(previous) & "]"

suite "spec — parser helpers from design":
  test "node rebuild preserves source metadata and original structure":
    check_eval("(let source (quote (call @line 7 @col 3 @source \"turn\" ^named 1 child))) " &
      "(let changed ($node/rebuild source ^head `other ^body [2])) " &
      "(let meta ($node/meta changed)) " &
      "[($head source) ($body source) ($head changed) ($body changed) " &
      "meta/line meta/col meta/source]", "[call [child] other [2] 7 3 \"turn\"]")
    check_eval("(type Typed ^props {^value Int}) (let value (Typed ^value 1)) " &
      "(try ($node/rebuild value ^props {^value \"bad\"}) false catch TypeFault true)", "true")
    check_eval("(let source (quote #(a 1))) " &
      "(let changed ($node/rebuild source ^body [2])) " &
      "(try (changed .set_body [3]) false catch Fault true)", "true")

  test "located reading exposes metadata and eval preserves nested error locations":
    check_eval("(let forms ($parse/read_all \"\\n(+ 1\\n  (missing))\" " &
               "^source \"turn-57\" ^^locs)) " &
               "(let form (forms .next)) " &
               "(let m ($node/meta form)) [m/source m/line m/col]",
               "[\"turn-57\" 2 1]")
    let scope = newGlobalScope()
    try:
      discard run(compileSource("(let forms ($parse/read_all " &
        "\"\\n(+ 1\\n  (missing))\" ^source \"turn-57\" ^^locs)) " &
        "(eval (forms .next) ^in (env))"), scope)
      check false
    except GeneError as error:
      check error.loc.sourceName == "turn-57"
      check error.loc.line == 3
      check error.loc.col == 3
    check_eval("(try ($parse/read_all \"(\" ^source \"turn-58\" ^^locs) " &
               "false catch ParseError [$err/source $err/line $err/col])",
               "[\"turn-58\" 1 2]")

  test "located eval compilation reports the inner form's line":
    let scope = newGlobalScope()
    try:
      discard run(compileSource("(let forms ($parse/read_all " &
        "\"\\n(do\\n  (var))\" ^source \"turn-59\" ^^locs)) " &
        "(eval (forms .next) ^in (env))"), scope)
      check false
    except GeneError as error:
      check error.loc.sourceName == "turn-59"
      check error.loc.line == 3
      check error.loc.col == 3

  test "read_one feeds eval and read_all returns a stream":
    check_eval("(eval ($read_one \"(+ 1 2)\") ^in (env))", "3")
    check_eval("(var s ($read_all \"(a) (b 2)\")) " &
               "[(s .next) (s .next) (s .has_next)]",
               "[(a) (b 2) false]")

  test "reader failures preserve structured location and open-form context":
    check_eval("(import gene/parse/[read_all ParseError]) " &
               "(try (read_all \"(a [b)\") false " &
               " catch ParseError " &
               "   [$err/line $err/col " &
               "    $err/contexts/0/opener $err/contexts/0/expected_closer " &
               "    $err/contexts/1/opener $err/contexts/1/expected_closer])",
               "[1 6 \"(\" \")\" \"[\" \"]\"]")
    check_eval("(try ($read_all \"(ok) )\") false " &
               " catch ParseError ($size $err/contexts))",
               "0")

  test "lex_all exposes a token stream":
    check_eval("(fn first-token [s : (Stream Token Never)] (s .next)) " &
               "(var t (first-token ($lex_all \"(+ 1)\"))) " &
               "(var k t/kind) (var x t/lexeme) " &
               "(var l t/line) (var c t/col) [k x l c]",
               "[l_paren \"(\" 1 1]")

suite "spec — modules from design":
  test "explicit mod declarations are top-level and unique":
    check_eval("(mod app) (var x 1) x", "1")
    expect GeneError:
      discard compileSource("(mod)")
    expect GeneError:
      discard compileSource("(mod a) (mod b)")
    expect GeneError:
      discard compileSource("(do (mod nested))")

  test "explicit mod names the current module root":
    let scope = newGlobalScope()
    discard bindThisModule(scope, "implicit")
    check run(compileSource("(mod app) this_mod"), scope).print() == "(mod app)"

  test "duplicate bindings in one namespace are rejected":
    expect GeneError:
      discard run(compileSource("(var x 1) (var x 2)"), newGlobalScope())
    expect GeneError:
      discard run(compileSource("(ns m (var x 1) (var x 2))"),
                  newGlobalScope())
    check_eval("(var x 1) (ns m (var x 2)) [x (/x m)]", "[1 2]")

suite "spec — packages (archive/docs/workflows.md)":
  proc packagesRoot(): string =
    result = getTempDir() / "gene_spec_packages"
    removeDir(result)
    createDir(result)

  proc writeIn(dir, rel, source: string) =
    let path = dir / rel
    createDir(parentDir(path))
    writeFile(path, source)

  proc moduleValueText(m: Value, name: string): string =
    let nsScope = m.moduleRootNamespace.nsScope
    nsScope.materializeMirroredVars()
    nsScope.vars[name].print()

  proc packageErrorClass(body: proc ()): PackageErrorClass =
    try:
      body()
    except PackageError as e:
      return e.class
    raise newException(ValueError, "expected a PackageError")

  test "format 1 is required and nested schemas are closed":
    let root = packagesRoot()
    writeIn(root, "package.gene",
      "{^name \"acme/app\" ^version \"1.0.0\"}")
    check packageErrorClass(proc () =
      discard loadPackageAt(root, poEntry)) == pecManifestInvalid
    writeIn(root, "package.gene",
      "{^format 1 ^name \"acme/app\" ^version \"1.0.0\" " &
      "^library {^entry \"src/index.gene\" ^^surprise}}")
    check packageErrorClass(proc () =
      discard loadPackageAt(root, poEntry)) == pecManifestInvalid

  test "nearest manifest and ad-hoc discovery retain package boundaries":
    let root = packagesRoot()
    writeIn(root, "package.gene",
      "{^format 1 ^name \"acme/outer\" ^version \"1.0.0\" " &
      "^library {^entry \"src/index.gene\"}}")
    writeIn(root, "packages/tool/package.gene",
      "{^format 1 ^name \"acme/tool\" ^version \"1.0.0\" " &
      "^library {^entry \"src/index.gene\"}}")
    check discoverApplicationPackage(root / "packages/tool/src").name ==
      "acme/tool"
    let scratch = packagesRoot() / "scratch"
    createDir(scratch)
    check discoverApplicationPackage(scratch).kind == pkAdHoc

  test "running inside a co-lived member selects the member package":
    let root = packagesRoot()
    writeIn(root, "package.gene",
      "{^format 1 ^name \"acme/app\" ^version \"1.0.0\" " &
      "^workspace {^members [\"packages/*\"]} " &
      "^applications [(application \"app\" ^entry \"src/main.gene\")] " &
      "^dependencies {^tool (dep \"acme/tool\" \"1.0.0\" ^^workspace)}}")
    writeIn(root, "packages/tool/package.gene",
      "{^format 1 ^name \"acme/tool\" ^version \"1.0.0\" " &
      "^library {^entry \"src/index.gene\"}}")
    writeIn(root, "packages/tool/src/index.gene", "(var answer 42)")
    let app = newApplication(root / "packages/tool/src")
    check app.applicationPackage.name == "acme/tool"
    check app.applicationPackage.root == normalizedPath(root / "packages/tool")

  test "dependency aliases isolate duplicate package versions":
    let root = packagesRoot()
    writeIn(root, "app/package.gene",
      "{^format 1 ^name \"acme/app\" ^version \"1.0.0\" " &
      "^applications [(application \"app\" ^entry \"src/main.gene\")] " &
      "^dependencies {" &
      "^old (dep \"acme/value\" \"1.0.0\" ^path \"../old\") " &
      "^new (dep \"acme/value\" \"2.0.0\" ^path \"../new\")}}")
    for (dir, version, value) in [("old", "1.0.0", "old"),
                                  ("new", "2.0.0", "new")]:
      writeIn(root, dir & "/package.gene",
        "{^format 1 ^name \"acme/value\" ^version \"" & version &
        "\" ^library {^entry \"src/index.gene\"}}")
      writeIn(root, dir & "/src/index.gene",
        "(var value \"" & value & "\")")
    writeIn(root, "app/src/main.gene",
      "(import value:old ^from \".\" ^pkg \"old\")\n" &
      "(import value:new ^from \".\" ^pkg \"new\")\n" &
      "(var values [old new])")
    let app = newApplicationForEntryFile(root / "app/src/main.gene")
    check moduleValueText(app.loadFileModule(root / "app/src/main.gene"),
                          "values") == "[\"old\" \"new\"]"
    check app.locatePackage("old").id != app.locatePackage("new").id

  test "one library root is the only module base and `.` is its entry":
    # design.md §15.6: a regular package resolves `"x"` under the directory
    # holding its declared library entry, with no package-root fallback, and
    # `"."` names that entry.
    let root = packagesRoot()
    writeIn(root, "package.gene",
      "{^format 1 ^name \"acme/lib\" ^version \"1.0.0\" " &
      "^library {^entry \"src/boot.gene\"}}")
    writeIn(root, "src/boot.gene", "(var who \"boot\")")
    writeIn(root, "src/helper.gene", "(var who \"helper\")")
    writeIn(root, "stray.gene", "(var who \"stray\")")
    # A probe outside the entry's own import chain, so `"."` is not a self
    # import.
    writeIn(root, "src/probe.gene",
      "(import who:helper_who ^from \"helper\")\n" &
      "(import who:entry_who ^from \".\")\n" &
      "(var seen [helper_who entry_who])")
    let pkg = loadPackageAt(root, poEntry)
    check pkg.moduleBases() == @[normalizedPath(root / "src")]
    # `main_module` is derived from the entry, never configured.
    check pkg.mainModule == "boot"
    check pkg.sourceDir == "src"
    # A name resolves under the library root, and `"."` is the entry itself.
    let libApp = newApplicationForEntryFile(root / "src/probe.gene")
    check moduleValueText(libApp.loadFileModule(root / "src/probe.gene"),
                          "seen") == "[\"helper\" \"boot\"]"
    # `stray.gene` sits at the package root, which is not a module base.
    writeIn(root, "src/reach.gene", "(import who ^from \"stray\")")
    let strayApp = newApplicationForEntryFile(root / "src/reach.gene")
    check packageErrorClass(proc () =
      discard strayApp.loadFileModule(root / "src/reach.gene")) ==
      pecModuleNotFound

    # A package with no library target has no module base at all.
    let appOnly = packagesRoot() / "app_only"
    writeIn(appOnly, "package.gene",
      "{^format 1 ^name \"acme/app_only\" ^version \"1.0.0\" " &
      "^applications [(application \"a\" ^entry \"src/main.gene\")]}")
    check loadPackageAt(appOnly, poEntry).moduleBases().len == 0

  test "this_pkg exposes the format-1 record with alias-keyed dependencies":
    # design.md §15.3: every module links to its owning package lexically.
    let root = packagesRoot()
    writeIn(root, "package.gene",
      "{^format 1 ^name \"acme/app\" ^version \"1.0.0\" " &
      "^description \"d\" " &
      "^library {^entry \"src/index.gene\"} " &
      "^dependencies {^util (dep \"acme/util\" \"1.0.0\" ^path \"../util\")}}")
    writeIn(root, "src/index.gene", "(var pkg this_pkg)")
    writeIn(root, "../util/package.gene",
      "{^format 1 ^name \"acme/util\" ^version \"1.0.0\" " &
      "^library {^entry \"src/index.gene\"}}")
    writeIn(root, "../util/src/index.gene", "(var value 1)")
    let app = newApplicationForEntryFile(root / "src/index.gene")
    let record = app.loadFileModule(root / "src/index.gene")
    let text = moduleValueText(record, "pkg")
    for field in ["^kind \"regular\"", "^format 1", "^name \"acme/app\"",
                  "^version \"1.0.0\"", "^source_dir \"src\"",
                  "^main_module \"index\"", "^test_dir \"tests\"",
                  "^alias \"util\"", "^scope \"runtime\"",
                  "^source \"path\""]:
      check field in text
    # The id is the resolved instance, not the bare name.
    check ("^id \"path:acme/app@1.0.0#" in text) or
          ("^id \"workspace:acme/app@1.0.0#" in text) or
          ("^id \"pkg:acme/app@1.0.0#" in text)

  test "the committed examples use format 1":
    check loadPackageAt("examples/todo_app", poEntry).name == "gene/todo_app"
    check loadPackageAt("examples/gene-harness", poEntry).name == "gene/harness"
    check loadPackageAt("examples/cordis", poEntry).name == "genex/cordis"
    check loadPackageAt("examples/utils", poEntry).library.entry ==
      "src/form.gene"
suite "spec — macros across modules (design §11/§15)":
  # Macros are compile-time definitions, so `^from "path"` imports pre-load the
  # dependency and splice its macro exports into the importer's compiler.
  proc macroModuleDir(): string =
    result = getTempDir() / "gene_spec_macro_modules"
    removeDir(result)
    createDir(result)
    writeFile(result / "mlib.gene",
      "(mod mlib)\n" &
      "(macro triple [x] `(* 3 %x))\n" &
      "(fn use_it [] (triple 5))\n")

  proc moduleVar(m: Value, name: string): string =
    let nsScope = m.moduleRootNamespace.nsScope
    nsScope.materializeMirroredVars()
    nsScope.vars[name].print()

  test "module macros import alongside values and expand at compile time":
    let dir = macroModuleDir()
    writeFile(dir / "muse.gene",
      "(import triple use_it ^from \"./mlib\")\n" &
      "(var a (triple 7))\n" &
      "(var b (use_it))\n")
    let app = newApplication(dir)
    let m = app.loadFileModule(dir / "muse.gene")
    check moduleVar(m, "a") == "21"
    check moduleVar(m, "b") == "15"

  test "macro-only imports and selection aliases work":
    let dir = macroModuleDir()
    writeFile(dir / "muse.gene",
      "(import triple:t3 ^from \"./mlib\")\n" &
      "(var a (t3 4))\n")
    let app = newApplication(dir)
    check moduleVar(app.loadFileModule(dir / "muse.gene"), "a") == "12"

  test "compile artifacts expose macros without running dependency top levels":
    let dir = macroModuleDir()
    writeFile(dir / "compile_only.gene",
      "(macro twice [x] `(+ %x %x))\n" &
      "(panic \"runtime phase executed\")\n")
    writeFile(dir / "consumer.gene",
      "(import twice ^from \"./compile_only\")\n" &
      "(var answer (twice 21))\n")
    let app = newApplication(dir)
    let first = app.compileFileModule(dir / "consumer.gene")
    let second = app.compileFileModule(dir / "consumer.gene")
    check first == second
    check not first.disassemble().contains("twice")
    expect GeneError:
      discard app.loadFileModule(dir / "consumer.gene")

  test "runtime initialization remains separate and runs once":
    let dir = macroModuleDir()
    writeFile(dir / "phase_dep.gene",
      "(macro identity [x] `%x)\n" &
      "(var starts ($cell 0))\n" &
      "(starts .update (fn [n] (+ n 1)))\n")
    writeFile(dir / "phase_user.gene",
      "(import identity ^from \"./phase_dep\")\n" &
      "(var answer (identity 42))\n")
    let app = newApplication(dir)
    discard app.compileFileModule(dir / "phase_user.gene")
    let user = app.loadFileModule(dir / "phase_user.gene")
    check moduleVar(user, "answer") == "42"
    let dependency = app.loadFileModule(dir / "phase_dep.gene")
    dependency.moduleRootNamespace.nsScope.materializeMirroredVars()
    let starts = dependency.moduleRootNamespace.nsScope.vars["starts"]
    check starts.cellValue.intVal == 1
    discard app.loadFileModule(dir / "phase_user.gene")
    check starts.cellValue.intVal == 1

  test "macro dependency cycles have a compile-phase diagnostic":
    let dir = macroModuleDir()
    writeFile(dir / "a.gene",
      "(macro a [x] `%x)\n" &
      "(import b ^from \"./b\")\n")
    writeFile(dir / "b.gene",
      "(macro b [x] `%x)\n" &
      "(import a ^from \"./a\")\n")
    var message = ""
    try:
      discard newApplication(dir).compileFileModule(dir / "a.gene")
    except GeneError as e:
      message = e.msg
    check message.contains("compile-time macro dependency cycle")

  test "imported macros are usable but not re-exported":
    let dir = macroModuleDir()
    writeFile(dir / "mid.gene",
      "(mod mid)\n" &
      "(import triple ^from \"./mlib\")\n" &
      "(fn nine_x [x] (triple (triple x)))\n")
    writeFile(dir / "muse.gene",
      "(import nine_x ^from \"./mid\")\n" &
      "(var a (nine_x 2))\n")
    let app = newApplication(dir)
    check moduleVar(app.loadFileModule(dir / "muse.gene"), "a") == "18"
    writeFile(dir / "reexport.gene",
      "(import triple ^from \"./mid\")\n")
    let app2 = newApplication(dir)
    expect GeneError:
      discard app2.loadFileModule(dir / "reexport.gene")

  test "importing a macro over a local macro name is a duplicate":
    let dir = macroModuleDir()
    writeFile(dir / "muse.gene",
      "(import triple ^from \"./mlib\")\n" &
      "(macro triple [x] `(+ %x %x %x))\n")
    let app = newApplication(dir)
    expect GeneError:
      discard app.loadFileModule(dir / "muse.gene")

  test "one name means one thing in head and value positions":
    # Same-scope duplicate declarations and macro-as-value are rejected.
    # An inner ordinary binding shadows the macro in every position (D4).
    expect GeneError:
      discard compileSource("(fn f [x] x) (macro f [x] `%x)")
    expect GeneError:
      discard compileSource("(macro f [x] `%x) (fn f [x] x)")
    expect GeneError:
      discard compileSource("(macro f [x] `%x) (var g f)")
    check_eval("(macro f [x] `%x) (fn g [f] f) (g 42)", "42")

  test "importing a macro over a value binding is rejected both ways":
    let dir = macroModuleDir()
    writeFile(dir / "clash1.gene",
      "(fn triple [x] x)\n" &
      "(import triple ^from \"./mlib\")\n")
    expect GeneError:
      discard newApplication(dir).loadFileModule(dir / "clash1.gene")
    writeFile(dir / "clash2.gene",
      "(import triple ^from \"./mlib\")\n" &
      "(var triple 5)\n")
    expect GeneError:
      discard newApplication(dir).loadFileModule(dir / "clash2.gene")

suite "spec — fexprs across modules (design §11.1/§15)":
  # Fexpr values import as runtime bindings; exported fexpr metadata travels
  # to the importer so lexically named bang call sites keep raw syntax.
  test "imported fexpr names keep syntax_call sites":
    let dir = getTempDir() / "gene_spec_fnbang_modules"
    removeDir(dir)
    createDir(dir)
    writeFile(dir / "flib.gene",
      "(mod flib)\n" &
      "(fn unless! [cond, body...]\n" &
      "  (if_not (eval cond ^in caller_env)\n" &
      "    (eval `(do %body...) ^in caller_env)))\n")
    writeFile(dir / "fuse.gene",
      "(import unless! ^from \"./flib\")\n" &
      "(var x 1)\n" &
      "(var a (unless! (> x 5) \"ok\"))\n")
    let app = newApplication(dir)
    let m = app.loadFileModule(dir / "fuse.gene")
    m.moduleRootNamespace.nsScope.materializeMirroredVars()
    check m.moduleRootNamespace.nsScope.vars["a"].print() == "\"ok\""

suite "spec — impl visibility across modules (design §10)":
  proc implModuleDir(): string =
    result = getTempDir() / "gene_spec_impl_modules"
    removeDir(result)
    createDir(result)
    writeFile(result / "ilib.gene",
      "(mod ilib)\n" &
      "(protocol Greet (message greet [self] : Str))\n" &
      "(type Cat ^props {^name Str})\n" &
      "(impl Greet for Cat (message greet [self] : Str $\"meow ${self/name}\"))\n")

  proc implModuleVar(m: Value, name: string): string =
    let nsScope = m.moduleRootNamespace.nsScope
    nsScope.materializeMirroredVars()
    nsScope.vars[name].print()

  test "a co-located canonical impl dispatches when its protocol is in scope":
    # The impl is co-located with Greet and Cat in ilib, so it is canonical
    # and globally active. A qualified send names the protocol, so `use`
    # imports Greet to make Greet:greet resolvable at the call site.
    let dir = implModuleDir()
    writeFile(dir / "use.gene",
      "(import Cat Greet ^from \"./ilib\")\n" &
      "(var r ((Cat ^name \"Tom\") .Greet:greet))\n")
    let app = newApplication(dir)
    check implModuleVar(app.loadFileModule(dir / "use.gene"), "r") == "\"meow Tom\""

  test "a canonical impl dispatches through a transitive value producer":
    let dir = implModuleDir()
    writeFile(dir / "mid.gene",
      "(mod mid)\n" &
      "(import Cat ^from \"./ilib\")\n" &
      "(fn make_cat [n : Str] : Cat (Cat ^name n))\n")
    writeFile(dir / "use.gene",
      "(import make_cat ^from \"./mid\")\n" &
      "(import Greet ^from \"./ilib\")\n" &
      "(var r ((make_cat \"Felix\") .Greet:greet))\n")
    let app = newApplication(dir)
    check implModuleVar(app.loadFileModule(dir / "use.gene"), "r") == "\"meow Felix\""

  test "a canonical impl is global without an import path to its own module":
    let dir = implModuleDir()
    # `other` imports only the protocol (to name it in the qualified send),
    # never the Greet/Cat impl. The canonical impl is global once ilib is
    # loaded, so the qualified send in `other` dispatches it.
    writeFile(dir / "other.gene",
      "(mod other)\n" &
      "(import Greet ^from \"./ilib\")\n" &
      "(fn use_cat [c] (c .Greet:greet))\n")
    writeFile(dir / "use.gene",
      "(import Cat ^from \"./ilib\")\n" &
      "(import use_cat ^from \"./other\")\n" &
      "(var r (use_cat (Cat ^name \"Zoe\")))\n")
    let app = newApplication(dir)
    check implModuleVar(app.loadFileModule(dir / "use.gene"), "r") == "\"meow Zoe\""

suite "spec — core value protocol admission":
  test "Types seal an empty or selected witness set at unit completion":
    let plainScope = newGlobalScope()
    let plain = run(compileSource("(type Plain ^props {}) Plain"), plainScope)
    check plain.typeCoreWitnessesSealed
    check plain.typeCoreWitness(cvEqual).kind == vkNil
    let selectedScope = newGlobalScope()
    let selected = run(compileSource(
      "(type UserId ^props {^text Str}) " &
      "(impl ValueEq for UserId " &
      " (message equal [other : UserId] : Bool (== self/text other/text))) " &
      "(impl ValueHash for UserId " &
      " (message hash [] : Int ($hash self/text))) UserId"), selectedScope)
    check selected.typeCoreWitnessesSealed
    check selected.typeCoreWitness(cvEqual).kind == vkFunction
    check selected.typeCoreWitness(cvHash).kind == vkFunction

  test "file-module activation seals all core protocols together":
    let dir = getTempDir() / "gene_spec_core_value_activation"
    if dirExists(dir): removeDir(dir)
    createDir(dir)
    writeFile(dir / "value.gene",
      "(type VectorBox ^props {}) " &
      "(impl ValueEq for VectorBox " &
      " (message equal [other : VectorBox] : Bool true)) " &
      "(impl ValueHash for VectorBox (message hash [] : Int 1)) " &
      "(impl ValueOrder for VectorBox " &
      " (message compare [other : VectorBox] : Int 0)) " &
      "(impl ListLike for VectorBox " &
      " (message size [] : Int 0) " &
      " (message get [index : Int] : Any nil)) " &
      "(impl MutableListLike for VectorBox " &
      " (message set [index : Int value : Any] : Any value) " &
      " (message insert [index : Int value : Any] : Any value) " &
      " (message delete [index : Int] : Any nil)) " &
      "(impl MapLike for VectorBox " &
      " (message get [key : Str] : Any nil) " &
      " (message size [] : Int 0) " &
      " (message has? [key : Str] : Bool false) " &
      " (message keys [] : List [])) " &
      "(impl MutableMapLike for VectorBox " &
      " (message set [key : Str value : Any] : Any value) " &
      " (message delete [key : Str] : Any nil))")
    let module = newApplication(dir).loadFileModule(dir / "value.gene")
    let moduleScope = module.moduleRootNamespace.nsScope
    moduleScope.materializeMirroredVars()
    let typ = moduleScope.vars["VectorBox"]
    check typ.typeCoreWitnessesSealed
    for operation in CoreValueMethod:
      check typ.typeCoreWitness(operation).kind == vkFunction

  test "a Type used before its unit finishes keeps its own core impl":
    # An impl made earlier in the same file is available at once, and creating
    # an instance before the file ends must not make unit completion reject it.
    let dir = getTempDir() / "gene_spec_core_value_same_unit"
    if dirExists(dir): removeDir(dir)
    createDir(dir)
    let ring = "(type Ring ^props {^\x69tems List}) " &
      "(impl ListLike for Ring " &
      " (message size [] : Int ($size self/items)) " &
      " (message get [index : Int] : Any self/items/%index)) "
    writeFile(dir / "used.gene", ring &
      "(let used (Ring ^items [1 2 3])) (let first used/0) (let last used/-1)")
    let used = newApplication(dir).loadFileModule(dir / "used.gene")
    let usedScope = used.moduleRootNamespace.nsScope
    usedScope.materializeMirroredVars()
    check usedScope.vars["first"].intVal == 1
    check usedScope.vars["last"].intVal == 3
    check usedScope.vars["Ring"].typeCoreWitnessesSealed
    # The same holds for an impl in a module that the user imports.
    writeFile(dir / "ring.gene", ring)
    writeFile(dir / "main.gene",
      "(import Ring ^from \"./ring\") (let r (Ring ^items [4 5])) (let second r/1)")
    let main = newApplication(dir).loadFileModule(dir / "main.gene")
    let mainScope = main.moduleRootNamespace.nsScope
    mainScope.materializeMirroredVars()
    check mainScope.vars["second"].intVal == 5

  test "an eval unit may select witnesses only for its own Type":
    let scope = newGlobalScope()
    let typ = run(compileSource(
      "(eval (quote (do " &
      " (type EvalId ^props {}) " &
      " (impl ValueEq for EvalId " &
      "   (message equal [other : EvalId] : Bool true)) " &
      " EvalId)) ^in (env))"), scope)
    check typ.typeCoreWitnessesSealed
    check typ.typeCoreWitness(cvEqual).kind == vkFunction

  test "reload seals a fresh Type without changing the old witness":
    let dir = getTempDir() / "gene_spec_core_value_reload"
    if dirExists(dir): removeDir(dir)
    createDir(dir)
    let path = dir / "value.gene"
    proc writeVersion(hashResult: int) =
      writeFile(path,
        "(type ReloadKey ^props {}) " &
        "(impl ValueEq for ReloadKey " &
        " (message equal [other : ReloadKey] : Bool true)) " &
        "(impl ValueHash for ReloadKey " &
        " (message hash [] : Int " & $hashResult & "))")
    writeVersion(1)
    let app = newApplication(dir)
    var oldType = NIL
    var oldHash = NIL
    var oldInstance = NIL
    block:
      let oldModule = app.loadFileModule(path)
      let oldScope = oldModule.moduleRootNamespace.nsScope
      oldScope.materializeMirroredVars()
      oldInstance = run(compileSource("(ReloadKey)"), oldScope)
      oldType = oldScope.vars["ReloadKey"]
      oldHash = oldType.typeCoreWitness(cvHash)
    writeVersion(2)
    let newModule = app.reloadFileModule(path)
    let newScope = newModule.moduleRootNamespace.nsScope
    newScope.materializeMirroredVars()
    let newType = newScope.vars["ReloadKey"]
    check oldType.bits != newType.bits
    check newType.typeCoreWitnessesSealed
    check oldType.typeCoreWitness(cvHash).fnIdentity == oldHash.fnIdentity
    check newType.typeCoreWitness(cvHash).fnIdentity != oldHash.fnIdentity
    let newInstance = run(compileSource("(ReloadKey)"), newScope)
    check oldHash.call(@[oldInstance]).intVal == 1
    check newType.typeCoreWitness(cvHash).call(@[newInstance]).intVal == 2

  test "late core impls cannot alter an activated Type":
    let scope = newGlobalScope()
    discard run(compileSource("(type UserId ^props {^text Str})"), scope)
    var rejected = false
    try:
      discard run(compileSource("(impl ValueEq for UserId " &
        "(message equal [other : UserId] : Bool true))"), scope)
    except GeneError as error:
      rejected = true
      check "after Type activation" in error.msg
    check rejected

  test "an unfinished same-unit core impl keeps earlier value use pending":
    check_eval_error("(type PendingKey ^props {}) " &
      "(== (PendingKey) (PendingKey)) " &
      "(impl ValueEq for PendingKey " &
      " (message equal [other : PendingKey] : Bool true))",
      "ValueProtocolPending")
    check_eval("(type PendingKey ^props {}) " &
      "(var status (try (== (PendingKey) (PendingKey)) " &
      " catch ValueProtocolPending $err/.message)) " &
      "(impl ValueEq for PendingKey " &
      " (message equal [other : PendingKey] : Bool true)) status",
      "\"PendingKey\"")

  test "hash requires its paired equality contract":
    check_eval_error("(type Key ^props {}) " &
      "(impl ValueHash for Key (message hash [] : Int 1))",
      "ValueHash requires ValueEq")

  test "ListLike requires get as well as size":
    check_eval_error("(type Buffer ^props {}) " &
      "(impl ListLike for Buffer (message size [] : Int 0))",
      "is missing message")

  test "mutable collection protocols require their matching read contracts":
    check_eval_error("(type Buffer ^props {}) " &
      "(impl MutableListLike for Buffer " &
      " (message set [index : Int value : Any] : Any value) " &
      " (message insert [index : Int value : Any] : Any value) " &
      " (message delete [index : Int] : Any nil))",
      "MutableListLike requires ListLike")
    check_eval_error("(type Buffer ^props {}) " &
      "(impl MutableMapLike for Buffer " &
      " (message set [key : Str value : Any] : Any value) " &
      " (message delete [key : Str] : Any nil))",
      "MutableMapLike requires MapLike")

  test "a derived protocol cannot implicitly extend a core VM fallback":
    check_eval_error("(protocol CustomEq ^inherit [ValueEq] " &
      "(message extra [] : Int))", "VM fallback protocol cannot be inherited")

  test "child equality overrides invalidate an inherited hash":
    let scope = newGlobalScope()
    let child = run(compileSource(
      "(type Parent ^props {}) " &
      "(impl ValueEq for Parent " &
      " (message equal [other : Parent] : Bool true)) " &
      "(impl ValueHash for Parent (message hash [] : Int 1)) " &
      "(type Child : Parent ^props {}) " &
      "(impl ValueEq for Child " &
      " (message equal [other : Parent] : Bool true)) Child"), scope)
    check child.typeCoreWitness(cvEqual).kind == vkFunction
    check child.typeCoreWitness(cvHash).kind == vkNil

  test "core protocols use normal signatures and explicit sends":
    check_eval("(type UserId ^props {^text Str}) " &
      "(impl ValueEq for UserId " &
      "  (message equal [other : UserId] : Bool (== self/text other/text))) " &
      "(impl ValueHash for UserId " &
      "  (message hash [] : Int ($hash self/text))) " &
      "[((UserId ^text \"a\") .ValueEq:equal (UserId ^text \"a\")) " &
      " (== ((UserId ^text \"a\") .ValueHash:hash) ($hash \"a\"))]",
      "[true true]")

  test "a function-local Type cannot add an implicit VM provider":
    check_runtime_error("(fn add [] (type Local ^props {^text Str}) " &
      " (impl ValueEq for Local " &
      "   (message equal [other : Local] : Bool true))) (add)",
      "requires a canonical impl")

  test "a foreign module cannot supply a scoped core implementation":
    let dir = getTempDir() / "gene_spec_core_value_impl"
    if dirExists(dir): removeDir(dir)
    createDir(dir)
    writeFile(dir / "value.gene", "(type UserId ^props {^text Str})")
    writeFile(dir / "foreign.gene",
      "(import UserId ^from \"./value.gene\") " &
      "(impl ValueEq for UserId " &
      "  (message equal [other : UserId] : Bool true))")
    var rejected = false
    try:
      discard newApplication(dir).loadFileModule(dir / "foreign.gene")
    except GeneError as error:
      rejected = true
      check "requires a canonical impl" in error.msg
    check rejected

suite "spec — semantic equality and hashing":
  test "strict error analysis keeps scalar equality pure and flags possible witnesses":
    check_eval("(mod checked ^errors_mode strict) " &
      "(fn scalar_eq [a : Int b : Int] : Bool ^errors [] (== a b)) " &
      "(scalar_eq 1 1)", "true")
    check_eval_error("(mod checked ^errors_mode strict) " &
      "(type CheckKey ^props {}) " &
      "(fn compare [a : CheckKey b : CheckKey] : Bool ^errors [] (== a b))",
      "error checking")

  test "custom witnesses apply recursively and to Set and general-map keys":
    check_eval("(type Token ^props {^n Int}) " &
      "(impl ValueEq for Token " &
      " (message equal [other : Token] : Bool true)) " &
      "(impl ValueHash for Token (message hash [] : Int 7)) " &
      "(let a #(Token ^n 1)) (let b #(Token ^n 2)) " &
      "(let eq ==) " &
      "[(== a b) (eq a b) (!= a b) (== [a] [b]) " &
      " (== {^item a} {^item b}) " &
      " (== ($hash a) ($hash b)) " &
      " (== ($hash #[a]) ($hash #[b])) " &
      " ($hash a) " &
      " ($set_size (Set a b)) ($set_has? (Set a) b) " &
      " ({{a : 1}} .get b) (== {{a : 1}} {{b : 1}})]",
      "[true true false true true true true 7 1 true 1 true]")

  test "unrelated nominal Types do not use each other's equality witness":
    check_eval("(type LeftKey ^props {}) (type RightKey ^props {}) " &
      "(impl ValueEq for LeftKey " &
      " (message equal [other : LeftKey] : Bool true)) " &
      "(impl ValueEq for RightKey " &
      " (message equal [other : RightKey] : Bool true)) " &
      "(== (LeftKey) (RightKey))", "false")

  test "a failed key callback leaves persistent map association unpublished":
    check_eval("(type FailingKey ^props {^n Int}) " &
      "(impl ValueEq for FailingKey " &
      " (message equal [other : FailingKey] : Bool " &
      "   (fail (RuntimeFault ^_msg \"boom\")))) " &
      "(impl ValueHash for FailingKey " &
      " (message hash [] : Int 1)) " &
      "(let a #(FailingKey ^n 1)) " &
      "(let b #(FailingKey ^n 2)) " &
      "(let values {{a : 1}}) " &
      "[(try (values .assoc b 2) catch RuntimeFault \"failed\") " &
      " ($map_size values)]", "[\"failed\" 1]")

  test "equality-only values and nested keys have no structural hash escape":
    let declaration = "(type EqOnly ^props {^n Int}) " &
      "(impl ValueEq for EqOnly " &
      " (message equal [other : EqOnly] : Bool true)) "
    check_eval_error(declaration & "($hash #(EqOnly ^n 1))",
      "ValueNotHashable")
    check_eval_error(declaration & "($hash #[#(EqOnly ^n 1)])",
      "ValueNotHashable")
    check_eval_error(declaration & "(Set #(EqOnly ^n 1))",
      "ValueNotHashable")
    check_eval(declaration &
      "(try ($hash #(EqOnly ^n 1)) catch ValueNotHashable $err/.message)",
      "\"EqOnly implements ValueEq without ValueHash\"")

  test "a witness cannot recursively compare or hash the same value":
    check_eval_error("(type LoopEq ^props {}) " &
      "(impl ValueEq for LoopEq " &
      " (message equal [other : LoopEq] : Bool (== self other))) " &
      "(let x (LoopEq)) (== x x)", "ValueOperationReentry")
    check_eval_error("(type LoopHash ^props {}) " &
      "(impl ValueEq for LoopHash " &
      " (message equal [other : LoopHash] : Bool true)) " &
      "(impl ValueHash for LoopHash " &
      " (message hash [] : Int ($hash self))) " &
      "($hash #(LoopHash))", "ValueOperationReentry")

  test "a key witness cannot reenter the same collection lookup":
    check_eval_error("(var held nil) " &
      "(type ReenterKey ^props {^n Int}) " &
      "(impl ValueEq for ReenterKey " &
      " (message equal [other : ReenterKey] : Bool " &
      "   ($set_has? held other))) " &
      "(impl ValueHash for ReenterKey " &
      " (message hash [] : Int 1)) " &
      "(let a #(ReenterKey ^n 1)) " &
      "(set held (Set a)) " &
      "($set_has? held #(ReenterKey ^n 2))",
      "ValueOperationReentry")

suite "spec — indexed value witnesses":
  let ringDecl = "(type Ring ^props {^items List}) " &
    "(impl ListLike for Ring " &
    " (message size [] : Int ($size self/items)) " &
    " (message get [index : Int] : Any self/items/%index)) " &
    "(impl MutableListLike for Ring " &
    " (message set [index : Int value : Any] : Any " &
    "   (set self/items/%index value)) " &
    " (message insert [index : Int value : Any] : Any nil) " &
    " (message delete [index : Int] : Any nil)) "

  test "paths, selector calls, and size use ListLike; set uses MutableListLike":
    check_eval(ringDecl &
      "(var r (Ring ^items [10 20 30])) " &
      "(var i 1.0) " &
      "(var before [r/0 (/1 r) r/-1 r/%i ($size r)]) " &
      "(var stored (set r/%i 99)) " &
      "[before stored r/1 r/items/1]",
      "[[10 20 30 20 3] 99 99 99]")
    check_eval(ringDecl &
      "(var r (Ring ^items [(quote (item ^n 1))])) " &
      "(set r/0/n 9) r/0/n", "9")

  test "huge and fractional reads are absent; invalid writes do not call set":
    check_eval(ringDecl &
      "(var r (Ring ^items [1 2])) " &
      "(var huge 18446744073709551616) " &
      "(var huge_float 1e300) " &
      "(var negative -18446744073709551616) " &
      "(var fractional 1.5) " &
      "[r/%huge r/%huge_float r/%fractional r/-3 r/%negative " &
      " (try (set r/%fractional 9) catch Fault \"bad\") r/items]",
      "[nil nil nil nil nil \"bad\" [1 2]]")
    check_eval("(type HugeIndex ^props {}) " &
      "(impl ListLike for HugeIndex " &
      " (message size [] : Int 18446744073709551617) " &
      " (message get [index : Int] : Any index)) " &
      "(let h (HugeIndex)) (let i 18446744073709551616) " &
      "[h/%i h/-1]",
      "[18446744073709551616 18446744073709551616]")

  test "read-only and immutable Nodes reject indexed writes":
    let readOnly = "(type Snapshot ^body [Int...]) " &
      "(impl ListLike for Snapshot " &
      " (message size [] : Int 1) " &
      " (message get [index : Int] : Any 42)) "
    check_eval(readOnly & "(let s (Snapshot 7)) [s/0 s/-1 ($size s)]",
      "[42 42 1]")
    check_eval_error(readOnly & "(var s (Snapshot 7)) (set s/0 9)",
      "MutableListLike is required to mutate Snapshot")
    check_eval_error(ringDecl &
      "(var r #(Ring ^items [1])) (set r/0 9)",
      "cannot mutate immutable Node")

  test "nil reaches the MutableListLike set callback as nil":
    check_eval(ringDecl &
      "(var r (Ring ^items [1])) (set r/0 nil) r/items/0", "nil")

  test "ListLike size must be a nonnegative Int":
    check_eval_error("(type BadSize ^props {}) " &
      "(impl ListLike for BadSize " &
      " (message size [] : Int -1) " &
      " (message get [index : Int] : Any 1)) " &
      "(var b (BadSize)) b/0", "ListLike:size must return a nonnegative Int")
    check_eval("(type Hole ^props {}) " &
      "(impl ListLike for Hole " &
      " (message size [] : Int 1) " &
      " (message get [index : Int] : Any nil)) " &
      "(var h (Hole)) h/0", "nil")

  test "a recursive indexed read raises instead of exhausting the VM stack":
    check_eval_error("(type LoopRead ^props {}) " &
      "(impl ListLike for LoopRead " &
      " (message size [] : Int 1) " &
      " (message get [index : Int] : Any self/%index)) " &
      "(var r (LoopRead)) r/0", "ValueOperationReentry")
    check_eval_error("(type AsyncIndex ^props {}) " &
      "(impl ListLike for AsyncIndex " &
      " (message size [] : Int (await (spawn 1))) " &
      " (message get [index : Int] : Any 1)) " &
      "(var r (AsyncIndex)) r/0",
      "cannot suspend or run the scheduler inside a value witness")

suite "spec — value ordering and stable sort":
  let rankedDecl = "(type Ranked ^props {^rank Int}) " &
    "(impl ValueOrder for Ranked " &
    " (message compare [other : Ranked] : Int " &
    "   (if (< self/rank other/rank) -1 " &
    "     else (if (> self/rank other/rank) 1 else 0)))) "

  test "numeric operators gain same-Type ValueOrder and built-in text order":
    check_eval(rankedDecl &
      "(let a (Ranked ^rank 1)) (let b (Ranked ^rank 2)) " &
      "[(< a b) (<= a b) (> b a) (>= b a) " &
      " ($order/compare a b) (< \"a\" \"b\") " &
      " ($order/compare ($date 2025 1 1) ($date 2026 1 1)) " &
      " ($order/compare ($duration 1) ($duration 2))]",
      "[true true true true -1 true -1 -1]")
    check_eval("[($order/compare \"a\" \"z\") ($order/compare \"z\" \"a\")]", "[-1 1]")

  test "ordering errors in a distinct application keep their Error identity in fibers":
    let app = newApplication()
    check run(compileSource("(scope (let task (spawn ^lane root " &
      " (try ($order/sort [1 2] ^compare (fn [a b] 2)) false " &
      "  catch OrderFault true))) (await task))"), newGlobalScope(app)).print() == "true"

  test "default sort is stable and sort_by evaluates each key once":
    check_eval("(import gene/order [sort]) (sort [3 1 2])", "[1 2 3]")
    check_eval("(import gene/order/[sort_by]) " &
      "(let rows [{^rank 2 ^name \"Ada\"} {^rank 1 ^name \"Bob\"} " &
      "           {^rank 2 ^name \"Cy\"}]) " &
      "(let sorted (sort_by rows /rank)) " &
      "[sorted/0/name sorted/1/name sorted/2/name]",
      "[\"Bob\" \"Ada\" \"Cy\"]")
    check_eval("(var calls 0) " &
      "(let rows [{^rank 2 ^id \"a\"} {^rank 1 ^id \"b\"} " &
      "           {^rank 2 ^id \"c\"}]) " &
      "(let sorted ($order/sort_by rows " &
      " (fn [row] (set calls (+ calls 1)) row/rank))) " &
      "[sorted/0/id sorted/1/id sorted/2/id calls rows/0/id]",
      "[\"b\" \"a\" \"c\" 3 \"a\"]")
    check_eval(rankedDecl &
      "(let rows [(Ranked ^rank 3) (Ranked ^rank 1) (Ranked ^rank 2)]) " &
      "(let sorted ($order/sort rows)) " &
      "[sorted/0/rank sorted/1/rank sorted/2/rank]", "[1 2 3]")

  test "an explicit comparator may choose descending order":
    check_eval("($order/sort [1 3 2] ^compare " &
      "(fn [a b] (if (< a b) 1 else (if (> a b) -1 else 0))))",
      "[3 2 1]")

  test "invalid comparator results and mixed default keys raise OrderFault":
    check_eval_error("($order/sort [1 2.0])", "OrderFault")
    check_eval_error("($order/sort [1 2] ^compare (fn [a b] true))",
      "comparator must return exactly -1, 0, or 1")
    check_eval_error("($order/sort [1] ^compare nil)", "Callable")
    check_eval_error("($order/sort_by [1] nil)", "Callable")
    check_eval_error("($order/compare 1 \"1\")", "OrderFault")
    check_eval_error("($order/sort (Set 1 2))", "expects a finite List")
    check_eval_error("(import $serde/[read_data]) " &
      "(let nanv (read_data \"(serde_v1 (serde_float \\\"nan\\\"))\")) " &
      "($order/sort [nanv 1.0])", "NaN has no default ordering")
    check_eval("(import $serde/[read_data]) " &
      "(let nanv (read_data \"(serde_v1 (serde_float \\\"nan\\\"))\")) " &
      "(< nanv 1.0)", "false")
    check_eval_error("(type BadOrder ^props {}) " &
      "(impl ValueOrder for BadOrder " &
      " (message compare [other : BadOrder] : Int 2)) " &
      "(< (BadOrder) (BadOrder))",
      "comparator must return exactly -1, 0, or 1")

  test "a comparator cannot suspend the scheduler":
    check_eval_error("($order/sort [2 1] ^compare " &
      "(fn [a b] (await (spawn 1)) 0))",
      "cannot suspend or run the scheduler inside a value witness")

suite "spec — gene/io qualified contracts":
  let fakeIoDecl = """
    (import $io/[AsyncReader AsyncWriter IoResource IoError IoBusy IoClosed])
    (type FakeReader ^props {^data Bytes ^offset Cell ^closed Cell})
    (impl AsyncReader for FakeReader
      (message read [max_bytes : Int] : (Task Bytes? Error)
        (if (self/closed .get)
          (fail (IoClosed ^_msg "closed" ^operation "read")))
        (if (< max_bytes 1)
          (fail (IoError ^_msg "read max_bytes must be positive"
                         ^operation "read")))
        (if (> max_bytes 1048576)
          (fail (IoError ^_msg "read max_bytes exceeds 1 MiB"
                         ^operation "read")))
        (spawn ^lane root
          (do
            (let offset (self/offset .get))
            (let left (- ($binary/size self/data) offset))
            (if (<= left 0)
              nil
            else
              (let n (if (< left max_bytes) left else max_bytes))
              (self/offset .set (+ offset n))
              ($binary/slice self/data offset n))))))
    (impl IoResource for FakeReader
      (message close [] : Nil (self/closed .set true) nil)
      (message wait_closed [] : (Task Nil Error) (spawn ^lane root nil)))
    (type FakeWriter ^props {^data Cell ^closed Cell})
    (impl AsyncWriter for FakeWriter
      (message write [data : Bytes] : (Task Int Error)
        (if (self/closed .get)
          (fail (IoClosed ^_msg "closed" ^operation "write")))
        (spawn ^lane root
          (do
            (let length ($binary/size data))
            (let n (if (> length 2) 2 else length))
            (self/data .set
              ($binary/concat [(self/data .get) ($binary/slice data 0 n)]))
            n)))
      (message flush [] : (Task Nil Error) (spawn ^lane root nil)))
    (impl IoResource for FakeWriter
      (message close [] : Nil (self/closed .set true) nil)
      (message wait_closed [] : (Task Nil Error) (spawn ^lane root nil)))
  """

  test "third-party adapters work without direct read or close messages":
    check_eval(fakeIoDecl & """
      (scope
        (let writer (FakeWriter ^data ($cell ($binary/from_str ""))
                                ^closed ($cell false)))
        (let count (await ($io/write_all writer ($binary/from_str "hello"))))
        (await (writer .AsyncWriter:flush))
        (let text ($binary/to_str (writer/data .get)))
        (writer .IoResource:close)
        (await (writer .IoResource:wait_closed))
        (await (writer .IoResource:wait_closed))
        [count text (try (writer .AsyncWriter:write ($binary/from_str "x"))
                         false catch IoClosed true)])
    """, "[5 \"hello\" true]")

  test "bounded copy borrows both endpoints and stops at its limit":
    check_eval(fakeIoDecl & """
      (scope
        (let reader (FakeReader ^data ($binary/from_str "abcdef")
                                ^offset ($cell 0) ^closed ($cell false)))
        (let writer (FakeWriter ^data ($cell ($binary/from_str ""))
                                ^closed ($cell false)))
        (let count (await ($io/copy reader writer ^limit 5 ^chunk_bytes 2)))
        [count ($binary/to_str (writer/data .get))
         (reader/closed .get) (writer/closed .get)
         (try (reader .read 1) false catch MessageFault true)
         (try ($io/copy reader writer ^limit -1) false
              catch IoError true)])
    """, "[5 \"abcde\" false false true true]")
    check_eval(fakeIoDecl & """
      (scope
        (let reader (FakeReader ^data ($binary/from_str "abc")
                                ^offset ($cell 0) ^closed ($cell false)))
        (let writer (FakeWriter ^data ($cell ($binary/from_str ""))
                                ^closed ($cell false)))
        (let count (await ($io/copy reader writer ^limit 99)))
        [count ($binary/to_str (writer/data .get))
         (await (reader .AsyncReader:read 1))])
    """, "[3 \"abc\" nil]")

  test "read size validation is synchronous and EOF Tasks remain fresh":
    check_eval(fakeIoDecl & """
      (let reader (FakeReader ^data ($binary/from_str "x")
                              ^offset ($cell 0) ^closed ($cell false)))
      [(try (reader .AsyncReader:read 0) false catch IoError true)
       (try (reader .AsyncReader:read 1048577) false catch IoError true)
       (await (reader .AsyncReader:read 1))
       (await (reader .AsyncReader:read 1))
       (await (reader .AsyncReader:read 1))]
    """, "[true true #B16#78 nil nil]")

  test "a stateful adapter rejects concurrent writes and waits for retirement":
    check_eval(fakeIoDecl & """
      (type BusyWriter ^props {^busy Cell ^closed Cell})
      (impl AsyncWriter for BusyWriter
        (message write [data : Bytes] : (Task Int Error)
          (if (self/closed .get)
            (fail (IoClosed ^_msg "closed" ^operation "write")))
          (if (self/busy .get)
            (fail (IoBusy ^_msg "busy" ^operation "write")))
          (self/busy .set true)
          (spawn ^lane root
            (try (do ($sleep 1) ($binary/size data))
              ensure (self/busy .set false))))
        (message flush [] : (Task Nil Error)
          (spawn ^lane root nil)))
      (impl IoResource for BusyWriter
        (message close [] : Nil (self/closed .set true) nil)
        (message wait_closed [] : (Task Nil Error)
          (spawn ^lane root
            (do (while (self/busy .get) ($sleep 0)) nil))))
      (let writer (BusyWriter ^busy ($cell false) ^closed ($cell false)))
      (let first (writer .AsyncWriter:write ($binary/from_str "x")))
      (let busy (try (writer .AsyncWriter:write ($binary/from_str "y"))
                     false catch IoBusy true))
      (writer .IoResource:close)
      (let closed (try (writer .AsyncWriter:write ($binary/from_str "z"))
                       false catch IoClosed true))
      (let retired (writer .IoResource:wait_closed))
      [busy closed (await first) (await retired) (writer/busy .get)]
    """, "[true true 1 nil false]")

  test "scope exit waits for an unawaited write_all Task":
    check_eval(fakeIoDecl & """
      (let writer (FakeWriter ^data ($cell ($binary/from_str ""))
                              ^closed ($cell false)))
      (scope ($io/write_all writer ($binary/from_str "abcd")) nil)
      ($binary/to_str (writer/data .get))
    """, "\"abcd\"")

  test "Application-root helper Tasks retire from diagnostics on completion":
    check_eval(fakeIoDecl & """
      (let writer (FakeWriter ^data ($cell ($binary/from_str ""))
                              ^closed ($cell false)))
      (let task ($io/write_all writer ($binary/from_str "abc")))
      (let before ($runtime/gc_stats))
      (let count (await task))
      (let after ($runtime/gc_stats))
      [(> before/io_root_tasks 0) count after/io_root_tasks]
    """, "[true 3 0]")

  test "zero-progress writers fail instead of looping forever":
    check_eval(fakeIoDecl & """
      (type StalledWriter ^props {})
      (impl AsyncWriter for StalledWriter
        (message write [data : Bytes] : (Task Int Error)
          (spawn ^lane root 0))
        (message flush [] : (Task Nil Error)
          (spawn ^lane root nil)))
      (impl IoResource for StalledWriter
        (message close [] : Nil nil)
        (message wait_closed [] : (Task Nil Error)
          (spawn ^lane root nil)))
      (try (await ($io/write_all (StalledWriter) ($binary/from_str "a")))
        catch IoError $err/.message)
    """, "\"writer made no progress\"")
    check_eval(fakeIoDecl & """
      (type StalledWriter ^props {})
      (impl AsyncWriter for StalledWriter
        (message write [data : Bytes] : (Task Int Error)
          (spawn ^lane root 0))
        (message flush [] : (Task Nil Error)
          (spawn ^lane root nil)))
      (impl IoResource for StalledWriter
        (message close [] : Nil nil)
        (message wait_closed [] : (Task Nil Error)
          (spawn ^lane root nil)))
      (await ($io/write_all (StalledWriter) ($binary/from_str "")))
    """, "0")

  test "copy rejects empty Bytes and invalid chunk options":
    check_eval(fakeIoDecl & """
      (type EmptyReader ^props {})
      (impl AsyncReader for EmptyReader
        (message read [max_bytes : Int] : (Task Bytes? Error)
          (spawn ^lane root ($binary/from_str ""))))
      (impl IoResource for EmptyReader
        (message close [] : Nil nil)
        (message wait_closed [] : (Task Nil Error)
          (spawn ^lane root nil)))
      (let writer (FakeWriter ^data ($cell ($binary/from_str ""))
                              ^closed ($cell false)))
      [(try (await ($io/copy (EmptyReader) writer ^limit 2))
         catch IoError $err/.message)
       (try ($io/copy (EmptyReader) writer ^limit 2 ^chunk_bytes 0)
         catch IoError $err/.message)]
    """, "[\"reader returned empty Bytes\" \"copy chunk_bytes must be positive\"]")

suite "spec — native I/O lifecycle adapter":
  test "I/O diagnostics follow the caller's Application":
    let firstScope = newGlobalScope(newApplication(getTempDir()))
    let secondScope = newGlobalScope(newApplication(getTempDir()))
    let resource = run(compileSource("($io/testing/new)"), firstScope)
    let firstStats = run(compileSource("($runtime/gc_stats)"), firstScope)
    let secondStats = run(compileSource("($runtime/gc_stats)"), secondScope)
    check firstStats.mapEntries["io_open_resources"].intVal == 1
    check secondStats.mapEntries["io_open_resources"].intVal == 0
    firstScope.define("resource", resource)
    discard run(compileSource("(let IoResource $io/IoResource) " &
      "(resource .IoResource:close)"), firstScope)

  test "read admission, busy direction, EOF, and repeatable close":
    check_eval("(import $io/[AsyncReader IoResource IoBusy]) " &
      "(let reader ($io/testing/new)) " &
      "(let first (reader .AsyncReader:read 3)) " &
      "(let busy (try (reader .AsyncReader:read 1) false " &
      "  catch IoBusy true)) " &
      "(let reserved ($runtime/gc_stats)) " &
      "($io/testing/complete_read reader ($binary/from_str \"ab\")) " &
      "(let data (await first)) " &
      "(let eof (reader .AsyncReader:read 2)) " &
      "($io/testing/complete_read reader nil) " &
      "(reader .IoResource:close) " &
      "[busy reserved/io_retained_bytes reserved/io_open_resources " &
      " ($binary/to_str data) " &
      " (await eof) (await (reader .IoResource:wait_closed)) " &
      " (await (reader .IoResource:wait_closed))]",
      "[true 3 1 \"ab\" nil nil nil]")

  test "close cancels the user Task but retains native bytes until completion":
    check_eval("(import $io/[AsyncWriter IoResource IoBusy]) " &
      "(let writer ($io/testing/new)) " &
      "(let operation (writer .AsyncWriter:write ($binary/from_str \"abc\"))) " &
      "(let busy (try (writer .AsyncWriter:flush) false catch IoBusy true)) " &
      "(writer .IoResource:close) " &
      "(let closing ($io/testing/state writer)) " &
      "(let before ($runtime/gc_stats)) " &
      "(let waiter (writer .IoResource:wait_closed)) " &
      "($io/testing/complete_write writer 2) " &
      "(let after ($runtime/gc_stats)) " &
      "[busy (match (operation .join) ^!exhaustive " &
      "         when TaskOutcome/cancelled true) " &
      " closing/phase before/io_cleanup_leases " &
      " after/io_cleanup_leases after/io_open_resources (await waiter) " &
      " ($binary/to_str ($io/testing/written writer))]",
      "[true true \"iopClosing\" 2 0 0 nil \"ab\"]")
    check_eval("(import $io/[AsyncReader IoResource]) " &
      "(let reader ($io/testing/new)) " &
      "(let operation (reader .AsyncReader:read 3)) " &
      "(reader .IoResource:close) " &
      "(let before ($runtime/gc_stats)) " &
      "($io/testing/complete_read reader ($binary/from_str \"a\")) " &
      "(let after ($runtime/gc_stats)) " &
      "[(match (operation .join) ^!exhaustive when TaskOutcome/cancelled true) " &
      " before/io_cleanup_leases after/io_cleanup_leases]",
      "[true 2 0]")

  test "close errors remain attached to every fresh wait_closed Task":
    check_eval("(import $io/[IoResource IoError]) " &
      "(let resource ($io/testing/new)) " &
      "($io/testing/fail_close resource \"injected close failure\") " &
      "(resource .IoResource:close) " &
      "[(try (await (resource .IoResource:wait_closed)) " &
      "   catch IoError $err/.message) " &
      " (try (await (resource .IoResource:wait_closed)) " &
      "   catch IoError $err/.message)]",
      "[\"injected close failure\" \"injected close failure\"]")
    check_eval("(import $io/[AsyncWriter IoResource IoError]) " &
      "(let resource ($io/testing/new)) " &
      "($io/testing/fail_close resource \"late close failure\") " &
      "(let operation (resource .AsyncWriter:write " &
      "  ($binary/from_str \"x\"))) " &
      "(resource .IoResource:close) " &
      "(let first (resource .IoResource:wait_closed)) " &
      "(let second (resource .IoResource:wait_closed)) " &
      "($io/testing/complete_write resource 1) " &
      "[(try (await first) catch IoError $err/.message) " &
      " (try (await second) catch IoError $err/.message) " &
      " (try (await (resource .IoResource:wait_closed)) " &
      "   catch IoError $err/.message)]",
      "[\"late close failure\" \"late close failure\" \"late close failure\"]")

  test "byte backpressure rejects before admission and close blocks new work":
    check_eval("(import $io/[AsyncWriter IoResource IoBackpressure IoClosed]) " &
      "(let resource ($io/testing/new ^max_bytes 2)) " &
      "(let blocked (try (resource .AsyncWriter:write " &
      "  ($binary/from_str \"abc\")) false catch IoBackpressure true)) " &
      "(let before ($runtime/gc_stats)) " &
      "(resource .IoResource:close) " &
      "[blocked before/io_retained_bytes " &
      " (try (resource .AsyncWriter:write ($binary/from_str \"x\")) " &
      "  false catch IoClosed true)]",
      "[true 0 true]")

  test "scope cleanup waits for a physically completed late write":
    check_eval("(import $io/[AsyncWriter IoResource]) " &
      "(let resource ($io/testing/new)) " &
      "(let release ($channel ^capacity 1)) " &
      "(spawn ^lane root (do (release .recv) " &
      "  ($io/testing/complete_write resource 2))) " &
      "(try (scope " &
      "  (let operation (resource .AsyncWriter:write " &
      "    ($binary/from_str \"abc\"))) " &
      "  (try (fail (RuntimeFault ^_msg \"stop\")) " &
      "    ensure (do (resource .IoResource:close) " &
      "               (release .send 1)))) " &
      " catch RuntimeFault nil) " &
      "(let after ($runtime/gc_stats)) " &
      "(let state ($io/testing/state resource)) " &
      "[after/io_cleanup_leases state/phase " &
      " ($binary/to_str ($io/testing/written resource))]",
      "[0 \"iopClosed\" \"ab\"]")

suite "spec — stdlib namespaces from stdlib plan":
  test "parse incomplete status is inert and distinguishes malformed input":
    check_eval("[($parse/incomplete? \"(+ 1\") ($parse/incomplete? \"(+ 1 2)\") " &
      " ($parse/incomplete? \")\") ($parse/incomplete? \"\\\"open\")]", "[true false false true]")
  test "io/flush_stdout is available to streaming CLIs":
    check_eval("($io/flush_stdout)", "nil")
  test "gene/stream, gene/node, and gene/parse resolve as namespace imports":
    check_eval("(import gene/stream/[to_stream map into]) " &
               "((to_stream [1 2 3]) .map (fn [x] (* x x)) ; .into [])",
               "[1 4 9]")
    check_eval("(import gene/stream/[to_stream each]) " &
               "(var sum ($cell 0)) " &
               "(each (to_stream [1 2 3]) (fn [x] " &
               "  (sum .update (fn [s] (+ s x))))) " &
               "(sum .get)",
               "6")
    check_eval("(import gene/node/[head]) (head (quote (a 1)))", "a")
    check_eval("(import gene/parse/[parse_int]) (parse_int \" 42 \")", "42")
    check_eval("(import gene/parse/[parse_int ParseError]) " &
               "(try (parse_int \"4x\") catch ParseError -1)",
               "-1")
    # `gene/parse/format` was removed: canonical formatting is a tool surface
    # (the separately built `gene-fmt`), not a runtime one.

  test "str module covers join/split/trim/lower and predicates":
    check_eval("(import $str/[join]) (join [\"a\" \"b\"] \"-\")", "\"a-b\"")
    # D6: `join` is a function, not a List message — call it, don't send it.
    check_eval("(import $str/[join]) (join [\"a\" \"b\"] \"\")", "\"ab\"")
    check_eval("(import $str/[split]) (split \"a,b,,c\" \",\")",
               "[\"a\" \"b\" \"\" \"c\"]")
    check_eval("(import $str/[trim lower]) (lower (trim \"  MiXeD  \"))",
               "\"mixed\"")
    check_eval("(import $str/[starts_with? ends_with? contains?]) " &
               "[(starts_with? \"hello\" \"he\") (ends_with? \"hello\" \"lo\") " &
               " (contains? \"hello\" \"xyz\")]",
               "[true true false]")
    check_eval("(import $str/[byte_size]) (byte_size \"Aé\")", "3")
    check_eval("(import $str/[slice_bytes]) (slice_bytes \"AéZ\" 1 2)",
               "\"é\"")
    check_eval("(import $str/[slice_bytes]) (slice_bytes \"AéZ\" 0 2)",
               "\"A\"")
    expect GeneError:
      discard run(compileSource(
        "(import $str/[slice_bytes]) (slice_bytes \"AéZ\" 2 2)"),
        newGlobalScope())

  test "html/escape neutralizes markup and quote characters":
    check_eval("(import $html/[escape]) " &
               "(escape \"<a b=\\\"x\\\">&'\")",
               "\"&lt;a b=&quot;x&quot;&gt;&amp;&#39;\"")

  test "url module encodes, decodes, and parses queries":
    check_eval("(import $url/[encode_component]) (encode_component \"a b&c\")",
               "\"a%20b%26c\"")
    check_eval("(import $url/[decode_component]) (decode_component \"a%20b\")",
               "\"a b\"")
    check_eval("(import $url/[parse_query]) " &
               "(parse_query \"text=hello+world&x=%2F\")",
               "{^text \"hello world\" ^x \"/\"}")
    check_eval("(import $url/[format_query]) " &
               "(format_query {^a \"1\" ^b \"x y\"})",
               "\"a=1&b=x%20y\"")
    check_eval("(import $url/[decode_component UrlError]) " &
               "(try (decode_component \"a%zz\") " &
               "catch UrlError \"bad\")",
               "\"bad\"")

  test "response helpers build typed Response nodes":
    check_eval("(import $net/http/[text]) (import gene/node/[body]) " &
               "(var r (text \"hi\")) " &
               "[r/status r/headers/content-type (body r)]",
               "[200 \"text/plain; charset=utf-8\" [\"hi\"]]")
    check_eval("(import $net/http/[json]) (var r (json \"{}\")) " &
               "r/headers/content-type",
               "\"application/json\"")
    check_eval("(import $net/http/[redirect]) (var r (redirect \"/x\")) " &
               "[r/status r/headers/location]",
               "[302 \"/x\"]")
    check_eval("(import $net/http/[not_found]) (var r (not_found)) r/status",
               "404")

  test "Server and Response types construct with typed props":
    check_eval("(import $net/http/[Server]) " &
               "(var s (Server ^host \"127.0.0.1\" ^port 8088)) " &
               "[s/host s/port]",
               "[\"127.0.0.1\" 8088]")
    check_eval("(import $net/http/[Response]) " &
               "(var r (Response ^status 201)) r/status",
               "201")

  test "serve validates its Server argument":
    check_eval("(import $net/http/[serve HttpError]) " &
               "(try (serve nil (fn [q] q)) " &
               "catch HttpError \"bad server\")",
               "\"bad server\"")

  test "client entry points are importable":
    check_eval("(import $net/http_client/[request stream HttpClientError]) " &
               "true",
               "true")

suite "spec — net/http_client native client contract":
  test "client rejects non-http URL schemes before starting work":
    check_eval("(import $net/http_client/[request HttpClientError]) " &
               "(try (request ^url \"file:///etc/passwd\") false " &
               " catch HttpClientError " &
               "   ($str/contains? $err/.message \"http:// or https://\"))",
               "true")

  test "setup errors carry ^kind so fallbacks match only unavailability":
    # Usage mistakes (bad args/authority) are ^kind "usage" and must not be
    # confused with libcurl load failures (^kind "unavailable"): the agent's
    # curl(1) fallback catches only the latter.
    check_eval("(import $net/http_client/[request HttpClientError]) " &
               "(try (request ^url \"file:///x\") false " &
               " catch HttpClientError (== $err/kind \"usage\"))",
               "true")
    check_eval("(import $net/http_client/[request HttpClientError]) " &
               "(try (request ^url \"file:///x\") false " &
               " catch HttpClientError " &
               "   (if (== $err/kind \"unavailable\") \"fallback\" else \"surfaced\"))",
               geneString("surfaced"))

# Disabled here because spec_runner inherits its caller's terminal: the assertion
# passes under captured CI output but opens curses when run directly from a TTY.
# Non-TTY rejection and terminal restoration are covered by the CLI PTY tests.
# suite "spec — public curses terminal contract":
#   test "owned Screen API is importable and non-TTY open is typed":
#     check_eval("(import $curses/[open close dimensions draw read_input " &
#                "refresh_input escape_pressed? next_event Screen CursesError]) " &
#                "(try (open) false " &
#                " catch CursesError ($str/contains? $err/.message \"TTY\"))",
#                "true")

suite "spec — structured logging contract":
  test "Logger API is importable and eager/lazy evaluation is explicit":
    check_eval("(import $log/[Logger LogLevel new_logger log_debug]) " &
               "(var logger (new_logger \"app/spec\" ^payload {^x 1})) " &
               "(var eager ($cell false)) (var lazy ($cell false)) " &
               "(logger .info (do (eager .set true) \"eager\")) " &
               "(log_debug logger (do (lazy .set true) \"lazy\")) " &
               "(fn accepts [x : Logger] (x .enabled? LogLevel/warn)) " &
               "[(eager .get) (lazy .get) (accepts logger)]",
               "[true false true]")

  test "built-in namespace macros support selection aliases":
    check_eval("(import $log/[new_logger log_debug:diagnostic]) " &
               "(var logger (new_logger \"app/spec\")) " &
               "(var touched ($cell false)) " &
               "(diagnostic logger (do (touched .set true) \"x\")) " &
               "(touched .get)",
               "false")

  test "a lazy logging macro carries its LogLevel dependency":
    check_eval("(import $log/[new_logger]) " &
               "(var logger (new_logger \"app/spec\")) " &
               "(import $log/[log_debug]) " &
               "(var touched ($cell false)) " &
               "(log_debug logger (do (touched .set true) \"x\")) " &
               "(touched .get)",
               "false")

  test "logging payload rejects process-bound values":
    check_eval("(import $log/[new_logger]) " &
               "(try (new_logger \"app/spec\" ^payload {^bad ($cell 1)}) " &
               "  false catch Fault true)",
               "true")

  test "logging payload reserves event envelope keys":
    check_eval("(import $log/[new_logger]) " &
               "(try (new_logger \"app/spec\" ^payload {^message \"fake\"}) " &
               "  false catch Fault true)",
               "true")

suite "spec — db protocol from stdlib plan":
  test "sqlite backend covers CRUD, typed params, and typed rows":
    check_eval("(import $db/sqlite/[open Db]) (var c (open \":memory:\")) " &
               "(c .Db:exec \"create table t (id integer primary key, x text, f float, b integer)\") " &
               "(c .Db:execute \"insert into t(x, f, b) values (?, ?, ?)\" \"a\" 1.5 true) " &
               "(c .Db:query \"select * from t\")",
               "[{^id 1 ^x \"a\" ^f 1.5 ^b 1}]")
    check_eval("(import $db/sqlite/[open Db]) (var c (open \":memory:\")) " &
               "(c .Db:exec \"create table t (x text)\") " &
               "(c .Db:query_one \"select * from t where x = ?\" \"missing\")",
               "nil")
    check_eval("(import $db/sqlite/[open Db DbError]) " &
               "(var c (open \":memory:\")) " &
               "(try (c .Db:query \"select * from missing\") " &
               "catch DbError \"caught\")",
               "\"caught\"")

  test "sqlite transactions roll back on recoverable failure":
    check_eval("(import $db/sqlite/[open Db]) (var c (open \":memory:\")) " &
               "(c .Db:exec \"create table t (x text)\") " &
               "(try (c .Db:transaction (fn [d] " &
               "  (d .Db:execute \"insert into t(x) values (?)\" \"doomed\") " &
               "  (fail \"abort\"))) catch Error nil) " &
               "(c .Db:transaction (fn [d] " &
               "  (d .Db:execute \"insert into t(x) values (?)\" \"kept\"))) " &
               "(c .Db:query \"select x from t\")",
               "[{^x \"kept\"}]")

  test "connections close explicitly and reject further use":
    check_eval("(import $db/sqlite/[open Db DbError]) " &
               "(var c (open \":memory:\")) " &
               "(var before (c .Db:closed?)) (c .Db:close) " &
               "[before (c .Db:closed?) " &
               " (try (c .Db:query \"select 1\") " &
               " catch DbError \"rejected\")]",
               "[false true \"rejected\"]")

  test "sqlite and postgres share one Db protocol":
    check_eval("(import $db/[Db]) " &
               "[(same? Db ($db/sqlite .lookup \"Db\")) " &
               " (same? Db ($db/postgres .lookup \"Db\")) " &
               " ($present? ($db/postgres .lookup \"open\"))]",
               "[true true true]")

suite "spec — store persistence protocol":
  test "crypto sha256 matches the standard known vector":
    check_eval("(import $crypto/[sha256]) (sha256 \"abc\")",
               "\"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad\"")

  test "crypto sha256 hashes raw Bytes including NUL and non-UTF8 octets":
    check_eval("($crypto/sha256 ($binary/from_list [0 255 128 97]))",
               "\"79301df919df82d717f591339d85235fb8bb8683b2c74680306959327d4a4464\"")

  test "crypto random_hex returns the requested number of random bytes":
    check_eval("(import $crypto/[random_hex]) " &
               "(import $str/[byte_size]) " &
               "(byte_size (random_hex 16))", "32")
    check_eval("(import $crypto/[random_hex]) " &
      "(try (random_hex 0) catch Fault $err/.message)",
      "\"crypto/random_hex byte count must be between 1 and 1024\"")

  test "crypto secure_equal? compares credentials without an early-exit API":
    check_eval("(import $crypto/[secure_equal?]) " &
      "[(secure_equal? \"secret\" \"secret\") " &
      " (secure_equal? \"secret\" \"secrex\") " &
      " (secure_equal? \"secret\" \"short\")]", "[true false false]")

  test "sqlite store round-trips data records and missing/default semantics":
    check_eval("(import $db/sqlite/[open]) " &
               "(import $store/sqlite/[open:store-open Store StoreError]) " &
               "(var db (open \":memory:\")) " &
               "(var s (store-open db)) " &
               "(s .Store:put \"a\" {^x 1}) " &
               "(s .Store:put \"void\" nil) " &
               "[(s .Store:get \"a\") " &
               " (s .Store:get \"void\") " &
               " (s .Store:has? \"a\") " &
               " (s .Store:has? \"missing\") " &
               " (s .Store:get \"missing\" ^default \"fallback\") " &
               " (try (s .Store:get \"missing\") catch StoreError $err/kind)]",
               "[{^x 1} nil true false \"fallback\" missing]")

  test "sqlite store supports full mode refs, keys, delete, clear, and close":
    check_eval("(import $db/sqlite/[open]) " &
               "(import $store/sqlite/[open:store-open Store StoreError]) " &
               "(var db (open \":memory:\")) " &
               "(var s (store-open db)) " &
               "(s .Store:put \"fn\" gene/str/join ^mode \"full\") " &
               "(s .Store:put \"n\" 1) " &
               "(var got (s .Store:get \"fn\" ^mode \"full\")) " &
               "(var before (s .Store:keys)) " &
               "(s .Store:delete \"n\") " &
               "(var after-delete [(s .Store:has? \"n\") (s .Store:keys)]) " &
               "(s .Store:clear) " &
               "(var after-clear (s .Store:keys)) " &
               "(s .Store:close) " &
               "[(same? got gene/str/join) before after-delete after-clear " &
               " (try (s .Store:keys) catch StoreError $err/kind)]",
               "[true [\"fn\" \"n\"] [false [\"fn\"]] [] closed]")

  test "filesystem store uses encoded keys and ignores junk files":
    let dir = getTempDir() / "gene-store-fs-spec"
    if dirExists(dir):
      removeDir(dir)
    createDir(dir)
    writeFile(dir / "junk.tmp", "not a record")
    check_eval_at("(import $store/fs/[open:store-open Store StoreError]) " &
               "(var s (store-open ^root " & geneString(dir) & ")) " &
               "(s .Store:put \"session:tg/42\" {^x 1}) " &
               "[(s .Store:get \"session:tg/42\") " &
               " (s .Store:keys) " &
               " (try (s .Store:put \"\" 1) catch StoreError $err/kind)]",
               "[{^x 1} [\"session:tg/42\"] invalid_key]", dir)

  test "filesystem atomic text replacement publishes the last write":
    let dir = getTempDir() / "gene-fs-atomic-text-spec"
    if dirExists(dir):
      removeDir(dir)
    createDir(dir)
    let path = dir / "module.gene"
    check_eval_at("(import $fs/[write_text_atomic read_text]) " &
               "(write_text_atomic " & geneString(path) & " \"first\") " &
               "(write_text_atomic " & geneString(path) & " \"second\") " &
               "(read_text " & geneString(path) & ")",
               "\"second\"", dir)

  test "filesystem atomic text ^owner_only restricts the published file":
    let dir = getTempDir() / "gene-fs-atomic-owner-spec"
    if dirExists(dir):
      removeDir(dir)
    createDir(dir)
    let path = dir / "secret.txt"
    writeFile(path, "old")
    setFilePermissions(path, {fpUserRead, fpUserWrite, fpGroupRead, fpOthersRead})
    check_eval_at("(import $fs/[write_text_atomic read_text]) " &
               "(write_text_atomic " & geneString(path) & " \"s3cret\" ^^owner_only) " &
               "(read_text " & geneString(path) & ")",
               "\"s3cret\"", dir)
    check getFilePermissions(path) == {fpUserRead, fpUserWrite}
    check_eval_at("(import $fs/[write_text_atomic]) " &
               "(try (write_text_atomic " & geneString(path) & " \"x\" ^owner_only 1) " &
               " catch Fault \"rejected\")",
               "\"rejected\"", dir)

  test "filesystem writes create missing parent directories unless ^parents is false":
    let dir = getTempDir() / "gene-fs-parents-spec"
    if dirExists(dir):
      removeDir(dir)
    createDir(dir)
    let deep = dir / "a" / "b" / "c.txt"
    check_eval_at("(import $fs/[write_text read_text]) " &
               "(write_text " & geneString(deep) & " \"made\") " &
               "(read_text " & geneString(deep) & ")",
               "\"made\"", dir)
    let atomic = dir / "x" / "y" / "z.txt"
    check_eval_at("(import $fs/[write_text_atomic read_text]) " &
               "(write_text_atomic " & geneString(atomic) & " \"atomic\") " &
               "(read_text " & geneString(atomic) & ")",
               "\"atomic\"", dir)
    let bytes = dir / "p" / "q.bin"
    check_eval_at("(import $fs/[write_bytes read_bytes]) " &
               "(write_bytes " & geneString(bytes) & " ($binary/from_str \"raw\")) " &
               "($binary/to_str (read_bytes " & geneString(bytes) & "))",
               "\"raw\"", dir)
    let off = dir / "off" / "f.txt"
    check_eval_at("(import $fs/[write_text]) " &
               "(try (write_text " & geneString(off) & " \"no\" ^parents false) " &
               " catch Error \"refused\")",
               "\"refused\"", dir)
    check not dirExists(dir / "off")
    check_eval_at("(import $fs/[write_text_atomic]) " &
               "(try (write_text_atomic " & geneString(off) & " \"no\" ^parents false) " &
               " catch Error \"refused\")",
               "\"refused\"", dir)
    check not dirExists(dir / "off")
    check_eval_at("(import $fs/[write_text]) " &
               "(try (write_text " & geneString(dir / "w.txt") & " \"x\" ^parents 1) " &
               " catch Fault \"rejected\")",
               "\"rejected\"", dir)
    check_eval_at("(import $fs/[write_text]) " &
               "(try (write_text " & geneString(dir / "w.txt") & " \"x\" ^other true) " &
               " catch Fault \"rejected\")",
               "\"rejected\"", dir)
    # A parent that is a file cannot be made into a directory.
    writeFile(dir / "plain", "file")
    check_eval_at("(import $fs/[write_text]) " &
               "(try (write_text " & geneString(dir / "plain" / "f.txt") & " \"x\") " &
               " catch Error \"refused\")",
               "\"refused\"", dir)
    # The async write makes the directories too, and fails its task when it cannot.
    let async_path = dir / "async" / "t.txt"
    check_eval_at("(import $fs/[write_text_async read_text]) " &
               "(await (write_text_async " & geneString(async_path) & " \"later\")) " &
               "(read_text " & geneString(async_path) & ")",
               "\"later\"", dir)
    check_eval_at("(import $fs/[write_text_async]) " &
               "(try (await (write_text_async " & geneString(dir / "async_off" / "t.txt") &
               " \"x\" ^parents false)) catch Error \"refused\")",
               "\"refused\"", dir)

  test "sqlite checkpoints publish one hash-validated generation atomically":
    check_eval("(import $db/sqlite/[open]) " &
               "(import $store/sqlite/[open:store-open Store]) " &
               "(var db (open \":memory:\")) " &
               "(var s (store-open db)) " &
               "(s .Store:checkpoint 1 {^session {^schema 1 ^data {^x 1}}}) " &
               "(s .Store:checkpoint 2 {^session {^schema 1 ^data {^x 2}} " &
               "                   ^events {^schema 1 ^data [\"ok\"]}}) " &
               "(var loaded (s .Store:load_checkpoint)) " &
               "[loaded/generation loaded/schema " &
               " loaded/records/session/data/x loaded/records/events/data]",
               "[2 1 2 [\"ok\"]]")

  test "checkpoint generations are exclusive CAS claims":
    check_eval("(import $db/sqlite/[open]) " &
               "(import $store/sqlite/[open:store_open Store StoreError]) " &
               "(var db (open \":memory:\")) " &
               "(var s (store_open db)) " &
               "(s .Store:checkpoint 1 {^state {^winner 1}}) " &
               "(var conflict " &
               "  (try (s .Store:checkpoint 1 {^state {^winner 2}}) " &
               "   catch StoreError $err/kind)) " &
               "(var loaded (s .Store:load_checkpoint)) " &
               "[conflict loaded/records/state/winner]",
               "[conflict 1]")

    let dir = getTempDir() / "gene-store-fs-exclusive-checkpoint-spec"
    if dirExists(dir):
      removeDir(dir)
    createDir(dir)
    check_eval_at("(import $store/fs/[open:store_open Store StoreError]) " &
               "(var first (store_open ^root " & geneString(dir) & ")) " &
               "(var stale (store_open ^root " & geneString(dir) & ")) " &
               "(first .Store:checkpoint 1 {^state {^winner 1}}) " &
               "(var conflict " &
               "  (try (stale .Store:checkpoint 1 {^state {^winner 2}}) " &
               "   catch StoreError $err/kind)) " &
               "(var loaded (stale .Store:load_checkpoint)) " &
               "[conflict loaded/records/state/winner]",
               "[conflict 1]", dir)

  test "a retained-out stale generation cannot roll CURRENT backward":
    check_eval("(import $db/sqlite/[open]) " &
               "(import $store/sqlite/[open:store_open Store StoreError]) " &
               "(var db (open \":memory:\")) " &
               "(var s (store_open db)) " &
               "(var n 1) " &
               "(while (<= n 5) " &
               "  (s .Store:checkpoint n {^state {^winner n}}) " &
               "  (set n (+ n 1))) " &
               "(var conflict " &
               "  (try (s .Store:checkpoint 1 {^state {^winner 99}}) " &
               "   catch StoreError $err/kind)) " &
               "(var loaded (s .Store:load_checkpoint)) " &
               "[conflict loaded/generation loaded/records/state/winner]",
               "[conflict 5 5]")

    let staleDir = getTempDir() / "gene-store-fs-stale-generation-spec"
    if dirExists(staleDir):
      removeDir(staleDir)
    createDir(staleDir)
    check_eval_at("(import $store/fs/[open:store_open Store StoreError]) " &
               "(var s (store_open ^root " & geneString(staleDir) & ")) " &
               "(var n 1) " &
               "(while (<= n 5) " &
               "  (s .Store:checkpoint n {^state {^winner n}}) " &
               "  (set n (+ n 1))) " &
               "(var conflict " &
               "  (try (s .Store:checkpoint 1 {^state {^winner 99}}) " &
               "   catch StoreError $err/kind)) " &
               "(var loaded (s .Store:load_checkpoint)) " &
               "[conflict loaded/generation loaded/records/state/winner]",
               "[conflict 5 5]", staleDir)

  test "sqlite store files are owner-only":
    when defined(posix):
      let path = getTempDir() / "gene-store-owner-only-spec.sqlite"
      for suffix in ["", "-wal", "-shm", "-journal"]:
        if fileExists(path & suffix): removeFile(path & suffix)
      check_eval_at("(import $db/sqlite/[open Db]) " &
                 "(import $store/sqlite/[open:store-open Store]) " &
                 "(var db (open " & geneString(path) & ")) " &
                 "(var s (store-open db)) " &
                 "(s .Store:checkpoint 1 {^session {^schema 1 ^data {^x 1}}}) " &
                 "(s .Store:close) (db .Db:close) true",
                 "true", parentDir(path))
      check getFilePermissions(path) == {fpUserRead, fpUserWrite}

  test "file sqlite persists through the filesystem provider without sidecars":
    let path = getTempDir() / "gene-provider-backed-sqlite-spec.sqlite"
    for suffix in ["", "-wal", "-shm", "-journal"]:
      if fileExists(path & suffix):
        removeFile(path & suffix)
    defer:
      for suffix in ["", "-wal", "-shm", "-journal"]:
        if fileExists(path & suffix):
          removeFile(path & suffix)
    check_eval_at("(import $db/sqlite/[open Db]) " &
               "(var first (open " & geneString(path) & ")) " &
               "(first .Db:exec \"create table t (x integer)\") " &
               "(first .Db:execute \"insert into t(x) values (?)\" 7) " &
               "(first .Db:close) " &
               "(var second (open " & geneString(path) & ")) " &
               "(var row (second .Db:query_one \"select x from t\")) " &
               "(second .Db:close) row/x",
               "7", parentDir(path))
    check fileExists(path)
    for suffix in ["-wal", "-shm", "-journal"]:
      check not fileExists(path & suffix)

  test "sqlite open_file commits incrementally, rolls back, and reopens":
    # The disk-backed connection: SQLite's pager owns the file, so a commit
    # changes pages in place (the inode survives) instead of publishing a new
    # image, a rollback leaves nothing behind, and a second process sees the
    # committed rows. Files, including WAL sidecars, stay owner-only.
    let path = getTempDir() / "gene-sqlite-open-file-spec.sqlite"
    for suffix in ["", "-wal", "-shm", "-journal"]:
      if fileExists(path & suffix): removeFile(path & suffix)
    defer:
      for suffix in ["", "-wal", "-shm", "-journal"]:
        if fileExists(path & suffix): removeFile(path & suffix)
    check_eval_at("(import $db/sqlite/[open_file DbError]) " &
                  "(try (open_file " & geneString(path) & ") " &
                  "catch DbError \"refused\")",
                  "\"refused\"", parentDir(path))
    check not fileExists(path)
    check_eval_at("""
      (import $db/sqlite/[open_file Db])
      (let db (open_file """ & geneString(path) & """ ^^create))
      (let mode (db .Db:query_one "pragma journal_mode=wal"))
      (db .Db:exec "pragma synchronous=full")
      (db .Db:exec "create table t (x integer)")
      (db .Db:exec "begin")
      (db .Db:execute "insert into t values (?)" 7)
      (db .Db:exec "commit")
      (db .Db:exec "begin")
      (db .Db:execute "insert into t values (?)" 8)
      (db .Db:exec "rollback")
      (db .Db:transaction (fn [tx] (tx .Db:execute "insert into t values (?)" 9)))
      (let rows (db .Db:query "select x from t order by x"))
      [mode/journal_mode db/storage rows/.size rows/0/x rows/1/x]
    """, "[\"wal\" \"file\" 2 7 9]", parentDir(path))
    when defined(posix):
      check getFilePermissions(path) == {fpUserRead, fpUserWrite}
      for suffix in ["-wal", "-shm"]:
        if fileExists(path & suffix):
          check getFilePermissions(path & suffix) == {fpUserRead, fpUserWrite}
    let inodeBefore = getFileInfo(path).id.file
    check_eval_at("""
      (import $db/sqlite/[open_file Db])
      (let db (open_file """ & geneString(path) & """))
      (db .Db:execute "insert into t values (?)" 10)
      (let n (db .Db:query_one "select count(*) as n from t"))
      (db .Db:close)
      n/n
    """, "3", parentDir(path))
    check getFileInfo(path).id.file == inodeBefore


    # Miclone commits its block batch through a separate Db:exec call and then
    # stays alive serving clients. Closing the writer would hide a lost commit.
    for entry in ["exec", "execute", "query", "query_one"]:
      let path = getTempDir() / ("gene-sqlite-commit-" & entry & ".sqlite")
      if fileExists(path): removeFile(path)
      defer:
        if fileExists(path): removeFile(path)
      check_eval_at("""
        (import $db/sqlite/[open Db])
        (let path """ & geneString(path) & """)
        (let db (open path))
        (db .Db:exec "create table t (x integer)")
        (db .Db:exec "begin")
        (db .Db:execute "insert into t values (?)" 7)
        (let before (open path))
        (before .Db:exec "begin")
        (let uncommitted (before .Db:query_one "select count(*) as n from t"))
        (db .Db:""" & entry & """ "commit")
        (let after (open path))
        (let committed (after .Db:query_one "select count(*) as n from t"))
        # Closing an older reader must not replace the newly committed image.
        (before .Db:exec "commit")
        (before .Db:close)
        (let reopened (open path))
        (let kept (reopened .Db:query_one "select count(*) as n from t"))
        (reopened .Db:close)
        (after .Db:close)
        (db .Db:close)
        [uncommitted/n committed/n kept/n]
      """, "[0 1 1]", parentDir(path))

  test "sqlite close rolls back unfinished writes without publishing them":
    let path = getTempDir() / "gene-sqlite-close-rollback.sqlite"
    if fileExists(path): removeFile(path)
    defer:
      if fileExists(path): removeFile(path)
    check_eval_at("""
      (import $db/sqlite/[open Db])
      (let path """ & geneString(path) & """)
      (let db (open path))
      (db .Db:exec "create table t (x integer); insert into t values (7)")
      (db .Db:exec "begin; insert into t values (8)")
      (db .Db:close)
      (let reader (open path))
      (let rows (reader .Db:query "select x from t order by x"))
      (reader .Db:close)
      rows
    """, "[{^x 7}]", parentDir(path))

  test "sqlite publishes an outer savepoint release but not an inner release":
    let path = getTempDir() / "gene-sqlite-savepoint-commit.sqlite"
    if fileExists(path): removeFile(path)
    defer:
      if fileExists(path): removeFile(path)
    check_eval_at("""
      (import $db/sqlite/[open Db])
      (let path """ & geneString(path) & """)
      (let db (open path))
      (db .Db:exec "create table t (x integer)")
      (db .Db:exec "savepoint outer_tx; savepoint inner_tx; insert into t values (7)")
      (db .Db:exec "release inner_tx")
      (let before (open path))
      (let hidden (before .Db:query_one "select count(*) as n from t"))
      (before .Db:close)
      (db .Db:execute "release outer_tx")
      (let after (open path))
      (let committed (after .Db:query_one "select x from t"))
      (after .Db:close)
      (db .Db:close)
      [hidden/n committed/x]
    """, "[0 7]", parentDir(path))

  test "sqlite scripts publish each commit before later statements or errors":
    let path = getTempDir() / "gene-sqlite-script-commit.sqlite"
    if fileExists(path): removeFile(path)
    defer:
      if fileExists(path): removeFile(path)
    check_eval_at("""
      (import $db/sqlite/[open Db DbError])
      (let path """ & geneString(path) & """)
      (let db (open path))
      (db .Db:exec "create table t (x integer)")
      (let failed (try
        (db .Db:exec "insert into t values (1); invalid_sql")
        false
        catch DbError true))
      (let first (open path))
      (let saved (first .Db:query_one "select count(*) as n from t"))
      (first .Db:close)
      (db .Db:exec "begin; insert into t values (2); commit; begin; insert into t values (3)")
      (let second (open path))
      (let committed (second .Db:query "select x from t order by x"))
      (second .Db:close)
      (db .Db:exec "rollback")
      (db .Db:close)
      [failed saved/n committed]
    """, "[true 1 [{^x 1} {^x 2}]]", parentDir(path))

  test "sqlite preserves committed partial writes when OR FAIL raises":
    for entry in ["exec", "execute", "query", "query_one"]:
      let path = getTempDir() / ("gene-sqlite-partial-" & entry & ".sqlite")
      if fileExists(path): removeFile(path)
      defer:
        if fileExists(path): removeFile(path)
      check_eval_at("""
        (import $db/sqlite/[open Db DbError])
        (let path """ & geneString(path) & """)
        (let db (open path))
        (db .Db:exec "create table t (x integer primary key); insert into t values (1)")
        (let failed (try
          (db .Db:""" & entry & """ "insert or fail into t values (2), (1), (3)")
          false
          catch DbError true))
        (let reader (open path))
        (let rows (reader .Db:query "select x from t order by x"))
        (reader .Db:close)
        (db .Db:close)
        [failed rows]
      """, "[true [{^x 1} {^x 2}]]", parentDir(path))

  test "filesystem checkpoints fall back from a corrupt newest generation":
    let dir = getTempDir() / "gene-store-fs-checkpoint-spec"
    if dirExists(dir):
      removeDir(dir)
    createDir(dir)
    check_eval_at("(import $store/fs/[open:store-open Store]) " &
               "(var s (store-open ^root " & geneString(dir) & ")) " &
               "(s .Store:checkpoint 1 {^session {^schema 1 ^data {^x 1}}}) " &
               "(s .Store:checkpoint 2 {^session {^schema 1 ^data {^x 2}}}) " &
               "(var loaded (s .Store:load_checkpoint)) " &
               "[loaded/generation loaded/records/session/data/x]",
               "[2 2]", dir)
    let newest = dir / "generations" / "00000000000000000002" /
                 "session.gene"
    writeFile(newest, "corrupt")
    check_eval_at("(import $store/fs/[open:store-open Store]) " &
               "(var s (store-open ^root " & geneString(dir) & ")) " &
               "(var loaded (s .Store:load_checkpoint)) " &
               "[loaded/generation loaded/records/session/data/x]",
               "[1 1]", dir)
    when defined(posix):
      check getFilePermissions(dir) ==
        {fpUserRead, fpUserWrite, fpUserExec}

  test "filesystem checkpoint load never promotes above CURRENT":
    let dir = getTempDir() / "gene-store-fs-current-spec"
    if dirExists(dir):
      removeDir(dir)
    createDir(dir)
    check_eval_at("(import $store/fs/[open:store_open Store]) " &
               "(var s (store_open ^root " & geneString(dir) & ")) " &
               "(s .Store:checkpoint 1 {^state {^value 1}}) true",
               "true", dir)
    let generations = dir / "generations"
    let first = generations / "00000000000000000001"
    let unpublished = generations / "00000000000000000002"
    copyDir(first, unpublished)
    let unpublishedManifest = unpublished / "MANIFEST.gene"
    writeFile(unpublishedManifest,
      readFile(unpublishedManifest).replace("^generation 1", "^generation 2"))
    check_eval_at("(import $store/fs/[open:store_open Store]) " &
               "(var s (store_open ^root " & geneString(dir) & ")) " &
               "(var loaded (s .Store:load_checkpoint)) " &
               "[loaded/generation loaded/records/state/value]",
               "[1 1]", dir)
    # The publication lock may reclaim the complete-but-unpublished directory
    # and reuse generation 2; it must not strand the store after a crash.
    check_eval_at("(import $store/fs/[open:store_open Store]) " &
               "(var s (store_open ^root " & geneString(dir) & ")) " &
               "(s .Store:checkpoint 2 {^state {^value 2}}) " &
               "(var loaded (s .Store:load_checkpoint)) " &
               "[loaded/generation loaded/records/state/value]",
               "[2 2]", dir)

  test "malformed checkpoint CURRENT is corruption, never an empty store":
    check_eval("(import $db/sqlite/[open]) " &
               "(import $store/sqlite/[open:store_open Store StoreError]) " &
               "(var db (open \":memory:\")) " &
               "(var s (store_open db)) " &
               "(s .Store:checkpoint 1 {^state 1}) " &
               "(s .Store:put \"checkpoint/CURRENT\" \"broken\") " &
               "[(try (s .Store:load_checkpoint) " &
               "  catch StoreError $err/kind) " &
               " (try (s .Store:checkpoint 2 {^state 2}) " &
               "  catch StoreError $err/kind)]",
               "[corrupt corrupt]")

    let dir = getTempDir() / "gene-store-fs-corrupt-current-spec"
    if dirExists(dir):
      removeDir(dir)
    createDir(dir)
    check_eval_at("(import $store/fs/[open:store_open Store]) " &
               "(var s (store_open ^root " & geneString(dir) & ")) " &
               "(s .Store:checkpoint 1 {^state 1}) true",
               "true", dir)
    writeFile(dir / "CURRENT", "broken\n")
    check_eval_at("(import $store/fs/[open:store_open Store StoreError]) " &
               "(var s (store_open ^root " & geneString(dir) & ")) " &
               "[(try (s .Store:load_checkpoint) " &
               "  catch StoreError $err/kind) " &
               " (try (s .Store:checkpoint 2 {^state 2}) " &
               "  catch StoreError $err/kind)]",
               "[corrupt corrupt]", dir)

    # An interrupted/corrupted store must not become an empty store merely
    # because its generation directory is missing. Validate CURRENT first.
    removeDir(dir / "generations")
    for current in ["broken\n", "00000000000000000001\n"]:
      writeFile(dir / "CURRENT", current)
      check_eval_at("(import $store/fs/[open:store_open Store StoreError]) " &
                 "(var s (store_open ^root " & geneString(dir) & ")) " &
                 "(try (s .Store:load_checkpoint) catch StoreError $err/kind)",
                 "corrupt", dir)

suite "spec — filesystem watching":
  test "watch reports create, modify, and remove in order":
    let root = getTempDir() / "gene-fs-watch-basic"
    removeDir(root)
    createDir(root)
    let path = root / "item.txt"
    check_eval_at(
      "(import $fs/[watch write_text remove FsWatcher FsChange WatcherClosed]) " &
      "(var watcher (watch \"" & root.replace("\\", "/") &
      "\" ^capacity 16)) " &
      "(var create_task (spawn ^lane root " &
      "  (do ($sleep 30) (write_text \"" & path.replace("\\", "/") &
      "\" \"a\")))) " &
      "(var created (watcher .recv)) (await create_task) " &
      "(var modify_task (spawn ^lane root " &
      "  (do ($sleep 30) (write_text \"" & path.replace("\\", "/") &
      "\" \"longer\")))) " &
      "(var modified (watcher .recv)) (await modify_task) " &
      "(var remove_task (spawn ^lane root " &
      "  (do ($sleep 30) (remove \"" & path.replace("\\", "/") & "\")))) " &
      "(var removed (watcher .recv)) (await remove_task) " &
      "(watcher .close) " &
      "[[created/kind created/path] [modified/kind modified/path] " &
      " [removed/kind removed/path] " &
      " (try (watcher .recv) false catch WatcherClosed true)]",
      "[[created \"item.txt\"] [modified \"item.txt\"] " &
      "[removed \"item.txt\"] true]",
      root)
    removeDir(root)

  test "watch overflow requests a rescan":
    let root = getTempDir() / "gene-fs-watch-overflow"
    removeDir(root)
    createDir(root)
    check_eval_at(
      "(import $fs/[watch write_text]) " &
      "(var watcher (watch \"" & root.replace("\\", "/") &
      "\" ^capacity 1)) " &
      "(write_text \"" & (root / "a").replace("\\", "/") & "\" \"a\") " &
      "(write_text \"" & (root / "b").replace("\\", "/") & "\" \"b\") " &
      "(var change (watcher .recv)) " &
      "(watcher .close) change/kind",
      "rescan_required",
      root)
    removeFile(root / "a")
    removeFile(root / "b")
    removeDir(root)

  test "watch pairs a filesystem rename by stable identity":
    let root = getTempDir() / "gene-fs-watch-rename"
    removeDir(root)
    createDir(root)
    let oldPath = root / "old.txt"
    let newPath = root / "new.txt"
    writeFile(oldPath, "same inode")
    check_eval_at(
      "(import $fs/[watch]) " &
      "(import $os/[exec]) " &
      "(var watcher (watch \"" & root.replace("\\", "/") & "\")) " &
      "(var mover (spawn ^lane root (do ($sleep 30) " &
      "  (exec \"mv\" \"" & oldPath.replace("\\", "/") &
      "\" \"" & newPath.replace("\\", "/") & "\")))) " &
      "(var change (watcher .recv)) (await mover) " &
      "(watcher .close) [change/kind change/from change/path]",
      "[renamed \"old.txt\" \"new.txt\"]",
      root)
    removeFile(newPath)
    removeDir(root)

  test "recursive watch discovers files in newly created directories":
    let root = getTempDir() / "gene-fs-watch-recursive"
    removeDir(root)
    createDir(root)
    let child = root / "child"
    let item = child / "item.txt"
    check_eval_at(
      "(import $fs/[watch make_dir write_text]) " &
      "(var watcher (watch \"" & root.replace("\\", "/") &
      "\" ^^recursive)) " &
      "(var writer (spawn ^lane root (do ($sleep 30) " &
      "  (make_dir \"" & child.replace("\\", "/") & "\") " &
      "  (write_text \"" & item.replace("\\", "/") & "\" \"x\")))) " &
      "(var first (watcher .recv)) " &
      "(var second (watcher .recv)) (await writer) " &
      "(watcher .close) [[first/kind first/path] [second/kind second/path]]",
      "[[created \"child\"] [created \"child/item.txt\"]]",
      root)
    removeFile(item)
    removeDir(child)
    removeDir(root)

  test "recursive watch never follows a symlink outside its root":
    let root = getTempDir() / "gene-fs-watch-symlink"
    let outside = getTempDir() / "gene-fs-watch-symlink-outside"
    removeDir(root)
    removeDir(outside)
    createDir(root)
    createDir(outside)
    createSymlink(outside, root / "outside-link")
    let outsideFile = outside / "hidden.txt"
    check_eval_at(
      "(import $fs/[watch write_text]) " &
      "(var watcher (watch \"" & root.replace("\\", "/") &
      "\" ^^recursive)) " &
      "(spawn ^lane root (do ($sleep 30) " &
      "  (write_text \"" & outsideFile.replace("\\", "/") & "\" \"x\") " &
      "  ($sleep 50) (watcher .close))) " &
      "(try (watcher .recv) false catch WatcherClosed true)",
      "true",
      getTempDir())
    removeFile(outsideFile)
    removeFile(root / "outside-link")
    removeDir(outside)
    removeDir(root)

  test "a cancelled receive leaves the watcher usable":
    let root = getTempDir() / "gene-fs-watch-cancel"
    removeDir(root)
    createDir(root)
    let path = root / "next.txt"
    check_eval_at(
      "(import $fs/[watch write_text]) " &
      "(var watcher (watch \"" & root.replace("\\", "/") & "\")) " &
      "(var waiting (spawn ^lane root (watcher .recv))) " &
      "($sleep 30) (waiting .cancel) " &
      "(var cancelled_outcome (waiting .join)) " &
      "(var writer (spawn ^lane root " &
      "  (do ($sleep 30) (write_text \"" & path.replace("\\", "/") &
      "\" \"ok\")))) " &
      "(var change (watcher .recv)) (await writer) " &
      "(watcher .close) [cancelled_outcome change/kind change/path]",
      "[TaskOutcome/cancelled created \"next.txt\"]",
      root)
    removeFile(path)
    removeDir(root)

  test "close wakes a pending receiver and is idempotent":
    let root = getTempDir() / "gene-fs-watch-close"
    removeDir(root)
    createDir(root)
    check_eval_at(
      "(import $fs/[watch]) " &
      "(var watcher (watch \"" & root.replace("\\", "/") & "\")) " &
      "(var waiting (spawn ^lane root " &
      "  (try (watcher .recv) false catch WatcherClosed true))) " &
      "($sleep 0) (watcher .close) (watcher .close) (await waiting)",
      "true",
      root)
    removeDir(root)

  test "close drains buffered watcher changes before WatcherClosed":
    let root = getTempDir() / "gene-fs-watch-drain"
    removeDir(root)
    createDir(root)
    check_eval_at(
      "(import $fs/[watch write_text]) " &
      "(var watcher (watch \"" & root.replace("\\", "/") &
      "\" ^capacity 4)) " &
      "(write_text \"" & (root / "a").replace("\\", "/") & "\" \"a\") " &
      "(write_text \"" & (root / "b").replace("\\", "/") & "\" \"b\") " &
      "(var first (watcher .recv)) (watcher .close) " &
      "(var second (watcher .recv)) " &
      "[[first/kind first/path] [second/kind second/path] " &
      " (try (watcher .recv) false catch WatcherClosed true)]",
      "[[created \"a\"] [created \"b\"] true]",
      root)
    removeFile(root / "a")
    removeFile(root / "b")
    removeDir(root)

  test "os/get_env reads, defaults, and errors":
    check_eval("(import $os/[get_env env?]) " &
               "[(env? \"GENE_SPEC_UNSET_XYZ\") " &
               " (get_env \"GENE_SPEC_UNSET_XYZ\" \"fallback\")]",
               "[nil \"fallback\"]")
    check_eval("(import $os/[get_env OsError]) " &
               "(try (get_env \"GENE_SPEC_UNSET_XYZ\") " &
               "catch OsError \"unset\")",
               "\"unset\"")

suite "spec — os and json from ai-agent plan":
  test "os/executable_path identifies the running Gene executable":
    check_eval("(import $os/[executable_path]) " &
               "(import $str/[byte_size]) " &
               "(> (byte_size (executable_path)) 0)",
               "true")

  test "os/launch_dir reports the application's captured launch directory":
    let app = newApplication()
    let value = run(compileSource("($os/launch_dir)"), newGlobalScope(app))
    check value.kind == vkString
    check value.strVal == app.launchDirectory()
    check value.strVal.isAbsolute
    check_eval("(try ($os/launch_dir 1) false catch Fault true)", "true")

  test "os/exec runs a program, captures output, and enforces timeout":
    check_eval("(import $os/[exec]) " &
               "(var r (exec \"echo\" \"hi\")) " &
               "[r/status r/timed_out]",
               "[0 false]")
    check_eval("(import $os/[exec]) " &
               "(var r (exec \"sleep\" \"5\" ^timeout_ms 150)) " &
               "r/timed_out",
               "true")

    check_eval("(import $os/[exec]) " &
               "(var r (exec \"printf\" \"abcdef\" ^max_bytes 3)) " &
               "[r/stdout r/stdout_truncated r/truncated]",
               "[\"abc\" true true]")

  test "os/exec preserves literal argument boundaries and supports argument spreading":
    let arguments = @["two words", "", "*", "$HOME", "$(printf unwanted)",
                      "; printf unwanted", "a'b", "\"quoted\"", "line\nbreak"]
    let packed = "[" & arguments.mapIt(geneString(it)).join(" ") & "]"
    let expected = newList(@[newInt(0), newStr(arguments.join("\n") & "\n")]).print()
    check_eval("(let args " & packed & ") " &
      "(let r ($os/exec \"printf\" \"%s\\n\" args...)) [r/status r/stdout]", expected)
    check_eval("(let r ($os/exec \"true\")) [r/status r/stdout]", "[0 \"\"]")
    check_eval("(let r ($os/exec \"printf\" \"%s\" \"$HOME\" ^!full)) r/stdout", "\"$HOME\"")
    # Keep one explicit compatibility check; regular callers use positional argv.
    check_eval("(let r ($os/exec ^cmd \"printf\" ^args [\"%s\" \"legacy\"])) r/stdout", "\"legacy\"")

  test "os/exec full commands use shell quoting, pipelines, redirection and exit status":
    let directory = createTempDir("gene exec full ", "")
    defer:
      if fileExists(directory / "out.txt"): removeFile(directory / "out.txt")
      removeDir(directory)
    let command = "printf '%s' 'two words' | tr a-z A-Z > out.txt; cat out.txt; printf err >&2; exit 7"
    check_eval("(let r ($os/exec ^^full " & geneString(command) &
      " ^dir " & geneString(directory) & ")) [r/status r/stdout r/stderr r/timed_out]",
      "[7 \"TWO WORDS\" \"err\" false]")
    check readFile(directory / "out.txt") == "TWO WORDS"
    check_eval("(let r ($os/exec ^^full \"printf abcdef\" ^max_bytes 3)) " &
      "[r/stdout r/truncated]", "[\"abc\" true]")
    check_eval("(let r ($os/exec ^^full \"exec sleep 5\" ^timeout_ms 50)) r/timed_out", "true")

  test "exec rejects ambiguous command forms and invalid full flags before launching":
    for invocation in [
      "($os/exec)", "($os/exec \"\")", "($os/exec ^^full)",
      "($os/exec ^^full \"\")", "($os/exec ^^full \"echo hi\" \"extra\")",
      "($os/exec \"echo\" ^cmd \"echo\")", "($os/exec \"echo\" ^args [])",
      "($os/exec ^^full ^cmd \"echo hi\")", "($os/exec ^args [])",
      "($os/exec \"true\" ^full 1)", "($os/exec \"true\" ^full \"yes\")",
      "($os/exec \"true\" ^^unknown)"]:
      check_eval("(import $os/[OsError]) (try " & invocation & " catch OsError true)", "true")
    check_eval_error("($os/exec 1)", "command expects a Str")
    check_eval_error("($os/exec \"echo\" 1)", "argument 1 expects a Str")
    for args in [geneString("bad\0command"), "\"printf\" " & geneString("bad\0argument"),
                 "^^full " & geneString("printf good\0ignored")]:
      check_eval_error("($os/exec " & args & ")", "must not contain NUL")

  when defined(posix):
    test "positional exec preserves spaces in executable paths":
      let directory = createTempDir("gene exec argv ", "")
      let program = directory / "tool with spaces"
      createSymlink(findExe("printf"), program)
      defer:
        removeFile(program)
        removeDir(directory)
      check_eval("(let r ($os/exec " & geneString(program) & " \"%s\" \"ok\")) r/stdout", "\"ok\"")

  test "async and streaming exec variants share positional and full command forms":
    check_eval("(let r (await ($os/exec_async \"printf\" \"%s\" \"two words\"))) r/stdout", "\"two words\"")
    check_eval("(let r (await ($os/exec_async ^^full \"printf lower | tr a-z A-Z\"))) r/stdout", "\"LOWER\"")
    check_eval("(let lines ($cell [])) " &
      "(let r ($os/exec_stream ^^full \"printf 'one\\ntwo\\n'\" " &
      " ^stdout_line (fn [line] (lines/.get .push line)))) [r/status lines/.get]",
      "[0 [\"one\" \"two\"]]")
    check_eval("(let r ($os/exec_stream \"printf\" \"ok\")) r/stdout", "\"ok\"")
    check_eval("(let ch ($channel ^capacity 4)) " &
      "(let task ($os/exec_stream_async \"printf\" \"hi\\n\" ^stdout_chan ch)) " &
      "(let r (await task)) [(ch .recv) r/status]", "[\"hi\" 0]")
    check_eval("($os/exec_stdio ^^full \"exit 7\")", "7")
    check_eval("(await ($os/exec_stdio_async ^^full \"exit 8\"))", "8")

  test "os/exec_stream invokes stdout callbacks while retaining captured output":
    check_eval("(import $os/[exec_stream]) " &
               "(import gene/stream/[to_stream into]) " &
               "(var seen ($cell [])) " &
               "(var r (exec_stream \"printf\" \"a\\nb\\n\" " &
               "                    ^stdout_line (fn [line] " &
               "                      (seen .set ((to_stream [line]) .into seen/.get))))) " &
               "[r/status r/stdout seen/.get]",
               "[0 \"a\\nb\\n\" [\"a\" \"b\"]]")

  test "os/exec_stdio runs with parent streams and returns status":
    check_eval("(import $os/[exec_stdio]) " &
               "(exec_stdio \"sh\" \"-c\" \"exit 7\")",
               "7")

  test "os/exec_stdio_async inherits streams without blocking the scheduler":
    check_eval("(import $os/[exec_stdio_async]) " &
               "(var ticks ($cell 0)) " &
               "(var status ($cell -1)) " &
               "(scope " &
               "  (spawn (repeat 5 (do ($sleep 20) " &
               "    (ticks .set (+ (ticks .get) 1))))) " &
               "  (status .set " &
               "    (await (exec_stdio_async \"sh\" " &
               "      \"-c\" \"sleep 0.2; exit 7\")))) " &
               "[(status .get) (ticks .get)]",
               "[7 5]")

  test "os/exec_async settles a task off-thread with the exec result map":
    check_eval("(import $os/[exec_async]) " &
               "(var r (await (exec_async \"echo\" \"hi\"))) " &
               "[r/status r/timed_out]",
               "[0 false]")
    check_eval("(import $os/[exec_async]) " &
               "(var r (await (exec_async \"sleep\" \"5\" " &
               "                          ^timeout_ms 150))) " &
               "r/timed_out",
               "true")
    check_eval("(import $os/[exec_async]) " &
               "(var status 1) " &
               "(repeat 20 " &
               "  (set status (/status (await (exec_async \"true\"))))) " &
               "status",
               "0")

  test "root await polls external tasks before unrelated distant timers":
    let started = getMonoTime()
    check_eval("(import $os/[exec_async]) " &
               "(var status -1) " &
               "(scope " &
               "  (var distant (spawn ($sleep 1500))) " &
               "  (var r (await (exec_async \"sh\" " &
               "    \"-c\" \"sleep 0.05\"))) " &
               "  (set status r/status) " &
               "  (distant .cancel)) " &
               "status",
               "0")
    check getMonoTime() - started < initDuration(milliseconds = 800)

  test "os/exec_stream_async feeds stdout lines through a channel then closes it":
    check_eval("(import $os/[exec_stream_async]) " &
               "(import gene/stream/[to_stream into]) " &
               "(var ch ($channel ^capacity 8)) " &
               "(var t (exec_stream_async \"printf\" " &
               "         \"a\\nb\\n\" ^stdout_chan ch)) " &
               "(var seen ($cell [])) (var line nil) " &
               "(try (loop (set line (ch .recv)) " &
               "  (seen .set ((to_stream [line]) .into seen/.get))) " &
               "catch ChannelClosed nil) " &
               "(var r (await t)) " &
               "[seen/.get r/stdout r/status]",
               "[[\"a\" \"b\"] \"a\\nb\\n\" 0]")

  test "os turn interrupt polling is scoped and consumptive":
    when defined(posix) and not defined(emscripten) and not defined(geneWasm):
      check_eval("(import $os/[begin_interrupt take_interrupt end_interrupt]) " &
                 "[(begin_interrupt) (take_interrupt) (end_interrupt)]",
                 "[true false nil]")
    else:
      check_eval("(import $os/[begin_interrupt take_interrupt end_interrupt]) " &
                 "[(begin_interrupt) (take_interrupt) (end_interrupt)]",
                 "[false false nil]")

  test "os/monotonic_ms is nondecreasing":
    check_eval("(import $os/[monotonic_ms]) " &
               "(var a (monotonic_ms)) ($sleep 2) (>= (monotonic_ms) a)",
               "true")

  test "Task/cancel terminates an async exec child and closes its channel":
    let started = getMonoTime()
    check_eval("(import $os/[exec_stream_async]) " &
               "(scope " &
               "  (var ch ($channel ^capacity 1)) " &
               "  (var t (exec_stream_async \"sleep\" \"2\" " &
               "           ^stdout_chan ch)) " &
               "  (spawn (do ($sleep 50) (t .cancel))) " &
               "  (try (loop (ch .recv)) " &
               "    catch ChannelClosed \"closed\"))",
               "\"closed\"")
    check getMonoTime() - started < initDuration(milliseconds = 1200)

  test "captured execution supplies EOF when input is omitted":
    check_eval("(let r (await ($os/exec_async \"cat\" ^timeout_ms 500))) " &
      "[r/status r/stdout r/timed_out]", "[0 \"\" false]")

  test "Task/cancel terminates an inherited-stream async child":
    let started = getMonoTime()
    check_eval("(import $os/[exec_stdio_async]) " &
               "(scope " &
               "  (var t (exec_stdio_async \"sleep\" \"2\")) " &
               "  (spawn (do ($sleep 50) (t .cancel))) " &
               "  ($sleep 200) " &
               "  \"cancelled\")",
               "\"cancelled\"")
    check getMonoTime() - started < initDuration(milliseconds = 1200)

  when defined(posix) and compileOption("threads"):
    test "async exec cancellation stops the shell's background process group":
      let observed = run(compileSource("""
        (let channel ($channel ^capacity 2))
        (let task ($os/exec_stream_async ^^full
          "echo $$; sleep 60 & echo $!; wait"
          ^stdout_chan channel ^timeout_ms 5000))
        (let shell ($parse/parse_int (channel .recv)))
        (let child ($parse/parse_int (channel .recv)))
        (task .cancel)
        (task .join)
        [shell child]
      """), newGlobalScope())
      check observed.listItems.len == 2
      for item in observed.listItems:
        let pid = Pid(item.intVal)
        let deadline = getMonoTime() + initDuration(milliseconds = 2000)
        while posix.kill(pid, 0) == 0 and getMonoTime() < deadline:
          sleep(10)
        check posix.kill(pid, 0) == -1
        check osLastError() == OSErrorCode(ESRCH)

    test "async exec join waits for reaping even when the child ignores TERM":
      let started = getMonoTime()
      let observed = run(compileSource("""
        (let ch ($channel ^capacity 1))
        (let task ($os/exec_stream_async "sh"
          "-c" "trap '' TERM; printf '%s\\n' $$; while :; do :; done"
          ^stdout_chan ch ^timeout_ms 5000))
        (let pid ($parse/parse_int (ch .recv)))
        (task .cancel)
        (let premature (task .done?))
        (let cancelled (match (task .join)
          when TaskOutcome/cancelled true else false))
        [pid premature cancelled]
      """), newGlobalScope())
      check observed.listItems.len == 3
      check observed.listItems[1] == FALSE
      check observed.listItems[2] == TRUE
      # kill(pid, 0) also finds an unreaped zombie. The child must be absent,
      # not just represented by a terminal Task in Gene.
      check posix.kill(Pid(observed.listItems[0].intVal), 0) == -1
      check osLastError() == OSErrorCode(ESRCH)
      check getMonoTime() - started < initDuration(milliseconds = 3000)

  test "scheduler stays live while an async exec child runs":
    # The whole point of the async variants (archive/docs/stdlib.md, `$os` async exec):
    # fibers must make progress during a subprocess. The snapshot is taken
    # right after the await — a blocking exec would leave it at 0.
    check_eval("(import $os/[exec_async]) " &
               "(var ticks ($cell 0)) " &
               "(var during ($cell 0)) " &
               "(scope " &
               "  (spawn (repeat 5 (do ($sleep 20) " &
               "    (ticks .set (+ (ticks .get) 1))))) " &
               "  (var r (await (exec_async \"sleep\" \"0.3\"))) " &
               "  (during .set (ticks .get))) " &
               "(during .get)",
               "5")

  test "fs sync helpers read, write, and list":
    let dir = getTempDir() / "gene-ai-agent-fs-spec"
    if dirExists(dir):
      removeDir(dir)
    createDir(dir)
    let path = dir / "note.txt"
    let made = dir / "made"
    let removable = dir / "remove-me.txt"
    # See `check_eval_at`: the application argument anchors module resolution
    # only; the paths below are absolute.
    let fsApp = newApplication(dir)
    let scope = newGlobalScope(fsApp)
    check run(compileSource(
      "(import $fs/[read_text write_text exists? list_dir make_dir remove]) " &
      "(write_text " & geneString(path) & " \"hello\") " &
      "(write_text " & geneString(removable) & " \"bye\") " &
      "(make_dir " & geneString(made) & ") " &
      "(remove " & geneString(removable) & ") " &
      "[(read_text " & geneString(path) & ") " &
      " (exists? " & geneString(path) & ") " &
      " (exists? " & geneString(removable) & ") " &
      " (list_dir " & geneString(dir) & ")]"), scope).print() ==
      "[\"hello\" true false [\"made\" \"note.txt\"]]"

  test "$fs/real_path resolves an existing file and a not-yet-created path":
    ## Workspace confinement resolves real paths before
    ## the containment check. An existing file and a to-be-created file under
    ## the same directory must resolve to sibling absolute paths, so a `..`
    ## detour still lands inside the resolved root.
    let dir = getTempDir() / "gene-ai-agent-realpath-spec"
    if dirExists(dir):
      removeDir(dir)
    createDir(dir)
    let path = dir / "here.txt"
    writeFile(path, "x")
    # See `check_eval_at`: the application argument anchors module resolution
    # only; the paths below are absolute.
    let realPathApp = newApplication(dir)
    let scope = newGlobalScope(realPathApp)
    check run(compileSource(
      "(import $fs/[real_path write_text]) " &
      "(import $str/[starts_with?]) " &
      "(var base (real_path " & geneString(dir) & ")) " &
      "(var direct (real_path " & geneString(path) & ")) " &
      "(var detour (real_path " &
      geneString(dir / "sub" / ".." / "new.txt") & ")) " &
      "[(== direct (real_path " & geneString(dir & "/here.txt") & ")) " &
      " (starts_with? direct base) " &
      " (starts_with? detour base)]"), scope).print() == "[true true true]"

  test "$fs/real_path resolves a dangling symlink to where it would write":
    ## The link's target does not exist yet, so the resolved path is the one a
    ## write would create. It lies outside the workspace, which is what lets a
    ## containment check on the resolved path reject the escape.
    let root = getTempDir() / "gene-ai-agent-symlink-spec"
    if dirExists(root):
      removeDir(root)
    createDir(root)
    let ws = root / "ws"
    let outside = root / "outside"
    createDir(ws)
    createDir(outside)
    createSymlink(outside / "new-file", ws / "escape")
    let scope = newGlobalScope(newApplication(ws))
    check run(compileSource(
      "(import $fs/[real_path]) " &
      "(import $str/[starts_with?]) " &
      "(var resolved (real_path " & geneString(ws / "escape") & ")) " &
      "[(starts_with? resolved (real_path " & geneString(outside) & ")) " &
      " (starts_with? resolved (real_path " & geneString(ws) & "))]"),
      scope).print() == "[true false]"

  test "json round-trips objects, arrays, scalars, and escapes":
    check_eval("(import $json/[parse stringify]) " &
               "(stringify (parse \"{\\\"a\\\":1,\\\"b\\\":[true,null,2.5]}\"))",
               "\"{\\\"a\\\":1,\\\"b\\\":[true,null,2.5]}\"")
    check_eval("(import $json/[parse]) (var m (parse \"{\\\"x\\\":\\\"a\\\\nb\\\"}\")) m/x",
               "\"a\\nb\"")

  test "json/parse raises JsonError on malformed input and trailing junk":
    check_eval("(import $json/[parse JsonError]) " &
               "(try (parse \"{bad}\") catch JsonError \"e1\")",
               "\"e1\"")
    check_eval("(import $json/[parse JsonError]) " &
               "(try (parse \"[1] extra\") catch JsonError \"e2\")",
               "\"e2\"")

  test "json/parse ^strict rejects duplicate keys and ^max_depth bounds nesting":
    check_eval("(import $json/[parse]) " &
               "(var m (parse \"{\\\"a\\\":1,\\\"a\\\":2}\")) m/a",
               "2")
    check_eval("(import $json/[parse JsonError]) " &
               "(try (parse \"{\\\"a\\\":1,\\\"a\\\":2}\" ^^strict) " &
               "catch JsonError \"duplicate\")",
               "\"duplicate\"")
    check_eval("(import $json/[parse]) " &
               "(var m (parse \"{\\\"a\\\":{\\\"a\\\":1}}\" ^^strict)) m/a/a",
               "1")
    check_eval("(import $json/[parse JsonError]) " &
               "(try (parse \"[[[1]]]\" ^max_depth 2) catch JsonError \"deep\")",
               "\"deep\"")
    check_eval("(import $json/[parse]) (parse \"[[1]]\" ^max_depth 2)",
               "[[1]]")

  test "json/parse ^strict rejects text that is not valid UTF-8":
    # The same bytes as a string parse leniently and are refused strictly: a
    # binary WebSocket frame and a text frame meet one decoder.
    check_eval("(import $json/[parse]) " &
               "($str/byte_size (parse ($str/from_utf8 ($buffer U8 [34 255 34]))))",
               "1")
    check_eval("(import $json/[parse JsonError]) " &
               "(try (parse ($str/from_utf8 ($buffer U8 [34 255 34])) ^^strict) " &
               "catch JsonError \"invalid\")",
               "\"invalid\"")
    check_eval("(import $json/[parse]) " &
               "(parse ($str/from_utf8 ($buffer U8 [34 195 169 34])) ^^strict)",
               "\"é\"")

  test "json/stringify raises JsonError for unsupported values":
    check_eval("(import $json/[stringify JsonError]) " &
               "(try (stringify (fn [] nil)) " &
               "catch JsonError \"bad\")",
               "\"bad\"")

suite "spec — equality and guard sugar (design §1.5/§3)":
  test "== is structural equality and chains":
    check_eval("(== 1 1)", "true")
    check_eval("(== 1 2)", "false")
    check_eval("(== [1 {^a 2}] [1 {^a 2}])", "true")
    check_eval("(== 1 1 1)", "true")
    check_eval("(== 1 1 2)", "false")

  test "!= is exactly (! (== ...))":
    check_eval("(!= 1 2)", "true")
    check_eval("(!= 1 1)", "false")
    check_eval("(!= [1] [2])", "true")
    check_eval("(!= 1 1 2)", "true")

  test "bare = is no longer bound":
    expect GeneError:
      discard run(compileSource("(" & "= 1 1)"), newGlobalScope())

  test "if runs every expression of the selected arm":
    check_eval("(if true 1 2 3)", "3")
    check_eval("(if false 1 2 3)", "nil")
    check_eval("(if true)", "nil")
    check_eval("(var a 1) (if true (do (set a 5) (+ a 10)))", "15")
    check_eval("(if false 1 else 2 3)", "3")
    check_eval("(if true 1 else 2 3)", "1")

  test "if_not evaluates its whole tail as the else branch":
    check_eval("(if_not false 1 2 3)", "3")
    check_eval("(if_not true 1 2 3)", "nil")
    check_eval("(if_not false)", "nil")

  test "map ^^k is true-flag sugar, consistent with node props":
    check_eval("(var m {^^ok}) m/ok", "true")
    check_eval("(var m {^^ok ^n 1}) m/n", "1")
    check_eval("(var n (quote (x ^^ok))) n/ok", "true")

  test "contains? is structural membership on lists and sets":
    check_eval("([\"a\" \"b\"] .contains? \"b\")", "true")
    check_eval("([\"a\" \"b\"] .contains? \"c\")", "false")
    check_eval("([[1 2]] .contains? [1 2])", "true")
    check_eval("((Set 1 2) .contains? 2)", "true")
    check_eval("((Set 1 2) .contains? 3)", "false")
    check_eval("($contains? #[1 2] 2)", "true")

  test "contains? rejects non-collection receivers":
    expect GeneError:
      discard run(compileSource("({^a 1} .contains? \"a\")"),
                  newGlobalScope())

suite "spec — flat clause syntax":
  test "if arms run every expression and return the last":
    check_eval("(if true 1 2 3)", "3")
    check_eval("(if false 1 2 3)", "nil")
    check_eval("(if false else 1 2 3)", "3")
    check_eval("(if true else 1 2 3)", "nil")
    check_eval("(if true)", "nil")
    check_eval("(if false 1 elif true 2 3 else 4)", "3")

  test "conditions are evaluated once, left to right":
    check_eval("(var n 0) (fn bump [v] (set n (+ n 1)) v) " &
               "(fn f [x] (if (bump false) 1 elif (bump x) 2 else 3)) " &
               "[(f true) n]", "[2 2]")
    check_eval("(var n 0) [(if (do (set n (+ n 1)) true) else 1 n) n]",
               "[nil 1]")

  test "if_present tests presence, not truthiness":
    check_eval("(fn f [v] (if_present x v x else \"none\")) " &
               "[(f false) (f 0) (f \"\") (f []) (f nil)]",
               "[false 0 \"\" [] \"none\"]")

  test "if_present binds its name only in the present body":
    check_eval("(let x 9) (if_present x 1 x else x)", "1")
    check_eval("(let x 9) (if_present x nil x else x)", "9")

  test "a body symbol that reads as a marker is written (do else)":
    check_eval("(let else 42) (if true (do else) else 0)", "42")

  test "match arms run their whole body and keep arm scope":
    check_eval("(match 5 when (n : Int) (* n 2) else 0)", "10")
    check_eval("(match 1 when 1 20 21 else 3)", "21")
    check_eval("(match 2 when 1 10 else 20 21)", "21")
    check_eval("(var v 1) [(match 1 when 1 (var v 2) v else 0) v]",
               "[2 1]")
    check_eval_error("(match 1 ^!exhaustive when 2 20)", "no matching pattern")

  test "if_not keeps its flat else-body form":
    check_eval("(if_not false 1 2)", "2")
    check_eval("(if_not true 1 2)", "nil")

  test "macro results splice into flat arms":
    check_eval("(macro choose [c] `(if %c 1 else 2)) (choose false)", "2")
    check_eval("(macro tail [] `(if true 1 2 3)) (tail)", "3")
    check_eval("(macro pick [x] `(match %x when 1 \"one\" else \"other\")) " &
               "(pick 1)", "\"one\"")

  test "removed clause spellings name their replacement":
    check_compile_error("(if_yes true 1)", "if_yes was removed")
    check_compile_error("(if true (then 1) (else 2))",
                        "grouped clause syntax was removed")
    check_compile_error("(match 1 (when 2 2) (else 3))",
                        "grouped clause syntax was removed")
    check_compile_error("(if_present x 1 x (else 2))",
                        "grouped clause syntax was removed")

  test "flat conditional arms keep tail position":
    check_eval("(fn recur [n] (if (> n 0) (recur (- n 1)) else 0)) " &
               "(recur 20000)", "0")

suite "spec — serde data core (archive/docs/stdlib.md stage 1)":
  test "scalars and containers round-trip under structural equality":
    check_eval("(import $serde/[write_data read_data]) " &
               "(var v {^a 1 ^b [1 2.5 \"x\" true nil] " &
               "        ^c {^nested \"y\"} ^d 'q' ^e 0x0aff " &
               "        ^f 123456789012345678901234567890}) " &
               "(== v (read_data (write_data v)))",
               "true")
    check_eval("(import $serde/[write_data read_data]) " &
               "(import $str/[contains?]) " &
               "(var v #[1 #{^k 2} [3]]) " &
               "(var rt (read_data (write_data v))) " &
               "[(== v rt) (contains? (write_data rt) \"#[1 #{\")]",
               "[true true]")

  test "dates, times, ranges, sets, durations, timezones round-trip":
    check_eval("(import $serde/[write_data read_data]) " &
               "(var v [2026-07-08 12:30:05 2026-07-08T12:30:05Z " &
               "        ($range 1 10 2) (Set 1 2 3) ($duration 1500000) " &
               "        ($timezone 120 \"CEST\")]) " &
               "(== v (read_data (write_data v)))",
               "true")

  test "regexes round-trip as source plus flags":
    check_eval("(import $serde/[write_data read_data]) " &
               "(var v #\"ab+c\"i) " &
               "(== v (read_data (write_data v)))",
               "true")

  test "nodes round-trip including props, meta, children, immutability":
    check_eval("(import $serde/[write_data read_data]) " &
               "(var v `(p @m 1 ^x 2 \"c\" [3])) " &
               "(== v (read_data (write_data v)))",
               "true")

  test "reserved serde heads in user data are escaped and round-trip":
    check_eval("(import $serde/[write_data read_data]) " &
               "(import $str/[contains?]) " &
               "(var evil `(serde_float \"nan\")) " &
               "(var text (write_data evil)) " &
               "[(contains? text \"serde_data_node\") " &
               " (== evil (read_data text))]",
               "[true true]")
    check_eval("(import $serde/[write_data read_data]) " &
               "(var evil2 `(serde_data_node 1)) " &
               "(== evil2 (read_data (write_data evil2)))",
               "true")

  test "shared identity-bearing values use #Ref/#Deref and preserve identity":
    check_eval("(import $serde/[write_data read_data]) " &
               "(import $str/[contains?]) " &
               "(var shared [1 2]) (var value [shared shared]) " &
               "(var text (write_data value)) " &
               "(var rt (read_data text)) " &
               "[(contains? text \"#Ref serde_ref_1\") " &
               " (contains? text \"#Deref serde_ref_1\") " &
               " (same? (rt .first) (rt .last))]",
               "[true true true]")

  test "repeated identity-free values stay inline":
    check_eval("(import $serde/[write_data read_data]) " &
               "(import $str/[contains?]) " &
               "(var text_value \"same\") " &
               "(var text (write_data [42 42 true true nil nil " &
               "                           text_value text_value])) " &
               "[(contains? text \"#Ref\") " &
               " (== (read_data text) " &
               "     [42 42 true true nil nil \"same\" \"same\"])]",
               "[false true]")

  test "unsupported cycles fail explicitly":
    check_eval("(import $serde/[write_data SerdeError]) " &
               "(import $str/[contains?]) " &
               "(var cyclic [nil]) (cyclic .set 0 cyclic) " &
               "(try (write_data cyclic) " &
               " catch SerdeError (contains? $err/.message \"cycle\"))",
               "true")

  test "read_data returns mutable containers and names the path of a bad item":
    check_eval("(import $serde/[read_data]) " &
               "(var v (read_data \"(serde_v1 [1 {^a [2 3 4]} \\\"s\\\"])\")) " &
               "(v .push 5) (v/1/a .push 9) " &
               "[($size v) v/1/a]", "[4 [2 3 4 9]]")
    check_eval("(import $serde/[read_data SerdeError]) " &
               "[(try (read_data \"(serde_v1 [1 {^a [(serde_float 1)]}])\") " &
               "   catch SerdeError $err/.message) " &
               " (try (read_data \"(serde_v1 {^x [1 (serde_float 2)]})\") " &
               "   catch SerdeError $err/.message)]",
               "[\"at 1/a/0: serde_float expects a Str\" " &
               "\"at x/1: serde_float expects a Str\"]")

  test "store/encode makes one encoding to hash and to put":
    let dir = getTempDir() / "gene_spec_store_encode"
    if dirExists(dir): removeDir(dir)
    check_eval("(import $store/fs/[Store open:store_open]) " &
               "(import $store/encode) (import $serde/write_data) " &
               "(import $crypto/sha256) " &
               "(var store (store_open ^root \"" & dir & "\")) " &
               "(var value {^id 1 ^items [1 2 3] ^note \"x\"}) " &
               "(var encoded (encode value)) " &
               "(store .Store:put \"k\" encoded) " &
               "[(== encoded/text (write_data value)) " &
               " (== (sha256 encoded/text) (sha256 (write_data value))) " &
               " (== (store .Store:get \"k\") value)]", "[true true true]")
    check_eval_error("(import $store/fs/[Store open:store_open]) " &
               "(import $store/encode) " &
               "(var store (store_open ^root \"" & dir & "\" ^mode \"data\")) " &
               "(store .Store:put \"k2\" (encode {^id 1} ^mode \"full\"))",
               "full mode")

  test "float specials use canonical serde_float forms":
    check_eval("(import $serde/[write_data read_data]) " &
               "(import $str/[contains?]) " &
               "(var nanv (read_data \"(serde_v1 (serde_float \\\"nan\\\"))\")) " &
               "(var back (write_data nanv)) " &
               "[(contains? back \"serde_float\") " &
               " (!= nanv nanv)]",   # NaN != NaN
               "[true true]")
    check_eval("(import $serde/[write_data read_data]) " &
               "(import $str/[contains?]) " &
               "(var pos (read_data \"(serde_v1 (serde_float \\\"inf\\\"))\")) " &
               "[(== pos (read_data (write_data pos))) " &
               " (contains? (write_data pos) \"(serde_float \\\"inf\\\")\") " &
               " (contains? (write_data (- pos)) \"(serde_float \\\"-inf\\\")\")]",
               "[true true true]")
    # Data written before `inf` became canonical spelled positive infinity "+inf".
    check_eval("(import $serde/[read_data]) " &
               "(== inf (read_data \"(serde_v1 (serde_float \\\"+inf\\\"))\"))",
               "true")

  test "symbols that do not re-read verbatim are escaped":
    check_eval("(import $serde/[write_data read_data]) " &
               "(import $str/[contains?]) " &
               "(var s (read_data \"(serde_v1 (serde_sym \\\"a/b\\\"))\")) " &
               "(var text (write_data s)) " &
               "[(contains? text \"serde_sym\") " &
               " (== s (read_data text))]",
               "[true true]")

  test "maps with non-literal keys use the serde_map escape":
    check_eval("(import $serde/[write_data read_data]) " &
               "(import $str/[contains?]) " &
               "(var m {}) (m .put \"weird key\" 1) " &
               "(var text (write_data m)) " &
               "[(contains? text \"serde_map\") " &
               " (== m (read_data text))]",
               "[true true]")

  test "cells are rejected with clear errors":
    check_eval("(import $serde/[write_data SerdeError]) " &
               "(import $str/[contains?]) " &
               "(try (write_data [1 ($cell 2)]) " &
               "catch SerdeError " &
               "  [(contains? $err/.message \"at 1:\") " &
               "   (contains? $err/.message \"not data\")])",
               "[true true]")

  test "serde/data? classifies without raising":
    check_eval("(import $serde/[data?]) " &
               "[(data? [1 {^a 2}]) (data? ($cell 1)) (data? (fn [] 1))]",
               "[true false false]")
    check_eval("(import $serde/[write_data data?]) " &
               "[(try (write_data 1 ^policy nil) catch Fault \"rejected\") " &
               " (try (data? 1 ^policy nil) catch Fault \"rejected\")]",
               "[\"rejected\" \"rejected\"]")

  test "serde rejects executable Paths and traverses node metadata":
    check_eval("(import $serde/[data? write_data read_data SerdeError]) " &
               "(var pure /name) " &
               "(var executable (Path ($map /name))) " &
               "[(data? pure) (== pure (read_data (write_data pure))) " &
               " (data? executable) " &
               " (try (write_data executable) catch SerdeError \"rejected\") " &
               " (data? `(x @state %($cell 1)))]",
               "[true true false \"rejected\" false]")

  test "cycles are detected with a path":
    check_eval("(import $serde/[write_data SerdeError]) " &
               "(import $str/[contains?]) " &
               "(var m {}) (m .put \"self\" m) " &
               "(try (write_data m) " &
               "catch SerdeError (contains? $err/.message \"cycle\"))",
               "true")

  test "policy limits are enforced and named":
    check_eval("(import $serde/[read_data SerdeError SerdePolicy]) " &
               "(import $str/[contains?]) " &
               "(try (read_data \"(serde_v1 [[[[1]]]])\" " &
               "               ^policy (SerdePolicy ^max_depth 2)) " &
               "catch SerdeError (contains? $err/.message \"max_depth\"))",
               "true")
    let deep = "(serde_v1 " & repeat("[", 20) & "1" & repeat("]", 20) & ")"
    check_eval("(import $serde/[read_data SerdeError SerdePolicy]) " &
               "(import $str/[contains?]) " &
               "(try (read_data " & geneString(deep) &
               "               ^policy (SerdePolicy ^max_depth 2)) " &
               "catch SerdeError " &
               "  (&& (contains? $err/.message \"parse\") " &
               "      (contains? $err/.message \"max_depth\")))",
               "true")
    check_eval("(import $serde/[read_data SerdeError SerdePolicy]) " &
               "(import $str/[contains?]) " &
               "(try (read_data \"(serde_v1 [1 2 3 4 5])\" " &
               "               ^policy (SerdePolicy ^max_nodes 3)) " &
               "catch SerdeError (contains? $err/.message \"max_nodes\"))",
               "true")
    check_eval("(import $serde/[read_data SerdeError SerdePolicy]) " &
               "(import $str/[contains?]) " &
               "(try (read_data \"(serde_v1 [a b c])\" " &
               "               ^policy (SerdePolicy ^max_symbols 2)) " &
               "catch SerdeError (contains? $err/.message \"max_symbols\"))",
               "true")
    check_eval("(import $serde/[read_data SerdeError SerdePolicy]) " &
               "(import $str/[contains?]) " &
               "(try (read_data \"(serde_v1 nil)\" " &
               "               ^policy (SerdePolicy ^max_bytes 5)) " &
               "catch SerdeError (contains? $err/.message \"max_bytes\"))",
               "true")

  test "envelope versioning is enforced":
    check_eval("(import $serde/[read_data SerdeError]) " &
               "(import $str/[contains?]) " &
               "(try (read_data \"(serde_v2 nil)\") " &
               "catch SerdeError " &
               "  (contains? $err/.message \"unsupported serde envelope\"))",
               "true")
    check_eval("(import $serde/[read_data SerdeError]) " &
               "(try (read_data \"[1 2]\") " &
               "catch SerdeError \"no-envelope\")",
               "\"no-envelope\"")

  test "unknown control tags and malformed shapes are rejected":
    check_eval("(import $serde/[read_data SerdeError]) " &
               "(import $str/[contains?]) " &
               "(try (read_data \"(serde_v1 (serde_bogus 1))\") " &
               "catch SerdeError (contains? $err/.message \"serde_bogus\"))",
               "true")
    check_eval("(import $serde/[read_data SerdeError]) " &
               "(try (read_data \"(serde_v1 (serde_range 1 2))\") " &
               "catch SerdeError \"bad-range\")",
               "\"bad-range\"")
    check_eval("(import $serde/[read_data SerdeError]) " &
               "(import $str/[contains?]) " &
               "(try (read_data \"(serde_v1 (serde_map false [\\\"a\\\" 1 \\\"a\\\" 2]))\") " &
               "catch SerdeError (contains? $err/.message \"duplicate key\"))",
               "true")
    check_eval("(import $serde/[read_data SerdeError]) " &
               "(import $str/[contains?]) " &
               "(try (read_data \"(serde_v1 (serde_set 1 1))\") " &
               "catch SerdeError (contains? $err/.message \"duplicate\"))",
               "true")
    check_eval("(import $serde/[read_data SerdeError]) " &
               "(import $str/[contains?]) " &
               "(try (read_data \"(serde_v1 (serde_set [1]))\") " &
               "catch SerdeError (contains? $err/.message \"hash-stable\"))",
               "true")

suite "spec — serde references (stage 3)":
  test "builtin function references round-trip by identity":
    check_eval("(import $serde/[write read]) " &
               "(== gene/str/join (read (write gene/str/join)))",
               "true")
    check_eval("(import $serde/[write read]) " &
               "(var f (read (write gene/str/join))) (f [\"a\" \"b\"] \"-\")",
               "\"a-b\"")

  test "builtin references carry a path but no module":
    check_eval("(import $serde/[write]) " &
               "(import $str/[contains?]) " &
               "(var t (write gene/str/join)) " &
               "[(contains? t \"serde_fn_ref\") (contains? t \"str/join\") " &
               " (contains? t \"^module\")]",
               "[true true false]")

  test "write_data refuses references":
    check_eval("(import $serde/[write_data SerdeError]) " &
               "(import $str/[contains?]) " &
               "(try (write_data gene/str/join) " &
               "catch SerdeError (contains? $err/.message \"not data\"))",
               "true")

  test "read_data refuses reference tags":
    check_eval("(import $serde/[write read_data SerdeError]) " &
               "(import $str/[contains?]) " &
               "(try (read_data (write gene/str/join)) " &
               "catch SerdeError (contains? $err/.message \"serde/read\"))",
               "true")

  test "unresolved module reference errors without loading":
    # Whether the host package cannot resolve the path at all (no library
    # target) or resolves it to an unloaded module, the reader raises before
    # loading anything, and the message names the module.
    check_eval("(import $serde/[read SerdeError]) " &
               "(import $str/[contains?]) " &
               "(try (read \"(serde_v1 (serde_type_ref ^module \\\"no/such\\\" " &
               "^path \\\"X\\\"))\") " &
               "catch SerdeError (contains? $err/.message \"no/such\"))",
               "true")

  test "reserved ref props are rejected":
    check_eval("(import $serde/[read SerdeError]) " &
               "(import $str/[contains?]) " &
               "(try (read \"(serde_v1 (serde_type_ref ^package \\\"p\\\" " &
               "^path \\\"X\\\"))\") " &
               "catch SerdeError (contains? $err/.message \"reserved\"))",
               "true")

  test "a reference resolving to the wrong kind errors":
    check_eval("(import $serde/[read SerdeError]) " &
               "(import $str/[contains?]) " &
               "(try (read \"(serde_v1 (serde_type_ref ^path \\\"gene/str/join\\\"))\") " &
               "catch SerdeError (contains? $err/.message \"not the expected kind\"))",
               "true")

  test "cells snapshot through serde/write, outside the equality guarantee":
    check_eval("(import $serde/[write read]) " &
               "(var c ($cell 41)) (var c2 (read (write c))) " &
               "[(c2 .get) (!= c c2)]",
               "[41 true]")

  test "write_data refuses cells; read_data refuses snapshot-cells":
    check_eval("(import $serde/[write_data SerdeError]) " &
               "(import $str/[contains?]) " &
               "(try (write_data ($cell 1)) " &
               "catch SerdeError (contains? $err/.message \"not data\"))",
               "true")
    check_eval("(import $serde/[write read_data SerdeError]) " &
               "(import $str/[contains?]) " &
               "(try (read_data (write ($cell 1))) " &
               "catch SerdeError (contains? $err/.message \"read_data\"))",
               "true")

  test "atomic cells never serialize":
    check_eval("(import $serde/[write SerdeError]) " &
               "(import $str/[contains?]) " &
               "(try (write ($atomic_cell 1)) " &
               "catch SerdeError (contains? $err/.message \"atomic\"))",
               "true")

suite "spec — qualified message spelling":
  test "Proto:msg names a protocol message":
    check_eval("(protocol P (message m [] : Str)) (type T ^props {}) " &
               "(impl P for T (message m [] : Str \"impl\")) " &
               "[((T) .P:m) ((T) .P:m)]",
               "[\"impl\" \"impl\"]")
    # `:` is its own node: `/` selects a member, `:` names a message, and the
    # two compile differently in value position.
    check_read("A:b", "(msg A b)")
    check_read("a/b", "(path a b)")

  test "a type cannot qualify a direct message send":
    check_eval("(type Dog ^props {} (message bark [] : Str \"woof\")) " &
               "(try ((Dog) .Dog:bark) " &
               "catch CallKindFault [$err/where $err/expected])",
               "[\"message qualifier\" \"Protocol\"]")

  test "a type cannot qualify a message value":
    check_eval("(type Dog ^props {} (message bark [] : Str \"woof\")) " &
               "(try Dog:bark " &
               "catch CallKindFault [$err/where $err/expected])",
               "[\"message qualifier\" \"Protocol\"]")

  test "Self:msg is the value spelling for a type-direct message":
    # `Self:msg` names no type and dispatches on the runtime receiver, so an
    # override wins and one value can be applied to unrelated receiver types.
    check_eval("(type Dog ^props {} (message bark [] : Str \"woof\")) " &
               "(type Pup : Dog (message bark [] : Str ^^override \"yip\")) " &
               "(type Cat ^props {} (message bark [] : Str \"meow\")) " &
               "(var xs [(Dog) (Pup) (Cat)]) " &
               "[((Pup) .bark) ((Pup) .Self:bark) " &
               " (($map ($to_stream xs) Self:bark) .into [])]",
               "[\"yip\" \"yip\" [\"woof\" \"yip\" \"meow\"]]")
    # A protocol qualifier still resolves a visible impl. The receiver is a user
    # type, not `Int`: an impl on a *built-in* type is keyed on an identity that
    # `gScalarTypes` hands out process-wide, so it stops resolving once a second
    # Application rebuilds the built-ins. That is a real bug, reproduced and
    # recorded separately; it is not what this test is about.
    check_eval("(protocol Shown (message show [] : Str)) " &
               "(type N ^props {^v Int} (impl Shown (message show [] : Str \"n\"))) " &
               "(var xs [(N ^v 1) (N ^v 2)]) " &
               "[((N ^v 3) .Shown:show) " &
               " (($map ($to_stream xs) Shown:show) .into [])]",
               "[\"n\" [\"n\" \"n\"]]")

  test "built-in type identity is process-wide, not per application":
    # An impl is keyed on the receiver's type, so two `Int` objects that do not
    # compare equal silently lose impls. Built-in surface types and the natives
    # they share with the lexical root are therefore built once per process.
    let app1 = newApplication(getCurrentDir())
    let s1 = newGlobalScope(app1)
    discard run(compileSource(
      "(protocol Shown (message show [] : Str)) " &
      "(impl Shown for Int (message show [] : Str \"int\"))"), s1)
    check run(compileSource("(5 .Shown:show)"), s1).print() == "\"int\""
    # Building a second application used to overwrite the type table and break
    # the first one's impls in a scope that had been working.
    let s2 = newGlobalScope(newApplication(getCurrentDir()))
    check run(compileSource("(5 .Shown:show)"), s1).print() == "\"int\""
    check run(compileSource("(same? Cell Cell)"), s2).print() == "true"
    # A native bound both into the root and into a type's message table has to
    # be one value in *every* application, not just the first.
    for (typeName, msg, rootName) in [("List", "size", "$size"),
                                      ("Node", "head", "$head"),
                                      ("List", "to_stream", "$to_stream"),
                                      ("Stream", "each", "$stream/each")]:
      check sharedNativeIdentity(s2, typeName, msg, rootName)
    check run(compileSource("[(($cell 7) .get) ([1 2 3] .size)]"),
              s2).print() == "[7 3]"

  test "Self is reserved":
    # `Self` denotes the receiver's type rather than binding one, so a program
    # may not declare it — otherwise the qualifier would mean two things.
    check_compile_error("(type Self ^props {})", "reserved")
    check_compile_error("(var Self 1)", "reserved")

  test "a delimited colon keeps its existing meanings":
    # annotation, general-map entry, and a trailing `^key:` are untouched: `:`
    # is structural only when glued between two symbol characters.
    check_eval("(var x : Int 5) x", "5")
    check_read("{^a: 1}", "{^a: 1}")
    check_eval("(fn f [n : Int] : Int n) (f 7)", "7")

suite "spec — declaration case":
  test "types and protocols are uppercase, namespaces lowercase":
    check_eval("(ns util (var x 1)) (type T ^props {}) (protocol P) 1", "1")
    check_compile_error("(ns Util (var x 1))", "must start lowercase")
    check_compile_error("(type thing ^props {})", "must start uppercase")
    check_compile_error("(protocol shown)", "must start uppercase")
    check_compile_error("(enum colour red)", "must start uppercase")

type DocBlock = object
  ## One ` ```gene ` fence in a Markdown file. `line` is the fence's own
  ## 1-based line, so a failure points at the block rather than the file.
  line: int
  src: string
  runnable: bool  ## fence spelled ` ```gene runnable `

iterator geneBlocks(path: string): DocBlock =
  ## The one definition of "a documented Gene example", shared by every check
  ## below so they cannot disagree about which blocks exist.
  var cur: seq[string]
  var start = 0
  var inBlock = false
  var runnable = false
  var lineNo = 0
  for line in readFile(path).splitLines():
    inc lineNo
    if not inBlock and line.startsWith("```gene"):
      inBlock = true
      runnable = "runnable" in line
      cur = @[]
      start = lineNo
    elif inBlock and line.startsWith("```"):
      if cur.len > 0:
        yield DocBlock(line: start, src: cur.join("\n"), runnable: runnable)
      inBlock = false
    elif inBlock:
      cur.add line

iterator documentationSources(): string =
  ## Public entry-point examples are held to the same contract as docs/.
  yield "README.md"
  for path in walkDirRec("docs"):
    if path.endsWith(".md"):
      yield path

suite "spec — documentation contract":
  test "referenced concrete example files exist":
    for source in documentationSources():
      let text = readFile(source)
      var at = 0
      while true:
        at = text.find("examples/", at)
        if at < 0:
          break
        var stop = at
        while stop < text.len and
            (text[stop].isAlphaNumeric or text[stop] in {'/', '_', '-', '.'}):
          inc stop
        let referenced = text[at ..< stop].strip(chars = {'.'})
        if referenced.endsWith(".gene") or referenced.endsWith(".md"):
          check fileExists(referenced)
        at = max(stop, at + 1)

  test "user guide examples never call a pruned stdlib name bare":
    # The standard library moved under the `gene` root (design §2.1), so a bare
    # `(println …)` in a ```gene block no longer resolves. Catch that
    # mechanically: a lowercase call head that is not a special form, not kept
    # bare by `staysBare`, and not declared somewhere in the same file must not
    # also name a `gene` member — if it does, the example needs `$`.
    let geneNs = newGlobalScope().lookup("gene")
    check geneNs.kind == vkNamespace
    let stdlib = geneNs.nsScope
    let forms = toHashSet(@CoreSpecialFormNames) +
      toHashSet(@["then", "elif", "else", "when", "catch", "ensure", "ctor",
                  "message", "in", "for", "from"])
    var offenders: seq[string]
    for path in documentationSources():
      let lines = readFile(path).splitLines()
      var blocks: seq[seq[string]]
      var cur: seq[string]
      var inBlock = false
      for line in lines:
        if line.startsWith("```gene"):
          inBlock = true
          cur = @[]
        elif line.startsWith("```"):
          if inBlock and cur.len > 0:
            blocks.add cur
          inBlock = false
        elif inBlock:
          cur.add line
      var declared: HashSet[string]
      for blk in blocks:
        for line in blk:
          for kw in ["(fn ", "(fn ", "(var ", "(let ", "(const ", "(macro ",
                     "(type ", "(enum ", "(protocol ", "(ns ", "(alias "]:
            var at = line.find(kw)
            while at >= 0:
              var i = at + kw.len
              var name = ""
              while i < line.len and line[i] notin {' ', ')', '\t', ']'}:
                name.add line[i]
                inc i
              if name.len > 0:
                declared.incl name
              at = line.find(kw, at + 1)
          # `(import ns/[a b:alias c])` binds those names locally too.
          if "(import " in line or "(import_impl " in line:
            let lb = line.find('[')
            if lb >= 0:
              var word = ""
              for ch in line[lb + 1 .. ^1]:
                if ch in {'a'..'z', 'A'..'Z', '0'..'9', '_', '?', '!'}:
                  word.add ch
                else:
                  if word.len > 0:
                    declared.incl word
                  word = ""
              if word.len > 0:
                declared.incl word
      for blk in blocks:
        # A block containing a template builds data nodes, whose heads are tags
        # (`(html (body …))`), not calls. Skip it rather than flag the tags.
        var isTemplate = false
        for line in blk:
          if '`' in line:
            isTemplate = true
        if isTemplate:
          continue
        for line in blk:
          var i = 0
          while i < line.len:
            if line[i] == '(' and i + 1 < line.len and
                line[i + 1] in {'a'..'z', '_'}:
              var j = i + 1
              var head = ""
              while j < line.len and line[j] notin {' ', ')', '\t'}:
                head.add line[j]
                inc j
              if head.len > 0 and head notin forms and head notin declared and
                  not staysBare(head) and stdlib.vars.hasKey(head):
                offenders.add path & ": (" & head & " …) -> ($" & head & " …)"
            inc i
    if offenders.len > 0:
      checkpoint offenders.join("\n")
    check offenders.len == 0

  test "every documented gene block parses":
    # design.md is unverified prose, and the two ways it rots are syntax and
    # semantics. Syntax is checkable over *all* blocks with no marking, because
    # a fragment still has to read: `{...}` is not a prop map, and `# ...`
    # comments to end of line, so `(when X # ...)` ate its own closing paren
    # and nothing noticed. Evaluation is opt-in below, because most blocks are
    # deliberately fragments.
    var offenders: seq[string]
    for path in documentationSources():
      for blk in geneBlocks(path):
        try:
          discard readAll(blk.src)
        except CatchableError as e:
          offenders.add path & ":" & $blk.line & "  " & e.msg.splitLines()[0]
    if offenders.len > 0:
      checkpoint offenders.join("\n")
    check offenders.len == 0

  test "documented gene blocks marked runnable run and print their result":
    # ```gene runnable is the opt-in: a block spelled that way is a claim that
    # it executes, and this is what makes the claim true. `Self` stayed broken
    # across a whole release because design.md §10's own normative example was
    # never run — marking an example is how a doc stops being prose.
    var offenders: seq[string]
    var ran = 0
    var compared = 0
    for path in documentationSources():
      for blk in geneBlocks(path):
        if not blk.runnable:
          continue
        inc ran
        # A trailing `# …` line is the block's value as `gene eval` prints
        # it. A block that prints shows its output there instead, so it only
        # has to run.
        let lines = blk.src.strip(leading = false).splitLines()
        let expected =
          if lines.len > 0 and lines[^1].startsWith("# ") and
              "$print" notin blk.src: lines[^1][2 .. ^1].strip()
          else: ""
        try:
          let value = run(compileSource(blk.src), newGlobalScope())
          if expected.len > 0:
            inc compared
            let got = value.print()
            if got != expected:
              offenders.add path & ":" & $blk.line & "  expected " &
                expected & ", got " & got
        except CatchableError as e:
          offenders.add path & ":" & $blk.line & "  " & e.msg.splitLines()[0]
    if offenders.len > 0:
      checkpoint offenders.join("\n")
    check offenders.len == 0
    # A marker that stops matching any block would make this vacuously green.
    check ran > 0
    check compared > 0

  test "runnable fences in a package book run in a scratch package that depends on it":
    # A package's `docs/book/` documents code that is reached as a dependency,
    # so a fence there runs the way a user runs it: inside a package that
    # depends on this one by relative path and imports it through an alias. The
    # fence is the body of `(var doc_value (do …))`; its trailing `# …` line
    # is the printed value. The package's selected resources are installed the
    # way `gene run <application>` installs them.
    var packageDirs: seq[string]
    for kind, path in walkDir("src/genex"):
      if kind == pcDir and fileExists(path / "package.gene"):
        packageDirs.add path
    packageDirs.add "examples/cordis"
    packageDirs.add "examples/gene-harness"
    packageDirs.sort()
    var offenders: seq[string]
    var ran = 0
    var compared = 0
    for dir in packageDirs:
      let bookDir = dir / "docs" / "book"
      if not dirExists(bookDir):
        continue
      let manifest = readAll(readFile(dir / "package.gene"),
                             dir / "package.gene")[0]
      let name = manifest.mapEntries["name"].strVal
      let version = manifest.mapEntries["version"].strVal
      let alias = name.split('/')[^1]
      var chapters: seq[string]
      for path in walkFiles(bookDir / "*.md"):
        chapters.add path
      chapters.sort()
      for path in chapters:
        for blk in geneBlocks(path):
          if not blk.runnable:
            continue
          inc ran
          let lines = blk.src.strip(leading = false).splitLines()
          let hasValue = lines.len > 0 and lines[^1].startsWith("# ") and
            "$print" notin blk.src
          let expected = if hasValue: lines[^1][2 .. ^1].strip() else: ""
          let body = if hasValue: lines[0 ..< lines.len - 1].join("\n")
                     else: blk.src
          let scratch = getCurrentDir() / "build" / "doc_fences" / alias
          if dirExists(scratch):
            removeDir(scratch)
          createDir(scratch / "src")
          writeFile(scratch / "package.gene",
            "{^format 1 ^name \"docs/fence\" ^version \"0.0.0\"\n" &
            " ^applications [(application \"main\" ^entry \"src/main.gene\")]\n" &
            " ^dependencies {^" & alias & " (dep \"" & name & "\" \"" &
            version & "\" ^path \"" &
            relativePath(getCurrentDir() / dir, scratch) & "\")}}\n")
          writeFile(scratch / "src" / "main.gene",
            "(var doc_value (do\n" & body & "\n))\n")
          try:
            let entry = scratch / "src" / "main.gene"
            let app = newApplicationForEntryFile(entry)
            let pkg = app.locatePackage(alias)
            if pkg.hasLibrary:
              for recipe in pkg.library.uses:
                var files: seq[string]
                try:
                  files = pkg.resourceRecipeFiles(recipe)
                except PackageError:
                  continue
                for file in files:
                  let bytes = readFile(pkg.root / file)
                  app.installPackageResource(pkg.id, file,
                    "sha256:" & sha256Hex(bytes), int64(bytes.len))
            let module = app.loadFileModule(entry)
            let nsScope = module.moduleRootNamespace.nsScope
            nsScope.materializeMirroredVars()
            let got = nsScope.vars["doc_value"].print()
            if hasValue:
              inc compared
              if got != expected:
                offenders.add path & ":" & $blk.line & "  expected " &
                  expected & ", got " & got
          except CatchableError as e:
            offenders.add path & ":" & $blk.line & "  " & e.msg.splitLines()[0]
          removeDir(scratch)
    if offenders.len > 0:
      checkpoint offenders.join("\n")
    check offenders.len == 0
    # Without a runnable fence in a package book the check proves nothing.
    check ran > 0
    check compared > 0

suite "spec — Tier 0 HTML renderer (transpile proposal P0)":
  test "html/render escapes text and attributes through the public namespace":
    check_eval(
      "(import $html/[render]) " &
      "(render `(div ^title \"a&\\\"b\" \"x < y\"))",
      "\"<div title=\\\"a&amp;&quot;b\\\">x &lt; y</div>\"")

  test "html/render handles boolean attrs, void tags, and raw-text elements":
    check_eval(
      "(import $html/[render]) " &
      "(render `(div ^^hidden ^!draggable ^data-ok true " &
      "(input ^^required ^value \"x\") " &
      "(style \"a>b&c\") " &
      "(script \"if (a < b) x = \\\"</script>\\\";\")))",
      "\"<div hidden draggable=\\\"false\\\" data-ok=\\\"true\\\">" &
      "<input required value=\\\"x\\\"><style>a>b&c</style>" &
      "<script>if (a < b) x = \\\"<\\\\/script>\\\";</script></div>\"")

  test "html/render rejects children on a void element":
    check_eval_error(
      "(import $html/[render]) (render `(br \"not allowed\"))",
      "void element 'br' cannot have children")

suite "spec — Tier 0 CSS data DSL (transpile proposal P0)":
  test "css/render preserves declaration order and lowers nested rules":
    let expected =
      ".card {\n" &
      "  display: -webkit-box;\n" &
      "  display: flex;\n" &
      "  --brand: #fff;\n" &
      "}\n" &
      ".card:hover {\n" &
      "  background: #000;\n" &
      "}\n" &
      "@media (max-width: 600px) {\n" &
      "  .card {\n" &
      "    padding: 12px;\n" &
      "  }\n" &
      "}\n"
    check_eval(
      "(import $css/[css rule decl media render]) " &
      "(render (css " &
      "  (rule \".card\" " &
      "    (decl display \"-webkit-box\") " &
      "    (decl display \"flex\") " &
      "    (decl \"--brand\" \"#fff\") " &
      "    (rule \"&:hover\" (decl background \"#000\"))) " &
      "  (media \"(max-width: 600px)\" " &
      "    (rule \".card\" (decl padding \"12px\")))))",
      newStr(expected).print())

  test "css/scoped generates deterministic classes from meta-blind data":
    let value = run(compileSource(
      "(import $css/[scoped class_name render]) " &
      "(var a (scoped \"card\" " &
      "  (quote #(css @note \"first\" #(rule \"&\" #(decl color \"red\")))))) " &
      "(var b (scoped \"card\" " &
      "  (quote #(css @note \"second\" #(rule \"&\" #(decl color \"red\")))))) " &
      "(var c (scoped \"card\" " &
      "  (quote #(css #(rule \"&\" #(decl color \"blue\")))))) " &
      "[(== (class_name a) (class_name b)) " &
      " (! (== (class_name a) (class_name c))) " &
      " (class_name a) (render a)]"), newGlobalScope())
    check value.kind == vkList
    check value.listItems[0] == TRUE
    check value.listItems[1] == TRUE
    let className = value.listItems[2].strVal
    check className.startsWith("card__")
    check value.listItems[3].strVal ==
      "." & className & " {\n  color: red;\n}\n"

  test "css/scoped rewrites local keyframe declarations and references":
    let value = run(compileSource(
      "(import $css/[css scoped class_name rule decl keyframes frame render]) " &
      "(var styles (scoped \"pulse\" (css " &
      "  (keyframes \"fade\" " &
      "    (frame \"from\" (decl opacity 0)) " &
      "    (frame \"to\" (decl opacity 1))) " &
      "  (rule \"&\" (decl animation_name \"fade\") " &
      "    (decl color \"fade\"))))) " &
      "[(class_name styles) (render styles)]"), newGlobalScope())
    let className = value.listItems[0].strVal
    let digest = className.split("__")[^1]
    let cssText = value.listItems[1].strVal
    check "@keyframes fade__" & digest & " {" in cssText
    check "animation-name: fade__" & digest & ";" in cssText
    check "color: fade;" in cssText

suite "spec — application event bus (archive/docs/stdlib.md)":
  const orderFamily =
    "(ns order " &
    "  (type Event : $event/Event) " &
    "  (type Placed : Event ^props {^order_id Str}) " &
    "  (type Shipped : Event ^props {^order_id Str})) "

  test "a typed event is subscribed and published through a bus":
    check_eval(
      "(import gene/event/[Bus]) " &
      "(type PaymentReceived : $event/Event " &
      "  ^props {^payment_id Str ^amount F64}) " &
      "(var seen ($cell nil)) " &
      "(fn record [e : PaymentReceived] (seen .set e/payment_id)) " &
      "(var bus (Bus)) " &
      "(bus .subscribe PaymentReceived record) " &
      "(var r (bus .publish (PaymentReceived ^payment_id \"p_1\" " &
      "                                       ^amount 50.0))) " &
      "[r/matched r/delivered r/failed seen/.get]",
      "[1 1 0 \"p_1\"]")

  test "only event/Event descendants can be published":
    check_eval(
      "(type NotAnEvent ^props {^x Int}) " &
      "(var bus ($event/Bus)) " &
      "(try (bus .publish (NotAnEvent ^x 1)) " &
      "  catch EventTypeError $err/.message)",
      "\"publish expects an event/Event descendant, got type NotAnEvent; " &
      "declare the event type with : $event/Event\"")

  test "a family base type recursively matches its nominal descendants":
    check_eval(orderFamily &
      "(var hits ($cell [])) " &
      "(fn note [e] (hits/.get .push \"x\")) " &
      "(var bus ($event/Bus)) " &
      "(bus .subscribe order/Event note) " &
      "(bus .subscribe $event/Event note) " &
      "(bus .publish (order/Placed ^order_id \"o1\")) " &
      "(bus .publish (order/Shipped ^order_id \"o1\")) " &
      "(hits/.get .size)",
      "4")

  test "event/exact excludes descendants":
    check_eval(orderFamily &
      "(type Rush : order/Placed) " &
      "(var hits ($cell 0)) " &
      "(fn note [e] (hits .set (+ hits/.get 1))) " &
      "(var bus ($event/Bus)) " &
      "(bus .subscribe ($event/exact order/Placed) note) " &
      "(bus .publish (Rush ^order_id \"o1\")) " &
      "(var after_descendant hits/.get) " &
      "(bus .publish (order/Placed ^order_id \"o2\")) " &
      "[after_descendant hits/.get]",
      "[0 1]")

  test "a concrete type selector still matches its own descendants":
    check_eval(orderFamily &
      "(type Rush : order/Placed) " &
      "(var hits ($cell 0)) " &
      "(fn note [e] (hits .set (+ hits/.get 1))) " &
      "(var bus ($event/Bus)) " &
      "(bus .subscribe order/Placed note) " &
      "(bus .publish (Rush ^order_id \"o1\")) " &
      "hits/.get",
      "1")

  test "matching preserves subscription order across exact and family buckets":
    check_eval(orderFamily &
      "(var log ($cell [])) " &
      "(fn note [tag] (log/.get .push tag)) " &
      "(fn family [e] (note \"family\")) " &
      "(fn concrete [e] (note \"concrete\")) " &
      "(fn exact [e] (note \"exact\")) " &
      "(var bus ($event/Bus)) " &
      "(bus .subscribe order/Placed concrete) " &
      "(bus .subscribe ($event/exact order/Placed) exact) " &
      "(bus .subscribe order/Event family) " &
      "(bus .publish (order/Placed ^order_id \"o1\")) " &
      "log/.get",
      "[\"concrete\" \"exact\" \"family\"]")

  test "event matching uses declaration identity, not printed names":
    # Two separately declared types with the same printed path are different
    # events, so a subscription to one never sees the other (§6.4).
    check_eval(
      "(ns a (type Ping : $event/Event)) " &
      "(ns b (type Ping : $event/Event)) " &
      "(var hits ($cell 0)) " &
      "(fn note [e] (hits .set (+ hits/.get 1))) " &
      "(var bus ($event/Bus)) " &
      "(bus .subscribe a/Ping note) " &
      "(bus .publish (b/Ping)) " &
      "(var after_other hits/.get) " &
      "(bus .publish (a/Ping)) " &
      "[after_other hits/.get]",
      "[0 1]")

  test "separate overlapping subscriptions invoke the handler separately":
    check_eval(orderFamily &
      "(var hits ($cell 0)) " &
      "(fn note [e] (hits .set (+ hits/.get 1))) " &
      "(var bus ($event/Bus)) " &
      "(bus .subscribe order/Event note) " &
      "(bus .subscribe order/Placed note) " &
      "(var r (bus .publish (order/Placed ^order_id \"o1\"))) " &
      "[r/matched hits/.get]",
      "[2 2]")

  test "subscribe rejects a handler too narrow for its selector":
    check_eval(orderFamily &
      "(fn narrow [e : order/Placed] e) " &
      "(var bus ($event/Bus)) " &
      "(try (bus .subscribe order/Event narrow) " &
      "  catch EventTypeError $err/.message)",
      "\"handler parameter type Placed cannot accept every event Event " &
      "matches; widen the parameter to Event or subscribe to Placed instead\"")

  test "an unannotated handler parameter accepts any event":
    check_eval(orderFamily &
      "(fn wide [e] 1) " &
      "(var bus ($event/Bus)) " &
      "(bus .subscribe order/Event wide) " &
      "(var r (bus .publish (order/Placed ^order_id \"o1\"))) " &
      "r/delivered",
      "1")

  test "subscribe rejects a selector that is not an event type":
    check_eval(
      "(type NotAnEvent) " &
      "(fn h [e] e) " &
      "(var bus ($event/Bus)) " &
      "(try (bus .subscribe NotAnEvent h) " &
      "  catch EventTypeError $err/.message)",
      "\"subscribe expects an event/Event descendant type, a union of them, " &
      "or an event/Matcher from event/exact\"")

  test "publish delivers a frozen copy, leaving the publisher's value mutable":
    check_eval(orderFamily &
      "(var seen ($cell nil)) " &
      "(fn capture [e] (seen .set e)) " &
      "(var bus ($event/Bus)) " &
      "(bus .subscribe order/Placed capture) " &
      "(var e (order/Placed ^order_id \"o_1\")) " &
      "(bus .publish e) " &
      "(set e/order_id \"o_2\") " &
      "(var delivered seen/.get) " &
      "[e/order_id delivered/order_id]",
      "[\"o_2\" \"o_1\"]")

  test "every subscriber receives the same frozen value":
    check_eval(orderFamily &
      "(var first ($cell nil)) (var second ($cell nil)) " &
      "(fn a [e] (first .set e)) " &
      "(fn b [e] (second .set e)) " &
      "(var bus ($event/Bus)) " &
      "(bus .subscribe order/Placed a) " &
      "(bus .subscribe order/Placed b) " &
      "(bus .publish (order/Placed ^order_id \"o1\")) " &
      "(same? first/.get second/.get)",
      "true")

  test "cancellation is explicit and idempotent":
    check_eval(orderFamily &
      "(fn h [e] e) " &
      "(var bus ($event/Bus)) " &
      "(var s (bus .subscribe order/Placed h)) " &
      "(var first s/.cancel) " &
      "(var second s/.cancel) " &
      "(var r (bus .publish (order/Placed ^order_id \"o1\"))) " &
      "[first second s/.active? r/matched]",
      "[true false false 0]")

  test "a subscription added during publication starts with the next event":
    check_eval(orderFamily &
      "(var hits ($cell 0)) " &
      "(fn late [e] (hits .set (+ hits/.get 1))) " &
      "(var bus ($event/Bus)) " &
      "(fn adder [e] (bus .subscribe order/Placed late)) " &
      "(bus .subscribe order/Placed adder) " &
      "(bus .publish (order/Placed ^order_id \"o1\")) " &
      "(var during hits/.get) " &
      "(bus .publish (order/Placed ^order_id \"o2\")) " &
      "[during hits/.get]",
      "[0 1]")

  test "a one-shot subscription is consumed before its handler runs":
    # §14.2: nested publication of the same event must not invoke it twice.
    check_eval(orderFamily &
      "(var hits ($cell 0)) " &
      "(var bus ($event/Bus)) " &
      "(fn warm [e] " &
      "  (hits .set (+ hits/.get 1)) " &
      "  (if (< hits/.get 3) " &
      "    (bus .publish (order/Placed ^order_id \"nested\")))) " &
      "(bus .subscribe order/Placed warm ^^once) " &
      "(bus .publish (order/Placed ^order_id \"o1\")) " &
      "[hits/.get bus/.subscription_count]",
      "[1 0]")

  test "nested publication is depth-first":
    check_eval(
      "(type Outer : $event/Event) (type Inner : $event/Event) " &
      "(var log ($cell [])) " &
      "(fn note [tag] (log/.get .push tag)) " &
      "(var bus ($event/Bus)) " &
      "(fn inner [e] (note \"inner\")) " &
      "(fn outer_a [e] (note \"a-start\") (bus .publish (Inner)) " &
      "  (note \"a-end\")) " &
      "(fn outer_b [e] (note \"b\")) " &
      "(bus .subscribe Inner inner) " &
      "(bus .subscribe Outer outer_a) " &
      "(bus .subscribe Outer outer_b) " &
      "(bus .publish (Outer)) " &
      "log/.get",
      "[\"a-start\" \"inner\" \"a-end\" \"b\"]")

  test "nested publication past the bus limit raises EventRecursionError":
    # The guard fires at the innermost publish, before dispatching the nested
    # event; under the default policy the outer publications then report it as
    # the handler failure it is.
    check_eval(
      "(type Ping : $event/Event) " &
      "(var bus ($event/Bus ^nesting_limit 2)) " &
      "(fn recurse [e] (bus .publish (Ping))) " &
      "(bus .subscribe Ping recurse) " &
      "(try (bus .publish (Ping)) " &
      "  catch EventPublishError " &
      "    (var inner $err/errors/.first) " &
      "    (var innermost inner/errors/.first) " &
      "    [$err/errors/.size innermost/limit])",
      "[1 2]")

  test "handler failures do not prevent later handlers from running":
    check_eval(
      "(type Ping : $event/Event) " &
      "(var ran ($cell false)) " &
      "(fn boom [e] (fail (Error ^_msg \"nope\"))) " &
      "(fn ok [e] (ran .set true)) " &
      "(var bus ($event/Bus ^error_policy $event/collect)) " &
      "(bus .subscribe Ping boom) " &
      "(bus .subscribe Ping ok) " &
      "(var r (bus .publish (Ping))) " &
      "[r/matched r/delivered r/failed ran/.get r/errors/.size]",
      "[2 1 1 true 1]")

  test "raise_after is the default and reports the ordered failures":
    check_eval(
      "(type Ping : $event/Event) " &
      "(fn boom [e] (fail (Error ^_msg \"nope\"))) " &
      "(var bus ($event/Bus)) " &
      "(bus .subscribe Ping boom) " &
      "(try (bus .publish (Ping)) " &
      "  catch EventPublishError " &
      "    [$err/failed $err/errors/.size])",
      "[1 1]")

  test "EventSink:emit reports handler failures under collect too":
    # §7.2: choosing `collect` for an attached observation bus must not hide
    # handler failures at the sink boundary.
    check_eval(
      "(type Ping : $event/Event) " &
      "(fn boom [e] (fail (Error ^_msg \"nope\"))) " &
      "(var bus ($event/Bus ^error_policy $event/collect)) " &
      "(bus .subscribe Ping boom) " &
      "(var collected (bus .publish (Ping))) " &
      "(var emitted (try (bus .EventSink:emit (Ping)) " &
      "  catch EventPublishError $err/failed)) " &
      "[collected/failed emitted]",
      "[1 1]")

  test "close is idempotent, releases handlers, and rejects later use":
    check_eval(orderFamily &
      "(fn h [e] e) " &
      "(var bus ($event/Bus)) " &
      "(var s (bus .subscribe order/Placed h)) " &
      "(var first bus/.close) " &
      "(var second bus/.close) " &
      "[first second bus/.closed? bus/.subscription_count " &
      " s/.cancel " &
      " (try (bus .publish (order/Placed ^order_id \"o1\")) " &
      "   catch EventBusClosedError \"closed\") " &
      " (try (bus .subscribe order/Placed h) " &
      "   catch EventBusClosedError \"closed\")]",
      "[true false true 0 false \"closed\" \"closed\"]")

  test "a recording sink collects the events emitted to it":
    check_eval(
      "(type Ping : $event/Event ^props {^n Int}) " &
      "(var rec ($event/RecordingSink)) " &
      "(rec .EventSink:emit (Ping ^n 1)) " &
      "(rec .EventSink:emit (Ping ^n 2)) " &
      "(var before rec/.events/.size) " &
      "rec/.clear " &
      "[before rec/.events/.size]",
      "[2 0]")

  test "a composite sink fans out in order and the null sink discards":
    check_eval(
      "(type Ping : $event/Event ^props {^n Int}) " &
      "(var rec ($event/RecordingSink)) " &
      "(var bus ($event/Bus)) " &
      "(var hits ($cell 0)) " &
      "(fn note [e] (hits .set (+ hits/.get 1))) " &
      "(bus .subscribe Ping note) " &
      "(var sink ($event/CompositeSink [rec bus ($event/NullSink)])) " &
      "(sink .EventSink:emit (Ping ^n 1)) " &
      "[rec/.events/.size hits/.get sink/.sinks/.size]",
      "[1 1 3]")

  test "a union selector matches every alternative and nothing else":
    check_eval(orderFamily &
      "(type Other : $event/Event) " &
      "(var hits ($cell [])) " &
      "(fn note [e] ((hits .get) .push \"x\")) " &
      "(var bus ($event/Bus)) " &
      "(bus .subscribe (| order/Placed order/Shipped) note) " &
      "(bus .publish (order/Placed ^order_id \"o1\")) " &
      "(bus .publish (order/Shipped ^order_id \"o1\")) " &
      "(bus .publish (Other)) " &
      "(var got (hits .get)) got/.size",
      "2")

  test "a union subscription is one subscription, invoked once":
    # §6.3 makes *separate* overlapping subscriptions fire separately and
    # forbids deduplication, so a union must not be N subscriptions: an event
    # matching two alternatives would then invoke the handler twice.
    check_eval(orderFamily &
      "(type Rush : order/Placed) " &
      "(var hits ($cell 0)) " &
      "(fn note [e] (hits .set (+ (hits .get) 1))) " &
      "(var bus ($event/Bus)) " &
      "(var s (bus .subscribe (| order/Placed Rush) note)) " &
      "(var r (bus .publish (Rush ^order_id \"o1\"))) " &
      "[bus/.subscription_count r/matched (hits .get)]",
      "[1 1 1]")

  test "cancelling a union subscription unhooks every alternative":
    check_eval(orderFamily &
      "(var hits ($cell 0)) " &
      "(fn note [e] (hits .set (+ (hits .get) 1))) " &
      "(var bus ($event/Bus)) " &
      "(var s (bus .subscribe (| order/Placed order/Shipped) note)) " &
      "s/.cancel " &
      "(bus .publish (order/Placed ^order_id \"o1\")) " &
      "(bus .publish (order/Shipped ^order_id \"o1\")) " &
      "[(hits .get) bus/.subscription_count]",
      "[0 0]")

  test "an alias naming a union selects the same way":
    # `(| A B)` holds evaluated types; `(alias U (| A B))` holds the syntax, so
    # its members arrive as symbols. Both spellings have to name one thing.
    check_eval(orderFamily &
      "(alias Interesting (| order/Placed order/Shipped)) " &
      "(var hits ($cell 0)) " &
      "(fn note [e] (hits .set (+ (hits .get) 1))) " &
      "(var bus ($event/Bus)) " &
      "(bus .subscribe Interesting note) " &
      "(bus .publish (order/Placed ^order_id \"o1\")) " &
      "(bus .publish (order/Shipped ^order_id \"o1\")) " &
      "(hits .get)",
      "2")

  test "a nested union selector flattens":
    check_eval(orderFamily &
      "(type Other : $event/Event) " &
      "(alias Two (| order/Placed order/Shipped)) " &
      "(var hits ($cell 0)) " &
      "(fn note [e] (hits .set (+ (hits .get) 1))) " &
      "(var bus ($event/Bus)) " &
      "(bus .subscribe (| Two Other) note) " &
      "(bus .publish (order/Placed ^order_id \"o1\")) " &
      "(bus .publish (order/Shipped ^order_id \"o1\")) " &
      "(bus .publish (Other)) " &
      "(hits .get)",
      "3")

  test "a union selector survives a cyclic or duplicated alias":
    check_eval(orderFamily &
      "(alias Cyclic (| order/Placed Cyclic)) " &
      "(fn h [e] 1) " &
      "(var bus ($event/Bus)) " &
      "(try (bus .subscribe Cyclic h) catch Fault \"raised\")",
      "\"raised\"")
    # A repeated alternative is still one subscription matched once.
    check_eval(orderFamily &
      "(alias Twice (| order/Placed order/Placed)) " &
      "(fn h [e] 1) " &
      "(var bus ($event/Bus)) " &
      "(bus .subscribe Twice h) " &
      "(var r (bus .publish (order/Placed ^order_id \"o1\"))) " &
      "[bus/.subscription_count r/matched r/delivered]",
      "[1 1 1]")

  test "a union selector rejects a non-event alternative":
    check_eval(orderFamily &
      "(fn h [e] 1) " &
      "(var bus ($event/Bus)) " &
      "(try (bus .subscribe (| order/Placed Str) h) " &
      "  catch EventTypeError \"rejected\")",
      "\"rejected\"")

  test "a handler must accept every alternative of a union selector":
    check_eval(orderFamily &
      "(fn narrow [e : order/Placed] e) " &
      "(var bus ($event/Bus)) " &
      "(try (bus .subscribe (| order/Placed order/Shipped) narrow) " &
      "  catch EventTypeError $err/.message)",
      "\"handler parameter type Placed cannot accept every event Shipped " &
      "matches; widen the parameter to Shipped or subscribe to Placed " &
      "instead\"")
    check_eval(orderFamily &
      "(fn wide [e : order/Event] e) " &
      "(var bus ($event/Bus)) " &
      "(bus .subscribe (| order/Placed order/Shipped) wide) " &
      "bus/.subscription_count",
      "1")

  test "a bus cannot be frozen, sent, or published as an event":
    check_eval(
      "(try ($freeze ($event/Bus)) catch Fault $err/.message)",
      "\"freeze cannot freeze event/Bus\"")

  test "a bus is lane-owned and usable from any fiber on that lane":
    # §9.1. Root-lane fibers are one lane, so a bus is usable across them; the
    # cross-lane refusal needs a real second thread and is pinned by
    # tests/test_native_api_threads.nim.
    check_eval(
      "(type Ping : $event/Event) " &
      "(var hits ($cell 0)) " &
      "(fn note [e] (hits .set (+ (hits .get) 1))) " &
      "(var bus ($event/Bus)) " &
      "(bus .subscribe Ping note) " &
      "(await (spawn (bus .publish (Ping)))) " &
      "(scope (var t (spawn (bus .publish (Ping)))) (await t)) " &
      "(bus .publish (Ping)) " &
      "(hits .get)",
      "3")

  test "event is a namespace under gene, never a bare root":
    # `event` is not kept bare, so `$event/Bus` and
    # `(import gene/event/[Bus])` work and bare `event/Bus` does not (§7).
    check_eval("(($event/Bus) .closed?)", "false")
    check_eval("(import gene/event/[Bus]) ((Bus) .closed?)", "false")
    check_eval_error("(event/Bus)", "event")

suite "spec — lexical path library":
  test "joining and normalizing preserve relative parents":
    check_eval("(import $fs/path/[join normalize]) " &
               "[(join \"a\" \"b\" \"..\" \"c\") " &
               " (normalize \"a//./b/../c\") " &
               " (normalize \"../../a\") " &
               " (normalize \"/../../a\")]",
               "[\"a/c\" \"a/c\" \"../../a\" \"/a\"]")

  test "components and relative paths are lexical":
    check_eval("(import $fs/path/[parent name extension relative]) " &
               "[(parent \"a/b\") (parent \"/\") " &
               " (name \"a/b/\") (name \"/\") " &
               " (extension \".bashrc\") (extension \"a.txt\") " &
               " (relative \"/a/b/c\" \"/a/d\")]",
               "[\"a\" \"/\" \"b\" \"\" \"\" \".txt\" \"../b/c\"]")

  test "incompatible roots and absolute later components fail before work":
    check_eval("(import $fs/path/[join relative PathError]) " &
               "[(try (join \"a\" \"/b\") false catch PathError true) " &
               " (try (relative \"a\" \"/a\") false catch PathError true) " &
               " (try (relative \"../a\" \"b\") false catch PathError true)]",
               "[true true true]")

suite "spec — bounded filesystem walking":
  test "ordered lazy traversal and depth bounds":
    let dir = getTempDir() / ("gene-walk-spec-" & $getCurrentProcessId())
    if dirExists(dir): removeDir(dir)
    createDir(dir)
    createDir(dir / "a")
    writeFile(dir / "a" / "x.txt", "x")
    writeFile(dir / "b.txt", "bb")
    check_eval("(($fs/walk " & geneString(dir) & ") " &
               " => /relative_path -> $into [])",
               "[\"a\" \"a/x.txt\" \"b.txt\"]")
    check_eval("(($fs/walk " & geneString(dir) & " ^max_depth 1) " &
               " => /relative_path -> $into [])",
               "[\"a\" \"b.txt\"]")
    check_eval("(try ($fs/walk " & geneString(dir) &
               " ^max_entries_per_dir 1) false catch FsLimitError true)",
               "true")
    check_eval("(try (($fs/walk " & geneString(dir) &
               " ^max_entries_total 2) -> $into []) false " &
               " catch FsLimitError true)", "true")
    check_eval("(let s ($fs/walk " & geneString(dir) & ")) " &
               "(s .next) (s .close) (s .has_next)", "false")

  when defined(posix):
    test "a followed link to an ancestor reports a cycle":
      let dir = getTempDir() / ("gene-walk-cycle-spec-" & $getCurrentProcessId())
      if dirExists(dir): removeDir(dir)
      createDir(dir)
      createDir(dir / "a")
      createSymlink(dir, dir / "a" / "back")
      check_eval("(try (($fs/walk " & geneString(dir) &
                 " ^^follow_symlinks) -> $into []) false " &
                 " catch FsError true)", "true")

suite "spec — CSV data library":
  test "headers and quoted records preserve only string field values":
    check_eval("($csv/parse_rows \"name,count\\r\\nAda,3\\r\\n\" ^^headers)",
               "[{^name \"Ada\" ^count \"3\"}]")
    check_eval("($csv/parse_rows \"\\\"a,b\\\",\\\"c\\\"\\\"d\\\"\\n\\n\")",
               "[[\"a,b\" \"c\\\"d\"] [\"\"]]")
    check_eval("($csv/parse_rows \"\")", "[]")

  test "CSV writer quotes only fields that need it":
    check_eval("($binary/to_str ($csv/encode_row [\"a,b\" \"c\\\"d\"]))",
               "\"\\\"a,b\\\",\\\"c\\\"\\\"d\\\"\\r\\n\"")

  test "invalid quoting, headers and configured limits are typed failures":
    check_eval("(try ($csv/parse_rows \"\\\"a\\\"x\") false " &
               " catch CsvError [$err/offset $err/record $err/field])",
               "[4 1 1]")
    check_eval("(try ($csv/parse_rows \"a,a\\n1,2\" ^^headers) false " &
               " catch CsvError true)", "true")
    check_eval("(try ($csv/parse_rows \"abcd\" ^max_record_bytes 2) false " &
               " catch CsvError true)", "true")
    check_eval("(try ($csv/parse_rows \"a\\rb\") false " &
               " catch CsvError true)", "true")

suite "spec — naming convention":
  test "registered names use underscores and reserve trailing bang":
    # The stdlib naming convention is snake_case. Walk every binding reachable
    # from the global scope (namespaces recursively, protocol message names)
    # and reject any registered name containing a hyphen. Wire-format strings
    # (HTTP header names, MIME types) are not bindings and stay untouched.
    var offenders: seq[string]
    var seen: HashSet[uint64]
    var stack = @[("", newGlobalScope())]
    while stack.len > 0:
      let (prefix, scope) = stack.pop()
      if scope == nil:
        continue
      scope.materializeMirroredVars()
      let scopeVars {.cursor.} = scope.vars
      for name, v in scopeVars:
        let qual = if prefix.len > 0: prefix & "/" & name else: name
        if '-' in name or (name.len > 1 and name.endsWith("!")):
          offenders.add qual
        if v.kind == vkNamespace and not seen.containsOrIncl(v.bits):
          stack.add((qual, v.nsScope))
        elif v.kind == vkProtocol and not seen.containsOrIncl(v.bits):
          for msgName, _ in v.protocolMessages:
            if '-' in msgName or
                (msgName.len > 1 and msgName.endsWith("!")):
              offenders.add qual & "/" & msgName
    sort(offenders)
    check offenders == newSeq[string]()

suite "spec — runtime fast paths keep ordinary semantics":
  # Each expectation was produced by the runtime before the fast paths existed
  # (benchmarks/baselines/2026-10-11-general-runtime). A case fails when a
  # shortcut — an operator opcode, a lookup cache, the JSON codec — stops
  # agreeing with the general path it stands in for.
  test "remainder and division of small Ints truncate toward zero":
    check_eval("""[(// 17 5) (// -17 5) (// 17 -5) (// -17 -5) (// 0 3) (// 5 -1) (/ 17 5) (/ -17 5) (/ 17 -5) (/ 7 -1)]""",
               """[2 -2 2 -2 0 0 3 -3 -3 -7]""")

  test "remainder and division widen past the small Int range":
    check_eval("""[(// 9223372036854775807 10) (// 140737488355328 7) (/ (* 140737488355328 2) -1) (/ (- 0 140737488355328) -1)]""",
               """[7 4 -281474976710656 140737488355328]""")

  test "remainder and division keep their Float and n-ary rules":
    check_eval("""[(/ 7.0 2) (// 7.5 2) (/ 100 5 2)]""",
               """[3.5 1.5 10]""")

  test "equality operators compare small Ints and fall back for everything else":
    check_eval("""[(== 1 1) (== 1 2) (!= 1 1) (!= 1 2) (== 1 1.0) (== "a" "a") (!= "a" "b") (== [1 2] [1 2]) (== 1 1 2) (== nil nil)]""",
               """[true false false true false true true true false true]""")

  test "a zero divisor is still an error on the fast path":
    check_eval("""[(try (/ 1 0) catch Fault $err/.message) (try (// 1 0) catch Fault $err/.message) (try (do (var z 0) (// 9 z)) catch Fault $err/.message) (try (// "a" 2) catch Fault $err/.message)]""",
               """["division by zero" "division by zero" "division by zero" "// expects numbers, got vkString"]""")

  test "a module-level operator definition wins over the built-in":
    check_eval("""(fn // [a b] "mine") (fn == [a b] "same") [(// 9 2) (== 1 2)]""",
               """["mine" "same"]""")

  test "a local operator binding wins over the built-in":
    check_eval("""(fn f [] (let == (fn [a b] "local eq")) (let / (fn [a b] "local div")) [(== 1 1) (/ 9 2)]) (f)""",
               """["local eq" "local div"]""")

  test "operators remain first-class values":
    check_eval("""(var ops [== != // /]) (fn apply2 [f a b] (f a b)) [(ops/0 3 3) (ops/1 3 3) (ops/2 9 4) (ops/3 9 4) (apply2 // 9 4)]""",
               """[true false 1 2 1]""")

  test "operators inside a loop match the unlooped results":
    check_eval("""(var total 0) (repeat i in 50 (set total (+ total (// (* i 37) 11) (/ i 3))) (if (== (// i 7) 0) (set total (+ total 1000))) (if (!= (// i 2) 0) (set total (- total 1)))) total""",
               """8614""")

  test "a dynamic one-segment path indexes Lists from either end":
    check_eval("""(var xs [10 20 30]) (var i 1) (var n -1) (var far 9) (var low -4) [xs/%i xs/%n xs/%far xs/%low]""",
               """[20 30 nil nil]""")

  test "a dynamic one-segment path reads text keys without sending":
    check_eval("""(var m {^a 1 ^c nil ^".size" 9}) (var k "a") (var z "zz") (var msg ".size") [m/%k m/%z m/c m/%msg m/.size]""",
               """[1 nil nil 9 3]""")
    check_runtime_error("""(var m {^a 1}) (var s (quote a)) m/%s""", "is not supported")

  test "a held Self message still sends through a splice":
    check_eval("""
      (type Box
        (message msg [] 42)
        (message read []
          (let k Self:msg)
          (let d {^a self})
          [d/a/%k (/a/%k d) (/a/.msg d)]))
      ((Box) .read)
    """, "[42 42 42]")

  test "a namespace member read sees every rebinding":
    check_eval("""(ns counter (var n 0) (fn bump [] (set n (+ n 1)))) (fn read [] counter/n) (var out []) (repeat i in 3 (out .push (read)) (counter/bump)) out""",
               """[0 1 2]""")

  test "a nested namespace member read sees every rebinding":
    check_eval("""(ns outer (ns inner (var depth 2) (fn deepen [] (set depth (+ depth 1))))) (fn read [] outer/inner/depth) (var out []) (repeat i in 3 (out .push (read)) (outer/inner/deepen)) out""",
               """[2 3 4]""")

  test "one path site serves two namespaces":
    check_eval("""(ns left (var value "left")) (ns right (var value "right")) (fn pick [space] space/value) (var out []) (repeat i in 4 (out .push (pick (if (== (// i 2) 0) left else right)))) out""",
               """["left" "right" "left" "right"]""")

  test "a by-name load sees every rebinding of a module-level name":
    check_eval("""(var x 1) (fn get [] x) (var out []) (repeat i in 3 (out .push (get)) (set x (+ x 1))) out""",
               """[1 2 3]""")

  test "a by-name call sees a rebound function":
    check_eval("""(var f (fn [] "first")) (fn call_it [] (f)) (var out []) (out .push (call_it)) (set f (fn [] "second")) (out .push (call_it)) out""",
               """["first" "second"]""")

  test "a name defined after its user is found once it exists":
    check_eval("""(fn late [] later_name) (var later_name 5) (var a (late)) (set later_name 6) [a (late)]""",
               """[5 6]""")

  test "a repeated standard-library call resolves the same function":
    check_eval("""(fn probe [text] ($str/upper text)) (var out []) (repeat i in 3 (out .push (probe $"v${i}"))) out""",
               """["V0" "V1" "V2"]""")

  test "Map get and put accept Str keys only without interning a missed key":
    check_eval("""(var m {}) (m .put "alpha" 1) (m .put "beta" 2) (m .put "gamma" nil) (var before [(m .get "alpha") (m .get "beta") (m .get "gamma") (m .get "spec_key_never_interned")]) (m .delete "alpha") [before (m .get "alpha") ($map_size m)]""",
               """[[1 2 nil nil] nil 2]""")
    check_runtime_error("""(var m {^a 1}) (m .get (quote a))""", "expects a Str key")
    check_runtime_error("""(var m {}) (m .put (quote a) 1)""", "expects a Str key")

  test "Map iteration yields Str keys in insertion order":
    check_eval("""(var out []) (map_for [k v] in {^b 2 ^a 1} (out .push [k v (== k "b")])) out""",
               """[["b" 2 true] ["a" 1 false]]""")

  test "a Map literal keeps nil entries":
    check_eval("""{^a 1 ^b nil ^c 3}""",
               """{^a 1 ^b nil ^c 3}""")

  test "json/parse reads plain, signed, long and fractional numbers":
    check_eval("""($json/parse "[0, -0, 007, 12, -34, 1.5, -2.5e3, 123456789012345678, 1234567890123456789, 12345678901234567890]")""",
               """[0 0 7 12 -34 1.5 -2500.0 123456789012345678 1234567890123456789 1.2345678901234567e+19]""")

  test "json/parse keeps key order across repeated and escaped keys":
    check_eval("""($json/parse "[{\"id\":1,\"name\":\"x\"},{\"name\":\"z\",\"id\":3,\"extra\":true,\"\":0}]")""",
               """[{^id 1 ^name "x"} {^name "z" ^id 3 ^^extra ^"" 0}]""")

  test "json/stringify escapes quotes and backslashes and passes text through":
    check_eval("""($json/stringify ["a\"b" "c\\d" "plain é ✓" {^k [1 -2 nil true]}])""",
               """"[\"a\\\"b\",\"c\\\\d\",\"plain é ✓\",{\"k\":[1,-2,null,true]}]"""")

  test "json/stringify re-indents with ^indent and still parses back":
    check_eval("""[(== ($json/parse ($json/stringify {^a [1 2] ^b {^c false}} ^indent 2)) {^a [1 2] ^b {^c false}}) ($str/contains? ($json/stringify {^a [1 2]} ^indent 2) "\n  \"a\": [") ($str/contains? ($json/stringify {^a nil ^b 1} ^indent 2 ^^omit_nil) "\"a\"")]""",
               "[true true false]")
    check_eval("""(try ($json/stringify 1 ^indent -1) catch JsonError "bad")""",
               "\"bad\"")

  test "json/parse reports malformed keys, strings and numbers":
    check_eval("""[(try ($json/parse "{\"abc") catch Error $err/.message) (try ($json/parse "[\"a\\qb\"]") catch Error $err/.message) (try ($json/parse "[-]") catch Error $err/.message) (try ($json/parse "{\"a\":1,\"a\":2}" ^^strict) catch Error $err/.message)]""",
               """["json/parse: unterminated string at offset 5" "json/parse: invalid escape \\q at offset 4" "json/parse: invalid number at offset 2" "json/parse: duplicate object key a at offset 11"]""")

  test "sort_by is stable and a failing comparator leaves its input alone":
    check_eval("""(var rows [{^id 1 ^k 3} {^id 2 ^k 1} {^id 3 ^k 3} {^id 4 ^k 1} {^id 5 ^k 2}]) (var ids []) (for row in ($order/sort_by rows /k) (ids .push row/id)) (var pending [4 2 9 1]) (var failed (try ($order/sort pending ^compare (fn [a b] (fail (Error ^_msg "no order")))) catch Error "failed")) [ids rows/0/id failed pending ($order/sort [5 3 9 1 3])]""",
               """[[2 4 5 1 3] 1 "failed" [4 2 9 1] [1 3 3 5 9]]""")

  test "a literal match clause binds nothing and still selects":
    check_eval("""(fn m [x] (match x when 0 "zero" when 1 "one" else "many")) [(m 0) (m 1) (m 5)]""",
               """["zero" "one" "many"]""")

  test "loop iterations keep distinct captured variables":
    check_eval("""(var fns []) (for item in [1 2 3] (fns .push (fn [] (* item 10)))) (var called []) (for f in fns (called .push (f))) called""",
               """[10 20 30]""")

  # The value-graph walks behind a store, a tail call and a spawn remember
  # the containers they have reached: a few inline, the rest in a set the
  # thread reuses. These cases put more than the inline few in one graph.
  test "a function forty containers deep in a stored value outlives its scope":
    check_eval("""(fn make [] (var xs []) (var i 0) (while (< i 40) (xs .push [i]) (set i (+ i 1))) (fn local [x] (+ x 1)) (xs/39 .push local) (var c ($cell nil)) (c .set xs) c) (var c (make)) (var held c/.get) (var f held/39/1) [(f 41) ($size held) held/0/0 held/39/0]""",
               """[42 40 0 39]""")

  test "a stored ring of containers with a shared part keeps its function":
    check_eval("""(fn make [] (var shared [1 2 3]) (var ring []) (var i 0) (while (< i 40) (ring .push [i shared ring]) (set i (+ i 1))) (fn local [x] (* x 2)) (shared .push local) (var m {}) (m .put "ring" ring) m) (var m (make)) (var ring (m .get "ring")) (var g ring/7/1/3) [(g 21) ($size ring) ($size ring/0/1) ($size ring/39/2)]""",
               """[42 40 4 40]""")

  test "a tail call may pass a large value holding a closure over the caller":
    check_eval("""(fn consume [data, k] (var f data/39/1) (f k)) (fn produce [n] (var xs []) (var i 0) (while (< i 40) (xs .push [i]) (set i (+ i 1))) (var local (fn [x] (+ x n))) (xs/39 .push local) (consume xs 1)) [(produce 41) (produce 9)]""",
               """[42 10]""")

  test "repeated spawns see a captured List as it is each time":
    check_eval("""(var xs []) (var i 0) (while (< i 40) (xs .push [i (+ i 1)]) (set i (+ i 1))) (fn total [] (var t 0) (for x in xs (set t (+ t x/0))) t) (var a (await (spawn ^lane root (total)))) (var b (await (spawn ^lane root (total)))) (xs .push [100 0]) (var c (await (spawn ^lane root (total)))) [a b c]""",
               """[780 780 880]""")

  test "storing the same large value twice leaves it intact":
    check_eval("""(fn build [n] (var rows []) (var i 0) (while (< i n) (rows .push {^id i ^tags [i (* i 2)] ^name $"row${i}"}) (set i (+ i 1))) rows) (fn keep [rows] (var c ($cell nil)) (c .set rows) (c .set rows) c/.get) (var rows (keep (build 60))) [($size rows) rows/59/id rows/59/tags/1 rows/0/name]""",
               """[60 59 118 "row0"]""")

  # A loop body that contains only loops of the same kind reuses its iteration
  # scope from one item to the next, as an innermost body always could.
  test "an inner loop sums into a variable of the outer iteration":
    check_eval("""(var out []) (for row in [[1 2] [3 4] [5 6]] (var sum 0) (for x in row (set sum (+ sum x))) (out .push sum)) out""",
               """[3 7 11]""")

  test "break leaves only the inner loop":
    check_eval("""(var out []) (for row in [[1 2 3] [4 5 6] [7 8 9]] (for x in row (if (== x 5) (break)) (out .push x))) out""",
               """[1 2 3 4 7 8 9]""")

  test "continue skips one inner item and keeps the outer bindings":
    check_eval("""(var out []) (for row in [[1 2 3] [4 5 6]] (var kept []) (for x in row (if (== (// x 2) 0) (continue)) (kept .push x)) (out .push kept)) out""",
               """[[1 3] [5]]""")

  test "return from an inner loop leaves the function":
    check_eval("""(fn first_over [rows, limit] (for row in rows (for x in row (if (> x limit) (return [row x])))) nil) [(first_over [[1 2] [3 9] [7 8]] 5) (first_over [[1 2]] 5)]""",
               """[[[3 9] 9] nil]""")

  test "three nested loops visit every combination in order":
    check_eval("""(var out []) (for a in [1 2] (for b in [10 20] (for c in [100 200] (out .push (+ a (+ b c)))))) [($size out) out/0 out/7]""",
               """[8 111 222]""")

  test "an outer binding made after the inner loop is fresh each time":
    check_eval("""(var out []) (for row in [[1 2] [3 4]] (var first row/0) (for x in row (set first (+ first x))) (out .push first) (var late (* first 2)) (out .push late)) out""",
               """[4 8 10 20]""")

  test "closures made in an inner loop keep their own item":
    check_eval("""(var fns []) (for row in [[1 2] [3 4]] (for x in row (fns .push (fn [] (+ x 100))))) (var got []) (for f in fns (got .push (f))) got""",
               """[101 102 103 104]""")

  test "an inner loop over no items leaves the outer iteration untouched":
    check_eval("""(var out []) (for row in [[1 2] [] [3]] (var seen "none") (for x in row (set seen x)) (out .push seen)) out""",
               """[2 "none" 3]""")

  test "a function called from a loop body runs its own loop":
    check_eval("""(fn inner [xs] (var t 0) (for x in xs (set t (+ t x))) t) (fn outer [rows] (var out []) (for row in rows (out .push (inner row))) out) [(outer [[1 2] [3 4] []]) (outer [[10]])]""",
               """[[3 7 0] [10]]""")

  test "an inline for over an immutable list reads the list itself":
    # An immutable List needs no snapshot; a mutable one is still copied
    # because another task may change it between items.
    check_eval("""(fn total [xs] (var t 0) (for x in xs (set t (+ t x))) t) (fn nested [xs] (var t 0) (for x in xs (for y in xs (set t (+ t (* x y))))) t) (fn early [xs] (var t 0) (for x in xs (if (> x 2) (break)) (set t (+ t x))) t) (fn skip [xs] (var t 0) (for x in xs (if (== x 2) (continue)) (set t (+ t x))) t) [(total #[1 2 3]) (total [1 2 3]) (nested #[1 2 3]) (early #[1 2 3 4]) (skip #[1 2 3]) (total ($freeze [4 5])) (total #[])]""",
               """[6 6 36 3 4 9 0]""")

  test "a loop inside a recursive function keeps each call separate":
    check_eval("""(fn depth [n] (var t 0) (for x in [1 2] (if (> n 0) (set t (+ t (depth (- n 1)))) else (set t (+ t x)))) t) [(depth 0) (depth 1) (depth 3)]""",
               """[3 6 24]""")

  test "a loop that throws leaves the next call clean":
    check_eval("""(fn risky [xs] (var t 0) (for x in xs (if (== x 3) (throw "three")) (set t (+ t x))) t) [(try (risky [1 2 3 4]) catch Fault "caught") (risky [1 2]) (try (risky [3]) catch Fault "again") (risky [5 6])]""",
               """["caught" 3 "again" 11]""")

suite "spec — a scheduler slice ends at a loop iteration or a function entry":
  test "straight-line read-then-update code is not split between fibers":
    ## Three producers each read the queue's List, make eight more native
    ## sends, and push; the consumer swaps the List out. No producer calls a
    ## Gene function or loops between the read and the push, so no slice may
    ## end there. When a slice could end between any two instructions, 11 of
    ## these 300 phases pushed onto a List the consumer had already taken.
    check_eval("""(fn spin [n : Int] (var i 0) (while (< i n) (set i (+ i 1))) i) (fn drain [ex] (while true ex/wake/.recv (var pending (ex/queue .swap [])) (ex/done .set (+ ex/done/.get ($size pending))))) (fn submit [ex, pad : Int, tag] (spin pad) (var q ex/queue/.get) (ex/mark .set 1) (ex/mark .set 2) (ex/mark .set 3) (ex/mark .set 4) (ex/mark .set 5) (ex/mark .set 6) (ex/mark .set 7) (ex/mark .set 8) (q .push tag) (ex/wake .try_send nil) nil) (fn phase [pad : Int] : Int (let ex {^queue ($cell []) ^wake ($channel ^capacity 1) ^done ($cell 0) ^mark ($cell 0)}) (let consumer (spawn ^lane root (drain ex))) (let b (spawn ^lane root (submit ex pad "b"))) (let a (spawn ^lane root (submit ex (+ 1 (// pad 5)) "a"))) (let c (spawn ^lane root (submit ex (+ 9 (* 2 pad)) "c"))) (a .join) (b .join) (c .join) (let seen (+ ex/done/.get ($size ex/queue/.get))) consumer/.cancel (if (== seen 3) 0 else 1)) (var lost 0) (var pad 0) (while (< pad 300) (set lost (+ lost (phase pad))) (set pad (+ pad 1))) lost""",
               """0""")

  test "every loop and recursion form still yields a spent slice to a peer":
    ## A slice that could only end at a suspension point would let a CPU-bound
    ## fiber starve the rest: each kind of repetition has to reach a point
    ## where a spent slice ends. The peer is spawned second and finishes first.
    check_eval("""(fn rec [n] (if (< n 2) n else (+ (rec (- n 1)) (rec (- n 2))))) (fn even_ [n] (if (== n 0) true else (odd_ (- n 1)))) (fn odd_ [n] (if (== n 0) false else (even_ (- n 1)))) (fn tail_ [n, acc] (if (== n 0) acc else (tail_ (- n 1) (+ acc 1)))) (fn w [n] (var i 0) (while (< i n) (set i (+ i 1))) i) (fn l [n] (var i 0) (loop (set i (+ i 1)) (if (< i n) (continue)) (break)) i) (fn r [n] (var t 0) (repeat n (set t (+ t 1))) t) (fn f [xs] (var t 0) (for x in xs (for y in xs (set t (+ t 1)))) t) (fn first_to_finish [work] (let order []) (let a (spawn ^lane root (do (work) (order .push "work")))) (let b (spawn ^lane root (order .push "peer"))) (a .join) (b .join) order/0) (var xs []) (var i 0) (while (< i 200) (xs .push i) (set i (+ i 1))) [(first_to_finish (fn [] (rec 20))) (first_to_finish (fn [] (even_ 3000))) (first_to_finish (fn [] (tail_ 20000 0))) (first_to_finish (fn [] (w 20000))) (first_to_finish (fn [] (l 20000))) (first_to_finish (fn [] (r 20000))) (first_to_finish (fn [] (f xs)))]""",
               """["peer" "peer" "peer" "peer" "peer" "peer" "peer"]""")

suite "spec — nil-only absence":
  test "a missing read, an empty first, and a failed lookup are nil":
    check_eval("(var m {^a 1}) [m/zz ([] .first) ({} .get \"x\") ([1 2] .get 5)]",
               "[nil nil nil nil]")
  test "deleting returns the removed value and nil when absent":
    check_eval("(var m {^a 1 ^b nil}) [(m .delete \"a\") (m .delete \"a\") (m .delete \"b\") m]",
               "[1 nil nil {}]")
  test "a frozen map refuses delete even for an absent key":
    check_runtime_error("(var m ($freeze {^a 1})) (m .delete \"zz\")", "immutable")
  test "dissoc builds a new map and keeps frozenness":
    check_eval("(var m {^a 1 ^b 2}) (var r (m .dissoc \"a\")) [r m (same? r m) (m .dissoc \"zz\")]",
               "[{^b 2} {^a 1 ^b 2} false {^a 1 ^b 2}]")
    check_eval("(($freeze {^a 1}) .dissoc \"a\")", "#{}")
  test "dissoc_in removes a nested entry, shares siblings, and tolerates a missing path":
    check_eval("(var m {^x {^a 1 ^b 2} ^y {^c 3}}) (var r ($dissoc_in m /x/a)) " &
               "[r (same? r/y m/y) (same? r m) ($dissoc_in m /q/a)]",
               "[{^x {^b 2} ^y {^c 3}} true false {^x {^a 1 ^b 2} ^y {^c 3}}]")
  test "typed records: has_key? reads stored props; delete honors the schema":
    check_eval("(type P ^props {^name Str ^age Int?}) (var p (P ^name \"A\" ^age 3)) " &
               "[($has_key? p \"age\") (p .delete \"age\") ($has_key? p \"age\") p/age ($has_key? p \"name\")]",
               "[true 3 false nil true]")
    check_eval("(type P ^props {^name Str}) (var p (P ^name \"A\")) " &
               "(try (p .delete \"name\") catch Fault $err/.message)",
               "\"cannot remove required field 'name' from P\"")
  test "filter_map drops nil and keeps false, zero and empty strings":
    check_eval("($filter_map [1 2 3 4 5] (fn [v] ([nil false 0 \"\" []] .get (- v 1))))",
               "[false 0 \"\" []]")
  test "removed names get a targeted diagnostic":
    check_eval("(try void catch Fault $err/.message)",
               "\"void was removed; absence is nil. Use : Nil for a procedure return, .delete or .dissoc to remove a key, and return nil from filter_map to drop an item.\"")
    check_eval("(try ($void? 1) catch Fault $err/.message)", "\"$void? was removed; use $absent?.\"")
    check_eval("(try ($nil? 1) catch Fault $err/.message)", "\"$nil? was removed; use $absent?.\"")
  test "Present is every value except nil":
    check_eval("(fn f [x : Present] x) [(f false) (f 0) (f \"\") (f []) (try (f nil) catch TypeFault \"rejected\")]",
               "[false 0 \"\" [] \"rejected\"]")
    check_eval("(fn g [x : Present?] x) (g nil)", "nil")
    check_eval_error("(fn g [x : Present?] x) (g)", "expects")
    check_eval_error("(fn h [x : Any] x) (h)", "expects")
  test "an alias of Nil discards the body value; Nil? does not":
    check_eval("(alias Unit Nil) (fn f [] : Unit 42) (f)", "nil")
    check_eval("(alias MaybeNil Nil?) (fn f [] : MaybeNil 42) (try (f) catch TypeFault \"TypeFault\")",
               "\"TypeFault\"")


suite "spec — node collection families":
  const nodeFixture = "(type P ^props {^x Int ^y Int?}) " &
    "(type B ^props {^x Int} ^body [Int...]) " &
    "(let p (P ^x 1)) (let b (B ^x 1 10 20 30)) " &
    "(let q (quote (a ^k 1 b c))) (let m {^x 1}) "

  test "keyed node messages use stored props and body indices":
    check_eval(nodeFixture &
      "[(p .get \"x\") (p .get \"y\") " &
      " (b .get 0) (b .get -1) (b .get 9) (q .get 0) (q .get \"k\")]",
      "[1 nil 10 30 nil b 1]")
    check_runtime_error(nodeFixture & "(p .get (quote x))", "expects a Str or Int key")
    check_eval(nodeFixture &
      "[(p .assoc \"x\" 2) p (b .assoc 0 5) " &
      " ((P ^x 1 ^y 2) .dissoc \"y\")]",
      "[((type P) ^x 2) ((type P) ^x 1) ((type B) ^x 1 5 20 30) ((type P) ^x 1)]")
    check_eval(nodeFixture &
      "(var qq (quote (a ^k 1 b c))) (qq .put \"k\" 9) (qq .push 9) " &
      "(qq .set 0 7) qq", "(a ^k 9 7 c 9)")

  test "map family reads node props and list family rejects non-indexed nodes":
    check_eval(nodeFixture &
      "[($map_size p) ($map_size (P ^x 1 ^y 2)) ($map_size b) ($map_size q) " &
      " (p .map_size) ($map_size (quote (a b c)))]",
      "[1 2 1 1 1 0]")
    check_eval(nodeFixture &
      "($map_map p (fn [v] (* v 10)))", "{^x 10}")
    check_eval(nodeFixture &
      "(var out []) (map_for [k v] in p (out .push [k v])) out", "[[\"x\" 1]]")
    check_runtime_error(nodeFixture & "(for v in b nil)", "/.body")
    check_runtime_error(nodeFixture & "($size p)", "/.body")
    check_runtime_error(nodeFixture & "(b .map (fn [x] x))", "/.body")
    check_eval(nodeFixture &
      "[($respond_to? b \"map\") ($respond_to? b \"map_map\")]",
      "[false true]")

  test "list family rejects maps and names the map-family operation":
    check_runtime_error(nodeFixture & "($size m)", "map_size")
    check_runtime_error(nodeFixture & "($map m (fn [x] x))", "map_map")
    check_runtime_error(nodeFixture & "(for [k v] in m nil)", "map_for")
    check_eval("(let m {^x 1 ^y 2}) [($map_size m) ($map_empty? m) " &
      "($map_map m (fn [v] (* v 10)))]",
      "[2 false {^x 10 ^y 20}]")

  test "indexed types use ListLike for list-family operations":
    check_eval("(type Ring ^props {^items List}) " &
      "(impl ListLike for Ring " &
      " (message size [] : Int ($size self/items)) " &
      " (message get [index : Int] : Any self/items/%index)) " &
      "(var r (Ring ^items [10 20 30])) " &
      "[(r .get 0) (r .get -1) (== (r .get 9) nil) " &
      " ($size r) ($first r) ($last r) ($map r (fn [x] (+ x 1))) " &
      " ($map_size r) (r .size) r/.map_size]",
      "[10 30 true 3 10 30 [11 21 31] 1 3 1]")
    check_eval("(type Ring ^props {^items List}) " &
      "(impl ListLike for Ring " &
      " (message size [] : Int ($size self/items)) " &
      " (message get [index : Int] : Any self/items/%index)) " &
      "(var r (Ring ^items [10 20 30])) (var out []) " &
      "(for x in r (out .push x)) out", "[10 20 30]")
    check_eval("(type Ring ^props {^items List}) " &
      "(impl ListLike for Ring " &
      " (message size [] : Int ($size self/items)) " &
      " (message get [index : Int] : Any self/items/%index)) " &
      "(let r (Ring ^items [10 20 30])) " &
      "[($respond_to? r \"size\") ($respond_to? r \"map_map\")]",
      "[true true]")

  test "indexed count and empty avoid materializing items":
    check_eval("(var size_calls 0) (var at_calls 0) " &
      "(type Counted ^props {^items List}) " &
      "(impl ListLike for Counted " &
      " (message size [] : Int (set size_calls (+ size_calls 1)) ($size self/items)) " &
      " (message get [i : Int] : Any (set at_calls (+ at_calls 1)) self/items/%i)) " &
      "(let r (Counted ^items [10 20 30])) " &
      "[(do (let n ($size r)) [n size_calls at_calls]) " &
      " (do (set size_calls 0) (set at_calls 0) " &
      "  (let e ($empty? r)) [e size_calls at_calls])]",
      "[[3 1 0] [false 1 0]]")
    check_eval("(var size_calls 0) (var at_calls 0) " &
      "(type Counted ^props {^items List}) " &
      "(impl ListLike for Counted " &
      " (message size [] : Int (set size_calls (+ size_calls 1)) ($size self/items)) " &
      " (message get [i : Int] : Any (set at_calls (+ at_calls 1)) self/items/%i)) " &
      "(let r (Counted ^items [10 20 30])) " &
      "[($map r (fn [x] (+ x 1))) size_calls at_calls]",
      "[[11 21 31] 1 3]")
    check_eval("(type Huge ^props {}) " &
      "(impl ListLike for Huge " &
      " (message size [] : Int 18446744073709551617) " &
      " (message get [i : Int] : Any i)) " &
      "(let h (Huge)) " &
      "[($size h) ($empty? h) " &
      " (try ($map h (fn [x] x)) catch Fault \"too large\")]",
      "[18446744073709551617 false \"too large\"]")

  test "super-context cloning retains the map_for family":
    check_eval("(type A ^props {}) (type B ^props {}) " &
      "(fn make [parent] " &
      "  (type C : parent ^props {} " &
      "    (message entries [] " &
      "      (let out []) " &
      "      (map_for [k v] in {^x 1} (out .push [k v])) out)) C) " &
      "(let C1 (make A)) (let C2 (make B)) " &
      "[((C1) .entries) ((C2) .entries)]",
      "[[[\"x\" 1]] [[\"x\" 1]]]")

  test "typed node JSON writes props only when the body has no items":
    check_eval("(type P ^props {^x Int ^y Int?}) " &
      "($json/stringify (P ^x 1))", "\"{\\\"x\\\":1}\"")
    check_runtime_error("(type B ^props {^x Int} ^body [Int...]) " &
      "($json/stringify (B ^x 1 2))", "body items")
    check_runtime_error("($json/stringify (quote (a ^k 1)))", "non-Type head")

  test "projections inherit receiver immutability":
    check_runtime_error("(type P ^props {^x Int}) " &
      "(let p ($freeze (P ^x 1))) (($props p) .put \"x\" 2)", "immutable")
    check_runtime_error("(($body ($freeze [1 2])) .push 3)", "immutable")
