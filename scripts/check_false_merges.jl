#!/usr/bin/env julia
#
# Offline false-merge check for thesis RQ3 (equivalence relations for the bank).
# ==============================================================================
# The RQ3 runs sample up to 200 merges per problem (scripts/benchmark_guidance.jl,
# merges_shard<k>.csv): the program `kept` in the bank and the program `dropped` as
# equivalent to it. A merge is FALSE if the two differ on some input. For every sampled
# pair Z3 decides  ∃ params. kept ≠ dropped  over all integers (5 s per query):
#   sat     → false merge (the programs differ somewhere)
#   unsat   → true merge (the programs are equivalent)
#   unknown → undecided (reported separately)
#
# One incremental z3 process per problem: push / assert / check-sat / pop per pair.
#
# Usage:
#   julia --project scripts/check_false_merges.jl --dir results/equivalence [--run 1] [--timeout-ms 5000]
# Writes <dir>/false_merges.csv (one row per checked pair).

CEGIS_ROOT = dirname(@__DIR__)
push!(LOAD_PATH, joinpath(CEGIS_ROOT, "src"))
include(joinpath(CEGIS_ROOT, "scripts", "bc_suite.jl"))
using HerbCore, HerbGrammar, HerbSearch, HerbInterpret
include(joinpath(CEGIS_ROOT, "src", "CEGIS.jl"))
const CEX = CEGIS.CEXGeneration

"""The SMT script that checks every pair of one problem, one check-sat each."""
function merge_script(spec, pairs; timeout_ms::Int = 5000)
    sf = spec.synth_funs[1]
    io = IOBuffer()
    println(io, "(set-logic ALL)")
    println(io, "(set-option :timeout $timeout_ms)")
    for d in spec.define_funs
        println(io, d)
    end
    for (p, sort) in sf.params
        println(io, "(declare-const $p $sort)")
    end
    for (kept, dropped) in pairs
        println(io, "(push 1)")
        println(io, "(assert (not (= $kept $dropped)))")
        println(io, "(check-sat)")
        println(io, "(pop 1)")
    end
    return String(take!(io))
end

"""Run `script` through z3 and return one status per check-sat (`:error` if z3 failed)."""
function run_z3(script::String, n::Int)
    path, io = mktemp()
    write(io, script); close(io)
    out = try
        read(pipeline(ignorestatus(`z3 -smt2 $path`); stderr = devnull), String)
    finally
        rm(path; force = true)
    end
    lines = [strip(l) for l in split(out, "\n") if strip(l) in ("sat", "unsat", "unknown")]
    length(lines) == n && return Symbol.(lines)
    # A malformed pair makes z3 print an error and skip its check-sat; fall back to one
    # process per pair so the others still get a status.
    return nothing
end

function check_problem(spec, pairs; timeout_ms::Int)
    isempty(pairs) && return Symbol[]
    st = run_z3(merge_script(spec, pairs; timeout_ms), length(pairs))
    st === nothing || return st
    return [begin
                s = run_z3(merge_script(spec, [pr]; timeout_ms), 1)
                s === nothing ? :error : s[1]
            end for pr in pairs]
end

function main(args)
    dir = joinpath(CEGIS_ROOT, "results", "equivalence"); run = "1"; timeout_ms = 5000
    i = 1
    while i <= length(args)
        a = args[i]
        if a == "--dir";            dir = args[i+1]
        elseif a == "--run";        run = args[i+1]
        elseif a == "--timeout-ms"; timeout_ms = parse(Int, args[i+1])
        else error("unknown argument $a")
        end
        i += 2
    end
    # Group the sampled pairs by problem (run, family, n, config).
    groups = Dict{Tuple{String,String,Int,String},Vector{Vector{String}}}()
    order = Tuple{String,String,Int,String}[]
    for f in sort(filter(x -> startswith(x, "merges") && endswith(x, ".csv"), readdir(dir)))
        for (k, l) in enumerate(eachline(joinpath(dir, f)))
            k == 1 && continue
            c = split(l, ",")
            length(c) == 9 || continue
            c[1] == run || continue
            key = (String(c[1]), String(c[2]), parse(Int, c[3]), String(c[5]))
            haskey(groups, key) || (groups[key] = Vector{String}[]; push!(order, key))
            push!(groups[key], String.(c))
        end
    end
    out = joinpath(dir, "false_merges.csv")
    open(out, "w") do io
        println(io, "run,family,n,problem,config,round,type,status")
        for key in order
            rows = groups[key]
            fam = suite_family(key[2])
            spec = CEX.parse_spec_from_file(fam.path(key[3]))
            ok = [r for r in rows if !isempty(r[8]) && !isempty(r[9])]
            t = @elapsed st = check_problem(spec, [(r[8], r[9]) for r in ok]; timeout_ms)
            for (r, s) in zip(ok, st)
                println(io, join([r[1:7]..., s], ","))
            end
            for r in rows
                (isempty(r[8]) || isempty(r[9])) && println(io, join([r[1:7]..., "untranslatable"], ","))
            end
            nf = count(==(:sat), st)
            println(rpad("$(key[4]) $(fam.names(key[3]))", 34), " pairs=$(length(rows)) false=$nf ",
                    "unknown=$(count(==(:unknown), st)) ($(round(t, digits = 1))s)")
            flush(io); flush(stdout)
        end
    end
    println("wrote $out")
end

if abspath(PROGRAM_FILE) == @__FILE__
    main(copy(ARGS))
end
