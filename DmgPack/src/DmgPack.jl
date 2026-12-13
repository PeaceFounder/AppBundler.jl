module DmgPack

include("DSStoreParser/DSStoreParser.jl")
include("DSStore.jl")
include("HFSTools.jl")
include("HFSImg.jl")
include("Validation.jl")
include("Utils.jl")

"""
    ImageBackend

Abstract supertype for disk image backends used by [`DMG`](@ref). A backend implements two methods:

- `build_image(backend, stage, img; volume_name, verbose)`: create a raw disk image `img` from the staging directory `stage`
- `compress_image(backend, img, destination; compression)`: convert the raw image into a compressed `.dmg` at `destination`

See [`XorrisoBackend`](@ref) and [`HFSPlusBackend`](@ref).
"""
abstract type ImageBackend end

include("xorriso.jl")
include("hfs.jl")

using rcodesign_jll: rcodesign
using Random: RandomDevice
using Base64
using IconTools

# import .HFSImg                  # for HFSImg.catalog, used by bind_catalog!
using .DSStore: ViewConfig, DSStoreLayout, background_alias, bind_volume
using .Validation: validate

# Exported: the names a typical build uses. The verbs are public but not exported, since `stage`,
# `pack`, `unpack` and `sign` are generic enough to clash with other packages (AppBundler exports
# its own `stage`); import them explicitly, e.g. `import DmgPack: stage, pack`. The backends are
# public too: `pack` picks `HFSPlusBackend` by default, so only a different choice names one.
export AppLayout, VolumeLayout, ViewConfig
export PfxSigner, generate_signer, launcher_stub
# `public` is a keyword from Julia 1.11 on; built as an expression so Julia 1.10 can still parse the file.
if VERSION >= v"1.11.0-DEV.469"
    eval(Expr(:public, :stage, :pack, :unpack, :sign, :validate,
                       :ImageBackend, :HFSPlusBackend, :XorrisoBackend,
                       :DSStore, :DSStoreParser, :Validation))
end


abstract type Signer end

struct PfxSigner <: Signer
    path::String
    password::String
end


"""
    generate_self_signed_certificate(destination; person_name = "AppBundler", country = "XX",
                                     validity_days = 365, force = false, password = "") -> password

Write a self-signed code signing certificate with its private key to the PKCS #12 file `destination`,
encrypted with `password`. An existing file is replaced only with `force = true`.
"""
function generate_self_signed_certificate(destination; person_name = "AppBundler", country = "XX", validity_days = 365, force = false, password = "")

    if ispath(destination)
        force || error("Certificate at $destination already exists. Use `force = true` to overwrite it")
        rm(destination)
    end

    mkpath(dirname(destination))

    run(`$(rcodesign()) generate-self-signed-certificate --person-name="$person_name" --p12-file="$destination" --p12-password="$password" --country-name=$country --validity-days="$validity_days"`)

    println("""
    The certificate is encrypted with a strong encryption algorithm and stored at $destination; to use the certificate set the certificate password "$password"
    """)

    return password
end

"""
    generate_signer(; path = tempname(), person_name = "AppBundler", country = "XX", validity_days = 365, force = true) -> PfxSigner

A signer with a new self-signed certificate at `path`, encrypted with a random password. An existing file at
`path` is replaced, unless `force = false`.
"""
function generate_signer(; path = tempname(), person_name = "AppBundler", country = "XX", validity_days = 365, force = true)

    password = Base64.base64encode(rand(RandomDevice(), UInt8, 16))
    generate_self_signed_certificate(path; person_name, country, validity_days, password, force)

    return PfxSigner(path, password)
end

const ICON_EXTENSIONS = (".png", ".svg")

# An .icns at `destination` from `source`: a ready-made .icns is copied, a .png or .svg is the
# picture it is generated from
function materialize_icon(source::String, destination)

    isfile(source) || throw(ArgumentError("icon: $source does not exist"))
    extension = lowercase(splitext(source)[2])
    mkpath(dirname(destination))

    if extension == ".icns"
        cp(source, destination; force = true)
    elseif extension in ICON_EXTENSIONS
        write(destination, IconTools.toicns(IconTools.load(source)))
    else
        throw(ArgumentError("an icon must be a ready-made .icns or a .png or .svg picture, got $source"))
    end

    return
end

