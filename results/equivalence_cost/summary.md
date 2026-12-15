# RQ3 cost pilot: merging at larger cost bounds

Run 1 only (the configurations are deterministic). Cost 6 is run 1 of `results/equivalence`; costs 7 and 8 are `results/equivalence_cost/cost{7,8}`. Same 180 s per problem, 20k enumerations per round (doubling when a round runs dry), size bound 1.5 x the expected solution. A climb stops after two consecutive failures, so a missing cell was not run.

## Solved (problems in the pilot)

| cost | EQ0 | EQ1 | EQ4 | EQ0 but neither merging relation | EQ1 or EQ4 but not EQ0 |
|---|---|---|---|---|---|
| 6 | 12 | 8 | 7 | clia_array_sum_15_5, clia_max5, piecewise4, piecewise6, piecewise7 | piecewise_linear5 |
| 7 | 8 | 6 | 5 | piecewise4, piecewise6, piecewise7 | piecewise_linear4 |
| 8 | 8 | 5 | 5 | piecewise4, piecewise6, piecewise7 | piecewise_linear4 |

## Per problem

Cell: `s` solved / `t` timeout / `x` stopped early (space ran dry) / `k` killed; wall seconds; programs reaching the bank's gate (thousands).

| problem | EQ0 c6 | EQ1 c6 | EQ4 c6 | EQ0 c7 | EQ1 c7 | EQ4 c7 | EQ0 c8 | EQ1 c8 | EQ4 c8 |
|---|---|---|---|---|---|---|---|---|---|
| clia_array_sum_15_4 | s 25s 94k | s 112s 196k | s 55s 91k | s 97s 341k | s 166s 250k | s 134s 187k | s 173s 341k | t 184s 247k | s 162s 187k |
| clia_array_sum_15_5 | s 160s 640k | t 185s 315k | t 184s 302k | t 183s 232k | t 184s 319k | t 191s 229k | t 185s 116k | t 192s 248k | t 189s 228k |
| clia_array_sum_15_6 | t 186s 828k | t 183s 353k | t 184s 336k | t 184s 154k | t 187s 391k | t 186s 388k | t 190s 81k |  | t 186s 388k |
| clia_max4 | s 56s 70k | s 55s 58k | s 40s 56k | t 191s 144k | t 210s 69k | t 255s 72k | t 191s 140k | t 201s 69k | t 231s 72k |
| clia_max5 | s 105s 343k | t 188s 296k | t 187s 259k | t 196s 275k | t 246s 133k | t 225s 134k | k 331s | t 192s 133k | t 196s 135k |
| max_witness6 | s 63s 48k | s 134s 68k | s 141s 67k | s 65s 100k | s 137s 86k | s 143s 77k | s 63s 100k | s 136s 86k | s 142s 77k |
| max_witness7 | s 86s 50k | s 94s 48k | t 183s 96k | s 117s 165k | s 102s 92k | t 183s 126k | s 90s 165k | s 100s 92k | t 183s 127k |
| max_witness8 | t 183s 61k | t 183s 68k | t 183s 93k | t 185s 286k | t 183s 154k | t 183s 132k | t 183s 288k | t 183s 154k | t 183s 134k |
| piecewise4 | s 4s 10k | x 6s 11k | x 6s 11k | s 20s 218k | x 38s 145k | x 32s 145k | s 19s 218k | x 36s 145k | x 30s 145k |
| piecewise5 | s 11s 35k | s 18s 34k | s 16s 34k | s 47s 418k | s 75s 254k | s 60s 254k | s 48s 418k | s 75s 254k | s 59s 254k |
| piecewise6 | s 19s 59k | x 31s 59k | x 29s 59k | s 19s 59k | t 183s 479k | t 185s 542k | s 20s 59k | t 183s 479k | t 185s 544k |
| piecewise7 | s 41s 96k | x 143s 233k | x 79s 135k | s 42s 96k | t 185s 403k | t 189s 445k | s 42s 96k | t 185s 409k | t 188s 450k |
| piecewise8 | t 183s 431k |  |  | t 183s 430k |  |  | t 183s 429k |  |  |
| piecewise_linear3 | s 7s 34k | s 8s 19k | s 7s 19k | s 93s 668k | s 13s 40k | s 12s 40k | s 94s 668k | s 13s 40k | s 11s 40k |
| piecewise_linear4 | s 17s 85k | s 24s 60k | s 17s 53k | t 187s 397k | s 69s 150k | s 66s 154k | t 186s 397k | s 66s 150k | s 62s 154k |
| piecewise_linear5 | t 183s 509k | s 109s 201k | s 93s 201k | t 191s 574k | t 184s 345k | t 185s 360k | t 191s 574k | t 184s 349k | t 184s 375k |
| piecewise_linear6 | t 184s 443k | t 187s 297k | t 187s 317k |  | t 185s 260k | t 186s 268k |  | t 186s 276k | t 187s 291k |

## Merging vs no merging on problems both solve

Geometric mean of the ratio (merging / EQ0); < 1: merging cheaper.

| cost | pair | problems | wall time | programs scored | reached the gate |
|---|---|---|---|---|---|
| 6 | EQ1 / EQ0 | 7 | 1.60 | 0.92 | 0.98 |
| 6 | EQ4 / EQ0 | 6 | 1.32 | 0.65 | 0.84 |
| 7 | EQ1 / EQ0 | 5 | 0.93 | 1.09 | 0.42 |
| 7 | EQ4 / EQ0 | 4 | 0.83 | 0.92 | 0.35 |
| 8 | EQ1 / EQ0 | 4 | 0.85 | 0.90 | 0.36 |
| 8 | EQ4 / EQ0 | 4 | 0.75 | 0.92 | 0.35 |
