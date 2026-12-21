# ==============================================================================
# Lean-to-Palette Ghidra Bridge (Pharos Submodule Extension)
#
# Zero-dependency pure-Julia Lean 4 proof-graph & structural-fingerprint indexer:
#   - Comment/string-aware Lean 4 declaration & import parser
#   - Import-cone & declaration-order scoped symbol graph (DAG/SCC/topo layers)
#   - Minimal transitive dependency & axiom/sorry/frontier cone auditor
#   - Mathlib-anchor semantic archetype classifier + cosine twin clustering
# ==============================================================================

"""
    LeanDecl

Indexed Lean 4 declaration inside a `LeanProofGraph`.
"""
struct LeanDecl
    id::Int
    mod_name::String
    file::String
    line::Int
    kind::Symbol              # :def, :theorem, :lemma, :structure, :class, :axiom, :abbrev, :inductive, :instance, :opaque, :constant
    short_name::String
    qual_name::String
    is_obfuscated::Bool
    is_noncomputable::Bool
    uses_classical::Bool
    has_sorry::Bool
    sig_text::String
    body_text::String
    fields::Vector{String}
end

"""
    LeanModule

Indexed Lean 4 module entry inside a `LeanProofGraph`.
"""
struct LeanModule
    name::String
    file::String
    n_lines::Int
    n_bytes::Int
    imports_internal::Vector{String}
    imports_external::Vector{String}
    decl_ids::Vector{Int}
end

"""
    LeanProofGraph

Pharos-style dual proof-graph (module imports + scoped symbol dependencies)
for Lean 4 codebases.
"""
struct LeanProofGraph
    root::String
    modules::Dict{String, LeanModule}
    decls::Vector{LeanDecl}
    name_to_ids::Dict{String, Vector{Int}}
    sig_adj::Vector{Vector{Int}}
    body_adj::Vector{Vector{Int}}
    all_adj::Vector{Vector{Int}}
    rev_adj::Vector{Vector{Int}}
    ext_refs::Vector{Vector{String}}
    topo_layer::Vector{Int}
    sccs::Vector{Vector{Int}}
    parse_ms::Float64
    graph_ms::Float64
end

"""
    LeanCone

Minimal transitive dependency, axiom, sorry, and external-frontier cone for a
target Lean 4 declaration.
"""
struct LeanCone
    root_id::Int
    root_name::String
    nodes::Vector{Int}
    axioms::Int
    sorries::Int
    noncomputable::Int
    classical::Int
    ext_obfuscated::Vector{String}
end

"""
    LeanSemanticPrediction

Zero-cheating semantic archetype prediction derived strictly from un-obfuscated
Mathlib/Lean anchors, structure field names, and graph centrality.
"""
struct LeanSemanticPrediction
    decl_id::Int
    short_name::String
    archetype::Symbol
    score::Float64
    anchors::Vector{String}
end

"""
    LeanStructuralTwin

High-similarity obfuscated declaration pair surfaced via 14-D structural
fingerprint cosine clustering.
"""
struct LeanStructuralTwin
    cosine::Float64
    id_a::Int
    name_a::String
    mod_a::String
    kind_a::Symbol
    id_b::Int
    name_b::String
    mod_b::String
    kind_b::Symbol
end

"""
    LeanTrustHit

Single comment/string-stripped trust-boundary hit recorded by `lean_trust_audit`.
"""
struct LeanTrustHit
    mod_name::String
    rel_path::String
    line::Int
    category::Symbol
    snippet::String
end

"""
    LeanTrustAuditResult

Streaming full-repo trust-boundary and transitive import-cone audit receipt
returned by `Pharos.lean_trust_audit` / `Api.lean_trust_audit`.
"""
struct LeanTrustAuditResult
    root::String
    n_files::Int
    n_lines::Int
    n_bytes::Int
    elapsed_s::Float64
    hit_counts::Dict{Symbol, Int}
    hits::Dict{Symbol, Vector{LeanTrustHit}}
    external_imports::Vector{String}
    non_mathlib_imports::Vector{String}
    cone_modules::Vector{String}
    cone_hit_counts::Dict{Symbol, Int}
end

# ------------------------------------------------------------------------------
# Zero-Alloc / Zero-Dep Lean 4 Lexing & Structural Helpers
# ------------------------------------------------------------------------------

const _LEAN_RE_NAMESPACE = r"^namespace\s+([A-Za-z0-9_\.]+)"
const _LEAN_RE_END_NS = r"^end(?:\s+([A-Za-z0-9_\.]+))?\s*$"
const _LEAN_RE_DECL = r"^(?:(?:private|protected|noncomputable|unsafe|partial|scoped|local|@\[[^\]]+\])\s+)*(def|theorem|lemma|structure|class|axiom|abbrev|inductive|instance|opaque|constant)\b(.*)$"
const _LEAN_RE_IDENT = r"\b([A-Za-z_][A-Za-z0-9_']*)\b"
const _LEAN_RE_STRUCT_FIELD = r"^\s+([A-Za-z_][A-Za-z0-9_']*)\s*:"
const _LEAN_FP_DIM = 14

@inline function _lean_is_obf_token(s::AbstractString)::Bool
    cu = codeunits(s)
    length(cu) == 7 || return false
    c1 = cu[1]
    (c1 == UInt8('w') || c1 == UInt8('v')) || return false
    @inbounds for i in 2:7
        ci = cu[i]
        (UInt8('0') <= ci <= UInt8('9')) || return false
    end
    return true
end

function _lean_is_obfuscated_ident(s::AbstractString)::Bool
    for part in split(s, '.')
        _lean_is_obf_token(part) && return true
    end
    return false
end

@inline function _lean_has_word_sorry(txt::AbstractString)::Bool
    idx = findfirst("sorry", txt)
    while idx !== nothing
        i1 = first(idx)
        i2 = last(idx)
        left_ok = (i1 == firstindex(txt)) || !(isletter(txt[prevind(txt, i1)]) || isdigit(txt[prevind(txt, i1)]) || txt[prevind(txt, i1)] == '_')
        right_ok = (i2 == lastindex(txt)) || !(isletter(txt[nextind(txt, i2)]) || isdigit(txt[nextind(txt, i2)]) || txt[nextind(txt, i2)] == '_')
        (left_ok && right_ok) && return true
        i2 >= lastindex(txt) && break
        idx = findnext("sorry", txt, nextind(txt, i2))
    end
    return false
end

function _lean_strip_comments(src::String)::Vector{String}
    lines = split(src, '\n')
    out = Vector{String}(undef, length(lines))
    buf = UInt8[]
    sizehint!(buf, 256)
    block_depth = 0
    for (idx, raw) in enumerate(lines)
        block_depth = _lt_strip_line!(buf, String(raw), block_depth; keep_strings = true)
        out[idx] = String(copy(buf))
    end
    return out
end

function _lean_split_sig_body(full_text::String, kind::Symbol)::Tuple{String, String}
    if kind === :structure || kind === :class || kind === :inductive
        m = match(r"\bwhere\b", full_text)
        if m !== nothing
            i1 = prevind(full_text, m.offset)
            i2 = nextind(full_text, m.offset + ncodeunits("where") - 1)
            return (i1 >= 1 ? String(SubString(full_text, 1, i1)) : "", i2 <= lastindex(full_text) ? String(SubString(full_text, i2)) : "")
        end
    end
    m = match(r":=", full_text)
    if m !== nothing
        i1 = prevind(full_text, m.offset)
        i2 = nextind(full_text, m.offset + 1)
        return (i1 >= 1 ? String(SubString(full_text, 1, i1)) : "", i2 <= lastindex(full_text) ? String(SubString(full_text, i2)) : "")
    end
    return (full_text, "")
end

function _lean_extract_decl_name(kind::Symbol, rest::AbstractString, line_no::Int)::String
    s = strip(rest)
    if kind === :instance
        m = match(r"^([A-Za-z_][A-Za-z0-9_\.']*)\s*[:\(\[\{]", s)
        if m !== nothing
            cand = String(m.captures[1])
            cand != "where" && return cand
        end
        return "inst_L$(line_no)"
    end
    m = match(r"^([A-Za-z_][A-Za-z0-9_\.']*)", s)
    return m === nothing ? "anon_L$(line_no)" : String(m.captures[1])
end

function _lean_extract_struct_fields(lines::Vector{String}, lo::Int, hi::Int)::Vector{String}
    fields = String[]
    for i in (lo + 1):hi
        m = match(_LEAN_RE_STRUCT_FIELD, lines[i])
        m !== nothing && push!(fields, String(m.captures[1]))
    end
    return fields
end

function _lean_collect_files(dir::AbstractString)::Vector{Tuple{String, String}}
    out = Tuple{String, String}[]
    for (root, dirs, files) in walkdir(dir)
        filter!(d -> !(d in SKIP_DIRS) && !startswith(d, "."), dirs)
        sort!(dirs)
        sort!(files)
        for fn in files
            endswith(fn, ".lean") || continue
            full = joinpath(root, fn)
            rel = relpath(full, dir)
            push!(out, (rel, full))
        end
    end
    return out
end

function _lean_tarjan_scc(adj::Vector{Vector{Int}})::Vector{Vector{Int}}
    n = length(adj)
    index = fill(0, n)
    lowlink = fill(0, n)
    onstack = falses(n)
    tarjan_stack = Int[]
    sccs = Vector{Int}[]
    cur_idx = 0

    dfs_node = Int[]
    dfs_edge = Int[]
    sizehint!(tarjan_stack, min(n, 4096))
    sizehint!(dfs_node, min(n, 4096))
    sizehint!(dfs_edge, min(n, 4096))

    @inbounds for start in 1:n
        index[start] != 0 && continue
        cur_idx += 1
        index[start] = cur_idx
        lowlink[start] = cur_idx
        push!(tarjan_stack, start)
        onstack[start] = true
        push!(dfs_node, start)
        push!(dfs_edge, 1)

        while !isempty(dfs_node)
            v = dfs_node[end]
            ei = dfs_edge[end]
            nbrs = adj[v]
            if ei <= length(nbrs)
                dfs_edge[end] = ei + 1
                w = nbrs[ei]
                if index[w] == 0
                    cur_idx += 1
                    index[w] = cur_idx
                    lowlink[w] = cur_idx
                    push!(tarjan_stack, w)
                    onstack[w] = true
                    push!(dfs_node, w)
                    push!(dfs_edge, 1)
                elseif onstack[w]
                    index[w] < lowlink[v] && (lowlink[v] = index[w])
                end
            else
                pop!(dfs_node)
                pop!(dfs_edge)
                if lowlink[v] == index[v]
                    comp = Int[]
                    while true
                        w = pop!(tarjan_stack)
                        onstack[w] = false
                        push!(comp, w)
                        w == v && break
                    end
                    push!(sccs, comp)
                end
                if !isempty(dfs_node)
                    parent = dfs_node[end]
                    lowlink[v] < lowlink[parent] && (lowlink[parent] = lowlink[v])
                end
            end
        end
    end
    return sccs
