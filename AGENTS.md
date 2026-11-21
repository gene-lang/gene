# Gene Math — project instructions

This package implements `docs/design.md`. Read that document first: it is the
normative specification. Where the implementation makes a decision the design
leaves open, or deviates from it, the decision is recorded in
`docs/implementation-notes.md`. Keep that list current when behavior changes.

## Commands

This package is at `examples/math` in the Gene repository. Run from this
directory, with `gene` on `PATH` or `../../bin/gene` from a checkout:

```sh
gene test                          # discovers tests/**/*_spec.gene
gene test tests/term_spec.gene     # one spec
gene test --name "substitution"    # filter examples
gene run examples/identity.gene    # runnable example
gene doc src/api.gene              # module and declaration inventory
```

If the environment denies writes to `~/.gene/packages` (common in a sandbox),
point the package store at a writable directory first:

```sh
GENE_USER_PACKAGES=$PWD/.gene-packages gene test
```

The package targets Gene's default `dynamic` error mode. `--errors-mode strict`
is not supported yet; see the implementation notes.

Host-language gaps found while building this package are recorded, with minimal
reproductions, in `docs/gene-language-notes.md`. Add to that file when a new Gene
rough edge forces a workaround here; do not work around a gap silently.

## Trust boundaries

Trusted kernel (the trusted computing base in this package):

| Module | Responsibility |
| --- | --- |
| `src/data.gene` | total value predicates |
| `src/errors.gene` | limits, budget, structured diagnostics |
| `src/format.gene` | canonical encoding, inert reading, display |
| `src/term.gene` | constructors, schema validation, structural equality |
| `src/binding.gene` | shift, substitution, scope checking |
| `src/environment.gene` | ordered immutable environment |
| `src/reduce.gene` | whnf, normalization, definitional equality |
| `src/kernel.gene` | infer and check |
| `src/declaration.gene` | declaration admission, library replay |

Untrusted convenience (must never decide a judgment):

| Module | Responsibility |
| --- | --- |
| `src/results.gene` | error-to-result shaping |
| `src/api.gene` | public surface |
| `src/build.gene` | name-based builders and elaboration |
| `src/proof.gene` | proof helpers |
| `src/session.gene` | verifier-owned session |

`tests/support/` is test-only and is never imported by `src/`.

## Invariants that must not regress

1. `validate_term` returns a frozen, hint-free core tree; binding, conversion,
   and typing consume only that tree.
2. One deterministic budget per declaration, shared by validation, scope
   checking, typing, and conversion. Each public query gets one fresh budget.
   Limits are work units, never clocks.
3. `def_eq` compares structurally first and normalizes only on mismatch, and it
   returns `NotEqual` only after both sides normalize inside the budget.
4. `check` on a lambda verifies the annotation's own sort *before* the
   conversion test, because reduction can erase an ill-typed subterm.
5. A declaration may reference only names admitted earlier. Order alone
   guarantees acyclicity; forward, self, and mutual references are unknown
   constants.
6. Kernel failures are `KernelRejection` (definitive) or `KernelInconclusive`
   (limit reached). Public entry points convert them to data results; callers
   never catch to inspect a verdict.
7. Proof and type data is inert. Nothing in the kernel evaluates a quoted node,
   and host callables embedded in terms are schema errors.
8. No axiom, checked native primitive, recursion rule, or new conversion rule
   may be added without a design review (§9.6 of the design).

## Working on the kernel

- Map each change to a rule in the design and add the matching positive **and**
  negative test in `tests/` before changing behavior.
- Keep `docs/implementation-notes.md`'s acceptance map current when tests are
  added or moved.
- Bindings, substitution, and conversion are the high-risk code. Trace a
  changed rule by hand against §5.3–§5.6 and record the trace in the test.
- Prefer explicit, small functions over clever sharing. Sharing and memoization
  are optional; fuel accounting must stay deterministic.

## Style

- Gene style: `($present? x)`, parenthesized `if`/`then`/`elif`/`else` clauses,
  `match` for literal dispatch, `$to_str` for string composition (`+` is
  numeric), and path spelling only for zero-argument sends.
- Build every node with quasiquote, never with a quoted literal that could be
  shared and frozen in place.
- Comments explain the rule being implemented and cite the design section.
