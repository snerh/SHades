module DeviceManager

include("devices/raw/Log.jl")

export DeviceHub, RawDevice, MockDevice, MockCamDevice
export DeviceCommand, SetParameter, ReadSignal, ShutdownDevice
export ConnectDevice, InitDevice, DisconnectDevice, GetDeviceStatus
export connect_devices!, init_devices!, disconnect_devices!, devices_status, devices_ready
export device_loop, SystemEvent, DeviceError, request_device!

abstract type DeviceCommand end

struct DeviceHub
    devices::Dict{Symbol,Channel{DeviceCommand}}
    request_timeouts::Dict{Symbol,Float64}
end

DeviceHub(devices) = DeviceHub(devices, Dict{Symbol,Float64}())

struct SetParameter <: DeviceCommand
    name::Symbol
    value
    reply::Channel
    cancelled::Function
    source::Symbol
end

SetParameter(name::Symbol, value, reply::Channel) = SetParameter(name, value, reply, Returns(false), :device)

struct ReadSignal <: DeviceCommand
    name::Symbol
    reply::Channel
    source::Symbol
end

ReadSignal(name::Symbol, reply::Channel) = ReadSignal(name, reply, :device)

struct ConnectDevice <: DeviceCommand
    reply::Channel
end

struct InitDevice <: DeviceCommand
    reply::Channel
end

struct DisconnectDevice <: DeviceCommand
    reply::Channel
end

struct GetDeviceStatus <: DeviceCommand
    reply::Channel
end

struct ShutdownDevice <: DeviceCommand end

abstract type SystemEvent end

struct DeviceError <: SystemEvent
    message::String
    source::Symbol
end

DeviceError(message::AbstractString) = DeviceError(String(message), :device)

function _request!(ch::Channel, make_cmd; timeout_s=10.0, cancelled=Returns(false))
    reply = Channel(1)
    cmd = make_cmd(reply)
    started = time_ns()
    expired() = (time_ns() - started) / 1e9 >= timeout_s
    try
        while !cancelled() && !expired()
            queued = lock(ch) do
                isopen(ch) || return false
                # Check capacity and enqueue while holding the same channel lock.
                Base.n_avail(ch) < ch.sz_max || return false
                put!(ch, cmd)
                return true
            end
            queued && break
            isopen(ch) || return :closed
            sleep(0.005)
        end
        while !cancelled() && !expired()
            isready(reply) && return take!(reply)
            isopen(ch) || return :closed
            sleep(0.005)
        end
        return cancelled() ? :cancelled : :timeout
    finally
        close(reply)
    end
end

function request_device!(hub, name::Symbol, make_cmd; cancelled=Returns(false))
    timeout_s = hub isa DeviceHub ? get(hub.request_timeouts, name, 10.0) : 10.0
    return _request!(hub.devices[name], make_cmd; timeout_s, cancelled)
end

function _respond!(reply, value)
    try
        put!(reply, value)
    catch ex
        ex isa InvalidStateException || rethrow()
    end
    return nothing
end

function _sorted_device_names(hub::DeviceHub)
    sort!(collect(keys(hub.devices)); by=String)
end

function connect_devices!(hub::DeviceHub)
    out = Dict{Symbol,Any}()
    for name in _sorted_device_names(hub)
        Log.printlog("connect_devices!: requesting connect for ", name)
        out[name] = request_device!(hub, name, ConnectDevice)
        Log.printlog("connect_devices!: result for ", name, " => ", out[name])
    end
    return out
end

function init_devices!(hub::DeviceHub)
    out = Dict{Symbol,Any}()
    for name in _sorted_device_names(hub)
        Log.printlog("init_devices!: requesting init for ", name)
        out[name] = request_device!(hub, name, InitDevice)
        Log.printlog("init_devices!: result for ", name, " => ", out[name])
    end
    return out
end

