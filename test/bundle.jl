using Test

import AppBundler: stage, bundle, MSIX, DMG, Snap, AppImage, MsixPack, AppInfo
import AppBundler
import DmgPack

using osslsigncode_jll
using OpenSSL_CLI_jll: openssl

using SHA

include("utils.jl")

if isdir(joinpath(pkgdir(AppBundler), ".git")) && Sys.isunix()
    @test AppBundler.commit_count(pkgdir(AppBundler)) > 0
end

const APP_DIR = joinpath(@__DIR__, "../examples/GtkApp")

# ------------------------ MSIX -------------------

function verify_msix_signature(msix_file)
    # First try standard verification (likely to fail with self-signed certs)
        
    # Create temporary files
    sig_file = tempname() * ".sig"
    cert_file = tempname() * ".pem"
    
    # Extract the signature
    @info "Extracting signature..."
    run(`$(osslsigncode()) extract-signature -in $msix_file -out $sig_file`)
    
    # Extract the certificate from the signature
    @info "Extracting certificate from signature..."
    run(`$(openssl()) pkcs7 -inform DER -in $sig_file -print_certs -out $cert_file`)
    
    # Verify the MSIX using the extracted certificate as the trusted CA
    @info "Verifying with extracted certificate..."
    run(`$(osslsigncode()) verify -in $msix_file -CAfile $cert_file`)
    
    @info "Verification successful with extracted certificate"
    return
end

# ------------------------ DMG -------------------

# The launcher is compiled for the build machine; hash its code instead of its bytes
normalize_app!(stage_dir) = replace_binary_with_hash(joinpath(stage_dir, "GtkApp.app/Contents/MacOS/gtkapp"))

predicate = "juliaimg"

@time @testset "MSIX bundling tests" begin

    #msix = MSIX(APP_DIR; selfsign=true, predicate, windowed = true)

    #msix = MSIX(project = APP_DIR, windowed = true)
    msix = MSIX(APP_DIR; windowed = true)
    signer = MsixPack.generate_signer(; msix.publisher)

    @test hash_stage() do dest
        stage(msix, dest)
    end == "bc797abd16f8f67c8f149577f5a5bbf11e3ea5522046f1b6517572c72d0e0d17"

    @test hash_stage() do stage_dir

        dest = joinpath(mktempdir(), "gtkapp.msix")
        bundle(msix, dest; signer) do app_stage
            @info "The MSIX app stage is $app_stage"
            touch(joinpath(app_stage, "MRF_signal_Δθ_23_NTRs_500.mrd"))   # left out: msix.skip_unicode_paths
            write(joinpath(app_stage, "installed.xml"), "<installed/>")
        end

        verify_msix_signature(dest)

        #MSIXPack.repack(dest, tempname()) # useful for debugging MSIX configuration issues
        MsixPack.unpack(dest, stage_dir)

        # What the setup step installs ends up in the package. The marker has an extension the
        # package already has, so [Content_Types].xml is unchanged, and is removed before hashing
        @test read(joinpath(stage_dir, "installed.xml"), String) == "<installed/>"
        rm(joinpath(stage_dir, "installed.xml"))
        @test !ispath(joinpath(stage_dir, "MRF_signal_Δθ_23_NTRs_500.mrd"))


        rm(joinpath(stage_dir, "AppxSignature.p7x")) # Signatures are always nondeterministic

        # @test hash_file(joinpath(stage_dir, "AppxBlockMap.xml")) == "70ff6695ec913326f645c1cd30e48f75f57545ee4ae546db5843bf0779e6ee7e"
        rm(joinpath(stage_dir, "AppxBlockMap.xml")) # AppxBlockMap.xml has a slight nondeterminism

        #AppBundler.MsixPack.msix2exe(dest, tempname())

        #msix2exe = AppBundler.MSIX2EXE(joinpath(@__DIR__, "../examples/GtkApp"))
        #AppBundler.repack(dest, msix2exe, join((dest, ".exe")))

    end == "bc797abd16f8f67c8f149577f5a5bbf11e3ea5522046f1b6517572c72d0e0d17"
