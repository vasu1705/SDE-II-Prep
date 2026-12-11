# Tasks, `gather`, `TaskGroup`, Cancellation, Timeouts & Back-Pressure

> **Level:** SDE-II · **Area:** Python · **Prereqs:** [asyncio mental model](01-asyncio-mental-model.md) · **Next:** [Async HTTP, retries & LLM calls](03-async-http-retries-and-llm-calls.md)

## TL;DR

- **Concurrency = tasks.** `asyncio.create_task(coro)` schedules a coroutine to run now; `gather` and `TaskGroup` create and wait for many.
- **Prefer `asyncio.TaskGroup` (3.11+)**: *structured concurrency*. All tasks live inside an `async with` block; if one fails, its **siblings are cancelled**, the block waits for them, and the failures arrive as an **`ExceptionGroup`** (handle with `except*`). Nothing is left running in the background.
- **`gather` differs**: the first exception **propagates immediately but the other awaitables keep running** (not cancelled); `return_exceptions=True` returns exceptions as values, in **input order**.
- **Cancellation is an exception**, `asyncio.CancelledError` (a `BaseException`), thrown into the task at its current `await`. `finally` blocks run. **Catch it only to clean up and then re-raise**; swallowing it makes the task un-cancellable.
- **Timeouts** = `async with asyncio.timeout(seconds)` (3.11+) or `asyncio.wait_for(...)`: both **cancel** the inner work and raise `TimeoutError`. They can't interrupt **blocking** code.
- **Back-pressure & limits:** `Semaphore` for "at most N in flight", a **bounded `Queue`** for producer/consumer; never `gather` 100,000 unthrottled calls.
- **Keep references to fire-and-forget tasks**; the loop only holds a weak reference, so an un-referenced task can be garbage-collected mid-flight.

## The analogy: a head waiter with a team

`TaskGroup` is a **head waiter with a team on a shift**: they hand out jobs, and the shift **doesn't end until everyone is done**. If one waiter drops a tray (exception), the head waiter **tells everyone else to stop** (cancel siblings), waits for them to put things down safely (cleanup), then reports **all incidents together** (`ExceptionGroup`). `gather` is **shouting jobs across the room**: if one fails you hear about it right away, but the others keep going unobserved.

## 1. `gather` vs `TaskGroup`: failure semantics

```python
# Run: gather_vs_taskgroup.py
import asyncio

finished = []

async def ok(name, delay):
    await asyncio.sleep(delay)
    finished.append(name)
    return name

async def fails(delay):
    await asyncio.sleep(delay)
    raise ValueError("boom")

async def with_gather():
    finished.clear()
    try:
        await asyncio.gather(ok("slow", 0.15), fails(0.05))
    except ValueError as e:
        print("gather raised at once:", e)
    await asyncio.sleep(0.2)                      # give the sibling time to finish IF it was not cancelled
    print("gather: the sibling kept running ->", finished)

async def with_return_exceptions():
    results = await asyncio.gather(ok("a", 0.02), fails(0.01), ok("c", 0.01), return_exceptions=True)
    print("return_exceptions=True, input order kept:", results)

async def with_taskgroup():
    finished.clear()
    try:
        async with asyncio.TaskGroup() as tg:
            tg.create_task(ok("slow", 0.15))
            tg.create_task(fails(0.05))
    except* ValueError as eg:                     # except* matches inside an ExceptionGroup
        print("TaskGroup raised an ExceptionGroup:", [str(e) for e in eg.exceptions])
    await asyncio.sleep(0.2)
    print("TaskGroup: the sibling was cancelled ->", finished)

async def main():
    await with_gather()
    await with_return_exceptions()
    await with_taskgroup()

asyncio.run(main())
```

```text
gather raised at once: boom
gather: the sibling kept running -> ['slow']
return_exceptions=True, input order kept: ['a', ValueError('boom'), 'c']
TaskGroup raised an ExceptionGroup: ['boom']
TaskGroup: the sibling was cancelled -> []
```

