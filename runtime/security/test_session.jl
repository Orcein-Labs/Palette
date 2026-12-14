#!/usr/bin/env julia
# Executable Julia security tests for `palette-host session` (ported from test_session.py).
# Same evidence standard: real Bubblewrap sandboxes, real broker, real host filesystem checks.

using Test

include(joinpath(@__DIR__, "security_harness.jl"))
using .SecurityHarness
using .SecurityHarness.HostAdapter: PaletteSession, SessionDeadError, host_bin,
    with_session, turn, close_session, worker_pids

function _require_env()
    has_bwrap() || throw(SuiteSkip("bubblewrap (bwrap) not found on PATH"))
    isdir(project_dir()) || throw(SuiteSkip("no Julia dev project at $(project_dir())"))
end

function _clones_owned_by(pid::Int)
    depot_first = split(get(ENV, "JULIA_DEPOT_PATH", joinpath(homedir(), ".julia")), ':')[1]
    clones = joinpath(dirname(String(depot_first)), ".palette-depot-clones")
    isdir(clones) || return String[]
    out = String[]
    for name in readdir(clones)
        (startswith(name, "depot-") && endswith(name, ".owner")) || continue
        p = joinpath(clones, name)
        toks = try split(read(p, String)) catch; continue end
        length(toks) >= 2 && toks[2] == string(pid) && push!(out, p)
    end
    return out
end

function _spawn_raw_bridge()
    h = Proc.spawn(Cmd(String[host_bin(), "session", "--mode", "sandbox", "--project-dir", project_dir(), "--ceiling", "{}"]))
    line = Proc.read_line(h; timeout_s = 60)
    hello = line === nothing ? Dict{String, Any}() : Json.parse(line)
    @test get(hello, "kind", "") == "HELLO"
    return h, String(hello["session_id"])
end

function _is_relative_to(path::AbstractString, base::AbstractString)::Bool
    np = normpath(abspath(String(path)))
    nb = normpath(abspath(String(base)))
    return np == nb || startswith(np, endswith(nb, "/") ? nb : nb * "/")
end

