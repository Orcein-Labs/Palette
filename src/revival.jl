# Revival: what a new kernel can truthfully bring back of the one before it.
#
# After each completed call, while the model reads the reply, the kernel
# writes a snapshot of its state to the host's state directory. When a kernel
# stops (a call that never yields, a crash, a harness restart) the next kernel
# revives from the last snapshot, which is the state at the end of the last
# call that completed:
#
# - definitions (functions, methods, types, macros, `using`/`import`) are
#   rebuilt by evaluating their source again, never deserialized, and then
#   checked against what the old kernel had;
# - data bindings are deserialized, in groups that keep shared references
#   shared, only when Julia, the packages and every user type they use are
#   unchanged;
# - closures and anonymous functions are data too: Serialization carries a
#   closure's own type and method, and its captured values are checked like
#   any struct's fields;
# - everything else (tasks, processes, IO, pointers, values built from an
#   earlier version of a type) is reported lost, with the code that made it.
#
# Nothing is reported restored unless it is the same value or the same
# definition. Anything uncertain is reported as such, or as lost.

using Serialization

const STATE_DIR = Ref("")

function effective_state_dir(; create::Bool=false)
    sd = STATE_DIR[]
    root = private_lab_root()
    if !isempty(sd)
        if root !== nothing
            _assert_within_private_root(sd, "STATE_DIR")
            create && _ensure_private_dir!(sd)
        elseif create
            mkpath(sd)
        end
        return sd
    end
    if root !== nothing
        priv_state = joinpath(root, "state")
        create && _ensure_private_dir!(priv_state)
        return priv_state
    end
    return ""
end

read_json(path) = JSON.parse(read(path, String); dicttype=Dict{String, Any})
file_sha(path) = bytes2hex(open(sha256, path))
const REVIVAL_FORMAT = 2
# Per binding (or group of bindings sharing data) and per snapshot; the
# environment can lower them, as the tests do.
const DEFAULT_MAX_BINDING_BYTES = 16 * 1024 * 1024
const DEFAULT_MAX_SIDECAR_BYTES = 512 * 1024 * 1024
const DEFAULT_MAX_SIDECAR_TOTAL_BYTES = 1024 * 1024 * 1024

max_binding_bytes() = parse(Int, get(ENV, "PALETTE_STATE_MAX_BINDING_BYTES", string(DEFAULT_MAX_BINDING_BYTES)))
max_snapshot_bytes() = parse(Int, get(ENV, "PALETTE_STATE_MAX_BYTES", string(128 * 1024 * 1024)))
function max_sidecar_bytes()
    if haskey(ENV, "PALETTE_STATE_MAX_SIDECAR_BYTES")
        return parse(Int, ENV["PALETTE_STATE_MAX_SIDECAR_BYTES"])
    end
    # Preserve strict drop-behavior when a caller explicitly lowers the per-binding
    # cap below the 16 MiB default without setting a sidecar cap.
    if haskey(ENV, "PALETTE_STATE_MAX_BINDING_BYTES") && max_binding_bytes() < DEFAULT_MAX_BINDING_BYTES
        return 0
    end
    return DEFAULT_MAX_SIDECAR_BYTES
end
max_sidecar_total_bytes() = parse(Int, get(ENV, "PALETTE_STATE_MAX_SIDECAR_TOTAL_BYTES", string(DEFAULT_MAX_SIDECAR_TOTAL_BYTES)))
const MAX_RECIPE_CHARS = 240

# Definition statements from every call, in order: what a new kernel
# evaluates again. Whole calls are never replayed, only these forms.
const DEFINITION_LOG = Vector{Dict{String, Any}}()
const QUARANTINED_PACKAGES = Dict{String, String}()
# Files each call named (see note_file!), so a restored value computed from a
# file that has since changed can be reported stale.
const CALL_FILES = Dict{Int, Vector{Tuple{String, Tuple{Float64, Int}}}}()
# ENV as the kernel found it; a snapshot records what calls changed.
const INITIAL_ENV = Ref{Dict{String, String}}(Dict{String, String}())
# What the first call after a revival is told.
const REVIVAL_REPORT = Ref("")
const REVIVAL_OBSERVATION = Ref{Dict{String, Any}}(Dict(
    "state" => "fresh_empty_world",
    "states" => ["fresh_empty_world"],
    "dropped_processes" => String[],
    "dropped_process_count" => 0,
    "quarantined" => String[],
    "quarantined_count" => 0,
    "summary_mode" => "full",
    "elapsed_ms" => nothing,
))
const REVIVAL_MODE = Ref{Union{Nothing, Symbol}}(nothing)
const REVIVAL_SUMMARY_MODE = Ref{Union{Nothing, Symbol}}(nothing)
const LAZY_REVIVAL_MANIFEST = Ref{Union{Nothing, Dict{String, Any}}}(nothing)

function revival_mode()::Symbol
    override = REVIVAL_MODE[]
    override !== nothing && return override
    raw = lowercase(strip(get(ENV, "PALETTE_REVIVAL_MODE", "eager")))
    return raw == "lazy" ? :lazy : :eager
end

function revival_mode!(mode::Union{Symbol, AbstractString})::Symbol
    sym = Symbol(lowercase(strip(String(mode))))
    sym in (:eager, :lazy) || throw(ArgumentError("revival_mode! expects :eager or :lazy, got $(repr(mode))"))
    REVIVAL_MODE[] = sym
    return sym
end

function _normalize_revival_summary_mode(mode::Union{Symbol, AbstractString})::Symbol
    sym = Symbol(lowercase(strip(String(mode))))
    sym in (:full, :compact) || throw(ArgumentError("revival_summary must be :full or :compact, got $(repr(mode))"))
    return sym
end

function _workspace_revival_summary_setting()::Union{Nothing, Symbol}
    ws = WORKSPACE_ROOT[]
    isempty(ws) && return nothing
    for rel in (joinpath(".palette", "settings.json"), joinpath(".palette", "config.json"), joinpath(".palette", "revival.json"))
        p = joinpath(ws, rel)
        isfile(p) || continue
        cfg = try
            read_json(p)
        catch
            nothing
        end
        cfg isa AbstractDict || continue
        raw = get(cfg, "revival_summary", nothing)
        raw === nothing && continue
        (raw isa AbstractString && isempty(strip(raw))) && continue
        return _normalize_revival_summary_mode(raw isa Symbol ? raw : string(raw))
    end
    return nothing
end

function revival_summary_mode()::Symbol
    override = REVIVAL_SUMMARY_MODE[]
    override !== nothing && return override
    raw = strip(get(ENV, "PALETTE_REVIVAL_SUMMARY", ""))
    isempty(raw) || return _normalize_revival_summary_mode(raw)
    ws_setting = _workspace_revival_summary_setting()
    ws_setting !== nothing && return ws_setting
    return :full
end

function revival_summary_mode!(mode::Union{Symbol, AbstractString})::Symbol
    sym = _normalize_revival_summary_mode(mode)
    REVIVAL_SUMMARY_MODE[] = sym
    return sym
end
revival_summary_mode!(::Nothing) = (REVIVAL_SUMMARY_MODE[] = nothing; revival_summary_mode())

@inline function _is_completed_process_handle(@nospecialize(v))::Bool
    (v isa Base.Process || v isa Base.ProcessChain) || return false
    return try
        Base.process_exited(v) || !Base.process_running(v)
    catch
        false
    end
end

"""
    Palette.prune_completed_processes!(mod::Module=get_kernel_state().eval_module) -> Vector{String}

Drop non-const exited `Base.Process` / `Base.ProcessChain` bindings in `mod`
(resetting them to `nothing` and clearing tracking metadata) while leaving
still-running process handles untouched. Returns sorted dropped binding names.
"""
function prune_completed_processes!(mod::Module=get_kernel_state().eval_module)::Vector{String}
    dropped = String[]
    state = GLOBAL_STATE[]
    is_session_mod = state !== nothing && mod === state.eval_module
    for sym in sort!(Base.invokelatest(names, mod; all=true, imported=false))
        sym in KERNEL_BINDINGS && continue
        startswith(string(sym), '#') && continue
        latest_isdefined(mod, sym) || continue
        v = latest_global(mod, sym)
        _is_completed_process_handle(v) || continue
        Base.invokelatest(isconst, mod, sym) && continue
        try
            Core.eval(mod, Expr(:global, Expr(:(=), sym, QuoteNode(nothing))))
            push!(dropped, string(sym))
            if is_session_mod
                delete!(BINDING_SEEN, sym)
                delete!(BINDING_ORIGINS, sym)
                delete!(BINDING_IDENTITIES, sym)
                delete!(state.variables, string(sym))
            end
        catch
        end
    end
    return dropped
end

# Disk-backed read-only mmap bindings: stored in the manifest as tiny metadata
# recipes (path, eltype, dims, offset, stamp) instead of serializing raw array
# bytes, so multi-gigabyte read-only matrices revive cleanly with zero snapshot bloat.
const MMAP_PKG = Base.PkgId(Base.UUID("a63ad114-7e13-5084-954f-fe012c677804"), "Mmap")
const MMAP_BINDINGS = Dict{Symbol, Dict{String, Any}}()

const _MMAP_PRIMITIVE_TYPES = Dict{String, DataType}(
    "Bool" => Bool,
    "Int8" => Int8, "Int16" => Int16, "Int32" => Int32, "Int64" => Int64, "Int128" => Int128,
    "UInt8" => UInt8, "UInt16" => UInt16, "UInt32" => UInt32, "UInt64" => UInt64, "UInt128" => UInt128,
    "Float16" => Float16, "Float32" => Float32, "Float64" => Float64,
    "ComplexF16" => ComplexF16, "ComplexF32" => ComplexF32, "ComplexF64" => ComplexF64,
)

function _mmap_type_tag(::Type{T}) where {T}
    for (k, v) in _MMAP_PRIMITIVE_TYPES
        v === T && return k
    end
    return string(T)
end

function _mmap_resolve_type(mod::Module, tag::AbstractString)
    t = get(_MMAP_PRIMITIVE_TYPES, String(tag), nothing)
    t !== nothing && return t
    ex = Meta.parse(String(tag))
    val = try
        Base.invokelatest(Core.eval, mod, ex)
    catch
        Base.invokelatest(Core.eval, Base, ex)
    end
    (val isa DataType && isbitstype(val)) || error("unsupported mmap element type: $tag")
    return val
end

function _open_readonly_mmap(path::AbstractString, ::Type{T}, dims::Tuple{Vararg{Int}}, offset::Int64) where {T}
    isbitstype(T) || throw(ArgumentError("bind_mmap requires an isbits element type, got $T"))
    offset >= 0 || throw(ArgumentError("bind_mmap offset must be non-negative, got $offset"))
    all(d -> d >= 0, dims) || throw(ArgumentError("bind_mmap dims must be non-negative, got $dims"))
    isfile(path) || throw(ArgumentError("bind_mmap backing file does not exist: $path"))
    nelems = isempty(dims) ? Int64(1) : prod(Int64, dims)
    needed = offset + Int64(sizeof(T)) * nelems
    actual = filesize(path)
    actual >= needed || throw(ArgumentError("bind_mmap file $path has $actual bytes, need at least $needed bytes for Array{$T}$dims at offset $offset"))
    mmap_mod = Base.require(MMAP_PKG)
    return open(path, "r") do io
        Base.invokelatest(mmap_mod.mmap, io, Array{T, length(dims)}, dims, offset; grow=false)
    end
end

"""
    bind_mmap(name::Symbol, path::AbstractString, ::Type{T}, dims::Tuple; offset::Integer=0)

Memory-map `path` read-only as `Array{T, N}` with dimensions `dims` starting at
byte `offset`, bind it to `name` in the session module, and register a tiny
revival recipe so the array is automatically re-mmapped after kernel revival
without writing array bytes into the snapshot.
"""
function bind_mmap(name::Symbol, path::AbstractString, ::Type{T}, dims::Tuple{Vararg{Integer}}; offset::Integer=0) where {T}
    abs_path = abspath(String(path))
    dims_i = Tuple(Int.(dims))
    off_i = Int64(offset)
    arr = _open_readonly_mmap(abs_path, T, dims_i, off_i)
    mod = get_kernel_state().eval_module
    Core.eval(mod, Expr(:global, Expr(:(=), name, QuoteNode(arr))))
    MMAP_BINDINGS[name] = Dict{String, Any}(
        "path" => abs_path,
        "eltype" => _mmap_type_tag(T),
        "dims" => Int[dims_i...],
        "offset" => off_i,
        "objectid" => objectid(arr),
        "stamp" => collect(file_stamp(abs_path)),
    )
    return arr
end
bind_mmap(name::Symbol, path::AbstractString, ::Type{T}, len::Integer; offset::Integer=0) where {T} =
    bind_mmap(name, path, T, (Int(len),); offset)

# --- persistent pinned large-tensor cache --------------------------------

const _PINNED_CACHE_MISS = gensym(:pinned_cache_miss)

function default_pinned_cache_dir()
    root = private_lab_root()
    if root !== nothing
        custom = strip(get(ENV, "PALETTE_PINNED_CACHE_DIR", ""))
        dir = isempty(custom) ? joinpath(root, "pinned_cache") : abspath(expanduser(custom))
        return _assert_within_private_root(dir, "pinned_cache")
    end
    custom = strip(get(ENV, "PALETTE_PINNED_CACHE_DIR", ""))
    if !isempty(custom)
        return abspath(expanduser(custom))
    end
    ws = WORKSPACE_ROOT[]
    if !isempty(ws) && isdir(ws)
        return joinpath(ws, ".palette", "pinned_cache")
    end
    sd = STATE_DIR[]
    if !isempty(sd) && isdir(sd)
        return joinpath(sd, "pinned_cache")
    end
    return joinpath(tempdir(), "palette_pinned_cache")
end

function _pinned_cache_filename(key::Union{Symbol, AbstractString})
    raw = String(key)
    isempty(raw) && throw(ArgumentError("cache key must not be empty"))
    safe = replace(raw, r"[^A-Za-z0-9._-]" => "_")
    length(safe) > 64 && (safe = first(safe, 64))
    tag = first(bytes2hex(sha256(raw)), 16)
    return "$(safe)_$(tag).jls"
end

function _pinned_cache_path(key::Union{Symbol, AbstractString}, dir::AbstractString)
    return joinpath(String(dir), _pinned_cache_filename(key))
end

function _read_pinned_cache(path::String)
    isfile(path) || return _PINNED_CACHE_MISS
    state = GLOBAL_STATE[]
    state !== nothing && sync_kernel_modules_to_main!(state.eval_module)
    try
        return open(path, "r") do io
            Base.invokelatest(deserialize, io)
        end
    catch
        return _PINNED_CACHE_MISS
    end
end

"""
    pin_cache!(key, val; dir=default_pinned_cache_dir()) -> val

Persist `val` atomically to a `.jls` file under `dir` (defaulting to
`<workspace>/.palette/pinned_cache` or a temp fallback) so large models and
cached tensors survive kernel restarts and timeouts without hitting snapshot limits.
"""
function pin_cache!(key::Union{Symbol, AbstractString}, val; dir::AbstractString=default_pinned_cache_dir())
    cache_dir = String(dir)
    if is_private_mode()
        _ensure_private_dir!(cache_dir)
    else
        mkpath(cache_dir)
    end
    path = _pinned_cache_path(key, cache_dir)
    tmp = path * ".tmp." * string(getpid()) * "." * string(uuid4())
    try
        open(tmp, "w") do io
            Base.invokelatest(serialize, io, val)
        end
        _enforce_private_file_perms!(tmp)
        Base.Filesystem.rename(tmp, path)
        _enforce_private_file_perms!(path)
    catch
        rm(tmp; force=true)
        rethrow()
    end
    return val
end

"""
    get_cache(key; default=nothing, dir=default_pinned_cache_dir())

Load the value previously pinned under `key` from `dir`, or return `default`
if no readable entry exists.
"""
function get_cache(key::Union{Symbol, AbstractString}; default=nothing, dir::AbstractString=default_pinned_cache_dir())
    path = _pinned_cache_path(key, dir)
    val = _read_pinned_cache(path)
    return val === _PINNED_CACHE_MISS ? default : val
end

"""
    cache_get!(builder::Function, key; dir=default_pinned_cache_dir())

Return the pinned cached value for `key` if present on disk; otherwise invoke
`builder()`, persist the result with `pin_cache!`, and return it.
"""
function cache_get!(builder::Function, key::Union{Symbol, AbstractString}; dir::AbstractString=default_pinned_cache_dir())
    path = _pinned_cache_path(key, dir)
    val = _read_pinned_cache(path)
    val !== _PINNED_CACHE_MISS && return val
    built = builder()
    pin_cache!(key, built; dir=dir)
    return built
end

