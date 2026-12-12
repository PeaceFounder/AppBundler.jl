module DSStoreParser

include("BinaryPlist.jl")
include("MacAlias.jl")
using .BinaryPlist: parse_binary_plist, serialize_binary_plist
using .MacAlias: Alias, parse_alias, isalias, target_path, serialize_alias, mac_date_hr, mac_ticks
using Dates

export DSStore, Record, value, read_dsstore, write_dsstore, Alias, target_path

# This module grew out of the DSStoreParser module of Trash.jl by tecosaur, which parses .DS_Store files:
# https://github.com/tecosaur/Trash.jl/blob/b2729f4749cdf36dbf63cedbdb7c24bb37545e1b/src/darwin.jl#L62-L345
#
# References:
# - https://0day.work/parsing-the-ds_store-file-format
# - https://metacpan.org/dist/Mac-Finder-DSStore/view/DSStoreFormat.pod
# - https://github.com/sinistersnare/ds_store
# - https://github.com/dmgbuild/ds_store
#
# File layout (all integers big-endian):
#
#   0x00  u32  0x00000001        alignment prefix; every offset below is relative to byte 4
#   0x04  "Bud1"
#   0x08  u32  root block offset
#   0x0c  u32  root block size
#   0x10  u32  root block offset (repeated)
#   0x14  16 bytes unknown
#
# Root (bookkeeping) block:
#   u32 nblocks, u32 unknown,
#   u32 block addresses[nblocks], padded to a multiple of 256 entries
#     (address = offset | log2(size), blocks are aligned to their size),
#   u32 ntoc, then ntoc × (u8 namelen, name, u32 block id)   -- "DSDB" points at the B-tree header
#   free list: 32 × (u32 count, u32 offsets[count])
#
# DSDB block: u32 root node, u32 levels, u32 nrecords, u32 nnodes, u32 0x1000
#
# B-tree node: u32 P, u32 count, then
#   P == 0 (leaf):     count × record
#   P != 0 (internal): count × (u32 child block id, record), P is the rightmost child.
#   In-order traversal: child₁, record₁, child₂, record₂, …, childₙ, recordₙ, P.

const MAGIC_BYTES = (0x00, 0x00, 0x00, 0x01, UInt8('B'), UInt8('u'), UInt8('d'), UInt8('1'))

const DSDB_PAGE_SIZE = 0x00001000
const MAX_TREE_DEPTH = 64   # guards against cyclic block references in corrupt files

readbe(::Type{T}, io::IO) where {T} = ntoh(read(io, T))

function readexact(io::IO, n::Integer)
    bytes = read(io, n)
    length(bytes) == n || throw(EOFError())
    bytes
end

block_offset(addr::UInt32) = addr & ~UInt32(0x1f)
block_size(addr::UInt32) = UInt32(1) << (addr & 0x1f)

struct DSHeader
    offsets::Vector{UInt32}   # block addresses
    startblock::UInt32        # 1-based index into `offsets` of the B-tree root node
    nrecords::Int
    levels::Int
end

"""
    DSStore(io::IO)
    DSStore(path::AbstractString)

A `.DS_Store` file. Iterating it yields the [`Record`](@ref)s in file order
(sorted by filename, then by record code). Use [`value`](@ref) to decode a record.
"""
struct DSStore{I<:IO}
    io::I
    header::DSHeader
end

DSStore(io::IO) = DSStore(io, DSHeader(io))
DSStore(path::AbstractString) = DSStore(IOBuffer(read(path)))

# DSStore header parsing

function DSHeader(io::IO)
    try
        _readheader(io)
    catch err
        err isa EOFError && throw(ArgumentError("Invalid DSStore file, unexpected end of file"))
        rethrow()
    end
end

