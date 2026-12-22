# Types, messages, and protocols

This chapter declares record types, gives them behavior with messages,
shares behavior across types with protocols, and covers inheritance, enums,
and the type expressions used in annotations.

## Declaring a type

`type` declares a record: a name, which starts uppercase, and the fields it
holds, each with a type. Calling the type with named arguments constructs a
value:

```gene runnable
(type Person ^props {^name Str ^nickname Str?})
(let ada (Person ^name "Ada"))
[ada/name ada/nickname]
# ["Ada" nil]
```

Construction checks the data against the type:

- A missing field fails with `missing required field 'name' for Person`,
  unless the field's type admits `nil`, as `Str?` does.
- A field the type does not declare fails with `Person has no field 'nmae'`.
- A value of the wrong type fails with
  `field 'name' for Person expected Str, got Int`.

Fields can be changed with `set`, and the same check applies:

```gene runnable
(type Person ^props {^name Str})
(let p (Person ^name "Ada"))
(set p/name "Grace")
p/name
# "Grace"
```

> **Watch out:** a field name cannot end in `?`. Optionality belongs to the
> field's type: write `^nickname Str?`, not `^nickname? Str`, which fails
> with `type field 'nickname?' may not end in '?'`.

## Messages

A `message` inside a type gives it behavior. `self` is the receiver, and a
dot sends the message:

```gene runnable
(type Person ^props {^name Str}
  (message greet [] : Str
    $"Hello, ${self/name}!")
  (message greet_with [greeting : Str] : Str
    $"${greeting}, ${self/name}!"))
(let ada (Person ^name "Ada"))
[(ada .greet) ada/.greet (ada .greet_with "Hi")]
# ["Hello, Ada!" "Hello, Ada!" "Hi, Ada!"]
```

`ada/.greet` is the short form of a send with no arguments. A send with
arguments keeps its parentheses.

> **Watch out:** a send only finds messages. `(ada .shout)` fails with
> `no message 'shout' on Person` even when a function named `shout` is in
> scope; call a function as `(shout ada)`.

## Constructors

Direct construction fills in the fields and runs no code. For setup logic,
declare a `ctor` and construct with `new`:

```gene runnable
(type Counter ^props {^value Int}
  (ctor [start : Int = 0]
    (set self/value start))
  (message add [amount : Int] : Int
    (set self/value (+ self/value amount))))
(let counter (new Counter 5))
(counter .add 3)
# 8
```

> **Watch out:** `(Counter ^value 3)` never runs the `ctor`, and `new` is the
> only way to run it. Neither is a fallback for the other.

## Protocols

A protocol names a set of messages. An `impl` supplies them for a type, and
a qualified send, `.Protocol:message`, calls them:

```gene runnable
(protocol Labelled
  (message label [] : Str)
  (message shout [] : Str
    ($str/upper (self .Labelled:label))))
(type Person ^props {^name Str})
(impl Labelled for Person
  (message label [] : Str self/name))
(let ada (Person ^name "Ada"))
[(ada .Labelled:label) (Labelled:label ada) (ada .Labelled:shout)]
# ["Ada" "Ada" "ADA"]
```

- A message with a body in the protocol, such as `shout`, is a default that
  each impl gets unless it supplies its own.
- `Labelled:label` is a callable message value. Pass the receiver as its
  first argument. Both `(Labelled:label ada)` and `(label ada)` after
  `(let label Labelled:label)` evaluate the callee and arguments before
  dispatch. Dispatch uses the scope where the message value was created.
- A dot send evaluates the receiver first and resolves the method at the
  send site before evaluating the remaining arguments. Use a dot send
  for statically specialized dispatch in typed-native functions.
- The qualifier keeps two protocols that use the same message name apart.

> **Watch out:** a protocol message needs its qualifier. A bare
> `(ada .label)` fails with `no message 'label' on Person; protocol messages
> visible here: Labelled:label — use a qualified send`.

> **Watch out:** only a protocol qualifies a message. A type's own message
> is sent bare: `(ada .Person:greet)` fails with `CallKindFault: message
> qualifier must be a Protocol, got type Person`; write `(ada .greet)`.

A protocol with no messages is a marker. `^impl [Audited]` on a type
declares it, and a pattern can test for it:

```gene runnable
(protocol Audited)
(type Payment ^props {^cents Int} ^impl [Audited])
(match (Payment ^cents 250)
  when (p : Audited) "audited"
  else "plain")
# "audited"
```

A protocol whose impl lives in another module is brought in with
`import_impl` ([Modules and packages](modules.md)).

## Standing in for a collection

For a read-only collection, implement just the messages needed to read it:

- `ListLike` reads by position with `get` and `size`.
- `MapLike` reads by name with `get`, `size`, `has?`, and `keys`.

To support writes, add a separate `impl` for the same type:

- `(impl MutableListLike for T ...)` supplies `set`, `insert`, and `delete`.
- `(impl MutableMapLike for T ...)` supplies `set` and `delete`.

Each mutable impl requires the matching read impl. The type can inherit
that impl from its parent; the protocols do not inherit from one another.
Built-in collections still use native traversal.

