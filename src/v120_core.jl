# ==============================================================================
# Palette v1.2.0 Core Capabilities ("Polyglot Native Workbench")
#   1. Verified Cross-Version Revival (`export_state`, `revive_verified`)
#   2. Polyglot Co-Compiler Footers (`_polyglot_check_file` for .rs/.c/.h/.py)
#   3. Coordinator & Dogfooding Primitives:
#      - `sandbox_env` (ephemeral temp-dir Pkg env, zero repo mutation)
#      - `preflight` (1-second dispatch & concreteness sanity check)
#      - `sys_pulse` & `mem_guard` (/proc RSS/VmSwap + optional GPU VRAM)
#      - `gate_receipt` (auto-stamped live verification receipt)
#      - `lint(paths)` / `lint_summary(path_or_paths)` (stable NamedTuple)
# ==============================================================================

const _REVIVAL_SCHEMA_V1 = "palette.state.v1"
const _GPU_VRAM_HOOK = Ref{Union{Nothing, Function}}(nothing)

"""
    register_gpu_vram_hook!(fn::Union{Nothing, Function})

Register an optional GPU VRAM query hook (e.g. from an extension) returning
`(used_mib::Float64, total_mib::Float64)` or `nothing`, keeping zero GPU deps in core.
"""
function register_gpu_vram_hook!(fn::Union{Nothing, Function})
    _GPU_VRAM_HOOK[] = fn
    return nothing
end

# ------------------------------------------------------------------------------
# 1. Verified Cross-Version Revival (`export_state` & `revive_verified`)
# ------------------------------------------------------------------------------

const _REVIVAL_SCALAR_TAGS = Dict{DataType, String}(
    Int8 => "Int8", Int16 => "Int16", Int32 => "Int32", Int64 => "Int64", Int128 => "Int128",
    UInt8 => "UInt8", UInt16 => "UInt16", UInt32 => "UInt32", UInt64 => "UInt64", UInt128 => "UInt128",
    Float16 => "Float16", Float32 => "Float32", Float64 => "Float64",
    Bool => "Bool", Char => "Char", Symbol => "Symbol", String => "String", Nothing => "Nothing",
)

const _REVIVAL_TAG_TO_TYPE = Dict{String, DataType}(
    "Int8" => Int8, "Int16" => Int16, "Int32" => Int32, "Int64" => Int64, "Int128" => Int128,
    "UInt8" => UInt8, "UInt16" => UInt16, "UInt32" => UInt32, "UInt64" => UInt64, "UInt128" => UInt128,
    "Float16" => Float16, "Float32" => Float32, "Float64" => Float64,
    "Bool" => Bool, "Char" => Char, "Symbol" => Symbol, "String" => String, "Nothing" => Nothing,
)

function _encode_float_val(x::AbstractFloat)
    isnan(x) && return "NaN"
    isinf(x) && return signbit(x) ? "-Inf" : "Inf"
    return Float64(x)
end

function _decode_float_val(::Type{T}, v) where {T <: AbstractFloat}
    if v isa AbstractString
        v == "NaN" && return T(NaN)
        v == "Inf" && return T(Inf)
        v == "-Inf" && return T(-Inf)
        return parse(T, v)
    end
    return T(v)
end

