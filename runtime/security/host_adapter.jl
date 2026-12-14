# host_adapter.jl — FormerHorse native Julia port of Palette's host adapter
#
# Behavioral port of the original runtime/security/host_adapter.py (273 LOC),
# expressed entirely with FormerHorse + Julia stdlib. Test support only:
# nothing here runs in a session.

module HostAdapter

using FormerHorse
using FormerHorse.Proc
using FormerHorse.Sock
using FormerHorse.Fs
using FormerHorse.Json
using UUIDs

const HERE = @__DIR__

"""The host the tests run against: PALETTE_HOST_BIN or this checkout's release build."""
function host_bin()
    b = get(ENV, "PALETTE_HOST_BIN", "")
    isempty(b) || return b
    return joinpath(HERE, "..", "host", "target", "release", "palette-host")
end

# ---------------------------------------------------------------- session depot

const _session_depots = Dict{String,Proc.ProcHandle}()

"""A session depot held by a `palette-host session-depot` process until remove_session_depot."""
function create_session_depot()
    h = Proc.spawn(`$(host_bin()) session-depot`)
    try
        line = Proc.read_line(h; timeout_s=30)
        ready = line === nothing ? Dict{String,Any}() : Json.parse(line)
        if get(ready, "kind", "") != "READY"
            error("palette-host session-depot did not start: $(repr(ready))")
        end
        depot = Json.get_str(ready, "depot")
        _session_depots[depot] = h
        return depot
    catch
        Proc.kill_proc(h)
        Proc.wait_exit(h)
        rethrow()
    end
end

function remove_session_depot(depot::AbstractString)
    h = pop!(_session_depots, depot)  # KeyError if unknown — loud, like Python's pop
    Proc.close_stdin(h)
    r = Proc.wait_exit(h; timeout_s=120)
    r.outcome == :timed_out && error("session-depot $depot did not exit within 120s (killed)")
    return nothing
end

# ---------------------------------------------------------------- paths

"""The real julia binary past the juliaup shim, resolved as palette-host's resolve_julia does."""
function julia_binary()
    pinned = get(ENV, "PALETTE_JULIA_BIN", "")
    if !isempty(pinned)
        isfile(pinned) || error("PALETTE_JULIA_BIN is not a file: $pinned")
        return pinned
    end
    r = Proc.run_capture(`julia -e "print(Sys.BINDIR)"`)
    Proc.check(r)
    return joinpath(strip(r.stdout), "julia")
end

scratch_root() = joinpath(tempdir(), "palette-adapter-" * string(uuid4()))

"""Security fixtures explicitly enter sandbox mode."""
session_cmd(root::AbstractString=scratch_root()) =
    [host_bin(), "session", "--mode", "sandbox", "--scratch-root", String(root)]

# ---------------------------------------------------------------- control / worker

"""palette_control's kernel-free actions via `palette-host control`."""
function control(action::AbstractString, directory::AbstractString; args...)
    payload = Json.stringify(Dict(string(k) => v for (k, v) in args))
    r = Proc.run_capture(`$(host_bin()) control $action $directory $payload`; timeout_s=60)
    if r.outcome == :timed_out
        error("palette-host control $action timed out after 60s")
    elseif r.outcome == :spawn_failed
        error("palette-host control could not start: $(r.error)")
    elseif r.exitcode != 0
        msg = strip(r.stderr)
        startswith(msg, "palette-host: ") && (msg = msg[length("palette-host: ")+1:end])
        if startswith(msg, "ValueError: ")
            throw(ArgumentError(msg[length("ValueError: ")+1:end]))
        end
        error(msg)
    end
    return Json.parse(r.stdout)
end

struct WorkerTimeout <: Exception
    argv::Vector{String}
    timeout::Float64
    stdout::String
    stderr::String
end
Base.showerror(io::IO, e::WorkerTimeout) =
    print(io, "run-worker timed out after $(e.timeout)s: ", join(e.argv, " "))

