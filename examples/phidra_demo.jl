#!/usr/bin/env julia
#
# Phidra — 60-second self-contained Lean 4 proof-graph & seam-audit showcase.
# Zero external dependencies; no Lean toolchain required for the built-in demo.
#
# Usage:
#   julia --project=. examples/phidra_demo.jl
#   julia --project=. examples/phidra_demo.jl --repo path/to/lean/src --target MyProj.Main

using Palette
using Palette: Api

struct DemoConfig
    repo::String
    targets::Vector{String}
    subtract::Vector{String}
    renames::String
end

function _parse_demo_args(args::Vector{String})::DemoConfig
    repo = ""
    targets = String[]
    subtract = String[]
    renames = ""
    i = 1
    while i <= length(args)
        arg = args[i]
        if arg == "--repo" && i < length(args)
            i += 1
            repo = args[i]
        elseif arg == "--target" && i < length(args)
            i += 1
            push!(targets, args[i])
        elseif arg == "--subtract" && i < length(args)
            i += 1
            push!(subtract, args[i])
        elseif arg == "--renames" && i < length(args)
            i += 1
            renames = args[i]
        elseif arg == "-h" || arg == "--help"
            println("Usage: julia --project=. examples/phidra_demo.jl [--repo DIR --target MOD [--subtract MOD] [--renames TSV]]")
            exit(0)
        else
            error("Unknown argument: $(arg)")
        end
        i += 1
    end
    return DemoConfig(repo, targets, subtract, renames)
end

function _build_sample_lean_fixture(root::String)::Tuple{String, String, String}
    proj = joinpath(root, "Demo")
    mkpath(proj)

    hdr = """
    set_option autoImplicit false
    set_option relaxedAutoImplicit false
    set_option maxSynthPendingDepth 3
    """

    write(joinpath(proj, "BaseCarrier.lean"), hdr * """
    namespace Demo

    structure w1042 where
      rank : Nat
      residual : Int

    def baseEnergy (x : w1042) : Int :=
      x.residual

    end Demo
    """)

    write(joinpath(proj, "ErgodicLayer.lean"), """
    import Demo.BaseCarrier
    """ * hdr * """
    namespace Demo

    def w2088 (x : w1042) : Int :=
      baseEnergy x + Int.ofNat x.rank

    theorem v4410 (x : w1042) : w2088 x >= baseEnergy x := by
      omega

    end Demo
    """)

    # Intentional Lean 4.34 / Mathlib preflight footguns (no `sorry`!)
    write(joinpath(proj, "MainTheorem.lean"), """
    import Demo.ErgodicLayer
    """ * hdr * """
    open Quotient

    namespace Demo

    @[reducible] def demoLattice : CompleteLattice Prop := inferInstance

    theorem v9001 (x : w1042) : w2088 x >= x.residual := by
      letI h : Prop := True
      exact v4410 x

    end Demo
    """)

    # Intentional decoupled 0-sorry stub (never imports BaseCarrier, trivial witness)
    write(joinpath(proj, "CoupledBridge.lean"), hdr * """
    namespace Demo

    structure FakeBridge where
      Sample := Unit
      liftMap := id

    theorem decoupled_zero_sorry : True := trivial

    end Demo
    """)

    renames_tsv = joinpath(root, "renames.tsv")
    write(renames_tsv, join([
        "orig_qual\tkind\tproposed_name\tconfidence\tmodule\tline\tstatus\tdescription",
        "Demo.w1042\tstructure\tAdelicCarrier\thigh\tDemo.BaseCarrier\t3\tconfirmed\tPrimary coupled carrier",
        "Demo.w2088\tdef\tcoupledDegree\thigh\tDemo.ErgodicLayer\t5\tconfirmed\tCoupled Arakelov degree",
        "Demo.v4410\ttheorem\tdegreeGeEnergy\thigh\tDemo.ErgodicLayer\t8\tconfirmed\tMonotonicity bound",
        "Demo.v9001\ttheorem\tmainCrossingBound\thigh\tDemo.MainTheorem\t8\tconfirmed\tTarget crossing theorem",
    ], "\n") * "\n")

    # Synthetic multi-kilobyte cascading `lake build` log
    log_io = IOBuffer()
    for k in 1:24
        println(log_io, "warning: Demo/MainTheorem.lean:$(10 + k):6: This simp argument is unused:")
        println(log_io, "  mul_comm")
        println(log_io, "Hint: Omit it from the simp argument list.")
    end
    for k in 1:18
        println(log_io, "error: Demo/MainTheorem.lean:$(40 + k):4: type mismatch")
        println(log_io, "  h")
        println(log_io, "has type")
        println(log_io, "  Int")
        println(log_io, "but is expected to have type")
        println(log_io, "  Nat")
    end
    println(log_io, "error: Demo/ErgodicLayer.lean:14:2: unsolved goals")
    println(log_io, "x : w1042")
    println(log_io, "|- w2088 x >= baseEnergy x")
    println(log_io, "BUILD_RC=1")
    println(log_io, "BUILD_SEC=42.8")
    return (root, renames_tsv, String(take!(log_io)))
