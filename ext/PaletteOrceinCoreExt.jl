module PaletteOrceinCoreExt

using Palette
using OrceinCore

const _HAS_OMNISCIENT = isdefined(OrceinCore, :Omniscient)
const _HAS_ARENA = isdefined(OrceinCore, :Arena)
const _HAS_PHYSICS_WARP = isdefined(OrceinCore, :PhysicsWarp)
const _NO_OMNISCIENT_MSG = "Loaded OrceinCore does not provide Omniscient (requires Stage 6)"
const _NO_PHYSICS_WARP_MSG = "Loaded OrceinCore does not provide PhysicsWarp (requires Stage 6)"

if _HAS_OMNISCIENT
    function _omniscient_entry(op::Symbol, args...; kwargs...)
        omni = OrceinCore.Omniscient
        if op === :tape
            return omni.omniscient_tape(args...; kwargs...)
        elseif op === :record
            return omni.omniscient_record!(args...; kwargs...)
        elseif op === :reset
            return omni.omniscient_reset!(args...)
        elseif op === :when_first
            return omni.when_first(args...; kwargs...)
        elseif op === :fork_from
            return omni.fork_from(args...; kwargs...)
        elseif op === :why || op === :blame
            return omni.causal_blame(args...; kwargs...)
        elseif op === :branches
            return omni.causal_blame_branches(args...; kwargs...)
        elseif op === :restore_step
            return omni.omniscient_restore_step!(args...; kwargs...)
        elseif op === :digest
            return omni.det_arena_digest(args...; kwargs...)
        end
        throw(ArgumentError(
            "Unknown Api.omniscient op :$(op) (expected :tape, :record, :reset, :when_first, :fork_from, :why, :branches, :restore_step, or :digest)"
        ))
    end

    function _omniscient_entry(args...; kwargs...)
        omni = OrceinCore.Omniscient
        tape_type = omni.OmniscientTape
        if length(args) == 4 && args[1] isa tape_type && args[4] isa Int
            return omni.omniscient_record!(args[1], args[2], args[3], args[4]; kwargs...)
        elseif length(args) == 4 && args[2] isa tape_type
            return omni.when_first(args[1], args[2], args[3], args[4]; kwargs...)
        elseif _HAS_ARENA && length(args) == 2 &&
               args[1] isa OrceinCore.Arena.BumpArena &&
               args[2] isa OrceinCore.Arena.BumpArena
            return omni.omniscient_tape(args[1], args[2]; kwargs...)
        end
        throw(MethodError(_omniscient_entry, args))
    end
else
    _omniscient_entry(args...; kwargs...) = _NO_OMNISCIENT_MSG
end

if _HAS_PHYSICS_WARP
    function _physics_warp_entry(mode_or_op::Symbol, args...; kwargs...)
        pw = OrceinCore.PhysicsWarp
        if mode_or_op === :clear_cache
            isempty(args) || throw(ArgumentError("Api.physics_warp(:clear_cache) takes no extra arguments"))
            return pw.physics_warp_cache_clear!()
        elseif mode_or_op === :compile
            length(args) >= 2 || throw(ArgumentError("Api.physics_warp(:compile, mode::Symbol, f, sample_args...) requires mode and callable f"))
            return pw.compile_physics_warp(args...; kwargs...)
        end
        length(args) >= 1 || throw(ArgumentError("Api.physics_warp(mode::Symbol, f, args...) requires callable f"))
        return pw.physics_warp(mode_or_op, args...; kwargs...)
    end
else
    _physics_warp_entry(args...; kwargs...) = _NO_PHYSICS_WARP_MSG
end

function _bind_mod_symbols!(target::Module, src::Module, syms)
    for sym in syms
        isdefined(src, sym) || continue
        Palette._bind_const_if_undef!(target, sym, getfield(src, sym))
    end
    return nothing
end

function _bind_orceincore_impl!(mod::Module)
    Palette._bind_const_if_undef!(mod, :OrceinCore, OrceinCore)
    if _HAS_OMNISCIENT
        omni = OrceinCore.Omniscient
        Palette._bind_const_if_undef!(mod, :Omniscient, omni)
        _bind_mod_symbols!(
            mod,
            omni,
            (
                :omniscient_tape,
                :omniscient_record!,
                :omniscient_reset!,
                :when_first,
                :fork_from,
                :causal_blame,
                :causal_blame_branches,
                Symbol("@omniscient"),
                Symbol("@why"),
            ),
        )
    end
    if _HAS_PHYSICS_WARP
        pw = OrceinCore.PhysicsWarp
        Palette._bind_const_if_undef!(mod, :PhysicsWarp, pw)
        _bind_mod_symbols!(mod, pw, (:compile_physics_warp, :physics_warp, Symbol("@physics_warp")))
    end
    return nothing
end

function __init__()
    Palette._register_orceincore_extension!(
        OrceinCore,
        _bind_orceincore_impl!;
        omniscient_fn = _omniscient_entry,
        physics_warp_fn = _physics_warp_entry,
    )
end

end # module PaletteOrceinCoreExt