# Equivalence relations for the bottom-up bank (thesis RQ3).
#
# The bank of a bottom-up iterator keeps one program per signature; which signature is
# the relation under study. These pieces are shared by every relation that compares
# outputs on a set of inputs (EQ1–EQ4): the inputs each round uses, and the record of
# which programs the gate merged, for the offline false-merge check.

# `Random` is not a dependency of the package (see observational_samples), so the merge
# log's RNG is passed in.

"""
    MergeLog(; capacity=200, rng)

`rng` (e.g. a `MersenneTwister`) drives the reservoir.

Merges made by the bank's equivalence gate during one problem (thesis RQ3). The first
program to reach the gate with a given (return type, signature) in a round is the one the
iterator keeps; every later program with the same key is discarded as equivalent to it.
`n_merges` counts the discards; `pairs` is a uniform reservoir sample of at most
`capacity` of them, as (round, type, kept, discarded).
"""
mutable struct MergeLog
    capacity::Int
    rng::Any
    n_merges::Int
    pairs::Vector{Tuple{Int,Symbol,RuleNode,RuleNode}}
    round::Int
end
MergeLog(; capacity::Int=200, rng) =
    MergeLog(capacity, rng, 0, Tuple{Int,Symbol,RuleNode,RuleNode}[], 0)

function log_merge!(ml::MergeLog, T::Symbol, kept::RuleNode, dropped::RuleNode)
    ml.n_merges += 1
    if length(ml.pairs) < ml.capacity
        push!(ml.pairs, (ml.round, T, deepcopy(kept), deepcopy(dropped)))
    else
        j = rand(ml.rng, 1:ml.n_merges)
        j <= ml.capacity && (ml.pairs[j] = (ml.round, T, deepcopy(kept), deepcopy(dropped)))
    end
    return nothing
end

"""
    merge_pairs_smt(ml, grammar) -> Vector{NamedTuple}

The sampled merges as SMT-LIB terms over the synth-fun's parameters, for the offline
false-merge check (`scripts/check_false_merges.jl`). A pair whose programs cannot be
translated gets empty strings.
"""
function merge_pairs_smt(ml::MergeLog, grammar)
    out = NamedTuple[]
    for (r, T, p, q) in ml.pairs
        ctx = T === :Expr ? :int : :bool
        sp, sq = try
            (CEXGeneration.rulenode_to_smt2(p, grammar; context_type = ctx), CEXGeneration.rulenode_to_smt2(q, grammar; context_type = ctx))
        catch
            ("", "")
        end
        push!(out, (; round = r, type = T, kept = sp, dropped = sq))
    end
    return out
end

"""The equivalence relations of RQ3 that compare outputs on a set of inputs."""
const OUTPUT_RELATIONS = (:observational, :cex, :mixed, :spec)

"""
    round_inputs(mode, base, spec_pts, witnesses, vars; n=32, n_mixed=16)

The inputs a round's equivalence gate compares outputs on (thesis RQ3), keyed by the
spec's free-variable names:
- `:observational` (EQ1) — the fixed sample `base`;
- `:spec` (EQ4) — the specification-derived points `spec_pts`;
- `:cex` (EQ2) — the all-zero input, then the most recent counterexamples, `n` in all;
- `:mixed` (EQ3) — `base` with up to `n_mixed` of its last points replaced by the most
  recent counterexamples (the pinned literal points come first in `base` and stay).
`witnesses` are the scorer's violating inputs, oldest first, keyed by name strings.
"""
function round_inputs(mode::Symbol, base::Vector{Dict{Symbol,Any}}, spec_pts, witnesses,
                      vars::Vector{Symbol}; n::Int=32, n_mixed::Int=16)
    mode === :observational && return base
    mode === :spec && return spec_pts
    cex = Dict{Symbol,Any}[]
    keys_seen = Set{Vector{Any}}()
    key(d) = Any[d[v] for v in vars]
    add!(d) = (k = key(d); k in keys_seen || (push!(cex, d); push!(keys_seen, k)))
    if mode === :cex
        add!(Dict{Symbol,Any}(v => 0 for v in vars))
        limit = n
    else
        limit = n_mixed
        foreach(d -> push!(keys_seen, key(d)), base[1:max(0, length(base) - n_mixed)])
    end
    for w in Iterators.reverse(witnesses)                # newest first
        length(cex) >= limit && break
        all(v -> haskey(w, String(v)), vars) || continue
        add!(Dict{Symbol,Any}(v => w[String(v)] for v in vars))
    end
    mode === :cex && return cex
    keep = base[1:max(0, length(base) - length(cex))]
    return vcat(keep, cex)
end

