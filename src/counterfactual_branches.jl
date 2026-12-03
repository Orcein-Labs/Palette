# Counterfactual Persistent ArenaHAMT Branches for Palette
# Builds directly on Wave 5's `workspace_checkpoints.jl` with O(1)-fork persistent
# 8-way Merkle HAMT structural sharing (OrceinCore.ArenaHAMT semantics), per-branch
# WeakKeyDict tombstones, isolated counterfactual evaluation (Treg Laws 1 & 4),
# and explicit opt-in fail-closed branch merging.

# ==============================================================================
# 1. Deterministic 64/128-bit Hashing (Never Base.hash — Cross-Process Stable)
# ==============================================================================

const _HAMT_SEED_LO  = UInt64(0x243f6a8885a308d3)
const _HAMT_SEED_HI  = UInt64(0x13198a2e03707344)
const _HAMT_TAG_KEY  = UInt64(0x5041_4c5f_4b45_5931)
const _HAMT_TAG_LEAF = UInt64(0x5041_4c5f_4c45_4146)
const _HAMT_TAG_COLL = UInt64(0x5041_4c5f_434f_4c4c)
const _HAMT_TAG_NODE = UInt64(0x5041_4c5f_4e4f_4445)
const _HAMT_MAX_DEPTH = UInt8(21) # 21 * 3 = 63 bits; depth 21 takes bit 63

@inline function _det_mix64(x::UInt64)::UInt64
    x = xor(x, x >>> 30) * UInt64(0xbf58476d1ce4e5b9)
    x = xor(x, x >>> 27) * UInt64(0x94d049bb133111eb)
    return xor(x, x >>> 31)
end

@inline function _det_absorb128(lo::UInt64, hi::UInt64, w::UInt64)::Tuple{UInt64, UInt64}
    lo2 = _det_mix64(xor(lo, w) + UInt64(0x9e3779b97f4a7c15))
    hi2 = _det_mix64(xor(hi, bitrotate(w, 29)) + lo2)
    return (lo2, hi2)
end

@inline function _det_finalize128(lo::UInt64, hi::UInt64, tag::UInt64)::Tuple{UInt64, UInt64}
    lo1 = _det_mix64(xor(lo, tag))
    hi1 = _det_mix64(xor(hi, bitrotate(tag, 17)) + lo1)
    return (lo1, hi1)
end

@inline function _det_hash128_words(tag::UInt64, w1::UInt64, w2::UInt64, w3::UInt64, w4::UInt64)::Tuple{UInt64, UInt64}
    lo = xor(_HAMT_SEED_LO, tag)
    hi = xor(_HAMT_SEED_HI, bitrotate(tag, 19))
    lo, hi = _det_absorb128(lo, hi, w1)
    lo, hi = _det_absorb128(lo, hi, w2)
    lo, hi = _det_absorb128(lo, hi, w3)
    lo, hi = _det_absorb128(lo, hi, w4)
    return _det_finalize128(lo, hi, tag)
end

function _det_bytes_hash64(bytes::AbstractVector{UInt8}, seed::UInt64 = _HAMT_SEED_LO)::UInt64
    h = xor(seed, UInt64(length(bytes)) * UInt64(0x9e3779b97f4a7c15))
    n = length(bytes)
    nwords = n >>> 3
    if bytes isa Base.CodeUnits{UInt8, String} || bytes isa Vector{UInt8}
        @inbounds for i in 0:(nwords - 1)
            base = i << 3
            w = UInt64(bytes[base + 1]) |
                (UInt64(bytes[base + 2]) << 8) |
                (UInt64(bytes[base + 3]) << 16) |
                (UInt64(bytes[base + 4]) << 24) |
                (UInt64(bytes[base + 5]) << 32) |
                (UInt64(bytes[base + 6]) << 40) |
                (UInt64(bytes[base + 7]) << 48) |
                (UInt64(bytes[base + 8]) << 56)
            h = _det_mix64(xor(h, w))
        end
        rem_start = (nwords << 3) + 1
        if rem_start <= n
            tail = UInt64(0)
            @inbounds for j in rem_start:n
                tail |= UInt64(bytes[j]) << (8 * (j - rem_start))
            end
            h = _det_mix64(xor(h, tail))
        end
    else
        @inbounds for i in eachindex(bytes)
            h = _det_mix64(xor(h, UInt64(bytes[i]) + UInt64(i)))
        end
    end
    return _det_mix64(h)
end

@inline _det_str_hash64(s::AbstractString, seed::UInt64 = _HAMT_SEED_LO)::UInt64 =
    _det_bytes_hash64(codeunits(String(s)), seed)

@inline _det_sym_hash64(sym::Symbol)::UInt64 = _det_str_hash64(String(sym), _HAMT_TAG_KEY)

@inline _det_type_hash64(T::DataType)::UInt64 = _det_str_hash64(string(T), UInt64(0x5459_5045_4841_5348))
@inline _det_type_hash64(@nospecialize(T))::UInt64 = _det_str_hash64(string(T), UInt64(0x5459_5045_4841_5348))

@inline _det_isbits_hash(x::UInt64)::UInt64 = _det_mix64(x)
@inline _det_isbits_hash(x::Int64)::UInt64 = _det_mix64(reinterpret(UInt64, x))
@inline _det_isbits_hash(x::Float64)::UInt64 = _det_mix64(reinterpret(UInt64, x))
@inline _det_isbits_hash(x::UInt32)::UInt64 = _det_mix64(UInt64(x))
@inline _det_isbits_hash(x::Int32)::UInt64 = _det_mix64(UInt64(reinterpret(UInt32, x)))
@inline _det_isbits_hash(x::Float32)::UInt64 = _det_mix64(UInt64(reinterpret(UInt32, x)))
@inline _det_isbits_hash(x::Bool)::UInt64 = _det_mix64(x ? UInt64(1) : UInt64(0))
@inline _det_isbits_hash(x::Char)::UInt64 = _det_mix64(UInt64(reinterpret(UInt32, x)))
@inline _det_isbits_hash(::Nothing)::UInt64 = UInt64(0x4e4f_5448_494e_4700)

function _det_isbits_hash(@nospecialize(x))::UInt64
    nf = nfields(x)
    if nf > 0
        # Hash composite isbits structs/tuples field-by-field to avoid uninitialized padding bytes!
        h = _det_mix64(xor(_det_type_hash64(typeof(x)), UInt64(nf)))
        for i in 1:nf
            h = _det_mix64(xor(h, _det_structural_hash(getfield(x, i))))
        end
        return h
    end
    nb = sizeof(x)
    nb == 0 && return UInt64(0x5a45_524f_4249_5453)
    r = Ref(x)
    h = UInt64(nb) * UInt64(0x9e3779b97f4a7c15)
    GC.@preserve r begin
        ptr = Ptr{UInt8}(pointer_from_objref(r))
        @inbounds for i in 1:nb
            h = _det_mix64(xor(h, UInt64(unsafe_load(ptr, i)) + UInt64(i)))
        end
    end
    return h
end

function _det_structural_hash(@nospecialize(x), seen::Union{Nothing, IdDict{Any, UInt64}}=nothing)::UInt64
    h = _det_type_hash64(typeof(x))
    if isbits(x)
        return _det_mix64(xor(h, _det_isbits_hash(x)))
    elseif x isa String
        return _det_mix64(xor(h, _det_str_hash64(x)))
    elseif x isa Symbol
        return _det_mix64(xor(h, _det_sym_hash64(x)))
    elseif x isa _CP_SKIP_VALUES
        return _det_mix64(xor(h, _det_str_hash64(string(x))))
    elseif x isa Array && isprimitivetype(eltype(x))
        for d in size(x)
            h = _det_mix64(xor(h, UInt64(d)))
        end
        return _hash_isbits_array_bytes(x, h)
    end
    if seen === nothing
        seen = IdDict{Any, UInt64}()
    else
        existing = get(seen, x, UInt64(0))
        existing != UInt64(0) && return existing
    end
    token = _det_mix64(xor(UInt64(length(seen) + 1), _STRUCT_HASH_SEED))
    seen[x] = token
    if x isa AbstractArray
        for ax in axes(x)
            h = _det_mix64(xor(h, UInt64(first(ax))))
            h = _det_mix64(xor(h, UInt64(last(ax))))
        end
        for i in eachindex(x)
            if x isa Array
                if isassigned(x, i)
                    h = _det_mix64(xor(h, _det_structural_hash(x[i], seen)))
                else
                    h = _det_mix64(xor(h, UInt64(0xdeadbeefcafebabe)))
                end
            else
                h = _det_mix64(xor(h, _det_structural_hash(x[i], seen)))
            end
        end
        return h
    elseif x isa AbstractDict
        h = _det_mix64(xor(h, UInt64(length(x))))
        acc = UInt64(0)
        for (k, v) in x
            kh = _det_structural_hash(k, seen)
            vh = _det_structural_hash(v, seen)
            acc = xor(acc, _det_mix64(xor(kh, bitrotate(vh, 23))))
        end
        return _det_mix64(xor(h, acc))
    elseif x isa AbstractSet
        h = _det_mix64(xor(h, UInt64(length(x))))
        acc = UInt64(0)
        for v in x
            acc = xor(acc, _det_structural_hash(v, seen))
        end
        return _det_mix64(xor(h, acc))
    elseif x isa Tuple
        h = _det_mix64(xor(h, UInt64(length(x))))
        for el in x
            h = _det_mix64(xor(h, _det_structural_hash(el, seen)))
        end
        return h
    elseif x isa NamedTuple
        for k in keys(x)
            h = _det_mix64(xor(h, _det_sym_hash64(k)))
        end
        return _det_mix64(xor(h, _det_structural_hash(Tuple(x), seen)))
    else
        nf = nfields(x)
        h = _det_mix64(xor(h, UInt64(nf)))
        for i in 1:nf
            if isdefined(x, i)
                h = _det_mix64(xor(h, _det_structural_hash(getfield(x, i), seen)))
            else
                h = _det_mix64(xor(h, UInt64(0xbadf00d000000000) + UInt64(i)))
            end
        end
        return h
    end
end

# ==============================================================================
# 2. Persistent 8-Way Merkle HAMT (O(1) Fork, O(log_8 N) Assoc/Dissoc, O(1) Pruned Diff)
# ==============================================================================

struct _BranchHAMTLeaf
    merkle_lo::UInt64
    merkle_hi::UInt64
    key_hash::UInt64
    key::Symbol
    entry::_CheckpointEntry
    next_coll::Union{Nothing, _BranchHAMTLeaf}
    coll_len::UInt16
