# Tools

This chapter covers the `gene` command, the tools for inspecting code, editor
support, and logging.

## The gene command

| Command | What it does |
| --- | --- |
| `gene run file.gene [args…]` | runs a file, then its `main` ([Getting started](getting_started.md)) |
| `gene eval [source]` | evaluates source and prints the last value |
| `gene pipe [options] [expr]` | transforms records from standard input |
| `gene repl` | evaluates input in a session that keeps its bindings |
| `gene test [paths…] [--name text]` | runs `*_spec.gene` examples ([Testing](testing.md)) |
| `gene pkg …` | manages dependencies and the lock ([Modules and packages](modules.md)) |
| `gene build`, `gene install` | build and install package targets ([Native code, builds, and deployment](native.md)) |
| `gene build --target web` | compiles a web-profile module to JavaScript ([Gene on the web](web.md)) |
| `gene doc file.gene` | prints a module's doc, imports, and declarations |
| `gene doc build [dir] [--out dir]` | builds the documentation corpus under `build/docs/`, or under `dir` |
| `gene doc index` | prints the corpus index (`llms.txt`) |
| `gene doc show <id or name>` | prints one page; `$str/join` and `lib/gene/str/join` both work |
| `gene doc ls [id]` | lists a page's children with their sizes |
| `gene doc search <text>` | full-text search over the pages |
| `gene doc skill` | regenerates `tools/gene-lang-skill/SKILL.md` from `book/overview` |
| `gene fmt file.gene` | prints the canonical layout to stdout; also a parse check |
| `gene parse file.gene` | prints the forms the reader produces |
| `gene compile file.gene` | prints the compiled bytecode |
| `gene lsp` | runs the language server over standard input and output |
| `gene view file.gene` | opens a structural viewer for source or serialized data |

`gene --help` lists every command and option, and `gene --version` reports
the build: release or debug, platform, and runtime checks.

`gene eval`, `gene parse`, `gene fmt`, and `gene compile` accept source from
stdin when input is redirected and no source or file argument is given. Use
`-` to select stdin explicitly. Piped source passed to `eval` or `compile` can
import relative to the current directory.

In a terminal, the REPL shows completion candidates as you type. The menu
includes forms such as `import` and `fn` as well as session names and members
such as `person/name` or `$str/upper`. Tab completes a common prefix or selects
a candidate. With a selection active, use Up and Down to move and Enter to
insert it. Esc dismisses the menu. Up and Down also recall earlier submissions
and Ctrl-R to search them. Ctrl-E opens the draft in `$VISUAL` or `$EDITOR`
and returns it to the prompt for review. Enter evaluates a complete draft or
opens a continuation line when the reader needs more input. History keeps
each submission together, including multiline ones, for the current session.

## Processing standard input

`gene pipe` reads input one line at a time and writes each result to standard
output. Without an expression it copies the records. A callable is evaluated
once and applied to each input record in order.

```sh
gene pipe --skip-blank '$str/trim' < names.txt
gene pipe --skip-first '$str/trim' < names-with-header.txt
gene pipe '(=> $str/trim -> $take 2 -> $into [])' < names.txt
```

A leading-arrow pipeline receives the input Stream once. `->` passes the
current value to a stage, and `=>` applies a stage to each item. In stream
mode the command consumes a returned Stream. A List returned by `$into` is one result.
Use `--each` or `--stream` to select how the callable receives input explicitly.

Use `--file transform.gene` when the transform needs imports or setup code.
Gene loads the file as a module and uses its final value as the callable.
Relative imports resolve from the file's directory. End the file with a
literal leading-arrow pipeline to select stream mode automatically.

```sh
gene pipe --file transform.gene < names.txt
```

```sh
printf '{^name "Ada"} {^name "Lin"}\n' | gene pipe --gene --out text '/name'
printf 'nil false 0 [nil]\n' | gene pipe --gene --skip-nil-out
```

With `--gene`, a record is one top-level Gene form. A form may span multiple
lines, and several forms may appear on one line. Forms from stdin are parsed
as data. Gene code can also read forms from a Stream of chunks with
`$parse/read_stream`. Output in Gene format uses reader syntax, including
quotes around strings. Use `--out text` for raw strings or `--out gene` to encode text-mode
results as Gene forms.

Use `--skip-first` to drop the first line, or `--skip N` to drop the first
`N` lines. Blank lines count toward this limit even when `--skip-blank` is
set. In Gene mode, these options count complete top-level forms. Skipping
happens before the transform receives input.

