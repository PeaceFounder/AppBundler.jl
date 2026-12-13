import DmgPack
using DmgPack: VolumeLayout, stage
using DmgPack.DSStore: ViewConfig, DSStoreLayout, background_alias, bind_volume, read_dsstore, write_dsstore
import DmgPack.DSStore: records
using DmgPack.DSStoreParser.MacAlias: target_path
using Test

const FIXTURES = joinpath(@__DIR__, "dsstoreparser", "fixtures")

background(path) = read_dsstore(path)["."][:icvp]["backgroundImageAlias"]

@testset "ViewConfig" begin
    opts = ViewConfig(iconSize = 128)
    @test !hasfield(ViewConfig, :backgroundImage) && !hasfield(ViewConfig, :backgroundType)

    # The background is part of the layout as an alias, not of the view options
    entry = records(DSStoreLayout(["MyApp.app" => (1, 2)], opts))["."]
    @test entry[:icvl] == "icnv"
    @test entry[:bwsp]["WindowBounds"] == "{{200, 120}, {600, 360}}"   # always written, the default if none given
    @test ViewConfig().WindowBounds == VolumeLayout().view.WindowBounds    # as a VolumeLayout without a picture
    @test entry[:icvp]["backgroundType"] == 0
    @test !haskey(entry[:icvp], "backgroundImageAlias")
    @test ViewConfig(entry) == opts

    alias = background_alias("MyApp", "/.background/bg.png")
    entry = records(DSStoreLayout(["MyApp.app" => (1, 2)], opts; backgroundImageAlias = alias))["."]
    @test entry[:icvp]["backgroundType"] == 2
    @test entry[:icvp]["backgroundImageAlias"] === alias
    @test target_path(alias) == "/Volumes/MyApp/.background/bg.png"
    @test ViewConfig(entry) == opts                               # the same view options either way

    # A real file, which has no icvl record
    claude = read_dsstore(joinpath(FIXTURES, "claude-dmg.DS_Store"))
    opts = ViewConfig(claude["."])
    @test isnothing(opts.icvl)
    @test opts.WindowBounds == (100, 100, 654, 444)

    # String keys, as parsed from TOML
    opts = ViewConfig(Dict("bwsp" => Dict("WindowBounds" => "{ {200, 120}, {600, 360} }", "ShowSidebar" => false),
                           "icvp" => Dict("iconSize" => 180, "textSize" => 16.0)))
    @test opts.WindowBounds == (200, 120, 600, 360)
    @test opts.iconSize == 180.0
    @test opts.icvl == "icnv"
    @test ViewConfig(Dict("bwsp" => Dict("WindowBounds" => [1, 2, 3, 4]))).WindowBounds == (1, 2, 3, 4)
    @test_logs (:warn, r"unsupported") ViewConfig(Dict("bwsp" => Dict("PreviewPaneVisibility" => false)))
end

@testset "DSStoreLayout" begin
    opts = ViewConfig(iconSize = 96, ShowSidebar = false)
    icons = ["MyApp.app" => (161, 150), "Applications" => (432, 150)]
    alias = background_alias("MyApp", ".background/bg.png")
    layout = DSStoreLayout(icons, opts; backgroundImageAlias = alias)

    @test layout.view == opts
    @test layout.icons == sort(icons; by = first)                 # kept sorted by name
    @test layout.backgroundImageAlias == alias
    @test DSStoreLayout(reverse(icons), opts; backgroundImageAlias = alias) == layout
    @test hash(DSStoreLayout(reverse(icons), opts; backgroundImageAlias = alias)) == hash(layout)
    @test DSStoreLayout(icons).view == ViewConfig()
    @test isnothing(DSStoreLayout(icons).backgroundImageAlias)
    @test_throws ArgumentError DSStoreLayout(["." => (1, 2)])
    @test_throws ArgumentError DSStoreLayout(["A" => (1, 2, 3)])
    @test_throws ArgumentError DSStoreLayout(["A" => (1, 2), "A" => (3, 4)])

    # Raw records and back
    raw = records(layout)
    @test raw["MyApp.app"][:Iloc] == (161, 150)
    @test raw["."][:icvp]["backgroundImageAlias"] == alias
    @test DSStoreLayout(raw) == layout
    @test DSStoreLayout(Dict{String, Any}()).icons == []

    # Files, by path and by IO
    path = joinpath(mktempdir(), "DS_Store")
    write(path, layout)
    @test read(path, DSStoreLayout) == layout
    @test read_dsstore(path) == raw
    io = IOBuffer()
    @test write(io, layout) == filesize(path)
    seekstart(io)
    @test read(io, DSStoreLayout) == layout

    # A file written by Finder: other records are dropped
    finder = joinpath(FIXTURES, "claude-dmg.DS_Store")
    claude = read(finder, DSStoreLayout)
    @test target_path(claude.backgroundImageAlias) == "/Volumes/Claude/.background/background.tiff"
    @test Dict(claude.icons)["Applications"] == read_dsstore(finder)["Applications"][:Iloc]
    @test all(name -> name != ".", first.(claude.icons))
