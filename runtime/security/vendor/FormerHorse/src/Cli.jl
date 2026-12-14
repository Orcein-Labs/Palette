"""
    Cli

Spec-driven command-line parsing for scripts. Declare the interface once
with [`spec`](@ref), [`add_flag!`](@ref), [`add_option!`](@ref), and
[`add_positional!`](@ref); [`parse_args`](@ref) then either returns a typed
[`CliResult`](@ref) or fails loudly.

Fail-closed contract:
- Unknown flags/options, missing values, missing required options or
  positionals, and unexpected extra positionals all throw [`CliError`](@ref)
  carrying a message plus the full usage text. Nothing is guessed: long
  names must match exactly (no abbreviation), and a value-taking option
  consumes the next token verbatim even if it starts with `-`.
- `-h`/`--help` is built in (`h` and `help` are reserved at spec-build
  time). `parse_args` throws [`CliHelp`](@ref) carrying the usage text;
  the caller prints it and exits 0. Help is honored in argument order, so
  an error earlier in the line still wins.
- Spec mistakes (duplicate names/shorts, required option with a default,
  required positional after an optional one) throw `ArgumentError` when the
  spec is built, not at parse time.
- Repeated options: last value wins. Repeated flags are idempotent.
- A lone `-` is a positional; `--` ends option parsing.

Typical script shape:

```julia
s = Cli.spec(prog="tool.jl", description="Does a thing.")
Cli.add_flag!(s, "verbose"; short='v', help="Chatty output")
Cli.add_option!(s, "output"; short='o', required=true, metavar="FILE")
Cli.add_positional!(s, "input"; help="Input file")

r = try
    Cli.parse_args(s, ARGS)
catch e
    e isa Cli.CliHelp && (println(e.usage); exit(0))
    e isa Cli.CliError && Cli.exit_with(2, sprint(showerror, e))
    rethrow()
end
```
"""
module Cli

export CliSpec, CliResult, CliError, CliHelp,
       spec, add_flag!, add_option!, add_positional!,
       parse_args, usage, has_flag, opt, positional, exit_with

"""
    CliError

A command-line parse failure. `msg` says what went wrong; `usage` carries
the full generated usage text so the caller can print both and exit nonzero.
"""
struct CliError <: Exception
    msg::String
    usage::String
end

Base.showerror(io::IO, e::CliError) = print(io, e.msg, "\n\n", e.usage)

"""
    CliHelp

Thrown by `parse_args` when `-h`/`--help` is present. `usage` carries the
generated help text; the caller prints it and exits 0. This is control flow,
not an error.
"""
struct CliHelp <: Exception
    usage::String
end

Base.showerror(io::IO, e::CliHelp) = print(io, e.usage)

struct FlagSpec
    name::String
    short::Union{Char,Nothing}
    help::String
end

struct OptionSpec
    name::String
    short::Union{Char,Nothing}
    default::Union{String,Nothing}
    required::Bool
    help::String
    metavar::String
end

struct PositionalSpec
    name::String
    required::Bool
    help::String
end

"""
    CliSpec

Mutable builder for a command-line interface. Build with [`spec`](@ref),
then `add_flag!`/`add_option!`/`add_positional!`. Do not mutate a spec
while parsing with it.
"""
mutable struct CliSpec
    prog::String
    description::String
    flags::Vector{FlagSpec}
    options::Vector{OptionSpec}
    positionals::Vector{PositionalSpec}
end

"""
    CliResult

Successful parse. `flags` holds the long names of flags present, `options`
maps long names to values (spec defaults already applied), and
`positionals` holds positional values in declaration order. The
`*_names` fields snapshot the spec's declared names so accessors can reject
typos loudly.
"""
struct CliResult
    flags::Set{String}
    options::Dict{String,String}
    positionals::Vector{String}
    flag_names::Set{String}
    option_names::Set{String}
    positional_names::Vector{String}
end

