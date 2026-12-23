# Names, bindings, and paths

This chapter binds values to names, follows Gene's naming rules, reaches the
standard library, and reads through data with paths.

## Bindings

`let` binds a name once. `var` makes a binding that `set` can change.
`const` declares a constant at module or namespace level. Any of them can
carry a type annotation before the value:

```gene runnable
(let name "Ada")
(var visits : Int 0)
(set visits (+ visits 1))
(const limit : Int 100)
[name visits limit]
# ["Ada" 1 100]
```

- A binding takes at most one value, and a binding declared without one
  holds `nil`.
- An annotated `var` checks every `set`: `(set visits "x")` fails with
  `set 'visits' expected Int, got Str`.
- `let` fixes the binding, not the value. A List bound with `let` can still
  change; `$freeze` makes a value immutable.

> **Watch out:** put spaces around the `:` of an annotation. `(let x:Int 3)`
> fails with `'x:Int' names a protocol message; write 'x : Int' for a type
> annotation`, and so does a function parameter written `[x:Int]`.

> **Watch out:** `set` on a `let` binding fails with
> `cannot set 'name': let, const, and named declarations … are fixed
> bindings`. Declare the name with `var` if it must change.

> **Watch out:** `const` belongs at module or namespace level. Inside a
> function it fails with `const is a module-level declaration and cannot
> appear inside a function`; use `let`.

## Naming

- **snake_case** is used for every name a program writes: functions,
  bindings, fields, and namespaces, as in `unfinished_titles` or
  `^due_date`.
- **Types and protocols start with an uppercase letter.** `(type thing …)`
  fails with `type 'thing' must start uppercase`, because lowercase names
  are for namespaces and functions.
- **A trailing `?`** marks a predicate, as in `$present?` or `contains?`. A
  record field cannot end in `?`: optionality belongs to the field's type,
  written `^nickname Str?`.
- **A trailing `!`** makes a function an fexpr. An fexpr receives its
  arguments as unevaluated syntax:

```gene runnable
(fn quote_it! [form] form)
(quote_it! (+ 1 2))
# (+ 1 2)
```

Because the name says so, a reader can tell at the call site that the
arguments are not evaluated. Mutation methods therefore use plain names,
such as `push` and `put`, not a `!` suffix.

## The standard library

The standard library lives in the global namespace `gene`, and `$x` is short
for `gene/x`. Root functions such as `$println` and `$map` sit directly
under it, and libraries such as `$str` and `$json` are namespaces inside it:

```gene runnable
[($str/upper "ada") (gene/str/upper "ada")]
# ["ADA" "ADA"]
```

`import` binds names from a namespace into the current module, so they can
be called without the prefix:

```gene runnable
(import $str/[join split])
(join (split "a,b,c" ",") " ")
# "a b c"
```

> **Watch out:** a standard name without `$` or an import is undefined. A
> bare `(println "hi")` fails with `undefined symbol: println`; write
> `($println "hi")`.

The library reference lists every standard name, one entry per name
(`lib/gene/str/join` for `$str/join`).

## Paths

A path reads through data with `/`:

- a name segment reads a property;
- an Int segment reads a position, and negative positions count from the
  end;
- `%k` evaluates `k`; a `Str` names a literal key;
- `.x` sends a zero-argument message.

```gene runnable
(let person {^name "Ada" ^roles ["reader" "writer"]})
(let field "name")
[person/name person/roles/0 person/roles/-1 person/%field person/roles/.size]
# ["Ada" "reader" "writer" "Ada" 2]
```

Spliced text is data, not path syntax. Even `.size`, `?.size`, `*`, `?`,
and `!` are keys when supplied through `%k`. This holds for reads and writes:

```gene runnable
(let k ".size")
(let data {^a {}})
(set data/a/%k 7)
[data/a/%k (/a/%k data) data/a/.size]
# [7 7 1]
```

To send a message, write it literally or splice a message value, not its name:

```gene runnable
(type Box
  (message msg [] 42)
  (message read []
    (let k Self:msg)
    (let data {^a self})
    [(/a/.msg data) (/a/%k data)]))
((Box) .read)
# [42 42]
```