function disconnect_devices!(hub::DeviceHub)
    out = Dict{Symbol,Any}()
    for name in _sorted_device_names(hub)
        Log.printlog("disconnect_devices!: requesting disconnect for ", name)
        out[name] = request_device!(hub, name, DisconnectDevice)
        Log.printlog("disconnect_devices!: result for ", name, " => ", out[name])
    end
    return out
end

function devices_status(hub::DeviceHub)
    out = Dict{Symbol,NamedTuple{(:connected,:initialized,:healthy),Tuple{Bool,Bool,Bool}}}()
    for name in _sorted_device_names(hub)
        st = request_device!(hub, name, GetDeviceStatus)
        st isa NamedTuple || error("Could not read device status for $name: $st")
        out[name] = st
        Log.printlog("devices_status: ", name, " => connected=", st.connected, " initialized=", st.initialized, " healthy=", st.healthy)
    end
    return out
end

function devices_ready(hub::DeviceHub)::Bool
    st = devices_status(hub)
    !isempty(st) && all(v -> v.connected && v.initialized && v.healthy, values(st))
end

# Drivers with ambiguous completion must opt out of automatic recovery/replay.
retry_after_error(dev, ex) = true

function device_loop(raw_dev, name::Symbol=:device)
    cmd_ch = raw_dev.device_cmd
    event_ch = raw_dev.device_events

    dev = nothing
    connected = false
    initialized = false
    healthy = true
    t = raw_dev.t

    function _safe_disconnect!(source=:device)
        if connected && dev !== nothing
            try
                Log.printlog("device_loop[", name, "]: closing device")
                raw_dev.close_device(dev)
            catch ex
                Log.printlog("device_loop[", name, "]: disconnect failed ", sprint(showerror, ex))
                healthy = false
                put!(event_ch, DeviceError("Disconnect failed on $(name): $(sprint(showerror, ex))", source))
                return false
            end
        end
        dev = nothing
        connected = false
        initialized = false
        return true
    end

    function _recover!(source)
        Log.printlog("device_loop[", name, "]: starting recovery")
        _safe_disconnect!(source) || return false
        new_dev = call_with_timeout(() -> raw_dev.connect_device(), t; late_cleanup=raw_dev.close_device)
        if new_dev === :timeout
            healthy = false
            Log.printlog("device_loop[", name, "]: recovery connect timeout")
            put!(event_ch, DeviceError("Recover connect timeout on $(name)", source))
            return false
        elseif new_dev isa Exception
            healthy = false
            Log.printlog("device_loop[", name, "]: recovery connect error ", sprint(showerror, new_dev))
            put!(event_ch, DeviceError("Recover connect error on $(name): $(sprint(showerror, new_dev))", source))
            return false
        end

        dev = new_dev
        connected = true
        initialized = false
        Log.printlog("device_loop[", name, "]: recovery connect ok")

        init_res = call_with_timeout(() -> raw_dev.init_device(dev), t)
        if init_res === :timeout
            healthy = false
            Log.printlog("device_loop[", name, "]: recovery init timeout")
            put!(event_ch, DeviceError("Recover init timeout on $(name)", source))
            return false
        elseif init_res isa Exception
            healthy = false
            Log.printlog("device_loop[", name, "]: recovery init error ", sprint(showerror, init_res))
            put!(event_ch, DeviceError("Recover init error on $(name): $(sprint(showerror, init_res))", source))
            return false
        end

        initialized = true
        healthy = true
        Log.printlog("device_loop[", name, "]: recovery complete")
        return true
    end

    try
        for cmd in cmd_ch
            isopen(cmd_ch) || break
            if cmd isa ShutdownDevice
                break
            end
            isopen(cmd.reply) || continue
            if cmd isa ConnectDevice
                Log.printlog("device_loop[", name, "]: ConnectDevice received connected=", connected)
                if connected
                    _respond!(cmd.reply, :ok)
                    continue
                end
                new_dev = call_with_timeout(() -> raw_dev.connect_device(), t; late_cleanup=raw_dev.close_device)
                if new_dev === :timeout
                    healthy = false
                    Log.printlog("device_loop[", name, "]: connect timeout")
                    put!(event_ch, DeviceError("Connect timeout on $(name)"))
                    _respond!(cmd.reply, :timeout)
                elseif new_dev isa Exception
                    healthy = false
                    Log.printlog("device_loop[", name, "]: connect error ", sprint(showerror, new_dev))
                    put!(event_ch, DeviceError("Connect error on $(name): $(sprint(showerror, new_dev))"))
                    _respond!(cmd.reply, :error)
                else
                    dev = new_dev
                    connected = true
                    initialized = false
                    healthy = true
                    Log.printlog("device_loop[", name, "]: connect ok")
                    _respond!(cmd.reply, :ok)
                end

            elseif cmd isa InitDevice
                Log.printlog("device_loop[", name, "]: InitDevice received connected=", connected, " initialized=", initialized)
                if !connected || dev === nothing
                    _respond!(cmd.reply, :not_connected)
                    continue
                end
                if initialized
                    _respond!(cmd.reply, :ok)
                    continue
                end
                init_res = call_with_timeout(() -> raw_dev.init_device(dev), t)
                if init_res === :timeout
                    healthy = false
                    Log.printlog("device_loop[", name, "]: init timeout")
                    put!(event_ch, DeviceError("Init timeout on $(name)"))
                    _respond!(cmd.reply, :timeout)
                elseif init_res isa Exception
                    healthy = false
                    Log.printlog("device_loop[", name, "]: init error ", sprint(showerror, init_res))
                    put!(event_ch, DeviceError("Init error on $(name): $(sprint(showerror, init_res))"))
                    _respond!(cmd.reply, :error)
                else
                    initialized = true
                    healthy = true
                    Log.printlog("device_loop[", name, "]: init ok")
                    _respond!(cmd.reply, :ok)
                end

            elseif cmd isa DisconnectDevice
                Log.printlog("device_loop[", name, "]: DisconnectDevice received")
                _respond!(cmd.reply, _safe_disconnect!() ? :ok : :error)

            elseif cmd isa GetDeviceStatus
                Log.printlog("device_loop[", name, "]: GetDeviceStatus => connected=", connected, " initialized=", initialized, " healthy=", healthy)
                _respond!(cmd.reply, (connected=connected, initialized=initialized, healthy=healthy))

            elseif cmd isa SetParameter || cmd isa ReadSignal
                if !(connected && initialized && healthy)
                    _respond!(cmd.reply, :not_ready)
                    continue
                end
                setting = cmd isa SetParameter
                cancelled() = !isopen(cmd_ch) || !isopen(cmd.reply) || (setting && cmd.cancelled())
                cancelled() && continue
                operation = setting ?
                    () -> raw_dev.set_param(dev, cmd.name, cmd.value) :
                    () -> raw_dev.read_signal(dev, cmd.name)

                result = call_with_timeout(operation, t)
                if result === :timeout || result isa Exception
                    healthy = false
                    # A timed-out write may already have reached the instrument.
                    if result isa Exception && retry_after_error(dev, result) && !cancelled() && _recover!(cmd.source) && !cancelled()
                        result = call_with_timeout(operation, t)
                    end
                end

                if result === :timeout || result isa Exception
                    healthy = false
                    _respond!(cmd.reply, result === :timeout ? :timeout : :error)
                    detail = result === :timeout ? "timeout" : sprint(showerror, result)
                    action = setting ? "setting" : "reading"
                    if !(setting && cmd.cancelled())
                        put!(event_ch, DeviceError("Device failure $action $(name).$(cmd.name): $detail", cmd.source))
                    end
                elseif cancelled()
                    _respond!(cmd.reply, :cancelled)
                elseif setting
                    _respond!(cmd.reply, result === nothing ? :ok : result)
                else
                    _respond!(cmd.reply, result)
                end
            end
        end
    finally
        close(cmd_ch)
        if connected && dev !== nothing
            try
                raw_dev.abort_device(dev)
            catch ex
                put!(event_ch, DeviceError("Abort failed on $(name): $(sprint(showerror, ex))"))
            end
            try
                raw_dev.close_device(dev)
            catch ex
                put!(event_ch, DeviceError("Close failed on $(name): $(sprint(showerror, ex))"))
            end
        end
        close(event_ch)
    end
