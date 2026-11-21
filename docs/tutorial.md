# Contributor tutorial

This walkthrough takes you from a bare term to a persisted theorem, then shows
how an AI agent should submit a candidate. It assumes you have read
`docs/design.md` and the README.

Run everything from the package root (`examples/math` in the Gene repository).
Use `gene` from `PATH`, or `../../bin/gene` from a checkout. If the environment
denies writes to `~/.gene/packages`, prefix commands with
`GENE_USER_PACKAGES=$PWD/.gene-packages`.

## 0. Get oriented

```sh
gene test                       # 155 examples, all green
gene doc src/api.gene           # modules, imports, declarations
gene run examples/identity.gene
```

The trusted core is small on purpose. Read it in this order: `term.gene`
(what a term is), `binding.gene` (how binders move), `reduce.gene` (conversion),
`kernel.gene` (typing), `declaration.gene` (admission), then `environment.gene`.

## 1. Write a term by hand

A term is data with de Bruijn indices. `0` is the nearest enclosing binder.
The identity theorem is:

```gene
(Pi (Sort 0)           ; ∀ (P : Prop)
  (Pi (Var 0)          ;    (h : P)
    (Var 1)))          ;    P
```

Read the indices from the inside out: at the second arrow,
`Var 0` is `h` and `Var 1` is `P`. The proof is:

```gene
(Lam (Sort 0)          ; λ (P : Prop)
  (Lam (Var 0)         ; λ (h : P)
    (Var 0)))          ; h
```

Check it with the public API:

```gene
(import [check_library describe_result] ^from "./src/api")

(let identity
  `(Decl ^kind "theorem" ^name "Math.identity"
         ^type (Pi (Sort 0) (Pi (Var 0) (Var 1)))
         ^value (Lam (Sort 0) (Lam (Var 0) (Var 0)))))

