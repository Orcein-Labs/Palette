# ==============================================================================
# Darwin Wave 2: Revival-Proof Async Background Jobs, Scratch Lifecycle &
# Atomic Syntax-Checked File Patching
# ==============================================================================

const PROCESS_SCRATCH_DIR = Ref{String}("")
const ACTIVE_JOB_PROCS = Dict{String, Base.Process}()
const _JOB_LOCK = ReentrantLock()
const _JOB_ID_RE = r"^[A-Za-z0-9._-]{1,128}$"

"""
    Palette.scratch_dir(; create=true) -> String

Return the workspace-scoped scratch directory used for temporary files and
revival-proof background job logs. Uses `PALETTE_USER_SCRATCH_DIR` if set,
else `<STATE_DIR>/scratch`, else `<WORKSPACE_ROOT>/.palette/scratch`, else a
process-scoped temporary directory.
"""
function scratch_dir(; create::Bool=true)::String
    override = strip(get(ENV, "PALETTE_USER_SCRATCH_DIR", ""))
    dir = if !isempty(override)
        abspath(expanduser(override))
    elseif !isempty(STATE_DIR[])
        joinpath(abspath(STATE_DIR[]), "scratch")
    elseif !isempty(WORKSPACE_ROOT[]) && isdir(WORKSPACE_ROOT[])
        joinpath(abspath(WORKSPACE_ROOT[]), ".palette", "scratch")
    else
        lock(_JOB_LOCK) do
            if isempty(PROCESS_SCRATCH_DIR[]) || !isdir(PROCESS_SCRATCH_DIR[])
                PROCESS_SCRATCH_DIR[] = mktempdir(; prefix="palette_scratch_")
            end
            PROCESS_SCRATCH_DIR[]
        end
    end
    create && mkpath(dir)
    return dir
end

function jobs_dir(; create::Bool=true)::String
    dir = joinpath(scratch_dir(; create), "jobs")
    create && mkpath(dir)
    return dir
end

function _validate_job_id(job_id::AbstractString)::String
    id = strip(String(job_id))
    (occursin(_JOB_ID_RE, id) && !occursin("..", id)) ||
        throw(ArgumentError("Invalid job_id $(repr(job_id))"))
    return id
end

function _job_paths(job_id::AbstractString; create::Bool=false)
    id = _validate_job_id(job_id)
    jdir = jobs_dir(; create)
    return (
        id = id,
        dir = jdir,
        meta = joinpath(jdir, id * ".meta.json"),
        log = joinpath(jdir, id * ".log"),
        exit = joinpath(jdir, id * ".exit"),
        exit_tmp = joinpath(jdir, id * ".exit.tmp"),
        killed = joinpath(jdir, id * ".killed"),
        script = joinpath(jdir, id * ".jl"),
    )
end

function _atomic_write_text(path::AbstractString, text::AbstractString; mode::Union{Nothing, Integer}=nothing)
    dir = dirname(abspath(String(path)))
    mkpath(dir)
    tmp = joinpath(dir, ".palette_tmp_$(getpid())_$(bytes2hex(rand(UInt8, 6)))")
    try
        open(tmp, "w") do io
            write(io, text)
        end
        if mode !== nothing
            try
                chmod(tmp, mode)
            catch
            end
        end
        Base.Filesystem.rename(tmp, String(path))
    catch
        isfile(tmp) && rm(tmp; force=true)
        rethrow()
    end
    return path
end

function _pid_alive(pid::Int)::Bool
    pid > 0 || return false
    @static if Sys.isunix()
        # Check /proc/<pid>/stat on Linux to treat zombies ('Z') as exited.
        stat_path = "/proc/$(pid)/stat"
        if isfile(stat_path)
            st = try
                read(stat_path, String)
            catch
                ""
            end
            idx = findlast(')', st)
            if idx !== nothing && idx < lastindex(st)
                i2 = nextind(st, idx, 2)
                if i2 <= lastindex(st) && isvalid(st, i2)
                    state_ch = st[i2]
                    state_ch == 'Z' && return false
                end
            end
        end
        rc = ccall(:kill, Cint, (Cint, Cint), Cint(pid), Cint(0))
        rc == 0 && return true
        return Base.Libc.errno() == Base.Libc.EPERM
    else
        return false
    end
end

function _read_exitcode_file(path::AbstractString)::Union{Nothing, Int}
    isfile(path) || return nothing
    raw = try
        strip(read(path, String))
    catch
        return nothing
    end
    isempty(raw) && return nothing
    return tryparse(Int, raw)
end

function _read_tail_lines(path::AbstractString, tail_lines::Int; max_bytes::Int=8192)::String
    (tail_lines <= 0 || !isfile(path)) && return ""
    res = _read_bounded_file(path; offset=0, max_bytes=max_bytes, tail_lines=tail_lines)
    return res.text
end

function _slice_valid_utf8(bytes::Vector{UInt8}; trim_leading::Bool=false, trim_trailing::Bool=false)
    n = length(bytes)
    n == 0 && return ("", 0, 0)
    lo = 1
    if trim_leading
        # Skip leading UTF-8 continuation bytes (10xxxxxx)
        while lo <= n && (bytes[lo] & 0xc0) == 0x80
            lo += 1
        end
    end
    hi = n
    if trim_trailing && hi >= lo
        # Find start of last character and verify its full length fits in hi
        i = hi
        while i >= lo && (bytes[i] & 0xc0) == 0x80
            i -= 1
        end
        if i >= lo
            lead = bytes[i]
            expected = if (lead & 0x80) == 0x00
                1
            elseif (lead & 0xe0) == 0xc0
                2
            elseif (lead & 0xf0) == 0xe0
                3
            elseif (lead & 0xf8) == 0xf0
                4
            else
                1
            end
            if i + expected - 1 > hi
                hi = i - 1
            end
        end
    end
    hi < lo && return ("", lo - 1, 0)
    s = valid_utf8(String(bytes[lo:hi]))
    return (s, lo - 1, hi - lo + 1)