end

struct _BranchHAMTNode
    merkle_lo::UInt64
    merkle_hi::UInt64
    child_mask::UInt8
    leaf_mask::UInt8
    depth::UInt8
    count::UInt32
    slots::NTuple{8, Any}
end

struct _BranchHAMTRoot
    merkle_lo::UInt64
    merkle_hi::UInt64
    count::UInt32
    root::Union{Nothing, _BranchHAMTLeaf, _BranchHAMTNode}
end

const _EMPTY_HAMT_SLOTS = (nothing, nothing, nothing, nothing, nothing, nothing, nothing, nothing)
const _EMPTY_HAMT_ROOT = _BranchHAMTRoot(UInt64(0), UInt64(0), UInt32(0), nothing)

@inline _hamt_length(r::_BranchHAMTRoot)::Int = Int(r.count)
@inline _hamt_isempty(r::_BranchHAMTRoot)::Bool = r.root === nothing
@inline _hamt_equal_merkle(a::_BranchHAMTRoot, b::_BranchHAMTRoot)::Bool =
    a.count == b.count && a.merkle_lo == b.merkle_lo && a.merkle_hi == b.merkle_hi

function _merkle_hex(r::_BranchHAMTRoot)::String
    return string(r.merkle_hi; base=16, pad=16) * string(r.merkle_lo; base=16, pad=16)
end

@inline function _hamt_slot_index(kh::UInt64, depth::UInt8)::Int
    if depth < _HAMT_MAX_DEPTH
        return Int((kh >>> (Int(depth) * 3)) & UInt64(7))
    else
        return Int((kh >>> 63) & UInt64(1))
    end
end

@inline function _hamt_tuple_set8(t::NTuple{8, Any}, idx1::Int, val)::NTuple{8, Any}
    return (
        idx1 == 1 ? val : t[1],
        idx1 == 2 ? val : t[2],
        idx1 == 3 ? val : t[3],
        idx1 == 4 ? val : t[4],
        idx1 == 5 ? val : t[5],
        idx1 == 6 ? val : t[6],
        idx1 == 7 ? val : t[7],
        idx1 == 8 ? val : t[8],
    )
end

@inline function _hamt_leaf_entry_hash(key::Symbol, entry::_CheckpointEntry)::Tuple{UInt64, UInt64}
    hk = _det_sym_hash64(key)
    ht = _det_type_hash64(entry.val_type)
    hc = entry.is_const ? UInt64(1) : UInt64(0)
    return _det_hash128_words(_HAMT_TAG_LEAF, hk, ht, entry.digest, hc)
end

function _hamt_make_leaf(key::Symbol, entry::_CheckpointEntry, kh::UInt64,
                         next_coll::Union{Nothing, _BranchHAMTLeaf})::_BranchHAMTLeaf
    hlo, hhi = _hamt_leaf_entry_hash(key, entry)
    if next_coll === nothing
        return _BranchHAMTLeaf(hlo, hhi, kh, key, entry, nothing, UInt16(1))
    else
        mlo, mhi = _det_hash128_words(_HAMT_TAG_COLL, hlo, hhi, next_coll.merkle_lo, next_coll.merkle_hi)
        return _BranchHAMTLeaf(mlo, mhi, kh, key, entry, next_coll, next_coll.coll_len + UInt16(1))
    end
end

function _hamt_build_node(depth::UInt8, child_mask::UInt8, leaf_mask::UInt8,
                          slots::NTuple{8, Any})::_BranchHAMTNode
    hdr = (UInt64(child_mask) << 8) | UInt64(leaf_mask)
    lo, hi = _det_absorb128(xor(_HAMT_SEED_LO, _HAMT_TAG_NODE),
                            xor(_HAMT_SEED_HI, bitrotate(_HAMT_TAG_NODE, 19)), hdr)
    cnt = UInt32(0)
    @inbounds for s in 0:7
        bit = UInt8(1) << s
        slot = slots[s + 1]
        if (child_mask & bit) != UInt8(0)
            ch = slot::_BranchHAMTNode
            cnt += ch.count
            lo, hi = _det_absorb128(lo, hi, ch.merkle_lo)
            lo, hi = _det_absorb128(lo, hi, ch.merkle_hi)
        elseif (leaf_mask & bit) != UInt8(0)
            lf = slot::_BranchHAMTLeaf
            cnt += UInt32(lf.coll_len)
            lo, hi = _det_absorb128(lo, hi, lf.merkle_lo)
            lo, hi = _det_absorb128(lo, hi, lf.merkle_hi)
        end
    end
    lo, hi = _det_absorb128(lo, hi, UInt64(cnt))
    mlo, mhi = _det_finalize128(lo, hi, _HAMT_TAG_NODE)
    return _BranchHAMTNode(mlo, mhi, child_mask, leaf_mask, depth, cnt, slots)
end

@inline function _entry_same(a::_CheckpointEntry, b::_CheckpointEntry)::Bool
    return a === b || (
        a.name === b.name &&
        a.val_type === b.val_type &&
        a.digest == b.digest &&
        a.is_const == b.is_const &&
        (a.value === b.value || _structural_equal(a.value, b.value))
    )
end

function _hamt_coll_assoc(cur::Union{Nothing, _BranchHAMTLeaf}, key::Symbol,
                          entry::_CheckpointEntry, kh::UInt64)::_BranchHAMTLeaf
    cur === nothing && return _hamt_make_leaf(key, entry, kh, nothing)
    if key === cur.key
        _entry_same(cur.entry, entry) && return cur
        return _hamt_make_leaf(key, entry, kh, cur.next_coll)
    elseif String(key) < String(cur.key)
        return _hamt_make_leaf(key, entry, kh, cur)
    else
        new_tail = _hamt_coll_assoc(cur.next_coll, key, entry, kh)
        new_tail === cur.next_coll && return cur
        return _hamt_make_leaf(cur.key, cur.entry, cur.key_hash, new_tail)
    end
end

function _hamt_coll_dissoc(cur::Union{Nothing, _BranchHAMTLeaf},
                           key::Symbol)::Tuple{Union{Nothing, _BranchHAMTLeaf}, Bool}
    cur === nothing && return (nothing, false)
    if key === cur.key
        return (cur.next_coll, true)
    elseif String(key) < String(cur.key)
        return (cur, false)
    else
        new_tail, removed = _hamt_coll_dissoc(cur.next_coll, key)
        removed || return (cur, false)
        return (_hamt_make_leaf(cur.key, cur.entry, cur.key_hash, new_tail), true)
    end
end

function _hamt_split_leaf_assoc(ex::_BranchHAMTLeaf, key::Symbol, entry::_CheckpointEntry,
                                kh::UInt64, depth::UInt8)::Union{_BranchHAMTLeaf, _BranchHAMTNode}
    if ex.key_hash == kh
        return _hamt_coll_assoc(ex, key, entry, kh)
    end
    s_ex = _hamt_slot_index(ex.key_hash, depth)
    s_new = _hamt_slot_index(kh, depth)
    if s_ex != s_new
        new_lf = _hamt_make_leaf(key, entry, kh, nothing)
        slots = _hamt_tuple_set8(_hamt_tuple_set8(_EMPTY_HAMT_SLOTS, s_ex + 1, ex), s_new + 1, new_lf)
        lmask = (UInt8(1) << s_ex) | (UInt8(1) << s_new)
        return _hamt_build_node(depth, UInt8(0), lmask, slots)
    else
        sub = _hamt_split_leaf_assoc(ex, key, entry, kh, depth + UInt8(1))
        slots = _hamt_tuple_set8(_EMPTY_HAMT_SLOTS, s_ex + 1, sub)
        bit = UInt8(1) << s_ex
        if sub isa _BranchHAMTLeaf
            return _hamt_build_node(depth, UInt8(0), bit, slots)
        else
            return _hamt_build_node(depth, bit, UInt8(0), slots)
        end
    end
end

function _hamt_node_assoc(nd::_BranchHAMTNode, key::Symbol, entry::_CheckpointEntry,
                          kh::UInt64, depth::UInt8)::_BranchHAMTNode
    s = _hamt_slot_index(kh, depth)
    bit = UInt8(1) << s
    old = @inbounds nd.slots[s + 1]
    if (nd.child_mask & bit) != UInt8(0)
        old_ch = old::_BranchHAMTNode
        new_ch = _hamt_node_assoc(old_ch, key, entry, kh, depth + UInt8(1))
        new_ch === old_ch && return nd
        return _hamt_build_node(depth, nd.child_mask, nd.leaf_mask, _hamt_tuple_set8(nd.slots, s + 1, new_ch))
    elseif (nd.leaf_mask & bit) != UInt8(0)
        old_lf = old::_BranchHAMTLeaf
        sub = _hamt_split_leaf_assoc(old_lf, key, entry, kh, depth + UInt8(1))
        sub === old_lf && return nd
        new_slots = _hamt_tuple_set8(nd.slots, s + 1, sub)
        if sub isa _BranchHAMTLeaf
            return _hamt_build_node(depth, nd.child_mask, nd.leaf_mask, new_slots)
        else
            return _hamt_build_node(depth, nd.child_mask | bit, nd.leaf_mask & ~bit, new_slots)
        end
    else
        new_lf = _hamt_make_leaf(key, entry, kh, nothing)
        new_slots = _hamt_tuple_set8(nd.slots, s + 1, new_lf)
        return _hamt_build_node(depth, nd.child_mask, nd.leaf_mask | bit, new_slots)
    end
end

