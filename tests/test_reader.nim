import gene/reader
import gene/printer
import gene/types
import tools/fmt
import std/[strutils, unittest]

template check_read(src: string, expected: string) =
  check read(src).print() == expected

suite "reader — atoms and containers":
  test "formatter preserves conversions containing quoted expressions":
    for source in [
      """($to_str "&" ($str/join parts "&"))""",
      """($to_str id " " (?? state (?? status "")))""",
      """($to_str "value " (f "a\\b"))""",
      """($to_str "a\r" value)""",
      """($to_str "a\0" value)"""
    ]:
      checkpoint source
      let formatted = formatSource(source)
      check '\r' notin formatted
      check '\0' notin formatted
      check read(formatted).print() == read(source).print()
      check formatSource(formatted) == formatted

  test "printer and formatter preserve NUL strings without binary source bytes":
    for text in ["a\0b", "a\n\0b"]:
      let printed = newStr(text).print()
      check '\0' notin printed
      check read(printed).strVal == text
      let formatted = formatSource(printed)
      check '\0' notin formatted
      check read(formatted).strVal == text
      check formatSource(formatted) == formatted
  test "formatter preserves CRLF, backslashes and trailing quotes in multiline strings":
    for text in ["a\r\nb\r\n", "a\\b\nc", "a\n\"", "a\n\"\"", "a\n\"\"\"", "a\n\\n"]:
      let formatted = formatSource(newStr(text).print())
      check '\r' notin formatted
      check read(formatted).strVal == text
      check formatSource(formatted) == formatted
  test "adjacent paths and messages after compound forms are rejected":
    for source in ["(g)/a", "[1 2]/0", "{^a 1}/a", "#[1]/0",
                   "#(g)/a", "#{^a 1}/a", "{{\"a\" : 1}}/a",
                   "$\"${(g)/a}\""]:
      var raised = false
      try:
        discard read(source)
      except ReadError as error:
        raised = true
        check "a path cannot follow" in error.msg
        check "(/a (g))" in error.msg
      check raised
    for source in ["(g).size", "(g)?.size", "[1].size", "#{^a 1}.size"]:
      var raised = false
      try:
        discard read(source)
      except ReadError as error:
        raised = true
        check "a message cannot follow" in error.msg
        check "((g) .size)" in error.msg
      check raised

  test "suffix checks preserve separated selectors, operators, and spreads":
    check readAll("(g) /a").len == 2
    check readAll("(g)\n/a").len == 2
    check_read("(/a (g))", "((Path \"a\") (g))")
    check readAll("(f)...").len == 2
    check readAll("(a b)/ ").len == 2
    check readAll("(a b)// ").len == 2
    check_read("xs/0/0", "(path xs 0 0)")
    check readAll("(g)#< separator >#/a").len == 2
    check_read("((g) .size)", "((g) .size)")

  test "node":               check_read("(a b c)",   "(a b c)")
  test "list":               check_read("[1 2 3]",   "[1 2 3]")
  test "map":                check_read("{^name \"Alice\" ^age 30}", "{^name \"Alice\" ^age 30}")
  test "immutable node":     check_read("#(h ^p v b)", "#(h ^p v b)")
  test "immutable list":     check_read("#[1 2 3]",  "#[1 2 3]")
  test "immutable map":      check_read("#{^a 1}",   "#{^a 1}")
  test "integer":            check_read("42",         "42")
  test "big integer":        check_read("9223372036854775808", "9223372036854775808")
  test "hex integer":
    check_read("0x0", "0")
    check_read("0x1f", "31")
    check_read("0x4869", "18537")
    check_read("0xDEADbeef", "3735928559")
    check_read("0x7fffffffffffffff", "9223372036854775807")
    check_read("0x10000000000000000", "18446744073709551616")
    check read("0x4869").kind == vkInt
    check read("0x4869").intToString == "18537"
    check_read("-0x1f", "-31")
  test "digit-led atoms must be complete numeric or temporal literals":
    for atom in ["12abc", "-12abc", "+12abc", "1-2", "1.2.3", "1e+", "12:30abc",
                 "0x", "0xg", "0x1fg", "-0x1fg", "0x1f-3a"]:
      checkpoint atom
      try:
        discard read("(f\n  " & atom & ")", "numbers.gene")
        check false
      except ReadError as error:
        check error.sourceName == "numbers.gene"
        check error.line == 2
        check error.col == 3
        check atom in error.msg
  test "valid literals and nonnumeric symbols remain distinct":
    check read("1e10").kind == vkFloat
    check read("+1.5").kind == vkFloat
    check read("12:30").kind == vkTime
    check read("2026-01-01").kind == vkDate
    check read("2026-01-01T12:30").kind == vkDateTime
    for name in ["+", "-", "abc12"]:
      check read(name).kind == vkSymbol
  test "float":              check_read("3.14",       "3.14")
  test "bool true":          check_read("true",       "true")
  test "bool false":         check_read("false",      "false")
  test "nil":                check_read("nil",        "nil")
  test "string":             check_read("\"hello\"",  "\"hello\"")
  test "string escapes":
    check_read("\"line\\n\\\"slash\\\\\"", "\"line\\n\\\"slash\\\\\"")
    check_read("\"\\u00E9\\u{1F600}\"", "\"é😀\"")
  test "triple-quoted string":
    check_read("\"\"\"say \"hi\" now\"\"\"", "\"say \\\"hi\\\" now\"")
    check_read("\"\"\"hello \"Gene\\\"\"\"\"", "\"hello \\\"Gene\\\"\"")
  test "bytes":
    check_read("#B#01000001", "#B16#41")
    check_read("#B16#4869", "#B16#4869")
    check_read("#B64#SGk=", "#B16#4869")
    check_read("#B#01001000~ 01101001", "#B16#4869")
    check_read("#B16#48~\n 69", "#B16#4869")
    check_read("#B64#SGVs~ bG8=", "#B16#48656c6c6f")
    check read("#B16#4869").kind == vkBytes
  test "regex":
    check_read("#\"\\d+\"im", "#\"\\d+\"im")
    let quoted = read("#\"hello\\\"Gene\"")
    check quoted.kind == vkRegex
    check quoted.regexPattern == "hello\\\"Gene"
    check_read("#\"\"\"^\\s*(\\w+)\\s*$\"\"\"", "#\"^\\s*(\\w+)\\s*$\"")
  test "regex printing preserves escaped quotes and stable module source":
    for slashCount in [1, 3, 5]:
      let pattern = repeat("\\", slashCount) & "\"quoted"
      let source = "#\"" & pattern & "\"im"
      let original = read(source)
      check original.regexPattern == pattern
      let printed = original.print()
      check printed == source
      check read(printed).regexPattern == pattern
      check read(printed).regexFlags == original.regexFlags
      check read(printed).print() == printed
      let formatted = formatSource(source)
      check read(formatted).regexPattern == pattern
      check formatSource(formatted) == formatted
    let source = "(mod dependency (fn quoted [] #\"\\\"\"))"
    let canonical = read(source).print()
    check read(canonical).print() == canonical
  test "general map":
    check_read("{{\"a\" : 1 2 : \"b\"}}", "{{\"a\" : 1 2 : \"b\"}}")

