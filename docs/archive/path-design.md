# Path: design

Status: implemented, except the items marked **deferred** (§12), which
include **persistent writes**. Appendix B records what shipped and where it
differs from the text. Items marked *(proposed)* were details the owner had
not confirmed; §15 lists them.

A Path describes how to reach values inside other values: a key of a Map,
the third item of a List, every child of a Node, every key that matches a
pattern. This document turns today's Path behavior, which grew piece by
piece, into one model: what a segment can be, how many values a Path
yields, and how the four operations (query, create, update, delete) work on
it.

Contents:

1. Summary of decisions
2. Design rationale
3. How it works (diagrams)
4. Vocabulary
5. Segments
6. Traversal protocols: `ListLike` and `MapLike`
7. Query modes: first and all
8. Operations: create, update, set, delete
9. Worked examples
10. The `Path` type and the `$path` namespace
11. Errors
12. Deferred and set aside
13. Prior art
14. Order of work
15. Open details

Appendix A: today's behavior and the defects found while probing
Appendix B: implementation status

---

## 1. Summary of decisions

| Topic | Decision | § |
|---|---|---|
| Syntax | No new reader syntax. Three whole segments gain meaning: `?` and `!` (guards) and `*` (all children). Lists, Ranges, Regexes, and `$path` values are bound first and spliced with `%x`. | 5 |
| Segment kinds | Int, name (Str or Symbol), List of segments, Range, Regex, `*` and the `$path` selectors, Predicate, guards `?` and `!`, messages, callables (generators are plural), nested Paths. | 5.1 |
| Families | Every segment is a **selector** (picks children inside the parent, with locations), a **transform** (computes a new value, no location), or a **guard** (passes the value through or ends the branch). | 4 |
| Str and Symbol | The same segment, compared by text, printed as strings. | 5.2 |
| Str | A single value, a leaf. `.chars`, `.graphemes`, `.bytes` (new Str messages) convert it to a list. | 5.10 |
| Bytes | A single value, a leaf, as today. Bytes are read with `$binary/get`, `$binary/slice`, `$binary/to_list`. | 5.10 |
| `*` | Sugar for `$path/children`: every child of a Node (body), List, Stream, or an instance whose type implements `ListLike`. No generic wildcard. | 5.5 |
| Filtering | `$path/Predicate`, built as `(Predicate f)` with `f : (fn [arg] : Bool)`; combined with `$path/not` and `$path/and`. A guard. | 5.6 |
| Guards | `?` stops quietly on `nil` or a miss. `!` raises `PathMissing` and may occur only before the first plural segment. `?.m` is unchanged. `^strict` is retired. | 5.7 |
| Callables | Any callable that accepts one argument; checked when the Path is built; never given context. Regular functions are singular, `^^generator` functions plural. | 5.8 |
| Dynamic segments | `%k` may be any valid segment and means what the same value means in the constructor. | 5.9 |
| Traversal | Two protocols, `ListLike` and `MapLike`, replace `IndexRead`/`IndexWrite`. A Node implements both, reached qualified. Map gains `.set`; `.put` stays. A Stream is a `ListLike` with size `-1`, consumed as read. | 6 |
| First mode | The first result that completes the whole Path. | 7.1 |
| All mode | A lazy Stream of every result. | 7.2 |
| Writes | The last selector decides the write. `set`/`update` take a value; `set_with`/`update_with` take `(fn [seg v] ...)`. Delete of a missing child is a no-op. Plural in-place writes are best-effort. | 8 |
| Read-only segments | `*`/`$path/children`, `$path/props`, `$path/descendants`, and Predicates are read-only for now. Plural writes go through a Range, a List of segments, or a Regex. | 8.6 |
| Node anatomy | A name always means a prop. `head`, `props`, `body`, `meta` are one-argument functions. New message `.set_head`. | 8.8 |
| Namespace | Filesystem `$path` moves to `$fs/path`. All Path functions live in `$path`: `$path/as_key`, `$path/set`, `$path/update`, `$path/set_with`, `$path/update_with`, `$path/delete`, `$path/Predicate`, ... | 10.2 |
| Deferred | Collection barrier, bare Type/Protocol segments, `PathSelector` protocol, `.paths`, insert, writes through the read-only segments, bulk rewrite over `descendants`. | 12 |

---

## 2. Design rationale

**Paths are data built from values, not a string language.** XPath,
JSONPath, and CSS selectors are strings inside a host, so each one embeds a
small expression language for predicates and functions. A Gene Path is made
of Gene values: a predicate is a Gene function, a key pattern is a Regex, a
slice is a Range. Path itself supplies only the structural parts: positions,
names, children, props, descent, slices, unions, key patterns, guards, and
locations. That keeps the language small and makes every capability
reachable from ordinary code.

**No new syntax beyond three characters.** New capabilities arrive as values
that already fit in a path: a `%x` splice, a constructor argument, or a
`$path` built-in. The reader, formatter, LSP, and web transpiler need
nothing new. The exceptions are single characters that are common and take
no arguments: `?`, `!`, and `*`. The reader already accepts all three as
whole segments; only their meaning is new.

**One model for reading and writing: locations.** A selector does not just
produce a child; it knows where the child lives, `(parent, key-or-index)`.
Writes need exactly that. Splitting segments into selectors, transforms,
and guards answers every write question with one rule: a write needs a
location at its last step, and a persistent write needs one at every step.

**Explicit over implicit.** A Str is not silently a list of characters; you
write `.chars`, `.graphemes`, or `.bytes` and say which unit you mean.
Filtering is a `Predicate`, a distinct type, so a filter is never confused
with a function that transforms. `*` names children; there is no wildcard
that means different things on different containers. A write takes a value
(`set`, `update`) or a function (`set_with`, `update_with`), chosen by the
name rather than by the argument's type, so a function can be stored like
any other value.

**Fail loudly at the right step.** A real absence (a missing key, an index
past the end, a step through `nil`) is a *miss*: the branch ends and the
result is `nil` or the default. A step that can never be right (a name on an
Int, an Int on a Map, `*` on a Str) raises a `Fault` at that step. A typo or
a wrong shape is reported where it happens, not three calls later. `!` makes
a miss an Error where the data must be present.

**One set of well-defined interfaces.** Every container is reached through
two protocols, `ListLike` and `MapLike`. Built-in values implement them
natively; a user type that implements them works with every segment kind,
writes included, with no Path-specific code. `$path/traversal` reports what
a value supports from the same protocols, so there is no second, separate
description to keep in sync.

**Classify segments when the Path is built.** Whether a segment selects,
transforms, or guards, and whether it is singular or plural, is decided from
the segment value alone: its kind, its text, a generator marker, a
`Predicate` type. Arity errors are raised when the Path is built, naming the
segment. A Path can answer `.singular?` and `.selector?` without running.

**Keep the first version simple.** Writes through `*`, `props`,
`descendants`, and Predicates, the collection barrier, insert, `.paths`, and
bare Type segments are deferred. The design for each is kept so they can be
added without changing what ships first.

---

## 3. How it works

### 3.1 Anatomy of a Path

A Path is a root plus a sequence of segments. Each segment is applied to
every value the previous segment produced.

```
  root          segment 1         segment 2           segment 3
                "users"           "*"                 "email"
  data ──────▶  users  ────────▶  users[0] ─────────▶ (miss)
                selector          users[1] ─────────▶ "ada@x.org"
                singular          users[2] ─────────▶ "linus@y.org"
                                  selector, plural    selector, singular

  written:  data/users/*/email      or      (Path "users" "*" "email")
```

### 3.2 Segment families

```
           ┌────────────────────────────────────────────────────────────────┐
 SELECTOR  │ picks children INSIDE the parent; each child has a location    │
           │ Int  name  as_key  List-of-segments  Range  Regex              │
           │ *  $path/children  $path/props  $path/descendants (read-only)  │
           ├────────────────────────────────────────────────────────────────┤
 TRANSFORM │ computes a NEW value from the parent; no location              │
           │ .m  ?.m  message values  callables  generator fns (plural)     │
           ├────────────────────────────────────────────────────────────────┤
 GUARD     │ passes the SAME value through, or ends the branch              │
           │ ?  !  Predicate (read-only)                                    │
           └────────────────────────────────────────────────────────────────┘
```

### 3.3 How a segment value is classified (when the Path is built)

```
segment value
 ├── text "?" or "!" .......................... guard
 ├── a Predicate .............................. guard          (read-only)
 ├── text "*", $path/children, $path/props .... selector, plural (read-only)
 ├── $path/descendants ........................ selector, plural (read-only)
 ├── Int, other text, ($path/as_key x) ........ selector, singular
 ├── List of segments, Range, Regex ........... selector, plural
 ├── text ".m" / "?.m", a message value ....... transform, singular
 ├── a ^^generator function ................... transform, plural
 ├── any other one-argument callable .......... transform, singular
 ├── a Path ................................... selector if all its segments
 │                                              are selectors or guards,
 │                                              else transform
 └── anything else ............................ Fault, naming the segment
```

Str and Symbol are classified by their text, so `"*"` and the symbol `*`
are the same segment.

### 3.4 Evaluation: first and all

A plural segment opens branches. The walk is depth-first, in written order.
A miss ends only its own branch.

