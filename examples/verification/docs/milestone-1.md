# Milestone 1: Gene Core formalization

**Status:** Core data, typing, big-step semantics, representative derivations, and supporting metatheory are implemented. The general determinism and type/state preservation theorems are not yet complete. This library does not verify Gene source programs.

## Replaying the library

The verification manifest declares the sibling `examples/math` package as a local `math` dependency. Both packages ship in the same repository. Run the tests from `examples/verification/` so the verification manifest is selected:

```sh
cd examples/verification
../../bin/gene test
```

`src/library.gene` exports `verification_library []`, an ordered list of **candidate** Gene Math declarations. Use Math's `check_library` to replay the bundle or its `check` judgment to check a concrete proof against it. Module builders, fixture generators, and the declaration list are not evidence of successful admission by themselves. The integrated property tests replay with an explicit 2,000,000 fuel limit per judgment; kernel defaults are unchanged.

## Encoding

- `Core.Syntax` is one closed, first-order inductive tree. Separate expression, statement, and argument-list typing judgments distinguish the legal positions. The syntax constructors encode operator names directly. The state stores typed-value data (`Core.Val`) with `Nat` binding identifiers via the 0a finite map.
- `Core.Types : Core.TypeJudgment → Prop` checks operands, argument lists, initialized fixed parameters, and statement context transitions. Branches and loop bodies must be `Block`s. `FreshDeclarations` threads allocated IDs across blocks and siblings without making those bindings visible. `WellFormed(F)` checks all function declarations and unique function IDs. IDs are also topological ranks: a typed call must resolve to an existing, lower-ranked function, regardless of registry list order.
- `Core.StateTyped` expresses matching domains and value types pointwise, independently of association-list order. Extensionality and list equality are not assumed.
- `Core.Derives : Core.Judgment → Prop` represents `eval(F,S,e,v)`, `exec(F,cmd,S,out)`, `args(F,S,args,vs)`, `invoke(F,id,vs,v)`, and `bind(params,vs,S)` as one indexed relation. The 34 rule constructors describe only finite successful derivations. Boolean connectives have separate short-circuit rules, a block restricts its output to the incoming domain, and parameters bind into a fresh state with arity, type, and freshness premises. See `src/semantics.gene` for the rule telescopes in eliminator order.
- `for` and `repeat` are represented by the designed `while` lowerings (including a fresh visible index). The checked examples are explicit Core trees, not results of a source elaborator. No claim about a `$range` source loop is made without its signed `int64` bounds obligations.

## Checked coverage

| Evidence | Test |
| --- | --- |
| Core data admission and lookup on a concrete store | `core_data_spec` |
| Well-formed multi-function program with a fixed parameter, scoped loop, and ordered call; rejection of a wrong result type | `core_typing_spec` |
| Concrete call with two arguments, declaration/assignment in a loop, shorter Boolean evaluation, one iteration each for the lowered `repeat` and range `for`; rejected malformed binding evidence | `core_semantics_spec` |
| Integrated replay, primitive result types, incoming domain preserved by all successful statements, no successful `while true`, and typed parameter binding followed by a read | `core_properties_spec` |

The checked library includes inversion facts for literals, reads and `Skip`; functionality of reads and parameter binding; and local typed-store lemmas for reads, declarations, assignments, and call entry. `Core.while_true_no_execution` rules out a finite successful derivation; it does not turn a timeout into evidence of divergence.

## Still required to close Milestone 1

- General determinism for expression, statement, argument-list, and invocation derivations (the local functionality results are ingredients, not that theorem).
- General preservation for the paired typing/execution judgments, and the call-free evaluation/exclusion result. Domain preservation only establishes that a live incoming binding stays live; it does not establish type preservation by itself.

No axioms, new kernel rules, Gene syntax, VM changes, or unchecked semantic assumptions have been added. Program-level Hoare rules and the manual total-correctness examples remain Milestone 2; source validation/elaboration and verification automation remain Milestone 3.
