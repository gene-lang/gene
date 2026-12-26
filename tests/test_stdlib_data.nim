## Data-boundary library additions: base64, strict reading, and atomic byte
## files. These are what an application needs to exchange binary payloads and
## untrusted Gene text without evaluating anything.
import gene/[types, compiler, vm, printer]
import std/[os, strutils, unittest]

proc evalData(source: string): Value =
  run(compileSource(source), newGlobalScope())

proc dataError(source: string): string =
  try:
    discard evalData(source)
    ""
  except CatchableError as error:
    error.msg

suite "incremental Gene input":
  test "parse/read_stream yields each form without validating the suffix first":
    check evalData("""
      (let chunks ($to_stream ["nil [1" "" " 2] (" "f 1) ["]))
      (let forms ($parse/read_stream chunks))
      (let prefix [(forms .next) (forms .next) (forms .next)])
      [prefix (try (forms .next) catch ParseError "incomplete") (chunks .has_next)]
    """).print() == """[[nil [1 2] (f 1)] "incomplete" false]"""

suite "string and list receiver methods":
  test "list fill allocates large mutable lists with default or explicit values":
    check evalData("""
      (let zeros ($list/fill 1000000 0))
      (let missing ($list/fill 3))
      (let empty ($list/fill 0 "unused"))
      (zeros .set -1 7)
      (missing .set 1 "found")
      (empty .push 5)
      [zeros/.size zeros/0 zeros/999998 zeros/-1 missing empty
       ($list/fill 1 nil) ($list/fill 2 false)]
    """).print() == """[1000000 0 0 7 [nil "found" nil] [5] [nil] [false false]]"""

  test "list fill evaluates the value once and shares its identity":
    check evalData("""
      (var calls 0)
      (let xs ($list/fill 3 (do (set calls (+ calls 1)) [])))
      (xs/0 .push 7)
      (xs .set 1 [])
      [calls (same? xs/0 xs/2) (same? xs/0 xs/1) xs]
    """).print() == "[1 true false [[7] [] [7]]]"

  test "list fill rejects invalid lengths before allocating":
    check evalData("""
      [(try ($list/fill -1) catch TypeFault true)
       (try ($list/fill 3.0) catch TypeFault true)
       (try ($list/fill 9223372036854775807) catch TypeFault true)
       (try ($list/fill 9223372036854775808) catch TypeFault true)]
    """).print() == "[true true true true]"
    check "list/fill expects 1 or 2 arguments" in dataError("($list/fill)")
    check "list/fill expects 1 or 2 arguments" in dataError("($list/fill 1 0 0)")

  test "trim handles empty input and mixed ASCII and Unicode whitespace":
    check evalData("""
      [($str/trim "") ($str/trim " \t\r\n ") ($str/trim "  a💡b  ")
       ($str/trim " \u00a0β\u3000 ")]
    """).print() == """["" "" "a💡b" "β"]"""

  test "split preserves empty fields for byte and multibyte separators":
    check evalData("""
      [($str/split "" ",") ($str/split ",a,,é," ",") ($str/split "α💡💡β💡" "💡")]
    """).print() == """[[""] ["" "a" "" "é" ""] ["α" "" "β" ""]]"""

  test "exposes existing text operations on literals, symbols and computed receivers":
    check evalData("""
      (let text " A,éB ")
      [(text .split ",") text/.trim text/.lower text/.upper
       (text .contains? "é") (text .starts_with? " A") (text .ends_with? " ")
       text/.byte_size ("" .empty?) (" " .empty?)
       (("a,b" .split ",") .get 1)]
    """).print() == "[[\" A\" \"éB \"] \"A,éB\" \" a,éb \" \" A,éB \" true true true 7 true false \"b\"]"
    check evalData("""
      (let text "Aé🙂Z")
      [(text .slice_bytes 1 4) (text .slice_bytes 1 1)
       ($str/from_utf8 text/.to_utf8)]
    """).print() == "[\"é\" \"\" \"Aé🙂Z\"]"

  test "list get uses path indexing and join uses the existing string function":
    check evalData("""
      (let xs [10 nil 30])
      [(xs .get 0) (xs .get -1) (xs .get 1) ($absent? (xs .get 3))
       ($absent? (xs .get -4)) ($absent? ([] .get 0))
       (["a" "b"] .join) (["a" "b"] .join " / ") ([] .join ",")]
    """).print() == "[10 30 nil true true true \"ab\" \"a / b\" \"\"]"

  test "the documentation extraction that failed in the harness now works":
    check evalData("""
      (let chapter "Introduction## StatefulA small example## Next")
      (((chapter .split "## Stateful") .get 1) .split "##")
    """).print() == "[\"A small example\" \" Next\"]"

  test "namespace functions and messages share their native identity across applications":
    for i in 0..2:
      let scope = newGlobalScope(newApplication(getCurrentDir()))
      let strType = run(compileSource("Str"), scope)
      for name in ["split", "trim", "lower", "upper", "empty?", "byte_size",
                   "slice_bytes", "to_utf8", "starts_with?", "ends_with?", "contains?",
                   "pad_start", "pad_end", "repeat", "index_of", "slice", "replace"]:
        check typeDirectMessage(strType, name).bits ==
          run(compileSource("$str/" & name), scope).bits
      check typeDirectMessage(run(compileSource("List"), scope), "join").bits ==
        run(compileSource("$str/join"), scope).bits

  test "preserves validation and leaves ambiguous string indexing explicit":
    for (source, message) in [
        ("(\"a,b\" .split \"\")", "separator must not be empty"),
        ("(\"a,b\" .split)", "str/split expects 2 arguments"),
        ("(\"a,b\" .split 1)", "separator expects a Str"),
        ("([1] .get \"0\")", "expects an Int"),
        ("([1] .get)", "List/get expects 2 arguments"),
        ("([1] .join \",\")", "str/join item expects a Str"),
        ("(\"é\" .slice_bytes 1 1)", "start must be a UTF-8 boundary"),
        ("(\"x\" .get 0)", "no message 'get' on Str")]:
      check message in dataError(source)