function _encode_state_value(val, depth::Int = 0)::Dict{String, Any}
    depth > 32 && throw(ArgumentError("export_state: maximum nesting depth (32) exceeded"))
    if val === nothing
        return Dict{String, Any}("kind" => "scalar", "type" => "Nothing", "value" => nothing)
    elseif val isa Bool
        return Dict{String, Any}("kind" => "scalar", "type" => "Bool", "value" => val)
    elseif val isa Integer
        tname = get(_REVIVAL_SCALAR_TAGS, typeof(val), "BigInt")
        encoded = (tname == "Int128" || tname == "UInt128" || tname == "BigInt" || tname == "UInt64") ? string(val) : Int64(val)
        return Dict{String, Any}("kind" => "scalar", "type" => tname, "value" => encoded)
    elseif val isa AbstractFloat
        tname = get(_REVIVAL_SCALAR_TAGS, typeof(val), "Float64")
        return Dict{String, Any}("kind" => "scalar", "type" => tname, "value" => _encode_float_val(val))
    elseif val isa Char
        return Dict{String, Any}("kind" => "scalar", "type" => "Char", "value" => string(val))
    elseif val isa Symbol
        return Dict{String, Any}("kind" => "scalar", "type" => "Symbol", "value" => String(val))
    elseif val isa AbstractString
        return Dict{String, Any}("kind" => "scalar", "type" => "String", "value" => String(val))
    elseif val isa Rational
        return Dict{String, Any}(
            "kind" => "rational",
            "num" => _encode_state_value(numerator(val), depth + 1),
            "den" => _encode_state_value(denominator(val), depth + 1),
        )
    elseif val isa Complex
        return Dict{String, Any}(
            "kind" => "complex",
            "re" => _encode_state_value(real(val), depth + 1),
            "im" => _encode_state_value(imag(val), depth + 1),
        )
    elseif val isa AbstractArray
        el = eltype(val)
        el_tag = get(_REVIVAL_SCALAR_TAGS, el, "Any")
        flat = Any[_encode_state_value(x, depth + 1) for x in vec(val)]
        return Dict{String, Any}(
            "kind" => "array",
            "eltype" => el_tag,
            "shape" => Int[s for s in size(val)],
            "values" => flat,
        )
    elseif val isa AbstractDict
        kt = get(_REVIVAL_SCALAR_TAGS, keytype(val), "Any")
        vt = get(_REVIVAL_SCALAR_TAGS, valtype(val), "Any")
        ks = collect(keys(val))
        sort!(ks; by = x -> string(x))
        entries = Any[
            Dict{String, Any}(
                "k" => _encode_state_value(k, depth + 1),
                "v" => _encode_state_value(val[k], depth + 1),
            ) for k in ks
        ]
        return Dict{String, Any}(
            "kind" => "dict",
            "keytype" => kt,
            "valtype" => vt,
            "entries" => entries,
        )
    elseif val isa NamedTuple
        fnames = String[String(k) for k in keys(val)]
        fvals = Any[_encode_state_value(getfield(val, k), depth + 1) for k in keys(val)]
        return Dict{String, Any}("kind" => "namedtuple", "names" => fnames, "values" => fvals)
    elseif val isa Tuple
        return Dict{String, Any}(
            "kind" => "tuple",
            "values" => Any[_encode_state_value(x, depth + 1) for x in val],
        )
    elseif isstructtype(typeof(val)) && !(val isa Module) && !(val isa Function) && !(val isa Type)
        T = typeof(val)
        fnames = String[String(fn) for fn in fieldnames(T)]
        fvals = Any[_encode_state_value(getfield(val, fn), depth + 1) for fn in fieldnames(T)]
        return Dict{String, Any}(
            "kind" => "struct",
            "type_name" => String(nameof(T)),
            "fields" => fnames,
            "values" => fvals,
        )
    end
    throw(ArgumentError("export_state: unsupported binding type $(typeof(val))"))
end

function _decode_dict_entries(::Type{KT}, ::Type{VT}, entries::Vector{Any}, target_mod::Module, depth::Int) where {KT, VT}
    d = Dict{KT, VT}()
    for entry in entries
        dk = _decode_state_value(entry["k"], target_mod, depth)
        dv = _decode_state_value(entry["v"], target_mod, depth)
        d[dk] = dv
    end
    return d
end