const _NAME_RE = r"^[A-Za-z][A-Za-z0-9_-]*$"

function _check_name(name::AbstractString)
    n = String(name)
    occursin(_NAME_RE, n) ||
        throw(ArgumentError("invalid name $(repr(n)); names must match $(_NAME_RE.pattern)"))
    n == "help" && throw(ArgumentError("\"help\" is reserved for the built-in -h/--help"))
    return n
end

function _check_short(short::Union{Char,Nothing})
    short === nothing && return nothing
    short == 'h' && throw(ArgumentError("short 'h' is reserved for the built-in -h/--help"))
    (short == '-' || short <= ' ' || short == '\x7f') &&
        throw(ArgumentError("invalid short option $(repr(short))"))
    return short
end

function _check_unique(s::CliSpec, name::String, short::Union{Char,Nothing})
    any(f -> f.name == name, s.flags) &&
        throw(ArgumentError("duplicate flag/option name $(repr(name))"))
    any(o -> o.name == name, s.options) &&
        throw(ArgumentError("duplicate flag/option name $(repr(name))"))
    if short !== nothing
        any(f -> f.short === short, s.flags) &&
            throw(ArgumentError("duplicate short option $(repr(short))"))
        any(o -> o.short === short, s.options) &&
            throw(ArgumentError("duplicate short option $(repr(short))"))
    end
    return nothing
end

"""
    spec(; prog, description="") -> CliSpec

Start a CLI specification. `prog` is the program name shown in usage text.
"""
function spec(; prog::AbstractString, description::AbstractString="")
    isempty(strip(prog)) && throw(ArgumentError("prog must not be empty"))
    return CliSpec(String(prog), String(description), FlagSpec[], OptionSpec[], PositionalSpec[])
end

"""
    add_flag!(s, name; short=nothing, help="") -> CliSpec

Declare a boolean flag `--name` (and `-x` when `short` is given).
"""
function add_flag!(s::CliSpec, name::AbstractString;
                   short::Union{Char,Nothing}=nothing, help::AbstractString="")
    n = _check_name(name)
    sh = _check_short(short)
    _check_unique(s, n, sh)
    push!(s.flags, FlagSpec(n, sh, String(help)))
    return s
end

"""
    add_option!(s, name; short=nothing, default=nothing, required=false,
                help="", metavar=nothing) -> CliSpec

Declare a value-taking option `--name VALUE`. `metavar` defaults to the
uppercased name. A `required` option must not also have a `default`.
"""
function add_option!(s::CliSpec, name::AbstractString;
                     short::Union{Char,Nothing}=nothing,
                     default::Union{AbstractString,Nothing}=nothing,
                     required::Bool=false, help::AbstractString="",
                     metavar::Union{AbstractString,Nothing}=nothing)
    n = _check_name(name)
    sh = _check_short(short)
    _check_unique(s, n, sh)
    required && default !== nothing &&
        throw(ArgumentError("option $(repr(n)) cannot be both required and have a default"))
    mv = metavar === nothing ? uppercase(replace(n, '-' => '_')) : String(metavar)
    isempty(mv) && throw(ArgumentError("metavar for option $(repr(n)) must not be empty"))
    push!(s.options, OptionSpec(n, sh, default === nothing ? nothing : String(default),
                                required, String(help), mv))
    return s
end

"""
    add_positional!(s, name; required=true, help="") -> CliSpec

Declare a positional argument, filled left to right. A required positional
may not follow an optional one.
"""
function add_positional!(s::CliSpec, name::AbstractString;
                         required::Bool=true, help::AbstractString="")
    n = _check_name(name)
    any(p -> p.name == n, s.positionals) &&
        throw(ArgumentError("duplicate positional name $(repr(n))"))
    required && any(p -> !p.required, s.positionals) &&
        throw(ArgumentError("required positional $(repr(n)) cannot follow an optional positional"))
    push!(s.positionals, PositionalSpec(n, required, String(help)))
    return s
