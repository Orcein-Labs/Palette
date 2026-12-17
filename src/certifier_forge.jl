# ==============================================================================
# Palette Certifier Forge: AST Pin Discovery, Isolated Fault-Injection Mutant
# Killing, and Single-Source-of-Truth Certified Report Rendering / Drift Gate
# ==============================================================================

"""
    CertPinSite

AST-discovered verification pin, tolerance literal, hygiene hazard, or formatter
call inside a certifier source file.
"""
struct CertPinSite
    fn_name::String
    line::Int
    kind::Symbol       # :check_pin, :assert_macro, :tol_literal, :rng_hazard, :fmt_outward, :sprintf_call
    relop::Symbol      # :eq, :neq, :lt, :le, :gt, :ge, :pred, :none
    expr_preview::String
end

"""
    CertScanResult

Zero-dependency AST inventory of a certifier Julia source file.
"""
struct CertScanResult
    path::String
    n_lines::Int
    n_functions::Int
    n_check_pins::Int
    n_assert_macros::Int
    n_tol_literals::Int
    n_rng_hazards::Int
    n_fmt_outward::Int
    n_sprintf_calls::Int
    pins::Vector{CertPinSite}
    parse_ms::Float64
end

"""
    CertMutantOutcome

Execution result for a single AST-synthesized fault-injection mutant.
"""
struct CertMutantOutcome
    id::String
    fault_class::Symbol   # :PIN_INVERT, :RELOP_FLIP, :BOUND_PERTURB, :SUBPROCESS_KILL
    target_fn::String
    target_line::Int
    killed::Bool
    elapsed_ms::Float64
    mode::Symbol          # :inworld or :subprocess
    reason::String
end

"""
    CertPerturbResult

Structured mutation-testing receipt returned by `Palette.perturb_certifier!`.
"""
struct CertPerturbResult
    path::String
    sha256::String
    scan::CertScanResult
    killed::Int
    survived::Int
    total::Int
    kill_rate::Float64
    confirm_subprocess::Bool
    subprocess_killed::Bool
    elapsed_ms::Float64
    outcomes::Vector{CertMutantOutcome}
end

"""
    CertReportVerifyResult

Fail-closed drift-check verdict returned by `Palette.verify_certified_report`.
"""
struct CertReportVerifyResult
    ok::Bool
    receipt_sha256::String
    matched_tokens::Int
    drift_line::Int
    reason::String
end

struct _ForgeMutantSpec
    id::String
    fault_class::Symbol
    target_fn::String
    target_line::Int
    find_str::String
    replace_str::String
    mode::Symbol
end

# ------------------------------------------------------------------------------
# Internal AST Helpers (Zero External Deps, Zero NLSP Warnings)
# ------------------------------------------------------------------------------

function _forge_extract_fn_name(sig)::String
    if sig isa Symbol
        return String(sig)
    elseif sig isa Expr && !isempty(sig.args)
        h = sig.head
        if h === :(::) || h === :where || h === :call || h === :curly
            return _forge_extract_fn_name(sig.args[1])
        end
    end
    return "<anon>"
end

function _forge_classify_relop(ex)::Symbol
    if ex isa Expr && ex.head === :call && !isempty(ex.args)
        op = ex.args[1]
        op === :(==) && return :eq
        op === :(===) && return :eq
        op === :(!=) && return :neq
        op === :(!==) && return :neq
        op === :(<) && return :lt
        op === :(<=) && return :le
        op === :(>) && return :gt
        op === :(>=) && return :ge
    elseif ex isa Expr && ex.head === :comparison && length(ex.args) >= 2
        op = ex.args[2]
        op === :(<) && return :lt
        op === :(<=) && return :le
        op === :(>) && return :gt
        op === :(>=) && return :ge
    end
    return :pred
end

function _forge_short_preview(ex, maxlen::Int = 84)::String
    s = replace(string(ex), r"\s+" => " ")
    ncodeunits(s) <= maxlen && return s
    buf = IOBuffer()
    n = 0
    for ch in s
        n += 1
        n > maxlen && break
        print(buf, ch)
    end
    print(buf, "...")
    return String(take!(buf))
