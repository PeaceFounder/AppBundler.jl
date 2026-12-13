module DSStore


# Typed Finder view options for a volume's root folder (the "." entry of a
# .DS_Store), and a constructor for a complete .DS_Store layout, e.g. for a DMG:
#
#     opts = ViewConfig(iconSize = 128)
#     alias = background_alias("Claude", ".background/background.tiff")
#     layout = DSStoreLayout(["Claude.app" => (197, 195), "Applications" => (473, 195)], opts; backgroundImageAlias = alias)
#     write("/path/to/volume/.DS_Store", layout)
#     write_dsstore("/path/to/volume/.DS_Store", d)
#
# The background picture is stored as an alias that names the volume it is on.
# `bind_volume` points such an alias at another volume, which is how a staged or
# unpacked layout is tied to the image being packed:
#
#     layout = read(path, DSStoreLayout)
#     write(path, bind_volume(layout, "MyApp Installer"))
#
# `read_dsstore` and `write_dsstore` work one level lower, on the raw records of the file.

using ..DSStoreParser: read_dsstore, write_dsstore
using ..DSStoreParser.MacAlias: Alias, VolumeInfo, TargetInfo
using Dates

export ViewConfig, DSStoreLayout, background_alias, bind_volume, read_dsstore, write_dsstore

"""
    ViewConfig(; kwargs...)

Finder view options of a folder, as stored in its `bwsp` (window), `icvp`
(icon view) and `vSrn` records. Field names are the plist keys. The defaults
are the values Finder wrote for a typical application disk image.

Window (`bwsp`):
- `WindowBounds`: `(x, y, width, height)` of the window, in points, the title bar included. `(x, y)`
  is the window's lower left corner, measured from the lower left corner of the screen: y runs from
  bottom to top. Finder cannot place a window relative to the centre of the screen, but moves it
  onto the display when it would be off it. The default is a 600×338 point icon area at (200, 120);
  `DmgPack.VolumeLayout` sizes the window to its background picture
- `ShowSidebar`, `ContainerShowSidebar`, `SidebarWidth`
- `ShowToolbar`, `ShowTabView`, `ShowStatusBar`, `ShowPathbar`

Icon view (`icvp`):
- `iconSize`, `textSize`, `labelOnBottom`, `showIconPreview`, `showItemInfo`
- `arrangeBy` (`"none"`, `"name"`, `"kind"`, …), `gridSpacing`, `gridOffsetX`, `gridOffsetY`
- `backgroundColorRed`, `backgroundColorGreen`, `backgroundColorBlue`: 0.0–1.0
- `viewOptionsVersion`

Other:
- `vSrn`: `.DS_Store` version record
- `icvl`: view style the window opens in, `"icnv"` for the icon view; `nothing` omits the record

What is shown behind the icons (`backgroundType` and the picture) is not a view option here:
the picture is part of a [`DSStoreLayout`](@ref) as an alias, see [`background_alias`](@ref).
"""
# Finder's title bar, which `WindowBounds` includes, with the toolbar hidden
const TITLEBAR_HEIGHT = 22
# The icon area of a window when neither a size nor a background picture is given, and where its
# lower left corner is put on the screen, in points from the lower left corner of the screen
const DEFAULT_WINDOW_SIZE = (600, 338)
#const DEFAULT_WINDOW_POSITION = (340, 220)
const DEFAULT_WINDOW_POSITION = (200, 120)

Base.@kwdef struct ViewConfig
    # Window (bwsp)
    WindowBounds::NTuple{4, Int} = (DEFAULT_WINDOW_POSITION..., DEFAULT_WINDOW_SIZE[1], DEFAULT_WINDOW_SIZE[2] + TITLEBAR_HEIGHT)
    ShowSidebar::Bool = true
    ContainerShowSidebar::Bool = true
    SidebarWidth::Int = 0
    ShowToolbar::Bool = false
    ShowTabView::Bool = false
    ShowStatusBar::Bool = false
    ShowPathbar::Bool = false
    # Icon view (icvp)
    iconSize::Float64 = 140.0
    textSize::Float64 = 12.0
    labelOnBottom::Bool = true
    showIconPreview::Bool = true
    showItemInfo::Bool = false
    arrangeBy::String = "none"
    gridSpacing::Float64 = 100.0
    gridOffsetX::Float64 = 0.0
    gridOffsetY::Float64 = 0.0
    backgroundColorRed::Float64 = 1.0
    backgroundColorGreen::Float64 = 1.0
    backgroundColorBlue::Float64 = 1.0
    viewOptionsVersion::Int = 1
    # Store version
    vSrn::Int = 1
    # View style
    icvl::Union{Nothing, String} = "icnv"
