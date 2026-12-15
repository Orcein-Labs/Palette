#!/usr/bin/env julia
# Opt-in sharded test runner for Palette.jl.
# Usage: julia --project=. scripts/run_sharded_tests.jl [N_SHARDS] [--expect-total=N]
# Prewarms Palette once, spawns N isolated shards (OPENBLAS_NUM_THREADS=1,
# JULIA_NUM_THREADS=1, PALETTE_FAST_PRECOMPILE=0 by default so full @compile_workload
# pkgimages stay warm and never poison sub-second cold-start assertions), parses deterministic
# Test.get_test_counts trailers, asserts disjoint union == canonical list, and
# verifies fail-closed zero-failure / exact expected-pass-total invariants.

const REPO_ROOT = dirname(@__DIR__)

function parse_canonical_wave_files(runtests_path::String)::Vector{String}
    src = read(runtests_path, String)
    m = match(r"const\s+WAVE_TEST_FILES\s*=\s*\((.*?)\)"s, src)
    m === nothing && error("Could not locate WAVE_TEST_FILES in $(runtests_path)")
    return String[String(mm.captures[1]) for mm in eachmatch(r"\"([^\"]+\.jl)\"", m.captures[1])]
end

function verify_shard_partition(files::Vector{String}, nshards::Int)
    slices = [String[] for _ in 1:nshards]
    for (idx, f) in enumerate(files)
        push!(slices[mod1(idx, nshards)], f)
    end
    seen = Set{String}()
    for s in slices, f in s
        f in seen && error("Duplicate file $(f) across shard slices")
        push!(seen, f)
    end
    length(seen) == length(files) || error("Shard union size mismatch")
    return slices
end

function parse_shard_counts(log_text::String, expected_shard::Int)
    pat = r"^__SHARD_COUNTS__\s+shard=(\d+)\s+pass=(\d+)\s+fail=(\d+)\s+err=(\d+)\s+broken=(\d+)\s*$"m
    hits = collect(eachmatch(pat, log_text))
    length(hits) == 1 || error("Shard $(expected_shard): expected exactly 1 __SHARD_COUNTS__ trailer, found $(length(hits))")
    m = hits[1]
    s_idx = parse(Int, m.captures[1])
    s_idx == expected_shard || error("Shard $(expected_shard): mismatched trailer shard=$(s_idx)")
    return (
        pass = parse(Int, m.captures[2]),
        fail = parse(Int, m.captures[3]),
        err = parse(Int, m.captures[4]),
        broken = parse(Int, m.captures[5]),
    )
end

function _parse_cli_args(args::Vector{String})
    nshards::Union{Nothing, Int} = nothing
    expect_total::Union{Nothing, Int} = haskey(ENV, "PALETTE_EXPECT_PASS_TOTAL") ?
        parse(Int, ENV["PALETTE_EXPECT_PASS_TOTAL"]) : nothing
    for a in args
        if startswith(a, "--expect-total=")
            expect_total = parse(Int, split(a, '='; limit=2)[2])
        elseif !startswith(a, "-") && nshards === nothing
            nshards = parse(Int, a)
        else
            error("Unknown argument: $(a)")
        end
    end
    eff_shards = nshards === nothing ? parse(Int, get(ENV, "SHARDS", "4")) : nshards
    eff_shards >= 1 || error("N_SHARDS must be >= 1, got $(eff_shards)")
    expect_total === nothing || expect_total >= 1 || error("expect_total must be >= 1, got $(expect_total)")
    return eff_shards, expect_total
end

function _base_shard_env()
    env = copy(ENV)
    delete!(env, "JULIA_PROJECT")
    env["OPENBLAS_NUM_THREADS"] = "1"
    env["JULIA_NUM_THREADS"] = "1"
    env["PALETTE_FAST_PRECOMPILE"] = get(ENV, "PALETTE_FAST_PRECOMPILE", "0")
    return env
end

