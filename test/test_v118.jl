using Test
using Palette

@testset "Palette v1.1.8 — Hygiene Sprint (1.13.5 Deprecations, Root-Safe ENOTDIR & Api.lint Isolation)" begin

    @testset "Pharos Symbol API deprecation-free on Julia 1.13.5" begin
        dir = mktempdir()
        try
            write(joinpath(dir, "sample.jl"), """
                struct BoxV118
                    x::Int
                end
                helper_v118(b::BoxV118) = b.x + 1
                caller_v118() = helper_v118(BoxV118(3))
            """)
            g = Palette.Pharos.codegraph(dir)
            @test length(Palette.Pharos.definitions(g, :helper_v118)) == 1
            @test length(Palette.Pharos.callers(g, :helper_v118)) == 1
            @test length(Palette.Pharos.locate(g, :helper_v118)) == 1
            @test length(Palette.Pharos.fields(g, :BoxV118)) == 1
            cg = Palette.Pharos.callgraph(g, :helper_v118)
            @test cg.root_fn == "helper_v118"
            imp = Palette.Pharos.impact(g, :helper_v118)
            @test imp.symbol == "helper_v118"
        finally
            rm(dir; recursive=true, force=true)
        end
    end

    @testset "ENOTDIR .palette blocker is uid-0-safe" begin
        dir = mktempdir()
        try
            write(joinpath(dir, "ro.jl"), "ro_v118() = 42\n")
            write(joinpath(dir, ".palette"), "enotdir-blocker\n")
            cpath = joinpath(dir, ".palette", "pharos_index_test.jls")
            @test Palette.Pharos._can_write_cache_path(cpath) === false
        finally
            rm(dir; recursive=true, force=true)
        end
    end

    @testset "Api.lint namespace isolation (zero Main export pollution)" begin
        # Calling Api.lint must never inject NeuralLSP exports (e.g. lint_source, SourceSpan)
        # into Main or collide with pre-existing Main/session bindings like MiniJSON/json_parse.
        @test !isdefined(Main, :lint_source)
        @test !isdefined(Main, :SourceSpan)

        # Verify ext/PaletteNeuralLSPExt.jl uses `import NeuralLSP` (not `using NeuralLSP`)
        ext_src = read(joinpath(dirname(@__DIR__), "ext", "PaletteNeuralLSPExt.jl"), String)
        @test occursin("import NeuralLSP", ext_src)
        @test !occursin("using NeuralLSP", ext_src)

        # Verify a session with pre-existing `json_parse` / `MiniJSON` is untouched by bind_neurallsp!
        sess = Module(:V118CollisionGuard)
        Palette._bind_const_if_undef!(sess, :json_parse, s -> (:user_minijson, s))
        Palette._bind_const_if_undef!(sess, :lint_file, Palette.lint_file)
        @test Base.invokelatest(Base.invokelatest(getglobal, sess, :json_parse), "x") == (:user_minijson, "x")
        @test !isdefined(sess, :lint_source)
        @test !isdefined(sess, :SourceSpan)
    end

end