end


const BWSP_KEYS = (:WindowBounds, :ShowSidebar, :ContainerShowSidebar, :SidebarWidth,
                   :ShowToolbar, :ShowTabView, :ShowStatusBar, :ShowPathbar)
const ICVP_KEYS = (:iconSize, :textSize, :labelOnBottom, :showIconPreview, :showItemInfo,
                   :arrangeBy, :gridSpacing, :gridOffsetX, :gridOffsetY, :backgroundColorRed,
                   :backgroundColorGreen, :backgroundColorBlue, :viewOptionsVersion)

format_bounds((x, y, w, h)) = "{{$x, $y}, {$w, $h}}"

function parse_bounds(s::AbstractString)
    m = match(r"^\{\s*\{\s*(-?\d+)\s*,\s*(-?\d+)\s*\}\s*,\s*\{\s*(\d+)\s*,\s*(\d+)\s*\}\s*\}$", strip(s))
    isnothing(m) && throw(ArgumentError("cannot parse window bounds $(repr(s))"))
    Tuple(parse.(Int, m.captures))
end

# Also given as (x, y, width, height), e.g. an array in a TOML file
function parse_bounds(v::Union{Tuple, AbstractVector})
    length(v) == 4 || throw(ArgumentError("window bounds need 4 numbers (x, y, width, height), got $(repr(v))"))
    Tuple(Int.(v))
end

normalize_image_path(p::AbstractString) = lstrip(String(p), '/')

"""
    background_alias(volume_name, image_path; volume_created, image_created, folder_cnid, image_cnid)

Alias record for a background picture at `image_path` (relative to the volume
root) on a volume named `volume_name`, mounted at `/Volumes/<volume_name>`,
laid out like the aliases Finder writes for disk images.

The creation dates and catalog node ids (CNIDs) of the volume, the picture and
its folder are not known from the name alone; pass them if you know them.
Otherwise they are left at zero / the 1904 epoch, and Finder has to resolve
the alias by volume name and path.
"""
function background_alias(volume_name::AbstractString, image_path::AbstractString;
                          volume_created::DateTime = DateTime(1904, 1, 1),
                          image_created::DateTime = volume_created,
                          folder_cnid::Integer = 0, image_cnid::Integer = 0)
    path = normalize_image_path(image_path)
    parts = split(path, '/')
    filename = String(last(parts))
    folder_name = length(parts) > 1 ? String(parts[end - 1]) : String(volume_name)
    cnid_path = length(parts) == 2 && folder_cnid != 0 ? UInt32[folder_cnid] : UInt32[]
    volume = VolumeInfo(String(volume_name), volume_created, "H+", :ejectable, 0x00000d02, "\0\0",
                        "/Volumes/" * volume_name, nothing)
    target = TargetInfo(:file, filename, UInt32(folder_cnid), UInt32(image_cnid), image_created,
                        nothing, nothing, -1, -1, folder_name, cnid_path, nothing, "/" * path, nothing)
    Alias(zeros(UInt8, 4), 2, volume, target, Pair{Int, Vector{UInt8}}[])
end

const Position = Tuple{Int, Int}

