# Handoff: ideas C, B, D (fact-based scoring, guided and constructive recombination)

Status as of 2026-11-04. For the next agent picking this up.

## Where things are

- **Branch:** `sat-facts-lemma-inference`. It is **local and not pushed**; ask the user before
  pushing. It stacks on PR #8 (https://github.com/Rav0702/CEGIS/pull/8, branch
  `partial_specification_satisfaction_and_iterator_constraints` → `master`).
- **Commits:**

  | commit | content |
  |---|---|
  | 5876b44, b694833 | C plus its benchmark |
  | d5ac5af | B |
  | bb48ee2 | D |
  | c7d7558 | tests for B and D |
  | b1d0363 | driver flags and benchmark scripts |
  | 6ad1f3d | B/D results |

- **Tests:** `julia --project -e 'using Pkg; Pkg.test()'` passes 685/685. That includes
  `test/test_sat_facts.jl` (121) and `test/test_recombination.jl` (331 assertions).
- **Results and write-ups:**
  - `results/sat_facts/README.md` (C)
  - `results/recombination/README.md` (B and D, with all CSVs)
- **HerbSearch:** a dev copy lives at `~/.julia/dev/HerbSearch`. B overrides its `combine`.
- **Conventions:**
  - Commit or push only when the user asks.
  - Do not add `Random` as a dependency. D uses an inline LCG instead.
  - Never run two benchmarks concurrently, because timings interfere.

## The pipeline these ideas plug into

`scripts/iterative_seeded_max.jl` (`solve_spec`) runs in rounds:
1. A seeded, cost-ordered bottom-up iterator (`src/PartialSat/SeededBottomUp.jl`, built on
   HerbSearch) enumerates programs.
2. Each program is scored for partial satisfaction: per spec constraint, does it hold for
   all inputs (Z3, `check-sat-assuming`)?
3. `PartialSolutionBank` keeps the smallest program per satisfied-constraint set
   (`findall(satisfied)` is the key).
4. The next round is seeded from the bank.

Rule costs are ifelse 0.2, comparisons 0.5 and everything else 1.0, so all costs are
multiples of 0.1.

Flags (environment variables or `solve_spec` kwargs):
- `SAT_FACTS=full` (C)
- `RECOMBINE=off|measure|prune|order` (B; requires C)
- `GUARD_SYNTH=1`, `GUARD_TIME`, `GUARD_BLOCKS=40`, `GUARD_LEVELS=8` (D; requires C)
- `EQUIV=observational|constraint|both`, `SAMPLE_MODE=literals|uniform`

`scripts/run_suite.jl --equiv` overrides `EQUIV`. Best settings per family:
- max: constraint
- piecewise: both + literals
- array_search: both + uniform
- conj: both + literals. With `EQUIV=constraint`, conj and piecewise collapse.

---

## C: FactScorer (`src/PartialSat/SatFacts.jl`)

**Idea.** Decide each constraint of a new candidate without Z3 whenever possible, in this order:
1. **Cache:** look up the result per `RuleNode`.
2. **Lemma (proves ✓):** a fact about one grammar rule, derived once per spec by Z3
   implication queries (`derive_lemmas!`, `ImplicationChecker`):
   `⋀_{k∈S} C(child_k, x) ⇒ C(op(children), x)`.
   - Stored as `lemmas::Dict{rule => [per constraint => minimal child-position sets S]}`.
     - `[[]]` means the constraint always holds (a terminal and its own constraint).
     - `[[2,3]]` means it holds if both ifelse branches satisfy it.
   - On max3 this gives 10 lemmas from 28 queries in 0.35 s. On these grammars the
     lemmas are basic: terminals, plus "ifelse keeps what both branches share".
   - Lemmas are not implications between constraints.
3. **Counterexample pool (refutes ✗):** inputs on which Z3 showed a violation (FIFO,
   at most 256). Candidates and constraints run through a compiled integer evaluator
   (`_CNode`/`_compile`/`_eval`), which replaced string evaluation: 2.8 s → 0.6 s on max5.
