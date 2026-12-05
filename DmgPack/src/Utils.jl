module Utils

import AppBundlerUtils_jll
using Artifacts
using Base.BinaryPlatforms: Platform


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


end
