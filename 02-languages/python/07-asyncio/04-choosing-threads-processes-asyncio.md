# Choosing: Threads vs Processes vs `asyncio` (and Mixing Them)

> **Level:** SDE-II · **Area:** Python · **Prereqs:** [Threads & the GIL](../06-threads-and-processes/01-threads-and-the-gil.md), [executors](../06-threads-and-processes/03-concurrent-futures-executors.md), [multiprocessing](../06-threads-and-processes/04-multiprocessing-and-cpu-bound.md), [asyncio notes 1-3](01-asyncio-mental-model.md) · **Next section:** Python for AI / LLM engineering (planned)

## TL;DR

- Ask **one question first: is the time spent *waiting* or *computing*?** Waiting → `asyncio` (or threads). Computing → processes (or native/vectorised code).
- **`asyncio`** wins for **thousands of concurrent I/O waits** with async libraries: lowest memory per task, explicit yield points, first-class cancellation/timeouts. It needs an **async ecosystem** and discipline never to block the loop.
- **Threads** win when you must call **blocking libraries** (a sync DB driver, `requests`, a sync SDK) or you have a **handful** of concurrent calls. Simple, but OS-thread cost, GIL contention, and no cancellation.
- **Processes** win for **CPU-bound pure Python** (own GIL each). Cost: pickling, start-up, memory per worker.
- **Mix them deliberately**: asyncio as the orchestrator, `to_thread` for blocking calls, a process pool for CPU work. Don't mix them accidentally (a blocking call in a coroutine is the classic outage).
- Production Python servers use **all three layers**: several **worker processes** (Gunicorn/Uvicorn), each running one **event loop**, with a **thread pool** for blocking code.

## 1. The comparison

