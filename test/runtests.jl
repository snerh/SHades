using Test
using DataFrames: DataFrame

module SHadesLite

include(joinpath(@__DIR__, "..", "src", "domain.jl"))
include(joinpath(@__DIR__, "..", "src", "parameters.jl"))
include(joinpath(@__DIR__, "..", "src", "parameters_parser.jl"))
include(joinpath(@__DIR__, "..", "src", "state.jl"))
include(joinpath(@__DIR__, "..", "src", "device_manager.jl"))
include(joinpath(@__DIR__, "..", "src", "app_events.jl"))
include(joinpath(@__DIR__, "..", "src", "time_utils.jl"))
include(joinpath(@__DIR__, "..", "src", "dataset_io.jl"))
include(joinpath(@__DIR__, "..", "src", "persistence.jl"))
include(joinpath(@__DIR__, "..", "src", "app_logic.jl"))
include(joinpath(@__DIR__, "..", "src", "measurement.jl"))
include(joinpath(@__DIR__, "..", "src", "power.jl"))
include(joinpath(@__DIR__, "..", "src", "app_controller.jl"))
include(joinpath(@__DIR__, "..", "src", "reducer.jl"))

end

using .SHadesLite.AppLogic
using .SHadesLite.AppController: Controller, load_presets!, save_presets!, append_preset!, delete_preset_at!, build_preset, publish_focus_params!, refresh_lifecycle!, connect_devices!, init_devices!, disconnect_devices!, toggle_power_stabilization!, select_output_dir!, start_scan!, start_focus!, stop_measurement!
using .SHadesLite.AppEvents: SyncRawParams, DirectoryLoaded, SetDeviceLifecycle
using .SHadesLite.DatasetIO
using .SHadesLite.DeviceManager: DeviceHub, DeviceCommand, ConnectDevice, InitDevice, DisconnectDevice, GetDeviceStatus, DeviceError, ReadSignal, SetParameter
using .SHadesLite.Parameters
using .SHadesLite.ParameterParser
using .SHadesLite.Persistence: PresetSpec, ensure_required_params, load_presets, save_presets, next_preset_name
using .SHadesLite.State
using .SHadesLite.TimeUtils: parse_duration_seconds, try_parse_duration_seconds
using .SHadesLite.Reducer: reduce!
using .SHadesLite.Power: _should_retarget, _power_step!, LaserPowerUpdate,
    PowerCommand, PowerStabilizationChanged, StartStab, StopStab, power_loop
using .SHadesLite.Measurement: MeasurementContext, _measurement_step!, _capture_background!
using .SHadesLite.DeviceManager: _request!

function make_controller(;
    device_hub=DeviceHub(Dict{Symbol,Channel{DeviceCommand}}()),
    load_dir=dir -> Dict{Symbol,Any}[],
    load_presets=() -> PresetSpec[],
    save_presets=presets -> nothing,
)
    event_ch = Channel{Any}(32)
    meas_cmd = Channel{Any}(32)
    power_cmd = Channel{Any}(32)
    controller = Controller(
        event_ch,
        meas_cmd,
        power_cmd,
        device_hub,
        load_dir,
        load_presets,
        save_presets,
        (params, output_dir) -> (kind=:start_measurement, params=params, output_dir=output_dir),
        () -> (kind=:stop_measurement,),
        params -> (kind=:update_params, params=params),
        () -> (kind=:start_power,),
        () -> (kind=:stop_power,),
    )
    return controller, event_ch, meas_cmd, power_cmd
end

function make_device_hub()
    cmd = Channel{DeviceCommand}(32)
    connected = Ref(false)
    initialized = Ref(false)

    task = @async begin
        for req in cmd
            if req isa ConnectDevice
                connected[] = true
                put!(req.reply, :ok)
            elseif req isa InitDevice
                if connected[]
                    initialized[] = true
                    put!(req.reply, :ok)
                else
                    put!(req.reply, :not_connected)
                end
            elseif req isa DisconnectDevice
                connected[] = false
                initialized[] = false
                put!(req.reply, :ok)
            elseif req isa GetDeviceStatus
                put!(req.reply, (connected=connected[], initialized=initialized[], healthy=true))
            end
        end
    end

    return DeviceHub(Dict(:laser => cmd)), cmd, task