In line mode, `--skip-blank` skips whitespace-only input, including empty
lines. `--skip-nil-out` suppresses top-level nil results. Use `--no-emit` to
process input for effects and handle stdout yourself. Gene-form input allows
up to 16 MiB per record and a nesting depth of 512.

The command exits with status 2 for an invalid argument or transform and
status 1 for an input, processing, or output error. Earlier records stay
written when a later record fails. Diagnostics go to stderr.

## Inspecting code

`gene doc file.gene` prints a module's doc, imports, and declarations. It
reads the source the way the documentation build does, so nothing is compiled
or run: top-level forms do not execute and `main` is not called.

```sh
gene doc greet.gene
# Module: greet
# Path: /home/me/greet.gene
# Doc: Greetings.
# Declarations:
# - hello : Fn
```

An import shows the file it resolves to, or why it does not resolve. A `let`,
`var`, or `const` shows its declared type or the type of its literal value;
when only running the form would tell, it shows `var`.

`gene fmt` prints the canonical layout to stdout and leaves the file alone.
It is also a parse check: if it cannot format the source, the source does not
read. Formatting its output again gives the same text.

> **Watch out:** `fmt` expands a triple-quoted interpolated string containing
> newlines into a `($to_str …)` call, so the preferred interpolation spelling
> is not always what it prints back.

`gene parse` shows what the reader made of a file, with shorthand expanded.
It is useful when a form does not mean what it seems to:

```sh
gene parse greet.gene
# (fn @doc "Say hello." hello [name : Str] : Str ((path gene to_str) "Hello, " name))
```