end

"""
    usage(s::CliSpec) -> String

Generated help text (no trailing newline): usage line, description, aligned
options (including the built-in `-h, --help`), and positional arguments.
"""
function usage(s::CliSpec)
    io = IOBuffer()
    print(io, "Usage: ", s.prog)
    if !isempty(s.flags) || !isempty(s.options)
        print(io, " [OPTIONS]")
    end
    for p in s.positionals
        print(io, p.required ? " <$(p.name)>" : " [$(p.name)]")
    end
    println(io)
    if !isempty(s.description)
        println(io)
        println(io, s.description)
    end
    rows = Tuple{String,String}[]
    for f in s.flags
        left = f.short === nothing ? "    --$(f.name)" : "-$(f.short), --$(f.name)"
        push!(rows, (left, f.help))
    end
    for o in s.options
        left = o.short === nothing ? "    --$(o.name) $(o.metavar)" :
               "-$(o.short), --$(o.name) $(o.metavar)"
        suffix = o.required ? "(required)" :
                 o.default === nothing ? "" : "(default: $(o.default))"
        help = isempty(o.help) ? suffix :
               isempty(suffix) ? o.help : o.help * " " * suffix
        push!(rows, (left, help))
    end
    push!(rows, ("-h, --help", "Show this help and exit"))
    println(io)
    println(io, "Options:")
    _print_rows(io, rows)
    if !isempty(s.positionals)
        prows = Tuple{String,String}[]
        for p in s.positionals
            help = p.required ? p.help :
                   isempty(p.help) ? "(optional)" : p.help * " (optional)"
            push!(prows, (p.name, help))
        end
        println(io)
        println(io, "Arguments:")
        _print_rows(io, prows)
    end
    return rstrip(String(take!(io)), '\n')
end

function _print_rows(io::IO, rows::Vector{Tuple{String,String}})
    width = maximum(textwidth(r[1]) for r in rows)
    for (left, help) in rows
        if isempty(help)
            println(io, "  ", left)
        else
            println(io, "  ", left, " "^(width - textwidth(left) + 2), help)
        end
    end
    return nothing
end

_err(s::CliSpec, msg::String) = throw(CliError(msg, usage(s)))