end

@testset "Axis parser" begin
    ax = parse_axis_spec(:wl, "500:2:504")
    @test ax isa RangeAxis
    @test collect(ax.range) == [500.0, 502.0, 504.0]

    dax = parse_axis_spec(:sol_wl, "=round(wl/40)*20")
    @test dax isa DependentAxis
    @test dax.depends_on == :wl
    @test dax.f(503.0) == 260.0
end

@testset "Raw param validation" begin
    errs = validate_raw_params([
        :wl => "500:2:504",
        :sol_wl => "=round(wl/40)*20",
        :inter => "\"SIG\"",
        :acq_time => "100 ms",
    ])
    @test isempty(errs)

    bad = validate_raw_params([
        :wl => "500:0:504",
        :sol_wl => "=",
        :acq_time => "100 parsecs",
    ])
    @test haskey(bad, :wl)
    @test haskey(bad, :sol_wl)
    @test haskey(bad, :acq_time)
end

@testset "Time utils" begin
    @test parse_duration_seconds("100 ms") == 0.1
    @test parse_duration_seconds("12 s") == 12.0
    @test parse_duration_seconds("250 us") == 0.00025
    @test parse_duration_seconds("2") == 2.0
    @test try_parse_duration_seconds("wat") === nothing
end

@testset "State sync and focus plan" begin
    state = AppState()
    sync_raw_params!(state, [
        :wl => "500:2:504",
        :sol_wl => "=round(wl/40)*20",
    ])

    @test length(state.measurement.raw_params) == 2
    @test state.measurement.scan_params !== nothing
    @test length(state.measurement.scan_params.axes) == 2

    set_raw_param!(state, :power, "1.0")
    @test any(p -> p.first == :power && p.second == "1.0", state.measurement.raw_params)
    @test state.measurement.scan_params !== nothing

    base_axes = copy(state.measurement.scan_params.axes)
    focus_axes = focus_scan_params(state.measurement.scan_params)
    @test length(state.measurement.scan_params.axes) == length(base_axes)
    @test count(ax -> ax isa LoopAxis && ax.name == :loop, focus_axes.axes) == 1
    @test any(ax -> ax isa LoopAxis && ax.name == :loop && ax.stop === nothing, focus_axes.axes)
end

@testset "Running state keeps current scan plan" begin
    state = AppState()
    sync_raw_params!(state, [:wl => "500:2:504"])
    original_plan = state.measurement.scan_params

    state.measurement_state = State.Running
    sync_raw_params!(state, [:wl => "broken"])

    @test state.measurement.scan_params === original_plan
    @test state.measurement.raw_params == [:wl => "broken"]
end

@testset "Fixed params for live focus updates" begin
    fixed = collect_fixed_params([
        :wl => "500",
        :inter => "\"SIG\"",
        :sol_wl => "=round(wl/40)*20",
    ])

    @test fixed[:wl] == 500.0
    @test fixed[:inter] == "SIG"
    @test !haskey(fixed, :sol_wl)
end

@testset "Controller config and directory loading" begin
    saved = Ref(PresetSpec[])
    controller, events, _, _ = make_controller(
        load_dir=dir -> [Dict{Symbol,Any}(:wl => 500.0, :sig => 1.0)],
        load_presets=() -> [PresetSpec("Preset 1", [:wl => "500"])],
        save_presets=presets -> (saved[] = copy(presets)),
    )

    presets = load_presets!(controller)
    @test length(presets) == 1
    @test presets[1].name == "Preset 1"
    @test presets[1].params == ensure_required_params([:wl => "500"])

    result = select_output_dir!(controller, "demo")
    @test result.ok
    ev = take!(events)
    @test ev isa DirectoryLoaded
    @test ev.dir == "demo"
    @test ev.points[1][:wl] == 500.0

    updated = append_preset!(controller, presets, build_preset(presets, [:wl => "510"]))
    @test length(updated) == 2
    @test saved[][2].name == "Preset 2"
    updated = delete_preset_at!(controller, updated, 1)
    @test length(updated) == 1
    @test saved[][1].name == "Preset 2"