"""
    clear_cache!(; key=nothing, dir=default_pinned_cache_dir()) -> Int
    clear_cache!(key; dir=default_pinned_cache_dir()) -> Int

Remove either a single pinned cache entry (`key`) or all `.jls` entries in `dir`.
Returns the number of cache files removed.
"""
function clear_cache!(; key::Union{Nothing, Symbol, AbstractString}=nothing, dir::AbstractString=default_pinned_cache_dir())
    cache_dir = String(dir)
    isdir(cache_dir) || return 0
    if key !== nothing
        path = _pinned_cache_path(key, cache_dir)
        isfile(path) || return 0
        rm(path; force=true)
        return 1
    end
    removed = 0
    for f in readdir(cache_dir)
        endswith(f, ".jls") || continue
        rm(joinpath(cache_dir, f); force=true)
        removed += 1
    end
    return removed
end

clear_cache!(key::Union{Symbol, AbstractString}; dir::AbstractString=default_pinned_cache_dir()) =
    clear_cache!(; key=key, dir=dir)

# --- first-class non-serialized RAM pins with pure constructor recipes ---

mutable struct PinnedEntry
    name::Symbol
    fn::Union{Nothing, Function}
    has_value::Bool
    value::Any
    source::Union{Nothing, String}
    expr_hex::Union{Nothing, String}
    call::Int
end

const PIN_REGISTRY = Dict{Symbol, PinnedEntry}()

(p::PinnedRef)() = _pin_get(p.name)

function Base.show(io::IO, p::PinnedRef)
    entry = get(PIN_REGISTRY, p.name, nothing)
    if entry === nothing
        print(io, "PinnedRef(:", p.name, ", unpinned)")
    elseif entry.has_value
        print(io, "PinnedRef(:", p.name, ", loaded=true)")
    else
        print(io, "PinnedRef(:", p.name, ", loaded=false)")
    end
end

function _is_pin_callee(ex)::Bool
    ex === :pin && return true
    if ex isa Expr && ex.head === :. && length(ex.args) == 2
        rhs = ex.args[2]
        return rhs === :pin || (rhs isa QuoteNode && rhs.value === :pin)
    end
    return false
end

function _pin_call_name(call_ex::Expr)
    call_ex.head === :call && !isempty(call_ex.args) && _is_pin_callee(call_ex.args[1]) || return nothing
    for a in call_ex.args[2:end]
        a isa Expr && a.head === :parameters && continue
        a isa Expr && a.head === :kw && continue
        a isa QuoteNode && a.value isa Symbol && return a.value
    end
    return nothing
end

function _lambda_line(lam::Expr, fallback_line::Int)::Int
    length(lam.args) >= 2 || return fallback_line
    body = lam.args[2]
    if body isa Expr && body.head === :block
        for a in body.args
            a isa LineNumberNode && return a.line
        end
    end
    return fallback_line
end

function _is_zero_arg_lambda(ex)::Bool
    ex isa Expr && ex.head === :(->) && length(ex.args) == 2 || return false
    params = ex.args[1]
    return params isa Expr && params.head === :tuple && isempty(params.args)
end

function _find_pin_lambda(root_ex, target_name::Symbol, target_line::Int)::Union{Nothing, Expr}
    best_prio = typemax(Int)
    best_lam = nothing
    function consider(prio::Int, lam::Expr)
        if prio < best_prio
            best_prio = prio
            best_lam = lam
        end
    end
    function walk(node, line::Int)
        if node isa LineNumberNode
            return node.line
        end
        node isa Expr || return line
        if node.head === :do && length(node.args) == 2 && node.args[1] isa Expr &&
           _is_pin_callee(node.args[1].args[1]) && _is_zero_arg_lambda(node.args[2])
            lam = node.args[2]::Expr
            cname = _pin_call_name(node.args[1])
            lline = _lambda_line(lam, line)
            line_ok = target_line <= 0 || lline == target_line
            if cname === target_name && line_ok
                consider(1, lam)
            elseif cname === target_name
                consider(2, lam)
            elseif cname === nothing && line_ok
                consider(3, lam)
            end
        elseif node.head === :call && !isempty(node.args) && _is_pin_callee(node.args[1])
            cname = _pin_call_name(node)
            for a in node.args[2:end]
                if _is_zero_arg_lambda(a)
                    lam = a::Expr
                    lline = _lambda_line(lam, line)
                    line_ok = target_line <= 0 || lline == target_line
                    if cname === target_name && line_ok
                        consider(1, lam)
                    elseif cname === target_name
                        consider(2, lam)
                    elseif cname === nothing && line_ok
                        consider(3, lam)
                    end
                end
            end
        elseif _is_zero_arg_lambda(node) && target_line > 0
            lline = _lambda_line(node, line)
            lline == target_line && consider(4, node)
        end
        for a in node.args
            line = walk(a, line)
        end
        return line
    end
    walk(root_ex, 1)
    return best_lam
end

function _literal_capture_expr(val)
    if val === nothing || val === missing || val isa Bool || val isa Char ||
       val isa Union{Int8, Int16, Int32, Int64, UInt8, UInt16, UInt32, UInt64, Float16, Float32, Float64, String}
        return (true, val)
    elseif val isa Symbol
        return (true, QuoteNode(val))
    elseif val isa Tuple
        args = Any[]
        for item in val
            ok, ex = _literal_capture_expr(item)
            ok || return (false, nothing)
            push!(args, ex)
        end
        return (true, Expr(:tuple, args...))
    elseif val isa NamedTuple
        assigns = Any[]
        for (k, v) in pairs(val)
            ok, ex = _literal_capture_expr(v)
            ok || return (false, nothing)
            push!(assigns, Expr(:(=), k, ex))
        end
        return (true, Expr(:tuple, assigns...))
    end
    return (false, nothing)
end

function _module_rel_path(owner::Module, eval_mod::Module)
    owner === eval_mod && return nothing
    parts = Symbol[]
    cur = owner
    while cur !== eval_mod
        parent = parentmodule(cur)
        (parent === cur || cur in (Main, Core, Base)) && break
        pushfirst!(parts, nameof(cur))
        cur = parent
    end
    if cur === eval_mod && !isempty(parts)
        return foldl((a, b) -> Expr(:., a, QuoteNode(b)), parts[2:end]; init=parts[1])
    end
    full = fullname(owner)
    return foldl((a, b) -> Expr(:., a, QuoteNode(b)), full[2:end]; init=full[1])
end

function _extract_pin_recipe(fn::Function, name::Symbol)
    state = GLOBAL_STATE[]
    eval_mod = state === nothing ? Main : state.eval_module
    fn_sym = nameof(fn)
    nf = nfields(fn)

    # Named 0-arg function (not a generated closure `#...`) with zero captured state
    if !startswith(string(fn_sym), '#') && nf == 0
        owner = parentmodule(fn)
        mod_path = _module_rel_path(owner, eval_mod)
        callee = mod_path === nothing ? fn_sym : Expr(:., mod_path, QuoteNode(fn_sym))
        thunk = Expr(:->, Expr(:tuple), Expr(:call, callee))
        hex = round_trips(thunk) ? nothing : expr_hex(thunk)
        return string(thunk), hex
    end

    ms = try Base.invokelatest(methods, fn) catch; () end
    m = isempty(ms) ? nothing : first(ms)
    target_line = m === nothing ? 0 : Int(m.line)
    target_file = m === nothing ? "" : string(m.file)

    lam = nothing
    # When fn was defined on disk (e.g. include(...) or test files), prefer that file;
    # otherwise (in-turn "call N" code) check the active statement AST first.
    if !isempty(target_file) && isfile(target_file)
        parsed = try _try_parseall(read(target_file, String); filename=target_file) catch; nothing end
        parsed === nothing || (lam = _find_pin_lambda(parsed, name, target_line))
    end
    if lam === nothing
        stmt = get(task_local_storage(), :palette_current_stmt, nothing)
        stmt === nothing || (lam = _find_pin_lambda(stmt, name, target_line))
    end
    if lam === nothing && startswith(target_file, "call ") && state !== nothing
        cnum = tryparse(Int, target_file[6:end])
        rec = cnum === nothing ? nothing : _history_entry(state, cnum)
        if rec !== nothing
            parsed = _try_parseall(rec.code; filename=target_file)
            parsed === nothing || (lam = _find_pin_lambda(parsed, name, target_line))
        end
    end
    lam === nothing && return nothing, nothing

    thunk = clean_statement(deepcopy(lam))
    if nf > 0
        fnames = fieldnames(typeof(fn))
        bindings = Expr[]
        for i in 1:nf
            isdefined(fn, i) || return (nothing, nothing)
            raw = getfield(fn, i)
            val = if raw isa Core.Box
                isdefined(raw, :contents) || return (nothing, nothing)
                raw.contents
            else
                raw
            end
            ok, lit_ex = _literal_capture_expr(val)
            ok || return (nothing, nothing)
            push!(bindings, Expr(:(=), fnames[i], lit_ex))
        end
        thunk = Expr(:let, Expr(:block, bindings...), thunk)
    end
    hex = round_trips(thunk) ? nothing : expr_hex(thunk)
    return string(thunk), hex
end

function _eval_pin_recipe(entry::PinnedEntry)::Function
    (entry.source === nothing && entry.expr_hex === nothing) &&
        error("pinned entry :$(entry.name) has no constructor recipe to reconstruct after revival")
    ex = if entry.expr_hex !== nothing
        deserialize(IOBuffer(hex2bytes(entry.expr_hex)))
    else
        Meta.parse(entry.source)
    end
    mod = get_kernel_state().eval_module
    fn = Base.invokelatest(Core.eval, mod, ex)
    fn isa Function || error("pinned constructor recipe for :$(entry.name) did not evaluate to a Function")
    return fn
end

function _pin_get(name::Symbol)
    entry = get(PIN_REGISTRY, name, nothing)
    entry === nothing && error("no pinned entry named :$name")
    entry.has_value && return entry.value
    fn = entry.fn
    if fn === nothing
        fn = _eval_pin_recipe(entry)
        entry.fn = fn
    end
    val = Base.invokelatest(fn)
    entry.value = val
    entry.has_value = true
    return val
end

"""
    pin(fn::Function, name::Symbol; lazy=false) -> PinnedRef
    pin(name::Symbol)

Store a large read-only artifact under `name` inside Palette's non-serialized
pin store (`0` bytes in snapshot bindings) while persisting its pure
constructor recipe in the revival manifest.

- `acc = Api.pin(:name) do ... end` registers `:name` and returns a callable
  accessor `acc` (`acc()` returns the value).
- `Api.pin(:name)` returns the pinned value directly; after kernel restart or
  revival (or when created with `lazy=true`), calling either `acc()` or
  `Api.pin(:name)` lazily reconstructs and caches the value on first access.
"""
function pin(fn::Function, name::Symbol; lazy::Bool=false)
    isempty(string(name)) && throw(ArgumentError("pin name must not be empty"))
    source, hex = _extract_pin_recipe(fn, name)
    call = next_call()
    entry = PinnedEntry(name, fn, false, nothing, source, hex, call)
    if !lazy
        val = Base.invokelatest(fn)
        entry.value = val
        entry.has_value = true
    end
    PIN_REGISTRY[name] = entry
    return PinnedRef(name)
end
pin(name::Symbol, fn::Function; lazy::Bool=false) = pin(fn, name; lazy)
pin(name::Symbol) = _pin_get(name)

"""
    unpin(name::Symbol) -> Bool

Remove `name` from Palette's pin store, releasing the pinned value for GC and
dropping its revival recipe. Returns `true` if `name` was pinned.
"""
unpin(name::Symbol)::Bool = pop!(PIN_REGISTRY, name, nothing) !== nothing

"""
    pinned() -> Vector{NamedTuple}

Return sorted metadata entries `(name, loaded, bytes, call, has_recipe)` for
every entry currently registered in Palette's pin store.
"""
function pinned()
    out = NamedTuple{(:name, :loaded, :bytes, :call, :has_recipe), Tuple{Symbol, Bool, Union{Int, Nothing}, Int, Bool}}[]
    for name in sort!(collect(keys(PIN_REGISTRY)))
        e = PIN_REGISTRY[name]
        sz = e.has_value ? safe_summarysize(e.value) : nothing
        push!(out, (name=e.name, loaded=e.has_value, bytes=sz, call=e.call,
                    has_recipe=(e.source !== nothing || e.expr_hex !== nothing)))
    end
    return out
end

function revival_observation!(; restored=String[], rebuilt=String[], stale=String[], lost=String[],
                               uncertain=String[], dropped_processes=String[], quarantined=String[],
                               saved_call=nothing, summary_mode="full", elapsed_ms=nothing, text="",
                               state_override::Union{Nothing, String}=nothing)
    positive = !isempty(restored) || !isempty(rebuilt)
    attention = !isempty(stale) || !isempty(lost) || !isempty(uncertain)
    state = state_override !== nothing ? state_override :
            (positive && attention ? "partially_restored" : !isempty(uncertain) ? "uncertain" :
             !isempty(lost) ? "lost" : !isempty(stale) ? "stale" : positive ? "restored" : "fresh_empty_world")
    states = unique([state; positive ? ["restored"] : String[]; isempty(stale) ? String[] : ["stale"];
                     isempty(lost) ? String[] : ["lost"]; isempty(uncertain) ? String[] : ["uncertain"]])
    dp = collect(String, dropped_processes)
    qv = collect(String, quarantined)
    REVIVAL_OBSERVATION[] = Dict{String, Any}("state" => state, "states" => states, "saved_call" => saved_call,
        "restored" => restored, "rebuilt" => rebuilt, "stale" => stale, "lost" => lost,
        "uncertain" => uncertain, "dropped_processes" => dp, "dropped_process_count" => length(dp),
        "quarantined" => qv, "quarantined_count" => length(qv),
        "summary_mode" => string(summary_mode), "elapsed_ms" => elapsed_ms, "text" => text)
    return text
end

function revival_summary()
    report = REVIVAL_OBSERVATION[]
    summary = Dict{String, Any}(k => get(report, k, nothing) for k in ("state", "states", "saved_call", "summary_mode", "elapsed_ms"))
    summary["counts"] = Dict(k => length(get(report, k, String[])) for k in ("restored", "rebuilt", "stale", "lost", "uncertain", "dropped_processes", "quarantined"))
    for key in ("stale", "lost", "uncertain", "dropped_processes", "quarantined")
        summary[key] = [first(s, 240) for s in first(get(report, key, String[]), 6)]
    end
    haskey(report, "checkpoint") && (summary["checkpoint"] = checkpoint_summary(report["checkpoint"]))
    summary["details"] = "Palette.revival()"
    return summary
end

# --- definitions ---------------------------------------------------------

const DEFINITION_MACROS = ("@kwdef", "Base.@kwdef", "@inline", "@noinline", "@enum", "Base.@enum", "@doc",
                           "Core.@doc", "@__doc__", "@static")

function macro_name(ex::Expr)
    ex.head === :macrocall || return ""
    m = ex.args[1]
    m isa GlobalRef && return "$(m.mod).$(m.name)"
    m isa Expr && m.head === :. && m.args[2] isa QuoteNode && return "$(m.args[1]).$(m.args[2].value)"
    return string(m)
end

is_signature(ex) = ex isa Expr && (ex.head === :call || (ex.head in (:where, :(::)) && is_signature(ex.args[1])))

"""
    definition_kind(ex) -> String or nothing

`"def"` for a function, method, macro or type definition, `"using"` for
`using`/`import`, `"const"` for a constant, `"include"` for `include("…")` of
a literal path, and `nothing` for anything else. Only these forms are ever
evaluated again.
"""
function definition_kind(ex)
    ex isa Expr || return nothing
    h = ex.head
    h in (:function, :macro, :struct, :abstract, :primitive, :module) && return "def"
    h === :(=) && is_signature(ex.args[1]) && return "def"
    h in (:using, :import) && return "using"
    h === :const && return "const"
    if h === :macrocall
        name = macro_name(ex)
        if name == "Core.@doc" || name == "@doc"
            # A docstring: the documented expression is the last argument.
            return definition_kind(ex.args[end]) == "def" ? "def" : nothing
        end
        name in DEFINITION_MACROS || return nothing
        (endswith(name, "@enum") || definition_kind(ex.args[end]) == "def") && return "def"
        return nothing
    end
    if h === :call && ex.args[1] === :include && length(ex.args) == 2 && ex.args[2] isa String
        return "include"
    end
    return nothing
end

function top_statements(ex)
    out = Any[]
    ex isa Expr && ex.head in (:toplevel, :block) || return Any[ex]
    for a in ex.args
        a isa LineNumberNode && continue
        append!(out, a isa Expr && a.head in (:toplevel, :block) ? top_statements(a) : Any[a])
    end
    return out
end

