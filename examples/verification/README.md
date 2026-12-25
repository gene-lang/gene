# Gene Formal Verification

This package contains Gene Core declarations, checked derivation fixtures, and the runtime and reader baseline for the formal verification design (`tmp/verification.md`, a local draft).

[Milestone 0a: Gene Math foundation](docs/milestone-0a.md) records the checked arithmetic and finite-state libraries and independent recursor checks in the [`gene/math` package](https://github.com/gene-lang/math).

[Milestone 1: Gene Core](docs/milestone-1.md) records the implemented judgments, checked proofs, global determinism, preservation, and call-free evaluation theorems.

[Milestone 2: Checked Core program logic](docs/milestone-2.md) describes the manual total-correctness proofs, mutation checks, and boundary to Milestone 3 source verification.

[Milestone 3: Automated verification](docs/milestone-3.md) documents the Phase 1 source and `@`-spec elaborator, fuel-bounded reference interpreter, VC generator and proof assembler, end-to-end verifier pipeline, artifact provenance, and trust boundaries.

See [docs/milestone-0b.md](docs/milestone-0b.md) for the complete audit report, including:

- the default-profile `Int` arithmetic and comparison audit,
- `$range` stays unchanged; verification of range-based loops must prove that both bounds fit signed `int64`,
- the current Gene scoping rules: `do` shares its enclosing scope, while conditional arms and loop iterations own their local bindings,
- proposed concrete encodings, the initial operator list, and §18 open-decision status.

## Running the fixtures

Run from the verification package so Gene can resolve its local `gene/math` dependency (`^path "../../../math"`, a sibling checkout of [`https://github.com/gene-lang/math`](https://github.com/gene-lang/math) next to the Gene repository):

```sh
cd examples/verification
../../bin/gene test
```

## Layout

- `src/library.gene` — ordered Core declaration bundle for Gene Math replay (including `determinism.gene` and `preservation.gene`).
- `src/correctness.gene`, `src/hoare.gene`, and `src/loop_logic.gene` — checked program-logic definitions and rule builders.
- `src/errors.gene`, `src/elaboration.gene`, `src/interpreter.gene`, `src/verify_lemmas.gene`, `src/vcgen.gene`, and `src/verifier.gene` — Milestone 3 automated verification pipeline (typed errors, Phase 1 source/spec elaborator, reference interpreter, checked helper lemmas, VC/certificate assembler, and artifact-producing verifier).
- `examples/{abs,max,caller,sum,sum_to,repeat_sum}.gene` — runnable Phase 1 example source files with `@` specifications.
- `tests/elaboration_spec.gene`, `tests/interpreter_differential_spec.gene`, `tests/verifier_spec.gene`, and `tests/fixtures/golden_core_asts.gene` — Milestone 3 golden AST, reject-list, annotation, differential, and end-to-end kernel-checked verification suites.
- `tests/*_correctness_spec.gene` and `tests/loop_logic_spec.gene` — exact Core contracts, counterexamples, and nontermination checks.
- `tests/core_*_spec.gene` — kernel-checked Core data, typing, execution, and metatheory fixtures.
- `docs/milestone-0b.md` — Milestone 0b findings, `Int` audit, encodings, and open decisions.
- `tests/semantics_spec.gene` — pinned behavior for every Phase 1 construct (§2.1) and edge cases.
- `tests/annotations_spec.gene` — pinned behavior for `@` metadata (§7.1) and reader options.
- `tests/int_arithmetic_spec.gene` — arbitrary-precision `Int` checks across 48-bit, 64-bit, and >128-bit boundaries, unary `-`, comparisons, loops, recursion, and `$range` bounds.
