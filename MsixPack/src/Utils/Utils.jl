module Utils

include("WinSubsystem.jl")
include("Msix2exe.jl")

import Downloads, SHA, p7zip_jll
using Scratch: @get_scratch!

# MsixPack/assets: bootstrap.ps1 and resources.pri
const ASSETS = joinpath(dirname(dirname(@__DIR__)), "assets")

bootstrap_script() = joinpath(ASSETS, "bootstrap.ps1")

# function generate_windows_signing_certificate(destination; person_name = "AppBundler", country = "XX", validity_days = 365, force=false, publisher="O=AppBundler, C=$country, CN=$person_name")

#     password = Base64.base64encode(rand(RandomDevice(), UInt8, 16))

#     if isfile(destination) && !force
#         error("Certificate at $destination alredy exists. Use `force=true` to overwrite it")
#     end

#     mkpath(dirname(destination))
    
#     MSIXPack.generate_self_signed_certificate(destination; password, publisher, validity_days)

#     println("""
#     The certificate is encrypted with a strong encryption algorithm and stored at meta/windows/certificate.pfx; To use certificate set certificate password "$password"
#     """)
    
#     return password
# end


function is_windows_compatible(filename::String; path_length_threshold)
    # Check for invalid characters

    if occursin(r"[<>:\"\\\|?*\x00-\x1F]", filename) || occursin(r"[\x7F-\x9F]", filename)
        @warn "$(filename) contains invalid characters for Windows."
        return false
    end

    # Check for reserved names
    reserved_names = ["CON", "PRN", "AUX", "NUL"]
    reserved_names_with_numbers = [string(name, i) for name in ["COM", "LPT"] for i in 1:9]
    append!(reserved_names, reserved_names_with_numbers)

    basename_no_ext = splitext(basename(filename))[1]
    if uppercase(basename_no_ext) in reserved_names
        @warn "$filename is a reserved name in Windows.\n"
        return false
    end

    # Check filename length (Windows max path is 260 characters)
    if length(filename) > path_length_threshold
        @warn "$filename exceeds Windows max path length.\n"
        return false
    end

    return true
end

function ensure_windows_compatability(src_dir::String; path_length_threshold::Int = 260, skip_long_paths::Bool = false, skip_symlinks = false, skip_unicode_paths=false)

    error_paths = []
    
    max_length = 0

    for (root, dirs, files) in walkdir(src_dir; follow_symlinks=false)
        for file in files
            filepath = joinpath(root, file)
            rel_path = relpath(filepath, src_dir)

            if skip_symlinks && islink(filepath)
                rm(filepath)
                println("Removed symlink: $filepath")
                continue
            end
            
            if skip_long_paths && length(rel_path) > path_length_threshold
                rm(filepath)
                println("Removed long path: $filepath")
                continue
            end

            if skip_unicode_paths && !isascii(file)
                rm(filepath)
                println("Removed unicode path: $filepath")
                continue
            end

            if Sys.isunix() && !is_windows_compatible(rel_path; path_length_threshold)
                push!(error_paths, rel_path)
                error("Aborting due to Windows-incompatible filename.")
            end

            if length(rel_path) > max_length
                max_length = length(rel_path)
            end
        end

        for dir in dirs
            dirpath = joinpath(root, dir)
            if skip_symlinks && islink(dirpath)
                rm(dirpath)
                println("Removed symlink: $dirpath")
            end
        end
    end

    # removing empty direcotories
    for (root, dirs, files) in walkdir(src_dir, topdown=false)
        for dir in dirs
            path = joinpath(root, dir)
            if isempty(readdir(path))
                rm(path)
            end
        end
    end

    @info "Maximum relative path length is $max_length"

    if length(error_paths) > 0
        #@warn "$(length(error_paths)) errors detected"
        error("$(length(error_paths)) errors detected")
    end

    return
end


"""
    xml_escape_args(args) -> String

Turn an argument list (or a `Cmd`, whose first element is dropped as the executable)
into a string suitable for an AppxManifest `Parameters="..."` attribute: arguments are
quoted following Windows argv rules and then escaped for an XML attribute.
"""
function xml_escape_args(args::AbstractVector{<:AbstractString})
    isempty(args) && return ""
    cmdline = Base.escape_microsoft_c_args(args...)   # Windows argv quoting
    return xml_escape_attr(cmdline)                   # XML attribute escaping
end

xml_escape_args(cmd::Cmd) = xml_escape_args(cmd[2:end])

