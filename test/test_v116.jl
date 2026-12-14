using Test
using Palette
using Palette.Api
using JSON

@testset "Palette v1.1.6 (Workspace Mismatch Guard + Model-UX Polish)" begin
    @testset "1. Workspace path canonicalization & mismatch anti-clobber" begin
        mktempdir() do tmp
            real_ws = joinpath(tmp, "real_ws")
            other_ws = joinpath(tmp, "other_ws")
            link_ws = joinpath(tmp, "link_ws")
            state_dir = joinpath(tmp, "state")
            mkpath(real_ws)
            mkpath(other_ws)
            mkpath(state_dir)
            symlink(real_ws, link_ws)

            # Canonical path equality: trailing slashes and symlinks match
            @test Palette._same_workspace_path(real_ws, real_ws * "/")
            @test Palette._same_workspace_path(real_ws, link_ws)
            @test Palette._same_workspace_path(link_ws * "/", real_ws)
            @test !Palette._same_workspace_path(real_ws, other_ws)
            @test !Palette._same_workspace_path(nothing, real_ws)

            # revival_module_name accepts symlink alias and rejects genuine other workspace
            old_state = Palette.STATE_DIR[]
            old_ws = Palette.WORKSPACE_ROOT[]
            old_obs = deepcopy(Palette.REVIVAL_OBSERVATION[])
            try
                Palette.STATE_DIR[] = state_dir
                manifest = Dict{String, Any}(
                    "format" => Palette.REVIVAL_FORMAT,
                    "call" => 3,
                    "module" => "KernelScope_v116_test",
                    "workspace" => real_ws,
                    "definitions" => Any[],
                    "bindings" => Any[],
                    "data" => Any[],
                )
                write(joinpath(state_dir, "manifest.json"), JSON.json(manifest))
                write(joinpath(state_dir, "data-deadbeef.jls"), "placeholder")

                # Symlink alias resolves to same module name
                Palette.WORKSPACE_ROOT[] = link_ws * "/"
                @test Palette.revival_module_name() == "KernelScope_v116_test"

                # Genuine other workspace: module name is nothing, revive_state! emits
                # explicit workspace_mismatch diagnostic and retires old snapshot
                Palette.WORKSPACE_ROOT[] = other_ws
                @test Palette.revival_module_name() === nothing
                msg = Palette.revive_state!()
                @test occursin("Workspace mismatch", msg)
                @test occursin(real_ws, msg)
                @test occursin(other_ws, msg)
                @test occursin("retired-workspace-mismatch-", msg)
                @test Palette.REVIVAL_OBSERVATION[]["state"] == "workspace_mismatch"
                @test !isfile(joinpath(state_dir, "manifest.json"))
                retired = [d for d in readdir(state_dir) if startswith(d, "retired-workspace-mismatch-") && isdir(joinpath(state_dir, d))]
                @test length(retired) == 1
                @test isfile(joinpath(state_dir, retired[1], "manifest.json"))
                @test isfile(joinpath(state_dir, retired[1], "data-deadbeef.jls"))
            finally
                Palette.STATE_DIR[] = old_state
                Palette.WORKSPACE_ROOT[] = old_ws
                Palette.REVIVAL_OBSERVATION[] = old_obs
            end
        end
    end

    @testset "2. Api.xray(f, args...; ir=false)" begin
        _v116_add(x::Int, y::Int) = x + y
        _v116_opt(x::Int) = x > 0 ? x : nothing
        _v116_unstable(x) = x > 0 ? 1 : "bad"

        r_ok = Api.xray(_v116_add, 1, 2)
        @test r_ok.ret_type === Int
        @test r_ok.is_concrete === true
        @test r_ok.n_any == 0
        @test r_ok.alloc_bytes == 0
        @test r_ok.ir === nothing

        r_opt = Api.xray(_v116_opt, 3)
        @test r_opt.is_concrete === true
        @test r_opt.alloc_bytes == 0

        r_bad = Api.xray(_v116_unstable, 1; ir=true)
        @test r_bad.is_concrete === false
        @test r_bad.ir isa String && !isempty(r_bad.ir)
    end

    @testset "3. Api.compare(f_ref, f_cand, inputs)" begin
        f_ref(x::Int) = x * x + 1
        f_cand(x::Int) = x^2 + 1
        f_bug(x::Int) = x == 3 ? -1 : x * x + 1

        c_ok = Api.compare(f_ref, f_cand, [0, 1, 2, 3, -5])
        @test c_ok.bit_exact === true
        @test c_ok.n_checked == 5
        @test c_ok.first_diff === nothing
        @test c_ok.speedup_x > 0

        c_diff = Api.compare(f_ref, f_bug, [0, 1, 2, 3, 4])
        @test c_diff.bit_exact === false
        @test c_diff.n_checked == 5
        @test c_diff.first_diff !== nothing
        @test c_diff.first_diff.index == 4
        @test c_diff.first_diff.input == 3
        @test c_diff.first_diff.ref == 10
        @test c_diff.first_diff.cand == -1

        # Tuple unpacking for multi-arg functions + atol support
        g_ref(a::Float64, b::Float64) = a + b
        g_cand(a::Float64, b::Float64) = a + b + 1e-9
        c_tup = Api.compare(g_ref, g_cand, [(1.0, 2.0), (3.5, -1.5)]; atol=1e-6)
        @test c_tup.bit_exact === true
        @test c_tup.n_checked == 2

        @test_throws ArgumentError Api.compare(f_ref, f_cand, Int[])

        # Mutating functions: deepcopy isolation prevents f_ref from polluting f_cand or caller inputs
        orig = [[3, 1, 2]]
        c_mut_diff = Api.compare(sort!, identity, orig)
        @test c_mut_diff.bit_exact === false
        @test c_mut_diff.first_diff !== nothing
        @test c_mut_diff.first_diff.ref == [1, 2, 3]
        @test c_mut_diff.first_diff.cand == [3, 1, 2]
        @test orig == [[3, 1, 2]]

        c_mut_same = Api.compare(sort!, sort!, orig)
        @test c_mut_same.bit_exact === true
        @test c_mut_same.first_diff === nothing
        @test orig == [[3, 1, 2]]
    end

    @testset "4. Api.lab() pocket card includes fair-shot recipes" begin
        card = Api.lab()
        @test occursin("Api.xray(f, args...; ir=false)", card)
        @test occursin("Api.compare(f_ref, f_cand, inputs)", card)
        @test occursin("Palette.checkpoint!(:before)", card)
        @test occursin("Api.context!(:reference)", card)
        @test occursin("project_dir=", card)
    end

    @testset "5. UTF-8 multibyte safety in Pharos (NLSP-S0032 fixes)" begin
        @test Palette.Pharos._rel_from_git_status("\"src/café.jl\"", "") == "src/café.jl"
        @test Palette.Pharos._rel_from_git_status("\"sub/λ\"", "sub/") == "λ"
        @test Palette.Pharos._rel_from_git_status("\"日本語\"", "") == "日本語"
        mktempdir() do tmp
            write(joinpath(tmp, "Project.toml"), "name = \"Utf8Test\"\nuuid = \"12345678-9abc-4def-8123-456789abcdef\"\n[café]\nkey = 1\n")
            res = Palette.Pharos.oss_hygiene_scan(tmp)
            @test res isa AbstractVector
        end
    end
end
