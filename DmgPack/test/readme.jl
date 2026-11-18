# The example of README.md, its first Julia code block, runs as written: in a temporary folder that
# holds the files it names, with `info_plist` defined. It signs with a time stamp from Apple's
# server, so it needs a network connection.

import DmgPack
using Test

const README = joinpath(pkgdir(DmgPack), "README.md")

const INFO_PLIST = """
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>MyApp</string>
    <key>CFBundleExecutable</key>
    <string>myapp</string>
    <key>CFBundleIdentifier</key>
    <string>org.example.myapp</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
</dict>
</plist>
"""

example = match(r"```julia\n(.*?)```"s, read(README, String))[1]

dir = mktempdir()
cp(joinpath(pkgdir(DmgPack.IconTools), "assets/icon.svg"), joinpath(dir, "icon.svg"))
# DmgPack copies the background picture without reading it, so its own PNG stands in for the TIFF
cp(joinpath(pkgdir(DmgPack), "assets/background.png"), joinpath(dir, "background.tiff"))

sandbox = Module(:ReadmeExample)
Core.eval(sandbox, :(const info_plist = $INFO_PLIST))
result = cd(dir) do
    include_string(sandbox, example, README)
end

@test isfile(joinpath(dir, "MyApp.dmg"))
@test result.volume_name == "MyApp Installer"