function _readheader(io::IO)
    seekstart(io)
    Tuple(readexact(io, length(MAGIC_BYTES))) == MAGIC_BYTES ||
        throw(ArgumentError("Invalid DSStore file, missing header"))
    rootoffset = readbe(UInt32, io)
    _rootsize = readbe(UInt32, io)
    readbe(UInt32, io) == rootoffset ||
        throw(ArgumentError("Invalid DSStore file, inconsistent root block offset"))

    # Root block: block addresses and table of contents
    seek(io, rootoffset + 0x4)
    nblocks = readbe(UInt32, io)
    skip(io, 4)
    offsets = UInt32[readbe(UInt32, io) for _ in 1:nblocks]
    skip(io, 4 * mod(-Int(nblocks), 256))
    ntoc = readbe(UInt32, io)
    dsdb = nothing
    for _ in 1:ntoc
        namelen = read(io, UInt8)
        name = String(readexact(io, namelen))
        blockid = readbe(UInt32, io)
        name == "DSDB" && (dsdb = blockid)
    end
    isnothing(dsdb) && throw(ArgumentError("Invalid DSStore file, missing DSDB entry"))
    dsdb < nblocks || throw(ArgumentError("Invalid DSStore file, DSDB block out of range"))

    # DSDB block: B-tree header
    seek(io, block_offset(offsets[dsdb + 1]) + 0x4)
    rootnode = readbe(UInt32, io)
    levels = readbe(UInt32, io)
    nrecords = readbe(UInt32, io)
    _nnodes = readbe(UInt32, io)
    readbe(UInt32, io) == DSDB_PAGE_SIZE ||
        throw(ArgumentError("Invalid DSStore file, invalid DSDB block"))
    rootnode < nblocks || throw(ArgumentError("Invalid DSStore file, root node out of range"))

    DSHeader(offsets, rootnode + 0x1, nrecords, levels)
end

# DSStore entry reading

"""
    Record

A single `.DS_Store` record: `filename`, four-character record code `kind`
(e.g. `:Iloc`, `:bwsp`), data type `dtype` and the raw big-endian payload `data`.

| on-disk type | `dtype`     | `value`                                   |
|:------------ |:----------- |:----------------------------------------- |
| `bool`       | `:bool`     | `Bool`                                    |
| `long`       | `:u32`      | `Int`                                     |
| `shor`       | `:u16`      | `Int` (stored in 4 bytes)                 |
| `comp`       | `:u64`      | `Int`                                     |
| `dutc`       | `:mactime`  | `DateTime` (1/65536 s since 1904-01-01)   |
| `type`       | `:typeid`   | `String` (four-character code)            |
| `ustr`       | `:utf16str` | `String`                                  |
| `blob`       | `:blob`     | plist → `Dict`, `Iloc` → `(x, y)`, `pict` → `Alias`, else raw bytes |
"""
struct Record
    filename::String
    kind::Symbol
    dtype::Symbol
    data::Vector{UInt8}
end

Base.eltype(::Type{<:DSStore}) = Record
Base.length(store::DSStore) = store.header.nrecords

# Traversal state: an explicit stack of block frames.
const BlockState = @NamedTuple{kind::UInt8, pos::UInt32, nrec::UInt32}

const BKIND_STUB = 0x00   # block not loaded yet; `pos` is its 1-based block index
const BKIND_LEAF = 0x01   # leaf; a record starts at `pos`, `nrec` records remain
const BKIND_NODE = 0x02   # internal node; a child pointer starts at `pos`
const BKIND_NREC = 0x03   # internal node; a record starts at `pos` (its left child is done)

function Base.iterate(store::DSStore)
    iterate(store, [BlockState((BKIND_STUB, store.header.startblock, zero(UInt32)))])
end

function Base.iterate(store::DSStore, states::Vector{BlockState})
    # As in the original design `states` is mutated in place, so a state
    # must not be reused after it has been advanced.
    io = store.io
    while !isempty(states)
        length(states) <= 2 * MAX_TREE_DEPTH ||
            throw(ArgumentError("Invalid DSStore file, B-tree too deep (cyclic block references?)"))
        state = last(states)
        if state.kind == BKIND_STUB
            read_stub!(store, states)
        elseif iszero(state.nrec)
            pop!(states)
        elseif state.kind == BKIND_NODE
            # Descend into the child left of the current record; read the record afterwards.
            seek(io, state.pos)
            child = readbe(UInt32, io)
            states[end] = BlockState((BKIND_NREC, state.pos + 0x4, state.nrec))
            push!(states, BlockState((BKIND_STUB, child + 0x1, zero(UInt32))))
        else  # BKIND_LEAF or BKIND_NREC: a record is at state.pos
            seek(io, state.pos)
            record = Record(io)
            remaining = state.nrec - 0x1
            if iszero(remaining)
                # Leaf done, or internal node done (its rightmost child is the stub below).
                pop!(states)
            else
                nextkind = state.kind == BKIND_NREC ? BKIND_NODE : BKIND_LEAF
                states[end] = BlockState((nextkind, position(io) % UInt32, remaining))
            end
            return record, states
        end
    end
    nothing
