# DmgPack

Build macOS disk images (`.dmg`) on Linux, Windows, or macOS. No Xcode or `hdiutil` needed.

DmgPack offers tooling to stage a volume root that holds your app and to customize the installer's appearance. The `pack` command then turns the result into a `.dmg` using one of two backends: DMG/ISO, built with [xorriso](https://www.gnu.org/software/xorriso/), or DMG/HFS+, built with a pure-Julia writer that produces reproducible images. Apps are signed with [`rcodesign`](https://github.com/indygreg/apple-platform-rs), and images are compressed with [libdmg-hfsplus](https://github.com/planetbeing/libdmg-hfsplus).

## Example

```julia
using DmgPack
import DmgPack: stage, sign, pack, unpack

root = mktempdir()
app = joinpath(root, "MyApp.app")                 # the name the app is signed and packed under

stage(AppLayout(; info_plist, icon = "icon.svg", launcher = DmgPack.Utils.launcher_stub(:aarch64)), app)
# ... install the application into app/Contents ...
sign(app, generate_signer())

stage(VolumeLayout(; background = "background.svg", icon = "icon.svg"), root)   # the window fits the picture

pack(root, "MyApp.dmg"; volume_name = "MyApp Installer")

unpack("MyApp.dmg", mktempdir())                  # -> (; volume_name = "MyApp Installer")
```
`using DmgPack` exports the layout and signer types, along with `ViewConfig`, `generate_signer` and `launcher_stub`. The main functions `stage`, `pack`, `unpack`, `sign` and `validate` are public but not exported, so call them with the module prefix, e.g. `DmgPack.pack`. The same goes for the image backends, `DmgPack.HFSPlusBackend` and `DmgPack.XorrisoBackend`, and `pack` uses `HFSPlusBackend()` by default.

## Layouts and staging

- `AppLayout(; info_plist, icon, launcher)`: the files that make a directory an application bundle: `Contents/Info.plist`, `Contents/Resources/icon.icns`, and the launcher at `Contents/MacOS/<CFBundleExecutable>`.
- Icons: wherever an icon is accepted, it is a path. A `.png` or `.svg` picture is converted to `.icns`; a ready-made `.icns` is copied as it is.
- `stage(layout::AppLayout, app)`: write the bundle skeleton into the directory `app`, e.g. `root/MyApp.app`.
- `VolumeLayout(; background, window_size, window_center, app_position, applications_position, icons, icon, view_options...)`: the installer window, consisting of:
  - the size of the window's icon area in points (`window_size`), by default the size of the background picture, so that the picture fills the window, and the centre of the window on the screen (`window_center`, by default `(640, 400)`). They give the window's `WindowBounds`, with the title bar and a shown sidebar added, unless `WindowBounds` is given as a view option;
  - a background picture (`background`): a `.png` or `.svg` picture is converted to a `.tiff` with a 1× and a 2× representation for Retina displays, any other file is copied as it is. It is shown at its size in points, which for a PNG is its size in pixels times 72 / dpi, so a 2× export is saved at 144 dpi;
  - positions of the application, of the `Applications` link and of further items (`icons`);
  - a volume icon (`icon`);
  - window and icon view options, given as further keywords named after the `ViewConfig` fields, e.g. `iconSize = 128`.
- `stage(layout::VolumeLayout, root; bundle_name, volume_name)`: write the `Applications` link, `.background/`, `.VolumeIcon.icns` and `.DS_Store` into `root`. The bundle name is read from the one `*.app` in `root`, and the volume name defaults to the bundle name without `.app`.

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

## `DmgPack.DSStore`: Finder layouts

- `DSStoreLayout(icons, view = ViewConfig(); backgroundImageAlias = nothing)`: how Finder presents a folder, holding:
  - the view options;
  - an icon position for each `name => (x, y)`;
  - the alias of the background picture.

  It is read and written with Julia's `read(path, DSStoreLayout)` and `write(path, layout)`, on paths or IO.
- `ViewConfig(; kwargs...)`: window and icon view options. Field names are the `.DS_Store` plist keys, e.g. `WindowBounds`, `iconSize` and `textSize`. Also exported by `DmgPack`, since `VolumeLayout` takes it.
- `background_alias(volume_name, image_path; kwargs...)`: the alias through which Finder finds a background picture on a given volume.
- `bind_volume(alias_or_layout, volume_name)`: the same alias, or layout, pointed at another volume.
- `read_dsstore(path)` and `write_dsstore(path, records)`: the raw records of a `.DS_Store`, for anything the layout does not cover. Lower still, `DmgPack.DSStoreParser` reads and writes the file format, binary property lists and Mac aliases.

Other names in the module, such as `materialize_dsstore`, `find_bundle`, `clean_app_stage` and `check_volume_name`, are internal and may change.

## Tests

`Pkg.test()` runs the parser, layout, HFS+ and packing tests on any platform; the signing test needs the launcher artifact installed by `Pkg.build("DmgPack")`.

`test/manual/demo.jl` builds an image with the installer window of a real application and checks it against that application's `.DS_Store`. On macOS it opens the image in Finder, with a checklist of what to look for. The application it builds shows a dialog when launched.

```
julia --project=DmgPack DmgPack/test/manual/demo.jl [output.dmg] [background]
```
