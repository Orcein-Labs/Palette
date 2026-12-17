# Docs

Runtime and operator documentation lives in [`runtime/docs/`](../runtime/docs/).

- [Field report (v1.2.0)](FIELD_REPORT.md): measured receipts from continuous multi-agent workloads (hot-RAM neural forensics, `1,665`-file C/CUDA indexing, `3.5 ms` inline co-compiler feedback, `200k`-input differential oracle fuzzing, and `Julia 1.12.6` / `1.13.5` parity).
- [Operator briefing](brain-blast.md): optional model context on working in a persistent Julia world. Release bundles ship it as `BRAIN_BLAST.md`.

## Research

- [2026-10-18 Palette finish plan](research/palette-finish-20261018/2026-10-18_palette-finish-plan.md): exit gates and phases for building the Exotic Capability Ledger's Palette capabilities, with Luxel, Gesso and Cyan work as the dogfood workload.
- [2026-10-18 Dogfood friction log](research/palette-finish-20261018/2026-10-18_dogfood-friction.md): friction found while building and dogfooding the finish plan, with each item's status.
- [2026-10-18 Phases B–E deep dive](research/palette-finish-20261018/2026-10-18_phases-b-e-deep-dive.md): the ledger's §13 answers for Time Machine, Execution X-Ray, Execution Contexts and the capability lifecycle, and the design each one commits to.
- [2026-11-24 Live X-Ray Protocol](research/2026-11-24_grail-xray-protocol.md): field study from `BioForge` Grail V4.2 -> V4.3 showing ~23ms in-RAM contrastive neuron probing, frozen-weight verifier ablations, and Palette Wave 1–5 ergonomics.