end

# Load the block referenced by the stub on top of `states`.
function read_stub!(store::DSStore, states::Vector{BlockState})
    idx = last(states).pos
    offsets = store.header.offsets
    1 <= idx <= length(offsets) ||
        throw(ArgumentError("Invalid DSStore file, block index $(idx - 1) out of range"))
    offset = block_offset(offsets[idx])
    seek(store.io, offset + 0x4)
    rightmost = readbe(UInt32, store.io)
    nrec = readbe(UInt32, store.io)
    datastart = offset + 0xc
    if iszero(rightmost)
        states[end] = BlockState((BKIND_LEAF, datastart, nrec))
    else
        # Rightmost child is visited after all records of this node.
        states[end] = BlockState((BKIND_STUB, rightmost + 0x1, zero(UInt32)))
        push!(states, BlockState((BKIND_NODE, datastart, nrec)))
    end
    nothing
end

# Record construction

function Record(io::IO)
    try
        _readrecord(io)
    catch err
        err isa EOFError && throw(ArgumentError("Invalid DSStore record, unexpected end of data"))
        rethrow()
    end
end

function _readrecord(io::IO)
    flen = readbe(UInt32, io)
    filename = transcode(String, UInt16[readbe(UInt16, io) for _ in 1:flen])
    kind = Symbol(String(readexact(io, 4)))
    typecode = String(readexact(io, 4))
    dtype, nbytes = if typecode == "long"
        :u32, 4
    elseif typecode == "shor"
        :u16, 4          # two-byte value padded to four bytes
    elseif typecode == "bool"
        :bool, 1
    elseif typecode == "blob"
        :blob, Int(readbe(UInt32, io))
    elseif typecode == "type"
        :typeid, 4
    elseif typecode == "ustr"
        :utf16str, 2 * Int(readbe(UInt32, io))
    elseif typecode == "comp"
        :u64, 8
    elseif typecode == "dutc"
        :mactime, 8
    else
        throw(ArgumentError("Invalid DSStore record, unknown data type '$typecode' for $filename/$kind"))
    end
    Record(filename, kind, dtype, readexact(io, nbytes))
end

# Value interpretation

be32(data, i = 1) = (UInt32(data[i]) << 24) | (UInt32(data[i+1]) << 16) | (UInt32(data[i+2]) << 8) | data[i+3]
be64(data) = (UInt64(be32(data, 1)) << 32) | be32(data, 5)

const BPLIST_MAGIC = codeunits("bplist")

isplist(data) = length(data) >= 8 && view(data, 1:6) == BPLIST_MAGIC

"""
    value(rec::Record)

Decode a record's payload. Binary plists (`bwsp`, `icvp`, `lsvp`, `lsvP`, …)
become `Dict`s, `Iloc` becomes an `(x, y)` tuple, and the remaining types are
decoded according to `rec.dtype` (see [`Record`](@ref)). Unknown blobs are
returned as raw bytes.

Mac alias records are decoded to [`Alias`](@ref): the `backgroundImageAlias`
entry of `icvp` (any plist key ending in `Alias`) and the legacy `pict` record
that holds the background picture. Use [`target_path`](@ref) to get the path.
"""
function value(rec::Record)
    data = rec.data
    dtype = rec.dtype
    if dtype === :blob
        rec.kind === :Iloc && length(data) >= 8 && return parse_iloc(data)
        rec.kind === :pict && isalias(data) && return parse_alias(data)
        isplist(data) && return decode_aliases!(parse_binary_plist(data))
        return data
    elseif dtype === :bool
        return data[1] != 0x00
    elseif dtype === :u32 || dtype === :u16
        return Int(be32(data))
    elseif dtype === :u64
        return Int(be64(data))
    elseif dtype === :mactime
        return mac_date_hr(be64(data))
    elseif dtype === :typeid
        return String(copy(data))
    elseif dtype === :utf16str
        return value(String, rec)
    end
    data
end

value(::Type{String}, rec::Record) =
    transcode(String, UInt16[(UInt16(rec.data[i]) << 8) | rec.data[i+1] for i in 1:2:length(rec.data)])

