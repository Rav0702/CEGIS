# Ideas B and D: steering and completing `ifelse` recombination

Branch `sat-facts-lemma-inference`, on top of the FactScorer (idea C). Every solved
problem below is re-verified with the all-or-nothing counterexample query (`unsat`).

- **B** (`src/PartialSat/Recombination.jl`): use stored counterexamples to bound what any
  guard can achieve, `sat(ifelse(g,A,B)) ⊆ U(A,B)`, and then prune or re-order `ifelse`
  combinations inside HerbSearch's `combine`.
- **D** (`src/PartialSat/GuardSynthesis.jl`): instead of enumerating guards, *synthesise*
  them. `ifelse(g,A,B)` satisfies target set T iff `¬OK_B ⇒ g ⇒ OK_A`; a guard is found
  by CEGIS over comparison atoms. v4 adds a top-down decision-tree completion
  (EUSolver-style) over the bank.

## E1 — B at a fixed budget (20k enumerations × 4 rounds, 300 s), `e1_b_fixed_enum_part1.csv`, `e1_b_conj.csv`

Wall time to solve in seconds (✗ = unsolved):

| problem | base | prune | order |
|---|---|---|---|
| max_split 4 / 5 / 6 / 7 | 2.9 / 6.9 / 20.9 / 27.8 | 2.9 / 7.2 / 11.3 / 27.2 | 2.8 / 7.1 / **8.5** / ✗ (77.5) |
| max_witness 4 / 5 / 6 | 6.4 / 9.1 / 36.8 | 5.2 / 11.3 / 30.5 | **3.1** / 11.6 / **13.0** |
| piecewise 3 | 4.5 | **2.9** | 3.5 |
| piecewise 4 / 5 / 6 | ✗ / ✗ / ✗ | ✗ / ✗ / ✗ | ✗ / ✗ / ✗ |
| max_conj 3 / 4 | ✗ / ✗ | ✗ / ✗ | ✗ / ✗ |
| array_search 3 | 145.5 | — | — |

Enumerations to solve on max_split 4 were 2,056 for base, 1,097 for prune and 434 for
order; on max_witness 4 they were 20,475, 13,715 and 396. Between 25% and 70% of
`ifelse` combinations are non-improving (94–97% on conj).

The array_search runs were stopped. Base took 1,722 s on array_search 4 against a 300 s
budget: the known `combine` pathology, where the cartesian product is materialised and
the deadline is checked only between rounds.

**Reading.** B is a modest tie-breaker:
- Order sometimes cuts the work 2–50× when the solution sits in the current cost tier.
- Order also lost max_split 7, which base solves, by spending its round budget
  differently.
- Prune fails faster but doesn't solve more. It is also unsound in principle: a
  non-improving `ifelse` can be the necessary middle of a solution.
- Neither mode moves the frontier. The needed programs sit at a higher *cost*, and B only
  permutes within a tier.

## E2a — D variants standalone from the terminals (120 s), `e2a_d_variants.csv`

Largest n solved, climbing until two consecutive failures. The ranges stop at the
largest benchmark that exists.

| family (benchmarks up to) | v1 | v2 | v3 | v4 |
|---|---|---|---|---|
| max_split (16) | 12 | **16** (40 s total) | 16 | 16 |
| max_witness (16) | 12 | **16** (96 s) | 16 | 16 |
| piecewise (12) | 12 (47 s) | 12 (3.6 s) | 12 | 12 |
| array_search (15) | 8 | 12 | 14 | **15** |
| max_conj (8) | 0 | 0 | 0 | **8** |

What each step changed:
- **v1 → v2:** filter candidate guards on precomputed atom values and skip dominated
  pairs. About 10× faster.
- **v2 dead end on array_search.** Pairing blocks by constraint *sets* ignores geometry.
  It builds non-adjacent interval blocks such as `ifelse(k<x0, 0, 5)` that no single
  comparison can extend.
- **v3 (disjunctive guards)** patches that: 12 → 14 here. In an earlier single run it
  fragmented blocks and did worse on array_search 15, so it is mixed and off by default.
- **v4 (top-down completion)** splits the input space by example cover and proves leaves
  with Z3 under the path condition. It solves array_search 15. It also solves conj specs,
  where partial satisfaction gives no gradient at all (one constraint, 0/1).
- **Leaf deduplication.** Leaves had to be deduplicated by behaviour on 64 extra
  pseudo-random inputs, not on the few counterexamples. Otherwise x1 and x4 merged on
  max4 conj.

## E2b / E2c — inside the pipeline (`GUARD_SYNTH=1`, 120 s per problem)

| family | base (this budget) | earlier recorded base best | d |
|---|---|---|---|
| max_split | 7 | 9 | **16** (≤ 14 s each) |
| max_witness | 8 | — | **16** (≤ 42 s) |
| piecewise | 3 (E1) | 9 | **12** (≤ 4 s) |
| array_search | 3 (E1) | 11 | **15** (≤ 15 s) |
| max_conj | 0 | 0 | **8** (≤ 5 s) |
| formal (7 problems) | 6/7 (min3 ✗ at 346 s) | — | **7/7** |

On these families D solves everything in its pass before round 1 (`rounds=0`), so it
effectively *replaces* the bottom-up search.

## Honest caveats

1. **Solution size blows up** on some families: array_search 14 has 33,861 nodes and
   max_conj 8 has 7,026. Leaves are re-used `ifelse` blocks and nothing simplifies the
   tree. On max, D's programs are as small as or smaller than base's (n=7: 86 vs 206
   nodes); on the formal problems they are within a few nodes (clamp01: 11 vs 4).
2. **D is EUSolver-style divide and conquer.** The new part is feeding it the
   partial-satisfaction bank and the FactScorer's counterexamples. All these families are
   piecewise over comparisons, which is exactly what D is built for. Expect less on specs
   whose solution is not a case split, such as arithmetic-heavy ones.
3. **The base numbers here use a fixed small budget.** Earlier tuned runs reached
   max 9 / piecewise 9 / array_search 11.
4. **Single runs, no repetition.** Timing includes about 2.6 s of setup per problem.

## Next steps

- Simplify trees after solving: re-synthesise subtrees bottom-up within a size bound, or
  prefer splits that leave single-leaf regions.
- Try D on non-piecewise specs to find where it stops helping.
- For B, re-ordering *across* tiers would be needed to move the frontier, which gives up
  cost-ordered completeness.

Reproduce:

```
julia --project scripts/benchmark_guard_variants.jl --time 120 --problems "max:split:4-16,max:witness:4-16,piecewise:3-12,array_search:3-15,max:conj:3-8"
julia --project scripts/benchmark_recombination.jl --configs d --climb --problems "max:split:3-16/constraint,..." --guard-time 60 --problem-time 120
```
