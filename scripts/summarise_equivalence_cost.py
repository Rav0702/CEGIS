#!/usr/bin/env python3
"""Summarise the RQ3 cost pilot: does merging pay off once the cost bound grows?

Compares EQ0 (no merging), EQ1 (random-sample OE) and EQ4 (spec-derived OE) at cost bound 6
(run 1 of results/equivalence) with cost 7 and 8 (results/equivalence_cost/cost{7,8}), on the
problems the pilot ran. Writes results/equivalence_cost/summary.md.

Usage: python3 scripts/summarise_equivalence_cost.py
"""
import csv, glob, math, os

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BASE = os.path.join(ROOT, "results", "equivalence")
PILOT = os.path.join(ROOT, "results", "equivalence_cost")
CONFIGS = ["EQ0", "EQ1", "EQ4"]
COSTS = [6, 7, 8]


def load(d, pattern, run="1"):
    return [r for f in sorted(glob.glob(os.path.join(d, pattern)))
            for r in csv.DictReader(open(f)) if r["run"] == run]


def main():
    rows, eqs = {}, {}
    for c in COSTS[1:]:
        d = os.path.join(PILOT, f"cost{c}")
        for r in load(d, "rows_shard*.csv"):
            rows[(c, r["problem"], r["config"])] = r
        for r in load(d, "eq_shard*.csv"):
            eqs[(c, r["problem"], r["config"])] = r
    problems = sorted({p for (_, p, _) in rows})
    for r in load(BASE, "rows_shard*.csv"):
        if r["problem"] in problems and r["config"] in CONFIGS:
            rows[(6, r["problem"], r["config"])] = r
    for r in load(BASE, "eq_shard*.csv"):
        if r["problem"] in problems and r["config"] in CONFIGS:
            eqs[(6, r["problem"], r["config"])] = r
    fam = {p: r["family"] for (_, p, _), r in rows.items()}
    num = {p: int(r["n"]) for (_, p, _), r in rows.items()}
    problems.sort(key=lambda p: (fam[p], num[p]))
    solved = lambda c, p, k: (c, p, k) in rows and rows[(c, p, k)]["solved"] == "true"

    out = ["# RQ3 cost pilot: merging at larger cost bounds", "",
           "Run 1 only (the configurations are deterministic). Cost 6 is run 1 of `results/equivalence`; "
           "costs 7 and 8 are `results/equivalence_cost/cost{7,8}`. Same 180 s per problem, 20k "
           "enumerations per round (doubling when a round runs dry), size bound 1.5 x the expected "
           "solution. A climb stops after two consecutive failures, so a missing cell was not run.", "",
           "## Solved (problems in the pilot)", "",
           "| cost | " + " | ".join(CONFIGS) + " | EQ0 but neither merging relation | EQ1 or EQ4 but not EQ0 |",
           "|---|" + "---|" * (len(CONFIGS) + 2)]
    for c in COSTS:
        s = {k: {p for p in problems if solved(c, p, k)} for k in CONFIGS}
        fmt = lambda xs: ", ".join(sorted(xs)) or "–"
        out.append(f"| {c} | " + " | ".join(str(len(s[k])) for k in CONFIGS) +
                   f" | {fmt(s['EQ0'] - s['EQ1'] - s['EQ4'])} | {fmt((s['EQ1'] | s['EQ4']) - s['EQ0'])} |")

    out += ["", "## Per problem", "",
            "Cell: `s` solved / `t` timeout / `x` stopped early (space ran dry) / `k` killed; "
            "wall seconds; programs reaching the bank's gate (thousands).", "",
            "| problem | " + " | ".join(f"{k} c{c}" for c in COSTS for k in CONFIGS) + " |",
            "|---|" + "---|" * (len(COSTS) * len(CONFIGS))]
    for p in problems:
        cells = []
        for c in COSTS:
            for k in CONFIGS:
                r = rows.get((c, p, k))
                if r is None:
                    cells.append("")
                    continue
                w = float(r["wall_s"])
                st = "s" if r["solved"] == "true" else ("k" if r["status"] == "killed" else
                                                       ("t" if w >= 175 else "x"))
                e = eqs.get((c, p, k))
                reach = f" {int(e['reached']) / 1000:.0f}k" if e and e["reached"] else ""
                cells.append(f"{st} {w:.0f}s{reach}")
        out.append(f"| {p} | " + " | ".join(cells) + " |")

    out += ["", "## Merging vs no merging on problems both solve", "",
            "Geometric mean of the ratio (merging / EQ0); < 1: merging cheaper.", "",
            "| cost | pair | problems | wall time | programs scored | reached the gate |",
            "|---|---|---|---|---|---|"]
    g = lambda xs: math.exp(sum(math.log(x) for x in xs) / len(xs)) if xs else float("nan")
    for c in COSTS:
        for k in ["EQ1", "EQ4"]:
            both = [p for p in problems if solved(c, p, k) and solved(c, p, "EQ0")]
            t = [float(rows[(c, p, k)]["wall_s"]) / max(float(rows[(c, p, "EQ0")]["wall_s"]), 1e-3) for p in both]
            en = [int(rows[(c, p, k)]["enumerations"]) / max(int(rows[(c, p, "EQ0")]["enumerations"]), 1) for p in both]
            re = [int(eqs[(c, p, k)]["reached"]) / max(int(eqs[(c, p, "EQ0")]["reached"]), 1) for p in both
                  if (c, p, k) in eqs and (c, p, "EQ0") in eqs]
            out.append(f"| {c} | {k} / EQ0 | {len(both)} | {g(t):.2f} | {g(en):.2f} | {g(re):.2f} |")

    path = os.path.join(PILOT, "summary.md")
    open(path, "w").write("\n".join(out) + "\n")
    print("\n".join(out))
    print(f"\nwrote {path}")


if __name__ == "__main__":
    main()