is_pure_module_path(ex) = ex isa Symbol || ex isa GlobalRef ||
    (ex isa Expr && ex.head === :. && length(ex.args) == 2 &&
     is_pure_module_path(ex.args[1]) && ex.args[2] isa QuoteNode && ex.args[2].value isa Symbol)

"""
    module_alias_parts(ex) -> Union{Nothing, NamedTuple{(:name, :rhs, :is_const)}}

Extract `(name, rhs, is_const)` when `ex` is a pure top-level module-alias
assignment (`const Alias = Mod.SubMod`, `Alias = Mod.SubMod`, `global`/`const global`).
Rejects arbitrary expressions (calls, blocks, conditionals) on the RHS.
"""
function module_alias_parts(ex)
    ex isa Expr || return nothing
    is_const = false
    cur = ex
    if cur.head === :const
        length(cur.args) == 1 || return nothing
        is_const = true
        cur = cur.args[1]
        cur isa Expr || return nothing
    end
    if cur.head === :global
        length(cur.args) == 1 || return nothing
        cur = cur.args[1]
        cur isa Expr || return nothing
    end
    cur.head === :(=) && length(cur.args) == 2 || return nothing
    lhs, rhs = cur.args[1], cur.args[2]
    is_signature(lhs) && return nothing
    alias_sym = if lhs isa Symbol
        lhs
    elseif lhs isa Expr && lhs.head === :(::) && length(lhs.args) == 2 &&
           lhs.args[1] isa Symbol && is_pure_module_path(lhs.args[2])
        lhs.args[1]
    else
        return nothing
    end
    alias_sym in KERNEL_BINDINGS && return nothing
    is_pure_module_path(rhs) || return nothing
    return (name=alias_sym, rhs=rhs, is_const=is_const)
end

function _resolve_pure_module_value(mod::Module, ex)
    if ex isa Symbol
        latest_isdefined(mod, ex) || return nothing
        val = latest_global(mod, ex)
        return val isa Module ? val : nothing
    elseif ex isa GlobalRef
        latest_isdefined(ex.mod, ex.name) || return nothing
        val = latest_global(ex.mod, ex.name)
        return val isa Module ? val : nothing
    elseif ex isa Expr && ex.head === :. && length(ex.args) == 2 &&
           ex.args[2] isa QuoteNode && ex.args[2].value isa Symbol
        parent = _resolve_pure_module_value(mod, ex.args[1])
        parent isa Module || return nothing
        sub = ex.args[2].value
        latest_isdefined(parent, sub) || return nothing
        val = latest_global(parent, sub)
        return val isa Module ? val : nothing
    end
    return nothing
end

function is_resolved_module_alias(mod::Module, ex)
    parts = module_alias_parts(ex)
    parts === nothing && return false
    latest_isdefined(mod, parts.name) || return false
    val = latest_global(mod, parts.name)
    val isa Module || return false
    return _resolve_pure_module_value(mod, parts.rhs) === val
end

function defined_names(ex)
    ex isa Expr || return String[]
    h = ex.head
    if h === :macrocall
        return endswith(macro_name(ex), "@enum") ? enum_names(ex) : defined_names(ex.args[end])
    elseif h in (:struct,)
        return [string(type_head(ex.args[2]))]
    elseif h === :module
        return [string(ex.args[2])]
    elseif h in (:abstract, :primitive)
        return [string(type_head(ex.args[1]))]
    elseif h in (:function, :macro, :(=))
        sig = ex.args[1]
        while sig isa Expr && sig.head in (:where, :(::))
            sig = sig.args[1]
        end
        sig isa Expr && sig.head === :call || return String[]
        f = sig.args[1]
        f isa Expr && f.head === :(::) && return String[]   # a callable-object method
        name = string(f)
        return [h === :macro ? "@" * name : name]
    elseif h === :const
        parts = module_alias_parts(ex)
        parts !== nothing && return [string(parts.name)]
        a = ex.args[1]
        a isa Expr && a.head === :(=) || return String[]
        return a.args[1] isa Symbol ? [string(a.args[1])] : String[]
    end
    return String[]
end

function statement_names(st, kind=definition_kind(st))
    kind == "using" && return imported_names(st)
    parts = module_alias_parts(st)
    parts !== nothing && return [string(parts.name)]
    return defined_names(st)
end

type_head(x) = x isa Symbol ? x : x isa Expr && x.head in (:curly, :<:, :(::)) ? type_head(x.args[1]) : x
function enum_names(ex)
    args = filter(a -> !(a isa LineNumberNode), ex.args[2:end])
    isempty(args) && return String[]
    names = [string(type_head(args[1]))]
    for a in args[2:end]
        if a isa Symbol
            push!(names, string(a))
        elseif a isa Expr && a.head === :(=)
            push!(names, string(a.args[1]))
        elseif a isa Expr && a.head === :block
            append!(names, [string(b isa Expr ? b.args[1] : b) for b in a.args if !(b isa LineNumberNode)])
        end
    end
    return names
end

"""
    log_definitions!(code, call)

Appends the definition statements of `code` to DEFINITION_LOG. Called for
every call, successful or not: a failed call may have defined things before
it failed, and the check after a revival compares against what the kernel
really had. A failed call's statement that bound nothing is left out.
"""
# The names a `using`/`import` binds: `using A` binds A, `using A: f` binds
# f, `import A.B as C` binds C.
function imported_names(ex)
    out = String[]
    last_name(p) = p isa Expr && p.head === :. ? string(p.args[end]) : string(p)
    for a in ex.args
        if a isa Expr && a.head === :(:)
            for b in a.args[2:end]
                push!(out, b isa Expr && b.head === :as ? string(b.args[2]) : last_name(b))
            end
        elseif a isa Expr && a.head === :as
            push!(out, string(a.args[2]))
        else
            push!(out, last_name(a))
        end
    end
    return out
end

# Dependencies needed while evaluating a definition, excluding lazy function bodies.
function reconstruction_dependencies(ex)
    ex isa Expr || return String[]
    refs = Set{Symbol}()
    function signature(sig)
        sig isa Expr || return
        if sig.head === :call
            target = sig.args[1]
            target isa Expr && target.head === :. && symbol_references(target.args[1], refs)
            for arg in sig.args[2:end]
                if arg isa Expr && arg.head === :(::)
                    symbol_references(arg.args[end], refs)
                elseif arg isa Expr && arg.head === :(=)
                    signature(Expr(:call, :_, arg.args[1]))
                    symbol_references(arg.args[2], refs)
                elseif arg isa Expr && arg.head === :parameters
                    foreach(a -> signature(Expr(:call, :_, a)), arg.args)
                end
            end
        elseif sig.head === :where
            signature(sig.args[1])
            for arg in sig.args[2:end]
                name = arg isa Symbol ? arg : arg isa Expr ? type_head(arg) : nothing
                name isa Symbol && delete!(refs, name)
            end
        elseif sig.head === :(::)
            signature(sig.args[1]); symbol_references(sig.args[2], refs)
        end
    end
    if ex.head in (:function, :macro) || (ex.head === :(=) && is_signature(ex.args[1]))
        signature(ex.args[1])
    elseif ex.head === :module
        local_names = Set{Symbol}()
        for st in top_statements(ex.args[3])
            union!(refs, Symbol.(reconstruction_dependencies(st)))
            union!(local_names, Symbol.(statement_names(st)), assigned_symbols(st))
            st isa Expr && st.head in (:using, :import) && union!(local_names, Symbol.(imported_names(st)))
        end
        setdiff!(refs, local_names)
    elseif ex.head === :struct
        header = ex.args[2]
        header isa Expr && header.head === :<: && symbol_references(header.args[2], refs)
        for st in top_statements(ex.args[3])
            st isa Expr && st.head === :(::) && symbol_references(st.args[end], refs)
        end
        header isa Expr && header.head === :curly && foreach(a -> a isa Symbol && delete!(refs, a), header.args[2:end])
    elseif ex.head === :macrocall
        union!(refs, Symbol.(reconstruction_dependencies(ex.args[end])))
        ex.args[1] isa Symbol && push!(refs, ex.args[1])
    else
        union!(refs, symbol_references(ex))
        setdiff!(refs, assigned_symbols(ex))
    end
    return sort!(string.(setdiff(refs, Set(KERNEL_BINDINGS))))
end

function _signature_param_symbols(sig, out=Set{Symbol}())
    sig isa Expr || return out
    if sig.head === :call
        for arg in sig.args[2:end]
            if arg isa Symbol
                push!(out, arg)
            elseif arg isa Expr
                if arg.head === :(::) && length(arg.args) == 2 && arg.args[1] isa Symbol
                    push!(out, arg.args[1])
                elseif arg.head in (:(=), :kw) && !isempty(arg.args)
                    _signature_param_symbols(Expr(:call, :_, arg.args[1]), out)
                elseif arg.head === :... && !isempty(arg.args)
                    _signature_param_symbols(Expr(:call, :_, arg.args[1]), out)
                elseif arg.head === :parameters
                    foreach(a -> _signature_param_symbols(Expr(:call, :_, a), out), arg.args)
                end
            end
        end
    elseif sig.head === :where
        _signature_param_symbols(sig.args[1], out)
        for arg in sig.args[2:end]
            name = arg isa Symbol ? arg : arg isa Expr ? type_head(arg) : nothing
            name isa Symbol && push!(out, name)
        end
    elseif sig.head === :(::)
        _signature_param_symbols(sig.args[1], out)
    end
    return out
end

function _body_alias_references(ex, alias_names::AbstractSet{String})
    ex isa Expr || return String[]
    cur = ex
    while cur isa Expr && cur.head === :macrocall
        cur = cur.args[end]
    end
    cur isa Expr || return String[]
    refs = Set{Symbol}()
    if cur.head in (:function, :macro) || (cur.head === :(=) && is_signature(cur.args[1]))
        length(cur.args) >= 2 || return String[]
        symbol_references(cur.args[2], refs)
        setdiff!(refs, _signature_param_symbols(cur.args[1]))
        for st in top_statements(cur.args[2])
            setdiff!(refs, assigned_symbols(st))
        end
    elseif cur.head === :module && length(cur.args) >= 3
        local_names = Set{Symbol}()
        for st in top_statements(cur.args[3])
            union!(refs, Symbol.(_body_alias_references(st, alias_names)))
            union!(local_names, Symbol.(statement_names(st)), assigned_symbols(st))
            st isa Expr && st.head in (:using, :import) && union!(local_names, Symbol.(imported_names(st)))
        end
        setdiff!(refs, local_names)
    elseif cur.head === :struct && length(cur.args) >= 3
        for st in top_statements(cur.args[3])
            st isa Expr && (st.head in (:function, :macro) || (st.head === :(=) && is_signature(st.args[1]))) &&
                union!(refs, Symbol.(_body_alias_references(st, alias_names)))
        end
    end
    return sort!(String[string(s) for s in refs if string(s) in alias_names])
end

function round_trips(st)
    text = string(st)
    reread = try
        Meta.parse(text)
    catch
        return false
    end
    return Base.remove_linenums!(deepcopy(reread)) == Base.remove_linenums!(deepcopy(st))
end

function expr_hex(st)
    buf = IOBuffer()
    serialize(buf, st)
    return bytes2hex(take!(buf))
end

# A logged definition statement: the Expr itself when it was kept, else its text.
logged_statement(e) = haskey(e, "expr_hex") ? deserialize(IOBuffer(hex2bytes(e["expr_hex"]))) : Meta.parse(e["code"])

function _is_relative_using(st::Expr)::Bool
    st.head === :using || return false
    for arg in st.args
        mod_expr = (arg isa Expr && arg.head === :(:)) ? arg.args[1] : arg
        if mod_expr isa Expr && mod_expr.head === :. && !isempty(mod_expr.args) && mod_expr.args[1] === :.
            return true
        end
    end
    return false
end

function log_definitions!(code::String, call::Int;
                          failed_in::Union{Nothing, Module}=nothing,
                          eval_mod::Union{Nothing, Module}=(failed_in !== nothing ? failed_in :
                              (GLOBAL_STATE[] === nothing ? nothing : GLOBAL_STATE[].eval_module)),
                          parsed=nothing)
    parsed === :parse_error && return nothing
    ex = if parsed !== nothing
        parsed
    else
        try
            parse_complete(code; filename="call $call")
        catch
            return nothing
        end
    end
    for st in top_statements(ex)
        kind = if eval_mod !== nothing && is_resolved_module_alias(eval_mod, st)
            "module_alias"
        else
            definition_kind(st)
        end
        kind === nothing && continue
        entry = Dict{String, Any}("call" => call, "kind" => kind, "code" => string(st),
                                  "names" => statement_names(st, kind), "requires" => reconstruction_dependencies(st))
        # Expr printing does not always read back (a multi-iterator generator
        # with a filter prints as `$(Expr(:filter, ...))`). Such a statement is
        # kept as the Expr itself, so revival rebuilds exactly what ran.
        round_trips(st) || (entry["expr_hex"] = expr_hex(st))
        if kind == "include"
            path = abspath(WORKSPACE_ROOT[], st.args[2])
            any(e -> e["kind"] == "include" && e["call"] == call && e["path"] == path, DEFINITION_LOG) && continue
            entry["path"] = path
            entry["stamp"] = isfile(path) ? collect(file_stamp(path)) : nothing
            defs = isfile(path) ? file_definitions(path; eval_mod) : Any[]
            entry["names"] = unique(reduce(vcat, (statement_names(d) for (_, d) in defs); init=String[]))
            if eval_mod !== nothing
                entry["aliases"] = unique([string(parts.name) for (_, d) in defs
                                           for parts in (module_alias_parts(d),)
                                           if parts !== nothing && is_resolved_module_alias(eval_mod, d)])
            end
        end
        # In a call that failed, a statement after the error never ran. One
        # that bound nothing is left out, or a revival would report the loss
        # of something the kernel never had.
        if failed_in !== nothing
            # A method of another module's function (`Base.show`) cannot be
            # looked up by name here, so it is kept.
            bound = entry["names"]
            if kind == "using"
                # Kernel-provided constants (:Pharos, :Palette, :Api, :Joovy) are already
                # bound before user code runs; a failed non-relative `using Pharos` must not
                # enter DEFINITION_LOG and break future revivals. Relative `using .Pharos`
                # brings unqualified exports into scope and IS kept when bound (HI-M1).
                if _is_relative_using(st)
                    !isempty(bound) && !any(n -> occursin('.', n) || latest_isdefined(failed_in, Symbol(n)), bound) && continue
                else
                    (isempty(bound) || all(n -> Symbol(n) in KERNEL_BINDINGS || !latest_isdefined(failed_in, Symbol(n)), bound)) && continue
                end
            else
                !isempty(bound) && !any(n -> occursin('.', n) || latest_isdefined(failed_in, Symbol(n)), bound) && continue
            end
        end
        push!(DEFINITION_LOG, entry)
    end
    return ex
end

# Definition forms of an included file, as they are on disk now (or in
# `sources`, a checkpoint's copies by path), with nested includes resolved the
# same way.
function file_definitions(path::String, depth::Int=0; sources=nothing,
                          eval_mod::Union{Nothing, Module}=nothing,
                          alias_names::Union{Nothing, AbstractSet{String}}=nothing)
    depth > 8 && return Any[]
    text = sources !== nothing && haskey(sources, path) ? sources[path] : read(path, String)
    ex = _try_parseall(text; filename=path)
    ex === nothing && return Any[]
    out = Any[]
    for st in top_statements(ex)
        kind = definition_kind(st)
        if kind == "include"
            inner = abspath(dirname(path), st.args[2])
            (isfile(inner) || (sources !== nothing && haskey(sources, inner))) &&
                append!(out, file_definitions(inner, depth + 1; sources, eval_mod, alias_names))
        elseif kind in ("def", "using")
            push!(out, (path, st))
        elseif (parts = module_alias_parts(st)) !== nothing
            if (eval_mod !== nothing && is_resolved_module_alias(eval_mod, st)) ||
               (alias_names !== nothing && string(parts.name) in alias_names)
                push!(out, (path, st))
            end
        end
    end
    return out
end

# --- data ----------------------------------------------------------------

# Why a value cannot be revived as the same value, or nothing when it can.
# `user` collects the kernel's own types the value uses, and `ids` the
# mutable objects it reaches, so bindings sharing one are saved together.
struct Walk
    mod::Module
    seen::IdDict{Any, Nothing}
    user::Set{String}
    ids::Set{UInt}
    # `check_type` result per type: a value holds few distinct types but may
    # hold millions of objects, and the check scans every loaded module.
    checked::IdDict{Any, Union{Nothing, String}}
    visits::Base.RefValue{Int}
    # Asked every `WALK_YIELD_EVERY` mutable objects; true abandons the walk.
    give_way::Function
    # `value_kind` per type: what the walk does with a value of that type is
    # decided once, not by a chain of `isa` tests on every object.
    kinds::IdDict{Any, Any}
