# The Data Model: Dunder Methods, MRO & `super()`

> **Level:** SDE-II · **Area:** Python · **Prereqs:** [OOP fundamentals](01-python-oop-fundamentals.md) · **Next:** [`ABC` vs `Protocol`](03-abc-vs-protocol.md)

## TL;DR

- **Dunder ("magic") methods are how your objects plug into the language**: `len(x)` calls `x.__len__()`, `a + b` calls `a.__add__(b)`, `for x in obj` calls `__iter__`, `with obj` calls `__enter__/__exit__`. You rarely call them directly.
- Always define **`__repr__`** (unambiguous, for developers; the fallback for `__str__`). Define **`__eq__` and `__hash__` together**: equal objects must hash equal, and defining `__eq__` alone makes the class **unhashable**.
- In binary operators and comparisons, **return `NotImplemented`** (not `False`, not an exception) for types you don't handle, so Python can try the other operand's method.
- **Multiple inheritance** is resolved by the **MRO** (C3 linearisation). **`super()` means "the next class in the MRO of the *instance*", not "my parent"**, which is what makes cooperative mixins work.
- Implement the **container protocol** (`__len__`, `__getitem__`, `__iter__`, `__contains__`) or inherit from `collections.abc` to get a whole API for free.
- Keep dunder usage **boring and predictable**: operator overloading is for value types (money, vectors); anything surprising belongs in a named method.

## The analogy: plugging into the language's sockets

The language has **sockets**: "can I measure its length?", "can I loop over it?", "can I add it?", "can I print it?". A dunder method is the **plug** you build so your object fits a socket. Python never asks "what class are you?"; it asks "do you have the plug for this socket?", the data-model version of duck typing.

## 1. A value type done right: `Money`

```python
# Run: money_value_object.py
from functools import total_ordering

@total_ordering                                   # derive <=, >, >= from __eq__ and __lt__
class Money:
    def __init__(self, cents, currency="USD"):
        self.cents = cents
        self.currency = currency

    def __repr__(self):                           # for developers/logs: unambiguous, ideally eval-able
        return f"Money({self.cents}, {self.currency!r})"

    def __str__(self):                            # for users
        return f"{self.cents / 100:.2f} {self.currency}"

    def __eq__(self, other):
        if not isinstance(other, Money):
            return NotImplemented                 # NOT False: lets Python try the reflected operation / fall back
        return (self.cents, self.currency) == (other.cents, other.currency)

    def __hash__(self):                           # equal objects MUST have equal hashes
        return hash((self.cents, self.currency))

    def __lt__(self, other):
        if not isinstance(other, Money):
            return NotImplemented
        self._same_currency(other)
        return self.cents < other.cents

    def __add__(self, other):
        if not isinstance(other, Money):
            return NotImplemented
        self._same_currency(other)
        return Money(self.cents + other.cents, self.currency)

    def __radd__(self, other):                    # called for `0 + money`, which makes sum() work
        if other == 0:
            return self
        return NotImplemented

    def __bool__(self):                           # truthiness: zero money is falsy
        return self.cents != 0

    def _same_currency(self, other):
        if self.currency != other.currency:
            raise ValueError(f"currency mismatch: {self.currency} vs {other.currency}")

prices = [Money(250), Money(100), Money(250)]
print(repr(prices[0]), "|", str(prices[0]), "|", f"{prices[0]}")
print("sum:", sum(prices))                        # uses __radd__ for the initial 0
print("sorted:", sorted(prices))
print("set dedupes equal values:", len(set(prices)))
print("max:", max(prices), "| >=:", Money(100) >= Money(100))
print("== with a non-Money:", Money(100) == 100)    # NotImplemented on both sides -> falls back to identity -> False
try:
    Money(100) < 100
except TypeError as e:
    print("ordering with a non-Money -> TypeError")
print("bool(Money(0)):", bool(Money(0)))
```

```text
Money(250, 'USD') | 2.50 USD | 2.50 USD
sum: 6.00 USD
sorted: [Money(100, 'USD'), Money(250, 'USD'), Money(250, 'USD')]
set dedupes equal values: 2
max: 2.50 USD | >=: True
== with a non-Money: False
ordering with a non-Money -> TypeError
bool(Money(0)): False
```

What each piece teaches:

| Dunder | Contract |
|---|---|
| `__repr__` / `__str__` | `repr` for developers/debugging (shown in logs, REPL, containers); `str` for display. Define `__repr__` first; `__str__` defaults to it. |
| `__eq__` + `__hash__` | **equal ⇒ same hash**. Hash only **immutable** fields; a mutable key whose hash changes while stored in a set/dict gets lost. |
| `__lt__` (+ `total_ordering`) | defines ordering for `sorted`, `min`, `max`; return `NotImplemented` for foreign types. |
| `__add__` / `__radd__` | `a + b` tries `a.__add__(b)`; if it returns `NotImplemented`, tries `b.__radd__(a)`. `sum()` starts from `0`, hence `__radd__`. |
| `__bool__` / `__len__` | truthiness: `__bool__`, else `__len__ != 0`, else `True`. |

