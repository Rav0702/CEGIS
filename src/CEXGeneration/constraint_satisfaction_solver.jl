"""
In-process per-constraint satisfaction checking via a persistent high-level
`Z3.Solver` (the warm-solver counterpart to `check_constraint_satisfaction`).

`check_constraint_satisfaction` (constraint_satisfaction.jl) is correct but spawns a
fresh `z3` subprocess per candidate (temp file + re-parse). `ConstraintSatSolver`
keeps the same Method 2 algorithm — one assumption literal `pᵢ` per constraint with
`(=> pᵢ (not Cᵢ))`, isolated by `(check-sat-assuming (pᵢ))` — but realised on a
**persistent in-process `Z3.Solver`**:

  * the free-var constants, the synth-output constant `out`, and every
    `(=> pᵢ (not Cᵢ))` are built as `Z3.Expr` AST and asserted **once** (the AST is
    reused across candidates),
  * per candidate it only asserts `out == candidate(inputs)` inside a `push`/`pop`
    and runs one `check-sat-assuming` per constraint — no subprocess, no re-parse.

Returns the same `ConstraintSatResult`.

Scope (same as the warm subprocess query): a single synth-fun whose only application
in the constraints is the canonical `(f <free vars>)` over the declared free vars.
Non-canonical specs raise during construction — callers fall back to the subprocess
path. Comparisons/`=`/`distinct` are treated as integer (LIA).
"""

# ── Z3.Expr builders not in the high-level API (drop to Libz3) ───────────────────
_csat_cref(ctx::Z3.Context) = ctx.ctx
_csat_raw(e::Z3.Expr) = e.expr
_csat_nary(ctx, mk, args) = Z3.Expr(ctx, mk(_csat_cref(ctx), length(args), map(_csat_raw, args)))
_csat_bin(ctx, mk, a, b)  = Z3.Expr(ctx, mk(_csat_cref(ctx), _csat_raw(a), _csat_raw(b)))

_z3_add(ctx, args) = _csat_nary(ctx, Z3.Libz3.Z3_mk_add, args)
_z3_sub(ctx, args) = _csat_nary(ctx, Z3.Libz3.Z3_mk_sub, args)
_z3_mul(ctx, args) = _csat_nary(ctx, Z3.Libz3.Z3_mk_mul, args)
_z3_ge(ctx, a, b)  = _csat_bin(ctx, Z3.Libz3.Z3_mk_ge, a, b)
_z3_gt(ctx, a, b)  = _csat_bin(ctx, Z3.Libz3.Z3_mk_gt, a, b)
_z3_le(ctx, a, b)  = _csat_bin(ctx, Z3.Libz3.Z3_mk_le, a, b)
_z3_lt(ctx, a, b)  = _csat_bin(ctx, Z3.Libz3.Z3_mk_lt, a, b)
_z3_eq(ctx, a, b)  = _csat_bin(ctx, Z3.Libz3.Z3_mk_eq, a, b)
_z3_distinct(ctx, args) = _csat_nary(ctx, Z3.Libz3.Z3_mk_distinct, args)

"""Bool→Int via `(ite e 1 0)`; Int→Bool via `(> e 0)`; identity otherwise."""
function _csat_coerce(ctx::Z3.Context, e::Z3.Expr, from::Symbol, to::Symbol)::Z3.Expr
    from == to && return e
    from == :bool && to == :int && return Z3.If(e, Z3.IntVal(1, ctx), Z3.IntVal(0, ctx))
    from == :int && to == :bool && return _z3_gt(ctx, e, Z3.IntVal(0, ctx))
    error("Unsupported coercion: $from → $to")
end

"""Conversion environment shared by constraint and candidate building."""
struct _CSatEnv
    ctx::Z3.Context
    varmap::Dict{String,Z3.Expr}      # name → const (free vars, also candidate params after renaming)
    var_types::Dict{String,Symbol}    # name → :int/:bool
    synth_name::String
    free_names::Vector{String}
    out::Z3.Expr
    out_is_int::Bool
end