end

function _lean_topo_layers(adj::Vector{Vector{Int}})::Vector{Int}
    n = length(adj)
    memo = fill(-1, n)
    visiting = falses(n)
    dfs_node = Int[]
    dfs_edge = Int[]
    dfs_best = Int[]
    sizehint!(dfs_node, min(n, 4096))
    sizehint!(dfs_edge, min(n, 4096))
    sizehint!(dfs_best, min(n, 4096))

    @inbounds for start in 1:n
        memo[start] >= 0 && continue
        visiting[start] = true
        push!(dfs_node, start)
        push!(dfs_edge, 1)
        push!(dfs_best, 0)

        while !isempty(dfs_node)
            u = dfs_node[end]
            ei = dfs_edge[end]
            nbrs = adj[u]
            if ei <= length(nbrs)
                dfs_edge[end] = ei + 1
                v = nbrs[ei]
                if memo[v] >= 0
                    d = memo[v] + 1
                    d > dfs_best[end] && (dfs_best[end] = d)
                elseif visiting[v]
                    1 > dfs_best[end] && (dfs_best[end] = 1)
                else
                    visiting[v] = true
                    push!(dfs_node, v)
                    push!(dfs_edge, 1)
                    push!(dfs_best, 0)
                end
            else
                best = pop!(dfs_best)
                pop!(dfs_edge)
                pop!(dfs_node)
                visiting[u] = false
                memo[u] = best
                if !isempty(dfs_node)
                    d = best + 1
                    d > dfs_best[end] && (dfs_best[end] = d)
                end
            end
        end
    end
    return memo
end

@inline function _lean_vec_dot(a::Vector{Float64}, b::Vector{Float64})::Float64
    s = 0.0
    @inbounds for i in eachindex(a, b)
        s += a[i] * b[i]
    end
    return s
end

@inline function _lean_vec_norm(a::Vector{Float64})::Float64
    return sqrt(_lean_vec_dot(a, a))
end

# ------------------------------------------------------------------------------
# Public Lean Ghidra API
# ------------------------------------------------------------------------------

"""
    lean_codegraph(dir::AbstractString) -> LeanProofGraph

Zero-dependency Pharos-style Lean 4 proof-graph indexer for `dir`.
Parses all `.lean` modules recursively, constructs an import-cone & declaration-order
scoped symbol dependency graph, computes Tarjan SCCs and topological layers, and
tracks external unindexed obfuscated (`w*/v*`) frontier references.
"""
function _lean_rel_to_mod(rel::AbstractString)::String
    norm = replace(String(rel), '\\' => '/')
    stem = first(splitext(norm))
    return replace(stem, '/' => '.')
end

const _LEAN_EXTERNAL_ROOT_PREFIXES = (
    "Mathlib", "Std", "Lean", "Init", "Batteries",
    "Aesop", "Qq", "Plausible", "ImportGraph", "ProofWidgets",
)

function _lean_resolve_internal_import(
    target::String,
    known_mods::Set{String},
    suffix_to_full::Dict{String, Vector{String}},
)::Union{Nothing, String}
    target in known_mods && return target
    # Never let external ecosystem library imports (e.g. `Mathlib.Foo`) suffix-alias local
    # wrappers such as `FLT.Mathlib.Foo` when `target` is not itself an exact local module.
    first_dot = findfirst('.', target)
    root_pkg = first_dot === nothing ? target : SubString(target, firstindex(target), prevind(target, first_dot))
    root_pkg in _LEAN_EXTERNAL_ROOT_PREFIXES && return nothing
    # Try progressively shorter dot-suffixes (handles subdirectory roots like `FLT/FLT/` or Alpöge `P/M64137` -> `M64137`)
    pos = firstindex(target)
    last_i = lastindex(target)
    while pos <= last_i
        dot = findnext('.', target, pos)
        dot === nothing && break
        nxt = nextind(target, dot)
        nxt > last_i && break
        sub = String(SubString(target, nxt, last_i))
        cands = get(suffix_to_full, sub, nothing)
        if cands !== nothing && length(cands) == 1
            return cands[1]
        end
        pos = nxt
    end
    cands = get(suffix_to_full, target, nothing)
    if cands !== nothing && length(cands) == 1
        return cands[1]
    end
    return nothing
end

function _normalize_lean_module_filter(modules::AbstractVector{<:AbstractString})::Set{String}
    out = Set{String}()
    for raw in modules
        s = replace(strip(String(raw)), '\\' => '/')
        endswith(s, ".lean") && (s = first(splitext(s)))
        m = replace(s, '/' => '.')
        isempty(m) || push!(out, m)
    end
    return out
end

function _lean_manifest_sha256(file_pairs::Vector{Tuple{String, String}})::String
    ctx = SHA.SHA256_CTX()
    buf = Vector{UInt8}(undef, 65536)
    nul = UInt8[0x00]
    lenbuf = Vector{UInt8}(undef, 8)
    for (rel, full) in file_pairs
        SHA.update!(ctx, codeunits(rel))
        SHA.update!(ctx, nul)
        tot = UInt64(0)
        io = open(full, "r")
        try
            while !eof(io)
                n = readbytes!(io, buf)
                if n > 0
                    tot += UInt64(n)
                    SHA.update!(ctx, @view(buf[1:n]))
                end
            end
        finally
            close(io)
        end
        for k in 1:8
            lenbuf[k] = UInt8((tot >> (8 * (k - 1))) & 0xff)
        end
        SHA.update!(ctx, lenbuf)
    end
    return bytes2hex(SHA.digest!(ctx))
end

