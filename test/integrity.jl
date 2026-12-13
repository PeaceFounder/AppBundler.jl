using AppBundler
using Test

const EXAMPLE_DIR = joinpath(pkgdir(AppBundler), "examples", "GLApp")

function fresh_project()
    project = joinpath(mktempdir(), "GLApp")
    cp(EXAMPLE_DIR, project)
    rm(joinpath(project, "meta"); recursive = true, force = true)
    return project
end

app_dir = fresh_project()
build_dir = mktempdir()
target_name = "glapp"
target_bundle = Sys.islinux() ? "snap" : Sys.isapple() ? "dmg" : Sys.iswindows() ? "msix" : error("Bundling for current platform is unsupported")

include("utils.jl")

# Signing is deep, which notarization requires and the validation below checks, whatever the
# dmg.shallow_signing default
args = ["build", app_dir, "--build-dir=$build_dir", "--target-name=glapp", "--target-bundle=$target_bundle", "-Djuliaimg.precompile=false", "-Dwindowed=true", "-Dmsix.bootstrapper=true", "-Ddmg.shallow_signing=false"]

AppBundler.main(["inline", app_dir, "LocalPreferences.toml", "-Djuliaimg.precompile=false"])


AppBundler.main(["inline", app_dir, ".github/workflows/Release.yml"])

if target_bundle == "snap"
    AppBundler.main(["inline", app_dir, "meta/snap/icon.png"])
elseif target_bundle == "dmg"
    AppBundler.main(["inline", app_dir, "meta/dmg/icon.icns"])
    signer = AppBundler.main_inline(app_dir, "meta/dmg/certificate.pfx", String[])
    push!(args, "--password", signer.password) 
elseif target_bundle == "msix"
    AppBundler.main(["inline", app_dir, "meta/msix/Assets"])
    signer = AppBundler.main_inline(app_dir, "meta/msix/certificate.pfx", String[])
    push!(args, "--password", signer.password) 
end

AppBundler.main(args)

if Sys.isapple()

    dmg_path = joinpath(build_dir, target_name * ".dmg")

    # The image's checksums, the deep strict code signature of the application with a secure timestamp
    # and the hardened runtime on every executable, and the Finder layout. The self-signed certificate
    # is taken as a Developer ID one, and AppBundler's default entitlements (recipes/dmg/Entitlements.plist)
    # let a debugger attach, which is a warning here
    @info "Validating the DMG bundle"
    report = AppBundler.DmgPack.validate(dmg_path; selfsigned = true, get_task_allow = true, strict = false)
    @test AppBundler.DmgPack.Validation.passed(report)
end

# # JuliaC example
# app_dir = joinpath(dirname(@__DIR__), "examples/CmdApp")
# AppBundler.main(["build", app_dir, "--selfsign"])

# if Sys.islinux()
#     app_dir = joinpath(dirname(@__DIR__), "examples/CmdApp")
#     AppBundler.main(["build", app_dir, "--selfsign", "--target-bundle=appimage"])
# end