"""
Convert a parsed s-expression to a `Z3.Expr` of `expected` type, mirroring
`rulenode_to_smt2`'s type tracking. The canonical synth-fun application
`(f <free vars>)` maps to `out`; free vars map to `env.varmap`.
"""
function _csat_to_z3(s, env::_CSatEnv, expected::Symbol)::Z3.Expr
    ctx = env.ctx
    if s isa AbstractString
        occursin(r"^-?\d+$", s) && return _csat_coerce(ctx, Z3.IntVal(parse(Int, s), ctx), :int, expected)
        s == "true"  && return _csat_coerce(ctx, Z3.BoolVal(true, ctx), :bool, expected)
        s == "false" && return _csat_coerce(ctx, Z3.BoolVal(false, ctx), :bool, expected)
        haskey(env.varmap, s) && return _csat_coerce(ctx, env.varmap[s], env.var_types[s], expected)
        error("Unknown atom: $s")
    end
    isempty(s) && error("Empty s-expression")
    head = s[1]::AbstractString

    if head == env.synth_name
        argstrs = [a isa AbstractString ? String(a) : sexp_to_str(a) for a in s[2:end]]
        argstrs == env.free_names ||
            error("non-canonical application $(sexp_to_str(s)); use the subprocess path")
        return _csat_coerce(ctx, env.out, env.out_is_int ? :int : :bool, expected)
    end

    if head in ("+", "-", "*")
        if head == "-" && length(s) == 2
            res = _z3_sub(ctx, [Z3.IntVal(0, ctx), _csat_to_z3(s[2], env, :int)])
        else
            cargs = Z3.Expr[_csat_to_z3(a, env, :int) for a in s[2:end]]
            res = head == "+" ? _z3_add(ctx, cargs) : head == "-" ? _z3_sub(ctx, cargs) : _z3_mul(ctx, cargs)
        end
        return _csat_coerce(ctx, res, :int, expected)
    elseif head in (">=", ">", "<=", "<", "=", "distinct")
        cargs = Z3.Expr[_csat_to_z3(a, env, :int) for a in s[2:end]]
        res = head == ">="       ? _z3_ge(ctx, cargs[1], cargs[2]) :
              head == ">"        ? _z3_gt(ctx, cargs[1], cargs[2]) :
              head == "<="       ? _z3_le(ctx, cargs[1], cargs[2]) :
              head == "<"        ? _z3_lt(ctx, cargs[1], cargs[2]) :
              head == "="        ? _z3_eq(ctx, cargs[1], cargs[2]) :
                                   _z3_distinct(ctx, cargs)
        return _csat_coerce(ctx, res, :bool, expected)
    elseif head in ("and", "or")
        cargs = Z3.Expr[_csat_to_z3(a, env, :bool) for a in s[2:end]]
        res = head == "and" ? Z3.And(cargs) : Z3.Or(cargs)
        return _csat_coerce(ctx, res, :bool, expected)
    elseif head == "not"
        return _csat_coerce(ctx, Z3.Not(_csat_to_z3(s[2], env, :bool)), :bool, expected)
    elseif head == "=>"
        a = _csat_to_z3(s[2], env, :bool); b = _csat_to_z3(s[3], env, :bool)
        return _csat_coerce(ctx, Z3.Or([Z3.Not(a), b]), :bool, expected)
    elseif head == "ite"
        cond = _csat_to_z3(s[2], env, :bool)
        return Z3.If(cond, _csat_to_z3(s[3], env, expected), _csat_to_z3(s[4], env, expected))
    end
    error("Unsupported operator in s-expression: $head")
end

# ── Persistent solver ───────────────────────────────────────────────────────────

"""
    ConstraintSatSolver(spec::Spec)

Persistent in-process solver for Method 2. Builds the free-var consts, the synth
output const, and each `(=> pᵢ (not Cᵢ))` once; reuse across candidates via
`check_constraint_satisfaction(css, candidate_exprs)`.
"""
mutable struct ConstraintSatSolver
    env::_CSatEnv
    solver::Z3.Solver
    assume_lits::Vector{Z3.Expr}
    constraints::Vector{String}
    param_names::Vector{String}
    spec::Spec                      # for the subprocess fallback on nonlinear candidates
