# The example of README.md, its first Julia code block, runs as written: in a temporary folder that
# holds the files it names, with `manifest` defined. The manifest's publisher is the subject of the
# certificate that `generate_signer()` makes by default, as Windows requires.

import MsixPack
using MsixPack: subject, unpack
using Test

const README = joinpath(pkgdir(MsixPack), "README.md")

const PUBLISHER = MsixPack.normalize_publisher("O=AppBundler, C=XX, CN=AppBundler")

const MANIFEST = """
<?xml version="1.0" encoding="UTF-8"?>
<Package xmlns="http://schemas.microsoft.com/appx/manifest/foundation/windows10"
         xmlns:uap="http://schemas.microsoft.com/appx/manifest/uap/windows10"
         xmlns:rescap="http://schemas.microsoft.com/appx/manifest/foundation/windows10/restrictedcapabilities">
  <Identity Name="org.example.myapp" Publisher="$PUBLISHER" Version="1.0.0.0" />
  <Properties>
    <DisplayName>MyApp</DisplayName>
    <PublisherDisplayName>AppBundler</PublisherDisplayName>
    <Logo>Assets\\StoreLogo.scale-100.png</Logo>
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

example = match(r"```julia\n(.*?)```"s, read(README, String))[1]

dir = mktempdir()
cp(joinpath(pkgdir(MsixPack.IconTools), "assets/icon.svg"), joinpath(dir, "icon.svg"))

sandbox = Module(:ReadmeExample)
@eval sandbox const manifest = $MANIFEST
cd(dir) do
    include_string(sandbox, example, README)
end

msix = joinpath(dir, "MyApp.msix")
@test isfile(msix)

unpacked = mktempdir()
unpack(msix, unpacked)
@test isfile(joinpath(unpacked, "AppxSignature.p7x"))
@test isfile(joinpath(unpacked, "Assets", "StoreLogo.scale-100.png"))      # generated from icon.svg
@test read(joinpath(unpacked, "AppxManifest.xml"), String) == MANIFEST
@test subject(sandbox.signer) == PUBLISHER