end
Walk(mod::Module, seen, user, ids) = Walk(mod, seen, user, ids, IdDict{Any, Union{Nothing, String}}(), Ref(0), () -> false)
Walk(mod::Module, seen, user, ids, checked, visits, give_way) =
    Walk(mod, seen, user, ids, checked, visits, give_way, IdDict{Any, Any}())

# Thrown inside a walk when a waiting request should go first; the snapshot
# that started it stops and the last complete snapshot stays.
struct GaveWay <: Exception end
const WALK_YIELD_EVERY = 4096

# Containers whose elements the walk checks one by one. Julia 1.11 added
# `Memory`, which backs `Array`; 1.10 (the compat floor) has only `Array`.
const ELEMENT_CONTAINERS = isdefined(Core, :Memory) ? Union{Array, getfield(Core, :Memory)} : Array

const REFUSED_TYPES = (Task, Channel, Condition, Threads.Condition, ReentrantLock, Threads.SpinLock, Timer,
                       Base.Process, Base.ProcessChain, Base.Libc.RawFD, WeakRef, Module, Core.MethodInstance,
                       Method, Core.CodeInfo, Base.Semaphore, Base.Event)

const PTR_FREE = IdDict{Any, Bool}()
function ptr_free(T)
    get!(PTR_FREE, T) do
        T <: Ptr && return false
        isstructtype(T) || return true
        PTR_FREE[T] = true   # recursive types
        all(ptr_free, fieldtypes(T))
    end
end

function current_definition(T::DataType)
    m = parentmodule(T)
    ancestor = m
    while true
        parent = parentmodule(ancestor)
        (parent === ancestor || parent === Main || parent === Core || parent === Base) && break
        latest_isdefined(parent, nameof(ancestor)) || return false
        latest_global(parent, nameof(ancestor)) === ancestor || return false
        ancestor = parent
    end
    latest_isdefined(m, nameof(T)) || return false
    b = latest_global(m, nameof(T))
    b isa Type || return false
    return Base.unwrap_unionall(b) isa DataType && Base.unwrap_unionall(b).name === T.name
end

function workspace_type_key(T::DataType)
    mod = parentmodule(T)
    root = Base.moduleroot(mod)
    any(pair -> first(pair) === root, workspace_packages()) || return nothing
    return "@workspace:" * string(mod) * "." * string(nameof(T))
end

function session_type_key(T::DataType, scope::Module)
    owner = parentmodule(T)
    parts = [string(nameof(T))]
    while owner !== scope
        parent = parentmodule(owner)
        (parent === owner || owner in (Main, Core, Base)) && return nothing
        pushfirst!(parts, string(nameof(owner)))
        owner = parent
    end
    return join(parts, '.')
end

# A function type the kernel created for an anonymous function or closure.
anonymous_function_type(T) = T isa DataType && T <: Function && startswith(string(nameof(T)), '#')

# Serialization sends a closure's whole type (its method included) only for
# closures of the real Main; one of the kernel's module it sends by name, and a
# new kernel would find no such type, or worse, a same-named closure of a
# later definition. This serializer sends the kernel's closures whole, so a
# revived closure runs the code it was made with.
mutable struct SnapshotSerializer{I<:IO} <: Serialization.AbstractSerializer
    io::I
    counter::Int
    table::IdDict{Any, Any}
    pending_refs::Vector{Int}
    known_object_data::Dict{UInt64, Any}
    version::Int
    mod::Module
    SnapshotSerializer(io::I, mod::Module) where {I<:IO} =
        new{I}(io, 0, IdDict{Any, Any}(), Int[], Dict{UInt64, Any}(), Serialization.ser_version, mod)
end

Serialization.should_send_whole_type(s::SnapshotSerializer, t::DataType) =
    (t.name.module === s.mod && anonymous_function_type(t)) ||
    invoke(Serialization.should_send_whole_type, Tuple{Any, DataType}, s, t)

function snapshot_bytes(mod::Module, x)
    buf = IOBuffer()
    s = SnapshotSerializer(buf, mod)
    Serialization.writeheader(s)
    Base.invokelatest(serialize, s, x)
    return take!(buf)
end

# A closure deserializes with its own method, so its code must come from the
# kernel's module or from a package the new kernel loads too.
function closure_module_refusal(w::Walk, T::DataType)
    m = parentmodule(T)
    m === w.mod && return nothing
    Base.moduleroot(m) in (Base, Core) || haskey(Base.loaded_modules, Base.PkgId(Base.moduleroot(m))) ||
        return "it is a closure from module $(m), which a new kernel does not load"
    return nothing
end

function check_type(w::Walk, @nospecialize(T))
    T isa DataType || return nothing
    # Memoised: every side effect below is an idempotent set insertion, so a
    # cached answer is the same answer.
    haskey(w.checked, T) && return w.checked[T]
    r = check_type_uncached(w, T)
    w.checked[T] = r
    return r
end

function check_type_uncached(w::Walk, T::DataType)
    anonymous_function_type(T) && (r = closure_module_refusal(w, T)) !== nothing && return r
    for p in T.parameters
        p isa Type && (r = check_type(w, p)) !== nothing && return r
    end
    # Serialization rebuilds a closure's type in its own module, so there is no
    # definition of it to compare; a new kernel's closures reuse the same names.
    # Every value of one closure type is saved in one group: a group read on its
    # own would make its own copy of the type, and `===` would fail between them.
    anonymous_function_type(T) && (push!(w.ids, objectid(T)); return nothing)
    key = workspace_type_key(T)
    key === nothing && (key = session_type_key(T, w.mod))
    if key !== nothing
        current_definition(T) ||
            return "its type $(nameof(T)) is an earlier definition, since replaced by a new `struct $(nameof(T))`"
        push!(w.user, key)
    end
    return nothing
end

# What the walk does with a value of type T, from the type alone: `nothing`
# (nothing inside it can refuse), a refusal, `:function` (a named function,
# or a closure when its name starts with '#'), `:type`, or `:object` (walked).
function value_kind(@nospecialize(T))
    T <: Union{Nothing, Missing, Bool, Char, String, Symbol, BigInt, BigFloat, PinnedRef} && return nothing
    T <: Number && isprimitivetype(T) && Base.moduleroot(parentmodule(T)) in (Base, Core) && return nothing
    for R in REFUSED_TYPES
        T <: R && return "a $(nameof(R)) cannot be revived"
    end
    # Serialization saves a Regex as its pattern and flags and compiles it
    # again. Two bindings sharing one Regex come back as two equal copies; a
    # Regex cannot be changed, so only `===` can tell.
    T <: Regex && return nothing
    T <: Ptr && return "it holds a pointer"
    T <: IO && !(T <: IOBuffer) && return "an open $(nameof(T)) cannot be revived"
    T <: Function && isdefined(T, :instance) && return :function
    T <: Type && return :type
    return :object
end

const MAX_WALK_DEPTH = 128

function _is_snapshot_skipped_type(@nospecialize(x))
    isdefined(@__MODULE__, :Pharos) && x isa Pharos.CodeGraph && return true
    return false
end

# Fast O(1) lower-bound byte size for dense containers so huge ML weight arrays
# exceeding the inline + sidecar caps are rejected before allocating an IOBuffer.
function _fast_shallow_byte_bound(@nospecialize(x))::Int
    if x isa Array && isbitstype(eltype(x))
        return sizeof(x)
    elseif x isa AbstractString
        return sizeof(x)
    elseif x isa Tuple
        total = 0
        for item in x
            total += _fast_shallow_byte_bound(item)
        end
        return total
    elseif x isa NamedTuple
        total = 0
        for item in values(x)
            total += _fast_shallow_byte_bound(item)
        end
        return total
    end
    return 0
end

function refusal(w::Walk, @nospecialize(x), depth::Int=0)::Union{Nothing, String}
    depth > MAX_WALK_DEPTH && return "object graph exceeds safe snapshot depth ($MAX_WALK_DEPTH)"
    _is_snapshot_skipped_type(x) && return "rebuildable index cache ($(short_type(x))) is skipped by snapshot"
    T = typeof(x)
    kind = get(w.kinds, T, :unknown)
    kind === :unknown && (kind = w.kinds[T] = value_kind(T))
    kind === nothing && return nothing
    kind isa String && return kind
    if kind === :function && !startswith(string(nameof(x)), '#')
        m = parentmodule(x)
        m === w.mod && (push!(w.user, string(nameof(x))); return nothing)
        any(pair -> first(pair) === Base.moduleroot(m), workspace_packages()) &&
            push!(w.user, "@workspace:" * string(m) * "." * string(nameof(x)))
        return Base.moduleroot(m) in (Base, Core) || haskey(Base.loaded_modules, Base.PkgId(Base.moduleroot(m))) ?
               nothing : "it refers to function $(nameof(x)) of an unloaded module"
    end
    # Any other function value is a closure or an anonymous function: checked
    # below like a struct whose fields are the values it captured.
    if kind === :type
        u = Base.unwrap_unionall(x)
        key = u isa DataType ? workspace_type_key(u) : nothing
        key === nothing && u isa DataType && (key = session_type_key(u, w.mod))
        u isa DataType && key !== nothing && !current_definition(u) &&
            return "type $(nameof(u)) was replaced by a later definition"
        key === nothing || push!(w.user, key)
        return nothing
    end
    haskey(w.seen, x) && return nothing
    if ismutable(x)
        w.seen[x] = nothing
        push!(w.ids, objectid(x))
        (w.visits[] += 1) % WALK_YIELD_EVERY == 0 && w.give_way() && throw(GaveWay())
    end
    (r = check_type(w, T)) === nothing || return r
    return refusal_struct(w, x, depth)
end

function refusal_struct(w::Walk, @nospecialize(x), depth::Int=0)
    T = typeof(x)
    x isa ELEMENT_CONTAINERS && return refusal_elements(w, x, depth)
    isbitstype(T) && return ptr_free(T) ? nothing : "it holds a pointer"
    next_depth = depth + 1
    for i in 1:nfields(x)
        isdefined(x, i) || continue
        (r = refusal(w, getfield(x, i), next_depth)) === nothing || return r
    end
    return nothing
end

# Compiled per array type, so the loop indexes without dynamic dispatch.
function refusal_elements(w::Walk, x::AbstractArray{E}, depth::Int=0) where {E}
    isbitstype(E) && return ptr_free(E) ? nothing : "its elements hold pointers"
    next_depth = depth + 1
    for i in eachindex(x)
        isassigned(x, i) || continue
        elem = @inbounds x[i]
        (r = refusal(w, elem, next_depth)) === nothing || return r
    end
    return nothing
end

_canon_type_str(@nospecialize(x)) = Base.invokelatest(sprint, show, x; context=:module => Base)

# Fields and field types of a kernel-defined type, as text: a type redefined
# with a different layout, even one Serialization would accept, is caught.
function type_fingerprint(mod::Module, name::String)
    if startswith(name, "@workspace:")
        parts = split(name[length("@workspace:") + 1:end], '.')
        loaded = [m for (m, _) in workspace_packages() if string(nameof(m)) == parts[1]]
        length(loaded) == 1 || return nothing
        owner = only(loaded)
        for part in parts[2:end-1]
            latest_isdefined(owner, Symbol(part)) || return nothing
            owner = latest_global(owner, Symbol(part))
            owner isa Module || return nothing
        end
        return type_fingerprint(owner, String(parts[end]))
    end
    parts = split(name, '.')
    for part in parts[1:end-1]
        latest_isdefined(mod, Symbol(part)) || return nothing
        owner = latest_global(mod, Symbol(part))
        owner isa Module || return nothing
        mod = owner
    end
    name = String(parts[end])
    latest_isdefined(mod, Symbol(name)) || return nothing
    t = latest_global(mod, Symbol(name))
    t isa Function && return "function"
    u = Base.unwrap_unionall(t)
    u isa DataType || return nothing
    return string(u.name.name, "{", join((_canon_type_str(p) for p in u.parameters), ","), "}:",
                  isstructtype(u) && !isabstracttype(u) ? join(("$f::$(_canon_type_str(fieldtype(u, f)))" for f in fieldnames(u)), ";") : "abstract",
                  ismutabletype(u) ? ":mutable" : "")
end

# Every method of a kernel function, as text, to compare after a rebuild.
function method_set(mod::Module, name::String)
    latest_isdefined(mod, Symbol(name)) || return nothing
    f = latest_global(mod, Symbol(name))
    f isa Function || return nothing
    return sort!([_canon_type_str(m.sig) for m in Base.invokelatest(methods, f) if m.module === mod])
end

# What makes the package environment what it is: data is deserialized only
# into the same one.
const _ENV_IDENTITY_KEY = Ref{Tuple{String, String, NTuple{2, Float64}, Int}}(("", "", (-1.0, -1.0), -1))
const _ENV_IDENTITY_VAL = Ref{Union{Nothing, Dict{String, Any}}}(nothing)

function environment_identity()
    project = something(Base.active_project(), "")
    # A project that is gone (a removed checkout) has no manifest; reading it would end the snapshot.
    manifest = !isempty(project) && isfile(project) ? something(Base.project_file_manifest_path(project), "") : ""
    mstamp = if !isempty(manifest) && isfile(manifest)
        st = stat(manifest)
        (Float64(st.mtime), Float64(st.size))
    else
        (-1.0, -1.0)
    end
    key = (String(project), String(manifest), mstamp, length(Base.loaded_modules))
    cached = _ENV_IDENTITY_VAL[]
    if cached !== nothing && _ENV_IDENTITY_KEY[] == key
        return cached
    end
    pkgs = sort!([string(k.name, "@", something(pkgversion(m), "stdlib"))
                  for (k, m) in Base.loaded_modules if k.uuid !== nothing])
    val = Dict{String, Any}("julia" => string(VERSION),
                            "manifest" => mstamp[1] >= 0.0 ? file_sha(manifest) : "",
                            "packages" => pkgs)
    _ENV_IDENTITY_KEY[] = key
    _ENV_IDENTITY_VAL[] = val
    return val
end

# A saved project or LOAD_PATH entry this kernel cannot see: after a runtime
# generation switch, the retired generation's checkout, which this sandbox
# does not mount.
unseen_path(p::AbstractString) = !isempty(p) && !startswith(p, "@") && !ispath(p)

# The code that last set `name`, for a binding that cannot be revived.
one_line(ex) = first(replace(string(ex isa Expr ? Base.remove_linenums!(deepcopy(ex)) : ex), r"#=.*?=#" => "", r"\s+" => " "), MAX_RECIPE_CHARS)

function recipe(name::String, call::Int)
    rec = _history_entry(get_kernel_state(), call)
    rec === nothing && return ""
    code = rec.code
    isempty(code) && return ""
    ex = _try_parseall(code)
    ex === nothing && return first(replace(code, r"\s+" => " "), MAX_RECIPE_CHARS)
    for st in top_statements(ex)
        st isa Expr && st.head in (:(=), :const, :global) || continue
        lhs = st.head === :(=) ? st.args[1] : st.args[1]
        lhs isa Expr && lhs.head === :(=) && (lhs = lhs.args[1])
        (lhs === Symbol(name) || (lhs isa Expr && lhs.head === :tuple && Symbol(name) in lhs.args)) &&
            return one_line(st)
    end
    return first(replace(strip(code), r"\s+" => " "), MAX_RECIPE_CHARS)
end

# --- snapshot ------------------------------------------------------------

mutable struct Group
    names::Vector{String}
    ids::Set{UInt}
    user::Set{String}
end

# The call whose state the last complete snapshot holds, in this kernel, and
# how long that snapshot took.
const LAST_SAVED_CALL = Ref(0)
const LAST_SNAPSHOT_SECONDS = Ref(0.0)
# When saving takes this long, a snapshot gives way to a waiting request, so
# the model does not wait for it, until this many calls have gone unsaved. A
# quick snapshot always completes: the state revived is then the last call's.
const SLOW_SNAPSHOT_SECONDS = 2.0
const MAX_UNSAVED_CALLS = 5

"""
    note_completed_call!(call)

Records in STATE_DIR that `call` completed. A snapshot can give way and fall
behind; a revival compares this with the call its snapshot holds and says
which calls' effects on the kernel it could not bring back.
"""
note_completed_call!(call::Int) = (d = effective_state_dir(; create=true); isempty(d) || write_state_file!(d, "last_call", string(call)); nothing)

# Replaces `name` in `dir` whole: a reader sees the old text or the new, never part.
function write_state_file!(dir::String, name::String, text::String)
    if is_private_mode()
        _ensure_private_dir!(dir)
    else
        mkpath(dir)
    end
    tmp = joinpath(dir, name * ".tmp")
    write(tmp, text)
    _enforce_private_file_perms!(tmp)
    dest = joinpath(dir, name)
    Base.Filesystem.rename(tmp, dest)
    _enforce_private_file_perms!(dest)
    return nothing