end

function _read_bounded_file(path::AbstractString; offset::Integer=0, max_bytes::Integer=16384,
                            tail_lines::Union{Nothing, Integer}=nothing)
    max_b = max(1, Int(max_bytes))
    if !isfile(path)
        return (text="", offset=0, next_offset=0, total_bytes=0, eof=true, truncated=false)
    end
    total = Int(filesize(path))
    if tail_lines !== nothing
        nlines = max(0, Int(tail_lines))
        start_pos = max(0, total - max_b)
        raw = open(path, "r") do io
            start_pos > 0 && seek(io, start_pos)
            read(io, min(max_b, total - start_pos))
        end
        text, _, _ = _slice_valid_utf8(raw; trim_leading=(start_pos > 0), trim_trailing=false)
        if nlines == 0
            text = ""
        else
            lines = split(text, '\n')
            if !isempty(lines) && isempty(lines[end])
                pop!(lines)
            end
            if length(lines) > nlines
                lines = lines[(end - nlines + 1):end]
            end
            text = join(lines, '\n')
        end
        return (text=text, offset=start_pos, next_offset=total, total_bytes=total,
                eof=true, truncated=(start_pos > 0))
    end

    off = clamp(Int(offset), 0, total)
    to_read = min(max_b, total - off)
    if to_read == 0
        return (text="", offset=off, next_offset=off, total_bytes=total,
                eof=(off >= total), truncated=false)
    end
    raw = open(path, "r") do io
        off > 0 && seek(io, off)
        read(io, to_read)
    end
    truncated = (off + to_read) < total
    text, _, consumed = _slice_valid_utf8(raw; trim_leading=false, trim_trailing=truncated)
    next_off = off + (consumed == 0 ? length(raw) : consumed)
    return (text=text, offset=off, next_offset=next_off, total_bytes=total,
            eof=(next_off >= total), truncated=(next_off < total))
end

const _DETACHED_JOB_SH_WRAPPER = """
"\$@"
_ec=\$?
printf '%d\\n' "\$_ec" > "\$PALETTE_JOB_EXIT_TMP" && mv -f "\$PALETTE_JOB_EXIT_TMP" "\$PALETTE_JOB_EXIT"
exit "\$_ec"
"""

"""
    Palette.spawn_job(cmd::Cmd; name="", cwd=pwd(), env=nothing, log_path=nothing) -> NamedTuple
    Palette.spawn_job(code_or_file::AbstractString; name="", file=false, project=nothing,
                      nthreads=1, blas_threads=1, cwd=pwd(), env=nothing, log_path=nothing) -> NamedTuple

Launch a detached, revival-proof asynchronous background job whose stdout and
stderr stream directly to a durable log file under `Palette.scratch_dir()/jobs`.
Defaults to `nthreads=1, blas_threads=1` for Julia snippets/scripts so background
work never saturates host CPUs. Manage with `poll_job`, `read_job_log`,
`wait_job`, `kill_job`, and `list_jobs`.
"""
function spawn_job(cmd::Cmd;
                   name::AbstractString="",
                   cwd::AbstractString=pwd(),
                   env::Union{Nothing, AbstractDict}=nothing,
                   log_path::Union{Nothing, AbstractString}=nothing,
                   _job_id::Union{Nothing, AbstractString}=nothing)
    return _timed_op("palette.job.spawn", () -> begin
        isempty(cmd.exec) && throw(ArgumentError("spawn_job: command cannot be empty"))
        work_dir = abspath(expanduser(String(cwd)))
        isdir(work_dir) || throw(ArgumentError("spawn_job: cwd does not exist: $work_dir"))

        job_id = _job_id === nothing ?
            "job-$(Dates.format(Dates.now(), "yyyymmdd_HHMMSS"))-$(bytes2hex(rand(UInt8, 4)))" :
            _validate_job_id(_job_id)
        jp = _job_paths(job_id; create=true)
        actual_log = log_path === nothing ? jp.log : abspath(expanduser(String(log_path)))
        mkpath(dirname(actual_log))
        # Touch log file so poll_job/read_job_log always find it immediately
        open(actual_log, "a") do _
        end

        merged_env = Dict{String, String}()
        for (k, v) in ENV
            merged_env[String(k)] = String(v)
        end
        if cmd.env !== nothing
            for pair in cmd.env
                idx = findfirst('=', pair)
                if idx !== nothing
                    merged_env[pair[1:prevind(pair, idx)]] = pair[nextind(pair, idx):end]
                end
            end
        end
        if env !== nothing
            for (k, v) in env
                merged_env[String(k)] = string(v)
            end
        end
        merged_env["PALETTE_JOB_ID"] = job_id
        merged_env["PALETTE_JOB_EXIT"] = jp.exit
        merged_env["PALETTE_JOB_EXIT_TMP"] = jp.exit_tmp

        wrapper_argv = String["/bin/sh", "-c", _DETACHED_JOB_SH_WRAPPER, "palette-job", cmd.exec...]
        run_cmd = detach(Cmd(Cmd(wrapper_argv); dir=work_dir, env=merged_env))
        proc = run(pipeline(run_cmd; stdin=devnull, stdout=actual_log, stderr=actual_log, append=true); wait=false)
        pid = Int(getpid(proc))
        # detach() calls setsid(), making the wrapper the process-group leader (pgid == pid).
        pgid = @static if Sys.isunix()
            g = Int(ccall(:getpgid, Cint, (Cint,), Cint(pid)))
            g > 0 ? g : pid
        else
            pid
        end
        started_at = time()
        job_name = isempty(strip(String(name))) ? basename(cmd.exec[1]) : String(strip(String(name)))
        meta = Dict{String, Any}(
            "id" => job_id,
            "name" => job_name,
            "pid" => pid,
            "pgid" => pgid,
            "argv" => collect(String, cmd.exec),
            "cwd" => work_dir,
            "log_path" => actual_log,
            "started_at" => started_at,
        )
        _atomic_write_text(jp.meta, JSON.json(meta, 2))
        lock(_JOB_LOCK) do
            ACTIVE_JOB_PROCS[job_id] = proc
        end
        return (
            id = job_id,
            name = job_name,
            pid = pid,
            pgid = pgid,
            status = :running,
            cwd = work_dir,
            log_path = actual_log,
            started_at = started_at,
        )
    end)
