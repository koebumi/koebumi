import collections
import json
import os
import re
import subprocess
import time

# 動いているエージェントの作業フォルダから、開いているスレッドのフォルダを当てられるかを調べる。
# フォルダの名前・題名・ID は出力せず、件数と時間だけを出す
T3 = os.path.expanduser("~/.local/bin/t3")


def out(*args, timeout=20):
    return subprocess.run(args, capture_output=True, text=True, timeout=timeout).stdout


procs = {}
for line in out("ps", "-axo", "pid=,ppid=,comm=").splitlines():
    pid, ppid, comm = line.split(None, 2)
    procs[int(pid)] = (int(ppid), comm)


def under_t3(pid):
    seen = 0
    while pid in procs and pid > 1 and seen < 30:
        if re.search(r"T3 Code|/t3(\b|$)|\.t3/", procs[pid][1]):
            return True
        pid, seen = procs[pid][0], seen + 1
    return False


agents = [p for p, (_, c) in procs.items() if re.fullmatch(r"(claude|codex)", os.path.basename(c)) or "/claude/versions/" in c]
print("agent processes", len(agents), "under T3 Code", sum(map(under_t3, agents)))
cwd = {}
start = time.time()
for p in agents:
    if under_t3(p):
        path = next((l[1:] for l in out("lsof", "-a", "-p", str(p), "-d", "cwd", "-Fn").splitlines() if l.startswith("n")), None)
        cwd[p] = path
print("cwd found", sum(v is not None for v in cwd.values()), "unique", len({v for v in cwd.values() if v}), "ms", int((time.time() - start) * 1000))
kinds = collections.Counter("worktree" if v and "/.t3/worktrees/" in v else "other" for v in cwd.values())
print(dict(kinds))
for folder in sorted({v for v in cwd.values() if v}):
    start = time.time()
    p = subprocess.run([T3, "thread", "list", "--project", folder, "--json"], capture_output=True, text=True, timeout=20)
    try:
        rows = json.loads(p.stdout)
        ids = {r["projectId"] for r in rows}
        print("folder -> threads", len(rows), "projects", len(ids), "is koebumi", folder == os.path.expanduser("~/koebumi"), int((time.time() - start) * 1000), "ms")
    except ValueError:
        print("folder -> not a project", p.returncode, int((time.time() - start) * 1000), "ms")