"""
    DSStoreLayout(icons, view::ViewConfig = ViewConfig(); backgroundImageAlias = nothing)

How Finder presents a folder, as recorded in its `.DS_Store`: the window and icon view options
`view`, an icon position for each `filename => (x, y)` in `icons`, and the alias of a picture shown
behind the icons, or `nothing` for the default background. The window shows the picture
(`backgroundType` 2) exactly when one is given.

The alias names the volume the picture is on, so it is built by the caller, usually with
[`background_alias`](@ref); [`bind_volume`](@ref) points a layout at another volume.

A layout is read from and written to a `.DS_Store` with Julia's `read` and `write`, on a path or
an `IO`:

```julia
alias = background_alias("MyApp", ".background/background.tiff")
layout = DSStoreLayout(["MyApp.app" => (180, 170), "Applications" => (480, 170)], ViewConfig(iconSize = 128);
                       backgroundImageAlias = alias)
write("/Volumes/MyApp/.DS_Store", layout)
read("/Volumes/MyApp/.DS_Store", DSStoreLayout) == layout    # true
```

`DSStoreLayout(records)` takes the raw records of a [`read_dsstore`](@ref) result, and
[`records`](@ref) gives them for [`write_dsstore`](@ref). A layout holds the presentation only:
other records of a file, such as Finder's per-file metadata, are not kept.
"""
struct DSStoreLayout
    icons::Vector{Pair{String, Position}}           # sorted by name
    view::ViewConfig
    backgroundImageAlias::Union{Alias, Nothing}

    function DSStoreLayout(icons, view::ViewConfig = ViewConfig(); backgroundImageAlias::Union{Alias, Nothing} = nothing)
        entries = Pair{String, Position}[]
        for (filename, pos) in icons
            filename == "." && throw(ArgumentError("\".\" holds the view options; it has no icon position"))
            length(pos) == 2 || throw(ArgumentError("an icon position is (x, y), got $(repr(pos))"))
            push!(entries, String(filename) => (Int(pos[1]), Int(pos[2])))
        end
        allunique(first.(entries)) || throw(ArgumentError("icon positions given more than once for the same name"))
        return new(sort!(entries; by = first), view, backgroundImageAlias)
    end
end

Base.:(==)(a::DSStoreLayout, b::DSStoreLayout) =
    a.icons == b.icons && a.view == b.view && a.backgroundImageAlias == b.backgroundImageAlias

Base.hash(layout::DSStoreLayout, h::UInt) =
    hash(layout.backgroundImageAlias, hash(layout.view, hash(layout.icons, hash(DSStoreLayout, h))))

"""
    DSStoreLayout(records::AbstractDict)

The layout in the raw records of a `.DS_Store`, as [`read_dsstore`](@ref) returns them:

- `view`: the [`ViewConfig`](@ref) of the `.` entry; settings it has no field for are dropped with a warning
- `icons`: `filename => (x, y)` for each entry with an icon position
- `backgroundImageAlias`: the alias of the background picture, or `nothing`
"""
function DSStoreLayout(records::AbstractDict)
    entry = get(records, ".", Dict{Symbol, Any}())
    view = ViewConfig(entry)

    icvp = get(entry, :icvp, nothing)
    alias = icvp isa AbstractDict ? get(icvp, "backgroundImageAlias", nothing) : nothing
    backgroundImageAlias = alias isa Alias ? alias : nothing

    icons = Pair{String, Position}[]
    for (filename, fields) in records
        filename == "." && continue
        pos = get(fields, :Iloc, nothing)
        isnothing(pos) || push!(icons, String(filename) => (Int(pos[1]), Int(pos[2])))
    end

    return DSStoreLayout(icons, view; backgroundImageAlias)
end

# The `.` entry of a `.DS_Store`: `:bwsp`, `:icvp`, `:vSrn` and, unless `view.icvl` is `nothing`, `:icvl`
function folder_records(view::ViewConfig, backgroundImageAlias::Union{Alias, Nothing})
    bwsp = Dict{Any, Any}(String(k) => getfield(view, k) for k in BWSP_KEYS)
    bwsp["WindowBounds"] = format_bounds(view.WindowBounds)
    icvp = Dict{Any, Any}(String(k) => getfield(view, k) for k in ICVP_KEYS)
    icvp["backgroundType"] = isnothing(backgroundImageAlias) ? 0 : 2
    isnothing(backgroundImageAlias) || (icvp["backgroundImageAlias"] = backgroundImageAlias)
    entry = Dict{Symbol, Any}(:bwsp => bwsp, :icvp => icvp, :vSrn => view.vSrn)
    isnothing(view.icvl) || (entry[:icvl] = view.icvl)
    entry
end

"""
    records(layout::DSStoreLayout) -> Dict{String, Dict{Symbol, Any}}

The raw records of `layout`, the dictionary [`write_dsstore`](@ref) takes and [`read_dsstore`](@ref)
returns: the view options and background under `"."`, and an `:Iloc` record per icon.
"""
function records(layout::DSStoreLayout)
    entries = Dict{String, Dict{Symbol, Any}}("." => folder_records(layout.view, layout.backgroundImageAlias))
    for (filename, pos) in layout.icons
        entries[filename] = Dict{Symbol, Any}(:Iloc => pos)
    end
    entries
end

