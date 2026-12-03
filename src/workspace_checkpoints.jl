# Structural Time-Traveling Workspace Checkpoints
# Content-addressed snapshots of session eval_module variable bindings with
# copy-on-write sharing for pure immutables and deep isolation for mutables.

struct _CheckpointEntry
    name::Symbol
    value::Any
    digest::UInt64
    val_type::DataType
    approx_bytes::Int
    is_const::Bool
end

struct _WorkspaceCheckpoint
    name::Symbol
    timestamp::Float64
    world_age::UInt
    approx_bytes::Int
    entries::Dict{Symbol, _CheckpointEntry}
    eval_module::Module
end

const WORKSPACE_CHECKPOINTS = Dict{Symbol, _WorkspaceCheckpoint}()
const WORKSPACE_CHECKPOINT_ORDER = Symbol[]
const WORKSPACE_CHECKPOINTS_USED = Ref(false)
const _CLEARED_WORKSPACE_BINDINGS = WeakKeyDict{Module, Set{Symbol}}()

const _CP_SKIP_VALUES = Union{Module, Function, Type, Task, IO, Base.Process, Base.ProcessChain}
const _STRUCT_HASH_SEED = UInt64(0x9e3779b97f4a7c15)

function _contains_mutable(@nospecialize(x), seen::Union{Nothing, IdDict{Any, Nothing}}=nothing)::Bool
    isbits(x) && return false
    (x isa String || x isa Symbol || x isa _CP_SKIP_VALUES) && return false
    ismutable(x) && return true
    if seen === nothing
        seen = IdDict{Any, Nothing}()
    elseif haskey(seen, x)
        return false
    end
    seen[x] = nothing
    if x isa Tuple
        for el in x
            _contains_mutable(el, seen) && return true
        end
        return false
    elseif x isa NamedTuple
        return _contains_mutable(Tuple(x), seen)
    end
    nf = nfields(x)
    for i in 1:nf
        if isdefined(x, i) && _contains_mutable(getfield(x, i), seen)
            return true
        end
    end
    return false
end

function _clone_cow(@nospecialize(x))
    _contains_mutable(x) || return x
    return try
        deepcopy(x)
    catch
        x
    end
end

@inline function _hash_isbits_array_bytes(x::Array{T}, h::UInt64)::UInt64 where {T}
    bytes = reinterpret(UInt8, vec(x))
    n = length(bytes)
    nwords = n >>> 3
    if nwords > 0
        words = reinterpret(UInt64, view(bytes, 1:(nwords << 3)))
        @inbounds for i in 1:nwords
            w = ltoh(words[i])
            h = xor(h, w) * UInt64(0x9e3779b97f4a7c15)
            h = xor(h, h >>> 30)
        end
    end
    rem_start = (nwords << 3) + 1
    if rem_start <= n
        tail = UInt64(0)
        @inbounds for j in rem_start:n
            tail |= UInt64(bytes[j]) << (8 * (j - rem_start))
        end
        h = xor(h, tail) * UInt64(0x9e3779b97f4a7c15)
        h = xor(h, h >>> 30)
    end
    return h
end

function _structural_hash(@nospecialize(x), seen::Union{Nothing, IdDict{Any, UInt64}}=nothing)::UInt64
    h = UInt64(hash(typeof(x)))
    if isbits(x) || x isa String || x isa Symbol || x isa _CP_SKIP_VALUES
        return UInt64(hash(x, h))
    elseif x isa Array && isprimitivetype(eltype(x))
        h = UInt64(hash(axes(x), h))
        return _hash_isbits_array_bytes(x, h)
    end
    if seen === nothing
        seen = IdDict{Any, UInt64}()
    else
        existing = get(seen, x, UInt64(0))
        existing != UInt64(0) && return existing
    end
    token = UInt64(hash(UInt64(length(seen) + 1), _STRUCT_HASH_SEED))
    seen[x] = token
    if x isa AbstractArray
        h = UInt64(hash(axes(x), h))
        for i in eachindex(x)
            if x isa Array
                if isassigned(x, i)
                    h = UInt64(hash(_structural_hash(x[i], seen), h))
                else
                    h = UInt64(hash(UInt64(0xdeadbeefcafebabe), h))
                end
            else
                h = UInt64(hash(_structural_hash(x[i], seen), h))
            end
        end
        return h
    elseif x isa AbstractDict
        h = UInt64(hash(length(x), h))
        acc = UInt64(0)
        for (k, v) in x
            kh = _structural_hash(k, seen)
            vh = _structural_hash(v, seen)
            acc ⊻= UInt64(hash(vh, kh))
        end
        return UInt64(hash(acc, h))
    elseif x isa AbstractSet
        h = UInt64(hash(length(x), h))
        acc = UInt64(0)
        for v in x
            acc ⊻= _structural_hash(v, seen)
        end
        return UInt64(hash(acc, h))
    elseif x isa Tuple
        h = UInt64(hash(length(x), h))
        for el in x
            h = UInt64(hash(_structural_hash(el, seen), h))
        end
        return h
    elseif x isa NamedTuple
        h = UInt64(hash(keys(x), h))
        return UInt64(hash(_structural_hash(Tuple(x), seen), h))
    else
        nf = nfields(x)
        h = UInt64(hash(nf, h))
        for i in 1:nf
            if isdefined(x, i)
                h = UInt64(hash(_structural_hash(getfield(x, i), seen), h))
            else
                h = UInt64(hash(UInt64(0xbadf00d000000000) + UInt64(i), h))
            end
        end
        return h
    end