```
data/users/*/email          users = [Grace (no email), Ada, Linus]

 data ─ users ─┬─ [0] Grace ─ email ─▶ miss     (branch ends)
               ├─ [1] Ada   ─ email ─▶ "ada@x.org"    ◀── first stops here
               └─ [2] Linus ─ email ─▶ "linus@y.org"

 first (default):  "ada@x.org"      the first result that completes the Path
 .all:             Stream of "ada@x.org", "linus@y.org"   (lazy)
```

A guard sits on a branch like a gate:

```
 value ──▶ [ ? ] ──▶ present: continue        value ──▶ [ ! ] ──▶ present: continue
              └────▶ nil/miss: branch ends              └────▶ nil/miss: raise PathMissing

 value ──▶ [ Predicate ] ──▶ callback true:  same value continues
                     └─────▶ callback false: branch ends
```

### 3.5 Locations and writes

A write splits the Path into a **parent Path** and a **last selector**. The
parent Path is read; the last selector names the slot to write.

```
(set data/users/1/email "ada@new.org")

     parent Path: data/users/1               last selector: "email"
 data ─ users ─ [1] ─────────────────────────▶  [1].email := "ada@new.org"
                 ▲
                 └── in place: only this container is mutated
```

A persistent write rebuilds the root along the locations, sharing every
branch it does not touch. **Persistent writes are deferred (§12)**; this is
the design they will follow:

```
($path/set data /users/1/email "ada@new.org")

 before:
 data ─┬─ users ─┬─ [0] Grace
       │         ├─ [1] Ada   {^email "ada@x.org"}
       │         └─ [2] Linus
       └─ config

 after:
 data' ─┬─ users' ─┬─ [0] Grace                         (shared)
        │          ├─ [1]' Ada  {^email "ada@new.org"}  (new)
        │          └─ [2] Linus                         (shared)
        └─ config                                       (shared)

 data is unchanged; data', users', and [1]' are new.
```

### 3.6 Protocol dispatch

Every container is reached through one of two protocols. A segment never
looks at the concrete type.

```
 Int, Range, List of Ints, *  ──▶  ListLike   get  size  set  insert  delete
                                      ▲
         List  Node(body)  Range  Stream  user types
                                      ▼
 name, Regex, $path/props     ──▶  MapLike    get  size  set  has?  delete  keys
                                      ▲
         Map  HashMap(Str keys)  Node(props)  namespace/module  user types
```

---

## 4. Vocabulary

- **Root**: the value a Path is applied to.
- **Segment**: one element of a Path. This is the word the code already
  uses (`staticLookup(target, segment)`, `Path lookup failed at segment`),
  used everywhere: docs, errors, and API names such as `.segments`. A
  collection's elements stay "items" (List items, body items).
- **Parent (container)**: the value a segment is applied to. For the first
  segment it is the root; after that it is each child the previous segment
  produced.
- **Child**: a value a segment produces from its parent.
- **Location**: a child reached by a selector also carries
  `(parent, key-or-index)`, so it can be written. A child produced by a
  transform has a value but no location.
- **Miss**: a real absence: a missing key, an index out of range, a step
  through `nil`. A miss ends its branch. A stored `nil` is a hit, not a miss.
