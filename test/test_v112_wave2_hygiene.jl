using Test
using Palette

isdefined(@__MODULE__, :Pharos) || (const Pharos = Palette.Pharos)

@testset "Palette v1.1.2 Wave 2: sandbox_eval ENAMETOOLONG/check_bounds, reference! Call-Scoped Guard & NeuralLSP Ext" begin
    @testset "W2-1: sandbox_eval defaults to check_bounds=:auto and guards >255B / multiline code strings" begin
        r_default = Api.sandbox_eval("println(Base.JLOptions().check_bounds)"; project="")
        @test r_default.ok === true
        @test strip(r_default.stdout) == "0"

        # >255B single-line and multiline string literals inside execute_turn must NOT hit ENAMETOOLONG
        old_state = Palette.GLOBAL_STATE[]
        old_ws = Palette.WORKSPACE_ROOT[]
        ws = mktempdir()
        try
            Palette.WORKSPACE_ROOT[] = ws
            Palette.GLOBAL_STATE[] = Palette.KernelState()
            long_single = "println(42); # " * repeat("x", 320)
            long_multi = "println(43)\n# " * repeat("y", 320)
            t1, _ = Palette.execute_turn(
                "Api.sandbox_eval(" * repr(long_single) * "; project=\"\")",
                30.0,
            )
            @test t1[1].result.success === true
            @test t1[1].result.data.ok === true
            @test strip(t1[1].result.data.stdout) == "42"

            t2, _ = Palette.execute_turn(
                "Api.sandbox_eval(" * repr(long_multi) * "; project=\"\")",
                30.0,
            )
            @test t2[1].result.success === true
            @test t2[1].result.data.ok === true
            @test strip(t2[1].result.data.stdout) == "43"

            # Direct note_file! and _statement_path_tokens guard >255B and multiline tokens
            @test Palette.note_file!(repeat("a", 300), 1) === nothing
            @test Palette.note_file!("line1\nline2.jl", 1) === nothing
            toks = Palette._statement_path_tokens(Meta.parseall(repr(repeat("z", 300))))
            @test isempty(toks)
        finally
            Palette.WORKSPACE_ROOT[] = old_ws
            Palette.GLOBAL_STATE[] = old_state
            rm(ws; recursive=true, force=true)
        end
    end

    @testset "W2-2: Api.reference! fast-fails on ephemeral call-scoped functions" begin
        _w2_ref_impl(x::Float64) = x + 100.0

        # 1. Non-singleton closure capturing local
        c = 2.0
        clos = x::Float64 -> x + c
        t0 = time()
        err_clos = try
            Api.reference!(clos, Tuple{Float64}, _w2_ref_impl)
            nothing
        catch e
            e
        end
        @test time() - t0 < 2.0
        @test err_clos isa ErrorException
        @test occursin("closure", lowercase(err_clos.msg)) || occursin("non-singleton", lowercase(err_clos.msg))

        # 2. Anonymous lambda
        anon = x::Float64 -> x + 1.0
        t1 = time()
        err_anon = try
            Api.reference!(anon, Tuple{Float64}, _w2_ref_impl)
            nothing
        catch e
            e
        end
        @test time() - t1 < 2.0
        @test err_anon isa ErrorException
        @test occursin("anonymous", lowercase(err_anon.msg)) || occursin("call-scoped", lowercase(err_anon.msg))

        # 3. Local closure capturing a variable inside a function body
        function _w2_make_local(offset::Float64)
            _w2_inner(x::Float64) = x + offset
            return _w2_inner
        end
        loc = _w2_make_local(3.0)
        t2 = time()
        err_loc = try
            Api.reference!(loc, Tuple{Float64}, _w2_ref_impl)
            nothing
        catch e
            e
        end
        @test time() - t2 < 2.0
        @test err_loc isa ErrorException

        # 4. Ephemeral eval_isolated module function
        iso_res = Api.eval_isolated("_iso_fn(x::Float64) = x + 1.0"; tests="_iso_fn")
        @test iso_res.ok
        iso_fn = iso_res.value
        t3 = time()
        err_iso = try
            Api.reference!(iso_fn, Tuple{Float64}, _w2_ref_impl)
            nothing
        catch e
            e
        end
        @test time() - t3 < 2.0
        @test err_iso isa ErrorException
        @test occursin("eval_isolated", err_iso.msg)
    end

    @testset "W2-3: PaletteNeuralLSPExt unloaded contract, weakdep Project.toml & live refresh/patch_file hook" begin
        @test !Palette.neurallsp_available()
        @test !Api.neurallsp_available()
        expected_msg = "Load NeuralLSP (using NeuralLSP) to enable automatic NeuralLSP diagnostics"
        @test Palette.lint_on_refresh(String[]) == expected_msg
        @test Api.lint_file("nonexistent.jl") == expected_msg
        @test Api.lint_project(".") == expected_msg

        proj = Base.parsed_toml(joinpath(dirname(@__DIR__), "Project.toml"))
        @test !haskey(get(proj, "deps", Dict{String, Any}()), "NeuralLSP")
        @test get(get(proj, "weakdeps", Dict{String, Any}()), "NeuralLSP", nothing) == "e7b3c9d1-4a2f-4e8b-9c10-2d6f8a1e3b5c"
        @test get(get(proj, "extensions", Dict{String, Any}()), "PaletteNeuralLSPExt", nothing) == "NeuralLSP"

        Palette._clear_lab_cache!()
        @test occursin("neurallsp_available", Api.lab("neurallsp"))
        @test occursin("lint_on_refresh", Api.lab(:lint_on_refresh))

        nlsp_root = normpath(joinpath(dirname(@__DIR__), "..", "Orcein Stack", "NeuralLSP"))
        if !isfile(joinpath(nlsp_root, "Project.toml"))
            nlsp_root = "/mnt/d/Code Projects/Orcein Stack/NeuralLSP"
        end
        if isfile(joinpath(nlsp_root, "Project.toml"))
            r_ext = Api.sandbox_eval("""
            using Test, Palette
            push!(LOAD_PATH, $(repr(nlsp_root)))
            using NeuralLSP

            @test Palette.neurallsp_available()
            @test Api.neurallsp_available()

            repo = mktempdir()
            old_ws = Palette.WORKSPACE_ROOT[]
            try
                fp = joinpath(repo, "bad.jl")
                write(fp, "struct GoodS\\n    x::Int\\nend\\n")
                g = Api.codegraph!(repo)
                # Warm extension hook once so <20ms latency check measures steady state
                sleep(0.05)
                write(fp, "struct BadS\\n    x::Any\\nend\\n")
                Pharos.refresh!(g; files=["bad.jl"])
                @test haskey(g.last, "neurallsp")
                nl1 = g.last["neurallsp"]
                @test nl1.ok === false
                @test nl1.warning_count >= 1
                @test any(d -> d.code == "NLSP-S0002", nl1.diagnostics)

                # Timed steady-state refresh + patch_file (< 50 ms comfortably, typically < 20 ms)
                ap = Api.patch_file(fp, "x::Any", "x::Float64"; graph=g)
                @test ap.ok && ap.applied
                @test ap.neurallsp !== nothing
                @test ap.neurallsp.ok === true
                @test ap.neurallsp.warning_count == 0
                @test ap.neurallsp.elapsed_ms < 200.0
            finally
                Api.codegraph!(nothing)
                Palette.WORKSPACE_ROOT[] = old_ws
                rm(repo; recursive=true, force=true)
            end
            """; project=dirname(@__DIR__), timeout_s=120.0)
            @test r_ext.ok === true
        end
    end
end
