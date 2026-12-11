# Python: Senior-Grade OOP & Typing

[← Back to Python](../README.md)

Read in order. Focus: **plain Python OOP** (for someone coming from Java), the **data model** (dunder methods, MRO, cooperative `super()`), **`ABC` vs `Protocol`** (nominal vs structural contracts), **`@dataclass(frozen=True)` / `Enum` / `__slots__`** for domain modelling, **type hints and generics** (`TypeVar`, `Protocol[T]`, `TypedDict`, `Self`, `assert_never`) checked with mypy, and **composition + dependency injection** for testable design. Pytest (fixtures, parametrize, mocking) gets its own section (13); validation-oriented models (Pydantic/attrs) are section 5.

Code blocks start with `# Run: name.py` (standard library only). Output under a block is captured from a real run by [`tools/run-python-blocks.py --fill`](../../../tools/run-python-blocks.py). Typing claims were checked with `mypy --strict`; Python 3.12+ syntax (`def f[T]`, `type X = ...`, `typing.override`) is shown but labelled *not executed*, since the notes ran on 3.11.

| # | Note | You will learn |
|---|------|----------------|
| 1 | [Python OOP fundamentals](01-python-oop-fundamentals.md) | class vs instance attributes (and the shared-mutable trap), instance/class/static methods, conventions + `@property` instead of getters/setters, inheritance and explicit `super().__init__`, duck-typing polymorphism, `__init__` vs `__new__`, Java ↔ Python table |
| 2 | [Data model, MRO & `super()`](02-data-model-mro-and-super.md) | a correct value type (`__repr__`, `__eq__`+`__hash__`, `NotImplemented`, `__radd__`), container protocol and `collections.abc`, C3 MRO, what `super()` really does, cooperative mixins and `__init__` |
| 3 | [`ABC` vs `Protocol`](03-abc-vs-protocol.md) | `@abstractmethod` enforcement at instantiation, virtual subclasses, structural typing and DI with fakes, `@runtime_checkable` limits, **how to choose**, mypy errors for non-conforming classes |
| 4 | [`dataclass`, `Enum` & `__slots__`](04-dataclasses-enums-and-slots.md) | `frozen`/`slots`/`order`/`kw_only`, `default_factory`, "frozen is shallow", hashing rules, `StrEnum`/`IntEnum`/`Flag`, an order state machine with immutable updates, dataclass vs NamedTuple vs TypedDict vs Pydantic |
| 5 | [Type hints & generics](05-typing-and-generics.md) | hints are not enforced, `X \| None`, abstract-in/concrete-out, `Literal`/`Final`/`NewType`/`TypedDict`/`Self`, `TypeVar`/`Generic`/`Protocol[T]`, variance, exhaustiveness with `assert_never`, adopting mypy/pyright |
| 6 | [Composition & design in practice](06-composition-and-design-in-practice.md) | composition vs inheritance (same feature both ways), constructor DI with Protocols and a fake mailer, strategy as a callable, SOLID in Python, layered model for API/LLM services |

## Quick decision guide

| I need... | Reach for |
|---|---|
| a plain data holder | `@dataclass` (add `frozen=True, slots=True` for value objects) |
| a closed set of states/options | `Enum` (`StrEnum` if it's serialised as a string) |
| a dependency a function/class receives | `Protocol` (or a `Callable` type) |
| a base class with shared code and a hard "must implement" | `ABC` + `@abstractmethod` |
| to type a dict that comes from JSON | `TypedDict` (and validate at the boundary with Pydantic) |
| to run validation on untrusted input | Pydantic (section 5), not dataclasses or type hints |
| to relate input and output types | `TypeVar` / `Generic` / `Protocol[T]` |
| to add behaviour without a class explosion | composition / decorators, not a deeper hierarchy |

## Revision checklist

- [ ] Explain class vs instance attributes, and show the shared-mutable-attribute bug and the `self.count += 1` shadowing trap
- [ ] Choose between instance, class and static methods; write an alternative constructor with `@classmethod`
- [ ] Explain conventions-based encapsulation, `@property`, and why Python has no `getX()`/`setX()`
- [ ] Write a correct value object: `__repr__`, `__eq__` + `__hash__`, `NotImplemented`, ordering
- [ ] Explain why `__eq__` alone makes a class unhashable
- [ ] Draw a diamond MRO and explain what `super()` does (next in the *instance's* MRO)
- [ ] Build cooperative mixins and a cooperative keyword-argument `__init__`
- [ ] Contrast `ABC` and `Protocol` on inheritance, enforcement time, shared code and third-party types; pick one for a scenario
- [ ] Say what `@runtime_checkable` does and doesn't check
- [ ] Model a domain with a frozen, slotted dataclass plus an `Enum`; update with `replace`
- [ ] Explain why a frozen dataclass holding a list is still mutable and unhashable
- [ ] State what `__slots__` saves and what it breaks
- [ ] Write generic functions, classes and a `Protocol[T]` repository; explain invariance (`list[int]` vs `Sequence[float]`)
- [ ] Use `assert_never` for exhaustiveness; explain why `Any` is contagious
- [ ] Refactor an inheritance tree into composition and inject collaborators through constructors

## Related

- Java equivalents: [OOP & polymorphism](../../java/01-java-basics/04-oop-polymorphism.md), [design patterns & LLD](../../java/README.md)
- Python: [decorators and wrappers](../02-decorators-and-wrappers/README.md) (the function-level version of wrapping/composition), [typing a decorator with `ParamSpec`](../02-decorators-and-wrappers/05-typing-decorators-and-framework-patterns.md)
