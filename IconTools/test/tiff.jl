# test/tiff.jl — the TIFF writer and reader, and background pictures made with totiff.
#
# Writes two background pictures to test/build for a look in Preview or as a disk image
# background, both of the picture in svg.png (see svg_tests.jl) at 400×300 points:
#
#   background-svg.tiff   from the SVG, rendered at 1× and 2×
#   background-png.tiff   from a 2× PNG at 144 dpi, resampled to 1×
#
# Other pictures the tests need are written to a temporary directory.

using Test
using ColorTypes
using FixedPointNumbers: N0f8
import PNGFiles
using IconTools
using IconTools: TIFF, totiff, pointsize
using IconTools.SVGRenderer: SVGImage, render

outdir = joinpath(@__DIR__, "build")
mkpath(outdir)
tmp = mktempdir()

# The composition of svg.png as one SVG: a red square and a translucent teal disc on cream
const COMPOSITION = """
<svg xmlns="http://www.w3.org/2000/svg" width="400" height="300" viewBox="0 0 400 300">
  <rect width="400" height="300" fill="#f5f0e3"/>
  <rect x="100" y="50" width="100" height="100" fill="#ff0000"/>
  <circle cx="300" cy="220" r="48" fill="#298085" fill-opacity="0.5"/>
</svg>
"""

const CREAM = RGB{N0f8}(0xf5 / 255, 0xf0 / 255, 0xe3 / 255)
const RED = RGB{N0f8}(1, 0, 0)

# PNG's CRC-32, to add a valid pHYs chunk to a PNG written by PNGFiles
function crc32(data)
    c = 0xffffffff
    for b in data
        c ⊻= b
        for _ in 1:8
            c = (c >> 1) ⊻ (0xedb88320 & -(c & 0x00000001))
        end
    end
    return ~c
end

be32(x) = reinterpret(UInt8, [hton(UInt32(x))])

# `png` with a pHYs chunk giving `dpi`, inserted after the IHDR chunk (8 + 25 bytes)
function with_phys(png::Vector{UInt8}, dpi)
    ppm = round(UInt32, dpi / 0.0254)
    body = vcat(codeunits("pHYs"), be32(ppm), be32(ppm), UInt8[1])
    chunk = vcat(be32(9), body, be32(crc32(body)))
    return vcat(png[1:33], chunk, png[34:end])
end

function encode_png(img)
    buf = IOBuffer()
    PNGFiles.save(buf, img)
    return take!(buf)
end

tiff_images(bytes) = TIFF.images(IOBuffer(bytes))

@testset "TIFF round trip" begin
    img = [RGB{N0f8}(i / 3, j / 5, (i + j) / 8) for i in 1:3, j in 1:5]
    io = IOBuffer(TIFF.encode([img => 72]))
    (image,) = TIFF.images(io)
    @test (image.width, image.height) == (5, 3)
    @test (image.xdpi, image.ydpi) == (72.0, 72.0)
    @test TIFF.pixels(io, image) == img
    @test !haskey(image.tags, TIFF.EXTRA_SAMPLES)                # opaque RGB, as tiffutil writes
    @test image.tags[TIFF.SAMPLES_PER_PIXEL] == [3.0]

    # an alpha channel is dropped
    translucent = [RGBA{N0f8}(c.r, c.g, c.b, 0.5) for c in img]
    io = IOBuffer(TIFF.encode([translucent => 72]))
    @test TIFF.pixels(io, only(TIFF.images(io))) == img

    # several strips (of 64 KiB: 218 rows of 100 pixels), and a second image at another resolution
    wide = [RGB{N0f8}((i % 7) / 7, (j % 11) / 11, 0.5) for i in 1:500, j in 1:100]
    io = IOBuffer(TIFF.encode([img => 72, wide => 144]))
    a, b = TIFF.images(io)
    @test length(b.tags[TIFF.STRIP_OFFSETS]) > 1
    @test (b.width, b.height, b.xdpi) == (100, 500, 144.0)
    @test TIFF.pixels(io, a) == img
    @test TIFF.pixels(io, b) == wide

    @test_throws ArgumentError TIFF.encode([])
    @test_throws ArgumentError TIFF.images(IOBuffer(b"not a tiff"))
end

