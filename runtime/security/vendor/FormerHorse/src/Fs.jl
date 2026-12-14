"""
    Fs

Filesystem glue for FormerHorse: directory walking, glob matching, atomic
writes, hashing, path normalization / conflict keys, and tree copy/move.

Doctrine: operations fail closed — bad input throws `ArgumentError` (or the
underlying `SystemError`) rather than returning a plausible-looking wrong
answer. The two predicates, [`file_exists`](@ref) and [`is_dir`](@ref), are
the deliberate exception: predicates stay honest booleans, and the loudness
lives in the operations that act on the answer.

Paths are POSIX paths: `/` is the only separator; a backslash is an ordinary
filename character.
"""
module Fs

using SHA
using Unicode
using UUIDs

export walk_files, glob_match, glob_files
export atomic_write, read_text, write_text, read_bytes, write_bytes
export mkdir_p, with_tempdir, tempdir_path, tempfile_path
export sha256_file, sha256_hex
export normalize_path, path_key
export copy_tree, move_tree
export file_exists, is_dir, file_size

# ---------------------------------------------------------------------------
# Walking
# ---------------------------------------------------------------------------

"""
    walk_files(root; skip_dirs=Set{String}(), follow_symlinks=false) -> Vector{String}

Recursively list the files under directory `root`, sorted. Returned paths are
rooted at `root` exactly as given (`joinpath(root, …)`), so a relative `root`
yields relative paths.

- `skip_dirs`: directory *names* (basenames, no separators) pruned wherever
  they occur in the tree. `root` itself is never skipped, even if its name is
  in the set. A name containing `/` or NUL, or an empty name, throws
  `ArgumentError`.
- `follow_symlinks=false` (default): symlinked directories are not descended;
  symlinks to files are listed as files. With `true`, symlinked directories
  are descended (a directory reachable by two non-cyclic paths is listed under
  both), and a symlink cycle throws `ArgumentError` instead of recursing
  forever.

Entries that are neither regular files nor directories (sockets, FIFOs,
broken symlinks) are skipped. Throws `ArgumentError` if `root` does not exist
or is not a directory.
"""
function walk_files(root::AbstractString; skip_dirs=Set{String}(), follow_symlinks::Bool=false)
    isdir(root) || throw(ArgumentError("walk_files: root is not an existing directory: $(repr(root))"))
    skip = Set{String}()
    for d in skip_dirs
        d isa AbstractString ||
            throw(ArgumentError("walk_files: skip_dirs entries must be strings, got $(typeof(d))"))
        s = String(d)
        (isempty(s) || occursin('/', s) || occursin('\0', s)) &&
            throw(ArgumentError("walk_files: invalid skip_dirs entry $(repr(s)) (must be a bare directory name)"))
        push!(skip, s)
    end
    out = String[]
    _walk!(out, String(root), skip, follow_symlinks, String[])
    sort!(out)
    return out
end

function _walk!(out::Vector{String}, dir::String, skip::Set{String}, follow::Bool, ancestors::Vector{String})
    if follow
        canon = realpath(dir)
        canon in ancestors &&
            throw(ArgumentError("walk_files: symlink cycle detected at $(repr(dir))"))
        push!(ancestors, canon)
    end
    try
        for name in readdir(dir)
            path = joinpath(dir, name)
            if isdir(path)
                (islink(path) && !follow) && continue
                name in skip && continue
                _walk!(out, path, skip, follow, ancestors)
            elseif isfile(path)
                push!(out, path)
            end
            # anything else (socket, fifo, broken symlink): skipped, per docstring
        end
    finally
        follow && pop!(ancestors)
    end
    return out
end

# ---------------------------------------------------------------------------
# Glob
# ---------------------------------------------------------------------------

