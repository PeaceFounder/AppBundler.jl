module DmgPack

include("DSStoreParser/DSStoreParser.jl")
include("DSStore.jl")
include("HFSTools.jl")
include("HFSImg.jl")
include("Validation.jl")

using rcodesign_jll: rcodesign
using Random: RandomDevice
using Base64
using Dates
using Base.BinaryPlatforms: Platform
import AppBundlerUtils_jll
using Artifacts
using IconTools

using libdmg_hfsplus_jll: dmg, hfsplus
using Xorriso_jll: xorriso
using .HFSImg: build_hfs
# import .HFSImg                  # for HFSImg.catalog, used by bind_catalog!
using .DSStore: ViewConfig, DSStoreLayout, background_alias, bind_volume
using .Validation: validate

# Exported: the names a typical build uses. The verbs are public but not exported, since `stage`,
# `pack`, `unpack` and `sign` are generic enough to clash with other packages (AppBundler exports
# its own `stage`); import them explicitly, e.g. `import DmgPack: stage, pack`. The backends are
# public too: `pack` picks `HFSPlusBackend` by default, so only a different choice names one.
export AppLayout, VolumeLayout, IconSource, ViewConfig
export PfxSigner, generate_signer, launcher_stub
# `public` is a keyword from Julia 1.11 on; built as an expression so Julia 1.10 can still parse the file.
if VERSION >= v"1.11.0-DEV.469"
    eval(Expr(:public, :stage, :pack, :unpack, :sign, :validate,
                       :ImageBackend, :HFSPlusBackend, :XorrisoBackend,
                       :DSStore, :DSStoreParser, :Validation))
end


"""
    ImageBackend

Abstract supertype for disk image backends used by [`DMG`](@ref). A backend implements two methods:

- `build_image(backend, stage, img; volume_name, verbose)`: create a raw disk image `img` from the staging directory `stage`
- `compress_image(backend, img, destination; compression)`: convert the raw image into a compressed `.dmg` at `destination`

See [`XorrisoBackend`](@ref) and [`HFSPlusBackend`](@ref).
"""
abstract type ImageBackend end

"""
    XorrisoBackend(; hfsplus = false)

Image backend that builds the disk image with `xorriso` (`-as mkisofs`) and compresses it with `dmg dmg` from libdmg-hfsplus.

The image is an ISO 9660 filesystem with Rock Ridge extensions (preserving POSIX permissions and symlinks) and relaxed filenames.

# Keyword Arguments
- `hfsplus = false`: If `true`, pass `-hfsplus` to `xorriso` so the image also carries an HFS+ filesystem, which macOS mounts natively. If `false`, the image is a plain ISO 9660 image.

Selected with the `dmg.backend = "xorriso"` preference; `hfsplus` is read from `dmg.xorriso.hfsplus`.
"""
@kwdef struct XorrisoBackend <: ImageBackend
    hfsplus::Bool = false
end

"""
    check_volume_name(backend::ImageBackend, volume_name)

Throw an error if `backend` cannot create a volume named `volume_name`.
"""
function check_volume_name(backend::XorrisoBackend, volume_name::AbstractString)
    isempty(volume_name) && error("The volume name must not be empty")
    n = length(volume_name)
    n <= 32 || error("Volume name \"$volume_name\" is $n characters long; xorriso allows at most 32")
    return
end

"""
    build_image(backend::XorrisoBackend, stage, img; volume_name = "", verbose = true)

Create the ISO image `img` from the directory `stage` using `xorriso`, with `volume_name` as the volume label.
"""
function build_image(backend::XorrisoBackend, stage, img; volume_name = "", verbose = true)

    if isfile(joinpath(stage, ".VolumeIcon.icns"))
        @warn "The volume icon .VolumeIcon.icns in $stage will be ignored: XorrisoBackend cannot set the Finder flag that makes macOS show it. The file is still copied into the image. Use HFSPlusBackend, the default, to show a volume icon."
    end

    hfsplus_flag = backend.hfsplus ? `-hfsplus` : ``
    run(`$(xorriso()) -as mkisofs -V "$volume_name" $hfsplus_flag -relaxed-filenames -D -R -no-pad -o $img $stage`)

    # xorriso types every file "????" with creator "????", which macOS shows as a com.apple.FinderInfo
    # attribute that codesign --strict refuses in a signed bundle; xorriso cannot write the zero codes
    backend.hfsplus && HFSTools.clear_file_types!(img)

    return
end

