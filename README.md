# Palette

Stateless bash agents waste turns cold-starting runtimes, grepping blind, and drowning in 60 KB compiler logs. **Palette** gives any MCP coding agent a persistent native workbench with four core subsystems—**Time Machine** (hot state & cross-version revival), **X-Ray** (compiler IR & C-ABI fuzzing), **Pharos** (polyglot code graph), and **Phidra** (Proof Ghidra for Lean 4 & formal verification)—powered by a supervised Rust + Julia kernel with **only 2 lightweight Julia dependencies** (`JSON` and `PrecompileTools`). It's not 'Bash but Julia', it's a force multiplier that lets current released frontier models tackle something as difficult as frontier math (see Absolute Shtuka reverse engineering below) cutting hallucinated and vacuous proofs, with kernel receipts.

## Before vs. After

**Stateless bash agent (4+ turns, ~60s):** `grep -rn` across the repo, dump 500 lines into context, edit blindly, cold-boot the runtime (`~30–45s`), parse wall-of-text logs, repeat.

**One warm Palette turn (`< 50 ms`):**

```julia
# 1. Jump straight to the symbol or slice only its AST body (no 400-line file dumps)
Api.slice("src/digest.jl", "strip_ansi")

# 2. Atomic patch with 3.5 ms inline static-lint / compiler feedback
Api.patch_file("src/digest.jl", old_fn, new_fn)
# => [nlsp] digest.jl: 0e/0w (3.5 ms)

# 3. Compiler IR x-ray: verify concrete types and 0 B allocations
Api.xray(Palette.strip_ansi, "clean build log line")
# => (ret_type = String, is_concrete = true, n_any = 0, cold_throw_any = 0, alloc_bytes = 0)

# 4. Differential oracle fuzz across 200,000 inputs (or direct ccall to Rust/C .so)
Api.compare(ref_strip_ansi, Palette.strip_ansi, fuzz_inputs)
# => (bit_exact = true, n_checked = 200000, first_diff = nothing, speedup_x = 3.2)
```

## Phidra — Proof Ghidra for Lean 4 & Formal Verification

When AI agents work on large Lean 4 repositories, two failure modes burn hours: compiling recurring Lean/Mathlib footguns on slow remote builders, and producing **0-sorry proofs that silently decouple from the target theorem** (trivial `Unit`/`Fin 1` witnesses, constant zero records, or missing transitive imports). **Phidra** ships built-in to Palette with no Lean toolchain or heavy parser dependencies:

```julia
# 1. Index an entire Lean 4 codebase iteratively at default 8 MiB stack (Mathlib: 9,112/9,112 files, 260,538 decls)
g = Api.lean_codegraph("path/to/lean_repo"; include_bodies=false, cache_path="graph.jls")

# 2. Extract exact topological cone(targets) \ cone(done), split into <=1,500L parallel buckets + Rosetta renames
bp = Api.lean_extract_cone(g, ["MyProj.MainTheorem"]; subtract=["MyProj.Foundation"], renames_tsv="renames.tsv")

# 3. Catch recurring Lean 4.34 / Mathlib footguns locally in milliseconds before remote builds
pf = Api.lean_preflight("src/")

# 4. Anti-decoupling & anti-stub gate: verify transitive imports, shared carrier anchors, and non-vacuous witnesses
sa = Api.lean_seam_audit("src/"; targets=["MyProj.Bridge"], require_imports=["MyProj.Core"], require_anchors=["MainCarrier"])

# 5. Collapse 56–70 KB `lake build` cascades into a <=2 KB root-cause table (39.7x–65.8x compression)
println(Api.digest_lean_errors(read("lake_build.log", String)))

# 6. Verify single-line and wrapped multi-line `#print axioms` receipts against {propext, Classical.choice, Quot.sound}
ax = Api.lean_verify_axioms_log(read("axioms.log", String); require_theorems=["MyProj.mainTheorem"])
```

**Measured receipts:** `9,112/9,112` Mathlib modules (`260,538` declarations) indexed in `49–73 s` at default `8 MiB` stack (`0` stack overflows) · `4.65 s` cone extraction with Rosetta renames (`< 0.5 s` on a warm graph; `2.8×–3.4×` end-to-end `.jls` reload with SHA-256 invalidation on native NVMe) · `180 ms` decoupled-stub catch · `39.7×–65.8×` Lean build-log compression · only 2 Julia registry dependencies (`JSON`, `PrecompileTools`).

**What Phidra Does Not Replace:** Lean's kernel checks logical validity; Phidra does not replace `lake build` or kernel type-checking—it is the microscope and static/graph X-ray that keeps agents from wasting remote builds or shipping vacuous, decoupled 0-sorry stubs.

Try the self-contained 60-second terminal demo (no Lean toolchain required):

```sh
julia --project=. examples/phidra_demo.jl
```

## Ultravisor — Desktop Vision & Governed Wayland Control

**Ultravisor** (`Api.eye_*`) adds a standalone, opt-in Rust sidecar (`runtime/eye`, zero new dependencies in core `Project.toml` or `runtime/host/Cargo.toml`) for Linux Wayland (`KDE Plasma 6` / `wlroots`) desktop observation and fail-closed input control:

```julia
# 1. Inspect backends & safety mode (M1_READ_ONLY by default)
Api.eye_status()