"""
    glob_match(pattern, path) -> Bool

Match `path` (a relative path with `/` separators) against glob `pattern`.

Supported syntax:

- `*` — any run of characters within one path segment (never crosses `/`).
- `?` — exactly one character within one path segment (never `/`; one
  Unicode codepoint, so `?` matches `é`).
- `**` — **only** special as a complete path segment: matches zero or more
  whole segments. `"a/**/b"` matches `"a/b"`, `"a/x/b"`, `"a/x/y/b"`;
  `"src/**"` matches `"src"` itself and everything under it; `"**/*.jl"`
  matches `"foo.jl"` at the top level. A `**` inside a segment (`"a**b"`) is
  just two `*`s, i.e. equivalent to `"a*b"`.
- Everything else is literal — including `.`, `[`, `]`, and `\\`. There is no
  character-class syntax and no escape mechanism; a literal `[` in a filename
  is matched by writing `[`.

Matching is case-sensitive and operates on the path exactly as given (no
normalization: a leading `"./"` in `path` must be matched by the pattern).

Throws `ArgumentError` on a malformed pattern: empty pattern, NUL byte, or an
empty segment (leading `/`, trailing `/`, or `//`). An empty `path` simply
does not match.
"""
function glob_match(pattern::AbstractString, path::AbstractString)
    psegs = _validate_pattern(pattern)
    isempty(path) && return false
    ssegs = String.(split(path, '/'))
    return _match_segments(psegs, ssegs)
end

function _validate_pattern(pattern::AbstractString)
    isempty(pattern) && throw(ArgumentError("glob: pattern must not be empty"))
    occursin('\0', pattern) && throw(ArgumentError("glob: pattern contains a NUL byte"))
    segs = String.(split(pattern, '/'))
    any(isempty, segs) &&
        throw(ArgumentError("glob: pattern has an empty segment (leading/trailing '/' or '//'): $(repr(pattern))"))
    return segs
end

function _match_segments(psegs::Vector{String}, ssegs::Vector{String})
    np, ns = length(psegs), length(ssegs)
    # dp[i, j] == psegs[i:end] matches ssegs[j:end]; row/column np+1 / ns+1 are
    # the "past the end" sentinels.
    dp = falses(np + 2, ns + 2)
    dp[np + 1, ns + 1] = true
    for i in np:-1:1
        for j in (ns + 1):-1:1
            dp[i, j] = if psegs[i] == "**"
                # consume zero path segments, or one segment and stay on "**"
                dp[i + 1, j] || (j <= ns && dp[i, j + 1])
            else
                j <= ns && _match_segment(psegs[i], ssegs[j]) && dp[i + 1, j + 1]
            end
        end
    end
    return dp[1, 1]
end

function _match_segment(pat::String, str::String)
    p, s = collect(pat), collect(str)
    np, ns = length(p), length(s)
    dp = falses(np + 1, ns + 1)
    dp[1, 1] = true
    for i in 1:np
        dp[i + 1, 1] = dp[i, 1] && p[i] == '*'
    end
    for i in 1:np, j in 1:ns
        dp[i + 1, j + 1] = if p[i] == '*'
            dp[i, j + 1] || dp[i + 1, j]
        elseif p[i] == '?'
            dp[i, j]
        else
            dp[i, j] && p[i] == s[j]
        end
    end
    return dp[np + 1, ns + 1]
end

"""
    glob_files(root, pattern; skip_dirs=Set{String}()) -> Vector{String}

List files under `root` whose path relative to `root` (with `/` separators)
matches glob `pattern` (see [`glob_match`](@ref)). Returned paths are rooted
at `root` as given, sorted, exactly as [`walk_files`](@ref) returns them.
`skip_dirs` is forwarded to `walk_files`.

The pattern is validated before walking, so a malformed pattern throws even
when `root` contains no files.
"""
function glob_files(root::AbstractString, pattern::AbstractString; skip_dirs=Set{String}())
    _validate_pattern(pattern)
    out = String[]
    for f in walk_files(root; skip_dirs=skip_dirs)
        rel = replace(relpath(f, root), '\\' => '/')
        glob_match(pattern, rel) && push!(out, f)
    end
    return out
end

# ---------------------------------------------------------------------------
# Atomic write
# ---------------------------------------------------------------------------

