# Milestone 0b Findings and Baseline Decisions

Environment audited:

```text
Gene 0.1.0 (release; macosx/arm64; Nim 2.4.2; mm=orc; nim-opt=speed;
panics=true; bounds=true; overflow=true)
```

Branch: `verification/milestone-0b` (separate from `examples/math`, which is its own gitignored repository and remains untouched pending Milestone 0a design review).

---

## 1. Real-Gene semantics findings (§2.1, §4.2, §7.1)

Fixtures live in:

- [tests/semantics_spec.gene](../tests/semantics_spec.gene)
- [tests/annotations_spec.gene](../tests/annotations_spec.gene)
- [tests/int_arithmetic_spec.gene](../tests/int_arithmetic_spec.gene)
- [tests/fixtures/int_vectors.gene](../tests/fixtures/int_vectors.gene) (one-time Python 3 oracle vectors per §13.3)

### Major divergences from Core assumptions that the elaborator must enforce

1. **`do` and `if` branches do not create lexical blocks in Gene.**
   - `(fn [] (do (let x 99)) x)` evaluates to `99`.
   - `(fn [] (if true (let x 7) else (let x 8)) x)` evaluates to `7`, and `(if true (let x 7) else 0) x` also evaluates to `7`.
   - `(let x 1) (do (let x 2))` and `(let x 1) (if true (let x 2) else (let x 3))` are compile-time `duplicate binding: x` errors.
   - `(if false (let x 7) else (let y 8)) x` is a compile-time `undefined symbol: x` error.
   - **Implication:** Core's `Block` wrapper for `do` and `if` branches is sound only if the elaborator keeps branch-local bindings out of outer scopes (its own lexical scoping already enforces that) and rejects duplicate names that collide with an enclosing binding (which Gene itself rejects here anyway).

2. **`while` and `repeat` bodies do not create lexical blocks in Gene—and they overwrite outer bindings.**
   - `(fn [] (var i : Int 0) (while (< i 2) (let x (+ i 10)) (set i (+ i 1))) x)` evaluates to `11`.
   - `(fn [] (let x 100) (var i : Int 0) (while (< i 2) (let x (+ i 1)) (set i (+ i 1))) x)` evaluates to **`2`**, silently overwriting the outer `let x 100`.
   - `(fn [] (let x 100) (var i : Int 0) (while (< i 2) (var x : Int (+ i 1)) (set i (+ i 1))) x)` also evaluates to **`2`**, and the same holds for `repeat` body bindings (`(fn [] (let x 100) (repeat i in 2 (let x (+ i 1))) x)` evaluates to **`2`**).
   - `(while (< i 3) (var y : Int 0) (set y (+ y 1)) ...)` resets `y` to `0` on each iteration and leaves `y = 1` visible after the loop.
   - By contrast, `for` body bindings and `match` arm bindings **are** block-scoped (referencing them after the form is `undefined symbol`), and the loop variable `i` in both `for` and `repeat` is block-scoped and preserves any outer `i`.
   - **Implication for Milestone 1 / Milestone 3 (soundness requirement):** elaborating `while` or `repeat` bodies as Core `Block`s with fresh `BindingId`s would disagree with actual Gene if a body declares a name already bound outside the loop. Until Gene changes `while`/`repeat` scoping, the elaborator **must reject** any `let` or `var` inside a `while` or `repeat` body that shadows an enclosing binding. (For `for` and `repeat`, the loop index `i` itself is already safe.)

3. **`($range a b)` is bounded to signed 64-bit `int64`, not arbitrary-precision `Int`.**
   - `biRange` (`src/gene/vm.nim:5867-5871`) calls `requireInt64` on `start`, `stop`, and `step`, and `Range` stores `int64` (`src/gene/types.nim:5664-5670`).
   - Passing a `BigInt` bound raises `range start/stop expects an Int in int64 range`.
   - `int64` edges (`min64 = -9223372036854775808`, `max64 = 9223372036854775807`) work safely without overflow, including `($range max64 max64)` and `($range max64 min64)` (0 iterations).
   - `repeat` does **not** use `Range`; it compiles to counter arithmetic with `<`/`>`/`+`/`-` (`src/gene/compiler.nim:8711-8784`) and accepts `BigInt` counts cleanly (verified with `(- min64 1)` running 0 iterations).
   - **Implication for §13.2:** `for i in ($range a b)` is **not** fault-free over unbounded `MathInt`! Either:
     - restrict `for` over `$range` with range obligations `-2^63 ≤ a, b ≤ 2^63 - 1` (plus fault behavior if violated), or
     - keep `for` over `$range` inside an `int64`-bounded sub-fragment (or add a separate loop form / big-int range support in Gene).

