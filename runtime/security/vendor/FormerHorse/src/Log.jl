"""
    Log

Explicit-value logging: a [`Logger`](@ref) is an ordinary immutable value
passed to the code that logs. There is no global logger state, so libraries
never print behind the caller's back and tests capture output by handing in
an `IOBuffer`.

Format (one line per call, flushed immediately):

```
2026-12-13T22:50:01 [INFO] message
```

Timestamps are local time (`Dates.now`). A message containing newlines is
written verbatim after the prefix; only its first line carries the
timestamp/tag. Loggers are not thread-safe: serialize writes externally if
multiple tasks share one sink.
"""
module Log

using Dates

export Logger, log_debug, log_info, log_warn, log_error,
       log_to_file, close_logger, with_level

const _LEVEL_VALUE = Dict{Symbol,Int}(:debug => 1, :info => 2, :warn => 3, :error => 4)
const _LEVEL_TAG = Dict{Symbol,String}(:debug => "[DEBUG]", :info => "[INFO]",
                                       :warn => "[WARN]", :error => "[ERROR]")
const _TS_FORMAT = Dates.dateformat"yyyy-mm-ddTHH:MM:SS"

"""
    Logger(sink=stderr; level=:info, timestamps=true)

A logger writing to `sink`. `level` is the minimum emitted level
(`:debug`, `:info`, `:warn`, `:error`); anything else throws
`ArgumentError`. The sink type is a type parameter so logging stays
type-stable.
"""
struct Logger{S<:IO}
    sink::S
    min_level::Symbol
    timestamps::Bool

    function Logger{S}(sink::S, min_level::Symbol, timestamps::Bool) where {S<:IO}
        haskey(_LEVEL_VALUE, min_level) ||
            throw(ArgumentError("invalid log level $(repr(min_level)); expected :debug, :info, :warn, or :error"))
        return new{S}(sink, min_level, timestamps)
    end
end

Logger(sink::IO=stderr; level::Symbol=:info, timestamps::Bool=true) =
    Logger{typeof(sink)}(sink, level, timestamps)

Base.show(io::IO, l::Logger) =
    print(io, "Logger(level=", l.min_level, ", timestamps=", l.timestamps,
          ", sink=", typeof(l.sink), ")")

function _log(l::Logger, level::Symbol, msg)
    _LEVEL_VALUE[level] < _LEVEL_VALUE[l.min_level] && return false
    # Julia silently drops writes to a closed IOStream; fail loudly instead.
    isopen(l.sink) || throw(ErrorException("log sink is closed"))
    text = msg isa AbstractString ? String(msg) : string(msg)
    line = if l.timestamps
        string(Dates.format(Dates.now(), _TS_FORMAT), " ", _LEVEL_TAG[level], " ", text)
    else
        string(_LEVEL_TAG[level], " ", text)
    end
    print(l.sink, line)
    endswith(line, "\n") || print(l.sink, "\n")
    flush(l.sink)
    return true
end

"""
    log_debug(l::Logger, msg) -> Bool
    log_info(l::Logger, msg) -> Bool
    log_warn(l::Logger, msg) -> Bool
    log_error(l::Logger, msg) -> Bool

Emit `msg` at the named level if it passes the logger's minimum level.
Returns `true` when the line was written, `false` when it was filtered
out. Non-string messages are rendered with `string`.
"""
log_debug(l::Logger, msg) = _log(l, :debug, msg)
log_info(l::Logger, msg) = _log(l, :info, msg)
log_warn(l::Logger, msg) = _log(l, :warn, msg)
log_error(l::Logger, msg) = _log(l, :error, msg)

"""
    log_to_file(path; level=:info, append=true, timestamps=true) -> Logger

Open `path` as a log sink (`append=true` keeps existing content,
`append=false` truncates). A missing parent directory throws loudly from
`open`. Pair with [`close_logger`](@ref).
"""
function log_to_file(path::AbstractString; level::Symbol=:info,
                     append::Bool=true, timestamps::Bool=true)
    isempty(path) && throw(ArgumentError("path must not be empty"))
    io = open(String(path), append ? "a" : "w")
    return Logger(io; level=level, timestamps=timestamps)
end

"""
    close_logger(l::Logger)

Flush the sink and close it — except `stderr`/`stdout`, which are only
flushed (a logger must never close the process's standard streams).
Logging through a closed file logger afterwards throws loudly. Note that
loggers derived with [`with_level`](@ref) share the sink, so closing one
closes it for all of them.
"""
function close_logger(l::Logger)
    if l.sink === stderr || l.sink === stdout
        flush(l.sink)
    elseif isopen(l.sink)
        close(l.sink)
    end
    return nothing
end

"""
    with_level(l::Logger, level) -> Logger
    with_level(f, l::Logger, level)

Return a logger like `l` but with minimum level `level`, sharing the same
sink; `l` itself is unchanged. The `f` form calls `f` with the derived
logger and returns `f`'s result, for scoped level changes:

```julia
with_level(l, :debug) do l2
    log_debug(l2, "only visible in here")
end
```
"""
with_level(l::Logger, level::Symbol) = Logger(l.sink; level=level, timestamps=l.timestamps)
with_level(f::Function, l::Logger, level::Symbol) = f(with_level(l, level))

end # module Log