suite "text, radix, modulo, map, and environment helpers":
  test "pad, repeat, index_of, slice, and replace count characters":
    check evalData("""
      [($str/pad_start "f" 2 "0") ($str/pad_start "7" 3) ($str/pad_end "ab" 4 ".")
       ($str/pad_start "héllo" 3 "0") ($str/pad_start "é" 3 "·") ("x" .pad_end 2 "-")]
    """).print() == """["0f" "  7" "ab.." "héllo" "··é" "x-"]"""
    check evalData("""
      [($str/repeat "ab" 3) ($str/repeat "x" 0) ("-" .repeat 2)]
    """).print() == """["ababab" "" "--"]"""
    check evalData("""
      [($str/index_of "héllo" "l") ($str/index_of "abc" "z") ($str/index_of "abc" "")
       ("a🙂b" .index_of "b")]
    """).print() == "[2 nil 0 2]"
    check evalData("""
      [($str/slice "héllo" 1 3) ($str/slice "abc" 1 10) ($str/slice "abc" 5 9)
       ($str/slice "abc" 2 2) ("a🙂b" .slice 1 2)
       ($str/slice "héllo" ($str/index_of "héllo" "l") 5)]
    """).print() == """["él" "bc" "" "" "🙂" "llo"]"""
    check evalData("""
      [($str/replace "a.b.c" "." "::") ($str/replace "aaa" "aa" "b")
       ($str/replace "abc" "z" "y") ("x+y" .replace "+" "")]
    """).print() == """["a::b::c" "ba" "abc" "xy"]"""
    for (source, message) in [
        ("($str/pad_start \"f\" 2 \"00\")", "fill must be a one-character Str"),
        ("($str/pad_start \"f\" -1)", "width must be non-negative"),
        ("($str/repeat \"a\" -1)", "count must be non-negative"),
        ("($str/slice \"abc\" 2 1)", "start must not exceed end"),
        ("($str/slice \"abc\" -1 1)", "must be non-negative"),
        ("($str/replace \"abc\" \"\" \"x\")", "old must not be empty"),
        ("($str/index_of \"abc\" 1)", "needle expects a Str")]:
      check message in dataError(source)

  test "parse_int and from_int take an optional ^radix":
    check evalData("""
      [($parse/parse_int "ff" ^radix 16) ($parse/parse_int "-1010" ^radix 2)
       ($parse/parse_int " Zz " ^radix 36) ($parse/parse_int "42" ^radix 10)
       ($parse/parse_int "42") ($parse/parse_int "-8000000000000000" ^radix 16)]
    """).print() == "[255 -10 1295 42 42 -9223372036854775808]"
    check evalData("""
      [($str/from_int 255 ^radix 16) ($str/from_int -10 ^radix 2) ($str/from_int 0 ^radix 7)
       ($str/from_int 1295 ^radix 36) ($str/from_int 42) ($str/from_int -42 ^radix 10)
       ($str/from_int -9223372036854775808 ^radix 16)
       ($str/from_int 99999999999999999999 ^radix 16)
       ($str/pad_start ($str/from_int 10 ^radix 16) 2 "0")]
    """).print() == """["ff" "-1010" "0" "zz" "42" "-42" "-8000000000000000" "56bc75e2d630fffff" "0a"]"""
    check evalData("""
      [(try ($parse/parse_int "fg" ^radix 16) catch ParseError $err/.message)
       (try ($parse/parse_int "8000000000000000" ^radix 16) catch ParseError "overflow")
       (try ($parse/parse_int "" ^radix 2) catch ParseError "empty")
       (try ($parse/parse_int "0x1f" ^radix 16) catch ParseError "prefix")]
    """).print() == """["parse_int: invalid integer: fg" "overflow" "empty" "prefix"]"""
    for (source, message) in [
        ("($parse/parse_int \"1\" ^radix 1)", "^radix must be an Int in 2..36"),
        ("($parse/parse_int \"1\" ^radix 37)", "^radix must be an Int in 2..36"),
        ("($parse/parse_int \"1\" ^base 16)", "accepts only ^radix"),
        ("($str/from_int 1 ^radix 40)", "^radix must be an Int in 2..36"),
        ("($str/from_int 1.5)", "str/from_int expects an Int")]:
      check message in dataError(source)

  test "parse_float accepts Gene Float spellings and raises ParseError on bad input":
    check evalData("""
      [($parse/parse_float "3.14") ($parse/parse_float " 1.5 ")
       ($parse/parse_float "1_000") ($parse/parse_float "+5")
       ($parse/parse_float "1e10") ($parse/parse_float "+.5")
       ($parse/parse_float "-.5") ($parse/parse_float "inf")
       ($parse/parse_float "-inf")]
    """).print() == "[3.14 1.5 1000.0 5.0 10000000000.0 0.5 -0.5 inf -inf]"
    check evalData("""($to_str ($parse/parse_float "nan"))""").print() == "\"nan\""
    check evalData("""
      [(try ($parse/parse_float "") catch ParseError "empty")
       (try ($parse/parse_float "   ") catch ParseError "blank")
       (try ($parse/parse_float "12abc") catch ParseError $err/.message)
       (try ($parse/parse_float "1.2.3") catch ParseError "dots")
       (try ($parse/parse_float "0x1f") catch ParseError "hex")]
    """).print() == """["empty" "blank" "parse_float: invalid number: 12abc" "dots" "hex"]"""
    for (source, message) in [
        ("($parse/parse_float 1)", "expects a Str"),
        ("($parse/parse_float \"1.0\" ^radix 10)", "does not accept named arguments")]:
      check message in dataError(source)

  test "node/general_map keeps written order, duplicates, and syntax keys":
    check evalData("""
      [($node/general_map [])
       ($node/general_map [["a" 1] [2 "b"]])
       ($node/general_map [[(quote a) 1] [(quote a) 2]])
       ($node/general_map [[(quote (f x)) [1 2]]])]
    """).print() == """[{{}} {{"a" : 1 2 : "b"}} {{a : 1 a : 2}} {{(f x) : [1 2]}}]"""
    for (source, message) in [
        ("($node/general_map 1)", "expects a List of [key value] pairs"),
        ("($node/general_map [[1]])", "expects a List of [key value] pairs"),
        ("($node/general_map)", "expects 1 argument")]:
      check message in dataError(source)

  test "node/pipeline constructs value pipelines and pipeline functions":
    check evalData("""
      (let p1 ($node/pipeline [[($to_sym "->") (quote (f c))]
                               [($to_sym "=>") (quote (g _))]] ^input (quote a)))
      (let p2 ($node/pipeline [[($to_sym "->") (quote (f ^k _))]
                               [($to_sym "=>") (quote (g @trace 1))]] ^^immutable))
      (let p3 ($node/pipeline [[($to_sym "->") (quote (f))]] ^input nil))
      [p1 p2 p3
       (== p1 (quote (a -> f c => g _)))
       (== p2 (quote #(-> f ^k _ => g @trace 1)))
       (== p3 (quote (nil -> f)))]
    """).print() == "[(a -> f c => g _) #(-> f ^k _ => g @trace 1) (nil -> f) true true true]"
    for (source, message) in [
        ("($node/pipeline [])", "expects a non-empty List"),
        ("($node/pipeline [[($to_sym \"~>\") (quote (f))]])", "expects a non-empty List"),
        ("($node/pipeline [[($to_sym \"->\") 1]])", "expects a non-empty List"),
        ("($node/pipeline [[($to_sym \"->\") (quote (f _ _))]])", "at most one direct '_' slot"),
        ("($node/pipeline [[($to_sym \"->\") (quote (f))]] ^immutable 1)", "^immutable expects Bool"),
        ("($node/pipeline [[($to_sym \"->\") (quote (f))]] ^bogus 1)", "unexpected argument: bogus")]:
      check message in dataError(source)

  test "time accepts a nil offset for floating zoned times":
    check evalData("""
      [($time 9 30 0 0 nil "America/New_York")
       (== ($time 9 30 0 0 nil "America/New_York") 09:30[America/New_York])
       ($time 9 30 15 500000 nil "Etc/UTC")
       (== ($time 9 30 0 0 nil) 09:30)]
    """).print() == "[09:30:00[America/New_York] true 09:30:15.5[Etc/UTC] true]"

  test "math/mod is floor modulo; // stays the truncating remainder":
    check evalData("""
      [($math/mod -30 360) ($math/mod 7 3) ($math/mod -7 3) ($math/mod 7 -3)
       ($math/mod 6 3) ($math/mod -7.5 2) ($math/mod 7 2.0) (// -30 360)
       ($math/mod 99999999999999999999 7)]
    """).print() == "[330 1 2 -2 0 0.5 1.0 -30 1]"
    check "division by zero" in dataError("($math/mod 1 0)")
    check "division by zero" in dataError("($math/mod 1.5 0.0)")
    check "expects a number" in dataError("($math/mod \"1\" 2)")

  test "map_keys and map_values follow iteration order":
    check evalData("""
      (var m {^b 1 ^a 2})
      (m .put "c" 3)
      [($map_keys m) ($map_values m) (m .keys) (m .values) ($map_keys {})
       ($map_keys `(f ^x 1 y)) ($map_values `(f ^x 1 y))
       ((m .keys) .map (fn [k] (m .get k)))]
    """).print() == """[["b" "a" "c"] [1 2 3] ["b" "a" "c"] [1 2 3] [] ["x"] [1] [1 2 3]]"""
    check "map_keys expects a Map or a node, got List" in dataError("($map_keys [1])")

  test "os/set_env sets and removes a process variable":
    check evalData("""
      [($os/set_env "GENE_STDLIB_DATA_SET_ENV" "v1")
       ($os/env? "GENE_STDLIB_DATA_SET_ENV")
       ($os/set_env "GENE_STDLIB_DATA_SET_ENV" nil)
       ($os/env? "GENE_STDLIB_DATA_SET_ENV")
       ($os/set_env "GENE_STDLIB_DATA_SET_ENV" nil)]
    """).print() == """[nil "v1" nil nil nil]"""
    check not existsEnv("GENE_STDLIB_DATA_SET_ENV")
    check "must be non-empty" in dataError("($os/set_env \"A=B\" \"x\")")
    check "expects a Str or nil" in dataError("($os/set_env \"X\" 1)")
    check "expects 2 arguments" in dataError("($os/set_env \"X\")")

