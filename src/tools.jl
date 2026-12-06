# Tools a session made, kept past it: a helper used in successful calls is
# promoted to a project tool (its source and evidence saved in the workspace),
# a human can approve it into the trusted directory through the patch broker,
# and every later session lists both from a small index and loads a tool's
# code only when it is first called.

const TOOL_NAME = r"^[A-Za-z_][A-Za-z0-9_!]*$"
const MIN_TOOL_USES = 3
const MAX_TOOL_USES = 32
# name => successful calls that used it, each with the hash of the source it had then
const TOOL_USES = Dict{String, Vector{Dict{String, Any}}}()
# name => the demand-load stub bound in the session module
const TOOL_STUBS = Dict{Symbol, Function}()
# name => (stamps of the tool's files, its index entry, its function) of a loaded tool
const LOADED_TOOLS = Dict{String, Tuple{Vector{Any}, Dict{String, Any}, Function}}()
# name => (the definition log entries, the source they give) last computed
const TOOL_SOURCES = Dict{String, Tuple{Vector{Dict{String, Any}}, Any}}()

function project_tools_dir()
    if isempty(WORKSPACE_ROOT[]) && is_private_mode()
        return joinpath(private_lab_root(), "tools")
    end
    return joinpath(WORKSPACE_ROOT[], ".palette", "tools")
end
trusted_tools_dir() = get(ENV, "PALETTE_TRUSTED_TOOLS", "")
# Where tools are listed from, in order, and whether the directory is the trusted one.
tool_dirs() = ((project_tools_dir(), false), (trusted_tools_dir(), true))
# A verified trusted tool wins over a project tool of the same name.
prefer(current, e, trusted::Bool) = current === nothing || trusted && e["verified"] ? e : current

# Line comments Expr printing leaves in (`#= none:1 =#` in a macro call).
strip_lines!(ex) = ex isa Expr ? (ex.head === :macrocall && length(ex.args) > 1 && ex.args[2] isa LineNumberNode &&
                                   (ex.args[2] = nothing); foreach(strip_lines!, ex.args); ex) : ex

is_tool_stub(mod::Module, sym::Symbol) = (f = get(TOOL_STUBS, sym, nothing)) !== nothing &&
    latest_isdefined(mod, sym) && latest_global(mod, sym) === f && length(methods(f)) == 1

# The session's own bindings: not the kernel's, not compiler-generated, not a tool stub.
session_binding(mod::Module, sym::Symbol) =
    !(sym === nameof(mod) || sym in KERNEL_BINDINGS || startswith(string(sym), '#') || is_tool_stub(mod, sym))

# A GlobalRef as the path that names it (`Core.@doc`), as source reads back.
unref(x) = x isa GlobalRef ? Expr(:., foldl((a, b) -> Expr(:., a, QuoteNode(b)), fullname(x.mod)), QuoteNode(x.name)) :
           x isa Expr ? Expr(x.head, map(unref, x.args)...) : x
clean_statement(st) = unref(strip_lines!(Base.remove_linenums!(st)))

# DEFINITION_LOG by name, so a call's tool-use check does not scan the whole
# log. `defs` holds the positions of the "def" entries naming each name, and
# `by_call` every name a call's entries define. Entries are only appended
# between revivals; when the log was emptied or replaced, the index is built
# again from the start.
mutable struct DefinitionIndex
    indexed::Int
    last::Union{Nothing, Dict{String, Any}}
    defs::Dict{String, Vector{Int}}
    by_call::Dict{Int, Set{String}}
end
const DEF_INDEX = DefinitionIndex(0, nothing, Dict{String, Vector{Int}}(), Dict{Int, Set{String}}())

function clear_definition_index!()
    ix = DEF_INDEX
    ix.indexed = 0; ix.last = nothing; empty!(ix.defs); empty!(ix.by_call)
    return ix
end

function definition_index()
    ix, log = DEF_INDEX, DEFINITION_LOG
    (length(log) < ix.indexed || (ix.indexed > 0 && log[ix.indexed] !== ix.last)) && clear_definition_index!()
    for i in ix.indexed+1:length(log)
        e = log[i]
        names = get!(Set{String}, ix.by_call, e["call"])
        for n in e["names"]
            push!(names, n)
            if e["kind"] == "def"
                positions = get!(Vector{Int}, ix.defs, n)
                (isempty(positions) || positions[end] != i) && push!(positions, i)
            end
        end
    end
    ix.indexed = length(log)
    ix.last = isempty(log) ? nothing : log[end]
    return ix
end

# Definition statements a call's top-level code made for `name`, in order, as
# source without line comments, and its hash. `nothing` when there are none or
# one does not print back as source. Computed again only when the entries change.
function tool_source(name::AbstractString)
    entries = [DEFINITION_LOG[i] for i in get(definition_index().defs, name, Int[])]
    isempty(entries) && return nothing
    cached = get(TOOL_SOURCES, name, nothing)
    cached !== nothing && length(cached[1]) == length(entries) && all(map(===, cached[1], entries)) && return cached[2]
    statements = [clean_statement(logged_statement(e)) for e in entries]
    # round_trips does not fit: the reparse has a line node in `Core.@doc` that clean_statement drops.
    src = if all(st -> clean_statement(Meta.parse(string(st))) == st, statements)
        code = join(string.(statements), "\n\n") * "\n"
        (code, bytes2hex(sha256(code)))
    end
    TOOL_SOURCES[name] = (entries, src)
    return src
end

