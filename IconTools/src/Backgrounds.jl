"""
    Backgrounds

Pictures that macOS shows at a size in points, such as the background of a disk image
window: their size in points, and a TIFF file with a representation per display scale.
"""
module Backgrounds

import ..IconForge: load, render
import ..ImageResizing: imstack!
import ..MSIXIcons: _tocolor
import ..SVGRenderer: SVGImage
import ..TIFF
using ColorTypes
using FixedPointNumbers: N0f8

const PNG_SIGNATURE = UInt8[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]

# Size in pixels and resolution in pixels per inch of a PNG file, from its IHDR and pHYs chunks
function png_info(io::IO)
    read(io, 8) == PNG_SIGNATURE || throw(ArgumentError("not a PNG file"))
    width = height = 0
    xdpi = ydpi = 72.0
    while !eof(io)
        len = Int(ntoh(read(io, UInt32)))
        type = String(read(io, 4))
        if type == "IHDR"
            width, height = Int(ntoh(read(io, UInt32))), Int(ntoh(read(io, UInt32)))
            skip(io, len - 8)
        elseif type == "pHYs"
            x, y, unit = ntoh(read(io, UInt32)), ntoh(read(io, UInt32)), read(io, UInt8)
            if unit == 0x01 && x > 0 && y > 0          # pixels per metre
                xdpi, ydpi = x * 0.0254, y * 0.0254
            end
            skip(io, len - 9)
        elseif type == "IDAT" || type == "IEND"        # pHYs comes before the image data
            break
        else
            skip(io, len)
        end
        skip(io, 4)                                    # CRC
    end
    width > 0 || throw(ArgumentError("PNG file without an IHDR chunk"))
    return (; width, height, xdpi, ydpi)
end

points(info) = (round(Int, info.width * 72 / info.xdpi), round(Int, info.height * 72 / info.ydpi))

"""
    pointsize(path) -> (width, height)
    pointsize(img) -> (width, height)

Size in points at which macOS shows a picture: its size in pixels times 72 / dpi.

- `.png`: the resolution of the `pHYs` chunk, 72 dpi when there is none. A 1308×844 PNG at
  144 dpi is a 654×422 point picture, the same picture at 72 dpi a 1308×844 point one.
- `.tif`, `.tiff`: the size and resolution of the first image.
- `.svg` or an `SVGImage`: one CSS pixel per point, as a browser on a Mac shows it. Other
  units of `width` and `height` are converted to CSS pixels first, so `1in` is 96 points.
- a loaded raster image: one pixel per point, since the resolution is no longer known.
"""
function pointsize(path::AbstractString)
    ext = lowercase(splitext(path)[2])
    if ext == ".png"
        return points(open(png_info, path))
    elseif ext == ".tif" || ext == ".tiff"
        return points(first(TIFF.images(path)))
    elseif ext == ".svg"
        return pointsize(load(path))
    else
        throw(ArgumentError("unsupported picture format \"$ext\"; use .png, .svg or .tiff"))
    end
end

pointsize(svg::SVGImage) = (round(Int, svg.width), round(Int, svg.height))
pointsize(img::AbstractMatrix) = (size(img, 2), size(img, 1))

function check_proportions(img::AbstractMatrix, w, h)
    iw, ih = size(img, 2), size(img, 1)
    isapprox(iw / ih, w / h; rtol = 1 / min(w, h)) ||
        @warn "A $(iw)×$(ih) pixel picture is stretched to $(w)×$(h) points"
    return
end

check_proportions(::SVGImage, w, h) = nothing         # SVGRenderer.render warns

"""
    totiff(img; size = pointsize(img), scales = (1, 2), plate = RGB(1, 1, 1)) -> Vector{UInt8}
    totiff(path; size = pointsize(path), scales = (1, 2), plate = RGB(1, 1, 1)) -> Vector{UInt8}

Encode a picture as the bytes of a TIFF file with a representation for every display scale,
the way `tiffutil -cathidpicheck` does, and write it with `write(path, ...)`:

    write("background.tiff", IconTools.totiff("background.svg"))

`size` is `(width, height)` in points. The representation for scale `k` has
`k * width`×`k * height` pixels at `72k` dpi, so every one shows at the same size and macOS
draws the one that matches the display: `scales = (1, 2)` gives a 1× and a Retina picture.

An SVG is rendered afresh for every scale. A raster picture is resampled, and scales that
would need more pixels than it has are left out, except the smallest: a 1× PNG gives a 1×
TIFF and a 2× PNG gives both. Given a path, a PNG's resolution sets its size in points (see
[`pointsize`](@ref)), so a 2× PNG has to be saved at 144 dpi, or `size` passed.

The images are opaque RGB, as Finder shows no folder background from a TIFF with an alpha
channel: transparent parts of the picture are flattened onto `plate`, white by default. As for the
plates of `tomsix`, it is a colour or a colour string such as `"#f5f0e3"`.
"""
function totiff(img; size::Tuple{Integer, Integer} = pointsize(img), scales = (1, 2),
                plate = RGB{N0f8}(1, 1, 1))

    w, h = Int.(size)
    (w > 0 && h > 0) || throw(ArgumentError("size must be positive, got $size"))
    ks = sort!(unique(Int[k for k in scales]))
    (isempty(ks) || first(ks) < 1) && throw(ArgumentError("scales must be positive integers, got $scales"))

    check_proportions(img, w, h)

    reps = Pair{Matrix{RGB{N0f8}}, Int}[]
    background = convert(RGB{N0f8}, _tocolor(plate))
    for k in ks
        W, H = k * w, k * h
        if img isa AbstractMatrix && k != first(ks) && (Base.size(img, 2) < W || Base.size(img, 1) < H)
            continue                                   # no detail for this scale
        end
        push!(reps, imstack!(fill(background, H, W), render(img, H, W), 1, 1) => 72k)
    end

    return TIFF.encode(reps)
end

totiff(path::AbstractString; size = pointsize(path), scales = (1, 2), plate = RGB{N0f8}(1, 1, 1)) =
    totiff(load(path); size, scales, plate)

export totiff, pointsize

end # module
