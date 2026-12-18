# The turn machinery of runtime/scripts/session_loop.jl: capturing a turn's output,
# running it under a deadline, and shaping its value for the protocol. It
# lives in the package so its native code is cached with the package; as
# part of the unprecompiled script it compiled in every new kernel, about
# seven seconds before the first reply.

# Enough for any output a model can use; the host applies its own tighter cap.
const MAX_OUTPUT_BYTES = 256 * 1024
const MAX_DATA_JSON_BYTES = 256 * 1024

# Output is whatever bytes the turn printed. JSON.jl copies invalid UTF-8
# into the line as-is, and the reader rejected the whole line.
valid_utf8(s::String) = isvalid(s) ? s : String(map(c -> isvalid(c) ? c : '\ufffd', collect(s)))

function safe_json(x)
    json = try
        JSON.json(x)
    catch
        JSON.json(string(x))
    end
    return valid_utf8(json)
end

# Julia-level stdout and stderr for a turn: every write is one write(2) to
# the capture file, which fd 1 and fd 2 (and so every `run` child) also
# point at. Writes land in the order they happen, with no buffering and no
# task switch; through a libuv pipe each `println` cost ~50us, and printing
# 10^6 lines outran the turn limit.
struct FdWriter <: IO
    fd::Cint
    target::IOStream
end
function Base.unsafe_write(w::FdWriter, p::Ptr{UInt8}, n::UInt)
    done = 0
    while done < n
        r = ccall(:write, Cssize_t, (Cint, Ptr{UInt8}, Csize_t), w.fd, p + done, n - done)
        if r < 0
            Libc.errno() == Libc.EINTR && continue
            throw(SystemError("write", Libc.errno()))
        end
        done += r
    end
    return Int(n)
end
Base.write(w::FdWriter, b::UInt8) = (r = Ref(b); GC.@preserve r unsafe_write(w, Base.unsafe_convert(Ptr{UInt8}, r), UInt(1)))
function Base.write(w::FdWriter, s::Union{String, SubString{String}})
    n = ncodeunits(s)
    n == 0 && return 0
    return GC.@preserve s unsafe_write(w, pointer(s), UInt(n))
end
function Base.write(w::FdWriter, a::Vector{UInt8})
    n = length(a)
    n == 0 && return 0
    return GC.@preserve a unsafe_write(w, pointer(a), UInt(n))
end
Base.isopen(::FdWriter) = true
Base.iswritable(::FdWriter) = true
Base.isreadable(::FdWriter) = false
Base.bytesavailable(::FdWriter) = 0
Base.eof(::FdWriter) = true
Base.read(::FdWriter, ::Type{UInt8}) = throw(EOFError())
Base.displaysize(::FdWriter) = (24, 80)
Base.lock(::FdWriter) = nothing
Base.unlock(::FdWriter) = nothing
Base.flush(::FdWriter) = nothing

# `redirect_stdout(devnull) do ... end` in turn code restores the stream it
# found, which is an FdWriter, and Base has no method for that: the idiom
# threw, and a redirect to a file left fd 1 on that file for the rest of the
# turn, so everything printed after it was lost.
function (f::Base.RedirectStdStream)(w::FdWriter)
    f.unix_fd in (1, 2) || throw(ArgumentError("cannot redirect fd $(f.unix_fd) to an FdWriter"))
    f(w.target)
    Base._redirect_io_global(w, f.unix_fd)
    return w
end

# tempdir() is looked up when a turn runs: this file is precompiled, and a
# constant would hold the build machine's temp directory. The pid keeps two
# processes sharing one temp directory (precompiling on the host, or test
# runs) from removing each other's capture file.
capture_path() = joinpath(tempdir(), "palette-turn-output-$(getpid())")

_close_capture_stream!() = (rm(capture_path(); force=true); nothing)

const _CAPTURE_ACTIVE = Ref{Bool}(false)

# Runs `f` with fd 1 and fd 2 on a fresh append-only file. At the end of every
# turn the file is closed and rotated via `keep_for_late_output!` so even an
# orphaned process that is no longer a child in `sandbox_pids()` cannot lose
# its late output or bleed unlabelled output into a later turn.
# Re-entrant/nested calls use an isolated scratch file so they never interfere
# with an active outer capture stream.
function capture_output(@nospecialize(f))
    # Boxed so the closures below compile once, not once per caller: the
    # first real turn compiled them again for its own closure type (0.7s).
    fn = Ref{Function}(f)
    nested = _CAPTURE_ACTIVE[]
    path = nested ? "$(capture_path())-nested-$(LATE_SEQ[] += 1)" : capture_path()
    rm(path; force=true)
    file = open(path, "a+")
    value = nothing
    nested || (_CAPTURE_ACTIVE[] = true)
    try
        try
            redirect_stdout(file) do
                redirect_stderr(file) do
                    Base._redirect_io_global(FdWriter(1, file), 1)
                    Base._redirect_io_global(FdWriter(2, file), 2)
                    value = fn[]()
                end
            end
        finally
            flush(file)
            close(file)
        end
        total = filesize(path)
        output = total == 0 ? "" : String(open(io -> read(io, min(total, MAX_OUTPUT_BYTES)), path))
        keep_for_late_output!(path, total)
        total > MAX_OUTPUT_BYTES && (output *= "\n[output truncated: $total bytes total]")
        return value, output
    finally
        nested || (_CAPTURE_ACTIVE[] = false)
    end
end

# A process a call left running keeps writing to that call's capture file.
# The last few are kept, renamed, and what grows in them after their call is
# reported as background output at the start of the next call.
const LATE_FILES = Tuple{String, Int}[]
const KEEP_LATE_FILES = 32
const LATE_SEQ = Ref(0)

function keep_for_late_output!(path::String, total::Int)
    late = "$path-$(LATE_SEQ[] += 1)"
    Base.Filesystem.rename(path, late)
    push!(LATE_FILES, (late, total))
    while length(LATE_FILES) > KEEP_LATE_FILES
        rm(popfirst!(LATE_FILES)[1]; force=true)
    end
    return
end

function late_output()
    isempty(LATE_FILES) && return ""
    parts = String[]
    for (i, (path, read_to)) in enumerate(LATE_FILES)
        total = isfile(path) ? filesize(path) : 0
        total > read_to || continue
        skip = max(read_to, total - MAX_BACKGROUND_BYTES)
        push!(parts, open(f -> (seek(f, skip); String(read(f))), path))
        LATE_FILES[i] = (path, drop_reported!(path, total))
    end
    return join(parts)
end

# The session module's name is an internal uuid, and types defined by turn
# code print qualified with it (`Main.KernelScope_2d97….P(3)`).
function scrub(s::AbstractString)
    name = string(nameof(get_kernel_state().eval_module))
    return replace(s, "Main.$name." => "", "$name." => "", "Main.$name" => "Main", name => "Main")
end
scrub(x) = x

const TEST_PKG = Base.PkgId(Base.UUID("8dfed614-e22c-5e08-85e1-65c5234f0b40"), "Test")

# A passing `include("test/runtests.jl")` returns its DefaultTestSet, whose
# default display dumps every nested testset down to each one's RNG state:
# 14,000 to 25,000 characters a run in the traces, all of it elided. It is
# shown as its counts, and the testset itself stays in `ans`.
function testset_summary(value)
    test = get(Base.loaded_modules, TEST_PKG, nothing)
    test === nothing && return nothing
    value isa test.DefaultTestSet || return nothing
    c = Base.invokelatest(test.get_test_counts, value)
    return "Test.DefaultTestSet \"$(value.description)\": $(c.passes + c.cumulative_passes) passed, " *
           "$(c.fails + c.cumulative_fails) failed, $(c.errors + c.cumulative_errors) errored, " *
           "$(c.broken + c.cumulative_broken) broken ($(c.duration))"
