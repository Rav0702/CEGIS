"""
    ObservationalSamples.jl

The fixed input points behind the *observational* equivalence signature used to collapse
the bottom-up bank: two programs that agree on every sampled input are treated as the
same program and only one is kept, which is what keeps `combine` from blowing up into a
cartesian product of behaviourally identical candidates.

The sample therefore decides what the search can tell apart. Drawing it from a fixed
window loses any distinction that only shows outside that window — see
`observational_samples` for the concrete failure this caused.
"""

"""
    spec_integer_literals(spec) :: Vector{Int}

The integer literals appearing in the spec's constraints. Splitting is on the SMT-LIB
delimiters only, so an identifier stays one token and the digits inside it (`max3`,
`x10`) are never mistaken for literals.
"""
function spec_integer_literals(spec)::Vector{Int}
    out = Int[]
    for c in spec.constraints
        for tok in split(c, r"[\s()]+")
            occursin(r"^-?[0-9]+$", tok) || continue
            v = tryparse(Int, tok)
            v === nothing || push!(out, v)
        end
    end
    return sort!(unique!(out))
end

"""
    observational_samples(spec; n_samples=32, rng, mode=:literals) :: Vector{Dict{Symbol,Any}}

Input points at which to evaluate a candidate for its behavioural signature.

A sample drawn only from `-9:9` cannot separate programs whose behaviour differs outside
that window. On `piecewise_N`, whose thresholds are 10, 20, …, every guard true across
the whole sample (`x < 10`, `x < 20`, and even the constant comparison `2 < 8`) hashes to
one bank cell, so the guard a solution needs is dropped in favour of whichever arrived
first and the bank fills with constants — the family was unsolvable at N = 2 for that
reason alone, with nothing wrong with the search.

The pool therefore carries the spec's own literals and their lower neighbours (the pair
that separates `x < c` from `x < c+1`, and a threshold from its boundary) and spans a
range wide enough to reach them. The first points are pinned to the literals so coverage
does not depend on the draw.

A spec with no integer literals — every `max_N` spec — keeps the original behaviour bit
for bit: `n_samples` uniform draws from `-9:9` off the same seed, so earlier numbers stay
comparable.

`mode` selects between the two, and the choice is a real trade-off rather than a bug fix
with a free lunch:

- `:literals` (default) — the pool described above. Required wherever the interesting
  behaviour lives outside `-9:9`.
- `:uniform` — `n_samples` uniform draws from `-9:9` regardless of the spec, i.e. the
  original behaviour for every family.

A finer sample distinguishes more programs, which means the bank collapses *less* and
the iterator's `combine` has more to chew through. On `array_search_N`, where all the
action already happens inside `-9:9`, the extra resolution is pure cost: the family
reached N=11 under `:uniform` and N=7 at the same 300 s budget under `:literals`. On
`piecewise_N` the coarse sample is not merely slower but wrong — it cannot represent the
guard a solution needs. Pick per family and report which was used.

`rng` is passed in rather than constructed here: `Random` is a stdlib the package does
not declare as a dependency, and the caller already owns the seed.
"""
function observational_samples(spec; n_samples::Int = 32, rng,
                               mode::Symbol = :literals)::Vector{Dict{Symbol,Any}}
    mode in (:literals, :uniform) ||
        error("observational_samples: mode must be :literals or :uniform, got $mode")
    vars = [Symbol(fv.name) for fv in spec.free_vars]
    consts = mode === :uniform ? Int[] : spec_integer_literals(spec)
    samples = Vector{Dict{Symbol,Any}}(undef, n_samples)

    if isempty(consts)
        # Mix of ties, zeros, negatives and spread values so distinct max-behaviours separate.
        for k in 1:n_samples
            samples[k] = Dict{Symbol,Any}(v => rand(rng, -9:9) for v in vars)
        end
        return samples
    end

    lo = min(-9, minimum(consts)) - 2
    hi = max(9, maximum(consts)) + 2
    pinned = sort!(unique!(reduce(vcat, [[c - 1, c] for c in consts])))
    pool = sort!(unique!(vcat(collect(-9:9), pinned,
                              round.(Int, range(lo, hi; length = 16)))))

    n_pinned = min(length(pinned), n_samples ÷ 2)
    for k in 1:n_pinned
        # All variables at the same literal: a diagonal point, which also exercises ties.
        samples[k] = Dict{Symbol,Any}(v => pinned[k] for v in vars)
    end
    for k in (n_pinned + 1):n_samples
        samples[k] = Dict{Symbol,Any}(v => rand(rng, pool) for v in vars)
    end
    return samples
