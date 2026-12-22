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
    _clear_lab_cache!()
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
        entry = Dict{String, Any}("root" => key_str, "digest" => Pharos.digest(g), "files" => length(g.files),
                                       "reparsed_paths" => copy(g.last["reparsed_paths"]), "seconds" => g.last["seconds"])
        if haskey(g.last, "neurallsp")
            nl = g.last["neurallsp"]
            entry["neurallsp"] = Dict{String, Any}(
                "ok" => nl.ok,
                "error_count" => nl.error_count,
                "warning_count" => nl.warning_count,
                "hint_count" => nl.hint_count,
                "elapsed_ms" => nl.elapsed_ms,
            )
        end
        push!(cited, entry)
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

refresh_active_codegraph!(g::Pharos.CodeGraph; files=nothing, full::Bool=false) = Pharos.refresh!(g; files, full)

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
    target = isempty(sf) ? Pharos._normroot(g.root) : Pharos._norm_posix_path(joinpath(Pharos._normroot(g.root), sf))
    spec = Pharos._validate_target(target)
    key = spec.is_single_file ? spec.abs_target : spec.root
    CODE_GRAPHS[key] = g
    ACTIVE_CODEGRAPH_ROOT[] = key
    return codegraph(key)
end

codegraph!() = default_codegraph_root()

"""
    use_codegraph!(g_or_root) -> Pharos.CodeGraph
    use_codegraph!(nothing) -> Nothing

Alias for `codegraph!`: binds an external `CodeGraph` or root path as the active session
graph so parameterless `Api.definitions`/`Api.callers` resolve against it.
"""
const use_codegraph! = codegraph!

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

"""
    Palette.sniper_tests(root=default; base_ref=nothing, head_ref="HEAD", changed_files=nothing, max_depth=4, max_blast_ratio=0.40, probe_dir=...)
    Api.sniper_tests(...)

Compute a fail-closed impact-directed verification plan (`mode === :sniper` or `:full`)
from git diff hunks or explicit `changed_files`.
"""
sniper_tests(; graph=nothing, root=nothing, kwargs...) =
    _timed_op("pharos.sniper_tests", () -> Pharos.sniper_tests(_resolve_query_graph(graph, root); kwargs...))
sniper_tests(root::AbstractString; kwargs...) =
    _timed_op("pharos.sniper_tests", () -> Pharos.sniper_tests(String(root); kwargs...))
sniper_tests(g::Pharos.CodeGraph; kwargs...) =
    _timed_op("pharos.sniper_tests", () -> Pharos.sniper_tests(g; kwargs...))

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

oss_hygiene_scan(; root=nothing, exclude=Pharos.DEFAULT_EXCLUDE) =
    _timed_op("pharos.oss_hygiene_scan", () -> Pharos.oss_hygiene_scan(something(root, default_codegraph_root()); exclude=exclude))
oss_hygiene_scan(root::AbstractString; exclude=Pharos.DEFAULT_EXCLUDE) =
    _timed_op("pharos.oss_hygiene_scan", () -> Pharos.oss_hygiene_scan(root; exclude=exclude))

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

function _render_lab_help_topic(title::String, syms::Tuple{Vararg{Symbol}})::String
    io = IOBuffer()
    println(io, title, ":")
    for s in syms
        rec = get(_LAB_RECIPES, s, nothing)
        if rec !== nothing
            println(io, "  ", rec[1], "  — ", rec[2])
        else
            println(io, "  Api.", s, "(...)")
        end
    end
    return String(take!(io))
end

const _HELP_TOOLS_SYMS = (
    :pin, :map_budgeted, :bench, :bench_compare, :alloc_breakdown,
    :inspect_ir, :inspect_ircode, :inspect_effects, :certify_kernel, :warntype_summary,
    :use_codegraph!, :pharos_impact, :find_callers_across, :dupes, :definitions, :patch_file,
    :sandbox_eval, :pkg_test, :revival_summary_mode!, :prune_completed_processes!,
    :clear_scratch!, :reinclude_module!, :reset_bindings!,
    :checkpoint!, :checkpoints, :diff_checkpoint, :restore_checkpoint!, :drop_checkpoint!,
    :branch!, :branches, :switch_branch!, :diff_branch, :counterfactual_eval, :merge_branch!, :drop_branch!,
    :scan_certifier, :perturb_certifier!, :render_certified_report, :verify_certified_report,
    :slice, :outline, :bump_read_epoch!, :digest_test_output, :digest_stacktrace, :digest_lean_errors,
    :lean_preflight, :lean_seam_audit, :lean_extract_cone, :lean_verify_axioms_log,
    :find_text, :find_files,
    :warm_neurallsp!, :lint, :promote, :tools,
)

const _HELP_JOBS_SYMS = (
    :sandbox_eval, :pkg_test, :spawn_job, :poll_job, :read_job_log, :wait_job, :kill_job, :list_jobs,
)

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
)

"""
    Palette.help(topic=nothing) -> String
    Api.help(topic=nothing) -> String

Return concise documentation for a Palette topic (e.g. `Palette.help(:Pharos)`),
a live `Api.lab` tool/bucket/query (e.g. `Api.help(:locate)`), or list available
help topics when called with no arguments.
"""
function help(topic::Union{Nothing, Symbol, AbstractString, Module, Function}=nothing)
    if topic === nothing
        return """
        Palette.help(topic) — available topics: :Pharos, :contexts, :tools, :jobs
        Example: Palette.help(:Pharos) or Api.help(:locate)
        Tip: use Api.lab() (pocket card), Api.lab("query") (live search), or Api.lab(:sym) (signature + recipe).
        """
    end
    if topic isa Function
        return lab(topic)
    end
    raw_str = strip(String(topic isa Module ? nameof(topic) : topic))
    key = Symbol(lowercase(raw_str))
    key === :tools && return _render_lab_help_topic("Palette Session & Code Tools", _HELP_TOOLS_SYMS)
    key === :jobs && return _render_lab_help_topic("Palette Async Detached Background Jobs & Subprocess Isolation", _HELP_JOBS_SYMS)
    haskey(_PALETTE_HELP_TOPICS, key) && return _PALETTE_HELP_TOPICS[key]

    # R2 fallthrough: resolve exact lab tool, bucket, recipe, or non-empty search match
    if !isempty(raw_str)
        entries = _lab_index()
        sym_exact = Symbol(raw_str)
        sym_exact in _LAB_BUCKETS && return _lab_bucket_card(sym_exact, entries)
        lq = lowercase(raw_str)
        idx = findfirst(e -> e.name === sym_exact || lowercase(string(e.name)) == lq || lowercase(string(e.name)) == "@" * lq, entries)
        idx !== nothing && return _lab_tool_card(entries[idx])
        haskey(_LAB_RECIPES, sym_exact) && return lab(sym_exact)
        search_res = _lab_search(raw_str, entries)
        startswith(search_res, "Palette Lab search") && return search_res
    end

    avail = join(sort!(Symbol[:contexts, :jobs, :pharos, :tools]), ", ")
    throw(ArgumentError("unknown help topic $(repr(topic)) (available: $avail; or search live tools with Api.lab($(repr(string(topic)))))"))
end

#==============================================================================
Wave 9C: Zero-Bloat, Zero-Drift Self-Discovery (`Api.lab`)
==============================================================================#

struct LabEntry
    name::Symbol
    bucket::Symbol
    kind::Symbol
    signatures::Vector{String}
    summary::String
    doc::String
    recipe::String
    gotcha::String
    tags::Vector{String}
end

const _LAB_BUCKETS = (:code, :perf, :branch, :oracle, :lab)

const _LAB_BUCKET_TITLES = Dict{Symbol, String}(
    :code   => "Pharos code graph, AST/callers/impact, dupes & atomic edits",
    :perf   => "Benchmarks, allocations, IR/effects/LLVM certifier & X-Ray",
    :branch => "Counterfactual HAMT branches & structural CoW checkpoints",
    :oracle => "Execution contexts, reference oracles, sandboxes & reloads",
    :lab    => "Pins, mmap, background jobs, promoted tools & session utilities",
)

const _LAB_FLAGSHIPS = Dict{Symbol, Vector{Symbol}}(
    :code   => [:definitions, :callers, :pharos_impact, :dupes, :patch_file],
    :perf   => [:bench_compare, :alloc_breakdown, :inspect_ir, :certify_kernel, :xray],
    :branch => [:branch!, :counterfactual_eval, :diff_branch, :merge_branch!, :checkpoint!],
    :oracle => [:context!, :reference!, :with_reference, :sandbox_eval, :pkg_test],
    :lab    => [:pin, :bind_mmap, :spawn_job, :poll_job, :promote, :version],
)

