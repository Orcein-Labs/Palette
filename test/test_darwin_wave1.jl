using Test
using Palette

@testset "Darwin Wave 1: Pharos, OverlayMethodTable, inspect_ir, Lazy Revival & Telemetry" begin

    @testset "DW1-1: Pharos SKIP_DIRS, archive prefixes & .pharosignore" begin
        root = mktempdir()
        try
            mkpath(joinpath(root, "src"))
            mkpath(joinpath(root, ".worktrees", "wt1"))
            mkpath(joinpath(root, "sealed-pregate-r12"))
            mkpath(joinpath(root, "hlx_evidence_package_20250620"))
            mkpath(joinpath(root, "r12_run"))
            mkpath(joinpath(root, "models"))
            mkpath(joinpath(root, "custom_ignored"))

            write(joinpath(root, ".pharosignore"), "# ignore custom outputs\ncustom_ignored/\n*_dump.jl\n")
            write(joinpath(root, "src", "keep.jl"), "keep_fn(x) = x + 1\n")
            write(joinpath(root, "src", "noise_dump.jl"), "dump_fn() = 0\n")
            write(joinpath(root, ".worktrees", "wt1", "a.jl"), "wt_fn() = 1\n")
            write(joinpath(root, "sealed-pregate-r12", "b.jl"), "sg_fn() = 2\n")
            write(joinpath(root, "hlx_evidence_package_20250620", "c.jl"), "ev_fn() = 3\n")
            write(joinpath(root, "r12_run", "d.jl"), "r12_fn() = 4\n")
            write(joinpath(root, "models", "e.jl"), "mod_fn() = 5\n")
            write(joinpath(root, "custom_ignored", "f.jl"), "ign_fn() = 6\n")

            files = Pharos.source_files(root)
            @test files == ["src/keep.jl"]
            g = Pharos.CodeGraph(root)
            @test collect(keys(g.files)) == ["src/keep.jl"]
            @test !isempty(Pharos.definitions(g, "keep_fn"))
            @test isempty(Pharos.definitions(g, "wt_fn"))
            @test isempty(Pharos.definitions(g, "dump_fn"))
        finally
            rm(root; recursive=true, force=true)
        end
    end

    @testset "DW1-2: Pharos.fields, Pharos.callgraph & Palette.check_files" begin
        root = mktempdir()
        try
            mkpath(joinpath(root, "src"))
            f1 = joinpath(root, "src", "app.jl")
            write(f1, """
            struct DemoRec
                id::Int
                payload::Any
                untyped_col
            end
            leaf(x) = x + 1
            mid(x) = leaf(x) * 2
            top(x) = mid(x) - 1
            """)
            g = Pharos.CodeGraph(root)

            fs = Palette.fields("DemoRec", g)
            @test [x.field for x in fs] == ["id", "payload", "untyped_col"]
            @test [x.issue for x in fs] == [nothing, :any, :untyped]

            cg_both = Palette.callgraph("mid", g; depth=1, direction=:both)
            @test cg_both.root_fn == "mid"
            @test !cg_both.truncated
            @test Set(cg_both.nodes) == Set(["mid", "top", "leaf"])
            @test any(e -> e.caller == "top" && e.callee == "mid", cg_both.edges)
            @test any(e -> e.caller == "mid" && e.callee == "leaf", cg_both.edges)

            cg_callees = Palette.callgraph("top", g; depth=2, direction=:callees)
            @test Set(cg_callees.nodes) == Set(["top", "mid", "leaf"])
            cg_trunc = Palette.callgraph("top", g; depth=2, direction=:callees, max_nodes=2)
            @test cg_trunc.truncated && length(cg_trunc.nodes) == 2

            # Negative control: syntax error caught by check_files
            bad_f = joinpath(root, "src", "broken.jl")
            write(bad_f, "function broken(x\n  return x\n")
            chk_bad = Palette.check_files([f1, bad_f]; graph=g)
            @test !chk_bad.ok && chk_bad.checked == 2 && length(chk_bad.errors) == 1

            write(bad_f, "fixed_fn(x) = x * 3\n")
            chk_ok = Palette.check_files(bad_f; graph=g)
            @test chk_ok.ok && "src/broken.jl" in chk_ok.reparsed_paths
            @test !isempty(Pharos.definitions(g, "fixed_fn"))
        finally
            rm(root; recursive=true, force=true)
        end
    end

    @testset "DW1-3: Thread-safe OverlayMethodTable for context=reference" begin
        @noinline _dw1_fast(x::Float64) = x + 1.0
        _dw1_outer(x::Float64) = _dw1_fast(x) * 2.0
        _dw1_ref(x::Float64) = x + 100.0

        mcount_before = length(methods(_dw1_fast))
        try
            Palette.reference!(_dw1_fast, Tuple{Float64}, _dw1_ref)
            # Global method table MUST remain completely untouched
            @test length(methods(_dw1_fast)) == mcount_before
            @test _dw1_outer(5.0) == 12.0
            @test Palette.with_reference(_dw1_outer, 5.0) == 210.0

            # Warm overlay call MUST NOT bump global world age
            w0 = Base.get_world_counter()
            @test Palette.with_reference(_dw1_outer, 7.0) == 214.0
            @test Base.get_world_counter() == w0
            @test _dw1_outer(7.0) == 16.0

            # Context="reference" turn rewrite + end-to-end execute_turn through REFERENCE_MT
            old_ctx = Palette.CALL_CONTEXT[]
            try
                Palette.CALL_CONTEXT[] = Palette.context_spec("reference", nothing, "call")
                rewritten = Palette.context_rewrite(:(_dw1_outer(5.0)))
                @test rewritten isa Expr && rewritten.args[1] === GlobalRef(Palette, :reference_call)
            finally
                Palette.CALL_CONTEXT[] = old_ctx
            end

            Palette.reset_kernel_state!(; process=true)
            t_def, _ = Palette.execute_turn("""
            dw1_f(xs::Vector{Float64}) = sum(xs)
            dw1_g(xs::Vector{Float64}) = 2.0 * dw1_f(xs)
            Palette.reference!(dw1_f, Tuple{Vector{Float64}}, xs -> sum(xs) + 100.0)
            dw1_g([1.0, 2.0, 3.0])
            """, 15.0)
            @test t_def[1].result.success && t_def[1].result.data == 12.0
            t_ref, _ = Palette.execute_turn("dw1_g([1.0, 2.0, 3.0])", 15.0;
                context=Palette.context_spec("reference", nothing, "call"))
            @test t_ref[1].result.success && t_ref[1].result.data == 212.0
            t_norm, _ = Palette.execute_turn("dw1_g([1.0, 2.0, 3.0])", 15.0)
            @test t_norm[1].result.success && t_norm[1].result.data == 12.0

            @test Palette.forget_reference!(_dw1_fast, Tuple{Float64})
            @test !Palette.forget_reference!(_dw1_fast, Tuple{Float64})
            @test Palette.with_reference(_dw1_outer, 5.0) == 12.0
            @test length(methods(_dw1_fast)) == mcount_before
        finally
            Palette.forget_reference!(_dw1_fast, Tuple{Float64})
            Palette.reset_kernel_state!(; process=true)
        end
    end

    @testset "DW1-4: Palette.inspect_ir compact compiler summary" begin
        _dw1_clean(x::Float64, y::Float64) = muladd(x, y, 1.0)
        @noinline _dw1_alloc_helper(n::Int) = zeros(Float64, n)
        _dw1_sloppy(d::Dict{String, Any}, n::Int) = (v = _dw1_alloc_helper(n); d["k"] + length(v))

        r_ok = Palette.inspect_ir(_dw1_clean, Tuple{Float64, Float64})
        @test r_ok.is_concrete
        @test r_ok.return_type === Float64
        @test isempty(r_ok.any_ssas) && isempty(r_ok.dynamic_calls) && isempty(r_ok.allocations)
        @test count('\n', r_ok.summary) < 20

        r_bad = Palette.inspect_ir(_dw1_sloppy, Tuple{Dict{String, Any}, Int})
        @test !r_bad.is_concrete
        @test !isempty(r_bad.any_ssas) || r_bad.return_type === Any
        @test !isempty(r_bad.non_inlined_invokes)
        @test count('\n', r_bad.summary) < 20

        r_alloc = Palette.inspect_ir(_dw1_alloc_helper, Tuple{Int})
        @test !isempty(r_alloc.allocations)
    end

    @testset "DW1-5: revival_mode=:lazy & materialize_revival!" begin
        old_state = Palette.STATE_DIR[]
        old_ws = Palette.WORKSPACE_ROOT[]
        old_mode = Palette.REVIVAL_MODE[]
        old_cwd = pwd()
        old_lp = copy(LOAD_PATH)
        old_proj = Base.ACTIVE_PROJECT[]
        tmp_ws = mktempdir()
        tmp_st = mktempdir()
        try
            Palette.reset_kernel_state!(; process=true)
            Palette.WORKSPACE_ROOT[] = tmp_ws
            Palette.STATE_DIR[] = tmp_st
            t1, _ = Palette.execute_turn("x_lazy = 42; f_lazy(n) = n + 7", 15.0)
            @test t1[1].result.success
            @test Palette.snapshot_state!(1; waiting = () -> false) !== nothing

            # Clear STATE_DIR before process reset so reset_kernel_state! does not delete tmp_st
            Palette.STATE_DIR[] = ""
            Palette.reset_kernel_state!(; process=true)
            Palette.WORKSPACE_ROOT[] = tmp_ws
            Palette.STATE_DIR[] = tmp_st
            name = Palette.revival_module_name()
            @test name !== nothing
            Palette.GLOBAL_STATE[] = Palette.KernelState(Module(Symbol(name)))
            mod = Palette.get_kernel_state().eval_module
            Core.eval(Main, Expr(:(=), nameof(mod), mod))
            Palette.revival_mode!(:lazy)
            @test Palette.revival_mode() === :lazy
            msg = Palette.revive_state!()
            @test occursin("revival:lazy", msg)
            obs = Palette.REVIVAL_OBSERVATION[]
            @test obs["state"] == "lazy_deferred"
            @test obs["deferred_count"] >= 1
            @test !Base.invokelatest(isdefined, mod, :x_lazy)

            Palette.materialize_revival!()
            @test Base.invokelatest(isdefined, mod, :x_lazy) && Base.invokelatest(getglobal, mod, :x_lazy) == 42
            @test Base.invokelatest(Base.invokelatest(getglobal, mod, :f_lazy), 10) == 17
            @test Palette.LAZY_REVIVAL_MANIFEST[] === nothing
            @test_throws ArgumentError Palette.revival_mode!(:bogus)
        finally
            Palette.REVIVAL_MODE[] = old_mode
            Palette.LAZY_REVIVAL_MANIFEST[] = nothing
            Palette.STATE_DIR[] = ""
            Palette.reset_kernel_state!(; process=true)
            Palette.STATE_DIR[] = old_state
            Palette.WORKSPACE_ROOT[] = old_ws
            cd(old_cwd)
            empty!(LOAD_PATH); append!(LOAD_PATH, old_lp)
            Base.ACTIVE_PROJECT[] = old_proj
            rm(tmp_ws; recursive=true, force=true)
            rm(tmp_st; recursive=true, force=true)
        end
    end

    @testset "DW1-6: Palette.version skew warning & empirical fitness telemetry" begin
        v_same = Palette.version(; workspace_root=dirname(@__DIR__))
        @test !v_same.skewed
        @test v_same.warning === nothing
        @test !isempty(v_same.package_version)

        tmp_ws = mktempdir()
        tmp_log = joinpath(tmp_ws, "fitness.jsonl")
        old_tpath = get(ENV, "PALETTE_TELEMETRY_PATH", nothing)
        try
            mkpath(joinpath(tmp_ws, "Palette", "src"))
            write(joinpath(tmp_ws, "Palette", "src", "Palette.jl"), "module Palette end\n")
            write(joinpath(tmp_ws, "Palette", "src", "pharos.jl"), "# deliberately modified pharos\n")
            v_skew = Palette.version(; workspace_root=tmp_ws)
            @test v_skew.skewed && v_skew.warning !== nothing

            ENV["PALETTE_TELEMETRY_PATH"] = tmp_log
            Palette.clear_fitness_telemetry!(; path=tmp_log)
            Palette._timed_op("dw1.ok_op", () -> "hello")
            @test_throws ErrorException Palette._timed_op("dw1.err_op", () -> error("boom"))
            rep = Palette.fitness_report(; path=tmp_log)
            @test rep["total_events"] == 2
            by_sub = Dict(r["subcommand"] => r for r in rep["subcommands"])
            @test by_sub["dw1.ok_op"]["ok"] == 1 && by_sub["dw1.ok_op"]["err"] == 0
            @test by_sub["dw1.err_op"]["ok"] == 0 && by_sub["dw1.err_op"]["err"] == 1
        finally
            if old_tpath === nothing
                delete!(ENV, "PALETTE_TELEMETRY_PATH")
            else
                ENV["PALETTE_TELEMETRY_PATH"] = old_tpath
            end
            rm(tmp_ws; recursive=true, force=true)
        end
    end

end
