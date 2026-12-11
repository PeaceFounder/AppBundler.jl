module MsixPack

include("Utils/Utils.jl")

using Makemsix_jll
using osslsigncode_jll
using OpenSSL_CLI_jll: openssl
using IconTools

using Random: RandomDevice
using Base64


abstract type Signer end

"""
    PfxSigner(path, publisher, password)

A signer from the PKCS #12 certificate at `path`, encrypted with `password`, whose subject is
`publisher`, e.g. `"O=AppBundler, C=XX, CN=AppBundler"`. See [`generate_signer`](@ref) for a
self-signed one, and [`sign`](@ref).
"""
struct PfxSigner <: Signer
    path::String
    publisher::String
    password::String
end

normalize_publisher(p) = join(strip.(split(p, ",")), ", ")

"""
    subject(signer) -> String

The publisher to put in the manifest's `<Identity Publisher="...">`: the signer's subject, with
its parts separated by `", "`. Windows installs a package only when it matches the subject of the
certificate that signed it.
"""
function subject(signer::Signer)
    return normalize_publisher(signer.publisher)
end

function generate_self_signed_certificate(pfx_path; password = "", publisher = "CN=AppBundler, C=XX, O=PeaceFounder", validity_days = 365)
    
    publisher_lined = join(reverse(split(publisher, ",")), '\n')

    code_sign_conf = """
    [ req ]
    default_bits = 2048
    prompt = no
    default_md = sha256
    distinguished_name = dn
    req_extensions = req_ext

    [ dn ]
    $publisher_lined

    [ req_ext ]
    keyUsage = digitalSignature
    extendedKeyUsage = codeSigning
    """

    conf = joinpath(tempdir(), "code_sign.conf")
    rm(conf; force=true)
    write(conf, code_sign_conf)

    private_key = joinpath(tempdir(), "private.key")
    rm(private_key; force=true)
    
    certificate_crt = joinpath(tempdir(), "certificate.crt")
    rm(certificate_crt; force=true)

    # Generate private key and self-signed certificate
    run(`$(openssl()) req -x509 -nodes -days $validity_days -newkey rsa:2048 -keyout "$private_key" -out "$certificate_crt" -config "$conf"`)

    run(`$(openssl()) pkcs12 -export -out "$pfx_path" -inkey "$private_key" -in "$certificate_crt" -passout "pass:$password"`)

    return
end


"""
    generate_signer(; path = tempname(), publisher = "O=AppBundler, C=XX, CN=AppBundler",
                    validity_days = 365, force = false) -> PfxSigner

A self-signed code-signing certificate, for testing, written to `path` as PKCS #12 and encrypted
with a random password. An existing file at `path` is replaced only with `force = true`. Windows
installs packages signed with it once the certificate is trusted, which `assets/bootstrap.ps1`
does.
"""
function generate_signer(; path = tempname(), publisher = "O=AppBundler, C=XX, CN=AppBundler", validity_days = 365, force = false)

    if isfile(path)
        force || error("Certificate at $path already exists. Use `force=true` to overwrite it")
        rm(path)
    end

    mkpath(dirname(path))

    password = Base64.base64encode(rand(RandomDevice(), UInt8, 16))
    generate_self_signed_certificate(path; password, publisher, validity_days)

    return PfxSigner(path, publisher, password)
end


function extract_subject_from_certificate(cert_path; password = "")

    # Run the OpenSSL command and capture the output
    cmd = `$(openssl()) x509 -in $cert_path -noout -subject -nameopt RFC2253 -passin pass:$password`
    output = read(cmd, String)
    
    # Extract just the subject part
    if occursin("subject=", output)
        subject = replace(replace(output, r"subject= *" => "") |> strip, "\\,"=>",")
    else
        subject = replace(output |> strip, "\\,"=>",")
    end

    return replace(replace(subject, " "=>""), ","=>", ")
end


function isconsistent(signer::PfxSigner)
    publisher = extract_subject_from_certificate(signer.path; signer.password)
    return signer.publisher == publisher
end


"""
    sign(msix, signer::PfxSigner)

Sign the package `msix` in place with `osslsigncode`. The package's publisher must be
[`subject`](@ref)`(signer)` for Windows to install it.
"""
function sign(destination, signer::PfxSigner; unsigned_msix = tempname())

    mv(destination, unsigned_msix)
    run(`$(osslsigncode()) sign -nolegacy -pkcs12 $(signer.path) -pass "$(signer.password)" -in "$unsigned_msix" -out "$destination"`)

    return
