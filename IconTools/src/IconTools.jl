module IconTools

import PNGFiles: save
import ColorTypes: RGBA

include("ImageResizing.jl")
include("SVGRenderer.jl")
include("IconForge.jl")

include("ICNS.jl")
include("MSIXIcons.jl")
include("TIFF.jl")
include("Backgrounds.jl")

import ..IconForge: toicon, totile, load
import ..ICNS: toicns
import ..MSIXIcons: tomsix
import ..Backgrounds: totiff, pointsize

export RGBA

end