suite "owned byte slices":
  test "preserves binary bytes, empty boundaries, and source lifetime":
    check evalData("""
      (fn sliced []
        (let input ($binary/from_list [0 255 128 65 0]))
        ($binary/slice input 1 3))
      [($binary/to_list (sliced))
       ($binary/to_list ($binary/slice ($binary/from_list []) 0 0))
       ($binary/to_list ($binary/slice ($binary/from_list [1 2]) 2 0))]
    """).print() == "[[255 128 65] [] []]"

  test "rejects negative, oversized, and overflowing ranges":
    for bounds in ["-1 1", "0 -1", "3 0", "1 2",
                   "9223372036854775807 1", "1 9223372036854775807"]:
      check "bytes/slice range out of bounds" in dataError(
        "($binary/slice ($binary/from_list [1 2]) " & bounds & ")")

suite "UTF-8 byte decoding":
  test "decodes valid documents including empty text and non-ASCII characters":
    check evalData("($binary/decode_utf8 ($binary/from_str \"héllo 世界\"))").print() ==
      "\"héllo 世界\""
    check evalData("($binary/decode_utf8 ($binary/from_list []))").print() == "\"\""

  test "rejects invalid sequences without changing raw byte-string conversion":
    for encoded in ["[255]", "[192 128]", "[224 128 128]", "[237 160 128]",
                    "[240 128 128 128]", "[244 144 128 128]", "[240 159 146]"]:
      check "invalid UTF-8" in dataError("($binary/decode_utf8 ($binary/from_list " & encoded & "))")
    check evalData("($str/byte_size ($binary/decode_utf8 ($binary/from_list [244 143 191 191])))").print() == "4"
    check evalData("($str/byte_size ($binary/to_str ($binary/from_list [255])))").print() == "1"