end

"""
    samples_for_params(spec, samples) :: Vector{Dict{Symbol,Any}}

Re-key `samples` (keyed by the spec's free variables) by the synth-fun's parameter names,
which is what a candidate program refers to. SyGuS files may name the two differently —
the CLIA array benchmarks declare `x1 x2 k` but synthesise `findIdx (y1 y2 k1)` — and a
sample keyed by `x1` leaves every program that reads `y1` unevaluable. All such programs
then share one (error) signature and collapse into a single bank cell, so `y2` and
`y1 + y2` are dropped as "equivalent" to `y1`.

Parameter `i` is matched to free variable `i`, the same positional convention the warm
solver and the fact scorer use (both require the canonical form `f(x_1, …, x_n)`). If the
counts differ the samples are returned unchanged.
"""
function samples_for_params(spec, samples::Vector{Dict{Symbol,Any}})::Vector{Dict{Symbol,Any}}
    isempty(spec.synth_funs) && return samples
    params = [Symbol(p) for (p, _) in spec.synth_funs[1].params]
    frees = [Symbol(fv.name) for fv in spec.free_vars]
    (params == frees || length(params) != length(frees)) && return samples
    return [Dict{Symbol,Any}(params[i] => s[frees[i]] for i in eachindex(params)) for s in samples]
end

# ─────────────────────────────────────────────────────────────────────────────
# Specification-derived inputs (thesis RQ3, relation EQ4)
# ─────────────────────────────────────────────────────────────────────────────
#
# Observational equivalence on a set of inputs S is a congruence whatever S is, so S can
# be chosen freely. A random sample compares programs where the draw happens to land;
# these inputs are chosen where the formal specification says behaviour changes: inside
# each case a constraint describes, on both sides of every threshold the specification
# compares against, and where two terms the output is compared with tie.

const _SD_CMP = ("<", "<=", ">", ">=", "=")
const _SD_BOOL_HEADS = ("and", "or", "not", "=>", "xor", "distinct", "<", "<=", ">", ">=", "=")

_sd_mentions(s, f::AbstractString) = s isa AbstractString ? s == f : any(x -> _sd_mentions(x, f), s)

_sd_str(s) = CEXGeneration.sexp_to_str(s)

"""The conjuncts of a guard: `(and a (and b c))` → `[a, b, c]`."""
function _sd_conjuncts(g)
    (g isa Vector && !isempty(g) && g[1] == "and") || return Any[g]
    out = Any[]
    for x in g[2:end]
        append!(out, _sd_conjuncts(x))
    end
    return out
end

"""Flatten nested implications: `(=> G1 (=> G2 B))` → (conjuncts of G1 and G2, B)."""
function _sd_split_implication(s)
    guards = Any[]
    while s isa Vector && length(s) == 3 && s[1] == "=>"
        append!(guards, _sd_conjuncts(s[2]))
        s = s[3]
    end
    return guards, s
end

"""True when `t` is syntactically a Boolean term, so a comparison over it is not an integer atom."""
_sd_is_bool_term(t) = t isa AbstractString ? t in ("true", "false") :
    (!isempty(t) && t[1] isa AbstractString && t[1] in _SD_BOOL_HEADS)

