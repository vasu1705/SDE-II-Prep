# `@dataclass`, `Enum` & `__slots__`: Modelling the Domain

> **Level:** SDE-II · **Area:** Python · **Prereqs:** [data model](02-data-model-mro-and-super.md) · **Next:** [Typing & generics](05-typing-and-generics.md)

## TL;DR

- **`@dataclass`** generates `__init__`, `__repr__`, `__eq__` (and optionally ordering and `__hash__`) from annotated fields. It is the default way to write a **plain data class**.
- Make **value objects immutable**: `@dataclass(frozen=True, slots=True)` gives immutability, a consistent `__eq__`/`__hash__` (usable as dict/set keys), and typo-proof attributes. Update with **`dataclasses.replace`**.
- **`frozen` is shallow**: a frozen dataclass holding a `list` is still mutable inside (and unhashable). Use tuples/frozensets for immutable collections.
- **Never** use a mutable default (`items: list = []` raises `ValueError`); use **`field(default_factory=list)`**. For subclasses with required fields after defaults, use **`kw_only=True`**.
- **`Enum`** models a closed set of named values: **`StrEnum`** for values that serialise as strings (statuses, DB/JSON), **`IntEnum`** only when ints must interoperate, **`Flag`** for bit-set permissions. Put **behaviour** (e.g. allowed transitions) on or beside the enum.
- **`__slots__`** (or `slots=True`) removes the per-instance `__dict__`: less memory, no accidental new attributes, slightly faster attribute access; but no dynamic attributes and some inheritance/weakref/`cached_property` restrictions.
- Choosing a container: **dataclass** for internal domain objects, **`NamedTuple`** for tiny immutable records that must unpack as tuples, **`TypedDict`** for JSON-shaped dicts, **Pydantic** where untrusted input needs validation (next section).

## The analogy: forms, stamps and a rubber stamp collection

A **dataclass** is a **pre-printed form**: you declare the fields once and get the boilerplate (filling in, printing, comparing) free. **`frozen`** is **laminating** the filled form: you can still make a corrected copy (`replace`), but you can't scribble on the original. An **`Enum`** is a **rubber-stamp set** (PENDING / PAID / SHIPPED): only these stamps exist, you can't invent "PAYD", and each has one identity.

## 1. `@dataclass` essentials

```python
# Run: dataclass_basics.py
from dataclasses import dataclass, field, replace, asdict, FrozenInstanceError

@dataclass(frozen=True, slots=True, order=True)
class Price:
    amount_cents: int
    currency: str = "USD"

    def __post_init__(self):                      # runs after the generated __init__: validate here
        if self.amount_cents < 0:
            raise ValueError("amount must be >= 0")

p = Price(1999)
print(p)                                          # generated __repr__
print("equal:", p == Price(1999), "| same hash:", hash(p) == hash(Price(1999)), "| ordered:", p < Price(2500))
try:
    p.amount_cents = 5
except FrozenInstanceError:
    print("frozen: assignment rejected")
print("replace ->", replace(p, currency="EUR"), "| original unchanged:", p)
print("asdict ->", asdict(p))
print("usable as a dict key:", {p: "found"}[Price(1999)])
try:
    Price(-1)
except ValueError as e:
    print("ValueError:", e)

@dataclass
class Cart:
    owner: str
    items: list = field(default_factory=list)     # a NEW list per instance
a, b = Cart("ana"), Cart("ben")
a.items.append("book")
print("independent lists:", a.items, b.items)

try:
    @dataclass
    class Bad:
        items: list = []                          # shared mutable default: rejected outright
except ValueError as e:
    print("ValueError:", e)
```

```text
Price(amount_cents=1999, currency='USD')
equal: True | same hash: True | ordered: True
frozen: assignment rejected
replace -> Price(amount_cents=1999, currency='EUR') | original unchanged: Price(amount_cents=1999, currency='USD')
asdict -> {'amount_cents': 1999, 'currency': 'USD'}
usable as a dict key: found
ValueError: amount must be >= 0
independent lists: ['book'] []
ValueError: mutable default <class 'list'> for field items is not allowed: use default_factory
```

