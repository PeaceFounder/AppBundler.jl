module Validation

# Checks, with Apple's own tools, that a disk image is fit to be notarized, or that it was notarized
# and is ready to ship: `validate(dmg)`. macOS only.

using ..DSStore: DSStoreLayout

export validate, ValidationReport, Check, passed

"""
    Check(section, name, status, detail)

One check made by [`validate`](@ref): `status` is `:pass`, `:fail`, `:warn` (not required, but worth a
look) or `:assumed` (taken as met, under `selfsigned = true`).
"""
struct Check
    section::String
    name::String
    status::Symbol
    detail::String
end

"""
    ValidationReport

What [`validate`](@ref) found: the image's path and its [`Check`](@ref)s, in the order made.
`passed(report)` tells whether none failed.
"""
struct ValidationReport
    dmg::String
    checks::Vector{Check}
end

passed(report::ValidationReport) = !any(check -> check.status == :fail, report.checks)

const STATUS_MARK = Dict(:pass => "✓", :fail => "✗", :warn => "⚠", :assumed => "~")

function Base.show(io::IO, ::MIME"text/plain", report::ValidationReport)
    println(io, "Validation of ", report.dmg)
    section = ""
    for check in report.checks
        if check.section != section
            section = check.section
            println(io, "  ", section)
        end
        detail = isempty(check.detail) ? "" : ": " * check.detail
        println(io, "    ", STATUS_MARK[check.status], " ", check.name, detail)
    end
    count(status) = Base.count(check -> check.status == status, report.checks)
    print(io, "  ", count(:pass), " passed, ", count(:fail), " failed, ", count(:warn), " warnings, ",
          count(:assumed), " assumed")
end

function record!(checks, section, name, status, detail = ""; verbose = true)
    push!(checks, Check(section, name, status, detail))
    verbose && println("  ", STATUS_MARK[status], " ", name, isempty(detail) ? "" : ": " * detail)
    return status
end

# Run `cmd`, keeping its output and exit status; with `verbose`, print the command and its output
function tool(cmd::Cmd; verbose = true)
    buffer = IOBuffer()
    process = run(pipeline(ignorestatus(cmd); stdout = buffer, stderr = buffer))
    output = String(take!(buffer))
    if verbose
        println("  \$ ", Base.shell_escape(cmd.exec...))
        foreach(line -> println("    ", line), eachline(IOBuffer(output)))
    end
    return (; ok = success(process), output)
end

function mount_dmg(dmg_path)
    output = read(`hdiutil attach $dmg_path -nobrowse -readonly -noverify -noautoopen`, String)
    # Lines are `device <tab> partition type <tab> mount point`, padded with spaces; only the volume's
    # line has a mount point
    for line in eachline(IOBuffer(output))
        fields = strip.(split(line, '\t'))
        length(fields) >= 3 && !isempty(fields[3]) && return String(fields[3])
    end
    error("hdiutil attached $dmg_path without a mount point:\n$output")
end

function unmount_dmg(mount_point)
    success(`hdiutil detach $mount_point -quiet`) || run(`hdiutil detach $mount_point -force -quiet`)
end

function with_mounted_dmg(f, dmg_path)
    mount_point = mount_dmg(dmg_path)
    try
        return f(mount_point)
    finally
        unmount_dmg(mount_point)
    end
end

function mounted_volume_name(mount_point)
    output = read(`diskutil info $mount_point`, String)
    m = match(r"^\s*Volume Name:\s*(.*?)\s*$"m, output)
    return isnothing(m) ? basename(mount_point) : String(m[1])
end

# What `codesign -dvvv` says about the signature of `path`; `entitlements = false` for a disk image
function signature_info(path; entitlements = true, verbose = false)
    entitlements_flags = entitlements ? `--entitlements - --xml` : ``
    (; ok, output) = tool(`codesign -dvvv $entitlements_flags $path`; verbose)
    signed = ok && !occursin("not signed at all", output)
    flags = match(r"flags=0x([0-9a-f]+)", output)
    timestamp = match(r"^Timestamp=(.*)$"m, output)
    team = match(r"^TeamIdentifier=(.*)$"m, output)
    return (;
        signed,
        output,
        adhoc = occursin(r"^Signature=adhoc$"m, output),
        runtime = !isnothing(flags) && parse(UInt32, flags[1]; base = 16) & 0x10000 != 0,
        authorities = [String(m[1]) for m in eachmatch(r"^Authority=(.*)$"m, output)],
        timestamp = isnothing(timestamp) ? nothing : String(timestamp[1]),
        signed_time = occursin(r"^Signed Time="m, output),
        team = isnothing(team) || team[1] == "not set" ? nothing : String(team[1]),
        get_task_allow = occursin(r"com\.apple\.security\.get-task-allow</key>\s*<true\s*/>", output),
    )
