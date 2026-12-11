# Type Hints, Generics & Static Checking (`typing`, `TypeVar`, `Protocol`, mypy)

> **Level:** SDE-II · **Area:** Python · **Prereqs:** [ABC vs Protocol](03-abc-vs-protocol.md), [dataclasses & enums](04-dataclasses-enums-and-slots.md) · **Next:** [Composition & design in practice](06-composition-and-design-in-practice.md)

## TL;DR

- **Type hints are metadata, not enforcement.** The interpreter ignores them (`double("ab")` runs). Their value comes from **static checkers (mypy, pyright)** in CI/editor and from **libraries that read them at runtime** (Pydantic, FastAPI, dataclasses, LLM tool schemas).
- Write hints at **boundaries and public APIs**: **accept the abstract type** (`Sequence`, `Mapping`, `Iterable`, `Callable`), **return the concrete one** (`list`, `dict`).
- Modern spelling: `X | None` (not `Optional[X]`), `list[int]` (not `List[int]`), `collections.abc` generics. `Literal`, `Final`, `NewType`, `TypedDict`, and **`Self`** cover most remaining needs.
- **Generics**: `TypeVar` ties input and output types (`first(Sequence[T]) -> T`), `bound=` restricts them, `Generic[T]` makes generic classes, and **generic `Protocol[T]`** types interfaces like `Repository[T]`. 3.12 adds shorter syntax (`def f[T](...)`, `class Stack[T]`).
- **Narrowing** (`if x is None`, `isinstance`) makes unions usable; **`assert_never`** turns "I forgot a case" into a **type error** when you extend an enum or union.
- **`Any` is contagious**: it switches checking off for everything it touches. Use `object`, a `Protocol`, or a generic instead; confine `cast`/`# type: ignore[code]` to a few commented spots.
- Mypy proves **static consistency only**. It does not validate runtime data (a JSON payload typed as `int` can still be a string): use **Pydantic**-style validation at the boundary.

## The analogy: a spell-checker, not a bouncer

Type hints are a **spell-checker on your manuscript**: it underlines mistakes before you publish, but once the book is printed (the program runs) nothing stops a misspelled word. The **bouncer** at the door (runtime validation, the next section on Pydantic) is a different tool for checking *real* visitors (incoming data).

## 1. Everyday hints and what each is for

```python
# Run: typing_tour.py
from collections.abc import Callable, Mapping, Sequence
from enum import Enum
from typing import Final, Literal, NewType, NotRequired, Self, TypedDict, assert_never

UserId = NewType("UserId", int)                     # a distinct type for the checker; a plain int at runtime
MAX_RETRIES: Final = 3                              # the checker forbids reassignment (runtime does not)
Mode = Literal["fast", "safe"]                      # only these exact values

def first_word(text: str | None) -> str:            # `X | None` replaces Optional[X] (3.10+)
    if text is None:                                # NARROWING: below this line the checker knows text is a str
        return ""
    words = text.split()
    return words[0] if words else ""

def mean(values: Sequence[float]) -> float:         # accept the ABSTRACT type: lists, tuples, ranges all work
    return sum(values) / len(values)

def get_setting(config: Mapping[str, str], key: str, default: str = "") -> str:   # read-only mapping: dict, MappingProxyType...
    return config.get(key, default)

def apply_all(funcs: Sequence[Callable[[int], int]], x: int) -> list[int]:        # Callable[[args], return]; return concrete list
    return [f(x) for f in funcs]

def run(mode: Mode) -> str:
    return f"running in {mode} mode"

class Movie(TypedDict):                             # the shape of a dict (e.g. parsed JSON); no runtime enforcement
    title: str
    year: int
    rating: NotRequired[float]

class Query:
    def __init__(self) -> None:
        self._filters: list[str] = []
    def where(self, condition: str) -> Self:        # Self: subclasses get THEIR OWN type back, enabling fluent chains
        self._filters.append(condition)
        return self

class CachedQuery(Query):
    pass

class Shape(Enum):
    CIRCLE = "circle"
    SQUARE = "square"

def area(shape: Shape, size: float) -> float:
    if shape is Shape.CIRCLE:
        return 3.14159 * size * size
    elif shape is Shape.SQUARE:
        return size * size
    else:
        assert_never(shape)                         # reached only if a member is unhandled: a TYPE error, not a runtime one

movie: Movie = {"title": "Alien", "year": 1979}
print(first_word(None) == "", first_word("hello world"), mean([1, 2, 3]), mean((4.0, 6.0)))
print(get_setting({"a": "1"}, "a"), apply_all([abs, lambda n: n * 2], -4), run("fast"))
print(movie, type(CachedQuery().where("a > 1")).__name__, UserId(7) + 1, area(Shape.SQUARE, 3))
```

