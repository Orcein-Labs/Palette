# ==============================================================================
# Palette Eye: Cleanroom, Zero-External-Dependency Computer-Use Operator Surface
#   Wire contract: palette-eye CLI & `palette-eye serve` NDJSON daemon
#   Safety model:  M1 Read-Only by default, Observe-First SHA-256 gating,
#                  fail-closed Julia-side pre-validation before sidecar dispatch
#   Performance:   Pure-Julia zero-alloc RGBA pixel diff over stdlib Mmap
# ==============================================================================

const _EYE_VALID_ACTION_KINDS = (:click, :double_click, :right_click, :move, :scroll, :type, :hotkey, :focus)
const _EYE_VALID_CAPTURE_MODES = (:fullscreen, :active)
const _EYE_VALID_CONFIRM_MODES = (:kdialog, :session, :dry_run)

const _EYE_RUNNER = Ref{Any}(nothing)
const _EYE_LAST_CAPTURE_SHA = Ref{String}("")
const _EYE_DAEMON_PROC = Ref{Union{Nothing, Base.Process}}(nothing)
const _EYE_DAEMON_LOCK = ReentrantLock()
const _EYE_DAEMON_CONFIG = Ref{NamedTuple{(:armed, :confirm, :ledger_path), Tuple{Bool, Symbol, String}}}(
    (armed = false, confirm = :kdialog, ledger_path = "")
)

# ------------------------------------------------------------------------------
# Public Data Types (concrete fields, concise single-line Base.show)
# ------------------------------------------------------------------------------

"""
    EyeStatus

Environment capability and safety-mode snapshot returned by `eye_status()`.
"""
struct EyeStatus
    session::Symbol
    capture_backend::Symbol
    portal_remote_desktop::Bool
    a11y_bus::String
    a11y_enabled::Bool
    dialog_backend::Symbol
    clipboard_backend::Symbol
    mode::Symbol
    writes_armed::Bool
end

function Base.show(io::IO, s::EyeStatus)
    print(
        io,
        "EyeStatus(session=", s.session,
        ", capture=", s.capture_backend,
        ", portal=", s.portal_remote_desktop,
        ", a11y=", s.a11y_enabled,
        ", dialog=", s.dialog_backend,
        ", clip=", s.clipboard_backend,
        ", mode=", s.mode,
        ", armed=", s.writes_armed,
        ")",
    )
end

"""
    EyeCaptureResult

Screenshot capture metadata and content digest returned by `eye_capture(...)`.
"""
struct EyeCaptureResult
    path::String
    raw_path::String
    width::Int
    height::Int
    bytes::Int
    sha256::String
    backend::Symbol
    redacted_count::Int
    elapsed_ms::Float64
    grid_path::String
end

EyeCaptureResult(
    path::String,
    raw_path::String,
    width::Int,
    height::Int,
    bytes::Int,
    sha256::String,
    backend::Symbol,
    redacted_count::Int,
    elapsed_ms::Float64,
) = EyeCaptureResult(path, raw_path, width, height, bytes, sha256, backend, redacted_count, elapsed_ms, "")

function Base.show(io::IO, c::EyeCaptureResult)
    sha_short = ncodeunits(c.sha256) >= 12 ? c.sha256[1:12] : c.sha256
    print(
        io,
        "EyeCaptureResult(", c.width, "x", c.height,
        ", ", c.bytes, "B",
        ", sha=", sha_short,
        ", backend=", c.backend,
        ", redacted=", c.redacted_count,
    )
    !isempty(c.grid_path) && print(io, ", grid=", repr(c.grid_path))
    print(io, ", ", round(c.elapsed_ms; digits = 2), "ms)")
end

"""
    EyeNode

Accessibility tree widget descriptor returned inside `EyeTreeResult` / `eye_find`.
"""
struct EyeNode
    id::String
    app::String
    role::String
    name::String
    x::Int
    y::Int
    w::Int
    h::Int
    sensitive::Bool
end

function Base.show(io::IO, n::EyeNode)
    print(
        io,
        "EyeNode(", n.id,
        ", app=", repr(n.app),
        ", role=", repr(n.role),
        ", name=", repr(n.name),
        ", rect=(", n.x, ",", n.y, ",", n.w, ",", n.h, ")",
        ", sensitive=", n.sensitive,
        ")",
    )
end

"""
    EyeTreeResult

Accessibility tree snapshot returned by `eye_tree(...)`.
"""
struct EyeTreeResult
    bus_address::String
    a11y_enabled::Bool
    apps::Vector{String}
    nodes::Vector{EyeNode}
    elapsed_ms::Float64
end

function Base.show(io::IO, t::EyeTreeResult)
    print(
        io,
        "EyeTreeResult(a11y=", t.a11y_enabled,
        ", apps=", length(t.apps),
        ", nodes=", length(t.nodes),
        ", ", round(t.elapsed_ms; digits = 2), "ms)",
    )
end

"""
    EyeWindow

KWin window descriptor returned inside `EyeWindowsResult` by `eye_windows()`.
"""
struct EyeWindow
    id::String
    caption::String
    resource_class::String
    resource_name::String
    x::Int
    y::Int
    w::Int
    h::Int
    active::Bool
    minimized::Bool
end

