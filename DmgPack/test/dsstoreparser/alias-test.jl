using Test
using Dates
using DmgPack.DSStoreParser
using DmgPack.DSStoreParser.MacAlias: Alias, VolumeInfo, TargetInfo, parse_alias, isalias, target_path

const ALIAS_FIXTURES = joinpath(@__DIR__, "fixtures")

@testset "MacAlias: version 2" begin
    bytes = read(joinpath(ALIAS_FIXTURES, "v2.alias"))
    @test isalias(bytes)
    a = parse_alias(bytes)
    @test a.version == 2
    @test a.appinfo == zeros(UInt8, 4)

    v = a.volume
    @test v.name == "Ünïcödé Vol"                       # from the Unicode tag
    @test v.creation_date == DateTime(2026, 11, 5, 7, 15, 50, 500)  # high-res tag
    @test v.fs_type == "H+"
    @test v.disk_type === :ejectable
    @test v.attribute_flags == 3330
    @test v.fs_id == "\0\0"
    @test v.posix_path == "/Volumes/Ünïcödé Vol"

    t = a.target
    @test t.kind === :file
    @test t.filename == "bg 😀.png"
    @test t.folder_cnid == 18
    @test t.cnid == 19
    @test t.creation_date == DateTime(2026, 11, 12, 12, 0, 0, 250)
    @test t.creator_code == "8BIM"
    @test t.type_code == "PNGf"
    @test t.levels_from == -1 && t.levels_to == -1
    @test t.folder_name == ".background"
    @test t.cnid_path == UInt32[2, 18]
    @test t.carbon_path == "Ünïcödé Vol:.background:bg 😀.png"
    @test t.posix_path == "/.background/bg 😀.png"
    @test t.user_home_prefix_len == 3

    # Undecoded tags are kept: driver name (6) and an unknown tag (99)
    @test a.extra == [6 => Vector{UInt8}("drv"), 99 => UInt8[1, 2, 3]]

    # Nested alias of the disk image the volume was mounted from
    dmg = v.disk_image_alias
    @test dmg isa Alias
    @test dmg.volume.name == "Macintosh HD"
    @test dmg.volume.disk_type === :fixed
    @test dmg.target.filename == "Disk.dmg"
    @test dmg.target.creation_date == DateTime(2026, 1, 2, 3, 4, 5)
    @test target_path(dmg) == "/Users/me/Disk.dmg"

    @test target_path(a) == "/Volumes/Ünïcödé Vol/.background/bg 😀.png"
    @test sprint(show, a) == "Alias(\"/Volumes/Ünïcödé Vol/.background/bg 😀.png\")"
    @test occursin("version 2, file", sprint(show, MIME("text/plain"), a))
    @test parse_alias(copy(bytes)) == a
end

@testset "MacAlias: version 3" begin
    bytes = read(joinpath(ALIAS_FIXTURES, "v3.alias"))
    @test isalias(bytes)
    a = parse_alias(bytes)
    @test a.version == 3
    @test a.target.kind === :folder
    @test a.target.filename == "Pictures"
    @test a.target.folder_cnid == 2
    @test a.target.cnid == 4242
    @test a.target.creation_date == DateTime(2025, 6, 2, 9, 30, 0, 750)
    @test a.target.creator_code === nothing
    @test a.target.type_code === nothing
    @test a.volume.name == "Data"
    @test a.volume.fs_type == "H+\0\0"
    @test a.volume.disk_type === :fixed
    @test a.volume.attribute_flags == 0x80
    @test a.volume.creation_date == DateTime(2025, 6, 1, 8, 0, 0)
    @test target_path(a) == "/System/Volumes/Data/Users/me/Pictures"
end

@testset "MacAlias: invalid input" begin
    bytes = read(joinpath(ALIAS_FIXTURES, "v2.alias"))
    @test !isalias(UInt8[])
    @test !isalias(UInt8[0x01, 0x02, 0x03])
    @test !isalias(read(joinpath(ALIAS_FIXTURES, "rich.bplist")))
    @test !isalias(bytes[1:100])                        # shorter than its record size
    @test_throws Exception parse_alias(bytes[1:100])

    bad_version = copy(bytes); bad_version[8] = 0x07
    @test !isalias(bad_version)
    @test_throws Exception parse_alias(bad_version)

    no_terminator = copy(bytes)
    no_terminator[end-3:end] .= 0x00                    # tag -1 replaced by tag 0, length 0
    @test_throws Exception parse_alias(no_terminator)
end

@testset "DSStore: Finder file from a disk image" begin
    # .DS_Store of a mounted application disk image (/Volumes/Claude)
    path = joinpath(ALIAS_FIXTURES, "claude-dmg.DS_Store")
    records = collect(DSStore(path))
    @test [(r.filename, r.kind) for r in records] ==
          [(".", :bwsp), (".", :icvp), (".", :vSrn), ("Applications", :Iloc), ("Claude.app", :Iloc)]

    d = read_dsstore(path)
    @test d["Applications"][:Iloc] == (473, 195)
    @test d["Claude.app"][:Iloc] == (197, 195)
    @test d["."][:vSrn] == 1
    @test d["."][:bwsp]["WindowBounds"] == "{{100, 100}, {654, 444}}"
    @test d["."][:bwsp]["ContainerShowSidebar"] === true

    icvp = d["."][:icvp]
    @test icvp["iconSize"] == 140.0
    @test icvp["backgroundType"] == 2
    a = icvp["backgroundImageAlias"]
    @test a isa Alias
    @test target_path(a) == "/Volumes/Claude/.background/background.tiff"
    @test a.version == 2
    @test a.volume.name == "Claude"
    @test a.volume.disk_type === :ejectable
    @test a.volume.attribute_flags == 0xd02
    @test a.volume.creation_date == DateTime(2026, 11, 5, 7, 15, 50)
    @test a.target.filename == "background.tiff"
    @test a.target.folder_name == ".background"
    @test (a.target.folder_cnid, a.target.cnid) == (18, 19)
    @test a.target.cnid_path == UInt32[18]
    @test a.target.creation_date == DateTime(2026, 11, 5, 7, 15, 50)
end