# The composition rendered at 2×, saved as a PNG without and with a resolution of 144 dpi
picture = convert(Matrix{RGBA{N0f8}}, render(SVGImage(Vector{UInt8}(COMPOSITION)), 600, 800))
png = encode_png(picture)
plain = joinpath(tmp, "plain.png")
write(plain, png)
retina = joinpath(tmp, "retina.png")
write(retina, with_phys(png, 144))

@testset "pointsize" begin
    @test pointsize(plain) == (800, 600)                     # no pHYs: 72 dpi
    @test pointsize(retina) == (400, 300)
    odd = joinpath(tmp, "odd.png")
    write(odd, with_phys(png, 96))
    @test pointsize(odd) == (600, 450)
    @test pointsize(picture) == (800, 600)

    @test pointsize(SVGImage(Vector{UInt8}(COMPOSITION))) == (400, 300)
    @test pointsize(SVGImage(Vector{UInt8}(
        """<svg xmlns="http://www.w3.org/2000/svg" width="1in" height="48"/>"""))) == (96, 48)

    @test_throws ArgumentError pointsize("background.jpg")
end

@testset "totiff from a PNG" begin
    # a 2× PNG at 144 dpi: both representations, the 2× one is the picture itself
    bytes = totiff(retina)
    destination = joinpath(outdir, "background-png.tiff")
    write(destination, bytes)
    @test pointsize(destination) == (400, 300)

    io = IOBuffer(bytes)
    one, two = TIFF.images(io)
    @test (one.width, one.height, one.xdpi) == (400, 300, 72.0)
    @test (two.width, two.height, two.xdpi) == (800, 600, 144.0)
    @test TIFF.pixels(io, two) == convert(Matrix{RGB{N0f8}}, picture)   # opaque: unchanged
    small = TIFF.pixels(io, one)
    @test small[100, 150] == RED && small[10, 10] == CREAM

    # the same pixels at 72 dpi are a 1× picture of twice the size: no 2× representation
    (only_one,) = tiff_images(totiff(plain))
    @test (only_one.width, only_one.height, only_one.xdpi) == (800, 600, 72.0)

    # a loaded picture is one pixel per point unless `size` says otherwise
    @test length(tiff_images(totiff(picture; size = (400, 300)))) == 2
    @test length(tiff_images(totiff(picture; size = (400, 300), scales = (1,)))) == 1
    @test_logs (:warn, r"stretched") totiff(picture; size = (300, 300), scales = (1,))

    @test_throws ArgumentError totiff(picture; scales = ())
    @test_throws ArgumentError totiff(picture; size = (0, 10))
end

@testset "totiff from an SVG" begin
    source = joinpath(tmp, "background.svg")
    write(source, COMPOSITION)
    bytes = totiff(source)
    destination = joinpath(outdir, "background-svg.tiff")
    write(destination, bytes)
    @test pointsize(destination) == (400, 300)

    # rendered at every scale
    io = IOBuffer(bytes)
    reps = TIFF.images(io)
    @test [(r.width, r.height, r.xdpi) for r in reps] == [(400, 300, 72.0), (800, 600, 144.0)]
    two = TIFF.pixels(io, reps[2])
    @test two[200, 300] == RED && two[20, 20] == CREAM
    @test [(r.width, r.xdpi) for r in tiff_images(totiff(source; scales = (1, 2, 3)))] ==
        [(400, 72.0), (800, 144.0), (1200, 216.0)]

    # transparent parts are flattened onto the plate, white by default
    halves = SVGImage(Vector{UInt8}("""
    <svg xmlns="http://www.w3.org/2000/svg" width="20" height="10">
      <rect width="10" height="10" fill="#ff0000"/>
    </svg>
    """))
    io = IOBuffer(totiff(halves; scales = (1,)))
    flat = TIFF.pixels(io, only(TIFF.images(io)))
    @test flat[5, 3] == RED && flat[5, 17] == RGB{N0f8}(1, 1, 1)
    io = IOBuffer(totiff(halves; scales = (1,), plate = CREAM))
    @test TIFF.pixels(io, only(TIFF.images(io)))[5, 17] == CREAM
    io = IOBuffer(totiff(halves; scales = (1,), plate = "#f5f0e3"))     # a colour string, as in tomsix
    @test TIFF.pixels(io, only(TIFF.images(io)))[5, 17] == CREAM
end
