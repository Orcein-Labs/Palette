using Test
using Palette
using JSON

@noinline _dw2_hidden_leaf(x::Float64) = x * 1.5 + 0.25
function _dw2_calls_leaf(x::Float64)
    return _dw2_hidden_leaf(x) + 1.0
end
function _dw2_simd_saxpy!(y::Vector{Float32}, x::Vector{Float32}, a::Float32)
    n = length(y)
    @boundscheck length(x) == n || throw(DimensionMismatch())
    py = pointer(y); px = pointer(x)
    GC.@preserve y x begin
        @simd ivdep for i in 1:n
            unsafe_store!(py, muladd(a, unsafe_load(px, i), unsafe_load(py, i)), i)
        end
    end
    return y
end
_dw2_heap_alloc(n::Int) = zeros(Float64, n)

@testset "Darwin Wave 2: Jobs, Scratch, Patch, LLVM Inspect & Pkg World-Age" begin

    @testset "DW2-1: Revival-proof async background jobs" begin
        sd = mktempdir()
        old_env = get(ENV, "PALETTE_USER_SCRATCH_DIR", nothing)
        ENV["PALETTE_USER_SCRATCH_DIR"] = sd
        try
            # 1a. Cmd spawn with shell metacharacters (zero shell injection) + UTF-8 chunked log read
            j1 = Api.spawn_job(`printf 'hello $(echo NOPE)\nλ-line-2\nline-3\n'`; name="echo-safe")
            @test j1.pid > 0
            @test isfile(j1.log_path)
            st1 = Api.wait_job(j1.id; timeout_s=10.0)
            @test st1.status === :done
            @test st1.running == false
            @test st1.exitcode == 0
            @test occursin("hello \$(echo NOPE)", st1.tail)
            @test occursin("λ-line-2", st1.tail)

            # Incremental UTF-8-safe chunked read (small max_bytes splits across multibyte λ!)
            chunks = String[]
            off = 0
            while true
                r = Api.read_job_log(j1.id; offset=off, max_bytes=10)
                push!(chunks, r.text)
                @test isvalid(r.text)
                off = r.next_offset
                r.eof && break
            end
            @test join(chunks) == "hello \$(echo NOPE)\nλ-line-2\nline-3\n"
            tail1 = Api.read_job_log(j1.id; tail_lines=1)
            @test tail1.text == "line-3"

            # 1b. Revival simulation: drop in-memory proc handle; poll/list still work from disk!
            lock(Palette._JOB_LOCK) do
                empty!(Palette.ACTIVE_JOB_PROCS)
            end
            st1_rev = Api.poll_job(j1.id)
            @test st1_rev.status === :done && st1_rev.exitcode == 0
            @test any(j -> j.id == j1.id, Api.list_jobs())

            # 1c. Julia snippet spawn enforces nthreads=1 & blas_threads=1 by default
            j_jl = Api.spawn_job("""
            println("NT=", Threads.nthreads(), " BLAS=", get(ENV, "OPENBLAS_NUM_THREADS", ""))
            """; name="jl-t1", project="")
            st_jl = Api.wait_job(j_jl.id; timeout_s=20.0)
            @test st_jl.status === :done
            @test occursin("NT=1 BLAS=1", st_jl.tail)

            # 1d. Non-zero exit code -> :failed
            j_fail = Api.spawn_job(`/bin/sh -c 'echo boom; exit 7'`; name="fail-7")
            st_fail = Api.wait_job(j_fail.id; timeout_s=10.0)
            @test st_fail.status === :failed
            @test st_fail.exitcode == 7

            # 1e. kill_job terminates detached process group promptly
            j_slow = Api.spawn_job(`/bin/sh -c 'sleep 30 & wait'`; name="slow-kill")
            sleep(0.1)
            t0 = time()
            st_k = Api.kill_job(j_slow.id; grace_s=0.5)
            @test (time() - t0) < 5.0
            @test st_k.status === :killed
            @test st_k.running == false

            # 1f. Path-traversal job_id rejected
            @test_throws ArgumentError Api.poll_job("../escape")
            @test_throws ArgumentError Api.spawn_job("1+1"; nthreads=0)
        finally
            if old_env === nothing
                delete!(ENV, "PALETTE_USER_SCRATCH_DIR")
            else
                ENV["PALETTE_USER_SCRATCH_DIR"] = old_env
            end
            rm(sd; recursive=true, force=true)
        end
    end

    @testset "DW2-2: Scratch lifecycle & reset_kernel_state!(keep_state_dir=true)" begin
        sd = mktempdir()
        old_env = get(ENV, "PALETTE_USER_SCRATCH_DIR", nothing)
        ENV["PALETTE_USER_SCRATCH_DIR"] = sd
        try
            f_tmp = joinpath(Api.scratch_dir(), "scratch_artifact.txt")
            write(f_tmp, "temporary-data-12345")
            j_done = Api.spawn_job(`true`; name="done-job")
            Api.wait_job(j_done.id; timeout_s=5.0)
            j_run = Api.spawn_job(`/bin/sh -c 'sleep 15'`; name="active-job")
            sleep(0.05)

            try
                dry = Api.clear_scratch!(; dry_run=true)
                @test dry.removed_files == 1
                @test isfile(f_tmp)

                cl1 = Api.clear_scratch!()
                @test cl1.removed_files == 1
                @test !isfile(f_tmp)
                @test isdir(Api.jobs_dir(; create=false))

                # include_jobs=true removes finished job files but PROTECTS running job!
                cl2 = Api.clear_scratch!(; include_jobs=true)
                @test cl2.kept_active_jobs >= 1
                @test cl2.removed_files >= 1
                @test Api.poll_job(j_run.id).running == true
            finally
                Api.kill_job(j_run.id; grace_s=0.3)
            end
        finally
            if old_env === nothing
                delete!(ENV, "PALETTE_USER_SCRATCH_DIR")
            else
                ENV["PALETTE_USER_SCRATCH_DIR"] = old_env
            end
            rm(sd; recursive=true, force=true)
        end

        # reset_kernel_state!(; process=true, keep_state_dir=true) preserves STATE_DIR on disk
        keep_sd = mktempdir()
        marker = joinpath(keep_sd, "manifest.json")
        write(marker, "{}\n")
        old_sd = Palette.STATE_DIR[]
        try
            Palette.STATE_DIR[] = keep_sd
            Palette.reset_kernel_state!(; process=true, keep_state_dir=true)
            @test isfile(marker)
            @test Palette.STATE_DIR[] == keep_sd
        finally
            Palette.STATE_DIR[] = old_sd
            rm(keep_sd; recursive=true, force=true)
        end
    end

    @testset "DW2-3: Atomic patch_file with syntax guard & Pharos refresh" begin
        repo = mktempdir()
        old_ws = Palette.WORKSPACE_ROOT[]
        try
            fp = joinpath(repo, "mod.jl")
            orig = "alpha(x) = x + 1\nbeta(x) = alpha(x) + 1\n"
            write(fp, orig)
            g = Api.codegraph!(repo)
            @test length(Api.definitions(:alpha; graph=g)) == 1

            # dry_run does not modify disk
            dr = Api.patch_file(fp, "alpha(x) = x + 1", "gamma(x) = x + 2"; dry_run=true, graph=g)
            @test dr.ok && !dr.applied && dr.changed && occursin("-alpha", dr.diff_preview)
            @test read(fp, String) == orig

            # Ambiguous target fails closed unless allow_multiple=true
            @test_throws ArgumentError Api.patch_file(fp, "+ 1", "+ 2"; graph=g)
            # Invalid Julia syntax fails closed BEFORE touching disk
            @test_throws ArgumentError Api.patch_file(fp, "alpha(x) = x + 1", "alpha(x = ; end"; graph=g)
            @test read(fp, String) == orig

            # Valid atomic patch refreshes Pharos graph automatically
            ap = Api.patch_file(fp, "alpha(x) = x + 1", "gamma(x) = x + 2"; graph=g)
            @test ap.ok && ap.applied && ap.replacements == 1
            @test "mod.jl" in ap.reparsed_paths
            @test length(Api.definitions(:gamma; graph=g)) == 1
            @test isempty(Api.definitions(:alpha; graph=g))
        finally
            Api.codegraph!(nothing)
            Palette.WORKSPACE_ROOT[] = old_ws
            rm(repo; recursive=true, force=true)
        end
    end

    @testset "DW2-4: inspect_ir(..., llvm=true) zero-dep LLVM IR certifier" begin
        r_plain = Api.inspect_ir(_dw2_simd_saxpy!, Tuple{Vector{Float32}, Vector{Float32}, Float32})
        @test !haskey(r_plain, :llvm)

        r_simd = Api.inspect_ir(_dw2_simd_saxpy!, Tuple{Vector{Float32}, Vector{Float32}, Float32}; llvm=true)
        @test haskey(r_simd, :llvm)
        @test r_simd.llvm.has_fp_simd == true
        @test r_simd.llvm.has_gc_alloc == false
        @test r_simd.llvm.has_generic_dispatch == false
        @test r_simd.llvm.has_vector_memcheck == false
        @test isempty(r_simd.llvm.unverified_callees)
        @test occursin("fp_simd=true", r_simd.summary)

        r_alloc = Api.inspect_ir(_dw2_heap_alloc, Tuple{Int}; llvm=true)
        @test r_alloc.llvm.has_gc_alloc == true

        r_leaf = Api.inspect_ir(_dw2_calls_leaf, Tuple{Float64}; llvm=true)
        @test !isempty(r_leaf.llvm.unverified_callees)
    end

    @testset "DW2-5: Pkg load + revival under --depwarn=error & Help/Telemetry" begin
        @test occursin("spawn_job", Api.help(:jobs))
        @test occursin("patch_file", Api.help(:tools))

        # Stdlib sync exclusions cover Pkg & standard modules
        @test :Pkg in Palette._MAIN_SYNC_EXCLUDED_NAMES
        @test :UUIDs in Palette._MAIN_SYNC_EXCLUDED_NAMES

        # Full session_loop.jl + using Pkg + revival under --depwarn=error -> ZERO Main.UUIDs warnings!
        repo_root = dirname(@__DIR__)
        loop_script = joinpath(repo_root, "runtime", "scripts", "session_loop.jl")
        sd = mktempdir()
        try
            julia_bin = joinpath(Sys.BINDIR, Base.julia_exename())
            cmd = addenv(`$julia_bin --startup-file=no --threads=1 --depwarn=error --project=$repo_root $loop_script`,
                         "PALETTE_STATE_DIR" => sd, "OPENBLAS_NUM_THREADS" => "1")
            reqs1 = JSON.json(Dict("request_id" => "1", "kind" => "EXECUTE",
                "code" => "using Pkg; p = Pkg.project().path; x_dw2 = 42; Threads.nthreads()")) * "\n"
            out1 = IOBuffer(); err1 = IOBuffer()
            p1 = open(pipeline(cmd; stdout=out1, stderr=err1), "w")
            write(p1, reqs1); close(p1); wait(p1)
            @test success(p1)
            s_out1 = String(take!(out1)); s_err1 = String(take!(err1))
            @test !occursin("Detected access to binding", s_out1 * s_err1)
            @test !occursin("Main.UUIDs", s_out1 * s_err1)
            lines1 = filter(!isempty, split(s_out1, '\n'))
            @test JSON.parse(lines1[2])["data"] == 1

            # Revive in a second process under --depwarn=error
            reqs2 = JSON.json(Dict("request_id" => "2", "kind" => "EXECUTE", "code" => "x_dw2 + 1")) * "\n"
            out2 = IOBuffer(); err2 = IOBuffer()
            p2 = open(pipeline(cmd; stdout=out2, stderr=err2), "w")
            write(p2, reqs2); close(p2); wait(p2)
            @test success(p2)
            s_out2 = String(take!(out2)); s_err2 = String(take!(err2))
            @test !occursin("Detected access to binding", s_out2 * s_err2)
            lines2 = filter(!isempty, split(s_out2, '\n'))
            @test JSON.parse(lines2[2])["data"] == 43
        finally
            rm(sd; recursive=true, force=true)
        end
    end
end
