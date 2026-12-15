#!/usr/bin/env julia
#
# Iterative seeded synthesis via partial specification satisfaction.
# ==================================================================
# Finds the highest max_N solvable by repeated rounds of:
#   1. enumerate candidates bottom-up (cost-ordered), scoring each by how many
#      spec constraints it satisfies universally (in-process Z3, one
#      check-sat-assuming per constraint),
#   2. bank the smallest program per satisfied-constraint-subset,
#   3. seed the next round's bottom-up iterator with the best composite
#      building blocks (as cost-1 atoms), so `combine` grows programs on top
#      of them instead of rebuilding from scratch.
# A candidate satisfying every constraint universally IS a verified solution;
# it is additionally re-checked through the standard counterexample query.
#
# Usage: julia --project scripts/iterative_seeded_max.jl [N ...]   (default: 5)

CEGIS_ROOT = dirname(@__DIR__)
push!(LOAD_PATH, joinpath(CEGIS_ROOT, "src"))

using HerbCore, HerbGrammar, HerbSearch, HerbInterpret
using Random
include(joinpath(CEGIS_ROOT, "src", "CEGIS.jl"))

const PS = CEGIS.PartialSat
const CEX = CEGIS.CEXGeneration

# Observational-equivalence signature: evaluate a candidate on a fixed sample of
# inputs and return the output vector. The bottom-up iterator hashes this and
# keeps only ONE program per distinct behavior — collapsing the bank so `combine`
# doesn't blow up into a cartesian product of behaviorally-identical programs.
# This is what makes higher cost bounds tractable.

"""The fixed observational sample (relation EQ1 of RQ3), keyed by free-variable names."""
obs_seed() = parse(Int, get(ENV, "OBS_SEED", "1234"))   # RQ3: EQ1 under several random samples

function base_samples(spec; n_samples::Int=32, seed::Int=obs_seed())
    # Sample construction lives in PartialSat/ObservationalSamples.jl, where it is
    # covered by tests; what the sample can distinguish decides what the bank keeps,
    # and SAMPLE_MODE=uniform|literals trades resolution against bank collapse.
    mode = Symbol(get(ENV, "SAMPLE_MODE", "literals"))
    return PS.observational_samples(spec; n_samples, rng = MersenneTwister(seed), mode)
end

function make_program_to_outputs(spec, grammar; n_samples::Int=32, seed::Int=obs_seed(),
                                 inputs::Union{Nothing,Vector{Dict{Symbol,Any}}}=nothing)
    raw = inputs === nothing ? base_samples(spec; n_samples, seed) : inputs
    samples = PS.samples_for_params(spec, raw)
    n_in = length(samples)
    return function (prog::RuleNode)
        out = Vector{Any}(undef, n_in)
        for (k, inp) in enumerate(samples)
            out[k] = try
                execute_on_input(grammar, prog, inp)
            catch
                nothing   # erroring programs collapse together (pruned to one)
            end
        end
        out
    end
end

# Bias costs so conditionals/comparisons surface early in the cost ordering.
function rule_costs_with_bias(grammar)
    costs = fill(1.0, length(grammar.rules))
    for (i, rule) in enumerate(grammar.rules)
        (rule isa Expr && rule.head === :call) || continue
        op = rule.args[1]
        op === :ifelse && (costs[i] = 0.2)
        op in (:<, :>, :<=, :>=, :(==)) && (costs[i] = 0.5)
    end
    costs
end

"""
Best composite building blocks to seed the next round: top `top_k` bank entries
by (constraints satisfied, then smaller), plus the greedy complementary cover.
"""
function select_seeds(bank::PS.PartialSolutionBank; top_k::Int=20)::Vector{RuleNode}
    blocks = [e for e in PS.building_blocks(bank) if e.size > 1 && e.program isa RuleNode]
    seeds = RuleNode[]
    for e in blocks[1:min(top_k, length(blocks))]
        push!(seeds, e.program)
    end
    cover = PS.complementary_cover(bank)
    if cover !== nothing
        for e in cover
            e.size > 1 && e.program isa RuleNode && !(e.program in seeds) && push!(seeds, e.program)
        end
    end
    seeds
end


"""Print the best program found at the end of each round of one problem."""

# ---------------------------------------------------------------------------
# Equivalence signatures for the bottom-up bank.
#
# The iterator dedups bank insertions by hashing whatever `program_to_outputs`
# returns, per return type. That hook is agnostic about what the vector means, so
# it can carry either notion of equivalence:
#
#   :observational — the program's outputs on a fixed sample of inputs (behaviour).
#   :constraint    — WHICH spec constraints the program satisfies universally,
#                    proved per constraint by Z3. This is predicate abstraction
#                    over the specification used as the equivalence relation.
#   :both          — the pair, i.e. the constraint subset refined by behaviour.
#
# Counters below make the drops measurable, which the observational path never was.
const SIG_CALLS = Ref(0)      # candidates that reached the equivalence gate
const SIG_DUPES = Ref(0)      # of those, ones whose signature was already seen
const SIG_TIME  = Ref(0.0)    # time spent computing signatures
const SIG_ERRORS = Ref(0)     # candidates whose signature could not be computed
const SIG_CALLS_TOTAL = Ref(0) # SIG_CALLS summed over rounds and problems (never reset here)
const SIG_TIME_TOTAL = Ref(0.0) # SIG_TIME summed over rounds and problems (never reset here)