end

function spawn_job(code_or_file::AbstractString;
                   name::AbstractString="",
                   file::Bool=false,
                   project::Union{Nothing, AbstractString}=nothing,
                   nthreads::Integer=1,
                   blas_threads::Integer=1,
                   cwd::AbstractString=pwd(),
                   env::Union{Nothing, AbstractDict}=nothing,
                   log_path::Union{Nothing, AbstractString}=nothing)
    nt = Int(nthreads)
    bt = Int(blas_threads)
    (1 <= nt <= 256) || throw(ArgumentError("spawn_job: nthreads must be in 1..256, got $nt"))
    (1 <= bt <= 256) || throw(ArgumentError("spawn_job: blas_threads must be in 1..256, got $bt"))

    raw = String(code_or_file)
    job_id = "job-$(Dates.format(Dates.now(), "yyyymmdd_HHMMSS"))-$(bytes2hex(rand(UInt8, 4)))"
    raw_s = strip(raw)
    is_script_path = file || (!occursin('\n', raw) && ncodeunits(raw_s) <= 255 && endswith(raw_s, ".jl") && isfile(raw_s))
    script_path = if is_script_path
        p = abspath(expanduser(strip(raw)))
        isfile(p) || throw(ArgumentError("spawn_job: Julia script file does not exist: $p"))
        p
    else
        jp = _job_paths(job_id; create=true)
        _atomic_write_text(jp.script, raw * (endswith(raw, "\n") ? "" : "\n"))
        jp.script
    end

    proj = if project === nothing
        ap = Base.active_project()
        ap === nothing ? "" : dirname(String(ap))
    else
        strip(String(project))
    end

    julia_bin = joinpath(Sys.BINDIR, Base.julia_exename())
    argv = String[julia_bin, "--startup-file=no", "--threads=$(nt)"]
    if !isempty(proj)
        push!(argv, "--project=$(proj)")
    end
    push!(argv, script_path)

    job_env = Dict{String, String}(
        "JULIA_NUM_THREADS" => string(nt),
        "OPENBLAS_NUM_THREADS" => string(bt),
        "PALETTE_BLAS_THREADS" => string(bt),
    )
    if env !== nothing
        for (k, v) in env
            job_env[String(k)] = string(v)
        end
    end
    effective_name = isempty(strip(String(name))) ? (is_script_path ? basename(script_path) : "julia-job") : String(strip(String(name)))
    return spawn_job(Cmd(argv); name=effective_name, cwd=cwd, env=job_env, log_path=log_path, _job_id=job_id)
end

function _load_job_meta(job_id::AbstractString)
    jp = _job_paths(job_id; create=false)
    isfile(jp.meta) || throw(ArgumentError("Unknown background job $(repr(job_id))"))
    meta = read_json(jp.meta)
    return jp, meta
end

function _inspect_job_state(jp, meta::AbstractDict; tail_lines::Int=20)
    id = jp.id
    pid = Int(get(meta, "pid", 0))
    pgid = Int(get(meta, "pgid", pid))
    started_at = Float64(get(meta, "started_at", time()))
    log_path = String(get(meta, "log_path", jp.log))
    job_name = String(get(meta, "name", id))

    proc = lock(_JOB_LOCK) do
        get(ACTIVE_JOB_PROCS, id, nothing)
    end

    killed = isfile(jp.killed)
    ec = _read_exitcode_file(jp.exit)

    running = if ec !== nothing
        false
    elseif proc !== nothing
        process_running(proc)
    else
        _pid_alive(pid)
    end

    if !running && ec === nothing
        # Give atomic exit-file rename a tiny window if the process just exited.
        if proc !== nothing
            ec = _read_exitcode_file(jp.exit)
            if ec === nothing && process_exited(proc)
                ec = Int(proc.exitcode)
            end
        else
            ec = _read_exitcode_file(jp.exit)
        end
    end

    if !running && proc !== nothing
        lock(_JOB_LOCK) do
            delete!(ACTIVE_JOB_PROCS, id)
        end
    end

    status = if running
        :running
    elseif killed
        :killed
    elseif ec === 0
        :done
    else
        :failed
    end

    finished_at = if !running && isfile(jp.exit)
        Float64(mtime(jp.exit))
    elseif !running && isfile(jp.killed)
        Float64(mtime(jp.killed))
    else
        time()
    end
    elapsed_s = max(0.0, (running ? time() : finished_at) - started_at)
    log_bytes = isfile(log_path) ? Int(filesize(log_path)) : 0
    tail = tail_lines > 0 ? _read_tail_lines(log_path, tail_lines) : ""

    return (
        id = id,
        name = job_name,
        pid = pid,
        pgid = pgid,
        status = status,
        running = (status === :running),
        exitcode = ec,
        elapsed_s = round(elapsed_s; digits=3),
        log_path = log_path,
        log_bytes = log_bytes,
        tail = tail,
    )
end

"""
    Palette.poll_job(job_id; tail_lines=20) -> NamedTuple

Non-blocking (< 1 ms) status probe for a background job created by `spawn_job`.
Works both within the spawning session and after kernel revival.
"""
function poll_job(job_id::AbstractString; tail_lines::Integer=20)
    return _timed_op("palette.job.poll", () -> begin
        jp, meta = _load_job_meta(job_id)
        return _inspect_job_state(jp, meta; tail_lines=Int(tail_lines))
    end)
