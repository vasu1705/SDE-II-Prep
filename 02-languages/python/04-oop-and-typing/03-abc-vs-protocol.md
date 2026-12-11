# `abc.ABC` vs `typing.Protocol`: Nominal vs Structural Contracts

> **Level:** SDE-II · **Area:** Python · **Prereqs:** [OOP fundamentals](01-python-oop-fundamentals.md), [data model](02-data-model-mro-and-super.md) · **Next:** [Dataclasses, enums & `__slots__`](04-dataclasses-enums-and-slots.md)

## TL;DR

- Python's default is **duck typing**: no declared contract. `ABC` and `Protocol` are two ways to *write the contract down*.
- **`abc.ABC` + `@abstractmethod` = nominal typing**: a class must **explicitly inherit** to count. **Enforced at runtime**: you can't instantiate a subclass that leaves abstract methods unimplemented. Can carry **shared concrete code** (template methods).
- **`typing.Protocol` = structural typing**: any class with the right methods/attributes **matches, with no inheritance**. Checked by **mypy/pyright** (static), **not enforced at runtime** (unless `@runtime_checkable`, which only checks that names exist).
- **Rule of thumb:** use a **`Protocol` for the interface a *consumer* needs** (dependency injection, third-party types, test fakes); use an **`ABC` when you own a family of classes that share implementation and you want a hard "must implement" at instantiation** (plugin base classes, frameworks).
- Java mapping: `interface` ≈ `Protocol` (but implemented *implicitly*), `abstract class` ≈ `ABC`. Python's `collections.abc` types (`Iterable`, `Sequence`, `Mapping`) are ABCs *and* are recognised structurally for the simple ones.

## The analogy: a job description vs a licence

An **ABC** is a **licence**: you must be *registered* (inherit) as a "PaymentGateway" and the registry refuses to issue the licence until every required skill is filled in. A **Protocol** is a **job description**: "needs someone who can `send(to, message)`". Anyone who can do the job is hired, whatever their CV (class hierarchy) says; the check happens at **review time** (the type checker), not at the door.

## 1. `ABC` and `@abstractmethod`

```python
# Run: abc_basics.py
from abc import ABC, abstractmethod

class PaymentGateway(ABC):
    @abstractmethod
    def charge(self, cents: int) -> str: ...

    @property
    @abstractmethod
    def name(self) -> str: ...                              # abstract PROPERTY: stack @property outside @abstractmethod

    def charge_dollars(self, dollars: float) -> str:        # concrete method built on the abstract one (template method)
        return self.charge(round(dollars * 100))

class Stripe(PaymentGateway):
    name = "stripe"                                         # a plain class attribute satisfies the abstract property
    def charge(self, cents: int) -> str:
        return f"{self.name}: charged {cents}"

class Incomplete(PaymentGateway):
    name = "incomplete"                                     # forgot charge()

for cls in (PaymentGateway, Incomplete):
    try:
        cls()
    except TypeError:
        print(f"cannot instantiate {cls.__name__}; still abstract: {sorted(cls.__abstractmethods__)}")

print(Stripe().charge_dollars(12.5))

class LegacyGateway:                                        # unrelated class: no inheritance
    def charge(self, cents):
        return "legacy"

PaymentGateway.register(LegacyGateway)                      # "virtual subclass": declared compatible without inheriting
print("virtual subclass:", isinstance(LegacyGateway(), PaymentGateway), issubclass(LegacyGateway, PaymentGateway))
```

```text
cannot instantiate PaymentGateway; still abstract: ['charge', 'name']
cannot instantiate Incomplete; still abstract: ['charge']
stripe: charged 1250
virtual subclass: True True
```

Facts:

- The check happens at **instantiation**, via the `ABCMeta` metaclass: a class whose `__abstractmethods__` is non-empty can't be created. Merely *defining* an incomplete subclass is fine.
- Abstract methods **may have a body**, callable through `super()`, so subclasses can extend rather than replace.
- `register()` creates a **virtual subclass**: `isinstance` returns `True`, but **nothing is enforced** and the class doesn't inherit any methods. It exists for retro-fitting third-party classes.
- ABCs can define **`__subclasshook__`** to make `isinstance` structural; that's how `collections.abc.Iterable` and `Sized` recognise any class with `__iter__`/`__len__`.
- An ABC with only abstract methods is Python's "interface"; mixing abstract and concrete methods gives the Java *abstract class*.

