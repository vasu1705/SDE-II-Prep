# Multi-Tenant Rate Limiter: Python Concepts & LLD Guide

> **Level:** SDE-II · **Area:** Python LLD · **Prereqs:** [OOP & typing](../04-oop-and-typing/README.md), [Threads & locks](../06-threads-and-processes/README.md)

## TL;DR

- **Architecture (3 lean files, 5 core types):** `models.py` (immutable data + `Protocol` contracts) → `strategies.py` (`TokenBucketStrategy`, `SlidingWindowStrategy`, `SystemClock`) → `limiter.py` (`RateLimiter` owning the tenant dict + per-tenant locks).
- **Fixed Window vs Token Bucket vs Sliding Window:** Fixed Window resets on clock ticks and suffers boundary bursts (`0:59` + `1:01`). **Token Bucket** refills continuously ($O(1)$ memory, allows controlled bursts). **Sliding Window Log** evicts timestamps older than `window_size` ($O(\text{max\_requests})$ memory, zero boundary bursts).
- **Clock injection:** Never call `time.monotonic()` inside algorithm math — inject a `Clock` `Protocol` (or `Callable[[], float]`) so `pytest` runs time-based tests in 0 ms with a `FakeClock`.
- **Two-level locking:** A tiny `_registry_lock` protects *only* the `dict` lookup/insert; a per-tenant `threading.Lock` inside the dict serializes requests for the *same* tenant without blocking other tenants.

---

## 1. Big-Picture Architecture & Request Flow

```text
Caller: limiter.allow("tenant_A", cost=1)
   │
   ▼
[1] with self._registry_lock:               ← ~100 ns: safely read dict
        entry = self._tenants.get("tenant_A")
    (exit _registry_lock immediately!)
   │
   ├── entry is None ──▶ raise UnknownTenantError
   │
   ▼
[2] lock, strategy = entry                  ← Tenant A's own padlock & state
    with lock:                              ← Blocks ONLY other threads for Tenant A
        now = self._clock.now()             ← Read clock INSIDE lock (never before!)
        return strategy.allow(now, cost)    ← Pure algorithm math, zero lock logic
```

**Interview-lean rule of thumb:** In a 45-minute live round, keep the class count small:
* **Keep:** `RateLimitDecision`, `RateLimitStrategy` (`Protocol`), `TokenBucketStrategy`, `SlidingWindowStrategy`, `RateLimiter`.
* **Skip extra wrappers:** Store `(threading.Lock(), strategy)` directly in `self._tenants` instead of creating a `_TenantEntry` wrapper class, and use `clock: Callable[[], float] = time.monotonic` if you want to skip `Clock` + `SystemClock`.

---

## 2. Python Concepts Practiced (and Mistakes We Caught)

### 2.1 `enum.StrEnum` for Closed Categories
Use `enum.StrEnum` (Python 3.11+) instead of plain `enum.Enum` for domain tiers (`FREE = "free"`): `TenantTier.FREE == "free"` works naturally in logs and JSON without `.value`.

### 2.2 `@dataclass(frozen=True)` + `__post_init__`
A `@dataclass(frozen=True)` auto-generates `__init__`, `__repr__`, and `__eq__`, and blocks attribute reassignment (`FrozenInstanceError`) after construction.

**Mistakes & doubts cleared:**
1. **Never write a custom `__init__` on a `@dataclass(frozen=True)`:**
   * *What broke:* Defining `def __init__(self, tenant_id): self.tenant_id = tenant_id` cancels `@dataclass`'s generated `__init__` (so default fields like `tier` are never set) and crashes with `FrozenInstanceError` when assigning `self.tenant_id`.
   * *Fix:* Let `@dataclass` generate `__init__`, and put validation inside `def __post_init__(self) -> None:`.
2. **Can a `@dataclass(frozen=True)` have methods?**
   * **Yes.** `frozen=True` only forbids mutating attributes (`self.x = ...`). Read-only helper methods are completely valid.
   * For **mutable runtime state** (like `_tokens` or a `threading.Lock`), use a regular class (`TokenBucketStrategy`, `RateLimiter`) — never cram mutable locks into an immutable identity object like `Tenant`.
3. **Class attribute vs instance attribute trap:**
   * Putting `lock = threading.Lock()` directly under `class RateLimiter:` shares **one** lock across every `RateLimiter` instance. Always create mutable state per instance inside `__init__` (`self._registry_lock = threading.Lock()`).

