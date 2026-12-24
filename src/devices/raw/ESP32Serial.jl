module ESP32Serial

import LibSerialPort as LSP

const DEFAULT_PORT = get(ENV, "SHADES_ESP32_PORT", get(ENV, "SHADES_ELL_PORT", "COM4"))
const PORTS_LOCK = ReentrantLock()

mutable struct Connection
    serial
    lock::ReentrantLock
    users::Int
    faulted::Bool
end
mutable struct Handle
    connection::Connection
    port::String
    closed::Bool
end
const PORTS = Dict{String,Connection}()

function open(port::AbstractString=DEFAULT_PORT; boot_wait_s::Real=2.0)
    key = ispath(port) ? realpath(port) : String(port)
    lock(PORTS_LOCK) do
        conn = get(PORTS, key, nothing)
        if conn === nothing
            serial = LSP.open(key, 115200)
            try
                LSP.set_read_timeout(serial, 1)
                LSP.set_write_timeout(serial, 2)
                # Opening USB can reset ESP32. Discard boot output only here.
                sleep(boot_wait_s)
                LSP.sp_flush(serial, LSP.SP_BUF_INPUT)
                conn = Connection(serial, ReentrantLock(), 0, false)
                PORTS[key] = conn
            catch
                Base.close(serial)
                rethrow()
            end
        end
        conn.users += 1
        return Handle(conn, key, false)
    end
end

function close(h::Handle)
    lock(PORTS_LOCK) do
        lock(h.connection.lock) do
            h.closed && return nothing
            h.closed = true
            h.connection.users -= 1
            if h.connection.users == 0
                delete!(PORTS, h.port)
                Base.close(h.connection.serial)
            end
        end
    end
    return nothing
end

function _readline(serial, timeout_s)
    deadline = time_ns() / 1e9 + timeout_s
    data = UInt8[]
    while time_ns() / 1e9 < deadline
        if bytesavailable(serial) == 0
            sleep(0.005)
            continue
        end
        byte = read(serial, UInt8)
        byte == 0x0a && return strip(String(data))
        push!(data, byte)
        length(data) <= 1024 || error("ESP32 response exceeds 1024 bytes")
    end
    error("ESP32 response timeout after $(timeout_s) s; reconnect both ELL and power")
end

"""One serialized request/response. Never retry a movement after a timeout."""
function request(h::Handle, command::AbstractString; timeout_s::Real=40.0)
    isfinite(timeout_s) && timeout_s > 0 || throw(ArgumentError("Invalid serial timeout"))
    occursin(r"[\r\n]", command) && throw(ArgumentError("Expected a single command"))
    lock(h.connection.lock) do
        h.closed && error("ESP32 handle is closed")
        conn = h.connection
        conn.faulted && error("ESP32 connection is desynchronized; reconnect both ELL and power")
        response = try
            # LibSerialPort consumes these budgets cumulatively across calls.
            if conn.serial isa LSP.SerialPort
                LSP.set_read_timeout(conn.serial, 2)
                LSP.set_write_timeout(conn.serial, 2)
            end
            Base.write(conn.serial, command * "\n")
            _readline(conn.serial, timeout_s)
        catch
            conn.faulted = true
            rethrow()
        end
        response in ("!ELL TIMEOUT", "!ELL BUS_FAULT") && (conn.faulted = true)
        if startswith(response, "!ELL ") || startswith(response, "@ERR ")
            error("ESP32 command $(repr(command)): $response")
        end
        return response
    end
end

end
