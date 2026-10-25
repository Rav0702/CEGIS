"""
Tests for the fact-reusing partial-satisfaction scorer (`CEGIS.PartialSat.FactScorer`).

The scorer may only change *how* a constraint is decided, never *what* is decided, so
the core test is parity: on programs enumerated from real benchmark grammars, every
mode must return the same satisfied flags as the plain warm-solver scorer. Around that:
the lemmas derived for max3 are exactly the expected ones, counterexamples returned by
the masked check really violate their constraint, and concrete evaluation gives up
(rather than guessing) on overflow.
"""

const PSF = CEGIS.PartialSat
const CXF = CEGIS.CEXGeneration

_sf_path(parts...) = joinpath(CEGIS_ROOT, "benchmarks", parts...)

function _sf_setup(path)
    spec = CXF.parse_spec_from_file(path)
    grammar = CEGIS.build_grammar_from_spec(path)
    return spec, grammar, CXF.ConstraintSatSolver(spec)
end

"""First `k` programs of a cost-ordered bottom-up enumeration of `grammar`."""
function _sf_programs(grammar, k; max_depth = 5, max_size = 15, max_cost = 7.0)
    it = HerbSearch.CostBasedBottomUpIterator(grammar, :Expr; max_depth, max_size, max_cost,
                                              current_costs = fill(1.0, length(grammar.rules)))
    out = RuleNode[]
    for p in it
        push!(out, deepcopy(p))
        length(out) >= k && break
    end
    return out
end

const _SF_MODES = [(false, false), (true, false), (false, true), (true, true)]

