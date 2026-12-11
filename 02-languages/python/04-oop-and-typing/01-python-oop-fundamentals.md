# Python OOP Fundamentals (for Someone Who Knows Java)

> **Level:** SDE-II · **Area:** Python · **Prereqs:** none · **Next:** [The data model, MRO & `super()`](02-data-model-mro-and-super.md)

## TL;DR

- A class is an **object that makes objects**. Instances hold their data in a **`__dict__`**; attribute lookup is *instance → class → parent classes (MRO)*. There are **no access modifiers**, only conventions.
- **`self` is explicit**, `__init__` *initialises* an already-created object (it isn't "the constructor"; `__new__` creates it), and **Python never calls a parent's `__init__` for you**. Call `super().__init__(...)`.
- Three method kinds: **instance** (`self`), **`@classmethod`** (`cls`: alternative constructors), **`@staticmethod`** (neither: just a namespaced function).
- **Encapsulation is by convention** (`_internal`) plus **`@property`** to add validation later without changing callers. Don't write Java-style `getX()`/`setX()`.
- **Polymorphism is duck typing**: "if it has `.speak()`, I can call `.speak()`". Formal contracts are optional (`ABC`, `Protocol`: [note 3](03-abc-vs-protocol.md)).
- Biggest traps: a **mutable class attribute** shared by all instances, **forgetting `super().__init__()`**, and **overriding `__eq__` without `__hash__`**.
- Prefer **composition** and small functions over deep inheritance; reach for **dataclasses** for plain data ([note 4](04-dataclasses-enums-and-slots.md)).

## The analogy: a blueprint, a factory and a warehouse

The **class** is both the **blueprint** and a **factory** (call it to get a product). Each **instance** is a product with **its own shelf** (`__dict__`) for personal data. Anything not found on the product's own shelf is looked up on the **factory's shelf** (class attributes and methods), then on the **parent factories'** shelves in a fixed order (the MRO). Nothing is locked: anyone can walk in and rearrange shelves, which is why Python relies on **conventions and discipline** instead of `private`.

## 1. Classes, instances, and where data lives

```python
# Run: class_basics.py
class Account:
    bank = "ACME"                       # CLASS attribute: one copy, shared by every instance
    history = []                        # a shared MUTABLE class attribute: a classic bug

    def __init__(self, owner, balance=0):
        self.owner = owner              # INSTANCE attributes: created on self, per object
        self.balance = balance

    def deposit(self, amount):
        self.balance += amount
        self.history.append(("deposit", amount))      # mutates the ONE shared list
        return self

a, b = Account("ana"), Account("ben")
a.deposit(10)
print("ben's history sees ana's deposit:", b.history)

print("same class attribute everywhere:", a.bank is b.bank is Account.bank)
a.bank = "OTHER"                        # assignment through an instance creates an INSTANCE attribute that shadows
print("after a.bank = ...:", a.bank, b.bank, Account.bank)
print("what lives on a:", sorted(vars(a)))

class C:
    n = 0
x = C()
x.n += 1                                # reads the class attr (0), writes a NEW instance attr (1)
print("C.n =", C.n, "| x.n =", x.n)
```

```text
ben's history sees ana's deposit: [('deposit', 10)]
same class attribute everywhere: True
after a.bank = ...: OTHER ACME ACME
what lives on a: ['balance', 'bank', 'owner']
C.n = 0 | x.n = 1
```

Rules:

- **Class attributes** (defined in the class body) are shared and read through instances; **instance attributes** are assigned on `self` (usually in `__init__`).
- **Reading** `obj.x` searches the instance, then the class, then its parents. **Writing** `obj.x = v` *always* writes to the instance, which is how a class attribute gets silently shadowed.
- **Never put a mutable default (list/dict/set) at class level** unless you really want shared state. Create it in `__init__` (`self.history = []`), or use `dataclasses.field(default_factory=list)`.
- Attributes are created by assignment: you can add them anywhere (`obj.new = 1`) and typos create new attributes silently. `__slots__` / `@dataclass(slots=True)` forbid that.

## 2. Three kinds of method

```python
# Run: method_kinds.py
class Temperature:
    def __init__(self, celsius):
        self.celsius = celsius

    def to_fahrenheit(self):                    # instance method: receives the instance as `self`
        return self.celsius * 9 / 5 + 32

    @classmethod
    def from_fahrenheit(cls, f):                # classmethod: receives the CLASS as `cls`
        return cls((f - 32) * 5 / 9)            # an alternative constructor; works for subclasses too

    @staticmethod
    def is_valid(celsius):                      # staticmethod: no self, no cls: just a function in the class's namespace
        return celsius >= -273.15

    def __repr__(self):
        return f"{type(self).__name__}({self.celsius:.1f})"

class Reading(Temperature):
    pass

print(Temperature.from_fahrenheit(212))
print(Reading.from_fahrenheit(32), "<- cls was Reading, so the result is a Reading")
print(Temperature(100).to_fahrenheit(), Temperature.is_valid(-300))
```

```text
Temperature(100.0)
Reading(0.0) <- cls was Reading, so the result is a Reading
212.0 False
```

| Kind | First arg | Use for |
|---|---|---|
| instance method | `self` | behaviour that needs the object's state |
| `@classmethod` | `cls` | **alternative constructors** (`from_json`, `from_env`), factory methods that must respect subclasses, class-level registries |
| `@staticmethod` | none | a helper that logically belongs to the class but touches neither: often better as a **module-level function** |

`obj.method(arg)` is sugar for `Class.method(obj, arg)`: that's why `self` is spelled out in the signature.

## 3. Encapsulation: conventions and `@property`

There are **no `private`/`protected` keywords**:

| Spelling | Meaning |
|---|---|
| `name` | public |
| `_name` | "internal, please don't": a convention that tools and reviewers respect |
| `__name` | **name-mangled** to `_ClassName__name` to avoid accidental clashes in subclasses; *not* real privacy |
| `name_` | avoids clashing with a keyword (`class_`) |

```python
# Run: encapsulation.py
class Circle:
    def __init__(self, radius):
        self.radius = radius                    # goes through the property setter below, so validation also applies here

    @property
    def radius(self):                           # getter: looks like plain attribute access to callers
        return self._radius

    @radius.setter
    def radius(self, value):                    # validation can be ADDED later without changing any caller
        if value < 0:
            raise ValueError("radius must be >= 0")
        self._radius = value

    @property
    def area(self):                             # computed, read-only (no setter)
        return 3.14159 * self._radius ** 2

c = Circle(2)
c.radius = 3
print("area:", round(c.area, 2))
for attempt in (lambda: setattr(c, "radius", -1), lambda: setattr(c, "area", 5)):
    try:
        attempt()
    except (ValueError, AttributeError) as e:
        print(type(e).__name__, "->", e)

class Secretive:
    def __init__(self):
        self.__token = "s3cr3t"                 # mangled, not hidden
        self._internal = 1

s = Secretive()
print(sorted(vars(s)))
print("still reachable:", s._Secretive__token)
```

```text
area: 28.27
ValueError -> radius must be >= 0
AttributeError -> property 'area' of 'Circle' object has no setter
['_Secretive__token', '_internal']
still reachable: s3cr3t
```

- Start with a **plain public attribute**. Convert to a `@property` only when you need validation or computation; the call sites don't change. That's why Python has no `getX()`/`setX()` boilerplate.
- `__name` mangling exists to protect against **subclass collisions**, not to hide data. Prefer a single underscore.
- Properties are computed on every access: keep them cheap and side-effect-free (`@functools.cached_property` for expensive ones; see the [functools note](../02-decorators-and-wrappers/03-functools-toolbox.md)).

## 4. Inheritance, `super()` and polymorphism

```python
# Run: inheritance_polymorphism.py
class Animal:
    def __init__(self, name):
        print(f"  Animal.__init__({name!r})")
        self.name = name

    def speak(self):
        raise NotImplementedError("subclasses must implement speak()")

    def describe(self):                         # template method: uses a hook the subclass provides
        return f"{self.name} says {self.speak()}"

class Dog(Animal):
    def __init__(self, name, tricks):
        super().__init__(name)                  # Python does NOT call the parent __init__ for you
        print("  Dog.__init__")
        self.tricks = tricks

    def speak(self):
        return "woof"

class Cat(Animal):
    def speak(self):
        return "meow"

class Robot:                                    # NOT an Animal: no shared base class at all
    name = "R2"
    def speak(self):
        return "beep"
    def describe(self):
        return f"{self.name} says {self.speak()}"

print("creating a Dog:")
d = Dog("rex", ["sit"])
for thing in [d, Cat("tom"), Robot()]:          # duck typing: anything with describe() works
    print(thing.describe())

print(isinstance(d, Animal), issubclass(Dog, Animal), isinstance(Robot(), Animal))

class Forgetful(Animal):
    def __init__(self, name):
        self.extra = 1                          # forgot super().__init__(name)
    def speak(self):
        return "..."

try:
    Forgetful("x").describe()
except AttributeError as e:
    print("AttributeError ->", e)
```

```text
creating a Dog:
  Animal.__init__('rex')
  Dog.__init__
  Animal.__init__('tom')
rex says woof
tom says meow
R2 says beep
True True False
AttributeError -> 'Forgetful' object has no attribute 'name'
```

- **Overriding** is just defining the same name in the subclass; there is **no `@Override` keyword** (type checkers have `typing.override`, 3.12+, to catch typos).
- **Overloading does not exist**: a second `def f` replaces the first. Use default arguments, `*args/**kwargs`, `functools.singledispatch`, or distinct names/classmethods.
- **Polymorphism needs no common base class.** `Robot` works anywhere an `Animal`-like object is expected because it has the right methods. Use `ABC`/`Protocol` only when you want the contract written down and checked.
- `isinstance(x, Base)` checks the inheritance chain; prefer asking "can it do this?" (try the call or check the capability) over type checks where you can.
- Initialisation order is whatever **you** write: the child's `__init__` runs, and it decides when (and whether) to call `super().__init__`. Convention: call it **first**, so the parent's invariants exist before the child adds to them.

## 5. `__init__` vs `__new__`, and what creates an object

`Class(args)` runs `Class.__new__(Class, args)` (allocates and returns an instance), then, if it returned an instance of `Class`, `instance.__init__(args)` (initialises it). You almost never write `__new__`; it matters for immutable built-in subclasses (`int`, `str`, `tuple`) and for tricks like singletons. **Prefer a module-level instance or a factory function to a `__new__`-based singleton.**

## 6. The four pillars, Python-style

| Pillar | In Python |
|---|---|
| **Encapsulation** | conventions (`_x`), `@property`, modules as the real unit of privacy, `__all__` to define a public API |
| **Abstraction** | `abc.ABC` + `@abstractmethod`, `typing.Protocol`, or simply a documented duck-typed interface |
| **Inheritance** | single and **multiple** inheritance, MRO + `super()`; mixins; but "favour composition" ([note 6](06-composition-and-design-in-practice.md)) |
| **Polymorphism** | **duck typing** (by far the most common), method overriding, operator overloading via dunder methods |

## 7. Java ↔ Python

| Java | Python |
|---|---|
| `private`/`protected`/`public` | convention: `_x`; `__x` mangles; nothing enforced |
| constructor `Foo(...)` | `__init__(self, ...)` initialises; `__new__` allocates |
| implicit `this`, `super(...)` must be first | explicit `self`; `super().__init__(...)` **you** call, wherever you like |
| method overloading | none: default args, `*args`, `singledispatch`, classmethods |
| `interface`, `abstract class` | `typing.Protocol`, `abc.ABC` |
| `final` class/method | `typing.final` (checker only) / `@dataclass(frozen=True)` for fields |
| getters/setters | **`@property`** (start with a public attribute) |
| `static` method / field | `@staticmethod` / class attribute |
| `toString()` | `__repr__` (developer) and `__str__` (user) |
| `equals()` / `hashCode()` | `__eq__` / `__hash__` (same contract; defining `__eq__` alone makes the class **unhashable**) |
| single inheritance + interfaces | **multiple inheritance** with a deterministic MRO |
| `Object` | `object`: every class derives from it |
| `finalize()` / GC | `__del__` exists but isn't reliable: use context managers (`with`) for cleanup |
| fields declared in the class | attributes created on assignment (declare with annotations/dataclass for tools) |
| checked at compile time | duck typing at runtime + optional static checking (mypy/pyright) |

## 8. Pitfalls

> [!WARNING]
> - **Mutable class attribute** (`items = []` in the class body) shared by all instances; likewise a **mutable default argument** (`def __init__(self, items=[])`): use `None` + create inside, or `default_factory`.
> - **Forgetting `super().__init__()`**: parent attributes never get set, giving `AttributeError` later.
> - **Defining `__eq__` without `__hash__`**: instances become unhashable (can't go in sets/dict keys). Define both consistently, or use a frozen dataclass.
> - **Java-style getters/setters** and `@staticmethod` for everything: just use attributes, properties and module functions.
> - **Deep inheritance** for code reuse: hard to follow (and the MRO surprises). Compose instead.
> - **Misusing `__name` as "private"**: it just renames the attribute.
> - **Relying on `__del__`** for cleanup: timing isn't guaranteed; use `with`/`try/finally`.
> - **Shadowing a class attribute through an instance** (`self.count += 1` where `count` is a class attribute) creates a per-instance copy. Use `Class.count += 1` for shared counters.
> - **Overriding a method with a different signature** (breaks callers that use the base type): Liskov Substitution applies in Python too, and checkers flag it.
> - **Typos creating attributes** (`self.balanse = ...`): use `__slots__`/dataclass `slots=True` and a type checker.

## 9. Interview Q&A

<details>
<summary><b>Q1.</b> How does Python do encapsulation without <code>private</code>?</summary>

By convention (`_name` = internal), `@property` to put validation/computation behind attribute syntax, modules as the unit of API (`__all__`), and name mangling (`__name`) only to prevent accidental subclass clashes. Nothing is enforced; reviewers, linters and type checkers do the policing.
</details>

<details>
<summary><b>Q2.</b> Instance vs class attribute, and what's the classic bug?</summary>

Instance attributes live in `obj.__dict__`; class attributes live on the class and are shared. A mutable class attribute (list/dict) is therefore shared by all instances, so mutating it through one instance affects all. Also assigning through an instance creates a new instance attribute that shadows the class one (`self.count += 1`).
</details>

<details>
<summary><b>Q3.</b> <code>@classmethod</code> vs <code>@staticmethod</code> vs instance method?</summary>

Instance methods get `self`; classmethods get `cls` (use for alternative constructors/factories that must work for subclasses); staticmethods get nothing and are plain functions namespaced in the class (often better as module functions).
</details>

<details>
<summary><b>Q4.</b> Does Python call the parent constructor automatically?</summary>

No. If a subclass defines `__init__`, it must call `super().__init__(...)` itself, otherwise the parent's initialisation is skipped. If the subclass defines no `__init__`, the parent's is inherited and used.
</details>

<details>
<summary><b>Q5.</b> Does Python support method overloading?</summary>

Not by signature: a later `def` with the same name replaces the earlier one. Achieve the effect with default/keyword args, `*args`, `functools.singledispatch(method)`, or separate named constructors (`from_x` classmethods). Operators are "overloaded" through dunder methods.
</details>

<details>
<summary><b>Q6.</b> What is duck typing and what are its costs?</summary>

Behavioural polymorphism: an object is usable if it has the needed methods, regardless of its class. It keeps code flexible and decoupled, but errors appear at runtime (`AttributeError`) rather than at compile time, so you add type hints with `Protocol` and a checker to get the safety back.
</details>

<details>
<summary><b>Q7.</b> What's the difference between <code>__init__</code> and <code>__new__</code>?</summary>

`__new__` is a static factory that creates and returns the instance; `__init__` then initialises that instance. Override `__new__` only for immutable-type subclasses or instance control (e.g. caching, singletons).
</details>

## 10. Predict the output

<details>
<summary><b>P1.</b> What is printed?</summary>

```python
class A:
    items = []
    def add(self, x):
        self.items.append(x)

a, b = A(), A()
a.add(1)
print(b.items)
```

`[1]`: `items` is one list on the class, shared by both instances.
</details>

<details>
<summary><b>P2.</b> What is printed?</summary>

```python
class A:
    count = 0
    def hit(self):
        self.count += 1

x, y = A(), A()
x.hit(); x.hit(); y.hit()
print(A.count, x.count, y.count)
```

`0 2 1`: `self.count += 1` reads the class value but **writes an instance attribute**, so the class attribute never changes.
</details>

<details>
<summary><b>P3.</b> What happens?</summary>

```python
class P:
    def __init__(self):
        self.x = 1
class C(P):
    def __init__(self):
        self.y = 2
print(C().x)
```

`AttributeError: 'C' object has no attribute 'x'`: `C.__init__` never called `super().__init__()`.
</details>

<details>
<summary><b>P4.</b> Is the set built?</summary>

```python
class Point:
    def __init__(self, x): self.x = x
    def __eq__(self, other): return self.x == other.x
print({Point(1)})
```

No: `TypeError: unhashable type: 'Point'`. Defining `__eq__` without `__hash__` sets `__hash__` to `None`.
</details>

## Further reading

- Python docs: [Classes tutorial](https://docs.python.org/3/tutorial/classes.html), [Data model](https://docs.python.org/3/reference/datamodel.html), [`property`](https://docs.python.org/3/library/functions.html#property); Java comparison: [OOP & polymorphism in Java](../../java/01-java-basics/04-oop-polymorphism.md)

---
[↑ Back to section index](README.md)