end

const MAX_STOPPED_CODE_CHARS = 64_000

"""
    note_started_call!(call, code)

Records in STATE_DIR that `call` started, and its code. When the kernel stops
before the call completes, a revival names the call and what it assigns, and
the next kernel does not reuse its number.
"""
function note_started_call!(call::Int, code::String)
    dir = effective_state_dir(; create=true)
    isempty(dir) && return nothing
    write_state_file!(dir, "started_call", JSON.json(Dict("call" => call, "code" => first(code, MAX_STOPPED_CODE_CHARS))))
    return nothing
end

# The call the previous kernel was running when it stopped, with its code, if
# it started after the last completed one.
function stopped_call(dir::String, completed::Int)
    started = try
        JSON.parse(read(joinpath(dir, "started_call"), String))
    catch
        nothing
    end
    started isa AbstractDict || return nothing
    c = get(started, "call", nothing)
    c isa Integer && c > completed || return nothing
    return (call=Int(c), code=string(get(started, "code", "")))
end

# The names a call's top level assigns or defines.
function top_level_names(code::String)
    ex = _try_parseall(code)
    ex === nothing && return String[]
    names = String[]
    for st in top_statements(ex)
        append!(names, defined_names(st))
        append!(names, sort!(string.(collect(assigned_symbols(st)))))
    end
    return unique(names)
end

calls_text(a::Int, b::Int) = a == b ? "call $(a)" : "calls $(a)–$(b)"
calls_pronoun(a::Int, b::Int) = a == b ? "it" : "they"

"""
    ensure_pre_hello_snapshot!()

When `STATE_DIR` is set and has no complete snapshot (`manifest.json`), write
call 0 of the current world. The session loop runs this after revival and
before HELLO so a later kernel does not report that no complete snapshot remains.
"""
function ensure_pre_hello_snapshot!()
    dir = effective_state_dir(; create=true)
    isempty(dir) && return nothing
    isfile(joinpath(dir, "manifest.json")) && return nothing
    return snapshot_state!(0)
end

"""
    snapshot_state!(call; waiting = () -> false)

Writes the state at the end of `call` to STATE_DIR, replacing the last
snapshot only once the new one is complete. When the last complete snapshot was
slow and recent, and `waiting()` says a request is waiting, it stops and
returns `nothing`; the last complete snapshot stays.
"""
mutable struct _GroupSnapshotCacheEntry
    mod_name::Symbol
    saved_call::Int
    sigs::Vector{Tuple{String, UInt, Int}}
    user_types::Vector{String}
    immutable_only::Bool
    nbytes::Int
    use_sidecar::Bool
    file::String
    sha::String
end

const _GROUP_SNAPSHOT_CACHE = Dict{Tuple{String, String}, _GroupSnapshotCacheEntry}()
const _GROUP_SNAPSHOT_CACHE_HITS = Ref{Int}(0)

function _classify_snapshot_group_budget(nbytes::Int, inline_limit::Int, sidecar_limit::Int,
                                         total::Int, sidecar_total::Int)
    fits_inline = nbytes <= inline_limit && total + nbytes <= max_snapshot_bytes()
    fits_inline && return (false, nothing)
    if sidecar_limit > 0 && nbytes <= sidecar_limit && sidecar_total + nbytes <= max_sidecar_total_bytes()
        return (true, nothing)
    elseif sidecar_limit == 0
        why = nbytes > inline_limit ?
            "$(Base.format_bytes(nbytes)) is over the $(Base.format_bytes(max_binding_bytes())) limit per binding" :
            "the snapshot reached its $(Base.format_bytes(max_snapshot_bytes())) limit"
        return (false, why)
    elseif nbytes > sidecar_limit
        return (false, "$(Base.format_bytes(nbytes)) is over the $(Base.format_bytes(max_sidecar_bytes())) sidecar limit per binding")
    end
    return (false, "sidecar storage reached its $(Base.format_bytes(max_sidecar_total_bytes())) limit")
end

function _clear_snapshot_caches!()
    empty!(_GROUP_SNAPSHOT_CACHE)
    _GROUP_SNAPSHOT_CACHE_HITS[] = 0
    _ENV_IDENTITY_VAL[] = nothing
    _ENV_IDENTITY_KEY[] = ("", "", (-1.0, -1.0), -1)
    return nothing
end

# Unspecialized: each kernel passes its own callback, and the body compiled
# into the package image must serve it.
function snapshot_state!(call::Int; @nospecialize(waiting::Function = () -> false))
    dir = effective_state_dir(; create=true)
    isempty(dir) && return nothing
    started = time()
    # Gives way when this snapshot or the last one is slow: a first slow
    # snapshot must not hold a waiting request past its deadline either.
    give_way() = (LAST_SNAPSHOT_SECONDS[] >= SLOW_SNAPSHOT_SECONDS || time() - started >= SLOW_SNAPSHOT_SECONDS) &&
                 call - LAST_SAVED_CALL[] < MAX_UNSAVED_CALLS && waiting()
    give_way() && return nothing
    mod = get_kernel_state().eval_module
    consts = Set(n for e in DEFINITION_LOG if e["kind"] == "const" for n in e["names"])
    defnames = Set(n for e in DEFINITION_LOG if e["kind"] in ("def", "include")
                   for n in (e["kind"] == "include" ? setdiff(e["names"], get(e, "aliases", String[])) : e["names"]))
    alias_calls = Dict{String, Int}()
    for e in DEFINITION_LOG
        if e["kind"] == "module_alias"
            for n in e["names"]
                alias_calls[n] = max(get(alias_calls, n, 0), Int(e["call"]))
            end
        elseif e["kind"] == "include"
            for n in get(e, "aliases", String[])
                alias_calls[n] = max(get(alias_calls, n, 0), Int(e["call"]))
            end
        end
    end
    bindings = Dict{String, Any}[]
    groups = Group[]
    dropped_processes = String[]
    for (k, sym) in enumerate(sort!(Base.invokelatest(names, mod; all=true)))
        k % 32 == 0 && give_way() && return nothing
        session_binding(mod, sym) || continue
        latest_isdefined(mod, sym) || continue
        v = latest_global(mod, sym)
        name = string(sym)
        if _is_completed_process_handle(v)
            push!(dropped_processes, name)
            continue
        end
        setcall = get(BINDING_SEEN, sym, (UInt(0), call))[2]
        b = Dict{String, Any}("name" => name, "type" => short_type(v), "call" => setcall,
                              # Asked of Julia: a const from an included file has no const entry.
                              "const" => Base.invokelatest(isconst, mod, sym))
        b["origin"] = get(BINDING_ORIGINS, sym, Dict{String, Any}())
        if sym in EPHEMERAL_BINDINGS
            b["class"] = "ephemeral"
            b["reason"] = "marked @ephemeral (RAM-only; skipped by snapshot)"
            b["files"] = [[p, evidence["stamp"]] for (p, evidence) in binding_sources(b["origin"], setcall)]
            push!(bindings, b)
            continue
        end
        if v isa PinnedRef
            if haskey(PIN_REGISTRY, v.name)
                b["class"] = "pin"
                b["pin_name"] = string(v.name)
            else
                b["class"] = "runtime"
                b["reason"] = "pin :$(v.name) was unpinned"
                b["recipe"] = recipe(name, setcall)
            end
            b["files"] = [[p, evidence["stamp"]] for (p, evidence) in binding_sources(b["origin"], setcall)]
            push!(bindings, b)
            continue
        end
        if _is_snapshot_skipped_type(v)
            if isdefined(@__MODULE__, :Pharos) && v isa Pharos.CodeGraph
                b["class"] = "codegraph"
                b["codegraph"] = Dict{String, Any}(
                    "root" => String(v.root),
                    "digest" => String(Pharos.digest(v)),
                )
            else
                b["class"] = "runtime"
                b["reason"] = "rebuildable index cache ($(short_type(v))); skipped by snapshot"
                b["recipe"] = recipe(name, setcall)
            end
            b["files"] = [[p, evidence["stamp"]] for (p, evidence) in binding_sources(b["origin"], setcall)]
            push!(bindings, b)
            continue
        end
        own = v isa Function ? isdefined(typeof(v), :instance) && parentmodule(v) === mod && nameof(v) === sym :
              v isa Type && Base.unwrap_unionall(v) isa DataType && parentmodule(Base.unwrap_unionall(v)) === mod &&
              nameof(Base.unwrap_unionall(v)) === sym
        mmap_rec = get(MMAP_BINDINGS, sym, nothing)
        if mmap_rec !== nothing && objectid(v) != mmap_rec["objectid"]
            delete!(MMAP_BINDINGS, sym)
            mmap_rec = nothing
        end
        if own && name in defnames
            b["class"] = "definition"
            b["check"] = v isa Function ? method_set(mod, name) : type_fingerprint(mod, name)
        elseif name in defnames && !(name in consts)
            # Made by a definition (an @enum member): rebuilt with it, checked by value.
            b["class"] = "definition"
            b["check"] = "value:" * repr(v)
        elseif own
            b["class"] = "runtime"
            b["reason"] = "it was not defined by top-level code of a call (inside `let`, `@eval` or a block), so it cannot be rebuilt"
        elseif v isa Module
            if get(alias_calls, name, 0) >= setcall
                b["class"] = "definition"
                b["check"] = "value:" * repr(v)
            else
                b["class"] = haskey(Base.loaded_modules, Base.PkgId(v)) ? "import" : "runtime"
                b["class"] == "runtime" && (b["reason"] = "a module defined in the session cannot be revived")
            end
        elseif mmap_rec !== nothing
            b["class"] = "mmap"
            b["mmap"] = Dict{String, Any}(
                "path" => mmap_rec["path"],
                "eltype" => mmap_rec["eltype"],
                "dims" => copy(mmap_rec["dims"]),
                "offset" => mmap_rec["offset"],
                "stamp" => copy(mmap_rec["stamp"]),
            )
        else
            w = Walk(mod, IdDict{Any, Nothing}(), Set{String}(), Set{UInt}(), IdDict{Any, Union{Nothing, String}}(), Ref(0), give_way)
            why = try
                refusal(w, v)
            catch e
                e isa GaveWay && return nothing
                "it could not be inspected ($(typeof(e)))"
            end
            if why === nothing
                b["class"] = "data"
                b["user_types"] = sort!(collect(w.user))
                g = Group([name], w.ids, w.user)
                for other in filter(o -> !isdisjoint(o.ids, w.ids), groups)
                    append!(g.names, other.names); union!(g.ids, other.ids); union!(g.user, other.user)
                    filter!(o -> o !== other, groups)
                end
                push!(groups, g)
            else
                b["class"] = "runtime"
                b["reason"] = why
            end
        end
        b["class"] == "runtime" && (b["recipe"] = recipe(name, setcall))
        b["files"] = [[p, evidence["stamp"]] for (p, evidence) in binding_sources(b["origin"], setcall)]
        push!(bindings, b)
    end
    byname = Dict(b["name"] => b for b in bindings)
    written = String[]
    stored = Dict{String, Any}[]
    hit_cache_keys = Tuple{String, String}[]
    total = 0
    sidecar_total = 0
    for g in groups
        if give_way()
            foreach(f -> rm(joinpath(dir, f * ".tmp"); force=true), written)
            return nothing
        end
        inline_limit = max_binding_bytes() * length(g.names)
        sidecar_limit = max_sidecar_bytes() * length(g.names)
        hard_cap = sidecar_limit > 0 ? max(inline_limit, sidecar_limit) : inline_limit
        sorted_names = sort(g.names)
        sorted_user_types = sort!(collect(g.user))
        sigs = Tuple{String, UInt, Int}[
            let v_g = latest_global(mod, Symbol(n))
                (n, objectid(v_g), Int(byname[n]["call"]))
            end
            for n in sorted_names
        ]
        immutable_only = isempty(g.ids)
        turn_unmutated = _LAST_TURN_CALL[] == call &&
                         LAST_SAVED_CALL[] == call - 1 &&
                         !_LAST_TURN_BG[] &&
                         _LAST_TURN_PURE_NO_USER[] &&
                         !any(n -> Symbol(n) in _LAST_TURN_REFS[], sorted_names)
        cache_key = (dir, join(sorted_names, "\0"))
        cached = (immutable_only || turn_unmutated) ? get(_GROUP_SNAPSHOT_CACHE, cache_key, nothing) : nothing
        if cached !== nothing &&
           cached.mod_name === nameof(mod) &&
           (immutable_only || cached.saved_call == LAST_SAVED_CALL[]) &&
           cached.sigs == sigs &&
           cached.user_types == sorted_user_types &&
           isfile(joinpath(dir, cached.file)) &&
           filesize(joinpath(dir, cached.file)) == cached.nbytes
            nbytes = cached.nbytes
            use_sidecar, why = _classify_snapshot_group_budget(nbytes, inline_limit, sidecar_limit, total, sidecar_total)
            if why !== nothing
                for n in g.names
                    byname[n]["class"] = "runtime"
                    byname[n]["reason"] = "not saved: " * why
                    byname[n]["recipe"] = recipe(n, byname[n]["call"])
                end
                continue
            end
            if use_sidecar == cached.use_sidecar
                _GROUP_SNAPSHOT_CACHE_HITS[] += 1
                if use_sidecar
                    sidecar_total += nbytes
                else
                    total += nbytes
                end
                entry = Dict{String, Any}("file" => cached.file, "names" => sorted_names,
                                          "sha256" => cached.sha, "user_types" => sorted_user_types)
                if use_sidecar
                    entry["sidecar"] = true
                    entry["bytes"] = nbytes
                    for n in g.names
                        byname[n]["sidecar"] = cached.file
                        byname[n]["sidecar_bytes"] = nbytes
                    end
                end
                push!(stored, entry)
                push!(hit_cache_keys, cache_key)
                continue
            end
        end

        shallow_bytes = 0
        for n in g.names
            shallow_bytes += _fast_shallow_byte_bound(latest_global(mod, Symbol(n)))
        end
        if shallow_bytes > hard_cap
            why_pre = sidecar_limit == 0 ?
                "$(Base.format_bytes(shallow_bytes)) is over the $(Base.format_bytes(max_binding_bytes())) limit per binding" :
                "$(Base.format_bytes(shallow_bytes)) is over the $(Base.format_bytes(max_sidecar_bytes())) sidecar limit per binding"
            for n in g.names
                byname[n]["class"] = "runtime"
                byname[n]["reason"] = "not saved: " * why_pre
                byname[n]["recipe"] = recipe(n, byname[n]["call"])
            end
            continue
        end
        bytes = UInt8[]
        ok = try
            bytes = snapshot_bytes(mod, Dict(n => latest_global(mod, Symbol(n)) for n in g.names))
            true
        catch e
            for n in g.names
                byname[n]["class"] = "runtime"
                byname[n]["reason"] = "serializing it failed: $(first(sprint(showerror, e), 160))"
                byname[n]["recipe"] = recipe(n, byname[n]["call"])
            end
            false
        end
        ok || continue
        nbytes = length(bytes)
        use_sidecar, why = _classify_snapshot_group_budget(nbytes, inline_limit, sidecar_limit, total, sidecar_total)
        if why !== nothing
            for n in g.names
                byname[n]["class"] = "runtime"
                byname[n]["reason"] = "not saved: " * why
                byname[n]["recipe"] = recipe(n, byname[n]["call"])
            end
            continue
        end
        if use_sidecar
            sidecar_total += nbytes
        else
            total += nbytes
        end
        sha = bytes2hex(sha256(bytes))
        # Named by content: data that did not change keeps its file, which the
        # checkpoints that link it share instead of each pinning a copy.
        file = (use_sidecar ? "sidecar-" : "data-") * "$(first(sha, 32)).jls"
        existing = joinpath(dir, file)
        if !(file in written) && !(isfile(existing) && filesize(existing) == nbytes)
            tmp_file = joinpath(dir, file * ".tmp")
            write(tmp_file, bytes)
            _enforce_private_file_perms!(tmp_file)
            push!(written, file)
        end
        _GROUP_SNAPSHOT_CACHE[cache_key] = _GroupSnapshotCacheEntry(
            nameof(mod), call, sigs, sorted_user_types, immutable_only, nbytes, use_sidecar, file, sha)
        entry = Dict{String, Any}("file" => file, "names" => sorted_names, "sha256" => sha,
                                  "user_types" => sorted_user_types)
        if use_sidecar
            entry["sidecar"] = true
            entry["bytes"] = nbytes
            for n in g.names
                byname[n]["sidecar"] = file
                byname[n]["sidecar_bytes"] = nbytes
            end
        end
        push!(stored, entry)
    end
    usertypes = Set(t for g in stored for t in g["user_types"])
    manifest = Dict{String, Any}(
        "format" => REVIVAL_FORMAT, "call" => call, "module" => string(nameof(mod)), "workspace" => WORKSPACE_ROOT[],
        "environment" => environment_identity(),
        "load_path" => copy(LOAD_PATH), "active_project" => something(Base.active_project(), ""),
        "cwd" => pwd(), "env" => Dict(k => v for (k, v) in ENV if get(INITIAL_ENV[], k, nothing) != v),
        "env_removed" => [k for k in keys(INITIAL_ENV[]) if !haskey(ENV, k)],
        "definitions" => DEFINITION_LOG, "bindings" => bindings, "data" => stored,
        "pins" => [
            Dict{String, Any}(
                "name" => string(entry.name),
                "source" => entry.source,
                "expr_hex" => entry.expr_hex,
                "call" => entry.call,
            )
            for (_, entry) in sort!(collect(PIN_REGISTRY); by=kv -> string(kv.first))
        ],
        "type_fingerprints" => Dict(t => type_fingerprint(mod, t) for t in usertypes),
        "used_files" => [[p, collect(s), c] for (p, (s, c)) in USED_FILES],
        "workspace_packages" => Dict(string(nameof(mod_)) => Dict(k => collect(v) for (k, v) in snap) for (mod_, snap) in WORKSPACE_PACKAGES),
        "quarantined_packages" => copy(QUARANTINED_PACKAGES),
        "processes" => [first(cmd, 200) for (_, cmd, _) in background_processes()],
        "dropped_processes" => dropped_processes,
        "dropped_process_count" => length(dropped_processes),
        "bytes" => total, "sidecar_bytes" => sidecar_total, "seconds" => round(time() - started, digits=3))
    for f in written
        dest = joinpath(dir, f)
        Base.Filesystem.rename(joinpath(dir, f * ".tmp"), dest)
        _enforce_private_file_perms!(dest)
    end
    write_state_file!(dir, "manifest.json", JSON.json(manifest))   # the commit point
    LAST_SAVED_CALL[] = call
    for k in hit_cache_keys
        e = get(_GROUP_SNAPSHOT_CACHE, k, nothing)
        e === nothing || (e.saved_call = call)
    end
    LAST_SNAPSHOT_SECONDS[] = time() - started
    keep = Set(String(g["file"]) for g in stored)
    for f in readdir(dir)
        (startswith(f, "data-") || startswith(f, "sidecar-")) && !(f in keep) && rm(joinpath(dir, f); force=true)
    end
    return manifest
