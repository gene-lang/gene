# Values and expressions

This chapter covers Gene's basic values (numbers, text, symbols, booleans,
and `nil`) and the expressions that combine them.

## Expressions

An expression in parentheses is a call: the first item names the operation,
and the rest are its arguments. Arithmetic is written the same way, operator
first, and one call can take more than two arguments:

```gene runnable
[(+ 1 2 3) (* 6 7) (- 10 4) (< 1 2 3)]
# [6 42 6 true]
```

Whitespace separates items. Commas are optional separators inside lists
(including parameter lists) and maps: `[1, 2, 3]` is `[1 2 3]`, and
`{^a 1, ^b 2}` is `{^a 1 ^b 2}`. `#` starts a comment to the end of the
line, and it needs a space after it. `#< … >#` is a block comment, and `#_`
skips the next form:

```gene runnable
#_ (this form is skipped)
(+ 1 #< a block comment ># 2)  # a line comment
# 3
```

## Numbers

An Int has arbitrary precision, and a number with a decimal point or an
exponent is an F64. On Ints, `/` truncates toward zero, and `//` is the
remainder, which takes the sign of the dividend:

```gene runnable
[(/ 7 2) (// 7 2) (/ -7 2) (// -7 2) (/ 7.0 2) 1e3]
# [3 1 -3 -1 3.5 1000.0]
```

A token starting with a digit, or with `+` or `-` followed by a digit,
must be a complete number, date, time, or date-time. `12abc` and `-12abc`
are syntax errors, not symbols. Use `"12abc"` for text.

> **Watch out:** `//` is the remainder, not floor division as in Python.
> `(// -7 3)` is `-1`. For a result that is never negative when the divisor
> is positive, adjust it:

```gene runnable
(fn wrap [a : Int b : Int] : Int
  (let r (// a b))
  (if (< r 0) (+ r b) else r))
(wrap -7 3)
# 2
```

Ints do not overflow:

```gene runnable
(* 99999999999 99999999999 99999999999)
# 999999999970000000000299999999999
```

- When one operand is an F64, the other is converted, so `(+ 1 2.5)` is
  `3.5`. The web profile requires both operands to have the same type.
- `($to_float 2)` is `2.0`, and `($to_int 3.7)` truncates to `3`.
- Dividing by zero, Int or F64, raises `division by zero`.

F64 has three special values, written `inf`, `-inf`, and `nan`. Plain
arithmetic follows IEEE rules: overflow gives an infinity, and an operation
with no numeric answer gives `nan`:

```gene runnable
[(< -inf 0 inf) (* 1e308 10) (- inf inf) (== nan nan) (!= nan nan)]
# [true inf nan false true]
```

- `nan` is not equal to anything, itself included, so `(!= x x)` is the test
  for it. Comparisons such as `(< nan 1)` are false, and the default
  ordering (`$order/compare`, `$order/sort`) raises `OrderFault`.
- `$to_int` raises on all three, because an Int cannot hold them.
- `serde` writes them as `(serde_float "inf")`, `(serde_float "-inf")`, and
  `(serde_float "nan")`.

Two kinds of operation do not follow IEEE rules, because they raise where
IEEE would invent a value:

- Division and remainder by zero raise `division by zero`, so `(/ 1.0 0.0)`
  and `(/ 0.0 0.0)` give neither `inf` nor `nan`. So does `($math/pow 0 -1)`,
  which is `1 / 0`.
- A `$math` function raises when it would return `inf` or `nan` from
  arguments that gave no reason for it. `($math/exp 1000)` overflows,
  `($math/pow -8 0.5)` has no real answer, and both raise. An argument that is
  already `inf` or `nan` passes through: `($math/exp -inf)` is `0.0`.

> **Watch out:** `inf` and `nan` are number literals, not names, so
> `(var inf 3)` is an error. `(* 1e308 10)` is `inf`, because `+`, `-`, and
> `*` are not checked.

## Bitwise operations

Bitwise operations are functions in `$bit`; there are no operators such as
`&` or `<<`. `and`, `or`, and `xor` take any number of arguments:

```gene runnable
[($bit/and 12 10) ($bit/or 1 2 4) ($bit/xor 12 10) ($bit/not 0) ($bit/shl 1 8)]
# [8 7 6 -1 256]
```

`$bit` works on signed 64-bit values, although an Int has arbitrary
precision. An Int outside that range raises a `TypeFault`, and `shl` drops
the bits it moves past bit 63.

