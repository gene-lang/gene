import gene/[gir, gir_binary, gir_codec, vm]
import std/[monotimes, os, strutils, times, unittest]

let dir = getTempDir() / "gene_gir_binary_tests"
createDir(dir)

proc compile(name, source: string): ExecutableGir =
  writeFile(dir / name, source)
  let app = newApplication(dir)
  app.compileFileModuleBundle(dir / name, app.applicationPackage.id)

const sources = [
  ("plain.gene", "(mod plain) (var x 1) (fn add [a b] (+ a b)) (var y (add x 2))"),
  ("macros.gene",
   "(mod macros) (fn helper ^^private [x] (+ x 1)) " &
   "(macro module_name [] this_mod/.name) (macro computed [x] (helper x)) " &
   "(macro swap [a b] (let tmp ($gensym \"tmp\")) " &
   "  `(do (var %tmp %a) (set %a %b) (set %b %tmp))) " &
   "(var tmp 1) (var y 2) (swap tmp y) (var observed [tmp y (computed 3)])"),
  ("data.gene",
   "(mod data) (var m {^a 1 ^b [1 2.5 \"s\" :sym nil true]}) " &
   "(var n (quote (a ^k 1 b [c] #[1 2] #{^z 2})))" &
   "(class Point (field x) (field y) (method sum [] (+ x y)))" &
   "(var r (try (throw \"x\") catch e e))"),
  ("jit.gene",
   "(mod jit) (var n 9) (var x ($jit (do (var t 0) (repeat i in n (set t (+ t i))) t))) " &
   "(fn f [q] ($jit (+ q 1)) ($jit (* q 2)))"),
  # The try's own declaration gives it a block frame, whose slots the inlined
  # `for` and `if` in the try body reserve.
  ("try_for.gene",
   "(mod try_for) (fn total [items] (try (var t 0) " &
   "(for x in items (var y (+ x 1)) (set t (+ t y))) " &
   "(if (> t 3) (var z t) (set t (+ z 1))) t catch Error -1)) " &
   "(var r (total [1 2 3]))"),
  ("ffi.gene", "(mod ffi) (ffi/fn strlen ^library libc ^symbol \"strlen\" [s : C/Int] : C/Int)")
]

suite "binary GIR codec":
  test "a round trip is the same artifact as far as the JSON codec can tell":
    for (name, source) in sources:
      let original = compile(name, source)
      let binary = encodeExecutableGirBinary(original)
      let decoded = decodeExecutableGirBinary(binary)
      check encodeExecutableGir(decoded) == encodeExecutableGir(original)

  test "the encoding is deterministic and stable across a round trip":
    for (name, source) in sources:
      let original = compile(name, source)
      let binary = encodeExecutableGirBinary(original)
      check encodeExecutableGirBinary(compile(name, source)) == binary
      check encodeExecutableGirBinary(decodeExecutableGirBinary(binary)) == binary

  test "it is much smaller than the JSON payload":
    let original = compile("macros.gene", sources[1][1])
    check encodeExecutableGirBinary(original).len * 3 <
      encodeExecutableGir(original).len

  test "truncation, trailing bytes and a wrong header are rejected":
    let binary = encodeExecutableGirBinary(compile("plain.gene", sources[0][1]))
    for cut in [0, 1, 7, 8, 9, binary.len div 2, binary.len - 1]:
      expect(CatchableError): discard decodeExecutableGirBinary(binary[0 ..< cut])
    expect(CatchableError): discard decodeExecutableGirBinary(binary & "\0")
    expect(CatchableError):
      discard decodeExecutableGirBinary("NOTAGIR\0" & binary[8 .. ^1])
    expect(CatchableError): discard decodeExecutableGirBinary("{\"gir_format\":47}")

  test "a flipped byte never crashes the decoder":
    let binary = encodeExecutableGirBinary(compile("data.gene", sources[2][1]))
    var rejected = 0
    for index in 0 ..< binary.len:
      var damaged = binary
      damaged[index] = char(uint8(damaged[index]) xor 0xFF'u8)
      try:
        let decoded = decodeExecutableGirBinary(damaged)
        # Surviving damage must still be a well-formed bundle.
        discard encodeExecutableGirBinary(decoded)
      except CatchableError:
        inc rejected
    check rejected > 0

  test "forged counts do not allocate":
    var binary = encodeExecutableGirBinary(compile("plain.gene", sources[0][1]))
    # 9 bytes of magic and format, then the string count.
    binary = binary[0 ..< 9] & "\xFF\xFF\xFF\xFF\x7F" & binary[10 .. ^1]
    expect(CatchableError): discard decodeExecutableGirBinary(binary)

  test "a real artifact decodes identically (GENE_GIR_SAMPLE)":
    let path = getEnv("GENE_GIR_SAMPLE")
    if path.len == 0 or not fileExists(path):
      skip()
    else:
      let original = decodeExecutableGir(readFile(path))
      let binary = encodeExecutableGirBinary(original)
      echo "json ", readFile(path).len, " binary ", binary.len
      let started = getMonoTime()
      let decoded = decodeExecutableGirBinary(binary)
      echo "binary decode ms ", (getMonoTime() - started).inMilliseconds
      check encodeExecutableGirBinary(decoded) == binary
      check encodeExecutableGir(decoded) == encodeExecutableGir(original)