| | `gather(*aws)` | `TaskGroup` | `wait(tasks, return_when=...)` | `as_completed(aws)` |
|---|---|---|---|---|
| shape | one call returning a list | `async with` block you add tasks to | sets `(done, pending)` | iterator in completion order |
| result order | input order | you hold the `Task`s | n/a | completion order |
| on first failure | raises that error; **others keep running** | **cancels siblings**, waits, raises `ExceptionGroup` | depends on `return_when` | you handle each item |
| leaves orphans | **yes**, if you give up | **no** (structured) | possible | possible |
| use for | quick fan-out, tolerate partial failure with `return_exceptions=True` | **default for new code**: "all or nothing" fan-out | "first completed wins", timeouts on a batch | stream results as they arrive |

To get **partial results with a TaskGroup**, catch inside each task and return a result/error value, so one failure doesn't cancel the rest:

```python
async def safe(coro):
    try:
        return ("ok", await coro)
    except Exception as e:                        # NOT BaseException: let CancelledError through
        return ("error", e)
```

`except*` rules: `except* ValueError as eg` receives an `ExceptionGroup` holding only the matching errors, and any unmatched ones continue to propagate. A single failure still arrives wrapped in a group. (`except*` and `ExceptionGroup` are 3.11+.)

## 2. Cancellation

`task.cancel()` asks the task to stop by raising **`CancelledError`** inside it at its current `await`. It is **cooperative**: the task decides how to react, and a task that never awaits can't be cancelled.

```python
# Run: cancellation.py
import asyncio

async def worker(log):
    try:
        log.append("started")
        await asyncio.sleep(10)
        log.append("never reached")
    except asyncio.CancelledError:
        log.append("cancelled: cleaning up")
        raise                                     # ALWAYS re-raise after cleanup
    finally:
        log.append("finally ran")

async def swallower():
    try:
        await asyncio.sleep(10)
    except asyncio.CancelledError:
        print("  swallower caught CancelledError and carried on (BUG)")
    return "I refuse to die"

async def main():
    log = []
    task = asyncio.create_task(worker(log))
    await asyncio.sleep(0.05)
    task.cancel()
    try:
        await task
    except asyncio.CancelledError:
        print("await task raised CancelledError; task.cancelled() =", task.cancelled())
    print(log)

    t2 = asyncio.create_task(swallower())
    await asyncio.sleep(0.05)
    t2.cancel()
    print("swallower result:", await t2, "| cancelled?", t2.cancelled())

asyncio.run(main())
```

```text
await task raised CancelledError; task.cancelled() = True
['started', 'cancelled: cleaning up', 'finally ran']
  swallower caught CancelledError and carried on (BUG)
swallower result: I refuse to die | cancelled? False
```

Rules for cancellation:

- `CancelledError` derives from **`BaseException`** (3.8+), so `except Exception` does **not** catch it (good). A bare `except:` or `except BaseException:` **does**: avoid them, or re-raise.
- **Clean up in `finally`** (or `async with`); you may `await` in cleanup, but keep it short, since a second cancel can interrupt it.
- **Re-raise** after handling. Swallowing breaks `TaskGroup`, `timeout`, and shutdown, because they rely on cancellation propagating.
- `await asyncio.shield(coro)` protects the **inner** work from being cancelled by the outer task being cancelled (use sparingly: e.g. committing a transaction); the outer `await` still raises.
- Cancelling a task awaiting **`asyncio.to_thread`** cancels the *wait*, not the thread: the thread runs on.
- Cancel + wait for the result in shutdown code: `task.cancel(); await asyncio.gather(task, return_exceptions=True)`.

## 3. Timeouts and deadlines

```python
# Run: timeouts.py
import asyncio

async def slow(log):
    try:
        await asyncio.sleep(1)
    finally:
        log.append("slow(): cleanup ran")          # a timeout CANCELS the inner work, so finally blocks run

async def main():
    log = []
    try:
        async with asyncio.timeout(0.05):
            await slow(log)
    except TimeoutError:
        print("asyncio.timeout -> TimeoutError;", log)

    log.clear()
    try:
        await asyncio.wait_for(slow(log), timeout=0.05)
    except TimeoutError:
        print("wait_for        -> TimeoutError;", log)

    try:                                           # ONE budget shared by several steps
        async with asyncio.timeout(0.1) as cm:
            await asyncio.sleep(0.04)
            await asyncio.sleep(0.04)
            await asyncio.sleep(0.04)              # the SUM exceeds 0.1 s
    except TimeoutError:
        print("one budget over three steps expired; cm.expired() =", cm.expired())

asyncio.run(main())
```

