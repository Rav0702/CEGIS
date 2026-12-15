"""
    SatFacts.jl

Partial-satisfaction scoring that reuses what is already known, instead of asking Z3
about every constraint of every candidate.

The plain scorer (`evaluate_partial_satisfaction(css, exprs)`) treats a candidate as a
black box: one `check-sat-assuming` per spec constraint, every time. But a bottom-up
candidate is `op(child₁, …)` where every child is a bank program that was scored
already. `FactScorer` decides each constraint of a new candidate in three steps:

1. **Lemma (✓ without Z3).** A lemma is a fact about one grammar rule, proved once per
   spec when the scorer is built:

       ∀ inputs x, children a:  ⋀_{k ∈ S} C(aₖ, x)  ⇒  C(op(a), x)

   e.g. `ifelse` keeps every constraint both branches satisfy, and the terminal `x1`
   satisfies `out ≥ x1` (an empty premise set `S`). If every child in `S` is known to
   satisfy `C` universally, the premise holds at every input, so the candidate satisfies
   `C` universally too. Sound, not a heuristic.
2. **Stored counterexample (✗ without Z3).** Every input on which Z3 has shown some
   program violating some constraint is kept in a pool. The candidate is evaluated
   concretely on the pool; one violating input refutes the constraint.
3. **Z3** for whatever is left, through `check_constraints_masked`, which also returns
   the violating inputs that feed the pool.

Results are cached per program, so the bank-insertion gate and the search loop never
score the same program twice. The satisfied flags are the same ones the plain scorer
would produce (up to Z3 timeouts, which the plain scorer reports as "not satisfied" and
a lemma may still prove); `test/test_sat_facts.jl` checks this.

Scope: the same canonical specs the warm `ConstraintSatSolver` accepts — one synth-fun,
applied only as `(f <free vars>)` — so every constraint is a predicate on the output at
one input, which is what makes the lemmas pointwise.
"""

const _SF = CEXGeneration

"""Counters for one `FactScorer`. Times are seconds."""
Base.@kwdef mutable struct FactStats
    calls::Int = 0              # score! requests from callers
    cache_hits::Int = 0         # requests answered from the cache
    fresh::Int = 0              # programs actually scored (includes child misses)
    child_misses::Int = 0       # children that had to be scored to apply lemmas
    slots::Int = 0              # fresh × number of constraints
    by_lemma::Int = 0           # constraint slots proved by a lemma
    by_witness::Int = 0         # constraint slots refuted by a stored counterexample
    z3_checks::Int = 0          # constraint slots sent to Z3
    z3_unknown::Int = 0
    witnesses_added::Int = 0
    t_lemma::Float64 = 0.0
    t_witness::Float64 = 0.0
    t_z3::Float64 = 0.0
    derive_time::Float64 = 0.0  # one-off lemma derivation
    derive_queries::Int = 0
    n_lemmas::Int = 0
end

snapshot(s::FactStats) = NamedTuple{fieldnames(FactStats)}(Tuple(getfield(s, f) for f in fieldnames(FactStats)))

"""
    FactScorer(spec, grammar, css; start_type=:Expr, use_lemmas=true, use_witnesses=true,
               max_witnesses=256, verbose=false)

Caching partial-satisfaction scorer over the warm solver `css`. With both
`use_lemmas=false` and `use_witnesses=false` it is the plain scorer plus a cache.
Score with [`score!`](@ref).
"""
mutable struct FactScorer
    spec::CEXGeneration.Spec
    grammar::AbstractGrammar
    css::CEXGeneration.ConstraintSatSolver
    start_type::Symbol
    use_lemmas::Bool
    use_witnesses::Bool
    max_witnesses::Int
    # rule index => per constraint => minimal child-position sets S
    lemmas::Dict{Int,Vector{Vector{Vector{Int}}}}
    start_children::Dict{Int,Vector{Int}}   # rule index => positions of start-type children
    cache::Dict{RuleNode,PartialSatResult}
    witnesses::Vector{Dict{String,Any}}      # violating inputs, as returned in results
    witness_vals::Vector{Vector{Int}}        # the same, as values indexed like free_names
    witness_ids::Vector{Int}                 # stable id per pool entry (for per-program caches)
    next_witness_id::Int
    witness_keys::Set{Vector{Int}}
    constraint_sexprs::Vector{Any}
    compiled_constraints::Vector{Any}        # _CNode, or nothing if not evaluable
    var_index::Dict{String,Int}              # free var name => position in a witness
    synth_name::String
    param_names::Vector{String}
    free_names::Vector{String}
    out_is_int::Bool
    stats::FactStats
    # `record` mode (idea B without idea C): never answer from the cache and never decide
    # a constraint by lemma or counterexample, so every request costs the same Z3 checks
    # as the plain scorer; but still keep results and Z3's violating inputs, because the
    # recombination policy (Recombination.jl) reads both.
    answer_from_cache::Bool
    collect_witnesses::Bool