### 2.3 `typing.Protocol` (Structural Contracts) & Default Args
`class Clock(Protocol):` defines a shape (`def now(self) -> float: ...`) that any class satisfies **without inheriting** (`SystemClock` in prod, `FakeClock` in tests).

**Mistakes caught:**
* Writing `class Clock:` without `(Protocol)` makes it an ordinary class, not an interface.
* Always annotate every parameter and return type (`cost: int = 1`, `-> None`, `-> RateLimitDecision`).
* Forgetting `= None` on optional parameters (`def __init__(self, clock: Clock | None = None)`) makes `RateLimiter()` fail with `TypeError`.

### 2.4 `time.monotonic()` & Clock Injection
* **Why `time.monotonic()` instead of `time.time()`?** Wall-clock `time.time()` can jump backwards on NTP sync, giving negative `elapsed` time. `time.monotonic()` only ever moves forward.
* **Why never call `time.monotonic()` inside a strategy's `__init__` or `allow`?** If `TokenBucketStrategy.__init__` sets `_last_refill_time = time.monotonic()` (say `45000.0`) and a test passes `FakeClock(0.0)`, `now - _last_refill_time` is negative! Keep `_last_refill_time: float | None = initial_time` and initialize it to `now` on the first `allow(now)` call.

### 2.5 Two-Level Thread Safety (`threading.Lock`)
Why **not** one global lock? A single lock blocks `tenant_B` while `tenant_A` is running.
Why **two** locks?
1. **`_registry_lock` (one per `RateLimiter`):** Protects `self._tenants` during `register_tenant` writes **and** `self._tenants.get(tenant_id)` reads. Held for nanoseconds, then released immediately.
2. **`lock` (one per tenant inside `self._tenants`):** Protects *only* that tenant's `_tokens` or `_timestamps` `deque`.

**Three concurrency traps to avoid:**
1. **Unprotected dict read:** Calling `self._tenants.get(tenant_id)` outside `_registry_lock` races with concurrent `register_tenant` writes.
2. **Nesting `with lock:` inside `with _registry_lock:`:** Turns per-tenant locking back into a global lock because `_registry_lock` stays held! Always exit `with _registry_lock:` before acquiring `with lock:`.
3. **Reading `self._clock.now()` outside `with lock:`:** If Thread 1 reads `now = 10.0`, waits for Thread 2 to run at `12.0`, and then passes `10.0`, time moves backwards for that bucket. Always call `self._clock.now()` **inside** `with lock:`.

---

## 3. How the Two Algorithms Work (Step-by-Step + Mistakes)

