"""
HFS+ Filesystem Explorer and Extractor using libdmg-hfsplus

This module was completely vibe coded iteratively with Claude.
Starting from a verbose procedural approach, it was refined through
multiple iterations to arrive at this clean, functional design.

A Julia module for exploring and extracting files from HFS+ disk images,
which exists because the extractall command in hfsplus does not work.

# Example Usage

```julia
using HFS

# Open an HFS+ disk image
img = HFS.HFSImage("mydisk.dmg")

# List directory contents and query file metadata
files = readdir(img, "/")
stat = HFS.query(img, "/MyApp.app")

# Print filesystem tree
HFS.explore_hfs_image("mydisk.dmg")
HFS.explore(img, max_depth=5)

# Extract files
HFS.extract_file(img, "/path/to/file.txt", "local_file.txt")
dirs, files = HFS.extract_tree(img, "/Applications", "extracted_apps/")
HFS.extract_hfs_filesystem("mydisk.dmg", "output_directory/")
```
"""
module HFSTools

using libdmg_hfsplus_jll: hfsplus


# Simple HFS+ image type
struct HFSImage
    path::String
    
    function HFSImage(path::String)
        if !isfile(path)
            throw(ArgumentError("HFS+ image file not found: $path"))
        end
        
        # Test if we can read the image (suppress output)
        try
            run(pipeline(`$(hfsplus()) $path ls /`, stdout=devnull, stderr=devnull))
        catch e
            throw(ArgumentError("Cannot read HFS+ image: $e"))
        end
        
        new(path)
    end
end

# Metadata structure for query results
struct HFSStat
    name::String
    path::String
    permissions::String
    size::Int64
    is_directory::Bool
    is_symlink::Bool
    is_file::Bool
end

# Base methods
Base.show(io::IO, img::HFSImage) = print(io, "HFSImage(\"$(img.path)\")")

"""
    parse_ls_line(line::String) -> Vector{String}

Parse an HFS+ ls output line correctly, handling padded dates.
Format: permissions user group size date time filename
Example: "040755 501  20            1 10/ 1/2025 20:31 gtkapp.app"

Returns a vector where:
- parts[1] = permissions
- parts[2] = user
- parts[3] = group  
- parts[4] = size
- parts[5] = date (e.g., "10/1/2025")
- parts[6] = time
- parts[7:end] = filename
"""
function parse_ls_line(line::AbstractString)
    tokens = split(line)
    
    if length(tokens) < 7
        return tokens
    end
    
    # First 4 parts: permissions, user, group, size
    parts = tokens[1:4]
    
    # Find date components (tokens with '/') and concatenate them
    idx = 5
    date_str = ""
    while idx <= length(tokens) && occursin('/', tokens[idx])
        date_str *= tokens[idx]
        idx += 1
    end
    push!(parts, date_str)
    
    # Next is time (contains ':')
    if idx <= length(tokens) && occursin(':', tokens[idx])
        push!(parts, tokens[idx])
        idx += 1
    end
    
    # Remaining tokens are the filename
    append!(parts, tokens[idx:end])

    return parts
end

# Core function to list directory contents
function _list_directory(img::HFSImage, dir_path::String)::Vector{String}
    entries = String[]
    
    try
        # Redirect stderr to suppress verbose hfsplus output
        listing_output = read(pipeline(`$(hfsplus()) $(img.path) ls $dir_path`, stderr=devnull), String)

        for line in split(listing_output, '\n')
            line = strip(line)
            
            # Skip empty lines and summary
            if isempty(line) || occursin("Total filesystem size:", line)
                continue
            end
            
            # Parse ls output: permissions user group size date time filename
            parts = parse_ls_line(line)
            if length(parts) >= 7
                filename = join(parts[7:end], " ")
                
                # Skip . and .. entries
                if filename in [".", ".."]
                    continue
                end
                
                # Skip problematic system directories
                if _is_system_directory(filename)
                    continue
                end
                
                # Construct full path
                full_path = dir_path == "/" ? "/$filename" : "$dir_path/$filename"

                if isempty(filename)
                    error("Something went wrong. Filename is empty")
                end

                push!(entries, full_path)
            end
        end
    catch e
        @warn "Error listing directory $dir_path: $e"
    end
    
    return entries