# Plist values holding alias records, e.g. icvp["backgroundImageAlias"]
function decode_aliases!(plist)
    plist isa AbstractDict || return plist
    for (k, v) in plist
        if k isa AbstractString && endswith(k, "Alias") && v isa AbstractVector{UInt8} && isalias(v)
            plist[k] = parse_alias(v)
        end
    end
    plist
end

# Iloc: u32 x, u32 y, then 8 bytes (usually ff ff ff ff ff ff 00 00)
parse_iloc(data::AbstractVector{UInt8}) = (Int(be32(data, 1)), Int(be32(data, 5)))

"""
    read_dsstore(path::AbstractString)
    read_dsstore(io::IO)
    read_dsstore(store::DSStore) -> Dict{String, Dict{Symbol, Any}}

Read a `.DS_Store` file and return its decoded records grouped by filename,
e.g. `read_dsstore(path)["Applications"][:Iloc] == (450, 170)`.

An `IO` must be seekable, such as an `IOBuffer` or an open file. As with
[`DSStore`](@ref), the store is read from the start of the stream whatever its
current position, so a buffer just written with [`write_dsstore`](@ref) can be
read back without rewinding it:

```julia
io = IOBuffer()
write_dsstore(io, d)
read_dsstore(io) == d
```
"""
read_dsstore(path::AbstractString) = read_dsstore(DSStore(path))
read_dsstore(io::IO) = read_dsstore(DSStore(io))

function read_dsstore(store::DSStore)
    entries = Dict{String, Dict{Symbol, Any}}()
    for rec in store
        get!(Dict{Symbol, Any}, entries, rec.filename)[rec.kind] = value(rec)
    end
    entries
end

# ===========================================================================
# Writer
# ===========================================================================

# Data types of the known record codes, see DSStoreFormat.pod. Codes not listed
# here are typed from the Julia value (see `Record(filename, kind, value)`).
const CODE_TYPES = Dict{Symbol, Symbol}(
    :ICVO => :bool, :LSVO => :bool, :dscl => :bool,
    :fwvh => :u16, :icvt => :u16, :lsvt => :u16,
    :fwsw => :u32, :vSrn => :u32,
    :logS => :u64, :lg1S => :u64, :phyS => :u64, :ph1S => :u64,
    :modD => :mactime, :moDD => :mactime,
    :vstl => :typeid, :icvl => :typeid,
    :cmmt => :utf16str, :extn => :utf16str, :GRP0 => :utf16str,
    :Iloc => :blob, :bwsp => :blob, :icvp => :blob, :lsvp => :blob, :lsvP => :blob,
    :lsvC => :blob, :pict => :blob, :BKGD => :blob, :fwi0 => :blob, :icgo => :blob,
    :icsp => :blob, :icvo => :blob, :info => :blob, :lssp => :blob, :lsvo => :blob,
    :dilc => :blob,
)

const DTYPE_CODES = Dict(:u32 => "long", :u16 => "shor", :bool => "bool", :blob => "blob",
                         :typeid => "type", :utf16str => "ustr", :u64 => "comp", :mactime => "dutc")

be_bytes(x::Unsigned) = collect(reinterpret(UInt8, [hton(x)]))  # big-endian bytes of x
utf16be_bytes(s::AbstractString) = reinterpret(UInt8, hton.(transcode(UInt16, s))) |> collect

# Replace Alias values (at any depth) by their binary encoding before writing a plist.
encode_aliases(x::Alias) = serialize_alias(x)
encode_aliases(x::AbstractDict) = Dict{Any, Any}(k => encode_aliases(v) for (k, v) in x)
encode_aliases(x::AbstractVector{UInt8}) = x
encode_aliases(x::AbstractVector) = Any[encode_aliases(v) for v in x]
encode_aliases(x) = x

function default_dtype(kind::Symbol, value)
    value isa Bool && return :bool
    value isa Integer && return 0 <= value <= typemax(UInt32) ? :u32 : :u64
    value isa DateTime && return :mactime
    value isa AbstractString && return :utf16str
    :blob
end

function check_uint(value, T, kind)
    value isa Integer && !(value isa Bool) && 0 <= value <= typemax(T) ||
        throw(ArgumentError("$kind: expected an integer in 0:$(typemax(T)), got $(repr(value))"))
    T(value)
end