end

developer_id(info) = !isempty(info.authorities) && startswith(first(info.authorities), "Developer ID Application:") &&
                     last(info.authorities) == "Apple Root CA" && !isnothing(info.team)

signer_name(info) = info.adhoc ? "ad hoc" : isempty(info.authorities) ? "no authority" : first(info.authorities)

# Checks that every signature for notarization needs: a secure timestamp and a Developer ID Application certificate
function check_identity!(checks, section, info; selfsigned, verbose)
    if !isnothing(info.timestamp)
        record!(checks, section, "secure timestamp", :pass, info.timestamp; verbose)
    elseif info.signed_time
        record!(checks, section, "secure timestamp", :fail,
                "only a 'Signed Time', taken from the signing computer's clock; sign with a time stamp from Apple's server"; verbose)
    else
        record!(checks, section, "secure timestamp", :fail, "none"; verbose)
    end

    if selfsigned
        record!(checks, section, "Developer ID Application certificate", :assumed,
                "self-signed, signed by $(signer_name(info))"; verbose)
    elseif developer_id(info)
        record!(checks, section, "Developer ID Application certificate", :pass,
                "$(first(info.authorities)), team $(info.team)"; verbose)
    else
        record!(checks, section, "Developer ID Application certificate", :fail,
                "signed by $(signer_name(info)), not a Developer ID Application certificate issued by Apple"; verbose)
    end
end

const MH_EXECUTE = 0x2
const CPU_NAMES = Dict(0x01000007 => "x86_64", 0x0100000c => "arm64", 0x00000007 => "i386", 0x0000000c => "arm")

# The architectures in the Mach-O file `path`, each with its file type and SDK version, or `nothing`
# when `path` is not a Mach-O file. Only little-endian slices (Intel and Apple silicon) are read.
function macho_slices(path)
    filesize(path) < 32 && return nothing
    open(path) do io
        magic = ltoh(read(io, UInt32))
        if magic in (0xfeedface, 0xfeedfacf)
            return [macho_slice(io, 0)]
        elseif magic in (0xbebafeca, 0xbfbafeca)            # fat: big-endian header
            is64 = magic == 0xbfbafeca
            narch = ntoh(read(io, UInt32))
            1 <= narch <= 16 || return nothing               # a Java class file shares the magic
            offsets = map(1:narch) do _
                skip(io, 8)                                  # cputype, cpusubtype
                offset = is64 ? ntoh(read(io, UInt64)) : UInt64(ntoh(read(io, UInt32)))
                skip(io, is64 ? 16 : 8)                      # size, align (and reserved)
                offset
            end
            return [macho_slice(io, offset) for offset in offsets]
        else
            return nothing
        end
    end
end

function macho_slice(io, offset)
    seek(io, offset)
    magic = ltoh(read(io, UInt32))
    cputype, _, filetype, ncmds, _, _ = (ltoh(read(io, UInt32)) for _ in 1:6)
    magic == 0xfeedfacf && skip(io, 4)                       # 64-bit header: reserved
    sdk = nothing
    for _ in 1:ncmds
        start = Base.position(io)
        cmd, cmdsize = ltoh(read(io, UInt32)), ltoh(read(io, UInt32))
        if cmd == 0x32                                       # LC_BUILD_VERSION: platform, minos, sdk
            skip(io, 8)
            sdk = decode_version(ltoh(read(io, UInt32)))
        elseif cmd == 0x24                                   # LC_VERSION_MIN_MACOSX: version, sdk
            skip(io, 4)
            sdk = decode_version(ltoh(read(io, UInt32)))
        end
        cmdsize < 8 && break
        seek(io, start + cmdsize)
    end
    return (; arch = get(CPU_NAMES, cputype, string(cputype; base = 16)), filetype, sdk)
end

decode_version(v::UInt32) = VersionNumber(v >> 16, (v >> 8) & 0xff, v & 0xff)

function list_problems(paths; limit = 5)
    shown = join(first(paths, limit), ", ")
    return length(paths) > limit ? "$shown and $(length(paths) - limit) more" : shown
