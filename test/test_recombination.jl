"""
Tests for idea B (`RecombinationPolicy`, scorer-steered ifelse recombination) and idea D
(`GuardSynthesizer`, guard synthesis for complementary blocks).

B's claims: `U(A, B)` is a sound upper bound on what any guard can make
`ifelse(g, A, B)` satisfy; the `combine` override reproduces the stock enumeration when
it only measures; `:order` loses nothing (same programs, different order within a cost
tier); `:prune` only removes programs.

D's claims: every block it builds satisfies its target constraints (re-scored, and the
full solutions re-verified with the all-or-nothing counterexample query); unrealisable
pairs are rejected; the disjunctive fallback joins a pair no single comparison can.
"""

const PSR = CEGIS.PartialSat
const CXR = CEGIS.CEXGeneration

_rc_path(parts...) = joinpath(CEGIS_ROOT, "benchmarks", parts...)

function _rc_setup(path)
    spec = CXR.parse_spec_from_file(path)
    grammar = CEGIS.build_grammar_from_spec(path)
    fs = PSR.FactScorer(spec, grammar, CXR.ConstraintSatSolver(spec))
    return spec, grammar, fs
end

"""Start-type terminal named `name` (e.g. "x1", "0", "k")."""
_rc_term(grammar, name) = RuleNode(findfirst(r -> grammar.types[r] === :Expr && grammar.isterminal[r] &&
                                               string(grammar.rules[r]) == name, eachindex(grammar.rules)))

"""Programs of a seeded iterator run to exhaustion (or `k`), with an optional policy."""
function _rc_enumerate(grammar, policy; k = typemax(Int), max_cost = 6.0, max_depth = 4, max_size = 12)
    it = PSR.SeededCostBUIterator(grammar, :Expr; max_depth, max_size, max_cost,
                                  current_costs = fill(1.0, length(grammar.rules)),
                                  recombine = policy)
    out = RuleNode[]
    for p in it
        push!(out, deepcopy(p))
        length(out) >= k && break
    end
    return out
end