end

@testset "VolumeLayout with a background picture" begin
    # The picture is named by the layout alone; the view options do not know about it
    layout = VolumeLayout(; background = "/somewhere/picture.tiff", window_size = (654, 422), iconSize = 64)
    @test layout.background == "/somewhere/picture.tiff"
    @test layout.view.iconSize == 64

    # A ready-made TIFF keeps its name; PNG and SVG pictures are converted to TIFF
    @test DmgPack.background_path(layout) == ".background/picture.tiff"
    @test DmgPack.background_path(VolumeLayout(; background = "/somewhere/bg.svg", window_size = (100, 100))) == ".background/bg.tiff"
    @test DmgPack.background_path(VolumeLayout(; background = "/somewhere/bg.PNG", window_size = (100, 100))) == ".background/bg.tiff"
    @test DmgPack.background_path(VolumeLayout(; background = "/somewhere/bg.jpg", window_size = (100, 100))) == ".background/bg.jpg"

    # The .DS_Store written from the layout refers to the picture where it is staged
    path = joinpath(mktempdir(), "DS_Store")
    DmgPack.materialize_dsstore(layout, path; bundle_name = "MyApp.app", volume_name = "MyApp Installer")
    @test target_path(background(path)) == "/Volumes/MyApp Installer/.background/picture.tiff"
    @test read_dsstore(path)["."][:icvp]["backgroundType"] == 2
    @test read_dsstore(path)["."][:icvp]["iconSize"] == 64.0

    DmgPack.materialize_dsstore(VolumeLayout(; iconSize = 64), path; bundle_name = "MyApp.app", volume_name = "MyApp")
    @test isnothing(read(path, DSStoreLayout).backgroundImageAlias)
    @test read_dsstore(path)["."][:icvp]["backgroundType"] == 0
end

