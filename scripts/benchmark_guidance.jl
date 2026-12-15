#!/usr/bin/env julia
#
# Does partial satisfaction of the specification guide CEGIS towards a correct program?
# ====================================================================================
# Thesis RQ2 experiments. Every configuration below runs the SAME seeded cost-ordered
# bottom-up iterator with the SAME grammar, cost function, bounds, observational
# equivalence and e-graph constraints; only the piece named in the table changes.
#
#   config  scorer (what "constraint i is satisfied" means)    seeds of round r > 1
#   ------  -------------------------------------------------   ------------------------------
#   U       tests (counterexamples; Z3 only to verify)           none; the cost bound grows by 1
#                                                                 per round (iterative deepening)
#   R       tests                                                random composite programs,
#                                                                 as many as T/P would seed
#   T       tests                                                ranked: top blocks + cover
#   P       proof (Z3 per constraint, for all inputs)            ranked: top blocks + cover
#   Peq     proof, AND the satisfied set is the bank's           ranked
#           equivalence relation (EQUIV=constraint, all families)
#   BC      Peq + FactScorer (C) + prune recombination (B)       ranked — the full system
#   PBC     P + FactScorer (C) + prune recombination (B), no dedup ranked — B/C without profile merging
#   bfs     HerbSearch BFSIterator in a textbook CEGIS loop (external reference)
#
# E1 (is the signal informative?) is computed after every solved run-1 row: each
# start-type subterm of the solution is scored with the proof scorer, next to uniformly
# random programs of the same size; and the solution is checked for the round's seeds.
# E3 (granularity) runs P and Peq on the conjunctive variant of each family ("conj:" keys).
#
# Rows are appended as problems finish and the worker resumes from its CSV (see
# scripts/benchmark_guidance_orchestrate.py).
#
# Usage:
#   julia --project scripts/benchmark_guidance.jl --plan plan.txt --csv rows.csv --e1 e1.csv
#         --progress cur.txt [--problem-time 180] [--round-enum 20000] [--max-cost 6]

CEGIS_ROOT = dirname(@__DIR__)
include(joinpath(CEGIS_ROOT, "scripts", "benchmark_bc.jl"))   # suite, BFS baseline, validation