const _LAB_CURATED_BUCKETS = Dict{Symbol, Symbol}(
    # :code
    :Pharos => :code, :codegraph => :code, :codegraph! => :code, :use_codegraph! => :code,
    :codegraphs => :code, :refresh! => :code, :definitions => :code, :callers => :code,
    :locate => :code, :references => :code, :grep_defs => :code, :audit_structs => :code,
    :find_duplicates => :code, :dupes => :code, :fields => :code, :callgraph => :code,
    :pharos_impact => :code, :format_impact => :code, :find_callers_across => :code,
    :sniper_tests => :code, :workspace_git_board => :code,
    :gguf_kv => :code, :gguf_summary => :code,
    :find_text => :code, :find_files => :code,
    :check_files => :code, :patch_file => :code, :summary => :code,
    :neurallsp_available => :code, :warm_neurallsp! => :code, :lint => :code, :lint_on_refresh => :code, :lint_file => :code, :lint_project => :code,
    :lean_codegraph => :code, :lean_cone => :code, :lean_decompile => :code, :lean_twins => :code, :lean_hubs => :code,
    :lean_trust_audit => :code, :lean_preflight => :code, :lean_seam_audit => :code, :lean_extract_cone => :code, :lean_verify_axioms_log => :code,
    :slice => :code, :outline => :code, :bump_read_epoch! => :code, :read_epoch => :code,
    :digest_test_output => :code, :digest_stacktrace => :code, :digest_lean_errors => :code,
    # :perf
    :bench => :perf, :bench_compare => :perf, Symbol("@bench") => :perf,
    Symbol("@alloc_barrier") => :perf, :alloc_breakdown => :perf,
    :warntype_summary => :perf, :warntype_summary_call => :perf,
    :inspect_ir => :perf, :inspect_ircode => :perf, :inspect_effects => :perf,
    :certify_kernel => :perf, :xray => :perf, :costs => :perf,
    :set_blas_threads! => :perf, :get_blas_threads => :perf,
    :fitness_report => :perf, :telemetry_path => :perf, :safe_summarysize => :perf,
    # :branch
    :branch! => :branch, :branches => :branch, :active_branch => :branch,
    :switch_branch! => :branch, :diff_branch => :branch, :counterfactual_eval => :branch,
    :merge_branch! => :branch, :drop_branch! => :branch, :omniscient => :branch,
    :checkpoint => :branch, :checkpoints => :branch, :forget_checkpoint => :branch,
    :checkpoint! => :branch, :diff_checkpoint => :branch, :restore_checkpoint! => :branch,
    :drop_checkpoint! => :branch,
    # :oracle
    :context! => :oracle, :reference! => :oracle, :forget_reference! => :oracle,
    :with_reference => :oracle, :sandbox_eval => :oracle, :pkg_test => :oracle,
    :eval_isolated => :oracle, :isolate_module => :oracle, :reset_sandbox_module! => :oracle,
    :sandbox_modules => :oracle, :reinclude_module! => :oracle, :reload_methods! => :oracle,
    :reset_bindings! => :oracle, :ephemeral! => :oracle, :unephemeral! => :oracle,
    :ephemerals => :oracle, Symbol("@ephemeral") => :oracle, :stress => :oracle,
    :physics_warp => :oracle, :orceincore_available => :oracle,
    :scan_certifier => :oracle, :perturb_certifier! => :oracle,
    :render_certified_report => :oracle, :verify_certified_report => :oracle,
    # :lab
    :lab => :lab, :help => :lab, :version => :lab, :pin => :lab, :unpin => :lab,
    :pinned => :lab, :bind_mmap => :lab, :map_budgeted => :lab,
    :pin_cache! => :lab, :get_cache => :lab, :cache_get! => :lab, :clear_cache! => :lab,
    :spawn_job => :lab, :poll_job => :lab, :read_job_log => :lab, :kill_job => :lab,
    :wait_job => :lab, :list_jobs => :lab, :jobs => :lab, :taskinfo => :lab,
    :promote => :lab, :tools => :lab, :trust => :lab, :output => :lab,
    :provenance => :lab, :changes => :lab, :reloads => :lab, :revival => :lab,
    :revival_mode => :lab, :revival_mode! => :lab, :revival_summary_mode => :lab,
    :revival_summary_mode! => :lab, :materialize_revival! => :lab,
    :prune_completed_processes! => :lab, :scratch_dir => :lab, :jobs_dir => :lab,
    :clear_scratch! => :lab, :host_command => :lab, :host_command_poll => :lab,
    :host_command_wait => :lab, :host_command_cancel => :lab, :host_jobs => :lab,
    :host_commands => :lab, :fs_digest => :lab, :bash => :lab, :sh_quote => :lab,
    :sh_timeout => :lab, :read_artifact => :lab, :environment => :lab,
    :world => :lab, :worldinfo => :lab, :depot_mode => :lab, :enable_shared_depot! => :lab,
    :serve_unix_socket => :lab, :stop! => :lab, :private_lab_root => :lab,
    :check_private_isolation => :lab, :configure_private_lab! => :lab,
    :request_capability => :lab, :host_request => :lab, :runtime => :lab, :rlm => :lab,
    :eye_status => :lab, :eye_clipboard_safe => :lab, :eye_capture => :lab,
    :eye_windows => :lab, :eye_focus => :lab, :eye_grid => :lab,
    :eye_tree => :lab, :eye_find => :lab, :eye_center => :lab, :eye_diff => :lab,
    :eye_act => :lab, :eye_connect! => :lab, :eye_disconnect! => :lab,
    :eye_last_capture_sha256 => :lab,
)

const _LAB_DOC_ALIASES = Dict{Symbol, Symbol}(
    :promote => :promote_tool,
    :tools => :tool_index,
    :trust => :trust_request,
    :environment => :package_environment,
    :provenance => :binding_provenance,
    :changes => :changes_since_ack,
    :bash => :run_bash,
    :jobs => :task_observations,
    :taskinfo => :task_observation,
    :pharos_impact => :impact,
    :refresh! => :refresh_active_codegraph!,
)

