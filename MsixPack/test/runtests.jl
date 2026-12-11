using SafeTestsets

@time @safetestset "Packing" begin
    include("pack.jl")
end

@time @safetestset "README example" begin
    include("readme.jl")
end
