# RQ3 follow-up diagnostics: search loss or signature cost?

Code: `diag_overhead/code_snapshot.tar.gz` (same for `diag_long/`). Main run: `results/equivalence_classes/`
(verified configs from `verified_rerun/`, after the Z3 error-handler fix).

## 1. EQ1all: signature computed, nothing merged (`diag_overhead/`, 180 s, all 10 families)

EQ1all reproduces EQ0's search exactly: on every problem both solve, it scores the same number of
programs (and on the smoke test also has the same number of Z3 calls and programs reaching the bank). The only difference is
the cost of the 32-input signature, which is re-evaluated on every program reaching the bank.

- Solved: EQ1all 43, EQ0 47. Lost: clia_max5, clia_max6, clia_max7, clia_array_sum_15_5. These are exactly
  the four problems that no class policy recovered in the main run.
- Wall time on problems both solve: geometric mean 1.19× EQ0.
- Signature time on the lost problems: clia_max5 89 s, clia_max6 83 s, clia_array_sum_15_5 100 s, out of a 187 s run.

| problem | EQ1all | signature time | programs scored | EQ0 |
|---|---|---|---|---|
| clia_max4 | solved 65.2 s | 12.8 s | 21,842 | solved 54.9 s, 21,842 |
| clia_max5 | unsolved 187.8 s | 89.0 s | 39,448 | solved 104.5 s, 39,565 |
| clia_max6 | unsolved 185.7 s | 83.3 s | 43,685 | solved 136.7 s, 53,379 |
| clia_array_sum_15_5 | unsolved 187.2 s | 99.8 s | 123,416 | solved 157.0 s, 173,896 |
| max_witness7 | solved 107.2 s | 21.6 s | 45,464 | solved 87.2 s, 45,464 |
| piecewise7 | solved 63.1 s | 22.1 s | 91,177 | solved 44.1 s, 91,177 |

## 2. 600 s budget on the problems merging lost (`diag_long/`)

| problem | config | result | wall | of which signature | programs scored | EQ0 (180 s run) |
|---|---|---|---|---|---|---|
| clia_max5 | EQ1 | solved | 214 s | 107 s | 33,157 | 39,565 programs, 104 s |
| clia_max5 | EQ1sm | solved | 213 s | 111 s | 32,757 | |
| clia_max5 | EQ4 | solved | 224 s | 106 s | 30,668 | |
| clia_max5 | EQ1vsm | solved | 442 s | 103 s | 39,973 | |
| clia_max6 | EQ1 | solved | 257 s | 140 s | 38,443 | 53,379 programs, 137 s |
| clia_max6 | EQ1sm | solved | 267 s | 155 s | 41,524 | |
| clia_max6 | EQ4 | solved | 257 s | 140 s | 37,161 | |
| clia_max6 | EQ1vsm | solved | 515 s | 145 s | 47,120 | |
| clia_array_sum_15_5 | EQ1 | solved | 432 s | 242 s | 311,319 | 173,896 programs, 157 s |
| clia_array_sum_15_5 | EQ1sm | solved | 311 s | 181 s | 140,676 | |
| clia_array_sum_15_5 | EQ4 | unsolved | 605 s | 345 s | 419,799 | |
| clia_array_sum_15_5 | EQ1vsm | unsolved | 614 s | 54 s | 59,391 | |
| max_witness7 | EQ1 | solved | 96 s | 18 s | 43,868 | 45,464 programs, 87 s |
| max_witness7 | EQ1vsm | solved | 100 s | 18 s | 44,144 | |
| max_witness7 | EQ1sm | unsolved | 603 s | 210 s | 145,305 | |
| max_witness7 | EQ4 | unsolved | 604 s | 180 s | 165,767 | |

## Reading

- clia_max5/6/7 and clia_array_sum_15_5 are lost to the **cost of computing signatures**, not to the merges
  themselves. EQ1all loses the same problems with EQ0's search. With more time, every merging relation solves clia_max5/6,
  needing **fewer** scored programs than EQ0 (about 0.7–0.85×). Without the signature time, wall time is about the same as EQ0's.
- clia_array_sum_15_5: keep smallest solves it with 0.81× EQ0's programs. Plain discard needs 1.8×, and EQ4 does not solve it in 600 s.
- max_witness7 under EQ1sm / EQ4 is a **genuine search loss** (3× EQ0's programs, unsolved).
- The Z3 verifier is too slow (on clia_array_sum_15_5 it only gets through 59k programs in 600 s).
- The signature is computed by re-interpreting each program on 32 inputs (about 0.3 ms per program). Bottom-up
  OE normally composes a program's output vector from its children's vectors (constant work per input),
  which would remove most of this cost. This is the implementation question to raise before concluding
  that "merging does not pay".