"""
    parse_args(s::CliSpec, args) -> CliResult
    parse_args(s::CliSpec) -> CliResult   # uses ARGS

Parse `args` against spec `s`. Supports `--key=value`, `--key value`,
`-oFILE`, `-o FILE`, `-o=FILE`, combined short flags (`-abc`; a short
option ends the cluster and takes the rest, or the next token, as its
value), and `--` to end option parsing. Throws [`CliHelp`](@ref) on
`-h`/`--help` and [`CliError`](@ref) on any parse failure.
"""
function parse_args(s::CliSpec, args::AbstractVector{<:AbstractString})
    long_flags = Dict{String,FlagSpec}(f.name => f for f in s.flags)
    long_opts = Dict{String,OptionSpec}(o.name => o for o in s.options)
    short_map = Dict{Char,Union{FlagSpec,OptionSpec}}()
    for f in s.flags
        f.short === nothing || (short_map[f.short] = f)
    end
    for o in s.options
        o.short === nothing || (short_map[o.short] = o)
    end

    flags = Set{String}()
    options = Dict{String,String}()
    positionals = String[]
    positional_only = false
    n = length(args)
    i = 1
    while i <= n
        a = String(args[i])
        if positional_only
            push!(positionals, a)
        elseif a == "--"
            positional_only = true
        elseif startswith(a, "--")
            body = a[3:end]
            eq = findfirst('=', body)
            name = eq === nothing ? body : body[1:eq-1]
            val = eq === nothing ? nothing : body[eq+1:end]
            if name == "help"
                val === nothing || _err(s, "--help takes no value")
                throw(CliHelp(usage(s)))
            elseif haskey(long_flags, name)
                val === nothing || _err(s, "flag --$name takes no value")
                push!(flags, name)
            elseif haskey(long_opts, name)
                if val === nothing
                    i < n || _err(s, "option --$name requires a value")
                    i += 1
                    val = String(args[i])
                end
                options[name] = val
            else
                _err(s, "unknown flag or option: --$name")
            end
        elseif startswith(a, "-") && a != "-"
            cluster = collect(a)[2:end]
            j = 1
            while j <= length(cluster)
                c = cluster[j]
                c == 'h' && throw(CliHelp(usage(s)))
                entry = get(short_map, c, nothing)
                entry === nothing && _err(s, "unknown short option: -$c")
                if entry isa FlagSpec
                    push!(flags, entry.name)
                    j += 1
                else
                    rest = cluster[j+1:end]
                    if !isempty(rest)
                        options[entry.name] = rest[1] == '=' ? String(rest[2:end]) : String(rest)
                    else
                        i < n || _err(s, "option -$c (--$(entry.name)) requires a value")
                        i += 1
                        options[entry.name] = String(args[i])
                    end
                    break
                end
            end
        else
            push!(positionals, a)
        end
        i += 1
    end

    required_count = count(p -> p.required, s.positionals)
    if length(positionals) < required_count
        missing = [s.positionals[k].name for k in (length(positionals)+1):required_count]
        _err(s, "missing required argument(s): " * join(("<$m>" for m in missing), ", "))
    end
    if length(positionals) > length(s.positionals)
        extra = positionals[length(s.positionals)+1]
        _err(s, "unexpected argument: $(repr(extra))")
    end
    for o in s.options
        if !haskey(options, o.name)
            o.required && _err(s, "missing required option: --$(o.name)")
            o.default === nothing || (options[o.name] = o.default)
        end
    end
    return CliResult(flags, options, positionals,
                     Set(f.name for f in s.flags),
                     Set(o.name for o in s.options),
                     [p.name for p in s.positionals])
end

parse_args(s::CliSpec) = parse_args(s, Base.ARGS)

"""
    has_flag(r::CliResult, name) -> Bool

True iff flag `name` was present. Throws `ArgumentError` for a name the
spec never declared (typos fail loudly instead of reading as absent).
"""
function has_flag(r::CliResult, name::AbstractString)
    n = String(name)
    n in r.flag_names || throw(ArgumentError("unknown flag $(repr(n))"))
    return n in r.flags
end

"""
    opt(r::CliResult, name)
    opt(r::CliResult, name, default)

Value of option `name` (spec default already applied), or `nothing` /
`default` when the option was not supplied and has no spec default. Throws
`ArgumentError` for an undeclared option name.
"""
function opt(r::CliResult, name::AbstractString)
    n = String(name)
    n in r.option_names || throw(ArgumentError("unknown option $(repr(n))"))
    return get(r.options, n, nothing)
end

function opt(r::CliResult, name::AbstractString, default)
    v = opt(r, name)
    return v === nothing ? default : v
end

"""
    positional(r::CliResult, name)

Value of positional `name`, or `nothing` when an optional positional was
not supplied. Throws `ArgumentError` for an undeclared positional name.
"""
function positional(r::CliResult, name::AbstractString)
    n = String(name)
    idx = findfirst(==(n), r.positional_names)
    idx === nothing && throw(ArgumentError("unknown positional $(repr(n))"))
    return idx <= length(r.positionals) ? r.positionals[idx] : nothing
end

"""
    exit_with(code, msg="")

Print `msg` to stderr (when nonempty) and exit the process with `code`
(0–255). For scripts only — library code must throw instead of exiting.
"""
function exit_with(code::Integer, msg::AbstractString="")
    0 <= code <= 255 || throw(ArgumentError("exit code must be in 0:255, got $code"))
    isempty(msg) || println(stderr, msg)
    exit(Int(code))
end

end # module Cli