### The options that matter

| Option | Effect | When |
|---|---|---|
| `frozen=True` | read-only fields; generates `__hash__` (with `eq=True`) | **value objects**, dict keys, anything shared across threads/tasks |
| `slots=True` (3.10+) | no `__dict__`; typo'd attributes raise | memory, safety; default for frozen value types |
| `order=True` | `<`, `<=`, ... comparing fields **in declaration order** | sortable records |
| `kw_only=True` (3.10+) | all fields keyword-only | many fields, or inheritance with defaults |
| `eq=True` (default) | field-wise `__eq__`; **sets `__hash__` to `None`** unless frozen (or `unsafe_hash=True`) | |
| `field(default_factory=...)` | per-instance default | any mutable default |
| `field(repr=False)` / `field(compare=False)` / `field(init=False)` | exclude from repr (secrets!), equality, or `__init__` | tokens, caches, derived values |
| `__post_init__` / `InitVar` | validation, derived fields | invariants |
| `dataclasses.replace(obj, **changes)` | copy with changes (re-runs `__post_init__`) | "update" an immutable object |

### Hashing and "frozen is shallow"

```python
# Run: dataclass_pitfalls.py
from dataclasses import dataclass

@dataclass(frozen=True)
class Team:
    name: str
    members: list                                  # frozen blocks REBINDING, not mutating the list inside

t = Team("core", ["ana"])
t.members.append("ben")
print("mutated through a 'frozen' object:", t)
try:
    hash(t)
except TypeError as e:
    print("unhashable, because a field is a list:", e)

@dataclass(frozen=True)
class SafeTeam:
    name: str
    members: tuple                                 # immutable all the way down
print("hashable:", hash(SafeTeam("core", ("ana", "ben"))) is not None)

@dataclass                                         # eq=True, NOT frozen: mutable, so Python removes __hash__
class Mutable:
    x: int
try:
    {Mutable(1)}
except TypeError as e:
    print("mutable dataclass in a set:", e)

@dataclass
class Base:
    id: int = 0                                    # a field WITH a default ...

try:
    @dataclass
    class Child(Base):
        name: str                                  # ... followed by one WITHOUT: not allowed
except TypeError as e:
    print("TypeError:", e)

@dataclass(kw_only=True)
class Child2(Base):
    name: str                                      # keyword-only fields escape the ordering rule
print(Child2(name="x"))
```

```text
mutated through a 'frozen' object: Team(name='core', members=['ana', 'ben'])
unhashable, because a field is a list: unhashable type: 'list'
hashable: True
mutable dataclass in a set: unhashable type: 'Mutable'
TypeError: non-default argument 'name' follows default argument
Child2(id=0, name='x')
```

## 2. `__slots__` and `slots=True`

By default every instance carries a `__dict__` (a hash table) for its attributes: flexible, but it costs memory and lets typos create new attributes. Declaring slots fixes the attribute set.

```python
# Run: slots_demo.py
from dataclasses import dataclass

@dataclass(slots=True)
class Point:
    x: int
    y: int

@dataclass
class LoosePoint:
    x: int
    y: int

p, q = Point(1, 2), LoosePoint(1, 2)
print("slotted has __dict__?", hasattr(p, "__dict__"), "| loose has __dict__?", hasattr(q, "__dict__"))

q.z = 3                                            # silently accepted: a typo would be too
try:
    p.z = 3
except AttributeError:
    print("slotted object rejects a new attribute")

class Manual:
    __slots__ = ("a", "b")                         # the hand-written equivalent
    def __init__(self, a, b):
        self.a, self.b = a, b

class Child(Manual):                               # a subclass WITHOUT its own __slots__ gets a __dict__ back
    pass
print("subclass regained __dict__:", hasattr(Child(1, 2), "__dict__"))
```

