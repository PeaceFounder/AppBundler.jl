using Base.BinaryPlatforms: arch
using Pkg.BinaryPlatforms: Linux, Windows, MacOS
using .JuliaImg: JuliaImgBundle
using .JuliaC: JuliaCBundle 
import AppEnv
import MsixPack.Utils: WinSubsystem


"""
    bundle(product, packaging, destination; force = false, signer = nothing, verbose = false,
           parameters = parameters(packaging))

Bundle a Julia application `product` into a platform-specific package at `destination`
by calling [`bundle(setup, config, destination)`](@ref) with `product` staged as the
setup step.

# Arguments
- `product`: The application artifact to bundle. Either a `JuliaImgBundle` or a `JuliaCBundle` 
- `packaging`: The target package format. One of:
  - `DMG` — macOS disk image (`.dmg`). Must be built on macOS.
  - `Snap` — Linux Snap package. Must be built on Linux.
  - `MSIX` — Windows app package (`.msix`). Must be built on Windows.
  - `AppImage` — Linux AppImage. Must be built on Linux.
- `destination`: Output path for the produced package file.

# Keyword Arguments
- `force = false`: Overwrite an existing package at `destination` if `true`.
- `signer = nothing`: Code-signing identity, a `DmgPack.PfxSigner` or `MsixPack.PfxSigner`.
  Applicable to `DMG` and `MSIX` targets only; the package is left unsigned when `nothing`.
- `verbose = false`: Verbose output while packing.
- `parameters = parameters(packaging)`: Mustache template parameters.

A warning is emitted when the host OS does not match the target platform, as
cross-platform packaging is not supported.

See also [`stage`](@ref), [`bundle(setup, config, destination)`](@ref).
"""
function bundle(product::JuliaImgBundle, dmg::DMG, destination::String; force = false, signer = nothing, verbose = false, parameters = parameters(dmg))

    bundle(dmg, destination; force, signer, parameters) do app_stage

        app_name = dmg.appinfo.app_exe
        bundle_identifier = dmg.appinfo.bundle_identifier

        stage(product, joinpath(app_stage, "Contents/Libraries"); platform = MacOS(dmg.appinfo.arch), runtime_mode = "SANDBOX", app_name, bundle_identifier)

        install(product.startup_file, joinpath(app_stage, "Contents/Libraries/etc/julia/startup.jl"); parameters, force = true)

    end

    return
end

function bundle(product::JuliaImgBundle, snap::Snap, destination::String; force = false, verbose = false, parameters = parameters(snap))

    configure_compiled_modules = JuliaImg.get_project_deps(product.source)
    parameters["PROJECT_DEPS"] = join(configure_compiled_modules, ",")

    bundle(snap, destination; force, parameters) do app_stage

        app_name = snap.appinfo.app_exe
        bundle_identifier = snap.appinfo.bundle_identifier
        
        stage(product, app_stage; platform = Linux(snap.appinfo.arch), runtime_mode = "SANDBOX", app_name, bundle_identifier)
        
        install(product.startup_file, joinpath(app_stage, "etc/julia/startup.jl"); parameters, force = true)

    end

    return
end

function normalize_executable(path::String)

    tempfile = joinpath(mktempdir(), basename(path))
    mv(path, tempfile)
    cp(tempfile, path)

    return
end

function bundle(product::JuliaImgBundle, msix::MSIX, destination::String; signer = nothing, force = false, verbose = false, parameters = parameters(msix))

    bundle(msix, destination; signer, force, parameters) do app_stage
        
        app_name = msix.appinfo.app_exe
        bundle_identifier = msix.appinfo.bundle_identifier

        stage(product, app_stage; platform = Windows(msix.appinfo.arch), runtime_mode = "SANDBOX", app_name, bundle_identifier)
        mv("$app_stage/libexec/julia/lld.exe", "$app_stage/bin/lld.exe") # julia.exe can't find shared libraries in UWP

        # Executables extracted from tar archives carry Unix-style metadata that causes 
        # Windows AppX validation to fail with "The parameter is incorrect" when launched 
        # from the Start Menu.
        Sys.iswindows() && normalize_executable("$app_stage/bin/julia.exe")
        
        touch("$app_stage/bin/julia.exe") # updating timestamp to avoid Invalid Parameter error

        install(product.startup_file, joinpath(app_stage, "etc/julia/startup.jl"); parameters, force = true)

        if msix.appinfo.windowed
            WinSubsystem.change_subsystem_inplace("$app_stage/bin/julia.exe"; subsystem_flag = WinSubsystem.SUBSYSTEM_WINDOWS_GUI)
            WinSubsystem.change_subsystem_inplace("$app_stage/bin/lld.exe"; subsystem_flag = WinSubsystem.SUBSYSTEM_WINDOWS_GUI)
        end
    end

    return
