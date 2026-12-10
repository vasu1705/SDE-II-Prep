# Parametrised, Class-Based & Async Decorators

> **Level:** SDE-II · **Area:** Python · **Prereqs:** [Closures & decorator basics](01-closures-and-decorator-basics.md) · **Next:** [The `functools` toolbox](03-functools-toolbox.md)

## TL;DR

- A decorator **with arguments** is really a **decorator factory**: three nested functions: *settings → function → call*. `@retry(3)` is `f = retry(3)(f)`.
- To let users write both `@log` and `@log(level="DEBUG")`, take `func=None` first and make the settings **keyword-only**.
- A **class-based decorator** (`__init__` takes the function, `__call__` runs it) is good when the decorator needs **state or a public API** (`.calls`, `.reset()`). On **methods** it breaks unless it implements **`__get__`**, because only functions bind `self` automatically.
- A **class decorator** receives a class and returns a class: `@dataclass`, `@total_ordering` and "register this class" hooks are all this.
- **A plain `def wrapper` around an `async def` is a bug**: it returns the un-awaited coroutine, so timing/retry/try-except inside the wrapper run *before the real work starts*. Make the wrapper `async def` and `await`. Same trap for **generators**.
- State shared in a decorator's closure (counters, caches) is shared by **every caller and thread**: lock it.

## The analogy: a configurable desk

In note 1 the desk was a fixed policy. Now the desk takes a **settings form** first ("retry 3 times, wait 1 s"), then is **installed** in front of a function, then handles **each visit**. Three moments, three layers. A *class-based* desk is a desk with a **ledger on the wall** (state) that visitors can ask about (`ping.calls`).

## 1. Decorators with arguments: the factory pattern

```python
# Run: decorator_factory.py
import functools

def repeat(times):                         # layer 1: runs at @repeat(3): receives the SETTINGS
    def decorator(func):                   # layer 2: runs at definition: receives the FUNCTION
        @functools.wraps(func)
        def wrapper(*args, **kwargs):      # layer 3: runs on EVERY CALL
            result = None
            for _ in range(times):         # `times` is captured by the closure
                result = func(*args, **kwargs)
            return result
        return wrapper
    return decorator

@repeat(times=3)                           # == hello = repeat(times=3)(hello)
def hello(name):
    print("hi", name)
    return name.upper()

print(hello("ana"))
```

```text
hi ana
hi ana
hi ana
ANA
```

| Layer | Runs when | Receives | Returns |
|---|---|---|---|
| `repeat(times)` | at `@repeat(3)` (import time) | the settings | a decorator |
| `decorator(func)` | immediately after, still import time | the function | the wrapper |
| `wrapper(*a, **k)` | **each call** | the call's arguments | the result |

> [!TIP]
> If you see `@something(...)` with parentheses, `something` is a **factory** and needs three layers. If it's `@something` bare, it's a **decorator** and needs two.

### Supporting both `@log` and `@log(level="DEBUG")`

The classic mistake: users write `@retry` when `retry` expects settings. Accept both by taking the function as an *optional* first argument and forcing settings to be keyword-only:

```python
# Run: optional_parens.py
import functools

def log(func=None, *, level="INFO"):       # `*` makes level keyword-only: @log("DEBUG") fails loudly
    def decorator(f):
        @functools.wraps(f)
        def wrapper(*args, **kwargs):
            print(f"[{level}] calling {f.__name__}")
            return f(*args, **kwargs)
        return wrapper
    if func is not None:                   # used bare: @log     -> Python passed the function
        return decorator(func)
    return decorator                       # used with parens:  @log(...) -> return the decorator

@log
def a(): ...

@log(level="DEBUG")
def b(): ...

@log()
def c(): ...

a(); b(); c()
```

```text
[INFO] calling a
[DEBUG] calling b
[INFO] calling c
```

Without the keyword-only `*`, `@log("DEBUG")` would pass the **string** `"DEBUG"` as `func` and fail much later, at call time, with `'str' object is not callable`.

## 2. Class-based decorators

An instance is callable if its class defines `__call__`. So a class whose `__init__` takes the function can act as the wrapper, and **the wrapper can have state and methods**.

```python
# Run: class_based_decorator.py
import functools

class CountCalls:
    def __init__(self, func):
        functools.update_wrapper(self, func)   # the class equivalent of @wraps
        self.func = func
        self.calls = 0

    def __call__(self, *args, **kwargs):       # runs on every call
        self.calls += 1
        return self.func(*args, **kwargs)

    def reset(self):                           # a public API on the decorated function!
        self.calls = 0

@CountCalls
def ping():
    return "pong"

ping(); ping()
print("calls:", ping.calls, "| name:", ping.__name__)
ping.reset()
print("after reset:", ping.calls)

# --- the method trap -------------------------------------------------
class Api:
    @CountCalls
    def get(self, x):
        return x

try:
    Api().get(1)
except TypeError as e:
    print("TypeError:", e)
```

