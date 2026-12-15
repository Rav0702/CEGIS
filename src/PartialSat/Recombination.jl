"""
    Recombination.jl

Idea B: use what the scorer knows about the bank to steer which `ifelse` combinations the
bottom-up `combine` step generates.

`ifelse(g, A, B)` returns one of its two branches at every input. So if some stored
counterexample `w` breaks constraint `C` for *both* `A` and `B`, then `ifelse(g, A, B)`
breaks `C` at `w` for every guard `g`. Collecting those constraints gives a sound upper
bound on what any guard can achieve:

    sat(ifelse(g, A, B))  ⊆  U(A, B) = { C : no stored input breaks C for both A and B }

and `U(A, B) ⊇ sat(A) ∪ sat(B)` always (an input never breaks a constraint the program
satisfies universally).

A combination is **non-improving** when `U(A, B) = sat(A)` or `U(A, B) = sat(B)`: no guard
can make it satisfy anything its better branch does not already satisfy. That is a
statement about *universal* satisfaction only. A non-improving `ifelse` can still be the
indispensable middle of a solution — `ifelse(x1 < x2, x2, x1)` satisfies nothing more than
`x1` under a single conjunctive max3 constraint, yet the max3 solution is built from it —
so pruning on it is a heuristic, not a sound reduction. The policies:

- `:measure` — classify every `ifelse` combination, change nothing (for diagnostics);
- `:prune`   — drop non-improving `ifelse` combinations;
- `:order`   — keep everything, but inside one cost tier enumerate combinations with a
  larger `U` first and non-improving ones last. The priority is perturbed by at most
  ~1e-5, far below the 0.1 granularity of the rule costs, so no combination crosses a
  horizon of the cost-ordered enumeration and completeness within the cost bound holds.

Requires a `FactScorer` (for satisfied sets and the counterexample pool) and at most 64
constraints (constraint sets are bitmasks).
"""

"""Counters for a `RecombinationPolicy`."""
Base.@kwdef mutable struct RecombinationStats
    ite_combos::Int = 0          # ifelse combinations considered by combine
    ite_known::Int = 0           # ... whose two branches both had known facts
    non_improving::Int = 0       # ... classified non-improving
    pruned::Int = 0              # ... dropped (:prune)
    reordered::Int = 0           # ... given a non-zero priority offset (:order)
    profile_evals::Int = 0       # (program, counterexample) evaluations
    t_classify::Float64 = 0.0
end

"""Counters of any stats struct as a NamedTuple (for per-round deltas and reports)."""
snapshot_stats(s) = NamedTuple{fieldnames(typeof(s))}(Tuple(getfield(s, f) for f in fieldnames(typeof(s))))

mutable struct RecombinationPolicy
    mode::Symbol
    fs::FactScorer
    selection_rules::Set{Int}                    # ifelse/ite rules of the start type
    branch_positions::Dict{Int,Vector{Int}}      # rule => the two branch child positions
    compiled::Dict{RuleNode,Any}                 # program => _CNode or nothing
    profiles::Dict{RuleNode,Dict{Int,UInt64}}    # program => witness id => violated-constraint mask
    stats::RecombinationStats
end

function RecombinationPolicy(fs::FactScorer, mode::Symbol)
    mode in (:measure, :prune, :order) || error("recombination mode must be measure, prune or order; got $mode")
    length(fs.constraint_sexprs) <= 64 || error("RecombinationPolicy supports at most 64 constraints")
    g = fs.grammar
    sel = Set{Int}(); pos = Dict{Int,Vector{Int}}()
    for (r, rule) in enumerate(g.rules)
        g.types[r] === fs.start_type || continue
        rule isa Expr && rule.head === :call && rule.args[1] in (:ifelse, :ite) || continue
        bp = [k for (k, T) in enumerate(g.childtypes[r]) if T === fs.start_type]
        length(bp) == 2 || continue
        push!(sel, r); pos[r] = bp
    end
    return RecombinationPolicy(mode, fs, sel, pos, Dict{RuleNode,Any}(),
                               Dict{RuleNode,Dict{Int,UInt64}}(), RecombinationStats())