end

function _equal_isbits_arrays(a::Array{T}, b::Array{T})::Bool where {T}
    axes(a) == axes(b) || return false
    @inbounds for i in eachindex(a)
        a[i] === b[i] || return false
    end
    return true
end

function _structural_equal(@nospecialize(a), @nospecialize(b),
                           seen::Union{Nothing, IdDict{Tuple{UInt, UInt}, Bool}}=nothing)::Bool
    typeof(a) === typeof(b) || return false
    a === b && return true
    (isbits(a) || a isa Symbol || a isa _CP_SKIP_VALUES) && return false
    a isa String && return a == b
    if a isa Array && isbitstype(eltype(a))
        return _equal_isbits_arrays(a, b)
    end
    pair = (objectid(a), objectid(b))
    if seen === nothing
        seen = IdDict{Tuple{UInt, UInt}, Bool}()
    elseif haskey(seen, pair)
        return seen[pair]
    end
    seen[pair] = true
    if a isa AbstractArray
        axes(a) == axes(b) || return false
        for i in eachindex(a)
            if a isa Array
                aa = isassigned(a, i)
                ab = isassigned(b, i)
                aa == ab || return false
                aa && (_structural_equal(a[i], b[i], seen) || return false)
            else
                _structural_equal(a[i], b[i], seen) || return false
            end
        end
        return true
    elseif a isa AbstractDict
        length(a) == length(b) || return false
        for (k, v) in a
            if haskey(b, k)
                _structural_equal(v, b[k], seen) || return false
            else
                found = false
                for (bk, bv) in b
                    if _structural_equal(k, bk, seen) && _structural_equal(v, bv, seen)
                        found = true
                        break
                    end
                end
                found || return false
            end
        end
        return true
    elseif a isa AbstractSet
        length(a) == length(b) || return false
        for v in a
            if !(v in b)
                any(bv -> _structural_equal(v, bv, seen), b) || return false
            end
        end
        return true
    elseif a isa Tuple
        length(a) == length(b) || return false
        for i in eachindex(a)
            _structural_equal(a[i], b[i], seen) || return false
        end
        return true
    elseif a isa NamedTuple
        keys(a) === keys(b) || return false
        return _structural_equal(Tuple(a), Tuple(b), seen)
    else
        nf = nfields(a)
        nf == 0 && return isequal(a, b)
        for i in 1:nf
            da = isdefined(a, i)
            db = isdefined(b, i)
            da == db || return false
            da && (_structural_equal(getfield(a, i), getfield(b, i), seen) || return false)
        end
        return true
    end
end

function _approx_binding_bytes(@nospecialize(v))::Int
    sz = try
        safe_summarysize(v)
    catch
        nothing
    end
    sz !== nothing && return Int(sz)
    return isbits(v) ? Int(sizeof(v)) : 0
end