"""
    note_tool_uses!(ex, call, session_request)

After a successful call: each function the session defined in an earlier call
that this call's non-definition statements name counts one use of its current
source. Uses live in the kernel's memory only.
"""
function note_tool_uses!(ex, call::Int, session_request)
    ex === nothing && return
    ix = definition_index()
    isempty(ix.defs) && return
    here = get(ix.by_call, call, Set{String}())
    refs = Set{Symbol}()
    for st in top_statements(ex)
        definition_kind(st) === nothing && symbol_references(st, refs)
    end
    for sym in refs
        name = string(sym)
        haskey(ix.defs, name) && !(name in here) || continue
        src = tool_source(name)
        src === nothing && continue
        uses = get!(Vector{Dict{String, Any}}, TOOL_USES, name)
        filter!(u -> u["source_sha256"] == src[2], uses)
        push!(uses, Dict{String, Any}("call" => call, "session_request" => session_request,
                                      "epoch" => TASK_EPOCH[], "source_sha256" => src[2]))
        length(uses) > MAX_TOOL_USES && popfirst!(uses)
    end
    return
end

# Globals the lowered code of `ex` refers to (GlobalRefs on 1.12, plain
# symbols on 1.10; arguments and locals are slots on both).
function free_globals(ex)
    m = Module(:ToolCheck)
    out = Set{Symbol}()
    walk(x) = x isa GlobalRef ? push!(out, x.name) : x isa Symbol ? push!(out, x) :
              x isa Core.CodeInfo ? foreach(walk, x.code) : x isa Expr ? foreach(walk, x.args) : nothing
    foreach(st -> walk(Meta.lower(m, st)), top_statements(ex))
    return out
end

# A fresh module holding a tool's source, with the same `Palette` turn code sees.
function tool_module(name::AbstractString, code::AbstractString, file::AbstractString)
    parsed = parse_complete(code; filename=file)
    check_ephemeral_source!(parsed)
    m = Module(Symbol("Tool_", name))
    Core.eval(m, :(const Palette = $(Api)))
    Core.eval(m, :(const Api = $(Api)))
    Core.eval(m, parsed)
    f = latest_isdefined(m, Symbol(name)) ? latest_global(m, Symbol(name)) : nothing
    f isa Function || error("$file does not define a function $name")
    return f
end

# A tool's docstring and the signatures of its methods, from its parsed source.
function tool_summary(name::AbstractString, ex)
    doc, sigs = "", String[]
    for st in top_statements(ex)
        if isempty(doc) && st isa Expr && st.head === :macrocall && definition_kind(st) == "def" &&
           st.args[3] isa String && name in defined_names(st)
            doc = String(strip(st.args[3]))
        end
        while st isa Expr && st.head === :macrocall
            st = st.args[end]
        end
        st isa Expr && st.head in (:function, :(=)) && push!(sigs, string(st.args[1]))
    end
    return doc, sigs
end

"""
    promote_tool(name; doc) -> Dict

Save session function `name` as a project tool in `.palette/tools/` of the
workspace, with the calls that used it as evidence. It must have been used by
$MIN_TOOL_USES successful calls since its last change and depend on no other
session binding.
"""
function promote_tool(name::Symbol; doc::Union{Nothing, AbstractString}=nothing)
    n = string(name)
    occursin(TOOL_NAME, n) || error("tool name $n must match $(TOOL_NAME.pattern)")
    src = tool_source(n)
    src === nothing && error("$n is not a function defined by a call's top-level code; only those can be promoted (not definitions from included files)")
    code, sha = src
    uses = filter(u -> u["source_sha256"] == sha, get(TOOL_USES, n, Dict{String, Any}[]))
    length(uses) >= MIN_TOOL_USES ||
        error("$n has $(length(uses)) successful call(s) using its current definition; promotion needs $MIN_TOOL_USES")
    mod = get_kernel_state().eval_module
    ex = parse_complete(code; filename=n)
    # Not session_binding: another tool's stub counts here, since a tool that
    # calls one would not load on its own.
    deps = sort!([string(s) for s in free_globals(ex) if s !== name && !(s in KERNEL_BINDINGS) && !startswith(string(s), '#') &&
                  latest_isdefined(mod, s) && Base.binding_module(mod, s) === mod])
    isempty(deps) || error("$n uses session bindings $(join(deps, ", ")); a tool must stand alone (pass them as arguments or define them inside it)")
    tool_module(n, code, n)
    dir = project_tools_dir()
    mkpath(dir)
    found_doc, signatures = tool_summary(n, ex)
    meta = Dict{String, Any}("name" => n, "signatures" => signatures,
        "doc" => something(doc, found_doc), "stage" => "project", "source_sha256" => sha,
        "evidence" => [Dict(k => u[k] for k in ("call", "session_request", "epoch")) for u in uses],
        "promoted" => Dict("epoch" => TASK_EPOCH[], "call" => next_call()))
    write(joinpath(dir, n * ".jl"), code)
    write(joinpath(dir, n * ".json"), JSON.json(meta, 2))
    return Dict{String, Any}("name" => n, "stage" => "project", "file" => relpath(joinpath(dir, n * ".jl"), WORKSPACE_ROOT[]),
                             "source_sha256" => sha, "evidence_count" => length(uses),
                             "next" => "Palette.trust(:$n) gives the palette_patch request a human approves to make it trusted")
end

