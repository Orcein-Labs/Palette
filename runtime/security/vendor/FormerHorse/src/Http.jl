"""
    Http

Minimal HTTP GET client over the `Downloads` stdlib (libcurl).

Fail-closed contract:
- Every network condition is reported as a typed [`HttpResult`](@ref) outcome
  (`:ok`, `:http_error`, `:transport_error`, `:timeout`) — never as a bare
  exception and never silently as success.
- Only 2xx statuses are `:ok`. 3xx responses that reach the caller (i.e. not
  followed by libcurl) and 4xx/5xx are `:http_error` with the body preserved.
- `fetch` throws `ArgumentError` only for malformed URLs or arguments
  (bad scheme, empty host, non-positive timeout, illegal header bytes).
  Network conditions never throw.
- Response header names are stored lowercased; duplicate headers are joined
  with `", "`. Use [`header`](@ref) for case-insensitive lookup.
"""
module Http

using Downloads

export HttpResult, fetch, fetch_file, body_text, check, is_ok, header

const _OUTCOMES = (:ok, :http_error, :transport_error, :timeout)

# libcurl result codes we classify specially (see curl/curl.h).
const _CURLE_URL_MALFORMAT = 3
const _CURLE_OPERATION_TIMEDOUT = 28

"""
    HttpResult

Typed outcome of an HTTP request.

Fields:
- `outcome::Symbol` — `:ok`, `:http_error`, `:transport_error`, or `:timeout`
- `status::Union{Int,Nothing}` — HTTP status, or `nothing` if no response arrived
- `body::Vector{UInt8}` — response body (partial bytes on transport failure)
- `headers::Dict{String,String}` — response headers, names lowercased
- `elapsed::Float64` — wall-clock seconds for the request
- `error::String` — human-readable failure description; `""` when `:ok`
"""
struct HttpResult
    outcome::Symbol
    status::Union{Int,Nothing}
    body::Vector{UInt8}
    headers::Dict{String,String}
    elapsed::Float64
    error::String

    function HttpResult(outcome::Symbol, status::Union{Int,Nothing},
                        body::Vector{UInt8}, headers::Dict{String,String},
                        elapsed::Float64, error::String)
        outcome in _OUTCOMES ||
            throw(ArgumentError("invalid HttpResult outcome $(repr(outcome)); expected one of $_OUTCOMES"))
        elapsed >= 0 || throw(ArgumentError("elapsed must be non-negative, got $elapsed"))
        return new(outcome, status, body, headers, elapsed, error)
    end
end

function Base.show(io::IO, r::HttpResult)
    status = r.status === nothing ? "no status" : "status $(r.status)"
    print(io, "HttpResult(", r.outcome, ", ", status, ", ", length(r.body),
          " bytes, ", round(r.elapsed; digits=3), "s)")
    return nothing
end

"""    is_ok(r::HttpResult) -> Bool

True iff the request completed with a 2xx status."""
is_ok(r::HttpResult) = r.outcome === :ok

"""
    header(r::HttpResult, name, default=nothing)

Case-insensitive response-header lookup. Returns `default` when absent.
"""
header(r::HttpResult, name::AbstractString, default=nothing) =
    get(r.headers, lowercase(String(name)), default)

function _validate_url(url::AbstractString)
    s = String(url)
    isempty(s) && throw(ArgumentError("URL must not be empty"))
    any(c -> c <= ' ' || c == '\x7f', s) &&
        throw(ArgumentError("URL contains whitespace or control characters: $(repr(s))"))
    lower = lowercase(s)
    scheme_len = if startswith(lower, "http://")
        7
    elseif startswith(lower, "https://")
        8
    else
        throw(ArgumentError("URL must start with http:// or https://: $(repr(s))"))
    end
    rest = s[scheme_len+1:end]
    authority = split(rest, ['/', '?', '#']; limit=2)[1]
    hostport = split(authority, '@')[end]
    host = if startswith(hostport, '[')
        close = findfirst(']', hostport)
        close === nothing &&
            throw(ArgumentError("URL has an unterminated IPv6 host: $(repr(s))"))
        hostport[2:close-1]
    else
        split(hostport, ':'; limit=2)[1]
    end
    isempty(host) && throw(ArgumentError("URL has no host: $(repr(s))"))
    return s
end

function _validate_timeout(timeout_s::Real)
    t = Float64(timeout_s)
    isnan(t) && throw(ArgumentError("timeout_s must not be NaN"))
    t > 0 || throw(ArgumentError("timeout_s must be positive (or Inf), got $timeout_s"))
    return t
end

function _validate_headers(headers)
    out = Pair{String,String}[]
    for (k, v) in headers
        ks, vs = String(k), String(v)
        isempty(ks) && throw(ArgumentError("header name must not be empty"))
        any(c -> c <= ' ' || c == ':' || c == '\x7f', ks) &&
            throw(ArgumentError("illegal header name: $(repr(ks))"))
        any(c -> c == '\r' || c == '\n', vs) &&
            throw(ArgumentError("header value for $(repr(ks)) contains CR/LF"))
        push!(out, ks => vs)
    end
    return out
end

