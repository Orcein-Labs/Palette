# Featherweight empirical fitness telemetry for Darwinian evolution.
# Appends one compact JSONL line per instrumented subcommand so future pruning
# waves are driven by observed usage, error rates, latency, and output size.

const _FITNESS_LOCK = ReentrantLock()
const _FITNESS_TELEMETRY_ENABLED = Ref{Union{Nothing, Bool}}(nothing)

function _telemetry_enabled()::Bool
    override = _FITNESS_TELEMETRY_ENABLED[]
    override !== nothing && return override
    raw = lowercase(strip(get(ENV, "PALETTE_TELEMETRY", "1")))
    return !(raw in ("0", "false", "no", "off"))
end

function telemetry_enabled!(enabled::Bool)
    _FITNESS_TELEMETRY_ENABLED[] = enabled
    return enabled
end

function telemetry_path(; create::Bool=false)::String
    override = strip(get(ENV, "PALETTE_TELEMETRY_PATH", ""))
    if !isempty(override)
        create && mkpath(dirname(abspath(override)))
        return abspath(override)
    end
    dir = effective_state_dir(; create=create)
    if isempty(dir)
        base = is_private_mode() ? joinpath(private_lab_root(), "telemetry") :
               (isempty(WORKSPACE_ROOT[]) ? joinpath(pwd(), ".palette") : joinpath(WORKSPACE_ROOT[], ".palette"))
        create && mkpath(base)
        return joinpath(base, "fitness_telemetry.jsonl")
    end
    return joinpath(dir, "fitness_telemetry.jsonl")
end

@inline function _approx_output_bytes(@nospecialize(x))::Int
    if x === nothing
        return 0
    elseif x isa AbstractString
        return ncodeunits(x)
    elseif x isa AbstractVector{UInt8}
        return length(x)
    elseif x isa AbstractVector
        return min(length(x) * 64, 1_048_576)
    elseif x isa AbstractDict
        return min(length(x) * 80, 1_048_576)
    elseif x isa NamedTuple || x isa Tuple
        return length(x) * 48
    end
    return 64
end

function record_fitness!(
    subcommand::AbstractString,
    ok::Bool,
    wall_ms::Real,
    output_bytes::Integer;
    err::Union{Nothing, AbstractString}=nothing,
    path::Union{Nothing, AbstractString}=nothing,
)::Nothing
    _telemetry_enabled() || return nothing
    target = path === nothing ? telemetry_path(; create=true) : String(path)
    rec = Dict{String, Any}(
        "schema" => "palette.fitness.v1",
        "ts" => string(Dates.now()),
        "subcommand" => String(subcommand),
        "ok" => ok,
        "err" => err === nothing ? nothing : first(String(err), 160),
        "wall_ms" => round(Float64(wall_ms); digits=3),
        "output_bytes" => max(0, Int(output_bytes)),
    )
    line = JSON.json(rec)
    lock(_FITNESS_LOCK)
    try
        mkpath(dirname(target))
        open(target, "a") do io
            println(io, line)
        end
    catch
    finally
        unlock(_FITNESS_LOCK)
    end
    return nothing
end

function _timed_op(subcommand::AbstractString, f::F) where {F}
    t0 = time_ns()
    try
        res = f()
        wall_ms = (time_ns() - t0) / 1.0e6
        record_fitness!(subcommand, true, wall_ms, _approx_output_bytes(res))
        return res
    catch e
        wall_ms = (time_ns() - t0) / 1.0e6
        record_fitness!(subcommand, false, wall_ms, 0; err=string(typeof(e)))
        rethrow()
    end
end

function _percentile_sorted(xs::Vector{Float64}, q::Float64)::Float64
    isempty(xs) && return 0.0
    idx = clamp(ceil(Int, q * length(xs)), 1, length(xs))
    return round(xs[idx]; digits=3)
end

"""
    Palette.fitness_report(; path=telemetry_path()) -> Dict{String, Any}

Aggregates empirical fitness telemetry JSONL into per-subcommand call counts,
ok/err counts, p50/p95 wall latency (ms), and total/average output bytes.
"""
function fitness_report(; path::AbstractString=telemetry_path())::Dict{String, Any}
    p = String(path)
    stats = Dict{String, NamedTuple{(:calls, :ok, :err, :latencies, :bytes), Tuple{Int, Int, Int, Vector{Float64}, Int}}}()
    total_events = 0
    if isfile(p)
        for ln in eachline(p)
            isempty(strip(ln)) && continue
            rec = try JSON.parse(ln; dicttype=Dict{String, Any}) catch; continue end
            sub = string(get(rec, "subcommand", ""))
            isempty(sub) && continue
            total_events += 1
            ok = get(rec, "ok", false) === true
            ms = Float64(get(rec, "wall_ms", 0.0))
            nb = Int(get(rec, "output_bytes", 0))
            prev = get(stats, sub, (calls=0, ok=0, err=0, latencies=Float64[], bytes=0))
            push!(prev.latencies, ms)
            stats[sub] = (
                calls = prev.calls + 1,
                ok = prev.ok + (ok ? 1 : 0),
                err = prev.err + (ok ? 0 : 1),
                latencies = prev.latencies,
                bytes = prev.bytes + nb,
            )
        end
    end
    rows = Dict{String, Any}[]
    for (sub, st) in stats
        sort!(st.latencies)
        push!(rows, Dict{String, Any}(
            "subcommand" => sub,
            "calls" => st.calls,
            "ok" => st.ok,
            "err" => st.err,
            "p50_ms" => _percentile_sorted(st.latencies, 0.50),
            "p95_ms" => _percentile_sorted(st.latencies, 0.95),
            "total_bytes" => st.bytes,
            "avg_bytes" => st.calls > 0 ? div(st.bytes, st.calls) : 0,
        ))
    end
    sort!(rows; by=r -> (-Int(r["calls"]), String(r["subcommand"])))
    return Dict{String, Any}(
        "schema" => "palette.fitness_report.v1",
        "path" => p,
        "total_events" => total_events,
        "subcommands" => rows,
    )
end

function clear_fitness_telemetry!(; path::AbstractString=telemetry_path())::Bool
    p = String(path)
    isfile(p) || return false
    lock(_FITNESS_LOCK)
    try
        rm(p; force=true)
        return true
    finally
        unlock(_FITNESS_LOCK)
    end
end