# One index entry from a sidecar: what it claims, checked against the source's hash now.
function tool_entry(dir::AbstractString, file::AbstractString, trusted_dir::Bool)
    n = chopsuffix(file, ".json")
    src = joinpath(dir, n * ".jl")
    entry = Dict{String, Any}("name" => n, "stage" => "project", "verified" => false, "file" => src)
    meta = try
        read_json(joinpath(dir, file))
    catch e
        entry["reason"] = "unreadable sidecar: $(first(sprint(showerror, e), 200))"
        return entry
    end
    for k in ("signatures", "doc", "source_sha256")
        entry[k] = get(meta, k, nothing)
    end
    entry["evidence_count"] = length(get(meta, "evidence", ()))
    claimed = get(meta, "stage", "project")
    entry["reason"] = if !occursin(TOOL_NAME, n) || get(meta, "name", nothing) != n
        "the sidecar's name does not match its file"
    elseif !isfile(src)
        "$(n).jl is missing"
    elseif file_sha(src) != get(meta, "source_sha256", nothing)
        "$(n).jl changed since it was $(claimed == "trusted" ? "approved" : "promoted"); promote it again"
    else
        nothing
    end
    entry["verified"] = entry["reason"] === nothing
    if claimed == "trusted" && entry["verified"]
        if trusted_dir
            entry["stage"] = "trusted"
        else
            entry["reason"] = "claims trusted outside the trusted directory; listed as a project tool"
        end
    end
    return entry
end

"""
    tool_index() -> Dict{String, Dict}

Every project and trusted tool, by name, without loading any: name,
signatures, doc, stage and whether its source still matches its recorded
hash. A trusted tool wins over a project tool of the same name.
"""
function tool_index()
    out = Dict{String, Dict{String, Any}}()
    for (dir, trusted) in tool_dirs()
        (isempty(dir) || !isdir(dir)) && continue
        for f in sort!(readdir(dir))
            endswith(f, ".json") || continue
            e = tool_entry(dir, f, trusted)
            out[e["name"]] = prefer(get(out, e["name"], nothing), e, trusted)
        end
    end
    return out
end

"""
    install_tool_stubs!(mod)

Bind a small stub for each verified tool whose name `mod` does not already
see, so the first call of it loads the tool. Revived bindings win.
"""
function install_tool_stubs!(mod::Module)
    empty!(TOOL_STUBS)
    empty!(LOADED_TOOLS)
    for (n, e) in tool_index()
        e["verified"] || continue
        sym = Symbol(n)
        latest_isdefined(mod, sym) && continue
        TOOL_STUBS[sym] = Core.eval(mod, :(function $sym(args...; kw...)
            $(GlobalRef(Palette, :call_tool))($(QuoteNode(sym)), args, kw)
        end))
    end
    return
end

# This tool's index entry, read and hash-checked now.
function tool_lookup(n::AbstractString)
    found = nothing
    for (dir, trusted) in tool_dirs()
        !isempty(dir) && isfile(joinpath(dir, n * ".json")) || continue
        found = prefer(found, tool_entry(dir, n * ".json", trusted), trusted)
    end
    return found
end

# The stamps of every file that decides which copy of tool `n` loads.
tool_stamps(n::AbstractString) = Any[(p = joinpath(dir, n * ext); isfile(p) ? file_stamp(p) : nothing)
                                     for (dir, _) in tool_dirs() if !isempty(dir) for ext in (".json", ".jl")]

# The tool's entry and function. Its files are read and hashed again only when
# one of their stamps changed since it was loaded.
function loaded_tool(name::Symbol)
    n = string(name)
    stamps = tool_stamps(n)
    t = get(LOADED_TOOLS, n, nothing)
    t !== nothing && t[1] == stamps && return t[2], t[3], false
    e = tool_lookup(n)
    e === nothing && error("tool $n is no longer in the index")
    e["verified"] || error("tool $n cannot be loaded: $(e["reason"])")
    f = tool_module(n, read(e["file"], String), e["file"])
    LOADED_TOOLS[n] = (stamps, e, f)
    return e, f, true
end

"""
    call_tool(name, args, kw)

What a tool stub runs: check the tool against its recorded hash, load it the
first time, note it on this call's costs and X-Ray, and call it.
"""
function call_tool(name::Symbol, args, kw)
    e, f, loaded = loaded_tool(name)
    call = next_call()
    costs = get(TURN_COSTS, call, nothing)
    if costs !== nothing
        used = get!(Vector{Dict{String, Any}}, costs, "tools")
        any(u -> u["name"] == e["name"], used) ||
            push!(used, Dict{String, Any}("name" => e["name"], "stage" => e["stage"], "source_sha256" => e["source_sha256"],
                                          "evidence_count" => e["evidence_count"], "loaded" => loaded))
    end
    return Base.invokelatest(f, args...; kw...)
end

"""
    trust_request(name) -> Dict

The `palette_patch` prepare request that copies project tool `name` into the
trusted directory. The kernel cannot write there; a human approves the patch.
"""
function trust_request(name::Symbol)
    n = string(name)
    dir = trusted_tools_dir()
    isempty(dir) && error("no trusted tool directory: the operator sets PALETTE_TRUSTED_TOOLS")
    e = tool_entry(project_tools_dir(), n * ".json", false)
    e["verified"] || error("project tool $n is not verified: $(e["reason"])")
    meta = read_json(joinpath(project_tools_dir(), n * ".json"))
    meta["stage"] = "trusted"
    before(f) = (p = joinpath(dir, f); isfile(p) ? file_sha(p) : nothing)
    changes = [Dict{String, Any}("path" => n * ".jl", "before_sha256" => before(n * ".jl"), "content" => read(e["file"], String)),
               Dict{String, Any}("path" => n * ".json", "before_sha256" => before(n * ".json"), "content" => JSON.json(meta, 2))]
    return Dict{String, Any}("tool" => "palette_patch",
                             "arguments" => Dict{String, Any}("action" => "prepare", "target" => "trusted_tools", "changes" => changes),
                             "next" => "send these arguments to palette_patch; a human approves the patch, then the tool is trusted from the next session")
