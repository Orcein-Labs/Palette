using Test
using Palette
using LinearAlgebra

isdefined(@__MODULE__, :Pharos) || (const Pharos = Palette.Pharos)

# Non-trivial functions with stdlib LinearAlgebra calls (`svd`) to test OverlayMethodTable
# under Julia 1.12+ InternalCodeCache (no `ci.owner === cache.owner` crash in OpaqueClosure).
_v112_cand_mat(A::Matrix{Float64}) = A * transpose(A)
function _v112_ref_polar(A::Matrix{Float64})
    F = svd(A)
    return F.U * F.Vt
end
@noinline _v112_nested_mat(A::Matrix{Float64}) = 2.0 .* _v112_cand_mat(A)

@testset "Palette v1.1.2 Wave 1: Reference Overlay, Pharos ctime/Error Reparse, Sniper & Sharding" begin
    @testset "V112-1: context=\"reference\" & with_reference with non-inlined stdlib calls (Julia 1.12 InternalCodeCache)" begin
        A = [3.0 1.0; 0.0 2.0]
        m_before = length(methods(_v112_cand_mat))
        try
            Palette.reference!(_v112_cand_mat, Tuple{Matrix{Float64}}, _v112_ref_polar)
            @test length(methods(_v112_cand_mat)) == m_before

            # Normal path unchanged
            @test _v112_cand_mat(A) ≈ A * transpose(A)

            # Direct & nested @noinline overlay execution (must NOT hit ci.owner === cache.owner!)
            Q_dir = Palette.with_reference(_v112_cand_mat, A)
            @test Q_dir' * Q_dir ≈ Matrix{Float64}(I, 2, 2) atol=1e-12
            Q_nest = Palette.with_reference(_v112_nested_mat, A)
            @test Q_nest ≈ 2.0 .* Q_dir atol=1e-12

            # End-to-end turn execution under context="reference"
            Palette.reset_kernel_state!(; process=true)
            t1, _ = Palette.execute_turn("""
            using LinearAlgebra
            _t_cand(M::Matrix{Float64}) = M .+ 1.0
            _t_ref(M::Matrix{Float64}) = begin
                F = svd(M)
                F.U * F.Vt
            end
            Palette.reference!(_t_cand, Tuple{Matrix{Float64}}, _t_ref)
            _t_cand([3.0 1.0; 0.0 2.0])
            """, 20.0)
            @test t1[1].result.success
            t_ref, _ = Palette.execute_turn("_t_cand([3.0 1.0; 0.0 2.0])", 20.0;
                context=Palette.context_spec("reference", nothing, "call"))
            @test t_ref[1].result.success
            Q_turn = t_ref[1].result.data
            @test Q_turn' * Q_turn ≈ Matrix{Float64}(I, 2, 2) atol=1e-12

            # Vararg Base & user calls under context="reference" (must pass isva=m.isva, no Tuple TypeError!)
            t_va, _ = Palette.execute_turn("zeros(Float32, 2)", 20.0;
                context=Palette.context_spec("reference", nothing, "call"))
            @test t_va[1].result.success
            @test t_va[1].result.data == Float32[0.0, 0.0]

            @test Palette.forget_reference!(_v112_cand_mat, Tuple{Matrix{Float64}})
            @test Palette.with_reference(_v112_nested_mat, A) ≈ 2.0 .* (A * transpose(A)) atol=1e-12
        finally
            Palette.forget_reference!(_v112_cand_mat, Tuple{Matrix{Float64}})
            Palette.reset_kernel_state!(; process=true)
        end
    end

    @testset "V112-2: Pharos same-second ctime (c < verified_at) & failed-file reparse" begin
        repo = mktempdir()
        try
            mkpath(joinpath(repo, "src"))
            broken_p = joinpath(repo, "src", "broken.jl")
            ok_p = joinpath(repo, "src", "ok.jl")
            write(ok_p, "v112_ok(x) = x + 1\n")
            write(broken_p, "function v112_broken(\n") # intentional syntax error!
            run(pipeline(`git -C $repo init -q`, stdout=devnull, stderr=devnull))
            run(`git -C $repo config user.name "Test"`)
            run(`git -C $repo config user.email "test@example.com"`)
            run(`git -C $repo add .`)
            run(`git -C $repo commit -q -m "init"`)

            g = Pharos.CodeGraph(repo)
            @test g.files["src/broken.jl"].error !== nothing
            @test g.files["src/ok.jl"].error === nothing

            # 1. Failed entry MUST bypass _stat_clean_check AND reparse cleanly on git_clean / full refresh
            sleep(0.05)
            Pharos.refresh!(g)
            @test g.last["strategy"] === :git_incremental
            @test "src/broken.jl" in g.last["reparsed_paths"]
            @test g.files["src/broken.jl"].error !== nothing

            # Full refresh with unchanged stamp MUST still reparse broken.jl!
            Pharos.refresh!(g; full=true)
            @test "src/broken.jl" in g.last["reparsed_paths"]

            # 2. Strict same-second/equal-timestamp ctime guard (`c < verified_at`, not `<=`)
            write(broken_p, "v112_broken(x) = x * 2\n")
            run(`git -C $repo add .`)
            run(`git -C $repo commit -q -m "fix broken"`)
            sleep(0.05)
            Pharos.refresh!(g)
            @test g.files["src/broken.jl"].error === nothing
            sleep(0.05)
            Pharos.refresh!(g)
            @test g.last["strategy"] === :git_clean
            @test g.last["git_forks"] == 0

            meta = Pharos._GIT_STAT_CACHE[g]
            max_c = maximum(Float64(lstat(joinpath(repo, rel)).ctime) for rel in keys(g.files))
            # Force verified_at == max_c (exact same-second tie): strict `<` MUST invalidate!
            Pharos._update_git_stat_meta!(g, true; git_info=Pharos._resolve_git_dirs(repo), verified_at=max_c)
            meta_tie = Pharos._GIT_STAT_CACHE[g]
            @test meta_tie.verified_at == max_c
            @test !Pharos._stat_clean_check(g, meta_tie, time(); git_info=Pharos._resolve_git_dirs(repo))

            # 3. Deterministic HI-Claude repro: same-size rewrite + `touch -r ref` (`ctime` changed, `mtime`/`size`/dir untouched)
            a_p = joinpath(repo, "src", "a.jl")
            ref_p = tempname()
            write(a_p, "foo(x) = 1\n")
            run(`git -C $repo add src/a.jl`)
            run(`git -C $repo commit -q -m "add a.jl"`)
            g_a = Pharos.CodeGraph(repo)
            sleep(0.05)
            Pharos.refresh!(g_a)
            sleep(0.05)
            Pharos.refresh!(g_a)
            @test g_a.last["strategy"] === :git_clean
            @test [d.name for d in g_a.files["src/a.jl"].definitions] == ["foo"]

            run(`cp -p $a_p $ref_p`)
            write(a_p, "bar(x) = 1\n")
            run(`touch -r $ref_p $a_p`)
            rm(ref_p; force=true)
            Pharos.refresh!(g_a)
            g_fresh = Pharos.CodeGraph(repo)
            @test [d.name for d in g_a.files["src/a.jl"].definitions] ==
                  [d.name for d in g_fresh.files["src/a.jl"].definitions] == ["bar"]
        finally
            rm(repo; recursive=true, force=true)
        end
    end

    @testset "V112-3: Pharos.sniper_tests & Api.sniper_tests fail-closed guarantees" begin
        repo = mktempdir()
        probe_dir = joinpath(repo, "probes")
        try
            mkpath(joinpath(repo, "src"))
            mkpath(joinpath(repo, "test"))
            mkpath(joinpath(repo, "runtime", "host", "src"))
            mkpath(probe_dir)
            write(joinpath(probe_dir, "probe_a.jl"), "@assert 1 == 1\n")

            write(joinpath(repo, "Project.toml"), "name = \"SniperDemo\"\nuuid = \"11111111-2222-3333-4444-555555555555\"\n")
            write(joinpath(repo, "src", "SniperDemo.jl"), "module SniperDemo\nentry_demo(x) = x\nend\n")
            write(joinpath(repo, "src", "mod_a.jl"), "fn_a(x) = x + 1\nfn_a2(x) = fn_a(x) * 2\n")
            write(joinpath(repo, "src", "mod_b.jl"), "fn_b(x) = x - 1\n")
            write(joinpath(repo, "src", "mod_c.jl"), "fn_c(x) = x + 10\n")
            write(joinpath(repo, "src", "chain.jl"), "ch0(x) = x\nch1(x) = ch0(x)\nch2(x) = ch1(x)\nch3(x) = ch2(x)\nch4(x) = ch3(x)\n")
            write(joinpath(repo, "src", "macros.jl"), "macro m_demo(x) return x end\n")
            write(joinpath(repo, "src", "types.jl"), "struct SLayout\n    a::Int\nend\nBase.show(io::IO, s::SLayout) = print(io, s.a)\n")
            write(joinpath(repo, "src", "unmapped.jl"), "fn_orphan(x) = x + 99\n")
            write(joinpath(repo, "test", "runtests.jl"), "include(\"test_a.jl\")\ninclude(\"test_b.jl\")\ninclude(\"test_c.jl\")\ninclude(\"test_d.jl\")\n")
            write(joinpath(repo, "test", "test_a.jl"), "using Test\n@test fn_a2(2) == 6\n")
            write(joinpath(repo, "test", "test_b.jl"), "using Test\n@test fn_b(2) == 1\n")
            write(joinpath(repo, "test", "test_c.jl"), "using Test\n@test fn_c(2) == 12\n")
            write(joinpath(repo, "test", "test_d.jl"), "using Test\n@test ch3(1) == 1\n")
            write(joinpath(repo, "runtime", "host", "src", "broker.rs"), "pub fn tick() {}\n")

            run(pipeline(`git -C $repo init -q`, stdout=devnull, stderr=devnull))
            run(`git -C $repo config user.name "Test"`)
            run(`git -C $repo config user.email "test@example.com"`)
            run(`git -C $repo add .`)
            run(`git -C $repo commit -q -m "base"`)
            base_sha = strip(read(`git -C $repo rev-parse HEAD`, String))

            # 1. Localized edit inside fn_a -> sniper mode selecting ONLY test/test_a.jl (1/4 = 0.25 <= 0.40)
            write(joinpath(repo, "src", "mod_a.jl"), "fn_a(x) = x + 2\nfn_a2(x) = fn_a(x) * 2\n")
            run(`git -C $repo commit -am "edit fn_a" -q`)
            p_hit = Api.sniper_tests(repo; base_ref=base_sha, head_ref="HEAD", probe_dir=probe_dir)
            @test p_hit isa Pharos.SniperPlan
            @test p_hit.mode === :sniper
            @test p_hit.changed_symbols == ["fn_a"]
            @test p_hit.selected_julia_tests == ["test/test_a.jl"]
            @test p_hit.blast_ratio == 0.25
            @test p_hit.probes == [joinpath(probe_dir, "probe_a.jl")]

            # 2. Explicit base_ref missing -> fail-closed E1
            @test Pharos.sniper_tests(repo).mode === :full

            # 3. Blast ratio > max_blast_ratio (0.25 > 0.20) -> fail-closed E6
            p_cap = Pharos.sniper_tests(repo; base_ref=base_sha, head_ref="HEAD", max_blast_ratio=0.20)
            @test p_cap.mode === :full
            @test any(r -> startswith(r, "E6_blast_ratio_exceeded"), p_cap.escalation_reasons)

            # 4. Critical files -> fail-closed E2 (including Project.toml package entrypoint src/SniperDemo.jl)
            for crit in ("Project.toml", "Manifest.toml", "Cargo.toml", "Cargo.lock",
                         "test/runtests.jl", "src/Palette.jl", "src/precompile_workload.jl",
                         "src/SniperDemo.jl", "runtime/host/src/broker.rs")
                pc = Pharos.sniper_tests(repo; changed_files=[crit])
                @test pc.mode === :full
                @test any(r -> startswith(r, "E2_"), pc.escalation_reasons)
            end

            # 4b. P1-4: Direct changed_files (without git diff hunks) MUST still enforce E3/E4 def guards
            p_cf_st = Pharos.sniper_tests(repo; changed_files=["src/types.jl"])
            @test p_cf_st.mode === :full
            @test any(r -> startswith(r, "E4_struct_layout"), p_cf_st.escalation_reasons)
            @test any(r -> startswith(r, "E4_foreign_method_extension"), p_cf_st.escalation_reasons)

            p_cf_mac = Pharos.sniper_tests(repo; changed_files=["src/macros.jl"])
            @test p_cf_mac.mode === :full
            @test any(r -> startswith(r, "E3_definition_kind:macro"), p_cf_mac.escalation_reasons)

            # 4c. P1-2: Impact depth truncation MUST fail closed (E5_impact_truncated)
            b_chain = strip(read(`git -C $repo rev-parse HEAD`, String))
            write(joinpath(repo, "src", "chain.jl"), "ch0(x) = x + 1\nch1(x) = ch0(x)\nch2(x) = ch1(x)\nch3(x) = ch2(x)\nch4(x) = ch3(x)\n")
            run(`git -C $repo commit -am "edit ch0" -q`)
            p_trunc = Pharos.sniper_tests(repo; base_ref=b_chain, head_ref="HEAD", max_depth=2)
            @test p_trunc.mode === :full
            @test any(r -> startswith(r, "E5_impact_truncated:ch0"), p_trunc.escalation_reasons)

            # 4d. P1-3: Inline core call inside test/runtests.jl MUST fail closed (E5_inline_runtests_impacted)
            write(joinpath(repo, "test", "runtests.jl"), "include(\"test_a.jl\")\ninclude(\"test_b.jl\")\ninclude(\"test_c.jl\")\ninclude(\"test_d.jl\")\n@assert fn_b(2) == 1\n")
            run(`git -C $repo commit -am "inline runtests ref" -q`)
            b_inl = strip(read(`git -C $repo rev-parse HEAD`, String))
            write(joinpath(repo, "src", "mod_b.jl"), "fn_b(x) = x - 2\n")
            run(`git -C $repo commit -am "edit fn_b" -q`)
            p_inl = Pharos.sniper_tests(repo; base_ref=b_inl, head_ref="HEAD")
            @test p_inl.mode === :full
            @test "E5_inline_runtests_impacted" in p_inl.escalation_reasons

            # 4e. P1-5: Filename with spaces parsed cleanly via +++ b/... and -c core.quotepath=false
            b_sp = strip(read(`git -C $repo rev-parse HEAD`, String))
            write(joinpath(repo, "src", "space mod.jl"), "fn_space(x) = x + 5\n")
            write(joinpath(repo, "test", "test_d.jl"), "using Test\n@test ch3(1) == 1\n@test fn_space(1) == 6\n")
            run(`git -C $repo add "src/space mod.jl" "test/test_d.jl"`)
            run(`git -C $repo commit -m "add spaced file" -q`)
            b_sp2 = strip(read(`git -C $repo rev-parse HEAD`, String))
            write(joinpath(repo, "src", "space mod.jl"), "fn_space(x) = x + 6\n")
            run(`git -C $repo commit -am "edit spaced file" -q`)
            p_sp = Pharos.sniper_tests(repo; base_ref=b_sp2, head_ref="HEAD")
            @test "src/space mod.jl" in p_sp.changed_files
            @test p_sp.mode === :sniper
            @test p_sp.selected_julia_tests == ["test/test_d.jl"]

            # 5. Unmapped source edit -> fail-closed E6 zero mapped tests
            p_zero = Pharos.sniper_tests(repo; changed_files=["src/unmapped.jl"])
            @test p_zero.mode === :full
            @test "E6_zero_mapped_tests" in p_zero.escalation_reasons

            # 6. Struct / foreign method / macro / @eval / top-level edits via real git commits -> E3/E4/E5
            b2 = strip(read(`git -C $repo rev-parse HEAD`, String))
            write(joinpath(repo, "src", "types.jl"), "struct SLayout\n    a::Int\n    b::Int\nend\nBase.show(io::IO, s::SLayout) = print(io, s.a)\n")
            run(`git -C $repo commit -am "edit struct" -q`)
            p_st = Pharos.sniper_tests(repo; base_ref=b2, head_ref="HEAD")
            @test p_st.mode === :full && any(r -> startswith(r, "E4_struct_layout"), p_st.escalation_reasons)

            b3 = strip(read(`git -C $repo rev-parse HEAD`, String))
            write(joinpath(repo, "src", "types.jl"), "struct SLayout\n    a::Int\n    b::Int\nend\nBase.show(io::IO, s::SLayout) = print(io, s.a, s.b)\n")
            run(`git -C $repo commit -am "edit foreign" -q`)
            p_fm = Pharos.sniper_tests(repo; base_ref=b3, head_ref="HEAD")
            @test p_fm.mode === :full && any(r -> startswith(r, "E4_foreign_method_extension"), p_fm.escalation_reasons)

            b4 = strip(read(`git -C $repo rev-parse HEAD`, String))
            write(joinpath(repo, "src", "macros.jl"), "macro m_demo(x) return esc(x) end\n")
            run(`git -C $repo commit -am "edit macro" -q`)
            p_mac = Pharos.sniper_tests(repo; base_ref=b4, head_ref="HEAD")
            @test p_mac.mode === :full && any(r -> startswith(r, "E3_definition_kind:macro"), p_mac.escalation_reasons)

            # 7. Blocker #2: Deleted definition in pure deletion hunk MUST resolve deleted symbol & impacted test!
            write(joinpath(repo, "src", "del_mod.jl"), "keep_a(x) = x + 1\ngone_b(x) = x + 2\nkeep_c(x) = x + 3\n")
            write(joinpath(repo, "test", "test_ka.jl"), "using Test\n@test keep_a(1) == 2\n")
            write(joinpath(repo, "test", "test_gb.jl"), "using Test\n@test gone_b(1) == 3\n")
            write(joinpath(repo, "test", "test_kc.jl"), "using Test\n@test keep_c(1) == 4\n")
            write(joinpath(repo, "test", "runtests.jl"),
                  "include(\"test_a.jl\")\ninclude(\"test_b.jl\")\ninclude(\"test_c.jl\")\ninclude(\"test_d.jl\")\ninclude(\"test_ka.jl\")\ninclude(\"test_gb.jl\")\ninclude(\"test_kc.jl\")\n")
            run(`git -C $repo add src/del_mod.jl test/test_ka.jl test/test_gb.jl test/test_kc.jl test/runtests.jl`)
            run(`git -C $repo commit -m "add keep_a gone_b keep_c" -q`)
            b_del = strip(read(`git -C $repo rev-parse HEAD`, String))
            write(joinpath(repo, "src", "del_mod.jl"), "keep_a(x) = x + 1\nkeep_c(x) = x + 3\n")
            run(`git -C $repo commit -am "delete gone_b" -q`)
            p_del = Pharos.sniper_tests(repo; base_ref=b_del, head_ref="HEAD")
            @test p_del.mode === :full || ("test/test_gb.jl" in p_del.selected_julia_tests)
            @test "gone_b" in p_del.changed_symbols

            # Unresolvable deleted definition (callable functor `(::SLayout)(x) = x`) -> fail-closed E5_deleted_definition_unresolved
            write(joinpath(repo, "src", "del_mod.jl"), "keep_a(x) = x + 1\n(::SLayout)(x) = x\nkeep_c(x) = x + 3\n")
            run(`git -C $repo commit -am "add functor" -q`)
            b_fun = strip(read(`git -C $repo rev-parse HEAD`, String))
            write(joinpath(repo, "src", "del_mod.jl"), "keep_a(x) = x + 1\nkeep_c(x) = x + 3\n")
            run(`git -C $repo commit -am "delete functor" -q`)
            p_unres = Pharos.sniper_tests(repo; base_ref=b_fun, head_ref="HEAD")
            @test p_unres.mode === :full
            @test any(r -> startswith(r, "E5_deleted_definition_unresolved"), p_unres.escalation_reasons)

            # 8. Blocker #3: Dirty worktree prepending lines MUST NOT mis-map HEAD hunks (fail-closed E5_dirty_worktree_for_head_ref)
            b_kc = strip(read(`git -C $repo rev-parse HEAD`, String))
            write(joinpath(repo, "src", "del_mod.jl"), "keep_a(x) = x + 1\nkeep_c(x) = x + 4\n")
            run(`git -C $repo commit -am "edit keep_c" -q`)
            # Also test head_ref != HEAD mismatch
            p_href = Pharos.sniper_tests(repo; base_ref=b_del, head_ref=b_kc)
            @test p_href.mode === :full && any(r -> startswith(r, "E5_head_ref_mismatch"), p_href.escalation_reasons)
            # Dirty uncommitted prepend shifting line numbers
            write(joinpath(repo, "src", "del_mod.jl"), "pad1(x) = x\npad2(x) = x\nkeep_a(x) = x + 1\nkeep_c(x) = x + 4\n")
            p_dirty = Pharos.sniper_tests(repo; base_ref=b_kc, head_ref="HEAD")
            @test p_dirty.mode === :full
            @test any(r -> startswith(r, "E5_dirty_worktree_for_head_ref"), p_dirty.escalation_reasons)
            run(`git -C $repo checkout -- src/del_mod.jl`)
            # Dirty non-diffed test/caller file MUST ALSO escalate fail-closed to :full!
            write(joinpath(repo, "test", "test_kc.jl"), "using Test\n@test keep_c(1) == 5\n")
            p_dirty_test = Pharos.sniper_tests(repo; base_ref=b_kc, head_ref="HEAD")
            @test p_dirty_test.mode === :full && "E5_dirty_worktree_for_head_ref:test/test_kc.jl" in p_dirty_test.escalation_reasons
            run(`git -C $repo checkout -- test/test_kc.jl`)

            # 9. Non-Blocker #4: Incomplete changed_files alongside base_ref -> E5_changed_files_incomplete
            p_inc = Pharos.sniper_tests(repo; base_ref=b_kc, head_ref="HEAD", changed_files=["src/mod_a.jl"])
            @test p_inc.mode === :full
            @test any(r -> startswith(r, "E5_changed_files_incomplete"), p_inc.escalation_reasons)

            # 10. Non-Blocker #5: .txt/.md inside test/ or src/ MUST NOT ignore; root README.md stays doc-only :sniper
            p_txt_test = Pharos.sniper_tests(repo; changed_files=["test/fixtures/sample.txt"])
            @test p_txt_test.mode === :full
            p_md_src = Pharos.sniper_tests(repo; changed_files=["src/prompt.md"])
            @test p_md_src.mode === :full
            p_readme = Pharos.sniper_tests(repo; changed_files=["README.md"])
            @test p_readme.mode === :sniper && isempty(p_readme.selected_julia_tests)

            # Api.lab discovery
            lab_s = Api.lab("sniper")
            @test occursin("sniper_tests", lab_s)
        finally
            rm(repo; recursive=true, force=true)
        end
    end

    @testset "V112-4: bench_compare rtol=:auto / atol=:auto & WAVE_TEST_FILES partition" begin
        a = Float32[1.0f0, 2.0f0, 3.0f0]
        f1(v) = v .* 1.0f0
        f2(v) = v .* (1.0f0 + 1.0f-6)
        r_strict = Api.bench_compare(f1, f2, a; samples=3, warmup=1)
        @test r_strict.parity_ok === false
        r_auto = Api.bench_compare(f1, f2, a; samples=3, warmup=1, rtol=:auto)
        @test r_auto.parity_ok === true
        @test_throws ArgumentError Api.bench_compare(f1, f2, a; samples=3, rtol=:bogus)

        # Verify canonical WAVE_TEST_FILES shard partition is 100% disjoint and exhaustive
        runtests_path = joinpath(@__DIR__, "runtests.jl")
        src = read(runtests_path, String)
        m = match(r"const\s+WAVE_TEST_FILES\s*=\s*\((.*?)\)"s, src)
        @test m !== nothing
        wfiles = String[String(mm.captures[1]) for mm in eachmatch(r"\"([^\"]+\.jl)\"", m.captures[1])]
        @test "test_v112_wave1.jl" in wfiles
        for nsh in (1, 2, 4, 5)
            seen = String[]
            for k in 1:nsh, (idx, f) in enumerate(wfiles)
                (nsh == 1 || mod1(idx, nsh) == k) && push!(seen, f)
            end
            @test sort(seen) == sort(wfiles)
            @test length(unique(seen)) == length(wfiles)
        end

        # P1-1: Deterministic __SHARD_COUNTS__ trailer parsing (ignores noisy nested summary text)
        sh_mod = Module(:_ShardedRunnerTest)
        Base.include(sh_mod, joinpath(dirname(@__DIR__), "scripts", "run_sharded_tests.jl"))
        noisy = "Test Summary: | Pass Total Time\n  nested | 999 999 0.1s\n__SHARD_COUNTS__ shard=2 pass=120 fail=0 err=0 broken=1\n"
        c2 = Base.invokelatest(sh_mod.parse_shard_counts, noisy, 2)
        @test c2 == (pass=120, fail=0, err=0, broken=1)
        @test_throws ErrorException Base.invokelatest(sh_mod.parse_shard_counts, "no trailer here", 2)
        @test_throws ErrorException Base.invokelatest(sh_mod.parse_shard_counts, "__SHARD_COUNTS__ shard=3 pass=10 fail=0 err=0 broken=0\n", 2)
    end

    @testset "V112-5: revival active_project remap guard & certify_kernel cold_throw_alloc_sites split" begin
        cur_proj = joinpath(pkgdir(Palette), "Project.toml")
        stale = "/" * "home/someone/.local/share/palette/versions/local-wave1-20261121-170319/Project.toml"
        @test Palette._remap_stale_palette_project(stale) == cur_proj
        @test Palette._remap_stale_palette_project("/tmp/my_user_proj/Project.toml") == "/tmp/my_user_proj/Project.toml"

        # Function with cold throw string formatting on error path, 0 B on normal path:
        # allow_mut=true, allow_alloc=false MUST pass (`alloc_sites` empty, `cold_throw_alloc_sites` populated)
        _v112_guarded_mul(x::Float64) = (x >= 0.0 || throw(ArgumentError("bad x=$(x)")); x * 2.0)
        ck = Api.certify_kernel(_v112_guarded_mul, (Float64,), 3.0; allow_alloc=false, allow_mut=true)
        @test ck.ok
        @test isempty(ck.ir_summary.alloc_sites)
        @test !isempty(ck.ir_summary.cold_throw_alloc_sites)
        @test ck.allocated_bytes == 0
    end
end