There are two right shifts. `shr` fills with zeros, and `sar` keeps the sign:

```gene runnable
[($bit/shr -1 56) ($bit/sar -8 1)]
# [255 -4]
```

- `rotl` and `rotr` rotate all 64 bits.
- `popcount`, `leading_zeros`, and `trailing_zeros` count bits.
- `test?`, `set`, and `clear` work on one bit, numbered from 0 at the least
  significant end: `($bit/set 5 1)` is `7`.
- Shift counts and bit numbers must be in 0..63.
- The web profile has the same functions, with the same 64-bit results.

Import the functions to shorten the calls. Give `not` and `set` another name,
because the plain names already mean something else:

```gene runnable
(import $bit/[and not:bit_not shr])
[(and (shr 43981 8) 255) (bit_not 0)]
# [171 -1]
```

## Text

A string is written in double quotes. An interpolated string starts with
`$`. `${name}` inserts a value, and `$(…)` inserts the result of a call:

```gene runnable
(let name "Ada")
(let visits 2)
$"Hello, ${name}; visit $(+ visits 1)"
# "Hello, Ada; visit 3"
```

Interpolation is the usual way to build a string. It reads as an ordinary
call to `$to_str`, which joins its arguments with no separator:
`$"a${b}c"` is `($to_str "a" b "c")`.

A plain string is data: `"${name}"` keeps those characters. If `name` is in
scope, the compiler warns that the `$` before the quote may be missing. Inside
an interpolated string, `\$` writes a literal `${` or `$(`:

```gene runnable
(let name "Ada")
$"\${name} is ${name}"
# "${name} is Ada"
```

Strings answer messages for common operations: `split`, `trim`, `lower`,
`upper`, `contains?`, `starts_with?`, `ends_with?`, and `empty?`:

```gene runnable
(let names ("Ada,Grace" .split ","))
[(names .get 1) (names .join " & ") (" ok " .trim) ("Ada" .lower)]
# ["Grace" "Ada & Grace" "ok" "ada"]
```

A string's length depends on the unit, so there is no plain `size`.
`byte_size` counts UTF-8 bytes, `.chars` splits into code points, `.graphemes`
into user-perceived characters, and `.bytes` into UTF-8 bytes as Ints:

```gene runnable
(let word "héllo")
[word/.byte_size ($size word/.chars) ($size word/.graphemes) word/.bytes/0]
# [6 5 5 104]
```

`$chars`, `$graphemes`, and `$bytes` are the same operations as functions.

> **Watch out:** `("abc" .size)` fails with `no message 'size' on Str`.
> Choose the unit: `byte_size`, `.chars`, `.graphemes`, or `.bytes`.

> **Watch out:** a path treats a string as one value, so `word/0` fails
> instead of reading the first character. Name the unit first: `word/.chars/0`
> reads a code point, `word/.graphemes/0` a user-perceived character.

String literals, nested calls, and even nested interpolated strings work
directly inside `${…}` and `$(…)`:

```gene runnable
(let xs ["a" "b" "c"])
$"n: ${($str/join xs ", ")}"
# "n: a, b, c"
```

## Symbols and characters

A symbol (`Sym`) is a name used as a value. `(quote ready)` makes one, and
`$to_sym` and `$to_str` convert between symbols and strings. A character
(`Char`) is written in single quotes, such as `'a'` or `'\n'`:

```gene runnable
[(quote ready) ($to_sym "ready") ($to_str (quote ready)) 'a']
# [ready ready "ready" 'a']
```

> **Watch out:** a symbol never equals a string: `(== (quote a) "a")` is
> `false`.

## Booleans and truthiness

The booleans are `true` and `false`. Only `false` and `nil` count as false
in a condition. Every other value counts as true, including `""`, `0`, and
`[]`:

```gene runnable
[(if "" "yes" else "no") (if 0 "yes" else "no") (if nil "yes" else "no")]
# ["yes" "yes" "no"]
```

`!` negates. `&&` and `||` stop at the first operand that decides the result
and return that operand:

```gene runnable
[(! nil) (&& true 1) (&& nil 1) (|| nil 2)]
# [true 1 nil 2]
```

> **Watch out:** there is no `and` or `or`. `(and true false)` fails with
> `undefined symbol: and`; write `&&` and `||`.

> **Watch out:** an emptiness test carried over from Python or JavaScript
> never fires, because `""` and `[]` count as true. Test explicitly:
> `(== s "")`, `s/.empty?`, or `xs/.empty?`.

