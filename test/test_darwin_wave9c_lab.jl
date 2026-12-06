using Test
using Palette
using JSON

@testset "Darwin Wave 9C: Zero-Bloat Zero-Drift Api.lab + Turn-1 Door Card" begin
    @testset "Tier 0: Api.lab() pocket card & bucket views" begin
        card = Api.lab()
        @test card isa String
        @test card == Palette.lab()
        lines = split(card, '\n')
        @test length(lines) <= 15
        @test occursin("Palette Lab —", lines[1])
        for b in (:code, :perf, :branch, :oracle, :lab)
            @test occursin(":$b", card)
            bcard = Api.lab(b)
            @test bcard isa String
            @test occursin("Palette Lab [:$b]", bcard)
            @test occursin("Run Api.lab(:name)", bcard)
        end
        # Deterministic across repeated calls
        @test Api.lab() == Api.lab()
    end

    @testset "Zero-drift live Api auto-sync & Wave 10+ auto-classification" begin
        entries = Palette._lab_index()
        indexed_names = Set{Symbol}(e.name for e in entries)
        live_api_syms = Symbol[]
        for sym in names(Palette.Api; all=true, imported=false)
            s = string(sym)
            (sym === :Api || sym === :Palette || sym === :eval || sym === :include) && continue
            startswith(s, '#') && continue
            isdefined(Palette.Api, sym) || continue
            val = getfield(Palette.Api, sym)
            (val isa Function || val isa Module) || continue
            push!(live_api_syms, sym)
        end
        @test length(live_api_syms) >= 80
        missing_syms = [s for s in live_api_syms if !(s in indexed_names)]
        @test isempty(missing_syms)

        # Every entry lands in one of the 5 canonical buckets
        @test all(e -> e.bucket in Palette._LAB_BUCKETS, entries)

        # Future Wave 10+ hypothetical exports auto-classify deterministically without manual tables
        @test Palette._lab_classify_bucket(:future_codegraph_diff, "") === :code
        @test Palette._lab_classify_bucket(:future_simd_profile, "") === :perf
        @test Palette._lab_classify_bucket(:future_branch_rebase!, "") === :branch
        @test Palette._lab_classify_bucket(:future_sandbox_oracle, "") === :oracle
        @test Palette._lab_classify_bucket(:future_session_ping, "") === :lab

        # Promoted project tool auto-surfaces in _lab_index() and Api.lab("...")
        tmp_ws = mktempdir()
        old_ws = Palette.WORKSPACE_ROOT[]
        try
            Palette.WORKSPACE_ROOT[] = tmp_ws
            tdir = mkpath(joinpath(tmp_ws, ".palette", "tools"))
            code = "\"\"\"\n    w9c_demo_tool(x)\n\nCustom promoted demo helper.\n\"\"\"\nw9c_demo_tool(x) = x * 2\n"
            write(joinpath(tdir, "w9c_demo_tool.jl"), code)
            meta = Dict(
                "name" => "w9c_demo_tool",
                "stage" => "project",
                "source_sha256" => Palette.file_sha(joinpath(tdir, "w9c_demo_tool.jl")),
                "signatures" => ["w9c_demo_tool(x)"],
                "doc" => "Custom promoted demo helper.",
                "evidence" => [],
            )
            write(joinpath(tdir, "w9c_demo_tool.json"), JSON.json(meta, 2))
            Palette._clear_lab_cache!()
            hit = Api.lab("w9c_demo_tool")
            @test occursin("w9c_demo_tool", hit)
            @test occursin("project tool", hit)
            tcard = Api.lab(:w9c_demo_tool)
            @test occursin("w9c_demo_tool(x)", tcard)
        finally
            Palette.WORKSPACE_ROOT[] = old_ws
            Palette._clear_lab_cache!()
            rm(tmp_ws; recursive=true, force=true)
        end
    end

    @testset "Tier 1: Fuzzy + synonym search (never throws, deterministic)" begin
        q_alloc = Api.lab("alloc")
        @test occursin("alloc_breakdown", q_alloc)
        @test q_alloc == Api.lab("alloc")

        q_grep = Api.lab("grep")
        @test occursin("grep_defs", q_grep) || occursin("definitions", q_grep)

        q_git = Api.lab("git")
        @test occursin("branch!", q_git) || occursin("checkpoint!", q_git)

        q_bg = Api.lab("background")
        @test occursin("spawn_job", q_bg)

        q_simd = Api.lab("simd")
        @test occursin("inspect_ir", q_simd) || occursin("certify_kernel", q_simd)

        # Fuzzy typo query finds intended tool
        q_typo = Api.lab("bench_comp")
        @test occursin("bench_compare", q_typo)

        # Limit parameter respected
        q_lim = Api.lab("branch"; limit=3)
        match_lines = [l for l in split(q_lim, '\n') if startswith(l, "  ")]
        @test length(match_lines) <= 3

        # Empty/whitespace returns Tier 0 pocket card; unmatched never throws
        @test Api.lab("") == Api.lab()
        @test Api.lab("   ") == Api.lab()
        q_none = Api.lab("zzzzz_nonexistent_tool_999")
        @test q_none isa String
        @test occursin("No live Palette tools matched", q_none)
    end

    @testset "Tier 2: Live signatures, docstrings, recipes & gotchas" begin
        for sym in (:certify_kernel, :bench_compare, :use_codegraph!, :merge_branch!, :definitions, :sandbox_eval, :pin, :bind_mmap, :patch_file)
            c = Api.lab(sym)
            @test occursin("Signatures:", c)
            @test occursin("Recipe:", c)
            @test occursin("Gotcha:", c)
            @test occursin(string(sym), c)
        end

        # Function object dispatch (including Api.lab(Api.lab) -> tool card, not bucket!)
        @test Api.lab(Api.certify_kernel) == Api.lab(:certify_kernel)
        lab_self = Api.lab(Api.lab)
        @test occursin("Api.lab  [:lab]", lab_self)
        @test occursin("Signatures:", lab_self)
        @test occursin("Recipe:", lab_self)

        # Module & macro dispatch
        @test occursin("module Api.Pharos", Api.lab(Api.Pharos))
        @test occursin("@bench", Api.lab(Symbol("@bench")))

        # Unknown symbol falls back smoothly to fuzzy search without throwing
        fb = Api.lab(:bench_comp)
        @test occursin("No exact tool :bench_comp", fb)
        @test occursin("bench_compare", fb)
    end

    @testset "Turn-1 1-line door_card (0 bytes on turns 2..N) & PALETTE_DOOR_CARD=0 opt-out" begin
        old_dc = get(ENV, "PALETTE_DOOR_CARD", nothing)
        try
            delete!(ENV, "PALETTE_DOOR_CARD")
            Palette.reset_kernel_state!(; process=true)
            Palette.GLOBAL_STATE[] = Palette.KernelState()

            pipe = Base.link_pipe!(Pipe(); reader_supports_async=true, writer_supports_async=true)
            replies = Dict{String, Any}[]
            println(pipe.in, JSON.json(Dict("request_id" => "t1", "kind" => "EXECUTE", "code" => "1 + 1")))
            println(pipe.in, JSON.json(Dict("request_id" => "t2", "kind" => "EXECUTE", "code" => "2 + 2")))
            close(pipe.in)
            Palette.serve_requests(r -> push!(replies, deepcopy(r)), pipe.out, () -> false, "epoch-w9c-1")
            close(pipe)

            @test length(replies) == 2
            @test replies[1]["success"] === true
            @test haskey(replies[1], "door_card")
            dc = replies[1]["door_card"]
            @test dc isa String
            @test !occursin('\n', dc)
            @test length(dc) <= 140
            @test occursin("Api.lab()", dc)
            @test occursin("Api.lab(\"query\")", dc)
            @test occursin("Api.lab(:sym)", dc)
            # Literally 0 bytes on turn 2+
            @test !haskey(replies[2], "door_card")

            # Opt-out via PALETTE_DOOR_CARD=0
            ENV["PALETTE_DOOR_CARD"] = "0"
            Palette.reset_kernel_state!(; process=true)
            Palette.GLOBAL_STATE[] = Palette.KernelState()
            pipe2 = Base.link_pipe!(Pipe(); reader_supports_async=true, writer_supports_async=true)
            replies2 = Dict{String, Any}[]
            println(pipe2.in, JSON.json(Dict("request_id" => "o1", "kind" => "EXECUTE", "code" => "1 + 1")))
            close(pipe2.in)
            Palette.serve_requests(r -> push!(replies2, deepcopy(r)), pipe2.out, () -> false, "epoch-w9c-2")
            close(pipe2)
            @test length(replies2) == 1
            @test !haskey(replies2[1], "door_card")
        finally
            old_dc === nothing ? delete!(ENV, "PALETTE_DOOR_CARD") : (ENV["PALETTE_DOOR_CARD"] = old_dc)
            Palette.reset_kernel_state!(; process=true)
        end
    end

    @testset "1-time Auto-Tip Guard on Api.<typo> UndefVarError" begin
        Palette.reset_kernel_state!(; process=true)
        Palette.GLOBAL_STATE[] = Palette.KernelState()
        try
            # Happy turn emits zero tips and does not mark :api_typo seen
            r_ok, _ = Palette.handle_request(_ -> nothing, JSON.json(Dict("request_id" => "ok", "kind" => "EXECUTE", "code" => "1 + 1")), "ep-tip")
            @test r_ok["success"] === true
            @test isempty(Palette._SEEN_LAB_TIPS)

            # First typo fires once with closest Api symbol suggestion
            r_err1, _ = Palette.handle_request(_ -> nothing, JSON.json(Dict("request_id" => "e1", "kind" => "EXECUTE", "code" => "Api.bench_compar")), "ep-tip")
            @test r_err1["success"] === false
            @test occursin("Tip: did you mean Api.bench_compare?", r_err1["error"])
            @test :api_typo in Palette._SEEN_LAB_TIPS

            # Second typo in the same session does NOT repeat the tip (0 extra tip bytes)
            r_err2, _ = Palette.handle_request(_ -> nothing, JSON.json(Dict("request_id" => "e2", "kind" => "EXECUTE", "code" => "Api.certfy_kernl")), "ep-tip")
            @test r_err2["success"] === false
            @test !occursin("Tip: did you mean", r_err2["error"])

            # Reset clears _SEEN_LAB_TIPS
            Palette.reset_kernel_state!()
            @test isempty(Palette._SEEN_LAB_TIPS)
        finally
            Palette.reset_kernel_state!(; process=true)
        end
    end

    @testset "Api.help backward compatibility + in-turn execution" begin
        h0 = Palette.help()
        @test occursin(":Pharos", h0)
        @test occursin("Api.lab()", h0)
        @test Palette.help(:Pharos) == Api.help("Pharos")
        @test occursin("spawn_job", Api.help(:jobs))
        @test occursin("bench_compare", Api.help(:tools))
        @test_throws ArgumentError Palette.help(:nonexistent_topic_xyz)

        Palette.reset_kernel_state!()
        r = Palette.execute(Palette.ExecuteCode("occursin(\":code\", Api.lab()) && occursin(\"bench_compare\", Palette.lab(\"benchmark\"))"))
        @test r.result.success
        @test r.result.data === true
    end
end
