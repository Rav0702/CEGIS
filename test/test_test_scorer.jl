"""
Tests for the test-based scorer (`CEGIS.PartialSat.TestScorer`), the example-based control
in the guidance experiment (scripts/benchmark_guidance.jl).

Its contract: a constraint refuted on a test is really violated (refutations are sound);
a constraint proved by Z3 is never refuted by a test; a full result is only returned for
a program that passes the full-spec verification; and a failed verification turns Z3's
input into a new test.
"""

const PST = CEGIS.PartialSat
const CXT = CEGIS.CEXGeneration

function _ts_setup(parts...)
    path = joinpath(CEGIS_ROOT, "benchmarks", parts...)
    spec = CXT.parse_spec_from_file(path)
    grammar = CEGIS.build_grammar_from_spec(path)
    return spec, grammar, CXT.ConstraintSatSolver(spec)
end

function _ts_programs(grammar, k)
    it = HerbSearch.CostBasedBottomUpIterator(grammar, :Expr; max_depth = 4, max_size = 12, max_cost = 6.0,
                                              current_costs = fill(1.0, length(grammar.rules)))
    out = RuleNode[]
    for p in it
        push!(out, deepcopy(p))
        length(out) >= k && break
    end
    return out
end

@testset "Test-based scorer (TestScorer)" begin

    @testset "starts with no tests; a wrong program is verified, refuted and becomes a test" begin
        spec, grammar, css = _ts_setup("max_n", "split", "d0", "max3.sl")
        ts = PST.TestScorer(spec, grammar, css)
        @test isempty(ts.tests)
        r = PST.score!(ts, RuleNode(1))                     # x1: not the maximum
        @test !PST.is_full(r)
        @test ts.stats.verify_calls == 1
        @test length(ts.tests) == 1
    end

    @testset "full only after verification" begin
        spec, grammar, css = _ts_setup("max_n", "split", "d0", "max3.sl")
        ts = PST.TestScorer(spec, grammar, css)
        progs = _ts_programs(grammar, 3000)
        full = [p for p in progs if PST.is_full(PST.evaluate_partial_satisfaction(css,
                    PST.candidate_exprs_from_rulenode(spec, grammar, p)))]
        for p in progs[1:min(400, end)]
            r = PST.score!(ts, p)
            proof = PST.evaluate_partial_satisfaction(css, PST.candidate_exprs_from_rulenode(spec, grammar, p))
            @test PST.is_full(r) == PST.is_full(proof)
        end
        isempty(full) || @test PST.is_full(PST.score!(ts, full[1]))
    end

    @testset "test refutations are sound; proofs are never refuted" begin
        for parts in (("max_n", "split", "d0", "max3.sl"), ("piecewise_n", "d0", "piecewise3.sl"),
                      ("formal", "clamp01.sl"))
            spec, grammar, css = _ts_setup(parts...)
            ts = PST.TestScorer(spec, grammar, css)
            progs = _ts_programs(grammar, 250)
            foreach(p -> PST.score!(ts, p), progs)           # grow the test set
            @test !isempty(ts.tests)
            for p in progs
                flags = PST.test_flags(ts, p)
                flags === nothing && continue
                proof = PST.evaluate_partial_satisfaction(css, PST.candidate_exprs_from_rulenode(spec, grammar, p))
                # proved ⇒ holds on every test; refuted on a test ⇒ not proved
                @test all(.!proof.satisfied .| flags)
            end
        end
    end

    @testset "re-scoring the bank only removes satisfied constraints" begin
        spec, grammar, css = _ts_setup("max_n", "split", "d0", "max3.sl")
        ts = PST.TestScorer(spec, grammar, css)
        bank = PST.PartialSolutionBank(length(spec.constraints))
        progs = _ts_programs(grammar, 300)
        for p in progs[1:150]
            PST.record!(bank, p, nothing, PST.score!(ts, p))
        end
        before = Dict(e.program => e.result.n_satisfied for e in values(bank.by_subset))
        foreach(p -> PST.score!(ts, p), progs[151:end])      # more tests
        PST.rescore_bank!(bank, ts)
        for e in values(bank.by_subset)
            haskey(before, e.program) && @test e.result.n_satisfied <= before[e.program]
            @test !PST.is_full(e.result)
        end
    end
end
