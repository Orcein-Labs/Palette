# A digest of long build and test output.
#
# A failing cargo, tsc, dune, go or test-runner run can print thousands of
# lines, and the host shows a long result with its middle elided: the model
# then sees the first screen and the summary, not the errors in between. When
# a call's output is long and holds recognisable failures, a short digest of
# them opens the result, where elision never reaches.

const ANSI_ESCAPE = r"\e\[[0-9;?]*[A-Za-z]"
# Output shorter than this is shown whole, so it needs no digest.
const DIGEST_MIN_CHARS = 4000
const DIGEST_MAX_ENTRIES = 12

# Zero-LLVM pure-Julia CSI ANSI escape stripper matching r"\e\[[0-9;?]*[A-Za-z]".
# Fast path returns the input String with 0 allocations when no ESC (0x1b) byte is present.
function strip_ansi(s::AbstractString)::String
    str = s isa String ? s : String(s)
    cu = codeunits(str)
    first_esc = findfirst(==(0x1b), cu)
    first_esc === nothing && return str
    n = length(cu)
    out = Vector{UInt8}()
    sizehint!(out, n)
    # Copy prefix before first ESC in one slice.
    for k in 1:(first_esc - 1)
        @inbounds push!(out, cu[k])
    end
    i = first_esc
    @inbounds while i <= n
        b = cu[i]
        if b == 0x1b && i + 1 <= n && cu[i + 1] == 0x5b # ESC '['
            j = i + 2
            while j <= n
                c = cu[j]
                if (0x30 <= c <= 0x39) || c == 0x3b || c == 0x3f # '0'..'9', ';', '?'
                    j += 1
                else
                    break
                end
            end
            if j <= n
                fin = cu[j]
                if (0x41 <= fin <= 0x5a) || (0x61 <= fin <= 0x7a) # 'A'..'Z' or 'a'..'z'
                    i = j + 1
                    continue
                end
            end
        end
        push!(out, b)
        i += 1
    end
    return String(out)
end

struct Finding
    kind::Symbol          # :error, :warning or :test
    location::String      # "path:line[:col]", or "" when the tool gives none
    message::String
end

# Each tool's error shapes, as (pattern, kind, location, message) readers over
# one line; the few multi-line shapes are handled after.
const LINE_SHAPES = [
    # tsc: a.ts(2,19): error TS2322: ...   and pretty: a.ts:2:19 - error TS2322: ...
    (r"^(\S+?\.[cm]?[jt]sx?)\((\d+),(\d+)\): (error|warning) (TS\d+: .*)$", m -> (Symbol(m[4]), "$(m[1]):$(m[2]):$(m[3])", m[5])),
    (r"^(\S+?\.[cm]?[jt]sx?):(\d+):(\d+) - (error|warning) (TS\d+: .*)$", m -> (Symbol(m[4]), "$(m[1]):$(m[2]):$(m[3])", m[5])),
    # go build/vet: ./m.go:2:14: declared and not used: x
    (r"^(\.?/?[\w./-]+\.go):(\d+):(\d+): (.*)$", m -> (:error, "$(m[1]):$(m[2]):$(m[3])", m[4])),
    # pytest: FAILED tests/test_x.py::test_a - AssertionError: ...
    (r"^FAILED ([\w./-]+::[\w\[\]./-]+)(?: - (.*))?$", m -> (:test, m[1], something(m[2], "failed"))),
    # cargo test: test tests::adds ... FAILED
    (r"^test (\S+) \.\.\. FAILED$", m -> (:test, m[1], "failed")),
    # jest/vitest: ● Suite › name   and node:test: ✖ name (4.01ms) (the summary block repeats them)
    (r"^\s*● (.+)$", m -> (:test, "", m[1])),
    (r"^✖ (?!failing tests:)(.+?)(?: \([\d.]+m?s\))?$", m -> (:test, "", m[1])),
    # Julia Test: Test Failed at /path/file.jl:12
    (r"^Test Failed at (\S+:\d+)", m -> (:test, m[1], "Test Failed")),
    (r"^Error During Test at (\S+:\d+)", m -> (:test, m[1], "Error During Test")),
]

