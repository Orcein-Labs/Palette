"""
    Proc

Subprocess execution for FormerHorse: capture-style runs and interactive
long-lived processes.

Doctrine:
- A timeout is a distinct typed outcome (`:timed_out`), never an exception
  and never silently conflated with a normal exit.
- A spawn failure is a distinct typed outcome (`:spawn_failed`) for
  [`run_capture`](@ref); the interactive [`spawn`](@ref) throws, because
  there is no result value to carry the failure.
- Timeouts kill: SIGTERM, a grace period, then SIGKILL.
- Stdout and stderr are drained concurrently, so a process that fills a
  pipe buffer cannot deadlock the caller.
- Signal deaths are reported as `128 + signal` (shell convention), so
  `exitcode` is never a lie about how the process died.
"""
module Proc

export ProcResult, ProcHandle, ProcTimeoutError,
       run_capture, spawn, write_line, read_line, poll, wait_exit,
       close_stdin, kill_proc, sigkill_proc, is_running, stderr_text, pid,
       succeeded, check

# Grace periods for kill escalation and pipe draining.
const TERM_GRACE_S = 0.5
const KILL_GRACE_S = 2.0
const DRAIN_GRACE_S = 2.0

"""
    ProcTimeoutError(msg)

Thrown by [`read_line`](@ref) when no stdout line arrives within
`timeout_s`. Distinct from EOF, which returns `nothing`. The handle
remains usable after a timeout.
"""
struct ProcTimeoutError <: Exception
    msg::String
end

Base.showerror(io::IO, e::ProcTimeoutError) = print(io, "ProcTimeoutError: ", e.msg)

"""
    ProcResult

Typed outcome of a finished (or failed-to-start) process.

Fields:
- `outcome::Symbol` — `:exited`, `:timed_out`, or `:spawn_failed`.
- `exitcode::Union{Int,Nothing}` — process exit code for `:exited`
  (signal deaths map to `128 + signal`); `nothing` otherwise.
- `stdout::String`, `stderr::String` — everything captured, including a
  final line with no trailing newline.
- `elapsed::Float64` — wall-clock seconds from spawn to completion.
- `error::String` — spawn-failure message for `:spawn_failed`, `""`
  otherwise.
"""
struct ProcResult
    outcome::Symbol
    exitcode::Union{Int,Nothing}
    stdout::String
    stderr::String
    elapsed::Float64
    error::String

    function ProcResult(outcome::Symbol, exitcode::Union{Int,Nothing},
                        stdout::String, stderr::String, elapsed::Float64,
                        error::String)
        outcome in (:exited, :timed_out, :spawn_failed) ||
            throw(ArgumentError("invalid ProcResult outcome: $(repr(outcome))"))
        return new(outcome, exitcode, stdout, stderr, elapsed, error)
    end
end

ProcResult(outcome::Symbol, exitcode::Union{Int,Nothing}, stdout::String,
           stderr::String, elapsed::Float64) =
    ProcResult(outcome, exitcode, stdout, stderr, elapsed, "")

function Base.show(io::IO, r::ProcResult)
    print(io, "ProcResult(", r.outcome, ", exitcode=", r.exitcode,
          ", elapsed=", round(r.elapsed; digits=3), "s, stdout=",
          sizeof(r.stdout), "B, stderr=", sizeof(r.stderr), "B)")
    return nothing
end

"""
    succeeded(r::ProcResult) -> Bool

`true` iff the process exited normally with code 0.
"""
succeeded(r::ProcResult) = r.outcome === :exited && r.exitcode === 0

function _excerpt(s::String, maxchars::Int=500)
    t = strip(s)
    isempty(t) && return ""
    length(t) <= maxchars && return t
    return "…" * last(t, maxchars)
end

"""
    check(r::ProcResult) -> ProcResult

Return `r` unchanged if it [`succeeded`](@ref); otherwise throw an
`ErrorException` describing the outcome, with a stderr excerpt when
available.
"""
function check(r::ProcResult)
    succeeded(r) && return r
    msg = if r.outcome === :spawn_failed
        "process failed to spawn: $(r.error)"
    elseif r.outcome === :timed_out
        "process timed out after $(round(r.elapsed; digits=3))s"
    else
        "process exited with code $(r.exitcode)"
    end
    ex = _excerpt(r.stderr)
    isempty(ex) || (msg *= "\nstderr excerpt: " * ex)
    throw(ErrorException(msg))
end

