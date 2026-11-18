using Test
using Dates
using DmgPack.DSStoreParser
using DmgPack.DSStoreParser: DSStore, Record, value, read_dsstore, write_dsstore
using DmgPack.DSStoreParser.BinaryPlist: parse_binary_plist, read_binary_plist, serialize_binary_plist, UID
using DmgPack.DSStoreParser.MacAlias: Alias, parse_alias, serialize_alias

const WFIXTURES = joinpath(@__DIR__, "fixtures")
wfixture(name) = joinpath(WFIXTURES, name)

# Check that the header, allocated blocks and free list tile the allocator's
# 2^31-byte address space exactly, with every block aligned to its size.
function check_allocator(bytes::Vector{UInt8})
    be32(i) = ntoh(reinterpret(UInt32, bytes[i+1:i+4])[1])   # i: 0-based file offset
    rootoff, rootsize = be32(8), be32(12)
    p = 4 + rootoff
    nblocks = be32(p); p += 8
    addrs = [be32(p + 4k) for k in 0:nblocks-1]
    p += 4 * (nblocks + mod(-Int(nblocks), 256))
    ntoc = be32(p); p += 4
    for _ in 1:ntoc
        p += 1 + bytes[p+1] + 4
    end
    spans = [(UInt32(0), UInt32(32))]
    append!(spans, [(a & ~UInt32(0x1f), UInt32(1) << (a & 0x1f)) for a in addrs if a != 0])
    for w in 0:31
        n = be32(p); p += 4
        append!(spans, [(be32(p + 4k), UInt32(1) << w) for k in 0:n-1]); p += 4n
    end
    @assert p - 4 - rootoff <= rootsize
    sort!(spans)
    pos = UInt64(0)
    for (off, size) in spans
        off == pos && off % size == 0 || return false
        pos += size
    end
    pos == UInt64(1) << 31
end

roundtrip(d) = (io = IOBuffer(); write_dsstore(io, d); bytes = take!(io); (read_dsstore(IOBuffer(bytes)), bytes))

@testset "BinaryPlist writer" begin
    for f in [joinpath(@__DIR__, "test.bplist"), wfixture("rich.bplist")]
        d = read_binary_plist(f)
        @test parse_binary_plist(serialize_binary_plist(d)) == d
    end
    x = Dict("ints" => Any[0, 255, 256, 65536, 2^32, -1, typemin(Int64), Int128(typemax(UInt64))],
             "float" => 1.5, "f32" => 2.5f0, "str" => "plain", "uni" => "ü 😀", "long" => "z"^40,
             "data" => UInt8[0, 1, 2], "null" => nothing, "yes" => true, "no" => false,
             "date" => DateTime(2026, 11, 13, 21, 53, 0, 125), "uid" => UID(70000),
             "nested" => Dict("a" => Any[Any[], Dict{String, Any}()]), "set" => Set{Any}([1, "a"]),
             "tuple" => (1, "b"), "many" => collect(1:300))
    y = parse_binary_plist(serialize_binary_plist(x))
    @test y == merge(x, Dict("tuple" => Any[1, "b"]))
    @test_throws ArgumentError serialize_binary_plist(Dict(1 => 2))
    @test_throws ArgumentError serialize_binary_plist(Dict("a" => 1 + 2im))
    selfref = Any[]; push!(selfref, selfref)
    @test_throws ArgumentError serialize_binary_plist(selfref)
end

@testset "MacAlias writer" begin
    v3 = read(wfixture("v3.alias"))
    @test serialize_alias(parse_alias(v3)) == v3                 # byte-identical
    v2 = parse_alias(read(wfixture("v2.alias")))
    @test parse_alias(serialize_alias(v2)) == v2

    # The alias Finder wrote into a real disk image is reproduced byte for byte
    icvp = only(r for r in DSStore(wfixture("claude-dmg.DS_Store")) if r.kind === :icvp)
    raw = parse_binary_plist(icvp.data)["backgroundImageAlias"]
    @test serialize_alias(parse_alias(raw)) == raw

    a = parse_alias(raw)
    T = typeof(a.target)
    badkind = Alias(a.appinfo, 2, a.volume,
                    T((k === :kind ? :symlink : getfield(a.target, k) for k in fieldnames(T))...), a.extra)
    @test_throws ArgumentError serialize_alias(badkind)
    early = Alias(a.appinfo, 2, a.volume,
                  T((k === :creation_date ? DateTime(1900) : getfield(a.target, k) for k in fieldnames(T))...), a.extra)
    @test_throws ArgumentError serialize_alias(early)
    @test_throws ArgumentError serialize_alias(Alias(a.appinfo, 4, a.volume, a.target, a.extra))
end

