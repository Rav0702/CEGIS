# FactScorer benchmark — 2026-10-25

`scripts/benchmark_sat_facts.jl`, constraint equivalence mode, tier d0, independent
regime, 4 rounds × 20 000 enumerations per problem, max_cost 7. Raw data:
`benchmark_constraint.csv`.

Rounds are bounded by enumeration count, so every mode should walk the same search.
**It did: 80 of 80 runs match the `off` run round by round** (enumerated, scored,
banked subsets, best score). Every speedup below is the same search done more cheaply.

## Headline (problems where search takes more than a few seconds)

| problem | Z3 checks off → full | ×checks | search s off → full | ×search |
|---|---|---|---|---|
| max_split_5   | 264 522 → 13 326 | 19.9 | 15.8 → 4.6 | 3.4 |
| max_split_6   | 560 581 → 42 369 | 13.2 | 60.5 → 19.6 | 3.1 |
| max_witness_4 | 327 032 → 12 675 | 25.8 | 25.5 → 5.3 | 4.8 |
| max_witness_5 | 456 470 → 11 913 | 38.3 | 54.8 → 7.0 | 7.9 |

`search` is time inside rounds; it excludes setup (spec parsing, the ~3 s e-graph pass,
lemma derivation, which takes under 1 s everywhere).

## What each part contributes (max_split_6 / max_witness_5)

| mode | Z3 checks | search s |
|---|---|---|
| off       | 560 581 / 456 470 | 60.5 / 54.8 |
| cache     | 280 252 / 228 190 | 37.0 / 30.7 |
| lemmas    | 240 216 / 224 247 | 41.0 / 24.9 |
| witnesses |  82 388 /  15 856 | 24.6 / 7.8 |
| full      |  42 369 /  11 913 | 19.6 / 7.0 |

- **Cache: exactly 2× fewer checks everywhere.** In constraint/both mode the plain
  scorer scores every program twice, once at bank insertion and once in the search
  loop.
- **Stored counterexamples do most of the remaining work:** 71–97% of constraint
  slots are refuted by concrete evaluation on a pool of at most 256 inputs.
- **Lemmas add little on these grammars:** 14–25% of slots on `split`, 2–3% on
  `witness`, 0% on array_search. The grammars are `ifelse` + comparisons, so the only
  inheriting lemma is "ifelse keeps what both branches satisfy". Combined with
  counterexamples they still halve the residual on max_split_6 (82 388 → 42 369).
  Grammars with monotone operators (`max`, `+` with bounds) would give lemmas more to
  do; none of the suite grammars have them.
- **What Z3 still gets is the hard part:** on max_split_6, full sends 7.6% of the
  checks but still spends 8.6 s in Z3 (17% of off's Z3 time). Those are the
  constraints no cheap method decides.

## Caveats

- piecewise_3–6 and array_search_3–5 are unsolved in every mode under this
  configuration (the best recorded configurations use `--equiv both` and different
  samplers; see `results/suite/README.md`), and their searches end within 0.1–3 s
  because the bounded space is exhausted. At that scale timings are noise: one cell
  (piecewise_4, full) is slower than off. The Z3-check reductions there (4–200×) are
  real; the time ratios are not meaningful.
- Single run per cell, one machine, sequential (no other benchmark running).
- Reach under a fixed time budget (does saved time solve larger N?) is not measured
  here. Run it with the suite driver, e.g.
  `SAT_FACTS=full julia --project scripts/run_suite.jl --family max --granularity split --round-time 120 ...`,
  against the recorded max_9 result.
