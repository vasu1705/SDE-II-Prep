# The `functools` Toolbox: `partial`, Caching, Dispatch & Context-Manager Decorators

> **Level:** SDE-II · **Area:** Python · **Prereqs:** [Decorator basics](01-closures-and-decorator-basics.md), [class-based & async](02-parametrised-class-based-and-async-decorators.md) · **Next:** [Production wrappers](04-production-wrappers.md)

## TL;DR

- **Don't hand-roll what the standard library ships.** `functools` has the wrappers interviewers expect you to know: `wraps`, `partial`, `lru_cache`/`cache`, `cached_property`, `singledispatch`, `total_ordering`.
- **`partial(f, a, b=1)`** freezes arguments into a new callable. Prefer it over `lambda` when handing work to `executor.map` or `loop.run_in_executor` (neither forwards keyword arguments), or when you need it **picklable**.
- **`lru_cache`**: memoises on **hashable** arguments; thread-safe structure but **not stampede-safe**; `cache` is the unbounded version (a slow memory leak in long-running services).
- Three real **traps**: `lru_cache` on an **instance method keeps the instance alive**, on an **`async def` it caches the coroutine** (second `await` raises), and it **returns the same mutable object** every time.
- **`cached_property`** = compute once per **instance**, store in `__dict__`. **`singledispatch`** = runtime overload on the first argument's type (Java overloads are chosen at compile time).
- A `@contextmanager` context manager can **double as a decorator** with no extra code.

## 1. `partial`: freeze some arguments

```python
# Run: partial_demo.py
import asyncio, pickle
from functools import partial

def power(base, exp):
    return base ** exp

square = partial(power, exp=2)               # new callable with exp pre-filled
print(square(9), "| func:", square.func.__name__, "| keywords:", square.keywords)

# 1) run_in_executor(executor, fn, *args) and executor.map(fn, *iterables) forward POSITIONAL args only. partial fills the gap.
async def main():
    loop = asyncio.get_running_loop()
    ordered = await loop.run_in_executor(None, partial(sorted, [3, 1, 2], reverse=True))
    print("sorted in a worker thread:", ordered)
asyncio.run(main())

# 2) partial objects are introspectable and picklable (needed to send work to another PROCESS); lambdas are not
print("pickle partial:", len(pickle.dumps(partial(power, 2))) > 0)
try:
    pickle.dumps(lambda x: power(2, x))
except Exception as e:
    print("pickle lambda ->", type(e).__name__)
```

```text
81 | func: power | keywords: {'exp': 2}
sorted in a worker thread: [3, 2, 1]
pickle partial: True
pickle lambda -> PicklingError
```

`partial` vs `lambda`: a lambda is fine inline; use `partial` when you need `.func/.args/.keywords`, pickling (`ProcessPoolExecutor`, `multiprocessing`), or to avoid the **late-binding trap** from note 1. (`functools.partialmethod` is the same thing for methods.)

## 2. `lru_cache` / `cache`: memoisation

```python
# Run: lru_cache_basics.py
from functools import lru_cache

calls = 0

@lru_cache(maxsize=None)                  # identical to @functools.cache (3.9+): unbounded
def fib(n):
    global calls
    calls += 1
    return n if n < 2 else fib(n - 1) + fib(n - 2)   # recursive calls go through the wrapper (note 1, §9)

print(fib(30), "-> body ran", calls, "times (not ~2.7 million)")
print(fib.cache_info())

@lru_cache(maxsize=2)                     # bounded: evicts the LEAST RECENTLY USED entry
def sq(n):
    print("  compute", n)
    return n * n

sq(1); sq(2); sq(1); sq(3)                # 3 evicts 2 (1 was used more recently)
sq(2)                                     # so 2 is recomputed
print(sq.cache_info())

# --- how keys are built ------------------------------------------------
@lru_cache
def add(a, b):
    return a + b

add(1, 2); add(a=1, b=2); add(b=2, a=1); add(1, 2)
print("positional vs keyword vs reordered keyword:", add.cache_info())   # 3 distinct keys + 1 hit
try:
    add([1], [2])                         # arguments must be hashable
except TypeError as e:
    print("TypeError:", e)

# --- returns the SAME object every time --------------------------------
@lru_cache
def default_tags():
    return ["a", "b"]

default_tags().append("HACKED")
print(default_tags())                     # the cache now holds the mutated list
```

```text
832040 -> body ran 31 times (not ~2.7 million)
CacheInfo(hits=28, misses=31, maxsize=None, currsize=31)
  compute 1
  compute 2
  compute 3
  compute 2
CacheInfo(hits=1, misses=4, maxsize=2, currsize=2)
positional vs keyword vs reordered keyword: CacheInfo(hits=1, misses=3, maxsize=128, currsize=3)
TypeError: unhashable type: 'list'
['a', 'b', 'HACKED']
```