@testset "Record from values" begin
    cases = [
        (:fwvh, 300, :u16), (:icvt, 12, :u16), (:fwsw, 180, :u32), (:vSrn, 1, :u32),
        (:logS, 1234567890123, :u64), (:ph1S, 8192, :u64), (:abcd, 2^40, :u64), (:abcd, 7, :u32),
        (:modD, DateTime(2026, 11, 13, 12, 0, 0, 500), :mactime),
        (:vstl, "icnv", :typeid), (:icvl, "icnv", :typeid),
        (:cmmt, "Ünïcödé 😀", :utf16str), (:abcd, "free text", :utf16str),
        (:dscl, true, :bool), (:abcd, false, :bool),
        (:Iloc, (450, 170), :blob), (:bwsp, Dict("ShowToolbar" => true), :blob),
        (:pict, parse_alias(read(wfixture("v3.alias"))), :blob), (:info, UInt8[1, 2, 3], :blob),
    ]
    for (code, v, dtype) in cases
        rec = Record("f", code, v)
        @test rec.dtype === dtype
        @test value(rec) == v
    end
    @test Record("f", "Iloc", (1, 2)).kind === :Iloc
    # Aliases inside plists are encoded and decoded again
    a = parse_alias(read(wfixture("v2.alias")))
    @test value(Record(".", :icvp, Dict("backgroundImageAlias" => a, "iconSize" => 64.0)))["backgroundImageAlias"] == a

    @test_throws ArgumentError Record("f", :vSrn, -1)
    @test_throws ArgumentError Record("f", :fwvh, 70000)
    @test_throws ArgumentError Record("f", :vstl, "toolong")
    @test_throws ArgumentError Record("f", :abcd, (1, 2))      # tuples are only known for Iloc
    @test_throws ArgumentError Record("f", :toolong, 1)
    @test_throws ArgumentError Record("f", :modD, 5)
end

@testset "write_dsstore round trip: $name" for name in
        ["claude-dmg.DS_Store", "small.DS_Store", "small_tree.DS_Store", "large.DS_Store", "empty.DS_Store"]
    path = wfixture(name)
    d = read_dsstore(path)
    d2, bytes = roundtrip(d)
    @test d2 == d
    @test check_allocator(bytes)

    # Raw records (as iterated) are written byte for byte
    recs = collect(DSStore(path))
    io = IOBuffer(); write_dsstore(io, recs); bytes = take!(io)
    recs2 = collect(DSStore(IOBuffer(bytes)))
    @test [(r.filename, r.kind, r.dtype, r.data) for r in recs2] ==
          [(r.filename, r.kind, r.dtype, r.data) for r in recs]
    @test check_allocator(bytes)
end

@testset "write_dsstore: the user's example" begin
    dsstore = read_dsstore(wfixture("claude-dmg.DS_Store"))
    mktempdir() do dir
        out = joinpath(dir, ".DS_Store")
        write_dsstore(out, dsstore)
        @test read_dsstore(out) == dsstore
        @test target_path(read_dsstore(out)["."][:icvp]["backgroundImageAlias"]) ==
              "/Volumes/Claude/.background/background.tiff"

        # Edit and write again
        dsstore["Claude.app"][:Iloc] = (200, 210)
        dsstore["README.txt"] = Dict{Symbol, Any}(:Iloc => (330, 400), :cmmt => "Read me")
        write_dsstore(out, dsstore)
        @test read_dsstore(out) == dsstore
    end
end

@testset "write_dsstore: layout" begin
    # Single leaf: header at 0, DSDB, one 4096-byte node, root block (as in Finder files)
    _, bytes = roundtrip(read_dsstore(wfixture("claude-dmg.DS_Store")))
    s = DSStore(IOBuffer(bytes))
    @test s.header.levels == 0
    @test length(s.header.offsets) == 3
    @test bytes[1:8] == [0x00, 0x00, 0x00, 0x01, UInt8('B'), UInt8('u'), UInt8('d'), UInt8('1')]

    # Records come out in Finder order regardless of input order
    d = Dict{String, Dict{Symbol, Any}}("b" => Dict(:Iloc => (1, 1)), "A" => Dict(:Iloc => (2, 2), :cmmt => "x"),
                                        "a2" => Dict(:Iloc => (3, 3)))
    io = IOBuffer(); write_dsstore(io, d)
    @test [(r.filename, r.kind) for r in DSStore(IOBuffer(take!(io)))] ==
          [("A", :Iloc), ("A", :cmmt), ("a2", :Iloc), ("b", :Iloc)]

    # Many variable-sized records: multi-level tree
    big = Dict{String, Dict{Symbol, Any}}()
    for i in 1:3000
        big["file$(lpad(i, 5, '0')).txt"] = Dict{Symbol, Any}(:Iloc => (i, 2i), :cmmt => "c$i " * "x"^(i % 60))
    end
    big["."] = Dict{Symbol, Any}(:bwsp => Dict("Pad" => "y"^3000))      # one ~3 KB record
    big2, bytes = roundtrip(big)
    @test big2 == big
    @test DSStore(IOBuffer(bytes)).header.levels >= 1
    @test check_allocator(bytes)
end

@testset "write_dsstore: invalid input" begin
    io = IOBuffer()
    @test_throws ArgumentError write_dsstore(io, [Record("a", :Iloc, (1, 2)), Record("a", :Iloc, (3, 4))])
    @test_throws ArgumentError write_dsstore(io, [Record("a", :info, zeros(UInt8, 5000))])
    @test_throws ArgumentError write_dsstore(io, Dict("a" => Dict(:Iloc => "not a tuple")))
end