function _decode_state_value(obj::Dict{String, Any}, target_mod::Module, depth::Int = 0)
    depth > 32 && throw(ArgumentError("revive_verified: maximum nesting depth (32) exceeded"))
    kind = String(get(obj, "kind", ""))
    if kind == "scalar"
        tname = String(get(obj, "type", ""))
        v = obj["value"]
        tname == "Nothing" && return nothing
        tname == "Bool" && return Bool(v)
        tname == "String" && return String(v)
        tname == "Symbol" && return Symbol(String(v))
        tname == "Char" && return first(String(v))
        tname == "BigInt" && return parse(BigInt, string(v))
        T = get(_REVIVAL_TAG_TO_TYPE, tname, nothing)
        T === nothing && throw(ArgumentError("unknown scalar type tag '$tname'"))
        if T <: AbstractFloat
            return _decode_float_val(T, v)
        elseif T <: Integer
            return v isa AbstractString ? parse(T, v) : T(v)
        end
        throw(ArgumentError("cannot decode scalar type '$tname'"))
    elseif kind == "rational"
        return _decode_state_value(obj["num"], target_mod, depth + 1) // _decode_state_value(obj["den"], target_mod, depth + 1)
    elseif kind == "complex"
        return complex(
            _decode_state_value(obj["re"], target_mod, depth + 1),
            _decode_state_value(obj["im"], target_mod, depth + 1),
        )
    elseif kind == "array"
        el_tag = String(get(obj, "eltype", "Any"))
        ElT = el_tag == "Any" ? Any : get(_REVIVAL_TAG_TO_TYPE, el_tag, Any)
        shape = Tuple(Int(s) for s in obj["shape"])
        raw_vals = obj["values"]
        decoded = ElT[_decode_state_value(x, target_mod, depth + 1) for x in raw_vals]
        return reshape(decoded, shape)
    elseif kind == "dict"
        kt = String(get(obj, "keytype", "Any"))
        vt = String(get(obj, "valtype", "Any"))
        KT = kt == "Any" ? Any : get(_REVIVAL_TAG_TO_TYPE, kt, Any)
        VT = vt == "Any" ? Any : get(_REVIVAL_TAG_TO_TYPE, vt, Any)
        return _decode_dict_entries(KT, VT, obj["entries"], target_mod, depth + 1)
    elseif kind == "namedtuple"
        ks = Tuple(Symbol(String(s)) for s in obj["names"])
        vs = Tuple(_decode_state_value(x, target_mod, depth + 1) for x in obj["values"])
        return NamedTuple{ks}(vs)
    elseif kind == "tuple"
        return Tuple(_decode_state_value(x, target_mod, depth + 1) for x in obj["values"])
    elseif kind == "struct"
        tname = Symbol(String(obj["type_name"]))
        Base.invokelatest(isdefined, target_mod, tname) || throw(ArgumentError("struct type '$tname' not defined in target module"))
        T = Base.invokelatest(getfield, target_mod, tname)
        (T isa DataType && isstructtype(T)) || throw(ArgumentError("'$tname' in target module is not a concrete struct type"))
        vals = Any[_decode_state_value(x, target_mod, depth + 1) for x in obj["values"]]
        return Base.invokelatest(T, vals...)
    end
    throw(ArgumentError("unknown encoded value kind '$kind'"))
end

function _binding_digest(name::AbstractString, encoded::AbstractDict)::String
    payload = JSON.json(Dict{String, Any}("name" => String(name), "payload" => encoded))
    return bytes2hex(sha256(payload))
end

"""
    export_state(path=nothing; mod=get_kernel_state().eval_module, names=nothing)

Export user bindings from `mod` into a versioned structural JSON bundle
(`palette.state.v1`) with per-binding SHA-256 verification digests so workspaces
can migrate cleanly across Julia minor/patch versions. If `path` is provided,
writes atomically to `path`.
"""
function export_state(
    path::Union{Nothing, AbstractString} = nothing;
    mod::Module = get_kernel_state().eval_module,
    names::Union{Nothing, AbstractVector{Symbol}} = nothing,
)
    cand_names = if names !== nothing
        collect(Symbol, names)
    else
        Symbol[
            s for s in Base.names(mod; all = true, imported = false)
            if !(s in KERNEL_BINDINGS) && !startswith(String(s), "#") && isdefined(mod, s)
        ]
    end
    sort!(cand_names; by = String)

    bindings = Dict{String, Any}[]
    skipped = Pair{Symbol, String}[]
    for sym in cand_names
        if !isdefined(mod, sym)
            push!(skipped, sym => "undefined")
            continue
        end
        val = getfield(mod, sym)
        if val isa Module || val isa Function || val isa Type
            push!(skipped, sym => "non-data ($(typeof(val)))")
            continue
        end
        encoded = try
            _encode_state_value(val)
        catch err
            (err isa InterruptException || err isa OutOfMemoryError) && rethrow()
            push!(skipped, sym => sprint(showerror, err))
            continue
        end
        nm_str = String(sym)
        push!(bindings, Dict{String, Any}(
            "name" => nm_str,
            "digest" => _binding_digest(nm_str, encoded),
            "payload" => encoded,
        ))
    end

    bundle = Dict{String, Any}(
        "schema" => _REVIVAL_SCHEMA_V1,
        "julia_version" => string(VERSION),
        "exported_at_utc" => Dates.format(now(UTC), dateformat"yyyy-mm-ddTHH:MM:SSZ"),
        "bindings" => bindings,
    )
    if path !== nothing
        ap = abspath(expanduser(String(path)))
        _atomic_write_text(ap, JSON.json(bundle))
    end
    return (
        ok = true,
        schema = _REVIVAL_SCHEMA_V1,
        julia_version = string(VERSION),
        exported = Symbol[Symbol(b["name"]) for b in bindings],
        skipped = skipped,
        path = path === nothing ? nothing : abspath(expanduser(String(path))),
        bundle = bundle,
    )
end