const _LAB_RECIPES = Dict{Symbol, Tuple{String, String}}(
    :lab => (
        "Api.lab() | Api.lab(\"alloc\") | Api.lab(:certify_kernel)",
        "Never throws on unknown queries; auto-syncs with live Api exports & promoted tools.",
    ),
    :use_codegraph! => (
        "g = Api.use_codegraph!(\"/path/to/repo\")",
        "Bind external repo root first so parameterless Api.definitions/callers don't default to WORKSPACE_ROOT.",
    ),
    :codegraph => (
        "g = Api.codegraph(\"/path/to/repo\")",
        "Loads warm disk cache in milliseconds; pass use_cache=false to force a cold rebuild.",
    ),
    :definitions => (
        "Api.definitions(\"fn_name\"; root=\"/path/to/repo\", snippet_lines=8)",
        "Defaults to exact match; pass match=:substring or use Api.grep_defs(r\"pat\") for regex.",
    ),
    :callers => (
        "Api.callers(\"fn_name\"; root=\"/path/to/repo\")",
        "Bind external repo with Api.use_codegraph!(path) or pass root=... to query outside workspace.",
    ),
    :pharos_impact => (
        "res = Api.pharos_impact(\"fn_name\"; max_depth=3); println(Api.format_impact(res))",
        "timeout_s clamps safely at 86400s; pass all=true to avoid default truncation.",
    ),
    :sniper_tests => (
        "plan = Api.sniper_tests(root; base_ref=\"HEAD~1\", head_ref=\"HEAD\")",
        "Fail-closed impact test selector; escalates to :full on critical files, macro/@eval/struct edits, parse errors, or >40% blast ratio.",
    ),
    :dupes => (
        "Api.dupes(; root=\"/path/to/repo\", min_copies=2)",
        "Reports both duplicate symbol definitions (including @enum) and identical-file SHA-256 clones.",
    ),
    :grep_defs => (
        "Api.grep_defs(r\"^eval_\"; root=\"/path/to/repo\", exts=(\".jl\", \".rs\"))",
        "Searches parsed AST definitions across Julia, Rust, Python, and WGSL (not comments/strings).",
    ),
    :patch_file => (
        "Api.patch_file(path, old_exact, new_exact; dry_run=false, check_syntax=true)",
        "Fails closed if old_exact matches 0 or >1 times; auto-refreshes active Pharos graph on write.",
    ),
    :check_files => (
        "Api.check_files([\"src/a.jl\", \"src/b.jl\"])",
        "Parses Julia syntax via Meta.parseall and incrementally refreshes those files in Pharos.",
    ),
    :workspace_git_board => (
        "board = Api.workspace_git_board([root1, root2])",
        "Reports git/worktree status, branch, HEAD, dirty counts, and ahead/behind across roots.",
    ),
    :gguf_kv => (
        "tpl = Api.gguf_kv(\"/path/to/model.gguf\", \"tokenizer.chat_template\")",
        "Streams only the GGUF header without loading tensors; returns `default` when key is absent.",
    ),
    :gguf_summary => (
        "info = Api.gguf_summary(\"/path/to/model.gguf\")",
        "Streams GGUF magic/version/KV metadata in milliseconds without allocating vocab arrays or reading tensors.",
    ),
    :bench => (
        "Api.bench(f, x, y; warmup=2, samples=11)",
        "Use Api.bench_compare for interleaved A/B timing + semantic parity gating.",
    ),
    :bench_compare => (
        "Api.bench_compare(f_old, f_new, x; samples=21, check_parity=true, rtol=:auto)",
        "Defaults to exact parity (0.0); pass atol=:auto / rtol=:auto for Float32/Float64 scaling, and mutate_reset=() -> copyto!(x, x0) for in-place kernels.",
    ),
    :alloc_breakdown => (
        "Api.alloc_breakdown(f, x; warmup=1)",
        "Measures post-warmup @allocated via a typed function barrier (zero global-binding noise).",
    ),
    :inspect_ir => (
        "println(Api.inspect_ir(f, (Vector{Float64},); llvm=true).summary)",
        "Pass llvm=true to certify FP-SIMD, FMA, GC allocs, vector.memcheck, and unverified callees.",
    ),
    :certify_kernel => (
        "Api.certify_kernel(f, (Vector{Float64},), x; allow_any=false, allow_alloc=false, allow_mut=false)",
        "Argument 2 is a type tuple Tuple{...} or (T1, T2); pass allow_mut=true for in-place kernels.",
    ),
    :scan_certifier => (
        "Api.scan_certifier(\"certify_foo.jl\")",
        "Zero-dep Meta.parseall AST scan listing _check pins, @assert, tolerance literals, RNG hazards, and formatters.",
    ),
    :perturb_certifier! => (
        "Api.perturb_certifier!(\"certify_foo.jl\"; max_mutants=8, confirm_subprocess=true)",
        "Never modifies the original file; synthesizes AST pin-invert/relop-flip/bound-perturb mutants in a temp copy and runs isolated modules.",
    ),
    :render_certified_report => (
        "Api.render_certified_report(\"val={{cert:x_lo}} ({{cert:meta.receipt_sha256}})\", Dict(\"x_lo\" => \"0.811278\"))",
        "Fail-closed: throws ArgumentError on any unknown {{cert:...}} token and seals tokens with a deterministic SHA-256 receipt.",
    ),
    :verify_certified_report => (
        "Api.verify_certified_report(template, actual_md, tokens)",
        "Re-renders canonically from tokens and reports exact line number on even a 1-ULP manual Markdown edit.",
    ),
    :lean_codegraph => (
        "g = Api.lean_codegraph(\"/path/to/lean_dir\"); Api.lean_hubs(g); Api.lean_cone(g, \"v827334\")",
        "Zero-dep Lean 4 proof-graph + Mathlib-anchor fingerprint decompiler; import-cone scoped for zero false cross-module cycles.",
    ),
    :lean_cone => (
        "Api.lean_cone(g, \"v827334\")",
        "Returns minimal transitive dependency cone, axiom/sorry/noncomputable/classical counts, and unindexed external w*/v* frontier.",
    ),
    :lean_decompile => (
        "Api.lean_decompile(g, \"w988133\")",
        "Zero-cheating semantic archetype prediction using only un-obfuscated Mathlib anchors, structure fields, and graph shape.",
    ),
    :lean_twins => (
        "Api.lean_twins(g; min_cosine=0.92, limit=10)",
        "Finds cross-module structurally isomorphic obfuscated declarations via 14-D fingerprint cosine similarity.",
    ),
    :lean_hubs => (
        "Api.lean_hubs(g; limit=10)",
        "Ranks highest in-degree Lean declarations with module, line, topological depth, and predicted archetype.",
    ),
    :lean_trust_audit => (
        "Api.lean_trust_audit(\"/path/to/src\"; roots=[\"Statements.Main\"])",
        "Streaming O(1)-file-RAM scanner (~195k lines/s) for axiom/sorry/admit/unsafe/native_decide/extern + exact transitive import cone.",
    ),
    :lean_preflight => (
        "Api.lean_preflight(\"/path/to/file_or_dir\"; warn_lines=1500, error_lines=2200)",
        "Sub-50ms local Lean 4 static pre-flight catching LP01-LP09 (banned v4.34 idioms, letI on Prop, open Quotient, @[reducible] whnf traps, monolith caps, unusedSimpArgs).",
    ),
    :lean_seam_audit => (
        "Api.lean_seam_audit(\"/path/to/dir\"; targets=[\"Main\"], require_imports=[\"Core\"], require_anchors=[\"A.res\"])",
        "Anti-decoupling & anti-stub gate verifying transitive imports, shared carrier anchors, and zero trivial stubs (Fin 1, Unit, liftMap:=id, G0:=0).",
    ),
    :lean_extract_cone => (
        "Api.lean_extract_cone(dir, [\"P.M92681\"]; subtract=[\"P.M32461\"], renames_tsv=\"renames.tsv\", buckets_only=true, cache_path=\"g.jls\")",
        "Topological set-diff cone extractor emitting <=1500L parallel cleanroom split buckets + Rosetta-annotated signatures with stripped proof bodies.",
    ),
    :lean_verify_axioms_log => (
        "Api.lean_verify_axioms_log(raw_stdout; require_theorems=[\"MyNs.mainThm\"])",
        "Multiline-safe verifier for Lean 4 `#print axioms` logs; fails closed on sorryAx, custom axioms, wrapped-list truncation, or missing theorems.",
    ),
    :digest_lean_errors => (
        "Api.digest_lean_errors(raw_lake_log; max_bytes=2000)",
        "Collapses 56-70 KB raw Lean/lake build error logs into <=2 KB deduplicated root-cause tables + batched unusedSimpArgs warnings (35x-65x smaller).",
    ),
    :slice => (
        "res = Api.slice(\"src/foo.jl\", :my_fn; if_none_match=prev_etag, force=false)",
        "AST symbol slicer (8x-29x smaller than read_file); compaction-safe ETag only returns unchanged=true when caller supplies matching if_none_match.",
    ),
    :outline => (
        "Api.outline(\"src/foo.jl\")",
        "1-line-per-symbol table of contents (#Lstart-Lend + signature) via zero-dep Base.JuliaSyntax.",
    ),
    :bump_read_epoch! => (
        "Api.bump_read_epoch!()",
        "Advances the session read epoch after context compaction/rewind so prior Api.slice ETags force full re-emission.",
    ),
    :digest_test_output => (
        "Api.digest_test_output(raw_log; repo_root=\"/path/to/repo\")",
        "Compresses verbose Pkg.test()/certifier output into a 3-line PASS receipt or workspace-only FAIL card (10x-103x smaller).",
    ),
    :digest_stacktrace => (
        "Api.digest_stacktrace(raw_err; repo_root=\"/path/to/repo\")",
        "Strips noisy Julia stdlib/Base/Pkg stack frames and keeps workspace frames + exact omission count.",
    ),
    :warm_neurallsp! => (
        "Api.warm_neurallsp!(; path=nothing)",
        "Warm-loads optional NeuralLSP once in-process (auto-detecting LOAD_PATH, PALETTE_NEURALLSP_PATH, or sibling NeuralLSP) for sub-50ms lints.",
    ),
    :warntype_summary => (
        "Api.warntype_summary(f, x)",
        "Compact Type/Union/Any inference check without dumping 300 lines of raw @code_warntype.",
    ),
    :xray => (
        "Api.xray(call_num)",
        "Splits compile/GC/run time and shows dispatch/memo/reference traces when run under those contexts.",
    ),
    :branch! => (
        "Api.branch!(:hyp; switch=true)",
        "O(1) structural fork over Merkle HAMT; Treg Laws 1 & 4 block mutation of protected modules.",
    ),
    :counterfactual_eval => (
        "Api.counterfactual_eval(:hyp, \"x = 42; x + 1\"; keep=false)",
        "Runs isolated on branch :hyp and restores active branch automatically; keep=false discards :hyp.",
    ),
    :merge_branch! => (
        "Api.merge_branch!(:hyp; dry_run=true)",
        "Defaults to dry_run=true; inspect conflicts first, then pass dry_run=false to commit explicitly.",
    ),
    :checkpoint! => (
        "Api.checkpoint!(:before_edit)",
        "In-memory CoW workspace binding snapshot; use Api.restore_checkpoint!(:before_edit) to roll back.",
    ),
    :restore_checkpoint! => (
        "Api.restore_checkpoint!(:before_edit)",
        "Restores workspace bindings to a named checkpoint; does not revert files on disk.",
    ),
    :context! => (
        "Api.context!(\"traced\")  # or Api.context!(nothing) to clear",
        "Session default applies from the next call on and is not saved across kernel revival.",
    ),
    :reference! => (
        "Api.reference!(fast_fn, Tuple{Vector{Float64}}, ref_fn)",
        "Uses a thread-safe OverlayMethodTable (zero global method piracy); activate via context=\"reference\" or Api.with_reference.",
    ),
    :with_reference => (
        "Api.with_reference(fast_fn, x)",
        "Invokes registered reference overlay for one call without setting a session context.",
    ),
    :sandbox_eval => (
        "Api.sandbox_eval(\"using Test; @test 1+1==2\"; nthreads=1, timeout_s=30.0)",
        "Runs in a fresh isolated Julia subprocess; pass project=dir to test against a specific Project.toml.",
    ),
    :pkg_test => (
        "Api.pkg_test(\"/path/to/Pkg\"; offline=true, max_threads=1, timeout_s=600)",
        "Runs Pkg.test() in an isolated bounded subprocess with offline=true by default.",
    ),
    :reinclude_module! => (
        "M = Api.reinclude_module!(\"/path/to/Mod.jl\")",
        "Loads into a fresh PaletteSandbox_* container so struct redefinitions never clash with Main.",
    ),
    :eval_isolated => (
        "Api.eval_isolated(\"f(x)=x+1\"; entry=:f, args=(41,))",
        "Uses Base.invokelatest automatically so newly defined methods avoid Julia 1.12 world-age errors.",
    ),
    :pin => (
        "Api.pin(() -> load_data(), :dataset; lazy=true)",
        "Zero-byte snapshot recipe: skips serializing large data and rebuilds cleanly on revival.",
    ),
    :bind_mmap => (
        "Api.bind_mmap(:W, \"/path/weights.bin\", Float32, (1024, 768))",
        "Read-only mmap binding survives revival as tiny metadata with zero snapshot bloat.",
    ),
    :spawn_job => (
        "j = Api.spawn_job(`julia -t1 script.jl`; name=\"eval\"); Api.poll_job(j.id)",
        "Detached background job survives turn timeouts; read logs via Api.read_job_log(j.id; tail_lines=40).",
    ),
    :poll_job => (
        "Api.poll_job(job_id; tail_lines=20)",
        "Non-blocking status + log tail check; use Api.wait_job(job_id; timeout_s=30) to block boundedly.",
    ),
    :promote => (
        "Api.promote(:my_helper)",
        "Requires 3 successful calls using current definition and zero captured session globals.",
    ),
    :tools => (
        "Api.tools()",
        "Lists verified project (.palette/tools) and trusted tools without loading their code until first call.",
    ),
    :version => (
        "Api.version()",
        "Reports loaded Palette version/HEAD and warns if workspace Palette/src has server-vs-source skew.",
    ),
    :orceincore_available => (
        "Api.orceincore_available() || @warn \"Run `using OrceinCore` to enable Stage-6 extensions\"",
        "Returns false with zero overhead until `using OrceinCore` loads PaletteOrceinCoreExt.",
    ),
    :omniscient => (
        "Api.omniscient(tape, step_fn, ctx, n_steps; rng=nothing)  # or @omniscient / Api.omniscient(:when_first, ...)",
        "Optional weakdep hook: requires `using OrceinCore`; returns a clean load hint when OrceinCore is unloaded.",
    ),
    :physics_warp => (
        "Api.physics_warp(:rounding_microscope, f, args...)  # or @physics_warp :nan_birth_cert f(x)",
        "Optional weakdep hook: requires `using OrceinCore`; returns a clean load hint when OrceinCore is unloaded.",
    ),
    :neurallsp_available => (
        "Api.neurallsp_available() || @warn \"Run `using NeuralLSP` to enable automatic refresh diagnostics\"",
        "Returns false with zero overhead until `using NeuralLSP` loads PaletteNeuralLSPExt.",
    ),
    :lint => (
        "Api.lint(\"src/foo.jl\")  # or Api.lint(\"path/to/repo\")",
        "1-liner NeuralLSP dispatcher: runs lint_file on a file or lint_project on a directory (graceful hint when NeuralLSP is unloaded).",
    ),
    :lint_on_refresh => (
        "Api.lint_on_refresh([\"src/foo.jl\"]; target=\"pharos_refresh\")",
        "Optional weakdep hook: automatically triggered on Pharos.refresh! & Api.patch_file when NeuralLSP is loaded.",
    ),
    :lint_file => (
        "Api.lint_file(\"src/foo.jl\")",
        "Optional weakdep hook: runs NeuralLSP.lint_file when NeuralLSP is loaded.",
    ),
    :lint_project => (
        "res = Api.lint_project(\"path/to/repo\"); (res.report.ok, length(res.report.diagnostics), res.per_file_ms)",
        "Optional weakdep hook: runs NeuralLSP.lint_project when NeuralLSP is loaded; returns NamedTuple (report::LintReport, per_file_ms::Vector{Pair{String,Float64}}).",
    ),
    :ffi => (
        "lib = \"/path/to/libkernel.so\"; c_fn(x::Float64) = @ccall lib.my_fn(x::Cdouble)::Cdouble; Api.compare(ref_fn, c_fn, [0.0, 1.0, -3.5]; atol=1e-12)",
        "Polyglot FFI & differential oracle recipe: build Rust (`rustc --crate-type cdylib -O`) or C (`cc -O3 -shared -fPIC`), call zero-overhead via `@ccall`, and fuzz parity against a pure-Julia oracle with `Api.compare` + `Api.xray`.",
    ),
    :export_state => (
        "res = Api.export_state(\"state.json\")  # structural JSON + per-binding SHA-256",
        "Export user workspace bindings with schema `palette.state.v1` and SHA-256 verification digests for cross-version migration.",
    ),
    :revive_verified => (
        "Api.revive_verified(\"state.json\")  # verifies SHA-256 digests before restoring",
        "Restore bindings exported by `Api.export_state`, reporting exact `restored`, `skipped`, `failed`, and `digest_mismatch`.",
    ),
    :sandbox_env => (
        "Api.sandbox_env(\"/path/to/PkgA\", \"/path/to/PkgB\"; code=\"using PkgA; println(1)\")",
        "Run code or a closure in an ephemeral temp-dir Pkg environment pointing at local worktrees without mutating any repo's Project.toml/Manifest.toml.",
    ),
    :diff_api => (
        "Api.diff_api(\"/path/to/worktree_a\", \"/path/to/worktree_b\")",
        "AST-level Pharos diff of added/removed exports, defs, changed struct fields, and caller deltas across two directories/worktrees.",
    ),
    :preflight => (
        "Api.preflight(my_kernel, Tuple{SubArray{Float32,1,Vector{Float32},Tuple{UnitRange{Int}},true}})",
        "1-second dispatch & concreteness check (`hasmethod` + `which` + `code_typed`) catching MethodError on views or abstract returns before long runs.",
    ),
    :sys_pulse => (
        "Api.sys_pulse(; query_gpu=false)",
        "Pure-Julia /proc/self/status + /proc/swaps memory telemetry (rss_mib, hwm_mib, swap_mib, physical_swap_mib) + optional GPU VRAM.",
    ),
    :mem_guard => (
        "Api.mem_guard(; max_rss_gib=14.0, max_vram_gib=6.5, require_zero_swap=true)",
        "Check live RSS, physical swap, and optional GPU VRAM against safety ceilings.",
    ),
    :gate_receipt => (
        "Api.gate_receipt(; tests=(pass=100, fail=0), lint=(0,0,0), paths=[\"src/foo.jl\"])",
        "Auto-stamped verification receipt carrying Julia VERSION, git HEAD/branch/dirty, RSS/swap, and per-file SHA-256s.",
    ),
    :find_text => (
        "Api.find_text(root, r\"pattern\"; exts=[\".jl\", \".md\"], max_hits=20, max_file_bytes=2_000_000, context=0, timeout_s=30.0)",
        "Bounded, symlink-safe plain-text/regex search over arbitrary trees with UTF-8 safe truncation and hard hit/byte/timeout caps.",
    ),
    :find_files => (
        "Api.find_files(root, r\"\\.jl\$\"; max=50, timeout_s=30.0)",
        "Bounded, symlink-safe file path search over arbitrary directory trees with hit and timeout caps.",
    ),
    :eye_status => (
        "Api.eye_status()",
        "Inspect desktop session, capture/portal/AT-SPI2/dialog/clipboard backends, and M1 read-only safety mode.",
    ),
    :eye_clipboard_safe => (
        "Api.eye_clipboard_safe()",
        "Fail-closed clipboard MIME check before any text injection.",
    ),
    :eye_capture => (
        "cap = Api.eye_capture(; raw=true, mode=:fullscreen, redact_rects=NTuple{4,Int}[], grid_out=\"\", grid_step=100)",
        "Capture PNG + raw RGBA screenshot with optional redaction rects, coordinate grid overlay, and cached SHA-256 digest.",
    ),
    :eye_windows => (
        "Api.eye_windows()",
        "List KWin desktop windows with id, caption, resource_class, geometry, active, and minimized state.",
    ),
    :eye_focus => (
        "Api.eye_focus(\"Firefox\"; capture_sha256=cap.sha256, confirm=:dry_run)",
        "Deterministically focus a window matching query via eye_act(:focus), inheriting all fail-closed safety rails.",
    ),
    :eye_grid => (
        "Api.eye_grid(cap; out_path=\"\", step=100)",
        "Overlay a coordinate grid onto a screenshot PNG (defaults to <stem>_grid.png alongside input).",
    ),
    :eye_tree => (
        "t = Api.eye_tree(; app=\"\", max_depth=3, max_nodes=256)",
        "Snapshot AT-SPI2 accessibility tree apps and widget screen extents.",
    ),
    :eye_find => (
        "Api.eye_find(\"Submit\"; role=\"button\", include_sensitive=false, tree=t)",
        "Deterministic exact > prefix > substring widget search; excludes sensitive password fields by default.",
    ),
    :eye_center => (
        "x, y = Api.eye_center(node)",
        "Compute screen center (x + w ÷ 2, y + h ÷ 2) for an EyeNode.",
    ),
    :eye_diff => (
        "Api.eye_diff(cap1, cap2; threshold=8)",
        "Zero-alloc pure-Julia RGBA pixel diff over mmap-backed captures returning changed_pixels and 0-indexed bbox.",
    ),
    :eye_act => (
        "Api.eye_act(:click; x=100, y=200, capture_sha256=cap.sha256, reason=\"...\", confirm=:dry_run)",
        "Fail-closed input dispatch: requires armed=true + PALETTE_EYE_WRITES=1 (unless :dry_run) and 64-hex capture_sha256.",
    ),
    :eye_connect! => (
        "Api.eye_connect!(; armed=false, confirm=:dry_run, ledger_path=\"\")",
        "Start persistent palette-eye serve NDJSON daemon for sub-5ms sequential eye_act calls.",
    ),
    :eye_disconnect! => (
        "Api.eye_disconnect!()",
        "Stop persistent palette-eye serve NDJSON daemon cleanly.",
    ),
    :eye_last_capture_sha256 => (
        "Api.eye_last_capture_sha256()",
        "Return SHA-256 digest cached by the most recent eye_capture call.",
    ),
)

