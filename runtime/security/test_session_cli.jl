#!/usr/bin/env julia
# Real stdio CLI tests, including persistent state and scratch calls
# (ported from runtime/security/test_session_cli.py).
#
# Julia subprocesses must not inherit this process's stdin: inheriting stdin
# breaks later CLI requests, even when the first scratch request succeeds.
# Run directly with: julia --startup-file=no runtime/security/test_session_cli.jl

using Test
using Sockets
using UUIDs

include(joinpath(@__DIR__, "security_harness.jl"))
using .SecurityHarness
using .SecurityHarness.HostAdapter: host_bin, session_cmd

function _require_env()
    has_bwrap() || throw(SuiteSkip("bubblewrap (bwrap) not found on PATH"))
    isdir(project_dir()) || throw(SuiteSkip("no Julia dev project at $(project_dir())"))
end

function _host_processes_with(marker::AbstractString)::Vector{String}
    found = String[]
    for pid in readdir("/proc")
        all(isdigit, pid) || continue
        bytes = try
            read(joinpath("/proc", pid, "cmdline"))
        catch
            continue
        end
        cmd = String(UInt8[b == 0x00 ? UInt8(' ') : b for b in bytes])
        occursin(marker, cmd) && push!(found, cmd)
    end
    return found
end

function _descendant_code(marker::AbstractString, body::AbstractString)::String
    return "mk = string(\"$(marker[1:6])\", \"$(marker[7:end])\"); desc = \"sleep 300; : \$mk\"; " * body
end

const _DAEMON_PY =
    "import os, signal\n" *
    "if os.fork(): os._exit(0)\n" *
    "os.setsid()\n" *
    "if os.fork(): os._exit(0)\n" *
    "signal.signal(signal.SIGTERM, signal.SIG_IGN); signal.signal(signal.SIGHUP, signal.SIG_IGN)\n" *
    "os.chdir('/')\n" *
    "for f in (0, 1, 2): os.close(f)\n" *
    "os.execvp('bash', ['bash', '-c', os.environ['D']])\n"

const _ESCAPE_ATTEMPTS =
    "run(`bash -c \$desc`; wait=false); " *
    "bash(\"(setsid nohup bash -c \\\"trap '' TERM HUP INT; \$desc\\\" >/dev/null 2>&1 &)\"); " *
    "run(pipeline(`bash -c \$desc`; stdout=stdout, stderr=stderr); wait=false); " *
    "write(\"d.py\", " * Json.stringify(_DAEMON_PY) * "); run(addenv(`python3 d.py`, \"D\" => desc)); "

const _COUNT_INSIDE =
    "sleep(1.0); count(p -> occursin(mk, try read(\"/proc/\$p/cmdline\", String) catch; \"\" end), " *
    "filter(p -> all(isdigit, p), readdir(\"/proc\")))"

function _count_occurrences(haystack::AbstractString, needle::AbstractString)::Int
    n = 0
    idx = firstindex(haystack)
    while true
        r = findnext(needle, haystack, idx)
        r === nothing && break
        n += 1
        idx = nextind(haystack, last(r))
        idx > lastindex(haystack) && break
    end
    return n
end

function _with_task_workspace(f::Function)
    _require_env()
    ws = mktempdir(; prefix = "palette-cli-task-")
    try
        write(joinpath(ws, "marker.txt"), "from-host")
        return f(ws)
    finally
        rm(ws; recursive = true, force = true)
    end
end

struct CliSessionCtx
    task_workspace::String
    proc::Proc.ProcHandle
    hello::Dict{String, Any}
end

function _close_proc(h::Proc.ProcHandle; wait_timeout_s::Real = 10.0)
    try
        Proc.close_stdin(h)
    catch
    end
    r = Proc.wait_exit(h; timeout_s = wait_timeout_s)
    if Proc.is_running(h)
        try
            Proc.kill_proc(h)
            Proc.wait_exit(h; timeout_s = 10.0)
        catch
        end
    end
    return r
end

function _with_cli_session(f::Function)
    _require_env()
    ws = mktempdir(; prefix = "palette-cli-task-")
    proc = nothing
    try
        write(joinpath(ws, "marker.txt"), "from-host")
        argv = vcat(session_cmd(), [
            "--project-dir", project_dir(),
            "--ceiling", "{}",
            "--workspace-dir", ws,
            "--turn-timeout", "20",
            "--max-turn-timeout", "40",
        ])
        proc = Proc.spawn(Cmd(argv))
        hello_line = Proc.read_line(proc; timeout_s = 60.0)
        @test hello_line !== nothing && !isempty(hello_line)
        hello = Json.parse(String(hello_line))
        @test get(hello, "kind", "") == "HELLO"
        ctx = CliSessionCtx(ws, proc, hello)
        return f(ctx)
    finally
        if proc !== nothing
            _close_proc(proc; wait_timeout_s = 10.0)
        end
        rm(ws; recursive = true, force = true)
    end
end

function _turn(ctx::CliSessionCtx, code::AbstractString; request_id::AbstractString = "1", extra...)
    req = Dict{String, Any}("request_id" => String(request_id), "code" => String(code))
    for (k, v) in extra
        req[string(k)] = v
    end
    Proc.write_line(ctx.proc, Json.stringify(req))
    line = Proc.read_line(ctx.proc; timeout_s = 120.0)
    @test line !== nothing && !isempty(line)
    return Json.parse(String(line))
end

