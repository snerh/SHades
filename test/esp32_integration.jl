using Test

module ESP32Integration
include(joinpath(@__DIR__, "..", "src", "device_manager.jl"))
include(joinpath(@__DIR__, "..", "src", "devices", "raw", "raw_devices.jl"))
end

@testset "ESP32 raw-device integration" begin
    raw = ESP32Integration.RawDevices
    manager = ESP32Integration.DeviceManager
    @test length(raw.build_real_devices().devices) == 5
    io = FirmwareStream(["@POWER 3.5\r\n", "@OK\r\n"])
    conn = raw.ESP32Serial.Connection(io, ReentrantLock(), 1, false)
    h = raw.ESP32Serial.Handle(conn, "integration", false)
    @test !manager.retry_after_error(h, ErrorException("ambiguous completion"))
    pd = raw.PowerWebDevice()
    @test pd.read_signal(h, :power) == 3.5
    pd.set_param(h, :target_power, 2.0)
    @test pd.read_signal(h, :target_power) == 2.0

    @test io.requests[end] == "@TARGET MW 2.0\n"
    io.replies = ["@ERR REJECTED\r\n"]
    @test_throws ErrorException pd.set_param(h, :target_power, 3.0)
    @test pd.read_signal(h, :target_power) == 2.0
    io.replies = ["@OK\r\n", "@OK\r\n"]
    @test pd.set_param(h, :stabilization, true) == :ok
    @test io.requests[end-1:end] == ["@TARGET MW 2.0\n", "@START\n"]
    io.replies = ["@STATUS MODE=STAB REASON=NONE\r\n", "@OK\r\n"]
    @test pd.set_param(h, :stabilization, false) == :ok
    @test io.requests[end-1:end] == ["@STATUS?\n", "@STOP\n"]
    io.replies = ["@STATUS MODE=IDLE REASON=NONE\r\n"]
    @test pd.set_param(h, :stabilization, false) == :ok
    @test io.requests[end] == "@STATUS?\n"
    empty!(io.requests)

    # Default init selects the preset axis, homes each stage, but never sends so.
    replies = ["@OK\r\n", "1PO00000000\r\n", "1GS00\r\n",
               "0PO00000000\r\n", "0GS00\r\n", "2PO00000000\r\n", "2GS00\r\n"]
    io.replies = copy(replies)
    ell = raw.EllDevice()
    @test ell.init_device(h) == :ok
    @test io.requests == ["@ID 1\n", "1ho0\n", "1gs\n", "0ho0\n", "0gs\n", "2ho0\n", "2gs\n"]
    io.replies = ["@STATUS MODE=STAB REASON=NONE\r\n", "@OK\r\n"]
    pd.close_device(h)
    @test io.requests[end-1:end] == ["@STATUS?\n", "@STOP\n"]
    @test io.closed
end

@testset "ESP32 power acknowledgements and cleanup" begin
    raw = ESP32Integration.RawDevices
    io = FirmwareStream(["@ERR REJECTED\r\n"])
    conn = raw.ESP32Serial.Connection(io, ReentrantLock(), 1, false)
    h = raw.ESP32Serial.Handle(conn, "errors", false)
    @test_throws ErrorException raw.Power.start(h)
    for value in (NaN, Inf, -1.0, 10.1)
        @test_throws ArgumentError raw.Power.set_target(h, value)
    end
    @test length(io.requests) == 1
    io.replies = ["@POWER 2\r\n"]
    @test_throws ErrorException raw.Power.set_target(h, 2.0)
    io.replies = ["@ERR REJECTED\r\n"]
    pd = raw.PowerWebDevice()
    @test_throws ErrorException pd.close_device(h)
    @test io.closed
    @test pd.close_device(h) === nothing
end