function findings(text::AbstractString)
    out = Finding[]
    lines = split(text, '\n')
    for (i, line) in enumerate(lines)
        # rustc/cargo: error[E0308]: message, with the location on a following ` --> ` line
        if (m = match(r"^(error|warning)(\[\w+\])?: (.*)$", line)) !== nothing
            loc = ""
            for j in i+1:min(i + 3, length(lines))
                (l = match(r"^\s*--> (\S+)$", lines[j])) !== nothing && (loc = l[1]; break)
            end
            # cargo's closing lines (could not compile, test failed) only restate the count.
            isempty(loc) && occursin(r"^(could not compile|test failed|aborting due to|\d+ warnings? emitted|build failed)", m[3]) && continue
            push!(out, Finding(Symbol(m[1]), loc, string(something(m[2], ""), isempty(something(m[2], "")) ? "" : ": ", m[3])))
            continue
        end
        # unittest: FAIL: test_a (test_x.T.test_a), then a traceback ending in the exception
        if (m = match(r"^(FAIL|ERROR): (\w+) \(([\w.]+)\)", line)) !== nothing
            loc = ""; msg = m[1] == "FAIL" ? "failed" : "raised an error"
            for j in i+1:min(i + 60, length(lines))
                (startswith(lines[j], "=====") || startswith(lines[j], "Ran ")) && break
                (f = match(r"^\s*File \"([^\"]+)\", line (\d+)", lines[j])) !== nothing && (loc = "$(f[1]):$(f[2])")
                (x = match(r"^(\w*(?:Error|Exception|Exit)\w*): (.*)$", lines[j])) !== nothing && (msg = "$(x[1]): $(x[2])")
            end
            push!(out, Finding(:test, loc, "$(m[3]): $msg"))
            continue
        end
        # go test: --- FAIL: TestAdd (0.00s), then indented   m_test.go:3: message
        if (m = match(r"^\s*--- FAIL: (\S+)", line)) !== nothing
            loc = ""; msg = "failed"
            if i < length(lines) && (d = match(r"^\s+(\S+_test\.go:\d+): (.*)$", lines[i+1])) !== nothing
                loc = d[1]; msg = d[2]
            end
            push!(out, Finding(:test, loc, "$(m[1]): $msg"))
            continue
        end
        # rust test panics: thread 'tests::adds' (123) panicked at src/main.rs:4:23:  then the message
        if (m = match(r"^thread '([^']+)'.* panicked at (\S+?):?$", line)) !== nothing
            msg = i < length(lines) ? strip(lines[i+1]) : ""
            push!(out, Finding(:test, m[2], "$(m[1]) panicked: $msg"))
            continue
        end
        # OCaml: File "bin/m.ml", line 1, characters 28-31:  ... then Error: message
        if (m = match(r"^File \"([^\"]+)\", line (\d+)", line)) !== nothing
            for j in i+1:min(i + 8, length(lines))
                if (e = match(r"^(Error|Warning[^:]*): (.*)$", lines[j])) !== nothing
                    msg = e[2]
                    for k in j+1:min(j + 3, length(lines))
                        startswith(lines[k], "  ") || break
                        msg *= " " * strip(lines[k])
                    end
                    push!(out, Finding(startswith(e[1], "Error") ? :error : :warning, "$(m[1]):$(m[2])", msg))
                    break
                end
            end
            continue
        end
        for (rx, read) in LINE_SHAPES
            if (m = match(rx, line)) !== nothing
                kind, loc, msg = read(m)
                push!(out, Finding(kind, loc, strip(msg)))
                break
            end
        end
    end
    return out
end

