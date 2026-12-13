using Test

# Standalone, Knobs is the package; AppBundler's tests, which include its source, bind
# AppBundler.Knobs before including this file
if !isdefined(@__MODULE__, :Knobs)
    using Knobs
end

@testset "Knobs" begin
    @testset "Parsing and coercion" begin
        include("parsing.jl")
    end
    @testset "Layers and rules" begin
        include("layers.jl")
    end
end