end

struct DisplayLimit <: Exception end
struct DisplayWriter <: IO
    bytes::Vector{UInt8}
    limit::Int
end
DisplayWriter(bytes::Vector{UInt8}) = DisplayWriter(bytes, MAX_OUTPUT_BYTES)
Base.isopen(::DisplayWriter) = true
Base.flush(::DisplayWriter) = nothing
function Base.unsafe_write(w::DisplayWriter, p::Ptr{UInt8}, n::UInt)
    remaining = w.limit - length(w.bytes)
    keep = min(Int(min(n, UInt(MAX_OUTPUT_BYTES))), remaining)
    keep > 0 && append!(w.bytes, unsafe_wrap(Vector{UInt8}, p, keep; own=false))
    n > UInt(remaining) && throw(DisplayLimit())
    return Int(n)
end
function Base.write(w::DisplayWriter, b::UInt8)
    length(w.bytes) < w.limit || throw(DisplayLimit())
    push!(w.bytes, b)
    return 1
end

const _ELIDED_STRING_MARKER_RE = r"\" ⋯ (\d+) bytes ⋯ \""

function _with_string_elision_hint(value, rendered::String)
    value isa AbstractString && ncodeunits(value) > 512 || return rendered
    m = match(_ELIDED_STRING_MARKER_RE, rendered)
    m === nothing && return rendered
    return rendered * "\n# [elided $(m[1]) bytes of $(ncodeunits(value)) total; read slices with println(ans[1:thisind(ans, min(end, 8000))]) or readlines(path)]"
end

const _REPL_PKG = Base.PkgId(Base.UUID("3fa0cd96-eef1-5676-8a61-b3b8758bbffb"), "REPL")
const _REPL_LOADED = Ref{Bool}(false)

function _ensure_repl_loaded!()
    _REPL_LOADED[] && return true
    if haskey(Base.loaded_modules, _REPL_PKG)
        _REPL_LOADED[] = true
        return true
    end
    "@stdlib" in LOAD_PATH || push!(LOAD_PATH, "@stdlib")
    try
        Base.require(_REPL_PKG)
        _REPL_LOADED[] = true
        return true
    catch
        return false
    end
end

function _maybe_load_repl_for_value!(@nospecialize(value))
    _REPL_LOADED[] && return false
    if value isa Base.Docs.DocStr || value isa Base.Docs.Binding ||
       parentmodule(typeof(value)) === Base.Docs || string(nameof(typeof(value))) == "MD"
        return _ensure_repl_loaded!()
    end
    return false
end

function _mentions_doc_macro(@nospecialize(ex))::Bool
    ex isa Expr || return false
    ex.head in (:quote, :inert) && return false
    if ex.head === :macrocall && !isempty(ex.args)
        m = ex.args[1]
        if m === Symbol("@doc") || (m isa GlobalRef && m.name === Symbol("@doc")) ||
           (m isa Expr && m.head === :. && length(m.args) == 2 && m.args[2] isa QuoteNode && m.args[2].value === Symbol("@doc"))
            return true
        end
    elseif ex.head === :call && !isempty(ex.args)
        c = ex.args[1]
        if c isa Expr && c.head === :. && length(c.args) == 2 && c.args[2] isa QuoteNode && c.args[2].value === :doc
            return true
        end
    end
    return any(_mentions_doc_macro, ex.args)
end

function text_display(value)
    value === nothing && return nothing
    _maybe_load_repl_for_value!(value)
    writer = DisplayWriter(UInt8[])
    try
        summary = testset_summary(value)
        if summary === nothing
            Base.invokelatest(show, IOContext(writer, :limit => true), MIME"text/plain"(), value)
        else
            write(writer, summary)
        end
        return _with_string_elision_hint(value, scrub(valid_utf8(String(writer.bytes))))
    catch e
        e isa InterruptException && rethrow()
        e isa DisplayLimit && return scrub(valid_utf8(String(writer.bytes))) * "\n[display truncated at $MAX_OUTPUT_BYTES bytes]"
        return "<display failed: $(nameof(typeof(e)))>"
    end
end

# `data` carries the raw value only when it is a scalar or a short collection
# of short things. The host renders `display`; encoding a large value just to
# learn its size took 14.7s for a 400 MB array and 4.6s for a million-entry
# Dict, and `Base.summarysize` of that Dict alone takes 4.9s.
const SCALAR = Union{Nothing, Bool, Int8, Int16, Int32, Int64, Int128, UInt8, UInt16, UInt32, UInt64, UInt128,
                     Float16, Float32, Float64, String, SubString{String}, Symbol}
const MAX_DATA_ELEMENTS = 1000
const COLLECTION = Union{Array, BitArray, Dict, Set, Tuple, NamedTuple}
short(x) = x isa SCALAR ? !(x isa Union{AbstractString, Symbol} && sizeof(x) > MAX_DATA_JSON_BYTES) :
           x isa COLLECTION && length(x) <= MAX_DATA_ELEMENTS

# A short outer collection can contain reflection objects whose JSON fields
# reach cyclic compiler caches. Inspect leaves before asking JSON to encode
# them; cycles and excessively nested collections exhaust this bounded walk.
function bounded_json_shape(value, budget::Base.RefValue{Int}, depth::Int=0)
    budget[] -= 1
    (budget[] >= 0 && depth <= 8) || return false
    value isa SCALAR && return short(value) && !(value isa AbstractFloat && !isfinite(value))
    (value isa COLLECTION && short(value)) || return false
    if value isa Dict
        all(k -> (k isa Union{String, Symbol} || (k isa SCALAR && k isa Integer)) &&
                 bounded_json_shape(k, budget, depth + 1), keys(value)) || return false
    end
    items = value isa Dict ? values(value) : value
    return all(x -> bounded_json_shape(x, budget, depth + 1), items)
end

function bounded_data(value)
    if value isa Union{SCALAR, COLLECTION} && short(value)
        try
            bounded_json_shape(value, Ref(MAX_DATA_ELEMENTS + 1)) || return text_display(value)
            JSON.print(DisplayWriter(UInt8[], MAX_DATA_JSON_BYTES), value)
            return value
        catch e
            e isa InterruptException && rethrow()
        end
    end
    return text_display(value)
end

const TURN_COSTS = Dict{Int, Dict{String, Any}}()

function project_turn_result!(receipt::OperationReceipt)
    value = receipt.result.data
    data = receipt.result.success ? bounded_data(value) : nothing
    display = !receipt.result.success ? nothing : data === value ? text_display(value) : data
    receipt.metadata["transport"] = Dict{String, Any}("data" => data, "display" => display)
    return receipt
end

# Processes owned by this kernel: in a sandbox PID namespace, /proc lists
# everything the kernel started (including double-forked daemons adopted by
# bwrap's PID 1). Outside a private PID namespace (operator mode), walk /proc
# parent links so we only ever see this kernel's own descendants (e.g., stray
# `julia --precompile` or `run`/`bash` children) and never touch unrelated host
# processes.
own_namespace() = getpid() == 1 ||
    (ccall(:getppid, Cint, ()) == 1 && isfile("/proc/1/comm") && strip(read("/proc/1/comm", String)) == "bwrap")

function _descendant_pids_stat_scan(root::Int)
    children = Dict{Int, Vector{Int}}()
    for d in readdir("/proc")
        pid = tryparse(Int, d)
        (pid === nothing || pid == 1 || pid == root) && continue
        stat = try read("/proc/$pid/stat", String) catch; continue end
        rparen = findlast(')', stat)
        rparen === nothing && continue
        rest = split(stat[rparen+2:end])
        length(rest) >= 2 || continue
        ppid = tryparse(Int, rest[2])
        ppid === nothing && continue
        push!(get!(children, ppid, Int[]), pid)
    end
    descendants = Set{Int}()
    queue = Int[root]
    while !isempty(queue)
        cur = popfirst!(queue)
        for child in get(children, cur, Int[])
            if !(child in descendants) && child != root && child != 1
                push!(descendants, child)
                push!(queue, child)
            end
        end
    end
    return descendants