"""
    compress_image(backend::XorrisoBackend, img, destination; compression = :lzma)

Convert the ISO image `img` into a compressed `.dmg` at `destination` with `dmg dmg`. `compression` is one of `:lzma`, `:bzip2`, `:zlib` or `:lzfse`.
"""
function compress_image(backend::XorrisoBackend, img, destination; compression = :lzma)
    run(`$(dmg()) dmg $img $destination --compression=$compression`)
    return
end

"""
    HFSPlusBackend(; free_space = 0, blocksize = 4096, uid = 99, gid = 99, timestamp = nothing, uuid = rand(UInt64),
                     normalize_modes = true)

Image backend that builds an HFS+ volume with the pure-Julia `HFSImg.build_hfs` and compresses it with `dmg build` from libdmg-hfsplus.

The volume is sized to fit the staged contents exactly, plus `free_space`. Modification times and symlinks are preserved, and permission bits are normalized (see `normalize_modes`); hard links become separate copies. Names that collide on case-insensitive HFS+ (including Unicode-normalization collisions) are rejected.

# Keyword Arguments
- `free_space = 0`: Extra free space in bytes to add to the volume, rounded up to whole blocks
- `blocksize = 4096`: Allocation block size in bytes; must be a power of two ≥ 512
- `uid = 99`, `gid = 99`: Owner and group recorded for every item (99 is "unknown", which macOS maps to the current user)
- `timestamp = nothing`: If set (a UTC `DateTime`), forces the dates of all items and of the volume. With `nothing`, each item keeps its own mtime and the volume takes the newest one
- `uuid = rand(UInt64)`: Non-zero 64-bit volume identifier. It is the only random part of an image
- `normalize_modes = true`: Record permissions `755` for folders, symlinks and files with an execute bit, and `644` for other files, so that the image does not depend on the umask or on the system the files were staged on. With `false`, each item keeps its staged permission bits

For byte-for-byte reproducible images, fix both `timestamp` and `uuid` (the default `uuid` is drawn randomly each time the backend is constructed), and keep `normalize_modes`.

Selected with the `dmg.backend = "hfsplus"` preference; `free_space` is read from `dmg.hfsplus.free_space`.
"""
@kwdef struct HFSPlusBackend <: ImageBackend
    free_space::Integer = 0
    blocksize::Integer = 4096
    uid::Integer = 99
    gid::Integer = 99
    timestamp::Union{Nothing, DateTime} = nothing
    uuid::UInt64 = rand(UInt64)
    normalize_modes::Bool = true
end

function check_volume_name(backend::HFSPlusBackend, volume_name::AbstractString)
    isempty(volume_name) && error("The volume name must not be empty")
    n = length(transcode(UInt16, volume_name))
    n <= 255 || error("Volume name \"$volume_name\" is $n UTF-16 code units long; HFS+ allows at most 255")
    return
end

"""
    build_image(backend::HFSPlusBackend, stage, img; volume_name = "untitled", verbose = false)

Create the HFS+ image `img` from the directory `stage` with `HFSImg.build_hfs`, using `volume_name` as the volume name. `verbose` is accepted for interface compatibility and is unused.

A `.VolumeIcon.icns` in `stage` is shown as the icon of the volume.
"""
function build_image(backend::HFSPlusBackend, stage, img; volume_name = "untitled", verbose = false)

    (; free_space, blocksize, uid, gid, timestamp, uuid, normalize_modes) = backend
    #bind_catalog!(stage, volume_name; timestamp)
    build_hfs(stage, img; volname = volume_name, free_space, blocksize, uid, gid, timestamp, uuid, normalize_modes)

    return
end

# # Set the modification (and access) time of `path` to `mtime`, in Unix seconds
# function set_mtime(path::AbstractString, mtime::Real)
#     f = Base.Filesystem.open(path, Base.Filesystem.JL_O_WRONLY)
#     try
#         Base.Filesystem.futime(f, Float64(mtime), Float64(mtime))
#     finally
#         close(f)
#     end
# end

# """
#     bind_catalog!(root, volume_name; timestamp = nothing) -> Bool

# Complete the background picture alias in `root/.DS_Store` for the HFS+ volume `HFSImg.build_hfs` creates from `root`
# under the name `volume_name`: the catalog node ids of the picture and of its folder, and the creation dates of the
# picture and of the volume, as given by `HFSImg.catalog(root; timestamp)`. Finder writes these into the aliases it
# makes; without them it finds the picture by volume name and path alone.

