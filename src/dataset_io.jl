module DatasetIO

using JSON
using DataFrames
import CSV
using ..Domain

export save_raw_file, load_raw_file, import_dir

const SAVE_LOCK = ReentrantLock()

function _backup_path(path::AbstractString)
    backup = path * ".back"
    index = 1
    while ispath(backup) || islink(backup)
        backup = path * "." * string(index) * ".back"
        index += 1
    end
    return backup
end

function save_raw_file(path::AbstractString, params::Dict{Symbol,Any}, df::DataFrame)
    json = JSON.json(params)
    mktemp(dirname(abspath(path))) do staged, io
        println(io, "# ", json)
        CSV.write(io, df; header=false, delim=' ', append=true)
        close(io)
        lock(SAVE_LOCK) do
            if islink(path)
                throw(ArgumentError("Measurement destination is a symbolic link: $path"))
            elseif isfile(path)
                # Publish a complete backup before replacing the original.
                mktemp(dirname(staged)) do backup_stage, backup_io
                    close(backup_io)
                    cp(path, backup_stage; force=true)
                    Base.Filesystem.rename(backup_stage, _backup_path(path))
                end
            elseif ispath(path)
                throw(ArgumentError("Measurement destination is not a regular file: $path"))
            end
            Base.Filesystem.rename(staged, path)
        end
    end
    return path
end

function load_raw_file(path::AbstractString)
    data = Float64[]
    open(path, "r") do io
        s = readline(io)
        header = s[2:end]
        point = Dict(JSON.parse(header, dicttype=Dict{Symbol,Any}))

        df = CSV.read(path, DataFrame; comment="#", header=false, )
        if ncol(df) == 1
            rename!(df, [1 => :cam_int])
        elseif ncol(df) == 2
            rename!(df, [1 => :cam_wl, 2 => :cam_int])
        end
            
        return point, df
    end
end

function import_dir(path::AbstractString, point_builder::Function)
    files = readdir(abspath(path), join=true, sort=true)
    dat_files = filter(file -> isfile(file) && endswith(lowercase(file), ".dat"), files)
    isempty(dat_files) && return Point[]

    return map(dat_files) do file
        point, df = load_raw_file(file)
        new_p = point_builder(point, df)
        new_p[:__file_path] = file
        new_p
    end
end

end
