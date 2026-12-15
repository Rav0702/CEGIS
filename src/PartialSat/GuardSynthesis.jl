"""
    GuardSynthesis.jl

Idea D: build a better building block from two complementary ones by synthesising only
the guard that joins them.

For blocks `A`, `B` and a target constraint set `T` (here `sat(A) ∪ sat(B)`), write
`OK_P(x)` for "`P` satisfies every constraint of `T` at input `x`". Then

    ifelse(g, A, B) satisfies T   ⟺   ∀x:  ¬OK_B(x) ⇒ g(x) ⇒ OK_A(x)

so the guard has its own small specification, an interval between two predicates. It is
realisable only if `OK_A ∨ OK_B` holds everywhere (some branch is right at every input).

`synthesize_guard` solves that sub-problem by a small CEGIS loop:

1. examples are the scorer's counterexample pool plus every input Z3 returns here; at an
   example where `A` fails `T` the guard must be false, where `B` fails it must be true,
   where both fail the pair is unrealisable (no Z3 needed);
2. feasibility `∀x. OK_A ∨ OK_B` is checked once with Z3;
3. candidate guards — every grammar comparison between two *atoms* (start-type
   terminals, `A`, `B`, and small subterms of them), smallest first — are filtered on the
   examples and the survivors verified with Z3; a refuted guard contributes its
   counterexample as a new example.

`guard_completion!` runs this over complementary pairs of the best banked blocks, for a
few levels (new blocks join the pool), and records what it builds in the bank. Every
program it banks is re-scored by the `FactScorer`, so nothing enters the bank on the
strength of the guard argument alone.

Scope: guards are single comparisons. Grammars whose guards need `and`/`or`/`not`, or
whose guard nonterminal does not compare two start-type expressions, get no candidates.
"""

Base.@kwdef mutable struct GuardSynthStats
    calls::Int = 0               # completion phases run
    pairs_tried::Int = 0
    infeasible_examples::Int = 0 # pairs ruled out on the example pool
    infeasible_z3::Int = 0       # pairs ruled out by the Z3 feasibility check
    guards_considered::Int = 0
    guards_example_rejected::Int = 0
    z3_verifications::Int = 0    # candidate guards sent to Z3
    found::Int = 0               # pairs joined by a verified guard
    found_disjunctive::Int = 0   # ... of which by a two-comparison (g1 ∨ g2) guard
    banked::Int = 0              # ... whose program took a new or smaller bank slot
    failed::Int = 0              # feasible pairs where no candidate worked
    td_runs::Int = 0             # top-down completions attempted (v4)
    td_solved::Int = 0
    td_nodes::Int = 0            # regions visited
    td_z3::Int = 0               # leaf checks sent to Z3
    t_total::Float64 = 0.0
end

mutable struct GuardSynthesizer
    fs::FactScorer
    ic::Any                              # CEXGeneration.ImplicationChecker
    ite_rule::Int
    guard_pos::Int                       # guard child position in the ite rule
    branch_pos::Vector{Int}
    guard_rules::Vector{Int}             # comparison rules of the guard type over two start-type children
    terminals::Vector{RuleNode}          # start-type terminals
    max_atom_size::Int
    max_candidates::Int
    max_verifications::Int
    fast_filter::Bool                    # v2: filter candidates on precomputed atom values
    skip_dominated::Bool                 # v2: skip pairs that cannot improve the bank
    disjunctive::Bool                    # v3: fall back to two-comparison (g1 ∨ g2) guards
    top_down::Bool                       # v4: decision-tree completion when bottom-up stalls
    guard_ops::Dict{Int,Symbol}          # comparison rule => operator (for fast_filter)
    compiled_atoms::Dict{RuleNode,Any}
    stats::GuardSynthStats
end