suite "IEEE CRC-32":
  test "matches standard, empty and binary checksum vectors":
    check evalData("($binary/crc32 ($binary/from_str \"123456789\"))").print() == "3421780262"
    check evalData("($binary/crc32 ($binary/from_list []))").print() == "0"
    check evalData("($binary/crc32 ($binary/from_list [0]))").print() == "3523407757"
    check evalData("($binary/crc32 ($binary/from_list [255]))").print() == "4278190080"
    check evalData("($binary/crc32 ($binary/from_str \"IEND\"))").print() == "2923585666"

  test "requires an explicit byte input":
    check "Bytes" in dataError("($binary/crc32 \"123456789\")")

suite "base64":
  test "encodes Str and Bytes with padding and no line breaks":
    check evalData("($base64/encode \"hello\")").print() == "\"aGVsbG8=\""
    check evalData("($base64/encode \"\")").print() == "\"\""
    check evalData("($base64/encode ($binary/from_list [255 0 128]))").print() ==
      "\"/wCA\""
    # 60 bytes would wrap under MIME; the encoding here never does.
    check evalData("(var bytes []) (repeat i in 60 (bytes .push 65)) " &
                   "($str/contains? ($base64/encode ($binary/from_list bytes)) \"\\n\")"
                  ).print() == "false"

  test "decodes to Bytes and round-trips binary data":
    check evalData("($binary/to_list ($base64/decode \"/wCA\"))").print() ==
      "[255 0 128]"
    check evalData("($binary/to_str ($base64/decode ($base64/encode \"héllo\")))"
                  ).print() == "\"héllo\""

  test "rejects text that is not canonical base64":
    for source in ["($base64/decode \"aGVsbG8\")",        # missing padding
                   "($base64/decode \"aGV sbG8=\")",      # embedded space
                   "($base64/decode \"aGVsbG9=\")",       # non-zero trailing bits
                   "($base64/decode \"*GVsbG8=\")"]:      # outside the alphabet
      check dataError(source) == "base64/decode expects canonical base64 text"
    check dataError("($base64/encode 12)") == "base64/encode expects Bytes or a Str"