const GCONFIGS = Dict(
    "bfs" => (; kind = :bfs),
    "U"   => (; kind = :pipeline, scorer = :tests, seeds = :none,   equiv = :none,   sat_facts = :off,  recombine = :off,   single_round = true),
    "R"   => (; kind = :pipeline, scorer = :tests, seeds = :random, equiv = :none,   sat_facts = :off,  recombine = :off,   single_round = false),
    "T"   => (; kind = :pipeline, scorer = :tests, seeds = :ranked, equiv = :none,   sat_facts = :off,  recombine = :off,   single_round = false),
    "P"   => (; kind = :pipeline, scorer = :proof, seeds = :ranked, equiv = :none,   sat_facts = :off,  recombine = :off,   single_round = false),
    "Peq" => (; kind = :pipeline, scorer = :proof, seeds = :ranked, equiv = :family, sat_facts = :off,  recombine = :off,   single_round = false),
    "BC"  => (; kind = :pipeline, scorer = :proof, seeds = :ranked, equiv = :family, sat_facts = :full, recombine = :prune, single_round = false),
    "PBC" => (; kind = :pipeline, scorer = :proof, seeds = :ranked, equiv = :none,   sat_facts = :full, recombine = :prune, single_round = false),
    # RQ3: the bank's equivalence relation on host P. EQ2/EQ3 need the scorer's
    # counterexamples, which SAT_FACTS=record collects without changing what is proved.
    "EQ0" => (; kind = :pipeline, scorer = :proof, seeds = :ranked, equiv = :none,   sat_facts = :off,    recombine = :off, single_round = false),
    "EQ1" => (; kind = :pipeline, scorer = :proof, seeds = :ranked, equiv = :obs,    sat_facts = :off,    recombine = :off, single_round = false),
    "EQ2" => (; kind = :pipeline, scorer = :proof, seeds = :ranked, equiv = :cex,    sat_facts = :record, recombine = :off, single_round = false),
    "EQ3" => (; kind = :pipeline, scorer = :proof, seeds = :ranked, equiv = :mixed,  sat_facts = :record, recombine = :off, single_round = false),
    "EQ4" => (; kind = :pipeline, scorer = :proof, seeds = :ranked, equiv = :spec,   sat_facts = :off,    recombine = :off, single_round = false),
    "EQ5" => (; kind = :pipeline, scorer = :proof, seeds = :ranked, equiv = :family, sat_facts = :off,    recombine = :off, single_round = false),
    # RQ3 follow-up: what happens to a merged program (eqclass: discard | keep3 | verified),
    # EQ1 under other random samples (obs_seed; EQ1 itself uses 1234), and the unseeded host U.
    "EQ1s2" => (; kind = :pipeline, scorer = :proof, seeds = :ranked, equiv = :obs,  sat_facts = :off, recombine = :off, single_round = false, obs_seed = 2),
    "EQ1s3" => (; kind = :pipeline, scorer = :proof, seeds = :ranked, equiv = :obs,  sat_facts = :off, recombine = :off, single_round = false, obs_seed = 3),
    "EQ1k3" => (; kind = :pipeline, scorer = :proof, seeds = :ranked, equiv = :obs,  sat_facts = :off, recombine = :off, single_round = false, eqclass = "keep3"),
    "EQ4k3" => (; kind = :pipeline, scorer = :proof, seeds = :ranked, equiv = :spec, sat_facts = :off, recombine = :off, single_round = false, eqclass = "keep3"),
    "EQ1v"  => (; kind = :pipeline, scorer = :proof, seeds = :ranked, equiv = :obs,  sat_facts = :off, recombine = :off, single_round = false, eqclass = "verified"),
    "EQ4v"  => (; kind = :pipeline, scorer = :proof, seeds = :ranked, equiv = :spec, sat_facts = :off, recombine = :off, single_round = false, eqclass = "verified"),
    "EQ1sm"  => (; kind = :pipeline, scorer = :proof, seeds = :ranked, equiv = :obs,  sat_facts = :off, recombine = :off, single_round = false, eqclass = "smallest"),
    "EQ4sm"  => (; kind = :pipeline, scorer = :proof, seeds = :ranked, equiv = :spec, sat_facts = :off, recombine = :off, single_round = false, eqclass = "smallest"),
    "EQ1vsm" => (; kind = :pipeline, scorer = :proof, seeds = :ranked, equiv = :obs,  sat_facts = :off, recombine = :off, single_round = false, eqclass = "verified+smallest"),
    "EQ1sms2" => (; kind = :pipeline, scorer = :proof, seeds = :ranked, equiv = :obs, sat_facts = :off, recombine = :off, single_round = false, eqclass = "smallest", obs_seed = 2),
    "EQ1sms3" => (; kind = :pipeline, scorer = :proof, seeds = :ranked, equiv = :obs, sat_facts = :off, recombine = :off, single_round = false, eqclass = "smallest", obs_seed = 3),
    # Diagnostic: the signature is computed and the gate consulted, but nothing is ever merged
    # (keep every member), so the search is EQ0's and only the signature's cost differs.
    "EQ1all" => (; kind = :pipeline, scorer = :proof, seeds = :ranked, equiv = :obs, sat_facts = :off, recombine = :off, single_round = false, eqclass = "keep1000000000"),
    "U1sm"   => (; kind = :pipeline, scorer = :tests, seeds = :none,   equiv = :obs,  sat_facts = :off, recombine = :off, single_round = true, eqclass = "smallest"),
    "U0"    => (; kind = :pipeline, scorer = :tests, seeds = :none,   equiv = :none, sat_facts = :off, recombine = :off, single_round = true),
    "U1"    => (; kind = :pipeline, scorer = :tests, seeds = :none,   equiv = :obs,  sat_facts = :off, recombine = :off, single_round = true),
    "U1k3"  => (; kind = :pipeline, scorer = :tests, seeds = :none,   equiv = :obs,  sat_facts = :off, recombine = :off, single_round = true, eqclass = "keep3"),
)

"""The EQUIV value of `solve_spec` for a configuration's `equiv` field."""
equiv_env(e::Symbol) = e === :obs ? "observational" : e === :none ? "none" :
                       e in (:cex, :mixed, :spec) ? String(e) : "constraint"