end

# --- revival -------------------------------------------------------------

"""
    revival_module_name() -> Union{Nothing, String}

The eval-module name the last kernel used, so this one can take it: values
of kernel-defined types deserialize only into a module of the same name.
"""
function _canonical_workspace_path(p::AbstractString)::String
    s = strip(String(p))
    isempty(s) && return ""
    resolved = ispath(s) ? (try realpath(s) catch; abspath(s) end) : abspath(s)
    normed = replace(normpath(resolved), '\\' => '/')
    while length(normed) > 1 && endswith(normed, '/')
        normed = chop(normed)
    end
    return normed
end

function _same_workspace_path(saved, current)::Bool
    (saved isa AbstractString && current isa AbstractString) || return false
    cs = _canonical_workspace_path(saved)
    cc = _canonical_workspace_path(current)
    return !isempty(cs) && cs == cc
end

function _retire_mismatched_snapshot!(dir::AbstractString)::Union{Nothing, String}
    isdir(dir) || return nothing
    ts = string(round(Int, time() * 1000))
    dest = joinpath(dir, "retired-workspace-mismatch-" * ts)
    suffix = 0
    while ispath(dest)
        suffix += 1
        dest = joinpath(dir, "retired-workspace-mismatch-" * ts * "-" * string(suffix))
    end
    mkpath(dest)
    moved_any = false
    for name in readdir(dir)
        (name == "manifest.json" || name == "last_call" || name == "started_call" ||
         startswith(name, "data-") || startswith(name, "sidecar-")) || continue
        src = joinpath(dir, name)
        isfile(src) || continue
        try
            Base.Filesystem.rename(src, joinpath(dest, name))
            moved_any = true
        catch err
            err isa InterruptException && rethrow(err)
            @debug "revival: failed to retire mismatched snapshot entry" src exception=err
        end
    end
    if !moved_any
        try
            rm(dest; recursive=true, force=true)
        catch err
            err isa InterruptException && rethrow(err)
            @debug "revival: failed to clean empty mismatch backup dir" dest exception=err
        end
        return nothing
    end
    return dest
end

function revival_module_name()
    dir = effective_state_dir()
    path = joinpath(dir, "manifest.json")
    isempty(dir) || !isfile(path) ? nothing : try
        m = read_json(path)
        _same_workspace_path(get(m, "workspace", nothing), WORKSPACE_ROOT[]) ? String(m["module"]) : nothing
    catch err
        err isa InterruptException && rethrow(err)
        @debug "revival: failed to read manifest for module name" path exception=err
        nothing
    end
end

fmt_binding(b) = "$(b["name"]) ($(b["type"]), call $(b["call"]))"

# A list line that stays readable at any size: in full while short, then as
# names only, then as the first names and a count; varinfo() has the rest.
const REPORT_LIST_CHARS = 1500
function short_list(heading::String, items::Vector{String})
    line = "  $heading: " * join(items, ", ")
    length(line) <= REPORT_LIST_CHARS && return line
    names = [first(split(i, " ("; limit=2)) for i in items]
    shown = String[]; n = 0
    for nm in names
        n + length(nm) + 2 > REPORT_LIST_CHARS && break
        push!(shown, nm); n += length(nm) + 2
    end
    rest = length(names) - length(shown)
    return "  $heading ($(length(items))): " * join(shown, ", ") *
           (rest > 0 ? ", and $rest more (varinfo() lists every binding)" : "")
end

"""
    revive_state!() -> String

Rebuilds the last snapshot's state in this kernel, and returns the report the
first call shows.
"""
read_or_empty(path) = isfile(path) ? read(path, String) : ""

function revive_state!(; mode::Union{Nothing, Symbol, AbstractString}=nothing,
                       revival_summary::Union{Nothing, Symbol, AbstractString}=nothing)
    t0 = time_ns()
    eff_mode = mode === nothing ? revival_mode() : begin
        s = Symbol(lowercase(strip(String(mode))))
        s in (:eager, :lazy) || throw(ArgumentError("revive_state! mode must be :eager or :lazy, got $(repr(mode))"))
        s
    end
    eff_summary = revival_summary === nothing ? revival_summary_mode() : _normalize_revival_summary_mode(revival_summary)
    elapsed_ms() = round((time_ns() - t0) / 1.0e6; digits=1)
    dir = effective_state_dir()
    path = joinpath(dir, "manifest.json")
    if isempty(dir) || !isfile(path)
        LAZY_REVIVAL_MANIFEST[] = nothing
        previous = !isempty(dir) && (isfile(joinpath(dir, "last_call")) || isfile(joinpath(dir, "started_call")))
        return revival_observation!(; lost=previous ? ["previous live state: no complete snapshot remains"] : String[],
            summary_mode=string(eff_summary), elapsed_ms=elapsed_ms(),
            text=previous ? "[revival] No complete snapshot remains. Prior live state is lost; workspace files remain." : "")
    end
    m = try
        read_json(path)
    catch e
        LAZY_REVIVAL_MANIFEST[] = nothing
        return revival_observation!(; lost=["previous bindings (snapshot inventory unreadable)"],
            uncertain=["previous binding inventory could not be established"],
            summary_mode=string(eff_summary), elapsed_ms=elapsed_ms(),
            text="[revival] The previous kernel stopped, and its snapshot could not be read " *
                 "($(first(sprint(showerror, e), 160))). Nothing was revived; files in the workspace remain.")
    end
    get(m, "format", 0) == REVIVAL_FORMAT || return revival_observation!(; lost=["previous snapshot: incompatible format"],
        summary_mode=string(eff_summary), elapsed_ms=elapsed_ms(),
        text="[revival] The previous kernel's snapshot is in an unknown format ($(get(m, "format", 0)); current $REVIVAL_FORMAT). Nothing was revived.")
    # A state saved for another workspace belongs to another task: never revive
    # its bindings, surface an explicit workspace_mismatch diagnostic, and
    # auto-retire the previous snapshot before Turn 1 can clobber it.
    saved_ws = get(m, "workspace", nothing)
    if !_same_workspace_path(saved_ws, WORKSPACE_ROOT[])
        LAZY_REVIVAL_MANIFEST[] = nothing
        retired = _retire_mismatched_snapshot!(dir)
        saved_s = saved_ws === nothing ? "<unset>" : String(saved_ws)
        cur_s = WORKSPACE_ROOT[]
        backup_note = retired === nothing ? "" : " Previous snapshot retired safely to $(retired) (not clobbered)."
        msg = "[revival] Workspace mismatch: snapshot was saved for workspace $(repr(saved_s)), " *
              "but this kernel opened $(repr(cur_s)). Nothing was revived." * backup_note
        return revival_observation!(;
            state_override="workspace_mismatch",
            lost=["previous world (saved for workspace $(saved_s), not $(cur_s))"],
            saved_call=get(m, "call", nothing),
            summary_mode=string(eff_summary),
            elapsed_ms=elapsed_ms(),
            text=msg,
        )
    end
    return _revive_from_manifest!(m, eff_mode, eff_summary, t0)
end

"""
    Palette.materialize_revival!(; revival_summary=nothing) -> String

Replays a snapshot that was deferred under `revival_mode="lazy"` (`PALETTE_REVIVAL_MODE=lazy`),
materializing all saved definitions and bindings on demand. No-op when nothing is deferred.
"""
function materialize_revival!(; revival_summary::Union{Nothing, Symbol, AbstractString}=nothing)
    eff_summary = revival_summary === nothing ? revival_summary_mode() : _normalize_revival_summary_mode(revival_summary)
    t0 = time_ns()
    m = LAZY_REVIVAL_MANIFEST[]
    m === nothing && return ""
    LAZY_REVIVAL_MANIFEST[] = nothing
    return _revive_from_manifest!(m, :eager, eff_summary, t0)
end

function _remap_stale_palette_project(p::AbstractString)
    s = String(p)
    isempty(s) && return s
    pkg_dir = pkgdir(@__MODULE__)
    pkg_dir === nothing && return s
    cur_proj = joinpath(pkg_dir, "Project.toml")
    isfile(cur_proj) || return s
    norm_s = replace(s, '\\' => '/')
    norm_cur = replace(cur_proj, '\\' => '/')
    if occursin(r"/palette/versions/[^/]+/Project\.toml$", norm_s) && norm_s != norm_cur
        return cur_proj
    end
    return s
end

function _revive_from_manifest!(m::Dict{String, Any}, eff_mode::Symbol, eff_summary::Symbol=:full, t0::UInt64=time_ns())
    state = get_kernel_state()
    mod = state.eval_module
    call = Int(m["call"])

    # Keep the current launcher's managed package environment available when
    # reviving a snapshot created before broker provisioning was configured.
    # Snapshot ENV changes cannot replace host-selected managed mounts or private lab containment.
    package_environment = get(INITIAL_ENV[], "PALETTE_PACKAGE_ENVIRONMENT", "")
    initial_blas = get(INITIAL_ENV[], "PALETTE_BLAS_THREADS", "")
    # The environment turn code set up: where packages load from, and where it works.
    # Only what this kernel can see; the rest is named in the report.
    saved_load_path = String[_remap_stale_palette_project(x) for x in String.(m["load_path"])]
    saved_active_project = _remap_stale_palette_project(String(m["active_project"]))
    empty!(LOAD_PATH); append!(LOAD_PATH, filter(!unseen_path, saved_load_path))
    isempty(package_environment) || package_environment in LOAD_PATH || push!(LOAD_PATH, package_environment)
    isempty(saved_active_project) || unseen_path(saved_active_project) || (Base.ACTIVE_PROJECT[] = saved_active_project)
    isdir(m["cwd"]) && cd(m["cwd"])
    for (k, v) in m["env"]; ENV[k] = v; end
    for k in m["env_removed"]; delete!(ENV, k); end
    isempty(package_environment) || (ENV["PALETTE_PACKAGE_ENVIRONMENT"] = package_environment)
    if !isempty(initial_blas) && !haskey(m["env"], "PALETTE_BLAS_THREADS")
        ENV["PALETTE_BLAS_THREADS"] = initial_blas
    end
    try
        apply_configured_blas_threads!()
    catch
    end

    if eff_mode === :lazy
        LAZY_REVIVAL_MANIFEST[] = m
        deferred_names = String[string(b["name"]) for b in get(m, "bindings", Any[])]
        n_defs = length(get(m, "definitions", Any[]))
        dropped_procs = String[string(p) for p in get(m, "dropped_processes", String[])]
        elapsed_ms = round((time_ns() - t0) / 1.0e6; digits=1)
        msg = if eff_summary === :compact
            "[revival:lazy] call $(call): deferred=$(length(deferred_names)), defs=$(n_defs), dropped_processes=$(length(dropped_procs)), $(elapsed_ms) ms"
        else
            "[revival:lazy] Deferred $(length(deferred_names)) binding(s) and $(n_defs) definition(s) from call $(call); call Palette.materialize_revival!() to replay on demand."
        end
        REVIVAL_OBSERVATION[] = Dict{String, Any}(
            "state" => "lazy_deferred",
            "states" => ["lazy_deferred"],
            "saved_call" => call,
            "restored" => String[],
            "rebuilt" => String[],
            "stale" => String[],
            "lost" => String[],
            "uncertain" => String[],
            "dropped_processes" => dropped_procs,
            "dropped_process_count" => length(dropped_procs),
            "summary_mode" => string(eff_summary),
            "elapsed_ms" => elapsed_ms,
            "deferred" => deferred_names,
            "deferred_count" => length(deferred_names),
            "deferred_definitions" => n_defs,
            "text" => msg,
        )
        return msg
    end
    LAZY_REVIVAL_MANIFEST[] = nothing

    bindings_by_name = Dict(b["name"] => b for b in m["bindings"])
    include_alias_names = Set{String}(n for (n, b) in bindings_by_name if b["type"] == "module" && b["class"] == "definition")
    legacy_include_alias_names = Set{String}(n for (n, b) in bindings_by_name
                                             if b["type"] == "module" &&
                                                (b["class"] == "definition" || (get(b, "const", false) === true && b["class"] != "ephemeral")))
    # Definitions, in call order. Package code loads first from `using`.
    errors = Dict{String, String}()
    changed_files = Set{String}()
    quarantined_items = String[]
    quarantine_dirty = Ref(false)
    pending = Any[]
    # The latest include of a path is the code the world runs for it; an earlier
    # one still replays (it may define names the latest no longer does), but only
    # the latest says whether the file changed.
    latest = Dict(e["path"] => e for e in m["definitions"] if e["kind"] == "include")
    for e in m["definitions"]
        if get(e, "quarantined", false) === true
            q_why = String(get(e, "quarantine_reason", "quarantined after prior revival failure"))
            foreach(n -> errors[n] = "quarantined (skipped retry): $q_why", e["names"])
            label = isempty(e["names"]) ? String(get(e, "kind", "def")) : join(e["names"], ", ")
            label in quarantined_items || push!(quarantined_items, label)
            continue
        end
        if e["kind"] == "include"
            p = e["path"]
            superseded = latest[p] !== e
            alias_names = haskey(e, "aliases") ?
                Set{String}(n for n in String.(e["aliases"]) if n in include_alias_names) :
                legacy_include_alias_names
            pinned = get(e, "pinned", nothing)
            if pinned isa AbstractDict
                # A restored checkpoint's include: its code is the checkpoint's
                # copy, whatever the workspace file says now.
                sources = pinned_sources(pinned)
                if sources isa String
                    foreach(n -> errors[n] = sources, e["names"])
                    e["quarantined"] = true; e["quarantine_reason"] = sources; quarantine_dirty[] = true
                    continue
                end
                for (file, st) in file_definitions(p; sources, alias_names)
                    push!(pending, (file, st, e))
                end
                continue
            end
            if !isfile(p)
                miss_msg = "$(relpath(p, WORKSPACE_ROOT[])) is gone"
                foreach(n -> errors[n] = miss_msg, e["names"])
                e["quarantined"] = true; e["quarantine_reason"] = miss_msg; quarantine_dirty[] = true
                continue
            end
            superseded ||
                ((e["stamp"] !== nothing && Tuple(e["stamp"]) != file_stamp(p)) || (get(e, "sha256", nothing) !== nothing && file_sha(p) != e["sha256"])) &&
                push!(changed_files, p)
            for (file, st) in file_definitions(p; alias_names)
                push!(pending, (file, st, e))
            end
        else
            # One unreadable definition costs only the names it binds, not the
            # whole revival.
            st = try
                logged_statement(e)
            catch err
                err isa InterruptException && rethrow()
                qmsg = "its definition could not be read back ($(typeof(err)))"
                e["kind"] == "const" || foreach(n -> errors[n] = qmsg, e["names"])
                e["quarantined"] = true; e["quarantine_reason"] = qmsg; quarantine_dirty[] = true
                continue
            end
            if e["kind"] == "const"
                parts = module_alias_parts(st)
                parts === nothing && continue
                b = get(bindings_by_name, string(parts.name), nothing)
                (b !== nothing && b["type"] == "module" && b["class"] != "ephemeral") || continue
            elseif e["kind"] == "module_alias"
                parts = module_alias_parts(st)
                parts === nothing && continue
                b = get(bindings_by_name, string(parts.name), nothing)
                (b === nothing || (b["type"] == "module" && b["class"] == "definition")) || continue
            end
            push!(pending, (nothing, st, e))
        end
    end
    # Keep original order among replacements of the same binding, but build
    # foundational providers before eager consumers. Only deferred nodes run later.
    alias_indices = Set{Int}(i for (i, (_, st, e)) in enumerate(pending)
                             if e["kind"] == "module_alias" ||
                                (module_alias_parts(st) !== nothing && definition_kind(st) != "using"))
    providers = Dict{String, Vector{Int}}()
    names_by_item = [statement_names(st, definition_kind(st)) for (_, st, _) in pending]
    for (i, names_) in enumerate(names_by_item), name in names_
        push!(get!(providers, name, Int[]), i)
    end
    using_indices = [i for (i, (_, st, _)) in enumerate(pending) if definition_kind(st) == "using"]
    item_requires = [reconstruction_dependencies(st) for (_, st, _) in pending]
    alias_provider_names = Set{String}(name for i in alias_indices for name in names_by_item[i])
    dependencies = [Set{Int}() for _ in pending]
    value_dependencies = [String[] for _ in pending]
    for (i, (_, st, e)) in enumerate(pending)
        e["requires"] = item_requires[i]
        for name in e["requires"]
            options = [j for j in get(providers, name, Int[])
                       if j != i && (definition_kind(pending[j][2]) != "using" ||
                                     (!(name in names_by_item[i]) && !any(n -> n in item_requires[j], names_by_item[i])))]
            if !isempty(options)
                earlier = filter(j -> j < i, options)
                push!(dependencies[i], isempty(earlier) ? first(options) : last(earlier))
            elseif !(name in names_by_item[i]) && any(b -> b["name"] == name, m["bindings"])
                push!(value_dependencies[i], name)
            elseif i in alias_indices && !(name in names_by_item[i]) &&
                   !isdefined(Base, Symbol(name)) && !isdefined(Core, Symbol(name))
                for j in using_indices
                    any(n -> n in item_requires[j], names_by_item[i]) || push!(dependencies[i], j)
                end
            end
        end
        if !(i in alias_indices) && !isempty(alias_provider_names)
            for name in _body_alias_references(st, alias_provider_names)
                name in names_by_item[i] && continue
                options = [j for j in get(providers, name, Int[]) if j != i && j in alias_indices]
                isempty(options) && continue
                earlier = filter(j -> j < i, options)
                push!(dependencies[i], isempty(earlier) ? first(options) : last(earlier))
            end
        end
        for name in names_by_item[i]
            earlier = filter(j -> j < i &&
                                  !(pending[j][2] isa Expr && pending[j][2].head === :using &&
                                    st isa Expr && st.head === :module),
                             get(providers, name, Int[]))
            isempty(earlier) || push!(dependencies[i], last(earlier))
        end
    end
    done = Set{Int}(); attempted = Set{Int}()
    function replay(items)
        waiting = Set{Int}()
        for item in items
            index = findfirst(p -> p === item, pending)
            index === nothing && error("Reconstruction item is absent from its dependency graph")
            push!(waiting, index)
        end
        failures = Any[]
        while !isempty(waiting)
            ready = sort!([i for i in waiting if issubset(dependencies[i], done) && all(n -> latest_isdefined(mod, Symbol(n)), value_dependencies[i])])
            isempty(ready) && break
            for i in ready
                delete!(waiting, i); push!(attempted, i)
                file, st, e = pending[i]
                try
                    if i in alias_indices && (parts = module_alias_parts(st)) !== nothing
                        target = _resolve_pure_module_value(mod, parts.rhs)
                        target isa Module || error("module alias target $(parts.rhs) did not resolve to a Module")
                        if latest_isdefined(mod, parts.name) && latest_global(mod, parts.name) === target &&
                           (!parts.is_const || Base.invokelatest(isconst, mod, parts.name))
                            push!(done, i)
                            for n in names_by_item[i]; delete!(errors, n); end
                            continue
                        end
                    end
                    file === nothing ? Core.eval(mod, st) : task_local_storage(:SOURCE_PATH, file) do
                        Core.eval(mod, st)
                    end
                    push!(done, i)
                    for n in names_by_item[i]; delete!(errors, n); end
                catch err
                    push!(failures, (pending[i], first(sprint(showerror, err isa LoadError ? err.error : err), 160)))
                end
            end
        end
        for i in sort!(collect(waiting))
            roots = [join(names_by_item[j], ",") for j in sort!(collect(setdiff(dependencies[i], done)))]
            append!(roots, [n for n in value_dependencies[i] if !latest_isdefined(mod, Symbol(n))])
            push!(failures, (pending[i], "unavailable reconstruction prerequisites: " * join(roots, "; ")))
        end
        return failures
    end
    failed = with_logger(DocReplacementFilter(current_logger())) do
        replay(pending)
    end
    sync_kernel_modules_to_main!(mod)

    # Everything after the replay runs in the world the replay made: checks
    # call methods it defined (an @enum's names, a type's `show`).
    return Base.invokelatest(finish_revival, m, mod, state, call, pending, failed, errors, changed_files, replay, attempted, eff_summary, t0, quarantined_items, quarantine_dirty)
