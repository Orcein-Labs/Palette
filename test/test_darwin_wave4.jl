using Test
using Palette

const _DW4_GLOB_REF = Ref(2.5)
mutable struct _DW4EscBox
    x::Int
end

_dw4_pure_scalar(x::Float64) = muladd(x, 2.0, 1.0)
_dw4_pure_vec(v::Vector{Float64}) = @inbounds v[1] + 1.0
_dw4_void_invoke_vec(v::Vector{Float64}) = (length(v) == -1 && println("ok"); @inbounds v[1] + 1.0)
_dw4_mut_vec!(v::Vector{Float64}) = (@inbounds v[1] = 2.0; v[1])
_dw4_glob_read(v::Vector{Float64}) = @inbounds v[1] + _DW4_GLOB_REF[]
_dw4_sloppy_any(d::Dict{String, Any}) = d["k"] + 1
_dw4_alloc_vec(n::Int) = zeros(Float64, n)
_dw4_alloc_box(n::Int) = _DW4EscBox(n)
_dw4_type_arg(::Type{T}, x::T) where {T} = x + one(T)
@noinline _dw4_cold_bad(n::Int) = zeros(Float64, n)
_dw4_cold_branch(flag::Bool, n::Int) = flag ? length(_dw4_cold_bad(n)) : 0
@noinline _dw4_clean_leaf(x::Float64) = x + 1.0
_dw4_clean_caller(x::Float64) = _dw4_clean_leaf(x)

