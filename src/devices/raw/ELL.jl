module ELL

using ..ESP32Serial

const PULSES_PER_TURN = 262144
const ELLHandle = ESP32Serial.Handle
const RESPONSE = Dict("gp" => "PO", "ma" => "PO", "mr" => "PO", "ho" => "PO",
                      "go" => "HO", "gs" => "GS", "so" => "GS", "us" => "GS")

toInt64(str) = Int64(reinterpret(Int32, parse(UInt32, str; base=16)))
open(port=ESP32Serial.DEFAULT_PORT; kwargs...) = ESP32Serial.open(port; kwargs...)
close(h::ELLHandle) = ESP32Serial.close(h)

function address(add)
    0 <= add <= 15 || throw(ArgumentError("ELL address must be in 0:15"))
    return uppercase(string(add; base=16))
end

function resp(h::ELLHandle, add, comm, val=nothing; pad=8, timeout=40.0)
    expected = get(RESPONSE, comm, nothing)
    expected === nothing && throw(ArgumentError("Unsupported ELL bridge command: $comm"))
    payload = if comm in ("ma", "mr", "so")
        val isa Integer || throw(ArgumentError("$comm requires an integer position"))
        string(reinterpret(UInt32, Int32(val)); base=16, pad=8)
    elseif comm == "ho"
        val in (0, 1) || throw(ArgumentError("Home direction must be 0 or 1"))
        string(val)
    else
        val === nothing || throw(ArgumentError("$comm takes no payload"))
        ""
    end
    reply = ESP32Serial.request(h, address(add) * comm * uppercase(payload); timeout_s=timeout)
    m = match(r"^([0-9A-Fa-f])(PO|GS|HO)([0-9A-Fa-f]+)$", reply)
    m === nothing && error("Invalid ELL response: $(repr(reply))")
    addr = parse(Int, m[1]; base=16)
    code, data = String(m[2]), String(m[3])
    addr == add || error("ELL response address $addr; expected $add")
    length(data) == (code == "GS" ? 2 : 8) || error("Invalid ELL payload: $reply")
    code == "GS" && toInt64(data) != 0 && error("ELL $add returned status 0x$data")
    code == expected || error("ELL response $code; expected $expected")
    return (addr, code, data)
end

function search(h::ELLHandle, rng=0:2)
    # The new bridge has no `in`; query only configured, physically present axes.
    return [(n, resp(h, n, "gs")[3]) for n in rng]
end

function move(h::ELLHandle, add, comm, ang)
    pulses = round(Int, ang / (2pi) * PULSES_PER_TURN)
    return toInt64(resp(h, add, comm, pulses)[3])
end
set_offset(h::ELLHandle, add, ang) = toInt64(resp(h, add, "so", round(Int, ang / (2pi) * PULSES_PER_TURN))[3])
ma(h::ELLHandle, add, ang) = move(h, add, "ma", ang)
mr(h::ELLHandle, add, ang) = move(h, add, "mr", ang)
home(h::ELLHandle, add) = resp(h, add, "ho", 0; pad=1)
gs(h::ELLHandle, add) = resp(h, add, "gs")
go(h::ELLHandle, add) = toInt64(resp(h, add, "go")[3])
us(h::ELLHandle, add) = resp(h, add, "us")
gp(h::ELLHandle, add) = toInt64(resp(h, add, "gp")[3]) / PULSES_PER_TURN * (2pi)

function wait_ready(h::ELLHandle, add; timeout=120.0)
    # Bridge waits for completion; a nonzero GS is an error, not a position.
    resp(h, add, "gs"; timeout=timeout)
    return nothing
end
end
