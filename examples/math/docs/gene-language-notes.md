# Gene language notes from building Gene Math

Companion to
[implementation-notes.md](implementation-notes.md). While
implementing this package I hit a handful of Gene rough edges. Each entry below
was reproduced on the executor recorded in `implementation-notes.md` §1:

```text
Gene 0.1.0 (release; macosx/arm64; Nim 2.4.2; mm=orc; nim-opt=speed;
panics=true; bounds=true; overflow=true)
```

Each item gives a minimal reproduction, the observed and expected behavior, the
workaround used in this package, and a suggested fix. Nothing here blocked the
design; all workarounds are in-tree. This file is engineering data for the Gene
maintainers, not part of the Gene Math specification.

## Before writing Gene code (and before filing a bug)

Several entries below began as guesses about the language. Looking up the form
is faster than a repro loop. These paths are in the Gene source tree (two
levels up from `examples/math`; the repository containing `src/gene`, `docs/`,
and `tests/`). Start with these sources, in this order:

- **`AGENTS.md`** — the Gene repository's style and design rules: `elif` before
  nested `if`, `($present? x)` instead of `(! ($absent? x))`, flat
  `elif`/`else` arms, `a/.x` for a zero-argument send on a symbol or path,
  `match` for one value against literals, and the rule that syntax and
  semantics change only with the owner.
- **`docs/language.md`** — the reference and tutorial: calls and paths,
  bindings and annotations, control flow, `match` patterns (including typed
  patterns), nodes and projections, errors and `catch`.
- **`docs/spec/`** — the normative contracts the reference summarizes. Read
  the file for the area you are touching before calling its behavior a bug:
  `calls.md` (call/send/path dispatch, named arguments, projections),
  `collections.md` (node anatomy and keyed node operations), `nil-void.md`
  (absence), `protocols.md`, `modules.md`, `reader.md`.
- **`docs/stdlib.md`** and **`docs/error-handling.md`** — the builtin index and
  the `^errors` / `^errors_mode` model.
- **`examples/`** and **`tests/`** — runnable patterns for every form.
  `tests/test_vm.nim`, `tests/test_match.nim`, and
  `tests/test_error_handling.nim` show the intended spelling and the intended
  diagnostics; `tests/spec_runner.nim` exercises the documented language
  surface (`nimble spec`).
- **The tools** — `gene parse file.gene` shows reader grouping (the fastest
  way to settle "is this one form or two?"), `gene fmt` shows canonical style,
  `gene repl` evaluates a form in a live scope, `gene compile` prints GIR, and
  `gene doc` lists a module's declarations.

When a form surprises you, reduce it with `gene parse` or `gene eval` and check
the spec for that construct. A repro that uses a form the language does not
bless proves nothing about the language.

Re-checked against this tree on 2026-11-20: item 1 was a real compiler bug and
is fixed; items 2, 4, 7, 9, 11, and 13 as written were incorrect code, a
missed language feature, or documented design. The corrections are collected
under "Corrections after re-check" at the end, with the diagnostic-only parts
of 3 and 8. Items 5, 6, 10, and 12 are real.

| # | Area | Severity | Summary |
| --- | --- | --- | --- |
| 1 | compiler | high (fixed) | `repeat` leaked operand-stack values; call arguments and loop bodies corrupted |
| 2 | reader/compiler | medium | `T?` after a parenthesized type is position-dependent |
| 3 | diagnostics/UX | medium | `(path/.send)` calls the send result; error leaks `~` |
| 4 | stdlib | medium | no `node?` / value-type predicates; `$head` on non-nodes undocumented |
| 5 | stdlib | medium | no readable printer for a top-level string |
| 6 | runtime | medium | read-only store reported as `PACKAGE_STORE_BUSY`; ad-hoc scripts need the store |
| 7 | consistency | low-medium | node properties: path and `.get` work, `.prop` does not |
| 8 | diagnostics | resolved | flat arms remove the bare nested-`if` ambiguity; kept for history |
| 9 | docs/footgun | low | `match` symbol patterns are literals; `==` needs quoting |
| 10 | language | low | `const` rejects literal regex values |
| 11 | docs/footgun | low | Throwable messages are methods, not properties |
| 12 | tooling | low | `gene doc` does not surface declaration-level docs |
| 13 | tooling | low | strict error mode needs `^errors` rows on every public callable |
| 14 | runtime | medium | `$freeze` re-walks and deep-copies values already marked `deepFrozen` |

## 1. `repeat` leaked operand-stack values (high; fixed 2026-11-20)

