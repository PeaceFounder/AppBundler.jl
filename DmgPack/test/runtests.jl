using SafeTestsets

@time @safetestset "DS_Store parser" begin
    include("dsstoreparser/runtests.jl")
end

@time @safetestset "Volume layout" begin
    include("dsstore.jl")
end

@time @safetestset "HFSImg builder" begin
    include("hfsimg.jl")
end

@time @safetestset "Packing" begin
    include("pack.jl")
end

@time @safetestset "Reproducibility" begin
    include("reproducibility.jl")
end

@time @safetestset "README example" begin
    include("readme.jl")
end
