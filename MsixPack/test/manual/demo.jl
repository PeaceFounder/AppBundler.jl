# Manual integration test: installing an MSIX package with the graphical App Installer.
#
# Builds `MyApp.msix` from an `MSIXLayout`, with the icons generated from IconTools/assets/icon.png
# and the bundled resources.pri, and signs it with a throwaway self-signed certificate. On Windows it is
# then installed with assets/bootstrap.ps1 in graphical mode. The script trusts the certificate in
# LocalMachine\TrustedPeople and hands the package to App Installer.
#
# The entry point is PsfLauncher64.exe from Microsoft's Package Support Framework (PSF), downloaded
# from NuGet. On launch it reads config.json in the package root and starts the system's
# powershell.exe in the package's context, with main.ps1 from the package folder. PSF has no ARM64
# build, so on ARM64 Windows the launcher runs under x64 emulation.
#
#     julia --project=MsixPack MsixPack/test/manual/demo.jl [MyApp.msix]
#
# To install it again, or on another machine:
#
#     powershell -NoProfile -ExecutionPolicy Bypass -File MsixPack\assets\bootstrap.ps1 MyApp.msix
#
# What to look for:
# - the first time only: a UAC prompt for certutil.exe, which trusts the certificate
# - App Installer shows MyApp, version 1.0.0.<build number, printed by this script>, publisher
#   AppBundler, and the icon. A newer build installs as an update.
# - Install, with "Launch when ready" ticked, opens a console with "MyApp launched from" the
#   package folder, under C:\Program Files\WindowsApps\, and the package's full name, which stays
#   open until Enter is pressed. "Package: none" means PowerShell did not get the package identity.
# - MyApp in the Start menu with the icon
# - `MyApp` typed in a new terminal (the execution alias) opens the same console
# - when MyApp fails, PSF shows its own message box with the reason
#
# Afterwards, remove the package and the certificate (from an elevated PowerShell for the latter):
#
#     Get-AppxPackage org.appbundler.msixpack.demo | Remove-AppxPackage
#     certutil -delstore TrustedPeople <thumbprint printed by the bootstrap script>

import MsixPack
using MsixPack: MSIXLayout, IconSource, stage, pack, sign, generate_signer, subject
using MsixPack.Utils: install_launcher_stub, install

# Prints the folder MyApp runs from and the package identity it runs with, then waits for Enter
const MAIN = raw"""
try {
    $package = [Windows.ApplicationModel.Package,Windows.ApplicationModel,ContentType=WindowsRuntime]::Current.Id.FullName
} catch {
    $package = "none"
}
Write-Host "MyApp launched from $PSScriptRoot"
Write-Host "Package: $package"
Read-Host "Press Enter to close"
"""

# The App Installer window takes the icon from <Logo> without resolving it through resources.pri, so
# it names the generated file itself
manifest(publisher, version) = """
<?xml version="1.0" encoding="UTF-8"?>
<Package xmlns="http://schemas.microsoft.com/appx/manifest/foundation/windows10"
         xmlns:uap="http://schemas.microsoft.com/appx/manifest/uap/windows10"
         xmlns:uap3="http://schemas.microsoft.com/appx/manifest/uap/windows10/3"
         xmlns:desktop="http://schemas.microsoft.com/appx/manifest/desktop/windows10"
         xmlns:rescap="http://schemas.microsoft.com/appx/manifest/foundation/windows10/restrictedcapabilities">
  <Identity Name="org.appbundler.msixpack.demo" Publisher="$publisher" Version="$version" />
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
    <Application Id="MyApp" Executable="PsfLauncher64.exe" EntryPoint="Windows.FullTrustApplication">
      <uap:VisualElements DisplayName="MyApp" Description="MyApp" BackgroundColor="transparent"
                          Square150x150Logo="Assets\\Square150x150Logo.png" Square44x44Logo="Assets\\Square44x44Logo.png" />
      <Extensions>
        <!-- MyApp.exe on the PATH, for starting MyApp from a terminal -->
        <uap3:Extension Category="windows.appExecutionAlias"
                        EntryPoint="Windows.FullTrustApplication"
                        Executable="PsfLauncher64.exe">
          <uap3:AppExecutionAlias>
            <desktop:ExecutionAlias Alias="MyApp.exe" />
          </uap3:AppExecutionAlias>
        </uap3:Extension>
      </Extensions>
    </Application>
  </Applications>
  <Capabilities>
    <rescap:Capability Name="runFullTrust" />
  </Capabilities>
</Package>
"""

destination = length(ARGS) >= 1 ? abspath(ARGS[1]) : joinpath(mktempdir(), "MyApp.msix")
signer = generate_signer()

# The build number counts the builds on this machine, so that each one installs as an update of
# the one before
const BUILD_COUNTER = joinpath(tempdir(), "msixpack-demo-build-number")
build = (isfile(BUILD_COUNTER) ? parse(Int, read(BUILD_COUNTER, String)) : 0) + 1
write(BUILD_COUNTER, string(build))
version = "1.0.0.$build"

# The icon from which the Assets/ directory is generated, on a light store tile
const ICON = normpath(joinpath(@__DIR__, "..", "..", "..", "IconTools", "assets", "icon.png"))

root = mktempdir()
stage(MSIXLayout(; manifest = manifest(subject(signer), version), assets = IconSource(ICON; plate = "#f3f3f3")), root)

# The application: PsfLauncher64.exe, which starts main.ps1 with PowerShell
POWERSHELL = raw"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
install_launcher_stub(root, `$(POWERSHELL) -NoProfile -ExecutionPolicy Bypass -File %MsixPackageRoot%\\main.ps1`; id = "MyApp")
write(joinpath(root, "main.ps1"), MAIN)

rm(destination; force = true)
pack(root, destination)
sign(destination, signer)

println("\nBuilt $destination, version $version")
if Sys.iswindows()
    # With bootstrap.ps1, graphical, without -Wait: returns once App Installer is launched
    install(destination; console=false)

    # Without an output path the package is in a temporary folder, deleted when Julia exits
    if !isinteractive()
        print("Press Enter when done.")
        readline()
    end
else
    println("Install it on Windows with assets/bootstrap.ps1, as shown at the top of this file.")
end