`repeat` is an expression: it runs the loop and yields `nil`. It used to leave
its count and index bindings on the VM operand stack, because the compiler
emitted the declarations without discarding their values. An enclosing call
then consumed the residue: a call that had already pushed its callee read the
residue as that callee, and a direct call with more than one argument read its
arguments from the wrong stack slots.

```gene
($to_str (repeat i in 3 i))
# Before the fix:
# Error: cannot call $to_str: value is Int, which is not callable
```

The residue was one value for `(repeat n body...)` and two for
`(repeat i in n body...)`. It stayed in the frame, so a `repeat` inside a hot
loop grew the operand stack once per execution: 2,000,000 iterations of
`(repeat i in 2 1)` in a `while` body used about 81 MB of RSS against about
13 MB for the same loop with `for`.

Before the fix, the observable failures were:

- `($to_str (repeat i in 3 i))` failed with a callee that was an Int (the
  count or index), not the value the code named. `(f 1 (repeat ...))` passed
  the residue as an argument instead of `nil`.
- The failure named the *enclosing* call (`$println`, `$to_str`), which made
  it look like the repeat had been spliced into the callee slot.
- A `catch` that printed `$err/message` showed `nil` (item 11), hiding the
  real message; `$err/.message` shows it.

Not evidence of this bug, though it was first reported with them:

- `(repeat i in [1 2] i)` is invalid code: `repeat` takes a count, not an
  iterable, and that form fails with `OrderFault` even outside argument
  position.
- `(var x (repeat ...))` is not a valid workaround or style: the loop yields
  `nil`, so there is nothing to bind; use it as a statement.

Fix: `compileRepeatLoop` now discards each binding value it emits, the way
other declaration sites do. Regression coverage is
the Gene repository's `tests/test_vm.nim` → "a repeat leaves no
operand-stack residue": call argument, nested call, both spellings, loop
effects, and the emitted `opPop`s after each binding.

The old workaround can be retired: a `repeat` may be used wherever an
expression yielding `nil` is accepted.

## 2. `T?` after a parenthesized type is position-dependent (medium)

The same type expression is accepted in a function signature and rejected in a
binding annotation or a type property:

```gene
(fn h [x : (List Int)?] x)          # accepted
(fn h [] : (List Int)? nil)         # accepted

(var y : (List Int)? nil)
# Error: var expects a pattern, an optional type annotation, and one value; found 1 extra forms

(let y : (List Int)? nil)
# Error: let expects a pattern, an optional type annotation, and one value; found 1 extra forms

(type X ^props {^a (List Int)?})
# Read error: prop map entries must start with '^', '^^' or '^!'
```

A parenthesized type without optionality works everywhere, and simple optional
types work everywhere:

```gene
(var y : Int? nil)                  # accepted
(type X ^props {^a Bool?})          # accepted
(type X ^props {^a (List Int)})     # accepted
(type X ^props {^a (| Str Nil)})    # accepted
```

`((List Int) ?)` is not a workaround: a type definition containing it compiles,
then construction fails with `unsupported type annotation: ((List Int) ?)`.

Workaround used here: spell optional compound types as a union, `(| Nil T)`, in
prop maps and in `var`/`let`; use `T?` only in `fn` signatures. Because the
kernel module declares no optional compound type properties, this never surfaced
in the public API.

Suggested fix: use one type-expression grammar in every annotation position
(`fn` parameters and returns, `var`/`let` annotations, and prop-map values), or
make the diagnostics name the working spelling.

## 3. `(path/.send)` calls the send result, and the error leaks `~` (medium)

```gene
(var xs [1 2])
($println (xs/.size))
# Error: cannot call xs/~size: value is Int, which is not callable

($println (xs .size))    # 2
```

The same trap appears with the reference's own recommended `$err/.message`:

```gene
(try (fail (Error ^_msg "boom"))
  catch Throwable
    ($println ($err/.message)))
# Error: cannot call $err/~message: value is Str, which is not callable

(try (fail (Error ^_msg "boom"))
  catch Throwable
    ($println $err/.message))   # boom
```

Two separate problems in one behavior:

1. A parenthesized zero-argument path is a **call of the send's result**, so the
   natural grouping `($err/.message)` fails. The same applies to `(m/a/b)` and
   `(xs/.size)`; only `(receiver .send)` and bare paths work.
2. The diagnostic prints the send descriptor with internal `~` notation
   (`xs/~size`) and reads as if the send itself failed, when the real problem is
   calling its result.

Workaround used here: read the path into a binding, or use the explicit send
(`(xs .size)`, `($err .message)`).

Suggested fix: report "cannot call the result of `xs/.size` (an Int); a
zero-argument send needs no surrounding parentheses" without leaking `~`, and
consider treating `(path)` as grouping (or document the call rule prominently
next to the path-send syntax).

