# A large volume: a single file of zeros, packed with HFSPlusBackend and unpacked again. Images
# past 4 GiB may hit 32-bit limits in the tools; raise SIZE to probe them. The file starts sparse,
# but packing and unpacking each write it out in full, so the test needs about twice SIZE of free
# temporary disk space.

import DmgPack
using DmgPack: pack, unpack, HFSPlusBackend
using Test

const SIZE = 5 * 1024^3                          # 3 GiB

root = mktempdir()
open(joinpath(root, "zeros.bin"), "w") do io
    truncate(io, SIZE)                           # an empty file of SIZE bytes, all zeros
end

@testset "$(SIZE ÷ 1024^3) GiB file" begin
    dmg = joinpath(mktempdir(), "Large.dmg")
    pack(root, dmg; volume_name = "Large", backend = HFSPlusBackend())

    Sys.isapple() && @test success(`hdiutil verify $dmg`)

    unpacked = mktempdir()
    @test unpack(dmg, unpacked).volume_name == "Large"

    # The file comes back at full size, all zeros, read in 64 MiB pieces
    path = joinpath(unpacked, "zeros.bin")
    @test filesize(path) == SIZE
    @test open(path) do io
        buffer = Vector{UInt8}(undef, 64 * 1024^2)
        while !eof(io)
            n = readbytes!(io, buffer)
            all(iszero, view(buffer, 1:n)) || return false
        end
        return true
    end
end