```text
slotted has __dict__? False | loose has __dict__? True
slotted object rejects a new attribute
subclass regained __dict__: True
```

Trade-offs: **saves memory** (matters for millions of small objects, e.g. parsed records, graph nodes) and prevents attribute typos; **costs**: no dynamic attributes, no `functools.cached_property` (needs `__dict__`), no weak references unless `"__weakref__"` is a slot, a subclass must also declare `__slots__` to stay slotted, and two bases that both have non-empty slots can't be combined. With `@dataclass(slots=True)` the decorator **builds a new class**, so tricks that capture the original class (zero-argument `super()` inside its methods, in some versions before 3.14) can misbehave.

## 3. `Enum`: a closed set of named values

```python
# Run: enum_basics.py
from enum import Enum, IntEnum, StrEnum, Flag, auto

class Status(StrEnum):
    PENDING = auto()                               # StrEnum: auto() yields the lower-cased member name
    PAID = auto()
    SHIPPED = auto()
    CANCELLED = auto()

print(list(Status))
print(Status("shipped") is Status.SHIPPED, "| .name:", Status.PAID.name, "| .value:", Status.PAID.value)
print("is a str:", Status.PAID == "paid", f"| f-string: {Status.PAID}")        # JSON / DB friendly
try:
    Status("refunded")
except ValueError as e:
    print("ValueError:", e)                        # invalid input fails loudly at the boundary

class Color(Enum):
    RED = 1
    CRIMSON = 1                                    # same value => an ALIAS of RED, not a new member
print("alias:", Color.CRIMSON is Color.RED, "| members:", list(Color))

class Level(IntEnum):
    LOW = 1
    HIGH = 2
print("IntEnum leaks int behaviour:", Level.HIGH > Level.LOW, Level.LOW == 1, Level.HIGH + 1)

class Perm(Flag):                                  # bit flags: combine with | and test with `in`
    READ = auto()
    WRITE = auto()
    EXEC = auto()
rw = Perm.READ | Perm.WRITE
print(rw, "| can read:", Perm.READ in rw, "| can exec:", Perm.EXEC in rw)
```

```text
[<Status.PENDING: 'pending'>, <Status.PAID: 'paid'>, <Status.SHIPPED: 'shipped'>, <Status.CANCELLED: 'cancelled'>]
True | .name: PAID | .value: paid
is a str: True | f-string: paid
ValueError: 'refunded' is not a valid Status
alias: True | members: [<Color.RED: 1>]
IntEnum leaks int behaviour: True True 3
Perm.READ|WRITE | can read: True | can exec: False
```

| Type | Use when | Note |
|---|---|---|
| `Enum` | a closed set with no need to equal strings/ints | members are **singletons**: compare with `is`/`==` |
| **`StrEnum`** (3.11) | values cross a boundary as strings (JSON, DB, query params, config) | `Status.PAID == "paid"`; parsing = `Status(value)` |
| `IntEnum` | must interoperate with ints (protocol numbers, legacy codes) | **leaks**: `Level.HIGH + 1` works and `Level.LOW == 1`, undermining type safety |
| `Flag` / `IntFlag` | combinable permissions/options | `|`, `&`, `in` |
| `@enum.unique` | forbid aliases | catches accidental duplicate values |
| `auto()` | don't care about the value | |

Enums can carry **data and behaviour** (methods, properties, extra attributes), so state-machine rules live next to the states.

## 4. Domain model: frozen dataclass + enum + immutable updates

