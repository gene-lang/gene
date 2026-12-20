# Gene Math: A Native Foundation for Formal Mathematics

**Status:** Design proposal / implementation brief  
**Target:** A prototype implemented in Gene, not a port of the Lean syntax or tactic engine  
**Primary audience:** An engineering agent implementing the Gene Math prototype in `examples/math` (Gene repository)\
**Date:** 2026-11-20  
**Implementation:** M0–M4 are implemented and tested in `examples/math` of the
Gene repository (`gene test`: 155 specs). The decisions the design leaves open,
and the few deviations, are recorded in
[implementation-notes.md](implementation-notes.md).

## 1. Vision

Build a small, formally specified mathematical core in Gene so that mathematical definitions, propositions, and proofs can be **represented, manipulated, persisted, and independently checked** as structured Gene values.

The guiding principle is **represent mathematical meaning, not incidental surface syntax**.

Gene's homoiconic `(type ^properties children...)` data model is a good host for a mathematical intermediate representation (IR). Borrow the foundational ideas from dependent type theory and proof assistants such as Lean, but do **not** start by reproducing Lean's parser, notation, tactic language, standard library, or entire kernel.

A proof is a term inhabiting a proposition-as-type. Verification is a deterministic judgment:

```text
Γ ⊢ term : type
```

Here `Γ` is the typing context. A small trusted kernel checks this judgment. Search, AI generation, rewriting, macros, and tactics may construct candidate terms, but **none can declare a candidate valid without passing the kernel**.

### Success criteria

1. A theorem and its proof are ordinary, inspectable Gene data.
2. The same proof can be serialized, parsed, and checked again.
3. A small Gene kernel checks dependency-free proofs of implication and universal quantification.
4. Invalid proofs fail without relying on the Gene evaluator to execute the proof.
5. The core has enough formal definition and tests for a second engineer to audit it.
6. Future AI agents can work with a stable structural format and receive precise error messages.

### Non-goals for the first version

- Parsing all of Lean 4 or importing Mathlib.
- Matching Lean's complete definitional equality or its trusted kernel semantics.
- Natural-language theorem proving.
- Interactive tactics, metavariables, type-class inference, implicit arguments, coercions, notation, or automatic elaboration.
- General recursion, computational effects, or arbitrary Gene functions inside mathematical proofs.
- A complete mathematical foundation (inductive types, equality, arithmetic, and recursion come later).

**Important boundary:** Gene the host programming language and Gene Math the formal object language are different layers. A quoted `(Lam ...)` expression is *data* interpreted by the proof kernel; it must not be evaluated as arbitrary Gene executable code.

## 2. Architectural separation

```text
Human / AI / Gene macros / future tactic engine
                  |
                  v
         Gene Math IR (terms)
                  |
        optional elaboration
                  |
                  v
       +--------------------+
       | Trusted Math Kernel|
       | - validate terms   |
       | - infer/check types|
       | - conversion       |
       | - safe reduction   |
       +--------------------+
                  |
                  v
       Checked declarations / library
```

- **IR:** Immutable, explicit, canonical term trees independent of proof-search strategy. Input data may carry binder hints that validation strips from the core tree.
- **Kernel:** Only accepted place where a term becomes certified as well-typed.
- **Environment:** An internal, immutable lookup table derived by replaying an ordered list of declarations from an empty environment. Verification and persistence entry points accept the declarations themselves.
- **Frontends:** Optional readable notation, rewriting engines, tactics, AI, or Lean adapters. They submit candidate IR to the kernel and are outside the trusted computing base.
- **Host runtime:** Gene's parser, value representation, runtime, and the kernel implementation remain part of the actual trusted computing base. Do not overclaim mathematical soundness from testing alone.

A Lean connection is useful as a future interoperability or differential-testing tool, **not** as a prerequisite for the Gene-native kernel.

## 3. The mathematical foundation

### 3.1 Minimal calculus

The initial target is a small explicitly typed dependent lambda calculus with an impredicative proposition sort, inspired by the calculus of constructions:

- `Prop` is `Sort 0`.
- `Type 0` is `Sort 1`, `Type 1` is `Sort 2`, etc.
- `Sort u : Sort (u + 1)`; **never** `Sort u : Sort u`.
- A dependent function type is `Pi A B`, with `B` interpreted in a context extended by one variable of type `A`.
- A lambda abstraction is `Lam A body`, also binding one variable in `body`.
- Function application is `App f a`.
- `Var i` refers to the binder `i` levels *outward* (`0` = nearest enclosing binder): de Bruijn **indices**, not names.
- `Const name` references a separately checked global declaration.
- `Let` can be included as a conservative extension using substitution (§5.6).