end

"""
    Palette.read_job_log(job_id; offset=0, max_bytes=16384, tail_lines=nothing) -> NamedTuple

Read a UTF-8-safe bounded chunk (incremental via `offset` -> `next_offset`) or
the last `tail_lines` lines from a background job's log file.
"""
function read_job_log(job_id::AbstractString;
                      offset::Integer=0,
                      max_bytes::Integer=16384,
                      tail_lines::Union{Nothing, Integer}=nothing)
    return _timed_op("palette.job.read_log", () -> begin
        jp, meta = _load_job_meta(job_id)
        log_path = String(get(meta, "log_path", jp.log))
        return _read_bounded_file(log_path; offset=offset, max_bytes=max_bytes, tail_lines=tail_lines)
    end)
end

"""
    Palette.kill_job(job_id; grace_s=2.0) -> NamedTuple

Terminate a running background job's entire process group (`SIGTERM`, then
`SIGKILL` after `grace_s`) and return its updated `poll_job` status.
"""
function kill_job(job_id::AbstractString; grace_s::Real=2.0)
    return _timed_op("palette.job.kill", () -> begin
        jp, meta = _load_job_meta(job_id)
        st = _inspect_job_state(jp, meta; tail_lines=0)
        if st.running
            _atomic_write_text(jp.killed, string(time()) * "\n")
            pid = st.pid
            pgid = st.pgid > 0 ? st.pgid : pid
            @static if Sys.isunix()
                # Signal entire detached process group first, then wrapper pid
                ccall(:kill, Cint, (Cint, Cint), Cint(-pgid), Cint(15)) # SIGTERM
                ccall(:kill, Cint, (Cint, Cint), Cint(pid), Cint(15))
                deadline = time() + max(0.05, Float64(grace_s))
                while time() < deadline && _pid_alive(pid)
                    sleep(0.05)
                end
                if _pid_alive(pid)
                    ccall(:kill, Cint, (Cint, Cint), Cint(-pgid), Cint(9)) # SIGKILL
                    ccall(:kill, Cint, (Cint, Cint), Cint(pid), Cint(9))
                    t_end = time() + 0.5
                    while time() < t_end && _pid_alive(pid)
                        sleep(0.02)
                    end
                end
            else
                proc = lock(_JOB_LOCK) do
                    get(ACTIVE_JOB_PROCS, jp.id, nothing)
                end
                proc !== nothing && kill(proc)
            end
        end
        return _inspect_job_state(jp, meta; tail_lines=20)
    end)
end

"""
    Palette.wait_job(job_id; timeout_s=30.0, interval_s=0.1, tail_lines=20) -> NamedTuple

Yielding bounded wait for a background job. Returns `poll_job(job_id)` as soon
as the job finishes or `timeout_s` elapses (never kills the job on timeout).
"""
function wait_job(job_id::AbstractString;
                  timeout_s::Real=30.0,
                  interval_s::Real=0.1,
                  tail_lines::Integer=20)
    return _timed_op("palette.job.wait", () -> begin
        jp, meta = _load_job_meta(job_id)
        deadline = time() + max(0.0, Float64(timeout_s))
        step = clamp(Float64(interval_s), 0.01, 2.0)
        while true
            st = _inspect_job_state(jp, meta; tail_lines=0)
            (!st.running || time() >= deadline) && return _inspect_job_state(jp, meta; tail_lines=Int(tail_lines))
            sleep(min(step, max(0.01, deadline - time())))
        end
    end)
end

"""
    Palette.list_jobs(; include_finished=true) -> Vector{NamedTuple}

List background jobs tracked in `jobs_dir()` (including jobs started before a
kernel revival), newest first.
"""
function list_jobs(; include_finished::Bool=true)
    return _timed_op("palette.job.list", () -> begin
        jdir = jobs_dir(; create=false)
        isdir(jdir) || return NamedTuple[]
        entries = Tuple{Float64, NamedTuple}[]
        for fn in readdir(jdir)
            endswith(fn, ".meta.json") || continue
            id = chopsuffix(fn, ".meta.json")
            try
                jp, meta = _load_job_meta(id)
                st = _inspect_job_state(jp, meta; tail_lines=0)
                (!include_finished && !st.running) && continue
                push!(entries, (Float64(get(meta, "started_at", 0.0)), st))
            catch
            end
        end
        sort!(entries; by=first, rev=true)
        return [e[2] for e in entries]
    end)
end

# ==============================================================================
# Workspace Scratch Lifecycle: clear_scratch!
# ==============================================================================

function _dir_tree_size(path::AbstractString)::Tuple{Int, Int}
    if isfile(path) || islink(path)
        return (1, Int(filesize(path)))
    elseif isdir(path)
        nfiles = 0
        nbytes = 0
        for (root, _, files) in walkdir(path; onerror = _ -> nothing)
            for f in files
                fp = joinpath(root, f)
                nfiles += 1
                nbytes += try Int(filesize(fp)) catch; 0 end
            end
        end
        return (nfiles, nbytes)
    end
    return (0, 0)
end