```python
# Run: order_domain.py
from dataclasses import dataclass, replace
from enum import Enum

class Status(Enum):
    PENDING = "pending"
    PAID = "paid"
    SHIPPED = "shipped"
    CANCELLED = "cancelled"

    def can_go_to(self, nxt):                      # behaviour on the enum: the rule lives with the states
        return nxt in _ALLOWED[self]

_ALLOWED = {
    Status.PENDING: {Status.PAID, Status.CANCELLED},
    Status.PAID: {Status.SHIPPED, Status.CANCELLED},
    Status.SHIPPED: set(),
    Status.CANCELLED: set(),
}

class InvalidTransition(Exception):
    pass

@dataclass(frozen=True, slots=True)
class Order:
    id: int
    total_cents: int
    status: Status = Status.PENDING

    def advance(self, nxt: Status) -> "Order":
        if not self.status.can_go_to(nxt):
            raise InvalidTransition(f"{self.status.name} -> {nxt.name}")
        return replace(self, status=nxt)           # immutable update: returns a NEW Order

o1 = Order(1, 5000)
o2 = o1.advance(Status.PAID)
o3 = o2.advance(Status.SHIPPED)
print([o.status.name for o in (o1, o2, o3)], "| o1 untouched:", o1.status.name)
try:
    o3.advance(Status.CANCELLED)
except InvalidTransition as e:
    print("InvalidTransition:", e)
```

```text
['PENDING', 'PAID', 'SHIPPED'] | o1 untouched: PENDING
InvalidTransition: SHIPPED -> CANCELLED
```

Why this shape works: the **illegal transition is impossible to express** without an explicit exception, objects are **safe to share** (no one mutates your order from another thread/task), history is trivially auditable (keep the old versions), and equality/hash are free. This is also the model Pydantic/ORM entities get translated *to and from* at the system boundary ([next section of the plan](../README.md)).

## 5. Which data container?

| | `dict` | `tuple` | `NamedTuple` | `@dataclass` | `TypedDict` | Pydantic `BaseModel` |
|---|---|---|---|---|---|---|
| named fields | keys | no | yes | yes | keys | yes |
| mutable | yes | no | no | yes (or `frozen`) | yes | yes (or frozen) |
| runtime validation | no | no | no | only what you write | **none** (type hint only) | **yes, coerces & validates** |
| methods/behaviour | no | no | yes | yes | no | yes |
| unpacks like a tuple | no | yes | **yes** | no | no | no |
| hashable | no | yes | yes | with `frozen` | no | with `frozen` |
| best for | JSON-ish blobs | tiny anonymous pairs | immutable records, tuple compatibility | **internal domain objects** | typing an existing dict shape (JSON, kwargs) | **untrusted input**, API schemas, LLM structured output |

## 6. Pitfalls

> [!WARNING]
> - **Mutable defaults** (`= []`/`= {}`) → `ValueError`; use `default_factory`.
> - **`eq=True` (default) without `frozen`** makes instances unhashable (`TypeError: unhashable type`); don't put mutable dataclasses in sets/dict keys.
> - **"Frozen" ≠ deeply immutable**: lists/dicts/sets inside stay mutable; use tuples/frozensets/`MappingProxyType`.
> - **Field order with defaults** in subclasses → `non-default argument follows default argument`; use `kw_only=True`.
> - **`order=True` compares field-by-field in declaration order**: reorder fields and you change the sort.
> - **Secrets in `__repr__`**: tokens/passwords appear in logs; use `field(repr=False)`.
> - **`slots=True` surprises**: no `cached_property`, subclass without slots regains `__dict__`, no dynamic attrs, pickling needs care in old versions.
> - **`replace()` re-runs `__init__`/`__post_init__`** (good for validation, but not for `init=False` fields).
> - **`IntEnum`/`StrEnum` equality leaking** (`Level.LOW == 1`) hides bugs where a raw int slips in.
> - **Enum aliases** (same value twice) silently collapse members; `@unique` catches it.
> - **Comparing enum members with `<`** works only for `IntEnum`/`IntFlag`, not plain `Enum`.
> - **Using enums for open sets** (customer-defined categories): that's data, not an Enum.
> - **Dataclass for validated external input**: it doesn't validate or coerce types (`Price("abc")` is accepted); use Pydantic at boundaries.