end

function _read_direct_children(pid::Int)
    tasks_dir = "/proc/$pid/task"
    tids = try readdir(tasks_dir) catch; return nothing, false end
    supported = false
    out = Int[]
    for tid in tids
        cpath = "$tasks_dir/$tid/children"
        isfile(cpath) || continue
        supported = true
        s = try read(cpath, String) catch; continue end
        isempty(s) && continue
        for tok in split(s)
            c = tryparse(Int, tok)
            c === nothing || push!(out, c)
        end
    end
    return out, supported
end

function descendant_pids(root_pid::Integer=Int(getpid()))
    isdir("/proc") || return Set{Int}()
    root = Int(root_pid)
    first_children, supported = _read_direct_children(root)
    supported || return _descendant_pids_stat_scan(root)
    descendants = Set{Int}()
    isempty(first_children) && return descendants
    queue = Int[]
    for c in first_children
        if c != root && c != 1 && !(c in descendants)
            push!(descendants, c)
            push!(queue, c)
        end
    end
    while !isempty(queue)
        cur = popfirst!(queue)
        more, _ = _read_direct_children(cur)
        more === nothing && continue
        for c in more
            if c != root && c != 1 && !(c in descendants)
                push!(descendants, c)
                push!(queue, c)
            end
        end
    end
    return descendants
end

function sandbox_pids()
    if own_namespace()
        pids = Set{Int}()
        self = Int(getpid())
        for d in readdir("/proc")
            pid = tryparse(Int, d)
            pid === nothing || pid == 1 || pid == self || push!(pids, pid)
        end
        return pids
    end
    return descendant_pids(Int(getpid()))
end

# Kills what a turn started, so a wait on it returns, and nothing it began
# keeps running after the turn is reported interrupted. Processes earlier
# turns started are left alone.
function reap(before::Set{Int})
    self = Int(getpid())
    for _ in 1:3
        victims = setdiff(sandbox_pids(), before)
        delete!(victims, self)
        delete!(victims, 1)
        isempty(victims) && break
        for pid in victims
            ccall(:kill, Cint, (Cint, Cint), pid, 9)
        end
        sleep(0.01)
    end
end

# How long after the deadline a turn has to finish once interrupted. Turn code
# that catches the InterruptException gets it again every second.
const INTERRUPT_GRACE_S = 3.0

"""
    run_turn(f, timeout_s; alloc_limit=nothing, tripped=Ref(:none)) -> (value, interrupted, stuck)

Runs `f` in its own task. At `timeout_s`, or once the process has allocated
`alloc_limit` bytes since the start (polled every 50 ms), the task gets an
InterruptException and the processes it started are killed; waiting work
(sleep, run, read, I/O) ends there with the kernel and every binding intact.
`tripped[]` says which limit it was (:seconds or :bytes). A limit is noticed
only when the task yields: compute that never yields runs until the host
kills the kernel. `stuck` means the task was still running when the grace
period ended.
"""
function run_turn(@nospecialize(f), timeout_s; alloc_limit=nothing, tripped=Ref(:none))
    t = Task(f)
    t.sticky = true
    schedule(t)
    timeout_s === nothing && alloc_limit === nothing && return (fetch(t), false, false)
    before = sandbox_pids()
    interrupted = Ref(false)
    outcome = Channel{Symbol}(2)
    @async (try wait(t) catch end; put!(outcome, :done))
    trip = Base.Event()
    function trip!(why)
        tripped[] === :none && (tripped[] = why)
        notify(trip)
    end
    deadline = timeout_s === nothing ? nothing : Timer(_ -> trip!(:seconds), timeout_s)
    if alloc_limit !== nothing
        allocated0 = Base.gc_total_bytes(Base.gc_num())
        @async try
            while !istaskdone(t) && tripped[] === :none
                Base.gc_total_bytes(Base.gc_num()) - allocated0 >= alloc_limit && (trip!(:bytes); break)
                sleep(0.05)
            end
        catch
        end
    end
    watchdog = @async try
        wait(trip)
        istaskdone(t) && return  # the turn finished in time
        interrupted[] = true
        giveup = time() + INTERRUPT_GRACE_S
        while !istaskdone(t) && time() < giveup
            try
                schedule(t, InterruptException(); error=true)
            catch
            end
            reap(before)
            timedwait(() -> istaskdone(t), 1.0; pollint=0.05)
        end
        istaskdone(t) || put!(outcome, :stuck)
    catch
    end
    result = take!(outcome)
    deadline === nothing || close(deadline)
    istaskdone(t) && notify(trip)   # lets the watchdog go
    result === :stuck && return (nothing, true, true)
    interrupted[] && reap(before)
    # An interrupt that lands after the turn's own error handling, while its
    # bookkeeping runs, fails the task itself.
    value = try
        fetch(t)
    catch e
        e isa TaskFailedException ? e.task.exception : e
    end
    return (value, interrupted[], false)
end

# Between calls, stdout and stderr (and fd 1 and 2 of every child) point at
# this file. A task still running after its call printed into it, and nothing
# read it back, so its output and its failure reached nobody.
const SINK = Ref{Union{Nothing, IOStream}}(nothing)
const SINK_PATH = Ref("")
const SINK_READ = Ref(0)
const MAX_BACKGROUND_BYTES = 16 * 1024
# Output already reported is dropped once a file holding it passes this size:
# the sandbox's /tmp is memory, and a chatty background job (50 KB/s in a
# long trial run) grew it by 4 GB a day. Every writer holds these files in
# append mode, so truncating them is safe.
const MAX_REPORTED_BYTES = 1024 * 1024
function drop_reported!(path::String, read_to::Int)
    read_to > MAX_REPORTED_BYTES || return read_to
    open(path, "w") do _ end   # truncate
    return 0
end
const REPORTED_TASKS = WeakKeyDict{Task, Nothing}()
const FINISH_REPORTED = WeakKeyDict{Task, Nothing}()
# What the last jobs line said was running, so an unchanged set is not repeated.
const LAST_RUNNING = Ref(String[])
const TASK_OBSERVATIONS = WeakKeyDict{Task, Dict{String, Any}}()
const TASK_SEQUENCE = Ref(0)
const TASK_EPOCH = Ref("")

function observe_tasks!(mod::Module, call::Int, code::String)
    for (task, _) in bound_tasks(mod)
        haskey(TASK_OBSERVATIONS, task) && continue
        TASK_OBSERVATIONS[task] = Dict{String, Any}("id" => (TASK_SEQUENCE[] += 1),
            "observed_epoch" => isempty(TASK_EPOCH[]) ? string(get_kernel_state().id) : TASK_EPOCH[],
            "first_observed_call" => call, "source_digest" => bytes2hex(SHA.sha256(code)),
            "world_at_first_observation" => string(Base.get_world_counter()),
            "creation_call" => nothing, "dispatch_policy" => "unknown; ordinary Julia dispatch unless callback explicitly uses Base.invokelatest")
    end
    return nothing
end

