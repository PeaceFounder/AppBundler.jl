using SafeTestsets

@time @safetestset "Packing" begin
    include("pack.jl")
end