const _LAB_SYNONYMS = Dict{String, Vector{String}}(
    "orcein" => ["orceincore_available", "omniscient", "physics_warp"],
    "omniscient" => ["omniscient", "orceincore_available", "branch!", "counterfactual_eval"],
    "warp" => ["physics_warp", "orceincore_available", "reference!"],
    "nan" => ["physics_warp"],
    "interval" => ["physics_warp"],
    "blame" => ["omniscient", "branch!"],
    "alloc" => ["alloc", "heap", "gc", "bytes", "zero", "alloc_breakdown", "alloc_barrier", "certify_kernel"],
    "gc" => ["alloc", "heap", "bytes", "alloc_breakdown", "xray", "costs"],
    "heap" => ["alloc", "alloc_breakdown", "certify_kernel", "safe_summarysize"],
    "profile" => ["bench", "bench_compare", "inspect_ir", "warntype_summary", "xray", "costs"],
    "benchmark" => ["bench", "bench_compare", "alloc_breakdown"],
    "speed" => ["bench", "bench_compare", "inspect_ir", "certify_kernel", "blas"],
    "simd" => ["inspect_ir", "certify_kernel", "inspect_ircode", "llvm"],
    "llvm" => ["inspect_ir", "certify_kernel", "inspect_ircode"],
    "warntype" => ["warntype_summary", "warntype_summary_call", "inspect_ir", "inspect_ircode"],
    "type" => ["warntype_summary", "inspect_ir", "inspect_ircode", "audit_structs", "fields"],
    "effects" => ["inspect_effects", "inspect_ir", "certify_kernel"],
    "git" => ["branch!", "branches", "diff_branch", "merge_branch!", "checkpoint!", "diff_checkpoint"],
    "rollback" => ["restore_checkpoint!", "checkpoint!", "branch!", "switch_branch!", "drop_branch!"],
    "snapshot" => ["checkpoint!", "checkpoints", "restore_checkpoint!", "revival", "pin"],
    "fork" => ["branch!", "counterfactual_eval", "switch_branch!", "merge_branch!"],
    "grep" => ["grep_defs", "definitions", "callers", "locate", "references", "find_text", "find_files"],
    "search" => ["grep_defs", "definitions", "callers", "locate", "references", "find_text", "find_files", "lab"],
    "find" => ["find_text", "find_files", "find_callers_across", "find_duplicates", "locate"],
    "ast" => ["codegraph", "definitions", "callers", "grep_defs", "fields", "callgraph", "pharos_impact", "sniper_tests", "diff_api"],
    "ffi" => ["ffi", "compare", "xray", "patch_file"],
    "ccall" => ["ffi", "compare", "xray"],
    "polyglot" => ["ffi", "patch_file", "codegraph"],
    "revive" => ["export_state", "revive_verified", "revival", "checkpoint!"],
    "sandbox" => ["sandbox_env", "sandbox_eval", "pkg_test"],
    "memory" => ["sys_pulse", "mem_guard", "safe_summarysize", "alloc_breakdown"],
    "receipt" => ["gate_receipt", "sys_pulse", "lint", "render_certified_report", "verify_certified_report"],
    "forge" => ["perturb_certifier!", "scan_certifier", "render_certified_report", "verify_certified_report"],
    "mutant" => ["perturb_certifier!", "scan_certifier", "counterfactual_eval"],
    "drift" => ["verify_certified_report", "render_certified_report", "diff_api"],
    "lean" => ["lean_codegraph", "lean_cone", "lean_decompile", "lean_twins", "lean_hubs", "lean_trust_audit", "lean_preflight", "lean_seam_audit", "lean_extract_cone", "lean_verify_axioms_log", "digest_lean_errors"],
    "ghidra" => ["lean_codegraph", "lean_decompile", "lean_twins", "lean_cone", "lean_trust_audit", "lean_extract_cone"],
    "phidra" => ["lean_extract_cone", "lean_preflight", "lean_seam_audit", "lean_verify_axioms_log", "digest_lean_errors", "lean_codegraph", "lean_trust_audit"],
    "audit" => ["lean_trust_audit", "lean_seam_audit", "lean_preflight", "lean_verify_axioms_log", "audit_structs", "scan_certifier", "lint"],
    "impact" => ["pharos_impact", "format_impact", "sniper_tests", "callers", "find_callers_across", "callgraph"],
    "sniper" => ["sniper_tests", "pharos_impact", "check_files", "pkg_test"],
    "duplicate" => ["dupes", "find_duplicates"],
    "bloat" => ["dupes", "find_duplicates", "audit_structs"],
    "edit" => ["patch_file", "check_files"],
    "syntax" => ["check_files", "patch_file"],
    "reload" => ["reinclude_module!", "reload_methods!", "isolate_module", "reset_bindings!", "reloads"],
    "worldage" => ["eval_isolated", "reinclude_module!", "isolate_module"],
    "test" => ["pkg_test", "sandbox_eval", "certify_kernel", "reference!", "with_reference", "stress"],
    "oracle" => ["reference!", "with_reference", "forget_reference!", "context!", "sandbox_eval"],
    "background" => ["spawn_job", "poll_job", "read_job_log", "wait_job", "kill_job", "list_jobs", "host_command"],
    "async" => ["spawn_job", "poll_job", "jobs", "taskinfo", "host_command"],
    "job" => ["spawn_job", "poll_job", "read_job_log", "wait_job", "kill_job", "list_jobs", "jobs", "host_jobs"],
    "memory" => ["bind_mmap", "ephemeral!", "pin", "safe_summarysize", "alloc_breakdown", "clear_cache!"],
    "rss" => ["bind_mmap", "ephemeral!", "pin", "safe_summarysize", "prune_completed_processes!"],
    "cache" => ["pin_cache!", "get_cache", "cache_get!", "clear_cache!", "codegraph"],
    "thread" => ["set_blas_threads!", "get_blas_threads", "sandbox_eval", "pkg_test"],
    "blas" => ["set_blas_threads!", "get_blas_threads"],
    "shell" => ["bash", "sh_quote", "sh_timeout", "host_command", "stress"],
    "discover" => ["lab", "help", "tools", "version", "worldinfo"],
    "help" => ["lab", "help", "version"],
    "eye" => ["eye_status", "eye_capture", "eye_diff", "eye_windows", "eye_focus", "eye_grid", "eye_tree", "eye_find", "eye_center", "eye_act", "eye_clipboard_safe", "eye_connect!", "eye_disconnect!"],
    "desktop" => ["eye_status", "eye_windows", "eye_focus", "eye_capture", "eye_tree", "eye_find", "eye_act"],
    "screenshot" => ["eye_capture", "eye_grid", "eye_diff", "eye_status"],
    "wayland" => ["eye_status", "eye_capture", "eye_act", "eye_clipboard_safe"],
)

const _LAB_INDEX_CACHE = Ref{Tuple{UInt, Int, String, Vector{LabEntry}}}((UInt(0), -1, "", LabEntry[]))