# ---------------------------------------------------------------------------
# Application bundle
# ---------------------------------------------------------------------------

"""
    AppLayout(; info_plist, icon = <IconTools example icon>, launcher = nothing)

The files that make a directory an application bundle:

- `info_plist`: contents of `Contents/Info.plist`
- `icon`: path of a ready-made `.icns` file, copied, or of a `.png` or `.svg` picture it is generated from; written to `Contents/Resources/icon.icns`
- `launcher`: path of the executable copied to `Contents/MacOS/<CFBundleExecutable>`, or `nothing` to leave it to the caller

The layout does not name the bundle. The name is that of the directory the layout is
staged into, see [`stage`](@ref).
"""
Base.@kwdef struct AppLayout
    info_plist::String                              # Info.plist contents
    icon::String = joinpath(pkgdir(IconTools), "assets/icon.svg")
    launcher::Union{String,Nothing} = nothing       # path → Contents/MacOS/<executable>, executable bit set
end

function extract_executable_name(info_plist)

    re = r"<key>\s*CFBundleExecutable\s*</key>\s*<string>\s*(.*?)\s*</string>"
    m = match(re, info_plist)
    isnothing(m) && error("Info.plist has no CFBundleExecutable entry, which names the launcher in Contents/MacOS")

    return String(m.captures[1])
end

"""
    stage(layout::AppLayout, app)

Write the bundle skeleton described by `layout` into the directory `app`, creating it if needed:
`Contents/Info.plist`, `Contents/Resources/icon.icns` and, if `layout.launcher` is set,
`Contents/MacOS/<CFBundleExecutable>`.

`app` is the bundle itself, e.g. `joinpath(root, "MyApp.app")`. Its name is the name the
application is signed and packed under, so it is chosen here and nowhere else.
"""
function stage(layout::AppLayout, app::String)

    contents = joinpath(app, "Contents")
    mkpath(contents)

    materialize_icon(layout.icon, joinpath(contents, "Resources/icon.icns"))

    write(joinpath(contents, "Info.plist"), layout.info_plist)

    if !isnothing(layout.launcher)

        executable_name = extract_executable_name(layout.info_plist)
        exe_path = joinpath(contents, "MacOS", executable_name)

        mkpath(dirname(exe_path))
        cp(layout.launcher, exe_path; force = true)
        chmod(exe_path, 0o755)

    end

    return
end

# ---------------------------------------------------------------------------
# Volume
# ---------------------------------------------------------------------------

const Position = Tuple{Int, Int}

position(p) = length(p) == 2 ? (Int(p[1]), Int(p[2])) :
    throw(ArgumentError("an icon position is (x, y), got $(repr(p))"))

"""
    VolumeLayout(; background = nothing, window_size = <size of background>, window_position = (200, 120),
                 app_position = (161, 150), applications_position = (432, 150), icons = [], icon = nothing,
                 view_options...)

How the root folder of the disk image is presented when it is opened in Finder:

- `background`: path of a picture shown behind the icons, written to `.background/` on the volume; `nothing` for none.
  A `.png` or `.svg` picture is converted to a `.tiff` file with a 1× and a 2× representation (see
  `IconTools.totiff`), so that it is sharp on Retina displays; any other file, such as a ready-made `.tiff`, is
  copied as it is. Transparent parts of a converted picture get the window's background colour,
  `backgroundColorRed`, `backgroundColorGreen` and `backgroundColorBlue`, white by default, as Finder shows no
  background picture with an alpha channel. The picture is shown at its size in points: a PNG's at 72 dpi unless its resolution says
  otherwise, so a 2× export is saved at 144 dpi; an SVG's at one CSS pixel per point
- `window_size`: `(width, height)` of the window's icon area in points, the area `app_position` and
  `icons` are measured in. It defaults to the size of `background` (see `IconTools.pointsize`, which
  reads `.png`, `.svg` and `.tiff` pictures), so that the picture fills the window, and to
  `(600, 338)` without one
- `window_position`: `(x, y)` of the lower left corner of the window on the screen, in points from the
  lower left corner of the screen, so y runs from bottom to top. Finder cannot centre a window on the
  screen, but moves it onto the display when it would be off it.
- `app_position`: `(x, y)` of the application icon in the window
- `applications_position`: `(x, y)` of the `Applications` link the application is dragged onto; `nothing` leaves the link out
- `icons`: `name => (x, y)` for any other item placed in the volume root
- `icon`: icon of the volume, shown for the mounted disk in Finder and on the desktop: the path of a ready-made
  `.icns` file or a `.png` or `.svg` picture, written to `.VolumeIcon.icns`; `nothing` for the default disk icon.
  macOS shows it only when the volume is flagged as having a custom icon, which [`HFSPlusBackend`](@ref) does
  and [`XorrisoBackend`](@ref) cannot
- `view_options`: window and icon view options, the fields of [`DSStore.ViewConfig`](@ref) such as
  `iconSize`, `textSize` or `ShowSidebar`. The window's `WindowBounds` is worked out from `window_size`
  and `window_position` (see [`view_config`](@ref)); given here, it is used as it is instead

The layout names neither the application nor the volume. [`stage`](@ref) reads the name of the
bundle from the volume root and takes the volume name, which the background picture is referred
to on.
"""
struct VolumeLayout
    view::ViewConfig
    background::Union{String, Nothing}
    app_position::Position
    applications_position::Union{Position, Nothing}
    icons::Vector{Pair{String, Position}}
    icon::Union{String, Nothing}