end

function _banner(title::String)
    println()
    println("==================================================================")
    println(title)
    println("==================================================================")
end

function _run_external_repo(cfg::DemoConfig)
    isdir(cfg.repo) || error("Repository directory not found: $(cfg.repo)")
    _banner("Phidra Live Repo Inspection: $(cfg.repo)")
    pf = Api.lean_preflight(cfg.repo)
    println("[1/3] Api.lean_preflight -> files=$(pf.n_files) errors=$(pf.errors) warnings=$(pf.warnings) ($(round(pf.elapsed_ms; digits=1)) ms)")
    for f in @view(pf.findings[1:min(length(pf.findings), 6)])
        println("  [$(f.code) $(f.severity)] $(basename(f.file)):$(f.line) — $(f.message)")
    end

    g = Api.lean_codegraph(cfg.repo; include_bodies = false)
    println("[2/3] Api.lean_codegraph -> modules=$(length(g.modules)) decls=$(length(g.decls)) ($(round(g.parse_ms + g.graph_ms; digits=1)) ms)")

    if !isempty(cfg.targets)
        bp = Api.lean_extract_cone(
            g,
            cfg.targets;
            subtract = cfg.subtract,
            renames_tsv = cfg.renames,
            title = "Cone Blueprint",
            buckets_only = true,
        )
        println("[3/3] Api.lean_extract_cone -> diff_mods=$(bp.n_modules) loc=$(bp.upstream_lines) buckets=$(bp.n_buckets) ($(round(bp.elapsed_ms; digits=1)) ms)")
        println(bp.markdown)
    else
        println("[3/3] Tip: pass --target <ModuleName> [--subtract <DoneModule>] [--renames renames.tsv] for cone extraction.")
    end
    return nothing
end

function _run_builtin_showcase()
    mktempdir() do tmp
        repo_dir, renames_tsv, sample_log = _build_sample_lean_fixture(tmp)

        _banner("1/4  Api.lean_preflight — Catch Lean 4.34 footguns BEFORE remote build")
        pf = Api.lean_preflight(repo_dir)
        println("Scanned $(pf.n_files) files in $(round(pf.elapsed_ms; digits=2)) ms -> errors=$(pf.errors), warnings=$(pf.warnings)")
        for f in pf.findings
            println("  [$(f.code) $(f.severity)] $(basename(f.file)):$(f.line) — $(f.message)")
        end
        (pf.errors + pf.warnings) >= 2 || error("Expected built-in fixture to trigger >= 2 preflight findings")

        _banner("2/4  Api.lean_seam_audit — Catch decoupled 0-sorry stubs in milliseconds")
        sa = Api.lean_seam_audit(
            repo_dir;
            targets = ["Demo.CoupledBridge"],
            require_imports = ["Demo.BaseCarrier"],
            require_anchors = ["w1042"],
        )
        println("Audited $(sa.n_modules) modules in $(round(sa.elapsed_ms; digits=2)) ms -> ok=$(sa.ok), violations=$(length(sa.violations))")
        for v in sa.violations
            println("  [$(v.code) $(v.severity)] $(v.mod):L$(v.line) — $(v.message)")
        end
        !sa.ok || error("Expected built-in decoupled stub to fail lean_seam_audit")

        _banner("3/4  Api.digest_lean_errors — Collapse cascading `lake build` walls")
        digest = Api.digest_lean_errors(sample_log; max_bytes = 1200)
        ratio = round(ncodeunits(sample_log) / max(1, ncodeunits(digest)); digits = 1)
        println("Raw log: $(ncodeunits(sample_log)) B -> Digest: $(ncodeunits(digest)) B ($(ratio)x compression)")
        println(digest)

        _banner("4/4  Api.lean_extract_cone — Topological delta blueprint + Rosetta renames")
        bp = Api.lean_extract_cone(
            repo_dir,
            ["Demo.MainTheorem"];
            subtract = ["Demo.BaseCarrier"],
            renames_tsv = renames_tsv,
            title = "Demo.MainTheorem \\ Demo.BaseCarrier",
            max_bucket_lines = 1500,
        )
        println("Extracted $(bp.n_modules) delta modules ($(bp.upstream_lines) LOC, $(bp.n_decls) decls) in $(round(bp.elapsed_ms; digits=2)) ms:")
        println()
        println(bp.markdown)
        bp.n_modules == 2 || error("Expected exactly 2 delta modules in Demo.MainTheorem \\ Demo.BaseCarrier")
    end
    return nothing
end

function main(args::Vector{String})
    cfg = _parse_demo_args(args)
    if isempty(cfg.repo)
        _run_builtin_showcase()
    else
        _run_external_repo(cfg)
    end
    return nothing
end

if abspath(PROGRAM_FILE) == @__FILE__
    main(ARGS)
end