end

# Utility functions
function _is_system_directory(filename::String)
    return filename in ["HFS+ Private Data", ".HFS+ Private Directory Data"] || 
           occursin('\0', filename) || 
           occursin("Private Data", filename)
end

function _parse_permissions(permissions::AbstractString)
    permissions_str = String(permissions)  # Convert to String if it's a SubString
    is_directory = startswith(permissions_str, "d") || startswith(permissions_str, "04")
    is_symlink = startswith(permissions_str, "l") || startswith(permissions_str, "12")
    is_file = !is_directory && !is_symlink
    return is_directory, is_symlink, is_file
end

# Main query function - like stat() but for HFS+ paths
"""
    query(img::HFSImage, path::String) -> HFSStat

Get metadata for a specific path in the HFS+ image, similar to stat().
Returns an HFSStat object with file information including size, permissions,
and type flags (is_directory, is_symlink, is_file).

# Examples
```julia
img = HFSImage("disk.dmg")
stat = query(img, "/Applications/MyApp.app")
println("Size: \$(stat.size) bytes")
println("Is directory: \$(stat.is_directory)")
```
"""
function query(img::HFSImage, path::String)
    # Get the parent directory and filename
    if path == "/"
        # Special case for root
        return HFSStat("/", "/", "drwxr-xr-x", 0, true, false, false)
    end
    
    parent_dir = dirname(path)
    filename = basename(path)
    
    try
        # Suppress verbose hfsplus output
        listing_output = read(pipeline(`$(hfsplus()) $(img.path) ls $parent_dir`, stderr=devnull), String)
        
        for line in split(listing_output, '\n')
            line = strip(line)
            
            if isempty(line) || occursin("Total filesystem size:", line)
                continue
            end
            
            parts = parse_ls_line(line)
            if length(parts) >= 7
                permissions = parts[1]
                size_str = parts[4]
                file_name = join(parts[7:end], " ")
                
                if file_name == filename
                    size = tryparse(Int64, size_str)
                    size = size === nothing ? 0 : size
                    
                    is_directory, is_symlink, is_file = _parse_permissions(permissions)
                    
                    return HFSStat(filename, path, permissions, size, 
                                 is_directory, is_symlink, is_file)
                end
            end
        end
    catch e
        throw(ArgumentError("Cannot query path $path: $e"))
    end
    
    throw(ArgumentError("Path not found: $path"))
end

# High-level interface functions
"""
    readdir(img::HFSImage, path::String = "/") -> Vector{String}

List contents of a directory (non-recursive), returns just the filenames.
Similar to Base.readdir() but for HFS+ images.

# Examples
```julia
img = HFSImage("disk.dmg")
files = readdir(img, "/Applications")
```
"""
function Base.readdir(img::HFSImage, path::String = "/")
    full_paths = _list_directory(img, path)
    return [basename(p) for p in full_paths]
end

# File extraction
"""
    extract_file(img::HFSImage, src_path::String, dest_path::String) -> Bool

Extract a single file from the HFS+ image.
Returns true if successful, false otherwise.

# Examples
```julia
img = HFSImage("disk.dmg")
success = extract_file(img, "/path/to/file.txt", "local_file.txt")
```
"""
function extract_file(img::HFSImage, src_path::String, dest_path::String)
    try
        # Suppress verbose hfsplus output during extraction
        run(pipeline(`$(hfsplus()) $(img.path) extract $src_path $dest_path`, stdout=devnull, stderr=devnull))
        return true
    catch e
        return false
    end
end

"""
    extract_tree(img::HFSImage, src_path::String, dest_path::String) -> Tuple{Int, Int}

Extract an entire directory tree from the HFS+ image.
Returns (directory_count, file_count).

# Examples
```julia
img = HFSImage("disk.dmg")
dirs, files = extract_tree(img, "/Applications", "extracted_apps/")
```
"""
function extract_tree(img::HFSImage, src_path::String, dest_path::String; warn_symlinks = true)
    # Create root destination directory
    mkpath(dest_path)
    
    dir_count, file_count = _extract_recursive(img, src_path, dest_path; warn_symlinks)
    
    return dir_count + 1, file_count  # +1 for root dest_path