# ---------------------------------------------------------------------------
# Internal helpers
# ---------------------------------------------------------------------------

function _check_timeout(timeout_s::Real)
    (isnan(timeout_s) || timeout_s <= 0) &&
        throw(ArgumentError("timeout_s must be positive or Inf, got $(timeout_s)"))
    return Float64(timeout_s)
end

# Thread-safe byte accumulator fed by a reader task, snapshotted by callers.
mutable struct _ByteSink
    bytes::Vector{UInt8}
    lock::ReentrantLock
end

_ByteSink() = _ByteSink(UInt8[], ReentrantLock())

function _append!(s::_ByteSink, data)
    lock(s.lock) do
        append!(s.bytes, data)
    end
    return s
end

_snapshot(s::_ByteSink) = lock(() -> String(copy(s.bytes)), s.lock)

function _env_pairs(env)
    env isa Union{AbstractDict,AbstractVector} ||
        throw(ArgumentError("env must be a Dict or Vector{Pair}, got $(typeof(env))"))
    pairs = Pair{String,Union{String,Nothing}}[]
    for (k, v) in env
        k isa AbstractString ||
            throw(ArgumentError("env key must be a string, got $(typeof(k))"))
        ks = String(k)
        (isempty(ks) || occursin('=', ks)) &&
            throw(ArgumentError("invalid env key: $(repr(ks))"))
        if v === nothing
            push!(pairs, ks => nothing)
        elseif v isa AbstractString
            push!(pairs, ks => String(v))
        else
            throw(ArgumentError("env value for $(repr(ks)) must be a string or nothing (delete), got $(typeof(v))"))
        end
    end
    return pairs
end

function _apply_env(cmd::Cmd, env, replace_env::Bool)
    env === nothing && !replace_env && return cmd
    vars = Dict{String,String}()
    if !replace_env
        if cmd.env === nothing
            for (k, v) in ENV
                vars[k] = v
            end
        else
            for kv in cmd.env
                eq = findfirst('=', kv)
                eq === nothing &&
                    throw(ArgumentError("malformed env entry in Cmd: $(repr(kv))"))
                vars[kv[1:prevind(kv, eq)]] = kv[nextind(kv, eq):end]
            end
        end
    end
    if env !== nothing
        for (k, v) in _env_pairs(env)
            if v === nothing
                delete!(vars, k)
            else
                vars[k] = v
            end
        end
    end
    env_vec = ["$(k)=$(vars[k])" for k in sort!(collect(keys(vars)))]
    return Cmd(cmd; env=env_vec)
end

function _exitcode(proc::Base.Process)
    sig = Int(proc.termsignal)
    return sig == 0 ? Int(proc.exitcode) : 128 + sig
end

# getpid(proc) throws ESRCH once the process has been reaped; never let a
# diagnostic message be the thing that fails.
function _safe_pid(proc::Base.Process)
    try
        return Int(getpid(proc))
    catch
        return -1
    end
end

# SIGTERM, grace, SIGKILL, grace. Throws if the process still refuses to die.
function _kill_escalate(proc::Base.Process)
    Base.process_exited(proc) && return nothing
    try
        kill(proc, Base.SIGTERM)
    catch
    end
    timedwait(() -> Base.process_exited(proc), TERM_GRACE_S; pollint=0.005)
    if !Base.process_exited(proc)
        try
            kill(proc, Base.SIGKILL)
        catch
        end
        timedwait(() -> Base.process_exited(proc), KILL_GRACE_S; pollint=0.005)
    end
    Base.process_exited(proc) ||
        throw(ErrorException("process $(_safe_pid(proc)) did not exit after SIGTERM+SIGKILL escalation"))
    wait(proc)
    return nothing
end

# Spawn with stdin/stdout pipes (proc.in / proc.out) and a stderr pipe.
# Returns (proc, errpipe); parent reads errpipe.out. Throws on spawn failure.
function _spawn_raw(cmd::Cmd)
    errp = Pipe()
    proc = try
        open(pipeline(cmd, stderr=errp), "r+")
    catch
        try close(errp.in) catch end
        try close(errp.out) catch end
        rethrow()
    end
    close(errp.in)
    return proc, errp
end

function _stderr_reader(io::IO, sink::_ByteSink)
    try
        while !eof(io)
            _append!(sink, readavailable(io))
        end
    catch
        # A read error on a closed pipe is EOF by another name (forced drain).
        isopen(io) && rethrow()
    end
    return nothing