end

function finish_revival(m, mod, state, call, pending, failed, errors, changed_files, replay, attempted,
                        eff_summary::Symbol=:full, t0::UInt64=time_ns(),
                        quarantined_items::Vector{String}=String[], quarantine_dirty::Base.RefValue{Bool}=Ref(false))
    dir = effective_state_dir()
    lines = String[]
    exact = String[]; rebuilt = String[]; approx = String[]; stale = String[]; lost = String[]; ephem = String[]
    dropped_procs = String[string(p) for p in get(m, "dropped_processes", String[])]
    # Bindings found the same as when they were saved, for a restore's receipt.
    same = Set{String}()
    pins = pinned_files(m["definitions"])
    # Data, when this is the environment it was saved in.
    envnow = environment_identity()
    envthen = m["environment"]
    bindings = Dict(b["name"] => b for b in m["bindings"])
    data_block = if envthen["julia"] != envnow["julia"]
        "it was saved by Julia $(envthen["julia"]) and this is $(envnow["julia"])"
    elseif envthen["manifest"] != envnow["manifest"]
        "the package environment changed since it was saved"
    else
        nothing
    end
    values = Dict{String, Any}()
    bound = Set{String}()
    quarantined_names = Set{String}(n for (n, b) in bindings if get(b, "quarantined", false) === true)
    groups = collect(m["data"])
    while true
        progress_before = (length(groups), length(attempted), length(bound))
        remaining = Any[]
        for g in groups
            names = String.(g["names"])
            if data_block === nothing && !isempty(names) && all(n -> n in quarantined_names, names)
                for n in names
                    b = bindings[n]
                    b["class"] = "runtime"
                    b["reason"] = String(get(b, "reason", get(b, "quarantine_reason", "quarantined after prior revival failure")))
                    n in quarantined_items || push!(quarantined_items, n)
                end
                continue
            end
            if data_block === nothing && any(t -> type_fingerprint(mod, t) === nothing, g["user_types"])
                push!(remaining, g)
                continue
            end
            why = data_block
            if why === nothing
                bad = [t for t in g["user_types"] if get(m["type_fingerprints"], t, nothing) != type_fingerprint(mod, t)]
                isempty(bad) || (why = "type $(join(bad, ", ")) is defined differently now")
            end
            file = joinpath(dir, g["file"])
            is_sidecar = get(g, "sidecar", false) === true
            if why === nothing
                kind_label = is_sidecar ? "sidecar" : "data"
                why = !isfile(file) ? "its $(kind_label) file is missing" :
                      file_sha(file) != g["sha256"] ? "its $(kind_label) file is damaged" : nothing
                if why === nothing
                    try
                        d = open(file, "r") do io
                            Base.invokelatest(deserialize, io)
                        end
                        for n in names
                            values[n] = d[n]
                        end
                    catch err
                        why = "reading it failed: $(first(sprint(showerror, err), 160))"
                    end
                end
            end
            if why !== nothing
                for n in names
                    bindings[n]["class"] = "runtime"
                    bindings[n]["reason"] = why
                    if data_block === nothing
                        bindings[n]["quarantined"] = true
                        bindings[n]["quarantine_reason"] = why
                        quarantine_dirty[] = true
                    end
                end
            end
        end
        groups = remaining
        for (n, v) in collect(values)
            n in bound && continue
        b = bindings[n]
        try
            Core.eval(mod, Expr(b["const"] ? :const : :global, Expr(:(=), Symbol(n), QuoteNode(v))))
        catch err
            err isa InterruptException && rethrow()
            delete!(values, n)
            b["class"] = "runtime"
            b["reason"] = "binding it again failed: $(first(sprint(showerror, err), 160))"
            b["quarantined"] = true
            b["quarantine_reason"] = b["reason"]
            quarantine_dirty[] = true
        end
            push!(bound, n)
        end
        blocked = [item for (item, _) in failed if !(findfirst(p -> p === item, pending) in attempted)]
        failed = with_logger(DocReplacementFilter(current_logger())) do
            [filter(pair -> findfirst(p -> p === pair[1], pending) in attempted, failed); replay(blocked)]
        end
        (length(groups), length(attempted), length(bound)) == progress_before && break
    end
    for g in groups, n in g["names"]
        bindings[n]["class"] = "runtime"
        bindings[n]["reason"] = "unavailable type reconstruction prerequisites: " * join([t for t in g["user_types"] if type_fingerprint(mod, t) === nothing], ", ")
        if data_block === nothing
            bindings[n]["quarantined"] = true
            bindings[n]["quarantine_reason"] = bindings[n]["reason"]
            quarantine_dirty[] = true
        end
    end
    for (item, err) in failed
        if get(item[3], "quarantined", false) !== true
            item[3]["quarantined"] = true
            item[3]["quarantine_reason"] = err
            quarantine_dirty[] = true
        end
        for n in item[3]["names"]
            errors[n] = "rebuilding it failed: $err"
        end
        # A method of a function that is not the session's own (`Base.show(…) = …`)
        # has no binding to report it under.
        any(n -> haskey(bindings, n), item[3]["names"]) ||
            push!(lost, "the definition from call $(item[3]["call"]) `$(one_line(item[2]))`: rebuilding it failed: $err")
    end

    # Workspace packages (`using` makes no binding for them): loaded again from
    # the workspace, and said to differ when their sources changed.
    changed_packages = Set{String}()
    empty!(QUARANTINED_PACKAGES)
    q_pkgs = Dict{String, String}(string(k) => string(v) for (k, v) in get(m, "quarantined_packages", Dict{String, Any}()))
    for (name, saved) in sort!(collect(get(m, "workspace_packages", Dict())); by=first)
        if haskey(q_pkgs, name)
            QUARANTINED_PACKAGES[name] = q_pkgs[name]
            push!(changed_packages, name)
            push!(lost, "$name (workspace package): quarantined after prior revival failure ($(q_pkgs[name]))")
            name in quarantined_items || push!(quarantined_items, name)
            continue
        end
        loaded = [mm for (k, mm) in Base.loaded_modules if k.name == name && pathof(mm) !== nothing &&
                  startswith(pathof(mm), WORKSPACE_ROOT[] * "/")]
        if isempty(loaded)
            push!(changed_packages, name)
            push!(lost, "$name (workspace package): it did not load again")
            q_pkgs[name] = "it did not load again"
            QUARANTINED_PACKAGES[name] = "it did not load again"
            m["quarantined_packages"] = q_pkgs
            quarantine_dirty[] = true
            for e in m["definitions"]
                if get(e, "kind", "") == "using" && name in get(e, "names", String[]) && get(e, "quarantined", false) !== true
                    e["quarantined"] = true
                    e["quarantine_reason"] = "workspace package $name did not load again"
                end
            end
        elseif Dict(k => Tuple(v) for (k, v) in saved) != source_snapshot(dirname(pathof(loaded[1])))
            push!(changed_packages, name)
            push!(approx, "$name (workspace package): loaded again from sources that changed since")
        else
            push!(rebuilt, "$name (workspace package)")
        end
    end
    # Re-mmap registered disk-backed read-only arrays from their manifest recipes.
    mmapped = Dict{String, Bool}()
    empty!(MMAP_BINDINGS)
    for (n, b) in bindings
        b["class"] == "mmap" || continue
        if get(b, "quarantined", false) === true
            b["class"] = "runtime"
            b["reason"] = String(get(b, "reason", get(b, "quarantine_reason", "quarantined after prior revival failure")))
            n in quarantined_items || push!(quarantined_items, n)
            continue
        end
        spec = get(b, "mmap", nothing)
        if !(spec isa AbstractDict)
            b["class"] = "runtime"
            b["reason"] = "mmap revival metadata is missing"
            b["quarantined"] = true; b["quarantine_reason"] = b["reason"]; quarantine_dirty[] = true
            continue
        end
        mpath = String(get(spec, "path", ""))
        eltag = String(get(spec, "eltype", ""))
        mdims = Tuple(Int.(get(spec, "dims", Int[])))
        moffset = Int64(get(spec, "offset", 0))
        old_stamp = get(spec, "stamp", nothing)
        if !isfile(mpath)
            b["class"] = "runtime"
            b["reason"] = "mmap backing file is missing: $mpath"
            b["quarantined"] = true; b["quarantine_reason"] = b["reason"]; quarantine_dirty[] = true
            continue
        end
        try
            T = _mmap_resolve_type(mod, eltag)
            arr = _open_readonly_mmap(mpath, T, mdims, moffset)
            Core.eval(mod, Expr(b["const"] ? :const : :global, Expr(:(=), Symbol(n), QuoteNode(arr))))
            now_stamp = collect(file_stamp(mpath))
            MMAP_BINDINGS[Symbol(n)] = Dict{String, Any}(
                "path" => mpath,
                "eltype" => _mmap_type_tag(T),
                "dims" => Int[mdims...],
                "offset" => moffset,
                "objectid" => objectid(arr),
                "stamp" => now_stamp,
            )
            values[n] = arr
            mmapped[n] = old_stamp !== nothing && Tuple(old_stamp) != Tuple(now_stamp)
        catch err
            err isa InterruptException && rethrow()
            b["class"] = "runtime"
            b["reason"] = "re-mmapping $mpath failed: $(first(sprint(showerror, err), 160))"
            b["quarantined"] = true; b["quarantine_reason"] = b["reason"]; quarantine_dirty[] = true
        end
    end

    # Restore non-serialized RAM pin recipes lazily (do NOT execute constructors during revival).
    empty!(PIN_REGISTRY)
    for p in get(m, "pins", Any[])
        p isa AbstractDict && haskey(p, "name") || continue
        pname = Symbol(p["name"])
        PIN_REGISTRY[pname] = PinnedEntry(
            pname,
            nothing,
            false,
            nothing,
            get(p, "source", nothing),
            get(p, "expr_hex", nothing),
            Int(get(p, "call", call)),
        )
    end
    for (n, b) in bindings
        b["class"] == "pin" || continue
        if get(b, "quarantined", false) === true
            b["class"] = "runtime"
            b["reason"] = String(get(b, "reason", get(b, "quarantine_reason", "quarantined after prior revival failure")))
            n in quarantined_items || push!(quarantined_items, n)
            continue
        end
        pin_sym = Symbol(get(b, "pin_name", n))
        entry = get(PIN_REGISTRY, pin_sym, nothing)
        if entry !== nothing && (entry.source !== nothing || entry.expr_hex !== nothing)
            ref = PinnedRef(pin_sym)
            try
                if !(b["const"] && latest_isdefined(mod, Symbol(n)) && latest_global(mod, Symbol(n)) === ref &&
                     Base.invokelatest(isconst, mod, Symbol(n)))
                    Core.eval(mod, Expr(b["const"] ? :const : :global, Expr(:(=), Symbol(n), QuoteNode(ref))))
                end
                values[n] = ref
            catch err
                err isa InterruptException && rethrow()
                b["class"] = "runtime"
                b["reason"] = "re-binding pin :$(pin_sym) failed: $(first(sprint(showerror, err), 160))"
                b["quarantined"] = true; b["quarantine_reason"] = b["reason"]; quarantine_dirty[] = true
            end
        else
            b["class"] = "runtime"
            b["reason"] = "pinned constructor recipe for :$(pin_sym) is unavailable"
            b["quarantined"] = true; b["quarantine_reason"] = b["reason"]; quarantine_dirty[] = true
        end
    end

    # Rehydrate Pharos.CodeGraph bindings sub-second from persisted (root, digest) metadata + disk cache.
    cg_rehydrated = Dict{String, Bool}()
    for (n, b) in bindings
        b["class"] == "codegraph" || continue
        if get(b, "quarantined", false) === true
            b["class"] = "runtime"
            b["reason"] = String(get(b, "reason", get(b, "quarantine_reason", "quarantined after prior revival failure")))
            n in quarantined_items || push!(quarantined_items, n)
            continue
        end
        spec = get(b, "codegraph", nothing)
        if !(spec isa AbstractDict)
            b["class"] = "runtime"
            b["reason"] = "CodeGraph revival metadata is missing"
            b["quarantined"] = true; b["quarantine_reason"] = b["reason"]; quarantine_dirty[] = true
            continue
        end
        cg_root = String(get(spec, "root", ""))
        saved_digest = String(get(spec, "digest", ""))
        if !isdir(cg_root) || !isdefined(@__MODULE__, :Pharos)
            b["class"] = "runtime"
            b["reason"] = "CodeGraph root is unavailable: $cg_root"
            b["quarantined"] = true; b["quarantine_reason"] = b["reason"]; quarantine_dirty[] = true
            continue
        end
        try
            g, _ = _load_codegraph!(cg_root; use_cache=true)
            Core.eval(mod, Expr(b["const"] ? :const : :global, Expr(:(=), Symbol(n), QuoteNode(g))))
            values[n] = g
            cg_rehydrated[n] = !isempty(saved_digest) && String(Pharos.digest(g)) != saved_digest
        catch err
            err isa InterruptException && rethrow()
            b["class"] = "runtime"
            b["reason"] = "CodeGraph rehydration for $cg_root failed: $(first(sprint(showerror, err), 160))"
            b["quarantined"] = true; b["quarantine_reason"] = b["reason"]; quarantine_dirty[] = true
        end
    end

    # Check each binding against what the old kernel had: definitions first,
    # because data that refers to a definition is only as exact as it is.
    inexact = changed_packages
    ordered = sort!(collect(bindings); by=nb -> (nb[2]["class"] in ("definition", "import") ? 0 : 1, nb[1]))
    for (n, b) in ordered
        cls = b["class"]
        if cls == "definition"
            now = b["check"] isa String && startswith(b["check"], "value:") ?
                  (latest_isdefined(mod, Symbol(n)) ?
                   "value:" * Base.invokelatest(repr, latest_global(mod, Symbol(n))) : nothing) :
                  startswith(b["type"], "function") ? method_set(mod, n) : type_fingerprint(mod, n)
            if haskey(errors, n) || now === nothing
                qreason = get(errors, n, "its definition was not found in any call's top-level code")
                if get(b, "quarantined", false) !== true
                    b["quarantined"] = true; b["quarantine_reason"] = qreason; quarantine_dirty[] = true
                else
                    n in quarantined_items || push!(quarantined_items, n)
                end
                push!(inexact, n)
                push!(lost, "$(fmt_binding(b)): $qreason")
            elseif now != b["check"]
                push!(inexact, n)
                push!(approx, "$(fmt_binding(b)): rebuilt, but its methods or fields differ from before")
            elseif any(e -> e["kind"] == "include" && n in e["names"] && e["path"] in changed_files, m["definitions"])
                push!(inexact, n)
                push!(approx, "$(fmt_binding(b)): rebuilt from a file that changed since")
            elseif b["type"] == "module" && latest_isdefined(mod, Symbol(n)) &&
                   latest_global(mod, Symbol(n)) isa Module &&
                   string(nameof(Base.moduleroot(latest_global(mod, Symbol(n))))) in changed_packages
                push!(inexact, n)
                push!(approx, "$(fmt_binding(b)): rebuilt from a workspace package whose sources changed since")
            else
                push!(rebuilt, fmt_binding(b))
                push!(same, n)
            end
        elseif cls == "import"
            changed = get(get(m, "workspace_packages", Dict()), n, nothing)
            if !latest_isdefined(mod, Symbol(n))
                qreason = get(errors, n, "its `using`/`import` was not found")
                if get(b, "quarantined", false) !== true
                    b["quarantined"] = true; b["quarantine_reason"] = qreason; quarantine_dirty[] = true
                    for e in m["definitions"]
                        if get(e, "kind", "") == "using" && n in get(e, "names", String[]) && get(e, "quarantined", false) !== true
                            e["quarantined"] = true; e["quarantine_reason"] = qreason
                        end
                    end
                else
                    n in quarantined_items || push!(quarantined_items, n)
                end
                push!(lost, "$n (module): $qreason")
            elseif changed !== nothing && Dict(k => Tuple(v) for (k, v) in changed) != source_snapshot(dirname(something(pathof(latest_global(mod, Symbol(n))), "/x/x")))
                push!(approx, "$n (module): loaded again from workspace sources that changed since")
            else
                push!(rebuilt, "$n (module)")
                push!(same, n)
            end
        elseif cls == "mmap" && haskey(mmapped, n)
            if mmapped[n]
                push!(stale, "$(fmt_binding(b)): mmap backing file changed on disk")
                push!(same, n)
            else
                push!(exact, fmt_binding(b))
                push!(same, n)
            end
        elseif cls == "pin" && haskey(values, n)
            push!(exact, fmt_binding(b))
            push!(same, n)
        elseif cls == "codegraph" && haskey(cg_rehydrated, n)
            if cg_rehydrated[n]
                push!(stale, "$(fmt_binding(b)): CodeGraph files changed since snapshot (rehydrated from disk cache)")
                push!(same, n)
            else
                push!(rebuilt, "$(fmt_binding(b)) (CodeGraph rehydrated)")
                push!(same, n)
            end
        elseif cls == "data" && haskey(values, n)
            origin = get(b, "origin", Dict{String, Any}())
            sources = binding_sources(origin, b["call"])
            changed_paths = [p for (p, evidence) in sources if world_source_changed(p, evidence, pins; strong=true)]
            origin["strong_stale_sources"] = changed_paths
            changed = [relpath(p, WORKSPACE_ROOT[]) for p in changed_paths]
            superseded = any(artifact_changed, get(origin, "artifacts", Dict{String, Any}[]))
            superseded && append!(changed, ["tracked artifact authority/content superseded"])
            types = String.(get(b, "user_types", String[]))
            owners = Set(startswith(t, "@workspace:") ? first(split(t[length("@workspace:") + 1:end], '.')) : t for t in types)
            refers = sort!(collect(intersect(owners, inexact)))
            if !isempty(refers)
                push!(approx, "$(fmt_binding(b)): restored, but it refers to $(join(refers, ", ")), which is not the same as before")
            elseif isempty(changed)
                push!(exact, fmt_binding(b))
                push!(same, n)
            else
                # The value is the one saved; the files it came from changed.
                push!(stale, "$(fmt_binding(b)): $(join(changed, ", ")) changed since")
                push!(same, n)
            end
        elseif cls == "ephemeral"
            push!(ephem, fmt_binding(b))
        elseif cls == "dropped_process"
            n in dropped_procs || push!(dropped_procs, n)
        else
            r = get(b, "recipe", "")
            push!(lost, "$(fmt_binding(b)): $(get(b, "reason", "not revived"))" * (isempty(r) ? "" : "; it came from `$r`"))
        end
    end
    bound_pins = Set{String}(string(get(b, "pin_name", n)) for (n, b) in bindings if b["class"] == "pin" && haskey(values, n))
    for pname in sort!(collect(keys(PIN_REGISTRY)))
        sp = string(pname)
        sp in bound_pins || push!(rebuilt, "pin :$sp (lazy recipe)")
    end

    # This kernel continues the old one's call numbers, past calls that
    # completed after the snapshot or stopped, and its file tracking.
    last = max(call, something(tryparse(Int, strip(read_or_empty(joinpath(dir, "last_call")))), call))
    stopped = stopped_call(dir, last)
    hist = state.execution_history
    base = get(_HISTORY_OFFSET, state, 0)
    if last - base > MAX_KERNEL_LOG_ENTRIES
        empty!(hist)
        base = last - MAX_KERNEL_LOG_ENTRIES
        _HISTORY_OFFSET[state] = base
    end
    while base + length(hist) < last
        push!(hist, ExecutionRecord(uuid4(), Dates.now(), "", true, nothing, 0.0))
    end
    stopped === nothing ||
        _push_history!(state, ExecutionRecord(uuid4(), Dates.now(), stopped.code, false, "the kernel stopped during this call", 0.0))
    empty!(DEFINITION_LOG)
    append!(DEFINITION_LOG, m["definitions"])
    if quarantine_dirty[] && !isempty(dir) && isfile(joinpath(dir, "manifest.json"))
        try
            write_state_file!(dir, "manifest.json", JSON.json(m))
        catch err
            err isa InterruptException && rethrow()
        end
    end
    for (p, s, c) in m["used_files"]
        # A pinned file's values came from the checkpoint copy the world runs.
        haskey(pins, p) || (USED_FILES[p] = (Tuple(s), c))
    end
    for (n, b) in bindings
        sym = Symbol(n)
        if (haskey(values, n) || b["class"] == "definition") && latest_isdefined(mod, sym)
            value = latest_global(mod, sym)
            BINDING_SEEN[sym] = (objectid(value), b["call"])
            BINDING_ORIGINS[sym] = Dict{String, Any}(get(b, "origin", Dict()))
            origin = BINDING_ORIGINS[sym]
            get(origin, "definition", nothing) isa AbstractDict &&
                (origin["definition"] = Dict{String, Any}(origin["definition"]))
            value isa Union{Type, Module} && (BINDING_IDENTITIES[sym] = value)
            CALL_FILES[b["call"]] = [(String(p), (Float64(s[1]), Int(s[2]))) for (p, s) in b["files"]]
        end
    end

    restoring = RESTORE_INFO[] !== nothing && !haskey(RESTORE_INFO[], "error")
    receipt = nothing
    if restoring
        receipt, receipt_lines = restore_receipt!(same, envthen, envnow)
        append!(lines, receipt_lines)
        data_block === nothing || push!(lines, "  Its data could not be restored because $data_block.")
    else
        push!(lines, "[revival] The previous kernel stopped. This kernel revived the state saved at the end of call $call" *
                     (data_block === nothing ? "." : "; its data could not be restored because $data_block."))
    end
    !restoring && last > call &&
        push!(lines, "  $(uppercasefirst(calls_text(call + 1, last))) completed after this state was saved: " *
                     "what $(calls_pronoun(call + 1, last)) changed in the kernel is lost; files written to the workspace remain.")
    if stopped !== nothing
        assigned = top_level_names(stopped.code)
        push!(lines, "  Call $(stopped.call) was running when the kernel stopped: what it changed in the kernel is lost" *
                     (isempty(assigned) ? "" : " (it assigns $(join(assigned, ", ")))") * "; files it wrote to the workspace remain.")
    end
    procs = String.(get(m, "processes", String[]))
    isempty(procs) || push!(lines, "  Background processes stopped with the previous kernel: " *
                                   join(("`$(first(c, 100))`" for c in procs), ", ") * ". Start them again if you need them.")
    # What needs attention first: a long report is cut in the middle for the
    # model (in the 12h run it reached 23 KB), so the lists that only confirm
    # come last and are shortened.
    isempty(lost) || push!(lines, "  not revived: " * join(lost, "; "))
    isempty(approx) || push!(lines, "  not the same as before: " * join(approx, "; "))
    isempty(stale) || push!(lines, "  restored but stale (a file it was computed from changed): " * join(stale, "; "))
    isempty(rebuilt) || push!(lines, short_list("rebuilt from source", rebuilt))
    isempty(exact) || push!(lines, short_list("restored exactly", exact))
    isempty(ephem) || push!(lines, short_list("ephemeral (RAM-only, skipped by design)", ephem))
    isempty(dropped_procs) || push!(lines, short_list("auto-dropped completed processes", dropped_procs))
    isempty(bindings) && isempty(dropped_procs) && push!(lines, "  (the previous kernel had no bindings)")
    unseen = filter(unseen_path, unique!([_remap_stale_palette_project(String(m["active_project"])); [_remap_stale_palette_project(x) for x in String.(m["load_path"])]]))
    isempty(unseen) || push!(lines, "  The saved active project or LOAD_PATH named " * join(("`$p`" for p in unseen), ", ") *
                                    ", which is not visible to this kernel (a new runtime generation or a removed checkout); " *
                                    "the kernel keeps its own project.")
    push!(lines, "  Packages were loaded again, and LOAD_PATH, the active project, ENV and the working directory were restored. " *
                 "Other runtime state starts fresh: random number streams, settings changed inside packages, open handles. " *
                 "Files in the workspace are unchanged.")
    uncertain = copy(approx)
    !restoring && last > call && push!(uncertain, "$(calls_text(call + 1, last)) completed after the saved snapshot")
    stopped === nothing || push!(uncertain, "call $(stopped.call) stopped before it completed")
    quarantined_list = unique!(sort!(quarantined_items))
    elapsed_ms = round((time_ns() - t0) / 1.0e6; digits=1)
    report_text = if eff_summary === :compact
        restored_count = length(exact) + length(rebuilt) + length(stale) + length(approx)
        skipped_count = length(lost) + length(ephem)
        state_tag = (!isempty(lost) || !isempty(uncertain)) ? "partial" : "ok"
        extras = String["exact=$(length(exact))", "rebuilt=$(length(rebuilt))"]
        isempty(stale) || push!(extras, "stale=$(length(stale))")
        isempty(approx) || push!(extras, "changed=$(length(approx))")
        attn = String[]
        data_block === nothing || push!(attn, "data_blocked=true")
        (!restoring && last > call) && push!(attn, "post_snapshot_calls=$(last - call)")
        stopped === nothing || push!(attn, "stopped_call=$(stopped.call)")
        isempty(procs) || push!(attn, "stopped_bg_procs=$(length(procs))")
        isempty(quarantined_list) || push!(attn, "quarantined=$(length(quarantined_list))")
        attn_str = isempty(attn) ? "" : ", " * join(attn, ", ")
        "[revival] call $(call) ($(state_tag)): restored=$(restored_count) ($(join(extras, ", "))), skipped=$(skipped_count) (lost=$(length(lost)), ephemeral=$(length(ephem))), dropped_processes=$(length(dropped_procs))$(attn_str), $(elapsed_ms) ms"
    else
        join(lines, "\n")
    end
    text = revival_observation!(; restored=exact, rebuilt, stale, lost, uncertain,
        dropped_processes=dropped_procs, quarantined=quarantined_list, saved_call=call,
        summary_mode=string(eff_summary), elapsed_ms=elapsed_ms, text=report_text)
    receipt === nothing || (REVIVAL_OBSERVATION[]["checkpoint"] = receipt)
    return text
