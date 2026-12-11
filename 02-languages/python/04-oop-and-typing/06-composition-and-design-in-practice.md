# Composition, Dependency Injection & Design in Practice

> **Level:** SDE-II · **Area:** Python · **Prereqs:** [ABC vs Protocol](03-abc-vs-protocol.md), [dataclasses & enums](04-dataclasses-enums-and-slots.md), [typing & generics](05-typing-and-generics.md) · **Next:** section 5 (data models) in the [Python plan](../README.md)

## TL;DR

- **Favour composition over inheritance**: "has-a" with small collaborators beats deep "is-a" trees. Inherit for genuine substitutability (Liskov), compose for reuse.
- **Dependency injection in Python is just constructor arguments** typed with a `Protocol` or `Callable`. No container framework needed; wire dependencies in one place (the composition root: `main()`, an app factory, a FastAPI `Depends`).
- **Functions are first-class**: a strategy is often a `Callable`, not a class hierarchy. A class is warranted when there is state or several related operations.
- **SOLID maps cleanly**: SRP (small classes/modules), OCP (new behaviour = new class implementing a Protocol), LSP (subclass honours the base's contract), ISP (narrow Protocols), DIP (depend on Protocols, not concretes).
- **Test seams come from injection**: pass a fake `Clock`, `Repository`, `Notifier`; reserve `unittest.mock`/`monkeypatch` for code you can't restructure.
- **Layer the model**: validated boundary objects (Pydantic) → immutable domain objects (frozen dataclasses/enums) → services depending on Protocols → adapters (DB, HTTP) implementing them.

## The analogy: LEGO vs a carved statue

Inheritance is a **statue carved from one block**: each subclass is a further cut into the same stone; changing the base chips everything. Composition is **LEGO**: a service snaps together a repository, a clock and a notifier, and you swap any brick (a fake in tests, a different vendor in production) without touching the rest.

## 1. Composition vs inheritance: the same feature both ways

```python
# Run: inheritance_vs_composition.py
# Inheritance: reuse by subclassing. Every new combination needs a new class.
class Notifier:
    def send(self, msg):
        return f"plain: {msg}"

class RetryingNotifier(Notifier):
    def send(self, msg):
        for attempt in (1, 2, 3):
            try:
                return super().send(msg)
            except ConnectionError:
                pass
        raise ConnectionError("gave up")

class LoggingRetryingNotifier(RetryingNotifier):          # ...and an explosion of combinations follows
    def send(self, msg):
        print("  log:", msg)
        return super().send(msg)

# Composition: each concern is a small wrapper around anything with .send()
class Email:
    def send(self, msg):
        return f"email: {msg}"

class Retrying:
    def __init__(self, inner, attempts=3):
        self.inner, self.attempts = inner, attempts
    def send(self, msg):
        last = None
        for _ in range(self.attempts):
            try:
                return self.inner.send(msg)
            except ConnectionError as e:
                last = e
        raise last

class Logged:
    def __init__(self, inner):
        self.inner = inner
    def send(self, msg):
        print("  log:", msg)
        return self.inner.send(msg)

print(LoggingRetryingNotifier().send("hi"))
notifier = Logged(Retrying(Email()))                     # any combination, any order, built at the composition root
print(notifier.send("hi"))
```

```text
  log: hi
plain: hi
  log: hi
email: hi
```

This is the **decorator/wrapper pattern** (the object version of [section 2](../02-decorators-and-wrappers/README.md)): `Logged`, `Retrying` and `Email` can be reordered, reused with other senders, and tested one at a time.

When inheritance **is** right: a genuine *is-a* where every subclass can be used wherever the base is expected, the base is designed for extension (template method, abstract hooks), or you are extending a framework class that requires it (`Exception`, `unittest.TestCase`, `Enum`).

## 2. Dependency injection with Protocols (and no framework)

```python
# Run: dependency_injection.py
from dataclasses import dataclass, field
from datetime import datetime, timedelta
from typing import Protocol

class Clock(Protocol):
    def now(self) -> datetime: ...

class UserRepo(Protocol):
    def get(self, user_id: int) -> "User | None": ...
    def save(self, user: "User") -> None: ...

class Mailer(Protocol):
    def send(self, to: str, subject: str) -> None: ...

@dataclass
class User:
    id: int
    email: str
    trial_ends: datetime

class TrialService:
    def __init__(self, users: UserRepo, mailer: Mailer, clock: Clock) -> None:   # all collaborators are injected
        self._users, self._mailer, self._clock = users, mailer, clock

    def extend_trial(self, user_id: int, days: int) -> User:
        user = self._users.get(user_id)
        if user is None:
            raise LookupError(f"no user {user_id}")
        if user.trial_ends < self._clock.now():
            raise ValueError("trial already expired")
        user.trial_ends += timedelta(days=days)
        self._users.save(user)
        self._mailer.send(user.email, f"Trial extended to {user.trial_ends:%Y-%m-%d}")
        return user

# Production-ish adapters
class SystemClock:
    def now(self) -> datetime:
        return datetime(2026, 12, 11)                    # fixed so this demo's output is stable; real code: datetime.now()

class DictRepo:
    def __init__(self, *users: User) -> None:
        self._d = {u.id: u for u in users}
    def get(self, user_id: int) -> User | None:
        return self._d.get(user_id)
    def save(self, user: User) -> None:
        self._d[user.id] = user

# Test double: records calls, no mocking library
@dataclass
class FakeMailer:
    sent: list[tuple[str, str]] = field(default_factory=list)
    def send(self, to: str, subject: str) -> None:
        self.sent.append((to, subject))

now = datetime(2026, 12, 11)
repo = DictRepo(User(1, "ana@example.com", now + timedelta(days=3)), User(2, "old@example.com", now - timedelta(days=1)))
mailer = FakeMailer()
service = TrialService(repo, mailer, SystemClock())      # the composition root: the only place that knows concrete classes

print(service.extend_trial(1, 7).trial_ends.date(), "| mails:", mailer.sent)
try:
    service.extend_trial(2, 7)
except ValueError as e:
    print("ValueError:", e)
try:
    service.extend_trial(9, 7)
except LookupError as e:
    print("LookupError:", e)
```

```text
2026-12-21 | mails: [('ana@example.com', 'Trial extended to 2026-12-21')]
ValueError: trial already expired
LookupError: no user 9
```

Why it's testable without patching: time (`Clock`), storage (`UserRepo`) and email (`Mailer`) are all arguments, so a test passes a fixed clock, an in-memory repo and a recording mailer, and asserts on `mailer.sent`. The type checker verifies the fakes match the interface.

### Where to wire things

| Context | Composition root |
|---|---|
| script / CLI | `main()` builds objects and passes them down |
| FastAPI | `Depends(get_service)` providers; override with `app.dependency_overrides` in tests |
| Django | settings + service modules; avoid hidden globals |
| LLM apps | build the client (`AsyncAnthropic()`), wrap it in your own `LLM` Protocol, inject into agents so tests use a canned fake |

A DI **container library** (e.g. `dependency-injector`) is rarely justified in Python; plain constructors scale a long way.

## 3. Strategy: a callable or a Protocol, not always a class hierarchy

```python
# Run: strategy_callable.py
from collections.abc import Callable
from dataclasses import dataclass

Discount = Callable[[int], int]                          # cents in, cents out: the whole "interface"

def no_discount(cents: int) -> int:
    return cents

def percent_off(pct: int) -> Discount:                   # a factory returning a configured strategy (closure)
    def apply(cents: int) -> int:
        return cents * (100 - pct) // 100
    return apply

@dataclass(frozen=True)
class FlatOff:                                           # a callable OBJECT: use when the strategy needs state/config/repr
    cents_off: int
    def __call__(self, cents: int) -> int:
        return max(0, cents - self.cents_off)

def checkout(total: int, discount: Discount = no_discount) -> int:
    return discount(total)

print(checkout(10_000), checkout(10_000, percent_off(15)), checkout(10_000, FlatOff(2_500)), checkout(10_000, lambda c: c // 2))
```

```text
10000 8500 7500 5000
```

Java needs an interface plus classes for each strategy; in Python a function (or a small callable dataclass) is the strategy. Use a **Protocol** when the strategy has **several methods** or you want a named, documented contract.

## 4. SOLID, translated

| Principle | Python practice |
|---|---|
| **S**ingle responsibility | small modules and classes; the service above doesn't do I/O itself |
| **O**pen/closed | add a new class implementing the Protocol (or a new function) instead of editing an `if/elif` chain; registries via `__init_subclass__` or a dict of callables |
| **L**iskov substitution | a subclass accepts at least what the base accepts and returns at least what it promises; don't override to raise `NotImplementedError`; checkers flag incompatible overrides |
| **I**nterface segregation | **narrow Protocols** (`SupportsRead`, `Clock`), not one fat `Storage` interface |
| **D**ependency inversion | high-level code depends on a Protocol it defines; adapters (DB, HTTP, SDK) implement it |

Also useful: **"make illegal states unrepresentable"** (enums + frozen dataclasses from [note 4](04-dataclasses-enums-and-slots.md)), **tell don't ask** (put the rule on the object that owns the data), and **Law of Demeter** (avoid `a.b.c.d()` chains).

## 5. A layered model for an API/LLM service

```text
HTTP / queue / LLM output ─► boundary models (Pydantic: validate & coerce untrusted input)
                                   │ convert
                                   ▼
                    domain objects (frozen dataclasses, Enums, value objects)
                                   │ used by
                                   ▼
                      services (plain classes; depend on Protocols)
                                   │ call through Protocols
                                   ▼
        adapters: SQL repo · HTTP client · Anthropic SDK wrapper · message queue
```

- **Validate once at the edge**, then pass trusted typed objects inwards; inner code doesn't re-validate.
- **Wrap vendor SDKs** behind your own small Protocol (`generate(prompt) -> str`). Swapping providers, adding retries, caching or logging and **faking the model in tests** then touch one adapter.
- Keep **I/O at the edges** and logic pure (functions of values): the pure core is trivial to test and safe across threads/tasks ([section 6](../06-threads-and-processes/README.md) and [7](../07-asyncio/README.md)).

## 6. Pitfalls

> [!WARNING]
> - **Inheriting for code reuse** (`class Report(dict)`, `class Service(Base)` just to borrow helpers): compose or use module functions.
> - **Deep hierarchies / "god" base classes** that every subclass must understand; changes ripple.
> - **Multiple inheritance with state** (mixins with `__init__` and attributes): fragile MRO coupling.
> - **Hidden globals/singletons** (module-level clients, `datetime.now()` inside logic): untestable. Inject them.
> - **Patching everything with `mock.patch`** because code constructs its own dependencies; refactor to injection instead.
> - **Interfaces with one implementation "just in case"**: abstraction without a second use or a test seam is noise.
> - **Fat Protocols/ABCs**: force fakes to implement unused methods.
> - **Service locators / DI containers** that hide where dependencies come from.
> - **Anaemic vs overstuffed objects**: put invariants on the type that owns them, but don't make domain objects do I/O.
> - **Violating Liskov** by overriding with stricter preconditions or `NotImplementedError`.
> - **Leaking ORM/SDK types** through your whole codebase: convert at the adapter.

## 7. Interview Q&A

<details>
<summary><b>Q1.</b> Composition vs inheritance: how do you decide?</summary>

Inherit only for a true substitutable *is-a*, or when a framework requires it. Otherwise compose: hold a collaborator and delegate. Composition avoids tight coupling, MRO surprises and class explosion (retry × logging × auth), and lets you swap parts at runtime and in tests.
</details>

<details>
<summary><b>Q2.</b> How do you do dependency injection in Python?</summary>

Pass collaborators into constructors/functions, typed with `Protocol`s or `Callable`s, and wire the concrete objects at one composition root (`main`, an app factory, FastAPI's `Depends`). Tests inject fakes. No DI container is needed in most Python code.
</details>

<details>
<summary><b>Q3.</b> How would you make code that calls <code>datetime.now()</code> or an HTTP API testable?</summary>

Introduce a small interface (`Clock`, `HttpClient`) injected into the class; production passes the real implementation, tests pass a fixed clock or a fake that returns canned responses. Use `monkeypatch`/`mock.patch` only when you can't change the code.
</details>

<details>
<summary><b>Q4.</b> Strategy pattern in Python?</summary>

A `Callable` type alias (functions, lambdas, closures, callable dataclasses) when one operation is varied; a `Protocol` when the strategy has several methods. No class hierarchy is required.
</details>

<details>
<summary><b>Q5.</b> How does Liskov substitution apply to Python?</summary>

A subclass must work anywhere the base is expected: same or wider accepted inputs, same or narrower outputs, no new exceptions the base doesn't document. Type checkers enforce signature compatibility on overrides; behavioural LSP you enforce with tests and design.
</details>

<details>
<summary><b>Q6.</b> How do you structure an LLM-backed service for testability?</summary>

Define a narrow `LLM` Protocol (`async def complete(prompt) -> str`), implement it with the vendor SDK in one adapter (retries, timeouts, logging there), inject it into the service, and use a scripted fake in tests; validate model output with a schema at the boundary before domain code sees it.
</details>

## 8. Predict the output

<details>
<summary><b>P1.</b> What does this print?</summary>

```python
class A:
    def __init__(self, dep): self.dep = dep
class B:
    pass
a = A(B())
b = A(B())
print(a.dep is b.dep, type(a.dep) is type(b.dep))
```

`False True`: each instance gets its own injected `B`; they share a type, not an object.
</details>

<details>
<summary><b>P2.</b> Does <code>Logged(Retrying(Email()))</code> need any shared base class?</summary>

No. Each wrapper only needs its inner object to have `.send`; that's structural typing/duck typing, so a `Protocol` can document it with no inheritance.
</details>

## Further reading

- *Fluent Python* (Ramalho): inheritance and interfaces chapters; Raymond Hettinger's talk "Super considered super!"; Brandon Rhodes, "The Composition Over Inheritance Principle"; Java comparison: [design patterns & LLD](../../java/README.md)

---
[↑ Back to section index](README.md)