end

function _forge_check_ast_errors!(node)::Nothing
    node isa Expr || return nothing
    if node.head === :error || node.head === :incomplete
        throw(ArgumentError("Certifier AST parse error: $(node)"))
    end
    for arg in node.args
        arg isa Expr && _forge_check_ast_errors!(arg)
    end
    return nothing
end

function _forge_walk_ast!(
    pins::Vector{CertPinSite},
    fn_count::Base.RefValue{Int},
    node,
    cur_fn::String,
    cur_line::Int,
    check_fn::Symbol,
)::Nothing
    node isa Expr || return nothing
    h = node.head

    if h === :function && length(node.args) >= 2
        fn_count[] += 1
        fname = _forge_extract_fn_name(node.args[1])
        _forge_walk_ast!(pins, fn_count, node.args[1], fname, cur_line, check_fn)
        _forge_walk_ast!(pins, fn_count, node.args[2], fname, cur_line, check_fn)
        return nothing
    elseif h === :(=) && length(node.args) == 2 && node.args[1] isa Expr
        lhs = node.args[1]
        is_fn = lhs.head === :call ||
                (lhs.head === :where && !isempty(lhs.args) && lhs.args[1] isa Expr && lhs.args[1].head === :call) ||
                (lhs.head === :(::) && !isempty(lhs.args) && lhs.args[1] isa Expr && lhs.args[1].head === :call)
        if is_fn
            fn_count[] += 1
            fname = _forge_extract_fn_name(lhs)
            _forge_walk_ast!(pins, fn_count, lhs, fname, cur_line, check_fn)
            _forge_walk_ast!(pins, fn_count, node.args[2], fname, cur_line, check_fn)
            return nothing
        end
    end

    if h === :macrocall && !isempty(node.args)
        mname = node.args[1]
        ln = (length(node.args) >= 2 && node.args[2] isa LineNumberNode) ? node.args[2].line : cur_line
        if mname === Symbol("@assert")
            push!(pins, CertPinSite(cur_fn, ln, :assert_macro, :pred, _forge_short_preview(node)))
        elseif mname === Symbol("@sprintf") || mname === Symbol("@printf")
            push!(pins, CertPinSite(cur_fn, ln, :sprintf_call, :none, _forge_short_preview(node)))
        end
    elseif h === :call && !isempty(node.args)
        callee = node.args[1]
        if callee === check_fn && length(node.args) >= 2 && cur_fn != String(check_fn)
            rel = _forge_classify_relop(node.args[2])
            push!(pins, CertPinSite(cur_fn, cur_line, :check_pin, rel, _forge_short_preview(node.args[2])))
        elseif callee === :MersenneTwister || callee === :randperm || callee === :Xoshiro
            push!(pins, CertPinSite(cur_fn, cur_line, :rng_hazard, :none, _forge_short_preview(node)))
        elseif callee === :fmt_rat_lo || callee === :fmt_rat_hi || callee === :fmt_iv_outward
            if cur_fn != "fmt_rat_lo" && cur_fn != "fmt_rat_hi" && cur_fn != "fmt_iv_outward"
                push!(pins, CertPinSite(cur_fn, cur_line, :fmt_outward, :none, _forge_short_preview(node)))
            end
        end
    elseif (h === :kw || h === :(=)) && length(node.args) == 2
        lhs_k = node.args[1]
        k = lhs_k isa Symbol ? lhs_k : (lhs_k isa Expr && lhs_k.head === :(::) && !isempty(lhs_k.args) && lhs_k.args[1] isa Symbol ? lhs_k.args[1] : nothing)
        if k === :tol || k === :atol || k === :rtol || k === :norm_tol
            push!(pins, CertPinSite(cur_fn, cur_line, :tol_literal, :none, _forge_short_preview(node)))
        end
    end

    line_track = cur_line
    for arg in node.args
        if arg isa LineNumberNode
            line_track = arg.line
        elseif arg isa Expr
            _forge_walk_ast!(pins, fn_count, arg, cur_fn, line_track, check_fn)
        end
    end
    return nothing
