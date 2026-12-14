# Shared Julia security test harness powered by vendored FormerHorse.jl
# (zero external dependencies, 100% offline-buildable).
#
# Every runtime/security/test_*.jl suite uses this harness to support:
#   - `julia --startup-file=no runtime/security/test_foo.jl --list`
#       prints JSON array of case IDs (`Class.test_name`) for xtask sharding
#   - `julia --startup-file=no runtime/security/test_foo.jl [-v] [case_id ...]`
#       runs all cases (or the named shard subset) and exits 0 iff 0 failures/errors.

module SecurityHarness

using Test

const SECURITY_DIR = @__DIR__
const REPO_DIR = normpath(joinpath(SECURITY_DIR, "..", ".."))
const VENDOR_FH = joinpath(SECURITY_DIR, "vendor", "FormerHorse")

if !(VENDOR_FH in LOAD_PATH)
    pushfirst!(LOAD_PATH, VENDOR_FH)
end

using FormerHorse
using FormerHorse.Proc
using FormerHorse.Sock
using FormerHorse.Fs
using FormerHorse.Json

include(joinpath(SECURITY_DIR, "host_adapter.jl"))
using .HostAdapter

export REPO_DIR, SECURITY_DIR, project_dir, has_bwrap,
       FormerHorse, Proc, Sock, Fs, Json, HostAdapter,
       mkfifo_path, kill_pid, wait_pid_exit, lstat_mode, stat_mode,
       spawn_json_session, json_line_turn, close_json_proc!,
       run_suite_cli, SuiteSkip

struct SuiteSkip <: Exception
    reason::String
end

project_dir()::String = get(ENV, "PALETTE_TEST_PROJECT_DIR", REPO_DIR)
has_bwrap()::Bool = Sys.which("bwrap") !== nothing

function mkfifo_path(path::AbstractString, mode::Integer = 0o600)
    rc = ccall(:mkfifo, Cint, (Cstring, UInt32), String(path), UInt32(mode))
    rc == 0 || throw(SystemError("mkfifo($path)", Libc.errno()))
    return String(path)
end

function kill_pid(pid::Integer, sig::Integer = 9)::Int
    return Int(ccall(:kill, Cint, (Cint, Cint), Cint(pid), Cint(sig)))
end

function pid_alive(pid::Integer)::Bool
    rc = ccall(:kill, Cint, (Cint, Cint), Cint(pid), Cint(0))
    if rc != 0 && Libc.errno() != Libc.EPERM
        return false
    end
    stat_path = "/proc/$(pid)/stat"
    if isfile(stat_path)
        try
            s = read(stat_path, String)
            idx = findlast(')', s)
            if idx !== nothing
                rest = lstrip(s[nextind(s, idx):end])
                if !isempty(rest) && (rest[1] == 'Z' || rest[1] == 'X')
                    return false
                end
            end
        catch
            return false
        end
    end
    return true
end

function wait_pid_exit(pid::Integer, timeout_s::Real = 10.0)::Bool
    deadline = time() + Float64(timeout_s)
    while time() < deadline
        pid_alive(pid) || return true
        sleep(0.05)
    end
    return !pid_alive(pid)
end

lstat_mode(path::AbstractString)::UInt32 = UInt32(lstat(String(path)).mode & 0o7777)
stat_mode(path::AbstractString)::UInt32 = UInt32(stat(String(path)).mode & 0o7777)

"""Spawn a JSON-line session process (`palette-host session ...`) and read its HELLO."""
function spawn_json_session(argv::Vector{String};
                            env::Union{Nothing, AbstractDict} = nothing,
                            hello_timeout_s::Real = 60.0)::Tuple{Proc.ProcHandle, Dict{String, Any}}
    h = env === nothing ? Proc.spawn(Cmd(argv)) : Proc.spawn(Cmd(argv); env = env)
    try
        line = Proc.read_line(h; timeout_s = Float64(hello_timeout_s))
        hello = (line === nothing || isempty(line)) ? Dict{String, Any}() : Json.parse(String(line))
        return (h, hello)
    catch
        close_json_proc!(h; wait_timeout_s = 10.0)
        rethrow()
    end
end