function encode_blob(kind::Symbol, value)
    if value isa AbstractVector{UInt8}
        return Vector{UInt8}(value)
    elseif value isa Alias
        return serialize_alias(value)
    elseif value isa AbstractDict
        return serialize_binary_plist(encode_aliases(value))
    elseif kind === :Iloc && value isa Tuple{Integer, Integer}
        x, y = value
        # x, y, then the constant tail Finder writes
        return [be_bytes(check_uint(x, UInt32, kind)); be_bytes(check_uint(y, UInt32, kind));
                fill(0xff, 6); 0x00; 0x00]
    end
    throw(ArgumentError("$kind: don't know how to store a $(typeof(value)) as a blob; " *
                        "pass the raw bytes or construct Record(filename, kind, dtype, data)"))
end

"""
    Record(filename, kind, value)

Build a record from a decoded value, the inverse of [`value`](@ref). The data
type is taken from the known record codes (e.g. `fwvh` is a `shor`, `logS` a
`comp`, `vstl` a `type`) and otherwise from the value: `Bool` → `bool`,
`Integer` → `long` (`comp` if it does not fit 32 bits), `DateTime` → `dutc`,
`String` → `ustr`, and `blob` for `Dict` (binary plist), `Alias`, an `(x, y)`
tuple for `Iloc` and raw bytes.

For full control use `Record(filename, kind, dtype, data)` with the raw payload.
"""
function Record(filename::AbstractString, kind::Union{Symbol, AbstractString}, value)
    kind = Symbol(kind)
    ncodeunits(String(kind)) == 4 && isascii(String(kind)) ||
        throw(ArgumentError("record code must be 4 ASCII characters, got $(repr(kind))"))
    dtype = get(CODE_TYPES, kind) do
        default_dtype(kind, value)
    end
    # A plist/alias/bytes value always goes in a blob, whatever the code table says
    if value isa AbstractDict || value isa Alias || value isa AbstractVector{UInt8}
        dtype = :blob
    end
    data = if dtype === :bool
        value isa Bool || throw(ArgumentError("$kind: expected a Bool, got $(repr(value))"))
        UInt8[value]
    elseif dtype === :u32 || dtype === :u16
        be_bytes(check_uint(value, dtype === :u16 ? UInt16 : UInt32, kind) % UInt32)
    elseif dtype === :u64
        be_bytes(check_uint(value, UInt64, kind))
    elseif dtype === :mactime
        value isa DateTime || throw(ArgumentError("$kind: expected a DateTime, got $(repr(value))"))
        be_bytes(mac_ticks(value))
    elseif dtype === :typeid
        value isa AbstractString && ncodeunits(value) == 4 ||
            throw(ArgumentError("$kind: expected a four-character code, got $(repr(value))"))
        Vector{UInt8}(codeunits(value))
    elseif dtype === :utf16str
        value isa AbstractString || throw(ArgumentError("$kind: expected a String, got $(repr(value))"))
        utf16be_bytes(value)
    else
        encode_blob(kind, value)
    end
    Record(String(filename), kind, dtype, data)
end

# On-disk encoding of a record
function record_bytes(rec::Record)
    io = IOBuffer()
    name = transcode(UInt16, rec.filename)
    write(io, hton(UInt32(length(name))))
    foreach(u -> write(io, hton(u)), name)
    code = String(rec.kind)
    ncodeunits(code) == 4 || throw(ArgumentError("record code must be 4 bytes, got $(repr(code))"))
    write(io, code)
    typecode = get(DTYPE_CODES, rec.dtype) do
        throw(ArgumentError("unknown record data type $(repr(rec.dtype))"))
    end
    write(io, typecode)
    n = length(rec.data)
    if rec.dtype === :blob
        write(io, hton(UInt32(n)))
    elseif rec.dtype === :utf16str
        iseven(n) || throw(ArgumentError("ustr data must have an even length"))
        write(io, hton(UInt32(n ÷ 2)))
    else
        expected = rec.dtype === :bool ? 1 : rec.dtype in (:u64, :mactime) ? 8 : 4
        n == expected || throw(ArgumentError("$(rec.kind): $(rec.dtype) data must be $expected bytes, got $n"))
    end
    write(io, rec.data)
    take!(io)
end

# Finder's order: case-insensitive filename, then record code.
record_sortkey(rec::Record) = (lowercase(rec.filename), String(rec.kind))

# --- B-tree -----------------------------------------------------------------

const PAGE_SIZE = 0x1000
const NODE_HEADER = 8          # u32 P, u32 count