```text
asyncio.timeout -> TimeoutError; ['slow(): cleanup ran']
wait_for        -> TimeoutError; ['slow(): cleanup ran']
one budget over three steps expired; cm.expired() = True
```

- Use **`asyncio.timeout`** for a **deadline over a block** (several awaits share one budget); `wait_for` for a single awaitable. `asyncio.timeout_at(loop_time)` takes an absolute deadline, and `cm.reschedule(...)` moves it.
- A timeout is delivered **as cancellation**, then converted to `TimeoutError` at the block boundary. Code that swallows `CancelledError` defeats timeouts.
- **Put timeouts on every external call** (network, DB, LLM): a missing timeout is how one hung dependency freezes a service. Prefer client-level timeouts (connect/read/write) *and* an overall deadline per request.
- Timeouts **can't interrupt blocking code**: `time.sleep` or a CPU loop inside the block runs to completion first.

## 4. Limiting concurrency: `Semaphore`

`gather(*(call(x) for x in million_items))` starts a million tasks at once. Cap what's *in flight*:

```python
# Run: bounded_concurrency.py
import asyncio

async def main():
    sem = asyncio.Semaphore(3)                     # at most 3 calls in flight
    in_flight = peak = 0

    async def call(i):
        nonlocal in_flight, peak
        async with sem:                            # waits here when 3 are already running
            in_flight += 1
            peak = max(peak, in_flight)
            await asyncio.sleep(0.02)              # the "API call"
            in_flight -= 1
            return i * i

    results = await asyncio.gather(*(call(i) for i in range(10)))
    print("results keep input order:", results)
    print("peak concurrent calls:", peak)

asyncio.run(main())
```

```text
results keep input order: [0, 1, 4, 9, 16, 25, 36, 49, 64, 81]
peak concurrent calls: 3
```

This is the standard shape for **"call an API N times without exceeding a concurrency or rate limit"**, including LLM batches ([note 3](03-async-http-retries-and-llm-calls.md)). The semaphore limits *concurrency*; a **rate limit** (requests per second) additionally needs a token bucket (e.g. `aiolimiter`) or a paced loop. For very large inputs, don't even create all the tasks up front: use a **fixed number of workers pulling from a queue** (next section).

## 5. Producer/consumer with `asyncio.Queue`

```python
# Run: async_queue_workers.py
import asyncio

async def main():
    queue = asyncio.Queue(maxsize=2)               # bounded: put() awaits when full -> back-pressure on the producer
    results = []

    async def producer():
        for i in range(6):
            await queue.put(i)

    async def worker():
        while True:
            item = await queue.get()
            try:
                await asyncio.sleep(0.01)          # process it
                results.append(item * 10)
            finally:
                queue.task_done()                  # always, or queue.join() hangs

    workers = [asyncio.create_task(worker()) for _ in range(3)]    # a FIXED pool of workers
    await producer()
    await queue.join()                             # wait until every item put() has been processed
    for w in workers:
        w.cancel()                                 # workers loop forever; stop them
    await asyncio.gather(*workers, return_exceptions=True)
    print(sorted(results))

asyncio.run(main())
```

```text
[0, 10, 20, 30, 40, 50]
```

Notes: `Queue.join()` + `task_done()` replaces sentinels; on 3.13+ `Queue.shutdown()` offers a built-in way to end consumers. A worker that raises kills only itself: catch per item so one bad message doesn't shrink your pool. Same pattern as the [`queue.Queue` thread version](../06-threads-and-processes/02-locks-queues-and-thread-safety.md#3-queuequeue-producerconsumer), but `put`/`get` are awaitable.

## 6. Synchronisation primitives (all single-loop, not thread safe)