```text
True hello 2.0 5.0
1 [4, -8] running in fast mode
{'title': 'Alien', 'year': 1979} CachedQuery 8 9
```

| Hint | Use | Notes |
|---|---|---|
| `X \| None` | optional values | forces callers (and you) to handle `None`: the most valuable hint |
| `Sequence[T]`, `Iterable[T]`, `Mapping[K, V]` | **parameters** | accepts any conforming type; communicates "I only read" |
| `list[T]`, `dict[K, V]` | **return types** and variables you mutate | concrete and precise |
| `Callable[[A, B], R]` | function parameters (strategies, callbacks) | often *is* the interface; no class needed |
| `Literal["a", "b"]` | small closed sets of values | an `Enum` when it needs behaviour or reuse |
| `Final` / `ClassVar` | constants / class-level (not per-instance) attributes | checker-only |
| `NewType("UserId", int)` | prevent mixing IDs (`UserId` vs `OrderId`) | zero runtime cost |
| `TypedDict` | typing existing dict shapes (JSON, `**kwargs`) | `Required`/`NotRequired`, `total=False` |
| `Self` (3.11) | methods that return `self`/new instance of the same class | replaces quoted class names / `TypeVar` hacks |
| `TypeAlias` / `type X = ...` | name a complex type | |
| `Annotated[T, meta]` | attach metadata for libraries | see [decorators note 5](../02-decorators-and-wrappers/05-typing-decorators-and-framework-patterns.md) |
| `Any` | opt out for one value | contagious: every operation on it is unchecked |
| `object` | "anything, and I'll narrow it before use" | safer than `Any` |

**Hints are not enforced at runtime:**

```python
# Run: hints_are_inert.py
from typing import Final, get_type_hints

def double(x: int) -> int:
    return x * 2

print(double("ab"))                                 # runs happily: no runtime check
print(get_type_hints(double))                       # the hints are just stored data, readable by libraries
LIMIT: Final = 10
LIMIT = 20                                          # a checker flags this; the interpreter doesn't
print("LIMIT is now", LIMIT)
```

```text
abab
{'x': <class 'int'>, 'return': <class 'int'>}
LIMIT is now 20
```

mypy `--strict` flags both lines (`Argument 1 to "double" has incompatible type "str"; expected "int"` and `Cannot assign to final name "LIMIT"`); the interpreter flags neither.

## 2. Generics: `TypeVar`, `Generic`, `Protocol[T]`

A **type variable** links types across a signature: "whatever goes in comes out."

```python
# Run: generics_demo.py
from collections.abc import Iterable, Sequence
from dataclasses import dataclass
from typing import Any, Generic, Protocol, TypeVar

T = TypeVar("T")

def first(items: Sequence[T]) -> T:                 # list[int] -> int, tuple[str, ...] -> str
    return items[0]

class Comparable(Protocol):
    def __lt__(self, other: Any, /) -> bool: ...

C = TypeVar("C", bound=Comparable)                  # bound: T must support <

def biggest(items: Iterable[C]) -> C:
    return max(items)

class Stack(Generic[T]):                            # a generic CLASS: Stack[int], Stack[str]
    def __init__(self) -> None:
        self._items: list[T] = []
    def push(self, item: T) -> None:
        self._items.append(item)
    def pop(self) -> T:
        return self._items.pop()
    def __len__(self) -> int:
        return len(self._items)

class Repository(Protocol[T]):                      # a generic INTERFACE (structural)
    def get(self, id: int) -> T | None: ...
    def add(self, item: T) -> None: ...

@dataclass(frozen=True)
class User:
    id: int
    name: str

class InMemoryUserRepo:                             # satisfies Repository[User] without inheriting from it
    def __init__(self) -> None:
        self._data: dict[int, User] = {}
    def get(self, id: int) -> User | None:
        return self._data.get(id)
    def add(self, item: User) -> None:
        self._data[item.id] = item

def register(repo: Repository[User], user: User) -> None:
    repo.add(user)

stack = Stack[int]()                                # the subscript is for the checker; it's erased at runtime
stack.push(1)
stack.push(2)
repo = InMemoryUserRepo()
register(repo, User(1, "ana"))
print(first(["x", "y"]), first((3, 4)), biggest([3, 9, 4]), biggest(["pear", "apple"]))
print(stack.pop(), len(stack), repo.get(1), repo.get(2))
```

```text
x 3 9 pear
2 1 User(id=1, name='ana') None
```

What a checker does with it (probes below were appended to the block and checked with `mypy --strict`):

```python
reveal_type(first([1, 2, 3]))            # int
reveal_type(first(("a", "b")))           # str
stack.push("not an int")                 # error: wrong element type for Stack[int]
biggest([object(), object()])            # error: object isn't Comparable
register(repo, "ana")                    # error: str is not a User
def sum_all(xs: list[float]) -> float: return sum(xs)
ints: list[int] = [1, 2]
sum_all(ints)                            # error: list is INVARIANT
```