## 4. No value-type predicates, and `$head` on non-nodes is undocumented (medium)

Schema validation must classify every input value, and the standard library has
no `node?`:

```console
$ gene eval '($node? `(Sort 0))'
Error: cannot call $node?: gene/node? is not defined here

$ gene eval '($int? 1)'
Error: cannot call $int?: gene/int? is not defined here
```

`$leaf?` distinguishes scalars from everything else, but it is `false` for both
nodes and collections (`List`, `Map`, `Stream`, ...), so it cannot answer the
question. This package derives the predicate from an undocumented projection
fact:

```gene
(fn is_node [value]
  (if ($leaf? value)
    false
    (let head_value ($head value))
    (! (== head_value ($head head_value)))))
```

The fact is that for a non-node `$head` returns the value's type, and a type's
head is itself; for a node it returns the head slot (a symbol or another node).
That behavior is not stated in the language reference, which only says `$head`
inspects "the head projection". Every symbol-returning check (`($head v)` is a
`Sym`) relies on the same unstated rule.

Workaround used here: `src/data.gene:is_node`, guarded with `catch Throwable` so
a hostile runtime value can never crash validation. Non-node classification
(`($head v) == Int`, etc.) is used throughout `term.gene`.

Suggested fix: add `node?` to the standard library (next to `leaf?`), or a
`type_of`/`is_a` query; document `$head`/`$props`/`$body` behavior on non-nodes.

## 5. No readable printer for a top-level string (medium)

Canonical serialization needs a quoted literal for an arbitrary `Str`. `$to_str`
is display-oriented for a top-level scalar:

```console
$ gene eval '($str/byte_size ($to_str "a b"))'
3

$ gene eval '($to_str `(Const "a b"))'
'(Const "a b")'
```

Node printing is readable and uses the reader's escape rules; scalar printing is
not. This package obtains a literal by wrapping the string in a one-child node
and slicing the printer output (`src/format.gene:quote_string`). That workaround
is stable and covered by round-trip evidence, but it is a host-printer
dependency for a serialization primitive.

Suggested fix: a readable-value function (`pr_str`, or a second mode on
`$to_str`) that quotes strings and uses the reader's escape rules for all
scalars. It would also simplify diagnostic rendering.

## 6. Read-only store reported as `PACKAGE_STORE_BUSY`; ad-hoc scripts need the store (medium)

Reproduction: make the store's lock directory read-only.

```console
$ mkdir -p /tmp/ro2/locks && chmod 555 /tmp/ro2/locks
$ GENE_USER_PACKAGES=/tmp/ro2 gene run /tmp/hello.gene
Error: PACKAGE_STORE_BUSY: cannot open: /tmp/ro2/locks/gc.lock.candidate-28843
  /tmp/ro2
