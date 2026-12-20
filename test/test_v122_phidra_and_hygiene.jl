using Test
using Palette

@testset "Palette v1.2.2 Phidra Promotion & Lean Workbench" begin
    @testset "1. lean_codegraph include_bodies=false & atomic .jls cache" begin
        dir = mktempdir()
        try
            write(joinpath(dir, "Base.lean"), """
            structure MyCarrier where
              rank : Nat
              weight : Nat
            def baseVal : Nat := 42
            """)
            write(joinpath(dir, "Top.lean"), """
            import Base
            theorem topThm : baseVal = 42 := by
              rfl
            """)
            cpath = joinpath(dir, "cache", "graph.jls")
            g1 = Api.lean_codegraph(dir; include_bodies = false, cache_path = cpath)
            @test isfile(cpath)
            @test length(g1.modules) == 2
            @test "Base" in g1.modules["Top"].imports_internal
            @test all(d -> isempty(d.body_text), g1.decls)
            @test any(d -> d.short_name == "MyCarrier" && length(d.fields) == 2, g1.decls)

            # Warm cache hit returns matching graph
            g2 = Api.lean_codegraph(dir; include_bodies = false, cache_path = cpath)
            @test length(g2.modules) == length(g1.modules)
            @test length(g2.decls) == length(g1.decls)

            # Full bodies mode still works independently of include_bodies=false cache
            g_full = Api.lean_codegraph(dir; include_bodies = true)
            top_decl = first(d for d in g_full.decls if d.short_name == "topThm")
            @test occursin("rfl", top_decl.body_text)
        finally
            rm(dir; recursive = true, force = true)
        end
    end

    @testset "2. Api.lean_preflight (LP01-LP09 positive + clean negative controls)" begin
        dir = mktempdir()
        try
            clean_f = joinpath(dir, "Clean.lean")
            write(clean_f, """
            set_option autoImplicit false
            set_option relaxedAutoImplicit false
            set_option maxSynthPendingDepth 3
            -- comment mentioning sorry, Inf.inf, dif_pos, open Quotient must be ignored
            /- nested /- sorry -/ block comment -/
            def cleanVal (x : Nat) : Nat := x + 1
            theorem cleanOk : cleanVal 0 = 1 := rfl
            """)
            r_ok = Api.lean_preflight(clean_f)
            @test r_ok.ok === true
            @test r_ok.errors == 0
            @test r_ok.warnings == 0

            bad_f = joinpath(dir, "Bad.lean")
            write(bad_f, """
            import P.M12345
            open Quotient
            @[reducible]
            def BadSub := CompleteLattice Nat
            def useBanned (a b : Nat) := Inf.inf a b
            theorem badBody : True := by
              letI h : 0 ≤ 1 := Nat.zero_le 1
              have x := WittVector.map (↑f)
              have y := support_add
              simp [h, h] <;> rfl
              sorry
            """)
            r_bad = Api.lean_preflight(bad_f; warn_lines = 5, error_lines = 8)
            codes = Set{String}(f.code for f in r_bad.findings)
            @test !r_bad.ok
            for c in ("LP01", "LP02", "LP03", "LP04", "LP05", "LP06", "LP07", "LP08", "LP09")
                @test c in codes
            end
        finally
            rm(dir; recursive = true, force = true)
        end
    end

    @testset "3. Api.lean_seam_audit (anti-decoupling + anti-stub SA01-SA08)" begin
        dir = mktempdir()
        try
            bad_dir = joinpath(dir, "decoupled")
            mkpath(bad_dir)
            write(joinpath(bad_dir, "MyAdelicAZ.lean"), "def azCore : Nat := 1\n")
            write(joinpath(bad_dir, "MyBridge.lean"), """
            -- does not import MyAdelicAZ!
            def badG := Equiv.Perm (Fin 1)
            def badS := { Sample := Unit, liftMap := id }
            def badE := by refine ⟨fun _ => 0, trivial⟩
            def badInd := stepIndicatorFilt
            def badM := finDimRankLattice Nat 0
            def zeroRec := {
              f1 := fun _ => 0
              f2 := fun _ => 0
              f3 := fun _ => 0
              f4 := fun _ => 0
            }
            """)
            ra_bad = Api.lean_seam_audit(
                bad_dir;
                targets = ["MyBridge"],
                require_imports = ["MyAdelicAZ"],
                require_anchors = ["A.res"],
            )
            vcodes = Set{String}(v.code for v in ra_bad.violations)
            @test !ra_bad.ok
            for c in ("SA01", "SA02", "SA03", "SA04", "SA05", "SA06", "SA07", "SA08")
                @test c in vcodes
            end

            good_dir = joinpath(dir, "coupled")
            mkpath(good_dir)
            write(joinpath(good_dir, "CoupledSpec.lean"), "structure CoupledAdelicAZ where\n  res : Nat\n")
            write(joinpath(good_dir, "CoupledBridge.lean"), """
            import CoupledSpec
            def bridgeRes (A : CoupledAdelicAZ) : Nat := A.res
            """)
            ra_good = Api.lean_seam_audit(
                good_dir;
                targets = ["CoupledBridge"],
                require_imports = ["CoupledSpec"],
                require_anchors = ["CoupledAdelicAZ", "A.res"],
            )
            @test ra_good.ok === true
            @test isempty(ra_good.violations)
        finally
            rm(dir; recursive = true, force = true)
        end
    end

    @testset "4. Api.lean_extract_cone (topological set-diff, Rosetta inline, buckets_only)" begin
        dir = mktempdir()
        try
            mkpath(joinpath(dir, "P"))
            write(joinpath(dir, "P", "M00001.lean"), "def baseFn : Nat := 1\n")
            write(joinpath(dir, "P", "M00002.lean"), """
            import P.M00001
            structure v746865 where
              w282760 : Nat
              w199037 : Nat
            """)
            write(joinpath(dir, "P", "M00003.lean"), """
            import P.M00002
            theorem w303371 (A : v746865) : A.w282760 = A.w282760 := by
              rfl
            """)
            tsv = joinpath(dir, "renames.tsv")
            write(tsv, "release_name\tkind\tname\tqualified_name\tbasis\tconfidence\tdiffers\tdescription\n" *
                       "ns.v746865\tstructure\tArithmeticGaussianGeometry\tns.ArithmeticGaussianGeometry\tsrc\thigh\t\tGaussian geometry\n" *
                       "ns.w282760\tfield\tmap_smul\tns.map_smul\tsrc\thigh\t\tScaling\n")

            bp = Api.lean_extract_cone(
                dir, ["P.M00003"];
                subtract = ["P.M00001"],
                renames_tsv = tsv,
                title = "Test Blueprint",
                max_bucket_lines = 1500,
            )
            @test bp.n_modules == 2
            @test bp.target_cone == 3
            @test bp.subtract_cone == 1
            @test bp.n_buckets == 1
            @test occursin("ArithmeticGaussianGeometry", bp.markdown)
            @test occursin("map_smul", bp.markdown)
            @test !occursin("rfl", bp.markdown)

            bp_min = Api.lean_extract_cone(
                dir, ["P.M00003"];
                subtract = ["P.M00001"],
                renames_tsv = tsv,
                buckets_only = true,
            )
            @test bp_min.n_modules == 2
            @test occursin("P.M00003", bp_min.markdown)
            @test !occursin("### [1/2] `P.M00002`", bp_min.markdown)
        finally
            rm(dir; recursive = true, force = true)
        end
    end

    @testset "5. Api.digest_lean_errors & Api.help -> Api.lab discoverability" begin
        io = IOBuffer()
        println(io, "BUILD_RC=1")
        println(io, "BUILD_SEC=123.45")
        for k in 1:40
            println(io, "warning: Foo.lean:$(100 + k):5: This simp argument is unused:")
            println(io, "  mul_comm")
            println(io, "Hint: Omit it from the simp argument list.")
            println(io, "  [apply] simp only [a, b, c, d, e, f, g, h, i, j, k, l, m, n]")
            println(io, "Note: This linter can be disabled with `set_option linter.unusedSimpArgs false`")
        end
        for k in 1:25
            println(io, "/content/Foo.lean:$(200 + k):10: error: unsolved goals")
            println(io, "case pos")
            println(io, "x y z : Nat")
            println(io, "⊢ x + y = z")
        end
        raw = String(take!(io))
        dig = Api.digest_lean_errors(raw; max_bytes = 2000)
        @test startswith(dig, "LEAN_DIGEST FAIL | errors=25 warnings=40 rc=1 time=123.45s")
        @test ncodeunits(dig) <= 2000
        @test ncodeunits(raw) / ncodeunits(dig) >= 10.0
        @test occursin("unsolved_goals ×25", dig)
        @test occursin("unusedSimpArgs ×40", dig)

        ok_dig = Api.digest_lean_errors("BUILD_RC=0\nBUILD_SEC=14.2\nBuild completed successfully (120 jobs).\n")
        @test startswith(ok_dig, "LEAN_DIGEST PASS | errors=0 warnings=0 rc=0 time=14.2s")

        # Verify R2 help -> lab discoverability on all newly promoted Phidra tools
        @test occursin("lean_preflight", Api.lab("phidra"))
        @test occursin("lean_preflight", Api.help(:lean_preflight))
        @test occursin("digest_lean_errors", Api.help(:digest_lean_errors))
    end
end
