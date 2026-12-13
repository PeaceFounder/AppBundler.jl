# DmgPack

Build macOS disk images (`.dmg`) on Linux, Windows, or macOS. No Xcode or `hdiutil` needed.

DmgPack offers tooling to stage a volume root that holds your app and to customize the installer's appearance. The `pack` command then turns the result into a `.dmg` using one of two backends: DMG/ISO, built with [xorriso](https://www.gnu.org/software/xorriso/), or DMG/HFS+, built with a pure-Julia writer that produces reproducible images. Apps are signed with [`rcodesign`](https://github.com/indygreg/apple-platform-rs), and images are compressed with [libdmg-hfsplus](https://github.com/planetbeing/libdmg-hfsplus).

## Example

```julia
using DmgPack
import DmgPack: stage, sign, pack, unpack

root = mktempdir()
app = joinpath(root, "MyApp.app")                 # the name the app is signed and packed under
signer = generate_signer()                        # a self-signed certificate, for testing

stage(AppLayout(; info_plist, icon = "icon.svg", launcher = DmgPack.Utils.launcher_stub(:aarch64)), app)
# ... install the application into app/Contents ...
sign(app, signer)

stage(VolumeLayout(; background = "background.svg", icon = "icon.svg"), root)   # the window fits the picture

pack(root, "MyApp.dmg"; volume_name = "MyApp Installer")

unpack("MyApp.dmg", mktempdir())                  # -> (; volume_name = "MyApp Installer")
```
`using DmgPack` exports the layout and signer types, along with `ViewConfig`, `generate_signer` and `launcher_stub`. The main functions `stage`, `pack`, `unpack`, `sign` and `validate` are public but not exported, so call them with the module prefix, e.g. `DmgPack.pack`. The same goes for the image backends, `DmgPack.HFSPlusBackend` and `DmgPack.XorrisoBackend`, and `pack` uses `HFSPlusBackend()` by default.

## Layouts and staging