function GuardSynthesizer(fs::FactScorer; max_atom_size::Int = 7, max_candidates::Int = 5000,
                          max_verifications::Int = 200, fast_filter::Bool = true,
                          skip_dominated::Bool = true, disjunctive::Bool = false,
                          top_down::Bool = true)
    g = fs.grammar
    ite = findfirst(r -> g.types[r] === fs.start_type && g.rules[r] isa Expr &&
                         g.rules[r].head === :call && g.rules[r].args[1] in (:ifelse, :ite),
                    eachindex(g.rules))
    ite === nothing && error("GuardSynthesizer: the grammar has no ifelse over the start type")
    kids = g.childtypes[ite]
    bpos = [k for (k, T) in enumerate(kids) if T === fs.start_type]
    gpos = findfirst(T -> T !== fs.start_type, kids)
    (length(bpos) == 2 && gpos !== nothing) || error("GuardSynthesizer: unexpected ifelse shape $(g.rules[ite])")
    gtype = kids[gpos]
    grules = [r for r in eachindex(g.rules) if g.types[r] === gtype &&
              g.childtypes[r] == [fs.start_type, fs.start_type]]
    terms = [RuleNode(r) for r in eachindex(g.rules) if g.types[r] === fs.start_type && g.isterminal[r]]
    ops = Dict{Int,Symbol}()
    for r in grules
        rule = g.rules[r]
        rule isa Expr && rule.head === :call && rule.args[1] in (:<, :<=, :>, :>=, :(==), :!=) &&
            (ops[r] = rule.args[1])
    end
    return GuardSynthesizer(fs, CEXGeneration.ImplicationChecker(fs.spec, String[]), ite, gpos, bpos,
                            grules, terms, max_atom_size, max_candidates, max_verifications,
                            fast_filter, skip_dominated, disjunctive, top_down, ops, Dict{RuleNode,Any}(),
                            GuardSynthStats())
end

"""SMT term of a start-type program, in free-variable names."""
function _term(fs::FactScorer, p::RuleNode)::String
    body = first(values(candidate_exprs_from_rulenode(fs.spec, fs.grammar, p)))
    body = _SF.params_to_free_vars(body, fs.param_names, fs.free_names)
    return fs.out_is_int ? _SF._wrap_bool_to_int(body) : body
end

"""`(and C[out := term] for C in T)` as SMT."""
function _ok_formula(fs::FactScorer, term::String, T::Vector{Int})::String
    parts = [_SF.substitute_synth_app(fs.spec.constraints[i], fs.synth_name, term) for i in T]
    return length(parts) == 1 ? parts[1] : "(and " * join(parts, " ") * ")"
end

"""Does `p` satisfy every constraint of `T` at input `w`? `nothing` if not evaluable."""
function _ok_at(fs::FactScorer, cp, w::Vector{Int}, T::Vector{Int})
    cp === nothing && return nothing
    out = _eval_or_nothing(cp, w, 0)
    out === nothing && return nothing
    fs.out_is_int || (out = Int(_b(out)))
    for i in T
        c = fs.compiled_constraints[i]
        c === nothing && return nothing
        v = _eval_or_nothing(c, w, out)
        v === nothing && return nothing
        _b(v) || return false
    end
    return true
end

"""Start-type subterms of `p` (including `p`), up to `max_size` nodes."""
function _subterms!(out::Vector{RuleNode}, gs::GuardSynthesizer, p::RuleNode, maxsize::Int)
    g = gs.fs.grammar
    g.types[p.ind] === gs.fs.start_type && length(p) <= maxsize && push!(out, p)
    for c in p.children
        c isa RuleNode && _subterms!(out, gs, c, maxsize)
    end
    return out
end

function _guard_candidates(gs::GuardSynthesizer, A::RuleNode, B::RuleNode)
    atoms = RuleNode[]
    append!(atoms, gs.terminals)
    push!(atoms, A, B)
    _subterms!(atoms, gs, A, gs.max_atom_size)
    _subterms!(atoms, gs, B, gs.max_atom_size)
    atoms = unique(atoms)
    cands = Tuple{Int,RuleNode}[]
    for r in gs.guard_rules, P in atoms, Q in atoms
        P == Q && continue
        push!(cands, (length(P) + length(Q), RuleNode(r, [P, Q])))
    end
    sort!(cands; by = first)
    return [c for (_, c) in cands[1:min(end, gs.max_candidates)]]
end