"""
    atomic_write(path, data::Union{AbstractString,AbstractVector{UInt8}}) -> String
    atomic_write(f, path) -> String

Write `data` to `path` atomically: the bytes go to a temp file in the same
directory, are flushed and `fsync`ed, then renamed over the target with
`rename(2)`. Readers therefore see either the old file or the new one, never
a torn mixture. On any error the temp file is removed and the original target
is untouched.

The `do`-block form passes an `IO` to `f` for streaming writes; if `f`
throws mid-write, the original is likewise untouched.

Semantics worth knowing:

- The parent directory must already exist; a missing parent throws
  `ArgumentError` and creates nothing. An existing directory as `path` also
  throws.
- If the target exists, its permission bits are preserved; a new file gets
  `0o644`. Ownership and timestamps are not preserved.
- A symlinked target is *replaced* by a regular file, not written through —
  writing through the link would break atomicity.
- Durability: file data is `fsync`ed before the rename. The directory entry
  is not `fsync`ed after the rename, so a power loss can still lose the
  rename itself (leaving the old file), but can never produce a torn file.

Returns `path` as a `String`.
"""
function atomic_write(f::Function, path::AbstractString)
    p = String(path)
    isempty(p) && throw(ArgumentError("atomic_write: path must not be empty"))
    occursin('\0', p) && throw(ArgumentError("atomic_write: path contains a NUL byte"))
    isdir(p) && throw(ArgumentError("atomic_write: target is an existing directory: $(repr(p))"))
    dir = dirname(abspath(p))
    isdir(dir) || throw(ArgumentError("atomic_write: parent directory does not exist: $(repr(dir))"))
    tmp, io = mktemp(dir; cleanup=false)
    try
        f(io)
        flush(io)
        _fsync(io)
        close(io)
        mode = ispath(p) ? (stat(p).mode & 0o7777) : 0o644
        chmod(tmp, mode)
        _rename_over(tmp, p)
    catch
        isopen(io) && close(io)
        ispath(tmp) && rm(tmp; force=true)
        rethrow()
    end
    return p
end

function atomic_write(path::AbstractString, data::Union{AbstractString,AbstractVector{UInt8}})
    return atomic_write(path) do io
        write(io, data)
    end
end

function _fsync(io::IOStream)
    rc = ccall(:fsync, Cint, (RawFD,), fd(io))
    if rc != 0
        e = Libc.errno()
        throw(SystemError("fsync", e))
    end
    return nothing
end

function _rename_over(src::String, dst::String)
    rc = ccall(:rename, Cint, (Cstring, Cstring), src, dst)
    if rc != 0
        e = Libc.errno()
        throw(SystemError("rename $(repr(src)) -> $(repr(dst))", e))
    end
    return nothing
end

# ---------------------------------------------------------------------------
# Plain read/write
# ---------------------------------------------------------------------------

"""
    read_text(path) -> String

Read the whole file at `path` as UTF-8 text. Throws `ArgumentError` if `path`
is not an existing regular file or its contents are not valid UTF-8 — use
[`read_bytes`](@ref) for binary data.
"""
function read_text(path::AbstractString)
    isfile(path) || throw(ArgumentError("read_text: not an existing file: $(repr(path))"))
    s = read(path, String)
    isvalid(s) || throw(ArgumentError("read_text: file is not valid UTF-8: $(repr(path))"))
    return s
end

"""
    write_text(path, s) -> String

Write string `s` to `path`, truncating any existing file. Plain (non-atomic)
write; see [`atomic_write`](@ref) when readers must never see a partial file.
Throws `ArgumentError` if `s` is not valid UTF-8. Returns `path` as a
`String`.
"""
function write_text(path::AbstractString, s::AbstractString)
    isvalid(s) || throw(ArgumentError("write_text: string is not valid UTF-8"))
    write(path, s)
    return String(path)
end

"""
    read_bytes(path) -> Vector{UInt8}

Read the whole file at `path` as raw bytes. Throws `ArgumentError` if `path`
is not an existing regular file.
"""
function read_bytes(path::AbstractString)
    isfile(path) || throw(ArgumentError("read_bytes: not an existing file: $(repr(path))"))
    return read(path)
end

"""
    write_bytes(path, data::AbstractVector{UInt8}) -> String

Write raw `data` to `path`, truncating any existing file. Plain (non-atomic)
write. Returns `path` as a `String`.
"""
function write_bytes(path::AbstractString, data::AbstractVector{UInt8})
    open(path, "w") do io
        write(io, data)
    end
    return String(path)
end