function reset_sig_counters!()
    SIG_CALLS[] = 0; SIG_DUPES[] = 0; SIG_TIME[] = 0.0; SIG_ERRORS[] = 0
end

"""
    RoundDeadlineReached

Thrown out of the equivalence-signature hook once a round's wall-clock budget is gone.

`guided_partial_search` tests its own budget between *yielded* candidates, which does
not bound a round: the bottom-up iterator computes a signature for every combination it
considers and keeps only the first of each equivalence class, so once the gate starts
rejecting nearly everything the iterator can spin for an unbounded time without yielding
anything at all — piecewise_10 sat at 100 % CPU for 13 minutes against a 300 s cap, with
flat memory and no progress line, in both the e-graph-on and e-graph-off configurations.

The signature hook is the one piece of our code that runs on every combination, so the
deadline is enforced there and unwinds the round. Whatever the bank accepted before the
throw is kept, so the round still contributes its building blocks.
"""
struct RoundDeadlineReached <: Exception
    elapsed::Float64
end

"""Absolute `time()` after which the current round must stop enumerating, and when it
started. Set by `solve_spec` per round; `Inf` disables the check."""
const ROUND_DEADLINE = Ref(Inf)
const ROUND_STARTED  = Ref(0.0)

function arm_round_deadline!(seconds::Float64)
    ROUND_STARTED[]  = time()
    ROUND_DEADLINE[] = isfinite(seconds) ? time() + seconds : Inf
    PS.set_combine_deadline!(seconds)      # the same budget, checked inside combine
    return nothing
end

disarm_round_deadline!() = (ROUND_DEADLINE[] = Inf; PS.set_combine_deadline!(Inf); nothing)

@inline function check_round_deadline()
    if time() > ROUND_DEADLINE[]
        throw(RoundDeadlineReached(time() - ROUND_STARTED[]))
    end
    return nothing
end

# The merge log, the gate mirror and the per-round inputs of the RQ3 relations live in
# src/PartialSat/EquivalenceRelations.jl, where they are tested.
const MergeLog = PS.MergeLog
const log_merge! = PS.log_merge!
const merge_pairs_smt = PS.merge_pairs_smt
const OUTPUT_RELATIONS = PS.OUTPUT_RELATIONS
const round_inputs = PS.round_inputs

"""
    make_program_to_signature(spec, grammar, css; mode)

Build the `program_to_outputs` function for the iterator. `mode` is one of
`:observational`, `:constraint`, `:both`, `:none` (env var EQUIV), or one of the RQ3
input relations `:cex`, `:mixed`, `:spec`, which are observational equivalence on the
given `inputs`. A fresh signature function is built for every round (its counters and
representatives belong to that round's bank); `merge_log` records the merges it makes.

Note on types: only programs of the start type carry a meaningful constraint
signature — a boolean guard is not a candidate for the synthesised function, so
scoring it is undefined. Guards therefore keep behavioural signatures in every
mode; otherwise every guard in the grammar would collapse into a single bank
entry and the search could not build conditions at all.
"""
function make_program_to_signature(spec, grammar, css; mode::Symbol=:observational,
                                   n_samples::Int=32, seed::Int=obs_seed(), scorer=nothing,
                                   inputs::Union{Nothing,Vector{Dict{Symbol,Any}}}=nothing,
                                   merge_log::Union{Nothing,MergeLog}=nothing,
                                   gate::Union{Nothing,PS.ClassGate}=nothing)
    obs = make_program_to_outputs(spec, grammar; n_samples, seed,
                                  inputs = mode in (:cex, :mixed, :spec) ? inputs : nothing)
    # One representative per (return type, signature): the iterator's bank keeps exactly
    # the first program to reach its gate with a given signature, so this mirrors it.
    # The class policy (EQ_CLASS) decides what happens to a program whose signature is
    # already in the bank: discard it (default), keep up to k per class, or discard only
    # Z3-proved duplicates. The gate returns the signature the iterator should see.
    gate === nothing && (gate = PS.ClassGate(; merge_log))
    function count_and_return(sig, T, prog)
        SIG_CALLS[] += 1
        SIG_CALLS_TOTAL[] += 1
        sig2, merged = PS.gate!(gate, T, sig, prog)
        merged && (SIG_DUPES[] += 1)
        return sig2
    end

    # :none — no equivalence at all. The iterator still needs the hook to enforce the
    # round deadline (see RoundDeadlineReached), so every program gets a fresh, unique
    # signature: nothing is ever "already seen", and the bank keeps every syntax tree.
    mode === :none && return function (prog::RuleNode)
        check_round_deadline()
        SIG_CALLS[] += 1
        SIG_CALLS_TOTAL[] += 1
        return Any[SIG_CALLS_TOTAL[]]
    end

    mode in OUTPUT_RELATIONS && return function (prog::RuleNode)
        check_round_deadline()
        _t = time(); sig = obs(prog); _dt = time() - _t; SIG_TIME[] += _dt; SIG_TIME_TOTAL[] += _dt
        return count_and_return(sig, HerbGrammar.return_type(grammar, prog), prog)
    end

    return function (prog::RuleNode)
        check_round_deadline()
        _t = time()
        T = HerbGrammar.return_type(grammar, prog)
        sig = if T !== :Expr
            obs(prog)                       # guards: behaviour, as explained above
        else
            try
                exprs = PS.candidate_exprs_from_rulenode(spec, grammar, prog)
                r = scorer === nothing ? PS.evaluate_partial_satisfaction(css, exprs) :
                                         PS.score!(scorer, prog, exprs)
                mode === :both ? Any[Any[r.satisfied...]..., obs(prog)...] :
                                 Any[r.satisfied...]
            catch
                SIG_ERRORS[] += 1
                Any[:unscorable]
            end
        end
        _dt = time() - _t; SIG_TIME[] += _dt; SIG_TIME_TOTAL[] += _dt
        return count_and_return(sig, T, prog)
    end