| | **`asyncio`** | **Threads** (`ThreadPoolExecutor`) | **Processes** (`ProcessPoolExecutor`) |
|---|---|---|---|
| unit of concurrency | task (coroutine on the loop) | OS thread | OS process |
| cost per unit | ~KBs, microseconds to create | ~MBs of stack, tens of µs | tens of MBs, 10s–100s of ms |
| practical scale | **10,000s** concurrent waits | 10s–100s | ≈ number of cores |
| CPU parallelism (GIL build) | **no** (one thread) | **no** (GIL) | **yes** |
| runs blocking code | **only via `to_thread`/executor** (else freezes everything) | **yes** (that's the point) | yes |
| switching | cooperative, only at `await` | pre-emptive, anywhere | pre-emptive, OS |
| data races | only across `await`s | **anywhere** (locks needed) | none by default (no shared memory) |
| sharing data | plain objects (same thread) | plain objects + locks | pickling / shared memory / IPC |
| cancellation | **yes, cooperative** (`CancelledError`, timeouts) | **no** (can't kill a thread) | terminate the process (heavy) |
| error propagation | at `await`, `ExceptionGroup` for TaskGroup | via `Future.result()` | via `Future.result()` (pickled) / `BrokenProcessPool` |
| debugging | async stack traces, debug mode | thread dumps, deadlocks | per-process logs, pickling errors |
| best for | many network calls, servers, streaming, websockets | blocking libraries, few concurrent calls | CPU-bound pure Python, isolation |
| worst for | CPU work, blocking-only libraries | tens of thousands of tasks, CPU work | tiny tasks, huge args, shared state |

## 2. Decision flow

```mermaid
flowchart TD
    S["Need to do many things / go faster"] --> Q0{"Profile: waiting or computing?"}
    Q0 -- "computing" --> V{"Can you vectorise / use native code (NumPy, Polars, Rust ext)?"}
    V -- yes --> VEC["do that first: often 10-100x"]
    V -- no --> CPU{"Heavy part releases the GIL?"}
    CPU -- "yes (NumPy, zlib, image libs)" --> TH1["thread pool"]
    CPU -- "no (pure Python)" --> PR["process pool: big chunks, picklable"]
    Q0 -- "waiting (I/O)" --> Q1{"Async library available for what you call?"}
    Q1 -- yes --> Q2{"How many concurrent calls?"}
    Q2 -- "dozens to thousands" --> AIO["asyncio + Semaphore + timeouts"]
    Q2 -- "a few" --> EITHER["either; match what the codebase already uses"]
    Q1 -- "no (blocking library)" --> TH2["thread pool (bounded) / asyncio + to_thread"]
    AIO --> MIX{"Also CPU or blocking steps?"}
    MIX -- "blocking" --> TT["to_thread / own ThreadPoolExecutor"]
    MIX -- "CPU-bound" --> RP["run_in_executor(ProcessPool)"]
```

## 3. Scenarios: what would you use?

| Scenario | Answer | Why |
|---|---|---|
| Fetch 1,000 URLs | **asyncio** + `httpx.AsyncClient` + `Semaphore(50)` + timeouts | pure waiting, many concurrent; a thread per URL is wasteful |
| Resize 10,000 images | **process pool** (or threads if Pillow/OpenCV release the GIL: measure) | CPU-bound; pass file paths, not image bytes |
| Call an LLM 5,000 times with a rate limit | **asyncio** + semaphore (+ token bucket) + retries; or the provider's **batch API** if not urgent | I/O-bound; limit concurrency/rate, not threads |
| Web API whose DB driver is synchronous | threads: a sync framework (Flask/Django WSGI) with several workers, or **async endpoints calling the driver via `to_thread`** | blocking driver releases the GIL while waiting |
| Parse large files, then upload results | processes for parsing, asyncio (or threads) for uploading, linked by a queue | CPU stage + I/O stage |
| Embed 1M documents (tokenise + call API) | process pool for tokenising/chunking, asyncio for API calls, bounded queue between them | mixed pipeline; the queue is the back-pressure |
| Periodic background job in a web app | a scheduler/worker **outside the request path** (Celery/RQ/arq, APScheduler, a cron job) | survives restarts, scales independently |
| Chat endpoint streaming tokens | **asyncio** async generator → SSE/WebSocket | long-lived connections, many at once |
| 10,000 idle WebSocket connections | **asyncio** | threads would need 10,000 stacks |
| Shared in-memory counter across requests | in one process: a lock/atomic; **across worker processes: Redis/DB** | processes don't share memory |
| A flaky C library that sometimes segfaults | run it in a **subprocess/process pool** | isolation; a crash kills the worker, not the server |

## 4. Mixing them on purpose: a hybrid pipeline

I/O on the event loop, CPU in a process pool, a blocking library in a thread:

```python
# Run: hybrid_pipeline.py
import asyncio
from concurrent.futures import ProcessPoolExecutor

def cpu_score(text):                                   # CPU-bound pure Python; top level so it can be pickled
    return sum(ord(c) * i for i, c in enumerate(text * 2000)) % 9973

def blocking_save(i, score):                           # stands in for a sync DB / file / SDK call
    return f"saved doc {i} with score {score}"

async def fetch(i):                                    # stands in for an async HTTP call
    await asyncio.sleep(0.01)
    return f"document number {i}"

async def pipeline(i, sem, pool):
    async with sem:
        text = await fetch(i)                                              # 1) I/O  -> stays on the event loop
    loop = asyncio.get_running_loop()
    score = await loop.run_in_executor(pool, cpu_score, text)              # 2) CPU  -> process pool (own GIL)
    return await asyncio.to_thread(blocking_save, i, score)                # 3) sync -> worker thread

async def main():
    sem = asyncio.Semaphore(4)
    with ProcessPoolExecutor(max_workers=2) as pool:
        results = await asyncio.gather(*(pipeline(i, sem, pool) for i in range(5)))
    print("\n".join(results))

if __name__ == "__main__":                             # required: the process pool uses spawn on Windows/macOS
    asyncio.run(main())
```

```text
saved doc 0 with score 1157
saved doc 1 with score 8227
saved doc 2 with score 5324
saved doc 3 with score 2421
saved doc 4 with score 9491
```

Rules for hybrids: **never block the loop**; only **picklable** data crosses into the process pool; give each pool its **own size and purpose** (bulkheads); cancelling the awaiting task doesn't stop the work already running in a thread or process; and pass *references* (ids, paths), not large payloads.

## 5. How real servers combine them

```mermaid
flowchart LR
    LB["load balancer"] --> W1["worker process 1: event loop + thread pool"]
    LB --> W2["worker process 2: event loop + thread pool"]
    LB --> W3["worker process N: event loop + thread pool"]
    W1 --> DB[("DB / Redis / queue")]
    W2 --> DB
    W3 --> DB
```

- **Processes** (`gunicorn -k uvicorn.workers.UvicornWorker -w N`, or several containers): use all cores, isolate crashes. **Each has its own memory**, its own caches, its own model copy; shared state lives in Redis/DB.
- **One event loop per process** handles thousands of connections.
- **FastAPI/Starlette**: an `async def` endpoint runs **on the loop** (so it must not block); a plain `def` endpoint runs in a **framework-managed thread pool** (AnyIO's worker threads, with a limit around 40 by default), which is why a blocking driver is fine in `def` and a bug in `async def`.
- **Django**: classic sync views under WSGI/ASGI use threads; async views run on the loop; the ORM is sync (wrapped with `sync_to_async`).
- **Celery / RQ / arq**: **separate worker processes** for background work so it survives deploys and scales independently of the web tier.
- **In-process caches and counters are per worker**: with 4 workers you have 4 caches and 4 rate-limit buckets (see [production wrappers](../02-decorators-and-wrappers/04-production-wrappers.md)).

## 6. Java ↔ Python mapping

| Java | Python closest equivalent | Honest difference |
|---|---|---|
| platform threads, `ExecutorService` | `threading`, `ThreadPoolExecutor` | Python threads don't run Python code in parallel (GIL) |
| **virtual threads** | **`asyncio`** (cheap concurrency for I/O) | virtual threads let you keep **blocking-style** code; asyncio needs `async`/`await` ("coloured" functions) and async libraries |
| `CompletableFuture` chains | `await`, `gather`, `TaskGroup` | sequential-looking code instead of `thenApply` chains |
| `ForkJoinPool` / parallel streams (CPU) | `ProcessPoolExecutor` / `multiprocessing` | pickling and process cost; no shared heap |
| `StructuredTaskScope` (preview) | **`asyncio.TaskGroup`** | Python's is stable since 3.11 |
| `synchronized`, `ReentrantLock` | `Lock`, `RLock` (`asyncio.Lock` for tasks) | no monitor keyword; always `with lock:` |
| `AtomicInteger`, `volatile` | none: use a `Lock`, or confine state | `+=` isn't atomic |
| `BlockingQueue`, `Semaphore` | `queue.Queue`, `Semaphore` / `asyncio.Queue`, `asyncio.Semaphore` | same ideas |
| `Thread.interrupt()` | `asyncio` cancellation; for threads: cooperative `Event` | can't interrupt a thread |
| rejection policy / bounded pool queue | none built in: add a semaphore or bounded queue | executor queues are unbounded |
| `ScheduledExecutorService` | `asyncio` `call_later`, APScheduler, Celery beat, cron | no built-in scheduled executor |

## 7. Red flags to call out in a code review

1. `time.sleep`, `requests.*`, a sync DB/SDK call, or a long loop **inside `async def`**.
2. `for x in xs: await f(x)` when `f` calls could run concurrently.
3. `asyncio.create_task(...)` result not stored; or `submit(...)` future ignored (silent failures in both worlds).
4. No timeout on a network call; no cap on concurrency; unbounded `gather`/executor queue.
5. A **shared mutable global** touched by threads without a lock; check-then-act across an `await`.
6. A `ProcessPoolExecutor` without the `__main__` guard, or lambdas/locks/connections sent to workers.
7. Retries at several layers, or retries of non-idempotent work.
8. Swallowing `CancelledError` (bare `except:`); `except Exception: pass` around a `TaskGroup` or `gather`.
9. A new client/pool created per request.
10. Per-process state (cache, rate limiter, "singleton") assumed to be global across workers.

## 8. Interview Q&A

<details>
<summary><b>Q1.</b> I have a service that calls three slow REST APIs per request. How do you make it faster?</summary>

It's I/O-bound: issue the three calls **concurrently**: `asyncio` with an async client and `gather`/`TaskGroup` (latency becomes the slowest call rather than the sum), each with a timeout and limited retries, plus a shared client with connection pooling. If the stack is synchronous, a small thread pool achieves the same overlap.
</details>

<details>
<summary><b>Q2.</b> When would you choose threads over asyncio?</summary>

When the libraries are blocking and there's no async equivalent, when concurrency is modest, or when the codebase is synchronous and a rewrite isn't justified. Threads let blocking code overlap because the GIL is released during I/O. At very high connection counts or when you need clean cancellation/timeouts, asyncio is better.
</details>

<details>
<summary><b>Q3.</b> Your async API suddenly stalls under load although CPU is low. Why, and how do you find it?</summary>

Probably a blocking call on the event loop (sync driver, `requests`, `time.sleep`, big JSON/CPU work), which freezes all tasks. Run in debug mode (slow-callback warnings), measure loop lag, check `py-spy dump`, and move the call to `to_thread`/an async library; also check the default thread pool isn't exhausted and downstream timeouts exist.
</details>

<details>
<summary><b>Q4.</b> How would you scale a Python web service across cores?</summary>

Run multiple worker processes (Gunicorn/Uvicorn workers or several containers), each with its own event loop (or threads for sync apps); keep shared state in Redis/DB, not in process memory; size workers to cores and memory (each loads its own copies); put CPU-heavy or long jobs in a separate worker tier (Celery/queue).
</details>

<details>
<summary><b>Q5.</b> Compare Python's asyncio with Java's virtual threads.</summary>

Both give cheap, massive I/O concurrency. Virtual threads keep ordinary blocking code and run on multiple cores; asyncio is single-threaded cooperative, needs `async`/`await` and async libraries, but gives explicit yield points, easy cancellation and timeouts, and no data races between awaits. In asyncio CPU-bound work blocks everything; with virtual threads it only occupies a carrier thread.
</details>

<details>
<summary><b>Q6.</b> How do you run CPU-bound work from an async service without blocking it?</summary>

`await loop.run_in_executor(process_pool, fn, arg)` with a long-lived `ProcessPoolExecutor` (top-level function, picklable data), or offload to a separate worker service/queue. A thread pool only helps if the work releases the GIL.
</details>

<details>
<summary><b>Q7.</b> What happens to concurrency state when you run 4 Gunicorn workers?</summary>

Four independent processes: in-memory caches, counters, locks and rate limiters are **per process**, not global; models are loaded four times. Use Redis/DB (or the gateway) for anything that must be shared, and design endpoints to be stateless.
</details>

## 9. Predict the output

<details>
<summary><b>P1.</b> How long does this take?</summary>

```python
async def main():
    await asyncio.gather(*(asyncio.to_thread(time.sleep, 1) for _ in range(3)))
```

About **1 second**: the three blocking sleeps run in three worker threads and overlap.
</details>

<details>
<summary><b>P2.</b> How long does this take?</summary>

```python
async def main():
    await asyncio.gather(*(asyncio.sleep(0) for _ in range(3)), time.sleep(2) or asyncio.sleep(0))
```

About **2 seconds**, all spent **before** `gather` even starts: the argument `time.sleep(2)` is evaluated eagerly in the event loop thread, blocking it. A common way to freeze a loop without writing `time.sleep` inside a coroutine body.
</details>

<details>
<summary><b>P3.</b> Which uses more cores?</summary>

```python
def work(): return sum(i * i for i in range(10_000_000))
# A: asyncio.gather(*(asyncio.to_thread(work) for _ in range(4)))
# B: ProcessPoolExecutor(4).map(work, ...)
```

On a standard GIL build **B**. In A all four threads compete for the GIL, using roughly one core in total. On a free-threaded build A would also use several cores.
</details>

## Further reading

- Python docs: [`asyncio` event loop executors](https://docs.python.org/3/library/asyncio-eventloop.html#executing-code-in-thread-or-process-pools); [FastAPI: concurrency and `async`/`await`](https://fastapi.tiangolo.com/async/); Java comparison: [virtual threads](../../java/03-concurrency/05-virtual-threads.md), [choosing the right async tool](../../java/01-java-basics/09-choosing-the-right-tool.md#5-concurrency-which-async-tool)

---
[↑ Back to section index](README.md)