"""
    lean_codegraph(dir::AbstractString; modules=nothing, include_bodies=true, cache_path="") -> LeanProofGraph

Zero-dependency Pharos-style Lean 4 proof-graph indexer for `dir`.
Parses `.lean` modules recursively (or only those matching `modules` when
provided), constructs an import-cone & declaration-order scoped symbol
dependency graph, computes Tarjan SCCs and topological layers, and tracks
external unindexed obfuscated (`w*/v*`) frontier references.
When `include_bodies=false`, declaration bodies are omitted for lighter memory
and faster serialization. When `cache_path` is non-empty and `modules === nothing`,
the full proof graph is loaded from / atomically persisted to `cache_path`, keyed
by a streaming SHA-256 content manifest of all `.lean` files under `dir` so any
added, edited (including same-mtime edits), or deleted file invalidates the cache.

**Security:** `cache_path` loads cached graphs using `Serialization.deserialize`,
which can execute arbitrary Julia code on untrusted input. Only point `cache_path`
at trusted local cache files owned by you.
"""
function lean_codegraph(
    dir::AbstractString;
    modules::Union{Nothing, AbstractVector{<:AbstractString}}=nothing,
    include_bodies::Bool=true,
    cache_path::AbstractString="",
)::LeanProofGraph
    isdir(dir) || throw(ArgumentError("lean_codegraph: directory not found: $dir"))
    cpath = String(cache_path)
    is_filtered = modules !== nothing
    t0 = time_ns()
    file_pairs = _lean_collect_files(dir)
    manifest_sha = (!isempty(cpath) && !is_filtered) ? _lean_manifest_sha256(file_pairs) : ""
    if !isempty(cpath) && !is_filtered && isfile(cpath)
        cached = try
            Serialization.deserialize(cpath)
        catch err
            @warn "lean_codegraph: ignoring unreadable cache $(cpath)" exception = err
            nothing
        end
        if cached isa Tuple && length(cached) == 5 &&
           cached[1] === :lean_proof_graph_v2 &&
           cached[2] == abspath(String(dir)) &&
           cached[3] === include_bodies &&
           cached[4] == manifest_sha &&
           cached[5] isa LeanProofGraph
            return cached[5]
        end
    end
    if modules !== nothing
        mod_filter = _normalize_lean_module_filter(modules)
        filter!(p -> _lean_rel_to_mod(p[1]) in mod_filter, file_pairs)
    end
    known_mods = Set{String}()
    suffix_to_full = Dict{String, Vector{String}}()
    for (rel, _) in file_pairs
        mfull = _lean_rel_to_mod(rel)
        push!(known_mods, mfull)
        # Index all dot-suffixes so unambiguous imports resolve regardless of root prefix
        parts = split(mfull, '.')
        for idx in eachindex(parts)
            suf = join(@view(parts[idx:end]), ".")
            vec = get!(Vector{String}, suffix_to_full, suf)
            push!(vec, mfull)
        end
    end

    modules = Dict{String, LeanModule}()
    decls = LeanDecl[]
    name_to_ids = Dict{String, Vector{Int}}()

    for (rel, fpath) in file_pairs
        mod_name = _lean_rel_to_mod(rel)
        raw_src = read(fpath, String)
        n_bytes = ncodeunits(raw_src)
        clean_lines = _lean_strip_comments(raw_src)
        n_lines = length(clean_lines)

        imp_int = String[]
        imp_ext = String[]
        mod_decl_ids = Int[]
        ns_stack = String[]
        file_noncomp_section = false
        starts = Tuple{Int, Symbol, String, String, Bool, Bool}[]
        prev_open_classical = false
        in_import_header = true

        for (ln, raw_line) in enumerate(clean_lines)
            s = strip(raw_line)
            isempty(s) && continue

            if in_import_header
                target = _lt_parse_import(s)
                if target !== nothing
                    resolved = _lean_resolve_internal_import(target, known_mods, suffix_to_full)
                    if resolved !== nothing
                        push!(imp_int, resolved)
                    else
                        push!(imp_ext, target)
                    end
                    continue
                end
                _lt_is_header_directive(s) && continue
                in_import_header = false
            end

            if startswith(s, "noncomputable section")
                file_noncomp_section = true
                continue
            end

            m_ns = match(_LEAN_RE_NAMESPACE, s)
            if m_ns !== nothing
                push!(ns_stack, String(m_ns.captures[1]))
                continue
            end

            m_end = match(_LEAN_RE_END_NS, s)
            if m_end !== nothing && !isempty(ns_stack)
                pop!(ns_stack)
                continue
            end

            if occursin("open Classical", s)
                prev_open_classical = true
                startswith(s, "open Classical") && continue
            end

            if !startswith(raw_line, " ") && !startswith(raw_line, "\t")
                m_decl = match(_LEAN_RE_DECL, s)
                if m_decl !== nothing
                    kind = Symbol(m_decl.captures[1])
                    rest = String(m_decl.captures[2])
                    short_name = _lean_extract_decl_name(kind, rest, ln)
                    qual_name = isempty(ns_stack) ? short_name : join(vcat(ns_stack, [short_name]), ".")
                    is_nc = file_noncomp_section || occursin("noncomputable", s)
                    uses_cl = prev_open_classical || occursin("Classical", s)
                    push!(starts, (ln, kind, short_name, qual_name, is_nc, uses_cl))
                    prev_open_classical = false
                    continue
                end
            end
            prev_open_classical = false
        end

        for k in eachindex(starts)
            ln, kind, short_name, qual_name, is_nc, uses_cl = starts[k]
            end_ln = (k < length(starts)) ? (starts[k + 1][1] - 1) : n_lines
            while end_ln > ln
                ts = strip(clean_lines[end_ln])
                if isempty(ts) || startswith(ts, "end ") || ts == "end" || startswith(ts, "namespace ") ||
                   startswith(ts, "variable ") || startswith(ts, "open ")
                    end_ln -= 1
                else
                    break
                end
            end
            chunk = join(@view(clean_lines[ln:end_ln]), "\n")
            sig_txt, body_txt = _lean_split_sig_body(chunk, kind)
            fields = (kind === :structure || kind === :class) ? _lean_extract_struct_fields(clean_lines, ln, end_ln) : String[]
            has_sry = _lean_has_word_sorry(chunk)
            uses_cl_full = uses_cl || occursin("Classical", chunk)
            is_obf = _lean_is_obfuscated_ident(short_name)

            did = length(decls) + 1
            d = LeanDecl(
                did, mod_name, rel, ln, kind, short_name, qual_name,
                is_obf, is_nc, uses_cl_full, has_sry, sig_txt, include_bodies ? body_txt : "", fields,
            )
            push!(decls, d)
            push!(mod_decl_ids, did)

            for key in unique((short_name, String(last(split(short_name, '.'))), qual_name))
                push!(get!(name_to_ids, key, Int[]), did)
            end
        end

        modules[mod_name] = LeanModule(mod_name, rel, n_lines, n_bytes, unique(imp_int), unique(imp_ext), mod_decl_ids)
    end
    parse_ms = (time_ns() - t0) / 1e6

    # Deterministic transitive import closure per module
    imp_closure = Dict{String, Set{String}}()
    for mname in sort!(collect(keys(modules)))
        seen = Set{String}()
        q = copy(modules[mname].imports_internal)
        while !isempty(q)
            nxt = popfirst!(q)
            if !(nxt in seen) && haskey(modules, nxt)
                push!(seen, nxt)
                for dep in modules[nxt].imports_internal
                    !(dep in seen) && push!(q, dep)
                end
            end
        end
        imp_closure[mname] = seen
    end

    t1 = time_ns()
    N = length(decls)
    sig_adj = [Int[] for _ in 1:N]
    body_adj = [Int[] for _ in 1:N]
    all_adj = [Int[] for _ in 1:N]
    rev_adj = [Int[] for _ in 1:N]
    ext_refs = [String[] for _ in 1:N]

    for u in 1:N
        du = decls[u]
        own_leaf = String(last(split(du.short_name, '.')))
        allowed_mods = imp_closure[du.mod_name]
        sig_seen = Set{Int}()
        body_seen = Set{Int}()
        ext_seen = Set{String}()

        for (txt, target_set) in ((du.sig_text, sig_seen), (du.body_text, body_seen))
            for m in eachmatch(_LEAN_RE_IDENT, txt)
                tok = String(m.captures[1])
                tok == own_leaf && continue
                ids = get(name_to_ids, tok, nothing)
                if ids !== nothing
                    matched_local = false
                    for v in ids
                        v == u && continue
                        dv = decls[v]
                        if (dv.mod_name == du.mod_name && dv.line < du.line) || (dv.mod_name in allowed_mods)
                            push!(target_set, v)
                            matched_local = true
                        end
                    end
                    if !matched_local && _lean_is_obf_token(tok)
                        push!(ext_seen, tok)
                    end
                elseif _lean_is_obf_token(tok)
                    push!(ext_seen, tok)
                end
            end
        end

        sig_adj[u] = sort!(collect(sig_seen))
        body_adj[u] = sort!(collect(body_seen))
        all_u = sort!(collect(union(sig_seen, body_seen)))
        all_adj[u] = all_u
        for v in all_u
            push!(rev_adj[v], u)
        end
        ext_refs[u] = sort!(collect(ext_seen))
    end

    sccs = _lean_tarjan_scc(all_adj)
    topo_layer = _lean_topo_layers(all_adj)
    graph_ms = (time_ns() - t1) / 1e6

    g = LeanProofGraph(
        String(dir), modules, decls, name_to_ids,
        sig_adj, body_adj, all_adj, rev_adj, ext_refs,
        topo_layer, sccs, parse_ms, graph_ms,
    )
    if !isempty(cpath) && !is_filtered
        mkpath(dirname(abspath(cpath)))
        tmp = string(cpath, ".tmp.", getpid(), ".", time_ns())
        try
            Serialization.serialize(tmp, (:lean_proof_graph_v2, abspath(String(dir)), include_bodies, manifest_sha, g))
            Base.Filesystem.rename(tmp, cpath)
        catch err
            rm(tmp; force = true)
            rethrow(err)
        end
    end
    return g
end

"""
    lean_cone(g::LeanProofGraph, sym::AbstractString) -> LeanCone

Computes the minimal transitive dependency cone for `sym`, including counts of
`axiom`, `sorry`, `noncomputable`, and `Classical` declarations plus unindexed
external obfuscated frontier identifiers.
"""
function lean_cone(g::LeanProofGraph, sym::AbstractString)::LeanCone
    ids = get(g.name_to_ids, String(sym), Int[])
    isempty(ids) && throw(ArgumentError("lean_cone: symbol not found in LeanProofGraph: $sym"))
    root_id = first(ids)
    visited = Set{Int}([root_id])
    queue = Int[root_id]
    ext = Set{String}()
    while !isempty(queue)
        u = popfirst!(queue)
        for e in g.ext_refs[u]
            push!(ext, e)
        end
        for v in g.all_adj[u]
            if !(v in visited)
                push!(visited, v)
                push!(queue, v)
            end
        end
    end
    nodes = sort!(collect(visited))
    return LeanCone(
        root_id,
        g.decls[root_id].short_name,
        nodes,
        count(id -> g.decls[id].kind === :axiom, nodes),
        count(id -> g.decls[id].has_sorry, nodes),
        count(id -> g.decls[id].is_noncomputable, nodes),
        count(id -> g.decls[id].uses_classical, nodes),
        sort!(collect(ext)),
    )
end

"""
    lean_fingerprint(g::LeanProofGraph, id::Int) -> Vector{Float64}

Returns the unit-normalized 14-dimensional structural fingerprint vector of
declaration `id` based on declaration kind, Mathlib anchor families, and graph
in/out degree.
"""
function lean_fingerprint(g::LeanProofGraph, id::Int)::Vector{Float64}
    d = g.decls[id]
    txt = d.sig_text * "\n" * d.body_text
    v = zeros(Float64, _LEAN_FP_DIM)
    v[1] = (d.kind === :structure || d.kind === :class) ? 1.5 : 0.0
    v[2] = (d.kind === :theorem || d.kind === :lemma) ? 1.0 : 0.0
    v[3] = (d.kind === :def || d.kind === :abbrev) ? 1.0 : 0.0
    v[4] = occursin(r"\bMatrix\b", txt) ? 1.4 : 0.0
    v[5] = occursin(r"\b(Finset|Fintype)\b", txt) ? 1.0 : 0.0
    v[6] = occursin(r"\b(Setoid|Equiv\.Perm|Renaming)\b", txt) ? 1.8 : 0.0
    v[7] = (occursin("∫", txt) || occursin("MeasureTheory", txt) || occursin("𝔼", txt)) ? 1.6 : 0.0
    v[8] = occursin(r"\b(Real\.log|negMulLog|binEntropy)\b", txt) ? 2.0 : 0.0
    v[9] = occursin(r"\b(Nat\.Primes|Prime|padic|ℤ)\b", txt) ? 1.4 : 0.0
    v[10] = occursin(r"\b(Filter|Tendsto|Ultrafilter|sSup|sInf)\b", txt) ? 1.6 : 0.0
    v[11] = (occursin("⊔", txt) || occursin("⊓", txt) || occursin("Monotone", txt) || occursin("⊥", txt)) ? 1.5 : 0.0
    v[12] = occursin(r"\b(Sub|CommRing|Field|deg|step|cut)\b", txt) ? 1.5 : 0.0
    v[13] = log1p(Float64(length(g.rev_adj[id]))) * 0.4
    v[14] = log1p(Float64(length(g.all_adj[id]))) * 0.4
    nrm = _lean_vec_norm(v)
    return nrm > 0.0 ? (v ./ nrm) : v
end

"""
    lean_decompile(g::LeanProofGraph, sym::AbstractString) -> LeanSemanticPrediction
    lean_decompile(g::LeanProofGraph, id::Int) -> LeanSemanticPrediction

Classifies a Lean declaration into a semantic archetype purely from
un-obfuscated Mathlib/Lean anchors, structure fields, and graph shape (zero
hardcoded obfuscated symbol IDs).
"""
function lean_decompile(g::LeanProofGraph, id::Int)::LeanSemanticPrediction
    d = g.decls[id]
    txt = d.sig_text * "\n" * d.body_text
    fset = Set(d.fields)
    anchors = String[]

    scores = Dict{Symbol, Float64}(
        :ENTROPY_PRICE_KERNEL => 0.0,
        :PARTITION_FILTRATION_LATTICE => 0.0,
        :ARITHMETIC_DEGREE_PACKAGE => 0.0,
        :RANK_GEOMETRY_BUNDLE => 0.0,
        :GAUSSIAN_MARGINAL_LAW => 0.0,
        :PADIC_LOCAL_VALUATION => 0.0,
        :MATRIX_LINEAR_OPERATOR => 0.0,
        :GROUP_ACTION_RENAMING => 0.0,
    )

    if occursin("negMulLog", txt) || occursin("Real.log", txt)
        scores[:ENTROPY_PRICE_KERNEL] += 2.5
        push!(anchors, "Real.log/negMulLog")
    end
    if ("star" in fset) || ("prime" in fset) || occursin("Prime", txt)
        scores[:ENTROPY_PRICE_KERNEL] += 2.0
        scores[:PADIC_LOCAL_VALUATION] += 1.5
        push!(anchors, "Prime/star")
    end
    if occursin("binEntropy", txt) || ("deg" in fset) || ("cut" in fset) || ("nonpos" in fset)
        scores[:ARITHMETIC_DEGREE_PACKAGE] += 4.0
        push!(anchors, "binEntropy/deg/cut")
    end
    if occursin("Setoid", txt) || ("mono" in fset) || occursin("Monotone", txt) || occursin("⊔", txt) || occursin("⊓", txt)
        scores[:PARTITION_FILTRATION_LATTICE] += 2.4
        push!(anchors, "Setoid/Monotone/lattice")
    end
    if ("normal" in fset) && ("prod" in fset) && ("mass" in fset)
        scores[:RANK_GEOMETRY_BUNDLE] += 5.0
        push!(anchors, "fields(mass,normal,prod)")
    end
    if occursin("p ^ 2 =", txt) || occursin("q ^ 2 + r ^ 2", txt) || (occursin("step a", txt) && occursin("step b", txt))
        scores[:GAUSSIAN_MARGINAL_LAW] += 4.0
        push!(anchors, "2D-quadratic-Gaussian")
    end
    if occursin("Nat.Primes", txt) || occursin("ℝ≥0∞", txt) || occursin("ENNReal", txt) || occursin("pl ", txt)
        scores[:PADIC_LOCAL_VALUATION] += 2.8
        push!(anchors, "Nat.Primes/ENNReal/pl")
    end
    if occursin("Matrix", txt)
        scores[:MATRIX_LINEAR_OPERATOR] += 1.6
        push!(anchors, "Matrix")
    end
    if occursin("Equiv.Perm", txt) || occursin("Renaming", txt) || ("move" in fset)
        scores[:GROUP_ACTION_RENAMING] += 2.6
        push!(anchors, "Equiv.Perm/Renaming")
    end
    if occursin("𝔼 ", txt) && occursin("Real.log", txt)
        scores[:ENTROPY_PRICE_KERNEL] += 2.0
        push!(anchors, "E[-log dens]")
    end

    best_arch = :GENERIC_LEMMA_OR_DEF
    best_sc = 0.0
    for arch in sort!(collect(keys(scores)))
        sc = scores[arch]
        if sc > best_sc
            best_sc = sc
            best_arch = arch
        end
    end
    return LeanSemanticPrediction(id, d.short_name, best_arch, best_sc, unique(anchors))