"""
    revive_verified(bundle_or_path; mod=get_kernel_state().eval_module, overwrite=true, verify_digests=true)

Restore bindings exported by `export_state` into `mod`, verifying each binding's
SHA-256 digest before assignment. Returns exact `restored`, `skipped`, `failed`,
and `digest_mismatch` vectors without ever silently restoring tampered data.
"""
function revive_verified(
    bundle_or_path::Union{AbstractString, AbstractDict};
    mod::Module = get_kernel_state().eval_module,
    overwrite::Bool = true,
    verify_digests::Bool = true,
)
    bundle = if bundle_or_path isa AbstractString
        ap = abspath(expanduser(String(bundle_or_path)))
        isfile(ap) || throw(ArgumentError("revive_verified: file not found: $ap"))
        JSON.parse(read(ap, String); dicttype = Dict{String, Any})
    else
        bundle_or_path
    end

    schema = String(get(bundle, "schema", ""))
    schema == _REVIVAL_SCHEMA_V1 || throw(ArgumentError("revive_verified: unsupported schema '$schema' (expected '$_REVIVAL_SCHEMA_V1')"))
    src_ver = String(get(bundle, "julia_version", "unknown"))
    raw_bindings = get(bundle, "bindings", Any[])

    restored = Symbol[]
    skipped = Symbol[]
    failed = Pair{Symbol, String}[]
    digest_mismatch = Symbol[]

    for entry in raw_bindings
        nm_str = String(get(entry, "name", ""))
        isempty(nm_str) && continue
        sym = Symbol(nm_str)
        if !overwrite && isdefined(mod, sym)
            push!(skipped, sym)
            continue
        end
        payload = get(entry, "payload", nothing)
        if !(payload isa AbstractDict)
            push!(failed, sym => "missing payload object")
            continue
        end
        if verify_digests
            expected = String(get(entry, "digest", ""))
            actual = _binding_digest(nm_str, payload)
            if expected != actual
                push!(digest_mismatch, sym)
                continue
            end
        end
        val = try
            _decode_state_value(payload, mod)
        catch err
            (err isa InterruptException || err isa OutOfMemoryError) && rethrow()
            push!(failed, sym => sprint(showerror, err))
            continue
        end
        try
            Core.eval(mod, Expr(:global, Expr(:(=), sym, QuoteNode(val)))) # neurallsp: allow(NLSP-S0023) reason="Restores verified structural state binding into workspace module"
            push!(restored, sym)
        catch err
            (err isa InterruptException || err isa OutOfMemoryError) && rethrow()
            push!(failed, sym => sprint(showerror, err))
        end
    end

    ok = isempty(failed) && isempty(digest_mismatch)
    return (
        ok = ok,
        schema = schema,
        source_version = src_ver,
        target_version = string(VERSION),
        restored = restored,
        skipped = skipped,
        failed = failed,
        digest_mismatch = digest_mismatch,
    )
end

# ------------------------------------------------------------------------------
# 2. Polyglot Co-Compiler Footers (`.rs`, `.c`/`.h`, `.py` — <= 5s, fail-safe)
# ------------------------------------------------------------------------------

function _find_cargo_root(path::AbstractString)::Union{Nothing, String}
    dir = dirname(abspath(String(path)))
    for _ in 1:16
        isfile(joinpath(dir, "Cargo.toml")) && return dir
        parent = dirname(dir)
        parent == dir && break
        dir = parent
    end
    return nothing
end

function _run_bounded_check(cmd::Cmd; timeout_s::Float64 = 5.0)
    t0 = time_ns()
    out_buf = IOBuffer()
    err_buf = IOBuffer()
    proc = try
        run(pipeline(ignorestatus(cmd); stdout = out_buf, stderr = err_buf); wait = false)
    catch err
        (err isa InterruptException || err isa OutOfMemoryError) && rethrow()
        return (ok = false, exit_code = -1, timed_out = false, output = sprint(showerror, err), elapsed_ms = round((time_ns() - t0) / 1.0e6; digits = 2))
    end
    deadline = time() + timeout_s
    while process_running(proc) && time() < deadline
        sleep(0.02)
    end
    timed_out = false
    if process_running(proc)
        timed_out = true
        try
            kill(proc)
        catch err
            err isa InterruptException && rethrow()
        end
    end
    wait(proc)
    elapsed_ms = round((time_ns() - t0) / 1.0e6; digits = 2)
    out_str = String(take!(out_buf))
    err_str = String(take!(err_buf))
    combined = strip(out_str * "\n" * err_str)
    ec = timed_out ? -1 : proc.exitcode
    return (ok = (!timed_out && ec == 0), exit_code = ec, timed_out = timed_out, stdout = out_str, stderr = err_str, output = combined, elapsed_ms = elapsed_ms)