suite "strict reading":
  test "read_all keeps its ordinary behaviour without strict options":
    check evalData("(($parse/read_all \"(a ^x 1 ^x 2)\") .next)").print() ==
      "(a ^x 2)"

  test "reject_duplicate_props refuses a repeated property":
    let message = dataError(
      "(($parse/read_all \"(a ^x 1 ^x 2)\" ^^reject_duplicate_props) .next)")
    check "duplicate property '^x'" in message
    check evalData("(($parse/read_all \"(a ^x 1 (b ^y 2))\" " &
                   "^^reject_duplicate_props) .next)").print() ==
      "(a ^x 1 (b ^y 2))"

  test "max_depth bounds nesting":
    check "reader max_depth exceeded (2)" in dataError(
      "(($parse/read_all \"(a (b (c (d))))\" ^max_depth 2) .next)")
    check evalData("(($parse/read_all \"(a (b))\" ^max_depth 2) .next)").print() ==
      "(a (b))"

  test "a strict read failure is a catchable ParseError":
    check evalData("(try (($parse/read_all \"(a ^x 1 ^x 2)\" " &
                   "^^reject_duplicate_props) .next) " &
                   "catch ParseError \"caught\")").print() == "\"caught\""

  test "unknown and conflicting options are refused":
    check "unexpected named argument: depth" in
      dataError("($parse/read_all \"(a)\" ^depth 2)")
    check "^locs is not available" in
      dataError("($parse/read_all \"(a)\" ^^locs ^max_depth 2)")

