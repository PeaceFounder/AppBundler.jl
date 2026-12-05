module MacAlias

# Decoder for classic Mac OS alias records (AliasRecord, versions 2 and 3), as
# found in `.DS_Store` files under the `backgroundImageAlias` key of `icvp`
# plists and in `pict` records.
#
# Format reference: https://mac-alias.readthedocs.io/en/latest/alias_fmt.html
# (the `mac_alias` Python package used by dmgbuild; note its reader skips only
# 46 bytes of the 50-byte version 3 fixed part, while its writer and the docs use 50)
#
# Layout (big-endian):
#   4s  appinfo (application-specific, usually zeros)
#   u16 record size
#   u16 version (2 or 3)
#   version 2 fixed part (142 bytes):
#     u16 kind (0 = file, 1 = folder)
#     Str27 volume name (pascal string, 28 bytes)
#     u32 volume creation date (seconds since 1904)
#     2s  filesystem type ("H+", "HX", …)
#     u16 disk type
#     u32 parent folder CNID
#     Str63 target name (pascal string, 64 bytes)
#     u32 target CNID
#     u32 target creation date
#     4s  creator code, 4s type code
#     i16 levels from, i16 levels to
#     u32 volume attributes
#     2s  volume filesystem id
#     10 bytes reserved
#   version 3 fixed part (50 bytes):
#     u16 kind, u64 volume date (1/65536 s since 1904), 4s filesystem type,
#     u16 disk type, u32 parent CNID, u32 target CNID, u64 target date,
#     u32 volume attributes, 14 bytes reserved
#   tagged fields: i16 tag, u16 length, data (padded to an even length),
#     terminated by tag -1.

export Alias, VolumeInfo, TargetInfo, parse_alias, isalias, target_path, serialize_alias

using Dates

const MAC_EPOCH = DateTime(1904, 1, 1)

const TAG_CARBON_FOLDER_NAME = 0
const TAG_CNID_PATH = 1
const TAG_CARBON_PATH = 2
const TAG_UNICODE_FILENAME = 14
const TAG_UNICODE_VOLUME_NAME = 15
const TAG_HIGH_RES_VOLUME_CREATION_DATE = 16
const TAG_HIGH_RES_CREATION_DATE = 17
const TAG_POSIX_PATH = 18
const TAG_POSIX_PATH_TO_MOUNTPOINT = 19
const TAG_RECURSIVE_ALIAS_OF_DISK_IMAGE = 20
const TAG_USER_HOME_LENGTH_PREFIX = 21
const TAG_END = -1

const DISK_TYPES = Dict(0 => :fixed, 1 => :network, 2 => :floppy_400kb, 3 => :floppy_800kb,
                        4 => :floppy_1_44mb, 5 => :ejectable)

struct AliasError <: Exception
    msg::String
end
Base.showerror(io::IO, e::AliasError) = print(io, "Invalid alias record: ", e.msg)

"""
    VolumeInfo

The volume an [`Alias`](@ref) points into.

- `name`: volume name
- `creation_date`: volume creation date
- `fs_type`: filesystem signature, e.g. `"H+"` (HFS+), `"HX"` (HFSX)
- `disk_type`: `:fixed`, `:network`, `:ejectable`, … (or the raw `Int` if unknown)
- `attribute_flags`: volume attribute bits
- `fs_id`: filesystem id (version 2 only, usually `"\\0\\0"`)
- `posix_path`: mount point, e.g. `"/Volumes/Claude"`, if recorded
- `disk_image_alias`: alias of the disk image the volume was mounted from, if recorded
"""
struct VolumeInfo
    name::String
    creation_date::DateTime
    fs_type::String
    disk_type::Union{Symbol, Int}
    attribute_flags::UInt32
    fs_id::String
    posix_path::Union{Nothing, String}
    disk_image_alias::Any   # Union{Nothing, Alias}
end

