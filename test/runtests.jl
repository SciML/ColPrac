using Pkg
using Test
using TOML

const PACKAGE_A = Base.UUID("a939b20f-ec45-4c37-84eb-b859ff3085da")
const PACKAGE_B = Base.UUID("b439b20f-ec45-4c37-84eb-b859ff3085da")

function write_toml(path, data)
    open(io -> TOML.print(io, data), path, "w")
    return
end

function register_package(registry, root, name, uuid, releases)
    repo = joinpath(root, name)
    entry = joinpath(registry, name)
    mkpath(joinpath(repo, "src"))
    mkpath(entry)
    run(`git -C $repo init -q`)
    trees = Dict{String, Dict{String, Any}}()
    for version in releases
        write_toml(
            joinpath(repo, "Project.toml"), Dict(
                "name" => name, "uuid" => string(uuid), "version" => version
            )
        )
        write(joinpath(repo, "src", "$name.jl"), "module $name\nconst release = v\"$version\"\nend\n")
        run(`git -C $repo add Project.toml src`)
        run(`git -C $repo -c user.name=Fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm $version`)
        trees[version] = Dict("git-tree-sha1" => chomp(read(`git -C $repo write-tree`, String)))
    end
    write_toml(joinpath(entry, "Package.toml"), Dict("name" => name, "uuid" => string(uuid), "repo" => repo))
    write_toml(joinpath(entry, "Versions.toml"), trees)
    return trees
end

function consumer(root, name; a = "1", b = "0.5")
    project = mkpath(joinpath(root, name))
    write_toml(
        joinpath(project, "Project.toml"), Dict(
            "deps" => Dict("PackageA" => string(PACKAGE_A), "PackageB" => string(PACKAGE_B)),
            "compat" => Dict("PackageA" => a, "PackageB" => b),
        )
    )
    Pkg.activate(project; io = devnull)
    return project
end

function resolved_pair()
    Pkg.resolve(; io = devnull)
    packages = Pkg.dependencies()
    return (packages[PACKAGE_A].version, packages[PACKAGE_B].version)
end

@testset "Registry compatibility and yanking guidance" begin
    readme = read(joinpath(@__DIR__, "..", "README.md"), String)
    compat_example = match(r"```toml\n(\[\"1\.1\.0\"\]\nPackageB = [^\n]+)\n```", readme)
    yank_recipe = match(r"`yanked = true`[^\n]*?`(Versions?\.toml)`", readme)
    @test yank_recipe !== nothing

    mktempdir() do root
        registry = mkpath(joinpath(root, "depot", "registries", "ColPracFixture"))
        write_toml(
            joinpath(registry, "Registry.toml"), Dict(
                "name" => "ColPracFixture",
                "uuid" => "c639b20f-ec45-4c37-84eb-b859ff3085da",
                "repo" => registry,
                "packages" => Dict(
                    string(PACKAGE_A) => Dict("name" => "PackageA", "path" => "PackageA"),
                    string(PACKAGE_B) => Dict("name" => "PackageB", "path" => "PackageB"),
                ),
            )
        )
        versions = register_package(registry, root, "PackageA", PACKAGE_A, ("1.0.0", "1.1.0", "1.1.1"))
        register_package(registry, root, "PackageB", PACKAGE_B, ("0.4.0", "0.5.0"))
        entry = joinpath(registry, "PackageA")
        write_toml(joinpath(entry, "Deps.toml"), Dict("1" => Dict("PackageB" => string(PACKAGE_B))))
        bounds = Dict(
            "1" => Dict("julia" => "1"),
            "1.0.0" => Dict("PackageB" => "0.4"),
            "1.1.0" => Dict("PackageB" => "0.4-0.5"),
            "1.1.1" => Dict("PackageB" => "0.5"),
        )
        compat = joinpath(entry, "Compat.toml")
        write_toml(compat, bounds)

        previous_project = Base.active_project()
        previous_depot = copy(DEPOT_PATH)
        try
            empty!(DEPOT_PATH)
            push!(DEPOT_PATH, joinpath(root, "depot"))

            withenv("JULIA_PKG_SERVER" => "", "JULIA_PKG_PRECOMPILE_AUTO" => "0") do
                consumer(root, "patch_only"; b = "0.4")
                @test resolved_pair() == (v"1.1.0", v"0.4.0")

                if compat_example !== nothing
                    merge!(bounds, TOML.parse(compat_example.captures[1]))
                    write_toml(compat, bounds)
                end
                consumer(root, "corrected"; b = "0.4")
                @test resolved_pair() == (v"1.0.0", v"0.4.0")

                pinned = consumer(root, "before_yank"; a = "=1.1.0")
                @test resolved_pair() == (v"1.1.0", v"0.5.0")
                manifest = read(joinpath(pinned, "Manifest.toml"), String)

                if yank_recipe !== nothing
                    versions["1.1.0"]["yanked"] = true
                    write_toml(joinpath(entry, yank_recipe.captures[1]), versions)
                end
                consumer(root, "fresh_exact"; a = "=1.1.0")
                @test_throws Pkg.Resolve.ResolverError resolved_pair()
                consumer(root, "fresh_unpinned")
                @test resolved_pair() == (v"1.1.1", v"0.5.0")

                Pkg.activate(pinned; io = devnull)
                Pkg.instantiate(; update_registry = false, io = devnull)
                @test read(joinpath(pinned, "Manifest.toml"), String) == manifest
                loaded_version = @eval begin
                    import PackageA
                    PackageA.release
                end
                @test loaded_version == v"1.1.0"
            end
        finally
            append!(empty!(DEPOT_PATH), previous_depot)
            Pkg.activate(previous_project; io = devnull)
        end
    end
end
