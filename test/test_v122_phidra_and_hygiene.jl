using Test
using Serialization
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

            # C2a: Adding a declaration to an existing file invalidates cache
            base_path = joinpath(dir, "Base.lean")
            orig_mtime = stat(base_path).mtime
            write(base_path, """
            structure MyCarrier where
              rank : Nat
              weight : Nat
            def baseVal : Nat := 42
            def addedDecl : Nat := 99
            """)
            g_add_decl = Api.lean_codegraph(dir; include_bodies = false, cache_path = cpath)
            @test any(d -> d.short_name == "addedDecl", g_add_decl.decls)

            # C2b: Same-mtime in-place content edit invalidates cache (SHA-256 content manifest)
            write(base_path, """
            structure MyCarrier where
              rank : Nat
              weight : Nat
            def baseVal : Nat := 42
            def renamedXY : Nat := 99
            """)
            run(`touch -d @$(floor(Int, orig_mtime)) $(base_path)`)
            g_same_mtime = Api.lean_codegraph(dir; include_bodies = false, cache_path = cpath)
            @test any(d -> d.short_name == "renamedXY", g_same_mtime.decls)
            @test !any(d -> d.short_name == "addedDecl", g_same_mtime.decls)

            # C2c: Adding a new module invalidates cache
            extra_path = joinpath(dir, "Extra.lean")
            write(extra_path, "def extraFn : Nat := 7\n")
            g_add_mod = Api.lean_codegraph(dir; include_bodies = false, cache_path = cpath)
            @test haskey(g_add_mod.modules, "Extra")
            @test any(d -> d.short_name == "extraFn", g_add_mod.decls)

            # C2d: Deleting a module invalidates cache
            rm(extra_path)
            g_del_mod = Api.lean_codegraph(dir; include_bodies = false, cache_path = cpath)
            @test !haskey(g_del_mod.modules, "Extra")
            @test !any(d -> d.short_name == "extraFn", g_del_mod.decls)

            # C2e: Legacy 3-tuple and corrupt cache automatically rebuild
            Serialization.serialize(cpath, (abspath(dir), false, g1))
            g_legacy = Api.lean_codegraph(dir; include_bodies = false, cache_path = cpath)
            @test any(d -> d.short_name == "renamedXY", g_legacy.decls)
            write(cpath, "corrupt_non_jls_bytes")
            g_corrupt = Api.lean_codegraph(dir; include_bodies = false, cache_path = cpath)
            @test length(g_corrupt.modules) == 2
            @test any(d -> d.short_name == "renamedXY", g_corrupt.decls)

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
        @test occursin("lean_verify_axioms_log", Api.lab("phidra"))
        @test occursin("lean_preflight", Api.help(:lean_preflight))
        @test occursin("lean_verify_axioms_log", Api.help(:lean_verify_axioms_log))
        @test occursin("digest_lean_errors", Api.help(:digest_lean_errors))
    end

    @testset "6. Api.lean_verify_axioms_log (multiline-safe #print axioms matrix)" begin
        clean_log = """
        \e[32minfo:\e[0m Demo/Core.lean:10:0: 'Demo.pureLemma' does not depend on any axioms
        'Demo.singleLine' depends on axioms: [propext, Classical.choice, Quot.sound]
        'Demo.wrappedMultiLine' depends on axioms: [propext,
          Classical.choice,
          Quot.sound]
        'Demo.nextLineBracket' depends on axioms:
          [propext,
           Quot.sound]
        """
        r_clean = Api.lean_verify_axioms_log(
            clean_log;
            require_theorems = ["Demo.pureLemma", "Demo.singleLine", "Demo.wrappedMultiLine", "Demo.nextLineBracket"],
        )
        @test r_clean isa LeanAxiomAuditResult
        @test r_clean.passed === true
        @test length(r_clean.checked) == 4
        @test isempty(r_clean.bad_axioms)
        @test isempty(r_clean.missing)
        @test r_clean.checked["Demo.wrappedMultiLine"] == ["propext", "Classical.choice", "Quot.sound"]
        @test isempty(r_clean.checked["Demo.pureLemma"])

        # Mutant 1: single-line sorryAx
        r_sorry = Api.lean_verify_axioms_log("'Demo.bad1' depends on axioms: [propext, sorryAx]\n")
        @test !r_sorry.passed
        @test ("Demo.bad1", "sorryAx") in r_sorry.bad_axioms

        # Mutant 2: wrapped multi-line sneaky custom axiom (missed by naive single-line regexes)
        wrapped_sneaky = """
        'Demo.longWrappedThm' depends on axioms: [propext,
          Classical.choice,
          Quot.sound,
          Sneaky.customAxiom]
        """
        r_sneaky = Api.lean_verify_axioms_log(wrapped_sneaky)
        @test !r_sneaky.passed
        @test ("Demo.longWrappedThm", "Sneaky.customAxiom") in r_sneaky.bad_axioms

        # Mutant 3: truncated / unterminated axiom list fails closed
        r_trunc = Api.lean_verify_axioms_log("'Demo.cutOff' depends on axioms: [propext,\n  Classical.choice\n")
        @test !r_trunc.passed
        @test ("Demo.cutOff", "<unterminated axiom list>") in r_trunc.bad_axioms

        # Mutant 4: required theorem absent
        r_miss = Api.lean_verify_axioms_log(
            "'Demo.present' depends on axioms: [propext]\n";
            require_theorems = ["Demo.present", "Demo.absent"],
        )
        @test !r_miss.passed
        @test r_miss.missing == ["Demo.absent"]

        # Mutant 5: empty log fails closed
        r_empty = Api.lean_verify_axioms_log("Build completed successfully.\n")
        @test !r_empty.passed
        @test isempty(r_empty.checked)

        # Mutant 6 (A2a): plain `error:` line alongside valid axiom lines fails closed
        r_err_plain = Api.lean_verify_axioms_log(
            "'Demo.ok' depends on axioms: [propext, Classical.choice, Quot.sound]\n" *
            "error: unknown identifier 'broken'\n",
        )
        @test !r_err_plain.passed
        @test any(p -> p[1] == "<compiler_error>" && occursin("unknown identifier", p[2]), r_err_plain.bad_axioms)

        # Mutant 7 (A2b): `File.lean:12:4: error:` line alongside valid axioms fails closed
        r_err_loc = Api.lean_verify_axioms_log(
            "'Demo.ok' depends on axioms: [propext]\n" *
            "Demo/Main.lean:12:4: error: type mismatch\n",
        )
        @test !r_err_loc.passed
        @test any(p -> p[1] == "<compiler_error>" && occursin("type mismatch", p[2]), r_err_loc.bad_axioms)

        # Mutant 8 (A2c): ANSI-colored `error:` line fails closed
        r_err_ansi = Api.lean_verify_axioms_log(
            "'Demo.ok' depends on axioms: [propext]\n" *
            "\e[31merror:\e[0m failed to synthesize instance\n",
        )
        @test !r_err_ansi.passed
        @test any(p -> p[1] == "<compiler_error>" && occursin("failed to synthesize", p[2]), r_err_ansi.bad_axioms)

        # Clean control (A2d): theorem name containing `error` does NOT false-positive
        r_err_name = Api.lean_verify_axioms_log(
            "info: Demo/Bounds.lean:42:0: 'MyProj.error_bound' depends on axioms: [propext, Classical.choice, Quot.sound]\n",
            require_theorems = ["MyProj.error_bound"],
        )
        @test r_err_name.passed === true
        @test isempty(r_err_name.bad_axioms)
        @test isempty(r_err_name.missing)
    end

    @testset "7. Planted-Mutant Verification Matrix (100% catch, 0 FP)" begin
        dir = mktempdir()
        try
            # Isolated seam-audit mutants (each triggers its exact SA rule independently)
            seam_mutants = Tuple{String, String, String}[
                ("SA01", "def g := Equiv.Perm (Fin 1)\n", "perm1"),
                ("SA02", "def s := { Sample := Unit }\n", "unit_sample"),
                ("SA03", "def l := { liftMap := id }\n", "id_lift"),
                ("SA04", "def e := { E := fun _ => 0 }\n", "zero_e"),
                ("SA05", "def g0 := { G₀ := 0 }\n", "zero_g0"),
                ("SA06", "def m := finDimRankLattice Nat 0\n", "twopt"),
            ]
            for (expected_code, snippet, tag) in seam_mutants
                sub = joinpath(dir, "seam_$(tag)")
                mkpath(sub)
                write(joinpath(sub, "CoreSpec.lean"), "structure RealCarrier where\n  res : Nat\n")
                write(joinpath(sub, "Target.lean"), "import CoreSpec\ndef useC (A : RealCarrier) := A.res\n" * snippet)
                ra = Api.lean_seam_audit(sub; targets = ["Target"], require_imports = ["CoreSpec"], require_anchors = ["A.res"])
                @test !ra.ok
                @test any(v -> v.code == expected_code, ra.violations)
            end

            # Isolated missing-import (SA07) and missing-anchor (SA08) mutants
            sub_dec = joinpath(dir, "seam_decoupled")
            mkpath(sub_dec)
            write(joinpath(sub_dec, "CoreSpec.lean"), "structure RealCarrier where\n  res : Nat\n")
            write(joinpath(sub_dec, "Target.lean"), "def trivialThing : Nat := 7\n")
            ra_dec = Api.lean_seam_audit(sub_dec; targets = ["Target"], require_imports = ["CoreSpec"], require_anchors = ["RealCarrier"])
            @test !ra_dec.ok
            @test any(v -> v.code == "SA07", ra_dec.violations)
            @test any(v -> v.code == "SA08", ra_dec.violations)

            # Isolated preflight mutants (LP01-LP09) + clean control (0 FP)
            hdr = "set_option autoImplicit false\nset_option relaxedAutoImplicit false\nset_option maxSynthPendingDepth 3\n"
            lp_mutants = Tuple{String, String, String}[
                ("LP01", "def noHdr : Nat := 1\n", "lp01"),
                ("LP02", hdr * "def badOp (a b : Nat) := a *ᵥ b\n", "lp02"),
                ("LP03", hdr * "theorem badLetI : True := by\n  letI h : 0 ≤ 1 := Nat.zero_le 1\n  trivial\n", "lp03"),
                ("LP04", hdr * "open Quotient\ndef q : Nat := 1\n", "lp04"),
                ("LP05", hdr * "@[reducible] def badLat : CompleteLattice Prop := inferInstance\n", "lp05"),
                ("LP06", hdr * "def badWitt := WittVector.map (↑f)\n", "lp06"),
                ("LP08", hdr * "unsafe def badUnsafe : Nat := 0\n", "lp08"),
                ("LP09", hdr * "theorem dupSimp (h : True) : True := by\n  simp [h, h]\n", "lp09"),
            ]
            for (expected_code, src, tag) in lp_mutants
                fp = joinpath(dir, "pf_$(tag).lean")
                write(fp, src)
                rp = Api.lean_preflight(fp)
                @test any(f -> f.code == expected_code, rp.findings)
            end

            # Clean Lean 4.34 multi-file control: 0 preflight errors/warnings, 0 seam violations
            clean_dir = joinpath(dir, "clean_control")
            mkpath(clean_dir)
            write(joinpath(clean_dir, "CoreSpec.lean"), hdr * "structure RealCarrier where\n  res : Nat\n")
            write(joinpath(clean_dir, "CoupledBridge.lean"), "import CoreSpec\n" * hdr * "def realBound (A : RealCarrier) : Nat := A.res + 1\n")
            rp_clean = Api.lean_preflight(clean_dir)
            @test rp_clean isa LeanPreflightResult
            @test rp_clean.ok === true
            @test rp_clean.errors == 0
            @test rp_clean.warnings == 0
            ra_clean = Api.lean_seam_audit(clean_dir; targets = ["CoupledBridge"], require_imports = ["CoreSpec"], require_anchors = ["RealCarrier", "A.res"])
            @test ra_clean.ok === true
            @test isempty(ra_clean.violations)
        finally
            rm(dir; recursive = true, force = true)
        end
    end

    @testset "8. Concise Base.show & examples/phidra_demo.jl Drift Guard" begin
        dir = mktempdir()
        try
            write(joinpath(dir, "Core.lean"),
                  "set_option autoImplicit false\nset_option relaxedAutoImplicit false\nset_option maxSynthPendingDepth 3\ndef x : Nat := 1\n")
            rp = Api.lean_preflight(dir)
            sa = Api.lean_seam_audit(dir)
            bp = Api.lean_extract_cone(dir, ["Core"])
            ax = Api.lean_verify_axioms_log("'Core.x' does not depend on any axioms\n")

            @test occursin("LeanPreflightResult(OK", sprint(show, rp))
            @test occursin("LeanSeamAuditResult(OK", sprint(show, sa))
            @test occursin("LeanConeBlueprintResult(modules=1", sprint(show, bp))
            @test occursin("LeanAxiomAuditResult(PASS, checked=1", sprint(show, ax))
        finally
            rm(dir; recursive = true, force = true)
        end

        # Live drift guard: execute examples/phidra_demo.jl in an isolated module
        demo_path = normpath(joinpath(@__DIR__, "..", "examples", "phidra_demo.jl"))
        @test isfile(demo_path)
        demo_mod = Module(:PhidraDemoSmoke)
        Base.include(demo_mod, demo_path)
        demo_out = mktemp() do _, io
            redirect_stdout(io) do
                Base.invokelatest(demo_mod.main, String[])
            end
            flush(io)
            seekstart(io)
            read(io, String)
        end
        @test occursin("Api.lean_preflight", demo_out)
        @test occursin("Api.lean_seam_audit", demo_out)
        @test occursin("Api.digest_lean_errors", demo_out)
        @test occursin("Api.lean_extract_cone", demo_out)
        @test occursin("mainCrossingBound", demo_out)
    end
end