end

# Background pictures converted to a TIFF file with a representation per display scale
const CONVERTED_BACKGROUNDS = (".png", ".svg")

converts_background(path) = lowercase(splitext(path)[2]) in CONVERTED_BACKGROUNDS

# Where the background picture of a layout is on the volume, relative to its root
function background_path(layout::VolumeLayout)
    isnothing(layout.background) && return nothing
    name = basename(layout.background)
    converts_background(name) && (name = first(splitext(name)) * ".tiff")
    return ".background/" * name
end

# The background picture at `destination`: converted to TIFF, its transparent parts flattened
# onto `plate`, or copied
function materialize_background(source::String, destination; plate = IconTools.RGBA(1.0, 1.0, 1.0, 1.0))
    isfile(source) || throw(ArgumentError("background: $source does not exist"))
    mkpath(dirname(destination))
    if converts_background(source)
        write(destination, IconTools.totiff(source; plate))
    else
        cp(source, destination; force = true)
    end
    return
end

# Shared with the defaults of ViewConfig, so that a window is placed alike whichever way it is made
using .DSStore: TITLEBAR_HEIGHT, DEFAULT_WINDOW_SIZE, DEFAULT_WINDOW_POSITION

point_pair(p, what) = length(p) == 2 ? (Int(p[1]), Int(p[2])) :
    throw(ArgumentError("$what is a pair of numbers, got $(repr(p))"))

# Size of a background picture in points, which the window is given by default
function background_size(path::AbstractString)
    isfile(path) || throw(ArgumentError("background: $path does not exist"))
    lowercase(splitext(path)[2]) in (".png", ".svg", ".tif", ".tiff") ||
        throw(ArgumentError("background: the size of $(basename(path)) is not known; pass `window_size`"))
    return IconTools.pointsize(path)
end

"""
    view_config(; window_size = (600, 338), window_position = (200, 120), view_options...) -> ViewConfig

The [`DSStore.ViewConfig`](@ref) with `view_options` and the `WindowBounds` of a window with its lower
left corner at `window_position`, measured from the lower left corner of the screen, and an icon area
of `window_size`, both in points. The title bar is added to the height and, when `ShowSidebar`,
`SidebarWidth` to the width. The toolbar, tab bar, status bar and path bar are not accounted for;
showing them warns. `WindowBounds` given in `view_options` is used
as it is, and `window_size` and `window_position` are then not looked at.
"""
function view_config(; window_size = DEFAULT_WINDOW_SIZE, window_position = DEFAULT_WINDOW_POSITION, view_options...)

    haskey(view_options, :WindowBounds) && return ViewConfig(; view_options...)

    w, h = point_pair(window_size, "window_size")
    x, y = point_pair(window_position, "window_position")
    (w > 0 && h > 0) || throw(ArgumentError("window_size must be positive, got $((w, h))"))

    view = ViewConfig(; view_options...)
    (view.ShowToolbar || view.ShowTabView || view.ShowStatusBar || view.ShowPathbar) &&
        @warn "window_size is the icon area; the toolbar, tab bar, status bar and path bar are not added to it"
    width = w + (view.ShowSidebar ? view.SidebarWidth : 0)
    height = h + TITLEBAR_HEIGHT

    return ViewConfig(; view_options..., WindowBounds = (x, y, width, height))