# RQ3 side tables: one row per problem with the gate's totals, and the sampled merges.
const EQHEADER = "run,family,n,problem,config,relation,reached,merged,merge_rate,n_inputs,exhausted_rounds," *
                 "spec_derived,spec_regions,spec_boundaries,spec_ties,spec_time,n_pairs," *
                 "class_policy,n_extra,n_smaller,obs_seed,v_checks,v_equiv,v_distinct,v_unknown,v_time,sig_time"
const MERGEHEADER = "run,family,n,problem,config,round,type,kept,dropped"

const GHEADER = "run,family,n,problem,config,status,solved,solved_by,wall_s,mono_s,slept_s,enumerations," *
                "distinct,z3_calls,z3_scoring,z3_lemma,z3_verify,tests,size,rounds,best_score,n_constraints," *
                "n_seeds,seed_hits,seed_nodes,pruned,max_cost,solution,note"
const E1HEADER = "run,family,n,problem,config,kind,size,score,n_total"

# ─────────────────────────────────────────────────────────────────────────────
# E3 families: the conjunctive variant of a suite family
# ─────────────────────────────────────────────────────────────────────────────

const CONJ_ROOT = joinpath(CEGIS_ROOT, "benchmarks", "granularity_conj")

"""`conj:<key>` → the suite family `key` with every spec replaced by its conjunctive variant."""
function guidance_family(key::AbstractString)
    startswith(key, "conj:") || return suite_family(String(key))
    base = suite_family(String(key[6:end]))
    path = n -> joinpath(CONJ_ROOT, base.key, basename(base.path(n)))
    return SuiteFamily(String(key), base.source, base.ns, base.climb, path,
                       n -> "conj_" * base.names(n), base.size_est, base.depth_est,
                       base.equiv, base.sample)
end

base_key(key) = startswith(key, "conj:") ? String(key[6:end]) : String(key)

# Bounded cost horizon per family. The SyGuS CLIA array problems come with no grammar; the
# default LIA grammar (constants, *, Bool→Int coercion) puts their solutions beyond cost 6.
family_max_cost(key, default) = startswith(base_key(key), "clia_array") ? max(default, CLIA_ARRAY_COST[]) : default
const CLIA_ARRAY_COST = Ref(6.0)   # pilot: cost 6 suffices once the param-name bug was fixed
const MAX_N = Ref(typemax(Int))     # smoke tests only
const SIZE_FACTOR = Ref(1.5)        # size bound = factor x the expected solution size
const DEPTH_EXTRA = Ref(0)          # depth bound = expected depth + this
# Per-family range of n to run, e.g. "piecewise=4-8,clia_max=4-7" (pilots near the frontier).
# A family not listed runs all its n; the climb still stops after two consecutive failures.
const N_RANGES = Dict{String,UnitRange{Int}}()
function parse_n_ranges!(s::AbstractString)
    for item in split(s, ",", keepempty = false)
        k, r = split(item, "=")
        lo, hi = parse.(Int, split(r, "-"))
        N_RANGES[String(strip(k))] = lo:hi
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# E1: uniform random programs of a given size and type (exact counting)
# ─────────────────────────────────────────────────────────────────────────────

"""Counts of derivation trees by type and size, for uniform sampling by size."""
struct ProgramCounter
    g::Any
    maxsize::Int
    bytype::Dict{Symbol,Vector{BigInt}}         # T => count[size]
    byrule::Vector{Vector{BigInt}}              # r => count[size] of trees rooted at r
    memo::Dict{Tuple{Vector{Symbol},Int,Int},BigInt}
end

function ProgramCounter(g, maxsize::Int)
    types = unique(g.types)
    pc = ProgramCounter(g, maxsize, Dict(T => zeros(BigInt, maxsize) for T in types),
                        [zeros(BigInt, maxsize) for _ in g.rules], Dict{Tuple{Vector{Symbol},Int,Int},BigInt}())
    for s in 1:maxsize
        for r in eachindex(g.rules)
            kids = g.childtypes[r]
            pc.byrule[r][s] = isempty(kids) ? (s == 1 ? 1 : 0) : _ways(pc, kids, 1, s - 1)
        end
        for T in types
            pc.bytype[T][s] = sum((pc.byrule[r][s] for r in eachindex(g.rules) if g.types[r] === T); init = big(0))
        end
    end
    return pc
end