function _headers_dict(pairs)
    d = Dict{String,String}()
    for (k, v) in pairs
        key = lowercase(String(k))
        d[key] = haskey(d, key) ? d[key] * ", " * String(v) : String(v)
    end
    return d
end

function _from_request_error(e::Downloads.RequestError, buf::IOBuffer, elapsed::Float64)
    body = take!(buf)
    hdrs = _headers_dict(e.response.headers)
    status = e.response.status == 0 ? nothing : e.response.status
    if e.code == _CURLE_URL_MALFORMAT
        throw(ArgumentError("malformed URL $(repr(e.url)): $(e.message)"))
    elseif e.code == _CURLE_OPERATION_TIMEDOUT
        return HttpResult(:timeout, status, body, hdrs, elapsed,
                          "request timed out (curl $(e.code)): $(e.message)")
    else
        return HttpResult(:transport_error, status, body, hdrs, elapsed,
                          "transport error (curl $(e.code)): $(e.message)")
    end
end

"""
    fetch(url; timeout_s=30, headers=Pair{String,String}[]) -> HttpResult

HTTP GET `url`. Redirects are followed by libcurl.

Never throws for network conditions: connection failures yield
`:transport_error`, deadline expiry yields `:timeout`, and non-2xx statuses
yield `:http_error` with the body preserved. Throws `ArgumentError` only for
a malformed URL or arguments (`timeout_s <= 0`, illegal header name/value).
`timeout_s=Inf` disables the deadline.
"""
function fetch(url::AbstractString; timeout_s::Real=30,
               headers::Union{AbstractVector{<:Pair},AbstractDict}=Pair{String,String}[])
    u = _validate_url(url)
    t = _validate_timeout(timeout_s)
    hdrs = _validate_headers(headers)
    buf = IOBuffer()
    t0 = time()
    resp = try
        Downloads.request(u; output=buf, headers=hdrs, timeout=t, throw=false)
    catch e
        e isa InterruptException && rethrow()
        elapsed = time() - t0
        if e isa Downloads.RequestError
            return _from_request_error(e, buf, elapsed)
        elseif e isa ArgumentError
            throw(ArgumentError("malformed URL or request arguments for $(repr(u)): $(sprint(showerror, e))"))
        else
            return HttpResult(:transport_error, nothing, take!(buf),
                              Dict{String,String}(), elapsed, sprint(showerror, e))
        end
    end
    elapsed = time() - t0
    resp isa Downloads.RequestError && return _from_request_error(resp, buf, elapsed)
    body = take!(buf)
    hd = _headers_dict(resp.headers)
    status = resp.status
    if 200 <= status < 300
        return HttpResult(:ok, status, body, hd, elapsed, "")
    else
        msg = isempty(resp.message) ? "HTTP $status" : "HTTP $status $(resp.message)"
        return HttpResult(:http_error, status, body, hd, elapsed, msg)
    end
end

"""
    fetch_file(url, path; timeout_s=30, headers=Pair{String,String}[]) -> HttpResult

Download `url` to `path`. The file is written (via a temp file in the same
directory, then renamed) only when the outcome is `:ok`; on any failure no
file is created at `path` and no partial/temp file is left behind. An
existing file at `path` is overwritten on success.

The body is fetched in memory first, so this suits glue-sized payloads; the
returned `HttpResult.body` holds the downloaded bytes. Filesystem failures
(unwritable directory, disk full) throw loudly — they are not network
conditions. Throws `ArgumentError` if `path` is empty or its directory does
not exist.
"""
function fetch_file(url::AbstractString, path::AbstractString; timeout_s::Real=30,
                    headers::Union{AbstractVector{<:Pair},AbstractDict}=Pair{String,String}[])
    isempty(path) && throw(ArgumentError("path must not be empty"))
    dir = dirname(abspath(String(path)))
    isdir(dir) || throw(ArgumentError("destination directory does not exist: $dir"))
    r = fetch(url; timeout_s=timeout_s, headers=headers)
    r.outcome === :ok || return r
    tmp, io = mktemp(dir)
    try
        write(io, r.body)
        close(io)
        mv(tmp, String(path); force=true)
    catch
        isopen(io) && close(io)
        rm(tmp; force=true)
        rethrow()
    end
    return r
end

function _failure_message(r::HttpResult)
    status = r.status === nothing ? "none" : string(r.status)
    return "HTTP request failed: outcome=$(r.outcome) status=$status: $(r.error)"
end

"""
    body_text(r::HttpResult) -> String

Response body as a UTF-8 string. Throws `ErrorException` naming the outcome
and status unless `r.outcome === :ok`, and if the body is not valid UTF-8.
"""
function body_text(r::HttpResult)
    r.outcome === :ok || throw(ErrorException(_failure_message(r)))
    s = String(copy(r.body))
    isvalid(s) || throw(ErrorException("response body is not valid UTF-8 ($(length(r.body)) bytes)"))
    return s
end

"""
    check(r::HttpResult) -> HttpResult

Return `r` unchanged when `:ok`; otherwise throw `ErrorException` naming the
outcome and status. For call sites that want exception-style handling.
"""
function check(r::HttpResult)
    r.outcome === :ok || throw(ErrorException(_failure_message(r)))
    return r
end

end # module Http