end

# Code graphs by root, refreshed on each use: only files whose stamp and hash
# changed are parsed again.
const CODE_GRAPHS = Dict{String, Pharos.CodeGraph}()
const MAX_CODE_GRAPHS = 4
const ACTIVE_CODEGRAPH_ROOT = Ref{Union{Nothing, String}}(nothing)
const LAST_CODEGRAPH_ROOT = Ref{Union{Nothing, String}}(nothing)

function default_codegraph_root()
    active = ACTIVE_CODEGRAPH_ROOT[]
    active !== nothing && return active
    ws = WORKSPACE_ROOT[]
    return isempty(ws) ? pwd() : ws
end

function _evict_codegraphs!()
    keep = Set{String}()
    ACTIVE_CODEGRAPH_ROOT[] !== nothing && push!(keep, ACTIVE_CODEGRAPH_ROOT[])
    LAST_CODEGRAPH_ROOT[] !== nothing && push!(keep, LAST_CODEGRAPH_ROOT[])
    !isempty(WORKSPACE_ROOT[]) && isdir(WORKSPACE_ROOT[]) && push!(keep, String(Pharos._normroot(WORKSPACE_ROOT[])))
    filter!(kv -> kv.first in keep, CODE_GRAPHS)
    if length(CODE_GRAPHS) >= MAX_CODE_GRAPHS
        empty!(CODE_GRAPHS)
    end
    return nothing
end

function _load_codegraph!(
    root::AbstractString;
    files=nothing,
    full::Bool=false,
    use_cache::Bool=true,
    cache_path::Union{Nothing, AbstractString}=nothing,
    exclude::AbstractVector{<:AbstractString}=Pharos.DEFAULT_EXCLUDE,
)
    spec = Pharos._validate_target(root)
    key = spec.is_single_file ? spec.abs_target : spec.root
    eff_files = files !== nothing ? files : (spec.is_single_file ? String[spec.single_file] : nothing)
    norm_ex = Pharos._normalize_exclude(exclude)
    g = get(CODE_GRAPHS, key, nothing)
    if g === nothing
        length(CODE_GRAPHS) >= MAX_CODE_GRAPHS && _evict_codegraphs!()
        g = CODE_GRAPHS[key] = use_cache ?
            Pharos.load_or_build(root; cache_path=cache_path, save=true, files=files, exclude=norm_ex) :
            Pharos.CodeGraph(root; files=files, exclude=norm_ex)
    else
        prev_ex = Pharos._normalize_exclude(get(g.last, "exclude", Pharos.DEFAULT_EXCLUDE))
        Pharos.refresh!(g; files=eff_files, full=(full || prev_ex != norm_ex), exclude=norm_ex)
    end
    return g, key
end

function _cite_codegraph!(g::Pharos.CodeGraph, key::AbstractString)
    key_str = String(key)
    costs = get(TURN_COSTS, next_call(), nothing)
    if costs !== nothing
        cited = get!(Vector{Dict{String, Any}}, costs, "codegraph")
        filter!(c -> c["root"] != key_str, cited)
        push!(cited, Dict{String, Any}("root" => key_str, "digest" => Pharos.digest(g), "files" => length(g.files),
                                       "reparsed_paths" => copy(g.last["reparsed_paths"]), "seconds" => g.last["seconds"]))
    end
    return g
end

"""
    codegraph(root = active_root_or_workspace; use_cache=true, cache_path=nothing, files=nothing, exclude=Pharos.DEFAULT_EXCLUDE) -> Pharos.CodeGraph

The definitions, calls, includes and imports of the Julia, Python, Rust and
WGSL files under directory or single source file `root`, loaded from disk cache
when unchanged and refreshed incrementally. The call's X-Ray cites the
graph's digest and which files were parsed again.
"""
function codegraph(
    root::AbstractString=default_codegraph_root();
    use_cache::Bool=true,
    cache_path::Union{Nothing, AbstractString}=nothing,
    files=nothing,
    exclude::AbstractVector{<:AbstractString}=Pharos.DEFAULT_EXCLUDE,
)
    g, key = _load_codegraph!(root; use_cache, cache_path, files, exclude)
    LAST_CODEGRAPH_ROOT[] = key
    return _cite_codegraph!(g, key)
end

codegraph(g::Pharos.CodeGraph) = (Pharos.refresh!(g); g)

codegraphs() = sort!(collect(keys(CODE_GRAPHS)))

function refresh_active_codegraph!(; files=nothing, full::Bool=false)
    target = something(ACTIVE_CODEGRAPH_ROOT[], LAST_CODEGRAPH_ROOT[], default_codegraph_root())
    g, key = _load_codegraph!(target; files, full)
    return _cite_codegraph!(g, key)
end

"""
    codegraph!(root::AbstractString) -> Pharos.CodeGraph
    codegraph!(nothing) -> Nothing

Bind an external repository root (or single source file) as the session's active
code graph root (useful in `open` workspaces whose default workspace directory is
separate from the target repository), or pass `nothing` to reset back to `WORKSPACE_ROOT[]`.
"""
function codegraph!(root::AbstractString)
    spec = Pharos._validate_target(root)
    key = spec.is_single_file ? spec.abs_target : spec.root
    ACTIVE_CODEGRAPH_ROOT[] = key
    return codegraph(key)
end

function codegraph!(::Nothing)
    ACTIVE_CODEGRAPH_ROOT[] = nothing
    LAST_CODEGRAPH_ROOT[] = nothing
    return nothing
end