function task_observation(task::Task)
    result = deepcopy(get(TASK_OBSERVATIONS, task, Dict{String, Any}(
        "first_observed_call" => nothing, "creation_call" => nothing, "dispatch_policy" => "unknown")))
    result["state"] = istaskfailed(task) ? "failed" : istaskdone(task) ? "finished" : istaskstarted(task) ? "running" : "not_started"
    result["failure_type"] = istaskfailed(task) ? string(nameof(typeof(task.result))) : nothing
    result["failure"] = nothing
    if istaskfailed(task)
        writer = DisplayWriter(UInt8[], 500)
        try
            Base.invokelatest(showerror, writer, task.result)
        catch e
            e isa InterruptException && rethrow()
            e isa DisplayLimit || return merge(result, Dict("failure" => "<error rendering failed>"))
        end
        result["failure"] = scrub(valid_utf8(String(writer.bytes)))
    end
    result["limits"] = "First observation is not creation. Callback world age and late binding are not inferred from arbitrary task code. Unbound/internal tasks cannot be enumerated."
    return result
end

function task_observations()
    pairs = bound_tasks(get_kernel_state().eval_module)
    return Dict("tasks" => [merge(task_observation(t), Dict("name" => string(sym))) for (t, sym) in first(pairs, MAX_LISTED_BINDINGS)],
        "listed" => min(length(pairs), MAX_LISTED_BINDINGS), "total_named" => length(pairs))
end

const _TASK_PRINT_NOTICE_RE = r"(?m)^[ \t]*SYSTEM: caught exception(?: of type :?[A-Za-z0-9_]+)? while trying to print a failed Task notice[^\r\n]*\r?\n?"

"""
    scrub_task_print_notices(text) -> String

Remove spurious Julia runtime `SYSTEM: caught exception ... while trying to
print a failed Task notice` lines that leak from `Base.errormonitor` when
background tasks race with redirected streams.
"""
function scrub_task_print_notices(text::AbstractString)
    s = String(text)
    occursin("while trying to print a failed Task notice", s) || return s
    cleaned = replace(s, _TASK_PRINT_NOTICE_RE => "")
    return isempty(strip(cleaned)) ? "" : cleaned
end

function task_notice_hint(text::String)
    cleaned = scrub_task_print_notices(text)
    occursin(r"(?im)^Unhandled Task ERROR:", strip_ansi(cleaned)) || return cleaned
    return cleaned * "\n[Julia reported a task failure without an established task identity. Palette.jobs() inspects named tasks; this notice alone cannot establish its origin or creation call.]\n"
end

# Each Task the session holds, once, under the model's own name before `ans`.
function bound_tasks(mod::Module)
    byname = IdDict{Task, Symbol}()
    for sym in sort!(Base.invokelatest(names, mod; all=true); by=s -> s === :ans)
        latest_isdefined(mod, sym) || continue
        t = latest_global(mod, sym)
        t isa Task && !haskey(byname, t) && (byname[t] = sym)
    end
    return sort!(collect(byname); by=p -> string(p[2]))
end

"""
    background_processes() -> Vector{Tuple{Int, String, Float64}}

Processes earlier calls left running, as (pid, command line, seconds running).
Report the kernel's children. In sandbox mode, also report daemons adopted by
the private init (a server started with `&`, a database started with pg_ctl).
The host's init owns unrelated system services, so operator mode excludes them.
"""
function background_processes()
    out = Tuple{Int, String, Float64}[]
    isfile("/proc/uptime") || return out
    me = Int(getpid())
    sandbox = get(ENV, "PALETTE_MODE", "operator") == "sandbox"
    candidates = if !sandbox
        kids, supported = _read_direct_children(me)
        if supported
            isempty(kids) && return out
            kids
        else
            nothing
        end
    else
        nothing
    end
    uptime = parse(Float64, split(read("/proc/uptime", String))[1])
    hz = ccall(:sysconf, Clong, (Cint,), 2)   # _SC_CLK_TCK
    if candidates !== nothing
        for pid in candidates
            (pid == me || pid == 1) && continue
            stat = try read("/proc/$pid/stat", String) catch; continue end
            rparen = findlast(')', stat)
            rparen === nothing && continue
            rest = split(stat[rparen+2:end])
            length(rest) >= 20 || continue
            ppid = tryparse(Int, rest[2])
            ppid == me || continue
            cmd = strip(replace(try read("/proc/$pid/cmdline", String) catch; "" end, '\0' => ' '))
            (isempty(cmd) || occursin("session_loop.jl", cmd)) && continue
            push!(out, (pid, cmd, max(0.0, uptime - parse(Float64, rest[20]) / hz)))
        end
        return sort!(out; by=first)
    end
    for p in readdir("/proc")
        pid = tryparse(Int, p)
        (pid === nothing || pid == me || pid == 1) && continue
        stat = try read("/proc/$pid/stat", String) catch; continue end
        rparen = findlast(')', stat)
        rparen === nothing && continue
        rest = split(stat[rparen+2:end])
        length(rest) >= 20 || continue
        ppid = tryparse(Int, rest[2])
        (ppid == me || (sandbox && ppid == 1)) || continue
        cmd = strip(replace(try read("/proc/$pid/cmdline", String) catch; "" end, '\0' => ' '))
        (isempty(cmd) || occursin("session_loop.jl", cmd)) && continue
        push!(out, (pid, cmd, max(0.0, uptime - parse(Float64, rest[20]) / hz)))
    end
    return sort!(out; by=first)
end

fmt_age(s) = s < 60 ? "$(round(Int, s))s" : s < 3600 ? "$(round(Int, s / 60))m" : "$(floor(Int, s / 3600))h$(round(Int, (s % 3600) / 60))m"

# One line on the session's background work, when it changed since the last:
# what runs, and what finished and waits to be collected.
# host_command jobs this kernel started, by asking the broker only while
# there are some: a job that finished is named once, with the poll that
# returns its result, and is then no longer tracked.
function report_host_jobs!(running::Vector{String}, finished::Vector{String})
    isempty(HOST_JOBS) && return
    # The line runs before the call's code and outside its deadline, so a
    # broker slow to answer skips it rather than holding up the call.
    listed = try
        host_jobs(; timeout_s=1)
    catch e
        push!(running, "host jobs (listing them failed: $(sprint(showerror, e)))")
        return
    end
    held = Set{String}()
    for j in listed
        id = string(j["job"]); haskey(HOST_JOBS, id) || continue
        push!(held, id)
        if j["running"] === true
            push!(running, "host job `$(j["name"])` (Palette.host_command_poll(\"$id\"))")
        else
            delete!(HOST_JOBS, id)
            push!(finished, "host job `$(j["name"])` (Palette.host_command_poll(\"$id\") returns its result)")
        end
    end
    # Jobs the broker no longer holds (its session restarted) are gone.
    for id in collect(keys(HOST_JOBS))
        id in held || delete!(HOST_JOBS, id)
    end
end

function report_jobs(mod::Module)
    running = String[]; finished = String[]
    for (t, sym) in bound_tasks(mod)
        if !istaskdone(t)
            push!(running, "task `$sym`")
        elseif !istaskfailed(t) && !haskey(FINISH_REPORTED, t)
            FINISH_REPORTED[t] = nothing
            push!(finished, "task `$sym` (fetch($sym) returns its value)")
        end
    end
    report_host_jobs!(running, finished)
    procs = background_processes()
    for (pid, cmd, _) in first(procs, 6)
        push!(running, "`$(first(cmd, 80))` (pid $pid)")
    end
    length(procs) > 6 && push!(running, "$(length(procs) - 6) more processes")
    changed = running != LAST_RUNNING[]
    LAST_RUNNING[] = running
    (changed || !isempty(finished)) || return nothing
    parts = String[]
    isempty(running) || push!(parts, "running: " * join(running, ", "))
    isempty(finished) || push!(parts, "finished: " * join(finished, ", "))
    isempty(parts) && (parts = ["nothing is running any more"])
    println("[background jobs: ", join(parts, "; "), "]")
    return nothing
end