"""Ways for children `kids[j:end]` to have total size `t` (each at least 1). Memoised; only
queried once every count of size ≤ `t` is final."""
function _ways(pc::ProgramCounter, kids, j, t)
    j > length(kids) && return t == 0 ? big(1) : big(0)
    key = (kids, j, t)
    hit = get(pc.memo, key, nothing)
    hit === nothing || return hit
    rest = length(kids) - j
    total = big(0)
    c = get(pc.bytype, kids[j], nothing)
    if c !== nothing
        for s in 1:min(t - rest, length(c))
            c[s] == 0 && continue
            total += c[s] * _ways(pc, kids, j + 1, t - s)
        end
    end
    pc.memo[key] = total
    return total
end

function _pick(rng, weights::Vector{BigInt})
    x = rand(rng, big(1):sum(weights))
    for (i, w) in enumerate(weights)
        x <= w && return i
        x -= w
    end
    error("unreachable")
end

"""A uniformly random tree of type `T` and exactly `s` nodes, or `nothing` if none exists."""
function sample_program(pc::ProgramCounter, rng, T::Symbol, s::Int)
    (s > pc.maxsize || !haskey(pc.bytype, T) || pc.bytype[T][s] == 0) && return nothing
    g = pc.g
    rules = [r for r in eachindex(g.rules) if g.types[r] === T]
    r = rules[_pick(rng, [pc.byrule[r][s] for r in rules])]
    kids = g.childtypes[r]
    isempty(kids) && return RuleNode(r)
    children = RuleNode[]
    t = s - 1
    for j in eachindex(kids)
        rest = length(kids) - j
        opts = collect(1:(t - rest))
        w = BigInt[(c = pc.bytype[kids[j]]; sj <= length(c) ? c[sj] * _ways(pc, kids, j + 1, t - sj) : big(0))
                   for sj in opts]
        sj = opts[_pick(rng, w)]
        push!(children, sample_program(pc, rng, kids[j], sj))
        t -= sj
    end
    return RuleNode(r, children)
end

function _subterms(node::RuleNode, g, T::Symbol, out = RuleNode[])
    HerbGrammar.return_type(g, node) === T && push!(out, node)
    for c in node.children
        c isa RuleNode && _subterms(c, g, T, out)
    end
    return out
end

"""Maximal occurrences of seeds inside `node`: (count, nodes covered)."""
function seed_occurrences(node::RuleNode, seeds::Set{RuleNode})
    node in seeds && return (1, length(node))
    h = 0; c = 0
    for k in node.children
        k isa RuleNode || continue
        a, b = seed_occurrences(k, seeds)
        h += a; c += b
    end
    return (h, c)
end

const E1_RANDOM_PER_SIZE = 3

function e1_rows(runid, fam, n, cname, r, node::RuleNode)
    spec, grammar, css = r.spec, r.grammar, r.css
    score(p) = try
        PS.evaluate_partial_satisfaction(css, PS.candidate_exprs_from_rulenode(spec, grammar, p))
    catch
        nothing
    end
    rows = String[]
    subs = _subterms(node, grammar, :Expr)
    sizes = Set{Int}()
    for p in subs
        res = score(p)
        res === nothing && continue
        push!(sizes, length(p))
        push!(rows, join([runid, fam.key, n, fam.names(n), cname, "sub", length(p), res.n_satisfied, res.n_total], ","))
    end
    pc = ProgramCounter(grammar, maximum(sizes; init = 1))
    rng = MersenneTwister(hash((fam.key, n, cname)) % UInt32)
    for s in sort!(collect(sizes)), _ in 1:E1_RANDOM_PER_SIZE
        p = sample_program(pc, rng, :Expr, s)
        p === nothing && continue
        res = score(p)
        res === nothing && continue
        push!(rows, join([runid, fam.key, n, fam.names(n), cname, "rand", s, res.n_satisfied, res.n_total], ","))
    end
    return rows
end

# ─────────────────────────────────────────────────────────────────────────────
# Running one problem
# ─────────────────────────────────────────────────────────────────────────────