function codegraph!(g::Pharos.CodeGraph)
    sf = string(get(g.last, "single_file", ""))
    target = isempty(sf) ? Pharos._normroot(g.root) : replace(normpath(joinpath(Pharos._normroot(g.root), sf)), '\\' => '/')
    spec = Pharos._validate_target(target)
    key = spec.is_single_file ? spec.abs_target : spec.root
    CODE_GRAPHS[key] = g
    ACTIVE_CODEGRAPH_ROOT[] = key
    return codegraph(key)
end

codegraph!() = default_codegraph_root()

"""
    use_codegraph!(g::Pharos.CodeGraph) -> Pharos.CodeGraph
    use_codegraph!(root::AbstractString) -> Pharos.CodeGraph
    use_codegraph!(nothing) -> Nothing

Bind `g` (e.g. returned by `Palette.codegraph(external_path)`) or `root` as the
active session `CodeGraph` so parameterless `Api.definitions(name)` and
`Api.callers(name)` resolve against it instead of falling back to `WORKSPACE_ROOT[]`.
"""
use_codegraph!(g::Pharos.CodeGraph) = codegraph!(g)
use_codegraph!(root::AbstractString) = codegraph!(root)
use_codegraph!(::Nothing) = codegraph!(nothing)
use_codegraph!() = codegraph!()

import .Pharos: definitions, callers, locate, grep_defs, audit_structs, find_duplicates, fields, callgraph, format_impact, find_callers_across, dupes

function _resolve_query_graph(graph, root)
    if graph !== nothing
        graph isa Pharos.CodeGraph || throw(ArgumentError("graph must be a Pharos.CodeGraph or nothing, got $(typeof(graph))"))
        if root !== nothing
            expected = root isa Pharos.CodeGraph ? Pharos._normroot(root.root) : Pharos._normroot(String(root))
            Pharos._normroot(graph.root) == expected || throw(ArgumentError("pass either graph or root, not conflicting values"))
        end
        return graph
    end
    if root === nothing
        return codegraph()
    elseif root isa Pharos.CodeGraph
        return root
    elseif root isa AbstractString
        g, _ = _load_codegraph!(String(root))
        return g
    else
        throw(ArgumentError("root must be a directory path, Pharos.CodeGraph, or nothing, got $(typeof(root))"))
    end
end

definitions(name::Union{AbstractString, Symbol}; graph=nothing, root=nothing, match::Symbol=:exact, kwargs...) =
    _timed_op("pharos.definitions", () -> Pharos.definitions(_resolve_query_graph(graph, root), name; match, kwargs...))
definitions(name::Union{AbstractString, Symbol}, g::Pharos.CodeGraph; match::Symbol=:exact, kwargs...) =
    _timed_op("pharos.definitions", () -> Pharos.definitions(g, name; match, kwargs...))

callers(name::Union{AbstractString, Symbol}; graph=nothing, root=nothing, match::Symbol=:exact, kwargs...) =
    _timed_op("pharos.callers", () -> Pharos.callers(_resolve_query_graph(graph, root), name; match, kwargs...))
callers(name::Union{AbstractString, Symbol}, g::Pharos.CodeGraph; match::Symbol=:exact, kwargs...) =
    _timed_op("pharos.callers", () -> Pharos.callers(g, name; match, kwargs...))

locate(name::Union{AbstractString, Symbol}; graph=nothing, root=nothing, match::Symbol=:exact, kwargs...) =
    _timed_op("pharos.locate", () -> Pharos.locate(_resolve_query_graph(graph, root), name; match, kwargs...))
locate(name::Union{AbstractString, Symbol}, g::Pharos.CodeGraph; match::Symbol=:exact, kwargs...) =
    _timed_op("pharos.locate", () -> Pharos.locate(g, name; match, kwargs...))

references(g::Pharos.CodeGraph, name::Union{AbstractString, Symbol}; kwargs...) =
    _timed_op("pharos.references", () -> Pharos.references(g, name; kwargs...))
references(name::Union{AbstractString, Symbol}, g::Pharos.CodeGraph; kwargs...) =
    _timed_op("pharos.references", () -> Pharos.references(g, name; kwargs...))

references(name::Union{AbstractString, Symbol}; graph=nothing, root=nothing, match::Symbol=:exact, kind::Union{Nothing, Symbol}=nothing, exts=nothing, kwargs...) =
    _timed_op("pharos.references", () -> Pharos.references(_resolve_query_graph(graph, root), name; match, kind, exts, kwargs...))

fields(struct_name::Union{AbstractString, Symbol}; graph=nothing, root=nothing, path_prefix::AbstractString="", match::Symbol=:exact) =
    _timed_op("pharos.fields", () -> Pharos.fields(_resolve_query_graph(graph, root), struct_name; path_prefix, match))
fields(struct_name::Union{AbstractString, Symbol}, g::Pharos.CodeGraph; path_prefix::AbstractString="", match::Symbol=:exact) =
    _timed_op("pharos.fields", () -> Pharos.fields(g, struct_name; path_prefix, match))

callgraph(fn_name::Union{AbstractString, Symbol}; graph=nothing, root=nothing, depth::Int=2, direction::Symbol=:both, path_prefix::AbstractString="", max_nodes::Int=64, include_operators::Bool=false) =
    _timed_op("pharos.callgraph", () -> Pharos.callgraph(_resolve_query_graph(graph, root), fn_name; depth, direction, path_prefix, max_nodes, include_operators))
callgraph(fn_name::Union{AbstractString, Symbol}, g::Pharos.CodeGraph; depth::Int=2, direction::Symbol=:both, path_prefix::AbstractString="", max_nodes::Int=64, include_operators::Bool=false) =
    _timed_op("pharos.callgraph", () -> Pharos.callgraph(g, fn_name; depth, direction, path_prefix, max_nodes, include_operators))