end

function _extract_recursive(img::HFSImage, src_path::String, dest_path::String; warn_symlinks = true)
    directory_count = 0
    file_count = 0
    
    #try
    entries = readdir(img, src_path)
    
    for entry in entries
        entry_src_path = src_path == "/" ? "/$entry" : "$src_path/$entry"
        entry_dest_path = joinpath(dest_path, entry)
        
        #try
        stat_info = query(img, entry_src_path)
        
        if stat_info.is_directory
            # Create directory
            mkpath(entry_dest_path)
            directory_count += 1
            
            # Recurse into directory
            sub_dirs, sub_files = _extract_recursive(img, entry_src_path, entry_dest_path; warn_symlinks)
            directory_count += sub_dirs
            file_count += sub_files
            
        elseif stat_info.is_file
            # Extract file
            if extract_file(img, entry_src_path, entry_dest_path)
                file_count += 1
            end
            
        else  # symlink
            warn_symlinks && @warn "Skipping symlink: $entry_src_path"
        end
    end
    
    return directory_count, file_count
end

# Pretty printing for stat
function Base.show(io::IO, stat::HFSStat)
    type_char = stat.is_directory ? "📁" : (stat.is_symlink ? "🔗" : "📄")
    size_info = stat.is_file ? " ($(stat.size) bytes)" : ""
    print(io, "$type_char $(stat.name)$size_info")
end

# User-facing functions that match the original interface
"""
    explore_hfs_image(hfs_image_path::String)

Explore and print the entire HFS+ structure. Original interface function.
Provides a tree view of the filesystem with files and directories.

# Examples
```julia
HFS.explore_hfs_image("disk.dmg")
```
"""
function explore_hfs_image(hfs_image_path::String)
    img = HFSImage(hfs_image_path)
    explore(img)
end

"""
    extract_hfs_filesystem(hfs_image_path::String, destination_dir::String)

Extract entire HFS+ filesystem silently. Symbolic links and the permission bits of files are
restored from the catalog (see [`file_entries`](@ref)); if it cannot be read, links are skipped
and files keep default permissions, with a warning.

# Examples
```julia
HFS.extract_hfs_filesystem("disk.dmg", "extracted_contents/")
```
"""
function extract_hfs_filesystem(hfs_image_path::String, destination_dir::String)
    img = HFSImage(hfs_image_path)
    entries = file_entries(hfs_image_path)
    directory_count, file_count = extract_tree(img, "/", destination_dir; warn_symlinks = isnothing(entries))

    isnothing(entries) && @warn "Cannot read the catalog of $hfs_image_path; permissions are not restored"

    for (; path, mode, target) in something(entries, [])
        dest = joinpath(destination_dir, split(path, '/')...)
        if isnothing(target)
            # The hfsplus tool writes files with default permissions; restore those of the image
            isfile(dest) && mode & 0o7777 != 0 && chmod(dest, mode & 0o7777)
        else
            mkpath(dirname(dest))
            ispath(dest) || islink(dest) || symlink(target, dest)
            file_count += 1
        end
    end

    return directory_count, file_count
end

"""
    explore(img::HFSImage; max_depth::Int = 3)

Print a tree view of the HFS+ image contents.
Shows a hierarchical view of directories and files with size information.

# Examples
```julia
img = HFSImage("disk.dmg")
explore(img, max_depth=5)  # Show deeper tree
```
"""
function explore(img::HFSImage; max_depth::Int = 3)
    println("=== HFS+ Image Structure ===")
    println("Image: $(img.path)")
    println()
    
    _print_tree(img, "/", "", 0, max_depth)
end