end

function _polyglot_check_file(ap::AbstractString; timeout_s::Float64 = 5.0)
    lp = lowercase(String(ap))
    if endswith(lp, ".rs")
        cargo_root = _find_cargo_root(ap)
        if cargo_root !== nothing && Sys.which("cargo") !== nothing
            cmd = Cmd(`cargo check --message-format=short`; dir = cargo_root)
            res = _run_bounded_check(cmd; timeout_s = timeout_s)
            first_ln = isempty(res.output) ? "" : first(split(res.output, '\n'))
            summ = res.ok ? "[cargo] $(basename(ap)): ok ($(res.elapsed_ms) ms)" :
                (res.timed_out ? "[cargo] $(basename(ap)): timeout ($(res.elapsed_ms) ms)" :
                 "[cargo] $(basename(ap)): fail — $(first(first_ln, 120)) ($(res.elapsed_ms) ms)")
            return (tool = :cargo, skipped = false, ok = res.ok, timed_out = res.timed_out, summary = summ, output = res.output, elapsed_ms = res.elapsed_ms)
        elseif Sys.which("rustc") !== nothing
            res = mktempdir() do d
                out_rmeta = joinpath(d, "check.rmeta")
                _run_bounded_check(`rustc --crate-type lib --emit=metadata -o $out_rmeta $ap`; timeout_s = timeout_s)
            end
            first_ln = isempty(res.output) ? "" : first(split(res.output, '\n'))
            summ = res.ok ? "[rustc] $(basename(ap)): ok ($(res.elapsed_ms) ms)" :
                (res.timed_out ? "[rustc] $(basename(ap)): timeout ($(res.elapsed_ms) ms)" :
                 "[rustc] $(basename(ap)): fail — $(first(first_ln, 120)) ($(res.elapsed_ms) ms)")
            return (tool = :rustc, skipped = false, ok = res.ok, timed_out = res.timed_out, summary = summ, output = res.output, elapsed_ms = res.elapsed_ms)
        end
    elseif endswith(lp, ".c") || endswith(lp, ".h")
        cc_bin = Sys.which("cc")
        if cc_bin !== nothing
            cmd = endswith(lp, ".h") ? `$cc_bin -x c -fsyntax-only -Wall $ap` : `$cc_bin -fsyntax-only -Wall $ap`
            res = _run_bounded_check(cmd; timeout_s = timeout_s)
            first_ln = isempty(res.output) ? "" : first(split(res.output, '\n'))
            summ = res.ok ? "[cc] $(basename(ap)): ok ($(res.elapsed_ms) ms)" :
                (res.timed_out ? "[cc] $(basename(ap)): timeout ($(res.elapsed_ms) ms)" :
                 "[cc] $(basename(ap)): fail — $(first(first_ln, 120)) ($(res.elapsed_ms) ms)")
            return (tool = :cc, skipped = false, ok = res.ok, timed_out = res.timed_out, summary = summ, output = res.output, elapsed_ms = res.elapsed_ms)
        end
    elseif endswith(lp, ".py")
        ruff_bin = Sys.which("ruff")
        if ruff_bin !== nothing
            res = _run_bounded_check(`$ruff_bin check --output-format=concise $ap`; timeout_s = timeout_s)
            first_ln = isempty(res.output) ? "" : first(split(res.output, '\n'))
            summ = res.ok ? "[ruff] $(basename(ap)): ok ($(res.elapsed_ms) ms)" :
                (res.timed_out ? "[ruff] $(basename(ap)): timeout ($(res.elapsed_ms) ms)" :
                 "[ruff] $(basename(ap)): fail — $(first(first_ln, 120)) ($(res.elapsed_ms) ms)")
            return (tool = :ruff, skipped = false, ok = res.ok, timed_out = res.timed_out, summary = summ, output = res.output, elapsed_ms = res.elapsed_ms)
        elseif Sys.which("python3") !== nothing
            res = _run_bounded_check(`python3 -m py_compile $ap`; timeout_s = timeout_s)
            first_ln = isempty(res.output) ? "" : first(split(res.output, '\n'))
            summ = res.ok ? "[py] $(basename(ap)): ok ($(res.elapsed_ms) ms)" :
                (res.timed_out ? "[py] $(basename(ap)): timeout ($(res.elapsed_ms) ms)" :
                 "[py] $(basename(ap)): fail — $(first(first_ln, 120)) ($(res.elapsed_ms) ms)")
            return (tool = :py_compile, skipped = false, ok = res.ok, timed_out = res.timed_out, summary = summ, output = res.output, elapsed_ms = res.elapsed_ms)
        end
    end
    return (tool = :none, skipped = true, ok = true, timed_out = false, summary = "", output = "", elapsed_ms = 0.0)