A proposition is simply a term whose type is `Prop`. A proof is a term whose type is that proposition. For example, a proof of `P → P` is a function that returns its argument.

The first version deliberately **does not** implement proof irrelevance, universe polymorphism, cumulativity/subtyping between universes, quotient types, or inductive elimination. These choices keep the kernel compact. They also mean this is **not** a drop-in implementation of Lean's logic.

### 3.2 Pi unifies several notions

In the core, only `Pi` is primitive:

```text
A → B           = Pi (x : A), B           [B does not reference x]
P → Q           = the same term form when P and Q are propositions
∀ (x : A), P x = Pi (x : A), P x
```

Similarly, a proof of `P → Q` is a lambda that takes a proof of `P` and returns a proof of `Q`. No special implication or universal-quantifier proof instructions are necessary.

### 3.3 Sort rules (MVP)

The kernel must validate sorts exactly. Levels are **nonnegative integers only** in v0.

```text
infer(Γ, Sort u) = Sort (u + 1)

infer(Γ, Pi A B):
    u = ensure_sort(infer(Γ, A))
    v = ensure_sort(infer(extend(Γ, A), B))
    return Sort (0 if v == 0 else max(u, v))
```

The special `v == 0` case makes `Prop` impredicative. The `ensure_sort` helper is defined in §5.5. Soundness of the chosen calculus remains a design review requirement.

## 4. Canonical Gene Math IR

### 4.1 Basic term shapes

The examples below use quoted Gene data to represent the proposed IR schema.

| Tag | Canonical shape | Meaning |
| --- | --- | --- |
| `Sort` | `(Sort u)` | Sort at nonnegative universe level `u` |
| `Var` | `(Var i)` | Bound variable with index `i >= 0` |
| `Const` | `(Const "Math.name")` | Fully qualified global constant |
| `App` | `(App fn arg)` | Single-argument application; nest for multiple arguments |
| `Lam` | `(Lam domain body)` | Explicitly typed lambda; one bound variable in `body` |
| `Pi` | `(Pi domain body)` | Dependent function type; one bound variable in `body` |
| `Let` | `(Let domain value body)` | Local checked definition; one bound variable in `body` |

Use fixed positional children for semantic operands. Raw `Lam`, `Pi`, and `Let` nodes may have one optional string property, `^hint`.

```gene
(var expr `(Pi ^hint "P" (Sort 0) (Pi ^hint "h" (Var 0) (Var 1))))
```

`validate_term` checks the tag, arity, operand types, and allowed properties of each input node. It rejects unknown tags, negative indices or levels, properties outside the allowlist, and unexpected runtime values. It returns an immutable, hint-free core tree. Binding operations, conversion, and hashing consume only that core tree. De Bruijn indices make structural comparison of validated core terms sufficient for alpha-equivalence. Diagnostics for input nodes can use the same child paths in the original tree to look up display hints.

Use stable, fully qualified string names for constants. Do not silently resolve names from the host Gene namespace.

### 4.2 Worked example: identity proof

Mathematical statement:

```text
∀ P : Prop, P → P
```

Canonical Gene value:

```gene
(var identity
  `(Decl
    ^kind "theorem"
    ^name "Math.identity"
    ^type
      (Pi ^hint "P" (Sort 0)
        (Pi ^hint "h" (Var 0)
          (Var 1)))
    ^value
      (Lam ^hint "P" (Sort 0)
        (Lam ^hint "h" (Var 0)
          (Var 0)))))
```

**Index audit:** In the inner `Pi` body, `Var 0` is `h` and `Var 1` is `P`. In the proof's inner `Lam` body, `Var 0` is the evidence `h`. A binder name is only a display hint.

Expected result:

```text
check_library([identity], limits) -> Checked
```

### 4.3 Second worked example: K combinator

The proposition `∀ P Q : Prop, P → Q → P` should be provable by a function returning its first proof argument:

```gene
(var k
  `(Decl
    ^kind "theorem"
    ^name "Math.k"
    ^type
      (Pi ^hint "P" (Sort 0)
        (Pi ^hint "Q" (Sort 0)
          (Pi ^hint "p" (Var 1)
            (Pi ^hint "q" (Var 1)
              (Var 3)))))
    ^value
      (Lam ^hint "P" (Sort 0)
        (Lam ^hint "Q" (Sort 0)
          (Lam ^hint "p" (Var 1)
            (Lam ^hint "q" (Var 1)
              (Var 1)))))))