@testset "Recombination (B) and guard synthesis (D)" begin

    @testset "combine: cost-ordered tuples give exactly the stock enumeration" begin
        # Biased costs (ifelse 0.2, comparisons 0.5) put many sums on the cost bound itself,
        # which is where a pruned enumeration could disagree with the stock filter.
        function biased(g)
            c = fill(1.0, length(g.rules))
            for (i, r) in enumerate(g.rules)
                (r isa Expr && r.head === :call) || continue
                r.args[1] === :ifelse && (c[i] = 0.2)
                r.args[1] in (:<, :>, :<=, :>=, :(==)) && (c[i] = 0.5)
            end
            c
        end
        for (parts, cost) in ((("max_n", "split", "d0", "max3.sl"), 5.0),
                              (("piecewise_n", "d0", "piecewise3.sl"), 4.7),
                              (("sygus_clia_2018", "array_sum_5", "array_sum2.sl"), 4.4))
            g = CEGIS.build_grammar_from_spec(_rc_path(parts...))
            for costs in (fill(1.0, length(g.rules)), biased(g))
                run() = sort!([string(rulenode2expr(p, g)) for p in
                               PSR.SeededCostBUIterator(g, :Expr; max_depth = 5, max_size = 14,
                                                        max_cost = cost, current_costs = costs)])
                PSR.STOCK_COMBINE[] = true
                stock = try run() finally PSR.STOCK_COMBINE[] = false end
                fast = run()
                @test !isempty(stock)
                @test fast == stock
            end
        end
    end

    @testset "B: U(A, B) bounds every guard" begin
        spec, grammar, fs = _rc_setup(_rc_path("max_n", "split", "d0", "max3.sl"))
        css = fs.css
        pol = PSR.RecombinationPolicy(fs, :measure)
        progs = [p for p in _rc_enumerate(grammar, nothing; k = 120) if grammar.types[p.ind] === :Expr]
        for p in progs; PSR.score!(fs, p); end
        # The iterator yields start-type programs only; build comparison guards directly.
        terms = [RuleNode(r) for r in eachindex(grammar.rules) if grammar.types[r] === :Expr && grammar.isterminal[r]]
        guards = [RuleNode(r, [a, b]) for r in eachindex(grammar.rules) if grammar.types[r] === :BoolExpr
                  for a in terms for b in terms if a != b]
        ite = only(pol.selection_rules)
        violations = 0; checked = 0
        for A in progs[1:12], B in progs[1:12]
            U = PSR.upper_bound(pol, A, B)
            @test U !== nothing
            sa = PSR._mask(fs.cache[A].satisfied); sb = PSR._mask(fs.cache[B].satisfied)
            @test (sa | sb) & ~U == 0                       # U ⊇ sat(A) ∪ sat(B)
            for g in guards[1:3:end]
                p = RuleNode(ite, [g, A, B])
                exprs = PSR.candidate_exprs_from_rulenode(spec, grammar, p)
                m = PSR._mask(PSR.evaluate_partial_satisfaction(css, exprs).satisfied)
                checked += 1
                (m & ~U) == 0 || (violations += 1)
            end
        end
        @test checked > 0
        @test violations == 0
    end

    @testset "B: classification of obvious pairs" begin
        spec, grammar, fs = _rc_setup(_rc_path("max_n", "split", "d0", "max3.sl"))
        x1 = _rc_term(grammar, "x1"); x2 = _rc_term(grammar, "x2")
        PSR.score!(fs, x1); PSR.score!(fs, x2)
        # Seed the pool with inputs where x1 and x2 are each not the maximum.
        PSR.score!(fs, RuleNode(4, [RuleNode(5, [x1, x2]), x1, x1]))
        pol = PSR.RecombinationPolicy(fs, :measure)
        known, ni, _ = PSR.classify(pol, x1, x1)
        @test known && ni                                # ifelse(g, x1, x1) never beats x1
        known, ni, rank = PSR.classify(pol, x1, x2)
        @test known && !ni                               # the max of two can satisfy more
        @test rank < length(spec.constraints) + 1
    end

    @testset "B: measure reproduces the stock enumeration; order loses nothing; prune only removes" begin
        spec, grammar, fs = _rc_setup(_rc_path("max_n", "split", "d0", "max3.sl"))
        stock = _rc_enumerate(grammar, nothing)
        for p in stock
            grammar.types[p.ind] === :Expr && PSR.score!(fs, p)
        end
        @test _rc_enumerate(grammar, PSR.RecombinationPolicy(fs, :measure)) == stock
        ordered = _rc_enumerate(grammar, PSR.RecombinationPolicy(fs, :order))
        @test length(ordered) == length(stock)
        @test Set(ordered) == Set(stock)
        pruned = _rc_enumerate(grammar, PSR.RecombinationPolicy(fs, :prune))
        @test issubset(Set(pruned), Set(stock))
        @test length(pruned) < length(stock)
    end

    @testset "D: joins complementary terminals, rejects unrealisable targets" begin
        spec, grammar, fs = _rc_setup(_rc_path("max_n", "split", "d0", "max3.sl"))
        x1 = _rc_term(grammar, "x1"); x2 = _rc_term(grammar, "x2")
        r1 = PSR.score!(fs, x1); r2 = PSR.score!(fs, x2)
        for gs in (PSR.GuardSynthesizer(fs), PSR.GuardSynthesizer(fs; fast_filter = false))
            T = findall(r1.satisfied .| r2.satisfied)
            p = PSR.synthesize_guard(gs, x1, x2, T)
            @test p isa RuleNode
            @test all(PSR.score!(fs, p).satisfied[T])
            # x1 and x2 alone cannot be right when x3 is the largest input.
            @test PSR.synthesize_guard(gs, x1, x2, collect(1:4)) === nothing
            @test gs.stats.infeasible_examples + gs.stats.infeasible_z3 >= 1
        end
    end

    @testset "D: guard completion solves from terminals ($(name))" for (name, path) in [
            ("max4 split", _rc_path("max_n", "split", "d0", "max4.sl")),
            ("max4 witness", _rc_path("max_n", "witness", "d0", "max4.sl")),
            ("piecewise4", _rc_path("piecewise_n", "d0", "piecewise4.sl")),
            ("array_search4", _rc_path("array_search_n", "d0", "array_search4.sl")),
        ]
        spec, grammar, fs = _rc_setup(path)
        bank = PSR.PartialSolutionBank(length(spec.constraints))
        for r in eachindex(grammar.rules)
            (grammar.types[r] === :Expr && grammar.isterminal[r]) || continue
            PSR.record!(bank, RuleNode(r), rulenode2expr(RuleNode(r), grammar), PSR.score!(fs, RuleNode(r)))
        end
        e = PSR.guard_completion!(PSR.GuardSynthesizer(fs), bank; time_budget = 60.0)
        @test e !== nothing
        exprs = PSR.candidate_exprs_from_rulenode(spec, grammar, e.program)
        @test CXR.verify_query(CXR.generate_query(spec, exprs)).status == :unsat
    end

    @testset "D: conj max_N — no complementary blocks; top-down (v4) still solves" begin
        for n in (3, 4)
            spec, grammar, fs = _rc_setup(_rc_path("max_n", "conj", "d0", "max$n.sl"))
            bank = PSR.PartialSolutionBank(length(spec.constraints))
            for r in eachindex(grammar.rules)
                (grammar.types[r] === :Expr && grammar.isterminal[r]) || continue
                PSR.record!(bank, RuleNode(r), rulenode2expr(RuleNode(r), grammar), PSR.score!(fs, RuleNode(r)))
            end
            gs = PSR.GuardSynthesizer(fs; top_down = false)
            @test PSR.guard_completion!(gs, bank; time_budget = 10.0) === nothing
            @test gs.stats.pairs_tried == 0
            gs4 = PSR.GuardSynthesizer(fs)
            e = PSR.guard_completion!(gs4, bank; time_budget = 30.0)
            @test e !== nothing
            @test gs4.stats.td_solved == 1
            exprs = PSR.candidate_exprs_from_rulenode(spec, grammar, e.program)
            @test CXR.verify_query(CXR.generate_query(spec, exprs)).status == :unsat
        end
    end

    @testset "D: top-down (v4) finishes array_search where bottom-up stalls" begin
        spec, grammar, fs = _rc_setup(_rc_path("array_search_n", "d0", "array_search13.sl"))
        bank = PSR.PartialSolutionBank(length(spec.constraints))
        for r in eachindex(grammar.rules)
            (grammar.types[r] === :Expr && grammar.isterminal[r]) || continue
            PSR.record!(bank, RuleNode(r), rulenode2expr(RuleNode(r), grammar), PSR.score!(fs, RuleNode(r)))
        end
        e = PSR.guard_completion!(PSR.GuardSynthesizer(fs), bank; time_budget = 60.0, levels = 8, max_blocks = 40)
        @test e !== nothing
        exprs = PSR.candidate_exprs_from_rulenode(spec, grammar, e.program)
        @test CXR.verify_query(CXR.generate_query(spec, exprs)).status == :unsat
    end

    @testset "D: disjunctive fallback joins non-adjacent intervals" begin
        spec, grammar, fs = _rc_setup(_rc_path("array_search_n", "d0", "array_search6.sl"))
        t(n) = _rc_term(grammar, n)
        for n in ("0", "1", "2", "5"); PSR.score!(fs, t(n)); end
        gs2 = PSR.GuardSynthesizer(fs)
        sat(p) = PSR.score!(fs, p).satisfied
        join(gs, A, B) = PSR.synthesize_guard(gs, A, B, findall(sat(A) .| sat(B)))
        A = join(gs2, t("0"), t("5"))       # regions 0 and 5: not adjacent
        B = join(gs2, t("1"), t("2"))       # regions 1 and 2
        @test A isa RuleNode && B isa RuleNode
        T = findall(sat(A) .| sat(B))
        @test join(gs2, A, B) === nothing                       # needs (k < x0) ∨ (k > x4)
        gs3 = PSR.GuardSynthesizer(fs; disjunctive = true)
        p = join(gs3, A, B)
        @test p isa RuleNode
        @test all(sat(p)[T])
        @test gs3.stats.found_disjunctive == 1
    end
end
