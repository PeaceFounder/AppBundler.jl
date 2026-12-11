module Msix2exe

using p7zip_jll

import ..build_asset

"""
    default_stub() -> String

The 7-Zip installer module, `7zSD.sfx` from the LZMA SDK, as prepared by `deps/build.jl`. It reads
the config block written by `sfx_config`; note that it is a 32-bit GUI executable linked against
msvcrt.dll, which runs on x64 through WoW64 and on ARM64 under x86 emulation.
"""
default_stub() = build_asset("7zSD.sfx")

# ---------------------------------------------------------------------------
# Installer config
# ---------------------------------------------------------------------------

# const TITLE = "MyApp Installer"

# Written as the logical string; quotes and backslashes are escaped on the way
# out. %%T is left alone -- the module expands it at runtime, so the paths stay
# correct even when the temp directory contains spaces.
#
# The .msix is passed positionally. Drop that second argument only if
# bootstrap.ps1 derives the path itself from $PSScriptRoot.

# const RUN_PROGRAM = string(
#     "powershell.exe -NoProfile -ExecutionPolicy Bypass",
#     " -File \"%%T\\", basename(BOOTSTRAP_PATH), "\"",
#     " \"%%T\\", basename(MSIX_PATH), "\"",
# )

"""
    escape_value(s) -> String

Escape a config value for the SFX text-config parser, which recognises
\\\\, \\", \\n and \\t and passes any other backslash through literally.
"""
escape_value(s::AbstractString) = replace(s, "\\" => "\\\\", "\"" => "\\\"")

"""
    sfx_config(; title, run_program) -> Vector{UInt8}

The installer config block: UTF-8, CRLF, no BOM, between the sentinel lines the
module scans for.
"""
function sfx_config(; title::AbstractString, run_program::AbstractString)
    for (k, v) in ("Title" => title, "RunProgram" => run_program)
        ('\r' in v || '\n' in v) && error("$k may not contain a newline")
    end
    lines = [
        ";!@Install@!UTF-8!",
        "Title=\"$(escape_value(title))\"",
        "Directory=\"\"",                      # see header note -- required
        "RunProgram=\"$(escape_value(run_program))\"",
        ";!@InstallEnd@!",
    ]
    return Vector{UInt8}(codeunits(join(lines, "\r\n") * "\r\n"))
end

# ---------------------------------------------------------------------------
# 7-Zip helpers
# ---------------------------------------------------------------------------

sevenzip(args::Cmd) = p7zip() do exe
    run(pipeline(`$exe $args`, stdout = devnull))
end

sevenzip_out(args::Cmd) = p7zip() do exe
    read(`$exe $args`, String)
end

# ---------------------------------------------------------------------------
# Build
# ---------------------------------------------------------------------------

"""
    make_payload(files) -> Vector{UInt8}

Store-only .7z. The MSIX is already a zip, so recompressing costs build time
and gains almost nothing.
"""
function make_payload(files::Vector{String})
    names = basename.(files)
    allunique(names) || error("payload file names collide: $names")

    dir = mktempdir()
    staging = joinpath(dir, "payload")
    mkpath(staging)
    for f in files
        cp(f, joinpath(staging, basename(f)))
    end

    archive = joinpath(dir, "payload.7z")
    sevenzip(`a -mx0 -bso0 -bsp0 $archive $(joinpath(staging, "."))`)
    return read(archive)
end

"""
    verify(exe, expected)

Confirm the appended archive is discoverable and holds exactly what we put in.
7-Zip prefers the trailing 7z over the PE container, so this works on the
finished executable.
"""
function verify(exe::AbstractString, expected::Vector{String})
    out = sevenzip_out(`l $exe`)
    absent = filter(n -> !occursin(n, out), expected)
    isempty(absent) || error("payload not readable back from $exe: $absent\n\n$out")

    m = match(r"Offset = (\d+)", out)
    m === nothing || @info "archive offset" offset = parse(Int, m[1])
    occursin("Method = Copy", out) || @warn "payload is not store-only"
end

function pack(msix, bootstrap, output_exe; title = "MyApp Installer", console = true, sfx_stub = default_stub())

    inputs = String[bootstrap, msix]
    for p in inputs
        isfile(p) || error("missing input file: $p")
    end

    window_style = console ? "" : "-WindowStyle Hidden"
    # The SFX deletes its temporary folder, and the .msix in it, once the script exits: so the
    # graphical installer has to be waited for
    mode_flag = console ? " -Console" : " -Wait"

    run_program = string(
        "powershell.exe -NoProfile $window_style -ExecutionPolicy Bypass",
        " -File \"%%T\\", basename(bootstrap), "\"",
        " \"%%T\\", basename(msix), "\"",
        mode_flag
    )

    config  = sfx_config(; title, run_program)
    payload = make_payload(inputs)

    open(output_exe, "w") do io
        write(io, read(sfx_stub))
        write(io, config)
        write(io, payload)
    end

    verify(output_exe, basename.(inputs))
    @info "done" output = output_exe bytes = filesize(output_exe)
end


end