"""
    with_digest(output) -> String

`output` without ANSI colour codes, and, when it is long and holds recognisable
errors or failing tests, a digest of them in front.
"""
function with_digest(output::AbstractString)
    text = strip_ansi(output)
    length(text) < DIGEST_MIN_CHARS && return text
    fs = findings(text)
    isempty(fs) && return text
    seen = Set{Tuple{Symbol, String, String}}()
    unique_fs = Finding[]
    for f in fs
        key = (f.kind, f.location, f.message)
        key in seen && continue
        push!(seen, key); push!(unique_fs, f)
    end
    panicked = Set(first(split(f.message, " panicked: ")) for f in unique_fs if f.kind === :test && occursin(" panicked: ", f.message))
    filter!(f -> !(f.kind === :test && f.message == "failed" && f.location in panicked), unique_fs)
    n(k) = count(f -> f.kind === k, unique_fs)
    counts = join(filter(!isempty, [n(:error) > 0 ? "$(n(:error)) error$(n(:error) == 1 ? "" : "s")" : "",
                                     n(:warning) > 0 ? "$(n(:warning)) warning$(n(:warning) == 1 ? "" : "s")" : "",
                                     n(:test) > 0 ? "$(n(:test)) failing test$(n(:test) == 1 ? "" : "s")" : ""]), ", ")
    # Errors and failing tests first; warnings only while there is room.
    ordered = vcat(filter(f -> f.kind !== :warning, unique_fs), filter(f -> f.kind === :warning, unique_fs))
    shown = first(ordered, DIGEST_MAX_ENTRIES)
    lines = ["[digest of $(count(==('\n'), text) + 1) lines of output: $counts]"]
    for f in shown
        loc = isempty(f.location) ? "" : f.location * "  "
        label = f.kind === :test ? "test " : string(f.kind, startswith(f.message, "[") ? "" : " ")
        push!(lines, "  $loc$label$(first(f.message, 200))")
    end
    length(ordered) > length(shown) && push!(lines, "  … and $(length(ordered) - length(shown)) more")
    return join(lines, "\n") * "\n\n" * text
end

# ------------------------------------------------------------------------------
# Palette v1.4 Tight-Beam Digesters: Julia Test Receipts & Workspace Stacktraces
# ------------------------------------------------------------------------------

const _TB_RE_FRAME_NUM = r"\A\s*\[(\d+)\]\s*(.+)\z"
const _TB_RE_FRAME_LOC = r"\A\s*@\s*(?:([^\s]+)\s+)?(.+?):(\d+)(?:\s+\[[^\]]+\])?\s*\z"
const _TB_RE_SHARD_SUM = r"===\s*SHARD SUMMARY:.*==="
const _TB_RE_SWAPS = r"Swaps:\s*(\d+)"
const _TB_RE_RSS = r"Maximum resident set size \(kbytes\):\s*(\d+)"
const _TB_RE_ELAPSED = r"Elapsed \(wall clock\) time \([^)]*\):\s*([^\r\n]+)"
const _TB_RE_STDLIB_PATH = r"(?:/\.julia/juliaup/|/share/julia/stdlib/|\./(?:Base|loading|boot|essentials|client|error|task)\.jl)"
const _TB_RE_NOISE_LINE = r"\A\s*(?:Updating\s|Status\s|Precompiling|Compiling\s|\[\w{8}\]|Info:\s+Precompiling|\d+\s+dependenc|Progress\s|✓)"

function _tb_is_workspace_frame(loc::AbstractString, repo_root::String)::Bool
    occursin(_TB_RE_STDLIB_PATH, loc) && return false
    isempty(repo_root) && return true
    return occursin(repo_root, loc)
end

"""
    digest_stacktrace(raw::AbstractString; repo_root="", max_frames=8) -> String
    Api.digest_stacktrace(raw; repo_root="", max_frames=8) -> String

Collapse noisy Julia error/test stacktraces into error headers plus workspace-only
stack frames (stripping stdlib/Base/Pkg frames with an explicit omission count).
"""
function digest_stacktrace(raw::AbstractString; repo_root::AbstractString = "", max_frames::Int = 8)::String
    text = strip_ansi(raw)
    lines = split(text, '\n')
    root_s = String(repo_root)
    io = IOBuffer()
    err_lines = String[]
    kept_frames = String[]
    omitted_stdlib = 0
    in_trace = false
    i = 1
    n = length(lines)
    while i <= n
        sln = strip(lines[i])
        if startswith(sln, "ERROR:") || occursin("Test Failed at", sln) ||
           occursin("Error During Test at", sln) || occursin("Expression:", sln) || occursin("Evaluated:", sln)
            push!(err_lines, String(sln))
        elseif occursin("Stacktrace:", sln)
            in_trace = true
        elseif in_trace
            mf = match(_TB_RE_FRAME_NUM, sln)
            if mf !== nothing
                fn_sig = strip(String(mf.captures[2]))
                loc_str = ""
                if i < n
                    ml = match(_TB_RE_FRAME_LOC, strip(lines[i + 1]))
                    if ml !== nothing
                        loc_str = String(ml.captures[2]) * ":" * String(ml.captures[3])
                        i += 1
                    end
                end
                if _tb_is_workspace_frame(loc_str, root_s) && length(kept_frames) < max_frames
                    push!(kept_frames, "  [$(mf.captures[1])] $(fn_sig) @ $(isempty(loc_str) ? "<inline>" : loc_str)")
                else
                    omitted_stdlib += 1
                end
            elseif isempty(sln)
                in_trace = false
            end
        end
        i += 1
    end
    for el in err_lines
        println(io, el)
    end
    if !isempty(kept_frames) || omitted_stdlib > 0
        println(io, "Frames (workspace only):")
        for fr in kept_frames
            println(io, fr)
        end
        omitted_stdlib > 0 && println(io, "  (+$(omitted_stdlib) stdlib/Base/Pkg frames omitted)")
    end
    out = strip(String(take!(io)))
    return isempty(out) ? strip(text) : out