- **Singular / plural**: a segment is singular when it produces at most one
  child per parent and plural when it can produce more. A Path is singular
  when all its segments are (JSONPath RFC 9535 calls this a "singular
  query").
- **Selector**: a segment that picks children inside the parent, with
  locations.
- **Transform**: a segment that computes a new value from the parent, with
  no location.
- **Guard**: a segment that passes the current value through unchanged or
  ends the branch, keeping the location.
- **Predicate**: a segment type, `$path/Predicate`, that wraps a callback
  `(fn [arg] : Bool)`. As a segment it is a guard: it passes the current
  value downstream when the callback returns `true` and ends the branch when
  it returns `false`. Read-only for now.

---

## 5. Segments

### 5.1 Segment kinds

| Segment | Family | Arity | Notes |
|---|---|---|---|
| Int | selector | singular | List item, Node body item, or `ListLike:get` on any type; negative counts from the end; a `Fault` on Str and Bytes |
| name (Str or Symbol) | selector | singular | Map key, Node prop, HashMap Str key, namespace export, enum variant |
| `($path/as_key x)` | selector | singular | always a key, even when the text looks like a message, a guard, or `*` |
| List of segments | selector | plural | union of its elements, in written order |
| Range | selector | plural | slice of positions |
| Regex | selector | plural | keys that match |
| `*`, `$path/children` | selector | plural | every child; read-only for now |
| `$path/props` | selector | plural | every prop of a Node or instance; read-only for now |
| `$path/descendants` | selector | plural | every descendant; read-only for now |
| Predicate | guard | 0 or 1 | read-only for now |
| `?`, `!` | guard | 0 or 1 | |
| message (`.m`, `?.m`, `P:m`, a held message) | transform | singular | |
| callable | transform | singular; plural for a `^^generator` function | must accept one argument |
| nested Path | selector if all its segments are selectors or guards, else transform | follows the inner Path | a selector-only nested Path stays writable, as a spliced prefix |

### 5.2 Names: Str and Symbol are the same segment

A Symbol segment and a Str segment with the same text are the same segment
everywhere: reading, writing, the meaning of special text, equality,
printing, and serialization. A segment is a name, and a name is its text.

- **The text decides the meaning, never the kind.** Text starting with `.`
  is a message, `?.` an optional message, `?` and `!` are guards, `*` is all
  children, and anything else is a key. `($path/as_key x)` always forces a
  key.
- **Printed as strings.** `(quote /a/b)` prints `(Path "a" "b")`, and a Path
  built from symbols prints the same way. Equality and hashing compare text.
  The VM may keep interned key ids internally for speed (the `staticLookup`
  fast path already does); that is not visible.
- **The constructor interprets text.** `(Path "a" ".size")` is the printed
  form of `/a/.size`, so it round-trips.
- **HashMap: Str keys only.** A name segment on a HashMap looks up the Str
  key with that text. Exact-value lookups (a Symbol key, an Int key) use
  `($path/as_key v)`, which compares with `==`. An Int segment on a HashMap
  is a `Fault`: a HashMap has no positions.
- Typed fields, namespace exports, and enum variants are names already.

For the book: "a symbol never equals a string" stays true for *values* (Map
iteration, `==`). The Path rule is separate: **segments compare by text**.
It belongs in a "Watch out" next to the existing one in `collections.md`.

### 5.3 Int, List of segments, and Range

**Int** reads a position through `ListLike:get`. A negative position counts
from the end and needs a known size. An Int on a Stream raises, whatever its
sign: a Stream is read with `*` or a Range.

**List of segments**: `[0 2]`, `["a" "b"]`, `["id" #"^tag_"]` (plural).
Union in written order. A List belongs to one family: **positional** (Ints and
Ranges) or **named** (Strs, Symbols, Regexes); mixing within a family is free,
mixing families (`[0 "name"]`) raises a `Fault` when the Path is built, even
on a Node. Each position or key is kept at its *first* mention, on reads and
writes alike: elements expand in written order, negatives normalize against
the parent size, and the first occurrence by concrete index or key wins
(never by child value). `[2 0 2 1]` selects 2, 0, 1; `[2 ($range 0 4) 1]`
selects 2, 0, 1, 3. A nested list such as `[0 [1 2]]` raises a `Fault` when
the Path is built. For a literal Path that is the compile step, so the error
aborts the file and no `try` around the expression can catch it; a List built
at run time raises where the Path is built.

Inside `(Path ...)` a List is written literally, and a call or a `%x` inside
it is evaluated: `(Path "xs" [0 ($range 2 5)])`, `(Path "xs" [0 %k])`. A bare
Symbol in that List is a name, not a variable (`[0 k]` is the mixed-family
Fault), so a value is spliced with `%`. Whether a bare Symbol should evaluate,
as one does at the top level of the constructor, is open (§15). In a slash
path a List is bound first and spliced:

```gene
(let ix [0 2])
xs/%ix                       # first of xs/0, xs/2 that exists
((Path "xs" ix) .all data)   # both
```

**Range**: `($range 0 3)`, `($range 0 10 2)` (plural). A slice of positions
on any `ListLike` value with a known size. It follows the slice rules of
JSONPath RFC 9535 §2.3.4: negative bounds count from the end, bounds are
clipped to the size (not an error), a negative step walks in reverse, and a
step of 0 selects nothing.

`$range` takes `^^include_start` (default true) and `^^include_end`
(default false), replacing today's positional fourth argument
(`inclusive`). With negative bounds counting from the end:

```gene
($range 2 -1 ^^include_end)                    # from 2 to the end
($range 0 -1 ^!include_start ^^include_end)    # all but the first
```

On a Stream, a Range reads forward up to its stop bound and leaves the
remainder available on normal completion. Negative bounds raise.

### 5.4 Regex: keys that match a pattern

A Regex segment is a plural selector over keys: on a key:value parent it
selects every entry whose key matches, in entry order. It is the
pattern-shaped counterpart of a name, as a Range is of an Int.

| Parent | Children selected |
|---|---|
| Map | the values whose key matches |
| Node | the prop values whose key matches; never the body |
| HashMap | the values whose Str key matches; other keys are skipped |
| Namespace, module | the exports whose name matches (read-only) |
| List, Str, Bytes, Int, ... | a `Fault`: no keys |

- **Search, the same as `.match`**: `#"b"` matches `"abc"`. Anchor with `^`
  and `$` for a whole-key match. Flags come with the value: `#"db_"i`.
- **Key text**: Symbol keys match by their text.
- **Order**: the container's entry order, so first mode is deterministic.
- **Writes**: update and `set` write every *existing* matching entry; delete
  removes every matching entry; create raises a `Fault`, since a pattern
  names no concrete key.
- **A Regex on a Str parent raises.** Matching a string is the transform
  `($path/match re)`, which yields the Match or a miss. A Regex segment is
  always a selector, whatever the parent.
- **Spelling**: a regex literal cannot be glued into a slash path. Bind it
  and splice it (`config/%db`), or pass it to the constructor.

### 5.5 `*` and the `$path` selectors

**`*` is sugar for `$path/children`.** A segment that is exactly `*`
selects every child. The reader already accepts it (`a/*/b` reads as
`(path a * b)`, `/a/*` as `(Path "a" "*")`); only its meaning changes. A
key literally named `*` now needs `($path/as_key "*")`; no Gene source in the
repository reads one through a path. `a/b*` is still the key `b*`, and
`(* 2 3)` is still multiplication.

```gene
todos/*/done                  # every todo's done
form/*                        # every body item of a Node
word/.chars/*                 # every character of a Str, after converting it
(Path "todos" "*" "done")     # constructor form
```

**Splicing is general.** `/%x` works whenever `x` is defined in scope,
whatever it is: a local, a function, an import, a Range, a Regex, any valid
segment. `$path` provides some of the values one can splice:

| Name | Kind | Yields | Works on |
|---|---|---|---|
| `children` (and `*`) | selector | each child, in order | a Node (body), a List, a Stream, an instance whose type implements `ListLike` |
| `props` | selector | each prop value, in key order | a Node (props), an instance of a user type (props/fields) |
| `descendants` | selector | every descendant, depth-first pre-order | walks every `ListLike` and `MapLike`; Str, Bytes, and scalars are leaves |
| `(head h)` | returns a Predicate | the value if it is a Node whose head is `h` | anything |
| `(not p)`, `(and p q ...)`, `(or p q ...)` | return Predicates | the value if `p` rejects it; if every argument accepts it; if any argument accepts it | anything |
| `(match re)` | transform | the Match of `re` on a Str, else a miss | Str |
| `(exists? path value)` | function, not a segment | true when `path` finds a value in `value`, even a stored `nil` or `false`; always two arguments | anything |

`children` and `*` raise a `Fault` on anything else (a Map, a HashMap, a
Range, a Set, a Str, a scalar). An instance of a user type gets `children`
by implementing `ListLike`; that is the opt-in. `props` raises on anything
but a Node or an instance; a Map's entries are reached by name or by Regex.

On a **Stream**, `*` reads items lazily until the Stream is exhausted and
consumes them: a second `*` over the same Stream finds it empty.

A bound Range is the tool for part of a list:
`(let tail ($range 1 -1 ^^include_end))`, then `todos/%tail/done`.

`descendants` walks in document order (pre-order), like XPath `//` and
JSONPath `..`, through Lists and Maps as well as Nodes, so it works on
parsed JSON as well as on code. `head` is the XPath element-name test for
code-as-data: `(Path $path/descendants ($path/head ($to_sym "fn")))` finds every
`(fn ...)` form, like XPath's `//fn`.

`%` splices exactly one segment, so `a/%$path/children` reads as `%$path`
followed by the key `children`; a qualified name needs an `import` or a
binding. `%(f x)` is a read error, so a value built by a call is bound with
`let` first or passed to the constructor.

**Read-only for now.** `*`, `children`, `props`, `descendants`, and
Predicates (§5.6) support reading only; a write Path containing any of them
raises a `Fault` (§8.6).

### 5.6 Predicate: filtering

Filtering is done by a dedicated type in `$path`:

```gene
# in $path
(type Predicate ^props {^callback (Callable [Any] Bool)})
```

The constructor takes the callback positionally or by name:
`($path/Predicate f)` and `($path/Predicate ^callback f)` are the same. The
positional form needs a constructor on the type, since a type with props is
otherwise built only from named fields.

As a segment, a Predicate is a **guard**: the callback is called with the
current value; when it returns `true`, the same value continues; when it
returns `false`, the branch ends. In first mode the search moves on to the
next branch; in all mode the value is skipped.

```gene
(import $path/[Predicate head not and])
(let done? (Predicate (fn [t] (== t/done true))))
((Path "todos" "*" done? "title") .all data)        # titles of done todos
(let open_urgent? (and (not done?) (Predicate (fn [t] (== t/urgent true)))))
(Path $path/descendants (head ($to_sym "fn")))      # every (fn ...) form
```

- **A type, not a plain function.** A plain one-argument function is a
  transform: it maps the value to a new one. A Predicate never changes the
  value. Marking the role by type lets the Path builder classify the
  segment from the value alone.
- **The result must be a Bool**, not a truthy value. A `(Callable [Any]
  Bool)` field already enforces this when the callback runs (probed: a
  callback returning `5` raises `Callable result expected Bool, got Int`).
  So write `(== t/done true)`, not `t/done`: a missing `done` is `nil`,
  which is not a Bool. A Path used as the callback returns the value it
  finds, so it works only where that value is a Bool. To test existence,
  call `$path/exists?` inside the callback.
- **Arity is checked at construction.** The plain field type does not check
  it (probed: a stand-in type accepts `(fn [a b] true)`), so
  `$path/Predicate` checks that the callback accepts exactly one argument.
- **Combinators**: `$path/not`, `$path/and`, and `$path/or` return Predicates; `$path/and`
  stops at the first false. `$path/or` stops at the first true.
- **Type tests**: `(Predicate (fn [x] (match x when (Button) true else
  false)))`; the `match` type pattern works today.
- A Predicate after a singular step tests that one value. To filter
  elements, put a plural selector before it (`*`, a Range, a Regex).
- A Predicate could later be accepted by list operations such as `$filter`;
  living in `$path` does not prevent that.

### 5.7 Guards: `?` and `!`

| Segment | value present (not `nil`) | value `nil` or a miss |
|---|---|---|
| `?` | passes it through | ends the branch; the result is a miss (`^default`, else `nil`) |
| `!` | passes it through | raises `PathMissing` (an Error) |

```gene
user/?/.name           # the same as user/?.name, which stays
user/profile/?/%fmt    # a guard before a callable, which ?. cannot do
config/db/!/host       # raise if config/db is nil or missing
x/!                    # a non-nil assertion on a variable
```

- **`?.m` is unchanged.** `x/?.m` keeps working and means the same as
  `x/?/.m`. The send forms `(x ?.m args)`, `(?.m)`, and `(super ?.m)` are
  untouched. `?` adds what `?.` cannot do: guard a callable, a call stage,
  or a nested Path. `!` adds the hard form.
- **Absent** means a miss or a stored `nil`. `false`, `0`, and `""` are
  present, as they are for `??`.
- **Where `?` matters.** A name or index read through `nil` is already a
  miss, so `a/?/b` means the same as `a/b`. `?` matters before a segment
  that would act on `nil` (a message, a callable, a nested Path), and in
  plural paths, where it drops absent branches: in all mode,
  `/users/*/email/?` yields only present emails, while the plain Path keeps
  stored `nil`s.
- **`!` raises `PathMissing`, an Error**, carrying `^path`, `^at` (the
  position of the `!`), and `^found` (`nil` or missing). It is an Error,
  not a Fault, because the usual case is outside data (JSON, config) that a
  caller wants to handle. `!` raises even when `^default` is set.
- **`!` may not follow a plural segment.** It asserts that one value is
  present, not that some or every branch matches. `data/users/!/*/email`
  requires `users` to exist and be non-`nil`; an empty List is fine.
  `data/users/*/email/!` is invalid. Use `data/users/*/email/?` to skip
  missing or `nil` emails.
  - Plurality follows the segment kind (§3.3), not the number of matches.
    Even a one-element List of alternatives or an empty Range is plural.
  - The rule applies across messages, nested Paths, `.append` and `.concat`.
    A `?` does not reset it. Literal violations fail at compile time;
    computed violations raise a `Fault` when the Path is built, before traversal.
- **`^strict` is retired.** Use `!` on the singular part of the Path.
- **In writes**, a guard keeps the location. The same ordering rule applies:
  - a `?` in the parent part makes the write conditional: if the parent is
    absent, the write does nothing and returns `nil`:
    `(set session/?/user/last_seen now)`;
  - a guard after the last selector tests the current value first:
    `(set a/b/! v)` writes only over a present, non-`nil` value and raises
    otherwise; `(set a/b/? v)` writes only over a present, non-`nil` value
    and otherwise does nothing.
- **Spelling**: guards must be whole segments. `ok?` and `empty?` are names,
  and `!` ends names too (`(name! ...)` invokes a fexpr), so `a/b?` is never
  a guard. A key literally named `?` or `!` needs `($path/as_key "?")`.

Not adopted: making every step strict and marking optional steps with `?`.
That would change most existing reads (an omitted optional field, `p/age`,
reads `nil` today).

### 5.8 Messages, callables, and generators

**Messages.** `.m`, `?.m`, `.P:m`, and held message values (`P:m`) send a
zero-argument message to the current value. They are singular transforms.

**Callables.** Any callable is a segment if it can be called with exactly
one positional argument: at most one required positional parameter, at
least one positional slot (required, optional, or rest), and no required
named parameter. It is called with the current value; its result is the
child.

| Signature | Segment? |
|---|---|
| `[x]`, `[x y = 10]`, `[x = 5]`, `[xs...]`, `[x ^k = 1]` | yes (`y` keeps its default) |
| `[x y]`, `[]`, `[x ^k]` | no |

This covers functions and closures, partial applications such as
`(-> + 1)`, native functions, FFI callables, message values, nested Paths,
call stages such as `($filter f)` and `($map /n)` (the `call_stage` node
becomes one instance of this rule), and the anatomy functions `$head`,
`$props`, `$body`, `$meta` (§8.8). Bare Types and Protocols (deferred) and
fexprs are not callable segments.

- **Checked when the Path is built.** The constructor, the literal compiler,
  and `%f` splicing check the rule and raise a `Fault` that names the
  segment: `Path segment 2 ((fn)) must accept one argument`. One shared `acceptsOneArgument` replaces the two copies of
  this test today (`replReceiverOnly` and `nativeAcceptsOnePositional`) and
  serves Path building, completion, and the type checker. In the web
  profile, a segment of type `(Callable [T] U)` must accept the current
  value's type, and `U` flows on.
- **Exactly one argument, never context.** A segment is never passed the
  key or the parent. Extra arguments would silently change any callable
  whose second optional parameter means something else.
- **Results.** A returned `nil` is a value, not a miss; the next selector
  reads through it as a miss, and `?` or `!` can guard it. Only built-ins
  such as `($path/match re)` return a real miss. A List or Stream returned
  by a regular function is one value; follow it with `*` to fan it out.
- **Effects.** In first mode a callable may never run for later branches,
  and an all-mode Stream runs it as items are pulled. Reads should not rely
  on a segment's side effects.

**Generator functions are plural.** A function marked `^^generator` is a
plural transform: each value it yields is a separate child.

```gene
(fn ^^generator words [line] (for w in ($str/split line " ") (yield w)))
((Path "lines" "*" words) .all doc)     # every word of every line
```

- Classified by declaration (`proto.isGenerator`), so `.singular?` stays
  decidable from the segments alone. A regular function that returns a
  Stream stays singular.
- Lazy: first mode stops at the first yielded value that completes the
  Path, then closes the Stream, which runs its cleanup; an infinite
  generator is safe in first mode and under `$take`.
- Yielded values have no locations. Reading through works; an in-place
  write after a generator lands in each yielded value (useful when they are
  live containers, lost when they are copies); persistent writes reject it.
- Native callables carry no generator marker, so they are singular.

### 5.9 Dynamic segments: `%k` is any segment

`%k` may evaluate to any valid segment, and it means what the same value
means as a constructor argument:

| `k` evaluates to | Segment |
|---|---|
| Int | position |
| Str or Symbol | by text: `.m` message, `?.m` optional message, `?`/`!` guard, `*` children, else key |
| List | list of segments |
| Range, Regex | Range, Regex |
| a Predicate | guard |
| `$path/children`, `props`, `descendants` | that selector |
| a callable | callable segment (arity checked) |
| a Path | nested Path |
| `($path/as_key x)` | key `x` |
| anything else | a `Fault` naming the segment |

When the compiler knows a segment's kind (a literal, or a `%k` whose type is
known), it emits the specialized code for that kind, as today's fast paths
do for Int and Symbol. Otherwise it emits a generic dispatch that classifies
the value at run time. A Path value built from dynamic segments classifies
each one once, when it is built.

