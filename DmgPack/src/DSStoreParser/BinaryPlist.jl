module BinaryPlist

# Parser for Apple binary property lists ("bplist00").
#
# Format reference:
# - https://opensource.apple.com/source/CF/CF-550/CFBinaryPList.c
# - https://medium.com/@karaiskc/understanding-apples-binary-property-list-format-281e6da00dbd
#
# Layout:  header "bplist00" | objects | offset table | 32-byte trailer
#
# Trailer: 5 unused bytes, sort version (u8), offset table int size (u8),
#          object ref size (u8), number of objects (u64), top object (u64),
#          offset table offset (u64). All integers are big-endian.
#
# Type mapping:
#   null/fill -> nothing     bool -> Bool             int -> Int64 (Int128 for 16-byte ints)
#   real      -> Float64     date -> DateTime         data -> Vector{UInt8}
#   string    -> String      uid  -> UID              array -> Vector{Any}
#   set       -> Set{Any}    dict -> Dict{Any, Any}   (keys converted to String)

export parse_binary_plist, read_binary_plist, parse_binary_plist_from_hex, UID
export serialize_binary_plist, write_binary_plist

using Dates

const MAGIC = codeunits("bplist")
const HEADER_SIZE = 8
const TRAILER_SIZE = 32

# Reference date for plist dates (Core Foundation absolute time)
const CF_EPOCH = DateTime(2001, 1, 1)

"""
    UID(value)

Keyed-archiver object reference (`NSKeyedArchiver` UID), marker `0x8n`.
"""
struct UID
    value::UInt64
end

struct PlistError <: Exception
    msg::String
end
Base.showerror(io::IO, e::PlistError) = print(io, "Invalid binary plist: ", e.msg)

struct Plist{V<:AbstractVector{UInt8}}
    data::V
    offsets::Vector{Int}   # 0-based byte offsets of objects within `data`
    ref_size::Int
end

# Big-endian unsigned integer of `n` bytes starting at 0-based offset `pos`.
function read_be(data::AbstractVector{UInt8}, pos::Integer, n::Integer)
    pos + n <= length(data) || throw(PlistError("unexpected end of data at offset $pos"))
    result = UInt64(0)
    @inbounds for i in 1:n
        result = (result << 8) | data[pos + i]
    end
    result
end

function read_be128(data::AbstractVector{UInt8}, pos::Integer)
    pos + 16 <= length(data) || throw(PlistError("unexpected end of data at offset $pos"))
    result = UInt128(0)
    @inbounds for i in 1:16
        result = (result << 8) | data[pos + i]
    end
    result
end

function read_marker(p::Plist, pos::Int)
    0 <= pos < length(p.data) || throw(PlistError("object offset $pos out of range"))
    @inbounds p.data[pos + 1]
end

# Length of a variable-sized object. Returns (length, position of the payload).
function object_length(p::Plist, pos::Int, marker::UInt8)
    nibble = marker & 0x0f
    nibble != 0x0f && return Int(nibble), pos + 1
    intmarker = read_marker(p, pos + 1)
    intmarker & 0xf0 == 0x10 || throw(PlistError("expected integer length marker, got 0x$(string(intmarker, base=16))"))
    nbytes = 1 << (intmarker & 0x0f)
    nbytes <= 8 || throw(PlistError("length field too large"))
    len = read_be(p.data, pos + 2, nbytes)
    len <= length(p.data) || throw(PlistError("object length $len exceeds data size"))
    Int(len), pos + 2 + nbytes
end

function read_ref(p::Plist, pos::Int, i::Int)
    ref = read_be(p.data, pos + i * p.ref_size, p.ref_size)
    ref < length(p.offsets) || throw(PlistError("object reference $ref out of range"))
    Int(ref)
end

function parse_object(p::Plist, ref::Int, stack::Vector{Int})
    ref in stack && throw(PlistError("cyclic object reference"))
    push!(stack, ref)
    try
        _parse_object(p, p.offsets[ref + 1], stack)
    finally
        pop!(stack)
    end
end

