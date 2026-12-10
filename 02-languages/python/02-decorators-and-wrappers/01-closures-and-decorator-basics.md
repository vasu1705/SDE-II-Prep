# Closures & Decorators from Scratch

> **Level:** SDE-II · **Area:** Python · **Prereqs:** none (functions, `*args/**kwargs`) · **Next:** [Parametrised, class-based & async decorators](02-parametrised-class-based-and-async-decorators.md)

## TL;DR

- A **decorator** is just a callable that takes a function and returns a (usually different) callable. `@d` above `def f` means exactly `f = d(f)`. Nothing more.
- That line runs **once, at definition (import) time**, not per call. The *returned wrapper* runs on every call.
- A wrapper lets you run code **before / after / instead of** the real function without touching its source: logging, timing, retry, caching, auth.
- It works because of **closures**: the inner `wrapper` remembers `func` (and any other captured variable) after the outer function has returned.
- Always use **`@functools.wraps(func)`** inside, or the decorated function loses its name, docstring, signature and annotations.
- Stacked decorators are **applied bottom-up and execute top-down** (the top one is the outermost layer).
- Coming from Java: a decorator is **not** an annotation. A Java annotation is inert metadata that something else must read; a Python decorator is *executable code that rewrites the function itself* (§8).

## The analogy: a security desk in front of an office

- The real function is the **person in the office**. The decorator builds a **front desk** and then *takes over the person's name plate*, so callers who ask for "add" now reach the desk.
- The desk can **check ID before** letting the call through, **time the visit**, **log it**, or **turn it away** (auth, rate limit, cache hit). After the person answers, the desk can inspect or reshape the **reply**.
- Callers can't tell a desk exists, **if** the desk copies the person's name plate onto itself. That copying is `functools.wraps`.
- Two decorators = two desks in a row. The outer one is the first the visitor meets and the last they leave through.

```mermaid
sequenceDiagram
    participant C as caller
    participant W as wrapper (the "desk")
    participant F as real function
    C->>W: add(2, b=3)
    Note over W: before: log, check, start timer
    W->>F: func(2, b=3)
    F-->>W: 5
    Note over W: after: log result, stop timer
    W-->>C: 5
```

## 1. Functions are objects

Everything a decorator does rests on one fact: a function is a normal object. You can bind it to another name, pass it, return it, and hang attributes on it.

```python
# Run: functions_are_objects.py
def greet(name: str) -> str:
    """Say hello."""
    return f"hello {name}"

say = greet                         # a second NAME for the same object (no copy)
print(say is greet, say.__name__)
greet.calls = 0                     # functions can carry attributes (frameworks use this for metadata)
print("attribute:", greet.calls)

def apply(fn, value):               # pass a function in
    return fn(value)
print(apply(greet, "ana"))

def make_greeter(greeting):         # return a function out
    def inner(name):
        return f"{greeting} {name}"
    return inner
print(make_greeter("hi")("ben"))
print(type(greet).__name__, callable(greet))
```

```text
True greet
attribute: 0
hello ana
hi ben
function True
```

Anything with a `__call__` method is **callable**, so a class instance can also be a decorator (note 2).

## 2. Closures: how the inner function remembers

A **closure** is an inner function plus the variables it captured from the enclosing scope. Python stores each captured variable in a **cell**; the cell outlives the outer call.

```python
# Run: closures.py
def make_counter():
    count = 0
    def inc():
        nonlocal count              # rebind the captured variable (reading alone needs no keyword)
        count += 1
        return count
    return inc

a, b = make_counter(), make_counter()
print(a(), a(), b())                # each make_counter() call has its OWN cell
print(a.__code__.co_freevars, a.__closure__[0].cell_contents)

def broken():
    n = 0
    def inc():
        n += 1                      # assignment makes n LOCAL to inc -> read-before-write
    try:
        inc()
    except UnboundLocalError as e:
        print("without nonlocal ->", type(e).__name__)
broken()

# The classic trap: closures capture the VARIABLE, not its value at that moment ("late binding")
fns = [lambda: i for i in range(3)]
print([f() for f in fns])                       # all see the final i
fixed = [lambda i=i: i for i in range(3)]       # default arg is evaluated NOW
print([f() for f in fixed])
```

```text
1 2 1
('count',) 2
without nonlocal -> UnboundLocalError
[2, 2, 2]
[0, 1, 2]
```

Why this matters for decorators: `wrapper` is a closure over `func`. If you ever create wrappers in a loop (e.g. one per route or per retry config), remember late binding.