"""Compiled guard (Bool, as 0/1), or `nothing`."""
function _compile_guard(gs::GuardSynthesizer, gnode::RuleNode)
    fs = gs.fs
    s = try
        _SF.rulenode_to_smt2(gnode, fs.grammar; context_type = :bool)
    catch
        return nothing
    end
    s = _SF.params_to_free_vars(s, fs.param_names, fs.free_names)
    return (s, _compile(_SF.read_sexprs(s)[1], fs.var_index, fs.synth_name))
end

function _ite(gs::GuardSynthesizer, g::RuleNode, A::RuleNode, B::RuleNode)
    children = Vector{RuleNode}(undef, 3)
    children[gs.guard_pos] = g
    children[gs.branch_pos[1]] = A
    children[gs.branch_pos[2]] = B
    return RuleNode(gs.ite_rule, children)
end

function _cmp(op::Symbol, a::Int, b::Int)::Bool
    op === :< && return a < b
    op === :<= && return a <= b
    op === :> && return a > b
    op === :>= && return a >= b
    op === :(==) && return a == b
    return a != b
end

"""
Candidate guards as `(size, rule, i, j)` over `atoms`, smallest first. Without
`fast_filter` the RuleNodes are built and compiled one by one (v1); with it, a candidate
costs a few integer comparisons per example until it survives them all.
"""
function _candidate_index(gs::GuardSynthesizer, atoms::Vector{RuleNode})
    out = Tuple{Int,Int,Int,Int}[]
    for r in gs.guard_rules, i in eachindex(atoms), j in eachindex(atoms)
        i == j && continue
        push!(out, (length(atoms[i]) + length(atoms[j]), r, i, j))
    end
    sort!(out; by = first)
    return out[1:min(end, gs.max_candidates)]
end

function _atoms(gs::GuardSynthesizer, A::RuleNode, B::RuleNode)
    atoms = RuleNode[]
    append!(atoms, gs.terminals)
    push!(atoms, A, B)
    _subterms!(atoms, gs, A, gs.max_atom_size)
    _subterms!(atoms, gs, B, gs.max_atom_size)
    return unique(atoms)
end

"""
v2 of the candidate loop: atom values are computed once per example, candidates are
checked with integer comparisons, and only survivors are turned into SMT and verified.
"""
function _search_guard_fast(gs::GuardSynthesizer, A, B, T, ex, add_example!, okA, okB)
    fs = gs.fs; st = gs.stats
    atoms = _atoms(gs, A, B)
    compiled = [get!(() -> _compile_program(fs, a), gs.compiled_atoms, a) for a in atoms]
    any(isnothing, compiled) && return :fallback
    vals = [Int[] for _ in atoms]          # vals[a][e]
    function extend_vals!()
        for (k, c) in enumerate(compiled), e in (length(vals[k]) + 1):length(ex)
            v = _eval_or_nothing(c, ex[e][1], 0)
            push!(vals[k], v === nothing ? typemin(Int) : v)   # typemin: no information
        end
    end
    extend_vals!()
    verifications = 0
    for (_, r, i, j) in _candidate_index(gs, atoms)
        op = get(gs.guard_ops, r, nothing)
        op === nothing && return :fallback
        st.guards_considered += 1
        vi = vals[i]; vj = vals[j]
        consistent = true
        for e in eachindex(ex)
            (vi[e] == typemin(Int) || vj[e] == typemin(Int)) && continue
            gv = _cmp(op, vi[e], vj[e])
            _, a, b = ex[e]
            if (gv && !a) || (!gv && !b)
                consistent = false
                break
            end
        end
        if !consistent
            st.guards_example_rejected += 1
            continue
        end
        verifications >= gs.max_verifications && break
        verifications += 1
        st.z3_verifications += 1
        gnode = RuleNode(r, [atoms[i], atoms[j]])
        compiled_g = _compile_guard(gs, gnode)
        compiled_g === nothing && continue
        gsmt, _ = compiled_g
        status, model = CEXGeneration.check_implication_model(gs.ic, String[],
            "(and (=> $gsmt $okA) (=> (not $gsmt) $okB))")
        if status === :valid
            return gnode
        elseif model !== nothing
            vals_w = Int[_as_int(model[nm]) for nm in fs.free_names]
            _add_witness!(fs, model)
            add_example!(vals_w) === :both_fail && return nothing
            extend_vals!()
        end
    end
    gs.disjunctive || return nothing
    return _search_disjunctive(gs, atoms, vals, ex, add_example!, extend_vals!, okA, okB,
                               gs.max_verifications - verifications)