end

function lean_decompile(g::LeanProofGraph, sym::AbstractString)::LeanSemanticPrediction
    ids = get(g.name_to_ids, String(sym), Int[])
    isempty(ids) && throw(ArgumentError("lean_decompile: symbol not found in LeanProofGraph: $sym"))
    return lean_decompile(g, first(ids))
end

"""
    lean_twins(g::LeanProofGraph; min_cosine::Float64 = 0.92, limit::Int = 10, cross_module::Bool = true) -> Vector{LeanStructuralTwin}

Finds structurally isomorphic obfuscated declarations via cosine similarity over
14-D structural fingerprints.
"""
function lean_twins(
    g::LeanProofGraph;
    min_cosine::Float64 = 0.92,
    limit::Int = 10,
    cross_module::Bool = true,
)::Vector{LeanStructuralTwin}
    obf_ids = Int[d.id for d in g.decls if d.is_obfuscated && (d.kind === :structure || d.kind === :def || d.kind === :abbrev)]
    fps = Dict{Int, Vector{Float64}}(id => lean_fingerprint(g, id) for id in obf_ids)
    twins = LeanStructuralTwin[]
    n = length(obf_ids)
    for i in 1:n
        u = obf_ids[i]
        fu = fps[u]
        du = g.decls[u]
        for j in (i + 1):n
            v = obf_ids[j]
            dv = g.decls[v]
            (cross_module && du.mod_name == dv.mod_name) && continue
            sim = _lean_vec_dot(fu, fps[v])
            if sim >= min_cosine
                push!(twins, LeanStructuralTwin(
                    sim, u, du.short_name, du.mod_name, du.kind,
                    v, dv.short_name, dv.mod_name, dv.kind,
                ))
            end
        end
    end
    sort!(twins; by = t -> (-t.cosine, t.id_a, t.id_b))
    k = min(limit, length(twins))
    return k == 0 ? LeanStructuralTwin[] : LeanStructuralTwin[t for t in @view(twins[1:k])]
end

"""
    lean_hubs(g::LeanProofGraph; limit::Int = 10) -> Vector{NamedTuple}

Returns the top `limit` highest-in-degree Lean declarations across `g` together
with their module, line, degree, topological layer, and predicted archetype.
"""
function lean_hubs(g::LeanProofGraph; limit::Int = 10)
    n = length(g.decls)
    n == 0 && return NamedTuple[]
    order = sort(collect(1:n); by = id -> (-length(g.rev_adj[id]), -length(g.all_adj[id]), id))
    k = min(limit, n)
    return [
        (
            id = id,
            name = g.decls[id].short_name,
            kind = g.decls[id].kind,
            mod_name = g.decls[id].mod_name,
            line = g.decls[id].line,
            in_degree = length(g.rev_adj[id]),
            out_degree = length(g.all_adj[id]),
            topo_layer = g.topo_layer[id],
            archetype = lean_decompile(g, id).archetype,
        )
        for id in @view(order[1:k])
    ]
end

# ------------------------------------------------------------------------------
# Streaming Full-Repo Lean 4 Trust-Boundary & Import-Cone Auditor
# ------------------------------------------------------------------------------

const _LEAN_TRUST_CATS = (
    :axiom,
    :sorry,
    :admit,
    :sorryAx,
    :opaque,
    :attr_extern,
    :attr_implemented_by,
    :unsafe,
    :partial,
    :native_decide,
    :ofReduceBool,
    :trustCompiler,
    :classical_choice,
    :skipKernelTC,
)

const _LT_PAT_AXIOM = codeunits("axiom")
const _LT_PAT_SORRY = codeunits("sorry")
const _LT_PAT_ADMIT = codeunits("admit")
const _LT_PAT_SORRYAX = codeunits("sorryAx")
const _LT_PAT_OPAQUE = codeunits("opaque")
const _LT_PAT_EXTERN = codeunits("@[extern")
const _LT_PAT_IMPLBY = codeunits("@[implemented_by")
const _LT_PAT_UNSAFE = codeunits("unsafe")
const _LT_PAT_PARTIAL = codeunits("partial")
const _LT_PAT_NATDEC = codeunits("native_decide")
const _LT_PAT_OFREDUCE = codeunits("ofReduceBool")
const _LT_PAT_TRUSTC = codeunits("trustCompiler")
const _LT_PAT_CCHOICE = codeunits("Classical.choice")
const _LT_PAT_SKIPKTC = codeunits("skipKernelTC")
const _LT_RE_UNSAFE_DECL = r"\bunsafe\s+(?:(?:private|protected|noncomputable|partial|scoped|local)\s+)*(?:def|axiom|theorem|lemma|structure|inductive|instance|opaque|abbrev|class|constant)\b"

@inline function _lt_is_ident_byte(b::UInt8)::Bool
    return (UInt8('A') <= b <= UInt8('Z')) ||
           (UInt8('a') <= b <= UInt8('z')) ||
           (UInt8('0') <= b <= UInt8('9')) ||
           b == UInt8('_') || b == UInt8('\'')
end

@inline function _lt_has_word_bytes(cu::Base.CodeUnits{UInt8, String}, pat::Base.CodeUnits{UInt8, String})::Bool
    n = length(cu)
    m = length(pat)
    m > n && return false
    limit = n - m + 1
    p1 = pat[1]
    @inbounds for i in 1:limit
        cu[i] == p1 || continue
        ok = true
        for j in 2:m
            if cu[i + j - 1] != pat[j]
                ok = false
                break
            end
        end
        ok || continue
        left_ok = (i == 1) || !_lt_is_ident_byte(cu[i - 1])
        right_ok = (i + m - 1 == n) || !_lt_is_ident_byte(cu[i + m])
        (left_ok && right_ok) && return true
    end
    return false
end

@inline function _lt_has_sub_bytes(cu::Base.CodeUnits{UInt8, String}, pat::Base.CodeUnits{UInt8, String})::Bool
    n = length(cu)
    m = length(pat)
    m > n && return false
    limit = n - m + 1
    p1 = pat[1]
    @inbounds for i in 1:limit
        cu[i] == p1 || continue
        ok = true
        for j in 2:m
            if cu[i + j - 1] != pat[j]
                ok = false
                break
            end
        end
        ok && return true
    end
    return false
end

function _lt_strip_line!(
    buf::Vector{UInt8},
    raw::String,
    block_depth::Int;
    keep_strings::Bool = false,
)::Int
    empty!(buf)
    cu = codeunits(raw)
    n = length(cu)
    i = 1
    in_str = false
    bd = block_depth
    @inbounds while i <= n
        c = cu[i]
        if bd > 0
            if c == UInt8('/') && i < n && cu[i + 1] == UInt8('-')
                bd += 1
                i += 2
            elseif c == UInt8('-') && i < n && cu[i + 1] == UInt8('/')
                bd -= 1
                i += 2
            else
                i += 1
            end
        elseif in_str
            keep_strings && push!(buf, c)
            if c == UInt8('\\') && i < n
                keep_strings && push!(buf, cu[i + 1])
                i += 2
            else
                c == UInt8('"') && (in_str = false)
                i += 1
            end
        else
            if c == UInt8('"')
                in_str = true
                push!(buf, keep_strings ? c : UInt8(' '))
                i += 1
            elseif c == UInt8('-') && i < n && cu[i + 1] == UInt8('-')
                break
            elseif c == UInt8('/') && i < n && cu[i + 1] == UInt8('-')
                bd += 1
                keep_strings || push!(buf, UInt8(' '))
                i += 2
            else
                push!(buf, c)
                i += 1
            end
        end
    end
    return bd
end

function _lt_parse_import(s::AbstractString)::Union{Nothing, String}
    t = strip(s)
    isempty(t) && return nothing
    if startswith(t, "public ")
        t = lstrip(SubString(t, 8))
    elseif startswith(t, "private ")
        t = lstrip(SubString(t, 9))
    end
    if startswith(t, "meta ")
        t = lstrip(SubString(t, 6))
    end
    startswith(t, "import ") || return nothing
    rest = lstrip(SubString(t, 8))
    if startswith(rest, "all ")
        rest = lstrip(SubString(rest, 5))
    end
    isempty(rest) && return nothing
    sp = findfirst(c -> c == ' ' || c == '\t' || c == '\r', rest)
    mod = sp === nothing ? String(rest) : String(SubString(rest, firstindex(rest), prevind(rest, sp)))
    return isempty(mod) ? nothing : mod
end

@inline function _lt_is_header_directive(t::AbstractString)::Bool
    return isempty(t) || t == "module" || t == "prelude" ||
           startswith(t, "module ") || startswith(t, "module\t") ||
           startswith(t, "prelude ") || startswith(t, "prelude\t")
end

function _lt_short_snippet(s::String, maxlen::Int = 110)::String
    t = strip(s)
    ncodeunits(t) <= maxlen && return String(t)
    io = IOBuffer()
    k = 0
    for ch in t
        k += 1
        k > maxlen && break
        print(io, ch)
    end
    print(io, "...")
    return String(take!(io))