end

_mask(bits::AbstractVector{Bool}) = reduce(|, (UInt64(1) << (i - 1) for (i, b) in enumerate(bits) if b); init = UInt64(0))

"""Violated-constraint masks of `p` on every counterexample currently in the pool."""
function _profile!(pol::RecombinationPolicy, p::RuleNode)
    fs = pol.fs
    d = get!(pol.profiles, p) do
        Dict{Int,UInt64}()
    end
    length(d) == length(fs.witness_ids) && all(id -> haskey(d, id), fs.witness_ids) && return d
    cand = get!(pol.compiled, p) do
        _compile_program(fs, p)
    end
    cons = fs.compiled_constraints
    for (j, id) in enumerate(fs.witness_ids)
        haskey(d, id) && continue
        m = UInt64(0)
        if cand !== nothing
            w = fs.witness_vals[j]
            out = _eval_or_nothing(cand, w, 0)
            if out !== nothing
                fs.out_is_int || (out = Int(_b(out)))
                for (i, c) in enumerate(cons)
                    c === nothing && continue
                    v = _eval_or_nothing(c, w, out)
                    v !== nothing && !_b(v) && (m |= UInt64(1) << (i - 1))
                end
            end
        end
        d[id] = m        # 0 also when not evaluable: no information, never prunes
        pol.stats.profile_evals += 1
    end
    return d
end

"""
    upper_bound(pol, A, B) -> Union{Nothing, UInt64}

Mask of `U(A, B)`, or `nothing` if either branch has no known facts.
"""
function upper_bound(pol::RecombinationPolicy, A::RuleNode, B::RuleNode)
    fs = pol.fs
    (haskey(fs.cache, A) && haskey(fs.cache, B)) || return nothing
    pa = _profile!(pol, A); pb = _profile!(pol, B)
    common = UInt64(0)
    for id in fs.witness_ids
        common |= get(pa, id, UInt64(0)) & get(pb, id, UInt64(0))
    end
    n = length(fs.constraint_sexprs)
    full = n == 64 ? typemax(UInt64) : (UInt64(1) << n) - 1
    return full & ~common
end

"""
    classify(pol, A, B) -> (known, non_improving, rank)

`rank` orders combinations inside a cost tier: `n - |U|` (more potential first), and
`n + 1` for non-improving ones.
"""
function classify(pol::RecombinationPolicy, A::RuleNode, B::RuleNode)
    U = upper_bound(pol, A, B)
    n = length(pol.fs.constraint_sexprs)
    U === nothing && return (false, false, 0)
    sa = _mask(pol.fs.cache[A].satisfied); sb = _mask(pol.fs.cache[B].satisfied)
    ni = U == sa || U == sb
    return (true, ni, ni ? n + 1 : n - count_ones(U))
end

const _ORDER_EPS = 1e-7

# ── combine override ────────────────────────────────────────────────────────────

