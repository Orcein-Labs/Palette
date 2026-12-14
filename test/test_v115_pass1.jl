using Test
using Palette
using Palette.Pharos

@testset "Palette v1.1.5 Pass 1 (Dogfood & Friction Fixes)" begin
    @testset "1. FdWriter single-byte, string, and vector byte I/O" begin
        tmp = tempname()
        try
            open(tmp, "w") do io
                fd_num = Base.cconvert(Cint, fd(io))
                w = Palette.FdWriter(fd_num, io)
                @test write(w, UInt8('A')) == 1
                @test write(w, Vector{UInt8}(b"BC")) == 2
                @test write(w, "DE") == 2
                @test write(IOContext(w, :color => false), UInt8('F')) == 1
            end
            @test read(tmp, String) == "ABCDEF"
        finally
            rm(tmp; force = true)
        end
    end

    @testset "2. Per-user background log path (eliminates 2nd-user EACCES)" begin
        tmp = mktempdir()
        try
            p = Palette._default_background_log_path(tmp)
            @test startswith(p, tmp)
            @test basename(p) != "palette-background-output.log"
            if Sys.isunix()
                uid = string(ccall(:getuid, Cuint, ()))
                @test basename(p) == "palette-background-output-$(uid).log"
            end
        finally
            rm(tmp; recursive = true, force = true)
        end
    end

    @testset "3. Pharos absolute-key lookup & unreferenced_exports" begin
        repo = mktempdir()
        try
            mkpath(joinpath(repo, "src"))
            write(joinpath(repo, "src", "ModA.jl"), """
            module ModA
            export used_api, unused_api
            used_api(x) = x + 1
            unused_api(x) = x - 1
            end
            """)
            write(joinpath(repo, "src", "Caller.jl"), """
            module Caller
            using ..ModA
            run_it(x) = used_api(x)
            end
            """)
            g = Palette.codegraph(repo; use_cache = false)
            abs_moda = replace(normpath(joinpath(Palette.Pharos._normroot(repo), "src", "ModA.jl")), '\\' => '/')
            @test haskey(g, "src/ModA.jl")
            @test haskey(g, abs_moda)
            @test Palette.Pharos.file_entry(g, abs_moda) !== nothing
            @test g[abs_moda].path == "src/ModA.jl"
            af = Palette.Pharos.absolute_files(g)
            @test haskey(af, abs_moda)
            @test af[abs_moda].path == "src/ModA.jl"

            unref = Palette.Pharos.unreferenced_exports(g)
            syms = [u.symbol for u in unref]
            @test "unused_api" in syms
            @test !("used_api" in syms)
            u_item = only(filter(u -> u.symbol == "unused_api", unref))
            @test u_item.file == "src/ModA.jl"
            @test u_item.external_refs == 0
        finally
            rm(repo; recursive = true, force = true)
        end
    end

    @testset "4. Api.warntype_summary small-union split (Union{Nothing, T} vs ::Any)" begin
        opt_fn(x::Int) = x > 0 ? x : nothing
        miss_fn(x::Float64) = x > 0.0 ? x : missing
        any_fn(v::Vector{Any}) = v[1] + 1
        num_union_fn(n::Int) = begin
            s = 0
            for i in 1:n
                s += 0.5
            end
            return s
        end

        ws_opt = Palette.warntype_summary(opt_fn, (Int,))
        @test ws_opt.is_concretely_typed === true
        @test ws_opt.return_type == Union{Nothing, Int}
        @test ws_opt.any_or_boxed_exprs == 0
        @test ws_opt.unstable_exprs == 0
        @test ws_opt.small_union_exprs >= 0

        ws_miss = Palette.warntype_summary(miss_fn, (Float64,))
        @test ws_miss.is_concretely_typed === true
        @test ws_miss.return_type == Union{Missing, Float64}
        @test ws_miss.any_or_boxed_exprs == 0

        ws_any = Palette.warntype_summary(any_fn, (Vector{Any},))
        @test ws_any.is_concretely_typed === false
        @test ws_any.any_or_boxed_exprs > 0
        @test ws_any.unstable_exprs == ws_any.any_or_boxed_exprs

        ws_num = Palette.warntype_summary(num_union_fn, (Int,))
        @test ws_num.is_concretely_typed === false
        @test ws_num.any_or_boxed_exprs > 0
    end

    @testset "5. Api.lab(:lint_project) surfaces (report, per_file_ms) return shape" begin
        entry = Palette._LAB_RECIPES[:lint_project]
        @test occursin("report", entry[1])
        @test occursin("per_file_ms", entry[1])
        @test occursin("per_file_ms", entry[2])
    end
end
