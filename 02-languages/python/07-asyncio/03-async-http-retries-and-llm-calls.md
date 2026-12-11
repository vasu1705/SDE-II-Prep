# Async I/O in Practice: HTTP Calls, Retries, Streaming & LLM Batches

> **Level:** SDE-II · **Area:** Python · **Prereqs:** [asyncio mental model](01-asyncio-mental-model.md), [tasks, TaskGroup & cancellation](02-tasks-taskgroup-cancellation-timeouts.md), [production wrappers](../02-decorators-and-wrappers/04-production-wrappers.md) · **Next:** [Choosing threads vs processes vs asyncio](04-choosing-threads-processes-asyncio.md)

## TL;DR

- Every external call from async code needs **four guards**: a **timeout**, a **concurrency cap** (`Semaphore`), **retries only for transient errors** (backoff + jitter, honour `Retry-After`), and **error translation** at the boundary (raise your own domain error `from` the library's).
- **Reuse one client** per process (`httpx.AsyncClient`, `AsyncAnthropic`): it owns a connection pool. A client per request throws away keep-alive and leaks sockets. Close it (`async with` / `aclose()`).
- **Partial failure is normal** in fan-out: decide per item whether failure means *skip*, *retry*, or *fail the batch*, and return results **keyed by input**, not by completion order.
- **Streaming** (HTTP bodies, LLM tokens) is an **async generator**: put a timeout **per chunk**, **close** the stream when you stop early (`aclosing`), and expect that a wrapper that doesn't `async for` guards only the *creation*, not the stream.
- Blocking libraries go through **`asyncio.to_thread`**; CPU work through a **process pool**; sync code that must call async code uses **`run_coroutine_threadsafe`**.
- **LLM calls** are the textbook case: slow, rate-limited (429), occasionally overloaded (5xx), billed per token. The official SDKs already **retry transient errors by default**; check that before adding your own layer.

## The analogy: a call centre

You run a **call centre** (the event loop) that phones many suppliers at once. Each phone call needs a **timer** (don't hold the line forever), a **limit on open lines** (semaphore), a rule for **redialling** (retry only if the line was busy, wait longer each time, don't all redial at the same second), and a **log of which suppliers failed** so one bad supplier doesn't cancel the other 99 orders.

## 1. Where does a failure land in async code?

Same question as the Java async-error-handling note; the answers differ:

| You wrote | The error appears… |
|---|---|
| `await coro()` | **raised at that `await`** (a normal `try/except` works) |
| `task = create_task(...)`, later `await task` | raised at `await task` / `task.result()` |
| `create_task(...)` and never awaited | **nowhere**: logged as *"Task exception was never retrieved"* at GC |
| `await gather(a, b)` | the **first** exception; others keep running (unless `return_exceptions=True`) |
| `async with TaskGroup()` | an **`ExceptionGroup`** at the end of the block (`except*`) |
| `async for x in agen()` | raised at that `async for` step |
| `loop.call_soon(cb)` / callbacks | the loop's **exception handler** (`loop.set_exception_handler`) |
| code in `asyncio.to_thread` | re-raised at `await to_thread(...)` |
| `async with timeout(t)` expiry | `TimeoutError` at the end of the block (the inner work was cancelled) |

## 2. The resilient fan-out: timeout + cap + retry + per-item results

This runs offline against a **fake client** with the same failure modes as a real LLM/HTTP API (latency, a rate-limit error carrying `retry_after`, one permanently bad input), so you can see each guard work.

```python
# Run: resilient_batch.py
import asyncio, random

class RateLimitError(Exception):                      # a 429: transient, server tells us how long to wait
    def __init__(self, retry_after):
        super().__init__("rate limited")
        self.retry_after = retry_after

class OverloadedError(Exception):                     # a 5xx: transient
    pass

class BadRequestError(Exception):                     # a 4xx: our fault, NEVER retry
    pass

class FakeLLM:
    """Stands in for an async API client."""
    def __init__(self):
        self.calls = 0
        self.in_flight = 0
        self.peak = 0
        self._throttled = set()

    async def complete(self, prompt):
        self.calls += 1
        self.in_flight += 1
        self.peak = max(self.peak, self.in_flight)
        try:
            await asyncio.sleep(0.02)                 # network latency
            if prompt == "bad":
                raise BadRequestError("invalid prompt")
            if prompt == "prompt-7" and prompt not in self._throttled:
                self._throttled.add(prompt)           # the FIRST attempt for prompt-7 gets a 429
                raise RateLimitError(retry_after=0.01)
            return f"answer to {prompt}"
        finally:
            self.in_flight -= 1

async def with_retry(make_call, *, attempts=3, base=0.01, retry_on=(RateLimitError, OverloadedError, TimeoutError)):
    for attempt in range(attempts):
        try:
            return await make_call()
        except retry_on as exc:                       # ONLY transient errors; BadRequestError passes straight through
            if attempt == attempts - 1:
                raise
            delay = getattr(exc, "retry_after", None)                 # the server's hint wins
            if delay is None:
                delay = random.uniform(0, base * 2 ** attempt)        # else exponential backoff with full jitter
            await asyncio.sleep(delay)                # async sleep: never time.sleep here

async def ask_all(client, prompts, *, concurrency=3, per_call_timeout=1.0):
    sem = asyncio.Semaphore(concurrency)              # a cap on calls in flight

    async def one(prompt):
        async def attempt():
            async with asyncio.timeout(per_call_timeout):             # each ATTEMPT gets its own budget
                return await client.complete(prompt)
        async with sem:
            try:
                return ("ok", await with_retry(attempt))
            except Exception as exc:                  # per-item isolation; CancelledError is not an Exception, so it passes
                return ("error", f"{type(exc).__name__}: {exc}")

    return await asyncio.gather(*(one(p) for p in prompts))           # results come back in INPUT order

async def main():
    client = FakeLLM()
    prompts = [f"prompt-{i}" for i in range(9)] + ["bad"]
    results = await ask_all(client, prompts)
    for prompt, (status, value) in zip(prompts, results):
        if prompt in ("prompt-0", "prompt-7", "bad"):
            print(f"{prompt:9} -> {status}: {value}")
    print("ok / error:", sum(s == "ok" for s, _ in results), "/", sum(s == "error" for s, _ in results))
    print("API calls made:", client.calls, "(10 prompts + 1 retry; the bad one was NOT retried)")
    print("peak concurrency <= 3:", client.peak <= 3)

asyncio.run(main())
```

```text
prompt-0  -> ok: answer to prompt-0
prompt-7  -> ok: answer to prompt-7
bad       -> error: BadRequestError: invalid prompt
ok / error: 9 / 1
API calls made: 11 (10 prompts + 1 retry; the bad one was NOT retried)
peak concurrency <= 3: True
```

Design choices to be able to defend:

| Choice | Why |
|---|---|
| `retry_on` lists exact transient errors | retrying a 400 repeats the bug; retrying everything hides programming errors |
| `Retry-After` beats computed backoff | the server knows when it will recover |
| jitter | without it every client retries at the same instant (retry storm) |
| timeout **inside** the retry | each attempt is bounded; a timeout becomes a retryable `TimeoutError` |
| semaphore held during backoff | simple, but a backing-off call keeps its slot; to free it, put the semaphore *inside* each attempt |
| `except Exception`, not `BaseException` | lets `CancelledError` propagate so the batch can be cancelled |
| results keyed by input | callers can tell *which* item failed and retry just those |
| `gather` here, `TaskGroup` if one failure should abort everything | all-or-nothing vs best-effort |

For production, replace the hand-written retry with `tenacity` (supports async) or the SDK's built-in retries; keep the *structure*: timeout → retry → semaphore → per-item results.

## 3. Streaming: async generators with per-chunk timeouts

HTTP bodies, server-sent events and **LLM token streams** are async generators. Three rules: **time out per chunk**, **close deterministically**, and **handle a mid-stream stall** differently from a slow total time.

```python
# Run: streaming_consumer.py
import asyncio
from contextlib import aclosing

async def token_stream(prompt, *, stall_after=None):
    """Fake LLM stream: yields words; optionally the server stalls mid-stream."""
    try:
        for i, token in enumerate(f"the answer to {prompt} is forty two".split()):
            if stall_after is not None and i == stall_after:
                await asyncio.sleep(10)               # the connection goes quiet
            await asyncio.sleep(0.01)
            yield token
    finally:
        print("  [stream closed]")                    # a real stream would release its connection here

async def consume(stream, *, idle_timeout):
    out = []
    it = stream.__aiter__()
    while True:
        try:
            async with asyncio.timeout(idle_timeout): # a deadline for EACH chunk, not the whole response
                token = await anext(it)
        except StopAsyncIteration:
            return out, "complete"
        except TimeoutError:
            return out, "stalled"
        out.append(token)

async def main():
    async with aclosing(token_stream("Q")) as stream:               # aclosing guarantees aclose() on exit
        print(await consume(stream, idle_timeout=0.5))

    async with aclosing(token_stream("Q", stall_after=2)) as stream:
        print(await consume(stream, idle_timeout=0.1))              # stalls after 2 tokens

    async with aclosing(token_stream("Q")) as stream:               # consumer stops early
        async for token in stream:
            if token == "answer":
                break
    print("stopped early; the stream was closed, not leaked")

asyncio.run(main())
```

```text
  [stream closed]
(['the', 'answer', 'to', 'Q', 'is', 'forty', 'two'], 'complete')
  [stream closed]
(['the', 'answer'], 'stalled')
  [stream closed]
stopped early; the stream was closed, not leaked
```

- Without `aclosing` (or `async with` on the real stream), an abandoned generator's `finally`/connection release runs only when it's garbage-collected, possibly much later.
- A **decorator or middleware that logs/retries a streaming function must itself be an async generator** (`async for ... yield`), or it only protects creating the stream (the [generator trap from the decorators section](../02-decorators-and-wrappers/02-parametrised-class-based-and-async-decorators.md#4-async-functions-and-generators-the-plain-wrapper-trap)).
- **Never retry mid-stream blindly**: tokens already shown to the user can't be un-sent; either buffer, or resume with the partial text as context, or fail the stream cleanly.
- A **slow consumer** back-pressures naturally: the generator doesn't advance until you `await` the next item.

## 4. Real clients

### `httpx.AsyncClient`

```python
# Illustrative (third-party `httpx`): the shape of a production HTTP gateway
import asyncio, httpx

class UpstreamUnavailable(Exception):             # YOUR domain error: callers shouldn't see httpx types
    pass

limits = httpx.Limits(max_connections=50, max_keepalive_connections=20)
timeout = httpx.Timeout(10.0, connect=3.0)        # 10 s for read/write/pool waits, 3 s to establish a connection

async def get_user(client: httpx.AsyncClient, user_id: int) -> dict:
    try:
        response = await client.get(f"/users/{user_id}")
        response.raise_for_status()               # 4xx/5xx -> httpx.HTTPStatusError
        return response.json()
    except httpx.HTTPStatusError as exc:
        if exc.response.status_code == 404:
            raise LookupError(f"user {user_id} not found") from exc     # a normal business outcome
        raise UpstreamUnavailable(f"users API returned {exc.response.status_code}") from exc
    except (httpx.TimeoutException, httpx.RequestError) as exc:         # timeouts, DNS, connection resets
        raise UpstreamUnavailable("users API unreachable") from exc

async def main():
    async with httpx.AsyncClient(base_url="https://api.example.com", timeout=timeout, limits=limits) as client:
        sem = asyncio.Semaphore(20)
        async def bounded(uid):
            async with sem:
                return await get_user(client, uid)
        users = await asyncio.gather(*(bounded(i) for i in range(100)), return_exceptions=True)

# streaming a large body without loading it into memory:
#   async with client.stream("GET", url) as r:
#       async for line in r.aiter_lines(): ...
```

- **One client, shared**; `async with` (or `aclose()`) at shutdown.
- `httpx.Timeout` has **four** separate limits (connect, read, write, **pool**: waiting for a free connection when `max_connections` is reached). A single number sets all four; "read" is *per read*, so a slow trickle never trips it: add your own overall `asyncio.timeout` for a total deadline.
- **Translate** library exceptions at the edge, chaining with `from exc`, so business code depends on your error types ([exceptions in Java](../../java/01-java-basics/05-exceptions.md) are the same advice: `IOException` → domain exception).
- The Anthropic Python SDK 1.x is built on **`httpx2`** (an API-compatible fork), so if you hand it an `httpx` object (timeouts, transports, limits) import `httpx2 as httpx` instead.

### The Anthropic async SDK (LLM calls)

```python
# Illustrative (needs `anthropic` and credentials). Reuse ONE client; the SDK pools connections.
import asyncio
import anthropic

client = anthropic.AsyncAnthropic()               # credentials from the environment; retries 2x by default
sem = asyncio.Semaphore(8)                        # YOUR cap on in-flight requests

async def summarize(text: str) -> str:
    async with sem:
        response = await client.with_options(timeout=60.0).messages.create(
            model="claude-opus-5-5",
            max_tokens=1024,
            messages=[{"role": "user", "content": f"Summarize in one sentence:\n\n{text}"}],
        )
    if response.stop_reason == "refusal":         # safety classifiers can decline with HTTP 200: check before reading content
        raise ValueError("model declined this request")
    return next(block.text for block in response.content if block.type == "text")   # skip any thinking blocks

async def stream_answer(prompt: str):             # an ASYNC GENERATOR: yields tokens as they arrive
    async with client.messages.stream(
        model="claude-opus-5-5",
        max_tokens=4096,
        messages=[{"role": "user", "content": prompt}],
    ) as stream:
        async for text in stream.text_stream:
            yield text

async def main(documents: list[str]) -> list[str | Exception]:
    async with asyncio.TaskGroup() as tg:         # or gather(return_exceptions=True) for best-effort
        tasks = [tg.create_task(summarize(d)) for d in documents]
    return [t.result() for t in tasks]
```

What to know (this block is **not executed** here, since it needs an API key; the behaviour below follows the SDK's documentation):

- **The SDK already retries** transient failures (connection errors, rate limits, server errors) with backoff (`max_retries`, default **2**; set per client or per call with `with_options(max_retries=...)`) and raises typed errors: `anthropic.RateLimitError`, `anthropic.APITimeoutError`, `anthropic.APIConnectionError`, `anthropic.APIStatusError`. **Don't wrap it in a second retry loop** (retries multiply: 3 × 3 = 9 attempts) unless you deliberately set `max_retries=0` and own the policy.
- The default timeout is **10 minutes**; pass a tighter `timeout` for interactive paths, and use **streaming** for long outputs (it avoids request timeouts) and for time-to-first-token UX.
- `asyncio.timeout(...)` around the call gives an **overall deadline** on top of the SDK's per-request timeout.
- For high-concurrency workloads the SDK offers an `aiohttp` backend (`anthropic[aiohttp]`, `DefaultAioHttpClient`).
- Your **semaphore** is what stops you hitting account rate limits yourself; for large non-urgent jobs, the provider's **batch API** is cheaper and removes the concurrency code altogether.
- **Never trust model output as code or arguments**: validate tool-call inputs and parsed JSON before acting.

## 5. Bridges between sync, threads and async

```python
# Run: bridges.py
import asyncio, contextvars, functools, threading, time

user = contextvars.ContextVar("user", default="anonymous")

def blocking_lookup(key, *, delay=0.05):
    time.sleep(delay)                                 # a blocking sync library call
    return f"{key}: ran on the loop thread? {threading.current_thread() is threading.main_thread()}, user={user.get()}"

async def main():
    user.set("ana")
    # 1) to_thread: runs in the default thread pool, COPIES contextvars into the worker, forwards kwargs
    print(await asyncio.to_thread(blocking_lookup, "to_thread", delay=0.01))

    # 2) run_in_executor: positional args only, so use functools.partial for keywords (context NOT copied)
    loop = asyncio.get_running_loop()
    print(await loop.run_in_executor(None, functools.partial(blocking_lookup, "executor", delay=0.01)))

    # 3) many blocking calls concurrently: the default pool is a ThreadPoolExecutor (min(32, cpu+4) threads)
    start = time.perf_counter()
    await asyncio.gather(*(asyncio.to_thread(time.sleep, 0.1) for _ in range(4)))
    print("4 blocking calls overlapped (< 0.3 s):", time.perf_counter() - start < 0.3)

asyncio.run(main())

# 4) the other direction: plain sync/thread code calling into a loop running in ANOTHER thread
loop = asyncio.new_event_loop()
threading.Thread(target=loop.run_forever, daemon=True).start()

async def async_double(x):
    await asyncio.sleep(0.01)
    return x * 2

future = asyncio.run_coroutine_threadsafe(async_double(21), loop)    # thread-safe hand-off; returns a concurrent Future
print("run_coroutine_threadsafe ->", future.result(timeout=1))
loop.call_soon_threadsafe(loop.stop)                                 # the ONLY safe way to touch a loop from another thread
```

```text
to_thread: ran on the loop thread? False, user=ana
executor: ran on the loop thread? False, user=anonymous
4 blocking calls overlapped (< 0.3 s): True
run_coroutine_threadsafe -> 42
```

Notes: in the first two lines `user=ana` appears only for `to_thread` (it copies the context); `run_in_executor` runs with the worker thread's own empty context, so it prints `anonymous`. The **default executor is shared** and limited, so a flood of `to_thread` calls queues behind it: give heavy blocking work its **own** `ThreadPoolExecutor` (`loop.set_default_executor(...)` or pass it explicitly). For CPU-bound work pass a **`ProcessPoolExecutor`** to `run_in_executor` (guard `__main__`, picklable args). `asyncio` objects (`Queue`, `Event`, `Lock`, `Future`) are **not thread safe**: touch them only from the loop's thread.

## 6. Graceful shutdown

1. **Stop accepting new work** (close the listener / flag).
2. **Cancel** background tasks and **await them** (`task.cancel()`, then `await asyncio.gather(*tasks, return_exceptions=True)`) so their `finally` blocks run.
3. **Close clients and pools** (`await client.aclose()`, `executor.shutdown()`).
4. Bound the whole thing with a deadline (`asyncio.timeout`).

On Unix, `loop.add_signal_handler(signal.SIGTERM, stop_event.set)` is the hook; it is **not implemented on Windows' default loop**, where you catch `KeyboardInterrupt` around `asyncio.run` (which cancels the main task and cleans up). Servers (Uvicorn, Gunicorn) do this for you: use the framework's **lifespan** hooks (an `asynccontextmanager`) to create the shared client at startup and close it at shutdown.

## 7. Pitfalls

> [!WARNING]
> - **A new client per request** (`async with httpx.AsyncClient()` inside the handler): no connection reuse, slow and leak-prone. One client at app scope.
> - **No timeout**: the default may be "forever" or minutes; a hung upstream freezes the request and eats your concurrency slots.
> - **Retrying non-idempotent calls** (or tool calls with side effects) without an idempotency key.
> - **Double retry layers** (SDK + your decorator + the gateway).
> - **Unbounded `gather`** over thousands of items: memory, sockets, rate limits.
> - **Blocking SDK/driver in a coroutine** (the sync Anthropic/OpenAI client, `requests`, `psycopg2`): freezes the loop. Use the async client or `to_thread`.
> - **Leaking streams**: not closing/`aclosing` an abandoned async generator or response.
> - **Reading whole large bodies** (`response.content`) instead of streaming.
> - **Swallowing `CancelledError`** in retry code (`except BaseException`) so cancellation and shutdown hang.
> - **Calling `asyncio.run` inside a running loop** (a framework handler, Jupyter).
> - **Leaking library exception types** (`httpx.HTTPStatusError`) through your service layer.
> - **Logging full prompts/responses/headers** (PII, secrets, API keys).

## 8. Interview Q&A

<details>
<summary><b>Q1.</b> Design: call an external API 5,000 times from async Python. What do you build?</summary>

A shared client with connect/read timeouts and a connection-pool limit; a `Semaphore` (or N queue workers) capping in-flight calls; an overall `asyncio.timeout` per attempt; retries with exponential backoff + jitter for transient errors only (honouring `Retry-After`), idempotency if there are side effects; per-item error capture so one failure doesn't sink the batch; results keyed by input; metrics/logging without sensitive data; graceful cancellation.
</details>

<details>
<summary><b>Q2.</b> Why must the HTTP/LLM client be shared, and how do you manage its lifetime?</summary>

It owns the connection pool (keep-alive, TLS sessions); creating one per call wastes handshakes and leaks sockets. Create it once at startup (an `async with` in `main`, or a framework lifespan) and close it at shutdown.
</details>

<details>
<summary><b>Q3.</b> How do you consume a token stream safely?</summary>

Treat it as an async generator: iterate with `async for`, put a timeout per chunk, close it deterministically (`async with` on the stream or `contextlib.aclosing`) especially when stopping early or on error, and decide what to do with partial output on failure (never blindly retry mid-stream).
</details>

<details>
<summary><b>Q4.</b> How do you call a blocking library from async code?</summary>

`await asyncio.to_thread(fn, *args, **kwargs)` (copies context) or `loop.run_in_executor(executor, partial(fn, ...))`. Give it a dedicated, sized executor if it's heavy. For CPU-bound work use a process pool. Cancelling the awaiting task doesn't stop the thread.
</details>

<details>
<summary><b>Q5.</b> How does sync code in a worker thread run a coroutine on the main event loop?</summary>

`asyncio.run_coroutine_threadsafe(coro, loop)` returns a `concurrent.futures.Future` you can `.result()` on from the thread; `loop.call_soon_threadsafe` schedules plain callbacks. Never call loop methods or touch asyncio objects directly from another thread.
</details>

<details>
<summary><b>Q6.</b> The SDK retries 2 times by default and my decorator retries 3 times. What's wrong?</summary>

Retry amplification: up to 9 attempts (and more load) against a struggling service. Choose one layer to own retry policy: set the SDK's `max_retries=0` and use yours, or rely on the SDK and drop the decorator.
</details>

## 9. Predict the output

<details>
<summary><b>P1.</b> Which prints first, and after how long?</summary>

```python
async def main():
    t1 = asyncio.create_task(asyncio.sleep(0.2, "a"))
    t2 = asyncio.create_task(asyncio.sleep(0.1, "b"))
    for fut in asyncio.as_completed([t1, t2]):
        print(await fut)
```

`b` at about 0.1 s, then `a` at about 0.2 s: `as_completed` yields in completion order, not input order (unlike `gather`).
</details>

<details>
<summary><b>P2.</b> How many HTTP requests hit the server in the worst case?</summary>

```python
client = AsyncAnthropic(max_retries=2)

@retry(attempts=3)            # your own decorator, retries on RateLimitError
async def ask(): return await client.messages.create(...)
```

Up to **9**: your 3 attempts × the SDK's 3 tries (1 + 2 retries) each. Set `max_retries=0` on the client or drop the decorator.
</details>

<details>
<summary><b>P3.</b> What does this print?</summary>

```python
async def main():
    results = await asyncio.gather(*(asyncio.to_thread(time.sleep, 1) for _ in range(40)))
```

How long? With the default executor of `min(32, cpu_count + 4)` threads (e.g. 12 on an 8-core machine), 40 one-second calls take **ceil(40 / threads) seconds** (about 4 s on 12 threads), not 1 s. The default pool is the cap; use your own bigger executor if needed, or an async client.
</details>

## Further reading

- Python docs: [`asyncio` subprocesses, streams & executors](https://docs.python.org/3/library/asyncio-eventloop.html#executing-code-in-thread-or-process-pools), [`contextlib.aclosing`](https://docs.python.org/3/library/contextlib.html#contextlib.aclosing); [HTTPX async docs](https://www.python-httpx.org/async/); [Anthropic Python SDK](https://github.com/anthropics/anthropic-sdk-python)

---
[↑ Back to section index](README.md)