end

# ------------------------------------------------------------------------------
# 3. Coordinator & Dogfooding Primitives
# ------------------------------------------------------------------------------

const _TOML_NAME_RX = r"(?m)^\s*name\s*=\s*\"([^\"]+)\""
const _TOML_UUID_RX = r"(?m)^\s*uuid\s*=\s*\"([^\"]+)\""

"""
    sandbox_env(paths...; code=nothing, fn=nothing, timeout_s=120.0)

Create an ephemeral temp-dir `Pkg` environment pointing at local package/worktree
`paths` via `[deps]` + `[sources]` without mutating any repo's `Project.toml` or
`Manifest.toml`. Supply either `fn(env_dir)` (runs in-process, restoring the prior
active project in `finally`) or `code::AbstractString` (runs an isolated Julia
subprocess against the temp env).
"""
function sandbox_env(
    paths::AbstractString...;
    code::Union{Nothing, AbstractString} = nothing,
    fn::Union{Nothing, Function} = nothing,
    timeout_s::Real = 120.0,
)
    (code === nothing && fn === nothing) && throw(ArgumentError("sandbox_env requires either `code=...` or `fn=...`"))
    (code !== nothing && fn !== nothing) && throw(ArgumentError("sandbox_env accepts `code` or `fn`, not both"))

    dep_lines = String[]
    src_lines = String[]
    pkg_names = String[]
    for p in paths
        ap = abspath(expanduser(String(p)))
        pt = joinpath(ap, "Project.toml")
        isfile(pt) || throw(ArgumentError("sandbox_env: Project.toml not found in $ap"))
        txt = read(pt, String)
        mn = match(_TOML_NAME_RX, txt)
        mu = match(_TOML_UUID_RX, txt)
        (mn === nothing || mu === nothing) && throw(ArgumentError("sandbox_env: missing name/uuid in $pt"))
        nm = String(mn.captures[1])
        uu = String(mu.captures[1])
        push!(pkg_names, nm)
        push!(dep_lines, "$(nm) = \"$(uu)\"")
        escaped_ap = replace(ap, "\\" => "\\\\")
        push!(src_lines, "$(nm) = {path = \"$(escaped_ap)\"}")
    end

    toml_str = string(
        "[deps]\n",
        join(dep_lines, "\n"),
        "\n\n[sources]\n",
        join(src_lines, "\n"),
        "\n",
    )

    return mktempdir() do tmp_dir
        write(joinpath(tmp_dir, "Project.toml"), toml_str)
        if fn !== nothing
            prev_proj = Base.active_project()
            try
                Pkg.activate(tmp_dir; io = devnull)
                Pkg.resolve(; io = devnull)
                val = fn(tmp_dir)
                return (ok = true, packages = pkg_names, value = val)
            finally
                if prev_proj !== nothing
                    Pkg.activate(prev_proj; io = devnull)
                end
            end
        else
            julia_bin = joinpath(Sys.BINDIR, "julia")
            bootstrap = "using Pkg; Pkg.resolve(; io=devnull); " * String(code)
            cmd = `$julia_bin --project=$tmp_dir --startup-file=no -e $bootstrap`
            res = _run_bounded_check(cmd; timeout_s = Float64(timeout_s))
            return (
                ok = res.ok,
                exit_code = res.exit_code,
                timed_out = res.timed_out,
                packages = pkg_names,
                stdout = res.stdout,
                stderr = res.stderr,
                output = res.output,
                elapsed_ms = res.elapsed_ms,
            )
        end
    end
end

"""
    preflight(f::Function, argtypes::Type{<:Tuple})
    preflight(f::Function, args...)

1-second dispatch & concreteness preflight check (`hasmethod` + `which` + `code_typed`).
Catches `MethodError` on `SubArray` views or abstract return types in milliseconds
before launching long runs.
"""
function preflight(f::Function, argtypes::Type{<:Tuple})
    has_m = hasmethod(f, argtypes)
    if !has_m
        return (
            ok = false,
            has_method = false,
            method = "",
            file = "",
            line = 0,
            return_type = Union{},
            is_concrete = false,
            has_any = false,
            has_union = false,
        )
    end
    m = which(f, argtypes)
    ct = try
        Base.code_typed(f, argtypes)
    catch err
        (err isa InterruptException || err isa OutOfMemoryError) && rethrow()
        Any[]
    end
    rt = isempty(ct) ? Any : ct[1][2]
    is_conc = isconcretetype(rt) || rt === Nothing || rt === Union{}
    has_any = (rt === Any)
    has_union = (rt isa Union)
    return (
        ok = true,
        has_method = true,
        method = string(m),
        file = String(m.file),
        line = Int(m.line),
        return_type = rt,
        is_concrete = is_conc,
        has_any = has_any,
        has_union = has_union,
    )
