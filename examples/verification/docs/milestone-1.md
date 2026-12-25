# Milestone 1: Gene Core formalization

**Status:** Complete. Core data, typing, big-step semantics, representative derivations, global determinism, global type/state preservation (including `Block` state restriction), and call-free expression evaluation are all kernel-checked in `gene/math` with no axioms. This library formalizes Gene Core; source elaboration and verification automation remain Milestone 3.

## Replaying the library

The verification manifest declares the sibling [`gene/math`](https://github.com/gene-lang/math) checkout (`^path "../../../math"`) as its local `math` dependency. Run the tests from `examples/verification/` so the verification manifest is selected:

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
| Well-formed multi-function program with a fixed parameter, scoped loop, and ordered call; rejection of wrong result type, assign to fixed param, unboxed while body, cyclic call, and duplicate declaration | `core_typing_spec` |
| Concrete call with two arguments, declaration/assignment in a loop, shorter Boolean evaluation, one iteration each for the lowered `repeat` and range `for`; rejected malformed binding evidence | `core_semantics_spec` |
| Integrated replay, primitive result types, incoming domain preservation, no successful `while true`, global determinism (`eval_deterministic`, `exec_deterministic`, `args_deterministic`, `invoke_deterministic`), global type/state preservation (`eval_preserves_type`, `exec_preserves_state`, `args_preserve_types`, `invoke_preserves_type`), and call-free expression evaluation (`call_free_expr_evaluates`, `call_free_bool_evaluates`, `call_free_int_evaluates`) | `core_properties_spec` |

## Proved metatheory

- **Global determinism (`src/determinism.gene`):** `Core.derives_invert` provides complete one-step CPS inversion over all 34 `Core.Derives` constructors, and `Core.derives_deterministic` proves uniqueness of outcomes for `eval`, `exec`, `args`, `invoke`, and `bind`. In `src/correctness.gene`, `Core.total_implies_partial` and `Core.function_total_implies_partial` derive partial correctness from total correctness using this theorem.
- **Global type and state preservation (`src/preservation.gene`):** `Core.types_invert`, `Core.well_formed_function`, `Core.stmt_extends_context`, and `Core.restrict_preserves_typed_state` support `Core.derives_preserves_typing`, establishing that well-formed execution preserves `StateTyped` (restoring the outer context across `Block`) and produces values matching static expression, argument-list, and function return types.
- **Exclusion of malformed operations (`src/preservation.gene`):** `Core.call_free_expr_evaluates` (with `call_free_bool_evaluates` and `call_free_int_evaluates`) proves that every well-typed `Core.CallFree` expression evaluates normally in any typed store `StateTyped ctx S`.

No axioms, new kernel rules, Gene syntax, VM changes, or unchecked semantic assumptions have been added. Program-level Hoare rules and manual total-correctness examples are in Milestone 2; source validation/elaboration and verification automation remain Milestone 3.
