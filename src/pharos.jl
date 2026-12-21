module Pharos

using SHA
using Serialization

export CodeGraph, refresh!, definitions, callers, locate, references, grep_defs, digest, source_files,
       save_index, load_index, load_or_build, audit_structs, find_duplicates,
       fields, callgraph, impact, codegraph, format_impact, find_callers_across, dupes,
       selftest_security, oss_hygiene_scan, SniperPlan, sniper_tests, Reference, StructFieldInfo, DEFAULT_EXCLUDE,
       file_entry, absolute_files, unreferenced_exports,
       LeanDecl, LeanModule, LeanProofGraph, LeanCone, LeanSemanticPrediction, LeanStructuralTwin,
       LeanTrustHit, LeanTrustAuditResult,
       LeanPreflightFinding, LeanPreflightResult, LeanSeamViolation, LeanSeamAuditResult,
       LeanConeBlueprintResult, LeanAxiomAuditResult, DEFAULT_LEAN_ALLOWED_AXIOMS,
       lean_codegraph, lean_cone, lean_fingerprint, lean_decompile, lean_twins, lean_hubs, lean_trust_audit,
       lean_preflight, lean_seam_audit, lean_extract_cone, lean_verify_axioms_log,
       SymbolSlice, OutlineItem, SliceResult, outline, slice, bump_read_epoch!, read_epoch

const INDEX_CACHE_FORMAT = 5

const DEFAULT_EXCLUDE = String[".git", "depot", ".local"]

const SKIP_DIRS = Set([
    "vendor", "target", "node_modules", "__pycache__", "build", "dist", "_build", "venv",
    ".worktrees", "worktrees", "models", "checkpoints", "artifacts", ".palette", ".cache",
])
const GIT_SKIP_DIRS = Set([
    ".worktrees", "worktrees", "models", "checkpoints", "artifacts", ".palette", ".cache",
])
const SKIP_DIR_PREFIXES = ("sealed-pregate-", "hlx_evidence_package_")
const SKIP_DIR_REGEXES = (r"^r\d+_(?:run|autopsy|eval)(?:$|[-_])",)
const MAX_FILES = 50_000
const PY_TIMEOUT = 120
const _DOT = Symbol(".")

struct Definition
    name::String
    kind::Symbol
    line::Int
end

struct Call
    caller::String
    callee::String
    line::Int
end

"""
    Reference

Indexed symbol read, call reference, or struct/NamedTuple field access in a file:
- `enclosing::String`: enclosing function/struct/module name (empty at top level).
- `name::String`: field name (for `:field`), symbol name, or callee/macro name.
- `kind::Symbol`: `:field` (`.field` / `getproperty`), `:symbol` (identifier read), `:call`, or `:macro`.
- `line::Int`: 1-based line number in the file.
- `target::String`: receiver expression for `:field` accesses (e.g. `"x"`, `"a.b"`), else `""`.
"""
struct Reference
    enclosing::String
    name::String
    kind::Symbol
    line::Int
    target::String
end

"""
    StructFieldInfo

Extracted Julia struct field metadata for static hygiene auditing (`audit_structs`):
- `struct_name::String`: enclosing struct name.
- `field_name::String`: field identifier.
- `signature::String`: formatted field declaration (e.g. `"x"`, `"items::Vector{Any}"`).
- `line::Int`: 1-based line number of the field.
- `issue::Union{Nothing, Symbol}`: `:untyped`, `:any`, `:union_any`, `:abstract_container`, `:bare_abstract`, or `nothing`.
- `type_expr::String`: formatted type expression (empty when untyped).
- `type_symbols::Vector{String}`: non-Base type symbols referenced by the field annotation.
"""
struct StructFieldInfo
    struct_name::String
    field_name::String
    signature::String
    line::Int
    issue::Union{Nothing, Symbol}
    type_expr::String
    type_symbols::Vector{String}
end

"""
    FileEntry

Per-file parsed metadata stored in `CodeGraph.files[relpath]`:
- `path::String`: relative path from `CodeGraph.root` (using `/` separators).
- `language::Symbol`: `:julia`, `:python`, `:rust`, or `:wgsl`.
- `sha256::String`: hex SHA-256 of the indexed file bytes.
- `stamp::NTuple{4,Float64}`: `(mtime, size, inode, ctime)` used to skip unchanged files on `refresh!`.
- `approximate::Bool`: `false` for AST-parsed files (Julia, Python `ast`), `true` for line/regex scanners.
- `definitions::Vector{Definition}`: extracted modules, structs, abstract/primitive types, functions, macros, constants.
- `calls::Vector{Call}`: extracted call sites (`caller`, `callee`, `line`).
- `references::Vector{Reference}`: indexed field accesses (`.field`), symbol reads, and call/macro references.
- `includes::Vector{String}`: resolved `include(...)` paths (including constant-folded `joinpath(@__DIR__, ...)`).
- `imports::Vector{String}`: `using` / `import` / `use` module paths.
- `struct_fields::Vector{StructFieldInfo}`: extracted Julia struct field signatures and type-hygiene metadata.
- `error::Union{Nothing,String}`: parse/syntax error message if parsing failed partway, else `nothing`.
"""
struct FileEntry
    path::String
    language::Symbol
    sha256::String
    stamp::NTuple{4,Float64}
    approximate::Bool
    definitions::Vector{Definition}
    calls::Vector{Call}
    references::Vector{Reference}
    includes::Vector{String}
    imports::Vector{String}
    struct_fields::Vector{StructFieldInfo}
    error::Union{Nothing,String}
end

struct _RefPosting
    path::String
    ref::Reference
end

struct _PharosInvertedIndex
    defs_exact::Dict{String, Vector{Tuple{String, Definition}}}
    defs_lower::Dict{String, Vector{Tuple{String, Definition}}}
    calls_exact::Dict{String, Vector{Tuple{String, Call}}}
    refs_exact::Dict{String, Vector{_RefPosting}}
end

mutable struct CodeGraph
    root::String
    files::Dict{String,FileEntry}
    last::Dict{String,Any}
    dirs::Dict{String,Float64}
    git_head::String
    untracked::Set{String}
    fs_type::Symbol
    index::Union{Nothing, _PharosInvertedIndex}
end

CodeGraph(root::String, files::Dict{String,FileEntry}, last::Dict{String,Any}) =
    CodeGraph(root, files, last, Dict{String,Float64}(), "", Set{String}(), :unknown, nothing)

CodeGraph(root::String, files::Dict{String,FileEntry}, last::Dict{String,Any},
          dirs::Dict{String,Float64}, git_head::String, untracked::Set{String}, fs_type::Symbol) =
    CodeGraph(root, files, last, dirs, git_head, untracked, fs_type, nothing)

_language(path::AbstractString) =
    endswith(path, ".jl") ? :julia :
    endswith(path, ".py") ? :python :
    endswith(path, ".rs") ? :rust :
    endswith(path, ".wgsl") ? :wgsl :
    (endswith(path, ".c") || endswith(path, ".h") || endswith(path, ".cu") ||
     endswith(path, ".cuh") || endswith(path, ".hpp")) ? :c : nothing

function _normroot(root::AbstractString)::String
    r = rstrip(abspath(expanduser(String(root))), '/')
    return isempty(r) ? "/" : String(r)
end

@inline _rethrow_fatal(e) = (e isa InterruptException || e isa OutOfMemoryError) && rethrow(e)

function _validate_target(path::AbstractString)
    raw = strip(String(path))
    isempty(raw) && throw(ArgumentError(
        "Pharos: root path must not be empty. Usage: Pharos.codegraph(dir_or_file) — pass an existing directory or source file (.jl, .py, .rs, .wgsl, .c, .h, .cu, .cuh, .hpp)."
    ))
    abs_p = abspath(expanduser(raw))
    if !ispath(abs_p)
        throw(ArgumentError(
            "Pharos: path does not exist: $(raw) (resolved: $(abs_p)). Usage: Pharos.codegraph(dir_or_file) — pass an existing repository directory or source file (.jl, .py, .rs, .wgsl, .c, .h, .cu, .cuh, .hpp)."
        ))
    end
    if isfile(abs_p)
        _language(abs_p) === nothing && throw(ArgumentError(
            "Pharos: unsupported file extension for single-file indexing: $(abs_p) (supported: .jl, .py, .rs, .wgsl, .c, .h, .cu, .cuh, .hpp)."
        ))
        norm_file = replace(normpath(abs_p), '\\' => '/')
        return (
            root=_normroot(dirname(norm_file)),
            single_file=String(basename(norm_file)),
            is_single_file=true,
            abs_target=String(norm_file),
        )
    elseif isdir(abs_p)
        norm_dir = _normroot(abs_p)
        return (
            root=norm_dir,
            single_file=nothing,
            is_single_file=false,
            abs_target=norm_dir,
        )
    end
    throw(ArgumentError(
        "Pharos: path is neither a directory nor a regular file: $(abs_p). Usage: Pharos.codegraph(dir_or_file)."
    ))
end

# Fast pointer-wrapped SHA-256: avoids Julia SHA.jl scalar fallback on Base.CodeUnits{UInt8, String}.
# Memory safety: GC.@preserve keeps `s` alive; own=false ensures Julia never frees the pointer.
@inline function _sha256_hex(s::String)
    n = sizeof(s)
    n == 0 && return bytes2hex(sha256(UInt8[]))
    GC.@preserve s begin
        arr = unsafe_wrap(Array, pointer(s), n; own=false)
        return bytes2hex(sha256(arr))
    end
end
@inline _sha256_hex(s::AbstractString) = _sha256_hex(String(s))
@inline _sha256_hex(b::AbstractVector{UInt8}) = bytes2hex(sha256(b))

function _detect_fs_type(path::AbstractString)
    try
        target = abspath(path)
        best_mount = ""
        best_fs = :generic
        if isfile("/proc/mounts")
            for line in eachline("/proc/mounts")
                parts = split(line)
                length(parts) >= 3 || continue
                mountpoint = parts[2]
                fstype = parts[3]
                if (target == mountpoint || startswith(target, mountpoint * "/")) && length(mountpoint) > length(best_mount)
                    best_mount = mountpoint
                    best_fs = Symbol(fstype)
                end
            end
        end
        return best_fs
    catch
        return :generic
    end
end

mutable struct _GitStatMeta
    git_dir::String
    common_dir::String
    git_prefix::String
    index_stamp::NTuple{4, Float64}
    ignore_stamps::NTuple{3, NTuple{4, Float64}}
    clean_verified::Bool
    verified_at::Float64
end

const _GIT_STAT_CACHE = WeakKeyDict{CodeGraph, _GitStatMeta}()

@inline function _path_mtime_size(p::AbstractString)::NTuple{4, Float64}
    st = lstat(p)
    (isfile(st) || isdir(st)) ? (Float64(st.mtime), Float64(st.ctime), Float64(st.size), Float64(st.inode)) : (-1.0, -1.0, -1.0, -1.0)
end

function _resolve_git_dirs(root::AbstractString)
    isdir(root) || return nothing
    (!isempty(strip(get(ENV, "GIT_DIR", ""))) || !isempty(strip(get(ENV, "GIT_WORK_TREE", "")))) && return nothing
    real_root = _normroot(try realpath(root) catch e; _rethrow_fatal(e); abspath(root) end)
    d = real_root
    git_dir = ""
    common_dir = ""
    toplevel = ""
    while true
        dotgit = joinpath(d, ".git")
        if isdir(dotgit)
            git_dir = dotgit
            common_dir = dotgit
            toplevel = d
            break
        elseif isfile(dotgit)
            first_line = try
                open(io -> eof(io) ? "" : strip(readline(io)), dotgit)
            catch e
                _rethrow_fatal(e)
                ""
            end
            startswith(first_line, "gitdir:") || return nothing
            gd_raw = strip(first_line[8:end])
            isempty(gd_raw) && return nothing
            gd = isabspath(gd_raw) ? normpath(gd_raw) : normpath(joinpath(d, gd_raw))
            isdir(gd) || return nothing
            git_dir = gd
            cfile = joinpath(gd, "commondir")
            if isfile(cfile)
                cd_raw = strip(try read(cfile, String) catch; "" end)
                common_dir = isempty(cd_raw) ? gd : (isabspath(cd_raw) ? normpath(cd_raw) : normpath(joinpath(gd, cd_raw)))
            else
                common_dir = gd
            end
            toplevel = d
            break
        end
        p = dirname(d)
        p == d && return nothing
        d = p
    end
    pref = if real_root == toplevel
        ""
    else
        top_slash = toplevel == "/" ? "/" : toplevel * "/"
        startswith(real_root, top_slash) || return nothing
        rel = real_root[ncodeunits(top_slash)+1:end]
        isempty(rel) ? "" : rel * "/"
    end
    return (git_dir=git_dir, common_dir=common_dir, toplevel=toplevel, git_prefix=pref)
end

