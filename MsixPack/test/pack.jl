# Integration test, in the manner of DmgPack/test/pack.jl: an application is staged, packed and
# signed with a self-signed certificate. Unpacking gives back the stage, and the signature is
# verified with osslsigncode. On Windows, the package is also installed and removed.

import MsixPack
using MsixPack: MSIXLayout, stage, pack, sign, unpack, generate_signer, subject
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
    <Application Id="MyApp" Executable="MyApp.exe" EntryPoint="Windows.FullTrustApplication">
      <uap:VisualElements DisplayName="MyApp" Description="MyApp" BackgroundColor="transparent"
                          Square150x150Logo="Assets\\Square150x150Logo.png" Square44x44Logo="Assets\\Square44x44Logo.png" />
    </Application>
  </Applications>
  <Capabilities>
    <rescap:Capability Name="runFullTrust" />
  </Capabilities>
</Package>
"""

# Stage a package: the layout, then the application. MyApp.exe is not a working program; nothing
# here runs it.
function stage_app(publisher)
    root = mktempdir()
    stage(MSIXLayout(; manifest = manifest(publisher)), root)
    write(joinpath(root, "MyApp.exe"), UInt8[b"MZ"; rand(UInt8, 100_000)])
    mkpath(joinpath(root, "lib"))
    write(joinpath(root, "lib", "main.jl"), "println(\"Hello World\")\n")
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
    # Windows is the validator, as Apple's tools are for DmgPack: the certificate is trusted for the
    # duration of the test, and the package is installed and removed. Needs an administrator, as
    # GitHub's Windows runners are.
    powershell(script) = strip(read(`powershell -NoProfile -NonInteractive -Command $script`, String))

    @testset "Installing on Windows" begin
        cer = tempname() * ".cer"
        run(`$(MsixPack.openssl()) x509 -in $(certificate(signer)) -outform DER -out $cer`)
        thumbprint = powershell("(Import-Certificate -FilePath '$cer' -CertStoreLocation Cert:\\LocalMachine\\TrustedPeople).Thumbprint")
        try
            powershell("Add-AppxPackage -Path '$msix'")
            @test powershell("(Get-AppxPackage -Name '$IDENTITY').Publisher") == subject(signer)
        finally
            powershell("Get-AppxPackage -Name '$IDENTITY' | Remove-AppxPackage")
            powershell("Remove-Item -Path 'Cert:\\LocalMachine\\TrustedPeople\\$thumbprint'")
        end
    end
end