function _print_tree(img::HFSImage, path::String, prefix::String, depth::Int, max_depth::Int)
    if depth > max_depth
        return
    end
    
    try
        entries = readdir(img, path)
        
        for (i, entry) in enumerate(entries)
            is_last = i == length(entries)
            entry_path = path == "/" ? "/$entry" : "$path/$entry"
            
            # Print current entry
            connector = is_last ? "└── " : "├── "
            
            try
                stat_info = query(img, entry_path)
                
                if stat_info.is_directory
                    println(prefix * connector * "📁 " * entry * "/")
                    # Recurse into directory
                    next_prefix = prefix * (is_last ? "    " : "│   ")
                    _print_tree(img, entry_path, next_prefix, depth + 1, max_depth)
                elseif stat_info.is_symlink
                    println(prefix * connector * "🔗 " * entry)
                else
                    println(prefix * connector * "📄 " * entry * " (" * string(stat_info.size) * " bytes)")
                end
            catch e
                println(prefix * connector * "❌ " * entry * " (error: " * string(e) * ")")
            end
        end
    catch e
        println(prefix * "└── ❌ Error reading " * path * ": " * string(e))
    end
end

# ---------------------------------------------------------------------------
# Reading the catalog directly: volume name and symbolic links
# ---------------------------------------------------------------------------
#
# The `hfsplus` tool follows symbolic links when it is given a path, so it can neither
# extract a link nor tell where one points to, and it does not print the volume name.
# Both are read from the catalog B-tree here. Its leaf nodes are chained in key order
# (parent folder id, name) and hold the folder and file records.

_be(::Type{T}, bytes, offset) where {T <: Unsigned} =
    foldl((x, b) -> (x << 8) | T(b), view(bytes, offset+1:offset+sizeof(T)); init = zero(T))

const ROOT_PARENT_ID = 1        # parent id of the root folder record
const ROOT_FOLDER_ID = 2
const FOLDER_RECORD = 1
const FILE_RECORD = 2
const S_IFMT = 0o170000
const S_IFLNK = 0o120000

# A '/' in an HFS+ name is a ':' in the POSIX name
_posix_name(units::Vector{UInt16}) = replace(transcode(String, units), '/' => ':')

"""
    foreach_catalog_record(f, hfs_image_path) -> Bool

Call `f(io, blocksize, parent, name, record)` for each leaf record of the catalog of the HFS+
(or HFSX) volume in the raw image at `hfs_image_path`, in key order, until `f` returns `false`.
`parent` is the id of the parent folder, `name` the POSIX name and `record` the record data.

Returns `false` if the file does not start with such a volume, or if its catalog is not held by
the first eight extents of the catalog file, in which case `f` may have seen part of the records.
"""
function foreach_catalog_record(f, hfs_image_path::String)
    open(hfs_image_path) do io
        filesize(io) >= 1024 + 512 || return false

        seek(io, 1024)
        header = read(io, 512)
        String(header[1:2]) in ("H+", "HX") || return false

        blocksize = Int(_be(UInt32, header, 40))
        catalog = 272                                   # HFSPlusForkData of the catalog file
        extents = [(Int(_be(UInt32, header, catalog + 16 + 8i)), Int(_be(UInt32, header, catalog + 20 + 8i))) for i in 0:7]

        function read_catalog(offset, n)
            for (start, count) in extents
                size = count * blocksize
                if offset < size
                    offset + n <= size || return nothing
                    seek(io, start * blocksize + offset)
                    bytes = read(io, n)
                    return length(bytes) == n ? bytes : nothing
                end
                offset -= size
            end
            return nothing
        end

        btree_header = read_catalog(0, 14 + 20)         # node descriptor, start of the header record
        isnothing(btree_header) && return false
        leaf = Int(_be(UInt32, btree_header, 24))       # first leaf node
        nodesize = Int(_be(UInt16, btree_header, 32))
        nodesize >= 512 || return false

        visited = 0
        while leaf != 0
            (visited += 1) <= 1 << 24 || return false   # a cyclic chain in a corrupt image
            node = read_catalog(leaf * nodesize, nodesize)
            isnothing(node) && return false
            for i in 1:Int(_be(UInt16, node, 10))
                key = Int(_be(UInt16, node, nodesize - 2i))
                key + 8 <= nodesize || return false
                keylength = Int(_be(UInt16, node, key))
                parent = Int(_be(UInt32, node, key + 2))
                namelength = Int(_be(UInt16, node, key + 6))
                data = key + 2 + keylength
                (key + 8 + 2namelength <= data <= nodesize) || return false
                name = _posix_name(UInt16[_be(UInt16, node, key + 8 + 2j) for j in 0:namelength-1])
                next = Int(_be(UInt16, node, nodesize - 2(i + 1)))
                data <= next <= nodesize || return false
                f(io, blocksize, parent, name, view(node, data+1:next)) === false && return true
            end
            leaf = Int(_be(UInt32, node, 0))            # forward link
        end

        return true
    end