### Why `__eq__` alone breaks hashing

```python
# Run: eq_without_hash.py
class Point:
    def __init__(self, x, y):
        self.x, self.y = x, y
    def __eq__(self, other):
        return isinstance(other, Point) and (self.x, self.y) == (other.x, other.y)

try:
    {Point(1, 2)}
except TypeError as e:
    print("TypeError:", e)
print("__hash__ is:", Point.__hash__)             # Python set it to None when __eq__ was defined without __hash__
```

```text
TypeError: unhashable type: 'Point'
__hash__ is: None
```

Python does this deliberately: if you change equality but not the hash, the default identity hash would violate "equal ⇒ same hash". For plain value objects, **use `@dataclass(frozen=True)`**, which generates consistent `__eq__`/`__hash__` for you ([note 4](04-dataclasses-enums-and-slots.md)).

## 2. The container protocol: implement a few, get many

```python
# Run: container_protocol.py
from collections.abc import Mapping

class Playlist:
    def __init__(self, *songs):
        self._songs = list(songs)

    def __len__(self):                            # len(p), and truthiness
        return len(self._songs)

    def __getitem__(self, index):                 # p[0], p[1:3], AND the old iteration protocol
        return self._songs[index]

    def __repr__(self):
        return f"Playlist({', '.join(map(repr, self._songs))})"

p = Playlist("a", "b", "c")
print(len(p), p[0], p[1:], "|", list(p), "b" in p, list(reversed(p)))
# only __len__ and __getitem__ were written; iteration, `in` and reversed() fall back to indexing 0, 1, 2...

class Settings(Mapping):                          # inherit the abstract base: implement 3 methods
    def __init__(self, data):
        self._data = dict(data)
    def __getitem__(self, key):
        return self._data[key]
    def __iter__(self):
        return iter(self._data)
    def __len__(self):
        return len(self._data)

s = Settings({"debug": True, "port": 8080})
print(dict(s.items()), s.get("host", "localhost"), "port" in s, list(s.keys()), s == {"debug": True, "port": 8080})
```

```text
3 a ['b', 'c'] | ['a', 'b', 'c'] True ['c', 'b', 'a']
{'debug': True, 'port': 8080} localhost True ['debug', 'port'] True
```

`collections.abc` (`Sequence`, `Mapping`, `MutableMapping`, `Iterable`, `Set`...) are **ABCs with mixin methods**: implement the abstract core, inherit the rest (`.get`, `.items`, `__contains__`, `__eq__`...). They're also the right types for annotations (`Sequence[str]`, not `list[str]`): see [note 5](05-typing-and-generics.md).

## 3. The dunders worth knowing

| Group | Methods | Typical use |
|---|---|---|
| construction | `__new__`, `__init__`, `__del__` | creation, initialisation (avoid `__del__`) |
| display | `__repr__`, `__str__`, `__format__` | logging, `f"{x:spec}"` |
| comparison/hash | `__eq__`, `__lt__`..., `__hash__` | value objects, sorting, dict/set keys |
| arithmetic | `__add__`, `__sub__`, `__mul__`, `__neg__`, reflected `__radd__`, in-place `__iadd__` | numeric/vector/money types |
| container | `__len__`, `__getitem__`, `__setitem__`, `__delitem__`, `__iter__`, `__contains__`, `__reversed__` | collections |
| callable | `__call__` | function-like objects, class-based decorators, strategies with state |
| context manager | `__enter__`/`__exit__` (`__aenter__`/`__aexit__`) | resources, transactions, timers |
| attribute access | `__getattr__`, `__getattribute__`, `__setattr__`, `__delattr__`, descriptors (`__get__`/`__set__`) | proxies, lazy attributes, ORMs (section 16) |
| iteration | `__iter__`, `__next__`, `__aiter__`, `__anext__` | custom iterators, streams |
| subclassing | `__init_subclass__`, `__class_getitem__`, metaclasses | plugin registries, generics (`Foo[int]`) |
| conversion | `__bool__`, `__int__`, `__float__`, `__index__` | coercions |
| copy/pickle | `__copy__`, `__deepcopy__`, `__getstate__`/`__setstate__`, `__reduce__` | customising copying and serialisation |

`__getattr__` is only called when normal lookup **fails** (good for fallbacks and delegation); `__getattribute__` runs on **every** access (powerful and easy to break with infinite recursion).

## 4. Method Resolution Order (MRO) and `super()`

