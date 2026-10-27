#!/usr/bin/env julia
#
# Guard synthesis (idea D) on its own: start from the scored start-type terminals, no
# bottom-up search, and let `guard_completion!` join complementary blocks.
#
# Variants:
#   v1  candidates built and compiled one by one, 25 Z3 verifications per pair
#   v2  candidates filtered on precomputed atom values, pairs that cannot improve the
#       bank skipped, 200 verifications per pair (the default)
#   v3  v2 + disjunctive fallback: ifelse(g1, A, ifelse(g2, A, B)) when no single
#       comparison separates A from B
#   v4  v2 + top-down (decision-tree) completion over the bank when bottom-up stalls
#
# Every full solution is re-verified with the all-or-nothing counterexample query.
#
# Usage:
#   julia --project scripts/benchmark_guard_variants.jl \
#         --problems max:split:4-16,piecewise:3-12 --variants v1,v2,v3 --time 120 \
#         --csv results/recombination/d_variants.csv

CEGIS_ROOT = dirname(@__DIR__)
include(joinpath(CEGIS_ROOT, "scripts", "run_suite.jl"))
using Printf

const VARIANTS = Dict(
    "v1" => (; fast_filter = false, skip_dominated = false, max_verifications = 25,  disjunctive = false, top_down = false),
    "v2" => (; fast_filter = true,  skip_dominated = true,  max_verifications = 200, disjunctive = false, top_down = false),
    "v3" => (; fast_filter = true,  skip_dominated = true,  max_verifications = 200, disjunctive = true,  top_down = false),
    "v4" => (; fast_filter = true,  skip_dominated = true,  max_verifications = 200, disjunctive = false, top_down = true),
)

function run_variant(path, v; time_budget, levels, max_blocks)
    spec = CEX.parse_spec_from_file(path)
    grammar = CEGIS.build_grammar_from_spec(path)
    fs = PS.FactScorer(spec, grammar, CEX.ConstraintSatSolver(spec))
    bank = PS.PartialSolutionBank(length(spec.constraints))
    for r in eachindex(grammar.rules)
        (grammar.types[r] === :Expr && grammar.isterminal[r]) || continue
        p = RuleNode(r)
        PS.record!(bank, p, rulenode2expr(p, grammar), PS.score!(fs, p))
    end
    gs = PS.GuardSynthesizer(fs; v...)
    t = @elapsed e = PS.guard_completion!(gs, bank; time_budget, levels, max_blocks)
    verified = e === nothing ? false :
        CEX.verify_query(CEX.generate_query(spec, PS.candidate_exprs_from_rulenode(spec, grammar, e.program))).status == :unsat
    return (; solved = e !== nothing && verified, built = e !== nothing, verified, time = t,
              best = bank.best.result.n_satisfied, n = bank.best.result.n_total,
              size = e === nothing ? 0 : length(e.program), stats = gs.stats)
end

function main(args)
    problems = "max:split:4-16,max:witness:4-16,piecewise:3-12,array_search:3-15,max:conj:3-4"
    variants = ["v1", "v2", "v3", "v4"]
    time_budget = 120.0; levels = 8; max_blocks = 40
    csv = joinpath(CEGIS_ROOT, "results", "recombination", "d_variants.csv")
    i = 1
    while i <= length(args)
        a = args[i]
        if a == "--problems";   problems = args[i+1]
        elseif a == "--variants"; variants = String.(split(args[i+1], ","))
        elseif a == "--time";   time_budget = parse(Float64, args[i+1])
        elseif a == "--levels"; levels = parse(Int, args[i+1])
        elseif a == "--blocks"; max_blocks = parse(Int, args[i+1])
        elseif a == "--csv";    csv = args[i+1]
        else error("unknown argument $a")
        end
        i += 2
    end
    mkpath(dirname(csv))
    # warm-up
    for v in variants
        run_variant(FAMILIES["max"].path(3, "d0", "split"), VARIANTS[v]; time_budget = 10.0, levels, max_blocks)
    end
    open(csv, "w") do io
        println(io, "family,n,variant,solved,verified,time_s,best,n_constraints,size,pairs,found,found_disjunctive,banked,failed,guards_considered,z3_verifications")
        for item in split(problems, ",")
            parts = split(item, ":")
            fam = FAMILIES[parts[1]]
            gran = length(parts) == 3 ? String(parts[2]) : "split"
            label = fam.name == "max" ? "max_$gran" : fam.name
            lo, hi = parse.(Int, split(parts[end], "-"))
            for v in variants
                failures = 0
                for n in lo:hi
                    r = run_variant(fam.path(n, "d0", gran), VARIANTS[v]; time_budget, levels, max_blocks)
                    s = r.stats
                    println(io, join([label, n, v, r.solved, r.verified, round(r.time, digits = 3), r.best, r.n,
                                      r.size, s.pairs_tried, s.found, s.found_disjunctive, s.banked, s.failed,
                                      s.guards_considered, s.z3_verifications], ","))
                    flush(io)
                    @printf("  %-14s n=%-3d %s solved=%-5s t=%7.2fs best=%d/%d\n", label, n, v, r.solved, r.time, r.best, r.n)
                    flush(stdout)
                    failures = r.solved ? 0 : failures + 1
                    failures >= 2 && break
                end
            end
        end
    end
    println("\nCSV: $csv")
end

if abspath(PROGRAM_FILE) == @__FILE__
    main(copy(ARGS))
end