# Mandatory single-leaf collapse guarantees canonical order-independent 128-bit Merkle hashes!
function _hamt_node_dissoc(nd::_BranchHAMTNode, key::Symbol, kh::UInt64,
                           depth::UInt8)::Tuple{Union{Nothing, _BranchHAMTLeaf, _BranchHAMTNode}, Bool}
    s = _hamt_slot_index(kh, depth)
    bit = UInt8(1) << s
    old = @inbounds nd.slots[s + 1]
    new_cmask = nd.child_mask
    new_lmask = nd.leaf_mask
    new_slots = nd.slots

    if (nd.child_mask & bit) != UInt8(0)
        sub, changed = _hamt_node_dissoc(old::_BranchHAMTNode, key, kh, depth + UInt8(1))
        changed || return (nd, false)
        if sub === nothing
            new_cmask &= ~bit
            new_slots = _hamt_tuple_set8(new_slots, s + 1, nothing)
        elseif sub isa _BranchHAMTLeaf
            new_cmask &= ~bit
            new_lmask |= bit
            new_slots = _hamt_tuple_set8(new_slots, s + 1, sub)
        else
            new_slots = _hamt_tuple_set8(new_slots, s + 1, sub)
        end
    elseif (nd.leaf_mask & bit) != UInt8(0)
        ex = old::_BranchHAMTLeaf
        ex.key_hash == kh || return (nd, false)
        new_lf, removed = _hamt_coll_dissoc(ex, key)
        removed || return (nd, false)
        if new_lf === nothing
            new_lmask &= ~bit
            new_slots = _hamt_tuple_set8(new_slots, s + 1, nothing)
        else
            new_slots = _hamt_tuple_set8(new_slots, s + 1, new_lf)
        end
    else
        return (nd, false)
    end

    if new_cmask == UInt8(0)
        nl = count_ones(new_lmask)
        if nl == 0
            return (nothing, true)
        elseif nl == 1
            sole_s = trailing_zeros(new_lmask)
            return (@inbounds(new_slots[sole_s + 1])::_BranchHAMTLeaf, true)
        end
    end
    return (_hamt_build_node(depth, new_cmask, new_lmask, new_slots), true)
end

function _hamt_get(r::_BranchHAMTRoot, key::Symbol; kh::UInt64 = _det_sym_hash64(key))::Union{Nothing, _CheckpointEntry}
    cur = r.root
    cur === nothing && return nothing
    depth = UInt8(0)
    while true
        if cur isa _BranchHAMTLeaf
            lf::Union{Nothing, _BranchHAMTLeaf} = cur
            while lf !== nothing
                lf.key === key && return lf.entry
                lf = lf.next_coll
            end
            return nothing
        else
            nd = cur::_BranchHAMTNode
            s = _hamt_slot_index(kh, depth)
            bit = UInt8(1) << s
            if (nd.child_mask & bit) != UInt8(0)
                cur = @inbounds nd.slots[s + 1]
                depth += UInt8(1)
            elseif (nd.leaf_mask & bit) != UInt8(0)
                cur = @inbounds nd.slots[s + 1]
            else
                return nothing
            end
        end
    end
end

function _hamt_assoc(r::_BranchHAMTRoot, key::Symbol, entry::_CheckpointEntry;
                     kh::UInt64 = _det_sym_hash64(key))::_BranchHAMTRoot
    if r.root === nothing
        lf = _hamt_make_leaf(key, entry, kh, nothing)
        return _BranchHAMTRoot(lf.merkle_lo, lf.merkle_hi, UInt32(lf.coll_len), lf)
    elseif r.root isa _BranchHAMTLeaf
        ex = r.root::_BranchHAMTLeaf
        sub = _hamt_split_leaf_assoc(ex, key, entry, kh, UInt8(0))
        sub === ex && return r
        if sub isa _BranchHAMTLeaf
            return _BranchHAMTRoot(sub.merkle_lo, sub.merkle_hi, UInt32(sub.coll_len), sub)
        else
            return _BranchHAMTRoot(sub.merkle_lo, sub.merkle_hi, sub.count, sub)
        end
    else
        nd = r.root::_BranchHAMTNode
        new_nd = _hamt_node_assoc(nd, key, entry, kh, UInt8(0))
        new_nd === nd && return r
        return _BranchHAMTRoot(new_nd.merkle_lo, new_nd.merkle_hi, new_nd.count, new_nd)
    end
end

function _hamt_dissoc(r::_BranchHAMTRoot, key::Symbol; kh::UInt64 = _det_sym_hash64(key))::_BranchHAMTRoot
    r.root === nothing && return r
    if r.root isa _BranchHAMTLeaf
        ex = r.root::_BranchHAMTLeaf
        ex.key_hash == kh || return r
        new_lf, removed = _hamt_coll_dissoc(ex, key)
        removed || return r
        new_lf === nothing && return _EMPTY_HAMT_ROOT
        return _BranchHAMTRoot(new_lf.merkle_lo, new_lf.merkle_hi, UInt32(new_lf.coll_len), new_lf)
    else
        nd = r.root::_BranchHAMTNode
        sub, changed = _hamt_node_dissoc(nd, key, kh, UInt8(0))
        changed || return r
        sub === nothing && return _EMPTY_HAMT_ROOT
        if sub isa _BranchHAMTLeaf
            return _BranchHAMTRoot(sub.merkle_lo, sub.merkle_hi, UInt32(sub.coll_len), sub)
        else
            return _BranchHAMTRoot(sub.merkle_lo, sub.merkle_hi, sub.count, sub)
        end
    end
end

function _hamt_foreach_node(f::F, node::Union{Nothing, _BranchHAMTLeaf, _BranchHAMTNode}) where {F}
    node === nothing && return nothing
    if node isa _BranchHAMTLeaf
        cur::Union{Nothing, _BranchHAMTLeaf} = node
        while cur !== nothing
            f(cur.key, cur.entry)
            cur = cur.next_coll
        end
    else
        nd = node::_BranchHAMTNode
        @inbounds for s in 0:7
            bit = UInt8(1) << s
            if ((nd.child_mask | nd.leaf_mask) & bit) != UInt8(0)
                _hamt_foreach_node(f, nd.slots[s + 1])
            end
        end
    end
    return nothing
end

_hamt_foreach(f::F, r::_BranchHAMTRoot) where {F} = _hamt_foreach_node(f, r.root)

function _hamt_collect_entries!(out::Dict{Symbol, _CheckpointEntry},
                                node::Union{Nothing, _BranchHAMTLeaf, _BranchHAMTNode})
    _hamt_foreach_node((k, e) -> (out[k] = e), node)
    return out
end

# O(1) Merkle subtree-pruned diff: untouched subtrees shared across branches are skipped immediately!
function _hamt_diff_nodes!(
    added::Vector{Symbol},
    removed::Vector{Symbol},
    changed::Vector{Symbol},
    type_changed::Vector{Symbol},
    base::Union{Nothing, _BranchHAMTLeaf, _BranchHAMTNode},
    head::Union{Nothing, _BranchHAMTLeaf, _BranchHAMTNode},
)
    base === head && return nothing
    if base === nothing
        _hamt_foreach_node((k, _) -> push!(added, k), head)
        return nothing
    elseif head === nothing
        _hamt_foreach_node((k, _) -> push!(removed, k), base)
        return nothing
    end
    if base isa _BranchHAMTNode && head isa _BranchHAMTNode
        if base.count == head.count && base.merkle_lo == head.merkle_lo && base.merkle_hi == head.merkle_hi
            return nothing
        end
        if base.depth == head.depth
            @inbounds for s in 0:7
                b_slot = base.slots[s + 1]
                h_slot = head.slots[s + 1]
                b_slot === h_slot && continue
                _hamt_diff_nodes!(added, removed, changed, type_changed, b_slot, h_slot)
            end
            return nothing
        end
    elseif base isa _BranchHAMTLeaf && head isa _BranchHAMTLeaf
        if base.coll_len == head.coll_len && base.merkle_lo == head.merkle_lo && base.merkle_hi == head.merkle_hi
            return nothing
        end
    end
    # Mixed depth / leaf-vs-node boundary: collect small local subtrees and compare
    b_map = _hamt_collect_entries!(Dict{Symbol, _CheckpointEntry}(), base)
    h_map = _hamt_collect_entries!(Dict{Symbol, _CheckpointEntry}(), head)
    for (k, he) in h_map
        be = get(b_map, k, nothing)
        if be === nothing
            push!(added, k)
        elseif be.val_type !== he.val_type
            push!(type_changed, k)
        elseif !_entry_same(be, he)
            push!(changed, k)
        end
    end
    for k in keys(b_map)
        haskey(h_map, k) || push!(removed, k)
    end
    return nothing
end

function _diff_hamt_roots(base::_BranchHAMTRoot, head::_BranchHAMTRoot,
                          base_name::Symbol, head_name::Symbol)
    added = Symbol[]
    removed = Symbol[]
    changed = Symbol[]
    type_changed = Symbol[]
    if !_hamt_equal_merkle(base, head)
        _hamt_diff_nodes!(added, removed, changed, type_changed, base.root, head.root)
        sort!(added)
        sort!(removed)
        sort!(changed)
        sort!(type_changed)
    end
    return (
        branch = head_name,
        base = base_name,
        added = added,
        removed = removed,
        changed = changed,
        type_changed = type_changed,
        same_merkle = _hamt_equal_merkle(base, head),
        merkle_branch = _merkle_hex(head),
        merkle_base = _merkle_hex(base),
    )
end

# ==============================================================================
# 3. Persistent Branch Tree State & Per-Branch WeakKeyDict Tombstones
# ==============================================================================

const _BranchAncestryEntry = Tuple{Int, Symbol, Int, _BranchHAMTRoot}

mutable struct _WorkspaceBranch
    id::Int
    name::Symbol
    parent::Union{Nothing, Symbol}
    root::_BranchHAMTRoot
    fork_root::_BranchHAMTRoot
    timestamp::Float64
    world_age::UInt
    ancestry::Vector{_BranchAncestryEntry}
end

const WORKSPACE_BRANCHES = WeakKeyDict{Module, Dict{Symbol, _WorkspaceBranch}}()
const WORKSPACE_BRANCH_ORDER = WeakKeyDict{Module, Vector{Symbol}}()
const ACTIVE_BRANCH = WeakKeyDict{Module, Symbol}()
const _BRANCH_TOMBSTONES = WeakKeyDict{Module, Dict{Symbol, Set{Symbol}}}()
const _COUNTERFACTUAL_SEQ = Threads.Atomic{Int}(0)
const _BRANCH_FORK_SEQ = Threads.Atomic{Int}(0)

function _clear_workspace_branches!()
    empty!(WORKSPACE_BRANCHES)
    empty!(WORKSPACE_BRANCH_ORDER)
    empty!(ACTIVE_BRANCH)
    empty!(_BRANCH_TOMBSTONES)
    return nothing
end

@inline function _resolve_branch_mod(mod::Union{Nothing, Module})::Module
    return mod === nothing ? get_kernel_state().eval_module : mod
end

function _branch_tombstone_set(mod::Module, branch_name::Symbol)::Set{Symbol}
    by_branch = get!(_BRANCH_TOMBSTONES, mod) do
        Dict{Symbol, Set{Symbol}}()
    end
    return get!(by_branch, branch_name) do
        Set{Symbol}()
    end
end

function _build_entry_from_live(mod::Module, sym::Symbol, @nospecialize(v); clone::Bool=true)::_CheckpointEntry
    snap_val = clone ? _clone_cow(v) : v
    dig = _det_structural_hash(snap_val)
    is_c = Base.invokelatest(isconst, mod, sym)
    return _CheckpointEntry(sym, snap_val, dig, typeof(snap_val), 0, is_c)
