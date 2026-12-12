# Manual integration test: the Finder layout of a disk image.
#
# Builds `MyApp.dmg` with the installer window of the Claude desktop app's disk image: the same
# view options and icon positions as its `.DS_Store` (test/dsstoreparser/fixtures/claude-dmg.DS_Store),
# spelled out below. It uses its own background picture of the same size, drawn as an SVG
# (assets/background.svg) and converted to a TIFF with a 1× and a 2× representation, and the
# IconTools example icon for the application and the volume. The window is not spelled
# out: VolumeLayout sizes it to the picture and centres it where Claude's window is centred, which
# gives Claude's WindowBounds. On macOS, the built image is checked with `DmgPack.validate`, then
# opened in Finder for a look.
#
# The application is a real launcher: the native stub from `launcher_stub` in Contents/MacOS, for
# the machine the script runs on, starts the bash script Contents/Libraries/main, which shows a
# dialog. The bundle is signed with a throwaway self-signed certificate, since macOS on Apple
# Silicon does not run unsigned code; on macOS the signature gets a secure timestamp from Apple's
# time-stamp server, as validation requires, so it needs a network connection.
#
#     julia --project=DmgPack DmgPack/test/manual/demo.jl [output.dmg] [background]
#
# `background` replaces the picture, e.g. /Volumes/Claude/.background/background.tiff when the
# Claude image is mounted, to compare the two windows side by side. A .png or .svg picture is
# converted to a TIFF with a 1× and a 2× representation (a PNG has a 2× one only when saved at
# 144 dpi), as the default SVG is; look at the window on a Retina display for the 2× one and on an
# external 1× display for the 1× one. The window takes the picture's size in points and keeps its
# centre.
#
# What to look for in Finder:
# - the window opens at the bounds printed by the script, (100, 100), 654 × 444 points for the
#   default picture, without toolbar, sidebar or status bar
# - the background fills the window exactly, with no margin or scroll bar, and the arrow between
#   the two icons; the text and the arrow are sharp on a Retina display
# - MyApp (left) and Applications (right) at the ends of the arrow, as 140 pt icons with 12 pt labels
# - the mounted disk shows the application's icon on the desktop and in the Finder sidebar
# - the window title is the volume name, "MyApp"
# - double-clicking MyApp (or dragging it to Applications and opening it there) shows a dialog
#   "MyApp launched" with the application's icon and the path it was started from. The image is
#   not notarized, so if it was downloaded rather than built on this Mac, open the app with
#   right-click > Open the first time.

using DmgPack
import DmgPack: stage, sign, pack, validate, HFSPlusBackend
import IconTools

const DMGPACK = pkgdir(DmgPack)

# Contents/Libraries/main, started by the launcher stub in Contents/MacOS. Finder starts it
# without arguments; any arguments given on the command line are listed in the dialog.
const MAIN = raw"""
#!/bin/bash
CONTENTS="$(cd "$(dirname "$0")/.." && pwd)"
APP="$(dirname "$CONTENTS")"

osascript -e 'on run argv' \
          -e 'set message to "MyApp launched." & return & return & "The launcher in Contents/MacOS started Contents/Libraries/main of" & return & item 1 of argv' \
          -e 'set AppleScript'"'"'s text item delimiters to " "' \
          -e 'if (count of argv) > 2 then set message to message & return & return & "Arguments: " & (items 3 thru -1 of argv as text)' \
          -e 'display dialog message with title "MyApp" buttons {"OK"} default button "OK" with icon (POSIX file (item 2 of argv))' \
          -e 'end run' \
          "$APP" "$CONTENTS/Resources/icon.icns" "$@" > /dev/null
"""


# Install the application's files into a staged bundle
function install_app(app_stage)
    mkpath(joinpath(app_stage, "Contents/Libraries"))
    main = joinpath(app_stage, "Contents/Libraries/main")
    write(main, MAIN)
    chmod(main, 0o755)
end

destination = length(ARGS) >= 1 ? abspath(ARGS[1]) : joinpath(mktempdir(), "MyApp.dmg")
background = length(ARGS) >= 2 ? abspath(ARGS[2]) : joinpath(DMGPACK, "assets/background.svg")
icon = joinpath(pkgdir(IconTools), "assets/icon.png")

# Claude's window is (100, 100, 654, 444): a 654 × 422 point picture, a 22 point title bar, and
# its centre at (100 + 654 ÷ 2, 100 + 444 ÷ 2). Its view options follow, spelled out (the other
# ViewConfig defaults match it too)
layout = VolumeLayout(; background, icon, window_center = (427, 322),
                      app_position = (197, 195), applications_position = (473, 195),
                      ShowSidebar = true, ContainerShowSidebar = true, SidebarWidth = 0,
                      ShowToolbar = false, ShowTabView = false, ShowStatusBar = false, ShowPathbar = false,
                      iconSize = 140, textSize = 12, labelOnBottom = true, showIconPreview = true,
                      arrangeBy = "none", gridSpacing = 100,
                      icvl = nothing)        # the Claude .DS_Store has no view style record
println("Window bounds: ", layout.view.WindowBounds, " for a ", IconTools.pointsize(background), " point background")

const INFO_PLIST = """
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>myapp</string>
    <key>CFBundleIconFile</key>
    <string>icon.icns</string>
    <key>CFBundleIdentifier</key>
    <string>org.appbundler.dmgpack.finderlayout</string>
    <key>CFBundleName</key>
    <string>MyApp</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
</dict>
</plist>
"""

root = mktempdir()
app = joinpath(root, "MyApp.app")

stage(AppLayout(; info_plist = INFO_PLIST, icon, launcher = DmgPack.Utils.launcher_stub(Sys.ARCH)), app)
install_app(app)

# Self-signed; with a secure timestamp on macOS, where the image is validated, offline elsewhere
sign(app, generate_signer(); timestamp = Sys.isapple())

stage(layout, root)

rm(destination; force = true)
pack(root, destination; volume_name = "MyApp", backend = HFSPlusBackend())

println("\nBuilt $destination")
if Sys.isapple()
    # The certificate is taken as a Developer ID one; the report is printed, and a failure is
    # reported here rather than thrown, so that the window can still be looked at
    report = validate(destination; selfsigned = true, strict = false)
    println(DmgPack.Validation.passed(report) ? "\nValidation passed." : "\nValidation FAILED; see the report above.")

    println("Opening it in Finder; compare the window with the checklist at the top of this file.")
    run(`open $destination`)

    # Without an output path the image is in a temporary folder, deleted when Julia exits; in a
    # script, keep it until the window has been looked at
    if !isinteractive()
        print("Press Enter when done.")
        readline()
    end
else
    println("Open it on a Mac and compare the window with the checklist at the top of this file.")
end
