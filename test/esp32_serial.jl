using Test

module ESP32Drivers
include(joinpath(@__DIR__, "..", "src", "devices", "raw", "ESP32Serial.jl"))
include(joinpath(@__DIR__, "..", "src", "devices", "raw", "ELL.jl"))
include(joinpath(@__DIR__, "..", "src", "devices", "raw", "Power_web.jl"))
end

# Scripted full-duplex stream: a response is made available only upon a request.
mutable struct FirmwareStream <: IO
    replies::Vector{String}
    requests::Vector{String}
    input::IOBuffer
    closed::Bool
end
FirmwareStream(replies) = FirmwareStream(collect(replies), String[], IOBuffer(), false)
Base.bytesavailable(s::FirmwareStream) = bytesavailable(s.input)
Base.read(s::FirmwareStream, ::Type{UInt8}) = read(s.input, UInt8)
function Base.write(s::FirmwareStream, request::String)
    bytesavailable(s) == 0 || error("Overlapping request")
    push!(s.requests, request)
    yield()
    s.input = IOBuffer(popfirst!(s.replies))
    return sizeof(request)
end
Base.close(s::FirmwareStream) = (s.closed = true; nothing)

const Transport = ESP32Drivers.ESP32Serial
const EllDriver = ESP32Drivers.ELL
const PowerDriver = ESP32Drivers.Power
function fake_handles(replies)
    io = FirmwareStream(replies)
    conn = Transport.Connection(io, ReentrantLock(), 2, false)
    return io, Transport.Handle(conn, "test", false), Transport.Handle(conn, "test", false)
end

@testset "ESP32 ELL and power protocol" begin
    io, ell, pd = fake_handles(["1PO00010000\r\n", "@POWER 2.125\r\n", "1POFFFFFFFF\r\n", "1HO00000010\r\n", "1GS00\r\n"])
    @test EllDriver.gp(ell, 1) ≈ pi / 2
    @test PowerDriver.get_pow(pd) == 2.125
    @test EllDriver.mr(ell, 1, -2pi / 262144) == -1
    @test EllDriver.go(ell, 1) == 16
    @test EllDriver.us(ell, 1) == (1, "GS", "00")
    @test io.requests == ["1gp\n", "@POWER?\n", "1mrFFFFFFFF\n", "1go\n", "1us\n"]
    Transport.close(ell)
    @test !io.closed
    Transport.close(ell)
    @test !io.closed
    Transport.close(pd)
    @test io.closed
end

@testset "Shared requests do not interleave" begin
    io, ell, pd = fake_handles(["1PO00000000\r\n", "@POWER -0.25\r\n"])
    a = @async EllDriver.gp(ell, 1)
    b = @async PowerDriver.get_pow(pd)
    @test fetch(a) == 0
    @test fetch(b) == -0.25
    @test io.requests == ["1gp\n", "@POWER?\n"]
end

@testset "Firmware and malformed response errors" begin
    for response in ["!ELL AXIS_LOCKED", "!ELL TIMEOUT", "!ELL BUS_FAULT", "1GS09", "1GS00", "2PO00000000", "1PO00", "boot"]
        _, ell, _ = fake_handles([response * "\r\n"])
        @test_throws ErrorException EllDriver.ma(ell, 1, 0.0)
    end
    for response in ["@ERR NO_CAL_OR_K", "@ERR ADC_STALE", "@POWER NaN", "@POWER Inf", "@AVG 2", "@POWER"]
        _, _, pd = fake_handles([response * "\r\n"])
        @test_throws ErrorException PowerDriver.get_pow(pd)
    end
    io, ell, pd = fake_handles(["partial"])
    @test_throws ErrorException EllDriver.resp(ell, 1, "gp"; timeout=0.02)
    @test_throws ErrorException PowerDriver.get_pow(pd)
    @test length(io.requests) == 1 # no retry, no next request after desynchronization
    @test_throws ArgumentError EllDriver.resp(ell, 1, "in")
    @test_throws ArgumentError PowerDriver.command(pd, "@STOP\n@START")
end
