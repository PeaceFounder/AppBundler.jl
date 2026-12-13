# Fetch the AppImage type-2 runtimes, the static ELF executables that AppImagePack puts in front of
# the SquashFS payload of an AppImage. Each download is checked against a pinned SHA-256, with a
# warning on a mismatch, and is checked to be an ELF file carrying the AppImage magic. They are
# placed into the package's scratch space (`AppBundler.AppImagePack.build_dir()`):
#
#   appimage/runtime-<arch>  for x86_64, i686, aarch64 and armhf
#
# Runs when AppBundler is added, or with `Pkg.build("AppBundler")`. The downloads are kept in their
# own scratch space, so a rebuild downloads only what changed.

# SHA is a dependency of the build target only (see [targets] in Project.toml); the others are
# dependencies of AppBundler itself
import Downloads, SHA, TOML
using Scratch: get_scratch!

const UUID = Base.UUID(TOML.parsefile(joinpath(dirname(@__DIR__), "Project.toml"))["uuid"])

# AppImage/type2-runtime, from a dated GitHub release rather than the moving `continuous` tag, so
# that builds are reproducible. The hashes are those GitHub publishes for the release assets. To
# update, pick a newer tag and take the digests from
# https://api.github.com/repos/AppImage/type2-runtime/releases/tags/<tag>
const RUNTIME_TAG = "20251108"
const RUNTIME_SHA256 = Dict(
    "x86_64"  => "2fca8b443c92510f1483a883f60061ad09b46b978b2631c807cd873a47ec260d",
    "i686"    => "e72ea0b140a0a16e680713238a6f30aad278b62c4ca17919c554864124515498",
    "aarch64" => "00cbdfcf917cc6c0ff6d3347d59e0ca1f7f45a6df1a428a0d6d8a78664d87444",
    "armhf"   => "e9060d37577b8a29914ec12d8740add24e19ff29012fb1fa0f60daf62db0688d",
)

runtime_url(arch) = "https://github.com/AppImage/type2-runtime/releases/download/$RUNTIME_TAG/runtime-$arch"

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

# An AppImage type-2 runtime is an ELF executable with the magic `AI\x02` at offset 8
function check_runtime(path)
    header = open(io -> read(io, 11), path)
    length(header) == 11 || error("$path is truncated")
    header[1:4] == UInt8[0x7f, 0x45, 0x4c, 0x46] || error("$path is not an ELF file")
    header[9:11] == UInt8[0x41, 0x49, 0x02] || error("$path lacks the AppImage magic AI\\x02 at offset 8")
    return
end

downloads = get_scratch!(UUID, "downloads")
runtimes = Dict(arch => fetch(runtime_url(arch), "runtime-$arch-$RUNTIME_TAG", expected, downloads)
                for (arch, expected) in RUNTIME_SHA256)
foreach(check_runtime, values(runtimes))

# Copied into a fresh directory, which then replaces the build directory, so that it never holds
# a mix of versions
build = get_scratch!(UUID, "build")
staging = mktempdir(dirname(build); cleanup = false)
mkpath(joinpath(staging, "appimage"))
for (arch, path) in runtimes
    destination = joinpath(staging, "appimage", "runtime-$arch")
    cp(path, destination)
    chmod(destination, 0o755)
end
write(joinpath(staging, "VERSIONS"), "AppImage type2-runtime $RUNTIME_TAG\n")
rm(build; recursive = true, force = true)
mv(staging, build)

println("AppBundler binaries in $build:")
for (root, _, files) in walkdir(build), file in sort(files)
    println("  ", relpath(joinpath(root, file), build))
end
