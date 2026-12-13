# Integration tests: an application staged with its installer window and signed, packed with each
# backend, unpacks to the same volume root. On macOS, the image then passes validation, with the
# self-signed certificate taken as a Developer ID Application certificate.

import DmgPack
using DmgPack: AppLayout, VolumeLayout, stage, sign, pack, unpack, generate_signer,
               XorrisoBackend, HFSPlusBackend
using DmgPack.Validation: validate, passed
using DmgPack.HFSImg: normal_mode
using Test

function compare(root_a, root_b)
    for (dir, dirs, files) in walkdir(root_a)
        folder = relpath(dir, root_a)
        isdir(joinpath(root_b, folder)) || continue
        @testset let folder = folder
            @test readdir(dir) == readdir(joinpath(root_b, folder))
        end

        for name in [dirs; files]
            a, b = joinpath(dir, name), joinpath(root_b, folder, name)
            ispath(b) || islink(b) || continue
            @testset let path = joinpath(folder, name)
                if islink(a)
                    @test islink(b) && readlink(a) == readlink(b)
                else
                    isfile(a) && @test isfile(b) && !islink(b) && read(a) == read(b)
                    # As HFSPlusBackend normalizes them: the staged ones depend on the umask
                    @test string(normal_mode(filemode(a)), base = 8) == string(normal_mode(filemode(b)), base = 8)
                end
            end
        end
    end
end

const ICON = joinpath(pkgdir(DmgPack.IconTools), "assets/icon.png")
const BACKGROUND = joinpath(pkgdir(DmgPack), "assets/background.svg")
const VOLUME_NAME = "MyApp Installer"

const INFO_PLIST = """
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>MyApp</string>
    <key>CFBundleExecutable</key>
    <string>myapp</string>
    <key>CFBundleIdentifier</key>
    <string>org.example.myapp</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1.0.0</string>
</dict>
</plist>
"""

# Install the application's files into a staged bundle
function install_app(app_stage)
    mkpath(joinpath(app_stage, "Contents/Libraries"))
    main = joinpath(app_stage, "Contents/Libraries/main")
    write(main, "#!/bin/sh\necho \"Hello World\"\n")
    chmod(main, 0o755)

    # A read-only executable in a read-only directory, as copied from a Julia artifact: deep signing
    # writes a signature into it, which validation checks for a timestamp and the hardened runtime
    bin = joinpath(app_stage, "Contents/Libraries/bin")
    mkpath(bin)
    helper = joinpath(bin, "helper")
    cp(DmgPack.Utils.launcher_stub(:x86_64), helper)
    chmod(helper, 0o555)
    chmod(bin, 0o555)
end

root = mktempdir()
app_stage = joinpath(root, "MyApp.app")
stage(AppLayout(; info_plist = INFO_PLIST, icon = ICON, launcher = DmgPack.Utils.launcher_stub(:x86_64)), app_stage)
install_app(app_stage)

# Notarization needs a secure timestamp from Apple's time-stamp server, so validation does too;
# elsewhere, sign offline
sign(app_stage, generate_signer(); timestamp = Sys.isapple())

stage(VolumeLayout(; background = BACKGROUND, icon = ICON), root)

@testset "$(nameof(typeof(backend)))" for backend in [XorrisoBackend(; hfsplus = true), HFSPlusBackend()]

    dmg = joinpath(mktempdir(), "MyApp.dmg")
    pack(root, dmg; volume_name = VOLUME_NAME, backend)

    # Unpacking gives back the volume root that was packed
    unpacked = mktempdir()
    @test unpack(dmg, unpacked).volume_name == VOLUME_NAME
    compare(root, unpacked)

    if Sys.isapple()
        report = validate(dmg; selfsigned = true, strict = false)
        @test passed(report)
    end
end

@testset "XorrisoBackend(; hfsplus = false)" begin

    backend = XorrisoBackend(; hfsplus = false)
    dmg = joinpath(mktempdir(), "MyApp.dmg")
    pack(root, dmg; volume_name = VOLUME_NAME, backend)
    # unpack is not supported for DMG/ISO images

    if Sys.isapple()
        report = validate(dmg; selfsigned = true, strict = false)
        @test passed(report)
    end
end
