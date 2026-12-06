module PaletteJoovyExt

using Palette
using Joovy

function _bind_joovy_impl!(mod::Module)
    Core.eval(mod, :(const Joovy = $(Joovy)))
    Core.eval(mod, :(joovy_compile_tiered(code::AbstractString; kwargs...) =
        $(Joovy.joovy_compile_tiered)(String(code); mod=@__MODULE__, kwargs...)))
    Core.eval(mod, :(joovy_use(path::AbstractString; kwargs...) =
        $(Joovy.joovy_use)(String(path); mod=@__MODULE__, kwargs...)))
    Core.eval(mod, :(joovy_warm(packages; kwargs...) = $(Joovy.joovy_warm)(packages; kwargs...)))
    Core.eval(mod, :(prepare_cold_load!(args...; kwargs...) = $(Joovy.prepare_cold_load!)(args...; kwargs...)))
    Core.eval(mod, :(finish_cold_load!() = $(Joovy.finish_cold_load!)()))
    Core.eval(mod, :(compile_report() = $(Joovy.compile_report)()))
    return nothing
end

function __init__()
    Palette._register_joovy_extension!(Joovy, _bind_joovy_impl!)
end

end # module PaletteJoovyExt