end

"""
    scan_certifier(path::AbstractString; check_fn::Symbol = :_check) -> CertScanResult

Parses `path` with `Meta.parseall` (zero external dependencies) and inventories
all `check_fn` pins, strippable `@assert` macros, tolerance literals, stdlib RNG
hazards, outward rational formatters, and `@sprintf`/`@printf` calls.
"""
function scan_certifier(path::AbstractString; check_fn::Symbol = :_check)::CertScanResult
    isfile(path) || throw(ArgumentError("scan_certifier: file not found: $path"))
    t0 = time_ns()
    src = read(path, String)
    n_lines = count('\n', src) + 1
    ast = Meta.parseall(src; filename = String(path))
    _forge_check_ast_errors!(ast)
    pins = CertPinSite[]
    fn_count = Ref(0)
    _forge_walk_ast!(pins, fn_count, ast, "<toplevel>", 1, check_fn)
    dt_ms = (time_ns() - t0) / 1e6

    return CertScanResult(
        String(path),
        n_lines,
        fn_count[],
        count(p -> p.kind === :check_pin, pins),
        count(p -> p.kind === :assert_macro, pins),
        count(p -> p.kind === :tol_literal, pins),
        count(p -> p.kind === :rng_hazard, pins),
        count(p -> p.kind === :fmt_outward, pins),
        count(p -> p.kind === :sprintf_call, pins),
        pins,
        dt_ms,
    )
end

# ------------------------------------------------------------------------------
# AST-Guided Mutant Synthesis & Isolated Execution
# ------------------------------------------------------------------------------

function _forge_flip_relop_in_line(line::String, check_prefix::String)::Union{Nothing, String}
    idx = findfirst(check_prefix, line)
    idx === nothing && return nothing
    for (op_from, op_to) in ((" >= ", " < "), (" <= ", " > "), (" == ", " != "), (" != ", " == "), (" > ", " <= "), (" < ", " >= "))
        pos = findnext(op_from, line, last(idx))
        if pos !== nothing
            before = first(pos) > firstindex(line) ? String(SubString(line, firstindex(line), prevind(line, first(pos)))) : ""
            after = last(pos) < lastindex(line) ? String(SubString(line, nextind(line, last(pos)), lastindex(line))) : ""
            return before * op_to * after
        end
    end
    return nothing
end

function _forge_invert_pin_in_line(line::String, check_prefix::String)::Union{Nothing, String}
    idx = findfirst(check_prefix, line)
    idx === nothing && return nothing
    # Find the comma separating condition from message at top-level paren depth 1
    depth = 1
    comma_idx = 0
    in_str = false
    i = nextind(line, last(idx))
    while i <= lastindex(line)
        ch = line[i]
        if in_str
            if ch == '\\'
                i = nextind(line, i)
                i <= lastindex(line) && (i = nextind(line, i))
                continue
            elseif ch == '"'
                in_str = false
            end
        else
            if ch == '"'
                in_str = true
            elseif ch == '(' || ch == '[' || ch == '{'
                depth += 1
            elseif ch == ')' || ch == ']' || ch == '}'
                depth -= 1
                depth == 0 && break
            elseif ch == ',' && depth == 1
                comma_idx = i
                break
            end
        end
        i = nextind(line, i)
    end
    comma_idx == 0 && return nothing
    cond_start = nextind(line, last(idx))
    cond_end = prevind(line, comma_idx)
    cond_start <= cond_end || return nothing
    prefix = String(SubString(line, firstindex(line), last(idx)))
    cond = String(SubString(line, cond_start, cond_end))
    suffix = String(SubString(line, comma_idx, lastindex(line)))
    return prefix * "!(" * cond * ")" * suffix
end

