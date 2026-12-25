# Milestone 3: Automated Verification

Milestone 3 connects real Phase 1 Gene source files and `@`-metadata specifications to the Gene Math proof kernel through an automated certificate-based verification pipeline. Every `VERIFIED_TOTAL` and `VERIFIED_PARTIAL` verdict corresponds to a closed theorem checked by the Gene Math kernel against the exact elaborated Core AST and exact elaborated `@requires`/`@ensures` specification, with zero axioms and no kernel changes.

## Components

- `src/errors.gene` — typed library errors (`UnsupportedConstructError`, `IllFormedCoreError`, `SpecError`, `ProofRejectedError`, `KernelInconclusiveError`) declared in `^errors`, plus the single-place `error_to_verdict` mapping to §11.2 verdicts (`VERIFIED_TOTAL`, `VERIFIED_PARTIAL`, `NOT_PROVED`, `UNSUPPORTED`, `INCONCLUSIVE`).
- `src/elaboration.gene` — Phase 1 source-to-Core elaborator (`elaborate_source`, `elaborate_forms`), `@`-annotation extractor/validator (`@requires`, `@ensures`, `@invariant`, `@variant`), canonical `spec_hash` (invariant across code moves and unrelated metadata), vacuous-specification warnings (`W_MISSING_ENSURES`, `W_TAUTOLOGICAL_ENSURES`, `W_ENSURES_NO_RESULT`, `W_UNSATISFIABLE_REQUIRES`), and AI specification diff/approval workflow (`diff_spec_proposals`, `approve_spec_proposal`).
- `src/interpreter.gene` — fuel-bounded reference evaluator (`run_core_function`) for elaborated Gene Core ASTs, returning `Normal` or `OutOfFuel` (explicitly marked as a fuel bound, not a semantic proof of divergence).
- `src/verify_lemmas.gene` — checked reusable Math lemmas (`Core.Verify.*`) for `MathInt.compare` reflexivity/antisymmetry, comparison-to-ordering transport, value/argument-list injectivity, `$range` endpoint bounds, and non-termination inversion.
- `src/vcgen.gene` — exact Core-to-Math and spec-to-Math translation, structured obligation generation (`generate_obligations`), CPS symbolic execution with ordering/boolean case-splitting and modular callee contract invocation (`Core.invoke_with_contract`), loop proof assembly (`while`, lowered `for`/`$range` with checked signed-`int64` bounds theorem, lowered `repeat`, and `while true` partial proofs), and candidate certificate checking (`build_candidate_check_bundle`).
- `src/verifier.gene` — end-to-end verification API (`verify_source`, `verify_file`, `verify_with_candidate`, `verify_with_spec_proposal`, `open_verifier_session`, `is_artifact_valid_for`, `format_verification_report`) producing full verification artifacts and handling cache invalidation.
- `examples/{abs,max,caller,sum,sum_to,repeat_sum}.gene` — runnable Phase 1 Gene example files with `@` specifications.

## Checked results and negative checks

| Check | Coverage |
| --- | --- |
| Golden Core ASTs & reject list (`tests/elaboration_spec.gene`) | Exact golden Core AST match for all 6 examples (`tests/fixtures/golden_core_asts.gene`); all 33 §2.1 reject-list cases raise `UnsupportedConstructError`; malformed reserved `@` values (including `@@invariant`, `@!invariant`, `@@variant`, `@!variant`) raise `SpecError`; unrelated `@` keys are ignored and leave `spec_hash` unchanged. |
| Differential tests (`tests/interpreter_differential_spec.gene`) | Gene VM and `src/interpreter.gene` agree with every external-oracle vector in `tests/fixtures/int_vectors.gene`, all 6 example files, and tricky scoping/short-circuit/`match`/reversed-range/negative-repeat cases; `(while true ...)` returns `OutOfFuel` with a non-divergence disclaimer. |
| End-to-end verification (`tests/verifier_spec.gene`) | All 6 real-Gene example files verify as `VERIFIED_TOTAL` (including standalone from-scratch `check_library` replay, modular `caller` using `abs`'s checked contract, and `sum_to`'s checked `$range` `int64` bounds theorem). General `match` / value-position `if` programs verify in both `total` and `partial` modes. |
| Stale certificates & mutations (`tests/verifier_spec.gene`) | Submitting `sum`'s checked certificate against mutated `sum` (`s := s + i + 1`) fails kernel type checking (`ProofRejectedError`) and routes to `NOT_PROVED`; automated verification on the mutation and on `sum_to` without its `int64` bound also route to `NOT_PROVED`. |
| Non-termination & resource limits (`tests/verifier_spec.gene`) | `(while true @invariant [] (do))` routes to `NOT_PROVED` in `total` mode and `VERIFIED_PARTIAL` in `partial` mode. Tight kernel fuel (`make_limits ^fuel 50`) maps strictly to `INCONCLUSIVE`, never `VERIFIED_*` or `NOT_PROVED`. |
| Provenance, warnings, and invalidation (`tests/verifier_spec.gene`) | Vacuous specs emit warnings without forging soundness; unapproved AI spec changes are blocked with structured diffs; explicitly approved changes record `agent_proposed_approved` provenance in the artifact. `is_artifact_valid_for` preserves validity across code moves/unrelated metadata and invalidates on AST, spec, or transitive callee changes. |

## Trust boundaries and disclosures

Every verification artifact and report explicitly records:
- **Zero axioms (`axioms: []`)** and the full **trusted computing base** (Gene Math kernel, Gene VM/Nim runtime, Gene reader/parser, Phase 1 source and specification elaborators, and artifact theorem-identification logic).
- **Abstract vs. VM scope**: a `VERIFIED_TOTAL` / `VERIFIED_PARTIAL` theorem proves correctness under Gene Core big-step semantics over `Foundation.MathInt`, not end-to-end compiler or VM/JIT execution conformance.
- **Resource bounds**: termination in Core semantics does not guarantee sufficient physical memory, stack space, or execution time.
- **`$range` `int64` status**: `$range` loops require a checked signed-`int64` bounds theorem (`range_int64_status: "checked"`); if unproved, source-level verification is refused (`NOT_PROVED`).

## Remaining work (Milestone 4)

- Quantifiers and user-defined recursive/logical helpers in specifications (`factorial`, `power`, `fibonacci`, `gcd`).
- Division (`/`), remainder (`//`), and the `Outcome` / `VERIFIED_SAFETY` fault model (§14).
- Separate committed spec baseline file and CI review gate (§11.1, §18).
- Post-M0b JIT integer overflow audit and formal source-to-core / bytecode compilation correspondence (§13.2, §13.3).