function _snapshot_workspace_entries(mod::Module; clone::Bool=true, measure_bytes::Bool=true)
    entries = Dict{Symbol, _CheckpointEntry}()
    total_bytes = 0
    tomb = get(_CLEARED_WORKSPACE_BINDINGS, mod, nothing)
    for sym in sort!(Base.invokelatest(names, mod; all=true, imported=false))
        session_binding(mod, sym) || continue
        latest_isdefined(mod, sym) || continue
        v = latest_global(mod, sym)
        v isa _CP_SKIP_VALUES && continue
        if tomb !== nothing && sym in tomb
            v === nothing && continue
            delete!(tomb, sym)
        end
        snap_val = clone ? _clone_cow(v) : v
        dig = _structural_hash(snap_val)
        nbytes = measure_bytes ? _approx_binding_bytes(snap_val) : 0
        total_bytes += nbytes
        is_c = Base.invokelatest(isconst, mod, sym)
        entries[sym] = _CheckpointEntry(sym, snap_val, dig, typeof(snap_val), nbytes, is_c)
    end
    return entries, total_bytes
end

function _clear_workspace_checkpoints!()
    empty!(WORKSPACE_CHECKPOINTS)
    empty!(WORKSPACE_CHECKPOINT_ORDER)
    empty!(_CLEARED_WORKSPACE_BINDINGS)
    WORKSPACE_CHECKPOINTS_USED[] = false
    return nothing
end

"""
    checkpoint!(name::Symbol; mod::Union{Nothing, Module}=nothing)
        -> NamedTuple{(:name, :timestamp, :binding_count, :world_age, :approx_bytes)}

Capture a content-addressed workspace snapshot of variable bindings in `mod`
(defaulting to the active session `eval_module`). Pure immutables are shared
copy-on-write; mutable containers and nested mutables are deep-isolated.
"""
function checkpoint!(name::Symbol; mod::Union{Nothing, Module}=nothing)
    target_mod = mod === nothing ? get_kernel_state().eval_module : mod
    entries, total_bytes = _snapshot_workspace_entries(target_mod; clone=true, measure_bytes=true)
    ts = time()
    wa = Base.get_world_counter()
    cp = _WorkspaceCheckpoint(name, ts, wa, total_bytes, entries, target_mod)
    WORKSPACE_CHECKPOINTS[name] = cp
    filter!(n -> n !== name, WORKSPACE_CHECKPOINT_ORDER)
    push!(WORKSPACE_CHECKPOINT_ORDER, name)
    WORKSPACE_CHECKPOINTS_USED[] = true
    return (
        name=name,
        timestamp=ts,
        binding_count=length(entries),
        world_age=wa,
        approx_bytes=total_bytes,
    )
end

const _CheckpointSummary = NamedTuple{
    (:name, :timestamp, :binding_count, :world_age, :approx_bytes),
    Tuple{Symbol, Float64, Int, UInt, Int},
}

"""
    workspace_checkpoints() -> Vector{NamedTuple}

Return metadata summaries `(name, timestamp, binding_count, world_age, approx_bytes)`
for all captured workspace checkpoints in chronological creation order.
"""
function workspace_checkpoints()::Vector{_CheckpointSummary}
    out = _CheckpointSummary[]
    for name in WORKSPACE_CHECKPOINT_ORDER
        cp = get(WORKSPACE_CHECKPOINTS, name, nothing)
        cp === nothing && continue
        push!(out, (
            name=cp.name,
            timestamp=cp.timestamp,
            binding_count=length(cp.entries),
            world_age=cp.world_age,
            approx_bytes=cp.approx_bytes,
        ))
    end
    return out
end

function _require_workspace_checkpoint(name::Symbol)::_WorkspaceCheckpoint
    cp = get(WORKSPACE_CHECKPOINTS, name, nothing)
    cp === nothing && throw(ArgumentError("unknown workspace checkpoint :$name"))
    return cp
end

