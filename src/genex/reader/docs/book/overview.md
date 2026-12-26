# Overview

`genex/reader` implements the Gene lexer and reader in Gene itself. Add it to
your package under the alias `reader` to read Gene source text into forms or to
inspect whether a partial buffer is complete.

```gene
(import read_all incomplete? IncompleteError ^from "." ^pkg "reader")

(read_all "(fn add [x y] (+ x y))")
# [(fn add [x y] (+ x y))]

(incomplete? "(fn add [x")
# true
```

## Two-stage architecture

Reading happens in two passes:

1. **`lex`** scans the source UTF-8 bytes into a `Tape` containing a packed
   `(Buffer I32)` with four integers per token (`kind`, `start`, `end`, `aux`).
   Because the scanner operates purely on `Int`s and `Buffer`s, Gene's JIT
   compiles it to native code. Equal atoms share an interned tape index through
   `aux`.
2. **`read_tokens`** walks the tape and builds Gene values (`Node`, `List`,
   `Map`, general maps, pipelines, literals, and paths). Byte offsets are
   converted to 1-based lines, columns, and open-form context frames only when
   an error is raised.

Call `lex` and `read_tokens` separately when you want to time lexing and parsing
independently or reuse a scanned `Tape`:

```gene
(import lex read_tokens ^from "." ^pkg "reader")

(let source "[1 2 3]")
(let tape (lex source))
(read_tokens source tape ^source "inline.gene")
# [[1 2 3]]
```

## Errors and completeness

Malformed input raises `$parse/ParseError` with `^source`, `^line`, `^col`, and
`^contexts`. Input that ends inside an unclosed form, string, regex, block
comment, byte continuation, or interpolation raises `IncompleteError`, a subtype
of `ParseError`. `incomplete?` checks whether `read_all` fails with
`IncompleteError`.

## Differences from `$parse/read_all`

- `read_all` returns a `List` directly rather than a `Stream`.
- Source-location metadata (`^locs`), `^max_depth`, and
  `^reject_duplicate_props` are not implemented.
- Missing computed send operands (`(a .%)`) include the source `^line` and
  `^col` on the raised `ParseError`.
- Equal atoms are interned within a single read; mutable forms such as paths
  containing non-scalar parts are never shared.