end

"""
    validate(dmg; selfsigned = false, get_task_allow = false, notarized = false, strict = true, verbose = true) -> ValidationReport

Check, with Apple's own tools, that the disk image `dmg` is fit to be notarized, or with `notarized = true`
that it was notarized and is ready to ship. macOS only. Every check runs, whatever fails before it; with
`verbose`, each prints the commands it runs, their output, and its verdict.

1. The image: `hdiutil verify` checks its checksums; `hdiutil imageinfo` gives its format.
2. Its signature, if it has one (Apple does not require it): `codesign --verify`, a secure timestamp, a
   Developer ID Application certificate.
3. Its contents, mounted read-only with `hdiutil attach`: one application, the `Applications` link, and
   the `.DS_Store` background alias naming the volume, so Finder shows the background.
4. The application: `codesign --verify --deep --strict`; then for every Mach-O file in it, found by its
   header, the signature (`codesign -dvvv`): a secure timestamp, a Developer ID Application certificate,
   the hardened runtime and no `get-task-allow` entitlement on executables, and an SDK of macOS 10.9 or later.
5. Gatekeeper's verdict (`spctl --assess`): before notarization, a Developer ID signature is rejected as
   "Unnotarized Developer ID", as it should be; once notarized, it is accepted.
6. `syspolicy_check notary-submission` (macOS 14 or later), the notary service's checks run locally; once
   notarized, `syspolicy_check distribution`.
7. With `notarized = true`, the stapled ticket: `xcrun stapler validate` on the image and the application.

`selfsigned = true` is for testing with a certificate from `DmgPack.generate_signer`: the certificate is
taken as an approved Developer ID Application certificate. Its checks are reported as assumed, Gatekeeper's
verdict is not judged, and `syspolicy_check` failing is a warning, as it rejects the certificate.

`get_task_allow = true` is for debug builds, whose entitlements let a debugger attach: the
`com.apple.security.get-task-allow` entitlement is then a warning, not a failure. The notary service
still refuses it, so such an image is not ready to be notarized.

With `strict`, throws if any check failed; the report is printed before.
"""
function validate(dmg::AbstractString; selfsigned = false, get_task_allow = false, notarized = false, strict = true,
                  verbose = true)

    Sys.isapple() || error("validate runs on macOS only: it uses hdiutil, codesign, spctl and syspolicy_check")
    isfile(dmg) || throw(ArgumentError("no such file: $dmg"))
    selfsigned && notarized && throw(ArgumentError("a self-signed image cannot be notarized"))
    get_task_allow && notarized && throw(ArgumentError("an image with the get-task-allow entitlement cannot be notarized"))

    checks = Check[]
    check!(section, name, status, detail = "") = record!(checks, section, name, status, detail; verbose)
    header(text) = verbose && @info text

    section = "Disk image"
    header("Verifying the disk image")
    r = tool(`hdiutil verify $dmg`; verbose)
    check!(section, "checksums", r.ok ? :pass : :fail, r.ok ? "" : "hdiutil verify failed")

    r = tool(`hdiutil imageinfo $dmg`; verbose = false)
    format = match(r"^Format: (\S+)"m, r.output)
    if isnothing(format)
        check!(section, "format", :fail, "hdiutil imageinfo failed")
    elseif format[1] in ("UDZO", "ULFO", "ULMO", "UDBZ")
        check!(section, "format", :pass, "$(format[1]), compressed and read-only")
    else
        check!(section, "format", :warn, "$(format[1]), not a compressed read-only image")
    end

    section = "Disk image signature"
    header("Checking the disk image's signature")
    image_signature = signature_info(dmg; entitlements = false, verbose)
    if !image_signature.signed
        check!(section, "signature", :warn, "not signed; not required, though a signed image avoids Gatekeeper's path randomization")
    else
        r = tool(`codesign --verify --strict --verbose=4 $dmg`; verbose)
        check!(section, "signature", r.ok ? :pass : :fail, r.ok ? "valid" : "codesign --verify failed")
        check_identity!(checks, section, image_signature; selfsigned, verbose)
    end

    header("Mounting the disk image")
    with_mounted_dmg(dmg) do mount_point

        section = "Volume"
        verbose && println("  mounted at ", mount_point)
        volume_name = mounted_volume_name(mount_point)
        entries = readdir(mount_point)

        apps = filter(name -> endswith(name, ".app"), entries)
        if length(apps) == 1
            check!(section, "application", :pass, only(apps))
        else
            check!(section, "application", :fail, isempty(apps) ? "none at the top of the volume" : "several: " * join(apps, ", "))
        end

        applications = joinpath(mount_point, "Applications")
        if islink(applications) && readlink(applications) == "/Applications"
            check!(section, "Applications link", :pass, "-> /Applications")
        elseif islink(applications)
            check!(section, "Applications link", :fail, "points to $(readlink(applications)), not /Applications")
        else
            check!(section, "Applications link", :warn, "none, so the installer window has nowhere to drag the application to")
        end

        dsstore = joinpath(mount_point, ".DS_Store")
        if !isfile(dsstore)
            check!(section, ".DS_Store", :warn, "none, so Finder opens the volume with its default layout")
        else
            layout = try
                read(dsstore, DSStoreLayout)
            catch err
                check!(section, ".DS_Store", :fail, "does not parse: " * sprint(showerror, err))
                nothing
            end
            if !isnothing(layout)
                check!(section, ".DS_Store", :pass, "$(length(layout.icons)) icon positions")
                missing_icons = filter(name -> !(name in entries), first.(layout.icons))
                isempty(missing_icons) || check!(section, "icon positions", :warn, "for missing entries: " * join(missing_icons, ", "))

                alias = layout.backgroundImageAlias
                if !isnothing(alias)
                    if alias.volume.name == volume_name
                        check!(section, "background alias", :pass, "names the volume, $(repr(volume_name))")
                    else
                        check!(section, "background alias", :fail,
                               "names the volume $(repr(alias.volume.name)), but it is $(repr(volume_name)); Finder shows no background")
                    end
                    image = alias.target.posix_path
                    if isnothing(image) || isfile(joinpath(mount_point, lstrip(image, '/')))
                        check!(section, "background picture", :pass, something(image, alias.target.filename))
                    else
                        check!(section, "background picture", :fail, "$image is not on the volume")
                    end
                end
            end
        end

        isfile(joinpath(mount_point, ".VolumeIcon.icns")) && check!(section, "volume icon", :pass, ".VolumeIcon.icns")

        length(apps) == 1 || return
        app = joinpath(mount_point, only(apps))

        section = "Application signature"
        header("Checking the application's signature")
        r = tool(`codesign --verify --deep --strict --verbose=4 $app`; verbose)
        check!(section, "signature", r.ok ? :pass : :fail, r.ok ? "valid, with all nested code" : "codesign --verify --deep --strict failed")

        bundle = signature_info(app; verbose)
        if bundle.signed
            check_identity!(checks, section, bundle; selfsigned, verbose)
            check!(section, "hardened runtime", bundle.runtime ? :pass : :fail, bundle.runtime ? "" : "not enabled")
            if !bundle.get_task_allow
                check!(section, "no get-task-allow entitlement", :pass)
            else
                check!(section, "no get-task-allow entitlement", get_task_allow ? :warn : :fail,
                       "present: a debugger may attach, which the notary service refuses")
            end
        end

        section = "Executable code"
        header("Checking every Mach-O file in the application")
        binaries = String[]
        for (dir, _, files) in walkdir(app), name in files
            path = joinpath(dir, name)
            islink(path) || isnothing(macho_slices(path)) || push!(binaries, path)
        end

        unsigned, no_timestamp, not_developer_id, no_runtime, task_allow, old_sdk, no_sdk =
            (String[] for _ in 1:7)
        for path in binaries
            slices = macho_slices(path)
            info = signature_info(path)
            rel = relpath(path, app)
            executable = any(slice -> slice.filetype == MH_EXECUTE, slices)
            sdks = [slice.sdk for slice in slices]

            if verbose
                kind = executable ? "executable" : "library"
                arch = join(unique(slice.arch for slice in slices), " ")
                sdk = join(unique(isnothing(s) ? "no SDK" : "SDK $(s.major).$(s.minor)" for s in sdks), ", ")
                flags = !info.signed ? "unsigned" :
                        join(filter(!isempty, [info.runtime ? "runtime" : "",
                                               isnothing(info.timestamp) ? "no timestamp" : "timestamp",
                                               signer_name(info)]), ", ")
                println("    ", rel, "  (", kind, ", ", arch, ", ", sdk, "; ", flags, ")")
            end

            if !info.signed
                push!(unsigned, rel)
                continue
            end
            isnothing(info.timestamp) && push!(no_timestamp, rel)
            selfsigned || developer_id(info) || push!(not_developer_id, rel)
            executable && !info.runtime && push!(no_runtime, rel)
            info.get_task_allow && push!(task_allow, rel)
            any(s -> !isnothing(s) && s < v"10.9", sdks) && push!(old_sdk, rel)
            any(isnothing, sdks) && push!(no_sdk, rel)
        end

        n = length(binaries)
        check!(section, "Mach-O files", n > 0 ? :pass : :fail, n > 0 ? "$n found" : "none, so the application has no executable")
        verdict(name, problems, why) =
            check!(section, name, isempty(problems) ? :pass : :fail, isempty(problems) ? "" : "$why: $(list_problems(problems))")
        verdict("all signed", unsigned, "unsigned")
        verdict("all with a secure timestamp", no_timestamp, "without")
        if selfsigned
            check!(section, "all with a Developer ID Application certificate", :assumed, "self-signed")
        else
            verdict("all with a Developer ID Application certificate", not_developer_id, "signed otherwise")
        end
        verdict("hardened runtime on executables", no_runtime, "without")
        if get_task_allow && !isempty(task_allow)
            check!(section, "no get-task-allow entitlement", :warn,
                   "requested by $(list_problems(task_allow)); the notary service refuses it")
        else
            verdict("no get-task-allow entitlement", task_allow, "requested by")
        end
        verdict("SDK macOS 10.9 or later", old_sdk, "older")
        isempty(no_sdk) || check!(section, "SDK recorded", :warn, "none in $(list_problems(no_sdk)); the notary service may reject them")

        section = "Gatekeeper"
        header("Asking Gatekeeper")
        r = tool(`spctl --assess --type execute -vv $app`; verbose)
        source = match(r"source=(.*)", r.output)
        source = isnothing(source) ? "no source given" : strip(source[1])
        if selfsigned
            check!(section, "application", :assumed, "self-signed, so Gatekeeper's verdict ($source) does not count")
        elseif notarized
            ok = r.ok && occursin("Notarized Developer ID", source)
            check!(section, "application", ok ? :pass : :fail, ok ? "accepted, $source" : "not accepted as notarized: $source")
        else
            ok = occursin("Unnotarized Developer ID", source) || r.ok
            check!(section, "application", ok ? :pass : :fail, ok ? "$source, as expected before notarization" : "rejected: $source")
        end
        if image_signature.signed && !selfsigned
            r = tool(`spctl --assess --type open --context context:primary-signature -vv $dmg`; verbose)
            source = match(r"source=(.*)", r.output)
            source = isnothing(source) ? "no source given" : strip(source[1])
            ok = notarized ? r.ok && occursin("Notarized Developer ID", source) : occursin("Developer ID", source)
            check!(section, "disk image", ok ? :pass : :fail, source)
        end

        section = "Notary preflight"
        if isnothing(Sys.which("syspolicy_check"))
            check!(section, "syspolicy_check", :warn, "not available; it comes with macOS 14 and later")
        else
            mode = notarized ? "distribution" : "notary-submission"
            header("Running syspolicy_check $mode")
            r = tool(`syspolicy_check $mode $app --verbose`; verbose)
            if r.ok
                check!(section, "syspolicy_check $mode", :pass)
            elseif selfsigned
                check!(section, "syspolicy_check $mode", :warn, "failed, as it does for a self-signed certificate; see its output for other problems")
            else
                check!(section, "syspolicy_check $mode", :fail, "see its output")
            end
        end

        if notarized
            section = "Notarization ticket"
            header("Validating the stapled tickets")
            r = tool(`xcrun stapler validate $dmg`; verbose)
            check!(section, "disk image", r.ok ? :pass : :fail, r.ok ? "ticket stapled" : "no valid ticket stapled")
            r = tool(`xcrun stapler validate $app`; verbose)
            check!(section, "application", r.ok ? :pass : :warn,
                   r.ok ? "ticket stapled" : "no ticket stapled; once copied out of the image, its first launch needs Apple's servers")
        end
    end

    report = ValidationReport(dmg, checks)
    verbose && (println(); show(stdout, MIME"text/plain"(), report); println())

    if strict && !passed(report)
        failed = [check.section * ": " * check.name for check in checks if check.status == :fail]
        error("$dmg is not fit for notarization; failed checks:\n  " * join(failed, "\n  "))
    end
    return report
end

end # module Validation