"""
    Palette.clear_scratch!(; include_jobs=false, older_than_s=0.0, dry_run=false, reset_cache=false) -> NamedTuple

Remove temporary files from `Palette.scratch_dir()`. Preserves `jobs/` unless
`include_jobs=true`, and ALWAYS protects currently `:running` background jobs.
Set `reset_cache=true` to also clear `clear_cache!()`.
"""
function clear_scratch!(;
                        include_jobs::Bool=false,
                        older_than_s::Real=0.0,
                        dry_run::Bool=false,
                        reset_cache::Bool=false)
    return _timed_op("palette.clear_scratch", () -> begin
        sdir = scratch_dir(; create=false)
        removed_files = 0
        removed_bytes = 0
        kept_active_jobs = 0
        cutoff = older_than_s > 0 ? (time() - Float64(older_than_s)) : Inf

        if isdir(sdir)
            for name in readdir(sdir)
                p = joinpath(sdir, name)
                if name == "jobs" && isdir(p)
                    if !include_jobs
                        continue
                    end
                    # Protect any running job's files even when include_jobs=true
                    active_prefixes = Set{String}()
                    for fn in readdir(p)
                        endswith(fn, ".meta.json") || continue
                        jid = chopsuffix(fn, ".meta.json")
                        try
                            jp, meta = _load_job_meta(jid)
                            st = _inspect_job_state(jp, meta; tail_lines=0)
                            if st.running
                                push!(active_prefixes, jid)
                                kept_active_jobs += 1
                            end
                        catch
                        end
                    end
                    for fn in readdir(p)
                        any(pref -> startswith(fn, pref), active_prefixes) && continue
                        fp = joinpath(p, fn)
                        older_than_s > 0 && mtime(fp) > cutoff && continue
                        nf, nb = _dir_tree_size(fp)
                        dry_run || rm(fp; recursive=true, force=true)
                        removed_files += nf
                        removed_bytes += nb
                    end
                else
                    older_than_s > 0 && mtime(p) > cutoff && continue
                    nf, nb = _dir_tree_size(p)
                    dry_run || rm(p; recursive=true, force=true)
                    removed_files += nf
                    removed_bytes += nb
                end
            end
        end

        cleared_cache = (!dry_run && reset_cache) ? clear_cache!() : 0
        return (
            dir = sdir,
            dry_run = dry_run,
            removed_files = removed_files,
            removed_bytes = removed_bytes,
            kept_active_jobs = kept_active_jobs,
            cleared_cache_entries = cleared_cache,
        )
    end)
end

# ==============================================================================
# Safe Atomic Exact-Match File Patching + Syntax Check + Pharos Sync
# ==============================================================================

function _compact_diff_preview(old_s::AbstractString, new_s::AbstractString; max_chars::Int=1600)::String
    old_lines = split(String(old_s), '\n')
    new_lines = split(String(new_s), '\n')
    lo = 1
    n_old = length(old_lines)
    n_new = length(new_lines)
    while lo <= n_old && lo <= n_new && old_lines[lo] == new_lines[lo]
        lo += 1
    end
    hi_old = n_old
    hi_new = n_new
    while hi_old >= lo && hi_new >= lo && old_lines[hi_old] == new_lines[hi_new]
        hi_old -= 1
        hi_new -= 1
    end
    (lo > hi_old && lo > hi_new) && return ""
    ctx_lo = max(1, lo - 1)
    ctx_hi_old = min(n_old, hi_old + 1)
    ctx_hi_new = min(n_new, hi_new + 1)
    io = IOBuffer()
    println(io, "@@ -$(lo),$(max(0, hi_old - lo + 1)) +$(lo),$(max(0, hi_new - lo + 1)) @@")
    if ctx_lo < lo
        println(io, " ", old_lines[ctx_lo])
    end
    for i in lo:hi_old
        println(io, "-", old_lines[i])
    end
    for i in lo:hi_new
        println(io, "+", new_lines[i])
    end
    if ctx_hi_old > hi_old && ctx_hi_new > hi_new
        println(io, " ", old_lines[ctx_hi_old])
    end
    out = String(take!(io))
    return ncodeunits(out) <= max_chars ? out : first(out, max_chars) * "\n... [diff truncated]"
end