## 2. `Protocol`: structural typing and dependency injection

```python
# Run: protocol_basics.py
from typing import Protocol, runtime_checkable

class Notifier(Protocol):                                   # the consumer's requirement, nothing more
    def send(self, to: str, message: str) -> None: ...

class EmailNotifier:                                        # NOTE: no inheritance from Notifier anywhere
    def send(self, to: str, message: str) -> None:
        print(f"  email to {to}: {message}")

class SmsNotifier:
    def send(self, to: str, message: str) -> None:
        print(f"  sms to {to}: {message}")

class FakeNotifier:                                         # a test double: no mocking library needed
    def __init__(self) -> None:
        self.sent: list[tuple[str, str]] = []
    def send(self, to: str, message: str) -> None:
        self.sent.append((to, message))

class AlertService:
    def __init__(self, notifier: Notifier) -> None:         # depends on the PROTOCOL, not on a concrete class
        self._notifier = notifier
    def alert(self, user: str, text: str) -> None:
        self._notifier.send(user, f"ALERT: {text}")

for channel in (EmailNotifier(), SmsNotifier()):
    AlertService(channel).alert("ana", "disk full")
fake = FakeNotifier()
AlertService(fake).alert("ben", "cpu high")
print("fake recorded:", fake.sent)

@runtime_checkable                                          # allows isinstance(); checks that the NAMES exist, nothing else
class SupportsClose(Protocol):
    def close(self) -> None: ...

class File:
    def close(self) -> None: ...

class Imposter:
    close = 42                                              # has an attribute named close, but it isn't callable

print("isinstance checks:", isinstance(File(), SupportsClose), isinstance(object(), SupportsClose),
      isinstance(Imposter(), SupportsClose))
```

```text
  email to ana: ALERT: disk full
  sms to ana: ALERT: disk full
fake recorded: [('ben', 'ALERT: cpu high')]
isinstance checks: True False True
```

At runtime nothing stops you passing the wrong object; the safety comes from the **type checker**. Probing the file above with mypy (`--strict`), using two classes that *don't* satisfy `Notifier`:

```python
class NoSend:
    def deliver(self, to: str, message: str) -> None: ...      # wrong method name

class WrongSignature:
    def send(self, to: str) -> None: ...                       # missing a parameter

AlertService(NoSend())
AlertService(WrongSignature())
```

```text
protocol_basics.py:52: error: Argument 1 to "AlertService" has incompatible type "NoSend"; expected "Notifier"  [arg-type]
protocol_basics.py:53: error: Argument 1 to "AlertService" has incompatible type "WrongSignature"; expected "Notifier"  [arg-type]
protocol_basics.py:53: note: Following member(s) of "WrongSignature" have conflicts:
protocol_basics.py:53: note:     Expected:
protocol_basics.py:53: note:         def send(self, to: str, message: str) -> None
protocol_basics.py:53: note:     Got:
protocol_basics.py:53: note:         def send(self, to: str) -> None
Found 2 errors in 1 file (checked 1 source file)
```

The original block itself is clean under `mypy --strict`; only the two bad classes are reported.

What `Protocol` gives you in practice:

- **Dependency inversion without inheritance**: `AlertService` declares what it needs; `EmailNotifier` never imports it. Third-party classes (a Boto client, an SDK) can satisfy your protocol without being modified.
- **Test fakes are trivial**: a 5-line class beats mock-patching. The structure is checked statically, so a fake that drifts from the real interface is caught.
- `@runtime_checkable` is a **weak, name-only check** (it can't verify signatures or types, as `Imposter` shows), and costs more than a normal `isinstance`. Use it for dispatch on capabilities (`if isinstance(x, SupportsClose): x.close()`), not for validation.
- Protocols can declare **attributes** (`name: str`), be **generic** (`Repository[T]`, [note 5](05-typing-and-generics.md)), and extend other protocols. A class may *explicitly* inherit from a protocol too (to get its default methods and an eager "you forgot to implement" check by the type checker).

## 3. Choosing: ABC vs Protocol vs plain duck typing

| Question | `ABC` | `Protocol` | duck typing (no declaration) |
|---|---|---|---|
| must implementers inherit? | **yes** (or `register`) | **no** | no |
| enforced at runtime? | **yes**, can't instantiate incomplete subclass | **no** (static only; `isinstance` is name-only) | no |
| enforced statically? | yes (nominal) | **yes (structural)** | no |
| can share concrete code? | **yes** (template methods, mixin behaviour) | only if classes inherit it explicitly | n/a |
| works for classes you can't modify (third-party)? | only via `register` (no static effect) | **yes** | yes |
| best for | plugin/base-class hierarchies you own; frameworks; "template method" | **consumer-defined interfaces, DI, test fakes, library boundaries** | small scripts, internal one-offs |
| cost | inheritance coupling; metaclass | none at runtime | no safety net |

**Heuristics**

1. **Default to `Protocol` for dependencies** a function/class receives (`Notifier`, `Clock`, `Repository`, `HttpClient`). It keeps the consumer decoupled and makes fakes trivial.
2. Use an **`ABC`** when you provide **shared behaviour** that subclasses build on, when you want **instantiation to fail loudly** for incomplete plugins, or when you own the hierarchy (`BaseCommand`, `Strategy` with a template method).
3. **Don't declare anything** for a single implementation that has no reason to vary.
4. Prefer the **narrowest** interface: a function needing only `read()` should accept a protocol with only `read()` (the Interface Segregation Principle), not your whole `Storage` class.
5. For *data* shapes use `dataclass`/`TypedDict`/Pydantic ([note 4](04-dataclasses-enums-and-slots.md)); Protocols describe *behaviour*.

## 4. Java ↔ Python

| Java | Python |
|---|---|
| `interface Notifier { void send(...); }` + `class Email implements Notifier` | `Protocol` (no `implements`: structural) **or** an `ABC` with only abstract methods (explicit `class Email(Notifier)`) |
| abstract class with some implemented methods | `ABC` with concrete + `@abstractmethod` methods |
| default methods on interfaces | concrete methods on an ABC / explicit Protocol subclass |
| compile-time "class doesn't implement method" | `TypeError` at instantiation (ABC) / checker error (Protocol) |
| `instanceof` on an interface | `isinstance(x, SomeABC)`; for Protocols only with `@runtime_checkable` |
| sealed interfaces | `Enum`, `Union[A, B]` + `match`/`assert_never`, `typing.final`: no built-in "sealed" |
| `Comparable<T>`, `Iterable<T>` | `__lt__` protocol (`SupportsLessThan` pattern), `collections.abc.Iterable[T]` |

## 5. Pitfalls

> [!WARNING]
> - **Thinking a `Protocol` is enforced at runtime.** Without a type checker in CI, a Protocol is documentation. Run mypy/pyright.
> - **`@runtime_checkable` is name-only**: `isinstance` can't check signatures or attribute types and is slower than a plain `isinstance`.
> - **Forgetting `@abstractmethod`** (or the `ABC` base): a method that just `raise NotImplementedError` is only caught when *called*, not at instantiation.
> - **`ABC` for everything**: inheritance coupling and metaclass for a 1-method interface; a Protocol or just a `Callable` type is lighter. Often a **function** (`Callable[[str, str], None]`) is the interface.
> - **Fat interfaces**: a Protocol with 12 methods forces fakes to implement 12 methods. Split it.
> - **`register()` as a substitute for implementing**: no enforcement, no inherited behaviour.
> - **Changing a Protocol member's signature** silently breaks structural implementers you don't control; version your interfaces.
> - **Abstract class instantiated through a classmethod or factory** isn't any safer: the `TypeError` still fires, but later than you'd like.
> - **Mixing a Protocol into a hierarchy as a normal base** without understanding it changes how the checker treats members (explicit inheritance ⇒ you inherit its default method bodies).

## 6. Interview Q&A

<details>
<summary><b>Q1.</b> <code>ABC</code> vs <code>Protocol</code>: what's the difference and when do you choose each?</summary>

ABC = nominal: a class must inherit (or be registered) and instantiation fails at runtime if abstract methods are missing; it can hold shared implementation. Protocol = structural: any class with the right members satisfies it without inheriting; enforced by static checkers, not at runtime. Choose Protocols for consumer-side dependencies, third-party types and test fakes; ABCs for hierarchies you own with shared behaviour and a hard "must implement" contract.
</details>

<details>
<summary><b>Q2.</b> What is structural subtyping and why is it good for testing?</summary>

Compatibility determined by shape (members and signatures) rather than declared inheritance. A fake that has the same methods satisfies the dependency automatically, so you inject a 5-line fake instead of patching, and the checker verifies it matches the real interface.
</details>

<details>
<summary><b>Q3.</b> What does <code>@runtime_checkable</code> actually check?</summary>

Only that the attributes/methods named in the protocol exist on the object (`isinstance`); not signatures, types or whether they're callable. It's for capability dispatch, not validation.
</details>

<details>
<summary><b>Q4.</b> When does an abstract-method error appear?</summary>

At **instantiation**: `TypeError: Can't instantiate abstract class X ...` (listing the missing methods). Defining the incomplete subclass is fine, and calling a class-level method on it works.
</details>

<details>
<summary><b>Q5.</b> How would you design a pluggable notification system in Python?</summary>

A `Notifier` **Protocol** (`send(to, message)`), concrete channels (Email, SMS, Slack) that implement it without inheriting, a service that takes a `Notifier` (or a list) via its constructor, a fake for tests, and, if channels share lots of behaviour (retry, formatting), a small `ABC` base or composition with a retry decorator for the shared part.
</details>

<details>
<summary><b>Q6.</b> Why is <code>isinstance(x, collections.abc.Iterable)</code> true for a class that never inherited from it?</summary>

`Iterable` defines `__subclasshook__`, which returns `True` for any class that has an `__iter__` method: a structural check implemented by the ABC machinery itself. `Protocol` generalises this for user-defined interfaces.
</details>

## 7. Predict the output

<details>
<summary><b>P1.</b> Which line raises?</summary>

```python
from abc import ABC, abstractmethod
class Shape(ABC):
    @abstractmethod
    def area(self): ...
class Square(Shape):
    pass
print("defined")
s = Square()
```

`defined` is printed; `Square()` raises `TypeError` (abstract method `area` not implemented). Definition is allowed, instantiation is not.
</details>

<details>
<summary><b>P2.</b> What does this print?</summary>

```python
from typing import Protocol, runtime_checkable
@runtime_checkable
class Closeable(Protocol):
    def close(self) -> None: ...
class A:
    def close(self, force): ...       # different signature
print(isinstance(A(), Closeable))
```

`True`: the runtime check only looks for a member named `close`. A static checker would flag `A` as not matching if it were passed where `close(self) -> None` is required.
</details>

<details>
<summary><b>P3.</b> Is the base class instantiable?</summary>

```python
from abc import ABC
class Base(ABC):
    def hello(self): return "hi"
print(Base().hello())
```

Yes: prints `hi`. A class is only abstract if it has at least one **abstract method**; inheriting from `ABC` alone isn't enough.
</details>

## Further reading

- Python docs: [`abc`](https://docs.python.org/3/library/abc.html), [`typing.Protocol`](https://docs.python.org/3/library/typing.html#typing.Protocol); PEP 544 (Protocols); mypy docs: [Protocols and structural subtyping](https://mypy.readthedocs.io/en/stable/protocols.html); Java comparison: [OOP & polymorphism](../../java/01-java-basics/04-oop-polymorphism.md)

---
[↑ Back to section index](README.md)