pharos_impact(sym::Union{AbstractString, Symbol}; graph=nothing, root=nothing, max_depth::Int=3, path_prefix::AbstractString="", kwargs...) =
    _timed_op("pharos.impact", () -> Pharos.impact(_resolve_query_graph(graph, root), sym; max_depth, path_prefix, kwargs...))
pharos_impact(g::Pharos.CodeGraph, sym::Union{AbstractString, Symbol}; max_depth::Int=3, path_prefix::AbstractString="", kwargs...) =
    _timed_op("pharos.impact", () -> Pharos.impact(g, sym; max_depth, path_prefix, kwargs...))
pharos_impact(sym::Union{AbstractString, Symbol}, g::Pharos.CodeGraph; max_depth::Int=3, path_prefix::AbstractString="", kwargs...) =
    _timed_op("pharos.impact", () -> Pharos.impact(g, sym; max_depth, path_prefix, kwargs...))

find_callers_across(sym::Union{AbstractString, Symbol}; graph=nothing, root=nothing, path_prefix::AbstractString="", match::Symbol=:exact) =
    _timed_op("pharos.find_callers_across", () -> Pharos.find_callers_across(_resolve_query_graph(graph, root), sym; path_prefix, match))
find_callers_across(sym::Union{AbstractString, Symbol}, g::Pharos.CodeGraph; path_prefix::AbstractString="", match::Symbol=:exact) =
    _timed_op("pharos.find_callers_across", () -> Pharos.find_callers_across(g, sym; path_prefix, match))

dupes(; graph=nothing, root=nothing, kwargs...) =
    _timed_op("pharos.dupes", () -> Pharos.dupes(_resolve_query_graph(graph, root); kwargs...))

grep_defs(pattern::Union{AbstractString, Regex}; graph=nothing, path_prefix::AbstractString="", root=nothing, exts=nothing, kwargs...) =
    _timed_op("pharos.grep_defs", () -> Pharos.grep_defs(_resolve_query_graph(graph, root), pattern; path_prefix, exts, kwargs...))
grep_defs(pattern::Union{AbstractString, Regex}, g::Pharos.CodeGraph; path_prefix::AbstractString="", exts=nothing, kwargs...) =
    _timed_op("pharos.grep_defs", () -> Pharos.grep_defs(g, pattern; path_prefix, exts, kwargs...))

audit_structs(; graph=nothing, root=nothing, path_prefix::AbstractString="") =
    _timed_op("pharos.audit_structs", () -> Pharos.audit_structs(_resolve_query_graph(graph, root); path_prefix))

find_duplicates(; graph=nothing, root=nothing, kwargs...) =
    _timed_op("pharos.find_duplicates", () -> Pharos.find_duplicates(_resolve_query_graph(graph, root); kwargs...))

"""
    Palette.check_files(paths; graph=nothing, root=nothing)

Fast syntax validation (`Meta.parseall` on every `.jl` file) paired with targeted
incremental `Pharos.refresh!(g; files=...)` over the specified file(s).
"""
function check_files(paths::AbstractVector{<:AbstractString}; graph=nothing, root=nothing)
    return _timed_op("palette.check_files", () -> begin
        t0 = time_ns()
        ErrT = NamedTuple{(:file, :line, :error), Tuple{String, Int, String}}
        errors = ErrT[]
        abs_paths = String[]
        for p in paths
            ap = abspath(String(p))
            push!(abs_paths, ap)
            if !isfile(ap)
                push!(errors, (file=ap, line=0, error="file not found"))
                continue
            end
            if endswith(ap, ".jl")
                src = read(ap, String)
                try
                    ex = Meta.parseall(src; filename=ap)
                    err_msg = check_parse_errors(ex)
                    err_msg !== nothing && push!(errors, (file=ap, line=0, error=String(err_msg)))
                catch e
                    push!(errors, (file=ap, line=0, error=sprint(showerror, e)))
                end
            end
        end

        reparsed = String[]
        g = try
            (graph !== nothing || root !== nothing || ACTIVE_CODEGRAPH_ROOT[] !== nothing || LAST_CODEGRAPH_ROOT[] !== nothing) ?
                _resolve_query_graph(graph, root) : nothing
        catch
            nothing
        end
        if g !== nothing
            g_root = Pharos._normroot(g.root)
            rel_list = String[]
            for ap in abs_paths
                isfile(ap) || continue
                norm_ap = replace(normpath(ap), '\\' => '/')
                prefix = g_root == "/" ? "/" : g_root * "/"
                if startswith(norm_ap, prefix)
                    push!(rel_list, norm_ap[ncodeunits(prefix)+1:end])
                end
            end
            if !isempty(rel_list)
                Pharos.refresh!(g; files=rel_list)
                append!(reparsed, get(g.last, "reparsed_paths", String[]))
            end
        end
        return (
            ok=isempty(errors),
            checked=length(abs_paths),
            errors=errors,
            reparsed_paths=reparsed,
            seconds=(time_ns() - t0) / 1.0e9,
        )
    end)
end

check_files(path::AbstractString; graph=nothing, root=nothing) =
    check_files(String[String(path)]; graph, root)

function summary(g::Pharos.CodeGraph; max_files::Int=50)
    return Pharos.summary(g; max_files)
end

function summary(target::Union{Nothing, AbstractString}=nothing; max_files::Int=50)
    g = if target === nothing || isempty(strip(String(target)))
        r = default_codegraph_root()
        codegraph(isempty(r) ? pwd() : r)
    else
        codegraph(String(target))
    end
    return Pharos._summarize_graph(g; max_files)
