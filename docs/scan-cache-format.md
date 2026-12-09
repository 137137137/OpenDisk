# Scan cache format

OpenDisk saves each finished scan so the next launch only has to replay what changed. This page
describes that file so other tools can read it. It's an internal cache, so the format can change
between releases: check the version field and stop if you don't know the version.

This describes version 3, written by `ScanCache.save` and `FileTree.serializedData()`.

## Where the files are

```
~/Library/Caches/ideals.OpenDisk/ScanCache/<key>.dmscan
```

The folder is named after the app's bundle identifier, inside the app's container for sandboxed
builds. `<key>` is the 64-bit FNV-1a hash of the scanned path, as 16 lowercase hex digits. When
the scan has exclusions, the hash covers the path, a `0` byte and the exclusions' fingerprint.

There's one file per scanned location. OpenDisk replaces it atomically after each scan, and keeps
at most 8 files and 4 GiB, deleting the oldest first.

## Layout

All values are little-endian, with no padding between fields.

### Header

| Offset | Type | Field |
| --: | :-- | :-- |
| 0 | `UInt32` | Format version, `3` |
| 4 | `UInt64` | FSEvents event ID when the scan started |
| 12 | `Float64` | When the scan started, in seconds since 1970 |
| 20 | `Float64` | How long the full scan took, in seconds |
| 28 | `UInt64` | Device ID of the scanned volume |
| 36 | `UInt32` | `L`, the length of the scanned path in bytes |
| 40 | `L` bytes | The scanned path, UTF-8 |

### File tree

Right after the header. `N` is the number of nodes. Node `0` is the root, named after the
scanned path.

| Type | Field |
| :-- | :-- |
| `UInt32` | `0x444D5433` |
| `UInt32` | `N` |
| `Int64[N]` | Size in bytes allocated on disk. `0` for folders |
| `Int32[N]` | Parent, or `-1` |
| `Int32[N]` | First child, or `-1` |
| `Int32[N]` | Next sibling, or `-1` |
| `UInt8[N]` | `1` for a folder, `0` for a file |
| `UInt32[N]` | Length of each name in bytes |
| `UInt32` | `B`, the length of all names together |
| `B` bytes | Every name, UTF-8, one after another in node order |
| `UInt32` | `H`, the number of hard-linked files |
| `Int32[H]` | Their nodes, in ascending order |
| `UInt64[H]` | Device ID of each |
| `UInt64[H]` | File ID of each |
| `Int64[H]` | Size allocated on disk for each |

## Reading it

- **Children are a linked list.** Start at a folder's first child and follow next sibling until
  `-1`. New children go at the front.
- **Skip nodes you can't reach from the root.** When an incremental update removes something, it
  unlinks the node (its parent and next sibling become `-1`) but leaves it in the arrays until the
  tree is compacted, which happens once a quarter of the nodes are unreachable. Walk the child
  lists from the root, as `FileTree.reachabilityBitmap()` does.
- **Add up folder sizes yourself.** Folders are saved with size `0`. A folder's size is the sum of
  everything you can reach inside it, which is what `FileTree.rollUpDirectorySizes()` does after
  loading.
- **Hard links are already counted once.** One link to each file carries its size and the others
  are `0`. The hard-link table holds the real size so incremental updates can move it.
- **Compare names carefully.** Names are stored the way the file system returned them, which is
  usually NFC but can be NFD, and APFS volumes usually ignore case.
- **A scan of `/` stops at other drives.** Each external volume is scanned, and saved, on its own.

## Tools that read it

- [opendisk-mcp](https://github.com/mattvicemusic/opendisk-mcp) lets AI assistants such as Claude
  answer questions about your disk from your last scan, and adds a terminal view. Its
  [reader](https://github.com/mattvicemusic/opendisk-mcp/blob/main/src/opendisk_mcp/scan.py) and
  [test file writer](https://github.com/mattvicemusic/opendisk-mcp/blob/main/src/opendisk_mcp/demo.py)
  follow this page.