"""
    GateMirror(merge_log=nothing)

Mirror of the iterator's equivalence gate for one round's bank. `HerbSearch` keeps, per
return type, the set of signatures already in the bank, and inserts a program only if its
signature is new; so the first program to reach the gate with a given (type, signature) is
the one kept, and every later one is discarded in its favour. `observe!` replays that
decision and logs each discard to `merge_log`.
"""
struct GateMirror
    reps::Dict{Tuple{Symbol,Vector{UInt64}},RuleNode}
    merge_log::Union{Nothing,MergeLog}
end
GateMirror(merge_log::Union{Nothing,MergeLog} = nothing) =
    GateMirror(Dict{Tuple{Symbol,Vector{UInt64}},RuleNode}(), merge_log)

"""
    observe!(gate, T, sig, prog) -> Bool

Record that `prog` of return type `T` reached the gate with signature `sig`. Returns true
if it is discarded as equivalent to an earlier program (a merge), false if it is kept.
"""
function observe!(gate::GateMirror, T::Symbol, sig, prog::RuleNode)::Bool
    key = (T, UInt64[hash(x) for x in sig])
    rep = get(gate.reps, key, nothing)
    if rep === nothing
        gate.reps[key] = prog
        return false
    end
    gate.merge_log === nothing || log_merge!(gate.merge_log, T, rep, prog)
    return true
end

# ─────────────────────────────────────────────────────────────────────────────
# What happens to a merged program (RQ3 follow-up): the class policy
# ─────────────────────────────────────────────────────────────────────────────

"""
    MergeVerifier(spec, grammar; timeout_ms=25, max_compare=4)

Decides with Z3 whether two programs whose signatures collide are equivalent on every
input (all integers), so the gate discards only true duplicates. A check that times out
or cannot be translated counts as *not* equivalent, so the program is kept.

The verifier's Z3 context has no error handler, so a Z3 error inside a check (which the
default handler turns into `exit(1)`) is recorded and the check counts as unknown; and its
solver does not call nlsat (`arith.nl.nra = false`), whose assertion failures in Z3 4.16
abort the process. Both only make some proofs fail, which keeps the program.
"""
mutable struct MergeVerifier
    ic::Any                    # CEXGeneration.ImplicationChecker over the synth-fun's parameters
    grammar::Any
    max_compare::Int
    n_checks::Int
    n_equiv::Int
    n_distinct::Int
    n_unknown::Int
    n_error::Int               # of the unknowns, checks in which Z3 raised an error
    time::Float64
end

function MergeVerifier(spec, grammar; timeout_ms::Integer = 25, max_compare::Int = 4)
    sf = spec.synth_funs[1]
    free = Set(fv.name for fv in spec.free_vars)
    extra = String[p for (p, _) in sf.params if !(p in free)]
    ic = CEXGeneration.ImplicationChecker(spec, extra; timeout_ms)
    ctx = ic.env.ctx.ctx
    # (Z3.jl's wrapper of Z3_set_error_handler types the handler as Cvoid, so call it directly)
    ccall((:Z3_set_error_handler, CEXGeneration.Z3.Libz3.libz3), Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}), ctx, C_NULL)
    params = CEXGeneration.Z3.Libz3.Z3_mk_params(ctx)
    timeout_ms > 0 && CEXGeneration.Z3.Libz3.Z3_params_set_uint(ctx, params,
                          CEXGeneration.Z3.Libz3.Z3_mk_string_symbol(ctx, "timeout"), UInt32(timeout_ms))
    CEXGeneration.Z3.Libz3.Z3_params_set_bool(ctx, params, CEXGeneration.Z3.Libz3.Z3_mk_string_symbol(ctx, "arith.nl.nra"), false)
    CEXGeneration.Z3.Libz3.Z3_solver_set_params(ctx, ic.solver.solver, params)
    _z3_error!(ctx) === nothing || error("MergeVerifier: could not set the solver parameters")
    return MergeVerifier(ic, grammar, max_compare, 0, 0, 0, 0, 0, 0.0)
end

"""The message of the error Z3 recorded in `ctx` since the last call (and clear it), or `nothing`."""
function _z3_error!(ctx)
    code = CEXGeneration.Z3.Libz3.Z3_get_error_code(ctx)
    code == CEXGeneration.Z3.Libz3.Z3_OK && return nothing
    msg = unsafe_string(CEXGeneration.Z3.Libz3.Z3_get_error_msg(ctx, code))
    CEXGeneration.Z3.Libz3.Z3_set_error(ctx, CEXGeneration.Z3.Libz3.Z3_OK)
    return msg
end

_smt_context(T::Symbol) = occursin("Bool", String(T)) ? :bool : :int