function _parse_object(p::Plist, pos::Int, stack::Vector{Int})
    data = p.data
    marker = read_marker(p, pos)
    kind = marker & 0xf0
    nibble = marker & 0x0f

    if kind == 0x00
        marker == 0x08 && return false
        marker == 0x09 && return true
        (marker == 0x00 || marker == 0x0f) && return nothing  # null / fill
        throw(PlistError("unknown singleton marker 0x$(string(marker, base=16, pad=2))"))

    elseif kind == 0x10  # integer, 2^nibble bytes
        nbytes = 1 << nibble
        if nbytes <= 4
            return Int(read_be(data, pos + 1, nbytes))         # unsigned
        elseif nbytes == 8
            return reinterpret(Int64, read_be(data, pos + 1, 8))  # signed
        elseif nbytes == 16
            return reinterpret(Int128, read_be128(data, pos + 1))
        end
        throw(PlistError("unsupported integer size $nbytes"))

    elseif kind == 0x20  # real
        nbytes = 1 << nibble
        nbytes == 4 && return Float64(reinterpret(Float32, UInt32(read_be(data, pos + 1, 4))))
        nbytes == 8 && return reinterpret(Float64, read_be(data, pos + 1, 8))
        throw(PlistError("unsupported real size $nbytes"))

    elseif marker == 0x33  # date: Float64 seconds since 2001-01-01
        seconds = reinterpret(Float64, read_be(data, pos + 1, 8))
        return CF_EPOCH + Millisecond(round(Int64, seconds * 1000))

    elseif kind == 0x40  # data
        len, start = object_length(p, pos, marker)
        start + len <= length(data) || throw(PlistError("data object exceeds bounds"))
        return Vector{UInt8}(data[start+1:start+len])

    elseif kind == 0x50  # ASCII string
        len, start = object_length(p, pos, marker)
        start + len <= length(data) || throw(PlistError("string object exceeds bounds"))
        return String(data[start+1:start+len])

    elseif kind == 0x60  # UTF-16BE string, length in code units
        len, start = object_length(p, pos, marker)
        start + 2len <= length(data) || throw(PlistError("string object exceeds bounds"))
        units = UInt16[UInt16(data[start + 2i - 1]) << 8 | data[start + 2i] for i in 1:len]
        return transcode(String, units)

    elseif kind == 0x70  # UTF-8 string (bplist01 extension), length in bytes
        len, start = object_length(p, pos, marker)
        start + len <= length(data) || throw(PlistError("string object exceeds bounds"))
        return String(data[start+1:start+len])

    elseif kind == 0x80  # UID, nibble+1 bytes
        return UID(read_be(data, pos + 1, nibble + 1))

    elseif kind == 0xa0 || kind == 0xb0 || kind == 0xc0  # array / ordset / set
        len, start = object_length(p, pos, marker)
        items = Any[parse_object(p, read_ref(p, start, i), stack) for i in 0:len-1]
        return kind == 0xc0 ? Set{Any}(items) : items

    elseif kind == 0xd0  # dict: len key refs followed by len value refs
        len, start = object_length(p, pos, marker)
        dict = Dict{Any, Any}()
        for i in 0:len-1
            key = parse_object(p, read_ref(p, start, i), stack)
            key isa AbstractString || (key = string(key))
            dict[key] = parse_object(p, read_ref(p, start, len + i), stack)
        end
        return dict
    end

    throw(PlistError("unknown object marker 0x$(string(marker, base=16, pad=2))"))
end

"""
    parse_binary_plist(data::AbstractVector{UInt8})
    parse_binary_plist(io::IO)

Parse a binary property list. When given an `IO`, the plist is read from the
current position to the end of the stream.
"""
function parse_binary_plist(data::AbstractVector{UInt8})
    n = length(data)
    n >= HEADER_SIZE + TRAILER_SIZE || throw(PlistError("data too short ($n bytes)"))
    data[1:6] == MAGIC || throw(PlistError("missing 'bplist' magic"))
    version = String(data[7:8])
    version in ("00", "01") || throw(PlistError("unsupported version '$version'"))

    t = n - TRAILER_SIZE  # 0-based offset of the trailer
    offset_size = Int(data[t + 7])
    ref_size = Int(data[t + 8])
    nobjects = read_be(data, t + 8, 8)
    top_object = read_be(data, t + 16, 8)
    table_offset = read_be(data, t + 24, 8)

    1 <= offset_size <= 8 || throw(PlistError("invalid offset size $offset_size"))
    1 <= ref_size <= 8 || throw(PlistError("invalid object reference size $ref_size"))
    top_object < nobjects || throw(PlistError("top object $top_object out of range"))
    table_offset >= HEADER_SIZE && table_offset + nobjects * offset_size <= t ||
        throw(PlistError("offset table out of range"))

    offsets = Vector{Int}(undef, nobjects)
    for i in 1:nobjects
        off = read_be(data, Int(table_offset) + (i - 1) * offset_size, offset_size)
        HEADER_SIZE <= off < table_offset || throw(PlistError("object offset $off out of range"))
        offsets[i] = Int(off)
    end

    plist = Plist(data, offsets, ref_size)
    parse_object(plist, Int(top_object), Int[])
