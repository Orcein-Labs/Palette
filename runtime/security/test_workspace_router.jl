#!/usr/bin/env julia
# Integration proof for plugin-lab multi-workspace routing (ported from test_workspace_router.py).
#
# This is intentionally an adapter-level test: it exercises the real existing
# `palette-host mcp` child and therefore the real Rust Palette host.

using Test

include(joinpath(@__DIR__, "security_harness.jl"))
using .SecurityHarness
using .SecurityHarness.HostAdapter: host_bin

const HOST = normpath(abspath(host_bin()))
const SIGSTOP_NUM = 19
const SIGCONT_NUM = 18

mutable struct RouterFixture
    tmp::String
    workspace::String
    env::Dict{String, String}
    proc::Union{Proc.ProcHandle, Nothing}
end

function start_router!(fx::RouterFixture)
    fx.proc = Proc.spawn(Cmd(String[HOST, "mcp"]); env = fx.env, replace_env = true)
    return fx.proc
end

function stop_router!(proc::Proc.ProcHandle)
    try
        Proc.close_stdin(proc)
    catch
    end
    return Proc.wait_exit(proc; timeout_s = 60)
end

function close_router!(fx::RouterFixture)
    if fx.proc !== nothing
        try
            stop_router!(fx.proc)
        catch
        end
        fx.proc = nothing
    end
    if isdir(fx.tmp)
        rm(fx.tmp; recursive = true, force = true)
    end
    return nothing
end

function diagnostics(fx::RouterFixture)::String
    fx.proc === nothing && return ""
    s = Proc.stderr_text(fx.proc)
    return length(s) <= 12000 ? s : last(s, 12000)
end

function with_router(f::Function)
    @test isfile(HOST)
    isfile(HOST) || error("Build release palette-host before running integration tests")

    tmp = mktempdir(; prefix = "palette-workspace-router-")
    workspace = joinpath(tmp, "project")
    package_store = joinpath(tmp, "package-store")
    runtime_root = joinpath(tmp, "runtime-capabilities")

    env = Dict{String, String}(String(k) => String(v) for (k, v) in ENV)
    env["PALETTE_REPO"] = REPO_DIR
    env["PALETTE_HOST"] = HOST
    env["OPERATOR_WORKSPACE"] = workspace
    env["PALETTE_STATE_DIR"] = joinpath(tmp, "legacy-state")
    env["PALETTE_WORKSPACE_STATE_ROOT"] = joinpath(tmp, "registry")
    env["PALETTE_SCRATCH_ROOT"] = joinpath(tmp, "scratch")
    env["PALETTE_PACKAGE_DEPOT"] = package_store
    env["PALETTE_RUNTIME_ROOT"] = runtime_root
    env["PALETTE_PROJECT_ROOTS"] = "{}"
    env["PALETTE_PATCH_ROOTS"] = "{}"
    env["PALETTE_READ_ROOTS"] = ""
    # Never the user's own shop.
    env["PALETTE_TEAMLAB_DIR"] = joinpath(tmp, "teamlab")
    for key in ("PALETTE_CAPABILITY_CEILING", "PALETTE_HOST_COMMANDS", "PALETTE_REPAIR_CONFIG",
                "PALETTE_TASK_TOOLS", "PALETTE_TASK_ENV")
        delete!(env, key)
    end

    fx = RouterFixture(tmp, workspace, env, nothing)
    try
        mkpath(workspace)
        mkpath(package_store)
        mkpath(runtime_root)
        start_router!(fx)
        return f(fx)
    finally
        close_router!(fx)
    end
end

function router_call(fx::RouterFixture, name::AbstractString, arguments::AbstractDict; error::Bool = false)
    request = Dict{String, Any}(
        "jsonrpc" => "2.0",
        "id" => "test",
        "method" => "tools/call",
        "params" => Dict{String, Any}("name" => String(name), "arguments" => arguments),
    )
    Proc.write_line(fx.proc, Json.stringify(request))
    raw = try
        Proc.read_line(fx.proc; timeout_s = 240)
    catch e
        if e isa Proc.ProcTimeoutError
            Base.error("MCP reply deadline exceeded\n" * diagnostics(fx))
        end
        rethrow()
    end
    (raw === nothing || isempty(raw)) && Base.error("Router exited without reply\n" * diagnostics(fx))
    frame = Json.parse(raw)
    @test haskey(frame, "result")
    reply = frame["result"]
    is_err = Bool(get(reply, "isError", false))
    @test is_err == error
    return Json.parse(String(reply["content"][1]["text"]))
end

function start_without_prepare!(fx::RouterFixture; workspace_id = nothing, context_id = nothing)
    arguments = Dict{String, Any}("action" => "restart", "prepare" => false)
    if workspace_id !== nothing && !isempty(workspace_id)
        arguments["workspace_id"] = workspace_id
    end
    if context_id !== nothing && !isempty(context_id)
        arguments["context_id"] = context_id
    end
    return router_call(fx, "palette_control", arguments)
end