"""
    report_background(mod)

Prints what happened since the last call: output that background tasks and
processes wrote, and each failed task bound in `mod`, once.
"""
function report_background(mod::Module)
    isempty(TIME_MACHINE_NOTICE[]) || (println(TIME_MACHINE_NOTICE[]); TIME_MACHINE_NOTICE[] = "")
    text = late_output()
    io = SINK[]
    if io !== nothing
        flush(io)
        total = filesize(SINK_PATH[])
        if total > SINK_READ[]
            skip = max(SINK_READ[], total - MAX_BACKGROUND_BYTES)
            text *= open(f -> (seek(f, skip); String(read(f))), SINK_PATH[])
            SINK_READ[] = drop_reported!(SINK_PATH[], total)
        end
    end
    text = scrub_task_print_notices(text)
    if !isempty(text)
        length(text) > MAX_BACKGROUND_BYTES && (text = "…" * last(text, MAX_BACKGROUND_BYTES))
        print("[background output since the last call]\n", text, endswith(text, '\n') ? "" : "\n")
    end
    for (t, sym) in bound_tasks(mod)
        istaskfailed(t) && !haskey(REPORTED_TASKS, t) || continue
        REPORTED_TASKS[t] = nothing
        observation = task_observation(t)
        err = first(split(something(observation["failure"], "unknown failure"), '\n'))
        println("[background: task `$sym` failed: $err]")
        println("[task provenance: first observed call $(observation["first_observed_call"]); inspect Palette.jobs() for source/world observations]")
    end
    report_jobs(mod)
    return nothing
end

# Workspace files a call named, with their modification time and size then,
# and the call. A binding computed from a file the model later changed
# outside the kernel kept the old contents, with nothing to say so.
const USED_FILES = Dict{String, Tuple{Tuple{Float64, Int}, Int}}()
const MAX_USED_FILES = 500

file_stamp(path) = (st = stat(path); (st.mtime, Int(st.size)))

function note_file!(path::AbstractString, call::Int)
    root = WORKSPACE_ROOT[]
    isempty(root) && return
    s = String(path)
    (!occursin('\n', s) && !occursin('\0', s) && ncodeunits(s) <= 255) || return
    full = abspath(root, s)
    startswith(full, root * "/") && isfile(full) || return
    (haskey(USED_FILES, full) || length(USED_FILES) < MAX_USED_FILES) || return
    USED_FILES[full] = (file_stamp(full), call)
    push!(get!(CALL_FILES, call, Tuple{String, Tuple{Float64, Int}}[]), (full, USED_FILES[full][1]))
    return
end

function string_literals!(out::Vector{String}, ex)
    if ex isa String
        push!(out, ex)
    elseif ex isa Expr
        if ex.head === :call && !isempty(ex.args)
            c = ex.args[1]
            if c === :include_string ||
               (c isa Expr && c.head === :. && length(c.args) == 2 && c.args[2] == QuoteNode(:include_string))
                return out
            end
        end
        foreach(a -> string_literals!(out, a), ex.args)
    end
    return out
end

function _statement_path_tokens(ex)
    tokens = String[]
    seen = Set{String}()
    add!(s::AbstractString) = (tok = String(s); isempty(tok) || occursin('\n', tok) || occursin('\0', tok) || ncodeunits(tok) > 255 || tok in seen || (push!(seen, tok); push!(tokens, tok)))
    for lit in string_literals!(String[], ex)
        add!(lit)
        for qm in eachmatch(r"'([^'\n]+)'|\"([^\"\n]+)\"", lit)
            sub = something(qm.captures[1], qm.captures[2])
            add!(sub)
        end
        for tok in split(lit, (' ', '\t', '\n', '\'', '"', ';', '|', '<', '>', '(', ')', '=', ','))
            add!(tok)
        end
    end
    return tokens
end

"""
    note_files_named!(code, call; parsed=nothing)

Records each workspace file that `code` names in a string literal, sh"..."
commands included, as used by `call`.
"""
function note_files_named!(code::String, call::Int; parsed=nothing)
    parsed === :parse_error && return
    ex = if parsed !== nothing
        parsed
    else
        _try_parseall(code)
    end
    ex === nothing && return
    for tok in _statement_path_tokens(ex)
        note_file!(tok, call)
    end
    return
end

# Package sources are reloaded, not reported.
in_workspace_package(path) = any(m -> startswith(path, dirname(something(pathof(m), "/nonexistent/x")) * "/"),
                                 keys(WORKSPACE_PACKAGES))

"""
    report_changed_files()

Prints, once per change, the workspace files that changed on disk since the
call that last named them.
"""
function report_changed_files()
    changed = String[]
    for (path, (stamp, call)) in collect(USED_FILES)
        in_workspace_package(path) && (delete!(USED_FILES, path); continue)
        now = isfile(path) ? file_stamp(path) : nothing
        now == stamp && continue
        push!(changed, "$(relpath(path, WORKSPACE_ROOT[])) ($(now === nothing ? "deleted; " : "")call $call)")
        now === nothing ? delete!(USED_FILES, path) : (USED_FILES[path] = (now, call))
    end
    isempty(changed) && return
    println("[changed on disk since the call that used it: ", join(sort!(changed), ", "),
            ". Values computed from these files before the change are out of date.]")
    return
end

# The binding each name held after the last call, and the call that set it.
# The host keeps the list from each reply, so when the kernel dies it can say
# which bindings were lost instead of only that they were.
const BINDING_SEEN = Dict{Symbol, Tuple{UInt, Int}}()
const BINDING_ORIGINS = Dict{Symbol, Dict{String, Any}}()
const BINDING_IDENTITIES = Dict{Symbol, Any}()
const MAX_LISTED_BINDINGS = 200

function binding_source_digest(call::Int)
    rec = _history_entry(get_kernel_state(), call)
    rec === nothing && return nothing
    code = rec.code
    return isempty(code) ? nothing : bytes2hex(SHA.sha256(code))
end

function definition_observation(value)
    mod = get_kernel_state().eval_module
    T = value isa Type && Base.unwrap_unionall(value) isa DataType ? Base.unwrap_unionall(value) : typeof(value)
    T isa DataType || return nothing
    owner = value isa Function ? parentmodule(value) : parentmodule(T)
    source_owner = Base.moduleroot(owner)
    snap = get(WORKSPACE_PACKAGES, source_owner, nothing)
    if snap !== nothing
        return Dict("kind" => "workspace_sources", "module" => string(owner), "module_identity" => string(objectid(owner)),
            "source_digest" => source_digest(snap), "reload_sequence" => RELOAD_SEQUENCE[])
    end
    name = value isa Function ? string(nameof(value)) : string(nameof(T))
    ancestor = owner
    while ancestor !== mod
        parent = parentmodule(ancestor)
        (parent === ancestor || parent === Main || parent === Core || parent === Base) && return nothing
        name = string(nameof(ancestor))
        ancestor = parent
    end
    isempty(DEFINITION_LOG) && return nothing
    i = findlast(e -> name in e["names"], DEFINITION_LOG)
    i === nothing && return nothing
    entry = DEFINITION_LOG[i]
    return Dict("kind" => "definition_recipe", "module" => scrub(string(owner)), "module_identity" => string(objectid(owner)),
        "source_digest" => bytes2hex(SHA.sha256(entry["code"])), "call" => entry["call"])
end

