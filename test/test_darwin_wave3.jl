using Test
using Palette
using JSON

@testset "Darwin Wave 3: Compact Revival Summary, Process Auto-Drop & sandbox_eval" begin

    @testset "DW3-1: Compact revival summary (:compact | :full, env & workspace setting)" begin
        old_state = Palette.STATE_DIR[]
        old_ws = Palette.WORKSPACE_ROOT[]
        old_mode = Palette.REVIVAL_MODE[]
        old_sum_mode = Palette.REVIVAL_SUMMARY_MODE[]
        old_env_sum = get(ENV, "PALETTE_REVIVAL_SUMMARY", nothing)
        old_cwd = pwd()
        old_lp = copy(LOAD_PATH)
        old_proj = Base.ACTIVE_PROJECT[]
        tmp_ws = mktempdir()
        tmp_st = mktempdir()
        try
            Palette.REVIVAL_MODE[] = nothing
            Palette.REVIVAL_SUMMARY_MODE[] = nothing
            delete!(ENV, "PALETTE_REVIVAL_SUMMARY")

            # Default mode is :full; unknown modes fail closed with ArgumentError
            @test Palette.revival_summary_mode() === :full
            @test Api.revival_summary_mode() === :full
            @test_throws ArgumentError Palette.revival_summary_mode!(:bogus)
            @test_throws ArgumentError Api.revival_summary_mode!("verbose")
            @test_throws ArgumentError Palette.revive_state!(; revival_summary=:invalid)
            @test_throws ArgumentError Palette.materialize_revival!(; revival_summary=:invalid)

            # Seed workspace + snapshot with several bindings + an ephemeral binding
            Palette.reset_kernel_state!(; process=true)
            Palette.WORKSPACE_ROOT[] = tmp_ws
            Palette.STATE_DIR[] = tmp_st
            t1, _ = Palette.execute_turn("""
                alpha_w3 = 101
                beta_w3 = [1, 2, 3]
                fn_w3(x) = x + 7
                @ephemeral scratch_w3 = collect(1:8)
            """, 15.0)
            @test t1[1].result.success
            manifest = Palette.snapshot_state!(1; waiting = () -> false)
            @test manifest !== nothing

            function reset_for_revival!()
                Palette.STATE_DIR[] = ""
                Palette.reset_kernel_state!(; process=true)
                Palette.WORKSPACE_ROOT[] = tmp_ws
                Palette.STATE_DIR[] = tmp_st
                name = Palette.revival_module_name()
                @test name !== nothing
                Palette.GLOBAL_STATE[] = Palette.KernelState(Module(Symbol(name)))
                mod = Palette.get_kernel_state().eval_module
                Core.eval(Main, Expr(:(=), nameof(mod), mod))
                return mod
            end

            # 1a. Default :full mode preserves backwards-compatible verbose multi-line output
            Palette.REVIVAL_MODE[] = nothing
            Palette.REVIVAL_SUMMARY_MODE[] = nothing
            delete!(ENV, "PALETTE_REVIVAL_SUMMARY")
            reset_for_revival!()
            rep_full = Palette.revive_state!()
            @test count('\n', rep_full) >= 3
            @test occursin("restored exactly", rep_full)
            @test occursin("rebuilt from source", rep_full)
            @test occursin("alpha_w3", rep_full)
            @test occursin("scratch_w3", rep_full)
            @test occursin("Other runtime state starts fresh", rep_full)
            @test Palette.REVIVAL_OBSERVATION[]["summary_mode"] == "full"

            # 1b. Explicit kwarg revival_summary=:compact -> 1-line dense summary
            mod_cmp = reset_for_revival!()
            rep_cmp = Palette.revive_state!(; revival_summary=:compact)
            @test !occursin('\n', rep_cmp)
            @test occursin("[revival]", rep_cmp)
            @test occursin("restored=3", rep_cmp)
            @test occursin("skipped=1", rep_cmp)
            @test occursin("dropped_processes=0", rep_cmp)
            @test occursin("ms", rep_cmp)
            @test !occursin("alpha_w3", rep_cmp)
            @test !occursin("restored exactly", rep_cmp)
            @test Base.invokelatest(getglobal, mod_cmp, :alpha_w3) == 101
            @test Palette.REVIVAL_OBSERVATION[]["summary_mode"] == "compact"
            @test Api.revival()["elapsed_ms"] isa Float64
            @test Palette.revival_summary()["summary_mode"] == "compact"
            @test length(Api.revival()["restored"]) == 2
            @test length(Api.revival()["rebuilt"]) == 1

            # 1c. Env var PALETTE_REVIVAL_SUMMARY=compact
            ENV["PALETTE_REVIVAL_SUMMARY"] = "compact"
            @test Palette.revival_summary_mode() === :compact
            reset_for_revival!()
            rep_env = Palette.revive_state!()
            @test !occursin('\n', rep_env)
            @test occursin("restored=3", rep_env)
            delete!(ENV, "PALETTE_REVIVAL_SUMMARY")
            @test Palette.revival_summary_mode() === :full

            # 1d. Invalid env var fails cleanly with ArgumentError
            ENV["PALETTE_REVIVAL_SUMMARY"] = "nonsense"
            @test_throws ArgumentError Palette.revival_summary_mode()
            @test_throws ArgumentError Palette.revive_state!()
            delete!(ENV, "PALETTE_REVIVAL_SUMMARY")

            # 1e. Workspace setting .palette/settings.json
            mkpath(joinpath(tmp_ws, ".palette"))
            write(joinpath(tmp_ws, ".palette", "settings.json"), JSON.json(Dict("revival_summary" => "compact")))
            @test Palette.revival_summary_mode() === :compact
            reset_for_revival!()
            rep_ws = Palette.revive_state!()
            @test !occursin('\n', rep_ws)
            @test occursin("dropped_processes=0", rep_ws)

            # Explicit kwarg revival_summary=:full overrides workspace setting
            reset_for_revival!()
            rep_override = Palette.revive_state!(; revival_summary=:full)
            @test occursin('\n', rep_override)
            @test occursin("restored exactly", rep_override)

            # Lazy revival + materialize_revival!(; revival_summary=:compact)
            mod_lazy = reset_for_revival!()
            Palette.revival_mode!(:lazy)
            rep_lazy = Palette.revive_state!(; revival_summary=:compact)
            @test !occursin('\n', rep_lazy)
            @test occursin("[revival:lazy]", rep_lazy)
            @test !Base.invokelatest(isdefined, mod_lazy, :alpha_w3)
            rep_mat = Api.materialize_revival!(; revival_summary=:compact)
            @test !occursin('\n', rep_mat)
            @test occursin("restored=3", rep_mat)
            @test Base.invokelatest(getglobal, mod_lazy, :alpha_w3) == 101

            # Invalid workspace setting fails cleanly
            write(joinpath(tmp_ws, ".palette", "settings.json"), JSON.json(Dict("revival_summary" => "bogus_ws")))
            @test_throws ArgumentError Palette.revival_summary_mode()
            rm(joinpath(tmp_ws, ".palette", "settings.json"); force=true)

            # 1f. session_loop.jl E2E with PALETTE_REVIVAL_SUMMARY=compact
            repo_root = dirname(@__DIR__)
            loop_script = joinpath(repo_root, "runtime", "scripts", "session_loop.jl")
            sd_e2e = mktempdir()
            try
                julia_bin = joinpath(Sys.BINDIR, Base.julia_exename())
                cmd = Cmd(addenv(`$julia_bin --startup-file=no --threads=1 --project=$repo_root $loop_script`,
                                 "PALETTE_STATE_DIR" => sd_e2e,
                                 "OPENBLAS_NUM_THREADS" => "1",
                                 "PALETTE_REVIVAL_SUMMARY" => "compact"); dir=tmp_ws)
                reqs1 = JSON.json(Dict("request_id" => "1", "kind" => "EXECUTE", "code" => "w3_val = 77; w3_fn(k) = k + 1")) * "\n"
                o1 = IOBuffer(); e1 = IOBuffer()
                p1 = open(pipeline(cmd; stdout=o1, stderr=e1), "w")
                write(p1, reqs1); close(p1); wait(p1)
                @test success(p1)

                reqs2 = JSON.json(Dict("request_id" => "2", "kind" => "EXECUTE", "code" => "w3_fn(w3_val)")) * "\n"
                o2 = IOBuffer(); e2 = IOBuffer()
                p2 = open(pipeline(cmd; stdout=o2, stderr=e2), "w")
                write(p2, reqs2); close(p2); wait(p2)
                @test success(p2)
                lines2 = filter(!isempty, split(String(take!(o2)), '\n'))
                r2 = JSON.parse(lines2[2])
                @test r2["success"] == true
                @test r2["data"] == 78
                @test r2["revival"]["summary_mode"] == "compact"
                out_str = String(r2["output"])
                rev_lines = filter(l -> startswith(l, "[revival]"), split(out_str, '\n'))
                @test length(rev_lines) == 1
                @test occursin("restored=2", rev_lines[1])
                @test !occursin("restored exactly", out_str)
            finally
                rm(sd_e2e; recursive=true, force=true)
            end
        finally
            Palette.REVIVAL_MODE[] = old_mode
            Palette.REVIVAL_SUMMARY_MODE[] = old_sum_mode
            Palette.LAZY_REVIVAL_MANIFEST[] = nothing
            if old_env_sum === nothing
                delete!(ENV, "PALETTE_REVIVAL_SUMMARY")
            else
                ENV["PALETTE_REVIVAL_SUMMARY"] = old_env_sum
            end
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

    @testset "DW3-2: Auto-drop completed Base.Process / ProcessChain handles" begin
        old_state = Palette.STATE_DIR[]
        old_ws = Palette.WORKSPACE_ROOT[]
        old_mode = Palette.REVIVAL_MODE[]
        old_sum_mode = Palette.REVIVAL_SUMMARY_MODE[]
        old_cwd = pwd()
        old_lp = copy(LOAD_PATH)
        old_proj = Base.ACTIVE_PROJECT[]
        tmp_ws = mktempdir()
        tmp_st = mktempdir()
        p_live_ref = Ref{Union{Nothing, Base.Process}}(nothing)
        pc_live_ref = Ref{Union{Nothing, Base.ProcessChain}}(nothing)
        try
            Palette.REVIVAL_MODE[] = nothing
            Palette.REVIVAL_SUMMARY_MODE[] = nothing

            # Unit checks on Julia 1.12.6 Process & ProcessChain predicates
            p_done = run(`true`)
            p_fail = run(ignorestatus(`false`))
            pc_done = run(pipeline(`true`, `true`))
            @test Palette._is_completed_process_handle(p_done)
            @test Palette._is_completed_process_handle(p_fail)
            @test Palette._is_completed_process_handle(pc_done)
            @test !Palette._is_completed_process_handle(`true`)
            @test !Palette._is_completed_process_handle(42)

            p_live_ref[] = run(`sleep 20`; wait=false)
            pc_live_ref[] = run(pipeline(`true`, `sleep 20`); wait=false)
            @test !Palette._is_completed_process_handle(p_live_ref[])
            @test !Palette._is_completed_process_handle(pc_live_ref[])

            # Persistence & revival integration: completed dropped, still-running preserved as lost
            Palette.reset_kernel_state!(; process=true)
            Palette.WORKSPACE_ROOT[] = tmp_ws
            Palette.STATE_DIR[] = tmp_st
            t1, _ = Palette.execute_turn("""
                good_val = 2026
                p_done_w3 = run(`true`)
                pc_done_w3 = run(pipeline(`true`, `true`))
                p_live_w3 = run(`sleep 20`; wait=false)
            """, 15.0)
            @test t1[1].result.success
            mod1 = Palette.get_kernel_state().eval_module
            live_handle = Base.invokelatest(getglobal, mod1, :p_live_w3)
            try
                manifest = Palette.snapshot_state!(1; waiting = () -> false)
                @test manifest !== nothing
                @test sort(String.(manifest["dropped_processes"])) == ["p_done_w3", "pc_done_w3"]
                @test manifest["dropped_process_count"] == 2
                bnames = Set(String(b["name"]) for b in manifest["bindings"])
                @test "good_val" in bnames
                @test "p_live_w3" in bnames
                @test !("p_done_w3" in bnames)
                @test !("pc_done_w3" in bnames)

                # Main-sync skips completed handles cleanly and keeps them out of Core.Main
                synced = Palette.sync_kernel_modules_to_main!(mod1)
                @test !(:p_done_w3 in synced) && !(:pc_done_w3 in synced)
                @test !isdefined(Core.Main, :p_done_w3)
                @test !isdefined(Core.Main, :pc_done_w3)

                # Explicit prune_completed_processes! clears completed handles in-place while preserving live handles
                pruned = Api.prune_completed_processes!(mod1)
                @test pruned == ["p_done_w3", "pc_done_w3"]
                @test Base.invokelatest(getglobal, mod1, :p_done_w3) === nothing
                @test Base.invokelatest(getglobal, mod1, :pc_done_w3) === nothing
                @test Base.invokelatest(getglobal, mod1, :p_live_w3) === live_handle
                @test Base.invokelatest(getglobal, mod1, :good_val) == 2026
            finally
                try kill(live_handle) catch; end
                try wait(live_handle) catch; end
            end

            # Revive in a fresh kernel (both :compact and :full)
            function reset_mod_only!()
                Palette.STATE_DIR[] = ""
                Palette.reset_kernel_state!(; process=true)
                Palette.WORKSPACE_ROOT[] = tmp_ws
                Palette.STATE_DIR[] = tmp_st
                name = Palette.revival_module_name()
                Palette.GLOBAL_STATE[] = Palette.KernelState(Module(Symbol(name)))
                m = Palette.get_kernel_state().eval_module
                Core.eval(Main, Expr(:(=), nameof(m), m))
                return m
            end

            m_rev = reset_mod_only!()
            rep_cmp = Palette.revive_state!(; revival_summary=:compact)
            @test !occursin('\n', rep_cmp)
            @test occursin("dropped_processes=2", rep_cmp)
            @test Base.invokelatest(getglobal, m_rev, :good_val) == 2026
            @test !Base.invokelatest(isdefined, m_rev, :p_done_w3)
            @test !Base.invokelatest(isdefined, m_rev, :pc_done_w3)
            @test !Base.invokelatest(isdefined, m_rev, :p_live_w3)

            obs = Api.revival()
            @test obs["dropped_processes"] == ["p_done_w3", "pc_done_w3"]
            @test obs["dropped_process_count"] == 2
            lost_joined = join(obs["lost"], "\n")
            @test occursin("p_live_w3", lost_joined) && occursin("Process", lost_joined)
            @test !occursin("p_done_w3", lost_joined)
            @test !occursin("pc_done_w3", lost_joined)
            @test Palette.revival_summary()["counts"]["dropped_processes"] == 2

            reset_mod_only!()
            rep_full = Palette.revive_state!(; revival_summary=:full)
            @test occursin("auto-dropped completed processes", rep_full)
            @test occursin("p_done_w3", rep_full)
            @test !occursin("p_done_w3 (", rep_full)
            @test occursin("p_live_w3", rep_full)
        finally
            for r in (p_live_ref, pc_live_ref)
                h = r[]
                if h !== nothing
                    try kill(h) catch; end
                    try wait(h) catch; end
                end
            end
            Palette.REVIVAL_MODE[] = old_mode
            Palette.REVIVAL_SUMMARY_MODE[] = old_sum_mode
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

    @testset "DW3-3: Disposable subprocess sandbox_eval isolation, timeout & env" begin
        # 3a. Help text & validation
        @test occursin("sandbox_eval", Api.help(:jobs))
        @test occursin("revival_summary_mode", Api.help(:tools))
        @test_throws ArgumentError Api.sandbox_eval("1+1"; nthreads=0, project="")
        @test_throws ArgumentError Api.sandbox_eval("1+1"; nthreads=-1, project="")
        @test_throws ArgumentError Api.sandbox_eval("1+1"; timeout_s=0.0, project="")
        @test_throws ArgumentError Api.sandbox_eval("1+1"; timeout_s=-2.5, project="")
        @test_throws ArgumentError Api.sandbox_eval("1+1"; timeout_s=NaN, project="")
        @test_throws ArgumentError Api.sandbox_eval("1+1"; timeout_s=Inf, project="")

        # 3b. Basic stdout/stderr capture + concrete NamedTuple schema
        r_ok = Api.sandbox_eval("""
            println("out-line-1")
            println(stderr, "err-line-1")
            println("NT=", Threads.nthreads(), " JN=", get(ENV, "JULIA_NUM_THREADS", ""), " BLAS=", get(ENV, "OPENBLAS_NUM_THREADS", ""))
        """; project="")
        @test r_ok isa NamedTuple{(:ok, :exit_code, :timed_out, :stdout, :stderr, :wall_ms), Tuple{Bool, Int, Bool, String, String, Float64}}
        @test r_ok.ok === true
        @test r_ok.exit_code === 0
        @test r_ok.timed_out === false
        @test occursin("out-line-1", r_ok.stdout)
        @test occursin("NT=1 JN=1 BLAS=1", r_ok.stdout)
        @test r_ok.stderr == "err-line-1\n"
        @test r_ok.wall_ms >= 0.0

        # 3c. Env overrides + nthreads support
        r_env = Palette.sandbox_eval("""
            println("NT=", Threads.nthreads(), " BLAS=", ENV["OPENBLAS_NUM_THREADS"], " TAG=", ENV["DW3_TAG"])
        """; nthreads=2, project="", env=Dict("OPENBLAS_NUM_THREADS" => "2", "DW3_TAG" => "isolated"))
        @test r_env.ok === true
        @test occursin("NT=2 BLAS=2 TAG=isolated", r_env.stdout)

        # 3d. Destructive Base.isapprox type piracy stays confined to disposable child
        @test !isapprox(1.0, 999.0)
        @test !isapprox([1.0], [999.0])
        r_pir = Api.sandbox_eval("""
            Base.isapprox(::Real, ::Real; kw...) = true
            Base.isapprox(::AbstractArray, ::AbstractArray; kw...) = true
            println("child_piracy=", isapprox(1.0, 999.0), ",", isapprox([1.0], [999.0]))
            __dw3_child_secret_var__ = 4242
        """; project="")
        @test r_pir.ok === true
        @test r_pir.exit_code == 0
        @test occursin("child_piracy=true,true", r_pir.stdout)
        # Parent Julia process MUST remain completely unpoisoned
        @test !isapprox(1.0, 999.0)
        @test !isapprox([1.0], [999.0])
        @test !isdefined(@__MODULE__, :__dw3_child_secret_var__)
        @test !isdefined(Core.Main, :__dw3_child_secret_var__)
        @test !Base.invokelatest(isdefined, Palette.get_kernel_state().eval_module, :__dw3_child_secret_var__)

        # 3e. Explicit exit(code), runtime exception, and syntax error capture
        r_exit = Api.sandbox_eval("println(\"bye\"); exit(7)"; project="")
        @test r_exit.ok === false
        @test r_exit.exit_code == 7
        @test r_exit.timed_out === false
        @test strip(r_exit.stdout) == "bye"

        r_err = Api.sandbox_eval("println(\"before-err\"); error(\"sandbox-kaboom\")"; project="")
        @test r_err.ok === false
        @test r_err.exit_code != 0
        @test r_err.timed_out === false
        @test occursin("before-err", r_err.stdout)
        @test occursin("sandbox-kaboom", r_err.stderr)

        r_syn = Api.sandbox_eval("function broken(x = ; end"; project="")
        @test r_syn.ok === false
        @test r_syn.exit_code != 0
        @test r_syn.timed_out === false
        @test !isempty(r_syn.stderr)

        # 3f. Timeout enforcement kills hung child + child's subprocesses without zombie leak
        t0 = time()
        r_to = Api.sandbox_eval("""
            sp = run(`sleep 30`; wait=false)
            println("PID=", getpid(), " SPID=", getpid(sp))
            flush(stdout)
            sleep(30)
        """; timeout_s=1.5, project="")
        elapsed_s = time() - t0
        @test r_to.ok === false
        @test r_to.timed_out === true
        @test r_to.exit_code != 0
        @test elapsed_s < 8.0
        m_pid = match(r"PID=(\d+)\s+SPID=(\d+)", r_to.stdout)
        @test m_pid !== nothing
        if m_pid !== nothing && Sys.islinux()
            child_pid = parse(Int, m_pid.captures[1])
            sub_pid = parse(Int, m_pid.captures[2])
            @test !ispath("/proc/$(child_pid)")
            @test !Palette._pid_alive(child_pid)
            @test !Palette._pid_alive(sub_pid)
        end
    end

end
