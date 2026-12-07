using Test
using Palette

isdefined(@__MODULE__, :Pharos) || (const Pharos = Palette.Pharos)

function _dw5_scan_defs(g::Pharos.CodeGraph, name::String; path_prefix::String="")
    m = Pharos._matcher(name, :exact)
    p = Pharos._norm_relpath(path_prefix)
    out = Tuple{String, Pharos.Definition}[]
    for (path, e) in g.files
        Pharos._prefix_match(path, p) || continue
        for d in e.definitions
            m(d.name) && push!(out, (path, d))
        end
    end
    return sort!(out; by=t -> (t[1], t[2].line))
end

function _dw5_scan_callers(g::Pharos.CodeGraph, name::String; path_prefix::String="")
    m = Pharos._matcher(name, :exact)
    p = Pharos._norm_relpath(path_prefix)
    out = Tuple{String, Pharos.Call}[]
    for (path, e) in g.files
        Pharos._prefix_match(path, p) || continue
        for c in e.calls
            m(c.callee) && push!(out, (path, c))
        end
    end
    return sort!(out; by=t -> (t[1], t[2].line))
end

@testset "Darwin Wave 5: Workspace Checkpoints & Pharos Inverted Index" begin
    @testset "DW5-1: CoW workspace checkpoints, structural diffs, multi-rollback & Time Machine coexistence" begin
        Palette.reset_kernel_state!(; process=true)
        old_root, old_state = Palette.WORKSPACE_ROOT[], Palette.STATE_DIR[]
        tmp_state = mktempdir()
        try
            @test isempty(Api.checkpoints())
            mod = Palette.get_kernel_state().eval_module
            Core.eval(mod, :(mutable struct W5Mut; val::Int; end))
            Core.eval(mod, quote
                imm_tuple = (1, :ok, "shared")
                vec = [1, 2, 3]
                dict = Dict("a" => [10, 20])
                box = W5Mut(10)
                tup_mut = (42, [7, 8])
                num = 5
                helper_fn(z) = z + 1
                bg_task = Task(() -> 1)
                buf_io = IOBuffer("abc")
            end)

            snap = Api.checkpoint!(:base)
            @test snap.name === :base
            @test snap.binding_count == 6
            @test snap.world_age == Base.get_world_counter()
            @test snap.approx_bytes > 0

            cps = Api.checkpoints()
            @test length(cps) == 1
            @test cps[1].name === :base
            @test cps[1].binding_count == 6

            entries = Palette.WORKSPACE_CHECKPOINTS[:base].entries
            @test !haskey(entries, :helper_fn) && !haskey(entries, :bg_task) && !haskey(entries, :buf_io) && !haskey(entries, :W5Mut)
            @test entries[:imm_tuple].value === Base.invokelatest(getglobal, mod, :imm_tuple)
            @test entries[:vec].value !== Base.invokelatest(getglobal, mod, :vec)

            d_clean = Api.diff_checkpoint(:base)
            @test isempty(d_clean.added) && isempty(d_clean.removed) && isempty(d_clean.changed) && isempty(d_clean.type_changed)

            Core.eval(mod, quote
                push!(vec, 4)
                dict["a"][1] = 999
                box.val = 77
                tup_mut[2][1] = 888
                num = 5.0
                added_var = [100]
                const FIXED_K = 123
                w5_bump(z) = z + 2
            end)
            @test Palette.WORKSPACE_CHECKPOINTS[:base].entries[:vec].value == [1, 2, 3]
            @test Palette.WORKSPACE_CHECKPOINTS[:base].entries[:box].value.val == 10

            snap2 = Api.checkpoint!(:after)
            @test snap2.binding_count == 8
            d_live = Api.diff_checkpoint(:base)
            @test d_live.added == [:FIXED_K, :added_var]
            @test d_live.changed == [:box, :dict, :tup_mut, :vec]
            @test d_live.type_changed == [:num]
            @test d_live.world_delta > 0
            @test Api.diff_checkpoint(:base, :after) == d_live

            res1 = Api.restore_checkpoint!(:base)
            @test res1.name === :base
            @test :vec in res1.restored && :box in res1.restored && :num in res1.restored
            @test :added_var in res1.cleared
            @test :FIXED_K in res1.skipped_const
            @test Base.invokelatest(getglobal, mod, :vec) == [1, 2, 3]
            @test Base.invokelatest(getglobal, mod, :dict)["a"] == [10, 20]
            @test Base.invokelatest(getglobal, mod, :box).val == 10
            @test Base.invokelatest(getglobal, mod, :tup_mut)[2] == [7, 8]
            @test Base.invokelatest(getglobal, mod, :num) === 5
            @test Base.invokelatest(getglobal, mod, :added_var) === nothing

            # Repeated mutations & second rollback still recover pristine snapshot
            Core.eval(mod, :(push!(vec, 999); box.val = -1))
            res2 = Api.restore_checkpoint!(:base)
            @test isempty(res2.cleared)
            @test Base.invokelatest(getglobal, mod, :vec) == [1, 2, 3]
            @test Base.invokelatest(getglobal, mod, :box).val == 10

            # Cleared tombstones: diff_checkpoint stays clean after restore, tracks explicit nothing & reassignments
            mod_tomb = Module(:W5Tombstone)
            Core.eval(mod_tomb, :(a = [1, 2, 3]; explicit_nil = nothing))
            Api.checkpoint!(:pre; mod=mod_tomb)
            Core.eval(mod_tomb, :(push!(a, 99); tmp_x = 123; tmp_nil = nothing))
            res_t = Api.restore_checkpoint!(:pre; mod=mod_tomb)
            @test res_t.cleared == [:tmp_nil, :tmp_x]
            d_t = Api.diff_checkpoint(:pre; mod=mod_tomb)
            @test isempty(d_t.added) && isempty(d_t.removed) && isempty(d_t.changed) && isempty(d_t.type_changed)
            Core.eval(mod_tomb, :(tmp_x = 456))
            @test Api.diff_checkpoint(:pre; mod=mod_tomb).added == [:tmp_x]
            Core.eval(mod_tomb, :(explicit_nil = 9))
            @test Api.diff_checkpoint(:pre; mod=mod_tomb).type_changed == [:explicit_nil]
            Api.restore_checkpoint!(:pre; mod=mod_tomb)
            d_t2 = Api.diff_checkpoint(:pre; mod=mod_tomb)
            @test isempty(d_t2.added) && isempty(d_t2.removed) && isempty(d_t2.changed) && isempty(d_t2.type_changed)
            @test Base.invokelatest(getglobal, mod_tomb, :explicit_nil) === nothing

            @test_throws ArgumentError Api.diff_checkpoint(:missing)
            @test_throws ArgumentError Api.restore_checkpoint!(:missing)
            @test Api.drop_checkpoint!(:base) === true
            @test Api.drop_checkpoint!(:base) === false
            @test [c.name for c in Api.checkpoints()] == [:after, :pre]
            @test Api.drop_checkpoint!(:pre) === true

            # Coexistence: disk Time Machine continues working when workspace checkpoints unused
            Palette.reset_kernel_state!(; process=true)
            Palette.STATE_DIR[] = tmp_state
            Palette.WORKSPACE_ROOT[] = tmp_state
            @test Palette.execute(Palette.ExecuteCode("tm_x = 1")).result.success
            @test startswith(Palette.checkpoint("tm_cp"), "checkpoint")
            Palette.save_end_of_call!(Palette.PENDING_CHECKPOINT[][3])
            tm_list = Api.checkpoints()
            @test haskey(tm_list, :world) && haskey(tm_list, :checkpoints)
            @test any(r -> r["name"] == "tm_cp", tm_list.checkpoints)
            Api.checkpoint!(:ws_after_tm)
            @test [c.name for c in Api.checkpoints()] == [:ws_after_tm]
            @test haskey(Api.checkpoints(:world), :checkpoints)
        finally
            Palette.WORKSPACE_ROOT[], Palette.STATE_DIR[] = old_root, old_state
            rm(tmp_state; recursive=true, force=true)
            Palette.reset_kernel_state!(; process=true)
        end
    end

    @testset "DW5-2: Pharos inverted index parity, sub-ms lookup & refresh! invalidation" begin
        repo = mktempdir()
        try
            mkpath(joinpath(repo, "src", "sub"))
            for i in 1:100
                dir = i > 80 ? joinpath(repo, "src", "sub") : joinpath(repo, "src")
                nxt = i == 100 ? 1 : i + 1
                code = """
                module Mod$i
                struct State$i; rev_full::Int; score::Float64; end
                solve_step_$i(s::State$i) = s.rev_full + helper_$i(s)
                helper_$i(s::State$i) = s.rev_full * 2 + $i
                function dispatch_$i(s::State$i)
                    x = solve_step_$i(s)
                    return Mod$nxt.solve_step_$nxt(Mod$nxt.State$nxt(x, 1.0))
                end
                FooBar_$i() = $i
                end
                """
                write(joinpath(dir, "m$(lpad(i, 3, '0')).jl"), code)
            end
            write(joinpath(repo, "src", "sub", "extra.jl"), "FooBar() = 1\nfoobar() = 2\n")

            g = Pharos.CodeGraph(repo)
            @test g.index === nothing
            @test length(g.files) == 101

            expected_defs = _dw5_scan_defs(g, "solve_step_42")
            actual_defs = Pharos.definitions(g, "solve_step_42")
            @test g.index !== nothing
            @test actual_defs == expected_defs
            @test Pharos.definitions(g, "Mod42.solve_step_42") == _dw5_scan_defs(g, "Mod42.solve_step_42")
            @test Pharos.definitions(g, "solve_step_88"; path_prefix="src/sub") == _dw5_scan_defs(g, "solve_step_88"; path_prefix="src/sub")

            @test Pharos.callers(g, "solve_step_42") == _dw5_scan_callers(g, "solve_step_42")
            @test Pharos.callers(g, "Mod42.solve_step_42") == _dw5_scan_callers(g, "Mod42.solve_step_42")
            @test !isempty(Pharos.locate(g, "solve_step_42"))

            refs_dot = Pharos.references(g, ".rev_full")
            @test length(refs_dot) == 200
            @test all(r -> r.kind === :field && r.name == "rev_full", refs_dot)
            refs_qual = Pharos.references(g, "s.rev_full")
            @test length(refs_qual) == 200

            gd_ci = Pharos.grep_defs(g, "FOOBAR"; match=:exact, ignorecase=true)
            @test [r.name for r in gd_ci] == ["FooBar", "foobar"]
            gd_cs = Pharos.grep_defs(g, "foobar"; match=:exact, ignorecase=false)
            @test [r.name for r in gd_cs] == ["foobar"]

            # Post-warmup O(1) lookup latency < 1 ms
            Pharos.definitions(g, "solve_step_55")
            Pharos.callers(g, "solve_step_55")
            t0 = time_ns()
            for _ in 1:100
                Pharos.definitions(g, "solve_step_55")
                Pharos.callers(g, "solve_step_55")
            end
            per_query_s = ((time_ns() - t0) / 1e9) / 200
            @test per_query_s < 0.001

            # Mutate + delete files and verify refresh! incrementally patches index with exact parity
            write(joinpath(repo, "src", "m001.jl"), "added_after_index() = 7\ncaller_w5() = added_after_index()\n")
            rm(joinpath(repo, "src", "sub", "m100.jl"))
            Pharos.refresh!(g)
            @test g.index !== nothing
            fresh_idx = Pharos._build_inverted_index(g.files)
            @test g.index.defs_exact == fresh_idx.defs_exact
            @test g.index.defs_lower == fresh_idx.defs_lower
            @test g.index.calls_exact == fresh_idx.calls_exact
            @test g.index.refs_exact == fresh_idx.refs_exact
            @test length(Pharos.definitions(g, "added_after_index")) == 1
            @test length(Pharos.callers(g, "added_after_index")) == 1
            @test isempty(Pharos.definitions(g, "solve_step_100"))
        finally
            rm(repo; recursive=true, force=true)
        end
    end
end
