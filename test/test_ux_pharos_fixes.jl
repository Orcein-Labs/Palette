using Test
using Palette
using Serialization

@testset "Palette UX & Pharos Fixes" begin
    @testset "Elided large string continuation hint" begin
        short_s = "short text"
        @test Palette.text_display(short_s) == repr(short_s)
        @test !occursin("elided", Palette.text_display(short_s))

        # Short string containing literal marker text should not trigger the elision hint
        tricky = "hello \\\" ⋯ 10 bytes ⋯ \\\" world"
        @test !occursin("ans[1:thisind", Palette.text_display(tricky))

        long_s = "The Warden\n" * repeat("a", 30_540) * "ning seam."
        disp = Palette.text_display(long_s)
        @test occursin("bytes ⋯", disp)
        @test occursin("# [elided ", disp)
        @test occursin("of $(ncodeunits(long_s)) total", disp)
        @test occursin("println(ans[1:thisind(ans, min(end, 8000))])", disp)
        @test occursin("readlines(path)", disp)

        # Oversized string (> MAX_DATA_JSON_BYTES) goes through text_display in bounded_data too
        huge_s = "Head\n" * repeat("b", Palette.MAX_DATA_JSON_BYTES + 1000) * "\nTail"
        bdata = Palette.bounded_data(huge_s)
        @test bdata isa AbstractString
        @test occursin("# [elided ", bdata)
        @test occursin("of $(ncodeunits(huge_s)) total", bdata)

        # UTF-8 multi-byte boundary safety when following the suggested slice expression
        utf8_s = repeat("λ", 10_000)
        @test utf8_s[1:thisind(utf8_s, min(end, 8000))] isa SubString{String} ||
              utf8_s[1:thisind(utf8_s, min(end, 8000))] isa String

        # Non-string values (e.g. NamedTuple) do not get the string-only ans[...] hint
        nt_disp = Palette.text_display((body=long_s,))
        @test !occursin("println(ans[1:thisind", nt_disp)
    end

    @testset "bash / sh\"...\" quoting with spaces and parentheses" begin
        Palette.reset_kernel_state()
        dir = mktempdir()
        old_ws = Palette.WORKSPACE_ROOT[]
        try
            Palette.WORKSPACE_ROOT[] = dir
            fname = "The Warden (40k short-story)"
            fpath = joinpath(dir, fname)
            write(fpath, "Line one of story\nLine two (parenthetical)\n")

            # Quoted path with spaces and parens via execute(ExecuteCode(...))
            r_sq = Palette.execute(Palette.ExecuteCode("bash(\"cat '$(fpath)'\")"))
            @test r_sq.result.success
            @test r_sq.result.data.exitcode == 0
            @test r_sq.result.data.stdout == "Line one of story\nLine two (parenthetical)\n"

            r_dq = Palette.execute(Palette.ExecuteCode("bash(\"cat \\\"$(fpath)\\\"\")"))
            @test r_dq.result.success
            @test r_dq.result.data.exitcode == 0
            @test r_dq.result.data.stdout == "Line one of story\nLine two (parenthetical)\n"

            r_sh = Palette.execute(Palette.ExecuteCode("sh\"cat '$(fpath)'\""))
            @test r_sh.result.success
            @test r_sh.result.data.exitcode == 0
            @test r_sh.result.data.stdout == "Line one of story\nLine two (parenthetical)\n"

            # Missing path retains closing parenthesis in stderr
            missing_path = joinpath(dir, "Missing Story (40k short-story)")
            r_miss = Palette.execute(Palette.ExecuteCode("bash(\"cat '$(missing_path)'\")"))
            @test r_miss.result.success
            @test r_miss.result.data.exitcode != 0
            @test occursin("(40k short-story)", r_miss.result.data.stderr)

            # Api.bash & Api.sh_quote
            quoted = Api.sh_quote(fpath)
            r_api = Palette.execute(Palette.ExecuteCode("Palette.bash(\"cat \" * Palette.sh_quote($(repr(fpath))))"))
            @test r_api.result.success
            @test r_api.result.data.stdout == "Line one of story\nLine two (parenthetical)\n"
            @test occursin("(40k short-story)", quoted)

            # Works under traced context rewrite too
            (r_traced, _, _), _ = Palette.execute_turn("bash(\"cat '$(fpath)'\")", 10.0;
                context=Dict{String, Any}("name" => "traced", "source" => "call", "budget" => nothing))
            @test r_traced.result.success
            @test r_traced.result.data.stdout == "Line one of story\nLine two (parenthetical)\n"

            # note_files_named! tracks quoted paths with spaces and parens
            empty!(Palette.USED_FILES)
            Palette.note_files_named!("bash(\"cat '$(fname)'\")", 99)
            @test haskey(Palette.USED_FILES, abspath(dir, fname))
        finally
            empty!(Palette.USED_FILES)
            Palette.WORKSPACE_ROOT[] = old_ws
            Palette.reset_kernel_state()
            rm(dir; recursive=true, force=true)
        end
    end

    @testset "Pharos definitions/callers overloads, locate, refresh!(), and cache retention" begin
        Palette.reset_kernel_state()
        repo = mktempdir()
        other = mktempdir()
        old_ws = Palette.WORKSPACE_ROOT[]
        old_pwd = pwd()
        try
            mkpath(joinpath(repo, "src", "sub"))
            write(joinpath(repo, "src", "sub", "worker.jl"), """
            function helper_alpha(x)
                return x + 1
            end

            function entry_beta(x)
                return helper_alpha(x) * 2
            end
            """)
            write(joinpath(repo, "src", "other.jl"), """
            helper_alpha(s::AbstractString) = length(s)
            """)
            write(joinpath(other, "extra.jl"), "other_fn() = 1\n")

            Palette.WORKSPACE_ROOT[] = repo
            Palette.codegraph!(nothing)
            g = Api.codegraph(repo)

            # Both keyword graph= and positional (g, sym) / (sym, g) work for String and Symbol
            for q in ("helper_alpha", :helper_alpha)
                d_kw = Api.definitions(q; graph=g)
                d_pos = Api.definitions(g, q)
                d_swap = Api.definitions(q, g)
                d_root_g = Api.definitions(q; root=g)
                d_root_s = Api.definitions(q; root=repo)
                @test length(d_kw) == 2
                @test d_kw == d_pos == d_swap == d_root_g == d_root_s

                c_kw = Api.callers(q; graph=g)
                c_pos = Api.callers(g, q)
                c_swap = Api.callers(q, g)
                c_root_g = Api.callers(q; root=g)
                c_root_s = Api.callers(q; root=repo)
                @test length(c_kw) == 1
                @test c_kw == c_pos == c_swap == c_root_g == c_root_s
                @test c_kw[1][2].caller == "entry_beta"
            end

            # Pharos.locate & Api.locate return abs_path:line resolved against g.root even from different cwd
            cd(other)
            expected_locs = [
                normpath(joinpath(Pharos._normroot(repo), "src/other.jl")) * ":1",
                normpath(joinpath(Pharos._normroot(repo), "src/sub/worker.jl")) * ":1",
            ]
            @test Pharos.locate(g, :helper_alpha) == expected_locs
            @test Pharos.locate(g, "helper_alpha") == expected_locs
            @test Api.locate(g, :helper_alpha) == expected_locs
            @test Api.locate(:helper_alpha; graph=g) == expected_locs
            @test Api.locate(:helper_alpha, g) == expected_locs
            @test Api.locate("entry_beta"; root=repo) == [normpath(joinpath(Pharos._normroot(repo), "src/sub/worker.jl")) * ":5"]
            @test all(loc -> isabspath(first(rsplit(loc, ':'; limit=2))), Pharos.locate(g, :helper_alpha))

            # Zero-arg Pharos.refresh!() refreshes the active/last CodeGraph
            write(joinpath(repo, "src", "sub", "worker.jl"), """
            function helper_alpha(x)
                return x + 1
            end

            function entry_beta(x)
                return helper_alpha(x) * 2
            end

            newly_added_gamma() = helper_alpha(3)
            """)
            g_ref = Pharos.refresh!()
            @test g_ref === g
            @test length(Api.definitions(:newly_added_gamma)) == 1
            @test length(Api.callers(:helper_alpha)) == 2

            # Zero-arg Pharos.refresh!() refreshes the last codegraph(other) even when WORKSPACE_ROOT[] != other
            g_other = Api.codegraph(other)
            write(joinpath(other, "extra.jl"), "other_fn() = 1\nother_fn2() = 2\n")
            g_other_ref = Pharos.refresh!()
            @test g_other_ref === g_other
            @test length(Api.definitions(g_other, :other_fn2)) == 1

            # Cache overflow keeps last-root / active graph
            Palette.codegraph!(repo)
            extras = [mktempdir() for _ in 1:5]
            try
                for (i, d) in enumerate(extras)
                    write(joinpath(d, "f$i.jl"), "fn_$i() = $i\n")
                    Api.definitions("fn_$i"; root=d)
                end
                @test haskey(Palette.CODE_GRAPHS, Pharos._normroot(repo))
                @test length(Api.definitions(:newly_added_gamma)) == 1
            finally
                foreach(d -> rm(d; recursive=true, force=true), extras)
            end
        finally
            cd(old_pwd)
            Palette.codegraph!(nothing)
            Palette.WORKSPACE_ROOT[] = old_ws
            rm(repo; recursive=true, force=true)
            rm(other; recursive=true, force=true)
        end
    end

    @testset "Palette.sh_timeout bounded subprocess termination" begin
        fast = Palette.sh_timeout("echo ok-fast", 5.0)
        @test fast isa Palette.ShellResult
        @test success(fast)
        @test fast.exitcode == 0
        @test strip(fast.stdout) == "ok-fast"

        api_fast = Api.sh_timeout("printf 'hi'", 5)
        @test api_fast.exitcode == 0 && api_fast.stdout == "hi"

        # Runaway child process is terminated cleanly without crashing kernel
        t0 = time()
        slow = Palette.sh_timeout("echo started; sleep 30", 0.25)
        elapsed = time() - t0
        @test !success(slow)
        @test slow.exitcode == 124
        @test elapsed < 5.0
        @test occursin("started", slow.stdout)
        @test occursin("sh_timeout", slow.stderr)

        # Kernel remains healthy after sh_timeout
        r = Palette.execute(Palette.ExecuteCode("1 + 41"))
        @test r.result.success && r.result.data == 42

        @test_throws ArgumentError Palette.sh_timeout("echo no", 0)
        @test_throws ArgumentError Palette.sh_timeout("echo no", -1.5)
        @test_throws ArgumentError Palette.sh_timeout("echo no", NaN)
    end

    @testset "No Main.UUIDs world-age warning on session_loop, codegraph, and revival" begin
        Palette.reset_kernel_state()
        sd = mktempdir()
        old_sd = Palette.STATE_DIR[]
        old_ws = Palette.WORKSPACE_ROOT[]
        try
            # 1. sync_kernel_modules_to_main! does not mirror UUIDs into Core.Main
            scope = Module(:_TestSyncUuidScope)
            Core.eval(scope, :(using UUIDs))
            Core.eval(scope, :(module LocalUserMod; x = 1; end))
            synced = Palette.sync_kernel_modules_to_main!(scope)
            @test :LocalUserMod in synced
            @test !(:UUIDs in synced)

            # 2. session_loop.jl with --depwarn=error executes codegraph + using UUIDs + revival cleanly
            repo_root = dirname(@__DIR__)
            loop_script = joinpath(repo_root, "runtime", "scripts", "session_loop.jl")
            reqs = join([
                JSON.json(Dict("request_id" => "1", "kind" => "EXECUTE",
                    "code" => "using UUIDs; id = uuid4(); g = Palette.codegraph!($(repr(joinpath(repo_root, "src")))); length(Api.locate(:sh_timeout; graph=g))")),
                JSON.json(Dict("request_id" => "2", "kind" => "EXECUTE", "code" => "Pharos.refresh!(); 1 + 1")),
            ], "\n") * "\n"
            julia_bin = joinpath(Sys.BINDIR, Base.julia_exename())
            cmd = addenv(`$julia_bin --startup-file=no --depwarn=error --project=$repo_root $loop_script`,
                         "PALETTE_STATE_DIR" => sd)
            out_buf = IOBuffer()
            err_buf = IOBuffer()
            proc = open(pipeline(cmd; stdout=out_buf, stderr=err_buf), "w")
            write(proc, reqs)
            close(proc)
            wait(proc)
            @test success(proc)
            stdout_text = String(take!(out_buf))
            stderr_text = String(take!(err_buf))
            @test !occursin("Detected access to binding", stdout_text)
            @test !occursin("Detected access to binding", stderr_text)
            @test !occursin("Main.UUIDs", stdout_text)
            @test !occursin("Main.UUIDs", stderr_text)
            lines = filter(!isempty, split(stdout_text, '\n'))
            @test length(lines) >= 3
            r1 = JSON.parse(lines[2])
            @test r1["success"] == true
            @test r1["data"] >= 1

            # 3. Second session_loop.jl process revives from saved state under --depwarn=error
            revive_reqs = JSON.json(Dict("request_id" => "3", "kind" => "EXECUTE", "code" => "string(id)")) * "\n"
            out_buf2 = IOBuffer()
            err_buf2 = IOBuffer()
            proc2 = open(pipeline(cmd; stdout=out_buf2, stderr=err_buf2), "w")
            write(proc2, revive_reqs)
            close(proc2)
            wait(proc2)
            @test success(proc2)
            stdout_text2 = String(take!(out_buf2))
            stderr_text2 = String(take!(err_buf2))
            @test !occursin("Detected access to binding", stdout_text2)
            @test !occursin("Detected access to binding", stderr_text2)
            lines2 = filter(!isempty, split(stdout_text2, '\n'))
            r2 = JSON.parse(lines2[2])
            @test r2["success"] == true
            @test r2["data"] isa String && length(r2["data"]) == 36
        finally
            Palette.STATE_DIR[] = old_sd
            Palette.WORKSPACE_ROOT[] = old_ws
            Palette.reset_kernel_state()
            rm(sd; recursive=true, force=true)
        end
    end
end