end

"""
v3 fallback: a guard `g1 ∨ g2` of two comparisons, built as `ifelse(g1, A, ifelse(g2, A, B))`
(or with `A` and `B` swapped, which realises `¬g1 ∧ ¬g2` for `A`). On the examples each
`gᵢ` must be false wherever the branch it routes to fails; `g1` is the candidate covering
most of the inputs that must reach that branch, `g2` must cover the rest. Z3 verifies the
disjunction; refutations become examples. Returns `(:disj, g1, g2, swapped)` or `nothing`.
"""
function _search_disjunctive(gs::GuardSynthesizer, atoms, vals, ex, add_example!, extend_vals!,
                             okA, okB, budget::Int)
    fs = gs.fs; st = gs.stats
    index = _candidate_index(gs, atoms)
    rounds = 0
    while budget > 0 && rounds < 50
        rounds += 1
        found_any = false
        for swapped in (false, true)
            # route = branch the disjunction sends inputs to; must[e]: input must reach it,
            # forbid[e]: input must not reach it.
            must   = [swapped ? !a : !b for (_, a, b) in ex]
            forbid = [swapped ? !b : !a for (_, a, b) in ex]
            any(must) || continue
            sound = Tuple{Int,Int,Int,BitVector}[]      # (rule, i, j, coverage of `must`)
            for (_, r, i, j) in index
                op = get(gs.guard_ops, r, nothing)
                op === nothing && continue
                vi = vals[i]; vj = vals[j]
                ok = true
                cov = falses(length(ex))
                for e in eachindex(ex)
                    (vi[e] == typemin(Int) || vj[e] == typemin(Int)) && continue
                    gv = _cmp(op, vi[e], vj[e])
                    if gv && forbid[e]
                        ok = false
                        break
                    end
                    cov[e] = gv && must[e]
                end
                ok && any(cov) && push!(sound, (r, i, j, cov))
            end
            isempty(sound) && continue
            sort!(sound; by = t -> -count(t[4]))
            for (r1, i1, j1, c1) in sound[1:min(end, 8)]
                rest = must .& .!c1
                k = findfirst(t -> all(t[4] .| .!rest), sound)
                k === nothing && continue
                r2, i2, j2, _ = sound[k]
                g1 = RuleNode(r1, [atoms[i1], atoms[j1]]); g2 = RuleNode(r2, [atoms[i2], atoms[j2]])
                c1g = _compile_guard(gs, g1); c2g = _compile_guard(gs, g2)
                (c1g === nothing || c2g === nothing) && continue
                disj = "(or $(c1g[1]) $(c2g[1]))"
                budget -= 1
                st.z3_verifications += 1
                formula = swapped ? "(and (=> $disj $okB) (=> (not $disj) $okA))" :
                                    "(and (=> $disj $okA) (=> (not $disj) $okB))"
                status, model = CEXGeneration.check_implication_model(gs.ic, String[], formula)
                if status === :valid
                    return (:disj, g1, g2, swapped)
                elseif model !== nothing
                    vals_w = Int[_as_int(model[nm]) for nm in fs.free_names]
                    _add_witness!(fs, model)
                    add_example!(vals_w) === :both_fail && return nothing
                    extend_vals!()
                    found_any = true
                    break          # examples changed: recompute the sound candidates
                end
                budget <= 0 && return nothing
            end
            found_any && break
        end
        found_any || return nothing
    end
    return nothing
end