end

function VolumeLayout(; background = nothing,
                      view = nothing,
                      window_size = nothing,
                      window_position = DEFAULT_WINDOW_POSITION, app_position = (161, 150),
                      applications_position = (432, 150), icons = [], icon = nothing, view_options...)

    if isnothing(view)
        # The picture is measured only when the window is sized from it
        if isnothing(window_size) && !haskey(view_options, :WindowBounds)
            window_size = isnothing(background) ? DEFAULT_WINDOW_SIZE : background_size(background)
        end
        view = view_config(; window_size = something(window_size, DEFAULT_WINDOW_SIZE), window_position, view_options...)
    end

    return VolumeLayout(view, background, position(app_position),
                        isnothing(applications_position) ? nothing : position(applications_position),
                        Pair{String, Position}[String(name) => position(p) for (name, p) in icons],
                        icon)
end

"""
    find_bundle(root; keyword = "bundle_name") -> String

Name of the application bundle in the volume root `root`, i.e. of its only `*.app` directory.
If there is none or more than one, the error asks for `keyword` to be passed instead.
"""
function find_bundle(root::AbstractString; keyword = "bundle_name")
    bundles = filter(name -> endswith(name, ".app") && isdir(joinpath(root, name)), readdir(root))
    length(bundles) == 1 && return only(bundles)
    isempty(bundles) && error("No application bundle (*.app) found in $root. Stage the application first or pass `$keyword`.")
    error("Several application bundles found in $root: $(join(bundles, ", ")). Pass `$keyword` to select one.")
end

# Name of an application bundle without the `.app` extension, the volume name used when none is given
app_name(bundle_name::AbstractString) = String(first(splitext(bundle_name)))

"""
    materialize_dsstore(layout::VolumeLayout, destination; bundle_name, volume_name)

Write the `.DS_Store` of `layout` to `destination` for an application bundle named `bundle_name`
(with the `.app` extension) on a volume named `volume_name`. The volume name is used only for
the alias of a background picture; [`pack`](@ref) rebinds that alias if the image ends up with
another name.
"""
function materialize_dsstore(layout::VolumeLayout, destination::String; bundle_name, volume_name)

    icons = Pair{String, Position}[bundle_name => layout.app_position]
    isnothing(layout.applications_position) || push!(icons, "Applications" => layout.applications_position)
    append!(icons, layout.icons)

    allunique(lowercase(first(icon)) for icon in icons) ||
        error("Icon positions given more than once for the same name: $(join(first.(icons), ", "))")

    mkpath(dirname(destination))
    image = background_path(layout)
    backgroundImageAlias = isnothing(image) ? nothing : background_alias(volume_name, image)

    write(destination, DSStoreLayout(icons, layout.view; backgroundImageAlias))

    return
end

"""
    stage(layout::VolumeLayout, root; bundle_name = find_bundle(root), volume_name = <bundle_name without .app>)

Write the Finder presentation described by `layout` into the volume root `root`: the
`Applications` link, the background picture under `.background/`, the volume icon as
`.VolumeIcon.icns` and the `.DS_Store` with the window options and icon positions.

The application bundle is expected in `root` already, which is where its name is read from, so
stage it first (see [`stage(::AppLayout, ::String)`](@ref)) or pass `bundle_name`.

`volume_name` is the name of the volume the background picture is referred to on. Give the name
later passed to [`pack`](@ref) and the staged `.DS_Store` is final; with another name `pack`
rebinds the picture's alias for the volume it creates. Without a background picture the volume
name does not matter.
"""
function stage(layout::VolumeLayout, root::String; bundle_name = find_bundle(root), volume_name = app_name(bundle_name))

    isdir(root) || error("Volume root $root is not a directory")

    if !isnothing(layout.background)
        # Finder shows no background from a TIFF with an alpha channel, so transparent parts of
        # the picture get the window's background colour
        view = layout.view
        plate = IconTools.RGBA(view.backgroundColorRed, view.backgroundColorGreen, view.backgroundColorBlue, 1.0)
        materialize_background(layout.background, joinpath(root, background_path(layout)); plate)
    end

    if !isnothing(layout.icon)
        materialize_icon(layout.icon, joinpath(root, ".VolumeIcon.icns"))
    end

    if !isnothing(layout.applications_position)
        link = joinpath(root, "Applications")
        Sys.iswindows() && error("the Applications link, a symbolic link to /Applications, cannot be made on Windows; " *
                                 "stage the volume on macOS or Linux, or leave the link out with `applications_position = nothing`")
        ispath(link) || islink(link) || symlink("/Applications", link; dir_target = true)
    end

    materialize_dsstore(layout, joinpath(root, ".DS_Store"); bundle_name, volume_name)

    return