"""
    TargetInfo

The file or folder an [`Alias`](@ref) points to.

- `kind`: `:file` or `:folder`
- `filename`: name of the target
- `folder_cnid`, `cnid`: catalog node ids of the parent folder and of the target
- `creation_date`: target creation date
- `creator_code`, `type_code`: classic Mac four-character codes, `nothing` if unset
- `levels_from`, `levels_to`: relative-path hints (usually -1 on macOS)
- `folder_name`: name of the parent folder, if recorded
- `cnid_path`: CNIDs from the volume root to the parent, if recorded
- `carbon_path`: colon-separated Carbon path, if recorded
- `posix_path`: path relative to the volume root, e.g. `"/.background/bg.png"`, if recorded
- `user_home_prefix_len`: number of leading path components to the user home, if recorded
"""
struct TargetInfo
    kind::Symbol
    filename::String
    folder_cnid::UInt32
    cnid::UInt32
    creation_date::DateTime
    creator_code::Union{Nothing, String}
    type_code::Union{Nothing, String}
    levels_from::Int
    levels_to::Int
    folder_name::Union{Nothing, String}
    cnid_path::Vector{UInt32}
    carbon_path::Union{Nothing, String}
    posix_path::Union{Nothing, String}
    user_home_prefix_len::Union{Nothing, Int}
end

"""
    Alias

A decoded Mac OS alias record. Fields: `appinfo`, `version`, `volume::VolumeInfo`,
`target::TargetInfo`, and `extra`, the tagged fields that are not decoded
(AppleShare, network mount and dial-up information) as `tag => bytes` pairs.

Use [`target_path`](@ref) for the absolute POSIX path of the target.
"""
struct Alias
    appinfo::Vector{UInt8}
    version::Int
    volume::VolumeInfo
    target::TargetInfo
    extra::Vector{Pair{Int, Vector{UInt8}}}
end

Base.:(==)(a::VolumeInfo, b::VolumeInfo) = all(getfield(a, f) == getfield(b, f) for f in fieldnames(VolumeInfo))
Base.:(==)(a::TargetInfo, b::TargetInfo) = all(getfield(a, f) == getfield(b, f) for f in fieldnames(TargetInfo))
Base.:(==)(a::Alias, b::Alias) = all(getfield(a, f) == getfield(b, f) for f in fieldnames(Alias))
for T in (:VolumeInfo, :TargetInfo, :Alias)
    @eval Base.hash(x::$T, h::UInt) = foldr(hash, (getfield(x, f) for f in fieldnames($T)); init = hash($T, h))
end

"""
    target_path(alias::Alias) -> Union{String, Nothing}

Absolute POSIX path of the alias target, built from the volume mount point and
the target path relative to the volume root, e.g.
`"/Volumes/Claude/.background/background.tiff"`. Returns `nothing` when the alias
does not record both.
"""
function target_path(alias::Alias)
    vol = alias.volume.posix_path
    rel = alias.target.posix_path
    (isnothing(vol) || isnothing(rel)) && return nothing
    string(rstrip(vol, '/'), '/', lstrip(rel, '/'))
end

function Base.show(io::IO, alias::Alias)
    path = target_path(alias)
    print(io, "Alias(", repr(something(path, alias.target.filename)), ")")
end

function Base.show(io::IO, ::MIME"text/plain", alias::Alias)
    t, v = alias.target, alias.volume
    println(io, "Alias (version ", alias.version, ", ", t.kind, ")")
    println(io, "  target: ", something(target_path(alias), t.filename))
    println(io, "  volume: ", v.name, " (", v.fs_type, ", ", v.disk_type, ", created ", v.creation_date, ")")
    print(io, "  cnid:   ", t.cnid, " in folder ", t.folder_cnid, ", created ", t.creation_date)
end

# Byte reading helpers (0-based `pos` into `data`)

function checkbounds_alias(data, pos, n)
    pos + n <= length(data) || throw(AliasError("unexpected end of data at offset $pos"))