"""
    Palette.patch_file(path, target, replacement; dry_run=false, check_syntax=true,
                       refresh_graph=true, allow_multiple=false, graph=nothing, root=nothing) -> NamedTuple

Atomic exact-match file replacement for operator sessions. Fails closed if
`target` matches 0 times or > 1 times (unless `allow_multiple=true`), validates
`.jl` files with `Meta.parseall` BEFORE touching disk when `check_syntax=true`,
writes atomically preserving permissions, and incrementally refreshes any loaded
Pharos `CodeGraph` containing `path`.
"""
function patch_file(path::AbstractString,
                    target::AbstractString,
                    replacement::AbstractString;
                    dry_run::Bool=false,
                    check_syntax::Bool=true,
                    check_polyglot::Bool=true,
                    polyglot_timeout_s::Real=10.0,
                    refresh_graph::Bool=true,
                    allow_multiple::Bool=false,
                    graph=nothing,
                    root=nothing,
                    verify::Union{Nothing, Function, AbstractString, Cmd}=nothing,
                    verify_timeout_s::Real=30.0)
    return _timed_op("palette.patch_file", () -> begin
        ap = abspath(expanduser(String(path)))
        isfile(ap) || throw(ArgumentError("patch_file: file not found: $ap"))
        tgt = String(target)
        rep = String(replacement)
        isempty(tgt) && throw(ArgumentError("patch_file: target cannot be empty"))

        old_content = read(ap, String)
        matches = collect(findall(tgt, old_content))
        nmatches = length(matches)
        nmatches == 0 && throw(ArgumentError("patch_file: target text not found in $ap"))
        (nmatches > 1 && !allow_multiple) &&
            throw(ArgumentError("patch_file: target text matched $nmatches locations in $ap (provide more context or pass allow_multiple=true)"))

        new_content = replace(old_content, tgt => rep)

        if check_syntax && endswith(ap, ".jl")
            try
                ex = Meta.parseall(new_content; filename=ap)
                err_msg = check_parse_errors(ex)
                err_msg !== nothing &&
                    throw(ArgumentError("patch_file: replacement introduces Julia syntax error in $ap: $(err_msg)"))
            catch e
                e isa ArgumentError && rethrow()
                throw(ArgumentError("patch_file: replacement introduces Julia syntax error in $ap: $(sprint(showerror, e))"))
            end
        end

        before_sha = bytes2hex(sha256(old_content))
        after_sha = bytes2hex(sha256(new_content))
        preview = _compact_diff_preview(old_content, new_content)
        reparsed = String[]
        nlsp_res = nothing
        nlsp_summary = ""
        poly_res = nothing
        poly_summary = ""
        verify_ok = true
        verify_summary = "skip"

        if !dry_run && new_content != old_content
            fmode = try
                filemode(ap)
            catch
                nothing
            end
            _atomic_write_text(ap, new_content; mode=fmode)
            if refresh_graph
                g = try
                    (graph !== nothing || root !== nothing || ACTIVE_CODEGRAPH_ROOT[] !== nothing || LAST_CODEGRAPH_ROOT[] !== nothing) ?
                        _resolve_query_graph(graph, root) : nothing
                catch
                    nothing
                end
                if g !== nothing
                    g_root = Pharos._normroot(g.root)
                    norm_ap = replace(normpath(ap), '\\' => '/')
                    prefix = g_root == "/" ? "/" : g_root * "/"
                    if startswith(norm_ap, prefix)
                        rel = norm_ap[ncodeunits(prefix)+1:end]
                        Pharos.refresh!(g; files=String[rel])
                        append!(reparsed, get(g.last, "reparsed_paths", String[]))
                        nlsp_res = get(g.last, "neurallsp", nothing)
                    end
                end
            end
            if nlsp_res === nothing && endswith(ap, ".jl")
                hook = _NEURALLSP_LINT_HOOK_SUMMARY[]
                if hook !== nothing
                    t_lint0 = time_ns()
                    nlsp_res = try
                        s = Base.invokelatest(hook, String[ap]; target=ap)
                        s === nothing ? nothing : merge(s, (elapsed_ms = round((time_ns() - t_lint0) / 1.0e6; digits=3),))
                    catch err
                        (err isa InterruptException || err isa OutOfMemoryError) && rethrow()
                        nothing
                    end
                end
            end
            if nlsp_res !== nothing
                ms_str = (:elapsed_ms in propertynames(nlsp_res)) ? " ($(getproperty(nlsp_res, :elapsed_ms)) ms)" : ""
                if nlsp_res.error_count == 0 && nlsp_res.warning_count == 0
                    nlsp_summary = "[nlsp] $(basename(ap)): 0e/0w$(ms_str)"
                else
                    first_hint = if !isempty(nlsp_res.diagnostics)
                        d = first(nlsp_res.diagnostics)
                        " — first: $(d.code) L$(d.line)"
                    else
                        ""
                    end
                    nlsp_summary = "[nlsp] $(basename(ap)): $(nlsp_res.error_count)e/$(nlsp_res.warning_count)w$(first_hint)$(ms_str)"
                end
                println(nlsp_summary)
                if (!nlsp_res.ok || nlsp_res.warning_count > 0 || nlsp_res.error_count > 0) && !isempty(nlsp_res.terminal)
                    println(nlsp_res.terminal)
                end
            end
            if check_polyglot && !endswith(lowercase(ap), ".jl")
                poly_res = _polyglot_check_file(ap; timeout_s = Float64(polyglot_timeout_s))
                if !poly_res.skipped && !isempty(poly_res.summary)
                    poly_summary = poly_res.summary
                    println(poly_summary)
                end
            end
            if verify !== nothing
                if verify isa Function
                    verify_ok, verify_summary = try
                        res_v = verify(ap)
                        ok_v = res_v isa Bool ? res_v : true
                        (ok_v, ok_v ? "PASS" : "FAIL")
                    catch err
                        (err isa InterruptException || err isa OutOfMemoryError) && rethrow()
                        (false, digest_stacktrace("ERROR: " * sprint(showerror, err)))
                    end
                elseif verify isa AbstractString
                    sv = sandbox_eval(String(verify); timeout_s = Float64(verify_timeout_s))
                    verify_ok = sv.ok
                    raw_v = isempty(sv.stderr) ? sv.stdout : (sv.stdout * "\n" * sv.stderr)
                    verify_summary = digest_test_output(raw_v)
                else
                    cv = _run_bounded_check(verify; timeout_s = Float64(verify_timeout_s))
                    verify_ok = cv.ok
                    raw_v = isempty(cv.stderr) ? cv.stdout : (cv.stdout * "\n" * cv.stderr)
                    verify_summary = digest_test_output(raw_v)
                end
            end
        end

        nlsp_ok = nlsp_res === nothing || nlsp_res.error_count == 0
        overall_ok = nlsp_ok && verify_ok
        nlsp_tag = nlsp_res === nothing ? "n/a" : "$(nlsp_res.error_count)e/$(nlsp_res.warning_count)w"
        ver_tag = verify === nothing ? "skip" : (verify_ok ? "PASS" : "FAIL")
        sha16 = String(SubString(after_sha, 1, 16))
        act_tag = dry_run ? "DRY-RUN" : "APPLIED"
        compact_verdict = "$(overall_ok ? "OK" : "FAIL") | $(act_tag) $(basename(ap)) (sha=$(sha16), delta=$(ncodeunits(new_content) - ncodeunits(old_content))B) | nlsp=$(nlsp_tag) | verify=$(ver_tag)"

        return (
            ok = overall_ok,
            applied = !dry_run,
            changed = (new_content != old_content),
            path = ap,
            replacements = nmatches,
            before_sha256 = before_sha,
            after_sha256 = after_sha,
            bytes_delta = ncodeunits(new_content) - ncodeunits(old_content),
            reparsed_paths = reparsed,
            diff_preview = preview,
            neurallsp = nlsp_res,
            nlsp_summary = nlsp_summary,
            polyglot = poly_res,
            polyglot_summary = poly_summary,
            verify_ok = verify_ok,
            verify_summary = verify_summary,
            compact_verdict = compact_verdict,
        )
    end)
end

# ==============================================================================
# Darwin Wave 3: Disposable Isolated Subprocess Evaluator (sandbox_eval)
# ==============================================================================