```

Observed: the failure is `EACCES` (or `EROFS`), but it is classified as
"busy". The same failure occurs for a one-line script with no `package.gene`
and no dependencies, because every `gene run`/`gene test` takes the user store's
GC barrier. In a sandbox with a read-only home directory this blocks even
trivial evaluation.

The wasm host already has the right shape: it attaches a single-package graph
and skips the manager entirely (`PACKAGE_STORE_BUSY` comment in `vm.nim`).

Workaround used here: a workspace-local store, `GENE_USER_PACKAGES=$PWD/.gene-packages`,
documented in `AGENTS.md` and `README.md`.

Suggested fix:

1. Classify permission and read-only failures separately from contention, with
   the path and the remedy ("package store is not writable; set
   `GENE_USER_PACKAGES` to a writable directory").
2. Skip the user store for an ad-hoc, dependency-free entry with no
   `package.gene`, or add an explicit immutable/store-free mode.

## 7. Node properties: path and `.get` work, `.prop` does not (low-medium)

```gene
(var r `(Rejected ^code "E_X" ^stage "typing"))
($println r/code)                  # E_X
($println (r .get (quote code)))   # E_X
($println (r .code))               # MessageFault: no message 'code' on Node
```

Maps offer both spellings (`m/a` and `(m .get 'a)`), and the style guide
presents `a/.x` as shorthand for `(a .x)`, so the node case reads as
inconsistent. The data is reachable (`$props`, path, `.get`, `assoc_in`), so
this is ergonomics rather than a blocker.

Suggested fix: either answer `.prop` on nodes from the property table, or state
in the reference that node properties are path/`$props` only.

## 8. Bare nested `if` after `then` needed `(else ...)` (resolved)

Flat clause syntax removes this ambiguity. A truthy arm is a sequence, so a
nested `if` can be its last expression without a preceding `else`:

```gene
(fn f [x]
  (if (> x 0)
    "positive"
    (if (== x 0) "zero" "negative")))
```

The old grouped form needed `(else (if ...))` and produced a misleading
diagnostic; both the form and the diagnostic are gone. Prefer `elif` over a
nested `if` in the final arm when the conditions form a chain.

## 9. `match` symbol patterns are literals; `==` needs quoting (low)

```console
$ gene eval '($println (match (quote Sort) when Sort "yes" else "no"))'
yes

$ gene eval '($println (match (quote Sort) when (quote Sort) "yes" else "no"))'
no
```

A bare symbol in a `match` pattern is a symbol literal; a quoted form is a node
pattern and silently never matches a symbol. In expression position the same
comparison needs `quote` (`(== h (quote Sort))`). Both idioms are common in the
docs, but the asymmetry is not stated.

Recommendation for library authors: match bare symbols in `match` arms and quote
in `==`. This package instead normalizes heads with `$to_str` and matches
strings, which is uniform and also works for non-node heads, at the cost of one
conversion per node.

Suggested fix: document the pattern rule (or warn on a quoted-symbol pattern
that can never match a `Sym`).

## 10. `const` rejects literal regex values (low)

```console
$ gene eval '(const R #"^a$")'
Error: const 'R' requires a constant value — a scalar, or an aggregate of
constants. This initializer has to run to produce one, and a const resolves
before runtime (design §12.1); use let
```

A regex literal is a literal, but it is not treated as a constant. The message
is otherwise good; it says which alternative to use.

Workaround: `let`.

Suggested fix: accept literal regexes in `const`, or say which literal kinds are
constant.

## 11. Throwable messages are methods, not properties (low)

```gene
(type E : Error ^props {^code Str})
(try (fail (E ^_msg "boom" ^code "C"))
  catch E
    ($println ($err .message))    # boom
    ($println $err/message))      # nil
```

Declared error properties read by path (`$err/code`), but the human text is the
`message` *method*; `$err/message` is a property lookup and yields `nil`. The
docs show `$err/.message`, which works, but the distinction is easy to miss when
the same code also reads props by path. Public results in this package expose the
text as a `^message` *property*, so `result/message` works while
`error/message` is nil.

Suggested fix: state "properties by path, methods by send" next to the error
examples, or expose `_msg` in the `Throwable` property table.

## 12. `gene doc` does not surface declaration-level docs (low)

```console
$ cat docprobe.gene
(mod docprobe @doc "module doc")
(fn f [x] : Int @doc "adds one" (+ x 1))
(fn g [x] : Int (+ x 2))

$ gene doc docprobe.gene
Module: docprobe
Path: /tmp/docprobe.gene
Doc: module doc
Declarations:
- f : Fn
- g : Fn
```

Only the module `@doc` is printed. `@doc` on `type` and `message` is documented;
function-level documentation is not, and `gene doc` cannot show it. Library
packages fall back to comments (this package documents every public function in
`src/api.gene`'s comments and README table).

Suggested fix: print declaration `@doc` when present and document where it goes
for `fn`.

## 13. Strict error mode needs `^errors` rows on every public callable (low)

```console
$ gene eval --errors-mode strict '(fn f [] 1)'
Error: error checking: public callable 'f' requires an explicit ^errors row
```

A library that uses typed internal errors must annotate every public callable,
including `main`, to compile under `--errors-mode strict`. This package therefore
targets Gene's default `dynamic` mode; the tradeoff is recorded in
`implementation-notes.md` §9.

Suggested fix: allow a module-level default row or infer `^errors` for callables
that cannot raise, and name the needed types in the diagnostic.

## 14. `$freeze` re-walks and deep-copies values already marked `deepFrozen` (medium)

`freezeValue` in `src/gene/vm.nim` sets `deepFrozen = true` on frozen Lists,
Maps, and Nodes, but does not short-circuit when called on a value that is
already `deepFrozen`. Building a persistent structure by calling
`($freeze [old... item])` or calling `$freeze` on every intermediate tree
operation (`shift`, `subst_top`) therefore re-copies every already-frozen
subtree from root to leaves, turning O(N) replay into O(N² × tree size).

Workaround used here: `src/environment.gene` stores the environment as an
immutable `PropMap` (`#{}`) extended via `.assoc` (which preserves immutability
without re-freezing already-frozen entry ASTs), and internal kernel helpers
(`shift_term`, `subst_top_term`) omit intermediate `$freeze` passes while
`validate_term_in`, `declaration_entry`, and public `infer` freeze at the
boundary.

Suggested fix: short-circuit `freezeValue` when `value.isDeepFrozen` is true
and return `value` unchanged (safe because a deep-frozen value and all of its
reachable descendants are immutable).

## Verified fine (not bugs)

Recorded so the next engineer does not re-investigate:

- Nested conditionals in an `else` clause and `elif` chains behave as documented.
- `while`, `loop`, and `for` work in call-argument and value positions and yield
  `nil`; `repeat` does too now (its operand-stack residue was item 1).
- `var`/`let` accept `T?` for simple types and unions for compound optionality.
- `$props` is a detached snapshot; `assoc_in` navigates node props
  (`/props/code`) and `$props` + `.get` reads them.
- `$freeze` deep immutability, the "quoted literal is shared" caveat, and
  quasiquote freshness all behave as documented.
- `^!flag` false sugar round-trips: `(Decl ^reducible false)` prints as
  `(Decl ^!reducible)` and reads back as `false`.
- Exit codes are correct: 1 for read/runtime errors, `main`'s `Int` otherwise.
- `catch` takes a type, not a binding; `(catch e ...)` reports "unknown type
  annotation: e", which identifies the mistake.
- `gene fmt` parses and reflows every file in this package.

## Corrections after re-check (2026-11-20)

The core claim in these entries did not hold, or held only as a diagnostic
nit. Do not re-report them as Gene bugs.

- **2 (`T?` after a parenthesized type).** There is no position dependence:
  the reader leaves `?` as a separate form everywhere. `(fn h [x : (List Int)?]
  x)` is a two-parameter function whose second parameter is literally `?`, and
  the return-annotation spelling puts `?` in the body and fails at runtime
  (`undefined symbol: ?`). Write `(? (List Int))`; it works in `fn`,
  `var`/`let`, and prop maps. The real gap is the diagnostic for a stray `?`.
- **4 (`node?`).** Values are classified with typed patterns: a `match` arm
  `when (_ : Node) ...` or `when (p : Audited) ...`; see
  `docs/language.md` §Patterns. The
  `$head`-based helper was unnecessary. `$head`/`$props`/`$body` on non-nodes
  is a documentation gap (a literal's head is its type), not a missing
  capability. This package now uses typed patterns in `src/data.gene`; the old
  projection test also admitted type objects (`List` as a list, `Str` as text),
  which is recorded as decision 15 in `implementation-notes.md`.
- **7 (node `.prop`).** Maps do not answer `.a` either (`no message 'a' on
  Map`). Property reads are paths; keyed node messages read stored props. That
  is the documented model (`docs/spec/calls.md`, `docs/spec/collections.md`),
  so there is no map/node inconsistency here.
- **9 (`match` symbol patterns).** Backwards: a bare symbol pattern is a
  binding, not a symbol literal. `(match 7 when Sort "yes")` also answers
  `"yes"`, and such an arm counts as a catch-all for exhaustiveness, so a
  typo'd arm silently swallows every value. Match a symbol value with `%name`
  after binding it, or compare with `==` and `quote`. The pattern rules should
  be documented more prominently; the recommendation as written is dangerous.
- **11 (`$err/message`).** Working as documented: properties are read by path,
  messages by send, and `docs/error-handling.md` already gives
  `$err/.message` and `$err/_msg` (module init and `Error` reads are the
  intentional exception to the path rules). A cross-reference next to the
  `^errors` examples would still help.
- **13 (strict-mode rows).** This is the designed contract
  (`docs/error-handling.md` §Choosing how much checking require): public
  interfaces publish explicit `^errors` rows, entrypoints choose a contract,
  and an omitted row is deliberately not `[]`. Not a defect; a module-level
  default row is a possible feature request.
- **8 (`if`/`then`).** Resolved by flat clause syntax: arms are sequences,
  and a nested `if` is an ordinary expression in the truthy arm. The old
  diagnostic no longer occurs.
- **3 (`(path/.send)`).** A parenthesized path calls its result, which is the
  documented meaning of `(x)` and of paths as callables (`docs/spec/calls.md`).
  The real defect is the diagnostic, which prints the removed `~` spelling
  (`xs/~size`) instead of the readable `xs/.size`.

## Impact on Gene Math

None of these blocked the design. The highest-value upstream fixes for the next
IR/compiler-style project are, in order:

1. `repeat`'s operand-stack residue (item 1) — fixed 2026-11-20, with a
   regression test in the Gene repository's `tests/test_vm.nim`.
2. Package-store diagnostics and an ad-hoc, store-free mode (item 6).
3. Small standard-library additions: a readable scalar printer (item 5) and a
   `node?` convenience predicate (item 4).

