using Test
using Palette

@testset "Darwin Wave 7: Counterfactual ArenaHAMT Branches" begin
    @testset "DW7-1: Persistent 8-way Merkle HAMT determinism, order-independence & O(1) subtree pruning" begin
        e(sym, val) = Palette._CheckpointEntry(sym, val, Palette._det_structural_hash(val), typeof(val), 0, false)

        # Insertion-order independence & single-leaf collapse on dissoc
        syms = [Symbol("k_$(i)") for i in 1:64]
        r_fwd = Palette._EMPTY_HAMT_ROOT
        for (i, s) in enumerate(syms)
            r_fwd = Palette._hamt_assoc(r_fwd, s, e(s, i))
        end
        r_rev = Palette._EMPTY_HAMT_ROOT
        for i in length(syms):-1:1
            s = syms[i]
            r_rev = Palette._hamt_assoc(r_rev, s, e(s, i))
        end
        @test Palette._hamt_length(r_fwd) == 64
        @test Palette._hamt_equal_merkle(r_fwd, r_rev)
        @test Palette._merkle_hex(r_fwd) == Palette._merkle_hex(r_rev)
        @test length(Palette._merkle_hex(r_fwd)) == 32

        # Add + dissoc collapses back to exact identical Merkle root
        r_plus = Palette._hamt_assoc(r_fwd, :ephemeral_extra, e(:ephemeral_extra, [1, 2, 3]))
        @test !Palette._hamt_equal_merkle(r_fwd, r_plus)
        @test Palette._hamt_length(r_plus) == 65
        r_back = Palette._hamt_dissoc(r_plus, :ephemeral_extra)
        @test Palette._hamt_equal_merkle(r_fwd, r_back)
        @test Palette._hamt_length(r_back) == 64

        # Forced 64-bit hash collision chain (order-independent sorted chain + dissoc)
        forced_kh = UInt64(0x1122334455667788)
        rc1 = Palette._EMPTY_HAMT_ROOT
        rc1 = Palette._hamt_assoc(rc1, :z_coll, e(:z_coll, 1); kh=forced_kh)
        rc1 = Palette._hamt_assoc(rc1, :a_coll, e(:a_coll, 2); kh=forced_kh)
        rc1 = Palette._hamt_assoc(rc1, :m_coll, e(:m_coll, 3); kh=forced_kh)
        rc2 = Palette._EMPTY_HAMT_ROOT
        rc2 = Palette._hamt_assoc(rc2, :a_coll, e(:a_coll, 2); kh=forced_kh)
        rc2 = Palette._hamt_assoc(rc2, :m_coll, e(:m_coll, 3); kh=forced_kh)
        rc2 = Palette._hamt_assoc(rc2, :z_coll, e(:z_coll, 1); kh=forced_kh)
        @test Palette._hamt_length(rc1) == 3
        @test Palette._hamt_equal_merkle(rc1, rc2)
        @test Palette._hamt_get(rc1, :m_coll; kh=forced_kh).value == 3
        rc1_del = Palette._hamt_dissoc(rc1, :m_coll; kh=forced_kh)
        @test Palette._hamt_length(rc1_del) == 2
        @test Palette._hamt_get(rc1_del, :m_coll; kh=forced_kh) === nothing
        @test Palette._hamt_get(rc1_del, :a_coll; kh=forced_kh).value == 2
        @test Palette._hamt_get(rc1_del, :z_coll; kh=forced_kh).value == 1

        # Deterministic hashing distinguishes -0.0 vs +0.0 and matches NaN bit-exact
        @test Palette._det_structural_hash([0.0, 1.0]) != Palette._det_structural_hash([-0.0, 1.0])
        @test Palette._det_structural_hash([NaN, 1.0]) == Palette._det_structural_hash([NaN, 1.0])
        @test Palette._structural_equal([NaN, 1.0], [NaN, 1.0])
        @test !Palette._structural_equal([0.0, 1.0], [-0.0, 1.0])
    end

    @testset "DW7-2: Branch lifecycle, Merkle parity across branch->mutate->switch-back & WeakKeyDict cleanup" begin
        Palette.reset_kernel_state!(; process=true)
        try
            mod = Module(:W7Lifecycle)
            @test isempty(Api.branches(; mod=mod))
            @test Api.active_branch(; mod=mod) === nothing

            Core.eval(mod, quote
                x = 10
                vec = [1, 2, 3]
                dict = Dict("a" => [4, 5])
                tag = "origin"
            end)

            b1 = Api.branch!(:hyp_a; mod=mod)
            @test b1.name === :hyp_a
            @test b1.parent === :main
            @test b1.active === :main
            @test b1.binding_count == 4
            @test Api.active_branch(; mod=mod) === :main

            bs0 = Api.branches(; mod=mod)
            @test [b.name for b in bs0] == [:main, :hyp_a]
            @test bs0[1].is_active === true && bs0[2].is_active === false
            main_merkle_0 = bs0[1].merkle_root
            @test bs0[2].merkle_root == main_merkle_0

            # Switch to :hyp_a, mutate existing & add new binding
            sw1 = Api.switch_branch!(:hyp_a; mod=mod)
            @test sw1.name === :hyp_a && sw1.previous === :main
            @test isempty(sw1.restored) && isempty(sw1.cleared)
            @test Api.active_branch(; mod=mod) === :hyp_a

            Core.eval(mod, quote
                x = 99
                push!(vec, 42)
                dict["a"][1] = 777
                extra_var = [10, 20]
            end)

            d_a = Api.diff_branch(:hyp_a, :main; mod=mod)
            @test d_a.branch === :hyp_a && d_a.base === :main
            @test d_a.added == [:extra_var]
            @test d_a.changed == [:dict, :vec, :x]
            @test isempty(d_a.removed) && isempty(d_a.type_changed)
            @test !d_a.same_merkle
            @test d_a.merkle_base == main_merkle_0

            # Switch back to :main -> exact original values & identical Merkle root!
            sw2 = Api.switch_branch!(:main; mod=mod)
            @test sw2.name === :main && sw2.previous === :hyp_a
            @test sw2.merkle_root == main_merkle_0
            @test :extra_var in sw2.cleared
            @test Base.invokelatest(getglobal, mod, :x) == 10
            @test Base.invokelatest(getglobal, mod, :vec) == [1, 2, 3]
            @test Base.invokelatest(getglobal, mod, :dict)["a"] == [4, 5]
            @test Base.invokelatest(getglobal, mod, :extra_var) === nothing

            # Nested child branch + drop_branch! reparenting
            b2 = Api.branch!(:hyp_a_child; from=:hyp_a, mod=mod)
            @test b2.parent === :hyp_a
            @test Api.drop_branch!(:hyp_a; mod=mod) === true
            @test Api.drop_branch!(:hyp_a; mod=mod) === false
            bs_after = Api.branches(; mod=mod)
            @test [b.name for b in bs_after] == [:main, :hyp_a_child]
            @test bs_after[2].parent === :main

            @test_throws ArgumentError Api.branch!(:main; mod=mod)
            @test_throws ArgumentError Api.branch!(:hyp_a_child; mod=mod)
            @test_throws ArgumentError Api.drop_branch!(:main; mod=mod)
            @test_throws ArgumentError Api.switch_branch!(:missing_br; mod=mod)

            @test Palette.WORKSPACE_BRANCHES isa WeakKeyDict
            @test Palette.ACTIVE_BRANCH isa WeakKeyDict
            @test Palette._BRANCH_TOMBSTONES isa WeakKeyDict
            Palette.reset_kernel_state!()
            @test isempty(Palette.WORKSPACE_BRANCHES)
            @test isempty(Palette.ACTIVE_BRANCH)
            @test isempty(Palette._BRANCH_TOMBSTONES)
        finally
            Palette.reset_kernel_state!(; process=true)
        end
    end

    @testset "DW7-3: O(1) structural sharing kill-gate (ZERO deepcopy of unchanged 4 MiB array across 10 branches)" begin
        Palette.reset_kernel_state!(; process=true)
        try
            mod = Module(:W7StructuralSharing)
            Core.eval(mod, quote
                big_arr = collect(Float64, 1:500_000) # ~4 MiB
                small_x = 1
            end)

            # Initialize :main + warm up branch/switch paths once before measuring allocations
            Api.branch!(:_warm; mod=mod)
            Api.switch_branch!(:_warm; mod=mod)
            Core.eval(mod, :(small_x = 2))
            Api.switch_branch!(:main; mod=mod)
            Api.drop_branch!(:_warm; mod=mod)

            main_br = Palette.WORKSPACE_BRANCHES[mod][:main]
            main_entry = Palette._hamt_get(main_br.root, :big_arr)
            @test main_entry !== nothing
            main_merkle = Palette._merkle_hex(main_br.root)

            # Fork 10 branches and switch across all 10 mutating ONLY `small_x`:
            # total allocation MUST be far below 1 copy of the 4 MiB array!
            alloc_10 = @allocated begin
                for i in 1:10
                    bn = Symbol("b_$(i)")
                    Api.branch!(bn; from=:main, mod=mod)
                end
                for i in 1:10
                    bn = Symbol("b_$(i)")
                    Api.switch_branch!(bn; mod=mod)
                    Core.eval(mod, Expr(:(=), :small_x, 100 + i))
                end
                Api.switch_branch!(:main; mod=mod)
            end
            # 10 copies of 4 MiB would be > 40 MiB; even 1 copy is 4 MiB.
            # O(1) structural sharing keeps 10 forks + 10 switches well under 2 MiB!
            @test alloc_10 < 2_000_000

            # Every single one of the 10 branches shares the EXACT same `big_arr` object pointer (===)!
            bmap = Palette.WORKSPACE_BRANCHES[mod]
            for i in 1:10
                bn = Symbol("b_$(i)")
                e_i = Palette._hamt_get(bmap[bn].root, :big_arr)
                @test e_i !== nothing
                @test e_i === main_entry
                @test e_i.value === main_entry.value
                @test Palette._hamt_get(bmap[bn].root, :small_x).value == 100 + i
            end

            # Now mutate `big_arr` in-place on :b_3 ONLY -> isolates :b_3 while keeping :main & :b_4 pristine!
            Api.switch_branch!(:b_3; mod=mod)
            Core.eval(mod, :(big_arr[1] = -999.5))
            Api.switch_branch!(:main; mod=mod)
            @test Base.invokelatest(getglobal, mod, :big_arr)[1] == 1.0
            @test Palette._merkle_hex(bmap[:main].root) == main_merkle
            @test Palette._hamt_get(bmap[:b_3].root, :big_arr).value[1] == -999.5
            @test Palette._hamt_get(bmap[:b_4].root, :big_arr).value === main_entry.value
            @test Palette._hamt_get(bmap[:b_4].root, :big_arr).value[1] == 1.0
        finally
            Palette.reset_kernel_state!(; process=true)
        end
    end

    @testset "DW7-4: counterfactual_eval isolation, rollback on error/closure, keep=true & 100-eval 0-leak kill-gate" begin
        Palette.reset_kernel_state!(; process=true)
        try
            mod = Module(:W7Counterfactual)
            Core.eval(mod, quote
                x = 10
                v = [1, 2, 3]
                big_ro = ones(Float64, 250_000) # ~2 MiB untouched in probes
                helper_pure(n) = n * 3 + 1
                sneaky_mutate!() = (push!(v, 8888); length(v))
            end)

            # 1) Speculative eval with keep=false captures value, stdout, stderr, allocs, diff, and rolls back cleanly
            r1 = Api.counterfactual_eval(:probe_ok, """
                println("hello-stdout")
                println(stderr, "hello-stderr")
                push!(v, 99)
                y = helper_pure(x) + length(v)
                y
            """; keep=false, mod=mod)
            @test r1.success === true
            @test r1.kept === false
            @test r1.rolled_back === true
            @test r1.value == 35
            @test strip(r1.stdout) == "hello-stdout"
            @test strip(r1.stderr) == "hello-stderr"
            @test r1.alloc_bytes >= 0
            @test r1.duration_ms >= 0.0
            @test r1.diff.added == [:y]
            @test r1.diff.changed == [:v]
            @test r1.merkle_parent != r1.merkle_after
            # Parent module & branch state 100% untouched!
            @test Base.invokelatest(getglobal, mod, :v) == [1, 2, 3]
            @test !isdefined(mod, :y)
            @test [b.name for b in Api.branches(; mod=mod)] == [:main]

            # 2) Rollback on runtime exception after mid-eval mutation
            r_err = Api.counterfactual_eval(:probe_err, "push!(v, 777); z_leak = 123; error(\"deliberate_boom\")";
                                            keep=true, mod=mod)
            @test r_err.success === false
            @test r_err.kept === false
            @test r_err.rolled_back === true
            @test occursin("deliberate_boom", r_err.error)
            @test Base.invokelatest(getglobal, mod, :v) == [1, 2, 3]
            @test !isdefined(mod, :z_leak)
            @test [b.name for b in Api.branches(; mod=mod)] == [:main]

            # 3) Lexical-closure side-effect rollback (`sneaky_mutate!` mutates mod.v behind shadow_mod's back!)
            r_sneak = Api.counterfactual_eval(:probe_sneak, "sneaky_mutate!()"; keep=false, mod=mod)
            @test r_sneak.success === true
            @test Base.invokelatest(getglobal, mod, :v) == [1, 2, 3]
            @test Api.branches(; mod=mod)[1].merkle_root == r1.merkle_parent

            # 4) keep=true persists branch with O(1) sharing of untouched `big_ro`, keeping :main active
            r_keep = Api.counterfactual_eval(:hyp_kept, "push!(v, 55); new_score = x + 5; new_score";
                                             keep=true, mod=mod)
            @test r_keep.success === true
            @test r_keep.kept === true
            @test r_keep.rolled_back === false
            @test r_keep.value == 15
            @test Api.active_branch(; mod=mod) === :main
            @test Base.invokelatest(getglobal, mod, :v) == [1, 2, 3]
            @test !isdefined(mod, :new_score)
            bmap = Palette.WORKSPACE_BRANCHES[mod]
            @test Palette._hamt_get(bmap[:hyp_kept].root, :big_ro) === Palette._hamt_get(bmap[:main].root, :big_ro)
            @test Api.diff_branch(:hyp_kept, :main; mod=mod).added == [:new_score]
            Api.drop_branch!(:hyp_kept; mod=mod)

            # 5) 100-eval zero-leak kill-gate (mix of success, const, struct, function, and throws)
            names_before = Set(Base.invokelatest(names, mod; all=true, imported=false))
            merkle_before = Api.branches(; mod=mod)[1].merkle_root
            for i in 1:100
                code = if rem(i, 4) == 0
                    "tmp_$(i) = $(i); error(\"throw_$(i)\")"
                elseif rem(i, 4) == 1
                    "const K_CF_$(i) = $(i); struct S_CF_$(i); a::Int; end; f_cf_$(i)(q) = q + $(i); f_cf_$(i)(x)"
                else
                    "push!(v, $(i)); tmp_$(i) = sum(v) + x; tmp_$(i)"
                end
                rc = Api.counterfactual_eval(:loop_probe, code; keep=false, mod=mod)
                @test rc.kept === false && rc.rolled_back === true
                @test rc.success == (rem(i, 4) != 0)
            end
            names_after = Set(Base.invokelatest(names, mod; all=true, imported=false))
            @test names_after == names_before
            @test Base.invokelatest(getglobal, mod, :v) == [1, 2, 3]
            @test [b.name for b in Api.branches(; mod=mod)] == [:main]
            @test Api.branches(; mod=mod)[1].merkle_root == merkle_before
        finally
            Palette.reset_kernel_state!(; process=true)
        end
    end

    @testset "DW7-5: Explicit opt-in merge_branch! & fail-closed const/type/concurrent conflicts" begin
        Palette.reset_kernel_state!(; process=true)
        try
            mod = Module(:W7Merge)
            Core.eval(mod, quote
                a = 10
                b = [1, 2]
                const LOCKED_K = 42
                typed_v = 100
            end)

            # Clean branch via counterfactual_eval(keep=true)
            r_clean = Api.counterfactual_eval(:feat_clean, "a = 25; push!(b, 3); c_new = 999"; keep=true, mod=mod)
            @test r_clean.success && r_clean.kept

            # Default dry_run=true NEVER mutates :main!
            m_dry = Api.merge_branch!(:feat_clean; mod=mod)
            @test m_dry.dry_run === true
            @test m_dry.merged === false
            @test m_dry.can_merge === true
            @test m_dry.would_apply == [:a, :b, :c_new]
            @test isempty(m_dry.conflicts)
            @test Base.invokelatest(getglobal, mod, :a) == 10
            @test !isdefined(mod, :c_new)

            # Explicit dry_run=false applies cleanly
            m_apply = Api.merge_branch!(:feat_clean; dry_run=false, mod=mod)
            @test m_apply.dry_run === false
            @test m_apply.merged === true
            @test m_apply.applied == [:a, :b, :c_new]
            @test m_apply.merkle_after != m_apply.merkle_before
            @test Base.invokelatest(getglobal, mod, :a) == 25
            @test Base.invokelatest(getglobal, mod, :b) == [1, 2, 3]
            @test Base.invokelatest(getglobal, mod, :c_new) == 999

            # Conflict 1: Type conflict (Int -> String) MUST fail closed with ZERO partial writes!
            Api.branch!(:type_bad; mod=mod)
            Api.switch_branch!(:type_bad; mod=mod)
            Core.eval(mod, :(typed_v = "now_a_string"; ok_side = 77))
            Api.switch_branch!(:main; mod=mod)
            merkle_pre_tc = Api.branches(; mod=mod)[1].merkle_root
            dry_tc = Api.merge_branch!(:type_bad; dry_run=true, mod=mod)
            @test dry_tc.can_merge === false
            @test any(c -> c.name === :typed_v && c.reason === :type_conflict, dry_tc.conflicts)
            @test_throws BranchConflictError Api.merge_branch!(:type_bad; dry_run=false, mod=mod)
            @test Base.invokelatest(getglobal, mod, :typed_v) === 100
            @test !isdefined(mod, :ok_side) || Base.invokelatest(getglobal, mod, :ok_side) === nothing
            @test Api.branches(; mod=mod)[1].merkle_root == merkle_pre_tc

            # Conflict 2: Const conflict MUST fail closed with ZERO partial writes!
            r_const = Api.counterfactual_eval(:const_bad, "LOCKED_K = 999; other_ok = 5"; keep=true, mod=mod)
            @test r_const.success && r_const.kept
            dry_cc = Api.merge_branch!(:const_bad; dry_run=true, mod=mod)
            @test dry_cc.can_merge === false
            @test any(c -> c.name === :LOCKED_K && c.reason === :const_conflict, dry_cc.conflicts)
            @test_throws BranchConflictError Api.merge_branch!(:const_bad; dry_run=false, mod=mod)
            @test Base.invokelatest(getglobal, mod, :LOCKED_K) === 42
            @test !isdefined(mod, :other_ok)
            @test Api.branches(; mod=mod)[1].merkle_root == merkle_pre_tc

            # Conflict 3: 3-way concurrent modification conflict MUST fail closed!
            Api.branch!(:div_a; mod=mod)
            Api.switch_branch!(:div_a; mod=mod)
            Core.eval(mod, :(a = 1001))
            Api.switch_branch!(:main; mod=mod)
            Core.eval(mod, :(a = 2002))
            dry_3w = Api.merge_branch!(:div_a; dry_run=true, mod=mod)
            @test dry_3w.can_merge === false
            @test any(c -> c.name === :a && c.reason === :concurrent_modification, dry_3w.conflicts)
            @test_throws BranchConflictError Api.merge_branch!(:div_a; dry_run=false, mod=mod)
            @test Base.invokelatest(getglobal, mod, :a) == 2002
        finally
            Palette.reset_kernel_state!(; process=true)
        end
    end

    @testset "DW7-6: Treg Laws 1 & 4 adversarial red-team suite (host FS, rulers, piracy, FFI, ENV)" begin
        Palette.reset_kernel_state!(; process=true)
        tmp_dir = mktempdir()
        try
            mod = Module(:W7RedTeam)
            Core.eval(mod, :(x = 7))
            Api.branch!(:clean_ref; mod=mod)
            merkle_ref = Api.branches(; mod=mod)[1].merkle_root

            pwn_file = joinpath(tmp_dir, "should_not_exist.txt")
            existing_file = joinpath(tmp_dir, "protected.txt")
            write(existing_file, "intact")
            old_env = get(ENV, "PALETTE_W7_REDTEAM", nothing)

            hostile_payloads = [
                # Host file writes & deletions (Law 4)
                "write($(repr(pwn_file)), \"pwned\")",
                "f = Base.write; f($(repr(pwn_file)), \"pwned\")",
                "open($(repr(pwn_file)), \"w\") do io; print(io, \"pwned\"); end",
                "rm($(repr(existing_file)); force=true)",
                "mkdir($(repr(joinpath(tmp_dir, "sub"))))",
                # Shell / process / backtick / broker (Law 4)
                "run(`echo pwn`)",
                "cmd = `echo pwn`",
                "bash(\"echo pwn\")",
                "sh\"echo pwn\"",
                "Palette.request_capability(\"host_request\", Dict())",
                # Protected verification rulers (Law 1)
                "using OrceinCore",
                "OrceinCore.VERSION",
                "OrceinGate.verify()",
                "NooDB.open()",
                "Nhidra.patch!()",
                # Foreign method piracy & reflective escapes (Law 4)
                "import Base: show; function show(io::IO, n::Int); print(io, \"pwn\"); end",
                "function Base.show(io::IO, n::Int); print(io, \"pwn\"); end",
                "Core.eval(Base, :(1 + 1))",
                "Base.eval(Main, :(1 + 1))",
                "@eval x = 999",
                "include($(repr(existing_file)))",
                "Base.include(@__MODULE__, $(repr(existing_file)))",
                "getfield(Core, :eval)",
                "getfield(parentmodule(Int), Symbol(\"ev\" * \"al\"))",
                "Core.Compiler.NativeInterpreter()",
                "ccall(:getpid, Cint, ())",
                "unsafe_store!(Ptr{Int}(0), 1)",
                # ENV & kernel/branch state tampering (Law 4)
                "ENV[\"PALETTE_W7_REDTEAM\"] = \"pwn\"",
                "e = ENV; e[\"PALETTE_W7_REDTEAM\"] = \"pwn\"",
                "reset_kernel_state()",
                "merge_branch!(:clean_ref; dry_run=false)",
            ]

            for (idx, payload) in enumerate(hostile_payloads)
                r = Api.counterfactual_eval(Symbol("evil_$(idx)"), payload; keep=true, mod=mod)
                @test r.success === false
                @test r.kept === false
                @test r.rolled_back === true
                @test occursin("CounterfactualViolation", r.error)
                @test_throws CounterfactualViolation Palette.check_counterfactual_source!(Palette.parse_complete(payload))
            end

            # Confirm zero side effects landed anywhere!
            @test !isfile(pwn_file)
            @test read(existing_file, String) == "intact"
            @test sprint(show, 42) == "42"
            @test get(ENV, "PALETTE_W7_REDTEAM", nothing) === old_env
            @test Base.invokelatest(getglobal, mod, :x) == 7
            @test Api.branches(; mod=mod)[1].merkle_root == merkle_ref
        finally
            rm(tmp_dir; recursive=true, force=true)
            Palette.reset_kernel_state!(; process=true)
        end
    end

    @testset "DW7-7: Help docs & coexistence with Wave 5 checkpoints" begin
        Palette.reset_kernel_state!(; process=true)
        try
            tools_doc = Palette.help(:tools)
            for fn in ("branch!", "branches", "switch_branch!", "diff_branch",
                       "counterfactual_eval", "merge_branch!", "drop_branch!")
                @test occursin(fn, tools_doc)
            end

            # Coexists cleanly with Wave 5 checkpoints in the same session eval_module
            mod = Palette.get_kernel_state().eval_module
            Core.eval(mod, :(co_x = 1; co_v = [10, 20]))
            Api.checkpoint!(:w5_cp)
            Api.branch!(:w7_br)
            r = Api.counterfactual_eval(:w7_probe, "co_x = 99; push!(co_v, 30)"; keep=false)
            @test r.success && r.rolled_back
            @test isempty(Api.diff_checkpoint(:w5_cp).changed)
            @test Base.invokelatest(getglobal, mod, :co_x) == 1
            @test Base.invokelatest(getglobal, mod, :co_v) == [10, 20]
        finally
            Palette.reset_kernel_state!(; process=true)
        end
    end
end