end

"""
    _csat_set_timeout!(ctx, solver, timeout_ms)

Cap each `check-sat-assuming` at `timeout_ms` milliseconds.

Without a cap a single query can run unboundedly, and one did: scoring a deeply nested
`ifelse` candidate on `piecewise_10` sat inside Z3 at 100 % CPU for over 13 minutes,
which the search cannot interrupt — `guided_partial_search` only tests its wall-clock
budget between candidates, so the per-problem cap silently stops being enforced. A
timed-out check returns `:unknown`, and `check_constraint_satisfaction` already counts
anything that is not `:unsat` as unsatisfied, so the effect of a timeout is to treat the
candidate as not proven for that constraint — conservative in the right direction.
"""
function _csat_set_timeout!(ctx::Z3.Context, solver::Z3.Solver, timeout_ms::Integer)
    params = Z3.Libz3.Z3_mk_params(ctx.ctx)
    sym = Z3.Libz3.Z3_mk_string_symbol(ctx.ctx, "timeout")
    Z3.Libz3.Z3_params_set_uint(ctx.ctx, params, sym, UInt32(timeout_ms))
    Z3.Libz3.Z3_solver_set_params(ctx.ctx, solver.solver, params)
    return solver
end

"""
Per-query Z3 budget in milliseconds for the partial-satisfaction scorer. Scoring is run
once per constraint per candidate and tens of thousands of candidates are scored per
round, so a query that needs seconds is already a query worth abandoning.
"""
const CSAT_TIMEOUT_MS = Ref(5_000)

function ConstraintSatSolver(spec::Spec; timeout_ms::Integer = CSAT_TIMEOUT_MS[])
    isempty(spec.synth_funs) && error("ConstraintSatSolver: spec has no synth-fun")
    sf = spec.synth_funs[1]
    ctx = Z3.Context()
    solver = Z3.Solver(ctx)
    timeout_ms > 0 && _csat_set_timeout!(ctx, solver, timeout_ms)

    varmap = Dict{String,Z3.Expr}()
    var_types = Dict{String,Symbol}()
    free_names = String[]
    for fv in spec.free_vars
        t = fv.sort == "Bool" ? :bool : :int
        varmap[fv.name] = t == :bool ? Z3.BoolVar(fv.name, ctx) : Z3.IntVar(fv.name, ctx)
        var_types[fv.name] = t
        push!(free_names, fv.name)
    end

    out_is_int = sf.sort != "Bool"
    out = out_is_int ? Z3.IntVar("__csat_out_$(sf.name)", ctx) : Z3.BoolVar("__csat_out_$(sf.name)", ctx)
    env = _CSatEnv(ctx, varmap, var_types, sf.name, free_names, out, out_is_int)

    assume_lits = Z3.Expr[]
    for (i, c) in enumerate(spec.constraints)
        cexpr = _csat_to_z3(read_sexprs(c)[1], env, :bool)
        p = Z3.BoolVar("__csat_assume_$i", ctx)
        Z3.add(solver, Z3.Or([Z3.Not(p), Z3.Not(cexpr)]))   # (=> pᵢ (not Cᵢ))
        push!(assume_lits, p)
    end

    param_names = String[pname for (pname, _) in sf.params]
    return ConstraintSatSolver(env, solver, assume_lits, copy(spec.constraints), param_names, spec)
end

"""Build the candidate body (params renamed to free vars, Bool→Int wrapped) as Z3.Expr."""
function _csat_build_candidate(css::ConstraintSatSolver, candidate_exprs::Dict{String,String})::Z3.Expr
    body = get(candidate_exprs, css.env.synth_name, nothing)
    body === nothing && error("ConstraintSatSolver: no candidate for $(css.env.synth_name)")
    b = params_to_free_vars(body, css.param_names, css.env.free_names)
    if css.env.out_is_int && _looks_like_bool(b)
        b = _wrap_bool_to_int(b)
    end
    _csat_to_z3(read_sexprs(b)[1], css.env, css.env.out_is_int ? :int : :bool)
end

