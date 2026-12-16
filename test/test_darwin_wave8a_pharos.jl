using Test
using Palette
using JSON

isdefined(@__MODULE__, :Pharos) || (const Pharos = Palette.Pharos)

@testset "Darwin Wave 8A: Zero-Grep Pharos & Sub-Second Incremental CodeGraph" begin

    @testset "DW8A-1: Zero-grep definitions snippets (snippet_lines), path hygiene, single-file & root validation" begin
        Palette.reset_kernel_state!()
        tmp = mktempdir()
        repo = joinpath(tmp, "repo")
        outside = joinpath(tmp, "outside_git")
        old_ws = Palette.WORKSPACE_ROOT[]
        old_pwd = pwd()
        old_wt = get(ENV, "GIT_WORK_TREE", nothing)
        old_gd = get(ENV, "GIT_DIR", nothing)
        try
            mkpath(joinpath(repo, "src", "sub"))
            write(joinpath(repo, "src", "math.jl"), """
            "Compute weighted score."
            function compute_score(x::Float64, y::Float64)
                base = x * 2.0
                bonus = y + 1.5
                return base + bonus
            end

            compute_score(x::Int) = compute_score(Float64(x), 0.0)
            """)
            write(joinpath(repo, "src", "sub", "helper.jl"), """
            function compute_score(v::Vector{Float64})
                s = 0.0
                for item in v
                    s += item
                end
                return s
            end
            helper_entry(x) = compute_score(x, 1.0)
            """)

            # 1. Backward compatibility: snippet_lines=0 returns exact Tuple{String, Definition}
            g = Pharos.codegraph(repo; use_cache=false)
            defs0 = Pharos.definitions(g, "compute_score")
            @test defs0 isa Vector{Tuple{String, Pharos.Definition}}
            @test length(defs0) == 3
            @test Api.definitions("compute_score"; graph=g) == defs0
            @test Palette.definitions("compute_score"; graph=g, snippet_lines=0) == defs0

            # 2. Zero-grep snippet_lines > 0 across Pharos / Palette / Api
            snips = Pharos.definitions(g, "compute_score"; snippet_lines=5)
            @test length(snips) == 3
            @test all(r -> hasproperty(r, :file) && hasproperty(r, :line) && hasproperty(r, :kind) &&
                           hasproperty(r, :name) && hasproperty(r, :snippet), snips)
            @test snips == Api.definitions("compute_score"; graph=g, snippet_lines=5)
            @test snips == Palette.definitions("compute_score", g; snippet_lines=5)

            # Docstringed definition anchors at docstring line 1; snippet_lines=5 captures docstring + signature + body
            first_def = only(filter(r -> r.file == "src/math.jl" && r.line == 1, snips))
            @test first_def.kind === :function
            @test first_def.name == "compute_score"
            @test occursin("Compute weighted score.", first_def.snippet)
            @test occursin("function compute_score(x::Float64, y::Float64)", first_def.snippet)
            @test occursin("base = x * 2.0", first_def.snippet)
            @test occursin("bonus = y + 1.5", first_def.snippet)
            @test occursin("return base + bonus", first_def.snippet)
            @test length(split(first_def.snippet, '\n')) == 5

            # Non-docstringed short definition starts cleanly on its exact definition line
            short_def = only(filter(r -> r.file == "src/math.jl" && r.line == 8, snips))
            @test startswith(short_def.snippet, "compute_score(x::Int)")

            # Prefix/substring matching with snippet_lines also works cleanly
            sub_snips = Pharos.definitions(g, "compute_"; match=:prefix, path_prefix="./src/sub", snippet_lines=2)
            @test length(sub_snips) == 1
            @test sub_snips[1].file == "src/sub/helper.jl"
            @test occursin("function compute_score(v::Vector{Float64})", sub_snips[1].snippet)

            @test_throws ArgumentError Pharos.definitions(g, "compute_score"; snippet_lines=-1)

            # 3. Relative path hygiene even under polluted GIT_WORK_TREE / GIT_DIR env vars
            mkpath(outside)
            write(joinpath(outside, "unrelated.jl"), "unrelated_fn() = 99\n")
            if Sys.which("git") !== nothing
                run(pipeline(`git -C $outside init -q`; stdout=devnull, stderr=devnull))
                run(`git -C $outside config user.name "Test"`)
                run(`git -C $outside config user.email "test@example.com"`)
                run(`git -C $outside add unrelated.jl`)
                run(`git -C $outside commit -q -m "outside"`)
                ENV["GIT_WORK_TREE"] = outside
                ENV["GIT_DIR"] = joinpath(outside, ".git")
            end

            cd(tmp)
            sfiles = Pharos.source_files("./repo")
            @test sfiles == ["src/math.jl", "src/sub/helper.jl"]
            @test all(p -> !startswith(p, "..") && !startswith(p, "./") && !isabspath(p), sfiles)
            g_rel = Pharos.codegraph("./repo"; use_cache=false)
            @test collect(keys(g_rel.files)) |> sort == ["src/math.jl", "src/sub/helper.jl"]
            @test isempty(Pharos.definitions(g_rel, "unrelated_fn"))
            locs = Pharos.locate(g_rel, "helper_entry")
            @test locs == [normpath(joinpath(Pharos._normroot(repo), "src/sub/helper.jl")) * ":8"]

            @test_throws ArgumentError Pharos.CodeGraph(repo; files=["../../outside_git/unrelated.jl"])

            # 4. Single .jl file scoping (Pharos + Palette + Api) without colliding with directory CODE_GRAPHS
            Palette.codegraph!(nothing)
            empty!(Palette.CODE_GRAPHS)
            single_path = joinpath(repo, "src", "math.jl")
            g_single = Palette.codegraph(single_path)
            @test collect(keys(g_single.files)) == ["math.jl"]
            @test g_single.root == Pharos._normroot(joinpath(repo, "src"))
            @test Api.locate("compute_score"; graph=g_single) == [
                normpath(single_path) * ":1",
                normpath(single_path) * ":8",
            ]
            # Full directory graph in CODE_GRAPHS MUST stay distinct from single-file graph
            g_src_dir = Palette.codegraph(joinpath(repo, "src"))
            @test sort!(collect(keys(g_src_dir.files))) == ["math.jl", "sub/helper.jl"]
            @test collect(keys(g_single.files)) == ["math.jl"]

            g_pharos_single = Pharos.codegraph(single_path; use_cache=false)
            @test collect(keys(g_pharos_single.files)) == ["math.jl"]
            write(single_path, read(single_path, String) * "\nsingle_added() = 42\n")
            Pharos.refresh!(g_pharos_single)
            @test collect(keys(g_pharos_single.files)) == ["math.jl"]
            @test !isempty(Pharos.definitions(g_pharos_single, "single_added"))

            # 5. Clear up-front ArgumentError on missing/empty/unsupported root (no raw realpath crash)
            missing_root = joinpath(tmp, "definitely_missing_repo_xyz")
            non_source = joinpath(repo, "README.md")
            write(non_source, "# docs\n")
            for fn in (Pharos.codegraph, Pharos.CodeGraph, Pharos.load_or_build, Pharos.source_files,
                       Palette.codegraph, Api.codegraph)
                err_miss = try fn(missing_root); nothing catch e; e end
                @test err_miss isa ArgumentError
                @test occursin("does not exist", sprint(showerror, err_miss))

                err_empty = try fn("   "); nothing catch e; e end
                @test err_empty isa ArgumentError
                @test occursin("must not be empty", sprint(showerror, err_empty))
            end
            @test_throws ArgumentError Pharos.codegraph(non_source)
            @test_throws ArgumentError Palette.codegraph(non_source)
        finally
            cd(old_pwd)
            old_wt === nothing ? delete!(ENV, "GIT_WORK_TREE") : (ENV["GIT_WORK_TREE"] = old_wt)
            old_gd === nothing ? delete!(ENV, "GIT_DIR") : (ENV["GIT_DIR"] = old_gd)
            Palette.codegraph!(nothing)
            empty!(Palette.CODE_GRAPHS)
            Palette.WORKSPACE_ROOT[] = old_ws
            rm(tmp; recursive=true, force=true)
        end
    end

    @testset "DW8A-2: Exclude filters, bit-exact cold vs cached parity & sub-second warm load" begin
        Palette.reset_kernel_state!()
        tmp = mktempdir()
        repo = joinpath(tmp, "repo")
        cache_dir = joinpath(tmp, "cache")
        old_ws = Palette.WORKSPACE_ROOT[]
        try
            mkpath(joinpath(repo, "src"))
            mkpath(joinpath(repo, "depot", "packages", "Foo"))
            mkpath(joinpath(repo, ".local", "share"))
            mkpath(joinpath(repo, ".git", "hooks"))
            mkpath(joinpath(repo, "generated"))

            write(joinpath(repo, "depot", "packages", "Foo", "dep.jl"), "depot_should_skip() = 1\n")
            write(joinpath(repo, ".local", "share", "state.jl"), "local_should_skip() = 2\n")
            write(joinpath(repo, ".git", "hooks", "hook.jl"), "git_should_skip() = 3\n")
            write(joinpath(repo, "generated", "auto.jl"), "auto_gen() = 4\n")

            for i in 1:110
                write(joinpath(repo, "src", "mod_$(lpad(i, 3, '0')).jl"), """
                module M$i
                    struct Rec$i
                        val::Int
                    end
                    f_$i(r::Rec$i) = r.val + g_$i(r.val)
                    g_$i(x::Int) = x * 2 + $i
                end
                """)
            end

            if Sys.which("git") !== nothing
                run(pipeline(`git -C $repo init -q`; stdout=devnull, stderr=devnull))
                run(`git -C $repo config user.name "Test"`)
                run(`git -C $repo config user.email "test@example.com"`)
                # Force-track depot and .local to verify `exclude` still filters them in git mode!
                run(`git -C $repo add -f src depot .local generated`)
                run(`git -C $repo commit -q -m "init"`)
            end

            # 1. Default exclude skips .git, depot, .local while keeping generated & src
            cpath = joinpath(cache_dir, "default.jls")
            g_cold = Pharos.CodeGraph(repo)
            @test length(g_cold.files) == 111
            @test isempty(Pharos.definitions(g_cold, "depot_should_skip"))
            @test isempty(Pharos.definitions(g_cold, "local_should_skip"))
            @test isempty(Pharos.definitions(g_cold, "git_should_skip"))
            @test !isempty(Pharos.definitions(g_cold, "auto_gen"))

            # Custom exclude separates cache cleanly and filters custom dir
            cpath_custom = joinpath(cache_dir, "custom.jls")
            g_ex = Pharos.codegraph(repo; cache_path=cpath_custom, exclude=[Pharos.DEFAULT_EXCLUDE..., "generated"])
            @test length(g_ex.files) == 110
            @test isempty(Pharos.definitions(g_ex, "auto_gen"))

            # Empty exclude allows depot/.local explicitly
            g_all = Pharos.CodeGraph(repo; exclude=String[])
            @test !isempty(Pharos.definitions(g_all, "depot_should_skip"))

            # 2. Cold vs cached bit-exact parity + sub-second (< 0.5s) warm rebuild
            g_first = Pharos.codegraph(repo; cache_path=cpath)
            @test g_first.last["cache_hit"] === false
            @test Pharos.digest(g_first) == Pharos.digest(g_cold)

            # Warmup once, then measure warm load_or_build & Palette.codegraph reload
            Pharos.codegraph(repo; cache_path=cpath)
            t0 = time()
            g_warm = Pharos.codegraph(repo; cache_path=cpath)
            warm_s = time() - t0
            @test g_warm.last["cache_hit"] === true
            @test g_warm.last["reparsed"] == 0
            @test Pharos.digest(g_warm) == Pharos.digest(g_cold)
            @test Pharos.definitions(g_warm, "f_42") == Pharos.definitions(g_cold, "f_42")
            @test Pharos.callers(g_warm, "g_42") == Pharos.callers(g_cold, "g_42")
            @test Pharos.impact(g_warm, "g_42") == Pharos.impact(g_cold, "g_42")
            @test warm_s < 0.5

            # Switching exclude forces clean rebuild instead of serving wrong cached file set
            g_switch = Pharos.codegraph(repo; cache_path=cpath, exclude=[Pharos.DEFAULT_EXCLUDE..., "generated"])
            @test g_switch.last["cache_hit"] === false
            @test length(g_switch.files) == 110

            # 3. Same-length byte edit invalidation + .pharosignore invalidation parity
            cpath2 = joinpath(cache_dir, "mut.jls")
            g_mut0 = Pharos.codegraph(repo; cache_path=cpath2)
            p_edit = joinpath(repo, "src", "mod_005.jl")
            orig = read(p_edit, String)
            # Same character count, changed symbol name!
            edited = replace(orig, "f_5(" => "h_5(")
            @test sizeof(edited) == sizeof(orig)
            sleep(0.02)
            write(p_edit, edited)
            g_mut1 = Pharos.codegraph(repo; cache_path=cpath2)
            g_fresh1 = Pharos.CodeGraph(repo)
            @test Pharos.digest(g_mut1) == Pharos.digest(g_fresh1)
            @test isempty(Pharos.definitions(g_mut1, "f_5"))
            @test !isempty(Pharos.definitions(g_mut1, "h_5"))

            # Adding .pharosignore dynamically invalidates cleanly
            write(joinpath(repo, ".pharosignore"), "generated/\n")
            g_mut2 = Pharos.codegraph(repo; cache_path=cpath2)
            @test Pharos.digest(g_mut2) == Pharos.digest(Pharos.CodeGraph(repo))
            @test isempty(Pharos.definitions(g_mut2, "auto_gen"))

            # Palette.codegraph uses disk cache when CODE_GRAPHS is cleared
            Palette.codegraph!(nothing)
            empty!(Palette.CODE_GRAPHS)
            g_pal1 = Palette.codegraph(repo)
            empty!(Palette.CODE_GRAPHS)
            t_pal = time()
            g_pal2 = Palette.codegraph(repo)
            pal_warm_s = time() - t_pal
            @test g_pal2.last["cache_hit"] === true
            @test Pharos.digest(g_pal2) == Pharos.digest(g_pal1)
            @test pal_warm_s < 0.5

            # Unwritable / read-only root directory still caches via safe tempdir fallback (no error)
            ro_dir = joinpath(tmp, "ro_repo")
            mkpath(ro_dir)
            write(joinpath(ro_dir, "ro_mod.jl"), "ro_fn(x) = x + 10\n")
            old_sd = Palette.STATE_DIR[]
            try
                Palette.STATE_DIR[] = ""
                chmod(ro_dir, 0o555)
                g_ro1 = Pharos.codegraph(ro_dir)
                @test !isempty(Pharos.definitions(g_ro1, "ro_fn"))
                g_ro2 = Pharos.codegraph(ro_dir)
                @test g_ro2.last["cache_hit"] === true
                @test Pharos.digest(g_ro2) == Pharos.digest(g_ro1)
                !isempty(get(g_ro2.last, "cache_path", "")) && rm(g_ro2.last["cache_path"]; force=true)
            finally
                Palette.STATE_DIR[] = old_sd
                chmod(ro_dir, 0o755)
            end
        finally
            Palette.codegraph!(nothing)
            empty!(Palette.CODE_GRAPHS)
            Palette.WORKSPACE_ROOT[] = old_ws
            rm(tmp; recursive=true, force=true)
        end
    end

    @testset "DW8A-3: Pharos.impact counts, all=true, format_impact, timeout_s, find_callers_across & dupes" begin
        Palette.reset_kernel_state!()
        tmp = mktempdir()
        repo = joinpath(tmp, "repo")
        old_ws = Palette.WORKSPACE_ROOT[]
        try
            mkpath(joinpath(repo, "src"))
            write(joinpath(repo, "src", "core.jl"), """
            shared_hub(x) = x + 1
            same_file_dispatch(x::Int) = x
            same_file_dispatch(x::String) = length(x)
            bloat_fn(x) = x * 10
            """)
            # Create 65 distinct caller files to exercise default max_files=50 truncation vs all=true
            for i in 1:65
                write(joinpath(repo, "src", "fan_$(lpad(i, 3, '0')).jl"), """
                fan_direct_$i(x) = shared_hub(x) + $i
                fan_hop2_$i(x) = fan_direct_$i(x) * 2
                """)
            end
            # Duplicate symbol bloat & identical SHA-256 clone files
            clone_body = """
            clone_helper(a, b) = a + b + 7
            struct CloneCfg
                alpha::Int
            end
            """
            write(joinpath(repo, "src", "clone_one.jl"), clone_body)
            write(joinpath(repo, "src", "clone_two.jl"), clone_body)
            write(joinpath(repo, "src", "bloat_other.jl"), "bloat_fn(x) = x * 20\n")

            g = Palette.codegraph(repo)

            # 1. impact defaults: reports exact totals while capping affected_files at 50
            imp_default = Pharos.impact(g, "shared_hub"; max_depth=3)
            @test imp_default.total_files == 66   # core.jl + 65 fan files
            @test imp_default.total_callers == 130 # 65 direct + 65 transitive
            @test length(imp_default.affected_files) == 50
            @test imp_default.truncated === true
            @test imp_default.timed_out === false

            # 2. impact all=true returns complete untruncated lists
            imp_all = Pharos.impact(g, "shared_hub"; max_depth=3, all=true)
            @test length(imp_all.affected_files) == 66 == imp_all.total_files
            @test length(imp_all.direct_callers) == 65
            @test length(imp_all.transitive_callers) == 65
            @test imp_all.truncated === false
            @test imp_all.timed_out === false
            @test Api.pharos_impact("shared_hub"; graph=g, all=true) == imp_all

            # 3. format_impact produces readable summary (no raw tuple)
            txt_trunc = Pharos.format_impact(imp_default)
            @test occursin("Impact: shared_hub [TRUNCATED]", txt_trunc)
            @test occursin("affected_files=50/66", txt_trunc)
            @test occursin("pass all=true", txt_trunc)
            @test occursin("src/core.jl:1 [function] shared_hub", txt_trunc)

            txt_all = Api.format_impact(imp_all)
            @test !occursin("[TRUNCATED]", txt_all)
            @test occursin("affected_files=66/66", txt_all)

            # 4. Hard deadline timeout_s returns partial results + timed_out=true cleanly
            @test_throws ArgumentError Pharos.impact(g, "shared_hub"; timeout_s=0)
            @test_throws ArgumentError Pharos.impact(g, "shared_hub"; timeout_s=-1.0)
            @test_throws ArgumentError Pharos.impact(g, "shared_hub"; timeout_s=NaN)

            t_to = time()
            imp_to = Pharos.impact(g, "shared_hub"; timeout_s=1e-9, max_depth=3)
            @test (time() - t_to) < 0.5
            @test imp_to.timed_out === true
            @test imp_to.truncated === true
            @test length(imp_to.definitions) == 1
            @test occursin("[TIMED OUT", Pharos.format_impact(imp_to))

            # 5. find_callers_across returns sorted (file, line, caller) tuples
            fc = Pharos.find_callers_across(g, "shared_hub")
            @test length(fc) == 65
            @test fc[1] == ("src/fan_001.jl", 1, "fan_direct_1")
            @test fc[end] == ("src/fan_065.jl", 1, "fan_direct_65")
            @test issorted(fc)
            @test Api.find_callers_across("shared_hub"; graph=g) == fc
            @test Pharos.find_callers_across(g, "shared_hub"; path_prefix="src/fan_065") == [("src/fan_065.jl", 1, "fan_direct_65")]

            # 6. dupes bloat hunter catches cross-file symbols AND identical SHA-256 files
            dp = Pharos.dupes(g; min_copies=2)
            @test dp.min_copies == 2
            sym_names = [s.name for s in dp.duplicate_symbols]
            @test "bloat_fn" in sym_names
            @test "clone_helper" in sym_names
            @test "CloneCfg" in sym_names
            # Same-file multiple dispatch excluded by unique_files_only=true, included when false
            @test !("same_file_dispatch" in sym_names)
            dp_same = Api.dupes(g; min_copies=2, unique_files_only=false)
            @test "same_file_dispatch" in [s.name for s in dp_same.duplicate_symbols]

            # Identical SHA-256 clone files detected
            @test length(dp.duplicate_files) == 1
            @test dp.duplicate_files[1].count == 2
            @test dp.duplicate_files[1].files == ["src/clone_one.jl", "src/clone_two.jl"]
            @test dp.duplicate_files[1].sha256 == g.files["src/clone_one.jl"].sha256

            # min_copies=3 filters out 2-copy duplicates
            dp3 = Pharos.dupes(g; min_copies=3)
            @test isempty(dp3.duplicate_symbols)
            @test isempty(dp3.duplicate_files)
            @test_throws ArgumentError Pharos.dupes(g; min_copies=1)

            # W8A-P1-1: Huge timeout_s (1e20) clamps cleanly without UInt64 InexactError
            imp_huge = Pharos.impact(g, "shared_hub"; timeout_s=1e20, max_depth=1)
            @test imp_huge.timed_out === false
            @test imp_huge.total_callers == 65
        finally
            Palette.codegraph!(nothing)
            empty!(Palette.CODE_GRAPHS)
            Palette.WORKSPACE_ROOT[] = old_ws
            rm(tmp; recursive=true, force=true)
        end
    end

    @testset "W8A-5: Sniper #4 Security Hardening (P0-1 UID 0o700 Cache + P0-2 Symlink Escape)" begin
        tmp = mktempdir()
        ext = mktempdir()
        ro_dir = mktempdir()
        try
            # W8A-P0-2: Swapping an indexed file with a symlink to an external secret must NEVER leak snippet
            write(joinpath(ext, "secret.txt"), "TOP_SECRET_CREDENTIAL_42\n")
            mkpath(joinpath(tmp, "src"))
            fpath = joinpath(tmp, "src", "safe.jl")
            write(fpath, "function safe_fn(x)\n    return x + 1\nend\n")
            g = Pharos.CodeGraph(tmp)
            hits_ok = Pharos.definitions(g, "safe_fn"; snippet_lines=3)
            @test length(hits_ok) == 1
            @test occursin("return x + 1", hits_ok[1].snippet)

            if Sys.isunix()
                rm(fpath)
                symlink(joinpath(ext, "secret.txt"), fpath)
                hits_sym = Pharos.definitions(g, "safe_fn"; snippet_lines=3)
                @test length(hits_sym) == 1
                @test hits_sym[1].snippet == ""
                @test !occursin("TOP_SECRET", hits_sym[1].snippet)

                # W8A-P0-1: Unwritable .palette fallback uses UID-scoped 0o700 non-symlink dir.
                # A regular file at `.palette` triggers ENOTDIR even under uid == 0 (root containers),
                # whereas `chmod 0o555` is still writable by root.
                write(joinpath(ro_dir, "ro.jl"), "ro_fn() = 7\n")
                write(joinpath(ro_dir, ".palette"), "enotdir-blocker\n")
                old_sd = Palette.STATE_DIR[]
                old_ph = get(ENV, "PALETTE_HOME", nothing)
                old_pp = get(ENV, "PALETTE_PRIVATE_DIR", nothing)
                old_cd = get(ENV, "PALETTE_PHAROS_CACHE_DIR", nothing)
                try
                    Palette.STATE_DIR[] = ""
                    delete!(ENV, "PALETTE_HOME")
                    delete!(ENV, "PALETTE_PRIVATE_DIR")
                    delete!(ENV, "PALETTE_PHAROS_CACHE_DIR")
                    g_ro = Pharos.load_or_build(ro_dir; save=true)
                    cp = String(get(g_ro.last, "cache_path", ""))
                    uid = ccall(:geteuid, UInt32, ())
                    @test occursin("palette_pharos_cache_$(uid)", cp)
                    cdir = dirname(cp)
                    st = lstat(cdir)
                    @test !islink(st)
                    @test (st.mode & 0o777) == 0o700
                    @test UInt32(st.uid) == uid
                finally
                    Palette.STATE_DIR[] = old_sd
                    old_ph === nothing ? delete!(ENV, "PALETTE_HOME") : (ENV["PALETTE_HOME"] = old_ph)
                    old_pp === nothing ? delete!(ENV, "PALETTE_PRIVATE_DIR") : (ENV["PALETTE_PRIVATE_DIR"] = old_pp)
                    old_cd === nothing ? delete!(ENV, "PALETTE_PHAROS_CACHE_DIR") : (ENV["PALETTE_PHAROS_CACHE_DIR"] = old_cd)
                    rm(joinpath(ro_dir, ".palette"); force=true)
                end
            end
        finally
            rm(tmp; recursive=true, force=true)
            rm(ext; recursive=true, force=true)
            rm(ro_dir; recursive=true, force=true)
        end
    end

end