end

parse_binary_plist(io::IO) = parse_binary_plist(read(io))

"""
    read_binary_plist(filename)

Read and parse a binary property list file.
"""
read_binary_plist(filename::AbstractString) = parse_binary_plist(read(filename))

"""
    parse_binary_plist_from_hex(hex::AbstractString)

Parse a binary property list given as a hex string (whitespace is ignored).
"""
parse_binary_plist_from_hex(hex::AbstractString) =
    parse_binary_plist(hex2bytes(replace(hex, r"\s" => "")))

# ---------------------------------------------------------------------------
# Writer
# ---------------------------------------------------------------------------
#
# Julia -> plist mapping (inverse of the parser):
#   nothing -> null         Bool -> bool        Integer -> int (smallest width; negative
#   AbstractFloat -> real   DateTime/Date -> date   numbers as 8 bytes, > Int64 as 16 bytes)
#   AbstractString/Symbol -> string (ASCII or UTF-16)   AbstractVector{UInt8} -> data
#   UID -> uid   AbstractVector/Tuple -> array   AbstractSet -> set
#   AbstractDict -> dict (keys must be strings or symbols; written in sorted order)

function plist_children(obj)
    if obj isa AbstractDict
        ks = Any[k isa Symbol ? String(k) : k for k in keys(obj)]
        all(k -> k isa AbstractString, ks) ||
            throw(ArgumentError("plist dictionary keys must be strings, got $(eltype(ks))"))
        order = sortperm(ks)
        vals = collect(values(obj))
        return Any[ks[order]; vals[order]]
    elseif obj isa AbstractVector{UInt8}
        return Any[]
    elseif obj isa AbstractVector || obj isa Tuple || obj isa AbstractSet
        return Any[x for x in obj]
    end
    Any[]
end

iscontainer(obj) = obj isa AbstractDict || obj isa AbstractSet || obj isa Tuple ||
                   (obj isa AbstractVector && !(obj isa AbstractVector{UInt8}))

# Depth-first flattening; returns the object id of `obj`.
function flatten!(objects::Vector{Any}, children::Vector{Vector{Int}}, obj, stack::Vector{UInt})
    id = length(objects)
    push!(objects, obj)
    push!(children, Int[])
    if iscontainer(obj)
        oid = objectid(obj)
        oid in stack && throw(ArgumentError("cannot serialize a self-referencing plist"))
        push!(stack, oid)
        refs = [flatten!(objects, children, c, stack) for c in plist_children(obj)]
        pop!(stack)
        children[id + 1] = refs
    end
    id
end

write_be(io::IO, x::Unsigned, nbytes::Integer) = for i in nbytes-1:-1:0
    write(io, UInt8((x >> (8i)) & 0xff))
end

function write_plist_int(io::IO, x::Integer)
    if 0 <= x <= typemax(UInt8)
        write(io, 0x10); write_be(io, UInt8(x), 1)
    elseif 0 <= x <= typemax(UInt16)
        write(io, 0x11); write_be(io, UInt16(x), 2)
    elseif 0 <= x <= typemax(UInt32)
        write(io, 0x12); write_be(io, UInt32(x), 4)
    elseif typemin(Int64) <= x <= typemax(Int64)
        write(io, 0x13); write_be(io, reinterpret(UInt64, Int64(x)), 8)
    elseif typemin(Int128) <= x <= typemax(Int128)
        write(io, 0x14); write_be(io, reinterpret(UInt128, Int128(x)), 16)
    else
        throw(ArgumentError("integer $x does not fit in a plist integer"))
    end