function _read_git_head_fast(root::AbstractString; git_info=_resolve_git_dirs(root))::Union{Nothing, String}
    git_info === nothing && return nothing
    head_file = joinpath(git_info.git_dir, "HEAD")
    isfile(head_file) || return nothing
    head_raw = strip(try read(head_file, String) catch; return nothing end)
    isempty(head_raw) && return ""
    if startswith(head_raw, "ref:")
        ref_rel = strip(head_raw[5:end])
        isempty(ref_rel) && return nothing
        for base in (git_info.git_dir, git_info.common_dir)
            rpath = joinpath(base, ref_rel)
            if isfile(rpath)
                val = strip(try read(rpath, String) catch; return nothing end)
                isempty(val) || return String(val)
            end
        end
        packed = joinpath(git_info.common_dir, "packed-refs")
        if isfile(packed)
            try
                for ln in eachline(packed)
                    s = strip(ln)
                    (isempty(s) || startswith(s, '#') || startswith(s, '^')) && continue
                    parts = split(s)
                    length(parts) >= 2 && parts[2] == ref_rel && return String(parts[1])
                end
            catch e
                _rethrow_fatal(e)
            end
        end
        return ""
    elseif length(head_raw) >= 40 && all(c -> (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'), head_raw)
        return String(head_raw)
    end
    return nothing
end

function _has_git_worktree(root::AbstractString)::Bool
    isdir(root) || return false
    real_root = _normroot(try realpath(root) catch e; _rethrow_fatal(e); abspath(root) end)
    env_wt = strip(get(ENV, "GIT_WORK_TREE", ""))
    if !isempty(env_wt)
        Sys.which("git") === nothing && return false
        wt = _normroot(try realpath(env_wt) catch e; _rethrow_fatal(e); abspath(env_wt) end)
        wt_pref = wt == "/" ? "/" : wt * "/"
        return real_root == wt || startswith(real_root, wt_pref)
    end
    if !isempty(get(ENV, "GIT_DIR", ""))
        Sys.which("git") === nothing && return false
        top = try
            strip(read(pipeline(`git -C $root rev-parse --show-toplevel`, stderr=devnull), String))
        catch e
            _rethrow_fatal(e)
            ""
        end
        isempty(top) && return false
        real_top = _normroot(try realpath(top) catch e; _rethrow_fatal(e); abspath(top) end)
        top_pref = real_top == "/" ? "/" : real_top * "/"
        return real_root == real_top || startswith(real_root, top_pref)
    end
    d = real_root
    while true
        ispath(joinpath(d, ".git")) && return (Sys.which("git") !== nothing)
        p = dirname(d)
        p == d && return false
        d = p
    end
end

function _git_head_cli(root::AbstractString)
    _has_git_worktree(root) || return ""
    try
        s = read(pipeline(`git -C $root rev-parse HEAD`, stderr=devnull), String)
        return String(strip(s))
    catch
        return ""
    end
end

function _git_head(root::AbstractString; git_info=nothing)
    info = git_info === nothing ? _resolve_git_dirs(root) : git_info
    if info !== nothing
        fast = _read_git_head_fast(root; git_info=info)
        fast === nothing || return fast
    end
    return _git_head_cli(root)
end

function _git_status_uall(root::AbstractString)
    _has_git_worktree(root) || return nothing
    try
        return read(pipeline(`git -C $root status --porcelain -uall -- . ':(top).gitignore' ':(top).git/info/exclude'`, stderr=devnull), String)
    catch
        return nothing
    end
end

function _git_prefix(root::AbstractString; git_info=nothing)
    info = git_info === nothing ? _resolve_git_dirs(root) : git_info
    info !== nothing && return info.git_prefix
    _has_git_worktree(root) || return ""
    try
        return String(strip(read(pipeline(`git -C $root rev-parse --show-prefix`, stderr=devnull), String)))
    catch
        return ""
    end
end

function _git_ignore_stamps(root::AbstractString, git_info)::NTuple{3, NTuple{4, Float64}}
    s1 = _path_mtime_size(joinpath(git_info.toplevel, ".gitignore"))
    s2 = _path_mtime_size(joinpath(root, ".pharosignore"))
    s3 = _path_mtime_size(joinpath(git_info.common_dir, "info", "exclude"))
    return (s1, s2, s3)
end

function _update_git_stat_meta!(g::CodeGraph, clean_verified::Bool; git_info=_resolve_git_dirs(g.root), verified_at::Float64=time())
    if git_info === nothing
        delete!(_GIT_STAT_CACHE, g)
        return nothing
    end
    idx_stamp = _path_mtime_size(joinpath(git_info.git_dir, "index"))
    ig_stamps = _git_ignore_stamps(g.root, git_info)
    meta = _GitStatMeta(git_info.git_dir, git_info.common_dir, git_info.git_prefix, idx_stamp, ig_stamps, clean_verified, verified_at)
    _GIT_STAT_CACHE[g] = meta
    return meta
end

function _stat_clean_check_flagged(g::CodeGraph, meta::Union{Nothing, _GitStatMeta}, t0::Float64; git_info)::Tuple{Bool, Vector{String}}
    racy_cutoff = t0 - 0.02
    clean_ok = meta !== nothing && meta.clean_verified && isempty(g.untracked) &&
               length(g.files) <= 2_000 && !haskey(g.dirs, "__overflow__")
    if clean_ok
        idx_stamp = _path_mtime_size(joinpath(meta.git_dir, "index"))
        clean_ok = (idx_stamp[1] >= 0.0 && idx_stamp == meta.index_stamp &&
                    idx_stamp[1] < racy_cutoff && idx_stamp[2] < racy_cutoff)
    end
    if clean_ok
        ig_now = _git_ignore_stamps(g.root, git_info)
        clean_ok = (ig_now == meta.ignore_stamps) &&
                   !any(s -> s[1] >= 0.0 && (s[1] >= racy_cutoff || s[2] >= racy_cutoff), ig_now)
    end
    if clean_ok
        for (rel_d, old_mtime) in g.dirs
            abs_d = isempty(rel_d) ? g.root : joinpath(g.root, rel_d)
            st_d = lstat(abs_d)
            if !isdir(st_d) || Float64(st_d.mtime) != old_mtime || Float64(st_d.mtime) >= racy_cutoff
                clean_ok = false
                break
            end
        end
    end

    flagged = String[]
    if length(g.files) <= 2_000
        verified_at = meta === nothing ? -Inf : meta.verified_at
        for (rel, fe) in g.files
            if fe.error !== nothing
                push!(flagged, rel)
                continue
            end
            st_f = lstat(joinpath(g.root, rel))
            if !isfile(st_f)
                push!(flagged, rel)
                continue
            end
            stamp = (Float64(st_f.mtime), Float64(st_f.size), Float64(st_f.inode), Float64(st_f.ctime))
            c = stamp[4]
            if !(stamp == fe.stamp && stamp[1] < racy_cutoff && c < racy_cutoff && (meta === nothing || c < verified_at))
                push!(flagged, rel)
            end
        end
    elseif !clean_ok
        return (false, flagged)
    end
    return (clean_ok && isempty(flagged), flagged)
end

function _stat_clean_check(g::CodeGraph, meta::_GitStatMeta, t0::Float64; git_info)::Bool
    return _stat_clean_check_flagged(g, meta, t0; git_info=git_info)[1]
end

function _git_untracked_files(root::AbstractString)
    _has_git_worktree(root) || return nothing
    try
        out = read(pipeline(`git -C $root ls-files -z --others --exclude-standard`, stderr=devnull), String)
        return Set{String}(String(p) for p in eachsplit(out, '\0'; keepempty=false) if _language(p) !== nothing)
    catch
        return nothing
    end
end

function _rel_from_git_status(raw::AbstractString, git_prefix::String)
    s = String(strip(raw))
    if length(s) >= 2 && s[1] == '"' && s[end] == '"'
        s = String(chop(s; head=1, tail=1))
    end
    isempty(git_prefix) && return s
    startswith(s, git_prefix) || return nothing
    return s[ncodeunits(git_prefix)+1:end]
end

function _record_dirs(root::AbstractString, rel_files; max_dirs::Int=256, include_subdirs::Bool=true)
    dirs = Dict{String,Float64}()
    st_root = lstat(root)
    isdir(st_root) && (dirs[""] = Float64(st_root.mtime))
    for f in rel_files
        d = dirname(f)
        while !haskey(dirs, d)
            abs_d = isempty(d) ? root : joinpath(root, d)
            st = lstat(abs_d)
            (isfile(st) || isdir(st)) && (dirs[d] = Float64(st.mtime))
            isempty(d) && break
            d = dirname(d)
        end
    end
    include_subdirs || return dirs
    # Also monitor non-skipped subdirectories (so a new file added to a previously
    # empty directory invalidates the stat-clean cache without requiring git status).
    queue = String[""]
    while !isempty(queue)
        length(dirs) > max_dirs && (dirs["__overflow__"] = 1.0; break)
        rel_d = popfirst!(queue)
        abs_d = isempty(rel_d) ? root : joinpath(root, rel_d)
        entries = try readdir(abs_d) catch; continue end
        for name in entries
            (_is_skipped_dirname(name) || startswith(name, ".")) && continue
            sub = isempty(rel_d) ? name : rel_d * "/" * name
            abs_sub = joinpath(abs_d, name)
            st = lstat(abs_sub)
            isdir(st) || continue
            if !haskey(dirs, sub)
                dirs[sub] = Float64(st.mtime)
                length(dirs) > max_dirs && break
            end
            push!(queue, sub)
        end
    end
    return dirs
end

@inline function _is_git_skipped_dirname(name::AbstractString)::Bool
    name in GIT_SKIP_DIRS && return true
    for pref in SKIP_DIR_PREFIXES
        startswith(name, pref) && return true
    end
    for re in SKIP_DIR_REGEXES
        occursin(re, name) && return true
    end
    return false
end

@inline function _is_skipped_dirname(name::AbstractString)::Bool
    (startswith(name, ".") || name in SKIP_DIRS) && return true
    return _is_git_skipped_dirname(name)
end

function _glob_to_regex(pat::AbstractString)::Regex
    buf = IOBuffer()
    write(buf, "^")
    for c in pat
        if c == '*'
            write(buf, "[^/]*")
        elseif c == '?'
            write(buf, "[^/]")
        elseif c in ('.', '+', '(', ')', '[', ']', '{', '}', '^', '$', '|', '\\')
            write(buf, '\\', c)
        else
            write(buf, c)
        end
    end
    write(buf, "\$")
    return Regex(String(take!(buf)))
end

function _load_pharosignore(root::AbstractString)::Vector{Tuple{Bool, Regex}}
    p = joinpath(String(root), ".pharosignore")
    isfile(p) || return Tuple{Bool, Regex}[]
    rules = Tuple{Bool, Regex}[]
    for raw in try readlines(p) catch; String[] end
        line = strip(raw)
        (isempty(line) || startswith(line, "#")) && continue
        dir_only = endswith(line, "/")
        pat = rstrip(lstrip(line, '/'), '/')
        isempty(pat) && continue
        has_slash = occursin('/', pat)
        re = _glob_to_regex(pat)
        push!(rules, (has_slash || dir_only, re))
    end
    return rules
end

function _matches_ignore(rel::AbstractString, is_dir::Bool, rules::Vector{Tuple{Bool, Regex}}; git_mode::Bool=false)::Bool
    norm = replace(String(rel), '\\' => '/')
    parts = split(norm, '/'; keepempty=false)
    for (i, seg) in enumerate(parts)
        is_seg_dir = is_dir || i < length(parts)
        if is_seg_dir
            skip = git_mode ? _is_git_skipped_dirname(seg) : _is_skipped_dirname(seg)
            skip && return true
        end
    end
    isempty(rules) && return false
    for (path_or_dir, re) in rules
        occursin(re, norm) && return true
        for seg in parts
            occursin(re, seg) && return true
        end
        if path_or_dir
            acc = ""
            for (i, seg) in enumerate(parts)
                acc = i == 1 ? seg : acc * "/" * seg
                occursin(re, acc) && return true
            end
        end
    end
    return false
end

function _normalize_exclude(exclude)::Vector{String}
    exclude === nothing && return copy(DEFAULT_EXCLUDE)
    out = String[]
    for raw in exclude
        s = replace(strip(String(raw)), '\\' => '/')
        s = rstrip(lstrip(s, '/'), '/')
        while startswith(s, "./")
            s = s[3:end]
        end
        isempty(s) && continue
        push!(out, s)
    end
    return sort!(unique!(out))
end

const _NORM_DEFAULT_EXCLUDE = _normalize_exclude(DEFAULT_EXCLUDE)

function _compile_exclude_rules(excludes::AbstractVector{<:AbstractString})::Vector{Tuple{Bool, Regex}}
    rules = Tuple{Bool, Regex}[]
    for raw in excludes
        pat = rstrip(lstrip(replace(strip(String(raw)), '\\' => '/'), '/'), '/')
        isempty(pat) && continue
        has_slash = occursin('/', pat)
        push!(rules, (has_slash, _glob_to_regex(pat)))
    end
    return rules
end

function _matches_exclude(rel::AbstractString, rules::Vector{Tuple{Bool, Regex}})::Bool
    isempty(rules) && return false
    norm = _norm_relpath(rel)
    isempty(norm) && return false
    parts = split(norm, '/'; keepempty=false)
    for (has_slash, re) in rules
        occursin(re, norm) && return true
        for seg in parts
            occursin(re, seg) && return true
        end
        if has_slash
            acc = ""
            for (i, seg) in enumerate(parts)
                acc = i == 1 ? seg : acc * "/" * seg
                occursin(re, acc) && return true
            end
        end
    end
    return false
end

function _clean_relpath_under_root(root::AbstractString, p::AbstractString)::Union{Nothing, String}
    raw = replace(strip(String(p)), '\\' => '/')
    isempty(raw) && return nothing
    nr = _normroot(root)
    prefix = nr == "/" ? "/" : nr * "/"
    if startswith(raw, "/")
        abs_p = replace(normpath(abspath(raw)), '\\' => '/')
        if startswith(abs_p, prefix)
            rel = _norm_relpath(abs_p[ncodeunits(prefix)+1:end])
            return isempty(rel) ? nothing : rel
        end
        real_r = _normroot(try realpath(nr) catch e; _rethrow_fatal(e); nr end)
        real_p = replace(normpath(try realpath(raw) catch e; _rethrow_fatal(e); abs_p end), '\\' => '/')
        real_pref = real_r == "/" ? "/" : real_r * "/"
        if startswith(real_p, real_pref)
            rel = _norm_relpath(real_p[ncodeunits(real_pref)+1:end])
            return isempty(rel) ? nothing : rel
        end
        return nothing
    end
    stack = String[]
    escaped = false
    for seg in split(raw, '/'; keepempty=false)
        (seg == "." || isempty(seg)) && continue
        if seg == ".."
            if isempty(stack)
                escaped = true
                break
            else
                pop!(stack)
            end
        else
            push!(stack, String(seg))
        end
    end
    if !escaped
        isempty(stack) && return nothing
        return join(stack, '/')
    end
    abs_cand = replace(normpath(abspath(joinpath(nr, raw))), '\\' => '/')
    if startswith(abs_cand, prefix)
        rel = _norm_relpath(abs_cand[ncodeunits(prefix)+1:end])
        return isempty(rel) ? nothing : rel
    end
    real_r = _normroot(try realpath(nr) catch e; _rethrow_fatal(e); nr end)
    real_p = replace(normpath(try realpath(joinpath(nr, raw)) catch e; _rethrow_fatal(e); abs_cand end), '\\' => '/')
    real_pref = real_r == "/" ? "/" : real_r * "/"
    if startswith(real_p, real_pref)
        rel = _norm_relpath(real_p[ncodeunits(real_pref)+1:end])
        return isempty(rel) ? nothing : rel
    end
    return nothing
end

"""
Relative paths of .jl, .py, .rs and .wgsl files under root, sorted: the files git
tracks or would track when root is in a work tree, else a walk that skips
hidden, archive/worktree, `.pharosignore`, `exclude`, and build directories. Symlinks are not followed.
"""
function source_files(root::AbstractString; exclude::AbstractVector{<:AbstractString}=DEFAULT_EXCLUDE)
    spec = _validate_target(root)
    if spec.is_single_file
        return String[spec.single_file]
    end
    r = spec.root
    ignore_rules = _load_pharosignore(r)
    ex_rules = _compile_exclude_rules(_normalize_exclude(exclude))
    listed = try
        !_has_git_worktree(r) ? nothing :
            read(pipeline(`git -C $r ls-files -z --cached --others --exclude-standard`, stderr=devnull), String)
    catch e
        _rethrow_fatal(e)
        nothing
    end
    if listed === nothing
        return sort!(_walk!(String[], r, "", ignore_rules, ex_rules))
    end
    out = String[]
    for raw_p in eachsplit(listed, '\0'; keepempty=false)
        p = _clean_relpath_under_root(r, raw_p)
        p === nothing && continue
        _language(p) === nothing && continue
        (_matches_ignore(p, false, ignore_rules; git_mode=true) || _matches_exclude(p, ex_rules)) && continue
        push!(out, p)
    end
    return sort!(unique!(out))[1:min(end, MAX_FILES)]
end

function _walk!(out::Vector{String}, dir::String, rel::String,
                ignore_rules::Vector{Tuple{Bool, Regex}},
                ex_rules::Vector{Tuple{Bool, Regex}}=Tuple{Bool, Regex}[])
    entries = try
        readdir(dir)
    catch e
        _rethrow_fatal(e)
        return out
    end
    for name in sort!(entries)
        length(out) >= MAX_FILES && break
        full = joinpath(dir, name)
        sub = isempty(rel) ? name : rel * "/" * name
        islink(full) && continue
        if isdir(full)
            (_is_skipped_dirname(name) || _matches_ignore(sub, true, ignore_rules) || _matches_exclude(sub, ex_rules)) && continue
            _walk!(out, full, sub, ignore_rules, ex_rules)
        elseif isfile(full) && _language(name) !== nothing
            (_matches_ignore(sub, false, ignore_rules) || _matches_exclude(sub, ex_rules)) && continue
            push!(out, sub)
        end
    end
    return out
end

_restamp(e::FileEntry, s::NTuple{4,Float64}) =
    FileEntry(e.path, e.language, e.sha256, s, e.approximate, e.definitions, e.calls, e.references, e.includes, e.imports, e.struct_fields, e.error)

"Build a graph over the source files under root (or a single file path, or explicit relative `files`)."
function CodeGraph(
    root::AbstractString;
    files=nothing,
    exclude::AbstractVector{<:AbstractString}=DEFAULT_EXCLUDE,
    use_cache::Bool=false,
    cache_path::Union{Nothing, AbstractString}=nothing,
)
    spec = _validate_target(root)
    if use_cache
        return load_or_build(root; cache_path=cache_path, save=true, files=files, exclude=exclude)
    end
    norm_ex = _normalize_exclude(exclude)
    eff_files = if files !== nothing
        out_f = String[]
        for f in files
            nf = _clean_relpath_under_root(spec.root, String(f))
            nf === nothing && throw(ArgumentError("Pharos: file path escapes root $(spec.root): $(f)"))
            push!(out_f, nf)
        end
        sort!(unique!(out_f))
    elseif spec.is_single_file
        String[spec.single_file]
    else
        nothing
    end
    g = CodeGraph(spec.root, Dict{String,FileEntry}(), Dict{String,Any}(), Dict{String,Float64}(), "", Set{String}(), _detect_fs_type(spec.root))
    g.last["exclude"] = norm_ex
    spec.is_single_file && (g.last["single_file"] = spec.single_file)
    g.last["scope"] = spec.is_single_file ? ("file:" * spec.single_file) : (eff_files === nothing ? "dir" : "explicit")
    return refresh!(g; files=eff_files, exclude=norm_ex)
end

const _LAST_GRAPH = Ref{Union{Nothing, CodeGraph}}(nothing)
const _REFRESH_LINT_HOOK = Ref{Union{Nothing, Function}}(nothing)

function _run_refresh_lint_hook!(g::CodeGraph)
    hook = _REFRESH_LINT_HOOK[]
    hook === nothing && return nothing
    reparsed = get(g.last, "reparsed_paths", String[])
    isempty(reparsed) && return nothing
    jl_paths = String[]
    for rel in reparsed
        endswith(rel, ".jl") || continue
        ap = joinpath(g.root, rel)
        isfile(ap) && push!(jl_paths, ap)
    end
    isempty(jl_paths) && return nothing
    t0 = time_ns()
    try
        summary = Base.invokelatest(hook, jl_paths; target=g.root)
        elapsed_ms = round((time_ns() - t0) / 1.0e6; digits=3)
        if summary !== nothing
            g.last["neurallsp"] = merge(summary, (elapsed_ms = elapsed_ms,))
        end
    catch err
        (err isa InterruptException || err isa OutOfMemoryError) && rethrow()
        g.last["neurallsp"] = (
            ok = true,
            error_count = 0,
            warning_count = 0,
            hint_count = 0,
            files = jl_paths,
            diagnostics = NamedTuple[],
            terminal = "",
            report = nothing,
            elapsed_ms = round((time_ns() - t0) / 1.0e6; digits=3),
            hook_error = sprint(showerror, err),
        )
    end
    return get(g.last, "neurallsp", nothing)
end

"Re-scan changed files. Unchanged stamps are skipped, touched files are re-hashed, and only changed bytes are parsed."
function _parse_non_python_entry(
    lang::Symbol,
    rel::String,
    text::String,
    h::String,
    stamp::NTuple{4,Float64},
)::FileEntry
    lang === :julia && return _julia_entry(rel, text, h, stamp)
    lang === :rust && return _rust_entry(rel, text, h, stamp)
    lang === :c && return _c_entry(rel, text, h, stamp)
    return _wgsl_entry(rel, text, h, stamp)
end

function refresh!(g::CodeGraph; files=nothing, full::Bool=false, exclude=nothing)
    _LAST_GRAPH[] = g
    _refresh!(g; files, full, exclude)
    _run_refresh_lint_hook!(g)
    return g
end

"Refresh the active or last CodeGraph (or build one for the active workspace root)."
function refresh!(; files=nothing, full::Bool=false, exclude=nothing)
    m = @__MODULE__
    p = parentmodule(m)
    if p !== m && isdefined(p, :refresh_active_codegraph!)
        return p.refresh_active_codegraph!(; files, full)
    end
    g = _LAST_GRAPH[]
    if g === nothing
        return CodeGraph(_default_summary_root(); files, exclude=(exclude === nothing ? DEFAULT_EXCLUDE : exclude))
    end
    return refresh!(g; files, full, exclude)
end

function _record_refresh_meta!(last::Dict{String,Any}, eff_ex::Vector{String}, single_file::String, scope::String, explicit_files)
    last["exclude"] = eff_ex
    isempty(single_file) || (last["single_file"] = single_file)
    last["scope"] = scope
    explicit_files !== nothing && (last["explicit_files"] = explicit_files)
    return last
end

function _refresh!(g::CodeGraph; files=nothing, full::Bool=false, exclude=nothing)
    t0 = time()
    prev_ex_raw = get(g.last, "exclude", DEFAULT_EXCLUDE)
    prev_ex = _normalize_exclude(prev_ex_raw isa AbstractVector ? prev_ex_raw : DEFAULT_EXCLUDE)
    eff_ex = exclude === nothing ? prev_ex : _normalize_exclude(exclude)
    ex_rules = _compile_exclude_rules(eff_ex)
    single_file = string(get(g.last, "single_file", ""))
    eff_files = if files !== nothing
        out_f = String[]
        for f in files
            nf = _clean_relpath_under_root(g.root, String(f))
            nf === nothing && throw(ArgumentError("Pharos: file path escapes root $(g.root): $(f)"))
            push!(out_f, nf)
        end
        sort!(unique!(out_f))
    elseif !isempty(single_file)
        String[single_file]
    else
        nothing
    end
    scope_str = !isempty(single_file) ? ("file:" * single_file) : (eff_files !== nothing ? "explicit" : "dir")

    # -------------------------------------------------------------
    # Incremental Fast-Path (when no explicit files list & exclude unchanged)
    # -------------------------------------------------------------
    git_forks = 0
    if eff_files === nothing && !full && !isempty(g.files) && prev_ex == eff_ex
        git_info = _resolve_git_dirs(g.root)
        head = _git_head(g.root; git_info=git_info)
        if !isempty(head) && head == g.git_head
            meta = get(_GIT_STAT_CACHE, g, nothing)
            clean_ok, stat_flagged = git_info !== nothing ?
                _stat_clean_check_flagged(g, meta, t0; git_info=git_info) : (false, String[])
            if meta !== nothing && clean_ok
                g.last = Dict{String,Any}(
                    "checked" => length(g.files), "hashed" => 0, "reparsed" => 0,
                    "reparsed_paths" => String[], "removed" => 0, "seconds" => time() - t0,
                    "files" => length(g.files), "strategy" => :git_clean, "git_forks" => 0)
                _record_refresh_meta!(g.last, eff_ex, single_file, scope_str, nothing)
                return g
            end
            status_out = _git_status_uall(g.root)
            git_forks += 1
            if status_out !== nothing
                raw_lines = split(status_out, '\n'; keepempty=false)
                status_lines = [l for l in raw_lines if length(l) >= 4 &&
                    !let rp = strip(l[3:end]); startswith(rp, ".palette/") || rp == ".palette" end]
                failed_paths = String[rel for (rel, fe) in g.files if fe.error !== nothing]
                must_reparse = isempty(stat_flagged) ? failed_paths :
                    (isempty(failed_paths) ? stat_flagged : unique!(vcat(failed_paths, stat_flagged)))
                if isempty(status_lines) && isempty(g.untracked) && isempty(must_reparse)
                    # Repository is 100% clean and error-free! Record stat stamps so subsequent refreshes run in 0 forks.
                    _update_git_stat_meta!(g, true; git_info=git_info, verified_at=t0)
                    g.last = Dict{String,Any}(
                        "checked" => length(g.files), "hashed" => 0, "reparsed" => 0,
                        "reparsed_paths" => String[], "removed" => 0, "seconds" => time() - t0,
                        "files" => length(g.files), "strategy" => :git_clean, "git_forks" => git_forks)
                    _record_refresh_meta!(g.last, eff_ex, single_file, scope_str, nothing)
                    return g
                end

                # Check if .gitignore, .pharosignore, or exclude rules changed
                ignore_changed = any(l -> occursin(".gitignore", l) || occursin(".git/info/exclude", l) || occursin(".pharosignore", l), status_lines)
                if !ignore_changed
                    ignore_rules = _load_pharosignore(g.root)
                    git_prefix = _git_prefix(g.root; git_info=git_info)
                    current_untracked = Set{String}()
                    dirty_paths = String[]
                    removed_paths = String[]
                    @inline function _keep_git_rel(raw_p)
                        raw_p === nothing && return nothing
                        np = _clean_relpath_under_root(g.root, raw_p)
                        np === nothing && return nothing
                        _language(np) === nothing && return nothing
                        (_matches_ignore(np, false, ignore_rules; git_mode=true) || _matches_exclude(np, ex_rules)) && return nothing
                        return np
                    end
                    for line in status_lines
                        code = line[1:2]
                        raw_part = strip(line[3:end])
                        if startswith(code, "??")
                            np = _keep_git_rel(_rel_from_git_status(raw_part, git_prefix))
                            if np !== nothing
                                push!(current_untracked, np)
                                push!(dirty_paths, np)
                            end
                        elseif startswith(code, "R") && occursin(" -> ", raw_part)
                            parts = split(raw_part, " -> ")
                            old_p = _rel_from_git_status(parts[1], git_prefix)
                            if old_p !== nothing
                                old_clean = _clean_relpath_under_root(g.root, old_p)
                                old_clean !== nothing && _language(old_clean) !== nothing && push!(removed_paths, old_clean)
                            end
                            new_np = _keep_git_rel(_rel_from_git_status(parts[2], git_prefix))
                            new_np !== nothing && push!(dirty_paths, new_np)
                        elseif occursin('D', code)
                            old_p = _rel_from_git_status(raw_part, git_prefix)
                            if old_p !== nothing
                                old_clean = _clean_relpath_under_root(g.root, old_p)
                                old_clean !== nothing && _language(old_clean) !== nothing && push!(removed_paths, old_clean)
                            end
                        else
                            np = _keep_git_rel(_rel_from_git_status(raw_part, git_prefix))
                            np !== nothing && push!(dirty_paths, np)
                        end
                    end

                    # Check for untracked files previously indexed that were deleted
                    for old_u in g.untracked
                        if !(old_u in current_untracked)
                            push!(removed_paths, old_u)
                        end
                    end
                    g.untracked = current_untracked

                    # Always reparse previously failed or stat-flagged entries (even if git status missed same-second ctime)
                    removed_set = isempty(removed_paths) ? nothing : Set{String}(removed_paths)
                    for fp in must_reparse
                        (removed_set === nothing || !(fp in removed_set)) && push!(dirty_paths, fp)
                    end

                    if isempty(dirty_paths) && isempty(removed_paths)
                        # Modified files exist, but none are source files!
                        _update_git_stat_meta!(g, false; git_info=git_info, verified_at=t0)
                        g.last = Dict{String,Any}(
                            "checked" => length(g.files), "hashed" => 0, "reparsed" => 0,
                            "reparsed_paths" => String[], "removed" => 0, "seconds" => time() - t0,
                            "files" => length(g.files), "strategy" => :git_non_source, "git_forks" => git_forks)
                        _record_refresh_meta!(g.last, eff_ex, single_file, scope_str, nothing)
                        return g
                    end

                    idx = g.index
                    idx_old_entries = idx !== nothing ? FileEntry[] : nothing
                    idx_new_entries = idx !== nothing ? FileEntry[] : nothing

                    # Apply removals
                    removed_count = 0
                    for rp in removed_paths
                        if haskey(g.files, rp)
                            idx_old_entries !== nothing && push!(idx_old_entries, g.files[rp])
                            delete!(g.files, rp)
                            removed_count += 1
                        end
                    end

                    # Reparse dirty paths
                    reparsed_paths = String[]
                    py_pending = Tuple{String,String,String,NTuple{4,Float64},String}[]
                    hashed_count = 0

                    for rel in unique(dirty_paths)
                        lang = _language(rel)
                        lang === nothing && continue
                        abs = joinpath(g.root, rel)
                        st = lstat(abs)
                        isfile(st) || continue
                        stamp = (Float64(st.mtime), Float64(st.size), Float64(st.inode), Float64(st.ctime))
                        text = try read(abs, String) catch e; _rethrow_fatal(e); continue end
                        hashed_count += 1
                        h = _sha256_hex(text)

                        e = get(g.files, rel, nothing)
                        if e !== nothing && e.error === nothing && e.sha256 == h
                            g.files[rel] = _restamp(e, stamp)
                            continue
                        end
                        idx_old_entries !== nothing && e !== nothing && push!(idx_old_entries, e)
                        push!(reparsed_paths, rel)
                        if lang === :python
                            push!(py_pending, (rel, abs, h, stamp, text))
                        else
                            ne = _parse_non_python_entry(lang, rel, text, h, stamp)
                            g.files[rel] = ne
                            idx_new_entries !== nothing && push!(idx_new_entries, ne)
                        end
                    end

                    if !isempty(py_pending)
                        filter!(p -> !occursin('\n', p[2]), py_pending)
                        res = _python_extract([p[2] for p in py_pending])
                        for (i, (rel, abs, h, stamp, text)) in enumerate(py_pending)
                            ne = res === nothing ? _python_regex_entry(rel, text, h, stamp) : _python_entry(rel, res[i], h, stamp)
                            g.files[rel] = ne
                            idx_new_entries !== nothing && push!(idx_new_entries, ne)
                        end
                    end

                    if idx !== nothing && (!isempty(idx_old_entries) || !isempty(idx_new_entries))
                        _patch_inverted_index!(idx, idx_old_entries, idx_new_entries)
                    end
                    _update_git_stat_meta!(g, false; git_info=git_info, verified_at=t0)
                    g.last = Dict{String,Any}(
                        "checked" => length(g.files), "hashed" => hashed_count, "reparsed" => length(reparsed_paths),
                        "reparsed_paths" => reparsed_paths, "removed" => removed_count, "seconds" => time() - t0,
                        "files" => length(g.files), "strategy" => :git_incremental, "git_forks" => git_forks)
                    _record_refresh_meta!(g.last, eff_ex, single_file, scope_str, nothing)
                    return g
                end
            end
        end
    end

    # -------------------------------------------------------------
    # Full Refresh / Trusted Fallback Path
    # -------------------------------------------------------------
    rels = eff_files === nothing ? source_files(g.root; exclude=eff_ex) : eff_files
    old = g.files
    new = Dict{String,FileEntry}()
    checked = 0
    hashed = 0
    reparsed = String[]
    pending = Tuple{String,String,String,NTuple{4,Float64},String}[]
    for rel in rels
        lang = _language(rel)
        lang === nothing && continue
        abs = joinpath(g.root, rel)
        st = lstat(abs)
        isfile(st) || continue
        stamp = (Float64(st.mtime), Float64(st.size), Float64(st.inode), Float64(st.ctime))
        e = get(old, rel, nothing)
        if e !== nothing && e.error === nothing && e.stamp == stamp
            new[rel] = e
            checked += 1
            continue
        end
        text = try
            read(abs, String)
        catch e
            _rethrow_fatal(e)
            continue
        end
        hashed += 1
        h = _sha256_hex(text)
        if e !== nothing && e.error === nothing && e.sha256 == h
            new[rel] = _restamp(e, stamp)
            continue
        end
        push!(reparsed, rel)
        if lang === :python
            push!(pending, (rel, abs, h, stamp, text))
        else
            new[rel] = _parse_non_python_entry(lang, rel, text, h, stamp)
        end
    end
    if !isempty(pending)
        filter!(p -> !occursin('\n', p[2]), pending)
        res = _python_extract([p[2] for p in pending])
        for (i, (rel, abs, h, stamp, text)) in enumerate(pending)
            new[rel] = res === nothing ? _python_regex_entry(rel, text, h, stamp) : _python_entry(rel, res[i], h, stamp)
        end
    end
    removed = count(k -> !haskey(new, k), keys(old))
    graph_changed = eff_files !== nothing || full || removed > 0 || !isempty(reparsed) || length(new) != length(old) || prev_ex != eff_ex
    if g.index !== nothing && graph_changed
        if !full && eff_files === nothing && prev_ex == eff_ex
            old_entries = FileEntry[]
            new_entries = FileEntry[]
            rep_set = Set{String}(reparsed)
            for (k, oe) in old
                (!haskey(new, k) || k in rep_set) && push!(old_entries, oe)
            end
            for (k, ne) in new
                (!haskey(old, k) || k in rep_set) && push!(new_entries, ne)
            end
            _patch_inverted_index!(g.index, old_entries, new_entries)
        else
            g.index = nothing
        end
    end
    g.files = new
    git_info = isempty(single_file) ? _resolve_git_dirs(g.root) : nothing
    g.git_head = isempty(single_file) ? _git_head(g.root; git_info=git_info) : ""
    g.dirs = _record_dirs(g.root, keys(new); include_subdirs=isempty(single_file))
    if isempty(single_file) && !isempty(g.git_head)
        status_out = _git_status_uall(g.root)
        if status_out !== nothing
            git_forks += 1
            raw_lines = split(status_out, '\n'; keepempty=false)
            status_lines = [l for l in raw_lines if length(l) >= 4 &&
                !let rp = strip(l[3:end]); startswith(rp, ".palette/") || rp == ".palette" end]
            ignore_rules = _load_pharosignore(g.root)
            git_prefix = _git_prefix(g.root; git_info=git_info)
            current_untracked = Set{String}()
            for line in status_lines
                startswith(line[1:2], "??") || continue
                raw_p = _rel_from_git_status(strip(line[3:end]), git_prefix)
                raw_p === nothing && continue
                np = _clean_relpath_under_root(g.root, raw_p)
                np === nothing && continue
                _language(np) === nothing && continue
                (_matches_ignore(np, false, ignore_rules; git_mode=true) || _matches_exclude(np, ex_rules)) && continue
                push!(current_untracked, np)
            end
            g.untracked = current_untracked
            has_errors = any(fe -> fe.error !== nothing, values(new))
            _update_git_stat_meta!(g, isempty(status_lines) && isempty(current_untracked) && !has_errors; git_info=git_info, verified_at=t0)
        else
            untracked = _git_untracked_files(g.root)
            g.untracked = untracked === nothing ? Set{String}() : untracked
            delete!(_GIT_STAT_CACHE, g)
        end
    else
        untracked = isempty(single_file) ? _git_untracked_files(g.root) : nothing
        g.untracked = untracked === nothing ? Set{String}() : untracked
        delete!(_GIT_STAT_CACHE, g)
    end
    g.last = Dict{String,Any}(
        "checked" => checked, "hashed" => hashed, "reparsed" => length(reparsed),
        "reparsed_paths" => reparsed, "removed" => removed, "seconds" => time() - t0,
        "files" => length(new), "strategy" => :full, "git_forks" => git_forks)
    _record_refresh_meta!(g.last, eff_ex, single_file, scope_str, files === nothing ? nothing : eff_files)
    return g
end

"""
    codegraph(root::AbstractString = default; use_cache=true, cache_path=nothing, files=nothing, exclude=DEFAULT_EXCLUDE) -> CodeGraph

Build or incrementally refresh a cached `CodeGraph` for directory or single source file `root`.
Uses the strict `(file_relpath, mtime, filesize, sha256)` disk cache when `use_cache=true`.
"""
function codegraph(
    root::AbstractString=_default_summary_root();
    use_cache::Bool=true,
    cache_path::Union{Nothing, AbstractString}=nothing,
    files=nothing,
    exclude::AbstractVector{<:AbstractString}=DEFAULT_EXCLUDE,
)
    _validate_target(root)
    return use_cache ?
        load_or_build(root; cache_path=cache_path, save=true, files=files, exclude=exclude) :
        CodeGraph(root; files=files, exclude=exclude)
end

function _unqualified_tail(n::AbstractString)
    idx = findlast('.', n)
    return idx === nothing ? n : SubString(n, nextind(n, idx))
end

function _push_bucket!(dict::Dict{String, Vector{T}}, key::String, item::T) where {T}
    v = get!(dict, key) do
        T[]
    end
    push!(v, item)
    return v
end

function _build_inverted_index(files::Dict{String, FileEntry})::_PharosInvertedIndex
    defs_exact = Dict{String, Vector{Tuple{String, Definition}}}()
    defs_lower = Dict{String, Vector{Tuple{String, Definition}}}()
    calls_exact = Dict{String, Vector{Tuple{String, Call}}}()
    refs_exact = Dict{String, Vector{_RefPosting}}()

    for path in sort!(collect(keys(files)))
        e = files[path]
        for d in e.definitions
            tail = String(_unqualified_tail(d.name))
            _push_bucket!(defs_exact, tail, (path, d))
            _push_bucket!(defs_lower, lowercase(tail), (path, d))
        end
        for c in e.calls
            tail = String(_unqualified_tail(c.callee))
            _push_bucket!(calls_exact, tail, (path, c))
        end
        for r in e.references
            tail = String(_unqualified_tail(r.name))
            _push_bucket!(refs_exact, tail, _RefPosting(path, r))
        end
    end

    for d in (defs_exact, defs_lower)
        for v in values(d)
            sort!(v; by=t -> (t[1], t[2].line))
        end
    end
    for v in values(calls_exact)
        sort!(v; by=t -> (t[1], t[2].line))
    end
    for v in values(refs_exact)
        sort!(v; by=p -> (p.path, p.ref.line, p.ref.kind, p.ref.name, p.ref.target))
    end

    return _PharosInvertedIndex(defs_exact, defs_lower, calls_exact, refs_exact)
end

@inline function _remove_bucket_paths!(dict::Dict{String, Vector{T}}, keys_to_clean::Set{String},
                                       removed_paths::Set{String}, path_of::F) where {T, F}
    for k in keys_to_clean
        vec = get(dict, k, nothing)
        vec === nothing && continue
        filter!(item -> !(path_of(item) in removed_paths), vec)
        isempty(vec) && delete!(dict, k)
    end
end

function _patch_inverted_index!(idx::_PharosInvertedIndex, old_entries::Vector{FileEntry}, new_entries::Vector{FileEntry})
    if !isempty(old_entries)
        removed_paths = Set{String}(e.path for e in old_entries)
        rm_defs = Set{String}()
        rm_defs_lower = Set{String}()
        rm_calls = Set{String}()
        rm_refs = Set{String}()
        for e in old_entries
            for d in e.definitions
                tail = String(_unqualified_tail(d.name))
                push!(rm_defs, tail)
                push!(rm_defs_lower, lowercase(tail))
            end
            for c in e.calls
                push!(rm_calls, String(_unqualified_tail(c.callee)))
            end
            for r in e.references
                push!(rm_refs, String(_unqualified_tail(r.name)))
            end
        end
        _remove_bucket_paths!(idx.defs_exact, rm_defs, removed_paths, t -> t[1])
        _remove_bucket_paths!(idx.defs_lower, rm_defs_lower, removed_paths, t -> t[1])
        _remove_bucket_paths!(idx.calls_exact, rm_calls, removed_paths, t -> t[1])
        _remove_bucket_paths!(idx.refs_exact, rm_refs, removed_paths, p -> p.path)
    end

    if !isempty(new_entries)
        dirty_defs = Set{String}()
        dirty_defs_lower = Set{String}()
        dirty_calls = Set{String}()
        dirty_refs = Set{String}()
        for e in new_entries
            path = e.path
            for d in e.definitions
                tail = String(_unqualified_tail(d.name))
                ltail = lowercase(tail)
                _push_bucket!(idx.defs_exact, tail, (path, d))
                _push_bucket!(idx.defs_lower, ltail, (path, d))
                push!(dirty_defs, tail)
                push!(dirty_defs_lower, ltail)
            end
            for c in e.calls
                tail = String(_unqualified_tail(c.callee))
                _push_bucket!(idx.calls_exact, tail, (path, c))
                push!(dirty_calls, tail)
            end
            for r in e.references
                tail = String(_unqualified_tail(r.name))
                _push_bucket!(idx.refs_exact, tail, _RefPosting(path, r))
                push!(dirty_refs, tail)
            end
        end
        for k in dirty_defs
            sort!(idx.defs_exact[k]; by=t -> (t[1], t[2].line))
        end
        for k in dirty_defs_lower
            sort!(idx.defs_lower[k]; by=t -> (t[1], t[2].line))
        end
        for k in dirty_calls
            sort!(idx.calls_exact[k]; by=t -> (t[1], t[2].line))
        end
        for k in dirty_refs
            sort!(idx.refs_exact[k]; by=p -> (p.path, p.ref.line, p.ref.kind, p.ref.name, p.ref.target))
        end
    end
    return idx
end

function _ensure_index!(g::CodeGraph)::_PharosInvertedIndex
    idx = g.index
    idx !== nothing && return idx
    built = _build_inverted_index(g.files)
    g.index = built
    return built
end

# Matches a symbol name according to `match`:
#   :exact     — equals `name` or ends with "." * name (default)
#   :prefix    — starts with `name`, or its unqualified tail after "." starts with `name`
#   :substring — contains `name` anywhere
#   :regex     — matches Regex(name)
function _matcher(name::AbstractString, match::Symbol=:exact)
    s = String(name)
    if match === :exact
        suffix = "." * s
        return n -> n == s || endswith(n, suffix)
    elseif match === :prefix
        return n -> startswith(n, s) || startswith(_unqualified_tail(n), s)
    elseif match === :substring
        return n -> occursin(s, n)
    elseif match === :regex
        rx = Regex(s)
        return n -> occursin(rx, n)
    else
        throw(ArgumentError("unsupported match mode :$match (expected :exact, :prefix, :substring, or :regex)"))
    end
end

function _norm_relpath(p::AbstractString)
    s = replace(String(p), '\\' => '/')
    while occursin("//", s)
        s = replace(s, "//" => "/")
    end
    while startswith(s, "./")
        s = s[3:end]
    end
    return s == "." ? "" : s
end

function _prefix_match(path::AbstractString, norm_prefix::String)
    isempty(norm_prefix) && return true
    p = _norm_relpath(path)
    return startswith(p, norm_prefix)
end

function _read_lines_cached(g::CodeGraph, path::AbstractString, cache::Dict{String, Vector{String}})
    rel = String(_norm_relpath(path))
    return get!(cache, rel) do
        clean_rel = _clean_relpath_under_root(g.root, rel)
        clean_rel === nothing && return String[]
        abs = joinpath(g.root, clean_rel)
        # W8A-P0-2: refuse symlinks & enforce realpath confinement under g.root
        st = try
            lstat(abs)
        catch e
            _rethrow_fatal(e)
            return String[]
        end
        (!islink(st) && isfile(st)) || return String[]
        root_real = try
            realpath(g.root)
        catch e
            _rethrow_fatal(e)
            return String[]
        end
        abs_real = try
            realpath(abs)
        catch e
            _rethrow_fatal(e)
            return String[]
        end
        root_prefix = endswith(root_real, "/") ? root_real : (root_real * "/")
        startswith(abs_real, root_prefix) || return String[]
        try
            readlines(abs_real)
        catch e
            _rethrow_fatal(e)
            String[]
        end
    end
end

function _extract_snippet(g::CodeGraph, path::AbstractString, start_line::Int, snippet_lines::Int,
                          cache::Dict{String, Vector{String}})::String
    snippet_lines <= 0 && return ""
    lines = _read_lines_cached(g, path, cache)
    (1 <= start_line <= length(lines)) || return ""
    stop_line = min(length(lines), start_line + snippet_lines - 1)
    return join(@view(lines[start_line:stop_line]), '\n')
end

"Definitions matching `name` (`match` in `:exact`, `:prefix`, `:substring`, `:regex`). Returns `(path, Definition)` tuples when `snippet_lines == 0`, or `(file, line, kind, name, snippet)` NamedTuples when `snippet_lines > 0`."
function definitions(g::CodeGraph, name::Union{AbstractString, Symbol};
                     path_prefix::AbstractString="", match::Symbol=:exact,
                     snippet_lines::Int=0)
    snippet_lines >= 0 || throw(ArgumentError("snippet_lines must be >= 0, got $(snippet_lines)"))
    raw_hits = Tuple{String,Definition}[]
    s = string(name)
    matches = _matcher(s, match)
    prefix = _norm_relpath(path_prefix)
    if match === :exact
        idx = _ensure_index!(g)
        bucket = get(idx.defs_exact, String(_unqualified_tail(s)), nothing)
        if bucket !== nothing
            for (path, d) in bucket
                _prefix_match(path, prefix) || continue
                matches(d.name) && push!(raw_hits, (path, d))
            end
        end
    else
        for (path, e) in g.files
            _prefix_match(path, prefix) || continue
            for d in e.definitions
                matches(d.name) && push!(raw_hits, (path, d))
            end
        end
        sort!(raw_hits; by=t -> (t[1], t[2].line))
    end
    snippet_lines == 0 && return raw_hits
    line_cache = Dict{String, Vector{String}}()
    SnipDef = NamedTuple{(:file, :line, :kind, :name, :snippet), Tuple{String, Int, Symbol, String, String}}
    out = Vector{SnipDef}(undef, length(raw_hits))
    for (i, (path, d)) in enumerate(raw_hits)
        norm_p = _norm_relpath(path)
        snip = _extract_snippet(g, norm_p, d.line, snippet_lines, line_cache)
        out[i] = (file=norm_p, line=d.line, kind=d.kind, name=d.name, snippet=snip)
    end
    return out
end

"Calls whose callee matches `name` (`match` in `:exact`, `:prefix`, `:substring`, `:regex`), as (path, call) pairs."
function callers(g::CodeGraph, name::Union{AbstractString, Symbol}; path_prefix::AbstractString="", match::Symbol=:exact)
    out = Tuple{String,Call}[]
    s = string(name)
    matches = _matcher(s, match)
    prefix = _norm_relpath(path_prefix)
    if match === :exact
        idx = _ensure_index!(g)
        bucket = get(idx.calls_exact, String(_unqualified_tail(s)), nothing)
        if bucket !== nothing
            for (path, c) in bucket
                _prefix_match(path, prefix) || continue
                matches(c.callee) && push!(out, (path, c))
            end
        end
        return out
    end
    for (path, e) in g.files
        _prefix_match(path, prefix) || continue
        for c in e.calls
            matches(c.callee) && push!(out, (path, c))
        end
    end
    return sort!(out; by=t -> (t[1], t[2].line))
end

"""
    locate(g::CodeGraph, name; path_prefix="", match=:exact) -> Vector{String}

Return sorted `abs_path:line` strings resolved against `g.root` for every
definition matching `name`.
"""
function locate(g::CodeGraph, name::Union{AbstractString, Symbol}; path_prefix::AbstractString="", match::Symbol=:exact)
    out = String[]
    seen = Set{String}()
    for (rel, d) in definitions(g, name; path_prefix, match)
        abs_p = normpath(joinpath(g.root, rel))
        loc = string(abs_p, ':', d.line)
        loc in seen && continue
        push!(seen, loc)
        push!(out, loc)
    end
    return out
end

function _read_context_line(g::CodeGraph, path::String, line::Int, fallback::String,
                            cache::Dict{String, Vector{String}})
    lines = _read_lines_cached(g, path, cache)
    if 1 <= line <= length(lines)
        return String(strip(lines[line]))
    end
    return fallback
end

@inline function _ext_allowed(norm_path::String, ext_set::Union{Nothing, Set{String}})
    ext_set === nothing && return true
    return lowercase(last(splitext(norm_path))) in ext_set
end

function _push_matched_ref!(out, seen, line_cache, g::CodeGraph, path::String, norm_path::String,
                            r::Reference, eff_kind::Union{Nothing, Symbol}, matches::M) where {M}
    eff_kind !== nothing && r.kind !== eff_kind && return false
    matched = matches(r.name) || (!isempty(r.target) && matches(r.target * "." * r.name))
    matched || return false
    key = (norm_path, r.line, r.kind, r.name, r.target)
    key in seen && return false
    push!(seen, key)
    fallback = isempty(r.target) ? r.name : r.target * "." * r.name
    ctx = _read_context_line(g, path, r.line, fallback, line_cache)
    push!(out, (
        file=norm_path,
        line=r.line,
        kind=r.kind,
        name=r.name,
        enclosing=r.enclosing,
        target=r.target,
        context=ctx,
    ))
    return true
end

"""
    references(g::CodeGraph, name; path_prefix="", match=:exact, kind=nothing, exts=nothing)

Query indexed field accesses (e.g. `.rev_full`, `x.field`) and symbol/call reads
across all files in `g`. Leading `.` (e.g. `".rev_full"`) restricts `:exact`/`:prefix`/`:substring`
queries to `:field` accesses; `x.field` matches qualified `target.name` as well as dotted symbols.
Returns sorted `(file, line, kind, name, enclosing, target, context)` NamedTuples.
"""
function references(g::CodeGraph, name::Union{AbstractString, Symbol};
                    path_prefix::AbstractString="", match::Symbol=:exact,
                    kind::Union{Nothing, Symbol}=nothing, exts=nothing)
    raw = string(name)
    dot_field_only = match !== :regex && startswith(raw, ".") && ncodeunits(raw) > 1
    query = dot_field_only ? raw[2:end] : raw
    eff_kind = kind !== nothing ? kind : (dot_field_only ? :field : nothing)
    matches = _matcher(query, match)
    prefix = _norm_relpath(path_prefix)
    ext_set = _normalize_exts(exts)

    out = NamedTuple{(:file, :line, :kind, :name, :enclosing, :target, :context),
                     Tuple{String, Int, Symbol, String, String, String, String}}[]
    seen = Set{Tuple{String, Int, Symbol, String, String}}()
    line_cache = Dict{String, Vector{String}}()

    if match === :exact
        idx = _ensure_index!(g)
        bucket = get(idx.refs_exact, String(_unqualified_tail(query)), nothing)
        if bucket !== nothing
            for p in bucket
                _prefix_match(p.path, prefix) || continue
                norm_path = _norm_relpath(p.path)
                _ext_allowed(norm_path, ext_set) || continue
                _push_matched_ref!(out, seen, line_cache, g, p.path, norm_path, p.ref, eff_kind, matches)
            end
        end
        return sort!(out; by=t -> (t.file, t.line, t.kind, t.name, t.target))
    end

    for (path, e) in g.files
        _prefix_match(path, prefix) || continue
        norm_path = _norm_relpath(path)
        _ext_allowed(norm_path, ext_set) || continue
        for r in e.references
            _push_matched_ref!(out, seen, line_cache, g, path, norm_path, r, eff_kind, matches)
        end
    end
    return sort!(out; by=t -> (t.file, t.line, t.kind, t.name, t.target))
end

"""
    audit_structs(g::CodeGraph; path_prefix="")
    audit_structs(root=nothing; path_prefix="")

Scan all Julia struct definitions in `g` and report untyped fields, `Any`,
`Union{..., Any}`, abstract containers (`Vector{Any}`, `Dict{String, Any}`,
`Vector{Real}`, etc.), and bare abstract fields (`NamedTuple`, `AbstractVector`, etc.).
Returns sorted `(file, line, location, struct_name, field, signature, issue)` NamedTuples.
"""
function audit_structs(g::CodeGraph; path_prefix::AbstractString="")
    prefix = _norm_relpath(path_prefix)
    graph_abstracts = Set{String}()
    for e in values(g.files)
        for d in e.definitions
            d.kind === :abstract && push!(graph_abstracts, d.name)
        end
    end
    out = NamedTuple{(:file, :line, :location, :struct_name, :field, :signature, :issue),
                     Tuple{String, Int, String, String, String, String, Symbol}}[]
    for (path, e) in g.files
        _prefix_match(path, prefix) || continue
        norm_path = _norm_relpath(path)
        for sf in e.struct_fields
            issue = sf.issue
            if issue === nothing && !isempty(sf.type_symbols)
                if any(ts -> ts in graph_abstracts, sf.type_symbols)
                    issue = (sf.type_expr in graph_abstracts) ? :bare_abstract : :abstract_container
                end
            end
            issue === nothing && continue
            push!(out, (
                file=norm_path,
                line=sf.line,
                location="$(norm_path):$(sf.line)",
                struct_name=sf.struct_name,
                field=sf.field_name,
                signature=sf.signature,
                issue=issue,
            ))
        end
    end
    return sort!(out; by=t -> (t.file, t.line, t.struct_name, t.field))
end

function audit_structs(target::AbstractString; path_prefix::AbstractString="")
    return audit_structs(CodeGraph(String(target)); path_prefix)
end

"""
    fields(g::CodeGraph, struct_name; path_prefix="", match=:exact)

Return all indexed fields for Julia struct(s) matching `struct_name` as sorted
`(file, line, location, struct_name, field, signature, type_expr, issue)` NamedTuples.
"""
function fields(g::CodeGraph, struct_name::Union{AbstractString, Symbol};
                path_prefix::AbstractString="", match::Symbol=:exact)
    matches = _matcher(string(struct_name), match)
    prefix = _norm_relpath(path_prefix)
    out = NamedTuple{(:file, :line, :location, :struct_name, :field, :signature, :type_expr, :issue),
                     Tuple{String, Int, String, String, String, String, String, Union{Nothing, Symbol}}}[]
    for (path, e) in g.files
        _prefix_match(path, prefix) || continue
        norm_path = _norm_relpath(path)
        for sf in e.struct_fields
            matches(sf.struct_name) || continue
            push!(out, (
                file=norm_path,
                line=sf.line,
                location="$(norm_path):$(sf.line)",
                struct_name=sf.struct_name,
                field=sf.field_name,
                signature=sf.signature,
                type_expr=sf.type_expr,
                issue=sf.issue,
            ))
        end
    end
    return sort!(out; by=t -> (t.file, t.line, t.struct_name, t.field))
end

@inline function _is_operator_callee(name::AbstractString)::Bool
    isempty(name) && return true
    c = first(name)
    return !(isletter(c) || c == '_' || c == '@')
end

"""
    callgraph(g::CodeGraph, fn_name; depth=2, direction=:both, path_prefix="", max_nodes=64, include_operators=false)

Build a bounded BFS caller/callee graph around `fn_name` up to `depth` hops
(`direction` in `:callers`, `:callees`, `:both`). Skips infix operator callees (`+`, `*`, `==`, ...)
by default (`include_operators=false`) so traversals do not explode across arithmetic edges.
Returns a compact NamedTuple `(root_fn, depth, direction, truncated, nodes, edges)`.
"""
function callgraph(g::CodeGraph, fn_name::Union{AbstractString, Symbol};
                   depth::Int=2, direction::Symbol=:both,
                   path_prefix::AbstractString="", max_nodes::Int=64,
                   include_operators::Bool=false)
    depth >= 0 || throw(ArgumentError("callgraph depth must be >= 0, got $(depth)"))
    direction in (:callers, :callees, :both) ||
        throw(ArgumentError("callgraph direction must be :callers, :callees, or :both, got $(repr(direction))"))
    max_nodes >= 1 || throw(ArgumentError("callgraph max_nodes must be >= 1, got $(max_nodes)"))
    prefix = _norm_relpath(path_prefix)
    root_name = string(fn_name)

    EdgeT = NamedTuple{(:caller, :callee, :file, :line, :hop), Tuple{String, String, String, Int, Int}}
    by_callee = Dict{String, Vector{Tuple{String, String, Int}}}()
    by_caller = Dict{String, Vector{Tuple{String, String, Int}}}()
    for (path, e) in g.files
        _prefix_match(path, prefix) || continue
        norm_path = _norm_relpath(path)
        for c in e.calls
            isempty(c.caller) && continue
            (!include_operators && _is_operator_callee(c.callee)) && continue
            push!(get!(Vector{Tuple{String, String, Int}}, by_callee, c.callee), (c.caller, norm_path, c.line))
            push!(get!(Vector{Tuple{String, String, Int}}, by_caller, c.caller), (c.callee, norm_path, c.line))
        end
    end

    visited = Set{String}([root_name])
    nodes = String[root_name]
    edges = EdgeT[]
    seen_edges = Set{Tuple{String, String, String, Int}}()
    frontier = Tuple{String, Int}[(root_name, 0)]
    truncated = false

    while !isempty(frontier)
        cur, hop = popfirst!(frontier)
        hop >= depth && continue
        if direction === :callers || direction === :both
            for (clr, f, ln) in get(by_callee, cur, Tuple{String, String, Int}[])
                ek = (clr, cur, f, ln)
                if !(ek in seen_edges)
                    push!(seen_edges, ek)
                    push!(edges, (caller=clr, callee=cur, file=f, line=ln, hop=hop + 1))
                end
                if !(clr in visited)
                    if length(nodes) >= max_nodes
                        truncated = true
                    else
                        push!(visited, clr)
                        push!(nodes, clr)
                        push!(frontier, (clr, hop + 1))
                    end
                end
            end
        end
        if direction === :callees || direction === :both
            for (cle, f, ln) in get(by_caller, cur, Tuple{String, String, Int}[])
                ek = (cur, cle, f, ln)
                if !(ek in seen_edges)
                    push!(seen_edges, ek)
                    push!(edges, (caller=cur, callee=cle, file=f, line=ln, hop=hop + 1))
                end
                if !(cle in visited)
                    if length(nodes) >= max_nodes
                        truncated = true
                    else
                        push!(visited, cle)
                        push!(nodes, cle)
                        push!(frontier, (cle, hop + 1))
                    end
                end
            end
        end
    end

    sort!(edges; by=e -> (e.hop, e.file, e.line, e.caller, e.callee))
    return (
        root_fn=root_name,
        depth=depth,
        direction=direction,
        truncated=truncated,
        nodes=nodes,
        edges=edges,
    )
end

const _ImpactDef = NamedTuple{(:file, :line, :kind, :name), Tuple{String, Int, Symbol, String}}
const _ImpactDirectCaller = NamedTuple{(:caller, :file, :line, :callee), Tuple{String, String, Int, String}}
const _ImpactTransitiveCaller = NamedTuple{(:caller, :depth, :via), Tuple{String, Int, String}}

"""
    impact(g::CodeGraph, sym; max_depth=3, path_prefix="", all=false, max_callers=200, max_files=50, timeout_s=10.0)
        -> NamedTuple{(:symbol, :definitions, :direct_callers, :transitive_callers, :affected_files, :total_callers, :total_files, :truncated, :timed_out)}

Perform a bounded, cycle-safe breadth-first caller impact analysis around `sym`
using Pharos's O(1) inverted caller index up to `max_depth` hops (`max_depth >= 1`)
with a hard wall-clock deadline (`timeout_s`). Pass `all=true` to return complete
untruncated caller and affected-file lists.
"""
function impact(g::CodeGraph, sym::Union{AbstractString, Symbol};
                max_depth::Int=3, path_prefix::AbstractString="",
                all::Bool=false, max_callers::Int=200, max_files::Int=50,
                timeout_s::Real=10.0)
    max_depth >= 1 || throw(ArgumentError("impact max_depth must be at least 1, got $(max_depth)"))
    max_callers >= 1 || throw(ArgumentError("impact max_callers must be at least 1, got $(max_callers)"))
    max_files >= 1 || throw(ArgumentError("impact max_files must be at least 1, got $(max_files)"))
    timeout_f = Float64(timeout_s)
    (isfinite(timeout_f) && timeout_f > 0.0) || throw(ArgumentError("impact timeout_s must be finite and > 0, got $(timeout_s)"))

    # W8A-P1-1: clamp timeout_s to avoid UInt64 overflow (e.g. timeout_s=1e20) and use wrap-safe elapsed check
    timeout_clamped = min(timeout_f, 86_400.0)
    start_ns = time_ns()
    limit_ns = round(UInt64, timeout_clamped * 1.0e9)
    target = string(sym)
    prefix = _norm_relpath(path_prefix)
    idx = _ensure_index!(g)

    defs = _ImpactDef[]
    affected_files_set = Set{String}()
    for (path, d) in definitions(g, target; path_prefix=prefix, match=:exact)
        norm_p = _norm_relpath(path)
        push!(defs, (file=norm_p, line=d.line, kind=d.kind, name=d.name))
        push!(affected_files_set, norm_p)
    end
    sort!(defs; by=d -> (d.file, d.line, d.name))

    direct_callers_all = _ImpactDirectCaller[]
    seen_direct = Set{Tuple{String, String, Int, String}}()
    transitive_callers_all = _ImpactTransitiveCaller[]

    visited = Set{String}([target])
    frontier = Tuple{String, Int}[(target, 0)]
    head = 1
    truncated = false
    timed_out = false

    while head <= length(frontier)
        if (time_ns() - start_ns) >= limit_ns
            timed_out = true
            truncated = true
            break
        end
        cur, depth = frontier[head]
        head += 1
        tail = String(_unqualified_tail(cur))
        bucket = get(idx.calls_exact, tail, nothing)
        bucket === nothing && continue
        dot_cur = "." * cur

        if depth >= max_depth
            truncated && continue
            for (bi, (path, c)) in enumerate(bucket)
                if (bi & 63) == 0 && (time_ns() - start_ns) >= limit_ns
                    timed_out = true
                    truncated = true
                    break
                end
                _prefix_match(path, prefix) || continue
                (c.callee == cur || endswith(c.callee, dot_cur)) || continue
                if !isempty(c.caller) && !(c.caller in visited)
                    truncated = true
                    break
                end
            end
            timed_out && break
            continue
        end

        next_depth = depth + 1
        for (bi, (path, c)) in enumerate(bucket)
            if (bi & 63) == 0 && (time_ns() - start_ns) >= limit_ns
                timed_out = true
                truncated = true
                break
            end
            _prefix_match(path, prefix) || continue
            (c.callee == cur || endswith(c.callee, dot_cur)) || continue
            norm_p = _norm_relpath(path)
            push!(affected_files_set, norm_p)
            isempty(c.caller) && continue
            if depth == 0
                dk = (c.caller, norm_p, c.line, c.callee)
                if !(dk in seen_direct)
                    push!(seen_direct, dk)
                    push!(direct_callers_all, (caller=c.caller, file=norm_p, line=c.line, callee=c.callee))
                end
            end
            if !(c.caller in visited)
                push!(visited, c.caller)
                if next_depth >= 2
                    push!(transitive_callers_all, (caller=c.caller, depth=next_depth, via=cur))
                end
                push!(frontier, (c.caller, next_depth))
            end
        end
        timed_out && break
    end

    sort!(direct_callers_all; by=t -> (t.file, t.line, t.caller, t.callee))
    sort!(transitive_callers_all; by=t -> (t.depth, t.caller, t.via))
    affected_files_all = sort!(collect(affected_files_set))

    total_callers = length(direct_callers_all) + length(transitive_callers_all)
    total_files = length(affected_files_all)

    direct_callers = direct_callers_all
    transitive_callers = transitive_callers_all
    affected_files = affected_files_all
    if !all
        if total_files > max_files
            affected_files = affected_files_all[1:max_files]
            truncated = true
        end
        if total_callers > max_callers
            keep_d = min(length(direct_callers_all), max_callers)
            rem_t = max(0, max_callers - keep_d)
            direct_callers = direct_callers_all[1:keep_d]
            transitive_callers = transitive_callers_all[1:min(end, rem_t)]
            truncated = true
        end
    end

    return (
        symbol=target,
        definitions=defs,
        direct_callers=direct_callers,
        transitive_callers=transitive_callers,
        affected_files=affected_files,
        total_callers=total_callers,
        total_files=total_files,
        truncated=truncated,
        timed_out=timed_out,
    )
end

"""
    format_impact(res) -> String

Format a `Pharos.impact` result into a compact, human-readable report showing
definitions, direct and transitive callers, affected files, and full totals.
"""
function format_impact(res)::String
    io = IOBuffer()
    shown_callers = length(res.direct_callers) + length(res.transitive_callers)
    pnames = propertynames(res)
    total_callers = (:total_callers in pnames) ? Int(getproperty(res, :total_callers)) : shown_callers
    total_files = (:total_files in pnames) ? Int(getproperty(res, :total_files)) : length(res.affected_files)
    is_timed_out = (:timed_out in pnames) && (getproperty(res, :timed_out) === true)
    is_trunc = (:truncated in pnames) && (getproperty(res, :truncated) === true)

    print(io, "Impact: ", res.symbol)
    if is_timed_out
        print(io, " [TIMED OUT — partial results]")
    elseif is_trunc
        print(io, " [TRUNCATED]")
    end
    println(io)
    println(io, "  definitions=", length(res.definitions),
            "  callers=", shown_callers, "/", total_callers,
            " (direct=", length(res.direct_callers), ", transitive=", length(res.transitive_callers), ")",
            "  affected_files=", length(res.affected_files), "/", total_files)

    println(io, "Definitions:")
    if isempty(res.definitions)
        println(io, "  (none)")
    else
        for d in res.definitions
            println(io, "  ", d.file, ":", d.line, " [", d.kind, "] ", d.name)
        end
    end

    println(io, "Direct callers:")
    if isempty(res.direct_callers)
        println(io, "  (none)")
    else
        for c in res.direct_callers
            println(io, "  ", c.file, ":", c.line, "  ", c.caller, " -> ", c.callee)
        end
    end

    println(io, "Transitive callers:")
    if isempty(res.transitive_callers)
        println(io, "  (none)")
    else
        for tc in res.transitive_callers
            println(io, "  depth=", tc.depth, "  ", tc.caller, " (via ", tc.via, ")")
        end
    end

    println(io, "Affected files (", length(res.affected_files), "/", total_files, "):")
    if isempty(res.affected_files)
        print(io, "  (none)")
    else
        for (i, f) in enumerate(res.affected_files)
            i > 1 && println(io)
            print(io, "  ", f)
        end
        if total_files > length(res.affected_files)
            println(io)
            print(io, "  ... (", total_files - length(res.affected_files), " more; pass all=true for full list)")
        end
    end
    return String(take!(io))
end

# ---------------------------------------------------------------------------
# Impact-Directed Sniper Verification (Zero Index Schema Change)
# ---------------------------------------------------------------------------

"""
    SniperPlan

Impact-directed test selection plan returned by [`Pharos.sniper_tests`](@ref).
Always fails closed (`mode === :full`) when a change touches critical entrypoints,
non-Julia runtime files, macros/`eval`/`@overlay`/structs/foreign method extensions,
unparseable/top-level edits, unmapped source files, or exceeds `max_blast_ratio`.
"""
struct SniperPlan
    mode::Symbol
    root::String
    base_ref::String
    head_ref::String
    changed_files::Vector{String}
    changed_symbols::Vector{String}
    blast_radius_files::Vector{String}
    selected_julia_tests::Vector{String}
    selected_rust_targets::Vector{String}
    all_julia_tests::Vector{String}
    probes::Vector{String}
    blast_ratio::Float64
    escalation_reasons::Vector{String}
    escalation_checks::Vector{String}
end

const _SNIPER_E3_RE = r"\b(?:Core\.eval|@eval|@generated|@overlay|include|__init__|ccall|llvmcall)\b|(?:^|\s)export\s+"

function _is_doc_or_ignored_file(rel::String)::Bool
    low = lowercase(rel)
    (startswith(low, "src/") || startswith(low, "test/")) && return false
    base = basename(low)
    return endswith(low, ".md") || endswith(low, ".txt") || endswith(low, ".rst") ||
           base in ("license", "notice", ".gitignore", ".pharosignore", ".gitattributes")
end

function _read_pkg_entrypoint_rel(root::String)::Union{Nothing, String}
    proj = joinpath(root, "Project.toml")
    isfile(proj) || return nothing
    txt = try read(proj, String) catch; return nothing end
    m = match(r"(?m)^\s*name\s*=\s*\"([A-Za-z0-9_]+)\"", txt)
    m === nothing && return nothing
    return "src/$(m.captures[1]).jl"
end

function _is_critical_full_file(rel::String, pkg_entrypoint::Union{Nothing, String}=nothing)::Bool
    base = basename(rel)
    if base in ("Project.toml", "Manifest.toml", "Cargo.toml", "Cargo.lock", "build.rs")
        return true
    end
    if rel in ("test/runtests.jl", "src/Palette.jl", "src/precompile_workload.jl") ||
       (pkg_entrypoint !== nothing && rel == pkg_entrypoint)
        return true
    end
    if startswith(rel, "runtime/host/src/") && endswith(rel, ".rs")
        return true
    end
    return !_is_doc_or_ignored_file(rel) && !endswith(rel, ".jl")
end

function _strip_git_prefix(path::AbstractString, git_prefix::String)::Union{Nothing, String}
    p = _norm_relpath(String(path))
    if isempty(git_prefix)
        return p
    elseif startswith(p, git_prefix)
        return p[ncodeunits(git_prefix)+1:end]
    else
        return nothing
    end
end

function _parse_git_diff_hunks(diff_text::String, git_prefix::String)
    files = String[]
    deleted = String[]
    hunks = Dict{String, Vector{Tuple{Int, Int, Int, Vector{String}}}}()
    parse_ok = true
    cur_file = nothing
    cur_old_path = nothing
    cur_fallback_b = nothing
    in_hunk = false
    cur_start = 1
    cur_stop = 1
    cur_cnew = 1
    cur_lines = String[]

    @inline function _record_file!(rel::Union{Nothing, String})
        rel === nothing && return nothing
        !(rel in files) && push!(files, rel)
        return rel
    end

    function _flush_section!()
        if in_hunk && cur_file !== nothing
            vec = get!(hunks, cur_file) do
                Tuple{Int, Int, Int, Vector{String}}[]
            end
            push!(vec, (cur_start, cur_stop, cur_cnew, cur_lines))
        end
        in_hunk = false
        cur_lines = String[]
    end

    for raw_line in eachsplit(diff_text, '\n'; keepempty=true)
        if startswith(raw_line, "diff --git ")
            _flush_section!()
            if cur_file === nothing && cur_fallback_b !== nothing
                _record_file!(_strip_git_prefix(cur_fallback_b, git_prefix))
            end
            cur_file = nothing
            cur_old_path = nothing
            m = match(r"^diff --git a/.+ b/(.+)$", raw_line)
            cur_fallback_b = m === nothing ? nothing : String(m.captures[1])
            m === nothing && (parse_ok = false)
        elseif startswith(raw_line, "--- ") && !in_hunk
            p = rstrip(raw_line[5:end], '\t')
            if p != "/dev/null"
                cur_old_path = startswith(p, "a/") ? String(p[3:end]) : String(p)
            end
        elseif startswith(raw_line, "+++ ") && !in_hunk
            p = rstrip(raw_line[5:end], '\t')
            if p == "/dev/null"
                if cur_old_path !== nothing
                    rel = _record_file!(_strip_git_prefix(cur_old_path, git_prefix))
                    cur_file = rel
                    rel !== nothing && !(rel in deleted) && push!(deleted, rel)
                else
                    parse_ok = false
                end
            else
                new_p = startswith(p, "b/") ? String(p[3:end]) : String(p)
                cur_file = _record_file!(_strip_git_prefix(new_p, git_prefix))
            end
        elseif startswith(raw_line, "deleted file mode ")
            if cur_file !== nothing
                !(cur_file in deleted) && push!(deleted, cur_file)
            elseif cur_old_path !== nothing
                rel = _record_file!(_strip_git_prefix(cur_old_path, git_prefix))
                cur_file = rel
                rel !== nothing && !(rel in deleted) && push!(deleted, rel)
            elseif cur_fallback_b !== nothing
                rel = _record_file!(_strip_git_prefix(cur_fallback_b, git_prefix))
                cur_file = rel
                rel !== nothing && !(rel in deleted) && push!(deleted, rel)
            end
        elseif startswith(raw_line, "Binary files ") || startswith(raw_line, "GIT binary patch")
            parse_ok = false
        elseif startswith(raw_line, "@@ ")
            _flush_section!()
            if cur_file === nothing && cur_fallback_b !== nothing
                cur_file = _record_file!(_strip_git_prefix(cur_fallback_b, git_prefix))
            end
            m = match(r"^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@", raw_line)
            if m === nothing
                parse_ok = false
            else
                s_new = parse(Int, m.captures[1])
                c_new = m.captures[2] === nothing ? 1 : parse(Int, m.captures[2])
                cur_start = max(1, s_new)
                cur_stop = c_new == 0 ? max(1, s_new) : (s_new + c_new - 1)
                cur_cnew = c_new
                in_hunk = true
                cur_lines = String[]
            end
        elseif in_hunk && !isempty(raw_line) && (raw_line[1] == '+' || raw_line[1] == '-')
            push!(cur_lines, String(raw_line))
        end
    end
    _flush_section!()
    if cur_file === nothing && cur_fallback_b !== nothing
        _record_file!(_strip_git_prefix(cur_fallback_b, git_prefix))
    end
    return (ok=parse_ok, files=files, deleted=deleted, hunks=hunks)
end

function _git_rev_parse(r::String, ref::String)::String
    try
        return String(strip(read(pipeline(`git -C $r rev-parse --verify --quiet $ref`, stderr=devnull), String)))
    catch
        return ""
    end
end

function _git_dirty_paths(r::String, git_prefix::String)::Union{Nothing, Set{String}}
    st = _git_status_uall(r)
    st === nothing && return nothing
    dirty = Set{String}()
    for line in eachsplit(st, '\n'; keepempty=false)
        length(line) >= 4 || continue
        code = line[1:2]
        raw_part = strip(line[3:end])
        if startswith(code, "R") && occursin(" -> ", raw_part)
            parts = split(raw_part, " -> ")
            for part in parts[1:min(2, length(parts))]
                rp = _rel_from_git_status(part, git_prefix)
                np = rp === nothing ? nothing : _clean_relpath_under_root(r, rp)
                np !== nothing && !(startswith(np, ".palette/") || np == ".palette") && push!(dirty, _norm_relpath(np))
            end
        else
            rp = _rel_from_git_status(raw_part, git_prefix)
            np = rp === nothing ? nothing : _clean_relpath_under_root(r, rp)
            np !== nothing && !(startswith(np, ".palette/") || np == ".palette") && push!(dirty, _norm_relpath(np))
        end
    end
    return dirty
end

function _git_sniper_diff(r::String, base_ref::String, head_ref::String, git_prefix::String, reasons::Vector{String})
    cmd_anc = head_ref == "WORKTREE" ?
        `git -C $r merge-base --is-ancestor $base_ref HEAD` :
        `git -C $r merge-base --is-ancestor $base_ref $head_ref`
    anc_ok = try success(pipeline(cmd_anc, stdout=devnull, stderr=devnull)) catch; false end
    if !anc_ok
        push!(reasons, "E1_base_not_ancestor:$(base_ref)")
        return (files=String[], deleted=String[], hunks=Dict{String, Vector{Tuple{Int, Int, Int, Vector{String}}}}())
    end
    cmd_diff = head_ref == "WORKTREE" ?
        `git -C $r -c core.quotepath=false diff -U0 --no-renames $base_ref` :
        `git -C $r -c core.quotepath=false diff -U0 --no-renames $base_ref..$head_ref`
    diff_out = try
        read(pipeline(cmd_diff, stderr=devnull), String)
    catch
        push!(reasons, "E1_git_diff_failed:$(base_ref)..$(head_ref)")
        return (files=String[], deleted=String[], hunks=Dict{String, Vector{Tuple{Int, Int, Int, Vector{String}}}}())
    end
    parsed = _parse_git_diff_hunks(diff_out, git_prefix)
    parsed.ok || push!(reasons, "E5_unparseable_diff")
    files = copy(parsed.files)
    if head_ref == "WORKTREE"
        st = _git_status_uall(r)
        if st !== nothing
            for line in eachsplit(st, '\n'; keepempty=false)
                length(line) >= 4 && startswith(line[1:2], "??") || continue
                rp = _strip_git_prefix(strip(line[3:end]), git_prefix)
                rp === nothing && continue
                startswith(rp, ".palette/") && continue
                !(rp in files) && push!(files, rp)
            end
        end
    end
    return (files=sort!(unique!(files)), deleted=parsed.deleted, hunks=parsed.hunks)
end

function _resolve_include_rel(from_file::String, inc::String)::String
    dir = dirname(from_file)
    joined = isempty(dir) ? inc : joinpath(dir, inc)
    parts = String[]
    for seg in eachsplit(replace(joined, '\\' => '/'), '/'; keepempty=false)
        seg == "." && continue
        if seg == ".." && !isempty(parts) && parts[end] != ".."
            pop!(parts)
        else
            push!(parts, String(seg))
        end
    end
    return join(parts, "/")
end

function _rust_targets_for_files(files::Vector{String})::Vector{String}
    targets = Set{String}()
    for rel in files
        endswith(rel, ".rs") || continue
        if startswith(rel, "runtime/host/")
            push!(targets, "cargo test --manifest-path runtime/host/Cargo.toml")
        elseif occursin("/tests/", "/" * rel)
            stem = first(splitext(basename(rel)))
            push!(targets, "cargo test --test " * stem)
        else
            stem = first(splitext(basename(rel)))
            push!(targets, "cargo test --lib " * stem)
        end
    end
    return sort!(collect(targets))
end

function _check_sniper_def_guards!(d::Definition, reasons::Vector{String})
    if d.kind in (:macro, :module, :abstract, :primitive)
        push!(reasons, "E3_definition_kind:$(d.kind):$(d.name)")
    elseif d.kind === :struct
        push!(reasons, "E4_struct_layout:$(d.name)")
    elseif occursin('.', d.name)
        push!(reasons, "E4_foreign_method_extension:$(d.name)")
    end
end

function _strip_julia_def_decorators(s::AbstractString)::String
    cur = String(strip(s))
    while (m = match(r"^(?:Base\.)?@(?:inline|noinline|generated|kwdef|propagate_inbounds|inbounds|fastmath)\b\s*(.*)$", cur)) !== nothing
        cur = String(strip(m.captures[1]))
    end
    return cur
end

function _call_lhs_target_name(lhs)::Tuple{Bool, Union{Nothing, String}}
    cur = lhs
    while cur isa Expr && (cur.head === :where || cur.head === :(::))
        length(cur.args) >= 1 || return (false, nothing)
        cur = cur.args[1]
    end
    (cur isa Expr && cur.head === :call && !isempty(cur.args)) || return (false, nothing)
    fn = cur.args[1]
    if fn isa Symbol && Base.isidentifier(fn)
        return (true, String(fn))
    elseif fn isa Expr && fn.head === :.
        parts = String[]
        while fn isa Expr && fn.head === :. && length(fn.args) == 2
            rhs = fn.args[2]
            sym = rhs isa QuoteNode ? rhs.value : rhs
            (sym isa Symbol && Base.isidentifier(sym)) || return (true, nothing)
            pushfirst!(parts, string(sym))
            fn = fn.args[1]
        end
        (fn isa Symbol && Base.isidentifier(fn)) || return (true, nothing)
        pushfirst!(parts, string(fn))
        return (true, join(parts, "."))
    end
    return (true, nothing)
end

function _extract_deleted_defs!(
    rem_lines::Vector{String},
    rel::String,
    changed_syms::Set{String},
    reasons::Vector{String},
)::Tuple{Bool, Bool}
    had_def = false
    saw_first_stmt = false
    started_with_def = false
    for raw_ln in rem_lines
        s = String(strip(raw_ln))
        (isempty(s) || startswith(s, '#')) && continue
        s_core = _strip_julia_def_decorators(s)
        isempty(s_core) && continue
        is_def_ln = false
        if (m = match(r"^(?:mutable\s+)?struct\s+([A-Za-z_][A-Za-z0-9_!.]*)", s_core)) !== nothing
            nm = String(m.captures[1])
            push!(changed_syms, nm)
            push!(reasons, "E4_struct_layout:" * nm)
            is_def_ln = true
        elseif occursin(r"^(?:mutable\s+)?struct\b", s_core)
            push!(reasons, "E5_deleted_definition_unresolved:" * rel)
            is_def_ln = true
        elseif (m = match(r"^macro\s+([A-Za-z_][A-Za-z0-9_!.]*)", s_core)) !== nothing
            nm = String(m.captures[1])
            push!(changed_syms, nm)
            push!(reasons, "E3_definition_kind:macro:" * nm)
            is_def_ln = true
        elseif occursin(r"^macro\b", s_core)
            push!(reasons, "E5_deleted_definition_unresolved:" * rel)
            is_def_ln = true
        elseif (m = match(r"^(?:bare)?module\s+([A-Za-z_][A-Za-z0-9_!.]*)", s_core)) !== nothing
            nm = String(m.captures[1])
            push!(changed_syms, nm)
            push!(reasons, "E3_definition_kind:module:" * nm)
            is_def_ln = true
        elseif occursin(r"^(?:bare)?module\b", s_core)
            push!(reasons, "E5_deleted_definition_unresolved:" * rel)
            is_def_ln = true
        elseif (m = match(r"^(abstract|primitive)\s+type\s+([A-Za-z_][A-Za-z0-9_!.]*)", s_core)) !== nothing
            nm = String(m.captures[2])
            push!(changed_syms, nm)
            push!(reasons, "E3_definition_kind:$(m.captures[1]):" * nm)
            is_def_ln = true
        elseif occursin(r"^(?:abstract|primitive)\s+type\b", s_core)
            push!(reasons, "E5_deleted_definition_unresolved:" * rel)
            is_def_ln = true
        elseif (m = match(r"^function\s+([A-Za-z_][A-Za-z0-9_!.]*)\s*(?:\{[^}]*\})?\s*(?:\(|$|#)", s_core)) !== nothing
            nm = String(m.captures[1])
            push!(changed_syms, nm)
            occursin('.', nm) && push!(reasons, "E4_foreign_method_extension:" * nm)
            is_def_ln = true
        elseif occursin(r"^function\b", s_core)
            push!(reasons, "E5_deleted_definition_unresolved:" * rel)
            is_def_ln = true
        elseif (m = match(r"^const\s+(?:global\s+)?([A-Za-z_][A-Za-z0-9_!]*)\s*=", s_core)) !== nothing
            push!(changed_syms, String(m.captures[1]))
            is_def_ln = true
        elseif occursin(r"^const\b", s_core)
            push!(reasons, "E5_deleted_definition_unresolved:" * rel)
            is_def_ln = true
        elseif (m = match(r"^@(?:Base\.)?enum\s+([A-Za-z_][A-Za-z0-9_!]*)(.*)$", s_core)) !== nothing
            push!(changed_syms, String(m.captures[1]))
            rest_enum = String(strip(split(m.captures[2], '#'; limit=2)[1]))
            for tok in eachsplit(rest_enum)
                t = String(tok)
                occursin(r"^[A-Za-z_][A-Za-z0-9_!]*$", t) && push!(changed_syms, t)
            end
            is_def_ln = true
        elseif occursin(r"^@(?:Base\.)?enum\b", s_core)
            push!(reasons, "E5_deleted_definition_unresolved:" * rel)
            is_def_ln = true
        else
            ex = try Meta.parse(s_core; raise=false) catch; nothing end
            if ex isa Expr && ex.head === :(=) && length(ex.args) >= 1
                is_call_lhs, nm = _call_lhs_target_name(ex.args[1])
                if is_call_lhs
                    is_def_ln = true
                    if nm !== nothing
                        push!(changed_syms, nm)
                        occursin('.', nm) && push!(reasons, "E4_foreign_method_extension:" * nm)
                    else
                        push!(reasons, "E5_deleted_definition_unresolved:" * rel)
                    end
                end
            elseif ex isa Expr && ex.head === :incomplete &&
                   occursin(r"^[A-Za-z_][A-Za-z0-9_!.]*\s*\([^=]*\)\s*(?:::\s*[^=]+)?(?:\s+where\s+.+?)?\s*=(?!=)", s_core)
                m = match(r"^([A-Za-z_][A-Za-z0-9_!.]*)", s_core)
                is_def_ln = true
                if m !== nothing
                    nm = String(m.captures[1])
                    push!(changed_syms, nm)
                    occursin('.', nm) && push!(reasons, "E4_foreign_method_extension:" * nm)
                else
                    push!(reasons, "E5_deleted_definition_unresolved:" * rel)
                end
            elseif occursin(r"^\(::[^)]+\)\s*\(", s_core)
                is_def_ln = true
                push!(reasons, "E5_deleted_definition_unresolved:" * rel)
            end
        end
        if !saw_first_stmt
            saw_first_stmt = true
            started_with_def = is_def_ln
        end
        is_def_ln && (had_def = true)
    end
    return (had_def, started_with_def)
end

function _map_sniper_hunks!(
    g::CodeGraph,
    rel::String,
    file_hunks::Union{Nothing, Vector{Tuple{Int, Int, Int, Vector{String}}}},
    changed_syms::Set{String},
    reasons::Vector{String},
)
    fe = get(g.files, rel, nothing)
    if fe === nothing
        push!(reasons, "E5_unindexed_file:" * rel)
        return
    end
    if fe.error !== nothing
        push!(reasons, "E5_parse_error:" * rel)
        return
    end
    if file_hunks !== nothing
        for (_, _, _, lines) in file_hunks
            for ln in lines
                raw_body = (startswith(ln, '+') || startswith(ln, '-')) ? ln[2:end] : ln
                stripped = lstrip(raw_body)
                startswith(stripped, '#') && continue
                if occursin(_SNIPER_E3_RE, stripped)
                    push!(reasons, "E3_macro_eval_overlay:" * rel)
                    break
                end
            end
        end
    end
    startswith(rel, "test/") && return

    defs = sort(fe.definitions; by=d -> d.line)
    if file_hunks === nothing
        if isempty(defs)
            push!(reasons, "E5_top_level_edit:" * rel)
            return
        end
        for d in defs
            push!(changed_syms, d.name)
            _check_sniper_def_guards!(d, reasons)
        end
        return
    end
    for (h_start, h_stop, c_new, lines) in file_hunks
        rem_lines = String[ln[2:end] for ln in lines if startswith(ln, '-')]
        had_del_def, started_del_def = isempty(rem_lines) ? (false, false) :
            _extract_deleted_defs!(rem_lines, rel, changed_syms, reasons)
        if c_new == 0 && had_del_def && started_del_def
            continue
        end
        if isempty(defs) || h_start < defs[1].line
            push!(reasons, "E5_top_level_edit:" * rel)
            continue
        end
        matched_any = false
        for i in eachindex(defs)
            d = defs[i]
            span_end = i < length(defs) ? defs[i + 1].line - 1 : typemax(Int)
            if !(h_stop < d.line || h_start > span_end)
                matched_any = true
                push!(changed_syms, d.name)
                _check_sniper_def_guards!(d, reasons)
            end
        end
        matched_any || push!(reasons, "E5_top_level_edit:" * rel)
    end
end

"""
    sniper_tests(root=default; base_ref=nothing, head_ref="HEAD", changed_files=nothing,
                 max_depth=4, max_blast_ratio=0.40, probe_dir=get(ENV, "PALETTE_PROBE_DIR", nothing)) -> SniperPlan
    sniper_tests(g::CodeGraph; ...) -> SniperPlan

Compute a fail-closed impact-directed verification plan (`mode === :sniper` or `:full`)
by mapping git diff hunks (or explicit `changed_files`) through `Pharos.impact`,
`Pharos.references`, and reverse `include` edges to affected `test/**/*.jl` files.
"""
function sniper_tests(
    g::CodeGraph;
    base_ref::Union{Nothing, AbstractString}=nothing,
    head_ref::AbstractString="HEAD",
    changed_files::Union{Nothing, AbstractVector{<:AbstractString}}=nothing,
    max_depth::Int=4,
    max_blast_ratio::Real=0.40,
    probe_dir::Union{Nothing, AbstractString}=get(ENV, "PALETTE_PROBE_DIR", nothing),
)::SniperPlan
    max_depth >= 1 || throw(ArgumentError("max_depth must be >= 1, got $(max_depth)"))
    0.0 < Float64(max_blast_ratio) <= 1.0 ||
        throw(ArgumentError("max_blast_ratio must lie in (0, 1], got $(max_blast_ratio)"))

    r = g.root
    h_ref = String(head_ref)
    b_ref = base_ref === nothing ? "" : String(base_ref)
    reasons = String[]

    occursin(r"^v\d+\.\d+\.\d+", h_ref) && push!(reasons, "E7_release_tag:" * h_ref)

    git_info = _resolve_git_dirs(r)
    git_prefix = git_info === nothing ? "" : _git_prefix(r; git_info=git_info)

    diff_hunks = Dict{String, Vector{Tuple{Int, Int, Int, Vector{String}}}}()
    deleted_files = String[]
    cfiles = String[]
    diff_files = String[]
    if changed_files !== nothing
        cfiles = sort!(unique!(String[_norm_relpath(String(p)) for p in changed_files]))
        if base_ref !== nothing && !isempty(strip(b_ref))
            dres = _git_sniper_diff(r, b_ref, h_ref, git_prefix, reasons)
            diff_hunks = dres.hunks
            deleted_files = dres.deleted
            diff_files = dres.files
            cset = Set{String}(cfiles)
            for df in dres.files
                df in cset || push!(reasons, "E5_changed_files_incomplete:" * df)
            end
        end
    elseif base_ref === nothing || isempty(strip(b_ref))
        push!(reasons, "E1_missing_base_ref")
    else
        dres = _git_sniper_diff(r, b_ref, h_ref, git_prefix, reasons)
        cfiles = dres.files
        deleted_files = dres.deleted
        diff_hunks = dres.hunks
        diff_files = dres.files
    end

    if base_ref !== nothing && !isempty(strip(b_ref)) && h_ref != "WORKTREE"
        head_sha = _git_rev_parse(r, "HEAD")
        href_sha = _git_rev_parse(r, h_ref)
        if isempty(head_sha) || isempty(href_sha) || head_sha != href_sha
            push!(reasons, "E5_head_ref_mismatch:" * h_ref)
        end
        dirty_wt = _git_dirty_paths(r, git_prefix)
        if dirty_wt === nothing
            push!(reasons, "E5_dirty_worktree_for_head_ref")
        else
            for rel in sort!(collect(dirty_wt))
                _is_doc_or_ignored_file(rel) && continue
                push!(reasons, "E5_dirty_worktree_for_head_ref:" * rel)
            end
        end
    end

    for df in deleted_files
        _is_doc_or_ignored_file(df) || push!(reasons, "E5_deleted_file:" * df)
    end
    pkg_entrypoint = _read_pkg_entrypoint_rel(r)
    for rel in cfiles
        _is_critical_full_file(rel, pkg_entrypoint) && push!(reasons, "E2_critical_or_non_julia_file:" * rel)
    end

    all_tests = sort!(String[
        _norm_relpath(rel) for rel in keys(g.files)
        if startswith(_norm_relpath(rel), "test/") && endswith(rel, ".jl") && _norm_relpath(rel) != "test/runtests.jl"
    ])

    changed_syms = Set{String}()
    direct_tests = Set{String}()
    non_test_sources = String[]
    changed_jl = Set{String}()

    for rel in cfiles
        _is_doc_or_ignored_file(rel) && continue
        endswith(rel, ".jl") || continue
        push!(changed_jl, rel)
        if startswith(rel, "test/") && rel != "test/runtests.jl"
            push!(direct_tests, rel)
        elseif !startswith(rel, "test/")
            push!(non_test_sources, rel)
        end
        _map_sniper_hunks!(g, rel, get(diff_hunks, rel, nothing), changed_syms, reasons)
    end

    blast_files = Set{String}(changed_jl)
    for sym in sort!(collect(changed_syms))
        imp = impact(g, sym; max_depth=max_depth, all=true, timeout_s=10.0)
        imp.timed_out && push!(reasons, "E5_impact_timeout:" * sym)
        imp.truncated && push!(reasons, "E5_impact_truncated:" * sym)
        for af in imp.affected_files
            push!(blast_files, _norm_relpath(af))
        end
        for rf in references(g, sym; match=:exact)
            push!(blast_files, _norm_relpath(rf.file))
        end
    end

    # Reverse include closure (e.g., src/sub.jl included by src/Main.jl or test/runner.jl)
    # Skip test/*.jl -> test/runtests.jl driver edges so sniper stays surgical when only a wave file is impacted.
    rev_inc = Dict{String, Vector{String}}()
    for (p, fe) in g.files
        np = _norm_relpath(p)
        for inc in fe.includes
            target = _resolve_include_rel(np, inc)
            (np == "test/runtests.jl" && startswith(target, "test/")) && continue
            push!(get!(rev_inc, target, String[]), np)
        end
    end
    q_inc = collect(blast_files)
    while !isempty(q_inc)
        cur = pop!(q_inc)
        for parent in get(rev_inc, cur, String[])
            if !(parent in blast_files)
                push!(blast_files, parent)
                push!(q_inc, parent)
            end
        end
    end

    if "test/runtests.jl" in blast_files
        push!(reasons, "E5_inline_runtests_impacted")
    end

    sniper_tests_list = sort!(collect(union(
        direct_tests,
        Set{String}(p for p in blast_files if startswith(p, "test/") && endswith(p, ".jl") && p != "test/runtests.jl"),
    )))

    if (!isempty(non_test_sources) || any(f -> !_is_doc_or_ignored_file(f), cfiles)) && isempty(sniper_tests_list)
        push!(reasons, "E6_zero_mapped_tests")
    end
    blast_ratio = isempty(all_tests) ?
        (isempty(sniper_tests_list) ? 0.0 : 1.0) :
        length(sniper_tests_list) / length(all_tests)
    if !isempty(all_tests) && blast_ratio > Float64(max_blast_ratio)
        push!(reasons, "E6_blast_ratio_exceeded:$(round(blast_ratio; digits=3))>$(max_blast_ratio)")
    end

    unique!(reasons)
    mode = isempty(reasons) ? :sniper : :full
    selected_julia = mode === :full ? copy(all_tests) : sniper_tests_list
    rust_targets = _rust_targets_for_files(cfiles)
    probes = if probe_dir !== nothing && isdir(String(probe_dir))
        pdir = String(probe_dir)
        sort!(String[joinpath(pdir, f) for f in readdir(pdir) if endswith(f, ".jl")])
    else
        String[]
    end

    has_e(pref) = any(x -> startswith(x, pref), reasons)
    checks = String[
        "E1_base=$(has_e("E1_") ? "escalated" : "pass")",
        "E2_deps_critical=$(has_e("E2_") ? "escalated" : "pass")",
        "E3_macro_eval_overlay=$(has_e("E3_") ? "escalated" : "pass")",
        "E4_struct_or_foreign=$(has_e("E4_") ? "escalated" : "pass")",
        "E5_parse_toplevel_timeout=$(has_e("E5_") ? "escalated" : "pass")",
        "E6_blast_ratio=$(has_e("E6_") ? "escalated" : "pass")",
        "E7_release_tag=$(has_e("E7_") ? "escalated" : "pass")",
    ]

    return SniperPlan(
        mode,
        r,
        b_ref,
        h_ref,
        cfiles,
        sort!(collect(changed_syms)),
        sort!(collect(blast_files)),
        selected_julia,
        rust_targets,
        all_tests,
        probes,
        blast_ratio,
        reasons,
        checks,
    )
end

function sniper_tests(
    root::AbstractString=_default_summary_root();
    base_ref::Union{Nothing, AbstractString}=nothing,
    head_ref::AbstractString="HEAD",
    changed_files::Union{Nothing, AbstractVector{<:AbstractString}}=nothing,
    max_depth::Int=4,
    max_blast_ratio::Real=0.40,
    probe_dir::Union{Nothing, AbstractString}=get(ENV, "PALETTE_PROBE_DIR", nothing),
)::SniperPlan
    g = codegraph(String(root); use_cache=true)
    return sniper_tests(g; base_ref, head_ref, changed_files, max_depth, max_blast_ratio, probe_dir)
end

"""
    find_callers_across(g::CodeGraph, sym; path_prefix="", match=:exact) -> Vector{Tuple{String, Int, String}}

Return sorted unique `(file, line, caller)` tuples calling `sym` across `g`.
"""
function find_callers_across(g::CodeGraph, sym::Union{AbstractString, Symbol};
                             path_prefix::AbstractString="", match::Symbol=:exact)
    hits = callers(g, sym; path_prefix, match)
    out = Tuple{String, Int, String}[]
    seen = Set{Tuple{String, Int, String}}()
    for (path, c) in hits
        tup = (_norm_relpath(path), c.line, c.caller)
        tup in seen && continue
        push!(seen, tup)
        push!(out, tup)
    end
    return sort!(out)
end

const _DUPES_DEFAULT_KINDS = (:function, :struct, :fn, :class, :macro, :type, :trait, :enum)

"""
    dupes(g::CodeGraph; min_copies=2, kinds=_DUPES_DEFAULT_KINDS, path_prefix="", unique_files_only=true)

Bloat-hunter helper returning both duplicate symbol definitions (`duplicate_symbols`)
and identical-content duplicate files grouped by SHA-256 (`duplicate_files`) with at
least `min_copies` occurrences. When `unique_files_only=true`, same-file multi-dispatch
methods are ignored so only cross-file duplicates are reported.
"""
function dupes(gs::AbstractVector{CodeGraph};
               min_copies::Int=2,
               kinds=_DUPES_DEFAULT_KINDS,
               path_prefix::AbstractString="",
               unique_files_only::Bool=true)
    min_copies >= 2 || throw(ArgumentError("min_copies must be >= 2, got $(min_copies)"))
    kind_set = Set{Symbol}(kinds)
    prefix = _norm_relpath(path_prefix)

    SymLoc = NamedTuple{(:root, :file, :line, :location, :kind), Tuple{String, String, Int, String, Symbol}}
    sym_groups = Dict{Tuple{Symbol, String}, Vector{SymLoc}}()

    FileLoc = NamedTuple{(:root, :file, :bytes), Tuple{String, String, Int}}
    sha_groups = Dict{String, Vector{FileLoc}}()

    for g in gs
        for (path, e) in g.files
            _prefix_match(path, prefix) || continue
            norm_p = _norm_relpath(path)
            if !isempty(e.sha256)
                fvec = get!(Vector{FileLoc}, sha_groups, e.sha256)
                push!(fvec, (root=g.root, file=norm_p, bytes=Int(round(e.stamp[2]))))
            end
            for d in e.definitions
                d.kind in kind_set || continue
                cat = _dup_kind_category(d.kind)
                locs = get!(Vector{SymLoc}, sym_groups, (cat, d.name))
                push!(locs, (
                    root=g.root,
                    file=norm_p,
                    line=d.line,
                    location="$(norm_p):$(d.line)",
                    kind=d.kind,
                ))
            end
        end
    end

    DupSym = NamedTuple{(:name, :kind, :count, :file_count, :locations), Tuple{String, Symbol, Int, Int, Vector{SymLoc}}}
    dup_syms = DupSym[]
    for ((cat, name), locs) in sym_groups
        sort!(locs; by=l -> (l.root, l.file, l.line))
        n_files = length(unique((l.root, l.file) for l in locs))
        n_effective = unique_files_only ? n_files : length(locs)
        n_effective >= min_copies || continue
        push!(dup_syms, (name=name, kind=cat, count=length(locs), file_count=n_files, locations=locs))
    end
    sort!(dup_syms; by=t -> (-t.file_count, -t.count, string(t.kind), t.name))

    DupFile = NamedTuple{(:sha256, :count, :bytes, :files), Tuple{String, Int, Int, Vector{String}}}
    dup_files = DupFile[]
    multi_root = length(gs) > 1
    for (sha, fvec) in sha_groups
        unique_entries = unique((fl.root, fl.file, fl.bytes) for fl in fvec)
        length(unique_entries) >= min_copies || continue
        paths = sort!(String[multi_root ? joinpath(r, f) : f for (r, f, _) in unique_entries])
        n_bytes = unique_entries[1][3]
        push!(dup_files, (sha256=sha, count=length(paths), bytes=n_bytes, files=paths))
    end
    sort!(dup_files; by=t -> (-t.count, isempty(t.files) ? "" : t.files[1], t.sha256))

    return (
        min_copies=min_copies,
        duplicate_symbols=dup_syms,
        duplicate_files=dup_files,
    )
end

dupes(g::CodeGraph; kwargs...) = dupes(CodeGraph[g]; kwargs...)

const _DUP_DEFAULT_KINDS = (:function, :struct, :fn, :enum)

function _dup_kind_category(k::Symbol)
    k === :fn && return :function
    return k
end

"""
    find_duplicates(g::CodeGraph; kinds=(:function, :struct, :fn, :enum), path_prefix="", across_files=true)
    find_duplicates(gs::AbstractVector{CodeGraph}; kinds=(:function, :struct, :fn, :enum), path_prefix="", across_files=true)

Report duplicate function/struct/enum names across files or repos with exact locations.
Returns NamedTuples `(name, kind, count, locations)` where each entry in `locations`
is `(root, file, line, location, kind)`.
"""
function find_duplicates(gs::AbstractVector{CodeGraph};
                         kinds=_DUP_DEFAULT_KINDS,
                         path_prefix::AbstractString="",
                         across_files::Bool=true)
    res = dupes(gs; min_copies=2, kinds=kinds, path_prefix=path_prefix, unique_files_only=across_files)
    Loc = NamedTuple{(:root, :file, :line, :location, :kind), Tuple{String, String, Int, String, Symbol}}
    out = NamedTuple{(:name, :kind, :count, :locations), Tuple{String, Symbol, Int, Vector{Loc}}}[
        (name=item.name, kind=item.kind, count=item.count, locations=item.locations)
        for item in res.duplicate_symbols
    ]
    return sort!(out; by=t -> (-t.count, string(t.kind), t.name))
end

find_duplicates(g::CodeGraph; kwargs...) = find_duplicates(CodeGraph[g]; kwargs...)

const _PHAROS_HELP_TEXT = """
Pharos — Palette's Persistent Multi-Language Code Graph (Julia, Python, Rust, WGSL)

1. Binding & Inspecting Graphs
  Palette.codegraph(root=active)   / Api.codegraph(...)   Build or incrementally refresh cached CodeGraph (dir or single file).
  Pharos.codegraph(root; use_cache=true, exclude=DEFAULT_EXCLUDE)  Sub-second disk-cached graph builder.
  Palette.use_codegraph!(g_or_root)/ Api.use_codegraph!(.) Bind external graph/root as active default graph.
  Palette.codegraph!(root)         / Api.codegraph!(root) Alias to bind external worktree/repo as active graph.
  Palette.codegraph!(nothing)                             Reset active graph root back to WORKSPACE_ROOT[].
  Pharos.refresh!(g; files=nothing, full=false)           Re-scan changed files only (stamp + SHA-256 + git).
  Pharos.refresh!()                                       Refresh active or last CodeGraph.
  Pharos.summary(target=nothing; max_files=50)            Compact overview: (root, file_count, symbol_count, files).
  Pharos.digest(g)                                        SHA-256 over sorted path + file hashes.
  Pharos.source_files(root; exclude=DEFAULT_EXCLUDE)      Sorted tracked + untracked source paths under root.

2. Querying Definitions, Callers & References
  Api.definitions(name; graph=nothing, root=nothing, path_prefix="", match=:exact, snippet_lines=0)
      Pass `snippet_lines=N` (e.g. `8`) to include source lines alongside `(file, line, kind, name)`.
  Api.callers(name; graph=nothing, root=nothing, path_prefix="", match=:exact)      # also (g, name)
  Pharos.find_callers_across(g, sym; path_prefix="", match=:exact)                  # sorted (file, line, caller) tuples
  Api.locate(name; graph=nothing, root=nothing, path_prefix="", match=:exact)       # abs_path:line via g.root
  Api.references(name; graph=nothing, root=nothing, path_prefix="", match=:exact, kind=nothing, exts=nothing)
      Index & query field accesses (`.rev_full`, `x.field`) and symbol/call reads with file/line/context.
      Prefixing with `.` (e.g. `".rev_full"`) restricts to `:field` accesses.
  Api.grep_defs(pattern; graph=nothing, root=nothing, path_prefix="", exts=nothing, ignorecase=false, match=:substring)
      Structured `(file, line, kind, name)` search across Julia/Python/Rust/WGSL.
  Api.fields(struct_name; graph=nothing, root=nothing, path_prefix="", match=:exact)
      Return all indexed fields, types, and hygiene issues for matching Julia struct(s).
  Api.callgraph(fn_name; graph=nothing, root=nothing, depth=2, direction=:both, path_prefix="", max_nodes=64)
      Bounded BFS caller/callee graph around `fn_name` up to `depth` hops.
  Api.pharos_impact(sym; graph=nothing, root=nothing, max_depth=3, all=false, timeout_s=10.0)
      Fast O(1)-indexed cycle-safe transitive caller blast radius (`total_callers`, `total_files`, `timed_out`, `truncated`).
      Format cleanly via `Pharos.format_impact(res)`.
  Api.check_files(paths; graph=nothing, root=nothing)
      Fast `Meta.parseall` syntax check + targeted `Pharos.refresh!` over edited files.

3. Julia Hygiene & Bloat Auditors
  Pharos.audit_structs(g; path_prefix="") / Api.audit_structs(; graph=nothing, root=nothing, path_prefix="")
      Flag untyped fields, `Any`, `Union{Nothing, Any}`, abstract containers (`Vector{Any}`, `Dict{String, Any}`,
      `Vector{Real}`), and bare abstract fields (`NamedTuple`, `AbstractVector`) with `file:line`, struct, signature.
  Pharos.find_duplicates(gs; kinds=(:function, :struct, :fn), path_prefix="", across_files=true)
      Report duplicate function/struct names across files in one `CodeGraph` or across `Vector{CodeGraph}`.
  Pharos.dupes(g; min_copies=2, unique_files_only=true)
      Bloat-hunter returning both duplicate symbol definitions and identical-file SHA-256 clones.
  Pharos.selftest_security(root="")
      Fast (< 0.5s) verification of symlink snippet refusal, UID-scoped 0o700/0o600 cache perms, and timeout clamp.

4. `FileEntry` Fields (`g.files[relpath]`)
  path::String                      Relative path from `g.root` (forward slashes)
  language::Symbol                  :julia | :python | :rust | :wgsl
  sha256::String                    Hex SHA-256 of indexed file contents
  stamp::NTuple{4,Float64}          (mtime, size, inode, ctime) skip-stamp
  approximate::Bool                 false for AST-parsed (Julia, Python ast); true for line/regex scanners
  definitions::Vector{Definition}   Definition(name, kind, line)
  calls::Vector{Call}               Call(caller, callee, line)
  references::Vector{Reference}     Reference(enclosing, name, kind, line, target)
  includes::Vector{String}          Resolved include(...) paths (folds joinpath(@__DIR__, ...))
  imports::Vector{String}           using / import / use module paths
  struct_fields::Vector{StructFieldInfo}  Extracted Julia struct fields for `audit_structs`
  error::Union{Nothing,String}      Parse error summary, or `nothing`

5. On-Disk Persistence
  Pharos.save_index(g, path=...) / Pharos.load_index(path) / Pharos.load_or_build(root; exclude=DEFAULT_EXCLUDE)
"""

help() = _PHAROS_HELP_TEXT

function _norm_ext_token(x)
    s = lowercase(strip(string(x)))
    isempty(s) && return ""
    s in ("julia", ".julia") && return ".jl"
    s in ("python", ".python") && return ".py"
    s in ("rust", ".rust") && return ".rs"
    s == "wgsl" && return ".wgsl"
    s in ("cuda", ".cuda") && return ".cu"
    return startswith(s, '.') ? s : "." * s
end

function _normalize_exts(exts)
    exts === nothing && return nothing
    out = Set{String}()
    if exts isa Union{AbstractString, Symbol}
        t = _norm_ext_token(exts)
        isempty(t) || push!(out, t)
    else
        for item in exts
            t = _norm_ext_token(item)
            isempty(t) || push!(out, t)
        end
    end
    return out
end

"""
    grep_defs(g::CodeGraph, pattern; path_prefix="", exts=nothing, ignorecase=false, match=:substring)
    grep_defs(pattern; root=nothing, path_prefix="", exts=nothing, ignorecase=false, match=:substring)

Concise structured matches (`(file, line, kind, name)` NamedTuples) for definitions
matching `pattern` (a substring `AbstractString` or `Regex`), optionally filtered
to relative paths matching `path_prefix` (with leading `./` normalized away) and
file extensions/languages `exts` (e.g. `(".rs", ".wgsl")` or `["jl", "wgsl"]`).
"""
function grep_defs(g::CodeGraph, pattern::Union{AbstractString, Regex};
                   path_prefix::AbstractString="", exts=nothing,
                   ignorecase::Bool=false, match::Symbol=:substring)
    out = NamedTuple{(:file, :line, :kind, :name), Tuple{String, Int, Symbol, String}}[]
    prefix = _norm_relpath(path_prefix)
    ext_set = _normalize_exts(exts)
    pred = if pattern isa Regex
        rx = ignorecase ? Regex(pattern.pattern, "i") : pattern
        name -> occursin(rx, name)
    elseif match === :substring
        needle = ignorecase ? lowercase(String(pattern)) : String(pattern)
        name -> occursin(needle, ignorecase ? lowercase(name) : name)
    elseif match === :regex
        rx = ignorecase ? Regex(String(pattern), "i") : Regex(String(pattern))
        name -> occursin(rx, name)
    elseif match in (:exact, :prefix)
        if ignorecase
            p = lowercase(String(pattern))
            if match === :exact
                suf = "." * p
                name -> (ln = lowercase(name); ln == p || endswith(ln, suf))
            else
                name -> (ln = lowercase(name); startswith(ln, p) || startswith(_unqualified_tail(ln), p))
            end
        else
            _matcher(String(pattern), match)
        end
    else
        throw(ArgumentError("unsupported match mode :$match (expected :substring, :exact, :prefix, or :regex)"))
    end
    if pattern isa AbstractString && match === :exact
        idx = _ensure_index!(g)
        tail = String(_unqualified_tail(String(pattern)))
        bucket = ignorecase ? get(idx.defs_lower, lowercase(tail), nothing) : get(idx.defs_exact, tail, nothing)
        if bucket !== nothing
            for (path, d) in bucket
                _prefix_match(path, prefix) || continue
                norm_path = _norm_relpath(path)
                _ext_allowed(norm_path, ext_set) || continue
                pred(d.name) && push!(out, (file=norm_path, line=d.line, kind=d.kind, name=d.name))
            end
        end
        return sort!(out; by=t -> (t.file, t.line, t.name))
    end
    for (path, e) in g.files
        _prefix_match(path, prefix) || continue
        norm_path = _norm_relpath(path)
        _ext_allowed(norm_path, ext_set) || continue
        for d in e.definitions
            pred(d.name) && push!(out, (file=norm_path, line=d.line, kind=d.kind, name=d.name))
        end
    end
    return sort!(out; by=t -> (t.file, t.line, t.name))
end

const _SUMMARY_MODULE_KINDS = (:module, :mod)
const _SUMMARY_TYPE_KINDS = (:struct, :abstract, :primitive, :class, :enum, :trait, :type, :alias)
const _SUMMARY_FUNCTION_KINDS = (:function, :fn, :macro)

function _default_summary_root()
    m = @__MODULE__
    p = parentmodule(m)
    if p !== m && isdefined(p, :default_codegraph_root)
        r = try
            p.default_codegraph_root()
        catch
            ""
        end
        !isempty(r) && isdir(r) && return r
    end
    return pwd()
end

function _summarize_graph(g::CodeGraph; max_files::Int=50)
    max_files >= 0 || throw(ArgumentError("max_files must be non-negative, got $max_files"))
    sorted_paths = sort!(collect(keys(g.files)))
    symbol_count = sum(e -> length(e.definitions), values(g.files); init=0)
    limit = min(max_files, length(sorted_paths))
    files = NamedTuple{(:path, :modules, :types, :functions, :includes)}[]
    sizehint!(files, limit)
    for i in 1:limit
        path = sorted_paths[i]
        e = g.files[path]
        mods = [(name=d.name, line=d.line) for d in e.definitions if d.kind in _SUMMARY_MODULE_KINDS]
        typs = [(name=d.name, kind=d.kind, line=d.line) for d in e.definitions if d.kind in _SUMMARY_TYPE_KINDS]
        fns = [(name=d.name, line=d.line) for d in e.definitions if d.kind in _SUMMARY_FUNCTION_KINDS]
        sort!(mods; by=t -> (t.line, t.name))
        sort!(typs; by=t -> (t.line, t.name))
        sort!(fns; by=t -> (t.line, t.name))
        push!(files, (
            path=_norm_relpath(path),
            modules=mods,
            types=typs,
            functions=fns,
            includes=copy(e.includes),
        ))
    end
    return (
        root=g.root,
        file_count=length(g.files),
        symbol_count=symbol_count,
        files=files,
    )
end

"""
    Pharos.summary(target=nothing; max_files=50)

Refresh or load a `CodeGraph` for `target` (a `CodeGraph`, directory path, or
`nothing`/`""` for the active workspace root) and return a compact structured
overview `(root, file_count, symbol_count, files)` where each file entry lists
`(path, modules, types, functions, includes)` with line numbers.
"""
function summary(g::CodeGraph; max_files::Int=50)
    refresh!(g)
    return _summarize_graph(g; max_files)
end

function summary(target::Union{Nothing, AbstractString}=nothing; max_files::Int=50)
    if target === nothing || isempty(strip(String(target)))
        m = @__MODULE__
        p = parentmodule(m)
        if p !== m && isdefined(p, :codegraph)
            r = _default_summary_root()
            g = try
                p.codegraph(r)
            catch e
                _rethrow_fatal(e)
                codegraph(r)
            end
            return _summarize_graph(g; max_files)
        end
        return _summarize_graph(codegraph(_default_summary_root()); max_files)
    end
    return _summarize_graph(codegraph(String(target)); max_files)
end

"sha256 hex over the sorted \"path sha\" lines of every entry."
function digest(g::CodeGraph)
    lines = sort!(["$(path) $(e.sha256)" for (path, e) in g.files])
    return _sha256_hex(join(lines, "\n"))
end

function _pharos_private_root()
    m = @__MODULE__
    p = parentmodule(m)
    if p !== m && isdefined(p, :private_lab_root)
        return try
            p.private_lab_root()
        catch
            nothing
        end
    end
    for key in ("PALETTE_PRIVATE_DIR", "PALETTE_HOME")
        raw = strip(get(ENV, key, ""))
        isempty(raw) || return abspath(expanduser(raw))
    end
    return nothing
end

function _current_euid()::UInt32
    return Sys.isunix() ? ccall(:geteuid, UInt32, ()) : UInt32(0)
end

function _ensure_private_tmp_cache_dir!(base_tmp::AbstractString=tempdir())::Union{String, Nothing}
    uid = _current_euid()
    d = joinpath(String(base_tmp), "palette_pharos_cache_$(uid)")
    if ispath(d) || islink(d)
        st = try
            lstat(d)
        catch e
            _rethrow_fatal(e)
            return nothing
        end
        (!islink(st) && isdir(st)) || return nothing
        if Sys.isunix()
            UInt32(st.uid) == uid || return nothing
            try
                chmod(d, 0o700)
            catch e
                _rethrow_fatal(e)
                return nothing
            end
        end
        return d
    end
    try
        mkpath(d)
        if Sys.isunix()
            chmod(d, 0o700)
            st = lstat(d)
            (!islink(st) && isdir(st) && UInt32(st.uid) == uid) || return nothing
        end
        return d
    catch e
        _rethrow_fatal(e)
        return nothing
    end
end

function _ensure_cache_dir!(dir::AbstractString)
    d = abspath(expanduser(String(dir)))
    priv = _pharos_private_root()
    if priv !== nothing
        m = @__MODULE__
        p = parentmodule(m)
        if p !== m && isdefined(p, :_ensure_private_dir!)
            p._ensure_private_dir!(d)
            return d
        end
        mkpath(d)
        Sys.isunix() && chmod(d, 0o700)
        return d
    end
    mkpath(d)
    Sys.isunix() && chmod(d, 0o700)
    return d
end

"""
    default_index_cache_path(root::AbstractString; exclude=DEFAULT_EXCLUDE) -> String

Returns the default on-disk cache path for `Pharos` index persistence for `root`
(and canonical `exclude` set). When Private Lab isolation (`PALETTE_HOME` /
`PALETTE_PRIVATE_DIR`) is active, strictly stores caches under `<PALETTE_HOME>/pharos/`.
"""
function default_index_cache_path(root::AbstractString; exclude::AbstractVector{<:AbstractString}=DEFAULT_EXCLUDE)
    abs_p = abspath(expanduser(String(root)))
    is_file = isfile(abs_p)
    base_root = is_file ? _normroot(dirname(abs_p)) : _normroot(abs_p)
    norm_ex = _normalize_exclude(exclude)
    key_input = is_file ? replace(normpath(abs_p), '\\' => '/') : base_root
    if norm_ex != _NORM_DEFAULT_EXCLUDE
        key_input = key_input * "\0ex=" * join(norm_ex, "\0")
    end
    key = first(_sha256_hex(key_input), 24)
    priv = _pharos_private_root()
    if priv !== nothing
        custom = strip(get(ENV, "PALETTE_PHAROS_CACHE_DIR", ""))
        base = isempty(custom) ? joinpath(priv, "pharos") : abspath(expanduser(custom))
        r = rstrip(abspath(priv), '/')
        (base == r || startswith(base, r * "/")) ||
            error("private lab containment violation: Pharos cache dir ($base) escapes PALETTE_HOME ($r)")
        return joinpath(base, "index_$(key).jls")
    end
    custom = strip(get(ENV, "PALETTE_PHAROS_CACHE_DIR", ""))
    if !isempty(custom)
        return joinpath(abspath(expanduser(custom)), "index_$(key).jls")
    end
    m = @__MODULE__
    p = parentmodule(m)
    if p !== m && isdefined(p, :STATE_DIR)
        sd = try
            p.STATE_DIR[]
        catch e
            _rethrow_fatal(e)
            ""
        end
        if !isempty(sd)
            return joinpath(sd, "pharos", "index_$(key).jls")
        end
    end
    return joinpath(base_root, ".palette", "pharos_index_$(key).jls")
end

function _can_write_cache_path(cpath::AbstractString)::Bool
    dir = dirname(abspath(String(cpath)))
    probe = dir
    while !ispath(probe)
        parent = dirname(probe)
        parent == probe && return false
        probe = parent
    end
    isdir(probe) || return false
    try
        tmp = joinpath(probe, ".pharos_write_probe_" * string(getpid()) * "_" * string(rand(UInt32)))
        open(tmp, "w") do io
            write(io, UInt8(0))
        end
        rm(tmp; force=true)
        return true
    catch e
        _rethrow_fatal(e)
        return false
    end
end

const _INDEX_MAGIC = (0x50, 0x48, 0x41, 0x52, 0x4f, 0x53, 0x00, UInt8(INDEX_CACHE_FORMAT))

mutable struct _BinCursor
    data::Vector{UInt8}
    pos::Int
    ok::Bool
end

@inline _bin_wu8(io::IOBuffer, x::UInt8) = write(io, x)
@inline _bin_wu32(io::IOBuffer, x::Integer) = write(io, htol(UInt32(x)))
@inline _bin_wi64(io::IOBuffer, x::Integer) = write(io, htol(Int64(x)))
@inline _bin_wf64(io::IOBuffer, x::Float64) = write(io, htol(x))

@inline function _bin_wstr(io::IOBuffer, s::String)
    _bin_wu32(io, ncodeunits(s))
    isempty(s) || write(io, codeunits(s))
    return nothing
end
@inline _bin_wstr(io::IOBuffer, s::AbstractString) = _bin_wstr(io, String(s))

@inline function _bin_intern!(tbl::Vector{String}, idx::Dict{String, UInt32}, s::String)::UInt32
    isempty(s) && return UInt32(0)
    return get!(idx, s) do
        push!(tbl, s)
        UInt32(length(tbl))
    end
end
@inline _bin_intern!(tbl::Vector{String}, idx::Dict{String, UInt32}, s::AbstractString) = _bin_intern!(tbl, idx, String(s))

@inline _bin_wstr_id(io::IOBuffer, tbl::Vector{String}, idx::Dict{String, UInt32}, s::AbstractString) =
    _bin_wu32(io, _bin_intern!(tbl, idx, s))
@inline _bin_wsym_id(io::IOBuffer, tbl::Vector{String}, idx::Dict{String, UInt32}, s::Symbol) =
    _bin_wu32(io, _bin_intern!(tbl, idx, String(s)))

function _bin_wlast_val(io::IOBuffer, tbl::Vector{String}, idx::Dict{String, UInt32}, v)
    if v === nothing
        _bin_wu8(io, 0x00)
    elseif v isa Bool
        _bin_wu8(io, 0x03)
        _bin_wu8(io, v ? 0x01 : 0x00)
    elseif v isa Integer
        _bin_wu8(io, 0x01)
        _bin_wi64(io, Int64(v))
    elseif v isa Float64
        _bin_wu8(io, 0x02)
        _bin_wf64(io, v)
    elseif v isa AbstractString
        _bin_wu8(io, 0x04)
        _bin_wstr_id(io, tbl, idx, v)
    elseif v isa Symbol
        _bin_wu8(io, 0x05)
        _bin_wsym_id(io, tbl, idx, v)
    elseif v isa AbstractVector
        _bin_wu8(io, 0x06)
        _bin_wu32(io, length(v))
        for item in v
            _bin_wstr_id(io, tbl, idx, item isa AbstractString ? item : "")
        end
    else
        _bin_wu8(io, 0x00)
    end
end

function _encode_codegraph(g::CodeGraph)::Vector{UInt8}
    tbl = String[]
    idx = Dict{String, UInt32}()
    body = IOBuffer()

    _bin_wstr_id(body, tbl, idx, g.root)
    _bin_wstr_id(body, tbl, idx, g.git_head)
    _bin_wsym_id(body, tbl, idx, g.fs_type)

    _bin_wu32(body, length(g.dirs))
    for (k, v) in g.dirs
        _bin_wstr_id(body, tbl, idx, k)
        _bin_wf64(body, v)
    end

    _bin_wu32(body, length(g.untracked))
    for u in g.untracked
        _bin_wstr_id(body, tbl, idx, u)
    end

    _bin_wu32(body, length(g.last))
    for (k, v) in g.last
        _bin_wstr_id(body, tbl, idx, k)
        _bin_wlast_val(body, tbl, idx, v)
    end

    _bin_wu32(body, length(g.files))
    for (k, fe) in g.files
        _bin_wstr_id(body, tbl, idx, k)
        _bin_wstr_id(body, tbl, idx, fe.path)
        _bin_wsym_id(body, tbl, idx, fe.language)
        _bin_wstr_id(body, tbl, idx, fe.sha256)
        _bin_wf64(body, fe.stamp[1])
        _bin_wf64(body, fe.stamp[2])
        _bin_wf64(body, fe.stamp[3])
        _bin_wf64(body, fe.stamp[4])
        _bin_wu8(body, fe.approximate ? 0x01 : 0x00)

        _bin_wu32(body, length(fe.definitions))
        for d in fe.definitions
            _bin_wstr_id(body, tbl, idx, d.name)
            _bin_wsym_id(body, tbl, idx, d.kind)
            _bin_wi64(body, d.line)
        end

        _bin_wu32(body, length(fe.calls))
        for cl in fe.calls
            _bin_wstr_id(body, tbl, idx, cl.caller)
            _bin_wstr_id(body, tbl, idx, cl.callee)
            _bin_wi64(body, cl.line)
        end

        _bin_wu32(body, length(fe.references))
        for rf in fe.references
            _bin_wstr_id(body, tbl, idx, rf.enclosing)
            _bin_wstr_id(body, tbl, idx, rf.name)
            _bin_wsym_id(body, tbl, idx, rf.kind)
            _bin_wi64(body, rf.line)
            _bin_wstr_id(body, tbl, idx, rf.target)
        end

        _bin_wu32(body, length(fe.includes))
        for inc in fe.includes
            _bin_wstr_id(body, tbl, idx, inc)
        end

        _bin_wu32(body, length(fe.imports))
        for imp in fe.imports
            _bin_wstr_id(body, tbl, idx, imp)
        end

        _bin_wu32(body, length(fe.struct_fields))
        for sf in fe.struct_fields
            _bin_wstr_id(body, tbl, idx, sf.struct_name)
            _bin_wstr_id(body, tbl, idx, sf.field_name)
            _bin_wstr_id(body, tbl, idx, sf.signature)
            _bin_wi64(body, sf.line)
            if sf.issue === nothing
                _bin_wu8(body, 0x00)
            else
                _bin_wu8(body, 0x01)
                _bin_wsym_id(body, tbl, idx, sf.issue)
            end
            _bin_wstr_id(body, tbl, idx, sf.type_expr)
            _bin_wu32(body, length(sf.type_symbols))
            for ts in sf.type_symbols
                _bin_wstr_id(body, tbl, idx, ts)
            end
        end

        if fe.error === nothing
            _bin_wu8(body, 0x00)
        else
            _bin_wu8(body, 0x01)
            _bin_wstr_id(body, tbl, idx, fe.error)
        end
    end

    gmeta = get(_GIT_STAT_CACHE, g, nothing)
    if gmeta === nothing
        _bin_wu8(body, 0x00)
    else
        _bin_wu8(body, 0x01)
        _bin_wu8(body, gmeta.clean_verified ? 0x01 : 0x00)
        _bin_wf64(body, gmeta.verified_at)
        for v in gmeta.index_stamp
            _bin_wf64(body, v)
        end
        for ig in gmeta.ignore_stamps
            for v in ig
                _bin_wf64(body, v)
            end
        end
    end

    body_bytes = take!(body)
    io = IOBuffer()
    for b in _INDEX_MAGIC
        _bin_wu8(io, b)
    end
    _bin_wu32(io, length(tbl))
    for s in tbl
        _bin_wstr(io, s)
    end
    write(io, body_bytes)
    return take!(io)
end

@inline function _bin_ru8(c::_BinCursor)::UInt8
    c.ok || return 0x00
    p = c.pos
    if p > length(c.data)
        c.ok = false
        return 0x00
    end
    c.pos = p + 1
    return @inbounds c.data[p]
end

@inline function _bin_ru32(c::_BinCursor)::UInt32
    c.ok || return UInt32(0)
    p = c.pos
    if p + 3 > length(c.data)
        c.ok = false
        return UInt32(0)
    end
    @inbounds v = UInt32(c.data[p]) |
                 (UInt32(c.data[p + 1]) << 8) |
                 (UInt32(c.data[p + 2]) << 16) |
                 (UInt32(c.data[p + 3]) << 24)
    c.pos = p + 4
    return v
end

@inline function _bin_ru64(c::_BinCursor)::UInt64
    c.ok || return UInt64(0)
    p = c.pos
    if p + 7 > length(c.data)
        c.ok = false
        return UInt64(0)
    end
    @inbounds v = UInt64(c.data[p]) |
                 (UInt64(c.data[p + 1]) << 8) |
                 (UInt64(c.data[p + 2]) << 16) |
                 (UInt64(c.data[p + 3]) << 24) |
                 (UInt64(c.data[p + 4]) << 32) |
                 (UInt64(c.data[p + 5]) << 40) |
                 (UInt64(c.data[p + 6]) << 48) |
                 (UInt64(c.data[p + 7]) << 56)
    c.pos = p + 8
    return v
end

@inline _bin_ri64(c::_BinCursor)::Int64 = reinterpret(Int64, _bin_ru64(c))
@inline _bin_rf64(c::_BinCursor)::Float64 = reinterpret(Float64, _bin_ru64(c))

@inline function _bin_rcount(c::_BinCursor, min_bytes::Int=1)::Int
    n = Int(_bin_ru32(c))
    c.ok || return 0
    rem = length(c.data) - c.pos + 1
    if n < 0 || (min_bytes > 0 && n > rem ÷ min_bytes)
        c.ok = false
        return 0
    end
    return n
end

function _bin_rstr_raw(c::_BinCursor)::String
    n = Int(_bin_ru32(c))
    c.ok || return ""
    p = c.pos
    if n < 0 || p + n - 1 > length(c.data)
        c.ok = false
        return ""
    end
    n == 0 && return ""
    data = c.data
    s = GC.@preserve data unsafe_string(pointer(data, p), n)
    if !isvalid(s)
        c.ok = false
        return ""
    end
    c.pos = p + n
    return s
end

@inline function _bin_rtbl_str(c::_BinCursor, tbl::Vector{String})::String
    id = _bin_ru32(c)
    c.ok || return ""
    id == 0 && return ""
    if id > UInt32(length(tbl))
        c.ok = false
        return ""
    end
    return @inbounds tbl[Int(id)]
end

@inline function _bin_rtbl_sym(c::_BinCursor, tbl::Vector{String}, syms::Vector{Union{Nothing, Symbol}})::Symbol
    id = _bin_ru32(c)
    c.ok || return Symbol("")
    id == 0 && return Symbol("")
    if id > UInt32(length(tbl))
        c.ok = false
        return Symbol("")
    end
    idx = Int(id)
    @inbounds s = syms[idx]
    if s === nothing
        @inbounds s = Symbol(tbl[idx])
        @inbounds syms[idx] = s
    end
    return s::Symbol
end

function _bin_rtbl_str_vec(c::_BinCursor, tbl::Vector{String})::Vector{String}
    n = _bin_rcount(c, 4)
    out = Vector{String}(undef, n)
    for i in 1:n
        out[i] = _bin_rtbl_str(c, tbl)
        c.ok || return out
    end
    return out
end

function _decode_codegraph(data::Vector{UInt8}; expected_root::Union{Nothing, AbstractString}=nothing)::Union{Nothing, CodeGraph}
    length(data) >= length(_INDEX_MAGIC) || return nothing
    for (i, b) in enumerate(_INDEX_MAGIC)
        @inbounds data[i] == b || return nothing
    end
    c = _BinCursor(data, length(_INDEX_MAGIC) + 1, true)
    nstrs = _bin_rcount(c, 4)
    c.ok || return nothing
    tbl = Vector{String}(undef, nstrs)
    for i in 1:nstrs
        tbl[i] = _bin_rstr_raw(c)
        c.ok || return nothing
    end
    syms = Vector{Union{Nothing, Symbol}}(nothing, nstrs)

    root = _bin_rtbl_str(c, tbl)
    c.ok || return nothing
    if expected_root !== nothing && _normroot(root) != _normroot(expected_root)
        return nothing
    end
    git_head = _bin_rtbl_str(c, tbl)
    fs_type = _bin_rtbl_sym(c, tbl, syms)
    c.ok || return nothing

    ndirs = _bin_rcount(c, 12)
    dirs = Dict{String,Float64}()
    sizehint!(dirs, ndirs)
    for _ in 1:ndirs
        k = _bin_rtbl_str(c, tbl)
        dirs[k] = _bin_rf64(c)
        c.ok || return nothing
    end

    nuntracked = _bin_rcount(c, 4)
    untracked = Set{String}()
    sizehint!(untracked, nuntracked)
    for _ in 1:nuntracked
        push!(untracked, _bin_rtbl_str(c, tbl))
        c.ok || return nothing
    end

    nlast = _bin_rcount(c, 5)
    last = Dict{String,Any}()
    sizehint!(last, nlast)
    for _ in 1:nlast
        k = _bin_rtbl_str(c, tbl)
        tag = _bin_ru8(c)
        val::Any = if tag == 0x00
            nothing
        elseif tag == 0x01
            Int(_bin_ri64(c))
        elseif tag == 0x02
            _bin_rf64(c)
        elseif tag == 0x03
            _bin_ru8(c) != 0x00
        elseif tag == 0x04
            _bin_rtbl_str(c, tbl)
        elseif tag == 0x05
            _bin_rtbl_sym(c, tbl, syms)
        elseif tag == 0x06
            _bin_rtbl_str_vec(c, tbl)
        else
            c.ok = false
            nothing
        end
        c.ok || return nothing
        last[k] = val
    end

    nfiles = _bin_rcount(c, 66)
    files = Dict{String,FileEntry}()
    sizehint!(files, nfiles)
    for _ in 1:nfiles
        key = _bin_rtbl_str(c, tbl)
        fpath = _bin_rtbl_str(c, tbl)
        lang = _bin_rtbl_sym(c, tbl, syms)
        sha = _bin_rtbl_str(c, tbl)
        s1 = _bin_rf64(c)
        s2 = _bin_rf64(c)
        s3 = _bin_rf64(c)
        s4 = _bin_rf64(c)
        approx = _bin_ru8(c) != 0x00
        c.ok || return nothing

        ndefs = _bin_rcount(c, 16)
        defs = Vector{Definition}(undef, ndefs)
        for i in 1:ndefs
            defs[i] = Definition(_bin_rtbl_str(c, tbl), _bin_rtbl_sym(c, tbl, syms), Int(_bin_ri64(c)))
            c.ok || return nothing
        end

        ncalls = _bin_rcount(c, 16)
        calls = Vector{Call}(undef, ncalls)
        for i in 1:ncalls
            calls[i] = Call(_bin_rtbl_str(c, tbl), _bin_rtbl_str(c, tbl), Int(_bin_ri64(c)))
            c.ok || return nothing
        end

        nrefs = _bin_rcount(c, 24)
        refs = Vector{Reference}(undef, nrefs)
        for i in 1:nrefs
            refs[i] = Reference(_bin_rtbl_str(c, tbl), _bin_rtbl_str(c, tbl), _bin_rtbl_sym(c, tbl, syms), Int(_bin_ri64(c)), _bin_rtbl_str(c, tbl))
            c.ok || return nothing
        end

        incs = _bin_rtbl_str_vec(c, tbl)
        imps = _bin_rtbl_str_vec(c, tbl)
        c.ok || return nothing

        nsf = _bin_rcount(c, 29)
        sfs = Vector{StructFieldInfo}(undef, nsf)
        for i in 1:nsf
            sn = _bin_rtbl_str(c, tbl)
            fn = _bin_rtbl_str(c, tbl)
            sig = _bin_rtbl_str(c, tbl)
            ln = Int(_bin_ri64(c))
            has_issue = _bin_ru8(c)
            iss = if has_issue == 0x00
                nothing
            elseif has_issue == 0x01
                _bin_rtbl_sym(c, tbl, syms)
            else
                c.ok = false
                nothing
            end
            texpr = _bin_rtbl_str(c, tbl)
            tsyms = _bin_rtbl_str_vec(c, tbl)
            c.ok || return nothing
            sfs[i] = StructFieldInfo(sn, fn, sig, ln, iss, texpr, tsyms)
        end

        has_err = _bin_ru8(c)
        err = if has_err == 0x00
            nothing
        elseif has_err == 0x01
            _bin_rtbl_str(c, tbl)
        else
            c.ok = false
            nothing
        end
        c.ok || return nothing

        files[key] = FileEntry(fpath, lang, sha, (s1, s2, s3, s4), approx, defs, calls, refs, incs, imps, sfs, err)
    end

    has_gm = _bin_ru8(c)
    c.ok || return nothing
    gm_clean = false
    gm_idx = (-1.0, -1.0, -1.0, -1.0)
    gm_ig = ((-1.0, -1.0, -1.0, -1.0), (-1.0, -1.0, -1.0, -1.0), (-1.0, -1.0, -1.0, -1.0))
    if has_gm == 0x01
        cv_b = _bin_ru8(c)
        (cv_b == 0x00 || cv_b == 0x01) || return nothing
        gm_clean = cv_b == 0x01
        gm_verified_at = _bin_rf64(c)
        gm_idx = (_bin_rf64(c), _bin_rf64(c), _bin_rf64(c), _bin_rf64(c))
        ig1 = (_bin_rf64(c), _bin_rf64(c), _bin_rf64(c), _bin_rf64(c))
        ig2 = (_bin_rf64(c), _bin_rf64(c), _bin_rf64(c), _bin_rf64(c))
        ig3 = (_bin_rf64(c), _bin_rf64(c), _bin_rf64(c), _bin_rf64(c))
        gm_ig = (ig1, ig2, ig3)
        c.ok || return nothing
    elseif has_gm != 0x00
        return nothing
    end

    (c.ok && c.pos == length(data) + 1) || return nothing
    g = CodeGraph(root, files, last, dirs, git_head, untracked, fs_type)
    if has_gm == 0x01
        info = _resolve_git_dirs(root)
        if info !== nothing
            _GIT_STAT_CACHE[g] = _GitStatMeta(info.git_dir, info.common_dir, info.git_prefix, gm_idx, gm_ig, gm_clean, gm_verified_at)
        end
    end
    return g
end

"""
    save_index(g::CodeGraph, path::AbstractString = default_index_cache_path(g.root)) -> String

Atomically persists `g` to `path` (with `0o600` file permissions) so future
sessions can reload it and incrementally `refresh!` unchanged files in milliseconds.
"""
function save_index(g::CodeGraph, path::AbstractString=default_index_cache_path(g.root))
    dest = abspath(expanduser(String(path)))
    _ensure_cache_dir!(dirname(dest))
    tmp = dest * ".tmp." * string(getpid()) * "." * string(rand(UInt32))
    bytes = _encode_codegraph(g)
    try
        open(tmp, "w") do io
            write(io, bytes)
        end
        Sys.isunix() && chmod(tmp, 0o600)
        Base.Filesystem.rename(tmp, dest)
        Sys.isunix() && chmod(dest, 0o600)
    catch
        rm(tmp; force=true)
        rethrow()
    end
    return dest
end

"""
    load_index(path::AbstractString; expected_root=nothing) -> Union{Nothing, CodeGraph}

Loads a previously saved `CodeGraph` from `path`. Returns `nothing` if the file
is missing, corrupt, from an incompatible format, or for a different `expected_root`.
"""
function load_index(path::AbstractString; expected_root::Union{Nothing, AbstractString}=nothing)
    src = abspath(expanduser(String(path)))
    isfile(src) || return nothing
    bytes = try
        read(src)
    catch e
        _rethrow_fatal(e)
        return nothing
    end
    return _decode_codegraph(bytes; expected_root=expected_root)
end

"""
    load_or_build(root::AbstractString; cache_path=nothing, save::Bool=true, files=nothing, exclude=DEFAULT_EXCLUDE) -> CodeGraph

Reloads a cached `CodeGraph` from `cache_path` (defaulting to
`default_index_cache_path(root; exclude=exclude)`) and validates `(file_relpath,
mtime, filesize, sha256)` via `refresh!(g)` so unchanged files skip re-parsing in
milliseconds. Falls back to a fresh `CodeGraph` on cache miss or config change.
"""
function load_or_build(
    root::AbstractString;
    cache_path::Union{Nothing, AbstractString}=nothing,
    save::Bool=true,
    files=nothing,
    exclude::AbstractVector{<:AbstractString}=DEFAULT_EXCLUDE,
)
    spec = _validate_target(root)
    norm_ex = _normalize_exclude(exclude)
    eff_files = if files !== nothing
        out_f = String[]
        for f in files
            nf = _clean_relpath_under_root(spec.root, String(f))
            nf === nothing && throw(ArgumentError("Pharos: file path escapes root $(spec.root): $(f)"))
            push!(out_f, nf)
        end
        sort!(unique!(out_f))
    elseif spec.is_single_file
        String[spec.single_file]
    else
        nothing
    end
    expected_scope = spec.is_single_file ? ("file:" * spec.single_file) : (eff_files === nothing ? "dir" : "explicit")
    expected_explicit = files === nothing ? nothing : eff_files

    cpath = if cache_path !== nothing
        abspath(expanduser(String(cache_path)))
    else
        cand = default_index_cache_path(spec.abs_target; exclude=norm_ex)
        # W8A-P0-1: avoid write-probing on warm reads when cand already exists, and
        # strictly isolate read-only fallback cache under UID-scoped 0o700 non-symlink dir.
        if _pharos_private_root() === nothing && !isfile(cand) && !_can_write_cache_path(cand)
            priv_tmp = _ensure_private_tmp_cache_dir!()
            priv_tmp === nothing ? nothing : joinpath(priv_tmp, basename(cand))
        else
            cand
        end
    end

    cached = cpath === nothing ? nothing : load_index(cpath; expected_root=spec.root)
    if cached !== nothing
        cached_ex_raw = get(cached.last, "exclude", DEFAULT_EXCLUDE)
        cached_ex = _normalize_exclude(cached_ex_raw isa AbstractVector ? cached_ex_raw : DEFAULT_EXCLUDE)
        cached_scope = string(get(cached.last, "scope", "dir"))
        cached_explicit = get(cached.last, "explicit_files", nothing)
        entries_valid = all(
            p -> _clean_relpath_under_root(spec.root, p.first) == p.first &&
                 p.second.path == p.first &&
                 !isempty(p.second.sha256) &&
                 length(p.second.sha256) == 64,
            cached.files,
        )
        if cached_ex == norm_ex && cached_scope == expected_scope && cached_explicit == expected_explicit && entries_valid
            prev_head = cached.git_head
            refresh!(cached; files=eff_files, exclude=norm_ex)
            cached.last["cache_hit"] = true
            cached.last["cache_path"] = cpath
            changed_on_disk = get(cached.last, "reparsed", 0) > 0 ||
                              get(cached.last, "removed", 0) > 0 ||
                              get(cached.last, "hashed", 0) > 0 ||
                              prev_head != cached.git_head
            if save && changed_on_disk && cpath !== nothing
                try
                    save_index(cached, cpath)
                catch e
                    _rethrow_fatal(e)
                end
            end
            return cached
        end
    end
    g = CodeGraph(root; files=files, exclude=norm_ex)
    g.last["cache_hit"] = false
    g.last["cache_path"] = cpath === nothing ? "" : cpath
    if save && cpath !== nothing
        try
            save_index(g, cpath)
        catch e
            _rethrow_fatal(e)
        end
    end
    return g
end

"""
    selftest_security(root::AbstractString="") -> NamedTuple

Run fast (< 0.5s) security & boundary self-checks verifying:
1. Symlinked files never leak source snippets via `definitions(...; snippet_lines=...)` or
   `_read_lines_cached`, and path-traversal paths are rejected.
2. Cache directories (`save_index`, `_ensure_private_tmp_cache_dir!`) enforce non-symlink,
   UID-scoped `0o700` directory and `0o600` file permissions (and refuse symlink cache dirs).
3. Extreme `impact(...; timeout_s=1e20)` deadlines clamp cleanly without `UInt64` overflow.

Runs inside an isolated scratch directory (under `root` if given, or `mktempdir()`),
removes all scratch artifacts in `finally`, and throws `ErrorException` if any check fails.
"""
function selftest_security(root::AbstractString="")
    t0 = time_ns()
    own_base = isempty(strip(String(root)))
    base = own_base ? mktempdir() : abspath(expanduser(String(root)))
    created_base = own_base || !ispath(base)
    created_base && !isdir(base) && mkpath(base)
    isdir(base) || throw(ArgumentError("Pharos.selftest_security: root must be a directory, got $(root)"))
    work = mktempdir(base)
    uid = _current_euid()
    try
        repo = joinpath(work, "repo")
        ext = joinpath(work, "ext")
        cache_dir = joinpath(work, "sec_cache")
        mkpath(joinpath(repo, "src"))
        mkpath(ext)

        secret_path = joinpath(ext, "secret.txt")
        write(secret_path, "PHAROS_SECURITY_SECRET_CANARY\n")

        safe_path = joinpath(repo, "src", "safe.jl")
        write(safe_path, """
        function _selftest_sec_fn(x::Int)
            return x + 1
        end
        """)
        write(joinpath(repo, "src", "caller.jl"), """
        _selftest_sec_caller(x::Int) = _selftest_sec_fn(x) * 2
        """)

        g = CodeGraph(repo)
        hits_plain = definitions(g, "_selftest_sec_fn"; snippet_lines=3)
        (length(hits_plain) == 1 && occursin("return x + 1", hits_plain[1].snippet)) ||
            error("Pharos.selftest_security failed: baseline snippet check failed")

        traversal_blocked = _clean_relpath_under_root(repo, "../../etc/passwd") === nothing &&
                            _clean_relpath_under_root(repo, "/etc/passwd") === nothing
        traversal_blocked || error("Pharos.selftest_security failed: path traversal check failed")

        symlink_refusal = true
        symlink_cache_refused = true
        if Sys.isunix()
            rm(safe_path)
            symlink(secret_path, safe_path)
            hits_sym = definitions(g, "_selftest_sec_fn"; snippet_lines=3)
            raw_sym = _read_lines_cached(g, "src/safe.jl", Dict{String, Vector{String}}())
            symlink_refusal = length(hits_sym) == 1 &&
                              isempty(hits_sym[1].snippet) &&
                              !occursin("CANARY", hits_sym[1].snippet) &&
                              isempty(raw_sym)
            symlink_refusal || error("Pharos.selftest_security failed: symlink snippet leaked or was not refused")

            atk_tmp = joinpath(work, "atk_tmp")
            mkpath(atk_tmp)
            symlink(ext, joinpath(atk_tmp, "palette_pharos_cache_$(uid)"))
            symlink_cache_refused = _ensure_private_tmp_cache_dir!(atk_tmp) === nothing
            symlink_cache_refused || error("Pharos.selftest_security failed: symlink fallback cache dir was not refused")
        end

        cpath = joinpath(cache_dir, "selftest_index.jls")
        saved = save_index(g, cpath)
        reloaded = load_index(saved; expected_root=g.root)
        reloaded !== nothing || error("Pharos.selftest_security failed: saved index reload failed")

        cache_dir_mode = UInt32(0)
        cache_file_mode = UInt32(0)
        if Sys.isunix()
            st_dir = lstat(cache_dir)
            st_file = lstat(saved)
            cache_dir_mode = UInt32(st_dir.mode & 0o777)
            cache_file_mode = UInt32(st_file.mode & 0o777)
            (!islink(st_dir) && isdir(st_dir) && UInt32(st_dir.uid) == uid && cache_dir_mode == 0o700) ||
                error("Pharos.selftest_security failed: cache directory permissions $(string(cache_dir_mode, base=8)) != 700 or uid mismatch")
            (!islink(st_file) && isfile(st_file) && UInt32(st_file.uid) == uid && cache_file_mode == 0o600) ||
                error("Pharos.selftest_security failed: cache file permissions $(string(cache_file_mode, base=8)) != 600 or uid mismatch")

            clean_tmp = joinpath(work, "priv_tmp")
            mkpath(clean_tmp)
            priv_tmp = _ensure_private_tmp_cache_dir!(clean_tmp)
            priv_tmp !== nothing || error("Pharos.selftest_security failed: _ensure_private_tmp_cache_dir! returned nothing")
            st_pt = lstat(priv_tmp)
            pt_mode = UInt32(st_pt.mode & 0o777)
            (!islink(st_pt) && isdir(st_pt) && UInt32(st_pt.uid) == uid && pt_mode == 0o700) ||
                error("Pharos.selftest_security failed: private tmp cache dir failed UID/0o700/non-symlink check")
        end

        res_huge = impact(g, "_selftest_sec_fn"; timeout_s=1e20, max_depth=2)
        timeout_clamp = res_huge.timed_out === false && res_huge.total_callers == 1
        timeout_clamp || error("Pharos.selftest_security failed: impact(timeout_s=1e20) clamp check failed")

        elapsed_s = (time_ns() - t0) / 1.0e9
        return (
            ok=true,
            symlink_refusal=symlink_refusal,
            symlink_cache_refused=symlink_cache_refused,
            traversal_blocked=traversal_blocked,
            cache_dir_mode=cache_dir_mode,
            cache_file_mode=cache_file_mode,
            uid=uid,
            timeout_clamp=timeout_clamp,
            elapsed_s=elapsed_s,
        )
    finally
        rm(work; recursive=true, force=true)
        if own_base
            rm(base; recursive=true, force=true)
        elseif created_base && isdir(base) && isempty(readdir(base))
            rm(base; recursive=true, force=true)
        end
    end
end

function Base.show(io::IO, ::MIME"text/plain", g::CodeGraph)
    for lang in (:julia, :python, :rust, :wgsl)
        fs = [e for e in values(g.files) if e.language === lang]
        nd = sum(e -> length(e.definitions), fs; init=0)
        println(io, rpad(string(lang), 8), length(fs), " files  ", nd, " definitions")
    end
    println(io, "root    ", g.root)
    if isempty(g.last)
        print(io, "last    (no refresh)")
    else
        l = g.last
        print(io, "last    checked=", l["checked"], " hashed=", l["hashed"], " reparsed=", l["reparsed"],
            " removed=", l["removed"], " seconds=", round(l["seconds"]; digits=3))
    end
end

# Julia: walk the Meta.parseall tree.

mutable struct JState
    defs::Vector{Definition}
    calls::Vector{Call}
    refs::Vector{Reference}
    includes::Vector{String}
    imports::Vector{String}
    struct_fields::Vector{StructFieldInfo}
    error::Union{Nothing,String}
end

function _pharos_first_parse_error(@nospecialize ex)
    ex isa Expr || return nothing
    (ex.head === :error || ex.head === :incomplete) && return ex
    for a in ex.args
        sub = _pharos_first_parse_error(a)
        sub !== nothing && return sub
    end
    return nothing
end

function _julia_entry(rel::String, text::String, h::String, stamp::NTuple{4,Float64})
    st = JState(Definition[], Call[], Reference[], String[], String[], StructFieldInfo[], nothing)
    try
        ex = Meta.parseall(text; filename=rel)
        perr = _pharos_first_parse_error(ex)
        if perr !== nothing
            st.error = isempty(perr.args) ? string(perr.head) : string(perr.args[1])
        end
        _jscan!(st, ex, 1, "")
    catch e
        e isa InterruptException && rethrow()
        st.error = sprint(showerror, e)
    end
    return FileEntry(rel, :julia, h, stamp, false, st.defs, st.calls, st.refs, st.includes, st.imports, st.struct_fields, st.error)
end

# Scan x starting at `line`; return the line in effect after x.
function _jscan!(st::JState, x, line::Int, encl::String)::Int
    x isa LineNumberNode && return x.line
    if x isa Symbol
        if x !== :_ && Base.isidentifier(x)
            push!(st.refs, Reference(encl, string(x), :symbol, line, ""))
        end
        return line
    end
    x isa Expr || return line
    a = x.args
    h = x.head
    if h === :error || h === :incomplete
        st.error === nothing && (st.error = isempty(a) ? string(h) : string(a[1]))
        return line
    end
    r = _jspecial!(st, h, a, line, encl)
    r === nothing || return r
    for c in a
        line = _jscan!(st, c, line, encl)
    end
    return line
end

function _expr_target(x)::String
    x isa Symbol && return string(x)
    d = _dotted(x)
    d !== nothing && return d
    if x isa Expr && x.head === :call && !isempty(x.args)
        c = _callee_name(x.args[1])
        c !== nothing && return c * "()"
    end
    return ""
end

function _scan_quote!(st::JState, x, line::Int, encl::String)::Int
    x isa LineNumberNode && return x.line
    x isa Expr || return line
    if x.head === :$
        for c in x.args
            line = _jscan!(st, c, line, encl)
        end
        return line
    end
    for c in x.args
        line = _scan_quote!(st, c, line, encl)
    end
    return line
end

function _scan_assign_lhs!(st::JState, lhs, line::Int, encl::String)::Int
    lhs isa LineNumberNode && return lhs.line
    lhs isa Symbol && return line
    lhs isa Expr || return line
    if lhs.head === :(::)
        length(lhs.args) >= 2 && return _jscan!(st, lhs.args[end], line, encl)
        return line
    elseif lhs.head === :tuple || lhs.head === :parameters
        for c in lhs.args
            line = _scan_assign_lhs!(st, c, line, encl)
        end
        return line
    elseif lhs.head === _DOT || lhs.head === :ref
        return _jscan!(st, lhs, line, encl)
    end
    return line
end

function _scan_param!(st::JState, p, line::Int, encl::String)::Int
    p isa LineNumberNode && return p.line
    p isa Symbol && return line
    p isa Expr || return line
    if p.head === :(::)
        length(p.args) >= 1 && return _jscan!(st, p.args[end], line, encl)
        return line
    elseif p.head === :kw && length(p.args) == 2
        line = _scan_param!(st, p.args[1], line, encl)
        return _jscan!(st, p.args[2], line, encl)
    elseif p.head === :(=) && length(p.args) == 2
        line = _scan_param!(st, p.args[1], line, encl)
        return _jscan!(st, p.args[2], line, encl)
    elseif p.head === :... && length(p.args) == 1
        return _scan_param!(st, p.args[1], line, encl)
    elseif p.head === :parameters || p.head === :tuple || p.head === :block
        for c in p.args
            line = _scan_param!(st, c, line, encl)
        end
        return line
    end
    return line
end

function _scan_sig_annotations!(st::JState, sig, line::Int, encl::String)::Int
    while sig isa Expr && (sig.head === :where || sig.head === :(::)) && !isempty(sig.args)
        if sig.head === :(::) && length(sig.args) >= 2
            line = _jscan!(st, sig.args[2], line, encl)
        elseif sig.head === :where
            for c in sig.args[2:end]
                if c isa Expr && (c.head === :<: || c.head === Symbol(">:")) && length(c.args) == 2
                    line = _jscan!(st, c.args[2], line, encl)
                end
            end
        end
        sig = sig.args[1]
    end
    return line
end

function _scan_for_spec!(st::JState, spec, line::Int, encl::String)::Int
    spec isa LineNumberNode && return spec.line
    spec isa Expr || return line
    if spec.head === :(=) && length(spec.args) == 2
        return _jscan!(st, spec.args[2], line, encl)
    elseif spec.head === :block
        for c in spec.args
            line = _scan_for_spec!(st, c, line, encl)
        end
        return line
    end
    return _jscan!(st, spec, line, encl)
end

function _scan_let_binds!(st::JState, binds, line::Int, encl::String)::Int
    binds isa LineNumberNode && return binds.line
    binds isa Symbol && return line
    binds isa Expr || return line
    if binds.head === :(=) && length(binds.args) == 2
        return _jscan!(st, binds.args[2], line, encl)
    elseif binds.head === :block
        for c in binds.args
            line = _scan_let_binds!(st, c, line, encl)
        end
        return line
    end
    return line
end

# Returns the new line, or nothing when the node is not handled here.
function _jspecial!(st::JState, h::Symbol, a::Vector{Any}, line::Int, encl::String)
    if h === :function && !isempty(a)
        core = _sig_core(a[1])
        name = _def_name(core)
        name === nothing && return nothing
        line = _scan_sig_annotations!(st, a[1], line, name)
        return _jdef!(st, :function, name, core, a[2:end], line, encl)
    elseif h === :(=) && length(a) == 2
        core = _sig_core(a[1])
        if core isa Expr && core.head === :call
            name = _def_name(core)
            if name !== nothing
                line = _scan_sig_annotations!(st, a[1], line, name)
                return _jdef!(st, :function, name, core, [a[2]], line, encl)
            end
        end
        line = _jscan!(st, a[2], line, encl)
        return _scan_assign_lhs!(st, a[1], line, encl)
    elseif h === :macro && !isempty(a)
        core = _sig_core(a[1])
        name = _def_name(core)
        name === nothing && return nothing
        return _jdef!(st, :macro, "@" * name, core, a[2:end], line, encl)
    elseif h === :struct && length(a) == 3
        return _jstruct!(st, a[2], a[3], line)
    elseif (h === :abstract || h === :primitive) && !isempty(a)
        name = _type_name(a[1])
        name === nothing && return nothing
        push!(st.defs, Definition(name, h, line))
        _scan_type_header!(st, a[1], line, name)
        return line
    elseif h === :const && length(a) == 1
        if a[1] isa Expr && a[1].head === :(=) && length(a[1].args) == 2
            for n in _const_names(a[1].args[1])
                push!(st.defs, Definition(n, :const, line))
            end
            return _jscan!(st, a[1].args[2], line, encl)
        end
        return line
    elseif h === :module && length(a) == 3 && a[2] isa Symbol
        name = string(a[2])
        push!(st.defs, Definition(name, :module, line))
        return _jscan!(st, a[3], line, name)
    elseif h === :call && !isempty(a)
        name = _callee_name(a[1])
        if name === nothing
            line = _jscan!(st, a[1], line, encl)
        else
            push!(st.calls, Call(encl, name, line))
            push!(st.refs, Reference(encl, name, :call, line, ""))
            if a[1] isa Expr && a[1].head === _DOT && !isempty(a[1].args)
                _jscan!(st, a[1].args[1], line, encl)
            end
            (name == "include" || endswith(name, ".include")) && _jinclude!(st, a)
            if (name == "getproperty" || endswith(name, ".getproperty")) &&
               length(a) >= 3 && a[3] isa QuoteNode && a[3].value isa Symbol
                push!(st.refs, Reference(encl, string(a[3].value), :field, line, _expr_target(a[2])))
            end
        end
        for c in a[2:end]
            line = _jscan!(st, c, line, encl)
        end
        return line
    elseif h === _DOT && length(a) == 2
        if a[2] isa Expr && a[2].head === :tuple
            name = _callee_name(a[1])
            name === nothing && return nothing
            push!(st.calls, Call(encl, name, line))
            push!(st.refs, Reference(encl, name, :call, line, ""))
            if a[1] isa Expr && a[1].head === _DOT && !isempty(a[1].args)
                _jscan!(st, a[1].args[1], line, encl)
            end
            for c in a[2].args
                line = _jscan!(st, c, line, encl)
            end
            return line
        elseif a[2] isa QuoteNode && a[2].value isa Symbol
            line = _jscan!(st, a[1], line, encl)
            push!(st.refs, Reference(encl, string(a[2].value), :field, line, _expr_target(a[1])))
            return line
        end
        return nothing
    elseif h === :kw && length(a) == 2
        return _jscan!(st, a[2], line, encl)
    elseif h === :tuple
        for c in a
            if c isa Expr && c.head === :(=) && length(c.args) == 2 && c.args[1] isa Symbol
                line = _jscan!(st, c.args[2], line, encl)
            else
                line = _jscan!(st, c, line, encl)
            end
        end
        return line
    elseif h === :-> && length(a) == 2
        line = _scan_param!(st, a[1], line, encl)
        return _jscan!(st, a[2], line, encl)
    elseif h === :for && length(a) == 2
        line = _scan_for_spec!(st, a[1], line, encl)
        return _jscan!(st, a[2], line, encl)
    elseif h === :let && length(a) == 2
        line = _scan_let_binds!(st, a[1], line, encl)
        return _jscan!(st, a[2], line, encl)
    elseif h === :try && !isempty(a)
        line = _jscan!(st, a[1], line, encl)
        for i in 3:length(a)
            line = _jscan!(st, a[i], line, encl)
        end
        return line
    elseif h === :quote
        for c in a
            line = _scan_quote!(st, c, line, encl)
        end
        return line
    elseif h === :macrocall && !isempty(a)
        if _is_macro_name(a[1], "@enum")
            r_enum = _jenum!(st, a, line, encl)
            r_enum === nothing || return r_enum
        end
        mname = _dotted(a[1])
        if mname !== nothing && mname != "@doc"
            push!(st.refs, Reference(encl, mname, :macro, line, ""))
        end
        for c in a[2:end]
            line = _jscan!(st, c, line, encl)
        end
        return line
    elseif h === :local || h === :global
        for c in a
            c isa Expr && (line = _jscan!(st, c, line, encl))
        end
        return line
    elseif h === :export || h === :public
        return line
    elseif h === :using || h === :import
        for c in a
            p = c isa Expr && c.head === :(:) && !isempty(c.args) ? c.args[1] : c
            p isa Expr && p.head === _DOT && push!(st.imports, _modpath(p))
        end
        return line
    end
    return nothing
end

function _is_macro_name(head, target::String)::Bool
    head === Symbol(target) && return true
    head isa GlobalRef && string(head.name) == target && return true
    d = _dotted(head)
    return d !== nothing && (d == target || endswith(d, "." * target))
end

function _enum_header(hdr)
    if hdr isa Symbol
        return (string(hdr), nothing)
    elseif hdr isa Expr && hdr.head === :(::) && length(hdr.args) == 2 && hdr.args[1] isa Symbol
        return (string(hdr.args[1]), hdr.args[2])
    end
    return nothing
end

function _scan_enum_member!(st::JState, item, cur_line::Int, enum_name::String)::Int
    item isa LineNumberNode && return item.line
    item isa String && return cur_line
    if item isa Expr && item.head === :macrocall && !isempty(item.args) && _is_macro_name(item.args[1], "@doc")
        length(item.args) >= 2 && item.args[2] isa LineNumberNode && (cur_line = item.args[2].line)
        return _scan_enum_member!(st, item.args[end], cur_line, enum_name)
    elseif item isa Symbol
        item !== :_ && Base.isidentifier(item) && push!(st.defs, Definition(string(item), :const, cur_line))
        return cur_line
    elseif item isa Expr && item.head === :(=) && length(item.args) == 2 && item.args[1] isa Symbol
        push!(st.defs, Definition(string(item.args[1]), :const, cur_line))
        return _jscan!(st, item.args[2], cur_line, enum_name)
    elseif item isa Expr && item.head === :block
        for sub in item.args
            cur_line = _scan_enum_member!(st, sub, cur_line, enum_name)
        end
        return cur_line
    end
    return _jscan!(st, item, cur_line, enum_name)
end

function _jenum!(st::JState, a::Vector{Any}, line::Int, encl::String)
    enum_line = line
    cur_line = line
    idx = 2
    while idx <= length(a) && a[idx] isa LineNumberNode
        cur_line = a[idx].line
        idx += 1
    end
    idx <= length(a) || return nothing
    parsed = _enum_header(a[idx])
    parsed === nothing && return nothing
    enum_name, type_expr = parsed
    mname = a[1] isa GlobalRef ? string(a[1].name) : _dotted(a[1])
    mname !== nothing && push!(st.refs, Reference(encl, mname, :macro, enum_line, ""))
    push!(st.defs, Definition(enum_name, :enum, enum_line))
    type_expr === nothing || (cur_line = _jscan!(st, type_expr, cur_line, enum_name))
    for k in (idx + 1):length(a)
        cur_line = _scan_enum_member!(st, a[k], cur_line, enum_name)
    end
    return cur_line
end

function _jdef!(st::JState, kind::Symbol, name::String, core, rest, line::Int, encl::String)::Int
    push!(st.defs, Definition(name, kind, line))
    if core isa Expr && core.head === :call
        for c in core.args[2:end]
            line = _scan_param!(st, c, line, name)
        end
    end
    for r in rest
        line = _jscan!(st, r, line, name)
    end
    return line
end

function _type_param_names(hdr)
    params = Set{Symbol}()
    x = hdr
    while x isa Expr && x.head === :<: && !isempty(x.args)
        x = x.args[1]
    end
    if x isa Expr && x.head === :curly
        for arg in x.args[2:end]
            if arg isa Symbol
                push!(params, arg)
            elseif arg isa Expr && arg.head === :<: && !isempty(arg.args) && arg.args[1] isa Symbol
                push!(params, arg.args[1])
            end
        end
    end
    return params
end

function _scan_type_header!(st::JState, hdr, line::Int, encl::String)
    x = hdr
    while x isa Expr && x.head === :<: && length(x.args) == 2
        _jscan!(st, x.args[2], line, encl)
        x = x.args[1]
    end
    if x isa Expr && x.head === :curly
        for arg in x.args[2:end]
            if arg isa Expr && arg.head === :<: && length(arg.args) == 2
                _jscan!(st, arg.args[2], line, encl)
            end
        end
    end
end

function _lookup_base_type(sym::Symbol)
    for mod in (Core, Base)
        if isdefined(mod, sym)
            v = getfield(mod, sym)
            (v isa Type) && return v
        end
    end
    return nothing
end

function _format_type_expr(x)::String
    x isa Symbol && return string(x)
    if x isa Expr && x.head === :curly && !isempty(x.args)
        return _format_type_expr(x.args[1]) * "{" * join((_format_type_expr(c) for c in x.args[2:end]), ", ") * "}"
    elseif x isa Expr && x.head === _DOT && length(x.args) == 2
        d = _dotted(x)
        d !== nothing && return d
    end
    return string(x)
end

function _classify_field_type(texpr, type_params::Set{Symbol})::Tuple{Union{Nothing, Symbol}, Vector{String}}
    if texpr isa Symbol
        texpr in type_params && return (nothing, String[])
        texpr === :Any && return (:any, String[])
        t = _lookup_base_type(texpr)
        if t !== nothing
            return isconcretetype(t) ? (nothing, String[]) : (:bare_abstract, String[])
        end
        return (nothing, String[string(texpr)])
    elseif texpr isa Expr && texpr.head === _DOT
        qname = _dotted(texpr)
        if qname == "Core.Any" || qname == "Base.Any"
            return (:any, String[])
        elseif qname !== nothing && (startswith(qname, "Base.") || startswith(qname, "Core."))
            tail = Symbol(_unqualified_tail(qname))
            t = _lookup_base_type(tail)
            t !== nothing && return (isconcretetype(t) ? (nothing, String[]) : (:bare_abstract, String[]))
            return (nothing, String[])
        elseif qname !== nothing
            return (nothing, String[String(_unqualified_tail(qname))])
        end
        return (nothing, String[])
    elseif texpr isa Expr && texpr.head === :curly && !isempty(texpr.args)
        head_expr = texpr.args[1]
        head_sym = head_expr isa Symbol ? head_expr :
                   (head_expr isa Expr && head_expr.head === _DOT && _dotted(head_expr) !== nothing ?
                    Symbol(_unqualified_tail(_dotted(head_expr))) : nothing)
        if head_sym === :Union
            has_any = false
            has_abs = false
            asyms = String[]
            for arg in texpr.args[2:end]
                iss, syms = _classify_field_type(arg, type_params)
                iss === :any && (has_any = true)
                iss !== nothing && iss !== :any && (has_abs = true)
                append!(asyms, syms)
            end
            has_any && return (:union_any, asyms)
            has_abs && return (:abstract_container, asyms)
            return (nothing, asyms)
        end
        if head_sym !== nothing
            ht = _lookup_base_type(head_sym)
            if ht !== nothing && isabstracttype(Base.unwrap_unionall(ht))
                return (:bare_abstract, String[])
            end
        end
        container_issue = nothing
        asyms = String[]
        if head_sym !== nothing && _lookup_base_type(head_sym) === nothing && !(head_sym in type_params)
            push!(asyms, string(head_sym))
        end
        for arg in texpr.args[2:end]
            if arg isa Integer || arg isa QuoteNode || (arg isa Symbol && arg in type_params)
                continue
            elseif arg isa Expr && arg.head === :tuple && all(x -> x isa QuoteNode, arg.args)
                continue
            elseif arg isa Expr && (arg.head === :<: || arg.head === Symbol(">:"))
                container_issue === nothing && (container_issue = :abstract_container)
                continue
            else
                iss, syms = _classify_field_type(arg, type_params)
                append!(asyms, syms)
                iss !== nothing && container_issue === nothing && (container_issue = :abstract_container)
            end
        end
        return (container_issue, asyms)
    elseif texpr isa Expr && (texpr.head === :where || texpr.head === :<: || texpr.head === Symbol(">:"))
        return (:abstract_container, String[])
    end
    return (nothing, String[])
end

function _jstruct!(st::JState, hdr, body, line::Int)::Int
    sname = _type_name(hdr)
    sname === nothing && return _jscan!(st, body, line, "")
    push!(st.defs, Definition(sname, :struct, line))
    _scan_type_header!(st, hdr, line, sname)
    type_params = _type_param_names(hdr)
    body isa Expr && body.head === :block || return _jscan!(st, body, line, sname)
    cur_line = line
    for raw_item in body.args
        if raw_item isa LineNumberNode
            cur_line = raw_item.line
            continue
        elseif raw_item isa String
            continue
        end
        item = raw_item
        if item isa Expr && item.head === :macrocall && length(item.args) >= 4 &&
           (_dotted(item.args[1]) == "@doc" || (item.args[1] isa GlobalRef && item.args[1].name === Symbol("@doc")))
            item.args[2] isa LineNumberNode && (cur_line = item.args[2].line)
            item = item.args[end]
        end
        is_const = false
        if item isa Expr && item.head === :const && length(item.args) == 1
            is_const = true
            item = item.args[1]
        end
        if item isa Symbol
            sig = (is_const ? "const " : "") * string(item)
            push!(st.struct_fields, StructFieldInfo(sname, string(item), sig, cur_line, :untyped, "", String[]))
        elseif item isa Expr && item.head === :(::) && length(item.args) == 2 && item.args[1] isa Symbol
            fname = string(item.args[1])
            texpr = item.args[2]
            tstr = _format_type_expr(texpr)
            sig = (is_const ? "const " : "") * fname * "::" * tstr
            issue, tsyms = _classify_field_type(texpr, type_params)
            push!(st.struct_fields, StructFieldInfo(sname, fname, sig, cur_line, issue, tstr, tsyms))
            cur_line = _jscan!(st, texpr, cur_line, sname)
        else
            cur_line = _jscan!(st, raw_item, cur_line, sname)
        end
    end
    return cur_line
end

_is_dir_macro(x) = x isa Expr && x.head === :macrocall && !isempty(x.args) &&
    (x.args[1] === Symbol("@__DIR__") ||
     (x.args[1] isa GlobalRef && x.args[1].name === Symbol("@__DIR__")) ||
     (x.args[1] isa Expr && x.args[1].head === _DOT && length(x.args[1].args) == 2 &&
      x.args[1].args[2] == QuoteNode(Symbol("@__DIR__"))))

function _fold_path_parts(ex)::Union{Nothing, Tuple{Bool, Vector{String}}}
    if ex isa String
        isempty(ex) && return nothing
        parts = String[String(p) for p in split(replace(ex, '\\' => '/'), '/') if !isempty(p)]
        return (false, parts)
    elseif _is_dir_macro(ex)
        return (true, String[])
    elseif ex isa Expr && ex.head === :call && !isempty(ex.args)
        fn = _callee_name(ex.args[1])
        fn === nothing && return nothing
        if (fn == "dirname" || endswith(fn, ".dirname")) && length(ex.args) == 2
            sub = _fold_path_parts(ex.args[2])
            sub === nothing && return nothing
            anch, parts = sub
            if isempty(parts)
                return anch ? (true, String[".."]) : nothing
            end
            pop!(parts)
            return (anch, parts)
        elseif (fn == "normpath" || fn == "abspath" || endswith(fn, ".normpath") || endswith(fn, ".abspath")) && length(ex.args) == 2
            return _fold_path_parts(ex.args[2])
        elseif (fn == "joinpath" || endswith(fn, ".joinpath")) && length(ex.args) >= 2
            parts = String[]
            anchored = false
            for (idx, arg) in enumerate(ex.args[2:end])
                sub = _fold_path_parts(arg)
                sub === nothing && return nothing
                arg_anch, arg_parts = sub
                if idx == 1 && arg_anch
                    anchored = true
                elseif arg_anch
                    return nothing
                end
                append!(parts, arg_parts)
            end
            return (anchored, parts)
        end
    end
    return nothing
end

function _const_fold_include_path(ex)::Union{Nothing, String}
    ex isa String && return (isempty(ex) ? nothing : ex)
    res = _fold_path_parts(ex)
    res === nothing && return nothing
    _, parts = res
    isempty(parts) && return nothing
    norm = String[]
    for p in parts
        p == "." && continue
        if p == ".." && !isempty(norm) && norm[end] != ".."
            pop!(norm)
        else
            push!(norm, p)
        end
    end
    isempty(norm) && return nothing
    return join(norm, "/")
end

function _jinclude!(st::JState, a::Vector{Any})
    length(a) in (2, 3) || return
    p = _const_fold_include_path(a[end])
    p === nothing || push!(st.includes, p)
end

# Strip where clauses and return annotations down to the signature core.
function _sig_core(x)
    while x isa Expr && (x.head === :where || x.head === :(::)) && !isempty(x.args)
        x = x.args[1]
    end
    return x
end

function _def_name(c)
    c isa Expr && c.head === :call && !isempty(c.args) && return _callee_name(c.args[1])
    return _dotted(c)
end

function _callee_name(x)
    if x isa Expr && x.head === :curly && !isempty(x.args)
        return _callee_name(x.args[1])
    end
    return _dotted(x)
end

function _dotted(x)
    x isa Symbol && return string(x)
    if x isa Expr && x.head === _DOT && length(x.args) == 2
        l = _dotted(x.args[1])
        r = x.args[2] isa QuoteNode ? x.args[2].value : x.args[2]
        return l !== nothing && r isa Symbol ? l * "." * string(r) : nothing
    end
    return nothing
end

function _type_name(x)
    while x isa Expr && (x.head === :<: || x.head === :curly) && !isempty(x.args)
        x = x.args[1]
    end
    return x isa Symbol ? string(x) : nothing
end

function _const_names(x)
    x isa Symbol && return String[string(x)]
    x isa Expr && x.head === :(::) && !isempty(x.args) && return _const_names(x.args[1])
    if x isa Expr && x.head === :tuple
        return reduce(vcat, (_const_names(c) for c in x.args); init=String[])
    end
    return String[]
end

function _modpath(p::Expr)
    dots = count(x -> x === _DOT, p.args)
    names = String[string(x isa QuoteNode ? x.value : x) for x in p.args if x !== _DOT && (x isa Symbol || x isa QuoteNode)]
    return repeat(".", dots) * join(names, ".")
end

# Python: one python3 -I subprocess per refresh, falling back to a regex scan.

# stdin: one absolute path per line. stdout: "<index>\tD\tname\tkind\tline",
# "<index>\tR\tenclosing\tname\tkind\tline\ttarget", "<index>\tI\tmodule" or "<index>\tE\tmessage".
const _PY_SCRIPT = """
import ast, sys

paths = sys.stdin.read().split('\\n')
w = sys.stdout.write
fn_types = (ast.FunctionDef, ast.AsyncFunctionDef)

def attr_target(val):
    parts = []
    cur = val
    while isinstance(cur, ast.Attribute):
        parts.append(cur.attr)
        cur = cur.value
    if isinstance(cur, ast.Name):
        parts.append(cur.id)
        return '.'.join(reversed(parts))
    return ''

def scan_expr(node, encl, i, out):
    for sub in ast.walk(node):
        st = type(sub)
        if st is ast.Attribute:
            tgt = attr_target(sub.value)
            out.append(f"{i}\\tR\\t{encl}\\t{sub.attr}\\tfield\\t{sub.lineno}\\t{tgt}\\n")
        elif st is ast.Name and isinstance(sub.ctx, ast.Load):
            out.append(f"{i}\\tR\\t{encl}\\t{sub.id}\\tsymbol\\t{sub.lineno}\\t\\n")

def scan_stmts(stmts, prefix, i, out):
    encl = prefix[:-1] if prefix.endswith('.') else prefix
    for st in stmts:
        t = type(st)
        if t in fn_types:
            name = prefix + st.name
            out.append(f"{i}\\tD\\t{name}\\tfunction\\t{st.lineno}\\n")
            for dec in st.decorator_list:
                scan_expr(dec, encl, i, out)
            scan_stmts(st.body, name + ".", i, out)
        elif t is ast.ClassDef:
            name = prefix + st.name
            out.append(f"{i}\\tD\\t{name}\\tclass\\t{st.lineno}\\n")
            for b in st.bases:
                scan_expr(b, encl, i, out)
            scan_stmts(st.body, name + ".", i, out)
        elif t is ast.Import:
            for a in st.names:
                out.append(f"{i}\\tI\\t{a.name}\\n")
        elif t is ast.ImportFrom:
            out.append(f"{i}\\tI\\t{'.' * st.level + (st.module or '')}\\n")
        elif t is ast.If or t is ast.While or t is ast.For or t is ast.AsyncFor:
            if hasattr(st, 'test'):
                scan_expr(st.test, encl, i, out)
            if hasattr(st, 'iter'):
                scan_expr(st.iter, encl, i, out)
            scan_stmts(st.body, prefix, i, out)
            st.orelse and scan_stmts(st.orelse, prefix, i, out)
        elif t is ast.Try or t is getattr(ast, 'TryStar', ast.Try):
            scan_stmts(st.body, prefix, i, out)
            for h in st.handlers:
                scan_stmts(h.body, prefix, i, out)
            st.orelse and scan_stmts(st.orelse, prefix, i, out)
            st.finalbody and scan_stmts(st.finalbody, prefix, i, out)
        elif t is ast.With or t is ast.AsyncWith:
            for item in st.items:
                scan_expr(item.context_expr, encl, i, out)
            scan_stmts(st.body, prefix, i, out)
        elif hasattr(ast, 'Match') and t is ast.Match:
            scan_expr(st.subject, encl, i, out)
            for c in st.cases:
                scan_stmts(c.body, prefix, i, out)
        else:
            scan_expr(st, encl, i, out)

for i, p in enumerate(paths):
    if not p:
        continue
    try:
        with open(p, 'rb') as f:
            tree = ast.parse(f.read(), filename=p)
    except Exception as e:
        w('%d\\tE\\t%s\\n' % (i, ' '.join((type(e).__name__ + ': ' + str(e)).split())))
        continue
    out = []
    if tree and hasattr(tree, 'body'):
        scan_stmts(tree.body, '', i, out)
    w(''.join(out))
"""

# One record per path, or nothing when python3 is missing, fails or times out.
function _python_extract(abs_paths::Vector{String})
    Sys.which("python3") === nothing && return nothing
    proc = try
        open(pipeline(`python3 -I -c $(_PY_SCRIPT)`, stderr=devnull), "r+")
    catch
        return nothing
    end
    timer = Timer(_ -> kill(proc), PY_TIMEOUT)
    out = try
        write(proc.in, join(abs_paths, '\n'))
        close(proc.in)
        read(proc.out, String)
    catch
        ""
    end
    wait(proc)
    close(timer)
    success(proc) || return nothing
    recs = [(Definition[], Reference[], String[], Ref{Union{Nothing,String}}(nothing)) for _ in abs_paths]
    for line in eachsplit(out, '\n'; keepempty=false)
        f = split(line, '\t')
        length(f) >= 3 || continue
        idx = parse(Int, f[1]) + 1
        1 <= idx <= length(recs) || continue
        defs, refs, imports, err = recs[idx]
        if f[2] == "D" && length(f) >= 5
            push!(defs, Definition(f[3], Symbol(f[4]), parse(Int, f[5])))
        elseif f[2] == "R" && length(f) >= 7
            push!(refs, Reference(f[3], f[4], Symbol(f[5]), parse(Int, f[6]), f[7]))
        elseif f[2] == "I"
            push!(imports, f[3])
        elseif f[2] == "E"
            err[] = f[3]
        end
    end
    return recs
end

_python_entry(rel::String, (defs, refs, imports, err), h::String, stamp::NTuple{4,Float64}) =
    FileEntry(rel, :python, h, stamp, false, defs, Call[], refs, String[], imports, StructFieldInfo[], err[])

const _PY_DEF = r"^\s*(async\s+)?def\s+(\w+)"
const _PY_CLASS = r"^\s*class\s+(\w+)"
const _PY_IMPORT = r"^\s*(?:from|import)\s+([\w.]+)"

function _python_regex_entry(rel::String, text::String, h::String, stamp::NTuple{4,Float64})
    defs = Definition[]
    imports = String[]
    for (i, line) in enumerate(split(text, '\n'))
        if (m = match(_PY_DEF, line)) !== nothing
            push!(defs, Definition(String(m.captures[2]), :function, i))
        elseif (m = match(_PY_CLASS, line)) !== nothing
            push!(defs, Definition(String(m.captures[1]), :class, i))
        end
        (m = match(_PY_IMPORT, line)) !== nothing && push!(imports, String(m.captures[1]))
    end
    return FileEntry(rel, :python, h, stamp, true, defs, Call[], Reference[], String[], imports, StructFieldInfo[], nothing)
end

# Shared comment stripper (// and nested /* ... */) preserving line numbers 1-to-1.
function _strip_c_comments(text::AbstractString; support_strings::Bool=false)::String
    s = String(text)
    buf = IOBuffer()
    i = firstindex(s)
    n = ncodeunits(s)
    block_depth = 0
    while i <= n
        c = s[i]
        nxt_i = nextind(s, i)
        if block_depth > 0
            if c == '*' && nxt_i <= n && s[nxt_i] == '/'
                write(buf, "  ")
                block_depth -= 1
                i = nextind(s, nxt_i)
            elseif c == '/' && nxt_i <= n && s[nxt_i] == '*'
                write(buf, "  ")
                block_depth += 1
                i = nextind(s, nxt_i)
            elseif c == '\n'
                write(buf, '\n')
                i = nxt_i
            else
                write(buf, ' ')
                i = nxt_i
            end
            continue
        end
        if c == '/' && nxt_i <= n
            c2 = s[nxt_i]
            if c2 == '/'
                while i <= n && s[i] != '\n'
                    i = nextind(s, i)
                end
                continue
            elseif c2 == '*'
                write(buf, "  ")
                block_depth = 1
                i = nextind(s, nxt_i)
                continue
            end
        end
        if support_strings
            if c == 'r' && (i == 1 || !(isletter(s[prevind(s, i)]) || isdigit(s[prevind(s, i)]) || s[prevind(s, i)] == '_'))
                j = nxt_i
                hashes = 0
                while j <= n && s[j] == '#'
                    hashes += 1
                    j = nextind(s, j)
                end
                if j <= n && s[j] == '"'
                    write(buf, SubString(s, i, j))
                    i = nextind(s, j)
                    while i <= n
                        ch = s[i]
                        write(buf, ch)
                        if ch == '"'
                            k = nextind(s, i)
                            matched = 0
                            while matched < hashes && k <= n && s[k] == '#'
                                write(buf, '#')
                                matched += 1
                                k = nextind(s, k)
                            end
                            if matched == hashes
                                i = k
                                break
                            end
                        end
                        i = nextind(s, i)
                    end
                    continue
                end
            elseif c == '"'
                write(buf, '"')
                i = nxt_i
                escaped = false
                while i <= n
                    ch = s[i]
                    write(buf, ch)
                    i = nextind(s, i)
                    if escaped
                        escaped = false
                    elseif ch == '\\'
                        escaped = true
                    elseif ch == '"'
                        break
                    end
                end
                continue
            elseif c == '\'' && nxt_i <= n
                if s[nxt_i] == '\\'
                    k1 = nextind(s, nxt_i)
                    k2 = k1 <= n ? nextind(s, k1) : n + 1
                    if k2 <= n && s[k2] == '\''
                        write(buf, SubString(s, i, k2))
                        i = nextind(s, k2)
                        continue
                    end
                else
                    k1 = nextind(s, nxt_i)
                    if k1 <= n && s[k1] == '\''
                        write(buf, SubString(s, i, k1))
                        i = nextind(s, k1)
                        continue
                    end
                end
            end
        end
        write(buf, c)
        i = nxt_i
    end
    return String(take!(buf))
end

function _skip_balanced(s::AbstractString, open_idx::Int, open_c::Char, close_c::Char; allow_strings::Bool=false)
    i = nextind(s, open_idx)
    n = ncodeunits(s)
    depth = 1
    in_str = false
    escaped = false
    while i <= n && depth > 0
        c = s[i]
        if allow_strings && in_str
            if escaped
                escaped = false
            elseif c == '\\'
                escaped = true
            elseif c == '"'
                in_str = false
            end
        elseif allow_strings && c == '"'
            in_str = true
        elseif c == open_c
            depth += 1
        elseif c == close_c
            depth -= 1
        end
        i = nextind(s, i)
    end
    return depth == 0 ? i : nothing
end

function _strip_rust_attrs(line::AbstractString)
    s = lstrip(line)
    while startswith(s, "#[")
        after = _skip_balanced(s, nextind(s, firstindex(s)), '[', ']'; allow_strings=true)
        after === nothing && return s
        s = lstrip(SubString(s, after))
    end
    return s
end

function _match_rust_impl(line::AbstractString)
    m = match(r"^\s*(?:unsafe\s+)?impl\b(.*)$", line)
    m === nothing && return nothing
    rest = lstrip(m.captures[1])
    if startswith(rest, "<")
        after = _skip_balanced(rest, firstindex(rest), '<', '>')
        after === nothing && return nothing
        rest = lstrip(SubString(rest, after))
    end
    m2 = match(r"^([^{;]+?)(?:\s*\bwhere\b.*|\s*\{.*|\s*;.*)?$", rest)
    m2 === nothing && return nothing
    target = strip(String(m2.captures[1]))
    return isempty(target) ? nothing : target
end

# Rust: line-based approximation with nested comment & attribute handling.

const _RS_ITEM = r"^\s*(?:pub(?:\([^)]*\))?\s+)?(?:(?:async|unsafe|const|extern(?:\s+\"[^\"]*\")?)\s+)*(fn|struct|enum|trait|mod|type|const|static|union)\s+(?:r#)?([A-Za-z_][A-Za-z0-9_]*)"
const _RS_MACRO = r"^\s*macro_rules!\s*([A-Za-z_][A-Za-z0-9_]*)"
const _RS_USE = r"^\s*(?:pub(?:\([^)]*\))?\s+)?use\s+([^;]+);"
const _RS_KIND = Dict("fn" => :fn, "struct" => :struct, "union" => :struct, "enum" => :enum,
    "trait" => :trait, "mod" => :mod, "type" => :type, "const" => :const, "static" => :static)

const _DOT_FIELD_SCAN = r"(?<![0-9.])([A-Za-z_][A-Za-z0-9_]*)\.([A-Za-z_][A-Za-z0-9_]*)\b"

function _rust_entry(rel::String, text::String, h::String, stamp::NTuple{4,Float64})
    defs = Definition[]
    refs = Reference[]
    imports = String[]
    cleaned = _strip_c_comments(text; support_strings=true)
    for (i, raw_line) in enumerate(split(cleaned, '\n'))
        line = _strip_rust_attrs(raw_line)
        isempty(line) && continue
        if (m = match(_RS_ITEM, line)) !== nothing
            push!(defs, Definition(String(m.captures[2]), _RS_KIND[String(m.captures[1])], i))
        elseif (impl_target = _match_rust_impl(line)) !== nothing
            push!(defs, Definition(impl_target, :impl, i))
        elseif (m = match(_RS_MACRO, line)) !== nothing
            push!(defs, Definition(String(m.captures[1]), :macro, i))
        end
        (m = match(_RS_USE, line)) !== nothing && push!(imports, strip(String(m.captures[1])))
        for fm in eachmatch(_DOT_FIELD_SCAN, replace(raw_line, r"\"(?:\\.|[^\"\\])*\"" => "\"\""))
            push!(refs, Reference("", String(fm.captures[2]), :field, i, String(fm.captures[1])))
        end
    end
    return FileEntry(rel, :rust, h, stamp, true, defs, Call[], refs, String[], imports, StructFieldInfo[], nothing)
end

# WGSL: module-scope extraction with nested comment, attribute, and brace-depth tracking.

function _strip_wgsl_attrs(line::AbstractString)
    s = lstrip(line)
    while startswith(s, "@")
        m = match(r"^@[A-Za-z_][A-Za-z0-9_]*(.*)$", s)
        m === nothing && break
        rest = lstrip(m.captures[1])
        if startswith(rest, "(")
            after = _skip_balanced(rest, firstindex(rest), '(', ')')
            after === nothing && return s
            rest = lstrip(SubString(rest, after))
        end
        s = rest
    end
    return s
end

const _WGSL_DECL = r"^(fn|struct|var|const|override|alias)\b(?:\s*<[^>]*>)?\s+([A-Za-z_][A-Za-z0-9_]*)\b"
const _WGSL_KIND = Dict(
    "fn" => :fn,
    "struct" => :struct,
    "var" => :var,
    "const" => :const,
    "override" => :override,
    "alias" => :alias,
)

function _wgsl_entry(rel::String, text::String, h::String, stamp::NTuple{4,Float64})
    defs = Definition[]
    refs = Reference[]
    cleaned = _strip_c_comments(text; support_strings=false)
    brace_depth = 0
    for (i, raw_line) in enumerate(split(cleaned, '\n'))
        start_depth = brace_depth
        brace_depth = max(0, brace_depth + count(==('{'), raw_line) - count(==('}'), raw_line))
        for fm in eachmatch(_DOT_FIELD_SCAN, raw_line)
            push!(refs, Reference("", String(fm.captures[2]), :field, i, String(fm.captures[1])))
        end
        start_depth == 0 || continue
        line = _strip_wgsl_attrs(raw_line)
        isempty(line) && continue
        if (m = match(_WGSL_DECL, line)) !== nothing
            push!(defs, Definition(String(m.captures[2]), _WGSL_KIND[String(m.captures[1])], i))
        end
    end
    return FileEntry(rel, :wgsl, h, stamp, true, defs, Call[], refs, String[], String[], StructFieldInfo[], nothing)
end

# C / C-header / CUDA (.c, .h, .cu, .cuh, .hpp): approximate linear-time extraction reusing _strip_c_comments.
const _C_INCLUDE = r"^\s*#\s*include\s+[<\"]([^>\"]+)[>\"]"
const _C_DEFINE = r"^\s*#\s*define\s+([A-Za-z_][A-Za-z0-9_]*)\b"
const _C_TYPE_DECL = r"^(?:typedef\s+)?(struct|enum|union)\s+([A-Za-z_][A-Za-z0-9_]*)\b"
const _C_TYPEDEF_OPEN = r"^typedef\s+(struct|enum|union)\b"
const _C_TYPEDEF_CLOSE = r"\}\s*([A-Za-z_][A-Za-z0-9_]*)\s*;"
const _C_NON_FN_KW = Set(["if", "for", "while", "switch", "return", "sizeof", "typeof", "alignof", "else", "do", "case", "catch", "typedef", "__launch_bounds__", "__attribute__", "__declspec", "decltype"])
const _C_ARROW_SCAN = r"(?<![0-9.])([A-Za-z_][A-Za-z0-9_]*)->([A-Za-z_][A-Za-z0-9_]*)\b"
const _C_STR_LITERAL = r"\"(?:\\.|[^\"\\])*\""
const _C_IDENT_RE = r"^[A-Za-z_][A-Za-z0-9_]*$"

function _c_strip_fn_decorators(s::AbstractString)::String
    out = String(s)
    out = replace(out, r"\bextern\s+\"[^\"]*\"\s*" => "")
    out = replace(out, r"\btemplate\s*<[^>]*>\s*" => "")
    out = replace(out, r"\b__launch_bounds__\s*\([^)]*\)\s*" => "")
    out = replace(out, r"\b__attribute__\s*\(\([^)]*\)\)\s*" => "")
    out = replace(out, r"\b__declspec\s*\([^)]*\)\s*" => "")
    return String(strip(out))
end

# Scan forward from `(line_idx, open_paren_pos)` across `stripped_lines` to find the
# matching `)` and determine whether this is a function definition (`{` follows) or a
# prototype (`;` follows). Returns `true` iff `{` is found before `;`.
function _c_is_fn_definition(stripped_lines::Vector{String}, start_line::Int, open_idx::Int)::Bool
    depth = 0
    n = length(stripped_lines)
    max_lookahead = min(n, start_line + 25)
    after_close = false
    for li in start_line:max_lookahead
        ln = stripped_lines[li]
        k = (li == start_line) ? open_idx : firstindex(ln)
        while k <= lastindex(ln)
            ch = ln[k]
            if !after_close
                if ch == '('
                    depth += 1
                elseif ch == ')'
                    depth -= 1
                    depth == 0 && (after_close = true)
                end
            else
                if ch == '{'
                    return true
                elseif ch == ';'
                    return false
                end
            end
            k = nextind(ln, k)
        end
    end
    return false
end

function _c_extract_fn_name(line::AbstractString, prev_type_ok::Bool)::Union{Nothing, Tuple{String, Int}}
    clean = _c_strip_fn_decorators(line)
    isempty(clean) && return nothing
    # Find the first '(' not preceded by function-pointer syntax like `(*fp)(`
    lp = findfirst('(', clean)
    lp === nothing && return nothing
    prefix = strip(lp > firstindex(clean) ? clean[1:prevind(clean, lp)] : "")
    isempty(prefix) && return nothing
    # Reject assignments/initializers (`int (*fp)(...) = ...` or `auto x = foo(...)`)
    occursin('=', prefix) && return nothing
    toks = split(prefix)
    isempty(toks) && return nothing
    raw_name = lstrip(String(toks[end]), ('*', '&'))
    # Handle C++ qualified names like `Cls::method` -> keep `method`
    if occursin("::", raw_name)
        raw_name = String(last(split(raw_name, "::")))
    end
    occursin(_C_IDENT_RE, raw_name) || return nothing
    raw_name in _C_NON_FN_KW && return nothing
    # Require either a return-type token on this line OR a return-type-only previous line
    has_ret_here = length(toks) >= 2 || startswith(toks[end], '*') || startswith(toks[end], '&')
    (has_ret_here || prev_type_ok) || return nothing
    return (raw_name, lp)
end

function _c_entry(rel::String, text::String, h::String, stamp::NTuple{4,Float64})
    defs = Definition[]
    refs = Reference[]
    imports = String[]
    cleaned = _strip_c_comments(text; support_strings=true)
    raw_lines = split(cleaned, '\n')
    stripped_lines = String[replace(ln, _C_STR_LITERAL => "\"\"") for ln in raw_lines]
    brace_depth = 0
    prev_type_ok = false
    typedef_kind::Union{Nothing, Symbol} = nothing
    typedef_depth = -1
    for (i, raw_line) in enumerate(raw_lines)
        start_depth = brace_depth
        stripped_str = stripped_lines[i]
        brace_depth = max(0, brace_depth + count(==('{'), stripped_str) - count(==('}'), stripped_str))
        if (m = match(_C_INCLUDE, raw_line)) !== nothing
            push!(imports, String(m.captures[1]))
            prev_type_ok = false
        elseif (m = match(_C_DEFINE, raw_line)) !== nothing
            push!(defs, Definition(String(m.captures[1]), :macro, i))
            prev_type_ok = false
        else
            # Handle closing line of `typedef struct { ... } AliasName;`
            if typedef_kind !== nothing && brace_depth == typedef_depth
                if (mc = match(_C_TYPEDEF_CLOSE, stripped_str)) !== nothing
                    alias_name = String(mc.captures[1])
                    if !any(d -> d.name == alias_name && d.line == i, defs)
                        push!(defs, Definition(alias_name, typedef_kind, i))
                    end
                end
                typedef_kind = nothing
                typedef_depth = -1
            end
            if start_depth == 0
                line = strip(stripped_str)
                if isempty(line) || startswith(line, '#')
                    prev_type_ok = false
                else
                    clean_line = _c_strip_fn_decorators(line)
                    matched_decl = false
                    if (mt = match(_C_TYPEDEF_OPEN, clean_line)) !== nothing
                        tk = Symbol(mt.captures[1])
                        if (m = match(_C_TYPE_DECL, clean_line)) !== nothing
                            push!(defs, Definition(String(m.captures[2]), Symbol(m.captures[1]), i))
                        end
                        # Single-line `typedef struct { ... } Name;`
                        if brace_depth == 0 && (mc = match(_C_TYPEDEF_CLOSE, clean_line)) !== nothing
                            alias_name = String(mc.captures[1])
                            if !any(d -> d.name == alias_name && d.line == i, defs)
                                push!(defs, Definition(alias_name, tk, i))
                            end
                        elseif brace_depth > 0
                            typedef_kind = tk
                            typedef_depth = 0
                        end
                        matched_decl = true
                        prev_type_ok = false
                    elseif (m = match(_C_TYPE_DECL, clean_line)) !== nothing
                        # Only record as a type definition if it isn't a function returning `struct Foo f(...)`
                        if !occursin('(', clean_line)
                            push!(defs, Definition(String(m.captures[2]), Symbol(m.captures[1]), i))
                            matched_decl = true
                            prev_type_ok = false
                        end
                    end
                    if !matched_decl
                        fn_hit = _c_extract_fn_name(line, prev_type_ok)
                        if fn_hit !== nothing
                            fn_name, _ = fn_hit
                            # Find the '(' belonging to fn_name (not a decorator like __launch_bounds__(256))
                            fn_pos = findfirst(fn_name, stripped_str)
                            orig_lp = fn_pos === nothing ? findfirst('(', stripped_str) :
                                findnext('(', stripped_str, nextind(stripped_str, last(fn_pos)))
                            if orig_lp !== nothing && _c_is_fn_definition(stripped_lines, i, orig_lp)
                                push!(defs, Definition(fn_name, :fn, i))
                            end
                            prev_type_ok = false
                        else
                            # A pure return-type / qualifier line (no ';', '{', '}', '(', '=') can precede `fn(...)`
                            prev_type_ok = !isempty(clean_line) &&
                                !occursin(';', clean_line) && !occursin('{', clean_line) &&
                                !occursin('}', clean_line) && !occursin('(', clean_line) &&
                                !occursin('=', clean_line)
                        end
                    end
                end
            else
                prev_type_ok = false
            end
        end
        for fm in eachmatch(_DOT_FIELD_SCAN, stripped_str)
            push!(refs, Reference("", String(fm.captures[2]), :field, i, String(fm.captures[1])))
        end
        for fm in eachmatch(_C_ARROW_SCAN, stripped_str)
            push!(refs, Reference("", String(fm.captures[2]), :field, i, String(fm.captures[1])))
        end
    end
    return FileEntry(rel, :c, h, stamp, true, defs, Call[], refs, String[], imports, StructFieldInfo[], nothing)
end

const _OSS_LOCAL_PATH_RE = r"(?<![A-Za-z0-9_])(?:/mnt/[a-zA-Z]/|/home/[A-Za-z0-9_.-]+/|/Users/[A-Za-z0-9_.-]+/|[A-Za-z]:\\\\Users\\\\[A-Za-z0-9_.-]+\\\\)"
const _OSS_LOCAL_EMAIL_RE = r"[A-Za-z0-9._%+-]+@(?:local|localhost|[A-Za-z0-9.-]+\.local)\b"
const _OSS_TOML_UUID_RE = r"^\s*uuid\s*=\s*\"([0-9a-fA-F-]+)\""
const _OSS_TOML_PATH_RE = r"(?:^|[,{\s])path\s*=\s*\"([^\"]+)\""
const _OSS_PLACEHOLDER_UUIDS = Set([
    "00000000-0000-0000-0000-000000000000",
    "11111111-1111-1111-1111-111111111111",
    "12345678-1234-1234-1234-123456789012",
    "deadbeef-dead-beef-dead-beefdeadbeef",
    "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa",
    "ffffffff-ffff-ffff-ffff-ffffffffffff",
])

function _is_placeholder_uuid(u::AbstractString)::Bool
    lu = lowercase(strip(u))
    lu in _OSS_PLACEHOLDER_UUIDS && return true
    hex = replace(lu, '-' => "")
    length(hex) == 32 && length(unique(hex)) <= 2 && return true
    startswith(lu, "01234567-") || startswith(lu, "12345678-") ||
        startswith(lu, "a1b2c3d4-") || startswith(lu, "deadbeef-")
end

function _classify_license_text(txt::AbstractString)::String
    low = lowercase(txt)
    (occursin("gnu affero general public license", low) || occursin("agpl-3", low) || occursin("agplv3", low)) && return "AGPL-3.0"
    (occursin("business source license", low) || occursin("bsl-1", low) || occursin("bsl 1.", low)) && return "BSL"
    (occursin("apache license", low) || occursin("apache-2.0", low) || occursin("apache 2.0", low)) && return "Apache-2.0"
    (occursin("mit license", low) || occursin("permission is hereby granted, free of charge", low) || occursin("license: mit", low)) && return "MIT"
    (occursin("gnu general public license", low) || occursin("gpl-3", low) || occursin("gplv3", low)) && return "GPL-3.0"
    (occursin("gnu lesser general public", low) || occursin("lgpl", low)) && return "LGPL"
    (occursin("mozilla public license", low) || occursin("mpl-2.0", low)) && return "MPL-2.0"
    (occursin("bsd 3-clause", low) || occursin("bsd-3-clause", low)) && return "BSD-3-Clause"
    (occursin("bsd 2-clause", low) || occursin("bsd-2-clause", low)) && return "BSD-2-Clause"
    return ""
end

function _canon_license_id(raw::AbstractString)::String
    s = uppercase(strip(raw))
    startswith(s, "MIT") && return "MIT"
    startswith(s, "APACHE") && return "Apache-2.0"
    (startswith(s, "BSL") || occursin("BUSINESS SOURCE", s)) && return "BSL"
    (startswith(s, "AGPL-3") || startswith(s, "AGPL")) && return "AGPL-3.0"
    startswith(s, "GPL-3") && return "GPL-3.0"
    startswith(s, "GPL-2") && return "GPL-2.0"
    startswith(s, "MPL-2") && return "MPL-2.0"
    startswith(s, "BSD-3") && return "BSD-3-Clause"
    startswith(s, "BSD-2") && return "BSD-2-Clause"
    return isempty(s) ? "" : String(strip(raw))
end

"""
    oss_hygiene_scan(root::AbstractString=_default_summary_root(); exclude=DEFAULT_EXCLUDE)

Pure read-only (`0` `Core.eval`) public-release hygiene scanner over `root`.
Checks `LICENSE*`, `Project.toml`, `Cargo.toml`, `README.md`, and `source_files(root)`
for:
- `:MISSING_LICENSE`
- `:LICENSE_MISMATCH`
- `:HARDCODED_LOCAL_PATH` (`/mnt/`, `/home/`, `/Users/`)
- `:PLACEHOLDER_UUID`
- `:LOCAL_SOURCE_PATH` (`Project.toml` `[sources]` / `Cargo.toml` local `path = ...`)
- `:LOCAL_EMAIL` (`@local`, `@localhost`, `*.local`)

Returns sorted `(severity, rule, file, line, detail)` NamedTuples.
"""
function oss_hygiene_scan(root::AbstractString=_default_summary_root();
                          exclude::AbstractVector{<:AbstractString}=DEFAULT_EXCLUDE)
    spec = _validate_target(root)
    r = spec.root
    FindingT = NamedTuple{(:severity, :rule, :file, :line, :detail), Tuple{Symbol, Symbol, String, Int, String}}
    findings = FindingT[]

    # 1. License presence & consistency check
    lic_file = nothing
    for cand in ("LICENSE", "LICENSE.md", "LICENSE.txt", "COPYING", "COPYING.md")
        p = joinpath(r, cand)
        st = lstat(p)
        if !islink(st) && isfile(st)
            lic_file = cand
            break
        end
    end
    lic_kind = ""
    if lic_file === nothing
        push!(findings, (severity=:error, rule=:MISSING_LICENSE, file=".", line=1,
            detail="No LICENSE or COPYING file found at repository root"))
    else
        txt = try read(joinpath(r, lic_file), String) catch; "" end
        lic_kind = _classify_license_text(txt)
    end

    # 2. Manifest checks (Project.toml, Cargo.toml)
    for manifest in ("Project.toml", "Cargo.toml")
        mp = joinpath(r, manifest)
        st = lstat(mp)
        (!islink(st) && isfile(st)) || continue
        lines = try readlines(mp) catch; String[] end
        section = ""
        for (ln, line) in enumerate(lines)
            s = strip(line)
            if startswith(s, "[") && endswith(s, "]")
                section = lowercase(strip(chop(s; head=1, tail=1)))
            end
            if !isempty(lic_kind) && (m = match(r"^\s*license\s*=\s*\"([^\"]+)\"", line)) !== nothing
                decl = _canon_license_id(m.captures[1])
                if !isempty(decl) && decl != lic_kind
                    push!(findings, (severity=:error, rule=:LICENSE_MISMATCH, file=manifest, line=ln,
                        detail="$(manifest) declares license=$(repr(String(m.captures[1]))) ($decl) while $(lic_file) is $(lic_kind)"))
                end
            end
            if manifest == "Project.toml" && (m = match(_OSS_TOML_UUID_RE, line)) !== nothing
                u = String(m.captures[1])
                if _is_placeholder_uuid(u)
                    push!(findings, (severity=:error, rule=:PLACEHOLDER_UUID, file=manifest, line=ln,
                        detail="Placeholder UUID detected: $(u)"))
                end
            end
            if (m = match(_OSS_TOML_PATH_RE, line)) !== nothing
                pth = String(m.captures[1])
                in_sources = manifest == "Project.toml" && (section == "sources" || startswith(section, "sources."))
                in_cargo_patch = manifest == "Cargo.toml" && (startswith(section, "patch.") || startswith(pth, "/") || startswith(pth, "~") || startswith(pth, ".."))
                if in_sources || in_cargo_patch
                    push!(findings, (severity=:error, rule=:LOCAL_SOURCE_PATH, file=manifest, line=ln,
                        detail="Local path dependency override in $(manifest) [$(section)]: path=$(repr(pth))"))
                end
            end
            if (m = match(_OSS_LOCAL_PATH_RE, line)) !== nothing
                push!(findings, (severity=:error, rule=:HARDCODED_LOCAL_PATH, file=manifest, line=ln,
                    detail="Hardcoded local filesystem path $(repr(String(m.match)))"))
            end
            if (m = match(_OSS_LOCAL_EMAIL_RE, line)) !== nothing
                push!(findings, (severity=:warning, rule=:LOCAL_EMAIL, file=manifest, line=ln,
                    detail="Local/dummy email address $(repr(String(m.match)))"))
            end
        end
    end

    # 3. README license mismatch + local path/email check
    for readme in ("README.md", "README.txt", "README")
        rp = joinpath(r, readme)
        st = lstat(rp)
        (!islink(st) && isfile(st)) || continue
        lines = try readlines(rp) catch; String[] end
        in_lic_section = false
        for (ln, line) in enumerate(lines)
            low = lowercase(strip(line))
            if startswith(low, "#")
                in_lic_section = occursin("license", low)
            end
            if !isempty(lic_kind) && (in_lic_section || occursin("licensed under", low) || occursin("license:", low))
                rkind = _classify_license_text(line)
                if !isempty(rkind) && rkind != lic_kind
                    push!(findings, (severity=:error, rule=:LICENSE_MISMATCH, file=readme, line=ln,
                        detail="$(readme) mentions $(rkind) while $(lic_file) is $(lic_kind)"))
                end
            end
            if (m = match(_OSS_LOCAL_PATH_RE, line)) !== nothing
                push!(findings, (severity=:error, rule=:HARDCODED_LOCAL_PATH, file=readme, line=ln,
                    detail="Hardcoded local filesystem path $(repr(String(m.match)))"))
            end
            if (m = match(_OSS_LOCAL_EMAIL_RE, line)) !== nothing
                push!(findings, (severity=:warning, rule=:LOCAL_EMAIL, file=readme, line=ln,
                    detail="Local/dummy email address $(repr(String(m.match)))"))
            end
        end
    end

    # 4. Source files scan
    for rel in source_files(r; exclude=exclude)
        abs = joinpath(r, rel)
        st = lstat(abs)
        (!islink(st) && isfile(st)) || continue
        lines = try readlines(abs) catch e; _rethrow_fatal(e); String[] end
        for (ln, line) in enumerate(lines)
            if (m = match(_OSS_LOCAL_PATH_RE, line)) !== nothing
                push!(findings, (severity=:error, rule=:HARDCODED_LOCAL_PATH, file=rel, line=ln,
                    detail="Hardcoded local filesystem path $(repr(String(m.match)))"))
            end
            if (m = match(_OSS_LOCAL_EMAIL_RE, line)) !== nothing
                push!(findings, (severity=:warning, rule=:LOCAL_EMAIL, file=rel, line=ln,
                    detail="Local/dummy email address $(repr(String(m.match)))"))
            end
        end
    end

    return sort!(findings; by=f -> (f.file, f.line, string(f.rule)))
end

# ---------------------------------------------------------------------------
# Absolute-path lookup & unreferenced export audit (Palette v1.1.5)
# ---------------------------------------------------------------------------

_norm_posix_path(p::AbstractString)::String = replace(normpath(String(p)), '\\' => '/')

function _normalize_graph_key(g::CodeGraph, path::AbstractString)::String
    p = replace(String(path), '\\' => '/')
    haskey(g.files, p) && return p
    root_norm = _norm_posix_path(_normroot(g.root))
    abs_p = _norm_posix_path(isabspath(p) ? p : joinpath(root_norm, p))
    prefix = endswith(root_norm, "/") ? root_norm : (root_norm * "/")
    if startswith(abs_p, prefix)
        rel = String(SubString(abs_p, ncodeunits(prefix) + 1))
        haskey(g.files, rel) && return rel
    end
    return p
end

"""
    file_entry(g::CodeGraph, path::AbstractString) -> Union{Nothing, FileEntry}

Look up a `FileEntry` in `g` by either its relative key (`"src/foo.jl"`) or its
absolute path (`"/abs/root/src/foo.jl"`). Returns `nothing` when absent.
"""
function file_entry(g::CodeGraph, path::AbstractString)::Union{Nothing, FileEntry}
    return get(g.files, _normalize_graph_key(g, path), nothing)
end

Base.haskey(g::CodeGraph, path::AbstractString) = haskey(g.files, _normalize_graph_key(g, path))
Base.getindex(g::CodeGraph, path::AbstractString) = g.files[_normalize_graph_key(g, path)]

"""
    absolute_files(g::CodeGraph) -> Dict{String, FileEntry}

Return a dictionary view of `g.files` keyed by normalized absolute paths
(`joinpath(g.root, rel)` with `/` separators).
"""
function absolute_files(g::CodeGraph)::Dict{String, FileEntry}
    root_norm = _norm_posix_path(_normroot(g.root))
    out = Dict{String, FileEntry}()
    sizehint!(out, length(g.files))
    for (rel, fe) in g.files
        out[_norm_posix_path(joinpath(root_norm, rel))] = fe
    end
    return out
end

function _collect_ast_exports!(out::Vector{Tuple{String, Int}}, ex, cur_line::Int)::Int
    if ex isa LineNumberNode
        return ex.line
    elseif ex isa Expr
        if ex.head === :export
            for a in ex.args
                if a isa Symbol
                    push!(out, (String(a), cur_line))
                elseif a isa Expr && a.head === :macrocall && !isempty(a.args) && a.args[1] isa Symbol
                    push!(out, (String(a.args[1]), cur_line))
                end
            end
            return cur_line
        end
        for a in ex.args
            cur_line = _collect_ast_exports!(out, a, cur_line)
        end
    end
    return cur_line
end

"""
    unreferenced_exports(g::CodeGraph; include_tests::Bool = false) -> Vector{NamedTuple}

Find Julia `export`ed symbols across `g` that have zero call sites and zero symbol
references in any file other than the file declaring the `export` (or zero
references outside their definition site in single-file graphs).
Returns sorted `(symbol, file, abs_file, line, external_refs, total_refs)` entries.
"""
function unreferenced_exports(g::CodeGraph; include_tests::Bool = false)
    root_norm = replace(_normroot(g.root), '\\' => '/')
    exported = Tuple{String, String, String, Int}[]
    for rel in sort!(collect(keys(g.files)))
        fe = g.files[rel]
        fe.language === :julia || continue
        if !include_tests && (startswith(rel, "test/") || occursin("/test/", rel))
            continue
        end
        abs_path = replace(normpath(joinpath(root_norm, rel)), '\\' => '/')
        isfile(abs_path) || continue
        src = try
            read(abs_path, String)
        catch e
            _rethrow_fatal(e)
            continue
        end
        ast = try
            Meta.parseall(src; filename = abs_path)
        catch e
            _rethrow_fatal(e)
            continue
        end
        (ast isa Expr && (ast.head === :error || ast.head === :incomplete)) && continue
        file_exps = Tuple{String, Int}[]
        _collect_ast_exports!(file_exps, ast, 1)
        seen_in_file = Set{String}()
        for (sym, ln) in file_exps
            sym in seen_in_file && continue
            push!(seen_in_file, sym)
            push!(exported, (sym, rel, abs_path, ln))
        end
    end

    out = NamedTuple{(:symbol, :file, :abs_file, :line, :external_refs, :total_refs), Tuple{String, String, String, Int, Int, Int}}[]
    for (sym, rel, abs_path, ln) in exported
        cs = callers(g, sym)
        rs = references(g, sym)
        total_refs = length(cs) + length(rs)
        ext_refs = count(c -> first(c) != rel, cs) + count(r -> r.file != rel, rs)
        if ext_refs == 0
            push!(out, (
                symbol = sym,
                file = rel,
                abs_file = abs_path,
                line = ln,
                external_refs = ext_refs,
                total_refs = total_refs,
            ))
        end
    end
    return sort!(out; by = x -> (x.file, x.line, x.symbol))
end

function _collect_graph_exports(g::CodeGraph)::Set{String}
    exps = Set{String}()
    for (rel, entry) in g.files
        entry.language === :julia || continue
        abs_path = joinpath(g.root, rel)
        isfile(abs_path) || continue
        src = try
            read(abs_path, String)
        catch e
            _rethrow_fatal(e)
            continue
        end
        ast = try
            Meta.parseall(src; filename = abs_path)
        catch e
            _rethrow_fatal(e)
            continue
        end
        (ast isa Expr && (ast.head === :error || ast.head === :incomplete)) && continue
        file_exps = Tuple{String, Int}[]
        _collect_ast_exports!(file_exps, ast, 1)
        for (sym, _) in file_exps
            push!(exps, sym)
        end
    end
    return exps
end

function _collect_graph_defs_and_structs(g::CodeGraph)
    def_kinds = Dict{String, Set{Symbol}}()
    struct_fields = Dict{String, Vector{String}}()
    for (_, entry) in g.files
        for d in entry.definitions
            ks = get!(def_kinds, d.name, Set{Symbol}())
            push!(ks, d.kind)
        end
        for sf in entry.struct_fields
            flist = get!(struct_fields, sf.struct_name, String[])
            push!(flist, sf.field_name)
        end
    end
    return def_kinds, struct_fields
end

"""
    Pharos.diff_api(root_a, root_b; exclude=nothing)

AST-level API diff between two directories/worktrees (or `CodeGraph`s), reporting
added/removed exports, added/removed definitions, changed struct fields, and
caller count deltas for modified/removed symbols.
"""
function diff_api(root_a::Union{AbstractString, CodeGraph}, root_b::Union{AbstractString, CodeGraph}; exclude=nothing)
    ga = root_a isa CodeGraph ? root_a : (exclude === nothing ? codegraph(String(root_a)) : codegraph(String(root_a); exclude=exclude))
    gb = root_b isa CodeGraph ? root_b : (exclude === nothing ? codegraph(String(root_b)) : codegraph(String(root_b); exclude=exclude))

    exp_a = _collect_graph_exports(ga)
    exp_b = _collect_graph_exports(gb)
    added_exports = sort!(collect(setdiff(exp_b, exp_a)))
    removed_exports = sort!(collect(setdiff(exp_a, exp_b)))

    defs_a, structs_a = _collect_graph_defs_and_structs(ga)
    defs_b, structs_b = _collect_graph_defs_and_structs(gb)

    added_defs = sort!(collect(setdiff(keys(defs_b), keys(defs_a))))
    removed_defs = sort!(collect(setdiff(keys(defs_a), keys(defs_b))))

    changed_structs = Dict{String, NamedTuple{(:added_fields, :removed_fields), Tuple{Vector{String}, Vector{String}}}}()
    for sname in intersect(keys(structs_a), keys(structs_b))
        fa = structs_a[sname]
        fb = structs_b[sname]
        if fa != fb
            sa = Set{String}(fa)
            sb = Set{String}(fb)
            changed_structs[sname] = (
                added_fields = String[f for f in fb if !(f in sa)],
                removed_fields = String[f for f in fa if !(f in sb)],
            )
        end
    end

    interesting = union(Set{String}(removed_exports), Set{String}(removed_defs), Set{String}(keys(changed_structs)))
    caller_deltas = Dict{String, NamedTuple{(:before, :after), Tuple{Int, Int}}}()
    for sym in sort!(collect(interesting))
        cb = length(callers(ga, sym))
        ca = length(callers(gb, sym))
        if cb != ca || cb > 0
            caller_deltas[sym] = (before = cb, after = ca)
        end
    end

    return (
        root_a = ga.root,
        root_b = gb.root,
        added_exports = added_exports,
        removed_exports = removed_exports,
        added_defs = added_defs,
        removed_defs = removed_defs,
        changed_structs = changed_structs,
        caller_deltas = caller_deltas,
    )
end

# ------------------------------------------------------------------------------
# Palette v1.4 Tight-Beam AST Symbol Slicer (`outline`, `slice`, `bump_read_epoch!`)
# Compaction-safe ETag contract: never silently suppresses slices unless the
# caller explicitly supplies a matching `if_none_match` ETag and `force=false`.
# ------------------------------------------------------------------------------

const _JS = Base.JuliaSyntax
const _SLICE_EMPTY_NODES = _JS.SyntaxNode[]
const _READ_EPOCH = Ref{Int}(1)

read_epoch()::Int = _READ_EPOCH[]

"""
    bump_read_epoch!() -> Int
    Api.bump_read_epoch!() -> Int

Advance the session read-epoch counter (e.g. after context compaction or rewind)
so all prior `Api.slice` ETags fail `if_none_match` and re-emit full source text.
"""
function bump_read_epoch!()::Int
    _READ_EPOCH[] += 1
    return _READ_EPOCH[]
end

struct OutlineItem
    name::String
    kind::Symbol
    start_line::Int
    end_line::Int
    signature::String
end

struct SymbolSlice
    file::String
    name::String
    kind::Symbol
    start_line::Int
    end_line::Int
    signature::String
    source::String
    total_file_lines::Int
end

struct SliceResult
    file::String
    symbol::String
    unchanged::Bool
    etag::String
    epoch::Int
    slices::Vector{SymbolSlice}
    text::String
end

@inline function _sl_children(node::_JS.SyntaxNode)::Vector{_JS.SyntaxNode}
    cs = _JS.children(node)
    return cs === nothing ? _SLICE_EMPTY_NODES : cs
end

@inline function _sl_view(src::String, node::_JS.SyntaxNode)::SubString{String}
    rng = _JS.byte_range(node)
    lo = first(rng)
    hi = last(rng)
    (lo < 1 || hi < lo || lo > ncodeunits(src)) && return SubString(src, 1, 0)
    hi_clamped = min(hi, ncodeunits(src))
    hi_valid = prevind(src, hi_clamped + 1)
    hi_valid < lo && return SubString(src, 1, 0)
    return SubString(src, lo, hi_valid)
end

function _sl_dotted_name(src::String, node::_JS.SyntaxNode)::String
    k = _JS.kind(node)
    if k == _JS.K"Identifier"
        return String(_sl_view(src, node))
    elseif k == _JS.K"."
        cs = _sl_children(node)
        if length(cs) == 2
            lhs = _sl_dotted_name(src, cs[1])
            rhs = _sl_dotted_name(src, cs[2])
            return isempty(lhs) ? rhs : (isempty(rhs) ? lhs : lhs * "." * rhs)
        end
    elseif k == _JS.K"quote"
        cs = _sl_children(node)
        length(cs) == 1 && return _sl_dotted_name(src, cs[1])
    end
    return ""
end

function _sl_head_name(src::String, sig::_JS.SyntaxNode)::String
    k = _JS.kind(sig)
    if k == _JS.K"where" || k == _JS.K"::" || k == _JS.K"<:" || k == _JS.K"curly"
        cs = _sl_children(sig)
        return isempty(cs) ? "" : _sl_head_name(src, cs[1])
    elseif k == _JS.K"call"
        cs = _sl_children(sig)
        isempty(cs) && return ""
        d = _sl_dotted_name(src, cs[1])
        idx = findlast('.', d)
        return idx === nothing ? d : String(SubString(d, nextind(d, idx)))
    elseif k == _JS.K"Identifier"
        return String(_sl_view(src, sig))
    end
    return ""
end

function _sl_first_sig(src::String, node::_JS.SyntaxNode; maxlen::Int = 110)::String
    txt = _sl_view(src, node)
    nl = findfirst('\n', txt)
    first_ln = nl === nothing ? strip(txt) : strip(SubString(txt, firstindex(txt), prevind(txt, nl)))
    s = replace(String(first_ln), r"\s+" => " ")
    return length(s) <= maxlen ? s : String(first(s, maxlen - 3)) * "..."
end

function _sl_collect_defs!(
    out::Vector{Tuple{String, Symbol, Int, Int, String}},
    sf::_JS.SourceFile,
    src::String,
    node::_JS.SyntaxNode,
    depth::Int = 0,
)
    depth > 48 && return nothing
    k = _JS.kind(node)
    cs = _sl_children(node)
    if k == _JS.K"function" && !isempty(cs)
        nm = _sl_head_name(src, cs[1])
        if !isempty(nm)
            push!(out, (nm, :function, Int(_JS.source_line(sf, _JS.first_byte(node))),
                        Int(_JS.source_line(sf, _JS.last_byte(node))), _sl_first_sig(src, cs[1])))
        end
        return nothing
    elseif k == _JS.K"macro" && !isempty(cs)
        nm = _sl_head_name(src, cs[1])
        if !isempty(nm)
            push!(out, ("@" * nm, :macro, Int(_JS.source_line(sf, _JS.first_byte(node))),
                        Int(_JS.source_line(sf, _JS.last_byte(node))), _sl_first_sig(src, cs[1])))
        end
        return nothing
    elseif k == _JS.K"struct" && !isempty(cs)
        head_idx = (_JS.kind(cs[1]) == _JS.K"mutable" && length(cs) >= 2) ? 2 : 1
        nm = _sl_head_name(src, cs[head_idx])
        if !isempty(nm)
            push!(out, (nm, :struct, Int(_JS.source_line(sf, _JS.first_byte(node))),
                        Int(_JS.source_line(sf, _JS.last_byte(node))), _sl_first_sig(src, node)))
        end
        return nothing
    elseif k == _JS.K"const" && !isempty(cs)
        assign = cs[1]
        acs = _sl_children(assign)
        if _JS.kind(assign) == _JS.K"=" && !isempty(acs) && _JS.kind(acs[1]) == _JS.K"Identifier"
            nm = String(_sl_view(src, acs[1]))
            push!(out, (nm, :const, Int(_JS.source_line(sf, _JS.first_byte(node))),
                        Int(_JS.source_line(sf, _JS.last_byte(node))), _sl_first_sig(src, node)))
        end
        return nothing
    elseif k == _JS.K"=" && length(cs) == 2
        lhs_k = _JS.kind(cs[1])
        if lhs_k == _JS.K"call" || lhs_k == _JS.K"where" || lhs_k == _JS.K"::"
            nm = _sl_head_name(src, cs[1])
            if !isempty(nm)
                push!(out, (nm, :function, Int(_JS.source_line(sf, _JS.first_byte(node))),
                            Int(_JS.source_line(sf, _JS.last_byte(node))), _sl_first_sig(src, cs[1])))
                return nothing
            end
        end
    end
    for c in cs
        _sl_collect_defs!(out, sf, src, c, depth + 1)
    end
    return nothing
end

"""
    outline(path::AbstractString) -> Vector{OutlineItem}
    Api.outline(path) -> Vector{OutlineItem}

Return a compact 1-entry-per-symbol table of contents (`name`, `kind`, `start_line`,
`end_line`, `signature`) for a Julia source file via zero-dep `Base.JuliaSyntax`.
"""
function outline(path::AbstractString)::Vector{OutlineItem}
    ap = abspath(expanduser(String(path)))
    isfile(ap) || throw(ArgumentError("Pharos.outline: file not found: $(ap)"))
    src = read(ap, String)
    sf = _JS.SourceFile(src)
    tree = _JS.parseall(_JS.SyntaxNode, src; ignore_errors = true)
    raw = Tuple{String, Symbol, Int, Int, String}[]
    _sl_collect_defs!(raw, sf, src, tree, 0)
    sort!(raw; by = x -> (x[3], x[4], x[1]))
    return OutlineItem[OutlineItem(r[1], r[2], r[3], r[4], r[5]) for r in raw]
end

"""
    slice(path::AbstractString, sym::Union{AbstractString, Symbol};
          context_lines=0, if_none_match=nothing, force=false) -> SliceResult
    Api.slice(path, sym; context_lines=0, if_none_match=nothing, force=false) -> SliceResult

Extract only the target Julia symbol's exact line-numbered definition(s) instead of
dumping an entire file. Compaction-safe: returns `unchanged=true` ONLY when caller
explicitly passes a matching `if_none_match` ETag (`"e<epoch>:<sha16>"`) and `force=false`.
"""
function slice(
    path::AbstractString,
    sym::Union{AbstractString, Symbol};
    context_lines::Int = 0,
    if_none_match::Union{Nothing, AbstractString} = nothing,
    force::Bool = false,
)::SliceResult
    ap = abspath(expanduser(String(path)))
    isfile(ap) || throw(ArgumentError("Pharos.slice: file not found: $(ap)"))
    src = read(ap, String)
    lines = split(src, '\n')
    n_lines = length(lines)
    sf = _JS.SourceFile(src)
    tree = _JS.parseall(_JS.SyntaxNode, src; ignore_errors = true)
    raw = Tuple{String, Symbol, Int, Int, String}[]
    _sl_collect_defs!(raw, sf, src, tree, 0)
    want = String(sym)
    slices = SymbolSlice[]
    io = IOBuffer()
    for (nm, kd, l1, l2, sig) in raw
        (nm == want || (startswith(nm, "@") && SubString(nm, 2) == want)) || continue
        a = max(1, l1 - context_lines)
        b = min(n_lines, l2 + context_lines)
        sbuf = IOBuffer()
        for ln in a:b
            println(sbuf, ln, ": ", lines[ln])
        end
        stxt = String(take!(sbuf))
        push!(slices, SymbolSlice(ap, nm, kd, a, b, sig, stxt, n_lines))
        println(io, "# $(basename(ap)):L$(a)-L$(b) ($(b - a + 1)/$(n_lines) lines) [$(kd) $(nm)]")
        print(io, stxt)
    end
    full_text = isempty(slices) ? "0 matching symbols for `$(want)` in $(basename(ap))" : String(take!(io))
    ep = _READ_EPOCH[]
    etag = "e$(ep):" * String(SubString(bytes2hex(sha256(full_text)), 1, 16))
    if !force && if_none_match !== nothing && String(if_none_match) == etag
        return SliceResult(ap, want, true, etag, ep, SymbolSlice[], "UNCHANGED $(basename(ap)):$(want) (etag=$(etag))")
    end
    return SliceResult(ap, want, false, etag, ep, slices, full_text)
end

include("lean_ghidra.jl")

end # module Pharos
