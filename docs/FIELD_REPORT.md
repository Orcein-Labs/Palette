# Palette v1.2.0 Field Report: Persistent Native Workbenches Under Multi-Agent Load

**Updated:** 2026-12-17 (covers `v1.0.0` $\to$ `v1.2.0`, verified on **Julia 1.12.6** and **Julia 1.13.5**)

> [!IMPORTANT]
> From inside a coding agent's context window, the sharpest bottleneck in systems R&D is **epistemic cost per question**. When asking *"why did this kernel allocate, or why did this logit flip on sample #314?"* costs a 45-second cold boot plus throwaway CLI boilerplate, agents ration questions and start **guessing**. When the same question takes **23 milliseconds** in a warm, persistent workbench, guessing stops—every hypothesis is tested before production code is touched.

---

## 1. Verified `v1.1.7 -> v1.2.0` Engineering Receipts

Every number below comes from direct local or isolated `gate-box` runs (zero estimates, zero synthetic benchmarks):

| Capability | Measured Receipt | Environment / Proof |
| :--- | :--- | :--- |
| **Dual-version Julia & Rust test parity** | **`3,842 / 3,842` Julia + `319 / 319` Rust PASS** (`0` fail, `0` error) | Verified in offline `gate-box` on **Julia `1.12.6`** (`3,842/3,842`), **Julia `1.13.5`** (`3,842/3,842`, `LLVM 20.1.8`), and **Rust `cargo 1.97.1`** (`319/319` `--offline --locked`), with **`2%–42%`** Julia speedup on `1.13.5`. |
| **Polyglot C / CUDA indexing (`Pharos`)** | **`1,665` SDK headers in `1.06s` warm** (`0` errors) | Frozen corpus of `1,665` real C/C++/CUDA headers (`cuda.h`, `vulkan_core.h`, Julia artifact headers): `27,756` definitions extracted, byte-identical output on `1.12.6` and `1.13.5`; pathological 48 KB malformed lines complete in `<= 0.13s`. |
| **Inline co-compiler patch footer** | **`3.5 ms`** warm per `Api.patch_file` | `[nlsp] file.jl: 0e/0w` or `0e/1w — first: NLSP-S0009 L3` printed automatically on edit without burning an extra agent turn; isolated `Base.require` loading guarantees `0` `Main` export collisions. |
| **Zero-alloc pure-Julia `strip_ansi`** | **`200,000`-case `0`-diff fuzz**; **`3.2×`–`5.97×`** faster | Differential fuzz against PCRE regex across `200,000` mixed/malformed/invalid-UTF-8 inputs (`0` mismatches, `0` throws); **`0 B` allocated** on clean strings (`1.0 µs` $\to$ `0.2 µs`). |
| **Zero-overhead Rust/C FFI oracle fuzzing** | **`15.2–20.1 Mv/s`** CPU; **`0.0`** max diff on `7/8` meshes | Direct `ccall` into compiled Rust `cdylib` (`libtetcage.so`) from inside Palette against a Julia `Float64` oracle across a full 3D mesh corpus—zero IPC serialization overhead. |
| **Hot-RAM neural forensics** | **`45s` $\to$ `23 ms`** per counterfactual query (**`>1,900×`**) | Keeping a 150M-parameter encoder + NLI verifier + `K=3` trained heads hot in RAM via `Api.pin` (`0 B` snapshot cost) enabled `1,728`-point sweeps in `1.4s–3.8s` and `400 ms` hypothesis falsification before committing to 1-hour training runs. |

---

## 2. The Structural Shift: Cold-Start CLI vs. Persistent Workbench

```mermaid
flowchart LR
    subgraph ColdLoop["Stateless Bash / Cold CLI Agent"]
        A1["Grep blind & read logs"] --> A2["Guess root cause"]
        A2 --> A3["Edit file & cold-boot (~45s)"]
        A3 --> A4["Parse wall of stdout"]
        A4 --> A1
    end

    subgraph PaletteLoop["Palette Persistent Workbench"]
        B1["Hot RAM + Pharos code graph"] --> B2["23 ms probe / 3.5 ms inline lint"]
        B2 --> B3["Api.xray (0 B alloc, concrete IR)"]
        B3 --> B4["Api.compare / ccall differential oracle"]
        B4 --> B5["Single verified commit"]
    end
```