function run_worker(; workspace_dir, project_dir, repo_dir, script,
                    broker_socket_dir=nothing, network_enabled=false,
                    depot_clone_dir=nothing, timeout=60.0, _ignored...)
    argv = [host_bin(), "run-worker", "--workspace", workspace_dir, "--project", project_dir,
            "--repo", repo_dir, "--script", script, "--timeout", string(timeout)]
    broker_socket_dir === nothing || append!(argv, ["--broker-socket-dir", broker_socket_dir])
    depot_clone_dir === nothing || append!(argv, ["--depot-clone-dir", depot_clone_dir])
    network_enabled && push!(argv, "--network")
    r = Proc.run_capture(Cmd(argv); timeout_s=timeout + 120)
    if r.outcome != :exited || r.exitcode != 0
        error("palette-host run-worker failed: $(r.stderr)")
    end
    resp = Json.parse(r.stdout)
    if Json.get_bool(resp, "timed_out")
        throw(WorkerTimeout(argv, timeout, Json.get_str(resp, "stdout"), Json.get_str(resp, "stderr")))
    end
    return (returncode=Json.get_int(resp, "returncode"),
            stdout=Json.get_str(resp, "stdout"), stderr=Json.get_str(resp, "stderr"))
end

# ---------------------------------------------------------------- broker

mutable struct RustBrokerServer
    proc::Proc.ProcHandle
end

function RustBrokerServer(sock_path, ceiling, receipts, session_id;
                          depot_dir=nothing, project_dir=nothing, repo_dir=nothing,
                          child_timeout=90.0)
    argv = [host_bin(), "broker", "--socket", sock_path, "--ceiling", Json.stringify(ceiling),
            "--receipts", receipts, "--session-id", session_id,
            "--child-timeout", string(child_timeout)]
    for (flag, val) in (("--depot", depot_dir), ("--project", project_dir), ("--repo", repo_dir))
        val === nothing || append!(argv, [flag, val])
    end
    h = Proc.spawn(Cmd(argv))
    server = RustBrokerServer(h)
    try
        line = Proc.read_line(h; timeout_s=30)
        ready = line === nothing ? Dict{String,Any}() : Json.parse(line)
        get(ready, "kind", "") == "READY" || error("broker did not start: $(repr(ready))")
    catch
        shutdown(server)
        rethrow()
    end
    return server
end

function shutdown(s::RustBrokerServer)
    if Proc.is_running(s.proc)
        Proc.close_stdin(s.proc)
        r = Proc.wait_exit(s.proc; timeout_s=30)
        # wait_exit escalates to kill on timeout — same ladder as the Python original
    end
    return nothing
end

"""The broker surface the tests drive."""
module BrokerNS

using ..HostAdapter: RustBrokerServer, shutdown, host_bin
using FormerHorse.Proc
using FormerHorse.Sock
using FormerHorse.Json
using UUIDs

function ceiling_is_subset(requested, parent)
    r = Proc.run_capture(`$(host_bin()) subset $(Json.stringify(requested)) $(Json.stringify(parent))`)
    Proc.check(r)
    resp = Json.parse(r.stdout)
    return (Json.get_bool(resp, "ok"), Json.get_str(resp, "reason"))
end

function serve(sock_path, ceiling, receipts, session_id; stop_event=nothing,
               depot_dir=nothing, project_dir=nothing, repo_dir=nothing, child_timeout=90.0)
    server = RustBrokerServer(sock_path, ceiling, receipts, session_id;
                              depot_dir=depot_dir, project_dir=project_dir,
                              repo_dir=repo_dir, child_timeout=child_timeout)
    stop_event === nothing && return (server, nothing)
    try
        wait(stop_event)
    finally
        shutdown(server)
    end
    return (server, nothing)
end

"""A broker process the test's calls go to over its socket."""
mutable struct Broker
    dir::String
    sock::String
    server::RustBrokerServer
end

function Broker(ceiling, receipts, session_id; _kw...)
    sock = joinpath(tempdir(), "njl-adapter-" * string(uuid4())[1:10] * ".sock")
    server = RustBrokerServer(sock, ceiling, receipts, session_id)
    b = Broker(dirname(receipts), sock, server)
    finalizer(x -> shutdown(x.server), b)
    return b
end

function _call(b::Broker, category, params)
    req = Dict("id" => string(uuid4()), "category" => category, "params" => params)
    resp = _roundtrip(b, req)
    Json.get_bool(resp, "approved") || error(Json.get_str(resp, "reason"))
    return resp["result"]
end

"""One raw request and its raw reply, denials included."""
function handle_request(b::Broker, req)
    return _roundtrip(b, req)