suite "reader — char literals":
  test "ASCII char":
    let v = read("'a'")
    check v.kind == vkChar
    check int32(v.charVal) == int32(ord('a'))
    check v.print() == "'a'"

  test "escaped chars":
    check int32(read("'\\n'").charVal) == int32(ord('\n'))
    check read("'\\n'").print() == "'\\n'"
    check int32(read("'\\\\'").charVal) == int32(ord('\\'))
    check read("'\\\\'").print() == "'\\\\'"
    check int32(read("'\\''").charVal) == int32(ord('\''))
    check read("'\\''").print() == "'\\''"

  test "UTF-8 scalar char":
    let v = read("'é'")
    check v.kind == vkChar
    check int32(v.charVal) == 0x00e9
    check v.print() == "'é'"

  test "Unicode escape char":
    check int32(read("'\\u00E9'").charVal) == 0x00e9
    check read("'\\u00E9'").print() == "'é'"
    check int32(read("'\\U0001F600'").charVal) == 0x1f600
    check read("'\\u{1F600}'").print() == "'😀'"

suite "reader — sugars":
  test "pipe folding":       check_read("(a; b; c)",    "(((a) b) c)")
  test "pipe underscore has no slot behavior":
    check_read("(x; $parse; (or _ default))",
               "(((x) (path gene parse)) (or _ default))")
    check_read("(x; f _ y)", "((x) f _ y)")
  test "pipe with message sends":
    # Dot sends lower to one canonical representation; the compiler resolves
    # them receiver-first (archive/docs/spec/protocols.md).
    check_read("(xs .filter; .map f; .take 10)",
               "(((xs .filter) .map f) .take 10)")
  test "type parents use a colon header":
    check_read("(type Dog : Animal ^props {})",
               "(type Dog : Animal ^props {})")
  test "message send round-trips": check_read("(x .f a b)", "(x .f a b)")
  test "flipped standalone": check_read("(.f a b)",   "(.f a b)")
  test "paths and suffixed symbols have the same shape in every container":
    check read("xs...").kind == vkSymbol
    check_read("xs...", "xs...")
    check_read("(f a/b xs...)", "(f (path a b) xs...)")
    check_read("[a/b xs...]", "[(path a b) xs...]")
    check_read("#[a/b xs...]", "#[(path a b) xs...]")
    check_read("[a/b... $xs...]", "[a/b... $xs...]")
    check_read("(quote [a/b xs...])", "(quote [(path a b) xs...])")
  test "prop and meta flags consume no values":
    check_read("(x ^^!ready @@generated nil)",
               "(x @@generated ^^\"!ready\" nil)")
    check_read("{^^ready ^!value}", "{^^ready ^!value}")
  test "bare at can be a node head":
    check_read("(@ {^line l} (x ^name n))", "(@ {^line l} (x ^name n))")
    check_read("(x @line 7)", "(x @line 7)")
  test "string interpolation":
    check_read("$\"hello ${name}\"", "((path gene to_str) \"hello \" name)")
    check_read("$\"\"\"hello \"${name}\\\"\"\"\"", "((path gene to_str) \"hello \\\"\" name \"\\\"\")")
    check_read("($to_str \"hello \" name)", "((path gene to_str) \"hello \" name)")
  test "escaped dollar keeps interpolation openers literal":
    check_read("$\"\\${x} \\$(f) ${y}\"",
               "((path gene to_str) \"${x} $(f) \" y)")
    check_read("$\"\"\"\\${x}\"\"\"", "((path gene to_str) \"${x}\")")
    check_read("$\"\\\\${x}\"", "((path gene to_str) \"\\\\\" x)")
    expect ReadError: discard read("\"\\${x}\"")
  test "the formatter escapes a dollar only before an opener":
    for (source, formatted) in [
        ("($to_str \"$\" \"abc\")", "$\"$abc\""),
        ("($to_str \"$\" \"{x}\")", "$\"\\${x}\""),
        ("($to_str \"$\" \"\" \"(x)\")", "$\"\\$(x)\""),
        ("($to_str \"$\" \"\")", "$\"$\"")]:
      check formatSource(source).strip == formatted
      # What it means is what the joined text was.
      var joined = ""
      for part in read(source).body: joined.add part.strVal
      var again = ""
      for part in read(formatted).body: again.add part.strVal
      check again == joined
  test "plain string runs keep later positions exact":
    let single = lexAll("\"ab\\ncd\" x")
    check (single[1].line, single[1].col) == (1, 10)
    let multi = lexAll("\"\"\"a\nb \"q\" \\t\ncd\"\"\" x")
    check multi[0].lexeme == "a\nb \"q\" \t\ncd"
    check (multi[1].line, multi[1].col) == (3, 7)
  test "bare dollar is an ordinary symbol token":
    check lexAll("$")[0].kind == tkSymbol
    check_read("$", "$")
    check_read("($ 1 2)", "($ 1 2)")
  test "interpolation delimiters honor nested lexical forms":
    check_read("$\"n: ${($str/join xs \",\")}\"",
               "((path gene to_str) \"n: \" ((path gene str join) xs \",\"))")
    check_read("$\"n: $($str/join xs \",\")\"",
               "((path gene to_str) \"n: \" ((path gene str join) xs \",\"))")
    check_read("$\"$(do \"x)\")\"", "((path gene to_str) (do \"x)\"))")
    check_read("$\"$(match #\"[)]\" value)\"", "((path gene to_str) (match #\"[)]\" value))")
    check_read("$\"$(do # ignored )\n x)\"", "((path gene to_str) (do x))")
    check_read("$\"${{^label \"}\"}}\"", "((path gene to_str) {^label \"}\"})")
    check_read("$\"$(do ')' x)\"", "((path gene to_str) (do ')' x))")
    check_read("$\"${{{\"key\" : \"}\"}}}\"", "((path gene to_str) {{\"key\" : \"}\"}})")
    check_read("$\"\"\"$(do \"x)\")\"\"\"", "((path gene to_str) (do \"x)\"))")
    check_read("$\"outer ${$\"inner ${($str/join xs \",\")}\"}\"",
               "((path gene to_str) \"outer \" ((path gene to_str) \"inner \" ((path gene str join) xs \",\")))")
    check_read("$\"a\\\"b ${($str/join xs \"\\\"\")} c\"",
               "((path gene to_str) \"a\\\"b \" ((path gene str join) xs \"\\\"\") \" c\")")
    check_read("$\"a\\\\${x}\"", "((path gene to_str) \"a\\\\\" x)")
  test "interpolation respects max_depth":
    expect ReadError:
      discard read("$\"$((x))\"", options = ReadOptions(maxDepth: 1))
    expect ReadError:
      discard read("$\"${$\"${x}\"}\"", options = ReadOptions(maxDepth: 1))