Data can therefore change a segment's meaning: with `(let k ".size")`,
`d/a/%k` sends `.size`. A program that builds segments from untrusted names
wraps them: `(let kk ($path/as_key k))` then `d/a/%kk`, or
`(Path "a" ($path/as_key k))`.

### 5.10 Str and Bytes

**A Str is a single value.** Every segment that selects inside a container
(Int, Range, List of segments, name, Regex, `*`, `props`) raises a `Fault`
on a Str. To treat it as a list, convert it explicitly:

```gene
d/s/.chars/1         # 'é' for "héllo": code points, as Chars
d/s/.graphemes/0     # "h": the first grapheme cluster, as a Str
d/s/.bytes/0         # 104: the first UTF-8 byte, as an Int
```

- A mistake fails loudly: when a value that should be a List turns out to
  be a Str, `x/0` raises instead of returning its first character.
- The unit is explicit: code points, grapheme clusters, or UTF-8 bytes.
- The cost is visible: indexing UTF-8 by code point is O(n), and `.chars`
  shows that a List is built.
- Strings are leaves for `descendants`, and a Str is replaced whole:
  `(set d/s "jello")`.
- This matches XPath and JSONPath, which treat strings as atomic.

`.chars`, `.graphemes`, and `.bytes` are new messages on Str, thin wrappers
over the existing global functions `$chars`, `$graphemes`, and `$bytes`.
`$bytes` already returns a List of Ints rather than a Bytes value (probed:
`($bytes "hé")` is `[104 195 169]`), so `s/.bytes/0` works without Bytes
being a container. Retiring the global functions is later work, outside
this design. The error `Str cannot be indexed through a path` gains a hint:
`; to read characters write s/.chars/1`.

