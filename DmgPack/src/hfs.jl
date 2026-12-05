using Dates
using .HFSImg: build_hfs
using libdmg_hfsplus_jll: dmg, hfsplus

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
