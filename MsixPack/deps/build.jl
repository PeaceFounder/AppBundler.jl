# Fetch the third-party Windows binaries that MsixPack puts into packages and installers. Each
# download is checked against a pinned SHA-256, with a warning on a mismatch, and only the files
# needed are extracted, into the package's scratch space (`MsixPack.Utils.build_dir()`):
#
#   7zSD.sfx  the 7-Zip installer module for `Utils.msix2exe`, from the LZMA SDK
#   psf/      the Package Support Framework launcher and runtime for `Utils.install_launcher_stub`,
#             from NuGet
#
# Runs when MsixPack is added, or with `Pkg.build("MsixPack")`. The downloads are kept in their own
# scratch space, so a rebuild downloads only what changed.

import Downloads, SHA, TOML
using Scratch: get_scratch!
using p7zip_jll: p7zip

const UUID = Base.UUID(TOML.parsefile(joinpath(dirname(@__DIR__), "Project.toml"))["uuid"])

# LZMA SDK, from the official ip7z GitHub releases. bin/7zSD.sfx is the installer module that
# reads the ;!@Install@!UTF-8! config written by Utils.Msix2exe; bin/7zS2.sfx and bin/7zS2con.sfx
# are the "small" variants that don't. It is a 32-bit GUI executable linked against msvcrt.dll,
# which runs on x64 through WoW64 and on ARM64 under x86 emulation.
const SDK_VERSION = "26.02"
const SDK_FILE = "lzma2602.7z"
const SDK_URL = "https://github.com/ip7z/7zip/releases/download/$SDK_VERSION/$SDK_FILE"
const SDK_SHA256 = "2878c85f5f43a4a4e0952b1fd4e5fe097c1c143997a8047c7e1e788892aa9357"
const SFX_MEMBER = "bin/7zSD.sfx"

# Microsoft's Package Support Framework, from NuGet (a zip file). The launcher, and the runtime it
# injects into the processes it starts, for both 64 and 32 bit. There is no ARM64 build.
const PSF_VERSION = "1.0.240212.1"
const PSF_FILE = "microsoft.packagesupportframework.$PSF_VERSION.nupkg"
const PSF_URL = "https://www.nuget.org/api/v2/package/Microsoft.PackageSupportFramework/$PSF_VERSION"
const PSF_SHA256 = "1d8e26ce29657b042cea1c134fe0cda5f3ee4a1575c4776091aeae3f683e5fba"
const PSF_FILES = ["PsfLauncher64.exe", "PsfRuntime64.dll", "PsfRuntime32.dll", "PsfRunDll64.exe", "PsfRunDll32.exe"]

sha256(path) = bytes2hex(open(SHA.sha256, path))

# The file at `url`, downloaded into `downloads` as `name` unless a copy with the expected hash
# is already there. A download with another hash is used, with a warning.
function fetch(url, name, expected, downloads)
    path = joinpath(downloads, name)

    if isfile(path) && sha256(path) != expected
        rm(path)
    end

    if !isfile(path)
        println("Downloading $url")
        Downloads.download(url, path)
    end

    actual = sha256(path)
    if actual != expected
        @warn """
              SHA-256 mismatch for $url; using it anyway
                expected: $expected
                actual:   $actual
              If the version was bumped, update the hash in $(@__FILE__)."""
    end

    return path
end

# Extract `members` of `archive` into `destination`, without their directories
function extract(archive, members, destination)
    mkpath(destination)
    run(pipeline(`$(p7zip()) e -y -o$destination $archive $members`; stdout = devnull))
    for member in members
        # A member that isn't there is no error for 7-Zip
        isfile(joinpath(destination, basename(member))) || error("$member not found in $archive")
    end
    return
end

downloads = get_scratch!(UUID, "downloads")
sdk = fetch(SDK_URL, SDK_FILE, SDK_SHA256, downloads)
psf = fetch(PSF_URL, PSF_FILE, PSF_SHA256, downloads)

# Extracted into a fresh directory, which then replaces the build directory, so that it never
# holds a mix of versions
build = get_scratch!(UUID, "build")
staging = mktempdir(dirname(build); cleanup = false)
extract(sdk, [SFX_MEMBER], staging)
extract(psf, ["bin/" * file for file in PSF_FILES], joinpath(staging, "psf"))
write(joinpath(staging, "VERSIONS"), "LZMA SDK $SDK_VERSION\nPackage Support Framework $PSF_VERSION\n")
rm(build; recursive = true, force = true)
mv(staging, build)

println("MsixPack binaries in $build:")
for (root, _, files) in walkdir(build), file in files
    println("  ", relpath(joinpath(root, file), build))
end