```

This is a particularly useful fixture because it exposes off-by-one errors under multiple binders. Check the indices mechanically as part of the tests.

### 4.4 Separation of term data and declaration data

`Decl` is **not** an expression constructor. It is an environment operation and must be processed only by a declaration validator.

Proposed declaration properties:

```gene
`(Decl
  ^kind "definition"             # or "theorem"
  ^name "Math.id"
  ^type (Pi (Sort 0) (Pi (Var 0) (Var 1)))
  ^value (Lam (Sort 0) (Lam (Var 0) (Var 0)))
  ^reducible true)
```

- A `definition` has a checked type at any sort and a checked body. Conversion may unfold its body when `^reducible` is `true`.
- A `theorem` has a checked type of sort `Prop` and a checked proof. The resulting constant is opaque in conversion.
- No new `axiom` declarations in MVP. Later, explicit axioms require deliberate authorization, provenance, and an auditable dependency report.
- Each declaration has a unique name and may reference only declarations that appear earlier in the library. This order rules out forward references and recursive definitions.

## 5. Kernel algorithms and typing judgments

This section is intended to be sufficiently explicit for implementation. Pseudocode is language-neutral; translate to the actual APIs of the checked-out Gene runtime rather than inventing methods.

### 5.1 Internal kernel interface and limits

```text
validate_term(raw_term, limits, fuel)        -> core_term | Error | Inconclusive
check_scope(env, ctx, term, fuel)            -> Ok | Error | Inconclusive
shift(delta, cutoff, term, fuel)             -> term | Error | Inconclusive
subst(index, replacement, term, fuel)       -> term | Inconclusive
subst_top(replacement, body, fuel)           -> term | Inconclusive
whnf(env, term, fuel)                        -> term | Inconclusive
normalize(env, term, fuel)                   -> term | Inconclusive
def_eq(env, left, right, fuel)                -> Equal | NotEqual | Inconclusive
ensure_sort(env, term, fuel)                 -> level | Error | Inconclusive
ensure_pi(env, term, fuel)                   -> (domain, body) | Error | Inconclusive
infer(env, ctx, term, fuel)                  -> type | Error | Inconclusive
check(env, ctx, term, expected_type, fuel)    -> Ok | Error | Inconclusive
check_decl(env, declaration, limits)         -> new_environment | Error | Inconclusive
```

Use structured errors with a code, term path, expected and actual values when safe to include, and a human-readable message. Scope checking walks the entire core tree, including subterms that reduction could later erase. It checks local indices against binder depth and checks each constant against the current environment.

Each declaration gets one deterministic fuel counter shared across validation, scope checking, typing, and conversion. Charge for reduction steps and for term nodes visited or constructed, including inside substitution, shifting, and structural comparison. Term validation also imposes input node-count and nesting-depth limits. These limits and the fuel counter measure work without consulting a clock. The same input, environment, and limits must yield the same result. Rules below omit the environment and fuel arguments where they are unchanged.

Return a definitive `Error` when encountered. If a limit is reached before a required judgment is established, propagate `Inconclusive` through the caller. Conversion can return `NotEqual` only after both terms have normalized and their core trees have been compared within budget. A declaration is admitted only if every required check succeeds.

### 5.2 Context representation and variable lookup

Store a typing context as a list of entries, **newest binder first**. Each entry's type is represented relative to the context **at the moment the binder was introduced** (before adding itself).

```text
extend(Γ, A) = [A] ++ Γ

infer(Γ, Var i):
    require 0 <= i < length(Γ)
    return shift(i + 1, 0, Γ[i])
```

That `i + 1` shift is essential: retrieved types are moved from the context in which they were declared into the current context. An implementation may use an equivalent closure/environment representation, but its behavior must match this rule.

### 5.3 Capture-avoiding shifting

`shift(delta, cutoff, t)` increases/decreases every free de Bruijn index `k >= cutoff` by `delta`; indices bound inside the current traversal depth are not shifted. Under `Pi`, `Lam`, and `Let`, the **body** adds one to the cutoff; binder-domain and let-value operands do not.

```text
shift(d, c, Var k) =
    Var k                  if k < c
    Var (k + d)            otherwise; error if k + d < 0

shift(d, c, App f a)   = App (shift(d,c,f)) (shift(d,c,a))
shift(d, c, Pi A B)    = Pi (shift(d,c,A)) (shift(d,c+1,B))
shift(d, c, Lam A b)   = Lam (shift(d,c,A)) (shift(d,c+1,b))
shift(d, c, Let A v b) = Let (shift(d,c,A)) (shift(d,c,v))
                             (shift(d,c+1,b))
```

`Sort` and `Const` are unchanged.

### 5.4 Capture-avoiding substitution

Implement substitution with a clear de Bruijn contract:

```text
subst(j, s, Var k) = s      if k == j
                    Var k  otherwise

subst(j, s, Pi A B) =
    Pi (subst(j,s,A)) (subst(j+1, shift(1,0,s), B))

subst(j, s, Lam A b) =
    Lam (subst(j,s,A)) (subst(j+1, shift(1,0,s), b))

subst(j, s, App f a) = App (subst(j,s,f)) (subst(j,s,a))

subst(j, s, Let A v b) =
    Let (subst(j,s,A)) (subst(j,s,v))
        (subst(j+1,shift(1,0,s),b))

subst_top(s, body) = shift(-1, 0, subst(0, shift(1,0,s), body))
```

`subst` deliberately does not decrement indices greater than `j`; `subst_top` handles binder removal. Unit-test this distinction aggressively. This is one of the highest-risk components in the trusted core.

### 5.5 Reduction and definitional equality

Begin with these conversion rules:

```text
β: App (Lam A body) arg  --> subst_top(arg, body)
δ: Const name             --> checked reducible definition body
ζ: Let A value body      --> subst_top(value, body)
```

No eta conversion, proof irrelevance, inductive iota reduction, or general recursion in MVP.

- Call normalization and conversion only on terms already established to be well typed by the kernel. Terms may be open in the current typing context. Under this invariant, `Inconclusive` reports an exhausted resource limit.
- Use weak-head normalization to expose a term's outer constructor. `ensure_sort` returns the level of an exposed `Sort`, and `ensure_pi` returns the domain and body of an exposed `Pi`. An unexpected constructor yields an error. Both helpers propagate `Inconclusive`.
- Compare the hint-free input trees structurally first. If they match, return `Equal`. If they differ, normalize both to full beta/delta/zeta normal forms and compare those structurally. Charge the initial comparison and all fallback work to the same fuel counter.
- Delta reduction uses immutable definitions admitted earlier in the declaration list. Every unfolding follows an earlier reference.
- Memoization and hash-consing are optional. Any cache must preserve the environment and the specified budget behavior.

### 5.6 Bidirectional type checking

**Sort**

```text
infer(Γ, Sort u) = Sort (u + 1), if u is a nonnegative integer
```

**Variable**

```text
infer(Γ, Var i) = shift(i + 1, 0, Γ[i])
```

**Constant**

```text
infer(Γ, Const n) = validated_environment[n].type
```

Global constant types are closed; they must not refer to local binders. Reject unknown constants.

**Dependent function type**

```text
infer(Γ, Pi A B):
    u = ensure_sort(infer(Γ, A))
    v = ensure_sort(infer(extend(Γ,A), B))
    return Sort (0 if v == 0 else max(u,v))
```

**Lambda**

```text
infer(Γ, Lam A body):
    ensure_sort(infer(Γ,A))
    T = infer(extend(Γ,A), body)
    return Pi A T
```

**Application**

```text
infer(Γ, App f a):
    (A, B) = ensure_pi(infer(Γ,f))
    check(Γ,a,A)
    return subst_top(a,B)
```

**Local definition** (when `Let` is supported)

```text
infer(Γ, Let A value body):
    ensure_sort(infer(Γ,A))
    check(Γ,value,A)
    return infer(Γ,subst_top(value,body))
```

The original body is schema- and scope-checked with one extra binder before type inference. Substitution lets its typing use the local definition, including when a function application requires conversion to the bound value.

Repeated uses of a local value can make nested `Let` terms grow exponentially during substitution. V0 uses the shared fuel counter to bound that work and returns `Inconclusive` on exhaustion. Sharing can be explored later.

**Check against an expected type**

The internal `check` requires an expected type already known to be well formed in the current context. The public entry point establishes this once for caller-supplied types. Declaration admission establishes it when it checks the declared sort. Internal calls reuse the fact that a well-formed `Pi` has a well-formed domain and a well-formed codomain in the extended context. The `Let` rule establishes the same precondition for its annotation before checking the value.

```text
check(Γ,t,expected):
    if t is Lam A body:
        ensure_sort(infer(Γ,A))
        (E, R) = ensure_pi(expected)
        require def_eq(A,E) == Equal
        check(extend(Γ,E), body, R)
    else:
        actual = infer(Γ,t)
        require def_eq(actual, expected) == Equal
```

The lambda rule still checks the term's own annotation before conversion because reduction can erase an ill-typed subterm. It passes the already well-formed codomain `R` to the recursive check. Use kernel definitional equality for typing judgments. Proof terms are inert data throughout checking.

### 5.7 Declaration admission

