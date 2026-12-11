# `concurrent.futures`: Thread Pools, Process Pools & Futures

> **Level:** SDE-II · **Area:** Python · **Prereqs:** [Threads & the GIL](01-threads-and-the-gil.md), [Locks & queues](02-locks-queues-and-thread-safety.md) · **Next:** [Multiprocessing & CPU-bound work](04-multiprocessing-and-cpu-bound.md)

## TL;DR

- **Don't hand-manage `Thread` objects.** Use `concurrent.futures`: `ThreadPoolExecutor` (I/O-bound, blocking libraries) and `ProcessPoolExecutor` (CPU-bound). Same API, so switching is one line.
- You get a **`Future`** per task: `result(timeout)`, `exception()`, `done()`, `cancel()`, `add_done_callback()`. Compose with **`as_completed`** (as they finish), **`map`** (input order), **`wait`** (first/all).
- **Python has no `execute` vs `submit` split: everything is `submit`, so every exception lands in the `Future`.** If you never call `result()`/`exception()`, the failure is **silent**: the same trap as Java's `submit`.
- **The work queue is unbounded.** There's no rejection policy: submit a million tasks and they all queue in memory. Add back-pressure yourself (a `BoundedSemaphore`, §4), the Python equivalent of Java's "`newFixedThreadPool` has an unbounded queue" trap.
- `result(timeout=...)` only **stops waiting**; it **cannot kill** a running task. `cancel()` works only on tasks that **haven't started**.
- **Starvation deadlock**: a pool task that blocks on another task submitted to the *same full pool* hangs (same as Java).
- Always use the executor as a **context manager** (`with`), or call `shutdown()`. At interpreter exit Python **waits** for running pool threads, so a hung task blocks process exit.

## The analogy: a kitchen with an order rail

The executor is a kitchen with a fixed number of cooks (`max_workers`) and an **order rail** (the queue). `submit` hangs a ticket on the rail and gives you a **receipt** (`Future`). You can wait on one receipt (`result()`), take dishes **as they come out** (`as_completed`), or ask for the dishes **in the order you ordered** (`map`). The rail is **infinitely long**: nobody turns away orders, so a rush silently piles tickets up until memory runs out.

## 1. The API in one example

```python
# Run: executor_basics.py
import time
from concurrent.futures import ThreadPoolExecutor, as_completed

def fetch(i):
    time.sleep(0.1 * (3 - i))              # task 0 is the SLOWEST, task 2 the fastest
    return f"result-{i}"

with ThreadPoolExecutor(max_workers=3) as pool:        # `with` => shutdown(wait=True) on exit
    futures = {pool.submit(fetch, i): i for i in range(3)}      # Future -> which input it belongs to
    print("as_completed order:", [futures[f] for f in as_completed(futures)])
    print("map order (input) :", list(pool.map(fetch, range(3))))

    f = pool.submit(fetch, 2)
    print("done right after submit?", f.done())
    print("result:", f.result(), "| done now?", f.done())
```

```text
as_completed order: [2, 1, 0]
map order (input) : ['result-0', 'result-1', 'result-2']
done right after submit? False
result: result-2 | done now? True
```

| Tool | Returns / yields | Use when |
|---|---|---|
| `submit(fn, *args, **kwargs)` | one `Future` | independent tasks; you control collection |
| `as_completed(futures, timeout=None)` | futures **as they finish** | show progress, handle each result ASAP, fail fast |
| `map(fn, *iterables, timeout=None)` | results **in input order** | simple "apply to all", order matters; a slow first item delays the rest of the output |
| `wait(futures, timeout, return_when=FIRST_COMPLETED / FIRST_EXCEPTION / ALL_COMPLETED)` | `(done, not_done)` sets | "first one wins", barrier, timeouts on a batch |
| `Future.add_done_callback(fn)` | n/a | lightweight chaining; callback runs in the worker (or the caller if already done); **exceptions in callbacks are logged and swallowed** |
| `executor.shutdown(wait=True, cancel_futures=False)` | n/a | `cancel_futures=True` (3.9+) drops queued work; running tasks continue |

