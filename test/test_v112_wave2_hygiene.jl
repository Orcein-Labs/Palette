using Test
using Palette

isdefined(@__MODULE__, :Pharos) || (const Pharos = Palette.Pharos)

@testset "Palette v1.1.2 Wave 2: sandbox_eval ENAMETOOLONG/check_bounds, reference! Call-Scoped Guard & NeuralLSP Ext" begin
    @testset "W2-1: sandbox_eval defaults to check_bounds=:auto and guards >255B / multiline code strings" begin
        r_default = Api.sandbox_eval("println(Base.JLOptions().check_bounds)"; project="")
        @test r_default.ok === true
        @test strip(r_default.stdout) == "0"

        # >255B single-line and multiline string literals inside execute_turn must NOT hit ENAMETOOLONG
        old_state = Palette.GLOBAL_STATE[]
        old_ws = Palette.WORKSPACE_ROOT[]
        ws = mktempdir()
        try
            Palette.WORKSPACE_ROOT[] = ws
            Palette.GLOBAL_STATE[] = Palette.KernelState()
            long_single = "println(42); # " * repeat("x", 320)
            long_multi = "println(43)\n# " * repeat("y", 320)
            t1, _ = Palette.execute_turn(
                "Api.sandbox_eval(" * repr(long_single) * "; project=\"\")",
                30.0,
            )
            @test t1[1].result.success === true
            @test t1[1].result.data.ok === true
            @test strip(t1[1].result.data.stdout) == "42"

            t2, _ = Palette.execute_turn(
                "Api.sandbox_eval(" * repr(long_multi) * "; project=\"\")",
                30.0,
            )
            @test t2[1].result.success === true
            @test t2[1].result.data.ok === true
            @test strip(t2[1].result.data.stdout) == "43"

            # Direct note_file! and _statement_path_tokens guard >255B, multiline, and include_string inline source
            @test Palette.note_file!(repeat("a", 300), 1) === nothing
            @test Palette.note_file!("line1\nline2.jl", 1) === nothing
            @test isempty(Palette._statement_path_tokens(Meta.parseall(repr(repeat("z", 300)))))
            @test isempty(Palette._statement_path_tokens(Meta.parseall("Base.include_string(@__MODULE__, \"src/turn.jl\")")))
            t_inc, _ = Palette.execute_turn("Base.include_string(@__MODULE__, \"_w2_inc_val = 77; # " * repeat("q", 320) * "\")", 30.0)
            @test t_inc[1].result.success === true
            @test t_inc[1].result.data == 77
        finally
            Palette.WORKSPACE_ROOT[] = old_ws
            Palette.GLOBAL_STATE[] = old_state
            rm(ws; recursive=true, force=true)
        end
    end

    @testset "W2-2: Api.reference! fast-fails on ephemeral call-scoped functions" begin
        _w2_ref_impl(x::Float64) = x + 100.0

        # 1. Non-singleton closure capturing local
        c = 2.0
        clos = x::Float64 -> x + c
        t0 = time()
        err_clos = try
            Api.reference!(clos, Tuple{Float64}, _w2_ref_impl)
            nothing
        catch e
            e
        end
        @test time() - t0 < 2.0
        @test err_clos isa ErrorException
        @test occursin("closure", lowercase(err_clos.msg)) || occursin("non-singleton", lowercase(err_clos.msg))

        # 2. Anonymous lambda
        anon = x::Float64 -> x + 1.0
        t1 = time()
        err_anon = try
            Api.reference!(anon, Tuple{Float64}, _w2_ref_impl)
            nothing
        catch e
            e
        end
        @test time() - t1 < 2.0
        @test err_anon isa ErrorException
        @test occursin("anonymous", lowercase(err_anon.msg)) || occursin("call-scoped", lowercase(err_anon.msg))

        # 3. Local closure capturing a variable inside a function body
        function _w2_make_local(offset::Float64)
            _w2_inner(x::Float64) = x + offset
            return _w2_inner
        end
        loc = _w2_make_local(3.0)
        t2 = time()
        err_loc = try
            Api.reference!(loc, Tuple{Float64}, _w2_ref_impl)
            nothing
        catch e
            e
        end
        @test time() - t2 < 2.0
        @test err_loc isa ErrorException

        # 4. Ephemeral eval_isolated module function
        iso_res = Api.eval_isolated("_iso_fn(x::Float64) = x + 1.0"; tests="_iso_fn")
        @test iso_res.ok
        iso_fn = iso_res.value
        t3 = time()
        err_iso = try
            Api.reference!(iso_fn, Tuple{Float64}, _w2_ref_impl)
            nothing
        catch e
            e
        end
        @test time() - t3 < 2.0
        @test err_iso isa ErrorException
        @test occursin("eval_isolated", err_iso.msg)
    end

    @testset "W2-3: PaletteNeuralLSPExt unloaded contract, weakdep Project.toml & live refresh/patch_file hook" begin
        withenv("PALETTE_NEURALLSP_PATH" => "0") do
            @test !Palette.neurallsp_available()
            @test !Api.neurallsp_available()
            expected_msg = "Load NeuralLSP (using NeuralLSP) to enable automatic NeuralLSP diagnostics"
            @test Palette.lint_on_refresh(String[]) == expected_msg
            @test Api.lint_file("nonexistent.jl") == expected_msg
            @test Api.lint_project(".") == expected_msg
        end

        proj = Base.parsed_toml(joinpath(dirname(@__DIR__), "Project.toml"))
        @test !haskey(get(proj, "deps", Dict{String, Any}()), "NeuralLSP")
        @test get(get(proj, "weakdeps", Dict{String, Any}()), "NeuralLSP", nothing) == "e7b3c9d1-4a2f-4e8b-9c10-2d6f8a1e3b5c"
        @test get(get(proj, "extensions", Dict{String, Any}()), "PaletteNeuralLSPExt", nothing) == "NeuralLSP"

        Palette._clear_lab_cache!()
        @test occursin("neurallsp_available", Api.lab("neurallsp"))
        @test occursin("lint_on_refresh", Api.lab(:lint_on_refresh))

        nlsp_env = strip(get(ENV, "PALETTE_NLSP_ROOT", ""))
        nlsp_candidates = String[
            normpath(joinpath(dirname(@__DIR__), "..", "Orcein Stack", "NeuralLSP")),
            normpath(joinpath(dirname(@__DIR__), "..", "NeuralLSP")),
        ]
        isempty(nlsp_env) || pushfirst!(nlsp_candidates, nlsp_env)
        nlsp_idx = findfirst(p -> isfile(joinpath(p, "Project.toml")), nlsp_candidates)
        nlsp_root = nlsp_idx === nothing ? "" : nlsp_candidates[nlsp_idx]
        if !isempty(nlsp_root) && isfile(joinpath(nlsp_root, "Project.toml"))
            r_ext = Api.sandbox_eval("""
            using Test, Palette
            push!(LOAD_PATH, $(repr(nlsp_root)))
            using NeuralLSP

            @test Palette.neurallsp_available()
            @test Api.neurallsp_available()

            repo = mktempdir()
            old_ws = Palette.WORKSPACE_ROOT[]
            try
                fp = joinpath(repo, "bad.jl")
                write(fp, "struct GoodS\\n    x::Int\\nend\\n")
                g = Api.codegraph!(repo)
                # Warm extension hook once so <20ms latency check measures steady state
                sleep(0.05)
                write(fp, "struct BadS\\n    x::Any\\nend\\n")
                Pharos.refresh!(g; files=["bad.jl"])
                @test haskey(g.last, "neurallsp")
                nl1 = g.last["neurallsp"]
                @test nl1.ok === false
                @test nl1.warning_count >= 1
                @test any(d -> d.code == "NLSP-S0002", nl1.diagnostics)

                # Timed steady-state refresh + patch_file (< 50 ms comfortably, typically < 20 ms)
                ap = Api.patch_file(fp, "x::Any", "x::Float64"; graph=g)
                @test ap.ok && ap.applied
                @test ap.neurallsp !== nothing
                @test ap.neurallsp.ok === true
                @test ap.neurallsp.warning_count == 0
                @test ap.neurallsp.elapsed_ms < 200.0
            finally
                Api.codegraph!(nothing)
                Palette.WORKSPACE_ROOT[] = old_ws
                rm(repo; recursive=true, force=true)
            end
            """; project=dirname(@__DIR__), timeout_s=120.0)
            @test r_ext.ok === true
        else
            @test_skip isfile(joinpath(nlsp_candidates[1], "Project.toml"))
        end
    end

    @testset "CodeGraph (root, digest) Revival Rehydration & Api.workspace_git_board" begin
        # 1. Pharos.CodeGraph binding persists (root, digest) and rehydrates without landing in `lost`
        r_cg = Api.sandbox_eval("""
        using Test, Palette
        const Pharos = Palette.Pharos

        repo = mktempdir()
        state = mktempdir()
        old_ws = Palette.WORKSPACE_ROOT[]
        old_state = Palette.STATE_DIR[]
        try
            write(joinpath(repo, "mod.jl"), "foo(x) = x + 1\\n")
            Palette.WORKSPACE_ROOT[] = repo
            Palette.STATE_DIR[] = state
            g0 = Palette.codegraph(repo)
            expected_digest = Pharos.digest(g0)

            mod = Palette.get_kernel_state().eval_module
            Core.eval(mod, :(g_live = \$g0))
            m = Palette.snapshot_state!(1)
            cg_entries = filter(b -> b["name"] == "g_live", m["bindings"])
            @test length(cg_entries) == 1
            b_entry = cg_entries[1]
            @test b_entry["class"] == "codegraph"
            @test b_entry["codegraph"]["root"] == String(g0.root)
            @test b_entry["codegraph"]["digest"] == String(expected_digest)

            # Clear live cache & binding, then revive from persisted state manifest
            Palette._evict_codegraphs!()
            Core.eval(mod, :(g_live = nothing))
            Palette.revive_state!(; mode=:eager, revival_summary=:full)
            rev = Palette.Api.revival()
            @test isempty(rev["lost"])
            @test any(s -> occursin("g_live", s), rev["rebuilt"])
            mod_after = Palette.get_kernel_state().eval_module
            g_revived = Base.invokelatest(getfield, mod_after, :g_live)
            @test g_revived isa Pharos.CodeGraph
            @test g_revived.root == g0.root
            @test Pharos.digest(g_revived) == expected_digest
        finally
            Palette._evict_codegraphs!()
            Palette.WORKSPACE_ROOT[] = old_ws
            Palette.STATE_DIR[] = old_state
            rm(repo; recursive=true, force=true)
            rm(state; recursive=true, force=true)
        end
        """; project=dirname(@__DIR__), timeout_s=120.0)
        @test r_cg.ok === true

        # 2. Api.workspace_git_board handles .git dirs, worktree .git files, and non-git dirs
        tmp_base = mktempdir()
        non_git = mktempdir()
        try
            main_repo = joinpath(tmp_base, "main_repo")
            wt_dir = joinpath(tmp_base, "wt_feature")
            mkdir(main_repo)
            run(Cmd(`git init -b main`; dir=main_repo))
            run(Cmd(`git config user.email "test@example.com"`; dir=main_repo))
            run(Cmd(`git config user.name "Test"`; dir=main_repo))
            write(joinpath(main_repo, "README.md"), "hygiene test\n")
            run(Cmd(`git add README.md`; dir=main_repo))
            run(Cmd(`git commit -q -m "init"`; dir=main_repo))
            run(Cmd(`git worktree add -q -b darwin/test-wt $wt_dir`; dir=main_repo))

            # Worktree (.git file) + main repo (.git dir) + non-git dir
            roots = String[wt_dir, non_git, main_repo]
            board = Api.workspace_git_board(roots)
            @test length(board) == 3
            @test board[1].is_git === true
            @test board[1].is_worktree === true
            @test board[1].branch == "darwin/test-wt"
            @test !isempty(board[1].head)
            @test board[2].is_git === false
            @test board[2].is_worktree === false
            @test board[3].is_git === true
            @test board[3].is_worktree === false
            @test board[3].branch == "main"
            @test !isempty(board[3].head)
        finally
            rm(tmp_base; recursive=true, force=true)
            rm(non_git; recursive=true, force=true)
        end
    end

    @testset "package_environment: isfile(project) guard, .jl fallback & TOML warnings" begin
        ws = mktempdir()
        old_ws = Palette.WORKSPACE_ROOT[]
        old_proj = Base.ACTIVE_PROJECT[]
        try
            Palette.WORKSPACE_ROOT[] = ws

            # 1. Non-existent active project + valid `FooEnv.jl/Project.toml` fallback
            missing_proj = joinpath(ws, "does_not_exist", "Project.toml")
            Base.ACTIVE_PROJECT[] = missing_proj
            jl_pkg = joinpath(ws, "FooEnv.jl")
            mkdir(jl_pkg)
            write(joinpath(jl_pkg, "Project.toml"), "name = \"FooEnv\"\nuuid = \"11111111-2222-3333-4444-555555555555\"\n")
            res_ok = Api.environment("FooEnv")
            @test res_ok["status"] == "local_not_visible"
            @test jl_pkg in res_ok["local_paths"]
            @test isempty(res_ok["warnings"])

            # 2. Malformed active Project.toml and malformed candidate Project.toml log warnings cleanly
            bad_proj = joinpath(ws, "bad_active_Project.toml")
            write(bad_proj, "[deps\nbroken = ")
            Base.ACTIVE_PROJECT[] = bad_proj
            bad_pkg = joinpath(ws, "BadPkg")
            mkdir(bad_pkg)
            write(joinpath(bad_pkg, "Project.toml"), "name = [unclosed")
            res_warn = Api.environment("BadPkg")
            @test res_warn["status"] == "not_found_in_inspected_locations"
            @test any(w -> occursin("malformed active Project.toml", w), res_warn["warnings"])
            @test any(w -> occursin("malformed Project.toml", w), res_warn["warnings"])
        finally
            Base.ACTIVE_PROJECT[] = old_proj
            Palette.WORKSPACE_ROOT[] = old_ws
            rm(ws; recursive=true, force=true)
        end
    end

    @testset "Api.gguf_kv & Api.gguf_summary: streaming header-only reader" begin
        dir = mktempdir()
        try
            gguf_path = joinpath(dir, "synthetic_test.gguf")
            write_gguf_str(io, s) = begin
                write(io, htol(UInt64(ncodeunits(s))))
                write(io, codeunits(s))
            end
            write_kv_str(io, k, s) = begin
                write_gguf_str(io, k)
                write(io, htol(UInt32(8)))
                write_gguf_str(io, s)
            end
            write_kv_u32(io, k, v) = begin
                write_gguf_str(io, k)
                write(io, htol(UInt32(4)))
                write(io, htol(UInt32(v)))
            end

            open(gguf_path, "w") do io
                write(io, UInt8['G', 'G', 'U', 'F'])
                write(io, htol(UInt32(3)))    # version 3
                write(io, htol(UInt64(12)))   # n_tensors
                write(io, htol(UInt64(8)))    # n_kv
                write_kv_str(io, "general.architecture", "qwen3moe")
                write_kv_str(io, "general.name", "Synthetic-Test")
                write_kv_u32(io, "qwen3moe.block_count", 40)
                write_kv_u32(io, "qwen3moe.context_length", 32768)
                write_gguf_str(io, "tokenizer.chat_template")
                write(io, htol(UInt32(8)))
                write_gguf_str(io, "{% for m in messages %}{{ m.content }}{% endfor %}")
                # String array: tokenizer.ggml.tokens
                write_gguf_str(io, "tokenizer.ggml.tokens")
                write(io, htol(UInt32(9)))
                write(io, htol(UInt32(8)))
                write(io, htol(UInt64(3)))
                write_gguf_str(io, "<bos>")
                write_gguf_str(io, "<eos>")
                write_gguf_str(io, "hello")
                # Bool KV
                write_gguf_str(io, "tokenizer.ggml.add_bos_token")
                write(io, htol(UInt32(7)))
                write(io, UInt8(1))
                # High-bit UInt64 sentinel (> typemax(Int64), no InexactError)
                write_gguf_str(io, "general.high_u64")
                write(io, htol(UInt32(10)))
                write(io, htol(typemax(UInt64)))
                # Fake trailing tensor section (should never be read)
                write(io, zeros(UInt8, 4096))
            end

            @test Api.gguf_kv(gguf_path, "general.architecture") == "qwen3moe"
            @test Api.gguf_kv(gguf_path, "qwen3moe.block_count") == 40
            @test Api.gguf_kv(gguf_path, "tokenizer.ggml.add_bos_token") === true
            @test Api.gguf_kv(gguf_path, "general.high_u64") === typemax(UInt64)
            @test Api.gguf_kv(gguf_path, "tokenizer.ggml.tokens") == Any["<bos>", "<eos>", "hello"]
            @test Api.gguf_kv(gguf_path, "nonexistent.key"; default=:missing_sentinel) === :missing_sentinel

            sm = Api.gguf_summary(gguf_path)
            @test sm.version == 3
            @test sm.n_tensors == 12
            @test sm.n_kv == 8
            @test sm.kv["general.high_u64"] === typemax(UInt64)
            @test sm.architecture == "qwen3moe"
            @test sm.name == "Synthetic-Test"
            @test sm.block_count == 40
            @test sm.context_length == 32768
            @test sm.vocab_size == 3
            @test sm.has_chat_template === true
            @test occursin("messages", sm.chat_template)
            @test sm.kv["tokenizer.ggml.tokens"] == (kind = :array, elem_type = 8, length = 3)
            @test occursin("gguf_summary", Api.lab("gguf"))

            bad_magic = joinpath(dir, "bad.gguf")
            write(bad_magic, UInt8[0x00, 0x01, 0x02, 0x03])
            @test_throws ArgumentError Api.gguf_summary(bad_magic)
            @test_throws ArgumentError Api.gguf_kv(joinpath(dir, "missing.gguf"), "a")
        finally
            rm(dir; recursive=true, force=true)
        end
    end

    @testset "Stability Seal: Pharos/_try_parseall syntax checks & auto-quarantine dead revival bindings" begin
        ws = mktempdir()
        st = mktempdir()
        old_ws, old_st = Palette.WORKSPACE_ROOT[], Palette.STATE_DIR[]
        try
            # 1. Pharos _julia_entry captures parse error via _pharos_first_parse_error while keeping valid defs
            fe = Palette.Pharos._julia_entry("bad.jl", "ok_fn(x) = x + 1\nbroken(\n", "abc", (0.0, 0.0, 0.0, 0.0))
            @test fe.error !== nothing
            @test any(d -> d.name == "ok_fn", fe.definitions)

            # 2. file_definitions fails safe on syntax error without crashing revival
            bad_inc = joinpath(ws, "bad_inc.jl")
            write(bad_inc, "good_var = 1\nbroken(\n")
            @test isempty(Palette.file_definitions(bad_inc))

            # 3. Auto-quarantine dead revival definitions across restarts
            Palette.reset_kernel_state!(; process=true)
            Palette.WORKSPACE_ROOT[], Palette.STATE_DIR[] = ws, st
            Palette.execute(Palette.ExecuteCode("healthy_val = 777; good_add(x) = x + 1"))
            m = Palette.snapshot_state!(1)
            @test m !== nothing

            counter_path = joinpath(ws, "dead_eval_hits.txt")
            mpath = joinpath(st, "manifest.json")
            m_disk = JSON.parse(read(mpath, String))
            dead_code = "module _DeadRevivalProbe\n    open($(repr(counter_path)), \"a\") do io; println(io, \"hit\"); end\n    error(\"missing_dead_pkg\")\nend"
            push!(m_disk["definitions"], Dict{String, Any}(
                "call" => 1, "kind" => "def", "code" => dead_code,
                "names" => ["_DeadRevivalProbe"], "requires" => String[],
            ))
            push!(m_disk["bindings"], Dict{String, Any}(
                "name" => "_DeadRevivalProbe", "type" => "Module", "call" => 1,
                "const" => true, "class" => "definition", "check" => nothing,
                "files" => Any[], "origin" => Dict{String, Any}(),
            ))
            push!(m_disk["definitions"], Dict{String, Any}(
                "call" => 1, "kind" => "using", "code" => "using NonExistentDeadPkgXYZ",
                "names" => ["NonExistentDeadPkgXYZ"], "requires" => String[],
            ))
            push!(m_disk["bindings"], Dict{String, Any}(
                "name" => "NonExistentDeadPkgXYZ", "type" => "Module", "call" => 1,
                "const" => false, "class" => "import",
                "files" => Any[], "origin" => Dict{String, Any}(),
            ))
            write(mpath, JSON.json(m_disk))

            # Restart #1: tries dead entries once, fails, and quarantines them in manifest.json
            Palette.reset_kernel_state!()
            rep1 = Palette.revive_state!()
            @test isfile(counter_path)
            @test count(==('\n'), read(counter_path, String)) == 1
            @test occursin("not revived", rep1)
            @test occursin("_DeadRevivalProbe", rep1)
            @test occursin("NonExistentDeadPkgXYZ", rep1)
            @test Base.invokelatest(getglobal, Palette.get_kernel_state().eval_module, :healthy_val) == 777

            m_after1 = JSON.parse(read(mpath, String))
            dead_defs = filter(e -> "_DeadRevivalProbe" in get(e, "names", String[]) || "NonExistentDeadPkgXYZ" in get(e, "names", String[]), m_after1["definitions"])
            @test length(dead_defs) == 2
            @test all(e -> get(e, "quarantined", false) === true, dead_defs)

            # Follow-up snapshot keeps quarantine flags intact
            m2 = Palette.snapshot_state!(2)
            @test m2 !== nothing
            @test count(e -> get(e, "quarantined", false) === true, m2["definitions"]) == 2

            # Restart #2: quarantined entries are skipped (0 retries; counter stays at 1!)
            Palette.reset_kernel_state!()
            rep2 = Palette.revive_state!(; revival_summary=:compact)
            @test count(==('\n'), read(counter_path, String)) == 1
            @test occursin("quarantined=", rep2)
            obs2 = Api.revival()
            @test obs2["quarantined_count"] >= 2
            @test "_DeadRevivalProbe" in obs2["quarantined"]
            @test "NonExistentDeadPkgXYZ" in obs2["quarantined"]
            @test Base.invokelatest(getglobal, Palette.get_kernel_state().eval_module, :healthy_val) == 777

            # clear_revival_quarantine! strips quarantine state cleanly
            @test Palette.clear_revival_quarantine!() >= 2
            m_cleared = JSON.parse(read(mpath, String))
            @test !any(e -> get(e, "quarantined", false) === true, m_cleared["definitions"])
        finally
            Palette.reset_kernel_state!(; process=true)
            Palette.WORKSPACE_ROOT[], Palette.STATE_DIR[] = old_ws, old_st
            rm(ws; recursive=true, force=true)
            rm(st; recursive=true, force=true)
        end
    end
end
