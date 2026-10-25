#!/usr/bin/env julia
#
# Benchmark the fact-reusing partial-satisfaction scorer (src/PartialSat/SatFacts.jl).
# ===================================================================================
# Runs the same problems under each SAT_FACTS mode and compares the cost of scoring:
#
#   off        plain scorer — every program, every constraint, straight to Z3
#              (and in constraint/both equivalence modes, every program twice:
#              once at bank insertion, once in the search loop)
#   cache      results cached per program; nothing inferred
#   lemmas     cache + lemma inference from the children's satisfied constraints
#   witnesses  cache + refutation by stored counterexamples
#   full       cache + lemmas + counterexamples
#
# Rounds are bounded by enumeration count (wall clock is only a safety net), so every
# mode should walk exactly the same search: same programs, same bank, same seeds, same
# result. The harness checks that — per round, enumerated / scored / banked subsets /
# best score must equal the `off` run — and reports the cost columns next to it:
# per-constraint Z3 checks, Z3 time, round wall time, and how the fact scorer decided
# its constraint slots (lemma / counterexample / Z3).
#
# Usage:
#   julia --project scripts/benchmark_sat_facts.jl                         # default set
#   julia --project scripts/benchmark_sat_facts.jl --problems max:split:3-6,piecewise:3-5 \
#         --modes off,cache,full --round-enum 20000 --rounds 4 --equiv constraint \
#         --csv results/sat_facts/my_run.csv
#
# Problem syntax: family[:granularity]:from-to, families as in run_suite.jl
# (array_search, piecewise, max; granularity only for max).

CEGIS_ROOT = dirname(@__DIR__)
include(joinpath(CEGIS_ROOT, "scripts", "run_suite.jl"))
using Printf

const ALL_MODES = [:off, :cache, :lemmas, :witnesses, :full]

function parse_problems(s::AbstractString)
    out = Tuple{Family,String,Int}[]
    for item in split(s, ",")
        parts = split(item, ":")
        fam = FAMILIES[parts[1]]
        gran = length(parts) == 3 ? String(parts[2]) : "split"
        lo, hi = parse.(Int, split(parts[end], "-"))
        for n in lo:hi
            push!(out, (fam, gran, n))
        end
    end
    return out
end

"""One solve under `mode`, independent regime (no seeds carried in)."""
function run_one(fam::Family, gran::String, n::Int, mode::Symbol, opts)
    path = fam.path(n, "d0", gran)
    grammar = CEGIS.build_grammar_from_spec(path)
    GC.gc()
    t = @elapsed r = redirect_stdout(devnull) do
        solve_spec(path;
            rounds = opts.rounds, round_enum = opts.round_enum,
            round_time = opts.problem_time, max_total_time = opts.problem_time,
            grammar, max_depth = fam.depth_estimate(n),
            max_size = round(Int, 1.5 * fam.size_estimate(n)),
            max_cost = opts.max_cost, sat_facts = mode)
    end
    return (; r, wall = t)
end

trajectory(r) = [(h.round, h.enumerated, h.scored, h.subsets, h.score) for h in r.history]

function summarise(fam, gran, n, mode, run, ref)
    h = run.r.history
    z3_checks = sum(x.z3_checks for x in h; init = 0)
    z3_time = sum(x.z3_time for x in h; init = 0.0)
    enumerated = sum(x.enumerated for x in h; init = 0)
    search = sum(x.round_wall for x in h; init = 0.0)
    f = isempty(h) ? nothing : h[end].facts
    same = ref === nothing ? true : trajectory(run.r) == trajectory(ref.r)
    return (; problem = "$(fam.name)$(fam.name == "max" ? "_" * gran : "")_$n", mode,
              solved = run.r.solved, rounds = length(h), enumerated,
              wall = run.wall, search, z3_checks, z3_time,
              lemma = f === nothing ? 0 : f.by_lemma,
              witness = f === nothing ? 0 : f.by_witness,
              slots = f === nothing ? 0 : f.slots,
              cache_hits = f === nothing ? 0 : f.cache_hits,
              derive_time = f === nothing ? 0.0 : f.derive_time,
              t_lemma = f === nothing ? 0.0 : f.t_lemma,
              t_witness = f === nothing ? 0.0 : f.t_witness,
              same_trajectory = same)
end

const CSV_HEADER = "problem,mode,equiv,round_enum,solved,rounds,enumerated,wall_s,search_s,z3_checks,z3_time_s," *
                   "slots,by_lemma,by_witness,cache_hits,derive_s,lemma_s,witness_s,same_trajectory_as_off"

