# Test-based partial satisfaction — the example-based counterpart of the proof scorer.
# ====================================================================================
# The proof scorer (Z3 per constraint) decides `C_i` for ALL inputs. The `TestScorer`
# decides it on a finite, growing set of tests instead: `C_i` counts as satisfied when it
# holds on every test collected so far. Tests are counterexamples, gathered CEGIS-style:
# a candidate that passes every constraint on every test is verified against the whole
# specification with one Z3 query, and if that fails Z3's input becomes a new test.
#
# This is the fitness used by counterexample-driven genetic programming (Krawiec &
# Błądek), lifted to constraint granularity so it can drive exactly the same bank, cover
# and seeding as the proof scorer. It exists to answer one question: does it matter that
# the partial-satisfaction signal is *proved*, or would tests do?
#
# A full result is only ever returned after the Z3 verification succeeds, so a solution
# reported through this scorer is as trustworthy as one reported through the proof scorer.

"""Counters for one `TestScorer`."""
Base.@kwdef mutable struct TestStats
    calls::Int = 0            # score! requests
    verify_calls::Int = 0     # full-spec Z3 verification queries
    tests_added::Int = 0      # counterexamples turned into tests
    not_evaluable::Int = 0    # candidates the concrete evaluator could not run
    rescored::Int = 0         # bank entries re-scored against a grown test set
end

"""
    TestScorer(spec, grammar, css)

Constraint-level fitness on counterexample tests. Score with [`score!`](@ref); the test
set starts empty and grows with every failed verification.
"""
mutable struct TestScorer
    spec::CEXGeneration.Spec
    grammar::AbstractGrammar
    fs::FactScorer                    # used only for its compiled constraints and evaluator
    tests::Vector{Vector{Int}}
    test_keys::Set{Vector{Int}}
    stats::TestStats
end

function TestScorer(spec::CEXGeneration.Spec, grammar::AbstractGrammar,
                    css::CEXGeneration.ConstraintSatSolver)
    fs = FactScorer(spec, grammar, css; use_lemmas = false, use_witnesses = false,
                    collect_witnesses = false)
    return TestScorer(spec, grammar, fs, Vector{Int}[], Set{Vector{Int}}(), TestStats())
end

"""Per-constraint flags of `program` on the current tests (no Z3). `nothing` if the
program cannot be evaluated concretely."""
function test_flags(ts::TestScorer, program::RuleNode)
    cand = _compile_program(ts.fs, program)
    cand === nothing && return nothing
    return _flags_on(ts, cand, ts.tests)
end

function _flags_on(ts::TestScorer, cand, tests)
    fs = ts.fs
    cons = fs.compiled_constraints
    n = length(cons)
    sat = trues(n)
    for w in tests
        out = _eval_or_nothing(cand, w, 0)
        out === nothing && continue              # overflow: the test says nothing
        fs.out_is_int || (out = Int(_b(out)))
        for i in 1:n
            (sat[i] && cons[i] !== nothing) || continue
            v = _eval_or_nothing(cons[i], w, out)
            v !== nothing && !_b(v) && (sat[i] = false)
        end
    end
    return sat
end

function _result(sat::AbstractVector{Bool})
    n = length(sat)
    ns = count(sat)
    return PartialSatResult(n, ns, collect(sat), Vector{Union{Nothing,Dict{String,Any}}}(nothing, n),
                            n == 0 ? 1.0 : ns / n)
end

function _add_test!(ts::TestScorer, model)
    w = Int[]
    for nm in ts.fs.free_names
        x = get(model, nm, nothing)
        x === nothing && return false
        push!(w, x isa Bool ? Int(x) : Int(x))
    end
    w in ts.test_keys && return false
    push!(ts.tests, w); push!(ts.test_keys, w)
    ts.stats.tests_added += 1
    return true
end

"""
    score!(ts::TestScorer, program, exprs=nothing) :: PartialSatResult

Constraint flags on the current tests. When every flag is set, the candidate is verified
against the whole specification; a failure adds Z3's input as a test and the flags are
recomputed on it. Only a verified candidate is returned as full.
"""
function score!(ts::TestScorer, program::RuleNode, exprs = nothing)::PartialSatResult
    ts.stats.calls += 1
    exprs === nothing && (exprs = candidate_exprs_from_rulenode(ts.spec, ts.grammar, program))
    n = length(ts.fs.compiled_constraints)
    cand = _compile_program(ts.fs, program)
    sat = if cand === nothing
        ts.stats.not_evaluable += 1
        trues(n)                                   # cannot refute: let the verifier decide
    else
        _flags_on(ts, cand, ts.tests)
    end
    all(sat) || return _result(sat)

    ts.stats.verify_calls += 1
    v = CEXGeneration.verify_query(CEXGeneration.generate_query(ts.spec, exprs))
    v.status === :unsat && return _result(trues(n))
    if v.status === :sat && v.model !== nothing && _add_test!(ts, v.model) && cand !== nothing
        sat = _flags_on(ts, cand, ts.tests[end:end])
        # Every constraint can still hold on the new test when the spec's constraints are
        # not concretely evaluable; the candidate is wrong regardless, so it is not full.
        all(sat) && (sat = falses(n))
        return _result(sat)
    end
    return _result(falses(n))                      # unknown, or no usable model
end

"""
    rescore_bank!(bank, ts)

Re-score every bank entry against the current tests and rebuild the bank in place. Test
scores go stale as tests are added (an entry banked early was judged on fewer tests), so
the test-based configuration refreshes the bank before it ranks seeds, as
counterexample-driven GP re-evaluates its population.
"""
function rescore_bank!(bank::PartialSolutionBank, ts::TestScorer)
    entries = collect(values(bank.by_subset))
    empty!(bank.by_subset)
    bank.best = nothing
    for e in entries
        e.program isa RuleNode || continue
        flags = test_flags(ts, e.program)
        flags === nothing && continue
        ts.stats.rescored += 1
        all(flags) && (flags = copy(flags); flags[end] = false)  # unverified: never full here
        record!(bank, e.program, e.expr, _result(flags))
    end
    return bank
end
