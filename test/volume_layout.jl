using Test
import AppBundler
using AppBundler: volume_layout, DMG, stage
import DmgPack
using DmgPack.DSStore: ViewConfig, DSStoreLayout
using DmgPack.DSStoreParser.MacAlias: target_path

const GTKAPP = joinpath(@__DIR__, "../examples/GtkApp")

function project_with(files::Pair...)
    dir = mktempdir()
    cp(GTKAPP, dir; force = true)
    for (path, contents) in files
        mkpath(dirname(joinpath(dir, path)))
        write(joinpath(dir, path), contents)
    end
    return dir
end

function staged_volume(dmg)
    root = mktempdir()
    stage(dmg, joinpath(root, "GtkApp.app"))
    AppBundler.stage_volume(dmg, root)
    return root
end

@testset "DS_Store.toml format" begin
    layout = volume_layout(Dict{String, Any}())
    @test layout.app_position == (161, 150)
    @test layout.applications_position == (432, 150)
    @test isnothing(layout.background)
    @test isempty(layout.icons)

    layout = volume_layout(Dict("app_position" => [10, 20], "applications_position" => false,
                               "icons" => Dict("README.txt" => [5, 6]),
                               "." => Dict("icvp" => Dict("iconSize" => 96.0))); background = "/meta/dmg/bg.tiff", icon = "/meta/dmg/v.icns")
    @test layout.app_position == (10, 20)
    @test isnothing(layout.applications_position)
    @test layout.background == "/meta/dmg/bg.tiff"
    @test layout.icon == "/meta/dmg/v.icns"
    @test layout.icons == ["README.txt" => (5, 6)]
    @test layout.view.iconSize == 96.0

    # Files that follow the .DS_Store structure: the name of the application is not used
    legacy = Dict("." => Dict("bwsp" => Dict("ShowSidebar" => false)),
                  "Applications" => Dict("Iloc" => [400, 100]),
                  "Some Name.app" => Dict("Iloc" => [100, 100]),
                  "Extras" => Dict("Iloc" => [250, 250]))
    layout = volume_layout(legacy)
    @test layout.app_position == (100, 100)
    @test layout.applications_position == (400, 100)
    @test layout.icons == ["Extras" => (250, 250)]
    @test !layout.view.ShowSidebar

    @test_throws ArgumentError volume_layout(Dict("app_position" => [1, 2, 3]))
    @test_throws ArgumentError volume_layout(Dict("unknown" => 1))

    # A backgroundType among the view options is not used: the background is the picture
    @test volume_layout(Dict("." => Dict("icvp" => Dict("backgroundType" => 0)))).view == ViewConfig()
    @test_logs (:warn, r"plain color") volume_layout(Dict("." => Dict("icvp" => Dict("backgroundType" => 1))))

    # The picture and the volume icon are project files, not keys
    @test_throws r"meta/dmg/background.tiff" volume_layout(Dict("background" => "bg.png"))
    @test_throws r"meta/dmg/volume.icns" volume_layout(Dict("volume_icon" => true))
end

@testset "Volume icon" begin
    hfsplus = DmgPack.HFSPlusBackend()

    # By default the application's icon, staged with the hfsplus backend
    root = staged_volume(DMG(GTKAPP; arch = :x86_64, backend = hfsplus))
    @test read(joinpath(root, ".VolumeIcon.icns")) == read(joinpath(root, "GtkApp.app/Contents/Resources/icon.icns"))

    # Not with xorriso, which cannot mark it for Finder, nor when the preference is off
    @test !ispath(joinpath(staged_volume(DMG(GTKAPP; arch = :x86_64, backend = DmgPack.XorrisoBackend(; hfsplus = true))), ".VolumeIcon.icns"))
    dmg = DMG(GTKAPP; arch = :x86_64, backend = hfsplus,
              preferences = AppBundler.project_preferences(GTKAPP; defines = ["dmg.volume_icon" => false]))
    @test isnothing(dmg.volume_icon)
    @test !ispath(joinpath(staged_volume(dmg), ".VolumeIcon.icns"))

    # The project's own meta/dmg/volume.icns
    dir = project_with("meta/dmg/volume.icns" => "own volume icon")
    dmg = DMG(dir; arch = :x86_64, backend = hfsplus)
    @test dmg.volume_icon == joinpath(dir, "meta/dmg/volume.icns")
    @test read(joinpath(staged_volume(dmg), ".VolumeIcon.icns"), String) == "own volume icon"

    # The project's own meta/dmg/icon.icns, for both
    dir = project_with("meta/dmg/icon.icns" => "own app icon")
    root = staged_volume(DMG(dir; arch = :x86_64, backend = hfsplus))
    @test read(joinpath(root, ".VolumeIcon.icns"), String) == "own app icon"
end

@testset "Background picture" begin
    @test isnothing(DMG(GTKAPP; arch = :x86_64).background)
    @test !ispath(joinpath(staged_volume(DMG(GTKAPP; arch = :x86_64)), ".background"))

    dir = project_with("meta/dmg/background.tiff" => "not really a picture")
    dmg = DMG(dir; arch = :x86_64, app_display_name = "Gtk Demo")
    @test dmg.background == joinpath(dir, "meta/dmg/background.tiff")

    root = staged_volume(dmg)
    @test read(joinpath(root, ".background/background.tiff"), String) == "not really a picture"
    alias = read(joinpath(root, ".DS_Store"), DSStoreLayout).backgroundImageAlias
    @test target_path(alias) == "/Volumes/Gtk Demo Installer/.background/background.tiff"

    # With a ready-made DS_Store the picture and the link are staged and the file is copied as is
    finder = joinpath(pkgdir(DmgPack), "test/dsstoreparser/fixtures/claude-dmg.DS_Store")
    dir = project_with("meta/dmg/background.tiff" => "not really a picture", "meta/dmg/DS_Store" => read(finder))
    root = staged_volume(DMG(dir; arch = :x86_64))
    @test read(joinpath(root, ".DS_Store")) == read(finder)
    @test isfile(joinpath(root, ".background/background.tiff"))
    @test islink(joinpath(root, "Applications"))
end
