# Restricted inductives: proposed Gene Math rules

Status: **reviewed implementation contract** for Milestone 0a. The review identified no intrinsic blocker in the restricted calculus; it is not a normalization proof. The existing Math design §§3–6 still apply alongside this extension. This adds serialized Math data shapes, not Gene syntax.

## Serialized declaration

```text
(Inductive ^name qualified-string ^sort 0-or-1
  ^indices [index-domain ...]
  ^constructors [(Constructor ^name qualified-string ^type core-term) ...])
```

Both wrappers have exactly the listed properties and no positional fields; optional reader metadata is not part of the declaration. An index domain is relative to earlier index binders (newest at de Bruijn index zero). A constructor type is a closed, canonically serialized `Pi` telescope ending in the family application described below. An empty constructor list is allowed. The family and constructors enter the constant namespace by their supplied names. Generated constants use `<family>.ind` (both sorts) and `<family>.rec` (data only). Check the entire set of names for duplicates, including against all previously admitted names. Replay only the source declaration, never the generated constants or rules.

## Admission

Write `E` for the previous environment. The family type is `Π Δ. Sort s`, where `Δ` is the input index telescope. For data (`s = 1`) `Δ` is empty. For `Prop` (`s = 0`) every domain in `Δ` must check as a type of sort `1` in `E` with the preceding index binders. Validate every submitted term with the existing term grammar before traversing or shifting it. Check scope before conversion can erase any subterm.

Split a constructor type, syntactically, into fields `x₁:A₁, …, xₖ:Aₖ` and a result. Define a family application as a syntactic `Const` with exactly the family name, fully applied to one argument per index. Each field is one of:

- **Ordinary:** check `Aᵢ` as a well-scoped type in `E` with the preceding fields. For the first fragment, require `Aᵢ : Sort 1` for data; allow sort `0` or `1` for propositions. No ordinary field may mention an earlier recursive field, including inside subterms erased by conversion. The new family is not in `E`, so checking scope in `E` rejects all other mentions of it (including under `Pi`, another application's argument, or a `Let`).

Here “sort `1`” is a universe restriction, not a syntactic declaration-kind check: the indexed domains use previously checked types of that sort, which can include `Prop` itself. There is no quantification over `Type 0` as an index domain (`Type 0` has sort `2`).
- **Recursive:** `Aᵢ` is a family application `I(v₁, …, vₕ)`. Check each `v` in `E` with the preceding fields, at its index-domain type with the previous index arguments substituted. No `v` may mention an earlier recursive field. A constructor must end in the same form, `I(u₁, …, uₕ)`, with the same checks on `u`. Check the entire constructor type in a private environment containing the new family, after these restrictions have been established.

The free-variable test for previous recursive fields walks every term child and counts intervening binders (increment only in `Pi`/`Lam` bodies and the `Let` body). With a field telescope of length `k` before the current term, a recursive field at zero-based position `p` is forbidden at free de Bruijn index `k - p - 1`. A qualified constant name may not occur before it is admitted; this includes constructor and recursor names scheduled for the current declaration. The only special reference to the family is the head of the checked field/result application. This is a syntactic admissibility check, not normalization-based positivity.

The kernel builds and checks constructor and eliminator signatures, then returns a new immutable environment. Failure or `Inconclusive` publishes no entries. The public API still accepts source declarations, not environment entries. One deterministic budget charges wrapper traversal, field/argument checks, generated term construction and validation, and conversion for the whole declaration.


Session judgments replay their source declarations too. A `Session` node is a convenience value, not proof of environment provenance. A caller-supplied environment, constructor descriptor, or recursor descriptor is never accepted by a public judgment.
## Eliminators

Let `Cⱼ` have fields `x` and result indices `u(x)`. Let the recursive fields in declaration order be `xᵣ : I(vᵣ(x))`. Generate the following closed constant types (schematic named notation):

| | Data `.ind` / `.rec` | Proposition `.ind` |
| --- | --- | --- |
| Motive type | `I → Sort d` (`d = 0` / `1`) | `Π Δ. Sort 0` |
| Branch `Bⱼ` type | `Π x. Π (ihᵣ : M xᵣ). M (Cⱼ x)` | `Π x. Π (ihᵣ : M (vᵣ(x))). M (u(x))` |
| Recursor type | `Π M. Π B₁ … Bₙ. Π (z : I). M z` | `Π M. Π B₁ … Bₙ. Π Δ. Π (z : I(Δ)). M(Δ)` |

The branches bind all constructor fields, then all induction hypotheses. Terms copied from a telescope are weakened when inserting surrounding binders; use capture-avoiding shift/substitution, never treat an index expression as a closed term. In particular, `vᵣ` initially lives in the prefix before its field, whereas `u` lives under all fields. Under all fields, weaken `vᵣ` by the difference in prefix lengths; weaken it again when adding earlier IHs. Recheck generated signatures as closed types. No elimination from a proposition into data and no motive depending on the proof of a proposition.

## Conversion

The only new reduction is the following head step, applied during normalization of well-typed terms. Decompose application spines; if the recursor is saturated and the major premise weak-head reduces to the fully applied constructor `Cⱼ a`, check that the constructor belongs to this recursor's family and has exactly its field arity. Reduce to `Bⱼ a ih₁ … ihₘ`. A recursive argument `ihᵣ` is the same recursor applied to the same motive and branches, with major premise `aᵣ` and (for `Prop`) indices `vᵣ[a/x]`. Those index expressions come from the checked constructor telescope, not from the caller. Substitute only the prefix of actual fields in scope in `vᵣ`; use capture-avoiding substitution for open arguments. Reapply trailing arguments after taking the step. If the major premise is neutral or the recursor is underapplied, leave the head stuck. Charge the spine traversal, index instantiation, and construction to the judgment's budget.

Preservation argument to review: the branch result has motive at the constructor value or its constructor indices; that matches the recursor result because the typed major premise has the expected family type, including indices, up to conversion. Each induction hypothesis has the type of the smaller eliminator call on its corresponding direct constructor field. These rules use a first-order fragment of strictly positive inductive families, with fixed universe instances and restricted proof elimination. Structural decrease in the generated calls is necessary but not on its own a proof of strong normalization or consistency in combination with the existing calculus. The review must justify that interpretation before enabling the reduction; successful tests do not replace that step.