end

"""Print the best program found at the end of each round of one problem."""
function print_history(name::AbstractString, history::Vector{NamedTuple})
    println("\n   $name — best program per round:")
    isempty(history) && (println("     (no round completed)"); return)
    for h in history
        println("     round $(h.round): $(h.score)/$(h.n_total) constraints  size=$(h.size)  " *
                "enum=$(h.enumerated)  t=$(round(h.elapsed, digits=1))s")
        println("        $(h.expr === nothing ? "-" : h.expr)")
    end
end

"""
    make_fact_scorer(spec, grammar, css, mode) -> Union{Nothing, PS.FactScorer}

`SAT_FACTS` modes: `off` (plain scorer, the historical behaviour), `cache` (results
cached per program, nothing inferred), `lemmas` (cache + lemma inference),
`witnesses` (cache + stored counterexamples), `full` (all three), `record` (plain Z3
work, but results and counterexamples kept for idea B).
"""
function make_fact_scorer(spec, grammar, css, mode::Symbol)
    mode === :off && return nothing
    mode in (:cache, :lemmas, :witnesses, :full, :record) ||
        error("SAT_FACTS must be off, cache, lemmas, witnesses, full or record; got $mode")
    # :record is the plain scorer's Z3 work (no cache answers, no lemmas, no refutation by
    # stored counterexamples) that still records results and counterexamples, so idea B
    # can run without idea C.
    fs = PS.FactScorer(spec, grammar, css;
        use_lemmas = mode in (:lemmas, :full), use_witnesses = mode in (:witnesses, :full),
        answer_from_cache = mode !== :record, collect_witnesses = mode === :record,
        verbose = true)
    println("   fact scorer: SAT_FACTS=$mode")
    return fs
end

"""
    make_recombination(scorer, recombine, guard_synth) -> (policy, guard_synthesizer)

`RECOMBINE` = off | measure | prune | order (idea B, src/PartialSat/Recombination.jl) and
`GUARD_SYNTH` = 0 | 1 (idea D, src/PartialSat/GuardSynthesis.jl). Both read the fact
scorer's satisfied sets and counterexample pool, so both need SAT_FACTS other than off.
"""
function make_recombination(scorer, recombine::Symbol, guard_synth::Bool)
    recombine in (:off, :measure, :prune, :order) ||
        error("RECOMBINE must be off, measure, prune or order; got $recombine")
    (recombine !== :off || guard_synth) && scorer === nothing &&
        error("RECOMBINE/GUARD_SYNTH need the fact scorer: set SAT_FACTS (e.g. full)")
    policy = recombine === :off ? nothing : PS.RecombinationPolicy(scorer, recombine)
    policy === nothing || println("   recombination: $recombine " *
        "($(length(policy.selection_rules)) ifelse rule(s) classified)")
    gsynth = nothing
    if guard_synth
        gsynth = try
            PS.GuardSynthesizer(scorer)
        catch e
            println("   guard synthesis: unavailable for this grammar ($(sprint(showerror, e)))")
            nothing
        end
        gsynth === nothing || println("   guard synthesis: on ($(length(gsynth.guard_rules)) comparison rule(s))")
    end
    return policy, gsynth
end

"""Run one guard-completion phase and print what it did."""
function run_guard_completion(gsynth, bank, budget, label)
    before = PS.snapshot_stats(gsynth.stats)
    t = @elapsed full = PS.guard_completion!(gsynth, bank; time_budget = budget,
        max_blocks = _envi("GUARD_BLOCKS", 40), levels = _envi("GUARD_LEVELS", 8))
    now = PS.snapshot_stats(gsynth.stats)
    d(f) = getfield(now, f) - getfield(before, f)
    println("   guard synthesis ($label): $(round(t, digits = 2))s, pairs=$(d(:pairs_tried)) " *
            "joined=$(d(:found)) banked=$(d(:banked)) infeasible=$(d(:infeasible_examples) + d(:infeasible_z3)) " *
            "failed=$(d(:failed)) z3=$(d(:z3_verifications))  best=$(bank.best === nothing ? "-" :
            "$(bank.best.result.n_satisfied)/$(bank.best.result.n_total)")" *
            (full === nothing ? "" : "  → FULL: $(full.expr)"))
    flush(stdout)
    return full
end

