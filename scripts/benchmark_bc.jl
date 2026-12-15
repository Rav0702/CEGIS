#!/usr/bin/env julia
#
# B / C comparison against a plain BFS baseline.
# ==============================================
# Configurations:
#   bfs   HerbSearch BFSIterator in a textbook CEGIS loop: a candidate must satisfy every
#         spec constraint on every counterexample input so far (checked with the compiled
#         evaluator), then Z3 verifies it against the whole spec; a failure adds Z3's input.
#   base  the seeded bottom-up partial-satisfaction pipeline, plain scorer (SAT_FACTS=off)
#   C     + FactScorer (SAT_FACTS=full: cache, lemmas, counterexample refutation)
#   B     + RECOMBINE=prune on the plain scorer's Z3 work (SAT_FACTS=record: results and
#         counterexamples are kept for B, but every request is still answered by Z3)
#   BC    + RECOMBINE=prune on SAT_FACTS=full
#
# Every problem runs independently (no seed transfer). Climbing families stop after two
# consecutive failures. Rows are appended to the CSV as problems finish, and the worker
# resumes from that CSV, so scripts/benchmark_bc_orchestrate.py can kill a stuck problem
# and restart the worker.
#
# Usage:
#   julia --project scripts/benchmark_bc.jl --validate [--out results/bc_suite]
#   julia --project scripts/benchmark_bc.jl --plan plan.txt --csv rows.csv --progress cur.txt
#         [--problem-time 120] [--round-enum 20000] [--rounds 4]
#   plan.txt: one task per line, "run family config".

CEGIS_ROOT = dirname(@__DIR__)
include(joinpath(CEGIS_ROOT, "scripts", "iterative_seeded_max.jl"))
include(joinpath(CEGIS_ROOT, "scripts", "bc_suite.jl"))
using Printf

const CONFIGS = Dict(
    "bfs"  => (; kind = :bfs),
    "base" => (; kind = :pipeline, sat_facts = :off,    recombine = :off),
    "C"    => (; kind = :pipeline, sat_facts = :full,   recombine = :off),
    "B"    => (; kind = :pipeline, sat_facts = :record, recombine = :prune),
    "BC"   => (; kind = :pipeline, sat_facts = :full,   recombine = :prune),
)

const HEADER = "run,family,n,problem,config,status,solved,solved_by,wall_s,enumerations,z3_calls," *
               "z3_scoring,z3_lemma,z3_verify,size,rounds,best_score,n_constraints," *
               "gate_reached,ite_combos,non_improving,pruned,fact_lemma,fact_witness,fact_cache_hits,note"

_csvsafe(s) = replace(string(s), "," => ";", "\n" => " ", "\"" => "'")

# ─────────────────────────────────────────────────────────────────────────────
# BFS baseline
# ─────────────────────────────────────────────────────────────────────────────

function _consistent(fs, cand, cexs)
    cons = fs.compiled_constraints
    for w in cexs
        out = PS._eval_or_nothing(cand, w, 0)
        out === nothing && return false
        fs.out_is_int || (out = Int(PS._b(out)))
        for c in cons
            c === nothing && continue
            v = PS._eval_or_nothing(c, w, out)
            v !== nothing && !PS._b(v) && return false
        end
    end
    return true
end

function run_bfs(path::String, fam::SuiteFamily, n::Int, budget::Float64)
    spec = CEX.parse_spec_from_file(path)
    grammar = CEGIS.build_grammar_from_spec(path)
    css = CEX.ConstraintSatSolver(spec)
    # Only used for its compiled constraints and program compiler; no lemmas, no Z3 here.
    fs = PS.FactScorer(spec, grammar, css; use_lemmas = false, use_witnesses = false)
    cexs = Vector{Int}[]
    enum = 0; z3 = 0
    t0 = time()
    it = BFSIterator(grammar, :Expr; max_depth = fam.depth_est(n))
    solved = false; node = nothing; status = "unsolved"
    for p in it
        enum += 1
        time() - t0 > budget && break
        p = CEGIS.HerbConstraints.freeze_state(p)
        if !isempty(cexs)
            cand = PS._compile_program(fs, p)
            cand === nothing && continue          # not evaluable: cannot be a solution here
            _consistent(fs, cand, cexs) || continue
        end
        exprs = try
            PS.candidate_exprs_from_rulenode(spec, grammar, p)
        catch
            continue
        end
        z3 += 1
        v = CEX.verify_query(CEX.generate_query(spec, exprs))
        if v.status === :unsat
            solved = true; node = p; status = "solved"
            break
        elseif v.status === :sat
            w = Int[]
            for nm in fs.free_names
                x = get(v.model, nm, nothing)
                x === nothing && (w = nothing; break)
                push!(w, x isa Bool ? Int(x) : Int(x))
            end
            w === nothing || w in cexs || push!(cexs, w)
        end
    end
    wall = time() - t0
    return (; status, solved, solved_by = solved ? "bfs" : "none", wall, enum, z3,
              z3_scoring = 0, z3_lemma = 0, z3_verify = z3,
              size = node === nothing ? 0 : length(node), rounds = length(cexs),
              best = 0, ncons = length(spec.constraints), gate = 0,
              ite = 0, ni = 0, pruned = 0, flemma = 0, fwit = 0, fcache = 0, note = "cex=$(length(cexs))",
              node, spec, grammar, css)
