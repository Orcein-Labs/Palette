using Test
using Palette
using JSON

function _eye_rgba_pack(r::UInt8, g::UInt8, b::UInt8, a::UInt8 = 0xff)::UInt32
    return UInt32(r) | (UInt32(g) << 8) | (UInt32(b) << 16) | (UInt32(a) << 24)
end

function _eye_bench_kernel_alloc(a::Vector{UInt32}, b::Vector{UInt32}, w::Int, h::Int, thresh::Int)
    Palette._eye_diff_rgba_kernel(a, b, w, h, thresh)
    return @allocated Palette._eye_diff_rgba_kernel(a, b, w, h, thresh)
end

function _with_eye_mock(f::Function, runner::Function)
    old_runner = Palette._EYE_RUNNER[]
    old_sha = Palette._EYE_LAST_CAPTURE_SHA[]
    old_env = get(ENV, "PALETTE_EYE_WRITES", nothing)
    Palette._EYE_RUNNER[] = runner
    try
        return f()
    finally
        Palette._EYE_RUNNER[] = old_runner
        Palette._EYE_LAST_CAPTURE_SHA[] = old_sha
        if old_env === nothing
            delete!(ENV, "PALETTE_EYE_WRITES")
        else
            ENV["PALETTE_EYE_WRITES"] = old_env
        end
    end
end