suite "reader — paths":
  test "absolute path":      check_read("/user/name",   "(Path \"user\" \"name\")")
  test "numeric Path segment": check_read("/users/0/name", "(Path \"users\" 0 \"name\")")
  test "relative path":      check_read("user/name",    "(path user name)")
  test "negative path segment": check_read("users/-1/name", "(path users -1 name)")
  test "path with unquote":  check_read("user/%field",  "(path user (unquote field))")
  test "qualified import path stays neutral":
    check_read("(import $net/http)", "(import (path gene net http))")
  test "a bare '%' path segment is rejected, not silently mis-parsed":
    # `xs/%(- i 1)` used to lex as the symbol `xs/%` plus a *separate*
    # `(- i 1)` form, quietly giving the enclosing call an extra argument.
    expect ReadError: discard read("xs/%")
    expect ReadError: discard read("(!= xs/%(- i 1) \"\\n\")")
    expect ReadError: discard read("$str/%")
    check_read("xs/%i", "(path xs (unquote i))")  # a named stage still reads
  test "send segment": check_read("xs/.size", "xs/.size")
  test "send segment after an unquote stage":
    check_read("users/%i/.to_html", "users/%i/.to_html")
  test "qualified dynamic and optional path sends":
    check_read("x/.Proto:msg", "(x .Proto:msg)")
    check_read("x/.get/.Proto:msg", "(x/.get .Proto:msg)")
    check_read("x/.get/.ns/Proto:msg", "(x/.get .ns/Proto:msg)")
    check_read("x/.get/?.Proto:msg", "(x/.get ?.Proto:msg)")
    check_read("x/.%m", "x/.%m")
    check_read("x/?.msg", "x/?.msg")
    check_read("x/?.%m", "x/?.%m")

