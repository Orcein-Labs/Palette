using Test
using Palette

@testset "Palette v1.1.7 — Correctness, Pharos C/CUDA, Pure strip_ansi & Co-Compiler Reflex" begin

    @testset "NLSP-S0032 UTF-8 _lab_clean_method_sig" begin
        f_α(x::Int) = x + 1
        f_λ_Δ(x::Float64) = x * 2.0
        m1 = first(methods(f_α))
        m2 = first(methods(f_λ_Δ))
        s1 = Palette._lab_clean_method_sig(m1, :f_α)
        s2 = Palette._lab_clean_method_sig(m2, :f_λ_Δ)
        @test occursin("f_α", s1)
        @test !occursin(" @ ", s1)
        @test occursin("f_λ_Δ", s2)
        @test !occursin(" @ ", s2)
    end

    @testset "FdWriter byte I/O & Precompilation-style redirection" begin
        mktemp() do path, io
            raw_fd = fd(io)
            c_fd = raw_fd isa RawFD ? Base.cconvert(Cint, raw_fd) : Cint(raw_fd)
            w = Palette.FdWriter(c_fd, io)
            @test write(w, 0x41) == 1
            @test write(w, 'α') == 2
            @test write(w, "hello\n") == 6
            @test write(w, UInt8[0x42, 0x43]) == 2
            @test bytesavailable(w) == 0
            @test eof(w) === true
            @test_throws EOFError read(w, UInt8)
            ctx = IOContext(w, :color => true)
            print(ctx, "precompile-ok\n")
            write(ctx, UInt8(0x21))
            # Verify redirect_stdout with FdWriter works cleanly for byte I/O
            redirect_stdout(w) do
                write(stdout, UInt8(0x2e))
                print(IOContext(stdout, :color => true), "redir")
            end
            flush(io)
            content = read(path, String)
            @test occursin("Aαhello\nBCprecompile-ok\n!.redir", content)
        end
    end

    @testset "Api.xray gc_preserve_begin & cold_throw_any" begin
        # 1. GC.@preserve + unsafe_load must NOT trigger false n_any=1
        function _v117_preserve_load(a::Vector{Float64})::Float64
            return GC.@preserve a unsafe_load(pointer(a))
        end
        xr_pres = Palette.Api.xray(_v117_preserve_load, Float64[3.5, 4.5])
        @test xr_pres.is_concrete === true
        @test xr_pres.n_any == 0
        @test xr_pres.alloc_bytes == 0
        @test xr_pres.ret_type === Float64

        # 2. Cold noreturn throw path with Any-typed formatting must not poison n_any
        const_msg_box = Ref{Any}("negative input")
        function _v117_cold_throw(x::Int)::Int
            if x < 0
                throw(ArgumentError(string(const_msg_box[])))
            end
            return x + 1
        end
        xr_cold = Palette.Api.xray(_v117_cold_throw, 5)
        @test xr_cold.is_concrete === true
        @test xr_cold.n_any == 0
        @test xr_cold.cold_throw_any >= 1
        @test xr_cold.alloc_bytes == 0
        @test hasproperty(Palette.warntype_summary(_v117_cold_throw, (Int,)), :cold_throw_any)

        # 3. Genuine type instability must STILL be flagged (no false negatives)
        _v117_unstable(b::Bool) = b ? 1 : "str"
        xr_bad = Palette.Api.xray(_v117_unstable, true)
        @test xr_bad.is_concrete === false

        # 4. Must-fix: throw inside an active try/catch on a hot loop is NOT cold!
        function _v117_try_hot_loop(d::Dict{Symbol, Any}, k::Symbol)
            s = 0
            for _ in 1:3
                try
                    throw(d[k] * 2)
                catch
                    s += 1
                end
            end
            return s
        end
        xr_try = Palette.Api.xray(_v117_try_hot_loop, Dict{Symbol, Any}(:a => 1), :a)
        @test xr_try.is_concrete === false
        @test xr_try.n_any > 0
        @test xr_try.cold_throw_any == 0

        # 5. Must-fix: non-returning worker loops (while true ...) are HOT, never cold-throw!
        # Check with warntype_summary ONLY (do NOT execute infinite loop).
        function _v117_hot_forever(ch::Channel{Any}, d::Dict{Symbol, Any})
            while true
                put!(ch, d[:a] + 1)
            end
        end
        ws_forever = Palette.warntype_summary(_v117_hot_forever, (Channel{Any}, Dict{Symbol, Any}))
        @test ws_forever.is_concretely_typed === false
        @test ws_forever.any_or_boxed_exprs > 0
        @test ws_forever.cold_throw_any == 0

        function _v117_hot_until_error(ch::Channel{Any}, d::Dict{Symbol, Any})
            while true
                v = d[:a] + 1
                v isa Int || error("stop")
                put!(ch, v)
            end
        end
        ws_until = Palette.warntype_summary(_v117_hot_until_error, (Channel{Any}, Dict{Symbol, Any}))
        @test ws_until.is_concretely_typed === false
        @test ws_until.any_or_boxed_exprs > 0
    end

    @testset "Pharos .c / .h / .cu indexing" begin
        dir = mktempdir()
        try
            write(joinpath(dir, "math_ops.h"), """
                #ifndef MATH_OPS_H
                #define MATH_OPS_H
                #include <stdint.h>
                #define MAX_BATCH 128

                typedef struct Vec3 {
                    float x;
                    float y;
                    float z;
                } Vec3;

                enum OpMode { OP_ADD, OP_MUL };

                static inline float vec3_dot(const Vec3 *a, const Vec3 *b) {
                    return a->x * b->x + a->y * b->y + a->z * b->z;
                }
                #endif
            """)
            write(joinpath(dir, "kernel.cu"), """
                #include <cuda_runtime.h>
                #include "math_ops.h"

                /* block comment: void fake_fn() {} */
                // line comment: #define FAKE_MACRO 1
                __global__ void saxpy_kernel(int n, float a, const float *x, float *y) {
                    int i = blockIdx.x * blockDim.x + threadIdx.x;
                    if (i < n) {
                        y[i] = a * x[i] + y[i];
                    }
                }
            """)
            write(joinpath(dir, "driver.c"), """
                #include "math_ops.h"
                int proto_only(int x);
                unsigned long long ull_fn(int a) { return (unsigned long long)a; }
                long long ll_fn(int a) { return (long long)a; }
                extern "C" int ext_c_fn(int a) { return a; }
                int
                split_line_fn(int a)
                {
                    return a + 1;
                }
                typedef struct {
                    int a;
                    int b;
                } AnonTypedefStruct;
                int run_driver(Vec3 v) {
                    return (int)(v.x + v.y);
                }
            """)
            write(joinpath(dir, "extra.cuh"), """
                template <typename T> __global__ void tmpl_kern(T *x) { x[0] = 0; }
                __global__ void __launch_bounds__(256) lb_kern(float *x) { x[0] = 1.0f; }
            """)
            write(joinpath(dir, "extra.hpp"), """
                struct HppBox { int v; };
            """)

            g = Palette.Pharos.codegraph(dir)
            @test haskey(g.files, "math_ops.h")
            @test haskey(g.files, "kernel.cu")
            @test haskey(g.files, "driver.c")
            @test haskey(g.files, "extra.cuh")
            @test haskey(g.files, "extra.hpp")
            @test g.files["kernel.cu"].language === :c
            @test g.files["extra.cuh"].language === :c
            @test g.files["extra.hpp"].language === :c
            @test g.files["kernel.cu"].approximate === true

            @test any(pair -> pair[2].name == "saxpy_kernel" && pair[2].kind === :fn, Palette.Pharos.definitions(g, "saxpy_kernel"))
            @test any(pair -> pair[2].name == "vec3_dot" && pair[2].kind === :fn, Palette.Pharos.definitions(g, "vec3_dot"))
            @test any(pair -> pair[2].name == "run_driver" && pair[2].kind === :fn, Palette.Pharos.definitions(g, "run_driver"))
            @test any(pair -> pair[2].name == "ull_fn" && pair[2].kind === :fn, Palette.Pharos.definitions(g, "ull_fn"))
            @test any(pair -> pair[2].name == "ll_fn" && pair[2].kind === :fn, Palette.Pharos.definitions(g, "ll_fn"))
            @test any(pair -> pair[2].name == "ext_c_fn" && pair[2].kind === :fn, Palette.Pharos.definitions(g, "ext_c_fn"))
            @test any(pair -> pair[2].name == "split_line_fn" && pair[2].kind === :fn, Palette.Pharos.definitions(g, "split_line_fn"))
            @test any(pair -> pair[2].name == "tmpl_kern" && pair[2].kind === :fn, Palette.Pharos.definitions(g, "tmpl_kern"))
            @test any(pair -> pair[2].name == "lb_kern" && pair[2].kind === :fn, Palette.Pharos.definitions(g, "lb_kern"))
            @test any(pair -> pair[2].name == "AnonTypedefStruct" && pair[2].kind === :struct, Palette.Pharos.definitions(g, "AnonTypedefStruct"))
            @test any(pair -> pair[2].name == "HppBox" && pair[2].kind === :struct, Palette.Pharos.definitions(g, "HppBox"))
            @test any(pair -> pair[2].name == "Vec3" && pair[2].kind === :struct, Palette.Pharos.definitions(g, "Vec3"))
            @test any(pair -> pair[2].name == "OpMode" && pair[2].kind === :enum, Palette.Pharos.definitions(g, "OpMode"))
            @test any(pair -> pair[2].name == "MAX_BATCH" && pair[2].kind === :macro, Palette.Pharos.definitions(g, "MAX_BATCH"))
            # Comments, prototypes, and __launch_bounds__ must not leak fake definitions
            @test isempty(Palette.Pharos.definitions(g, "fake_fn"))
            @test isempty(Palette.Pharos.definitions(g, "FAKE_MACRO"))
            @test isempty(Palette.Pharos.definitions(g, "proto_only"))
            @test isempty(Palette.Pharos.definitions(g, "__launch_bounds__"))

            # Imports & arrow/dot field refs
            @test "cuda_runtime.h" in g.files["kernel.cu"].imports
            @test "math_ops.h" in g.files["kernel.cu"].imports
            @test any(r -> r.name == "x" && r.target == "a", g.files["math_ops.h"].references)
            @test any(r -> r.name == "x" && r.target == "v", g.files["driver.c"].references)

            # Extension filtering & single-file indexing
            cu_defs = Palette.Pharos.grep_defs(g, "saxpy"; exts=["cuda"])
            @test length(cu_defs) == 1 && cu_defs[1].file == "kernel.cu"
            g_single = Palette.Pharos.codegraph(joinpath(dir, "kernel.cu"))
            @test haskey(g_single.files, "kernel.cu")
        finally
            rm(dir; recursive=true, force=true)
        end
    end

    @testset "Pure-Julia digest.strip_ansi parity & 0-alloc fast path" begin
        ref_strip(s) = replace(s, Palette.ANSI_ESCAPE => "")
        samples = [
            "",
            "plain ascii text",
            "café λ 日本語 🚀",
            "\e[31merror\e[0m: bad",
            "\e[1;32mPASS\e[0m \e[?25lhidden\e[?25h",
            "prefix \e[38;5;196mred\e[m suffix",
            "\e",
            "\e[",
            "\e[31",
            "\e[31;1",
            "\e[31!not-csi",
            "\e]0;window title\aok",
            "\e[0m\e[1m\e[31m\e[0m",
            "café \e[31mλ\e[0m 日本語",
        ]
        for s in samples
            @test Palette.strip_ansi(s) == ref_strip(s)
        end

        # Deterministic fuzz parity across 300 mixed strings
        tokens = ["a", "z", "0", "9", ";", "?", "[", "]", "\e", "\e[", "m", "K", "H", "!", "é", "λ", "\n"]
        rng = UInt64(0x9e3779b97f4a7c15)
        for _ in 1:300
            io = IOBuffer()
            rng = xor(rng, rng << 13); rng = xor(rng, rng >> 7); rng = xor(rng, rng << 17)
            len = Int(rng % 25)
            for _ in 1:len
                rng = xor(rng, rng << 13); rng = xor(rng, rng >> 7); rng = xor(rng, rng << 17)
                print(io, tokens[Int(rng % length(tokens)) + 1])
            end
            s = String(take!(io))
            @test Palette.strip_ansi(s) == ref_strip(s)
        end

        # Clean String fast path allocates 0 bytes
        clean_s = "Compiling dep-1 v0.1.0 (registry) — no ANSI codes here"
        Palette.strip_ansi(clean_s) # warmup
        @test (@allocated Palette.strip_ansi(clean_s)) == 0
    end

    @testset "Co-Compiler Reflex (Api.lint & patch_file [nlsp] footer) & format_impact" begin
        # format_impact S0022 cleanup check on both minimal and full NamedTuples
        min_res = (symbol="foo", definitions=Any[], direct_callers=Any[], transitive_callers=Any[], affected_files=String[])
        @test occursin("Impact: foo", Palette.Pharos.format_impact(min_res))

        # Api.lint graceful hint when NeuralLSP is not loaded
        old_binder = Palette._NEURALLSP_BINDER[]
        old_file = Palette._NEURALLSP_LINT_FILE[]
        old_proj = Palette._NEURALLSP_LINT_PROJECT[]
        old_hook = Palette._NEURALLSP_LINT_HOOK_SUMMARY[]
        dir = mktempdir()
        f = joinpath(dir, "sample.jl")
        write(f, "foo(x) = x + 1\n")
        try
            # Empty/whitespace path must throw ArgumentError even when NeuralLSP is unloaded
            @test_throws ArgumentError Palette.Api.lint("")
            @test_throws ArgumentError Palette.Api.lint("   ")

            # Bare `:lint` must NOT be in KERNEL_BINDINGS — user sessions own `:lint`
            @test !(:lint in Palette.KERNEL_BINDINGS)
            m_val = Module(:V117UserLintVal)
            Core.eval(m_val, :(lint = 3))
            @test Palette.session_binding(m_val, :lint) === true
            @test Base.invokelatest(getglobal, m_val, :lint) == 3
            m_fn = Module(:V117UserLintFn)
            # Simulate PaletteNeuralLSPExt binding into a fresh session module: `:lint` is NOT bound
            Palette._bind_const_if_undef!(m_fn, :lint_file, Palette.lint_file)
            @test !isdefined(m_fn, :lint)
            Core.eval(m_fn, :(function lint(x::Symbol); return :user_lint; end))
            @test Palette.session_binding(m_fn, :lint) === true
            @test Base.invokelatest(Base.invokelatest(getglobal, m_fn, :lint), :ok) === :user_lint
            @test !hasmethod(Palette.lint, Tuple{Symbol})

            Palette._NEURALLSP_BINDER[] = nothing
            withenv("PALETTE_NEURALLSP_PATH" => "off") do
                @test Palette.Api.lint(f) == Palette._NEURALLSP_MISSING_MSG
            end

            # Mock loaded NeuralLSP extension
            seen_calls = Tuple{Symbol, String}[]
            Palette._NEURALLSP_BINDER[] = (mod -> nothing)
            Palette._NEURALLSP_LINT_FILE[] = (p -> (push!(seen_calls, (:file, p)); (ok=true, path=p)))
            Palette._NEURALLSP_LINT_PROJECT[] = (p -> (push!(seen_calls, (:project, p)); (ok=true, root=p)))
            r_file = Palette.Api.lint(f)
            r_dir = Palette.Api.lint(dir)
            @test r_file.ok === true && seen_calls[1][1] === :file
            @test r_dir.ok === true && seen_calls[2][1] === :project
            @test_throws ArgumentError Palette.Api.lint(joinpath(dir, "does_not_exist.jl"))

            # patch_file [nlsp] 1-line footer on clean edit & warning edit
            Palette._NEURALLSP_LINT_HOOK_SUMMARY[] = (paths; target="") -> (
                ok = true, error_count = 0, warning_count = 0, hint_count = 0,
                files = String[String(p) for p in paths], diagnostics = NamedTuple[], terminal = "",
            )
            p_clean = Palette.patch_file(f, "x + 1", "x + 2"; refresh_graph=false)
            @test startswith(p_clean.nlsp_summary, "[nlsp] sample.jl: 0e/0w")

            Palette._NEURALLSP_LINT_HOOK_SUMMARY[] = (paths; target="") -> (
                ok = false, error_count = 0, warning_count = 1, hint_count = 0,
                files = String[String(p) for p in paths],
                diagnostics = [(code="NLSP-S0032", severity=:warning, file=f, line=1, col=1, fn="foo", message="utf8", suggested_fix="")],
                terminal = "sample.jl:1:1 warning NLSP-S0032",
            )
            p_warn = Palette.patch_file(f, "x + 2", "x + 3"; refresh_graph=false)
            @test occursin("[nlsp] sample.jl: 0e/1w — first: NLSP-S0032 L1", p_warn.nlsp_summary)
        finally
            Palette._NEURALLSP_BINDER[] = old_binder
            Palette._NEURALLSP_LINT_FILE[] = old_file
            Palette._NEURALLSP_LINT_PROJECT[] = old_proj
            Palette._NEURALLSP_LINT_HOOK_SUMMARY[] = old_hook
            rm(dir; recursive=true, force=true)
        end
    end

end