end

"""
    digest_test_output(raw::AbstractString; repo_root="") -> String
    Api.digest_test_output(raw; repo_root="") -> String

Compress verbose `Pkg.test()`, sharded test, or certifier logs into a deterministic
3-line pass receipt or a workspace-frames-only failure card (preserving `Swaps`/RSS).
"""
function digest_test_output(raw::AbstractString; repo_root::AbstractString = "")::String
    s = strip_ansi(raw)
    lines = split(s, '\n')
    has_fail = occursin("Test Failed", s) || occursin("Error During Test", s) ||
               occursin("ERROR:", s) || occursin("Some tests did not pass", s)

    shard_line = ""
    for ln in lines
        m = match(_TB_RE_SHARD_SUM, ln)
        m !== nothing && (shard_line = strip(String(ln)))
    end

    pass_tot = 0
    fail_tot = 0
    suites = 0
    for ln in lines
        occursin("Test Summary:", ln) && continue
        occursin("|", ln) || continue
        occursin("Pass", ln) && occursin("Total", ln) && continue
        parts = split(ln, '|')
        length(parts) == 2 || continue
        nums = [tryparse(Int, String(tok)) for tok in split(strip(parts[2]))]
        valid = Int[x for x in nums if x !== nothing]
        if length(valid) == 2 && valid[1] == valid[2]
            pass_tot += valid[1]
            suites += 1
        elseif length(valid) >= 3
            pass_tot += valid[1]
            fail_tot += valid[2]
            suites += 1
        end
    end

    m_sw = match(_TB_RE_SWAPS, s)
    m_rss = match(_TB_RE_RSS, s)
    m_el = match(_TB_RE_ELAPSED, s)
    res_parts = String[]
    m_el !== nothing && push!(res_parts, "elapsed=" * strip(String(m_el.captures[1])))
    if m_rss !== nothing
        rk = something(tryparse(Int, String(m_rss.captures[1])), 0)
        push!(res_parts, "rss=$(round(rk / 1048576.0; digits = 2))GiB")
    end
    m_sw !== nothing && push!(res_parts, "Swaps:" * String(m_sw.captures[1]))

    io = IOBuffer()
    if !has_fail
        if !isempty(shard_line)
            println(io, "PASS | ", shard_line)
        elseif suites > 0
            println(io, "PASS | suites=$(suites) pass=$(pass_tot)/$(pass_tot) fail=0")
        else
            kept = String[]
            for ln in lines
                t = strip(ln)
                isempty(t) && continue
                occursin(_TB_RE_NOISE_LINE, t) && continue
                if occursin("PASS", t) || occursin("CERTIFIED", t) || occursin("ALL ", t) || occursin("VERDICT", uppercase(t))
                    push!(kept, String(t))
                end
            end
            if isempty(kept)
                non_noise = String[String(strip(ln)) for ln in lines if !isempty(strip(ln)) && !occursin(_TB_RE_NOISE_LINE, ln)]
                tail_n = min(3, length(non_noise))
                for ln in @view non_noise[(end - tail_n + 1):end]
                    println(io, ln)
                end
            else
                println(io, "PASS | ", length(kept), " verified lines:")
                for ln in @view kept[1:min(5, length(kept))]
                    println(io, "  ", ln)
                end
            end
        end
        isempty(res_parts) || println(io, "RES  | ", join(res_parts, " · "))
        return strip(String(take!(io)))
    end

    println(io, "FAIL | suites=$(suites) pass=$(pass_tot) fail=$(max(fail_tot, 1))")
    isempty(res_parts) || println(io, "RES  | ", join(res_parts, " · "))
    println(io, digest_stacktrace(s; repo_root = repo_root))
    return strip(String(take!(io)))
