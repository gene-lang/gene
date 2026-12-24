## `asm`: the encoders against reference bytes, and the form as a program
## uses it.
##
## Each line of `fixtures/asm_*.txt` is the bytes clang gives for one
## instruction, then that instruction as `asm` spells it.

import std/[os, strutils, tables, unittest]
import gene/[types, reader, compiler, vm, printer, assembler, gir, gir_codec]
import tools/fmt

const fixtures = currentSourcePath().parentDir / "fixtures"

proc bytesOf(cpu, form: string): string =
  ## The bytes of one instruction, or the message it is refused with.
  let code = readAll("[" & form & " (ret)]")[0]
  let stop = if cpu == "arm64": 4 else: 1
  try:
    let bytes = assembleFor(cpu, code, [])
    for i in 0 ..< bytes.len - stop: result.add bytes[i].toHex.toLowerAscii
  except AsmError as error: result = error.msg

proc outcome(source: string): string =
  try: result = run(compileSource(source), newGlobalScope()).print()
  except GeneError as error: result = "error: " & error.msg

const
  add = "(asm add [a : I64 b : I64] : I64 ^arm64 [(add x0 a b) (ret)] " &
    "^x86_64 [(lea rax [a + b]) (ret)]) "
  dot = """
(asm dot [xs : (Buffer F32) ys : (Buffer F32) n : I64] : F32
  ^arm64 [
    (movi v0.4s 0)
    (label loop)
    (ldr q1 (post xs 16))
    (ldr q2 (post ys 16))
    (fmla v0.4s v1.4s v2.4s)
    (subs n n 4)
    (b.gt loop)
    (faddp v0.4s v0.4s v0.4s)
    (faddp s0 v0.2s)
    (ret)
  ]
  ^x86_64 [
    (xorps xmm0 xmm0)
    (label loop)
    (movups xmm1 [xs])
    (movups xmm2 [ys])
    (mulps xmm1 xmm2)
    (addps xmm0 xmm1)
    (add xs 16)
    (add ys 16)
    (sub n 4)
    (jg loop)
    (movhlps xmm1 xmm0)
    (addps xmm0 xmm1)
    (movaps xmm1 xmm0)
    (shufps xmm1 xmm1 85)
    (addss xmm0 xmm1)
    (ret)
  ]
)
"""