(describe_result (check_library [identity]))
# "checked 1 declaration(s)"
```

`pretty` renders a statement with binder hints when the raw node has them;
`format` gives the canonical, hint-free text that survives a round trip.

## 2. Read a rejection

Change the proof to return the proposition instead of its inhabitant:

```gene
(let bad
  `(Decl ^kind "theorem" ^name "Math.bad"
         ^type (Pi (Sort 0) (Pi (Var 0) (Var 1)))
         ^value (Lam (Sort 0) (Lam (Var 0) (Var 1)))))
```

```gene
(describe_result (check_library [bad]))
# "rejected [E_TYPE_MISMATCH] at typing: type mismatch: expected (Var 1), got (Sort 0) for (Var 1)"
```

The result is data, so you can branch on it instead of parsing text:

```gene
result/code      # "E_TYPE_MISMATCH"
result/stage     # "typing"
result/expected  # "(Var 1)"
result/actual    # "(Sort 0)"
result/message   # human text
```

Typing diagnostics use canonical de Bruijn form because the core is hint-free.
Schema diagnostics additionally carry `result/path`, the child indices into the
raw form that failed.

## 3. Stop counting indices

The builders in `src/build.gene` elaborate names to indices. An `implies` is a
`Pi` whose binder is unused; `forall` and `lambda` name their binder; `named`
refers to it by name.

```gene
(import [prop implies forall lambda apply named const_ref elaborate]
        ^from "./src/build")

(let statement (forall "P" (prop) (implies (named "P") (named "P"))))
(let proof (lambda "P" (prop)
             (lambda "h" (named "P")
               (exact (hypothesis "h")))))

(format (elaborate statement))  # "(Pi (Sort 0) (Pi (Var 0) (Var 1)))"
```

Under `forall "P"`, the name `P` resolves to `Var 0`. Add another binder and the
same name resolves one level higher, so no manual shifting is ever needed:

```gene
(format (elaborate (forall "P" (prop)
                    (forall "Q" (prop)
                      (implies (named "Q") (named "P"))))))
# "(Pi (Sort 0) (Pi (Sort 0) (Pi (Var 0) (Var 2))))"
```

The last `Var 2` is `P` under the extra unused `implies` binder. If the builder
cannot resolve a name it stops with `E_BUILDER` and lists the binders in scope:

```text
unknown binder name "Q"; in scope: P
```

Elaboration output is still only a candidate. `prove_in` asks the kernel:

```gene
(import [prove_in exact hypothesis intro] ^from "./src/proof")

(prove_in [] statement proof)   # (Valid ^expected ...)
```

## 4. Add a theorem and keep it

A library is an ordered list. A declaration may cite only names admitted
earlier, so order is the acyclicity proof. The canonical text is stable and
re-reads as the same data:

```gene
(import [check_library parse_library format_library is_checked] ^from "./src/api")

(let library [identity p_decl id_p_decl])
(let text (format_library library))
(let parsed (parse_library text))
(let rechecked (check_library parsed/declarations))
(is_checked rechecked)   # true
```

`examples/library.gene` runs this end to end. Two rules to remember while
editing:

- Hints and metadata are display data. They never appear in `format`, and
  changing them never changes a verdict.
- A theorem must be a proposition (`Sort 0`), and a theorem is opaque: other
  declarations may use it by name but never unfold its proof.

## 5. Reuse one replay

`infer` and `check` replay the library per call. For repeated queries,
`open_session` replays once and gives every query fresh fuel:

```gene
(import [prove] ^from "./src/proof")
(import [open_session session_names] ^from "./src/session")

(let session (open_session [identity_decl p_decl id_p_decl]))
(session_names session)   # ["Math.identity" "Math.p" "Math.id_p"]
(prove session statement proof)
```

A rejected query leaves the session usable. The handle is a convenience: no
public entry point accepts an environment where a declaration list belongs.

## 6. Extend the kernel safely

When you touch a rule:

1. Find the rule in §5 of the design and the invariant it serves.
2. Add the positive and negative test in the matching spec before changing code.
3. Trace the new rule by hand and put the trace in the test comment. The binder
   rules in §5.3–§5.4 are the highest risk; `tests/binding_spec.gene` is written
   as an audit trail, not just a regression net.
4. If the change affects acceptance, add a differential case. The independent
   checker in `tests/support/reference_checker.gene` uses names and no shifting,
   so a de Bruijn mistake usually shows up as disagreement.
5. Update the acceptance map in `docs/implementation-notes.md`.
6. Do not add an axiom, a native primitive, a recursion rule, or a conversion
   rule without a design review (§9.6).

`gene test --name "substitution"` filters by example name while iterating.

## 7. For AI agents: the candidate protocol

The kernel is the only authority. A model may propose; it must not claim.

- **Submit canonical IR or builder data.** Canonical IR is the most precise.
  `elaborate` validates it with the kernel's own schema, so a malformed candidate
  gets a schema code and path rather than a builder error.
- **Read the structured result, not the prose.** `code`, `stage`, `path`,
  `expected`, and `actual` are stable for tooling. `message` is for humans.
- **Treat `Inconclusive` as "retry with a bigger limit", never as success.** It
  means a deterministic bound stopped the judgment.
- **Never trust serialized `checked: true`.** Metadata is inert; a library is
  replayed from scratch on every public call.
- **Do not embed host values.** Callables, cells, and other runtime objects in a
  term are schema errors (`E_NOT_TERM`).
- **Prefer the smallest failing subterm.** `result/expected` and `result/actual`
  name the exact mismatch; repairing the innermost one first avoids cascades.

A minimal loop looks like:

```text
propose term  ->  check(declarations, term, expected, limits)
                  Valid        -> done
                  Rejected     -> use code/path/expected/actual to repair
                  Inconclusive -> raise limits or simplify the term
```

`examples/verified_candidate.gene` runs that loop for one accepted and one
rejected candidate through a session.