"""
    diff_checkpoint(from::Symbol, to::Union{Nothing, Symbol}=nothing; mod::Union{Nothing, Module}=nothing)
        -> NamedTuple{(:added, :removed, :changed, :type_changed, :world_delta)}

Compare checkpoint `from` against checkpoint `to`, or against the live workspace
when `to === nothing`.
"""
function diff_checkpoint(from::Symbol, to::Union{Nothing, Symbol}=nothing;
                         mod::Union{Nothing, Module}=nothing)
    cp_from = _require_workspace_checkpoint(from)
    to_entries, to_world = if to === nothing
        target_mod = mod === nothing ? cp_from.eval_module : mod
        ents, _ = _snapshot_workspace_entries(target_mod; clone=false, measure_bytes=false)
        ents, Base.get_world_counter()
    else
        cp_to = _require_workspace_checkpoint(to)
        cp_to.entries, cp_to.world_age
    end

    from_entries = cp_from.entries
    added = Symbol[]
    removed = Symbol[]
    changed = Symbol[]
    type_changed = Symbol[]

    for sym in sort!(collect(keys(to_entries)))
        haskey(from_entries, sym) || push!(added, sym)
    end
    for sym in sort!(collect(keys(from_entries)))
        ef = from_entries[sym]
        et = get(to_entries, sym, nothing)
        if et === nothing
            push!(removed, sym)
        elseif ef.val_type !== et.val_type
            push!(type_changed, sym)
        elseif ef.value !== et.value && !_structural_equal(ef.value, et.value)
            push!(changed, sym)
        end
    end

    world_delta = Int64(to_world) - Int64(cp_from.world_age)
    return (
        added=added,
        removed=removed,
        changed=changed,
        type_changed=type_changed,
        world_delta=world_delta,
    )
end

"""
    restore_checkpoint!(name::Symbol; mod::Union{Nothing, Module}=nothing)
        -> NamedTuple{(:name, :restored, :cleared, :skipped_const)}

Restore non-`const` workspace bindings to their state captured in `name`
(copy-on-write cloning mutables so repeated rollbacks stay isolated), clear
newly added non-`const` bindings to `nothing`, and report any bindings that
could not be modified or cleared because they are declared `const`.
"""
function restore_checkpoint!(name::Symbol; mod::Union{Nothing, Module}=nothing)
    cp = _require_workspace_checkpoint(name)
    target_mod = mod === nothing ? cp.eval_module : mod
    live_entries, _ = _snapshot_workspace_entries(target_mod; clone=false, measure_bytes=false)

    state = GLOBAL_STATE[]
    is_session_mod = state !== nothing && target_mod === state.eval_module

    restored = Symbol[]
    skipped_const = Symbol[]

    for sym in sort!(collect(keys(cp.entries)))
        entry = cp.entries[sym]
        if latest_isdefined(target_mod, sym) && Base.invokelatest(isconst, target_mod, sym)
            live = get(live_entries, sym, nothing)
            unchanged = live !== nothing &&
                        live.val_type === entry.val_type &&
                        (live.value === entry.value || _structural_equal(live.value, entry.value))
            unchanged || push!(skipped_const, sym)
            continue
        end
        val = _clone_cow(entry.value)
        Core.eval(target_mod, Expr(:global, Expr(:(=), sym, QuoteNode(val))))
        push!(restored, sym)
        if is_session_mod
            delete!(EPHEMERAL_BINDINGS, sym)
            delete!(MMAP_BINDINGS, sym)
            state.variables[string(sym)] = val
        end
    end

    to_clear = Symbol[]
    for sym in sort!(collect(keys(live_entries)))
        haskey(cp.entries, sym) && continue
        if Base.invokelatest(isconst, target_mod, sym)
            push!(skipped_const, sym)
        else
            push!(to_clear, sym)
        end
    end

    clear_res = isempty(to_clear) ? (reset=Symbol[], skipped=Symbol[]) : _reset_bindings!(to_clear, target_mod)
    append!(skipped_const, clear_res.skipped)

    tomb = get(_CLEARED_WORKSPACE_BINDINGS, target_mod, nothing)
    if tomb !== nothing
        for sym in restored
            delete!(tomb, sym)
        end
    end
    if !isempty(clear_res.reset)
        t = tomb !== nothing ? tomb : get!(_CLEARED_WORKSPACE_BINDINGS, target_mod) do
            Set{Symbol}()
        end
        union!(t, clear_res.reset)
    end

    return (
        name=name,
        restored=restored,
        cleared=clear_res.reset,
        skipped_const=sort!(unique!(skipped_const)),
    )
end

"""
    drop_checkpoint!(name::Symbol) -> Bool

Delete the workspace checkpoint named `name`. Returns `true` if removed,
or `false` if no checkpoint with that name existed.
"""
function drop_checkpoint!(name::Symbol)::Bool
    haskey(WORKSPACE_CHECKPOINTS, name) || return false
    delete!(WORKSPACE_CHECKPOINTS, name)
    filter!(n -> n !== name, WORKSPACE_CHECKPOINT_ORDER)
    return true
end