end

if Sys.isunix()

    # ------------------- DMG -------------

    @time @testset "DMG bundling tests" begin

        # One backend, the default; DmgPack's own tests cover packing with each. Signing is deep,
        # which notarization requires, whatever the dmg.shallow_signing preference
        dmg = DMG(APP_DIR; backend = DmgPack.HFSPlusBackend(), shallow_signing = false,
                           arch = :x86_64, windowed = false)
        signer = DmgPack.generate_signer()

        # The staged volume root: the application bundle and the Finder layout around it
        DMG_STAGE_HASH = "f74f9b17cda490ced1e9f57ae894101a9e266b81ef804268fae74a27db8c8f88"
        @test hash_stage() do dest
            stage(dmg, joinpath(dest, "GtkApp.app"))
            AppBundler.stage_volume(dmg, dest)

            normalize_app!(dest)
            rm(joinpath(dest, "Applications"))
        end == DMG_STAGE_HASH

        dmg_path = joinpath(mktempdir(), "gtkapp.dmg")
        bundle(dmg, dmg_path; signer, verbose = true) do app_stage
            @info "The DMG app stage is $app_stage"
        end

        @test isfile(dmg_path)
        # On macOS the image must be fit for notarization, with the self-signed certificate taken as
        # a Developer ID one, except that AppBundler's default entitlements (recipes/dmg/Entitlements.plist)
        # let a debugger attach, which the notary service refuses
        if Sys.isapple()
            report = DmgPack.validate(dmg_path; selfsigned = true, get_task_allow = true, strict = false)
            @test DmgPack.Validation.passed(report)
        end
    end

    # -------------------- SNAP -----------------

    @time @testset "Snap bundling tests" begin

        snap = Snap(APP_DIR; predicate, configure_hook = nothing, windowed = true)

        # snap.yaml declares the configure hook only when there is one: snapd fails to install a
        # snap whose declared hook is missing
        staged_yaml(snap) = mktempdir() do dir
            stage(snap, dir)
            read(joinpath(dir, "meta/snap.yaml"), String)
        end
        @test !occursin("hooks:", staged_yaml(snap))
        hook = joinpath(mktempdir(), "configure.sh")
        write(hook, "#!/bin/sh\n")
        @test occursin("hooks:", staged_yaml(Snap(APP_DIR; predicate, configure_hook = hook, windowed = true)))

        @test hash_stage() do dest
            stage(snap, dest)
        end == "e2e0ed64935e02801fda9ef76671f4eeb2d3452409c8041cdfff185792db578d"

        @test hash_stage() do stage_dir

            dest = joinpath(mktempdir(), "gtkapp.snap")
            bundle(snap, dest) do app_stage
                @info "The Snap app stage is $app_stage"
            end
            
            AppBundler.SnapPack.unpack(dest, stage_dir)    

        end == "e2e0ed64935e02801fda9ef76671f4eeb2d3452409c8041cdfff185792db578d"
    end

    # -------------------- AppImage -----------------

    # The runtimes deps/build.jl fetches: an ELF executable with the AppImage magic for each architecture
    @testset "AppImage runtime $arch" for arch in AppBundler.AppImagePack.RUNTIME_ARCHS
        header = open(io -> read(io, 11), AppBundler.AppImagePack.get_runtime(arch))
        @test header[1:4] == b"\x7fELF"
        @test header[9:11] == b"AI\x02"
    end

    appimage = AppImage(APP_DIR; windowed = false, arch = Sys.ARCH)

    @test hash_stage() do stage_dir

        dest = joinpath(mktempdir(), "gtkapp.appimage")

        bundle(appimage, dest) do app_stage
            @info "The AppImage app stage is $app_stage"
        end

        # The image starts with the runtime for the application's architecture
        runtime = read(AppBundler.AppImagePack.get_runtime(appimage.appinfo.arch))
        @test read(dest, length(runtime)) == runtime

        AppBundler.AppImagePack.unpack(dest, stage_dir)    

    end == "65fa67c7cbb11b0087fe759b87c90023a70261f20ea3db6c86b50828d4252a55"

end
