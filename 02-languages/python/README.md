# Python

[← Back to languages](../README.md)

Target: **Python 3.13** (with notes on what 3.14 changes). All runnable code so far was **executed on Python 3.11**; anything that needs 3.12+ syntax is labelled *not executed*. Runnable blocks start with `# Run: name.py`; run them with [`tools/run-python-blocks.py`](../../tools/run-python-blocks.py). Written for an SDE-II interview where you already know the language; so the weight is on **modern, API-style Python**: concurrency pools/executors/asyncio, decorators and wrappers, typing, modern OOP, and Python's role in **AI/LLM engineering**.
Each note will follow the same shape as the [Java notes](../java/README.md): *analogy → mechanism → runnable code → pitfalls → interview Q&A → predict-the-output*.

**Depth legend:** 🔥 deep (interview-critical, write in full) · ⚡ skim (you know it; only traps and modern twists) · 🤖 AI-flavoured

## Sections (1, 2, 4, 6, 7 and 15 written; the rest planned)

| # | Section | Depth | Topics |
|---|---------|-------|--------|
| 1 | ✅ **[Core language, fast pass](01-core-language/README.md)** (1 note) | ⚡ | **date/time & timezones (`zoneinfo`, ISO-8601, monotonic vs wall clock)** · data model & dunder methods · mutable vs immutable, references, shallow/deep copy · `str`/`bytes`/Unicode · exceptions (`raise from`, `ExceptionGroup`, `except*`) · comprehensions · `*args/**kwargs`, keyword-only, positional-only · mutable default arg and late-binding traps |
| 2 | ✅ **[Closures, decorators & wrappers](02-decorators-and-wrappers/README.md)** (5 notes) | 🔥 | closures & `nonlocal` · decorators from scratch · `functools.wraps` · decorators **with arguments** · class-based decorators · stacking order · `functools` (`partial`, `lru_cache`, `cache`, `cached_property`, `singledispatch`, `total_ordering`) · decorating `async` functions · real wrappers: **retry/backoff, timing, rate limit, cache, auth guard, idempotency** · `ParamSpec` to type decorators · how FastAPI/pytest/Flask use decorators |
| 3 | **Iterators, generators & context managers** | 🔥 | iterator protocol · generators, `yield from`, send/close · lazy pipelines · `itertools` · `async` generators · `contextlib` (`@contextmanager`, `ExitStack`, `suppress`, `asynccontextmanager`) · generators as streaming for LLM tokens / large files |
| 4 | ✅ **[Senior-grade OOP & typing](04-oop-and-typing/README.md)** (6 notes, incl. plain Python OOP fundamentals) | 🔥 | type hints (`Optional`, `Sequence`, `Mapping`, `Callable`, `Literal`, `Final`, `Self`, `Annotated`) · `TypeVar` & **PEP 695 generics** (`def f[T](x: T)`, `type` alias) · `Protocol` (structural) vs `abc.ABC` + `@abstractmethod` (nominal): **when to choose which** · `TypedDict`, `NamedTuple` · `@dataclass(frozen=True, slots=True, kw_only=True)` · `enum.Enum`/`IntEnum`/`StrEnum`/`auto` for domain modelling · `@override`, `@final` · composition vs inheritance · MRO & `super()` · `__slots__` · mypy/pyright: what they do and don't prove |
| 5 | **Data models: dataclass vs Pydantic vs attrs** | 🔥🤖 | validation at the boundary · Pydantic v2 (`BaseModel`, validators, `model_dump`, settings) · why LLM structured-output and FastAPI are built on it · `dataclass` vs `NamedTuple` vs `TypedDict` vs `BaseModel`: which when |
| 6 | ✅ **[Threads, processes & `concurrent.futures`](06-threads-and-processes/README.md)** (4 notes) | 🔥 | `threading` basics, `Lock`/`RLock`/`Event`/`Semaphore`/`Queue` · **the GIL: what it is and isn't**, free-threaded build (3.13+/3.14) · `ThreadPoolExecutor` / `ProcessPoolExecutor` · `submit` vs `map` vs `as_completed` · `Future`, exception propagation · bounded executors (back-pressure) · pool sizing for I/O vs CPU · `multiprocessing` (fork vs spawn, pickling limits, shared memory) · `concurrent.interpreters` (3.14) |
| 7 | ✅ **[`asyncio` and modern async APIs](07-asyncio/README.md)** (4 notes) | 🔥🤖 | event loop mental model · `async`/`await` · `create_task` vs `gather` vs **`TaskGroup`** (structured concurrency) · cancellation & `asyncio.timeout` · `Semaphore` for back-pressure · `asyncio.Queue` producer/consumer · `to_thread`/`run_in_executor` · **blocking-the-loop trap** · `httpx.AsyncClient` · retries/backoff/timeouts for external and LLM calls · streaming · threads vs processes vs asyncio **decision guide** |
| 8 | **Python for AI / LLM engineering** | 🔥🤖 | why Python won AI (C/CUDA extensions release the GIL, NumPy/PyTorch ecosystem) · NumPy vectorisation & broadcasting vs loops · pandas/Polars basics · **calling LLM APIs**: sync vs async client, streaming (generators), retries, rate limits, timeouts · **tool use / function calling and the agent loop** · structured output with Pydantic · embeddings, cosine similarity & a tiny vector search · **RAG pipeline end to end** · batching & concurrency control for many LLM calls (semaphore + `gather`) · prompt caching & token/cost accounting · **MCP servers** in Python · evals/regression tests for LLM code · PyTorch in one page (tensors, `no_grad`, device) · notebooks → production |
| 9 | **Web/API layer: FastAPI, Django, task queues** | 🔥 | FastAPI: path/query/body, `Depends` (DI), Pydantic models, `async def` vs `def` endpoints (which thread runs what), lifespan, middleware, background tasks, SSE/WebSocket streaming · Django essentials (ORM, N+1, `select_related`) · Celery/RQ/arq vs in-process tasks · ASGI vs WSGI, uvicorn/gunicorn workers · idempotency, error handling, pagination |
| 10 | **Collections & internals** | ⚡ | `dict` ordering/internals & hashing · `set` · `collections` (`deque`, `Counter`, `defaultdict`, `OrderedDict`, `ChainMap`) · `heapq`, `bisect` · `__eq__`/`__hash__` contract · LRU cache from scratch · practice problems |
| 11 | **CPython internals & performance** | ⚡🔥 | reference counting + cyclic GC, `weakref` · memory model, interning, small-int cache · bytecode & `dis` · GIL internals · profiling: `cProfile`, `py-spy`, `tracemalloc`, `timeit` · memory-leak diagnosis · speed-ups: vectorise, `lru_cache`, generators, Cython/Numba/PyO3 · 3.13 JIT & free-threading |
| 12 | **Modern Python 3.10 → 3.14** | 🔥 | `match` statement · `X \| None` · walrus · `ExceptionGroup` · `TaskGroup` · PEP 695 generics · `tomllib` · f-string upgrades · free-threading · experimental JIT · 3.14: deferred annotations, **template strings (t-strings)**, `concurrent.interpreters` · "what to adopt first" |
| 13 | **Testing with pytest** | 🔥 | fixtures (scope, `yield`, `conftest.py`) · `parametrize` · mocking: `unittest.mock`, `patch` (**patch where it's used**), `monkeypatch`, `pytest-mock` · testing async code (`pytest-asyncio`/`anyio`) · testing FastAPI (`TestClient`, dependency overrides) · mocking LLM/HTTP calls (`respx`, fakes) · property-based testing (`hypothesis`) · coverage · test pyramid |
| 14 | **Tooling, packaging & production hygiene** | ⚡ | `uv`, venv, `pyproject.toml`, lockfiles · `ruff`, `mypy`/`pyright`, pre-commit · logging (`logging`, `structlog`), config & secrets (12-factor) · Docker for Python · observability basics |
| 15 | ✅ **[Design patterns & LLD in Python](15-design-patterns-and-lld/README.md)** (1 note) | 🔥 | Pythonic patterns: strategy as a function, decorator, observer, factory, DI with `Protocol`, registry via `__init_subclass__` · SOLID in Python · LLD problems (rate limiter, LRU, task scheduler) re-done idiomatically · plugs into [04-low-level-design](../../04-low-level-design/README.md) |
| 16 | **Descriptors, metaclasses & magic** | ⚡ | descriptor protocol (how `property`/methods/`dataclass` work) · `__getattr__`/`__getattribute__` · `__init_subclass__` · metaclasses (when *not* to) · how ORMs/Pydantic/Enums use them |
| 17 | **Gotchas & "what happens if…"** | 🔥 | puzzlers: mutable defaults, late-binding closures, `is` vs `==`, `+=` on lists in tuples, GIL myths, generator exhaustion, `async` forgotten `await`, shared state across forked workers |
| 18 | **SQL & databases from Python** | later | `sqlite3`, SQLAlchemy 2.0 (Core/ORM), sessions & transactions, N+1, Alembic migrations, async drivers (`asyncpg`), query practice; links to [05-databases](../../05-databases/README.md) |

## Suggested order (highest interview value first)

1. **2 → 3** decorators/wrappers and generators: the "wrapper/decorator" ask, and the base for async
2. **6 → 7** thread pools/executors, then `asyncio`: your stated focus
3. **4 → 5** modern OOP, typing, Protocol vs ABC, dataclass/Pydantic
4. **8** Python-for-AI: the differentiator for current roles
5. **13** pytest, then **9** FastAPI
6. everything else as gaps show up; **1, 10, 16** only as skim sheets

## Revision checklist

- [ ] Write a decorator with arguments, preserving metadata, that works on both sync and `async` functions
- [ ] Say what the GIL does and doesn't protect; pick threads vs processes vs `asyncio` for a given workload
- [ ] Say where an exception goes for `Thread`, `executor.submit`, `executor.map`, `create_task`, `TaskGroup`
- [ ] Choose `Protocol` vs `ABC`, and `dataclass` vs `NamedTuple` vs `TypedDict` vs Pydantic, with a reason
- [ ] Build a rate-limited, retrying async LLM client with streaming
- [ ] Explain a RAG pipeline and where each Python library fits
- [ ] Write pytest fixtures + `parametrize` + a correct `patch` target, including for async code
- [ ] Explain why `async def` calling `requests.get` is a bug

Progress across all tracks: see the [Revision Tracker](../../TRACKER.md).