```text
calls: 2 | name: ping
after reset: 0
TypeError: Api.get() missing 1 required positional argument: 'x'
```

**Why it fails on methods.** A normal function stored in a class is a **descriptor**: it has a `__get__` that, on `instance.get`, returns a *bound method* with `self` pre-filled. A `CountCalls` instance has no `__get__`, so `Api().get` returns the `CountCalls` object itself, `self` is never supplied, and `1` lands in the `self` parameter of the original function.

**The fix: implement `__get__`** so the decorator behaves like a function:

```python
# Run: class_decorator_method_fix.py
import functools, types

class CountCalls:
    def __init__(self, func):
        functools.update_wrapper(self, func)
        self.func = func
        self.calls = 0

    def __call__(self, *args, **kwargs):
        self.calls += 1
        return self.func(*args, **kwargs)

    def __get__(self, obj, objtype=None):      # called on instance.get / Class.get
        if obj is None:
            return self                        # accessed on the class: return the decorator itself
        return types.MethodType(self, obj)     # bind self, exactly like a plain function does

class Api:
    @CountCalls
    def get(self, x):
        return x * 10

a, b = Api(), Api()
print(a.get(1), b.get(2))
print("calls (shared by ALL instances):", Api.get.calls)
```

```text
10 20
calls (shared by ALL instances): 2
```

Note the counter is **per decorated function, not per instance**: it lives on the one `CountCalls` object created when the class body ran.

**Class-based or function-based?** Default to a function (`def` + closure). Reach for a class only when the decorated callable needs **its own state or methods** (`.calls`, `.reset()`, `.cache_clear()`), and then remember `__get__` if it will ever decorate a method. (`functools.lru_cache` is the standard-library example: you get `f.cache_info()` and `f.cache_clear()` on the decorated function.)

A function wrapper can carry state too, by setting attributes on the wrapper:

```python
def count_calls(func):
    @functools.wraps(func)
    def wrapper(*a, **k):
        wrapper.calls += 1
        return func(*a, **k)
    wrapper.calls = 0
    return wrapper
```

This stays a plain function, so methods bind correctly with no extra work.

## 3. Class decorators

The same idea one level up: a decorator that receives a **class** and returns a class (usually the same one, modified or registered).

```python
# Run: class_decorators.py
from dataclasses import dataclass
from functools import total_ordering

PLUGINS = {}

def plugin(cls):                              # registration: returns the class untouched
    PLUGINS[cls.__name__.lower()] = cls
    return cls

def auto_repr(cls):                           # modification: adds a method
    def __repr__(self):
        fields = ", ".join(f"{k}={v!r}" for k, v in vars(self).items())
        return f"{cls.__name__}({fields})"
    cls.__repr__ = __repr__
    return cls

@plugin
@auto_repr
class Csv:
    def __init__(self, sep=","):
        self.sep = sep

@total_ordering                               # stdlib class decorator: derive <, <=, > from __eq__ and one of them
class Version:
    def __init__(self, n): self.n = n
    def __eq__(self, o): return self.n == o.n
    def __lt__(self, o): return self.n < o.n

@dataclass(frozen=True)                       # the most famous one: generates __init__/__repr__/__eq__/__hash__
class Point:
    x: int
    y: int

print(PLUGINS["csv"](sep=";"))
print(Version(1) <= Version(2), Version(3) > Version(2))
print(Point(1, 2))
```

```text
Csv(sep=';')
True True
Point(x=1, y=2)
```

For "run something whenever a subclass is defined" (plugin registries, auto-registration), `__init_subclass__` is often cleaner than a decorator because users don't have to remember to apply it (section 16 of the plan).

## 4. Async functions and generators: the plain-wrapper trap

Calling an `async def` function **does not run it**. It returns a **coroutine object**; the body runs only when something awaits it. A normal wrapper therefore sees "the call" finish in microseconds.