end

function FactScorer(spec::CEXGeneration.Spec, grammar::AbstractGrammar,
                    css::CEXGeneration.ConstraintSatSolver;
                    start_type::Symbol = :Expr, use_lemmas::Bool = true,
                    use_witnesses::Bool = true, max_witnesses::Int = 256,
                    answer_from_cache::Bool = true, collect_witnesses::Bool = use_witnesses,
                    verbose::Bool = false)
    sf = spec.synth_funs[1]
    free_names = String[fv.name for fv in spec.free_vars]
    var_index = Dict(name => i for (i, name) in enumerate(free_names))
    sexprs = Any[_SF.read_sexprs(c)[1] for c in spec.constraints]
    fs = FactScorer(spec, grammar, css, start_type, use_lemmas, use_witnesses, max_witnesses,
                    Dict{Int,Vector{Vector{Vector{Int}}}}(), Dict{Int,Vector{Int}}(),
                    Dict{RuleNode,PartialSatResult}(), Dict{String,Any}[], Vector{Int}[],
                    Int[], 1, Set{Vector{Int}}(), sexprs,
                    Any[_compile(c, var_index, sf.name) for c in sexprs], var_index,
                    sf.name, String[p for (p, _) in sf.params],
                    free_names, sf.sort != "Bool", FactStats(),
                    answer_from_cache, collect_witnesses || use_witnesses)
    use_lemmas && derive_lemmas!(fs; verbose)
    return fs
end

# ── Lemma derivation ────────────────────────────────────────────────────────────

_placeholder(k::Int) = "__p$k"

"""SMT-LIB term of rule `r` applied to placeholder children `__p1, __p2, …`, in free-var names."""
function _rule_term(fs::FactScorer, r::Int)::String
    g = fs.grammar
    kids = g.childtypes[r]
    node = if isempty(kids)
        RuleNode(r)
    else
        g2 = deepcopy(g)
        children = RuleNode[]
        for (k, T) in enumerate(kids)
            add_rule!(g2, :($T = $(Symbol(_placeholder(k)))))
            push!(children, RuleNode(length(g2.rules)))
        end
        g = g2
        RuleNode(r, children)
    end
    term = _SF.params_to_free_vars(_SF.rulenode_to_smt2(node, g), fs.param_names, fs.free_names)
    return fs.out_is_int ? _SF._wrap_bool_to_int(term) : term
end

"""All subsets of `pos`, smallest first."""
function _subsets_by_size(pos::Vector{Int})
    out = Vector{Vector{Int}}()
    for size in 0:length(pos), mask in 0:(2^length(pos) - 1)
        count_ones(mask) == size || continue
        push!(out, [pos[j] for j in 1:length(pos) if (mask >> (j - 1)) & 1 == 1])
    end
    return out
end

"""
    derive_lemmas!(fs; verbose=false)

For every rule producing the start type and every constraint, find the minimal sets `S`
of start-type child positions such that "children in `S` satisfy `C`" implies "the rule
satisfies `C`", each proved by one Z3 implication query. Rules whose term cannot be
translated are skipped (no lemmas, so those candidates simply go to Z3).
"""
function derive_lemmas!(fs::FactScorer; verbose::Bool = false)
    g = fs.grammar
    max_arity = maximum(length.(g.childtypes); init = 0)
    t0 = time()
    ic = _SF.ImplicationChecker(fs.spec, [_placeholder(k) for k in 1:max_arity])
    for r in eachindex(g.rules)
        g.types[r] === fs.start_type || continue
        term = try
            _rule_term(fs, r)
        catch
            verbose && println("   lemmas: rule $r ($(g.rules[r])) not translatable, skipped")
            continue
        end
        pos = [k for (k, T) in enumerate(g.childtypes[r]) if T === fs.start_type]
        fs.start_children[r] = pos
        # Above 4 start-type children, only try the empty and the full premise set.
        subsets = length(pos) <= 4 ? _subsets_by_size(pos) : [Int[], pos]
        per_constraint = Vector{Vector{Int}}[]
        for c in fs.spec.constraints
            conclusion = _SF.substitute_synth_app(c, fs.synth_name, term)
            found = Vector{Int}[]
            for S in subsets
                any(F -> issubset(F, S), found) && continue   # keep minimal sets only
                premises = [_SF.substitute_synth_app(c, fs.synth_name, _placeholder(k)) for k in S]
                fs.stats.derive_queries += 1
                _SF.check_implication(ic, premises, conclusion) === :valid && push!(found, S)
            end
            push!(per_constraint, found)
            fs.stats.n_lemmas += length(found)
        end
        fs.lemmas[r] = per_constraint
    end
    fs.stats.derive_time = time() - t0
    if verbose
        println("   lemmas: $(fs.stats.n_lemmas) proved from $(fs.stats.derive_queries) implication queries " *
                "in $(round(fs.stats.derive_time, digits = 2))s")
        for (r, table) in sort(collect(fs.lemmas); by = first), (i, sets) in enumerate(table)
            isempty(sets) && continue
            println("     rule $r ($(g.rules[r])) ⊨ C$i  if children $(join(string.(sets), " or ")) do")
        end
    end
    return fs