| Workflow Operation | Stateless Bash / Cold CLI | Palette Persistent Workbench | Measured Impact |
| :--- | :--- | :--- | :--- |
| **Load neural weights + JIT** | `38s – 52s` *every script* | `0.001 ms` (`Api.pin` / `Api.bind_mmap`) | **$>30,000\times$** after call 1 |
| **Minimal-pair activation / logit diff** | `~45s` (write script, boot, load) | **`18 ms – 40 ms`** | Replaces guessing with attribution |
| **Falsify a bad model or kernel hypothesis** | `50+ min` (full retrain/rebuild) | **`400 ms – 2s`** on resident weights | Kills dead ends before compute spend |
| **Agent-to-agent handoff on quota cap** | Rebuild scripts & reload state | Attach to `workspace_id` (`208` bindings live) | Zero state-reconstruction tax |
| **Cross-language symbol lookup** | Multi-turn `grep` + context bloat | `Api.definitions` / `Api.callers` / `Pharos` | Exact locations across 6 languages |

---

## 3. Real Production Bugs Caught Live by Palette

1. **Hidden Autodiff Pullback Hang (Caught in 60s preflight, saved hours):** Adding a single `maximum(zw; dims=2)` line to a transformer head silently hit a generic Cartesian `mapreduce` pullback in Zygote. A 10-item `Zygote.withgradient` preflight inside Palette caught the timeout immediately; replacing it with `vcat(z_cls, z_mean)` dropped warm backprop to **`17.7 ms/item`**.
2. **Julia `1.13.5` IR Drift in Cold-Throw Analysis:** Running `Palette`'s own `Api.xray` test suite on `Julia 1.13.5` revealed that `1.13.5` inlines `convert(AbstractString, ...)` branches inside `ArgumentError(...)` throw blocks. Upgrading `_compute_return_reachability` to a single-pass `O(N)` reverse-CFG walk (tracking `Core.EnterNode` `try`/`catch` regions and loop backedges) made `Api.xray` exact across `1.12.6` and `1.13.5`—catching hot `try`/`catch` loops and non-returning worker loops while ignoring truly unreachable cold throws.
3. **Live UTF-8 `StringIndexError` in Method-Signature Stripping:** Running the static linter (`PaletteNeuralLSPExt`) over `Palette`'s own `src/` caught two live `raw[1:first(idx)-1]` byte-index bugs in `_lab_clean_method_sig` that crashed on multibyte Julia identifiers (`α`, `λ`, `Δ`), fixed cleanly with `prevind`.
4. **Root-Container (`uid == 0`) Cache Fallback Trap:** Downstream labs running inside root Docker containers hit a failure where `chmod 0o555` remained writable by root. Switching the read-only cache test to an `ENOTDIR` regular-file blocker at `.palette` made `Pharos`'s UID-scoped `0o700` fallback deterministic across both root and non-root environments.
5. **World-Age vs. Compiled Throughput (`6.5×` Mirage):** Including a module and benchmarking it inside the same top-level call initially reported `155 ms/item`. Isolating the world-age boundary in a subsequent warm call exposed true compiled throughput (`23.8 ms/item`), which led directly to Palette's built-in world-age benchmark hint.

---

## 4. Crash Resilience & Verified Revival

In a 95-call multi-agent campaign, two hard worker stops (one from an uninterruptible autodiff compile timeout, one from an idle shutdown during a 62-minute background run) triggered Palette's automatic revival:

- **`208` bindings restored exactly** in `1.79s` (trace matrices, weight tuples, evaluation fixtures).
- **`50` modules and functions rebuilt from source** in dependency order, including module aliases.
- **Zero silent corruption:** Oversized `>16 MiB` RAM-only arrays (`@ephemeral` or `Api.pin`) are skipped cleanly with explicit provenance recipes, and workspace path mismatches auto-retire the foreign manifest into `retired-workspace-mismatch-<ts>/` instead of silently clobbering state.

---

## 5. Honest Boundaries (What Palette Does Not Solve)

- **The plain Julia API (`using Palette`) is not an OS sandbox:** Process isolation requires the supervised Rust host with `--mode sandbox` (Linux Bubblewrap).
- **Non-yielding native C/BLAS loops cannot be interrupted mid-call:** If a tight C call never hits a Julia safepoint before `timeout_s`, the supervisor reaps the worker and revives from the last snapshot (~1–2s). Use `Api.map_budgeted` for long sweeps.
- **Pharos C/C++/CUDA/Rust/WGSL indexing is approximate:** It uses linear-time comment-aware structural extraction (`approximate = true`) rather than a full `libclang` or `rust-analyzer` frontend; macro-generated C symbols and preprocessor-conditional definitions are intentionally out of scope.
- **External processes can outlive snapshots:** Tasks, open file descriptors, and raw pointers never serialize across restarts; files remain the durable tier.