1. Validate the declaration shape, kind, and unique fully qualified name. A `Decl` has zero children and requires `^kind`, `^name`, `^type`, and `^value`. Definitions also accept an optional Boolean `^reducible`, which defaults to `false`.
2. Validate `^type` and `^value` into core terms. Check both in the empty local context against the environment of previously admitted declarations. An unknown constant fails this step, even inside a subterm later erased by reduction.
3. Infer the sort of the declared type using `ensure_sort(infer(Γ, type))` with empty `Γ`. A theorem requires level `0`. A definition may have any level.
4. Check the body against the declared type in the empty local context.
5. On success, return a new immutable environment containing the core declaration and its reducibility setting.

`check_library` starts with an empty environment and runs `check_decl` in the supplied order. It stops at the first failed or inconclusive admission. Forward references, self-references, and mutual recursion all fail at the first unknown reference. Order alone guarantees acyclicity. Within a verifier process, an environment is trusted because this replay built it and kept it internal. Replay in a fresh verifier process provides isolation from the caller.

## 6. API and module layout (proposed)

Develop the prototype as a Gene package in `examples/math`. Run `gene run` and `gene test` from that directory, using the repository's `bin/gene` (or a `gene` on `PATH`). Use `*_spec.gene` for test discovery.

Implement the kernel, verifier, and tests in Gene using existing host APIs. Quoted nodes provide inert term data, and `$head`, properties, and `$body` expose their structure. A validated tree can be made immutable with `$freeze`. `$parse/read_all` provides inert reading with nesting limits and duplicate-property rejection, and `$serde` provides data-only serialization. No changes to Gene syntax, compiler, VM, or standard library are planned. If a concrete host gap prevents the required behavior, document it with a minimal reproduction and evaluate a reusable Gene library or runtime fix.

```text
math/
  package.gene
  src/
    term.gene                   # constructors and strict schema validation
    binding.gene                # shifting, substitution, and scope checks
    environment.gene            # immutable declarations and library replay
    reduce.gene                 # whnf, normalization, and conversion
    kernel.gene                 # inference, checking, and diagnostics
    declaration.gene            # declaration admission
    format.gene                 # canonical serialization
  examples/
    identity.gene
    combinators.gene
  tests/
    term_spec.gene
    binding_spec.gene
    reduction_spec.gene
    kernel_spec.gene
    declaration_spec.gene
    roundtrip_spec.gene
    differential_spec.gene
    support/reference_checker.gene
```

Suggested public surface:

```text
parse_term(serialized_data, limits)
parse_library(serialized_data, limits)
infer(declarations, closed_term, limits)
check(declarations, closed_term, expected_type, limits)
check_library(declarations, limits) -> Checked | Rejected | Inconclusive
format(term)
```

The one-shot public `infer` and `check` entry points replay the supplied declarations, then use a fresh fuel counter for validating and checking their closed term inputs. Public `check` checks that the supplied expected type has a sort before calling the internal checker. Use structured results for expected failures, including invalid proofs and unsupported features.

For repeated queries in M4, a verifier-owned session can replay the library once and retain its immutable environment privately. The session accepts candidate terms and gives each query fresh fuel. Serialized libraries still go through ordered replay, and callers supply declarations to start a session.

### Canonical serialization

- Canonical print/parse preserves semantic tags, positional children, constant-name strings, and universe and index integers. Binder hints are display data and are omitted from the canonical encoding.
- Use Gene's data reader for persistence. A library is serialized as an ordered list of declarations and replayed in that order.
- The library format carries declarations only. File metadata or a caller-supplied verification claim such as `checked: true` has no effect on replay.
- If structural hashes are added, hash the canonical encoding of the hint-free core. A structural hash identifies the encoded tree. Conversion still follows §5.5.

## 7. Test plan and acceptance criteria

Every accepted theorem should have a negative counterpart. The kernel should return unambiguous `Checked`, `Rejected`, or `Inconclusive` outcomes (with more precise diagnostics internally).

### 7.1 Mandatory positive tests

1. `infer(Sort 0) = Sort 1` and `infer(Sort 1) = Sort 2`.
2. `infer(Pi (Sort 0) (Var 0)) = Sort 0` (proposition quantification; under `P : Prop`, `P : Prop`).
3. Identity theorem from §4.2 checks.
4. K theorem from §4.3 checks.
5. Beta reduction: `App (Lam (Sort 1) (Var 0)) (Sort 0)` reduces to `Sort 0`; this application is well typed because `Sort 0 : Sort 1`.
6. Two terms differing only by binder display hints validate to the same core, serialize identically, and are definitionally equal.
7. A checked transparent constant unfolds under delta reduction.
8. A checked opaque theorem is usable by reference to its declared type without unfolding its proof.
9. A checked declaration survives serialize -> parse -> validate -> recheck.
10. Nested shadowing, unused binders, shifting, and substitution preserve correct variable binding.
11. When `Let` is supported, `(Let (Sort 1) (Sort 0) (App (Lam (Var 0) (Var 0)) (Pi (Sort 0) (Var 0))))` has type `(Sort 0)`. The application in the body uses the local definition to check its argument.
12. Structurally identical well-typed terms compare equal with enough fuel for the initial comparison even when full normalization would exceed that fuel. Structurally different beta-equivalent terms compare equal with enough fuel for the fallback.
13. A chain of nested lambdas checks with a single well-formedness check of the supplied expected type. Each recursive check uses a codomain already known to be well formed.

