# Python: Closures, Decorators & Wrappers

[← Back to Python](../README.md)

Read in order. Focus: **write a decorator from memory**, know the **traps** (async, methods, order, state), and see how **frameworks and AI tooling** use them (FastAPI, pytest, LLM tool schemas).
Runnable blocks start with `# Run: name.py`, were run on **Python 3.11**, and their printed output is captured from a real run (run them yourself with [`tools/run-python-blocks.py`](../../../tools/run-python-blocks.py)). Typing claims were checked with mypy 2.4.1 `--strict`.

| # | Note | You will learn |
|---|------|----------------|
| 1 | [Closures & decorators from scratch](01-closures-and-decorator-basics.md) | functions as objects, closures & `nonlocal`, `@d` = `f = d(f)` at import time, **`functools.wraps`**, registration decorators, **stacking order**, decorating methods, decorator vs Java annotation |
| 2 | [Parametrised, class-based & async decorators](02-parametrised-class-based-and-async-decorators.md) | the 3-layer factory, `@log` **and** `@log()`, class-based decorators and the **`__get__` fix for methods**, class decorators, **`async def` and generator traps**, shared state |
| 3 | [The `functools` toolbox](03-functools-toolbox.md) | `partial`, **`lru_cache` traps** (methods leak, async, mutable results), `cached_property`, `singledispatch`, context managers as decorators |
| 4 | [Production wrappers](04-production-wrappers.md) | **retry + backoff + jitter + `Retry-After`**, async timeout, TTL cache, token-bucket rate limiter, auth guard, **idempotency**, **stacking order as correctness**, applying it to LLM calls |
| 5 | [Typing decorators & framework patterns](05-typing-decorators-and-framework-patterns.md) | **`ParamSpec`/`Concatenate`**, `Annotated` (Python's "annotations"), a mini-FastAPI, **a `@tool` decorator that builds an LLM tool schema**, decorator vs context manager vs middleware |

## One-page decision guide

```mermaid
flowchart TD
    S["I want behaviour around a function"] --> Q1{"Around a whole function or a block?"}
    Q1 -- "a block of code" --> CM["context manager (with)"]
    Q1 -- "a whole function" --> Q2{"Needs settings?"}
    Q2 -- no --> D1["@decorator: 2 layers + functools.wraps"]
    Q2 -- yes --> D2["@factory(...): 3 layers, support @f and @f()"]
    D1 --> Q3{"Function is async or a generator?"}
    D2 --> Q3
    Q3 -- "async def" --> A["async wrapper + await (never time.sleep)"]
    Q3 -- "generator" --> G["generator wrapper + yield from"]
    Q3 -- "plain" --> P["plain wrapper"]
    A --> T["type it with ParamSpec / Coroutine[Any, Any, R]"]
    G --> T
    P --> T
    T --> O{"Stacking several?"}
    O -- yes --> ORD["trace → auth → rate limit → cache → retry → timeout → function"]
```

## Revision checklist

- [ ] Explain `@d` as `f = d(f)`, and say what runs at import time vs per call
- [ ] Write a decorator **with arguments** that preserves metadata, and supports both `@d` and `@d(x=1)`
- [ ] Explain why a class-based decorator breaks on methods and fix it with `__get__`
- [ ] Explain what goes wrong with a plain wrapper around `async def` / a generator, and write the right one
- [ ] Name the three `lru_cache` traps (method `self`, `async`, mutable value) and the fix for each
- [ ] Write a retry decorator: narrow exceptions, exponential backoff, jitter, `Retry-After`, re-raise the original, async variant
- [ ] Justify the stacking order auth → rate limit → cache → retry → timeout
- [ ] Type a decorator with `ParamSpec`, and one that injects an argument with `Concatenate`
- [ ] Distinguish decorator / type annotation / `Annotated` and say which is enforced at runtime
- [ ] Describe how FastAPI/pytest/LLM-tool decorators **register** and later **introspect** the signature, and why `@wraps` matters

## Related

- Java equivalents: [Spring proxies, `@Transactional`, `@Async`](../../java/06-spring-boot/02-proxies-transactions-async.md), [Executors](../../java/03-concurrency/01-executors-thread-pools.md)
- Coming in this Python track: generators & context managers (section 3), asyncio (section 7), `Protocol`/ABC/dataclasses (section 4), Python for AI (section 8)