Facts to state in an interview:

| Fact | Why it matters |
|---|---|
| keys are built from the **arguments**, so they must be **hashable** | lists/dicts/sets as arguments raise `TypeError`; pass tuples/frozensets |
| `f(1, 2)`, `f(a=1, b=2)`, `f(b=2, a=1)` are **different keys** | normalise call style or you get duplicate work |
| `cache_info()` / `cache_clear()` are added to the function | observability and test isolation |
| the cache **structure** is thread-safe, but two threads that miss at the same time **both run the function** | not stampede-safe; for expensive calls add your own per-key lock/future |
| `maxsize=None` / `@cache` is **unbounded** | memory grows forever in a service; always bound it (`maxsize=1024`) |
| no TTL, no invalidation by key | for expiry use `cachetools.TTLCache` or the wrapper in note 4 |
| returns the **same object** | cache immutable values (tuples, ints, frozen dataclasses) or copy on the way out |

### Trap 1: `lru_cache` on an instance method keeps the instance alive

`self` is part of the key, so the cache holds a strong reference to every instance it has seen, for as long as the (class-level) cache exists.

```python
# Run: lru_cache_method_leak.py
import gc, weakref
from functools import lru_cache

class Leaky:
    @lru_cache(maxsize=None)              # one cache on the CLASS, keyed by (self, x)
    def compute(self, x):
        return x * 2

class Safe:
    def __init__(self):
        self.compute = lru_cache(maxsize=128)(self._compute)   # a cache PER INSTANCE, dies with it
    def _compute(self, x):
        return x * 2

def alive_after_delete(cls):
    obj = cls()
    obj.compute(1)
    ref = weakref.ref(obj)
    del obj
    gc.collect()
    return ref() is not None

print("Leaky instance still alive after del:", alive_after_delete(Leaky))
print("Safe  instance still alive after del:", alive_after_delete(Safe))
```

```text
Leaky instance still alive after del: True
Safe  instance still alive after del: False
```

Fixes, best first: cache a **module-level function** taking only hashable *values* (not `self`); a **per-instance cache** as above; `cached_property` for zero-argument values; or `weakref`-keyed caches.

### Trap 2: `lru_cache` on `async def` caches the coroutine, not the result

```python
# Run: async_cache.py
import asyncio, functools
from functools import lru_cache

@lru_cache(maxsize=None)
async def bad_get(x):
    await asyncio.sleep(0)
    return x

def async_cache(func):                       # a minimal correct version: cache the TASK, not the coroutine
    tasks = {}
    @functools.wraps(func)
    async def wrapper(*args):
        task = tasks.get(args)
        if task is None:
            task = tasks[args] = asyncio.ensure_future(func(*args))
        try:
            return await asyncio.shield(task)    # shield: one caller's cancellation must not kill the shared task
        except Exception:
            tasks.pop(args, None)                # don't cache failures forever
            raise
    return wrapper

runs = 0
fail_first = True

@async_cache
async def load(key):
    global runs, fail_first
    runs += 1
    await asyncio.sleep(0.01)
    if fail_first:
        fail_first = False
        raise ConnectionError("boom")
    return key.upper()

async def main():
    print(await bad_get(1))
    try:
        print(await bad_get(1))
    except RuntimeError as e:
        print("second await of lru_cache'd coroutine ->", e)

    results = await asyncio.gather(*(load("a") for _ in range(5)), return_exceptions=True)
    print("5 concurrent callers, 1st attempt:", {type(r).__name__ for r in results}, "| body ran", runs, "time(s)")
    results = await asyncio.gather(*(load("a") for _ in range(5)))
    print("5 concurrent callers, retry:       ", set(results), "| body ran", runs, "times total")

asyncio.run(main())
```

```text
1
second await of lru_cache'd coroutine -> cannot reuse already awaited coroutine
5 concurrent callers, 1st attempt: {'ConnectionError'} | body ran 1 time(s)
5 concurrent callers, retry:        {'A'} | body ran 2 times total
```

