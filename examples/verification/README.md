# Gene Formal Verification

This package currently contains **Milestone 0b** of the Gene formal verification design (`tmp/verification.md`, v0.5 draft — not yet tracked in git; `tmp/` is ignored): pinning actual Gene runtime and reader semantics before extending the Math kernel (Milestone 0a) or formalizing Gene Core (Milestone 1).

[Milestone 0a: Gene Math foundation](docs/milestone-0a.md) records the checked arithmetic and finite-state libraries, independent recursor checks, and handoff to Milestones 1 and 2 in the separate Math checkout.

See [docs/milestone-0b.md](docs/milestone-0b.md) for the complete audit report, including:

- the default-profile `Int` arithmetic and comparison audit,
- `$range` stays unchanged; verification of range-based loops must prove that both bounds fit signed `int64`,
- the current Gene scoping rules: `do` shares its enclosing scope, while conditional arms and loop iterations own their local bindings,
- proposed concrete encodings, the initial operator list, and §18 open-decision status.

## Running the fixtures

From the repository root:

```sh
bin/gene test examples/verification/tests
```

Or from `examples/verification/`:

```sh
../../bin/gene test
```

## Layout

- `docs/milestone-0b.md` — Milestone 0b findings, `Int` audit, encodings, and open decisions.
- `tests/semantics_spec.gene` — pinned behavior for every Phase 1 construct (§2.1) and edge cases.
- `tests/annotations_spec.gene` — pinned behavior for `@` metadata (§7.1) and reader options.
- `tests/int_arithmetic_spec.gene` — arbitrary-precision `Int` checks across 48-bit, 64-bit, and >128-bit boundaries, unary `-`, comparisons, loops, recursion, and `$range` bounds.