end

function be(::Type{T}, data::AbstractVector{UInt8}, pos::Integer) where {T<:Unsigned}
    checkbounds_alias(data, pos, sizeof(T))
    x = zero(T)
    @inbounds for i in 1:sizeof(T)
        x = (x << 8) | T(data[pos + i])
    end
    x
end

be(::Type{Int16}, data, pos) = reinterpret(Int16, be(UInt16, data, pos))

function bytesat(data::AbstractVector{UInt8}, pos::Integer, n::Integer)
    checkbounds_alias(data, pos, n)
    Vector{UInt8}(data[pos+1:pos+n])
end

# Classic Mac names are MacRoman; modern aliases store ASCII/UTF-8 here, and the
# Unicode tags carry the authoritative names, so fall back to Latin-1 for
# anything that is not valid UTF-8.
function decode_name(bytes::Vector{UInt8})
    s = String(copy(bytes))
    isvalid(s) ? s : String(map(Char, bytes))
end

function pascal_string(data, pos, fieldsize)
    len = Int(data[pos + 1])
    len < fieldsize || throw(AliasError("pascal string length $len exceeds field size"))
    # HFS names may contain '/', which is shown as ':' in POSIX paths (as in mac_alias)
    replace(decode_name(bytesat(data, pos + 1, len)), '/' => ':')
end

function fourcc(bytes::Vector{UInt8})
    all(iszero, bytes) ? nothing : decode_name(bytes)
end

mac_date(seconds::Integer) = MAC_EPOCH + Millisecond(1000 * Int64(seconds))
# 1/65536 s ticks -> DateTime, rounded to the nearest millisecond (integer arithmetic)
mac_date_hr(ticks::UInt64) = MAC_EPOCH + Millisecond(Int64(fld(Int128(ticks) * 2000 + 65536, 2 * 65536)))

# DateTime -> whole seconds / 1/65536 s ticks since 1904
function mac_ms(dt::DateTime)
    ms = Dates.value(dt - MAC_EPOCH)
    ms >= 0 || throw(ArgumentError("date $dt is before the Mac epoch (1904-01-01)"))
    Int128(ms)
end
mac_seconds(dt::DateTime) = UInt32(min(fld(mac_ms(dt), 1000), typemax(UInt32)))
mac_ticks(dt::DateTime) = UInt64(fld(mac_ms(dt) * 2 * 65536 + 1000, 2000))

utf16be_string(bytes::Vector{UInt8}) =
    transcode(String, UInt16[(UInt16(bytes[i]) << 8) | bytes[i+1] for i in 1:2:length(bytes)-1])

# Unicode name tags: u16 character count, then UTF-16BE
function unicode_name(value::Vector{UInt8})
    length(value) >= 2 || throw(AliasError("truncated unicode name"))
    nchars = Int(be(UInt16, value, 0))
    2 + 2nchars <= length(value) || throw(AliasError("unicode name length exceeds tag"))
    utf16be_string(value[3:2+2nchars])
end

"""
    isalias(data::AbstractVector{UInt8}) -> Bool

Whether `data` has the header of a version 2 or 3 alias record whose size
matches the data.
"""
function isalias(data::AbstractVector{UInt8})
    length(data) >= 8 || return false
    recsize = be(UInt16, data, 4)
    version = be(UInt16, data, 6)
    minsize = version == 2 ? 150 : version == 3 ? 58 : return false
    minsize <= recsize <= length(data)
end

