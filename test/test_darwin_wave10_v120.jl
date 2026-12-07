using Test
using Palette
using SHA

@testset "Darwin Wave 10 (v1.2.0): Per-Turn, Pharos v4, Revival Cache & Bounded Logs" begin
    @testset "W10-1: /proc children walk & stat-scan parity + clean capture reuse" begin
        me = Int(getpid())
        @test Palette.descendant_pids(me) == Palette._descendant_pids_stat_scan(me)
        proc = open(`sleep 10`)
        try
            fast_pids = Palette.descendant_pids(me)
            slow_pids = Palette._descendant_pids_stat_scan(me)
            @test Int(getpid(proc)) in fast_pids
            @test fast_pids == slow_pids
            bg = Palette.background_processes()
            @test any(t -> t[1] == Int(getpid(proc)), bg)
        finally
            kill(proc)
            wait(proc)
        end

        # Normal turn rotates capture file cleanly into bounded LATE_FILES (preserving orphan late output)
        (r, _, _), out = Palette.execute_turn("println(\"w10_clean\"); 1 + 2", 10.0)
        @test r.result.success && r.result.data == 3
        @test occursin("w10_clean", out)
        @test 1 <= length(Palette.LATE_FILES) <= Palette.KEEP_LATE_FILES

        # P1-4: Nested capture_output preserves outer buffer intact
        outer_val, outer_out = Palette.capture_output() do
            println("outer-before")
            iv, iout = Palette.capture_output() do
                println("inner-line")
                42
            end
            @test iv == 42 && occursin("inner-line", iout)
            println("outer-after")
            7
        end
        @test outer_val == 7
        @test occursin("outer-before", outer_out)
        @test occursin("outer-after", outer_out)
        @test !occursin("inner-line", outer_out)
    end

    @testset "W10-2: Fused binding reflection, pruning, multi-statement provenance & bounded logs" begin
        old_state = Palette.GLOBAL_STATE[]
        try
            Palette.GLOBAL_STATE[] = Palette.KernelState()
            (r1, _, _), _ = Palette.execute_turn("""
            w10_a = 10
            w10_b = 20
            w10_c = w10_a + w10_b
            module W10SubMod
                w10_fn(x) = x + 1
            end
            w10_c
            """, 15.0)
            @test r1.result.success && r1.result.data == 30
            st = Palette.get_kernel_state()
            @test st.variables["w10_a"] == 10
            @test st.variables["w10_c"] == 30
            @test Base.invokelatest(isdefined, Core.Main, :W10SubMod)

            # Pruned state.variables (stale keys removed + reset_bindings! clears value)
            st.variables["__w10_stale_ghost__"] = 12345
            Palette.execute_turn("reset_bindings!(:w10_a); 99", 15.0)
            @test !haskey(st.variables, "__w10_stale_ghost__")
            @test st.variables["w10_a"] === nothing
            @test st.variables["w10_c"] == 30

            # P1-1: Multi-statement distinct BINDING_ORIGINS in eval_observed + non-Base user mutator in execute_turn
            Palette.eval_observed(st.eval_module, Meta.parseall("w10_obs_one = 11\nw10_obs_two = 22"))
            @test Palette.BINDING_ORIGINS[:w10_obs_one]["source_digest"] != Palette.BINDING_ORIGINS[:w10_obs_two]["source_digest"]
            (r2, _, _), _ = Palette.execute_turn("""
            w10_global_mut_fn() = (global w10_mut_target = 555)
            w10_stmt_one = 111
            w10_stmt_two = 222
            w10_global_mut_fn()
            """, 15.0)
            @test r2.result.success && r2.result.data == 555
            @test st.variables["w10_stmt_one"] == 111
            @test st.variables["w10_stmt_two"] == 222
            @test st.variables["w10_mut_target"] == 555
            @test haskey(Palette.BINDING_ORIGINS, :w10_stmt_one)
            @test haskey(Palette.BINDING_ORIGINS, :w10_stmt_two)
            @test haskey(Palette.BINDING_ORIGINS, :w10_mut_target)

            # Bounded execution_history / receipt_log preserves monotonic next_call()
            base_call = Palette.next_call()
            for i in 1:2010
                Palette._push_history!(st, Palette.ExecutionRecord(Palette.uuid4(), Palette.Dates.now(), "x = $i", true, nothing, 0.1))
                Palette._push_receipt!(st, Palette.OperationReceipt(Palette.uuid4(), Palette.Dates.now(), "ExecuteCode", Palette.OperationResult(i, true, nothing), 0.1, st.id))
            end
            @test length(st.execution_history) == Palette.MAX_KERNEL_LOG_ENTRIES
            @test length(st.receipt_log) == Palette.MAX_KERNEL_LOG_ENTRIES
            @test Palette.next_call() == base_call + 2010
        finally
            Palette.GLOBAL_STATE[] = old_state
        end
    end

    @testset "W10-3: Pharos Zero-Fork Git Clean + Empty-Dir Invalidation + v5 Fail-Closed Decode" begin
        @test Pharos.INDEX_CACHE_FORMAT == 5
        @test Pharos.INDEX_CACHE_FORMAT == Int(Pharos._INDEX_MAGIC[end])
        repo = mktempdir()
        try
            mkpath(joinpath(repo, "src"))
            mkpath(joinpath(repo, "docs"))
            write(joinpath(repo, "src", "main.jl"), "w10_hello(x) = x + 1\n")
            run(pipeline(`git -C $repo init -q`, stdout=devnull, stderr=devnull))
            run(`git -C $repo config user.name "Test"`)
            run(`git -C $repo config user.email "test@example.com"`)
            run(`git -C $repo add .`)
            run(`git -C $repo commit -q -m "init"`)

            g = Pharos.CodeGraph(repo)
            @test g.last["strategy"] == :full
            # Wait past the 20ms racy-mtime window so zero-fork fast-path runs cleanly
            sleep(0.05)
            Pharos.refresh!(g)
            @test g.last["strategy"] === :git_clean
            @test g.last["git_forks"] == 0
            @test g.last["reparsed"] == 0

            # Warm lookup builds inverted index
            @test length(Pharos.definitions(g, "w10_hello")) == 1

            # Adding a new source file inside previously empty `docs/` invalidates stat-clean
            write(joinpath(repo, "docs", "new_script.jl"), "w10_doc_fn() = w10_hello(2)\n")
            Pharos.refresh!(g)
            @test g.last["strategy"] === :git_incremental
            @test g.index !== nothing
            @test length(Pharos.definitions(g, "w10_doc_fn")) == 1
            @test length(Pharos.callers(g, "w10_hello")) == 1

            # Parity check against fresh _build_inverted_index
            fresh = Pharos._build_inverted_index(g.files)
            @test g.index.defs_exact == fresh.defs_exact
            @test g.index.defs_lower == fresh.defs_lower
            @test g.index.calls_exact == fresh.calls_exact
            @test g.index.refs_exact == fresh.refs_exact

            # Format v4 roundtrip + fail-closed OOB string-table / corrupt header checks
            cpath = joinpath(repo, ".palette", "v4_test.jls")
            Pharos.save_index(g, cpath)
            raw = read(cpath)
            reloaded = Pharos.load_index(cpath; expected_root=repo)
            @test reloaded !== nothing
            @test length(reloaded.files) == length(g.files)

            # Corrupt / legacy magic (v3, v4) -> fails closed
            for leg_ver in (0x03, 0x04)
                bad_magic = copy(raw)
                bad_magic[8] = leg_ver
                @test Pharos._decode_codegraph(bad_magic; expected_root=repo) === nothing
            end

            # Truncated payload -> fails closed
            @test Pharos._decode_codegraph(raw[1:min(end, 32)]; expected_root=repo) === nothing

            # Crafted OOB string-table index (id=2 when nstrs=1) -> fails closed
            oob_buf = UInt8[Pharos._INDEX_MAGIC...]
            append!(oob_buf, reinterpret(UInt8, [htol(UInt32(1))]))  # nstrs = 1
            append!(oob_buf, reinterpret(UInt8, [htol(UInt32(1))]))  # str len = 1
            push!(oob_buf, UInt8('a'))                               # str[1] = "a"
            append!(oob_buf, reinterpret(UInt8, [htol(UInt32(2))]))  # root id = 2 (OOB!)
            append!(oob_buf, zeros(UInt8, 64))
            @test Pharos._decode_codegraph(oob_buf; expected_root=repo) === nothing
            # P1-2: Linked git worktree (.git file + commondir/info/exclude) zero-fork fast-path
            wt_dir = joinpath(dirname(repo), "wt_" * basename(repo))
            try
                run(`git -C $repo worktree add -q $wt_dir`)
                wt_info = Pharos._resolve_git_dirs(wt_dir)
                @test wt_info !== nothing
                @test wt_info.common_dir != wt_info.git_dir
                g_wt = Pharos.CodeGraph(wt_dir)
                sleep(0.05)
                Pharos.refresh!(g_wt)
                @test g_wt.last["strategy"] === :git_clean
                @test g_wt.last["git_forks"] == 0
                # Modifying commondir/info/exclude invalidates stat-clean
                mkpath(joinpath(wt_info.common_dir, "info"))
                write(joinpath(wt_info.common_dir, "info", "exclude"), "*.tmp\n")
                @test !Pharos._stat_clean_check(g_wt, Pharos._GIT_STAT_CACHE[g_wt], time(); git_info=wt_info)
            finally
                ispath(wt_dir) && (try run(`git -C $repo worktree remove --force $wt_dir`) catch; rm(wt_dir; recursive=true, force=true) end)
            end
        finally
            rm(repo; recursive=true, force=true)
        end
    end

    @testset "W10-4: Pharos.oss_hygiene_scan detects real hygiene blockers with 0 eval" begin
        dirty = mktempdir()
        clean = mktempdir()
        try
            # Dirty repo hitting all rules + P1-5 AGPL-3.0 & a1b2c3d4-... UUID
            write(joinpath(dirty, "LICENSE"), "GNU AFFERO GENERAL PUBLIC LICENSE\nVersion 3, 19 November 2007\n")
            write(joinpath(dirty, "Project.toml"), """
            name = "DemoPkg"
            uuid = "a1b2c3d4-0000-4000-8000-000000000001"
            license = "BSL-1.1"
            authors = ["Dev <dev@local>"]

            [sources]
            Helper = {path = "../Helper"}
            """)
            write(joinpath(dirty, "README.md"), "# DemoPkg\n\n## License\nMIT License\n")
            mkpath(joinpath(dirty, "src"))
            write(joinpath(dirty, "src", "DemoPkg.jl"), """
            module DemoPkg
            const DATA_PATH = "/home/alice/secret/data.bin"
            end
            """)

            findings = Pharos.oss_hygiene_scan(dirty)
            rules = Set(f.rule for f in findings)
            @test :LICENSE_MISMATCH in rules
            @test :PLACEHOLDER_UUID in rules
            @test :LOCAL_SOURCE_PATH in rules
            @test :HARDCODED_LOCAL_PATH in rules
            @test :LOCAL_EMAIL in rules

            # Palette's own root LICENSE is AGPL-3.0 -> no LICENSE_MISMATCH on Palette repo
            pal_root = dirname(@__DIR__)
            pal_findings = Pharos.oss_hygiene_scan(pal_root)
            @test !any(f -> f.rule === :LICENSE_MISMATCH || f.rule === :MISSING_LICENSE, pal_findings)

            # Clean OSS repo -> zero findings
            write(joinpath(clean, "LICENSE"), "MIT License\n\nPermission is hereby granted, free of charge\n")
            write(joinpath(clean, "Project.toml"), """
            name = "CleanPkg"
            uuid = "7a1d2c3b-4e5f-4a6b-8c9d-0e1f2a3b4c5d"
            license = "MIT"
            """)
            write(joinpath(clean, "README.md"), "# CleanPkg\n\n## License\nMIT License\n")
            mkpath(joinpath(clean, "src"))
            write(joinpath(clean, "src", "CleanPkg.jl"), "module CleanPkg\nf(x) = x + 1\nend\n")
            @test isempty(Pharos.oss_hygiene_scan(clean))

            # Missing license flagged
            rm(joinpath(clean, "LICENSE"))
            miss_findings = Pharos.oss_hygiene_scan(clean)
            @test any(f -> f.rule === :MISSING_LICENSE, miss_findings)
        finally
            rm(dirty; recursive=true, force=true)
            rm(clean; recursive=true, force=true)
        end
    end

    @testset "W10-5: Per-group snapshot cache preserves mutations + lazy @doc load" begin
        ws = mktempdir()
        st = mktempdir()
        old_ws, old_st = Palette.WORKSPACE_ROOT[], Palette.STATE_DIR[]
        old_gs = Palette.GLOBAL_STATE[]
        try
            Palette.WORKSPACE_ROOT[] = ws
            Palette.STATE_DIR[] = st
            Palette.GLOBAL_STATE[] = Palette.KernelState()

            # Turn 1 creates large immutable-element array & mutable helper
            Palette.execute_turn("big_vec = collect(1:200_000); mut_helper!() = push!(big_vec, 999); length(big_vec)", 15.0)
            c1 = Palette._total_executions(Palette.get_kernel_state())
            m1 = Palette.snapshot_state!(c1)
            @test m1 !== nothing

            # Turn 2: pure unreferenced turn MUST hit _GROUP_SNAPSHOT_CACHE on big_vec
            hits_before = Palette._GROUP_SNAPSHOT_CACHE_HITS[]
            Palette.execute_turn("w10_unrelated = 5", 15.0)
            c2 = Palette._total_executions(Palette.get_kernel_state())
            m2 = Palette.snapshot_state!(c2)
            @test m2 !== nothing
            @test m2["call"] == c2
            @test Palette._GROUP_SNAPSHOT_CACHE_HITS[] > hits_before

            # Turn 3: calling mut_helper! MUST invalidate cache and snapshot 200_001 elements!
            Palette.execute_turn("mut_helper!(); length(big_vec)", 15.0)
            c3 = Palette._total_executions(Palette.get_kernel_state())
            m3 = Palette.snapshot_state!(c3)
            @test m3 !== nothing

            # P1-3: Skipped snapshot after mutation MUST NOT allow subsequent pure turn to reuse older cached data
            Palette.execute_turn("push!(big_vec, 1001); length(big_vec)", 15.0)
            # Deliberately skip snapshot_state! for call 4 (LAST_SAVED_CALL[] stays c3)
            Palette.execute_turn("1 + 1", 15.0)
            c5 = Palette._total_executions(Palette.get_kernel_state())
            m5 = Palette.snapshot_state!(c5)
            @test m5 !== nothing

            Palette.GLOBAL_STATE[] = Palette.KernelState()
            Palette.revive_state!()
            rev_mod = Palette.get_kernel_state().eval_module
            rev_vec = Base.invokelatest(getglobal, rev_mod, :big_vec)
            @test length(rev_vec) == 200_002 && rev_vec[end-1] == 999 && rev_vec[end] == 1001

            # HI-Claude Blocker #1 regressions: indirect mutations via generator/for/getproperty/collect MUST NOT hit stale cache!
            for (label, setup_code, mut_code, expected) in (
                ("comprehension", "v_ind = [1]; gen_ind = (push!(v_ind, i) for i in 2:2); 0", "[y for y in gen_ind]", [1, 2]),
                ("for_loop",      "v_ind = [1]; gen_ind = (push!(v_ind, i) for i in 2:2); 0", "for y in gen_ind end", [1, 2]),
                ("getproperty",   "v_ind = [1]; struct _W10PropMut; end; Base.getproperty(::_W10PropMut, ::Symbol) = (push!(v_ind, 7); 7); s_ind = _W10PropMut(); 0", "s_ind.a", [1, 7]),
                ("collect_gen",   "v_ind = [1]; gen_ind = (push!(v_ind, i) for i in 2:2); 0", "collect(gen_ind)", [1, 2]),
            )
                sub_ws = mktempdir(); sub_st = mktempdir()
                try
                    Palette.WORKSPACE_ROOT[] = sub_ws; Palette.STATE_DIR[] = sub_st
                    Palette.GLOBAL_STATE[] = Palette.KernelState(); Palette._clear_snapshot_caches!()
                    Palette.execute_turn(setup_code, 15.0)
                    Palette.snapshot_state!(Palette._total_executions(Palette.get_kernel_state()))
                    Palette.execute_turn(mut_code, 15.0)
                    @test !Palette._LAST_TURN_PURE_NO_USER[]
                    Palette.snapshot_state!(Palette._total_executions(Palette.get_kernel_state()))
                    Palette.GLOBAL_STATE[] = Palette.KernelState(); Palette.revive_state!()
                    rev_v = Base.invokelatest(getglobal, Palette.get_kernel_state().eval_module, :v_ind)
                    @test rev_v == expected
                finally
                    rm(sub_ws; recursive=true, force=true)
                    rm(sub_st; recursive=true, force=true)
                end
            end

            # HI-Claude Blocker #2 regressions: orphaned background process late output MUST be preserved & labelled!
            Palette.WORKSPACE_ROOT[] = ws; Palette.STATE_DIR[] = st
            Palette.GLOBAL_STATE[] = Palette.KernelState()
            Palette.execute_turn("1 + 1", 15.0)
            Palette.execute_turn(raw"""run(`sh -c "true"`); :prewarmed""", 30.0)
            _, out_spawn_a = Palette.execute_turn(raw"""run(`sh -c "(sleep 1; echo W10_LATE_MARKER_A) &"`); :spawned""", 15.0)
            @test !occursin("W10_LATE_MARKER_A", out_spawn_a)
            sleep(2.0)
            _, out_after_a = Palette.execute_turn("1 + 1", 15.0)
            @test occursin("background output since the last call", out_after_a)
            @test occursin("W10_LATE_MARKER_A", out_after_a)

            _, out_spawn_b = Palette.execute_turn(raw"""run(`sh -c "(sleep 1; echo W10_LATE_MARKER_B) &"`); :spawned""", 15.0)
            @test !occursin("W10_LATE_MARKER_B", out_spawn_b)
            _, out_during_b = Palette.execute_turn("sleep(2.0); 3 + 3", 15.0)
            @test !occursin("W10_LATE_MARKER_B", out_during_b)
            _, out_next_b = Palette.execute_turn("1 + 1", 15.0)
            @test occursin("background output since the last call", out_next_b)
            @test occursin("W10_LATE_MARKER_B", out_next_b)

            # Lazy @doc rendering
            (r_doc, _, _), _ = Palette.execute_turn("string(@doc sum)", 15.0)
            @test r_doc.result.success
            @test occursin("sum", string(r_doc.result.data))
        finally
            Palette.WORKSPACE_ROOT[] = old_ws
            Palette.STATE_DIR[] = old_st
            Palette.GLOBAL_STATE[] = old_gs
            Palette._clear_snapshot_caches!()
            rm(ws; recursive=true, force=true)
            rm(st; recursive=true, force=true)
        end
    end

    @testset "W10-6: PaletteOrceinCoreExt [weakdeps] unloaded graceful fallback & Api.lab()" begin
        @test !Palette.orceincore_available()
        @test !Api.orceincore_available()

        expected_msg = "Load OrceinCore (using OrceinCore) to enable @omniscient / @physics_warp"
        @test Palette.omniscient() == expected_msg
        @test Api.omniscient(:tape) == expected_msg
        @test Palette.physics_warp() == expected_msg
        @test Api.physics_warp(:rounding_microscope, sin, 1.0) == expected_msg
        @test Palette.bind_orceincore!(Palette.get_kernel_state().eval_module) === nothing

        # Idempotency & `using`-conflict safety for shared _bind_if_undef! / _bind_const_if_undef! helpers
        m_bind = Module(:_W10OrceinBindIdempotencyTest)
        @test Palette._bind_const_if_undef!(m_bind, :_w10_fn, sin) === nothing
        @test Base.invokelatest(isconst, m_bind, :_w10_fn)
        @test Base.invokelatest(getglobal, m_bind, :_w10_fn) === sin
        @test Palette._bind_const_if_undef!(m_bind, :_w10_fn, cos) === nothing
        @test Base.invokelatest(getglobal, m_bind, :_w10_fn) === sin
        @test Palette._bind_if_undef!(m_bind, :sin, :(sin(x) = 42)) === nothing
        @test Base.invokelatest(getglobal, m_bind, :sin) === Base.sin

        # In-turn unloaded fallback through Api
        old_state = Palette.GLOBAL_STATE[]
        try
            Palette.GLOBAL_STATE[] = Palette.KernelState()
            (r_avail, _, _), _ = Palette.execute_turn("Api.orceincore_available()", 10.0)
            @test r_avail.result.success && r_avail.result.data === false
            (r_omni, _, _), _ = Palette.execute_turn("Api.omniscient(:tape)", 10.0)
            @test r_omni.result.success && r_omni.result.data == expected_msg
            (r_warp, _, _), _ = Palette.execute_turn("Api.physics_warp(:rounding_microscope, sin, 1.0)", 10.0)
            @test r_warp.result.success && r_warp.result.data == expected_msg
        finally
            Palette.GLOBAL_STATE[] = old_state
        end

        # Verify weakdep-only Project.toml contract (zero extra hard deps!)
        proj = Base.parsed_toml(joinpath(dirname(@__DIR__), "Project.toml"))
        @test !haskey(get(proj, "deps", Dict{String, Any}()), "OrceinCore")
        @test get(get(proj, "weakdeps", Dict{String, Any}()), "OrceinCore", nothing) == "a7e4c1d0-9b3f-4e2a-8c6d-1f5a90b2e4c7"
        @test get(get(proj, "extensions", Dict{String, Any}()), "PaletteOrceinCoreExt", nothing) == "OrceinCore"

        # Api.lab() indexes & surfaces new optional OrceinCore hooks cleanly
        Palette._clear_lab_cache!()
        @test occursin("omniscient", Api.lab("omniscient"))
        @test occursin("physics_warp", Api.lab("warp"))
        @test occursin("orceincore_available", Api.lab("orcein"))
        for sym in (:orceincore_available, :omniscient, :physics_warp)
            card = Api.lab(sym)
            @test occursin("Signatures:", card)
            @test occursin("Recipe:", card)
            @test occursin("Gotcha:", card)
        end
    end
end
