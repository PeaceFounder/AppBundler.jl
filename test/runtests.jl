using SafeTestsets

# Knobs is part of AppBundler until it is registered; its own tests run against AppBundler.Knobs
@time @safetestset "Knobs" begin
    import AppBundler: Knobs
    include("../Knobs/test/runtests.jl")
end

@time @safetestset "Build arguments" begin
    include("buildargs.jl")
end

@time @safetestset "Status API tests" begin
    include("status.jl")
end

@time @safetestset "Inlining API tests" begin
    include("inline.jl")
end

# @time @safetestset "DS_Store parser" begin
#     include("dsstore.jl")
# end

# @time @safetestset "HFSImg builder" begin
#     include("hfsimg.jl")
# end

@time @safetestset "DMG volume layout" begin
    include("volume_layout.jl")
end

@time @safetestset "Bundling core tetsts" begin
    include("bundle.jl")
end

@time @safetestset "Staging tests" begin
    include("juliaimg.jl")
end

@time @safetestset "JuliaC staging tests" begin
    include("juliac.jl")
end

@time @safetestset "CLI API example" begin
    include("integrity.jl")
end

if get(ENV, "JULIA_RUN_EXAMPLES", "false") == "true"
    @time @safetestset "Examples" begin
        include("examples.jl")
    end
end