# ---------------------------------------------------------------------------
# Directories and temp paths
# ---------------------------------------------------------------------------

"""
    mkdir_p(path) -> String

Create directory `path` and any missing parents (like `mkdir -p`). Succeeds
silently if `path` is already a directory. Throws `ArgumentError` if `path`
is empty or exists as a non-directory. Returns `path` as a `String`.
"""
function mkdir_p(path::AbstractString)
    p = String(path)
    isempty(p) && throw(ArgumentError("mkdir_p: path must not be empty"))
    if ispath(p) && !isdir(p)
        throw(ArgumentError("mkdir_p: path exists and is not a directory: $(repr(p))"))
    end
    mkpath(p)
    isdir(p) || throw(ArgumentError("mkdir_p: failed to create directory: $(repr(p))"))
    return p
end

"""
    with_tempdir(f; prefix="formerhorse-")

Create a fresh temporary directory, call `f(dir)`, and remove the directory
(recursively) when `f` returns or throws. Returns `f`'s return value. Prefer
this over [`tempdir_path`](@ref): cleanup is guaranteed, not remembered.
"""
function with_tempdir(f::Function; prefix::AbstractString="formerhorse-")
    return mktempdir(f; prefix=String(prefix))
end

"""
    tempdir_path(; prefix="formerhorse-") -> String

Create a fresh temporary directory and return its path. The caller owns the
directory and should remove it when done; as a safety net it is also
registered for removal at process exit.
"""
function tempdir_path(; prefix::AbstractString="formerhorse-")
    return mktempdir(; prefix=String(prefix), cleanup=true)
end

"""
    tempfile_path(; suffix="") -> String

Create a fresh empty temporary file and return its path. The caller owns the
file and must remove it when done (it is *not* auto-cleaned, since the
returned path is meant to outlive the call). `suffix` (e.g. `".toml"`) is
appended to the generated name; a suffix containing `/` or NUL throws
`ArgumentError`.
"""
function tempfile_path(; suffix::AbstractString="")
    suf = String(suffix)
    (occursin('/', suf) || occursin('\0', suf)) &&
        throw(ArgumentError("tempfile_path: suffix must not contain '/' or NUL: $(repr(suf))"))
    path, io = mktemp(; cleanup=false)
    close(io)
    isempty(suf) && return path
    newpath = path * suf
    ispath(newpath) &&
        throw(ArgumentError("tempfile_path: suffixed path already exists: $(repr(newpath))"))
    mv(path, newpath)
    return newpath
end

# ---------------------------------------------------------------------------
# Hashing
# ---------------------------------------------------------------------------

"""
    sha256_hex(data) -> String

SHA-256 of `data` (a string's UTF-8 bytes, or a byte vector) as lowercase
hex.
"""
sha256_hex(data::AbstractVector{UInt8}) = bytes2hex(sha256(collect(data)))
sha256_hex(s::AbstractString) = bytes2hex(sha256(collect(codeunits(s))))

"""
    sha256_file(path) -> String

SHA-256 of the file at `path` as lowercase hex, computed by streaming (the
file is never loaded whole). Throws `ArgumentError` if `path` is not an
existing regular file.
"""
function sha256_file(path::AbstractString)
    isfile(path) || throw(ArgumentError("sha256_file: not an existing file: $(repr(path))"))
    return open(path, "r") do io
        bytes2hex(sha256(io))
    end
end

# ---------------------------------------------------------------------------
# Path normalization and conflict keys
# ---------------------------------------------------------------------------

"""
    normalize_path(p) -> String

Lexically normalize path `p`: collapse `.` and `..` components and duplicate
separators, and strip any trailing slash (the root `"/"` keeps its slash).
This is purely lexical — no filesystem access, no symlink resolution — so
`"a/../b"` becomes `"b"` even if `a` does not exist, and a leading `"../"` is
preserved. Throws `ArgumentError` on an empty path or a NUL byte.
"""
function normalize_path(p::AbstractString)
    s = String(p)
    isempty(s) && throw(ArgumentError("normalize_path: path must not be empty"))
    occursin('\0', s) && throw(ArgumentError("normalize_path: path contains a NUL byte"))
    n = normpath(s)
    # Julia's normpath preserves a trailing separator ("foo/" -> "foo/"); the
    # contract here strips it, except for the root itself.
    while length(n) > 1 && endswith(n, '/')
        n = chop(n)
    end
    return n
