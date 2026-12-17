using Test
using Palette
const _V120_Api = Palette.Api
const _V120_Pharos = Palette.Pharos

@testset "Palette v1.2.0 Core Capabilities (Polyglot Native Workbench)" begin
    @testset "1. Verified Cross-Version Revival (export_state / revive_verified)" begin
        src_mod = Module(:_V120RevivalSrc)
        @eval src_mod begin
            struct Point2D
                x::Float64
                y::Float64
            end
            n = 42
            pi_f = 3.14159
            nan_f = NaN
            inf_f = -Inf
            label = "palette-v120"
            sym = :ok
            rat = 7 // 3
            cplx = 2.0 + 3.0im
            mat = Float64[1.0 2.0; 3.0 4.0]
            tbl = Dict{String, Int}("a" => 1, "b" => 2)
            nt = (alpha = 1, beta = "two")
            pt = Point2D(1.5, -2.5)
        end

        mktempdir() do d
            state_path = joinpath(d, "state.json")
            exp_res = _V120_Api.export_state(state_path; mod = src_mod)
            @test exp_res.ok
            @test exp_res.schema == "palette.state.v1"
            @test isfile(state_path)
            @test :n in exp_res.exported && :mat in exp_res.exported && :pt in exp_res.exported

            dst_mod = Module(:_V120RevivalDst)
            @eval dst_mod struct Point2D; x::Float64; y::Float64; end
            rev_res = _V120_Api.revive_verified(state_path; mod = dst_mod)
            @test rev_res.ok
            @test isempty(rev_res.failed)
            @test isempty(rev_res.digest_mismatch)
            _gf(m, s) = Base.invokelatest(getfield, m, s)
            @test _gf(dst_mod, :n) === 42
            @test _gf(dst_mod, :pi_f) === 3.14159
            @test isnan(_gf(dst_mod, :nan_f))
            @test _gf(dst_mod, :inf_f) === -Inf
            @test _gf(dst_mod, :label) == "palette-v120"
            @test _gf(dst_mod, :sym) === :ok
            @test _gf(dst_mod, :rat) == 7 // 3
            @test _gf(dst_mod, :cplx) == 2.0 + 3.0im
            @test _gf(dst_mod, :mat) == Float64[1.0 2.0; 3.0 4.0]
            @test _gf(dst_mod, :tbl) == Dict{String, Int}("a" => 1, "b" => 2)
            @test _gf(dst_mod, :nt) == (alpha = 1, beta = "two")
            @test _gf(dst_mod, :pt).x === 1.5 && _gf(dst_mod, :pt).y === -2.5

            # Tamper detection: mutating a binding payload MUST trigger digest_mismatch!
            tampered = deepcopy(exp_res.bundle)
            for b in tampered["bindings"]
                if b["name"] == "n"
                    b["payload"]["value"] = 999999
                end
            end
            tamper_mod = Module(:_V120RevivalTamper)
            @eval tamper_mod struct Point2D; x::Float64; y::Float64; end
            t_res = _V120_Api.revive_verified(tampered; mod = tamper_mod)
            @test !t_res.ok
            @test :n in t_res.digest_mismatch
            @test !Base.invokelatest(isdefined, tamper_mod, :n)

            # Missing struct definition in target module reports cleanly in `failed`
            no_struct_mod = Module(:_V120RevivalNoStruct)
            ns_res = _V120_Api.revive_verified(state_path; mod = no_struct_mod)
            @test !ns_res.ok
            @test any(p -> first(p) === :pt, ns_res.failed)
            @test _gf(no_struct_mod, :n) === 42
        end
    end

    @testset "2. Polyglot Co-Compiler Footers on patch_file & Api.lab(:ffi)" begin
        # Api.lab(:ffi) pocket recipe
        ffi_card = _V120_Api.lab(:ffi)
        @test occursin("@ccall", ffi_card)
        @test occursin("Api.compare", ffi_card)

        mktempdir() do d
            # C file: valid edit -> [cc] ok; syntax error -> [cc] fail
            c_path = joinpath(d, "sample.c")
            write(c_path, "int add(int a, int b) { return a + b; }\n")
            r_c_ok = _V120_Api.patch_file(c_path, "a + b", "a + b + 1"; refresh_graph = false)
            @test r_c_ok.ok && r_c_ok.applied
            if Sys.which("cc") !== nothing
                @test r_c_ok.polyglot !== nothing && r_c_ok.polyglot.tool === :cc && r_c_ok.polyglot.ok
                @test startswith(r_c_ok.polyglot_summary, "[cc]")
                r_c_bad = _V120_Api.patch_file(c_path, "return a + b + 1;", "return a + ;"; refresh_graph = false)
                @test r_c_bad.polyglot !== nothing && !r_c_bad.polyglot.ok
            end

            # Rust file: valid edit -> [rustc] ok (if rustc on PATH)
            rs_path = joinpath(d, "lib_sample.rs")
            write(rs_path, "pub fn mul(a: i32, b: i32) -> i32 { a * b }\n")
            r_rs = _V120_Api.patch_file(rs_path, "a * b", "a * b + 0"; refresh_graph = false)
            @test r_rs.ok && r_rs.applied
            if Sys.which("rustc") !== nothing
                @test r_rs.polyglot !== nothing && r_rs.polyglot.tool === :rustc && r_rs.polyglot.ok
                @test startswith(r_rs.polyglot_summary, "[rustc]")
            end

            # Python file: valid edit -> [ruff] or [py] ok (if ruff or python3 on PATH)
            py_path = joinpath(d, "sample.py")
            write(py_path, "def sq(x):\n    return x * x\n")
            r_py = _V120_Api.patch_file(py_path, "x * x", "x * x + 1"; refresh_graph = false)
            @test r_py.ok && r_py.applied
            if Sys.which("ruff") !== nothing || Sys.which("python3") !== nothing
                @test r_py.polyglot !== nothing && r_py.polyglot.ok
            end

            # .jl fast path must NOT invoke polyglot checker
            jl_path = joinpath(d, "sample.jl")
            write(jl_path, "f(x) = x + 1\n")
            r_jl = _V120_Api.patch_file(jl_path, "x + 1", "x + 2"; refresh_graph = false)
            @test r_jl.ok && r_jl.polyglot === nothing
        end
    end

    @testset "3. Coordinator & Dogfooding Primitives" begin
        # 3a. sandbox_env: ephemeral temp Pkg env without mutating target repo
        mktempdir() do d
            pkg_dir = joinpath(d, "MiniPkg")
            mkpath(joinpath(pkg_dir, "src"))
            pt_path = joinpath(pkg_dir, "Project.toml")
            pt_orig = """
            name = "MiniPkg"
            uuid = "11111111-2222-4333-8444-555555555555"
            version = "0.1.0"
            """
            write(pt_path, pt_orig)
            write(joinpath(pkg_dir, "src", "MiniPkg.jl"), "module MiniPkg\nexport triple\ntriple(x) = 3x\nend\n")

            sb = _V120_Api.sandbox_env(pkg_dir; code = "using MiniPkg; println(triple(14))")
            @test sb.ok
            @test strip(sb.stdout) == "42"
            @test read(pt_path, String) == pt_orig
            @test !isfile(joinpath(pkg_dir, "Manifest.toml"))
        end

        # 3b. Pharos.diff_api: added/removed exports, defs, struct fields, caller deltas
        mktempdir() do d
            dir_a = joinpath(d, "a")
            dir_b = joinpath(d, "b")
            mkpath(dir_a); mkpath(dir_b)
            write(joinpath(dir_a, "mod.jl"), """
            module M
            export foo, old_api, Box
            struct Box
                x::Int
                old_f::Float64
            end
            foo(b::Box) = old_api(b.x)
            old_api(x) = x + 1
            end
            """)
            write(joinpath(dir_b, "mod.jl"), """
            module M
            export foo, new_api, Box
            struct Box
                x::Int
                new_f::String
            end
            foo(b::Box) = new_api(b.x)
            new_api(x) = x + 2
            end
            """)
            da = _V120_Pharos.diff_api(dir_a, dir_b)
            @test da.added_exports == ["new_api"]
            @test da.removed_exports == ["old_api"]
            @test "new_api" in da.added_defs
            @test "old_api" in da.removed_defs
            @test haskey(da.changed_structs, "Box")
            @test da.changed_structs["Box"].added_fields == ["new_f"]
            @test da.changed_structs["Box"].removed_fields == ["old_f"]
            @test haskey(da.caller_deltas, "old_api")
            @test da.caller_deltas["old_api"].before >= 1 && da.caller_deltas["old_api"].after == 0
        end

        # 3c. Api.preflight: catches MethodError on SubArray views in <1ms + checks concreteness
        _strict_vec_sum(v::Vector{Float64}) = sum(v)
        pf_ok = _V120_Api.preflight(_strict_vec_sum, Tuple{Vector{Float64}})
        @test pf_ok.ok && pf_ok.has_method && pf_ok.is_concrete && pf_ok.return_type === Float64
        sub_t = typeof(@view(Float64[1.0, 2.0][1:1]))
        pf_miss = _V120_Api.preflight(_strict_vec_sum, Tuple{sub_t})
        @test !pf_miss.ok && !pf_miss.has_method

        # 3d. Api.sys_pulse + Api.mem_guard
        pulse = _V120_Api.sys_pulse(; query_gpu = false)
        @test pulse.rss_mib > 0.0
        @test pulse.julia_version == string(VERSION)
        mg_ok = _V120_Api.mem_guard(; max_rss_gib = 64.0, require_zero_swap = false)
        @test mg_ok.ok && isempty(mg_ok.violations)
        mg_fail = _V120_Api.mem_guard(; max_rss_gib = 0.0001)
        @test !mg_fail.ok && !isempty(mg_fail.violations)

        # 3e. Api.gate_receipt
        mktempdir() do d
            f = joinpath(d, "artifact.txt")
            write(f, "hello-v120")
            rec = _V120_Api.gate_receipt(; tests = (pass = 10, fail = 0), lint = (0, 0, 0), paths = [f], root = dirname(@__DIR__))
            @test rec.julia_version == string(VERSION)
            @test rec.tests == (pass = 10, fail = 0)
            @test rec.lint == (0, 0, 0)
            @test haskey(rec.file_sha256, f) && length(rec.file_sha256[f]) == 64
            @test rec.rss_mib > 0.0
        end

        # 3f. Api.lint(paths::Vector{String}) returns uniform NamedTuple shape (incl. :note)
        mktempdir() do d
            f = joinpath(d, "clean.jl")
            write(f, "add1(x::Int) = x + 1\n")
            lres = _V120_Api.lint(String[f])
            @test hasproperty(lres, :errors) && hasproperty(lres, :warnings) &&
                  hasproperty(lres, :hints) && hasproperty(lres, :items) && hasproperty(lres, :note)
        end
    end

    @testset "4. Hardening & Gate Regression Suite (F1-F9, SF1/SF2/Nit2)" begin
        # F1: Process-group timeout kills grandchildren & bounds pipe drain (< 2.5s for 1s cap)
        if Sys.isunix() && Sys.which("bash") !== nothing
            r_gc1 = Palette._run_bounded_check(`bash -c "sleep 8 & sleep 30"`; timeout_s = 1.0)
            @test r_gc1.timed_out && !r_gc1.ok && r_gc1.elapsed_ms < 2500.0

            r_gc2 = Palette._run_bounded_check(`bash -c "sleep 8 & echo hi"`; timeout_s = 1.0)
            @test r_gc2.timed_out && !r_gc2.ok && r_gc2.elapsed_ms < 2500.0
        end

        # F2: Editing .rs in a crate with build.rs MUST NOT run build.rs or create target/
        mktempdir() do d
            mkpath(joinpath(d, "src"))
            marker = joinpath(d, "build_ran.marker")
            write(joinpath(d, "Cargo.toml"), "[package]\nname = \"probe\"\nversion = \"0.1.0\"\nedition = \"2021\"\n")
            write(joinpath(d, "build.rs"), "fn main() { std::fs::write(\"$(replace(marker, "\\" => "\\\\"))\", \"pwn\").unwrap(); }\n")
            rs_f = joinpath(d, "src", "lib.rs")
            write(rs_f, "pub fn f(x: i32) -> i32 { x + 1 }\n")
            r_rs = _V120_Api.patch_file(rs_f, "x + 1", "x + 2"; refresh_graph = false)
            @test r_rs.ok
            @test !isfile(marker)
            @test !isdir(joinpath(d, "target"))
            if Sys.which("rustc") !== nothing
                @test r_rs.polyglot.tool === :rustc && r_rs.polyglot.ok
            end
        end

        # F3: .py check MUST NOT write __pycache__/ next to user file
        mktempdir() do d
            py_f = joinpath(d, "nocache.py")
            write(py_f, "def g(x):\n    return x + 1\n")
            r_py = _V120_Api.patch_file(py_f, "x + 1", "x + 2"; refresh_graph = false)
            @test r_py.ok
            @test !isdir(joinpath(d, "__pycache__"))
        end

        # F4 + SF1 + F5 + F6: JSON file corruption round-trip, BigFloat precision, Base.Cmd smuggling blocked
        bf_mod = Module(:_V120HardeningSrc)
        @eval bf_mod begin
            bf = setprecision(BigFloat, 256) do
                BigFloat(1) / BigFloat(3)
            end
            k = 123
        end
        mktempdir() do d
            sp = joinpath(d, "bf_state.json")
            exp_r = _V120_Api.export_state(sp; mod = bf_mod)
            @test exp_r.ok

            # Exact BigFloat precision & value round-trip through JSON file
            dst_bf = Module(:_V120HardeningDst)
            rev_r = _V120_Api.revive_verified(sp; mod = dst_bf)
            @test rev_r.ok
            bf_out = Base.invokelatest(getfield, dst_bf, :bf)
            @test bf_out isa BigFloat
            @test precision(bf_out) == 256
            @test bf_out == Base.invokelatest(getfield, bf_mod, :bf)

            # File-level corruption round-trip detected as digest_mismatch
            corrupt_path = joinpath(d, "corrupt_state.json")
            write(corrupt_path, replace(read(sp, String), "123" => "456"))
            dst_cor = Module(:_V120HardeningCorrupt)
            cor_r = _V120_Api.revive_verified(corrupt_path; mod = dst_cor)
            @test !cor_r.ok && (:k in cor_r.digest_mismatch)
            @test !Base.invokelatest(isdefined, dst_cor, :k)

            # F6: Base.Cmd struct smuggling MUST fail closed
            cmd_payload = Dict{String, Any}(
                "kind" => "struct",
                "type_name" => "Cmd",
                "fields" => Any["exec"],
                "values" => Any[Dict{String, Any}("kind" => "array", "eltype" => "String", "shape" => Any[1], "values" => Any[Dict{String, Any}("kind" => "scalar", "type" => "String", "value" => "echo")])],
            )
            smuggle_bundle = Dict{String, Any}(
                "schema" => "palette.state.v1",
                "julia_version" => string(VERSION),
                "bindings" => Any[Dict{String, Any}(
                    "name" => "evil",
                    "digest" => Palette._binding_digest("evil", cmd_payload),
                    "payload" => cmd_payload,
                )],
            )
            dst_smug = Module(:_V120HardeningSmuggle)
            smug_r = _V120_Api.revive_verified(smuggle_bundle; mod = dst_smug)
            @test !smug_r.ok
            @test any(p -> first(p) === :evil, smug_r.failed)
            @test !Base.invokelatest(isdefined, dst_smug, :evil)
        end

        # F7: preflight on Union{} always-throwing function returns ok=false with note
        _always_throws(x::Int) = error("boom $x")
        pf_throw = _V120_Api.preflight(_always_throws, Tuple{Int})
        @test !pf_throw.ok && pf_throw.return_type === Union{} && occursin("never returns", pf_throw.note)

        # F8: gate_receipt on non-git dir reports git_dirty === nothing (unknown, never false!)
        mktempdir() do d
            rec_ng = _V120_Api.gate_receipt(; root = d)
            @test rec_ng.git_head == "" && rec_ng.git_dirty === nothing
        end

        # SF2 + Nit2 + prev_proj === nothing restore in sandbox_env
        mktempdir() do d
            pkg_dir = joinpath(d, "Quote\"Pkg")
            mkpath(joinpath(pkg_dir, "src"))
            write(joinpath(pkg_dir, "Project.toml"), "name = \"QuotePkg\"\nuuid = \"22222222-3333-4444-8555-666666666666\"\nversion = \"0.1.0\"\n")
            write(joinpath(pkg_dir, "src", "QuotePkg.jl"), "module QuotePkg\nexport val\nval() = 7\nend\n")

            sb_q = _V120_Api.sandbox_env(pkg_dir; code = "using QuotePkg; println(val())", offline = true)
            @test sb_q.ok && strip(sb_q.stdout) == "7"

            # Verify Base.ACTIVE_PROJECT[] === nothing is restored cleanly after fn=...
            saved_proj = Base.ACTIVE_PROJECT[]
            try
                Base.ACTIVE_PROJECT[] = nothing
                sb_fn = _V120_Api.sandbox_env(pkg_dir; fn = _ -> 99, offline = true)
                @test sb_fn.ok && sb_fn.value == 99
                @test Base.ACTIVE_PROJECT[] === nothing
            finally
                Base.ACTIVE_PROJECT[] = saved_proj
            end
        end
    end
end
