module Power

using ..ESP32Serial

open(port=ESP32Serial.DEFAULT_PORT; kwargs...) = ESP32Serial.open(port; kwargs...)
close(h::ESP32Serial.Handle) = ESP32Serial.close(h)

"""Send an ESP32 command; errors from the firmware are propagated to the caller."""
function command(h::ESP32Serial.Handle, text::AbstractString; timeout_s::Real=5.0)
    startswith(text, "@") || throw(ArgumentError("Expected an ESP32 @ command"))
    return ESP32Serial.request(h, text; timeout_s)
end

"""Read calibrated power in mW. Requires successful @ZERO and a positive @K."""
function get_pow(h::ESP32Serial.Handle; timeout_s::Real=5.0)
    response = command(h, "@POWER?"; timeout_s)
    fields = split(response)
    length(fields) == 2 && fields[1] == "@POWER" || error("Invalid power response: $response")
    value = tryparse(Float64, fields[2])
    value !== nothing && isfinite(value) || error("Invalid power value: $response")
    return value
end

function get_pow(; port::AbstractString=ESP32Serial.DEFAULT_PORT, timeout_s::Real=5.0)
    h = open(port)
    try
        return get_pow(h; timeout_s)
    finally
        close(h)
    end
end

function _ack(h, text; timeout_s=5.0)
    response = command(h, text; timeout_s)
    response == "@OK" || error("Unexpected ESP32 acknowledgement: $response")
    return nothing
end

function set_target(h, value::Real; timeout_s=5.0)
    target = Float64(value)
    isfinite(target) && 0 <= target <= 10 || throw(ArgumentError("Target power must be in 0:10 mW"))
    _ack(h, "@TARGET MW $target"; timeout_s)
    return target
end

start(h; timeout_s=5.0) = _ack(h, "@START"; timeout_s)

function stop(h; timeout_s=5.0)
    # Firmware rejects @STOP when already idle or stopped due to an error.
    response = command(h, "@STATUS?"; timeout_s)
    startswith(response, "@STATUS ") || error("Invalid status response: $response")
    mode = match(r"\bMODE=(IDLE|CAL|STAB|ROLLBACK|ERROR)\b", response)
    mode === nothing && error("Invalid status mode: $response")
    mode[1] == "STAB" && _ack(h, "@STOP"; timeout_s)
    return nothing
end

end