end

# Sync live bindings in `mod` into `br.root` with O(1) structural sharing on untouched bindings:
# ONLY bindings whose type/digest/constness changed are cloned & hamt_assoc'd!
function _sync_live_to_branch!(mod::Module, br::_WorkspaceBranch)::Bool
    tomb_global = get(_CLEARED_WORKSPACE_BINDINGS, mod, nothing)
    tomb_br = _branch_tombstone_set(mod, br.name)
    root = br.root
    changed = false
    seen_live = Set{Symbol}()

    for sym in Base.invokelatest(names, mod; all=true, imported=false)
        session_binding(mod, sym) || continue
        latest_isdefined(mod, sym) || continue
        v = latest_global(mod, sym)
        v isa _CP_SKIP_VALUES && continue
        if v === nothing && ((tomb_global !== nothing && sym in tomb_global) || sym in tomb_br)
            continue
        end
        if v !== nothing
            tomb_global !== nothing && delete!(tomb_global, sym)
            delete!(tomb_br, sym)
        end
        push!(seen_live, sym)

        is_c = Base.invokelatest(isconst, mod, sym)
        old_entry = _hamt_get(root, sym)
        dig = _det_structural_hash(v)
        if old_entry !== nothing &&
           old_entry.val_type === typeof(v) &&
           old_entry.digest == dig &&
           old_entry.is_const == is_c &&
           (old_entry.value === v || _structural_equal(old_entry.value, v))
            # Untouched binding: keep exact existing HAMT entry & pointer (ZERO deepcopy!)
            continue
        end
        snap_val = _clone_cow(v)
        new_entry = _CheckpointEntry(sym, snap_val, dig, typeof(snap_val), 0, is_c)
        root = _hamt_assoc(root, sym, new_entry)
        changed = true
    end

    # Dissoc any symbol in br.root that is no longer live (e.g., tombstoned/cleared)
    to_remove = Symbol[]
    _hamt_foreach(root) do k, _
        (k in seen_live) || push!(to_remove, k)
    end
    for k in to_remove
        root = _hamt_dissoc(root, k)
        push!(tomb_br, k)
        changed = true
    end

    if changed
        br.root = root
        br.world_age = Base.get_world_counter()
    end
    return changed
end

function _ensure_main_branch!(mod::Module)::_WorkspaceBranch
    bmap = get!(WORKSPACE_BRANCHES, mod) do
        Dict{Symbol, _WorkspaceBranch}()
    end
    order = get!(WORKSPACE_BRANCH_ORDER, mod) do
        Symbol[]
    end
    if !haskey(bmap, :main)
        root = _EMPTY_HAMT_ROOT
        tomb_global = get(_CLEARED_WORKSPACE_BINDINGS, mod, nothing)
        for sym in sort!(Base.invokelatest(names, mod; all=true, imported=false))
            session_binding(mod, sym) || continue
            latest_isdefined(mod, sym) || continue
            v = latest_global(mod, sym)
            v isa _CP_SKIP_VALUES && continue
            if tomb_global !== nothing && sym in tomb_global && v === nothing
                continue
            end
            entry = _build_entry_from_live(mod, sym, v; clone=true)
            root = _hamt_assoc(root, sym, entry)
        end
        br = _WorkspaceBranch(0, :main, nothing, root, root, time(), Base.get_world_counter(), _BranchAncestryEntry[])
        bmap[:main] = br
        push!(order, :main)
        ACTIVE_BRANCH[mod] = :main
        _branch_tombstone_set(mod, :main)
    end
    return bmap[:main]
end

function _require_branch(mod::Module, name::Symbol)::_WorkspaceBranch
    bmap = get(WORKSPACE_BRANCHES, mod, nothing)
    br = bmap === nothing ? nothing : get(bmap, name, nothing)
    br === nothing && throw(ArgumentError("unknown workspace branch :$name"))
    return br
end

function _restore_const_mutable_inplace!(live_v, orig_v)::Bool
    typeof(live_v) === typeof(orig_v) || return false
    (live_v === orig_v || _structural_equal(live_v, orig_v)) && return true
    try
        if live_v isa Vector
            resize!(live_v, length(orig_v))
            for i in eachindex(orig_v)
                live_v[i] = _clone_cow(orig_v[i])
            end
            return _structural_equal(live_v, orig_v)
        elseif live_v isa Array
            size(live_v) == size(orig_v) || return false
            for i in eachindex(orig_v)
                live_v[i] = _clone_cow(orig_v[i])
            end
            return _structural_equal(live_v, orig_v)
        elseif live_v isa AbstractDict
            empty!(live_v)
            for (k, v) in orig_v
                live_v[_clone_cow(k)] = _clone_cow(v)
            end
            return _structural_equal(live_v, orig_v)
        elseif live_v isa AbstractSet
            empty!(live_v)
            for item in orig_v
                push!(live_v, _clone_cow(item))
            end
            return _structural_equal(live_v, orig_v)
        elseif live_v isa Base.RefValue
            live_v[] = _clone_cow(orig_v[])
            return _structural_equal(live_v, orig_v)
        elseif ismutable(live_v)
            T = typeof(live_v)
            nf = nfields(orig_v)
            for i in 1:nf
                if !isdefined(orig_v, i)
                    return false
                end
                ov_i = getfield(orig_v, i)
                if isdefined(live_v, i)
                    lv_i = getfield(live_v, i)
                    if lv_i === ov_i && isbits(ov_i)
                        continue
                    end
                    if isconst(T, i)
                        _restore_const_mutable_inplace!(lv_i, ov_i) || return false
                        continue
                    end
                elseif isconst(T, i)
                    return false
                end
                setfield!(live_v, i, _clone_cow(ov_i))
            end
            return _structural_equal(live_v, orig_v)
        end
    catch
        return false
    end
    return false
end

function _materialize_branch_delta!(mod::Module, from_root::_BranchHAMTRoot,
                                    to_branch::_WorkspaceBranch)
    diff = _diff_hamt_roots(from_root, to_branch.root, :_from, to_branch.name)
    state = GLOBAL_STATE[]
    is_session_mod = state !== nothing && mod === state.eval_module

    restored = Symbol[]
    skipped_const = Symbol[]
    tomb_global = get!(_CLEARED_WORKSPACE_BINDINGS, mod) do
        Set{Symbol}()
    end
    tomb_target = _branch_tombstone_set(mod, to_branch.name)

    # Restore ONLY added, changed, or type_changed bindings — untouched bindings are NEVER touched or deepcopied!
    for sym in sort!(vcat(diff.added, diff.changed, diff.type_changed))
        entry = _hamt_get(to_branch.root, sym)
        entry === nothing && continue
        if latest_isdefined(mod, sym) && Base.invokelatest(isconst, mod, sym)
            live_v = latest_global(mod, sym)
            unchanged = typeof(live_v) === entry.val_type &&
                        (live_v === entry.value || _structural_equal(live_v, entry.value))
            unchanged || push!(skipped_const, sym)
            continue
        end
        val = _clone_cow(entry.value)
        if !latest_isdefined(mod, sym) && entry.is_const
            Core.eval(mod, Expr(:const, Expr(:(=), sym, QuoteNode(val))))
        else
            Core.eval(mod, Expr(:global, Expr(:(=), sym, QuoteNode(val))))
        end
        push!(restored, sym)
        delete!(tomb_global, sym)
        delete!(tomb_target, sym)
        if is_session_mod
            delete!(EPHEMERAL_BINDINGS, sym)
            delete!(MMAP_BINDINGS, sym)
            state.variables[string(sym)] = val
        end
    end

    # Clear bindings removed in target branch
    to_clear = Symbol[]
    for sym in diff.removed
        latest_isdefined(mod, sym) || continue
        if Base.invokelatest(isconst, mod, sym)
            push!(skipped_const, sym)
        else
            push!(to_clear, sym)
        end
    end
    clear_res = isempty(to_clear) ? (reset=Symbol[], skipped=Symbol[]) : _reset_bindings!(to_clear, mod)
    append!(skipped_const, clear_res.skipped)
    if !isempty(clear_res.reset)
        union!(tomb_global, clear_res.reset)
        union!(tomb_target, clear_res.reset)
    end

    return (
        restored = sort!(restored),
        cleared = sort!(clear_res.reset),
        skipped_const = sort!(unique!(skipped_const)),
    )
end

function _verify_and_rollback_live!(target_mod::Module, active_br::_WorkspaceBranch)
    live_probe = _WorkspaceBranch(-1, :_probe, nothing, active_br.root, active_br.root, 0.0, UInt(0), _BranchAncestryEntry[])
    drifted = _sync_live_to_branch!(target_mod, live_probe)
    drifted || return (drifted=false, unrecoverable=Symbol[])

    mat = _materialize_branch_delta!(target_mod, live_probe.root, active_br)
    unrecoverable = Symbol[]
    for sym in mat.skipped_const
        entry = _hamt_get(active_br.root, sym)
        if entry !== nothing && latest_isdefined(target_mod, sym)
            live_v = latest_global(target_mod, sym)
            if !_restore_const_mutable_inplace!(live_v, entry.value)
                push!(unrecoverable, sym)
            end
        else
            push!(unrecoverable, sym)
        end
    end
    return (drifted=true, unrecoverable=sort!(unique!(unrecoverable)))
end

# ==============================================================================
# 4. Treg Laws 1 & 4 Counterfactual Safety Guard (Fail-Closed AST Gate)
# ==============================================================================

"""
    CounterfactualViolation <: Exception

Thrown (or captured as `success=false` by `counterfactual_eval`) when speculative
counterfactual code attempts an action forbidden by Treg Laws 1 & 4: host file
mutation, process/shell/network/broker execution, protected ruler tampering
(`OrceinCore`/`OrceinGate`/`NooDB`/`Nhidra`), foreign/callable-type method piracy,
`import`, non-allowlisted `using`, `include`, reflective `eval`/`getfield`/`getproperty`,
`@generated`, async/deferred tasks/timers/finalizers, `ccall`/unsafe memory writes,
or `ENV`/branch/kernel state tampering.

Note: `check_counterfactual_source!` is a fail-closed in-process Treg Laws 1 & 4
guard for speculative session code; for OS-level confinement of untrusted external
code, use `Api.sandbox_eval` or `spawn_child_worker`.
"""
struct CounterfactualViolation <: Exception
    msg::String