end

# Wait for reader tasks; force-close their IOs if a grandchild process is
# holding a pipe open past the process's death. Surfaces reader errors.
function _drain(tasks::Vector{Task}, ios::Vector{<:IO})
    timedwait(() -> all(istaskdone, tasks), DRAIN_GRACE_S; pollint=0.005)
    if !all(istaskdone, tasks)
        for io in ios
            try close(io) catch end
        end
        timedwait(() -> all(istaskdone, tasks), 1.0; pollint=0.005)
    end
    for t in tasks
        istaskdone(t) && fetch(t)
    end
    return nothing
end

function _write_stdin(io::IO, data::AbstractString)
    try
        write(io, data)
        flush(io)
    catch e
        # EPIPE: the process exited before consuming stdin. The exit code
        # already reports the real outcome; anything else is a real error.
        e isa Base.IOError || rethrow()
    finally
        try close(io) catch end
    end
    return nothing
end

# ---------------------------------------------------------------------------
# run_capture
# ---------------------------------------------------------------------------

function _capture_stdout_reader(io::IO, sink::_ByteSink, on_line,
                                cb_err::Ref{Any}, proc::Base.Process)
    try
        while true
            line = readline(io; keep=true)
            isempty(line) && break
            _append!(sink, codeunits(line))
            if on_line !== nothing && cb_err[] === nothing
                try
                    on_line(chomp(line))
                catch e
                    cb_err[] = e
                    try kill(proc, Base.SIGTERM) catch end
                end
            end
        end
    catch
        isopen(io) && rethrow()
    end
    return nothing
end

"""
    run_capture(cmd::Cmd; timeout_s=Inf, env=nothing, replace_env=false,
                stdin_data=nothing, on_stdout_line=nothing) -> ProcResult

Run `cmd` to completion, capturing stdout and stderr.

- `timeout_s`: wall-clock budget. On expiry the process is killed
  (SIGTERM, grace, SIGKILL) and the result has `outcome === :timed_out`.
  Must be positive or `Inf`.
- `env`: `nothing` (inherit), a `Dict`, or a `Vector{Pair}` of
  environment overrides merged over the inherited environment (or over
  `cmd`'s own env if it has one). A value of `nothing` deletes the
  variable. With `replace_env=true` the overrides form the *entire*
  environment — note that program lookup then uses the replaced `PATH`,
  so prefer absolute program paths in that mode.
- `stdin_data`: string written to the process's stdin, which is then
  closed. With `nothing`, stdin is closed immediately (the process sees
  EOF).
- `on_stdout_line`: callable invoked with each stdout line (trailing
  newline stripped) as it arrives, while the full stdout is still
  captured. If the callback throws, the process is killed and the
  callback's exception propagates out of `run_capture`.

A spawn failure (e.g. nonexistent binary) returns
`outcome === :spawn_failed` with the message in `result.error`; it does
not throw.
"""
function run_capture(cmd::Cmd; timeout_s::Real=Inf, env=nothing,
                     replace_env::Bool=false,
                     stdin_data::Union{AbstractString,Nothing}=nothing,
                     on_stdout_line=nothing)
    timeout = _check_timeout(timeout_s)
    effcmd = _apply_env(cmd, env, replace_env)
    t0 = time()
    proc, errp = try
        _spawn_raw(effcmd)
    catch e
        return ProcResult(:spawn_failed, nothing, "", "", time() - t0,
                          sprint(showerror, e))
    end

    out_sink = _ByteSink()
    err_sink = _ByteSink()
    cb_err = Ref{Any}(nothing)
    out_task = @async _capture_stdout_reader(proc.out, out_sink,
                                             on_stdout_line, cb_err, proc)
    err_task = @async _stderr_reader(errp.out, err_sink)
    stdin_task = nothing
    if stdin_data === nothing
        close(proc.in)
    else
        stdin_task = @async _write_stdin(proc.in, stdin_data)
    end

    timed_out = false
    deadline = t0 + timeout
    while !Base.process_exited(proc)
        if cb_err[] !== nothing
            _kill_escalate(proc)
            break
        end
        if time() >= deadline
            timed_out = true
            _kill_escalate(proc)
            break
        end
        sleep(0.002)
    end
    wait(proc)

    if stdin_task !== nothing
        timedwait(() -> istaskdone(stdin_task), 1.0; pollint=0.005)
        if !istaskdone(stdin_task)
            try close(proc.in) catch end
            timedwait(() -> istaskdone(stdin_task), 1.0; pollint=0.005)
        end
        istaskdone(stdin_task) && fetch(stdin_task)
    end
    _drain(Task[out_task, err_task], IO[proc.out, errp.out])
    try close(errp.out) catch end

    cb_err[] === nothing || throw(cb_err[])

    elapsed = time() - t0
    stdout = _snapshot(out_sink)
    stderr = _snapshot(err_sink)
    return timed_out ?
        ProcResult(:timed_out, nothing, stdout, stderr, elapsed, "") :
        ProcResult(:exited, _exitcode(proc), stdout, stderr, elapsed, "")