end

@testset "Controller measurement commands" begin
    controller, events, meas_cmd, _ = make_controller()
    state = AppState()
    state.devices.connected = true
    state.devices.initialized = true
    state.session.config.dir = "out"

    raw = [
        :wl => "500:2:504",
        :sol_wl => "=round(wl/40)*20",
    ]

    result = start_scan!(controller, state, raw)
    @test result.ok
    @test result.started
    ev = take!(events)
    @test ev isa SyncRawParams
    @test ev.values == raw
    cmd = take!(meas_cmd)
    @test cmd.kind == :start_measurement
    @test cmd.output_dir == "out"
    @test cmd.params isa ScanAxisSet

    result = start_focus!(controller, state, raw)
    @test result.ok
    ev = take!(events)
    @test ev isa SyncRawParams
    cmd = take!(meas_cmd)
    @test cmd.kind == :start_measurement
    @test cmd.output_dir === nothing
    @test count(ax -> ax isa LoopAxis && ax.name == :loop, cmd.params.axes) == 1

    stop_measurement!(controller)
    @test take!(meas_cmd).kind == :stop_measurement
end

@testset "Controller lifecycle and power actions" begin
    hub, cmd_ch, task = make_device_hub()
    controller, events, _, power_cmd = make_controller(device_hub=hub)
    state = AppState()

    refresh_lifecycle!(controller)
    ev = take!(events)
    @test ev isa SetDeviceLifecycle
    @test !ev.connected
    @test !ev.initialized

    connect_devices!(controller)
    ev = take!(events)
    @test ev.connected
    @test !ev.initialized

    init_devices!(controller)
    ev = take!(events)
    @test ev.connected
    @test ev.initialized

    result = toggle_power_stabilization!(controller, state, true)
    @test !result.ok
    ev = take!(events)
    @test ev isa SetDeviceLifecycle
    @test occursin("power stabilization", ev.message)

    state.devices.connected = true
    state.devices.initialized = true
    result = toggle_power_stabilization!(controller, state, true)
    @test result.ok
    @test take!(power_cmd).kind == :start_power

    disconnect_devices!(controller)
    @test take!(power_cmd).kind == :stop_power
    ev = take!(events)
    @test !ev.connected
    @test !ev.initialized

    close(cmd_ch)
    wait(task)
end

@testset "Controller validation keeps commands pure" begin
    controller, events, meas_cmd, _ = make_controller()
    state = AppState()

    result = start_scan!(controller, state, [:wl => "broken"])
    @test !result.ok
    @test !result.started
    ev = take!(events)
    @test ev isa SyncRawParams
    ev = take!(events)
    @test ev isa SetDeviceLifecycle
    @test occursin("before scan", ev.message)
    @test !isready(meas_cmd)

    live = publish_focus_params!(controller, [
        :wl => "500",
        :inter => "\"SIG\"",
        :sol_wl => "=round(wl/40)*20",
    ])
    @test live.ok
    @test live.updated
    cmd = take!(meas_cmd)
    @test cmd.kind == :update_params
    @test cmd.params[:wl] == 500.0
    @test cmd.params[:inter] == "SIG"
    @test !haskey(cmd.params, :sol_wl)
end

@testset "Reducer isolates power errors" begin
    state = AppState()
    state.measurement_state = State.Running
    state.power_state = State.Stabilizing

    reduce!(state, DeviceError("Power loop failed: Read timeout pd.power"))
    @test state.measurement_state == State.Running
    @test state.power_state == State.ErrorPower

    reduce!(state, DeviceError("Read timeout ell.gp"))
    @test state.measurement_state == State.Error
    @test state.power_state == State.ErrorPower
end