function _forge_perturb_bound_in_line(line::String, check_prefix::String)::Union{Nothing, String}
    idx = findfirst(check_prefix, line)
    idx === nothing && return nothing
    tail = String(SubString(line, nextind(line, last(idx)), lastindex(line)))
    # Look for a rational numerator/integer or float literal in the condition before the message string
    q_idx = findfirst('"', tail)
    cond_part = q_idx === nothing ? tail : (q_idx > firstindex(tail) ? String(SubString(tail, firstindex(tail), prevind(tail, q_idx))) : "")
    m_flt = match(r"(-?[0-9]+\.[0-9]+)", cond_part)
    if m_flt !== nothing
        raw = String(m_flt.captures[1])
        val = tryparse(Float64, raw)
        if val !== nothing
            pert = val == 0.0 ? "1.0" : string(val > 0 ? val * 1.5 + 1.0 : val * 0.5 - 1.0)
            new_cond = replace(cond_part, raw => pert; count = 1)
            new_tail = replace(tail, cond_part => new_cond; count = 1)
            return String(SubString(line, firstindex(line), last(idx))) * new_tail
        end
    end
    m_int = match(r"\b([0-9][0-9_]*)\b", cond_part)
    if m_int !== nothing
        raw = String(m_int.captures[1])
        clean = replace(raw, "_" => "")
        val = tryparse(BigInt, clean)
        if val !== nothing
            pert = string(val + BigInt(1000))
            new_cond = replace(cond_part, raw => pert; count = 1)
            new_tail = replace(tail, cond_part => new_cond; count = 1)
            return String(SubString(line, firstindex(line), last(idx))) * new_tail
        end
    end
    return nothing
end

function _forge_synthesize_mutants(
    src_lines::Vector{String},
    scan::CertScanResult,
    target_fns::Set{String},
    max_mutants::Int,
    check_fn::Symbol,
    confirm_subprocess::Bool,
)::Vector{_ForgeMutantSpec}
    check_prefix = String(check_fn) * "("
    mutants = _ForgeMutantSpec[]
    seen_lines = Set{Tuple{Int, Symbol}}()
    counter = 0

    for pin in scan.pins
        pin.kind === :check_pin || continue
        (!isempty(target_fns) && !(pin.fn_name in target_fns)) && continue
        # Locate the actual line containing `check_prefix` near `pin.line`
        ln = 0
        for cand in pin.line:min(length(src_lines), pin.line + 4)
            if occursin(check_prefix, src_lines[cand])
                ln = cand
                break
            end
        end
        ln == 0 && continue
        raw_line = String(strip(src_lines[ln]))
        # Ensure unique match in file for surgical single-site replacement
        count(l -> strip(l) == raw_line, src_lines) == 1 || continue

        # 1. PIN_INVERT
        if length(mutants) < max_mutants && !((ln, :PIN_INVERT) in seen_lines)
            inv_line = _forge_invert_pin_in_line(raw_line, check_prefix)
            if inv_line !== nothing && inv_line != raw_line
                counter += 1
                push!(seen_lines, (ln, :PIN_INVERT))
                push!(mutants, _ForgeMutantSpec(
                    "M$(counter)_PIN_INVERT_L$(ln)",
                    :PIN_INVERT, pin.fn_name, ln, raw_line, inv_line, :inworld,
                ))
            end
        end

        # 2. RELOP_FLIP
        if length(mutants) < max_mutants && pin.relop !== :pred && !((ln, :RELOP_FLIP) in seen_lines)
            flip_line = _forge_flip_relop_in_line(raw_line, check_prefix)
            if flip_line !== nothing && flip_line != raw_line
                counter += 1
                push!(seen_lines, (ln, :RELOP_FLIP))
                push!(mutants, _ForgeMutantSpec(
                    "M$(counter)_RELOP_FLIP_L$(ln)",
                    :RELOP_FLIP, pin.fn_name, ln, raw_line, flip_line, :inworld,
                ))
            end
        end

        # 3. BOUND_PERTURB
        if length(mutants) < max_mutants && !((ln, :BOUND_PERTURB) in seen_lines)
            pert_line = _forge_perturb_bound_in_line(raw_line, check_prefix)
            if pert_line !== nothing && pert_line != raw_line
                counter += 1
                push!(seen_lines, (ln, :BOUND_PERTURB))
                push!(mutants, _ForgeMutantSpec(
                    "M$(counter)_BOUND_PERTURB_L$(ln)",
                    :BOUND_PERTURB, pin.fn_name, ln, raw_line, pert_line, :inworld,
                ))
            end
        end

        length(mutants) >= max_mutants && break
    end

    if confirm_subprocess && !isempty(mutants)
        first_m = mutants[1]
        counter += 1
        push!(mutants, _ForgeMutantSpec(
            "M$(counter)_SUBPROCESS_L$(first_m.target_line)",
            :SUBPROCESS_KILL, first_m.target_fn, first_m.target_line,
            first_m.find_str, first_m.replace_str, :subprocess,
        ))
    end
    return mutants