const CASES = Tuple{String, Function}[
    ("WorkspaceRouterIntegration.test_list_says_when_other_contexts_own_thread_workspaces", () -> with_router() do fx
            router_call(fx, "palette_workspace", Dict("action" => "create", "workspace_id" => "hidden-a", "scope" => "thread", "context_id" => "ctx-hidden-a"))
            listing = router_call(fx, "palette_workspace", Dict("action" => "list"))
            @test !("hidden-a" in [w["workspace_id"] for w in listing["workspaces"]])
            @test listing["other_thread_workspaces"] == 1
            @test occursin("context_id", String(listing["note"]))
            own = router_call(fx, "palette_workspace", Dict("action" => "list", "context_id" => "ctx-hidden-a"))
            @test "hidden-a" in [w["workspace_id"] for w in own["workspaces"]]
            @test !haskey(own, "other_thread_workspaces")
    end),

    ("WorkspaceRouterIntegration.test_startup_failure_keeps_its_cause_through_router", () -> with_router() do fx
            stop_router!(fx.proc)
            fx.env["PALETTE_HOST"] = joinpath(fx.tmp, "missing-host")
            start_router!(fx)
            result = router_call(fx, "palette", Dict("context_id" => "failed-startup", "code" => "1"); error = true)
            @test occursin("FileNotFoundError", String(result["error"]))
            @test !isempty(String(result["workspace_id"]))
    end),

    ("WorkspaceRouterIntegration.test_D01_overlapping_workspace_is_rejected_before_tools", () -> with_router() do fx
            alias = joinpath(fx.tmp, "source-alias")
            symlink(REPO_DIR, alias)
            tools_list_req = Json.stringify(Dict("jsonrpc" => "2.0", "id" => 1, "method" => "tools/list")) * "\n"
            for ws in (
                REPO_DIR,
                dirname(REPO_DIR),
                alias,
                fx.tmp,
                joinpath(fx.tmp, "registry"),
                joinpath(fx.tmp, "registry", "child"),
                joinpath(fx.tmp, "legacy-state"),
                joinpath(fx.tmp, "legacy-state.receipts"),
            )
                env = copy(fx.env)
                env["OPERATOR_WORKSPACE"] = ws
                result = Proc.run_capture(Cmd(String[HOST, "mcp"]); timeout_s = 60, env = env, replace_env = true, stdin_data = tools_list_req)
                @test result.outcome === :exited && result.exitcode != 0
                @test occursin("overlap", result.stderr)
            end
    end),

    ("WorkspaceRouterIntegration.test_D02_missing_default_workspace_is_created_at_start", () -> with_router() do fx
            workspace = joinpath(fx.tmp, "not-yet", "workspace")
            env = copy(fx.env)
            env["OPERATOR_WORKSPACE"] = workspace
            tools_list_req = Json.stringify(Dict("jsonrpc" => "2.0", "id" => 1, "method" => "tools/list")) * "\n"
            result = Proc.run_capture(Cmd(String[HOST, "mcp"]); timeout_s = 60, env = env, replace_env = true, stdin_data = tools_list_req)
            @test result.outcome === :exited && result.exitcode == 0
            @test isdir(workspace)
    end),

    ("WorkspaceRouterIntegration.test_D03_registry_cannot_redirect_a_worker_mount", () -> with_router() do fx
            router_call(fx, "palette_workspace", Dict("action" => "create", "workspace_id" => "registry-check", "scope" => "open"))
            path = joinpath(fx.env["PALETTE_WORKSPACE_STATE_ROOT"], "registry.json")
            registry = Json.parse(read(path, String))
            delete!(registry["workspaces"]["registry-check"], "project_root_id")
            write(path, Json.stringify(registry))
            @test router_call(fx, "palette", Dict("workspace_id" => "registry-check", "code" => "pwd()"))["data"] == fx.workspace
            registry = Json.parse(read(path, String))
            registry["workspaces"]["registry-check"]["workspace_dir"] = fx.tmp
            write(path, Json.stringify(registry))
            result = router_call(fx, "palette", Dict("workspace_id" => "registry-check", "code" => "1"); error = true)
            @test occursin("registry paths", String(result["error"]))
    end),

    ("WorkspaceRouterIntegration.test_D04_project_root_allowlist_rejects_protected_paths", () -> with_router() do fx
            alias = joinpath(fx.tmp, "runtime-alias")
            symlink(REPO_DIR, alias)
            tools_list_req = Json.stringify(Dict("jsonrpc" => "2.0", "id" => 1, "method" => "tools/list")) * "\n"
            for path in (REPO_DIR, alias, fx.workspace, joinpath(homedir(), ".julia"))
                env = copy(fx.env)
                env["PALETTE_PROJECT_ROOTS"] = Json.stringify(Dict("unsafe" => path))
                result = Proc.run_capture(Cmd(String[HOST, "mcp"]); timeout_s = 60, env = env, replace_env = true, stdin_data = tools_list_req)
                @test result.outcome === :exited && result.exitcode != 0
                @test occursin("overlap", result.stderr)
                @test occursin("PALETTE_READ_ROOTS", result.stderr)
            end
    end),

    ("WorkspaceRouterIntegration.test_C04_configured_project_roots_share_files_and_isolate_worlds", () -> with_router() do fx
            shadow = joinpath(fx.tmp, "shadow-project")
            mkpath(shadow)
            stop_router!(fx.proc)
            fx.env["PALETTE_PROJECT_ROOTS"] = Json.stringify(Dict("shadow" => shadow))
            start_router!(fx)

            create_ws = (ws_id, scope, ctx_id = nothing) -> begin
                args = Dict{String, Any}("action" => "create", "workspace_id" => ws_id, "scope" => scope, "project_root_id" => "shadow")
                ctx_id !== nothing && (args["context_id"] = ctx_id)
                return router_call(fx, "palette_workspace", args)
            end

            palette_eval = (ws_id, ctx_id, code) ->
                router_call(fx, "palette", Dict("workspace_id" => ws_id, "context_id" => ctx_id, "code" => code))

            listing = router_call(fx, "palette_workspace", Dict("action" => "list"))
            @test Dict{String, Any}("project_root_id" => "shadow", "workspace_dir" => shadow) in listing["available_project_roots"]
            first_ws = create_ws("shadow-a", "thread", "ctx-shadow-a")
            @test first_ws["workspace_dir"] == shadow
            @test first_ws["project_root_id"] == "shadow"
            start_without_prepare!(fx; workspace_id = "shadow-a", context_id = "ctx-shadow-a")
            @test palette_eval("shadow-a", "ctx-shadow-a", "write(\"shared.txt\", \"from-a\"); shadow_value=73; pwd()")["data"] == shadow
            @test read(joinpath(shadow, "shared.txt"), String) == "from-a"

            create_ws("shadow-b", "thread", "ctx-shadow-b")
            start_without_prepare!(fx; workspace_id = "shadow-b", context_id = "ctx-shadow-b")
            @test palette_eval("shadow-b", "ctx-shadow-b", "isdefined(@__MODULE__, :shadow_value)")["data"] === false
            @test palette_eval("shadow-b", "ctx-shadow-b", "read(\"shared.txt\", String)")["data"] == "from-a"

            create_ws("shadow-project", "project", "ctx-project-a")
            start_without_prepare!(fx; workspace_id = "shadow-project", context_id = "ctx-project-a")
            router_call(fx, "palette_workspace", Dict(
                "action" => "attach", "workspace_id" => "shadow-project", "context_id" => "ctx-project-b",
            ))
            palette_eval("shadow-project", "ctx-project-a", "project_value=19")
            @test palette_eval("shadow-project", "ctx-project-b", "project_value")["data"] == 19

            start_without_prepare!(fx)
            default_res = router_call(fx, "palette", Dict("code" => "pwd()"))
            @test default_res["data"] == fx.workspace
            @test default_res["legacy_shared"] === true
            @test router_call(fx, "palette", Dict("code" => "1 + 1", "timeout_s" => 5))["data"] == 2
            short = router_call(fx, "palette", Dict("code" => "sleep(10); 1", "timeout_s" => 1); error = true)
            @test short["interrupted"] === true
            @test occursin("exceeded its 1.0s limit", String(short["error"]))
            @test router_call(fx, "palette", Dict("code" => "1 + 2"))["data"] == 3
            last_refused = Dict{String, Any}()
            for bad in Any[0, -1, 1e6, true, "5"]
                last_refused = router_call(fx, "palette", Dict{String, Any}("code" => "1", "timeout_s" => bad); error = true)
                @test occursin("Invalid timeout_s", String(last_refused["error"]))
            end
            @test occursin("must be a number in (0, ", String(last_refused["error"]))
            for bad in Any[0, 1.5, true, "5"]
                refused = router_call(fx, "palette_control", Dict{String, Any}("action" => "receipts", "limit" => bad); error = true)
                @test occursin("Invalid limit", String(refused["error"]))
            end
            unknown = router_call(fx, "palette_workspace", Dict(
                "action" => "create", "workspace_id" => "unknown-root", "scope" => "open", "project_root_id" => "/tmp",
            ); error = true)
            @test occursin("Unknown project_root_id", String(unknown["error"]))
            raw_path = router_call(fx, "palette_workspace", Dict(
                "action" => "create", "workspace_id" => "raw-path", "scope" => "open", "project_dir" => shadow,
            ); error = true)
            @test occursin("project_dir must be a directory containing Project.toml", String(raw_path["error"]))
    end),

    ("WorkspaceRouterIntegration.test_portable_and_compatibility_installation", () -> with_router() do fx
            for fmt in ("portable", "codex")
                plugin = joinpath(fx.tmp, fmt)
                command = Cmd(String[
                    HOST, "install-plugin", "--format", fmt,
                    "--plugin-dir", plugin, "--workspace-dir", fx.workspace,
                    "--bin-dir", joinpath(fx.tmp, "bin"),
                ])
                install_env = Dict{String, String}("XDG_RUNTIME_DIR" => joinpath(fx.tmp, "runtime"))
                Proc.check(Proc.run_capture(command; env = install_env))
                config_path = joinpath(plugin, fmt == "portable" ? "mcp.json" : ".mcp.json")
                config = Json.parse(read(config_path, String))
                config["mcpServers"]["palette"]["env"]["INSTALL_TEST_PRESERVED"] = "yes"
                config["INSTALL_TEST_ROOT_PRESERVED"] = "yes"
                write(config_path, Json.stringify(config))
                Proc.check(Proc.run_capture(command; env = install_env))
                reloaded = Json.parse(read(config_path, String))
                entry = reloaded["mcpServers"]["palette"]
                @test entry["env"]["INSTALL_TEST_PRESERVED"] == "yes"
                @test reloaded["INSTALL_TEST_ROOT_PRESERVED"] == "yes"
                @test normpath(abspath(String(entry["command"]))) == HOST
                @test entry["args"] == Any["mcp", "connect"]
                @test entry["env"]["PALETTE_SERVICE"] == "palette.service"
                @test haskey(entry["env"], "PALETTE_SOCKET")
            end
            wrapper = joinpath(fx.tmp, "bin", "palette-mcp")
            @test occursin("exec $(HOST) mcp connect", read(wrapper, String))
    end),

    ("WorkspaceRouterIntegration.test_thread_project_open_and_revival", () -> with_router() do fx
            # Thread A and B are truly separate worlds.
            a = router_call(fx, "palette_workspace", Dict(
                "action" => "create",
                "workspace_id" => "thread-a",
                "scope" => "thread",
                "context_id" => "ctx-a",
            ))
            @test a["active_for_context"] === true
            router_call(fx, "palette", Dict("context_id" => "ctx-a", "code" => "x=1"))
            @test router_call(fx, "palette", Dict("context_id" => "ctx-a", "code" => "x"))["data"] == 1

            router_call(fx, "palette_workspace", Dict(
                "action" => "create",
                "workspace_id" => "thread-b",
                "scope" => "thread",
                "context_id" => "ctx-b",
            ))
            @test router_call(fx, "palette", Dict("context_id" => "ctx-b", "code" => "isdefined(@__MODULE__, :x)"))["data"] === false
            router_call(fx, "palette", Dict("context_id" => "ctx-b", "code" => "x=2"))
            @test router_call(fx, "palette", Dict("context_id" => "ctx-a", "code" => "x"))["data"] == 1

            # Thread scope fails closed for the wrong context.
            denied = router_call(fx, "palette", Dict(
                "workspace_id" => "thread-a",
                "context_id" => "ctx-b",
                "code" => "x",
            ); error = true)
            @test occursin("PermissionError", String(denied["error"]))

            # Project scope intentionally shares a world across contexts.
            router_call(fx, "palette_workspace", Dict(
                "action" => "create",
                "workspace_id" => "project-shared",
                "scope" => "project",
                "context_id" => "ctx-a",
            ))
            router_call(fx, "palette_workspace", Dict(
                "action" => "attach",
                "workspace_id" => "project-shared",
                "context_id" => "ctx-b",
            ))
            router_call(fx, "palette", Dict(
                "workspace_id" => "project-shared",
                "context_id" => "ctx-a",
                "code" => "p=7",
            ))
            @test router_call(fx, "palette", Dict(
                "workspace_id" => "project-shared",
                "context_id" => "ctx-b",
                "code" => "p",
            ))["data"] == 7

            # Open scope is deliberately attachable by either context.
            router_call(fx, "palette_workspace", Dict(
                "action" => "create",
                "workspace_id" => "open-lab",
                "scope" => "open",
                "context_id" => "ctx-a",
            ))
            router_call(fx, "palette_workspace", Dict(
                "action" => "attach",
                "workspace_id" => "open-lab",
                "context_id" => "ctx-b",
            ))
            router_call(fx, "palette", Dict(
                "workspace_id" => "open-lab",
                "context_id" => "ctx-a",
                "code" => "o=11",
            ))
            @test router_call(fx, "palette", Dict(
                "workspace_id" => "open-lab",
                "context_id" => "ctx-b",
                "code" => "o",
            ))["data"] == 11

            # Closing only parks the process; explicit routing must select that world.
            closed = router_call(fx, "palette_workspace", Dict(
                "action" => "close",
                "workspace_id" => "thread-a",
                "context_id" => "ctx-a",
            ))
            @test closed["state_retained"] === true
            @test router_call(fx, "palette", Dict("workspace_id" => "thread-a", "context_id" => "ctx-a", "code" => "x"))["data"] == 1

            # Routed restart must not restart another world.
            epoch_b = router_call(fx, "palette", Dict("workspace_id" => "thread-b", "context_id" => "ctx-b", "code" => "x"))["epoch"]
            router_call(fx, "palette_control", Dict("action" => "restart", "workspace_id" => "thread-a", "context_id" => "ctx-a"))
            @test router_call(fx, "palette", Dict("workspace_id" => "thread-a", "context_id" => "ctx-a", "code" => "x"))["data"] == 1
            @test router_call(fx, "palette", Dict("workspace_id" => "thread-b", "context_id" => "ctx-b", "code" => "x"))["epoch"] == epoch_b
            scratch_a = router_call(fx, "palette", Dict("workspace_id" => "thread-a", "context_id" => "ctx-a", "code" => "pwd()", "ephemeral" => true))["data"]
            scratch_b = router_call(fx, "palette", Dict("workspace_id" => "thread-b", "context_id" => "ctx-b", "code" => "pwd()", "ephemeral" => true))["data"]
            @test scratch_a != scratch_b
            router_call(fx, "palette_workspace", Dict("action" => "close", "workspace_id" => "thread-b", "context_id" => "ctx-b"))
            legacy = router_call(fx, "palette", Dict("code" => "legacy_value=31"))
            @test legacy["legacy_shared"] === true
            @test legacy["workspace_id"] == "default"
            @test router_call(fx, "palette_control", Dict("action" => "status"))["state_dir"] == fx.env["PALETTE_STATE_DIR"]
            router_call(fx, "palette_workspace", Dict("action" => "attach", "workspace_id" => "thread-a", "context_id" => "ctx-a"))
            r_exit = stop_router!(fx.proc)
            @test r_exit.outcome === :exited && r_exit.exitcode == 0
            start_router!(fx)
            @test router_call(fx, "palette", Dict("context_id" => "ctx-a", "code" => "x"))["data"] == 1
            @test router_call(fx, "palette", Dict("code" => "legacy_value"))["data"] == 31
    end),

    ("WorkspaceRouterIntegration.test_two_routers_cannot_own_one_world", () -> with_router() do fx
            router_call(fx, "palette_workspace", Dict("action" => "create", "workspace_id" => "shared", "scope" => "project", "context_id" => "a"))
            router_call(fx, "palette", Dict("context_id" => "a", "code" => "shared_value=77"))
            first_proc = fx.proc
            start_router!(fx)
            second_proc = fx.proc
            try
                denied = router_call(fx, "palette", Dict("workspace_id" => "shared", "context_id" => "b", "code" => "shared_value"); error = true)
                @test occursin("already owned", String(denied["error"]))
                fx.proc = first_proc
                router_call(fx, "palette_workspace", Dict("action" => "close", "workspace_id" => "shared", "context_id" => "a"))
                fx.proc = second_proc
                @test router_call(fx, "palette", Dict("workspace_id" => "shared", "context_id" => "b", "code" => "shared_value"))["data"] == 77
                # A different canonical project must fail the project scope check.
                router_call(fx, "palette_workspace", Dict("action" => "close", "workspace_id" => "shared", "context_id" => "b"))
                stop_router!(second_proc)
                other = joinpath(fx.tmp, "other-project")
                mkpath(other)
                fx.env["OPERATOR_WORKSPACE"] = other
                start_router!(fx)
                denied = router_call(fx, "palette_workspace", Dict("action" => "attach", "workspace_id" => "shared", "context_id" => "a"); error = true)
                @test occursin("PermissionError", String(denied["error"]))
            finally
                stop_router!(first_proc)
                Proc.poll(second_proc) === nothing && stop_router!(second_proc)
            end
    end),

    ("WorkspaceRouterIntegration.test_patch_approval_uses_mcp_client_response", () -> with_router() do fx
            # Real server/client elicitation, not a model-supplied approve argument.
            target = joinpath(fx.tmp, "target")
            mkpath(target)
            stop_router!(fx.proc)
            fx.env["PALETTE_PATCH_ROOTS"] = Json.stringify(Dict("test" => target))
            start_router!(fx)

            exchange = (value) -> begin
                Proc.write_line(fx.proc, Json.stringify(value))
                line = Proc.read_line(fx.proc; timeout_s = 30)
                @test line !== nothing
                return Json.parse(line)
            end

            response = exchange(Dict(
                "jsonrpc" => "2.0", "id" => 1, "method" => "initialize",
                "params" => Dict("capabilities" => Dict("elicitation" => Dict("form" => Dict{String, Any}()))),
            ))
            @test haskey(response, "result")
            prepared = router_call(fx, "palette_patch", Dict(
                "action" => "prepare", "target" => "test",
                "changes" => Any[Dict{String, Any}("path" => "new.txt", "before_sha256" => nothing, "content" => "approved content\n")],
            ))
            prompt = exchange(Dict(
                "jsonrpc" => "2.0", "id" => 2, "method" => "tools/call",
                "params" => Dict("name" => "palette_patch", "arguments" => Dict("action" => "apply", "request_id" => prepared["request_id"])),
            ))
            @test prompt["method"] == "elicitation/create"
            result = exchange(Dict(
                "jsonrpc" => "2.0", "id" => prompt["id"],
                "result" => Dict("action" => "accept", "content" => Dict("confirm" => true)),
            ))
            receipt = Json.parse(String(result["result"]["content"][1]["text"]))
            @test receipt["status"] == "applied"
            @test receipt["granted_by"] == "mcp_client_confirmed_user"
            @test read(joinpath(target, "new.txt"), String) == "approved content\n"
    end),

    ("WorkspaceRouterIntegration.test_C02_runtime_discovery_invoke_refresh_and_frozen_ceiling", () -> with_router() do fx
            runtime_root = joinpath(fx.tmp, "runtime-capabilities")
            ceiling_path = joinpath(fx.tmp, "ceiling.json")
            mkpath(runtime_root)
            ceiling = Dict{String, Any}(
                "host_request" => Dict{String, Any}("allowed_types" => ["palette.runtime"]),
                "package_management" => Dict{String, Any}("allowed_packages" => ["Parsers"], "offline" => true),
                "network_access" => Dict{String, Any}("allowed" => false, "allowed_hosts" => String[]),
            )
            write(ceiling_path, Json.stringify(ceiling))

            install_cap = (identifier, version, source; dependencies = String[], requires = String[]) -> begin
                target = joinpath(runtime_root, identifier)
                mkpath(target)
                write(joinpath(target, "main.jl"), source)
                write(joinpath(target, "capability.json"), Json.stringify(Dict(
                    "id" => identifier, "version" => version, "source" => "main.jl", "entrypoint" => "runtime_capability",
                    "dependencies" => dependencies, "requires" => requires, "description" => identifier,
                )))
            end

            install_cap("echo", "1.0", "function runtime_capability(args); get(args, \"n\", 0) + 2; end\n"; dependencies = String[])
            install_cap("network-tool", "1.0", "function runtime_capability(args); :unused; end\n"; requires = ["network_access"])
            install_cap("needs-package", "1.0", "function runtime_capability(args); :unused; end\n";
                        dependencies = ["PaletteMissingDependencyForRuntimeTest"])

            stop_router!(fx.proc)
            fx.env["PALETTE_RUNTIME_ROOT"] = runtime_root
            fx.env["PALETTE_CAPABILITY_CEILING"] = ceiling_path
            fx.env["PALETTE_PACKAGE_DEPOT"] = joinpath(fx.tmp, "package-store")
            start_router!(fx)

            schemas = () -> begin
                request = Dict("jsonrpc" => "2.0", "id" => "schemas", "method" => "tools/list")
                Proc.write_line(fx.proc, Json.stringify(request))
                line = Proc.read_line(fx.proc; timeout_s = 30)
                @test line !== nothing
                frame = Json.parse(line)
                return Dict{String, Any}(String(tool["name"]) => tool["inputSchema"] for tool in frame["result"]["tools"])
            end

            before = schemas()
            @test Set(keys(before)) == Set(["palette", "palette_control", "palette_workspace", "palette_patch"])
            found = router_call(fx, "palette", Dict("code" => "Palette.runtime(\"discover\")"))["data"]
            echo = first(item for item in found["available_capabilities"] if item["id"] == "echo")
            @test echo["state"] == "active"
            @test "PaletteMissingDependencyForRuntimeTest" in found["missing_dependencies"]
            @test "network-tool" in found["unauthorized_capabilities"]
            first_generation = found["capability_generation"]
            @test router_call(fx, "palette", Dict("code" => "Base.find_package(\"Parsers\") !== nothing"))["data"] === false
            @test found["authorized_ceiling"]["network_access"]["allowed"] === false
            initial = router_call(fx, "palette", Dict("code" => "Palette.runtime(\"invoke\", Dict(\"id\"=>\"echo\", \"arguments\"=>Dict(\"n\"=>5)))"))
            @test initial["data"]["result"] == 7
            denied = router_call(fx, "palette", Dict("code" => "Palette.runtime(\"invoke\", Dict(\"id\"=>\"network-tool\"))"); error = true)
            @test occursin("outside the operator ceiling", String(denied["error"]))

            install_cap("echo", "2.0", "function runtime_capability(args); get(args, \"n\", 0) + 20; end\n"; dependencies = String[])
            install_cap("new-cap", "1.0", "using Parsers; function runtime_capability(args); Parsers.parse(Int, get(args, \"text\", \"42\")); end\n";
                        dependencies = ["Parsers"])
            ceiling["network_access"] = Dict{String, Any}("allowed" => true, "allowed_hosts" => ["example.invalid"])
            write(ceiling_path, Json.stringify(ceiling))
            available = router_call(fx, "palette", Dict("code" => "Palette.runtime(\"discover\")"))["data"]
            updated = first(item for item in available["available_capabilities"] if item["id"] == "echo")
            @test updated["state"] == "available_update"
            @test first(item for item in available["available_capabilities"] if item["id"] == "new-cap")["state"] == "available"
            @test available["available_generation"] != first_generation
            @test available["authorized_ceiling"]["network_access"]["allowed"] === false
            @test "network-tool" in available["unauthorized_capabilities"]
            still_old = router_call(fx, "palette", Dict("code" => "Palette.runtime(\"invoke\", Dict(\"id\"=>\"echo\", \"arguments\"=>Dict(\"n\"=>5)))"))
            @test still_old["data"]["result"] == 7

            refreshed = router_call(fx, "palette", Dict(
                "code" => "keep_me=44; requested=Palette.runtime(\"refresh\"); " *
                          "view=Palette.runtime(\"discover\"); (requested[\"deferred\"], view[\"capability_generation\"], view[\"available_generation\"])",
            ))
            observation = refreshed["runtime_refresh"]
            @test observation["success"] === true
            @test observation["epoch"] != observation["previous_epoch"]
            @test observation["snapshot"]["covers_completed_turn"] === true
            @test observation["revival"]["saved_call"] >= refreshed["call"]
            @test refreshed["data"][1] === true
            @test refreshed["data"][2] == first_generation
            @test refreshed["data"][3] != first_generation
            @test router_call(fx, "palette", Dict("code" => "keep_me"))["data"] == 44
            changed = router_call(fx, "palette", Dict("code" => "Palette.runtime(\"invoke\", Dict(\"id\"=>\"echo\", \"arguments\"=>Dict(\"n\"=>5)))"))
            @test changed["data"]["result"] == 25
            missing_dep = router_call(fx, "palette", Dict("code" => "Palette.runtime(\"invoke\", Dict(\"id\"=>\"new-cap\"))"); error = true)
            @test occursin("missing Julia dependencies", String(missing_dep["error"]))
            installed = router_call(fx, "palette", Dict("code" => "package_receipt=Api.request_capability(\"package_management\", Dict(\"name\"=>\"Parsers\")); package_receipt"))
            @test installed["data"]["approved"] === true
            new_cap = router_call(fx, "palette", Dict("code" => "Palette.runtime(\"invoke\", Dict(\"id\"=>\"new-cap\"))"))
            @test new_cap["data"]["result"] == 42
            denied_package = router_call(fx, "palette", Dict("code" => "Api.request_capability(\"package_management\", Dict(\"name\"=>\"DefinitelyNotAllowed\"))"))
            @test denied_package["data"]["approved"] === false
            @test occursin("allow", lowercase(String(denied_package["data"]["reason"])))
            receipt_file = joinpath(fx.env["PALETTE_STATE_DIR"] * ".receipts", "receipts.jsonl")
            receipts = [Json.parse(line) for line in eachline(receipt_file) if !isempty(strip(line))]
            package_receipts = [item for item in receipts if get(item, "category", nothing) == "package_management"]
            @test any(item -> item["approved"] === true && item["params"]["name"] == "Parsers", package_receipts)
            @test any(item -> item["approved"] === false && item["params"]["name"] == "DefinitelyNotAllowed", package_receipts)
            prior_epoch = observation["epoch"]
            restarted = router_call(fx, "palette_control", Dict("action" => "restart", "restore" => true))
            @test restarted["session"]["epoch"] != prior_epoch
            continued = router_call(fx, "palette", Dict("code" => "keep_me + Palette.runtime(\"invoke\", Dict(\"id\"=>\"new-cap\"))[\"result\"]"))
            @test continued["data"] == 86
            persisted_receipts = [Json.parse(line) for line in eachline(receipt_file) if !isempty(strip(line))]
            @test issubset(
                Set(item["receipt_id"] for item in package_receipts),
                Set(item["receipt_id"] for item in persisted_receipts),
            )
            installed_discovery = router_call(fx, "palette", Dict("code" => "Palette.runtime(\"discover\")"))["data"]
            @test !("Parsers" in installed_discovery["missing_dependencies"])
            still_denied = router_call(fx, "palette", Dict("code" => "Palette.runtime(\"invoke\", Dict(\"id\"=>\"network-tool\"))"); error = true)
            @test occursin("outside the operator ceiling", String(still_denied["error"]))
            after = schemas()
            @test after == before
    end),

    ("WorkspaceRouterIntegration.test_C05_teamlab_runs_in_the_sandbox_as_the_named_client", () -> with_router() do fx
            runtime_root = joinpath(fx.tmp, "runtime-capabilities")
            cp(joinpath(REPO_DIR, "runtime", "integrations", "teamlab"), joinpath(runtime_root, "teamlab"))
            ceiling_path = joinpath(fx.tmp, "ceiling.json")
            write(ceiling_path, Json.stringify(Dict("host_request" => Dict("allowed_types" => ["palette.runtime"]))))
            stop_router!(fx.proc)
            fx.env["PALETTE_CAPABILITY_CEILING"] = ceiling_path
            fx.env["PALETTE_MODE"] = "sandbox"
            start_router!(fx)
            Proc.write_line(fx.proc, Json.stringify(Dict(
                "jsonrpc" => "2.0", "id" => 1, "method" => "initialize",
                "params" => Dict("clientInfo" => Dict("name" => "claude-code")),
            )))
            init_line = Proc.read_line(fx.proc; timeout_s = 30)
            @test init_line !== nothing && haskey(Json.parse(init_line), "result")

            tl = "tl(args...) = Palette.runtime(\"invoke\", Dict(\"id\"=>\"teamlab\", \"arguments\"=>Dict{String,Any}(args...)))[\"result\"]\n"
            found = router_call(fx, "palette", Dict("code" => tl * "Palette.runtime(\"discover\")"))["data"]
            @test "teamlab" in found["authorized_capabilities"]
            @test found["authorized_ceiling"]["teamlab"] == Dict{String, Any}("enabled" => true)
            # The test runs in a second Julia inside the sandbox.
            # The first invoke defines the capability's module; reading its
            # entrypoint must not trip Julia 1.12's world-age warning.
            reply = router_call(fx, "palette", Dict(
                "code" => "tl(\"action\"=>\"publish\", \"tag\"=>\"Doubles a number and adds one\", " *
                          "\"source\"=>\"probe(x) = 2x + 1\\n\", " *
                          "\"test_source\"=>\"using Test; include(\\\"probe.jl\\\"); @test probe(20) == 41\")",
            ))
            out_str = get(reply, "output", nothing)
            @test !occursin("WARNING", out_str === nothing ? "" : String(out_str))
            published = reply["data"]
            @test published["published"] === true
            synced = router_call(fx, "palette", Dict("code" => "tl(\"action\"=>\"sync\")"))["data"]
            @test [t["binding"] for t in synced["loaded"]] == ["probe"]
            @test synced["agent"] == "claude"
            @test router_call(fx, "palette", Dict("code" => "TeamLab.probe(10)"))["data"] == 21
            # The kernel cannot reach the shop itself.
            lab = fx.env["PALETTE_TEAMLAB_DIR"]
            @test isdir(lab)
            unseen = router_call(fx, "palette", Dict("code" => "isdir($(Json.stringify(lab)))"))["data"]
            @test unseen === false
            receipts = Dict{String, Any}[]
            for (root_dir, _, files) in walkdir(fx.tmp)
                for f in files
                    f == "receipts.jsonl" || continue
                    for line in eachline(joinpath(root_dir, f))
                        isempty(strip(line)) && continue
                        push!(receipts, Json.parse(line))
                    end
                end
            end
            teamlab = [r for r in receipts if get(r, "category", nothing) == "teamlab"]
            @test !isempty(teamlab) && all(r -> r["params"]["agent"] == "claude", teamlab)
    end),

    ("WorkspaceRouterIntegration.test_live_limit_and_router_crash_recovery", () -> with_router() do fx
            stop_router!(fx.proc)
            fx.env["PALETTE_MAX_LIVE_WORKSPACES"] = "1"
            start_router!(fx)
            a = router_call(fx, "palette_workspace", Dict("action" => "create", "workspace_id" => "crash-a", "context_id" => "a"))
            router_call(fx, "palette", Dict("context_id" => "a", "code" => "crash_value=89"))
            router_call(fx, "palette_workspace", Dict("action" => "create", "workspace_id" => "limit-b", "context_id" => "b"))
            # With max_live=1, starting limit-b transparently LRU-evicts idle crash-a
            # (checkpointing its snapshot cleanly) instead of failing.
            evicted_ok = router_call(fx, "palette", Dict("context_id" => "b", "code" => "1"))
            @test evicted_ok["data"] == 1
            evicted_status = router_call(fx, "palette_workspace", Dict("action" => "status", "workspace_id" => "crash-a", "context_id" => "a"))
            @test evicted_status["local_adapter_pid"] === nothing
            # Revive crash-a (evicting limit-b) and verify state survived LRU eviction before crash-recovery check.
            @test router_call(fx, "palette", Dict("context_id" => "a", "code" => "crash_value"))["data"] == 89
            status = router_call(fx, "palette_workspace", Dict("action" => "status", "workspace_id" => "crash-a", "context_id" => "a"))
            adapter = Int(status["local_adapter_pid"])
            kill_pid(adapter, SIGSTOP_NUM)
            try
                old = fx.proc
                kill_pid(Proc.pid(old), 9)
                Proc.wait_exit(old; timeout_s = 10)
                start_router!(fx)
                denied = router_call(fx, "palette", Dict("workspace_id" => "crash-a", "context_id" => "a", "code" => "crash_value"); error = true)
                @test occursin("already owned", String(denied["error"]))
            finally
                kill_pid(adapter, SIGCONT_NUM)
            end
            # Await the concrete kernel lock-release event, not elapsed time.
            lock_path = joinpath(dirname(String(a["state_dir"])), "crash-a.owner.lock")
            waiter_code = "open(ARGS[1], \"a+\") do f; rc = ccall(:flock, Cint, (Cint, Cint), fd(f), Cint(2)); " *
                          "rc == 0 || error(\"flock failed: \$(Libc.errno())\"); println(\"released\"); flush(stdout); end"
            waiter = Proc.spawn(Cmd(String[joinpath(Sys.BINDIR, "julia"), "--startup-file=no", "-e", waiter_code, "--", lock_path]))
            try
                line = Proc.read_line(waiter; timeout_s = 60)
                @test line !== nothing && strip(line) == "released"
                r_wait = Proc.wait_exit(waiter; timeout_s = 10)
                @test r_wait.outcome === :exited && r_wait.exitcode == 0
            finally
                Proc.poll(waiter) === nothing && (Proc.kill_proc(waiter); Proc.wait_exit(waiter; timeout_s = 10))
            end
            @test router_call(fx, "palette", Dict("workspace_id" => "crash-a", "context_id" => "a", "code" => "crash_value"))["data"] == 89
            router_call(fx, "palette_workspace", Dict("action" => "close", "workspace_id" => "crash-a", "context_id" => "a"))
            @test router_call(fx, "palette", Dict("context_id" => "b", "code" => "42"))["data"] == 42
    end),
]

if abspath(PROGRAM_FILE) == @__FILE__
    exit(run_suite_cli("test_workspace_router", CASES, ARGS))
end