function _merge_subprocess_env(base_overrides::Dict{String, String}, extra::AbstractDict)::Dict{String, String}
    merged = Dict{String, String}()
    for (k, v) in ENV
        merged[String(k)] = String(v)
    end
    for (k, v) in base_overrides
        merged[k] = v
    end
    for (k, v) in extra
        merged[String(k)] = string(v)
    end
    return merged
end

function _run_detached_timed_cmd(
    argv::Vector{String},
    work_dir::AbstractString,
    merged_env::Dict{String, String},
    t_lim::Float64,
    out_path::AbstractString,
    err_path::AbstractString,
)
    t0 = time_ns()
    kill_timer = Ref{Union{Timer, Nothing}}(nothing)
    timed_out = Ref(false)
    pid = 0
    proc::Union{Nothing, Base.Process} = nothing

    detached_cmd = Cmd(ignorestatus(Cmd(argv)); dir=String(work_dir), env=merged_env, detach=true)
    proc = open(out_path, "w") do o_io
        open(err_path, "w") do e_io
            run(pipeline(detached_cmd; stdin=devnull, stdout=o_io, stderr=e_io); wait=false)
        end
    end
    pid = try
        Int(getpid(proc))
    catch
        0
    end

    timer = Timer(t_lim) do _
        if proc !== nothing && process_running(proc)
            timed_out[] = true
            _kill_process_group(proc, pid, Base.SIGTERM)
            kill_timer[] = Timer(0.2) do _
                proc !== nothing && process_running(proc) && _kill_process_group(proc, pid, Base.SIGKILL)
            end
        end
    end

    try
        wait(proc)
    catch e
        e isa InterruptException || rethrow()
        timed_out[] = true
        _kill_process_group(proc, pid, Base.SIGKILL)
        try
            wait(proc)
        catch
        end
        rethrow()
    finally
        close(timer)
        kt = kill_timer[]
        kt === nothing || close(kt)
        if proc !== nothing && process_running(proc)
            _kill_process_group(proc, pid, Base.SIGKILL)
            try
                wait(proc)
            catch
            end
        end
    end

    out_s = isfile(out_path) ? read(out_path, String) : ""
    err_s = isfile(err_path) ? read(err_path, String) : ""
    exit_code = if timed_out[]
        124
    elseif proc.termsignal > 0
        128 + Int(proc.termsignal)
    else
        Int(proc.exitcode)
    end
    elapsed_s = (time_ns() - t0) / 1.0e9
    return (
        ok = !timed_out[] && exit_code == 0,
        exit_code = exit_code,
        timed_out = timed_out[],
        stdout = out_s,
        stderr = err_s,
        elapsed_s = elapsed_s,
    )
end

function _gnu_time_path()::Union{Nothing, String}
    Sys.isunix() || return nothing
    for cand in ("/usr/bin/time", Sys.which("time"))
        cand === nothing && continue
        isfile(cand) || continue
        ok = try
            success(pipeline(`$cand --version`; stdout=devnull, stderr=devnull))
        catch
            false
        end
        ok && return String(cand)
    end
    return nothing
end

function _parse_time_v(text::AbstractString)
    rss_kb = 0
    swaps = 0
    m_rss = match(r"Maximum resident set size \(kbytes\):\s*([0-9]+)", text)
    m_rss !== nothing && (rss_kb = something(tryparse(Int, m_rss.captures[1]), 0))
    m_swaps = match(r"Swaps:\s*([0-9]+)", text)
    m_swaps !== nothing && (swaps = something(tryparse(Int, m_swaps.captures[1]), 0))
    return (max_rss_mib = round(Float64(rss_kb) / 1024.0; digits=2), swaps = swaps)
end

function _tail_summary(out_s::AbstractString, err_s::AbstractString; max_lines::Int=40, max_bytes::Int=4096)::String
    combined = isempty(err_s) ? String(out_s) :
               isempty(out_s) ? String(err_s) : (String(out_s) * "\n" * String(err_s))
    lines = split(chomp(combined), '\n')
    length(lines) > max_lines && (lines = lines[(end - max_lines + 1):end])
    txt = join(lines, '\n')
    if ncodeunits(txt) > max_bytes
        start_idx = max(1, ncodeunits(txt) - max_bytes + 1)
        while start_idx <= ncodeunits(txt) && !isvalid(txt, start_idx)
            start_idx += 1
        end
        txt = SubString(txt, start_idx)
    end
    return String(txt)
end