function _clear_lab_cache!()
    _LAB_INDEX_CACHE[] = (UInt(0), -1, "", LabEntry[])
    return nothing
end

function _lab_extract_doc_from(mod::Module, sym::Symbol)::String
    meta = try
        Base.Docs.meta(mod)
    catch
        return ""
    end
    md = get(meta, Base.Docs.Binding(mod, sym), nothing)
    md === nothing && return ""
    parts = String[]
    for sig in md.order
        d = get(md.docs, sig, nothing)
        d === nothing && continue
        buf = IOBuffer()
        for t in d.text
            print(buf, t)
        end
        s = strip(String(take!(buf)))
        isempty(s) || push!(parts, s)
    end
    return strip(join(parts, "\n\n"))
end

function _lab_docstring(sym::Symbol)::String
    alias = get(_LAB_DOC_ALIASES, sym, sym)
    for (mod, s) in ((Api, sym), (Palette, sym), (Palette, alias), (Pharos, sym), (Pharos, alias))
        isdefined(mod, s) || continue
        d = _lab_extract_doc_from(mod, s)
        isempty(d) || return d
    end
    return ""
end

function _lab_first_summary(doc::String, sym::Symbol, kind::Symbol)::String
    if !isempty(doc)
        # Skip leading indented signature block lines (`    foo(x) -> ...`) to find first prose line
        lines = split(doc, '\n')
        in_sig = true
        for raw in lines
            ln = strip(raw)
            if isempty(ln)
                in_sig = false
                continue
            end
            if in_sig && (startswith(raw, "    ") || startswith(raw, "\t"))
                continue
            end
            in_sig = false
            startswith(ln, "```") && continue
            s = replace(ln, r"\s+" => " ")
            return length(s) > 100 ? first(s, 97) * "..." : s
        end
    end
    kind === :module && return "Palette submodule Api.$(sym)."
    kind === :macro && return "Palette macro $(sym)."
    kind === :tool && return "Promoted workspace/trusted tool."
    return "Live Palette Api.$(sym) helper."
end

function _lab_clean_method_sig(m::Method, sym::Symbol)::String
    raw = sprint(show, m)
    at_idx = findlast(" @ ", raw)
    head = at_idx === nothing ? raw : (first(at_idx) > firstindex(raw) ? raw[1:prevind(raw, first(at_idx))] : "")
    in_idx = findlast(" in ", head)
    head = in_idx === nothing ? head : (first(in_idx) > firstindex(head) ? head[1:prevind(head, first(in_idx))] : "")
    head = replace(head, "Palette.Pharos." => "Pharos.", "Palette.Api." => "Api.", "Palette." => "")
    s = strip(head)
    return startswith(s, string(sym)) ? "Api." * s : s
end

function _lab_signatures(sym::Symbol, @nospecialize(val))::Vector{String}
    s = string(sym)
    if val isa Module
        return String["module Api.$s"]
    elseif startswith(s, "@")
        return String["$s expr  (or Api.$s)"]
    elseif val isa Function
        target_fn = val
        ms = collect(methods(val))
        if length(ms) == 1 && occursin("args...; kwargs...", sprint(show, ms[1]))
            alias = get(_LAB_DOC_ALIASES, sym, sym)
            for (mmod, s_try) in ((Palette, sym), (Palette, alias), (Pharos, sym), (Pharos, alias))
                if isdefined(mmod, s_try)
                    cand = getfield(mmod, s_try)
                    if cand isa Function && cand !== val
                        target_fn = cand
                        break
                    end
                end
            end
        end
        sigs = String[]
        for m in methods(target_fn)
            sig = _lab_clean_method_sig(m, sym)
            sig in sigs || push!(sigs, sig)
            length(sigs) >= 4 && break
        end
        return isempty(sigs) ? String["Api.$s(...)"] : sigs
    end
    return String["Api.$s"]
end

function _lab_classify_bucket(sym::Symbol, doc::String)::Symbol
    curated = get(_LAB_CURATED_BUCKETS, sym, nothing)
    curated !== nothing && return curated
    name = lowercase(string(sym))
    if occursin(r"(?:codegraph|pharos|definition|caller|locate|grep_def|audit_struct|duplicate|dupe|callgraph|impact|check_file|patch_file|field)", name)
        return :code
    elseif occursin(r"(?:bench|alloc|inspect_ir|inspect_effect|certify|warntype|xray|cost|blas|fitness|telemetry|profile|simd)", name)
        return :perf
    elseif occursin(r"(?:branch|counterfactual|checkpoint)", name)
        return :branch
    elseif occursin(r"(?:context|reference|sandbox|pkg_test|eval_isolated|isolate_module|reinclude|reload_method|reset_binding|ephemeral|stress)", name)
        return :oracle
    end
    ldoc = lowercase(doc)
    occursin("pharos", ldoc) && return :code
    occursin("benchmark", ldoc) && return :perf
    occursin("counterfactual", ldoc) && return :branch
    return :lab
end

function _lab_index()::Vector{LabEntry}
    w = Base.get_world_counter()
    ntools = length(TOOL_STUBS)
    ws = WORKSPACE_ROOT[]
    cached = _LAB_INDEX_CACHE[]
    if cached[1] == w && cached[2] == ntools && cached[3] == ws && !isempty(cached[4])
        return cached[4]
    end
    entries = LabEntry[]
    seen = Set{Symbol}()
    for sym in sort!(collect(names(Api; all=true, imported=false)))
        s = string(sym)
        (sym === :Api || sym === :Palette || sym === :eval || sym === :include) && continue
        startswith(s, '#') && continue
        isdefined(Api, sym) || continue
        val = getfield(Api, sym)
        (val isa Function || val isa Module) || continue
        push!(seen, sym)
        kind = val isa Module ? :module : (startswith(s, "@") ? :macro : :function)
        doc = _lab_docstring(sym)
        bucket = _lab_classify_bucket(sym, doc)
        sigs = _lab_signatures(sym, val)
        summary = _lab_first_summary(doc, sym, kind)
        rec, got = get(_LAB_RECIPES, sym, ("", ""))
        tags = String[string(bucket), lowercase(s)]
        push!(entries, LabEntry(sym, bucket, kind, sigs, summary, doc, rec, got, tags))
    end
    # Also surface verified promoted/trusted workspace tools automatically
    tidx = try
        tool_index()
    catch
        Dict{String, Dict{String, Any}}()
    end
    for tname in sort!(collect(keys(tidx)))
        info = tidx[tname]
        get(info, "verified", false) === true || continue
        sym = Symbol(tname)
        sym in seen && continue
        push!(seen, sym)
        doc = String(something(get(info, "doc", ""), ""))
        sigs_raw = get(info, "signatures", nothing)
        sigs = sigs_raw isa AbstractVector ? String[string(x) for x in sigs_raw] : String["$(tname)(...)"]
        summary = _lab_first_summary(doc, sym, :tool)
        stage = String(get(info, "stage", "project"))
        push!(entries, LabEntry(sym, :lab, :tool, sigs, "[$stage tool] $summary", doc, "", "", String["lab", "tool", stage, lowercase(tname)]))
    end
    sort!(entries; by = e -> string(e.name))
    _LAB_INDEX_CACHE[] = (w, ntools, ws, entries)
    return entries
end

function _lab_edit_distance(a::AbstractString, b::AbstractString; max_dist::Int=2)::Int
    ca = collect(a)
    cb = collect(b)
    na = length(ca)
    nb = length(cb)
    abs(na - nb) > max_dist && return max_dist + 1
    na == 0 && return nb
    nb == 0 && return na
    prev2 = Vector{Int}(undef, nb + 1)
    prev1 = collect(0:nb)
    curr = Vector{Int}(undef, nb + 1)
    for i in 1:na
        curr[1] = i
        row_min = i
        for j in 1:nb
            cost = ca[i] == cb[j] ? 0 : 1
            v = min(prev1[j + 1] + 1, curr[j] + 1, prev1[j] + cost)
            if i > 1 && j > 1 && ca[i] == cb[j - 1] && ca[i - 1] == cb[j]
                v = min(v, prev2[j - 1] + 1)
            end
            curr[j + 1] = v
            v < row_min && (row_min = v)
        end
        row_min > max_dist && return max_dist + 1
        prev2, prev1, curr = prev1, curr, prev2
    end
    return prev1[nb + 1]
end

function _lab_is_subseq(needle::AbstractString, hay::AbstractString)::Bool
    isempty(needle) && return false
    i = firstindex(needle)
    for c in hay
        if c == needle[i]
            i = nextind(needle, i)
            i > lastindex(needle) && return true
        end
    end
    return false
end

function _lab_closest_api_symbol(raw::AbstractString; max_dist::Int=2)::Union{Nothing, Symbol}
    q = lowercase(strip(String(raw)))
    isempty(q) && return nothing
    best_sym = nothing
    best_dist = max_dist + 1
    for e in _lab_index()
        e.kind === :tool && continue
        cand = lowercase(string(e.name))
        d = _lab_edit_distance(q, cand; max_dist=max_dist)
        if d < best_dist || (d == best_dist && best_sym !== nothing && string(e.name) < string(best_sym))
            best_dist = d
            best_sym = e.name
        end
    end
    if best_sym === nothing && length(q) >= 4
        for e in _lab_index()
            e.kind === :tool && continue
            cand = lowercase(string(e.name))
            if startswith(cand, q) || startswith(q, cand)
                best_sym = e.name
                break
            end
        end
    end
    return best_sym
end

function _lab_pocket_card(entries::Vector{LabEntry})::String
    by_bucket = Dict{Symbol, Vector{LabEntry}}(b => LabEntry[] for b in _LAB_BUCKETS)
    for e in entries
        push!(get!(by_bucket, e.bucket, LabEntry[]), e)
    end
    lines = String[
        "Palette Lab — $(length(entries)) live tools (Api.lab(:bucket) | Api.lab(\"query\") | Api.lab(:tool))"
    ]
    for b in _LAB_BUCKETS
        all_b = by_bucket[b]
        present = Set{Symbol}(e.name for e in all_b)
        shown = Symbol[s for s in get(_LAB_FLAGSHIPS, b, Symbol[]) if s in present]
        for e in all_b
            length(shown) >= 5 && break
            e.name in shown || push!(shown, e.name)
        end
        extra = max(0, length(all_b) - length(shown))
        extra_str = extra > 0 ? " (+$extra more)" : ""
        push!(lines, "  " * rpad(":$b", 8) * " " * join(string.(shown), ", ") * extra_str)
    end
    push!(lines, "Quick recipes:")
    push!(lines, "  Pharos:   Api.use_codegraph!(\"/path/to/repo\"); Api.definitions(\"foo\"; snippet_lines=8)")
    push!(lines, "  X-Ray:    Api.xray(f, args...; ir=false)   # ret_type, is_concrete, n_any, n_union, alloc_bytes")
    push!(lines, "  Oracle:   Api.compare(f_ref, f_cand, inputs)   # bit_exact, first_diff, speedup_x, alloc_delta")
    push!(lines, "  TimeMach: Palette.checkpoint!(:before); Palette.rewind!(:before)")
    push!(lines, "  Contexts: Api.context!(:reference); Api.reference!(f, Tuple{T}, impl)  |  Api.context!(:traced)")
    push!(lines, "  Scratch:  palette_workspace(action=\"create\", workspace_id=\"w\", context_id=\"c\", project_dir=\"/abs/path\")")
    return join(lines, "\n")