"""Every integer comparison `(op t1 t2)` inside `s`, outermost first."""
function _sd_atoms!(out::Vector{Any}, s)
    (s isa Vector && !isempty(s)) || return out
    if s[1] isa AbstractString && s[1] in _SD_CMP && length(s) == 3 &&
       !_sd_is_bool_term(s[2]) && !_sd_is_bool_term(s[3])
        push!(out, s)
        return out
    end
    for x in s
        _sd_atoms!(out, x)
    end
    return out
end

"""
The two formulas whose models sit on either side of the threshold of `(op t1 t2)`: the
integer points at which the atom changes its truth value.
"""
function _sd_boundary(op::AbstractString, t1, t2)::Vector{String}
    a, b = _sd_str(t1), _sd_str(t2)
    eq, lo, hi = "(= $a $b)", "(= $a (- $b 1))", "(= $a (+ $b 1))"
    op == "<"  && return [lo, eq]
    op == "<=" && return [eq, hi]
    op == ">"  && return [hi, eq]
    op == ">=" && return [eq, lo]
    return [eq, hi]                                   # "="
end

_sd_lit(v::Bool) = v ? "true" : "false"
_sd_lit(v::Integer) = v < 0 ? "(- $(abs(v)))" : string(v)
_sd_lit(v) = string(v)

"""
    spec_derived_queries(spec) -> NamedTuple

The satisfiability queries behind the specification-derived sample, in priority order.
Each query is a list of alternatives, each alternative a list of premises; the first
satisfiable alternative supplies the input.

1. *Region points*: for every constraint with a guard `G_i`, `G_i ∧ ⋀_{j≠i} ¬G_j`
   (an input in that case only), falling back to `G_i` alone.
2. *Boundary points*: for every integer atom that does not mention the synthesised
   function, the two inputs at which it changes truth value (`_sd_boundary`), within
   the rest of the guard it occurs in, falling back to the bare equation.
3. *Tie points*: every term `t` the output is compared with (`(op (f …) t)`) is collected,
   and every pair `t, t'` contributes `t = t'` and `t = t' + 1`.
"""
function spec_derived_queries(spec)
    f = spec.synth_funs[1].name
    parsed = Any[]
    for c in spec.constraints
        s = try
            CEXGeneration.read_sexprs(c)[1]
        catch
            nothing
        end
        s === nothing || push!(parsed, s)
    end
    split = [_sd_split_implication(p) for p in parsed]
    guards = [Any[g for g in gs if !_sd_mentions(g, f)] for (gs, _) in split]
    bodies = Any[vcat(Any[g for g in gs if _sd_mentions(g, f)], Any[b]) for (gs, b) in split]
    conj(gs) = isempty(gs) ? nothing : length(gs) == 1 ? _sd_str(gs[1]) : "(and " * join(_sd_str.(gs), " ") * ")"
    G = [conj(g) for g in guards]

    regions = Vector{Vector{String}}[]
    for i in eachindex(G)
        G[i] === nothing && continue
        others = unique([G[j] for j in eachindex(G) if j != i && G[j] !== nothing && G[j] != G[i]])
        alts = Vector{String}[vcat(String[G[i]], ["(not $o)" for o in others])]
        isempty(others) || push!(alts, String[G[i]])
        push!(regions, alts)
    end

    boundaries = Vector{Vector{String}}[]
    seen_b = Set{String}()
    for i in eachindex(guards)
        # atoms of the guard, each in the context of the guard's other conjuncts
        for (k, g) in enumerate(guards[i])
            ctx = String[_sd_str(h) for (m, h) in enumerate(guards[i]) if m != k]
            for a in _sd_atoms!(Any[], g)
                for eq in _sd_boundary(a[1], a[2], a[3])
                    key = eq * "|" * join(ctx, " ")
                    key in seen_b && continue
                    push!(seen_b, key)
                    alts = isempty(ctx) ? Vector{String}[String[eq]] : Vector{String}[vcat(ctx, String[eq]), String[eq]]
                    push!(boundaries, alts)
                end
            end
        end
        # atoms of the body that do not mention the synthesised function, within the guard
        ctx = String[_sd_str(h) for h in guards[i]]
        for b in bodies[i], a in _sd_atoms!(Any[], b)
            _sd_mentions(a, f) && continue
            for eq in _sd_boundary(a[1], a[2], a[3])
                key = eq * "|" * join(ctx, " ")
                key in seen_b && continue
                push!(seen_b, key)
                alts = isempty(ctx) ? Vector{String}[String[eq]] : Vector{String}[vcat(ctx, String[eq]), String[eq]]
                push!(boundaries, alts)
            end
        end
    end

    terms = String[]
    isapp(t) = t isa Vector && !isempty(t) && t[1] == f
    for i in eachindex(bodies), b in bodies[i], a in _sd_atoms!(Any[], b)
        t1, t2 = a[2], a[3]
        other = isapp(t1) && !_sd_mentions(t2, f) ? t2 : isapp(t2) && !_sd_mentions(t1, f) ? t1 : nothing
        other === nothing && continue
        s = _sd_str(other)
        s in terms || push!(terms, s)
    end
    ties = Vector{Vector{String}}[]
    for i in eachindex(terms), j in (i+1):length(terms)
        push!(ties, Vector{String}[String["(= $(terms[i]) $(terms[j]))"]])
        push!(ties, Vector{String}[String["(= $(terms[i]) (+ $(terms[j]) 1))"]])
    end
    return (; regions, boundaries, ties)