end

"""
    volume_name(hfs_image_path::String) -> Union{String, Nothing}

Name of the HFS+ (or HFSX) volume in the raw image at `hfs_image_path`, or `nothing` if the
file does not start with such a volume. The name of a volume is the name of its root folder,
whose record has the smallest key of the catalog.
"""
function volume_name(hfs_image_path::String)
    volname = nothing
    foreach_catalog_record(hfs_image_path) do io, blocksize, parent, name, record
        parent == ROOT_PARENT_ID && (volname = name)
        return false
    end
    return volname
end

"""
    file_entries(hfs_image_path::String) -> Union{Vector{NamedTuple}, Nothing}

The files and symbolic links of the HFS+ volume in the raw image at `hfs_image_path`, as
`(; path, mode, target)` with `path` relative to the volume root, `mode` the BSD file mode
(type and permission bits) and `target` the target of a symbolic link, or `nothing` for a
file. HFS+ keeps the target of a link as the contents of its data fork. Returns `nothing` if
the catalog cannot be read.
"""
function file_entries(hfs_image_path::String)
    folders = Dict{Int, Tuple{Int, String}}()           # folder id => (parent id, name)
    files = Tuple{Int, String, UInt16, Union{String, Nothing}}[]   # (parent id, name, mode, target)

    complete = foreach_catalog_record(hfs_image_path) do io, blocksize, parent, name, record
        length(record) >= 2 || return true
        kind = Int(_be(UInt16, record, 0))
        if kind == FOLDER_RECORD && length(record) >= 12
            folders[Int(_be(UInt32, record, 8))] = (parent, name)
        elseif kind == FILE_RECORD && length(record) >= 112
            mode = _be(UInt16, record, 42)
            target = nothing
            if mode & S_IFMT == S_IFLNK
                size = Int(_be(UInt64, record, 88))
                start, count = Int(_be(UInt32, record, 104)), Int(_be(UInt32, record, 108))
                0 < size <= count * blocksize || return true
                position = Base.position(io)
                seek(io, start * blocksize)
                target = String(read(io, size))
                seek(io, position)
            end
            push!(files, (parent, name, mode, target))
        end
        return true
    end
    complete || return nothing

    function folder_path(id)
        parts = String[]
        while id != ROOT_FOLDER_ID
            haskey(folders, id) && length(parts) < 1024 || return nothing
            id, name = folders[id]
            _is_system_directory(name) && return nothing
            pushfirst!(parts, name)
        end
        return parts
    end

    result = NamedTuple{(:path, :mode, :target), Tuple{String, UInt16, Union{String, Nothing}}}[]
    for (parent, name, mode, target) in files
        parts = folder_path(parent)
        (isnothing(parts) || _is_system_directory(name)) && continue
        push!(result, (; path = join([parts; name], '/'), mode, target))
    end
    return result
end

"""
    symlinks(hfs_image_path::String) -> Union{Vector{Pair{String, String}}, Nothing}

The symbolic links of the HFS+ volume in the raw image at `hfs_image_path` as
`path => target`, with `path` relative to the volume root. Returns `nothing` if the catalog
cannot be read.
"""
function symlinks(hfs_image_path::String)
    entries = file_entries(hfs_image_path)
    isnothing(entries) && return nothing
    return [e.path => e.target for e in entries if !isnothing(e.target)]
