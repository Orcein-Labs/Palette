"""
    Sock

Unix-domain-socket line protocol client for FormerHorse.

Doctrine:
- Connecting fails loudly; there is no silent retry.
- EOF and timeout are distinct: EOF returns `nothing` from
  [`read_line`](@ref), a timeout throws [`SockTimeoutError`](@ref).
- Reads run on a dedicated reader task feeding a line queue, so a
  timeout unblocks the caller immediately without destroying the
  connection — a late reply is still delivered to the next read.
  Closing the connection unblocks a stuck read with EOF.
"""
module Sock

using Sockets

export SockConn, SockTimeoutError, unix_connect, send_line, read_line,
       request_line, close_conn

"""
    SockTimeoutError(msg)

Thrown by [`read_line`](@ref) / [`request_line`](@ref) when no line
arrives within `timeout_s`. Distinct from EOF. The connection remains
usable after a timeout.
"""
struct SockTimeoutError <: Exception
    msg::String
end

Base.showerror(io::IO, e::SockTimeoutError) = print(io, "SockTimeoutError: ", e.msg)

function _check_timeout(timeout_s::Real)
    (isnan(timeout_s) || timeout_s <= 0) &&
        throw(ArgumentError("timeout_s must be positive or Inf, got $(timeout_s)"))
    return Float64(timeout_s)
end

"""
    SockConn

A connected Unix-domain socket speaking a newline-delimited protocol.
Created by [`unix_connect`](@ref); release with [`close_conn`](@ref)
(a finalizer closes it if it is garbage-collected first).
"""
mutable struct SockConn
    io::Base.PipeEndpoint
    path::String
    lines::Channel{Union{String,Nothing}}
    reader::Task
    reader_err::Ref{Any}
    eof_seen::Ref{Bool}
    closed::Ref{Bool}
    read_lock::ReentrantLock
    write_lock::ReentrantLock
end

function Base.show(io::IO, c::SockConn)
    print(io, "SockConn(", repr(c.path), c.closed[] ? ", closed" : "", ")")
    return nothing
end

Base.isopen(c::SockConn) = !c.closed[] && isopen(c.io)

function _reader(io::Base.PipeEndpoint, lines::Channel{Union{String,Nothing}},
                 err_ref::Ref{Any})
    try
        while true
            line = readline(io; keep=true)
            isempty(line) && break
            put!(lines, chomp(line))
        end
    catch e
        # A read error on a closed socket is EOF by another name.
        isopen(io) && (err_ref[] = e)
    finally
        put!(lines, nothing)
    end
    return nothing
end

"""
    unix_connect(path::AbstractString) -> SockConn

Connect to the Unix-domain socket at `path`. Throws an
`ErrorException` if the connection cannot be established; never
retries silently.
"""
function unix_connect(path::AbstractString)
    isempty(path) && throw(ArgumentError("unix_connect: path must be non-empty"))
    p = String(path)
    io = try
        Sockets.connect(p)
    catch e
        throw(ErrorException("unix_connect($(repr(p))) failed: $(sprint(showerror, e))"))
    end
    lines = Channel{Union{String,Nothing}}(Inf)
    err_ref = Ref{Any}(nothing)
    reader = @async _reader(io, lines, err_ref)
    conn = SockConn(io, p, lines, reader, err_ref, Ref(false), Ref(false),
                    ReentrantLock(), ReentrantLock())
    finalizer(conn) do c
        try close(c.io) catch end
    end
    return conn
end

"""
    send_line(c::SockConn, s::AbstractString)

Send `s` as one protocol line, appending a newline unless `s` already
ends with one, then flush. Throws if the connection is closed or the
peer has already closed its end (EOF observed).
"""
function send_line(c::SockConn, s::AbstractString)
    lock(c.write_lock) do
        c.closed[] &&
            throw(ErrorException("send_line: connection to $(c.path) is closed"))
        c.eof_seen[] &&
            throw(ErrorException("send_line: peer at $(c.path) has closed the connection (EOF)"))
        write(c.io, s)
        endswith(s, "\n") || write(c.io, "\n")
        flush(c.io)
    end
    return nothing
end

"""
    read_line(c::SockConn; timeout_s=Inf) -> Union{String,Nothing}

Read one protocol line (trailing newline stripped). Returns `nothing`
on EOF — and keeps returning `nothing` thereafter. Throws
[`SockTimeoutError`](@ref) if no line arrives within `timeout_s`; the
connection remains usable after a timeout, and a late-arriving line is
delivered to the next read. A final line without a trailing newline is
delivered before EOF is reported.
"""
function read_line(c::SockConn; timeout_s::Real=Inf)
    timeout = _check_timeout(timeout_s)
    return lock(c.read_lock) do
        c.eof_seen[] && return nothing
        item = if isinf(timeout)
            take!(c.lines)
        else
            r = timedwait(() -> isready(c.lines), timeout; pollint=0.002)
            r === :timed_out && throw(SockTimeoutError(
                "read_line timed out after $(timeout)s waiting for a line from $(c.path)"))
            take!(c.lines)
        end
        c.reader_err[] === nothing || throw(c.reader_err[])
        if item === nothing
            c.eof_seen[] = true
            return nothing
        end
        return item
    end
end

"""
    request_line(c::SockConn, s::AbstractString; timeout_s=Inf) -> String

Send `s` as one line and read exactly one reply line. Throws
[`SockTimeoutError`](@ref) on timeout and an `ErrorException` if the
peer closes the connection (EOF) before replying.
"""
function request_line(c::SockConn, s::AbstractString; timeout_s::Real=Inf)
    send_line(c, s)
    line = read_line(c; timeout_s=timeout_s)
    line === nothing && throw(ErrorException(
        "request_line: EOF from $(c.path) waiting for a reply to $(repr(s))"))
    return line
end

"""
    close_conn(c::SockConn)

Close the connection. Idempotent. A `read_line` blocked in another
task unblocks with EOF (`nothing`).
"""
function close_conn(c::SockConn)
    lock(c.write_lock) do
        if !c.closed[]
            c.closed[] = true
            try close(c.io) catch end
        end
    end
    return nothing
end

end # module Sock
