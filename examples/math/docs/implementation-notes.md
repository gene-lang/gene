# Implementation notes

Engineering notes for the Gene Math prototype. The normative specification is
`docs/design.md`; this file records what the host runtime actually does, which
decisions were made where the design leaves room, and the current limits of the
evidence.

## 1. Host runtime verification (M0)

Executor: `gene` on `PATH`.

```text
$ gene --version
Gene 0.1.0 (release; macosx/arm64; Nim 2.4.2; mm=orc; nim-opt=speed;
panics=true; bounds=true; overflow=true)
```

Package store. `gene run` and `gene test` build a package graph and take the
user store's lock under `~/.gene/packages/locks`. In a sandbox that denies writes
there, every invocation fails with `PACKAGE_STORE_BUSY`. The host honours
`GENE_USER_PACKAGES` as the store root, so this workspace runs with:

```sh
GENE_USER_PACKAGES=$PWD/.gene-packages gene test
```

A normal checkout with a writable `$HOME` needs no override.

Gene itself had a number of rough edges while building this package; each was
reproduced and written up with workarounds and suggested fixes in
[gene-language-notes.md](gene-language-notes.md). The highest-impact ones were a
compiler bug for `repeat` in a call argument (fixed in Gene on 2026-11-20; the
Gene repository's `tests/test_vm.nim` has the regression test), a `T?`
diagnostic trap that the notes now state correctly, and the store-permission
diagnostic above.

Host APIs the kernel depends on, each exercised by `tests/smoke_spec.gene`:

| API | Behavior observed |
| --- | --- |
| `(quote ...)` / `` `(...) `` | inert data; no evaluation of the quoted form |
| `$head`, `$props`, `$body` | head symbol, property map, positional children list |
| `$freeze` | deep immutable value; mutation raises `cannot mutate immutable ...` |
| `$parse/read_all` | `Stream` of inert forms; `^^reject_duplicate_props` and `^max_depth` work; `^^locs` adds metadata |
| `$to_str` | canonical node syntax with correct escapes (`\"`, `\\`, `\n`, `\t`, `\r`, `\uXXXX` readback); used for `quote_string` and display |
| quasiquote `%x` | allocates a fresh node per evaluation, including in head position |
| `$parse` + `$str` | string escaping and regex name validation |
| `$regex/match` | returns a `Match` value or `nil` |
| `$cell` | mutable box; used only for generator and builder counters |
| `type` + `set` on a prop | mutable prototype values (`Budget`) work; frozen values reject mutation |
| `catch T` / `$err` | typed error recovery; `$err/message` is a method, read with `($err .message)` |
| `match` on `Str` | literal dispatch works; symbol heads are compared as strings |

Notable host facts recorded because they shaped the code:

- `+` is numeric. String composition uses `$to_str` (variadic). `//` is remainder,
  `/` truncates toward zero.
- `for` returns `nil`; collection results use `$map` or a mutable accumulator.
- A `let` binds exactly one value; multiple names need separate `let`s.
- `(a .get 0)` reads a list index; `a/0` also works for a bound receiver.
- Path access after a call needs a binding first: `((g) .x)` or `(let v (g)) v/x`.
- Typed patterns classify host values:
  `(match v when (_ : Int) true else false)` matches instances only, so a type
  object is not an `Int`, `List`, or `Str`. `src/data.gene` uses them for its
  total predicates. Comparing
  `($head v)` with a type name also matched the type object itself, which
  admitted `List` as a declaration list and let host `size`/argument errors
  escape `check_library` and `parse_term`; that is fixed (decision 15). A bare
  type name in a `match` arm, `when Int ...`, is a *binding* (catch-all); the
  type test is `when (_ : Int) ...`.
- Error values read undeclared properties as `nil`; typed errors expose declared
  props directly, which is why diagnostics are typed (`KernelRejection`).

## 2. Milestones

| Milestone | Status | Evidence |
| --- | --- | --- |
| M0 package + runtime verification | done | `package.gene`, `tests/smoke_spec.gene` |
| M1 IR, validation, binding, format | done | `term_spec`, `binding_spec` |
| M2 minimal kernel + reference checker | done | `kernel_spec`, `reduction_spec`, `differential_spec` |
| M3 declarations, delta, `Let`, replay | done | `declaration_spec`, `roundtrip_spec`, `examples/library.gene`, `examples/persist_library.gene` |
| M4 builders, proof helpers, session | done | `build_spec`, `examples/verified_candidate.gene` |

The package has no dependencies outside the Gene standard library.

## 3. Module map against §6

The design's proposed layout is implemented; extra modules exist because the
split keeps the trusted core small:

| Design name | Implementation |
| --- | --- |
| `src/term.gene` | `src/term.gene` (plus `src/data.gene` for total value predicates) |
| `src/binding.gene` | `src/binding.gene` |
| `src/environment.gene` | `src/environment.gene` |
| `src/reduce.gene` | `src/reduce.gene` |
| `src/kernel.gene` | `src/kernel.gene` |
| `src/declaration.gene` | `src/declaration.gene` |
| `src/format.gene` | `src/format.gene` |
| (limits/errors) | `src/errors.gene` |
| (result shaping) | `src/results.gene` |
| public surface | `src/api.gene` |
| (M4 builders) | `src/build.gene`, `src/proof.gene`, `src/session.gene` |
| tests | `tests/*_spec.gene` |
| reference checker | `tests/support/reference_checker.gene` |
| generators | `tests/support/generators.gene` |

`tests/` also contains `build_spec.gene` for the M4 layer. The package manifest
points `^library` at `src/api.gene`.

## 4. Decisions and deviations

Each item is a place the design leaves room, or a deliberate deviation. None
changes the calculus.

1. **Constant names are a narrow grammar.** `Const` accepts a string matching
   `^[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z_][A-Za-z0-9_]*)+$`: at least two
   dot-separated ASCII segments. §4.1 asks for "fully qualified" names; the
   grammar makes serialization safe and forbids smuggling syntax or control
   characters. A single-segment name such as `"identity"` is rejected
   (`E_CONST_NAME`). Loosen this only with a compatibility note for persisted
   libraries.
2. **`parse_term`/`parse_library` accept text or inert forms.** Text goes through
   `$parse/read_all` with duplicate-property rejection and a nesting bound.
   Passing parsed forms skips only the lexical step; both paths validate.
3. **`Checked` carries the derived environment.** §6 keeps the environment
   internal, while review addendum point 2 suggests a reusable handle. The
   environment is returned as a convenience for tooling (`session.gene` uses the
   internal path) but is never accepted where a declaration list belongs. It is
   frozen, and replay from declarations remains the only constructor.
4. **`^reducible` on a theorem is rejected, not ignored.** A theorem is opaque by
   §4.4; silently accepting a flag that cannot take effect would be a trap.
5. **Public `infer` and `check` scope-check their term inputs** in addition to
   §5.7's admission-time scope check. Inference would catch the same errors for
   well-shaped terms, but checking every subterm up front keeps erased subterms
   honest and costs one budgeted walk.
6. **Typing diagnostics render canonical core terms.** Kernel terms are
   hint-free, so a typing diagnostic prints de Bruijn form (`(Var 1)`) rather
   than inventing names; schema diagnostics additionally carry a path into the
   raw input and the offending raw value. §4.1 permits using hint paths; the
   prototype does not thread a core-to-raw path map through typing.
7. **`check` is split into an entry point and an inner checker.** `check_closed`
   verifies the caller-supplied expected type exactly once and the inner
   `check_type` assumes the invariant, so a Pi telescope is not re-verified at
   every binder (review addendum point 1). This is the §5.6 precondition.
8. **`def_eq` compares structurally first.** A fuel-charged structural
   comparison runs before normalization, as recommended in the addendum. It
   changes no result, only which proofs finish within a limit.
9. **Two input bounds plus one budget.** `max_nodes`/`max_depth` bound the input
   tree in validation, and fuel bounds work everywhere. Exceeding any of them is
   `Inconclusive`, per §5.1 and §7.2.14.
10. **`Let` is typed through its contractum** as specified, with no sharing. A
    chain of lets that duplicates its predecessor grows the contractum; the
    budget turns that into `Inconclusive`.
11. **Sessions are data, not opaque handles.** `(Session ^declarations ... ^environment ... ^limits ...)`
    retains the source declarations. Session judgments replay them rather than
    trusting the caller-supplied environment. The environment is for inspection;
    it does not authorize an inductive computation rule. This trades repeated
    replay cost for a simple trust boundary.
12. **One `apply` name.** The term constructor is `build.apply` (variadic); the
    proof helper is `proof.apply_rule`, since a single module cannot bind both.
    `intro`, `exact`, and `hypothesis` match the design's names.
13. **Builder escape hatch.** `elaborate` accepts an already-canonical IR term and
    sends it through `validate_term`. This is the path for an AI-generated
    candidate that already speaks the canonical format; it receives kernel schema
    diagnostics, not builder ones.
14. **Module layout differences.** `src/data.gene` and `src/errors.gene` exist so
    formatting and validation can share total predicates and diagnostics without
    a cycle; `src/results.gene` holds error-to-result shaping so `api.gene` and
    `session.gene` share it.
15. **Host values are classified with typed patterns, not `$head` projections.**
    `($head Int)` is the `Int` type, so `(== ($head v) Int)` accepted the type
    object as an `Int`; the same held for `List`, `Str`, and the other
    predicates. A type object submitted as a library reached `$size` and a host
    error escaped `check_library`; `Str` as serialized text escaped `parse_term`
    the same way; `Int` as a builder level ordered a type against `0`.
    `src/data.gene` now uses `(match v when (_ : T) true else false)`, which
    matches instances only. Regression tests: `term_spec` "accepts type objects
    as data, not as serialized text", `declaration_spec` "rejects type objects
    before the serialized form path", and `build_spec` "rejects type objects
    where a level or name belongs".

## 5. Budget accounting

- `error/charge` spends work units; `charge_node` also counts input nodes.
- Validation charges one unit per visited input node (so fuel can be exhausted
  during validation, §7.2.14) and enforces `max_depth` separately.
- Shifting and substitution charge per visited node. `subst` defers shifting
  the replacement until a matching variable is reached, and `subst_top` folds
  the substitution and downward shift into a single pass (matching §5.4 by
  construction). Substitution remains observable work charged to the budget.
- `whnf`, `normalize`, and structural comparison charge per step or node pair.
  `def_eq` compares structurally first, then uses weak-head reduction and
  component-wise spine comparison so identical subterms on both sides do not
  unfold unnecessarily; all work shares the same counter.
- Each declaration creates one budget in `check_declaration`; the public entry
  points create one budget per query after replay.

Defaults are in `error/default_limits`: fuel 400000, nodes 20000, depth 200.
They are calibrated so every spec and example finishes on the first budget.
`tests/reduction_spec.gene` calibrates the structural-first test explicitly
(seventeen units for the duplicating-redex sample tree).

## 6. Error codes

| Code | Stage | Meaning |
| --- | --- | --- |
| `E_READ` | input | reader failure, duplicate property, or wrong form count |
| `E_LIBRARY` | input | declarations are not a list |
| `E_LIMIT` | input | a non-positive limit |
| `E_NOT_TERM` | schema | value is not a term node |
| `E_TAG` | schema | unknown term tag (including `Decl`) |
| `E_ARITY` | schema | wrong number of children |
| `E_SORT_LEVEL` | schema | level is not a nonnegative integer |
| `E_VAR_INDEX` | schema | index is not a nonnegative integer |
| `E_CONST_NAME` | schema | name is not fully qualified |
| `E_PROPERTY` | schema | unknown property, misplaced `^hint`, or non-string hint |
| `E_DECLARATION` | declaration | wrapper shape, children, or missing fields |
| `E_DECLARATION_PROPERTY` | declaration | unknown declaration property |
| `E_DECLARATION_KIND` | declaration | kind is not definition/theorem |
| `E_DECLARATION_FIELD` | declaration | nil, missing, or non-boolean field |
| `E_DECLARATION_NAME` | declaration | unqualified declaration name |
| `E_DUPLICATE_DECLARATION` | declaration | name already admitted |
| `E_UNBOUND` | scope | local index outside the binder depth |
| `E_UNKNOWN_CONST` | scope | constant not admitted earlier |
| `E_BINDING` | binding | shift below zero or a non-core term |
| `E_NOT_SORT` | typing | expected a sort |
| `E_NOT_PI` | typing | expected a function type |
| `E_ANNOTATION` | typing | lambda annotation differs from the expected domain |
| `E_TYPE_MISMATCH` | typing | inferred type differs from the expected type |
| `E_THEOREM_SORT` | declaration | theorem type is not `Prop` |
| `E_TERM` | internal | non-core term reached reduction or typing |
| `E_BUILDER` | builder | untrusted builder data failed to elaborate |
| `E_SESSION` | session | a session function received a non-session |

`KernelInconclusive` carries `^limit` (`fuel`, `max_nodes`, `max_depth`) and
`^used`.

## 7. Acceptance map

### §7.1 mandatory positives

| Item | Spec |
| --- | --- |
| 1 sort inference | `kernel_spec` "never has a sort inhabit itself" |
| 2 impredicative Pi | `kernel_spec` "makes proposition quantification impredicative" |
| 3 identity | `kernel_spec`, `declaration_spec`, `examples/identity.gene` |
| 4 K | `kernel_spec` "the K combinator" |
| 5 beta | `reduction_spec` "performs the beta contraction from §7.1.5" |
| 6 hint-only difference | `term_spec` "maps hint-only differences", `roundtrip_spec` |
| 7 transparent delta | `reduction_spec` "unfolds a transparent definition", `declaration_spec` |
| 8 opaque theorem by reference | `declaration_spec` "uses the opaque identity theorem by reference" |
| 9 serialize→parse→recheck | `roundtrip_spec` "rechecks §7.1.9" |
| 10 shadowing/shift/subst | `binding_spec` |
| 11 `Let` typing | `declaration_spec` "admits a Let whose body uses the local definition" |
| 12 structural-first conversion | `reduction_spec` "compares identical terms even when normalization would exhaust fuel" |
| 13 nested lambdas, one expected-type check | `kernel_spec` "checks a chain of nested lambdas against one verified expected type" |

### §7.2 mandatory negatives

| Item | Spec |
| --- | --- |
| 1 unbound `Var 0` | `kernel_spec` "rejects an unbound variable in the empty context" |
| 2 negative indices/levels | `term_spec` schema rejection |
| 3 tags, arity, properties, `^hint` misuse, type objects | `term_spec` schema rejection, "accepts type objects as data, not as serialized text" |
| 4 `Sort 0 : Sort 0` | `kernel_spec` "rejects Sort 0 against Sort 0" |
| 5 proof returns `P` | `kernel_spec` "rejects a proof that returns the proposition" |
| 6 non-function application | `kernel_spec` "rejects an application of a non-function" |
| 7 wrong argument type | `kernel_spec` "rejects an argument of the wrong type" |
| 8 forged theorem | `kernel_spec` "rejects a forged theorem"; `declaration_spec` |
| 9 unknown/duplicate names, `checked: true`, environment input, type objects | `declaration_spec` "unknown references", "trust boundaries", "input validation", "rejects type objects before the serialized form path" |
| 10 forward/self/mutual, erased subterms | `kernel_spec`, `declaration_spec` |
| 11 host callables embedded | `declaration_spec` "rejects host values and callables" |
| 12 ill-typed lambda annotation | `kernel_spec` "rejects an ill-typed lambda annotation" |
| 13 `Sort 1 := Sort 0` definition vs theorem | `kernel_spec` "accepts Sort 1 := Sort 0 as a definition" |
| 14 `Inconclusive` on validation/substitution/conversion/replay | `term_spec`, `binding_spec`, `reduction_spec`, `declaration_spec`, `build_spec` |
| 15 ill-formed expected type in public `check` | `kernel_spec` "rejects an ill-formed expected type" |

### §7.3 property-based / metamorphic

| Property | Spec |
| --- | --- |
| closed substitution stays closed | `binding_spec` "keeps a closed term closed under substitution" |
| hint renaming is invisible | `term_spec`, `roundtrip_spec` |
| shift/subst small binder examples | `binding_spec` |
| beta-equivalent terms have equal inferred types | `kernel_spec` "gives beta-equivalent terms definitionally equal inferred types" |
| canonical serialization stable | `roundtrip_spec` |
| random malformed ASTs do not crash | `differential_spec` "never crashes validation on random data" |
| reference checker agreement | `differential_spec` fixed fixtures, single edits, generated chains |

## 8. Reference checker

`tests/support/reference_checker.gene` is an independent implementation kept
outside `src/`:

- Named terms (`RVar "x"`, `RLam ^b "x" A B`, ...) with named contexts; no
  shifting anywhere.
- Capture-avoiding substitution with explicit renaming when a binder clashes
  with a replacement's free names.
- Its own whnf/normalize/def-eq and alpha-aware structural equality.
- A deterministic work bound (`r_steps`) so a bug in this untrusted checker
  cannot hang the suite; outcomes that exhaust it are skipped by the differential
  comparison, as §7.3 allows.

The differential spec requires agreement on acceptance/rejection for fixed
fixtures, for every single index/level bump of the identity and K proofs, and
for binder-domain swaps. For accepted edits it also compares inferred types
through the kernel's `def_eq` after converting the reference type back to de
Bruijn form.

## 9. Known limitations

- **Not a soundness proof.** The trusted base is the kernel plus the Gene parser,
  reader, value representation, and runtime. Tests are evidence only.
- **Strict error mode is unsupported.** The package omits `^errors` rows and runs
  in Gene's default `dynamic` mode; `--errors-mode strict` rejects the callables
  at compile time. Adding rows would be mechanical but broad.
- **Typing diagnostics lack binder hints.** Validation errors carry a path into
  the raw input; typing errors print canonical terms, because hints are stripped
  from the core and no core-to-raw path map is maintained.
- **Performance is prototype-grade.** The environment is an ordered immutable
  `PropMap` (`#{}`) with O(1) interned-key lookup and persistent `.assoc`
  extension; `def_eq` uses structural-first + WHNF spine conversion and
  `subst_top` runs in one pass without redundant internal `$freeze` copies.
  `validate_term` and public `infer` still deep-freeze returned trees,
  normalization has no sharing or thunking, and `Let` is exponential in the
  worst case by design.
- **Restricted inductives only.** No mutual or nested families, general recursion,
  elimination from `Prop` into data, axioms, cumulativity, universe polymorphism,
  proof irrelevance, metas, or tactics. The MVP reference checker still checks
  only the previous calculus; the indexed pilot has a separate local model.
- **`max_nodes` applies per validated term**, not per declaration list; a huge
  library is bounded by per-declaration limits and fuel.
- **The builder work bound uses `max_nodes` per elaboration**, so a very large
  builder term needs raised limits rather than an internal fixed constant.

## 10. Next steps

In the design's order: a reviewed sort/impredicativity argument; then axiomatic
or inductive equality with its conversion rules and a deliberate axiom policy;
inductive families with positivity and guarded elimination before iota; universe
variables and constraints; normalization by evaluation and hash-consing; and a
scoped Lean exporter/importer for differential testing only.

## Milestone 0a implementation and acceptance map

The [reviewed inductive rules](restricted-inductives.md) extend the MVP without
adding axioms or kernel primitives for arithmetic. `src/inductive.gene` checks
declarations and generates eliminators; `src/application.gene` and `src/reduce.gene`
implement the shared spine operations and ι-reduction. Neither the parser nor
the Gene VM changes.

| Deliverable | Acceptance fixtures |
| --- | --- |
| Admission, positivity, generated types, replay, and session provenance | `inductive_spec`: Nat and indexed equality, round-trip serialization, wrong indices, negative recursive fields, generated-name collision, low fuel, and submitted session data |
| ι-reduction | `inductive_spec`: recursive fields, stuck major premise, convertible indices; `foundation_spec`: dependent proof use and application of function-valued results |
| Logic, Nat, and measure induction | `foundation_spec`: replay of `foundation_library`, proof using strong induction, invalid step rejection, binary-measure conversion |
| Binary MathInt | `binary_int_spec`: signed arithmetic, ordering, wrong-result rejection, and selected independent vectors crossing 48-, 64-, and 128-bit boundaries |
| Symbolic summation arithmetic | `nat_arithmetic_spec`: replay of `summation_foundation`, the binary invariant update, the actual `n - i` variant decrease, the `for` index offset, and wrong-premise rejection |
| Finite-state laws | `foundation_spec` and `finite_map_laws_spec`: same/other-key updates, removal, restriction, domain and freshness, and congruence up to pointwise lookup equivalence |
| Indexed judgment fit | `inductive_pilot_spec`: checked decreasing-count loop and call, mutated and missing premises, test-only index model, and proof-cost measurement |
| Independent recursor comparison | `inductive_differential_spec`: structural comparison of generated signatures, normal forms for distinct recursive indices under binders, partial and trailing applications, and mutated proof rejection against a bounded named oracle |

The summation library checks the relevant nonnegative fragment, not a complete
signed integer ring library. Its proof fixtures use explicit fuel of 3,000,000
per judgment; the kernel default is unchanged. The finite-map laws are about
lookup behavior, not structural equality or a uniqueness invariant for raw
lists. The named recursor oracle is a bounded cross-check, not a normalization
or consistency theorem. Program-level proofs and source correspondence belong
to subsequent verification milestones.