end

# ---------------------------------------------------------------------------
# Signing
# ---------------------------------------------------------------------------

# Give the owner write permission on `path` and, for a directory, on everything in it, as
# `rcodesign` writes signatures into the files in place. Files copied from Julia artifacts, which
# are installed read-only, are read-only otherwise. Links are left alone.
function make_writable(path)
    add_write(p) = (mode = filemode(p) & 0o7777; mode & 0o200 == 0 && chmod(p, mode | 0o200))
    islink(path) && return
    add_write(path)
    isdir(path) || return
    for (root, dirs, files) in walkdir(path)
        for name in [dirs; files]
            p = joinpath(root, name)
            islink(p) || add_write(p)
        end
    end
    return
end

# Bundle-relative paths of the executables (Mach-O files of type MH_EXECUTE) in the bundle `app`
# other than its main executable, e.g. helpers and tools from Julia artifacts. Links are skipped.
function nested_executables(app)
    isdir(app) || return String[]
    info_plist = joinpath(app, "Contents/Info.plist")
    main = isfile(info_plist) ? joinpath("Contents/MacOS", extract_executable_name(read(info_plist, String))) : nothing
    found = String[]
    for (dir, _, files) in walkdir(app), name in files
        path = joinpath(dir, name)
        islink(path) && continue
        slices = Validation.macho_slices(path)
        isnothing(slices) && continue
        any(slice -> slice.filetype == Validation.MH_EXECUTE, slices) || continue
        rel = relpath(path, app)
        rel == main || push!(found, rel)
    end
    return sort!(found)
end

"""
    sign(app_stage, signer::PfxSigner; entitlements = nothing, shallow_signing = false,
         hardened_runtime = true, timestamp = true)

Sign the application bundle (or file) `app_stage` with `rcodesign`. The signatures are written into the
files in place, so read-only files in `app_stage`, such as those copied from Julia artifacts, are made
writable by their owner first.

`rcodesign` applies the hardened runtime and the entitlements to the main executable only; nested code
gets just the certificate and the timestamp. With deep signing, every other executable in the bundle,
such as the program the launcher starts or a tool from a Julia artifact, is therefore given them
explicitly, as notarization requires the hardened runtime on every executable and the program needs
the entitlements (for instance to allow JIT compilation) under it. Libraries keep the flags of their
signature; the hardened runtime of the process is that of its executable.

# Keyword Arguments
- `entitlements`: contents of an entitlements plist embedded in the signature, or `nothing`
- `shallow_signing = false`: sign all nested code (frameworks, helpers, libraries) as well as the bundle, which
  notarization requires. `true` signs only the top-level bundle: faster for large applications, enough for local
  testing, and a fallback where deep signing with `rcodesign` fails
- `hardened_runtime = true`: enable the hardened runtime, which notarization requires
- `timestamp = true`: have the signature time-stamped by Apple's time-stamp server, which notarization
  requires and which needs network access; `false` signs offline, e.g. for tests
"""
function sign(app_stage, signer::PfxSigner; entitlements = nothing, shallow_signing = false, hardened_runtime = true, timestamp = true)

    shallow_flag = shallow_signing ? `--shallow` : ``
    timestamp_flag = timestamp ? `` : `--timestamp-url none`

    make_writable(app_stage)

    # Settings for the main executable, unscoped, and for every other executable, scoped by its path
    scopes = shallow_signing ? [nothing] : [nothing; nested_executables(app_stage)]
    scoped(value, scope) = isnothing(scope) ? value : "$scope:$value"

    runtime_flag = ``
    if hardened_runtime
        for scope in scopes
            runtime_flag = `$runtime_flag --code-signature-flags $(scoped("runtime", scope))`
        end
    end

    entitlements_flag = ``
    entitlements_path = nothing

    if !isnothing(entitlements)
        entitlements_path = tempname()
        write(entitlements_path, entitlements)
        for scope in scopes
            entitlements_flag = `$entitlements_flag --entitlements-xml-path $(scoped(entitlements_path, scope))`
        end
    end

    try
        run(`$(rcodesign()) sign $shallow_flag $timestamp_flag --p12-file "$(signer.path)" --p12-password "$(signer.password)" $runtime_flag $entitlements_flag "$app_stage"`)
    finally
        isnothing(entitlements_path) || rm(entitlements_path; force = true)
    end

    return