function run_guided(path, fam, n, runid, cfg, opts)
    ENV["EQUIV"] = equiv_env(cfg.equiv)   # Dec 2026: Peq/BC use proven constraints on every family (was fam.equiv)
    ENV["SAMPLE_MODE"] = fam.sample
    ENV["EQ_CLASS"] = get(cfg, :eqclass, "discard")
    ENV["OBS_SEED"] = string(get(cfg, :obs_seed, 1234))
    grammar = CEGIS.build_grammar_from_spec(path)
    z3_0 = CEX.CSAT_CHECK_COUNT[]; en_0 = PS.ENUMERATED_TOTAL[]; sig_0 = SIG_TIME_TOTAL[]
    max_cost = family_max_cost(fam.key, opts.max_cost)
    rng = MersenneTwister(hash((runid, fam.key, n)) % UInt32)
    r = redirect_stdout(devnull) do
        solve_spec(path;
            rounds = 1000,
            round_enum = cfg.single_round ? 1_000_000_000 : opts.round_enum,
            cost_step = cfg.single_round ? 1.0 : 0.0,
            round_time = opts.problem_time, max_total_time = opts.problem_time,
            grammar, max_depth = fam.depth_est(n) + DEPTH_EXTRA[],
            max_size = round(Int, SIZE_FACTOR[] * fam.size_est(n)), max_cost,
            sat_facts = cfg.sat_facts, recombine = cfg.recombine, guard_synth = false,
            scorer_kind = cfg.scorer, seed_mode = cfg.seeds, seed_rng = rng,
            adaptive_rounds = true)
    end
    scoring = CEX.CSAT_CHECK_COUNT[] - z3_0
    h = r.history
    last = isempty(h) ? nothing : h[end]
    facts = (last === nothing || last.facts === nothing) ? nothing : last.facts
    lemma_q = facts === nothing ? 0 : facts.derive_queries
    tests = r.scorer isa PS.TestScorer ? length(r.scorer.tests) : 0
    verify = (r.solved_by === :none ? 0 : 1) + (r.scorer isa PS.TestScorer ? r.scorer.stats.verify_calls : 0)
    node = (r.solved && r.node isa RuleNode) ? r.node : nothing
    seeds = Set{RuleNode}(s for s in r.seeds if s isa RuleNode)
    hits, covered = node === nothing ? (0, 0) : seed_occurrences(node, seeds)
    rc = r.recombination
    eqs = hasproperty(r, :equiv) ? r.equiv : nothing
    sig_time = SIG_TIME_TOTAL[] - sig_0
    return (; eqs, sig_time, reached = sum((x.reached for x in h); init = 0), status = r.solved ? "solved" : "unsolved", solved = r.solved, solved_by = string(r.solved_by),
              enum = PS.ENUMERATED_TOTAL[] - en_0, distinct = r.n_distinct,
              z3 = scoring + lemma_q + verify, z3_scoring = scoring, z3_lemma = lemma_q, z3_verify = verify,
              tests, size = node === nothing ? 0 : length(node), rounds = length(h),
              best = last === nothing ? 0 : last.score, ncons = last === nothing ? 0 : last.n_total,
              n_seeds = length(seeds), seed_hits = hits, seed_nodes = covered,
              pruned = rc === nothing ? 0 : rc.pruned, max_cost,
              solution = node === nothing ? "" : string(r.program), note = "", result = r, node)
end

function run_reference_bfs(path, fam, n, opts)
    x = run_bfs(path, fam, n, opts.problem_time)
    return (; status = x.status, solved = x.solved, solved_by = x.solved_by, enum = x.enum, distinct = x.enum,
              z3 = x.z3, z3_scoring = 0, z3_lemma = 0, z3_verify = x.z3, tests = x.rounds,
              size = x.size, rounds = 0, best = 0, ncons = x.ncons, n_seeds = 0, seed_hits = 0,
              seed_nodes = 0, pruned = 0, max_cost = 0.0,
              solution = x.node === nothing ? "" : string(rulenode2expr(x.node, x.grammar)), note = x.note,
              eqs = nothing, reached = 0,
              result = (; spec = x.spec, grammar = x.grammar, css = x.css), node = x.node)
end

function run_one(fam, n, runid, cname, opts)
    path = fam.path(n)
    cfg = GCONFIGS[String(cname)]
    GC.gc()
    w0 = time(); m0 = time_ns()
    x = cfg.kind === :bfs ? run_reference_bfs(path, fam, n, opts) : run_guided(path, fam, n, runid, cfg, opts)
    wall = time() - w0; mono = (time_ns() - m0) / 1e9
    return merge(x, (; wall, mono, slept = max(0.0, wall - mono)))
end

