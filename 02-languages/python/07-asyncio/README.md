# Python: `asyncio` and Modern Async APIs

[← Back to Python](../README.md)

Read in order. Focus: the **event-loop mental model**, **never blocking the loop**, **structured concurrency (`TaskGroup`)**, **cancellation and timeouts**, **bounded concurrency**, **resilient external/LLM calls and streaming**, and **choosing threads vs processes vs asyncio**. Needs Python **3.11+** (`TaskGroup`, `asyncio.timeout`, `except*`). Previous section: [threads, processes & `concurrent.futures`](../06-threads-and-processes/README.md).

Code blocks start with `# Run: name.py` (standard library only; the real-client snippets for `httpx` and the Anthropic SDK are illustrative and say so). Output under a block is captured from a real run by [`tools/run-python-blocks.py --fill`](../../../tools/run-python-blocks.py); timing is reported as booleans (e.g. "under 0.2 s") so it stays stable.

| # | Note | You will learn |
|---|------|----------------|
| 1 | [`asyncio` mental model](01-asyncio-mental-model.md) | one-waiter-many-tables analogy, coroutine vs Task vs Future, how the loop turns, sequential vs concurrent, forgotten `await`, **the blocking trap (with a heartbeat experiment)**, races across `await`, `async for`/`async with` |
| 2 | [Tasks, `TaskGroup`, cancellation & timeouts](02-tasks-taskgroup-cancellation-timeouts.md) | **`gather` vs `TaskGroup`** failure semantics, `ExceptionGroup`/`except*`, `CancelledError` rules, `asyncio.timeout`, `Semaphore` limits, `Queue` workers, task-reference hygiene, `contextvars` |
| 3 | [Async I/O in practice: HTTP, retries, streaming, LLM calls](03-async-http-retries-and-llm-calls.md) | where failures land, **timeout + cap + retry + per-item results**, per-chunk stream timeouts and `aclosing`, `httpx` and Anthropic async client patterns, sync/thread/async bridges, graceful shutdown |
| 4 | [Choosing threads vs processes vs asyncio](04-choosing-threads-processes-asyncio.md) | one comparison table, decision flowchart, 11 scenarios, a hybrid pipeline, how real servers combine all three, Java ↔ Python mapping, code-review red flags |

## One-page decision guide

```mermaid
flowchart TD
    S["I need concurrency"] --> Q1{"Waiting (I/O) or computing (CPU)?"}
    Q1 -- "computing" --> PR["process pool / vectorise / native code"]
    Q1 -- "waiting" --> Q2{"Async library available?"}
    Q2 -- yes --> A["asyncio: TaskGroup + Semaphore + asyncio.timeout"]
    Q2 -- no --> T["bounded thread pool, or asyncio + to_thread"]
    A --> G["every call: timeout, cap, retry only transient, translate errors"]
    T --> G
```

## Revision checklist

- [ ] Explain how one thread serves thousands of connections (loop, ready queue, selector, `await` as a yield point)
- [ ] Show why `await f(); await g()` is sequential and fix it with `gather`/`TaskGroup`
- [ ] Explain and demonstrate blocking the loop; list three async-friendly replacements
- [ ] Contrast `gather` (siblings keep running) with `TaskGroup` (siblings cancelled, `ExceptionGroup`); use `except*`
- [ ] Write cancellation-safe code: cleanup in `finally`, re-raise `CancelledError`
- [ ] Apply a deadline with `asyncio.timeout`, and say what it can't interrupt
- [ ] Bound concurrency with a `Semaphore` and with a worker `Queue`; explain back-pressure
- [ ] Keep a reference to fire-and-forget tasks, and explain why
- [ ] Build a resilient batch caller: timeout, cap, backoff + jitter, `Retry-After`, per-item errors, input-ordered results
- [ ] Consume a token stream with per-chunk timeouts and deterministic close
- [ ] Bridge: `to_thread`, `run_in_executor` (+ process pool), `run_coroutine_threadsafe`
- [ ] Choose threads vs processes vs asyncio for 5 scenarios and justify each

## Related

- Java equivalents: [CompletableFuture](../../java/03-concurrency/02-completablefuture.md), [async error handling & HTTP](../../java/03-concurrency/03-async-error-handling-http.md), [virtual threads](../../java/03-concurrency/05-virtual-threads.md)
- Python: [production wrappers (retry/timeout/rate limit decorators)](../02-decorators-and-wrappers/04-production-wrappers.md), [typing a tool decorator for LLM tools](../02-decorators-and-wrappers/05-typing-decorators-and-framework-patterns.md#5-ai-tie-in-a-tool-decorator-that-builds-the-llm-tool-schema)
