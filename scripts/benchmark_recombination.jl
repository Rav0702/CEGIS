#!/usr/bin/env julia
#
# Benchmark ideas B (scorer-steered ifelse recombination) and D (guard synthesis).
# ================================================================================
# Runs every configuration on the same problems, independent regime (no seeds carried
# between problems), and records whether and how each problem was solved.
#
# Configurations (all on SAT_FACTS=full, which B and D need):
#   base     the seeded bottom-up search as it is
#   bprune   + RECOMBINE=prune   drop ifelse combinations no guard can improve
#   border   + RECOMBINE=order   enumerate them last within their cost tier
#   bmeasure + RECOMBINE=measure classify only (overhead check)
#   d        + GUARD_SYNTH=1     join complementary blocks by synthesised guards
#   dborder  + both d and border
#
# Usage:
#   julia --project scripts/benchmark_recombination.jl --configs base,bprune,border \
#         --problems max:split:4-7,piecewise:3-7 --round-enum 20000 --rounds 4 \
#         --problem-time 300 --csv results/recombination/b_fixed.csv
#   julia --project scripts/benchmark_recombination.jl --configs base,d --problems micro:abs_value.easy+sign_function.hard
#   julia --project scripts/benchmark_recombination.jl --configs base,d --climb \
#         --problems max:split:3-16 --problem-time 120 --csv results/recombination/d_climb.csv
#
# --climb stops a family range for a configuration after two consecutive failures.

CEGIS_ROOT = dirname(@__DIR__)
include(joinpath(CEGIS_ROOT, "scripts", "run_suite.jl"))
using Printf

const CONFIGS = Dict(
    "base"     => (; recombine = :off,     guard_synth = false),
    "bmeasure" => (; recombine = :measure, guard_synth = false),
    "bprune"   => (; recombine = :prune,   guard_synth = false),
    "border"   => (; recombine = :order,   guard_synth = false),
    "d"        => (; recombine = :off,     guard_synth = true),
    "dborder"  => (; recombine = :order,   guard_synth = true),
)

"""
`family[:granularity]:from-to[/equiv[/sample]],...` -> [(label, Family, granularity, range,
equiv, sample)]. Equivalence mode and observational sampler default to `--equiv` and
`literals`; give them per range to use each family's best recorded setting.
"""
function parse_ranges(s::AbstractString, default_equiv::AbstractString)
    out = []
    for item0 in split(s, ",")
        bits = split(item0, "/")
        item = bits[1]
        equiv = length(bits) >= 2 ? String(bits[2]) : String(default_equiv)
        sample = length(bits) >= 3 ? String(bits[3]) : "literals"
        parts = split(item, ":")
        if parts[1] in ("formal", "micro")
            # formal:<name>[+<name>...] — single problems from benchmarks/formal/<name>.sl;
            # micro:<dir>.<level>[+...] — benchmarks/micro/<dir>/<level>.sl. Both on the
            # default LIA grammar unless the file declares one, with generous fixed bounds.
            for name in split(parts[2], "+")
                fpath = parts[1] == "formal" ?
                    joinpath(CEGIS_ROOT, "benchmarks", "formal", "$name.sl") :
                    joinpath(CEGIS_ROOT, "benchmarks", "micro", replace(name, "." => "/") * ".sl")
                label = "$(parts[1])_$name"
                fam = Family(label, 0:0, (n, t, g) -> fpath, n -> 12, n -> 6)
                push!(out, (label, fam, "", 0:0, equiv, sample))
            end
            continue
        end
        fam = FAMILIES[parts[1]]
        gran = length(parts) == 3 ? String(parts[2]) : "split"
        lo, hi = parse.(Int, split(parts[end], "-"))
        label = fam.name == "max" ? "max_$gran" : fam.name
        push!(out, (label, fam, gran, lo:hi, equiv, sample))
    end
    return out
end

function run_one(fam::Family, gran::String, n::Int, cfg, opts)
    path = fam.path(n, "d0", gran)
    grammar = CEGIS.build_grammar_from_spec(path)
    GC.gc()
    t = @elapsed r = redirect_stdout(devnull) do
        solve_spec(path;
            rounds = opts.rounds, round_enum = opts.round_enum,
            round_time = opts.problem_time, max_total_time = opts.problem_time,
            grammar, max_depth = fam.depth_estimate(n),
            max_size = round(Int, 1.5 * fam.size_estimate(n)), max_cost = opts.max_cost,
            sat_facts = :full, recombine = cfg.recombine, guard_synth = cfg.guard_synth,
            guard_time = opts.guard_time)
    end
    return (; r, wall = t)
end