| Primitive | Purpose |
|---|---|
| `asyncio.Lock` | mutual exclusion across `await`s (`async with lock`) |
| `asyncio.Semaphore(n)` / `BoundedSemaphore` | limit concurrency |
| `asyncio.Event` | one task waits (`await event.wait()`) until another `set()`s |
| `asyncio.Condition` | wait for a predicate over shared state |
| `asyncio.Queue` / `PriorityQueue` / `LifoQueue` | hand work between tasks, with `maxsize` back-pressure |
| `asyncio.Barrier` (3.11+) | N tasks meet before proceeding |

## 7. Task lifecycle hygiene

```python
import asyncio

background_tasks = set()

def spawn(coro):
    """Fire-and-forget WITHOUT losing the task or its exception."""
    task = asyncio.create_task(coro)
    background_tasks.add(task)                     # strong reference: the loop itself only keeps a weak one
    task.add_done_callback(background_tasks.discard)
    task.add_done_callback(_log_failure)
    return task

def _log_failure(task):
    if not task.cancelled() and task.exception():  # reading .exception() marks it retrieved
        print("background task failed:", repr(task.exception()))
```

- A task nobody keeps a reference to can be **garbage-collected before it finishes**, so work vanishes mysteriously.
- An unobserved failing task logs **"Task exception was never retrieved"** at garbage collection: the async twin of the silent `submit` failure in the thread-pool note.
- Prefer a **`TaskGroup`** (it owns its tasks) over hand-rolled background sets whenever the lifetime fits a block; use `spawn`-style sets only for genuinely detached work, and cancel + gather them on shutdown.

## 8. `contextvars`: request-scoped data that follows tasks

```python
# Run: contextvars_tasks.py
import asyncio, contextvars

request_id = contextvars.ContextVar("request_id", default="-")

async def handler(rid):
    request_id.set(rid)                            # visible only inside THIS task's context
    await asyncio.sleep(0.01)                      # other tasks run; our value is untouched
    return f"{rid} sees {request_id.get()}"

async def main():
    print(await asyncio.gather(handler("req-1"), handler("req-2")))
    print("outer context unchanged:", request_id.get())

asyncio.run(main())
```

```text
['req-1 sees req-1', 'req-2 sees req-2']
outer context unchanged: -
```

Each task runs in a **copy** of the context taken when the task is created; `to_thread` copies it into the worker thread too. This is how request IDs, trace IDs, the current user and logging fields travel through async code, where `threading.local` can't (many tasks share one thread).

## 9. Pitfalls

> [!WARNING]
> - **Swallowing `CancelledError`** (bare `except:`, `except BaseException`, or catching and not re-raising): tasks refuse to cancel; timeouts and `TaskGroup` misbehave; shutdown hangs.
> - **Unreferenced `create_task`**: task may be garbage-collected mid-run; failures only surface as "never retrieved".
> - **`gather` without `return_exceptions`** and then abandoning the siblings: they run on, unobserved; consider `TaskGroup`.
> - **Unbounded fan-out**: `gather` over a huge list overwhelms memory, the remote API and the loop; use a semaphore or worker queue.
> - **`except Exception` around a `TaskGroup`** misses nothing but hides that you received an `ExceptionGroup`: use `except*`.
> - **Using `asyncio.timeout` around blocking code**: it can't fire until the blocking call returns.
> - **Awaiting inside a `finally` during cancellation** without protection: a second cancel may cut the cleanup short; use `asyncio.shield` for must-finish cleanup.
> - **Sharing an `asyncio.Queue`/`Lock` between threads or loops.**
> - **Forgetting `task_done()`** (hang on `join`) or **never cancelling worker loops** (hang at exit).
> - **Thinking `to_thread` cancellation stops the thread.**
> - **Setting a `ContextVar` in a parent after creating the child task** and expecting the child to see it (it got a copy at creation).

## 10. Interview Q&A

<details>
<summary><b>Q1.</b> <code>gather</code> vs <code>TaskGroup</code>?</summary>