suite "asm encoders":
  for cpu in AsmCpus:
    test cpu & " gives the reference bytes":
      var count = 0
      for line in lines(fixtures / "asm_" & cpu & ".txt"):
        let space = line.find(' ')
        checkpoint line
        check bytesOf(cpu, line[space + 1 .. ^1]) == line[0 ..< space]
        inc count
      check count > 400

  test "operands that do not fit are refused":
    for (cpu, form, message) in [
        ("arm64", "(add x0 x1 w2)", "operands do not fit add"),
        ("arm64", "(add x0 x1 99999)", "does not fit add"),
        ("arm64", "(add x0 x1 -9223372036854775808)", "does not fit add"),
        ("arm64", "(add xzr x1 1)", "zero register"),
        ("arm64", "(mov x0 0x123456789)", "use movz and movk"),
        ("arm64", "(and x0 x1 5)", "no encoding"),
        ("arm64", "(ldr x0 [x1 40000])", "cannot be reached"),
        ("arm64", "(ldr x0 [w1])", "x register"),
        ("arm64", "(mov x18 1)", "operating system"),
        ("arm64", "(lsl x0 x1 64)", "between 0 and 63"),
        ("arm64", "(mul v0.2d v1.2d v2.2d)", "do not fit mul"),
        ("arm64", "(csel x0 x1 x2 zz)", "not a condition"),
        ("arm64", "(frob x0)", "no instruction"),
        ("arm64", "(b missing)", "label is not defined"),
        ("arm64", "(word 0x1ffffffff)", "does not fit 4 byte"),
        ("arm64", "(negs v0.4s v1.4s)", "not vectors"),
        ("arm64", "(mov w0 0xFFFFFFFFFFFFFFFF)", "does not fit a w register"),
        ("arm64", "(add w0 w1 0xFFFFFFFFFFFFFFFF)", "does not fit add"),
        ("arm64", "(ldr x0 [x1 0xFFFFFFFFFFFFFFF8])", "out of range"),
        ("arm64", "(word 0xFFFFFFFFFFFFFFFF)", "does not fit 4 byte"),
        ("arm64", "7", "written (name operand ...)"),
        ("x86_64", "(add rax ecx)", "differ in size"),
        ("x86_64", "(add rax 0x1ffffffff)", "32 bits"),
        ("x86_64", "(mov [rdi] 1)", "size is not known"),
        ("x86_64", "(mov [rax] [rcx])", "size is not known"),
        ("x86_64", "(mov rax [rcx * 3])", "scale is 1, 2, 4 or 8"),
        ("x86_64", "(mov rax [rcx rdx])", "write + or -"),
        ("x86_64", "(mov rax [ecx])", "64-bit registers"),
        ("x86_64", "(mov rax [rcx +])", "ends in an operator"),
        ("x86_64", "(shl rax rcx)", "by a constant or by cl"),
        ("x86_64", "(mov ah 1)", "does not take ah"),
        ("x86_64", "(sete eax)", "writes a byte"),
        ("x86_64", "(mov eax 0xFFFFFFFFFFFFFFFF)", "does not fit 32 bits"),
        ("x86_64", "(add cl 0xFFFFFFFFFFFFFF80)", "does not fit 8 bits"),
        ("x86_64", "(dword 0xFFFFFFFFFFFFFFFF)", "does not fit 4 byte"),
        ("x86_64", "(movaps (byte [rdi]) xmm0)", "reaches 16 bytes"),
        ("x86_64", "(movups xmm0 (qword [rdi]))", "reaches 16 bytes"),
        ("x86_64", "(addps xmm0 (word [rdi]))", "reaches 16 bytes"),
        ("x86_64", "(addss xmm0 (qword [rdi]))", "reaches 4 bytes"),
        ("x86_64", "(pslld xmm0 (dword [rdi]))", "reaches 16 bytes"),
        ("x86_64", "(jmp missing)", "label is not defined")]:
      checkpoint cpu & " " & form
      check message in bytesOf(cpu, form)

  test "all 64 bits of a literal reach a 64-bit operand":
    check bytesOf("arm64", "(mov x0 0xFFFFFFFFFFFFFFFF)") ==
      bytesOf("arm64", "(mov x0 -1)")
    check bytesOf("x86_64", "(mov rax 0x9E3779B97F4A7C15)") ==
      "48b8157c4a7fb979379e"
    check bytesOf("x86_64", "(qword 0xFFFFFFFFFFFFFFFE)") == "feffffffffffffff"

  test "a size may repeat what the instruction reaches":
    for (sized, plain) in [
        ("(addss xmm0 (dword [rdi]))", "(addss xmm0 [rdi])"),
        ("(movsd (qword [rdi]) xmm0)", "(movsd [rdi] xmm0)"),
        ("(cvtss2sd xmm0 (dword [rdi]))", "(cvtss2sd xmm0 [rdi])"),
        ("(cvtsd2ss xmm0 (qword [rdi]))", "(cvtsd2ss xmm0 [rdi])"),
        ("(movhps xmm0 (qword [rdi]))", "(movhps xmm0 [rdi])"),
        ("(cvttsd2si rax (qword [rdi]))", "(cvttsd2si rax [rdi])")]:
      checkpoint sized
      check bytesOf("x86_64", sized) == bytesOf("x86_64", plain)

  test "labels are distances from the right place":
    check bytesOf("arm64", "(b here) (nop) (label here)") == "020000141f2003d5"
    check bytesOf("arm64", "(label here) (cbz x1 here)") == "010000b4"
    check bytesOf("arm64", "(tbnz w1 3 here) (label here)") == "21001837"
    check bytesOf("arm64", "(adr x1 here) (nop) (label here)") == "410000101f2003d5"
    check bytesOf("x86_64", "(jmp here) (nop) (label here)") == "e90100000090"
    check bytesOf("x86_64", "(label here) (jne here)") == "0f85faffffff"
    # An immediate after the address still counts.
    check bytesOf("x86_64", "(cmp (dword [here]) 5) (label here)") ==
      "833d0000000005"