end
Base.showerror(io::IO, e::CounterfactualViolation) = print(io, "CounterfactualViolation: ", e.msg)

"""
    BranchConflictError <: Exception

Thrown by `merge_branch!(source; dry_run=false)` when merging would collide with
a `const` binding, a type mismatch, or a 3-way concurrent modification. Never
mutates target branch or workspace state when thrown (strict fail-closed).
"""
struct BranchConflictError <: Exception
    source::Symbol
    target::Symbol
    conflicts::Vector{NamedTuple{(:name, :reason, :detail), Tuple{Symbol, Symbol, String}}}
end
function Base.showerror(io::IO, e::BranchConflictError)
    print(io, "BranchConflictError: cannot merge :$(e.source) into :$(e.target) ($(length(e.conflicts)) conflict(s)): ")
    join(io, ("$(c.name)[$(c.reason): $(c.detail)]" for c in e.conflicts), "; ")
end

const _CF_BLOCKED_RULER_MODS = Set{Symbol}([
    # Protected verification rulers (Treg Law 1)
    :OrceinCore, :OrceinGate, :NooDB, :Nhidra,
    # Runtime / kernel / compiler / host-interface namespaces (Treg Law 4)
    :Main, :Core, :Compiler, :Palette, :Api, :Pharos,
    :Filesystem, :Libc, :ENV, :Sys, :Threads, :Distributed,
    :Pkg, :Sockets, :Downloads, :Libdl, :Mmap,
    :Serialization, :DelimitedFiles, :FileWatching,
    :Logging, :CoreLogging, :InteractiveUtils, :REPL, :Test,
    :BaseDirs, :Process,
    # Palette internal branch/checkpoint registries
    :WORKSPACE_BRANCHES, :WORKSPACE_BRANCH_ORDER, :ACTIVE_BRANCH,
    :_BRANCH_TOMBSTONES, :WORKSPACE_CHECKPOINTS, :GLOBAL_STATE,
])

# Unified fail-closed set of forbidden effect/reflection/escape symbols.
# Checked uniformly across bare symbols, GlobalRefs, dot-property accesses, and call heads.
const _CF_BLOCKED_EFFECT_SYMS = Set{Symbol}([
    # Reflective eval / code loading / compiler internals / field reflection
    :eval, :include, :include_string, :evalfile, :EvalInto, :IncludeInto, :_expr,
    :ccall, :llvmcall, :cglobal,
    :unsafe_store!, :unsafe_copyto!, :unsafe_wrap, :unsafe_pointer_to_objref,
    :pointer_from_objref, :unsafe_load,
    :getfield, :getglobal, :getproperty,
    :setfield!, :setproperty!, :setglobal!,
    :modifyfield!, :replacefield!, :swapfield!,
    :delete_method, :invokelatest, :invokeworld,
    :loaded_modules, :root_module, :parentmodule,
    # Host filesystem mutation, raw IO, serialization & mmap
    :write, :open, :rm, :mv, :cp, :mkdir, :mkpath, :touch, :chmod, :chown,
    :symlink, :hardlink, :truncate, :download, :patch_file, :clear_scratch!,
    :redirect_stdout, :redirect_stderr, :redirect_stdin, :cd,
    :writedlm, :readdlm, :serialize, :deserialize, :mmap,
    # Shell / process / network / broker
    :run, :pipeline, :bash, :sh_timeout, :spawn_job, :kill_job, :host_command,
    :host_request, :request_capability, :fs_digest, :ShellEscape, :pkg_test, :sandbox_eval,
    :Cmd, :connect, :listen, :bind, :serve_unix_socket,
    # Deferred / async / GC-hook side effects that outlive rollback
    :Task, :Timer, :schedule, :yieldto, :finalizer, :exit, :atexit,
    # Kernel / branch / checkpoint state tampering
    :reset_kernel_state, :reset_kernel_state!, :branch!, :switch_branch!,
    :merge_branch!, :drop_branch!, :counterfactual_eval,
    :checkpoint!, :restore_checkpoint!, :drop_checkpoint!, :reset_bindings!,
    :reinclude_module!, :reload_methods!, :bind_mmap, :enable_shared_depot!,
    :configure_private_lab!,
])

# Explicit pure-math stdlib allowlist for `using` inside counterfactual_eval
const _CF_ALLOWED_USING_MODS = Set{Symbol}([
    :LinearAlgebra, :Statistics, :Random, :Dates, :Printf,
    :Unicode, :Base64, :SHA, :SparseArrays,
])

const _CF_BLOCKED_MACROS = Set{Symbol}([
    Symbol("@eval"), Symbol("@ccall"), Symbol("@threadcall"),
    Symbol("@sh_str"), Symbol("@cmd"),
    Symbol("@cfunction"), Symbol("@gc_preserve"),
    Symbol("@generated"),
    Symbol("@async"), Symbol("@spawn"), Symbol("@threads"), Symbol("@task"),
    Symbol("@fetch"), Symbol("@fetchfrom"), Symbol("@everywhere"), Symbol("@distributed"),
])

@inline function _cf_callee_sym(fn)::Union{Nothing, Symbol}
    fn isa Symbol && return fn
    fn isa GlobalRef && return fn.name
    if fn isa Expr && fn.head === :. && length(fn.args) == 2
        rhs = fn.args[2]
        rhs isa QuoteNode && rhs.value isa Symbol && return rhs.value
    end
    return nothing
end

function _cf_check_def_head!(node::Expr, in_struct::Bool)
    isempty(node.args) && return nothing
    sig = node.args[1]
    while sig isa Expr && sig.head in (:where, :(::)) && !isempty(sig.args)
        sig = sig.args[1]
    end
    if sig isa Expr && sig.head === :call && !isempty(sig.args)
        fn_head = sig.args[1]
        if fn_head isa Symbol
            if fn_head in _CF_BLOCKED_RULER_MODS || fn_head in _CF_BLOCKED_EFFECT_SYMS
                throw(CounterfactualViolation("defining method on protected symbol `$(fn_head)` is forbidden in counterfactual_eval (Treg Law 4)"))
            end
            return nothing
        elseif in_struct && fn_head isa Expr && fn_head.head === :curly &&
               !isempty(fn_head.args) && fn_head.args[1] isa Symbol
            return nothing
        else
            throw(CounterfactualViolation("foreign, qualified, or callable-type method definition `$(sig)` is forbidden in counterfactual_eval (Treg Law 4)"))
        end
    elseif node.head === :function
        if sig isa Symbol
            if sig in _CF_BLOCKED_RULER_MODS || sig in _CF_BLOCKED_EFFECT_SYMS
                throw(CounterfactualViolation("declaring protected function `$(sig)` is forbidden in counterfactual_eval (Treg Law 4)"))
            end
            return nothing
        elseif sig isa Expr && sig.head === :tuple
            return nothing
        else
            throw(CounterfactualViolation("foreign or qualified function declaration `$(sig)` is forbidden in counterfactual_eval (Treg Law 4)"))
        end
    end
    return nothing
end

function _cf_check_node!(node, in_struct::Bool=false)
    if node isa Symbol
        if node in _CF_BLOCKED_RULER_MODS
            throw(CounterfactualViolation("access to protected module/env `$(node)` is forbidden in counterfactual_eval (Treg Laws 1 & 4)"))
        elseif node in _CF_BLOCKED_EFFECT_SYMS
            throw(CounterfactualViolation("reference to forbidden effect/reflection symbol `$(node)` is forbidden in counterfactual_eval (Treg Laws 1 & 4)"))
        end
        return nothing
    elseif node isa GlobalRef
        if node.name in _CF_BLOCKED_RULER_MODS || nameof(node.mod) in _CF_BLOCKED_RULER_MODS ||
           node.name in _CF_BLOCKED_EFFECT_SYMS
            throw(CounterfactualViolation("access to protected reference `$(node)` is forbidden in counterfactual_eval (Treg Laws 1 & 4)"))
        end
        return nothing
    end
    node isa Expr || return nothing

    hd = node.head
    if hd === :import
        throw(CounterfactualViolation("`import` is forbidden in counterfactual_eval (prevents foreign method piracy; Treg Law 4)"))
    elseif hd === :using
        for arg in node.args
            mod_ex = arg
            if mod_ex isa Expr && mod_ex.head === :(:) && !isempty(mod_ex.args)
                mod_ex = mod_ex.args[1]
            end
            if mod_ex isa Expr && mod_ex.head === :as && !isempty(mod_ex.args)
                mod_ex = mod_ex.args[1]
            end
            if !(mod_ex isa Expr && mod_ex.head === :. && length(mod_ex.args) == 1 &&
                 mod_ex.args[1] isa Symbol && (mod_ex.args[1] in _CF_ALLOWED_USING_MODS))
                throw(CounterfactualViolation("`using $(arg)` is not in the pure-math counterfactual allowlist (Treg Laws 1 & 4)"))
            end
        end
        return nothing
    elseif hd === :. && length(node.args) == 2
        rhs = node.args[2]
        rsym = rhs isa QuoteNode && rhs.value isa Symbol ? rhs.value : nothing
        if rsym === :Compiler
            throw(CounterfactualViolation("`Compiler` access is forbidden in counterfactual_eval (Treg Law 4)"))
        elseif rsym !== nothing && (rsym in _CF_BLOCKED_RULER_MODS || rsym in _CF_BLOCKED_EFFECT_SYMS)
            throw(CounterfactualViolation("qualified access to protected symbol `$(rsym)` is forbidden in counterfactual_eval (Treg Laws 1 & 4)"))
        end
    elseif hd === :macrocall && !isempty(node.args)
        msym = _cf_callee_sym(node.args[1])
        if msym !== nothing && msym in _CF_BLOCKED_MACROS
            throw(CounterfactualViolation("macro `$(msym)` is forbidden in counterfactual_eval (Treg Law 4)"))
        end
    elseif hd in (:function, :(=))
        _cf_check_def_head!(node, in_struct)
        head = _call_head(node)
        if head !== nothing && _qualified_def_target(head)
            throw(CounterfactualViolation("qualified foreign method definition `$(head)` is forbidden in counterfactual_eval (Treg Law 4)"))
        end
        if hd === :(=) && !isempty(node.args) && node.args[1] isa Expr && node.args[1].head === :ref &&
           !isempty(node.args[1].args) && node.args[1].args[1] === :ENV
            throw(CounterfactualViolation("mutating `ENV` is forbidden in counterfactual_eval (Treg Law 4)"))
        end
    elseif hd === :call && !isempty(node.args)
        csym = _cf_callee_sym(node.args[1])
        if csym !== nothing
            if csym in _CF_BLOCKED_EFFECT_SYMS || csym in _CF_BLOCKED_RULER_MODS
                throw(CounterfactualViolation("call to `$(csym)` is forbidden in counterfactual_eval (Treg Laws 1 & 4)"))
            end
            if csym in (:delete!, :pop!, :empty!, :setindex!, :merge!) &&
               length(node.args) >= 2 && node.args[2] === :ENV
                throw(CounterfactualViolation("mutating `ENV` via `$(csym)` is forbidden in counterfactual_eval (Treg Law 4)"))
            end
        end
    elseif hd in (:foreigncall, :cfunction, :llvmcall, :generated)
        throw(CounterfactualViolation("`$(hd)` is forbidden in counterfactual_eval (Treg Law 4)"))
    end

    if hd === :struct && length(node.args) == 3
        _cf_check_node!(node.args[1], false)
        _cf_check_node!(node.args[2], false)
        _cf_check_node!(node.args[3], true)
    else
        for child in node.args
            _cf_check_node!(child, false)
        end
    end
    return nothing
