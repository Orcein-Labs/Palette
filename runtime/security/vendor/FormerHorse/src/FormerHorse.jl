"""
    FormerHorse

Orcein's Julia glue library. Its entire point: replace Python glue so Python
can be removed from the stack entirely — it is no longer good enough even for
glue.

Design doctrine (stack-wide):
- **Stdlib only.** The glue library must never be the reason something can't
  build offline.
- **Fail closed.** Loud errors, typed outcomes, no silent fallbacks. A timeout
  is a distinct outcome, never a coin flip between exception and success.
- **Typed results.** No bare tuples where a struct belongs.
- **Lean.** One submodule per concern, no god-files.

Submodules: `Proc`, `Sock`, `Fs`, `Json`, `Http`, `Cli`, `Text`, `Log`.
"""
module FormerHorse

include("Proc.jl")
include("Sock.jl")
include("Fs.jl")
include("Json.jl")
include("Http.jl")
include("Cli.jl")
include("Text.jl")
include("Log.jl")

end # module FormerHorse