4. **Differences the elaborator already rejects (pinned for completeness):**
   - `set` on a function parameter is allowed in Gene (`(fn [p : Int] (set p (+ p 1)) p)` returns `2`), whereas Core forbids it.
   - `set` on a loop variable `i` is allowed in Gene: in `for` it does **not** alter the `Range` iterator (though `i` changes for the remainder of that iteration), whereas in `repeat` it **mutates the actual loop counter** (`sr` became `0` instead of `6`). Core forbids assigning `i` in both.
   - `&&` and `||` return an operand rather than coercing to `Bool` (`(&& 1 2)` is `2`, `(|| 1 2)` is `1`). Core requires `Bool` operands.
   - Comparisons chain (`(< 1 2 3)` is `true`, `(!= 5 5 6)` is `true`). Core rejects n-ary comparisons.
   - `if` without `else` returns `nil` when false. Core requires `else`.
   - `match` on `Bool` with only `when true` and `when false` still requires `else` / `_` (`match is not exhaustive`). Duplicate `match` literal arms pick the first matching arm, matching the nested-`If` rewrite order.

5. **Annotation and reader findings (§7.1):**
   - `@key value` attaches to enclosing `fn`, `while`, `for`, and `repeat` regardless of argument position, and metadata is ignored by `==`.
   - Annotations are never evaluated at runtime (`@invariant (undefined_name)`, `@ensures (== result (undefined_post))`).
   - `@invariant []` parses as `{^invariant []}` and `@invariant [(<= 0 i) (<= i n)]` parses as a list of unevaluated nodes.
   - Repeated `@` keys keep the last value in the default reader; `$parse/read_all` rejects repeats with `^^reject_duplicate_props`.
   - `$parse/read_all` with `^^locs` writes `source`, `line`, and `col` into `value.meta` and cannot be combined with `^^reject_duplicate_props` or `^max_depth` (`src/gene/stdlib.nim:7140-7145`, `src/gene/vm.nim:5664-5667`). Under design v0.5's "read the four reserved keys, ignore everything else" policy, no reader change is needed.
   - `@@key` and `@!key` (`src/gene/reader.nim:1839-1842`) parse to the exact same `true` / `false` metadata values as `@key true` / `@key false`, so a spec elaborator inspecting `($meta form)` cannot tell them apart from explicit boolean literals.

---

## 2. Arbitrary-precision `Int` audit (§13.2)

**Verdict:** For the default (non-web) profile, **all Phase 1 arithmetic and comparison operators (`+`, `-`, `*`, unary `-`, `==`, `!=`, `<`, `<=`, `>`, `>=`) are arbitrary-precision with no silent overflow** across every VM and compiler path audited. The **only** bounded integer path in Phase 1 is **`$range`**, noted above.

### Representation (`src/gene/types.nim`)

| Tier | Range | Storage |
| --- | --- | --- |
| Small Int (`INT_TAG`) | `[-2^47, 2^47 - 1]` (`SMALL_INT_MIN`..`SMALL_INT_MAX`, lines 188-189) | Immediate 48-bit signed payload |
| Boxed 64-bit (`INT64_TAG`) | `[-2^63, 2^63 - 1]` outside small Int range | `GeneInt64` |
| BigInt (`OBJECT_TAG` / `okBigInt`) | Arbitrary precision outside `int64` | `BigIntValue` (`sign: int8`, base-`10^9` `uint32` digits, `BIG_BASE = 1_000_000_000'u64`, line 192) |