"""
    Palette.sandbox_eval(code::AbstractString; check_bounds=:auto, nthreads=1, max_threads=nothing, timeout_s=30.0, project=nothing, env=Dict{String, String}())
        -> NamedTuple{(:ok, :exit_code, :timed_out, :stdout, :stderr, :wall_ms), Tuple{Bool, Int, Bool, String, String, Float64}}

Evaluate Julia `code` in a fresh, disposable `julia --startup-file=no --threads=<threads> --check-bounds=<check_bounds>`
subprocess so destructive global mutations (e.g. `Base` type piracy), package loads,
crashes, or runaway hangs cannot contaminate the parent Julia session. Forces
`JULIA_NUM_THREADS=<threads>` and `OPENBLAS_NUM_THREADS=1` (both overridable via `env`),
kills the child process group cleanly on `timeout_s` without leaving zombies, and captures
`stdout`, `stderr`, `exit_code`, and `wall_ms`. Defaults to `check_bounds=:auto` so shared
precompile caches are not invalidated.
"""
function sandbox_eval(
    code::AbstractString;
    nthreads::Integer = 1,
    max_threads::Union{Nothing, Integer} = nothing,
    check_bounds::Union{Symbol, AbstractString} = :auto,
    timeout_s::Real = 30.0,
    project::Union{Nothing, AbstractString} = nothing,
    env::AbstractDict = Dict{String, String}(),
)
    nt = Int(max_threads === nothing ? nthreads : max_threads)
    nt >= 1 || throw(ArgumentError("sandbox_eval: max_threads/nthreads must be >= 1, got $nt"))
    cb = lowercase(strip(String(check_bounds)))
    cb in ("yes", "no", "auto") || throw(ArgumentError("sandbox_eval: check_bounds must be :yes, :no, or :auto, got $(repr(check_bounds))"))
    t_lim = Float64(timeout_s)
    (isfinite(t_lim) && t_lim > 0.0) || throw(ArgumentError("sandbox_eval: timeout_s must be finite and > 0, got $timeout_s"))

    return _timed_op("palette.sandbox_eval", () -> begin
        proj = if project === nothing
            ap = Base.active_project()
            ap === nothing ? "" : dirname(String(ap))
        else
            strip(String(project))
        end

        julia_bin = joinpath(Sys.BINDIR, Base.julia_exename())
        tmp_dir = mktempdir(; prefix="palette_sandbox_eval_")
        script_path = joinpath(tmp_dir, "eval.jl")
        out_path = joinpath(tmp_dir, "stdout.txt")
        err_path = joinpath(tmp_dir, "stderr.txt")

        try
            src = String(code)
            write(script_path, src * (isempty(src) || endswith(src, '\n') ? "" : "\n"))

            argv = String[julia_bin, "--startup-file=no", "--threads=$(nt)", "--check-bounds=$(cb)"]
            if !isempty(proj)
                push!(argv, "--project=$(proj)")
            end
            push!(argv, script_path)

            merged_env = _merge_subprocess_env(Dict(
                "JULIA_NUM_THREADS" => string(nt),
                "OPENBLAS_NUM_THREADS" => "1",
                "PALETTE_BLAS_THREADS" => "1",
            ), env)

            work_dir = !isempty(WORKSPACE_ROOT[]) && isdir(WORKSPACE_ROOT[]) ? WORKSPACE_ROOT[] : pwd()
            res = _run_detached_timed_cmd(argv, work_dir, merged_env, t_lim, out_path, err_path)
            wall_ms = round(res.elapsed_s * 1000.0; digits=3)
            return (
                ok = res.ok,
                exit_code = res.exit_code,
                timed_out = res.timed_out,
                stdout = res.stdout,
                stderr = res.stderr,
                wall_ms = wall_ms,
            )
        finally
            rm(tmp_dir; recursive=true, force=true)
        end
    end)
end

"""
    Palette.pkg_test(pkg_dir::AbstractString; offline=true, max_threads=1, timeout_s=600)
        -> NamedTuple{(:passed, :exitcode, :elapsed_s, :max_rss_mib, :swaps, :summary_tail), Tuple{Bool, Int, Float64, Float64, Int, String}}

Run an isolated single-purpose `Pkg.test()` subprocess for `pkg_dir` enforcing
`JULIA_PKG_OFFLINE`, `JULIA_NUM_THREADS=max_threads`, `OPENBLAS_NUM_THREADS=1`, and
`OMP_NUM_THREADS=1`, with clean timeout termination and GNU `/usr/bin/time -v`
Max RSS (`MiB`) and `Swaps` telemetry when available.
"""
function pkg_test(
    pkg_dir::AbstractString;
    offline::Bool = true,
    max_threads::Integer = 1,
    timeout_s::Real = 600,
)
    dir = abspath(expanduser(strip(String(pkg_dir))))
    isdir(dir) || throw(ArgumentError("pkg_test: package directory does not exist: $dir"))
    isfile(joinpath(dir, "Project.toml")) || throw(ArgumentError("pkg_test: missing Project.toml in $dir"))
    nt = Int(max_threads)
    nt >= 1 || throw(ArgumentError("pkg_test: max_threads must be >= 1, got $nt"))
    t_lim = Float64(timeout_s)
    (isfinite(t_lim) && t_lim > 0.0) || throw(ArgumentError("pkg_test: timeout_s must be finite and > 0, got $timeout_s"))

    return _timed_op("palette.pkg_test", () -> begin
        julia_bin = joinpath(Sys.BINDIR, Base.julia_exename())
        tmp_dir = mktempdir(; prefix="palette_pkg_test_")
        out_path = joinpath(tmp_dir, "stdout.txt")
        err_path = joinpath(tmp_dir, "stderr.txt")
        time_path = joinpath(tmp_dir, "time_v.txt")
        try
            julia_argv = String[julia_bin, "--startup-file=no", "--threads=$(nt)", "--project=$(dir)", "-e", "using Pkg; Pkg.test()"]
            gnu_time = _gnu_time_path()
            argv = gnu_time === nothing ? julia_argv : vcat(String[gnu_time, "-v", "-o", time_path], julia_argv)

            merged_env = _merge_subprocess_env(Dict(
                "JULIA_PKG_OFFLINE" => offline ? "true" : "false",
                "JULIA_NUM_THREADS" => string(nt),
                "OPENBLAS_NUM_THREADS" => "1",
                "OMP_NUM_THREADS" => "1",
                "PALETTE_BLAS_THREADS" => "1",
            ), Dict{String, String}())
            # Strip caller Pkg.test()/session project & load-path overrides so the
            # isolated subprocess always resolves `--project=$(dir)` and `@stdlib`.
            delete!(merged_env, "JULIA_PROJECT")
            delete!(merged_env, "JULIA_LOAD_PATH")

            res = _run_detached_timed_cmd(argv, dir, merged_env, t_lim, out_path, err_path)
            rss_mib, swaps = (gnu_time !== nothing && isfile(time_path)) ? _parse_time_v(read(time_path, String)) : (0.0, 0)
            tail = _tail_summary(res.stdout, res.stderr)
            return (
                passed = res.ok,
                exitcode = res.exit_code,
                elapsed_s = round(res.elapsed_s; digits=3),
                max_rss_mib = rss_mib,
                swaps = swaps,
                summary_tail = tail,
            )
        finally
            rm(tmp_dir; recursive=true, force=true)
        end
    end)
end
