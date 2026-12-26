# genex/reader

A pure-Gene implementation of the Gene lexer and reader (`src/gene/reader.nim`).
It uses a two-stage pipeline: a JIT-compilable byte scanner (`lex`) that emits a
flat `I32` token tape, and a tape-walking parser (`read_tokens` / `read_all`)
that materializes Gene values.

From this directory, with the repository's `bin` directory on your path, run
`gene test`. To build the searchable reference, run `gene doc build .`.

The [overview](docs/book/overview.md) explains the two-stage design, the public
API, and the differences from `$parse/read_all`.

## Public API

- `(read_all text ^source "")` — lexes and parses all top-level forms into a
  `List`. Raises `ParseError` (or `IncompleteError` when more input could
  complete the source).
- `(lex text)` — scans UTF-8 source text into a `Tape` of 4 `I32`s per token
  (`kind`, `start`, `end`, `aux`), interning equal atoms by tape index.
- `(read_tokens text tape ^source "")` — parses a `Tape` produced by `lex` into
  a `List` of top-level forms.
- `(incomplete? text)` — returns `true` when `text` ends inside an unclosed form
  or literal, `false` otherwise.
- `IncompleteError` — a subtype of `ParseError` raised for incomplete input.

## Differences from `$parse/read_all`

- `read_all` returns a `List` (the builtin `$parse/read_all` wraps its result in
  a `Stream`).
- Successful reads do not record source-location maps (`^locs`) or wrap
  provenance, and do not enforce `^max_depth` or `^reject_duplicate_props`.
- Line, column, and open-form context frames are computed only on error.
- For a missing computed send operand (`(a .%)`), `genex/reader` reports the
  source location on the `ParseError`, whereas the Nim reader omits it.

## Comparison and benchmarking

Compare against the Nim reader over a newline-separated file list:

```sh
bin/gene run src/genex/reader/tests/compare.gene <path-list-file>
```

Run the reader benchmark from the repository root:

```sh
bin/gene run benchmarks/reader.gene
```
