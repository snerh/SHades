module Measurement
include("devices/raw/Log.jl")

using Statistics
using ..Domain
using ..Parameters
using ..DeviceManager
using ..DatasetIO
using ..TimeUtils
import DataFrames as DF

export MeasurementCommand, StartMeasurement, StopMeasurement, ShutdownMeasurement, UpdateMeasurementParams
export measurement_loop, MeasurementStarted, MeasurementStep, MeasurementDone, MeasurementStopped

abstract type MeasurementCommand end

struct StartMeasurement <: MeasurementCommand
    params::ScanAxisSet
    output_dir::Union{Nothing,String}
end
StartMeasurement(params::ScanAxisSet) = StartMeasurement(params, nothing)

struct StopMeasurement <: MeasurementCommand end
struct ShutdownMeasurement <: MeasurementCommand end
struct UpdateMeasurementParams <: MeasurementCommand
    params::Dict{Symbol,Any}
end

struct MeasurementStarted <: SystemEvent
    output_dir::Union{Nothing,String}
end

struct MeasurementStep <: SystemEvent
    index::Int
    point::Point
    cam_df::DF.DataFrame
    #spectrum::Spectrum
    file_path::Union{Nothing,String}
    reused::Bool
end

struct MeasurementDone <: SystemEvent end
struct MeasurementStopped <: SystemEvent end

mutable struct MeasurementContext
    oldp::Dict{Symbol,Any}
    back::Vector{Float64}
end

function _stop_running!(running_task, stop_requested)
    if running_task !== nothing && !istaskdone(running_task)
        stop_requested[] = true
        wait(running_task)
    end
    return nothing
end

function _set_param!(manager, dev::Symbol, name::Symbol, value)
    result = request_device!(manager, dev, reply -> SetParameter(name, value, reply))
    result === :ok || error("SetParameter failed: device=$dev, name=$name, response=$result")
    return nothing
end

function _read_signal(manager, dev::Symbol, name::Symbol)
    result = request_device!(manager, dev, reply -> ReadSignal(name, reply))
    result isa Symbol && error("ReadSignal failed: device=$dev, name=$name, response=$result")
    return result
end

function _hub_ready(manager)::Bool
    try
        return devices_ready(manager)
    catch
        return false
    end
end

function _to_float_vector(x)
    if x isa AbstractVector
        return Float64.(collect(x))
    elseif x isa Number
        return [Float64(x)]
    end
    return Float64.(collect(x))
end

_fname_atom(v) = replace(string(v), r"[^0-9A-Za-z._-]+" => "_")

function _as_seconds(v)
    return TimeUtils.parse_duration_seconds(v)
end

_frames(p::Dict{Symbol,Any}) = Int(round(Float64(get(p, :frames, 1))))

#function _normalize_params!(p::Dict{Symbol,Any})
#    if haskey(p, :sol_wl)
#        p[:sol_wl] = round(Float64(p[:sol_wl]) / 20.0) * 20.0
#    end
#    return p
#end

function _apply_new_params!(oldp::Dict{Symbol,Any}, newp::Dict{Symbol,Any}, manager, stop_requested)
    Log.printlog("====================================")
    Log.printlog("Apply new parameters: ",newp)
    for (k, v) in newp
        stop_requested[] && break
        Log.printlog("Setting ",k," to val ",v)
        if get(oldp, k, :__none__) == v
            continue
        end

        if k == :wl
            _set_param!(manager, :laser, :wl, Float64(v))
        elseif k == :inter || k == :interaction
            _set_param!(manager, :laser, :interaction, String(v))
        elseif k == :sol_wl
            _set_param!(manager, :spec, :wl, Float64(v))
        elseif k == :slit
            _set_param!(manager, :spec, :slit, Float64(v))
        elseif k == :gratting
            _set_param!(manager, :spec, :gratting, Float64(v))
        elseif k == :acq_time || k == :time_s
            _set_param!(manager, :cam, :acq_time, _as_seconds(v))
        elseif k == :frames
            _set_param!(manager, :cam, :frames, _frames(newp))
        elseif k == :power
            _set_param!(manager, :pd, :target_power, Float64(v))
        elseif k == :analyzer || k == :analizer
            _set_param!(manager, :ell, :analyzer, Float64(v))
        elseif k == :polarizer
            _set_param!(manager, :ell, :polarizer, Float64(v))
        elseif k == :temp || k == :camera_temp || k == :cam_temp
            _set_param!(manager, :cam, :temp, Float64(v))
        end
    end
    return copy(newp)
end

