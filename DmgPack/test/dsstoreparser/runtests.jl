using Test

@testset "DSStoreParser" begin
    @testset "BinaryPlist" begin
        include("plist-test.jl")
    end
    include("dsstore-test.jl")
    include("alias-test.jl")
    include("writer-test.jl")
end