end

# ------------------------------------------------------------------------------
# Phidra Lean v4 / Lake Build Error Digester (Promoted in Palette v1.2.2)
# ------------------------------------------------------------------------------

struct _LeanDiagEvent
    severity::Symbol
    file::String
    line::Int
    col::Int
    category::String
    headline::String
    detail::String
end

const _LD_RE_FMT1 = r"^(error|warning):\s+([^:\s]+\.lean):(\d+):(\d+):\s*(.*)$"
const _LD_RE_FMT2 = r"^([^:\s]+\.lean):(\d+):(\d+):\s*(error|warning):\s*(.*)$"
const _LD_RE_RC = r"^BUILD_RC=(\d+)"
const _LD_RE_SEC = r"^BUILD_SEC=([0-9\.]+)"
const _LD_RE_OK = r"Build completed successfully"

function _ld_classify(msg::String)::String
    occursin("This simp argument is unused", msg) && return "unusedSimpArgs"
    occursin("has been deprecated", msg) && return "deprecated"
    occursin("unsolved goals", msg) && return "unsolved_goals"
    occursin("type mismatch", msg) && return "type_mismatch"
    occursin("failed to synthesize", msg) && return "synth_failed"
    occursin("Tactic `rewrite` failed", msg) && return "rw_failed"
    occursin("Tactic `simp`", msg) && return "simp_failed"
    occursin("unknown identifier", msg) && return "unknown_ident"
    occursin("unknown constant", msg) && return "unknown_const"
    occursin("maximum recursion depth", msg) && return "recursion_depth"
    occursin("deterministic timeout", msg) && return "heartbeat_timeout"
    occursin("maximum number of errors", msg) && return "max_errors_abort"
    occursin("ambiguous", msg) && return "ambiguous"
    occursin("unused variable", msg) && return "unused_var"
    occursin("declaration uses 'sorry'", msg) && return "uses_sorry"
    return "other"
end

function _ld_short(s::AbstractString, maxlen::Int)::String
    t = String(strip(s))
    ncodeunits(t) <= maxlen && return t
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

function _ld_parse_log(raw::String)
    events = _LeanDiagEvent[]
    build_rc = ""
    build_sec = ""
    built_ok = false
    lines = split(raw, '\n')
    n = length(lines)
    i = 1
    while i <= n
        l = String(lines[i])
        if isempty(build_rc)
            m_rc = match(_LD_RE_RC, l)
            m_rc !== nothing && (build_rc = String(m_rc.captures[1]))
        end
        if isempty(build_sec)
            m_s = match(_LD_RE_SEC, l)
            m_s !== nothing && (build_sec = String(m_s.captures[1]))
        end
        occursin(_LD_RE_OK, l) && (built_ok = true)

        sev = :none
        file = ""
        ln = 0
        col = 0
        msg = ""
        m1 = match(_LD_RE_FMT1, l)
        if m1 !== nothing
            sev = m1.captures[1] == "error" ? :error : :warning
            file = basename(String(m1.captures[2]))
            ln = something(tryparse(Int, String(m1.captures[3])), 0)
            col = something(tryparse(Int, String(m1.captures[4])), 0)
            msg = String(strip(m1.captures[5]))
        else
            m2 = match(_LD_RE_FMT2, l)
            if m2 !== nothing
                file = basename(String(m2.captures[1]))
                ln = something(tryparse(Int, String(m2.captures[2])), 0)
                col = something(tryparse(Int, String(m2.captures[3])), 0)
                sev = m2.captures[4] == "error" ? :error : :warning
                msg = String(strip(m2.captures[5]))
            end
        end

        if sev !== :none
            cat = _ld_classify(msg)
            detail = ""
            j = i + 1
            while j <= min(n, i + 4)
                nxt = String(strip(lines[j]))
                (isempty(nxt) || startswith(nxt, "Note:") || startswith(nxt, "Hint:")) && break
                (match(_LD_RE_FMT1, String(lines[j])) !== nothing || match(_LD_RE_FMT2, String(lines[j])) !== nothing) && break
                if cat == "unusedSimpArgs" && isempty(detail)
                    detail = _ld_short(nxt, 40)
                    break
                elseif startswith(nxt, "⊢") || startswith(nxt, "has type") || startswith(nxt, "expected")
                    detail = _ld_short(nxt, 90)
                    break
                end
                j += 1
            end
            push!(events, _LeanDiagEvent(sev, file, ln, col, cat, _ld_short(msg, 95), detail))
        end
        i += 1
    end
    return (events = events, build_rc = build_rc, build_sec = build_sec, built_ok = built_ok)