function main()
    nshards, expect_total = _parse_cli_args(ARGS)

    runtests_path = joinpath(REPO_ROOT, "test", "runtests.jl")
    wave_files = parse_canonical_wave_files(runtests_path)
    slices = verify_shard_partition(wave_files, nshards)

    println("Palette Sharded Test Runner: $(nshards) shards over $(length(wave_files)) wave files + inline core")
    for k in 1:nshards
        println("  Shard $(k)/$(nshards): ", k == 1 ? "[inline core] + " : "", join(slices[k], ", "))
    end

    # Single prewarm before spawning N shards so workers never race precompiling Palette.
    prewarm_cmd = Cmd(`$(Base.julia_cmd()) --startup-file=no -t1 --project=$REPO_ROOT -e "using Palette"`;
                      env=_base_shard_env(), dir=REPO_ROOT)
    run(prewarm_cmd)

    logs = Vector{String}(undef, nshards)
    rcs = Vector{Int}(undef, nshards)
    t0 = time()

    @sync for k in 1:nshards
        @async begin
            env = _base_shard_env()
            env["PALETTE_TEST_SHARDS"] = string(nshards)
            env["PALETTE_TEST_SHARD_INDEX"] = string(k)
            code = """
            using Test
            err_caught = nothing
            ts = try
                @testset "Palette Shard $(k)/$(nshards)" begin
                    include($(repr(runtests_path)))
                end
            catch e
                err_caught = e
                nothing
            end
            if ts isa Test.AbstractTestSet
                c = Test.get_test_counts(ts)
                println("__SHARD_COUNTS__ shard=", $(k),
                        " pass=", c.passes + c.cumulative_passes,
                        " fail=", c.fails + c.cumulative_fails,
                        " err=", c.errors + c.cumulative_errors,
                        " broken=", c.broken + c.cumulative_broken)
            elseif err_caught isa Test.TestSetException
                println("__SHARD_COUNTS__ shard=", $(k),
                        " pass=", err_caught.pass,
                        " fail=", err_caught.fail,
                        " err=", err_caught.error,
                        " broken=", err_caught.broken)
            end
            if err_caught !== nothing
                showerror(stderr, err_caught, catch_backtrace())
                println(stderr)
                rethrow(err_caught)
            end
            """
            cmd = detach(Cmd(`$(Base.julia_cmd()) --startup-file=no -t1 --project=$REPO_ROOT -e $code`; env=env, dir=joinpath(REPO_ROOT, "test")))
            buf = IOBuffer()
            proc = run(pipeline(ignorestatus(cmd); stdout=buf, stderr=buf))
            logs[k] = String(take!(buf))
            rcs[k] = proc.exitcode
        end
    end

    elapsed = round(time() - t0; digits=2)
    total_pass = 0
    total_fail = 0
    total_err = 0
    total_broken = 0

    missing_trailers = Int[]
    for k in 1:nshards
        if rcs[k] != 0
            println("\n=== Shard $(k)/$(nshards) FAILED (rc=$(rcs[k])) ===")
            println(logs[k])
        end
        counts = try
            parse_shard_counts(logs[k], k)
        catch e
            push!(missing_trailers, k)
            println("=== Shard $(k)/$(nshards) (rc=$(rcs[k]), trailer_error=$(sprint(showerror, e))) ===")
            if rcs[k] == 0
                # Child exited 0 without trailer; still show tail for diagnosis.
                lines_k = split(logs[k], '\n')
                for ln in lines_k[max(1, end - 25):end]
                    println("  ", ln)
                end
            end
            nothing
        end
        if counts !== nothing
            total_pass += counts.pass
            total_fail += counts.fail
            total_err += counts.err
            total_broken += counts.broken
            println("=== Shard $(k)/$(nshards) (rc=$(rcs[k]), pass=$(counts.pass), fail=$(counts.fail), err=$(counts.err), broken=$(counts.broken)) ===")
        end
    end

    println("\n=== SHARD SUMMARY: shards=$(nshards) wave_files=$(length(wave_files)) pass=$(total_pass) fail=$(total_fail) err=$(total_err) broken=$(total_broken) wall=$(elapsed)s ===")
    isempty(missing_trailers) || error("Missing __SHARD_COUNTS__ trailer on shards=$(missing_trailers)")
    all(==(0), rcs) || error("One or more shards failed: rcs=$(rcs)")
    total_pass > 0 || error("Zero total passes reported across all shards")
    (total_fail == 0 && total_err == 0) || error("Detected fail=$(total_fail) err=$(total_err)")
    if expect_total !== nothing && total_pass != expect_total
        error("Pass total mismatch: expected $(expect_total), got $(total_pass)")
    end
end

if abspath(PROGRAM_FILE) == @__FILE__
    main()
end