# Bottom-up bulk load into PAGE_SIZE nodes. Returns node payloads; node k is
# written as block k+1 (block 0 is the allocator root, block 1 the DSDB header).
function build_btree(recs::Vector{Vector{UInt8}})
    for r in recs
        NODE_HEADER + 4 + length(r) <= PAGE_SIZE ||
            throw(ArgumentError("record of $(length(r)) bytes does not fit in a $PAGE_SIZE-byte node"))
    end
    toolarge() = throw(ArgumentError("records too large to pack into $PAGE_SIZE-byte nodes"))
    nodes = Vector{UInt8}[]
    blockid(nodeidx) = UInt32(nodeidx + 1)

    function leaf!(idxs)
        io = IOBuffer()
        write(io, hton(UInt32(0)), hton(UInt32(length(idxs))))
        foreach(i -> write(io, recs[i]), idxs)
        push!(nodes, take!(io))
        length(nodes)
    end
    function internal!(children, seps)
        io = IOBuffer()
        write(io, hton(blockid(last(children))), hton(UInt32(length(seps))))
        for (c, s) in zip(children, seps)
            write(io, hton(blockid(c)), recs[s])
        end
        push!(nodes, take!(io))
        length(nodes)
    end

    # Leaves, separated by records that move up one level
    leaves, seps = Vector{Vector{Int}}(), Int[]
    current, size, n = Int[], NODE_HEADER, length(recs)
    i = 1
    while i <= n
        len = length(recs[i])
        if size + len <= PAGE_SIZE
            push!(current, i); size += len
        elseif i < n                       # recs[i] becomes a separator
            push!(leaves, current); push!(seps, i)
            current, size = Int[], NODE_HEADER
        else                               # last record: borrow a separator from this leaf
            length(current) >= 2 || toolarge()
            push!(seps, pop!(current)); push!(leaves, current)
            current, size = [i], NODE_HEADER + len
        end
        i += 1
    end
    push!(leaves, current)
    children = [leaf!(l) for l in leaves]
    levels = 0

    # Internal levels
    while length(children) > 1
        m = length(children)
        groups = Tuple{Vector{Int}, Vector{Int}}[]
        upseps = Int[]
        gc, gs, size = [children[1]], Int[], NODE_HEADER
        j = 1
        while j < m
            entry = 4 + length(recs[seps[j]])
            if size + entry <= PAGE_SIZE
                push!(gs, seps[j]); push!(gc, children[j + 1]); size += entry
            elseif j + 1 < m               # separator moves up, next child starts a node
                push!(groups, (gc, gs)); push!(upseps, seps[j])
                gc, gs, size = [children[j + 1]], Int[], NODE_HEADER
            else                           # last pair: borrow a separator from this node
                length(gs) >= 2 || toolarge()
                s = pop!(gs); c = pop!(gc)
                push!(groups, (gc, gs)); push!(upseps, s)
                gc, gs = [c, children[j + 1]], [seps[j]]
                size = NODE_HEADER + 4 + length(recs[seps[j]])
                size <= PAGE_SIZE || toolarge()
            end
            j += 1
        end
        push!(groups, (gc, gs))
        children = [internal!(c, s) for (c, s) in groups]
        seps = upseps
        levels += 1
    end
    nodes, only(children), levels
end

# --- Buddy allocator -----------------------------------------------------------

# Addresses are offsets (relative to byte 4 of the file) | log2(size). Free
# space is tracked per block width in `free`, starting from one 2^31-byte block,
# exactly like Finder's allocator, so the file can later be modified in place.
struct BuddyAllocator
    free::Vector{Vector{UInt32}}     # free[w + 1]: offsets of free blocks of size 2^w
end
BuddyAllocator() = BuddyAllocator([w == 31 ? UInt32[0] : UInt32[] for w in 0:31])

blockwidth(nbytes::Integer) = max(5, nbytes <= 1 ? 0 : 64 - leading_zeros(UInt64(nbytes - 1)))

function allocate!(alloc::BuddyAllocator, nbytes::Integer)
    width = blockwidth(nbytes)
    w = width
    while isempty(alloc.free[w + 1])
        w += 1
        w <= 31 || throw(ArgumentError("out of space in the buddy allocator"))
    end
    while w > width                  # split the lowest block in half
        offset = popfirst!(alloc.free[w + 1])
        w -= 1
        alloc.free[w + 1] = sort!([alloc.free[w + 1]; offset; offset ⊻ (UInt32(1) << w)])
    end
    UInt32(popfirst!(alloc.free[width + 1])) | UInt32(width)