end

"""
    spec_derived_samples(spec; n_samples=32, pad=Dict{Symbol,Any}[], timeout_ms=2000)
        -> (samples, stats)

Input points chosen by Z3 from the specification (relation EQ4 of thesis RQ3): models of
the queries of `spec_derived_queries`, taken in order (regions, then boundaries, then
ties), each required to differ from every point found so far. At most `n_samples` are
derived; the rest of the sample is filled from `pad` (the random sample of EQ1), skipping
points already present. Samples are keyed by the spec's free-variable names, like
`observational_samples`; pass them through `samples_for_params` before evaluating.

`stats` reports how many points each kind of query contributed, how many queries were
asked and how long it took.
"""
function spec_derived_samples(spec; n_samples::Int = 32,
                              pad::Vector{Dict{Symbol,Any}} = Dict{Symbol,Any}[],
                              timeout_ms::Integer = 2000)
    t0 = time()
    vars = [fv.name for fv in spec.free_vars]
    q = spec_derived_queries(spec)
    ic = CEXGeneration.ImplicationChecker(spec, String[]; timeout_ms)
    points = Dict{Symbol,Any}[]
    keys_seen = Set{Vector{Any}}()
    blocks = String[]
    counts = Dict(:regions => 0, :boundaries => 0, :ties => 0)
    n_queries = 0
    pointkey(d) = Any[d[Symbol(v)] for v in vars]
    function block(d)
        eqs = ["(= $v $(_sd_lit(d[Symbol(v)])))" for v in vars]
        return length(eqs) == 1 ? "(not $(eqs[1]))" : "(not (and $(join(eqs, " "))))"
    end
    for kind in (:regions, :boundaries, :ties)
        for alts in getfield(q, kind)
            length(points) >= n_samples && break
            for prem in alts
                n_queries += 1
                status, model = CEXGeneration.check_implication_model(ic, vcat(prem, blocks), "false")
                (status === :invalid && model !== nothing) || continue
                d = Dict{Symbol,Any}(Symbol(v) => model[v] for v in vars if haskey(model, v))
                length(d) == length(vars) || continue
                k = pointkey(d)
                k in keys_seen && continue
                push!(points, d); push!(keys_seen, k); push!(blocks, block(d))
                counts[kind] += 1
                break
            end
        end
    end
    n_derived = length(points)
    for d in pad
        length(points) >= n_samples && break
        k = pointkey(d)
        k in keys_seen && continue
        push!(points, d); push!(keys_seen, k)
    end
    stats = (; n_derived, regions = counts[:regions], boundaries = counts[:boundaries],
               ties = counts[:ties], n_padded = length(points) - n_derived, n_queries,
               time = time() - t0)
    return points, stats
end