suite "reader — dot message descriptors":
  test "a glued tilde remains an ordinary user symbol":
    check_read("(a ~b)", "(a ~b)")
  test "dot sends lower and print in surface syntax":
    check_read("(a .b)", "(a .b)")
    check_read("(.name)", "(.name)")
    check_read("(a .Proto:name 1)", "(a .Proto:name 1)")
    check_read("(a .%m 1)", "(a .%m 1)")
    check_read("(a .%$str/join 1)", "(a .%$str/join 1)")
    check_read("(a .%(choose) 1)", "(a .%(choose) 1)")
    check_read("(a ?.name)", "(a ?.name)")
  test "neighboring dot syntax remains distinct":
    check_read(".5", ".5")
    check_read("foo.bar", "foo.bar")
    check_read("x...", "x...")
  test "value pipeline syntax is preserved":
    check_read("(a -> f c)", "(a -> f c)")
    check_read("#(a -> f @trace 1)", "#(a -> f @trace 1)")
    check_read("(a -> f ^k _ -> g ^k 2)", "(a -> f ^k _ -> g ^k 2)")
    let pipeline = read("(a -> f ^k _ -> g 2)")
    check pipeline.kind == vkPipeline
    check pipeline.pipelineInitial.symVal == "a"
    check pipeline.pipelineStages.len == 2
    check pipeline.pipelineStages[0].head.symVal == "f"
    check pipeline.pipelineStages[0].slot.kind == pskProp
    check pipeline.pipelineStages[0].slot.name == "k"
    check pipeline.pipelineStages[1].body[0].intVal == 2
    check read("(a -> f [x _])").pipelineStages[0].slot.kind == pskDefault
    let immutable = read("#(a -> f @trace 1)")
    check immutable.pipelineImmutable
    check immutable.pipelineStages[0].meta["trace"].intVal == 1
  test "iterate stages read as their own delimiter":
    check_read("(a => f c)", "(a => f c)")
    check_read("(a -> f => g _ -> h)", "(a -> f => g _ -> h)")
    let mixed = read("(a -> f => g)")
    check mixed.pipelineStages[0].kind == pstCall
    check mixed.pipelineStages[1].kind == pstIterate
    check read("(a => f)").pipelineStages[0].kind == pstIterate
  test "leading arrows preserve pipeline function syntax":
    for source in ["(-> f)", "(=> f)", "(-> f => g _ -> h)", "#(=> f @trace 1)"]:
      let form = read(source)
      check form.pipelineIsFunction
      check form.print() == source
      let formatted = formatSource(source)
      check read(formatted).print() == source
      check formatSource(formatted) == formatted
    check not read("(nil -> f)").pipelineIsFunction
    check formatSource("(-> parse options => validate schema -> save db _)") ==
      "(-> parse options\n  => validate schema\n  -> save db _)\n"
  test "only a whole arrow atom delimits":
    check_read("(a ->b)", "(a ->b)")
    check_read("(a b->c)", "(a b->c)")
    check_read("(a -->)", "(a -->)")
    check_read("(a =>b)", "(a =>b)")
  test "the value before the first delimiter is one form":
    for src in ["(a b -> f c)", "(a b => f c)", "(a ^k 1 -> f)"]:
      expect ReadError:
        discard read(src)
    check_read("((a b) -> f c)", "((a b) -> f c)")
  test "pipeline syntax rejects malformed and mixed forms":
    for src in ["(->)", "(=>)", "(-> => f)", "(-> f =>)", "[-> 1]", "[=> 1]",
                "(^k 1 -> f)", "(a ->)", "(a =>)",
                "(a -> f _ _)", "(a ; b -> c)", "(a -> b ; c)",
                "(a ; b => c)", "(a => b ; c)", "(a ~ b)"]:
      expect ReadError:
        discard read(src)
    check_read("((a; b) -> f)", "(((a) b) -> f)")
    check_read("(a -> f (b; c))", "(a -> f ((b) c))")
  test "dot sends survive print and reread":
    for src in ["xs/.size", "(a ~b)", "users/%i/.to_html", "x/.%m",
                "x/?.msg", "(a .b)", "(a -> f ^k _ -> g 2)",
                "(a => f -> g)"]:
      let once = read(src).print()
      check read(once).print() == once