"""Per-round Z3 usage, and how the fact scorer decided constraints (when enabled)."""
function print_fact_stats(scorer, before, z3_checks, z3_time, round_wall)
    line = "   z3: $(z3_checks) per-constraint checks, $(round(z3_time, digits = 2))s of $(round(round_wall, digits = 1))s round"
    if scorer isa PS.TestScorer
        st = scorer.stats
        line *= "  |  tests: $(length(scorer.tests)) counterexample test(s), $(st.verify_calls) verification(s), " *
                "$(st.calls) request(s), $(st.not_evaluable) not evaluable"
    elseif scorer !== nothing
        now = PS.snapshot(scorer.stats)
        d(f) = getfield(now, f) - getfield(before, f)
        slots = d(:slots)
        pct(x) = slots == 0 ? "0%" : string(round(100 * x / slots, digits = 1), "%")
        line *= "  |  facts: requests=$(d(:calls)) cache-hits=$(d(:cache_hits)) scored=$(d(:fresh)) " *
                "slots=$slots lemma=$(d(:by_lemma)) ($(pct(d(:by_lemma)))) " *
                "witness=$(d(:by_witness)) ($(pct(d(:by_witness)))) z3=$(d(:z3_checks)) ($(pct(d(:z3_checks)))) " *
                "child-misses=$(d(:child_misses)) pool=$(length(scorer.witnesses)) " *
                "t[lemma/witness/z3]=$(round(d(:t_lemma), digits = 2))/$(round(d(:t_witness), digits = 2))/$(round(d(:t_z3), digits = 2))s"
    end
    println(line)
    flush(stdout)
end