suite "asm declarations":
  test "mistakes are reported with the instruction, on every machine":
    for (source, message) in [
        ("(asm f [a : I64] : I64 ^arm64 [(ret)] ^x86_64 [(movv rax a) (ret)])",
         "no instruction asm knows as movv\n  in (movv rax a)"),
        ("(asm f [a : I64] : I64 ^arm64 [(addd x0 a 1) (ret)] ^x86_64 [(ret)])",
         "in (addd x0 a 1)"),
        ("(asm f [a : I64] : I64 ^amr64 [(ret)])", "does not know ^amr64"),
        ("(asm f [a : I64] : I64)", "requires a section for a CPU"),
        ("(asm f [a : I64] ^arm64 [(ret)])", "requires a result type"),
        ("(asm f [a] : I64 ^arm64 [(ret)])", "needs a type"),
        ("(asm f [a : Int] : I64 ^arm64 [(ret)])", "use I64"),
        ("(asm f [a : Str] : I64 ^arm64 [(ret)])", "does not take: Str"),
        ("(asm f [x0 : I64] : I64 ^arm64 [(ret)])", "name of a register"),
        ("(asm f [rdi : I64] : I64 ^arm64 [(ret)])", "name of a register"),
        ("(asm f [a : I64 a : I64] : I64 ^arm64 [(ret)])", "repeats"),
        ("(asm f [a : I64 b : I64 c : I64 d : I64 e : I64 g : I64 h : I64] " &
         ": I64 ^arm64 [(ret)])", "at most 6"),
        ("(asm f [a : I64] : I64 ^arm64 [(add x0 a 1)])", "must end in ret"),
        ("(asm f [] : I64 ^arm64 [])", "must end in ret"),
        ("(asm f [] : I64 ^arm64 (ret))", "must be a list"),
        ("(asm f [] : I64 ^arm64 [(label a) (label a) (ret)])", "defined twice"),
        ("(asm)", "requires a parameter list")]:
      checkpoint source
      check message in outcome(source)

  test "an empty name from a macro is refused, not fatal":
    for form in ["[%s : I64] : I64 ^arm64 [(ret)]",
                 "[a : I64] : I64 ^arm64 [(mov x0 (lane %s 1)) (ret)]",
                 "[a : I64] : I64 ^arm64 [(mov x0 %s) (ret)]",
                 "[a : I64] : I64 ^x86_64 [(mov rax %s) (ret)]"]:
      checkpoint form
      check "error" in outcome("(macro m [] (let s ($to_sym \"\")) `(asm " & form & ")) (m)")

  test "the compiled call holds the code for every CPU":
    let chunk = compileSource(add)
    let artifact = ExecutableGir(entryIdentity: "asm",
      modules: @[CompiledModule(identity: "asm", chunk: chunk,
        macroExports: initTable[string, MacroDef](),
        compileInterface: newCompileNamespaceInterface())])
    let bundle = encodeExecutableGir(artifact)
    check "0000018BC0035FD6" in bundle       # add x0, x0, x1; ret
    check "488D0437C3" in bundle             # lea rax, [rdi + rsi]; ret

  test "an instruction is not a call of a macro with its name":
    check "error" notin outcome(
      "(macro add [a b c] `(panic \"called\")) " &
      "(asm f [a : I64] : I64 ^arm64 [(add x0 a 1) (ret)] ^else [a]) 1")

  test "the formatter keeps one instruction to a line":
    let source = dot.strip & "\n"
    check formatSource(source.replace("xs : (Buffer F32) ys : (Buffer F32) n",
      "xs : (Buffer F32), ys : (Buffer F32), n")) == source.replace(
      "xs : (Buffer F32) ys : (Buffer F32) n",
      "xs : (Buffer F32), ys : (Buffer F32), n")

  test "code without ffi cannot run asm":
    let scope = sandboxedBuiltins(newApplication(), @[])
    expect GeneError: discard run(compileSource(add), newScope(scope))