## 2. Where exceptions go

```python
# Run: executor_exceptions.py
from concurrent.futures import ThreadPoolExecutor, as_completed, wait

def risky(n):
    if n == 2:
        raise ValueError(f"bad input {n}")
    return n * 10

with ThreadPoolExecutor(2) as pool:
    # 1) submit(): the exception is STORED in the Future. Nothing crashes, nothing is printed.
    fire_and_forget = pool.submit(risky, 2)
    wait([fire_and_forget])
    print("1) failed silently; stored exception:", repr(fire_and_forget.exception()))

    # 2) result() re-raises it in the CALLER's thread
    try:
        fire_and_forget.result()
    except ValueError as e:
        print("2) result() re-raised:", e)

    # 3) map(): raised when iteration REACHES the failing item
    it = pool.map(risky, [1, 2, 3])
    print("3) first item:", next(it))
    try:
        next(it)
    except ValueError as e:
        print("   map raised at the failing item:", e)

    # 4) the production pattern: collect results AND errors per input
    futs = {pool.submit(risky, n): n for n in range(4)}
    results, errors = {}, {}
    for fut in as_completed(futs):
        n = futs[fut]
        try:
            results[n] = fut.result()
        except Exception as exc:                 # per-task isolation: one bad input doesn't kill the batch
            errors[n] = exc
    print("4) results:", dict(sorted(results.items())), "| errors:", {k: str(v) for k, v in errors.items()})
```

```text
1) failed silently; stored exception: ValueError('bad input 2')
2) result() re-raised: bad input 2
3) first item: 10
   map raised at the failing item: bad input 2
4) results: {0: 0, 1: 10, 3: 30} | errors: {2: 'bad input 2'}
```

Rules:

- **Never fire-and-forget with `submit` unless you attach a callback that checks `f.exception()`**, or collect futures and look at them. Otherwise failures vanish (no log, no traceback).
- A **worker thread survives** a task exception; the pool keeps going.
- `map` stops yielding at the first failure and **cancels the pending (not yet started) items**; items already running continue. Use `submit` + `as_completed` when you want *every* item's outcome.
- In a `ProcessPoolExecutor` the exception is **pickled** back to you (with the remote traceback attached as the `__cause__`); an **unpicklable exception** or a **worker that dies** (segfault, OOM-kill, `os._exit`) raises `BrokenProcessPool` ([note 4](04-multiprocessing-and-cpu-bound.md)).

## 3. Timeouts and cancellation: what they really do

```python
# Run: executor_timeouts.py
import time
from concurrent.futures import ThreadPoolExecutor, TimeoutError as FutureTimeout

def slow():
    time.sleep(0.3)
    return "finished"

with ThreadPoolExecutor(max_workers=1) as pool:
    running = pool.submit(slow)
    try:
        running.result(timeout=0.05)                 # we stop WAITING after 50 ms ...
    except FutureTimeout:
        print("timed out waiting, but the task is still running:", running.running())

    print("cancel() a RUNNING task succeeds?", running.cancel())          # False: can't interrupt it

    queued = pool.submit(slow)                       # the only worker is busy, so this is still PENDING
    print("cancel() a QUEUED task succeeds?", queued.cancel(), "| cancelled:", queued.cancelled())

    print("the first task still completes:", running.result())
```

```text
timed out waiting, but the task is still running: True
cancel() a RUNNING task succeeds? False
cancel() a QUEUED task succeeds? True | cancelled: True
the first task still completes: finished
```