end

function _lt_record!(
    hit_counts::Dict{Symbol, Int},
    hits::Dict{Symbol, Vector{LeanTrustHit}},
    cat::Symbol,
    mod_name::String,
    rel::String,
    ln::Int,
    clean::String,
    max_store::Int,
)::Nothing
    hit_counts[cat] += 1
    vec = hits[cat]
    if length(vec) < max_store
        push!(vec, LeanTrustHit(mod_name, rel, ln, cat, _lt_short_snippet(clean)))
    end
    return nothing
end

function _lt_scan_file!(
    full::String,
    mod_name::String,
    rel::String,
    buf::Vector{UInt8},
    hit_counts::Dict{Symbol, Int},
    hits::Dict{Symbol, Vector{LeanTrustHit}},
    max_store::Int,
    collect_imports::Bool,
)::Tuple{Int, Vector{String}}
    mod_imps = String[]
    block_depth = 0
    ln = 0
    in_import_header = collect_imports
    io = open(full, "r")
    try
        while !eof(io)
            raw = readline(io)
            ln += 1
            block_depth = _lt_strip_line!(buf, raw, block_depth)
            isempty(buf) && continue
            clean = String(copy(buf))
            cu = codeunits(clean)

            if in_import_header
                imp = _lt_parse_import(clean)
                if imp !== nothing
                    push!(mod_imps, imp)
                    continue
                end
                t = strip(clean)
                _lt_is_header_directive(t) && continue
                in_import_header = false
            end

            _lt_has_word_bytes(cu, _LT_PAT_AXIOM) && _lt_record!(hit_counts, hits, :axiom, mod_name, rel, ln, clean, max_store)
            _lt_has_word_bytes(cu, _LT_PAT_SORRY) && _lt_record!(hit_counts, hits, :sorry, mod_name, rel, ln, clean, max_store)
            _lt_has_word_bytes(cu, _LT_PAT_ADMIT) && _lt_record!(hit_counts, hits, :admit, mod_name, rel, ln, clean, max_store)
            _lt_has_word_bytes(cu, _LT_PAT_SORRYAX) && _lt_record!(hit_counts, hits, :sorryAx, mod_name, rel, ln, clean, max_store)
            _lt_has_word_bytes(cu, _LT_PAT_OPAQUE) && _lt_record!(hit_counts, hits, :opaque, mod_name, rel, ln, clean, max_store)
            _lt_has_sub_bytes(cu, _LT_PAT_EXTERN) && _lt_record!(hit_counts, hits, :attr_extern, mod_name, rel, ln, clean, max_store)
            _lt_has_sub_bytes(cu, _LT_PAT_IMPLBY) && _lt_record!(hit_counts, hits, :attr_implemented_by, mod_name, rel, ln, clean, max_store)
            (_lt_has_word_bytes(cu, _LT_PAT_UNSAFE) && occursin(_LT_RE_UNSAFE_DECL, clean)) &&
                _lt_record!(hit_counts, hits, :unsafe, mod_name, rel, ln, clean, max_store)
            _lt_has_word_bytes(cu, _LT_PAT_PARTIAL) && _lt_record!(hit_counts, hits, :partial, mod_name, rel, ln, clean, max_store)
            _lt_has_word_bytes(cu, _LT_PAT_NATDEC) && _lt_record!(hit_counts, hits, :native_decide, mod_name, rel, ln, clean, max_store)
            _lt_has_word_bytes(cu, _LT_PAT_OFREDUCE) && _lt_record!(hit_counts, hits, :ofReduceBool, mod_name, rel, ln, clean, max_store)
            _lt_has_word_bytes(cu, _LT_PAT_TRUSTC) && _lt_record!(hit_counts, hits, :trustCompiler, mod_name, rel, ln, clean, max_store)
            _lt_has_sub_bytes(cu, _LT_PAT_CCHOICE) && _lt_record!(hit_counts, hits, :classical_choice, mod_name, rel, ln, clean, max_store)
            _lt_has_sub_bytes(cu, _LT_PAT_SKIPKTC) && _lt_record!(hit_counts, hits, :skipKernelTC, mod_name, rel, ln, clean, max_store)
        end
    finally
        close(io)
    end
    return (ln, mod_imps)
end

"""
    lean_trust_audit(
        dir::AbstractString;
        roots::AbstractVector{<:AbstractString} = String[],
        max_hits_per_cat::Int = 50,
    ) -> LeanTrustAuditResult

Streaming zero-dependency trust-boundary and transitive import-cone scanner over
every `.lean` file in `dir` (designed for 100k-file / 14M-line repos with O(1)
file memory and zero inner-loop regex). Strips `--` line comments, nested
`/- ... -/` block comments, and `"..."` string literals before checking for
`axiom`, `sorry`, `admit`, `sorryAx`, `opaque`, `@[extern`, `@[implemented_by`,
`unsafe`, `partial`, `native_decide`, `ofReduceBool`, `trustCompiler`,
`Classical.choice`, and `skipKernelTC`.
"""
function lean_trust_audit(
    dir::AbstractString;
    roots::AbstractVector{<:AbstractString} = String[],
    max_hits_per_cat::Int = 50,
)::LeanTrustAuditResult
    isdir(dir) || throw(ArgumentError("lean_trust_audit: directory not found: $dir"))
    t0 = time_ns()

    file_pairs = _lean_collect_files(dir)
    n_files = length(file_pairs)
    n_lines = 0
    n_bytes = 0
    imports = Dict{String, Vector{String}}()
    mod_to_full = Dict{String, Tuple{String, String}}()
    hit_counts = Dict{Symbol, Int}(c => 0 for c in _LEAN_TRUST_CATS)
    hits = Dict{Symbol, Vector{LeanTrustHit}}(c => LeanTrustHit[] for c in _LEAN_TRUST_CATS)

    buf = UInt8[]
    sizehint!(buf, 1024)

    for (rel, full) in file_pairs
        mod_name = _lean_rel_to_mod(rel)
        n_bytes += filesize(full)
        ln, mod_imps = _lt_scan_file!(full, mod_name, rel, buf, hit_counts, hits, max_hits_per_cat, true)
        n_lines += ln
        imports[mod_name] = mod_imps
        mod_to_full[mod_name] = (rel, full)
    end

    # External imports (strictly deterministic sorted list)
    ext_set = Set{String}()
    for m in sort!(collect(keys(imports)))
        for dep in imports[m]
            haskey(imports, dep) || push!(ext_set, dep)
        end
    end
    ext_list = sort!(collect(ext_set))
    non_mathlib = String[e for e in ext_list if !(e == "Mathlib" || startswith(e, "Mathlib.") || e == "Init" || startswith(e, "Init.") || e == "Lean" || startswith(e, "Lean.") || e == "Std" || startswith(e, "Std."))]

    # Exact transitive import cone when `roots` are specified
    cone_mods = String[]
    cone_hit_counts = copy(hit_counts)
    if !isempty(roots)
        visited = Set{String}()
        queue = String[]
        for r in roots
            rs = String(r)
            if haskey(imports, rs) && !(rs in visited)
                push!(visited, rs)
                push!(queue, rs)
            end
        end
        while !isempty(queue)
            u = popfirst!(queue)
            for v in imports[u]
                if haskey(imports, v) && !(v in visited)
                    push!(visited, v)
                    push!(queue, v)
                end
            end
        end
        cone_mods = sort!(collect(visited))
        any_trunc = any(c -> hit_counts[c] > length(hits[c]), _LEAN_TRUST_CATS)
        if any_trunc
            cone_hit_counts = Dict{Symbol, Int}(c => 0 for c in _LEAN_TRUST_CATS)
            cone_hits_tmp = Dict{Symbol, Vector{LeanTrustHit}}(c => LeanTrustHit[] for c in _LEAN_TRUST_CATS)
            for m in cone_mods
                rel, full = mod_to_full[m]
                _lt_scan_file!(full, m, rel, buf, cone_hit_counts, cone_hits_tmp, 1, false)
            end
        else
            cone_hit_counts = Dict{Symbol, Int}(c => count(h -> h.mod_name in visited, hits[c]) for c in _LEAN_TRUST_CATS)
        end
    end

    elapsed_s = (time_ns() - t0) / 1e9
    return LeanTrustAuditResult(
        String(dir), n_files, n_lines, n_bytes, elapsed_s,
        hit_counts, hits, ext_list, non_mathlib, cone_mods, cone_hit_counts,
    )
end

# ------------------------------------------------------------------------------
# Phidra Lean 4 Static Pre-Flight, Seam Audit & Cone Blueprint Extractor (v1.2.2)
# Unified on `_lt_strip_line!` + `lean_codegraph` (zero duplicate comment strippers)
# ------------------------------------------------------------------------------

struct LeanPreflightFinding
    code::String
    severity::Symbol
    file::String
    line::Int
    message::String
end

struct LeanSeamViolation
    code::String
    severity::Symbol
    mod::String
    line::Int
    message::String
end

struct LeanPreflightResult
    ok::Bool
    n_files::Int
    errors::Int
    warnings::Int
    findings::Vector{LeanPreflightFinding}
    elapsed_ms::Float64
end

struct LeanSeamAuditResult
    ok::Bool
    root::String
    n_modules::Int
    violations::Vector{LeanSeamViolation}
    elapsed_ms::Float64
end

struct LeanConeBlueprintResult
    markdown::String
    n_modules::Int
    target_cone::Int
    subtract_cone::Int
    upstream_lines::Int
    n_decls::Int
    n_buckets::Int
    elapsed_ms::Float64
end

const DEFAULT_LEAN_ALLOWED_AXIOMS = Set{String}(["propext", "Classical.choice", "Quot.sound"])

struct LeanAxiomAuditResult
    passed::Bool
    checked::Dict{String, Vector{String}}
    bad_axioms::Vector{Tuple{String, String}}
    missing::Vector{String}
    elapsed_ms::Float64
end

function Base.show(io::IO, r::LeanPreflightResult)
    st = r.ok ? "OK" : "FAIL"
    print(io, "LeanPreflightResult(", st, ", files=", r.n_files,
          ", errors=", r.errors, ", warnings=", r.warnings,
          ", ", round(r.elapsed_ms; digits = 2), " ms)")
end

function Base.show(io::IO, r::LeanSeamAuditResult)
    st = r.ok ? "OK" : "FAIL"
    print(io, "LeanSeamAuditResult(", st, ", modules=", r.n_modules,
          ", violations=", length(r.violations),
          ", ", round(r.elapsed_ms; digits = 2), " ms)")
end