end

"""
    check_counterfactual_source!(parsed::Expr)

Walks the entire parsed AST of speculative counterfactual code and throws
`CounterfactualViolation` before any evaluation if Treg Laws 1 & 4 would be
violated (host file I/O, subprocess/shell/network/broker calls, protected
ruler modules, foreign/callable-type method piracy, `import`, non-allowlisted
`using`, `include`, reflective `eval`/`getfield`/`getproperty`, `@generated`,
async/deferred tasks/timers/finalizers, `ccall`, `Compiler`, or `ENV`/branch
state tampering).

Note: This is a fail-closed in-process Treg Laws 1 & 4 guard for speculative
session code; for OS-level confinement of untrusted external code, use
`Api.sandbox_eval` or `spawn_child_worker`.
"""
function check_counterfactual_source!(parsed::Expr)
    parsed.head === :toplevel || throw(CounterfactualViolation("expected a top-level expression block"))
    _cf_check_node!(parsed, false)
    return nothing
end

function _collect_ast_symbols!(out::Set{Symbol}, node)
    if node isa Symbol
        push!(out, node)
    elseif node isa Expr
        for child in node.args
            _collect_ast_symbols!(out, child)
        end
    end
    return out
end

function _collect_defined_fn_syms!(out::Set{Symbol}, node)
    node isa Expr || return out
    hd = node.head
    if hd in (:function, :(=)) && !isempty(node.args)
        sig = node.args[1]
        while sig isa Expr && sig.head in (:where, :(::)) && !isempty(sig.args)
            sig = sig.args[1]
        end
        if sig isa Expr && sig.head === :call && !isempty(sig.args) && sig.args[1] isa Symbol
            push!(out, sig.args[1])
        elseif hd === :function && sig isa Symbol
            push!(out, sig)
        end
    elseif hd === :struct && length(node.args) >= 2
        tname = node.args[2]
        while tname isa Expr && tname.head in (:<:, :curly) && !isempty(tname.args)
            tname = tname.args[1]
        end
        tname isa Symbol && push!(out, tname)
    elseif hd in (:abstract, :primitive) && !isempty(node.args)
        tname = node.args[1]
        while tname isa Expr && tname.head in (:<:, :curly) && !isempty(tname.args)
            tname = tname.args[1]
        end
        tname isa Symbol && push!(out, tname)
    end
    for child in node.args
        _collect_defined_fn_syms!(out, child)
    end
    return out
end

function _clone_cow_strict(@nospecialize(x))
    isbits(x) && return x
    (x isa Symbol || x isa String || x isa SubString || x isa DataType || x isa UnionAll || x isa Module || x isa Function) && return x
    try
        return deepcopy(x)
    catch e
        throw(CounterfactualViolation("cannot isolate non-deepcopyable binding of type $(typeof(x)): $(sprint(showerror, e))"))
    end
end

const _CF_AUDIT_BASE_FNS = (
    Base.show, Base.string, Base.print, Base.println,
    Base.:+, Base.:-, Base.:*, Base.:/, Base.:(==), Base.hash,
    Base.getindex, Base.setindex!, Base.length, Base.iterate,
    Base.convert, Base.promote_rule,
)

function _purge_foreign_shadow_methods!(target_mod::Module, shadow_mod::Module)::Vector{String}
    polluted = String[]
    checked = IdSet{Any}()
    # 1. Check all Function/Type bindings in target_mod
    for sym in Base.invokelatest(names, target_mod; all=true, imported=false)
        session_binding(target_mod, sym) || continue
        latest_isdefined(target_mod, sym) || continue
        v = latest_global(target_mod, sym)
        (v isa Function || v isa Type) || continue
        v in checked && continue
        push!(checked, v)
        try
            for m in collect(methods(v))
                if m.module === shadow_mod
                    Base.delete_method(m)
                    push!(polluted, string(sym))
                end
            end
        catch
        end
    end
    # 2. Check key Base piracy targets as belt-and-suspenders
    for fn in _CF_AUDIT_BASE_FNS
        fn in checked && continue
        push!(checked, fn)
        try
            for m in collect(methods(fn))
                if m.module === shadow_mod
                    Base.delete_method(m)
                    push!(polluted, string(fn))
                end
            end
        catch
        end
    end
    return sort!(unique!(polluted))
end

# ==============================================================================
# 5. Public Branching & Counterfactual Evaluation API
# ==============================================================================

const _BranchSummary = NamedTuple{
    (:name, :parent, :is_active, :binding_count, :merkle_root, :timestamp, :world_age),
    Tuple{Symbol, Union{Nothing, Symbol}, Bool, Int, String, Float64, UInt},
}

"""
    active_branch(; mod::Union{Nothing, Module}=nothing) -> Union{Nothing, Symbol}

Return the currently active branch name for `mod` (defaulting to the active
session `eval_module`), or `nothing` if branching has not been initialized yet.
"""
function active_branch(; mod::Union{Nothing, Module}=nothing)::Union{Nothing, Symbol}
    target_mod = _resolve_branch_mod(mod)
    return get(ACTIVE_BRANCH, target_mod, nothing)
end

"""
    branch!(name::Symbol; from::Union{Nothing, Symbol}=nothing, switch::Bool=false,
            mod::Union{Nothing, Module}=nothing)
        -> NamedTuple{(:name, :parent, :active, :binding_count, :merkle_root, :timestamp, :world_age)}

Fork a new persistent HAMT branch `name` in O(1) time from `from` (defaulting
to the active branch, auto-initializing `:main` on first use). Untouched
bindings — including large arrays — are structurally shared with zero deepcopy.
"""
function branch!(name::Symbol; from::Union{Nothing, Symbol}=nothing,
                 switch::Bool=false, mod::Union{Nothing, Module}=nothing)
    name === :main && throw(ArgumentError(":main is the reserved root branch name"))
    target_mod = _resolve_branch_mod(mod)
    _ensure_main_branch!(target_mod)
    bmap = WORKSPACE_BRANCHES[target_mod]
    haskey(bmap, name) && throw(ArgumentError("workspace branch :$name already exists"))

    cur_active = ACTIVE_BRANCH[target_mod]
    _sync_live_to_branch!(target_mod, bmap[cur_active])

    parent_name = from === nothing ? cur_active : from
    parent_br = _require_branch(target_mod, parent_name)

    # O(1) structural fork: share exact persistent HAMT root handle!
    ts = time()
    wa = Base.get_world_counter()
    fseq = Threads.atomic_add!(_BRANCH_FORK_SEQ, 1) + 1
    new_anc = _BranchAncestryEntry[parent_br.ancestry...; (parent_br.id, parent_name, fseq, parent_br.root)]
    new_br = _WorkspaceBranch(fseq, name, parent_name, parent_br.root, parent_br.root, ts, wa, new_anc)
    bmap[name] = new_br
    push!(WORKSPACE_BRANCH_ORDER[target_mod], name)
    _BRANCH_TOMBSTONES[target_mod][name] = copy(_branch_tombstone_set(target_mod, parent_name))

    if switch
        switch_branch!(name; mod=target_mod)
    end
    return (
        name = name,
        parent = parent_name,
        active = ACTIVE_BRANCH[target_mod],
        binding_count = _hamt_length(new_br.root),
        merkle_root = _merkle_hex(new_br.root),
        timestamp = ts,
        world_age = wa,
    )
end

"""
    branches(; mod::Union{Nothing, Module}=nothing) -> Vector{NamedTuple}

Return deterministic metadata summaries for all workspace branches in creation
order, including parent link, active flag, binding count, and 128-bit Merkle root.
"""
function branches(; mod::Union{Nothing, Module}=nothing)::Vector{_BranchSummary}
    target_mod = _resolve_branch_mod(mod)
    bmap = get(WORKSPACE_BRANCHES, target_mod, nothing)
    bmap === nothing && return _BranchSummary[]
    cur_active = get(ACTIVE_BRANCH, target_mod, nothing)
    if cur_active !== nothing && haskey(bmap, cur_active)
        _sync_live_to_branch!(target_mod, bmap[cur_active])
    end
    out = _BranchSummary[]
    for name in WORKSPACE_BRANCH_ORDER[target_mod]
        br = get(bmap, name, nothing)
        br === nothing && continue
        push!(out, (
            name = br.name,
            parent = br.parent,
            is_active = (br.name === cur_active),
            binding_count = _hamt_length(br.root),
            merkle_root = _merkle_hex(br.root),
            timestamp = br.timestamp,
            world_age = br.world_age,
        ))
    end
    return out
end

"""
    switch_branch!(name::Symbol; mod::Union{Nothing, Module}=nothing)
        -> NamedTuple{(:name, :previous, :merkle_root, :restored, :cleared, :skipped_const)}

Switch the active workspace branch to `name`. Syncs live mutations into the
previous active branch and materializes ONLY the HAMT delta into `mod` (zero
deepcopy of untouched bindings).
"""
function switch_branch!(name::Symbol; mod::Union{Nothing, Module}=nothing)
    target_mod = _resolve_branch_mod(mod)
    bmap = get(WORKSPACE_BRANCHES, target_mod, nothing)
    bmap === nothing && throw(ArgumentError("unknown workspace branch :$name"))
    target_br = _require_branch(target_mod, name)
    prev_name = ACTIVE_BRANCH[target_mod]
    prev_br = bmap[prev_name]
    _sync_live_to_branch!(target_mod, prev_br)

    if name === prev_name
        return (
            name = name,
            previous = prev_name,
            merkle_root = _merkle_hex(target_br.root),
            restored = Symbol[],
            cleared = Symbol[],
            skipped_const = Symbol[],
        )
    end

    mat = _materialize_branch_delta!(target_mod, prev_br.root, target_br)
    ACTIVE_BRANCH[target_mod] = name
    return (
        name = name,
        previous = prev_name,
        merkle_root = _merkle_hex(target_br.root),
        restored = mat.restored,
        cleared = mat.cleared,
        skipped_const = mat.skipped_const,
    )