function binding_provenance(name::Symbol; strong::Bool=false)
    mod = get_kernel_state().eval_module
    latest_isdefined(mod, name) || return Dict("name" => string(name), "state" => "not_bound", "epoch" => TASK_EPOCH[])
    value = latest_global(mod, name)
    seen = get(BINDING_SEEN, name, nothing)
    call = seen === nothing ? nothing : seen[2]
    origin = get(BINDING_ORIGINS, name, Dict{String, Any}())
    definition_now = definition_observation(value)
    definition_before = get(origin, "definition", nothing)
    definition_changed = definition_before !== nothing && definition_now !== nothing &&
        definition_before["source_digest"] != definition_now["source_digest"]
    T = typeof(value)
    changed_type = T isa DataType && !(value isa Function) && !current_definition(T)
    sources = binding_sources(origin, something(call, 0))
    pins = pinned_files()
    changed_files = [p for (p, evidence) in sources if world_source_changed(p, evidence, pins; strong) || p in get(origin, "strong_stale_sources", String[])]
    superseded = any(artifact_changed, get(origin, "artifacts", Dict{String, Any}[]))
    restoration = Dict(k => [s for s in get(REVIVAL_OBSERVATION[], k, String[]) if startswith(s, string(name) * " (")] for k in ("restored", "rebuilt", "stale", "lost", "uncertain"))
    return Dict{String, Any}("name" => string(name), "epoch" => TASK_EPOCH[], "type" => short_type(value),
        "first_observed_call" => call, "origin_epoch" => get(origin, "epoch", nothing),
        "source_digest" => get(origin, "source_digest", call === nothing ? nothing : binding_source_digest(call)),
        "definition_at_observation" => definition_before, "definition_current" => definition_now,
        "freshness" => superseded ? "artifact_superseded" : changed_type ? "earlier_type_definition" : !isempty(changed_files) ? "source_files_changed" : definition_changed ? "definition_sources_changed" : "no_observed_staleness",
        "changed_files" => changed_files, "named_files" => sort!(collect(keys(sources))), "source_dependencies" => sources,
        "artifacts" => get(origin, "artifacts", Dict{String, Any}[]), "strong_check" => strong, "revival" => restoration,
        "limits" => "Binding observation is not object creation or causal provenance. Definition recipes and workspace-source digests are source observations; partial reloads need Palette.reloads() evidence and do not establish which methods produced a value. Aliases, in-place mutations and unchanged-value assignments may be invisible. Named files use per-binding statement/RHS observations; in-place mutations and unobserved dynamic reads can be missed. Digests are checked at revival or with strong=true; legacy baselines may lack hashes. No observed staleness does not establish freshness.")
end

function short_type(v)
    v isa Function && return "function"
    v isa Module && return "module"
    v isa Type && return "type"
    T = typeof(v)
    T isa DataType && !current_definition(T) &&
        return "$(nameof(T)), an earlier definition"
    t = scrub(string(T))
    return length(t) > 40 ? string(nameof(T)) : t
end

const _LAST_BINDING_CACHE = Ref{Tuple{Module, Int, UInt, Int, Vector{String}}}((Main, -1, UInt(0), -1, String[]))

function _invalidate_binding_cache!()
    _LAST_BINDING_CACHE[] = (Main, -1, UInt(0), -1, String[])
    return nothing
end

function _reflect_bindings_in_module!(mod::Module, call::Int;
                                      variables::Union{Nothing, Dict{String, Any}}=nothing,
                                      sync_main::Bool=false,
                                      collect_rows::Bool=true)::Vector{String}
    rows = String[]
    live = collect_rows ? Set{Symbol}() : nothing
    live_str = variables !== nothing ? Set{String}() : nothing
    source_digest = collect_rows && call > 0 ? binding_source_digest(call) : nothing
    definitions = collect_rows ? IdDict{Any, Any}() : nothing
    can_sync = sync_main && ccall(:jl_generating_output, Cint, ()) == 0 && mod !== Core.Main
    scope_name = nameof(mod)
    syms = collect_rows ? sort!(Base.invokelatest(names, mod; all=true)) : Base.invokelatest(names, mod; all=true)
    for sym in syms
        session_binding(mod, sym) || continue
        latest_isdefined(mod, sym) || continue
        v = latest_global(mod, sym)
        if variables !== nothing
            s = string(sym)
            variables[s] = v
            push!(live_str, s)
        end
        if can_sync && v isa Module
            _sync_module_entry_to_main!(mod, scope_name, sym, v)
        end
        if collect_rows
            push!(live, sym)
            id = objectid(v)
            seen = get(BINDING_SEEN, sym, nothing)
            identity_changed = v isa Union{Type, Module} && get(BINDING_IDENTITIES, sym, nothing) !== v
            if seen === nothing || seen[1] != id || identity_changed
                BINDING_SEEN[sym] = (id, call)
                BINDING_ORIGINS[sym] = Dict("epoch" => TASK_EPOCH[], "source_digest" => source_digest)
                key = v isa Union{Type, Function} ? v : typeof(v)
                definition = get!(definitions, key) do
                    definition_observation(v)
                end
                definition === nothing || (BINDING_ORIGINS[sym]["definition"] = definition)
            end
            if get(get(BINDING_ORIGINS, sym, Dict{String, Any}()), "observed_call", nothing) == call
                BINDING_ORIGINS[sym]["source_digest"] = source_digest
                definition = get!(definitions, v isa Union{Type, Function} ? v : typeof(v)) do
                    definition_observation(v)
                end
                definition === nothing || (BINDING_ORIGINS[sym]["definition"] = definition)
            end
            v isa Union{Type, Module} ? (BINDING_IDENTITIES[sym] = v) : delete!(BINDING_IDENTITIES, sym)
            length(rows) < MAX_LISTED_BINDINGS && push!(rows, "$sym ($(short_type(v)), call $(BINDING_SEEN[sym][2]))")
        end
    end
    if variables !== nothing
        filter!(kv -> kv.first in live_str, variables)
    end
    if collect_rows
        filter!(kv -> kv.first in live, BINDING_SEEN)
        filter!(kv -> kv.first in live, BINDING_ORIGINS)
        filter!(kv -> kv.first in live, BINDING_IDENTITIES)
    end
    return rows
end

@inline function _reflect_session_bindings!(state::KernelState, call::Int;
                                          update_variables::Bool=true,
                                          sync_main::Bool=true,
                                          collect_rows::Bool=true)::Vector{String}
    return _reflect_bindings_in_module!(state.eval_module, call;
        variables=(update_variables ? state.variables : nothing),
        sync_main=sync_main,
        collect_rows=collect_rows)
end

"""
    binding_list!(mod, call) -> Vector{String}

`name (type, call n)` for each of the session's own bindings, where `n` is
the last call that gave it a new value.
"""
function binding_list!(mod::Module, call::Int)
    state = get_kernel_state()
    c_mod, c_call, c_wc, c_tot, c_rows = _LAST_BINDING_CACHE[]
    if c_mod === mod && c_call == call && c_wc == Base.get_world_counter() && c_tot == _total_executions(state)
        _invalidate_binding_cache!()
        return c_rows
    end
    vars = mod === state.eval_module ? state.variables : nothing
    return _reflect_bindings_in_module!(mod, call; variables=vars, sync_main=false, collect_rows=true)
end

const OBSERVATION_ACK = Ref{Union{Nothing, Dict{String, Any}}}(nothing)

function world_observation()
    definitions = Dict{String, Any}()
    for entry in DEFINITION_LOG, name in entry["names"]
        definitions[name] = (entry["call"], bytes2hex(SHA.sha256(entry["code"])))
    end
    jobs = Dict(string(name) => (objectid(task), istaskfailed(task) ? "failed" : istaskdone(task) ? "finished" : "running")
        for (task, name) in bound_tasks(get_kernel_state().eval_module))
    return Dict{String, Any}("epoch" => TASK_EPOCH[], "through_call" => _total_executions(get_kernel_state()),
        "bindings" => Dict(string(k) => v for (k, v) in BINDING_SEEN if k !== :ans),
        "definitions" => definitions, "files" => Dict(path => isfile(path) ? file_stamp(path) : nothing for path in keys(USED_FILES)),
        "jobs" => jobs, "reload_sequence" => RELOAD_SEQUENCE[], "revival" => get(REVIVAL_OBSERVATION[], "state", "unknown"))
