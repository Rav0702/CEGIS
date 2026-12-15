# Partial satisfaction as guidance — thesis RQ2 (2026-11-15/16)

Branch `sat-facts-lemma-inference`, uncommitted. Full tables are in **`summary.md`**,
regenerated from the raw rows by `python3 scripts/summarise_guidance.py`. Raw data:
- `all_rows.csv`: E2 and E3, one row per problem run.
- `e1_all.csv`: E1 subterm and random-program scores.

The design is written up in the thesis, Section "Experiment Design for RQ2". The results and
discussion are in the "Results" and "Discussion" sections, in blue.

## Question

Can the per-constraint satisfaction profile of a candidate, with each constraint proved by Z3
for all inputs, guide CEGIS bottom-up search towards a correct program?

- **RQ2a, signal (E1).** Do solution subterms score higher than random programs of the same
  size?
- **RQ2b, guidance (E2).** Does ranked seeding beat no guidance, random seeds and test-based
  scores?
- **RQ2c, limits (E3).** What happens on the conjunctive versions of the specs?

| config | scoring | seeds |
|---|---|---|
| U | constraints on counterexample tests; Z3 only verifies | none; cost bound +1 per round (deepening) |
| R | as U | same count as P, uniformly from all scored composites (reservoir 2000) |
| T | as U, bank re-scored when a test is added (CDGP-style) | top-20 + complementary cover |
| P | Z3 per constraint, universally | as T |
| Peq | as P, profile also the bank equivalence | as T |
| BC | Peq + FactScorer `full` + `RECOMBINE=prune` | as T |
| bfs | textbook BFS CEGIS (reference) | – |

## Settings

- **Time:** 180 s per problem, the only binding limit. Rounds are unbounded, with 20,000
  enumerations per round, doubled when the seeds repeat. Cost bound 6 everywhere.
- **Watchdog:** 330 s. The `combine` deadline is checked inside HerbSearch.
- **Runs:** 3 runs × 3 shards on an M3 (4 performance cores), under `caffeinate`, with sleep
  detection.
- **Problems:** 1,342 E2 and 123 E3 problem runs. 0 crashes, 0 kills, 0 slept rows.
- **E2 families:** 13: all generated families, `formal`, `micro`, and SyGuS CLIA max /
  array_search / array_sum_5 / array_sum_15.
- **E3 families:** 7 conj families (`benchmarks/granularity_conj`), run with P and Peq only.
- **Earlier attempt:** `../guidance_aborted_z3crash/` is the first attempt. It was aborted by
  Z3 4.16 nlsat crashes and is not used.

## Results

**Determinism.** All configs except R give identical outcomes across the three runs.

**Problems solved per run:**

| bfs | U | R | T | P | Peq | BC |
|---|---|---|---|---|---|---|
| 26 | 23 | 19–21 | 27 | 52 | 49 | 60 |

**Pairwise** (problem runs pooled over 3 runs; sign test on the problems solved by only one
config):

| comparison | wins | p | distinct candidates on shared problems |
|---|---|---|---|
| P vs U | 90–3 | p < 1e-4 | ×0.20 |
| P vs R | 101–5 | p < 1e-4 | ×0.25. Ranking matters, not seeding per se. |
| P vs T | 81–6 | p < 1e-4 | ×0.63. Proved beats tested; Z3 queries ×243, yet 10 % faster. |
| T vs U | 24–12 | p = 0.065 | |
| R vs U | 4–13 | p = 0.049 | |
| Peq vs P | 0–9 | p = 0.004 | Peq is slightly harmful. |
| BC vs Peq | 36–3 | | Z3 calls ×0.03 |

R vs U is confounded: R has a fixed cost bound, U deepens. Use P vs R for the effect of the
ranking.

**E1 AUC** (subterm vs random of the same size, same problem; bootstrap CI over problems):

| solutions | AUC | 95 % CI | problems | note |
|---|---|---|---|---|
| unguided (bfs/U) | 0.66 | [0.60, 0.73] | 34 | the non-circular evidence |
| `linear` control | 0.50 | | | |
| guided | 0.94 | [0.91, 0.96] | | circular |

Every seeded solution found after round 1 contains a seed. Seeds cover 84–86 % of the nodes
for P, Peq and BC.

**E3, conjunctive.**
- P solves 5/21, against 20/21 on the same problems split. Peq solves 1/20, against 18/20.
- Every conj run ends after one round in 9 s or less: no fractional scores means no seeds.
- P conj fails max 3, which U solves.

**Where guidance hurts or does nothing:**
- `linear`: guided configs reach 3, U reaches 4, T and bfs reach 5.
- Hand-written formal and micro show a weaker E1 signal (AUC 0.65).
- Solved by no config: piecewise4, `max_four.easy`, `conditional_sum.hard`.
- micro `max_three.easy` and `find_max_three.easy` are the same spec, so there are 9
  distinct micro problems.

**Summariser fix.** The E1 AUC in `summary.md` pairs subterms with random programs of the
same problem. An earlier version of the summariser pooled across problems of a family (0.68
unguided / 0.85 guided); that pairing compared programs scored against different specs.

## Reproduce

```
julia --project test/runtests.jl                         # 1816 tests
python3 scripts/benchmark_guidance_orchestrate.py        # defaults = the settings above; resumable
python3 scripts/summarise_guidance.py
```
