using Test
using Dates
using DmgPack.DSStoreParser
using DmgPack.DSStoreParser: DSStore, Record, value, read_dsstore
import DmgPack.DSStoreParser.BinaryPlist: read_binary_plist, parse_binary_plist, parse_binary_plist_from_hex, UID

const FIXTURES = joinpath(@__DIR__, "fixtures")
fixture(name) = joinpath(FIXTURES, name)

@testset "BinaryPlist edge cases" begin
    d = read_binary_plist(fixture("rich.bplist"))
    @test d["unicode"] == "Ünïcödé ✓ 😀"
    @test d["neg"] === -42
    @test d["big"] === 2^40
    @test d["maxint"] === typemax(Int64)
    @test d["minint"] === typemin(Int64)
    @test d["u64max"] == Int128(typemax(UInt64))
    @test d["float"] === 3.25
    @test d["date"] == DateTime(2026, 11, 12, 12, 0, 0)
    @test d["data"] == UInt8[0x00, 0x01, 0xff]
    @test d["yes"] === true
    @test d["no"] === false
    @test d["nested"] == Dict("list" => Any[1, "two", 3.0, Any[true]])
    @test d["long_list"] == collect(0:299)
    @test d["long_string"] == "x"^100

    # IO and byte-vector entry points agree, including when the IO is not at position 0
    bytes = read(fixture("rich.bplist"))
    @test parse_binary_plist(bytes) == d
    io = IOBuffer(vcat(UInt8[0xaa, 0xbb], bytes))
    skip(io, 2)
    @test parse_binary_plist(io) == d
    @test parse_binary_plist_from_hex(bytes2hex(read(joinpath(@__DIR__, "test.bplist")))) ==
          read_binary_plist(joinpath(@__DIR__, "test.bplist"))

    # Malformed input raises an error instead of returning garbage
    @test_throws Exception parse_binary_plist(UInt8[])
    @test_throws Exception parse_binary_plist(codeunits("not a plist at all, definitely not one"))
    @test_throws Exception parse_binary_plist(bytes[1:end-10])
end

@testset "DSStore: single leaf with all value types" begin
    store = DSStore(fixture("small.DS_Store"))
    @test store.header.levels == 0
    records = collect(store)
    @test length(records) == length(store) == 15
    @test all(r -> r isa Record, records)

    # Records come out in file order: case-insensitive filename, then code
    @test [(r.filename, r.kind) for r in records] == [
        (".", :bwsp), (".", :icvl), (".", :icvp), (".", :pict), (".", :vSrn),
        ("App.app", :ICVO), ("App.app", :Iloc), ("App.app", :cmmt), ("App.app", :dscl),
        ("App.app", :fwvh), ("App.app", :logS), ("App.app", :modD), ("App.app", :pict),
        ("Applications", :Iloc), ("Ünïcödé 😀.txt", :Iloc),
    ]

    d = read_dsstore(fixture("small.DS_Store"))
    @test d["."][:bwsp] == Dict("ShowStatusBar" => false, "WindowBounds" => "{{200, 120}, {600, 360}}",
                                "SidebarWidth" => 180, "ShowToolbar" => true)
    # Alias records are decoded: icvp["backgroundImageAlias"] and the legacy pict record
    v2 = DSStoreParser.MacAlias.parse_alias(read(fixture("v2.alias")))
    v3 = DSStoreParser.MacAlias.parse_alias(read(fixture("v3.alias")))
    @test d["."][:icvp] == Dict("iconSize" => 128.0, "arrangeBy" => "none", "labelOnBottom" => true,
                                "backgroundType" => 2, "backgroundImageAlias" => v2)
    @test d["."][:pict] == v3
    @test d["."][:vSrn] === 1
    @test d["."][:icvl] == "icnv"
    @test d["Applications"][:Iloc] == (450, 170)
    @test d["App.app"][:Iloc] == (150, 170)
    @test d["App.app"][:cmmt] == "Ünïcödé comment ✓ 😀"
    @test d["App.app"][:dscl] === true
    @test d["App.app"][:ICVO] === false
    @test d["App.app"][:fwvh] === 300
    @test d["App.app"][:logS] === 1234567890123
    @test d["App.app"][:modD] == DateTime(2026, 11, 12, 12, 0, 0)
    @test d["App.app"][:pict] == UInt8[0x01, 0x02, 0x03]
    @test d["Ünïcödé 😀.txt"][:Iloc] == (10, 20)

    dtypes = Dict((r.filename, r.kind) => r.dtype for r in records)
    @test dtypes[(".", :bwsp)] == :blob
    @test dtypes[(".", :icvl)] == :typeid
    @test dtypes[(".", :vSrn)] == :u32
    @test dtypes[("App.app", :cmmt)] == :utf16str
    @test dtypes[("App.app", :dscl)] == :bool
    @test dtypes[("App.app", :fwvh)] == :u16
    @test dtypes[("App.app", :logS)] == :u64
    @test dtypes[("App.app", :modD)] == :mactime