function Base.show(io::IO, win::EyeWindow)
    print(
        io,
        "EyeWindow(", win.id,
        ", class=", repr(win.resource_class),
        ", caption=", repr(win.caption),
        ", rect=(", win.x, ",", win.y, ",", win.w, ",", win.h, ")",
        ", active=", win.active,
        ", minimized=", win.minimized,
        ")",
    )
end

"""
    EyeWindowsResult

KWin window snapshot returned by `eye_windows()`.
"""
struct EyeWindowsResult
    windows::Vector{EyeWindow}
    elapsed_ms::Float64
end

function Base.show(io::IO, wr::EyeWindowsResult)
    print(
        io,
        "EyeWindowsResult(windows=", length(wr.windows),
        ", ", round(wr.elapsed_ms; digits = 2), "ms)",
    )
end

"""
    EyeGridResult

Coordinate-grid overlay output metadata returned by `eye_grid(...)`.
"""
struct EyeGridResult
    path::String
    width::Int
    height::Int
    step::Int
    elapsed_ms::Float64
end

function Base.show(io::IO, g::EyeGridResult)
    print(
        io,
        "EyeGridResult(", g.width, "x", g.height,
        ", step=", g.step,
        ", path=", repr(g.path),
        ", ", round(g.elapsed_ms; digits = 2), "ms)",
    )
end

"""
    EyeDiffResult

Pixel-level diff summary returned by `eye_diff(...)`. `bbox` is 0-indexed `(x, y, w, h)`
or `(0, 0, 0, 0)` when frames are identical within `threshold`.
"""
struct EyeDiffResult
    changed_pixels::Int
    total_pixels::Int
    changed_pct::Float64
    bbox::NTuple{4, Int}
    elapsed_ms::Float64
end

function Base.show(io::IO, d::EyeDiffResult)
    print(
        io,
        "EyeDiffResult(changed=", d.changed_pixels, "/", d.total_pixels,
        " (", round(d.changed_pct; digits = 3), "%)",
        ", bbox=", d.bbox,
        ", ", round(d.elapsed_ms; digits = 2), "ms)",
    )
end

"""
    EyeClipboardStatus

Clipboard MIME safety verdict returned by `eye_clipboard_safe()`.
"""
struct EyeClipboardStatus
    safe_for_text_inject::Bool
    mime_types::Vector{String}
    preserved_reason::String
end

function Base.show(io::IO, c::EyeClipboardStatus)
    print(
        io,
        "EyeClipboardStatus(safe=", c.safe_for_text_inject,
        ", mimes=", length(c.mime_types),
        ", reason=", repr(c.preserved_reason),
        ")",
    )
end

"""
    EyeActionReceipt

Deterministic execution/refusal receipt returned by `eye_act(...)`.
"""
struct EyeActionReceipt
    ok::Bool
    id::String
    ts_utc::String
    kind::Symbol
    x::Int
    y::Int
    capture_sha256::String
    reason::String
    status::String
    executed::Bool
    elapsed_ms::Float64
    suggest_caveat::String
end

EyeActionReceipt(
    ok::Bool,
    id::String,
    ts_utc::String,
    kind::Symbol,
    x::Int,
    y::Int,
    capture_sha256::String,
    reason::String,
    status::String,
    executed::Bool,
    elapsed_ms::Float64,
) = EyeActionReceipt(ok, id, ts_utc, kind, x, y, capture_sha256, reason, status, executed, elapsed_ms, "")

function Base.show(io::IO, r::EyeActionReceipt)
    print(
        io,
        "EyeActionReceipt(ok=", r.ok,
        ", id=", r.id,
        ", kind=", r.kind,
        ", (", r.x, ",", r.y, ")",
        ", status=", r.status,
        ", executed=", r.executed,
    )
    !isempty(r.suggest_caveat) && print(io, ", suggest_caveat=", repr(r.suggest_caveat))
    print(io, ", ", round(r.elapsed_ms; digits = 2), "ms)")
end

# ------------------------------------------------------------------------------
# Validation, Formatting & JSON Decoding Helpers
# ------------------------------------------------------------------------------

function _eye_is_valid_sha256(s::AbstractString)::Bool
    ncodeunits(s) == 64 || return false
    for b in codeunits(s)
        is_hex = (UInt8('0') <= b <= UInt8('9')) || (UInt8('a') <= b <= UInt8('f'))
        is_hex || return false
    end
    return true
end

function _eye_utc_now()::String
    return Dates.format(Dates.now(Dates.UTC), Dates.dateformat"yyyy-mm-ddTHH:MM:SS") * "Z"
end

function _eye_receipt_id()::String
    return "eye_" * bytes2hex(sha256(string(uuid4())))[1:12]
end

function _eye_to_str_dict(raw, label::AbstractString)::Dict{String, Any}
    raw isa AbstractDict || error("palette-eye expected $label, got $(typeof(raw))")
    out = Dict{String, Any}()
    for (k, v) in pairs(raw)
        out[String(k)] = v
    end
    return out
end

