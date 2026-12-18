using Test
using Palette

@testset "Palette v1.2.2 Armory: R1 find_text/find_files + R2 help->lab + lean_codegraph modules" begin
    @testset "R1: Api.find_text bounded search, caps, UTF-8 safety & symlink containment" begin
        base = mktempdir()
        root = joinpath(base, "ws")
        sub = joinpath(root, "sub")
        outside = joinpath(base, "outside")
        prefix_trap = joinpath(base, "ws_evil")
        mkpath(sub)
        mkpath(outside)
        mkpath(prefix_trap)
        mkpath(joinpath(root, ".git"))

        try
            write(joinpath(root, "alpha.jl"), "line1\nmatch_here(x) = x + 1\nline3\nmatch_here(y) = y + 2\nline5\n")
            write(joinpath(sub, "notes.md"), "# Header\nK^3 → K^4 ℤ obstruction\nmatch_here_md\n")
            write(joinpath(sub, "skip.txt"), "match_here in txt\n")
            write(joinpath(root, ".git", "config"), "match_here inside .git should be skipped\n")

            # Oversized file (> max_file_bytes)
            write(joinpath(root, "huge.jl"), "match_here " * repeat("a", 4096) * "\n")
            # Binary NUL file
            write(joinpath(root, "blob.jl"), UInt8[0x6d, 0x61, 0x74, 0x63, 0x68, 0x00, 0x0a])
            # Invalid UTF-8 file
            write(joinpath(root, "badutf8.jl"), UInt8[0xff, 0xfe, 0x6d, 0x61])

            # Multibyte UTF-8 long line for truncation safety
            long_utf8 = repeat("ℤ→αβ ", 40) * "TAIL"
            write(joinpath(root, "utf8_long.md"), long_utf8 * "\n")

            # Hostile symlinks pointing outside root, prefix-collision sibling, and broken symlink
            write(joinpath(outside, "secret.txt"), "SECRET_OUTSIDE_TOKEN match_here\n")
            write(joinpath(prefix_trap, "trap.txt"), "PREFIX_TRAP_TOKEN match_here\n")
            symlink(joinpath(outside, "secret.txt"), joinpath(root, "escape_file.jl"))
            symlink(outside, joinpath(root, "escape_dir"))
            symlink(joinpath(prefix_trap, "trap.txt"), joinpath(root, "prefix_trap.jl"))
            symlink(joinpath(base, "does_not_exist_target"), joinpath(root, "broken.jl"))

            # Basic search with exts filter (mixed ".jl" and "md") and max_file_bytes
            r1 = Api.find_text(root, "match_here"; exts=[".jl", "md"], max_file_bytes=1024, max_hits=20)
            @test !r1.stopped_at_cap
            @test r1.reason === :none
            @test length(r1.hits) == 3
            @test all(h -> !occursin("SECRET_OUTSIDE_TOKEN", h.text), r1.hits)
            @test all(h -> !occursin("PREFIX_TRAP_TOKEN", h.text), r1.hits)
            @test all(h -> !occursin(".git", h.path), r1.hits)
            @test all(h -> !endswith(h.path, "skip.txt"), r1.hits)
            @test r1.files_skipped >= 5  # skip.txt, huge.jl, blob.jl, badutf8.jl, symlinks

            # Symlink containment explicit negative test
            r_sec = Api.find_text(root, r"SECRET_OUTSIDE_TOKEN|PREFIX_TRAP_TOKEN")
            @test isempty(r_sec.hits)
            @test !r_sec.stopped_at_cap

            # Hard max_hits cap
            r_cap = Api.find_text(root, "match_here"; max_hits=2, max_file_bytes=1024)
            @test r_cap.stopped_at_cap
            @test r_cap.reason === :max_hits
            @test length(r_cap.hits) == 2

            # max_hits = 0 boundary
            r_zero = Api.find_text(root, "match_here"; max_hits=0)
            @test isempty(r_zero.hits) && r_zero.stopped_at_cap && r_zero.reason === :max_hits

            # Context lines (before & after, including boundary lines)
            r_ctx = Api.find_text(joinpath(root, "alpha.jl"), r"match_here"; context=1)
            @test length(r_ctx.hits) == 2
            @test r_ctx.hits[1].line == 2
            @test r_ctx.hits[1].context_before == ["line1"]
            @test r_ctx.hits[1].context_after == ["line3"]
            @test r_ctx.hits[2].line == 4
            @test r_ctx.hits[2].context_before == ["line3"]
            @test r_ctx.hits[2].context_after == ["line5"]

            # UTF-8 safe truncation
            r_utf8 = Api.find_text(root, "ℤ→αβ"; exts=["md"], max_line_chars=25)
            @test length(r_utf8.hits) == 1
            txt = r_utf8.hits[1].text
            @test isvalid(String, txt)
            @test length(txt) == 25
            @test endswith(txt, "…")

            # Multi-root search
            r_multi = Api.find_text([sub, joinpath(root, "alpha.jl")], r"match_here")
            @test length(r_multi.hits) == 4  # 2 in alpha.jl, 1 in notes.md, 1 in skip.txt

            # Timeout cap
            r_to = Api.find_text(root, "match_here"; timeout_s=1.0e-12)
            @test r_to.stopped_at_cap
            @test r_to.reason === :timeout

            # Validation errors
            @test_throws ArgumentError Api.find_text(String[], "x")
            @test_throws ArgumentError Api.find_text(joinpath(base, "missing_dir"), "x")
            @test_throws ArgumentError Api.find_text(root, "x"; max_hits=-1)
            @test_throws ArgumentError Api.find_text(root, "x"; timeout_s=0.0)
        finally
            rm(base; recursive=true, force=true)
        end
    end

    @testset "R1: Api.find_files bounded path search & symlink containment" begin
        base = mktempdir()
        root = joinpath(base, "tree")
        outside = joinpath(base, "outside")
        mkpath(joinpath(root, "a", "b"))
        mkpath(outside)

        try
            for i in 1:6
                write(joinpath(root, "a", "file_$(i).jl"), "# $i\n")
            end
            write(joinpath(root, "a", "b", "deep.md"), "# md\n")
            write(joinpath(outside, "secret.jl"), "# outside\n")
            symlink(joinpath(outside, "secret.jl"), joinpath(root, "escape.jl"))
            symlink(outside, joinpath(root, "escape_dir"))

            f_all = Api.find_files(root, r"\.jl$"; max=20)
            @test !f_all.stopped_at_cap
            @test f_all.reason === :none
            @test length(f_all.files) == 6
            @test all(p -> !occursin("outside", p) && !endswith(p, "escape.jl"), f_all.files)
            @test issorted(f_all.files)

            f_cap = Api.find_files(root, r"\.jl$"; max=3)
            @test f_cap.stopped_at_cap
            @test f_cap.reason === :max_files
            @test length(f_cap.files) == 3

            f_sec = Api.find_files(root, "secret")
            @test isempty(f_sec.files)

            f_to = Api.find_files(root, r"\.jl$"; timeout_s=1.0e-12)
            @test f_to.stopped_at_cap
            @test f_to.reason === :timeout

            @test_throws ArgumentError Api.find_files(root, "x"; max=-1)
        finally
            rm(base; recursive=true, force=true)
        end
    end

    @testset "R2: Api.help(:fn) fallthrough to Api.lab(:fn) & discovery" begin
        # Discovery via Api.lab
        q_find = Api.lab("find")
        @test occursin("find_text", q_find)
        @test occursin("find_files", q_find)

        # Direct Api.help fallthrough to Api.lab
        @test Api.help(:locate) == Api.lab(:locate)
        @test Api.help(:find_text) == Api.lab(:find_text)
        @test Api.help(:find_files) == Api.lab(:find_files)
        @test Api.help("fs_digest") == Api.lab(:fs_digest)
        @test Api.help(Api.locate) == Api.lab(:locate)
        @test Api.help(:code) == Api.lab(:code)

        # Existing built-in help & strict unknown-topic failure intact
        @test occursin(":Pharos", Api.help())
        @test occursin("FileEntry", Api.help(:Pharos))
        @test occursin("find_text", Api.help(:tools))
        @test occursin("spawn_job", Api.help(:jobs))
        @test_throws ArgumentError Api.help(:nonexistent_topic_xyz)
    end

    @testset "Bonus: lean_codegraph(; modules=...) selective indexing" begin
        dir = mktempdir()
        try
            mkpath(joinpath(dir, "P"))
            write(joinpath(dir, "P", "Alpha.lean"), "namespace P\ndef f1 : Nat := 1\nend P\n")
            write(joinpath(dir, "P", "Beta.lean"), "import P.Alpha\nnamespace P\ndef f2 : Nat := f1 + 1\nend P\n")
            write(joinpath(dir, "P", "Gamma.lean"), "namespace P\ndef f3 : Nat := 3\nend P\n")

            g_all = Api.lean_codegraph(dir)
            @test length(g_all.modules) == 3

            g_sub = Api.lean_codegraph(dir; modules=["P.Alpha", "P/Beta.lean"])
            @test length(g_sub.modules) == 2
            @test haskey(g_sub.modules, "P.Alpha")
            @test haskey(g_sub.modules, "P.Beta")
            @test !haskey(g_sub.modules, "P.Gamma")
            @test "P.Alpha" in g_sub.modules["P.Beta"].imports_internal
        finally
            rm(dir; recursive=true, force=true)
        end
    end
end