end

struct RawDevice
    connect_device::Function
    init_device::Function
    set_param::Function
    read_signal::Function
    abort_device::Function
    close_device::Function
    t::Float64 # seconds
    device_cmd::Channel{DeviceCommand}
    device_events::Channel{SystemEvent}
end

function _mock_common_device()
    RawDevice(
        () -> Dict{Symbol,Any}(
            :params => Dict{Symbol,Any}(
                :target_power => 1.0,
                :power => 1.0,
                :ang_power => 0.35,
                :wl => 550.0,
                :shutter => true,
                :frames => 1,
                :acq_time => 0.1,
            ),
        ),
        dev -> :ok,
        (dev, param, value) -> begin
            dev[:params][param] = value
            :ok
        end,
        (dev, signal) -> begin
            params = dev[:params]
            if signal == :power
                target = Float64(get(params, :target_power, 1.0))
                return max(target + 0.02 * randn(), 0.0)
            elseif signal == :target_power
                return Float64(get(params, :target_power, 1.0))
            elseif signal == :ang_power
                return Float64(get(params, :ang_power, 0.35))
            elseif signal == :shutter
                return params[:shutter]
            elseif signal == :wl
                return Float64(get(params, :wl, 550.0))
            elseif signal == :calibr_fun
                return (x,y) -> y
            end
            return rand()
        end,
        dev -> nothing,
        dev -> nothing,
        1.0,
        Channel{DeviceCommand}(32),
        Channel{SystemEvent}(32),
    )