suite "reader — unquote":
  test "macro and residual unquote formatting preserves syntax":
    for source in [
      "(macro pair [a b] `#[%a %b])",
      "(macro nested [x] `(macro inner [y] `[%y %%x]))",
      "(macro items [xs] `[0 %xs... 9])",
      "(macro pick [k] `(do (let key %k) (path data %(quote (unquote key)))))",
      "(do ^^macro_result (let x 1) x)"
    ]:
      checkpoint source
      let formatted = formatSource(source)
      check read(formatted).print() == read(source).print()
      check formatSource(formatted) == formatted

  test "vectors preserve unquote and splice syntax":
    check_read("[%x %xs... 9]", "[(unquote x) (unquote xs...) 9]")
    check_read("#[%x]", "#[(unquote x)]")
    check_read("(quote [% x])", "(quote [(unquote x)])")
    check_read("[%data/key]", "[(unquote (path data key))]")
    check_read("[x : Int y = 1 ^ named rest...]",
               "[x : Int y = 1 ^ named rest...]")

  test "unquote symbol":     check_read("%name",         "(unquote name)")
  test "unquote form":       check_read("%(label self)", "(unquote (label self))")
  test "unquote path":       check_read("%self/tag",     "(unquote (path self tag))")
  test "unquote interpolated string":
    check_read("%$\"a ${x}\"", "(unquote ((path gene to_str) \"a \" x))")
  test "unquote interpolated string with literal dollar":
    check_read("%$\"$${self/price}\"", "(unquote ((path gene to_str) \"$\" (path self price)))")

suite "reader — comments":
  test "datum comment":      check_read("(a #_ b c)",            "(a c)")
  test "block comment":      check_read("#< block ># (a b)",     "(a b)")
  test "shebang":            check_read("#!/usr/bin/env gene\n(a b)", "(a b)")
  test "comment requires whitespace or bang after '#'":
    check_read("# comment\n(a b)", "(a b)")
    check_read("#\tcomment\n(a b)", "(a b)")
    check_read("(a b) #", "(a b)")       # bare trailing '#' at EOF
    check_read("(a b) #\n", "(a b)")     # bare '#' at end of line
    check_read("#!anywhere\n(a b)", "(a b)")
  test "glued datum comment discards the next form":
    check_read("(a #_b c)", "(a c)")

suite "reader — reserved '#' forms are rejected":
  test "hash-glued word is a read error, not a comment":
    expect ReadError: discard read("#a")
    expect ReadError: discard read("#A 1")
    expect ReadError: discard read("#1")
    expect ReadError: discard read("#comment without space")
  test "hash punctuation forms are reserved":
    expect ReadError: discard read("##")
    expect ReadError: discard read("#-reserved")
    expect ReadError: discard read("#=")
    expect ReadError: discard read("#'x'")
  test "reserved '#' error is located and actionable":
    try:
      discard read("(a\n  #tag)", "sample.gene")
      check false
    except ReadError as e:
      check e.line == 2
      check e.col == 3
      check "#tag" in e.msg
      check "reserved" in e.msg
  test "accepted '#' forms still read":
    check read("#[1 2]").print() == "#[1 2]"
    check read("#{^a 1}").print() == "#{^a 1}"
    check read("#(h 1)").print() == "#(h 1)"
    check read("#\"\\d+\"").print() == "#\"\\d+\""
    check read("#B64#SGk=").print() == "#B16#4869"  # bytes print canonically