A send with arguments keeps its parentheses: `(person/roles .get 1)`. For a
zero-argument send on a simple symbol or path receiver, prefer the path
spelling: `person/.name` reads more directly than `(person .name)`. A literal
or computed receiver keeps the explicit send (`([1 2] .size)`,
`((make_person) .name)`), and a parent dispatch keeps `(super .x)`.

> **Watch out:** a path cannot be glued to a closing bracket.
> `(get_person)/name` and `[1 2]/.size` are read errors,
> `a path cannot follow ')' without whitespace`. Write a Path call,
> `(/name (get_person))`, or a send, `([1 2] .size)`, or bind the value
> first.

> **Watch out:** `(xs/.push 3)` is not `(xs .push 3)`. It sends `push` with
> no arguments and then calls the result, so it fails with
> `List/push expects 2 arguments, got 1`. The `/.` shortcut takes no
> arguments.

## Selecting many values

A segment can select more than one value:

- `*` selects every child of a Node, a List, or a Stream;
- a List of segments, such as `[0 2]`, selects each of its parts. A List holds
  positions (Ints and Ranges) or names (Strs and Regexes), never
  both, and its parts are not nested Lists. Each position or key is taken once,
  at its first mention: `[2 0 2 1]` selects positions 2, 0, and 1, in that
  order;
- a Range, such as `($range 1 -1)`, selects a slice of positions;
- a Regex selects the values whose key matches.

A path answers **the first value that completes it**, depth first and left
to right. A branch that finds nothing ends, and the search moves on:

```gene runnable
(let data {^users [{^name "Grace"} {^name "Ada" ^email "ada@x.org"}]})
[data/users/*/name data/users/*/email]
# ["Grace" "ada@x.org"]
```

Grace has no `email`, so the second path skips her and answers Ada's. Send
`.all` to read every value. It answers a lazy Stream, which stops walking when
you stop pulling:

```gene runnable
(let data {^users [{^name "Grace"} {^name "Ada" ^email "ada@x.org"}]})
[($into (/users/*/name .all data) []) ($into (/users/*/email .all data) [])]
# [["Grace" "Ada"] ["ada@x.org"]]
```

Alternatives open in order. If the first name answers the query, a later
Regex never asks the parent for its keys. In a HashMap, an explicit
`$path/as_key` keeps the exact key even inside a List, so a Symbol and a
string with the same text can select two different entries.

A forward Range over a Stream leaves the rest available when it reaches
its stop bound.

```gene runnable
(let source ([10 20 30] .to_stream))
[($into ((Path ($range 0 1)) .all source) []) ($into source [])]
# [[10] [20 30]]
```

A List, a Range, and a Regex cannot be written inside a slash path. Bind the
value and splice it with `%`, or build the Path with `Path`:

```gene runnable
(let xs [10 20 30 40])
(let tail ($range 1 -1 ^^include_end))
(let picks [0 2])
(let config {^db_host "db.local" ^db_port 5432 ^name "app"})
(let db #"^db_")
[xs/%tail
 ($into ((Path tail) .all xs) [])
 ($into ((Path picks) .all xs) [])
 ($into ((Path db) .all config) [])]
# [20 [20 30 40] [10 30] ["db.local" 5432]]
```

A Range slices the way JSONPath does: negative bounds count from the end,
bounds are clipped to the size, and a negative step walks backward. The stop
is excluded unless you write `^^include_end`, and `^!include_start` skips
the start. Inside a path, `($range 1 -1)` stops before the last item and
`($range 1 -1 ^^include_end)` runs to it.

`$path/descendants` selects every value below a value, depth first, through
Lists, Maps, and Nodes. With `$path/head` it finds forms in code:

```gene runnable
(let code (quote (do (fn a [] 1) (if ok (fn b [] 2)))))
($into ((Path $path/descendants ($path/head ($to_sym "fn"))) .all code) [])
# [(fn a [] 1) (fn b [] 2)]
```

Traversal visits **each location**. If two positions hold the same Map,
both visits include its children:

```gene runnable
(let shared {^a 1})
($path/descendants [shared shared])
# [{^a 1} 1 {^a 1} 1]
```

Use `descendants` only on acyclic data. Cycle detection is deferred, so
following a reference back to an ancestor can make the walk run forever.

## Guards and filters

`?` and `!` are guards: whole segments that pass a value through or stop the
path. `?` ends the branch when the value is `nil` or missing. `!` raises
`PathMissing`, an `Error` that carries `^path`, `^at`, and `^found`:

```gene runnable
(let user {^name "Ada" ^nick nil})
[user/name/?
 user/nick/?
 (try user/nick/! catch PathMissing $err/found)
 (try user/age/! catch PathMissing $err/found)]
# ["Ada" nil "nil" "missing"]
```

`!` can only check a single value. Put it **before the first plural
segment**. In `data/users/!/*/email` it checks `users`, not each email.
An empty List passes that check:

```gene runnable
(let data {^users []})
data/users/!/*/email
# nil
```

`data/users/*/email/!` is invalid. The same rule applies after a List of
alternatives, a Range, a Regex, or any other plural segment, even if it
selects just one value. A literal violation fails at compile time. A
computed one raises a `Fault` when the Path is built.

`?` also guards what `?.` cannot: a callable, or a message that would act on
`nil`. In a plural path it drops absent values, where the plain path keeps a
stored `nil`. `?.size` is the same as `/?/.size`.

A `Predicate` filters by a function that answers a Bool. It never changes the
value, so it is a guard. Combine them with `$path/not`, `and`, and `or`:

```gene runnable
(import $path/[Predicate not])
(let data {^todos [{^title "a" ^done true} {^title "b" ^done false}]})
(let done? (Predicate (fn [t] (== t/done true))))
[($into ((Path "todos" `* done? "title") .all data) [])
 ($into ((Path "todos" `* (not done?) "title") .all data) [])]
# [["a"] ["b"]]
```

A plain function in a path is a transform instead: it maps the value to a
new one. It must accept one argument, and `Path` checks that when it builds
the Path. A function marked `^^generator` is a plural transform and fans out
each value it yields.

## Missing and wrong reads

A path step that finds nothing reads `nil`: a missing key, a position past
the end, an optional field left out, or a name or index read through `nil`.
A missing lookup ends a plain path. A message stage dispatches on a stored
`nil` like a parenthesized send. Use `?.` to skip dispatch on a `nil`
receiver. A step that
cannot be right raises a `Fault` instead:

- a name that the value's type does not declare;
- a name segment through a value with no fields, such as an Int, a Str, or
  a List;
- an Int segment on a Map, which has no positions;
- a name or an Int segment on a Stream (`*` and a Range read one);
- an Int segment on a Str: a Str is one value, so `s/0` is not its first
  character;
- a segment that is not a name, an Int, a List, a Range, a Regex, a message,
  a callable, a Predicate, or a Path.

```gene runnable
(type P ^props {^name Str ^age Int?})
(let p (P ^name "Ada"))
[p/age
 ($has_key? p "nmae")
 (try p/nmae catch Fault "raised")
 (try (let n 6) n/b catch Fault "raised")]
# [nil false "raised" "raised"]
```

The two failures above read `P has no field 'nmae'` and
`Int has no fields, so 'b' cannot be read through a path`. `$has_key?` tests
for a key without raising. A Map's keys are read by message, as in
`(m .get k)`.

> **Why:** a misspelled field that read as `nil` would fail later, wherever
> the `nil` was used. Raising at the read points at the typo. A `Fault` marks
> a defect, so `catch Error` does not catch it.

## Writing through paths

`set` writes the value a path reaches. A Path value writes with messages, and
each says what must already be there:

- `create` adds an absent key and raises `PathExists` if it already exists.
  A Regex anywhere in the Path raises a `Fault` before any write, even in
  a List that selects parents.
- `update` replaces a value that is present, and raises `PathMissing`
  otherwise;
- `set` updates what is present and creates what is absent;
- `delete` takes a singular Path, returns the removed child, and returns
  `nil` without changing anything if the child is missing.

```gene runnable
(let data {^users [{^name "Grace"} {^name "Ada"}]})
(set data/users/0/email "grace@x.org")
((Path "users" 1 "email") .create data "ada@x.org")
((Path "users" 0 "email") .update data "grace@new.org")
((Path "users" 1 "email") .delete data)
data
# {^users [{^name "Grace" ^email "grace@new.org"} {^name "Ada"}]}
```

Each explicitly named or indexed parent must exist and be non-`nil`, unless
`?` guards it. Both `(set d/a/b 1)` and `(/a/b .set d 1)` report the whole
Path `/a/b` in `PathMissing`. If `a` is missing, `found` is `"missing"` and
`at` is `0` (the lookup of `a`). If `a` holds `nil`, `found` is `"nil"` and
`at` is `1` (the write to `b` needs a parent). In a List of alternatives,
earlier writes remain in place and a guarded miss skips just that branch.
A Range or Regex with no matches opens no branches. A trailing guard tests
the current value first, so `(set a/b/! v)` only overwrites a present,
non-`nil` value. As in reads, only `?` can follow a plural selector as a
guard against absence. These writes change the data in place;
`$assoc_in`, `$update_in`, and `$dissoc_in` ([Collections and
streams](collections.md)) return a new value instead.

To compute the new value from the old one, use `update_with` (the value must
be there) or `set_with` (a missing value arrives as `nil`). The function takes
the key or position and the old value:

```gene runnable
(let stats {^visits {}})
(let bump (fn [_ n] (if (== n nil) 1 else (+ n 1))))
((Path "visits" "home") .set_with stats bump)
((Path "visits" "home") .set_with stats bump)
stats
# {^visits {^home 2}}
```

`set` stores a function as an ordinary value; only the `_with` messages call
one.

`set`, `update`, and their `_with` forms write every location selected by a
Range, a List of segments, or a Regex. `create` also allows plural selectors
subject to the rules above. `*`, `$path/props`, `$path/descendants`, and a
Predicate are read-only for now; writing through one raises a `Fault`.

```gene runnable
(let data {^users [{^name "Grace"} {^name "Ada"}]})
(let every ($range 0 -1 ^^include_end))
(set data/users/%every/active true)
data/users
# [{^name "Grace" ^^active} {^name "Ada" ^^active}]
```

**Delete requires a singular Path from start to finish.** Before traversal,
`.delete` raises a `Fault` for any plural segment, even in the parent Path.
That includes a List of one name or position, a Range, a Regex, `*`, the
other plural selectors, and a generator. The number of matches does not
matter. There is no option to allow plural deletes.

Choose each key or position explicitly and make one call per removal.
Removing a List item shifts later items down. To remove several original
positions, start with the highest so the lower positions stay put:

```gene runnable
(let xs [10 20 30 40])
((Path 2) .delete xs)
((Path 0) .delete xs)
xs
# [20 40]
```

## Paths as values

A path with a leading slash is a `Path` value. It is callable, and it works
anywhere a function does:

```gene runnable
(let data {^a {^b [10 20 30]}})
(let people [{^name "Ada"} {^name "Grace"}])
[(/a/b/1 data) ((Path "a" "b" 1) data) ($map people /name)]
# [20 20 ["Ada" "Grace"]]
```

`(Path "a" "b" 1)` builds the same Path from its segments.

A Path value answers messages. `.first` is the same as calling it, `.all` reads
every value as a Stream, and `.has?` tells whether anything completes the
path, even a stored `nil`. `.segments`, `.size`, `.parent`, `.last`,
`.append`, `.concat`, and `.singular?` describe it, and
`($path/exists? path value)` is `.has?` as a function:

```gene runnable
(let data {^a nil})
[(/a .has? data) (/b .has? data) ((Path "a" `*) .singular?) ($path/exists? /a data)]
# [true false false true]
```

The `$path` namespace holds what a Path needs: `children`, `props`, and
`descendants` (the selectors that `*` and friends name), `Predicate` with
`head`, `not`, `and`, and `or`, `match`, `exists?`, and `as_key`. The
filesystem path functions moved to `$fs/path` ([Input and output](io.md)).

In `(Path ...)`, every `Str` is a literal key — including `"*"`, `"?"`, `"!"`,
and `".size"`. Use the operator symbols `` `* ``, `` `? ``, `` `! ``, `` `.msg ``,
and `` `?.msg `` (or a held message like `Self:size` / `P:msg`) for path
operators and message sends, and `$path/as_key` for non-`Str` keys in a
`HashMap`.

## Namespaces

`ns` groups definitions inside a module, and a path reaches them:

```gene runnable
(ns helpers
  (fn twice [n] (* n 2)))
(helpers/twice 3)
# 6
```

A namespace belongs to its module. Another module reaches it through an
import ([Modules and packages](modules.md)).