function Base.show(io::IO, r::LeanConeBlueprintResult)
    print(io, "LeanConeBlueprintResult(modules=", r.n_modules,
          ", loc=", r.upstream_lines, ", decls=", r.n_decls,
          ", buckets=", r.n_buckets, ", ", round(r.elapsed_ms; digits = 2), " ms)")
end

function Base.show(io::IO, r::LeanAxiomAuditResult)
    st = r.passed ? "PASS" : "FAIL"
    print(io, "LeanAxiomAuditResult(", st, ", checked=", length(r.checked),
          ", bad=", length(r.bad_axioms), ", missing=", length(r.missing),
          ", ", round(r.elapsed_ms; digits = 2), " ms)")
end

const _LP_RE_BANNED_V434 = r"\b(Inf\.inf|Sup\.sup|dif_pos|dif_neg|if_pos|if_neg|coeff_X'|mem_vars)\b"
const _LP_RE_LETI_PROP = r"\bletI\b[^:]*(?::\s*[^:=]*(?:≤|<|=|≠|∀|∃|↔|→|∈|⊆|∣))[^:=]*:="
const _LP_RE_OPEN_QUOT = r"^\s*open\s+(?:.*\s)?Quotient\b"
const _LP_RE_UNQUAL_SUPP = r"(?<![A-Za-z0-9_\.])(support_add|support_mul)\b"
const _LP_RE_REDUCIBLE = r"@\[[^\]]*\breducible\b[^\]]*\]"
const _LP_RE_RED_DANGER = r"\b(Quotient|Submodule|CompleteLattice|UltraSub)\b"
const _LP_RE_WITT_COERCE = r"WittVector\.map\s*\(\s*↑"
const _LP_RE_FORBIDDEN = r"\b(sorry|admit|axiom|native_decide|partial|Float)\b"
const _LP_RE_LEAK_IMP = r"^\s*(?:(?:public|private)\s+)?(?:meta\s+)?import(?:\s+all)?\s+(?:P|Q|R)\."
const _LP_RE_SIMP_ARGS = r"\bsimp(?:\s+only)?\s*\[([^\]]+)\]"
const _LP_RE_UNREACH_RFL = r"\bsimp\b[^;\n]*<;>\s*rfl\b"

const _SA_RE_PERM1 = r"Equiv\.Perm\s*\(\s*Fin\s+1\s*\)"
const _SA_RE_SAMPLE_UNIT = r"Sample\s*:=\s*Unit\b"
const _SA_RE_LIFTMAP_ID = r"liftMap\s*:=\s*id\b"
const _SA_RE_ZERO_E = r"(?:\bE\s*:=\s*fun\s+_\s*=>\s*0\b|refine\s*⟨\s*fun\s+_\s*=>\s*0\b)"
const _SA_RE_ZERO_G0 = r"\bG[₀0]\s*:=\s*(?:fun\s+[^=]*=>\s*0\b|0\b)"
const _SA_RE_STEP_IND = r"\bstepIndicatorFilt\b"
const _SA_RE_TWOPT = r"finDimRankLattice\s+(?:\([^)]+\)|[A-Za-z0-9_]+)\s+0\b"
const _SA_RE_ZERO_FIELD = r":=\s*(?:fun\s+[^=]*=>\s*0\b|0\b)"
const _SA_RE_BRIDGE = r"(?:Bridge|Gaussian|Closure|Sieve|Capstone|Arakelov)"
const _SA_RE_ANCHOR_MOD = r"(?:AdelicAZ|ArakelovDegree|CoupledSpec)"i

const _CE_RE_OBF = r"\b([wv]\d{6})\b"
const _CE_RE_DECL_TOP = r"^(?:(?:private|protected|noncomputable|unsafe|partial|scoped|local|@\[[^\]]+\])\s+)*(?:def|theorem|lemma|structure|class|axiom|abbrev|inductive|instance|opaque|constant|end|namespace|section|variable|universe|open|set_option)\b"

function _lp_dup_simp_arg(clean::String)::Union{Nothing, String}
    m = match(_LP_RE_SIMP_ARGS, clean)
    m === nothing && return nothing
    seen = Set{String}()
    for tok in split(m.captures[1], ',')
        t = String(strip(tok))
        isempty(t) && continue
        t in seen && return t
        push!(seen, t)
    end
    return nothing
end

function _lp_scan_file!(
    out::Vector{LeanPreflightFinding},
    path::String,
    buf::Vector{UInt8},
    warn_lines::Int,
    error_lines::Int,
    strict_headers::Bool,
)::Nothing
    bd = 0
    ln = 0
    has_auto = false
    has_relaxed = false
    has_synth = false
    pending_red = 0
    io = open(path, "r")
    try
        for raw in eachline(io)
            ln += 1
            bd = _lt_strip_line!(buf, String(raw), bd)
            isempty(buf) && continue
            clean = String(copy(buf))
            isempty(strip(clean)) && continue

            occursin("set_option autoImplicit false", clean) && (has_auto = true)
            occursin("set_option relaxedAutoImplicit false", clean) && (has_relaxed = true)
            occursin("set_option maxSynthPendingDepth", clean) && (has_synth = true)

            m_ban = match(_LP_RE_BANNED_V434, clean)
            m_ban !== nothing && push!(out, LeanPreflightFinding("LP02", :error, path, ln,
                "Banned Lean v4.34.1 idiom `$(m_ban.captures[1])`."))
            occursin("*ᵥ", clean) && push!(out, LeanPreflightFinding("LP02", :error, path, ln,
                "Banned `*ᵥ` notation (use `Matrix.mulVec`)."))
            (occursin("letI", clean) && occursin(_LP_RE_LETI_PROP, clean)) && push!(out, LeanPreflightFinding("LP03", :warning, path, ln,
                "`letI` binding a Prop-valued term (prefer `haveI`)."))
            occursin(_LP_RE_OPEN_QUOT, clean) && push!(out, LeanPreflightFinding("LP04", :error, path, ln,
                "Bare `open Quotient` risks `Quotient.instLE` vs `CompleteLattice.toLE` clashes."))
            m_sup = match(_LP_RE_UNQUAL_SUPP, clean)
            m_sup !== nothing && push!(out, LeanPreflightFinding("LP04", :warning, path, ln,
                "Unqualified `$(m_sup.captures[1])` is ambiguous between `MvPolynomial` and `Finsupp`."))

            occursin(_LP_RE_REDUCIBLE, clean) && (pending_red = ln)
            if pending_red > 0 && (ln - pending_red <= 2)
                m_rd = match(_LP_RE_RED_DANGER, clean)
                if m_rd !== nothing
                    push!(out, LeanPreflightFinding("LP05", :error, path, ln,
                        "`@[reducible]` over `$(m_rd.captures[1])` triggers `whnf`/heartbeat timeouts."))
                    pending_red = 0
                end
            elseif pending_red > 0 && (ln - pending_red > 2)
                pending_red = 0
            end

            occursin(_LP_RE_WITT_COERCE, clean) && push!(out, LeanPreflightFinding("LP06", :warning, path, ln,
                "`WittVector.map (↑...)` triggers `AlgHom →+*` coercion mismatch (use `.toRingHom`)."))
            m_tr = match(_LP_RE_FORBIDDEN, clean)
            m_tr !== nothing && push!(out, LeanPreflightFinding("LP08", :error, path, ln,
                "Forbidden trust/numeric token `$(m_tr.captures[1])`."))
            occursin("@assert", clean) && push!(out, LeanPreflightFinding("LP08", :error, path, ln,
                "Forbidden `@assert` token."))
            (occursin("unsafe", clean) && occursin(_LT_RE_UNSAFE_DECL, clean)) && push!(out, LeanPreflightFinding("LP08", :error, path, ln,
                "Forbidden `unsafe` declaration head."))
            occursin(_LP_RE_LEAK_IMP, clean) && push!(out, LeanPreflightFinding("LP08", :error, path, ln,
                "Forbidden `P.*`/`Q.*`/`R.*` upstream leak import."))

            dup_s = _lp_dup_simp_arg(clean)
            dup_s !== nothing && push!(out, LeanPreflightFinding("LP09", :warning, path, ln,
                "Duplicate `simp` argument `$(dup_s)` (`unusedSimpArgs`)."))
            occursin(_LP_RE_UNREACH_RFL, clean) && push!(out, LeanPreflightFinding("LP09", :warning, path, ln,
                "`simp ... <;> rfl` often leaves unreachable `rfl` warning."))
        end
    finally
        close(io)
    end
    if strict_headers
        !has_auto && push!(out, LeanPreflightFinding("LP01", :warning, path, 1, "Missing `set_option autoImplicit false`."))
        !has_relaxed && push!(out, LeanPreflightFinding("LP01", :warning, path, 1, "Missing `set_option relaxedAutoImplicit false`."))
        !has_synth && push!(out, LeanPreflightFinding("LP01", :warning, path, 1, "Missing `set_option maxSynthPendingDepth 3`."))
    end
    if ln > error_lines
        push!(out, LeanPreflightFinding("LP07", :error, path, ln, "File has $(ln) lines (> $(error_lines)L monolith cap)."))
    elseif ln > warn_lines
        push!(out, LeanPreflightFinding("LP07", :warning, path, ln, "File has $(ln) lines (> $(warn_lines)L target cap)."))
    end
    return nothing
end

"""
    lean_preflight(path_or_dir::AbstractString; warn_lines=1500, error_lines=2200, strict_headers=true)

Fast (`<50 ms`) comment-stripped local static pre-flight scanner for Lean 4
modules catching `LP01-LP09` (missing options, banned v4.34.1 idioms, `letI` on
`Prop`, `open Quotient`, `@[reducible]` heartbeat traps, `AlgHom` coercions,
monolith line caps, forbidden trust tokens, and `unusedSimpArgs` triggers).
"""
function lean_preflight(
    path_or_dir::AbstractString;
    warn_lines::Int = 1500,
    error_lines::Int = 2200,
    strict_headers::Bool = true,
)
    p = String(path_or_dir)
    (isfile(p) || isdir(p)) || throw(ArgumentError("lean_preflight: path not found: $p"))
    t0 = time_ns()
    files = isfile(p) ? String[p] : String[full for (_, full) in _lean_collect_files(p)]
    findings = LeanPreflightFinding[]
    buf = UInt8[]
    sizehint!(buf, 1024)
    for f in files
        _lp_scan_file!(findings, f, buf, warn_lines, error_lines, strict_headers)
    end
    elapsed_ms = (time_ns() - t0) / 1e6
    n_err = count(x -> x.severity === :error, findings)
    n_warn = count(x -> x.severity === :warning, findings)
    return LeanPreflightResult(n_err == 0, length(files), n_err, n_warn, findings, elapsed_ms)
end

