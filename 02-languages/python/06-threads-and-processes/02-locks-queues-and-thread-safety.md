# Locks, Queues & Thread Safety

> **Level:** SDE-II · **Area:** Python · **Prereqs:** [Threads & the GIL](01-threads-and-the-gil.md) · **Next:** [`concurrent.futures` executors](03-concurrent-futures-executors.md)

## TL;DR

- Shared **mutable** state + threads = races. Prefer, in order: **(1)** don't share (pass messages, return values), **(2)** share **immutable** data, **(3)** hand work over a **`queue.Queue`**, **(4)** protect with a **`Lock`**.
- **Always use `with lock:`**, never bare `acquire()`/`release()` (an exception between them leaks the lock forever).
- `Lock` is not reentrant (the same thread acquiring twice deadlocks); `RLock` is. `Event` = a flag threads wait on; `Semaphore` = N permits; `Condition` = wait until a predicate is true; `Barrier` = all threads meet.
- **`queue.Queue`** is already thread safe, supports **back-pressure** (`maxsize`), and the standard way to build **producer/consumer** and clean shutdown (sentinel/"poison pill").
- **Deadlock** needs a cycle of lock acquisition. Break it with a **global lock order**, `acquire(timeout=...)`, or by holding only one lock at a time.
- `threading.local()` gives each thread its own copy of an attribute (a connection, a request ID); for `asyncio`, use `contextvars` instead.

## The analogy: a shared whiteboard

Threads are cooks sharing **one whiteboard** (shared memory). Two cooks who read "eggs: 6", each use 2, and write "eggs: 4" leave the board wrong (lost update). A **lock** is a **marker only one cook may hold**: whoever holds it may edit. A **queue** is an **order rail**: cooks never touch each other's data, they hand tickets across. A **deadlock** is two cooks each holding one marker and waiting for the other's.

## 1. `Lock`: protecting a critical section

```python
# Run: lock_fix.py
import threading

counter = 0
lock = threading.Lock()

def safe_increment(n):
    global counter
    for _ in range(n):
        with lock:                       # acquire on entry, ALWAYS released on exit (even on exceptions)
            counter += 1                 # the whole read-modify-write is now one critical section

threads = [threading.Thread(target=safe_increment, args=(10_000,)) for _ in range(4)]
for t in threads: t.start()
for t in threads: t.join()
print("counter =", counter)              # always 40000
```

```text
counter = 40000
```

Guidelines:

- Keep the **critical section small** (don't do I/O or call unknown code while holding a lock).
- A lock protects **an invariant**, so say which data it guards (name it `balance_lock`, wrap both in a class).
- Locks are **per object, not per variable**: two threads using *different* `Lock` objects don't exclude each other (a classic bug: creating the lock inside the function).
- **`Lock.acquire(blocking=True, timeout=-1)`** returns `False` on timeout: use it to avoid hanging forever.

## 2. The synchronisation toolbox

| Primitive | Meaning | Typical use |
|---|---|---|
| `Lock` | mutual exclusion, non-reentrant | protect a shared structure |
| `RLock` | the **same thread** may re-acquire | methods that call each other, each taking the lock |
| `Event` | a flag: `set()`, `clear()`, `wait(timeout)` | stop signal, "ready" gate |
| `Semaphore(n)` / `BoundedSemaphore(n)` | at most *n* holders | limit concurrent connections; `Bounded` errors if released too often |
| `Condition` | `wait()` until another thread `notify()`s, always inside `with cond:` and in a `while predicate` loop | custom blocking queues, "wait until X" |
| `Barrier(n)` | blocks until *n* threads arrive | phased computation, tests |
| `queue.Queue` | thread-safe FIFO (`LifoQueue`, `PriorityQueue`, `SimpleQueue`) | producer/consumer, work distribution |
| `threading.local()` | per-thread attributes | per-thread DB connection |

### Stopping a worker cleanly with `Event`

Never kill a thread; **ask it to stop** and have it check regularly.

```python
# Run: event_stop.py
import threading, time

stop = threading.Event()
log = []

def worker():
    while not stop.is_set():                # check the flag each loop
        log.append("tick")
        stop.wait(0.05)                     # sleeps up to 50 ms but wakes IMMEDIATELY when set()
    log.append("cleanup done")              # runs because we exited the loop normally

t = threading.Thread(target=worker)
t.start()
time.sleep(0.2)
stop.set()                                  # request shutdown
t.join(timeout=1)
print("stopped cleanly:", not t.is_alive(), "| last entry:", log[-1], "| ticked at least twice:", log.count("tick") >= 2)
```

```text
stopped cleanly: True | last entry: cleanup done | ticked at least twice: True
```

`stop.wait(0.05)` instead of `time.sleep(0.05)` is the idiom: it doubles as the loop delay but reacts instantly to the stop request.

## 3. `queue.Queue`: producer/consumer

```python
# Run: producer_consumer.py
import queue, threading

SENTINEL = object()                          # "no more work": a poison pill, one per consumer
tasks = queue.Queue(maxsize=3)               # BOUNDED: put() blocks when full -> back-pressure on the producer
results = queue.Queue()

def producer():
    for n in range(8):
        tasks.put(n)                         # blocks while 3 items are already waiting
    for _ in range(2):
        tasks.put(SENTINEL)                  # one sentinel per consumer

def consumer():
    while True:
        item = tasks.get()
        try:
            if item is SENTINEL:
                return
            results.put(item * item)
        finally:
            tasks.task_done()                # needed for tasks.join(); do it in `finally` so errors can't skip it

threads = [threading.Thread(target=producer)] + [threading.Thread(target=consumer) for _ in range(2)]
for t in threads: t.start()
for t in threads: t.join()

squares = sorted(results.get() for _ in range(results.qsize()))
print(squares)
```

```text
[0, 1, 4, 9, 16, 25, 36, 49]
```

| Detail | Why |
|---|---|
| `maxsize` | an **unbounded** queue lets a fast producer eat all memory; bounded gives back-pressure |
| sentinel per consumer | each consumer needs its own "stop" message |
| `task_done()` + `queue.join()` | lets another thread wait until **everything put has been processed** |
| `get(timeout=...)` / `get_nowait()` | avoid hanging; raise `queue.Empty` |
| result ordering | with several consumers, completion order ≠ input order (sort or carry an index) |

(In Python 3.13, `queue.Queue` also gained `shutdown()` as a built-in alternative to sentinels; the sentinel pattern works on every version.)

## 4. Deadlock: how it happens, how to avoid it

Two threads, two locks, opposite order:

```python
# Run: deadlock_avoided.py
import threading

lock_a, lock_b = threading.Lock(), threading.Lock()
both_hold_one = threading.Barrier(2)         # forces the bad interleaving deterministically
outcome = {}

def worker(name, first, second):
    with first:
        both_hold_one.wait()                 # both threads now hold ONE lock each
        got = second.acquire(timeout=0.2)    # would block forever without a timeout = deadlock
        outcome[name] = "got both" if got else "TIMED OUT (deadlock avoided)"
        if got:
            second.release()

t1 = threading.Thread(target=worker, args=("t1", lock_a, lock_b))   # A then B
t2 = threading.Thread(target=worker, args=("t2", lock_b, lock_a))   # B then A  <- opposite order
t1.start(); t2.start(); t1.join(); t2.join()
print(outcome)
```

```text
{'t2': 'TIMED OUT (deadlock avoided)', 't1': 'got both'}
```

Read the result: both threads held one lock and wanted the other, so without the timeout this would hang forever. With it, one thread gave up (`TIMED OUT`), its `with` block released the lock it held, and that let the other proceed (`got both`). Which thread loses can vary from run to run (and in an unlucky timing both can time out), so a real program must **handle the failure branch** (retry with back-off, or fail the operation).

Deadlock needs **four conditions** (mutual exclusion, hold-and-wait, no pre-emption, circular wait). You break the one that's cheapest:

| Strategy | How |
|---|---|
| **Global lock ordering** (best) | always acquire in the same order (e.g. by `id()` or account number): breaks circular wait |
| **Timeouts** | `acquire(timeout=...)`, back off and retry or fail |
| **One lock at a time** | restructure so no code path holds two |
| **Coarser lock** | a single lock for the whole structure (simple, less parallel) |
| **Don't call out while holding a lock** | callbacks/`print`/I/O can re-enter and lock again |

Unlike the JVM, CPython has **no built-in deadlock detector**: a hung process is diagnosed with `faulthandler.dump_traceback_later()` / `py-spy dump --pid <pid>`, which print every thread's stack.

## 5. Thread-local data

```python
import threading, sqlite3

_local = threading.local()

def get_conn():
    if not hasattr(_local, "conn"):                  # created lazily, once PER THREAD
        _local.conn = sqlite3.connect(":memory:")
    return _local.conn
```

Use it for resources that are **not thread safe** (a DB connection, a parser) or a per-request value in a *threaded* server. It does **not** follow `asyncio` tasks (many tasks share one thread); use **`contextvars.ContextVar`**, which is task-aware ([asyncio notes](../07-asyncio/02-tasks-taskgroup-cancellation-timeouts.md)). In a thread pool, per-thread state **leaks between tasks** run by the same worker thread; reset it per task.

## 6. Thread-safe by design: a checklist

1. **Confine** state to one thread (an owner thread that others message through a queue).
2. **Immutable** data is free to share (`tuple`, `frozenset`, `@dataclass(frozen=True)`).
3. For shared counters/caches, **wrap in a class that owns its lock** and exposes methods, so callers can't forget the lock.
4. **Copy on read** for collections you iterate while others mutate (`list(shared)` inside the lock), because mutating a `list`/`dict` during iteration raises `RuntimeError` or yields inconsistent views.
5. **Don't rely on GIL atomicity** for anything beyond a single built-in call.
6. Prefer `concurrent.futures` / `queue` to hand-built thread coordination.

```python
import threading

class SafeCounter:
    def __init__(self):
        self._lock = threading.Lock()
        self._value = 0

    def increment(self, by=1):
        with self._lock:
            self._value += by
            return self._value

    @property
    def value(self):
        with self._lock:
            return self._value
```

## 7. Pitfalls

> [!WARNING]
> - **`lock.acquire()` without `release()` in `finally`** (or not using `with`): one exception and everything blocks forever.
> - **Creating the lock per call** (`with threading.Lock():` inside the function): protects nothing.
> - **Re-acquiring a plain `Lock` in the same thread** (a method holding the lock calls another that takes it): self-deadlock; use `RLock` or restructure.
> - **`Condition.wait()` without a `while` loop**: spurious wake-ups and lost notifications; always `while not predicate: cond.wait()`.
> - **Unbounded `Queue`**: memory blow-up when consumers are slower than producers.
> - **Forgetting `task_done()`** makes `queue.join()` hang.
> - **Holding a lock across I/O or `time.sleep`**: serialises every thread behind it.
> - **Locks + `fork`**: a lock held by another thread at fork time stays locked in the child.
> - **Mutating a collection while iterating** in another thread.
> - **Assuming `dict`/`list` operations are atomic for compound updates** (`d[k] += 1`, `if k in d`).

## 8. Interview Q&A

<details>
<summary><b>Q1.</b> Lock vs RLock?</summary>

A `Lock` can be acquired once; the same thread acquiring it again deadlocks. An `RLock` records the owner and a count, so the same thread can re-acquire it (it must release as many times). Use `RLock` when locked methods call each other; otherwise prefer `Lock` and a design that doesn't need re-entrancy.
</details>

<details>
<summary><b>Q2.</b> How do you implement producer/consumer and shut it down cleanly?</summary>

A bounded `queue.Queue` between them; consumers loop on `get()`; the producer sends one sentinel per consumer (or you use `Queue.shutdown()` on 3.13+); each consumer calls `task_done()` in `finally`; optionally `queue.join()` to wait for completion.
</details>

<details>
<summary><b>Q3.</b> How do you prevent deadlocks?</summary>

Break one of the deadlock conditions: acquire multiple locks in a fixed global order, use timeouts and back off, avoid holding a lock while calling unknown code or waiting on another thread, or use a single coarser lock. Diagnose hung processes with `faulthandler` or `py-spy dump`.
</details>

<details>
<summary><b>Q4.</b> <code>Event</code>, <code>Condition</code>, <code>Semaphore</code>: when each?</summary>

`Event`: one-shot or repeated boolean signal (stop flag, ready gate). `Condition`: wait for an arbitrary predicate over shared state, paired with a lock. `Semaphore`: limit concurrency to *n* (connection caps, rate-limited resources).
</details>

<details>
<summary><b>Q5.</b> Why is <code>threading.local</code> not enough in <code>asyncio</code>?</summary>

Many tasks share one thread, so thread-local data is shared by all of them. `contextvars` stores values per *task context* (copied when a task is created), which is what async request-scoped data needs.
</details>

## 9. Predict the output

<details>
<summary><b>P1.</b> Does this finish?</summary>

```python
import threading
lock = threading.Lock()
def f():
    with lock:
        g()
def g():
    with lock:
        print("in g")
f()
```

**No: it hangs.** `Lock` is not reentrant; `g` waits for a lock that the same thread already holds. With `threading.RLock()` it prints `in g`.
</details>

<details>
<summary><b>P2.</b> What does this print?</summary>

```python
import queue
q = queue.Queue()
q.put(1); q.put(2)
print(q.get(), q.qsize())
```

`1 1`: FIFO, one item left.
</details>

<details>
<summary><b>P3.</b> Is the counter correct?</summary>

```python
def inc():
    global n
    with threading.Lock():     # a NEW lock on every call
        n += 1
```

No. Each call locks a different `Lock`, so nothing is excluded. The lock must be shared (module/instance level).
</details>

## Further reading

- Python docs: [`threading`](https://docs.python.org/3/library/threading.html), [`queue`](https://docs.python.org/3/library/queue.html), [`faulthandler`](https://docs.python.org/3/library/faulthandler.html)

---
[↑ Back to section index](README.md)