suite "reader — module references":
  test "reference forms are single prefix values and print canonically":
    check_read("#Ref shared [1 2]", "#Ref shared [1 2]")
    check_read("#Deref shared", "#Deref shared")
    check_read("[#Ref shared [1 2] #Deref shared]",
               "[#Ref shared [1 2] #Deref shared]")

  test "reference names are literal simple snake_case symbols":
    for source in ["#Ref CamelCase 1", "#Ref kebab-case 1",
                   "#Ref path/name 1", "#Ref 12 1",
                   "#Deref CamelCase", "#Deref path/name"]:
      expect ReadError:
        discard read(source)

  test "reference forms require their fixed operands":
    expect ReadIncompleteError:
      discard read("#Ref shared")
    expect ReadIncompleteError:
      discard read("#Deref")

  test "longer hash words remain reserved":
    expect ReadError:
      discard read("#Reference shared 1")
    expect ReadError:
      discard read("#Dereference shared")

suite "reader — datum comments are spacing":
  test "discards next top-level form":
    check readAll("#_ (a) (b)").len == 1
    check readAll("#_ (a) (b)")[0].print() == "(b)"
  test "datum comment then EOF leaves no form":
    check readAll("#_ (a)").len == 0
  test "stacked datum comments discard two forms":
    let forms = readAll("#_ #_ a b c")
    check forms.len == 1
    check forms[0].print() == "c"
  test "datum comment mid-node is spacing":
    check_read("(a #_ b)", "(a)")
  test "datum comment before closing produces no synthetic value":
    check_read("(a b #_ c)", "(a b)")

suite "reader — vectors (flat token stream)":
  test "vector preserves tokens and drops separator commas":
    check_read("[req : Request, ^color : \"red\"]",
               "[req : Request ^ color : \"red\"]")

suite "readAll — multi-form programs":
  test "two forms":
    let forms = readAll("(a b) (c d)")
    check forms.len == 2
    check forms[0].print() == "(a b)"
    check forms[1].print() == "(c d)"
  test "three forms":
    let forms = readAll("1 2 3")
    check forms.len == 3
  test "empty source":
    check readAll("").len == 0
  test "with comments between forms":
    let forms = readAll("(a b) # comment\n(c d)")
    check forms.len == 2

suite "reader — malformed input is rejected":
  test "unclosed node":      expect ReadError: discard read("(a b")
  test "unclosed vector":    expect ReadError: discard read("[1 2")
  test "unclosed map":       expect ReadError: discard read("{^a 1")
  test "incomplete input uses specific read error":
    expect ReadIncompleteError: discard read("(a b")
    expect ReadIncompleteError: discard read("[1 2")
    expect ReadIncompleteError: discard read("{^a 1")
    expect ReadIncompleteError: discard read("\"unterminated")
    expect ReadIncompleteError: discard read("#_")
  test "read errors carry source location":
    try:
      discard read("(a\n", "sample.gene")
      check false
    except ReadIncompleteError as e:
      check e.sourceName == "sample.gene"
      check e.line == 2
      check e.col == 1
  test "unclosed forms carry structured opening context":
    try:
      discard read("(outer\n  [inner", "nested.gene")
      check false
    except ReadIncompleteError as e:
      check e.contextFrames.len == 2
      check e.contextFrames[0].opener == "("
      check e.contextFrames[0].expectedCloser == ")"
      check e.contextFrames[0].line == 1
      check e.contextFrames[0].col == 1
      check e.contextFrames[1].opener == "["
      check e.contextFrames[1].expectedCloser == "]"
      check e.contextFrames[1].line == 2
      check e.contextFrames[1].col == 3
      check "while reading '[' opened at nested.gene:2:3; expected ']'" in e.msg
      check "while reading '(' opened at nested.gene:1:1; expected ')'" in e.msg
  test "mismatched delimiters report the active opener":
    try:
      discard read("(outer\n  [inner)", "mismatch.gene")
      check false
    except ReadError as e:
      check e.line == 2
      check e.col == 9
      check e.contextFrames.len == 2
      check e.contextFrames[^1].opener == "["
      check "unexpected closing delimiter ')'" in e.msg
      check "opened at mismatch.gene:2:3; expected ']'" in e.msg
  test "structured context supports nesting beyond the inline fast path":
    try:
      discard read(repeat('(', 20), "deep.gene")
      check false
    except ReadIncompleteError as e:
      check e.contextFrames.len == 20
      check e.contextFrames[0].col == 1
      check e.contextFrames[^1].col == 20
  test "top-level closing delimiter has no invented opening context":
    try:
      discard readAll("(valid)\n]", "stray.gene")
      check false
    except ReadError as e:
      check e.line == 2
      check e.col == 1
      check e.contextFrames.len == 0
      check "while reading" notin e.msg
  test "unterminated block comment":
    expect ReadError: discard read("#< open")
  test "datum comment at EOF":
    expect ReadError: discard read("#_")
  test "datum comment with no datum in node":
    expect ReadError: discard read("(a #_)")
  test "unterminated string":
    expect ReadError: discard read("\"unterminated")
  test "unterminated triple-quoted string":
    expect ReadError: discard read("\"\"\"abc")
  test "unterminated regex literal":
    expect ReadError: discard read("#\"\\d+")
  test "invalid regex flag":
    expect ReadError: discard read("#\"\\d+\"q")
  test "unterminated interpolation":
    expect ReadError: discard read("$\"hello ${name\"")
  test "char literal with extra chars":
    expect ReadError: discard read("'ab'")
  test "empty char literal":
    expect ReadError: discard read("''")
  test "unterminated char literal":
    expect ReadError: discard read("'a")
  test "char literal with multiple Unicode scalars":
    expect ReadError: discard read("'é'")
  test "invalid Unicode char escape":
    expect ReadError: discard read("'\\uD800'")
    expect ReadError: discard read("'\\U00110000'")
  test "invalid string escape":
    expect ReadError: discard read("\"\\q\"")
    expect ReadError: discard read("\"\\uD800\"")
    expect ReadError: discard read("\"\\u{110000}\"")
  test "ordinary props and meta props require values":
    for source in ["(x ^name)", "(x ^name ^age 1)", "(x @doc)",
                   "(x @doc @@generated)", "{^name}", "#{^name}",
                   "{^name, ^age 1}"]:
      expect ReadError:
        discard read(source)
  test "prop maps require explicit property keys":
    expect ReadError:
      discard read("{name \"Ada\"}")
  test "missing prop values report the key location":
    try:
      discard read("(x\n  ^name)", "props.gene")
      check false
    except ReadError as e:
      check e.sourceName == "props.gene"
      check e.line == 2
      check e.col == 4
      check "requires a value" in e.msg
  test "stray closing paren":
    expect ReadError: discard read(")")
  test "stray closing bracket":
    expect ReadError: discard read("]")
  test "stray closing brace":
    expect ReadError: discard read("}")

