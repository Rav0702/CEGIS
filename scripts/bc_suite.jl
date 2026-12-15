# Suite definition for the B/C comparison (scripts/benchmark_bc.jl).
# ==================================================================
# One entry per benchmark family. Every family is climbed in N (stop after two
# consecutive failures), except the `single` families (formal, micro), whose problems are
# all run. Conjunctive specs are excluded on purpose: with a single (conjoined) constraint
# the partial-satisfaction score is 0/1, and B's prune rule is unsound there (a needed
# middle program can be "non-improving"). Single-constraint SyGuS problems (mpg_*,
# polynomial*) are excluded for the same reason.

const SUITE_ROOT = joinpath(dirname(@__DIR__), "benchmarks")

"""One family of the suite. `path(n)` is the spec; `size_est`/`depth_est` size the bounds."""
struct SuiteFamily
    key        :: String
    source     :: String          # "generated" | "formal" | "micro" | "sygus-clia-2018"
    ns         :: Vector{Int}     # problem indices, in climb order
    climb      :: Bool            # stop after two consecutive failures
    path       :: Function        # n -> spec path
    names      :: Function        # n -> printable problem name
    size_est   :: Function
    depth_est  :: Function
    equiv      :: String          # EQUIV for the pipeline configs
    sample     :: String          # SAMPLE_MODE
end

_max_size(n) = n <= 2 ? 6 : 2 * _max_size(n - 1) + 4

const _FORMAL = ["abs", "abs_diff", "clamp01", "min2", "min3", "relu", "sign"]
const _MICRO  = [d * "/" * l for d in ["abs_value", "clamp_value", "conditional_sum", "find_max_three",
                                       "max_four", "max_three", "max_two", "sign_function"]
                             for l in ["easy", "medium", "hard"]]

gen(dir, tier, stem) = n -> joinpath(SUITE_ROOT, dir, tier, "$stem$n.sl")
clia(dir, stem) = n -> joinpath(SUITE_ROOT, "sygus_clia_2018", dir, "$stem$n.sl")

const SUITE = SuiteFamily[
    # ── generated families (benchmarks/generate_suite.jl) ──────────────────────
    SuiteFamily("max_split", "generated", collect(3:16), true,
        gen(joinpath("max_n", "split"), "d0", "max"), n -> "max_split$n",
        _max_size, n -> 2n + 3, "constraint", "literals"),
    SuiteFamily("max_witness", "generated", collect(3:16), true,
        gen(joinpath("max_n", "witness"), "d0", "max"), n -> "max_witness$n",
        _max_size, n -> 2n + 3, "constraint", "literals"),
    SuiteFamily("piecewise", "generated", collect(2:12), true,
        gen("piecewise_n", "d0", "piecewise"), n -> "piecewise$n",
        n -> max(5n - 4, 6), n -> n + 4, "both", "literals"),
    SuiteFamily("array_search", "generated", collect(2:15), true,
        gen("array_search_n", "d0", "array_search"), n -> "array_search$n",
        n -> 5n + 1, n -> n + 4, "both", "uniform"),
    SuiteFamily("array_sum", "generated", collect(2:8), true,
        gen("array_sum_n", "d1", "array_sum"), n -> "array_sum$n",
        n -> 9(n - 1) + 1, n -> n + 4, "both", "literals"),
    SuiteFamily("piecewise_linear", "generated", collect(2:8), true,
        gen("piecewise_linear_n", "d1", "piecewise_linear"), n -> "piecewise_linear$n",
        n -> 7(n - 1) + 3, n -> n + 4, "both", "literals"),
    SuiteFamily("linear", "generated", collect(2:6), true,
        gen("linear_n", "d1", "linear"), n -> "linear$n",
        n -> 2n - 1, n -> n + 1, "both", "literals"),
    # ── hand-written single problems ───────────────────────────────────────────
    SuiteFamily("formal", "formal", collect(1:length(_FORMAL)), false,
        n -> joinpath(SUITE_ROOT, "formal", _FORMAL[n] * ".sl"), n -> _FORMAL[n],
        n -> 12, n -> 6, "constraint", "literals"),
    SuiteFamily("micro", "micro", collect(1:length(_MICRO)), false,
        n -> joinpath(SUITE_ROOT, "micro", _MICRO[n] * ".sl"), n -> replace(_MICRO[n], "/" => "."),
        n -> 12, n -> 6, "both", "literals"),
    # ── SyGuS-Comp 2018 CLIA track (benchmarks/sygus_clia_2018, no grammar → default LIA) ─
    SuiteFamily("clia_max", "sygus-clia-2018", collect(2:20), true,
        clia("max", "max"), n -> "clia_max$n",
        _max_size, n -> 2n + 3, "constraint", "literals"),
    SuiteFamily("clia_array_search", "sygus-clia-2018", collect(2:20), true,
        clia("array_search", "array_search"), n -> "clia_array_search$n",
        n -> 5n + 1, n -> n + 4, "both", "uniform"),
    SuiteFamily("clia_array_sum_5", "sygus-clia-2018", [2, 3, 4, 6, 7, 8, 9, 10], true,
        clia("array_sum_5", "array_sum"), n -> "clia_array_sum_5_$n",
        n -> 9(n - 1) + 1, n -> n + 4, "both", "literals"),
    SuiteFamily("clia_array_sum_15", "sygus-clia-2018", collect(2:10), true,
        clia("array_sum_15", "array_sum"), n -> "clia_array_sum_15_$n",
        n -> 9(n - 1) + 1, n -> n + 4, "both", "literals"),
]

suite_family(key) = SUITE[findfirst(f -> f.key == key, SUITE)]
