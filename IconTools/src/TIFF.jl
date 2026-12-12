"""
    TIFF

A minimal baseline TIFF writer and reader, enough for macOS background pictures:

    encode(images) -> Vector{UInt8}     # one image per `img => dpi` pair, in order
    images(io) -> Vector{NamedTuple}    # width, height and dpi of every image in a file
    pixels(io, image) -> Matrix{RGB{N0f8}}

Images are written little-endian, uncompressed, as opaque 8-bit RGB in strips of about
64 KiB, like the RGB images `tiffutil` writes: Finder does not show a folder background from a
TIFF with an alpha channel. Each image is a separate IFD; a file with a 1× and a 2× image of the
same size in points is what `tiffutil -cathidpicheck` makes and what Finder picks a
representation from.

The reader follows the IFD chain and reads the tags it needs; `pixels` decodes only what
`encode` writes (uncompressed, 8 bits, 3 samples, chunky).
"""
module TIFF

using ColorTypes
using FixedPointNumbers: N0f8

const SHORT = 0x0003
const LONG = 0x0004
const RATIONAL = 0x0005

const STRIP_BYTES = 65536

# Tags, in the ascending order an IFD needs
const IMAGE_WIDTH = 0x0100
const IMAGE_LENGTH = 0x0101
const BITS_PER_SAMPLE = 0x0102
const COMPRESSION = 0x0103
const PHOTOMETRIC = 0x0106
const STRIP_OFFSETS = 0x0111
const SAMPLES_PER_PIXEL = 0x0115
const ROWS_PER_STRIP = 0x0116
const STRIP_BYTE_COUNTS = 0x0117
const X_RESOLUTION = 0x011a
const Y_RESOLUTION = 0x011b
const PLANAR_CONFIGURATION = 0x011c
const RESOLUTION_UNIT = 0x0128
const EXTRA_SAMPLES = 0x0152

# ---------------------------------------------------------------------------
# Writing
# ---------------------------------------------------------------------------

bytes(x::Union{UInt16, UInt32}) = reinterpret(UInt8, [htol(x)])

push16!(buf, x) = append!(buf, bytes(UInt16(x)))
push32!(buf, x) = append!(buf, bytes(UInt32(x)))
set32!(buf, offset, x) = (buf[offset+1:offset+4] = bytes(UInt32(x)); buf)

function encode_values(type, values)
    out = UInt8[]
    for v in values
        type == SHORT ? push16!(out, v) : push32!(out, v)
    end
    return out
end

field_count(type, values) = type == RATIONAL ? length(values) ÷ 2 : length(values)

function resolution(dpi::Real)
    r = rationalize(Float64(dpi); tol = 1e-6)
    return UInt32[numerator(r), denominator(r)]
end

# Rows top to bottom, each pixel as r, g, b; alpha is dropped
rgb_bytes(img::AbstractMatrix) =
    collect(reinterpret(UInt8, vec(permutedims(convert(Matrix{RGB{N0f8}}, img)))))

"""
    encode(reps) -> Vector{UInt8}

Encode `reps`, a collection of `img => dpi` pairs, as one TIFF file with an image per pair
in the given order. `img` is a matrix of colorants (rows are y), converted to `RGB{N0f8}`: an
alpha channel is dropped, so flatten a transparent picture first. `dpi` is stored as the
resolution in pixels per inch.
"""
function encode(reps)

    isempty(reps) && throw(ArgumentError("a TIFF file needs at least one image"))

    buf = UInt8[]
    append!(buf, codeunits("II"))
    push16!(buf, 42)
    link = length(buf)                    # where the offset of the next IFD goes
    push32!(buf, 0)

    for (img, ppi) in reps

        h, w = size(img)
        (h > 0 && w > 0) || throw(ArgumentError("an image needs at least one pixel"))
        ppi > 0 || throw(ArgumentError("resolution must be positive, got $ppi"))

        data = rgb_bytes(img)
        row_bytes = 3w
        rows = max(1, STRIP_BYTES ÷ row_bytes)

        offsets, counts = UInt32[], UInt32[]
        for top in 1:rows:h
            n = min(rows, h - top + 1)
            push!(offsets, length(buf))
            push!(counts, n * row_bytes)
            append!(buf, view(data, (top - 1) * row_bytes + 1 : (top - 1 + n) * row_bytes))
        end
        isodd(length(buf)) && push!(buf, 0x00)            # an IFD starts on a word boundary

        res = resolution(ppi)
        entries = [
            IMAGE_WIDTH          => (LONG, UInt32[w]),
            IMAGE_LENGTH         => (LONG, UInt32[h]),
            BITS_PER_SAMPLE      => (SHORT, UInt32[8, 8, 8]),
            COMPRESSION          => (SHORT, UInt32[1]),           # none
            PHOTOMETRIC          => (SHORT, UInt32[2]),           # RGB
            STRIP_OFFSETS        => (LONG, offsets),
            SAMPLES_PER_PIXEL    => (SHORT, UInt32[3]),
            ROWS_PER_STRIP       => (LONG, UInt32[rows]),
            STRIP_BYTE_COUNTS    => (LONG, counts),
            X_RESOLUTION         => (RATIONAL, res),
            Y_RESOLUTION         => (RATIONAL, res),
            PLANAR_CONFIGURATION => (SHORT, UInt32[1]),           # chunky
            RESOLUTION_UNIT      => (SHORT, UInt32[2]),           # inch
        ]

        ifd = length(buf)
        set32!(buf, link, ifd)
        external_start = ifd + 2 + 12 * length(entries) + 4
        external = UInt8[]

        push16!(buf, length(entries))
        for (tag, (type, values)) in entries
            push16!(buf, tag)
            push16!(buf, type)
            push32!(buf, field_count(type, values))
            field = encode_values(type, values)
            if length(field) <= 4
                append!(buf, field)
                append!(buf, zeros(UInt8, 4 - length(field)))
            else
                push32!(buf, external_start + length(external))
                append!(external, field)                    # always an even number of bytes
            end
        end
        link = length(buf)
        push32!(buf, 0)
        append!(buf, external)
    end

    return buf