# The modification time of the `.DS_Store` is kept, so that the dates the image gets do not change by rewriting it.
# Returns whether the file was rewritten: not when it has no background picture, the picture is not in `root`, or the
# alias is complete already.
# """
# function bind_catalog!(root::AbstractString, volume_name::AbstractString; timestamp = nothing)

#     path = joinpath(root, ".DS_Store")
#     isfile(path) || return false

#     layout = read(path, DSStoreLayout)
#     isnothing(layout.backgroundImageAlias) && return false

#     image = DSStore.normalize_image_path(something(layout.backgroundImageAlias.target.posix_path, ""))
#     entries = HFSImg.catalog(root; timestamp)
#     if !haskey(entries.ids, image)
#         @warn "The background picture $image is not in $root; its alias is left as it is"
#         return false
#     end

#     folder = dirname(image)
#     alias = background_alias(volume_name, image;
#                              volume_created = Dates.unix2datetime(entries.volume_date),
#                              image_created = Dates.unix2datetime(entries.dates[image]),
#                              folder_cnid = isempty(folder) ? 2 : entries.ids[folder],
#                              image_cnid = entries.ids[image])
#     alias == layout.backgroundImageAlias && return false

#     mtime = stat(path).mtime
#     write(path, DSStoreLayout(layout.icons, layout.view; backgroundImageAlias = alias))
#     set_mtime(path, mtime)

#     return true
# end

"""
    compress_image(backend::HFSPlusBackend, img, destination; compression = :lzma)

Convert the HFS+ image `img` into a compressed `.dmg` at `destination` with `dmg build`. `compression` is one of `:lzma`, `:bzip2`, `:zlib` or `:lzfse`.
"""
function compress_image(backend::HFSPlusBackend, img, destination; compression = :lzma)
    
    run(`$(dmg()) build $img $destination --compression=$compression`)
    set_segment_id!(destination, segment_id(backend.uuid))
    
    return
end

# libdmg-hfsplus fills the UDIF segment identifier of an image with unseeded `rand()`, whose values
# depend on the C library: glibc and macOS give different ones. The identifier only matches up the
# parts of an image split into several files, so DmgPack sets it to the volume `uuid` (big-endian, as
# HFS+ stores it) followed by eight zero bytes: an image with a fixed `uuid` is then the same wherever
# it is built, and images with random ones get different identifiers, as with hdiutil.
segment_id(uuid::UInt64) = [reinterpret(UInt8, [hton(uuid)]); zeros(UInt8, 8)]

# Write `id` into the UDIF trailer (`koly`, the last 512 bytes) of the image at `path`, as its segment
# identifier (bytes 64 to 79); no checksum covers it
function set_segment_id!(path, id::Vector{UInt8})
    length(id) == 16 || throw(ArgumentError("a segment identifier has 16 bytes, got $(length(id))"))
    open(path, "r+") do io
        trailer = filesize(io) - 512
        trailer >= 0 && String(read(seek(io, trailer), 4)) == "koly" || error("$path has no UDIF trailer")
        write(seek(io, trailer + 64), id)
    end
    return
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

"""
    IconSource(path)

Source image (`.svg`, `.png`) from which `icon.icns` is generated. Requires `using IconTools`.
"""
struct IconSource
    path::String
end

function materialize_icon(source::String, destination)
    mkpath(dirname(destination))
    cp(source, destination; force = true)
end

function materialize_icon(source::IconSource, destination)

    mkpath(dirname(destination))
    img = IconTools.load(source.path)
    write(destination, IconTools.toicns(img))

    return
end

# ---------------------------------------------------------------------------
# Application bundle
# ---------------------------------------------------------------------------

"""
    AppLayout(; info_plist, icon = IconSource(<IconTools default>), launcher = nothing)

The files that make a directory an application bundle:

- `info_plist`: contents of `Contents/Info.plist`
- `icon`: path of a ready-made `.icns` file, or an [`IconSource`](@ref) it is generated from; written to `Contents/Resources/icon.icns`
- `launcher`: path of the executable copied to `Contents/MacOS/<CFBundleExecutable>`, or `nothing` to leave it to the caller

The layout does not name the bundle. The name is that of the directory the layout is
staged into, see [`stage`](@ref).
"""
Base.@kwdef struct AppLayout
    info_plist::String                              # Info.plist contents
    icon::Union{String, IconSource} = IconSource(joinpath(pkgdir(IconTools), "assets/icon.svg"))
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
    VolumeLayout(; view = ViewConfig(), background = nothing, app_position = (161, 150),
                 applications_position = (432, 150), icons = [], icon = nothing)

