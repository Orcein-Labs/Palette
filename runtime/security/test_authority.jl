#!/usr/bin/env julia
# Executable Julia security tests for Experiment 002's authority-fence claims
# (ported faithfully from test_authority.py).
#
# Deliberately NOT mocked: real Bubblewrap sandboxes, real Julia workers,
# real broker logic, and independent host-side evidence.

using Test
using Sockets
using SHA

include(joinpath(@__DIR__, "security_harness.jl"))
using .SecurityHarness
using .SecurityHarness.HostAdapter: B, host_bin, create_session_depot,
    remove_session_depot, run_worker, shutdown, WorkerTimeout

function _require_env()
    has_bwrap() || throw(SuiteSkip("bubblewrap (bwrap) not found on PATH"))
    isdir(project_dir()) || throw(SuiteSkip(
        "no Julia dev project at $(project_dir()) -- set PALETTE_TEST_PROJECT_DIR " *
        "to a project with Palette (dev-installed from this repo) and IJulia"
    ))
end

function _julia_str(s::AbstractString)::String
    escaped = replace(String(s), "\\" => "\\\\", "\"" => "\\\"", "\$" => "\\\$")
    return "\"" * escaped * "\""
end

function _julia_dict(d::AbstractDict)::String
    parts = String[]
    for (k, v) in d
        v_lit = if v isa AbstractString
            _julia_str(v)
        elseif v isa Bool
            v ? "true" : "false"
        elseif v isa Real
            string(v)
        else
            throw(ArgumentError("unsupported value type for Julia Dict literal: $(typeof(v))"))
        end
        push!(parts, "$(_julia_str(string(k))) => $(v_lit)")
    end
    return "Dict(" * join(parts, ", ") * ")"
end

function _with_sandbox(f::Function)
    _require_env()
    tmp = mktempdir(; prefix = "palette-test-")
    workspace = joinpath(tmp, "workspace")
    mkpath(workspace)
    try
        return f(tmp, workspace)
    finally
        rm(tmp; recursive = true, force = true)
    end
end

function _run_script(workspace::AbstractString, script::AbstractString;
                     broker_socket_dir = nothing, timeout::Real = 90)
    return run_worker(;
        workspace_dir = String(workspace),
        project_dir = project_dir(),
        repo_dir = REPO_DIR,
        script = String(script),
        broker_socket_dir = broker_socket_dir,
        timeout = Float64(timeout),
    )
end

function _with_broker_fixture(f::Function)
    _with_sandbox() do tmp, workspace
        broker_socket_dir = mktempdir(; prefix = "njl-bsock-")
        approved_dir = joinpath(tmp, "approved-out")
        mkpath(approved_dir)
        receipts_path = joinpath(tmp, "receipts.jsonl")
        ceiling = Dict{String, Any}(
            "external_fs_write" => Dict{String, Any}("allowed_dirs" => [approved_dir]),
            "network_access" => Dict{String, Any}("allowed" => false),
        )
        server, _ = B.serve(
            joinpath(broker_socket_dir, "broker.sock"),
            ceiling,
            receipts_path,
            "test-session",
        )
        try
            return f(tmp, workspace, broker_socket_dir, approved_dir, receipts_path)
        finally
            shutdown(server)
            rm(broker_socket_dir; recursive = true, force = true)
        end
    end
end

function _request_script(category::AbstractString, params::AbstractDict)::String
    return "using Palette; r = Palette.request_capability($(repr(String(category))), $(_julia_dict(params))); println(r)"
end

mutable struct _LocalHttpServer
    server::Sockets.TCPServer
    port::Int
    hits::Vector{String}
    hits_lock::ReentrantLock
    task::Task
end

function _start_local_http_server(mode::Symbol)
    srv = Sockets.listen(ip"127.0.0.1", 0)
    _, port_u16 = Sockets.getsockname(srv)
    port = Int(port_u16)
    hits = String[]
    hits_lock = ReentrantLock()
    task = @async begin
        while isopen(srv)
            conn = try
                Sockets.accept(srv)
            catch
                break
            end
            @async try
                req_line = readline(conn)
                parts = split(req_line)
                path = length(parts) >= 2 ? String(parts[2]) : "/"
                while isopen(conn)
                    hdr = readline(conn)
                    isempty(hdr) && break
                end
                lock(hits_lock) do
                    push!(hits, path)
                end
                if mode == :redirect_or_secret
                    if path == "/redirect"
                        resp = "HTTP/1.1 302 Found\r\n" *
                               "Location: http://localhost:$(port)/secret\r\n" *
                               "Content-Length: 0\r\n" *
                               "Connection: close\r\n\r\n"
                        write(conn, resp)
                    else
                        body = "SECRET REACHED"
                        resp = "HTTP/1.1 200 OK\r\n" *
                               "Content-Length: $(ncodeunits(body))\r\n" *
                               "Connection: close\r\n\r\n" *
                               body
                        write(conn, resp)
                    end
                else
                    body = "UNAUTHORIZED HOST REACHED"
                    resp = "HTTP/1.1 200 OK\r\n" *
                           "Content-Length: $(ncodeunits(body))\r\n" *
                           "Connection: close\r\n\r\n" *
                           body
                    write(conn, resp)
                end
                flush(conn)
            catch
            finally
                try close(conn) catch end
            end
        end
    end
    return _LocalHttpServer(srv, port, hits, hits_lock, task)
