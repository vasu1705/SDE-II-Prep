# Python: Design Patterns & LLD

[← Back to Python](../README.md)

Idiomatic Python Low-Level Design (LLD) notes — focusing on **interview-lean** class structure, `Protocol`-based dependency injection, thread-safe concurrency, and common pitfalls caught while building each system.

| # | Note | You will learn |
|---|---|---|
| 1 | [Multi-Tenant Rate Limiter](01-multi-tenant-rate-limiter.md) | `StrEnum`, `@dataclass(frozen=True)` + `__post_init__`, `typing.Protocol`, `time.monotonic()` + `FakeClock` injection, two-level per-tenant `threading.Lock`, **Token Bucket** vs **Sliding Window Log** (`deque`), composite rule phantom-deduction trap |

## Revision checklist

- [ ] Explain why Token Bucket updates `_last_refill_time` even on rejected requests
- [ ] Trace Sliding Window Log order: evict expired timestamps **before** checking capacity
- [ ] Explain why `RateLimiter` uses two locks (`_registry_lock` + per-tenant `Lock`) and why `clock.now()` is called inside the tenant lock
- [ ] Explain why `@dataclass(frozen=True)` shouldn't define a custom `__init__`
- [ ] Explain how to combine two rate-limit rules (`AND`) without burning tokens on a rejected request

## Related

- [Senior-grade OOP & typing](../04-oop-and-typing/README.md)
- [Threads, processes & `concurrent.futures`](../06-threads-and-processes/README.md)
- [Low-Level Design (Java / general)](../../../04-low-level-design/README.md)