end

function observation_delta(before::AbstractDict, after::AbstractDict)
    added = sort!(collect(setdiff(keys(after), keys(before))))
    removed = sort!(collect(setdiff(keys(before), keys(after))))
    changed = sort!([name for name in intersect(keys(before), keys(after)) if before[name] != after[name]])
    return Dict("new" => first(added, 20), "removed" => first(removed, 20), "changed" => first(changed, 20),
        "counts" => Dict("new" => length(added), "removed" => length(removed), "changed" => length(changed)))
end

function changes_since_ack(; acknowledge::Bool=false)
    current = world_observation()
    previous = OBSERVATION_ACK[]
    same_epoch = previous !== nothing && previous["epoch"] == current["epoch"]
    result = Dict{String, Any}("epoch" => current["epoch"], "observed_through_call" => current["through_call"],
        "acknowledged_through_call" => previous === nothing ? nothing : previous["through_call"], "acknowledged" => acknowledge,
        "baseline" => previous === nothing ? "not_acknowledged" : same_epoch ? "same_epoch" : "different_epoch",
        "capability_state" => "not_observed_by_kernel", "revival" => current["revival"],
        "reloads_since_ack" => [Dict(k => r[k] for k in ("sequence", "module", "status")) for r in first(
            [r for r in RELOAD_REPORTS if !same_epoch || r["sequence"] > previous["reload_sequence"]], 6)],
        "limits" => "Bindings cover the last completed binding observation, exclude ans, and may miss aliases, in-place mutation and unchanged-value assignments. Definitions are observed source recipes, not a causal method log. Files sample existing named-file mtime/size; jobs sample named tasks. Each delta lists at most 20 names, with full counts. Reload history is bounded to 64 reports. Capability authority is not inferred. Acknowledgment is explicit and does not survive restart.")
    for key in ("bindings", "definitions", "files", "jobs")
        result[key] = observation_delta(same_epoch ? previous[key] : Dict{String, Any}(), current[key])
    end
    acknowledge && (OBSERVATION_ACK[] = current)
    return result
end

"""
    execute_turn(code, timeout_s; context=nothing) -> ((receipt, interrupted, stuck), output)

One persistent turn: report what happened in the background and which used
files changed, reload edited workspace packages, run `code` under the
deadline in `context` (nothing is normal), and capture everything it printed.
While it runs, CURRENT_CALL and CALL_CONTEXT name this call, so its
capability requests and context records land in its X-Ray.
"""
function execute_turn(code::String, timeout_s::Union{Nothing, Float64}; session_request=nothing, context=nothing)
    call = next_call()
    CURRENT_CALL[] = call
    CALL_CONTEXT[] = context
    TURN_TASK[] = current_task()
    done = Base.Event()
    TURN_DONE[] = done
    try
        return run_execute_turn(code, timeout_s, call, context, session_request)
    finally
        TURN_TASK[] = nothing
        CURRENT_CALL[] = 0
        CALL_CONTEXT[] = nothing
        notify(done)
    end
end

function run_execute_turn(code::String, timeout_s::Union{Nothing, Float64}, call::Int, ctx, session_request)
    state = get_kernel_state()
    # The kernel's warm-up turns empty TURN_COSTS, so the first call they leave
    # is the first one an agent pays for.
    budget = ctx === nothing ? nothing : ctx["budget"]
    costs = Dict{String, Any}("call" => call, "phase" => "maintenance", "first_call_in_kernel" => isempty(TURN_COSTS),
        "context" => context_name(ctx),
        "execution_seconds" => nothing, "compile_seconds" => nothing,
        "projection_seconds" => nothing, "serialization_seconds" => nothing, "worker_pipe_seconds" => nothing,
        "gc_seconds" => nothing, "allocated_bytes" => nothing, "run_seconds" => nothing, "session_request" => session_request,
        "limits" => "Execution includes parsing, lowering, import/compilation and bookkeeping. compile_seconds and gc_seconds are the parts of execution the process spent compiling and collecting garbage, in any task; allocated_bytes is process-wide too. run_seconds = execution - compile - GC. Completed response encoding and worker-pipe write/flush are queryable via Palette.costs(call) on a subsequent call; they exclude runtime/host/MCP delivery. Wall-clock observations include concurrent work.")
    TURN_COSTS[call] = costs
    retain!(TURN_COSTS, call)
    start_xray_record!(call, ctx)
    limit_s = budget === nothing || budget["seconds"] === nothing ? timeout_s :
        timeout_s === nothing ? Float64(budget["seconds"]) : min(timeout_s, Float64(budget["seconds"]))
    tripped = Ref(:none)
    return capture_output() do
        maintained = time_ns()
        isempty(REVIVAL_REPORT[]) || (println(REVIVAL_REPORT[]); REVIVAL_REPORT[] = "")
        report_background(state.eval_module)
        report_changed_files()
        refresh_workspace_packages!()
        costs["maintenance_seconds"] = (time_ns() - maintained) / 1e9
        costs["phase"] = "execution"
        parsed_ref = Ref{Any}(nothing)
        turn = run_turn(() -> with_context(ctx) do
            # User eval runs on this task, not execute_turn's caller. Sync bash
            # on this task keeps the ShellResult; @async bash rings the doorbell.
            TURN_TASK[] = current_task()
            # Compile timing nests (it counts enables), so user code may still use @time.
            Base.cumulative_compile_timing(true)
            compiled = first(Base.cumulative_compile_time_ns())
            gc0 = Base.gc_num()
            receipt = try
                _execute_code(ExecuteCode(code); parsed_out=parsed_ref, reflect=false)
            finally
                gc = Base.GC_Diff(Base.gc_num(), gc0)
                costs["compile_seconds"] = (first(Base.cumulative_compile_time_ns()) - compiled) / 1e9
                costs["gc_seconds"] = gc.total_time / 1e9
                costs["allocated_bytes"] = gc.allocd
                Base.cumulative_compile_timing(false)
            end
            costs["execution_seconds"] = receipt.duration_ms / 1000
            costs["run_seconds"] = max(0.0, costs["execution_seconds"] - costs["compile_seconds"] - costs["gc_seconds"])
            costs["phase"] = "projection"
            started = time_ns()
            project_turn_result!(receipt)
            costs["projection_seconds"] = (time_ns() - started) / 1e9
            costs["phase"] = "completed"
            receipt.result.success || (costs["failed_phase"] = "execution")
            receipt
        end, limit_s; alloc_limit=budget === nothing ? nothing : budget["bytes"], tripped)
        # The budget, not the request's own limit, stopped the call.
        if turn[2] && budget !== nothing && (tripped[] === :bytes || limit_s != timeout_s)
            costs["budget_exceeded"] = String(tripped[])
        end
        # An interrupt that execute() caught leaves its failed receipt and lets
        # the closure finish, so the phase it already recorded is the one to keep.
        turn[2] && get!(costs, "failed_phase", costs["phase"])
        refresh_workspace_packages!(reload=false)
        note_files_named!(code, call; parsed=parsed_ref[])
        ok = turn[1] isa OperationReceipt && turn[1].result.success && !turn[2]
        ex = log_definitions!(code, call; failed_in=ok ? nothing : state.eval_module, eval_mod=state.eval_module, parsed=parsed_ref[])
        _maybe_attach_world_age_hint!(costs, ex)
        ok && note_tool_uses!(ex, call, session_request)
        observe_tasks!(state.eval_module, call, code)
        _record_turn_snapshot_hint!(call, parsed_ref[], state.eval_module)
        rows = _reflect_session_bindings!(state, call; update_variables=true, sync_main=true, collect_rows=true)
        _LAST_BINDING_CACHE[] = (state.eval_module, call, Base.get_world_counter(), _total_executions(state), rows)
        turn
    end
