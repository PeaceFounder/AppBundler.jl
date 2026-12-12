# Disk images built without signing are reproducible: the same volume gives the same bytes, however
# often, from whichever copy and on whichever machine it is packed, once the backend's two varying
# inputs are fixed: the dates (`timestamp`) and the volume identifier (`uuid`).

import DmgPack
using DmgPack: AppLayout, VolumeLayout, stage, pack, unpack, HFSPlusBackend
using Dates
using SHA
using Test

const ICON = joinpath(pkgdir(DmgPack.IconTools), "assets/icon.png")

# The background, without text: text is drawn with the fonts installed, which differ between
# machines. Only rectangles on whole points, which fill whole pixels at every scale, so that no
# anti-aliased edge depends on the renderer either.
const BACKGROUND = joinpath(mktempdir(), "background.svg")
write(BACKGROUND, """
<svg xmlns="http://www.w3.org/2000/svg" width="654" height="422" viewBox="0 0 654 422">
  <rect width="654" height="422" fill="#f4f5f7"/>
  <rect x="227" y="46" width="200" height="24" fill="#282c34"/>
  <rect x="262" y="86" width="130" height="10" fill="#5d646f"/>
  <rect x="306" y="194" width="38" height="2" fill="#808691"/>
  <rect x="343" y="189" width="11" height="12" fill="#808691"/>
</svg>
""")
const UUID = UInt64(0x0123456789abcdef)
const TIMESTAMP = DateTime(2024, 1, 1)
const FIXED = HFSPlusBackend(; uuid = UUID, timestamp = TIMESTAMP)

# SHA-256 of the image below. `Base.hash` would not do: for a long array it looks at a sample of the
# elements only, and its values change between Julia versions. The image depends on the versions of
# the tools (the launcher stub, icon conversion, compression); update this when one of those changes
# on purpose. It does not depend on the umask or on the system, as HFSPlusBackend normalizes modes.
const IMAGE_SHA256 = "516f774a705e362df0a5c87593997b5452aa83056de17a5f3d42c111cf68acd6"

const INFO_PLIST = """
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>myapp</string>
    <key>CFBundleIdentifier</key>
    <string>org.example.myapp</string>
</dict>
</plist>
"""

# Install the application's files into a staged bundle
function install_app(app_stage)
    mkpath(joinpath(app_stage, "Contents/Libraries"))
    main = joinpath(app_stage, "Contents/Libraries/main")
    write(main, "#!/bin/sh\necho \"Hello World\"\n")
    chmod(main, 0o755)
end

root = mktempdir()
app_stage = joinpath(root, "MyApp.app")
stage(AppLayout(; info_plist = INFO_PLIST, icon = ICON, launcher = DmgPack.Utils.launcher_stub(:x86_64)), app_stage)
install_app(app_stage)
stage(VolumeLayout(; background = BACKGROUND, icon = ICON), root)

# SHA-256 of every staged file, to compare between machines when the image hash differs
println("SHA-256 of .background/background.tiff: ", bytes2hex(open(sha256, joinpath(root, ".background", "background.tiff"))))
for (dir, _, files) in walkdir(root), file in sort(files)
    path = joinpath(dir, file)
    islink(path) || println("  ", bytes2hex(open(sha256, path)), "  ", relpath(path, root))
end

@testset "Same volume, same image" begin
    dmg = joinpath(mktempdir(), "MyApp.dmg")
    pack(root, dmg; backend = FIXED)
    @test bytes2hex(open(sha256, dmg)) == IMAGE_SHA256
end
