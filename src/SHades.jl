module SHades

include("domain.jl")
include("parameters.jl")
include("parameters_parser.jl")
include("state.jl")
include("device_manager.jl")
include("app_events.jl")
include("time_utils.jl")
include("dataset_io.jl")
include("measurement.jl")
include("power.jl")
include("view/plot_render.jl")
include("processing.jl")
include("persistence.jl")
include("app_logic.jl")
include("app_controller.jl")
include("view/gtk_ui.jl")
include("reducer.jl")
include("devices/raw/raw_devices.jl")
include("devices/raw/Log.jl")


using .Domain
using .Parameters
using .ParameterParser
using .State
using .DeviceManager
using .AppEvents
using .TimeUtils
using .DatasetIO
using .Measurement
using .Power
using .Processing
using .Persistence
using .PlotRender
using .AppLogic
using .AppController
using .Reducer
using .GtkUI
using .RawDevices

export AppRuntime, run, run_real, stop!
export start_measurement!, stop_measurement!
#export start_power_stabilization!, stop_power_stabilization!, set_target_power!
export start_gtk_ui!
export save_plot_dat, save_plot_png
export save_spectrum_dat, save_spectrum_png

mutable struct AppRuntime
    state::AppState
    devices::Vector{RawDevice}
    device_hub::DeviceHub
    meas_cmd::Channel{MeasurementCommand}
    power_cmd::Channel{PowerCommand}
    ui_events::Channel{SystemEvent}
    ui_cmd::Channel{UICommand}
    tasks::Vector{Task}
    service_tasks::Tuple{Task,Task}
    shutdown_task::Union{Nothing,Task}
end

function _start_runtime(devices::Vector{RawDevice}, device_hub::DeviceHub)

    state = AppState()

    meas_cmd = Channel{MeasurementCommand}(16)
    meas_events = Channel{SystemEvent}(32)

    power_cmd = Channel{PowerCommand}(16)
    power_events = Channel{SystemEvent}(32)

    ui_events = Channel{SystemEvent}(32)
    ui_cmd = Channel{UICommand}(16)

    name_by_channel = Dict{Channel{DeviceCommand},Symbol}()
    for (name, ch) in device_hub.devices
        name_by_channel[ch] = name
    end
    Log.printlog("Start_runtime: name_by_channel = ",name_by_channel)

    driver_timeouts = Dict(dev.device_cmd => 5 * dev.t + 15 for dev in devices)
    device_hub = DeviceHub(device_hub.devices, Dict(name => driver_timeouts[ch] for (name, ch) in device_hub.devices))
    device_tasks = [@async device_loop(dev, get(name_by_channel, dev.device_cmd, :device)) for dev in devices]
    t_measure = @async measurement_loop(meas_cmd, meas_events, device_hub)
    t_power = @async power_loop(power_cmd, power_events, device_hub)

    # Центральный event bus
    event_bus = Channel{SystemEvent}(64)

    t_fwd_meas = @async forward(meas_events, event_bus)
    t_fwd_power = @async forward(power_events, event_bus)
    t_fwd_dev = [@async forward(dev.device_events, event_bus) for dev in devices]
    t_fwd_ui = @async forward(ui_events, event_bus)

    t_bus_closer = @async begin
        wait(t_fwd_meas)
        wait(t_fwd_power)
        for t in t_fwd_dev
            wait(t)
        end
        wait(t_fwd_ui)
        close(event_bus)
    end

    # UI event pump (Gtk должен вызывать reduce! из main thread)
    t_reducer = @async begin
        for ev in event_bus
            try
                cmd = reduce!(state, ev)
                _notify_ui!(ui_cmd, cmd)
            catch ex
                @warn "Reducer failed on event" event_type=string(typeof(ev)) exception=(ex, catch_backtrace())
            end
        end
        close(ui_cmd)
    end

    tasks = Task[]
    append!(tasks, device_tasks)
    append!(tasks, Task[t_measure, t_power, t_fwd_meas, t_fwd_power])
    append!(tasks, t_fwd_dev)
    append!(tasks, Task[t_fwd_ui, t_bus_closer, t_reducer])
    return AppRuntime(state, devices, device_hub, meas_cmd, power_cmd, ui_events, ui_cmd, tasks,
                      (t_measure, t_power), nothing)
