module Power

using ..DeviceManager

export PowerCommand, StartStab, SetTargetPower, StopStab, ShutdownPower
export power_loop, LaserPowerUpdate, PowerStabilizationChanged

abstract type PowerCommand end
struct StartStab <: PowerCommand end
struct SetTargetPower <: PowerCommand 
    val::Float64
end
struct StopStab <: PowerCommand end
struct ShutdownPower <: PowerCommand end

struct LaserPowerUpdate <: SystemEvent
    power::Float64
end

struct PowerStabilizationChanged <: SystemEvent
    active::Bool
end

function _set_power_parameter!(manager, name, value)
    result = request_device!(manager, :pd,
        reply -> SetParameter(name, value, reply, Returns(false), :power))
    result === :ok || error("Could not set $name on ESP32: $result")
    return nothing
end

# This task dispatches UI commands only. Feedback and ELL movements live in ESP32.
function power_loop(cmd_ch, event_ch, manager)
    stop_needed = false
    try
        for cmd in cmd_ch
            isopen(cmd_ch) || break
            cmd isa ShutdownPower && break
            try
                if cmd isa SetTargetPower
                    isfinite(cmd.val) && 0 <= cmd.val <= 10 ||
                        error("Target power must be in 0:10 mW: $(cmd.val)")
                    _set_power_parameter!(manager, :target_power, cmd.val)
                elseif cmd isa StartStab
                    # Even a failed reply can mean the controller accepted the start.
                    stop_needed = true
                    _set_power_parameter!(manager, :stabilization, true)
                    put!(event_ch, PowerStabilizationChanged(true))
                elseif cmd isa StopStab
                    _set_power_parameter!(manager, :stabilization, false)
                    stop_needed = false
                    put!(event_ch, PowerStabilizationChanged(false))
                end
            catch ex
                put!(event_ch, DeviceError("ESP32 power control failed: $(sprint(showerror, ex))", :power))
            end
        end
    finally
        try
            if stop_needed
                try
                    _set_power_parameter!(manager, :stabilization, false)
                    put!(event_ch, PowerStabilizationChanged(false))
                catch ex
                    put!(event_ch, DeviceError("Could not stop ESP32 stabilization: $(sprint(showerror, ex))", :power))
                end
            end
        finally
            close(event_ch)
        end
    end
end

end