@testset "Darwin Wave 4: Compiler DX, Certifier, pkg_test & Pharos Ergonomics" begin

    @testset "DW4-1: Api.inspect_ircode structured IR & live Any filtering" begin
        r_clean = Api.inspect_ircode(_dw4_pure_vec, Tuple{Vector{Float64}})
        r_tup = Api.inspect_ircode(_dw4_pure_vec, (Vector{Float64},))
        @test r_clean == r_tup
        @test r_clean.return_type === Float64
        @test r_clean.is_concrete_return === true
        @test isempty(r_clean.any_ssa_indices)
        @test isempty(r_clean.dynamic_call_sites)
        @test isempty(r_clean.alloc_sites)
        @test r_clean.n_stmts >= 1

        # Dead void :invoke (println) & non-value control nodes must not create false Any positives
        r_void = Api.inspect_ircode(_dw4_void_invoke_vec, (Vector{Float64},))
        @test r_void.is_concrete_return === true
        @test isempty(r_void.any_ssa_indices)

        # Live Any SSAs and dynamic call sites are detected
        r_bad = Api.inspect_ircode(_dw4_sloppy_any, (Dict{String, Any},))
        @test r_bad.return_type === Any
        @test r_bad.is_concrete_return === false
        @test !isempty(r_bad.any_ssa_indices)
        @test !isempty(r_bad.dynamic_call_sites)

        # Heap allocations caught across memorynew, escaping :new, and non-inlined :invoke callees
        @test !isempty(Api.inspect_ircode(_dw4_alloc_vec, (Int,)).alloc_sites)
        @test !isempty(Api.inspect_ircode(_dw4_alloc_box, (Int,)).alloc_sites)
        @test any(occursin("_dw4_cold_bad", s) for s in Api.inspect_ircode(_dw4_cold_branch, (Bool, Int)).alloc_sites)
        @test isempty(Api.inspect_ircode(_dw4_clean_caller, (Float64,)).alloc_sites)
    end

    @testset "DW4-2: Api.inspect_effects purity, mutation & global Ref read" begin
        e_scalar = Api.inspect_effects(_dw4_pure_scalar, (Float64,))
        @test e_scalar.consistent === true
        @test e_scalar.effect_free === true
        @test e_scalar.nothrow === true
        @test e_scalar.terminates === true
        @test e_scalar.inaccessiblememonly === true
        @test e_scalar.is_pure_read_only === true
        @test startswith(e_scalar.raw, "(")

        e_vec = Api.inspect_effects(_dw4_pure_vec, Tuple{Vector{Float64}})
        @test e_vec.effect_free === true
        @test e_vec.argmem_only === true
        @test e_vec.is_pure_read_only === true

        e_glob = Api.inspect_effects(_dw4_glob_read, (Vector{Float64},))
        @test e_glob.inaccessiblememonly === false
        @test e_glob.is_pure_read_only === false

        e_mut = Api.inspect_effects(_dw4_mut_vec!, (Vector{Float64},))
        @test e_mut.effect_free === false
        @test e_mut.is_pure_read_only === false
    end

    @testset "DW4-3: Api.alloc_breakdown & Api.certify_kernel gates" begin
        v = Float64[3.0, 4.0]
        ab_ok = Api.alloc_breakdown(_dw4_pure_vec, v; warmup=1)
        @test ab_ok.allocated_bytes === Int64(0)
        @test ab_ok.is_zero_alloc === true
        @test ab_ok.wall_ns isa UInt64
        @test ab_ok.return_type == "Float64"
        @test ab_ok.value === 4.0

        ab_alloc = Api.alloc_breakdown(_dw4_alloc_vec, 16; warmup=1)
        @test ab_alloc.allocated_bytes > Int64(0)
        @test ab_alloc.is_zero_alloc === false
        @test ab_alloc.return_type == "Vector{Float64}"
        @test_throws ArgumentError Api.alloc_breakdown(_dw4_pure_vec, v; warmup=-1)

        c_ok = Api.certify_kernel(_dw4_pure_vec, (Vector{Float64},), v)
        @test c_ok.ok === true
        @test isempty(c_ok.violations)
        @test c_ok.allocated_bytes == 0
        @test c_ok.ir_summary.is_concrete_return === true
        @test c_ok.effects_summary.is_pure_read_only === true

        # Mutation fails allow_mut=false and passes allow_mut=true
        c_mut_fail = Api.certify_kernel(_dw4_mut_vec!, (Vector{Float64},), copy(v))
        @test c_mut_fail.ok === false
        @test any(occursin("effect_free", s) for s in c_mut_fail.violations)
        @test Api.certify_kernel(_dw4_mut_vec!, (Vector{Float64},), copy(v); allow_mut=true).ok === true

        # Global Ref read fails allow_mut=false
        @test Api.certify_kernel(_dw4_glob_read, (Vector{Float64},), v).ok === false

        # Heap alloc fails allow_alloc=false and passes allow_alloc=true
        c_alloc_fail = Api.certify_kernel(_dw4_alloc_vec, (Int,), 8; allow_mut=true)
        @test c_alloc_fail.ok === false
        @test !isempty(c_alloc_fail.violations)
        @test Api.certify_kernel(_dw4_alloc_vec, (Int,), 8; allow_alloc=true, allow_mut=true).ok === true

        # Dynamic Any fails allow_any=false
        d_any = Dict{String, Any}("k" => 5)
        @test Api.certify_kernel(_dw4_sloppy_any, (Dict{String, Any},), d_any; allow_mut=true).ok === false
        @test Api.certify_kernel(_dw4_sloppy_any, (Dict{String, Any},), d_any; allow_any=true, allow_mut=true).ok === true

        # Type{T} argument dispatch avoids DataType false-positive allocations
        ab_type = Api.alloc_breakdown(_dw4_type_arg, Float64, 2.0; warmup=1)
        @test ab_type.allocated_bytes === Int64(0)
        @test ab_type.is_zero_alloc === true
        @test ab_type.value === 3.0
        @test Api.certify_kernel(_dw4_type_arg, (Type{Float64}, Float64), Float64, 2.0).ok === true

        # Non-inlined cold-branch allocation fails static certifier while clean @noinline callee passes
        c_cold = Api.certify_kernel(_dw4_cold_branch, (Bool, Int), false, 10; allow_mut=true)
        @test c_cold.ok === false
        @test any(occursin("_dw4_cold_bad", s) for s in c_cold.violations)
        @test Api.certify_kernel(_dw4_clean_caller, (Float64,), 3.0).ok === true

        @test_throws ArgumentError Api.certify_kernel(_dw4_pure_vec, (Vector{Float64},))
    end

    @testset "DW4-4: sandbox_eval check_bounds & isolated Api.pkg_test" begin
        @test_throws ArgumentError Api.sandbox_eval("1"; check_bounds=:invalid, project="")
        @test_throws ArgumentError Api.sandbox_eval("1"; max_threads=0, project="")

        r_yes = Api.sandbox_eval("println(Base.JLOptions().check_bounds, \",\", Threads.nthreads())";
                                 check_bounds=:yes, max_threads=1, project="")
        @test r_yes.ok && strip(r_yes.stdout) == "1,1"

        r_no = Api.sandbox_eval("println(Base.JLOptions().check_bounds, \",\", Threads.nthreads())";
                                check_bounds=:no, max_threads=1, project="")
        @test r_no.ok && strip(r_no.stdout) == "2,1"

        pkg_root = mktempdir()
        try
            @test_throws ArgumentError Api.pkg_test(joinpath(pkg_root, "missing"))
            @test_throws ArgumentError Api.pkg_test(pkg_root)  # missing Project.toml

            mkpath(joinpath(pkg_root, "src"))
            mkpath(joinpath(pkg_root, "test"))
            write(joinpath(pkg_root, "Project.toml"), """
            name = "DW4MiniPkg"
            uuid = "9d8a5a1b-82b1-4b22-a4a0-1b2c3d4e5f01"
            version = "0.1.0"

            [deps]
            Test = "8dfed614-e22c-5e08-85e1-65c5234f0b40"
            """)
            write(joinpath(pkg_root, "src", "DW4MiniPkg.jl"), "module DW4MiniPkg\nadd1(x) = x + 1\nend\n")
            write(joinpath(pkg_root, "test", "runtests.jl"), "using Test, DW4MiniPkg\n@test DW4MiniPkg.add1(4) == 5\n")

            res_pass = Api.pkg_test(pkg_root; offline=true, max_threads=1, timeout_s=120)
            @test res_pass.passed === true
            @test res_pass.exitcode === 0
            @test res_pass.elapsed_s > 0.0
            @test res_pass.swaps >= 0
            @test occursin("DW4MiniPkg", res_pass.summary_tail) || occursin("Pass", res_pass.summary_tail)

            # Negative control: failing test must report passed=false cleanly
            write(joinpath(pkg_root, "test", "runtests.jl"), "using Test, DW4MiniPkg\n@test DW4MiniPkg.add1(4) == 999\n")
            res_fail = Api.pkg_test(pkg_root; offline=true, max_threads=1, timeout_s=120)
            @test res_fail.passed === false
            @test res_fail.exitcode != 0

            # Timeout kill does not hang
            write(joinpath(pkg_root, "test", "runtests.jl"), "sleep(30)\n")
            res_to = Api.pkg_test(pkg_root; offline=true, max_threads=1, timeout_s=1.5)
            @test res_to.passed === false
            @test res_to.exitcode == 124
        finally
            rm(pkg_root; recursive=true, force=true)
        end
    end

    @testset "DW4-5: Pharos use_codegraph! & external repo graph ergonomics" begin
        Palette.reset_kernel_state()
        ws = mktempdir()
        ext = mktempdir()
        old_ws = Palette.WORKSPACE_ROOT[]
        try
            write(joinpath(ws, "ws.jl"), "ws_only_sym(x) = x\n")
            write(joinpath(ext, "ext.jl"), "ext_target(x) = x + 10\next_caller(x) = ext_target(x)\n")
            Palette.WORKSPACE_ROOT[] = ws
            Palette.codegraph!(nothing)

            g_ext = Palette.codegraph(ext)
            @test length(Api.definitions("ext_target"; graph=g_ext)) == 1
            @test length(Api.callers("ext_target"; graph=g_ext)) == 1
            @test Api.references("ext_target", g_ext) == Api.references(g_ext, "ext_target")
            @test Api.grep_defs("ext_target", g_ext) == Api.grep_defs(g_ext, "ext_target")

            # Parameterless queries before binding resolve against WORKSPACE_ROOT[], then switch cleanly on use_codegraph!
            @test isempty(Api.definitions("ext_target"))
            @test Api.use_codegraph!(g_ext) === g_ext
            @test length(Api.definitions("ext_target")) == 1
            @test length(Api.callers("ext_target")) == 1
            @test Api.use_codegraph!(nothing) === nothing
            @test length(Api.definitions("ws_only_sym")) == 1

            @test occursin("inspect_ircode", Api.help(:tools))
            @test occursin("certify_kernel", Api.help(:tools))
            @test occursin("pkg_test", Api.help(:jobs))
            @test occursin("use_codegraph!", Api.help(:pharos))
        finally
            Palette.use_codegraph!(nothing)
            Palette.WORKSPACE_ROOT[] = old_ws
            Palette.reset_kernel_state()
            rm(ws; recursive=true, force=true)
            rm(ext; recursive=true, force=true)
        end
    end

end