end

function _lab_bucket_card(bucket::Symbol, entries::Vector{LabEntry})::String
    items = [e for e in entries if e.bucket === bucket]
    title = get(_LAB_BUCKET_TITLES, bucket, "")
    lines = String["Palette Lab [:$bucket] ($(length(items)) tools) — $title"]
    for e in items
        prefix = e.kind === :macro ? "" : (e.kind === :tool ? "" : "Api.")
        push!(lines, "  " * rpad(prefix * string(e.name), 28) * " " * e.summary)
    end
    push!(lines, "Run Api.lab(:name) for live signature, recipe & gotchas.")
    return join(lines, "\n")
end

function _lab_tool_card(e::LabEntry)::String
    prefix = e.kind === :macro ? "" : (e.kind === :tool ? "" : "Api.")
    lines = String["$(prefix)$(e.name)  [:$(e.bucket)]"]
    push!(lines, "Signatures:")
    for sig in e.signatures
        push!(lines, "  $sig")
    end
    if !isempty(e.doc)
        doc_lines = String[rstrip(String(ln)) for ln in split(e.doc, '\n')]
        capped = length(doc_lines) > 12 ? vcat(doc_lines[1:12], ["..."]) : doc_lines
        push!(lines, "Doc:")
        for ln in capped
            push!(lines, "  $ln")
        end
    else
        push!(lines, "Summary: $(e.summary)")
    end
    isempty(e.recipe) || push!(lines, "Recipe: $(e.recipe)")
    isempty(e.gotcha) || push!(lines, "Gotcha: $(e.gotcha)")
    return join(lines, "\n")
end

function _lab_score_entry(e::LabEntry, q_norm::String, tokens::Vector{String}, expanded::Set{String})::Int
    lname = lowercase(string(e.name))
    bare = startswith(lname, "@") ? lname[2:end] : lname
    score = 0
    if q_norm == lname || q_norm == bare
        score += 100
    elseif startswith(lname, q_norm) || startswith(bare, q_norm)
        score += 60
    elseif occursin(q_norm, lname)
        score += 40
    else
        max_d = length(q_norm) >= 6 ? 2 : 1
        if length(q_norm) >= 3 && (_lab_edit_distance(q_norm, lname; max_dist=max_d) <= max_d ||
                                   _lab_edit_distance(q_norm, bare; max_dist=max_d) <= max_d ||
                                   (length(q_norm) >= 4 && _lab_is_subseq(q_norm, lname)))
            score += 25
        end
    end
    for tok in tokens
        tok == lname || tok == bare ? (score += 50) :
        startswith(lname, tok) ? (score += 30) :
        occursin(tok, lname) ? (score += 20) : nothing
    end
    for syn in expanded
        if syn == lname || syn == bare || occursin(syn, lname) || syn in e.tags
            score += 15
        end
    end
    lsum = lowercase(e.summary)
    ldoc = lowercase(e.doc)
    lrec = lowercase(e.recipe)
    for tok in tokens
        (occursin(tok, lsum) || occursin(tok, lrec)) && (score += 10)
        occursin(tok, ldoc) && (score += 6)
    end
    return score
end

function _lab_search(query::AbstractString, entries::Vector{LabEntry}; limit::Int=8, header::Union{Nothing, String}=nothing)::String
    limit = max(1, limit)
    q_clean = strip(String(query))
    isempty(q_clean) && return _lab_pocket_card(entries)
    q_norm = lowercase(replace(q_clean, r"^(?:api|palette|pharos)\."i => ""))
    if startswith(q_norm, ":") && length(q_norm) > 1
        bsym = Symbol(q_norm[2:end])
        bsym in _LAB_BUCKETS && return _lab_bucket_card(bsym, entries)
    end
    raw_tokens = [String(m.match) for m in eachmatch(r"[a-z0-9_!@]+", q_norm)]
    tokens = unique!(filter(t -> length(t) >= 2, raw_tokens))
    isempty(tokens) && (tokens = String[q_norm])
    expanded = Set{String}()
    for tok in tokens
        for (k, syns) in _LAB_SYNONYMS
            if tok == k || (length(tok) >= 4 && startswith(k, tok))
                for s in syns
                    push!(expanded, s)
                end
            end
        end
    end
    scored = Tuple{Int, LabEntry}[]
    for e in entries
        sc = _lab_score_entry(e, q_norm, tokens, expanded)
        sc > 0 && push!(scored, (sc, e))
    end
    sort!(scored; by = x -> (-x[1], string(x[2].name)))
    if isempty(scored)
        return "No live Palette tools matched $(repr(String(query))). Try Api.lab() to browse all 5 buckets (:code, :perf, :branch, :oracle, :lab)."
    end
    top = scored[1:min(limit, length(scored))]
    lines = String[
        header === nothing ?
            "Palette Lab search $(repr(String(query))) ($(length(top)) of $(length(scored)) matches):" :
            header
    ]
    for (_, e) in top
        prefix = e.kind === :macro ? "" : (e.kind === :tool ? "" : "Api.")
        push!(lines, "  " * rpad(prefix * string(e.name), 26) * " [:$(e.bucket)] " * e.summary)
    end
    push!(lines, "Run Api.lab(:name) for signature, recipe & gotchas.")
    return join(lines, "\n")
end

"""
    Api.lab() -> String
    Api.lab(:code | :perf | :branch | :oracle | :lab) -> String
    Api.lab("query"; limit=8) -> String
    Api.lab(:tool) / Api.lab(Api.tool) -> String

Zero-drift live discovery engine over every `Api` export and verified project/trusted tool:
- `Api.lab()` returns a compact 12-line pocket card grouped into 5 intent buckets.
- `Api.lab(:bucket)` lists all live tools in that bucket.
- `Api.lab("query")` runs deterministic fuzzy + synonym search (never throws).
- `Api.lab(:tool)` prints live method signatures, docstring, copy-paste recipe & gotchas.
"""
function lab(query::Union{Nothing, Symbol, AbstractString, Function, Module}=nothing; limit::Int=8)::String
    entries = _lab_index()
    query === nothing && return _lab_pocket_card(entries)
    if query isa Function
        nm = nameof(query)
        idx = findfirst(e -> e.name === nm, entries)
        idx !== nothing && return _lab_tool_card(entries[idx])
        return lab(nm; limit)
    elseif query isa Module
        return lab(nameof(query); limit)
    elseif query isa Symbol
        query in _LAB_BUCKETS && return _lab_bucket_card(query, entries)
        idx = findfirst(e -> e.name === query, entries)
        if idx === nothing
            lq = lowercase(string(query))
            idx = findfirst(e -> lowercase(string(e.name)) == lq || lowercase(string(e.name)) == "@" * lq, entries)
        end
        idx !== nothing && return _lab_tool_card(entries[idx])
        if haskey(_LAB_RECIPES, query)
            recipe, note = _LAB_RECIPES[query]
            return "Palette Lab Recipe :$(query)\n  Recipe: $(recipe)\n  Notes:  $(note)"
        end
        return _lab_search(string(query), entries; limit, header="No exact tool :$query — closest live matches:")
    else
        return _lab_search(String(query), entries; limit)
    end
end

"""
    Api.workspace_git_board(roots::AbstractVector{<:AbstractString}) -> Vector{NamedTuple}
    Api.workspace_git_board(root::AbstractString=default_codegraph_root()) -> Vector{NamedTuple}

Inspect git repository/worktree status across one or more workspace roots, handling
both standard `.git` directories and `git worktree` `.git` pointer files.
Returns `(root, is_git, is_worktree, branch, head, dirty, modified, untracked, ahead, behind)`.
"""
function workspace_git_board(roots::AbstractVector{<:AbstractString})
    RowT = NamedTuple{
        (:root, :is_git, :is_worktree, :branch, :head, :dirty, :modified, :untracked, :ahead, :behind),
        Tuple{String, Bool, Bool, String, String, Bool, Int, Int, Int, Int},
    }
    return _timed_op("palette.workspace_git_board", () -> begin
        out = RowT[]
        for raw_r in roots
            root = abspath(String(raw_r))
            dotgit = joinpath(root, ".git")
            is_wt = isfile(dotgit)
            has_git = is_wt || isdir(dotgit) || Pharos._has_git_worktree(root)
            if !isdir(root) || !has_git || Sys.which("git") === nothing
                push!(out, (root=root, is_git=false, is_worktree=false, branch="", head="",
                            dirty=false, modified=0, untracked=0, ahead=0, behind=0))
                continue
            end
            status_txt = try
                read(pipeline(`git -C $root status --porcelain=v2 --branch`, stderr=devnull), String)
            catch
                ""
            end
            branch = ""
            head = ""
            ahead = 0
            behind = 0
            modified = 0
            untracked = 0
            for ln in eachsplit(status_txt, '\n'; keepempty=false)
                if startswith(ln, "# branch.oid ")
                    oid = strip(SubString(ln, 14))
                    head = oid == "(initial)" ? "" : String(first(oid, min(12, ncodeunits(oid))))
                elseif startswith(ln, "# branch.head ")
                    branch = String(strip(SubString(ln, 15)))
                elseif startswith(ln, "# branch.ab ")
                    ab = split(strip(SubString(ln, 13)))
                    if length(ab) >= 2
                        ahead = something(tryparse(Int, replace(ab[1], "+" => "")), 0)
                        behind = something(tryparse(Int, replace(ab[2], "-" => "")), 0)
                    end
                elseif startswith(ln, "? ")
                    untracked += 1
                elseif !startswith(ln, "# ")
                    modified += 1
                end
            end
            push!(out, (root=root, is_git=true, is_worktree=is_wt, branch=branch, head=head,
                        dirty=(modified + untracked) > 0, modified=modified, untracked=untracked,
                        ahead=ahead, behind=behind))
        end
        return out
    end)
end

workspace_git_board(root::AbstractString=default_codegraph_root()) = workspace_git_board(String[String(root)])

# ------------------------------------------------------------------------------
# Streaming Header-Only GGUF Introspection (Zero Tensor Reads)
# ------------------------------------------------------------------------------

const _GGUF_MAGIC = UInt8['G', 'G', 'U', 'F']
const _GGUF_SCALAR_BYTES = Dict{UInt32, Int}(
    UInt32(0)  => 1, # UINT8
    UInt32(1)  => 1, # INT8
    UInt32(2)  => 2, # UINT16
    UInt32(3)  => 2, # INT16
    UInt32(4)  => 4, # UINT32
    UInt32(5)  => 4, # INT32
    UInt32(6)  => 4, # FLOAT32
    UInt32(7)  => 1, # BOOL
    UInt32(10) => 8, # UINT64
    UInt32(11) => 8, # INT64
    UInt32(12) => 8, # FLOAT64
)