"""
Nonlinear candidates (a product of two variable-dependent terms) are never handed to the
in-process solver: Z3 4.16's nonlinear solver can abort the whole process on such queries
(an assertion in `nlsat_solver.cpp`), which an in-process solver cannot survive — it ended
benchmark workers on CLIA `array_sum` and micro problems. They are checked instead by a z3
subprocess (same universal per-constraint semantics, `CSAT_TIMEOUT_MS` per process), where
a crash only turns that one query into `:unknown`. With `CSAT_LINEAR_ONLY` (env
`CEGIS_CSAT_LINEAR_ONLY=1`) they are not checked at all and come back `:unknown`.
"""
const CSAT_LINEAR_ONLY = Ref(get(ENV, "CEGIS_CSAT_LINEAR_ONLY", "0") == "1")

"""Per-constraint checks answered by the subprocess fallback (nonlinear candidates)."""
const CSAT_SUBPROCESS_COUNT = Ref(0)

function _csat_is_nonlinear(css::ConstraintSatSolver, candidate_exprs::Dict{String,String})::Bool
    body = get(candidate_exprs, css.env.synth_name, nothing)
    body === nothing && return false
    occursin('*', body) || return false
    b = params_to_free_vars(body, css.param_names, css.env.free_names)
    return try
        _csat_nonlinear(read_sexprs(b)[1], css.env.varmap)
    catch
        false
    end
end

function _csat_subprocess_status(css::ConstraintSatSolver, candidate_exprs::Dict{String,String},
                                 mask::AbstractVector{Bool})::Vector{Symbol}
    n = length(css.constraints)
    status = fill(:skipped, n)
    out = try
        first(_z3_exec(generate_satisfaction_query(css.spec, candidate_exprs);
                       timeout_s = max(1, cld(CSAT_TIMEOUT_MS[], 1000))))
    catch
        ""
    end
    parsed = try
        _parse_satisfaction_output(out, n)
    catch
        fill(:unknown, n)
    end
    for i in 1:n
        mask[i] && (status[i] = parsed[i])
    end
    CSAT_SUBPROCESS_COUNT[] += count(mask)
    CSAT_CHECK_COUNT[] += count(mask)
    return status
end

_csat_has_var(s, vars) = s isa AbstractString ? haskey(vars, s) : any(a -> _csat_has_var(a, vars), s)

"""True if `s` contains `(* a b …)` with at least two variable-dependent factors."""
function _csat_nonlinear(s, vars)::Bool
    s isa AbstractString && return false
    isempty(s) && return false
    if s[1] == "*" && count(a -> _csat_has_var(a, vars), s[2:end]) >= 2
        return true
    end
    return any(a -> _csat_nonlinear(a, vars), s[2:end])
end

"""
Process-wide count and wall time of per-constraint `check-sat-assuming` calls on warm
solvers. Read by the benchmark drivers so every scoring mode is measured the same way.
"""
const CSAT_CHECK_COUNT = Ref(0)
const CSAT_CHECK_TIME  = Ref(0.0)

"""`:sat`/`:unsat`/`:unknown` for `(check-sat-assuming (lit))` on the persistent solver."""
function _csat_check_assuming(css::ConstraintSatSolver, lit::Z3.Expr)::Symbol
    t = time()
    r = Z3.Libz3.Z3_solver_check_assumptions(css.env.ctx.ctx, css.solver.solver, 1, [lit.expr])
    CSAT_CHECK_TIME[] += time() - t
    CSAT_CHECK_COUNT[] += 1
    r == Z3.Libz3.Z3_L_TRUE  ? :sat :
    r == Z3.Libz3.Z3_L_FALSE ? :unsat : :unknown
end

"""
    check_constraint_satisfaction(css::ConstraintSatSolver, candidate_exprs) :: ConstraintSatResult

Per-constraint universal check for `candidate_exprs` using the persistent solver.
Same semantics/return type as the subprocess `check_constraint_satisfaction`.
"""
function check_constraint_satisfaction(css::ConstraintSatSolver, candidate_exprs::Dict{String,String})::ConstraintSatResult
    n = length(css.constraints)
    n == 0 && return ConstraintSatResult(String[], Bool[], Symbol[])
    status, _ = check_constraints_masked(css, candidate_exprs, trues(n); witnesses = false)
    satisfied = [s === :unsat for s in status]
    return ConstraintSatResult(copy(css.constraints), satisfied, status)