### 7.2 Mandatory negative tests

1. Unbound `(Var 0)` in the empty context is rejected.
2. Negative/noninteger variable indices and universe levels are rejected.
3. Invalid node tags, arity, property types, and malformed ASTs are rejected. Include `^hint` on a non-binder, a non-string hint on a binder, and an unknown property such as `^source`.
4. `Sort 0 : Sort 0` is **not** accepted; `Sort 0` has type `Sort 1`.
5. A proof of `P → P` that returns `P` (the proposition) instead of an inhabitant `h : P` is rejected.
6. An application of a non-function term is rejected.
7. An argument of the wrong type is rejected.
8. A forged theorem with an arbitrary body is rejected even if its declaration says `^kind "theorem"`.
9. Replay rejects unknown constants and duplicate names. An invalid library remains rejected if accompanying file metadata claims `checked: true`. An environment record submitted in place of a declaration list fails input validation.
10. Forward, self, and mutual references fail as unknown constants, including references in subterms that reduction would erase.
11. Host Gene callbacks, side effects, or untrusted objects embedded in a proof term are rejected by schema validation.
12. An explicit `check` against `(Pi (Sort 0) (Sort 1))` rejects `(Lam (App (Lam (Sort 1) (Sort 0)) (App (Sort 0) (Sort 0))) (Sort 0))`. Inference rejects the same annotation. Its ill-typed argument would disappear if the annotation were reduced first.
13. Admitting a declaration with `^type (Sort 1)` and `^value (Sort 0)` succeeds as a definition and fails as a theorem.
14. Exhaustion during input validation, substitution, or conversion yields `Inconclusive`. Test both equal and unequal conversion inputs with fuel too low to complete the comparison, and test that replay propagates an inconclusive admission.
15. Public `check` rejects an ill-formed expected type before calling the internal checker. Use the lambda annotation from item 12 as the expected type. Unchecked reduction would turn it into `(Sort 0)`.

### 7.3 Property-based / metamorphic tests

- Closed-term substitution should not introduce free variables.
- Renaming `^hint` metadata never changes type checking or conversion.
- `shift`/`subst_top` should satisfy standard small, independently checked binder examples.
- Beta-equivalent well-typed terms have definitionally equal inferred types.
- Canonical serialization is stable across round trips.
- Run a small randomized AST generator against validation; malformed terms must not crash the kernel.

For M2, write a small named-variable reference checker in Gene under `tests/support/`. Give it independent binding, substitution, and typing code and keep it outside the trusted core. Compare it with the kernel on:

- The fixed fixtures.
- Single edits to the identity and K proofs. Adjust each variable index and sort level up or down by one in turn, and swap selected binder domains.
- Small terms from a type-directed generator.

Some edited proofs may still be valid. Require agreement on acceptance or rejection for cases that complete within budget, and compare inferred types up to definitional equality for accepted cases.

## 8. Milestones for the implementation agent

### M0 — Standalone package setup and runtime verification

- Read the math workspace's project instructions and set up its package manifest.
- From `examples/math`, record the output of `gene --version` and verify the host APIs in §6, using the repository's `bin/gene` (or `gene` on `PATH`).
- Add a smoke spec for quoted-node inspection, immutable data, and inert round-trip serialization. Record the package imports and any Gene runtime gaps.

**Done when:** `gene test` run from `examples/math` discovers and passes the smoke spec.

### M1 — Term IR, validation, and binding

- Implement constructors and bounded schema validation for `Sort`, `Var`, `Const`, `App`, `Lam`, and `Pi`. Accept the binder hints specified in §4.1 and return hint-free core terms.
- Implement context storage, local scope checks, `shift`, `subst`, and `subst_top`.
- Add deterministic pretty-printing/serialization and tests for multiple nested binders.

**Done when:** All binder and schema tests pass with no kernel or theorem declarations required.

### M2 — Minimal trusted kernel

