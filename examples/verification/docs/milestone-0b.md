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

### Current control-flow scoping

The branch includes `1fda5684`, which changed control-flow scoping after the original audit. The fixtures now check the merged behavior:

1. **`do` groups forms without introducing a scope.** `(fn [] (do (let x 99)) x)` returns `99`. Redeclaring an existing name inside `do` is a duplicate binding, just as at the enclosing level. Elaborate statement-position `do` as `Seq`, not `Block`.
2. **`if` and `match` arms and `while`, `for`, and `repeat` iterations own their bindings.** Locals can shadow an outer name without overwriting it, and are not visible afterward. Each iteration starts with fresh local bindings. A `set` targeting an outer mutable variable still persists. This matches the Core `Block` wrappers; there is no need for an extra loop-body shadowing restriction.
3. **Loop bounds and indices.** The `for` and `repeat` fixtures check that bounds are evaluated once. Sibling loops can reuse an index name, and a loop index does not overwrite an outer binding of the same name.

### Integer range limit and other differences

3. **`($range a b)` is bounded to signed 64-bit `int64`, not arbitrary-precision `Int`.**
   - `biRange` (`src/gene/vm.nim:5867-5871`) calls `requireInt64` on `start`, `stop`, and `step`, and `Range` stores `int64` (`src/gene/types.nim:5664-5670`).
   - Passing a `BigInt` bound raises `range start/stop expects an Int in int64 range`.
   - `int64` edges (`min64 = -9223372036854775808`, `max64 = 9223372036854775807`) work safely without overflow, including `($range max64 max64)` and `($range max64 min64)` (0 iterations).
   - `repeat` does **not** use `Range`; `compileRepeatLoop` uses Gene integer comparison and arithmetic. The fixtures check a negative `BigInt` count running zero iterations.
   - **Decision: leave `$range` unchanged.** Before claiming source-level correctness, prove that both evaluated bounds fit signed `int64` at every reachable range construction. The unbounded Core rewrite alone does not cover out-of-range inputs. For `sum_to`, `n = 2^63 - 1` would fault at construction because its stop is `n + 1`; the specification therefore excludes that input.

4. **Differences excluded by the proposed Core subset:**
   - `set` on a function parameter is allowed in Gene (`(fn [p : Int] (set p (+ p 1)) p)` returns `2`), whereas Core forbids it.
   - `set` on a visible `for` or `repeat` index changes the binding for the rest of that iteration, not the internal counter or trip count. Core still forbids assignments to either index.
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
   - `@@key` and `@!key` parse to the same metadata values as `@key true` and `@key false`. Check the parsed value against the annotation's expected type: booleans are valid preconditions and postconditions but are not invariant lists or integer variants.

---

## 2. Arbitrary-precision `Int` audit (§13.2)

**Verdict:** The audited default-profile VM and compiler paths and boundary fixtures support arbitrary-precision behavior for the Phase 1 `Int` arithmetic and comparison operators. This is an implementation audit, not a proof of overflow freedom. `$range` has the bounded path noted above.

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
| Annotation key conventions | The reader uses last-value-wins and adds location metadata with `^^locs`. Validate parsed values, not the spelling of `@@key` / `@!key`. `@decreases` / `@modifies` remain open. |
| Unknown annotation keys | Resolved in design v0.5: read the four specification keys on the applicable forms and ignore all other metadata. Verifier extraction and spec-hash tests belong to Milestone 3. |
| Arbitrary-precision confirmation | The audited default-profile arithmetic paths and fixtures support promotion. `$range` stays `int64`-bounded; source-level verification must prove both evaluated bounds fit. |
| Control-flow scoping | The merged compiler scopes arms and loop iterations. Keep their Core `Block` wrappers; elaborate `do` as `Seq` in the surrounding scope. |
| Extensionality and axiom policy | Recommended: no extensionality (inductive state + lookup equivalence + `Block` rule over `domain(S)`). Confirm in Milestone 0a. |
| Semantics encoding | Recommended: rank-indexed `Invoke`. Confirm in Milestone 0a / 1. |
| Spec language richness | Still open for Milestone 3 (Phase 1 currently uses §2.2 vocabulary plus `result`). |
| Home of the foundation library | Still open (`examples/math` vs `genex/`). |
| AI specification provenance | Still open for Milestone 3. |
| Document ownership | Still open (owner to name maintainers). |