end

preflight(f::Function, args...) = preflight(f, Tuple{map(typeof, args)...})

function _read_proc_mem_kib()
    rss_kib = 0.0
    hwm_kib = 0.0
    swap_kib = 0.0
    if isfile("/proc/self/status")
        for ln in eachline("/proc/self/status")
            if startswith(ln, "VmRSS:")
                toks = split(ln)
                length(toks) >= 2 && (rss_kib = something(tryparse(Float64, toks[2]), 0.0))
            elseif startswith(ln, "VmHWM:")
                toks = split(ln)
                length(toks) >= 2 && (hwm_kib = something(tryparse(Float64, toks[2]), 0.0))
            elseif startswith(ln, "VmSwap:")
                toks = split(ln)
                length(toks) >= 2 && (swap_kib = something(tryparse(Float64, toks[2]), 0.0))
            end
        end
    end
    phys_swap_kib = 0.0
    if isfile("/proc/swaps")
        for (idx, ln) in enumerate(eachline("/proc/swaps"))
            idx == 1 && continue
            toks = split(ln)
            length(toks) >= 4 || continue
            startswith(toks[1], "/dev/zram") && continue
            phys_swap_kib += something(tryparse(Float64, toks[4]), 0.0)
        end
    end
    return (
        rss_mib = round(rss_kib / 1024.0; digits = 2),
        hwm_mib = round(hwm_kib / 1024.0; digits = 2),
        swap_mib = round(swap_kib / 1024.0; digits = 2),
        physical_swap_mib = round(phys_swap_kib / 1024.0; digits = 2),
    )
end

function _query_gpu_vram_mib(; probe_nvidia_smi::Bool = true)
    hook = _GPU_VRAM_HOOK[]
    if hook !== nothing
        res = try
            Base.invokelatest(hook)
        catch err
            (err isa InterruptException || err isa OutOfMemoryError) && rethrow()
            nothing
        end
        res !== nothing && return res
    end
    if probe_nvidia_smi && Sys.which("nvidia-smi") !== nothing
        res = _run_bounded_check(`nvidia-smi --query-gpu=memory.used,memory.total --format=csv,noheader,nounits`; timeout_s = 1.5)
        if res.ok && !isempty(res.output)
            first_ln = first(split(res.output, '\n'))
            parts = strip.(split(first_ln, ','))
            if length(parts) >= 2
                u = tryparse(Float64, parts[1])
                t = tryparse(Float64, parts[2])
                if u !== nothing && t !== nothing
                    return (used_mib = u, total_mib = t)
                end
            end
        end
    end
    return nothing
end

"""
    sys_pulse(; query_gpu=false)

Pure-Julia `/proc/self/status` + `/proc/swaps` memory pulse (`rss_mib`, `hwm_mib`,
`swap_mib`, `physical_swap_mib`) plus optional lightweight GPU VRAM query
(via registered extension hook or `nvidia-smi` when `query_gpu=true`). Zero GPU deps.
"""
function sys_pulse(; query_gpu::Bool = false)
    m = _read_proc_mem_kib()
    gpu = query_gpu ? _query_gpu_vram_mib() : nothing
    return (
        rss_mib = m.rss_mib,
        hwm_mib = m.hwm_mib,
        swap_mib = m.swap_mib,
        physical_swap_mib = m.physical_swap_mib,
        vram_used_mib = gpu === nothing ? nothing : gpu.used_mib,
        vram_total_mib = gpu === nothing ? nothing : gpu.total_mib,
        julia_version = string(VERSION),
    )
end

