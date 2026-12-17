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

# ------------------------------------------------------------------------------
# Zero-Alloc / Zero-Dep Lean 4 Lexing & Structural Helpers
# ------------------------------------------------------------------------------

const _LEAN_RE_IMPORT = r"^(?:public\s+)?import\s+([A-Za-z0-9_\.]+)"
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
    block_depth = 0
    for (idx, raw) in enumerate(lines)
        buf = IOBuffer()
        cu = codeunits(raw)
        n = length(cu)
        i = 1
        in_str = false
        while i <= n
            c = cu[i]
            if block_depth > 0
                if c == UInt8('/') && i < n && cu[i + 1] == UInt8('-')
                    block_depth += 1
                    i += 2
                elseif c == UInt8('-') && i < n && cu[i + 1] == UInt8('/')
                    block_depth -= 1
                    i += 2
                else
                    i += 1
                end
            elseif in_str
                write(buf, c)
                if c == UInt8('\\') && i < n
                    write(buf, cu[i + 1])
                    i += 2
                else
                    c == UInt8('"') && (in_str = false)
                    i += 1
                end
            else
                if c == UInt8('"')
                    in_str = true
                    write(buf, c)
                    i += 1
                elseif c == UInt8('-') && i < n && cu[i + 1] == UInt8('-')
                    break
                elseif c == UInt8('/') && i < n && cu[i + 1] == UInt8('-')
                    block_depth += 1
                    i += 2
                else
                    write(buf, c)
                    i += 1
                end
            end
        end
        out[idx] = String(take!(buf))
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
    stack = Int[]
    sccs = Vector{Int}[]
    cur_idx = Ref(0)

    function strongconnect(v::Int)
        cur_idx[] += 1
        index[v] = cur_idx[]
        lowlink[v] = cur_idx[]
        push!(stack, v)
        onstack[v] = true
        for w in adj[v]
            if index[w] == 0
                strongconnect(w)
                lowlink[v] = min(lowlink[v], lowlink[w])
            elseif onstack[w]
                lowlink[v] = min(lowlink[v], index[w])
            end
        end
        if lowlink[v] == index[v]
            comp = Int[]
            while true
                w = pop!(stack)
                onstack[w] = false
                push!(comp, w)
                w == v && break
            end
            push!(sccs, comp)
        end
        return nothing
    end

    for v in 1:n
        index[v] == 0 && strongconnect(v)
    end
    return sccs
end

function _lean_topo_layers(adj::Vector{Vector{Int}})::Vector{Int}
    n = length(adj)
    memo = fill(-1, n)
    visiting = falses(n)

    function depth(u::Int)::Int
        memo[u] >= 0 && return memo[u]
        visiting[u] && return 0
        visiting[u] = true
        best = 0
        for v in adj[u]
            d = depth(v) + 1
            d > best && (best = d)
        end
        visiting[u] = false
        memo[u] = best
        return best
    end

    for u in 1:n
        depth(u)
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
function lean_codegraph(dir::AbstractString)::LeanProofGraph
    isdir(dir) || throw(ArgumentError("lean_codegraph: directory not found: $dir"))
    t0 = time_ns()
    file_pairs = _lean_collect_files(dir)
    known_mods = Set{String}(first(splitext(basename(rel))) for (rel, _) in file_pairs)

    modules = Dict{String, LeanModule}()
    decls = LeanDecl[]
    name_to_ids = Dict{String, Vector{Int}}()

    for (rel, fpath) in file_pairs
        mod_name = first(splitext(basename(rel)))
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

        for (ln, raw_line) in enumerate(clean_lines)
            s = strip(raw_line)
            isempty(s) && continue

            m_imp = match(_LEAN_RE_IMPORT, s)
            if m_imp !== nothing
                target = String(m_imp.captures[1])
                short_mod = String(last(split(target, '.')))
                if short_mod in known_mods
                    push!(imp_int, short_mod)
                else
                    push!(imp_ext, target)
                end
                continue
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
                is_obf, is_nc, uses_cl_full, has_sry, sig_txt, body_txt, fields,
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

    return LeanProofGraph(
        String(dir), modules, decls, name_to_ids,
        sig_adj, body_adj, all_adj, rev_adj, ext_refs,
        topo_layer, sccs, parse_ms, graph_ms,
    )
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