## 7. Interview Q&A

<details>
<summary><b>Q1.</b> What does <code>@dataclass</code> generate and what are the important options?</summary>

`__init__`, `__repr__`, `__eq__` from the annotated fields, plus optional ordering (`order=True`), hashing, and `__post_init__`. Key options: `frozen` (immutable + hashable), `slots` (no `__dict__`), `kw_only`, `eq`, `order`, and `field(default_factory=..., repr=False, compare=False)`.
</details>

<details>
<summary><b>Q2.</b> Why can't I use a list as a dataclass default?</summary>

A class-level default is shared by all instances (the classic mutable-default bug), so dataclasses raise `ValueError` for list/dict/set defaults. Use `field(default_factory=list)` to create a new list per instance.
</details>

<details>
<summary><b>Q3.</b> How do you model an immutable value object and "modify" it?</summary>

`@dataclass(frozen=True, slots=True)` with only immutable field types (tuples, not lists), validated in `__post_init__`; produce a changed copy with `dataclasses.replace`. Equality and hashing are derived from the fields, so it works as a dict key.
</details>

<details>
<summary><b>Q4.</b> <code>dataclass</code> vs <code>NamedTuple</code> vs <code>TypedDict</code> vs Pydantic?</summary>

Dataclass: mutable-or-frozen domain objects with behaviour, no validation. `NamedTuple`: immutable, tuple-compatible records. `TypedDict`: a static type for plain dicts (no runtime effect). Pydantic: runtime validation and coercion for untrusted input and schemas (APIs, LLM structured output).
</details>

<details>
<summary><b>Q5.</b> What does <code>__slots__</code> do and what does it cost?</summary>

Replaces the per-instance `__dict__` with fixed storage for the named attributes: less memory per object, faster access, and typos can't create attributes. Costs: no dynamic attributes, no `cached_property`, no weakrefs unless `__weakref__` is a slot, subclasses must redeclare slots, and multiple inheritance with non-empty slots conflicts.
</details>

<details>
<summary><b>Q6.</b> When would you use an <code>Enum</code> and which kind?</summary>

For a closed set of states/options: `StrEnum` when the value is serialised as a string (statuses, API fields), `Enum` for pure symbolic constants, `IntEnum` only for int interoperability, `Flag` for combinable permissions. Put transition rules/behaviour on the enum and parse external input with `Status(value)` so invalid data fails at the boundary.
</details>

## 8. Predict the output

<details>
<summary><b>P1.</b> What is printed?</summary>

```python
@dataclass(frozen=True)
class P:
    xs: list
p = P([1])
p.xs.append(2)
print(p)
```

`P(xs=[1, 2])`: frozen only prevents *rebinding* `p.xs`; the list can still be mutated (and `hash(p)` would raise).
</details>

<details>
<summary><b>P2.</b> Does this run?</summary>

```python
@dataclass
class A:
    x: int
print({A(1)})
```

No: `TypeError: unhashable type: 'A'`. `eq=True` without `frozen=True` sets `__hash__` to `None`.
</details>

<details>
<summary><b>P3.</b> What is the output?</summary>

```python
class Color(Enum):
    RED = 1
    CRIMSON = 1
print(len(Color), Color.CRIMSON)
```

`1 Color.RED`: the second name is an alias; only one member exists, and it's named `RED`.
</details>

## Further reading

- Python docs: [`dataclasses`](https://docs.python.org/3/library/dataclasses.html), [`enum`](https://docs.python.org/3/library/enum.html), [`__slots__` (data model)](https://docs.python.org/3/reference/datamodel.html#slots); PEP 557 (dataclasses), PEP 681 (`dataclass_transform`)

---
[↑ Back to section index](README.md)