4. **Z3** for what is left, via `check_constraints_masked` in
   `src/CEXGeneration/constraint_satisfaction_solver.jl`. It returns witness models,
   which feed the pool.

**Results.**
- Search trajectories identical to the plain scorer in 80/80 runs.
- 13–38× fewer Z3 checks; 3–8× faster on max_N.
- Pure efficiency; behaviour is unchanged.
- C is also the infrastructure for B and D: they use the pool, the cache and the compiled
  evaluator.

**Open questions.**
- Richer lemmas, e.g. for arithmetic rules, or one-sided ifelse lemmas using guard facts.
- Smarter pool eviction than FIFO.

---

## B: counterexample-bounded ifelse recombination (`src/PartialSat/Recombination.jl`)

**Idea.** `ifelse(g,A,B)` returns A's or B's output at every input. If a stored input
breaks constraint C for both A and B, no guard can fix C. That gives a sound bound:
`sat(ifelse(g,A,B)) ⊆ U(A,B)`, and `U ⊇ sat(A) ∪ sat(B)`.
- **Non-improving pair:** `U == sat(A)` or `U == sat(B)`.
- **Implementation:**
  - Per-program violation profiles: witness id → `UInt64` mask, so at most 64 constraints.
  - `upper_bound` and `classify` return `(known, non_improving, rank)`.
  - A copy of HerbSearch's cost-based `combine` is overridden for `SeededCostBUIterator`
    (field `recombine`).
- **Modes:**
  - **measure:** count only. It must reproduce the stock enumeration exactly, and a test
    checks this.
  - **prune:** drop non-improving pairs. This is a **heuristic, not sound**: a
    non-improving ifelse can be a needed middle, e.g. `ifelse(x1<x2,x2,x1)` under a
    single conj constraint.
  - **order:** `priority = cost + 1e-7·rank`, with `rank = n−|U|`, or `n+1` for
    non-improving pairs. The offset stays within a cost tier, so completeness holds.
    Combinations exactly at the cost limit are not perturbed, because HerbSearch pops
    those through an exact-equality branch.
- Rank depends only on (A, B), not on the guard, and is cached per pair.

**Results** (E1, 20k enumerations × 4 rounds, 300 s):
- order sometimes cuts work sharply: max_witness4 took 396 vs 20,475 enumerations, and
  max_split6 8.5 s vs 20.9 s.
- order lost max_split7, which base solves.
- prune fails faster but solves nothing new.
- piecewise4+ and conj stay unsolved in every mode.
- 25–70% of ifelse combinations are non-improving (94–97% on conj).

**Verdict:** a modest tie-breaker. It cannot move the frontier, because the missing
programs sit at higher cost tiers.

**Not tried yet:**
- Classify (A, B) *before* iterating the guard product inside `combine`. That would cut
  product iteration, not just queue insertion.
- Reorder across tiers. This gives up cost-ordered completeness.

---

## D: guard synthesis (`src/PartialSat/GuardSynthesis.jl`)

**Idea.** `ifelse(g,A,B)` satisfies target set T iff `¬OK_B ⇒ g ⇒ OK_A`. The guard is
found by CEGIS over comparison atoms (subterms of the bank and the terminals):
1. Filter candidates on the examples.
2. Verify with Z3 (`check_implication_model`).
3. On failure, add the counterexample and repeat.

`guard_completion!(gs, bank; time_budget, max_blocks, max_pairs, levels)` pairs
complementary blocks level by level, then calls `top_down_completion!`. The driver runs it
on the scored terminals **before round 1** (it returns `round=0, solved_by=:guard`) and
again after every round. Every solution is re-verified with the all-or-nothing query in
the `finish` closure.

**Versions** (switches on `GuardSynthesizer`):

