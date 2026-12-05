using Xorriso_jll: xorriso
using libdmg_hfsplus_jll: dmg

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