Here `ListLike` lets a path read `Ring` by position, `*` or a Range, and
lets `$size` count it. `MutableListLike` lets `set` replace an item:

```gene runnable
(type Ring ^props {^items List})
(impl ListLike for Ring
  (message size [] : Int ($size self/items))
  (message get [index : Int] : Any self/items/%index))
(impl MutableListLike for Ring
  (message set [index : Int value : Any] : Any (set self/items/%index value))
  (message insert [index : Int value : Any] : Any
    (let prefix ($take self/items index))
    (prefix .push value)
    (set self/items ($into ($drop self/items index) prefix)))
  (message delete [index : Int] : Any ((Path "items" index) .delete self)))
(let ring (Ring ^items [10 20 30]))
(set ring/1 99)
[ring/0 ring/-1 ($size ring) ($into ((Path `*) .all ring) [])]
# [10 30 3 [10 99 30]]
```

`MapLike` handles names that are not fields of the type. It lets a path
read `reg/alpha` or select keys with a Regex. Writing `(set reg/beta 2)`
also requires `MutableMapLike`.

## Deriving an implementation

A protocol can supply a `derive` rule that builds an `impl` for every type
that names it in `^derive`. The rule receives the type and the requested
protocol, and returns an impl as quoted code. This is how a protocol gives a
whole family of types the same implementation:

```gene runnable
(protocol Labelled
  (message label [] : Str)
  (derive [t : Type, req]
    `(impl Labelled for %t
       (message label [] : Str self/name))))
(type Person ^props {^name Str} ^derive [Labelled])
((Person ^name "Ada") .Labelled:label)
# "Ada"
```

The generated impl exists only for the deriving type. Use `impl` when one
type needs a hand-written implementation; use `derive` when the protocol
itself knows how to build it. The rule returns quoted code, so
[Templates](code_as_data.md#templates) explains the `quasiquote` and `%`
spelling it uses.

## Inheritance

A type may have one parent, written `: Parent` after its name. It inherits
the parent's fields and messages. Replacing an inherited message requires
`^^override`, and `super` sends to the parent's version:

```gene runnable
(type Animal ^props {^name Str}
  (message speak [] : Str self/name))
(type Dog : Animal ^props {^breed Str}
  (message speak [] : Str ^^override
    $"$(super .speak): woof"))
(let rex (Dog ^name "Rex" ^breed "lab"))
[(rex .speak) rex/breed]
# ["Rex: woof" "lab"]
```

> **Watch out:** without `^^override`, the replacement fails with
> `type message Dog/speak requires ^^override`. The flag makes every
> replacement deliberate.

`Self` in a signature names the type that declared the message, and an
inherited message keeps it. Here a `Pup` compares itself with any `Dog`:

```gene runnable
(type Dog ^props {^name Str}
  (message same_name [other : Self] : Bool
    (== self/name other/name)))
(type Pup : Dog ^props {})
((Pup ^name "Rex") .same_name (Dog ^name "Rex"))
# true
```

## Enums

`enum` declares a type with a fixed set of variants. A plain variant is a
value, and a variant with types in parentheses carries a payload. Matching
every variant of an `enum` is exhaustive without an `else` arm:

```gene runnable
(enum Color red green blue)
(enum Shape (circle Int) (rect Int Int))
(fn area [s : Shape] : Int
  (match s
    when (Shape/circle r) (* 3 r r)
    when (Shape/rect w h) (* w h)))
[Color/red (Color/green .ordinal) (Color .names) (area (Shape/rect 2 3))]
# [Color/red 1 [red green blue] 6]
```

## Type expressions

| Expression | Accepts |
| --- | --- |
| `Int`, `F64`, `Str`, `Bool`, `Sym`, `Char` | that kind of value |
| `(List Str)`, `(Map Str Int)` | a collection of those items |
| `(Stream Int Never)` | a Stream of Ints whose production raises nothing; the second type is the error type |
| `(| Int Str)` | either type |
| `Str?` | a `Str` or `nil` |
| `Present` | any value except `nil` |
| `Any` | any value |
| `Nil` | only `nil`; as a result type, "returns nothing" |
| `Self` | the declaring type, in a message signature |

`(alias Name Str)` gives a type expression a name. A record or enum's name is
itself a type expression. The alias is checked wherever the type is used, so
an annotation can name a shape once:

```gene runnable
(alias Name Str)
(fn greet [who : Name] : Str who)
(greet "Ada")
# "Ada"
```

> **Watch out:** `Any` and `Never` exist only in annotations. `(var a Any)`
> fails with `undefined symbol: Any`.

Annotations are checked when a value crosses them, including the items of a
collection: `(Person ^tags [1])` against `^tags (List Str)` fails with
`expected (List Str), got (List Int)`.

> **Why:** Gene has no `cast`. A value whose type is not known yet, such as
> one typed `Any`, is checked when it reaches an annotation, so
> `(let n : Int x)` is already a checked narrowing: it either gives an Int or
> raises `var 'n' expected Int, got Str`.
