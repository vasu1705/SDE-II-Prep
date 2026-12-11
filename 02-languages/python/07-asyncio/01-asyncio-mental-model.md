# `asyncio` Mental Model: Event Loop, Coroutines, Tasks & the Blocking Trap

> **Level:** SDE-II · **Area:** Python · **Prereqs:** [Generators/decorators basics](../02-decorators-and-wrappers/01-closures-and-decorator-basics.md), [threads & the GIL](../06-threads-and-processes/01-threads-and-the-gil.md) · **Next:** [Tasks, `TaskGroup`, cancellation & timeouts](02-tasks-taskgroup-cancellation-timeouts.md)

## TL;DR

- `asyncio` is **cooperative multitasking on one thread**. An **event loop** runs many **coroutines**; each one runs until it hits an **`await` on something that isn't ready**, then hands control back so another can run. Tasks switch **only at `await`** points.
- It scales **I/O-bound** work (thousands of sockets) cheaply: a waiting coroutine costs a small object, not an OS thread. It does **nothing** for CPU-bound code.
- Calling an `async def` function **doesn't run it**; it returns a **coroutine object**. You run it by `await`ing it, wrapping it in a **Task** (`create_task`), or via `asyncio.run`.
- **`await x` alone is sequential.** Concurrency comes from **tasks**: `create_task`, `gather`, `TaskGroup` (next note).
- **The cardinal sin: blocking the loop.** One `time.sleep`, `requests.get`, heavy loop or sync DB call inside a coroutine **freezes every other task**. Offload with `asyncio.to_thread` / an executor.
- Single thread ≠ no races: any `await` between a check and an update is a point where another task can change the state.
- The async ecosystem is **colour-split**: async code needs **async libraries** (`httpx`, `asyncpg`, `aiofiles`, async SDK clients) or a thread hop.

## The analogy: one waiter, many tables

A single **waiter** (the event loop) serves many **tables** (coroutines). They take table 1's order, and instead of standing at the kitchen window until it's ready, they **go to table 2**, and so on; when the kitchen rings the bell (I/O ready), they come back to table 1. One waiter can look after dozens of tables because most of the time **tables are waiting**, not asking.

Now one customer asks the waiter to **cut a huge cake** (a CPU loop or `time.sleep`) at the counter. While they do that, **every other table is ignored**. That's blocking the event loop. The fix: hand the cake to **a pastry chef in the back** (`to_thread` / process pool).

## 1. The vocabulary

| Thing | What it is | Create it with | Run it by |
|---|---|---|---|
| **coroutine function** | `async def f(): ...` | `async def` | n/a |
| **coroutine object** | what calling `f()` returns; a paused function, **not running** | `f()` | `await`, `create_task`, `asyncio.run` |
| **Task** | a coroutine **scheduled on the loop** to run concurrently; a `Future` subclass | `asyncio.create_task(coro)` | runs by itself, soon |
| **Future** | a placeholder for a result that will arrive later (low-level; you rarely create one) | `loop.create_future()` | `await future` |
| **event loop** | the scheduler: ready queue + timers + OS I/O selector | `asyncio.run(main())` | n/a |
| **awaitable** | anything you can `await`: coroutine, Task, Future (or an object with `__await__`) | | |

```mermaid
flowchart LR
    subgraph Loop["event loop (one thread)"]
        R["ready queue"] --> RUN["run a task until its next await"]
        RUN --> T["timers (sleep)"]
        RUN --> IO["I/O selector (epoll / kqueue / IOCP)"]
        T --> R
        IO --> R
    end
    C["coroutines wrapped as Tasks"] --> R
```

How it turns: the loop takes a ready task and runs it **until it awaits something that isn't done**. The task yields back; the loop registers interest (a timer, a socket becoming readable) and picks the next ready task. When the timer fires or the socket is ready, the waiting task is moved back to the ready queue. Python's default loop is selector-based on Linux/macOS and **Proactor/IOCP on Windows**; `uvloop` (third party) is a faster drop-in on Unix.

## 2. Sequential vs concurrent

```python
# Run: coroutine_basics.py
import asyncio, time

async def fetch(name, delay):
    await asyncio.sleep(delay)              # a NON-BLOCKING wait: control returns to the loop
    return f"{name} done"

async def main():
    coro = fetch("a", 0.1)
    print("calling an async function returns:", type(coro).__name__, "(nothing has run yet)")
    print("awaiting it runs it:", await coro)

    start = time.perf_counter()
    for name in "xyz":                      # SEQUENTIAL: each await finishes before the next begins
        await fetch(name, 0.1)
    sequential = time.perf_counter() - start

    start = time.perf_counter()
    await asyncio.gather(*(fetch(n, 0.1) for n in "xyz"))     # CONCURRENT: all three wait at the same time
    concurrent = time.perf_counter() - start

    print("sequential took about 0.3 s:", sequential >= 0.28)
    print("gather took about 0.1 s (under 0.2 s):", concurrent < 0.2)

asyncio.run(main())                         # creates the loop, runs main(), closes the loop
```