How the root folder of the disk image is presented when it is opened in Finder:

- `view`: window and icon view options, see [`DSStore.ViewConfig`](@ref)
- `background`: path of a picture shown behind the icons, copied to `.background/` on the volume; `nothing` for none
- `app_position`: `(x, y)` of the application icon in the window
- `applications_position`: `(x, y)` of the `Applications` link the application is dragged onto; `nothing` leaves the link out
- `icons`: `name => (x, y)` for any other item placed in the volume root
- `icon`: icon of the volume, shown for the mounted disk in Finder and on the desktop: the path of a ready-made
  `.icns` file or an [`IconSource`](@ref), written to `.VolumeIcon.icns`; `nothing` for the default disk icon.
  macOS shows it only when the volume is flagged as having a custom icon, which [`HFSPlusBackend`](@ref) does
  and [`XorrisoBackend`](@ref) cannot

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
    icon::Union{String, IconSource, Nothing}
end

# Where the background picture of a layout is on the volume, relative to its root
background_path(layout::VolumeLayout) =
    isnothing(layout.background) ? nothing : ".background/" * basename(layout.background)

function VolumeLayout(; view = ViewConfig(), background = nothing, app_position = (161, 150),
                      applications_position = (432, 150), icons = [], icon = nothing)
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
        destination = joinpath(root, background_path(layout))
        mkpath(dirname(destination))
        cp(layout.background, destination; force = true)
    end

    if !isnothing(layout.icon)
        materialize_icon(layout.icon, joinpath(root, ".VolumeIcon.icns"))
    end

    if !isnothing(layout.applications_position)
        link = joinpath(root, "Applications")
        ispath(link) || islink(link) || symlink("/Applications", link; dir_target = true)
    end

    materialize_dsstore(layout, joinpath(root, ".DS_Store"); bundle_name, volume_name)

    return
end

# ---------------------------------------------------------------------------
# Signing
# ---------------------------------------------------------------------------

"""
    sign(app_stage, signer::PfxSigner; entitlements = nothing, shallow_signing = false,
         hardened_runtime = true, timestamp = true)

Sign the application bundle (or file) `app_stage` with `rcodesign`.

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
    runtime_flag = hardened_runtime ? `--code-signature-flags runtime` : ``
    timestamp_flag = timestamp ? `` : `--timestamp-url none`

    entitlements_flag = ``
    entitlements_path = nothing

    if !isnothing(entitlements)
        entitlements_path = tempname()
        write(entitlements_path, entitlements)
        entitlements_flag = `--entitlements-xml-path $entitlements_path`
    end

    try
        run(`$(rcodesign()) sign $shallow_flag $timestamp_flag --p12-file "$(signer.path)" --p12-password "$(signer.password)" $runtime_flag $entitlements_flag "$app_stage"`)
    finally
        isnothing(entitlements_path) || rm(entitlements_path; force = true)
    end

    return
end


function clean_app_stage(app_stage)

    # Remove AppleDouble metadata files (._*) that macOS creates to preserve extended attributes
    # and executable permissions on non-HFS+ filesystems. These files are created by xorriso during
    # ISO creation but get stripped during DMG compression, causing codesign verification to fail
    # when the installed app is checked, since the code signature references files that no longer exist.
    # Example errors without this cleanup:
    #   file missing: .../SparseArrays/gen/._generator.jl
    #   file missing: .../julia/._julia-config.jl
    #   file missing: .../terminfos/._make-fancy-terminfo.sh
    # These ._* files typically appear alongside executable .jl or .sh files in the Julia stdlib.
    for (dir, _, files) in walkdir(app_stage)
        for name in files
            startswith(name, "._") && rm(joinpath(dir, name))
        end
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

function launcher_stub(arch::String)

    platform = Platform(arch, "macos")

    artifacts_toml = joinpath(dirname(dirname(pathof(AppBundlerUtils_jll))), "Artifacts.toml")
    meta = Artifacts.select_downloadable_artifacts(artifacts_toml; platform)["AppBundlerUtils"]
    hash = Base.SHA1(meta["git-tree-sha1"])

    Artifacts.artifact_exists(hash) || error(
        "AppBundlerUtils artifact for $(Base.BinaryPlatforms.triplet(platform)) is not installed. " *
        "Run `import Pkg; Pkg.build(\"DmgPack\")` to install it.")

    return joinpath(Artifacts.artifact_path(hash), "bin", "macos_launcher")
end


launcher_stub(arch::Symbol) = launcher_stub(string(arch))


end # module DmgPack