Canonicalization: `newInt` (line 8489) always stores small values with `INT_TAG`, and `bigToValue` (line 8512) always narrows values fitting `int64` back through `newInt`. Equal small Ints therefore always have equal bits.

### Paths audited

| Component | Location | Status |
| --- | --- | --- |
| `BigIntValue` ops (`bigFromInt64`, `bigToInt64`, `addAbs`, `subAbs`, `negBig`, `addBig`, `subBig`, `mulAbsSmall`, `mulBig`, `cmpBig`, `parseBigDecimal`, `parseBigHex`) | `src/gene/types.nim:1971-2232` | Safe. `bigFromInt64(low(int64))` avoids `-low(int64)`; `BIG_BASE = 10^9` keeps `mulBig` accumulator `<= 10^18 + 10^9 - 1 < high(uint64)`. |
| `intAdd`, `intSub`, `intNeg`, `intMul`, `intCompare` | `src/gene/types.nim:8628-8700` | Safe. `checkedAdd64` / `checkedSub64` / `__builtin_smulll_overflow` (`checkedMul64`) and `av != low(int64)` guard `int64` fast paths before falling back to `BigIntValue`. |
| `smallIntAddKnown`, `smallIntSubKnown` | `src/gene/types.nim:8584-8606` | Safe. Two 48-bit operands fit `int64`; result is checked against `[SMALL_INT_MIN, SMALL_INT_MAX]`. |
| Builtin ops (`biAdd`, `biSub`, `biMul`, `comparison`, `biEq`, `biNe`) | `src/gene/vm.nim:2906-3010`, `3420-3429` | Safe. Delegate to `intAdd`/`intSub`/`intNeg`/`intMul`/`intCompare` and `equality.equal` (`src/gene/equality.nim:102` -> `intCompare(a, b) == 0`). |
| `tryFastNativeKind2` | `src/gene/vm.nim:3465-3550` | Safe. Checks `smallIntAdd`/`smallIntSub` or `isSmallInt`, falls back to `intAdd`/`intSub`/`intMul`/`intCompare` (or declines `Eq`/`Ne` to `biEq`/`biNe`). |
| `trySmallIntClosure` & `deriveSmallIntLeaf` | `src/gene/vm.nim:19757-19807`, `src/gene/gir.nim:4195-4228` | Safe. `deriveSmallIntLeaf` restricts constants to `isSmallInt`; runtime checks `checkedMul64` and `fitsSmallInt`, returning `NIL` to fall back on miss. |
| `fastLoop` (`intResult`, `ncoIntAdd`/`Sub`/`Mul`, `opReturnIntAdd2`, `opCompareConstJumpIfFalse`, `opCompareLocalsJumpIfFalse`) | `src/gene/vm.nim:20409-20445`, `20595-20625`, `20673-20685`, `21189-21235`, `21293-21325` | Safe. Guards with `isSmallInt` and `fitsSmallInt`; falls back to `runLoop` / `intMul` on overflow or wider Int. |
| `runLoop` (`opIntAdd2`..`opIntGe2`, `*Const`, `opIntFast2`/`Const`, `opNativeFast2`/`Const`, `opCompareConstJumpIfFalse`, `opReturnIntAdd2`) | `src/gene/vm.nim:25489-26025`, `26738-26755` | Safe. Same `isSmallInt` / `smallIntAddKnown` / `smallIntSubKnown` guards and `intAdd`/`intSub`/`intMul`/`intCompare` fallbacks. |
| `opRecur1LocalIntSubImm` / `*Const` & `opReturnLocalIfIntLtImm` / `*Const` | `src/gene/compiler.nim:1701-1814`, `src/gene/vm.nim:24660-24728` | Safe. `smallIntConstValue` ensures immediate is 48-bit small Int; `a.smallIntVal - int64(inst[].depth)` fits `int64` and `newInt` boxes if outside 48-bit. |
| `applyNativeCompiled` (`ncoIntAdd`, `ncoIntSub`, `ncoIntMul`) | `src/gene/vm.nim:28740-28745` | Safe. Calls `intAdd`/`intSub`/`intMul`. |
| **`biRange` / `Range` / `opForInlineNext`** | `src/gene/vm.nim:5844-5875`, `5127-5152`, `21280-21287`; `src/gene/types.nim:5664-5670` | **BOUNDED (`int64`).** `requireInt64` rejects bounds outside `[-2^63, 2^63 - 1]`. Within `int64`, `rangeDone`/`rangeCanAdvance` prevent wrap-around. |