@testset "Power loop deadband" begin
    @test !_should_retarget(0.2, 0.2001)
    @test _should_retarget(0.2, 0.207)
    @test !_should_retarget(0.0, deg2rad(0.001))
    @test _should_retarget(0.0, deg2rad(0.005))
    @test _should_retarget(0.0, deg2rad(0.02))

    pd_ch = Channel{Any}(16)
    ell_ch = Channel{Any}(16)
    moved = Ref(false)
    measured = Ref(1000.0)
    response = Ref(:ok)

    pd_task = @async begin
        for cmd in pd_ch
            if cmd isa ReadSignal
                if cmd.name == :target_power
                    put!(cmd.reply, 1000.0)
                elseif cmd.name == :power
                    put!(cmd.reply, measured[])
                else
                    put!(cmd.reply, 0.0)
                end
            end
        end
    end

    ell_task = @async begin
        for cmd in ell_ch
            if cmd isa ReadSignal && cmd.name == :ang_power
                put!(cmd.reply, 0.2)
            elseif cmd isa SetParameter && cmd.name == :ang_power
                moved[] = true
                put!(cmd.reply, response[])
            end
        end
    end

    manager = (devices=Dict(:pd => pd_ch, :ell => ell_ch),)
    event_ch = Channel{Any}(16)
    _power_step!(event_ch, manager)
    @test take!(event_ch) isa LaserPowerUpdate
    @test !moved[]

    for invalid in (0.0, -0.5, NaN, Inf)
        measured[] = invalid
        @test_throws ErrorException _power_step!(event_ch, manager)
    end
    @test !isready(event_ch)
    @test !moved[]

    measured[] = 1.0
    response[] = :error
    @test_throws ErrorException _power_step!(event_ch, manager)
    @test moved[]

    close(pd_ch)
    close(ell_ch)
    wait(pd_task)
    wait(ell_task)
end

@testset "Preset persistence and dataset IO" begin
    mktempdir() do d
        preset_path = joinpath(d, "presets.jsonl")
        presets = [
            PresetSpec("Preset 1", [:wl => "500", :acq_time => "100 ms"]),
            PresetSpec("Preset 2", [:wl => "600", :acq_time => "2 s"]),
        ]
        save_presets(preset_path, presets)
        loaded = load_presets(preset_path)
        @test length(loaded) == 2
        @test loaded[1].name == "Preset 1"
        @test loaded[1].params[1] == (:wl => "500")
        @test any(==(:acq_time => "100 ms"), loaded[1].params)
        @test next_preset_name(loaded) == "Preset 3"

        dat_path = joinpath(d, "sample.dat")
        point = Dict{Symbol,Any}(:wl => 500.0, :acq_time => "100 ms")
        data = [1.0, 3.0, 2.0]
        DatasetIO.save_raw_file(dat_path, point, DataFrame(cam_int=data))
        point2, data2 = DatasetIO.load_raw_file(dat_path)
        @test point2[:wl] == 500.0
        @test point2[:acq_time] == "100 ms"
        @test data2.cam_int == data

        pts = DatasetIO.import_dir(d, (p, df) -> Dict{Symbol,Any}(:wl => p[:wl], :sig => maximum(df.:cam_int) - minimum(df.:cam_int)))
        @test length(pts) == 1
        @test pts[1][:sig] == 2.0
        @test haskey(pts[1], :__file_path)
    end
end