end

# ─────────────────────────────────────────────────────────────────────────────
# Pipeline configurations
# ─────────────────────────────────────────────────────────────────────────────

function run_pipeline(path::String, fam::SuiteFamily, n::Int, cfg, opts)
    ENV["EQUIV"] = fam.equiv
    ENV["SAMPLE_MODE"] = fam.sample
    grammar = CEGIS.build_grammar_from_spec(path)
    z3_0 = CEX.CSAT_CHECK_COUNT[]; en_0 = PS.ENUMERATED_TOTAL[]; gate_0 = SIG_CALLS_TOTAL[]
    t = @elapsed r = redirect_stdout(devnull) do
        solve_spec(path;
            rounds = opts.rounds, round_enum = opts.round_enum,
            round_time = opts.problem_time, max_total_time = opts.problem_time,
            grammar, max_depth = fam.depth_est(n),
            max_size = round(Int, 1.5 * fam.size_est(n)), max_cost = opts.max_cost,
            sat_facts = cfg.sat_facts, recombine = cfg.recombine, guard_synth = false)
    end
    scoring = CEX.CSAT_CHECK_COUNT[] - z3_0
    h = r.history
    last = isempty(h) ? nothing : h[end]
    rc = r.recombination
    # Facts and lemma queries: the scorer is not returned, so read its last snapshot.
    facts = (last === nothing || last.facts === nothing) ? nothing : last.facts
    lemma_q = facts === nothing ? 0 : facts.derive_queries
    # finish() runs one full-spec verification query whenever a candidate claims 100 %.
    verify = r.solved_by === :none ? 0 : 1
    return (; status = r.solved ? "solved" : "unsolved", solved = r.solved,
              solved_by = string(r.solved_by), wall = t,
              enum = PS.ENUMERATED_TOTAL[] - en_0,
              z3 = scoring + lemma_q + verify, z3_scoring = scoring, z3_lemma = lemma_q, z3_verify = verify,
              size = (r.solved && r.node isa RuleNode) ? length(r.node) : 0,
              rounds = r.round,
              best = last === nothing ? 0 : last.score, ncons = last === nothing ? 0 : last.n_total,
              gate = SIG_CALLS_TOTAL[] - gate_0,
              ite = rc === nothing ? 0 : rc.ite_combos, ni = rc === nothing ? 0 : rc.non_improving,
              pruned = rc === nothing ? 0 : rc.pruned,
              flemma = facts === nothing ? 0 : facts.by_lemma,
              fwit = facts === nothing ? 0 : facts.by_witness,
              fcache = facts === nothing ? 0 : facts.cache_hits, note = "")
end

function run_problem(fam::SuiteFamily, n::Int, cname::AbstractString, opts)
    path = fam.path(n)
    cfg = CONFIGS[String(cname)]
    GC.gc()
    return cfg.kind === :bfs ? run_bfs(path, fam, n, opts.problem_time) :
                               run_pipeline(path, fam, n, cfg, opts)
end

row(runid, fam, n, cname, x) = join([runid, fam.key, n, fam.names(n), cname, x.status, x.solved, x.solved_by,
    round(x.wall, digits = 2), x.enum, x.z3, x.z3_scoring, x.z3_lemma, x.z3_verify, x.size, x.rounds,
    x.best, x.ncons, x.gate, x.ite, x.ni, x.pruned, x.flemma, x.fwit, x.fcache, _csvsafe(x.note)], ",")

# ─────────────────────────────────────────────────────────────────────────────
# Validation: which suite problems are in scope for every configuration
# ─────────────────────────────────────────────────────────────────────────────

function validate(outdir)
    mkpath(outdir)
    path_csv = joinpath(outdir, "validation.csv")
    open(path_csv, "w") do io
        println(io, "family,n,problem,ok,n_constraints,grammar_rules,lemmas,unevaluable_constraints,reason")
        for fam in SUITE, n in fam.ns
            p = fam.path(n)
            ok = false; ncons = 0; nrules = 0; nlem = 0; unev = 0; reason = ""
            try
                isfile(p) || error("missing file")
                spec = CEX.parse_spec_from_file(p)
                length(spec.synth_funs) == 1 || error("$(length(spec.synth_funs)) synth-funs")
                ncons = length(spec.constraints)
                ncons >= 2 || error("single constraint (conjunctive spec, excluded)")
                g = CEGIS.build_grammar_from_spec(p)
                nrules = length(g.rules)
                css = CEX.ConstraintSatSolver(spec)
                fs = redirect_stdout(devnull) do
                    PS.FactScorer(spec, g, css)
                end
                nlem = fs.stats.n_lemmas
                unev = count(isnothing, fs.compiled_constraints)
                PS.RecombinationPolicy(fs, :prune)
                ok = true
            catch e
                reason = first(split(sprint(showerror, e), "\n"))
            end
            println(io, join([fam.key, n, fam.names(n), ok, ncons, nrules, nlem, unev, _csvsafe(reason)], ","))
            @printf("%-18s %-26s %-5s cons=%-3d rules=%-3d lemmas=%-3d %s\n", fam.key, fam.names(n), ok, ncons, nrules, nlem, reason)
            flush(io); flush(stdout)
        end
    end
    println("validation: $path_csv")