@testset "Window bounds" begin
    # At (200, 120) from the lower left of the screen by default; the title bar
    # is added to the height of the icon area
    @test VolumeLayout().view.WindowBounds == (200, 120, 600, 360)
    @test VolumeLayout(; window_size = (500, 300)).view.WindowBounds == (200, 120, 500, 322)
    @test VolumeLayout(; window_position = (100, 200)).view.WindowBounds == (100, 200, 600, 360)

    # The window takes the size of the background picture: 654×422 points
    picture = joinpath(pkgdir(DmgPack), "assets/background.svg")
    @test VolumeLayout(; background = picture).view.WindowBounds == (200, 120, 654, 444)
    @test VolumeLayout(; background = picture, window_position = (100, 100)).view.WindowBounds == (100, 100, 654, 444)
    @test VolumeLayout(; background = picture, window_size = (300, 200)).view.WindowBounds == (200, 120, 300, 222)

    svg = joinpath(mktempdir(), "background.svg")
    write(svg, """<svg xmlns="http://www.w3.org/2000/svg" width="400" height="300"/>""")
    @test VolumeLayout(; background = svg).view.WindowBounds == (200, 120, 400, 322)

    # View options are passed on; a shown sidebar widens the window
    layout = VolumeLayout(; window_size = (500, 300), SidebarWidth = 150, iconSize = 96)
    @test layout.view.WindowBounds == (200, 120, 650, 322)
    @test layout.view.iconSize == 96
    @test VolumeLayout(; window_size = (500, 300), SidebarWidth = 150, ShowSidebar = false).view.WindowBounds ==
        (200, 120, 500, 322)
    @test_logs (:warn, r"toolbar") VolumeLayout(; ShowToolbar = true)
    @test DmgPack.view_config(; window_size = (500, 300), SidebarWidth = 150, iconSize = 96) == layout.view
    @test DmgPack.view_config(; WindowBounds = (1, 2, 3, 4), window_size = (500, 300)).WindowBounds == (1, 2, 3, 4)

    # Bounds given are used as they are
    @test VolumeLayout(; WindowBounds = (1, 2, 3, 4)).view.WindowBounds == (1, 2, 3, 4)
    @test VolumeLayout(; background = picture, WindowBounds = (1, 2, 3, 4), iconSize = 96).view ==
        DmgPack.DSStore.ViewConfig(; WindowBounds = (1, 2, 3, 4), iconSize = 96)
    @test_throws MethodError VolumeLayout(; iconsize = 96)       # an unknown option

    # A picture whose size is not known needs window_size
    jpg = joinpath(mktempdir(), "background.jpg")
    write(jpg, "jpeg bytes")
    @test_throws ArgumentError VolumeLayout(; background = jpg)
    @test VolumeLayout(; background = jpg, window_size = (654, 422)).view.WindowBounds == (200, 120, 654, 444)
    @test_throws ArgumentError VolumeLayout(; background = "/somewhere/missing.png")
    @test_throws ArgumentError VolumeLayout(; window_size = (0, 100))
    @test_throws ArgumentError VolumeLayout(; window_position = (1, 2, 3))

    # Written to the .DS_Store
    path = joinpath(mktempdir(), "DS_Store")
    DmgPack.materialize_dsstore(VolumeLayout(; background = picture), path; bundle_name = "MyApp.app", volume_name = "MyApp")
    @test read(path, DSStoreLayout).view.WindowBounds == (200, 120, 654, 444)
end

