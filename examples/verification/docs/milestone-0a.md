# Milestone 0a: Gene Math foundation proposal

**Status:** The scoped 0a foundation is implemented in the [`gene/math` repository](https://github.com/gene-lang/math) (expected as a sibling checkout at `../../../math`). Its `docs/restricted-inductives.md` records the review and implementation contract. No new Gene syntax, axioms, or runtime changes are required.

## Goal and scope

Extend the working Gene Math MVP just far enough for Milestone 1 to define and reason about Gene Core and for Milestone 2 to check total-correctness theorems for concrete programs. The existing kernel admits definitions and theorems over its dependent lambda calculus; it has no checked inductive declarations or recursor computation. Runtime Gene data and tests are not substitutes for these judgments.

Keep the existing `Prop` (`Sort 0`), `Type 0` (`Sort 1`), `Pi`, and conversion rules unchanged except for the recursor rule described below. Do not add axioms, unchecked host computation, proof irrelevance, function extensionality, quotients, universe polymorphism, cumulativity, or general recursion. `$range` stays unchanged: its `int64` bounds are a later source-correspondence obligation, not a feature of the Math kernel.

## 1. Proposed kernel extension

### 1.1 Restricted inductive declarations

Start with one family per declaration, without mutual families, polymorphic parameters, nested recursion, or higher-order recursive arguments. Support:

| Family | Result sort | Examples needed for verification |
| --- | --- | --- |
| Closed data, no indices | `Type 0` | `Bool`, `Nat`, binary positive numbers and signed integers, monomorphic lists, Core syntax |
| Relations indexed by previously admitted data | `Prop` | `EqNat`, `EqMathInt`, evaluation judgments |
| Propositions without indices | `Prop` | `False`, conjunction, disjunction, existential witnesses at the fixed types needed by the library |

Library connectives may instead use checked encodings where their elimination rules suffice. Fixed-type library instances or an untrusted generator are sufficient initially; do not add generic kernel machinery just to avoid repetition. For equality, start with fixed-type instances and elimination into `Prop`; do not assume a general transport rule into `Type 0` or a singleton-elimination exception.

For a family `I` with index telescope `Δ`, the constructor result must be a fully applied `I u₁ … uₙ`, with well-typed indices. A constructor field may be an admissible type from the previously checked environment (possibly depending on earlier nonrecursive fields), or a **direct** recursive field `I v₁ … vₙ`. The family cannot occur in the indices, under a function arrow, under another type constructor, or in the type of a later field through a recursive field. For recursive declarations, start with data-valued nonrecursive fields and forbid passing the family as a type argument. This deliberately narrow positivity check must be made precise in the Math design and tested before adding computation. A reference to the new family is not available through ordinary global lookup before admission.

Admission validates the family telescope, constructor telescopes, names, universes, positivity, and generated eliminator types as one unit. Require atomic publication: failure or fuel exhaustion leaves no family, constructor, or eliminator visible. Environment replay rechecks the declaration and regenerates eliminators; it never trusts serialized positivity verdicts, constructor tags, recursor signatures, or computation rules.

### 1.2 Generated eliminators and computation

Use kernel-generated eliminators referenced by checked global names and ordinary `Const`/`App`. No new term tag is required by this proposal. Generate separate fixed-sort eliminators instead of adding universe parameters:

| Source family | Allowed motive result | Purpose |
| --- | --- | --- |
| `Type 0` data | `Prop` | Structural induction |
| `Type 0` data | `Type 0` | Primitive recursion defining data and arithmetic |
| `Prop` relation or proposition | `Prop` only | Inversion and induction on derivations |

For data, the motive receives the major premise. For a `Prop` family, the motive receives only the indices, not the proof being eliminated, and returns a proposition. Each branch binds the constructor fields and one induction hypothesis per direct recursive field. The hypothesis is the motive applied to that field (data) or its indices (proof); the branch conclusion applies the motive to the constructed value or to the constructor's result indices, respectively. No `Prop` eliminator computes a data witness in `Type 0`.

The new conversion rule is **ι-reduction**: a saturated eliminator whose major premise reduces to a fully applied constructor of that family reduces to the corresponding branch applied to the constructor fields and recursive eliminator calls on the direct recursive fields. The kernel supplies those calls; user code does not define a recursive global. Partial applications and stuck major premises do not fire the rule. Reapply any extra arguments to the reduct. For example, the successor branch of `Nat` recursion receives `n` and the recursive result for `n`, not a call on `succ n`.

Before implementation, review the exact telescope substitution and universe checks, and justify preservation, normalization of the accepted fragment, and consistency with impredicative `Prop`. Fuel bounds are safeguards, not a termination argument. Retain structural-first conversion, immutable admitted terms, and deterministic limits. Charge constructor/recursor validation and ι-reduction work to the existing budget; never report success on exhaustion. Version the declaration format as needed and test replay of old libraries.

### 1.3 Fit check: syntax and evaluation without mutual inductives

Use one closed recursive syntax tree with first-order constructor fields and an explicit sort or well-formedness judgment; expose expression, statement, and expression-list APIs via checked library definitions. For example, `Call` can take an argument-list tree and `Seq` a statement-list tree. This avoids nested recursive occurrences under a polymorphic `List`. Use separate checked well-formedness evidence to reject malformed trees.

For the semantic relations, prototype **one indexed judgment** `Derives : Judgment → Prop`. The previously defined `Judgment` data has tags for evaluation, execution, argument-list evaluation, and invocation. An `Invoke` introduction rule takes derivations for the body execution and result evaluation; a call evaluation rule takes argument-list and invocation derivations. All such premises are direct recursive fields of `Derives`, so a single induction covers the cross-judgment dependencies. Expose `Eval`, `Exec`, and `Invoke` as views. Acyclic call ranks remain part of program well-formedness and modular contract reasoning. A rank-stratified encoding can be compared in Milestone 1; the kernel design need not depend on it.

For example, writing `D = Derives`, the call rule has this schematic constructor type:

```text
E-Call(F, S, f, args, vs, r) :
  D(Args(F, S, args, vs)) → D(Invoke(F, f, vs, r)) →
  D(Eval(F, S, Call(f, args), r))
```

The two arrows represent separate constructor fields. Induction supplies a hypothesis at `Args(...)` and another at `Invoke(...)`; no field contains a function that returns a recursive proof.

Use a small fixture with both a call and a loop to check this encoding. If the restricted rules cannot express it or the required induction, revise the proposal at the review gate instead of admitting assumed semantic laws.

## 2. Checked foundation library (not kernel primitives)

- **Logic and equality:** implication and universal quantification are `Pi`; provide checked introduction/elimination for `False`, `And`, `Or`, and existential witnesses. Provide fixed-type equality with reflexivity, symmetry, transitivity, congruence, and substitution in propositions. Include finite-data constructor cases and inversion where the Core proofs need them.
- **Numbers:** `Nat` for proof measures and identifiers; binary `Positive = One | Bit0(Positive) | Bit1(Positive)` and `MathInt = Zero | Pos(Positive) | Neg(Positive)` for signed arithmetic. Define negation, addition, subtraction, multiplication, comparisons, and conversion of nonnegative integers to `Nat` using checked recursors. Prove the order and arithmetic laws needed by the summation and variant proofs. Large concrete literals are encoded as bits by an untrusted builder; host arithmetic never decides a theorem. Keep division out of scope.
- **Well-founded induction:** derive strong induction on `Nat` from its structural induction (induct on `n` with a motive that covers every `m ≤ n`). Use that theorem for measures `D : State → Nat`; a body proof at measure `k` supplies a smaller measure for the recursive loop derivation. No general-purpose recursion rule or Prop-to-data elimination is needed. `Acc` can be omitted unless a checked construction needs it: the usual constructor with a function-valued recursive premise is intentionally outside the proposed direct-field fragment.
- **Finite state:** association lists with unique keys, for numeric identifiers and the verification values required by the client. Prove lookup/update/restriction lemmas, freshness and domain facts, and preservation of lookup equivalence. State assertions use lookup or are shown to respect lookup equivalence when exchanging representations; do not infer Leibniz equality of lists from lookup equivalence. Keep representation-specific core state wrappers in verification and reusable lemmas in Math where appropriate.

## 3. Implementation order and review gates

| Step | Deliverable | Check before proceeding |
| --- | --- | --- |
| A | Review the exact declaration grammar, positivity rules, fixed motives, ι-reduction, and replay format in the Math design | Owner approves the extension and a soundness reviewer signs off on the admissible fragment. No kernel code change before approval. |
| B | Implement declaration validation, atomic admission, and generated eliminators; then enable ι-reduction | Positive and negative fixtures for `Nat`, a binary datatype, and an indexed relation; existing kernel behavior preserved. |
| C | Build the checked foundation library | Replay from an empty environment without extra axioms. Check concrete and symbolic arithmetic, strong induction, and finite-state laws. |
| D | Validate the verification fit and cost | Admit a representative indexed judgment and a checked induction proof; record proof size, depth, and fuel for a loop-proof pilot. Investigate term compaction or sharing only if measurements warrant it. Measure the full `sum` proof in Milestone 2, not as a prerequisite to starting Milestone 1. |

Cross-check the new rules with an independent checker for a restricted fragment, building on the existing reference checker in `gene/math`'s `tests/support/`. Compare acceptance/rejection, indexed branch types, and normal forms on positive and mutated fixtures. Keep the checker outside the trusted base. An optional comparison against another proof assistant can add confidence, but is neither required at runtime nor a substitute for reviewing the formal rules.

## 4. Acceptance checks

- Replay the existing Math library and run the existing Math and Milestone 0b suites. No parser, VM, or `$range` changes are required.
- Check reduction and induction for natural numbers and binary integers, a `Type 0` recursor that returns data, and a `Prop` eliminator that inspects an indexed derivation. Check a stuck major premise and extra arguments after a fully applied eliminator.
- Reject a self-reference in a field domain, nested or hidden recursive occurrences, wrong family indices, ill-scoped fields, incorrect branch types, an unavailable higher-universe motive, and elimination from `Prop` into `Type 0`. Check that rejected or inconclusive admissions publish nothing and that tampered declarations fail replay.
- Replay checked equality, arithmetic, order, strong-induction, and finite-state lemmas with no assumed axioms. Cross-check boundary-sized arithmetic against the committed integer vectors where operators overlap.
- Check representative `Derives` introduction and induction proofs; reject a proof with a mismatched index or a missing derivation premise. Budget tests must distinguish rejection from `Inconclusive` and reproduce limits deterministically.
- Record the admitted rules, dependencies, cost measurements, and any scope limitations in the Math implementation notes. Only then start Milestone 1 formalization and Milestone 2 manual proofs. Runtime fixtures alone satisfy neither milestone.

**Review outcome:** The first-order fragment and index-only `Prop` eliminator were reviewed before implementation. The kernel recursors are not a proof of soundness; broader kernel rules still require separate review.

**Implemented:** atomic admission and replay, generated eliminators and ι, binary arithmetic and comparison, a checked Nat strong-induction theorem and integer-to-Nat measure conversion, and finite-map operations with the same-key update law. The call/loop pilot checks a representative indexed judgment and compares valid and mutated constructor proofs with an independent index model.

**Foundation handoff:** `summation_foundation` replays checked proofs for the binary summation update, nonnegative comparison and exit, literal subtraction variant `n - i`, and range index offset `(i - 1) + 1 = i`. The summation update needs nonnegative counter and accumulator premises; carry `0 ≤ s` explicitly in the loop invariant. Finite-map update, restriction, domain, freshness, and lookup-equivalence laws replay with these declarations. The independent named recursor suite checks generated signatures and normal forms, including open recursive indices and mutated proofs.

**Limitations:** The arithmetic laws cover the summation fragment, not a complete signed ring theory. The independent recursor comparison covers a restricted fixture calculus. Larger proofs may need explicit fuel; the summation replay tests use 3,000,000 without changing kernel defaults. Formal Gene Core semantics, source correspondence (including the existing `$range` bounds), and the program proofs remain Milestone 1 and 2 work.

The countdown/call pilot's theorem check uses 4,716 fuel, 134 input term nodes, and a proof depth of 18 with the default Math limits. This is a pilot measurement, not an estimate for `sum`.