## 3. A decorator from scratch

```python
# Run: first_decorator.py
import functools

def log_calls(func):
    print(f"[decorating] {func.__name__}")            # runs ONCE, when the def statement executes
    @functools.wraps(func)
    def wrapper(*args, **kwargs):                     # runs on EVERY call
        print(f"[before] {func.__name__} args={args} kwargs={kwargs}")
        result = func(*args, **kwargs)                # call the real function
        print(f"[after]  {func.__name__} -> {result!r}")
        return result                                 # forget this and every call returns None
    return wrapper

print("defining add...")

@log_calls
def add(a, b=0):
    """Add two numbers."""
    return a + b

print("defined; calling now")
add(2, b=3)
add(5)
print(add.__wrapped__(1, 1))       # wraps() leaves the original reachable (bypasses the wrapper)
```

```text
defining add...
[decorating] add
defined; calling now
[before] add args=(2,) kwargs={'b': 3}
[after]  add -> 5
[before] add args=(5,) kwargs={}
[after]  add -> 5
2
```

Read the order: `[decorating]` printed **before** the first call and only once. This is why decorators with side effects at decoration time (registering, reading config, opening files) are an **import-time** hazard.

Four things every wrapper needs:

1. **`*args, **kwargs`** so it forwards any signature unchanged.
2. **`return func(...)`'s result** (or a deliberately changed one).
3. **`@functools.wraps(func)`** (next section).
4. Exceptions from `func` should normally **propagate untouched** unless the wrapper's whole job is to handle them (retry, fallback). Catch the narrowest exception you mean to handle, never a bare `except:`.

## 4. Why `functools.wraps` is not optional

```python
# Run: wraps_matters.py
import functools, inspect

def naive(func):
    def wrapper(*a, **k):
        return func(*a, **k)
    return wrapper

def proper(func):
    @functools.wraps(func)
    def wrapper(*a, **k):
        return func(*a, **k)
    return wrapper

@naive
def f1(x: int, y: int = 2) -> int:
    """doc f1"""
    return x + y

@proper
def f2(x: int, y: int = 2) -> int:
    """doc f2"""
    return x + y

for f in (f1, f2):
    print(f"{f.__name__:8} doc={f.__doc__!r:10} sig={inspect.signature(f)}  qualname={f.__qualname__}")
print(f2.__annotations__)
```

```text
wrapper  doc=None       sig=(*a, **k)  qualname=naive.<locals>.wrapper
f2       doc='doc f2'   sig=(x: int, y: int = 2) -> int  qualname=f2
{'x': <class 'int'>, 'y': <class 'int'>, 'return': <class 'int'>}
```

`wraps` copies `__module__`, `__name__`, `__qualname__`, `__doc__`, `__annotations__` and merges `__dict__`, and sets **`__wrapped__`**, which `inspect.signature` follows to report the *original* signature.

What breaks without it:

| Without `wraps` | Consequence |
|---|---|
| every function is named `wrapper` | useless logs and stack traces; two decorated functions look identical |
| docstring lost | `help()`, Sphinx, and **FastAPI/OpenAPI descriptions** go empty |
| signature shows `(*a, **k)` | frameworks that **inspect signatures** (FastAPI, pytest fixtures, LLM tool schemas) see no parameters and fail or misbehave |
| `__qualname__` lost | pickling the function (e.g. to send it to a `multiprocessing` worker) can fail: pickle looks functions up by module + qualname |
| no `__wrapped__` | cannot unwrap in tests (`inspect.unwrap`) |

`wraps` does not change how the call works; only metadata.

## 5. A decorator doesn't have to wrap anything

The contract is "take a function, return something". Returning the **same function** after a side effect is a very common pattern: **registration**. This is how Flask/FastAPI routes, pytest marks and plugin systems work.

```python
# Run: registry_decorator.py
COMMANDS = {}

def command(func):
    COMMANDS[func.__name__] = func      # side effect at decoration time
    return func                         # hand back the ORIGINAL, untouched: zero call overhead

@command
def start():  return "starting"

@command
def stop():   return "stopping"

def dispatch(name):
    return COMMANDS[name]()

print(sorted(COMMANDS), dispatch("stop"), start())   # start() is still the plain function
```

```text
['start', 'stop'] stopping starting
```

## 6. Stacking: bottom-up application, top-down execution

