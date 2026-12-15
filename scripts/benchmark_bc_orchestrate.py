#!/usr/bin/env python3
"""Run scripts/benchmark_bc.jl over the whole suite in N parallel shards, with a watchdog.

Every finished problem is appended to results/bc_suite/rows_shard<k>.csv immediately, and
workers resume from those files, so this script can simply be re-run after an interruption
(laptop sleep, crash): finished problems are never repeated.

A problem whose wall clock exceeds --hard-cap seconds (measured with a monotonic clock,
which does not advance while the machine sleeps) is killed and recorded as `killed`; the
worker is then restarted on the remaining tasks. This guards against HerbSearch's
`combine` materialising a huge cartesian product between deadline checks.

Usage:
  python3 scripts/benchmark_bc_orchestrate.py --runs 2 --shards 4 --problem-time 60
"""
import argparse, os, subprocess, sys, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FAMILIES = ["max_split", "max_witness", "piecewise", "array_search", "array_sum",
            "piecewise_linear", "linear", "formal", "micro", "clia_max",
            "clia_array_search", "clia_array_sum_5", "clia_array_sum_15"]
CONFIGS = ["bfs", "base", "C", "B", "BC"]
HEADER_FIELDS = 26


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--runs", type=int, default=2)
    ap.add_argument("--shards", type=int, default=4)
    ap.add_argument("--problem-time", type=float, default=60.0)
    ap.add_argument("--round-enum", type=int, default=20000)
    ap.add_argument("--rounds", type=int, default=4)
    ap.add_argument("--hard-cap", type=float, default=None)
    ap.add_argument("--out", default=os.path.join(ROOT, "results", "bc_suite"))
    ap.add_argument("--families", default=",".join(FAMILIES))
    ap.add_argument("--configs", default=",".join(CONFIGS))
    a = ap.parse_args()
    cap = a.hard_cap or (1.5 * a.problem_time + 60)
    os.makedirs(a.out, exist_ok=True)

    tasks = [(r, f, c) for r in range(1, a.runs + 1)
             for f in a.families.split(",") for c in a.configs.split(",")]
    shards = []
    for k in range(a.shards):
        mine = tasks[k::a.shards]
        plan = os.path.join(a.out, f"plan_shard{k}.txt")
        with open(plan, "w") as fh:
            fh.writelines(f"{r} {f} {c}\n" for r, f, c in mine)
        shards.append(dict(k=k, plan=plan, csv=os.path.join(a.out, f"rows_shard{k}.csv"),
                           progress=os.path.join(a.out, f"progress_shard{k}.txt"),
                           log=os.path.join(a.out, f"log_shard{k}.txt"),
                           proc=None, cur=None, cur_t=None, done=False))

    def launch(s):
        cmd = ["julia", "--project=" + ROOT, os.path.join(ROOT, "scripts", "benchmark_bc.jl"),
               "--plan", s["plan"], "--csv", s["csv"], "--progress", s["progress"], "--out", a.out,
               "--problem-time", str(a.problem_time), "--round-enum", str(a.round_enum),
               "--rounds", str(a.rounds)]
        s["proc"] = subprocess.Popen(cmd, stdout=open(s["log"], "a"), stderr=subprocess.STDOUT,
                                     cwd=ROOT)
        s["cur"] = None
        print(f"[shard {s['k']}] launched pid {s['proc'].pid}", flush=True)

    def record_failure(s, status, elapsed):
        run, fam, n, name, cfg = s["cur"].split()[:5]
        fields = [run, fam, n, name, cfg, status, "false", "none", f"{elapsed:.2f}"] + \
                 ["0"] * (HEADER_FIELDS - 10) + [f"{status} by orchestrator"]
        with open(s["csv"], "a") as fh:
            fh.write(",".join(fields) + "\n")

    for s in shards:
        if os.path.exists(s["progress"]):
            os.remove(s["progress"])   # stale from an interrupted session: that problem is redone
        launch(s)

    while not all(s["done"] for s in shards):
        time.sleep(3)
        for s in shards:
            if s["done"]:
                continue
            cur = open(s["progress"]).read().strip() if os.path.exists(s["progress"]) else None
            if cur != s["cur"]:
                s["cur"], s["cur_t"] = cur, time.monotonic()
            rc = s["proc"].poll()
            if rc is not None:
                if rc == 0:
                    s["done"] = True
                    print(f"[shard {s['k']}] finished", flush=True)
                    continue
                if s["cur"]:
                    record_failure(s, "crash", time.monotonic() - s["cur_t"])
                    os.remove(s["progress"])
                print(f"[shard {s['k']}] worker exited {rc}; relaunching", flush=True)
                launch(s)
                continue
            if s["cur"] and time.monotonic() - s["cur_t"] > cap:
                print(f"[shard {s['k']}] killing stuck problem: {s['cur']}", flush=True)
                s["proc"].kill(); s["proc"].wait()
                record_failure(s, "killed", time.monotonic() - s["cur_t"])
                os.remove(s["progress"])
                launch(s)
    print("all shards done", flush=True)


if __name__ == "__main__":
    main()