"""The RQ3 side rows of one finished problem: (equivalence-gate row, sampled merge rows)."""
function eq_rows(runid, fam, n, cname, x)
    e = x.eqs
    e === nothing && return (nothing, String[])
    sp = e.spec
    rate = x.reached == 0 ? 0.0 : e.n_merges / x.reached
    row = join([runid, fam.key, n, fam.names(n), cname, e.relation, x.reached, e.n_merges, round(rate, digits = 4),
                e.n_inputs, e.exhausted_rounds,
                sp === nothing ? "" : sp.n_derived, sp === nothing ? "" : sp.regions,
                sp === nothing ? "" : sp.boundaries, sp === nothing ? "" : sp.ties,
                sp === nothing ? "" : round(sp.time, digits = 3), length(e.pairs),
                get(e, :class_policy, ""), get(e, :n_extra, ""), get(e, :n_smaller, ""), get(e, :obs_seed, ""),
                (v = get(e, :verify, nothing); v === nothing ? ["", "", "", "", ""] :
                    [v.checks, v.equiv, v.distinct, v.unknown, round(v.time, digits = 2)])...,
                round(get(x, :sig_time, 0.0), digits = 2)], ",")
    merges = [join([runid, fam.key, n, fam.names(n), cname, m.round, m.type, _csvsafe(m.kept), _csvsafe(m.dropped)], ",")
              for m in e.pairs]
    return (row, merges)
end

grow(runid, fam, n, cname, x) = join([runid, fam.key, n, fam.names(n), cname, x.status, x.solved, x.solved_by,
    round(x.wall, digits = 2), round(x.mono, digits = 2), round(x.slept, digits = 2), x.enum, x.distinct, x.z3,
    x.z3_scoring, x.z3_lemma, x.z3_verify, x.tests, x.size, x.rounds, x.best, x.ncons, x.n_seeds,
    x.seed_hits, x.seed_nodes, x.pruned, x.max_cost, _csvsafe(x.solution), _csvsafe(x.note)], ",")

# ─────────────────────────────────────────────────────────────────────────────
# Task loop with resume
# ─────────────────────────────────────────────────────────────────────────────

function gwarmup(opts, configs)
    fam = suite_family("clia_max")
    w = merge(opts, (; problem_time = 20.0, round_enum = 2_000))
    for c in configs
        try
            run_one(fam, 3, "0", c, w)
        catch e
            println("warm-up $c failed: ", sprint(showerror, e))
        end
    end
    try
        x = run_one(fam, 3, "0", "P", w)
        x.node === nothing || e1_rows("0", fam, 3, "P", x.result, x.node)
    catch e
        println("warm-up E1 failed: ", sprint(showerror, e))
    end
end