function _eye_parse_json_obj(raw::AbstractString, ctx::AbstractString)::Dict{String, Any}
    txt = strip(String(raw))
    isempty(txt) && error("palette-eye $ctx returned empty stdout")
    parsed = try
        JSON.parse(txt)
    catch err
        (err isa InterruptException || err isa OutOfMemoryError) && rethrow()
        error("palette-eye $ctx returned invalid JSON: $(sprint(showerror, err)) (raw=$(repr(first(txt, 200))))")
    end
    return _eye_to_str_dict(parsed, "$ctx JSON object")
end

function _eye_str(d::Dict{String, Any}, key::String, default::String = "")::String
    val = get(d, key, nothing)
    val === nothing && return default
    return String(val)
end

function _eye_int(d::Dict{String, Any}, key::String, default::Int = 0)::Int
    val = get(d, key, nothing)
    val === nothing && return default
    val isa Integer && return Int(val)
    val isa Real && return Int(round(val))
    return parse(Int, String(val))
end

function _eye_float(d::Dict{String, Any}, key::String, default::Float64 = 0.0)::Float64
    val = get(d, key, nothing)
    val === nothing && return default
    val isa Real && return Float64(val)
    return parse(Float64, String(val))
end

function _eye_bool(d::Dict{String, Any}, key::String, default::Bool = false)::Bool
    val = get(d, key, nothing)
    val === nothing && return default
    val isa Bool && return val
    error("palette-eye expected Bool for field '$key', got $(typeof(val))")
end

function _eye_sym(d::Dict{String, Any}, key::String, default::Symbol = :unknown)::Symbol
    val = get(d, key, nothing)
    val === nothing && return default
    s = strip(String(val))
    return isempty(s) ? default : Symbol(s)
end

function _eye_str_vec(d::Dict{String, Any}, key::String)::Vector{String}
    val = get(d, key, nothing)
    val === nothing && return String[]
    val isa AbstractVector || error("palette-eye expected Array for field '$key', got $(typeof(val))")
    out = String[]
    sizehint!(out, length(val))
    for item in val
        push!(out, String(item))
    end
    return out
end

function _eye_parse_node(raw)::EyeNode
    nd = _eye_to_str_dict(raw, "node object")
    return EyeNode(
        _eye_str(nd, "id"),
        _eye_str(nd, "app"),
        _eye_str(nd, "role"),
        _eye_str(nd, "name"),
        _eye_int(nd, "x"),
        _eye_int(nd, "y"),
        _eye_int(nd, "w"),
        _eye_int(nd, "h"),
        _eye_bool(nd, "sensitive", false),
    )
end

function _eye_parse_window(raw)::EyeWindow
    wd = _eye_to_str_dict(raw, "window object")
    return EyeWindow(
        _eye_str(wd, "id"),
        _eye_str(wd, "caption"),
        _eye_str(wd, "resource_class"),
        _eye_str(wd, "resource_name"),
        _eye_int(wd, "x"),
        _eye_int(wd, "y"),
        _eye_int(wd, "w"),
        _eye_int(wd, "h"),
        _eye_bool(wd, "active", false),
        _eye_bool(wd, "minimized", false),
    )
end

# ------------------------------------------------------------------------------
# Binary Discovery & Persistent NDJSON Session (`palette-eye serve`)
# ------------------------------------------------------------------------------

function _eye_bin_path()::String
    env_bin = strip(get(ENV, "PALETTE_EYE_BIN", ""))
    !isempty(env_bin) && return String(env_bin)
    rel_bin = normpath(joinpath(@__DIR__, "..", "runtime", "eye", "target", "release", "palette-eye"))
    isfile(rel_bin) && return rel_bin
    which_bin = Sys.which("palette-eye")
    which_bin !== nothing && return String(which_bin)
    return ""
end

function _eye_close_proc!(proc::Base.Process)::Nothing
    try
        isopen(proc) && close(proc)
    catch err
        (err isa InterruptException || err isa OutOfMemoryError) && rethrow()
    end
    try
        process_running(proc) && kill(proc)
    catch err
        (err isa InterruptException || err isa OutOfMemoryError) && rethrow()
    end
    return nothing
end

"""
    eye_disconnect!() -> Nothing

Stop the persistent `palette-eye serve` NDJSON daemon if running.
"""
function eye_disconnect!()::Nothing
    lock(_EYE_DAEMON_LOCK) do
        proc = _EYE_DAEMON_PROC[]
        _EYE_DAEMON_PROC[] = nothing
        proc === nothing || _eye_close_proc!(proc)
    end
    _EYE_DAEMON_CONFIG[] = (armed = false, confirm = :kdialog, ledger_path = "")
    return nothing
end

"""
    eye_connect!(; armed=false, confirm=:kdialog, ledger_path="") -> Bool

Start an optional persistent `palette-eye serve` NDJSON daemon process so
sequential `eye_act` calls reuse a single Wayland portal session with sub-5ms overhead.
"""
function eye_connect!(;
    armed::Bool = false,
    confirm::Symbol = :kdialog,
    ledger_path::AbstractString = "",
)::Bool
    confirm in _EYE_VALID_CONFIRM_MODES ||
        throw(ArgumentError("unsupported confirm mode: $(repr(confirm)) (expected one of $(_EYE_VALID_CONFIRM_MODES))"))
    lp = String(ledger_path)
    lock(_EYE_DAEMON_LOCK) do
        old = _EYE_DAEMON_PROC[]
        _EYE_DAEMON_PROC[] = nothing
        old === nothing || _eye_close_proc!(old)
        _EYE_DAEMON_CONFIG[] = (armed = armed, confirm = confirm, ledger_path = lp)
        if _EYE_RUNNER[] !== nothing
            return true
        end
        bin = _eye_bin_path()
        (isempty(bin) || !isfile(bin)) && error("palette-eye binary not found; set PALETTE_EYE_BIN or build runtime/eye/target/release/palette-eye")
        argv = String[bin, "serve", "--confirm-mode", String(confirm)]
        armed && push!(argv, "--armed")
        cmd = Cmd(argv)
        proc = open(cmd, "r+")
        _EYE_DAEMON_PROC[] = proc
        return true
    end