const CSV_HEADER = "family,n,equiv,sample,config,solved,solved_by,wall_s,rounds,enumerated,z3_checks,size," *
                   "ite_combos,non_improving,pruned,reordered,guard_pairs,guard_found,guard_banked,guard_s"

function csv_line(label, n, cname, run)
    equiv = get(ENV, "EQUIV", ""); sample = get(ENV, "SAMPLE_MODE", "")
    r = run.r
    h = r.history
    rc = r.recombination; gd = r.guards
    size = r.node isa RuleNode ? length(r.node) : 0
    join([label, n, equiv, sample, cname, r.solved, r.solved_by, round(run.wall, digits = 2), r.round,
          sum(x.enumerated for x in h; init = 0), sum(x.z3_checks for x in h; init = 0), size,
          rc === nothing ? 0 : rc.ite_combos, rc === nothing ? 0 : rc.non_improving,
          rc === nothing ? 0 : rc.pruned, rc === nothing ? 0 : rc.reordered,
          gd === nothing ? 0 : gd.pairs_tried, gd === nothing ? 0 : gd.found,
          gd === nothing ? 0 : gd.banked, gd === nothing ? 0.0 : round(gd.t_total, digits = 2)], ",")
end

function main(args)
    configs = ["base", "bprune", "border"]
    problems = "max:split:4-6"
    opts = (; round_enum = 20_000, rounds = 4, problem_time = 300.0, max_cost = 6.0,
              guard_time = 30.0, equiv = "constraint", climb = false,
              csv = joinpath(CEGIS_ROOT, "results", "recombination", "benchmark.csv"))
    i = 1
    while i <= length(args)
        a = args[i]
        if a == "--configs";          configs = String.(split(args[i+1], ","))
        elseif a == "--problems";     problems = args[i+1]
        elseif a == "--round-enum";   opts = merge(opts, (; round_enum = parse(Int, args[i+1])))
        elseif a == "--rounds";       opts = merge(opts, (; rounds = parse(Int, args[i+1])))
        elseif a == "--problem-time"; opts = merge(opts, (; problem_time = parse(Float64, args[i+1])))
        elseif a == "--guard-time";   opts = merge(opts, (; guard_time = parse(Float64, args[i+1])))
        elseif a == "--max-cost";     opts = merge(opts, (; max_cost = parse(Float64, args[i+1])))
        elseif a == "--equiv";        opts = merge(opts, (; equiv = args[i+1]))
        elseif a == "--csv";          opts = merge(opts, (; csv = args[i+1]))
        elseif a == "--climb";        opts = merge(opts, (; climb = true)); i -= 1
        else error("unknown argument $a")
        end
        i += 2
    end
    for c in configs
        haskey(CONFIGS, c) || error("unknown config $c (one of $(join(sort(collect(keys(CONFIGS))), ", ")))")
    end
    ENV["EQUIV"] = opts.equiv

    # Warm-up: compile every path once so the first measured run does not pay JIT.
    let fam = FAMILIES["max"]
        for c in configs
            run_one(fam, "split", 3, CONFIGS[c], merge(opts, (; round_enum = 2_000, rounds = 2)))
        end
    end

    mkpath(dirname(opts.csv))
    open(opts.csv, "w") do io
        println(io, CSV_HEADER)
        for (label, fam, gran, range, equiv, sample) in parse_ranges(problems, opts.equiv), cname in configs
            ENV["EQUIV"] = equiv
            ENV["SAMPLE_MODE"] = sample
            failures = 0
            for n in range
                run = try
                    run_one(fam, gran, n, CONFIGS[cname], opts)
                catch e
                    # e.g. a spec outside the warm solver's scope, such as (f 0)
                    msg = first(split(sprint(showerror, e), "\n"))
                    @printf("  %-14s n=%-3d %-9s ERROR %s\n", label, n, cname, msg)
                    println(io, join([label, n, get(ENV, "EQUIV", ""), get(ENV, "SAMPLE_MODE", ""),
                                      cname, false, :error], ","))
                    flush(io); flush(stdout)
                    failures += 1
                    opts.climb && failures >= 2 && break
                    continue
                end
                println(io, csv_line(label, n, cname, run)); flush(io)
                r = run.r
                @printf("  %-14s n=%-3d %-9s solved=%-5s by=%-7s wall=%7.2fs rounds=%d\n",
                        label, n, cname, r.solved, r.solved_by, run.wall, r.round)
                flush(stdout)
                failures = r.solved ? 0 : failures + 1
                opts.climb && failures >= 2 && break
            end
        end
    end
    println("\nCSV: $(opts.csv)")
end

if abspath(PROGRAM_FILE) == @__FILE__
    main(copy(ARGS))
end