end

# ---------------------------------------------------------------------------
# Interactive handles
# ---------------------------------------------------------------------------

"""
    ProcHandle

Handle to a long-lived process started by [`spawn`](@ref). Stdout is
line-buffered into an internal queue consumed by [`read_line`](@ref);
stderr is captured continuously and readable via [`stderr_text`](@ref).
If a handle is garbage-collected while its process is still running,
the process is SIGKILLed.
"""
mutable struct ProcHandle
    proc::Base.Process
    os_pid::Int
    errp::Pipe
    t0::Float64
    stdout_sink::_ByteSink
    stderr_sink::_ByteSink
    lines::Channel{Union{String,Nothing}}
    out_task::Task
    err_task::Task
    reader_err::Ref{Any}
    stdin_closed::Ref{Bool}
    eof_seen::Ref{Bool}
    result::Ref{Union{ProcResult,Nothing}}
    read_lock::ReentrantLock
    write_lock::ReentrantLock
    state_lock::ReentrantLock
end

function _handle_stdout_reader(io::IO, sink::_ByteSink,
                               lines::Channel{Union{String,Nothing}},
                               err_ref::Ref{Any})
    try
        while true
            line = readline(io; keep=true)
            isempty(line) && break
            _append!(sink, codeunits(line))
            put!(lines, chomp(line))
        end
    catch e
        isopen(io) && (err_ref[] = e)
    finally
        put!(lines, nothing)
    end
    return nothing
end

"""
    spawn(cmd::Cmd; env=nothing, replace_env=false) -> ProcHandle

Start `cmd` as a long-lived interactive process. `env` / `replace_env`
behave as in [`run_capture`](@ref). Throws an `ErrorException` if the
process cannot be spawned.
"""
function spawn(cmd::Cmd; env=nothing, replace_env::Bool=false)
    effcmd = _apply_env(cmd, env, replace_env)
    t0 = time()
    proc, errp = try
        _spawn_raw(effcmd)
    catch e
        throw(ErrorException("spawn failed for $(repr(cmd)): $(sprint(showerror, e))"))
    end
    out_sink = _ByteSink()
    err_sink = _ByteSink()
    lines = Channel{Union{String,Nothing}}(Inf)
    reader_err = Ref{Any}(nothing)
    out_task = @async _handle_stdout_reader(proc.out, out_sink, lines, reader_err)
    err_task = @async _stderr_reader(errp.out, err_sink)
    h = ProcHandle(proc, Int(getpid(proc)), errp, t0, out_sink, err_sink, lines, out_task,
                   err_task, reader_err, Ref(false), Ref(false),
                   Ref{Union{ProcResult,Nothing}}(nothing),
                   ReentrantLock(), ReentrantLock(), ReentrantLock())
    finalizer(h) do hh
        try
            Base.process_exited(hh.proc) || kill(hh.proc, Base.SIGKILL)
        catch
        end
    end
    return h
end

"""
    pid(h::ProcHandle) -> Int

OS process id of the spawned process, captured at spawn time. Remains
available (as a historical fact) after the process exits.
"""
pid(h::ProcHandle) = h.os_pid

"""
    is_running(h::ProcHandle) -> Bool
"""
is_running(h::ProcHandle) = !Base.process_exited(h.proc)

"""
    poll(h::ProcHandle) -> Union{Int,Nothing}

Exit code if the process has exited (signal deaths map to
`128 + signal`), `nothing` if it is still running. Never blocks.
"""
function poll(h::ProcHandle)
    Base.process_exited(h.proc) || return nothing
    wait(h.proc)
    return _exitcode(h.proc)
end