end

function valid_set(outdir)
    s = Set{Tuple{String,Int}}()
    for l in eachline(joinpath(outdir, "validation.csv"))
        startswith(l, "family,") && continue
        f = split(l, ",")
        f[4] == "true" && push!(s, (String(f[1]), parse(Int, f[2])))
    end
    return s
end

# ─────────────────────────────────────────────────────────────────────────────
# Task loop with resume
# ─────────────────────────────────────────────────────────────────────────────

"""Rows already in the CSV for (run, family, config), in file order."""
function done_rows(csv, runid, fkey, cname)
    out = Tuple{Int,Bool}[]
    isfile(csv) || return out
    for l in eachline(csv)
        startswith(l, "run,") && continue
        f = split(l, ",")
        length(f) >= 7 || continue
        (f[1] == runid && f[2] == fkey && f[5] == cname) || continue
        push!(out, (parse(Int, f[3]), f[7] == "true"))
    end
    return out
end

function warmup(opts)
    fam = suite_family("max_split")
    w = merge(opts, (; problem_time = 30.0, round_enum = 2_000, rounds = 2))
    for c in ("bfs", "base", "C", "B", "BC")
        try
            run_problem(fam, 3, c, w)
        catch e
            println("warm-up $c failed: ", sprint(showerror, e))
        end
    end
end

function work(opts)
    valid = valid_set(opts.out)
    tasks = [split(strip(l)) for l in eachline(opts.plan) if !isempty(strip(l))]
    isfile(opts.csv) || open(io -> println(io, HEADER), opts.csv, "w")
    warmed = false
    for (runid, fkey, cname) in tasks
        fam = suite_family(fkey)
        prior = done_rows(opts.csv, runid, fkey, cname)
        done_ns = Set(first.(prior))
        fails = 0
        for (_, s) in prior
            fails = s ? 0 : fails + 1
        end
        for n in fam.ns
            (fkey, n) in valid || continue
            n in done_ns && continue
            fam.climb && fails >= 2 && break
            if !warmed
                redirect_stdout(devnull) do; warmup(opts); end
                warmed = true
            end
            open(opts.progress, "w") do io
                println(io, join([runid, fkey, n, fam.names(n), cname, time()], " "))
            end
            x = try
                run_problem(fam, n, cname, opts)
            catch e
                msg = first(split(sprint(showerror, e), "\n"))
                (; status = "error", solved = false, solved_by = "none", wall = 0.0, enum = 0, z3 = 0,
                   z3_scoring = 0, z3_lemma = 0, z3_verify = 0, size = 0, rounds = 0, best = 0, ncons = 0,
                   gate = 0, ite = 0, ni = 0, pruned = 0, flemma = 0, fwit = 0, fcache = 0, note = msg)
            end
            open(io -> println(io, row(runid, fam, n, cname, x)), opts.csv, "a")
            rm(opts.progress; force = true)
            @printf("[run %s] %-26s %-5s %-9s %7.1fs enum=%-8d z3=%-8d size=%d\n", runid, fam.names(n), cname,
                    x.status, x.wall, x.enum, x.z3, x.size)
            flush(stdout)
            fails = x.solved ? 0 : fails + 1
        end
    end
    println("worker: all tasks done")
end

function main(args)
    opts = (; plan = "", csv = "", progress = "", out = joinpath(CEGIS_ROOT, "results", "bc_suite"),
              problem_time = 120.0, round_enum = 20_000, rounds = 4, max_cost = 6.0, validate = false)
    i = 1
    while i <= length(args)
        a = args[i]
        if a == "--validate";        opts = merge(opts, (; validate = true)); i += 1; continue
        elseif a == "--plan";        opts = merge(opts, (; plan = args[i+1]))
        elseif a == "--csv";         opts = merge(opts, (; csv = args[i+1]))
        elseif a == "--progress";    opts = merge(opts, (; progress = args[i+1]))
        elseif a == "--out";         opts = merge(opts, (; out = args[i+1]))
        elseif a == "--problem-time"; opts = merge(opts, (; problem_time = parse(Float64, args[i+1])))
        elseif a == "--round-enum";  opts = merge(opts, (; round_enum = parse(Int, args[i+1])))
        elseif a == "--rounds";      opts = merge(opts, (; rounds = parse(Int, args[i+1])))
        elseif a == "--max-cost";    opts = merge(opts, (; max_cost = parse(Float64, args[i+1])))
        else error("unknown argument $a")
        end
        i += 2
    end
    opts.validate && return validate(opts.out)
    work(opts)
end

if abspath(PROGRAM_FILE) == @__FILE__
    main(copy(ARGS))
end