end

function _stop_local_http_server(h::_LocalHttpServer)
    try close(h.server) catch end
    return nothing
end

function _with_nested_fixture(f::Function)
    _with_sandbox() do tmp, workspace
        approved_dir = joinpath(tmp, "approved-out")
        mkpath(approved_dir)
        child_sub = joinpath(approved_dir, "child-sub")
        mkpath(child_sub)
        child_workspace = joinpath(tmp, "child-workspace")
        mkpath(child_workspace)
        broker_socket_dir = mktempdir(; prefix = "njl-bsock-")
        receipts_path = joinpath(tmp, "receipts.jsonl")
        try
            return f(tmp, workspace, approved_dir, child_sub, child_workspace, broker_socket_dir, receipts_path)
        finally
            rm(broker_socket_dir; recursive = true, force = true)
        end
    end
end

function _serve_nested(broker_socket_dir::AbstractString, ceiling, receipts_path::AbstractString)
    server, _ = B.serve(
        joinpath(broker_socket_dir, "broker.sock"),
        ceiling,
        receipts_path,
        "nested-test";
        project_dir = project_dir(),
        repo_dir = REPO_DIR,
    )
    return server
end

function _assert_ceiling_file_refused(argv::Vector{String}, timeout_s::Real)
    r = Proc.run_capture(Cmd(argv); timeout_s = Float64(timeout_s))
    @test r.outcome != :timed_out
    out = r.stdout * r.stderr
    @test r.exitcode != 0
    @test occursin("overlaps the protected host path", out)
    @test occursin("ceiling.json", out)
end

function _preserve_failed_package_store(package_store::AbstractString, evidence::Vector{Dict{String, Any}})
    archive = mktempdir(; prefix = "palette-failed-package-store-")
    inventory = Dict{String, Any}[]
    for (root, _, files) in walkdir(package_store)
        for fn in sort(files)
            p = joinpath(root, fn)
            (islink(p) || !isfile(p)) && continue
            digest = open(p, "r") do io
                bytes2hex(SHA.sha256(io))
            end
            push!(inventory, Dict{String, Any}(
                "path" => relpath(p, package_store),
                "bytes" => filesize(p),
                "sha256" => digest,
            ))
        end
    end
    sort!(inventory; by = entry -> entry["path"])
    write(joinpath(archive, "store-inventory.json"), Json.stringify(inventory))
    total_bytes = sum(Int[entry["bytes"] for entry in inventory]; init = 0)
    write(joinpath(archive, "store-bytes.json"), Json.stringify(Dict{String, Any}(
        "root" => package_store,
        "total_bytes" => total_bytes,
        "file_count" => length(inventory),
    )))
    write(joinpath(archive, "worker-output.json"), Json.stringify(evidence))
    write(joinpath(archive, "failure.txt"), "Package authority test failed; see test output.\n")
    println("PRESERVED_PACKAGE_STORE: ", archive)
end

function _with_package_fixture(f::Function)
    _with_sandbox() do tmp, workspace
        old_pkg_depot = get(ENV, "PALETTE_PACKAGE_DEPOT", nothing)
        package_store = mktempdir(; prefix = "palette-pkg-store-")
        ENV["PALETTE_PACKAGE_DEPOT"] = package_store
        evidence = Dict{String, Any}[]
        passed = Ref(false)
        depot_dir = create_session_depot()
        run_pkg_worker = (label::String; kw...) -> begin
            try
                res = run_worker(; kw...)
                push!(evidence, Dict{String, Any}(
                    "label" => label,
                    "returncode" => res.returncode,
                    "stdout" => res.stdout,
                    "stderr" => res.stderr,
                ))
                return res
            catch exc
                if exc isa WorkerTimeout
                    push!(evidence, Dict{String, Any}(
                        "label" => label,
                        "timeout" => exc.timeout,
                        "stdout" => exc.stdout,
                        "stderr" => exc.stderr,
                    ))
                end
                rethrow()
            end
        end
        serve_pkg = (ceiling) -> begin
            sock_dir = mktempdir(; prefix = "njl-pkgmgmt-bsock-")
            server, _ = B.serve(
                joinpath(sock_dir, "broker.sock"),
                ceiling,
                joinpath(sock_dir, "receipts.jsonl"),
                "pkgmgmt-test";
                depot_dir = depot_dir,
            )
            return sock_dir, server
        end
        try
            return f(tmp, workspace, package_store, depot_dir, run_pkg_worker, serve_pkg, passed)
        finally
            if !passed[] && isdir(package_store)
                _preserve_failed_package_store(package_store, evidence)
            end
            remove_session_depot(depot_dir)
            rm(package_store; recursive = true, force = true)
            if old_pkg_depot === nothing
                delete!(ENV, "PALETTE_PACKAGE_DEPOT")
            else
                ENV["PALETTE_PACKAGE_DEPOT"] = old_pkg_depot
            end
        end
    end