end

"""
    hfs_volume_offset(path) -> Union{Int, Nothing}

Byte offset of the HFS+ (or HFSX) volume in the raw disk image at `path`: 0 for a bare volume, or
the start of the `Apple_HFS` partition of an Apple partition map, as xorriso writes with `-hfsplus`.
`nothing` if there is no such volume.
"""
function hfs_volume_offset(path::String)
    open(path) do io
        is_volume(offset) = (seek(io, offset + 1024); filesize(io) >= offset + 1536 && String(read(io, 2)) in ("H+", "HX"))
        is_volume(0) && return 0

        filesize(io) >= 512 || return nothing
        ddm = read(seekstart(io), 512)
        String(ddm[1:2]) == "ER" || return nothing
        blocksize = Int(_be(UInt16, ddm, 2))
        blocksize >= 512 || return nothing

        entries = 1
        i = 1
        while i <= entries && (i + 1) * blocksize <= filesize(io)
            entry = read(seek(io, i * blocksize), 512)
            String(entry[1:2]) == "PM" || return nothing
            entries = Int(_be(UInt32, entry, 4))
            type = rstrip(String(entry[49:80]), '\0')
            offset = Int(_be(UInt32, entry, 8)) * blocksize
            type == "Apple_HFS" && is_volume(offset) && return offset
            i += 1
        end
        return nothing
    end
end

"""
    clear_file_types!(path) -> Int

Set the type and creator codes of the files in the HFS+ volume of the raw disk image `path` to zero
where they are `????`, the unknown type and creator xorriso gives every file. macOS shows nonzero
Finder information as the extended attribute `com.apple.FinderInfo`, which `codesign --strict`
refuses on the files of a signed bundle. Returns the number of files changed. Symbolic links keep
their `slnk`/`rhap` codes, which mark them as links.
"""
function clear_file_types!(path::String)
    base = hfs_volume_offset(path)
    isnothing(base) && error("No HFS+ volume in $path")
    unknown = Vector{UInt8}("????????")
    changed = 0

    open(path, "r+") do io
        header = read(seek(io, base + 1024), 512)
        blocksize = Int(_be(UInt32, header, 40))
        catalog = 272                                   # HFSPlusForkData of the catalog file
        extents = [(Int(_be(UInt32, header, catalog + 16 + 8i)), Int(_be(UInt32, header, catalog + 20 + 8i))) for i in 0:7]

        # Position in the image of byte `offset` of the catalog file, if `n` bytes from it are in one extent
        function locate(offset, n)
            for (start, count) in extents
                size = count * blocksize
                offset < size && return offset + n <= size ? base + start * blocksize + offset : nothing
                offset -= size
            end
            return nothing
        end

        position = locate(0, 34)
        isnothing(position) && error("Cannot read the catalog of the HFS+ volume in $path")
        btree_header = read(seek(io, position), 34)
        leaf = Int(_be(UInt32, btree_header, 24))       # first leaf node
        nodesize = Int(_be(UInt16, btree_header, 32))

        visited = 0
        while leaf != 0
            (visited += 1) <= 1 << 24 || error("Cyclic catalog in $path")
            position = locate(leaf * nodesize, nodesize)
            isnothing(position) && error("Catalog of the HFS+ volume in $path is not in its first eight extents")
            node = read(seek(io, position), nodesize)
            modified = false
            for i in 1:Int(_be(UInt16, node, 10))
                key = Int(_be(UInt16, node, nodesize - 2i))
                data = key + 2 + Int(_be(UInt16, node, key))
                info = data + 48                        # FileInfo: fdType, fdCreator, ...
                if info + 8 <= nodesize && _be(UInt16, node, data) == FILE_RECORD && node[info+1:info+8] == unknown
                    node[info+1:info+8] .= 0x00
                    modified = true
                    changed += 1
                end
            end
            modified && write(seek(io, position), node)
            leaf = Int(_be(UInt32, node, 0))            # forward link
        end
    end
    return changed
end

end # module HFS
