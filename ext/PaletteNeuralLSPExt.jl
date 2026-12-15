module PaletteNeuralLSPExt

using Palette
using NeuralLSP

function _lint_on_refresh_entry(paths::AbstractVector{<:AbstractString}; target::AbstractString="pharos_refresh")
    return NeuralLSP.lint_on_refresh(paths; target)
end

function _lint_on_refresh_summary(paths::AbstractVector{<:AbstractString}; target::AbstractString="pharos_refresh")
    rep = NeuralLSP.lint_on_refresh(paths; target)
    n_err = count(d -> d.severity === :error, rep.diagnostics)
    n_warn = count(d -> d.severity === :warning, rep.diagnostics)
    n_hint = count(d -> d.severity === :hint || d.severity === :info, rep.diagnostics)
    diags = [
        (
            code = d.code,
            severity = d.severity,
            file = d.span.file,
            line = d.span.line,
            col = d.span.col,
            fn = d.fn,
            message = d.message,
            suggested_fix = d.suggested_fix,
        )
        for d in rep.diagnostics
    ]
    return (
        ok = rep.ok,
        error_count = n_err,
        warning_count = n_warn,
        hint_count = n_hint,
        files = String[String(p) for p in paths],
        diagnostics = diags,
        terminal = NeuralLSP.format_report_terminal(rep),
        report = rep,
    )
end

function _lint_file_entry(path::AbstractString)
    return NeuralLSP.lint_file(String(path))
end

"""
    _lint_project_entry(root) -> NamedTuple{(:report, :per_file_ms)}

Delegates to `NeuralLSP.lint_project(String(root))`, returning `(report, per_file_ms)`
where `report` is a `NeuralLSP.LintReport` (`report.ok`, `report.diagnostics`,
`report.suppressed`) and `per_file_ms` is `Vector{Pair{String, Float64}}`.
"""
function _lint_project_entry(root::AbstractString)
    return NeuralLSP.lint_project(String(root))
end

function _bind_neurallsp_impl!(mod::Module)
    Palette._bind_const_if_undef!(mod, :NeuralLSP, NeuralLSP)
    Palette._bind_const_if_undef!(mod, :lint, Palette.lint)
    Palette._bind_const_if_undef!(mod, :lint_on_refresh, _lint_on_refresh_entry)
    Palette._bind_const_if_undef!(mod, :lint_file, _lint_file_entry)
    Palette._bind_const_if_undef!(mod, :lint_project, _lint_project_entry)
    return nothing
end

function __init__()
    Palette._register_neurallsp_extension!(
        NeuralLSP,
        _bind_neurallsp_impl!;
        lint_on_refresh_fn = _lint_on_refresh_entry,
        lint_refresh_summary_fn = _lint_on_refresh_summary,
        lint_file_fn = _lint_file_entry,
        lint_project_fn = _lint_project_entry,
    )
end

end # module PaletteNeuralLSPExt