end

# ---------------------------------------------------------------------------
# Packing
# ---------------------------------------------------------------------------

default_volume_name(root) = app_name(find_bundle(root; keyword = "volume_name"))

"""
    pack(root, destination; volume_name = <bundle name without .app>, compression = :lzma,
         backend = HFSPlusBackend(), verbose = false)

Create the disk image `destination` from the volume root `root`, a directory as left by
[`stage`](@ref) or by [`unpack`](@ref): the application bundle, and optionally the `Applications`
link, `.background/` and `.DS_Store`.

`volume_name` is the name the volume is mounted under. A `.DS_Store` in `root` that shows a
background picture refers to it through an alias naming the volume. If that alias names another
volume, as after staging with a different `volume_name` or unpacking another image, the
`.DS_Store` is rebuilt in place before the image is built: read as a [`DSStore.DSStoreLayout`](@ref),
pointed at `volume_name` with [`DSStore.bind_volume`](@ref) and written back. Records it has beyond
the window options, icon positions and background are dropped then. Otherwise the `.DS_Store` is
left as it is.

# Keyword Arguments
- `volume_name`: Name of the volume; limited to 32 characters with [`XorrisoBackend`](@ref)
- `compression = :lzma`: One of `:lzma`, `:bzip2`, `:zlib` or `:lzfse`
- `backend = HFSPlusBackend()`: The [`ImageBackend`](@ref) that builds the image. [`HFSPlusBackend`](@ref) can be
  reproducible, shows a volume icon and gives the image [`unpack`](@ref) reads; [`XorrisoBackend`](@ref) builds an
  ISO 9660 image with xorriso instead
- `verbose = false`: Passed on to the backend
"""
function pack(root, destination;
              volume_name = default_volume_name(root),
              compression = :lzma,                            # :lzma | :bzip2 | :zlib | :lzfse
              backend = HFSPlusBackend(),
              verbose = false)

    isdir(root) || error("Volume root $root is not a directory")
    compression in [:lzma, :bzip2, :zlib, :lzfse] || error("Compression can only be `compression=[:lzma|:bzip2|:zlib|:lzfse]`")
    check_volume_name(backend, volume_name)

    dsstore_path = joinpath(root, ".DS_Store")
    if isfile(dsstore_path)
        layout = read(dsstore_path, DSStoreLayout)
        alias = layout.backgroundImageAlias
        if !isnothing(alias) && alias.volume.name != volume_name
            write(dsstore_path, bind_volume(layout, volume_name))
        end
    end

    img = tempname()

    try
        println("Forming image at $img")
        build_image(backend, root, img; volume_name, verbose)

        println("Compressing img to dmg with $compression algorithm at $destination")
        compress_image(backend, img, destination; compression)
    finally
        rm(img; force = true)
    end

    return
end


"""
    unpack(source, destination; verbose = false) -> (; volume_name)

Extract the disk image `source` into the directory `destination`, which then is a volume root
that [`pack`](@ref) accepts. Returns the name of the volume, or `nothing` for it if the image
does not hold an HFS+ volume.

```julia
info = unpack("MyApp.dmg", root)
pack(root, "Copy.dmg"; info.volume_name)
```
"""
function unpack(source, destination; verbose = false)

    raw_image = tempname()

    try
        run(`$(dmg()) extract $source $raw_image`)
        HFSTools.extract_hfs_filesystem(raw_image, destination)

        if verbose
            HFSTools.explore_hfs_image(raw_image)
        end

        return (; volume_name = HFSTools.volume_name(raw_image))
    finally
        rm(raw_image; force = true)
    end
end

function notarize(destination, signer::PfxSigner, notary)

    run(`$(rcodesign()) sign --p12-file "$(signer.path)" --p12-password "$(signer.password)" "$destination"`)

    return
end


end # module DmgPack