end

Api.definitions(g::Pharos.CodeGraph, name::Union{AbstractString, Symbol}; match::Symbol=:exact, kwargs...) =
    definitions(g, name; match, kwargs...)
Api.definitions(name::Union{AbstractString, Symbol}, g::Pharos.CodeGraph; match::Symbol=:exact, kwargs...) =
    definitions(g, name; match, kwargs...)
Api.callers(g::Pharos.CodeGraph, name::Union{AbstractString, Symbol}; match::Symbol=:exact, kwargs...) =
    callers(g, name; match, kwargs...)
Api.callers(name::Union{AbstractString, Symbol}, g::Pharos.CodeGraph; match::Symbol=:exact, kwargs...) =
    callers(g, name; match, kwargs...)
Api.locate(g::Pharos.CodeGraph, name::Union{AbstractString, Symbol}; match::Symbol=:exact, kwargs...) =
    locate(g, name; match, kwargs...)
Api.locate(name::Union{AbstractString, Symbol}, g::Pharos.CodeGraph; match::Symbol=:exact, kwargs...) =
    locate(g, name; match, kwargs...)
Api.references(g::Pharos.CodeGraph, name::Union{AbstractString, Symbol}; kwargs...) =
    references(g, name; kwargs...)
Api.references(name::Union{AbstractString, Symbol}, g::Pharos.CodeGraph; kwargs...) =
    references(g, name; kwargs...)
Api.fields(g::Pharos.CodeGraph, struct_name::Union{AbstractString, Symbol}; path_prefix::AbstractString="", match::Symbol=:exact) =
    fields(struct_name, g; path_prefix, match)
Api.fields(struct_name::Union{AbstractString, Symbol}, g::Pharos.CodeGraph; path_prefix::AbstractString="", match::Symbol=:exact) =
    fields(struct_name, g; path_prefix, match)
Api.callgraph(g::Pharos.CodeGraph, fn_name::Union{AbstractString, Symbol}; depth::Int=2, direction::Symbol=:both, path_prefix::AbstractString="", max_nodes::Int=64, include_operators::Bool=false) =
    callgraph(fn_name, g; depth, direction, path_prefix, max_nodes, include_operators)
Api.callgraph(fn_name::Union{AbstractString, Symbol}, g::Pharos.CodeGraph; depth::Int=2, direction::Symbol=:both, path_prefix::AbstractString="", max_nodes::Int=64, include_operators::Bool=false) =
    callgraph(fn_name, g; depth, direction, path_prefix, max_nodes, include_operators)
Api.pharos_impact(g::Pharos.CodeGraph, sym::Union{AbstractString, Symbol}; max_depth::Int=3, path_prefix::AbstractString="", kwargs...) =
    pharos_impact(g, sym; max_depth, path_prefix, kwargs...)
Api.pharos_impact(sym::Union{AbstractString, Symbol}, g::Pharos.CodeGraph; max_depth::Int=3, path_prefix::AbstractString="", kwargs...) =
    pharos_impact(g, sym; max_depth, path_prefix, kwargs...)
Api.find_callers_across(g::Pharos.CodeGraph, sym::Union{AbstractString, Symbol}; path_prefix::AbstractString="", match::Symbol=:exact) =
    find_callers_across(g, sym; path_prefix, match)
Api.find_callers_across(sym::Union{AbstractString, Symbol}, g::Pharos.CodeGraph; path_prefix::AbstractString="", match::Symbol=:exact) =
    find_callers_across(g, sym; path_prefix, match)
Api.dupes(g::Pharos.CodeGraph; kwargs...) = Pharos.dupes(g; kwargs...)
Api.dupes(gs::AbstractVector{Pharos.CodeGraph}; kwargs...) = Pharos.dupes(gs; kwargs...)
Api.grep_defs(g::Pharos.CodeGraph, pattern::Union{AbstractString, Regex}; path_prefix::AbstractString="", exts=nothing, kwargs...) =
    grep_defs(g, pattern; path_prefix, exts, kwargs...)
Api.grep_defs(pattern::Union{AbstractString, Regex}, g::Pharos.CodeGraph; path_prefix::AbstractString="", exts=nothing, kwargs...) =
    grep_defs(g, pattern; path_prefix, exts, kwargs...)
Api.audit_structs(g::Pharos.CodeGraph; path_prefix::AbstractString="") =
    Pharos.audit_structs(g; path_prefix)
Api.audit_structs(root::AbstractString; path_prefix::AbstractString="") =
    Pharos.audit_structs(codegraph(root); path_prefix)
Api.find_duplicates(g::Pharos.CodeGraph; kwargs...) = Pharos.find_duplicates(g; kwargs...)
Api.find_duplicates(gs::AbstractVector{Pharos.CodeGraph}; kwargs...) = Pharos.find_duplicates(gs; kwargs...)
Api.summary(g::Pharos.CodeGraph; max_files::Int=50) = summary(g; max_files)
Api.codegraph(g::Pharos.CodeGraph) = codegraph(g)
Api.codegraph!(g::Pharos.CodeGraph) = codegraph!(g)
Api.use_codegraph!(g::Pharos.CodeGraph) = use_codegraph!(g)
Api.refresh!(g::Pharos.CodeGraph; files=nothing, full::Bool=false) = Pharos.refresh!(g; files, full)