end

function _eye_invoke_json(
    args::Vector{String};
    stdin_line::String = "",
    use_daemon::Bool = false,
    daemon_line::String = "",
)::Dict{String, Any}
    ctx = isempty(args) ? "call" : args[1]
    runner = _EYE_RUNNER[]
    if runner !== nothing
        raw = Base.invokelatest(runner, args, stdin_line)
        return _eye_parse_json_obj(String(raw), ctx)
    end

    if use_daemon
        wire_line = isempty(daemon_line) ? stdin_line : daemon_line
        line = lock(_EYE_DAEMON_LOCK) do
            dproc = _EYE_DAEMON_PROC[]
            if dproc !== nothing && process_running(dproc)
                try
                    write(dproc, wire_line)
                    write(dproc, '\n')
                    flush(dproc)
                    resp_line = readline(dproc)
                    if isempty(resp_line)
                        _EYE_DAEMON_PROC[] = nothing
                        _eye_close_proc!(dproc)
                        error("palette-eye serve closed stdout unexpectedly during '$ctx'")
                    end
                    return resp_line
                catch err
                    (err isa InterruptException || err isa OutOfMemoryError) && rethrow()
                    _EYE_DAEMON_PROC[] = nothing
                    _eye_close_proc!(dproc)
                    rethrow()
                end
            end
            return ""
        end
        isempty(line) || return _eye_parse_json_obj(line, "serve")
    end

    bin = _eye_bin_path()
    (isempty(bin) || !isfile(bin)) && error("palette-eye binary not found; set PALETTE_EYE_BIN or build runtime/eye/target/release/palette-eye")
    cmd = ignorestatus(Cmd(vcat(String[bin], args)))
    out_buf = IOBuffer()
    err_buf = IOBuffer()
    pipe_cmd = isempty(stdin_line) ?
        pipeline(cmd; stdout = out_buf, stderr = err_buf) :
        pipeline(cmd; stdin = IOBuffer(stdin_line * "\n"), stdout = out_buf, stderr = err_buf)
    proc = run(pipe_cmd)
    out_str = String(take!(out_buf))
    err_str = strip(String(take!(err_buf)))
    if !isempty(strip(out_str))
        return _eye_parse_json_obj(out_str, ctx)
    end
    detail = isempty(err_str) ? "exit code $(proc.exitcode)" : err_str
    error("palette-eye $ctx produced no JSON output ($detail)")
end

function _eye_data_dir()::String
    env_dir = strip(get(ENV, "PALETTE_EYE_DATA_DIR", ""))
    !isempty(env_dir) && return String(env_dir)
    return joinpath(homedir(), ".local", "share", "palette", "eye")
end

# ------------------------------------------------------------------------------
# Zero-Alloc Pure-Julia RGBA Pixel Diff Engine
# ------------------------------------------------------------------------------

"""
    _eye_diff_rgba_kernel(a, b, w, h, thresh) -> (changed, min_x, min_y, max_x, max_y)

Zero-allocation bitwise RGBA diff kernel over row-major `UInt32` pixel vectors.
Compares R, G, and B channels (`|Δc| > thresh`); returns `min_x/min_y/max_x/max_y`
0-indexed inclusive bounds (`max_x == -1` when identical).
"""
function _eye_diff_rgba_kernel(
    a::AbstractVector{UInt32},
    b::AbstractVector{UInt32},
    w::Int,
    h::Int,
    thresh::Int,
)::NTuple{5, Int}
    (w >= 0 && h >= 0) || throw(ArgumentError("dimensions must be non-negative, got ($w, $h)"))
    n = w * h
    length(a) == n || throw(ArgumentError("buffer a length $(length(a)) != w*h ($n)"))
    length(b) == n || throw(ArgumentError("buffer b length $(length(b)) != w*h ($n)"))
    n == 0 && return (0, 0, 0, -1, -1)

    changed = 0
    min_x = w
    min_y = h
    max_x = -1
    max_y = -1
    @inbounds for y in 0:(h - 1)
        row_off = y * w
        diff_mask = UInt32(0)
        @simd for x in 1:w
            diff_mask |= a[row_off + x] ⊻ b[row_off + x]
        end
        diff_mask == 0x00000000 && continue
        for x in 0:(w - 1)
            pa = a[row_off + x + 1]
            pb = b[row_off + x + 1]
            if pa != pb
                ra = Int(pa & 0x000000ff)
                rb = Int(pb & 0x000000ff)
                ga = Int((pa >> 8) & 0x000000ff)
                gb = Int((pb >> 8) & 0x000000ff)
                ba = Int((pa >> 16) & 0x000000ff)
                bb = Int((pb >> 16) & 0x000000ff)
                dr = ra >= rb ? (ra - rb) : (rb - ra)
                dg = ga >= gb ? (ga - gb) : (gb - ga)
                db = ba >= bb ? (ba - bb) : (bb - ba)
                if dr > thresh || dg > thresh || db > thresh
                    changed += 1
                    x < min_x && (min_x = x)
                    x > max_x && (max_x = x)
                    y < min_y && (min_y = y)
                    y > max_y && (max_y = y)
                end
            end
        end
    end
    return (changed, min_x, min_y, max_x, max_y)