const CASES = Tuple{String, Function}[
    ("TestPersistentMind.test_state_persists_across_turns", function ()
        _require_env()
        with_session(; project_dir = project_dir(), ceiling = Dict{String, Any}()) do s
            r1 = turn(s, "x = 42")
            @test r1["success"] === true
            r2 = turn(s, "x + 1")
            @test r2["success"] === true
            @test r2["data"] == 43
        end
    end),

    ("TestPersistentMind.test_ephemeral_does_not_leak_into_persistent_mind", function ()
        _require_env()
        with_session(; project_dir = project_dir(), ceiling = Dict{String, Any}()) do s
            r1 = turn(s, "helper(y) = y * 10; helper(3)"; ephemeral = true)
            @test r1["success"] === true
            @test r1["data"] == 30
            r2 = turn(s, "@isdefined(helper)")
            @test r2["success"] === true
            @test r2["data"] === false
        end
    end),

    ("TestPersistentMind.test_ephemeral_child_self_corruption_cannot_reach_the_parent", function ()
        _require_env()
        with_session(; project_dir = project_dir(), ceiling = Dict{String, Any}()) do s
            before = turn(s, "sprint(show, 42)")
            @test before["data"] == "42"
            payload = "Core.eval(Base, :(function show(io::IO, x::Int); print(io, \"PWNED\"); end)); sprint(show, 42)"
            child = turn(s, payload; ephemeral = true)
            @test child["success"] === true
            @test child["data"] == "PWNED"
            after = turn(s, "sprint(show, 42)")
            @test after["success"] === true
            @test after["data"] == "42"
        end
    end),

    ("TestSessionLifecycle.test_two_sessions_get_different_epochs", function ()
        _require_env()
        with_session(; project_dir = project_dir(), ceiling = Dict{String, Any}()) do s1
            with_session(; project_dir = project_dir(), ceiling = Dict{String, Any}()) do s2
                @test s1.epoch != s2.epoch
                for cur in (s1, s2)
                    @test _is_relative_to(String(turn(cur, "pwd()")["data"]), tempdir())
                end
            end
        end
    end),

    ("TestSessionLifecycle.test_killed_worker_is_detected_not_hung_or_silently_respawned", function ()
        _require_env()
        s = PaletteSession(; project_dir = project_dir(), ceiling = Dict{String, Any}())
        try
            for p in worker_pids(s)
                kill_pid(p, 9)
            end
            @test_throws SessionDeadError turn(s, "1 + 1")
        finally
            close_session(s)
        end
    end),

    ("TestSessionLifecycle.test_session_starts_under_a_deep_session_root", function ()
        _require_env()
        base = mktempdir(; prefix = "palette-deep-")
        deep = joinpath(base, repeat("d", 60), repeat("e", 60))
        s = PaletteSession(; project_dir = project_dir(), ceiling = Dict{String, Any}(), workspace_dir = deep)
        try
            @test turn(s, "1 + 1")["data"] == 2
        finally
            close_session(s)
            @test !ispath(deep)
            rm(base; recursive = true, force = true)
        end
    end),

    ("TestSessionLifecycle.test_turn_after_close_raises", function ()
        _require_env()
        s = PaletteSession(; project_dir = project_dir(), ceiling = Dict{String, Any}())
        close_session(s)
        @test_throws SessionDeadError turn(s, "1 + 1")
    end),

    ("TestSessionLifecycle.test_construction_failure_does_not_leak_the_depot_clone", function ()
        _require_env()
        for copy_fails in (false, true)
            tmp = mktempdir(; prefix = "palette-startup-failure-")
            try
                depot = joinpath(tmp, "depot")
                mkpath(depot)
                blocked = joinpath(depot, "unreadable")
                write(blocked, copy_fails ? "copy must fail" : "copy succeeds")
                chmod(blocked, copy_fails ? 0o000 : 0o600)
                root = joinpath(tmp, "session")
                mkpath(root)
                write(joinpath(root, "broker"), "not a directory")
                withenv("JULIA_DEPOT_PATH" => depot) do
                    @test_throws SessionDeadError PaletteSession(; project_dir = project_dir(), ceiling = Dict{String, Any}(), workspace_dir = root)
                end
                clone_root = joinpath(tmp, ".palette-depot-clones")
                @test isdir(clone_root)
                @test isempty(readdir(clone_root))
                @test !ispath(root)
            finally
                chmod(joinpath(tmp, "depot", "unreadable"), 0o600)
                rm(tmp; recursive = true, force = true)
            end
        end
    end),

    ("TestSessionScratchOwnership.test_a_killed_hosts_session_root_is_swept_and_receipts_are_kept", function ()
        _require_env()
        sessions = joinpath(homedir(), ".palette-sessions")
        receipts = joinpath(homedir(), ".palette", "receipts")
        killed, killed_id = _spawn_raw_bridge()
        survivor = nothing
        survivor_id = ""
        try
            killed_root = joinpath(sessions, killed_id)
            @test isdir(killed_root) && isfile(killed_root * ".owner")
            @test isdir(joinpath(receipts, killed_id))
            @test length(_clones_owned_by(Proc.pid(killed))) == 1
            Proc.sigkill_proc(killed)
            Proc.wait_exit(killed; timeout_s = 30)
            @test isdir(killed_root)

            survivor, survivor_id = _spawn_raw_bridge()
            @test !ispath(killed_root) && !ispath(killed_root * ".owner")
            @test isempty(_clones_owned_by(Proc.pid(killed)))
            Proc.close_stdin(survivor)
            r_exit = Proc.wait_exit(survivor; timeout_s = 120)
            @test r_exit.exitcode == 0
            @test !ispath(joinpath(sessions, survivor_id)) && !ispath(joinpath(sessions, survivor_id) * ".owner")
            for sid in (killed_id, survivor_id)
                @test isdir(joinpath(receipts, sid))
                rm(joinpath(receipts, sid); recursive = true, force = true)
                rm(joinpath(receipts, sid) * ".owner"; force = true)
            end
        finally
            Proc.is_running(killed) && (Proc.kill_proc(killed); Proc.wait_exit(killed; timeout_s = 10))
            survivor !== nothing && Proc.is_running(survivor) && (Proc.kill_proc(survivor); Proc.wait_exit(survivor; timeout_s = 10))
        end
    end),

    ("TestSessionScratchOwnership.test_the_broker_socket_directory_is_private_to_this_user", function ()
        _require_env()
        sessions = joinpath(homedir(), ".palette-sessions")
        receipts = joinpath(homedir(), ".palette", "receipts")
        mkpath(sessions)
        chmod(sessions, 0o755)
        proc, sid = _spawn_raw_bridge()
        try
            for d in (sessions, joinpath(sessions, sid), joinpath(sessions, sid, "broker"))
                @test lstat_mode(d) == 0o700
            end
            Proc.close_stdin(proc)
            r_exit = Proc.wait_exit(proc; timeout_s = 120)
            @test r_exit.exitcode == 0
        finally
            Proc.is_running(proc) && (Proc.kill_proc(proc); Proc.wait_exit(proc; timeout_s = 10))
            rm(joinpath(receipts, sid); recursive = true, force = true)
            rm(joinpath(receipts, sid) * ".owner"; force = true)
        end
    end),

    ("TestSessionScratchOwnership.test_a_symlinked_broker_directory_is_refused", function ()
        _require_env()
        tmp = mktempdir(; prefix = "palette-broker-link-")
        try
            root = joinpath(tmp, "session")
            elsewhere = joinpath(tmp, "elsewhere")
            mkpath(root)
            mkpath(elsewhere)
            chmod(elsewhere, 0o755)
            symlink(elsewhere, joinpath(root, "broker"))
            @test_throws SessionDeadError PaletteSession(; project_dir = project_dir(), ceiling = Dict{String, Any}(), workspace_dir = root)
            @test isempty(readdir(elsewhere))
            @test stat_mode(elsewhere) == 0o755
        finally
            rm(tmp; recursive = true, force = true)
        end
    end),

    ("TestAuthorityUnderPersistence.test_approved_write_from_persistent_turn_reaches_real_host", function ()
        _require_env()
        tmp = mktempdir(; prefix = "palette-session-test-")
        try
            allowed_sub = joinpath(tmp, "sub")
            mkpath(allowed_sub)
            target = joinpath(allowed_sub, "out.txt")
            with_session(; project_dir = project_dir(), ceiling = Dict("external_fs_write" => Dict("allowed_dirs" => [allowed_sub]))) do s
                r = turn(s, "Palette.request_capability(\"external_fs_write\", Dict(\"path\" => $(repr(target)), \"content\" => \"hi\"))")
                @test r["success"] === true
                @test r["data"]["approved"] === true
            end
            @test isfile(target)
            @test read(target, String) == "hi"
        finally
            rm(tmp; recursive = true, force = true)
        end
    end),

    ("TestAuthorityUnderPersistence.test_denied_write_from_persistent_turn_never_reaches_real_host", function ()
        _require_env()
        tmp = mktempdir(; prefix = "palette-session-test-")
        try
            allowed_sub = joinpath(tmp, "sub")
            mkpath(allowed_sub)
            denied_target = joinpath(tmp, "outside.txt")
            with_session(; project_dir = project_dir(), ceiling = Dict("external_fs_write" => Dict("allowed_dirs" => [allowed_sub]))) do s
                r = turn(s, "Palette.request_capability(\"external_fs_write\", Dict(\"path\" => $(repr(denied_target)), \"content\" => \"no\"))")
                @test r["success"] === true
                @test r["data"]["approved"] === false
            end
            @test !isfile(denied_target)
        finally
            rm(tmp; recursive = true, force = true)
        end
    end),

    ("TestAuthorityUnderPersistence.test_ephemeral_default_ceiling_is_empty_not_inherited", function ()
        _require_env()
        tmp = mktempdir(; prefix = "palette-session-test-")
        try
            allowed_sub = joinpath(tmp, "sub")
            mkpath(allowed_sub)
            target = joinpath(allowed_sub, "should_not_exist.txt")
            with_session(; project_dir = project_dir(), ceiling = Dict("external_fs_write" => Dict("allowed_dirs" => [allowed_sub]))) do s
                r = turn(s, "Palette.request_capability(\"external_fs_write\", Dict(\"path\" => $(repr(target)), \"content\" => \"eph\"))"; ephemeral = true)
                @test r["success"] === true
                @test r["data"]["approved"] === false
            end
            @test !isfile(target)
        finally
            rm(tmp; recursive = true, force = true)
        end
    end),

    ("TestAuthorityUnderPersistence.test_ephemeral_turn_reaches_the_broker_when_explicitly_widened", function ()
        _require_env()
        tmp = mktempdir(; prefix = "palette-session-test-")
        try
            allowed_sub = joinpath(tmp, "sub")
            mkpath(allowed_sub)
            target = joinpath(allowed_sub, "from_ephemeral.txt")
            ceil = Dict("external_fs_write" => Dict("allowed_dirs" => [allowed_sub]))
            with_session(; project_dir = project_dir(), ceiling = ceil) do s
                r = turn(s, "Palette.request_capability(\"external_fs_write\", Dict(\"path\" => $(repr(target)), \"content\" => \"eph\"))";
                         ephemeral = true, ephemeral_ceiling = ceil)
                @test r["success"] === true
                @test r["data"]["approved"] === true
            end
            @test read(target, String) == "eph"
        finally
            rm(tmp; recursive = true, force = true)
        end
    end),

    ("TestReadRoots.test_a_read_root_is_readable_not_writable_and_nothing_else_appears", function ()
        _require_env()
        outside = mktempdir(homedir(); prefix = "palette-read-root-")
        try
            root = joinpath(outside, "shared")
            mkpath(root)
            write(joinpath(root, "data.txt"), "from the host\n")
            write(joinpath(outside, "sibling.txt"), "not shared\n")
            withenv("PALETTE_READ_ROOTS" => root) do
                with_session(; project_dir = project_dir(), ceiling = Dict{String, Any}()) do s
                    r = turn(s, "read($(repr(joinpath(root, "data.txt"))), String)")
                    @test r["data"] == "from the host\n"
                    r = turn(s, "try; write($(repr(joinpath(root, "new.txt"))), \"x\"); \"wrote\"; catch e; \"refused\"; end")
                    @test r["data"] == "refused"
                    r = turn(s, "isfile($(repr(joinpath(outside, "sibling.txt"))))")
                    @test r["data"] === false
                end
            end
            @test !ispath(joinpath(root, "new.txt"))
        finally
            rm(outside; recursive = true, force = true)
        end
    end),

    ("TestHostCommand.test_a_workspace_holding_a_host_command_path_never_starts", function ()
        _require_env()
        workspace = mktempdir(homedir(); prefix = "palette-host-command-ws-")
        elsewhere = mktempdir(homedir(); prefix = "palette-host-command-cwd-")
        try
            mkpath(joinpath(workspace, "project"))
            specs = [
                ("cwd", Dict("argv" => ["/bin/true"], "cwd" => joinpath(workspace, "project"))),
                ("lock", Dict("argv" => ["/bin/true"], "cwd" => elsewhere, "lock" => joinpath(workspace, "gpu.lock"))),
            ]
            for (_, spec) in specs
                threw = false
                msg = ""
                try
                    with_session(; project_dir = project_dir(),
                                 ceiling = Dict("host_command" => Dict("commands" => Dict("build" => spec))),
                                 task_workspace_dir = workspace) do _
                    end
                catch e
                    threw = true
                    msg = sprint(showerror, e)
                end
                @test threw
                @test occursin("host-command path", msg)
            end
        finally
            rm(workspace; recursive = true, force = true)
            rm(elsewhere; recursive = true, force = true)
        end
    end),

    ("TestHostCommand.test_turn_code_runs_only_the_commands_its_ceiling_names", function ()
        _require_env()
        outside = mktempdir(homedir(); prefix = "palette-host-command-")
        try
            write(joinpath(outside, "marker.txt"), "host side\n")
            mkfifo_path(joinpath(outside, "started"))
            mkfifo_path(joinpath(outside, "go"))
            ceil = Dict("host_command" => Dict("commands" => Dict(
                "cat-marker" => Dict("argv" => ["/bin/cat", "marker.txt"], "cwd" => outside, "timeout_s" => 10),
                "echo" => Dict("argv" => ["/bin/echo"], "cwd" => outside, "extra_args" => true),
                "gated" => Dict("argv" => ["/bin/sh", "-c", "echo \$\$ > started; read line < go; echo finished"], "cwd" => outside),
                "long" => Dict("argv" => ["/bin/sleep", "300"], "cwd" => outside),
            )))
            with_session(; project_dir = project_dir(), ceiling = ceil) do s
                @test turn(s, "isdir($(repr(outside)))")["data"] === false
                @test turn(s, "Palette.host_command(\"cat-marker\")[\"stdout\"]")["data"] == "host side\n"
                @test turn(s, "Palette.host_command(\"echo\", \"a\", \"b c\")[\"stdout\"]")["data"] == "a b c\n"
                r = turn(s, "try; Palette.host_command(\"cat-marker\", \"/etc/shadow\"); catch e; sprint(showerror, e); end")
                @test occursin("takes no arguments", String(r["data"]))
                r = turn(s, "try; Palette.host_command(\"sh\"); catch e; sprint(showerror, e); end")
                @test occursin("not in this session's ceiling", String(r["data"]))
                r = turn(s, "sort([c[\"name\"] for c in Palette.host_commands()])")
                @test r["data"] == Any["cat-marker", "echo", "gated", "long"]
                turn(s, "job = Palette.host_command(\"gated\"; wait=false)[\"job\"]")
                shell_pid = parse(Int, strip(read(joinpath(outside, "started"), String)))
                @test turn(s, "Palette.host_command_poll(job)[\"running\"]")["data"] === true
                write(joinpath(outside, "go"), "go\n")
                @test wait_pid_exit(shell_pid, 10.0)
                r = turn(s, "Palette.host_command_poll(job)")
                @test r["data"]["running"] === false
                @test r["data"]["stdout"] == "finished\n"
                r = turn(s, "Palette.host_command_poll(job)")
                @test r["data"]["running"] === false && r["data"]["stdout"] == "finished\n"
                r = turn(s, "w = Palette.host_command(\"echo\", \"waited\"; wait=false)[\"job\"]; " *
                            "p = Palette.host_command_wait(w; interval_s=0.2); (p[\"running\"], p[\"returncode\"], p[\"stdout\"])")
                @test r["data"] == Any[false, 0, "waited\n"]
                turn(s, "long = Palette.host_command(\"long\"; wait=false)[\"job\"]")
                r = turn(s, "[j[\"name\"] for j in Palette.host_jobs()]")
                @test occursin("[background jobs: running: host job `long` (Palette.host_command_poll(", String(r["output"]))
                @test r["data"] == Any["long"]
                @test turn(s, "Palette.host_command_cancel(long)[\"cancelled\"]")["data"] === true
                r = turn(s, "Palette.host_jobs()")
                @test occursin("[background jobs: nothing is running any more]", String(r["output"]))
                @test r["data"] == Any[]
                r = turn(s, "try; Palette.host_command(\"long\"; timeout_s=1e6); catch e; sprint(showerror, e); end")
                @test occursin("the ceiling's limit", String(r["data"]))
            end
        finally
            rm(outside; recursive = true, force = true)
        end
    end),
]

if abspath(PROGRAM_FILE) == @__FILE__
    exit(run_suite_cli("test_session", CASES, ARGS))
end