`gather` returns results in input order; on the first exception it re-raises immediately but **doesn't cancel** the other awaitables (unless the `gather` itself is cancelled); `return_exceptions=True` returns exceptions as values. `TaskGroup` (3.11+) is structured: tasks are confined to the `async with` block, a failure **cancels the siblings**, the block waits for all of them, and errors are raised as an `ExceptionGroup`. Use `TaskGroup` for all-or-nothing work, `gather(return_exceptions=True)` for best-effort batches.
</details>

<details>
<summary><b>Q2.</b> How does cancellation work and what must you do to be a good citizen?</summary>

`task.cancel()` raises `CancelledError` at the task's current `await`. Clean up in `finally`/`async with`, and re-raise `CancelledError`; never swallow it. It's cooperative, so a task stuck in blocking code can't be cancelled.
</details>

<details>
<summary><b>Q3.</b> How do you implement a timeout, and what does it do to the inner task?</summary>

`async with asyncio.timeout(t):` (or `wait_for`). On expiry the inner work is **cancelled** (so its `finally` blocks run) and `TimeoutError` is raised. It doesn't help against blocking calls, and `to_thread` work keeps running.
</details>

<details>
<summary><b>Q4.</b> You must call an API 10,000 times with at most 20 in flight. How?</summary>

A `Semaphore(20)` around each call with `gather`/`TaskGroup`, or better 20 worker tasks pulling from a bounded `asyncio.Queue` so you never create 10,000 tasks at once. Add per-call timeouts, retries with backoff for transient errors, and a rate limiter if the API also limits requests per second.
</details>

<details>
<summary><b>Q5.</b> What is structured concurrency?</summary>

A discipline where the lifetime of concurrent tasks is bounded by a lexical scope: the scope can't exit until all its tasks finish, errors propagate to the scope, and failure cancels siblings. `TaskGroup` provides it, preventing leaked background tasks and lost exceptions.
</details>

<details>
<summary><b>Q6.</b> Why keep a reference to a task from <code>create_task</code>?</summary>

The event loop holds only a weak reference to tasks, so a task with no other references may be garbage-collected while pending, and its work disappears. Store it (a set with a done-callback to discard) or use a `TaskGroup`.
</details>

<details>
<summary><b>Q7.</b> How do you carry a request ID through async code?</summary>

`contextvars.ContextVar`: each task copies the current context at creation, so values set inside one request's task are invisible to others; unlike `threading.local`, it works when many tasks share one thread.
</details>

## 11. Predict the output

<details>
<summary><b>P1.</b> What is <code>finished</code> at the end?</summary>

```python
finished = []
async def ok():
    await asyncio.sleep(0.2); finished.append("ok")
async def bad():
    await asyncio.sleep(0.1); raise RuntimeError
async def main():
    try:
        await asyncio.gather(ok(), bad())
    except RuntimeError:
        pass
    await asyncio.sleep(0.3)
    print(finished)
```

`['ok']`: `gather` re-raised at 0.1 s but never cancelled `ok()`, which finished later. With a `TaskGroup` it would be `[]`.
</details>

<details>
<summary><b>P2.</b> Which exception type do you catch?</summary>

```python
async def boom():
    raise ValueError("x")
async def main():
    async with asyncio.TaskGroup() as tg:
        tg.create_task(boom())
```

The error escapes as an **`ExceptionGroup`** containing the `ValueError`; `except ValueError` does **not** match it, `except* ValueError` does.
</details>

<details>
<summary><b>P3.</b> Does this finish promptly?</summary>

```python
async def main():
    async with asyncio.timeout(0.1):
        time.sleep(2)
```

No: `time.sleep(2)` blocks the loop, so the timeout can't be processed until it returns after 2 seconds; then `TimeoutError` is raised. Timeouts only act at `await` points.
</details>

## Further reading

- Python docs: [`asyncio` tasks (TaskGroup, timeouts, cancellation)](https://docs.python.org/3/library/asyncio-task.html), [Queues](https://docs.python.org/3/library/asyncio-queue.html), [`contextvars`](https://docs.python.org/3/library/contextvars.html), [`ExceptionGroup`/`except*`](https://docs.python.org/3/tutorial/errors.html#raising-and-handling-multiple-unrelated-exceptions)

---
[↑ Back to section index](README.md)