"""
    synthesize_guard(gs, A, B, T) -> Union{Nothing, RuleNode}

A verified program `ifelse(g, A, B)` satisfying every constraint index in `T`, or
`nothing` (unrealisable, or no candidate guard works).
"""
function synthesize_guard(gs::GuardSynthesizer, A::RuleNode, B::RuleNode, T::Vector{Int})
    fs = gs.fs; st = gs.stats
    st.pairs_tried += 1
    cA = _compile_program(fs, A); cB = _compile_program(fs, B)
    # examples: (input, okA, okB)
    ex = Tuple{Vector{Int},Bool,Bool}[]
    function add_example!(w::Vector{Int})
        a = _ok_at(fs, cA, w, T); b = _ok_at(fs, cB, w, T)
        (a === nothing || b === nothing) && return :skip
        push!(ex, (w, a, b))
        return (!a && !b) ? :both_fail : :ok
    end
    for w in fs.witness_vals
        if add_example!(w) === :both_fail
            st.infeasible_examples += 1
            return nothing
        end
    end

    termA = _term(fs, A); termB = _term(fs, B)
    okA = _ok_formula(fs, termA, T); okB = _ok_formula(fs, termB, T)
    status, model = CEXGeneration.check_implication_model(gs.ic, String[], "(or $okA $okB)")
    if status !== :valid
        st.infeasible_z3 += 1
        model === nothing || _add_witness!(fs, model)
        return nothing
    end

    if gs.fast_filter
        g = _search_guard_fast(gs, A, B, T, ex, add_example!, okA, okB)
        if g isa RuleNode
            st.found += 1
            return _ite(gs, g, A, B)
        elseif g isa Tuple
            _, g1, g2, swapped = g
            st.found += 1; st.found_disjunctive += 1
            X, Y = swapped ? (B, A) : (A, B)       # the disjunction routes to X
            return _ite(gs, g1, X, _ite(gs, g2, X, Y))
        elseif g === nothing
            st.failed += 1
            return nothing
        end
        # :fallback — an atom or operator the fast path cannot evaluate; use v1 below
    end

    verifications = 0
    for gnode in _guard_candidates(gs, A, B)
        st.guards_considered += 1
        compiled = _compile_guard(gs, gnode)
        compiled === nothing && continue
        gsmt, cg = compiled
        cg === nothing && continue
        consistent = true
        for (w, a, b) in ex
            v = _eval_or_nothing(cg, w, 0)
            v === nothing && continue
            gv = _b(v)
            if (gv && !a) || (!gv && !b)
                consistent = false
                break
            end
        end
        if !consistent
            st.guards_example_rejected += 1
            continue
        end
        verifications >= gs.max_verifications && break
        verifications += 1
        st.z3_verifications += 1
        status, model = CEXGeneration.check_implication_model(gs.ic, String[],
            "(and (=> $gsmt $okA) (=> (not $gsmt) $okB))")
        if status === :valid
            children = Vector{RuleNode}(undef, 3)
            children[gs.guard_pos] = gnode
            children[gs.branch_pos[1]] = A
            children[gs.branch_pos[2]] = B
            st.found += 1
            return RuleNode(gs.ite_rule, children)
        elseif model !== nothing
            vals = Int[_as_int(model[nm]) for nm in fs.free_names]
            _add_witness!(fs, model)
            add_example!(vals) === :both_fail && return nothing   # cannot happen after feasibility
        end
    end
    st.failed += 1
    return nothing
end