- `AppLayout(; info_plist, icon, launcher)`: the files that make a directory an application bundle: `Contents/Info.plist`, `Contents/Resources/icon.icns`, and the launcher at `Contents/MacOS/<CFBundleExecutable>`.
- Icons: wherever an icon is accepted, it is a path. A `.png` or `.svg` picture is converted to `.icns`; a ready-made `.icns` is copied as it is.
- `stage(layout::AppLayout, app)`: write the bundle skeleton into the directory `app`, e.g. `root/MyApp.app`.
- `VolumeLayout(; ...)`: the installer window, see [the next section](#the-installer-window-volumelayout).
- `stage(layout::VolumeLayout, root; bundle_name, volume_name)`: write the `Applications` link, `.background/`, `.VolumeIcon.icns` and `.DS_Store` into `root`. The bundle name is read from the one `*.app` in `root`, and the volume name defaults to the bundle name without `.app`.

## The installer window: `VolumeLayout`

```julia
VolumeLayout(; background = nothing, window_size = <size of background>, window_position = (200, 120),
             app_position = (161, 150), applications_position = (432, 150), icons = [], icon = nothing,
             view_options...)
```

A `VolumeLayout` describes how Finder shows the volume root when the image is opened. It names neither the application nor the volume: `stage` reads the bundle name from the volume root and takes the volume name as a keyword. All sizes and positions are in points.

- `background`: path of a picture shown behind the icons, or `nothing` for none. A `.png` or `.svg` picture is converted to a `.tiff` with a 1× and a 2× representation, so that it is sharp on Retina displays; any other file, such as a ready-made `.tiff`, is copied as it is. The picture is shown at its size in points: an SVG at one CSS pixel per point, a PNG at its size in pixels times 72 / dpi, so a 2× export is saved at 144 dpi. Finder shows no background from a picture with an alpha channel, so transparent parts of a converted picture are filled with the window's background colour (the `backgroundColor*` view options, white by default).
- `window_size`: `(width, height)` of the window's icon area, the area the icon positions are measured in. It defaults to the size of `background`, so that the picture fills the window, and to `(600, 338)` without one. A picture whose size cannot be read, such as a `.jpg`, needs it given.
- `window_position`: `(x, y)` of the window's lower left corner on the screen, measured from the lower left corner of the screen, so y runs from bottom to top. The default is `(200, 120)`. Finder offers no way to centre a window on the screen; it only moves a window onto the display when it would be off it, so `(0, 100000)` puts the window at the top left.
- `app_position`: `(x, y)` of the application's icon in the window.
- `applications_position`: `(x, y)` of the `Applications` link the application is dragged onto; `nothing` leaves the link out.
- `icons`: `name => (x, y)` for any other item placed in the volume root, such as a README.
- `icon`: the volume's icon, shown for the mounted disk on the desktop and in Finder's sidebar: a `.png` or `.svg` picture, converted to `.icns`, or a ready-made `.icns`; `nothing` for the default disk icon. macOS shows it only when the volume is flagged as having a custom icon, which `HFSPlusBackend` does and `XorrisoBackend` cannot.
- `view_options...`: every other keyword is a window or icon view option, passed on to `ViewConfig` under the name of its key in the `.DS_Store`. A misspelled name is an error. The options, with their defaults:

  | Option | Default | |
  |---|---|---|
  | `iconSize`, `textSize` | `140`, `12` | size of the icons and of their labels |
  | `labelOnBottom` | `true` | labels below the icons rather than beside them |
  | `showIconPreview`, `showItemInfo` | `true`, `false` | thumbnails of the files' contents; item details under the labels |
  | `backgroundColorRed`, `backgroundColorGreen`, `backgroundColorBlue` | `1.0` each | window colour, also behind transparent parts of a converted picture; 0.0 to 1.0 |
  | `WindowBounds` | worked out | `(x, y, width, height)` of the whole window |

`WindowBounds` is worked out from `window_size` and `window_position`: the 22-point title bar is added to the height and, when the sidebar is shown, `SidebarWidth` to the width, and the window's lower left corner is put at `window_position`. Toolbar, tab, status and path bars, when shown, take height that is not added, so the icon area comes out smaller than `window_size`; showing them gives a warning. Given as a view option, `WindowBounds` is used as it is, the title bar included, and `window_size` and `window_position` are not looked at.

```julia
# The installer window of a 654 × 422 point picture at (100, 100): WindowBounds (100, 100, 654, 444)
VolumeLayout(; background = "background.svg", icon = "icon.svg", window_position = (100, 100),
             app_position = (197, 195), applications_position = (473, 195),
             iconSize = 128, textSize = 13)

# Bounds given as they are
VolumeLayout(; background = "background.tiff", WindowBounds = (100, 100, 654, 444))
```

## Images

- `pack(root, destination; volume_name, compression = :lzma, backend = HFSPlusBackend())`: build the disk image from a volume root. `volume_name` defaults to the bundle name, and `compression` is one of `:lzma`, `:bzip2`, `:zlib` and `:lzfse`.
- `unpack(source, destination) -> (; volume_name)`: extract an image into a volume root that `pack` accepts again. Permissions and symbolic links are preserved.
- `ImageBackend`, with two implementations:
  - `HFSPlusBackend(; free_space, blocksize, uid, gid, timestamp, uuid, normalize_modes = true)`, the default: an HFS+ volume built in Julia. It records permissions `755` for folders, symbolic links and executable files and `644` for other files, so that the image does not depend on the umask or on the system the volume root was staged on; `normalize_modes = false` keeps the staged permissions. With `timestamp` and `uuid` fixed, the image is reproducible byte for byte. It marks a volume icon so Finder shows it.
  - `XorrisoBackend(; hfsplus = false)`: an ISO 9660 image built by xorriso, optionally with an HFS+ tree (`hfsplus = true`). Volume names are limited to 32 characters, and the volume icon cannot be shown. `unpack` reads only HFS+ volumes, so it can't open a plain ISO image.

## Signing

- `generate_signer(; path, person_name, country, validity_days, force = true) -> PfxSigner`: a self-signed certificate with a random password, for testing.
- `PfxSigner(path, password)`: a signer from a PKCS #12 certificate, such as a Developer ID Application certificate.
- `sign(path, signer; entitlements, shallow_signing = false, hardened_runtime = true, timestamp = true)`: sign a bundle with `rcodesign`. The defaults are what notarization requires: all nested code signed, the hardened runtime on, and a time stamp from Apple's server.

  ```julia
  sign(app, signer)                                    # for distribution: deep, hardened, time-stamped
  sign(app, signer; shallow_signing = true)            # the bundle only: faster, for local test builds
  sign(app, signer; shallow_signing = true, timestamp = false)   # ... and offline
  ```

  Shallow signing is also the fallback when deep signing fails with `rcodesign`, which happens with some large applications; such a bundle runs locally but is rejected by the notary service.
- `launcher_stub(arch)`: path of the native launcher for `:aarch64` or `:x86_64`. It starts the executable script `Contents/Libraries/main`. macOS signs and runs only native executables, so this stub, not a script, has to be the bundle's executable.
- `validate(dmg; selfsigned = false, get_task_allow = false, notarized = false, strict = true, verbose = true) -> ValidationReport`: check, on macOS and with Apple's tools, that an image is fit for notarization. It verifies the image, mounts it and checks its layout, then checks the application's signature and every Mach-O file in it: a secure timestamp, a Developer ID Application certificate, the hardened runtime and no `get-task-allow` entitlement on executables, and an SDK of macOS 10.9 or later. Last come Gatekeeper's verdict and `syspolicy_check notary-submission`. With `notarized = true`, it also checks that Gatekeeper accepts the image as notarized and that the ticket is stapled. Every check runs and prints what it ran; with `strict`, a failure throws at the end. It lives in the module `DmgPack.Validation`, along with the report's types: `ValidationReport`, `Check` and `passed(report)`.

  ```julia
  validate("MyApp.dmg")                       # signed with a Developer ID Application certificate
  validate("MyApp.dmg"; selfsigned = true)    # signed with generate_signer(): the certificate is taken as approved
  validate("MyApp.dmg"; get_task_allow = true)   # a debug build: its get-task-allow entitlement only warns
  validate("MyApp.dmg"; notarized = true)     # after notarization and stapling
  ```

## Tests

`Pkg.test()` runs the parser, layout, HFS+ and packing tests on any platform; the signing test needs the launcher artifact installed by `Pkg.build("DmgPack")`.

`test/manual/demo.jl` builds an image with the installer window of a real application and checks it against that application's `.DS_Store`. On macOS it opens the image in Finder, with a checklist of what to look for. The application it builds shows a dialog when launched.

```
julia --project=DmgPack DmgPack/test/manual/demo.jl [output.dmg]
```