end

"""
    diff_branch(branch_name::Symbol, base_name::Symbol=:main; mod::Union{Nothing, Module}=nothing)
        -> NamedTuple{(:branch, :base, :added, :removed, :changed, :type_changed,
                       :same_merkle, :merkle_branch, :merkle_base)}

Compute a Merkle-pruned structural diff showing what `branch_name` added,
removed, changed, or type-changed relative to `base_name` (default `:main`).
Identical HAMT subtrees are skipped in O(1).
"""
function diff_branch(branch_name::Symbol, base_name::Symbol=:main;
                     mod::Union{Nothing, Module}=nothing)
    target_mod = _resolve_branch_mod(mod)
    bmap = get(WORKSPACE_BRANCHES, target_mod, nothing)
    bmap === nothing && throw(ArgumentError("no workspace branches initialized"))
    cur_active = get(ACTIVE_BRANCH, target_mod, nothing)
    if cur_active !== nothing && haskey(bmap, cur_active)
        _sync_live_to_branch!(target_mod, bmap[cur_active])
    end
    br_head = _require_branch(target_mod, branch_name)
    br_base = _require_branch(target_mod, base_name)
    return _diff_hamt_roots(br_base.root, br_head.root, base_name, branch_name)
end

"""
    drop_branch!(name::Symbol; mod::Union{Nothing, Module}=nothing) -> Bool

Delete a non-active, non-`:main` workspace branch. Reparents any child branches
to `name`'s parent and updates their `fork_root` while preserving full fork-time
ancestry snapshots for 3-way sibling/cousin merges. Returns `true` if removed.
"""
function drop_branch!(name::Symbol; mod::Union{Nothing, Module}=nothing)::Bool
    name === :main && throw(ArgumentError("cannot drop reserved :main branch"))
    target_mod = _resolve_branch_mod(mod)
    bmap = get(WORKSPACE_BRANCHES, target_mod, nothing)
    (bmap === nothing || !haskey(bmap, name)) && return false
    get(ACTIVE_BRANCH, target_mod, nothing) === name &&
        throw(ArgumentError("cannot drop active branch :$name; switch away first"))
    dropped = bmap[name]
    new_parent = dropped.parent
    new_parent_br = new_parent === nothing ? nothing : get(bmap, new_parent, nothing)
    for br in values(bmap)
        if br.parent === name
            br.parent = new_parent
            if new_parent_br !== nothing
                for i in length(br.ancestry):-1:1
                    anc_id, _, _, anc_root = br.ancestry[i]
                    if anc_id == new_parent_br.id
                        br.fork_root = anc_root
                        break
                    end
                end
            end
        end
    end
    delete!(bmap, name)
    filter!(n -> n !== name, WORKSPACE_BRANCH_ORDER[target_mod])
    tmap = get(_BRANCH_TOMBSTONES, target_mod, nothing)
    tmap !== nothing && delete!(tmap, name)
    return true
end

function _capture_counterfactual_streams(f::F) where {F}
    out_path = tempname()
    err_path = tempname()
    out_str = ""
    err_str = ""
    local ret
    try
        open(out_path, "w+") do out_io
            open(err_path, "w+") do err_io
                redirect_stdout(out_io) do
                    redirect_stderr(err_io) do
                        ret = f()
                    end
                end
                flush(out_io)
                flush(err_io)
            end
        end
        out_str = isfile(out_path) ? read(out_path, String) : ""
        err_str = isfile(err_path) ? read(err_path, String) : ""
    finally
        rm(out_path; force=true)
        rm(err_path; force=true)
    end
    return ret, out_str, err_str
end

"""
    counterfactual_eval(branch_name::Symbol, code::AbstractString;
                        from::Union{Nothing, Symbol}=nothing,
                        keep::Bool=false,
                        mod::Union{Nothing, Module}=nothing)

Execute speculative Julia `code` in an isolated shadow module seeded from `from`
(defaulting to the active branch), enforced by Treg Laws 1 & 4 AST checks before
evaluation plus post-eval foreign-method and unconditional live-state rollback
verification. Captures `(value, stdout, stderr, alloc_bytes, duration_ms, diff,
merkle_parent, merkle_after)`.

- When `keep=false` (default) OR on any exception/safety violation: rolls back
  completely with `0` leaked bindings in `mod` and `0` leaked branches.
- When `keep=true` and execution succeeds cleanly: persists the resulting HAMT
  root as branch `branch_name` (structurally sharing all untouched parent
  bindings) while leaving `ACTIVE_BRANCH` untouched on the parent.

Note: `counterfactual_eval` provides fail-closed in-process Treg Laws 1 & 4
isolation for speculative session code; for OS-level process/filesystem
confinement of untrusted external code, use `Api.sandbox_eval` or
`spawn_child_worker`.
"""
function counterfactual_eval(
    branch_name::Symbol,
    code::AbstractString;
    from::Union{Nothing, Symbol}=nothing,
    keep::Bool=false,
    mod::Union{Nothing, Module}=nothing,
)
    branch_name === :main && throw(ArgumentError("counterfactual_eval cannot target reserved :main branch"))
    target_mod = _resolve_branch_mod(mod)
    _ensure_main_branch!(target_mod)
    bmap = WORKSPACE_BRANCHES[target_mod]
    cur_active = ACTIVE_BRANCH[target_mod]
    active_br = bmap[cur_active]
    _sync_live_to_branch!(target_mod, active_br)

    parent_name = from === nothing ? cur_active : from
    parent_br = _require_branch(target_mod, parent_name)
    if keep && haskey(bmap, branch_name)
        throw(ArgumentError("workspace branch :$branch_name already exists (cannot keep=true)"))
    end

    parent_root = parent_br.root
    parent_merkle = _merkle_hex(parent_root)
    empty_diff = _diff_hamt_roots(parent_root, parent_root, parent_name, branch_name)

    # 1. Whole-call parse gate + Treg Laws 1 & 4 AST guard BEFORE any evaluation!
    parsed = try
        p = parse_complete(String(code))
        check_counterfactual_source!(p)
        p
    catch e
        return (
            branch = branch_name,
            parent = parent_name,
            kept = false,
            success = false,
            value = nothing,
            error = sprint(showerror, e),
            stdout = "",
            stderr = "",
            alloc_bytes = 0,
            duration_ms = 0.0,
            diff = empty_diff,
            merkle_parent = parent_merkle,
            merkle_after = parent_merkle,
            rolled_back = true,
        )
    end

    # 2. Create fresh isolated shadow module (NO include, NO bash, NO Palette/Api, NO Main=target_mod!)
    seq = Threads.atomic_add!(_COUNTERFACTUAL_SEQ, 1) + 1
    shadow_mod = Module(Symbol("CounterfactualScope_$(seq)_$(branch_name)"))
    refs = _collect_ast_symbols!(Set{Symbol}(), parsed)
    def_fn_syms = _collect_defined_fn_syms!(Set{Symbol}(), parsed)

    # Seed ONLY referenced bindings from parent HAMT (O(1) sharing for all unreferenced large arrays!)
    seeded_data = Dict{Symbol, _CheckpointEntry}()
    forwarded_nondata = Set{Symbol}()
    try
        for sym in refs
            entry = _hamt_get(parent_root, sym)
            if entry !== nothing
                val_clone = _clone_cow_strict(entry.value)
                Core.eval(shadow_mod, Expr(:global, Expr(:(=), sym, QuoteNode(val_clone))))
                seeded_data[sym] = entry
            elseif !(sym in def_fn_syms) && latest_isdefined(target_mod, sym) && session_binding(target_mod, sym)
                v = latest_global(target_mod, sym)
                # Forward user-defined functions via shadow-owned anonymous wrappers (prevents extending parent_fn!)
                if v isa Function && !(sym in _CF_BLOCKED_EFFECT_SYMS) && !(sym in _CF_BLOCKED_RULER_MODS)
                    try
                        Core.eval(shadow_mod, Expr(:const, Expr(:(=), sym,
                            Expr(:let, Expr(:(=), :_cf_wrapped_fn, QuoteNode(v)),
                                 :((args...; kwargs...) -> _cf_wrapped_fn(args...; kwargs...))))))
                        push!(forwarded_nondata, sym)
                    catch
                    end
                elseif v isa Type && !(sym in _CF_BLOCKED_EFFECT_SYMS) && !(sym in _CF_BLOCKED_RULER_MODS)
                    try
                        Core.eval(shadow_mod, Expr(:const, Expr(:(=), sym, QuoteNode(v))))
                        push!(forwarded_nondata, sym)
                    catch
                    end
                end
            end
        end
    catch e
        return (
            branch = branch_name,
            parent = parent_name,
            kept = false,
            success = false,
            value = nothing,
            error = sprint(showerror, e),
            stdout = "",
            stderr = "",
            alloc_bytes = 0,
            duration_ms = 0.0,
            diff = empty_diff,
            merkle_parent = parent_merkle,
            merkle_after = parent_merkle,
            rolled_back = true,
        )
    end

    # 3. Execute speculative code with stream capture, timing, alloc tracking & world-age guard
    ok = false
    val = nothing
    err_msg = nothing
    alloc_bytes = 0
    world_before = Base.get_world_counter()
    t0 = time_ns()
    _, cap_out, cap_err = _capture_counterfactual_streams() do
        b0 = Base.gc_bytes()
        try
            val = Core.eval(shadow_mod, parsed)
            ok = true
        catch e
            err_msg = sprint(showerror, e)
            ok = false
        finally
            alloc_bytes = max(0, Int(Base.gc_bytes() - b0))
        end
        return nothing
    end
    duration_ms = (time_ns() - t0) / 1.0e6

    # 4a. Foreign method-table pollution audit & purge (belt-and-suspenders against piracy)
    if Base.get_world_counter() != world_before
        polluted = _purge_foreign_shadow_methods!(target_mod, shadow_mod)
        if !isempty(polluted)
            ok = false
            err_msg = "CounterfactualViolation: speculative code polluted foreign method table(s): $(join(polluted, ", "))"
        end
    end

    # 4b. UNCONDITIONAL live-state verification & rollback (covers `from !== active_branch`,
    #     closures inside seeded containers, and `const` mutables — never claims `rolled_back=true`
    #     if a live mutation cannot be restored!)
    rb = _verify_and_rollback_live!(target_mod, active_br)
    rollback_clean = isempty(rb.unrecoverable)
    if !rollback_clean
        ok = false
        err_msg = "CounterfactualViolation: unrecoverable live mutation on const binding(s) $(rb.unrecoverable) in target module"
    end

    # 5. Build post-eval HAMT sharing all untouched parent subtrees in O(1)
    after_root = parent_root
    if ok
        shadow_name = nameof(shadow_mod)
        for sym in Base.invokelatest(names, shadow_mod; all=true, imported=false)
            (sym === shadow_name || sym === :eval || sym === :include || startswith(string(sym), '#')) && continue
            sym in forwarded_nondata && continue
            latest_isdefined(shadow_mod, sym) || continue
            v = latest_global(shadow_mod, sym)
            v isa _CP_SKIP_VALUES && continue
            is_c = Base.invokelatest(isconst, shadow_mod, sym)
            dig = _det_structural_hash(v)
            prev_e = get(seeded_data, sym, nothing)
            if prev_e !== nothing &&
               prev_e.val_type === typeof(v) &&
               prev_e.digest == dig &&
               prev_e.is_const == is_c &&
               (prev_e.value === v || _structural_equal(prev_e.value, v))
                continue
            end
            snap_v = _clone_cow(v)
            new_e = _CheckpointEntry(sym, snap_v, dig, typeof(snap_v), 0, is_c)
            after_root = _hamt_assoc(after_root, sym, new_e)
        end
    end

    diff = _diff_hamt_roots(parent_root, after_root, parent_name, branch_name)
    after_merkle = _merkle_hex(after_root)
    did_keep = keep && ok && rollback_clean
    if did_keep
        ts = time()
        wa = Base.get_world_counter()
        fseq = Threads.atomic_add!(_BRANCH_FORK_SEQ, 1) + 1
        new_anc = _BranchAncestryEntry[parent_br.ancestry...; (parent_br.id, parent_name, fseq, parent_root)]
        bmap[branch_name] = _WorkspaceBranch(fseq, branch_name, parent_name, after_root, parent_root, ts, wa, new_anc)
        push!(WORKSPACE_BRANCH_ORDER[target_mod], branch_name)
        _BRANCH_TOMBSTONES[target_mod][branch_name] = copy(_branch_tombstone_set(target_mod, parent_name))
    end

    return (
        branch = branch_name,
        parent = parent_name,
        kept = did_keep,
        success = ok,
        value = ok ? val : nothing,
        error = err_msg,
        stdout = cap_out,
        stderr = cap_err,
        alloc_bytes = alloc_bytes,
        duration_ms = duration_ms,
        diff = diff,
        merkle_parent = parent_merkle,
        merkle_after = after_merkle,
        rolled_back = !did_keep && rollback_clean,
    )
