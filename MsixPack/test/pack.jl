# Integration test, in the manner of DmgPack/test/pack.jl: an application is staged as in
# test/manual/demo.jl, its paths are checked for Windows, the launcher's PE subsystem is switched
# and restored, and it is packed and signed with a
# self-signed certificate. Unpacking gives back the stage, and the signature is verified with
# osslsigncode. On Windows, the package is also installed and removed. Last, the package is wrapped
# into a self-extracting installer. Needs the binaries from deps/build.jl: run Pkg.build("MsixPack")
# first.

import MsixPack
using MsixPack: MSIXLayout, stage, pack, sign, unpack, generate_signer, subject
using MsixPack.Utils: install_launcher_stub, ensure_windows_compatability, validate, msix2exe, POWERSHELL
using MsixPack.Utils.WinSubsystem: read_current_subsystem, change_subsystem_inplace, SUBSYSTEM_CONSOLE, SUBSYSTEM_WINDOWS_GUI
using Test

const IDENTITY = "org.example.myapp"

manifest(publisher) = """
<?xml version="1.0" encoding="UTF-8"?>
<Package xmlns="http://schemas.microsoft.com/appx/manifest/foundation/windows10"
         xmlns:uap="http://schemas.microsoft.com/appx/manifest/uap/windows10"
         xmlns:rescap="http://schemas.microsoft.com/appx/manifest/foundation/windows10/restrictedcapabilities">
  <Identity Name="$IDENTITY" Publisher="$publisher" Version="1.0.0.0" />
  <Properties>
    <DisplayName>MyApp</DisplayName>
    <PublisherDisplayName>AppBundler</PublisherDisplayName>
    <Logo>Assets\\StoreLogo.png</Logo>
  </Properties>
  <Dependencies>
    <TargetDeviceFamily Name="Windows.Desktop" MinVersion="10.0.17763.0" MaxVersionTested="10.0.22621.0" />
  </Dependencies>
  <Resources>
    <Resource Language="en-us" />
  </Resources>
  <Applications>
    <Application Id="MyApp" Executable="PsfLauncher64.exe" EntryPoint="Windows.FullTrustApplication">
      <uap:VisualElements DisplayName="MyApp" Description="MyApp" BackgroundColor="transparent"
                          Square150x150Logo="Assets\\Square150x150Logo.png" Square44x44Logo="Assets\\Square44x44Logo.png" />
    </Application>
  </Applications>
  <Capabilities>
    <rescap:Capability Name="runFullTrust" />
  </Capabilities>
</Package>
"""

const MAIN = raw"""
Write-Host "Hello World"
"""

# Stage a package as test/manual/demo.jl does: the layout, then the application, which is
# PsfLauncher64.exe starting main.ps1 with PowerShell. Nothing here runs it.
function stage_app(publisher)
    root = mktempdir()
    stage(MSIXLayout(; manifest = manifest(publisher)), root)
    install_launcher_stub(root, `$(POWERSHELL) -NoProfile -ExecutionPolicy Bypass -File %MsixPackageRoot%\\main.ps1`; id = "MyApp")
    write(joinpath(root, "main.ps1"), MAIN)
    return root
end

# Every staged file is in the unpacked package, with the same contents
function compare(root, unpacked)
    for (dir, _, files) in walkdir(root), name in files
        path = relpath(joinpath(dir, name), root)
        @testset let path = path
            @test read(joinpath(unpacked, path)) == read(joinpath(root, path))
        end
    end
end

# The signer's certificate, as PEM
function certificate(signer)
    pem = tempname() * ".pem"
    run(pipeline(`$(MsixPack.openssl()) pkcs12 -in $(signer.path) -nokeys -clcerts -passin pass:$(signer.password) -out $pem`;
                 stdout = devnull, stderr = devnull))
    return pem
end

verifies(msix, pem) = success(pipeline(`$(MsixPack.osslsigncode()) verify -in $msix -CAfile $pem`;
                                       stdout = devnull, stderr = devnull))

publisher_of(manifest_path) = match(r"<Identity[^>]*\sPublisher=\"([^\"]*)\"", read(manifest_path, String))[1]

signer = generate_signer()
root = stage_app(subject(signer))

@testset "Windows-compatible paths" begin
    @test isnothing(ensure_windows_compatability(root))

    if Sys.isunix()   # such a file can't be created on Windows
        bad = mktempdir()
        write(joinpath(bad, "CON.txt"), "")
        @test_throws ErrorException ensure_windows_compatability(bad)
    end
end