end

# ── Concrete evaluation of SMT-LIB s-expressions (mirrors _csat_to_z3) ──────────
#
# S-expressions are compiled once into a small tree over integer-indexed inputs, then
# evaluated many times (every candidate against every stored counterexample). Every
# value is an Int with booleans as 0/1. That makes the Z3 translation's coercions
# uniform: Bool→Int `(ite b 1 0)` is the identity, and Int→Bool `(> e 0)` is applied
# wherever a boolean is consumed — which is also the identity on 0/1.

@enum _Op::UInt8 OP_LIT OP_VAR OP_OUT OP_ADD OP_SUB OP_MUL OP_NEG OP_GE OP_GT OP_LE OP_LT OP_EQ OP_DISTINCT OP_AND OP_OR OP_NOT OP_IMPL OP_ITE

struct _CNode
    op::_Op
    val::Int                 # literal value, or input index for OP_VAR
    kids::Vector{_CNode}
end

const _OPS = Dict("+" => OP_ADD, "*" => OP_MUL, ">=" => OP_GE, ">" => OP_GT, "<=" => OP_LE,
                  "<" => OP_LT, "=" => OP_EQ, "distinct" => OP_DISTINCT, "and" => OP_AND,
                  "or" => OP_OR, "not" => OP_NOT, "=>" => OP_IMPL, "ite" => OP_ITE)

"""Compile `s` (synth-fun applications become the output); `nothing` if not evaluable."""
function _compile(s, var_index::Dict{String,Int}, synth::AbstractString)
    try
        return _compile_node(s, var_index, synth)
    catch e
        e isa _NotEvaluable && return nothing
        rethrow()
    end
end

struct _NotEvaluable <: Exception end

function _compile_node(s, var_index, synth)::_CNode
    if s isa AbstractString
        occursin(r"^-?\d+$", s) && return _CNode(OP_LIT, parse(Int, s), _CNode[])
        s == "true" && return _CNode(OP_LIT, 1, _CNode[])
        s == "false" && return _CNode(OP_LIT, 0, _CNode[])
        haskey(var_index, s) && return _CNode(OP_VAR, var_index[s], _CNode[])
        throw(_NotEvaluable())
    end
    isempty(s) && throw(_NotEvaluable())
    h = s[1]
    h == synth && return _CNode(OP_OUT, 0, _CNode[])
    kids = _CNode[_compile_node(a, var_index, synth) for a in s[2:end]]
    if h == "-"
        return _CNode(length(kids) == 1 ? OP_NEG : OP_SUB, 0, kids)
    end
    op = get(_OPS, h, nothing)
    op === nothing && throw(_NotEvaluable())
    op in (OP_GE, OP_GT, OP_LE, OP_LT, OP_EQ) && length(kids) < 2 && throw(_NotEvaluable())
    op in (OP_NOT,) && length(kids) < 1 && throw(_NotEvaluable())
    op in (OP_IMPL,) && length(kids) < 2 && throw(_NotEvaluable())
    op === OP_ITE && length(kids) < 3 && throw(_NotEvaluable())
    return _CNode(op, 0, kids)
end

@inline _b(v::Int) = v > 0

