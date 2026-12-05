# Disk images built without signing are reproducible: the same volume gives the same bytes, however
# often, from whichever copy and on whichever machine it is packed, once the backend's two varying
# inputs are fixed: the dates (`timestamp`) and the volume identifier (`uuid`).

import DmgPack
using DmgPack: AppLayout, VolumeLayout, stage, pack, unpack, HFSPlusBackend, launcher_stub
using Dates
using SHA
using Test

const ICON = joinpath(pkgdir(DmgPack.IconTools), "assets/icon.png")
const BACKGROUND = joinpath(pkgdir(DmgPack), "assets/background.png")
const UUID = UInt64(0x0123456789abcdef)
const TIMESTAMP = DateTime(2024, 1, 1)
const FIXED = HFSPlusBackend(; uuid = UUID, timestamp = TIMESTAMP)

# SHA-256 of the image below. `Base.hash` would not do: for a long array it looks at a sample of the
# elements only, and its values change between Julia versions. The image depends on the versions of
# the tools (the launcher stub, icon conversion, compression); update this when one of those changes
# on purpose. It does not depend on the umask or on the system, as HFSPlusBackend normalizes modes.
const IMAGE_SHA256 = "621485908d3fa29c3740c21b4929b5960df560e1f15ee9fd003dcae37e5fa390"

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

@testset "Same volume, same image" begin
    dmg = joinpath(mktempdir(), "MyApp.dmg")
    pack(root, dmg; backend = FIXED)
    @test bytes2hex(open(sha256, dmg)) == IMAGE_SHA256
end