end

function _find_lca_root(bmap::Dict{Symbol, _WorkspaceBranch},
                        src::_WorkspaceBranch, tgt::_WorkspaceBranch)::_BranchHAMTRoot
    # 1. `tgt` is an ancestor of `src` -> exact fork-time snapshot of `tgt`
    for i in length(src.ancestry):-1:1
        anc_id, _, _, anc_root = src.ancestry[i]
        anc_id == tgt.id && return anc_root
    end
    # 2. `src` is an ancestor of `tgt` -> exact fork-time snapshot of `src`
    for i in length(tgt.ancestry):-1:1
        anc_id, _, _, anc_root = tgt.ancestry[i]
        anc_id == src.id && return anc_root
    end
    # 3. Siblings / cousins: deepest common ancestor by immutable branch id,
    #    returning the earlier fork-time snapshot (NEVER live `bmap[anc].root`!)
    tgt_map = Dict{Int, Tuple{Int, _BranchHAMTRoot}}()
    for (anc_id, _, anc_seq, anc_root) in tgt.ancestry
        tgt_map[anc_id] = (anc_seq, anc_root)
    end
    for i in length(src.ancestry):-1:1
        anc_id, _, seq_s, root_s = src.ancestry[i]
        t_hit = get(tgt_map, anc_id, nothing)
        if t_hit !== nothing
            seq_t, root_t = t_hit
            return seq_s <= seq_t ? root_s : root_t
        end
    end
    return src.fork_root
end

const _MergeConflict = NamedTuple{(:name, :reason, :detail), Tuple{Symbol, Symbol, String}}

"""
    merge_branch!(source::Symbol; into::Union{Nothing, Symbol}=nothing,
                  dry_run::Bool=true, mod::Union{Nothing, Module}=nothing)

Explicit opt-in branch merge (`dry_run=true` by default — NEVER auto-merges!).
Performs 3-way conflict detection against the Lowest Common Ancestor for:
1. `:const_conflict` (target binding is `const` in `mod` or `into`, or `source` declares a `const` over an existing/tombstoned binding),
2. `:type_conflict` (source binding changes the concrete type of an existing binding in `into`),
3. `:concurrent_modification` (both `source` and `into` modified/removed the same binding divergently).

- With `dry_run=true`: returns a non-mutating preview with `can_merge`, `would_apply`,
  `would_remove`, and `conflicts`.
- With `dry_run=false`: fails closed by throwing `BranchConflictError` with ZERO
  mutations if any conflict exists; otherwise atomically updates `into` and
  materializes the merged delta into `mod` (if `into` is active).
"""
function merge_branch!(
    source::Symbol;
    into::Union{Nothing, Symbol}=nothing,
    dry_run::Bool=true,
    mod::Union{Nothing, Module}=nothing,
)
    target_mod = _resolve_branch_mod(mod)
    bmap = get(WORKSPACE_BRANCHES, target_mod, nothing)
    bmap === nothing && throw(ArgumentError("no workspace branches initialized"))
    cur_active = ACTIVE_BRANCH[target_mod]
    _sync_live_to_branch!(target_mod, bmap[cur_active])

    target_name = into === nothing ? cur_active : into
    source === target_name && throw(ArgumentError("cannot merge branch :$source into itself"))
    src_br = _require_branch(target_mod, source)
    tgt_br = _require_branch(target_mod, target_name)

    lca_root = _find_lca_root(bmap, src_br, tgt_br)
    src_diff = _diff_hamt_roots(lca_root, src_br.root, :_lca, source)
    tgt_diff = _diff_hamt_roots(lca_root, tgt_br.root, :_lca, target_name)

    tgt_touched = union(Set(tgt_diff.added), Set(tgt_diff.changed), Set(tgt_diff.type_changed), Set(tgt_diff.removed))
    would_apply = Symbol[]
    would_remove = Symbol[]
    conflicts = _MergeConflict[]

    # Inspect all additions/modifications from `source`
    for sym in sort!(vcat(src_diff.added, src_diff.changed, src_diff.type_changed))
        src_e = _hamt_get(src_br.root, sym)
        src_e === nothing && continue
        tgt_e = _hamt_get(tgt_br.root, sym)
        live_def = latest_isdefined(target_mod, sym)
        live_const = live_def && Base.invokelatest(isconst, target_mod, sym)

        if tgt_e !== nothing && _entry_same(src_e, tgt_e)
            continue
        end
        if live_const || (tgt_e !== nothing && tgt_e.is_const)
            push!(conflicts, (name=sym, reason=:const_conflict,
                              detail="binding :$(sym) is declared const in :$(target_name)"))
            continue
        end
        if src_e.is_const && (tgt_e !== nothing || live_def)
            push!(conflicts, (name=sym, reason=:const_conflict,
                              detail="source :$(source) declares :$(sym) const over existing binding in :$(target_name)"))
            continue
        end
        if tgt_e !== nothing && tgt_e.val_type !== src_e.val_type
            push!(conflicts, (name=sym, reason=:type_conflict,
                              detail="type mismatch on :$(sym): target has $(tgt_e.val_type), source has $(src_e.val_type)"))
            continue
        end
        if sym in tgt_touched
            push!(conflicts, (name=sym, reason=:concurrent_modification,
                              detail="both :$(source) and :$(target_name) modified :$(sym) since LCA"))
            continue
        end
        push!(would_apply, sym)
    end

    # Inspect removals from `source`
    for sym in sort!(copy(src_diff.removed))
        tgt_e = _hamt_get(tgt_br.root, sym)
        tgt_e === nothing && continue
        live_const = latest_isdefined(target_mod, sym) && Base.invokelatest(isconst, target_mod, sym)
        if live_const || tgt_e.is_const
            push!(conflicts, (name=sym, reason=:const_conflict,
                              detail="cannot remove const binding :$(sym) from :$(target_name)"))
            continue
        end
        if sym in tgt_touched
            push!(conflicts, (name=sym, reason=:concurrent_modification,
                              detail=":$(source) removed :$(sym) while :$(target_name) modified it"))
            continue
        end
        push!(would_remove, sym)
    end

    merkle_before = _merkle_hex(tgt_br.root)
    can_merge = isempty(conflicts)

    if dry_run
        return (
            source = source,
            target = target_name,
            dry_run = true,
            merged = false,
            can_merge = can_merge,
            applied = Symbol[],
            removed = Symbol[],
            would_apply = would_apply,
            would_remove = would_remove,
            conflicts = conflicts,
            merkle_before = merkle_before,
            merkle_after = merkle_before,
        )
    end

    # Fail closed on ANY conflict — ZERO mutations applied!
    can_merge || throw(BranchConflictError(source, target_name, conflicts))

    old_root = tgt_br.root
    new_root = old_root
    for sym in would_apply
        src_e = _hamt_get(src_br.root, sym)
        src_e === nothing && continue
        # Share immutable entry or clone-isolated entry safely in target HAMT
        new_root = _hamt_assoc(new_root, sym, src_e)
    end
    for sym in would_remove
        new_root = _hamt_dissoc(new_root, sym)
    end
    tgt_br.root = new_root
    tgt_br.world_age = Base.get_world_counter()

    if target_name === cur_active && !_hamt_equal_merkle(old_root, new_root)
        _materialize_branch_delta!(target_mod, old_root, tgt_br)
    end

    return (
        source = source,
        target = target_name,
        dry_run = false,
        merged = true,
        can_merge = true,
        applied = would_apply,
        removed = would_remove,
        would_apply = would_apply,
        would_remove = would_remove,
        conflicts = conflicts,
        merkle_before = merkle_before,
        merkle_after = _merkle_hex(new_root),
    )
end
