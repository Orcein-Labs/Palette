using Test
using Palette
using SHA

@testset "Palette Certifier Forge & Lean-to-Palette Ghidra Bridge" begin
    @testset "Certifier Forge: AST scan, isolated mutant killing, subprocess kill & report drift" begin
        dir = mktempdir(; prefix = "palette_forge_test_")
        try
            clean_path = joinpath(dir, "certify_sample.jl")
            clean_src = """
            @inline function _check(cond::Bool, msg::AbstractString)::Nothing
                cond || error("CERT FAIL: " * msg)
                return nothing
            end

            function fmt_rat_lo(x::Float64, d::Int)::String
                return string(round(x; digits = d))
            end

            function certify_bounds(; tol::Float64 = 1e-9)::Nothing
                s = 0.8112781244591325
                gap = 2.0 * s - 1.5
                _check(gap > 0.0, "gap must be strictly positive")
                _check(s >= 0.811278, "s lower bound pin")
                _check(s <= 0.811279, "s upper bound pin")
                _check(Int(16) == 16, "exact cardinality pin")
                _ = fmt_rat_lo(s, 6)
                return nothing
            end

            function main()::Nothing
                certify_bounds()
                return nothing
            end

            if abspath(PROGRAM_FILE) == @__FILE__
                main()
            end
            """
            write(clean_path, clean_src)
            orig_sha = bytes2hex(sha256(clean_src))

            # 1. Zero-dep AST inventory
            scan = Api.scan_certifier(clean_path)
            @test scan isa CertScanResult
            @test scan.n_check_pins == 4
            @test scan.n_assert_macros == 0
            @test scan.n_rng_hazards == 0
            @test scan.n_tol_literals == 1
            @test scan.n_fmt_outward == 1
            @test scan.n_sprintf_calls == 0
            @test scan.parse_ms >= 0.0

            # 2. Hygiene hazard detection on dirty fixture
            dirty_path = joinpath(dir, "dirty_cert.jl")
            write(dirty_path, """
            using Random, Printf
            function bad_cert()
                rng = MersenneTwister(42)
                p = randperm(rng, 4)
                @assert length(p) == 4
                return @sprintf("%.4f", 1.23456)
            end
            """)
            dscan = Api.scan_certifier(dirty_path)
            @test dscan.n_assert_macros == 1
            @test dscan.n_rng_hazards == 2
            @test dscan.n_sprintf_calls == 1

            # 3. Live isolated mutant killing + cold subprocess rc != 0 confirmation
            res = Api.perturb_certifier!(clean_path; entry = :main, max_mutants = 6, confirm_subprocess = true)
            @test res isa CertPerturbResult
            @test res.sha256 == orig_sha
            @test bytes2hex(sha256(read(clean_path, String))) == orig_sha   # original file untouched!
            @test res.total == 7   # 6 in-world + 1 subprocess
            @test res.killed == 7
            @test res.survived == 0
            @test res.kill_rate == 1.0
            @test res.confirm_subprocess
            @test res.subprocess_killed
            @test any(o -> o.fault_class === :PIN_INVERT && o.killed, res.outcomes)
            @test any(o -> o.fault_class === :RELOP_FLIP && o.killed, res.outcomes)
            @test any(o -> o.fault_class === :BOUND_PERTURB && o.killed, res.outcomes)
            @test any(o -> o.fault_class === :SUBPROCESS_KILL && o.mode === :subprocess && o.killed, res.outcomes)

            # 4. Dead/unreachable pin detection (must report SURVIVED!)
            dead_path = joinpath(dir, "dead_pin_cert.jl")
            write(dead_path, """
            @inline _check(c::Bool, m::AbstractString) = c || error(m)
            function unused_helper()
                _check(1 == 1, "dead check never called")
            end
            function main()
                return nothing
            end
            """)
            dead_res = Api.perturb_certifier!(dead_path; entry = :main, max_mutants = 2, confirm_subprocess = false)
            @test dead_res.total >= 1
            @test dead_res.survived == dead_res.total
            @test dead_res.kill_rate == 0.0

            # 5. Single-Source-of-Truth Certified Report Renderer & 1-ULP Drift Gate
            tokens = Dict(
                "thm1.s_lo" => "0.811278124459132",
                "thm1.s_hi" => "0.811278124459133",
                "thm4.w2_k1_lo" => "0.361800",
            )
            tpl = """
            | Quantity | Certified Bound | Receipt |
            |---|---|---|
            | `s` | `[{{cert:thm1.s_lo}}, {{cert:thm1.s_hi}}]` | `{{cert:meta.receipt_sha256}}` |
            | `W_2(K=1)` | `>= {{cert:thm4.w2_k1_lo}}` | `{{cert:meta.receipt_sha256}}` |
            """
            rend = Api.render_certified_report(tpl, tokens; certifier_sha256 = orig_sha)
            @test rend.tokens_used == 5
            @test occursin("0.811278124459132", rend.rendered)
            @test occursin("0.361800", rend.rendered)
            @test occursin(first(rend.receipt_sha256, 16), rend.rendered)

            # Unknown token fails closed
            @test_throws ArgumentError Api.render_certified_report("x={{cert:nonexistent}}", tokens)

            # Clean verification passes
            v_ok = Api.verify_certified_report(tpl, rend.rendered, tokens; certifier_sha256 = orig_sha)
            @test v_ok isa CertReportVerifyResult
            @test v_ok.ok
            @test v_ok.drift_line == 0
            @test v_ok.matched_tokens == 5
            @test occursin("EXACT_MATCH", v_ok.reason)

            # 1-ULP manual Markdown typo is caught at exact line
            tampered = replace(rend.rendered, "0.361800" => "0.361801"; count = 1)
            v_bad = Api.verify_certified_report(tpl, tampered, tokens; certifier_sha256 = orig_sha)
            @test !v_bad.ok
            @test v_bad.drift_line == 4
            @test occursin("DRIFT_DETECTED at line 4", v_bad.reason)
        finally
            rm(dir; recursive = true, force = true)
        end
    end

    @testset "Lean-to-Palette Ghidra Bridge: Pharos.lean_codegraph, cones, decompilation & twins" begin
        dir = mktempdir(; prefix = "palette_lean_ghidra_test_")
        try
            # Module M10001: core partition filtration + C_1 entropy price
            write(joinpath(dir, "M10001.lean"), """
            module
            public import Mathlib
            /- nested comment /- with fake axiom bad_ax : False -/ still commented -/
            -- line comment with fake sorry
            namespace w100001

            abbrev w142571 (N : Type) : Type := ℝ → Setoid (N → Fin 2)

            structure w892331 (x : w142571 N) : Prop where
              mono : Monotone x
              finite : (Set.range x).Finite

            noncomputable def w082968 (v : Matrix ρ κ ℤ) (w : Matrix ρ κ ℝ) : ℝ :=
              ∑ j, ∑ i, (w j i * Real.log |(v j i : ℝ)| + Real.negMulLog (w j i))

            structure w988133 (J : w142571 N → ℝ) (Δ : ℕ → w142571 N → ℝ) : Prop where
              prime : ∀ ℓ : ℕ, ℓ.Prime → Δ ℓ = Δ ℓ
              star : ∀ x, w082968 1 1 ≥ 0

            end w100001
            """)

            # Module M10002: imports M10001, defines rank geometry bundle & p-adic cost + axiom + sorry test
            write(joinpath(dir, "M10002.lean"), """
            module
            public import P.M10001
            public import P.M99999
            noncomputable section
            namespace w100001

            axiom v777001 : True

            open Classical in
            def w546686 (ℓ : Nat.Primes) (t : Matrix κ ι ℤ) : ℝ≥0∞ :=
              w888123 ℓ t

            structure v827334 where
              mass : ℝ
              normal : w892331
              prod : w988133
              move : Equiv.Perm (Fin 2)

            theorem w300001 : True := by
              have _ := v777001
              have _ := v827334.mass
              sorry

            end w100001
            """)

            # Module M10003: separate branch (uses Lean 4.34 `import all`, NOT M10002) with structural twins + degree pkg
            write(joinpath(dir, "M10003.lean"), """
            module
            import all P.M10001
            noncomputable section
            namespace w100001

            def w522081 (g : Matrix κ ι ℤ) : ℝ :=
              ∑ k, Real.log (1 + (Finset.univ.filter fun i => g k i ≠ 0).card)

            def w884184 (ℓ : Nat.Primes) (t : Matrix κ ι ℤ) : ℝ≥0∞ :=
              w888456 ℓ t

            structure v622112 where
              deg : Matrix κ ι ℤ → ℝ
              nonpos : ∀ x, deg x ≤ 0
              step : ∀ u, -Real.binEntropy u ≤ deg 0
              cut : ∀ x, deg x ≤ 0

            end w100001
            """)

            g = Palette.Pharos.lean_codegraph(dir)
            @test g isa Palette.Pharos.LeanProofGraph
            @test g === Api.lean_codegraph(dir) || length(g.decls) == length(Api.lean_codegraph(dir).decls)
            @test length(g.modules) == 3
            @test length(g.decls) == 11
            @test count(d -> d.kind === :axiom, g.decls) == 1
            @test count(d -> d.has_sorry, g.decls) == 1
            @test count(c -> length(c) > 1, g.sccs) == 0   # strict acyclic DAG!
            @test g.parse_ms >= 0.0 && g.graph_ms >= 0.0

            # Cone audit for theorem w300001 (reaches axiom v777001, sorry, v827334, w988133, w892331, w142571)
            cone = Api.lean_cone(g, "w300001")
            @test cone isa Palette.Pharos.LeanCone
            @test cone.axioms == 1
            @test cone.sorries == 1
            @test length(cone.nodes) >= 6

            # External obfuscated frontier detection on w546686 (references unindexed w888123)
            c_padic = Api.lean_cone(g, "w546686")
            @test "w888123" in c_padic.ext_obfuscated
            @test c_padic.classical >= 1

            # Zero-cheating semantic archetype decompilation
            @test Api.lean_decompile(g, "w082968").archetype === :ENTROPY_PRICE_KERNEL
            @test Api.lean_decompile(g, "w988133").archetype === :ENTROPY_PRICE_KERNEL
            @test Api.lean_decompile(g, "w892331").archetype === :PARTITION_FILTRATION_LATTICE
            @test Api.lean_decompile(g, "v827334").archetype === :RANK_GEOMETRY_BUNDLE
            @test Api.lean_decompile(g, "v622112").archetype === :ARITHMETIC_DEGREE_PACKAGE
            @test Api.lean_decompile(g, "w546686").archetype === :PADIC_LOCAL_VALUATION

            # Unsupervised cross-module structural twin clustering
            twins = Api.lean_twins(g; min_cosine = 0.90, limit = 10, cross_module = true)
            @test !isempty(twins)
            pair_names = Set((min(t.name_a, t.name_b), max(t.name_a, t.name_b)) for t in twins)
            @test ("w546686", "w884184") in pair_names
            @test ("w082968", "w522081") in pair_names

            # Hubs ranking
            hubs = Api.lean_hubs(g; limit = 5)
            @test !isempty(hubs)
            @test hubs[1].name == "w142571"
            @test hubs[1].in_degree >= 2

            # Verify Lean 4.34 `import all` was parsed into internal imports
            @test "M10001" in g.modules["M10003"].imports_internal

            # Streaming trust-boundary & transitive cone audit
            audit_all = Api.lean_trust_audit(dir)
            @test audit_all isa Palette.Pharos.LeanTrustAuditResult
            @test audit_all.n_files == 3
            @test audit_all.hit_counts[:axiom] == 1
            @test audit_all.hit_counts[:sorry] == 1
            @test audit_all.hit_counts[:native_decide] == 0
            @test "P.M99999" in audit_all.non_mathlib_imports

            # Cone rooted strictly at M10003 (reaches M10001 via `import all`, excludes M10002's axiom & sorry!)
            audit_m3 = Api.lean_trust_audit(dir; roots = ["M10003"])
            @test audit_m3.cone_modules == ["M10003"] || "M10003" in audit_m3.cone_modules
            @test audit_m3.cone_hit_counts[:axiom] == 0
            @test audit_m3.cone_hit_counts[:sorry] == 0

            # Test nested subdir module resolution + native_decide / @[extern / string-literal immunity
            mkpath(joinpath(dir, "Sub"))
            write(joinpath(dir, "Sub", "Clean.lean"), """
            import Mathlib
            def msg : String := "sorry axiom native_decide @[extern unsafe"
            /- sorry axiom native_decide -/
            theorem ok : True := trivial
            """)
            write(joinpath(dir, "Sub", "Dirty.lean"), """
            import all Sub.Clean
            @[extern "c_fn"] opaque ext_fn : Nat → Nat
            theorem nd : 1 = 1 := by native_decide
            """)
            sub_audit = Api.lean_trust_audit(dir; roots = ["Sub.Dirty"])
            @test Set(sub_audit.cone_modules) == Set(["Sub.Clean", "Sub.Dirty"])
            @test sub_audit.cone_hit_counts[:attr_extern] == 1
            @test sub_audit.cone_hit_counts[:opaque] == 1
            @test sub_audit.cone_hit_counts[:native_decide] == 1
            @test sub_audit.cone_hit_counts[:sorry] == 0
            @test sub_audit.cone_hit_counts[:axiom] == 0

            # Error handling on missing directory / symbol
            @test_throws ArgumentError Api.lean_codegraph(joinpath(dir, "does_not_exist"))
            @test_throws ArgumentError Api.lean_trust_audit(joinpath(dir, "does_not_exist"))
            @test_throws ArgumentError Api.lean_cone(g, "nonexistent_sym_999")
            @test_throws ArgumentError Api.lean_decompile(g, "nonexistent_sym_999")
        finally
            rm(dir; recursive = true, force = true)
        end
    end

    @testset "Api.lab() self-discovery registration for Forge & Lean Ghidra tools" begin
        Palette._clear_lab_cache!()
        q_forge = Api.lab("forge")
        @test occursin("perturb_certifier!", q_forge)
        @test occursin("render_certified_report", q_forge)

        q_lean = Api.lab("lean")
        @test occursin("lean_codegraph", q_lean)
        @test occursin("lean_decompile", q_lean)

        for sym in (:scan_certifier, :perturb_certifier!, :render_certified_report, :verify_certified_report, :lean_codegraph, :lean_cone, :lean_decompile, :lean_twins, :lean_hubs, :lean_trust_audit)
            card = Api.lab(sym)
            @test occursin("Signatures:", card)
            @test occursin("Recipe:", card)
            @test occursin("Gotcha:", card)
        end
    end
end