function solve_spec(path::String; rounds::Int, round_enum::Int, round_time::Float64,
                    max_depth::Int, max_size::Int, max_cost::Float64, top_k::Int=20,
                    max_total_time::Float64=Inf, grammar=nothing,
                    initial_seeds::Vector{RuleNode}=RuleNode[],
                    sat_facts::Symbol=Symbol(get(ENV, "SAT_FACTS", "off")),
                    recombine::Symbol=Symbol(get(ENV, "RECOMBINE", "off")),
                    guard_synth::Bool=get(ENV, "GUARD_SYNTH", "0") == "1",
                    guard_time::Float64=_envf("GUARD_TIME", 30.0),
                    scorer_kind::Symbol=:proof, seed_mode::Symbol=:ranked,
                    seed_rng=nothing, adaptive_rounds::Bool=false, cost_step::Float64=0.0)
    # scorer_kind  :proof — per-constraint satisfaction proved by Z3 (the method under study)
    #              :tests — per-constraint satisfaction on counterexample tests (TestScorer)
    # seed_mode    :ranked — seeds are the top building blocks + complementary cover
    #              :random — the same NUMBER of seeds, drawn uniformly from every composite
    #                        program scored so far (needs `seed_rng`)
    #              :none   — no seeds: every round starts from the grammar terminals
    # cost_step    round r searches up to max_cost + (r-1)·cost_step (iterative cost deepening;
    #              0 keeps the bound fixed). The unguided baseline uses it, because without
    #              seeds a fixed bound caps what is reachable at all.
    # adaptive_rounds — a round whose seeds equal the previous round's would re-enumerate
    #              the same programs; instead its enumeration budget doubles, and if the
    #              previous identical round exhausted the bounded space the search stops.
    #              Makes the wall-clock budget the only binding limit.
    scorer_kind in (:proof, :tests) || error("scorer_kind must be :proof or :tests")
    seed_mode in (:ranked, :random, :none) || error("seed_mode must be :ranked, :random or :none")
    seed_mode === :random && seed_rng === nothing && error("seed_mode=:random needs seed_rng")
    spec = CEX.parse_spec_from_file(path)
    grammar = grammar === nothing ? CEGIS.build_grammar_from_spec(path) : grammar

    varlist = join([fv.name for fv in spec.free_vars], ", ")
    println("   spec: $(length(spec.constraints)) constraint(s), free vars $varlist")
    for (i, c) in enumerate(spec.constraints)
        println("     C$i: $c")
    end
    println("   grammar: $(length(grammar.rules)) rule(s), $(count(grammar.isterminal)) terminal(s)")
    for (i, rule) in enumerate(grammar.rules)
        println("     [$(lpad(i, 2))] $(grammar.types[i]) = $rule")
    end
    flush(stdout)

    # E-graph-derived constraint generation: prune redundant candidates during
    # enumeration by adding Forbidden/Ordered constraints to the grammar BEFORE
    # the benchmark search runs. Toggle off with USE_EGRAPH=0.
    if get(ENV, "USE_EGRAPH", "1") != "0"
        egdepth = _envi("EGRAPH_DEPTH", 2)
        t_eg = @elapsed derived = CEGIS.EGraphPruning.add_derived_constraints!(grammar;
            max_depth = egdepth, verbose = true)
        println("   egraph: derived $(length(derived)) constraint(s) at pattern depth $egdepth in $(round(t_eg, digits=1))s")
        for (i, d) in enumerate(derived)
            println("     [$(lpad(i, 2))] ($(d.kind)) $(d.description)")
        end
        isempty(derived) && println("     (none — the grammar has no derivable redundancy at this depth)")
        flush(stdout)
    else
        println("   egraph: DISABLED (USE_EGRAPH=0)")
    end

    # In-process Z3: one persistent solver per spec, one check-sat-assuming per
    # constraint per candidate (vs. spawning a z3 process per candidate).
    t_css = @elapsed css = CEX.ConstraintSatSolver(spec)
    println("   scorer: in-process Z3 ConstraintSatSolver built in $(round(t_css, digits=2))s " *
            "($(length(spec.constraints)) assumption literals, push/pop per candidate)")
    println("   budget: $(rounds) round(s) max, $(round(round_time, digits=0))s + $(round_enum) enumerations per round, " *
            "$(max_total_time == Inf ? "no" : string(round(max_total_time, digits=0), "s")) per-problem cap")
    flush(stdout)
    bank = PS.PartialSolutionBank(length(spec.constraints))
    seen = Set{String}()
    costs = rule_costs_with_bias(grammar)
    equiv_mode = Symbol(get(ENV, "EQUIV", "observational"))
    equiv_mode in (:observational, :constraint, :both, :none, :cex, :mixed, :spec) ||
        error("EQUIV must be observational, constraint, both, none, cex, mixed or spec; got $equiv_mode")
    equiv_mode in (:cex, :mixed) && !(scorer_kind === :proof && sat_facts === :record) &&
        error("EQUIV=$equiv_mode takes its counterexamples from the fact scorer: use SAT_FACTS=record")
    scorer = if scorer_kind === :tests
        (sat_facts === :off && recombine === :off && !guard_synth && equiv_mode in (:observational, :none)) ||
            error("the test scorer runs with SAT_FACTS=off, RECOMBINE=off, no guard synthesis and EQUIV=observational or none")
        println("   scorer: TEST-BASED (constraint flags on counterexample tests, Z3 only to verify)")
        PS.TestScorer(spec, grammar, css)
    else
        make_fact_scorer(spec, grammar, css, sat_facts)
    end
    # The inputs of the output-based relations (thesis RQ3). EQ1's sample is the base of
    # EQ3 and the padding of EQ4; EQ4's points are derived by Z3 once, inside the budget.
    vars = [Symbol(fv.name) for fv in spec.free_vars]
    base_inputs = base_samples(spec)
    spec_inputs, spec_stats = nothing, nothing
    if equiv_mode === :spec
        spec_inputs, spec_stats = PS.spec_derived_samples(spec; n_samples = length(base_inputs), pad = base_inputs)
        println("   spec-derived inputs: $(spec_stats.n_derived) derived " *
                "(regions=$(spec_stats.regions) boundaries=$(spec_stats.boundaries) ties=$(spec_stats.ties)), " *
                "$(spec_stats.n_padded) padded from the sample, $(spec_stats.n_queries) Z3 queries " *
                "in $(round(spec_stats.time, digits=2))s")
    end
    merge_log = MergeLog(; rng = MersenneTwister(hash(path) % UInt32))
    # Class policy (RQ3 follow-up): EQ_CLASS = discard | keep<k> | verified.
    # Parts combine with '+', e.g. verified+smallest.
    class_policy = get(ENV, "EQ_CLASS", "discard")
    class_parts = split(class_policy, "+")
    all(x -> x in ("discard", "verified", "smallest") || occursin(r"^keep\d+$", x), class_parts) ||
        error("EQ_CLASS parts must be discard, keep<k>, verified or smallest; got $class_policy")
    ki = findfirst(x -> startswith(x, "keep"), class_parts)
    class_k = ki === nothing ? 1 : parse(Int, class_parts[ki][5:end])
    verifier = "verified" in class_parts ? PS.MergeVerifier(spec, grammar) : nothing
    class_smallest = "smallest" in class_parts
    round_gates = PS.ClassGate[]
    witness_pool() = scorer isa PS.FactScorer ? scorer.witnesses : Dict{String,Any}[]
    exhausted_rounds = Ref(0); n_inputs_last = Ref(0)
    policy, gsynth = make_recombination(scorer, recombine, guard_synth)
    println("   bank equivalence: $equiv_mode" *
            (equiv_mode === :observational ? " (32 sampled inputs)" :
             equiv_mode === :cex ? " (outputs on the all-zero input and the most recent counterexamples, per round)" :
             equiv_mode === :mixed ? " (the sample, its last points replaced by counterexamples, per round)" :
             equiv_mode === :spec ? " (outputs on specification-derived inputs)" :
             equiv_mode === :none ? " (no deduplication: every distinct syntax tree enters the bank)" :
             " (satisfied-constraint subset, Z3-proved; guards stay behavioural)"))
    println("   class policy: $class_policy" * (equiv_mode in OUTPUT_RELATIONS ? ", sample seed $(obs_seed())" : ""))
    history = NamedTuple[]      # per-round best, for the end-of-problem report
    t0 = time()
    # Uniform sample (reservoir) of every composite start-type program scored, for random seeds.
    reservoir = RuleNode[]; n_offered = Ref(0)
    on_scored = seed_mode === :random ? function (p, _)
        (p isa RuleNode && length(p) > 1) || return
        n_offered[] += 1
        if length(reservoir) < 2000
            push!(reservoir, p)
        else
            j = rand(seed_rng, 1:n_offered[])
            j <= 2000 && (reservoir[j] = p)
        end
    end : nothing
    round_seeds = RuleNode[]
    prev_seeds = nothing; prev_budget = round_enum; prev_exhausted = false; prev_inputs = nothing
    report_verifier() = verifier === nothing ||
        println("   merge verifier: $(verifier.n_checks) Z3 checks, $(verifier.n_equiv) equivalent, ",
                "$(verifier.n_distinct) distinct, $(verifier.n_unknown) unknown ($(verifier.n_error) Z3 errors)")
    equiv_summary() = (report_verifier(); (; relation = equiv_mode, n_merges = merge_log.n_merges,
                         pairs = merge_pairs_smt(merge_log, grammar), exhausted_rounds = exhausted_rounds[],
                         n_inputs = n_inputs_last[], spec = spec_stats,
                         class_policy, n_extra = sum((g.n_extra for g in round_gates); init = 0),
                         n_smaller = sum((g.n_smaller for g in round_gates); init = 0), obs_seed = obs_seed(),
                         verify = verifier === nothing ? nothing :
                             (; checks = verifier.n_checks, equiv = verifier.n_equiv, distinct = verifier.n_distinct,
                                unknown = verifier.n_unknown, errors = verifier.n_error, time = verifier.time)))

    # Shared exit for a full solution, whoever built it: verify it independently with the
    # all-or-nothing counterexample query and report.
    function finish(entry, r, solved_by)
        exprs = PS.candidate_exprs_from_rulenode(spec, grammar, entry.program)
        v = CEX.verify_query(CEX.generate_query(spec, exprs))
        println("   independent full-spec verification: $(v.status == :unsat ? "PASS" : "FAIL ($(v.status))")")
        print_history(basename(path), history)
        return (; solved = v.status == :unsat, program = entry.expr, node = entry.program,
                  bank, grammar, history, round = r, time = time() - t0, solved_by,
                  scorer, css, spec, seeds = r <= 1 ? initial_seeds : round_seeds, n_distinct = length(seen),
                  recombination = policy === nothing ? nothing : PS.snapshot_stats(policy.stats),
                  guards = gsynth === nothing ? nothing : PS.snapshot_stats(gsynth.stats),
                  equiv = equiv_summary())
    end

    # Idea D before any enumeration: score the start-type terminals, then try to join them.
    if gsynth !== nothing
        for (i, rule) in enumerate(grammar.rules)
            (grammar.types[i] === :Expr && grammar.isterminal[i]) || continue
            p = RuleNode(i)
            PS.record!(bank, p, rulenode2expr(p, grammar), PS.score!(scorer, p))
        end
        full0 = run_guard_completion(gsynth, bank, guard_time, "before round 1")
        full0 === nothing || return finish(full0, 0, :guard)
    end

    for r in 1:rounds
        remaining = max_total_time - (time() - t0)
        if remaining <= 0
            println("\n-- per-problem time budget ($(round(max_total_time, digits=1))s) exhausted before round $r --")
            break
        end
        this_round_time = min(round_time, remaining)
        # Round 1 starts from whatever was carried in from the previous problem
        # (empty for the first problem in a climb); later rounds seed from the bank.
        scorer isa PS.TestScorer && r > 1 && PS.rescore_bank!(bank, scorer)
        seeds = (r == 1 || seed_mode === :none) ? initial_seeds : select_seeds(bank; top_k)
        round_cost = max_cost + (r - 1) * cost_step
        if seed_mode === :random && r > 1
            k = min(length(seeds), length(reservoir))
            seeds = reservoir[randperm(seed_rng, length(reservoir))[1:k]]
        end
        this_round_enum = round_enum
        # The equivalence gate's inputs are frozen for the round; EQ2/EQ3 refresh them
        # from the counterexamples collected so far.
        r_inputs = equiv_mode in OUTPUT_RELATIONS ?
            round_inputs(equiv_mode, base_inputs, spec_inputs, witness_pool(), vars; n = length(base_inputs)) : nothing
        n_inputs_last[] = r_inputs === nothing ? 0 : length(r_inputs)
        merge_log.round = r
        gate = PS.ClassGate(; k = class_k, verifier, smallest = class_smallest, merge_log)
        push!(round_gates, gate)
        prog_outputs = make_program_to_signature(spec, grammar, css; mode = equiv_mode, scorer,
                                                 inputs = r_inputs, merge_log, gate)
        # A round with the previous round's seeds re-enumerates the same space only if the
        # gate's inputs are also unchanged.
        if adaptive_rounds && cost_step == 0 && prev_seeds !== nothing && seeds == prev_seeds &&
           r_inputs == prev_inputs
            if prev_exhausted
                println("\n-- round $r: same seeds as the previous round, which exhausted the bounded space; stopping --")
                break
            end
            this_round_enum = 2 * prev_budget
        end
        round_seeds = seeds
        println("\n-- round $r/$rounds ", "-"^40)
        println("   budget: $(round(this_round_time, digits=1))s this round, $(round(remaining, digits=1))s left of the problem cap; " *
                "elapsed $(round(time() - t0, digits=1))s")
        println("   bounds: depth=$max_depth size=$max_size cost=$round_cost  |  bank subsets=$(length(bank.by_subset))  seeds=$(length(seeds))")
        r_inputs === nothing || println("   equivalence inputs ($equiv_mode): $(length(r_inputs)) " *
                                        "(counterexample pool $(length(witness_pool())))")
        println("   scored so far: $(length(seen)) distinct candidate(s); best $(bank.best === nothing ? "-" : "$(bank.best.result.n_satisfied)/$(bank.best.result.n_total)")")
        for s in seeds[1:min(8, length(seeds))]
            println("     seed: $(rulenode2expr(s, grammar))")
        end
        length(seeds) > 8 && println("     … and $(length(seeds) - 8) more")
        flush(stdout)
        iterator = PS.SeededCostBUIterator(grammar, :Expr;
            max_depth, max_size, max_cost = round_cost, current_costs = costs,
            program_to_outputs = prog_outputs,
            seed_programs = seeds, seed_cost = 1.0, recombine = policy)

        reset_sig_counters!()
        # The same budget is handed to the search loop (checked between candidates) and
        # armed inside the signature hook (checked on every combination the iterator
        # considers), because only the latter can interrupt a combine layer. A little
        # slack keeps the inner deadline from pre-empting the loop's own clean exit.
        arm_round_deadline!(this_round_time * 1.05)
        z3_count0, z3_time0 = CEX.CSAT_CHECK_COUNT[], CEX.CSAT_CHECK_TIME[]
        facts0 = scorer isa PS.FactScorer ? PS.snapshot(scorer.stats) : nothing
        t_round0 = time()
        res = try
            PS.guided_partial_search(spec, grammar, iterator; scorer, on_scored,
                max_enumerations = this_round_enum, max_time = this_round_time,
                csat_solver = css, bank, seen, verbose = true,
                log_every = parse(Int, get(ENV, "LOG_EVERY", "1000")))
        catch e
            e isa RoundDeadlineReached || e isa PS.CombineDeadlineReached || rethrow()
            println("   round $r cut inside the enumerator after $(round(e.elapsed, digits=1))s " *
                    "(no candidate yielded for long enough to exhaust the budget); " *
                    "keeping what the bank already holds")
            (; enumerated = 0, scored = 0, full = nothing)
        finally
            disarm_round_deadline!()
        end

        round_wall = time() - t_round0
        # The space under the bounds was exhausted when the iterator ran dry before both the
        # enumeration budget and the time budget (`enumerated` counts the final, unused
        # draw too, hence `<=`).
        prev_exhausted = res.enumerated <= this_round_enum && round_wall < this_round_time && res.full === nothing &&
                         res.enumerated > 0
        prev_seeds = seeds; prev_budget = this_round_enum; prev_inputs = r_inputs
        prev_exhausted && (exhausted_rounds[] += 1)
        z3_checks = CEX.CSAT_CHECK_COUNT[] - z3_count0
        z3_time = CEX.CSAT_CHECK_TIME[] - z3_time0
        print_fact_stats(scorer, facts0, z3_checks, z3_time, round_wall)
        policy === nothing || println("   recombination ($(policy.mode)): $(policy.stats)")
        kept = SIG_CALLS[] - SIG_DUPES[]
        pct = SIG_CALLS[] == 0 ? "n/a" : string(round(100 * SIG_DUPES[] / SIG_CALLS[], digits=1), "%")
        println("   equivalence gate ($equiv_mode): reached=$(SIG_CALLS[]) " *
                "dropped-as-equivalent=$(SIG_DUPES[]) ($pct) kept=$kept " *
                "signature-time=$(round(SIG_TIME[], digits=1))s" *
                (SIG_ERRORS[] == 0 ? "" : " unscorable=$(SIG_ERRORS[])"))
        best = bank.best
        push!(history, (; round = r, enumerated = res.enumerated, scored = res.scored,
                          reached = SIG_CALLS[], dropped = SIG_DUPES[], kept = kept,
                          sigtime = SIG_TIME[], subsets = length(bank.by_subset),
                          score = best === nothing ? 0 : best.result.n_satisfied,
                          n_total = best === nothing ? length(spec.constraints) : best.result.n_total,
                          size = best === nothing ? 0 : best.size,
                          expr = best === nothing ? nothing : best.expr,
                          elapsed = time() - t0,
                          round_wall, z3_checks, z3_time,
                          facts = scorer isa PS.FactScorer ? PS.snapshot(scorer.stats) : nothing))
        println("   round $r: enumerated=$(res.enumerated) scored=$(res.scored) " *
                "best=$(best === nothing ? "-" : "$(best.result.n_satisfied)/$(best.result.n_total)  $(best.expr)") " *
                " subsets=$(length(bank.by_subset))  elapsed=$(round(time() - t0, digits=1))s")
        # Building-block bank snapshot — what future rounds can seed from.
        blocks = PS.building_blocks(bank)
        println("   bank (top building blocks, best first):")
        for e in blocks[1:min(12, length(blocks))]
            println("     $(e.result.n_satisfied)/$(e.result.n_total)  constraints=$(findall(e.result.satisfied))  size=$(e.size)  $(e.expr)")
        end
        length(blocks) > 12 && println("     … and $(length(blocks) - 12) more subsets")
        cover = PS.complementary_cover(bank)
        if cover === nothing
            println("   complementary cover: banked blocks do NOT yet jointly cover all constraints")
        else
            println("   complementary cover ($(length(cover)) blocks span all $(bank.n_total) constraints):")
            for e in cover
                println("     covers $(findall(e.result.satisfied))  =>  $(e.expr)")
            end
        end
        flush(stdout)

        res.full !== nothing && return finish(res.full, r, :search)

        # Idea D after the round: join complementary blocks the round banked.
        if gsynth !== nothing
            budget = min(guard_time, max_total_time - (time() - t0))
            if budget > 0
                fullg = run_guard_completion(gsynth, bank, budget, "after round $r")
                fullg === nothing || return finish(fullg, r, :guard)
            end
        end
    end
    print_history(basename(path), history)
    return (; solved = false,
              program = bank.best === nothing ? nothing : bank.best.expr,
              node = bank.best === nothing ? nothing : bank.best.program,
              bank, grammar, history, scorer, css, spec, seeds = round_seeds, n_distinct = length(seen),
              round = rounds, time = time() - t0, solved_by = :none,
              recombination = policy === nothing ? nothing : PS.snapshot_stats(policy.stats),
              guards = gsynth === nothing ? nothing : PS.snapshot_stats(gsynth.stats),
              equiv = equiv_summary())