end

function write_plist_marker(io::IO, kind::UInt8, len::Integer)
    if len < 15
        write(io, kind | UInt8(len))
    else
        write(io, kind | 0x0f)
        write_plist_int(io, len)
    end
end

function write_plist_ref(io::IO, ref::Integer, ref_size::Integer)
    write_be(io, UInt64(ref), ref_size)
end

function write_plist_object(io::IO, obj, refs::Vector{Int}, ref_size::Int)
    if obj === nothing
        write(io, 0x00)
    elseif obj isa Bool
        write(io, obj ? 0x09 : 0x08)
    elseif obj isa Integer
        write_plist_int(io, obj)
    elseif obj isa AbstractFloat
        write(io, 0x23); write_be(io, reinterpret(UInt64, Float64(obj)), 8)
    elseif obj isa DateTime || obj isa Date
        seconds = Dates.value(DateTime(obj) - CF_EPOCH) / 1000
        write(io, 0x33); write_be(io, reinterpret(UInt64, Float64(seconds)), 8)
    elseif obj isa UID
        n = obj.value <= 0xff ? 1 : obj.value <= 0xffff ? 2 : obj.value <= 0xffffffff ? 4 : 8
        write(io, 0x80 | UInt8(n - 1)); write_be(io, obj.value, n)
    elseif obj isa AbstractString || obj isa Symbol
        s = String(obj)
        if isascii(s)
            write_plist_marker(io, 0x50, ncodeunits(s)); write(io, s)
        else
            units = transcode(UInt16, s)
            write_plist_marker(io, 0x60, length(units))
            for u in units
                write_be(io, u, 2)
            end
        end
    elseif obj isa AbstractVector{UInt8}
        write_plist_marker(io, 0x40, length(obj)); write(io, Vector{UInt8}(obj))
    elseif obj isa AbstractDict
        write_plist_marker(io, 0xd0, length(obj))
        for r in refs
            write_plist_ref(io, r, ref_size)
        end
    elseif obj isa AbstractSet
        write_plist_marker(io, 0xc0, length(refs))
        for r in refs
            write_plist_ref(io, r, ref_size)
        end
    elseif obj isa AbstractVector || obj isa Tuple
        write_plist_marker(io, 0xa0, length(refs))
        for r in refs
            write_plist_ref(io, r, ref_size)
        end
    else
        throw(ArgumentError("cannot serialize a value of type $(typeof(obj)) to a binary plist"))
    end
end

bytes_needed(x::Integer) = x <= 0xff ? 1 : x <= 0xffff ? 2 : x <= 0xffffffff ? 4 : 8

"""
    serialize_binary_plist(obj) -> Vector{UInt8}

Encode `obj` as a binary property list (`bplist00`). Dictionaries need string
(or symbol) keys and are written with sorted keys. Byte vectors become `data`
objects, other vectors and tuples become arrays.
"""
function serialize_binary_plist(obj)
    objects = Any[]
    children = Vector{Int}[]
    flatten!(objects, children, obj, UInt[])
    ref_size = bytes_needed(length(objects) - 1)

    io = IOBuffer()
    write(io, "bplist00")
    offsets = Vector{Int}(undef, length(objects))
    for (i, o) in enumerate(objects)
        offsets[i] = position(io)
        write_plist_object(io, o, children[i], ref_size)
    end
    table_offset = position(io)
    offset_size = bytes_needed(max(table_offset, 1))
    for off in offsets
        write_be(io, UInt64(off), offset_size)
    end
    write(io, zeros(UInt8, 6))          # 5 unused bytes + sort version
    write(io, UInt8(offset_size), UInt8(ref_size))
    write_be(io, UInt64(length(objects)), 8)
    write_be(io, UInt64(0), 8)          # top object
    write_be(io, UInt64(table_offset), 8)
    take!(io)
end

"""
    write_binary_plist(filename_or_io, obj)

Write `obj` as a binary property list. See [`serialize_binary_plist`](@ref).
"""
write_binary_plist(io::IO, obj) = write(io, serialize_binary_plist(obj))
write_binary_plist(filename::AbstractString, obj) = open(io -> write_binary_plist(io, obj), filename, "w")

end # module
