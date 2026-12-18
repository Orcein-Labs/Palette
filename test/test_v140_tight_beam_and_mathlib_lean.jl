using Test
using Palette

@testset "Palette v1.4 — Mathlib Lean-Ghidra Fixes & Operation Tight-Beam" begin
    @testset "1. Mathlib Lean-Ghidra Bug 1: Hierarchical Module Keys (Zero Basic.lean Collisions)" begin
        dir = mktempdir()
        try
            mkpath(joinpath(dir, "A"))
            mkpath(joinpath(dir, "B"))
            mkpath(joinpath(dir, "C"))
            write(joinpath(dir, "A", "Basic.lean"), "def alphaVal : Nat := 1\n")
            write(joinpath(dir, "B", "Basic.lean"), "def betaVal : Nat := 2\n")
            write(joinpath(dir, "C", "Defs.lean"), "import A.Basic\ndef gammaVal : Nat := alphaVal + 1\n")
            write(joinpath(dir, "Main.lean"), "import A.Basic\nimport B.Basic\nimport C.Defs\ntheorem main_ok : alphaVal + betaVal + gammaVal = 5 := rfl\n")

            g = Api.lean_codegraph(dir)
            @test length(g.modules) == 4
            @test haskey(g.modules, "A.Basic")
            @test haskey(g.modules, "B.Basic")
            @test haskey(g.modules, "C.Defs")
            @test haskey(g.modules, "Main")
            @test "A.Basic" in g.modules["Main"].imports_internal
            @test "B.Basic" in g.modules["Main"].imports_internal
            @test "C.Defs" in g.modules["Main"].imports_internal
            @test haskey(g.name_to_ids, "alphaVal")
            @test haskey(g.name_to_ids, "betaVal")
            @test haskey(g.name_to_ids, "gammaVal")
            @test haskey(g.name_to_ids, "main_ok")

            # Verify flat Alpöge-style subdirectory suffix imports still resolve unambiguously
            flat = joinpath(dir, "flat_core")
            mkpath(flat)
            write(joinpath(flat, "M64137.lean"), "def w082968 : Nat := 1\n")
            write(joinpath(flat, "M17294.lean"), "import P.M64137\ndef v827334 : Nat := w082968\n")
            gf = Api.lean_codegraph(flat)
            @test length(gf.modules) == 2
            @test "M64137" in gf.modules["M17294"].imports_internal
        finally
            rm(dir; recursive = true, force = true)
        end
    end

    @testset "2. Mathlib Lean-Ghidra Bug 2: :unsafe Restricted to Declaration Heads Only" begin
        dir = mktempdir()
        try
            # Negative control: Mathlib/FLT `aesop` tactic tags must produce 0 :unsafe hits
            write(joinpath(dir, "CleanAesop.lean"), """
            @[aesop unsafe 50%]
            theorem helper_ok : True := by
              aesop (add unsafe 50% [True.intro])
            theorem second_ok : True := by
              aesop (add unsafe norm [helper_ok])
            """)
            r_clean = Api.lean_trust_audit(dir)
            @test r_clean.hit_counts[:unsafe] == 0

            # Positive control: real unsafe declarations must all be caught
            write(joinpath(dir, "RealUnsafe.lean"), """
            unsafe def bad_def : Nat := 0
            unsafe private axiom bad_ax : False
            unsafe structure BadStruct where
              x : Nat
            unsafe instance bad_inst : Inhabited Nat := ⟨0⟩
            """)
            r_bad = Api.lean_trust_audit(dir)
            @test r_bad.hit_counts[:unsafe] == 4
            @test r_bad.hit_counts[:axiom] == 1
        finally
            rm(dir; recursive = true, force = true)
        end
    end

    @testset "2b. Mathlib Lean-Ghidra Bug 3: Syntax-Stop Import Scan (> 100 Imports, No Line-64 Cap)" begin
        dir = mktempdir()
        try
            mkpath(joinpath(dir, "Mod"))
            n_mods = 120
            for i in 1:n_mods
                write(joinpath(dir, "Mod", "M$(i).lean"), "def m$(i) : Nat := $(i)\n")
            end
            # Root file with `module`, nested block comment, 120 imports (well past line 64!),
            # followed immediately by a real declaration (tested for trust-hit fall-through)
            # and a mid-file decoy `import` line that MUST NOT be parsed after syntax-stop.
            io = IOBuffer()
            println(io, "module  -- shake: keep-all")
            println(io, "")
            println(io, "/-")
            println(io, "Header license comment /- nested comment -/")
            println(io, "-/")
            for i in 1:n_mods
                if i % 3 == 0
                    println(io, "public import Mod.M$(i)")
                elseif i % 5 == 0
                    println(io, "public meta import all Mod.M$(i)")
                else
                    println(io, "import Mod.M$(i)")
                end
            end
            println(io, "unsafe def post_header_probe : Nat := 0")
            println(io, "-- body marker")
            println(io, "def body_ok : Nat := 1")
            println(io, "import Fake.AfterDecl")
            write(joinpath(dir, "Root.lean"), String(take!(io)))

            ra = Api.lean_trust_audit(dir; roots = ["Root"])
            # Root + all 120 imported modules must be in the transitive import cone
            @test length(ra.cone_modules) == n_mods + 1
            @test "Root" in ra.cone_modules
            @test "Mod.M1" in ra.cone_modules
            @test "Mod.M65" in ra.cone_modules
            @test "Mod.M120" in ra.cone_modules
            # First declaration line right after imports must still be trust-scanned
            @test ra.hit_counts[:unsafe] == 1
            @test ra.cone_hit_counts[:unsafe] == 1
            # Syntax-stop must ignore any bogus `import` appearing after declarations begin
            @test !("Fake.AfterDecl" in ra.external_imports)

            # Confirm lean_codegraph agrees on all 120 internal imports and syntax-stop
            g = Api.lean_codegraph(dir)
            @test length(g.modules["Root"].imports_internal) == n_mods
            @test "Mod.M120" in g.modules["Root"].imports_internal
            @test !("Fake.AfterDecl" in g.modules["Root"].imports_external)
        finally
            rm(dir; recursive = true, force = true)
        end
    end

    @testset "3. Compaction-Safe ETag Api.slice, Api.outline & Api.bump_read_epoch!" begin
        dir = mktempdir()
        try
            fp = joinpath(dir, "sample.jl")
            write(fp, """
            struct BoxV14
                val::Int
            end

            function target_fn(x::Int)::Int
                return x + 10
            end

            other_fn(y::Int) = y * 2
            """)

            out = Api.outline(fp)
            names_out = String[item.name for item in out]
            @test "BoxV14" in names_out
            @test "target_fn" in names_out
            @test "other_fn" in names_out

            r1 = Api.slice(fp, :target_fn)
            @test !r1.unchanged
            @test length(r1.slices) == 1
            @test occursin("return x + 10", r1.text)
            @test !occursin("other_fn", r1.text)

            # Without explicit `if_none_match`, slice NEVER silently suppresses content
            r_no_etag = Api.slice(fp, :target_fn)
            @test !r_no_etag.unchanged
            @test r_no_etag.etag == r1.etag

            # Matching `if_none_match` returns compact UNCHANGED marker
            r_hit = Api.slice(fp, :target_fn; if_none_match = r1.etag)
            @test r_hit.unchanged
            @test startswith(r_hit.text, "UNCHANGED ")

            # `force=true` bypasses ETag match
            r_force = Api.slice(fp, :target_fn; if_none_match = r1.etag, force = true)
            @test !r_force.unchanged
            @test occursin("return x + 10", r_force.text)

            # `bump_read_epoch!()` invalidates prior ETags (compaction-proof)
            ep_before = Api.read_epoch()
            ep_after = Api.bump_read_epoch!()
            @test ep_after == ep_before + 1
            r_after_bump = Api.slice(fp, :target_fn; if_none_match = r1.etag)
            @test !r_after_bump.unchanged
            @test r_after_bump.etag != r1.etag
            @test occursin("return x + 10", r_after_bump.text)
        finally
            rm(dir; recursive = true, force = true)
        end
    end

    @testset "4. Extended digest.jl (digest_test_output, digest_stacktrace) & compact_turn_costs" begin
        pass_log = """
        Updating registry at `~/.julia/registries/General.toml`
        Precompiling packages...
        Test Summary: | Pass  Total  Time
        Suite A       |   20     20  0.2s
        Suite B       |   30     30  0.3s
        \tElapsed (wall clock) time (h:mm:ss or m:ss): 0:02.10
        \tMaximum resident set size (kbytes): 524288
        \tSwaps: 0
        """
        dig_ok = Api.digest_test_output(pass_log)
        @test occursin("PASS | suites=2 pass=50/50 fail=0", dig_ok)
        @test occursin("Swaps:0", dig_ok)
        @test occursin("rss=0.5GiB", dig_ok)

        fail_log = """
        Test Failed at /work/repo/test/t.jl:12
          Expression: f(1) == 3
           Evaluated: 2 == 3
        ERROR: Package Demo errored during testing
        Stacktrace:
          [1] f(x::Int64)
            @ Demo /work/repo/src/core.jl:7
          [2] macro expansion
            @ ~/.julia/juliaup/julia-1.13.5+0.x64.linux.gnu/share/julia/stdlib/v1.13/Test/src/Test.jl:1967 [inlined]
          [3] top-level scope
            @ /work/repo/test/t.jl:12
          [4] include(mod::Module, _path::String)
            @ Base ./Base.jl:309
          [5] _start()
            @ Base ./client.jl:577
        """
        dig_fail = Api.digest_test_output(fail_log; repo_root = "/work/repo")
        @test startswith(dig_fail, "FAIL |")
        @test occursin("/work/repo/src/core.jl:7", dig_fail)
        @test occursin("/work/repo/test/t.jl:12", dig_fail)
        @test occursin("+3 stdlib/Base/Pkg frames omitted", dig_fail)
        @test !occursin("Test/src/Test.jl", dig_fail)

        raw_costs = Dict{String, Any}(
            "call" => 3,
            "execution_seconds" => 0.025,
            "compile_seconds" => 0.005,
            "allocated_bytes" => 8192,
            "limits" => "Execution includes parsing, lowering, import/compilation and bookkeeping...",
            "serialization_seconds" => nothing,
        )
        cc = Api.compact_turn_costs(raw_costs)
        @test !haskey(cc, "limits")
        @test !haskey(cc, "serialization_seconds")
        @test cc["execution_seconds"] == 0.025
    end

    @testset "5. Fused Api.patch_file(..., verify=...) Single-Turn Verdict" begin
        dir = mktempdir()
        try
            fp = joinpath(dir, "fused.jl")
            write(fp, "inc(x::Int) = x + 1\n")

            res_ok = Api.patch_file(
                fp, "x + 1", "x + 2";
                refresh_graph = false,
                verify = p -> occursin("x + 2", read(p, String)),
            )
            @test res_ok.ok === true
            @test res_ok.applied === true
            @test res_ok.verify_ok === true
            @test res_ok.verify_summary == "PASS"
            @test startswith(res_ok.compact_verdict, "OK | APPLIED fused.jl")
            @test ncodeunits(res_ok.compact_verdict) < 160

            res_fail = Api.patch_file(
                fp, "x + 2", "x + 3";
                refresh_graph = false,
                verify = _ -> false,
            )
            @test res_fail.ok === false
            @test res_fail.verify_ok === false
            @test res_fail.verify_summary == "FAIL"
            @test startswith(res_fail.compact_verdict, "FAIL | APPLIED fused.jl")

            @test occursin("slice", Api.lab("slice"))
            @test occursin("digest_test_output", Api.lab("digest"))
        finally
            rm(dir; recursive = true, force = true)
        end
    end

    @testset "6. D1 Iterative SCC/Topo Stress (20,000-Node Chain + 5,000-Node Cycle at Default Stack)" begin
        # Direct graph-engine stress: 20,000-node linear chain + 5,000-node cycle (25,000 nodes total)
        n_chain = 20_000
        n_cycle = 5_000
        n_total = n_chain + n_cycle
        adj = Vector{Vector{Int}}(undef, n_total)
        for i in 1:(n_chain - 1)
            adj[i] = Int[i + 1]
        end
        adj[n_chain] = Int[]
        for j in 1:(n_cycle - 1)
            adj[n_chain + j] = Int[n_chain + j + 1]
        end
        adj[n_total] = Int[n_chain + 1]

        sccs = Palette.Pharos._lean_tarjan_scc(adj)
        @test length(sccs) == n_chain + 1
        @test maximum(length, sccs) == n_cycle

        topo = Palette.Pharos._lean_topo_layers(adj)
        @test length(topo) == n_total
        @test topo[1] == n_chain - 1
        @test topo[n_chain] == 0
        @test topo[n_chain + 1] >= 1

        # End-to-end lean_codegraph + lean_cone on a 20,000-decl deep Lean chain at default stack size
        dir = mktempdir()
        try
            io = IOBuffer()
            println(io, "def d1 : Nat := 0")
            for k in 2:n_chain
                println(io, "def d$(k) : Nat := d$(k - 1)")
            end
            write(joinpath(dir, "DeepChain.lean"), String(take!(io)))

            g = Api.lean_codegraph(dir)
            @test length(g.decls) == n_chain
            @test length(g.sccs) == n_chain
            @test g.topo_layer[n_chain] == n_chain - 1
            cone = Api.lean_cone(g, "d$(n_chain)")
            @test length(cone.nodes) == n_chain
        finally
            rm(dir; recursive = true, force = true)
        end
    end

    @testset "7. External Library Root Prefix Guard (Snowball l.403)" begin
        dir = mktempdir()
        try
            mkpath(joinpath(dir, "FLT", "Mathlib", "Algebra"))
            write(joinpath(dir, "FLT", "Mathlib", "Algebra", "Foo.lean"), "def fltLocalFoo : Nat := 1\n")
            write(joinpath(dir, "FLT", "ExtOnly.lean"), "import Mathlib.Algebra.Foo\nimport Std.Data.HashMap\ndef useExt : Nat := 2\n")
            write(joinpath(dir, "FLT", "Both.lean"), "import Mathlib.Algebra.Foo\nimport FLT.Mathlib.Algebra.Foo\ndef useBoth : Nat := fltLocalFoo\n")

            g = Api.lean_codegraph(dir)
            @test isempty(g.modules["FLT.ExtOnly"].imports_internal)
            @test "Mathlib.Algebra.Foo" in g.modules["FLT.ExtOnly"].imports_external
            @test "Std.Data.HashMap" in g.modules["FLT.ExtOnly"].imports_external
            @test "FLT.Mathlib.Algebra.Foo" in g.modules["FLT.Both"].imports_internal
            @test "Mathlib.Algebra.Foo" in g.modules["FLT.Both"].imports_external

            # When indexing Mathlib itself, exact known module keys still resolve internally
            mdir = joinpath(dir, "mathlib_self")
            mkpath(joinpath(mdir, "Mathlib", "Algebra"))
            write(joinpath(mdir, "Mathlib", "Algebra", "Foo.lean"), "def mlFoo : Nat := 1\n")
            write(joinpath(mdir, "Mathlib", "Algebra", "Bar.lean"), "import Mathlib.Algebra.Foo\ndef mlBar : Nat := mlFoo\n")
            gm = Api.lean_codegraph(mdir)
            @test "Mathlib.Algebra.Foo" in gm.modules["Mathlib.Algebra.Bar"].imports_internal
            @test isempty(gm.modules["Mathlib.Algebra.Bar"].imports_external)
        finally
            rm(dir; recursive = true, force = true)
        end
    end
end