function _acquire_with_back(manager, p::Dict{Symbol,Any}, back::Union{Nothing,Vector{Float64}})
    _set_param!(manager, :cam, :acq_time, _as_seconds(get(p, :acq_time, get(p, :time_s, 0.1))))
    _set_param!(manager, :cam, :frames, _frames(p))
    data = _to_float_vector(_read_signal(manager, :cam, :spectrum))
    back === nothing && return data
    length(back) == length(data) || error("Background and camera spectrum have different lengths")
    return data .- back
end

function _capture_background!(manager, p::Dict{Symbol,Any})
    previous = _read_signal(manager, :spec, :shutter)
    # Older devices may report no cached position before the first measurement.
    restore_to = previous isa Bool ? previous : true
    try
        _set_param!(manager, :spec, :shutter, false)
        return _acquire_with_back(manager, p, nothing)
    finally
        _set_param!(manager, :spec, :shutter, restore_to)
    end
end

function _walk_axes_measurement!(
    axes::Vector{ScanAxis},
    i::Int,
    body::Function,
    stop_requested,
    p::Dict{Symbol,Any}=Dict{Symbol,Any}(),
    stem::String=""
)
    stop_requested[] && return :stop
    if i > length(axes)
        file_stem = isempty(stem) ? "point" : (endswith(stem, "_") ? stem[1:end-1] : stem)
        return body(copy(p), file_stem)
    end

    ax = axes[i]
    name = axis_name(ax)

    if ax isa ListAxis
        for el in ax.values
            stop_requested[] && return :stop
            p[name] = el
            chunk = "$(name)_$(_fname_atom(el))_"
            res = _walk_axes_measurement!(axes, i + 1, body, stop_requested, p, stem * chunk)
            res == :stop && return :stop
        end
        return :continue
    elseif ax isa RangeAxis
        for el in ax.range
            stop_requested[] && return :stop
            p[name] = el
            chunk = "$(name)_$(_fname_atom(el))_"
            res = _walk_axes_measurement!(axes, i + 1, body, stop_requested, p, stem * chunk)
            res == :stop && return :stop
        end
        return :continue
    elseif ax isa FixedAxis
        p[name] = ax.value
        return _walk_axes_measurement!(axes, i + 1, body, stop_requested, p, stem)
    elseif ax isa DependentAxis
        haskey(p, ax.depends_on) || error("DependentAxis $(ax.name) depends on missing $(ax.depends_on)")
        p[name] = ax.f(p[ax.depends_on])
        return _walk_axes_measurement!(axes, i + 1, body, stop_requested, p, stem)
    elseif ax isa MultiDependentAxis
        vals = map(dep -> get(p, dep, nothing), ax.depends_on)
        any(isnothing, vals) && error("MultiDependentAxis $(ax.name) has missing dependency")
        p[name] = ax.f(vals...)
        return _walk_axes_measurement!(axes, i + 1, body, stop_requested, p, stem)
    elseif ax isa LoopAxis
        ax.step == 0 && error("LoopAxis step cannot be 0")
        v = ax.start
        while true
            stop_requested[] && return :stop
            if ax.stop !== nothing
                if (ax.step > 0 && v > ax.stop) || (ax.step < 0 && v < ax.stop)
                    return :continue
                end
            end
            p[name] = v
            chunk = "$(name)_$(_fname_atom(v))_"
            res = _walk_axes_measurement!(axes, i + 1, body, stop_requested, p, stem * chunk)
            res == :stop && return :stop
            v += ax.step
        end
    end

    return _walk_axes_measurement!(axes, i + 1, body, stop_requested, p, stem)
end

function _first_point(scan_axes::ScanAxisSet)
    firstp = Ref{Union{Nothing,Dict{Symbol,Any}}}(nothing)
    _walk_axes_measurement!(scan_axes.axes, 1, (p, _stem) -> begin
        firstp[] = p
        return :stop
    end, Ref(false))
    return something(firstp[], Dict{Symbol,Any}())
end

function _scan_center(point)
    center = get(point, :sol_wl, nothing)
    center isa Real && isfinite(center) || error("A finite sol_wl is required for wavelength calibration")
    return center
end

function _measurement_start!(manager, scan_axes::ScanAxisSet, stop_requested)
    stop_requested[] && return nothing
    first_point = _first_point(scan_axes)
    _scan_center(first_point)

    if has_axis(scan_axes, :power)
        _set_param!(manager, :pd, :target_power, 0.0001)
    end

    oldp = _apply_new_params!(Dict{Symbol,Any}(), first_point, manager, stop_requested)
    stop_requested[] && return nothing
    back = _capture_background!(manager, first_point)
    #sleep(0.1)

    return MeasurementContext(oldp, back)
end

function _point_wl(p::Dict{Symbol,Any}, fallback::Int)
    if haskey(p, :wl)
        return Float64(p[:wl])
    elseif haskey(p, :wavelength)
        return Float64(p[:wavelength])
    end
    return Float64(fallback)