@testset "Repeated measurements archive data and record new spectra" begin
    mktempdir() do dir
        commands = Channel{DeviceCommand}(8)
        hub = DeviceHub(Dict(:pd => commands, :spec => commands, :cam => commands))
        events = Channel{Any}(8)
        spectrum = Ref([1.0, 3.0, 2.0])
        power = Ref(0.1)
        shutter = Ref(true)
        server = @async for cmd in commands
            if cmd isa SetParameter
                cmd.name == :shutter && (shutter[] = cmd.value)
                put!(cmd.reply, :ok)
            elseif cmd.name == :power
                put!(cmd.reply, power[])
            elseif cmd.name == :shutter
                put!(cmd.reply, shutter[])
            elseif cmd.name == :calibr_fun
                put!(cmd.reply, (center, pixel) -> center + pixel)
            elseif cmd.name == :spectrum
                put!(cmd.reply, spectrum[])
            end
        end

        try
            params = Dict{Symbol,Any}(:sol_wl => 500.0)
            ctx = MeasurementContext(copy(params), zeros(3))
            _measurement_step!(events, hub, ctx, params, 1; output_dir=dir)
            first_step = take!(events)
            path = first_step.file_path
            @test first_step.cam_df.cam_int == spectrum[]
            @test isfile(path)
            first_bytes = read(path)

            spectrum[] = [2.0, 6.0, 4.0]
            power[] = 0.2
            _measurement_step!(events, hub, ctx, params, 1; output_dir=dir)
            second_step = take!(events)
            @test !second_step.reused
            @test second_step.cam_df.cam_int == spectrum[]
            @test second_step.point[:real_power] == 0.2
            @test read(path * ".back") == first_bytes
            second_bytes = read(path)

            power[] = 0.3
            _measurement_step!(events, hub, ctx, params, 1; output_dir=dir)
            take!(events)
            @test read(path * ".1.back") == second_bytes
            @test read(path * ".back") == first_bytes
            @test load_raw_file(path)[1][:real_power] == 0.3
            @test length(import_dir(dir, (params, _) -> params)) == 1

            bad_spectrum = Dict{Symbol,Any}(:sol_wl => 500.0)
            spectrum[] = Float64[]
            @test_throws ErrorException _measurement_step!(events, hub, ctx, bad_spectrum, 1; output_dir=dir)
            @test load_raw_file(path)[1][:real_power] == 0.3
            @test !isfile(path * ".2.back")

            close(commands)
            wait(server)
        finally
            isopen(commands) && close(commands)
        end
    end
end

@testset "Failed background restores shutter" begin
    commands = Channel{DeviceCommand}(8)
    hub = DeviceHub(Dict(:spec => commands, :cam => commands))
    shutter_positions = Bool[]
    server = @async for cmd in commands
        if cmd isa SetParameter
            cmd.name == :shutter && push!(shutter_positions, cmd.value)
            put!(cmd.reply, :ok)
        else
            put!(cmd.reply, cmd.name == :shutter ? true : :error)
        end
    end
    try
        @test_throws ErrorException _capture_background!(hub, Dict{Symbol,Any}())
        @test shutter_positions == [false, true]
    finally
        close(commands)
        wait(server)
    end
end

@testset "Power stop cancels in-progress step" begin
    pd = Channel{DeviceCommand}(8)
    ell = Channel{DeviceCommand}(8)
    hub = DeviceHub(Dict(:pd => pd, :ell => ell))
    commands = Channel{PowerCommand}(8)
    events = Channel{Any}(8)
    task = @async power_loop(commands, events, hub)
    try
        put!(commands, StartStab())
        @test take!(events).active
        target = take!(pd)
        @test target.name == :target_power
        put!(target.reply, 1.0)
        power = take!(pd)
        @test power.name == :power

        put!(commands, StopStab())
        stopped = take!(events)
        @test stopped isa PowerStabilizationChanged && !stopped.active
        lock(power.reply) do
            isopen(power.reply) && put!(power.reply, 0.1)
        end
        @test timedwait(() -> !isopen(power.reply), 1.0) == :ok
        @test !isready(ell)
    finally
        close(commands)
        wait(task)
    end
end

@testset "Device requests have bounded queue and reply waits" begin
    commands = Channel{DeviceCommand}(1)
    put!(commands, ReadSignal(:existing, Channel(1)))
    @test _request!(commands, reply -> ReadSignal(:power, reply); timeout_s=0.03) === :timeout
    @test take!(commands).name == :existing

    @test _request!(commands, reply -> ReadSignal(:power, reply); timeout_s=0.03) === :timeout
    @test !isopen(take!(commands).reply)
    close(commands)
    @test _request!(commands, reply -> ReadSignal(:power, reply)) === :closed
end