end

# Bounds sized to the nested-ifelse max_N solution: depth 2N-1, size s_N where
# s_2 = 6 and s_{k+1} = 2 s_k + 4 — plus headroom for one extra wrap.
solution_size(n) = n <= 2 ? 6 : 2 * solution_size(n - 1) + 4

_envi(k, d) = parse(Int, get(ENV, k, string(d)))
_envf(k, d) = parse(Float64, get(ENV, k, string(d)))

"""
Spec-specialised grammar for the max_N family: the input variables, `ifelse`, and
the two strict comparisons — nothing else. A nested-ifelse maximum needs no
arithmetic, no constants and no Bool-to-Int coercion, so including them only
inflates the space the iterator has to walk. Disable with MINIMAL_GRAMMAR=0 to
fall back on the generic LIA grammar.
"""
function max_n_grammar(n::Int)
    vars = join(["x$i" for i in 1:n], " | ")
    src = """
    @csgrammar begin
        Expr = $vars
        Expr = ifelse(BoolExpr, Expr, Expr)
        BoolExpr = (Expr > Expr)
        BoolExpr = (Expr < Expr)
    end
    """
    return eval(Meta.parse(src))
end


"""
Remap a `RuleNode` built over `max_n_grammar(n_old)` into the rule indices of
`max_n_grammar(n_new)`. The two grammars share a layout — rules `1..n` are the
variables `x1..xn`, followed by `ifelse`, `>`, `<` — so a variable index is
unchanged and every operator index shifts by `n_new - n_old`. This is what lets
a solved max_N program be handed to the max_{N+1} search as a building block.
"""
function remap_rulenode(node::RuleNode, n_old::Int, n_new::Int)::RuleNode
    shift = n_new - n_old
    idx = node.ind <= n_old ? node.ind : node.ind + shift
    isempty(node.children) && return RuleNode(idx)
    return RuleNode(idx, RuleNode[remap_rulenode(c, n_old, n_new) for c in node.children])