"""Send one JSON-line request (`request_id`, `code`, and optional fields) and parse the reply."""
function json_line_turn(proc::Proc.ProcHandle, code::AbstractString;
                        request_id::AbstractString = "1",
                        read_timeout_s::Real = 120.0,
                        fields...)::Dict{String, Any}
    req = Dict{String, Any}("request_id" => String(request_id), "code" => String(code))
    for (k, v) in fields
        req[string(k)] = v
    end
    Proc.write_line(proc, Json.stringify(req))
    line = Proc.read_line(proc; timeout_s = Float64(read_timeout_s))
    (line === nothing || isempty(line)) && error("no reply from JSON-line session process")
    return Json.parse(String(line))
end

"""Close stdin and wait for a JSON-line session process to exit, escalating to kill on timeout."""
function close_json_proc!(h::Proc.ProcHandle; wait_timeout_s::Real = 60.0)
    try
        Proc.close_stdin(h)
    catch
    end
    r = Proc.wait_exit(h; timeout_s = Float64(wait_timeout_s))
    if Proc.is_running(h)
        try
            Proc.kill_proc(h)
            Proc.wait_exit(h; timeout_s = 10.0)
        catch
        end
    end
    return r
end

function run_suite_cli(suite_name::AbstractString, cases::Vector{Tuple{String, Function}}, args::Vector{String} = ARGS)::Int
    if "--list" in args
        println(Json.stringify(String[id for (id, _) in cases]))
        return 0
    end

    selected_ids = Set{String}(String[a for a in args if !startswith(a, "-")])
    to_run = isempty(selected_ids) ? cases : Tuple{String, Function}[(id, fn) for (id, fn) in cases if id in selected_ids]

    if !isempty(selected_ids)
        known = Set{String}(String[id for (id, _) in cases])
        missing_ids = [id for id in selected_ids if !(id in known)]
        if !isempty(missing_ids)
            println(stderr, "Unknown test case(s) in $(suite_name): ", join(missing_ids, ", "))
            return 2
        end
    end

    n_pass = 0
    n_fail = 0
    n_err = 0
    n_skip = 0

    for (id, fn) in to_run
        t0 = time()
        ts = Test.DefaultTestSet(id)
        skipped = false
        skip_msg = ""
        err_caught = nothing
        Test.push_testset(ts)
        try
            fn()
        catch e
            if e isa SuiteSkip
                skipped = true
                skip_msg = e.reason
            else
                err_caught = e
                bt = catch_backtrace()
                println(stderr, "  exception in ", id, ": ", sprint(showerror, err_caught, bt))
                Test.record(ts, Test.Error(:test_error, Expr(:call, Symbol(id)), err_caught, Base.current_exceptions(), LineNumberNode(0)))
            end
        finally
            Test.pop_testset()
        end
        dt = round(time() - t0; digits = 2)
        if skipped
            n_skip += 1
            println("SKIP ", id, " (", dt, "s): ", skip_msg)
        else
            c = Test.get_test_counts(ts)
            p = c.passes + c.cumulative_passes
            f = c.fails + c.cumulative_fails
            e = c.errors + c.cumulative_errors
            if f == 0 && e == 0
                n_pass += 1
                println("PASS ", id, " (", p, " assertions, ", dt, "s)")
            else
                f > 0 && (n_fail += 1)
                e > 0 && (n_err += 1)
                println("FAIL ", id, " (pass=", p, " fail=", f, " err=", e, ", ", dt, "s)")
                if err_caught !== nothing
                    println(stderr, "  exception in ", id, ": ", sprint(showerror, err_caught))
                end
            end
        end
        flush(stdout)
    end

    println("SECURITY_SUITE_SUMMARY [", suite_name, "]: pass=", n_pass, " fail=", n_fail, " err=", n_err, " skip=", n_skip)
    allow_skip = get(ENV, "PALETTE_ALLOW_SKIP", "0") == "1"
    if n_skip > 0 && !allow_skip
        println(stderr, "FAIL [", suite_name, "]: ", n_skip, " skipped case(s) (set PALETTE_ALLOW_SKIP=1 to allow skips)")
        flush(stderr)
    end
    flush(stdout)
    return (n_fail == 0 && n_err == 0 && (n_skip == 0 || allow_skip)) ? 0 : 1
end

end # module SecurityHarness