"""
    guard_completion!(gs, bank; time_budget, max_blocks, max_pairs, levels, verbose)

Join complementary pairs of the best banked blocks with synthesised guards, for up to
`levels` passes (blocks built in one pass can be paired in the next). Returns the
`BankEntry` of a full solution if one is built, else `nothing`.
"""
function guard_completion!(gs::GuardSynthesizer, bank::PartialSolutionBank;
                           time_budget::Float64 = 10.0, max_blocks::Int = 24,
                           max_pairs::Int = 300, levels::Int = 4, verbose::Bool = false)
    fs = gs.fs; st = gs.stats
    st.calls += 1
    t0 = time()
    tried = Set{Tuple{RuleNode,RuleNode}}()
    try
        for level in 1:levels
            entries = sort([e for e in values(bank.by_subset) if e.program isa RuleNode];
                           by = e -> (-e.result.n_satisfied, e.size))
            entries = entries[1:min(end, max_blocks)]
            pairs = Tuple{Int,Int,BankEntry,BankEntry}[]
            for i in eachindex(entries), j in (i + 1):length(entries)
                a = entries[i]; b = entries[j]
                ua = a.result.satisfied; ub = b.result.satisfied
                un = ua .| ub
                (un == ua || un == ub) && continue           # not complementary
                ((a.program, b.program) in tried) && continue
                if gs.skip_dominated
                    # a join has at least |A| + |B| + 3 nodes (ifelse + a comparison)
                    held = get(bank.by_subset, findall(un), nothing)
                    held !== nothing && held.size <= a.size + b.size + 3 && continue
                end
                push!(pairs, (count(un), a.size + b.size, a, b))
            end
            sort!(pairs; by = p -> (-p[1], p[2]))
            built = 0
            for (_, _, a, b) in pairs[1:min(end, max_pairs)]
                time() - t0 > time_budget && return nothing
                push!(tried, (a.program, b.program))
                T = findall(a.result.satisfied .| b.result.satisfied)
                p = synthesize_guard(gs, a.program, b.program, T)
                p === nothing && continue
                res = score!(fs, p)
                all(res.satisfied[T]) || @warn "guard synthesis: built program misses its target" T res.satisfied
                key = findall(res.satisfied)
                before = get(bank.by_subset, key, nothing)
                entry = record!(bank, p, rulenode2expr(p, fs.grammar), res)
                after = get(bank.by_subset, key, nothing)
                if after !== before
                    st.banked += 1; built += 1
                    verbose && println("   guard synthesis: $(res.n_satisfied)/$(res.n_total) $(entry.expr)")
                end
                is_full(res) && return entry
            end
            built == 0 && break
        end
        if gs.top_down
            remaining = time_budget - (time() - t0)
            remaining > 0 && return top_down_completion!(gs, bank; time_budget = remaining)
        end
        return nothing
    finally
        st.t_total += time() - t0
    end
end

# ── v4: top-down (decision-tree) completion ─────────────────────────────────────
#
# Bottom-up joining needs complementary constraint *sets*, so it cannot act on a coarse
# spec (one conjunctive constraint), and it pairs blocks by sets alone, blind to where in
# the input space each block is right — which on interval-shaped specs builds blocks no
# single comparison can extend. Top-down completion works on the *full* spec instead, in
# the style of EUSolver's decision-tree unification:
#
#   solve(region π):
#     a banked block P with  ∀x. π(x) ⇒ P satisfies every constraint at x   → leaf P
#     otherwise split π by a comparison g chosen on the examples, and return
#     ifelse(g, solve(π ∧ g), solve(π ∧ ¬g))
#
# Leaf checks are Z3 queries under the path condition; a refuted leaf adds its
# counterexample (an input inside π) to the examples. The split maximises how many
# examples on each side the best single block gets right, then balance.

mutable struct _TD
    blocks::Vector{RuleNode}
    compiled::Vector{Any}
    okf::Vector{String}               # SMT: block satisfies every constraint
    ex::Vector{Vector{Int}}
    ok::Vector{BitVector}             # ok[b][e]
    atoms::Vector{RuleNode}
    atom_compiled::Vector{Any}
    vals::Vector{Vector{Int}}         # vals[a][e]
    guards::Vector{Tuple{Int,Int,Int}}
    guard_smt::Dict{Tuple{Int,Int,Int},String}
    t0::Float64
    budget::Float64
end

function _td_extend!(gs::GuardSynthesizer, td::_TD)
    fs = gs.fs
    allT = collect(1:length(fs.constraint_sexprs))
    for (b, c) in enumerate(td.compiled), e in (length(td.ok[b]) + 1):length(td.ex)
        v = _ok_at(fs, c, td.ex[e], allT)
        push!(td.ok[b], v === true)
    end
    for (a, c) in enumerate(td.atom_compiled), e in (length(td.vals[a]) + 1):length(td.ex)
        v = _eval_or_nothing(c, td.ex[e], 0)
        push!(td.vals[a], v === nothing ? typemin(Int) : v)
    end
end

