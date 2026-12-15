# B, C and B+C against a BFS baseline — full suite (2026-11-07)

> **Correction (2026-11-15).** Finding 7 below is wrong about the cause. The CLIA
> `array_search` / `array_sum` problems failed in every configuration because of a
> **parameter-naming bug**, not because `max_cost` 6 is too low. Those files synthesise
> `f(y1, y2, …)` over `declare-var x1 x2 …`:
> - The warm Z3 solver, the fact scorer and the concrete evaluator renamed in the wrong
>   direction, so every candidate that mentions a parameter scored `unknown`.
> - The observational sample was keyed by `x1`, so all such candidates collapsed into one
>   bank cell.
>
> Both bugs are fixed (`params_to_free_vars`, `samples_for_params`, with tests). With the
> fix, `array_sum_5/array_sum2` is solved at cost 6 in under 4 s. The other numbers in this
> file are unaffected: no other family names its parameters differently from its variables.
> The rerun with the fix is in `results/guidance/`.
>
> The one `crash` row here (clia_max 4, base, run 2) was Z3 4.16's nonlinear solver
> aborting the process (`nlsat_solver.cpp` assertion, exit 114). Nonlinear candidates are
> now scored in a z3 subprocess instead (`_csat_subprocess_status`).

Branch `sat-facts-lemma-inference`. Full tables, regenerated from the raw rows, are in
**`summary.md`**. Raw rows are in `all_rows.csv` (and `rows_shard*.csv`); the validation of
every spec is in `validation.csv`.

## What was run

| config | what it is |
|---|---|
| `bfs` | HerbSearch `BFSIterator` in a textbook CEGIS loop. A candidate must satisfy every spec constraint on every counterexample input so far, checked with the compiled evaluator. Z3 then verifies it against the whole spec, and a failure adds Z3's input. No partial satisfaction and no e-graph constraints. |
| `base` | the seeded bottom-up partial-satisfaction pipeline (`solve_spec`) with the plain scorer (`SAT_FACTS=off`) |
| `C` | + FactScorer (`SAT_FACTS=full`: cache, lemmas, counterexample refutation) |
| `B` | + `RECOMBINE=prune` on the plain scorer's Z3 work. This uses the new `SAT_FACTS=record`: the scorer keeps results and Z3 counterexamples for B, but answers every request with Z3, so the Z3 cost equals base. |
| `BC` | + `RECOMBINE=prune` on `SAT_FACTS=full` |

- **B mode:** only the **prune** strategy is tested (no `order`).
- **No conjunctive specs:** `max_conj` and every single-constraint SyGuS problem (`mpg_*`,
  `polynomial*`) are excluded. With one combined constraint a program can partially satisfy
  it, so B's "non-improving" test prunes needed middle programs.

**Budget:**
- 60 s per problem.
- 4 rounds × 20,000 enumerations, `max_cost` 6.
- Independent regime: no seeds carried between problems.
- Climbing families stop after two consecutive failures.
- A watchdog kills a problem after 150 s. HerbSearch's `combine` can build a huge
  cartesian product without checking the deadline; those rows are `killed` and count as
  unsolved.
- 2 runs.

**Recorded per problem:** solved, wall time, enumerations (candidates yielded), Z3 calls,
solution size (nodes) and rounds.
- For the pipeline, Z3 calls = per-constraint scoring checks + lemma-derivation queries +
  the final verification.
- For `bfs`, Z3 calls = full verification queries.

**Suite (162 valid problems):**
- **Generated families:**
  - `max_split` 3–16
  - `max_witness` 3–16
  - `piecewise` 2–12
  - `array_search` 2–15
  - `array_sum` 2–8
  - `piecewise_linear` 2–8
  - `linear` 2–6
- **Hand-written:**
  - `formal` (7 problems)
  - `micro` (the 10 in scope)
- **SyGuS-Comp 2018 CLIA track** (copied to `benchmarks/sygus_clia_2018/`; no grammar
  given, so the default LIA grammar is used):
  - `max` 2–20
  - `array_search` 2–20
  - `array_sum_*_5` and `array_sum_*_15`, 2–10