const CASES = Tuple{String, Function}[
    ("TestSessionCli.test_D05_private_layout_rejection_preserves_caller_files", function ()
        _require_env()
        tmp = mktempdir(; prefix = "palette-private-layout-")
        try
            for mode in ("child", "equal", "parent", "receipts", "state")
                scratch = joinpath(tmp, mode, "long-scratch-" * repeat("x", 80))
                workspace = if mode == "child"
                    joinpath(scratch, "broker")
                elseif mode == "equal"
                    scratch
                elseif mode == "parent"
                    dirname(scratch)
                else
                    joinpath(tmp, mode, "workspace")
                end
                mkpath(workspace)
                marker = joinpath(workspace, "caller-owned.txt")
                write(marker, "preserve")
                command = vcat(session_cmd(scratch), [
                    "--project-dir", project_dir(),
                    "--ceiling", "{}",
                    "--workspace-dir", workspace,
                ])
                if mode == "receipts"
                    append!(command, ["--receipts-dir", workspace])
                end
                state_marker = ""
                if mode == "state"
                    state = joinpath(scratch, "state")
                    mkpath(state)
                    state_marker = joinpath(state, "durable-state.txt")
                    write(state_marker, "preserve")
                    append!(command, ["--state-dir", state])
                end
                result = Proc.run_capture(Cmd(command); stdin_data = "", timeout_s = 60.0)
                @test result.outcome === :exited
                @test result.exitcode != 0
                @test occursin("overlap", result.stdout * result.stderr)
                @test read(marker, String) == "preserve"
                if mode == "state"
                    @test read(state_marker, String) == "preserve"
                end
            end
        finally
            rm(tmp; recursive = true, force = true)
        end
    end),

    ("TestSessionCli.test_hello_has_a_real_epoch", function ()
        _with_cli_session() do ctx
            @test ctx.hello["epoch"] isa AbstractString
            @test !isempty(ctx.hello["epoch"])
            caps = ctx.hello["capabilities"]
            @test all(name -> get(caps, name, false) == true,
                      ("revival_observation_v1", "reload_observation_v1", "phase_costs_v1"))
            result = _turn(ctx, "legacy_value=42; (legacy_value, sort!(collect(keys(Palette.Api.costs()))))")
            @test (result["success"], result["data"]) == (true, Any[42, Any[1]])
            @test _turn(ctx, "legacy_value+1")["data"] == 43
            root = mktempdir(; prefix = "palette-legacy-wire-")
            try
                repo = joinpath(root, "repo")
                mkpath(repo)
                for name in ("src", joinpath("runtime", "scripts"))
                    dst = joinpath(repo, name)
                    mkpath(dirname(dst))
                    cp(joinpath(REPO_DIR, name), dst)
                end
                for name in ("Project.toml", "Manifest.toml")
                    cp(joinpath(REPO_DIR, name), joinpath(repo, name))
                end
                loop = joinpath(repo, "runtime", "scripts", "session_loop.jl")
                source = read(loop, String)
                marker = "function respond(resp::Dict{String,Any})\n"
                @test _count_occurrences(source, marker) == 1
                write(loop, replace(source, marker => marker *
                    "    for key in (\"schema_revision\", \"capabilities\", \"revival\", \"reloads\", \"costs\"); pop!(resp, key, nothing); end\n"))
                argv = vcat(session_cmd(), [
                    "--repo-dir", repo,
                    "--project-dir", repo,
                    "--ceiling", "{}",
                    "--workspace-dir", ctx.task_workspace,
                ])
                process = Proc.spawn(Cmd(argv))
                try
                    hello_line = Proc.read_line(process; timeout_s = 120.0)
                    @test hello_line !== nothing
                    hello = Json.parse(String(hello_line))
                    @test hello["kind"] == "HELLO"
                    @test hello["capabilities"] == Dict{String, Any}()
                    for (code, expected) in (("v=42", 42), ("v+1", 43))
                        Proc.write_line(process, Json.stringify(Dict("request_id" => "legacy", "code" => code)))
                        rline = Proc.read_line(process; timeout_s = 120.0)
                        @test rline !== nothing
                        res = Json.parse(String(rline))
                        @test (res["success"], res["data"]) == (true, expected)
                        @test res["costs"] === nothing
                        @test res["revival"] === nothing
                    end
                finally
                    _close_proc(process; wait_timeout_s = 10.0)
                end
            finally
                rm(root; recursive = true, force = true)
            end
        end
    end),

    ("TestSessionCli.test_state_persists_across_turns", function ()
        _with_cli_session() do ctx
            r1 = _turn(ctx, "x = 42")
            @test r1["success"] === true
            r2 = _turn(ctx, "x + 1")
            @test r2["success"] === true
            @test r2["data"] == 43
        end
    end),

    ("TestSessionCli.test_ephemeral_turn_does_not_break_the_stdin_pipe_for_later_turns", function ()
        _with_cli_session() do ctx
            r1 = _turn(ctx, "x = 42")
            @test r1["success"] === true

            r2 = _turn(ctx, "helper(y) = y * 10; helper(3)"; ephemeral = true)
            @test r2["success"] === true
            @test r2["data"] == 30

            r3 = _turn(ctx, "x")
            @test r3["success"] === true
            @test r3["data"] == 42

            r4 = _turn(ctx, "@isdefined(helper)")
            @test r4["success"] === true
            @test r4["data"] === false
        end
    end),

    ("TestSessionCli.test_malformed_request_gets_an_error_response_not_a_crash", function ()
        _with_cli_session() do ctx
            Proc.write_line(ctx.proc, "not valid json")
            line = Proc.read_line(ctx.proc; timeout_s = 60.0)
            @test line !== nothing && !isempty(line)
            resp = Json.parse(String(line))
            @test resp["success"] === false
            @test occursin("malformed", String(resp["error"]))

            r = _turn(ctx, "1 + 1")
            @test r["success"] === true
            @test r["data"] == 2
        end
    end),

    ("TestSessionCli.test_printed_output_is_returned_and_does_not_corrupt_the_protocol", function ()
        _with_cli_session() do ctx
            r1 = _turn(ctx, "println(\"hello\"); @warn \"careful\"; run(`echo from-child`); @async (sleep(0.2); println(\"late\")); 7")
            @test r1["success"] === true
            @test r1["data"] == 7
            for text in ("hello", "careful", "from-child")
                @test occursin(text, String(r1["output"]))
            end
            sleep(0.5)
            r2 = _turn(ctx, "8"; request_id = "2")
            @test r2["request_id"] == "2"
            @test r2["data"] == 8
        end
    end),

    ("TestSessionCli.test_worker_works_in_the_task_workspace_and_writes_reach_the_host", function ()
        _with_cli_session() do ctx
            r1 = _turn(ctx, "read(\"marker.txt\", String)")
            @test r1["data"] == "from-host"
            _turn(ctx, "write(\"from-julia.txt\", \"written\")"; request_id = "2")
            @test read(joinpath(ctx.task_workspace, "from-julia.txt"), String) == "written"
        end
    end),

    ("TestSessionCli.test_task_workspace_survives_session_close", function ()
        _with_cli_session() do ctx
            _turn(ctx, "1")
            Proc.close_stdin(ctx.proc)
            Proc.wait_exit(ctx.proc; timeout_s = 60.0)
            @test isfile(joinpath(ctx.task_workspace, "marker.txt"))
        end
    end),

    ("TestSessionCli.test_turn_code_reading_stdin_does_not_consume_the_next_request", function ()
        _with_cli_session() do ctx
            r1 = _turn(ctx, "(readline(), read(`cat`, String))")
            @test r1["success"] === true
            @test r1["data"] == Any["", ""]
            r2 = _turn(ctx, "2 + 2"; request_id = "2")
            @test r2["request_id"] == "2"
            @test r2["data"] == 4
        end
    end),

    ("TestSessionCli.test_ephemeral_provenance_stays_out_of_the_task_workspace", function ()
        _with_cli_session() do ctx
            r = _turn(ctx, "1 + 1"; ephemeral = true)
            @test r["success"] === true
            @test sort(readdir(ctx.task_workspace)) == ["marker.txt"]
        end
    end),

    ("TestSessionCli.test_hung_ephemeral_child_is_killed_before_the_session_is", function ()
        _with_cli_session() do ctx
            _turn(ctx, "x = 5")
            r = _turn(ctx, "sleep(600)"; request_id = "2", ephemeral = true)
            @test r["success"] === false
            @test !haskey(r, "session_dead")
            @test occursin("time limit", String(r["error"]))
            r3 = _turn(ctx, "x"; request_id = "3")
            @test r3["data"] == 5
        end
    end),

    ("TestSessionCli.test_stdlib_loads_without_precompiling", function ()
        _with_cli_session() do ctx
            r = _turn(ctx, "using Test, Pkg, SparseArrays; 1")
            @test r["success"] === true
            @test !occursin("Precompiling", String(r["output"]))
        end
    end),

    ("TestSessionCli.test_bash_runs_shell_syntax_and_returns_its_output_and_status", function ()
        _with_cli_session() do ctx
            r = _turn(ctx, "r = bash(\"ls *.txt | wc -l; echo to-stderr >&2; exit 3\")")
            @test r["success"] === true
            @test occursin("exitcode=3", String(r["display"]))
            @test split(String(r["output"])) == ["1", "to-stderr"]
            r = _turn(ctx, "(r.exitcode, strip(r.stdout), strip(r.stderr), success(r))")
            @test r["data"] == Any[3, "1", "to-stderr", false]
        end
    end),

    ("TestSessionCli.test_sh_literal_passes_dollar_to_the_shell", function ()
        _with_cli_session() do ctx
            r = _turn(ctx, "sh\"x=5; echo \$((x*2)); false; echo status=\$?\".stdout")
            @test r["success"] === true
            @test r["data"] == "10\nstatus=1\n"
            r = _turn(ctx, "bash(\"echo \$?\")")
            @test r["success"] === false
            @test occursin("sh\"...\"", String(r["error"]))
        end
    end),

    ("TestSessionCli.test_payload_reaches_the_kernel_without_julia_quoting", function ()
        _with_cli_session() do ctx
            text = "def f():\n    \"\"\"Doc with \"quotes\", \$dollar and a \\\\ backslash.\"\"\"\n    return 1\n"
            r = _turn(ctx, "write(\"f.py\", PAYLOAD); read(\"f.py\", String) == PAYLOAD"; payload = text)
            @test r["success"] === true
            @test r["data"] === true
            @test read(joinpath(ctx.task_workspace, "f.py"), String) == text
            r = _turn(ctx, "PAYLOAD === nothing")
            @test r["data"] === true
            r = _turn(ctx, "write(\"scratch.py\", PAYLOAD); PAYLOAD == read(\"scratch.py\", String)"; payload = text, ephemeral = true)
            @test r["success"] === true
            @test r["data"] === true
            @test r["costs"]["child_import_seconds"] >= 0
            @test r["costs"]["child_broker_roundtrip_seconds"] >= r["costs"]["child_import_seconds"]
            @test !occursin("[background jobs", String(r["output"]))
            @test _turn(ctx, "PAYLOAD === nothing")["data"] === true
            @test read(joinpath(ctx.task_workspace, "f.py"), String) == text
            @test !ispath(joinpath(ctx.task_workspace, "scratch.py"))
        end
    end),

    ("TestSessionCli.test_a_docstring_that_ends_an_enclosing_string_is_named", function ()
        _with_cli_session() do ctx
            code = "block = \"\"\"\n\n\"\"\"\n    move_to_end!(d, key; last::Bool=true)\n\nMove `key` to the end.\n\"\"\"\n" *
                   "function move_to_end!(d, key; last::Bool=true)\n    d\nend\n\"\"\"\nlength(block)"
            r = _turn(ctx, code)
            @test r["success"] === false
            @test occursin("ParseError", String(r["error"]))
            @test _turn(ctx, "isdefined(@__MODULE__, :block)")["data"] === false
            @test occursin("write(path, PAYLOAD)", String(r["error"]))
            r = _turn(ctx, "doc = \"\"\"\n    f(x)\n\nDoc.\n\"\"\"\nerror(\"unrelated\")")
            @test r["success"] === false
            @test !occursin("docstring", String(r["error"]))
        end
    end),

    ("TestSessionCli.test_an_undefined_name_interpolated_into_file_text_is_named", function ()
        _with_cli_session() do ctx
            r = _turn(ctx, "write(\"f.jl\", \"function f(d::Dict{K,V}) where {K,V}\\n    error(\\\"bad key type \$K\\\")\\nend\\n\")")
            @test r["success"] === false
            @test occursin("`K` is interpolated into a string", String(r["error"]))
            @test occursin("write(path, PAYLOAD)", String(r["error"]))
            r = _turn(ctx, "undefined_thing + 1")
            @test r["success"] === false
            @test !occursin("interpolated", String(r["error"]))
        end
    end),

    ("TestSessionCli.test_named_payload_texts_carry_an_edit", function ()
        _with_cli_session() do ctx
            old = "x = \"\$a\"\n\"\"\"\n    f(x)\n\"\"\"\n"
            new = "x = \"\\\$b\"  # \\ and \"\"\" kept\n"
            write(joinpath(ctx.task_workspace, "e.jl"), "head\n" * old * "tail\n")
            r = _turn(ctx, "p = \"e.jl\"; s = read(p, String); occursin(PAYLOAD[\"old\"], s) || error(\"no\"); " *
                           "write(p, replace(s, PAYLOAD[\"old\"] => PAYLOAD[\"new\"])); sort(collect(keys(PAYLOAD)))";
                      payload = Dict{String, Any}("old" => old, "new" => new))
            @test r["success"] === true
            @test r["data"] == Any["new", "old"]
            @test read(joinpath(ctx.task_workspace, "e.jl"), String) == "head\n" * new * "tail\n"
            r = _turn(ctx, "PAYLOAD === nothing"; payload = Dict{String, Any}("bad" => 1))
            @test r["data"] === true
        end
    end),

    ("TestSessionCli.test_the_workspace_map_opens_a_result_when_the_host_asks", function ()
        _with_cli_session() do ctx
            mkpath(joinpath(ctx.task_workspace, "src"))
            write(joinpath(ctx.task_workspace, "src", "lib.rs"), "pub fn f() {}\n")
            write(joinpath(ctx.task_workspace, "Makefile"), "build:\n\tcargo build\ntest: build\n\tcargo test\n")
            r = _turn(ctx, "1 + 1"; map = true)
            @test r["success"] === true
            @test startswith(String(r["output"]), "[workspace map]")
            @test occursin("Rust 1", String(r["output"]))
            @test occursin("Makefile: Makefile targets: build, test", String(r["output"]))
            @test r["data"] == 2
            r = _turn(ctx, "2 + 2"; request_id = "2")
            @test !occursin("[workspace map]", String(r["output"]))
        end
    end),

    ("TestSessionCli.test_the_digest_can_be_turned_off_for_an_ab", function ()
        _with_cli_session() do ctx
            code = "print(repeat(\"   Compiling dep v0.1.0\\n\", 300)); println(\"error[E0308]: mismatched types\\n --> src/lib.rs:3:5\")"
            r = _turn(ctx, code)
            @test startswith(String(r["output"]), "[digest of")
            r = _turn(ctx, code; request_id = "2", digest = false)
            @test !startswith(String(r["output"]), "[digest of")
            @test occursin("src/lib.rs:3:5", String(r["output"]))
        end
    end),

    ("TestSessionCli.test_stress_runs_a_flaky_command_many_times_in_the_sandbox", function ()
        _with_cli_session() do ctx
            r = _turn(ctx, "Palette.stress(PAYLOAD; n=60, jobs=6)";
                      payload = "[ \$((STRESS_RUN % 20)) -ne 0 ] || { echo race at \$STRESS_RUN; exit 2; }")
            @test r["success"] === true
            @test occursin("60 runs in", String(r["display"]))
            @test occursin("3 failed (exit codes: 0×57, 2×3)", String(r["display"]))
            @test occursin("first failure: run 20 (STRESS_RUN=20) exited 2", String(r["display"]))
        end
    end),

    ("TestSessionCli.test_background_jobs_are_named_when_they_change", function ()
        _with_cli_session() do ctx
            _turn(ctx, "gate=Channel{Nothing}(0); ready=Channel{Nothing}(1); " *
                       "job = @async (put!(ready,nothing); take!(gate); 42); take!(ready); " *
                       "srv = run(`sleep 300`; wait=false); nothing")
            r = _turn(ctx, "1"; request_id = "2")
            @test occursin("[background jobs: running: task `job`, `sleep 300` (pid", String(r["output"]))
            r = _turn(ctx, "1"; request_id = "3")
            @test !occursin("[background jobs", String(r["output"]))
            @test _turn(ctx, "put!(gate,nothing); fetch(job)")["data"] == 42
            r = _turn(ctx, "kill(srv); wait(srv); 1"; request_id = "4")
            @test occursin("finished: task `job` (fetch(job) returns its value)", String(r["output"]))
            @test occursin("running: `sleep 300`", String(r["output"]))
            r = _turn(ctx, "wait(srv); bad = @async error(\"boom\"); wait(bad;throw=false); 1"; request_id = "5")
            @test occursin("nothing is running any more", String(r["output"]))
            r = _turn(ctx, "1"; request_id = "6")
            @test occursin("[background: task `bad` failed: boom]", String(r["output"]))
            named = Dict{String, Any}(String(t["name"]) => t for t in _turn(ctx, "Palette.jobs()")["data"]["tasks"])
            @test (named["job"]["state"], named["bad"]["state"]) == ("finished", "failed")
            @test named["bad"]["failure_type"] == "ErrorException"
            @test named["job"]["first_observed_call"] == 1
            @test named["job"]["observed_epoch"] == ctx.hello["epoch"]
            @test length(String(named["job"]["source_digest"])) == 64
            @test named["job"]["creation_call"] === nothing
        end
    end),

    ("TestSessionCli.test_G_task_callback_dispatch_stays_ordinary_unless_explicitly_late_bound", function ()
        _with_cli_session() do ctx
            _turn(ctx, "callback(x)=x+1; ready=Channel{Nothing}(2); gate=Channel{Nothing}(0); newest_gate=Channel{Nothing}(0); " *
                       "old=@async (put!(ready,nothing);take!(gate);callback(1)); " *
                       "newest=@async (put!(ready,nothing);take!(newest_gate);Base.invokelatest(callback,1)); " *
                       "take!(ready);take!(ready);nothing")
            @test _turn(ctx, "callback(x)=x+100;put!(gate,nothing);put!(newest_gate,nothing);(fetch(old),fetch(newest))")["data"] == Any[2, 101]
            observed = _turn(ctx, "Palette.taskinfo(old)")["data"]
            @test observed["state"] == "finished"
            @test observed["first_observed_call"] == 1
            @test observed["world_at_first_observation"] isa AbstractString
        end
    end),

    ("TestSessionCli.test_J_changes_since_ack_are_bounded_and_cover_existing_observations", function ()
        _with_cli_session() do ctx
            file = joinpath(ctx.task_workspace, "observer.txt")
            write(file, "old")
            _turn(ctx, "n=1; f(x)=x+1; input=read(\"observer.txt\",String); ready=Channel{Nothing}(1); gate=Channel{Nothing}(0); " *
                       "job=@async (put!(ready,nothing);take!(gate));take!(ready);nothing")
            baseline = _turn(ctx, "Palette.changes(acknowledge=true)")["data"]
            @test baseline["baseline"] == "not_acknowledged"
            @test baseline["observed_through_call"] == 1
            _turn(ctx, "n=2; f(x)=x+9;put!(gate,nothing);fetch(job);nothing")
            write(file, "new contents")
            delta = _turn(ctx, "Palette.changes()")["data"]
            @test "n" in delta["bindings"]["changed"]
            @test "f" in delta["definitions"]["changed"]
            @test file in delta["files"]["changed"]
            @test "job" in delta["jobs"]["changed"]
            @test delta["acknowledged_through_call"] == 1
            _turn(ctx, "Palette.changes(acknowledge=true)")
            empty = _turn(ctx, "Palette.changes()")["data"]
            for kind in ("bindings", "definitions", "files", "jobs")
                @test empty[kind]["counts"] == Dict{String, Any}("new" => 0, "changed" => 0, "removed" => 0)
            end
            _turn(ctx, "for i in 1:300; Core.eval(@__MODULE__,Expr(:(=),Symbol(\"Z\",i),i));end;nothing")
            grown = _turn(ctx, "Palette.changes()")["data"]["bindings"]
            @test grown["counts"]["new"] == 300
            @test length(grown["new"]) == 20
        end
    end),

    ("TestSessionCli.test_display_does_not_corrupt_the_protocol", function ()
        _with_cli_session() do ctx
            r = _turn(ctx, "display([1 2; 3 4]); 5")
            @test r["success"] === true
            @test occursin("2×2 Matrix{Int64}", String(r["output"]))
            @test _turn(ctx, "ans + 1")["data"] == 6
        end
    end),

    ("TestSessionCli.test_include_resolves_against_the_workspace", function ()
        _with_cli_session() do ctx
            r = _turn(ctx, "write(\"m.jl\", \"g(x) = 2x\"); include(\"m.jl\"); g(21)")
            @test r["success"] === true
            @test r["data"] == 42
        end
    end),

    ("TestSessionCli.test_edited_workspace_package_is_reloaded", function ()
        _with_cli_session() do ctx
            pkg = joinpath(ctx.task_workspace, "Wp")
            mkpath(joinpath(pkg, "src"))
            write(joinpath(pkg, "Project.toml"), "name = \"Wp\"\nuuid = \"0f5c2a5e-9a44-4c3b-8f2e-6c1d8e7b9a01\"\n")
            write(joinpath(pkg, "src", "Wp.jl"), "module Wp\nexport f\n\"f doc\"\nf(x) = x + 1\ninclude(\"g.jl\")\nend\n")
            write(joinpath(pkg, "src", "g.jl"), "g(x) = 10x\n")
            r = _turn(ctx, "pushfirst!(LOAD_PATH, joinpath(pwd(), \"Wp\")); using Wp; (f(1), Wp.g(1))")
            @test r["success"] === true
            @test r["data"] == Any[2, 10]

            r = _turn(ctx, "write(\"Wp/src/g.jl\", \"g(x) = 20x\\n\"); 1")
            @test r["success"] === true
            r = _turn(ctx, "Wp.g(1)")
            @test r["data"] == 20
            @test occursin("[reloaded Wp from the workspace: Wp/src/g.jl changed]", String(r["output"]))
            @test !occursin("Replacing docs", String(r["output"]))

            write(joinpath(ctx.task_workspace, "t.jl"), "h_result = (f(1), Wp.h())\n")
            r = _turn(ctx, "write(\"Wp/src/Wp.jl\", replace(read(\"Wp/src/Wp.jl\", String), \"x + 1\" => \"x + 2\", " *
                           "\"include(\\\"g.jl\\\")\" => \"include(\\\"g.jl\\\")\\nh() = :new\")); include(\"t.jl\")")
            @test r["success"] === true
            @test r["data"] == Any[3, "new"]

            _turn(ctx, "write(\"Wp/src/g.jl\", \"g(x) = (\\n\"); 1")
            r = _turn(ctx, "Wp.g(1)")
            @test r["data"] == 20
            @test occursin("reload_failed_partial_change", String(r["output"]))
        end
    end),

    ("TestSessionCli.test_palette_handle_cannot_reset_the_kernel", function ()
        _with_cli_session() do ctx
            _turn(ctx, "keep = 1")
            r = _turn(ctx, "Palette.reset_kernel_state()")
            @test r["success"] === false
            @test _turn(ctx, "keep")["data"] == 1
        end
    end),

    ("TestSessionCli.test_a_call_names_its_own_time_limit_within_the_maximum", function ()
        _with_cli_session() do ctx
            r = _turn(ctx, "sleep(22); 1"; timeout_s = 30)
            @test (r["success"], r["data"]) == (true, 1)
            r = _turn(ctx, "x = 7; sleep(15); 1"; request_id = "2", timeout_s = 2)
            @test r["success"] === false
            @test occursin("2", String(r["error"]))
            @test !haskey(r, "session_dead")
            @test _turn(ctx, "x"; request_id = "3")["data"] == 7
            for bad in Any[41, 0, -1, true, "10"]
                r = _turn(ctx, "1"; request_id = "4", timeout_s = bad)
                @test r["success"] === false
                @test r["error"] == "request 'timeout_s' must be a number in (0, 40], this host's --max-turn-timeout"
            end
            @test _turn(ctx, "x + 1"; request_id = "5", timeout_s = nothing)["data"] == 8
            r = _turn(ctx, "1"; request_id = "6", ephemeral = true, timeout_s = 5)
            @test r["success"] === false
            @test occursin("does not apply to an ephemeral call", String(r["error"]))
            @test _turn(ctx, "x"; request_id = "7")["data"] == 7
        end
    end),

    ("TestSessionCli.test_startup_refuses_limits_out_of_range", function ()
        _with_task_workspace() do ws
            for limits in (
                ["0"],
                ["30", "--max-turn-timeout", "20"],
                ["20", "--max-turn-timeout", "inf"],
                ["20", "--max-turn-timeout", "nan"],
                ["20", "--max-turn-timeout", "604801"],
            )
                argv = vcat(session_cmd(), [
                    "--project-dir", project_dir(),
                    "--ceiling", "{}",
                    "--workspace-dir", ws,
                    "--turn-timeout",
                ], limits)
                result = Proc.run_capture(Cmd(argv); stdin_data = "", timeout_s = 60.0)
                @test result.outcome === :exited
                @test result.exitcode != 0
                @test occursin("at most 604800 (7 days)", result.stdout * result.stderr)
            end
        end
    end),

    ("TestSessionCli.test_kernel_helpers_describe_the_session", function ()
        _with_cli_session() do ctx
            r = _turn(ctx, "struct Pt; x::Int; end; v = zeros(10); Pt(3)")
            @test r["display"] == "Pt(3)"
            r = _turn(ctx, "varinfo()")
            @test r["success"] === true
            @test "v" in split(String(r["display"]))
            @test !occursin("PAYLOAD", String(r["display"]))
            r = _turn(ctx, "kernelinfo()")
            @test occursin("time limit 20s per call; a call may ask for up to 40s (timeout_s)", String(r["output"]))
            @test occursin("network    none", String(r["output"]))
        end
    end),

    ("TestSessionCli.test_unassigned_results_are_not_retained", function ()
        _with_cli_session() do ctx
            for i in 0:2
                @test _turn(ctx, "zeros(UInt8, 200 * 2^20); $i")["success"] === true
            end
            r = _turn(ctx, "GC.gc(); GC.gc(); Base.gc_live_bytes() / 2^20")
            @test r["data"] < 200
        end
    end),

    ("TestSessionCli.test_shell_syntax_in_backticks_points_to_bash", function ()
        _with_cli_session() do ctx
            r = _turn(ctx, "run(`ls *.txt 2>&1`)")
            @test r["success"] === false
            @test occursin("bash(\"...\")", String(r["error"]))
        end
    end),

    ("TestSessionCli.test_missing_package_says_there_is_no_network", function ()
        _with_cli_session() do ctx
            r = _turn(ctx, "using NoSuchPackageAnywhere")
            @test r["success"] === false
            @test occursin("no network", String(r["error"]))
            @test occursin("Loadable: the Julia standard library", String(r["error"]))
            @test occursin("not_found_in_inspected_locations", String(r["error"]))
            @test !occursin("Pkg.add", String(r["error"]))
        end
    end),

    ("TestSessionCli.test_H_local_package_visibility_is_distinct_from_installation", function ()
        _with_cli_session() do ctx
            pkg = joinpath(ctx.task_workspace, "HiddenLocal")
            mkpath(joinpath(pkg, "src"))
            write(joinpath(pkg, "Project.toml"), "name=\"HiddenLocal\"\nuuid=\"cd794494-0a18-4444-9115-b9720d2bed07\"\n")
            write(joinpath(pkg, "src", "HiddenLocal.jl"), "module HiddenLocal; answer()=42; end\n")
            _turn(ctx, "environment_before=(copy(LOAD_PATH),read(Base.active_project(),String)); nothing")
            result = _turn(ctx, "using HiddenLocal")
            @test result["success"] === false
            @test occursin("local_not_visible", String(result["error"]))
            @test occursin("LOAD_PATH", String(result["error"]))
            @test !occursin("Pkg.add", String(result["error"]))
            observed = _turn(ctx, "Palette.environment(\"HiddenLocal\")")["data"]
            @test observed["local_paths"] == Any[pkg]
            @test observed["offline"] === true
            @test _turn(ctx, "environment_before==(LOAD_PATH,read(Base.active_project(),String))")["data"] === true
            @test _turn(ctx, "pushfirst!(LOAD_PATH,pwd()); using HiddenLocal; HiddenLocal.answer()")["data"] == 42
            @test _turn(ctx, "Palette.environment(\"HiddenLocal\")")["data"]["status"] == "visible"
            dependency = _turn(ctx, "Palette.environment(\"JSON\")")["data"]
            @test dependency["declared_dependency"] === true
            @test dependency["status"] == "visible"
        end
    end),

    ("TestSessionCli.test_pkg_add_read_only_failure_says_there_is_no_network", function ()
        _with_cli_session() do ctx
            r = _turn(ctx, "error(\"Pkg.add failed: Read-only file system\")")
            @test r["success"] === false
            @test occursin("no network", String(r["error"]))
            @test occursin("Loadable: the Julia standard library", String(r["error"]))

            unrelated = _turn(ctx, "error(\"write failed: Read-only file system\")"; request_id = "2")
            @test unrelated["success"] === false
            @test !occursin("no network", String(unrelated["error"]))
        end
    end),

    ("TestSessionCli.test_errors_name_the_failing_line_and_function", function ()
        _with_cli_session() do ctx
            _turn(ctx, "function f(x)\n    return g(x)\nend")
            r = _turn(ctx, "a = 1\nb = f(a)"; request_id = "2")
            @test r["success"] === false
            @test occursin("not defined in `Main`", String(r["error"]))
            @test occursin("f(x::Int64) at an earlier call, line 2", String(r["error"]))
            @test occursin("top-level code at this call, line 2", String(r["error"]))
        end
    end),

    ("TestSessionCli.test_invalid_utf8_output_does_not_kill_the_session", function ()
        _with_cli_session() do ctx
            r = _turn(ctx, "print(String(UInt8[0x61, 0xff, 0x62])); String(UInt8[0xfe])")
            @test r["success"] === true
            @test r["output"] == "a\ufffdb"
            r2 = _turn(ctx, "2 + 2"; request_id = "2")
            @test r2["data"] == 4
        end
    end),

    ("TestSessionCli.test_printing_many_lines_is_fast_and_ordered", function ()
        _with_cli_session() do ctx
            r = _turn(ctx, "print(\"a \"); run(`echo b`); println(\"c\"); for i in 1:10^6; println(i); end; 1")
            @test r["success"] === true
            @test startswith(String(r["output"]), "a b\nc\n1\n2\n")
            @test occursin("output truncated", String(r["output"]))
        end
    end),

    ("TestSessionCli.test_redirecting_stdout_inside_a_turn_restores_the_capture", function ()
        _with_cli_session() do ctx
            r = _turn(ctx, "redirect_stdout(devnull) do; println(\"hidden\"); run(`echo hidden`); end; " *
                           "open(\"log.txt\", \"w\") do io; redirect_stdout(io) do; println(\"logged\"); end; end; " *
                           "println(\"visible\"); run(`echo child`); read(\"log.txt\", String)")
            @test r["success"] === true
            @test r["output"] == "visible\nchild\n"
            @test occursin("logged", String(r["display"]))
        end
    end),

    ("TestSessionCli.test_what_each_call_printed_is_kept", function ()
        _with_cli_session() do ctx
            r1 = _turn(ctx, "for i in 1:3000; println(\"row \", i); end"; request_id = "1")
            r2 = _turn(ctx, "println(\"before the error\"); error(\"boom\")"; request_id = "2")
            @test (r1["call"], r2["call"]) == (1, 2)
            r = _turn(ctx, "(count(\"\\n\", Palette.output(1)), Palette.output(2))"; request_id = "3")
            @test r["data"] == Any[3000, "before the error\n"]
            r = _turn(ctx, "Palette.output(3)"; request_id = "4")
            @test r["success"] === false
            @test occursin("call 3 printed nothing", String(r["error"]))
        end
    end),

    ("TestSessionCli.test_testset_value_is_shown_as_its_counts", function ()
        _with_cli_session() do ctx
            r = _turn(ctx, "using Test; @testset \"outer\" begin; @test 1 == 1; " *
                           "@testset \"inner\" begin; @test true; @test_broken false; end; end")
            @test r["success"] === true
            @test occursin(r"^Test\.DefaultTestSet \"outer\": 2 passed, 0 failed, 0 errored, 1 broken \(.*s\)$", String(r["display"]))
            r = _turn(ctx, "(ans.description, length(ans.results))")
            @test r["data"] == Any["outer", 1]
        end
    end),

    ("TestSessionCli.test_background_output_and_failures_reach_the_next_call", function ()
        _with_cli_session() do ctx
            r = _turn(ctx, "t_err = @async (sleep(0.5); error(\"background boom\")); " *
                           "@async (sleep(0.5); println(\"printed after the call\")); " *
                           "run(pipeline(`bash -c \"sleep 0.5; echo from a process\"`; stdout=stdout); wait=false); :started")
            @test r["success"] === true
            # test-policy: allow wall-clock-sleep -- waiting for async background output ported from test_session_cli.py
            sleep(2.0)
            r = _turn(ctx, "1")
            @test startswith(String(r["output"]), "[background output since the last call]\n")
            @test occursin("printed after the call", String(r["output"]))
            @test occursin("from a process", String(r["output"]))
            @test occursin("[background: task `t_err` failed: background boom]", String(r["output"]))
            r = _turn(ctx, "2")
            @test r["output"] == ""
        end
    end),

    ("TestSessionCli.test_background_job_in_sh_does_not_hold_the_call", function ()
        _with_cli_session() do ctx
            r = _turn(ctx, "t = time(); r = sh\"(sleep 2; echo late) & echo started\"; (round(time() - t), r.stdout)")
            @test r["success"] === true
            @test r["data"] == Any[0, "started\n"]
            # test-policy: allow wall-clock-sleep -- waiting for background sh job output ported from test_session_cli.py
            sleep(3.0)
            r = _turn(ctx, "1")
            @test occursin("[background output since the last call]\nlate\n", String(r["output"]))
        end
    end),

    ("TestSessionCli.test_reported_background_output_does_not_accumulate_in_tmp", function ()
        _with_cli_session() do ctx
            gate = joinpath(ctx.task_workspace, "output-gate.sock")
            listener = Sockets.listen(gate)
            try
                r = _turn(ctx, "using Sockets; tmp_before=parse(Int, split(read(`du -sb /tmp`, String))[1]); " *
                               "t=@async begin c=connect(PAYLOAD); read(c, 1); " *
                               "for i in 1:3000; println(repeat(\"y\", 1000)); end; " *
                               "flush(stdout); write(c, \"x\"); close(c); end; :started"; payload = gate)
                @test r["success"] === true
                acc_task = @async Sockets.accept(listener)
                @test timedwait(() -> istaskdone(acc_task), 20.0; pollint = 0.01) === :ok
                conn = fetch(acc_task)
                try
                    write(conn, UInt8['x'])
                    flush(conn)
                    rd_task = @async read(conn, 1)
                    @test timedwait(() -> istaskdone(rd_task), 20.0; pollint = 0.01) === :ok
                    @test fetch(rd_task) == UInt8['x']
                finally
                    close(conn)
                end
                r = _turn(ctx, "1")
                @test occursin("[background output since the last call]", String(r["output"]))
                r = _turn(ctx, "(filesize(\"/tmp/palette-background-output-\$(Int(ccall(:getuid, UInt32, ()))).log\"), " *
                               "parse(Int, split(read(`du -sb /tmp`, String))[1])-tmp_before)")
                sink, growth = r["data"]
                @test sink < 100_000
                @test growth < 1_500_000
            finally
                close(listener)
            end
        end
    end),

    ("TestSessionCli.test_file_changed_since_a_call_used_it_is_reported", function ()
        _with_cli_session() do ctx
            r = _turn(ctx, "write(\"data.csv\", \"a\\n1\\n\"); d = read(\"data.csv\", String); write(\"h.jl\", \"h() = 1\"); include(\"h.jl\")")
            @test r["success"] === true
            r = _turn(ctx, "for f in readdir(); endswith(f, \".csv\") || endswith(f, \".jl\") || continue; " *
                           "open(io -> write(io, \"\\n\"), f, \"a\"); end")
            @test r["output"] == ""
            r = _turn(ctx, "1")
            @test occursin("[changed on disk since the call that used it: data.csv (call 1), h.jl (call 1).", String(r["output"]))
            @test _turn(ctx, "2")["output"] == ""
            _turn(ctx, "write(\"data.csv\", \"a\\n2\\n\")")
            @test _turn(ctx, "3")["output"] == ""
        end
    end),

    ("TestSessionCli.test_each_reply_lists_the_bindings_and_the_call_that_set_them", function ()
        _with_cli_session() do ctx
            _turn(ctx, "x = [1, 2]; y = 3; f(z) = z")
            r = _turn(ctx, "x = [5]; nothing")
            @test r["bindings"] == Any["f (function, call 1)", "x (Vector{Int64}, call 2)", "y (Int64, call 1)"]
        end
    end),

    ("TestSessionCli.test_ephemeral_result_is_displayed_like_a_persistent_one", function ()
        _with_cli_session() do ctx
            r = _turn(ctx, "[NaN, 1.0]"; ephemeral = true)
            @test r["success"] === true
            @test r["display"] == "2-element Vector{Float64}:\n NaN\n   1.0"
            r2 = _turn(ctx, "x -> x"; request_id = "2", ephemeral = true)
            @test occursin("generic function", String(r2["display"]))
        end
    end),

    ("TestSessionCli.test_B03_nested_reflection_and_cycles_survive_both_workers", function ()
        _with_cli_session() do ctx
            cases = Tuple{String, Type}[
                ("PAYLOAD", AbstractDict),
                ("(reflection=methods(Palette.output),)", AbstractString),
                ("a = Any[]; push!(a, a); a", AbstractString),
                ("(a=[[1, 2], [3, 4]], label=\"λ\")", AbstractDict),
                ("Symbol(repeat(\"q\", 2_000_000))", AbstractString),
                ("using JSON; json_calls=Ref(0); struct EncoderNumber <: Number end; " *
                 "Base.isfinite(::EncoderNumber)=true; JSON.lower(::EncoderNumber)=(json_calls[]+=1;1); EncoderNumber()", AbstractString),
                ("struct FloodDisplay end; Base.show(io::IO,::MIME\"text/plain\",::FloodDisplay)=" *
                 "(for i in 1:1000000; print(io,\"λ\"); end); FloodDisplay()", AbstractString),
            ]
            for ephemeral in (false, true)
                for (code, expected) in cases
                    r = _turn(ctx, code; ephemeral = ephemeral, payload = Dict{String, Any}("quoted" => "\"λ'"))
                    @test r["success"] === true
                    @test r["data"] isa expected
                    @test sizeof(Json.stringify(r["data"])) <= 6 * (256 * 1024 + 64)
                end
                @test _turn(ctx, "40 + 2")["data"] == 42
            end
            @test _turn(ctx, "json_calls[]")["data"] == 0
        end
    end),

    ("TestSessionCli.test_F_projection_deadline_reports_the_phase_and_preserves_world", function ()
        _with_cli_session() do ctx
            result = _turn(ctx, "struct WaitingDisplay end; Base.show(io::IO,::MIME\"text/plain\",::WaitingDisplay)=" *
                                "wait(Channel{Nothing}(0)); retained=WaitingDisplay(); retained"; request_id = "projection")
            @test result["success"] === false
            @test result["interrupted"] === true
            @test result["costs"]["failed_phase"] == "projection"
            @test occursin("projection", String(result["error"]))
            @test _turn(ctx, "isdefined(@__MODULE__,:retained)")["data"] === true
            observed = _turn(ctx, "Palette.costs(1)")["data"]
            @test observed["execution_seconds"] >= 0
            @test observed["projection_seconds"] === nothing
            @test observed["serialization_seconds"] >= 0
            @test observed["worker_pipe_seconds"] >= 0
            @test observed["worker_response_bytes"] > 0
        end
    end),

    ("TestSessionCli.test_costs_mark_the_first_call_and_count_compile_time", function ()
        _with_cli_session() do ctx
            first = _turn(ctx, "1 + 1")
            @test first["costs"]["first_call_in_kernel"] === true
            @test first["costs"]["compile_seconds"] >= 0
            compiled = _turn(ctx, "fresh_method(x) = x + 1; fresh_method(1)")
            @test compiled["costs"]["first_call_in_kernel"] === false
            @test compiled["costs"]["compile_seconds"] > 0
            @test compiled["costs"]["compile_seconds"] <= compiled["costs"]["execution_seconds"] + 0.05
            timed = _turn(ctx, "@time fresh_method(2)")
            @test timed["success"] === true
            @test occursin("seconds", String(timed["output"]))
            @test _turn(ctx, "Palette.costs(1)")["data"]["first_call_in_kernel"] === true
        end
    end),

    ("TestSessionCli.test_B02_reload_reports_observed_changes_and_identity_risk", function ()
        _with_cli_session() do ctx
            pkg = joinpath(ctx.task_workspace, "DeskKit")
            mkpath(joinpath(pkg, "src"))
            write(joinpath(pkg, "Project.toml"), "name = \"DeskKit\"\nuuid = \"d6481d07-6a73-43c7-921b-e9e4d583ae53\"\n")
            source = joinpath(pkg, "src", "DeskKit.jl")
            prefix = "module DeskKit\nstruct Rule; weight::Int; end\n"
            write(source, prefix * "apply(r::Rule,x)=r.weight*x\nobsolete()=:live\nend\n")
            @test _turn(ctx, "pushfirst!(LOAD_PATH,pwd()); using DeskKit; retained=DeskKit.Rule(3); DeskKit.apply(retained,7)")["data"] == 21
            write(source, prefix * "apply(r::Rule,x)=r.weight*x+3\nobsolete()=:live\nend\n")
            r = _turn(ctx, "(value=DeskKit.apply(retained,7),reload=last(Palette.reloads()))")["data"]
            @test (r["value"], r["reload"]["status"]) == (24, "reload_succeeded")
            write(source, prefix * "apply(r::Rule,x)=r.weight*x+100\nobsolete()=:live\nerror(\"partial\")\nend\n")
            r = _turn(ctx, "(value=DeskKit.apply(retained,7),reload=last(Palette.reloads()))")["data"]
            @test (r["value"], r["reload"]["status"]) == (121, "reload_failed_partial_change")
            @test !isempty(r["reload"]["methods_observed_changed"])
            @test r["reload"]["source_digest_before"] != r["reload"]["source_digest_after"]
            write(source, "module DeskKit\napply(r,x)=999\nfunction broken(\nend\n")
            r = _turn(ctx, "(value=DeskKit.apply(retained,7),reload=last(Palette.reloads()))")["data"]
            @test (r["value"], r["reload"]["status"]) == (121, "reload_failed_no_observed_change")
            write(source, prefix * "apply(r::Rule,x)=r.weight*x+3\nend\n")
            r = _turn(ctx, "last(Palette.reloads())")["data"]
            @test "obsolete" in r["surviving_deleted_definitions"]
            @test _turn(ctx, "DeskKit.obsolete()")["data"] == "live"
            origin = _turn(ctx, "Palette.provenance(:retained)")["data"]
            @test origin["origin_epoch"] == ctx.hello["epoch"]
            @test length(String(origin["source_digest"])) == 64
            @test origin["freshness"] == "definition_sources_changed"
            @test origin["definition_at_observation"]["source_digest"] != origin["definition_current"]["source_digest"]
            write(source, "module DeskKit\nstruct Rule; weight::Float64; end\napply(r::Rule,x)=r.weight*x\nend\n")
            r = _turn(ctx, "(compatible=retained isa DeskKit.Rule,reload=last(Palette.reloads()))")["data"]
            @test r["compatible"] === false
            @test r["reload"]["status"] == "reload_requires_clean_process"
            @test "Rule" in r["reload"]["identity_risks"]
            @test _turn(ctx, "Palette.provenance(:retained)")["data"]["freshness"] == "earlier_type_definition"
            _turn(ctx, "module Replaced; struct R end; f(x::R)=1; end; old_object=Replaced.R()")
            r = _turn(ctx, "module Replaced; struct R end; f(x::R)=2; end; Replaced.f(old_object)")
            @test r["success"] === false
            @test occursin("MethodError", String(r["error"]))
            @test _turn(ctx, "Palette.provenance(:old_object)")["data"]["freshness"] == "earlier_type_definition"
            previous = 0
            for generation in 0:64
                write(source, "module DeskKit\nstruct Rule; weight::Float64; end\n" *
                              "apply(r::Rule,x)=r.weight*x+$(generation)\nend\n")
                event = _turn(ctx, "nothing")
                sequence = event["reloads"][end]["sequence"]
                @test sequence > previous
                previous = sequence
            end
            history = _turn(ctx, "let r=Palette.reloads(); (length(r),last(r)[\"sequence\"]); end")["data"]
            @test history == Any[64, previous]
        end
    end),

    ("TestSessionCli.test_C_preparation_is_keyed_visible_and_offline", function ()
        _require_env()
        root = mktempdir(; prefix = "palette-preparation-test-")
        try
            repo = joinpath(root, "repo")
            mkpath(repo)
            for name in ("src", joinpath("runtime", "scripts"))
                dst = joinpath(repo, name)
                mkpath(dirname(dst))
                cp(joinpath(REPO_DIR, name), dst)
            end
            cp(joinpath(REPO_DIR, "Project.toml"), joinpath(repo, "Project.toml"))
            cp(joinpath(project_dir(), "Manifest.toml"), joinpath(repo, "Manifest.toml"))
            state_dir = joinpath(root, "state")
            command = String[host_bin(), "prepare", "--project-dir", repo, "--repo-dir", repo, "--state-dir", state_dir]
            function invoke(flags::String...)
                res = Proc.run_capture(Cmd(vcat(command, collect(flags))); timeout_s = 300.0)
                @test res.outcome === :exited
                return (res.exitcode, Json.parse(res.stdout))
            end
            @test invoke("--status")[2]["state"] == "cold"
            code, record = invoke()
            @test (code, record["state"]) == (0, "prepared")
            @test get(record, "error", nothing) === nothing
            @test record["seconds"] > 0
            first_marker() = first(filter(p -> endswith(p, ".json"), readdir(state_dir; join = true)))
            marker = first_marker()
            write(marker, Json.stringify(merge(record, Dict{String, Any}("cache_files" => Any[]))))
            @test invoke("--status")[2]["state"] == "failed"
            write(marker, Json.stringify(merge(record, Dict{String, Any}("state" => "invented"))))
            @test invoke("--status")[2]["state"] == "failed"
            write(marker, Json.stringify(record))
            reused = invoke()[2]
            @test reused["reused"] === true
            @test !haskey(reused, "previous_state")
            source = joinpath(repo, "src", "Palette.jl")
            write(source, read(source, String) * "\n# Preparation identity control\n")
            stale = invoke("--status")[2]
            @test (stale["state"], get(stale, "error", nothing)) == ("stale", nothing)
            @test invoke()[2]["state"] == "prepared"
            write(joinpath(repo, "Project.toml"), "this is invalid TOML!")
            code, record = invoke()
            @test (code, record["state"]) == (1, "failed")
            @test !occursin("\x1b[", String(record["error"]))
            @test !haskey(record, "output") && !haskey(record, "stderr")
            rec_file_data = Json.parse(read(String(record["record_file"]), String))
            @test !isempty(String(rec_file_data["stderr"]))
            @test invoke("--status")[2]["state"] == "failed"
            marker = first_marker()
            write(marker, "[]")
            @test invoke("--status")[2]["state"] == "failed"
            write(marker, Json.stringify(merge(record, Dict{String, Any}(
                "state" => "preparing",
                "pid" => getpid(),
                "process_start" => "wrong identity",
            ))))
            @test invoke("--status")[2]["state"] == "failed"
        finally
            rm(root; recursive = true, force = true)
        end
    end),

    ("TestSessionCli.test_D_mcp_restarts_revive_existing_state_and_clean_restart_loses_it", function ()
        _with_task_workspace() do ws
            state_root = mktempdir(; prefix = "palette-mcp-state-")
            try
                state = joinpath(state_root, "state")
                plugin = joinpath(state_root, "plugin")
                r_inst = Proc.run_capture(Cmd(String[
                    host_bin(), "install-plugin",
                    "--plugin-dir", plugin,
                    "--workspace-dir", ws,
                ]); timeout_s = 60.0)
                Proc.check(r_inst)
                connection = Json.parse(read(joinpath(plugin, ".mcp.json"), String))["mcpServers"]["palette"]
                cmd_bin = host_bin()
                cmd_args = String["mcp", "start"]
                env = Dict{String, Any}()
                for (k, v) in connection["env"]
                    env[String(k)] = String(v)
                end
                env["PALETTE_STATE_DIR"] = state
                env["PALETTE_SCRATCH_ROOT"] = joinpath(state_root, "scratch")

                adapter_ref = Ref{Proc.ProcHandle}(Proc.spawn(Cmd(vcat([cmd_bin], cmd_args)); env = env))
                function call(name::AbstractString, arguments::AbstractDict; success::Bool = true)
                    request = Dict{String, Any}(
                        "jsonrpc" => "2.0",
                        "id" => "test",
                        "method" => "tools/call",
                        "params" => Dict{String, Any}("name" => String(name), "arguments" => arguments),
                    )
                    Proc.write_line(adapter_ref[], Json.stringify(request))
                    line = Proc.read_line(adapter_ref[]; timeout_s = 120.0)
                    @test line !== nothing
                    reply = Json.parse(String(line))["result"]
                    @test reply["isError"] == !success
                    return Json.parse(String(reply["content"][1]["text"]))
                end
                try
                    first = call("palette", Dict("code" => "n=42; matrix=reshape(collect(1.0:9.0),3,3); f(x)=x+1; " *
                        "pending=@async wait(Channel{Nothing}(0)); write(\"durable.txt\",\"durable\"); nothing"))
                    @test first["session"]["preparation"]["state"] == "prepared"
                    @test first["revival"]["state"] == "fresh_empty_world"
                    revived = call("palette_control", Dict("action" => "restart"))
                    @test revived["epoch"] != first["epoch"]
                    @test occursin("restored exactly", String(revived["output"]))
                    @test occursin("pending (Task", String(revived["output"]))
                    @test revived["revival"]["state"] == "partially_restored"
                    @test revived["session"]["restoration"] == "partially_restored"
                    @test "lost" in revived["revival"]["states"]
                    @test revived["revival"]["counts"]["restored"] >= 2
                    witness = call("palette", Dict("code" => "(n,f(1),sum(matrix),!isdefined(@__MODULE__,:pending),read(\"durable.txt\",String))"))
                    @test witness["data"] == Any[42, 2, 45.0, true, "durable"]
                    @test !haskey(witness, "bindings")
                    @test !haskey(witness, "display")
                    @test !haskey(witness, "binding_changes")
                    inventory = call("palette", Dict("code" => "nothing", "view" => "full"))
                    @test any(row -> startswith(String(row), "matrix ("), inventory["bindings"])
                    changed = call("palette", Dict("code" => "n=43"))
                    @test any(row -> startswith(String(row), "n ("), changed["binding_changes"]["new_or_changed"])
                    costs = call("palette_control", Dict("action" => "status"))["costs"]
                    @test costs["epoch"] == revived["epoch"]
                    @test costs["host_startup_seconds"] > 0
                    @test costs["first_call"]["call"] == revived["call"]
                    @test costs["first_call"]["round_trip_seconds"] > 0
                    @test (costs["warm_calls"], costs["last_warm_call"]["call"]) == (3, changed["call"])
                    @test costs["recent_warm_median"]["compile_seconds"] >= 0
                    @test costs["recent_warm_median"]["round_trip_seconds"] > 0
                    saved = call("palette_control", Dict("action" => "restart"))
                    death = call("palette", Dict("code" => "n=999;write(\"after-death.txt\",\"file survived\");exit(19)"); success = false)
                    @test death["session_dead"] === true
                    recovered = call("palette", Dict("code" => "(n,read(\"after-death.txt\",String))"))
                    @test recovered["data"] == Any[43, "file survived"]
                    @test recovered["epoch"] != saved["epoch"]
                    @test recovered["session"]["restoration"] == "partially_restored"
                    @test occursin("was running when the kernel stopped", String(recovered["output"]))
                    @test haskey(recovered["session"], "previous_connection_failure")
                    @test occursin("unknown", String(recovered["session"]["recovery_warning"]))
                    clean = call("palette_control", Dict("action" => "restart", "restore" => false))
                    @test clean["epoch"] != revived["epoch"]
                    @test clean["revival"]["state"] == "fresh_empty_world"
                    @test isfile(joinpath(String(clean["retired_snapshot"]), "manifest.json"))
                    witness = call("palette", Dict("code" => "(isdefined(@__MODULE__,:n),isdefined(@__MODULE__,:f),read(\"durable.txt\",String))"))
                    @test witness["data"] == Any[false, false, "durable"]
                    call("palette", Dict("code" => "guard()=1"))
                    call("palette", Dict("code" => "guard()=2\nfunction incomplete("); success = false)
                    failed = call("palette", Dict("code" => "partial=123; error(\"after effect\")"); success = false)
                    @test failed["success"] === false
                    after_failure = call("palette_control", Dict("action" => "restart"))
                    @test after_failure["revival"]["state"] == "restored"
                    @test call("palette", Dict("code" => "partial"))["data"] == 123
                    @test call("palette", Dict("code" => "guard()"))["data"] == 1
                    for damage in ("corrupt", "incompatible")
                        call("palette", Dict("code" => "partial=123"))
                        _close_proc(adapter_ref[]; wait_timeout_s = 40.0)
                        manifest = joinpath(state, "manifest.json")
                        snapshot = Json.parse(read(manifest, String))
                        if damage == "corrupt"
                            write(manifest, "{")
                        else
                            write(manifest, Json.stringify(merge(snapshot, Dict{String, Any}("format" => -1))))
                        end
                        adapter_ref[] = Proc.spawn(Cmd(vcat([cmd_bin], cmd_args)); env = env)
                        damaged = call("palette", Dict("code" => "(isdefined(@__MODULE__,:partial),read(\"durable.txt\",String))"))
                        @test damaged["data"] == Any[false, "durable"]
                        @test "lost" in damaged["revival"]["states"]
                        @test damaged["session"]["restoration"] == (damage == "corrupt" ? "uncertain" : "lost")
                    end
                finally
                    _close_proc(adapter_ref[]; wait_timeout_s = 40.0)
                end
            finally
                rm(state_root; recursive = true, force = true)
            end
        end
    end),

    ("TestSessionCli.test_top_level_loops_use_soft_scope_like_the_repl", function ()
        _with_cli_session() do ctx
            r = _turn(ctx, "best = 0\nfor t in [3, 31, 18]\n    if t > best\n        best = t\n    end\nend\nbest")
            @test r["success"] === true
            @test r["data"] == 31
            @test !occursin("Warning", String(r["output"]))
        end
    end),

    ("TestSessionCli.test_session_packages_stay_loadable_after_activating_another_project", function ()
        _with_cli_session() do ctx
            r = _turn(ctx, "using Pkg; Pkg.activate(\".\"); using JSON; JSON.json([1])")
            @test r["success"] === true
            @test sort(readdir(ctx.task_workspace)) == ["marker.txt"]
        end
    end),

    ("TestSessionCli.test_kernel_exit_reports_its_exit_code", function ()
        _with_cli_session() do ctx
            r = _turn(ctx, "exit(3)")
            @test r["success"] === false
            @test get(r, "session_dead", nothing) === true
            @test occursin("exit code 3", String(r["error"]))
        end
    end),

    ("TestSessionCli.test_nothing_an_ephemeral_turn_starts_outlives_it", function ()
        _with_cli_session() do ctx
            marker = "NJL" * replace(string(uuid4()), "-" => "")[1:10]
            r = _turn(ctx, _descendant_code(marker, _ESCAPE_ATTEMPTS * _COUNT_INSIDE); ephemeral = true)
            @test r["success"] === true
            @test r["data"] == 4
            # test-policy: allow wall-clock-sleep -- grace period before checking orphan teardown ported from test_session_cli.py
            sleep(1.0)
            @test isempty(_host_processes_with(marker))
        end
    end),

    ("TestSessionCli.test_descendants_of_a_timed_out_ephemeral_child_die_with_it", function ()
        _with_cli_session() do ctx
            marker = "NJL" * replace(string(uuid4()), "-" => "")[1:10]
            code = _descendant_code(marker, _ESCAPE_ATTEMPTS * "sleep(600)")
            Proc.write_line(ctx.proc, Json.stringify(Dict("request_id" => "1", "code" => code, "ephemeral" => true)))
            seen = 0
            deadline = time() + 30.0
            while time() < deadline && seen < 4
                seen = length(_host_processes_with(marker))
                # test-policy: allow wall-clock-sleep -- polling descendant process spawn ported from test_session_cli.py
                sleep(0.2)
            end
            @test seen == 4
            line = Proc.read_line(ctx.proc; timeout_s = 120.0)
            @test line !== nothing
            r = Json.parse(String(line))
            @test occursin("time limit", String(r["error"]))
            # test-policy: allow wall-clock-sleep -- grace period before checking timed-out child teardown ported from test_session_cli.py
            sleep(1.0)
            @test isempty(_host_processes_with(marker))
        end
    end),

    ("TestSessionCli.test_persistent_kernel_descendants_do_persist_until_the_session_ends", function ()
        _with_cli_session() do ctx
            marker = "NJL" * replace(string(uuid4()), "-" => "")[1:10]
            r = _turn(ctx, _descendant_code(marker, "run(`bash -c \$desc`; wait=false); " * _COUNT_INSIDE))
            @test r["data"] == 1
            _turn(ctx, "1"; request_id = "2")
            @test length(_host_processes_with(marker)) == 1
            Proc.close_stdin(ctx.proc)
            Proc.wait_exit(ctx.proc; timeout_s = 60.0)
            # test-policy: allow wall-clock-sleep -- grace period before checking persistent descendant teardown ported from test_session_cli.py
            sleep(1.0)
            @test isempty(_host_processes_with(marker))
        end
    end),

    ("TestSessionCli.test_task_tools_reach_the_kernel_and_ephemeral_children_read_only", function ()
        _with_task_workspace() do ws
            tools = mktempdir(; prefix = "palette-task-tools-")
            proc = nothing
            try
                mkpath(joinpath(tools, "bin"))
                tool = joinpath(tools, "bin", "task-tool")
                write(tool, "#!/bin/sh\necho task-tool-ran\n")
                chmod(tool, 0o755)
                argv = vcat(session_cmd(), [
                    "--project-dir", project_dir(),
                    "--ceiling", "{}",
                    "--workspace-dir", ws,
                    "--turn-timeout", "20",
                ])
                proc = Proc.spawn(Cmd(argv); env = Dict("PALETTE_TASK_TOOLS" => tools))
                hello_line = Proc.read_line(proc; timeout_s = 60.0)
                @test hello_line !== nothing
                @test Json.parse(String(hello_line))["kind"] == "HELLO"
                code = "readchomp(`task-tool`), (try; touch(joinpath(ENV[\"PATH\"][1:findfirst(':', ENV[\"PATH\"])-1], \"x\")); \"writable\"; catch; \"read-only\"; end)"
                for (i, ephemeral) in enumerate((false, true))
                    Proc.write_line(proc, Json.stringify(Dict("request_id" => string(i - 1), "code" => code, "ephemeral" => ephemeral)))
                    rline = Proc.read_line(proc; timeout_s = 120.0)
                    @test rline !== nothing
                    r = Json.parse(String(rline))
                    @test r["success"] === true
                    @test r["data"] == Any["task-tool-ran", "read-only"]
                end
            finally
                proc !== nothing && _close_proc(proc; wait_timeout_s = 60.0)
                rm(tools; recursive = true, force = true)
            end
        end
    end),

    ("TestSessionCli.test_task_environment_and_a_named_user_reach_the_kernel", function ()
        _with_task_workspace() do ws
            env_dir = mktempdir(; prefix = "palette-task-env-")
            proc = nothing
            try
                env_file = joinpath(env_dir, "task-env")
                write(env_file, "# activation\nOCAMLLIB=/opt/ocaml/lib\nGREETING=a b=c\nPATH=/evil\nHOME=/evil\n\n")
                argv = vcat(session_cmd(), [
                    "--project-dir", project_dir(),
                    "--ceiling", "{}",
                    "--workspace-dir", ws,
                    "--turn-timeout", "20",
                ])
                proc = Proc.spawn(Cmd(argv); env = Dict("PALETTE_TASK_ENV" => env_file))
                hello_line = Proc.read_line(proc; timeout_s = 60.0)
                @test hello_line !== nothing
                @test Json.parse(String(hello_line))["kind"] == "HELLO"
                code = "(ENV[\"OCAMLLIB\"], ENV[\"GREETING\"], ENV[\"HOME\"], occursin(\"/evil\", ENV[\"PATH\"]), " *
                       "strip(read(`whoami`, String)), ENV[\"USER\"])"
                for (i, ephemeral) in enumerate((false, true))
                    Proc.write_line(proc, Json.stringify(Dict("request_id" => string(i - 1), "code" => code, "ephemeral" => ephemeral)))
                    rline = Proc.read_line(proc; timeout_s = 120.0)
                    @test rline !== nothing
                    r = Json.parse(String(rline))
                    @test r["success"] === true
                    @test r["data"] == Any["/opt/ocaml/lib", "a b=c", "/run/palette/home", false, "palette", "palette"]
                end
            finally
                proc !== nothing && _close_proc(proc; wait_timeout_s = 60.0)
                rm(env_dir; recursive = true, force = true)
            end
        end
    end),

    ("TestSessionCli.test_workspace_package_loads_ahead_of_the_kernels_copy", function ()
        _require_env()
        ws = mktempdir(; prefix = "palette-cli-pkg-")
        proc = nothing
        try
            mkpath(joinpath(ws, "src"))
            write(joinpath(ws, "Project.toml"),
                  "name = \"OrderedCollections\"\nuuid = \"bac558e1-5e72-5ebc-8fee-abe8a469f55d\"\nversion = \"2.0.1\"\n")
            write(joinpath(ws, "src", "OrderedCollections.jl"),
                  "module OrderedCollections\nconst WORKSPACE_COPY = true\nend\n")
            argv = vcat(session_cmd(), [
                "--project-dir", project_dir(),
                "--ceiling", "{}",
                "--workspace-dir", ws,
                "--turn-timeout", "60",
            ])
            proc = Proc.spawn(Cmd(argv))
            hello_line = Proc.read_line(proc; timeout_s = 60.0)
            @test hello_line !== nothing
            @test Json.parse(String(hello_line))["kind"] == "HELLO"
            code = "push!(LOAD_PATH, pwd()); using OrderedCollections; " *
                   "(isdefined(OrderedCollections, :WORKSPACE_COPY), startswith(pathof(OrderedCollections), pwd()))"
            Proc.write_line(proc, Json.stringify(Dict("request_id" => "1", "code" => code)))
            rline = Proc.read_line(proc; timeout_s = 120.0)
            @test rline !== nothing
            r = Json.parse(String(rline))
            @test r["data"] == Any[true, true]
        finally
            proc !== nothing && _close_proc(proc; wait_timeout_s = 60.0)
            rm(ws; recursive = true, force = true)
        end
    end),

    ("TestSessionCli.test_quote_that_ends_sh_early_is_explained", function ()
        _with_cli_session() do ctx
            r = _turn(ctx, "sh\"printf %s \\\"quoted\\\"\"")
            @test r["success"] === true
            @test r["output"] == "quoted"
            r = _turn(ctx, "sh\"echo \"hello")
            @test r["success"] === false
            @test occursin("a quote inside sh", String(r["error"]))
            @test occursin("`hello`", String(r["error"]))
            @test occursin("bash(PAYLOAD)", String(r["error"]))
        end
    end),

    ("TestSessionCli.test_timeout_interrupts_waiting_work_and_keeps_the_kernel", function ()
        _with_cli_session() do ctx
            _turn(ctx, "keep = 99; bg = run(`sleep 300`; wait=false); nothing")
            r = _turn(ctx, "println(\"before\"); run(`sleep 300`)")
            @test r["success"] === false
            @test get(r, "interrupted", nothing) === true
            @test !haskey(r, "session_dead")
            @test occursin("before", String(r["output"]))
            @test occursin("every binding are intact", String(r["error"]))
            @test r["costs"]["failed_phase"] == "execution"
            @test startswith(String(r["error"]), "Interrupted during execution:")
            r = _turn(ctx, "(keep, process_running(bg), strip(sh\"pgrep -c -x sleep\".stdout))")
            @test r["data"] == Any[99, true, "1"]
        end
    end),

    ("TestSessionCli.test_finished_background_processes_are_reaped", function ()
        _with_cli_session() do ctx
            r = _turn(ctx, "sh\"(sleep 0.5 &); true\"; sleep(2); strip(sh\"ps -eo stat= | grep -c ^Z || true\".stdout)")
            @test r["success"] === true
            @test r["data"] == "0"
        end
    end),

    ("TestSessionCli.test_compute_that_never_yields_stops_the_kernel", function ()
        _with_cli_session() do ctx
            r = _turn(ctx, "s = 0.0; i = 0; while true; s += sin(i); i += 1; end")
            @test r["success"] === false
            @test get(r, "session_dead", nothing) === true
            @test occursin("never yields", String(r["error"]))
            @test occursin("Every binding is gone", String(r["error"]))
        end
    end),

    ("TestSessionCli.test_turn_that_swallows_the_interrupt_stops_the_kernel", function ()
        _with_cli_session() do ctx
            r = _turn(ctx, "while true; try sleep(0.5) catch end; end")
            @test r["success"] === false
            @test get(r, "session_dead", nothing) === true
            @test occursin("kept running after being interrupted", String(r["error"]))
        end
    end),

    ("TestRepoDirResolution.test_a_binary_outside_a_checkout_needs_an_explicit_repo_dir", function ()
        tmp = mktempdir()
        try
            binary = joinpath(tmp, "palette-host")
            cp(host_bin(), binary)
            chmod(binary, 0o755)
            result = Proc.run_capture(
                Cmd(String[binary, "session", "--project-dir", tmp]);
                env = Dict{String, Any}("PALETTE_REPO_DIR" => nothing),
                timeout_s = 60.0,
            )
            @test result.outcome === :exited
            @test result.exitcode == 2
            @test occursin("no Palette checkout found", result.stderr)
        finally
            rm(tmp; recursive = true, force = true)
        end
    end),
]

if abspath(PROGRAM_FILE) == @__FILE__
    exit(run_suite_cli("test_session_cli", CASES, ARGS))
end
