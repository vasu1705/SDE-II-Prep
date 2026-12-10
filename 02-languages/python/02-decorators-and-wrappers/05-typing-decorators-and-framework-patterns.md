# Typing Decorators & How Frameworks Use Them (FastAPI, pytest, LLM tools)

> **Level:** SDE-II · **Area:** Python · **Prereqs:** [Decorator basics](01-closures-and-decorator-basics.md), [production wrappers](04-production-wrappers.md) · **Next section:** Iterators, generators & context managers (planned)

## TL;DR

- Annotating a decorator as `Callable[..., Any] -> Callable[..., Any]` **erases the decorated function's type**: the checker stops catching wrong arguments. The fix is **`ParamSpec`** (`P`) for the parameters plus a **`TypeVar`** (`R`) for the return type: `Callable[P, R] -> Callable[P, R]`.
- **`Concatenate[X, P]`** types a decorator that **injects** an argument (a DB connection, a request, a user) so callers don't pass it: the same idea as FastAPI's `Depends` and pytest fixtures.
- Python's **type annotations are inert data** (`__annotations__`); nothing checks them at runtime until something *reads* them. **`typing.Annotated[T, meta]`** attaches extra metadata: that is the closest thing to Java annotations, and it's how **Pydantic, FastAPI and LLM tool schemas** are built.
- Most "magic" decorators don't wrap: they **register or mark** a function and a framework **introspects its signature and type hints later** (`inspect.signature`, `typing.get_type_hints`). That is why `functools.wraps` matters.
- **AI tie-in:** a `@tool` decorator that turns a function's signature + hints into a **JSON schema** is exactly how LLM function-calling is wired (§5).

## 1. Typing a decorator with `ParamSpec`

```python
# Run: typed_decorators.py
import asyncio, functools
from typing import Any, Callable, Concatenate, Coroutine, ParamSpec, TypeVar

P = ParamSpec("P")                 # captures the WHOLE parameter list of the wrapped function
R = TypeVar("R")                   # captures its return type

def untyped(func: Callable[..., Any]) -> Callable[..., Any]:       # compiles, but erases the signature
    @functools.wraps(func)
    def wrapper(*args: Any, **kwargs: Any) -> Any:
        return func(*args, **kwargs)
    return wrapper

def logged(func: Callable[P, R]) -> Callable[P, R]:                # preserves it exactly
    @functools.wraps(func)
    def wrapper(*args: P.args, **kwargs: P.kwargs) -> R:
        print(f"  calling {func.__name__}")
        return func(*args, **kwargs)
    return wrapper

def retry(attempts: int = 3, retry_on: tuple[type[BaseException], ...] = (ConnectionError,)
          ) -> Callable[[Callable[P, R]], Callable[P, R]]:         # a decorator FACTORY: returns a typed decorator
    def decorator(func: Callable[P, R]) -> Callable[P, R]:
        @functools.wraps(func)
        def wrapper(*args: P.args, **kwargs: P.kwargs) -> R:
            for attempt in range(attempts):
                try:
                    return func(*args, **kwargs)
                except retry_on:
                    if attempt == attempts - 1:
                        raise
            raise AssertionError("unreachable")                    # satisfies the checker if attempts == 0
        return wrapper
    return decorator

def async_logged(func: Callable[P, Coroutine[Any, Any, R]]) -> Callable[P, Coroutine[Any, Any, R]]:   # async: Coroutine
    @functools.wraps(func)
    async def wrapper(*args: P.args, **kwargs: P.kwargs) -> R:
        print(f"  awaiting {func.__name__}")
        return await func(*args, **kwargs)
    return wrapper

class Connection:
    def close(self) -> None:
        print("  connection closed")

def with_connection(func: Callable[Concatenate[Connection, P], R]) -> Callable[P, R]:
    @functools.wraps(func)                                         # Concatenate: the wrapper SUPPLIES the first argument
    def wrapper(*args: P.args, **kwargs: P.kwargs) -> R:
        conn = Connection()
        try:
            return func(conn, *args, **kwargs)
        finally:
            conn.close()
    return wrapper

@logged
def add(x: int, y: int = 0) -> int:
    return x + y

@retry(attempts=2)
def fetch(url: str) -> str:
    return f"GET {url}"

@async_logged
async def load(key: str) -> bytes:
    return key.encode()

@with_connection
def get_user(conn: Connection, user_id: int) -> str:               # callers see get_user(user_id: int) -> str
    return f"user-{user_id}"

print(add(1, y=2))
print(fetch("/x"))
print(asyncio.run(load("k")))
print(get_user(7))
```

