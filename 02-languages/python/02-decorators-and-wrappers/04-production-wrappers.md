# Production Wrappers: Retry, Timeout, Cache, Rate Limit, Auth, Idempotency

> **Level:** SDE-II · **Area:** Python · **Prereqs:** [Decorator basics](01-closures-and-decorator-basics.md), [factories, class-based & async](02-parametrised-class-based-and-async-decorators.md) · **Next:** [Typing decorators & how frameworks use them](05-typing-decorators-and-framework-patterns.md)

## TL;DR

- These are the wrappers an interviewer means by "write a decorator for…": **retry with backoff, timeout, TTL cache, rate limiter, auth guard, idempotency**. Each is 15–40 lines; know the *design decisions*, not just the shape.
- **Retry:** only on **specific, transient** errors; **exponential backoff + jitter**; a **cap** on attempts and delay; honour the server's **`Retry-After`**; only for **idempotent** operations; never inside every layer.
- **Order is correctness:** auth *outside* cache (or you leak data across users), cache *outside* retry (don't retry hits), timeout *inside* retry (bound each attempt).
- **Inject the clock and the sleep** (`clock=time.monotonic`, a module-level `_sleep`) so the wrapper is **testable without waiting**. Every demo below is deterministic because of this.
- In production, **buy before you build**: `tenacity`/`backoff` (retry), `cachetools` (TTL), `aiolimiter` (async rate limit), `async-lru`, a circuit-breaker library. Writing them from memory is an interview skill; maintaining them is not.
- These are exactly the wrappers around **LLM API calls**: retry on 429/5xx with `Retry-After`, a concurrency cap, a timeout per attempt, a cache for deterministic prompts.

## The analogy: a row of desks between you and the kitchen

Each wrapper is a **desk with one job**: the *doorman* (auth), the *turnstile* (rate limit), the *pantry shelf* (cache: "we already made that"), the *waiter who re-asks the kitchen* (retry), and the *kitchen timer* (timeout). **The order of the desks matters**: if the pantry shelf is *in front of* the doorman, anyone can grab a dish someone else was cleared for.

## 1. Retry with exponential backoff, jitter and `Retry-After`

Design decisions, each of which is an interview question:

| Decision | Choice | Why |
|---|---|---|
| which errors | an explicit `retry_on` tuple (`ConnectionError`, `TimeoutError`, a 429/503 error) | retrying a `ValueError`/400 just repeats the bug; never catch bare `Exception` |
| delay | `min(cap, base * 2**attempt)` | exponential: give a struggling dependency room to recover |
| jitter | **full jitter**: `uniform(0, that_delay)` | without it every client retries at the same instants → synchronised **retry storm** |
| server says wait | prefer `Retry-After` over computed delay | the server knows better |
| give up | last attempt **re-raises the original exception** | callers still get the real error and traceback |
| sleeping | `time.sleep` in sync code, **`await asyncio.sleep` in async code** | `time.sleep` in a coroutine freezes the event loop |

```python
# Run: retry_wrapper.py
import asyncio, functools, inspect, random, time

_sleep = time.sleep                  # looked up at CALL time, so tests (or this demo) can replace them
_async_sleep = asyncio.sleep

def retry(func=None, *, attempts=3, base_delay=0.1, max_delay=2.0,
          retry_on=(ConnectionError, TimeoutError)):
    def decorator(f):
        def delay_for(attempt, exc):
            server_says = getattr(exc, "retry_after", None)          # e.g. parsed from a Retry-After header
            if server_says is not None:
                return server_says
            return random.uniform(0, min(max_delay, base_delay * 2 ** attempt))   # full jitter

        if inspect.iscoroutinefunction(f):
            @functools.wraps(f)
            async def awrapper(*a, **k):
                for attempt in range(attempts):
                    try:
                        return await f(*a, **k)
                    except retry_on as exc:
                        if attempt == attempts - 1:
                            raise                                       # out of attempts: original error
                        await _async_sleep(delay_for(attempt, exc))     # never time.sleep here
            return awrapper

        @functools.wraps(f)
        def wrapper(*a, **k):
            for attempt in range(attempts):
                try:
                    return f(*a, **k)
                except retry_on as exc:
                    if attempt == attempts - 1:
                        raise
                    _sleep(delay_for(attempt, exc))
        return wrapper
    return decorator(func) if func is not None else decorator

def with_timeout(seconds):           # async only: asyncio.timeout needs 3.11+
    def decorator(f):
        @functools.wraps(f)
        async def wrapper(*a, **k):
            async with asyncio.timeout(seconds):
                return await f(*a, **k)
        return wrapper
    return decorator

# ---------------------------------------------------------------- demo (no real waiting)
class RateLimitError(Exception):
    def __init__(self, retry_after=None):
        self.retry_after = retry_after

class BadRequest(Exception):
    pass

delays = []
_sleep = lambda s: delays.append(round(s, 3))                  # record instead of sleeping
async def _fake_async_sleep(s): delays.append(round(s, 3))
_async_sleep = _fake_async_sleep

state = {"calls": 0}
def make_flaky(fail_times, exc):
    state["calls"] = 0
    @retry(attempts=4, base_delay=0.1, retry_on=(ConnectionError, RateLimitError))
    def call():
        state["calls"] += 1
        if state["calls"] <= fail_times:
            raise exc
        return "ok"
    return call

delays.clear(); r = make_flaky(2, ConnectionError())()
print(f"1) transient x2 -> {r!r}, calls={state['calls']}, sleeps={len(delays)}, "
      f"within caps (<=0.1, <=0.2): {delays[0] <= 0.1 and delays[1] <= 0.2}")

delays.clear(); r = make_flaky(1, RateLimitError(retry_after=1.5))()
print(f"2) 429 with Retry-After 1.5 -> {r!r}, slept exactly {delays}")

delays.clear()
try:
    make_flaky(5, BadRequest())()
except BadRequest:
    print(f"3) non-retryable -> raised at once, calls={state['calls']}, sleeps={len(delays)}")

delays.clear()
try:
    make_flaky(99, ConnectionError("down"))()
except ConnectionError as e:
    print(f"4) always down -> gave up with the ORIGINAL error {e!r}, calls={state['calls']}, sleeps={len(delays)}")

async def main():
    attempts = {"n": 0}
    @retry(attempts=3, retry_on=(TimeoutError,))                # retry is OUTSIDE ...
    @with_timeout(0.05)                                         # ... so each attempt gets its own 50 ms budget
    async def slow_then_fast():
        attempts["n"] += 1
        await asyncio.sleep(0.5 if attempts["n"] == 1 else 0)   # first attempt hangs
        return "answer"
    delays.clear()
    print(f"5) async: {await slow_then_fast()!r} after {attempts['n']} attempts, sleeps={len(delays)}")
asyncio.run(main())
```

```text
1) transient x2 -> 'ok', calls=3, sleeps=2, within caps (<=0.1, <=0.2): True
2) 429 with Retry-After 1.5 -> 'ok', slept exactly [1.5]
3) non-retryable -> raised at once, calls=1, sleeps=0
4) always down -> gave up with the ORIGINAL error ConnectionError('down'), calls=4, sleeps=3
5) async: 'answer' after 2 attempts, sleeps=1
```

**When NOT to retry:** non-idempotent operations without an idempotency key (a second `charge()` may double-charge: §5); client errors (4xx except 408/429); and **never stack retries in several layers**: 3 retries × 3 layers = 27 calls on a struggling dependency. Pick one layer (usually the client/gateway) and let the rest fail fast. For HTTP, retry on *status codes*, not just exceptions, so use a `retry_if` predicate in the real libraries.

**Timeouts for blocking calls** belong in the I/O client (`httpx.get(url, timeout=5)`), because a thread cannot be safely killed from a decorator. `with_timeout` above works because `asyncio` cancellation is cooperative at each `await`.

## 2. TTL cache

`lru_cache` has no expiry. A TTL cache needs a **clock** (inject it), a **lock**, and a **bound**.

```python
# Run: ttl_cache.py
import functools, threading, time

def ttl_cache(ttl, *, maxsize=1024, clock=time.monotonic):
    def decorator(func):
        cache, lock = {}, threading.Lock()                       # key -> (expires_at, value)

        @functools.wraps(func)
        def wrapper(*args, **kwargs):
            key = (args, tuple(sorted(kwargs.items())))          # kwargs order must not change the key
            now = clock()
            with lock:
                hit = cache.get(key)
                if hit and hit[0] > now:
                    return hit[1]
            value = func(*args, **kwargs)                        # compute OUTSIDE the lock: slow calls don't serialise
            with lock:
                if len(cache) >= maxsize:
                    cache.pop(next(iter(cache)))                 # evict oldest insertion (dicts keep insertion order)
                cache[key] = (now + ttl, value)
            return value

        wrapper.cache_clear = lambda: cache.clear()
        return wrapper
    return decorator

class FakeClock:
    def __init__(self): self.now = 0.0
    def __call__(self): return self.now

clock = FakeClock()
calls = []

@ttl_cache(ttl=10, clock=clock)
def get_rate(currency):
    calls.append(currency)
    return 1.1

get_rate("EUR"); get_rate("EUR"); get_rate(currency="EUR")       # t=0: one miss; the kwarg call is a different key
clock.now = 9.9;  get_rate("EUR")                                # still fresh
clock.now = 10.1; get_rate("EUR")                                # expired -> recomputed
print("function body ran", len(calls), "times: t=0 (positional), t=0 (keyword form = different key), t=10.1 (after expiry)")
```

```text
function body ran 3 times: t=0 (positional), t=0 (keyword form = different key), t=10.1 (after expiry)
```

Limits to say out loud: not **stampede-safe** (two threads missing at once both compute: see the task-caching trick in [note 3](03-functools-toolbox.md#trap-2-lru_cache-on-async-def-caches-the-coroutine-not-the-result)), **per-process** (each worker/pod has its own cache; use Redis for a shared one), and it caches **exceptions never**, which is usually what you want.

## 3. Rate limiter: token bucket

A **rate limit** (calls per second) is not a **concurrency limit** (calls in flight). The first is a token bucket; the second is a `Semaphore`.

```python
# Run: rate_limiter.py
import functools, threading, time

class RateLimitExceeded(Exception):
    pass

class TokenBucket:
    def __init__(self, rate, capacity, clock=time.monotonic):
        self.rate, self.capacity, self.clock = rate, capacity, clock    # `rate` tokens per second, burst up to `capacity`
        self.tokens, self.updated, self.lock = capacity, clock(), threading.Lock()

    def try_acquire(self):
        with self.lock:
            now = self.clock()
            self.tokens = min(self.capacity, self.tokens + (now - self.updated) * self.rate)   # refill lazily
            self.updated = now
            if self.tokens >= 1:
                self.tokens -= 1
                return True
            return False

def rate_limited(rate, capacity=None, *, clock=time.monotonic):
    bucket = TokenBucket(rate, capacity or rate, clock)                 # ONE bucket per decorated function
    def decorator(func):
        @functools.wraps(func)
        def wrapper(*a, **k):
            if not bucket.try_acquire():
                raise RateLimitExceeded(f"{func.__name__}: slow down")  # or sleep/queue instead: a policy choice
            return func(*a, **k)
        return wrapper
    return decorator

class FakeClock:
    def __init__(self): self.now = 0.0
    def __call__(self): return self.now

clock = FakeClock()

@rate_limited(rate=2, capacity=2, clock=clock)          # 2 calls/second, burst of 2
def send(msg):
    return f"sent {msg}"

def attempt(i):
    try:
        return send(i)
    except RateLimitExceeded as e:
        return f"REJECTED ({e})"

print([attempt(i) for i in range(3)])                   # burst of 2 allowed, 3rd rejected
clock.now = 0.5                                         # half a second later: one token has refilled
print(attempt(3), "|", attempt(4))
```

```text
['sent 0', 'sent 1', 'REJECTED (send: slow down)']
sent 3 | REJECTED (send: slow down)
```

Choices: **reject** (HTTP 429, fail fast) vs **wait** (smooths load, holds a thread/task) vs **queue**. Per-user limits need a bucket **per key**. In multi-instance deployments an in-process bucket only limits *one* process; use a shared store (Redis) or the gateway. For async code that must *wait*, use `aiolimiter.AsyncLimiter`; for "at most N at once" use `asyncio.Semaphore(N)` / `threading.BoundedSemaphore`.

## 4. Auth guard, and why stacking order is correctness

```python
# Run: order_matters.py
import contextvars, functools
from functools import lru_cache

CURRENT_USER = contextvars.ContextVar("current_user", default=None)   # per-request state that follows async tasks

def requires_role(role):
    def decorator(func):
        @functools.wraps(func)
        def wrapper(*a, **k):
            user = CURRENT_USER.get()
            if user is None or role not in user["roles"]:
                raise PermissionError(f"{role!r} role required")
            return func(*a, **k)
        return wrapper
    return decorator

def as_user(user, fn):
    token = CURRENT_USER.set(user)
    try:
        return fn()
    except PermissionError as e:
        return f"DENIED: {e}"
    finally:
        CURRENT_USER.reset(token)

admin  = {"name": "ana",  "roles": {"admin"}}
viewer = {"name": "vik",  "roles": {"viewer"}}

@lru_cache                                  # WRONG ORDER: cache is OUTSIDE the guard
@requires_role("admin")
def report_bad():
    return "Q4 revenue: 12.4M"

@requires_role("admin")                     # RIGHT ORDER: guard is OUTSIDE the cache
@lru_cache
def report_good():
    return "Q4 revenue: 12.4M"

print("cache over auth :", as_user(admin, report_bad), "|", as_user(viewer, report_bad))
print("auth over cache :", as_user(admin, report_good), "|", as_user(viewer, report_good))
```

```text
cache over auth : Q4 revenue: 12.4M | Q4 revenue: 12.4M
auth over cache : Q4 revenue: 12.4M | DENIED: 'admin' role required
```

With the cache outside, the admin's call fills the cache; the viewer's call is a **cache hit that never reaches the guard**. (Same class of bug: caching a per-user response under a key that doesn't include the user, such as the tenant ID.) That's why the user is in a **`contextvar`**, not a global: each request/task sees its own identity.

## 5. Idempotency: make "retry" safe

A retry is only safe if repeating the call has the same effect as doing it once. For payments and orders the client sends an **idempotency key**; the server executes the operation **once per key** and replays the stored result.

```python
# Run: idempotency.py
import functools, threading, time
from concurrent.futures import ThreadPoolExecutor

def idempotent(func):
    results, key_locks, guard = {}, {}, threading.Lock()

    @functools.wraps(func)
    def wrapper(*args, idempotency_key, **kwargs):          # keyword-only: callers can't forget it
        with guard:
            lock = key_locks.setdefault(idempotency_key, threading.Lock())
        with lock:                                          # one executor per key; concurrent duplicates wait here
            if idempotency_key in results:
                return results[idempotency_key]             # replay the stored outcome
            outcome = func(*args, **kwargs)                 # if this raises, nothing is stored -> a retry may run again
            results[idempotency_key] = outcome
            return outcome
    return wrapper

charges = []

@idempotent
def charge(account, cents):
    time.sleep(0.05)                                        # slow enough that duplicates overlap in time
    charges.append((account, cents))
    return f"receipt-{len(charges)}"

with ThreadPoolExecutor(max_workers=8) as pool:             # 8 duplicate requests (e.g. client retries) at once
    futures = [pool.submit(charge, "acc-1", 500, idempotency_key="order-42") for _ in range(8)]
    receipts = {f.result() for f in futures}
print("distinct receipts:", receipts, "| actual charges executed:", len(charges))

charge("acc-1", 500, idempotency_key="order-43")            # a different key is a different operation
print("after a new key:", len(charges), "charges")
```

```text
distinct receipts: {'receipt-1'} | actual charges executed: 1
after a new key: 2 charges
```

This in-process dict is only a sketch: a real implementation stores the key and result in a **database or Redis with a unique constraint / `SET NX`** so it works across processes and survives restarts, records *in-progress* vs *completed*, and expires keys after a window.

## 6. Putting them together: which order?

Outermost to innermost; this is a defensible default, and the reasoning is what you'd be asked for:

| Position | Wrapper | Reason |
|---|---|---|
| 1 (outermost) | tracing / metrics / logging | see **everything**, including rejections and cache hits |
| 2 | **auth** | reject before any other work or any cached data is touched |
| 3 | **rate limit** | cheap rejection before real work (and don't charge limit for unauthorised calls) |
| 4 | **cache** | a hit skips retry/timeout/the call entirely |
| 5 | **retry** | wraps the flaky call; each attempt gets its own timeout |
| 6 | **timeout** | bounds **one attempt**, not the whole retry loop |
| 7 (innermost) | the function | |

```python
@traced
@requires_role("analyst")
@rate_limited(rate=5)
@ttl_cache(ttl=60)
@retry(attempts=3, retry_on=(TimeoutError,))
@with_timeout(2)
async def fetch_report(...): ...
```

(Idempotency sits *at the operation*, wherever the server executes it, not usually in this client-side stack.)

### Applying it to LLM API calls

LLM APIs are the textbook case: **429/5xx and timeouts are normal**, calls are slow and costly, and bursts hit provider limits. The usual recipe: `retry` (on rate-limit/overloaded/timeout errors, honouring `Retry-After`) **inside** a per-attempt timeout, an **`asyncio.Semaphore`** capping in-flight calls, a **cache** only for deterministic requests (same model, same prompt, `temperature=0`), and an **idempotency key** or dedupe when the call triggers a side effect (a tool call that sends an email). Official SDKs already retry transient errors by default; check what they do **before** adding your own layer so you don't multiply retries.

## 7. Build vs buy

| Need | Library | Note |
|---|---|---|
| retry/backoff (sync+async, predicates, stop/wait strategies) | **`tenacity`**, `backoff` | decorator and context-manager forms; use instead of hand-rolling |
| TTL/LRU/LFU caches | **`cachetools`** | `TTLCache` + `@cached`; not async-aware |
| async result caching | `async-lru` | handles the coroutine trap |
| async rate limiting | `aiolimiter` | leaky-bucket `AsyncLimiter` |
| circuit breaker | `pybreaker` / `aiobreaker` | stop calling a dependency that keeps failing |
| validate args/returns at runtime | `pydantic.validate_call` | uses the type hints (note 5) |

## 8. Pitfalls

> [!WARNING]
> - **Retrying non-idempotent calls** (double charge, double email) without an idempotency key.
> - **No jitter**: all clients back off to the same schedule and hammer the recovering server together.
> - **Unbounded retry** (`while True`) or an unbounded delay; always cap attempts *and* delay.
> - **Catching `Exception` in the retry wrapper** retries programming errors (`TypeError`, `KeyError`) that can never succeed; name the transient errors.
> - **`time.sleep` in an `async` wrapper** freezes the loop.
> - **Retries at several layers** multiply load (`3 × 3 × 3`).
> - **Cache above auth**, or a cache key missing the tenant/user.
> - **Logging all arguments** from a generic logging wrapper leaks secrets and PII (tokens, prompts, card numbers): log selected fields or redact.
> - **State per decorated function, not per user**: a single rate-limit bucket shared by all users unless you key it.
> - **Un-testable clock**: wrappers that call `time.time()`/`time.sleep()` directly force slow, flaky tests. Inject them.
> - **`time.time()` for durations**: it can jump (NTP); use `time.monotonic()` / `perf_counter()`.

## 9. Interview Q&A

<details>
<summary><b>Q1.</b> Write a retry decorator. What do you take care of?</summary>

Narrow `retry_on`, capped attempts, exponential backoff with **jitter**, a delay cap, honour `Retry-After`, re-raise the **original** exception at the end, `functools.wraps`, an `async` variant that `await`s `asyncio.sleep`, and idempotency awareness. Make sleep/clock injectable for tests.
</details>

<details>
<summary><b>Q2.</b> Why jitter?</summary>

Pure exponential backoff makes every failed client retry at the same instants (1 s, 2 s, 4 s…), producing synchronised spikes that keep a recovering service down. Randomising the delay spreads retries out.
</details>

<details>
<summary><b>Q3.</b> In what order do you stack auth, cache, retry and timeout, and why?</summary>

Auth → rate limit → cache → retry → timeout → function. Auth first so cached data is never served to the unauthorised; cache before retry so hits skip everything; timeout innermost so each attempt is bounded and a timeout can trigger a retry.
</details>

<details>
<summary><b>Q4.</b> Rate limiting vs concurrency limiting?</summary>

Rate = calls per unit time (token/leaky bucket). Concurrency = calls in flight at once (semaphore). A slow dependency can overload you at a low *rate* (calls pile up); a fast burst can break a quota with low *concurrency*. Often you need both.
</details>

<details>
<summary><b>Q5.</b> How do you make this safe for retries when the operation charges money?</summary>

Client generates an idempotency key per logical operation and sends it on every attempt; the server atomically records `key → result` (unique constraint / `SET NX`), executes once, and replays the stored result for duplicates (including concurrent ones).
</details>

<details>
<summary><b>Q6.</b> How do you unit test a retry/TTL/rate-limit wrapper without sleeping?</summary>

Inject the clock and sleep function (parameter or module-level hook patched with `monkeypatch`), drive a fake clock forward, and assert the recorded delays and call counts.
</details>

## 10. Predict the output

<details>
<summary><b>P1.</b> How long does this take and what is printed?</summary>

```python
@retry(attempts=3)                    # the version from §1
async def call():
    raise ConnectionError

asyncio.run(call())
```

`call` is an `async def`, so the decorator picks the async wrapper; it sleeps with `await asyncio.sleep`, tries 3 times, then the original `ConnectionError` propagates out of `asyncio.run`. Had `retry` been a naive sync wrapper, the error would not be retried at all (the coroutine is returned un-awaited) and the failure would surface at `asyncio.run` with **zero** retries.
</details>

<details>
<summary><b>P2.</b> Admin then viewer call, `@lru_cache` above `@requires_role("admin")`. What does the viewer get?</summary>

The report. The admin's call populated the cache; the viewer's call is a cache hit and the guard never runs.
</details>

<details>
<summary><b>P3.</b> What does the token bucket (rate=2, capacity=2) do for three instant calls, then one call 0.5 s later?</summary>

The first two pass, the third is rejected (tokens ≈ 0), and after 0.5 s `0.5 × 2 = 1` token has refilled, so the next call passes.
</details>

## Further reading

- AWS Architecture Blog: *Exponential Backoff And Jitter*; Python docs: [`asyncio.timeout`](https://docs.python.org/3/library/asyncio-task.html#asyncio.timeout), [`contextvars`](https://docs.python.org/3/library/contextvars.html); libraries: [`tenacity`](https://tenacity.readthedocs.io/), [`cachetools`](https://cachetools.readthedocs.io/), [`aiolimiter`](https://aiolimiter.readthedocs.io/)

---
[↑ Back to section index](README.md)