end

function run()
    md = MockDevice()
    md_cam = MockCamDevice()
    device_hub = DeviceHub(Dict(
        :laser => md.device_cmd,
        :spec => md.device_cmd,
        :ell => md.device_cmd,
        :cam => md_cam.device_cmd,
        :pd => md.device_cmd,
    ))
    return _start_runtime(RawDevice[md, md_cam], device_hub)
end

function run_real(; kwargs...)
    real = RawDevices.build_real_devices(; kwargs...)
    return _start_runtime(real.devices, real.hub)
end

function forward(src, dst)
    for ev in src
        put!(dst, ev)
    end
end

function _close_if_open!(ch)
    isopen(ch) && close(ch)
    return nothing
end

function _notify_ui!(ui_cmd::Channel{UICommand}, cmd::UICommand)
    lock(ui_cmd) do
        isopen(ui_cmd) || return nothing
        if !isready(ui_cmd)
            put!(ui_cmd, cmd)
        elseif cmd isa PlotUpdate
            take!(ui_cmd)
            put!(ui_cmd, cmd)
        end
    end
    return nothing
end

function stop!(runtime::AppRuntime; timeout_s::Real=2.0)
    isfinite(timeout_s) && timeout_s >= 0 || throw(ArgumentError("Invalid shutdown timeout"))
    if runtime.shutdown_task === nothing
        _close_if_open!(runtime.meas_cmd)
        _close_if_open!(runtime.power_cmd)
        _close_if_open!(runtime.ui_events)
        runtime.shutdown_task = @async begin
            try
                for task in runtime.service_tasks
                    try
                        wait(task)
                    catch ex
                        @warn "Application service failed during shutdown" exception=(ex, catch_backtrace())
                    end
                end
            finally
                for dev in runtime.devices
                    _close_if_open!(dev.device_cmd)
                end
            end
        end
    end

    status = timedwait(() -> all(istaskdone, runtime.tasks), timeout_s)
    if status != :ok
        @warn "Application shutdown is still waiting for tasks" pending=count(t -> !istaskdone(t), runtime.tasks)
    end
    return runtime.state
end

start_measurement!(runtime::AppRuntime, params::ScanAxisSet; output_dir::Union{Nothing,String}=nothing) =
    put!(runtime.meas_cmd, StartMeasurement(params, output_dir))
stop_measurement!(runtime::AppRuntime) = put!(runtime.meas_cmd, StopMeasurement())

#start_power_stabilization!(runtime::AppRuntime) = put!(runtime.power_cmd, StartStab())
#stop_power_stabilization!(runtime::AppRuntime) = put!(runtime.power_cmd, StopStab())
#set_target_power!(runtime::AppRuntime, value::Real) = put!(runtime.power_cmd, SetTargetPower(Float64(value)))

function start_gtk_ui!(runtime::AppRuntime; config_path::AbstractString="preset.json", title::AbstractString="SHades2.1")
    controller = AppController.Controller(
        runtime.ui_events,
        runtime.meas_cmd,
        runtime.power_cmd,
        runtime.device_hub,
        dir -> DatasetIO.import_dir(dir, Measurement.new_point),
        () -> Persistence.load_presets(config_path),
        presets -> Persistence.save_presets(config_path, presets),
        (params, output_dir) -> StartMeasurement(params, output_dir),
        () -> StopMeasurement(),
        params -> UpdateMeasurementParams(params),
        () -> StartStab(),
        () -> StopStab(),
    )
    try
        return GtkUI.start_gtk_ui!(runtime.state, runtime.ui_cmd, controller; title)
    finally
        stop!(runtime)
    end
end

end
