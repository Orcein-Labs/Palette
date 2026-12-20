# Palette

Stateless bash agents waste turns cold-starting runtimes, grepping blind, and guessing. **Palette** gives any MCP coding agent a persistent native workbench, a polyglot code graph (`Julia`, `Rust`, `C/C++`, `CUDA`, `Python`), a compiler IR x-ray, and a zero-overhead C-ABI differential fuzzer—powered by a supervised Rust + Julia kernel. It's not 'Bash but Julia', it's a force multiplier that lets current released frontier models tackle something as difficult as frontier math (see Absolute Shtuka reverse engineering below) without hallucinating or sandbagging.

## Before vs. After

**Stateless bash agent (4+ turns, ~60s):** `grep -rn` across the repo, dump 500 lines into context, edit blindly, cold-boot the runtime (`~30–45s`), parse wall-of-text logs, repeat.

**One warm Palette turn (`< 50 ms`):**

```julia
# 1. Jump straight to the symbol (no blind grep)
Api.definitions("strip_ansi")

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

## Why you want your agents using Palette

- **Persistent hot memory & verified cross-version revival:** Bindings, compiled methods, loaded weights (`Api.pin`, `Api.bind_mmap`, `@ephemeral`), and workspace state survive across turns and process restarts—no more 45-second cold starts.
- **Polyglot `Pharos` code graph:** Indexes `Julia`, `Rust`, `C/C++`, `CUDA` (`.c`, `.h`, `.cu`, `.cuh`, `.hpp`), `WGSL`, and `Python` (`1,665` C/CUDA SDK headers indexed in `1.06s` warm) with incremental SHA-256 refresh and AST API diffs (`Pharos.diff_api`).
- **Inline co-compiler feedback on every edit:** `Api.patch_file` validates syntax before touching disk, refreshes `Pharos`, and prints a `3.5 ms` `[nlsp]` diagnostic footer for Julia—with opt-in `cargo`/`rustc`/`cc`/`ruff` footers for Rust, C, and Python.
- **Zero-overhead C/Rust ABI fuzzing & compiler x-ray:** Call compiled `.so`/`.dll` kernels directly via `ccall` + `Api.compare` across hundreds of thousands of inputs in milliseconds, and inspect type stability, cold-throw paths, and heap allocations in one line (`Api.xray`, `Api.preflight`).
- **Isolated worktree sandboxes & live host guardrails:** Spin up disposable worktree environments (`Api.sandbox_env`), hot-reload modules without restarting (`Api.reinclude_module!`, `Api.reload_methods!`), and enforce live memory/swap budgets (`Api.sys_pulse`, `Api.mem_guard`, `Api.gate_receipt`).
- **Supervised Rust daemon & opt-in Bubblewrap sandbox:** Bounded output (`FdWriter`), whole-call parsing, automatic crash revival with explicit `restored`/`rebuilt`/`stale`/`lost` receipts, and `--mode sandbox` for OS-isolated Linux execution.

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

[Field Report (v1.2.0)](docs/FIELD_REPORT.md) · [Operator API & Shell Doors](runtime/docs/operator.md) · [Installation & MCP](runtime/docs/install.md) · [Workspaces & Patches](runtime/docs/workspaces.md) · [Authority Boundaries](runtime/docs/authority.md) · [Server Deployment](runtime/docs/server.md) · [Operator Briefing](docs/brain-blast.md) · [Contributing](.github/CONTRIBUTING.md) · [Security](.github/SECURITY.md)

## License

**AGPL-3.0-only**. Inherited MIT notices remain preserved. See [LICENSE](LICENSE) and [license boundaries](runtime/licenses/README.md).