end

function root_block_bytes(addresses::Vector{UInt32}, toc::Vector{Pair{String, UInt32}}, alloc::BuddyAllocator)
    io = IOBuffer()
    write(io, hton(UInt32(length(addresses))), hton(UInt32(0)))
    foreach(a -> write(io, hton(a)), addresses)
    write(io, zeros(UInt8, 4 * mod(-length(addresses), 256)))
    write(io, hton(UInt32(length(toc))))
    for (name, id) in sort(toc)
        write(io, UInt8(ncodeunits(name)), name, hton(id))
    end
    for fl in alloc.free
        write(io, hton(UInt32(length(fl))))
        foreach(o -> write(io, hton(o)), fl)
    end
    take!(io)
end

"""
    write_dsstore(path_or_io, entries)

Write a `.DS_Store` file. `entries` is either a collection of [`Record`](@ref)s
(as produced by iterating a [`DSStore`](@ref); written byte for byte), or a
dictionary `filename => Dict(code => value)` as returned by [`read_dsstore`](@ref),
whose values are encoded with `Record(filename, code, value)`.

Records are sorted the way Finder expects (case-insensitive filename, then
code), packed into a B-tree of 4096-byte nodes, and laid out with a buddy
allocator whose free list accounts for all unused space.

```julia
d = read_dsstore("/Volumes/MyApp/.DS_Store")
d["MyApp.app"][:Iloc] = (180, 200)
write_dsstore("out.DS_Store", d)
```
"""
function write_dsstore(io::IO, entries)
    records = collect_records(entries)
    sort!(records; by = record_sortkey)
    for k in 2:length(records)
        record_sortkey(records[k]) == record_sortkey(records[k - 1]) &&
            throw(ArgumentError("duplicate record $(records[k].filename)/$(records[k].kind)"))
    end
    nodes, rootnode, levels = build_btree(record_bytes.(records))

    alloc = BuddyAllocator()
    header = allocate!(alloc, 32)                 # the file header occupies offset 0
    @assert header == 0x00000005
    dsdb_addr = allocate!(alloc, 20)
    node_addrs = [allocate!(alloc, PAGE_SIZE) for _ in nodes]

    dsdb = IOBuffer()
    for x in (UInt32(rootnode + 1), UInt32(levels), UInt32(length(records)), UInt32(length(nodes)), PAGE_SIZE)
        write(dsdb, hton(UInt32(x)))
    end
    toc = ["DSDB" => UInt32(1)]

    # The root block lists all block addresses, including its own, and the free
    # list, which allocating the root block itself changes: reserve room for that.
    addresses = UInt32[0; dsdb_addr; node_addrs]
    estimate = length(root_block_bytes(addresses, toc, alloc)) + 4 * 32
    addresses[1] = allocate!(alloc, estimate)
    root = root_block_bytes(addresses, toc, alloc)
    rootsize = 1 << (addresses[1] & 0x1f)
    @assert length(root) <= rootsize

    blocks = [(addresses[1], root); (dsdb_addr, take!(dsdb)); collect(zip(node_addrs, nodes))]
    fileend = maximum(block_offset(a) + (1 << (a & 0x1f)) for (a, _) in blocks)
    buf = zeros(UInt8, 4 + fileend)
    buf[1:4] = [0x00, 0x00, 0x00, 0x01]
    hdr = IOBuffer()
    rootoffset = block_offset(addresses[1])
    write(hdr, "Bud1", hton(rootoffset), hton(UInt32(rootsize)), hton(rootoffset))
    write(hdr, UInt8[0x00, 0x00, 0x10, 0x0c], zeros(UInt8, 12))   # unknown; as Finder writes it
    h = take!(hdr)
    buf[5:4+length(h)] = h
    for (addr, payload) in blocks
        start = 4 + block_offset(addr)
        buf[start+1:start+length(payload)] = payload
    end
    write(io, buf)
end

write_dsstore(path::AbstractString, entries) = open(io -> write_dsstore(io, entries), path, "w")

collect_records(entries::AbstractDict) =
    Record[Record(filename, kind, v) for (filename, recs) in entries for (kind, v) in recs]
collect_records(entries) = Record[r for r in entries]

end # module DSStoreParser