end

"""
Seeds to carry from a solved (or partially solved) max_`n_old` into max_`n_new`:
the solution itself plus the best composite building blocks from its bank, all
remapped into the new grammar. A max_4 solution seeds max_5 directly, since
max_5 = ifelse(max_4(x1..x4) > x5, max_4(x1..x4), x5).
"""
function carry_over_seeds(prev, n_old::Int, n_new::Int; top_k::Int=12)::Vector{RuleNode}
    prev === nothing && return RuleNode[]
    out = RuleNode[]
    if prev.node !== nothing && prev.node isa RuleNode
        push!(out, remap_rulenode(prev.node, n_old, n_new))
    end
    for e in PS.building_blocks(prev.bank)
        length(out) >= top_k + 1 && break
        e.size > 1 && e.program isa RuleNode || continue
        node = remap_rulenode(e.program, n_old, n_new)
        node in out || push!(out, node)
    end
    return out
end

function run_max(n::Int; rounds = _envi("ROUNDS", 2n),
                 round_enum = _envi("ROUND_ENUM", 200_000),
                 round_time = _envf("ROUND_TIME", 180.0),
                 problem_time = _envf("PROBLEM_TIME", 300.0),
                 initial_seeds::Vector{RuleNode} = RuleNode[])
    path = joinpath(CEGIS_ROOT, "benchmarks", "max_n", "max$n.sl")
    println("\n" * "="^72)
    println("max$n  ($(n + 1) constraints)  —  spec $path")
    println("="^72)
    flush(stdout)
    grammar = get(ENV, "MINIMAL_GRAMMAR", "1") == "0" ? nothing : max_n_grammar(n)
    grammar === nothing && println("   grammar: generic LIA (MINIMAL_GRAMMAR=0)")
    if !isempty(initial_seeds)
        println("   carried over $(length(initial_seeds)) seed(s) from max$(n - 1) (remapped into this grammar)")
    end
    r = solve_spec(path; rounds, round_enum, round_time, grammar, initial_seeds,
        max_total_time = problem_time,
        max_depth = _envi("MAX_DEPTH", 2n + 3),
        max_size = _envi("MAX_SIZE", round(Int, 1.5 * solution_size(n))),
        max_cost = _envf("MAX_COST", 6.0))
    if r.solved
        println(">>> max$n SOLVED in round $(r.round), $(round(r.time, digits=1))s: $(r.program)")
    else
        println(">>> max$n NOT solved after $(r.round) rounds, $(round(r.time, digits=1))s. Best: $(r.program)")
    end
    r
end

# CLI entry — only when run directly (so other scripts can `include` this file
# and reuse solve_spec / helpers without triggering the maxN climb).
if abspath(PROGRAM_FILE) == @__FILE__
    ns = isempty(ARGS) ? [5] : parse.(Int, ARGS)
    results = Dict{Int,Any}()
    prev, prev_n = nothing, 0
    for n in ns
        global prev, prev_n
        seeds = prev === nothing ? RuleNode[] : carry_over_seeds(prev, prev_n, n)
        results[n] = run_max(n; initial_seeds = seeds)
        # Carry forward from the last problem that produced anything, solved or
        # not — a strong partial program is still a useful building block.
        if results[n].node !== nothing
            prev, prev_n = results[n], n
        end
    end

    println("\n" * "="^72)
    println("SUMMARY")
    for n in sort(collect(keys(results)))
        r = results[n]
        println("  max$n: $(r.solved ? "SOLVED (round $(r.round), $(round(r.time, digits=1))s)" : "unsolved ($(round(r.time, digits=1))s)") $(r.program === nothing ? "" : "— $(r.program)")")
    end
end