const _PALETTE_HELP_TOPICS = Dict{Symbol, String}(
    :pharos => Pharos._PHAROS_HELP_TEXT,
    :contexts => """
Palette Execution Contexts:
  context="normal"     Standard execution.
  context="traced"     Records dispatched methods per top-level statement (`Palette.xray(n)["dispatch"]`).
  context="reference"  Replaces fast methods with `Palette.reference!(f, Tuple{...}, ref_impl)`.
  context="memoized"   Memoizes top-level statement calls across identical inputs.
  context="budgeted"   Enforces `budget={"seconds": s, "bytes": n}`.
  Palette.context!(name; seconds=..., bytes=...) sets a session default; `nothing` clears it.
""",
    :tools => """
Palette Session & Code Tools:
  Api.pin(fn, :name; lazy=false)   Zero-byte snapshot pin (rebuilt lazily on revival).
  Api.map_budgeted(f, xs; budget_s=20.0, chunk=16)  Yielding chunked map with soft budget cutoff.
  Api.bench(f, args...) / @bench   Warmup + median/min/alloc benchmark.
  Api.bench_compare(f_before, f_after, args...; samples=21, warmup=2, check_parity=true, atol=0.0, rtol=0.0, mutate_reset=nothing)
                                   Interleaved A/B timing, alloc & semantic parity gate.
  Api.alloc_breakdown(f, args...; warmup=1) Post-warmup @allocated, wall_ns, return_type & value.
  Api.inspect_ir(f, tt; llvm=false) Compact IRCode + Effects + EscapeAnalysis (+ optional LLVM SIMD/GC certifier).
  Api.inspect_ircode(f, tt)        Structured IR audit (any_ssa_indices, dynamic_call_sites, alloc_sites).
  Api.inspect_effects(f, tt)       Decoded Julia 1.12 infer_effects flags & is_pure_read_only.
  Api.certify_kernel(f, tt, args...; allow_any=false, allow_alloc=false, allow_mut=false, warmup=1)
  Api.warntype_summary(f, args...) Compact Type/Union/Any inference check.
  Api.use_codegraph!(g_or_root)    Bind an external CodeGraph as active for parameterless Api.definitions/callers.
  Api.pharos_impact(sym; root=nothing, max_depth=3, all=false, timeout_s=10.0) / Api.format_impact(res)
  Api.find_callers_across(sym; ...) / Api.dupes(; min_copies=2) / Api.definitions(sym; snippet_lines=8)
  Api.patch_file(path, target, replacement; dry_run=false, check_syntax=true) Atomic exact-match edit + Pharos refresh.
  Api.sandbox_eval(code; ...) / Api.pkg_test(pkg_dir; ...)  Clean subprocess verification & package tests (see :jobs).
  Api.revival_summary_mode!(:compact|:full)  Configure 1-line compact or full revival summary.
  Api.prune_completed_processes!() Drop exited Base.Process / ProcessChain handles in workspace.
  Api.clear_scratch!(; include_jobs=false, dry_run=false) Clean workspace scratch safely (protects running jobs).
  Api.reinclude_module!(path)      Isolated reload without polluting Main/eval_module.
  Api.reset_bindings!(:x, ...)     Remove stale bindings cleanly.
  Api.checkpoint!(:name) / Api.checkpoints(:workspace|:world) / Api.diff_checkpoint(:a, :b) / Api.restore_checkpoint!(:name) / Api.drop_checkpoint!(:name)  Structural CoW workspace snapshots.
  Api.branch!(:hyp; from=active) / Api.branches() / Api.switch_branch!(:hyp) / Api.diff_branch(:hyp, :main) / Api.counterfactual_eval(:hyp, code; keep=false) / Api.merge_branch!(:hyp; dry_run=true) / Api.drop_branch!(:hyp)  Persistent O(1)-fork Merkle HAMT counterfactual branches (Treg Laws 1 & 4 isolated, explicit opt-in merge).
  Api.promote(:f) / Api.tools()    Promote session helper to `.palette/tools/`.
""",
    :jobs => """
Palette Async Detached Background Jobs & Subprocess Isolation:
  Api.sandbox_eval(code; check_bounds=:yes, max_threads=1, nthreads=1, timeout_s=30.0, project=nothing, env=Dict())
  Api.pkg_test(pkg_dir; offline=true, max_threads=1, timeout_s=600)
  Api.spawn_job(code_or_file; name="", project=nothing, nthreads=1, blas_threads=1)
  Api.spawn_job(cmd::Cmd; name="", cwd=pwd(), env=nothing)
  Api.poll_job(job_id; tail_lines=20)
  Api.read_job_log(job_id; offset=0, max_bytes=16384, tail_lines=nothing)
  Api.wait_job(job_id; timeout_s=30.0, interval_s=0.1)
  Api.kill_job(job_id; grace_s=2.0)
  Api.list_jobs(; include_finished=true)
""",
)

"""
    Palette.help(topic=nothing) -> String
    Api.help(topic=nothing) -> String

Return concise documentation for a Palette topic (e.g. `Palette.help(:Pharos)`),
or list available help topics when called with no arguments.
"""
function help(topic::Union{Nothing, Symbol, AbstractString, Module}=nothing)
    if topic === nothing
        return """
        Palette.help(topic) — available topics: :Pharos, :contexts, :tools, :jobs
        Example: Palette.help(:Pharos)
        """
    end
    key = topic isa Module ? Symbol(lowercase(string(nameof(topic)))) :
          Symbol(lowercase(strip(string(topic))))
    haskey(_PALETTE_HELP_TOPICS, key) && return _PALETTE_HELP_TOPICS[key]
    avail = join(sort!(collect(keys(_PALETTE_HELP_TOPICS))), ", ")
    throw(ArgumentError("unknown help topic $(repr(topic)) (available: $avail)"))
end