# 2. Capture fullscreen PNG + raw RGBA + labeled HUD coordinate grid
cap = Api.eye_capture(raw=true, grid_out="captures/screen_grid.png", grid_step=100)

# 3. Zero-alloc 1920x1080 RGBA pixel diff over stdlib Mmap (< 5 ms warm, 0 B kernel alloc)
diff = Api.eye_diff(cap1, cap2; threshold=8)

# 4. List & focus KWin 6 windows, inspect AT-SPI2 widgets, and dispatch Observe-First guarded actions
wins = Api.eye_windows()
Api.eye_act(:click; x=460, y=320, capture_sha256=cap.sha256, reason="Click Render", confirm=:dry_run)
```

- **Fail-closed safety model:** M1 Read-Only by default (writes require both `armed=true` and `PALETTE_EYE_WRITES=1`), Observe-First 64-hex `capture_sha256` gating, process-held one-time session lease consent (`kdialog`/`zenity` — never trusted from request payloads alone), instant file kill switch (`~/.local/share/palette/eye.stop`), clipboard MIME guard, per-user `0700` data-directory confinement (`~/.local/share/palette/eye`) with `O_EXCL`/`0600` temp scripts, captures, and JSONL ledgers, and a strictly human-owned read-only policy file (`~/.local/share/palette/eye_policy.toml`) enforcing `kwallet`/`keepass`/`1password`/`bitwarden`/`polkit`/`pinentry`/`gpg-agent` deny rules against resolved focus targets and active windows while surfacing informational caveat suggestions without ever auto-granting permissions.
- **Current platform boundary:** Ships for **Linux Wayland** (`KDE Plasma 6` via `spectacle` + KWin 6 + `org.freedesktop.portal.RemoteDesktop`, plus `wlroots` via `grim`). Native Windows and macOS capture/input backends are not yet implemented.

## Why you want your agents using Palette

- **Time Machine (persistent hot memory & cross-version revival):** Bindings, compiled methods, loaded weights (`Api.pin`, `Api.bind_mmap`, `@ephemeral`), and workspace state survive across turns and process restarts—no more 45-second cold starts.
- **Pharos (polyglot code graph & tight-beam reads):** Indexes `Julia`, `Rust`, `C/C++`, `CUDA` (`.c`, `.h`, `.cu`, `.cuh`, `.hpp`), `WGSL`, `Python`, and `Lean 4` (`1,665` C/CUDA SDK headers indexed in `1.06s` warm) with incremental SHA-256 refresh, AST API diffs (`Pharos.diff_api`), bounded symlink-safe search (`Api.find_text`, `Api.find_files`), ETag-style AST symbol slicing (`Api.slice`), and delta-only MCP envelopes (`view="compact"`).
- **X-Ray (inline co-compiler feedback & C/Rust ABI fuzzing):** `Api.patch_file` validates syntax before touching disk, refreshes `Pharos`, and prints a `3.5 ms` `[nlsp]` diagnostic footer for Julia (with opt-in `cargo`/`rustc`/`cc`/`ruff` footers for Rust, C, and Python). Call compiled `.so`/`.dll` kernels directly via `ccall` + `Api.compare` across hundreds of thousands of inputs in milliseconds, and inspect type stability and heap allocations in one line (`Api.xray`, `Api.preflight`).
- **Phidra (Lean 4 proof-graph reverse engineering & seam gates):** Iterative proof-graph indexer (`Api.lean_codegraph`), topological set-diff blueprint extractor (`Api.lean_extract_cone`), static Lean preflight (`Api.lean_preflight`), anti-decoupling seam audit (`Api.lean_seam_audit`), multiline-safe `#print axioms` log verifier (`Api.lean_verify_axioms_log`), and build-log digester (`Api.digest_lean_errors`).
- **Ultravisor (opt-in Linux Wayland desktop vision & governed control):** Standalone `palette-eye` sidecar (`runtime/eye`, `Api.eye_*`) with pure-Julia zero-alloc 1080p RGBA diff (`Api.eye_diff`), labeled HUD coordinate grids (`Api.eye_grid`), KWin 6 window listing/focus (`Api.eye_windows`, `Api.eye_focus`), AT-SPI2 widget search (`Api.eye_tree`, `Api.eye_find`), M1 Read-Only default + process-held session lease + `eye.stop` kill switch + `0700`/`0600` data-dir confinement + human-owned `eye_policy.toml` resolved/active-window deny enforcement.
- **Isolated worktree sandboxes & live host guardrails:** Spin up disposable worktree environments (`Api.sandbox_env`), hot-reload modules without restarting (`Api.reinclude_module!`, `Api.reload_methods!`), and enforce live memory/swap budgets (`Api.sys_pulse`, `Api.mem_guard`, `Api.gate_receipt`).
- **Supervised Rust daemon & opt-in Bubblewrap sandbox:** Bounded output (`FdWriter`), whole-call parsing, single-writer lease isolation, race-free socket binding, automatic crash revival with explicit `restored`/`rebuilt`/`stale`/`lost` receipts, and `--mode sandbox` for OS-isolated Linux execution.