Note: `web_backend.nim` and experimental `--target c` (`typed_native`) are out of scope per §2.3. Division (`/`, `//`) is deferred to §14 and was not audited here; `opNativeFast2` / `tryFastNativeKind2` handle `nfkDiv`/`nfkRem` only for two small Ints with non-zero divisor (safe since `SMALL_INT_MIN` is `-2^47`, not `low(int64)`).

---

## 3. Initial operator list and concrete encodings (ready for Milestone 1)

Initial Phase 1 operator set (matches §2.2, all total on well-typed arguments):

- Unary: `Neg` (`Int → Int`), `Not` (`Bool → Bool`)
- Binary arithmetic: `Add`, `Sub`, `Mul` (`Int × Int → Int`)
- Binary comparison: `Lt`, `Le`, `Gt`, `Ge` (`Int × Int → Bool`)
- Binary equality: `Eq`, `Ne` (`Int × Int → Bool` or `Bool × Bool → Bool`)
- Binary short-circuit logic: `And`, `Or` (`Bool × Bool → Bool`)

Recommended concrete encodings for Milestone 1 (to confirm in the Milestone 0a proposal):

- `MathInt`: binary inductive representation (modeled on Coq/Rocq `Z`: `Zero | Pos(Positive) | Neg(Positive)` where `Positive = One | Bit0(Positive) | Bit1(Positive)`) so concrete values from `tests/fixtures/int_vectors.gene` can reduce without unary Peano blowup.
- `BindingId` / `FunctionId`: `Nat` or positive identifier assigned by the elaborator (keeping source names separate for diagnostics).
- `State`: inductive association list `List<(BindingId, Value)>`, with `lookup`, `update`, and `restrict` lemmas stated up to lookup equivalence (no functional extensionality needed).
- Semantics encoding: rank-indexed `Invoke` (exploiting the acyclic call graph) so `Eval` and `Exec` are parameterized by an already-defined `Invoke`, avoiding mutual induction in the kernel.

---

## 4. Status of §18 open decisions

| Decision | Milestone 0b status |
| --- | --- |
| Annotation key conventions | Pinned: default reader keeps last value; `^^locs` adds `@source`/`@line`/`@col`; `@@key`/`@!key` collapse to `true`/`false`. Still open in §18: `@decreases` / `@modifies`, and whether to reject bare booleans on `@requires`/`@ensures`. |
| Unknown annotation keys | Resolved in design v0.5 (read 4 reserved keys, ignore all others). Note: §18 should move this row from Open to Decided. |
| Arbitrary-precision confirmation | **Done.** `+`, `-`, `*`, unary `-`, comparisons, and equality promote cleanly with no overflow. **New gap found:** `$range` bounds are `int64` only; update §2.1 / §13.2 before Milestone 1. |
| Scoping divergence in `while`/`repeat` | **New gap found.** `while` and `repeat` bodies leak and overwrite outer bindings in Gene; update §4.2 / §13.1 so the elaborator rejects shadowing inside `while`/`repeat` bodies (or update Gene). |
| Extensionality and axiom policy | Recommended: no extensionality (inductive state + lookup equivalence + `Block` rule over `domain(S)`). Confirm in Milestone 0a. |
| Semantics encoding | Recommended: rank-indexed `Invoke`. Confirm in Milestone 0a / 1. |
| Spec language richness | Still open for Milestone 3 (Phase 1 currently uses §2.2 vocabulary plus `result`). |
| Home of the foundation library | Still open (`examples/math` vs `genex/`). |
| AI specification provenance | Still open for Milestone 3. |
| Document ownership | Still open (owner to name maintainers). |