function _td_add_example!(gs::GuardSynthesizer, td::_TD, model)
    model === nothing && return false
    fs = gs.fs
    w = Int[_as_int(model[nm]) for nm in fs.free_names]
    w in td.ex && return false
    push!(td.ex, w)
    _add_witness!(fs, model)
    _td_extend!(gs, td)
    return true
end

_td_holds(gs, td, (r, i, j)::Tuple{Int,Int,Int}, e::Int) =
    _cmp(gs.guard_ops[r], td.vals[i][e], td.vals[j][e])

function _td_in(gs, td, path, e)
    for (g, pol) in path
        _td_holds(gs, td, g, e) == pol || return false
    end
    return true
end

function _td_guard_smt(gs, td, g)
    get!(td.guard_smt, g) do
        r, i, j = g
        _compile_guard(gs, RuleNode(r, [td.atoms[i], td.atoms[j]]))[1]
    end
end

_td_premises(gs, td, path) = String[pol ? _td_guard_smt(gs, td, g) : "(not $(_td_guard_smt(gs, td, g)))"
                                    for (g, pol) in path]

function _td_solve(gs::GuardSynthesizer, td::_TD, path, depth::Int)
    st = gs.stats
    st.td_nodes += 1
    time() - td.t0 > td.budget && return nothing
    # Leaf: a block right on every example in the region, then proved right on the region.
    for _ in 1:30
        E = [e for e in eachindex(td.ex) if _td_in(gs, td, path, e)]
        cands = [b for b in eachindex(td.blocks) if all(e -> td.ok[b][e], E)]
        isempty(cands) && break
        sort!(cands; by = b -> length(td.blocks[b]))
        refuted = false
        for b in cands[1:min(end, 3)]
            st.td_z3 += 1
            status, model = CEXGeneration.check_implication_model(gs.ic, _td_premises(gs, td, path), td.okf[b])
            status === :valid && return td.blocks[b]
            if _td_add_example!(gs, td, model)
                refuted = true
                break
            end
        end
        refuted || break
    end
    depth <= 0 && return nothing
    # Too few examples in the region to choose a split: ask Z3 where the block that is
    # right most often in the region goes wrong, inside the region.
    E = [e for e in eachindex(td.ex) if _td_in(gs, td, path, e)]
    tries = 0
    while length(E) < 2 && tries < 4
        tries += 1
        b = argmax(b -> (count(e -> td.ok[b][e], E), -length(td.blocks[b])), eachindex(td.blocks))
        st.td_z3 += 1
        status, model = CEXGeneration.check_implication_model(gs.ic, _td_premises(gs, td, path), td.okf[b])
        status === :valid && return td.blocks[b]
        _td_add_example!(gs, td, model) || break
        E = [e for e in eachindex(td.ex) if _td_in(gs, td, path, e)]
    end
    length(E) < 2 && return nothing
    # Split.
    cover(S) = isempty(S) ? 0 : maximum(count(e -> td.ok[b][e], S) for b in eachindex(td.blocks))
    scored = Tuple{Int,Int,Int,Tuple{Int,Int,Int}}[]
    for g in td.guards
        L = Int[]; R = Int[]
        for e in E
            v = td.vals[g[2]][e]; w = td.vals[g[3]][e]
            (v == typemin(Int) || w == typemin(Int)) && @goto skip
            push!(_td_holds(gs, td, g, e) ? L : R, e)
        end
        (isempty(L) || isempty(R)) && @goto skip
        push!(scored, (cover(L) + cover(R), -abs(length(L) - length(R)),
                       -(length(td.atoms[g[2]]) + length(td.atoms[g[3]])), g))
        @label skip
    end
    isempty(scored) && return nothing
    sort!(scored; rev = true)
    for (_, _, _, g) in scored[1:min(end, 2)]
        left = _td_solve(gs, td, vcat(path, [(g, true)]), depth - 1)
        left === nothing && continue
        right = _td_solve(gs, td, vcat(path, [(g, false)]), depth - 1)
        right === nothing && continue
        r, i, j = g
        return _ite(gs, RuleNode(r, [td.atoms[i], td.atoms[j]]), left, right)
    end
    return nothing
end