end

function new_point(p, df)
    sig = isempty(df) ? NaN : maximum(df.:cam_int) - median(df.:cam_int)
    t_s = _as_seconds(get(p, :acq_time, get(p, :time_s, 0.1)))

    new_p = copy(p)
    new_p[:time_s] = t_s
    new_p[:sig] = sig
    return new_p
end

function _measurement_step!(
    event_ch,
    manager,
    ctx::MeasurementContext,
    point::Dict{Symbol,Any},
    step_index::Int;
    output_dir::Union{Nothing,String}=nothing,
    stem::String="point",
    stop_requested=Ref(false),
)
    #p = copy(point) раньше здесь была копия, надо проверить, не ломает ли это что-то
    stop_requested[] && return :stop
    center = _scan_center(point)
    ctx.oldp = _apply_new_params!(ctx.oldp, point, manager, stop_requested)
    stop_requested[] && return :stop
    file_path = output_dir === nothing ? nothing : abspath(output_dir, "$(stem).dat")

    calibrate = _read_signal(manager, :spec, :calibr_fun)
    stop_requested[] && return :stop
    calibrate isa Function || error("Spectrometer did not return a calibration function")
    data = _acquire_with_back(manager, point, ctx.back)
    stop_requested[] && return :stop
    wavelengths = [calibrate(center, pixel) for pixel in eachindex(data)]
    all(isfinite, wavelengths) || error("Spectrometer returned non-finite wavelengths")
    df = DF.DataFrame(cam_wl=wavelengths, cam_int=data)

    real_power = try
        Float64(_read_signal(manager, :pd, :power))
    catch
        NaN
    end

    stop_requested[] && return :stop
    point_payload = new_point(point, df)
    point_payload[:real_power] = real_power
    if file_path !== nothing
        point_payload[:__file_path] = file_path
        DatasetIO.save_raw_file(file_path, point_payload, df)
    end

    put!(event_ch, MeasurementStep(step_index, point_payload, df, file_path, false))
    return :continue
end

function _run_measurement!(event_ch, manager, scan_axes::ScanAxisSet, output_dir::Union{Nothing,String}, stop_requested, live_params)
    step_index = Ref(0)
    output_dir !== nothing && mkpath(output_dir)
    put!(event_ch, MeasurementStarted(output_dir))
    ctx = _measurement_start!(manager, scan_axes, stop_requested)
    if ctx === nothing
        put!(event_ch, MeasurementStopped())
        return nothing
    end

    body = function (p::Dict{Symbol,Any}, stem::String)
        stop_requested[] && return :stop
        step_index[] += 1
        p_eff = copy(p)
        lp = live_params[]
        if !isempty(lp)
            merge!(p_eff, lp)
        end
        return _measurement_step!(event_ch, manager, ctx, p_eff, step_index[]; output_dir, stem, stop_requested)
    end

    res = _walk_axes_measurement!(scan_axes.axes, 1, body, stop_requested)
    if res == :stop || stop_requested[]
        put!(event_ch, MeasurementStopped())
    else
        put!(event_ch, MeasurementDone())
    end
    return nothing
end

function measurement_loop(cmd_ch, event_ch, manager)
    running_task = nothing
    stop_requested = Ref(false)
    live_params = Ref(Dict{Symbol,Any}())

    try
        while isopen(cmd_ch)
            cmd = try
                take!(cmd_ch)
            catch ex
                ex isa InvalidStateException ? break : rethrow(ex)
            end

            isopen(cmd_ch) || break
            if cmd isa StartMeasurement
                _stop_running!(running_task, stop_requested)
                stop_requested = Ref(false)
                live_params[] = Dict{Symbol,Any}()
                if !_hub_ready(manager)
                    put!(event_ch, DeviceError("Devices are not initialized. Run Connect/Init first."))
                    continue
                end
                isopen(cmd_ch) || break
                running_task = @async begin
                    try
                        _run_measurement!(event_ch, manager, cmd.params, cmd.output_dir, stop_requested, live_params)
                    catch ex
                        put!(event_ch, DeviceError("Measurement loop failed: $(sprint(showerror, ex))"))
                    end
                end
            elseif cmd isa StopMeasurement
                _stop_running!(running_task, stop_requested)
                live_params[] = Dict{Symbol,Any}()
            elseif cmd isa ShutdownMeasurement
                _stop_running!(running_task, stop_requested)
                break
            elseif cmd isa UpdateMeasurementParams
                merge!(live_params[], cmd.params)
            end
        end
    finally
        try
            _stop_running!(running_task, stop_requested)
        finally
            close(event_ch)
        end
    end
end

end
