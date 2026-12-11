# Python: Threads, Processes & `concurrent.futures`

[← Back to Python](../README.md)

Read in order. Focus: **what the GIL does and doesn't do**, **how to share state safely**, **executor semantics (where exceptions go, why the queue is unbounded)**, and **when processes are the answer**. Parallel to the [Java concurrency notes](../../java/03-concurrency/README.md); the asyncio half is the [next section](../07-asyncio/README.md).

Code blocks start with `# Run: name.py` (standard library only). Output shown under a block is captured from a real run by [`tools/run-python-blocks.py --fill`](../../../tools/run-python-blocks.py); timing-dependent measurements are described in prose instead of printed.

| # | Note | You will learn |
|---|------|----------------|
| 1 | [Threads & the GIL](01-threads-and-the-gil.md) | the one-knife kitchen, I/O-bound vs CPU-bound, what the GIL releases and doesn't protect, the lost-update race, free-threaded Python (3.13/3.14), exceptions in threads |
| 2 | [Locks, queues & thread safety](02-locks-queues-and-thread-safety.md) | `Lock` vs `RLock`, `Event`/`Semaphore`/`Condition`/`Barrier`, producer/consumer with a bounded `Queue`, deadlock and how to avoid it, `threading.local`, a thread-safe checklist |
| 3 | [`concurrent.futures` executors](03-concurrent-futures-executors.md) | `submit`/`map`/`as_completed`/`wait`, **where exceptions go**, timeouts and cancellation reality, **bounded executor (back-pressure)**, starvation deadlock, sizing, Java ↔ Python table |
| 4 | [Multiprocessing & CPU-bound work](04-multiprocessing-and-cpu-bound.md) | `ProcessPoolExecutor`, pickling limits, `spawn` vs `fork` vs `forkserver`, shared memory, `BrokenProcessPool`, do-you-need-processes checklist, AI/data-pipeline uses |

## One-page decision guide

```mermaid
flowchart TD
    S["I need concurrency in Python"] --> Q1{"Is the time spent computing or waiting?"}
    Q1 -- "waiting (I/O)" --> Q2{"Hundreds+ of concurrent waits, async libraries available?"}
    Q2 -- yes --> AS["asyncio (next section)"]
    Q2 -- "no / blocking libraries" --> TP["ThreadPoolExecutor (bounded!)"]
    Q1 -- "computing" --> Q3{"Heavy part is NumPy/pandas/native and releases the GIL?"}
    Q3 -- yes --> TP2["threads may already scale"]
    Q3 -- "no: pure Python" --> PP["ProcessPoolExecutor: big chunks, picklable, __main__ guard"]
    TP --> SAFE["share nothing / Queue / Lock; always result() or exception()"]
    PP --> SAFE2["initializer for setup; handle BrokenProcessPool"]
```

## Revision checklist

- [ ] Explain the GIL: what it protects, when it's released, why `+=` is still unsafe, and what free-threading changes
- [ ] Choose threads vs processes vs asyncio for a given workload and justify it with CPU-bound vs I/O-bound
- [ ] Fix a race with a `Lock`; explain `Lock` vs `RLock`; spot a lock created per call
- [ ] Write bounded producer/consumer with a `Queue` and sentinels, and shut it down cleanly
- [ ] Reproduce and prevent a deadlock (lock ordering or timeouts)
- [ ] Say where an exception goes for `Thread`, `submit`, `map`; show the silent `submit` failure
- [ ] Explain why `result(timeout)` doesn't stop the task and what `cancel()` can/can't do
- [ ] Add back-pressure to an executor and explain why it's needed
- [ ] Explain a starvation deadlock and two fixes
- [ ] Explain `spawn` vs `fork`, the `__main__` guard, and what can't be pickled
- [ ] Share a big array across processes without copying it