```python
# Run: stacking_order.py
import functools

def layer(name):
    def deco(func):
        @functools.wraps(func)
        def wrapper(*a, **k):
            print(f"  -> enter {name}")
            r = func(*a, **k)
            print(f"  <- exit  {name}")
            return r
        return wrapper
    return deco

@layer("outer")        # applied LAST, so it is the outermost desk
@layer("inner")        # applied FIRST, wraps the real function
def work():
    print("     work body")

# the decorator syntax above is exactly this:
def work2():
    print("     work body")
work2 = layer("outer")(layer("inner")(work2))

work()
print("same thing, written out:")
work2()
```

```text
  -> enter outer
  -> enter inner
     work body
  <- exit  inner
  <- exit  outer
same thing, written out:
  -> enter outer
  -> enter inner
     work body
  <- exit  inner
  <- exit  outer
```

(`layer("x")` is a decorator *factory*: a function that returns a decorator. That's note 2; here it just gives each layer a name.)

**Rule of thumb:** read the stack from the bottom up to see the order of application, from the top down to see the order of execution. Order is a **correctness** question, not style: `@cache` above `@require_auth` would serve user A's cached result to user B without ever running the auth check (note 4).

## 7. Decorating methods

A method is just a function that receives `self` as its first positional argument, so `*args, **kwargs` forwards it transparently. The trap is **stacking with `@classmethod`, `@staticmethod` and `@property`**: those wrap the function into a *descriptor object*, which is not directly callable.

```python
# Run: decorating_methods.py
import functools

def log_calls(func):
    @functools.wraps(func)
    def wrapper(*args, **kwargs):
        print(f"  call {func.__name__}")
        return func(*args, **kwargs)
    return wrapper

class Service:
    @log_calls
    def run(self, x):                 # self arrives in *args[0]
        return x * 2

    @classmethod
    @log_calls                        # RIGHT: classmethod outermost, decorating the plain function
    def build(cls):
        return cls()

    @log_calls                        # WRONG: log_calls receives a classmethod OBJECT
    @classmethod
    def build_bad(cls):
        return cls()

s = Service.build()
print(s.run(21))
try:
    Service.build_bad()
except TypeError as e:
    print("wrong order ->", type(e).__name__, e)
```

```text
  call build
  call run
42
  call build_bad
wrong order -> TypeError 'classmethod' object is not callable
```

Note that the wrapper *does* run (`call build_bad` is printed) and only fails when it tries to call the `classmethod` object.

The same rule applies to `@staticmethod` and `@property`: **`@classmethod` / `@staticmethod` / `@property` go on the outside, your own decorators go underneath.**

## 8. Decorator vs Java annotation (and Spring AOP)

| | Java annotation (`@Transactional`, `@Cacheable`) | Python decorator |
|---|---|---|
| What it is | **metadata** attached to a class/method; does nothing by itself | **executable code** that runs at definition time and returns a replacement |
| Who adds behaviour | something else reads it: Spring proxy, annotation processor, reflection | the decorator itself, directly |
| When | compile time (processor) or runtime (reflection/proxy at call) | **import time** (the wrapper then runs per call) |
| Self-invocation trap | `this.foo()` bypasses the Spring proxy, so `@Transactional` is skipped | none: the *name* is rebound, so `self.foo()` always reaches the wrapper |
| Python's "pure metadata" analogue | | `typing.Annotated[...]`, function attributes, `pytest.mark`: see [note 5](05-typing-decorators-and-framework-patterns.md) |

So when someone asks "Python's equivalent of Spring's `@Transactional` / `@Cacheable` / `@Retryable`": a **decorator** (or a context manager for a block of code), and it's genuinely simpler: no proxy, no bytecode generation.

## 9. Pitfalls

> [!WARNING]
> - **Forgetting `return func(...)`** → the decorated function now returns `None` everywhere.
> - **Forgetting `@functools.wraps`** → renamed `wrapper`, lost docstring and signature.
> - **Calling the decorator with parentheses by mistake** (`@log_calls()` when it takes the function directly) → `TypeError: log_calls() missing 1 required positional argument`. The opposite mistake, `@retry` when `retry` is a factory, silently passes the *function* as the setting and fails later. Note 2 shows how to accept both.
> - **Import-time side effects** in the decorator body (network, files, env reads) run when the module is imported, including in tests and by tools that merely import your code.
> - **Wrong stacking order** (cache over auth, retry inside timing when you wanted the total time).
> - **Decorating a generator or `async def` with a plain sync wrapper**: the wrapper returns *before* the real work happens. See note 2.
> - **Shared mutable state in the closure** (a counter, a cache dict) is shared by every caller and every thread; protect it with a lock if the function is called from several threads.
> - **Recursion goes through the wrapper**: inside a decorated `fib`, the name `fib` now refers to the wrapper, so each recursive call is wrapped too (that is why `@lru_cache` makes recursive Fibonacci linear, and also why a logging decorator prints every level).

## 10. Interview Q&A

<details>
<summary><b>Q1.</b> What is a decorator, concretely? What does <code>@d</code> expand to?</summary>

A callable that takes a callable and returns a callable. `@d def f(): ...` is `def f(): ...; f = d(f)`. For a factory, `@d(x)` is `f = d(x)(f)`. It executes once when the `def` runs, and the returned wrapper replaces the name `f`.
</details>

<details>
<summary><b>Q2.</b> What does <code>functools.wraps</code> do and why use it?</summary>

It's itself a decorator (`update_wrapper` applied via `partial`) that copies `__module__`, `__name__`, `__qualname__`, `__doc__`, `__annotations__` and updates `__dict__` from the wrapped function onto the wrapper, and sets `__wrapped__`. Without it logs, docs, `inspect.signature`, tracebacks and signature-driven frameworks all see `wrapper(*args, **kwargs)`.
</details>

<details>
<summary><b>Q3.</b> What is a closure and what is <code>nonlocal</code> for?</summary>

A function that retains references (cells) to variables from its enclosing scope after that scope has returned. Reading a captured variable needs nothing; **rebinding** it needs `nonlocal`, otherwise assignment creates a new local and you get `UnboundLocalError`.
</details>

<details>
<summary><b>Q4.</b> Two decorators on one function: which runs first?</summary>

They are applied bottom-up (nearest to `def` first) so the top decorator is the outermost wrapper and its "before" code runs first, its "after" code last. `@a @b def f` = `f = a(b(f))`.
</details>

<details>
<summary><b>Q5.</b> How is a Python decorator different from a Java annotation?</summary>

A Java annotation is passive metadata; some framework (Spring proxy, annotation processor) reads it and adds behaviour. A Python decorator *is* the behaviour: code that runs at definition time and returns a replacement. Python's metadata-only analogue is `typing.Annotated` / function attributes / marks.
</details>

<details>
<summary><b>Q6.</b> Why does my decorator break <code>@classmethod</code>?</summary>

Order. `@classmethod` must be the outermost so it wraps your *function*; if your decorator is outside it receives a `classmethod` object, which is not callable (checked on 3.11): the wrapper runs, then fails when it calls it.
</details>

<details>
<summary><b>Q7.</b> A decorator runs a database query in its body (outside the wrapper). What's the bug?</summary>

That code runs at **import time**, once, on every import of the module (tests, tooling, multiprocessing workers under `spawn`). Per-call logic belongs inside the wrapper; one-time setup should be lazy.
</details>

## 11. Predict the output

<details>
<summary><b>P1.</b> What is printed?</summary>

```python
def d(f):
    print("decorating", f.__name__)
    return f

@d
def a(): pass

print("end")
```

`decorating a` then `end`. The decorator ran at definition time; `a()` was never called.
</details>

<details>
<summary><b>P2.</b> What does this print?</summary>

```python
def noisy(func):
    def wrapper(*a, **k):
        print("calling")
        func(*a, **k)          # no return
    return wrapper

@noisy
def double(x): return x * 2

print(double(4))
```

`calling` then `None`. The wrapper discards the result.
</details>

<details>
<summary><b>P3.</b> What is the result?</summary>

```python
hooks = [lambda: n for n in range(3)]
print([h() for h in hooks])
```

`[2, 2, 2]`. Late binding: every lambda reads the same variable `n`, which ends at 2. Fix with `lambda n=n: n`.
</details>

<details>
<summary><b>P4.</b> Order of prints?</summary>

```python
@layer("A")
@layer("B")
def f(): print("body")
f()
```

(with the `layer` from §6) `enter A`, `enter B`, `body`, `exit B`, `exit A`.
</details>

## Further reading

- Python docs: [`functools.wraps`](https://docs.python.org/3/library/functools.html#functools.wraps), [PEP 318 (decorators)](https://peps.python.org/pep-0318/), [Execution model: naming and binding](https://docs.python.org/3/reference/executionmodel.html#naming-and-binding)

---
[↑ Back to section index](README.md)
