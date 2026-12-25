# Included only inside the helper emitter: the runtime half of `$bit`.
#
# `Int` is `bigint` here, so the VM's signed 64-bit two's complement has to be
# stated: operands are range-checked as `requireBitInt` does, and an operation
# that can leave the range goes back through `BigInt.asIntN(64, ...)`. JS
# `>>` on a bigint keeps the sign, so `shr` shifts the unsigned reading.
block:
  let ts = typescript
  proc emitBit(name, params, tsParams, result, body: string) =
    ## One `$gene_bit_<name>` function.
    emitter.line("function $gene_bit_" & name & "(" &
      (if ts: tsParams else: params) & ")" &
      (if ts: ": " & result else: "") & " { " & body & " }")

  emitBit("int", "value, where", "value: bigint, where: string", "bigint",
    "if (typeof value !== \"bigint\" || value < -9223372036854775808n || " &
    "value > 9223372036854775807n) return $gene_raise_type_error(where, " &
    "\"a 64-bit Int\", value); return value;")
  if moduleUsesBuiltin(module, webBitIndexed):
    emitBit("index", "value, where, what",
      "value: bigint, where: string, what: string", "bigint",
      "const n = $gene_bit_int(value, where); if (n < 0n || n > 63n) " &
      "throw new $gene_runtime_fault({ _msg: `${where} ${what} must be in " &
      "0..63, got ${n}` }, [], true); return n;")

  template unary(name, result, body: string) =
    if moduleUsesBuiltin(module, ["bit/" & name]):
      emitBit(name, "value", "value: bigint", result,
        "const v = $gene_bit_int(value, \"bit/" & name & "\"); " & body)
  # `test?` is not a JS name, so the emitted name is given apart from it.
  template indexed(name, emitted, what, result, body: string) =
    if moduleUsesBuiltin(module, ["bit/" & name]):
      emitBit(emitted, "value, count", "value: bigint, count: bigint", result,
        "const v = $gene_bit_int(value, \"bit/" & name & "\"), n = " &
        "$gene_bit_index(count, \"bit/" & name & "\", \"" & what & "\"); " &
        "return " & body & ";")
  template folded(name, identity, op: string) =
    if moduleUsesBuiltin(module, ["bit/" & name]):
      emitBit(name, "...values", "...values: bigint[]", "bigint",
        "let acc = " & identity & "; for (const value of values) acc " & op &
        "= $gene_bit_int(value, \"bit/" & name & "\"); return acc;")

  folded("and", "-1n", "&")
  folded("or", "0n", "|")
  folded("xor", "0n", "^")
  unary("not", "bigint", "return ~v;")
  indexed("shl", "shl", "shift count", "bigint", "BigInt.asIntN(64, v << n)")
  indexed("shr", "shr", "shift count", "bigint",
    "BigInt.asIntN(64, BigInt.asUintN(64, v) >> n)")
  indexed("sar", "sar", "shift count", "bigint", "v >> n")
  indexed("rotl", "rotl", "rotate count", "bigint",
    "BigInt.asIntN(64, (v << n) | (BigInt.asUintN(64, v) >> (64n - n)))")
  indexed("rotr", "rotr", "rotate count", "bigint",
    "BigInt.asIntN(64, (BigInt.asUintN(64, v) >> n) | (v << (64n - n)))")
  unary("popcount", "bigint",
    "let u = BigInt.asUintN(64, v), count = 0n; " &
    "while (u !== 0n) { u &= u - 1n; count++; } return count;")
  # Number bit operations are 32 bits wide, so count one half at a time.
  unary("leading_zeros", "bigint",
    "const u = BigInt.asUintN(64, v), high = Number(u >> 32n); " &
    "return BigInt(high !== 0 ? Math.clz32(high) : " &
    "32 + Math.clz32(Number(u & 0xffffffffn)));")
  unary("trailing_zeros", "bigint",
    "if (v === 0n) return 64n; const low = Number(BigInt.asIntN(32, v)); " &
    "const half = low !== 0 ? low : Number(BigInt.asIntN(32, v >> 32n)); " &
    "return BigInt((low !== 0 ? 31 : 63) - Math.clz32(half & -half));")
  indexed("test?", "test", "bit index", "boolean", "((v >> n) & 1n) === 1n")
  indexed("set", "set", "bit index", "bigint",
    "BigInt.asIntN(64, v | (1n << n))")
  indexed("clear", "clear", "bit index", "bigint",
    "BigInt.asIntN(64, v & ~(1n << n))")