csv_line(s, opts) = join([s.problem, s.mode, opts.equiv, opts.round_enum, s.solved, s.rounds,
                          s.enumerated, round(s.wall, digits = 3), round(s.search, digits = 3), s.z3_checks,
                          round(s.z3_time, digits = 3), s.slots, s.lemma, s.witness,
                          s.cache_hits, round(s.derive_time, digits = 3), round(s.t_lemma, digits = 3),
                          round(s.t_witness, digits = 3), s.same_trajectory], ",")

function print_table(rows)
    println()
    @printf("%-20s %-10s %6s %8s %8s %10s %8s %8s %8s %7s %7s %7s %6s\n", "problem", "mode", "solved",
            "wall_s", "search_s", "z3_checks", "z3_s", "x_checks", "x_search", "lemma%", "witn%",
            "witn_s", "same")
    base = Dict{String,Any}()
    for s in rows
        s.mode === :off && (base[s.problem] = s)
        b = get(base, s.problem, nothing)
        ratio(a, c) = (b === nothing || c == 0) ? "-" : @sprintf("%.1f", a / c)
        pct(x) = s.slots == 0 ? "-" : @sprintf("%.0f", 100x / s.slots)
        @printf("%-20s %-10s %6s %8.2f %8.2f %10d %8.2f %8s %8s %7s %7s %7.2f %6s\n", s.problem, s.mode,
                s.solved, s.wall, s.search, s.z3_checks, s.z3_time,
                b === nothing ? "-" : ratio(b.z3_checks, s.z3_checks),
                b === nothing ? "-" : ratio(b.search, s.search),
                pct(s.lemma), pct(s.witness), s.t_witness, s.same_trajectory ? "yes" : "NO")
    end
end

function main(args)
    problems = "max:split:3-6,max:witness:3-5,piecewise:3-6,array_search:3-5"
    modes = ALL_MODES
    opts = (; round_enum = 20_000, rounds = 4, problem_time = 600.0, max_cost = 7.0,
              equiv = "constraint", csv = joinpath(CEGIS_ROOT, "results", "sat_facts", "benchmark.csv"))
    i = 1
    while i <= length(args)
        a = args[i]
        if a == "--problems";        problems = args[i+1]
        elseif a == "--modes";       modes = Symbol.(split(args[i+1], ","))
        elseif a == "--round-enum";  opts = merge(opts, (; round_enum = parse(Int, args[i+1])))
        elseif a == "--rounds";      opts = merge(opts, (; rounds = parse(Int, args[i+1])))
        elseif a == "--problem-time"; opts = merge(opts, (; problem_time = parse(Float64, args[i+1])))
        elseif a == "--max-cost";    opts = merge(opts, (; max_cost = parse(Float64, args[i+1])))
        elseif a == "--equiv";       opts = merge(opts, (; equiv = args[i+1]))
        elseif a == "--csv";         opts = merge(opts, (; csv = args[i+1]))
        else error("unknown argument $a")
        end
        i += 2
    end
    :off in modes || @warn "no `off` run: ratios and the trajectory check need it"
    modes = sort(modes; by = m -> m === :off ? 0 : 1)        # off first: it is the reference
    ENV["EQUIV"] = opts.equiv

    # Warm-up: compile every code path once so the first measured run is not paying JIT.
    let fam = FAMILIES["max"]
        for m in modes
            run_one(fam, "split", 3, m, merge(opts, (; round_enum = 2_000, rounds = 2)))
        end
    end

    mkpath(dirname(opts.csv))
    rows = []
    open(opts.csv, "w") do io
        println(io, CSV_HEADER)
        for (fam, gran, n) in parse_problems(problems)
            ref = nothing
            for m in modes
                run = run_one(fam, gran, n, m, opts)
                m === :off && (ref = run)
                s = summarise(fam, gran, n, m, run, ref)
                push!(rows, s)
                println(io, csv_line(s, opts)); flush(io)
                @printf("  %-20s %-10s solved=%-5s wall=%7.2fs search=%7.2fs z3_checks=%8d same=%s\n",
                        s.problem, m, s.solved, s.wall, s.search, s.z3_checks, s.same_trajectory)
                flush(stdout)
            end
        end
    end
    print_table(rows)
    println("\nCSV: $(opts.csv)")
    bad = [s for s in rows if !s.same_trajectory]
    isempty(bad) || println("\nWARNING: $(length(bad)) run(s) diverged from the `off` trajectory: " *
                            join(unique(s.problem for s in bad), ", "))
end

if abspath(PROGRAM_FILE) == @__FILE__
    main(copy(ARGS))
end