"""
    mem_guard(; max_rss_gib=14.0, max_vram_gib=6.5, require_zero_swap=false, query_gpu=false, throw_on_fail=false)

Enforce host RSS, physical/process swap, and optional GPU VRAM ceilings.
Returns `(ok::Bool, violations::Vector{String}, pulse::NamedTuple)`.
"""
function mem_guard(;
    max_rss_gib::Real = 14.0,
    max_vram_gib::Real = 6.5,
    require_zero_swap::Bool = false,
    query_gpu::Bool = false,
    throw_on_fail::Bool = false,
)
    p = sys_pulse(; query_gpu = query_gpu)
    violations = String[]
    max_rss_mib = Float64(max_rss_gib) * 1024.0
    max_vram_mib = Float64(max_vram_gib) * 1024.0
    if p.rss_mib > max_rss_mib
        push!(violations, "RSS $(p.rss_mib) MiB exceeds max_rss_gib=$(max_rss_gib) ($(max_rss_mib) MiB)")
    end
    if require_zero_swap && p.physical_swap_mib > 0.0
        push!(violations, "physical_swap_mib=$(p.physical_swap_mib) MiB > 0")
    end
    if p.vram_used_mib !== nothing && p.vram_used_mib > max_vram_mib
        push!(violations, "VRAM $(p.vram_used_mib) MiB exceeds max_vram_gib=$(max_vram_gib) ($(max_vram_mib) MiB)")
    end
    ok = isempty(violations)
    if !ok && throw_on_fail
        throw(ErrorException("mem_guard failed: " * join(violations, "; ")))
    end
    return (ok = ok, violations = violations, pulse = p)
end

function _git_meta(root::AbstractString)
    ar = abspath(expanduser(String(root)))
    if !isdir(ar) || Sys.which("git") === nothing
        return (head = "", branch = "", dirty = false)
    end
    h = _run_bounded_check(`git -C $ar rev-parse --short HEAD`; timeout_s = 2.0)
    b = _run_bounded_check(`git -C $ar rev-parse --abbrev-ref HEAD`; timeout_s = 2.0)
    s = _run_bounded_check(`git -C $ar status --porcelain`; timeout_s = 2.0)
    return (
        head = h.ok ? strip(h.output) : "",
        branch = b.ok ? strip(b.output) : "",
        dirty = s.ok ? !isempty(strip(s.output)) : false,
    )
end

"""
    gate_receipt(; tests=nothing, lint=nothing, paths=String[], root=default_codegraph_root())

Auto-stamped verification receipt carrying live `VERSION`, `git` HEAD/branch/dirty,
`rss_mib`, `hwm_mib`, `swap_mib`, `tests`, `lint`, and per-file SHA-256 digests.
"""
function gate_receipt(;
    tests = nothing,
    lint = nothing,
    paths::AbstractVector{<:AbstractString} = String[],
    root::AbstractString = default_codegraph_root(),
)
    p = sys_pulse(; query_gpu = false)
    gm = _git_meta(root)
    shas = Dict{String, String}()
    for raw_p in paths
        ap = abspath(expanduser(String(raw_p)))
        if isfile(ap)
            shas[String(raw_p)] = bytes2hex(sha256(read(ap)))
        end
    end
    return (
        julia_version = string(VERSION),
        timestamp_utc = Dates.format(now(UTC), dateformat"yyyy-mm-ddTHH:MM:SSZ"),
        git_head = gm.head,
        git_branch = gm.branch,
        git_dirty = gm.dirty,
        rss_mib = p.rss_mib,
        hwm_mib = p.hwm_mib,
        swap_mib = p.swap_mib,
        physical_swap_mib = p.physical_swap_mib,
        tests = tests,
        lint = lint,
        file_sha256 = shas,
    )
end

"""
    lint(paths::AbstractVector{<:AbstractString}) -> NamedTuple
    Api.lint(paths::AbstractVector{<:AbstractString}) -> NamedTuple

Run `NeuralLSP` over a list of files or directories via the isolated loader,
returning a uniform NamedTuple `(ok, errors, warnings, hints, items)`.
"""
function lint(paths::AbstractVector{<:AbstractString})
    isempty(paths) && throw(ArgumentError("lint paths must not be empty"))
    _try_load_neurallsp_isolated!() || return (ok = false, errors = 0, warnings = 0, hints = 0, items = Any[], note = _NEURALLSP_MISSING_MSG)
    items = Any[]
    for raw_p in paths
        p = abspath(expanduser(String(raw_p)))
        if isdir(p)
            res = lint_project(p)
            if res isa NamedTuple && hasproperty(res, :report)
                append!(items, res.report.diagnostics)
            end
        elseif isfile(p)
            diags = lint_file(p)
            diags isa AbstractVector && append!(items, diags)
        else
            throw(ArgumentError("lint: path not found: $p"))
        end
    end
    e = count(d -> getproperty(d, :severity) === :error, items)
    w = count(d -> getproperty(d, :severity) === :warning, items)
    h = count(d -> getproperty(d, :severity) === :hint, items)
    return (ok = (e == 0 && w == 0), errors = e, warnings = w, hints = h, items = items)
end