"""
    combine(iter::SeededCostBUIterator, state)

The stock cost-based `combine` (HerbSearch, costbased_bus.jl) with two changes:

- When `iter.recombine` is a `RecombinationPolicy`, every `ifelse` combination is
  classified, and then dropped (`:prune`), re-ordered inside its cost tier (`:order`), or
  only counted (`:measure`). Without a policy the combinations are exactly the stock ones.
- Child tuples are enumerated in increasing cost and a branch stops once no completion
  fits the cost bound (`_cost_ordered_tuples`), instead of materialising the whole
  cartesian product of the bank and filtering it. The set of combinations is exactly the
  stock one (tested against it, `STOCK_COMBINE`); with a large bank under the generic LIA
  grammar the stock loop spent 99 % of a round walking tuples that fail the cost check.
- The deadline in `COMBINE_DEADLINE` is checked on every tuple visited. The stock loop has
  no such check, so a large bank could keep one `combine` call running for minutes past
  the search's time budget.
"""
function HerbSearch.combine(iter::SeededCostBUIterator, state::HerbSearch.GenericBUState)
    pol = iter.recombine

    bank    = get_bank(iter)
    grammar = HerbConstraints.get_grammar(iter)

    state.last_horizon = state.new_horizon
    new_h = HerbSearch.compute_new_horizon(iter)
    state.new_horizon = isfinite(new_h) ? min(new_h, get_measure_limit(iter)) : state.last_horizon

    addrs_by_type = Dict{Symbol,Vector{AccessAddress}}()
    progs_by_addr = Dict{Tuple{Symbol,Float64,Int},RuleNode}()
    for T in get_types(bank)
        vs = Vector{AccessAddress}()
        for c in get_measures(bank, T)
            entries = get_entries(bank, T, c)
            @inbounds for i in eachindex(entries)
                e = entries[i]
                prog = HerbSearch.get_program(e)
                push!(vs, AccessAddress{Float64}(T, c, i, HerbCore.depth(prog), length(prog), HerbSearch.is_new(e)))
                progs_by_addr[(T, c, i)] = prog
            end
        end
        addrs_by_type[T] = vs
    end

    is_feasible(children) = maximum(HerbCore.depth.(children)) < HerbSearch.get_max_depth(iter) &&
                            sum(Base.size.(children)) < HerbSearch.get_max_size(iter)
    any_new(children) = any(a -> a.new_shape, children)
    prog_of(a::AccessAddress) = progs_by_addr[(HerbSearch.get_return_type(a), HerbSearch.get_measure(a), HerbSearch.get_index(a))]

    nonterminal_shapes = HerbCore.UniformHole.(HerbConstraints.partition(HerbCore.Hole(.~grammar.isterminal), grammar), ([],))
    pair_cache = Dict{Tuple{RuleNode,RuleNode},Tuple{Bool,Bool,Int}}()

    limit = get_measure_limit(iter)
    for shape in nonterminal_shapes
        child_types = Tuple(grammar.childtypes[findfirst(shape.domain)])
        child_lists = map(t -> get(addrs_by_type, t, Vector{AccessAddress}()), child_types)
        any(isempty, child_lists) && continue
        rules = findall(shape.domain)

        visit = function (child_tuple)
            for rule_idx in rules
                rule_cost  = HerbSearch.get_rule_cost(iter, rule_idx)
                total_cost = rule_cost + sum(a -> HerbSearch.get_measure(a), child_tuple)
                total_cost > get_measure_limit(iter) && continue

                priority = total_cost
                if pol !== nothing && rule_idx in pol.selection_rules
                    t = time()
                    bp = pol.branch_positions[rule_idx]
                    A = prog_of(child_tuple[bp[1]]); B = prog_of(child_tuple[bp[2]])
                    known, ni, rank = get!(() -> classify(pol, A, B), pair_cache, (A, B))
                    st = pol.stats
                    st.ite_combos += 1
                    known && (st.ite_known += 1)
                    ni && (st.non_improving += 1)
                    st.t_classify += time() - t
                    if pol.mode === :prune && ni
                        st.pruned += 1
                        _mark_seen!(bank, child_tuple)
                        continue
                    elseif pol.mode === :order && rank > 0 &&
                           total_cost < get_measure_limit(iter) - 1e-4
                        # (combinations at the cost bound itself are popped only through
                        # an exact-equality branch of get_next_program; leave them alone)
                        st.reordered += 1
                        priority = total_cost + _ORDER_EPS * rank
                    end
                end

                push!(state.combinations, CombineAddress(rule_idx, child_tuple) => priority)
                _mark_seen!(bank, child_tuple)
            end
        end

        if STOCK_COMBINE[]
            # HerbSearch's product-then-filter, kept for the equivalence test.
            combos = Iterators.product(child_lists...)
            combos = Iterators.filter(_combine_tick, combos)
            combos = Iterators.filter(ch -> child_types == HerbSearch.get_return_type.(ch), combos)
            combos = Iterators.filter(is_feasible, combos)
            combos = Iterators.filter(any_new, combos)
            foreach(visit, combos)
        else
            rc_min = minimum(HerbSearch.get_rule_cost(iter, r) for r in rules)
            _cost_ordered_tuples(visit, child_lists, limit - rc_min,
                                 HerbSearch.get_max_depth(iter), HerbSearch.get_max_size(iter))
        end
    end
    return state.combinations, state