@testset "Launcher subsystem" begin
    # Switch PsfLauncher64.exe between the console and GUI subsystems, as AppBundler does for
    # julia.exe, and back. Only the two bytes of the Subsystem field change. Restored afterwards:
    # the launcher carries Microsoft's signature, which the change invalidates.
    launcher = joinpath(root, "PsfLauncher64.exe")
    original = read(launcher)
    subsystem, offset = read_current_subsystem(launcher)
    @test subsystem in (SUBSYSTEM_CONSOLE, SUBSYSTEM_WINDOWS_GUI)

    other = subsystem == SUBSYSTEM_CONSOLE ? SUBSYSTEM_WINDOWS_GUI : SUBSYSTEM_CONSOLE
    change_subsystem_inplace(launcher; subsystem_flag = other)
    @test read_current_subsystem(launcher) == (other, offset)

    changed = read(launcher)
    @test length(changed) == length(original)
    @test findall(changed .!= original) ⊆ offset+1:offset+2

    change_subsystem_inplace(launcher; subsystem_flag = subsystem)
    @test read(launcher) == original
end

@testset "Assets from a directory or an icon" begin
    # The Assets/ generated from the default icon, staged again as a prepared directory
    prepared = joinpath(root, "Assets")
    other = mktempdir()
    stage(MSIXLayout(; manifest = manifest(subject(signer)), assets = prepared), other)
    @test readdir(joinpath(other, "Assets")) == readdir(prepared)
    @test all(read(joinpath(other, "Assets", f)) == read(joinpath(prepared, f)) for f in readdir(prepared))

    # The plate is the background of the store logo only
    purple = mktempdir()
    stage(MSIXLayout(; manifest = manifest(subject(signer)), store_icon_plate = "#800080"), purple)
    @test read(joinpath(purple, "Assets", "StoreLogo.scale-100.png")) != read(joinpath(prepared, "StoreLogo.scale-100.png"))
    @test read(joinpath(purple, "Assets", "Square44x44Logo.scale-100.png")) == read(joinpath(prepared, "Square44x44Logo.scale-100.png"))

    @test_throws ArgumentError stage(MSIXLayout(; manifest = "", assets = joinpath(root, "AppxManifest.xml")), mktempdir())
    @test_throws ArgumentError stage(MSIXLayout(; manifest = "", assets = joinpath(root, "missing.png")), mktempdir())
end

msix = joinpath(mktempdir(), "MyApp.msix")
pack(root, msix)
sign(msix, signer)

@testset "Unpacking gives back the stage" begin
    unpacked = mktempdir()
    unpack(msix, unpacked)
    compare(root, unpacked)
    @test isfile(joinpath(unpacked, "AppxSignature.p7x"))
end

@testset "Signature" begin
    @test verifies(msix, certificate(signer))
    @test !verifies(msix, certificate(generate_signer(; publisher = "O=Elsewhere, C=XX, CN=Someone Else")))
end

@testset "Publisher set when packing" begin
    # Windows installs a package only when its publisher is the subject of the certificate
    other = stage_app("CN=Placeholder")
    other_msix = joinpath(mktempdir(), "MyApp.msix")
    pack(other, other_msix; publisher = subject(signer))
    sign(other_msix, signer)

    unpacked = mktempdir()
    unpack(other_msix, unpacked)
    @test publisher_of(joinpath(unpacked, "AppxManifest.xml")) == subject(signer)
end

if Sys.iswindows()
    # Windows is the validator, as Apple's tools are for DmgPack: the package is installed and
    # removed, with its certificate trusted for the duration. Needs an administrator, as GitHub's
    # Windows runners are.
    @testset "Installing on Windows" begin
        installed = validate(msix)
        @test installed.name == IDENTITY
        @test installed.publisher == subject(signer)
    end
end

@testset "Self-extracting installer" begin
    exe = joinpath(mktempdir(), "MyAppSetup.exe")
    msix2exe(msix, exe)

    @test read(exe, 2) == b"MZ"
    listing = MsixPack.Utils.Msix2exe.sevenzip_out(`l $exe`)
    @test occursin("MyApp.msix", listing)
    @test occursin("bootstrap.ps1", listing)

    # The package comes out as it went in
    extracted = mktempdir()
    MsixPack.Utils.Msix2exe.sevenzip(`e -y -o$extracted $exe MyApp.msix`)
    @test read(joinpath(extracted, "MyApp.msix")) == read(msix)

    @test_throws ErrorException msix2exe(msix, exe)
    @test isnothing(msix2exe(msix, exe; windowed = true, force = true))
end