@inline function _gguf_read_count(io::IO, ver::Int)::Int
    return ver == 1 ? Int(ltoh(read(io, UInt32))) : Int(ltoh(read(io, UInt64)))
end

function _gguf_read_str(io::IO, ver::Int)::String
    len = _gguf_read_count(io, ver)
    (0 <= len <= 64_000_000) || throw(ArgumentError("Invalid GGUF string length: $(len)"))
    buf = read(io, len)
    length(buf) == len || throw(EOFError())
    return String(buf)
end

function _gguf_skip_str!(io::IO, ver::Int)
    len = _gguf_read_count(io, ver)
    (0 <= len <= 64_000_000) || throw(ArgumentError("Invalid GGUF string length: $(len)"))
    skip(io, len)
    return nothing
end

function _gguf_read_scalar(io::IO, vtype::UInt32)
    vtype == UInt32(0)  && return ltoh(read(io, UInt8))
    vtype == UInt32(1)  && return ltoh(read(io, Int8))
    vtype == UInt32(2)  && return Int(ltoh(read(io, UInt16)))
    vtype == UInt32(3)  && return Int(ltoh(read(io, Int16)))
    vtype == UInt32(4)  && return Int(ltoh(read(io, UInt32)))
    vtype == UInt32(5)  && return Int(ltoh(read(io, Int32)))
    vtype == UInt32(6)  && return ltoh(read(io, Float32))
    vtype == UInt32(7)  && return (read(io, UInt8) != 0x00)
    vtype == UInt32(10) && begin
        u = ltoh(read(io, UInt64))
        return u <= UInt64(typemax(Int)) ? Int(u) : u
    end
    vtype == UInt32(11) && return Int(ltoh(read(io, Int64)))
    vtype == UInt32(12) && return ltoh(read(io, Float64))
    throw(ArgumentError("Unsupported GGUF scalar type tag: $(vtype)"))
end

function _gguf_read_value(io::IO, vtype::UInt32, ver::Int)
    if vtype == UInt32(8)
        return _gguf_read_str(io, ver)
    elseif vtype == UInt32(9)
        et = ltoh(read(io, UInt32))
        len = _gguf_read_count(io, ver)
        (0 <= len <= 64_000_000) || throw(ArgumentError("Invalid GGUF array length: $(len)"))
        return Any[_gguf_read_value(io, et, ver) for _ in 1:len]
    else
        return _gguf_read_scalar(io, vtype)
    end
end

function _gguf_skip_value!(io::IO, vtype::UInt32, ver::Int)
    if vtype == UInt32(8)
        _gguf_skip_str!(io, ver)
    elseif vtype == UInt32(9)
        et = ltoh(read(io, UInt32))
        len = _gguf_read_count(io, ver)
        (0 <= len <= 64_000_000) || throw(ArgumentError("Invalid GGUF array length: $(len)"))
        sz = get(_GGUF_SCALAR_BYTES, et, 0)
        if sz > 0
            skip(io, len * sz)
        elseif et == UInt32(8)
            for _ in 1:len
                _gguf_skip_str!(io, ver)
            end
        else
            for _ in 1:len
                _gguf_skip_value!(io, et, ver)
            end
        end
    else
        sz = get(_GGUF_SCALAR_BYTES, vtype, 0)
        sz > 0 || throw(ArgumentError("Unsupported GGUF value type tag: $(vtype)"))
        skip(io, sz)
    end
    return nothing
end

function _gguf_open_header(io::IO, path::AbstractString)
    magic = read(io, 4)
    magic == _GGUF_MAGIC || throw(ArgumentError("Not a GGUF file (bad magic): $(path)"))
    ver = Int(ltoh(read(io, UInt32)))
    (1 <= ver <= 3) || throw(ArgumentError("Unsupported GGUF version $(ver) in $(path)"))
    n_tensors = _gguf_read_count(io, ver)
    n_kv = _gguf_read_count(io, ver)
    (0 <= n_kv <= 1_000_000 && 0 <= n_tensors <= 1_000_000) ||
        throw(ArgumentError("Suspicious GGUF header counts (n_tensors=$(n_tensors), n_kv=$(n_kv)) in $(path)"))
    return (ver, n_tensors, n_kv)
end

function _gguf_kv_impl(p::String, target::String, default)
    io = open(p, "r")
    try
        ver, _, n_kv = _gguf_open_header(io, p)
        for _ in 1:n_kv
            k = _gguf_read_str(io, ver)
            vtype = ltoh(read(io, UInt32))
            if k == target
                return _gguf_read_value(io, vtype, ver)
            end
            _gguf_skip_value!(io, vtype, ver)
        end
        return default
    finally
        close(io)
    end
end

"""
    Api.gguf_kv(path::AbstractString, key::AbstractString; default=nothing)

Stream only the GGUF header KV metadata of `path` until `key` is found, without reading any
tensor payloads or allocating non-matching arrays. Returns `default` if `key` is not present.
"""
function gguf_kv(path::AbstractString, key::AbstractString; default=nothing)
    p = String(path)
    isfile(p) || throw(ArgumentError("GGUF file not found: $(p)"))
    target = String(key)
    return _timed_op("palette.gguf_kv", () -> _gguf_kv_impl(p, target, default))
end

function _gguf_summary_impl(p::String, max_str_len::Int)
    io = open(p, "r")
    try
        ver, n_tensors, n_kv = _gguf_open_header(io, p)
        keys = String[]
        sizehint!(keys, n_kv)
        kv = Dict{String, Any}()
        chat_template = nothing
        tokens_len = nothing
        for _ in 1:n_kv
            k = _gguf_read_str(io, ver)
            push!(keys, k)
            vtype = ltoh(read(io, UInt32))
            if vtype == UInt32(8)
                slen = _gguf_read_count(io, ver)
                (0 <= slen <= 64_000_000) || throw(ArgumentError("Invalid GGUF string length: $(slen)"))
                if k == "tokenizer.chat_template" || slen <= max_str_len
                    buf = read(io, slen)
                    length(buf) == slen || throw(EOFError())
                    s = String(buf)
                    if k == "tokenizer.chat_template"
                        chat_template = s
                    end
                    kv[k] = slen <= max_str_len ? s : (kind = :string, length = slen)
                else
                    skip(io, slen)
                    kv[k] = (kind = :string, length = slen)
                end
            elseif vtype == UInt32(9)
                et = ltoh(read(io, UInt32))
                alen = _gguf_read_count(io, ver)
                (0 <= alen <= 64_000_000) || throw(ArgumentError("Invalid GGUF array length: $(alen)"))
                if k == "tokenizer.ggml.tokens"
                    tokens_len = alen
                end
                sz = get(_GGUF_SCALAR_BYTES, et, 0)
                if sz > 0
                    skip(io, alen * sz)
                elseif et == UInt32(8)
                    for _ in 1:alen
                        _gguf_skip_str!(io, ver)
                    end
                else
                    for _ in 1:alen
                        _gguf_skip_value!(io, et, ver)
                    end
                end
                kv[k] = (kind = :array, elem_type = Int(et), length = alen)
            else
                kv[k] = _gguf_read_scalar(io, vtype)
            end
        end
        arch_raw = get(kv, "general.architecture", nothing)
        arch = arch_raw isa String ? arch_raw : nothing
        vocab_raw = arch === nothing ? nothing : get(kv, "$(arch).vocab_size", nothing)
        vocab_sz = vocab_raw !== nothing ? vocab_raw : tokens_len
        return (
            path = p,
            file_bytes = Int(filesize(p)),
            version = ver,
            n_tensors = n_tensors,
            n_kv = n_kv,
            architecture = arch,
            name = get(kv, "general.name", nothing),
            file_type = get(kv, "general.file_type", nothing),
            quantization_version = get(kv, "general.quantization_version", nothing),
            block_count = arch === nothing ? nothing : get(kv, "$(arch).block_count", nothing),
            context_length = arch === nothing ? nothing : get(kv, "$(arch).context_length", nothing),
            embedding_length = arch === nothing ? nothing : get(kv, "$(arch).embedding_length", nothing),
            feed_forward_length = arch === nothing ? nothing : get(kv, "$(arch).feed_forward_length", nothing),
            head_count = arch === nothing ? nothing : get(kv, "$(arch).attention.head_count", nothing),
            head_count_kv = arch === nothing ? nothing : get(kv, "$(arch).attention.head_count_kv", nothing),
            vocab_size = vocab_sz,
            tokenizer_model = get(kv, "tokenizer.ggml.model", nothing),
            bos_token_id = get(kv, "tokenizer.ggml.bos_token_id", nothing),
            eos_token_id = get(kv, "tokenizer.ggml.eos_token_id", nothing),
            has_chat_template = chat_template !== nothing,
            chat_template = chat_template,
            keys = keys,
            kv = kv,
        )
    finally
        close(io)
    end
end

"""
    Api.gguf_summary(path::AbstractString; max_str_len::Int=4096) -> NamedTuple

Stream GGUF magic, version, tensor/KV counts, architecture hyperparameters, and
`tokenizer.chat_template` from `path` in milliseconds without reading tensor data or
materializing large vocab/merge arrays (`vocab_size` is derived from `tokenizer.ggml.tokens`
length when `<arch>.vocab_size` is omitted).
"""
function gguf_summary(path::AbstractString; max_str_len::Int=4096)
    p = abspath(String(path))
    isfile(p) || throw(ArgumentError("GGUF file not found: $(p)"))
    return _timed_op("palette.gguf_summary", () -> _gguf_summary_impl(p, max_str_len))
end

#==============================================================================
R1: Bounded, Symlink-Safe Arbitrary Tree Text & File Search (`find_text`, `find_files`)
==============================================================================#

const _FIND_SKIP_DIRS = Set([".git", ".hg", ".svn", ".lake", ".julia", "__pycache__"])

function _path_within_root(candidate::AbstractString, real_root::String)::Bool
    rp = try
        realpath(candidate)
    catch e
        e isa InterruptException && rethrow()
        return false
    end
    rp == real_root && return true
    prefix = endswith(real_root, '/') || endswith(real_root, '\\') ? real_root : real_root * "/"
    return startswith(rp, prefix)
end

function _normalize_find_roots(roots)::Vector{String}
    raw_list = roots isa AbstractString ? String[String(roots)] : String[String(r) for r in roots]
    isempty(raw_list) && throw(ArgumentError("roots must not be empty"))
    out = String[]
    for r in raw_list
        isempty(strip(r)) && throw(ArgumentError("root path must not be empty"))
        ispath(r) || throw(ArgumentError("root path not found: $(r)"))
        push!(out, realpath(abspath(r)))
    end
    return out
end

function _normalize_find_exts(exts)::Union{Nothing, Set{String}}
    exts === nothing && return nothing
    out = Set{String}()
    for raw in exts
        s = lowercase(strip(String(raw)))
        isempty(s) && continue
        push!(out, startswith(s, ".") ? s : "." * s)
    end
    return out
end

function _truncate_utf8_line(line::AbstractString, max_chars::Int)::String
    s = endswith(line, '\r') ? String(chop(line)) : String(line)
    length(s) <= max_chars && return s
    max_chars <= 1 && return String(first(s, max_chars))
    return String(first(s, max_chars - 1)) * "…"
