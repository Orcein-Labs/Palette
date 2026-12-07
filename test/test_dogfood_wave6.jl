using Test
using Palette

@testset "Palette Dogfood Wave 6 (Pharos 10x Upgrades)" begin

    @testset "W6-1: Pharos.references & Api.references (field accesses + symbol reads)" begin
        Palette.reset_kernel_state()
        repo = mktempdir()
        old_root = Palette.WORKSPACE_ROOT[]
        try
            mkpath(joinpath(repo, "src"))
            mkpath(joinpath(repo, "py"))
            mkpath(joinpath(repo, "shaders"))
            write(joinpath(repo, "src", "state.jl"), """
            const TAU_DEFAULT = 0.25

            struct RunState
                rev_full::Float64
                tau_rev::Float64
            end

            make_nt(x) = (rev_full = x, tau_rev = TAU_DEFAULT)

            function step_state(s::RunState, unused_param)
                local_tmp = s.rev_full + getproperty(s, :tau_rev)
                nt = (; rev_full = local_tmp, tau_rev = s.tau_rev)
                s_mut = make_nt(local_tmp)
                kw_call(; rev_full = 1.0)
                sym = :rev_full
                return nt.rev_full + s_mut.tau_rev
            end

            kw_call(; rev_full=0.0) = rev_full
            apply_all(xs) = map(step_state, xs)
            """)
            write(joinpath(repo, "py", "helper.py"), """
            def inspect_obj(obj):
                val = obj.rev_full
                return val
            """)
            write(joinpath(repo, "shaders", "pass.wgsl"), """
            struct Params { rev_full: f32, };
            @group(0) @binding(0) var<uniform> params: Params;
            fn main() -> f32 {
                return params.rev_full + 1.0;
            }
            """)

            g = Palette.codegraph(repo)

            # 1. Leading dot ".rev_full" restricts to :field accesses with context lines
            rf_fields = Pharos.references(g, ".rev_full")
            @test !isempty(rf_fields)
            @test all(r -> r.kind === :field && r.name == "rev_full", rf_fields)
            jl_rf = filter(r -> r.file == "src/state.jl", rf_fields)
            @test any(r -> r.target == "s" && occursin("s.rev_full", r.context), jl_rf)
            @test any(r -> r.target == "nt" && occursin("nt.rev_full", r.context), jl_rf)
            # Quoted :rev_full and kwarg (; rev_full=1.0) are NOT false-flagged as field accesses
            @test !any(r -> occursin("sym = :rev_full", r.context), jl_rf)
            @test !any(r -> occursin("kw_call(; rev_full", r.context), jl_rf)

            # Cross-language field accesses (Python AST + WGSL)
            @test any(r -> r.file == "py/helper.py" && r.target == "obj", rf_fields)
            @test any(r -> r.file == "shaders/pass.wgsl" && r.target == "params", rf_fields)

            # 2. getproperty(s, :tau_rev) and s.tau_rev both indexed under .tau_rev
            tr_fields = Pharos.references(g, ".tau_rev")
            @test any(r -> r.file == "src/state.jl" && occursin("getproperty(s, :tau_rev)", r.context), tr_fields)
            @test any(r -> r.file == "src/state.jl" && occursin("s.tau_rev", r.context), tr_fields)
            @test any(r -> r.file == "src/state.jl" && occursin("s_mut.tau_rev", r.context), tr_fields)

            # 3. Qualified target.field query
            s_rf = Pharos.references(g, "s.rev_full")
            @test length(s_rf) == 1
            @test s_rf[1].line == 11 && s_rf[1].enclosing == "step_state"

            # 4. Symbol reads: constant read, type annotation, higher-order function reference
            tau_reads = Pharos.references(g, "TAU_DEFAULT")
            @test length(tau_reads) == 1 && tau_reads[1].kind === :symbol
            @test occursin("TAU_DEFAULT", tau_reads[1].context)

            type_reads = Pharos.references(g, "RunState")
            @test any(r -> r.kind === :symbol && r.enclosing == "step_state", type_reads)

            ho_reads = Pharos.references(g, "step_state")
            @test any(r -> r.kind === :symbol && r.enclosing == "apply_all" && occursin("map(step_state, xs)", r.context), ho_reads)

            # Parameter names & LHS assignment targets are not reported as symbol reads
            @test isempty(Pharos.references(g, "unused_param"))

            # 5. Api.references() (0-arg context references) remains intact alongside Api.references(name)
            @test Api.references() isa Vector{Dict{String, Any}}
            api_rf = Api.references(".rev_full"; root=repo, exts=(".jl",))
            @test all(r -> r.file == "src/state.jl", api_rf)

            # 6. Cache format version bumped and round-trips references & struct_fields
            @test Pharos.INDEX_CACHE_FORMAT >= 2
            cache_file = joinpath(repo, "pharos_cache.jls")
            Pharos.save_index(g, cache_file)
            g_reloaded = Pharos.load_index(cache_file; expected_root=repo)
            @test g_reloaded !== nothing
            @test Pharos.references(g_reloaded, ".rev_full") == rf_fields
        finally
            Palette.codegraph!(nothing)
            Palette.WORKSPACE_ROOT[] = old_root
            rm(repo; recursive=true, force=true)
        end
    end

    @testset "W6-2: Palette.codegraph! / Api.codegraph! active binding across all queries" begin
        Palette.reset_kernel_state()
        ws = mktempdir()
        ext = mktempdir()
        old_root = Palette.WORKSPACE_ROOT[]
        try
            write(joinpath(ws, "ws.jl"), "ws_only() = 1\n")
            mkpath(joinpath(ext, "src"))
            write(joinpath(ext, "src", "a.jl"), """
            struct ExtCfg
                untyped_x
            end
            ext_leaf(c::ExtCfg) = c.untyped_x
            ext_entry(c::ExtCfg) = ext_leaf(c)
            """)
            write(joinpath(ext, "src", "b.jl"), """
            ext_leaf(x::Int) = x + 1
            """)

            Palette.WORKSPACE_ROOT[] = ws
            Palette.codegraph!(nothing)
            @test isempty(Api.definitions("ext_leaf"))

            g_bound = Api.codegraph!(ext)
            @test g_bound.root == Pharos._normroot(ext)
            @test Palette.codegraph!() == Pharos._normroot(ext)
            @test length(Api.definitions("ext_leaf")) == 2
            @test length(Api.callers("ext_leaf")) == 1
            @test length(Api.references(".untyped_x")) == 1
            @test length(Api.audit_structs()) == 1
            @test length(Api.find_duplicates()) == 1
            @test Api.summary().root == Pharos._normroot(ext)

            # Re-binding via CodeGraph object directly
            g_ws = Palette.codegraph(ws)
            @test Api.codegraph!(g_ws).root == Pharos._normroot(ws)
            @test length(Api.definitions("ws_only")) == 1
            @test isempty(Api.definitions("ext_leaf"))

            # Reset back to WORKSPACE_ROOT[]
            @test Api.codegraph!(nothing) === nothing
            @test length(Api.definitions("ws_only")) == 1
        finally
            Palette.codegraph!(nothing)
            Palette.WORKSPACE_ROOT[] = old_root
            rm(ws; recursive=true, force=true)
            rm(ext; recursive=true, force=true)
        end
    end

    @testset "W6-3: Constant-fold joinpath(@__DIR__, ...) in include resolution" begin
        repo = mktempdir()
        try
            mkpath(joinpath(repo, "src", "sub"))
            write(joinpath(repo, "src", "root.jl"), """
            module RootMod
                include("plain.jl")
                include(@__DIR__, "legacy.jl")
                include(joinpath(@__DIR__, "sub", "leaf.jl"))
                include(joinpath("sub", "rel.jl"))
                Base.include(@__MODULE__, joinpath(@__DIR__, "sub", "mod_inc.jl"))
                include(normpath(joinpath(@__DIR__, "sub", "..", "folded.jl")))
                include(joinpath(dirname(@__DIR__), "shared", "up.jl"))
                dyn = "dynamic.jl"
                include(joinpath(@__DIR__, dyn))
            end
            """)
            g = Pharos.CodeGraph(repo)
            incs = g.files["src/root.jl"].includes
            @test incs == [
                "plain.jl",
                "legacy.jl",
                "sub/leaf.jl",
                "sub/rel.jl",
                "sub/mod_inc.jl",
                "folded.jl",
                "../shared/up.jl",
            ]
        finally
            rm(repo; recursive=true, force=true)
        end
    end

    @testset "W6-4: audit_structs, find_duplicates, and Palette.help(:Pharos)" begin
        repo1 = mktempdir()
        repo2 = mktempdir()
        old_root = Palette.WORKSPACE_ROOT[]
        try
            mkpath(joinpath(repo1, "src"))
            mkpath(joinpath(repo2, "src"))
            write(joinpath(repo1, "src", "types.jl"), """
            abstract type MyAbstractNode end

            "Docstring on struct"
            mutable struct BadStruct
                "field doc"
                untyped_f
                const const_untyped
                any_f::Any
                core_any_f::Core.Any
                union_any_f::Union{Nothing, Any}
                vec_any_f::Vector{Any}
                dict_any_f::Dict{String, Any}
                vec_real_f::Vector{Real}
                vec_sub_f::Vector{<:Real}
                ntuple_any_f::NTuple{3, Any}
                where_f::Vector{T} where T
                bare_nt_f::NamedTuple
                bare_avec_f::AbstractVector
                typed_avec_f::AbstractVector{Float64}
                bare_fn_f::Function
                bare_vec_f::Vector
                user_abs_f::MyAbstractNode
                BadStruct() = new()
            end

            struct GoodStruct{T<:Real}
                id::Int
                name::String
                val::T
                items::Vector{T}
                opt::Union{Nothing, Int}
                coords::NTuple{3, Float64}
                meta::NamedTuple{(:a, :b), Tuple{Int, Float64}}
                buf::IOBuffer
            end
            """)
            write(joinpath(repo1, "src", "ops_a.jl"), """
            struct SharedCfg
                x::Int
            end
            SharedCfg() = SharedCfg(0)
            dup_helper(x) = x + 1
            multi_disp(x::Int) = x
            multi_disp(x::String) = length(x)
            """)
            write(joinpath(repo1, "src", "ops_b.jl"), """
            dup_helper(x) = x + 2
            """)
            write(joinpath(repo2, "src", "ops_c.jl"), """
            struct SharedCfg
                x::Float64
            end
            dup_helper(x) = x + 3
            """)

            g1 = Pharos.CodeGraph(repo1)
            g2 = Pharos.CodeGraph(repo2)

            # audit_structs checks
            issues = Pharos.audit_structs(g1)
            by_field = Dict(i.field => i for i in issues)

            @test by_field["untyped_f"].issue === :untyped
            @test by_field["const_untyped"].issue === :untyped
            @test by_field["any_f"].issue === :any
            @test by_field["core_any_f"].issue === :any
            @test by_field["union_any_f"].issue === :union_any
            @test by_field["vec_any_f"].issue === :abstract_container
            @test by_field["dict_any_f"].issue === :abstract_container
            @test by_field["vec_real_f"].issue === :abstract_container
            @test by_field["vec_sub_f"].issue === :abstract_container
            @test by_field["ntuple_any_f"].issue === :abstract_container
            @test by_field["where_f"].issue === :abstract_container
            @test by_field["bare_nt_f"].issue === :bare_abstract
            @test by_field["bare_avec_f"].issue === :bare_abstract
            @test by_field["typed_avec_f"].issue === :bare_abstract
            @test by_field["bare_fn_f"].issue === :bare_abstract
            @test by_field["bare_vec_f"].issue === :bare_abstract
            @test by_field["user_abs_f"].issue === :bare_abstract

            # Exact location & signature formatting
            @test by_field["vec_any_f"].struct_name == "BadStruct"
            @test by_field["vec_any_f"].location == "src/types.jl:$(by_field["vec_any_f"].line)"
            @test occursin("Vector{Any}", by_field["vec_any_f"].signature)

            # GoodStruct fields must NOT be flagged
            @test !any(i -> i.struct_name == "GoodStruct", issues)

            # Api.audit_structs forwarding
            Palette.codegraph!(repo1)
            @test Api.audit_structs() == issues

            # find_duplicates on single CodeGraph
            dups1 = Pharos.find_duplicates(g1)
            @test [d.name for d in dups1] == ["dup_helper"]
            @test dups1[1].kind === :function
            @test dups1[1].count == 2
            @test [l.file for l in dups1[1].locations] == ["src/ops_a.jl", "src/ops_b.jl"]
            # multi_disp in same file is multiple dispatch, not flagged across files; SharedCfg outer ctor doesn't collide with struct
            @test !any(d -> d.name == "multi_disp", dups1)
            @test !any(d -> d.name == "SharedCfg", dups1)

            # find_duplicates across Vector{CodeGraph}
            dups12 = Pharos.find_duplicates([g1, g2])
            dup_map = Dict((d.kind, d.name) => d for d in dups12)
            @test haskey(dup_map, (:function, "dup_helper"))
            @test dup_map[(:function, "dup_helper")].count == 3
            @test haskey(dup_map, (:struct, "SharedCfg"))
            @test dup_map[(:struct, "SharedCfg")].count == 2

            # Palette.help(:Pharos) & Api.help(:Pharos)
            h_sym = Palette.help(:Pharos)
            @test h_sym == Api.help("Pharos")
            @test h_sym == Palette.help(Pharos)
            @test h_sym == Pharos.help()
            for needle in ("FileEntry", "sha256", "stamp", "approximate", "definitions", "calls",
                           "references", "includes", "imports", "struct_fields", "error",
                           "codegraph!", "audit_structs", "find_duplicates")
                @test occursin(needle, h_sym)
            end
            @test occursin(":Pharos", Palette.help())
            @test_throws ArgumentError Palette.help(:nonexistent_topic_xyz)

            # Works inside a Palette turn
            res = Palette.execute(Palette.ExecuteCode("occursin(\"FileEntry\", Palette.help(:Pharos)) && length(Api.audit_structs()) > 0"))
            @test res.result.success
            @test res.result.data === true
        finally
            Palette.codegraph!(nothing)
            Palette.WORKSPACE_ROOT[] = old_root
            rm(repo1; recursive=true, force=true)
            rm(repo2; recursive=true, force=true)
        end
    end

    if Sys.which("git") !== nothing
        @testset "W6-5: Subdirectory git-status scoping & prefix normalization" begin
            repo = mktempdir()
            try
                run(pipeline(`git -C $repo init -q`, stdout=devnull, stderr=devnull))
                run(`git -C $repo config user.name "Test"`)
                run(`git -C $repo config user.email "test@example.com"`)

                mkpath(joinpath(repo, "src"))
                mkpath(joinpath(repo, "junk_runs"))
                write(joinpath(repo, "src", "core.jl"), "core_fn(x) = x + 1\n")
                # Untracked sibling clutter outside src/
                for i in 1:50
                    write(joinpath(repo, "junk_runs", "artifact_$i.txt"), "junk $i\n")
                end
                run(`git -C $repo add src/core.jl`)
                run(`git -C $repo commit -q -m "init"`)

                sub = joinpath(repo, "src")
                g = Pharos.CodeGraph(sub)
                @test collect(keys(g.files)) == ["core.jl"]
                @test isempty(g.untracked)

                # Clean warm refresh ignores sibling junk_runs/ (wait past Pharos's 20ms racy-ctime window)
                newest_ts = max(Float64(lstat(joinpath(sub, "core.jl")).mtime),
                                Float64(lstat(joinpath(sub, "core.jl")).ctime))
                while time() - newest_ts <= 0.03
                    sleep(0.02)
                end
                Pharos.refresh!(g)
                @test g.last["strategy"] === :git_clean

                # Edit inside subdirectory updates via :git_incremental with stripped prefix
                write(joinpath(sub, "core.jl"), "core_fn(x) = x + 2\n")
                Pharos.refresh!(g)
                @test g.last["strategy"] === :git_incremental
                @test g.last["reparsed_paths"] == ["core.jl"]

                # New untracked file inside subdirectory is detected with stripped prefix
                write(joinpath(sub, "extra.jl"), "extra_fn() = 9\n")
                Pharos.refresh!(g)
                @test g.last["strategy"] === :git_incremental
                @test haskey(g.files, "extra.jl")
            finally
                rm(repo; recursive=true, force=true)
            end
        end
    end
end
