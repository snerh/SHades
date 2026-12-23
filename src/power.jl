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

const POWER_DEADBAND_FRACTION = 0.003
const POWER_DEADBAND_MIN_RAD = deg2rad(0.002)

function _should_retarget(old_ang::Real, new_ang::Real)
    old = abs(Float64(old_ang))
    new = abs(Float64(new_ang))
    diff = abs(new - old)
    threshold = max(POWER_DEADBAND_MIN_RAD, POWER_DEADBAND_FRACTION * max(old, new))
    return diff > threshold
end

function _valid_power(value)
    return value isa Real && isfinite(value) && value >= 0
end

function _power_step!(event_ch, manager; cancelled=Returns(false))
    target = request_device!(manager, :pd, reply -> ReadSignal(:target_power, reply, :power); cancelled)
    cancelled() && return nothing
    _valid_power(target) || error("Invalid target power: $target")

    power = request_device!(manager, :pd, reply -> ReadSignal(:power, reply, :power); cancelled)
    cancelled() && return nothing
    _valid_power(power) && power > 0 || error("Invalid measured power: $power")
    put!(event_ch, LaserPowerUpdate(Float64(power)))

    angle = request_device!(manager, :ell, reply -> ReadSignal(:ang_power, reply, :power); cancelled)
    cancelled() && return nothing
    angle isa Real && isfinite(angle) || error("Invalid power-control angle: $angle")
    transmission = sin(2 * angle)^2
    new_angle = asin(sqrt(clamp((target * transmission) / power, 0.0, 1.0))) / 2

    if _should_retarget(angle, new_angle) && !cancelled()
        result = request_device!(
            manager, :ell,
            reply -> SetParameter(:ang_power, new_angle, reply, cancelled, :power);
            cancelled,
        )
        cancelled() && return nothing
        result === :ok || error("Could not set power-control angle: $result")
    end
    return nothing
end

function power_loop(cmd_ch, event_ch, manager)
    active = Ref(false)
    generation = Ref(0)
    finished = Ref(false)
    target_update = Ref{Union{Nothing,Float64}}(nothing)
    worker = @async begin
        while !finished[]
            target = target_update[]
            if target !== nothing || active[]
                target_update[] = nothing
                current = generation[]
                cancelled = () -> finished[] || !isopen(cmd_ch) ||
                    (target === nothing && (!active[] || generation[] != current))
                try
                    if target === nothing
                        _power_step!(event_ch, manager; cancelled)
                    else
                        result = request_device!(
                            manager, :pd,
                            reply -> SetParameter(:target_power, target, reply, cancelled, :power);
                            cancelled,
                        )
                        cancelled() || result === :ok || error("Could not set target power: $result")
                    end
                catch ex
                    if !cancelled()
                        active[] = false
                        put!(event_ch, DeviceError("Power loop failed: $(sprint(showerror, ex))", :power))
                    end
                end
            end
            sleep(0.02)
        end
    end

    try
        for cmd in cmd_ch
            isopen(cmd_ch) || break
            if cmd isa StartStab && !active[]
                active[] = true
                put!(event_ch, PowerStabilizationChanged(true))
            elseif cmd isa StopStab
                generation[] += 1
                active[] = false
                put!(event_ch, PowerStabilizationChanged(false))
            elseif cmd isa SetTargetPower
                if _valid_power(cmd.val)
                    target_update[] = cmd.val
                else
                    put!(event_ch, DeviceError("Invalid target power: $(cmd.val)", :power))
                end
            elseif cmd isa ShutdownPower
                break
            end
        end
    finally
        finished[] = true
        try
            wait(worker)
        finally
            close(event_ch)
        end
    end
end

end