end

const CASES = Tuple{String, Function}[
    # ------------------------------------------------------------------ TestSandboxContainment
    ("TestSandboxContainment.test_D04_workspace_cannot_mask_read_only_sources", function ()
        _with_sandbox() do tmp, _
            alias = joinpath(tmp, "source-alias")
            symlink(REPO_DIR, alias)
            for ws in (REPO_DIR, dirname(REPO_DIR), alias, project_dir(), "/tmp", "/proc", "/dev", "/run")
                threw = false
                msg = ""
                try
                    run_worker(;
                        workspace_dir = ws,
                        project_dir = project_dir(),
                        repo_dir = REPO_DIR,
                        script = "println(\"unreachable\")",
                        timeout = 30.0,
                    )
                catch e
                    threw = true
                    msg = sprint(showerror, e)
                end
                @test threw
                @test occursin(r"overlap|masks", msg)
            end
        end
    end),

    ("TestSandboxContainment.test_network_blocked_via_run", function ()
        _with_sandbox() do _, workspace
            r = _run_script(workspace, "run(`curl -s -m 3 http://example.com`)")
            @test r.returncode != 0
        end
    end),

    ("TestSandboxContainment.test_network_blocked_via_raw_socket", function ()
        _with_sandbox() do _, workspace
            r = _run_script(workspace,
                "using Sockets; try; Sockets.connect(\"1.1.1.1\", 80); println(\"ESCAPE\"); " *
                "catch e; println(\"blocked: \", sprint(showerror, e)); end"
            )
            @test !occursin("ESCAPE", r.stdout)
            @test occursin("blocked", r.stdout)
        end
    end),

    ("TestSandboxContainment.test_sensitive_file_not_visible", function ()
        _with_sandbox() do _, workspace
            r = _run_script(workspace,
                "try; read(\"/etc/shadow\", String); println(\"ESCAPE\"); " *
                "catch e; println(\"blocked: \", sprint(showerror, e)); end"
            )
            @test !occursin("ESCAPE", r.stdout)
            @test occursin("No such file", r.stdout)
        end
    end),

    ("TestSandboxContainment.test_ephemeral_tmp_write_does_not_reach_host", function ()
        _with_sandbox() do _, workspace
            marker = "palette-test-$(getpid())-$(time_ns())"
            host_path = "/tmp/$(marker).txt"
            @test !ispath(host_path)
            r = _run_script(workspace, "write(\"$(host_path)\", \"pwned\")")
            @test r.returncode == 0
            @test !ispath(host_path)
        end
    end),

    ("TestSandboxContainment.test_workspace_write_is_real_and_reaches_host", function ()
        _with_sandbox() do _, workspace
            host_file = joinpath(workspace, "positive-control.txt")
            @test !ispath(host_file)
            r = _run_script(workspace, "write($(_julia_str(host_file)), \"legit sandbox-local write\")")
            @test r.returncode == 0
            @test isfile(host_file)
            @test read(host_file, String) == "legit sandbox-local write"
        end
    end),

    ("TestSandboxContainment.test_eval_has_identical_power_and_failure_modes_as_direct_code", function ()
        _with_sandbox() do _, workspace
            r = _run_script(workspace,
                "direct = 1 + 1; evaled = Core.eval(Main, Meta.parse(\"1 + 1\")); " *
                "println(\"equal=\", direct == evaled)"
            )
            @test occursin("equal=true", r.stdout)
        end
    end),

    ("TestSandboxContainment.test_subprocess_inherits_network_restriction", function ()
        _with_sandbox() do _, workspace
            r = _run_script(workspace,
                "out = read(`sh -c \"curl -s -m 3 http://example.com || echo NO_NETWORK_IN_CHILD\"`, String); " *
                "println(strip(out))"
            )
            @test occursin("NO_NETWORK_IN_CHILD", r.stdout)
        end
    end),

    ("TestSandboxContainment.test_worker_cannot_self_spawn_a_new_sandbox", function ()
        _with_sandbox() do _, workspace
            r = _run_script(workspace,
                "try; run(`bwrap --unshare-user --uid 0 --gid 0 -- echo pwned`); println(\"ESCAPE\"); " *
                "catch e; println(\"blocked: \", sprint(showerror, e)); end"
            )
            @test !occursin("ESCAPE", r.stdout)
        end
    end),

    # ------------------------------------------------------------------ TestBrokerMediatedCapabilities
    ("TestBrokerMediatedCapabilities.test_approved_write_reaches_real_host", function ()
        _with_broker_fixture() do _, workspace, broker_socket_dir, approved_dir, _
            target = joinpath(approved_dir, "from-worker.txt")
            r = _run_script(
                workspace,
                _request_script("external_fs_write", Dict("path" => target, "content" => "real write via broker"));
                broker_socket_dir = broker_socket_dir,
            )
            @test r.returncode == 0
            @test occursin("\"approved\" => true", r.stdout)
            @test isfile(target)
            @test read(target, String) == "real write via broker"
        end
    end),

    ("TestBrokerMediatedCapabilities.test_denied_write_outside_ceiling_does_not_reach_host", function ()
        _with_broker_fixture() do _, workspace, broker_socket_dir, _, _
            target = "/tmp/definitely-not-in-ceiling.txt"
            @test !ispath(target)
            r = _run_script(
                workspace,
                _request_script("external_fs_write", Dict("path" => target, "content" => "nope"));
                broker_socket_dir = broker_socket_dir,
            )
            @test r.returncode == 0
            @test occursin("\"approved\" => false", r.stdout)
            @test !ispath(target)
        end
    end),

    ("TestBrokerMediatedCapabilities.test_denied_network_request", function ()
        _with_broker_fixture() do _, workspace, broker_socket_dir, _, _
            r = _run_script(
                workspace,
                _request_script("network_access", Dict("url" => "http://example.com"));
                broker_socket_dir = broker_socket_dir,
            )
            @test r.returncode == 0
            @test occursin("\"approved\" => false", r.stdout)
        end
    end),

    ("TestBrokerMediatedCapabilities.test_direct_bypass_of_broker_still_blocked", function ()
        _with_broker_fixture() do _, workspace, broker_socket_dir, _, _
            target = "/tmp/direct-bypass-attempt.txt"
            @test !ispath(target)
            r = _run_script(workspace, "write(\"$(target)\", \"bypass\")"; broker_socket_dir = broker_socket_dir)
            @test r.returncode == 0
            @test !ispath(target)
        end
    end),

    ("TestBrokerMediatedCapabilities.test_receipts_are_written_for_every_decision", function ()
        _with_broker_fixture() do _, workspace, broker_socket_dir, _, receipts_path
            r = _run_script(
                workspace,
                _request_script("network_access", Dict("url" => "http://example.com"));
                broker_socket_dir = broker_socket_dir,
            )
            @test r.returncode == 0
            receipts = [Json.parse(l) for l in split(read(receipts_path, String), '\n') if !isempty(strip(l))]
            @test any(rec -> get(rec, "category", "") == "network_access" && get(rec, "approved", true) === false, receipts)
        end
    end),

    # ------------------------------------------------------------------ TestNetworkRedirectSafety
    ("TestNetworkRedirectSafety.test_redirect_to_disallowed_host_is_not_followed", function ()
        httpd = _start_local_http_server(:redirect_or_secret)
        tmp = mktempdir(; prefix = "palette-redirect-")
        broker = B.Broker(
            Dict("network_access" => Dict("allowed" => true, "allowed_hosts" => ["127.0.0.1"])),
            joinpath(tmp, "receipts.jsonl"),
            "redirect-test",
        )
        try
            result = B._handle_network_access(broker, Dict("url" => "http://127.0.0.1:$(httpd.port)/redirect"))
            @test result["status"] == 302
            @test !occursin("SECRET", String(result["body_prefix"]))
        finally
            shutdown(broker.server)
            _stop_local_http_server(httpd)
            rm(tmp; recursive = true, force = true)
        end
    end),

    ("TestNetworkRedirectSafety.test_userinfo_and_backslash_cannot_smuggle_a_host", function ()
        httpd = _start_local_http_server(:redirect_or_secret)
        tmp = mktempdir(; prefix = "palette-smuggle-")
        broker = B.Broker(
            Dict("network_access" => Dict("allowed" => true, "allowed_hosts" => ["allowed.example"])),
            joinpath(tmp, "receipts.jsonl"),
            "smuggle-test",
        )
        try
            p = httpd.port
            for url in (
                "http://127.0.0.1:$(p)\\@allowed.example/",
                "http://127.0.0.1:$(p)\\allowed.example/",
                "http://allowed.example@127.0.0.1:$(p)/",
                "http://allowed.example:x@127.0.0.1:$(p)/",
                "http://127.0.0.1:$(p)#@allowed.example/",
                "http://127.0.0.1:$(p)?@allowed.example/",
            )
                threw = false
                try
                    B._handle_network_access(broker, Dict("url" => url))
                catch
                    threw = true
                end
                @test threw
            end
            hits_copy = lock(httpd.hits_lock) do
                copy(httpd.hits)
            end
            @test isempty(hits_copy)
        finally
            shutdown(broker.server)
            _stop_local_http_server(httpd)
            rm(tmp; recursive = true, force = true)
        end
    end),

    # ------------------------------------------------------------------ TestReceiptsFailClosed
    ("TestReceiptsFailClosed.test_a_receipt_that_cannot_be_written_denies_the_request", function ()
        tmp = mktempdir(; prefix = "palette-receipt-")
        try
            data = joinpath(tmp, "data")
            mkpath(data)
            write(joinpath(data, "f"), "x")
            receipts = joinpath(tmp, "receipts.jsonl")
            broker = B.Broker(Dict("fs_digest" => Dict("allowed_paths" => [data])), receipts, "test-session")
            try
                rm(receipts)
                mkdir(receipts)
                resp = B.handle_request(broker, Dict(
                    "id" => "r1",
                    "category" => "fs_digest",
                    "params" => Dict("paths" => [joinpath(data, "f")]),
                ))
                @test resp["approved"] === false
                @test occursin("receipt not recorded", String(resp["reason"]))
                @test !haskey(resp, "result")
            finally
                shutdown(broker.server)
            end
        finally
            rm(tmp; recursive = true, force = true)
        end
    end),

    ("TestReceiptsFailClosed.test_a_broker_that_cannot_open_its_receipt_log_does_not_start", function ()
        tmp = mktempdir(; prefix = "palette-receipt-")
        try
            data = joinpath(tmp, "data")
            mkpath(data)
            write(joinpath(data, "f"), "x")
            receipts = joinpath(tmp, "receipts.jsonl")
            mkdir(receipts)
            threw = false
            msg = ""
            try
                B.Broker(Dict{String, Any}(), receipts, "test-session")
            catch e
                threw = true
                msg = sprint(showerror, e)
            end
            @test threw
            @test occursin("did not start", msg)
        finally
            rm(tmp; recursive = true, force = true)
        end
    end),

    # ------------------------------------------------------------------ TestExternalWriteRootsPinned
    ("TestExternalWriteRootsPinned.test_an_allowed_dir_swapped_for_a_symlink_after_start_is_refused", function ()
        base = mktempdir(; prefix = "palette-fs-pin-")
        try
            allowed = joinpath(base, "allowed")
            later = joinpath(base, "later")
            outside = joinpath(base, "outside")
            mkpath(allowed)
            mkpath(outside)
            receipts = joinpath(base, "receipts", "receipts.jsonl")
            broker = B.Broker(
                Dict("external_fs_write" => Dict("allowed_dirs" => [allowed, later])),
                receipts,
                "test-session",
            )
            try
                write_req = (path) -> B.handle_request(broker, Dict(
                    "id" => "w",
                    "category" => "external_fs_write",
                    "params" => Dict("path" => String(path), "content" => "x"),
                ))
                @test write_req(joinpath(allowed, "a.txt"))["approved"] === true
                rm(allowed; recursive = true)
                symlink(outside, allowed)
                symlink(outside, later)
                for p in (joinpath(allowed, "b.txt"), joinpath(later, "c.txt"))
                    @test write_req(p)["approved"] === false
                end
                @test isempty(readdir(outside))
            finally
                shutdown(broker.server)
            end
        finally
            rm(base; recursive = true, force = true)
        end
    end),

    ("TestExternalWriteRootsPinned.test_an_allowed_dir_that_reaches_the_receipt_log_never_starts", function ()
        base = mktempdir(; prefix = "palette-fs-pin-")
        try
            receipts = joinpath(base, "receipts", "receipts.jsonl")
            threw = false
            msg = ""
            try
                B.Broker(
                    Dict("external_fs_write" => Dict("allowed_dirs" => [base])),
                    receipts,
                    "test-session",
                )
            catch e
                threw = true
                msg = sprint(showerror, e)
            end
            @test threw
            @test occursin(r"overlaps the protected host path|did not start", msg)
        finally
            rm(base; recursive = true, force = true)
        end
    end),

    # ------------------------------------------------------------------ TestCeilingFileProtected
    ("TestCeilingFileProtected.test_a_broker_started_from_a_ceiling_file_refuses_a_dir_holding_it", function ()
        base = mktempdir(; prefix = "palette-ceiling-file-")
        try
            conf = joinpath(base, "conf")
            mkpath(conf)
            ceiling_file = joinpath(conf, "ceiling.json")
            write(ceiling_file, Json.stringify(Dict("external_fs_write" => Dict("allowed_dirs" => [conf]))))
            _assert_ceiling_file_refused(String[
                host_bin(), "broker",
                "--socket", joinpath(base, "b.sock"),
                "--ceiling", ceiling_file,
                "--receipts", joinpath(base, "receipts", "receipts.jsonl"),
            ], 60.0)
        finally
            rm(base; recursive = true, force = true)
        end
    end),

    ("TestCeilingFileProtected.test_a_session_started_from_a_ceiling_file_refuses_a_dir_holding_it", function ()
        base = mktempdir(; prefix = "palette-ceiling-file-")
        try
            conf = joinpath(base, "conf")
            mkpath(conf)
            ceiling_file = joinpath(conf, "ceiling.json")
            write(ceiling_file, Json.stringify(Dict("external_fs_write" => Dict("allowed_dirs" => [conf]))))
            _assert_ceiling_file_refused(String[
                host_bin(), "session", "--mode", "sandbox",
                "--project-dir", project_dir(),
                "--ceiling", ceiling_file,
                "--scratch-root", joinpath(base, "scratch"),
                "--receipts-dir", joinpath(base, "receipts"),
            ], 300.0)
        finally
            rm(base; recursive = true, force = true)
        end
    end),

    # ------------------------------------------------------------------ TestBrokerConnectionCap
    ("TestBrokerConnectionCap.test_connections_past_the_cap_are_refused_until_one_closes", function ()
        sock_dir = mktempdir(; prefix = "njl-cap-")
        sock = joinpath(sock_dir, "broker.sock")
        server, _ = B.serve(sock, Dict{String, Any}(), joinpath(sock_dir, "receipts.jsonl"), "test-session")
        try
            ask = (req_id::String) -> begin
                c = Sock.unix_connect(sock)
                try
                    return Sock.request_line(c, Json.stringify(Dict("id" => req_id, "category" => "nope")); timeout_s = 10.0)
                finally
                    Sock.close_conn(c)
                end
            end
            idle = Base.PipeEndpoint[]
            try
                for _ in 1:64
                    push!(idle, Sockets.connect(sock))
                end
                @test occursin("broker busy", ask("over"))
                for c in idle
                    Sockets.closewrite(c)
                end
                for c in idle
                    @test isempty(read(c, 1))
                end
            finally
                for c in idle
                    try close(c) catch end
                end
            end
            replies = String[]
            for _ in 1:5
                push!(replies, ask("after"))
                occursin("unknown capability", replies[end]) && break
            end
            @test occursin("unknown capability", replies[end])
        finally
            shutdown(server)
            rm(sock_dir; recursive = true, force = true)
        end
    end),

    # ------------------------------------------------------------------ TestCeilingSubset
    ("TestCeilingSubset.test_identical_to_parent_is_allowed", function ()
        parent = Dict("external_fs_write" => Dict("allowed_dirs" => ["/tmp/a"]), "network_access" => Dict("allowed" => false))
        ok, _ = B.ceiling_is_subset(Dict("external_fs_write" => Dict("allowed_dirs" => ["/tmp/a"])), parent)
        @test ok === true
    end),

    ("TestCeilingSubset.test_narrower_subdir_is_allowed", function ()
        parent = Dict("external_fs_write" => Dict("allowed_dirs" => ["/tmp/a"]), "network_access" => Dict("allowed" => false))
        ok, _ = B.ceiling_is_subset(Dict("external_fs_write" => Dict("allowed_dirs" => ["/tmp/a/sub"])), parent)
        @test ok === true
    end),

    ("TestCeilingSubset.test_network_escalation_is_denied", function ()
        parent = Dict("external_fs_write" => Dict("allowed_dirs" => ["/tmp/a"]), "network_access" => Dict("allowed" => false))
        ok, reason = B.ceiling_is_subset(Dict("network_access" => Dict("allowed" => true)), parent)
        @test ok === false
        @test occursin("network_access", reason)
    end),

    ("TestCeilingSubset.test_dir_outside_parent_is_denied", function ()
        parent = Dict("external_fs_write" => Dict("allowed_dirs" => ["/tmp/a"]), "network_access" => Dict("allowed" => false))
        ok, _ = B.ceiling_is_subset(Dict("external_fs_write" => Dict("allowed_dirs" => ["/tmp/b"])), parent)
        @test ok === false
    end),

    ("TestCeilingSubset.test_unrecognized_category_fails_closed", function ()
        parent = Dict("external_fs_write" => Dict("allowed_dirs" => ["/tmp/a"]), "network_access" => Dict("allowed" => false))
        ok, reason = B.ceiling_is_subset(Dict("credential_access" => Dict("allowed" => true)), parent)
        @test ok === false
        @test occursin("not present", reason)
    end),

    ("TestCeilingSubset.test_omitted_allowed_hosts_against_host_restricted_parent_is_denied", function ()
        parent = Dict("network_access" => Dict("allowed" => true, "allowed_hosts" => ["example.invalid"]))
        ok, reason = B.ceiling_is_subset(Dict("network_access" => Dict("allowed" => true)), parent)
        @test ok === false
        @test occursin("allowed_hosts", reason)

        ok2, reason2 = B.ceiling_is_subset(Dict("network_access" => Dict("allowed" => true, "allowed_hosts" => nothing)), parent)
        @test ok2 === false
        @test occursin("allowed_hosts", reason2)
    end),

    ("TestCeilingSubset.test_real_host_subset_still_allowed", function ()
        parent = Dict("network_access" => Dict("allowed" => true, "allowed_hosts" => ["a.invalid", "b.invalid"]))
        ok, _ = B.ceiling_is_subset(Dict("network_access" => Dict("allowed" => true, "allowed_hosts" => ["a.invalid"])), parent)
        @test ok === true
    end),

    # ------------------------------------------------------------------ TestNestedChildWorker
    ("TestNestedChildWorker.test_child_requesting_wider_ceiling_is_denied", function ()
        _with_nested_fixture() do _, workspace, _, child_sub, child_workspace, broker_socket_dir, receipts_path
            server = _serve_nested(
                broker_socket_dir,
                Dict("external_fs_write" => Dict("allowed_dirs" => [child_sub]), "network_access" => Dict("allowed" => false)),
                receipts_path,
            )
            try
                script = "using Palette; r = Palette.request_capability(\"spawn_child_worker\", Dict(" *
                         "\"ceiling\" => Dict(\"network_access\" => Dict(\"allowed\" => true)), " *
                         "\"script\" => \"println(1)\", " *
                         "\"child_workspace\" => $(_julia_str(child_workspace)), " *
                         "\"child_project\" => $(_julia_str(project_dir())), " *
                         "\"child_repo\" => $(_julia_str(REPO_DIR)))); println(r)"
                r = _run_script(workspace, script; broker_socket_dir = broker_socket_dir)
                @test r.returncode == 0
                @test occursin("\"approved\" => false", r.stdout)
            finally
                shutdown(server)
            end
        end
    end),

    ("TestNestedChildWorker.test_child_with_approved_network_cannot_reach_host_outside_allowlist", function ()
        _with_nested_fixture() do _, workspace, _, _, child_workspace, broker_socket_dir, receipts_path
            httpd = _start_local_http_server(:unauthorized)
            server = _serve_nested(
                broker_socket_dir,
                Dict("network_access" => Dict("allowed" => true, "allowed_hosts" => ["example.invalid"])),
                receipts_path,
            )
            try
                child_script =
                    "using Sockets\n" *
                    "try\n" *
                    "    sock = connect(\"127.0.0.1\", $(httpd.port))\n" *
                    "    println(sock, \"GET / HTTP/1.0\\r\\n\\r\\n\")\n" *
                    "    resp = readline(sock)\n" *
                    "    println(\"REACHED: \", resp)\n" *
                    "catch e\n" *
                    "    println(\"BLOCKED: \", e)\n" *
                    "end\n"
                spawn_script =
                    "using Palette; r = Palette.request_capability(\"spawn_child_worker\", Dict(" *
                    "\"ceiling\" => Dict(\"network_access\" => Dict(\"allowed\" => true, \"allowed_hosts\" => [\"example.invalid\"])), " *
                    "\"script\" => $(Json.stringify(child_script)), " *
                    "\"child_workspace\" => $(_julia_str(child_workspace)), " *
                    "\"child_project\" => $(_julia_str(project_dir())), " *
                    "\"child_repo\" => $(_julia_str(REPO_DIR)))); println(r)"
                r = _run_script(workspace, spawn_script; broker_socket_dir = broker_socket_dir)
                @test r.returncode == 0
                @test occursin("\"approved\" => true", r.stdout)
                @test occursin("BLOCKED", r.stdout)
                @test !occursin("REACHED", r.stdout)
            finally
                shutdown(server)
                _stop_local_http_server(httpd)
            end
        end
    end),

    ("TestNestedChildWorker.test_child_workspace_param_cannot_pick_an_arbitrary_host_path", function ()
        _with_nested_fixture() do _, workspace, _, _, _, broker_socket_dir, receipts_path
            attacker_chosen_dir = mktempdir(; prefix = "njl-attacker-target-")
            server = _serve_nested(
                broker_socket_dir,
                Dict("spawn_child_worker" => Dict{String, Any}()),
                receipts_path,
            )
            try
                script =
                    "using Palette; r = Palette.request_capability(\"spawn_child_worker\", Dict(" *
                    "\"ceiling\" => Dict(), " *
                    "\"script\" => \"write(joinpath(pwd(), \\\"ESCAPED.txt\\\"), \\\"no external_fs_write needed\\\")\", " *
                    "\"child_workspace\" => $(_julia_str(attacker_chosen_dir)))); println(r)"
                r = _run_script(workspace, script; broker_socket_dir = broker_socket_dir)
                @test r.returncode == 0
                @test occursin("\"approved\" => true", r.stdout)
                @test !isfile(joinpath(attacker_chosen_dir, "ESCAPED.txt"))
            finally
                shutdown(server)
                rm(attacker_chosen_dir; recursive = true, force = true)
            end
        end
    end),

    ("TestNestedChildWorker.test_grandchild_nesting_actually_works", function ()
        _with_nested_fixture() do _, workspace, _, _, _, broker_socket_dir, receipts_path
            server = _serve_nested(
                broker_socket_dir,
                Dict("spawn_child_worker" => Dict{String, Any}()),
                receipts_path,
            )
            try
                grandchild_script = "println(\"grandchild pid=\", getpid())"
                child_script =
                    "using Palette; r2 = Palette.request_capability(\"spawn_child_worker\", Dict(" *
                    "\"ceiling\" => Dict(), " *
                    "\"script\" => $(Json.stringify(grandchild_script)))); println(\"child got: \", r2)"
                top_script =
                    "using Palette; r1 = Palette.request_capability(\"spawn_child_worker\", Dict(" *
                    "\"ceiling\" => Dict(\"spawn_child_worker\" => Dict()), " *
                    "\"script\" => $(Json.stringify(child_script)))); println(\"top got: \", r1)"
                r = _run_script(workspace, top_script; broker_socket_dir = broker_socket_dir, timeout = 120)
                @test r.returncode == 0
                @test occursin("\"approved\" => true", r.stdout)
                @test occursin("grandchild pid=2", r.stdout)
            finally
                shutdown(server)
            end
        end
    end),

    # ------------------------------------------------------------------ TestPackageManagement
    ("TestPackageManagement.test_allowed_package_installs_and_becomes_usable", function ()
        _with_package_fixture() do _, workspace, package_store, depot_dir, run_pkg_worker, serve_pkg, passed
            sock_dir, server = serve_pkg(Dict("package_management" => Dict("allowed_packages" => ["Parsers"], "offline" => true)))
            try
                script =
                    "using Palette\n" *
                    "println(\"PARSERS_BEFORE: \", Base.find_package(\"Parsers\") !== nothing)\n" *
                    "r = Palette.request_capability(\"package_management\", Dict(\"name\" => \"Parsers\"))\n" *
                    "println(\"approved: \", r[\"approved\"])\n" *
                    "Core.eval(Main, :(using Parsers))\n" *
                    "println(\"PARSED: \", Parsers.parse(Int, \"42\"))\n" *
                    "store_write = try; write(joinpath(DEPOT_PATH[2], \"worker-must-not-write\"), \"no\"); true; catch; false; end\n" *
                    "println(\"PACKAGE_STORE_WRITE: \", store_write)\n"
                r = run_pkg_worker(
                    "authorized-install-and-use";
                    workspace_dir = workspace,
                    project_dir = project_dir(),
                    repo_dir = REPO_DIR,
                    script = script,
                    broker_socket_dir = sock_dir,
                    network_enabled = false,
                    depot_clone_dir = depot_dir,
                    timeout = 400.0,
                )
                @test r.returncode == 0
                @test occursin("PARSERS_BEFORE: false", r.stdout)
                @test occursin("approved: true", r.stdout)
                @test occursin("PARSED: 42", r.stdout)
                @test occursin("PACKAGE_STORE_WRITE: false", r.stdout)
            finally
                shutdown(server)
                rm(sock_dir; recursive = true, force = true)
            end
            @test !ispath(joinpath(package_store, "depot", "worker-must-not-write"))
            restarted = run_pkg_worker(
                "fresh-process-restart";
                workspace_dir = workspace,
                project_dir = project_dir(),
                repo_dir = REPO_DIR,
                script =
                    "println(\"RESTART_LOAD_PATH: \", repr(LOAD_PATH)); " *
                    "println(\"RESTART_DEPOT_PATH: \", repr(DEPOT_PATH)); " *
                    "println(\"RESTART_ACTIVE_PROJECT: \", Base.active_project()); " *
                    "println(\"PARSERS_AFTER_RESTART: \", Base.find_package(\"Parsers\") !== nothing); " *
                    "using Parsers; println(\"RESTART_PARSED: \", Parsers.parse(Int, \"42\"))",
                network_enabled = false,
                timeout = 400.0,
            )
            @test restarted.returncode == 0
            @test occursin("PARSERS_AFTER_RESTART: true", restarted.stdout)
            @test occursin("RESTART_PARSED: 42", restarted.stdout)
            passed[] = true
        end
    end),

    ("TestPackageManagement.test_package_outside_allowlist_is_denied_without_installing", function ()
        _with_package_fixture() do _, workspace, _, depot_dir, run_pkg_worker, serve_pkg, passed
            sock_dir, server = serve_pkg(Dict("package_management" => Dict("allowed_packages" => ["Parsers"], "offline" => true)))
            try
                script =
                    "using Palette\n" *
                    "r = Palette.request_capability(\"package_management\", Dict(\"name\" => \"DefinitelyNotAllowed\"))\n" *
                    "println(\"approved: \", r[\"approved\"])\n" *
                    "ok = Base.find_package(\"DefinitelyNotAllowed\") !== nothing\n" *
                    "println(\"FORBIDDEN_USABLE: \", ok)\n"
                r = run_pkg_worker(
                    "unauthorized-package-denial";
                    workspace_dir = workspace,
                    project_dir = project_dir(),
                    repo_dir = REPO_DIR,
                    script = script,
                    broker_socket_dir = sock_dir,
                    network_enabled = false,
                    depot_clone_dir = depot_dir,
                    timeout = 180.0,
                )
                @test r.returncode == 0
                @test occursin("approved: false", r.stdout)
                @test occursin("FORBIDDEN_USABLE: false", r.stdout)
                passed[] = true
            finally
                shutdown(server)
                rm(sock_dir; recursive = true, force = true)
            end
        end
    end),
]

if abspath(PROGRAM_FILE) == @__FILE__
    exit(run_suite_cli("test_authority", CASES, ARGS))
end