end

"""
    clear_revival_quarantine!() -> Int

Clears quarantine flags from in-memory `DEFINITION_LOG`, `QUARANTINED_PACKAGES`,
and the active `manifest.json` snapshot (if present) so previously broken
definitions/packages will be retried on the next revival.
"""
function clear_revival_quarantine!()::Int
    cleared = length(QUARANTINED_PACKAGES)
    empty!(QUARANTINED_PACKAGES)
    for e in DEFINITION_LOG
        if pop!(e, "quarantined", false) === true
            cleared += 1
        end
        pop!(e, "quarantine_reason", nothing)
    end
    dir = effective_state_dir()
    path = joinpath(dir, "manifest.json")
    if !isempty(dir) && isfile(path)
        try
            m = read_json(path)
            dirty = false
            if haskey(m, "quarantined_packages")
                delete!(m, "quarantined_packages")
                dirty = true
            end
            for e in get(m, "definitions", Any[])
                e isa AbstractDict || continue
                (haskey(e, "quarantined") || haskey(e, "quarantine_reason")) && (dirty = true)
                pop!(e, "quarantined", nothing); pop!(e, "quarantine_reason", nothing)
            end
            for b in get(m, "bindings", Any[])
                b isa AbstractDict || continue
                (haskey(b, "quarantined") || haskey(b, "quarantine_reason")) && (dirty = true)
                pop!(b, "quarantined", nothing); pop!(b, "quarantine_reason", nothing)
            end
            dirty && write_state_file!(dir, "manifest.json", JSON.json(m))
        catch err
            err isa InterruptException && rethrow()
        end
    end
    return cleared
end
