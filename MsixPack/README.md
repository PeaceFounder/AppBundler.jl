# MsixPack

Build Windows app packages (`.msix`) on Linux, macOS, or Windows. No Windows SDK or `MakeAppx` needed.

MsixPack offers tooling to stage a package root that holds your app, its manifest and its icons. The `pack` command then turns the result into an `.msix` with [makemsix](https://github.com/microsoft/msix-packaging), and `sign` signs it with [osslsigncode](https://github.com/mtrojnar/osslsigncode). Self-signed packages are installed with the bundled `bootstrap.ps1`, which trusts the certificate before handing the package to Windows.

## Example

```julia
import MsixPack
import MsixPack: MSIXLayout, stage, pack, sign, unpack, generate_signer, subject

signer = generate_signer()                        # a self-signed certificate, for testing

root = mktempdir()
# manifest: the text of AppxManifest.xml, with <Identity Publisher="$(subject(signer))" .../>
stage(MSIXLayout(; manifest, assets = "icon.svg"), root)
# ... install the application into root: the executable the manifest names, and its files ...

pack(root, "MyApp.msix")
sign("MyApp.msix", signer)

unpack("MyApp.msix", mktempdir())
```

MsixPack exports nothing, so import the names you use or call them with the module prefix, e.g. `MsixPack.pack`.

## Layouts and staging

- `MSIXLayout(; manifest, assets, store_icon_plate = "#f3f3f3", resources_pri, installer_data)`: the files that make a directory a package root:
  - `manifest`: the contents of `AppxManifest.xml`;
  - `assets`: a path. A directory is a prepared `Assets/`, copied as it is; a `.png` or `.svg` file is the icon from which the full set of MSIX icons is generated (tiles, store logo, splash screen and scaled variants). Defaults to the IconTools example icon;
  - `store_icon_plate`: the background of the generated store logo, which App Installer shows. Unused for a prepared directory;
  - `resources_pri`: a `resources.pri` copied verbatim, which maps the asset names used in the manifest (e.g. `Assets\Square44x44Logo.png`) to their scaled variants. Defaults to the one in `assets/`, which fits the generated assets;
  - `installer_data`: optional contents of `Msix.AppInstaller.Data/MSIXAppInstallerData.xml`, which brands the App Installer window.
- `stage(layout::MSIXLayout, root)`: write `AppxManifest.xml`, `Assets/`, `resources.pri` and the App Installer data into `root`. The application itself is then installed into `root` by the caller.

## Packages

- `pack(root, destination; publisher = nothing)`: build the `.msix` from a package root. With `publisher`, the `Publisher` attribute in the staged `AppxManifest.xml` is replaced first.
- `unpack(source, destination)`: extract a package into a directory. `destination` is removed first.

## Signing

- `generate_signer(; path = tempname(), publisher = "O=AppBundler, C=XX, CN=AppBundler", validity_days = 365) -> PfxSigner`: a self-signed code-signing certificate with a random password, for testing.
- `PfxSigner(path, publisher, password)`: a signer from a PKCS #12 certificate, with its subject as `publisher`.
- `subject(signer)`: the publisher to put in the manifest's `<Identity Publisher="...">`. Windows installs a package only when it matches the subject of the certificate that signed it.
- `sign(msix, signer)`: sign a package in place with `osslsigncode`.

## Installing self-signed packages

Windows installs a package only when its certificate is trusted. `assets/bootstrap.ps1` reads the certificate out of the package, adds it to `LocalMachine\TrustedPeople` (asking for elevation only when it is not there yet), and installs the package:

```powershell
powershell -ExecutionPolicy Bypass -File bootstrap.ps1 MyApp.msix           # App Installer, returns once it is launched
powershell -ExecutionPolicy Bypass -File bootstrap.ps1 MyApp.msix -Wait     # App Installer, returns once the package is registered
powershell -ExecutionPolicy Bypass -File bootstrap.ps1 MyApp.msix -Console  # Add-AppxPackage, in the console
```

From Julia on Windows, `MsixPack.Utils.install(msix; console = false, wait = false)` runs the same script.

## Third-party binaries

`deps/build.jl` downloads the Windows binaries that MsixPack puts into packages and installers: the [LZMA SDK](https://github.com/ip7z/7zip/releases), for the 7-Zip installer module `7zSD.sfx`, and Microsoft's Package Support Framework, from NuGet, for `PsfLauncher64.exe`. Each download is checked against a pinned SHA-256, and the files used are extracted into a scratch space, `MsixPack.Utils.build_dir()`. It runs when MsixPack is added; for a checkout, or after changing a version in `deps/build.jl`, run `Pkg.build("MsixPack")`. `Downloads`, `SHA` and `TOML` are needed only there, as the `build` target in `Project.toml`.

## Utilities

`MsixPack.Utils` holds helpers that sit around the core API:

- `install_launcher_stub(root, cmd::Cmd; id, working_directory = cmd.dir)`: make `PsfLauncher64.exe` from Microsoft's [Package Support Framework](https://github.com/microsoft/MSIX-PackageSupportFramework) the entry point that starts `cmd`. Its first element is the executable, relative to the package root or a full path, and the rest are its arguments; PSF expands environment variables and `%MsixPackageRoot%` in both, e.g. ``install_launcher_stub(root, `$(Utils.POWERSHELL) -File %MsixPackageRoot%\\main.ps1`; id = "MyApp")``. The PSF binaries come from `deps/build.jl`; `id` must match the manifest's `<Application Id>`, whose `Executable` is `PsfLauncher64.exe`.
- `install(msix; console = false, wait = false)`: on Windows, install a package with `bootstrap.ps1`.
- `validate(msix) -> (; name, publisher, version)`: on Windows, install a signed package and remove it again, with its certificate trusted in `LocalMachine\TrustedPeople` meanwhile (`assets/validate.ps1`, as an administrator). Throws when Windows refuses the package.
- `msix2exe(msix, exe; windowed = false, title = "Installer", force = false)`: wrap a package and `bootstrap.ps1` into a self-extracting 7-Zip installer. The SFX module is `7zSD.sfx` from the LZMA SDK, from `deps/build.jl`.
- `ensure_windows_compatability(dir; ...)`: check that the file names in a package root are valid on Windows.

## Tests

`test/runtests.jl` runs on Linux, macOS and Windows; run `Pkg.build("MsixPack")` first, for the binaries from `deps/build.jl`. `test/pack.jl` stages a package as the demo below does, checks its paths for Windows and switches the launcher's subsystem, then packs, signs and unpacks it and verifies the signature with `osslsigncode`. On Windows it also installs and removes the package with `validate`. Last, it wraps the package into an installer with `msix2exe`. `test/readme.jl` runs the example above.

`test/manual/demo.jl` builds a package with the API above, numbered with a build counter so that each build installs as an update, and on Windows installs it with `bootstrap.ps1` through App Installer, with a checklist of what to look for. Its entry point is `PsfLauncher64.exe` from Microsoft's [Package Support Framework](https://github.com/microsoft/MSIX-PackageSupportFramework), which starts the system's PowerShell in the package with a script that prints where it runs from and the package's identity.

```
julia --project=MsixPack MsixPack/test/manual/demo.jl [MyApp.msix]
```