With multiple inheritance, Python linearises the class hierarchy with the **C3 algorithm**: children before parents, parents in the order listed, and a consistent order for the whole graph. `Class.__mro__` shows it. **`super()` returns a proxy that continues the lookup *after the current class in the MRO of `type(self)`*.**

```python
# Run: mro_diamond.py
class A:
    def hello(self):
        return ["A"]

class B(A):
    def hello(self):
        return ["B"] + super().hello()            # "next in line", NOT necessarily A

class C(A):
    def hello(self):
        return ["C"] + super().hello()

class D(B, C):                                    # the diamond
    def hello(self):
        return ["D"] + super().hello()

print("MRO:", [k.__name__ for k in D.__mro__])
print("D().hello():", D().hello())                # every class runs EXACTLY ONCE, in MRO order
print("B().hello():", B().hello())                # for a plain B the next class after B is A, so C is skipped

class X: pass
class Y(X): pass
try:
    class Bad(X, Y):                              # X listed before its own subclass Y: no consistent order exists
        pass
except TypeError as e:
    print("TypeError:", e)
```

```text
MRO: ['D', 'B', 'C', 'A', 'object']
D().hello(): ['D', 'B', 'C', 'A']
B().hello(): ['B', 'A']
TypeError: Cannot create a consistent method resolution
order (MRO) for bases X, Y
```

Takeaways: inside `B.hello`, `super()` reached **`C`** when the instance was a `D`, but **`A`** when it was a `B`. The target depends on the **instance's** MRO. This is *cooperative* multiple inheritance: every class calls `super()` so each runs once. Rules that keep it sane:

- Every cooperating method should **call `super().method(...)`** and accept/forward `**kwargs` (for `__init__`).
- Use `super()` even in single inheritance (so adding a mixin later works).
- Don't mix `super()` with direct `Parent.method(self)` calls in the same hierarchy (that bypasses the MRO and can run classes twice or not at all).
- A `TypeError: Cannot create a consistent method resolution order` means your base-class order contradicts itself: reorder or flatten.

### Mixins: small, single-purpose, cooperative

A **mixin** adds one behaviour, isn't instantiated alone, and cooperates through `super()`. Put mixins **to the left** of the main base so they wrap it:

```python
# Run: mixins.py
class Model:
    def save(self):
        print("  persist to database")
        return "saved"

class ValidationMixin:
    def save(self):
        print("  validate fields")
        return super().save()                     # hand over to the next class in the MRO

class AuditMixin:
    def save(self):
        print("  write audit log")
        return super().save()

class User(AuditMixin, ValidationMixin, Model):   # order = outermost first
    pass

print([k.__name__ for k in User.__mro__])
print("result:", User().save())
```

```text
['User', 'AuditMixin', 'ValidationMixin', 'Model', 'object']
  write audit log
  validate fields
  persist to database
result: saved
```

Mixins are the OOP spelling of the decorator/middleware idea: **AuditMixin → ValidationMixin → Model** is the same chain as `@audit @validate def save`. Prefer **composition** when the behaviours need configuration or state ([note 6](06-composition-and-design-in-practice.md)); mixins suit stateless, orthogonal additions (`JSONSerializableMixin`, `ReprMixin`).

### Cooperative `__init__` with keyword arguments

```python
class Base:
    def __init__(self, **kwargs):
        super().__init__(**kwargs)                # end of the chain: object.__init__ takes no kwargs

class Timestamped(Base):
    def __init__(self, *, created=None, **kwargs):
        super().__init__(**kwargs)                # pass the REST on
        self.created = created

class Named(Base):
    def __init__(self, *, name, **kwargs):
        super().__init__(**kwargs)
        self.name = name

class Doc(Timestamped, Named):
    pass

d = Doc(name="report", created="2026-12-11")      # each class takes its own keywords and forwards the rest
```

Each class consumes the keyword arguments it owns (keyword-only) and forwards the rest, so any order of mixins works.

## 5. Attribute lookup, in one paragraph

`obj.attr` → (1) a **data descriptor** on the type (e.g. a property) wins; (2) else the instance's `__dict__`; (3) else a non-data descriptor/plain attribute on the type, searched along the MRO (functions here become bound methods); (4) else `__getattr__` if defined; (5) else `AttributeError`. That's why properties beat instance attributes of the same name, and why assigning to an instance can shadow a class attribute. The full descriptor story is section 16.

## 6. Pitfalls