end

function _should_skip_find_dir(dp::AbstractString, dname::AbstractString, real_root::String)::Bool
    (dname in Pharos.SKIP_DIRS || dname in _FIND_SKIP_DIRS) && return true
    islink(dp) && return true
    return !_path_within_root(dp, real_root)
end

function _read_text_file_bounded(fpath::String, real_root::String, max_file_bytes::Int)::Union{Nothing, String}
    islink(fpath) && return nothing
    _path_within_root(fpath, real_root) || return nothing
    st = try
        stat(fpath)
    catch e
        e isa InterruptException && rethrow()
        return nothing
    end
    (!isfile(st) || st.size > max_file_bytes) && return nothing
    raw = try
        open(fpath, "r") do io
            read(io, max_file_bytes + 1)
        end
    catch e
        e isa InterruptException && rethrow()
        return nothing
    end
    length(raw) > max_file_bytes && return nothing
    any(==(0x00), raw) && return nothing
    isvalid(String, raw) || return nothing
    return String(raw)
end

function _scan_text_file!(
    hits::Vector,
    fpath::String,
    real_root::String,
    pattern::P,
    exts_set::Union{Nothing, Set{String}},
    max_hits::Int,
    max_file_bytes::Int,
    context::Int,
    timeout_s::Float64,
    max_line_chars::Int,
    t0::UInt64,
)::Tuple{Bool, Bool, Symbol} where {P<:Union{Regex, String}}
    # Returns (scanned::Bool, stopped::Bool, reason::Symbol)
    if exts_set !== nothing && !(lowercase(last(splitext(fpath))) in exts_set)
        return (false, false, :none)
    end
    txt = _read_text_file_bounded(fpath, real_root, max_file_bytes)
    txt === nothing && return (false, false, :none)
    if context > 0
        all_lines = collect(eachline(IOBuffer(txt)))
        nlines = length(all_lines)
        for i in 1:nlines
            if (i & 255) == 0 && (time_ns() - t0) / 1.0e9 >= timeout_s
                return (true, true, :timeout)
            end
            ln = all_lines[i]
            occursin(pattern, ln) || continue
            b_lo = max(1, i - context)
            a_hi = min(nlines, i + context)
            ctx_before = String[_truncate_utf8_line(s, max_line_chars) for s in @view(all_lines[b_lo:(i - 1)])]
            ctx_after = String[_truncate_utf8_line(s, max_line_chars) for s in @view(all_lines[(i + 1):a_hi])]
            push!(hits, (path=fpath, line=i, text=_truncate_utf8_line(ln, max_line_chars),
                         context_before=ctx_before, context_after=ctx_after))
            if length(hits) >= max_hits
                return (true, true, :max_hits)
            end
        end
    else
        ln_num = 0
        for ln in eachline(IOBuffer(txt))
            ln_num += 1
            if (ln_num & 255) == 0 && (time_ns() - t0) / 1.0e9 >= timeout_s
                return (true, true, :timeout)
            end
            occursin(pattern, ln) || continue
            push!(hits, (path=fpath, line=ln_num, text=_truncate_utf8_line(ln, max_line_chars)))
            if length(hits) >= max_hits
                return (true, true, :max_hits)
            end
        end
    end
    return (true, false, :none)
end

function _find_text_impl(
    root_paths::Vector{String},
    pattern::P,
    exts_set::Union{Nothing, Set{String}},
    max_hits::Int,
    max_file_bytes::Int,
    context::Int,
    timeout_s::Float64,
    max_line_chars::Int,
) where {P<:Union{Regex, String}}
    t0 = time_ns()
    files_scanned = 0
    files_skipped = 0
    stopped_at_cap = false
    reason = :none

    HitPlain = NamedTuple{(:path, :line, :text), Tuple{String, Int, String}}
    HitCtx = NamedTuple{(:path, :line, :text, :context_before, :context_after), Tuple{String, Int, String, Vector{String}, Vector{String}}}
    hits = context > 0 ? HitCtx[] : HitPlain[]

    if max_hits == 0
        return (hits=hits, stopped_at_cap=true, reason=:max_hits, files_scanned=0, files_skipped=0,
                elapsed_s=(time_ns() - t0) / 1.0e9)
    end

    for real_root in root_paths
        if (time_ns() - t0) / 1.0e9 >= timeout_s
            stopped_at_cap = true
            reason = :timeout
            break
        end
        if isfile(real_root)
            scanned, stop_now, why = _scan_text_file!(
                hits, real_root, real_root, pattern, exts_set, max_hits, max_file_bytes, context, timeout_s, max_line_chars, t0,
            )
            scanned ? (files_scanned += 1) : (files_skipped += 1)
            if stop_now
                stopped_at_cap = true
                reason = why
                break
            end
            continue
        end

        for (cur_dir, dirs, files) in walkdir(real_root; follow_symlinks=false, onerror=_ -> nothing)
            if (time_ns() - t0) / 1.0e9 >= timeout_s
                stopped_at_cap = true
                reason = :timeout
                break
            end
            filter!(d -> !_should_skip_find_dir(joinpath(cur_dir, d), d, real_root), dirs)
            sort!(dirs)
            sort!(files)
            for fn in files
                if (time_ns() - t0) / 1.0e9 >= timeout_s
                    stopped_at_cap = true
                    reason = :timeout
                    break
                end
                fpath = joinpath(cur_dir, fn)
                scanned, stop_now, why = _scan_text_file!(
                    hits, fpath, real_root, pattern, exts_set, max_hits, max_file_bytes, context, timeout_s, max_line_chars, t0,
                )
                scanned ? (files_scanned += 1) : (files_skipped += 1)
                if stop_now
                    stopped_at_cap = true
                    reason = why
                    break
                end
            end
            stopped_at_cap && break
        end
        stopped_at_cap && break
    end

    return (
        hits = hits,
        stopped_at_cap = stopped_at_cap,
        reason = reason,
        files_scanned = files_scanned,
        files_skipped = files_skipped,
        elapsed_s = (time_ns() - t0) / 1.0e9,
    )
end

"""
    Api.find_text(roots, pattern; exts=nothing, max_hits=20, max_file_bytes=2_000_000, context=0, timeout_s=30.0, max_line_chars=240) -> NamedTuple

Bounded, symlink-safe plain-text/regex search over one or more directory trees or files.
Returns `(hits, stopped_at_cap, reason, files_scanned, files_skipped, elapsed_s)`.
Never follows symlinks out of `roots` (`walkdir(..., follow_symlinks=false)` + canonical `realpath` containment),
skips files larger than `max_file_bytes` and binary/NUL files, and truncates lines UTF-8 safely.
"""
function find_text(
    roots::Union{AbstractString, AbstractVector{<:AbstractString}},
    pattern::Union{Regex, AbstractString};
    exts=nothing,
    max_hits::Integer=20,
    max_file_bytes::Integer=2_000_000,
    context::Integer=0,
    timeout_s::Real=30.0,
    max_line_chars::Integer=240,
)
    max_hits >= 0 || throw(ArgumentError("max_hits must be >= 0"))
    max_file_bytes >= 0 || throw(ArgumentError("max_file_bytes must be >= 0"))
    context >= 0 || throw(ArgumentError("context must be >= 0"))
    timeout_s > 0 || throw(ArgumentError("timeout_s must be > 0"))
    max_line_chars >= 1 || throw(ArgumentError("max_line_chars must be >= 1"))

    root_paths = _normalize_find_roots(roots)
    exts_set = _normalize_find_exts(exts)
    pat = pattern isa Regex ? pattern : String(pattern)
    mh = Int(max_hits)
    mfb = Int(max_file_bytes)
    ctx = Int(context)
    ts = Float64(timeout_s)
    mlc = Int(max_line_chars)
    return _timed_op("palette.find_text", () -> _find_text_impl(root_paths, pat, exts_set, mh, mfb, ctx, ts, mlc))
end

function _find_files_impl(
    root_paths::Vector{String},
    pattern::P,
    max_files::Int,
    timeout_s::Float64,
) where {P<:Union{Regex, String}}
    t0 = time_ns()
    files_out = String[]
    dirs_scanned = 0
    stopped_at_cap = false
    reason = :none

    if max_files == 0
        return (files=files_out, stopped_at_cap=true, reason=:max_files, dirs_scanned=0,
                elapsed_s=(time_ns() - t0) / 1.0e9)
    end

    for real_root in root_paths
        if (time_ns() - t0) / 1.0e9 >= timeout_s
            stopped_at_cap = true
            reason = :timeout
            break
        end
        if isfile(real_root)
            bn = basename(real_root)
            if occursin(pattern, bn)
                push!(files_out, real_root)
                if length(files_out) >= max_files
                    stopped_at_cap = true
                    reason = :max_files
                    break
                end
            end
            continue
        end
        for (cur_dir, dirs, files) in walkdir(real_root; follow_symlinks=false, onerror=_ -> nothing)
            if (time_ns() - t0) / 1.0e9 >= timeout_s
                stopped_at_cap = true
                reason = :timeout
                break
            end
            dirs_scanned += 1
            filter!(d -> !_should_skip_find_dir(joinpath(cur_dir, d), d, real_root), dirs)
            sort!(dirs)
            sort!(files)
            for fn in files
                if (time_ns() - t0) / 1.0e9 >= timeout_s
                    stopped_at_cap = true
                    reason = :timeout
                    break
                end
                fpath = joinpath(cur_dir, fn)
                (islink(fpath) || !_path_within_root(fpath, real_root)) && continue
                rel = replace(relpath(fpath, real_root), '\\' => '/')
                occursin(pattern, rel) || continue
                push!(files_out, fpath)
                if length(files_out) >= max_files
                    stopped_at_cap = true
                    reason = :max_files
                    break
                end
            end
            stopped_at_cap && break
        end
        stopped_at_cap && break
    end

    return (
        files = files_out,
        stopped_at_cap = stopped_at_cap,
        reason = reason,
        dirs_scanned = dirs_scanned,
        elapsed_s = (time_ns() - t0) / 1.0e9,
    )
end

"""
    Api.find_files(roots, pattern; max=50, timeout_s=30.0) -> NamedTuple

Bounded, symlink-safe file path search over one or more directory trees or files.
Returns `(files, stopped_at_cap, reason, dirs_scanned, elapsed_s)`.
Never follows symlinks out of `roots`.
"""
function find_files(
    roots::Union{AbstractString, AbstractVector{<:AbstractString}},
    pattern::Union{Regex, AbstractString};
    max::Integer=50,
    timeout_s::Real=30.0,
)
    max >= 0 || throw(ArgumentError("max must be >= 0"))
    timeout_s > 0 || throw(ArgumentError("timeout_s must be > 0"))
    root_paths = _normalize_find_roots(roots)
    pat = pattern isa Regex ? pattern : String(pattern)
    mf = Int(max)
    ts = Float64(timeout_s)
    return _timed_op("palette.find_files", () -> _find_files_impl(root_paths, pat, mf, ts))
end