"""
    write_line(h::ProcHandle, s::AbstractString)

Write `s` to the process's stdin, appending a newline unless `s`
already ends with one, then flush. Throws if stdin was closed or the
process has exited.
"""
function write_line(h::ProcHandle, s::AbstractString)
    lock(h.write_lock) do
        h.stdin_closed[] &&
            throw(ErrorException("write_line: stdin already closed for pid $(h.os_pid)"))
        Base.process_exited(h.proc) &&
            throw(ErrorException("write_line: process $(h.os_pid) has exited (code $(poll(h)))"))
        write(h.proc.in, s)
        endswith(s, "\n") || write(h.proc.in, "\n")
        flush(h.proc.in)
    end
    return nothing
end

"""
    read_line(h::ProcHandle; timeout_s=Inf) -> Union{String,Nothing}

Read one stdout line (trailing newline stripped). Returns `nothing` on
EOF — and keeps returning `nothing` thereafter. Throws
[`ProcTimeoutError`](@ref) if no line arrives within `timeout_s`; the
handle remains usable after a timeout. A final line without a trailing
newline is delivered before EOF is reported.
"""
function read_line(h::ProcHandle; timeout_s::Real=Inf)
    timeout = _check_timeout(timeout_s)
    return lock(h.read_lock) do
        h.eof_seen[] && return nothing
        item = if isinf(timeout)
            take!(h.lines)
        else
            r = timedwait(() -> isready(h.lines), timeout; pollint=0.002)
            r === :timed_out && throw(ProcTimeoutError(
                "read_line timed out after $(timeout)s waiting for a stdout line from pid $(h.os_pid)"))
            take!(h.lines)
        end
        h.reader_err[] === nothing || throw(h.reader_err[])
        if item === nothing
            h.eof_seen[] = true
            return nothing
        end
        return item
    end
end

"""
    close_stdin(h::ProcHandle)

Close the process's stdin (it sees EOF). Idempotent.
"""
function close_stdin(h::ProcHandle)
    lock(h.write_lock) do
        if !h.stdin_closed[]
            h.stdin_closed[] = true
            try close(h.proc.in) catch end
        end
    end
    return nothing
end

"""
    stderr_text(h::ProcHandle) -> String

Snapshot of everything the process has written to stderr so far.
"""
stderr_text(h::ProcHandle) = _snapshot(h.stderr_sink)

"""
    kill_proc(h::ProcHandle)

Kill the process: close stdin, SIGTERM, grace period, SIGKILL.
Idempotent; a no-op if the process already exited.
"""
function kill_proc(h::ProcHandle)
    close_stdin(h)
    _kill_escalate(h.proc)
    return nothing
end

"""
    sigkill_proc(h::ProcHandle)

Send `SIGKILL` immediately to the process without closing stdin first, so
crash-recovery tests can terminate a child before it runs clean EOF teardown.
Idempotent; a no-op if the process already exited.
"""
function sigkill_proc(h::ProcHandle)
    process_running(h.proc) || return nothing
    try kill(h.proc, Base.SIGKILL) catch end
    return nothing
end

"""
    wait_exit(h::ProcHandle; timeout_s=Inf) -> ProcResult

Wait for the process to exit and return its [`ProcResult`](@ref)
(`elapsed` measured from spawn). If `timeout_s` expires first, the
process is killed (SIGTERM, grace, SIGKILL) and the result has
`outcome === :timed_out`. The result is cached: later calls return
the same value. Lines already queued remain readable via
[`read_line`](@ref) after `wait_exit`.
"""
function wait_exit(h::ProcHandle; timeout_s::Real=Inf)::ProcResult
    timeout = _check_timeout(timeout_s)
    lock(h.state_lock)
    try
        cached = h.result[]
        cached !== nothing && return cached
        timed_out = false
        deadline = time() + timeout
        while !Base.process_exited(h.proc)
            if time() >= deadline
                timed_out = true
                _kill_escalate(h.proc)
                break
            end
            sleep(0.002)
        end
        wait(h.proc)
        _drain(Task[h.out_task, h.err_task], IO[h.proc.out, h.errp.out])
        try close(h.errp.out) catch end
        close_stdin(h)
        elapsed = time() - h.t0
        r = timed_out ?
            ProcResult(:timed_out, nothing, _snapshot(h.stdout_sink),
                       _snapshot(h.stderr_sink), elapsed, "") :
            ProcResult(:exited, _exitcode(h.proc), _snapshot(h.stdout_sink),
                       _snapshot(h.stderr_sink), elapsed, "")
        h.result[] = r
        return r
    finally
        unlock(h.state_lock)
    end
end

end # module Proc