"""The SMT-LIB term of `prog`, or `nothing` if it cannot be translated."""
function _smt_term(v::MergeVerifier, T::Symbol, prog::RuleNode)
    try
        CEXGeneration.rulenode_to_smt2(prog, v.grammar; context_type = _smt_context(T))
    catch
        nothing
    end
end

"""`:equiv`, `:distinct` or `:unknown` for two SMT terms of the same type."""
function verify_equiv!(v::MergeVerifier, a::Union{Nothing,String}, b::Union{Nothing,String})
    (a === nothing || b === nothing) && (v.n_unknown += 1; return :unknown)
    t = time()
    r = CEXGeneration.check_implication(v.ic, String[], "(= $a $b)")
    v.time += time() - t
    v.n_checks += 1
    if _z3_error!(v.ic.env.ctx.ctx) !== nothing
        v.n_error += 1
        r = :unknown
    end
    r === :valid && (v.n_equiv += 1; return :equiv)
    r === :invalid && (v.n_distinct += 1; return :distinct)
    v.n_unknown += 1
    return :unknown
end

"""
    ClassGate(; k=1, verifier=nothing, smallest=false, merge_log=nothing)

The bank's equivalence gate for one round, deciding what happens to a program whose
signature is already in the bank (thesis RQ3, class policy):
- `k = 1`, no verifier — discard it (the iterator's default; same as `GateMirror`);
- `k > 1` — keep the first `k` programs of each class, discard later ones (COGS-style
  bounded classes); the extra members get a tagged signature so the iterator keeps them;
- `verifier` — discard it only if Z3 proves it equivalent to one of the class's first
  `max_compare` members; otherwise keep it;
- `smallest` (combines with the above) — also keep it if it is smaller than every program
  of its class kept so far, so the bank always holds the smallest program of each class
  (a seed costs 1 whatever its size, so a large seed-built program can reach the gate
  before a small equivalent one).
`gate!` returns the signature to hand to the iterator and whether the program is merged.
"""
mutable struct ClassGate
    members::Dict{Tuple{Symbol,Vector{UInt64}},Vector{Tuple{RuleNode,Union{Nothing,String}}}}
    n_members::Dict{Tuple{Symbol,Vector{UInt64}},Int}
    k::Int
    verifier::Union{Nothing,MergeVerifier}
    smallest::Bool
    min_size::Dict{Tuple{Symbol,Vector{UInt64}},Int}
    merge_log::Union{Nothing,MergeLog}
    n_extra::Int               # programs kept although their signature was already in the bank
    n_smaller::Int             # of which kept only because they were smaller (policy `smallest`)
end
ClassGate(; k::Int = 1, verifier = nothing, smallest::Bool = false, merge_log = nothing) =
    ClassGate(Dict{Tuple{Symbol,Vector{UInt64}},Vector{Tuple{RuleNode,Union{Nothing,String}}}}(),
              Dict{Tuple{Symbol,Vector{UInt64}},Int}(), k, verifier, smallest,
              Dict{Tuple{Symbol,Vector{UInt64}},Int}(), merge_log, 0, 0)

function gate!(g::ClassGate, T::Symbol, sig, prog::RuleNode)
    key = (T, UInt64[hash(x) for x in sig])
    ms = get(g.members, key, nothing)
    if ms === nothing
        g.members[key] = [(prog, nothing)]
        g.n_members[key] = 1
        g.min_size[key] = length(prog)
        return (sig, false)
    end
    rep = ms[1][1]
    keep = if g.verifier !== nothing
        v = g.verifier
        s = _smt_term(v, T, prog)
        merged_with = nothing
        for (i, (m, sm)) in enumerate(ms)
            i > v.max_compare && break
            if sm === nothing
                sm = _smt_term(v, T, m)
                ms[i] = (m, sm)
            end
            if verify_equiv!(v, sm, s) === :equiv
                merged_with = m
                break
            end
        end
        merged_with === nothing || (rep = merged_with)
        if merged_with === nothing
            length(ms) < v.max_compare && push!(ms, (prog, s))
            true
        else
            false
        end
    else
        n = g.n_members[key]
        n < g.k && push!(ms, (prog, nothing))
        n < g.k
    end
    if !keep && g.smallest && length(prog) < g.min_size[key]
        keep = true
        g.n_smaller += 1
    end
    if keep
        n = g.n_members[key] += 1
        g.min_size[key] = min(g.min_size[key], length(prog))
        g.n_extra += 1
        return (Any[sig..., (:class_member, n)], false)
    end
    g.merge_log === nothing || log_merge!(g.merge_log, T, rep, prog)
    return (sig, true)
end

"""The representatives (first members) of every class, as `GateMirror.reps` holds them."""
class_reps(g::ClassGate) = Dict(k => v[1][1] for (k, v) in g.members)