end

"""
    path_key(p) -> String

Conflict key for path `p`: two paths that would collide on a
case-insensitive or normalization-insensitive filesystem map to the same key.
Use it to detect duplicate outputs before writing, not as a display path.

The key is computed as:

1. [`normalize_path`](@ref) — lexical collapse of `.`/`..`/`//`, trailing
   slash stripped.
2. **B4 guard:** a single trailing dot is stripped from the final component,
   so `"foo.jl."` and `"foo.jl"` collide (Windows-style aliasing). Only one
   dot, only the final component, and never when stripping would produce
   `"."` or `".."` — so `".."` keeps its meaning and `"foo.jl.."` still
   differs from `"foo.jl"`.
3. Unicode **NFKC normalization with full case folding**
   (`Unicode.normalize(s; casefold=true, compat=true)`). This is case
   *folding*, not lowercasing: `ß` folds to `ss` (so `"STRASSE.jl"` and
   `"straße.jl"` collide), both `Σ` and final-sigma `ς` fold to `σ`, and
   compatibility characters fold to their standard forms — fullwidth
   `"ＦＯＯ．ＪＬ"` collides with `"foo.jl"`, the ligature `ﬀ` with `ff`.

Throws `ArgumentError` on an empty path or a NUL byte (via
[`normalize_path`](@ref)).
"""
function path_key(p::AbstractString)
    s = String(p)
    isempty(s) && throw(ArgumentError("path_key: path must not be empty"))
    occursin('\0', s) && throw(ArgumentError("path_key: path contains a NUL byte"))
    folded = Unicode.normalize(s; casefold=true, compat=true)
    n = normalize_path(folded)
    dir, base = splitdir(n)
    if endswith(base, '.') && length(base) > 1
        stripped = chop(base)  # drop the single trailing dot
        if !isempty(stripped) && stripped != "." && stripped != ".."
            base = stripped
            n = isempty(dir) ? base : joinpath(dir, base)
        end
    end
    return n
end

# ---------------------------------------------------------------------------
# Tree copy / move
# ---------------------------------------------------------------------------

"""
    copy_tree(src, dst; force=false) -> String

Recursively copy directory `src` to `dst`, preserving empty directories,
file/directory permission bits, and symlinks (copied as symlinks, never
followed). The copy is built in a temp directory next to `dst` and renamed
into place, so a failed copy never leaves a partial tree at `dst`.

- Throws `ArgumentError` if `src` is not an existing directory, if `dst`'s
  parent does not exist, or if the tree contains an entry that is not a
  file, directory, or symlink.
- If `dst` already exists, throws — unless `force=true`, in which case `dst`
  is *replaced entirely* (not merged: stale files in the old `dst` do not
  survive).
- Throws if `dst` is inside `src`, if `src` and `dst` are the same path, or
  (with `force=true`) if `src` is inside `dst`, since replacing `dst` would
  delete the source. These overlap checks are lexical (on absolute paths);
  symlinked ancestors are not resolved.

Returns `dst` as a `String`.
"""
function copy_tree(src::AbstractString, dst::AbstractString; force::Bool=false)
    s, d = String(src), String(dst)
    isdir(s) || throw(ArgumentError("copy_tree: source is not an existing directory: $(repr(s))"))
    _check_tree_overlap(s, d; force=force, op="copy_tree")
    if ispath(d) && !force
        throw(ArgumentError("copy_tree: destination exists (pass force=true to replace it): $(repr(d))"))
    end
    parent = dirname(abspath(d))
    isdir(parent) || throw(ArgumentError("copy_tree: destination parent does not exist: $(repr(parent))"))
    tmp = mktempdir(parent; prefix=".formerhorse-copy-")
    aside = nothing
    try
        _copy_into(s, tmp)
        if ispath(d)
            aside = joinpath(parent, ".formerhorse-backup-" * string(uuid4()))
            _rename_over(d, aside)
        end
        _rename_over(tmp, d)
        if aside !== nothing && ispath(aside)
            rm(aside; recursive=true, force=true)
        end
    catch
        if aside !== nothing && ispath(aside) && !ispath(d)
            try _rename_over(aside, d) catch end
        end
        ispath(tmp) && rm(tmp; recursive=true, force=true)
        rethrow()
    end
    return d
