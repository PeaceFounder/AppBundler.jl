# Install a signed package and remove it again, the way Windows checks it: the signing
# certificate is trusted in LocalMachine\TrustedPeople for the duration, unless it already is.
# Prints the installed package's name, publisher and version, separated by tabs.
#
# Changing LocalMachine\TrustedPeople needs an administrator. When this is not run as one,
# certutil is elevated with a UAC prompt, as in bootstrap.ps1: once to add the certificate and
# once to remove it. GitHub's Windows runners are administrators, so there is no prompt there.
#
#     powershell -NoProfile -ExecutionPolicy Bypass -File validate.ps1 MyApp.msix

param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$Msix
)

$ErrorActionPreference = "Stop"
# Progress records from Add-AppxPackage would otherwise end up on stderr as CLIXML
$ProgressPreference = "SilentlyContinue"

# Get-DerOffset and Get-MsixInfo are copied from bootstrap.ps1: the signing certificate and the
# package name, read from the package without verifying it.

# AppxSignature.p7x is a PKCS#7 blob behind a short fixed header. Rather than
# assume the header length, find the offset at which a DER SEQUENCE's declared
# length accounts for exactly the remaining bytes.
function Get-DerOffset {
    param(
        [byte[]]$Bytes,
        [int]$MaxScan = 64
    )

    $n = $Bytes.Length
    $limit = [Math]::Min($MaxScan, $n - 2)

    for ($i = 0; $i -lt $limit; $i++) {

        if ($Bytes[$i] -ne 0x30) { continue }        # SEQUENCE

        $l1 = $Bytes[$i + 1]

        if     ($l1 -lt 0x80) { $hdr = 2; $len = [int]$l1 }
        elseif ($l1 -eq 0x81) { $hdr = 3; $len = [int]$Bytes[$i + 2] }
        elseif ($l1 -eq 0x82) { $hdr = 4; $len = ([int]$Bytes[$i + 2] -shl 8) -bor $Bytes[$i + 3] }
        elseif ($l1 -eq 0x83) { $hdr = 5; $len = ([int]$Bytes[$i + 2] -shl 16) -bor ([int]$Bytes[$i + 3] -shl 8) -bor $Bytes[$i + 4] }
        elseif ($l1 -eq 0x84) { $hdr = 6; $len = ([int]$Bytes[$i + 2] -shl 24) -bor ([int]$Bytes[$i + 3] -shl 16) -bor ([int]$Bytes[$i + 4] -shl 8) -bor $Bytes[$i + 5] }
        else { continue }

        if (($i + $hdr + $len) -eq $n) { return $i }
    }

    return -1
}

# Returns the signer certificate and the package identity name in one pass over
# the zip. The identity name is used later to confirm the install actually
# completed.
function Get-MsixInfo {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    Add-Type -AssemblyName System.Security

    $signatureBytes = $null
    $manifestXml = $null

    $zip = [System.IO.Compression.ZipFile]::OpenRead($Path)
    try {
        $entry = $zip.GetEntry("AppxSignature.p7x")
        if (-not $entry) {
            throw "AppxSignature.p7x not found; the package is unsigned."
        }

        $ms = New-Object System.IO.MemoryStream
        $stream = $entry.Open()
        try { $stream.CopyTo($ms) } finally { $stream.Dispose() }
        $signatureBytes = $ms.ToArray()

        # Best effort; the install works without it.
        $manifestEntry = $zip.GetEntry("AppxManifest.xml")
        if ($manifestEntry) {
            $stream = $manifestEntry.Open()
            try {
                $reader = New-Object System.IO.StreamReader($stream)
                try { $manifestXml = [xml]$reader.ReadToEnd() } finally { $reader.Dispose() }
            }
            finally { $stream.Dispose() }
        }
    }
    finally {
        $zip.Dispose()
    }

    $offset = Get-DerOffset -Bytes $signatureBytes
    if ($offset -lt 0) {
        throw "Could not locate a PKCS#7 structure in AppxSignature.p7x."
    }
    if ($offset -gt 0) {
        $signatureBytes = $signatureBytes[$offset..($signatureBytes.Length - 1)]
    }

    # Decode parses without verifying, which is what we want here.
    $cms = New-Object System.Security.Cryptography.Pkcs.SignedCms
    $cms.Decode($signatureBytes)

    $cert = $null
    if ($cms.SignerInfos.Count -gt 0) { $cert = $cms.SignerInfos[0].Certificate }
    if (-not $cert -and $cms.Certificates.Count -gt 0) { $cert = $cms.Certificates[0] }
    if (-not $cert) {
        throw "No signer certificate present in AppxSignature.p7x."
    }

    $identityName = $null
    if ($manifestXml) {
        try { $identityName = $manifestXml.Package.Identity.Name } catch { }
    }

    return [pscustomobject]@{
        Certificate  = $cert
        IdentityName = $identityName
    }
}

function Test-Administrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    return (New-Object Security.Principal.WindowsPrincipal($identity)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# Run certutil with the given arguments, elevated with a UAC prompt unless this already is
function Invoke-Certutil {
    param([Parameter(Mandatory = $true)][string[]]$Arguments)

    if (Test-Administrator) {
        $output = & certutil.exe @Arguments
        if ($LASTEXITCODE -ne 0) { throw "certutil $Arguments failed: $($output -join "`n")" }
    }
    else {
        # A single pre-quoted string: Windows PowerShell 5.1 does not quote the elements of an
        # -ArgumentList array
        $line = ($Arguments | ForEach-Object { if ($_ -match '\s') { "`"$_`"" } else { $_ } }) -join ' '
        $process = Start-Process -FilePath "certutil.exe" -Verb RunAs -WindowStyle Hidden -ArgumentList $line -Wait -PassThru
        if ($process.ExitCode -ne 0) { throw "certutil $line failed with exit code $($process.ExitCode)" }
    }
}

try {
    $Msix = (Resolve-Path -LiteralPath $Msix).Path

    $info = Get-MsixInfo -Path $Msix
    $certificate = $info.Certificate
    $name = $info.IdentityName
    if (-not $name) { throw "No package name in the AppxManifest.xml of $Msix" }

    # Removing the package afterwards would remove an installation that was there before
    if (Get-AppxPackage -Name $name) { throw "$name is already installed; remove it first" }

    $thumbprint = $certificate.Thumbprint
    $storeEntry = "Cert:\LocalMachine\TrustedPeople\$thumbprint"
    $trusted = Test-Path -LiteralPath $storeEntry

    if (-not $trusted) {
        $cer = Join-Path $env:TEMP "MsixPack-$thumbprint.cer"
        [System.IO.File]::WriteAllBytes($cer, $certificate.Export("Cert"))
        try { Invoke-Certutil @("-f", "-addstore", "TrustedPeople", $cer) }
        finally { Remove-Item -LiteralPath $cer -Force -ErrorAction SilentlyContinue }
        if (-not (Test-Path -LiteralPath $storeEntry)) { throw "The certificate $thumbprint was not added to LocalMachine\TrustedPeople" }
    }

    try {
        Add-AppxPackage -Path $Msix
        $package = Get-AppxPackage -Name $name
        if ($null -eq $package) { throw "$name is not installed after Add-AppxPackage" }
        Write-Output "$($package.Name)`t$($package.Publisher)`t$($package.Version)"
    }
    finally {
        Get-AppxPackage -Name $name | Remove-AppxPackage
        if (-not $trusted) { Invoke-Certutil @("-delstore", "TrustedPeople", $thumbprint) }
    }
}
catch {
    [Console]::Error.WriteLine(($_ | Out-String))
    exit 1
}