```text
calling an async function returns: coroutine (nothing has run yet)
awaiting it runs it: a done
sequential took about 0.3 s: True
gather took about 0.1 s (under 0.2 s): True
```

**`await` means "suspend me until this finishes", not "start this in the background".** To run things at the same time you must hand the loop several tasks at once.

## 3. Forgetting `await`

```python
# Run: forgot_await.py
import asyncio, gc, warnings

async def work():
    return 42

async def main():
    with warnings.catch_warnings(record=True) as caught:
        warnings.simplefilter("always")
        work()                              # BUG: creates a coroutine object, never runs it
        gc.collect()
    print(caught[0].category.__name__, "->", caught[0].message)

    value = work()                          # a related bug: using the coroutine as if it were the result
    print("is it 42?", value == 42, "| what it is:", type(value).__name__)
    value.close()                           # tidy up so no warning is emitted

asyncio.run(main())
```

```text
RuntimeWarning -> coroutine 'work' was never awaited
is it 42? False | what it is: coroutine
```

Symptoms: **`RuntimeWarning: coroutine 'x' was never awaited`**, work that silently doesn't happen, or "`'coroutine' object is not subscriptable`" when you index what you thought was a result. Linters (`ruff`'s async rules, `mypy`, `pyright`) catch many of these.

## 4. Tasks switch only at `await`

Two tasks, each yielding after every step (`await asyncio.sleep(0)` means "let others run, then resume me"):

```python
# Run: loop_interleaving.py
import asyncio

async def worker(name, steps):
    for i in range(1, steps + 1):
        print(f"{name}{i}", end=" ")
        await asyncio.sleep(0)              # yield control to the loop

async def main():
    await asyncio.gather(worker("A", 3), worker("B", 3))
    print()

asyncio.run(main())
```

```text
A1 B1 A2 B2 A3 B3 
```

Without the `await` in the loop, `A` would print `A1 A2 A3` and only then would `B` start: **a coroutine that never awaits never yields**, and runs to completion while everyone else waits.

## 5. The blocking trap

A coroutine that calls blocking code stalls the entire loop (every task, every connection, every timeout). The experiment: a heartbeat task ticks every 50 ms while a 300 ms "job" runs three different ways.

```python
# Run: blocking_the_loop.py
import asyncio, time

async def measure(label, work):
    ticks = 0

    async def heartbeat():
        nonlocal ticks
        while True:
            ticks += 1
            await asyncio.sleep(0.05)

    hb = asyncio.create_task(heartbeat())
    await asyncio.sleep(0)                  # let the heartbeat run its first tick
    await work()                            # the ~0.3 s "job"
    hb.cancel()
    verdict = "1 -> loop was FROZEN" if ticks == 1 else (">= 4 -> loop stayed responsive" if ticks >= 4 else str(ticks))
    print(f"{label:<38} heartbeat ticks: {verdict}")

async def blocking():
    time.sleep(0.3)                         # BLOCKS the whole event loop

async def cooperative():
    await asyncio.sleep(0.3)                # yields to the loop while waiting

async def offloaded():
    await asyncio.to_thread(time.sleep, 0.3)    # runs in a worker thread; the loop stays free

async def main():
    await measure("time.sleep inside a coroutine", blocking)
    await measure("await asyncio.sleep", cooperative)
    await measure("await asyncio.to_thread(time.sleep)", offloaded)

asyncio.run(main())
```

```text
time.sleep inside a coroutine          heartbeat ticks: 1 -> loop was FROZEN
await asyncio.sleep                    heartbeat ticks: >= 4 -> loop stayed responsive
await asyncio.to_thread(time.sleep)    heartbeat ticks: >= 4 -> loop stayed responsive
```

What counts as blocking (and the async-friendly alternative):