function xml_escape_attr(s::AbstractString)
    io = IOBuffer()
    for c in s
        if     c == '&'  print(io, "&amp;")
        elseif c == '<'  print(io, "&lt;")
        elseif c == '>'  print(io, "&gt;")
        elseif c == '"'  print(io, "&quot;")
        elseif c == '\'' print(io, "&apos;")
        elseif c == '\t' print(io, "&#9;")    # otherwise normalized to a space
        elseif c == '\n' print(io, "&#10;")
        elseif c == '\r' print(io, "&#13;")
        elseif c < ' '
            throw(ArgumentError("control character $(repr(c)) cannot appear in XML 1.0"))
        else
            print(io, c)
        end
    end
    return String(take!(io))
end



"""
    msix2exe(msix_archive, destination; bootstrap, windowed = false, sfx_stub, title = "Installer", force = false)

Repackage an existing MSIX archive as a self-extracting EXE installer.

The MSIX archive and the PowerShell `bootstrap` script are embedded into a 7-Zip self-extracting
executable. When the resulting executable is launched, it extracts its contents to a temporary
directory and runs the bootstrap script with the extracted MSIX archive as its argument.

# Arguments
- `msix_archive::String`: Path to the existing MSIX package to embed in the installer
- `destination::String`: Path of the output self-extracting EXE

# Keyword Arguments
- `bootstrap`: the PowerShell script run after extraction; defaults to `assets/bootstrap.ps1`
- `windowed = false`: install with the graphical App Installer instead of `Add-AppxPackage` in a console
- `sfx_stub`: path to the 7-Zip SFX module; by default extracted from the LZMA SDK, which is downloaded
  and cached on first use
- `title = "Installer"`: title of the installer window
- `force = false`: If `true`, remove an existing file at `destination` before creating the installer

# Examples
```julia
MsixPack.Utils.msix2exe("MyApplication.msix", "MyApplication.exe"; windowed = true, force = true)
```
"""
function msix2exe(msix_archive::String, destination::String;
                  bootstrap::String = bootstrap_script(),
                  windowed::Bool = false,
                  sfx_stub::String = Msix2exe.extract_stub(),
                  title::String = "Installer",
                  force = false)

    if force
        rm(destination; force=true)
    elseif ispath(destination)
        error("$destination already exists. Use `force=true` to overwrite it")
    end

    Msix2exe.pack(msix_archive, bootstrap, destination; title, sfx_stub, console = !windowed)

    return
end


"""
    install(msix; console = false, wait = false)

Install a package on Windows with `assets/bootstrap.ps1`, which first trusts the certificate the
package is signed with (asking for elevation when it is not trusted yet). By default the package is
handed to the graphical App Installer and this returns once it is launched; with `wait = true` it
returns once the package is registered. With `console = true` it is installed with
`Add-AppxPackage` instead.
"""
function install(msix::String; console::Bool = false, wait::Bool = false)

    Sys.iswindows() || error("Packages can only be installed on Windows")

    flags = console ? ["-Console"] : wait ? ["-Wait"] : String[]
    run(`powershell -NoProfile -ExecutionPolicy Bypass -File $(bootstrap_script()) $msix $flags`)

    return
end


"""
    validate(msix) -> (; name, publisher, version)

Check a signed package on Windows by installing it and removing it again, with
`assets/validate.ps1`. The certificate the package is signed with is trusted in
`LocalMachine\\TrustedPeople` for the duration, unless it already is, so this needs an
administrator, as GitHub's Windows runners are. Throws when the package doesn't install, or when
a package with the same name is already installed. Returns the name, publisher and version of the
installed package, as strings.
"""
function validate(msix::String)

    Sys.iswindows() || error("Packages can only be validated on Windows")

    script = joinpath(ASSETS, "validate.ps1")
    output = read(`powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $script $msix`, String)

    fields = split(strip(last(split(strip(output), '\n'))), '\t')
    length(fields) == 3 || error("Unexpected output from validate.ps1:\n$output")
    name, publisher, version = String.(fields)

    return (; name, publisher, version)
end


# Microsoft's Package Support Framework, from NuGet
const PSF_VERSION = "1.0.240212.1"
const PSF_URL = "https://www.nuget.org/api/v2/package/Microsoft.PackageSupportFramework/$PSF_VERSION"
const PSF_SHA256 = ""        # printed on the first build; pin it here
# The launcher, and the runtime it injects into the processes it starts, for both 64 and 32 bit
const PSF_FILES = ["PsfLauncher64.exe", "PsfRuntime64.dll", "PsfRuntime32.dll", "PsfRunDll64.exe", "PsfRunDll32.exe"]

psf_cache() = @get_scratch!("psf-cache")