"""
    parse_alias(data::AbstractVector{UInt8}) -> Alias

Decode a Mac OS alias record (versions 2 and 3).
"""
function parse_alias(data::AbstractVector{UInt8})
    length(data) >= 8 || throw(AliasError("data too short ($(length(data)) bytes)"))
    appinfo = bytesat(data, 0, 4)
    recsize = Int(be(UInt16, data, 4))
    version = Int(be(UInt16, data, 6))
    recsize <= length(data) || throw(AliasError("record size $recsize exceeds data size $(length(data))"))
    data = view(data, 1:recsize)

    if version == 2
        recsize >= 150 || throw(AliasError("record too short for a version 2 alias"))
        kind = be(UInt16, data, 8)
        volname = pascal_string(data, 10, 28)
        voldate = mac_date(be(UInt32, data, 38))
        fstype = decode_name(bytesat(data, 42, 2))
        disktype = Int(be(UInt16, data, 44))
        folder_cnid = be(UInt32, data, 46)
        filename = pascal_string(data, 50, 64)
        cnid = be(UInt32, data, 114)
        crdate = mac_date(be(UInt32, data, 118))
        creator = fourcc(bytesat(data, 122, 4))
        typecode = fourcc(bytesat(data, 126, 4))
        levels_from = Int(be(Int16, data, 130))
        levels_to = Int(be(Int16, data, 132))
        volattrs = be(UInt32, data, 134)
        fsid = decode_name(bytesat(data, 138, 2))
        pos = 150
    elseif version == 3
        recsize >= 58 || throw(AliasError("record too short for a version 3 alias"))
        kind = be(UInt16, data, 8)
        voldate = mac_date_hr(be(UInt64, data, 10))
        fstype = decode_name(bytesat(data, 18, 4))
        disktype = Int(be(UInt16, data, 22))
        folder_cnid = be(UInt32, data, 24)
        cnid = be(UInt32, data, 28)
        crdate = mac_date_hr(be(UInt64, data, 32))
        volattrs = be(UInt32, data, 40)
        volname, filename = "", ""
        creator, typecode = nothing, nothing
        levels_from, levels_to = -1, -1
        fsid = ""
        pos = 58
    else
        throw(AliasError("unsupported alias version $version"))
    end
    kind <= 1 || throw(AliasError("unknown target kind $kind"))

    folder_name = nothing
    cnid_path = UInt32[]
    carbon_path = nothing
    posix_path = nothing
    volume_posix_path = nothing
    disk_image_alias = nothing
    user_home_prefix_len = nothing
    extra = Pair{Int, Vector{UInt8}}[]

    while true
        tag = Int(be(Int16, data, pos))
        tag == TAG_END && break
        len = Int(be(UInt16, data, pos + 2))
        value = bytesat(data, pos + 4, len)
        pos += 4 + len + isodd(len)

        if tag == TAG_CARBON_FOLDER_NAME
            folder_name = replace(decode_name(value), '/' => ':')
        elseif tag == TAG_CNID_PATH
            cnid_path = UInt32[be(UInt32, value, 4i) for i in 0:(len ÷ 4)-1]
        elseif tag == TAG_CARBON_PATH
            carbon_path = decode_name(value)
        elseif tag == TAG_UNICODE_FILENAME
            filename = unicode_name(value)
        elseif tag == TAG_UNICODE_VOLUME_NAME
            volname = unicode_name(value)
        elseif tag == TAG_HIGH_RES_VOLUME_CREATION_DATE
            voldate = mac_date_hr(be(UInt64, value, 0))
        elseif tag == TAG_HIGH_RES_CREATION_DATE
            crdate = mac_date_hr(be(UInt64, value, 0))
        elseif tag == TAG_POSIX_PATH
            posix_path = decode_name(value)
        elseif tag == TAG_POSIX_PATH_TO_MOUNTPOINT
            volume_posix_path = decode_name(value)
        elseif tag == TAG_RECURSIVE_ALIAS_OF_DISK_IMAGE
            disk_image_alias = parse_alias(value)
        elseif tag == TAG_USER_HOME_LENGTH_PREFIX
            user_home_prefix_len = Int(be(Int16, value, 0))
        else
            push!(extra, tag => value)
        end
    end

    volume = VolumeInfo(volname, voldate, fstype, get(DISK_TYPES, disktype, disktype),
                        volattrs, fsid, volume_posix_path, disk_image_alias)
    target = TargetInfo(kind == 0 ? :file : :folder, filename, folder_cnid, cnid, crdate,
                        creator, typecode, levels_from, levels_to, folder_name, cnid_path,
                        carbon_path, posix_path, user_home_prefix_len)
    Alias(appinfo, version, volume, target, extra)
