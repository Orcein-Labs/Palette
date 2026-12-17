# Runs only while the package is being precompiled. Representative turns here
# cache the native code of the whole turn path with the package, so a new
# kernel does not compile it while the model waits for the first reply: JSON
# both ways, execute's success and error paths, output capture, the deadline
# machinery and the shaping of values for the protocol.
#
# Every failure is swallowed: a workload problem must never fail the build,
# only leave some code uncompiled. Turn code runs in WorkloadScope, since
# precompilation refuses evaluation into a module this package does not own,
# and the kernel state is discarded afterwards.
baremodule WorkloadScope
using Base
_wl_ref_target(x::Int) = x + 1
end
# @compile_workload also keeps what the workload compiles in other packages'
# methods, such as JSON's parser and Base's show methods for common results.
# A bare jl_generating_output block kept only Palette's own.
@compile_workload begin
    if !(lowercase(strip(get(ENV, "PALETTE_FAST_PRECOMPILE", ""))) in ("1", "true", "yes", "on")) &&
       !(lowercase(strip(get(ENV, "PALETTE_SKIP_PRECOMPILE_WORKLOAD", ""))) in ("1", "true", "yes", "on"))
    try
        GLOBAL_STATE[] = KernelState(WorkloadScope)
        JSON.parse("""{"request_id":"1","kind":"EXECUTE","code":"1 + 1","payload":null,"timeout_s":60}"""; dicttype=Dict{String, Any})
        execute_turn("1", nothing)
        # Requests as the worker serves them: read from a pipe, answered
        # through a function. As script code, the first request compiled all
        # of this, about 1.1 s. The results are those models ask for most.
        let pipe = Base.link_pipe!(Pipe(); reader_supports_async=true, writer_supports_async=true), replies = String[]
            codes = ("1 + 1", "x = [1 2; 3 4]\nf(y) = y .+ 1\nf(x)",
                     "for i in 1:3\n    s = i\nend\nprintln(\"done\")",
                     "d = Dict(\"a\" => 1); (d, :b, 1.5, \"s\", nothing)",
                     "error(\"workload\")", "undefined_name + 1", "g(x::Int) = x\ng(\"s\")", "s = \"\$(1",
                     "\"ok\"", "readdir(tempdir())[1:0]", "ls(tempdir())[1:0]",
                     "Dict(:a => 1)", "rand(3)", "1.5")
            for (i, code) in enumerate(codes)
                request = Dict{String,Any}("request_id" => string(i), "kind" => "EXECUTE", "code" => code)
                i == 1 && (request["timeout_s"] = 60)
                println(pipe.in, JSON.json(request))
            end
            for request in (Dict("request_id" => "p", "kind" => "EXECUTE", "code" => "length(PAYLOAD[\"a\"])",
                                 "payload" => Dict("a" => "t"), "digest" => false),
                            Dict("request_id" => "o", "kind" => "OTHER", "code" => ""))
                println(pipe.in, JSON.json(request))
            end
            println(pipe.in, "not json\n")
            close(pipe.in)
            serve_requests(resp -> push!(replies, safe_json(resp)), pipe.out, () -> false, "e")
            close(pipe)
        end
        # The result's additions: the digest of long output, the jobs line, and
        # the workspace map, which opens a session's first result and took 8.7 s
        # there compiled cold.
        with_digest(repeat("   Compiling dep v0.1.0\n", 200) * "error[E0308]: mismatched types\n --> src/lib.rs:3:5\n" *
                    "a.ts(2,19): error TS2322: x\ntest t ... FAILED\n--- FAIL: TestX (0.00s)\n    x_test.go:3: m\n" *
                    "FAIL: test_a (m.T.test_a)\nFile \"m.py\", line 3, in t\nAssertionError: 1 != 2\n" *
                    "File \"a.ml\", line 1, characters 1-2:\nError: e\n  more\n✖ x (1ms)\n\e[31mred\e[0m\n")
        report_jobs(WorkloadScope)
        sprint(show, MIME"text/plain"(), stress("exit \$((STRESS_RUN % 2))"; n=4, jobs=2, seconds=10))
        let root = mktempdir()
            mkpath(joinpath(root, "src"))
            write(joinpath(root, "src", "lib.rs"), "")
            write(joinpath(root, "Cargo.toml"), "[workspace]\n")
            write(joinpath(root, "package.json"), "{\"scripts\": {\"test\": \"x\"}}")
            write(joinpath(root, "Makefile"), "build:\n\ttrue\n")
            workspace_map(root)
            try
                run(pipeline(`git -C $root init -q`; stdout=devnull, stderr=devnull))
                workspace_map(root)
            catch
            end
            rm(root; recursive=true, force=true)
        end
        # Saving and reviving state: the first snapshot of a new kernel ran
        # this code cold, and a harness closing the session right after the
        # reply killed it before it finished.
        STATE_DIR[] = mktempdir()
        # No definitions: replaying them would redefine WorkloadScope's
        # methods, which precompilation forbids.
        empty!(DEFINITION_LOG)
        snapshot_state!(6; waiting = () -> false)
        revive_state!()
        # Tool index, stubs and lookup a session starts with. Pharos
        # codegraph/definitions/callers compile on first use so HELLO and
        # `using Palette` do not pay for a lighthouse the turn never asked for.
        let root = mktempdir(), previous = WORKSPACE_ROOT[]
            try
                WORKSPACE_ROOT[] = root
                dir = mkpath(joinpath(root, ".palette", "tools"))
                code = "workload_tool(x) = x + 1\n"
                write(joinpath(dir, "workload_tool.jl"), code)
                write(joinpath(dir, "workload_tool.json"), JSON.json(Dict("name" => "workload_tool", "stage" => "project",
                    "source_sha256" => bytes2hex(sha256(code)), "evidence" => [], "signatures" => ["workload_tool(x)"], "doc" => "")))
                install_tool_stubs!(WorkloadScope)
                # Not call_tool: loading evaluates into a new module, which
                # precompilation refuses.
                tool_lookup("workload_tool")
                tool_stamps("workload_tool")
            finally
                WORKSPACE_ROOT[] = previous
                rm(root; recursive=true, force=true)
            end
        end
        let p_tmp = mktempdir(),
            old_ws_wl = WORKSPACE_ROOT[],
            old_active_cg = ACTIVE_CODEGRAPH_ROOT[],
            old_last_cg = LAST_CODEGRAPH_ROOT[]
            try
                p_repo = joinpath(p_tmp, "repo")
                mkpath(p_repo)
                write(joinpath(p_repo, "a.jl"), """
                struct S; x::Int; end
                @enum _WlTag::UInt8 begin
                    _WL_OK = 0x01
                    _WL_ALT = 0x02
                end
                f_wl(s::S) = s.x + 1
                """)
                write(joinpath(p_repo, "b.jl"), """
                @enum _WlTag _WL_DUP = 1
                g_wl_call(x) = f_wl(S(x))
                """)
                p_cache = joinpath(p_tmp, "pharos_wl.jls")
                g_wl = Pharos.load_or_build(p_repo; cache_path=p_cache)
                Pharos.load_or_build(p_repo; cache_path=p_cache)
                Pharos.definitions(g_wl, "f_wl")
                Pharos.definitions(g_wl, "_WlTag"; snippet_lines=2)
                Pharos.callers(g_wl, "missing_wl")
                Pharos.references(g_wl, ".x")
                imp_wl = Pharos.impact(g_wl, "f_wl"; max_depth=2)
                Pharos.format_impact(imp_wl)
                Pharos.dupes(g_wl)
                Pharos.find_duplicates(g_wl)
                # Warm Palette/Api codegraph path end-to-end so first user Api.codegraph skips cold JIT
                WORKSPACE_ROOT[] = p_repo
                g_api = Api.codegraph(p_repo)
                Api.codegraph(p_repo)
                empty!(CODE_GRAPHS)
                g_api2 = Api.codegraph(p_repo)
                Api.definitions("f_wl"; graph=g_api2, snippet_lines=2)
                Api.locate("f_wl"; graph=g_api2)
                Api.dupes(; graph=g_api2)
                Api.pharos_impact("f_wl"; graph=g_api2, max_depth=2)
                sprint(show, MIME"text/plain"(), g_api2)
                Pharos.refresh!(g_api2)
                patch_file(joinpath(p_repo, "a.jl"), "f_wl(s::S) = s.x + 1", "f_wl(s::S) = s.x + 2"; graph=g_api2)
                Api.audit_structs(g_api2)
                Api.sniper_tests(p_repo; changed_files=["a.jl"])
                Api.workspace_git_board(p_repo)
                Pharos.selftest_security(p_tmp)
                Api.lab()
                Api.lab(:code)
                Api.lab("grep")
                Api.lab(:definitions)
                bench_compare(x -> x + 1, x -> x + 1, 1; warmup=0, samples=2)
                Api.certify_kernel(WorkloadScope._wl_ref_target, (Int,), 1; allow_any=false, allow_alloc=false, allow_mut=false)
                try
                    Api.sandbox_eval("1 + 1"; timeout_s=15.0)
                catch
                end
                inspect_ircode(+, (Int, Int))
                inspect_effects(+, (Int, Int))
                let w_ref = Base.get_world_counter(),
                    interp_ref = _ReferenceOverlayInterpreter(REFERENCE_MT, w_ref)
                    try
                        Base.code_ircode(WorkloadScope._wl_ref_target, Tuple{Int}; world=w_ref, interp=interp_ref)
                        Base.code_ircode(_overlay_apply, Tuple{typeof(WorkloadScope._wl_ref_target), Int}; world=w_ref, interp=interp_ref)
                        Base.code_ircode(_overlay_kwapply, Tuple{@NamedTuple{a::Int}, typeof(WorkloadScope._wl_ref_target), Int}; world=w_ref, interp=interp_ref)
                    catch
                    end
                end
                branch!(:_wl_b; mod=WorkloadScope)
                branches(; mod=WorkloadScope)
                diff_branch(:_wl_b, :main; mod=WorkloadScope)
                switch_branch!(:_wl_b; mod=WorkloadScope)
                switch_branch!(:main; mod=WorkloadScope)
                merge_branch!(:_wl_b; dry_run=true, mod=WorkloadScope)
                drop_branch!(:_wl_b; mod=WorkloadScope)
            finally
                empty!(CODE_GRAPHS)
                ACTIVE_CODEGRAPH_ROOT[] = old_active_cg
                LAST_CODEGRAPH_ROOT[] = old_last_cg
                WORKSPACE_ROOT[] = old_ws_wl
                rm(p_tmp; recursive=true, force=true)
            end
        end
    catch e
        # Everything after the failing line goes uncompiled, and the kernel's first calls are slow.
        @warn "precompile workload stopped early" exception=(e, catch_backtrace())
    finally
        reset_kernel_state!(process=true)
    end
    end
    precompile(Base.open, (Base.RawFD,))
end