end


const ICON_EXTENSIONS = (".png", ".svg")

# Assets/ from `path`: a directory is copied as it is, a .png or .svg is the icon the full set of
# MSIX icons is generated from
function materialize_assets(path::String, destination; store_icon_plate)

    if isdir(path)
        cp(path, destination)
    elseif isfile(path) && lowercase(splitext(path)[2]) in ICON_EXTENSIONS
        img = IconTools.load(path)
        mkpath(destination)
        for (file, icon) in IconTools.tomsix(img; store_icon_plate)
            IconTools.save(joinpath(destination, file), icon)
        end
    elseif isfile(path)
        throw(ArgumentError("assets must be a prepared Assets/ directory or a .png or .svg icon, got $path"))
    else
        throw(ArgumentError("assets: $path does not exist"))
    end

    return
end

"""
    MSIXLayout(; manifest, assets, store_icon_plate = "#f3f3f3", resources_pri, installer_data)

The files that make a directory a package root, written by [`stage`](@ref):

- `manifest`: the contents of `AppxManifest.xml`
- `assets`: a prepared `Assets/` directory, copied as it is, or a `.png` or `.svg` icon from which
  the full set of MSIX icons is generated. Defaults to the IconTools example icon
- `store_icon_plate`: background of the generated store logo, the icon App Installer shows; unused
  for a prepared directory
- `resources_pri`: a `resources.pri` copied verbatim; defaults to the one in `assets/`, which fits
  the generated icons
- `installer_data`: optional contents of `Msix.AppInstaller.Data/MSIXAppInstallerData.xml`
"""
Base.@kwdef struct MSIXLayout
    manifest::String
    assets::String = joinpath(pkgdir(IconTools), "assets/icon.png")
    store_icon_plate::String = "#f3f3f3"
    resources_pri::Union{String,Nothing} = joinpath(dirname(@__DIR__), "assets/resources.pri")
    installer_data::Union{String,Nothing} = nothing
end

"""
    stage(layout::MSIXLayout, root)

Write the package root described by `layout` into the directory `root`, creating it if needed:
`AppxManifest.xml`, `Assets/`, `resources.pri` and the App Installer data. The application itself
is then installed into `root` by the caller, before [`pack`](@ref).
"""
function stage(msix::MSIXLayout, destination)

    if !isdir(destination)
        mkdir(destination)
    end

    materialize_assets(msix.assets, joinpath(destination, "Assets"); msix.store_icon_plate)

    write(joinpath(destination, "AppxManifest.xml"), msix.manifest)

    if !isnothing(msix.resources_pri)
        cp(msix.resources_pri, joinpath(destination, "resources.pri"))
    end

    if !isnothing(msix.installer_data)
        path = joinpath(destination, "Msix.AppInstaller.Data/MSIXAppInstallerData.xml")
        mkdir(dirname(path))
        write(path, msix.installer_data)
    end

    return
end

function update_publisher_in_manifest(appxmanifest_path, publisher)

    # Read the manifest file
    content = read(appxmanifest_path, String)
    
    # Replace the Publisher attribute value using regex
    updated_content = replace(content, r"Publisher=\"[^\"]*\"" => "Publisher=\"$publisher\"")
    
    # Write the updated content back to the file
    write(appxmanifest_path, updated_content)
end

"""
    pack(root, destination; publisher = nothing)

Build the package `destination` (`.msix`) from the package root `root` with `makemsix`. With
`publisher`, the `Publisher` attribute in the staged `AppxManifest.xml` is replaced first, e.g.
with [`subject`](@ref)`(signer)`. The package is unsigned; see [`sign`](@ref).
"""
function pack(app_stage, destination; publisher = nothing, verbose = false)

    if !isnothing(publisher)
        appxmanifest = joinpath(app_stage, "AppxManifest.xml")
        update_publisher_in_manifest(appxmanifest, publisher)
    end

    run(`$(makemsix()) pack -d $app_stage -p $destination`)

    return
end

"""
    unpack(source, destination)

Extract the package `source` into the directory `destination`, which is removed first.
"""
function unpack(source::String, destination::String)

    rm(destination; force=true, recursive=true)
    run(`$(makemsix()) unpack -ac -p $source -d $destination`)

    return
end




end # module MsixPack