| Situation | Behaviour |
|---|---|
| `future.result(timeout=t)` expires | raises `TimeoutError` (`concurrent.futures.TimeoutError` is the builtin since 3.11); **the task keeps running** and still holds its worker |
| `future.cancel()` on a **pending** task | succeeds; it will never run |
| `future.cancel()` on a **running/finished** task | returns `False`; Python threads **cannot be killed** |
| making a thread task stop | cooperative: pass an `Event`/deadline the task checks, or put the timeout **inside** the I/O call (`socket`/`httpx` timeouts) |
| processes | `ProcessPoolExecutor` can't cancel a running task either; you'd terminate the worker, which breaks the pool |

## 4. Bounded executor: adding the missing back-pressure

`ThreadPoolExecutor` queues work in an **unbounded** `SimpleQueue`. If producers are faster than workers (reading a huge file, a message consumer, a crawler), memory grows without limit. Add a semaphore that counts *in-flight* tasks (running + queued), so `submit` **blocks the producer**:

```python
# Run: bounded_executor.py
import threading, time
from concurrent.futures import ThreadPoolExecutor

class BoundedExecutor:
    """A ThreadPoolExecutor whose submit() BLOCKS once too much work is in flight."""
    def __init__(self, max_workers, max_queued):
        self._pool = ThreadPoolExecutor(max_workers)
        self._slots = threading.BoundedSemaphore(max_workers + max_queued)

    def submit(self, fn, /, *args, **kwargs):
        self._slots.acquire()                                    # back-pressure: the PRODUCER waits here
        try:
            future = self._pool.submit(fn, *args, **kwargs)
        except BaseException:
            self._slots.release()
            raise
        future.add_done_callback(lambda _f: self._slots.release())   # free the slot on success, failure or cancel
        return future

    def shutdown(self, wait=True):
        self._pool.shutdown(wait=wait)

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.shutdown()
        return False

gate = threading.Event()
accepted = []

def job(i):
    gate.wait()                                   # keep every task busy until we open the gate
    return i

with BoundedExecutor(max_workers=1, max_queued=1) as ex:
    def producer():
        for i in range(5):
            ex.submit(job, i)
            accepted.append(i)                    # recorded only AFTER submit() returned

    p = threading.Thread(target=producer)
    p.start()
    time.sleep(0.2)
    print("accepted while the worker is stuck:", accepted)    # 1 running + 1 queued; the 3rd submit() is blocked
    gate.set()
    p.join()
print("accepted after the gate opened:", accepted)
```

```text
accepted while the worker is stuck: [0, 1]
accepted after the gate opened: [0, 1, 2, 3, 4]
```

This is the Python counterpart of Java's bounded `ThreadPoolExecutor` with `CallerRunsPolicy`: the producer is slowed to the consumers' pace. For `asyncio` the same idea is a bounded `asyncio.Queue` or a `Semaphore` ([note 2 of the asyncio section](../07-asyncio/02-tasks-taskgroup-cancellation-timeouts.md)).

## 5. Starvation deadlock

If a task running in the pool **waits for another task submitted to the same pool**, and every worker is occupied by such waiting tasks, nothing can make progress.

```python
# Run: pool_starvation.py
from concurrent.futures import ThreadPoolExecutor, TimeoutError as FutureTimeout

pool = ThreadPoolExecutor(max_workers=1)

def child():
    return "child result"

def parent():
    inner = pool.submit(child)               # queued BEHIND parent: the only worker is busy running parent
    try:
        return inner.result(timeout=0.3)     # parent blocks the only worker waiting for a task that can't start
    except FutureTimeout:
        return "STARVED: child could not start while parent held the only worker"

print(pool.submit(parent).result())
pool.shutdown()
```

```text
STARVED: child could not start while parent held the only worker
```

Without the `timeout=` this **hangs forever**. Avoid it by using **separate pools** for parent/child stages (a bulkhead), never blocking on same-pool results inside a task, or flattening the work (submit all leaf tasks from the coordinator, not from inside workers). Same cause and cure as Java's thread-starvation deadlock.