@testset "Fact scorer (SatFacts)" begin

    @testset "lemmas derived for max3" begin
        spec, grammar, css = _sf_setup(_sf_path("max_n", "split", "d0", "max3.sl"))
        fs = PSF.FactScorer(spec, grammar, css)
        # Rules 1-3 are x1, x2, x3; rule 4 is ifelse(BoolExpr, Expr, Expr).
        for v in 1:3
            table = fs.lemmas[v]
            for i in 1:4
                expected = (i == v || i == 4) ? [Int[]] : Vector{Int}[]
                @test table[i] == expected
            end
        end
        @test all(fs.lemmas[4][i] == [[2, 3]] for i in 1:4)
        @test fs.start_children[4] == [2, 3]
        @test fs.stats.n_lemmas == 10
    end

    @testset "masked check skips, and its counterexamples violate the constraint" begin
        spec, grammar, css = _sf_setup(_sf_path("max_n", "split", "d0", "max3.sl"))
        exprs = Dict("max3" => "x1")
        status, models = CXF.check_constraints_masked(css, exprs, [true, true, false, true])
        @test status == [:unsat, :sat, :skipped, :unsat]
        @test models[1] === nothing && models[3] === nothing
        w = models[2]
        @test w isa Dict && Set(keys(w)) == Set(["x1", "x2", "x3"])
        @test w["x2"] > w["x1"]                      # x1 is not ≥ x2 at the witness
        # The unmasked API is unchanged.
        r = CXF.check_constraint_satisfaction(css, exprs)
        @test r.satisfied == [true, false, false, true]
    end

    @testset "concrete evaluation mirrors the Z3 translation and refuses overflow" begin
        env = Dict{String,Any}("x" => 3, "y" => -2)
        ev(s; out = nothing, t = :int) = PSF._try_ev(CXF.read_sexprs(s)[1], env, out, "f", t)
        @test ev("(ite (> x y) x y)") == 3
        @test ev("(- y)") == 2
        @test ev("(+ x (* 2 y) 1)") == 0
        @test ev("(> x 0)"; t = :int) == 1                  # Bool → Int as 0/1
        @test ev("(and x (< y 0))"; t = :bool) == true      # Int → Bool as > 0
        @test ev("(=> (>= x y) (= (f x y) x))"; out = 3, t = :bool) == true
        @test ev("(=> (>= x y) (= (f x y) x))"; out = 4, t = :bool) == false
        @test ev("(f x y)") === nothing                     # no output given
        @test ev("(div x y)") === nothing                   # unsupported operator
        big = Dict{String,Any}("x" => typemax(Int))
        @test PSF._try_ev(CXF.read_sexprs("(+ x 1)")[1], big, nothing, "f", :int) === nothing
    end

    # The generic LIA grammar of `abs` makes the raw (non-deduplicating) iterator slow,
    # so that case enumerates a smaller, shallower window.
    @testset "parity with the plain scorer: $(name)" for (name, path, k, bounds) in [
            ("max3 split",       _sf_path("max_n", "split", "d0", "max3.sl"), 400, (;)),
            ("max4 witness",     _sf_path("max_n", "witness", "d0", "max4.sl"), 800, (;)),
            ("piecewise3",       _sf_path("piecewise_n", "d0", "piecewise3.sl"), 800, (;)),
            ("array_search3",    _sf_path("array_search_n", "d0", "array_search3.sl"), 800, (;)),
            ("abs (formal)",     _sf_path("formal", "abs.sl"), 300,
                                 (; max_depth = 4, max_size = 10, max_cost = 5.0)),
        ]
        spec, grammar, css = _sf_setup(path)
        programs = _sf_programs(grammar, k; bounds...)
        @test !isempty(programs)
        plain = Dict{RuleNode,Vector{Bool}}()
        for p in programs
            exprs = try
                PSF.candidate_exprs_from_rulenode(spec, grammar, p)
            catch
                continue
            end
            plain[p] = PSF.evaluate_partial_satisfaction(css, exprs).satisfied
        end
        @test !isempty(plain)
        for (use_lemmas, use_witnesses) in _SF_MODES
            fs = PSF.FactScorer(spec, grammar, css; use_lemmas, use_witnesses)
            mismatches = 0
            for p in programs
                haskey(plain, p) || continue
                PSF.score!(fs, p).satisfied == plain[p] || (mismatches += 1)
            end
            @test mismatches == 0
            st = fs.stats
            @test st.by_lemma + st.by_witness + st.z3_checks == st.slots
            use_lemmas || @test st.by_lemma == 0
            use_witnesses || @test st.by_witness == 0
            (use_lemmas || use_witnesses) && @test st.z3_checks < st.slots
        end
    end

    @testset "cache: a repeated request costs no Z3 check" begin
        spec, grammar, css = _sf_setup(_sf_path("max_n", "split", "d0", "max3.sl"))
        fs = PSF.FactScorer(spec, grammar, css; use_lemmas = false, use_witnesses = false)
        p = _sf_programs(grammar, 50)[end]
        r1 = PSF.score!(fs, p)
        checks = fs.stats.z3_checks
        r2 = PSF.score!(fs, deepcopy(p))
        @test r2 === r1
        @test fs.stats.z3_checks == checks
        @test fs.stats.cache_hits == 1
    end

    @testset "lemmas reach through children scored earlier" begin
        spec, grammar, css = _sf_setup(_sf_path("max_n", "split", "d0", "max3.sl"))
        fs = PSF.FactScorer(spec, grammar, css; use_witnesses = false)
        # ifelse(x1 < x2, x1, x1): both branches are x1, so C1 and C4 follow by lemma.
        g = RuleNode(5, [RuleNode(1), RuleNode(2)])               # x1 < x2
        p = RuleNode(4, [g, RuleNode(1), RuleNode(1)])
        r = PSF.score!(fs, p)
        @test r.satisfied == [true, false, false, true]
        @test fs.stats.child_misses == 1                          # x1 scored on demand
        PSF.score!(fs, RuleNode(3))                               # x3, so its facts are cached
        before = fs.stats.by_lemma
        PSF.score!(fs, RuleNode(4, [g, RuleNode(1), RuleNode(3)]))  # ifelse(…, x1, x3)
        @test fs.stats.by_lemma - before == 1                     # only C4 is shared
    end
end