- Implement sort inference, Pi formation, typed lambda inference/checking, application inference, beta reduction, and definitional equality.
- Implement structured errors, the shared fuel counter, and `Inconclusive` propagation.
- Check the expected type once at entry and compare verified terms structurally before normalizing.
- Admit and verify the dependency-free identity and K theorems. Include the theorem sort and ill-typed lambda annotation regressions.
- Run the independent reference checker on the M2 fragment as specified in §7.3.

**Done when:** The positive, negative, budget, and differential tests for the M2 fragment pass. Admission requires a successful kernel check.

### M3 — Reusable mathematical library

- Extend admission to named constant references, transparent definitions, opaque theorems, and delta conversion. Replay serialized declaration lists in order from an empty environment.
- Add `Let` using the substitution rule in §5.6 and add serialization and replay tests.
- Demonstrate one theorem reusing the previously checked `Math.identity` as a constant.

**Done when:** A fresh process can replay a small checked theorem library and verify it deterministically.

### M4 — Usability without increasing kernel trust

- Add user-friendly constructors (`implies`, `forall`, `lambda`, `apply`) that elaborate to the same canonical IR.
- Add simple proof-building helpers (`intro`, `exact`, `apply`) as **untrusted term builders**.
- Reuse a verifier-owned session for repeated proof-builder queries when needed.
- Add error paths that explain which binder/expected type failed.
- Write a contributor tutorial and examples showing AI-generated candidate terms verified by the kernel.

**Done when:** One can write a small proof without manually counting de Bruijn indices, and the kernel still receives only canonical IR.

### Later (not in MVP)

- **Universe variables and constraints**, polymorphic constants, carefully specified cumulativity.
- **Inductive families:** `Nat`, `Eq`, constructors, recursors, positivity checks, termination rules, and guarded elimination; only then introduce iota reduction. Impredicative `Prop` requires special scrutiny for elimination restrictions.
- Mathematical libraries: equality reasoning, natural numbers, arithmetic, logic connectives, data structures.
- Better normalization (normalization by evaluation), indexing/hash-consing, caches, dependency management.
- Lean interoperability: explicitly scoped exporter/importer with accurate handling of binders, universe levels, and unsupported Lean expressions. Lean kernel checking remains independent.
- AI-assisted theorem discovery/proof search and a structured protocol for reporting goals, context, holes, and checker diagnostics.

## 9. Agent workflow and review gates

For each milestone:

1. Write/update precise tests **before** changing implementation behavior.
2. Change only the minimal files needed; do not alter Gene's general parser/runtime semantics merely to make a proof fixture pass.
3. Keep trusted and untrusted APIs in separate modules with explicit interfaces.
4. Run the math package's full suite with `gene test`.
5. Report passing/failing tests, limitations, and any deviation from this proposal.
6. Request a design review **before** adding any axiom, unchecked native primitive, recursion rule, or new definitional equality rule.

**Milestone 0a extension:** [Restricted inductive rules](restricted-inductives.md) specify the additional declaration admission and ι-conversion rules. The existing rules remain the baseline for `Decl` declarations. The pre-implementation design review accepted the first-order fragment, conditional on replay-backed judgments and matching the computation templates to the checked field telescopes.

Security and correctness notes:

- The prover is safe only relative to its **trusted axioms, kernel implementation, and host runtime**.
- Frontends submit declarations or candidate terms to the verifier. The verifier rebuilds its environment from the declaration list and checks deserialized input from scratch.
- Apply the deterministic limits in §5.1 and propagate `Inconclusive` from required judgments.
- Interpret proof terms only through kernel rules. Treat embedded host values as schema errors.

## 10. Decisions intentionally left open

These are **engineering decisions**, not reasons to block M1:

- Whether core nodes use copied Gene data values or an immutable wrapper internally.
- The package's public module name and how it is exposed through the package manifest.
- The initial size, depth, and fuel limits for prototype callers.

Keep these choices documented and avoid accidental changes to the meaning of an already-persisted term format.

## 11. Useful references

- Gene public examples (quote syntax and `(type ^properties children)`): https://gene-lang.github.io/examples/
- Gene language docs: https://gene-lang.github.io/docs/
- Lean language reference (core theory vs tactics): https://lean-lang.org/doc/reference/latest/
- Lean `Expr` representation: https://lean-lang.org/doc/api/Lean/Expr.html
- Lean metaprogramming guide, expression representation: https://leanprover-community.github.io/lean4-metaprogramming-book/main/03_expressions.html

These references motivate the architecture. The normative design for **Gene Math v0** is the deliberately smaller calculus specified in this document.

---

## Suggested first agent task