```text
generics_demo.py:57: note: Revealed type is "int"
generics_demo.py:58: note: Revealed type is "str"
generics_demo.py:59: error: Argument 1 to "push" of "Stack" has incompatible type "str"; expected "int"  [arg-type]
generics_demo.py:60: error: Value of type variable "C" of "biggest" cannot be "object"  [type-var]
generics_demo.py:61: error: Argument 2 to "register" has incompatible type "str"; expected "User"  [arg-type]
generics_demo.py:64: error: Argument 1 to "sum_all" has incompatible type "list[int]"; expected "list[float]"  [arg-type]
generics_demo.py:64: note: "list" is invariant -- see https://mypy.readthedocs.io/en/stable/common_issues.html#variance
generics_demo.py:64: note: Consider using "Sequence" instead, which is covariant
```

The `list[int]` vs `list[float]` error is **variance**: `list` is *invariant* because you can both read and write it (passing a `list[int]` where `list[float]` is expected would let the callee append a float into your int list). Read-only `Sequence[float]` is *covariant* and accepts `list[int]`. That is the deeper reason to **accept abstract read-only types in parameters**.

### 3.12+ syntax (not executed in these notes, which ran on 3.11)

```python
def first[T](items: Sequence[T]) -> T: ...          # PEP 695: no separate TypeVar declaration
class Stack[T]: ...
type UserMap = dict[int, User]                      # lazily evaluated alias
```

Same semantics, less ceremony; variance is inferred. `typing.override` (3.12; `typing_extensions.override` on older versions) marks intentional overrides so a typo or renamed base method becomes a checker error:

```python
from typing import override
class Cat(Animal):
    @override
    def speak(self) -> str: ...      # error if Animal has no speak(): catches silent non-overrides
```

## 3. Exhaustiveness: let the checker find the missing case

`area()` above ends with `assert_never(shape)`. Add a member and the checker points at every function that forgot it:

```python
class Shape(Enum):
    CIRCLE = "circle"
    SQUARE = "square"
    TRIANGLE = "triangle"          # new member; area() above does not handle it
```

```text
typing_tour.py:54: error: Argument 1 to "assert_never" has incompatible type "Literal[Shape.TRIANGLE]"; expected "Never"  [arg-type]
```

(The unmodified `typing_tour.py` passes `mypy --strict` with no issues.)

This is Python's answer to Java's `sealed` + pattern-matching `switch` exhaustiveness: model alternatives as an **`Enum`** or a **union of frozen dataclasses**, branch with `if/elif` or `match`, end with `assert_never`. At runtime `assert_never` raises if you reach it, a second line of defence against data that bypassed the checker.

## 4. Getting value from a checker

| Practice | Why |
|---|---|
| run **mypy or pyright in CI** and in the editor | hints nobody checks rot |
| start permissive, tighten (`--strict`, per-module overrides) | gradual adoption on existing code |
| annotate **public functions and boundaries first** | highest value per line |
| ban bare `# type: ignore`; use `# type: ignore[code]` with a reason | ignores hide real bugs |
| prefer `Protocol`/`TypeVar`/`object` to `Any` | keeps checking on |
| use `typing.cast` only where you *know* more than the checker | and comment why |
| ship `py.typed` in libraries | so users' checkers see your hints |
| `if TYPE_CHECKING:` imports / quoted names / `from __future__ import annotations` | break import cycles; hints become strings, so read them with `get_type_hints` |

**mypy vs pyright:** both implement the same specs. Pyright (and Pylance in VS Code) is faster and stricter by default with great editor integration; mypy is the long-standing standard with a big plugin ecosystem. Teams pick one; the code is mostly interchangeable.

