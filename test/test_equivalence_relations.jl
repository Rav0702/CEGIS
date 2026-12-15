"""
Tests for the bank equivalence relations of thesis RQ3
(`CEGIS.PartialSat.spec_derived_samples`, `round_inputs`, `GateMirror`, `MergeLog`).

The relations differ only in the inputs the bank compares outputs on, so these tests pin
the inputs each relation uses (EQ2–EQ4), and that the merge record replays the iterator's
own gate: the programs it reports as kept are exactly the ones the iterator yields.
"""

using Random

const PSE = CEGIS.PartialSat
const CXE = CEGIS.CEXGeneration

function _eq_spec(constraints::Vector{String}, vars::Vector{String}; f = "f")
    spec = CXE.Spec()
    spec.logic = "LIA"
    spec.synth_funs = [CXE.SynthFun(f, [(v, "Int") for v in vars], "Int")]
    spec.free_vars = [CXE.FreeVar(v, "Int") for v in vars]
    spec.constraints = constraints
    return spec
end

_eq_clia(dir, file) = joinpath(CEGIS_ROOT, "benchmarks", "sygus_clia_2018", dir, file)

@testset "Equivalence relations (RQ3)" begin

    @testset "EQ4: piecewise gets a point in every case and both sides of every threshold" begin
        spec = _eq_spec(["(=> (< x 10) (= (f x) 8))",
                         "(=> (and (>= x 10) (< x 20)) (= (f x) 2))",
                         "(=> (>= x 20) (= (f x) 9))"], ["x"])
        pts, st = PSE.spec_derived_samples(spec; n_samples = 32)
        xs = Set(p[:x] for p in pts)
        @test st.n_derived == length(pts)            # no padding given
        @test st.regions == 3
        @test issubset([9, 10, 19, 20], xs)
        @test any(<(10), xs) && any(x -> 10 <= x < 20, xs) && any(>=(20), xs)
        @test length(xs) == length(pts)              # every point distinct
    end

    @testset "EQ4: array_sum2 gets both sides of x1 + x2 > 5" begin
        spec = CXE.parse_spec_from_file(_eq_clia("array_sum_5", "array_sum2.sl"))
        pts, st = PSE.spec_derived_samples(spec; n_samples = 32)
        sums = Set(p[:x1] + p[:x2] for p in pts)
        @test 5 in sums && 6 in sums
        @test st.boundaries >= 2
    end

    @testset "EQ4: max gets tie points" begin
        spec = CXE.parse_spec_from_file(_eq_clia("max", "max3.sl"))
        pts, st = PSE.spec_derived_samples(spec; n_samples = 32)
        @test st.ties > 0
        @test any(p -> p[:x] == p[:y] || p[:y] == p[:z] || p[:x] == p[:z], pts)
        @test any(p -> abs(p[:x] - p[:y]) == 1 || abs(p[:y] - p[:z]) == 1 || abs(p[:x] - p[:z]) == 1, pts)
    end

    @testset "EQ4: truncated to n_samples, padded from the sample, deterministic" begin
        spec = CXE.parse_spec_from_file(_eq_clia("array_search", "array_search8.sl"))
        pts, st = PSE.spec_derived_samples(spec; n_samples = 16)
        @test length(pts) == 16 && st.n_derived == 16
        small = _eq_spec(["(=> (< x 10) (= (f x) 8))", "(=> (>= x 10) (= (f x) 9))"], ["x"])
        pad = PSE.observational_samples(small; n_samples = 32, rng = MersenneTwister(1234))
        p1, s1 = PSE.spec_derived_samples(small; n_samples = 32, pad)
        p2, _ = PSE.spec_derived_samples(small; n_samples = 32, pad)
        @test p1 == p2
        @test s1.n_padded > 0 && s1.n_derived + s1.n_padded == length(p1)
        @test length(Set(p[:x] for p in p1)) == length(p1)
        @test p1[s1.n_derived+1:end] == unique(p for p in pad if !(p in p1[1:s1.n_derived]))[1:s1.n_padded]
    end

    @testset "EQ1–EQ3 inputs per round" begin
        vars = [:x, :y]
        base = [Dict{Symbol,Any}(:x => i, :y => -i) for i in 1:32]
        w(i) = Dict{String,Any}("x" => 100 + i, "y" => i)
        @test PSE.round_inputs(:observational, base, nothing, Dict{String,Any}[], vars) === base
        # EQ2 starts from the all-zero input, then the newest counterexamples
        @test PSE.round_inputs(:cex, base, nothing, Dict{String,Any}[], vars) == [Dict{Symbol,Any}(:x => 0, :y => 0)]
        pool = [w(i) for i in 1:40]
        got = PSE.round_inputs(:cex, base, nothing, pool, vars; n = 32)
        @test length(got) == 32
        @test got[1] == Dict{Symbol,Any}(:x => 0, :y => 0)
        @test got[2] == Dict{Symbol,Any}(:x => 140, :y => 40)       # newest first
        @test got[end] == Dict{Symbol,Any}(:x => 110, :y => 10)
        # EQ3 keeps the front of the sample and replaces at most n_mixed of its last points
        mixed = PSE.round_inputs(:mixed, base, nothing, [w(1), w(2)], vars; n_mixed = 16)
        @test length(mixed) == 32
        @test mixed[1:30] == base[1:30]
        @test Set(mixed[31:32]) == Set([Dict{Symbol,Any}(:x => 101, :y => 1), Dict{Symbol,Any}(:x => 102, :y => 2)])
        full = PSE.round_inputs(:mixed, base, nothing, pool, vars; n_mixed = 16)
        @test length(full) == 32 && full[1:16] == base[1:16]
        @test all(d -> d[:x] > 100, full[17:32])
        # a counterexample missing a variable is skipped
        @test PSE.round_inputs(:cex, base, nothing, [Dict{String,Any}("x" => 5)], vars) ==
              [Dict{Symbol,Any}(:x => 0, :y => 0)]
    end

    @testset "merge log: reservoir is bounded and counts every merge" begin
        ml = PSE.MergeLog(; capacity = 5, rng = MersenneTwister(1))
        for i in 1:100
            PSE.log_merge!(ml, :Expr, RuleNode(1), RuleNode(2))
        end
        @test ml.n_merges == 100 && length(ml.pairs) == 5
    end

    @testset "gate mirror replays the iterator's gate" begin
        g = @csgrammar begin
            Expr = x | 0 | 1
            Expr = Expr + Expr
            Expr = Expr - Expr
        end
        inputs = [Dict{Symbol,Any}(:x => v) for v in (-2, 0, 3)]
        ml = PSE.MergeLog(; capacity = 10_000, rng = MersenneTwister(2))
        gate = PSE.GateMirror(ml)
        out(p) = Any[HerbInterpret.execute_on_input(g, p, d) for d in inputs]
        function sig(p)
            s = out(p)
            PSE.observe!(gate, HerbGrammar.return_type(g, p), s, p)
            return s
        end
        it = HerbSearch.CostBasedBottomUpIterator(g, :Expr; max_depth = 3, max_size = 7, max_cost = 4.0,
                                                  current_costs = fill(1.0, length(g.rules)),
                                                  program_to_outputs = sig)
        yielded = [deepcopy(p) for p in it]
        # HerbSearch yields every program it builds; the relation only decides which of
        # them enter the bank and are combined further. The bank must hold exactly the
        # programs the mirror kept.
        bank = HerbSearch.get_bank(it)
        inbank = Set{RuleNode}()
        for T in HerbSearch.get_types(bank), c in HerbSearch.get_measures(bank, T)
            union!(inbank, HerbSearch.get_programs(bank, T, c))
        end
        kept = Set(values(gate.reps))
        @test !isempty(yielded) && ml.n_merges > 0
        @test inbank == kept
        @test all(((_, _, _, q),) -> !(q in inbank), ml.pairs)     # nothing merged entered the bank
        @test all(((_, _, p, q),) -> out(p) == out(q) && p != q, ml.pairs)
        @test ml.n_merges == length(ml.pairs)                      # capacity not reached here
        # the pairs translate to SMT for the offline check
        smt = PSE.merge_pairs_smt(ml, g)
        @test all(m -> !isempty(m.kept) && !isempty(m.dropped), smt)
    end

    @testset "class gate: discard (k=1) = the old gate; keep-k; verified merging" begin
        g = @csgrammar begin
            Expr = x | 0 | 1
            Expr = Expr + Expr
            Expr = Expr - Expr
        end
        # One input only, so the sample merges many programs that differ elsewhere.
        inputs = [Dict{Symbol,Any}(:x => 0)]
        out(p) = Any[HerbInterpret.execute_on_input(g, p, d) for d in inputs]
        wide(p) = [HerbInterpret.execute_on_input(g, p, Dict{Symbol,Any}(:x => v)) for v in -5:5]
        function run(gate)
            sig(p) = first(PSE.gate!(gate, HerbGrammar.return_type(g, p), out(p), p))
            it = HerbSearch.CostBasedBottomUpIterator(g, :Expr; max_depth = 3, max_size = 7, max_cost = 4.0,
                                                      current_costs = fill(1.0, length(g.rules)),
                                                      program_to_outputs = sig)
            n = count(_ -> true, it)
            bank = HerbSearch.get_bank(it)
            inbank = Set{RuleNode}()
            for T in HerbSearch.get_types(bank), c in HerbSearch.get_measures(bank, T)
                union!(inbank, HerbSearch.get_programs(bank, T, c))
            end
            return n, inbank
        end
        ml1 = PSE.MergeLog(; capacity = 10_000, rng = MersenneTwister(3))
        g1 = PSE.ClassGate(; merge_log = ml1)
        n1, bank1 = run(g1)
        # k = 1 keeps exactly the first program per class, like GateMirror
        @test bank1 == Set(values(PSE.class_reps(g1))) && g1.n_extra == 0 && ml1.n_merges > 0
        mirror = PSE.GateMirror()
        it = HerbSearch.CostBasedBottomUpIterator(g, :Expr; max_depth = 3, max_size = 7, max_cost = 4.0,
                                                  current_costs = fill(1.0, length(g.rules)),
                                                  program_to_outputs = p -> (s = out(p); PSE.observe!(mirror, :Expr, s, p); s))
        @test count(_ -> true, it) == n1 && Set(values(mirror.reps)) == bank1

        g3 = PSE.ClassGate(; k = 3)
        _, bank3 = run(g3)
        members3 = Set(m for v in values(g3.members) for (m, _) in v)
        @test bank3 == members3
        @test all(v -> length(v) <= 3, values(g3.members))
        @test length(bank3) > length(bank1) && g3.n_extra == length(bank3) - length(g3.members)

        spec = _eq_spec(["(>= (f x) x)"], ["x"])
        mlv = PSE.MergeLog(; capacity = 10_000, rng = MersenneTwister(4))
        v = PSE.MergeVerifier(spec, g; max_compare = 50)
        gv = PSE.ClassGate(; verifier = v, merge_log = mlv)
        _, bankv = run(gv)
        # only true duplicates are dropped: every merged pair agrees on every input
        @test mlv.n_merges > 0 && all(((_, _, p, q),) -> wide(p) == wide(q), mlv.pairs)
        # and the bank keeps one program per true behaviour (within max_compare)
        @test length(unique(wide.(collect(bankv)))) == length(bankv)
        @test length(bankv) > length(bank1) && v.n_checks > 0 && v.n_unknown == 0

        # smallest: every class's smallest program that reached the gate is in the bank
        reached = Dict{Any,Int}()
        gs = PSE.ClassGate(; smallest = true)
        function sigs(p)
            o = out(p)
            reached[o] = min(get(reached, o, typemax(Int)), length(p))
            first(PSE.gate!(gs, :Expr, o, p))
        end
        it = HerbSearch.CostBasedBottomUpIterator(g, :Expr; max_depth = 3, max_size = 7, max_cost = 4.0,
                                                  current_costs = fill(1.0, length(g.rules)),
                                                  program_to_outputs = sigs)
        foreach(_ -> nothing, it)
        bank = HerbSearch.get_bank(it)
        inbank = Set{RuleNode}()
        for T in HerbSearch.get_types(bank), c in HerbSearch.get_measures(bank, T)
            union!(inbank, HerbSearch.get_programs(bank, T, c))
        end
        best = Dict{Any,Int}()
        for p in inbank
            o = out(p); best[o] = min(get(best, o, typemax(Int)), length(p))
        end
        @test best == reached
        @test gs.n_extra == gs.n_smaller
    end
end