end

"""
    eye_diff(a::AbstractVector{UInt32}, b::AbstractVector{UInt32}, w::Int, h::Int; threshold=8) -> EyeDiffResult
    eye_diff(cap1::EyeCaptureResult, cap2::EyeCaptureResult; threshold=8) -> EyeDiffResult

Compute changed pixel count, percentage, and 0-indexed tight bounding box `(x, y, w, h)`
between two tightly-packed RGBA buffers or mmap-backed `EyeCaptureResult` captures.
"""
function eye_diff(
    a::AbstractVector{UInt32},
    b::AbstractVector{UInt32},
    w::Int,
    h::Int;
    threshold::Int = 8,
)::EyeDiffResult
    threshold >= 0 || throw(ArgumentError("threshold must be non-negative, got $threshold"))
    t0 = time_ns()
    changed, min_x, min_y, max_x, max_y = _eye_diff_rgba_kernel(a, b, w, h, threshold)
    total = w * h
    pct = total == 0 ? 0.0 : (100.0 * changed / total)
    bbox = changed == 0 ? (0, 0, 0, 0) : (min_x, min_y, max_x - min_x + 1, max_y - min_y + 1)
    dt_ms = (time_ns() - t0) / 1.0e6
    return EyeDiffResult(changed, total, pct, bbox, dt_ms)
end

function eye_diff(
    cap1::EyeCaptureResult,
    cap2::EyeCaptureResult;
    threshold::Int = 8,
)::EyeDiffResult
    threshold >= 0 || throw(ArgumentError("threshold must be non-negative, got $threshold"))
    (cap1.width == cap2.width && cap1.height == cap2.height) ||
        throw(ArgumentError("capture dimension mismatch: ($(cap1.width),$(cap1.height)) vs ($(cap2.width),$(cap2.height))"))
    (cap1.width >= 0 && cap1.height >= 0) ||
        throw(ArgumentError("capture dimensions must be non-negative, got ($(cap1.width),$(cap1.height))"))
    (!isempty(cap1.raw_path) && isfile(cap1.raw_path)) ||
        throw(ArgumentError("cap1.raw_path missing or not found: $(repr(cap1.raw_path))"))
    (!isempty(cap2.raw_path) && isfile(cap2.raw_path)) ||
        throw(ArgumentError("cap2.raw_path missing or not found: $(repr(cap2.raw_path))"))

    npixels = Int64(cap1.width) * Int64(cap1.height)
    expected_bytes = npixels * Int64(4)
    sz1 = filesize(cap1.raw_path)
    sz2 = filesize(cap2.raw_path)
    sz1 == expected_bytes ||
        throw(ArgumentError("cap1 raw size $sz1 != expected $expected_bytes bytes for $(cap1.width)x$(cap1.height) RGBA"))
    sz2 == expected_bytes ||
        throw(ArgumentError("cap2 raw size $sz2 != expected $expected_bytes bytes for $(cap2.width)x$(cap2.height) RGBA"))

    t0 = time_ns()
    a = _open_readonly_mmap(cap1.raw_path, UInt32, (Int(npixels),), Int64(0))::Vector{UInt32}
    b = _open_readonly_mmap(cap2.raw_path, UInt32, (Int(npixels),), Int64(0))::Vector{UInt32}
    changed, min_x, min_y, max_x, max_y = _eye_diff_rgba_kernel(a, b, cap1.width, cap1.height, threshold)
    total = Int(npixels)
    pct = total == 0 ? 0.0 : (100.0 * changed / total)
    bbox = changed == 0 ? (0, 0, 0, 0) : (min_x, min_y, max_x - min_x + 1, max_y - min_y + 1)
    dt_ms = (time_ns() - t0) / 1.0e6
    return EyeDiffResult(changed, total, pct, bbox, dt_ms)
end

# ------------------------------------------------------------------------------
# Public Operator API (`Api.eye_*`)
# ------------------------------------------------------------------------------

"""
    eye_last_capture_sha256() -> String

Return the SHA-256 digest cached from the most recent `eye_capture` call (or `""`).
"""
eye_last_capture_sha256()::String = _EYE_LAST_CAPTURE_SHA[]