end

# ---------------------------------------------------------------------------
# Writer
# ---------------------------------------------------------------------------

const DISK_TYPE_CODES = Dict(v => k for (k, v) in DISK_TYPES)

put_be(io::IO, x::Unsigned) = write(io, hton(x))
put_be(io::IO, x::Int16) = write(io, hton(x))

# Pascal string in a fixed-size field (first byte = length), truncated at a
# character boundary when too long.
function put_pascal(io::IO, s::AbstractString, fieldsize::Int)
    bytes = Vector{UInt8}(codeunits(s))
    if length(bytes) > fieldsize - 1
        n = fieldsize - 1
        while n > 0 && !isvalid(String(bytes[1:n]))  # avoid splitting a character
            n -= 1
        end
        bytes = bytes[1:n]
    end
    write(io, UInt8(length(bytes)), bytes, zeros(UInt8, fieldsize - 1 - length(bytes)))
end

function put_fixed(io::IO, s::Union{Nothing, AbstractString}, n::Int, what)
    bytes = s === nothing ? zeros(UInt8, n) : Vector{UInt8}(codeunits(s))
    length(bytes) == n || throw(ArgumentError("$what must be $n bytes, got $(repr(s))"))
    write(io, bytes)
end

function put_tag(io::IO, tag::Integer, value::AbstractVector{UInt8})
    length(value) <= typemax(UInt16) || throw(ArgumentError("alias tag $tag too long"))
    put_be(io, Int16(tag)); put_be(io, UInt16(length(value)))
    write(io, value)
    isodd(length(value)) && write(io, 0x00)
end
put_tag(io::IO, tag::Integer, value::AbstractString) = put_tag(io, tag, Vector{UInt8}(codeunits(value)))

function unicode_tag_value(s::AbstractString)
    units = transcode(UInt16, s)
    io = IOBuffer()
    put_be(io, UInt16(length(units)))
    foreach(u -> put_be(io, u), units)
    take!(io)
end

# The Carbon (classic) names stored in fixed fields use ':' as the path
# separator, so a ':' in a POSIX name is stored as '/' (the parser reverses this).
carbon_name(s::AbstractString) = replace(s, ':' => '/')