**Typing and AI/LLM code:** hints are the *input* to several AI tools: FastAPI builds validation and OpenAPI from them; Pydantic validates LLM structured output from a model class; tool-calling decorators derive JSON schemas from signatures ([decorators note 5](../02-decorators-and-wrappers/05-typing-decorators-and-framework-patterns.md#5-ai-tie-in-a-tool-decorator-that-builds-the-llm-tool-schema)). Typed code is also far easier for coding assistants to modify safely, since the checker gives them fast feedback.

## 5. Pitfalls

> [!WARNING]
> - **Believing hints validate data**: they don't; parse/validate external input (Pydantic) and then rely on the types.
> - **`Any` leaks**: one `Any` return type un-types every caller. Prefer `object`/generics; turn on `disallow_any_explicit`/`--strict` gradually.
> - **Accepting `list[T]` for read-only parameters**: invariance rejects `list[int]` where `list[float]` is expected; use `Sequence`/`Iterable`.
> - **Mutable default + hint** (`def f(x: list[int] = [])`): still the mutable-default bug.
> - **`Optional[X]` meaning "has a default"**: it means "may be `None`". A parameter with a default isn't automatically optional in the type.
> - **`isinstance` with generics/Protocols**: `isinstance(x, list[int])` raises; Protocols need `@runtime_checkable` and only check names.
> - **Circular imports for hints** → use `from __future__ import annotations` or `TYPE_CHECKING` blocks, and remember `get_type_hints` may then fail to resolve names.
> - **Overusing `# type: ignore`** or `cast`, turning the checker into decoration.
> - **`TypedDict` is not validated** and can't have methods; `total=False`/`NotRequired` lets keys be absent, so `.get()` or `in` checks are required.
> - **`NewType` isn't a runtime class**: `isinstance(x, UserId)` fails.
> - **Treating `float` as accepting `int`**: it does (numeric tower), but `Decimal` isn't a `float`.
> - **Different checker, different answers**: mypy and pyright disagree on edge cases; pick one for CI.

## 6. Interview Q&A

<details>
<summary><b>Q1.</b> Are type hints enforced?</summary>

Not by the interpreter; they're stored in `__annotations__` and ignored at runtime. Static checkers (mypy/pyright) verify consistency before running, and some libraries (Pydantic, FastAPI, dataclasses) read hints at runtime to validate or generate behaviour. For untrusted data you need runtime validation.
</details>

<details>
<summary><b>Q2.</b> Why accept <code>Sequence[float]</code> but return <code>list[float]</code>?</summary>

Parameters should be as general as the function needs (read-only abstract types accept lists, tuples, ranges and are covariant); return types should be as specific as you can guarantee so callers get precise types and mutability.
</details>

<details>
<summary><b>Q3.</b> What are <code>TypeVar</code> and <code>Generic</code> for? Give an example.</summary>

They express relationships between types. `def first(items: Sequence[T]) -> T` says the return type is the element type of whatever sequence was passed; `class Stack(Generic[T])` makes a container whose methods use the same `T`. `bound=` or `constraints` restrict what `T` may be (e.g. anything comparable).
</details>

<details>
<summary><b>Q4.</b> Why is <code>list[int]</code> not accepted as <code>list[float]</code>?</summary>

`list` is invariant: it's both read and written, so allowing it would let a callee insert a float into a caller's int list. Read-only `Sequence` is covariant, so `Sequence[int]` is accepted as `Sequence[float]`.
</details>

<details>
<summary><b>Q5.</b> How do you make the type checker tell you when you forget a case after adding an enum member?</summary>

Handle every member in an `if/elif` (or `match`) chain and end with `else: assert_never(x)`. The checker narrows `x` to the unhandled members and reports a type error where `assert_never` expects `Never`; at runtime it raises as a fallback.
</details>

<details>
<summary><b>Q6.</b> <code>Any</code> vs <code>object</code> vs a <code>Protocol</code>?</summary>

`Any` disables checking (anything goes in and out). `object` accepts anything but permits no operations until you narrow it. A `Protocol` accepts anything with the needed members and permits exactly those operations. Prefer them in the reverse order of that list.
</details>

<details>
<summary><b>Q7.</b> How would you adopt typing in a large untyped codebase?</summary>

Add a checker to CI in permissive mode, type new code and public interfaces first, fix the highest-traffic modules, add per-module strictness (`disallow_untyped_defs`) progressively, ban bare ignores, add `py.typed` for libraries, and generate stubs for untyped dependencies where needed.
</details>

## 7. Predict the output

<details>
<summary><b>P1.</b> What does this print, and does mypy complain?</summary>

```python
def double(x: int) -> int:
    return x * 2
print(double("ab"))
```

Runtime: `abab` (strings support `*`). mypy reports `Argument 1 to "double" has incompatible type "str"; expected "int"`.
</details>

<details>
<summary><b>P2.</b> Which call does mypy reject?</summary>

```python
def total(xs: list[float]) -> float: return sum(xs)
def total2(xs: Sequence[float]) -> float: return sum(xs)
nums: list[int] = [1, 2]
total(nums)
total2(nums)
```

`total(nums)`: `list` is invariant. `total2(nums)` is fine (`Sequence` is covariant, and `int` is acceptable where `float` is expected).
</details>

<details>
<summary><b>P3.</b> What is <code>type(UserId(5))</code> at runtime?</summary>

`<class 'int'>`: `NewType` creates a distinct type only for the checker; at runtime it's the identity function.
</details>

## Further reading

- Python docs: [`typing`](https://docs.python.org/3/library/typing.html), [typing best practices](https://typing.python.org/en/latest/reference/best_practices.html); mypy docs: [Getting started](https://mypy.readthedocs.io/en/stable/getting_started.html), [Generics](https://mypy.readthedocs.io/en/stable/generics.html); PEP 484, 544, 589, 673, 695

---
[↑ Back to section index](README.md)