"""
    eye_status() -> EyeStatus

Query the `palette-eye` sidecar for desktop session, capture, portal, AT-SPI2,
dialog, clipboard backend availability, and current safety mode.
"""
function eye_status()::EyeStatus
    daemon_req = JSON.json(Dict{String, Any}("op" => "status"))
    d = _eye_invoke_json(String["status"]; use_daemon = true, daemon_line = daemon_req)
    return EyeStatus(
        _eye_sym(d, "session"),
        _eye_sym(d, "capture_backend"),
        _eye_bool(d, "portal_remote_desktop", false),
        _eye_str(d, "a11y_bus"),
        _eye_bool(d, "a11y_enabled", false),
        _eye_sym(d, "dialog_backend"),
        _eye_sym(d, "clipboard_backend"),
        _eye_sym(d, "mode", :M1_READ_ONLY),
        _eye_bool(d, "writes_armed", false),
    )
end

"""
    eye_clipboard_safe() -> EyeClipboardStatus

Inspect clipboard MIME types via `palette-eye clipboard-safe` (fail-closed on
binary, image, HTML, RTF, PDF, and file-URI clipboard payloads).
"""
function eye_clipboard_safe()::EyeClipboardStatus
    daemon_req = JSON.json(Dict{String, Any}("op" => "clipboard_safe"))
    d = _eye_invoke_json(String["clipboard-safe"]; use_daemon = true, daemon_line = daemon_req)
    return EyeClipboardStatus(
        _eye_bool(d, "safe_for_text_inject", false),
        _eye_str_vec(d, "mime_types"),
        _eye_str(d, "preserved_reason"),
    )
end

"""
    eye_windows() -> EyeWindowsResult

List KWin desktop windows via `palette-eye windows` (or `{"op":"windows"}` when
connected to the persistent daemon).
"""
function eye_windows()::EyeWindowsResult
    t0 = time_ns()
    daemon_req = JSON.json(Dict{String, Any}("op" => "windows"))
    d = _eye_invoke_json(String["windows"]; use_daemon = true, daemon_line = daemon_req)
    raw_windows = get(d, "windows", Any[])
    raw_windows isa AbstractVector ||
        error("palette-eye windows expected Array for field 'windows', got $(typeof(raw_windows))")
    windows = EyeWindow[]
    sizehint!(windows, length(raw_windows))
    for item in raw_windows
        push!(windows, _eye_parse_window(item))
    end
    return EyeWindowsResult(windows, _eye_float(d, "elapsed_ms", (time_ns() - t0) / 1.0e6))
end

"""
    eye_capture(; out_path="", raw=true, mode=:fullscreen, redact_rects=NTuple{4,Int}[], grid_out="", grid_step=100) -> EyeCaptureResult

Capture the desktop (`:fullscreen` or `:active`) via `palette-eye capture`, applying
any `(x, y, w, h)` redaction rectangles directly inside the sidecar before PNG encoding.
When `grid_out` is non-empty, requests a coordinate-grid overlay image at `grid_step` px.
Caches the returned 64-hex SHA-256 digest in `eye_last_capture_sha256()`.
"""
function eye_capture(;
    out_path::AbstractString = "",
    raw::Bool = true,
    mode::Symbol = :fullscreen,
    redact_rects::AbstractVector{NTuple{4, Int}} = NTuple{4, Int}[],
    grid_out::AbstractString = "",
    grid_step::Int = 100,
)::EyeCaptureResult
    mode in _EYE_VALID_CAPTURE_MODES ||
        throw(ArgumentError("unsupported capture mode: $(repr(mode)) (expected one of $(_EYE_VALID_CAPTURE_MODES))"))
    grid_step > 0 || throw(ArgumentError("grid_step must be positive, got $grid_step"))
    args = String["capture", "--mode", String(mode)]
    daemon_req = Dict{String, Any}("op" => "capture", "mode" => String(mode))
    out_s = String(out_path)
    if !isempty(out_s)
        push!(args, "--out", out_s)
        daemon_req["out_path"] = out_s
    end
    if raw
        raw_out = isempty(out_s) ?
            joinpath(_eye_data_dir(), "captures", "palette_eye_" * bytes2hex(sha256(string(uuid4())))[1:12] * ".rgba") :
            (splitext(out_s)[1] * ".rgba")
        push!(args, "--raw-out", raw_out)
        daemon_req["raw_out_path"] = raw_out
    end
    redact_strs = String[]
    for (rx, ry, rw, rh) in redact_rects
        (rw >= 0 && rh >= 0) ||
            throw(ArgumentError("redact rect width/height must be non-negative, got ($rx,$ry,$rw,$rh)"))
        rstr = "$rx,$ry,$rw,$rh"
        push!(args, "--redact", rstr)
        push!(redact_strs, rstr)
    end
    !isempty(redact_strs) && (daemon_req["redact"] = redact_strs)
    grid_out_s = String(grid_out)
    if !isempty(grid_out_s)
        push!(args, "--grid-out", grid_out_s, "--grid-step", string(grid_step))
        daemon_req["grid_out_path"] = grid_out_s
        daemon_req["grid_step"] = grid_step
    end
    d = _eye_invoke_json(args; use_daemon = true, daemon_line = JSON.json(daemon_req))
    res = EyeCaptureResult(
        _eye_str(d, "path"),
        _eye_str(d, "raw_path"),
        _eye_int(d, "width"),
        _eye_int(d, "height"),
        _eye_int(d, "bytes"),
        _eye_str(d, "sha256"),
        _eye_sym(d, "backend"),
        _eye_int(d, "redacted_count", 0),
        _eye_float(d, "elapsed_ms", 0.0),
        _eye_str(d, "grid_path", ""),
    )
    _eye_is_valid_sha256(res.sha256) && (_EYE_LAST_CAPTURE_SHA[] = res.sha256)
    return res