"""
    serialize_alias(alias::Alias) -> Vector{UInt8}

Encode an [`Alias`](@ref) as a version 2 or 3 alias record (the inverse of
[`parse_alias`](@ref)). Tags are written in the order Finder uses. Unicode names
are always included; high-resolution date tags only for version 3 or when a
date has a sub-second part.
"""
function serialize_alias(a::Alias)
    t, v = a.target, a.volume
    a.version in (2, 3) || throw(ArgumentError("unsupported alias version $(a.version)"))
    kind = t.kind === :file ? 0x0000 : t.kind === :folder ? 0x0001 :
           throw(ArgumentError("alias target kind must be :file or :folder, got $(repr(t.kind))"))
    disktype = v.disk_type isa Symbol ? get(DISK_TYPE_CODES, v.disk_type) do
        throw(ArgumentError("unknown disk type $(repr(v.disk_type))"))
    end : v.disk_type

    io = IOBuffer()
    length(a.appinfo) == 4 || throw(ArgumentError("alias appinfo must be 4 bytes"))
    write(io, a.appinfo)
    put_be(io, UInt16(0))                 # record size, patched below
    put_be(io, UInt16(a.version))

    if a.version == 2
        put_be(io, kind)
        put_pascal(io, carbon_name(v.name), 28)
        put_be(io, mac_seconds(v.creation_date))
        put_fixed(io, v.fs_type, 2, "version 2 filesystem type")
        put_be(io, UInt16(disktype))
        put_be(io, t.folder_cnid)
        put_pascal(io, carbon_name(t.filename), 64)
        put_be(io, t.cnid)
        put_be(io, mac_seconds(t.creation_date))
        put_fixed(io, t.creator_code, 4, "creator code")
        put_fixed(io, t.type_code, 4, "type code")
        put_be(io, Int16(t.levels_from)); put_be(io, Int16(t.levels_to))
        put_be(io, v.attribute_flags)
        put_fixed(io, isempty(v.fs_id) ? nothing : v.fs_id, 2, "filesystem id")
        write(io, zeros(UInt8, 10))
    else
        put_be(io, kind)
        put_be(io, mac_ticks(v.creation_date))
        put_fixed(io, v.fs_type, 4, "version 3 filesystem type")
        put_be(io, UInt16(disktype))
        put_be(io, t.folder_cnid)
        put_be(io, t.cnid)
        put_be(io, mac_ticks(t.creation_date))
        put_be(io, v.attribute_flags)
        write(io, zeros(UInt8, 14))
    end

    isnothing(t.folder_name) || put_tag(io, TAG_CARBON_FOLDER_NAME, carbon_name(t.folder_name))
    # Version 2 headers hold whole seconds; add the high-resolution tags when they
    # carry more (Finder omits them otherwise, mac_alias always writes them).
    hires = a.version == 3 || !iszero(mac_ms(v.creation_date) % 1000) || !iszero(mac_ms(t.creation_date) % 1000)
    if hires
        put_tag(io, TAG_HIGH_RES_VOLUME_CREATION_DATE, reinterpret(UInt8, [hton(mac_ticks(v.creation_date))]))
        put_tag(io, TAG_HIGH_RES_CREATION_DATE, reinterpret(UInt8, [hton(mac_ticks(t.creation_date))]))
    end
    isempty(t.cnid_path) || put_tag(io, TAG_CNID_PATH, reinterpret(UInt8, hton.(t.cnid_path)))
    isnothing(t.carbon_path) || put_tag(io, TAG_CARBON_PATH, t.carbon_path)
    # Undecoded volume tags (AppleShare 3-5, driver name 6, network mount 9, dial-up 10)
    # go where Finder puts them; anything else goes at the end.
    early(tag) = 3 <= tag <= 10
    for (tag, value) in a.extra
        early(tag) && put_tag(io, tag, value)
    end
    put_tag(io, TAG_UNICODE_FILENAME, unicode_tag_value(t.filename))
    put_tag(io, TAG_UNICODE_VOLUME_NAME, unicode_tag_value(v.name))
    isnothing(t.posix_path) || put_tag(io, TAG_POSIX_PATH, t.posix_path)
    isnothing(v.posix_path) || put_tag(io, TAG_POSIX_PATH_TO_MOUNTPOINT, v.posix_path)
    isnothing(v.disk_image_alias) ||
        put_tag(io, TAG_RECURSIVE_ALIAS_OF_DISK_IMAGE, serialize_alias(v.disk_image_alias))
    isnothing(t.user_home_prefix_len) ||
        put_tag(io, TAG_USER_HOME_LENGTH_PREFIX, reinterpret(UInt8, [hton(Int16(t.user_home_prefix_len))]))
    for (tag, value) in a.extra
        early(tag) || put_tag(io, tag, value)
    end
    put_be(io, Int16(TAG_END)); put_be(io, UInt16(0))

    bytes = take!(io)
    length(bytes) <= typemax(UInt16) || throw(ArgumentError("alias record too large ($(length(bytes)) bytes)"))
    bytes[5:6] = reinterpret(UInt8, [hton(UInt16(length(bytes)))])
    bytes
end

end # module
