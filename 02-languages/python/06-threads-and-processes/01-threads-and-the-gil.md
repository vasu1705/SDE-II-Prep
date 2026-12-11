# Threads & the GIL: What Python Concurrency Really Gives You

> **Level:** SDE-II · **Area:** Python · **Prereqs:** none · **Next:** [Locks, queues & thread safety](02-locks-queues-and-thread-safety.md)

## TL;DR

- **Concurrency** = structuring a program to make progress on many things at once. **Parallelism** = literally running at the same instant on several cores. Threads give you the first everywhere, the second only sometimes in Python.
- CPython threads are **real OS threads**, but the **GIL** (Global Interpreter Lock) lets **only one thread execute Python bytecode at a time** (in the default build). So:
  - **I/O-bound** work (sockets, files, `sleep`, DB waits): threads **help**, because a thread that blocks **releases the GIL**.
  - **CPU-bound pure-Python** work: threads **do not speed it up** (often slightly slower). Use **processes** (or native code).
  - **C extensions that release the GIL** (NumPy, many `hashlib`/`zlib`/image/ML ops, most DB drivers' I/O) **do** run in parallel across threads.
- **The GIL is not thread safety.** It protects the interpreter's internals, not your logic: `counter += 1` is *several* bytecodes and a thread switch can land in the middle. You still need locks (next note).
- **Free-threaded builds** (PEP 703: optional `python3.13t`, officially supported but still optional from 3.14) remove the GIL so threads can run Python code in parallel; that makes thread-safety bugs *easier* to hit, not harder.
- **Rule of thumb:** many waiting tasks → `asyncio` or threads; CPU-bound → processes; mixed → combine them ([decision guide](../07-asyncio/04-choosing-threads-processes-asyncio.md)).

## The analogy: one chopping knife in the kitchen

Python threads are **cooks sharing a single chopping knife** (the GIL). Only the cook holding the knife can chop (run Python code). When a cook goes to wait for the oven (network/disk), they **put the knife down** so another cook can use it: that's why **many cooks waiting on ovens** keeps everyone busy. But if the job is **pure chopping**, extra cooks just queue for the knife: no speed-up.

- **Processes** = **separate kitchens**, each with its own knife: truly parallel, but ingredients must be carried between kitchens (pickling / IPC) and each kitchen costs memory.
- **`asyncio`** = **one cook who never stands idle**: starts the soup, and while it simmers starts the salad. Cheap, but if that cook gets stuck on one long chop (blocking call), *everything* stops.
- **Free-threaded Python** = a **knife per cook**: parallel chopping, but now two cooks can grab the same onion at once, so you need rules (locks).

## 1. Thread basics

```python
# Run: thread_basics.py
import threading, time

def worker(name, seconds, results):
    time.sleep(seconds)                          # blocking I/O stand-in: releases the GIL while waiting
    results.append(name)

results = []
threads = [threading.Thread(target=worker, args=(f"t{i}", 0.2, results), name=f"worker-{i}")
           for i in range(3)]

start = time.perf_counter()
for t in threads:
    t.start()                                    # begins running the target on a NEW OS thread
for t in threads:
    t.join()                                     # wait for it to finish
elapsed = time.perf_counter() - start

print("finished:", sorted(results))
print("3 x 0.2 s ran concurrently (< 0.5 s total):", elapsed < 0.5)
print("main thread:", threading.current_thread().name, "| daemon?", threading.current_thread().daemon)
```

```text
finished: ['t0', 't1', 't2']
3 x 0.2 s ran concurrently (< 0.5 s total): True
main thread: MainThread | daemon? False
```

| API | What it does |
|---|---|
| `Thread(target=f, args=(...), kwargs={...}, name=..., daemon=...)` | creates the thread object; nothing runs yet |
| `t.start()` | starts the new thread (calling `t.run()` directly just runs it on **your** thread, same trap as Java's `run()` vs `start()`) |
| `t.join(timeout=None)` | wait for it; with a timeout, check `t.is_alive()` afterwards |
| `daemon=True` | the interpreter will **not wait** for it at exit and kills it abruptly (no `finally`, no flushing); use only for disposable background work |

**Exceptions do not cross threads.** An exception in a thread is printed by `threading.excepthook` and the thread dies; `join()` returns normally and the caller never hears of it. This is why people use `concurrent.futures` (the exception is stored in the `Future`; see [note 3](03-concurrent-futures-executors.md)).

```python
# Run: thread_exceptions.py
import threading

def boom():
    raise ValueError("worker failed")

def hook(args):                                   # replaces the default stderr traceback printer
    print(f"[excepthook] {args.thread.name} died with {args.exc_type.__name__}: {args.exc_value}")

threading.excepthook = hook
t = threading.Thread(target=boom, name="worker-1")
t.start()
t.join()                                          # returns normally: join does NOT re-raise
print("main continues; thread alive?", t.is_alive())
```

```text
[excepthook] worker-1 died with ValueError: worker failed
main continues; thread alive? False
```

## 2. I/O-bound vs CPU-bound: what the GIL does to each

```python
# Run: gil_cpu_vs_io.py
import time
from concurrent.futures import ThreadPoolExecutor

def io_task(_):
    time.sleep(0.2)                               # waiting: GIL released

def cpu_task(_):
    total = 0
    for i in range(2_000_000):                    # pure-Python arithmetic: holds the GIL
        total += i * i
    return total

def timed(label, fn, n_tasks, workers):
    start = time.perf_counter()
    with ThreadPoolExecutor(max_workers=workers) as pool:
        list(pool.map(fn, range(n_tasks)))
    print(f"{label:<28} {time.perf_counter() - start:5.2f} s")

timed("I/O  x4, 1 thread", io_task, 4, 1)         # ~0.8 s
timed("I/O  x4, 4 threads", io_task, 4, 4)        # ~0.2 s  -> real speed-up
timed("CPU  x4, 1 thread", cpu_task, 4, 1)
timed("CPU  x4, 4 threads", cpu_task, 4, 4)       # about the SAME (or slower) on a GIL build
```

Typical result on a GIL build (timings depend on your machine, so they are not asserted): the I/O pair shows a **~4× speed-up** with 4 threads; the CPU pair shows **no speed-up**, sometimes a small slowdown from GIL hand-offs. On a free-threaded build, or when `cpu_task` is a NumPy call that releases the GIL, the CPU pair also speeds up.

## 3. What the GIL is, precisely

- A **mutex around the interpreter**: a thread must hold it to run Python bytecode and to touch reference counts. It exists because CPython's memory management (reference counting) isn't thread safe without it, and it makes single-threaded code and C extensions simple and fast.
- **Released** during blocking I/O (`socket.recv`, `time.sleep`, `file.read`, `lock.acquire` waits) and by C extensions that explicitly release it (NumPy kernels, `zlib`, `hashlib` on large data, `sqlite3`, most DB drivers' network waits).
- **Handed over periodically**: a thread that keeps running is asked to yield after the **switch interval** (`sys.getswitchinterval()`, default 5 ms), so no thread starves forever. The switch can happen **between any two bytecodes at the right checkpoints**, which is why compound operations are not atomic.
- **Not a lock you can use**: it won't make your check-then-update safe.

### The race the GIL does *not* prevent

`counter += 1` compiles to *load, add, store*. If a switch lands between load and store, an update is lost. Modern CPython (3.10+) only checks for switches at certain points, so the bare `+=` race is rare on the GIL build, but it is **real** and is easy to hit on free-threaded builds. To make the window visible deterministically, widen it:

```python
# Run: lost_update.py
import threading, time

counter = 0

def unsafe_increment(n):
    global counter
    for _ in range(n):
        tmp = counter            # read
        time.sleep(0)            # a thread switch can happen right here (stands in for "any bytecode boundary")
        counter = tmp + 1        # write back a stale value

threads = [threading.Thread(target=unsafe_increment, args=(500,)) for _ in range(4)]
for t in threads: t.start()
for t in threads: t.join()

print("expected 2000, lost updates happened:", counter < 2000)
```

```text
expected 2000, lost updates happened: True
```

The fix is a lock (note 2) or, better, not sharing mutable state (queues, per-thread data, immutable messages).

**What is atomic under the GIL?** Single bytecode-level operations on built-in types such as `list.append`, `dict[key] = value`, `dict.get`, `set.add` are effectively atomic *as single calls*. **Check-then-act** (`if k not in d: d[k] = expensive()`), **read-modify-write** (`d[k] += 1`), and anything spanning several statements are **not**. Don't build correctness on "it happens to be atomic": it is an implementation detail and free-threaded builds add their own per-object locking but keep your compound logic unsafe.

## 4. Free-threaded Python (PEP 703)

| Version | Status |
|---|---|
| 3.13 | **experimental** optional build (`python3.13t`); check with `sys._is_gil_enabled()` |
| 3.14 | free-threaded build **officially supported** (PEP 779) but still **optional**, with a single-thread slowdown and many third-party extensions not yet ready |
| default `python` | still has the GIL |

Implications to state in an interview: threads can then use multiple cores for Python code; **any extension module that doesn't declare support re-enables the GIL** at import; races you never saw before surface; and for *new* code the answer is still "design for no shared mutable state". **Subinterpreters** (PEP 734, `concurrent.interpreters` in 3.14) are a third route: isolated interpreters in one process, each with its own GIL.

## 5. Which concurrency model when? (preview)

| Workload | Best tool | Why |
|---|---|---|
| 1,000s of concurrent network calls | `asyncio` | one thread, tiny per-task cost |
| a handful of blocking-library calls (DB driver, `requests`, SDK without async) | thread pool | blocking calls release the GIL |
| CPU-bound pure Python (parsing, number crunching, tokenising) | processes | each has its own GIL |
| CPU-bound NumPy/pandas/PyTorch ops | often **threads suffice** (GIL released) | avoid pickling big arrays |
| mixed | asyncio + `to_thread` / process pool | see the [decision guide](../07-asyncio/04-choosing-threads-processes-asyncio.md) |

**Java comparison:** Java threads run Java code in parallel on all cores, so a Java thread pool speeds up CPU work too. In CPython the same code gets no CPU speed-up from threads, so the answer to "make this faster" is different: processes, vectorised/native libraries, or asyncio, depending on whether the time is spent computing or waiting.

## 6. Pitfalls

> [!WARNING]
> - **"Threads make CPU-bound Python faster"**: not on a GIL build. Measure before adding threads.
> - **"The GIL makes my code thread safe"**: only the interpreter's internals. `+=`, check-then-act and multi-step invariants still need locks.
> - **Relying on `daemon=True` threads to flush or clean up**: they are killed mid-statement at exit.
> - **Calling `t.run()` instead of `t.start()`**: no new thread.
> - **Swallowed thread exceptions**: `join()` never re-raises; use `Future.result()` or an `excepthook`.
> - **Forking after starting threads** (multiprocessing `fork`): the child has only the forking thread and any locks held by other threads stay locked forever ([note 4](04-multiprocessing-and-cpu-bound.md)).
> - **Assuming a library releases the GIL**: check, or benchmark.
> - **Blocking the main thread's signal handling**: `KeyboardInterrupt` is delivered to the main thread only; a main thread stuck in an un-timed `join()` or `lock.acquire()` is hard to interrupt on some platforms. Use timeouts.

## 7. Interview Q&A

<details>
<summary><b>Q1.</b> What is the GIL and why does CPython have it?</summary>

A global mutex that lets only one thread execute Python bytecode at a time. It protects CPython's non-thread-safe internals (notably reference counting) and keeps single-threaded code and C extensions simple and fast. The cost is that CPU-bound pure-Python threads don't run in parallel.
</details>

<details>
<summary><b>Q2.</b> If there's a GIL, why use threads at all?</summary>

Because the GIL is released while a thread blocks on I/O (and by many C extensions), so threads overlap waiting and keep several network/disk operations in flight. They are also the simplest way to call blocking libraries concurrently. They just don't speed up CPU-bound pure-Python code.
</details>

<details>
<summary><b>Q3.</b> Is <code>counter += 1</code> thread safe in CPython?</summary>

No. It is load, add, store; a thread switch between load and store loses an update. The GIL protects interpreter state, not your read-modify-write. Use a `Lock`, an atomic structure, or a `queue`; on free-threaded builds it is even more important.
</details>

<details>
<summary><b>Q4.</b> How would you speed up a CPU-bound Python task?</summary>

First vectorise or call native code (NumPy, a C/Rust extension). Otherwise use `ProcessPoolExecutor`/`multiprocessing` to run across cores (mind pickling and start-up cost), or try a free-threaded build/subinterpreters if the ecosystem allows. Threads only help if the heavy part releases the GIL.
</details>

<details>
<summary><b>Q5.</b> What changes with free-threaded Python?</summary>

Threads can run Python code in parallel, so CPU-bound threaded code scales and the single-GIL safety net disappears: data races in your own code surface. Extensions must opt in (otherwise the GIL is re-enabled), and it is optional in 3.13/3.14.
</details>

<details>
<summary><b>Q6.</b> Where does an exception raised in a <code>Thread</code> go?</summary>

To `threading.excepthook` (default: printed to stderr); the thread ends and `join()` returns normally. `ThreadPoolExecutor` captures it in the `Future` instead and re-raises on `result()`.
</details>

## 8. Predict the output

<details>
<summary><b>P1.</b> Roughly how long does this take?</summary>

```python
import time
from concurrent.futures import ThreadPoolExecutor
with ThreadPoolExecutor(10) as p:
    list(p.map(lambda _: time.sleep(1), range(10)))
```

About **1 second**: the ten sleeps overlap because `sleep` releases the GIL.
</details>

<details>
<summary><b>P2.</b> And this, on a standard (GIL) build?</summary>

```python
from concurrent.futures import ThreadPoolExecutor
def burn(_):
    return sum(i * i for i in range(5_000_000))
with ThreadPoolExecutor(4) as p:
    list(p.map(burn, range(4)))
```

About the **same as running `burn` four times in a row** (or a little slower): pure-Python CPU work doesn't overlap. Swap in `ProcessPoolExecutor` for a real speed-up.
</details>

<details>
<summary><b>P3.</b> What is printed?</summary>

```python
import threading
def f(): print(threading.current_thread().name)
t = threading.Thread(target=f, name="w1")
t.run()
```

`MainThread`. `run()` executes the target on the calling thread; only `start()` creates a new one.
</details>

## Further reading

- Python docs: [`threading`](https://docs.python.org/3/library/threading.html), [Python support for free threading](https://docs.python.org/3/howto/free-threading-python.html); PEP 703, PEP 779, PEP 734

---
[↑ Back to section index](README.md)
