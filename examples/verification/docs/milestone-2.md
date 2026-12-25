# Milestone 2: Checked Core program logic

Milestone 2 adds manual proof terms over exact Gene Core trees. `gene/verification` consumes the sibling `gene/math` package; Math does not depend on verification. The builders produce ordinary Math definitions and theorems. The Math kernel admits them by replay, with no new axioms, trusted rules, runtime changes, or source elaboration.

## Rules and contracts

- `Core.Partial` constrains every successful exit. `Core.Total` constructs a successful exit satisfying the postcondition. With global determinism (`Core.derives_deterministic` in `src/determinism.gene`), `Core.total_implies_partial` and `Core.function_total_implies_partial` derive partial correctness from total correctness. Functions have analogous contracts over typed arguments and the exact registry entry.
- The total Hoare rules cover skip, sequencing, consequence, declaration, assignment, block, and conditional. The total while rules use Nat strong induction: the premises must supply a guard evaluation, an invariant-preserving body step with strict descent, or a false guard and the exit assertion. These are checked obligations, not facts inferred by the host builders.
- `Core.function_total_correct` combines parameter binding, the body triple, and the return assertion. `Core.invoke_with_contract` exposes a callee's checked result to a caller. The partial rule coverage is skip, consequence, and the constant-true case; general partial rules for composition and iteration are still open.

## Exact programs

| Theorem | Inputs and guarantee |
| --- | --- |
| `Core.Scalar.abs_total` | Every `MathInt`; the result is the magnitude and is nonnegative. |
| `Core.Scalar.max_total` | Every pair of `MathInt` values; the result is the operand selected by their checked comparison. |
| `Core.Scalar.caller_total` | Every `MathInt`; obtains the absolute-value postcondition using the callee contract, not by rechecking its body. |
| `Core.Sum.total` | Every `n ≥ 0`; returns an integer `r` with `2*r = n*(n+1)`. |
| `Core.RepeatSum.total` | The exact indexed `repeat` lowering, for every `n ≥ 0`, with the same sum postcondition. |
| `Core.SumTo.total` | The exact range `for` lowering, for `0 ≤ n < 9223372036854775807`, with the same sum postcondition. |

The plain `sum` proof establishes initialization, preservation, the exit equality, and termination with the Nat projection of the binary subtraction `n-i`. The indexed lowerings cache their stop and create a fresh fixed visible index inside the block. They use the Nat projection of `stop-counter` and reuse the checked binary sum-step and decrease laws. At the range loop head the hidden counter is one greater than the number of completed iterations. `Core.SumTo.endpoints_int64` checks that the start `1` and the evaluated exclusive stop `n+1` lie in the nonnegative signed-int64 interval. This discharges the endpoint arithmetic only, not correspondence with the VM's `$range`.

## Negative checks

- Replacing the sum update with `s := s + i + 1` is not totally correct under the same postcondition. At `n = 1`, the one-step inversion lemmas force every successful invocation to return `2`, which violates `2*r = n*(n+1)`. The replay also requires the stale `Core.Sum.total` proof to be rejected with a kernel type mismatch against the mutated tree.
- `Core.ShiftedSum.total` checks a different `while` that starts at `1` and adds before incrementing. `Core.ShiftedSum.original_invariant_fails_at_entry` refutes the old invariant on its initial state: the old equation would require `0 = 2`. The shifted proof instead counts completed iterations.
- For `while true { skip }`, the checked partial triple with invariant `True` and postcondition `True ∧ guard-evaluates-false` holds because there is no successful exit. The corresponding total triple implies `False`. No execution timeout is used as evidence.

## Replay and remaining work

Run `../../bin/gene test` from `examples/verification` (with `gene-lang/math` checked out at `../../../math`, where `../gene-new/bin/gene test` runs the Math suite). In the verification package, `loop_logic_spec`, `scalar_correctness_spec`, and `sum_correctness_spec` replay the Milestone 2 evidence with explicit fuel budgets; kernel defaults are unchanged.

Full-suite replay: **42 verification tests passed** and **209 Math tests passed**.

Global determinism, type/state preservation, and call-free evaluation are now proved in Milestone 1 (`src/determinism.gene`, `src/preservation.gene`). The verified targets here are hand-built Core terms; the runtime source fixtures are separate checks, not proof of source correspondence. General partial Hoare rules for composition/iteration remain open if partial verification is exposed separately. Milestone 3 still needs the source elaborator, annotation obligations, certificate assembly and provenance, and a user-facing verdict API (`NOT_PROVED`, `VERIFIED_*`, and `UNSUPPORTED`). Until then the stale certificate is exercised through Math's kernel rejection, not a source verifier verdict.