## 6. Sizing and choosing the executor

| | `ThreadPoolExecutor` | `ProcessPoolExecutor` |
|---|---|---|
| for | I/O-bound, blocking libraries, GIL-releasing C code | CPU-bound pure Python |
| default `max_workers` | `min(32, cpu_count + 4)` | about `cpu_count` (Windows caps at 61) |
| task/args/results | any object | must be **picklable** |
| startup/IPC cost | microseconds | process spawn + pickling per task |
| memory | shared | one interpreter (and copy of imported data) per worker |

Sizing (same reasoning as Java):

- **CPU-bound:** workers ≈ number of cores.
- **I/O-bound:** workers ≈ `cores × (1 + wait_time / compute_time)`; a task that computes 10 ms and waits 90 ms ⇒ about 10 × cores. In Python, thread count is practically limited by **GIL contention and memory** (each thread has its own stack); a few dozen to a few hundred is normal. If you need thousands of concurrent waits, use **`asyncio`** instead.
- **Little's law:** `in-flight = arrival rate × latency` (200 req/s × 0.5 s ≈ 100 tasks in flight).
- **Separate pools per downstream dependency** so a slow API can't consume the workers everyone else needs.
- Name your threads (`thread_name_prefix="geo-api"`) so logs and `py-spy` dumps are readable. Use `initializer=` (+ `threading.local`) for per-worker setup such as a connection.

## 7. Java ↔ Python

| Java | Python |
|---|---|
| `ExecutorService` / `ThreadPoolExecutor` | `ThreadPoolExecutor` (no core/max/queue knobs; fixed `max_workers`, **unbounded** queue) |
| `execute(Runnable)` / `submit(Callable)` | only `submit`, so **all failures are stored in the `Future`** |
| `Future.get(timeout)` | `Future.result(timeout)` (also cannot stop the task) |
| `invokeAll` / `ExecutorCompletionService` | `wait` / `as_completed` |
| `RejectedExecutionHandler` | **none**: add a bounded semaphore (§4) |
| `shutdown()` / `shutdownNow()` | `shutdown(wait, cancel_futures=True)`: still can't interrupt running tasks |
| `CompletableFuture` composition (`thenApply`…) | not on `concurrent.futures.Future`; use `asyncio` (`await`, `gather`, `TaskGroup`) or callbacks |
| `ScheduledExecutorService` | `threading.Timer`, `sched`, APScheduler, or `loop.call_later` in asyncio |
| virtual threads | none; `asyncio` is the equivalent route to cheap concurrency |

## 8. Pitfalls

> [!WARNING]
> - **Fire-and-forget `submit`**: exceptions are swallowed; always inspect futures or attach a checking callback.
> - **Unbounded queue**: no rejection policy; a fast producer exhausts memory. Bound it.
> - **Starvation deadlock** by waiting on same-pool futures inside tasks.
> - **Assuming `result(timeout)` stops the work**: it only stops waiting; the task still occupies a worker.
> - **No `with` / no `shutdown()`**: threads outlive their usefulness; at exit Python **joins** pool threads, so a stuck task hangs the process.
> - **`map` with a slow first item** delays *output* of fast later items (results come back in input order); use `as_completed` when you want them early.
> - **Unpicklable arguments/results in `ProcessPoolExecutor`** (lambdas, local functions, open files, locks).
> - **Passing huge arguments to processes** copies them on every call; ship identifiers or use shared memory.
> - **Exceptions in `add_done_callback`** are only logged.
> - **Using a process pool from a module without `if __name__ == "__main__":`** on spawn platforms (Windows/macOS) re-imports and re-runs your script in every worker.
> - **Creating a new executor per request**: pay setup cost each time and defeat the sizing limit; create it once and reuse.

## 9. Interview Q&A

<details>
<summary><b>Q1.</b> <code>ThreadPoolExecutor</code> vs <code>ProcessPoolExecutor</code>: how do you choose?</summary>