```text
  calling add
3
GET /x
  awaiting load
b'k'
  connection closed
user-7
```

What a type checker says. I appended these probe lines to the block above and ran `mypy --strict` (mypy 2.4.1); the block itself type-checks clean:

```python
reveal_type(add); reveal_type(get_user); reveal_type(load)
add("a")                          # wrong type, @logged (ParamSpec)
get_user(Connection(), 7)         # caller must NOT pass conn, @with_connection injects it

@untyped
def sub(x: int, y: int) -> int: return x - y
reveal_type(sub)
sub("a", "b")                     # the erased decorator: no error at all
```

```text
note: Revealed type is "def (x: int, y: int =) -> int"
note: Revealed type is "def (user_id: int) -> str"
note: Revealed type is "def (key: str) -> typing.Coroutine[Any, Any, bytes]"
error: Argument 1 to "add" has incompatible type "str"; expected "int"  [arg-type]
error: Too many arguments for "get_user"  [call-arg]
error: Argument 1 to "get_user" has incompatible type "Connection"; expected "int"  [arg-type]
note: Revealed type is "def (*Any, **Any) -> Any"
```

The first three lines show `ParamSpec`/`Concatenate` preserved (and for `get_user` *rewrote*) the signature; the last shows `untyped` erased it, which is why `sub("a", "b")` raised nothing.

Notes:

- **`ParamSpec` was added in 3.10** (`typing_extensions` backports it). On 3.12+ the syntax is shorter: `def logged[**P, R](func: Callable[P, R]) -> Callable[P, R]` (PEP 695; **not executed in these notes**, which ran on 3.11).
- **Async decorators return `Coroutine[Any, Any, R]`, not `Awaitable[R]`.** My first version used `Awaitable` and mypy rejected `asyncio.run(load("k"))` ("expected `Coroutine[Any, Any, Never]`"), because `asyncio.run` and `create_task` need a real coroutine.
- For decorators that **change** the signature, `Concatenate` adds or strips leading parameters; for ones that change the **return type** (e.g. a `Result` wrapper) use `Callable[P, Result[R]]`.
- A decorator that must accept **both sync and async** functions needs `@overload` signatures (one per kind). That is fiddly: most codebases just ship two decorators (`retry` and `aretry`) or use a library.
- Class-based decorators are typed with `Generic[P, R]` and `__call__(self, *args: P.args, **kwargs: P.kwargs) -> R`.
- `functools.wraps` is understood by type checkers, but on very old versions you may need `# type: ignore` on the wrapper.
- A type checker only proves the **static** contract. Nothing here validates arguments at runtime (see `Annotated` below and Pydantic's `validate_call` for that).

## 2. Python "annotations" are not Java annotations

Python has three different things that get called annotations. Interviewers who come from Java conflate them:

| Thing | Syntax | What it is | Enforced at runtime? |
|---|---|---|---|
| **Decorator** | `@d` | executable code that rewrites the function/class | yes (it *is* code) |
| **Type annotation** | `x: int`, `-> str` | metadata stored in `__annotations__` | **no**, only if something reads it |
| **`Annotated` metadata** | `Annotated[int, Gt(0)]` | arbitrary extra data riding on a type | **no**, only if something reads it |

`Annotated` is the Java-annotation analogue: inert until a framework reads it with `typing.get_type_hints(func, include_extras=True)`.

```python
# Run: annotated_metadata.py
import functools, inspect
from dataclasses import dataclass
from typing import Annotated, get_args, get_origin, get_type_hints

@dataclass(frozen=True)
class Gt:                                   # our own constraint markers: plain data classes
    value: float

@dataclass(frozen=True)
class MaxLen:
    value: int

def validate(func):                         # a decorator that READS the metadata and enforces it
    hints = get_type_hints(func, include_extras=True)
    sig = inspect.signature(func)

    @functools.wraps(func)
    def wrapper(*args, **kwargs):
        bound = sig.bind(*args, **kwargs)
        bound.apply_defaults()
        for name, value in bound.arguments.items():
            hint = hints.get(name)
            if get_origin(hint) is Annotated:
                for meta in get_args(hint)[1:]:             # [0] is the real type; the rest is metadata
                    if isinstance(meta, Gt) and not value > meta.value:
                        raise ValueError(f"{name} must be > {meta.value}, got {value}")
                    if isinstance(meta, MaxLen) and len(value) > meta.value:
                        raise ValueError(f"{name} longer than {meta.value}")
        return func(*args, **kwargs)
    return wrapper

@validate
def create_order(sku: Annotated[str, MaxLen(8)], qty: Annotated[int, Gt(0)] = 1) -> str:
    return f"{qty} x {sku}"

print(create_order("ABC", 2))
for bad in [("ABC", 0), ("WAY-TOO-LONG-SKU", 1)]:
    try:
        create_order(*bad)
    except ValueError as e:
        print("rejected:", e)

# the annotation alone does nothing without a reader:
def plain(qty: int): return qty
print("no reader, no check:", plain("not an int"))
```

```text
2 x ABC
rejected: qty must be > 0, got 0
rejected: sku longer than 8
no reader, no check: not an int
```

This is a toy version of what **Pydantic** (`Field(gt=0)`), **FastAPI** (`Annotated[int, Query(gt=0)]`, `Annotated[User, Depends(get_user)]`) and `typer` do. It's also how Java-style "bean validation" looks in Python.

## 3. How frameworks use decorators (and why `wraps` matters to them)

Most framework decorators don't wrap the call; they **register or mark** the function, then a framework layer **introspects** it later.

| Decorator | Effect at definition time | What reads it later |
|---|---|---|
| `@app.get("/users/{id}")` (FastAPI/Flask) | adds the function to a route table; **returns it unchanged** | the dispatcher; FastAPI reads the **signature and type hints** to parse path/query/body, validate and inject dependencies |
| `@pytest.fixture` | registers the function as a fixture | pytest injects it by **parameter name** into tests that ask for it |
| `@pytest.mark.parametrize(...)` | attaches mark metadata to the test function | collection generates one test per case |
| `@property`, `@classmethod`, `@staticmethod` | replaces the function with a **descriptor** | attribute lookup on the class/instance |
| `@dataclass`, `@total_ordering` | **class decorators** that generate methods | normal method calls |
| `@abstractmethod` | sets a flag on the function | `ABCMeta` refuses to instantiate classes with unimplemented ones |
| `@contextmanager` / `@asynccontextmanager` | turns a generator function into a context manager (FastAPI `lifespan`) | `with` / `async with` |
| `@celery_app.task` | wraps the function in a **task object** (`.delay()`, `.apply_async()`) | the worker |
| `@validate_call` (Pydantic) | wraps with argument validation from the type hints | each call |
| `@tool` / `@mcp.tool()` (LLM frameworks, MCP servers) | registers the function and builds a **JSON schema** from its signature and docstring | the model's tool-use loop |

To see why `wraps` and signatures matter, here is a miniature FastAPI: route registration plus dependency injection by signature in about 40 lines.

```python
# Run: mini_framework.py
import functools, inspect
from typing import get_type_hints

class Depends:
    def __init__(self, provider):
        self.provider = provider

class App:
    def __init__(self):
        self.routes = {}

    def get(self, path):                                    # decorator FACTORY that only REGISTERS
        def decorator(func):
            self.routes[path] = func
            return func                                     # unchanged: zero overhead (note 1, §5)
        return decorator

    def request(self, path, **query):
        func = self.routes[path]
        hints = get_type_hints(func)
        kwargs = {}
        for name, param in inspect.signature(func).parameters.items():   # READS the signature
            if isinstance(param.default, Depends):
                kwargs[name] = param.default.provider()                 # inject
            elif name in query:
                kwargs[name] = hints.get(name, str)(query[name])        # coerce "7" -> 7 using the HINT
            elif param.default is not inspect.Parameter.empty:
                kwargs[name] = param.default
        return func(**kwargs)

app = App()

def get_db():
    return {"users": {7: "ana", 8: "ben"}}

def naive_audit(func):                                      # no @wraps: signature hidden behind (*a, **k)
    def wrapper(*a, **k):
        return func(*a, **k)
    return wrapper

def good_audit(func):
    @functools.wraps(func)                                  # sets __wrapped__, so inspect.signature sees the original
    def wrapper(*a, **k):
        return func(*a, **k)
    return wrapper

@app.get("/user")
@good_audit
def user(user_id: int, db=Depends(get_db), verbose: bool = False):
    return f"{db['users'][user_id]} (id={user_id})"

@app.get("/broken")
@naive_audit
def broken(user_id: int, db=Depends(get_db)):
    return db["users"][user_id]

print(app.request("/user", user_id="7"))                    # "7" became 7, db was injected
try:
    print(app.request("/broken", user_id="7"))
except TypeError as e:
    print("without @wraps ->", type(e).__name__, "(the framework saw (*a, **k), found nothing to inject)")
```

```text
ana (id=7)
without @wraps -> TypeError (the framework saw (*a, **k), found nothing to inject)
```

Every serious signature-driven framework behaves this way, which is why **a decorator that forgets `@wraps` can break a FastAPI endpoint, a pytest fixture or an LLM tool**, not just the docstring.

## 4. Decorator, context manager, middleware, or explicit call?

| You want to… | Use | Why |
|---|---|---|
| add behaviour **around one function**, applied where it's defined | **decorator** | declarative, visible next to the function |
| add behaviour around a **block** of code, or manage a resource | **context manager** (`with`) | scope is explicit; a `@contextmanager` can also be used as a decorator (note 3, §5) |
| apply to **every request/endpoint** in an app | **middleware** / framework dependency | one place, can't be forgotten |
| vary behaviour by **object type** | polymorphism / `Protocol` / `singledispatch` | decorators are the wrong axis |
| vary behaviour **per call site** or test | plain **composition**: `retry(attempts=2)(fetch)(url)` | a decorator is just a function; the `@` is optional |
| need to **inspect/skip** the wrapper in a test | call `func.__wrapped__(...)` | `wraps` leaves the original reachable |

Guidelines: one decorator = one concern; **stack at most 3–4**; name them by the *effect* (`@retry`, `@cached`, `@requires_role`); keep import-time work out of them; document the order when it matters.

## 5. AI tie-in: a `@tool` decorator that builds the LLM tool schema

LLM function-calling needs, for each tool, a **name, description and a JSON schema of the inputs**. Hand-writing the schema duplicates the signature and drifts out of date. Python can **derive it from the function itself**, which is a decorator plus signature introspection plus `Annotated`: the same machinery as §2–3.

```python
# Run: tool_decorator.py
import inspect, json
from typing import Annotated, Literal, get_args, get_origin, get_type_hints

TOOLS = {}
JSON_TYPES = {str: "string", int: "integer", float: "number", bool: "boolean"}

def schema_for(hint):
    description = None
    if get_origin(hint) is Annotated:                       # Annotated[str, "City name"]: string metadata = description
        hint, *meta = get_args(hint)
        description = next((m for m in meta if isinstance(m, str)), None)
    if get_origin(hint) is Literal:
        out = {"type": "string", "enum": list(get_args(hint))}
    elif get_origin(hint) is list:
        out = {"type": "array", "items": schema_for(get_args(hint)[0])}
    else:
        out = {"type": JSON_TYPES[hint]}
    if description:
        out["description"] = description
    return out

def tool(func):                                             # register + derive the schema at definition time
    hints = get_type_hints(func, include_extras=True)
    props, required = {}, []
    for name, param in inspect.signature(func).parameters.items():
        props[name] = schema_for(hints[name])
        if param.default is inspect.Parameter.empty:
            required.append(name)
    TOOLS[func.__name__] = {
        "definition": {
            "name": func.__name__,
            "description": inspect.getdoc(func).splitlines()[0],
            "input_schema": {"type": "object", "properties": props, "required": required},
        },
        "fn": func,
    }
    return func

@tool
def get_weather(city: Annotated[str, "City name, e.g. Paris"],
                unit: Literal["celsius", "fahrenheit"] = "celsius") -> str:
    """Get the current weather for a city."""
    return f"18 degrees {unit} in {city}"

@tool
def add_numbers(values: Annotated[list[float], "Numbers to add"]) -> float:
    """Add a list of numbers."""
    return sum(values)

print(json.dumps(TOOLS["get_weather"]["definition"], indent=2))

# The model replies with a tool-use request like this; the agent loop executes it and returns the result.
model_request = {"name": "add_numbers", "input": {"values": [1.5, 2.5, 3]}}
result = TOOLS[model_request["name"]]["fn"](**model_request["input"])
print("tool result sent back to the model:", result)
```

```text
{
  "name": "get_weather",
  "description": "Get the current weather for a city.",
  "input_schema": {
    "type": "object",
    "properties": {
      "city": {
        "type": "string",
        "description": "City name, e.g. Paris"
      },
      "unit": {
        "type": "string",
        "enum": [
          "celsius",
          "fahrenheit"
        ]
      }
    },
    "required": [
      "city"
    ]
  }
}
tool result sent back to the model: 7.0
```

The `definition` dict has the shape Anthropic's Messages API expects for a tool (`name`, `description`, `input_schema`); other providers use `parameters` instead of `input_schema`, but the idea is identical. Real libraries do this with far more care (nested types, `Optional`, Pydantic models, validation of the model's arguments, async tools): the Anthropic Python SDK's tool helpers, LangChain's `@tool`, the MCP Python SDK's `@mcp.tool()`, Pydantic AI. Check each library's current docs for exact names. **Always validate the model's arguments before executing**: they are untrusted input. The full agent loop is in the Python-for-AI section.