"""Evaluate at input `w` with output `out`; Int64 overflow throws `OverflowError`."""
function _eval(n::_CNode, w::Vector{Int}, out::Int)::Int
    op = n.op
    op === OP_LIT && return n.val
    op === OP_VAR && return w[n.val]
    op === OP_OUT && return out
    k = n.kids
    if op === OP_ADD
        v = _eval(k[1], w, out)
        for j in 2:length(k); v = Base.checked_add(v, _eval(k[j], w, out)); end
        return v
    elseif op === OP_SUB
        v = _eval(k[1], w, out)
        for j in 2:length(k); v = Base.checked_sub(v, _eval(k[j], w, out)); end
        return v
    elseif op === OP_MUL
        v = _eval(k[1], w, out)
        for j in 2:length(k); v = Base.checked_mul(v, _eval(k[j], w, out)); end
        return v
    elseif op === OP_NEG
        return Base.checked_neg(_eval(k[1], w, out))
    elseif op === OP_GE
        return Int(_eval(k[1], w, out) >= _eval(k[2], w, out))
    elseif op === OP_GT
        return Int(_eval(k[1], w, out) > _eval(k[2], w, out))
    elseif op === OP_LE
        return Int(_eval(k[1], w, out) <= _eval(k[2], w, out))
    elseif op === OP_LT
        return Int(_eval(k[1], w, out) < _eval(k[2], w, out))
    elseif op === OP_EQ
        return Int(_eval(k[1], w, out) == _eval(k[2], w, out))
    elseif op === OP_DISTINCT
        return Int(allunique(_eval(c, w, out) for c in k))
    elseif op === OP_AND
        for c in k; _b(_eval(c, w, out)) || return 0; end
        return 1
    elseif op === OP_OR
        for c in k; _b(_eval(c, w, out)) && return 1; end
        return 0
    elseif op === OP_NOT
        return Int(!_b(_eval(k[1], w, out)))
    elseif op === OP_IMPL
        return Int(!_b(_eval(k[1], w, out)) || _b(_eval(k[2], w, out)))
    else # OP_ITE
        return _b(_eval(k[1], w, out)) ? _eval(k[2], w, out) : _eval(k[3], w, out)
    end
end

"""`_eval`, or `nothing` on overflow."""
function _eval_or_nothing(n::_CNode, w::Vector{Int}, out::Int)
    try
        return _eval(n, w, out)
    catch e
        e isa OverflowError && return nothing
        rethrow()
    end
end

"""
    _try_ev(s, env, out, synth, t)

Convenience form for one-off evaluation (used by the tests): evaluate s-expression `s`
at the input `env` (name => Int/Bool), with output `out` (`nothing` if unknown), read as
type `t` (`:int` or `:bool`). Returns `nothing` when not evaluable or on overflow.
"""
function _try_ev(s, env::Dict{String,Any}, out, synth, t::Symbol)
    names = collect(keys(env))
    idx = Dict(nm => i for (i, nm) in enumerate(names))
    n = _compile(s, idx, synth)
    n === nothing && return nothing
    out === nothing && _uses_out(n) && return nothing
    w = Int[_as_int(env[nm]) for nm in names]
    v = _eval_or_nothing(n, w, out === nothing ? 0 : _as_int(out))
    v === nothing && return nothing
    return t === :bool ? _b(v) : v
end

_as_int(v::Bool) = v ? 1 : 0
_as_int(v::Integer) = Int(v)
_uses_out(n::_CNode) = n.op === OP_OUT || any(_uses_out, n.kids)

"""Compiled evaluator for `program` (a start-type program), or `nothing` if not evaluable."""
function _compile_program(fs::FactScorer, program::RuleNode)
    body = try
        first(values(candidate_exprs_from_rulenode(fs.spec, fs.grammar, program)))
    catch
        return nothing
    end
    body = _SF.params_to_free_vars(body, fs.param_names, fs.free_names)
    fs.out_is_int && (body = _SF._wrap_bool_to_int(body))
    n = _compile(_SF.read_sexprs(body)[1], fs.var_index, fs.synth_name)
    return (n === nothing || _uses_out(n)) ? nothing : n
end

function _add_witness!(fs::FactScorer, w::Dict{String,Any})
    vals = Int[_as_int(w[nm]) for nm in fs.free_names]
    vals in fs.witness_keys && return
    push!(fs.witnesses, w); push!(fs.witness_vals, vals); push!(fs.witness_keys, vals)
    push!(fs.witness_ids, fs.next_witness_id); fs.next_witness_id += 1
    fs.stats.witnesses_added += 1
    if length(fs.witnesses) > fs.max_witnesses
        popfirst!(fs.witnesses); popfirst!(fs.witness_ids)
        delete!(fs.witness_keys, popfirst!(fs.witness_vals))
    end
end

# ── Scoring ─────────────────────────────────────────────────────────────────────