end

"""Use HerbSearch's original product-then-filter enumeration in `combine` (tests only)."""
const STOCK_COMBINE = Ref(false)

"""
    _cost_ordered_tuples(f, child_lists, budget, max_depth, max_size)

Call `f(child_tuple)` for exactly the tuples the stock `combine` keeps — one address per
child list, at least one of them new, every child shallower than `max_depth`, sizes
summing below `max_size` — restricted to those whose children's measures sum to at most
`budget` (the cost bound minus the cheapest rule of the shape; a tuple above it fails the
per-rule cost check for every rule). Child lists are walked in increasing measure, so a
branch stops as soon as its partial cost plus the cheapest completion exceeds the budget,
instead of materialising the whole cartesian product and filtering it.
"""
function _cost_ordered_tuples(f, child_lists, budget::Float64, max_depth::Int, max_size::Int)
    k = length(child_lists)
    lists = [sort(l; by = HerbSearch.get_measure) for l in child_lists]
    min_rest = zeros(k + 1)
    for j in k:-1:1
        min_rest[j] = min_rest[j + 1] + HerbSearch.get_measure(lists[j][1])
    end
    buf = Vector{AccessAddress}(undef, k)
    _cot_rec(f, lists, min_rest, budget + 1e-6, max_depth, max_size, buf, 1, 0.0, 0, false)
    return nothing
end

function _cot_rec(f, lists, min_rest, budget, max_depth, max_size, buf, j, cost, size, anynew)
    k = length(lists)
    if j > k
        anynew && f(Tuple(buf))
        return
    end
    for a in lists[j]
        _combine_tick(nothing)
        c = cost + HerbSearch.get_measure(a)
        c + min_rest[j + 1] > budget && break           # lists are sorted by measure
        a.depth < max_depth || continue
        s = size + a.size
        s + (k - j) < max_size || continue              # every later child has size ≥ 1
        buf[j] = a
        _cot_rec(f, lists, min_rest, budget, max_depth, max_size, buf, j + 1, c, s, anynew || a.new_shape)
    end
end

"""Thrown out of `combine` once `COMBINE_DEADLINE` (an absolute `time()`) has passed."""
struct CombineDeadlineReached <: Exception
    elapsed::Float64
end

const COMBINE_DEADLINE = Ref(Inf)
const COMBINE_STARTED  = Ref(0.0)
const _COMBINE_TICKS   = Ref(0)

"""Set (seconds from now) or clear (`Inf`) the deadline checked inside `combine`."""
function set_combine_deadline!(seconds::Float64)
    COMBINE_STARTED[] = time()
    COMBINE_DEADLINE[] = isfinite(seconds) ? time() + seconds : Inf
    return nothing
end

# Called on every child tuple; reads the clock every 4096 tuples.
function _combine_tick(_)
    _COMBINE_TICKS[] += 1
    if _COMBINE_TICKS[] & 4095 == 0 && time() > COMBINE_DEADLINE[]
        throw(CombineDeadlineReached(time() - COMBINE_STARTED[]))
    end
    return true
end

function _mark_seen!(bank, child_tuple)
    for ch in child_tuple
        if ch.new_shape
            get_entries(bank, HerbSearch.get_return_type(ch), HerbSearch.get_measure(ch))[HerbSearch.get_index(ch)].is_new = false
        end
    end
end
