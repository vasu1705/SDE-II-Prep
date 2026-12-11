# Multiprocessing & CPU-Bound Work

> **Level:** SDE-II · **Area:** Python · **Prereqs:** [Threads & the GIL](01-threads-and-the-gil.md), [`concurrent.futures`](03-concurrent-futures-executors.md) · **Next section:** [asyncio](../07-asyncio/README.md)

## TL;DR

- Processes are Python's way to get **true CPU parallelism** on the standard build: each worker is a separate interpreter with **its own GIL and memory**.
- Use **`ProcessPoolExecutor`** (same API as the thread pool) for CPU-bound tasks; reach for `multiprocessing` directly only for shared memory, custom IPC or long-lived worker processes.
- The costs are **start-up time**, **pickling** every argument and result, and **memory** (each worker holds its own copy of imported modules and data). Chunk the work so each task is *big enough* to beat the overhead.
- **Start methods matter:** `spawn` (Windows, macOS) re-imports your script, so **guard the entry point with `if __name__ == "__main__":`**; `fork` (Linux default until 3.14) copies the parent, which is fast but **unsafe with threads, locks and CUDA**; 3.14 moves the POSIX default to `forkserver`.
- **Not everything pickles**: lambdas, nested functions, locks, open files, sockets and DB connections can't be sent to a worker.
- A worker that dies (segfault, OOM-kill, `os._exit`) breaks the pool: **`BrokenProcessPool`**.
- **Check first whether you need processes at all**: NumPy/pandas/PyTorch ops release the GIL, so *threads* may already scale, with no pickling.
- **AI angle:** tokenising/cleaning a corpus, image preprocessing, `DataLoader(num_workers=N)`, and running several model-serving workers are all process-based.

## The analogy: separate kitchens

Each process is a **separate kitchen with its own knife (GIL), pantry (memory) and stove**. Chopping happens truly in parallel. But to get an onion into another kitchen you must **pack it into a box** (pickle), **ship it** (pipe), and the other kitchen **unpacks** it; shipping a tiny onion costs more than chopping it yourself. Send **big batches**, ship **few ingredients**, and don't expect kitchens to share a pantry unless you build a **shared shelf** (shared memory).

## 1. `ProcessPoolExecutor`: the 90% answer

```python
# Run: process_pool.py
import os
from concurrent.futures import ProcessPoolExecutor

def count_primes(limit):                      # CPU-bound, pure Python: threads would NOT speed this up
    count = 0
    for n in range(2, limit):
        if all(n % d for d in range(2, int(n ** 0.5) + 1)):
            count += 1
    return count, os.getpid()

def square(x):
    return x * x

if __name__ == "__main__":                    # REQUIRED on spawn platforms (Windows/macOS): workers re-import this file
    limits = [10_000, 20_000, 30_000, 40_000]
    with ProcessPoolExecutor(max_workers=2) as pool:
        results = list(pool.map(count_primes, limits))
        print("primes below each limit:", [c for c, _ in results])
        print("ran in other processes:", all(pid != os.getpid() for _, pid in results))

        # chunksize batches items per IPC round trip (only matters for ProcessPoolExecutor.map)
        print(list(pool.map(square, range(10), chunksize=4)))
```

```text
primes below each limit: [1229, 2262, 3245, 4203]
ran in other processes: True
[0, 1, 4, 9, 16, 25, 36, 49, 64, 81]
```

Same interface as the thread pool (`submit`, `map`, `as_completed`, `Future`), so benchmarking threads vs processes is a one-word change. Differences to remember:

| | what changes in a process pool |
|---|---|
| arguments and results | **pickled** across a pipe; must be picklable and are **copies** (mutating an argument in the worker doesn't affect yours) |
| `map(..., chunksize=n)` | groups *n* items per task: raise it for many tiny items; no effect on threads |
| exceptions | pickled back; the remote traceback is attached as `__cause__` |
| globals/state | each worker has its own: a cache or counter you update in a worker is **not** shared |
| `initializer=` | run once per worker (load a model, open a connection) instead of per task |
| max tasks per worker | `max_tasks_per_child=` (3.11+) restarts workers to contain leaks (note: not supported with `fork`) |

## 2. What can (and can't) be pickled

Everything sent to a worker (the function, its arguments, the return value) goes through `pickle`. Functions are pickled **by reference** (module + qualified name), which is why anonymous/local ones fail.

```python
# Run: pickling_limits.py
import pickle, threading

def top_level(x):
    return x + 1

def make_nested():
    def nested(x):
        return x + 1
    return nested

class Job:
    def __init__(self, n):
        self.n = n
    def run(self):
        return self.n

tests = {
    "top-level function": top_level,
    "lambda": lambda x: x,
    "nested function": make_nested(),
    "bound method of a module-level class": Job(1).run,
    "threading.Lock": threading.Lock(),
    "open file": open(__file__),
}
for name, obj in tests.items():
    try:
        pickle.dumps(obj)
        print(f"{name:38} picklable")
    except Exception as e:
        print(f"{name:38} NOT picklable -> {type(e).__name__}")
tests["open file"].close()
```

```text
top-level function                     picklable
lambda                                 NOT picklable -> PicklingError
nested function                        NOT picklable -> AttributeError
bound method of a module-level class   picklable
threading.Lock                         NOT picklable -> TypeError
open file                              NOT picklable -> TypeError
```

Workarounds: define workers at **module top level**; pass **plain data** (paths, IDs, tuples, dataclasses) rather than live resources; create connections/models **inside the worker** (`initializer=`); use `functools.partial` over a top-level function to bind arguments (picklable, unlike a lambda).

## 3. Start methods: `spawn`, `fork`, `forkserver`

| Method | How it starts a worker | Default | Pros | Cons |
|---|---|---|---|---|
| `spawn` | launches a **fresh interpreter** and re-imports `__main__` | Windows, macOS | clean, safe with threads/CUDA | slow start; needs the `__main__` guard; everything must pickle |
| `fork` | **copies** the running process | Linux (before 3.14) | very fast; no re-import; globals/models visible copy-on-write | **unsafe if the parent has threads** (held locks stay locked in the child); breaks CUDA; copy-on-write defeated by reference counts touching pages |
| `forkserver` | a clean helper process forks workers on request | 3.14: POSIX default (except macOS) | safer than `fork`, faster than `spawn` | needs picklable tasks; a server process to manage |

```python
import multiprocessing as mp

ctx = mp.get_context("spawn")                 # choose explicitly instead of relying on the platform default
# mp.get_start_method(), mp.get_all_start_methods()   -> inspect the current default and what's available

# with ProcessPoolExecutor(max_workers=4, mp_context=ctx) as pool: ...
```

Consequences worth saying aloud:

- Code that "works on my Linux box" (fork) can **crash or fork-bomb on Windows/macOS** because the script is re-imported and runs top-level code in every worker without the `__main__` guard.
- **Don't fork after starting threads** (or after initialising CUDA): the child gets one thread and inherited locks in an unknown state. Use `spawn`/`forkserver`, or create the pool **before** any threads.
- With `fork`, a big read-only object (a model, a lookup table) loaded in the parent is *visible* to workers without pickling. That's a real advantage, but memory pages get copied as reference counts change, so "shared" memory slowly duplicates.

## 4. Sharing data between processes

| Mechanism | Use | Cost |
|---|---|---|
| arguments / return values | the default | pickle copy both ways |
| `multiprocessing.Queue` / `Pipe` | streams of messages between long-lived processes | pickle per message |
| `multiprocessing.Manager()` (`dict`, `list`, `Lock`...) | convenient shared objects via a server process | slow (every access is IPC) |
| `Value` / `Array` | a few shared C scalars/arrays with a lock | fast, low-level |
| **`multiprocessing.shared_memory`** | **large arrays** (NumPy) read by many workers | zero-copy; you manage lifetime (`close`, `unlink`) |
| memory-mapped files (`mmap`, `np.memmap`) | datasets bigger than RAM, persisted | OS page cache |
| files / DB / Redis / message broker | anything that must outlive the processes or span machines | I/O |

```python
# shared NumPy array across processes: no pickling of the data itself
from multiprocessing import shared_memory
import numpy as np

arr = np.arange(1_000_000, dtype=np.float64)
shm = shared_memory.SharedMemory(create=True, size=arr.nbytes)
view = np.ndarray(arr.shape, dtype=arr.dtype, buffer=shm.buf)
view[:] = arr                                   # copy once into shared memory

# pass only (shm.name, arr.shape, arr.dtype) to workers; each attaches with
#   shared_memory.SharedMemory(name=shm.name)  and  np.ndarray(shape, dtype, buffer=existing.buf)
# when finished: every process calls shm.close(); exactly ONE calls shm.unlink()
```

(Illustrative; needs NumPy.) Forgetting `unlink()` leaks the segment until reboot on some platforms.

## 5. When a worker dies: `BrokenProcessPool`

```python
# Run: broken_pool.py
import os
from concurrent.futures import ProcessPoolExecutor
from concurrent.futures.process import BrokenProcessPool

def die():
    os._exit(1)                               # simulates a segfault / OOM-kill: no exception, the process just vanishes

if __name__ == "__main__":
    with ProcessPoolExecutor(max_workers=1) as pool:
        fut = pool.submit(die)
        try:
            fut.result()
        except BrokenProcessPool as e:
            print("worker died ->", type(e).__name__)
        try:
            pool.submit(len, "abc")
        except BrokenProcessPool:
            print("the pool is unusable afterwards: build a new one")
```

```text
worker died -> BrokenProcessPool
the pool is unusable afterwards: build a new one
```

In production, a worker killed by the OOM-killer or a native-extension crash takes down **all in-flight tasks**; wrap the pool in a supervisor that recreates it and decides what to retry (only idempotent work).

## 6. Do you actually need processes? Decision checklist

1. **Is it really CPU-bound?** Profile first. Most "slow" services are waiting, not computing, so use asyncio/threads.
2. **Can you vectorise** (NumPy/pandas/Polars) or call native code? Usually 10–100× faster than any parallelism of a Python loop.
3. **Does the heavy part release the GIL?** NumPy, many ML ops, compression, image libraries do, so a thread pool can scale with **no pickling**.
4. **Is each task large enough** (≥ tens of ms) to amortise pickling and IPC? If not, batch items per task (`chunksize`, or lists of items per call).
5. **Is the data small and picklable?** If not, keep data in files/shared memory and pass references.
6. Then use a process pool, sized to cores, created **once**, with an `initializer` for expensive setup.

Alternatives on the horizon or off to the side: **free-threaded builds** (threads in parallel, [note 1](01-threads-and-the-gil.md#4-free-threaded-python-pep-703)); **subinterpreters** (`concurrent.interpreters`, 3.14, with `InterpreterPoolExecutor`); native extensions in Rust/C++ (PyO3, pybind11) or Cython/Numba for hot loops.

## 7. AI and data-pipeline relevance

- **Corpus preprocessing**: tokenising, cleaning, de-duplicating, chunking documents is CPU-bound pure Python → `ProcessPoolExecutor` with **batches of documents per task**, writing shards to disk.
- **PyTorch `DataLoader(num_workers=N)`** uses worker **processes** to decode/augment data while the GPU trains. The same pickling/start-method rules apply (a lambda `collate_fn` fails under `spawn`).
- **Serving**: production inference servers run **several worker processes** (Gunicorn/Uvicorn workers, or one process per GPU). Each loads its **own copy of the model**, so memory = workers × model size; plan capacity accordingly. With `fork`, loading the model *before* forking shares pages copy-on-write.
- **CUDA + `fork`**: using the GPU in the parent and then forking gives *"Cannot re-initialize CUDA in forked subprocess"*; use `spawn`.
- **Calling an LLM API in parallel is not CPU-bound**: use asyncio or threads ([asyncio notes](../07-asyncio/03-async-http-retries-and-llm-calls.md)); processes only add overhead there.

## 8. Pitfalls

> [!WARNING]
> - **Missing `if __name__ == "__main__":`** on Windows/macOS: each worker re-imports the script and tries to start its own pool (`RuntimeError`, or a fork-bomb-like loop).
> - **Tiny tasks**: per-task pickling and IPC cost more than the work; batch them.
> - **Large arguments/results**: copied every call (and held in memory twice); use shared memory, memmap or files.
> - **Unpicklable callables/objects**: lambdas, nested functions, locks, sockets, DB connections, generators.
> - **Mutating a global in a worker and expecting the parent to see it**: each process has its own copy.
> - **Forking with threads, locks or CUDA live**: deadlocks and crashes.
> - **No error strategy for `BrokenProcessPool`**: one OOM-killed worker fails every pending task.
> - **Oversubscription**: a process pool of N workers each running a multithreaded BLAS (NumPy) = N × cores threads. Pin BLAS threads (`OMP_NUM_THREADS=1`) when using many processes.
> - **Using more workers than cores for CPU-bound work**: only adds context switching and memory.
> - **Creating a pool per request/function call**: pay process start-up repeatedly.

## 9. Interview Q&A

<details>
<summary><b>Q1.</b> How do you parallelise a CPU-bound Python function across cores?</summary>

`ProcessPoolExecutor` (or `multiprocessing.Pool`): each worker is a separate interpreter with its own GIL. Make the function top-level and picklable, send chunks big enough to amortise IPC, guard the entry point with `if __name__ == "__main__":`, size to the core count, reuse the pool.
</details>

<details>
<summary><b>Q2.</b> What's the difference between <code>fork</code> and <code>spawn</code>, and what bites people?</summary>

`fork` copies the parent (fast, inherits globals) but is unsafe with threads/locks/CUDA; `spawn` starts a fresh interpreter and re-imports the script (safe, slower, needs the `__main__` guard and picklable everything). Windows/macOS default to `spawn`, Linux to `fork` (forkserver from 3.14), so code can behave differently across platforms.
</details>

<details>
<summary><b>Q3.</b> Why do I get "Can't pickle local object" / "cannot pickle '_thread.lock'"?</summary>

Tasks, arguments and results are pickled to cross the process boundary. Functions are pickled by import path, so lambdas and nested functions fail; locks, sockets, files and DB connections aren't picklable at all. Define workers at module level and create resources inside the worker.
</details>

<details>
<summary><b>Q4.</b> How would you share a large NumPy array with many workers?</summary>

Put it in `multiprocessing.shared_memory` (or a `np.memmap` file) and pass the segment name, shape and dtype; each worker attaches a view with no copy. One process unlinks it when done. Alternatively, with `fork`, load before forking (copy-on-write).
</details>

<details>
<summary><b>Q5.</b> Processes or threads for a NumPy-heavy pipeline?</summary>

Measure first; NumPy releases the GIL in most kernels, so a thread pool often scales with no pickling. Use processes when the Python glue between NumPy calls dominates, or the work is pure Python.
</details>

<details>
<summary><b>Q6.</b> What is <code>BrokenProcessPool</code>?</summary>

Raised when a worker dies abnormally (segfault, OOM-kill, `os._exit`). The executor can't tell which task caused it, so all pending futures fail and the pool is unusable; recreate it and retry only idempotent work.
</details>

## 10. Predict the output

<details>
<summary><b>P1.</b> What happens on Windows?</summary>

```python
from concurrent.futures import ProcessPoolExecutor
def f(x): return x * 2
with ProcessPoolExecutor() as p:
    print(list(p.map(f, range(3))))
```

A `RuntimeError` about starting a new process before the current one has finished bootstrapping (no `__main__` guard). Under `spawn` each worker re-imports the file and runs the top-level `with` again. Wrapping the code in `if __name__ == "__main__":` fixes it.
</details>

<details>
<summary><b>P2.</b> What does this print?</summary>

```python
from concurrent.futures import ProcessPoolExecutor
counter = 0
def bump(_):
    global counter
    counter += 1
if __name__ == "__main__":
    with ProcessPoolExecutor(2) as p:
        list(p.map(bump, range(10)))
    print(counter)
```

`0`. Each worker incremented **its own copy** of `counter`; the parent's variable never changed.
</details>

<details>
<summary><b>P3.</b> Does this work?</summary>

```python
if __name__ == "__main__":
    with ProcessPoolExecutor() as p:
        print(list(p.map(lambda x: x + 1, range(3))))
```

No: pickling the lambda fails (the error surfaces when you consume `map`), as the function can't be sent by reference. Use a top-level `def` or `functools.partial` on one.
</details>

## Further reading

- Python docs: [`multiprocessing`](https://docs.python.org/3/library/multiprocessing.html) (contexts and start methods, shared memory), [`concurrent.futures.ProcessPoolExecutor`](https://docs.python.org/3/library/concurrent.futures.html#processpoolexecutor), [`pickle`](https://docs.python.org/3/library/pickle.html)

---
[↑ Back to section index](README.md)
