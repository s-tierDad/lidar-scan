#!/usr/bin/env python3
"""One-command check that your install works and the pipeline is accurate:
   builds a fake scan of a known room, reconstructs it, and scores it against the truth."""
import subprocess, sys, tempfile, io, contextlib
from pathlib import Path
here = Path(__file__).parent
tmp = Path(tempfile.mkdtemp(prefix="lidarscan_selftest_"))
py = sys.executable
def run(*a):
    r = subprocess.run([py, *a], capture_output=True, text=True)
    if r.returncode: print(r.stdout[-2000:], r.stderr[-2000:]); sys.exit("FAILED: " + " ".join(a))
    return r.stdout
print("1/3 making synthetic scan…");  run(str(here/"make_synthetic.py"), "--out", str(tmp/"scan"), "--views", "60")
print("2/3 reconstructing (about 1-2 min)…"); run(str(here/"lidarpipe.py"), "run", str(tmp/"scan"), "--out", str(tmp/"model"), "--tex", "1024", "--tris", "40000")
print("3/3 scoring…");
out = run(str(here/"eval_synthetic.py"), str(tmp/"scan"), str(tmp/"model"))
print("\n".join(l for l in out.splitlines() if "WARNING" not in l))
print("novel-view check…")
print(run(str(here/"render_compare.py"), str(tmp/"model"), str(tmp/"compare.png")).strip())
print("\nSelf-test complete. Side-by-side image:", tmp/"compare.png")