> [!WARNING]
> - **`__eq__` without `__hash__`** (unhashable) or a **hash based on mutable fields** (objects vanish from sets after mutation).
> - **Returning `False`/raising instead of `NotImplemented`** in `__eq__`/`__add__`: breaks symmetric comparisons and the reflected-method fallback.
> - **`__eq__` using `type(a) == type(b)` vs `isinstance`**: decide deliberately; `isinstance` allows subclass equality, which can break symmetry.
> - **`__repr__` that raises or is huge**: it's called by debuggers and logging.
> - **Overusing operator overloading** for non-value types (`a + b` meaning "merge workflows").
> - **`super()` mixed with explicit `Parent.__init__(self)`** in a multiple-inheritance hierarchy: some `__init__`s run twice or are skipped.
> - **Mixins that rely on instance attributes they don't set**: document and type the requirement (a Protocol).
> - **Infinite recursion in `__getattribute__`/`__setattr__`**: reach attributes via `object.__getattribute__` / `super()`.
> - **Mutating inside `__hash__`/`__eq__`** or doing slow/IO work there.
> - **Defining `__len__` that returns 0 for a "present but empty" object** and then testing `if obj:` when you meant `if obj is not None`.

## 7. Interview Q&A

<details>
<summary><b>Q1.</b> <code>__repr__</code> vs <code>__str__</code>?</summary>

`__repr__` is the unambiguous developer representation (used by `repr()`, the REPL, logs, and inside containers); `__str__` is the readable user-facing form (`str()`, `print`, f-strings). If only `__repr__` is defined, `str()` uses it, so always define `__repr__` first.
</details>

<details>
<summary><b>Q2.</b> Why does defining <code>__eq__</code> make my class unhashable, and what's the contract?</summary>

Python sets `__hash__ = None` when a class defines `__eq__` without `__hash__`, to avoid breaking the rule "objects that compare equal must have equal hashes". Define `__hash__` over the same immutable fields, or use a frozen dataclass. Hashable keys should be immutable, otherwise they get lost in sets/dicts after mutation.
</details>

<details>
<summary><b>Q3.</b> Why return <code>NotImplemented</code> instead of raising or returning <code>False</code>?</summary>

It tells Python "I don't know how to handle that operand type", so it tries the other operand's reflected method (`__radd__`, `__eq__` on the right) before giving up with `TypeError` (or identity comparison for `==`). Returning `False`/raising defeats that cooperation.
</details>

<details>
<summary><b>Q4.</b> What is the MRO and what does <code>super()</code> actually do?</summary>

The MRO is the C3 linearisation of a class's bases: a consistent order where children precede parents and the listed base order is respected. `super()` returns a proxy that looks up the *next class in the instance's MRO after the current class*, not necessarily the parent. That's what makes diamonds run each class once and mixins compose.
</details>

<details>
<summary><b>Q5.</b> How would you make a class iterable and usable with <code>len</code> and <code>in</code>?</summary>

Implement `__iter__` (returning an iterator, often via a generator), `__len__`, and `__contains__` (or `__getitem__`); or subclass `collections.abc.Sequence`/`Mapping` and implement the abstract core to inherit the rest of the API.
</details>

<details>
<summary><b>Q6.</b> What's the diamond problem in Python?</summary>

When a class inherits from two classes sharing a base, the shared base could be reached twice. Python's C3 MRO orders the classes so each appears once, and cooperative `super()` calls make every method in the diamond run exactly once, in MRO order.
</details>

## 8. Predict the output

<details>
<summary><b>P1.</b> What is printed?</summary>

```python
class A:
    def __init__(self): print("A")
class B(A):
    def __init__(self): print("B"); super().__init__()
class C(A):
    def __init__(self): print("C"); super().__init__()
class D(B, C):
    def __init__(self): print("D"); super().__init__()
D()
```

`D`, `B`, `C`, `A`: MRO order, each once. (`B`'s `super()` goes to `C`, not `A`.)
</details>

<details>
<summary><b>P2.</b> True or False?</summary>

```python
class T:
    def __init__(self, v): self.v = v
    def __eq__(self, o): return self.v == o.v
print(T(1) == T(1), T(1) != T(2))
```

`True True`: `__ne__` is derived from `__eq__`. (But `T(1) == 1` raises `AttributeError`: no `NotImplemented` guard.)
</details>

<details>
<summary><b>P3.</b> Does this raise?</summary>

```python
class Money:
    def __init__(self, c): self.c = c
    def __add__(self, o): return Money(self.c + o.c)
print(sum([Money(1), Money(2)]).c)
```

Yes: `sum` starts with `0 + Money(1)`, so Python calls `int.__add__` (`NotImplemented`) then `Money.__radd__`, which doesn't exist: `TypeError: unsupported operand type(s) for +: 'int' and 'Money'`. Fix: add `__radd__` for `0`, or `sum(..., start=Money(0))`.
</details>

## Further reading

- Python docs: [Data model](https://docs.python.org/3/reference/datamodel.html), [C3 MRO (The Python 2.3 MRO)](https://docs.python.org/3/howto/mro.html), [`collections.abc`](https://docs.python.org/3/library/collections.abc.html), [`functools.total_ordering`](https://docs.python.org/3/library/functools.html#functools.total_ordering)

---
[↑ Back to section index](README.md)