suite "reader — false flags and quoted property keys":
  test "^!key is false-flag sugar in maps and node props":
    check_read("{^!ready}", "{^!ready}")
    check_read("{^!ready}", "{^!ready}")
    check_read("{^!ready ^^done ^n 1}", "{^!ready ^^done ^n 1}")
    check_read("(x ^!ready 1)", "(x ^!ready 1)")

  test "a quoted key names the same key as the bare symbol":
    check_read("{^\"x\" 1}", "{^x 1}")
    check_read("{^^\"x\"}", "{^^x}")
    check_read("{^!\"x\"}", "{^!x}")
    check_read("(x ^\"n\" 1)", "(x ^n 1)")
    check_read("{^\"content-type\" 1 ^\"a/b\" 2 ^\"P:m\" 3}",
               "{^content-type 1 ^a/b 2 ^P:m 3}")

  test "keys that are not plain symbols print quoted and read back":
    for key in ["!x", "^y", "a b", "", "0", "12", "-1", "a#b", "$a", "%a",
                ":a", "@a", "a,b", "a;b", "a'b", "a`b", "a\"b", "a(b", "a\nb"]:
      let src = "{^" & print(newStr(key)) & " 1}"
      check read(src).print() == src
      let flag = "{^^" & print(newStr(key)) & "}"
      check read(flag).print() == flag
      let node = "(x ^" & print(newStr(key)) & " 1)"
      check read(node).print() == node

  test "a flag consumes no value and a bare ^ still requires one":
    expect ReadError:
      discard read("{^!x 1}")
    expect ReadError:
      discard read("{^x}")

  test "the formatter quotes such keys and keeps them stable":
    let formatted = formatSource("{^\"a b\" 1 ^\"!x\" 2 ^plain 3}")
    check "^\"a b\" 1" in formatted
    check "^\"!x\" 2" in formatted
    check "^plain 3" in formatted
    check formatSource(formatted) == formatted

  test "@!key is false-flag sugar for meta":
    check_read("(x @!generated 1)", "(x @!generated 1)")
    check_read("(x @generated false 1)", "(x @!generated 1)")
    check_read("(x @@generated @!checked ^!ready)",
               "(x @@generated @!checked ^!ready)")

  test "^! outside a node or map is a read error":
    expect ReadError:
      discard read("[^!x]")
    expect ReadError:
      discard read("^!x")