@testset "Staging a volume layout" begin
    root = mktempdir()
    layout = VolumeLayout()

    # The name of the application is read from the volume root
    @test_throws ErrorException stage(layout, root)
    mkdir(joinpath(root, "MyApp.app"))
    stage(layout, root)

    @test islink(joinpath(root, "Applications"))
    @test readlink(joinpath(root, "Applications")) == "/Applications"
    d = read_dsstore(joinpath(root, ".DS_Store"))
    @test d["MyApp.app"][:Iloc] == (161, 150)
    @test d["Applications"][:Iloc] == (432, 150)
    @test d["."][:icvp]["backgroundType"] == 0
    @test isnothing(read(joinpath(root, ".DS_Store"), DSStoreLayout).backgroundImageAlias)

    stage(layout, root)                                           # staging again is fine

    mkdir(joinpath(root, "Other.app"))
    @test_throws ErrorException stage(layout, root)
    stage(layout, root; bundle_name = "Other.app")
    @test haskey(read_dsstore(joinpath(root, ".DS_Store")), "Other.app")

    # Without the link, with a background picture and an extra icon
    root = mktempdir()
    mkdir(joinpath(root, "MyApp.app"))
    picture = joinpath(mktempdir(), "bg.svg")
    cp(joinpath(pkgdir(DmgPack), "assets/background.svg"), picture)
    layout = VolumeLayout(; background = picture, applications_position = nothing, icons = ["README.txt" => (300, 280)])
    stage(layout, root)

    @test !ispath(joinpath(root, "Applications")) && !islink(joinpath(root, "Applications"))
    # An SVG is converted to TIFF, rendered at 1× and 2×
    @test !ispath(joinpath(root, ".background", "bg.svg"))
    converted = DmgPack.IconTools.TIFF.images(joinpath(root, ".background", "bg.tiff"))
    @test [(c.width, c.height, c.xdpi) for c in converted] == [(654, 422, 72.0), (1308, 844, 144.0)]
    d = read_dsstore(joinpath(root, ".DS_Store"))
    @test !haskey(d, "Applications")
    @test d["README.txt"][:Iloc] == (300, 280)

    # Transparent parts of a converted picture get the window's background colour
    halves = joinpath(mktempdir(), "halves.svg")
    write(halves, """
    <svg xmlns="http://www.w3.org/2000/svg" width="20" height="10">
      <rect width="10" height="10" fill="#ff0000"/>
    </svg>
    """)
    tinted = mktempdir()
    mkdir(joinpath(tinted, "MyApp.app"))
    stage(VolumeLayout(; background = halves, backgroundColorRed = 0.0, backgroundColorGreen = 0.4,
                       backgroundColorBlue = 1.0), tinted)
    tiff = joinpath(tinted, ".background", "halves.tiff")
    flat = open(io -> DmgPack.IconTools.TIFF.pixels(io, first(DmgPack.IconTools.TIFF.images(io))), tiff)
    rgb(p) = (Float64(p.r), Float64(p.g), Float64(p.b))
    @test all(isapprox.(rgb(flat[5, 3]), (1.0, 0.0, 0.0); atol = 1 / 255))     # the red half
    @test all(isapprox.(rgb(flat[5, 17]), (0.0, 0.4, 1.0); atol = 1 / 255))    # the window colour
    @test d["."][:icvp]["backgroundType"] == 2
    @test target_path(background(joinpath(root, ".DS_Store"))) == "/Volumes/MyApp/.background/bg.tiff"   # named after the bundle

    stage(layout, root; volume_name = "MyApp Installer")
    @test target_path(background(joinpath(root, ".DS_Store"))) == "/Volumes/MyApp Installer/.background/bg.tiff"
    @test DmgPack.default_volume_name(root) == "MyApp"
    @test !ispath(joinpath(root, ".VolumeIcon.icns"))

    # A volume icon is written to .VolumeIcon.icns
    icon = joinpath(mktempdir(), "disk.icns")
    write(icon, "icns bytes")
    stage(VolumeLayout(; icon), root)
    @test read(joinpath(root, ".VolumeIcon.icns")) == read(icon)
    @test VolumeLayout().icon === nothing
end

@testset "Binding to a volume name" begin
    picture = ".background/bg.png"
    alias = background_alias("untitled", picture)

    # Binding gives the alias that would have been built for that name
    bound = bind_volume(alias, "MyApp Installer")
    @test bound == background_alias("MyApp Installer", picture)
    @test target_path(bound) == "/Volumes/MyApp Installer/.background/bg.png"
    @test bind_volume(bound, "MyApp Installer") == bound
    @test alias == background_alias("untitled", picture)          # the original is left alone

    # A picture in the volume root has the volume as its folder
    @test bind_volume(background_alias("untitled", "bg.png"), "Ünïcödé") == background_alias("Ünïcödé", "bg.png")

    # Rebuilding a layout for another volume: only the alias changes
    opts = ViewConfig(iconSize = 96)
    icons = ["MyApp.app" => (161, 150), "Applications" => (432, 150)]
    path = joinpath(mktempdir(), ".DS_Store")
    write(path, DSStoreLayout(icons, opts; backgroundImageAlias = alias))
    write(path, bind_volume(read(path, DSStoreLayout), "MyApp Installer"))
    @test read(path, DSStoreLayout) == DSStoreLayout(icons, opts; backgroundImageAlias = background_alias("MyApp Installer", picture))
    @test bind_volume(DSStoreLayout(icons, opts), "Other") == DSStoreLayout(icons, opts)   # nothing to bind

    # A real alias: dates and the target are kept, a name longer than the 27 byte field survives
    original = read(joinpath(FIXTURES, "claude-dmg.DS_Store"), DSStoreLayout).backgroundImageAlias
    name = "A Rather Long Volume Name Indeed"
    bound = bind_volume(original, name)
    @test bound.volume.name == name
    @test target_path(bound) == "/Volumes/$name/.background/background.tiff"
    @test bound.target == original.target
    @test bound.volume.creation_date == original.volume.creation_date
    write(path, DSStoreLayout([]; backgroundImageAlias = bound))
    @test read(path, DSStoreLayout).backgroundImageAlias == bound
end