end

function _forge_invoke_entry(mod::Module, entry_sym::Union{Nothing, Symbol}, fallback_fn::String)::Nothing
    if entry_sym !== nothing
        f = Base.invokelatest(getfield, mod, entry_sym)
        Base.invokelatest(f)
        return nothing
    end
    if fallback_fn != "<toplevel>" && fallback_fn != "<anon>"
        fsym = Symbol(fallback_fn)
        if Base.invokelatest(isdefined, mod, fsym)
            f = Base.invokelatest(getfield, mod, fsym)
            if f isa Function && Base.invokelatest(hasmethod, f, Tuple{})
                Base.invokelatest(f)
                return nothing
            end
        end
    end
    for cand in (:main, :run_certifier, :certify_all)
        if Base.invokelatest(isdefined, mod, cand)
            f = Base.invokelatest(getfield, mod, cand)
            if f isa Function && Base.invokelatest(hasmethod, f, Tuple{})
                Base.invokelatest(f)
                return nothing
            end
        end
    end
    return nothing
end

function _forge_run_inworld_mutant(
    mut_path::String,
    spec::_ForgeMutantSpec,
    entry_sym::Union{Nothing, Symbol},
)::CertMutantOutcome
    t0 = time_ns()
    mod = Module(Symbol("PaletteForgeMut_" * spec.id))
    killed = false
    reason = "SURVIVED (no error raised)"
    try
        redirect_stdout(devnull) do
            Base.include(mod, mut_path)
            _forge_invoke_entry(mod, entry_sym, spec.target_fn)
        end
    catch err
        killed = true
        msg = sprint(showerror, err)
        reason = String(first(split(msg, '\n')))
    end
    dt_ms = (time_ns() - t0) / 1e6
    return CertMutantOutcome(spec.id, spec.fault_class, spec.target_fn, spec.target_line, killed, dt_ms, :inworld, reason)
end

function _forge_run_subprocess_mutant(
    mut_path::String,
    spec::_ForgeMutantSpec,
    entry_sym::Union{Nothing, Symbol},
)::CertMutantOutcome
    t0 = time_ns()
    call_str = if entry_sym !== nothing
        "$(String(entry_sym))()"
    elseif spec.target_fn != "<toplevel>" && spec.target_fn != "<anon>"
        "isdefined(@__MODULE__, :$(spec.target_fn)) && hasmethod($(spec.target_fn), Tuple{}) ? $(spec.target_fn)() : nothing"
    else
        "nothing"
    end
    driver = "include($(repr(mut_path))); " * call_str
    cmd = addenv(
        Cmd(`$(Base.julia_cmd()) --startup-file=no --check-bounds=yes -e $driver`; ignorestatus = true),
        "OPENBLAS_NUM_THREADS" => "1",
        "CUDA_VISIBLE_DEVICES" => "",
        "JULIA_LOAD_PATH" => "@:@v#.#:@stdlib",
    )
    err_buf = IOBuffer()
    out_buf = IOBuffer()
    proc = run(pipeline(cmd; stdout = out_buf, stderr = err_buf))
    dt_ms = (time_ns() - t0) / 1e6
    rc = proc.exitcode
    killed = (rc != 0)
    err_txt = strip(String(take!(err_buf)))
    reason = isempty(err_txt) ? "rc=$rc" : "rc=$rc | " * String(first(split(err_txt, '\n')))
    return CertMutantOutcome(spec.id, spec.fault_class, spec.target_fn, spec.target_line, killed, dt_ms, :subprocess, reason)