From inside a program, `$runtime/signature` describes a function or type
([Documenting a function](functions.md#documenting-a-function)), and
`$runtime/messages` lists the messages a value answers.
`$runtime/messages_of_type` lists the messages a type declares or inherits,
or a protocol's requirements, without constructing a value. Each entry's
`declared_on` is the type or protocol that holds it:

```gene runnable
(let first ($first ($runtime/messages_of_type Error)))
[($size ($runtime/messages_of_type List)) first/name first/declared_on]
# [19 "message" (type Throwable)]
```

## Documentation

`gene doc build [dir]` documents one package. Without `dir` it documents the
package that holds the working directory; with `dir` it documents the package
that holds `dir`, and a directory inside a package narrows the read to that
subtree. The corpus goes to `<package>/build/docs/`, so
`gene doc build src/genex/tzdb` leaves the checkout's own corpus alone.
`--out <dir>` writes the corpus to `<dir>` instead, for a package that cannot be
written to, such as a captured copy; the package's `build/` is not touched. A
package's authored inputs are `docs/index.gene` (which chapters and namespaces
the corpus lists) and the Markdown chapters under `docs/book/`, starting with
`docs/book/overview.md`. The builder reads source without compiling it; the
generator, a Gene package under `tools/docs/`, turns the builder's data and the
book into the pages. The outputs are:

- `build/docs/md/<id>.md`, one Markdown page per chapter, section, namespace,
  and entry. An id is addressable: `$str/join` is `lib/gene/str/join`.
- `build/docs/llms.txt`, the small index agents load first.
- `build/docs/manifest.gene`, coverage, check results, and page sizes.
- `build/docs/names.gene`, the name table: every Gene spelling mapped to its id.
- `build/docs/gene-docs.sqlite`, full-text search and the name table.

`gene doc skill` writes the agent-facing skill file
`tools/gene-lang-skill/SKILL.md` from the generated `book/overview` page; edit
the book, then regenerate the skill. The doc-builder test fails when the two
drift, so the skill is never hand-edited.

`gene doc index`, `show`, `ls`, and `search` read that corpus. `--corpus <dir>`
reads another package's corpus. `$docs/index`, `$docs/show`, `$docs/ls`, and
`$docs/search` are the same lookup from Gene code; `($docs/show $str/join)`
also works by value. A doc call reads files and never runs a documented module.
The commands and `$docs` describe the corpus of the binary that is running; in
another package, pass `--corpus` (or set `GENE_DOCS_ROOT`) to read that
package's corpus.

## Editors

`gene lsp` speaks the Language Server Protocol, for diagnostics, outline,
and hover in any editor that supports it. `gene view` opens a terminal view
of a file's structure: move through forms, preview values, and hand off to
an external editor. For a `(serde_v1 …)` data file it opens at the data
itself, and `--path` jumps to a path inside it.

## Logging

`$log` writes structured log records. A logger has a name, and each record a
level, a message, and an optional payload:

```gene
(import $log/[log_debug new_logger])
(let logger (new_logger "app/demo" ^payload {^component "example"}))
(logger .info "ready" ^payload {^items 3})
(logger .warn "disk almost full")
(log_debug logger $"details: $(expensive_summary)")
```

- A logger's name sits under `app/`, as in `app/demo`. `(new_logger "demo")`
  fails with `log/new_logger names must be in the app/* namespace`.
- With no configuration, records at `warn` and above go to standard error,
  one Gene data record per line (`^schema "gene.log.v1"`), with the time,
  level, logger, message, payload, and source location.
- `gene run --log-config path` selects routes and levels.
- Level messages, such as `.info`, evaluate their arguments right away. The
  `log_*` macros, such as `log_debug`, skip evaluating the message and
  payload when the level is off, so expensive details cost nothing.

An application configures where logs go. A library should take or create a
named logger, never configure routes.

## The JIT

On macOS and Linux, on 64-bit Arm and x86-64 processors, `gene` compiles hot
functions to machine code while the program runs. Nothing in the source asks for
it, and a compiled function gives the same results and errors as an interpreted
one. Other platforms interpret everything.

Compiled code runs without general heap side effects; any case it cannot finish
natively rolls back logged `Buffer` writes and replays in the interpreter.

| Mode | Entry & exit | What compiles |
|---|---|---|
| Whole calls | Hot calls (500 units of work) or `^^jit` | Required positional parameters (including specialized callbacks), returning scalars or small uncopied instances |
| Running loops | Mid-call takeover at a hot loop header | Runs through function return (including optional positional parameters) or, for `while`/`repeat` loops whose epilogue allocates, exits at `opLoopLeave` and writes changed locals back; refused when the function could have exposed its activation to an escaping closure |
| `$jit` regions | Compiles on first entry | Expressions that may read and assign enclosing variables |
| Cold branches | Conditional `fail`, `panic`, or unsupported branch arms | Compiled as a bailout that undoes `Buffer` writes and replays in the interpreter, leaving the common path native |

Supported values and operations:

- **Values**: `Int` (64-bit), `Float`, `Bool`, `nil`, `Sym`, `Char`, `Str`,
  fixed-width numeric `Buffer`s (`I8`..`F64`), and read-only `List`s, `Map`s
  (`PropMap`), and typed instances (`p/x`, `rows/0/id`, `xs/%i`).
- **Control flow**: `if`, `&&`, `||`, `??`, `while`, `repeat`, `for` over a
  `List` or plain `$range`, `break`, `continue`, `return`, simple `match`
  (scalar literals, `%name`, `|` alternations, scalar type patterns such as
  `(_ : Sym)`, fixed-length `List` patterns without rest, wildcards, plain
  binders, and `else`), and happy-path `try`/`catch` without `ensure` or
  `unwind`.
- **Operations & messages**: arithmetic and comparisons, `$math/sqrt`,
  `$math/floor`, `$math/ceil`, `$math/trunc`, `$math/abs`, `$math/sign`,
  `$math/min`, `$math/max`, `$math/clamp` (same numeric kind), `$to_int`,
  `$to_float`, `$bit/*` (`and`, `or`, `xor`, `not`, `shl`, `shr`, `sar`,
  `rotl`, `rotr`, `popcount`, `leading_zeros`, `trailing_zeros`, `test?`,
  `set`, `clear`), `$present?`, `$absent?`, `$assert`, `$size` / `List.size` /
  `List.get` / `List.empty?`, `$map_size` / `Map.size` / `Map.get` /
  `Map.empty?`, `$str/byte_size` / `Str.byte_size` / `Str.empty?` /
  `$str/starts_with?` / `$str/ends_with?` (and `.starts_with?` / `.ends_with?`),
  and `Buffer.len` / `Buffer.get` / `Buffer.set`.
- **Instances & callbacks**: sends to instances of known types, construction of
  types without a `ctor` (`(Vec ^x x ^y y)`), scalar field updates on freshly
  constructed unaliased local instances, and read-only callback parameters or
  locals (capture-free functions or immutable scalar-capture closures, with a
  small polymorphic cache).

A newly constructed instance used only inside compiled code is held in registers
rather than allocated. A function stays interpreted when it returns an instance
of more than six `Float` fields or five others, or one holding two others it
made. General `List` pushes, `Map` insertion, `HashMap`s, aliased/borrowed
instance writes, string construction, `try` with `ensure`/`unwind`, complex
destructuring `match`, and effectful natives stay in the interpreter (or bail
out when isolated to a cold branch).

Type annotations are optional on parameters, results, and variables. Scalar
annotations, nominal types, `Buffer` / `(Buffer T)` (guarded by element type),
`Map` / `PropMap`, and bare-scalar `(List T)` (guarded via `List` item-kind
proofs) compile without falling off the fast path. Parameter kinds and container
item kinds are learned from runtime values, and a function called with new kinds
or callbacks recompiles cleanly. When a result leaves 64-bit `Int`, a divisor is
zero, a shift/rotate count is outside `0..63`, a guard misses, or recursion gets
very deep, the interpreter runs the call from its arguments; a site that keeps
bailing returns to the interpreter.

`GENE_JIT_REPORT=1` prints a line to standard error for each function or loop
that is compiled, or stays interpreted and why (permanently rejected loop
headers are reported once). `GENE_VM_JIT=0` turns the JIT off.

```sh
GENE_JIT_REPORT=1 gene run app.gene
GENE_VM_JIT=0 gene run app.gene
```

Code running under an execution budget is always interpreted, so that its
limits are checked. So is everything while `--report_tail_fallbacks` or the
loop coverage counters below are on, because they describe the interpreter.

## Compiling an expression

`($jit e)` compiles one expression the first time it runs, without waiting for
it to get hot as [the JIT](#the-jit) otherwise does. Its value is `e`'s, and
variables it makes or assigns are as `e` leaves them, so the mark can be added
or removed without changing a program. Use `do` for several expressions.

```gene
(let n 1000)
(let total ($jit
  (do
    (var sum 0)
    (for i in ($range 0 n) (set sum (+ sum (* i i))))
    sum)))
($assert (== total 332833500))
```

Unlike a function, a `$jit` body may assign variables around it. When it cannot
be compiled, it runs interpreted, and a warning on standard error says why,
once for each place in the source:

```text
Warning: this $jit body stays interpreted: uses $println (line 14)
  at app.gene:12:3
```

`(fn ^^jit f [n] …)` does the same for a whole function at its first call, with
the function named in the warning
([Compiling a function](functions.md#compiling-a-function)). `(fn ^!jit f [n]
…)` keeps a function interpreted.

Some reasons show only while the program runs, such as a variable that holds a
`Bytes` value or an unsupported `HashMap`. There is no warning when everything
is interpreted on request, by `GENE_VM_JIT=0` or under an execution budget. A
platform without the JIT says so once.

## Loop coverage counters

`nimble vmcoverage` builds a diagnostic `bin/gene-coverage`: the ordinary
release interpreter with opt-in loop counters compiled in. Counters are off
until `GENE_VM_COUNTERS` names the groups to collect (`loops`, `calls`,
`scopes`, or `all`). The report goes to standard error when the process
exits, or to a tab-separated file when `GENE_VM_COUNTERS_OUT` names one.
Programs produce the same output either way; the ordinary `bin/gene` build
never contains the counters.

```sh
nimble vmcoverage
GENE_VM_COUNTERS=loops bin/gene-coverage run app.gene
GENE_VM_COUNTERS=all GENE_VM_COUNTERS_OUT=/tmp/coverage.tsv bin/gene-coverage run app.gene
```

For each loop the report includes the scan verdict (which fast-loop mode it
qualifies for, or why it was rejected), entry attempts by mode and why an
attempt was skipped, the iterations completed in the fast loop, productive
entries, and dynamic exit reasons. `interpreted=` counts the iterations the
ordinary interpreter completed for the same loop, so the two together are
every iteration the loop ran. A `partial` or `partial-calls` verdict marks a
loop that can run as a partial fast region; its row shows first entries and
`resumes=`, the re-entries after the interpreter ran an operation for it.
Call rows show attempts and which call path ran (small-Int closure, typed
native op, inlined leaf, built-in send) or the miss reason; framed `for`
loops show entries, items, and whether the iteration scope was reused.
Every row is keyed by source location, function owner, and instruction.

The same binary can disable one mechanism at a time to show what the counters
measure: `GENE_VM_FASTLOOP=0`, `GENE_VM_FASTLOOP_CALLS=0`,
`GENE_VM_FASTLOOP_TRUSTED=0`, `GENE_VM_SMALLINT_CLOSURES=0`, and
`GENE_VM_SCOPE_REUSE=0`. Partial fast regions are off by default and
`GENE_VM_FASTLOOP_RESUME=1` turns them on. Those switches also exist in the
ordinary build. They are read once at startup, but the interpreter still
tests each one where its mechanism runs, which costs a load and a branch.
Measure performance on the ordinary build, since the counter build is for
attribution.
