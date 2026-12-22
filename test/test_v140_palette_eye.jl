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
                    grid_idx = findfirst(==("--grid-out"), args)
                    grid_path = (grid_idx !== nothing && grid_idx < length(args)) ? args[grid_idx + 1] : ""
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
                        "grid_path" => grid_path,
                    ))
                elseif cmd == "windows"
                    return JSON.json(Dict{String, Any}(
                        "ok" => true,
                        "windows" => [
                            Dict{String, Any}(
                                "id" => "{win-001}",
                                "caption" => "Palette Terminal",
                                "resource_class" => "org.kde.konsole",
                                "resource_name" => "konsole",
                                "x" => 100,
                                "y" => 80,
                                "w" => 1200,
                                "h" => 720,
                                "active" => true,
                                "minimized" => false,
                            ),
                            Dict{String, Any}(
                                "id" => "{win-002}",
                                "caption" => "Firefox",
                                "resource_class" => "firefox",
                                "resource_name" => "Navigator",
                                "x" => 0,
                                "y" => 0,
                                "w" => 1920,
                                "h" => 1080,
                                "active" => false,
                                "minimized" => true,
                            ),
                        ],
                        "elapsed_ms" => 4.2,
                    ))
                elseif cmd == "grid"
                    out_idx = findfirst(==("--out"), args)
                    step_idx = findfirst(==("--step"), args)
                    out_val = (out_idx !== nothing && out_idx < length(args)) ? args[out_idx + 1] : ""
                    step_val = (step_idx !== nothing && step_idx < length(args)) ? parse(Int, args[step_idx + 1]) : 100
                    return JSON.json(Dict{String, Any}(
                        "ok" => true,
                        "path" => out_val,
                        "width" => 1920,
                        "height" => 1080,
                        "step" => step_val,
                        "elapsed_ms" => 18.5,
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
                @test cap.grid_path == ""
                @test Api.eye_last_capture_sha256() == valid_sha
                @test "--redact" in seen_args[end]
                @test "1,2,3,4" in seen_args[end]
                @test !("--grid-out" in seen_args[end])

                cap_grid = Api.eye_capture(; out_path = "/tmp/cap.png", raw = false, grid_out = "/tmp/cap_g.png", grid_step = 150)
                @test cap_grid.grid_path == "/tmp/cap_g.png"
                @test "--grid-out" in seen_args[end]
                @test "/tmp/cap_g.png" in seen_args[end]
                @test "--grid-step" in seen_args[end]
                @test "150" in seen_args[end]
                @test_throws ArgumentError Api.eye_capture(; grid_step = 0)

                # eye_grid (String and EyeCaptureResult methods)
                gr_default = Api.eye_grid("/tmp/cap.png")
                @test gr_default isa EyeGridResult
                @test gr_default.path == "/tmp/cap_grid.png"
                @test gr_default.width == 1920 && gr_default.height == 1080
                @test gr_default.step == 100
                @test seen_args[end] == ["grid", "--in", "/tmp/cap.png", "--out", "/tmp/cap_grid.png", "--step", "100"]

                gr_cap = Api.eye_grid(cap; out_path = "/tmp/custom_grid.png", step = 200)
                @test gr_cap.path == "/tmp/custom_grid.png"
                @test gr_cap.step == 200
                @test seen_args[end] == ["grid", "--in", "/tmp/cap.png", "--out", "/tmp/custom_grid.png", "--step", "200"]
                @test_throws ArgumentError Api.eye_grid(""; out_path = "/tmp/x.png")
                @test_throws ArgumentError Api.eye_grid("/tmp/cap.png"; step = 0)

                # eye_windows round-trip
                wins = Api.eye_windows()
                @test wins isa EyeWindowsResult
                @test length(wins.windows) == 2
                @test wins.windows[1] isa EyeWindow
                @test wins.windows[1].id == "{win-001}"
                @test wins.windows[1].caption == "Palette Terminal"
                @test wins.windows[1].resource_class == "org.kde.konsole"
                @test wins.windows[1].resource_name == "konsole"
                @test (wins.windows[1].x, wins.windows[1].y, wins.windows[1].w, wins.windows[1].h) == (100, 80, 1200, 720)
                @test wins.windows[1].active
                @test !wins.windows[1].minimized
                @test !wins.windows[2].active
                @test wins.windows[2].minimized
                @test seen_args[end] == ["windows"]

                # eye_focus inherits all fail-closed safety rails
                prev_calls = sidecar_calls[]
                rf_ro = Api.eye_focus("Firefox"; capture_sha256 = valid_sha, armed = false, confirm = :kdialog)
                @test !rf_ro.ok
                @test rf_ro.status == "DENIED_READ_ONLY"
                @test rf_ro.kind === :focus
                @test !rf_ro.executed
                @test sidecar_calls[] == prev_calls

                rf_nosha = Api.eye_focus("Firefox"; capture_sha256 = "", confirm = :dry_run)
                @test !rf_nosha.ok
                @test rf_nosha.status == "DENIED_NO_OBSERVATION"
                @test rf_nosha.kind === :focus
                @test !rf_nosha.executed
                @test sidecar_calls[] == prev_calls

                rf_dry = Api.eye_focus("Firefox"; capture_sha256 = valid_sha, confirm = :dry_run)
                @test rf_dry.ok
                @test rf_dry.status == "DRY_RUN"
                @test rf_dry.kind === :focus
                @test !rf_dry.executed
                @test sidecar_calls[] == prev_calls + 1
                focus_req = JSON.parse(seen_stdin[end])
                @test focus_req["kind"] == "focus"
                @test focus_req["text"] == "Firefox"
                @test focus_req["reason"] == "Focus window matching 'Firefox'"
                @test focus_req["confirm_mode"] == "dry_run"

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

                # Concise single-line Base.show for all 10 structs
                shows = String[
                    sprint(show, st),
                    sprint(show, cap),
                    sprint(show, tr.nodes[1]),
                    sprint(show, tr),
                    sprint(show, wins.windows[1]),
                    sprint(show, wins),
                    sprint(show, gr_default),
                    sprint(show, EyeDiffResult(1500, 2_073_600, 0.0723, (100, 200, 50, 30), 2.1)),
                    sprint(show, clip),
                    sprint(show, r_dry),
                ]
                @test all(s -> !occursin('\n', s) && !isempty(s), shows)
                @test occursin("EyeStatus(", shows[1])
                @test occursin("EyeCaptureResult(", shows[2])
                @test occursin("EyeNode(", shows[3])
                @test occursin("EyeTreeResult(", shows[4])
                @test occursin("EyeWindow(", shows[5])
                @test occursin("EyeWindowsResult(", shows[6])
                @test occursin("EyeGridResult(", shows[7])
                @test occursin("EyeDiffResult(", shows[8])
                @test occursin("EyeClipboardStatus(", shows[9])
                @test occursin("EyeActionReceipt(", shows[10])
                @test occursin("grid=", sprint(show, cap_grid))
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
        @test occursin("eye_windows", card_all)
        @test occursin("eye_focus", card_all)
        @test occursin("eye_grid", card_all)
        @test occursin("eye_find", Api.lab(:eye_find))
        @test occursin("eye_windows", Api.lab(:eye_windows))
        @test occursin("eye_focus", Api.lab(:eye_focus))
        @test occursin("eye_grid", Api.lab(:eye_grid))
    end

    @testset "Live palette-eye binary daemon integration (dry_run, zero clicks/popups)" begin
        eye_bin = Palette._eye_bin_path()
        if isfile(eye_bin)
            function _eye_test_crc32(bytes::Vector{UInt8})::UInt32
                c = UInt32(0xffffffff)
                for b in bytes
                    c ⊻= UInt32(b)
                    for _ in 1:8
                        c = (c & UInt32(1)) != UInt32(0) ? ((c >> 1) ⊻ UInt32(0xedb88320)) : (c >> 1)
                    end
                end
                return c ⊻ UInt32(0xffffffff)
            end

            function _eye_test_adler32(bytes::Vector{UInt8})::UInt32
                s1 = UInt32(1)
                s2 = UInt32(0)
                for b in bytes
                    s1 = (s1 + UInt32(b)) % UInt32(65521)
                    s2 = (s2 + s1) % UInt32(65521)
                end
                return (s2 << 16) | s1
            end

            function _eye_test_chunk!(io::IOBuffer, tag::String, data::Vector{UInt8})::Nothing
                write(io, hton(UInt32(length(data))))
                body = vcat(Vector{UInt8}(codeunits(tag)), data)
                write(io, body)
                write(io, hton(_eye_test_crc32(body)))
                return nothing
            end

            function _eye_test_tiny_png(w::Int, h::Int)::Vector{UInt8}
                io = IOBuffer()
                write(io, UInt8[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])
                ihdr = IOBuffer()
                write(ihdr, hton(UInt32(w)), hton(UInt32(h)), UInt8[8, 6, 0, 0, 0])
                _eye_test_chunk!(io, "IHDR", take!(ihdr))
                raw = UInt8[]
                sizehint!(raw, h * (1 + 4 * w))
                for _ in 1:h
                    push!(raw, 0x00)
                    for _ in 1:w
                        push!(raw, 0x20, 0x30, 0x40, 0xff)
                    end
                end
                z = IOBuffer()
                write(z, UInt8[0x78, 0x01])
                n = UInt16(length(raw))
                write(z, UInt8(0x01), htol(n), htol(~n), raw, hton(_eye_test_adler32(raw)))
                _eye_test_chunk!(io, "IDAT", take!(z))
                _eye_test_chunk!(io, "IEND", UInt8[])
                return take!(io)
            end

            mktempdir() do tmp
                ledger = joinpath(tmp, "live_ledger.jsonl")
                in_png = joinpath(tmp, "tiny.png")
                out_grid = joinpath(tmp, "tiny_grid.png")
                policy_absent = joinpath(tmp, "no_such_policy.toml")
                write(in_png, _eye_test_tiny_png(32, 32))
                valid_sha = "a"^64

                prev_runner = Palette._EYE_RUNNER[]
                Palette._EYE_RUNNER[] = nothing
                try
                    withenv(
                        "PALETTE_EYE_WRITES" => "0",
                        "PALETTE_EYE_POLICY_PATH" => policy_absent,
                        "PALETTE_EYE_DATA_DIR" => tmp,
                    ) do
                        @test Api.eye_connect!(; armed = false, confirm = :dry_run, ledger_path = ledger)

                        # 1. status & clipboard_safe over live daemon
                        st = Api.eye_status()
                        @test st isa EyeStatus
                        @test st.mode === :M1_READ_ONLY
                        @test !st.writes_armed

                        clip = Api.eye_clipboard_safe()
                        @test clip isa EyeClipboardStatus

                        # 2. grid over live daemon on synthetic 32x32 PNG (confined inside PALETTE_EYE_DATA_DIR)
                        gr = Api.eye_grid(in_png; out_path = out_grid, step = 16)
                        @test gr isa EyeGridResult
                        @test isfile(out_grid)
                        @test gr.width == 32 && gr.height == 32
                        @test gr.step == 25

                        # 3. dry_run actions (click, hotkey, focus) over live daemon
                        rc = Api.eye_act(:click; x = 120, y = 240, capture_sha256 = valid_sha, reason = "live daemon click", confirm = :dry_run)
                        @test rc.ok && rc.status == "DRY_RUN" && !rc.executed && rc.kind === :click

                        rh = Api.eye_act(:hotkey; keys = "ctrl+l", capture_sha256 = valid_sha, reason = "live daemon hotkey", confirm = :dry_run)
                        @test rh.ok && rh.status == "DRY_RUN" && !rh.executed && rh.kind === :hotkey

                        rf = Api.eye_focus("konsole"; capture_sha256 = valid_sha, reason = "live daemon focus", confirm = :dry_run)
                        @test rf.ok && rf.status == "DRY_RUN" && !rf.executed && rf.kind === :focus

                        # 4. Fail-closed refusals (DENIED_READ_ONLY, DENIED_NO_OBSERVATION, DENIED_POLICY_APP, DENIED_PATH_OUTSIDE_DATA_DIR)
                        r_ro = Api.eye_act(:click; x = 10, y = 10, capture_sha256 = valid_sha, armed = false, confirm = :kdialog)
                        @test !r_ro.ok && r_ro.status == "DENIED_READ_ONLY" && !r_ro.executed

                        r_nosha = Api.eye_act(:click; x = 10, y = 10, capture_sha256 = "bad", confirm = :dry_run)
                        @test !r_nosha.ok && r_nosha.status == "DENIED_NO_OBSERVATION" && !r_nosha.executed

                        r_pol = Api.eye_act(:click; x = 10, y = 10, capture_sha256 = valid_sha, target_app = "kwallet", reason = "blocked app", confirm = :dry_run)
                        @test !r_pol.ok && r_pol.status == "DENIED_POLICY_APP" && !r_pol.executed

                        r_esc = Api.eye_act(:click; x = 10, y = 10, capture_sha256 = valid_sha, reason = "escape ledger", confirm = :dry_run, ledger_path = "/tmp/palette_eye_escape_test.jsonl")
                        @test !r_esc.ok && r_esc.status == "DENIED_PATH_OUTSIDE_DATA_DIR" && !r_esc.executed
                        @test !isfile("/tmp/palette_eye_escape_test.jsonl")

                        # 5. JSONL ledger captured all 4 confined daemon-dispatched attempts cleanly
                        @test isfile(ledger)
                        lines = filter(l -> !isempty(strip(l)), readlines(ledger))
                        @test length(lines) == 4
                        parsed_statuses = String[String(JSON.parse(l)["status"]) for l in lines]
                        @test parsed_statuses == ["DRY_RUN", "DRY_RUN", "DRY_RUN", "DENIED_POLICY_APP"]

                        # 6. F9: Real compiled-binary NO-DAEMON CLI path (`pipeline(ignorestatus(cmd); ...)`)
                        Api.eye_disconnect!()
                        st_cli = Api.eye_status()
                        @test st_cli isa EyeStatus
                        @test st_cli.mode === :M1_READ_ONLY

                        clip_cli = Api.eye_clipboard_safe()
                        @test clip_cli isa EyeClipboardStatus

                        out_grid_cli = joinpath(tmp, "tiny_grid_cli.png")
                        gr_cli = Api.eye_grid(in_png; out_path = out_grid_cli, step = 16)
                        @test gr_cli isa EyeGridResult
                        @test isfile(out_grid_cli)
                        @test gr_cli.width == 32 && gr_cli.height == 32

                        rc_cli = Api.eye_act(:click; x = 42, y = 84, capture_sha256 = valid_sha, reason = "no-daemon cli click", confirm = :dry_run)
                        @test rc_cli.ok && rc_cli.status == "DRY_RUN" && !rc_cli.executed && rc_cli.kind === :click
                    end

                    # 7. S1: One-shot no-daemon CLI + unarmed serve --confirm-mode session NEVER bypass session lease!
                    empty_bin_dir = joinpath(tmp, "empty_path")
                    mkpath(empty_bin_dir)
                    withenv(
                        "PALETTE_EYE_WRITES" => "1",
                        "PALETTE_EYE_POLICY_PATH" => policy_absent,
                        "PALETTE_EYE_DATA_DIR" => tmp,
                        "PATH" => empty_bin_dir,
                    ) do
                        Api.eye_disconnect!()
                        r_s1_cli = Api.eye_act(:click; x = 10, y = 20, capture_sha256 = valid_sha, reason = "s1 one-shot probe", armed = true, confirm = :session)
                        @test !r_s1_cli.ok && r_s1_cli.status == "DENIED_BY_USER" && !r_s1_cli.executed

                        @test Api.eye_connect!(; armed = false, confirm = :session)
                        r_s1_srv = Api.eye_act(:click; x = 10, y = 20, capture_sha256 = valid_sha, reason = "s1 unarmed serve probe", armed = true, confirm = :session)
                        @test !r_s1_srv.ok && r_s1_srv.status == "DENIED_BY_USER" && !r_s1_srv.executed
                        Api.eye_disconnect!()
                    end
                finally
                    Api.eye_disconnect!()
                    Palette._EYE_RUNNER[] = prev_runner
                end
            end
        else
            # Non-tautological fallback when optional sidecar binary is not built:
            # verify fail-closed error on missing binary path.
            withenv("PALETTE_EYE_BIN" => "/nonexistent/palette-eye-missing-bin") do
                @test_throws ErrorException Api.eye_connect!(; confirm = :dry_run)
            end
        end
    end
end