end

function _forge_run_baseline(base_copy::String, entry_sym::Union{Nothing, Symbol})::Nothing
    base_mod = Module(:PaletteForgeBaseline)
    redirect_stdout(devnull) do
        Base.include(base_mod, base_copy)
        _forge_invoke_entry(base_mod, entry_sym, "<toplevel>")
    end
    return nothing
end

"""
    perturb_certifier!(
        path::AbstractString;
        entry::Union{Nothing, String, Symbol} = nothing,
        target_fns::Vector{String} = String[],
        max_mutants::Int = 12,
        confirm_subprocess::Bool = false,
        check_fn::Symbol = :_check,
    ) -> CertPerturbResult

Runs automated AST-guided fault-injection mutation testing against an isolated
temporary copy of certifier `path` (the original file is never modified):
1. Discovers all `check_fn` pins via `scan_certifier`.
2. Verifies the unmodified copy passes in an isolated anonymous `Module`.
3. Synthesizes `:PIN_INVERT`, `:RELOP_FLIP`, and `:BOUND_PERTURB` mutants and
   evaluates each in an isolated anonymous `Module` using `Base.invokelatest`
   (zero Julia 1.12+ world-age warnings).
4. Optionally confirms OS-level non-zero exit status (`rc != 0`) via a clean
   `julia --check-bounds=yes` subprocess when `confirm_subprocess = true`.
"""
function perturb_certifier!(
    path::AbstractString;
    entry::Union{Nothing, String, Symbol} = nothing,
    target_fns::Vector{String} = String[],
    max_mutants::Int = 12,
    confirm_subprocess::Bool = false,
    check_fn::Symbol = :_check,
)::CertPerturbResult
    isfile(path) || throw(ArgumentError("perturb_certifier!: file not found: $path"))
    max_mutants >= 1 || throw(ArgumentError("perturb_certifier!: max_mutants must be >= 1"))
    t0 = time_ns()

    orig_src = read(path, String)
    src_sha = bytes2hex(sha256(orig_src))
    scan = scan_certifier(path; check_fn = check_fn)
    src_lines = String[String(l) for l in split(orig_src, '\n')]
    entry_sym = entry === nothing ? nothing : Symbol(entry)
    tf_set = Set{String}(target_fns)

    specs = _forge_synthesize_mutants(src_lines, scan, tf_set, max_mutants, check_fn, confirm_subprocess)

    outcomes = CertMutantOutcome[]
    tmp_dir = mktempdir(; prefix = "palette_cert_forge_")
    try
        base_copy = joinpath(tmp_dir, "baseline_" * basename(path))
        write(base_copy, orig_src)
        _forge_run_baseline(base_copy, entry_sym)

        for spec in specs
            mut_src = replace(orig_src, spec.find_str => spec.replace_str; count = 1)
            mut_src != orig_src || continue
            mut_path = joinpath(tmp_dir, spec.id * "_" * basename(path))
            write(mut_path, mut_src)
            if spec.mode === :inworld
                push!(outcomes, _forge_run_inworld_mutant(mut_path, spec, entry_sym))
            else
                push!(outcomes, _forge_run_subprocess_mutant(mut_path, spec, entry_sym))
            end
        end
    finally
        rm(tmp_dir; recursive = true, force = true)
    end

    n_tot = length(outcomes)
    n_killed = count(o -> o.killed, outcomes)
    n_surv = n_tot - n_killed
    rate = n_tot == 0 ? 1.0 : (n_killed / n_tot)
    sub_killed = any(o -> o.mode === :subprocess && o.killed, outcomes)
    dt_ms = (time_ns() - t0) / 1e6

    return CertPerturbResult(
        String(path), src_sha, scan, n_killed, n_surv, n_tot, rate,
        confirm_subprocess, sub_killed, dt_ms, outcomes,
    )
end

