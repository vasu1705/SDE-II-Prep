"""Run every runnable Python block (first line `# Run: name.py`) found in markdown notes.

Each block is written to <workdir>/<note-name>/<NN>-<name>/<name>.py and run with the current interpreter.
Prints one summary line per note and details only for blocks that exit non-zero.

With --fill, the ```text block that immediately follows a runnable block is REPLACED by the block's real stdout,
so the output shown in the note is always the output of a real run. Blocks whose output depends on timing or
thread scheduling should be written so that the printed lines are deterministic; if one cannot be, do not put a
```text block right after it (or edit the note by hand and say so).

Usage (needs Python 3.10+):
    python tools/run-python-blocks.py <workdir> [--fill] <note.md> [<note.md> ...]
Example:
    python tools/run-python-blocks.py /tmp/pyblocks --fill 02-languages/python/02-decorators-and-wrappers/01-closures-and-decorator-basics.md
Use a <workdir> OUTSIDE the repo so __pycache__ and scratch files are not committed."""
import os, re, subprocess, sys, pathlib, shutil

args = sys.argv[1:]
fill = "--fill" in args
args = [a for a in args if a != "--fill"]
work = pathlib.Path(args[0])
total = passed = 0
failures = []
BLOCK = re.compile(r"```python\n(# Run: (\w+)\.py[^\n]*)\n(.*?)```", re.S)
OUT_PREFIX = "\n\n```text\n"
env = {**os.environ, "PYTHONUTF8": "1", "PYTHONIOENCODING": "utf-8"}

for md_path in args[1:]:
    md = pathlib.Path(md_path)
    text = md.read_text(encoding="utf-8")
    pieces, pos, p, f, n_blocks = [], 0, 0, 0, 0
    for i, m in enumerate(BLOCK.finditer(text), 1):
        n_blocks += 1
        first, name, body = m.group(1), m.group(2), m.group(3)
        d = work / md.stem / f"{i:02d}-{name}"
        if d.exists():
            shutil.rmtree(d)
        d.mkdir(parents=True)
        (d / f"{name}.py").write_text(first + "\n" + body, encoding="utf-8")
        total += 1
        try:
            r = subprocess.run([sys.executable, f"{name}.py"], cwd=d, capture_output=True,
                               text=True, encoding="utf-8", env=env, timeout=120)
            ok, out, detail = r.returncode == 0, r.stdout, (r.stderr or r.stdout)[-800:]
        except subprocess.TimeoutExpired:
            ok, out, detail = False, "", "TIMEOUT after 120 s"
        if ok:
            p += 1; passed += 1
        else:
            f += 1; failures.append((md.name, i, name, detail.strip()))
        if fill and ok and text.startswith(OUT_PREFIX, m.end()):
            start = m.end() + len(OUT_PREFIX)
            end = text.index("```", start)
            pieces.append(text[pos:start]); pieces.append(out.rstrip("\n") + "\n"); pos = end
    if fill:
        pieces.append(text[pos:])
        md.write_text("".join(pieces), encoding="utf-8")
    print(f"{md.name}: {p} passed, {f} failed, {n_blocks} blocks")
print(f"\nTOTAL {passed}/{total} passed")
for md, i, name, detail in failures:
    print(f"\n--- FAIL {md} block #{i} {name}\n{detail}")
