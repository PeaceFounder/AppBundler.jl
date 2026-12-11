# Install a signed package and remove it again, the way Windows checks it: the signing
# certificate is trusted in LocalMachine\TrustedPeople for the duration, unless it already is.
# Prints the installed package's name, publisher and version, separated by tabs. Needs an
# administrator, for the certificate store.
#
#     powershell -NoProfile -ExecutionPolicy Bypass -File validate.ps1 MyApp.msix

param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$Msix
)

$ErrorActionPreference = "Stop"
$Msix = (Resolve-Path -LiteralPath $Msix).Path

# The package name, from the manifest. An MSIX is a zip file.
Add-Type -AssemblyName System.IO.Compression.FileSystem
$zip = [System.IO.Compression.ZipFile]::OpenRead($Msix)
try {
    $entry = $zip.GetEntry("AppxManifest.xml")
    if ($null -eq $entry) { throw "AppxManifest.xml not found in $Msix" }
    $reader = New-Object System.IO.StreamReader($entry.Open())
    try { [xml]$manifest = $reader.ReadToEnd() } finally { $reader.Dispose() }
} finally {
    $zip.Dispose()
}
$name = $manifest.Package.Identity.Name

# Removing the package afterwards would remove an installation that was there before
if (Get-AppxPackage -Name $name) { throw "$name is already installed; remove it first" }

$certificate = (Get-AuthenticodeSignature -FilePath $Msix).SignerCertificate
if ($null -eq $certificate) { throw "$Msix is not signed" }

$store = New-Object System.Security.Cryptography.X509Certificates.X509Store("TrustedPeople", "LocalMachine")
$store.Open("ReadWrite")
$trusted = $store.Certificates.Find("FindByThumbprint", $certificate.Thumbprint, $false).Count -gt 0
if (-not $trusted) { $store.Add($certificate) }

try {
    Add-AppxPackage -Path $Msix
    $package = Get-AppxPackage -Name $name
    if ($null -eq $package) { throw "$name is not installed after Add-AppxPackage" }
    Write-Output "$($package.Name)`t$($package.Publisher)`t$($package.Version)"
} finally {
    Get-AppxPackage -Name $name | Remove-AppxPackage
    if (-not $trusted) { $store.Remove($certificate) }
    $store.Close()
}