function gwork(opts)
    valid = valid_set(opts.out_valid)
    tasks = [split(strip(l)) for l in eachline(opts.plan) if !isempty(strip(l))]
    isfile(opts.csv) || open(io -> println(io, GHEADER), opts.csv, "w")
    isfile(opts.e1) || open(io -> println(io, E1HEADER), opts.e1, "w")
    isempty(opts.eq) || isfile(opts.eq) || open(io -> println(io, EQHEADER), opts.eq, "w")
    isempty(opts.merges) || isfile(opts.merges) || open(io -> println(io, MERGEHEADER), opts.merges, "w")
    warmed = false
    for (runid, fkey, cname) in tasks
        fam = guidance_family(fkey)
        prior = done_rows(opts.csv, runid, fkey, cname)
        done_ns = Set(first.(prior))
        fails = 0
        for (_, s) in prior
            fails = s ? 0 : fails + 1
        end
        for n in fam.ns
            (base_key(fkey), n) in valid || continue
            n > MAX_N[] && continue
            n in get(N_RANGES, base_key(fkey), n:n) || continue
            isfile(fam.path(n)) || continue
            n in done_ns && continue
            fam.climb && fails >= 2 && break
            if !warmed
                redirect_stdout(devnull) do; gwarmup(opts, unique(String(t[3]) for t in tasks)); end
                warmed = true
            end
            open(opts.progress, "w") do io
                println(io, join([runid, fkey, n, fam.names(n), cname, time()], " "))
            end
            x = nothing
            for attempt in 1:2
                x = try
                    run_one(fam, n, runid, cname, opts)
                catch e
                    msg = first(split(sprint(showerror, e), "\n"))
                    (; status = "error", solved = false, solved_by = "none", wall = 0.0, mono = 0.0, slept = 0.0,
                       enum = 0, distinct = 0, z3 = 0, z3_scoring = 0, z3_lemma = 0, z3_verify = 0, tests = 0, size = 0,
                       rounds = 0, best = 0, ncons = 0, n_seeds = 0, seed_hits = 0, seed_nodes = 0, pruned = 0,
                       max_cost = 0.0, solution = "", note = msg, result = nothing, node = nothing)
                end
                # The laptop slept during an unsolved attempt: its time budget was eaten by the
                # sleep, so run it again once.
                (x.slept > 5 && !x.solved && attempt == 1) || break
                println("[run $runid] $(fam.names(n)) $cname slept $(round(x.slept, digits = 1))s; rerunning")
            end
            if x.slept > 5 && !x.solved
                x = merge(x, (; note = lstrip(x.note * " slept")))
            end
            # E1 on run 1 only (deterministic configs give the same solution every run).
            if x.node !== nothing && x.result !== nothing && runid == "1" && !startswith(fkey, "conj:") &&
               !startswith(String(cname), "EQ") && !(String(cname) in ("U0", "U1", "U1k3", "U1sm"))   # E1 belongs to RQ2
                rows = try
                    e1_rows(runid, fam, n, cname, x.result, x.node)
                catch e
                    println("E1 failed on $(fam.names(n)) $cname: ", sprint(showerror, e)); String[]
                end
                isempty(rows) || open(io -> foreach(l -> println(io, l), rows), opts.e1, "a")
            end
            if !isempty(opts.eq) && hasproperty(x, :eqs)
                erow, mrows = eq_rows(runid, fam, n, cname, x)
                erow === nothing || open(io -> println(io, erow), opts.eq, "a")
                isempty(opts.merges) || isempty(mrows) || open(io -> foreach(l -> println(io, l), mrows), opts.merges, "a")
            end
            open(io -> println(io, grow(runid, fam, n, cname, x)), opts.csv, "a")
            rm(opts.progress; force = true)
            @printf("[run %s] %-28s %-4s %-9s %7.1fs enum=%-9d z3=%-8d size=%-3d seeds=%d/%d\n", runid,
                    fam.names(n), cname, x.status, x.wall, x.enum, x.z3, x.size, x.seed_hits, x.n_seeds)
            flush(stdout)
            fails = x.solved ? 0 : fails + 1
        end
    end
    println("worker: all tasks done")
end

function gmain(args)
    opts = (; plan = "", csv = "", e1 = "", progress = "", eq = "", merges = "",
              out_valid = joinpath(CEGIS_ROOT, "results", "bc_suite"),
              problem_time = 180.0, round_enum = 20_000, max_cost = 6.0)
    i = 1
    while i <= length(args)
        a = args[i]
        if a == "--plan";             opts = merge(opts, (; plan = args[i+1]))
        elseif a == "--csv";          opts = merge(opts, (; csv = args[i+1]))
        elseif a == "--e1";           opts = merge(opts, (; e1 = args[i+1]))
        elseif a == "--progress";     opts = merge(opts, (; progress = args[i+1]))
        elseif a == "--eq";           opts = merge(opts, (; eq = args[i+1]))
        elseif a == "--merges";       opts = merge(opts, (; merges = args[i+1]))
        elseif a == "--valid-dir";    opts = merge(opts, (; out_valid = args[i+1]))
        elseif a == "--problem-time"; opts = merge(opts, (; problem_time = parse(Float64, args[i+1])))
        elseif a == "--round-enum";   opts = merge(opts, (; round_enum = parse(Int, args[i+1])))
        elseif a == "--max-cost";     opts = merge(opts, (; max_cost = parse(Float64, args[i+1])))
        elseif a == "--clia-array-cost"; CLIA_ARRAY_COST[] = parse(Float64, args[i+1])
        elseif a == "--max-n";        MAX_N[] = parse(Int, args[i+1])
        elseif a == "--n-ranges";     parse_n_ranges!(args[i+1])
        elseif a == "--size-factor";  SIZE_FACTOR[] = parse(Float64, args[i+1])
        elseif a == "--depth-extra";  DEPTH_EXTRA[] = parse(Int, args[i+1])
        else error("unknown argument $a")
        end
        i += 2
    end
    gwork(opts)
end

if abspath(PROGRAM_FILE) == @__FILE__
    gmain(copy(ARGS))
end
