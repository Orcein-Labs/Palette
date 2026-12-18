# Pass/Kill Criteria — Palette v1.2.2 Armory (`R1`, `R2`, `lean_codegraph(; modules=...)`)

Base commit: `v1.2.1` (`be982ee5d`)
Target branch: `darwin/g2-palette-v122-armory` (isolated worktree `/mnt/d/scratch/worktrees/palette-g2-v122-armory`)

## 1. Non-Regression & Scope Guardrails
- `main`, released tags (`v1.2.1`, `v1.1.4`, ...), GitHub `origin`, and `~/.local/share/palette/current` remain **untouched**.
- All existing `Palette` tests across `test/runtests.jl` must remain **100% PASS** (`0` failures, `0` weakened assertions, including `@test_throws ArgumentError Palette.help(:nonexistent_topic_xyz)`).
- `NeuralLSP @ af08216` static audit on all modified and added `.jl` files must report **`0` errors, `0` warnings, `0` hints** (`0/0/0`).
- Full `Pkg.test()` runs CPU-only (`CUDA_VISIBLE_DEVICES="" OPENBLAS_NUM_THREADS=1`, `Swaps: 0`, `Peak RSS <= 4 GiB`).

## 2. R1 — `Api.find_text` & `Api.find_files`
### Signatures & Contracts
- `Palette.find_text(roots, pattern; exts=nothing, max_hits=20, max_file_bytes=2_000_000, context=0, timeout_s=30.0, max_line_chars=240)` and `Api.find_text` export/forwarder.
  - Accepts `AbstractString` or `AbstractVector{<:AbstractString}` for `roots`, and `Regex` or `AbstractString` for `pattern`.
  - Returns `(hits, stopped_at_cap, reason, files_scanned, files_skipped, elapsed_s)`.
  - Each hit is `(path, line, text)` when `context == 0`, and `(path, line, text, context_before, context_after)` when `context > 0`.
  - Lines are UTF-8 safely truncated (`length(text) <= max_line_chars`, zero `StringIndexError` on multibyte UTF-8 characters like `→` or `ℤ`).
  - Skips files larger than `max_file_bytes`, skips NUL-containing binary / invalid UTF-8 files, respects `exts` (`[".jl", ".md"]` or `["jl", "md"]`), and stops immediately when reaching `max_hits` (`reason === :max_hits`) or `timeout_s` (`reason === :timeout`), otherwise `stopped_at_cap = false, reason === :none`.
- `Palette.find_files(roots, pattern; max=50, timeout_s=30.0)` and `Api.find_files` export/forwarder.
  - Returns `(files, stopped_at_cap, reason, dirs_scanned, elapsed_s)` with `reason in (:none, :max_files, :timeout)`.
- Both functions are registered in `Api.lab` (`_LAB_CURATED_BUCKETS`, `_LAB_RECIPES`, `_LAB_SYNONYMS`) and exported from `Palette`.

### Hard Symlink-Containment Security Invariant (KILL CRITERIA)
- Traversal uses `walkdir(real_root; follow_symlinks=false)` and enforces `islink(p)` / canonical `realpath` containment inside `real_root` (with strict path-separator boundary check so `/tmp/root_evil` never prefixes `/tmp/root`).
- Any symlink inside `roots` (file symlink or directory symlink) resolving outside `real_root`, or any broken symlink, MUST NEVER be followed or read.

## 3. R2 — `Api.help(:fn)` Fallthrough to `Api.lab(:fn)`
- Built-in help topics (`nothing`, `:Pharos`, `:contexts`, `:tools`, `:jobs`) retain identical behavior.
- Unknown topics that match an exact `Api.lab` entry (e.g. `:locate`, `:find_text`, `"fs_digest"`), a bucket (`:code`, `:perf`, etc.), a recipe, or non-empty `Api.lab` search matches fall through cleanly to `Api.lab(...)` (returning the full lab card for exact tool/recipe matches) instead of throwing `"unknown help topic"`.
- Completely nonexistent garbage topics (`:nonexistent_topic_xyz`) with zero help/lab match still throw `ArgumentError`.

## 4. Bonus — `Pharos.lean_codegraph(dir; modules=nothing)`
- Default `modules=nothing` preserves 100% existing behavior.
- When `modules::AbstractVector{<:AbstractString}` is provided, normalizes module specifiers (`/` or `\` to `.`, stripping optional `.lean`) and filters `.lean` files in-memory before indexing, with zero temporary symlink directories.

## 5. Mandatory Test Coverage (`test/test_v122_armory_r1_r2.jl`)
Must explicitly verify and pass all of:
1. `find_text` multi-root & single-root search, `Regex` + `String` patterns, `max_hits` cap + `reason === :max_hits`, `max_file_bytes` skip, binary/NUL file skip, `exts` filter (`".jl"` and `"md"`), `context > 0` (`context_before`/`context_after`), UTF-8 safe truncation on multibyte `→`/`ℤ` lines, `timeout_s` timeout stop (`reason === :timeout`), and invalid-argument guards.
2. Hostile symlink-escape test for both `find_text` and `find_files` (file symlink & directory symlink pointing outside root MUST NOT return secret contents or external paths; broken symlinks MUST NOT crash).
3. `find_files` `max` cap (`stopped_at_cap == true`, `reason === :max_files`), deterministic ordering, and `timeout_s` guard.
4. `Api.lab("find")` discovery + `Api.help(:locate)`, `Api.help(:find_text)`, `Api.help("fs_digest")` fallthrough + built-in help intact + `:nonexistent_topic_xyz` still throwing `ArgumentError`.
5. `lean_codegraph(dir; modules=[...])` subset indexing vs full directory indexing (`modules=nothing`).