suite "atomic byte files":
  test "remove_dir removes only empty directories and tolerates absence":
    let path = getTempDir() / "gene_remove_empty_dir"
    createDir(path)
    defer:
      if dirExists(path): removeDir(path)
    let quoted = "\"" & path & "\""
    writeFile(path / "keep.txt", "keep")
    check dataError("($fs/remove_dir " & quoted & ")").len > 0
    check readFile(path / "keep.txt") == "keep"
    removeFile(path / "keep.txt")
    check evalData("($fs/remove_dir " & quoted & ")").print() == "nil"
    check not dirExists(path)
    check evalData("($fs/remove_dir " & quoted & ")").print() == "nil"

  test "write_bytes_atomic replaces a file with exactly the given bytes":
    let path = getTempDir() / "gene_write_bytes_atomic.bin"
    defer:
      if fileExists(path): removeFile(path)
    let quoted = "\"" & path & "\""
    check evalData("($fs/write_bytes_atomic " & quoted &
                   " ($binary/from_list [1 2 255 0])) " &
                   "($binary/to_list ($fs/read_bytes " & quoted & "))").print() ==
      "[1 2 255 0]"
    check evalData("($fs/write_bytes_atomic " & quoted &
                   " ($binary/from_list [7])) " &
                   "($binary/to_list ($fs/read_bytes " & quoted & "))").print() ==
      "[7]"
    # No staging file is left beside the destination.
    for kind, entry in walkDir(getTempDir()):
      check not (extractFilename(entry).startsWith(
        "gene_write_bytes_atomic.bin.gene-tmp-"))

  test "write_bytes_atomic requires Bytes":
    check "expects Bytes" in
      dataError("($fs/write_bytes_atomic \"/tmp/x\" \"text\")")