end

# ---- Mock hardware ----
MockDevice() = _mock_common_device()

function MockCamDevice()
    RawDevice(
        () -> Dict{Symbol,Any}(
            :params => Dict{Symbol,Any}(
                :wl => 550.0,
                :frames => 1,
                :acq_time => 0.1,
            ),
        ),
        dev -> :ok,
        (dev, param, value) -> begin
            dev[:params][param] = value
            :ok
        end,
        (dev, signal) -> begin
            params = dev[:params]
            if signal != :spectrum
                return get(params, signal, 0.0)
            end

            n = 1024
            frames = max(Int(round(Float64(get(params, :frames, 1)))), 1)
            wl = Float64(get(params, :wl, 550.0))
            x = collect(1.0:1.0:n)
            center = 400.0 + 120.0 * sin(wl / 65.0)
            amp = 900.0 + 180.0 * cos(wl / 45.0)
            width = 24.0

            acc = zeros(Float64, n)
            for _ in 1:frames
                acc .+= 120.0 .+ amp .* exp.(-((x .- center) .^ 2) ./ (2.0 * width^2)) .+ 30.0 .* randn(n)
            end
            return acc ./ frames
        end,
        dev -> nothing,
        dev -> nothing,
        1.0,
        Channel{DeviceCommand}(32),
        Channel{SystemEvent}(32),
    )
end

function call_with_timeout(f, timeout; late_cleanup=Returns(nothing))
    task = Threads.@spawn try
        f()
    catch ex
        ex
    end
    if timedwait(() -> istaskdone(task), timeout) == :ok
        return fetch(task)
    end

    # Keep the actor as the sole owner until the driver actually returns.
    Log.printlog("Device operation exceeded its timeout; waiting for the driver to release the resource")
    result = fetch(task)
    if !(result isa Exception || result === :timeout)
        late_cleanup(result)
    end
    return :timeout
end

end