```python
# Run: async_decorators.py
import asyncio, functools, inspect, time

async def fetch():
    await asyncio.sleep(0.1)                  # pretend network call
    return "data"

def timed_wrong(func):                        # plain def around an async def: BUG
    @functools.wraps(func)
    def wrapper(*a, **k):
        start = time.perf_counter()
        result = func(*a, **k)                # only creates the coroutine; nothing has run
        took = time.perf_counter() - start
        print(f"  wrong : result is a {type(result).__name__}; measured under 50 ms: {took < 0.05}")
        return result
    return wrapper

def timed(func):                              # correct: pick the wrapper kind that matches the function
    if inspect.iscoroutinefunction(func):
        @functools.wraps(func)
        async def awrapper(*a, **k):          # async def + await
            start = time.perf_counter()
            try:
                return await func(*a, **k)
            finally:                          # try/finally now brackets the REAL work
                took = time.perf_counter() - start
                print(f"  async : {func.__name__} took at least 80 ms: {took >= 0.08}")
        return awrapper

    @functools.wraps(func)
    def wrapper(*a, **k):
        start = time.perf_counter()
        try:
            return func(*a, **k)
        finally:
            print(f"  sync  : {func.__name__} took under 50 ms: {time.perf_counter() - start < 0.05}")
    return wrapper

async def main():
    print("wrong wrapper:")
    r = timed_wrong(fetch)()
    print("  ...and the real work only happens now:", await r)

    print("correct wrapper:")
    print("  ->", await timed(fetch)())

    @timed
    def quick():                              # the same decorator also handles plain functions
        return 1
    quick()

asyncio.run(main())
print("is coroutine function after wraps?", inspect.iscoroutinefunction(timed(fetch)))
```

```text
wrong wrapper:
  wrong : result is a coroutine; measured under 50 ms: True
  ...and the real work only happens now: data
correct wrapper:
  async : fetch took at least 80 ms: True
  -> data
  sync  : quick took under 50 ms: True
is coroutine function after wraps? True
```

Practical rules:

- Detect with **`inspect.iscoroutinefunction(func)`**. Keep the async-ness visible: if a decorator turns an `async def` into a plain function, frameworks that branch on it (FastAPI decides whether to `await` an endpoint or run it in a thread) will treat it wrongly.
- Write **two wrappers** (sync and async) inside one decorator; do not try to make one wrapper do both.
- Inside an async wrapper never call blocking code (`time.sleep`, `requests.get`): it **freezes the whole event loop**. A retry decorator must `await asyncio.sleep(...)`.
- In 3.14 `asyncio.iscoroutinefunction` is deprecated; use the `inspect` one.

### Generators have the same trap

```python
# Run: generator_decorator.py
import functools

def traced(func):
    @functools.wraps(func)
    def wrapper(*a, **k):
        print("  wrapper: calling")
        try:
            return func(*a, **k)               # returns a generator OBJECT; body has not started
        finally:
            print("  wrapper: finished (but the generator hasn't run!)")
    return wrapper

@traced
def count(n):
    for i in range(n):
        yield i

gen = count(2)
print("got:", type(gen).__name__)
print("values:", list(gen))                    # the body runs here, outside the wrapper's try/finally

def traced_properly(func):
    @functools.wraps(func)
    def wrapper(*a, **k):
        print("  wrapper: start")
        try:
            yield from func(*a, **k)           # a generator wrapper: stays inside while iterating
        finally:
            print("  wrapper: really finished")
    return wrapper

print("values:", list(traced_properly(count.__wrapped__)(2)))
```

```text
  wrapper: calling
  wrapper: finished (but the generator hasn't run!)
got: generator
values: [0, 1]
  wrapper: start
  wrapper: really finished
values: [0, 1]
```

Detect with `inspect.isgeneratorfunction(func)` / `inspect.isasyncgenfunction(func)`. This matters in AI code: **token-streaming** functions from an LLM client are (async) generators, and a logging/retry wrapper that doesn't `yield from` / `async for` only guards the *creation* of the stream, not the stream itself.

## 5. Shared state in a decorator is shared by everyone

The closure variable, the class attribute, the cache dict: all live **once per decorated function**, across all callers and all threads.

```python
import functools, threading

def count_calls(func):
    lock = threading.Lock()
    @functools.wraps(func)
    def wrapper(*a, **k):
        with lock:                             # `calls += 1` is read-modify-write, not atomic across threads
            wrapper.calls += 1
        return func(*a, **k)
    wrapper.calls = 0
    return wrapper
```

(The GIL stops two threads running bytecode at the same instant, but `x += 1` compiles to several bytecodes and a thread switch can land between them, so updates can be lost. On free-threaded builds it is even less safe. See the concurrency section.) Per-request state such as a request ID belongs in **`contextvars`**, not a module-level variable, so it follows each `asyncio` task rather than being shared.

## 6. Pitfalls