"""
    score!(fs, program, exprs=nothing) :: PartialSatResult

Partial-satisfaction result for `program` (a complete program of the start type),
from the cache or by lemma → stored counterexample → Z3. `exprs` is the
`candidate_exprs_from_rulenode` dict if the caller already has it.
"""
function score!(fs::FactScorer, program::RuleNode, exprs = nothing)::PartialSatResult
    fs.stats.calls += 1
    fs.answer_from_cache || return _score_fresh!(fs, program, exprs)
    hit = get(fs.cache, program, nothing)
    if hit !== nothing
        fs.stats.cache_hits += 1
        return hit
    end
    return _score_fresh!(fs, program, exprs)
end

"""Facts of a child, scoring it if it was never seen (counted as a child miss)."""
function _child_result(fs::FactScorer, c)
    c isa RuleNode || return nothing
    hit = get(fs.cache, c, nothing)
    hit !== nothing && return hit
    fs.stats.child_misses += 1
    return try
        _score_fresh!(fs, c, nothing)
    catch
        nothing
    end
end

function _score_fresh!(fs::FactScorer, p::RuleNode, exprs)::PartialSatResult
    exprs === nothing && (exprs = candidate_exprs_from_rulenode(fs.spec, fs.grammar, p))
    st = fs.stats
    n = length(fs.constraint_sexprs)
    st.fresh += 1
    st.slots += n
    sat = falses(n)
    decided = falses(n)
    violating = Vector{Union{Nothing,Dict{String,Any}}}(nothing, n)

    # 1. Lemmas: inherit ✓ from children.
    table = fs.use_lemmas ? get(fs.lemmas, p.ind, nothing) : nothing
    if table !== nothing
        t = time()
        kids = Dict{Int,Union{Nothing,PartialSatResult}}()
        for k in fs.start_children[p.ind]
            k <= length(p.children) && (kids[k] = _child_result(fs, p.children[k]))
        end
        for i in 1:n, S in table[i]
            if all(k -> (r = get(kids, k, nothing); r !== nothing && r.satisfied[i]), S)
                sat[i] = decided[i] = true
                st.by_lemma += 1
                break
            end
        end
        st.t_lemma += time() - t
    end

    # 2. Stored counterexamples: refute ✗ by concrete evaluation.
    if fs.use_witnesses && !all(decided) && !isempty(fs.witnesses)
        t = time()
        body = first(values(exprs))
        body = _SF.params_to_free_vars(body, fs.param_names, fs.free_names)
        fs.out_is_int && (body = _SF._wrap_bool_to_int(body))
        cand = _compile(_SF.read_sexprs(body)[1], fs.var_index, fs.synth_name)
        if cand !== nothing && !_uses_out(cand)
            cons = fs.compiled_constraints
            for j in length(fs.witness_vals):-1:1                 # newest first
                w = fs.witness_vals[j]
                out = _eval_or_nothing(cand, w, 0)
                out === nothing && continue
                fs.out_is_int || (out = Int(_b(out)))
                for i in 1:n
                    (decided[i] || cons[i] === nothing) && continue
                    v = _eval_or_nothing(cons[i], w, out)
                    if v !== nothing && !_b(v)
                        decided[i] = true
                        violating[i] = fs.witnesses[j]
                        st.by_witness += 1
                    end
                end
                all(decided) && break
            end
        end
        st.t_witness += time() - t
    end

    # 3. Z3 for the rest.
    mask = .!decided
    if any(mask)
        t = time()
        status, models = _SF.check_constraints_masked(fs.css, exprs, mask; witnesses = fs.collect_witnesses)
        st.t_z3 += time() - t
        st.z3_checks += count(mask)
        for i in 1:n
            mask[i] || continue
            if status[i] === :unsat
                sat[i] = true
            elseif status[i] === :sat
                m = models[i]
                violating[i] = m === nothing ? Dict{String,Any}() : m
                m === nothing || _add_witness!(fs, m)
            else
                st.z3_unknown += 1
            end
        end
    end

    ns = count(sat)
    res = PartialSatResult(n, ns, collect(sat), violating, n == 0 ? 1.0 : ns / n)
    fs.cache[deepcopy(p)] = res
    return res
end

"""
    evaluate_partial_satisfaction(fs::FactScorer, program; exprs=nothing) :: PartialSatResult

Same contract as the other overloads, answered by the fact scorer.
"""
evaluate_partial_satisfaction(fs::FactScorer, program::RuleNode; exprs = nothing) =
    score!(fs, program, exprs)