function _sa_trans_imports(g::LeanProofGraph, root_mod::String)::Set{String}
    visited = Set{String}([root_mod])
    queue = String[root_mod]
    while !isempty(queue)
        u = popfirst!(queue)
        mo = get(g.modules, u, nothing)
        mo === nothing && continue
        for dep in mo.imports_internal
            if !(dep in visited)
                push!(visited, dep)
                push!(queue, dep)
            end
        end
    end
    return visited
end

function _sa_scan_stubs!(
    violations::Vector{LeanSeamViolation},
    mod_name::String,
    full_path::String,
    buf::Vector{UInt8},
)::String
    isfile(full_path) || return ""
    bd = 0
    ln = 0
    zero_streak = 0
    zero_start = 0
    zero_emitted = false
    clean_all = IOBuffer()
    io = open(full_path, "r")
    try
        for raw in eachline(io)
            ln += 1
            bd = _lt_strip_line!(buf, String(raw), bd)
            isempty(buf) && continue
            clean = String(copy(buf))
            println(clean_all, clean)

            occursin(_SA_RE_PERM1, clean) && push!(violations, LeanSeamViolation("SA01", :error, mod_name, ln,
                "Trivial symmetry group `Equiv.Perm (Fin 1)`."))
            occursin(_SA_RE_SAMPLE_UNIT, clean) && push!(violations, LeanSeamViolation("SA02", :error, mod_name, ln,
                "Trivial `Sample := Unit` collapse."))
            occursin(_SA_RE_LIFTMAP_ID, clean) && push!(violations, LeanSeamViolation("SA03", :error, mod_name, ln,
                "Identity lift bypass `liftMap := id`."))
            occursin(_SA_RE_ZERO_E, clean) && push!(violations, LeanSeamViolation("SA04", :error, mod_name, ln,
                "Trivial zero-profile `E := fun _ => 0` collapse."))
            occursin(_SA_RE_ZERO_G0, clean) && push!(violations, LeanSeamViolation("SA05", :error, mod_name, ln,
                "Trivial zero-carrier `G₀ := 0` collapse."))
            occursin(_SA_RE_STEP_IND, clean) && push!(violations, LeanSeamViolation("SA04", :error, mod_name, ln,
                "Constant `stepIndicatorFilt` stub."))
            occursin(_SA_RE_TWOPT, clean) && push!(violations, LeanSeamViolation("SA06", :error, mod_name, ln,
                "Degenerate 0-dim `finDimRankLattice _ 0` 2-point `{⊥, ⊤}` stub."))

            if occursin(_SA_RE_ZERO_FIELD, clean)
                zero_streak == 0 && (zero_start = ln)
                zero_streak += 1
                if zero_streak >= 4 && !zero_emitted
                    push!(violations, LeanSeamViolation("SA05", :error, mod_name, zero_start,
                        "Zero-functional record stub (`>= 4` consecutive zero fields)."))
                    zero_emitted = true
                end
            elseif !isempty(strip(clean))
                zero_streak = 0
                zero_emitted = false
            end
        end
    finally
        close(io)
    end
    return String(take!(clean_all))
end

"""
    lean_seam_audit(dir; targets=String[], require_imports=String[], require_anchors=String[], check_bridge_coupling=true) -> LeanSeamAuditResult

Anti-decoupling & anti-stub gate over a Lean 4 repository (`SA01-SA08`).
Verifies mandatory transitive imports, shared carrier anchors, and absence of
trivial witness stubs (`Equiv.Perm (Fin 1)`, `Sample := Unit`, `liftMap := id`,
`E := fun _ => 0`, `stepIndicatorFilt`, zero-functional records, `{⊥, ⊤}`).
"""
function lean_seam_audit(
    dir::AbstractString;
    targets::AbstractVector{<:AbstractString} = String[],
    require_imports::AbstractVector{<:AbstractString} = String[],
    require_anchors::AbstractVector{<:AbstractString} = String[],
    check_bridge_coupling::Bool = true,
)::LeanSeamAuditResult
    t0 = time_ns()
    g = lean_codegraph(dir; include_bodies = false)
    violations = LeanSeamViolation[]
    mod_texts = Dict{String, String}()
    buf = UInt8[]
    sizehint!(buf, 1024)

    all_mods = sort!(collect(keys(g.modules)))
    for m in all_mods
        mod_texts[m] = _sa_scan_stubs!(violations, m, joinpath(dir, g.modules[m].file), buf)
    end

    for raw_t in targets
        tgt = String(raw_t)
        if !haskey(g.modules, tgt)
            push!(violations, LeanSeamViolation("SA00", :error, tgt, 1, "Target module `$(tgt)` not found."))
            continue
        end
        cone = _sa_trans_imports(g, tgt)
        for req in require_imports
            rs = String(req)
            (rs in cone) || push!(violations, LeanSeamViolation("SA07", :error, tgt, 1,
                "Missing required transitive import `$(rs)` in cone of `$(tgt)`."))
        end
        txt = get(mod_texts, tgt, "")
        for anc in require_anchors
            as = String(anc)
            occursin(as, txt) || push!(violations, LeanSeamViolation("SA08", :error, tgt, 1,
                "Missing required shared carrier anchor `$(as)` in `$(tgt)`."))
        end
    end

    if check_bridge_coupling
        anchor_mods = String[m for m in all_mods if occursin(_SA_RE_ANCHOR_MOD, m)]
        if !isempty(anchor_mods)
            for m in all_mods
                (m in anchor_mods) && continue
                occursin(_SA_RE_BRIDGE, m) || continue
                cone = _sa_trans_imports(g, m)
                if !any(a -> a in cone, anchor_mods)
                    push!(violations, LeanSeamViolation("SA07", :error, m, 1,
                        "Bridge/closure module `$(m)` does not transitively import any core anchor (`$(join(anchor_mods, ", "))`)."))
                end
            end
        end
    end

    elapsed_ms = (time_ns() - t0) / 1e6
    n_err = count(v -> v.severity === :error, violations)
    return LeanSeamAuditResult(n_err == 0, String(dir), length(all_mods), violations, elapsed_ms)
end

struct _CeRosettaEntry
    name::String
    description::String
end

function _ce_load_rosetta(path::AbstractString)
    by_full = Dict{String, _CeRosettaEntry}()
    by_leaf = Dict{String, _CeRosettaEntry}()
    ambiguous = Set{String}()
    (isempty(path) || !isfile(path)) && return (by_full = by_full, by_leaf = by_leaf)
    io = open(String(path), "r")
    try
        hdr = false
        for raw in eachline(io)
            if !hdr
                hdr = true
                continue
            end
            parts = split(raw, '\t')
            length(parts) >= 4 || continue
            rel = String(strip(parts[1]))
            isempty(rel) && continue
            name = String(strip(parts[3]))
            desc = length(parts) >= 8 ? String(strip(parts[8])) : ""
            ent = _CeRosettaEntry(name, desc)
            by_full[rel] = ent
            di = findlast('.', rel)
            leaf = di === nothing ? rel : String(SubString(rel, nextind(rel, di)))
            if !(leaf in ambiguous)
                prev = get(by_leaf, leaf, nothing)
                if prev === nothing
                    by_leaf[leaf] = ent
                elseif prev.name != name
                    delete!(by_leaf, leaf)
                    push!(ambiguous, leaf)
                end
            end
        end
    finally
        close(io)
    end
    return (by_full = by_full, by_leaf = by_leaf)
end

function _ce_resolve_mod(g::LeanProofGraph, raw_name::AbstractString)::String
    s = replace(strip(String(raw_name)), '/' => '.')
    endswith(s, ".lean") && (s = first(splitext(s)))
    haskey(g.modules, s) && return s
    cand_p = "P." * s
    haskey(g.modules, cand_p) && return cand_p
    for k in sort!(collect(keys(g.modules)))
        endswith(k, "." * s) && return k
    end
    throw(ArgumentError("lean_extract_cone: module not found: $(raw_name)"))
end

function _ce_cone(g::LeanProofGraph, seeds::AbstractVector{<:AbstractString})::Set{String}
    visited = Set{String}()
    queue = String[]
    for raw in seeds
        isempty(strip(String(raw))) && continue
        m = _ce_resolve_mod(g, raw)
        if !(m in visited)
            push!(visited, m)
            push!(queue, m)
        end
    end
    while !isempty(queue)
        u = popfirst!(queue)
        mo = get(g.modules, u, nothing)
        mo === nothing && continue
        for dep in mo.imports_internal
            if haskey(g.modules, dep) && !(dep in visited)
                push!(visited, dep)
                push!(queue, dep)
            end
        end
    end
    return visited
end

function _ce_topo_sort(g::LeanProofGraph, mod_set::Set{String})::Vector{String}
    indeg = Dict{String, Int}()
    rev_adj = Dict{String, Vector{String}}()
    sorted_mods = sort!(collect(mod_set))
    for m in sorted_mods
        indeg[m] = 0
        rev_adj[m] = String[]
    end
    for m in sorted_mods
        seen_dep = Set{String}()
        for dep in g.modules[m].imports_internal
            if (dep in mod_set) && dep != m && !(dep in seen_dep)
                push!(seen_dep, dep)
                indeg[m] += 1
                push!(rev_adj[dep], m)
            end
        end
    end
    ready = sort!(String[m for (m, d) in indeg if d == 0])
    ordered = String[]
    while !isempty(ready)
        u = popfirst!(ready)
        push!(ordered, u)
        for nxt in sort!(rev_adj[u])
            indeg[nxt] -= 1
            if indeg[nxt] == 0
                insert!(ready, searchsortedfirst(ready, nxt), nxt)
            end
        end
    end
    if length(ordered) < length(mod_set)
        for m in sorted_mods
            (m in ordered) || push!(ordered, m)
        end
    end
    return ordered
end

function _ce_annotate(txt::String, by_leaf::Dict{String, _CeRosettaEntry})::String
    isempty(by_leaf) && return txt
    return replace(txt, _CE_RE_OBF => m -> begin
        tok = String(m)
        e = get(by_leaf, tok, nothing)
        (e === nothing || isempty(e.name)) ? tok : "$(e.name)⟨$(tok)⟩"
    end)
end

function _ce_clean_sig(sig::String)::String
    s = String(strip(replace(sig, r"\s+" => " ")))
    idx_by = findfirst(" := by", s)
    idx_by !== nothing && (s = String(strip(SubString(s, 1, prevind(s, first(idx_by))))))
    idx_eq = findfirst(" :=", s)
    idx_eq !== nothing && (s = String(strip(SubString(s, 1, prevind(s, first(idx_eq))))))
    return _lt_short_snippet(s, 420)
end

