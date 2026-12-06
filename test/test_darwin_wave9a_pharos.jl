using Test
using Palette
using JSON

isdefined(@__MODULE__, :Pharos) || (const Pharos = Palette.Pharos)

@testset "Darwin Wave 9A: @enum Indexing, selftest_security & World-Age Cleanliness" begin

    @testset "W9A-1: Pharos @enum AST Indexing (Inline, Typed, Block, @doc, dupes, find_duplicates)" begin
        Palette.reset_kernel_state!()
        tmp = mktempdir()
        repo = joinpath(tmp, "repo")
        old_ws = Palette.WORKSPACE_ROOT[]
        try
            mkpath(joinpath(repo, "src"))
            write(joinpath(repo, "src", "enums_a.jl"), """
            @enum Color Red Green Blue

            @enum FuzzyMode::UInt8 FAST_MODE=0x01 EXACT_MODE=0x02

            \"\"\"
            Epistemic provenance tag.
            \"\"\"
            @enum EpistemicTag::UInt8 begin
                "Verified against executable oracle."
                CERTIFIED = 0x01
                "Unverified candidate."
                PROPOSED = 0x02
                ABSTAIN
            end

            Base.@enum BaseColor BC_RED BC_BLUE

            @enum ExprEnum EE_ONE = UInt8(1)
            """)
            write(joinpath(repo, "src", "enums_b.jl"), """
            @enum EpistemicTag::UInt8 begin
                CERTIFIED = 0x01
                ABSTAIN = 0x02
            end

            @enum FuzzyMode FUZZ_ALT=1
            """)

            cpath = joinpath(tmp, "enum_cache.jls")
            g = Pharos.codegraph(repo; cache_path=cpath)

            # 1. Enum type definitions across inline bare, inline ::IntType, block, Base.@enum, and @doc
            c_defs = Pharos.definitions(g, "Color")
            @test length(c_defs) == 1
            @test c_defs[1][2].kind === :enum
            @test c_defs[1][2].line == 1

            f_defs = Pharos.definitions(g, "FuzzyMode")
            @test length(f_defs) == 2
            @test all(x -> x[2].kind === :enum, f_defs)

            e_defs = Pharos.definitions(g, "EpistemicTag")
            @test length(e_defs) == 2
            @test all(x -> x[2].kind === :enum, e_defs)
            # Docstringed @enum anchors on docstring start line (line 5) so snippet_lines captures docstring + body
            e_snips = Api.definitions("EpistemicTag"; graph=g, snippet_lines=6)
            a_snip = only(filter(r -> r.file == "src/enums_a.jl", e_snips))
            @test a_snip.kind === :enum
            @test a_snip.line == 5
            @test occursin("Epistemic provenance tag.", a_snip.snippet)
            @test occursin("@enum EpistemicTag::UInt8 begin", a_snip.snippet)

            bc_defs = Pharos.definitions(g, "BaseColor")
            @test length(bc_defs) == 1
            @test bc_defs[1][2].kind === :enum

            # 2. Enum members indexed as :const with accurate lines (including @doc inside begin..end)
            for member in ("Red", "Green", "Blue", "FAST_MODE", "EXACT_MODE", "FUZZ_ALT",
                           "PROPOSED", "BC_RED", "BC_BLUE", "EE_ONE")
                mhits = Pharos.definitions(g, member)
                @test !isempty(mhits)
                @test all(x -> x[2].kind === :const, mhits)
            end
            cert_defs = Pharos.definitions(g, "CERTIFIED")
            @test length(cert_defs) == 2
            cert_a = only(filter(x -> x[1] == "src/enums_a.jl", cert_defs))
            @test cert_a[2].line == 9   # "Verified against executable oracle." docstring line
            @test cert_a[2].kind === :const

            abs_defs = Pharos.definitions(g, "ABSTAIN")
            @test length(abs_defs) == 2
            abs_a = only(filter(x -> x[1] == "src/enums_a.jl", abs_defs))
            @test abs_a[2].line == 13
            @test abs_a[2].kind === :const

            # Type/RHS expressions inside @enum still emit symbol/call references
            u8_refs = Pharos.references(g, "UInt8")
            @test any(r -> r.enclosing == "FuzzyMode", u8_refs)
            @test any(r -> r.enclosing == "EpistemicTag", u8_refs)
            @test any(r -> r.enclosing == "ExprEnum", u8_refs)

            # 3. dupes & find_duplicates catch duplicate @enum types across files without :const noise
            dp = Pharos.dupes(g; min_copies=2)
            dup_map = Dict(s.name => s for s in dp.duplicate_symbols)
            @test haskey(dup_map, "EpistemicTag")
            @test dup_map["EpistemicTag"].kind === :enum
            @test dup_map["EpistemicTag"].file_count == 2
            @test haskey(dup_map, "FuzzyMode")
            @test dup_map["FuzzyMode"].kind === :enum
            @test !haskey(dup_map, "CERTIFIED") # :const members excluded from default dupes

            fdups = Api.find_duplicates(; graph=g)
            fdup_map = Dict((d.kind, d.name) => d for d in fdups)
            @test haskey(fdup_map, (:enum, "EpistemicTag"))
            @test haskey(fdup_map, (:enum, "FuzzyMode"))

            # 4. summary includes :enum in types and disk cache round-trip preserves :enum
            sm = Pharos.summary(g)
            a_sum = only(filter(f -> f.path == "src/enums_a.jl", sm.files))
            @test any(t -> t.name == "EpistemicTag" && t.kind === :enum, a_sum.types)

            g_disk = Pharos.load_or_build(repo; cache_path=cpath)
            @test g_disk.last["cache_hit"] === true
            @test length(Pharos.definitions(g_disk, "EpistemicTag")) == 2
            @test only(filter(x -> x[1] == "src/enums_a.jl", Pharos.definitions(g_disk, "EpistemicTag")))[2].kind === :enum
        finally
            Palette.codegraph!(nothing)
            empty!(Palette.CODE_GRAPHS)
            Palette.WORKSPACE_ROOT[] = old_ws
            rm(tmp; recursive=true, force=true)
        end
    end

    @testset "W9A-2: Pharos.selftest_security (<0.5s, Symlink Refusal, 0o700/0o600, Timeout Clamp, Cleanup)" begin
        @test :selftest_security in names(Pharos)

        before_tmp = Set(readdir(tempdir()))
        res = Pharos.selftest_security()
        after_tmp = Set(readdir(tempdir()))

        @test res.ok === true
        @test res.symlink_refusal === true
        @test res.symlink_cache_refused === true
        @test res.traversal_blocked === true
        @test res.timeout_clamp === true
        @test res.elapsed_s < 0.5
        if Sys.isunix()
            @test res.cache_dir_mode == 0o700
            @test res.cache_file_mode == 0o600
            @test res.uid == ccall(:geteuid, UInt32, ())
        end

        # Default no-arg selftest_security() must leave zero temp directories behind
        new_entries = setdiff(after_tmp, before_tmp)
        @test isempty(filter(e -> startswith(e, "jl_"), collect(new_entries)))

        # Explicit root argument also leaves zero files behind
        custom_root = mktempdir()
        try
            res2 = Pharos.selftest_security(custom_root)
            @test res2.ok === true
            @test res2.elapsed_s < 0.5
            @test isempty(readdir(custom_root))
        finally
            rm(custom_root; recursive=true, force=true)
        end
    end

    @testset "W9A-3: Zero Main.UUIDs / Stale using Pharos Poison + Sub-Second Cold Api.codegraph" begin
        Palette.reset_kernel_state!()
        sd = mktempdir()
        repo = mktempdir()
        old_sd = Palette.STATE_DIR[]
        old_ws = Palette.WORKSPACE_ROOT[]
        try
            # In-process check: failed `using Pharos` is NOT logged into DEFINITION_LOG
            scope = Module(:_TestW9AFailedUsingScope)
            Core.eval(scope, :(const Pharos = $(Pharos)))
            Core.eval(scope, :(const Api = $(Api)))
            empty!(Palette.DEFINITION_LOG)
            Palette.log_definitions!("using Pharos; x_bad = 1", 1; failed_in=scope)
            @test isempty(Palette.DEFINITION_LOG)
            empty!(Palette.DEFINITION_LOG)

            write(joinpath(repo, "mod.jl"), """
            @enum _ProbeTag::UInt8 PROBE_A=1 PROBE_B=2
            probe_fn(x) = Int(x) + 1
            """)

            repo_root = dirname(@__DIR__)
            loop_script = joinpath(repo_root, "runtime", "scripts", "session_loop.jl")
            julia_bin = joinpath(Sys.BINDIR, Base.julia_exename())

            for depwarn_flag in ("error", "yes")
                sub_sd = mktempdir(sd)
                cmd = addenv(`$julia_bin --startup-file=no --threads=1 --depwarn=$depwarn_flag --project=$repo_root $loop_script`,
                             "PALETTE_STATE_DIR" => sub_sd,
                             "OPENBLAS_NUM_THREADS" => "1")

                # Session 1: first-ever Api.codegraph + using UUIDs + UUID struct + failed `using Pharos` + successful `using .Pharos` before error (HI-M1)
                reqs1 = join([
                    JSON.json(Dict("request_id" => "1", "kind" => "EXECUTE",
                        "code" => "g = Api.codegraph($(repr(repo))); length(Api.definitions(\"_ProbeTag\"; graph=g))")),
                    JSON.json(Dict("request_id" => "2", "kind" => "EXECUTE",
                        "code" => "using UUIDs; struct _W9AUuidBox; id::UUID; end; box = _W9AUuidBox(uuid4()); box.id")),
                    JSON.json(Dict("request_id" => "3", "kind" => "EXECUTE",
                        "code" => "using Pharos; 1")),
                    JSON.json(Dict("request_id" => "3b", "kind" => "EXECUTE",
                        "code" => "using .Pharos; error(\"intentional_after_using_dot_pharos\")")),
                ], "\n") * "\n"
                out1 = IOBuffer(); err1 = IOBuffer()
                p1 = open(pipeline(cmd; stdout=out1, stderr=err1), "w")
                write(p1, reqs1); close(p1); wait(p1)
                @test success(p1)
                s_out1 = String(take!(out1)); s_err1 = String(take!(err1))
                combined1 = s_out1 * "\n" * s_err1
                @test !occursin("Detected access to binding", combined1)
                @test !occursin("Main.UUIDs", combined1)
                @test !occursin("WARNING:", s_err1)
                lines1 = filter(!isempty, split(s_out1, '\n'))
                @test length(lines1) == 5  # HELLO + 4 RESULT
                r1 = JSON.parse(lines1[2])
                @test r1["success"] == true
                @test r1["data"] == 1
                @test r1["costs"]["codegraph"][1]["seconds"] < 0.5
                r2 = JSON.parse(lines1[3])
                @test r2["success"] == true
                r3 = JSON.parse(lines1[4])
                @test r3["success"] == false
                r3b = JSON.parse(lines1[5])
                @test r3b["success"] == false

                # Session 2: revival preserves _W9AUuidBox AND unqualified CodeGraph from `using .Pharos`, without stale `using Pharos`
                reqs2 = join([
                    JSON.json(Dict("request_id" => "4", "kind" => "EXECUTE",
                        "code" => "(box.id isa UUID, length(Api.definitions(\"probe_fn\"; root=$(repr(repo)))), CodeGraph === Pharos.CodeGraph)")),
                ], "\n") * "\n"
                out2 = IOBuffer(); err2 = IOBuffer()
                p2 = open(pipeline(cmd; stdout=out2, stderr=err2), "w")
                write(p2, reqs2); close(p2); wait(p2)
                @test success(p2)
                s_out2 = String(take!(out2)); s_err2 = String(take!(err2))
                combined2 = s_out2 * "\n" * s_err2
                @test !occursin("Detected access to binding", combined2)
                @test !occursin("Main.UUIDs", combined2)
                @test !occursin("WARNING:", s_err2)
                lines2 = filter(!isempty, split(s_out2, '\n'))
                @test length(lines2) == 2  # HELLO + 1 RESULT
                r4 = JSON.parse(lines2[2])
                @test r4["success"] == true
                @test r4["data"] == Any[true, 1, true]
                @test !any(msg -> occursin("using Pharos", string(msg)), get(r4["revival"], "lost", Any[]))
            end
        finally
            Palette.STATE_DIR[] = old_sd
            Palette.WORKSPACE_ROOT[] = old_ws
            Palette.reset_kernel_state!(; process=true)
            rm(sd; recursive=true, force=true)
            rm(repo; recursive=true, force=true)
        end
    end

end