I/O-bound or blocking-library work → threads (cheap, GIL released while waiting). CPU-bound pure Python → processes (own GIL each) paying pickling and start-up cost. NumPy/PyTorch-style GIL-releasing work → often threads are enough. The API is identical, so you can benchmark both.
</details>

<details>
<summary><b>Q2.</b> What happens to an exception raised inside a submitted task?</summary>

It's caught by the worker and stored in the `Future`. `result()` re-raises it, `exception()` returns it. If nobody looks, it's silent. With `map` it's raised when the iterator reaches that item.
</details>

<details>
<summary><b>Q3.</b> How do you time-limit a task in a thread pool?</summary>

`future.result(timeout=t)` only stops *you* waiting; the task still runs. To actually bound it, put a timeout on the underlying I/O (socket/HTTP client), or make the task cooperative (check a deadline or `Event`). Threads can't be killed. For hard limits use a process you can terminate, or `asyncio` cancellation.
</details>

<details>
<summary><b>Q4.</b> The executor queue is unbounded. Why does that matter and what do you do?</summary>

A fast producer can queue millions of pending tasks, growing memory without bound and hiding overload as latency. Add back-pressure: a `BoundedSemaphore` around `submit` (released in a done-callback), or process in batches, or use a bounded `queue.Queue` with worker threads.
</details>

<details>
<summary><b>Q5.</b> Explain a thread-starvation deadlock and how to avoid it.</summary>

All pool workers are blocked on `future.result()` of tasks that sit in the same pool's queue and can never start because no worker is free. Avoid with separate pools per stage, not blocking on same-pool results, or restructuring so the coordinator waits rather than a worker.
</details>

<details>
<summary><b>Q6.</b> <code>as_completed</code> vs <code>map</code>?</summary>

`map` yields results in **input order** (a slow early task delays later output) and raises at the failing item; `as_completed` yields futures in **completion order** and lets you handle each result/failure individually.
</details>

<details>
<summary><b>Q7.</b> What does <code>cancel()</code> do?</summary>

Succeeds only for futures that haven't started; running or finished ones return `False`. `shutdown(cancel_futures=True)` cancels all pending futures but can't interrupt running ones.
</details>

## 10. Predict the output

<details>
<summary><b>P1.</b> What is printed?</summary>

```python
from concurrent.futures import ThreadPoolExecutor
with ThreadPoolExecutor(1) as p:
    p.submit(lambda: 1 / 0)
    print("after")
```

Just `after`. The `ZeroDivisionError` is stored in a discarded `Future`; no traceback, no log.
</details>

<details>
<summary><b>P2.</b> Order of the printed values?</summary>

```python
import time
from concurrent.futures import ThreadPoolExecutor, as_completed
def f(x): time.sleep(x); return x
with ThreadPoolExecutor(3) as p:
    fs = [p.submit(f, x) for x in (0.3, 0.1, 0.2)]
    print([x.result() for x in as_completed(fs)])
    print(list(p.map(f, (0.3, 0.1, 0.2))))
```

`[0.1, 0.2, 0.3]` (completion order) then `[0.3, 0.1, 0.2]` (input order).
</details>

<details>
<summary><b>P3.</b> Does this finish quickly?</summary>

```python
with ThreadPoolExecutor(1) as p:
    f = p.submit(time.sleep, 10)
    try: f.result(timeout=0.1)
    except TimeoutError: pass
print("done")
```

`done` prints after about **10 seconds**, not 0.1: the `with` block's `shutdown(wait=True)` waits for the running sleep. The timeout only abandoned the wait on that one call.
</details>

## Further reading

- Python docs: [`concurrent.futures`](https://docs.python.org/3/library/concurrent.futures.html); Java comparison: [Executors & thread pools](../../java/03-concurrency/01-executors-thread-pools.md)

---
[↑ Back to section index](README.md)