end

@testset "DSStore: records on internal nodes" begin
    small = collect(DSStore(fixture("small.DS_Store")))
    store = DSStore(fixture("small_tree.DS_Store"))
    @test store.header.levels == 1
    tree = collect(store)
    @test [(r.filename, r.kind, r.dtype, r.data) for r in tree] ==
          [(r.filename, r.kind, r.dtype, r.data) for r in small]
    @test read_dsstore(fixture("small_tree.DS_Store")) == read_dsstore(fixture("small.DS_Store"))
end

@testset "DSStore: empty" begin
    store = DSStore(fixture("empty.DS_Store"))
    @test length(store) == 0
    @test isempty(collect(store))
    @test read_dsstore(fixture("empty.DS_Store")) == Dict{String, Dict{Symbol, Any}}()
end

@testset "DSStore: multi-level B-tree" begin
    store = DSStore(fixture("large.DS_Store"))
    @test store.header.levels == 3
    @test length(store) == 500
    records = collect(store)
    @test length(records) == 500
    @test [r.filename for r in records] == [string("file", lpad(i, 5, '0'), ".txt") for i in 1:500]
    @test all(r -> r.kind === :Iloc, records)
    @test [value(r) for r in records] == [(i, 2i) for i in 1:500]

    # Iterating twice gives the same result
    @test [r.filename for r in store] == [r.filename for r in records]

    # Reading from an IO works the same as from a path
    open(fixture("large.DS_Store")) do io
        @test length(collect(DSStore(io))) == 500
    end
end

@testset "read_dsstore from IO" begin
    path = fixture("small.DS_Store")
    d = read_dsstore(path)
    @test read_dsstore(IOBuffer(read(path))) == d
    @test open(read_dsstore, path) == d
    @test read_dsstore(DSStore(path)) == d

    # Read from the start of the stream regardless of its position
    io = IOBuffer(read(path))
    seekend(io)
    @test read_dsstore(io) == d
    @test read_dsstore(io) == d          # and again from the same buffer

    # A buffer that was just written to (position at the end)
    out = IOBuffer()
    write_dsstore(out, d)
    @test read_dsstore(out) == d

    # Multi-level tree through an IOBuffer
    @test read_dsstore(IOBuffer(read(fixture("large.DS_Store")))) == read_dsstore(fixture("large.DS_Store"))

    @test_throws ArgumentError read_dsstore(IOBuffer(UInt8[]))
    @test_throws ArgumentError read_dsstore(IOBuffer(read(fixture("rich.bplist"))))
end

@testset "DSStore: invalid input" begin
    @test_throws ArgumentError DSStore(IOBuffer(UInt8[]))
    @test_throws ArgumentError DSStore(IOBuffer(read(fixture("rich.bplist"))))
    bytes = read(fixture("small.DS_Store"))
    @test_throws ArgumentError DSStore(IOBuffer(bytes[1:100]))   # truncated root block
end