**Bytes is a leaf too.** Reading individual bytes through a Path is rare, so
Bytes behaves like Str. Every selecting segment raises a `Fault`,
`descendants` stops at it, and a Bytes value is replaced whole. This is
today's behavior (probed: `b/0` raises `Bytes cannot be indexed through a
path`), so nothing changes except a hint added to the error: `; use
$binary/get, $binary/slice, or $binary/to_list`. Byte access stays in the
`$binary` namespace, which already works today:

```gene
(let b ($binary/from_str "hé"))   # #B16#68c3a9
($binary/get b 0)                 # 104
($binary/slice b 0 2)             # #B16#68c3
($binary/to_list b)               # [104 195 169]
```

Bytes does not implement `ListLike`. If byte-level Path access proves
common later, implementing `ListLike` for Bytes (read-only) adds it with no
Path-specific code.

---

## 6. Traversal protocols: `ListLike` and `MapLike`

A value's traversal capabilities come from the protocols it implements.
There are two:

| Protocol | Messages | Capability |
|---|---|---|
| `ListLike` | `get [i : Int]`, `size`, `set [i : Int  v]`, `insert [i : Int  v]`, `delete [i : Int]` | read, write, insert, and delete by position; `size` is `-1` when unknown |
| `MapLike` | `get [k : Str]`, `size`, `set [k : Str  v]`, `has? [k : Str]`, `delete [k : Str]`, `keys` | read, write, test, delete, and list by name |

Paths, the list family, and `$path/traversal` read these protocols, so a
user type that implements one works with every matching segment kind,
including writes, with no Path-specific code.

**How segments use them:**

| Segment or operation | Uses |
|---|---|
| Int | `ListLike:get`; `ListLike:set` to write; a negative position needs `size` |
| Range, List of Ints | `ListLike:get`; clipping needs `size`; on a Stream a Range reads forward and a List of Ints raises |
| name, List of names | `MapLike:get`; `set` and `delete` to write; create also uses `has?` |
| Regex, `$path/props` | `MapLike:keys`, then `get` |
| `*`, `$path/children` | `ListLike:get 0, 1, ...` up to `size`, or until exhausted when `size` is `-1` |
| `$path/descendants` | both |
| delete by position | `ListLike:delete` |
| insert (deferred as a Path operation) | `ListLike:insert` |

**Built-in values:**

| Value | `ListLike` | `MapLike` | `size` |
|---|---|---|---|
| List | yes | | count |
| Node | yes (body) | yes (props) | both, reached qualified |
| Map | | yes | count |
| HashMap | | yes (Str keys) | count |
| Range | yes; writes raise | | count |
| Stream | yes; writes raise | | `-1` |
| Namespace, module | | yes; `set` and `delete` raise | count |
| Set | | | not reached by segments; use `$filter`, `$into` |
| Str, Bytes, scalars | | | singular (leaves) |

Read-only values implement the writing messages by raising, so one protocol
covers mutable and immutable containers.

**Node** implements both protocols: its body through `ListLike`, its props
through `MapLike`. The messages share names (`get`, `size`, `set`,
`delete`), so on a Node they are reached only qualified, and they mean
different things: `(node .ListLike:size)` counts body items,
`(node .MapLike:size)` counts props. There is no bare `(node .get x)` or
`(node .size)`. Paths are unaffected: an Int uses `ListLike`, a name uses
`MapLike`. Values that implement only one protocol keep bare sends:
`([1 2] .size)` is `2`.

**Stream** is a lazy list of unknown size; `size` returns `-1`.

- Reads consume; nothing is buffered. An Int raises, whatever its sign:
  `Stream cannot be indexed through a path; to index each item write
  ($map stream /1)`.
- A Range reads forward up to its stop bound and leaves the rest available;
  negative bounds raise.
- `*` reads to the end, consuming the Stream.
- `set`, `insert`, and `delete` raise.

**`$path/traversal`** reports what a value supports, derived from the
protocols:

```gene
($path/traversal [1 2 3])     # {^^list ^!map ^list_size 3}
($path/traversal some_stream) # {^^list ^!map ^list_size -1}
($path/traversal {^a 1})      # {^!list ^^map ^map_size 1}
($path/traversal a_node)      # {^^list ^^map ^list_size 2 ^map_size 1}
```

`^list` and `^map` say which views the value has. `^list_size` and
`^map_size` appear only for a view it has, and are `-1` when unknown. A Node
has both, with one size each.

**Migration.** `IndexRead` (`size`, `at`) and `IndexWrite` (`put_at`) exist
today and Paths already use them (probed: a user type implementing `size`
and `at` gives `g/1`, `d/g/-1`, and `nil` past the end). `ListLike` replaces
both: `at` becomes `get`, `put_at` becomes `set`; existing impls move over.
Map gains `.set`, matching `MapLike`; `.put` stays (Appendix B).

---

## 7. Query modes: first and all

### 7.1 First (default)

`(p data)` returns **the first result that completes the whole Path**, in
written order: depth-first, left to right through each plural segment
(§3.4). It is lazy: once one value completes the Path, nothing else is
evaluated.

- A miss drops only its own branch; the search continues with the next.
- No result gives `^default`, or `nil` if none is set. To test whether a
  plural Path found a result, use `.has?` (§10.1), not a trailing `!`.
- A singular Path keeps today's fast path: no Stream, no allocation.

### 7.2 All

`(p .all data)` yields every result as a **Stream**, in written order.
Misses are dropped; stored `nil`s are kept (end the Path with `?` to drop
them too). A Stream is lazy (`$take 3` stops the walk early), composes with
`=>`, `$into`, and `$filter`, and does not hang on an infinite source. A
singular Path yields 0 or 1 values.

```gene
(p data)                   # first
(p .first data)            # the same, explicit
(p .all data)              # Stream
($into (p .all data) [])   # List
```

A lazy Stream over mutable data is live: do not mutate the data while
pulling from it.

---

## 8. Operations: create, update, set, delete

Every write splits the Path into a **parent Path** (all segments but the
last selector and any trailing guard) and a **last selector** (§3.5).

- **The parent must exist.** A parent that is a miss raises `PathMissing`,
  unless a `?` in the parent part makes the write a no-op. A parent of the
  wrong kind raises the same `Fault` a read would. A plural parent selector
  (a Range, a Regex) that selects nothing writes nothing and returns `[]`.
- **In place**, the last selector must be a selector; earlier segments may
  be anything, since only the final parent is mutated.
- **Persistent** (deferred, §12), every segment must be a selector or a guard, since the
  copy is rebuilt along the locations.
- In both, no segment may be one of the read-only kinds (§8.6).

### 8.1 Create

- A Regex anywhere in the Path, including a List of parent selectors, raises
  a `Fault` before any mutation.
- The last selector must be a name or a List of names. Create works on
  key:value containers:
  Map entries, Node props, instance fields.
- The key must be absent. If it is present, even holding `nil`, create
  raises `PathExists`.
- On a typed Node, only a declared, absent field can be created; an
  undeclared name is the same `Fault` as a read typo.
- Returns the stored value.

Appending to a List is *insert*, a separate operation, deferred.
`ListLike:insert` already exists, so it needs no new protocol.

### 8.2 Update

- Last selector: an Int, a name, or a plural selector (a Range, a List of
  segments, a Regex). On a List or a Node body, an Int must be in range
  (negative allowed).
- The child must exist: a present key (a stored `nil` counts) or an index in
  range. Otherwise update raises `PathMissing`. Every explicitly named key or
  position must exist; a Regex that matches nothing is fine and writes nothing
  (the result is `[]`). A plural update is best-effort (§8.6):
  `((Path ["a" "zz"]) .update m 5)` writes `a`, then raises for `zz`.
- It takes the new value; `update_with` (§8.4) computes it from the old one.
- On a typed Node, the new value goes through the field's boundary check.
- Returns the new value.

### 8.3 Set (create or update)

`(set a/b v)` and `$path/set` (today `$assoc_in`) update the child if it
exists, else create it if the last selector is a name; an Int out of range
raises. Through a plural selector it creates explicitly named keys that are
absent and writes a Regex only over the keys that already match. Create and
update are its strict halves; `set_with` (§8.4) is its
computed form.

### 8.4 Computing the new value: `update_with` and `set_with`

`update` and `set` take the new value itself and never call it, so a
function is stored like any other value. To compute the new value from the
old one, use the `_with` forms, which always call:

| | value given | value computed by `f` |
|---|---|---|
| strict: the child must exist | `$path/update`, `.update` | `$path/update_with`, `.update_with` |
| upsert: create or update | `$path/set`, `.set`, `(set p v)` | `$path/set_with`, `.set_with` |

```gene
($path/update_with root p (fn [seg v] new_value))   # persistent (deferred, §12): returns the new root
(p .set_with root (fn [seg v] new_value))           # in place: returns the value written
```

The in-place messages ship; the `$path/` forms are deferred with persistent
writes and will follow the same rules.

**The callback** is `(fn [seg v] ...)` and returns the value to store.

- **Exactly two arguments.** Arity is checked before any location is
  written, so a wrong callback cannot leave a best-effort plural write half
  done. A callback that needs only `v` names the first parameter `_`.
- **`seg` is the concrete segment of the location being written**: the key
  as a Str for a name, or the position as a non-negative Int for an index
  (negatives already resolved). On a singular last selector it repeats what
  the Path says. It matters on a plural last selector (a Range, a List of
  segments, a Regex), where `f` runs once per location, in path order, and
  needs to know which one it is writing.
- **`v` is the current value.** In `set_with`, a missing child passes `nil`,
  and the callback handles it: `(fn [_ n] (if (== n nil) 1 else (+ n 1)))`.
  A missing key and a stored `nil` look the same. Code that must tell them
  apart uses `update_with` and `create`, or tests `$path/exists?` first.
  `^default` is deferred (§12).
- **The result is written like any value**: on a typed Node it goes through
  the field's boundary check.
- **No other context**, the same rule as callable segments (§5.8).

Where `set` cannot create, `set_with` cannot either: an Int out of range
raises, and a Regex writes only the entries that already match. Plural
writes follow §8.6: best-effort in place, all-or-nothing persistent.

```gene
(let bump (fn [_ n] (if (== n nil) 1 else (+ n 1))))
($path/set_with stats /visits/home bump)           # 1 on the first call, then 2, 3, ...
```

Not adopted:

- **One argument that is a value or a function** (an earlier draft, and the
  usual Lisp `update`). A function could then never be stored as a value.
- **Accepting one or two parameters by arity.** That gives two callback
  shapes; one shape with `_` is simpler.
- **A named argument, `(p .update data ^with f)`.** It hides the difference
  in an option instead of the name.

When persistent writes ship, `$update_in` moves onto `$path/set_with`; until
then it keeps today's one-argument behavior. It is already an upsert whose one-argument callback gets
`nil` for a missing child (probed: `($update_in {^a {}} /a/b f)` writes
`b`). Its alias will therefore map to `$path/set_with`, wrapping `f`
as `(fn [_ v] (f v))`. The book's
`($update_in v /a/b (fn [x] (+ x 10)))` becomes
`($path/set_with v /a/b (fn [_ x] (+ x 10)))`.

### 8.5 Delete

- Last selector: an Int, a Range, a List of segments, a name, or a Regex.
- Positions are removed through `ListLike:delete`; later items shift down.
  Delete follows the same traversal order as every other operation: there is
  no automatic descending sort. Removals apply immediately in path order,
  each re-bounds-checked against the list as the last removal left it.
- A final Range, or a final List with more than one position, raises a
  `Fault` unless the call passes `^^allow_shift`. A single position, named
  lists, and positions in a non-final selector need no option. With the
  option, `[0 1]` removes old items 0 and 2 (position 1 of what is left) and
  `[1 0]` removes the first two.
- With `^^allow_shift` the caller orders positions descending, or supplies a
  reversed Range. Index shifting and mutation through shared containers are
  known limitations: no global mutation planning, no alias tracking; the
  current bounds are checked before each removal.
- Names and Regex matches are removed through `MapLike:delete`. A Node
  supports both selector families in separate Lists.
- **A missing child is a no-op.**
- On a typed Node, removing a required field or a fixed positional body
  item fails validation; removing an optional field is fine.
- Returns the removed value for a singular last selector, or a List of
  removed values in path order for a plural one. A position or key that was
  absent contributes `nil`: `((Path [3 9 0]) .delete [10 20 30 40]
  ^^allow_shift)` answers `[40 nil 10]`.

### 8.6 Plural writes and read-only segments

The middle of a write Path may be plural, which writes every matching
location. The plural segment must be an ordinary selector: a Range, a List
of segments, or a Regex.

**`*`, `$path/children`, `$path/props`, `$path/descendants`, and Predicates
are read-only for now.** A write Path that contains any of them raises a
`Fault`, in place and persistent alike.

```gene
(set todos/*/done true)                  # Fault: writes through * are not supported yet
(let every ($range 0 -1 ^^include_end))
(set todos/%every/done true)             # fine: a Range is an ordinary selector
```

- **In place: best-effort.** The write applies to each location in order.
  A failure part-way raises and leaves the earlier writes in place. It is
  not atomic and does not validate every location first.
- **Persistent: all-or-nothing by construction.** The new root is rebuilt
  along each location; a failure raises and returns no new root.
- Returns a List of the per-location results.

The design for adding writes through the read-only segments later:
`children` and `props` select inside the container itself (on a Node they
are equivalent to `($range 0 -1 ^^include_end)` over the body and to `#""`
over the props), so each child could keep the container as its location; a
Predicate passes its value through unchanged, so it could keep the location
too; `descendants` would need a native selector that reports each value's
location in its own parent. With that, the bulk rewrite over a descent can
be added (§12): bottom-up, children before their parent, without revisiting
a replacement:

```gene
($path/update_with module (Path $path/descendants ($path/head old_fn)) rewrite)   # later
```

### 8.7 In place and persistent

| | in place (mutates) | persistent (new root; deferred, §12) |
|---|---|---|
| spelling | `(set p v)` and the Path messages `.create`, `.update`, `.set`, `.update_with`, `.set_with`, `.delete` | `$path/set`, `$path/update`, `$path/set_with`, `$path/update_with`, `$path/delete` |
| segments before the last selector | anything except read-only kinds | selectors and guards, except read-only kinds |
| frozen root or containers | raises `cannot mutate immutable ...` | works |
| plural failure | best-effort | no new root |
| returns | the value written or removed | the new root |

> **Watch out (for the book, once persistent writes ship):** `$path/set` returns a new root and leaves
> its input alone, while the `set` special form, `(set a/b v)`, mutates in
> place. Same word, opposite effect; the `$path/` prefix is the signal.

An in-place write may pass through transforms before its last selector, and
the write lands in whatever the transform returned. A live object works; a
copy makes the write vanish silently (probed: `n/.body` returns a copy, so
`(set n/.body/0 x)` changes nothing). A debug-mode check that the final
parent is reachable from the root would catch this.

### 8.8 Node anatomy

A **name always reads and writes a prop**, in every operation. `head`,
`props`, `body`, and `meta` are reached through one-argument functions:
`$head`, `$props`, `$body`, `$meta` (and the messages `.head`, `.body`),
which are transforms.

- Read: `task/.body`, `task/%body` (after `(import $body)`), or
  `(Path "task" $body)`.
- Write body items through Int segments on the Node itself, `(set task/0 x)`,
  `($path/set task /0 x)`; write props through names.
- Replace the head with a new Node message, `(node .set_head x)`. It changes
  the node in place, and only on a plain Node with a plain head. A typed
  record keeps its type for life, and a Type on either side raises a
  `Fault`; to convert, build a fresh value through the destination
  constructor. Replacing the meta is not a Path operation.
- When persistent writes ship (§12), `$path/set`, `$path/update`, and
  `$path/delete` will not treat `/head`,
  `/props`, `/body`, or `/meta` as anatomy. The two spec tests that use
  `($assoc_in ... /head T)` (`tests/spec_runner.nim` lines 4903 and 5074)
  will move to `.set_head`, on a copy where they relied on the input staying
  unchanged.

---

## 9. Worked examples

These examples use the design. Queries and in-place writes run today; the
`$path/` persistent forms are deferred (§12) and marked as such. Each code
block starts
from this `data`; the in-place writes in one block do not carry into the
next.

```gene
(let data
  {^users  [{^name "Grace" ^roles []}
            {^name "Ada"   ^email "ada@x.org"   ^roles ["admin"]}
            {^name "Linus" ^email "linus@y.org" ^roles ["dev"]}]
   ^config {^db_host "db.local" ^db_port 5432 ^name "app"}})

(import $path/[Predicate not])
(let admin? (Predicate (fn [u] ($contains? u/roles "admin"))))
(let db #"^db_")
(let every ($range 0 -1 ^^include_end))
```

### 9.1 Query: one value (first mode)

```gene
data/users/1/name                 # => "Ada"
data/users/-1/name                # => "Linus"      (negative counts from the end)
data/users/0/email                # => nil          (a miss: Grace has no email)
data/users/*/email                # => "ada@x.org"  (the first result that completes;
                                  #     Grace's branch misses and is skipped)
data/users/*/%admin?/name         # => "Ada"        (a Predicate guard)
data/config/%db                   # => "db.local"   (the first key matching ^db_)
((Path "users" 0 "email" ^default "none") data)   # => "none"
data/users/0/email/!              # raises PathMissing ^at 3 ^found missing
data/users/9/?/.size              # => nil          (? stops before the message)
data/users/1/roles/.size          # => 1            (a message transform)
```

### 9.2 Query: all values (all mode)

```gene
($into ((Path "users" "*" "email") .all data) [])
# => ["ada@x.org" "linus@y.org"]           misses dropped

($into ((Path "users" "*" (not admin?) "name") .all data) [])
# => ["Grace" "Linus"]

($into ((Path "config" db) .all data) [])
# => ["db.local" 5432]                      every value whose key matches

($into ((Path "users" ($range 0 2) "name") .all data) [])
# => ["Grace" "Ada"]

(((Path "users" "*" "roles" "*") .all data) -> $take 1 -> $into [])
# => ["admin"]                              lazy: stops after one

(let module (quote (do (fn a [] 1) (if ok (fn b [] 2)))))
($into ((Path $path/descendants ($path/head ($to_sym "fn"))) .all module) [])
# => [(fn a [] 1) (fn b [] 2)]              document order
```

### 9.3 Update and upsert

```gene
# in place
(set data/users/1/email "ada@new.org")             # set: updates the existing key
(set data/users/0/email "grace@x.org")             # set: creates the missing key
(/users/2/email .update data "linus@z.org")        # strict update
(/users/0/phone .update data "555")                # raises PathMissing: no such key
(/users/1/email .create data "a@b.c")              # raises PathExists
(set data/users/0/phone/! "555")                   # raises PathMissing: guard after the last selector
(set session/?/user/last_seen now)                 # no-op when session is nil

# computed from the old value: update_with (strict) and set_with (upsert)
(let bump (fn [_ n] (if (== n nil) 1 else (+ n 1))))
(/users/0/logins .set_with data bump)              # => 1   (missing: bump gets nil)
(/users/0/logins .set_with data bump)              # => 2
(/users/0/logins .update_with data bump)           # => 3
(/users/1/logins .update_with data bump)           # raises PathMissing: no such key
(let mask (fn [k v] (if (== k "db_port") v else "***")))
((Path "config" db) .update_with data mask)        # => ["***" 5432]   seg is "db_host", then "db_port"
(let fn_slot (fn [x] x))
(set data/config/handler fn_slot)                  # stores the function; set never calls it

# plural, through an ordinary selector
(set data/users/%every/active true)                # every user gets ^active true
(set data/config/%db "redacted")                   # every db_ key, best-effort

# persistent (deferred, §12): data is left unchanged
(let data2 ($path/update_with data /users/1/name (fn [_ v] ($str/upper v))))
data2/users/1/name                                 # => "ADA"
data/users/1/name                                  # => "Ada"
(let data3 ($path/set data /config/name "app2"))

# not supported yet
(set data/users/*/active true)                     # Fault: writes through * are read-only for now
```

### 9.4 Delete

```gene
# persistent (deferred, §12)
(let d1 ($path/delete data /users/0))
d1/users/0/name                                    # => "Ada"        (later items shift down)