end

"""
    check_constraints_masked(css, candidate_exprs, mask; witnesses=true) -> (status, models)

Run the universal check only for the constraints where `mask[i]` is true; the others
come back as `:skipped`. Statuses are `:unsat` (satisfied for all inputs), `:sat`
(violated) or `:unknown` (timeout / ill-typed candidate).

With `witnesses=true`, each `:sat` result also returns the violating input read from the
Z3 model, as a `free var name => value` dict (`nothing` when a value cannot be read as an
`Int64`/`Bool`). These are the counterexamples the partial-satisfaction fact scorer keeps
to refute later candidates without calling Z3.
"""
function check_constraints_masked(css::ConstraintSatSolver, candidate_exprs::Dict{String,String},
                                  mask::AbstractVector{Bool}; witnesses::Bool = true)
    n = length(css.constraints)
    length(mask) == n || error("mask has length $(length(mask)), expected $n")
    status = fill(:skipped, n)
    models = Vector{Union{Nothing,Dict{String,Any}}}(nothing, n)
    any(mask) || return (status, models)

    if _csat_is_nonlinear(css, candidate_exprs)
        if CSAT_LINEAR_ONLY[]
            for i in 1:n
                mask[i] && (status[i] = :unknown)
            end
            return (status, models)
        end
        return (_csat_subprocess_status(css, candidate_exprs, mask), models)
    end

    cand = try
        _csat_build_candidate(css, candidate_exprs)
    catch
        # Ill-typed candidate: like the subprocess path's z3 error, report undetermined.
        for i in 1:n
            mask[i] && (status[i] = :unknown)
        end
        return (status, models)
    end

    Z3.push(css.solver)
    try
        Z3.add(css.solver, _z3_eq(css.env.ctx, css.env.out, cand))
        for i in 1:n
            mask[i] || continue
            status[i] = _csat_check_assuming(css, css.assume_lits[i])
            if witnesses && status[i] === :sat
                models[i] = _csat_model_inputs(css.env, css.solver)
            end
        end
    finally
        Z3.pop(css.solver)
    end
    return (status, models)
end

"""Read the free-variable assignment of the solver's current model (after a `:sat` check)."""
function _csat_model_inputs(env::_CSatEnv, solver::Z3.Solver)::Union{Nothing,Dict{String,Any}}
    ctx = env.ctx.ctx
    m = Z3.model(solver)
    out = Dict{String,Any}()
    for name in env.free_names
        v = Ref{Z3.Libz3.Z3_ast}(C_NULL)
        Z3.Libz3.Z3_model_eval(ctx, m.model, env.varmap[name].expr, true, v) || return nothing
        if env.var_types[name] === :bool
            out[name] = Z3.Libz3.Z3_get_bool_value(ctx, v[]) == Z3.Libz3.Z3_L_TRUE
        else
            iv = Ref{Int64}(0)
            Z3.Libz3.Z3_get_numeral_int64(ctx, v[], iv) || return nothing
            out[name] = iv[]
        end
    end
    return out
end

function check_constraint_satisfaction(css::ConstraintSatSolver, sfun_name::AbstractString, candidate_expr::AbstractString)::ConstraintSatResult
    check_constraint_satisfaction(css, Dict{String,String}(String(sfun_name) => String(candidate_expr)))
end


# ── Implication checking (for deriving satisfaction lemmas) ─────────────────────

"""
    substitute_synth_app(constraint, synth_name, term) :: String

Replace every application of `synth_name` in the SMT-LIB `constraint` by the SMT-LIB
`term`. For canonical specs every application is `(f <free vars>)`, so the result is the
constraint read as a predicate on the synth-fun's output: `C[out := term]`.
"""
function substitute_synth_app(constraint::AbstractString, synth_name::AbstractString,
                              term::AbstractString)::String
    t = read_sexprs(term)[1]
    walk(s) = s isa AbstractString ? s :
              (!isempty(s) && s[1] == synth_name) ? t : Any[walk(a) for a in s]
    return sexp_to_str(walk(read_sexprs(constraint)[1]))