"""
    top_down_completion!(gs, bank; time_budget, max_blocks, max_depth) -> Union{Nothing, BankEntry}

Decision-tree completion over the banked blocks (see above). Records and returns the
full solution if one is built and re-scores as full.
"""
function top_down_completion!(gs::GuardSynthesizer, bank::PartialSolutionBank;
                              time_budget::Float64 = 30.0, max_blocks::Int = 60, max_depth::Int = 12)
    fs = gs.fs; st = gs.stats
    st.td_runs += 1
    allT = collect(1:length(fs.constraint_sexprs))
    # Leaf pool. The bank keeps one program per satisfied-constraint *set*, which hides
    # blocks that are right on different *regions* (under one conjunctive constraint,
    # x1, x2 and x3 all satisfy the empty set and only one survives). So draw from every
    # program the scorer has seen and keep the smallest per *behaviour* — outputs on the
    # current examples plus a fixed random sample. (Deduplicating on correctness over the
    # few current examples merged x1 and x4 on max4 and lost x4.) Leaves are verified by
    # Z3, so an occasional false merge costs completeness, never soundness.
    progs = unique(vcat(gs.terminals,
                        RuleNode[e.program for e in values(bank.by_subset) if e.program isa RuleNode],
                        collect(keys(fs.cache))))
    sort!(progs; by = length)
    progs = progs[1:min(end, 3000)]
    vt = fs.css.env.var_types
    state = Ref(UInt64(0x9E3779B97F4A7C15))       # fixed-seed LCG (no Random dependency)
    draw(lo, hi) = (state[] = state[] * 0x5851F42D4C957F2D + 0x14057B7EF767814F;
                    lo + Int((state[] >> 33) % UInt64(hi - lo + 1)))
    sample = vcat([copy(w) for w in fs.witness_vals],
                  [Int[vt[nm] === :bool ? draw(0, 1) : draw(-20, 20) for nm in fs.free_names] for _ in 1:64])
    seen_sig = Set{Vector{Int}}()
    pool = Tuple{Int,Int,RuleNode,Any}[]
    for p in progs
        c = _compile_program(fs, p)
        c === nothing && continue
        sig = Int[(v = _eval_or_nothing(c, w, 0); v === nothing ? typemin(Int) : v) for w in sample]
        sig in seen_sig && continue
        push!(seen_sig, sig)
        right = count(w -> _ok_at(fs, c, w, allT) === true, sample)
        push!(pool, (p in gs.terminals ? 1 : 0, right, p, c))
    end
    sort!(pool; by = t -> (-t[1], -t[2], length(t[3])))     # terminals first, then most often right
    pool = [(t[2], t[3], t[4]) for t in pool[1:min(end, max_blocks)]]
    blocks = RuleNode[t[2] for t in pool]
    compiled = Any[t[3] for t in pool]
    isempty(blocks) && return nothing
    okf = [_ok_formula(fs, _term(fs, b), allT) for b in blocks]
    atoms = unique(vcat(gs.terminals, [b for b in blocks if length(b) <= gs.max_atom_size]))
    atom_c = Any[_compile_program(fs, a) for a in atoms]
    keepa = [i for i in eachindex(atoms) if atom_c[i] !== nothing]
    atoms = atoms[keepa]; atom_c = atom_c[keepa]
    guards = [(r, i, j) for r in gs.guard_rules if haskey(gs.guard_ops, r)
                        for i in eachindex(atoms) for j in eachindex(atoms) if i != j]
    td = _TD(blocks, compiled, okf, [copy(w) for w in fs.witness_vals], [BitVector() for _ in blocks],
             atoms, atom_c, [Int[] for _ in atoms], guards, Dict{Tuple{Int,Int,Int},String}(),
             time(), time_budget)
    _td_extend!(gs, td)
    p = _td_solve(gs, td, Tuple{Tuple{Int,Int,Int},Bool}[], max_depth)
    p === nothing && return nothing
    res = score!(fs, p)
    entry = record!(bank, p, rulenode2expr(p, fs.grammar), res)
    is_full(res) || (@warn "top-down completion: built program is not full" res.satisfied; return nothing)
    st.td_solved += 1
    return entry
end