| Blocking call in a coroutine | Do this instead |
|---|---|
| `time.sleep(n)` | `await asyncio.sleep(n)` |
| `requests.get(...)`, `urllib` | `httpx.AsyncClient`, `aiohttp`, or `await asyncio.to_thread(requests.get, ...)` |
| sync DB driver (`psycopg2`, `sqlite3`) | `asyncpg`/`psycopg` async, SQLAlchemy async, or `to_thread` |
| file I/O in a hot path | `aiofiles` or `to_thread` (small files are usually fine) |
| `subprocess.run` | `asyncio.create_subprocess_exec` |
| CPU-heavy loop, `json.loads` of huge payloads, regex backtracking, model inference | `loop.run_in_executor(ProcessPoolExecutor, ...)`, `to_thread` if it releases the GIL, or a separate service |
| sync SDK client (an LLM SDK's sync client) | its **async** client (`AsyncAnthropic`, etc.) |

Detect it: run with **debug mode** (`asyncio.run(main(), debug=True)` or `PYTHONASYNCIODEBUG=1`), which logs *"Executing <Task ...> took 0.300 seconds"* for any step that holds the loop longer than 100 ms (`loop.slow_callback_duration`), and warns about never-awaited coroutines and cross-thread misuse.

## 6. One thread does not mean no races

Between two `await`s, no other task can run; **at** an `await`, any other task can. So a check followed by an `await` followed by an update is a race:

```python
# Run: async_race.py
import asyncio

balance = 100
lock = asyncio.Lock()

async def withdraw_unsafe(amount):
    global balance
    if balance >= amount:                   # check
        await asyncio.sleep(0)              # ANY await (a DB call, an HTTP call) lets another task run here
        balance -= amount                   # act on a stale check

async def withdraw_safe(amount):
    global balance
    async with lock:                        # asyncio.Lock: only one task inside at a time
        if balance >= amount:
            await asyncio.sleep(0)
            balance -= amount

async def main():
    global balance
    await asyncio.gather(withdraw_unsafe(80), withdraw_unsafe(80))
    print("unsafe balance:", balance)       # both passed the check -> overdrawn
    balance = 100
    await asyncio.gather(withdraw_safe(80), withdraw_safe(80))
    print("safe balance:  ", balance)

asyncio.run(main())
```

```text
unsafe balance: -60
safe balance:   20
```

Mnemonic: **an `await` is a yield point**. Keep invariants intact across `await`s, or guard them with `asyncio.Lock`. The upside: code *between* awaits is atomic with respect to other tasks, so most simple counters/dict updates need no lock at all. `asyncio.Lock` is **not** thread safe (it belongs to one loop).

## 7. Async iterators, generators and context managers

`async for` / `async with` are the awaitable versions of iteration and `with`: each step may suspend. They are the basis of **streaming responses** (HTTP bodies, LLM tokens) and **async resources** (connections, sessions).

```python
# Run: async_iteration.py
import asyncio
from contextlib import asynccontextmanager

async def ticker(n):                        # async generator: produces values over time
    for i in range(n):
        await asyncio.sleep(0.01)
        yield i

@asynccontextmanager
async def connection(name):                 # async setup and teardown (may await)
    print(f"open {name}")
    try:
        yield name
    finally:
        await asyncio.sleep(0)              # e.g. flush and close a socket
        print(f"close {name}")

async def main():
    async with connection("db") as conn:
        async for value in ticker(3):
            print(conn, "got", value)
    print([x async for x in ticker(3)])     # async comprehension

asyncio.run(main())
```

```text
open db
db got 0
db got 1
db got 2
close db
[0, 1, 2]
```

An **async generator must be closed** if you stop iterating early (`await gen.aclose()` or `contextlib.aclosing(gen)`), otherwise its `finally` blocks run late, at garbage collection. This matters for streams: leaving one half-read can keep a connection open.

## 8. Entry points and bridges

| Need | Use |
|---|---|
| run the program | `asyncio.run(main())` once, at the top; **not** inside an already-running loop (Jupyter, a web handler): there, just `await` |
| run blocking sync code from async | `await asyncio.to_thread(func, *args, **kwargs)` (copies `contextvars`) or `loop.run_in_executor(executor, func, *args)` |
| CPU-bound work from async | `loop.run_in_executor(ProcessPoolExecutor(), fn, arg)` |
| call async code from another **thread** | `asyncio.run_coroutine_threadsafe(coro, loop)` (returns a `concurrent.futures.Future`) |
| call a sync callback on the loop from another thread | `loop.call_soon_threadsafe(cb)` |
| call async from plain sync code | `asyncio.run(coro)` (creates a new loop) |

Details and demos of the bridges are in [note 3](03-async-http-retries-and-llm-calls.md).

## 9. Pitfalls

> [!WARNING]
> - **Blocking the loop** (`time.sleep`, `requests`, CPU loops, sync DB/SDK calls) in a coroutine: everything stalls; timeouts misfire; health checks fail.
> - **Forgetting `await`**: nothing runs; you get a coroutine object and a `RuntimeWarning`.
> - **Awaiting in a loop and expecting concurrency**: `for x in xs: await f(x)` is sequential.
> - **`asyncio.run()` inside a running loop** (Jupyter, FastAPI handler): `RuntimeError`; `await` instead.
> - **Check-then-act across an `await`**: races without threads.
> - **Using `threading.local` for request state**: use `contextvars`.
> - **Sharing asyncio objects across threads/loops** (`Lock`, `Queue`, `Event` aren't thread safe); cross threads with `call_soon_threadsafe` / `run_coroutine_threadsafe`.
> - **Un-closed async generators / clients / sessions**: leaked connections; use `async with` / `aclosing`.
> - **Mixing a sync endpoint/library expecting an async one**: e.g. calling an `async def` without awaiting inside a sync function.
> - **Assuming asyncio helps CPU-bound code**: it can't; one core, one thread.

## 10. Interview Q&A

<details>
<summary><b>Q1.</b> How does <code>asyncio</code> achieve concurrency on a single thread?</summary>

An event loop runs tasks cooperatively. A coroutine runs until it `await`s something not yet ready; it then yields to the loop, which registers the pending operation (timer, socket readiness via the OS selector) and runs another ready task. When the I/O completes the task is rescheduled. Switching happens only at `await` points, so it's cheap and needs no locks for code between awaits.
</details>

<details>
<summary><b>Q2.</b> Difference between a coroutine, a Task and a Future?</summary>

A coroutine is the object produced by calling an `async def` function: paused, runs only when awaited/scheduled. A Task wraps a coroutine and schedules it on the loop to run concurrently, so you can await it later and get its result/exception. A Future is the low-level "result will arrive later" object; Task is a Future subclass.
</details>

<details>
<summary><b>Q3.</b> Why is <code>await f(1); await f(2)</code> not concurrent, and how do you fix it?</summary>

Each `await` suspends the caller until that coroutine finishes. To overlap them, create tasks (`create_task`) or use `asyncio.gather` / `TaskGroup`, which schedule all of them before waiting.
</details>

<details>
<summary><b>Q4.</b> What happens if you call <code>time.sleep(5)</code> inside a coroutine?</summary>

It blocks the whole event loop thread for 5 seconds: no other task runs, no timeouts or heartbeats fire, all connections stall. Use `await asyncio.sleep(5)`, or `await asyncio.to_thread(blocking_fn)` for unavoidable blocking code. Debug mode logs slow callbacks.
</details>

<details>
<summary><b>Q5.</b> Is asyncio code thread safe / race free?</summary>

Only between awaits. Any `await` is a point where other tasks may run, so check-then-act across an `await` can race; use `asyncio.Lock` or restructure. asyncio primitives are not thread safe across threads.
</details>

<details>
<summary><b>Q6.</b> asyncio vs threads: when would you pick which?</summary>

asyncio for very many concurrent I/O waits with async-capable libraries (low memory per task, explicit yield points, easy cancellation/timeouts). Threads for blocking libraries or few concurrent calls, with simpler code but OS-thread cost and GIL contention. Neither helps CPU-bound work: use processes. Full comparison in [note 4](04-choosing-threads-processes-asyncio.md).
</details>

## 11. Predict the output

<details>
<summary><b>P1.</b> How long does this take?</summary>

```python
async def main():
    await asyncio.sleep(1)
    await asyncio.sleep(1)
asyncio.run(main())
```

About **2 seconds**: sequential awaits. With `await asyncio.gather(asyncio.sleep(1), asyncio.sleep(1))` it would be about 1 second.
</details>

<details>
<summary><b>P2.</b> What is printed?</summary>

```python
async def hello():
    print("hello")
async def main():
    hello()
    print("done")
asyncio.run(main())
```

`done`, plus a `RuntimeWarning: coroutine 'hello' was never awaited`. `hello` never ran.
</details>

<details>
<summary><b>P3.</b> What does this print and how long does it take?</summary>

```python
import asyncio, time
async def a():
    time.sleep(1)
    print("a")
async def b():
    await asyncio.sleep(0.1)
    print("b")
async def main():
    await asyncio.gather(a(), b())
asyncio.run(main())
```

`a` then `b`, after about **1 second**. `a` blocks the loop for the full second before `b`'s 0.1 s timer can even be processed, so the "concurrent" gather behaves sequentially and `b` is late.
</details>

## Further reading

- Python docs: [`asyncio`](https://docs.python.org/3/library/asyncio.html), [Coroutines and Tasks](https://docs.python.org/3/library/asyncio-task.html), [Developing with asyncio (debug mode)](https://docs.python.org/3/library/asyncio-dev.html)

---
[↑ Back to section index](README.md)