Two bonuses of caching the **task**: callers that arrive while the first is still in flight **share it** (stampede protection / request coalescing), and failures are **evicted** so the next call retries. In production use a library (`async-lru`'s `alru_cache`) rather than this sketch, which has no size limit or TTL.

## 3. `cached_property`: compute once per instance

```python
# Run: cached_property_demo.py
from functools import cached_property

class Report:
    def __init__(self, rows):
        self.rows = rows

    @property
    def count(self):                          # recomputed on every access
        print("  (count computed)")
        return len(self.rows)

    @cached_property
    def total(self):                          # computed on first access, then stored on the instance
        print("  (total computed)")
        return sum(self.rows)

r = Report([1, 2, 3])
r.count; r.count
r.total; r.total
print("instance __dict__:", r.__dict__)       # the value now lives here and shadows the descriptor
r.rows.append(4)
print("stale on purpose:", r.total)           # still 6: it never recomputes
del r.total                                   # invalidate by deleting the attribute
print("after del:", r.total)
```

```text
  (count computed)
  (count computed)
  (total computed)
instance __dict__: {'rows': [1, 2, 3], 'total': 6}
stale on purpose: 6
  (total computed)
after del: 10
```

Rules: it is **per instance** (unlike `lru_cache` on a method), needs a writable instance `__dict__` (so **not with `__slots__`** unless `__dict__` is a slot), and the value goes **stale** if its inputs change. Before 3.12 it took a lock shared by all instances of the property; 3.12 removed it, so with threads two callers can both compute the value. Don't put side effects with global consequences in it.

## 4. `singledispatch`: overloading by runtime type

Java chooses an overload at **compile time** from the static types. `singledispatch` chooses an implementation at **runtime** from the type of the **first argument**.

```python
# Run: singledispatch_demo.py
from functools import singledispatch
from datetime import date
from decimal import Decimal

@singledispatch
def to_json(value):                           # the fallback for unregistered types
    raise TypeError(f"cannot serialise {type(value).__name__}")

@to_json.register
def _(value: int | str | bool | None):        # registered from the annotation (union types need 3.11+)
    return value

@to_json.register
def _(value: list):
    return [to_json(v) for v in value]

@to_json.register
def _(value: dict):
    return {k: to_json(v) for k, v in value.items()}

@to_json.register(date)                       # or pass the type explicitly
def _(value):
    return value.isoformat()

@to_json.register(Decimal)
def _(value):
    return str(value)                         # never float() money

print(to_json({"id": 7, "tags": ["a", "b"], "due": date(2026, 12, 10), "amount": Decimal("19.99")}))
try:
    to_json({1, 2})                           # set: not registered
except TypeError as e:
    print("TypeError:", e)
print("registered types:", sorted(t.__name__ for t in to_json.registry))
```

```text
{'id': 7, 'tags': ['a', 'b'], 'due': '2026-12-10', 'amount': '19.99'}
TypeError: cannot serialise set
registered types: ['Decimal', 'NoneType', 'bool', 'date', 'dict', 'int', 'list', 'object', 'str']
```

It dispatches on the **first argument only**, follows the **MRO** (a subclass uses its parent's implementation), and the registry makes it **open for extension**: a plugin can add a type without editing the original function (the Open/Closed principle without an `if isinstance` ladder). For methods use `singledispatchmethod`. When you need to match on the *shape* of data rather than its type, use `match` (modern Python, section 12).

## 5. A context manager that doubles as a decorator

Context managers built with `@contextlib.contextmanager` (or inheriting `ContextDecorator`) can wrap a **whole function** with one line. Great for timing, tracing spans, temporary settings, DB transactions.

```python
# Run: contextmanager_as_decorator.py
from contextlib import contextmanager

@contextmanager
def announce(label):
    print(f"  enter {label}")
    try:
        yield
    finally:                                   # runs on success AND on exception
        print(f"  exit  {label}")

@announce("job")                               # used as a decorator ...
def job(n):
    print(f"  working on {n}")

job(1); job(2)                                 # ... a fresh context per call

print("as a with-block:")
with announce("block"):                        # ... and as a normal with-statement
    print("  inside")
```

```text
  enter job
  working on 1
  exit  job
  enter job
  working on 2
  exit  job
as a with-block:
  enter block
  inside
  exit  block
```

## 6. The rest of the toolbox

| Tool | One-liner | Typical use |
|---|---|---|
| `wraps` / `update_wrapper` | copy metadata onto a wrapper | every decorator |
| `partial`, `partialmethod` | pre-fill arguments | executor/callback plumbing, picklable callables |
| `lru_cache`, `cache` | memoise on hashable args | pure functions, config/lookups |
| `cached_property` | compute-once attribute | expensive derived field |
| `singledispatch(method)` | runtime overload on arg 1 | serializers, visitors, extensible handlers |
| `total_ordering` | derive comparisons from `__eq__` + one of `<,<=,>,>=` | sortable domain objects (a frozen `dataclass(order=True)` is often simpler) |
| `reduce(f, it, init)` | fold | rarely clearer than a loop or `sum`/`max`/`itertools` |
| `cmp_to_key` | adapt an old `cmp(a, b)` to `sort(key=...)` | custom multi-field ordering |
| `contextlib.ContextDecorator` | CM usable as decorator | §5 |

## 7. Pitfalls

> [!WARNING]
> - **`@cache` / `maxsize=None` in a long-running service** grows without bound; keys include every distinct argument tuple.
> - **`lru_cache` on methods** pins every `self`; **on `async def`** caches a one-shot coroutine; **on impure functions** (reads time, DB, env) freezes the first answer.
> - **Mutable return values** are shared: mutate one caller's copy and everyone sees it.
> - **Unhashable arguments** (`list`, `dict`) raise `TypeError`; converting them to tuples at the call site changes the key.
> - **`cached_property` goes stale**, doesn't work with `__slots__`, and isn't an invalidation strategy.
> - **`singledispatch` ignores everything but argument 1**, and the fallback `object` implementation is what silently swallows types you forgot to register: make it raise.
> - **`partial` with positional args**: arguments are applied *left to right*; extra call-time positionals are appended after, which surprises people who expected to fill the *middle*.

## 8. Interview Q&A

<details>
<summary><b>Q1.</b> How does <code>lru_cache</code> work and what are its limits?</summary>

It wraps the function with a dict keyed by the call's arguments (so they must be hashable) plus a doubly linked list to track recency and evict the least recently used entry once `maxsize` is reached. Structure is thread-safe but concurrent misses can run the function twice; no TTL; same object returned each time; `cache_info`/`cache_clear` available.
</details>

<details>
<summary><b>Q2.</b> Why is <code>@lru_cache</code> on an instance method a memory leak?</summary>

The cache is created once on the class and its keys include `self`, so every instance that ever called the method stays strongly referenced until it is evicted or cleared. Use a per-instance cache, a module-level function, or `cached_property`.
</details>

<details>
<summary><b>Q3.</b> What happens if you put <code>@lru_cache</code> on an <code>async def</code>?</summary>

You cache the coroutine **object**; the first `await` works, the second raises `RuntimeError: cannot reuse already awaited coroutine`. Cache the result via a task/future (or use `async-lru`).
</details>

<details>
<summary><b>Q4.</b> <code>property</code> vs <code>cached_property</code> vs <code>lru_cache</code> on a method?</summary>

`property` recomputes every access. `cached_property` computes once and stores it in the instance `__dict__` (per instance, no arguments, goes stale, needs `__dict__`). `lru_cache` on a method caches by arguments across instances in a class-level cache and pins instances.
</details>

<details>
<summary><b>Q5.</b> When would you use <code>partial</code> instead of a lambda?</summary>

When the callable must be pickled (process pools), introspected, or passed where only positional arguments are forwarded (`loop.run_in_executor`, `executor.map`): `partial` carries the keywords. (`executor.submit` and `asyncio.to_thread` do accept `**kwargs`.) It also avoids late-binding bugs because arguments are bound at creation.
</details>

<details>
<summary><b>Q6.</b> How does <code>singledispatch</code> differ from Java overloading?</summary>

Java overloads are resolved at **compile time** from static types; `singledispatch` resolves at **runtime** from the actual type of the first argument (honouring inheritance), and new implementations can be registered after the fact.
</details>

## 9. Predict the output

<details>
<summary><b>P1.</b> What does this print?</summary>

```python
from functools import lru_cache
@lru_cache
def f(x): return [x]

a = f(1); a.append(2)
print(f(1), f.cache_info().hits)
```

`[1, 2] 1`. The second call is a cache hit returning the very same list the caller mutated.
</details>

<details>
<summary><b>P2.</b> How many cache misses?</summary>

```python
@lru_cache
def g(a, b): ...
g(1, 2); g(1, b=2); g(b=2, a=1); g(1, 2)
```

Three misses, one hit: positional, mixed and reordered-keyword calls build different keys; only the last call matches the first.
</details>

<details>
<summary><b>P3.</b> Is the object freed?</summary>

```python
class C:
    @lru_cache
    def m(self): return 1
c = C(); c.m(); del c
```

No. The class-level cache holds `c` as part of the key `(c,)`, so it stays alive (until `C.m.cache_clear()` or eviction). Compare `weakref.ref(c)()` after `gc.collect()`.
</details>

## Further reading

- Python docs: [`functools`](https://docs.python.org/3/library/functools.html), [`contextlib`](https://docs.python.org/3/library/contextlib.html); libraries: [`cachetools`](https://pypi.org/project/cachetools/), [`async-lru`](https://pypi.org/project/async-lru/)

---
[↑ Back to section index](README.md)