end

"""
    move_tree(src, dst; force=false) -> String

Move directory `src` to `dst`. Same guards and `force` semantics as
[`copy_tree`](@ref): an existing `dst` throws unless `force=true` replaces it
entirely, and overlapping source/destination paths throw. Within one
filesystem the move is a rename; across filesystems it falls back to
copy-then-delete (not atomic in that case). Returns `dst` as a `String`.
"""
function move_tree(src::AbstractString, dst::AbstractString; force::Bool=false)
    s, d = String(src), String(dst)
    isdir(s) || throw(ArgumentError("move_tree: source is not an existing directory: $(repr(s))"))
    _check_tree_overlap(s, d; force=force, op="move_tree")
    if ispath(d) && !force
        throw(ArgumentError("move_tree: destination exists (pass force=true to replace it): $(repr(d))"))
    end
    parent = dirname(abspath(d))
    isdir(parent) || throw(ArgumentError("move_tree: destination parent does not exist: $(repr(parent))"))
    aside = nothing
    try
        if ispath(d)
            aside = joinpath(parent, ".formerhorse-backup-" * string(uuid4()))
            _rename_over(d, aside)
        end
        mv(s, d)
        if aside !== nothing && ispath(aside)
            rm(aside; recursive=true, force=true)
        end
    catch
        if aside !== nothing && ispath(aside)
            if ispath(d)
                try rm(d; recursive=true, force=true) catch end
            end
            try _rename_over(aside, d) catch end
        end
        rethrow()
    end
    return d
end

function _check_tree_overlap(s::String, d::String; force::Bool, op::String)
    sa, da = abspath(s), abspath(d)
    sa == da && throw(ArgumentError("$op: source and destination are the same path: $(repr(s))"))
    _is_within(da, sa) &&
        throw(ArgumentError("$op: destination is inside source: $(repr(d))"))
    if force && _is_within(sa, da)
        throw(ArgumentError("$op: source is inside destination; force would delete the source: $(repr(s))"))
    end
    return nothing
end

function _is_within(child::String, parent::String)
    cp, pp = splitpath(child), splitpath(parent)
    return length(cp) > length(pp) && cp[1:length(pp)] == pp
end

# Copy the contents of directory `s` into existing directory `d`, then set
# `d`'s mode from `s` (last, so a read-only source dir cannot block the copy).
function _copy_into(s::String, d::String)
    for name in readdir(s)
        sp, dp = joinpath(s, name), joinpath(d, name)
        if islink(sp)
            symlink(readlink(sp), dp)
        elseif isdir(sp)
            mkdir(dp)
            _copy_into(sp, dp)
        elseif isfile(sp)
            cp(sp, dp)
            chmod(dp, stat(sp).mode & 0o7777)
        else
            throw(ArgumentError("copy_tree: unsupported entry type (not a file, directory, or symlink): $(repr(sp))"))
        end
    end
    chmod(d, stat(s).mode & 0o7777)
    return d
end

# ---------------------------------------------------------------------------
# Predicates
# ---------------------------------------------------------------------------

"""
    file_exists(p) -> Bool

True iff `p` is an existing regular file (a symlink to a regular file
counts; a directory does not). A predicate: returns `false` rather than
throwing for missing paths.
"""
file_exists(p::AbstractString) = isfile(p)

"""
    is_dir(p) -> Bool

True iff `p` is an existing directory (a symlink to a directory counts). A
predicate: returns `false` rather than throwing for missing paths.
"""
is_dir(p::AbstractString) = isdir(p)

"""
    file_size(p) -> Int64

Size in bytes of the regular file at `p`. Throws `ArgumentError` if `p` is
not an existing regular file — unlike raw `filesize`, a directory's
meaningless "size" is an error here, not a number.
"""
function file_size(p::AbstractString)
    isfile(p) || throw(ArgumentError("file_size: not an existing file: $(repr(p))"))
    return filesize(p)
end

end # module Fs