# ------------------------------------------------------------------------------
# Single-Source-of-Truth Certified Report Renderer & Fail-Closed Drift Gate
# ------------------------------------------------------------------------------

function _forge_receipt_sha(tokens::AbstractDict{<:AbstractString, <:AbstractString}, certifier_sha256::AbstractString)::String
    keys_sorted = sort!(String[String(k) for k in keys(tokens)])
    io = IOBuffer()
    println(io, "certifier_sha256=", certifier_sha256)
    for k in keys_sorted
        println(io, k, "=", tokens[k])
    end
    return bytes2hex(sha256(String(take!(io))))
end

const _FORGE_TOKEN_RE = r"\{\{cert:([A-Za-z0-9_\.\-]+)\}\}"

"""
    render_certified_report(
        template::AbstractString,
        tokens::AbstractDict{<:AbstractString, <:AbstractString};
        certifier_sha256::AbstractString = "",
    ) -> NamedTuple{(:rendered, :receipt_sha256, :tokens_used), Tuple{String, String, Int}}

Renders a Markdown/text report by splicing `{{cert:<key>}}` tokens strictly from
`tokens` (plus auto-populated `{{cert:meta.receipt_sha256}}`). Throws
`ArgumentError` on any unknown token so reports can never silently drift from
certifier outputs.
"""
function render_certified_report(
    template::AbstractString,
    tokens::AbstractDict{<:AbstractString, <:AbstractString};
    certifier_sha256::AbstractString = "",
)::NamedTuple{(:rendered, :receipt_sha256, :tokens_used), Tuple{String, String, Int}}
    r_sha = _forge_receipt_sha(tokens, certifier_sha256)
    lookup = Dict{String, String}(String(k) => String(v) for (k, v) in tokens)
    lookup["meta.receipt_sha256"] = first(r_sha, 16)
    if !isempty(certifier_sha256)
        lookup["meta.certifier_sha256"] = first(String(certifier_sha256), 16)
    end

    out = String(template)
    used = 0
    for m in eachmatch(_FORGE_TOKEN_RE, template)
        key = String(m.captures[1])
        haskey(lookup, key) || throw(ArgumentError("render_certified_report: unknown certified token {{cert:$key}}"))
        out = replace(out, m.match => lookup[key]; count = 1)
        used += 1
    end
    return (rendered = out, receipt_sha256 = r_sha, tokens_used = used)
end

"""
    verify_certified_report(
        template::AbstractString,
        actual_report::AbstractString,
        tokens::AbstractDict{<:AbstractString, <:AbstractString};
        certifier_sha256::AbstractString = "",
    ) -> CertReportVerifyResult

Fail-closed drift gate: re-renders `template` from `tokens` and asserts exact
byte equality against `actual_report`, catching any manual 1-ULP rounding or
transcription error with exact line-number attribution.
"""
function verify_certified_report(
    template::AbstractString,
    actual_report::AbstractString,
    tokens::AbstractDict{<:AbstractString, <:AbstractString};
    certifier_sha256::AbstractString = "",
)::CertReportVerifyResult
    res = render_certified_report(template, tokens; certifier_sha256 = certifier_sha256)
    if actual_report == res.rendered
        return CertReportVerifyResult(
            true, res.receipt_sha256, res.tokens_used, 0,
            "EXACT_MATCH (0 bytes drift, receipt=$(first(res.receipt_sha256, 12)))",
        )
    end
    exp_lines = split(res.rendered, '\n')
    act_lines = split(actual_report, '\n')
    n = min(length(exp_lines), length(act_lines))
    for i in 1:n
        if exp_lines[i] != act_lines[i]
            return CertReportVerifyResult(
                false, res.receipt_sha256, res.tokens_used, i,
                "DRIFT_DETECTED at line $i: expected $(repr(exp_lines[i])) vs actual $(repr(act_lines[i]))",
            )
        end
    end
    return CertReportVerifyResult(
        false, res.receipt_sha256, res.tokens_used, n + 1,
        "DRIFT_DETECTED: line count mismatch ($(length(exp_lines)) vs $(length(act_lines)))",
    )
end
