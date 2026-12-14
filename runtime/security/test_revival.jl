#!/usr/bin/env julia
# Executable Julia security tests for state revival (src/revival.jl),
# faithfully ported from runtime/security/test_revival.py.
#
# Run:
#     julia --startup-file=no runtime/security/test_revival.jl --list
#     JULIA_DEPOT_PATH=~/.palette-trial/depot PALETTE_TEST_PROJECT_DIR=~/.palette-trial/project \
#         julia --startup-file=no runtime/security/test_revival.jl

using Test
using SHA

include(joinpath(@__DIR__, "security_harness.jl"))
using .SecurityHarness
using .SecurityHarness.HostAdapter: session_cmd

function _revival_project_dir()::String
    env_p = get(ENV, "PALETTE_TEST_PROJECT_DIR", "")
    !isempty(env_p) && return env_p
    trial = joinpath(homedir(), ".palette-trial", "project")
    return isdir(trial) ? trial : project_dir()
end

function _require_env()
    has_bwrap() || throw(SuiteSkip("bubblewrap (bwrap) not found on PATH"))
    isdir(_revival_project_dir()) || throw(SuiteSkip("no prepared test project at $(_revival_project_dir())"))
end

function _require_project_dep(pkgs::AbstractString...)
    proj_toml = joinpath(_revival_project_dir(), "Project.toml")
    text = isfile(proj_toml) ? read(proj_toml, String) : ""
    for pkg in pkgs
        occursin(Regex("(?m)^\\s*$(pkg)\\s*="), text) ||
            throw(SuiteSkip("optional test dependency $(pkg) not in $(proj_toml)"))
    end
end

"""One session bridge process: one kernel, over the given workspace and state directory."""
mutable struct RevivalKernel
    proc::Proc.ProcHandle
    hello::Dict{String, Any}
    n::Int
    timeout::Float64
    closed::Bool
end

function RevivalKernel(workspace::AbstractString, state::AbstractString;
                       timeout::Real = 20.0,
                       env::Union{Nothing, AbstractDict} = nothing,
                       extra_args::Vector{String} = String[],
                       ceiling::AbstractDict = Dict{String, Any}())
    argv = String[
        session_cmd()...,
        "--repo-dir", REPO_DIR,
        "--project-dir", _revival_project_dir(),
        "--ceiling", Json.stringify(ceiling),
        "--workspace-dir", String(workspace),
        "--turn-timeout", string(timeout),
        "--state-dir", String(state),
        extra_args...,
    ]
    h, hello = spawn_json_session(argv; env = env, hello_timeout_s = max(60.0, Float64(timeout) + 30.0))
    return RevivalKernel(h, hello, 0, Float64(timeout), false)
end

function turn!(k::RevivalKernel, code::AbstractString; fields...)::Dict{String, Any}
    k.n += 1
    return json_line_turn(k.proc, code; request_id = string(k.n),
                          read_timeout_s = max(120.0, k.timeout + 60.0), fields...)
end

function close!(k::RevivalKernel)
    k.closed && return nothing
    k.closed = true
    close_json_proc!(k.proc; wait_timeout_s = 60.0)
    return nothing
end

function section(report::AbstractString, heading::AbstractString)::String
    prefix = "  " * String(heading) * ": "
    for line in split(String(report), '\n')
        if startswith(line, prefix)
            return String(SubString(line, ncodeunits(prefix) + 1))
        end
    end
    return ""
end

struct RevivalCtx
    ws::String
    state::String
end

function with_revival_ctx(f::Function)
    _require_env()
    ws = mktempdir(; prefix = "palette-revival-ws-")
    state = mktempdir(; prefix = "palette-revival-state-")
    try
        return f(RevivalCtx(ws, state))
    finally
        rm(ws; recursive = true, force = true)
        rm(state; recursive = true, force = true)
    end
end

function run_session(ctx::RevivalCtx, codes::AbstractString...;
                     env::Union{Nothing, AbstractDict} = nothing,
                     timeout::Real = 20.0,
                     may_fail::Bool = false)::Vector{Dict{String, Any}}
    k = RevivalKernel(ctx.ws, ctx.state; timeout = timeout, env = env)
    results = Dict{String, Any}[]
    try
        for c in codes
            push!(results, turn!(k, c))
        end
    finally
        close!(k)
    end
    if !may_fail
        for r in results
            @test r["success"] === true
        end
    end
    return results
end

function revive(ctx::RevivalCtx, code::AbstractString = "nothing";
                env::Union{Nothing, AbstractDict} = nothing)::Tuple{String, Dict{String, Any}}
    k = RevivalKernel(ctx.ws, ctx.state; env = env)
    try
        r = turn!(k, code)
        return (String(r["output"]), r)
    finally
        close!(k)
    end
end

read_manifest(ctx::RevivalCtx)::Dict{String, Any} =
    Json.parse(read(joinpath(ctx.state, "manifest.json"), String))

write_manifest(ctx::RevivalCtx, m::AbstractDict) =
    write(joinpath(ctx.state, "manifest.json"), Json.stringify(m))