end

function bundle(product::JuliaCBundle, dmg::DMG, destination::String; force = false, signer = nothing, verbose = false, parameters = parameters(dmg))

    if !Sys.isapple()
        @warn "The build for the DMG will not work as it is not built on macos"
    end

    if dmg.sandboxed_runtime && !dmg.appinfo.windowed
        @warn "In hardened runtime mode it is a known bug that GUI terminal won't launch"
    end

    bundle(dmg, destination; force, signer, parameters) do app_stage
        app_name = dmg.appinfo.app_exe
        bundle_identifier = dmg.appinfo.bundle_identifier
        stage(product, joinpath(app_stage, "Contents/Libraries"); runtime_mode = "SANDBOX", app_name, bundle_identifier)
    end

    return
end

function bundle(product::JuliaCBundle, snap::Snap, destination::String; force = false, verbose = false, parameters = parameters(snap))

    if !Sys.islinux()
        @warn "The build for the snap will not work as it is not built on linux"
    end

    bundle(snap, destination; force, parameters) do app_stage
        app_name = snap.appinfo.app_exe
        bundle_identifier = snap.appinfo.bundle_identifier
        stage(product, app_stage; runtime_mode = "SANDBOX", app_name, bundle_identifier)
    end

    return
end

function bundle(product::JuliaCBundle, msix::MSIX, destination::String; signer = nothing, force = false, verbose = false, parameters = parameters(msix))

    if !Sys.iswindows()
        @warn "The build for MSIX will not work as it is not built on Windows"
    end
    # I need to pass down the arguments here somehow for the template
    bundle(msix, destination; signer, force, parameters) do app_stage

        app_name = msix.appinfo.app_exe
        bundle_identifier = msix.appinfo.bundle_identifier
        stage(product, app_stage; runtime_mode = "SANDBOX", app_name, bundle_identifier)        

        if msix.appinfo.windowed
            WinSubsystem.change_subsystem_inplace(joinpath(app_stage, "bin", "$app_name.exe"); subsystem_flag = WinSubsystem.SUBSYSTEM_WINDOWS_GUI)
        end
    end

    return
end

"""
    bundle(product::JuliaImgBundle, appimage::AppImage, destination::String; force = false,
           parameters = parameters(appimage))

Stage a Julia application into a mountable AppImage.

The distribution is placed at the AppDir root — `bin/`, `lib/`, `share/`, `etc/` — exactly as the
Snap target stages it, and `AppRun` runs the `appimage.command` from the mount point. Because the
mounted filesystem is read-only and vanishes when the application exits, the application is staged
with AppEnv's `SANDBOX` runtime mode, which keeps the writable depot in a per-user directory.
"""
function bundle(product::JuliaImgBundle, appimage::AppImage, destination::String; force = false, verbose = false, parameters = parameters(appimage))

    if !Sys.islinux()
        @warn "AppImages only run on Linux and the payload is staged for the host platform"
    end

    bundle(appimage, destination; force, parameters) do appdir

        app_name = appimage.appinfo.app_exe
        bundle_identifier = appimage.appinfo.bundle_identifier

        stage(product, appdir; platform = Linux(appimage.appinfo.arch), runtime_mode = "SANDBOX", app_name, bundle_identifier)

        install(product.startup_file, joinpath(appdir, "etc/julia/startup.jl");
                parameters, force = true)
    end

    return
end

"""
    bundle(product::JuliaCBundle, appimage::AppImage, destination::String; force = false,
           parameters = parameters(appimage))

Package a juliac-compiled executable as a mountable AppImage.
"""
function bundle(product::JuliaCBundle, appimage::AppImage, destination::String; force = false, verbose = false, parameters = parameters(appimage))

    if !Sys.islinux()
        @warn "AppImages only run on Linux and juliac compiles with the host toolchain"
    end

    bundle(appimage, destination; force, parameters) do appdir
        app_name = appimage.appinfo.app_exe
        bundle_identifier = appimage.appinfo.bundle_identifier
        stage(product, appdir; runtime_mode = "SANDBOX", app_name, bundle_identifier)
    end

    return
end