end

const _LAST_TURN_CALL = Ref{Int}(0)
const _LAST_TURN_REFS = Ref{Set{Symbol}}(Set{Symbol}())
const _LAST_TURN_PURE_NO_USER = Ref{Bool}(false)
const _LAST_TURN_BG = Ref{Bool}(true)

# Strict allowlist for snapshot-cache reuse: ONLY expression heads and callees
# that cannot dispatch to arbitrary user code or mutate unreferenced bindings.
const _SAFE_SNAPSHOT_EXPR_HEADS = Set([
    :block, :toplevel, :tuple, :if, :elseif, :&&, :||, :return, :local, :global,
    :quote, :inert, :meta, :line,
])

const _SAFE_SNAPSHOT_PURE_CALLEES = Set([
    :+, :-, :*, :/, :÷, :%, :^, :(==), :(!=), :(===), :(!==), :(<), :(<=), :(>), :(>=), :!,
    :abs, :min, :max, :clamp, :round, :floor, :ceil, :sqrt, :mod, :rem, :div, :fld, :cld,
    :length, :size, :ndims, :typeof, :sizeof, :eltype, :isempty, :isnothing, :ismissing,
    :varinfo, :kernelinfo, :ls,
])

const _SAFE_SNAPSHOT_BUILTIN_TYPES = Union{Number, AbstractString, Symbol, Char, Nothing, Missing, AbstractArray, Tuple, NamedTuple, AbstractDict, AbstractSet, Pair}

function _binding_safe_for_pure_call(mod::Module, sym::Symbol)::Bool
    latest_isdefined(mod, sym) || return true
    v = latest_global(mod, sym)
    v isa Base.Generator && return false
    if v isa _SAFE_SNAPSHOT_BUILTIN_TYPES
        # Containers may still hold user types, but allowed pure callees (length/size/typeof/etc.)
        # only inspect container metadata on concrete Base containers, not element methods.
        T = typeof(v)
        pm = parentmodule(T)
        return pm === Base || pm === Core || v isa Tuple || v isa NamedTuple
    end
    return false
end

function _is_call_safe_for_unchanged_groups(@nospecialize(ex), mod::Module)::Bool
    if !(ex isa Expr)
        return true
    end
    h = ex.head
    h in (:quote, :inert, :meta, :line) && return true
    if h in _SAFE_SNAPSHOT_EXPR_HEADS
        return all(a -> _is_call_safe_for_unchanged_groups(a, mod), ex.args)
    elseif h === :(=)
        length(ex.args) == 2 && ex.args[1] isa Symbol || return false
        return _is_call_safe_for_unchanged_groups(ex.args[2], mod)
    elseif h === :call && !isempty(ex.args)
        c = ex.args[1]
        ok_callee = if c isa Symbol
            (c in _SAFE_SNAPSHOT_PURE_CALLEES) &&
            (!latest_isdefined(mod, c) || c in (:varinfo, :kernelinfo, :ls)) &&
            (isdefined(Base, c) || c in (:varinfo, :kernelinfo, :ls))
        else
            false
        end
        ok_callee || return false
        # Every argument must itself be safe AND any referenced session binding must be a
        # concrete Base/Core value (never a Generator or user struct with overloaded Base methods).
        for a in @view ex.args[2:end]
            _is_call_safe_for_unchanged_groups(a, mod) || return false
            if a isa Symbol && !_binding_safe_for_pure_call(mod, a)
                return false
            end
        end
        return true
    end
    return false
end

function _record_turn_snapshot_hint!(call::Int, parsed, mod::Module)
    if parsed isa Expr
        _LAST_TURN_CALL[] = call
        _LAST_TURN_REFS[] = symbol_references(parsed)
        _LAST_TURN_PURE_NO_USER[] = _is_call_safe_for_unchanged_groups(parsed, mod)
        _LAST_TURN_BG[] = !isempty(bound_tasks(mod))
    else
        _LAST_TURN_CALL[] = 0
        _LAST_TURN_PURE_NO_USER[] = false
        _LAST_TURN_BG[] = true
    end
    return nothing
end

const WORLD_AGE_HINT_TEXT =
    "Call mixed module/include definitions with >1s execution; benchmark in a subsequent call to avoid world-age/first-call dispatch overhead."

function _is_include_call_expr(ex::Expr)::Bool
    ex.head === :call && !isempty(ex.args) || return false
    callee = ex.args[1]
    callee === :include && return true
    if callee isa Expr && callee.head === :. && length(callee.args) == 2
        rhs = callee.args[2]
        return rhs === :include || (rhs isa QuoteNode && rhs.value === :include)
    end
    return false
end

function _has_module_or_include_def(ex)::Bool
    ex isa Expr || return false
    ex.head in (:quote, :inert) && return false
    (ex.head === :module || _is_include_call_expr(ex)) && return true
    return any(_has_module_or_include_def, ex.args)
end

function _maybe_attach_world_age_hint!(costs::Dict{String, Any}, ex)
    ex === nothing && return nothing
    exec_s = get(costs, "execution_seconds", nothing)
    if exec_s isa Real && exec_s > 1.0 && _has_module_or_include_def(ex)
        costs["world_age_hint"] = WORLD_AGE_HINT_TEXT
    end
    return nothing
end

"""
    Palette.xray(n) -> Dict

What call `n` cost and which host effects it asked for, for the last
$(KEEP_OUTPUTS) calls: execution split into compile, GC and run time, bytes
allocated, and each capability request with the id the host's receipt carries.
`palette_control {"action":"receipts","call":n}` returns those receipts.
"""
function xray(n::Integer)
    c = get(TURN_COSTS, n, nothing)
    c === nothing && error("no X-Ray record for call $n: it is older than the last $KEEP_OUTPUTS calls, or not yet made")
    rec = get(XRAY, n, Dict{String, Any}())
    return Dict{String, Any}("call" => n, "context" => get(c, "context", "normal"), "session_request" => c["session_request"],
        "seconds" => Dict{String, Any}("execution" => c["execution_seconds"], "compile" => c["compile_seconds"],
                                       "gc" => c["gc_seconds"], "run" => c["run_seconds"]),
        "allocated_bytes" => c["allocated_bytes"],
        "capability_requests" => deepcopy(get(rec, "capability_requests", Dict{String, Any}[])),
        (k => deepcopy(get(rec, k, nothing)) for k in ("dispatch", "memo", "references"))...,
        "tools" => deepcopy(get(c, "tools", Dict{String, Any}[])),
        "codegraph" => deepcopy(get(c, "codegraph", Dict{String, Any}[])),
        "budget_exceeded" => get(c, "budget_exceeded", nothing),
        "world_age_hint" => get(c, "world_age_hint", nothing),
        "receipts" => "palette_control {\"action\":\"receipts\",\"call\":$n} returns the host's receipts for this call",
        "limits" => "Compile time, GC time and allocation are process-wide: work other tasks did during the call is counted. run = execution - compile - GC. Dispatch is recorded only in the traced context, memo hits only in the memoized one, replaced methods only in the reference one; each covers the outermost call of every top-level statement (dispatch, memo) or the whole call (references).")
end

"""
    compact_turn_costs(costs::AbstractDict) -> Dict{String, Any}

Return a compact numeric projection of a `TURN_COSTS` dictionary without the
static 466-byte `limits` prose paragraph or null fields (used by `view="compact"`).
"""
function compact_turn_costs(costs::AbstractDict)::Dict{String, Any}
    out = Dict{String, Any}()
    for k in ("call", "execution_seconds", "compile_seconds", "gc_seconds", "allocated_bytes", "failed_phase")
        v = get(costs, k, nothing)
        v !== nothing && (out[k] = v)
    end
    return out
end