const CASES = Tuple{String, Function}[
    ("RevivalTest.test_MT016_dynamic_include_and_five_dependents", function ()
        with_revival_ctx() do ctx
            write(joinpath(ctx.ws, "foundation.jl"), "module Foundation; export Token; struct Token; n::Int; end; end\n")
            defs = join(["function dependent$(i)(x::Foundation.Token); x.n+$(i); end" for i in 0:4], "; ")
            run_session(ctx, "path_=\"foundation.jl\"; include(path_); using .Foundation; " * defs)
            out, r = revive(ctx, "([dependent0(Foundation.Token(7)), dependent4(Foundation.Token(7))], Palette.revival()[\"lost\"])")
            @test r["success"] === true
            @test r["data"][1] == Any[7, 11]
            @test isempty(r["data"][2])
        end
    end),

    ("RevivalTest.test_MT016_definition_graph_handles_restored_constants", function ()
        with_revival_ctx() do ctx
            run_session(ctx, "const N=2; struct ParametricData; x::NTuple{N,Int}; end; retained=ParametricData((1,2)); next_value(x::ParametricData)=x.x[2]")
            m = read_manifest(ctx)
            reverse!(m["definitions"])
            write_manifest(ctx, m)
            out, r = revive(ctx, "next_value(retained)")
            @test r["success"] === true
            @test r["data"] == 2
            @test !occursin("not revived", out)
        end
    end),

    ("RevivalTest.test_MT026_dynamic_include_result_and_scoped_block", function ()
        with_revival_ctx() do ctx
            write(joinpath(ctx.ws, "value.jl"), "81")
            run_session(ctx,
                "path=\"value.jl\"; result=include(path); unrelated=42",
                "begin local x=3; scoped_value=x+1; end")
            write(joinpath(ctx.ws, "value.jl"), "82")
            _, r = revive(ctx, "(result, unrelated, scoped_value, Palette.provenance(:result)[\"freshness\"], Palette.provenance(:unrelated)[\"freshness\"])")
            @test r["data"] == Any[81, 42, 4, "source_files_changed", "no_observed_staleness"]
        end
    end),

    ("RevivalTest.test_MT017_world_identity_after_revival", function ()
        with_revival_ctx() do ctx
            run_session(ctx, "mt003_marker=[1,2,3]")
            _, r = revive(ctx, "((@__MODULE__) === Main, isdefined(Main,:mt003_marker), :mt003_marker in names(Main; all=true), getglobal(Main,:mt003_marker) === mt003_marker)")
            @test r["success"] === true
            @test r["data"] == Any[true, true, true, true]
        end
    end),

    ("RevivalTest.test_MT024_MT026_source_digest_and_precise_dependents", function ()
        with_revival_ctx() do ctx
            source = joinpath(ctx.ws, "source.jl")
            stamp_ref = joinpath(ctx.ws, ".stamp_ref")
            write(source, "source_value=101\n")
            run_session(ctx, "include(\"source.jl\"); derived_value=source_value+1; unrelated_integer=9; unrelated_string=\"independent\"")
            run(`touch -r $source $stamp_ref`)
            write(source, "source_value=202\n")
            run(`touch -r $stamp_ref $source`)
            rm(stamp_ref; force = true)
            _, r = revive(ctx, "[Palette.provenance(n)[\"freshness\"] for n in (:source_value,:derived_value,:unrelated_integer,:unrelated_string)]")
            @test r["success"] === true
            @test r["data"] == Any["source_files_changed", "source_files_changed", "no_observed_staleness", "no_observed_staleness"]
            run_session(ctx, "include(\"source.jl\"); derived_value=source_value+1")
            _, r = revive(ctx, "Palette.provenance(:derived_value)[\"freshness\"]")
            @test r["data"] == "no_observed_staleness"
        end
    end),

    ("RevivalTest.test_MT028_tracked_artifact_authority_advances", function ()
        with_revival_ctx() do ctx
            artifact = joinpath(ctx.ws, "artifact.txt")
            authority = joinpath(ctx.ws, "authority.json")
            write(artifact, "A")
            write(authority, Json.stringify(Dict("generation" => "A", "commit" => "commit-A", "digest" => bytes2hex(sha256("A")))))
            run_session(ctx, "artifact=Palette.read_artifact(\"artifact.txt\"; authority_path=\"authority.json\"); derived_artifact=artifact.content*\"-derived\"; unrelated=42")
            write(artifact, "B")
            write(authority, Json.stringify(Dict("generation" => "B", "commit" => "commit-B", "digest" => bytes2hex(sha256("B")))))
            _, r = revive(ctx, "(derived_artifact,Palette.provenance(:derived_artifact)[\"freshness\"],Palette.provenance(:unrelated)[\"freshness\"])")
            @test r["success"] === true
            @test r["data"] == Any["A-derived", "artifact_superseded", "no_observed_staleness"]
        end
    end),

    # --- what should come back ------------------------------------------

    ("RevivalTest.test_parse_rejected_definitions_are_not_replayed", function ()
        with_revival_ctx() do ctx
            results = run_session(ctx, "guard() = 1", "guard() = 2\nfunction incomplete("; may_fail = true)
            @test [r["success"] for r in results] == Bool[true, false]
            out, result = revive(ctx, "guard()")
            @test result["data"] == 1
            @test occursin("guard (function, call 1)", section(out, "rebuilt from source"))
        end
    end),

    ("RevivalTest.test_plain_data_and_containers_are_restored_exactly", function ()
        with_revival_ctx() do ctx
            run_session(ctx,
                "n = 42; x = 1.5; s = \"héllo\"; sym = :k; c = 'z'; nothing_ = nothing; m = missing; " *
                "bg = big(2)^100; v = [1, 2, 3]; mat = rand(3, 3); d = Dict(\"a\" => [1, 2], \"b\" => Dict(:c => 3)); " *
                "st = Set([1, 2]); tup = (1, \"two\", 3.0); nt = (a = 1, b = [2]); rng = collect(1:5); sub = SubString(\"hello\", 1, 3)")
            out, r = revive(ctx,
                "(n, x, s, sym, c, nothing_ === nothing, ismissing(m), bg == big(2)^100, v, size(mat), " *
                "d[\"b\"][:c], st == Set([1, 2]), tup, nt.b, rng, sub)")
            @test r["success"] === true
            @test occursin("end of call 1", out)
            exact = section(out, "restored exactly")
            for name in ("n", "x", "s", "sym", "d", "st", "tup", "nt", "bg", "mat", "sub")
                @test occursin("$(name) (", exact)
            end
            @test startswith(String(r["display"]), "(42, 1.5, \"héllo\", :k, 'z', true, true, true, [1, 2, 3], (3, 3), 3, true, (1, \"two\", 3.0), [2], [1, 2, 3, 4, 5], \"hel\")")
            @test !occursin("not revived", out)
        end
    end),

    ("RevivalTest.test_dataframes_and_parsed_structures", function ()
        _require_project_dep("DataFrames")
        with_revival_ctx() do ctx
            run_session(ctx,
                "using DataFrames; df = DataFrame(a = 1:3, b = [\"x\", \"y\", \"z\"]); " *
                "ex = Meta.parse(\"f(x) = x + 1\"); tree = Meta.parseall(\"a = 1\\nb = a + 2\")")
            out, r = revive(ctx, "(size(df), df.b, ex.head, length(tree.args), eval(Meta.parse(\"1 + 2\")))")
            @test r["success"] === true
            @test r["data"] == Any[Any[3, 2], Any["x", "y", "z"], "=", 4, 3]
            @test occursin("df (DataFrames.DataFrame, call 1)", section(out, "restored exactly"))
        end
    end),

    ("RevivalTest.test_shared_references_stay_shared_and_cycles_survive", function ()
        with_revival_ctx() do ctx
            run_session(ctx,
                "mutable struct Node; name::String; next::Union{Nothing, Node}; end\n" *
                "a = Node(\"a\", nothing); b = Node(\"b\", a); a.next = b; ring = [a, b]\n" *
                "v = [1, 2]; p = (v, v); w = v; holder = Dict(:v => v)")
            _, r = revive(ctx,
                "(p[1] === p[2] === w === holder[:v], ring[1].next === ring[2], a.next.next === a, " *
                "ring[1] === a)")
            @test r["success"] === true
            @test r["data"] == Any[true, true, true, true]
        end
    end),

    ("RevivalTest.test_functions_methods_types_and_macros_are_rebuilt_from_source", function ()
        with_revival_ctx() do ctx
            run_session(ctx,
                "abstract type Shape end\n" *
                "struct Circle <: Shape; r::Float64; end\n" *
                "Base.@kwdef struct Opts; n::Int = 3; end\n" *
                "\"doc for area\"\narea(c::Circle) = pi * c.r^2\n" *
                "area(x::Number) = x\n" *
                "function scale(s::Shape, k); Circle(s.r * k); end\n" *
                "macro twice(ex) :(\$(esc(ex)) * 2) end\n" *
                "@enum Color red green\n" *
                "Base.show(io::IO, c::Circle) = print(io, \"Circle(\", c.r, \")\")\n" *
                "const LIMIT = 10\n" *
                "c = Circle(2.0)")
            out, r = revive(ctx,
                "(area(c), area(3), repr(scale(c, 2)), @twice(4), Opts().n, Int(green), LIMIT, " *
                "string(@doc area), c isa Shape)")
            @test r["success"] === true
            @test isapprox(Float64(r["data"][1]), 3.14159265 * 4; atol = 1e-5)
            @test r["data"][2:7] == Any[3, "Circle(4.0)", 8, 3, 1, 10]
            @test occursin("doc for area", String(r["data"][8]))
            @test r["data"][9] === true
            rebuilt = section(out, "rebuilt from source")
            for name in ("Circle (type", "Shape (type", "area (function", "scale (function", "Opts (type", "Color (type")
                @test occursin(name, rebuilt)
            end
            @test occursin("c (Circle, call 1)", section(out, "restored exactly"))
            @test occursin("LIMIT (Int64, call 1)", section(out, "restored exactly"))
            # Definitions are never serialized.
            blobs = UInt8[]
            for name in readdir(ctx.state)
                if startswith(name, "data-") && endswith(name, ".jls")
                    append!(blobs, read(joinpath(ctx.state, name)))
                end
            end
            @test findfirst(Vector{UInt8}(codeunits("area")), blobs) === nothing
        end
    end),

    ("RevivalTest.test_packages_load_path_env_and_cwd_come_back", function ()
        with_revival_ctx() do ctx
            pkg = joinpath(ctx.ws, "Wp", "src")
            mkpath(pkg)
            write(joinpath(ctx.ws, "Wp", "Project.toml"), "name = \"Wp\"\nuuid = \"0f5c2a5e-9a44-4c3b-8f2e-6c1d8e7b9a03\"\n")
            write(joinpath(pkg, "Wp.jl"), "module Wp\nf() = 7\nend\n")
            run_session(ctx,
                "pushfirst!(LOAD_PATH, joinpath(pwd(), \"Wp\")); using Wp; using Statistics: median; import JSON; " *
                "ENV[\"MY_SETTING\"] = \"on\"; mkdir(\"sub\"); cd(\"sub\"); r = median([1, 2, 3])")
            _, r = revive(ctx, "(Wp.f(), median([4, 5, 6]), JSON.json([1]), ENV[\"MY_SETTING\"], basename(pwd()), r)")
            @test r["success"] === true
            @test r["data"] == Any[7, 5.0, "[1]", "on", "sub", 2.0]
        end
    end),

    ("RevivalTest.test_legacy_snapshot_retains_current_managed_package_environment", function ()
        with_revival_ctx() do ctx
            store = mktempdir(; prefix = "palette-revival-packages-")
            try
                env = Dict("PALETTE_PACKAGE_DEPOT" => store)
                package_environment = joinpath(store, "environment")
                run_session(ctx, "retained_before_provisioning=42"; env = env)
                manifest = read_manifest(ctx)
                manifest["load_path"] = [p for p in manifest["load_path"] if p != package_environment]
                manifest["env"]["PALETTE_PACKAGE_ENVIRONMENT"] = ctx.ws
                write_manifest(ctx, manifest)
                code = "(retained_before_provisioning, " * Json.stringify(package_environment) * " in LOAD_PATH, " *
                       "ENV[\"PALETTE_PACKAGE_ENVIRONMENT\"] == " * Json.stringify(package_environment) * ", Palette.revival()[\"lost\"])"
                _, result = revive(ctx, code; env = env)
                @test result["success"] === true
                @test result["data"] == Any[42, true, true, Any[]]
            finally
                rm(store; recursive = true, force = true)
            end
        end
    end),

    ("RevivalTest.test_a_project_the_new_kernel_cannot_see_is_not_restored", function ()
        with_revival_ctx() do ctx
            # A generation switch: the saved project was the old generation's checkout,
            # which the new kernel's sandbox does not mount.
            gone = joinpath(dirname(ctx.state), "palette-retired-generation")
            run_session(ctx, "v = [1, 2]")
            own = run_session(ctx, "Base.active_project()")[1]["data"]
            m = read_manifest(ctx)
            m["active_project"] = gone * "/Project.toml"
            m["load_path"] = vcat(Any["@", gone], m["load_path"])
            write_manifest(ctx, m)
            k = RevivalKernel(ctx.ws, ctx.state)
            try
                r = turn!(k, "(Base.active_project(), " * Json.stringify(gone) * " in LOAD_PATH)")
                @test r["success"] === true
                @test r["data"] == Any[own, false]
                @test occursin("is not visible to this kernel", String(r["output"]))
                @test turn!(k, "w = 3")["success"] === true
            finally
                close!(k)
            end
            @test read_manifest(ctx)["call"] == 4  # both turns after the revival were saved
        end
    end),

    ("RevivalTest.test_a_removed_active_project_does_not_stop_the_snapshot", function ()
        with_revival_ctx() do ctx
            run_session(ctx,
                "mkdir(\"p\"); write(\"p/Project.toml\", \"\"); Base.ACTIVE_PROJECT[] = abspath(\"p/Project.toml\"); " *
                "rm(\"p\"; recursive=true); x = 1")
            @test read_manifest(ctx)["call"] == 1
            @test read_manifest(ctx)["environment"]["manifest"] == ""
        end
    end),

    # --- what must be marked, not restored silently --------------------

    ("RevivalTest.test_value_computed_from_a_file_that_changed_is_marked_stale", function ()
        _require_project_dep("CSV", "DataFrames")
        with_revival_ctx() do ctx
            write(joinpath(ctx.ws, "data.csv"), "a\n1\n2\n")
            # Staleness is tracked per call: a value set by the call that read the
            # file counts as computed from it. `unrelated` comes from its own call.
            run_session(ctx, "using CSV, DataFrames; d = CSV.read(\"data.csv\", DataFrame); total = sum(d.a)", "unrelated = 5")
            m = read_manifest(ctx)
            idx = findfirst(b -> b["name"] == "total", m["bindings"])
            @test idx !== nothing
            original = m["bindings"][idx]["origin"]
            write(joinpath(ctx.ws, "data.csv"), "a\n10\n20\n")
            out, r = revive(ctx, "(value=total,provenance=Palette.provenance(:total))")
            @test r["success"] === true
            provenance = r["data"]["provenance"]
            @test provenance["source_digest"] == original["source_digest"]
            @test length(String(provenance["source_digest"])) == 64
            @test provenance["origin_epoch"] == original["epoch"]
            @test provenance["epoch"] != provenance["origin_epoch"]
            @test provenance["freshness"] == "source_files_changed"
            stale = section(out, "restored but stale (a file it was computed from changed)")
            @test occursin("d (DataFrames.DataFrame, call 1): data.csv changed since", stale)
            @test occursin("total (Int64, call 1): data.csv changed since", stale)
            @test occursin("unrelated (", section(out, "restored exactly"))
            @test !occursin("total (", section(out, "restored exactly"))
        end
    end),

    ("RevivalTest.test_definitions_from_a_changed_include_are_not_called_the_same", function ()
        with_revival_ctx() do ctx
            write(joinpath(ctx.ws, "lib.jl"), "helper(x) = 10x\nstruct Box; v::Int; end\nmodule Nested; struct B; v::Int; end; end\n")
            run_session(ctx, "include(\"lib.jl\"); b = Box(1); nested_box=Nested.B(1)")
            @test haskey(read_manifest(ctx)["type_fingerprints"], "Nested.B")
            write(joinpath(ctx.ws, "lib.jl"), "helper(x) = 20x\nstruct Box; v::Float64; end\nmodule Nested; struct B; v::Float64; end; end\n")
            out, r = revive(ctx, "(helper(1), @isdefined(b), @isdefined(nested_box))")
            @test !occursin("helper (", section(out, "rebuilt from source"))
            @test occursin("helper (function, call 1): rebuilt from a file that changed since", section(out, "not the same as before"))
            @test occursin("Box (type, call 1): rebuilt, but its methods or fields differ", section(out, "not the same as before"))
            # A Box saved with an Int field is not poured into a Box with a Float64 field.
            @test occursin("b (Box, call 1): type Box is defined differently now", section(out, "not revived"))
            @test occursin("type Nested.B is defined differently now", section(out, "not revived"))
            @test r["data"] == Any[20, false, false]
        end
    end),

    ("RevivalTest.test_a_value_of_a_replaced_struct_definition_is_not_revived", function ()
        with_revival_ctx() do ctx
            run_session(ctx,
                "struct P; x::Int; end\nold = P(1); " *
                "module Nested; struct R; x::Int; end; behavior(r::R)=r.x+1; end; " *
                "nested_old=Nested.R(1); nested_type=Nested.R",
                "struct P; x::Int; y::Int; end\nnew = P(1, 2); " *
                "module Nested; struct R; x::Int; end; behavior(r::R)=r.x+100; end; nested_new=Nested.R(2)")
            out, r = revive(ctx,
                "(@isdefined(old), new.y, @isdefined(nested_old), @isdefined(nested_type), " *
                "Nested.behavior(nested_new), Palette.provenance(:nested_new))")
            @test occursin("old (P, an earlier definition, call 1): its type P is an earlier definition", section(out, "not revived"))
            @test occursin("new (P, call 2)", section(out, "restored exactly"))
            @test occursin("nested_old (", section(out, "not revived"))
            @test occursin("nested_type (", section(out, "not revived"))
            @test occursin("nested_new (", section(out, "restored exactly"))
            @test r["data"] isa Vector
            @test r["data"][1:5] == Any[false, 2, false, false, 102]
            @test r["data"][6]["definition_at_observation"] isa AbstractDict
        end
    end),

    ("RevivalTest.test_a_method_the_failed_call_never_reached_is_reported_different", function ()
        with_revival_ctx() do ctx
            run_session(ctx, "h(x) = 1\nerror(\"stop\")\nh(x::Int) = 2", "1"; may_fail = true)
            out, _ = revive(ctx, "length(methods(h))")
            @test occursin("h (function, call 1): rebuilt, but its methods or fields differ", section(out, "not the same as before"))
        end
    end),

    ("RevivalTest.test_data_referring_to_a_changed_definition_is_not_called_exact", function ()
        with_revival_ctx() do ctx
            write(joinpath(ctx.ws, "lib.jl"), "helper(x) = 10x\n")
            run_session(ctx, "include(\"lib.jl\"); ops = [helper, sin]", "y = 1")
            write(joinpath(ctx.ws, "lib.jl"), "helper(x) = 20x\n")
            out, _ = revive(ctx, "ops[1](1)")
            @test occursin("ops (Vector{Function}, call 1): restored, but it refers to helper, which is not the same as before",
                           section(out, "not the same as before"))
            @test !occursin("ops (", section(out, "restored exactly"))
            @test occursin("y (Int64, call 2)", section(out, "restored exactly"))
        end
    end),

    ("RevivalTest.test_changed_workspace_package_is_not_called_rebuilt", function ()
        with_revival_ctx() do ctx
            pkg = joinpath(ctx.ws, "Wq", "src")
            mkpath(pkg)
            write(joinpath(ctx.ws, "Wq", "Project.toml"), "name = \"Wq\"\nuuid = \"0f5c2a5e-9a44-4c3b-8f2e-6c1d8e7b9a04\"\n")
            write(joinpath(pkg, "Wq.jl"), "module Wq\nf() = 1\nend\n")
            run_session(ctx, "pushfirst!(LOAD_PATH, joinpath(pwd(), \"Wq\")); using Wq; v = Wq.f()")
            write(joinpath(pkg, "Wq.jl"), "module Wq\nf() = 2\nend\n")
            out, r = revive(ctx, "Wq.f()")
            @test occursin("Wq (workspace package): loaded again from sources that changed since", section(out, "not the same as before"))
            @test r["data"] == 2
        end
    end),

    ("RevivalTest.test_workspace_numeric_type_layout_is_checked_before_restore", function ()
        with_revival_ctx() do ctx
            pkg = joinpath(ctx.ws, "NumericDesk", "src")
            mkpath(pkg)
            write(joinpath(ctx.ws, "NumericDesk", "Project.toml"),
                  "name = \"NumericDesk\"\nuuid = \"9c12dbf5-d18f-43b2-95bb-c00840bb6f60\"\n")
            source = joinpath(pkg, "NumericDesk.jl")
            write(source, "module NumericDesk\nstruct N <: Number; value::Int; end\nf(n::N)=n.value+1\nend\n")
            run_session(ctx,
                "pushfirst!(LOAD_PATH, joinpath(pwd(), \"NumericDesk\")); using NumericDesk; " *
                "retained=NumericDesk.N(3); callback=NumericDesk.f; nothing")
            write(source, replace(read(source, String), "n.value+1" => "n.value+2"))
            out, r = revive(ctx, "(callback(retained), retained.value)")
            @test r["data"] == Any[5, 3]
            @test occursin("retained (", section(out, "not the same as before"))
            @test occursin("callback (", section(out, "not the same as before"))
            @test !occursin("retained (", section(out, "restored exactly"))
            write(source, "module NumericDesk\nstruct N <: Number; value::Float64; extra::Int; end\nf(n::N)=n.value\nend\n")
            out, r = revive(ctx, "@isdefined(retained)")
            @test r["data"] === false
            @test occursin("retained (", section(out, "not revived"))
            @test occursin("type @workspace:NumericDesk.N is defined differently now", out)
        end
    end),

    ("RevivalTest.test_a_foreign_method_that_cannot_be_rebuilt_is_reported", function ()
        with_revival_ctx() do ctx
            run_session(ctx, "struct T1; x::Int; end\nBase.show(io::IO, t::T1) = print(io, \"T1:\", t.x)\nv = T1(1)")
            m = read_manifest(ctx)
            for e in m["definitions"]
                if occursin("Base.show", String(e["code"]))
                    e["code"] = replace(replace(String(e["code"]), "t.x" => "undefined_helper(t.x)"),
                                        "Base.show(io::IO" => "Base.show(io::IO, extra::UndefinedType")
                end
            end
            write_manifest(ctx, m)
            out, _ = revive(ctx, "1")
            @test occursin("`Base.show(", section(out, "not revived"))
            @test occursin("rebuilding it failed", section(out, "not revived"))
        end
    end),

    ("RevivalTest.test_the_report_does_not_claim_runtime_settings_came_back", function ()
        with_revival_ctx() do ctx
            run_session(ctx, "using Random; Random.seed!(1); a = 1")
            out, _ = revive(ctx, "a")
            @test occursin("Other runtime state starts fresh: random number streams", out)
        end
    end),

    # --- what cannot come back -------------------------------------------

    ("RevivalTest.test_runtime_objects_are_lost_with_their_recipe", function ()
        with_revival_ctx() do ctx
            run_session(ctx,
                "t = @async sleep(1000); ch = Channel{Int}(1); lk = ReentrantLock(); io = open(\"f.txt\", \"w\"); " *
                "p = run(`sleep 1000`; wait=false); ptr = pointer([1]); " *
                "buf = IOBuffer(\"abc\"); cmd = `ls -l`\n" *
                "let; global letdef(x) = x; end")
            out, r = revive(ctx, "(@isdefined(t), @isdefined(ptr), String(take!(buf)), cmd)")
            lost = section(out, "not revived")
            checks = (
                ("t", "a Task cannot be revived"),
                ("ch", "a Channel"),
                ("lk", "a ReentrantLock"),
                ("io", "an open IOStream"),
                ("p", "a Process"),
                ("ptr", "it holds a pointer"),
                ("letdef", "not defined by top-level code"),
            )
            for (name, why) in checks
                re = Regex("(^|; )$(name) \\([^)]*\\): [^;]*\\Q$(why)\\E")
                @test occursin(re, lost)
            end
            @test occursin("it came from `t = ", lost)
            @test r["display"] == "(false, false, \"abc\", `ls -l`)"
        end
    end),

    ("RevivalTest.test_closures_come_back_with_their_captured_state", function ()
        with_revival_ctx() do ctx
            run_session(ctx,
                "helper(x) = 10x\n" *
                "make_adder(n) = x -> x + n\n" *
                "add3 = make_adder(3); bare = x -> 2x; uses_helper = x -> helper(x) + 1\n" *
                "counter = let c = Ref(0); () -> (c[] += 1) end; counter(); counter()\n" *
                "boxed = let k = 0; () -> (k += 1) end; boxed()\n" *
                "shared = [1, 2]; pushes = y -> push!(shared, y)\n" *
                "holds = Dict(:f => add3, :g => [bare, counter]); in_tuple = (1, add3)\n" *
                "struct Wrap; f::Function; end; wrapped = Wrap(add3)\n" *
                "composed = add3 ∘ bare; fixed = Base.Fix1(+, 5)\n" *
                "task_holder = let t = @async sleep(1000); () -> t end\n" *
                "struct Old; a::Int; end; over_old = let o = Old(1); () -> o.a end\n" *
                "struct Old; a::Int; b::Int; end")
            out, r = revive(ctx,
                "(add3(1), bare(5), uses_helper(2), counter(), boxed(), (pushes(3); shared), " *
                "holds[:f] === add3, holds[:g][2] === counter, in_tuple[2](0), wrapped.f(1), composed(5), " *
                "fixed(1), @isdefined(task_holder), @isdefined(over_old))")
            @test r["success"] === true
            @test r["data"] == Any[4, 10, 21, 3, 2, Any[1, 2, 3], true, true, 3, 4, 13, 6, false, false]
            exact = section(out, "restored exactly")
            for name in ("add3", "bare", "uses_helper", "counter", "boxed", "pushes", "holds", "in_tuple", "wrapped", "composed")
                @test occursin("$(name) (", exact)
            end
            lost = section(out, "not revived")
            @test occursin(r"task_holder \([^)]*\): [^;]*a Task cannot be revived", lost)
            @test occursin(r"over_old \([^)]*\): [^;]*earlier definition", lost)
        end
    end),

    ("RevivalTest.test_a_large_report_puts_what_needs_attention_first_and_stays_short", function ()
        with_revival_ctx() do ctx
            # In the 12h run the report reached 23 KB with 170 bindings; the model
            # sees a long result cut in the middle.
            run_session(ctx,
                "for i in 1:400; @eval \$(Symbol(:binding_with_a_long_name_, i)) = [\$i, \$i]; end; " *
                "t = @async sleep(1000); f(x) = x")
            out, r = revive(ctx, "1")
            @test r["success"] === true
            lines = [l for l in split(out, '\n') if startswith(l, "  ")]
            headings = ("  not revived", "  rebuilt from source", "  restored exactly")
            order = [findfirst(l -> startswith(l, h), lines) for h in headings]
            @test all(!isnothing, order)
            @test order == sort(order)
            exact = lines[findfirst(l -> startswith(l, "  restored exactly"), lines)]
            @test length(exact) < 1600
            @test occursin("restored exactly (400):", exact)
            @test occursin("more (varinfo() lists every binding)", exact)
            @test occursin("t (Task", out)
            @test length(out) < 3000
        end
    end),

    ("RevivalTest.test_a_request_does_not_wait_for_a_slow_snapshot_until_it_is_five_calls_old", function ()
        with_revival_ctx() do ctx
            # In the 12h run a 98 MB state took 25 s to save after every call, and
            # the next call waited for it: the check for a waiting request never
            # saw one, because the stream does not read ahead.
            k = RevivalKernel(ctx.ws, ctx.state; timeout = 120.0)
            first_m = Dict{String, Any}()
            waited = 0.0
            saved_meanwhile = 0
            m = Dict{String, Any}()
            try
                # Delay serialization itself; data volume is machine-speed dependent.
                @test turn!(k,
                    "using Serialization; struct SlowState; value::Int; end; " *
                    "function Serialization.serialize(s::Serialization.AbstractSerializer, x::SlowState); " *
                    "sleep(0.1); invoke(Serialization.serialize, Tuple{Serialization.AbstractSerializer,Any}, s, x); end; " *
                    "for i in 1:40; @eval \$(Symbol(:b, i)) = SlowState(\$i); end")["success"] === true
                deadline = time() + 60.0   # the first snapshot (call >= 1) always completes, and is timed
                while (!isfile(joinpath(ctx.state, "manifest.json")) || Int(get(read_manifest(ctx), "call", 0)) < 1) && time() < deadline
                    # test-policy: allow wall-clock-sleep -- polling manifest file ported from test_revival.py
                    sleep(0.5)
                end
                first_m = read_manifest(ctx)
                @test Float64(first_m["seconds"]) > 2.0
                turn!(k, "x = 1")
                started = time()
                @test turn!(k, "1 + 1")["success"] === true
                waited = time() - started
                for _ in 1:6
                    @test turn!(k, "1 + 1")["success"] === true
                end
                saved_meanwhile = Int(read_manifest(ctx)["call"])
                deadline = time() + 60.0
                while Int(read_manifest(ctx)["call"]) != 9 && time() < deadline
                    # test-policy: allow wall-clock-sleep -- polling manifest call number ported from test_revival.py
                    sleep(0.05)
                end
                m = read_manifest(ctx)
            finally
                close!(k)
            end
            @test waited < 0.6 * Float64(first_m["seconds"])
            @test saved_meanwhile >= 6
            @test Int(m["call"]) == 9
        end
    end),

    ("RevivalTest.test_calls_completed_after_the_saved_state_are_named", function ()
        with_revival_ctx() do ctx
            # A slow snapshot can give way and fall up to four calls behind; a
            # revival must not let the model believe those calls' work survived.
            run_session(ctx, "a = 1", "b = 2")
            @test read(joinpath(ctx.state, "last_call"), String) == "2"
            write(joinpath(ctx.state, "last_call"), "5")   # calls 3-5 completed, none saved
            out, r = revive(ctx, "(a, b)")
            @test r["data"] == Any[1, 2]
            @test occursin("Calls 3–5 completed after this state was saved", out)
            @test r["call"] == 6
            run_session(ctx, "c = 3")
            out, _ = revive(ctx, "c")
            @test !occursin("completed after this state was saved", out)
        end
    end),

    ("RevivalTest.test_a_quick_snapshot_never_gives_way", function ()
        with_revival_ctx() do ctx
            # Revival's promise for an ordinary session: the state of the last
            # completed call, even when the next call arrives at once and kills
            # the kernel.
            k = RevivalKernel(ctx.ws, ctx.state; timeout = 4.0)
            try
                turn!(k, "v = [1, 2, 3]")
                turn!(k, "v[1] = 7; w = 2")
                turn!(k, "while true; end")
            finally
                close!(k)
            end
            out, r = revive(ctx, "(v, w)")
            @test r["data"] == Any[Any[7, 2, 3], 2]
            @test occursin("end of call 2", out)
        end
    end),

    ("RevivalTest.test_background_processes_that_stopped_with_the_kernel_are_named", function ()
        with_revival_ctx() do ctx
            # A server started in the background died with the kernel, and the
            # model went on as if it were still up.
            run_session(ctx, "srv = run(`sleep 300`; wait=false); x = 1")
            out, r = revive(ctx, "x")
            @test r["data"] == 1
            @test occursin("Background processes stopped with the previous kernel: `sleep 300`", out)
        end
    end),

    ("RevivalTest.test_an_included_module_comes_back_and_a_failed_using_is_not_a_loss", function ()
        with_revival_ctx() do ctx
            # The 12h run: `using JSON5Lite` failed (not a registered package),
            # then `include`d the package's module file. Revival replayed the
            # failed `using`, reported it lost, and never rebuilt the module.
            pkg = joinpath(ctx.ws, "json5", "src")
            mkpath(pkg)
            write(joinpath(pkg, "JSON5Lite.jl"), "module JSON5Lite\nparse(s) = length(s)\nend\n")
            # One kernel: a failed call leaves no snapshot, the next success does.
            results = run_session(ctx,
                "using JSON5Lite",
                "before_error(x) = x + 1; using NoSuchPackage",
                "struct T2; x::Int; end",
                "Base.show(io::IO, t::T2) = print(io, \"T2!\"); error(\"after the method\")",
                "include(\"json5/src/JSON5Lite.jl\"); n = JSON5Lite.parse(\"abc\")";
                may_fail = true)
            @test [r["success"] for r in results] == Bool[false, false, true, false, true]
            out, r = revive(ctx, "(JSON5Lite.parse(\"ab\"), before_error(1), n, repr(T2(1)))")
            @test r["success"] === true
            @test r["data"] == Any[2, 2, 3, "T2!"]
            @test occursin("JSON5Lite (module", section(out, "rebuilt from source"))
            @test occursin("before_error (", section(out, "rebuilt from source"))
            @test !occursin("using JSON5Lite", out)
            @test !occursin("NoSuchPackage", out)
        end
    end),

    ("RevivalTest.test_regexes_and_matches_are_restored", function ()
        with_revival_ctx() do ctx
            # In the 12h run a log-parsing regex was lost at every kernel death.
            run_session(ctx,
                "LINE_RE = r\"^(?<user>\\w+) (\\d+)\$\"im; m = match(LINE_RE, \"Ann 42\"); " *
                "rules = Dict(:ip => r\"\\d+\\.\\d+\", :word => r\"\\w+\"); bad = match(r\"x\", \"y\")")
            out, r = revive(ctx,
                "(match(LINE_RE, \"BOB 7\")[:user], m[:user], m[2], match(rules[:ip], \"at 10.2\").match, " *
                "LINE_RE == r\"^(?<user>\\w+) (\\d+)\$\"im, bad === nothing)")
            @test r["success"] === true
            @test r["data"] == Any["BOB", "Ann", "42", "10.2", true, true]
            exact = section(out, "restored exactly")
            for name in ("LINE_RE", "m", "rules")
                @test occursin("$(name) (", exact)
            end
        end
    end),

    ("RevivalTest.test_a_const_from_an_included_file_stays_const", function ()
        with_revival_ctx() do ctx
            # Found in the Time Machine demo: the revived const came back as a plain
            # global, so including its file again failed to declare it const.
            write(joinpath(ctx.ws, "consts.jl"), "const PATTERN = r\"^p50 (\\d+)\$\"\nscale(x) = 2x\n")
            run_session(ctx, "include(\"consts.jl\"); n = scale(parse(Int, match(PATTERN, \"p50 21\")[1]))")
            _, r = revive(ctx, "include(\"consts.jl\"); (isconst(@__MODULE__, :PATTERN), n, match(PATTERN, \"p50 3\")[1])")
            @test r["success"] === true
            @test r["data"] == Any[true, 42, "3"]
        end
    end),

    ("RevivalTest.test_a_revived_closure_runs_the_code_it_was_made_with", function ()
        with_revival_ctx() do ctx
            # make_adder is redefined after add3 was made. The rebuilt make_adder
            # makes closures of the same generated name; add3 must not become one.
            run_session(ctx,
                "make_adder(n) = x -> x + n; add3 = make_adder(3)",
                "make_adder(n) = x -> x * n; times3 = make_adder(3)")
            out, r = revive(ctx, "(add3(10), times3(10), make_adder(2)(10))")
            @test r["success"] === true
            @test r["data"] == Any[13, 30, 20]
            @test occursin("add3 (", section(out, "restored exactly"))
            # A lambda that is data is not rebuilt; a const one is, first, and in a
            # new kernel it takes the generated name the data lambda had.
            run_session(ctx, "bare = x -> 2x", "const K = x -> x + 100")
            _, r = revive(ctx, "(bare(5), K(5))")
            @test r["success"] === true
            @test r["data"] == Any[10, 105]
        end
    end),

    ("RevivalTest.test_package_object_holding_a_c_pointer_is_not_revived", function ()
        _require_project_dep("EzXML")
        with_revival_ctx() do ctx
            run_session(ctx, "using EzXML; doc = parsexml(\"<a><b/></a>\"); names_ = [nodename(n) for n in eachelement(root(doc))]")
            out, r = revive(ctx, "names_")
            @test occursin("doc (", section(out, "not revived"))
            @test occursin("pointer", section(out, "not revived"))
            @test r["data"] == Any["b"]
        end
    end),

    # --- kernel death, restart, environment changes, damage, limits ----

    ("RevivalTest.test_kernel_death_mid_call_revives_the_last_completed_call", function ()
        with_revival_ctx() do ctx
            k = RevivalKernel(ctx.ws, ctx.state; timeout = 4.0)
            try
                turn!(k, "v = [1, 2, 3]; count_ = 1")
                r = turn!(k, "v[1] = 100; count_ = 2; s = 0; while true; s += 1; end")
                @test (get(r, "session_dead", false) === true) || (get(r, "kernel_exit", false) === true) || (get(r, "success", true) === false)
                # With a state directory the next kernel revives, so the kill must not say everything is gone.
                @test occursin("revives what it can of the last saved state", String(r["error"]))
                @test !occursin("Every binding is gone", String(r["error"]))
            finally
                close!(k)
            end
            out, r = revive(ctx, "(v, count_, @isdefined(s))")
            @test occursin("end of call 1", out)
            @test occursin("Call 2 was running when the kernel stopped", out)
            @test occursin("(it assigns count_, s)", out)
            @test r["data"] == Any[Any[1, 2, 3], 1, false]
            @test r["call"] == 3
        end
    end),

    ("RevivalTest.test_normal_restart_continues_call_numbers_and_revives_again", function ()
        with_revival_ctx() do ctx
            run_session(ctx, "a = 1", "b = 2")
            out, r = revive(ctx, "c = 3")
            @test occursin("end of call 2", out)
            @test get(r, "call", nothing) == 3
            out, r = revive(ctx, "(a, b, c)")
            @test occursin("end of call 3", out)
            @test occursin("c (Int64, call 3)", section(out, "restored exactly"))
            @test r["data"] == Any[1, 2, 3]
        end
    end),

    ("RevivalTest.test_a_different_julia_or_package_environment_restores_no_data", function ()
        with_revival_ctx() do ctx
            run_session(ctx, "f(x) = x + 1; v = [1, 2]")
            m = read_manifest(ctx)
            m["environment"]["julia"] = "1.11.0"
            write_manifest(ctx, m)
            out, r = revive(ctx, "(f(1), @isdefined(v))")
            @test occursin("its data could not be restored because it was saved by Julia 1.11.0", out)
            @test occursin("f (function, call 1)", section(out, "rebuilt from source"))
            @test occursin("v (Vector{Int64}, call 1): it was saved by Julia 1.11.0", section(out, "not revived"))
            @test r["data"] == Any[2, false]
            m["environment"]["julia"] = read_manifest(ctx)["environment"]["julia"]
            m["environment"]["manifest"] = repeat("0", 64)
            run_session(ctx, "v = [1, 2]")
            m2 = read_manifest(ctx)
            m2["environment"]["manifest"] = repeat("0", 64)
            write_manifest(ctx, m2)
            out, r = revive(ctx, "@isdefined(v)")
            @test occursin("the package environment changed since it was saved", out)
            @test r["data"] === false
        end
    end),

    ("RevivalTest.test_damaged_or_missing_data_loses_only_its_own_group", function ()
        with_revival_ctx() do ctx
            run_session(ctx, "a = [1, 2]; b = a; c = 3")
            m = read_manifest(ctx)
            gidx = findfirst(g -> "a" in g["names"], m["data"])
            @test gidx !== nothing
            group = m["data"][gidx]
            path = joinpath(ctx.state, String(group["file"]))
            raw = read(path)
            write(path, vcat(raw[1:end-3], Vector{UInt8}(codeunits("xyz"))))
            out, r = revive(ctx, "(@isdefined(a), @isdefined(b), c)")
            @test occursin("a (Vector{Int64}, call 1): its data file is damaged", section(out, "not revived"))
            @test occursin("b (Vector{Int64}, call 1): its data file is damaged", section(out, "not revived"))
            @test r["data"] == Any[false, false, 3]
            run_session(ctx, "a = [1, 2]; c = 3")
            for g in read_manifest(ctx)["data"]
                rm(joinpath(ctx.state, String(g["file"])))
            end
            out, r = revive(ctx, "@isdefined(c)")
            @test occursin("its data file is missing", out)
            @test r["data"] === false
        end
    end),

    ("RevivalTest.test_unreadable_manifest_revives_nothing_and_says_so", function ()
        with_revival_ctx() do ctx
            run_session(ctx, "a = 1")
            write(joinpath(ctx.state, "manifest.json"), "{\"format\": 1, \"call\": 1, \"bin")
            out, r = revive(ctx, "@isdefined(a)")
            @test occursin("its snapshot could not be read", out)
            @test occursin("Nothing was revived", out)
            @test r["data"] === false
        end
    end),

    ("RevivalTest.test_leftover_temporary_files_are_ignored", function ()
        with_revival_ctx() do ctx
            run_session(ctx, "a = 1")
            write(joinpath(ctx.state, "manifest.json.tmp"), "garbage")
            write(joinpath(ctx.state, "data-9-9-1.jls.tmp"), Vector{UInt8}(codeunits("garbage")))
            _, r = revive(ctx, "a")
            @test r["data"] == 1
        end
    end),

    ("RevivalTest.test_state_of_another_workspace_is_not_revived", function ()
        with_revival_ctx() do ctx
            run_session(ctx, "secret = 1")
            other = mktempdir(; prefix = "palette-revival-other-")
            try
                k = RevivalKernel(other, ctx.state)
                r = Dict{String, Any}()
                try
                    r = turn!(k, "@isdefined(secret)")
                finally
                    close!(k)
                end
                @test k.hello["revival"] === false
                @test occursin("Workspace mismatch", String(r["output"]))
                @test occursin("retired-workspace-mismatch-", String(r["output"]))
                @test r["data"] === false
                retired_dirs = [d for d in readdir(ctx.state) if startswith(d, "retired-workspace-mismatch-") && isdir(joinpath(ctx.state, d))]
                @test length(retired_dirs) == 1
                @test isfile(joinpath(ctx.state, retired_dirs[1], "manifest.json"))
            finally
                rm(other; recursive = true, force = true)
            end
        end
    end),

    ("RevivalTest.test_size_limits_skip_and_report", function ()
        with_revival_ctx() do ctx
            env = Dict(
                "PALETTE_STATE_MAX_BINDING_BYTES" => string(1_000_000),
                "PALETTE_STATE_MAX_BYTES" => string(1_500_000),
            )
            run_session(ctx, "huge = zeros(200_000); a = zeros(100_000); b = zeros(100_000); small = 1"; env = env)
            out, r = revive(ctx, "(@isdefined(huge), @isdefined(small))"; env = env)
            lost = section(out, "not revived")
            @test occursin("huge (Vector{Float64}, call 1): not saved: 1.526 MiB is over the 976.562 KiB limit per binding", lost)
            @test occursin(r"(a|b) \(Vector\{Float64\}, call 1\): not saved: the snapshot reached its 1.431 MiB limit", lost)
            @test r["data"] == Any[false, true]
        end
    end),
]

if abspath(PROGRAM_FILE) == @__FILE__
    exit(run_suite_cli("test_revival", CASES, ARGS))
end