end

function _roundtrip(b::Broker, req)
    c = Sock.unix_connect(b.sock)
    try
        line = Sock.request_line(c, Json.stringify(req); timeout_s=120)
        return Json.parse(line)
    finally
        Sock.close_conn(c)
    end
end

_handle_network_access(b::Broker, params) = _call(b, "network_access", params)

end # module BrokerNS

const B = BrokerNS

# ---------------------------------------------------------------- session

struct SessionDeadError <: Exception
    msg::String
end
Base.showerror(io::IO, e::SessionDeadError) = print(io, "SessionDeadError: ", e.msg)

"""A whole session through the host's session bridge."""
mutable struct PaletteSession
    proc::Proc.ProcHandle
    epoch::Any
    session_id::Any
    n::Int
    closed::Bool
    scratch_root::String
end

function PaletteSession(; project_dir, ceiling, workspace_dir=nothing,
                        turn_timeout=60.0, task_workspace_dir=nothing, _ignored...)
    root = workspace_dir === nothing ? scratch_root() : workspace_dir
    argv = vcat(session_cmd(root), ["--project-dir", project_dir, "--ceiling", Json.stringify(ceiling),
                                    "--turn-timeout", string(turn_timeout)])
    task_workspace_dir === nothing || append!(argv, ["--workspace-dir", task_workspace_dir])
    h = Proc.spawn(Cmd(argv))
    s = PaletteSession(h, nothing, nothing, 0, false, root)
    try
        line = Proc.read_line(h; timeout_s=30)
        hello = line === nothing ? Dict{String,Any}() : Json.parse(line)
        if get(hello, "kind", "") != "HELLO"
            throw(SessionDeadError("session did not start: $(repr(hello))"))
        end
        s.epoch = hello["epoch"]
        s.session_id = hello["session_id"]
        return s
    catch
        close_session(s)
        rethrow()
    end
end

function turn(s::PaletteSession, code; ephemeral=false, ephemeral_ceiling=nothing,
              payload=nothing, _kw...)
    s.closed && throw(SessionDeadError("session $(s.session_id) was explicitly closed"))
    Proc.is_running(s.proc) || throw(SessionDeadError("the session bridge exited"))
    s.n += 1
    req_id = string(s.n)
    req = Dict{String,Any}("request_id" => req_id, "code" => code, "ephemeral" => ephemeral)
    ephemeral_ceiling === nothing || (req["ceiling"] = ephemeral_ceiling)
    payload === nothing || (req["payload"] = payload)
    try
        Proc.write_line(s.proc, Json.stringify(req))
    catch e
        close_session(s)
        throw(SessionDeadError(sprint(showerror, e)))
    end
    line = try
        Proc.read_line(s.proc; timeout_s=120)
    catch e
        # On read timeout or stream error, mark session dead and kill host so
        # a late reply can never desync a subsequent turn().
        close_session(s)
        throw(SessionDeadError("session turn $req_id failed: $(sprint(showerror, e))"))
    end
    if line === nothing
        close_session(s)
        throw(SessionDeadError("the session bridge exited"))
    end
    resp = Json.parse(line)
    if haskey(resp, "request_id") && string(resp["request_id"]) != req_id
        close_session(s)
        throw(SessionDeadError("session reply request_id mismatch: expected $req_id, got $(resp["request_id"])"))
    end
    if get(resp, "session_dead", false) == true
        throw(SessionDeadError(string(get(resp, "error", "session dead"))))
    end
    return resp
end

"""The bridge's children: the sandbox's bwrap, whose kill ends the worker."""
function worker_pids(s::PaletteSession)
    pid = Proc.pid(s.proc)
    path = "/proc/$pid/task/$pid/children"
    isfile(path) || return Int[]
    return Int[Base.parse(Int, k) for k in split(read(path, String))]
end

function close_session(s::PaletteSession)
    s.closed && return nothing
    s.closed = true
    try
        Proc.close_stdin(s.proc)
    catch
    end
    Proc.wait_exit(s.proc; timeout_s=60)  # escalates to kill on timeout
    return nothing
end

function with_session(f::Function; kw...)
    s = PaletteSession(; kw...)
    try
        return f(s)
    finally
        close_session(s)
    end
end

end # module HostAdapter