## Proof of Work

**[Shtuka-Crucible](https://github.com/Orcein-Labs/Shtuka-Crucible)** — a 2 day multi-agent research sprint run in `Palette` on a 2014 Xeon E5-2699 v3 against an active frontier arithmetic-geometry programme (`CP-121`), improving its mixed-packet constant from `4/3` to `1.796367` (relative to upstream `CP-121-P`/`CP-121-T`), proving an equal-width bin-orthogonal witness barrier (`<= 1.877295 < 2`), and proving a 6-line Hilbert-free obstruction to single-subspace modular-lattice models, consistent with the released 14.5M-line Lean proof's continuous filtrations. Zero external dependencies; clone and verify all three Julia certificates in ~75 seconds.

## Install

Linux or WSL2 on Windows (installs Julia if needed, the Rust host, and hooks into Claude Code, Codex, Grok, and Antigravity):

```sh
curl -fsSL https://github.com/Orcein-Labs/Palette/releases/latest/download/install.sh | sh
```

Windows (PowerShell / cmd — provisions WSL2 Ubuntu and connects Claude Desktop):

```powershell
powershell -c "iex ((New-Object Net.WebClient).DownloadString('https://github.com/Orcein-Labs/Palette/releases/latest/download/install.ps1'))"
```

Or use the Julia package directly (tested on **Julia 1.12.6** and **Julia 1.13.5**):

```sh
julia --project=. -e 'using Pkg; Pkg.instantiate()'
julia --project=. -e 'using Palette; execute(ExecuteCode("x = 41")); println(execute(ExecuteCode("x + 1")).result.data)'
```

Pass `PALETTE_MODE=sandbox` or `--mode sandbox` for Bubblewrap isolation. Release assets also include `Palette-ChatGPT.zip`, `Palette-Claude.zip`, and `Palette-Claude.mcpb`.

## Verify from source

```sh
julia --project=. scripts/run_sharded_tests.jl 2
cargo test --manifest-path runtime/host/Cargo.toml --locked
node runtime/scripts/check-test-policy.mjs
```

## Documentation

[Field Report (v1.2.0)](docs/FIELD_REPORT.md) · [Operator API & Shell Doors](runtime/docs/operator.md) · [Installation & MCP](runtime/docs/install.md) · [Workspaces & Patches](runtime/docs/workspaces.md) · [Authority Boundaries](runtime/docs/authority.md) · [Server Deployment](runtime/docs/server.md) · [Contributing](.github/CONTRIBUTING.md) · [Security](.github/SECURITY.md)

## License

**AGPL-3.0-only** for open-source and personal use. Inherited MIT notices remain preserved. See [LICENSE](LICENSE) and [license boundaries](runtime/licenses/README.md).

Commercial dual-licensing for proprietary embedding, internal hosted agent fleets, and governed multi-agent deployments is available from [Orcein Labs](https://orceinlabs.com) (`latentcollapse@gmail.com`).