## Absence

`nil` is the one value that means "nothing here". These all give `nil`:

- a missing key;
- an omitted optional field;
- an index past the end;
- a path step through `nil`;
- a function whose last form is a statement;
- a binding declared without a value.

`(?? value fallback)` gives the fallback only when the value is `nil`, so
`false` stays `false`. Prefer `($present? x)` to `(! ($absent? x))` when a
branch tests presence; `$present?` and `$absent?` test for `nil`:

```gene runnable
(let person {^name "Ada"})
[person/nickname
 (?? person/nickname "anonymous")
 (?? false "fallback")
 ($present? false)
 ($absent? nil)]
# [nil "anonymous" false true true]
```

Presence is not truthiness: `false`, `0`, `""`, and empty collections are
all present. In a type, `T?` means "a `T` or `nil`", and `Present` is every
value except `nil`.

> **Why:** with a single absence value, there is one test for "nothing
> here", and `??`, `$present?`, and `T?` cover every case. A mistake is
> kept apart from absence: a misspelled field raises instead of reading
> `nil` ([Missing and wrong reads](names.md#missing-and-wrong-reads)).

## Other literals

The reader also gives bytes, regular expressions, dates, times, and date-times
their own literal forms:

```gene runnable
[#B16#4869 #"[a-z]+"i 2026-07-04 09:30:15.123456
 2026-07-04T09:30:15-04:00[America/New_York]]
# [#B16#4869 #"[a-z]+"i 2026-07-04 09:30:15.123456 2026-07-04T09:30:15-04:00[America/New_York]]
```

A regex carries its flags after the closing quote (`i` is case-insensitive);
`.match` returns a Match (its `text`, `groups`, `start`, and `end`) or `nil`.
A date-time may name an IANA zone in brackets. The `$regex` namespace holds
`find_all`, `match`, `replace`, `replace_all`, and `split`.

## Collection literals

| Literal | Value |
| --- | --- |
| `[1 2 3]` | a List |
| `{^name "Ada" ^active true}` | a property map, with named keys |
| `{{"red" : 1 "blue" : 2}}` | a general Map, with keys of any type |
| `#[1 2 3]`, `#{^name "Ada"}` | immutable versions of the two above |
| `(quote (task ^!done "Write docs"))` | a node, kept as data |

In a property map or a node, `^^active` is short for `^active true`, and
`^!active` for `^active false`:

```gene runnable
(let xs [1 2 3])
(xs .push 4)
[xs {^^active ^!archived} #[1 2]]
# [[1 2 3 4] {^^active ^!archived} #[1 2]]
```

`let` fixes the binding, not the value, so the List bound to `xs` can still
grow. An immutable literal cannot: `(#[1 2] .push 3)` fails with
`cannot mutate immutable List`. Collections have a chapter of their own
([Collections and streams](collections.md)).

## Equality

`==` compares structure, and `same?` compares identity. Metadata does not
take part in `==`:

```gene runnable
(let a [1 2])
[(== a [1 2]) (same? a [1 2]) (same? a a) (== 1 1.0)]
# [true false true false]
```

`==` never converts between types, so the Int `1` and the F64 `1.0` differ,
and so do a symbol and a string.

## Printing

`$println` prints its arguments separated by spaces and ends the line.
`$print` does not end the line, and `$eprintln` writes to standard error. All
three return `nil`:

```gene runnable
($println "total:" (+ 2 3))
```

This prints `total: 5`.

## Classifying displayed text

`$output_kind/detect` classifies a piece of text a program is about to show:
`json`, `gene`, `markdown`, or `text`. A viewer uses the answer to decide
whether to highlight code, render a document, or leave the text alone.
Detection reads bytes and never evaluates the text:

```gene runnable
(let found ($output_kind/detect "{\"a\": 1}"))
[found/kind found/confidence]
# ["json" "high"]
```

- `^hint` is an explicit kind from the caller, and it wins. `^path` lets a
  file extension decide, so `(detect text ^path "README.md")` is `markdown`
  with confidence `hint`.
- `^confidence` says how sure the answer is: `high`, `medium`, `low`, or
  `hint`. A `low` answer is usually shown as plain text.
- `^reason` is a short code for tests and debugging.
- `$output_kind/kind_for_path` maps a path's extension,
  `$output_kind/kind_for_fence` maps a fenced block's language, and
  `$output_kind/json_scan` says whether a whole text is JSON (`valid`,
  `partial`, `empty`, `invalid`, or `blank`).