| | change | outcome |
|---|---|---|
| v1 | compile every candidate; 25 verifications | correct but slow (max10: 53 s; array_search fails beyond 8) |
| v2 (`fast_filter`, `skip_dominated`, 200 verifications) | candidates checked on precomputed atom values | ≈10× faster (max12: 89 s → 2.6 s) |
| v3 (`disjunctive=true`) | `ifelse(g1,A,ifelse(g2,A,B))` fallback | mixed (12→14 on array_search in the sweep, worse on array_search15 once); **off by default** |
| v4 (`top_down=true`, default) | EUSolver-style decision tree: split by example cover and balance; leaves proved by Z3 under the path condition | solves everything |

**Key diagnoses:**
- **v2 stall:** pairing blocks by constraint *sets* ignores geometry. On array_search it
  builds non-adjacent interval blocks, e.g. `ifelse(k<x0,0,5)`, which no single
  comparison can extend.
- **v4 initially did nothing on conj:** the bank keeps one program per satisfied set,
  which is almost nothing with one constraint. Fix: draw leaves from `fs.cache` plus the
  terminals.
- **v4 then failed max4 conj:** leaves deduplicated on two examples merged x1 and x4.
  Fix: deduplicate on behaviour over the examples plus 64 inputs from a fixed-seed LCG,
  and ask Z3 for extra examples when a region has fewer than two.

**Results** (largest n solved; families end at max 16, piecewise 12, array_search 15, conj 8):
- **Standalone** (E2a, `e2a_d_variants.csv`), as v1 / v2 / v3 / v4:
  - max_split: 12 / 16 / 16 / 16
  - piecewise: 12 everywhere (v2 3.6 s vs v1 47 s)
  - array_search: 8 / 12 / 14 / 15
  - conj: 0 / 0 / 0 / 8
- **Pipeline** (E2b/E2c, 120 s):

  | family | D | base at the same budget | earlier tuned base |
  |---|---|---|---|
  | max_split | 16 | 7 | 9 |
  | max_witness | 16 | 8 | — |
  | piecewise | 12 | 3 | 9 |
  | array_search | 15 | 3 | 11 |
  | conj | 8 | 0 | 0 |
  | formal | 7/7 | 6/7 (min3 fails) | — |

  Almost always solved at `rounds=0`: D effectively replaces enumeration on these families.

**Caveats:**
- Solution size blows up: array_search14 has 33,861 nodes and conj8 7,026. On max it is
  comparable to or smaller than base (max7: 86 vs 206).
- All families are piecewise; D is close to EUSolver's divide-and-conquer. What is new is
  driving it from the partial-sat bank and the counterexample pool.
- Single runs; base used a smaller budget than its tuned runs.

**Next steps (priority order):**
1. Simplify trees after solving: re-synthesise subtrees bottom-up within a size bound,
   merge redundant splits, and prefer splits that leave single-leaf regions.
2. Evaluate on non-piecewise specs (arithmetic-heavy) to find where D stops helping.
3. Repeated runs with matched budgets for a fair comparison.

---

## Gotchas

- **HerbSearch `combine` materialises the whole cartesian product**, and the deadline is
  only checked between rounds.
  - array_search with `both/uniform` hung for 9+ min in one call, and another run took
    1,722 s against a 300 s budget.
  - Don't climb base on array_search or piecewise without fixing this.
- **The seeded iterator yields only start-type programs.** Build guards directly in tests.
- **`max_cost` below ≈6 enumerates only terminals** for these grammars. run_suite's
  default is 6.

## Reproducing

- B fixed budget:
  `julia --project scripts/benchmark_recombination.jl --configs base,bprune,border --problems "max:split:4-7/constraint,..." --round-enum 20000 --rounds 4 --problem-time 300`
- D versions:
  `julia --project scripts/benchmark_guard_variants.jl --time 120 --problems "max:split:4-16,max:witness:4-16,piecewise:3-12,array_search:3-15,max:conj:3-8"`
- D in the pipeline:
  `julia --project scripts/benchmark_recombination.jl --configs d --climb --problems "max:split:3-16/constraint,max:witness:3-16/constraint,piecewise:3-12/both/literals,array_search:3-15/both/uniform,max:conj:3-8/both/literals" --guard-time 60 --problem-time 120`
- Problem syntax: `family[:granularity]:from-to[/equiv[/sample]]`, or `formal:name+name`.
