using Test
using Palette

isdefined(@__MODULE__, :Pharos) || (const Pharos = Palette.Pharos)

_dw6_slow_sum(n::Int) = sum([i for i in 1:n])
_dw6_fast_sum(n::Int) = (s = 0; for i in 1:n; s += i; end; s)
_dw6_old_type(::Type{T}, n::Int) where {T} = sum(ones(T, n))
_dw6_new_type(::Type{T}, n::Int) where {T} = T(n)

function _dw6_inplace_slow!(v::Vector{Float64})
    tmp = v .* 2.0
    copyto!(v, tmp)
    return v
end
_dw6_inplace_fast!(v::Vector{Float64}) = (v .*= 2.0; v)
_dw6_inplace_void_good!(v::Vector{Float64}) = (v .*= 2.0; nothing)
_dw6_inplace_void_bad!(v::Vector{Float64}) = (v .*= 3.0; nothing)

@testset "Darwin Wave 6: bench_compare, Pharos.impact & Wave 4-6 Hygiene" begin
    @testset "DW6-1: Api.bench_compare A/B perf, Type{T} zero-alloc barrier, mutate_reset & parity" begin
        r = Api.bench_compare(_dw6_slow_sum, _dw6_fast_sum, 500; samples=15, warmup=2)
        @test r.parity_ok === true
        @test r.max_abs_diff == 0.0
        @test r.samples == 15
        @test r.before_alloc_bytes > 0
        @test r.after_alloc_bytes == 0
        @test r.alloc_delta_bytes < 0
        @test isfinite(r.speedup) && r.speedup > 1.0
        @test r.before_min_ns <= r.before_median_ns && r.after_min_ns <= r.after_median_ns

        rt = Api.bench_compare(_dw6_old_type, _dw6_new_type, Float64, 128; samples=11, warmup=2)
        @test rt.parity_ok === true
        @test rt.max_abs_diff == 0.0
        @test rt.before_alloc_bytes > 0
        @test rt.after_alloc_bytes == 0
        @test rt.alloc_delta_bytes < 0

        init = collect(1.0:128.0)
        buf = copy(init)
        rmut = Api.bench_compare(_dw6_inplace_slow!, _dw6_inplace_fast!, buf;
                                 samples=11, warmup=2, mutate_reset=() -> copyto!(buf, init))
        @test rmut.parity_ok === true
        @test rmut.max_abs_diff == 0.0
        @test rmut.before_alloc_bytes > 0
        @test rmut.after_alloc_bytes == 0

        # Mutating void-return mismatch MUST fail parity check (even when both return `nothing`)
        rbad_void = Api.bench_compare(_dw6_inplace_void_good!, _dw6_inplace_void_bad!, buf;
                                      samples=3, warmup=1, mutate_reset=() -> copyto!(buf, init))
        @test rbad_void.parity_ok === false
        @test rbad_void.max_abs_diff > 0.0

        r_mis = Api.bench_compare(x -> x + 1.0, x -> x + 1.25, 2.0; samples=3, warmup=1)
        @test r_mis.parity_ok === false
        @test r_mis.max_abs_diff == 0.25

        r_tol = Api.bench_compare(x -> x + 1.0, x -> x + 1.25, 2.0; samples=3, warmup=1, atol=0.5)
        @test r_tol.parity_ok === true
        @test r_tol.max_abs_diff == 0.25

        # Signed-zero, NaN equality, shape mismatch, and zero-ns finite speedup
        @test Api.bench_compare(_ -> -0.0, _ -> 0.0, 1; samples=3, warmup=1).parity_ok === false
        @test Api.bench_compare(_ -> -0.0, _ -> 0.0, 1; samples=3, warmup=1, atol=1e-12).parity_ok === true
        r_nan = Api.bench_compare(_ -> [NaN, 1.0], _ -> [NaN, 1.0], 1; samples=3, warmup=1)
        @test r_nan.parity_ok === true && r_nan.max_abs_diff == 0.0
        r_shape = Api.bench_compare(_ -> [1.0], _ -> [1.0, 2.0], 1; samples=3, warmup=1)
        @test r_shape.parity_ok === false && isinf(r_shape.max_abs_diff)
        r_noop = Api.bench_compare(x -> x, x -> x, 42; samples=5, warmup=1)
        @test isfinite(r_noop.speedup) && !isnan(r_noop.speedup)

        @test_throws ArgumentError Api.bench_compare(identity, identity, 1; samples=0)
        @test_throws ArgumentError Api.bench_compare(identity, identity, 1; warmup=-1)
        @test_throws ArgumentError Api.bench_compare(identity, identity, 1; atol=-0.1)
    end

    @testset "DW6-2: Pharos.impact & Api.pharos_impact BFS, cycles, <5ms & refresh!" begin
        repo = mktempdir()
        try
            write(joinpath(repo, "a.jl"), "target_fn(x) = x + 1\n")
            write(joinpath(repo, "b.jl"), "caller_b(x) = target_fn(x) * 2\n")
            write(joinpath(repo, "c.jl"), "caller_c(x) = caller_b(x) + 1\n")
            write(joinpath(repo, "d.jl"), "caller_d(x) = caller_c(x) + 5\n")
            write(joinpath(repo, "cyc.jl"), "ping(n) = n <= 0 ? 0 : pong(n - 1)\npong(n) = ping(n)\n")
            for i in 1:20
                write(joinpath(repo, "extra_$(lpad(i, 2, '0')).jl"), "helper_$i(z) = z + $i\n")
            end

            g = Pharos.CodeGraph(repo)
            imp1 = Pharos.impact(g, "target_fn"; max_depth=1)
            @test imp1.symbol == "target_fn"
            @test length(imp1.definitions) == 1 && imp1.definitions[1].file == "a.jl"
            @test [c.caller for c in imp1.direct_callers] == ["caller_b"]
            @test isempty(imp1.transitive_callers)
            @test imp1.affected_files == ["a.jl", "b.jl"]
            @test imp1.truncated === true

            imp2 = Pharos.impact(g, "target_fn"; max_depth=2)
            @test [(c.caller, c.depth, c.via) for c in imp2.transitive_callers] == [("caller_c", 2, "caller_b")]
            @test imp2.affected_files == ["a.jl", "b.jl", "c.jl"]
            @test imp2.truncated === true

            imp3 = Pharos.impact(g, "target_fn"; max_depth=3)
            @test [(c.caller, c.depth, c.via) for c in imp3.transitive_callers] == [
                ("caller_c", 2, "caller_b"),
                ("caller_d", 3, "caller_c"),
            ]
            @test imp3.affected_files == ["a.jl", "b.jl", "c.jl", "d.jl"]
            @test imp3.truncated === false

            @test Api.pharos_impact(g, "target_fn"; max_depth=3) == imp3
            @test Api.pharos_impact("target_fn"; root=repo, max_depth=3) == imp3

            imp_cyc = Pharos.impact(g, "ping"; max_depth=3)
            @test [c.caller for c in imp_cyc.direct_callers] == ["pong"]
            @test isempty(imp_cyc.transitive_callers)
            @test imp_cyc.affected_files == ["cyc.jl"]
            @test imp_cyc.truncated === false

            # Warmup + sub-5ms verification
            Pharos.impact(g, "target_fn"; max_depth=3)
            t0 = time_ns()
            for _ in 1:50
                Pharos.impact(g, "target_fn"; max_depth=3)
            end
            per_impact_ms = ((time_ns() - t0) / 1e6) / 50
            @test per_impact_ms < 5.0

            # Mutate c.jl -> remove edge and verify refresh! invalidation updates impact immediately
            write(joinpath(repo, "c.jl"), "caller_c(x) = x + 1\n")
            Pharos.refresh!(g)
            imp_after = Pharos.impact(g, "target_fn"; max_depth=3)
            @test isempty(imp_after.transitive_callers)
            @test imp_after.affected_files == ["a.jl", "b.jl"]
            @test imp_after.truncated === false
            @test Pharos.impact(g, "target_fn"; max_depth=1).truncated === false

            @test_throws ArgumentError Pharos.impact(g, "target_fn"; max_depth=0)
        finally
            delete!(Palette.CODE_GRAPHS, Pharos._normroot(repo))
            rm(repo; recursive=true, force=true)
        end
    end

    @testset "DW6-3: WeakKeyDict tombstone cleanup & Wave 4-6 help docs" begin
        Palette.reset_kernel_state!(; process=true)
        try
            @test Palette._CLEARED_WORKSPACE_BINDINGS isa WeakKeyDict{Module, Set{Symbol}}
            m = Module(:W6WeakTomb)
            Core.eval(m, :(x = [1, 2]; keep_nil = nothing))
            Api.checkpoint!(:w6_pre; mod=m)
            Core.eval(m, :(push!(x, 3); temp_var = 99))
            Api.restore_checkpoint!(:w6_pre; mod=m)
            d = Api.diff_checkpoint(:w6_pre; mod=m)
            @test isempty(d.added) && isempty(d.removed) && isempty(d.changed) && isempty(d.type_changed)
            @test haskey(Palette._CLEARED_WORKSPACE_BINDINGS, m)
            Palette.reset_kernel_state!()
            @test isempty(Palette._CLEARED_WORKSPACE_BINDINGS)

            tools_doc = Palette.help(:tools)
            for name in ("inspect_ircode", "alloc_breakdown", "certify_kernel", "sandbox_eval", "pkg_test",
                         "checkpoint!", "diff_checkpoint", "restore_checkpoint!", "drop_checkpoint!",
                         "checkpoints", "bench_compare", "pharos_impact")
                @test occursin(name, tools_doc)
            end
            @test occursin("pharos_impact", Palette.help(:Pharos))
        finally
            Palette.reset_kernel_state!(; process=true)
        end
    end
end