end

"""
    ImplicationChecker(spec, placeholders; timeout_ms)

Persistent in-process Z3 solver over the spec's free variables plus extra integer
`placeholders` (standing for arbitrary child values of a grammar operator). Used to prove
facts of the form `∀ inputs, placeholders: premises ⇒ conclusion`.
"""
mutable struct ImplicationChecker
    env::_CSatEnv
    solver::Z3.Solver
end

function ImplicationChecker(spec::Spec, placeholders::Vector{String};
                            timeout_ms::Integer = CSAT_TIMEOUT_MS[])
    isempty(spec.synth_funs) && error("ImplicationChecker: spec has no synth-fun")
    sf = spec.synth_funs[1]
    ctx = Z3.Context()
    solver = Z3.Solver(ctx)
    timeout_ms > 0 && _csat_set_timeout!(ctx, solver, timeout_ms)
    varmap = Dict{String,Z3.Expr}()
    var_types = Dict{String,Symbol}()
    free_names = String[]
    for fv in spec.free_vars
        t = fv.sort == "Bool" ? :bool : :int
        varmap[fv.name] = t == :bool ? Z3.BoolVar(fv.name, ctx) : Z3.IntVar(fv.name, ctx)
        var_types[fv.name] = t
        push!(free_names, fv.name)
    end
    for p in placeholders
        haskey(varmap, p) && error("placeholder $p collides with a free variable")
        varmap[p] = Z3.IntVar(p, ctx)
        var_types[p] = :int
    end
    out_is_int = sf.sort != "Bool"
    out = out_is_int ? Z3.IntVar("__impl_out", ctx) : Z3.BoolVar("__impl_out", ctx)
    return ImplicationChecker(_CSatEnv(ctx, varmap, var_types, sf.name, free_names, out, out_is_int), solver)
end

"""
    check_implication(ic, premises, conclusion) :: Symbol

`:valid` if `premises ⇒ conclusion` holds for every assignment, `:invalid` if Z3 finds a
counterexample, `:unknown` on timeout or an unsupported operator.
"""
function check_implication(ic::ImplicationChecker, premises::Vector{String}, conclusion::String)::Symbol
    Z3.push(ic.solver)
    try
        for p in premises
            Z3.add(ic.solver, _csat_to_z3(read_sexprs(p)[1], ic.env, :bool))
        end
        Z3.add(ic.solver, Z3.Not(_csat_to_z3(read_sexprs(conclusion)[1], ic.env, :bool)))
        r = Z3.Libz3.Z3_solver_check(ic.env.ctx.ctx, ic.solver.solver)
        return r == Z3.Libz3.Z3_L_FALSE ? :valid : r == Z3.Libz3.Z3_L_TRUE ? :invalid : :unknown
    catch
        return :unknown
    finally
        Z3.pop(ic.solver)
    end
end

"""
    check_implication_model(ic, premises, conclusion) -> (status, model)

Like `check_implication`, but for `:invalid` also returns the violating assignment of the
spec's free variables (a `name => value` dict, or `nothing` if it cannot be read).
"""
function check_implication_model(ic::ImplicationChecker, premises::Vector{String}, conclusion::String)
    Z3.push(ic.solver)
    try
        for p in premises
            Z3.add(ic.solver, _csat_to_z3(read_sexprs(p)[1], ic.env, :bool))
        end
        Z3.add(ic.solver, Z3.Not(_csat_to_z3(read_sexprs(conclusion)[1], ic.env, :bool)))
        r = Z3.Libz3.Z3_solver_check(ic.env.ctx.ctx, ic.solver.solver)
        r == Z3.Libz3.Z3_L_FALSE && return (:valid, nothing)
        r == Z3.Libz3.Z3_L_TRUE && return (:invalid, _csat_model_inputs(ic.env, ic.solver))
        return (:unknown, nothing)
    catch
        return (:unknown, nothing)
    finally
        Z3.pop(ic.solver)
    end
end