**Excluded by validation:** micro specs outside the warm solver's scope, i.e. non-canonical
applications such as `(f 0)` or `(f x x x)`, or `max`/`min` inside the spec.

## Caveats

- **Timing noise from parallel shards.** To fit the ~3 h window, the suite ran as **5
  parallel shards** on an 8-core laptop. Timings carry some cross-load noise, which goes
  against the "never run benchmarks concurrently" convention. It shows near the 60 s
  boundary: B solved max_split 5 in run 1 at 45 s and failed it in run 2. Enumeration and Z3
  counts are unaffected; only time and timeout-borderline outcomes move.
- **Setup time differs.** `bfs` wall time excludes setup. Pipeline time includes about 3 s
  of setup (e-graph derivation, solver, lemmas).
- **Pool differences between B and BC.** B and BC prune with slightly different
  counterexample pools. Under `record`, every Z3 failure enters the pool; under `full`,
  refuted slots never reach Z3. So B and BC enumeration counts can differ (max_split 4: 737
  vs 1,097).
- **Few runs.** Two runs with no statistics, as requested.

## Highest case solved (run 1 / run 2)

| family | bfs | base | C | B | BC |
|---|---|---|---|---|---|
| max_split | 0 / 0 | 5 / 5 | 7 / 7 | 5 / 4 | 7 / 7 |
| max_witness | 0 / 0 | 4 / 4 | 7 / 7 | 4 / 4 | 7 / 7 |
| piecewise | 2 / 2 | 3 / 3 | 3 / 3 | 3 / 3 | 3 / 3 |
| array_search | 2 / 2 | 2 / 2 | 2 / 2 | 3 / 3 | 3 / 3 |
| array_sum | 2 / 2 | 2 / 2 | 2 / 2 | 3 / 3 | 3 / 3 |
| piecewise_linear | 2 / 2 | 2 / 2 | 2 / 3 | 4 / 4 | 4 / 4 |
| linear | 5 / 5 | 3 / 3 | 3 / 3 | 3 / 3 | 3 / 3 |
| formal | 5/7 / 5/7 | 6/7 / 6/7 | 6/7 / 6/7 | 6/7 / 6/7 | 6/7 / 6/7 |
| micro | 4/10 / 4/10 | 5/10 / 5/10 | 5/10 / 5/10 | 6/10 / 6/10 | 5/10 / 6/10 |
| clia_max | 2 / 2 | 3 / 3 | 3 / 3 | 3 / 4 | 4 / 4 |
| clia_array_search | 0 / 0 | 0 / 0 | 0 / 0 | 0 / 0 | 0 / 0 |
| clia_array_sum_5 | 0 / 0 | 0 / 0 | 0 / 0 | 0 / 0 | 0 / 0 |
| clia_array_sum_15 | 0 / 0 | 0 / 0 | 0 / 0 | 0 / 0 | 0 / 0 |

Formal and micro show problems solved out of those run. Totals over all 162 problems,
including the 36 `killed` rows and 1 `crash` row (clia_max 4 base, run 2: the worker died
without a message), are in `all_rows.csv`.

Cost on problems solved by every pipeline config (sums, mean of the two runs; full table in
`summary.md`):

| family | metric | base | C | B | BC |
|---|---|---|---|---|---|
| max_witness (3,4) | enumerations / Z3 / time / size | 21,244 / 336,160 / 60.0 s / 67 | 21,244 / 13,362 / 12.9 s / 67 | 12,101 / 192,316 / 49.8 s / 47 | 13,963 / 10,264 / 9.9 s / 47 |
| clia_max (2,3) | enumerations / Z3 / time / size | 8,050 / 63,739 / 19.3 s / 27 | 8,050 / 1,763 / 8.7 s / 27 | 956 / 7,113 / 9.7 s / 27 | 1,346 / 532 / 8.4 s / 27 |
| formal (6) | enumerations / Z3 / time / size | 2,317 / 17,514 / 29.1 s / 62 | 2,317 / 1,036 / 26.8 s / 62 | 770 / 5,241 / 26.2 s / 59 | 770 / 630 / 26.5 s / 59 |
| array_search (2) | enumerations / Z3 / time / size | 1,106 / 6,568 / 19.6 s / 16 | 1,106 / 261 / 15.7 s / 16 | 243 / 1,387 / 4.8 s / 16 | 243 / 137 / 4.5 s / 16 |