Base.read(io::IO, ::Type{DSStoreLayout}) = DSStoreLayout(read_dsstore(io))
Base.write(io::IO, layout::DSStoreLayout) = write_dsstore(io, records(layout))


"""
    ViewConfig(entry::AbstractDict)

View options from the `.` entry of a [`read_dsstore`](@ref) result, e.g.
`ViewConfig(read_dsstore(path)["."])`, or from the same structure with string
keys, as parsed from a TOML file. Settings that `ViewConfig` has no field for
are reported with a warning and dropped. The background (`backgroundType` and the
picture alias) is not a view option and is skipped, see [`DSStoreLayout`](@ref).
A record that is absent keeps its default, except
`icvl`, which is then left out as well when the entry comes from a `.DS_Store`
(symbol keys).
"""
function ViewConfig(entry::AbstractDict)
    kw = Dict{Symbol, Any}()
    ignored = String[]
    records = Dict{Symbol, Any}(Symbol(k) => v for (k, v) in entry)
    bwsp = get(records, :bwsp, Dict())
    icvp = get(records, :icvp, Dict())
    for (k, v) in bwsp
        key = Symbol(k)
        if key === :WindowBounds
            kw[key] = parse_bounds(v)
        elseif key in BWSP_KEYS
            kw[key] = v
        else
            push!(ignored, "bwsp/$k")
        end
    end
    for (k, v) in icvp
        key = Symbol(k)
        if key === :backgroundImageAlias || key === :backgroundType
            continue
        elseif key in ICVP_KEYS
            kw[key] = v
        else
            push!(ignored, "icvp/$k")
        end
    end
    haskey(records, :vSrn) && (kw[:vSrn] = records[:vSrn])
    if haskey(records, :icvl)
        kw[:icvl] = records[:icvl]
    elseif keytype(entry) === Symbol
        kw[:icvl] = nothing
    end
    for k in keys(records)
        k in (:bwsp, :icvp, :vSrn, :icvl) || push!(ignored, String(k))
    end
    isempty(ignored) || @warn "ViewConfig: ignoring unsupported settings" ignored
    ViewConfig(; kw...)
end

# ---------------------------------------------------------------------------
# Binding a layout to a volume name
# ---------------------------------------------------------------------------

carbon_name(s::AbstractString) = replace(s, ':' => '/')

"""
    bind_volume(alias::Alias, volume_name) -> Alias

`alias` pointing at the same path on a volume named `volume_name`, mounted at
`/Volumes/<volume_name>`: the volume name, the mount point (when one is recorded), the
parent folder name of a target in the volume root and the volume part of a Carbon path
are replaced. Dates and catalog node ids are kept.

Finder finds a background picture through its alias, so the alias has to name the
volume the layout ends up on.

    bind_volume(layout::DSStoreLayout, volume_name) -> DSStoreLayout

`layout` with its background picture alias pointed at `volume_name`; a layout without a
picture is returned as it is.
"""
function bind_volume(alias::Alias, volume_name::AbstractString)
    v, t = alias.volume, alias.target
    name = String(volume_name)
    mount_point = isnothing(v.posix_path) ? nothing : "/Volumes/" * name
    in_root = !isnothing(t.posix_path) && !occursin('/', normalize_image_path(t.posix_path))
    folder_name = in_root && !isnothing(t.folder_name) ? name : t.folder_name
    carbon_path = t.carbon_path
    if !isnothing(carbon_path) && startswith(carbon_path, carbon_name(v.name) * ":")
        carbon_path = carbon_name(name) * chopprefix(carbon_path, carbon_name(v.name))
    end
    volume = VolumeInfo(name, v.creation_date, v.fs_type, v.disk_type, v.attribute_flags, v.fs_id,
                        mount_point, v.disk_image_alias)
    target = TargetInfo(t.kind, t.filename, t.folder_cnid, t.cnid, t.creation_date, t.creator_code,
                        t.type_code, t.levels_from, t.levels_to, folder_name, t.cnid_path, carbon_path,
                        t.posix_path, t.user_home_prefix_len)
    Alias(alias.appinfo, alias.version, volume, target, alias.extra)
end

bind_volume(layout::DSStoreLayout, volume_name::AbstractString) =
    isnothing(layout.backgroundImageAlias) ? layout :
    DSStoreLayout(layout.icons, layout.view; backgroundImageAlias = bind_volume(layout.backgroundImageAlias, volume_name))

end