end

"""
    eye_grid(in_path::AbstractString; out_path="", step=100) -> EyeGridResult
    eye_grid(cap::EyeCaptureResult; out_path="", step=100) -> EyeGridResult

Render a labeled coordinate-grid overlay onto an existing screenshot PNG via
`palette-eye grid`. Defaults `out_path` to `<stem>_grid.png` alongside `in_path`.
"""
function eye_grid(
    in_path::AbstractString;
    out_path::AbstractString = "",
    step::Int = 100,
)::EyeGridResult
    in_s = String(in_path)
    isempty(strip(in_s)) && throw(ArgumentError("in_path must not be empty"))
    step > 0 || throw(ArgumentError("step must be positive, got $step"))
    out_s = isempty(out_path) ? (splitext(in_s)[1] * "_grid.png") : String(out_path)
    t0 = time_ns()
    args = String["grid", "--in", in_s, "--out", out_s, "--step", string(step)]
    daemon_req = JSON.json(Dict{String, Any}(
        "op" => "grid",
        "in_path" => in_s,
        "out_path" => out_s,
        "step" => step,
    ))
    d = _eye_invoke_json(args; use_daemon = true, daemon_line = daemon_req)
    return EyeGridResult(
        _eye_str(d, "path", out_s),
        _eye_int(d, "width"),
        _eye_int(d, "height"),
        _eye_int(d, "step", step),
        _eye_float(d, "elapsed_ms", (time_ns() - t0) / 1.0e6),
    )
end

function eye_grid(
    cap::EyeCaptureResult;
    out_path::AbstractString = "",
    step::Int = 100,
)::EyeGridResult
    return eye_grid(cap.path; out_path = out_path, step = step)
end

"""
    eye_tree(; app="", max_depth=3, max_nodes=256) -> EyeTreeResult

Fetch the AT-SPI2 accessibility tree snapshot from `palette-eye tree`.
"""
function eye_tree(;
    app::AbstractString = "",
    max_depth::Int = 3,
    max_nodes::Int = 256,
)::EyeTreeResult
    max_depth >= 0 || throw(ArgumentError("max_depth must be non-negative, got $max_depth"))
    max_nodes >= 0 || throw(ArgumentError("max_nodes must be non-negative, got $max_nodes"))
    args = String["tree", "--max-depth", string(max_depth), "--max-nodes", string(max_nodes)]
    app_s = String(app)
    !isempty(app_s) && push!(args, "--app", app_s)
    d = _eye_invoke_json(args)
    raw_nodes = get(d, "nodes", Any[])
    raw_nodes isa AbstractVector || error("palette-eye tree expected Array for field 'nodes', got $(typeof(raw_nodes))")
    nodes = EyeNode[]
    sizehint!(nodes, length(raw_nodes))
    for item in raw_nodes
        push!(nodes, _eye_parse_node(item))
    end
    return EyeTreeResult(
        _eye_str(d, "bus_address"),
        _eye_bool(d, "a11y_enabled", false),
        _eye_str_vec(d, "apps"),
        nodes,
        _eye_float(d, "elapsed_ms", 0.0),
    )
end

"""
    eye_center(n::EyeNode) -> Tuple{Int, Int}

Return the center screen coordinates `(n.x + n.w ÷ 2, n.y + n.h ÷ 2)` of `n`.
"""
eye_center(n::EyeNode)::Tuple{Int, Int} = (n.x + n.w ÷ 2, n.y + n.h ÷ 2)

"""
    eye_find(query; role="", app="", include_sensitive=false, tree=nothing) -> Vector{EyeNode}

Search accessibility nodes ranked deterministically (exact name match > prefix > substring).
Password / sensitive widgets (`node.sensitive == true`) are excluded unless `include_sensitive=true`.
"""
function eye_find(
    query::AbstractString;
    role::AbstractString = "",
    app::AbstractString = "",
    include_sensitive::Bool = false,
    tree::Union{Nothing, EyeTreeResult} = nothing,
)::Vector{EyeNode}
    t = tree === nothing ? eye_tree(; app = app) : tree
    q = lowercase(strip(String(query)))
    rf = lowercase(strip(String(role)))
    af = lowercase(strip(String(app)))

    scored = Tuple{Int, Int, String, String, String, EyeNode}[]
    for n in t.nodes
        (!include_sensitive && n.sensitive) && continue
        (!isempty(af) && !occursin(af, lowercase(n.app))) && continue
        (!isempty(rf) && !occursin(rf, lowercase(n.role))) && continue
        tier = if isempty(q)
            0
        else
            nl = lowercase(n.name)
            if nl == q
                1
            elseif startswith(nl, q)
                2
            elseif occursin(q, nl)
                3
            else
                continue
            end
        end
        push!(scored, (tier, ncodeunits(n.name), n.name, n.app, n.id, n))
    end
    sort!(scored; by = x -> (x[1], x[2], x[3], x[4], x[5]))
    out = EyeNode[]
    sizehint!(out, length(scored))
    for item in scored
        push!(out, item[6])
    end
    return out
