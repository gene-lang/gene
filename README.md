# Gene Math

A small, formally specified mathematical core written in Gene. The package
lives at `examples/math` in the Gene repository; run the commands below from
this directory (use `gene` from `PATH`, or `../../bin/gene` from a checkout). Definitions,
propositions, and proofs are ordinary Gene data; a deterministic kernel checks
that a proof inhabits its proposition-as-type. Nothing outside the kernel can
certify a theorem.

The prototype implements `docs/design.md`: a minimal explicitly typed dependent
calculus with an impredicative `Prop` sort, de Bruijn indices, one flat
declaration environment, and no tactics in the trusted base.

```text
(Decl
  ^kind "theorem"
  ^name "Math.identity"
  ^type (Pi (Sort 0) (Pi (Var 0) (Var 1)))
  ^value (Lam (Sort 0) (Lam (Var 0) (Var 0))))
```

Replaying that declaration returns `(Checked ...)`. A proof that returns the
proposition instead of its inhabitant returns `(Rejected ...)` with a code, a
stage, and the expected and actual types.

## Quick start

```sh
gene test                        # 155 specs: IR, binding, kernel, library, differential
gene run examples/identity.gene
gene run examples/library.gene
gene run examples/persist_library.gene          # write
gene run examples/persist_library.gene check    # fresh-process replay
gene run examples/verified_candidate.gene
```

In a sandbox that denies writes under `~/.gene/packages`, point the package
store at the workspace first:

```sh
GENE_USER_PACKAGES=$PWD/.gene-packages gene test
```

## The calculus

- `Sort u` is the universe at level `u`. `Prop = Sort 0`, `Type 0 = Sort 1`.
  `Sort u : Sort (u + 1)`; no sort inhabits itself.
- `Pi A B` is a dependent function type with one binder in `B`.
  `A → B` is `Pi A B` when `B` does not use the binder; `∀ x : A, P x` is the
  same node. `Prop` is impredicative: `Pi` lands in `Sort 0` when its codomain
  does.
- `Lam A body` checks against a `Pi` whose domain is definitionally equal to
  `A`; `App f a` substitutes into the codomain.
- `Var i` is a de Bruijn index, `0` the nearest enclosing binder.
- `Const "Math.name"` is a fully qualified reference to a declaration admitted
  **earlier** in the library. Forward, self, and mutual references are unknown
  constants.
- `Let A value body` is a checked local definition; typing goes through its
  zeta contractum.

Conversion is beta (`App (Lam A b) a → subst_top(a, b)`), delta (only
`^reducible true` definitions), and zeta (`Let`). There is no eta, no proof
irrelevance, no iota reduction, and no recursion.

## Term and declaration IR

| Tag | Shape | Meaning |
| --- | --- | --- |
| `Sort` | `(Sort u)` | universe level `u >= 0` |
| `Var` | `(Var i)` | de Bruijn index `i >= 0` |
| `Const` | `(Const "Math.name")` | fully qualified constant |
| `App` | `(App f a)` | one argument; nest for more |
| `Lam` | `(Lam dom body)` | one binder in `body` |
| `Pi` | `(Pi dom body)` | one binder in `body` |
| `Let` | `(Let dom value body)` | one binder in `body` |

Raw `Lam`, `Pi`, and `Let` nodes may carry one optional string property,
`^hint`. Validation strips hints and metadata and returns a frozen, hint-free
core tree; every later operation consumes only that tree. Reader metadata
(`@line`, `@source`) is ignored.

A declaration is a `Decl` node with no children:

```gene
(Decl ^kind "definition"        ; or "theorem"
      ^name "Math.p"
      ^type (Sort 0)
      ^value (Pi (Sort 0) (Var 0))
      ^reducible true)          ; definitions only; defaults to false
```

A `theorem` must have a type of sort `Prop` and is opaque to conversion. A
`definition` may have any sort and is transparent when `^reducible true`.
`Decl` is never an expression constructor.

## Public API

```gene
(import [check_library infer check parse_term parse_library format
         pretty make_limits default_limits] ^from "./src/api")
```