suite "reader — incremental forms":
  test "every split sees the same forms and absolute locations":
    let source = """# comment
nil true 123 -4 2026-12-12T12:30Z
#< outer #< nested ># >#
#_ discarded {^name "é🙂" ^nested [1 false]}
#@ f """ & "\n\"escaped \\\"text\\\"\"" & """
#"regex"i  '🙂'  #B16#AB~
CD
{{"k" : #("head" @meta 1)}}
(-> + 2)
""" & "\"\"\"multi\n\nline\"\"\""
    let expected = readAllWithLocs(source, "input.gene")
    for boundary in 1 .. source.high:
      var scanner = initStreamReader("input.gene", ReadOptions(maxDepth: 128), 65536)
      var chunks = @[source[0 ..< boundary], source[boundary .. ^1]]
      let readChunk = proc(): string =
        if chunks.len > 0:
          result = chunks[0]
          chunks.delete(0)
      for index, form in expected.forms:
        let actual = scanner.readNextForm(readChunk)
        check actual.has
        check actual.value.print() == form.print()
        check actual.loc.line == expected.formLocs[index].line
        check actual.loc.col == expected.formLocs[index].col
      check not scanner.readNextForm(readChunk).has

  test "one-byte chunks preserve a long form across buffer compaction":
    let source = "[" & "nil ".repeat(20000) & "]\n42"
    var index = 0
    let readChunk = proc(): string =
      if index < source.len:
        result = $source[index]
        inc index
    var scanner = initStreamReader("input.gene", ReadOptions(maxDepth: 32), 100000)
    let form = scanner.readNextForm(readChunk)
    check form.value.listItems.len == 20000
    let next = scanner.readNextForm(readChunk)
    check next.value.intVal == 42
    check next.loc.line == 2
    check not scanner.readNextForm(readChunk).has

  test "later lexical errors wait for demand and preserve opening locations":
    for suffix in ["[", "\"unfinished"]:
      var pending = "nil " & suffix
      var pulls = 0
      let readChunk = proc(): string =
        inc pulls
        result = move pending
      var scanner = initStreamReader("input.gene", ReadOptions(maxDepth: 32), 100)
      let first = scanner.readNextForm(readChunk)
      check first.has and first.value.kind == vkNil
      check pulls == 1
      expect ReadIncompleteError:
        discard scanner.readNextForm(readChunk)
    var pending = "1\n[x"
    var scanner = initStreamReader("input.gene", ReadOptions(maxDepth: 32), 100)
    let readChunk = proc(): string = result = move pending
    discard scanner.readNextForm(readChunk)
    try:
      discard scanner.readNextForm(readChunk)
      check false
    except ReadIncompleteError as error:
      check error.contextFrames[0].line == 2
      check error.contextFrames[0].col == 1

  test "byte and nesting budgets also cover quoted and discarded forms":
    for (source, maxBytes) in [("\"abcd\"", 5), ("[[[[[0]]]]]", 100),
                              ("#_ #_ #_ #_ #_ 0", 100)]:
      var pending = source
      var scanner = initStreamReader("input.gene", ReadOptions(maxDepth: 3), maxBytes)
      expect ReadError:
        discard scanner.readNextForm(proc(): string = result = move pending)

  test "commas are accepted only as separators in lists and maps":
    check_read("[1, 2, 3]", "[1 2 3]")
    check_read("[1, 2,]", "[1 2]")
    check_read("#[1, 2,]", "#[1 2]")
    check_read("{^a 1, ^b 2,}", "{^a 1 ^b 2}")
    check_read("{{\"a\" : 1, \"b\" : 2,}}", "{{\"a\" : 1 \"b\" : 2}}")
    check_read("(quote [1, 2, 3])", "(quote [1 2 3])")
    for invalid in ["(f a, b)", "(+ 1, 2)", ",", "1, 2", "#@ , f x",
                    "[, 1]", "[1,, 2]", "[,]",
                    "{, ^a 1}", "{^a 1,, ^b 2}", "{,}",
                    "{{, \"a\" : 1}}", "{{\"a\" : 1,, \"b\" : 2}}"]:
      checkpoint invalid
      expect ReadError:
        discard readAll(invalid)

  test "formatter emits commas in parameter lists and preserves ^from:start":
    check formatSource("(fn f [a : Int ^from:start : Str = \"x\" rest...] a)") ==
      "(fn f [a : Int, ^from:start : Str = \"x\", rest...]\n  a)\n"
    check formatSource("(macro m [x ^entry:[k v]] `(+ %x %k %v))") ==
      "(macro m [x, ^entry:[k v]]\n  `(+ %x %k %v))\n"
    check formatSource("(fn [a b] (+ a b))") == "(fn [a, b]\n  (+ a b))\n"