when asmHostCpu.len > 0:
  suite "asm calls on " & asmHostCpu:
    test "named, bound and immediate forms":
      check outcome(add & "(add 1 2)") == "3"
      check outcome("(let f " & add.replace("asm add", "asm") & ") [(f -5 2) f]") ==
        "[-3 (asm f)]"
      check outcome("(" & add.replace("asm add", "asm").strip & " 4 5)") == "9"
      check outcome("(fn f [x] " & add & " (add x 1)) [(f 1) (f 2)]") == "[2 3]"
      check outcome(add & "([1 2] .map (fn [x] (add x 10)))") == "[11 12]"
      check "fixed binding" in outcome(add & "(set add 1)")

    test "arguments are checked":
      check "expects 2 argument(s), got 1" in outcome(add & "(add 1)")
      check "parameter 'b' expected I64, got Str" in outcome(add & "(add 1 \"x\")")
      check "parameter 'b' expected I64" in
        outcome(add & "(add 1 9223372036854775808)")
      check "named arguments" in outcome(add & "(add 1 ^b 2)")
      check "parameter 'xs' expected (Buffer F32), got (Buffer F64)" in
        outcome(dot & "(let b ($buffer F64 [1.0])) (dot b b 1)")

    test "each integer width goes in and comes out whole":
      for (typ, low, high, outside) in [
          ("I8", "-128", "127", "128"), ("U8", "0", "255", "-1"),
          ("I16", "-32768", "32767", "32768"), ("U16", "0", "65535", "65536"),
          ("I32", "-2147483648", "2147483647", "2147483648"),
          ("U32", "0", "4294967295", "4294967296"),
          ("I64", "-9223372036854775808", "9223372036854775807",
           "9223372036854775808"),
          ("U64", "0", "18446744073709551615", "18446744073709551616")]:
        checkpoint typ
        let same = "(asm f [a : " & typ & "] : " & typ &
          " ^arm64 [(ret)] ^x86_64 [(mov rax a) (ret)]) "
        check outcome(same & "[(f " & low & ") (f " & high & ")]") ==
          "[" & low & " " & high & "]"
        check ("expected " & typ) in outcome(same & "(f " & outside & ")")

    test "floats, Bool and Nil":
      check outcome("(asm f [a : F64 n : I32 b : F32] : F64 " &
        "^arm64 [(fcvt d1 b) (fadd d0 a d1) (scvtf d2 n) (fadd d0 d0 d2) (ret)] " &
        "^x86_64 [(cvtss2sd xmm1 b) (addsd a b) (cvtsi2sd xmm2 n) (addsd a xmm2) (ret)]) " &
        "(f 1.5 -10 2.25)") == "-6.25"
      check outcome("(asm f [a : F32] : F32 ^arm64 [(fneg s0 a) (ret)] " &
        "^x86_64 [(xorps xmm1 xmm1) (subss xmm1 a) (movaps xmm0 xmm1) (ret)]) " &
        "(f 2.5)") == "-2.5"
      check outcome("(asm f [a : Bool] : Bool ^arm64 [(eor x0 a 1) (ret)] " &
        "^x86_64 [(mov rax a) (xor rax 1) (ret)]) [(f true) (f false)]") ==
        "[false true]"
      check outcome("(asm f [] : Nil ^arm64 [(ret)] ^x86_64 [(ret)]) (f)") == "nil"

    test "every argument register is reachable":
      check outcome("(asm f [a : I64 b : I64 c : I64 d : I64 e : I64 g : I64 " &
        "r : F64 s : F64 t : F64 u : F64 v : F64 w : F64 x : F64 y : F64] : F64 " &
        "^arm64 [(add x0 a b) (add x0 x0 c) (add x0 x0 d) (add x0 x0 e) (add x0 x0 g) " &
        "(fadd d0 r s) (fadd d0 d0 t) (fadd d0 d0 u) (fadd d0 d0 v) (fadd d0 d0 w) " &
        "(fadd d0 d0 x) (fadd d0 d0 y) (scvtf d1 x0) (fadd d0 d0 d1) (ret)] " &
        "^x86_64 [(mov rax a) (add rax b) (add rax c) (add rax d) (add rax e) (add rax g) " &
        "(addsd r s) (addsd r t) (addsd r u) (addsd r v) (addsd r w) (addsd r x) " &
        "(addsd r y) (cvtsi2sd xmm1 rax) (addsd r xmm1) (ret)]) " &
        "(f 1 2 4 8 16 32 0.5 0.25 100.0 200.0 400.0 800.0 1600.0 3200.0)") ==
        "6363.75"

    test "buffers are lent without a copy":
      check outcome(dot & "(let a ($buffer F32 [1.0 2.0 3.0 4.0 5.0 6.0 7.0 8.0])) " &
        "(let b ($buffer F32 [1.0 1.0 1.0 1.0 2.0 2.0 2.0 2.0])) (dot a b 8)") == "62.0"
      check outcome("(asm fill [b : (Buffer U8) n : I64 v : U8] : Nil " &
        "^arm64 [(label l) (strb w2 (post b 1)) (subs n n 1) (b.ne l) (ret)] " &
        "^x86_64 [(label l) (mov [b] dl) (inc b) (dec n) (jne l) (ret)]) " &
        "(let b ($buffer U8 [0 0 0 0])) (fill b 3 200) b/.to_list") ==
        "[200 200 200 0]"

    test "data may sit beside code":
      check outcome("(asm f [] : I64 " &
        "^arm64 [(adr x1 table) (ldr w0 [x1 4]) (ret) (label table) (word 7 42)] " &
        "^x86_64 [(lea rcx [table]) (movsxd rax (dword [rcx + 4])) (ret) " &
        "(label table) (dword 7 42)]) (f)") == "42"

    test "macros may write the instructions":
      check outcome("(macro times [count] (let steps []) " &
        "(for i in ($range 0 count) (steps .push `(add x9 x9 n))) " &
        "`(asm [n : I64] : I64 ^arm64 [(mov x9 0) %steps... (mov x0 x9) (ret)] " &
        "^x86_64 [(imul rax n %count) (ret)])) (let f (times 7)) (f 6)") == "42"

    test "^else runs on other machines only":
      let other = if asmHostCpu == "arm64": "x86_64" else: "arm64"
      check outcome("(asm f [a : I64] : I64 ^" & other &
        " [(ret)] ^else (fn [a] (* a 2))) (f 4)") == "8"
      check "no code for this machine" in
        outcome("(asm f [a : I64] : I64 ^" & other & " [(ret)])")
      check "undefined symbol: misspelt" in outcome("(asm f [a : I64] : I64 " &
        "^arm64 [(ret)] ^x86_64 [(ret)] ^else misspelt)")
      # Anything but a name is compiled and not run.
      let same = "^arm64 [(ret)] ^x86_64 [(mov rax a) (ret)] "
      check outcome("(asm f [a : I64] : I64 " & same & "^else (panic \"ran\")) (f 7)") == "7"
      check outcome("(var ran 0) (asm f [a : I64] : I64 " & same &
        "^else (do (set ran 1) (fn [a] a))) (f 7) ran") == "0"

    test "@doc is kept":
      check outcome("(asm @doc \"adds\" f [a : I64] : I64 " &
        "^arm64 [(ret)] ^x86_64 [(ret)]) (let s ($runtime/signature f)) s/doc") == "\"adds\""

    test "names inside a function are its own":
      # Slots, not names, hold these.
      let other = if asmHostCpu == "arm64": "x86_64" else: "arm64"
      check outcome("(fn outer [k] (asm fact [n : I64] : I64 ^" & other &
        " [(ret)] ^else [(if (< n 2) 1 else (* n (fact (- n 1))))]) (fact k)) (outer 5)") == "120"
      check outcome("(fn outer [k] (let g (asm [n : I64] : I64 ^" & other &
        " [(ret)] ^else [(if (< n 2) 1 else (* n (g (- n 1))))])) (g k)) (outer 5)") == "120"
      check outcome("(fn outer [k] (asm f [a : I64] : I64 " &
        "^arm64 [(add x0 a 1) (ret)] ^x86_64 [(lea rax [a + 1]) (ret)] " &
        "^else [(f a)]) (f k)) [(outer 5) (outer 6)]") == "[6 7]"

    test "^else takes a body for the same signature":
      let other = if asmHostCpu == "arm64": "x86_64" else: "arm64"
      let clamp = "(asm clamp [a : I64 low : I64] : I64 ^" & other & " [(ret)] " &
        "^else [(let least low) (if (< a least) least else a)]) "
      check outcome(clamp & "[(clamp 1 5) (clamp 9 5)]") == "[5 9]"
      check outcome("(let f " & clamp.replace("asm clamp", "asm") & ") (f 1 5)") == "5"
      check "expected I64, got Str" in outcome(clamp & "(clamp \"x\" 5)")
      check outcome("(asm fact [n : I64] : I64 ^" & other & " [(ret)] " &
        "^else [(if (< n 2) (return 1)) (* n (fact (- n 1)))]) (fact 5)") == "120"
      check outcome("(asm sum [xs : (Buffer F32) n : I64] : F32 ^" & other &
        " [(ret)] ^else [(var s 0.0) (for i in ($range 0 n) " &
        "(set s (+ s (xs .get i)))) s]) (sum ($buffer F32 [1.5 2.0]) 2)") == "3.5"
      # With code for this machine, the body is compiled and not used.
      check outcome("(asm f [a : I64] : I64 ^arm64 [(add x0 a 1) (ret)] " &
        "^x86_64 [(lea rax [a + 1]) (ret)] ^else [(panic \"used\")]) (f 1)") == "2"
      check "needs an expression" in
        outcome("(asm f [a : I64] : I64 ^arm64 [(ret)] ^else [])")

    test "a compiled bundle keeps the code":
      let chunk = compileSource(add & "(add 20 22)")
      let artifact = ExecutableGir(entryIdentity: "asm",
        modules: @[CompiledModule(identity: "asm", chunk: chunk,
          macroExports: initTable[string, MacroDef](),
          compileInterface: newCompileNamespaceInterface())])
      let decoded = decodeExecutableGir(encodeExecutableGir(artifact))
      check run(decoded.modules[0].chunk, newGlobalScope()).print() == "42"

    test "hot loops and freed definitions":
      check outcome(add & "(var s 0) (for i in ($range 0 5000) (set s (add s i))) s") ==
        "12497500"
      check outcome("(var s 0) (repeat 2000 " & add & " (set s (add s 1))) s") == "2000"