(let d2 ($path/delete data (Path "config" db)))
d2/config                                          # => {^name "app"}

(let d3 ($path/delete data (Path "users" ($range 0 2))))   # the shift rule of §8.5 would apply here too
($into ((Path "users" "*" "name") .all d3) [])     # => ["Linus"]

(let d4 ($path/delete data /users/0/phone))        # a missing child: a no-op
(== d4 data)                                       # => true         (nothing removed)

# in place
(/users/0 .delete data)                            # => {^name "Grace" ^roles []}  (the removed value)
(let firsts [0 1])
((Path "users" firsts) .delete data)               # a Fault: several positions shift each other
((Path "users" firsts) .delete data ^^allow_shift)  # removes old items 0 and 2
```

---

## 10. The `Path` type and the `$path` namespace

### 10.1 `Path` as a real type

`Path` becomes a built-in type with messages instead of a node head symbol;
`gPathType` already exists.

- **Construction**: `(Path segment...)` with `^default`. `/a/b` and
  `data/a/b` are unchanged.
- **Operations**: `.first`, `.all`, `.has?` (true when first finds a value,
  ignoring `^default`), and the in-place writes `.create`, `.update`,
  `.set`, `.update_with`, `.set_with`, `.delete`.
- **Algebra**: `.segments`, `.size`, `.parent` (all segments but the last),
  `.last`, `.append segment...`, `.concat other`, `.singular?`, and
  `.selector?` (every segment is a selector or a guard and none is a
  read-only kind, so the Path can be written persistently).
- **Equality, hashing, printing**: name segments by text, printed as
  strings.
- **Serialization** (`pathIsSerializableData` in `stdlib.nim`) extends to
  List, Range, Regex, and guard segments and to the `$path` built-ins (each
  serializes as its name). Other callable segments, which may carry
  behavior, stay non-serializable.

### 10.2 The `$path` namespace

The filesystem functions now in `$path` (`join`, `normalize`, `parent`,
`name`, `extension`, `relative`, `PathError`) move to `$fs/path`, which is
free today (`$fs` holds only `read_text_async` and `write_text_async`). The
move touches about 660 `$path/` uses in the repository. `PathError` keeps its
name: it is the filesystem error, read as `$fs/path/PathError`.

Every function whose subject is a Path then lives in `$path`:

| Today | In `$path` |
|---|---|
| `($key ".x")` | `($path/as_key ".x")` |
| `$assoc_in` | `$path/set` |
| `$update_in` | `$path/set_with`; the callback gains a leading `seg` argument (§8.4) |
| `$dissoc_in` | `$path/delete` |
| none | `$path/update`, `$path/update_with` (strict: the child must exist) |
| none | `$path/children`, `props`, `descendants` |
| none | `$path/Predicate`, `head`, `not`, `and`, `or` |
| none | `$path/match`, `exists?`, `traversal` |

`$key` stays beside `$path/as_key`. The rows for `$assoc_in`, `$update_in`,
`$dissoc_in`, `$path/update`, and `$path/update_with` are the persistent forms
(deferred, §12): those three globals keep their names and today's behavior
until they ship, and then become deprecated aliases for one migration step.
What does not move: `Path` itself (a type, like `List`), the messages on
Path values, and general collection functions that merely accept a Path as
a callback (`($map xs /name)`, `$order/sort_by`).

---

## 11. Errors

Following AGENTS.md ("Raise typed errors in libraries"):

| Error | Branch | When |
|---|---|---|
| `PathMissing` | Error | a `!` guard on `nil` or a miss; an update target absent; the parent of a write absent |
| `PathExists` | Error | create on a present key |
| wrong-shape Faults | Fault | a name on an Int; an Int on a Map; an undeclared field; `*` or an Int on a Str; a Regex on a Str; a negative position on a Stream; a transform as the last segment of a write; a non-selector in a persistent write; a read-only segment in a write; a callable that does not accept one argument; a nested List of segments; a List that mixes positions with names; a Regex in a create; a delete through a final Range or several positions without `^^allow_shift`; an unsupported or deferred segment kind |

`PathMissing` carries `^path` (the whole Path), `^at` (the 0-based index of
the failing segment in `.segments`), and `^found` (`"nil"` or `"missing"`).
Messages count segments from 1, so `^at 3` prints as "segment 4". `PathExists`
carries `^path` and `^key`.

---

## 12. Deferred and set aside

**Deferred** (revisit later):

- **The collection barrier**: an explicit collection segment that gathers a
  plural stream into one parent, XPath's `(//a)[1]` versus `//a[1]`:
  `(Path "users" "*" "age" [] ($reduce +))`. To settle: `[]` collides with an
  empty List of segments (options: a dedicated `$path/collect`, `($into [])`
  as a barrier after a plural segment, or literal-only `[]`); which
  collections count (probably what `$into` accepts); and stating that
  without a barrier a transform after a plural segment applies per child.
- **Writes through `*`, `children`, `props`, `descendants`, and
  Predicates**, and with them the bottom-up bulk rewrite over `descendants`
  (§8.6).
- **A bare Type or Protocol as a segment.** Until decided it raises.
  Filtering by type is covered by a Predicate.
- **The `PathSelector` protocol** for custom plural selectors. Most of its
  use is covered by `ListLike`/`MapLike` (with locations) and generator
  functions (without).
- **`.paths`**: the concrete singular locations of every result.
- **Insert and append** as Path operations.
- **Persistent writes** (§3.5, §8.7): `$path/set`, `$path/update`,
  `$path/set_with`, `$path/update_with`, `$path/delete`, the migration of
  `$assoc_in`/`$update_in`/`$dissoc_in` onto them, delete of List elements
  through `$dissoc_in`, and removing the head/props/body/meta anatomy
  special case from those three functions (Appendix A defects 3 and 4; the
  two spec tests move to `.set_head` then), and whether `$path/delete`
  takes `^^allow_shift` for a final Range (it should, as in §8.5). Until then the three functions
  keep today's behavior and their global names.
- **`^default` on `set_with`**, passed to the callback in place of `nil`
  for a missing child: `(... (fn [_ n] (+ n 1)) ^default 0)`. A separate
  marker for "missing" (a language value or a `$path/MISSING` sentinel) is
  considered only if a real case must tell a missing child from a stored
  `nil` inside the callback.

**Set aside:**

- **Parent / up (`..`)**: values have no parent pointers; a Predicate on a
  plural step usually expresses the need: `/todos/*/%done?`.
- **Defaults per segment**: `^default` is per Path.
- **A generic wildcard**: `*` names children only.

---

## 13. Prior art

Four comparable designs share a core (steps that select children, filters,
and a first/all choice) and differ in how much expression language they
embed and whether they can write.

**XPath** is the closest relative for code-as-data: a Gene Node is shaped
like an XML element (head ≈ element name, props ≈ attributes, body ≈
children). Adopted: separate child and attribute axes (`*`/`children` and
`props`); the element-name test (`$path/head`); descendant in document
order (`descendants`); existence tests (`$path/exists?`); flat sequences and
per-child steps; an empty result for a miss and an error for a wrong step.
Not adopted: the embedded expression language, reverse axes, and XPath's
node-identity dedupe of unions (a List segment drops a repeated position or
key within one selector, §5.3, and never compares child values).

**XSLT**: the identity transform plus overrides is a bulk rewrite over
`descendants`, chosen bottom-up and deferred with writes through
`descendants`. Predicates are the pattern tests. Rule priorities and modes
belong in a `genex/` rule engine if ever wanted.

**CSS selectors**: `querySelector`/`querySelectorAll` are first and all;
the descendant and child combinators are `descendants` and `*`;
`:nth-child(an+b)` is a stepped Range; `:not` is `$path/not`; `:has` is a
Predicate calling `$path/exists?`; `:is` is a List of segments. Not adopted:
snapshot semantics, sibling combinators, specificity, the string syntax.

**JSONPath, JSON Pointer, JSON Patch**: the same selector set (name, index,
slice, descendant, filter, union), the exact slice rules for Range, and the
distinction between nothing and `null` (a miss versus a stored `nil`).
Writes are singular in JSON Pointer, as Gene's last-selector rule is; Patch
`add` on a member is `set`, `replace` is update, `remove` is delete (a no-op
when missing in Gene), `add` at an index is insert (deferred). Not adopted:
atomic patches (plural in-place writes are best-effort), filter function
extensions.

**Optional chaining and forced unwrap** (JS/TS, C#, Kotlin, Swift, Ruby):
`?` and `!`, as separate segments so they work before any kind of segment.

**Regex matching** (JSONPath `search()`, XPath `matches()`, jq `test`): none
of them has a direct "keys matching" step; the Regex segment fills that gap,
and `$path/match` covers matching string values.

---

## 14. Order of work

1. **Move the filesystem namespace**: `$path` becomes `$fs/path`. Gather the
   Path functions in `$path`: `$key` becomes `$path/as_key`, with a
   deprecated alias for one step. `$assoc_in`, `$update_in`, `$dissoc_in`
   stay as they are (persistent writes are deferred, §12).
2. **Fix the defects** (Appendix A): raise on unsupported and deferred
   segment kinds; register `PathMissing` as an Error; retire `^strict`; read
   HashMap Str keys; make a literal glued after `/` a read error.
3. **Guards and `*`**: `?` and `!`, including guards after the last selector
   of a write, and the web checker's `T?` and non-`Nil` result types; a
   whole `*` segment means `$path/children`.
4. **Segment classification**: selector, transform, and guard families; name
   segments compared by text and printed as strings; `%k` classified like a
   constructor argument, with specialized code when the kind is known;
   callable arity checked when the Path is built through one
   `acceptsOneArgument`; `call_stage` folded into the callable rule;
   selector-only nested Paths count as selectors; generator functions are
   plural transforms.
5. **Str and Bytes**: the Str messages `.chars`, `.graphemes`, `.bytes`;
   the `s/.chars/1` hint on Str and the `$binary` hint on Bytes. Both stay
   leaves, as they are today.
6. **Traversal protocols**: `ListLike` (with `insert` and `delete`) and
   `MapLike` (with `keys`); replace `IndexRead` and `IndexWrite` and migrate
   their impls; add Map's `.set` (`.put` stays); implement the protocols for
   the built-in values, including Node (qualified only) and Stream (size
   `-1`, consuming reads); route every segment kind through them;
   `$path/traversal`. Add `^^include_start`/`^^include_end` to `$range` and
   the Node message `.set_head`.
7. **List of segments, Range, and Regex** for query and delete; delete of
   List elements.
8. **`.all`** and first-success semantics, keeping the singular fast path.
9. **In-place create, update, set, delete**, with `PathMissing` and
   `PathExists`; the computed forms `.update_with` and `.set_with` with the
   `(fn [seg v] ...)` callback; plural writes best-effort; read-only
   segments rejected in writes. The persistent forms are deferred (§12).
10. **`$path` built-ins**, read-only: `children` and `*`, `props`,
    `descendants`; `$path/Predicate` with `head`, `not`, `and`; `match`;
    `exists?`.
11. **Book updates**: `names.md` (Paths, guards, `*`, dynamic segments),
    `collections.md` (the Str/Symbol "Watch out"), `values.md` (`.chars` and
    friends), `io.md` (`$fs/path`).

Later, outside this work: retire the global functions `$chars`,
`$graphemes`, and `$bytes` in favor of the Str messages.

---

## 15. Open details

Small points the owner has not confirmed; each has a proposed default.

- **Symbols in a literal List segment.** `(Path [0 k])` reads `k` as the
  name `"k"`, while `(Path k)` evaluates `k`; `[0 %k]` splices. Whether a bare
  Symbol in a List should evaluate like a top-level argument is undecided.
- **Whether a Path value stays node-shaped** (`(Path ...)` as data), which
  macros and serde pattern-match on today.
- **The open-end idiom** relies on `-1` counting from the end inside a
  Range segment; a plain `($range 0 -1)` value is empty as numbers. The book
  should say so where it introduces `^^include_end`.

---

## Appendix A: today's behavior and the defects found while probing

**Today.** `Path` is a node whose head is the symbol `Path` (`isSelector` in
`src/gene/vm.nim`). `(Path "a" "b" 1)`, the literal `/a/b/1`, and the
receiver form `data/a/%k` build the same thing. `applySelector` handles Int,
Str/Symbol, message strings (`".size"`, `"?.x"`, `".P:m"`), held messages,
functions (arity checked only when called), nested Paths, call stages
(`($filter f)`), the key escape `($key ".a")`, and `%expr` splices. Path
props are `^default` and `^strict`; a path call rejects named arguments. A
miss yields `nil`; a step that can never be right raises a `Fault`. Writes
are `set` (in place), `$assoc_in`, `$update_in`, and `$dissoc_in`
(persistent; `$dissoc_in` cannot remove List or body elements).

**Defects to fix regardless of this design:**

1. **A List, Range, Regex, or Type segment silently reads `nil`**:
   `((Path "xs" [0 2]) d)`, `((Path "xs" ($range 0 2)) d)`,
   `((Path #"^db_") cfg)`, and `((Path "a" Str) d)` all give `nil`, because
   `staticLookup` falls through to `else: MISSING`. An unimplemented or
   deferred segment kind must raise.
2. **`PathMissing` is not an Error type**: `((Path "a" "zz" ^strict true) d)`
   fails with `Error admission expected value of an Error or Fault type, got
   (type PathMissing)`. `!` raises `PathMissing`, so it must be registered as
   an Error subtype.
3. **Reads and writes disagree on node anatomy**: a read treats a name as a
   prop, but `$assoc_in`, `$update_in`, and `$dissoc_in` treat `head`,
   `props`, `body`, and `meta` as anatomy when no such prop exists. Fixed by
   §8.8.
4. **`$dissoc_in` refuses List elements.** Fixed by §8.5.
5. **A name segment on a HashMap always misses**: for a regex Match `m`,
   `m/named/y` reads `nil` while `(m/named .get "y")` gives `"2024"`. Fixed
   by §5.2.
6. **A literal glued into a slash path is silently split**: `a/#"x"/b` reads
   as `a/`, `#"x"`, and `/b`, with no error. It should be a read error, like
   `(get_person)/name`, with a hint to bind the value and splice it.

**Probed facts used above:** `a/?/b`, `a/*/b`, and `/a/*` already read as
paths with whole `?` and `*` segments; `a/b*` and `a/*b` are ordinary names;
`#""` matches every string; `($range 0 -1)` is a valid Range value; function
segments such as `d/s/%trim` and `(Path "s" $str/trim)` work today;
generator segments return their Stream as one value today; `n/.body`
returns a copy; a `(Callable [Any] Bool)` field enforces the Bool result but
not the arity; the `match` type pattern `(match x when (Button) true else
false)` works.

---

## Appendix B: implementation status

This records what shipped when the design was implemented, where the code
differs from the text above, and what is still open. The sections above are
the design as agreed; this appendix wins where it disagrees with them.

**Implemented**

- **Namespace** (§10.2): the filesystem functions moved to `$fs/path` (about
  660 uses rewritten). `$path` is the Path namespace: `children`, `props`,
  `descendants`, `as_key`, `match`, `exists?`, `traversal`, `Predicate`,
  `head`, `not`, `and`, `or`. `$key` still works beside `$path/as_key`.
- **Segments** (§5): selector, transform, and guard families, classified from
  the segment value (`classifyPathSegment` in `src/gene/path_eval.nim`).
  Name segments are the same for Str and Symbol. `*`, `?`, `!`, and text
  starting with `.` are not keys. A List of segments, a Range, a Regex, a
  Predicate, callables (a `^^generator` function is plural), nested Paths,
  held messages, call stages, and `$path/match` all work.
- **Guards** (§5.7): `?` is allowed anywhere; `!` may not follow a plural
  segment. A failed `!` assertion raises `PathMissing`, an `Error`
  carrying `^path`, `^at`, `^found`. `^strict` is retired and raises.
- **Query modes** (§7): the default answers the first result that completes
  the Path; `.all` answers a lazy Stream; `.has?` and `$path/exists?` test for
  existence. A Path with only singular plain segments keeps the old
  allocation-free loop.
- **Reads** (§5.2, §5.10): a HashMap answers a name by its Str key; an Int or
  name on a Str or Bytes is a `Fault` with a hint; `.chars`, `.graphemes`, and
  `.bytes` are Str messages.
- **Writes** (§8, in place): `(set ...)` and the Path messages `.create`,
  `.update`, `.set`, `.update_with`, `.set_with`, `.delete`, with
  `PathMissing` and `PathExists`, guards before and after the last selector,
  plural writes through a Range, a List of segments, or a Regex, and the
  read-only segments rejected. Positions delete in path order (§8.5);
  a final Range or several positions needs `^^allow_shift`.
- **Protocols** (§6): `ListLike` and `MapLike` replace `IndexRead` and
  `IndexWrite`, and every message is required. A user type that implements
  them works with `*`, a Range, an Int, a name, a Regex, the writes, and
  delete. `$path/traversal` reports a value's list and map views.
- **Other**: `$range` takes `^^include_end` and `^!include_start` (the
  positional fourth argument is gone); Node has `.set_head`; Map has `.set`;
  the reader rejects a literal glued after `/` (`a/"x"/b`); a plain
  `(set a/b/c v)` through a missing parent now raises `PathMissing`.
- **Equality**: a Symbol and a Str with the same text are one segment, so
  `(Path 'a 'b)` equals `(Path "a" "b")`.
- **Book**: `names.md`, `collections.md`, `values.md`, `types.md`, and
  `io.md`; every runnable block in the book was checked against the built
  binary.
- **Reference**: `src/gene/lib/path.doc.gene` documents `$path`;
  `fs/path.doc.gene` documents `$fs/path`; `root.doc.gene` documents `$range`,
  `ListLike`, `MapLike`, `PathMissing`, and `PathExists`; `str.doc.gene`
  documents `$str/chars`, `graphemes`, and `bytes`.
- **Tests**: `tests/stdlib/path_spec.gene` (91 examples: query one, query all,
  update, delete, guards, protocols, text segments).

**Differences from the text above**

- **Review round** (after the first commit): delete is path-ordered, not
  highest-first, and gated by `^^allow_shift`; List segments are one family
  (checked when the Path is built, literal ones at compile time); first
  occurrence wins for duplicate positions/keys on reads and writes;
  `.create` refuses a Regex anywhere in the Path (§8.1); a write through a
  plural selector with no parents writes nothing; a `($range ...)` or `%x` element inside a literal
  List segment is evaluated, so `(Path [0 ($range 2 5)])` works; `.set_head`
  only renames a plain Node's head; a Range carries `^!include_start` as
  `startExcluded`.
- **Messages and fields.** `^at` is the 0-based index of the segment in
  `.segments`; messages count from 1. `PathExists` carries `^path` and
  `^key`. `$path/traversal` answers `{^^list ^!map ^list_size 3}`. An Int on
  a Stream always raises. `$path/or` shipped with `not` and `and`. A delete
  answers `nil` for a position or key that was absent.
- **Compile-time Path errors.** A literal Path with a mixed or nested List
  fails when the file compiles, so a `try` cannot catch it; the specs build
  such Paths from a bound value (`(Path %mixed)`).
- **Symbols in a List literal** are names, not variables (§15).
- **Map `.put` is kept.** `.set` is added as the new name, but `.put` has
  about 2,400 uses in the repository, so retiring it is a separate migration.
- **`ListLike:size` of `-1` (unknown) is not supported for a user type.** The
  size must be a non-negative Int. A built-in Stream is read lazily by the
  walker itself.
- **Built-in List, Node, Map, HashMap, Range, and Stream are walked natively**,
  not through the protocol messages; the protocols are for user types.
  `MapLike` serves names a type does not store itself.
- **Callable arity** is checked when a Path is built for a function value; a
  literal Path built at compile time is checked on first use.

**Deferred** (in addition to §12)

- **Persistent writes** (§3.5, §8.7): `$path/set`, `$path/update`,
  `$path/set_with`, `$path/update_with`, `$path/delete`, and moving
  `$assoc_in`, `$update_in`, `$dissoc_in` onto them. These keep today's
  behavior, including the node-anatomy special case (Appendix A, defect 3)
  and the List-element refusal (defect 4).
- **The web transpiler** does not know the new segment kinds or `$range`
  flags yet; a Path with `*`, `?`, `!`, a Range, a Regex, or a Predicate is
  for the VM.
- **Build-time specialization** of known segment kinds (§5.9) and the web
  checker's `T?` result types (§14 step 3).
- **Retiring** Map `.put`, `$key`, and the global `$chars`, `$graphemes`,
  `$bytes`.
- **`$buffer` and `F32`** have no reference entry although the book names
  them; the documentation check that counts book-named entries stays red on
  them, as it did before this work.