## 6. Pitfalls

> [!WARNING]
> - **`Callable[..., Any]` decorators** silently disable type checking on everything they decorate.
> - **`ParamSpec` on a decorator that changes the signature** without `Concatenate` lies to the checker.
> - **Assuming annotations are enforced**: `def f(x: int)` accepts `"a"` at runtime. Only a reader (Pydantic, your `@validate`) or a checker enforces them.
> - **No `@wraps`** breaks every signature-reading framework (FastAPI, pytest, tool schemas, `inspect.signature`, Sphinx).
> - **Evaluating annotations early**: `get_type_hints` resolves string/forward references; with `from __future__ import annotations` (or 3.14's deferred evaluation) `__annotations__` holds *strings*, so read them through `get_type_hints`/`inspect.get_annotations`, not directly.
> - **Decorating at import time with side effects** (network, DB): runs on every import, including in tests and CLI tools.
> - **Too many stacked decorators** make the call path unreadable and failures hard to attribute; keep them single-purpose.
> - **Trusting LLM-produced tool arguments**: validate types/ranges/permissions in the dispatcher.

## 7. Interview Q&A

<details>
<summary><b>Q1.</b> How do you type a decorator so the decorated function keeps its signature?</summary>

`P = ParamSpec("P"); R = TypeVar("R")` then `def deco(func: Callable[P, R]) -> Callable[P, R]` with a wrapper `(*args: P.args, **kwargs: P.kwargs) -> R`. Use `Concatenate[X, P]` when the decorator injects a first argument, and `Callable[P, Coroutine[Any, Any, R]]` for `async def` functions.
</details>

<details>
<summary><b>Q2.</b> Python decorators vs Java annotations: what is the equivalent of <code>@Valid</code> / <code>@Size(max=8)</code>?</summary>

`typing.Annotated[str, MaxLen(8)]` (or Pydantic's `Field(max_length=8)`) carries the metadata, and a framework (Pydantic, FastAPI) **reads** it at runtime to validate, like a Bean Validation processor. Plain `x: str` is only a hint to tools. A *decorator* is not metadata; it's code that changes the function.
</details>

<details>
<summary><b>Q3.</b> How does FastAPI know what to inject into your endpoint?</summary>

It registers the function (the route decorator returns it unchanged) and later inspects the **signature and type hints**: path/query/body parameters from names and types, dependencies from `Depends(...)` defaults or `Annotated[..., Depends(...)]`. A wrapper without `functools.wraps` hides the signature and breaks that.
</details>

<details>
<summary><b>Q4.</b> Does <code>def f(x: int)</code> reject a string at runtime?</summary>

No. Annotations are stored in `__annotations__` and ignored by the interpreter. A static checker (mypy/pyright) flags it before running; for runtime enforcement use Pydantic (`validate_call`, `BaseModel`) or your own reader.
</details>

<details>
<summary><b>Q5.</b> How would you expose a Python function to an LLM as a tool?</summary>

Build a name, description and JSON schema of the parameters from the function's signature, type hints (and `Annotated` descriptions or Pydantic model), register it with a decorator, send the schemas to the model, and when it returns a tool-use request validate the arguments and call the function, returning the result to the model.
</details>

<details>
<summary><b>Q6.</b> Decorator or context manager for timing a block of code?</summary>

A **context manager**: a decorator can only wrap a whole function. If you want both, write it once with `@contextmanager`, which can be used either way.
</details>

## 8. Predict the output

<details>
<summary><b>P1.</b> Will mypy complain?</summary>

```python
def logged(func: Callable[..., Any]) -> Callable[..., Any]: ...

@logged
def add(x: int, y: int) -> int: ...

add("a", "b")
```

No. The decorator's return type is `Callable[..., Any]`, so the checker no longer knows `add`'s parameters. With `ParamSpec` it would report two incompatible-argument errors.
</details>

<details>
<summary><b>P2.</b> What is printed?</summary>

```python
def plain(qty: int) -> int:
    return qty
print(plain("seven"))
```

`seven`. Annotations are not enforced at runtime.
</details>

<details>
<summary><b>P3.</b> A FastAPI endpoint is decorated with a hand-written <code>@audit</code> that has no <code>@wraps</code>. What goes wrong?</summary>

FastAPI introspects `wrapper(*args, **kwargs)`: no named parameters, so path/query values and dependencies are not injected; the endpoint fails (or loses its documented parameters in OpenAPI). Adding `@functools.wraps(func)` restores the signature via `__wrapped__`.
</details>

## Further reading

- PEP 612 (*ParamSpec*), PEP 593 (*Annotated*), PEP 695 (type-parameter syntax); Python docs: [`typing`](https://docs.python.org/3/library/typing.html), [`inspect.signature`](https://docs.python.org/3/library/inspect.html#inspect.signature); [FastAPI: Dependencies](https://fastapi.tiangolo.com/tutorial/dependencies/)

---
[↑ Back to section index](README.md)