function _ce_struct_fields(full_path::String, decl_line::Int)::Vector{String}
    isfile(full_path) || return String[]
    raw_lines = readlines(full_path)
    n = length(raw_lines)
    (decl_line < 1 || decl_line > n) && return String[]
    where_ln = 0
    for ln in decl_line:min(n, decl_line + 15)
        occursin(r"\bwhere\b", raw_lines[ln]) && (where_ln = ln; break)
    end
    where_ln == 0 && return String[]
    fields = String[]
    cur = ""
    for ln in (where_ln + 1):n
        raw = raw_lines[ln]
        s = strip(raw)
        if isempty(s)
            !isempty(cur) && (push!(fields, cur); cur = "")
            continue
        end
        startswith(s, "--") && continue
        (!startswith(raw, " ") && !startswith(raw, "\t")) && break
        occursin(_CE_RE_DECL_TOP, s) && break
        if startswith(raw, "  ") && !startswith(raw, "    ") && occursin(':', s)
            !isempty(cur) && push!(fields, cur)
            cur = String(s)
        else
            cur = isempty(cur) ? String(s) : (cur * " " * String(s))
        end
    end
    !isempty(cur) && push!(fields, cur)
    return fields
end

"""
    lean_extract_cone(dir_or_graph, targets; subtract=String[], renames_tsv="", title="Lean Proof-Cone Blueprint", max_bucket_lines=1500, buckets_only=false, cache_path="") -> LeanConeBlueprintResult

Extracts exact topological set-difference `cone(targets) \\ cone(subtract)` with
automatic `<= max_bucket_lines` parallel cleanroom bucket splits, stripped proof
bodies, structure field types, and inline Rosetta annotations from `renames_tsv`.
"""
function lean_extract_cone(
    dir_or_graph::Union{AbstractString, LeanProofGraph},
    targets::AbstractVector{<:AbstractString};
    subtract::AbstractVector{<:AbstractString} = String[],
    renames_tsv::AbstractString = "",
    title::AbstractString = "Lean Proof-Cone Blueprint",
    max_bucket_lines::Int = 1500,
    buckets_only::Bool = false,
    cache_path::AbstractString = "",
)::LeanConeBlueprintResult
    t0 = time_ns()
    g = dir_or_graph isa LeanProofGraph ? dir_or_graph :
        lean_codegraph(dir_or_graph; include_bodies = false, cache_path = cache_path)
    repo_dir = g.root
    rt = _ce_load_rosetta(renames_tsv)
    t_cone = _ce_cone(g, targets)
    s_cone = isempty(subtract) ? Set{String}() : _ce_cone(g, subtract)
    diff_set = setdiff(t_cone, s_cone)
    ordered = _ce_topo_sort(g, diff_set)

    # Partition into `<= max_bucket_lines` topological buckets
    buckets = Vector{Tuple{Int, Vector{String}, Int, Int, Vector{Int}}}()
    mod_to_b = Dict{String, Int}()
    cur_m = String[]; cur_l = 0; cur_d = 0
    for m in ordered
        mo = g.modules[m]
        if !isempty(cur_m) && (cur_l + mo.n_lines > max_bucket_lines)
            bi = length(buckets) + 1
            for cm in cur_m; mod_to_b[cm] = bi; end
            push!(buckets, (bi, copy(cur_m), cur_l, cur_d, Int[]))
            empty!(cur_m); cur_l = 0; cur_d = 0
        end
        push!(cur_m, m); cur_l += mo.n_lines; cur_d += length(mo.decl_ids)
    end
    if !isempty(cur_m)
        bi = length(buckets) + 1
        for cm in cur_m; mod_to_b[cm] = bi; end
        push!(buckets, (bi, copy(cur_m), cur_l, cur_d, Int[]))
    end
    for (_, bmods, _, _, bdeps) in buckets
        dset = Set{Int}()
        for m in bmods, dep in g.modules[m].imports_internal
            db = get(mod_to_b, dep, 0)
            (db > 0 && db != mod_to_b[m]) && push!(dset, db)
        end
        append!(bdeps, sort!(collect(dset)))
    end

    tot_lines = sum(g.modules[m].n_lines for m in ordered; init = 0)
    tot_decls = sum(length(g.modules[m].decl_ids) for m in ordered; init = 0)
    elapsed_ms = (time_ns() - t0) / 1e6

    io = IOBuffer()
    println(io, "# Battle Blueprint — ", title)
    println(io)
    println(io, "- **Scope:** `", length(ordered), "` modules · `", tot_lines, "` LOC · `", tot_decls, "` decls (`", length(buckets), "` buckets <= ", max_bucket_lines, "L, ", round(elapsed_ms; digits = 1), " ms)")
    println(io)
    println(io, "| Bucket | Modules | LOC | Decls | Deps | Rosetta Anchors |")
    println(io, "|---:|---|---:|---:|---|---|")
    for (bi, bmods, bl, bd, bdeps) in buckets
        dep_s = isempty(bdeps) ? "*(root)*" : join(["B$(d)" for d in bdeps], ", ")
        anchors = String[]
        for m in bmods
            for did in g.modules[m].decl_ids
                d = g.decls[did]
                e = get(rt.by_full, d.qual_name, get(rt.by_leaf, d.short_name, nothing))
                if e !== nothing && !isempty(e.name) && !(e.name in anchors)
                    push!(anchors, e.name)
                    length(anchors) >= 4 && break
                end
            end
            length(anchors) >= 4 && break
        end
        mp = length(bmods) <= 3 ? join(bmods, ", ") : "$(bmods[1]) .. $(bmods[end]) ($(length(bmods)) mods)"
        println(io, "| B", bi, " | `", mp, "` | ", bl, " | ", bd, " | ", dep_s, " | ", isempty(anchors) ? "—" : join(anchors, ", "), " |")
    end
    println(io)

    res_targets = Set{String}(_ce_resolve_mod(g, x) for x in targets if !isempty(strip(String(x))))
    to_render = buckets_only ? String[m for m in ordered if m in res_targets] : ordered
    for (mi, m) in enumerate(to_render)
        mo = g.modules[m]
        println(io, "### [", mi, "/", length(to_render), "] `", m, "` (`", mo.n_lines, "L`, ", length(mo.decl_ids), " decls)")
        full_p = joinpath(repo_dir, mo.file)
        for did in mo.decl_ids
            d = g.decls[did]
            d.kind === :instance && continue
            e = get(rt.by_full, d.qual_name, get(rt.by_leaf, d.short_name, nothing))
            rname = (e !== nothing && !isempty(e.name)) ? " → `$(e.name)`" : ""
            println(io, "- `L", d.line, "` **", d.kind, "** `", d.short_name, "`", rname, ": `", _ce_annotate(_ce_clean_sig(d.sig_text), rt.by_leaf), "`")
            if d.kind === :structure || d.kind === :class
                for fl in _ce_struct_fields(full_p, d.line)
                    println(io, "  - field: `", _ce_annotate(fl, rt.by_leaf), "`")
                end
            end
        end
        println(io)
    end

    return LeanConeBlueprintResult(
        String(take!(io)), length(ordered), length(t_cone), length(s_cone),
        tot_lines, tot_decls, length(buckets), elapsed_ms,
    )
end

const _AX_RE_ANSI = r"\e\[[0-9;]*[A-Za-z]"
const _AX_RE_DEPENDS = r"'([^'\r\n]+)'\s+depends\s+on\s+axioms:"
const _AX_RE_NONE = r"'([^'\r\n]+)'\s+does\s+not\s+depend\s+on\s+any\s+axioms\b"
const _AX_RE_ERR_PLAIN = r"^\s*error\s*:"
const _AX_RE_ERR_LOC = r"^\s*\S+:\d+:\d+:\s*error\b"

function _ax_parse_list(inner::AbstractString)::Vector{String}
    out = String[]
    for raw_tok in split(inner, ',')
        tok = String(strip(raw_tok))
        isempty(tok) || push!(out, tok)
    end
    return out
end

"""
    lean_verify_axioms_log(raw::AbstractString; allowed=DEFAULT_LEAN_ALLOWED_AXIOMS, require_theorems=String[]) -> LeanAxiomAuditResult

Multiline-safe verifier for Lean 4 `#print axioms` logs (both single-line and
wrapped multi-line `[...]` axiom lists, plus `does not depend on any axioms`).
Fails closed on compiler `error:` lines (plain, `file:line:col: error`, or
ANSI-colored), disallowed axioms (such as `sorryAx` or custom axioms),
unterminated axiom lists, missing `require_theorems`, or empty logs.
"""
function lean_verify_axioms_log(
    raw::AbstractString;
    allowed = DEFAULT_LEAN_ALLOWED_AXIOMS,
    require_theorems::AbstractVector{<:AbstractString} = String[],
)::LeanAxiomAuditResult
    t0 = time_ns()
    allow_set = allowed isa Set{String} ? allowed : Set{String}(String(a) for a in allowed)
    text = replace(String(raw), _AX_RE_ANSI => "")
    checked = Dict{String, Vector{String}}()
    bad_axioms = Tuple{String, String}[]

    # 0. Fail closed on compiler error lines anywhere in the log (plain or file:line:col)
    for raw_line in eachsplit(text, '\n')
        line_str = String(strip(raw_line))
        isempty(line_str) && continue
        if occursin(_AX_RE_ERR_PLAIN, line_str) || occursin(_AX_RE_ERR_LOC, line_str)
            push!(bad_axioms, ("<compiler_error>", line_str))
        end
    end

    # 1. Zero-axiom theorems (`'Thm' does not depend on any axioms`)
    for m in eachmatch(_AX_RE_NONE, text)
        thm = String(m.captures[1])
        checked[thm] = String[]
    end

    # 2. Single-line and wrapped multi-line `'Thm' depends on axioms: [...]`
    n = lastindex(text)
    for m in eachmatch(_AX_RE_DEPENDS, text)
        thm = String(m.captures[1])
        pos = nextind(text, m.offset + ncodeunits(m.match) - 1)
        while pos <= n && isspace(text[pos])
            pos = nextind(text, pos)
        end
        if pos > n || text[pos] != '['
            push!(bad_axioms, (thm, "<missing axiom list>"))
            checked[thm] = String[]
            continue
        end
        close_idx = findnext(']', text, nextind(text, pos))
        if close_idx === nothing
            push!(bad_axioms, (thm, "<unterminated axiom list>"))
            checked[thm] = String[]
            continue
        end
        inner = SubString(text, nextind(text, pos), prevind(text, close_idx))
        axs = _ax_parse_list(inner)
        checked[thm] = axs
        for ax in axs
            if !(ax in allow_set)
                push!(bad_axioms, (thm, ax))
            end
        end
    end

    missing = String[]
    for req in require_theorems
        r = String(strip(String(req)))
        isempty(r) && continue
        haskey(checked, r) || push!(missing, r)
    end

    passed = !isempty(checked) && isempty(bad_axioms) && isempty(missing)
    elapsed_ms = (time_ns() - t0) / 1e6
    return LeanAxiomAuditResult(passed, checked, bad_axioms, missing, elapsed_ms)
end
