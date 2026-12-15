#!/usr/bin/env python3
"""Run scripts/benchmark_guidance.jl (thesis RQ2: partial satisfaction as guidance) in shards.

Task order: experiment E2 (every family x config) for run 1, then run 2, then run 3; then
experiment E3 (conjunctive variants, configs P and Peq) for every run. Every finished
problem is appended to results/guidance/rows_shard<k>.csv at once and workers resume from
those files, so re-running this script after an interruption repeats nothing.

A problem whose wall clock exceeds --hard-cap seconds (monotonic clock, which does not
advance while the machine sleeps) is killed and recorded as `killed` (HerbSearch's
`combine` can materialise a huge cartesian product between deadline checks); the worker
is then restarted on the remaining tasks.

Usage (keep the machine awake; at most 3 shards so each worker has a performance core):
  caffeinate -dims python3 scripts/benchmark_guidance_orchestrate.py --runs 3 --shards 3

RQ3 (equivalence relations; side tables eq_shard<k>.csv and merges_shard<k>.csv):
  caffeinate -dims python3 scripts/benchmark_guidance_orchestrate.py --runs 3 --shards 3 \
      --hard-cap 330 --out results/equivalence --e2-configs EQ0,EQ1,EQ2,EQ3,EQ4,EQ5 --e3-configs ""

RQ3 cost pilot (does merging pay off once the bounded space outgrows the budget?), per cost bound:
  caffeinate -dims python3 scripts/benchmark_guidance_orchestrate.py --runs 1 --shards 3 \
      --hard-cap 330 --max-cost 7 --clia-array-cost 7 --out results/equivalence_cost/cost7 \
      --e2-families piecewise,piecewise_linear,clia_max,max_witness,clia_array_sum_15 \
      --n-ranges piecewise=4-8,piecewise_linear=3-7,clia_max=4-7,max_witness=6-8,clia_array_sum_15=4-6 \
      --e2-configs EQ0,EQ1,EQ4 --e3-configs ""
"""
import argparse, os, subprocess, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
# Generated families that duplicate a SyGuS-Comp 2018 CLIA family are left out (Dec 2026):
# max_split = clia_max, array_search = clia_array_search, array_sum = clia_array_sum_5.
E2_FAMILIES = ["max_witness", "piecewise", "piecewise_linear", "linear", "formal", "micro",
               "clia_max", "clia_array_search", "clia_array_sum_5", "clia_array_sum_15"]
E2_CONFIGS = ["U", "R", "T", "P", "Peq", "BC", "bfs"]
E3_FAMILIES = ["conj:" + f for f in ["clia_max", "clia_array_search", "clia_array_sum_5",
                                     "piecewise", "piecewise_linear", "formal"]]
E3_CONFIGS = ["P", "Peq"]
HEADER = ("run,family,n,problem,config,status,solved,solved_by,wall_s,mono_s,slept_s,enumerations,"
          "distinct,z3_calls,z3_scoring,z3_lemma,z3_verify,tests,size,rounds,best_score,n_constraints,"
          "n_seeds,seed_hits,seed_nodes,pruned,max_cost,solution,note")
NFIELDS = len(HEADER.split(","))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--runs", type=int, default=3)
    ap.add_argument("--shards", type=int, default=3)
    ap.add_argument("--problem-time", type=float, default=180.0)
    ap.add_argument("--round-enum", type=int, default=20000)
    ap.add_argument("--max-cost", type=float, default=6.0)
    ap.add_argument("--clia-array-cost", type=float, default=6.0)
    ap.add_argument("--hard-cap", type=float, default=None)
    ap.add_argument("--n-ranges", default="",
                    help='per-family n range, e.g. "piecewise=4-8,clia_max=4-7"')
    ap.add_argument("--out", default=os.path.join(ROOT, "results", "guidance"))
    ap.add_argument("--e2-families", default=",".join(E2_FAMILIES))
    ap.add_argument("--e2-configs", default=",".join(E2_CONFIGS))
    ap.add_argument("--e3-families", default=",".join(E3_FAMILIES))
    ap.add_argument("--e3-configs", default=",".join(E3_CONFIGS))
    a = ap.parse_args()
    cap = a.hard_cap or (1.5 * a.problem_time + 60)
    os.makedirs(a.out, exist_ok=True)

    def split(s):
        return [x for x in s.split(",") if x]

    tasks = [(r, f, c) for r in range(1, a.runs + 1)
             for f in split(a.e2_families) for c in split(a.e2_configs)]
    tasks += [(r, f, c) for r in range(1, a.runs + 1)
              for f in split(a.e3_families) for c in split(a.e3_configs)]
    shards = []
    for k in range(a.shards):
        mine = tasks[k::a.shards]
        plan = os.path.join(a.out, f"plan_shard{k}.txt")
        with open(plan, "w") as fh:
            fh.writelines(f"{r} {f} {c}\n" for r, f, c in mine)
        shards.append(dict(k=k, plan=plan, csv=os.path.join(a.out, f"rows_shard{k}.csv"),
                           e1=os.path.join(a.out, f"e1_shard{k}.csv"),
                           progress=os.path.join(a.out, f"progress_shard{k}.txt"),
                           eq=os.path.join(a.out, f"eq_shard{k}.csv"),
                           merges=os.path.join(a.out, f"merges_shard{k}.csv"),
                           log=os.path.join(a.out, f"log_shard{k}.txt"),
                           proc=None, cur=None, cur_t=None, done=False))
    with open(os.path.join(a.out, "settings.txt"), "w") as fh:
        fh.write(f"{vars(a)}\nhard_cap={cap}\n")

    def launch(s):
        cmd = ["julia", "--project=" + ROOT, os.path.join(ROOT, "scripts", "benchmark_guidance.jl"),
               "--plan", s["plan"], "--csv", s["csv"], "--e1", s["e1"], "--progress", s["progress"],
               "--eq", s["eq"], "--merges", s["merges"],
               "--problem-time", str(a.problem_time), "--round-enum", str(a.round_enum),
               "--max-cost", str(a.max_cost), "--clia-array-cost", str(a.clia_array_cost)]
        if a.n_ranges:
            cmd += ["--n-ranges", a.n_ranges]
        s["proc"] = subprocess.Popen(cmd, stdout=open(s["log"], "a"), stderr=subprocess.STDOUT, cwd=ROOT)
        s["cur"] = None
        print(f"[shard {s['k']}] launched pid {s['proc'].pid}", flush=True)

    def record_failure(s, status, elapsed):
        run, fam, n, name, cfg = s["cur"].split()[:5]
        fields = [run, fam, n, name, cfg, status, "false", "none", f"{elapsed:.2f}", f"{elapsed:.2f}"]
        fields += ["0"] * (NFIELDS - len(fields) - 2) + ["", f"{status} by orchestrator"]
        if not os.path.exists(s["csv"]):
            with open(s["csv"], "w") as fh:
                fh.write(HEADER + "\n")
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