### 3.1 Token Bucket (`TokenBucketStrategy`)
* **Mental model:** A bucket holds up to `capacity` tokens (`_tokens: float`, starting full at `float(capacity)`). Tokens drip back continuously at `refill_rate` tokens/sec. Instead of a background timer thread, we compute refilled tokens **lazily** when a request arrives.
* **Attributes:**
  * `_config`: `capacity` (max burst) and `refill_rate` (tokens/sec).
  * `_tokens: float`: current tokens as of `_last_refill_time` (`float` so fractional refills like `0.5` aren't truncated).
  * `_last_refill_time: float | None`: **the timestamp up to which `_tokens` has already been credited** (NOT "last allowed request"!).

**How `allow(now, cost)` works:**
1. Validate `cost > 0`. If `_last_refill_time is None`, set `_last_refill_time = now`.
2. Refill up to `capacity`:
   `elapsed = max(0.0, now - _last_refill_time)`
   `_tokens = min(float(capacity), _tokens + elapsed * refill_rate)`
   **`_last_refill_time = now`** *(update immediately!)*
3. If `_tokens < cost`: reject with `retry_after_seconds = (cost - _tokens) / refill_rate`.
4. Else: `_tokens -= cost`, allow with `remaining = int(_tokens)`, `retry_after_seconds = 0.0`.

**Mistakes & the `_last_refill_time` doubt:**
1. **Wiping out the bucket (`min(self._tokens, elapsed * rate)`):** On the first request `elapsed == 0`, so `min(5.0, 0.0) = 0.0`! You must **add** to `self._tokens` and cap at `capacity`: `min(float(capacity), self._tokens + elapsed * rate)`.
2. **Doubt: "Why update `_last_refill_time = now` when the request is REJECTED?"**
   Trace `capacity=5, refill_rate=1.0`, empty at `t=0.0` (`_tokens=0.0, _last_refill_time=0.0`):
   * At `t=0.5`, Request A arrives → `elapsed=0.5` → `_tokens` becomes `0.5` → **REJECTED** (`0.5 < 1`).
   * At `t=1.0`, Request B arrives (`0.5s` later; total elapsed = `1.0s`, so max earned should be `1.0` token):
     * **Bug (if `_last_refill_time` stayed `0.0`):** `elapsed = 1.0 - 0.0 = 1.0` → `_tokens = 0.5 + 1.0 = 1.5`! The `0.0 → 0.5` interval was counted **twice**!
     * **Correct (updated `_last_refill_time = 0.5` on Request A):** `elapsed = 1.0 - 0.5 = 0.5` → `_tokens = 0.5 + 0.5 = 1.0` → Request B allowed!

---

### 3.2 Sliding Window Log (`SlidingWindowStrategy`)
* **Mental model:** Keep a chronological `collections.deque[float]` of request timestamps (`append` on right, `popleft` on left in $O(1)$). Allow at most `max_requests` inside any rolling `window_size` seconds.
* **Attributes:**
  * `_config`: `window_size` (seconds) and `max_requests` (count).
  * `_timestamps: deque[float]`: timestamps still inside `(now - window_size, now]`.

**How `allow(now, cost)` works (in exact order):**
1. **Validate `cost`:** Raise `ValueError` if `cost <= 0` or `cost > max_requests`.
2. **Evict expired timestamps FIRST:**
   `while _timestamps and _timestamps[0] + window_size <= now: _timestamps.popleft()`
   *(Same math as `now - _timestamps[0] >= window_size`: "remove anything at least `window_size` seconds old".)*
3. **Check capacity:** If `len(_timestamps) + cost > max_requests`:
   * How many active entries must expire to free `cost` slots?
     `slots_needed = len(_timestamps) + cost - max_requests`
   * The `slots_needed`-th oldest entry sits at index `needed = slots_needed - 1` (`len(_timestamps) + cost - max_requests - 1`).
   * `retry_after_seconds = _timestamps[needed] + window_size - now`
   * `remaining = max_requests - len(_timestamps)`
4. **Record & allow:** Append `now` `cost` times and return `allowed=True`.

**Mistakes caught:**
1. **Checking capacity BEFORE evicting:** Leaves stale timestamps in the deque, rejecting requests forever and producing negative `retry_after_seconds`.
2. **Comparing `_timestamps[0] <= window_size` (missing `now`):** Once `now > window_size`, timestamps stop expiring.
3. **Sign flip in `needed` (`max_requests + cost - len - 1`):** Crashes with `IndexError` when `cost > 1` (e.g., `max=3, len=2, cost=2` gives `2` on a 2-element deque instead of `0`).
4. **Wrong config field (`self._config.capacity`):** `SlidingWindowConfig` uses `max_requests`.

---

## 4. Minimal Runnable Reference (`strategies` + `RateLimiter` + `FakeClock`)

```python
# Run: rate_limiter_demo.py
from collections import deque
from dataclasses import dataclass
import threading
import time
from typing import Protocol


class UnknownTenantError(Exception):
    pass


@dataclass(frozen=True)
class RateLimitDecision:
    allowed: bool
    limit: int
    remaining: int
    retry_after_seconds: float = 0.0


class Clock(Protocol):
    def now(self) -> float: ...


class RateLimitStrategy(Protocol):
    def allow(self, now: float, cost: int = 1) -> RateLimitDecision: ...


class TokenBucketStrategy:
    def __init__(self, capacity: int, refill_rate: float) -> None:
        self._capacity = capacity
        self._refill_rate = refill_rate
        self._tokens = float(capacity)
        self._last_refill: float | None = None

    def allow(self, now: float, cost: int = 1) -> RateLimitDecision:
        if cost <= 0:
            raise ValueError("cost must be positive")
        if self._last_refill is None:
            self._last_refill = now

        elapsed = max(0.0, now - self._last_refill)
        self._tokens = min(float(self._capacity), self._tokens + elapsed * self._refill_rate)
        self._last_refill = now

        if self._tokens < cost:
            return RateLimitDecision(
                allowed=False,
                limit=self._capacity,
                remaining=int(self._tokens),
                retry_after_seconds=(cost - self._tokens) / self._refill_rate,
            )
        self._tokens -= cost
        return RateLimitDecision(allowed=True, limit=self._capacity, remaining=int(self._tokens))


class SlidingWindowStrategy:
    def __init__(self, window_size: float, max_requests: int) -> None:
        self._window_size = window_size
        self._max_requests = max_requests
        self._timestamps: deque[float] = deque()

    def allow(self, now: float, cost: int = 1) -> RateLimitDecision:
        if cost <= 0 or cost > self._max_requests:
            raise ValueError("cost must be between 1 and max_requests")

        while self._timestamps and self._timestamps[0] + self._window_size <= now:
            self._timestamps.popleft()

        if len(self._timestamps) + cost > self._max_requests:
            needed = len(self._timestamps) + cost - self._max_requests - 1
            return RateLimitDecision(
                allowed=False,
                limit=self._max_requests,
                remaining=self._max_requests - len(self._timestamps),
                retry_after_seconds=self._timestamps[needed] + self._window_size - now,
            )

        for _ in range(cost):
            self._timestamps.append(now)
        return RateLimitDecision(
            allowed=True,
            limit=self._max_requests,
            remaining=self._max_requests - len(self._timestamps),
        )


class RateLimiter:
    def __init__(self, clock: Clock | None = None) -> None:
        self._clock = clock
        self._tenants: dict[str, tuple[threading.Lock, RateLimitStrategy]] = {}
        self._registry_lock = threading.Lock()

    def register_tenant(self, tenant_id: str, strategy: RateLimitStrategy) -> None:
        if not tenant_id.strip():
            raise ValueError("tenant_id cannot be empty")
        with self._registry_lock:
            if tenant_id in self._tenants:
                raise ValueError(f"Tenant already exists: {tenant_id}")
            self._tenants[tenant_id] = (threading.Lock(), strategy)

    def allow(self, tenant_id: str, cost: int = 1) -> RateLimitDecision:
        with self._registry_lock:
            entry = self._tenants.get(tenant_id)
        if entry is None:
            raise UnknownTenantError(f"Unknown tenant: {tenant_id}")
        lock, strategy = entry
        with lock:
            now = self._clock.now() if self._clock is not None else time.monotonic()
            return strategy.allow(now, cost=cost)


class FakeClock:
    def __init__(self, start: float = 0.0) -> None:
        self._now = start

    def now(self) -> float:
        return self._now

    def advance(self, seconds: float) -> None:
        self._now += seconds


clock = FakeClock(0.0)
limiter = RateLimiter(clock=clock)
limiter.register_tenant("acme", TokenBucketStrategy(capacity=2, refill_rate=1.0))
limiter.register_tenant("beta", SlidingWindowStrategy(window_size=10.0, max_requests=2))

print("acme #1:", limiter.allow("acme"))
print("acme #2:", limiter.allow("acme"))
print("acme #3 (rejected):", limiter.allow("acme"))
clock.advance(0.5)
print("acme #4 at t=0.5 (still rejected):", limiter.allow("acme"))
clock.advance(0.5)
print("acme #5 at t=1.0 (allowed):", limiter.allow("acme"))
print("beta #1:", limiter.allow("beta"))

---

## 5. Complexity & Interview Q&A

| Algorithm | Time per `allow()` | Space per tenant | Trade-off |
|---|---|---|---|
| **Token Bucket** | $O(1)$ | $O(1)$ (2 floats) | Allows controlled bursts up to `capacity`; smooth steady rate |
| **Sliding Window Log** | Amortized $O(1)$ (each timestamp appended & popped once) | $O(\text{max\_requests})$ | Exact rolling window (zero boundary bursts), higher memory at huge limits |

* **Q: How do you combine rules per tenant (e.g., `10 req/sec AND 500 req/hour`) without phantom token deduction?**
  If Rule 1 passes and deducts a token, then Rule 2 fails, Rule 1 silently lost quota! Solve it with a two-phase check-then-consume (`can_allow` on all child strategies first, then `consume` only if all pass) — safe because `RateLimiter` already holds the tenant's `threading.Lock` across both phases.
* **Q: Why not one global `threading.Lock` on `RateLimiter`?**
  A global lock blocks Tenant B while Tenant A runs. Holding `_registry_lock` only for the `dict.get()` lookup and then acquiring a per-tenant `Lock` isolates contention to a single `tenant_id`.
* **Q: Why `time.monotonic()` instead of `time.time()`?**
  `time.time()` can jump backwards on NTP adjustments, breaking `elapsed = now - last_refill` and window eviction. `time.monotonic()` is strictly monotonic.