@testset "Palette Eye v1.4.0 operator surface" begin
    @testset "Zero-alloc 1920x1080 Mmap eye_diff" begin
        w, h = 1920, 1080
        npix = w * h
        base = fill(_eye_rgba_pack(0x10, 0x20, 0x30), npix)
        changed_buf = copy(base)

        # Paint a single 50x30 rectangle at (100, 200) -> 1500 changed pixels
        rect_x, rect_y, rect_w, rect_h = 100, 200, 50, 30
        for yy in rect_y:(rect_y + rect_h - 1)
            row_off = yy * w
            for xx in rect_x:(rect_x + rect_w - 1)
                changed_buf[row_off + xx + 1] = _eye_rgba_pack(0x10, 0x20, 0x60)
            end
        end

        # Sub-threshold noise (+4 <= threshold 8) MUST be ignored
        changed_buf[1] = _eye_rgba_pack(0x14, 0x20, 0x30)

        # Direct in-memory diff checks
        d_same = Api.eye_diff(base, base, w, h; threshold = 8)
        @test d_same isa EyeDiffResult
        @test d_same.changed_pixels == 0
        @test d_same.total_pixels == npix
        @test d_same.changed_pct == 0.0
        @test d_same.bbox == (0, 0, 0, 0)

        d_rect = Api.eye_diff(base, changed_buf, w, h; threshold = 8)
        @test d_rect.changed_pixels == 1500
        @test d_rect.total_pixels == npix
        @test d_rect.bbox == (100, 200, 50, 30)
        @test isapprox(d_rect.changed_pct, 100.0 * 1500 / npix; atol = 1e-12)

        # Strictly 0 B heap allocation inside inner kernel
        alloc_bytes = _eye_bench_kernel_alloc(base, changed_buf, w, h, 8)
        @test alloc_bytes == 0

        # Warm timing check (< 15 ms on 1920x1080)
        t0 = time_ns()
        res_warm = Palette._eye_diff_rgba_kernel(base, changed_buf, w, h, 8)
        warm_ms = (time_ns() - t0) / 1.0e6
        @test res_warm == (1500, 100, 200, 149, 229)
        @test warm_ms < 15.0

        # Mmap-backed file diff checks
        dir = mktempdir()
        try
            p1 = joinpath(dir, "f1.rgba")
            p2 = joinpath(dir, "f2.rgba")
            open(p1, "w") do io
                write(io, base)
            end
            open(p2, "w") do io
                write(io, changed_buf)
            end
            sha_dummy = "a"^64
            c1 = EyeCaptureResult("f1.png", p1, w, h, filesize(p1), sha_dummy, :spectacle, 0, 1.0)
            c2 = EyeCaptureResult("f2.png", p2, w, h, filesize(p2), sha_dummy, :spectacle, 0, 1.0)

            md_same = Api.eye_diff(c1, c1; threshold = 8)
            @test md_same.changed_pixels == 0
            @test md_same.bbox == (0, 0, 0, 0)

            # Warm mmap call
            md_rect = Api.eye_diff(c1, c2; threshold = 8)
            @test md_rect.changed_pixels == 1500
            @test md_rect.total_pixels == npix
            @test md_rect.bbox == (100, 200, 50, 30)
            @test md_rect.elapsed_ms < 15.0

            # Dimension and file-size mismatch checks
            c_bad_dim = EyeCaptureResult("f3.png", p2, 640, 480, filesize(p2), sha_dummy, :spectacle, 0, 1.0)
            @test_throws ArgumentError Api.eye_diff(c1, c_bad_dim)

            p_bad = joinpath(dir, "short.rgba")
            write(p_bad, UInt8[0x00, 0x01, 0x02, 0x03])
            c_bad_sz = EyeCaptureResult("short.png", p_bad, w, h, 4, sha_dummy, :spectacle, 0, 1.0)
            @test_throws ArgumentError Api.eye_diff(c1, c_bad_sz)
            @test_throws ArgumentError Api.eye_diff(c1, c2; threshold = -1)
        finally
            rm(dir; recursive = true, force = true)
        end
    end

    @testset "eye_find ranking, sensitive exclusion, and eye_center" begin
        nodes = EyeNode[
            EyeNode("n1", "firefox", "push button", "Submit Form", 10, 20, 100, 40, false),
            EyeNode("n2", "firefox", "push button", "Re-Submit", 30, 40, 80, 20, false),
            EyeNode("n3", "firefox", "push button", "Submit", 420, 310, 84, 32, false),
            EyeNode("n4", "firefox", "password-text", "Submit Password", 50, 60, 120, 24, true),
            EyeNode("n5", "kate", "menu item", "Submit", 0, 0, 50, 20, false),
        ]
        tree = EyeTreeResult("unix:path=/run/user/1000/at-spi/bus_0", true, String["firefox", "kate"], nodes, 12.5)

        hits = Api.eye_find("submit"; tree = tree)
        @test [n.id for n in hits] == ["n3", "n5", "n1", "n2"]
        @test all(n -> !n.sensitive, hits)

        ff_hits = Api.eye_find("submit"; app = "firefox", role = "button", tree = tree)
        @test [n.id for n in ff_hits] == ["n3", "n1", "n2"]

        sens_hits = Api.eye_find("submit"; include_sensitive = true, tree = tree)
        @test any(n -> n.id == "n4" && n.sensitive, sens_hits)

        @test Api.eye_center(nodes[3]) == (462, 326)
        @test Api.eye_center(nodes[1]) == (60, 40)
    end

    @testset "Fail-closed safety mutants and mock sidecar round-trips" begin
        let sidecar_calls = Ref(0),
            valid_sha = "0123456789abcdef"^4,
            seen_args = Vector{Vector{String}}(),
            seen_stdin = String[]

            function mock(args::Vector{String}, stdin_line::String)::String
                sidecar_calls[] += 1
                push!(seen_args, copy(args))
                push!(seen_stdin, stdin_line)
                cmd = isempty(args) ? "" : args[1]
                if cmd == "status"
                    return JSON.json(Dict{String, Any}(
                        "ok" => true,
                        "session" => "wayland_kde",
                        "capture_backend" => "spectacle",
                        "portal_remote_desktop" => true,
                        "a11y_bus" => "unix:path=/run/user/1000/at-spi/bus_0",
                        "a11y_enabled" => false,
                        "dialog_backend" => "kdialog",
                        "clipboard_backend" => "wl-paste",
                        "mode" => "M1_READ_ONLY",
                        "writes_armed" => false,
                    ))
                elseif cmd == "clipboard-safe"
                    return JSON.json(Dict{String, Any}(
                        "ok" => true,
                        "safe_for_text_inject" => false,
                        "mime_types" => String["image/png"],
                        "preserved_reason" => "non-text clipboard payload",
                    ))
                elseif cmd == "capture"
                    return JSON.json(Dict{String, Any}(
                        "ok" => true,
                        "path" => "/tmp/cap.png",
                        "raw_path" => "/tmp/cap.rgba",
                        "width" => 1920,
                        "height" => 1080,
                        "bytes" => 332000,
                        "sha256" => valid_sha,
                        "backend" => "spectacle",
                        "redacted_count" => 1,
                        "elapsed_ms" => 41.2,
                    ))
                elseif cmd == "tree"
                    return JSON.json(Dict{String, Any}(
                        "ok" => true,
                        "bus_address" => "unix:path=/run/user/1000/at-spi/bus_0",
                        "a11y_enabled" => true,
                        "apps" => String["firefox"],
                        "nodes" => [Dict{String, Any}(
                            "id" => "n1",
                            "app" => "firefox",
                            "role" => "push button",
                            "name" => "Render",
                            "x" => 10,
                            "y" => 20,
                            "w" => 80,
                            "h" => 30,
                            "sensitive" => false,
                        )],
                        "elapsed_ms" => 9.8,
                    ))
                elseif cmd == "act"
                    req = JSON.parse(stdin_line)
                    return JSON.json(Dict{String, Any}(
                        "ok" => true,
                        "id" => "eye_deadbeef0001",
                        "ts_utc" => "2026-12-22T00:30:00Z",
                        "kind" => req["kind"],
                        "x" => req["x"],
                        "y" => req["y"],
                        "capture_sha256" => req["capture_sha256"],
                        "reason" => req["reason"],
                        "status" => "DRY_RUN",
                        "executed" => false,
                        "elapsed_ms" => 1.1,
                    ))
                end
                error("unexpected mock command: $cmd")
            end

            _with_eye_mock(mock) do
                # Unsupported action kind throws before touching sidecar
                @test_throws ArgumentError Api.eye_act(:rm_rf; capture_sha256 = valid_sha, confirm = :dry_run)
                @test sidecar_calls[] == 0

                # Unarmed write (armed=false) refused without touching sidecar
                delete!(ENV, "PALETTE_EYE_WRITES")
                r_unarmed = Api.eye_act(:click; x = 10, y = 20, capture_sha256 = valid_sha, armed = false, confirm = :kdialog)
                @test !r_unarmed.ok
                @test r_unarmed.status == "DENIED_READ_ONLY"
                @test !r_unarmed.executed
                @test sidecar_calls[] == 0

                # armed=true but missing PALETTE_EYE_WRITES=1 still refused
                r_no_env = Api.eye_act(:click; x = 10, y = 20, capture_sha256 = valid_sha, armed = true, confirm = :kdialog)
                @test !r_no_env.ok
                @test r_no_env.status == "DENIED_READ_ONLY"
                @test !r_no_env.executed
                @test sidecar_calls[] == 0

                # Missing / truncated / non-hex / uppercase capture_sha256 refused without touching sidecar
                for bad_sha in ("", "abcd", "g"^64, uppercase(valid_sha))
                    r_bad = Api.eye_act(:click; x = 10, y = 20, capture_sha256 = bad_sha, confirm = :dry_run)
                    @test !r_bad.ok
                    @test r_bad.status == "DENIED_NO_OBSERVATION"
                    @test !r_bad.executed
                end
                @test sidecar_calls[] == 0

                # Dry-run round-trip succeeds via mock runner
                @test Api.eye_connect!(; armed = false, confirm = :dry_run, ledger_path = "/tmp/eye_ledger.jsonl")
                r_dry = Api.eye_act(:click; x = 462, y = 326, capture_sha256 = valid_sha, reason = "Click Render", confirm = :dry_run)
                @test r_dry.ok
                @test r_dry.status == "DRY_RUN"
                @test !r_dry.executed
                @test r_dry.kind === :click
                @test r_dry.x == 462 && r_dry.y == 326
                @test sidecar_calls[] == 1
                parsed_req = JSON.parse(seen_stdin[end])
                @test parsed_req["confirm_mode"] == "dry_run"
                @test parsed_req["ledger_path"] == "/tmp/eye_ledger.jsonl"
                Api.eye_disconnect!()

                # Read-only APIs round-trip cleanly
                st = Api.eye_status()
                @test st.session === :wayland_kde
                @test st.capture_backend === :spectacle
                @test st.portal_remote_desktop
                @test st.mode === :M1_READ_ONLY
                @test !st.writes_armed

                clip = Api.eye_clipboard_safe()
                @test !clip.safe_for_text_inject
                @test clip.mime_types == ["image/png"]

                cap = Api.eye_capture(; out_path = "/tmp/cap.png", raw = true, mode = :fullscreen, redact_rects = [(1, 2, 3, 4)])
                @test cap.sha256 == valid_sha
                @test cap.redacted_count == 1
                @test Api.eye_last_capture_sha256() == valid_sha
                @test "--redact" in seen_args[end]
                @test "1,2,3,4" in seen_args[end]

                # Even after caching last SHA, missing capture_sha256 on eye_act stays fail-closed!
                prev_calls = sidecar_calls[]
                r_missing_after_cap = Api.eye_act(:click; x = 1, y = 2, capture_sha256 = "", confirm = :dry_run)
                @test r_missing_after_cap.status == "DENIED_NO_OBSERVATION"
                @test sidecar_calls[] == prev_calls

                tr = Api.eye_tree(; app = "firefox", max_depth = 2, max_nodes = 16)
                @test tr.a11y_enabled
                @test length(tr.nodes) == 1
                @test tr.nodes[1].name == "Render"
                @test !tr.nodes[1].sensitive

                # Concise single-line Base.show for all 7 structs
                shows = String[
                    sprint(show, st),
                    sprint(show, cap),
                    sprint(show, tr.nodes[1]),
                    sprint(show, tr),
                    sprint(show, EyeDiffResult(1500, 2_073_600, 0.0723, (100, 200, 50, 30), 2.1)),
                    sprint(show, clip),
                    sprint(show, r_dry),
                ]
                @test all(s -> !occursin('\n', s) && !isempty(s), shows)
                @test occursin("EyeStatus(", shows[1])
                @test occursin("EyeCaptureResult(", shows[2])
                @test occursin("EyeNode(", shows[3])
                @test occursin("EyeTreeResult(", shows[4])
                @test occursin("EyeDiffResult(", shows[5])
                @test occursin("EyeClipboardStatus(", shows[6])
                @test occursin("EyeActionReceipt(", shows[7])
            end
        end
    end

    @testset "Api.lab(\"eye\") discovery" begin
        card = Api.lab("eye")
        @test occursin("eye_capture", card)
        @test occursin("eye_diff", card)
        @test occursin("eye_act", card)
        card_all = Api.lab("eye"; limit = 20)
        @test occursin("eye_status", card_all)
        @test occursin("eye_tree", card_all)
        @test occursin("eye_find", Api.lab(:eye_find))
    end
end