end

"""
    eye_act(kind::Symbol; x=0, y=0, dx=0, dy=0, text="", keys="", capture_sha256="", reason="", armed=false, confirm=:kdialog, ledger_path="") -> EyeActionReceipt

Dispatch a guarded desktop input action to `palette-eye`. Performs fail-closed
Julia-side validation BEFORE touching the sidecar:
- Rejects unsupported `kind` / `confirm` with `ArgumentError`.
- Refuses unarmed writes (`!armed || ENV["PALETTE_EYE_WRITES"] != "1"`) unless
  `confirm === :dry_run` (`status="DENIED_READ_ONLY"`, `executed=false`).
- Refuses missing, truncated, or non-lowercase-hex `capture_sha256`
  (`status="DENIED_NO_OBSERVATION"`, `executed=false`).
"""
function eye_act(
    kind::Symbol;
    x::Int = 0,
    y::Int = 0,
    dx::Int = 0,
    dy::Int = 0,
    text::AbstractString = "",
    keys::AbstractString = "",
    capture_sha256::AbstractString = "",
    reason::AbstractString = "",
    armed::Bool = false,
    confirm::Symbol = :kdialog,
    ledger_path::AbstractString = "",
    target_app::AbstractString = "",
)::EyeActionReceipt
    kind in _EYE_VALID_ACTION_KINDS ||
        throw(ArgumentError("unsupported eye_act kind: $(repr(kind)) (expected one of $(_EYE_VALID_ACTION_KINDS))"))
    confirm in _EYE_VALID_CONFIRM_MODES ||
        throw(ArgumentError("unsupported confirm mode: $(repr(confirm)) (expected one of $(_EYE_VALID_CONFIRM_MODES))"))

    t0 = time_ns()
    sha_s = String(capture_sha256)
    reason_s = String(reason)

    env_armed = get(ENV, "PALETTE_EYE_WRITES", "") == "1"
    if confirm !== :dry_run && (!armed || !env_armed)
        return EyeActionReceipt(
            false,
            _eye_receipt_id(),
            _eye_utc_now(),
            kind,
            x,
            y,
            sha_s,
            reason_s,
            "DENIED_READ_ONLY",
            false,
            (time_ns() - t0) / 1.0e6,
            "",
        )
    end

    if !_eye_is_valid_sha256(sha_s)
        return EyeActionReceipt(
            false,
            _eye_receipt_id(),
            _eye_utc_now(),
            kind,
            x,
            y,
            sha_s,
            reason_s,
            "DENIED_NO_OBSERVATION",
            false,
            (time_ns() - t0) / 1.0e6,
            "",
        )
    end

    eff_ledger = isempty(ledger_path) ? _EYE_DAEMON_CONFIG[].ledger_path : String(ledger_path)
    key_list = isempty(strip(keys)) ? String[] :
        String[String(strip(tok)) for tok in split(keys, r"[,+]") if !isempty(strip(tok))]
    req = Dict{String, Any}(
        "op" => "act",
        "kind" => String(kind),
        "x" => x,
        "y" => y,
        "dx" => dx,
        "dy" => dy,
        "text" => String(text),
        "keys" => key_list,
        "capture_sha256" => sha_s,
        "reason" => reason_s,
        "armed" => armed,
        "confirm_mode" => String(confirm),
        "ledger_path" => isempty(eff_ledger) ? nothing : eff_ledger,
        "target_app" => String(target_app),
    )
    d = _eye_invoke_json(String["act"]; stdin_line = JSON.json(req), use_daemon = true)
    return EyeActionReceipt(
        _eye_bool(d, "ok", false),
        _eye_str(d, "id"),
        _eye_str(d, "ts_utc"),
        _eye_sym(d, "kind", kind),
        _eye_int(d, "x", x),
        _eye_int(d, "y", y),
        _eye_str(d, "capture_sha256", sha_s),
        _eye_str(d, "reason", reason_s),
        _eye_str(d, "status", "UNKNOWN"),
        _eye_bool(d, "executed", false),
        _eye_float(d, "elapsed_ms", (time_ns() - t0) / 1.0e6),
        _eye_str(d, "suggest_caveat", ""),
    )
end

"""
    eye_focus(query::AbstractString; capture_sha256="", reason="", armed=false, confirm=:kdialog, ledger_path="", target_app="") -> EyeActionReceipt

Focus a KWin window matching `query` by delegating to `eye_act(:focus; ...)`, inheriting
all fail-closed safety rails (M1 read-only default, Observe-First `capture_sha256`,
approval mode, and JSONL ledger).
"""
function eye_focus(
    query::AbstractString;
    capture_sha256::AbstractString = "",
    reason::AbstractString = "",
    armed::Bool = false,
    confirm::Symbol = :kdialog,
    ledger_path::AbstractString = "",
    target_app::AbstractString = "",
)::EyeActionReceipt
    q_s = String(query)
    eff_reason = isempty(reason) ? "Focus window matching '$q_s'" : String(reason)
    return eye_act(
        :focus;
        text = q_s,
        capture_sha256 = capture_sha256,
        reason = eff_reason,
        armed = armed,
        confirm = confirm,
        ledger_path = ledger_path,
        target_app = target_app,
    )
end