| Entry point | Result |
| --- | --- |
| `parse_term(data, limits)` | `Parsed ^term` |
| `parse_library(data, limits)` | `Parsed ^declarations` |
| `infer(declarations, term, limits)` | `Inferred ^type ^type_display` |
| `check(declarations, term, expected, limits)` | `Valid ^expected` |
| `check_library(declarations, limits)` | `Checked ^environment ^count ^names` |
| any of the above on failure | `Rejected ^stage ^code ^path ^expected ^actual ^message` |
| any of the above when a limit is hit | `Inconclusive ^limit ^used ^message` |

`data` for the parse entry points may be text (read with the inert host reader,
duplicate properties rejected, nesting bounded) or an inert form / list of
forms. A library is an ordered `List` of `Decl` nodes and is replayed from the
empty environment in that order. `Checked` returns the derived environment as a
tooling convenience; no entry point accepts an environment in place of a
declaration list.

Inspect results with `is_parsed`, `is_inferred`, `is_valid`, `is_checked`,
`is_rejected`, `is_inconclusive`, and `describe_result`.

Canonical serialization is hint-free and property-order independent:

```gene
(format term)                  ; text that re-reads as the same term
(format_declaration decl)      ; fixed property order, ^reducible only when true
(format_library declarations)  ; one declaration per line
```

### Limits and determinism

Every judgment is metered by work units, never by a clock. `make_limits` takes:

| Field | Default | Meaning |
| --- | --- | --- |
| `^fuel` | 400000 | shared budget for one declaration or one query |
| `^max_nodes` | 20000 | input node bound for validation |
| `^max_depth` | 200 | input nesting bound |

Each declaration gets one budget shared by validation, scope checking, typing,
and conversion. Each public query gets one fresh budget. Running out yields
`Inconclusive`, not a verdict. The same input, environment, and limits always
produce the same result.

## Readable builders (untrusted)

`src/build.gene` removes de Bruijn counting from ordinary use. Builder terms use
names; `elaborate` resolves them to the canonical IR:

```gene
(import [prop implies forall lambda apply named const_ref elaborate]
        ^from "./src/build")
(import [prove_in intro exact hypothesis apply_rule] ^from "./src/proof")

(let statement
  (forall "P" (prop) (implies (named "P") (named "P"))))
(let proof
  (lambda "P" (prop) (lambda "h" (named "P") (exact (hypothesis "h")))))
(prove_in [] statement proof)     ; -> (Valid ^expected ...)
```

`src/proof.gene` and the builder layer are untrusted. A builder mistake is a
`Rejected` result at stage `"builder"`; a bad proof is a `Rejected` result from
the kernel. `src/session.gene` replays a library once for repeated queries; the
handle is a convenience, not a security boundary.

## Project layout

```text
package.gene
src/
  data.gene errors.gene format.gene term.gene binding.gene
  environment.gene reduce.gene kernel.gene declaration.gene
  results.gene api.gene build.gene proof.gene session.gene
examples/        identity, combinators, library, verified_candidate
tests/           one spec per layer, plus differential and support/
docs/            design.md, implementation-notes.md, tutorial.md,
                 gene-language-notes.md
```

Trusted and untrusted modules are listed in `AGENTS.md`. The acceptance map from
the design's §7 to concrete specs is in `docs/implementation-notes.md`.

## Verification status

`gene test` runs 155 examples covering the design's mandatory positive and
negative tests, deterministic-limit cases, canonical round trips, and
differential agreement with an independent named-variable checker
(`tests/support/reference_checker.gene`) on fixed fixtures, single-edit variants,
and a small type-directed generator.

Passing tests are evidence, not a soundness proof: the trusted base includes the
Gene runtime itself. The calculus has not had an external design review.

Gene host gaps found while building this package — with minimal reproductions,
workarounds, and suggested fixes — are recorded in
[gene-language-notes.md](docs/gene-language-notes.md).

## Deliberately absent

No inductives, equality, arithmetic, axioms, universe polymorphism,
cumulativity, proof irrelevance, tactics, metavariables, implicit arguments, or
Lean import. See §1 and §8 ("Later") of the design and the notes in
`docs/implementation-notes.md`.