end

# ---------------------------------------------------------------------------
# Reading
# ---------------------------------------------------------------------------

const TYPE_SIZES = Dict(0x0001 => 1, 0x0003 => 2, 0x0004 => 4, 0x0005 => 8)

struct Reader{IOT <: IO}
    io::IOT
    little::Bool
end

u16(r::Reader) = (x = read(r.io, UInt16); r.little ? ltoh(x) : ntoh(x))
u32(r::Reader) = (x = read(r.io, UInt32); r.little ? ltoh(x) : ntoh(x))

function Reader(io::IO)
    seekstart(io)
    order = read(io, 2)
    little = order == b"II" ? true : order == b"MM" ? false :
        throw(ArgumentError("not a TIFF file"))
    r = Reader(io, little)
    u16(r) == 42 || throw(ArgumentError("not a TIFF file (BigTIFF is not supported)"))
    return r
end

# Values of an IFD entry; the reader is left at the entry's value field
function read_values(r::Reader, type, count)
    size = get(TYPE_SIZES, type, nothing)
    isnothing(size) && return nothing
    field = position(r.io)
    size * count > 4 && seek(r.io, u32(r))
    vals = if type == 0x0001
        Float64.(read(r.io, count))
    elseif type == SHORT
        [Float64(u16(r)) for _ in 1:count]
    elseif type == LONG
        [Float64(u32(r)) for _ in 1:count]
    else
        [(num = u32(r); den = u32(r); den == 0 ? 0.0 : num / den) for _ in 1:count]
    end
    seek(r.io, field)
    return vals
end

function resolution_dpi(tags, key)
    unit = only(get(tags, RESOLUTION_UNIT, [2.0]))
    res = get(tags, key, nothing)
    (isnothing(res) || unit == 1 || only(res) == 0) && return 72.0
    return unit == 3 ? only(res) * 2.54 : only(res)
end

"""
    images(io) -> Vector{NamedTuple}

Every image of the TIFF file `io`, in file order, as `(; width, height, xdpi, ydpi, tags)`.
The resolution is in pixels per inch, 72 when the file does not give one. `tags` maps the tag
number to its values. A path is accepted as well.
"""
function images(io::IO)
    r = Reader(io)
    out = []
    next = u32(r)
    seen = Set{UInt32}()
    while next != 0 && !(next in seen)
        push!(seen, next)
        seek(io, next)
        tags = Dict{UInt16, Vector{Float64}}()
        for _ in 1:u16(r)
            tag, type, count = u16(r), u16(r), u32(r)
            vals = read_values(r, type, count)
            isnothing(vals) || (tags[tag] = vals)
            skip(io, 4)
        end
        haskey(tags, IMAGE_WIDTH) && haskey(tags, IMAGE_LENGTH) ||
            throw(ArgumentError("TIFF image without width or height"))
        push!(out, (; width = Int(only(tags[IMAGE_WIDTH])), height = Int(only(tags[IMAGE_LENGTH])),
                      xdpi = resolution_dpi(tags, X_RESOLUTION), ydpi = resolution_dpi(tags, Y_RESOLUTION), tags))
        next = u32(r)
    end
    return out
end

images(path::AbstractString) = open(images, path)

"""
    pixels(io, image) -> Matrix{RGB{N0f8}}

Pixels of `image`, an element of [`images`](@ref)`(io)`. Only uncompressed 8-bit RGB, as
written by [`encode`](@ref), is supported.
"""
function pixels(io::IO, image)
    t = image.tags
    get(t, COMPRESSION, [1.0]) == [1.0] && get(t, BITS_PER_SAMPLE, nothing) == fill(8.0, 3) &&
        get(t, SAMPLES_PER_PIXEL, nothing) == [3.0] && get(t, PLANAR_CONFIGURATION, [1.0]) == [1.0] ||
        throw(ArgumentError("only uncompressed, chunky 8-bit RGB is supported"))
    data = UInt8[]
    for (offset, count) in zip(t[STRIP_OFFSETS], t[STRIP_BYTE_COUNTS])
        seek(io, Int(offset))
        append!(data, read(io, Int(count)))
    end
    length(data) == 3 * image.width * image.height || throw(ArgumentError("strips do not cover the image"))
    return permutedims(reshape(reinterpret(RGB{N0f8}, data), image.width, image.height))
end

end # module