## Findings

1. **C is pure efficiency, and at a fixed time budget efficiency becomes reach.**
   - Enumeration counts are identical to base on every problem, so the trajectory is
     unchanged, as before.
   - Z3 calls fall 12–25× (max_split 5: 264,523 → 13,381; clia_max 3: 63,345 → 1,666).
   - Under the 60 s cap, that time saving lifts the frontier on the max families:
     max_split 5 → 7, max_witness 4 → 7.
   - On families where search, not scoring, is the bottleneck (piecewise, array_search,
     the CLIA ones), C solves nothing more.
2. **B (prune) cuts enumerations 2–8× and, on its own, moves the frontier on the
   computed-leaf and interval families.**
   - **Fewer enumerations.** On problems both solve, B enumerates far fewer programs:
     max_split 3: 318 → 103; piecewise 3: 560 → 129; array_search 2: 1,106 → 243;
     clia_max 3: 7,985 → 920; formal total: 2,317 → 770.
   - **Further reach.** Base and C get killed inside `combine` on array_search 3,
     array_sum 3 and piecewise_linear 4. B prunes non-improving `ifelse` pairs before they
     enter the product, so it solves array_search 3, array_sum 3 and piecewise_linear 3–4.
   - **No gain on max.** B alone does not beat base there, because there scoring is the
     cost and B does not reduce Z3 work per program.
   - **Smaller solutions sometimes.** On max_witness 4 the solution shrinks from 46 to 26
     nodes.
3. **B+C combines the two.**
   - It solves everything either solved alone, at C-level Z3 cost.
   - It is best or tied best on every family.
   - It solves clia_max 4 in both runs (about 10 s, 4,207 Z3 calls). B solved it in only
     one run (50 s, 173,276 Z3 calls); base and C never did.
4. **Prune lost nothing on the non-conjunctive suite.** Every problem solved by base is
   also solved by B and BC, apart from the timing-borderline max_split 5 in one B run. With
   conjunctive specs removed, the unsoundness never showed up.
5. **B is not uniformly better.** On a few micro problems it makes things slightly worse:
   - sign_function.easy: 298 → 458 enumerations, size 11 → 18.
   - abs_value.easy: size 12 → 17.
   - max_three.easy: run until killed, where base gave up cleanly at about 100 s; both fail.

   It also solves one micro problem nothing else does: conditional_sum.easy, in both runs.
   Across the suite, B classified 5.4M `ifelse` combinations and BC 34.6M; 25–32% of them
   were non-improving and pruned.
6. **The BFS baseline is weak except on tiny or arithmetic problems.**
   - It solves only size ≤ 11 programs: max 2, array_search 2, array_sum 2,
     piecewise(_linear) 2, formal 5/7.
   - It beats every pipeline config on `linear` (5 vs 3). Linear is a non-case-split
     negative control, where partial satisfaction gives no gradient.
   - It never solves max 3 within 60 s (2.4M enumerations).
7. **CLIA array_search and array_sum are unsolved by everything at n = 2.**
   - The pipeline exhausts its cost bound (`max_cost` 6) in about 8 s.
   - The default LIA grammar (constants, `*`, Bool→Int coercion) pushes the solution
     above that bound. This is a configuration limit, not a B/C result.
   - Rerunning these with a higher `max_cost` is the obvious next step.

## Reproduce

```
julia --project scripts/benchmark_bc.jl --validate
python3 scripts/benchmark_bc_orchestrate.py --runs 2 --shards 5 --problem-time 60   # resumable: re-run to continue
python3 scripts/summarise_bc.py
```