"""
    install_psf(destination)

Copy the Package Support Framework binaries (`PSF_FILES`) into `destination`, from the NuGet
package (a zip file), which is downloaded once and cached in a scratch space.
"""
function install_psf(destination)
    nupkg = joinpath(psf_cache(), "microsoft.packagesupportframework.$PSF_VERSION.nupkg")
    isfile(nupkg) || Downloads.download(PSF_URL, nupkg)

    sha = bytes2hex(open(SHA.sha256, nupkg))
    if isempty(PSF_SHA256)
        @warn "The PSF package is not pinned; set PSF_SHA256 = \"$sha\""
    elseif sha != PSF_SHA256
        rm(nupkg)
        error("SHA-256 mismatch for $nupkg: $sha, expected $PSF_SHA256")
    end

    dir = mktempdir()
    run(pipeline(`$(p7zip_jll.p7zip()) e -y -o$dir $nupkg $(["bin/" * f for f in PSF_FILES])`; stdout = devnull))
    for file in PSF_FILES
        isfile(joinpath(dir, file)) || error("$file not found in $nupkg")
        cp(joinpath(dir, file), joinpath(destination, file); force = true)
    end

    return
end

function json_string(s::AbstractString)
    io = IOBuffer()
    print(io, '"')
    for c in s
        if     c == '"'  print(io, "\\\"")
        elseif c == '\\' print(io, "\\\\")
        elseif c == '\n' print(io, "\\n")
        elseif c == '\r' print(io, "\\r")
        elseif c == '\t' print(io, "\\t")
        elseif c < ' '   print(io, "\\u", string(UInt16(c); base = 16, pad = 4))
        else             print(io, c)
        end
    end
    print(io, '"')
    return String(take!(io))
end

"""
    windows_quote(arg) -> String

Quote `arg` for a Windows command line, following the argv rules of the Microsoft C runtime.
Unlike `Base.escape_microsoft_c_args`, an argument containing `%` is always quoted: PSF expands
environment variables and `%MsixPackageRoot%` after the command line is written, and the expanded
path (under `C:\\Program Files\\WindowsApps\\`) contains spaces.
"""
function windows_quote(arg::AbstractString)
    needs_quotes = isempty(arg) || any(c -> c in (' ', '\t', '\n', '\v', '"', '%'), arg)
    needs_quotes || return String(arg)

    io = IOBuffer()
    print(io, '"')
    backslashes = 0
    for c in arg
        if c == '\\'
            backslashes += 1
        elseif c == '"'
            print(io, "\\"^(2backslashes + 1), '"')    # escape the backslashes and the quote
            backslashes = 0
        else
            print(io, "\\"^backslashes, c)             # backslashes not before a quote are literal
            backslashes = 0
        end
    end
    print(io, "\\"^(2backslashes), '"')                # backslashes before the closing quote
    return String(take!(io))
end

"""
    psf_config(cmd::Cmd; id, working_directory = cmd.dir) -> String

The `config.json` with which `PsfLauncher64.exe` starts `cmd` for the application `id`. The first
element of `cmd` is the executable, either relative to the package root or a full path; the rest are
its arguments, quoted following Windows argv rules. PSF expands environment variables and
`%MsixPackageRoot%` in both. `working_directory` is relative to the package root; by default it is
taken from `cmd`, as set with `Cmd(cmd; dir)`.
"""
function psf_config(cmd::Cmd; id::AbstractString, working_directory::AbstractString = cmd.dir)

    isempty(cmd.exec) && throw(ArgumentError("the command is empty"))
    isnothing(cmd.env) || throw(ArgumentError("PsfLauncher can't set environment variables; drop them from the command"))

    executable = cmd.exec[1]
    arguments = join(windows_quote.(cmd.exec[2:end]), ' ')

    return """
    {
        "applications": [
            {
                "id": $(json_string(id)),
                "executable": $(json_string(executable)),
                "arguments": $(json_string(arguments)),
                "workingDirectory": $(json_string(working_directory))
            }
        ]
    }
    """
end

"""
    install_launcher_stub(root, cmd::Cmd; id, working_directory = cmd.dir)

Make `PsfLauncher64.exe` the entry point that starts `cmd` in the package staged in `root`: the
Package Support Framework binaries are copied into `root`, and a `config.json` is written next to them
(see `psf_config`). The manifest's `<Application Id="\$id" Executable="PsfLauncher64.exe" ...>`
must use the same `id`. PSF has no ARM64 build, so on ARM64 Windows the launcher runs under x64
emulation.

# Examples
```julia
# A PowerShell script in the package root
install_launcher_stub(root, `\$(Utils.POWERSHELL) -NoProfile -ExecutionPolicy Bypass -File %MsixPackageRoot%\\\\main.ps1`; id = "MyApp")

# An executable in the package, with its arguments
install_launcher_stub(root, `bin\\\\julia.exe --project=%MsixPackageRoot%\\\\app -e "using MyApp; main()"`; id = "MyApp")
```
"""
function install_launcher_stub(root, cmd::Cmd; id::AbstractString, working_directory::AbstractString = cmd.dir)

    config = psf_config(cmd; id, working_directory)   # validated before anything is downloaded
    install_psf(root)
    write(joinpath(root, "config.json"), config)

    return
end


end