> [!WARNING]
> - **`@retry` vs `@retry()`**: mixing them up gives `TypeError` or silently wrong behaviour. Support both with `func=None, *`, or fail loudly.
> - **Class-based decorator on a method without `__get__`**: `self` goes missing.
> - **`wraps` on a class-based decorator** is `functools.update_wrapper(self, func)`; forgetting it loses `__name__`/`__doc__`.
> - **Sync wrapper around `async def` / generator**: measures, retries and catches *nothing* real.
> - **Blocking call in an async wrapper** (`time.sleep` for back-off) stalls every task on the loop.
> - **State in the closure is global to the function**: a per-instance counter needs the state stored on `self` or a `WeakKeyDictionary`, not on the decorator.
> - **Decorator arguments are evaluated once**, at definition: `@cache(ttl=time.time() + 60)` fixes the deadline at import time. Pass a *duration* or a *callable*.

## 7. Interview Q&A

<details>
<summary><b>Q1.</b> Why does a decorator with arguments need three nested functions?</summary>

Three different moments need three different scopes: the settings (`@retry(3)`), the function being decorated, and the arguments of each call. `retry(3)` returns the real decorator; that decorator takes `func` and returns the wrapper; the wrapper takes the call arguments.
</details>

<details>
<summary><b>Q2.</b> How do you let one decorator be used as both <code>@d</code> and <code>@d(opt=1)</code>?</summary>

`def d(func=None, *, opt=...)`: if `func` is not `None` the decorator was used bare, so return `decorator(func)`; otherwise return `decorator`. Keyword-only options prevent `@d("x")` being misread as the function.
</details>

<details>
<summary><b>Q3.</b> Your class-based decorator works on functions but raises <code>missing 1 required positional argument</code> on methods. Why and how do you fix it?</summary>

Plain functions are descriptors (`__get__` returns a bound method). An instance of your class isn't, so attribute access returns the decorator object itself and `self` is never passed. Implement `__get__(self, obj, objtype=None)` returning `types.MethodType(self, obj)` (and `self` when `obj is None`), or use a function-based decorator.
</details>

<details>
<summary><b>Q4.</b> Why is a plain <code>def wrapper</code> around an <code>async def</code> function wrong, and how do you write one that handles both?</summary>

Calling an `async def` only builds a coroutine; the wrapper's timing, `try/except` and retry logic wrap that cheap construction, and the exception surfaces later at the caller's `await`. Check `inspect.iscoroutinefunction(func)` and return an `async def` wrapper that `await`s in that case, a plain one otherwise.
</details>

<details>
<summary><b>Q5.</b> Decorator state (a call counter or cache) is read from many threads. What goes wrong and what do you do?</summary>

Compound updates (`x += 1`, check-then-insert) are not atomic even with the GIL, so updates are lost or duplicated work happens. Guard with a `threading.Lock` (or use an atomic structure). For per-request data use `contextvars`, not shared state.
</details>

<details>
<summary><b>Q6.</b> Class decorator vs <code>__init_subclass__</code> vs metaclass?</summary>

All three hook class creation. A **class decorator** runs after the class exists and must be applied explicitly; **`__init_subclass__`** runs automatically for every subclass of a base (best for registries); a **metaclass** controls creation itself and is the heaviest; reach for it last.
</details>

## 8. Predict the output

<details>
<summary><b>P1.</b> What happens?</summary>

```python
def retry(times):
    def deco(func):
        def wrapper(*a, **k):
            for _ in range(times):
                try: return func(*a, **k)
                except Exception: pass
        return wrapper
    return deco

@retry
def f(): return 1

f()
```

`@retry` calls `retry(f)`, which returns `deco` (the function `f` was bound to `times`). So `f` is now `deco`, and `f()` raises `TypeError: retry.<locals>.deco() missing 1 required positional argument: 'func'`. The bug is the missing parentheses: should be `@retry(3)`.
</details>

<details>
<summary><b>P2.</b> What does this print?</summary>

```python
import asyncio
def deco(func):
    def wrapper(*a, **k):
        try:
            return func(*a, **k)
        except ZeroDivisionError:
            return "caught"
    return wrapper

@deco
async def boom():
    return 1 / 0

print(asyncio.run(boom()))
```

The `ZeroDivisionError` is **not** caught: `wrapper` returns the coroutine, and the error is raised when `asyncio.run` awaits it, outside the `try`. The program crashes with a traceback instead of printing `caught`.
</details>

<details>
<summary><b>P3.</b> What is the counter after this?</summary>

```python
class Api:
    @CountCalls           # the version WITH __get__, §2
    def get(self): ...

Api().get(); Api().get()
print(Api.get.calls)
```

`2`. The `CountCalls` instance is one object attached to the class, so the count is shared across instances.
</details>

## Further reading

- Python docs: [Descriptor HowTo Guide](https://docs.python.org/3/howto/descriptor.html) (why functions bind), [`inspect.iscoroutinefunction`](https://docs.python.org/3/library/inspect.html#inspect.iscoroutinefunction), [`contextvars`](https://docs.python.org/3/library/contextvars.html)

---
[↑ Back to section index](README.md)