> Implement **M0 and M1** in `examples/math` using the repository's `bin/gene` (or `gene` on `PATH`). Add bounded term validation that accepts the specified binder hints and produces hint-free core terms (§4.1). Implement scope checks, capture-avoiding `shift` and `subst`, and focused binding and serialization specs (§5). Run `gene test` from the math workspace and verify that it discovers the `*_spec.gene` files. Report the files changed, specs run, and any Gene runtime API gaps.

---

## Review addendum — 2026-11-20 (second pass; replaces the first)

Scope: the updated document against my first-pass findings, plus a fresh read of the new text. Still a design review only, since nothing is implemented. I hand-traced the new fixtures (§7.1.11, §7.2.12, §7.2.13) against the §5.6 rules rather than running anything. I did not nitpick wording.

### First-pass findings: all eight are resolved

| # | Finding | Where it landed |
| --- | --- | --- |
| 1 | `check` on `Lam` skipped the annotation's well-typedness | §5.6 checks `ensure_sort(infer(Γ,A))` before `def_eq`; §7.2.12 is the counterexample; §5.5 states the "only normalize well-typed terms" invariant and defines `ensure_sort`/`ensure_pi` |
| 2 | "Forged environment" had no mechanism | Environment is derived by replaying an ordered declaration list (§2, §5.7, §6); `checked: true` is ignored; §7.2.9 tests it |
| 3 | `^hint` handling | `validate_term` returns a hint-free core tree; every later function consumes only that (§4.1, §5.3, §5.5); §7.2.3 covers non-binder, non-string and unknown properties |
| 4 | Acyclicity | Guaranteed by declaration order (§4.4, §5.7); §7.2.10 includes references inside erased subterms |
| 5 | `Inconclusive` / budget | One deterministic fuel counter per declaration, work-based and clock-free (§5.1); §7.2.14 |
| 6 | Theorem must be `Prop`; `Let` typing | §5.7 step 3 and §7.2.13; `Let` is typed through its ζ-contractum (§5.6) |
| 7 | Reference checker | Required for M2 (§7.3, §8) |
| 8 | Placement and test discovery | `examples/math` package, `*_spec.gene`, M0 done-when requires `gene test` discovery (§6, §8) |

Traces that I checked by hand and that come out as the text claims:

- **§7.1.11:** with `x` opaque (`x : Sort 1`) the argument `Pi (Sort 0) (Var 0) : Sort 0` fails to check against `x`; with the ζ-contractum it checks and the type is `Sort 0`. So the fixture really discriminates the new `Let` rule from the old, weaker one.
- **§7.2.12:** `check` rejects the annotation at the new `ensure_sort(infer(Γ,A))` step, with `App (Sort 0) (Sort 0)` as the failing subterm.
- **§7.2.13:** `^type (Sort 1)` has sort level 2, so it is admitted as a definition and refused as a theorem.

### Remaining points (none block M0/M1)

1. **Fuel efficiency of `check` and `def_eq` (§5.6, §5.5).** Fuel makes algorithm cost *observable* (a correct proof can come out `Inconclusive`), so two cheap choices matter more than usual:
   - `check` starts with `ensure_sort(infer(Γ, expected))` on **every** entry, including the recursive call on `R` inside the `Lam` branch and the `check(Γ,a,A)` in `App`. `R` and `A` are components of a type that was already verified, so this re-walks the rest of a Pi telescope at each binder, roughly quadratic in its depth. Split into an entry point that verifies `expected` once and an inner `check` that assumes it, and state that as the invariant.
   - The prototype's `def_eq` normalizes both sides fully (§5.5). `actual` and `expected` are almost always syntactically identical in correct proofs, so try a (fuel-charged) structural comparison first and normalize only on mismatch. It changes no result, only which proofs finish within a given limit.

2. **Public `infer`/`check` replay the whole library on every call (§6).** That keeps the trust boundary clean, but M4's untrusted builders (`intro`, `exact`, `apply`) will call `infer` repeatedly, and each call is O(library). Decide before M4: either accept that cost, or let `check_library` return an in-process library handle that tooling reuses. That doesn't reopen the forged-environment problem, because §5.7 already says an environment is trusted *because the replay built it*, and the cross-process boundary stays the declaration list. Just document that the handle is a convenience, not a security boundary.

3. **`Let` by substitution gives no sharing (§5.6).** It is notation for ζ-expansion, so a chain of lets that each use their predecessor twice is exponential in the contractum and will show up as `Inconclusive`. That is acceptable for v0 and the fuel counter turns it into a clean result; just don't present `Let` as a performance tool in M3/M4 tutorials.

### Verdict

The document is internally consistent and ready for the "Suggested first agent task" as written. Point 1 is worth folding into the M2 text before that milestone starts; points 2 and 3 are M3/M4 notes.
