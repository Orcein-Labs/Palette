using Test
using Palette

@testset "Palette v1.3 — Net-Weight Unification & Warm Optional NeuralLSP Bridge" begin
    @testset "1. @_api_forward, use_codegraph! alias, find_duplicates unification & dynamic Api.help" begin
        @test Palette.use_codegraph! === Palette.codegraph!
        @test Api.lab(:certify_kernel) isa String
        @test occursin("allow_any", Api.lab(:certify_kernel))
        @test occursin("warm_neurallsp!", Api.lab("neurallsp"))
        @test occursin("warm_neurallsp!", Api.help(:tools))
        @test occursin("scan_certifier", Api.help(:tools))
        @test occursin("spawn_job", Api.help(:jobs))

        # Verify Pharos.find_duplicates unified onto dupes preserves exact legacy contract
        dir = mktempdir()
        try
            write(joinpath(dir, "a.jl"), "dup_v13_fn(x) = x + 1\nunique_a() = 1\n")
            write(joinpath(dir, "b.jl"), "dup_v13_fn(x) = x + 2\nunique_b() = 2\n")
            g = Pharos.codegraph(dir)
            fdups = Pharos.find_duplicates(g)
            @test length(fdups) == 1
            @test fdups[1].name == "dup_v13_fn"
            @test fdups[1].kind === :function
            @test fdups[1].count == 2
            @test length(fdups[1].locations) == 2
            @test Api.find_duplicates(g) == fdups
            @test Api.definitions(g, :dup_v13_fn) == Api.definitions(:dup_v13_fn, g)
            @test Api.refresh!(g) === g
            @test isempty(Api.audit_structs(dir))
        finally
            rm(dir; recursive = true, force = true)
        end
    end

    @testset "2. Warm Optional NeuralLSP Bridge (zero-dep disabled path + live auto-load)" begin
        # Disabled path (`PALETTE_NEURALLSP_PATH=0`) must stay strictly zero-dep & fail closed
        withenv("PALETTE_NEURALLSP_PATH" => "0") do
            @test Palette._discover_neurallsp_dir() == ""
            if !Palette.neurallsp_available()
                w = Api.warm_neurallsp!()
                @test w.available === false
                @test isempty(w.source)
                @test Api.lint_file("does_not_exist.jl") == Palette._NEURALLSP_MISSING_MSG
            end
        end

        # Invalid explicit path must return empty string (never load random Project.toml)
        bad_dir = mktempdir()
        try
            write(joinpath(bad_dir, "Project.toml"), "name = \"NotNeuralLSP\"\nuuid = \"00000000-0000-0000-0000-000000000000\"\n")
            @test Palette._discover_neurallsp_dir(; path = bad_dir) == ""
        finally
            rm(bad_dir; recursive = true, force = true)
        end

        # Locate a real local NeuralLSP checkout (preferring sibling worktree or Orcein Stack checkout)
        pkg_root = dirname(@__DIR__)
        cands = String[
            normpath(joinpath(pkg_root, "..", "neurallsp-vnext")),
            normpath(joinpath(pkg_root, "..", "Orcein Stack", "NeuralLSP")),
            normpath(joinpath(pkg_root, "..", "NeuralLSP")),
            normpath(joinpath(pkg_root, "..", "..", "Code Projects", "Orcein Stack", "NeuralLSP")),
        ]
        env_hint = strip(get(ENV, "PALETTE_NEURALLSP_PATH", ""))
        if !isempty(env_hint) && !(lowercase(env_hint) in ("0", "false", "off", "none"))
            pushfirst!(cands, env_hint)
        end
        hit_idx = findfirst(Palette._is_valid_neurallsp_dir, cands)
        if hit_idx !== nothing
            nlsp_dir = cands[hit_idx]
            r = Api.sandbox_eval("""
            using Test, Palette
            # Zero `using NeuralLSP`! Pure auto-discovery via PALETTE_NEURALLSP_PATH:
            @test !isdefined(Main, :lint_source)
            w1 = Api.warm_neurallsp!()
            @test w1.available === true
            @test Api.neurallsp_available() === true
            @test !isdefined(Main, :lint_source)
            @test !isdefined(Main, :SourceSpan)

            # Second warm call must be O(1) cached (< 5 ms)
            w2 = Api.warm_neurallsp!()
            @test w2.available === true
            @test w2.elapsed_ms < 5.0

            tmp = mktempdir()
            try
                p = joinpath(tmp, "certify_probe.jl")
                write(p, "function f(x::Float64, gap::Float64)\\n    tol = max(1e-8, 10.0 * gap)\\n    return x > -tol\\nend\\n")
                # Warm up lint_file once, then time steady-state warm call
                rep1 = Api.lint_file(p)
                @test hasproperty(rep1, :diagnostics)
                t0 = time_ns()
                rep2 = Api.lint_file(p)
                warm_ms = (time_ns() - t0) / 1.0e6
                @test warm_ms < 200.0
                @test length(rep2.diagnostics) == length(rep1.diagnostics)
            finally
                rm(tmp; recursive = true, force = true)
            end
            """;
                project = pkg_root,
                env = Dict("PALETTE_NEURALLSP_PATH" => nlsp_dir),
                timeout_s = 120.0,
            )
            @test r.ok === true
        else
            @test Palette._discover_neurallsp_dir() == ""
        end
    end
end