end

"""
    digest_lean_errors(raw::AbstractString; max_bytes::Int=2000, max_groups::Int=14) -> String

Collapses verbose Lean 4 / `lake build` logs (`56-70 KB` error walls and
`maxErrors=100` cascades) into a deterministic `<= max_bytes` root-cause summary
grouped by `(file, category)` with batched `unusedSimpArgs` warnings.
"""
function digest_lean_errors(raw::AbstractString; max_bytes::Int = 2000, max_groups::Int = 14)::String
    s = strip_ansi(String(raw))
    parsed = _ld_parse_log(s)
    events = parsed.events
    n_err = count(e -> e.severity === :error, events)
    n_warn = count(e -> e.severity === :warning, events)
    status = if parsed.build_rc == "0" || (parsed.built_ok && n_err == 0)
        "PASS"
    elseif n_err > 0 || parsed.build_rc == "1"
        "FAIL"
    else
        "INFO"
    end

    io = IOBuffer()
    sec_part = isempty(parsed.build_sec) ? "" : " time=$(parsed.build_sec)s"
    rc_part = isempty(parsed.build_rc) ? "" : " rc=$(parsed.build_rc)"
    println(io, "LEAN_DIGEST ", status, " | errors=", n_err, " warnings=", n_warn, rc_part, sec_part, " | raw=", ncodeunits(s), "B")

    err_groups = Dict{Tuple{String, String}, Vector{_LeanDiagEvent}}()
    err_order = Tuple{String, String}[]
    for e in events
        e.severity === :error || continue
        key = (e.file, e.category)
        if !haskey(err_groups, key)
            err_groups[key] = _LeanDiagEvent[]
            push!(err_order, key)
        end
        push!(err_groups[key], e)
    end
    if !isempty(err_order)
        sort!(err_order; by = k -> (k[1], err_groups[k][1].line))
        shown = 0
        for key in err_order
            shown >= max_groups && break
            vec = err_groups[key]
            fe = vec[1]
            extra_lns = String["L$(vec[idx].line)" for idx in 2:min(length(vec), 5)]
            more_s = length(vec) > 5 ? ",+$(length(vec) - 5) more" : ""
            also_s = isempty(extra_lns) ? "" : " [also: " * join(extra_lns, ",") * more_s * "]"
            det_s = isempty(fe.detail) ? "" : " :: " * fe.detail
            line_out = "  ERR [$(fe.category) ×$(length(vec))] $(fe.file):$(fe.line):$(fe.col): $(fe.headline)$(det_s)$(also_s)"
            if io.size + ncodeunits(line_out) + 120 > max_bytes
                println(io, "  ... (+$(length(err_order) - shown) error groups omitted for <=$(max_bytes)B budget)")
                break
            end
            println(io, line_out)
            shown += 1
        end
    end

    warn_groups = Dict{Tuple{String, String}, Vector{_LeanDiagEvent}}()
    warn_order = Tuple{String, String}[]
    for e in events
        e.severity === :warning || continue
        key = (e.file, e.category)
        if !haskey(warn_groups, key)
            warn_groups[key] = _LeanDiagEvent[]
            push!(warn_order, key)
        end
        push!(warn_groups[key], e)
    end
    if !isempty(warn_order)
        sort!(warn_order; by = k -> (-length(warn_groups[k]), k[1], k[2]))
        for key in warn_order
            vec = warn_groups[key]
            locs = String[isempty(vec[idx].detail) ? "L$(vec[idx].line)" : "L$(vec[idx].line)($(vec[idx].detail))" for idx in 1:min(length(vec), 6)]
            more_s = length(vec) > 6 ? ",+$(length(vec) - 6)" : ""
            line_out = "  WARN [$(key[2]) ×$(length(vec))] $(key[1]): " * join(locs, ", ") * more_s
            io.size + ncodeunits(line_out) + 60 > max_bytes && break
            println(io, line_out)
        end
    end
    return strip(String(take!(io)))
end
