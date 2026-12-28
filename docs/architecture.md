# OpenDisk architecture

OpenDisk is a SwiftUI app. Each analysis view owns a scan, a selection, and a collection of files awaiting review. The direct download and Mac App Store builds share this code.

For individual API contracts, Option-click a symbol in Xcode to read its DocC documentation. Start with `FileTree`, `ScanSession`, or `FileDisposal`.

## At a glance

The app has four layers. Each one only starts work in the layer below it, and results travel back up as published state.

```mermaid
flowchart LR
    Views["<b>Views</b><br/>File list<br/>Rings and treemap<br/>Collector bar"]
    State["<b>Per-window state</b><br/>DiskAnalyzer<br/>AnalysisSelection<br/>Collector"]
    Services["<b>Services</b><br/>Scanning<br/>Search<br/>Duplicates<br/>FileDisposal"]
    System["<b>macOS</b><br/>getattrlistbulk<br/>FSEvents<br/>Trash and unlink"]
    Views -- starts --> State -- starts --> Services -- calls --> System
    System -. results .-> Services -. snapshots .-> State -. published state .-> Views
```

| Layer | Runs on | Owns |
| --- | --- | --- |
| Views | Main actor | Layout, drawing, input |
| Per-window state | Main actor | The current snapshot, folder, selection, and collected files |
| Services | Background tasks | Traversal, cache replay, indexing, hashing, disposal |
| macOS | Kernel | The filesystem itself |

## Where a scan goes

Arrows show which component starts the work. The scanner publishes progress, partial trees, and a final snapshot back to the view through the scan session.

```mermaid
flowchart TD
    View[DiskAnalysisView] --> Analyzer[DiskAnalyzer]
    Analyzer --> ScanSession --> ScanEngine
    ScanEngine --> ScanCache
    ScanEngine --> IncrementalUpdater
    ScanEngine --> TraversalScanner
    Analyzer --> DirectoryListing
    Analyzer --> SearchSession --> SearchIndex
    Analyzer --> DuplicateSession --> DuplicateFinder
    View --> Collector --> FileDisposal
```

A scan request moves through these states. Only `completed` produces a final snapshot.

```mermaid
stateDiagram-v2
    direction LR
    [*] --> idle
    idle --> checkingAvailability: start
    checkingAvailability --> permissionRequired: no Full Disk Access
    checkingAvailability --> unavailable: volume missing or not responding
    checkingAvailability --> scanning: volume answers
    scanning --> completed: traversal or update finishes
    scanning --> cancelled: superseded or stopped
    checkingAvailability --> cancelled: superseded or stopped
    completed --> checkingAvailability: refresh
    cancelled --> checkingAvailability: start
```

## From snapshot to screen

One snapshot feeds the list and both charts. Each step runs off the main actor and publishes only if it still matches the current folder.

```mermaid
flowchart LR
    Snapshot["Snapshot (FileTree)"] --> Listing[DirectoryListing]
    Listing --> Rows["AnalysisListing: sort and filter"]
    Rows --> List[File list]
    Snapshot --> Chart[ChartItem tree]
    Chart --> Rings[RingsChartLayout]
    Chart --> Treemap[TreemapLayout]
    Snapshot --> Index[SearchIndex]
    Index --> Rows
    Snapshot --> Finder[DuplicateFinder]
    Finder --> Rows
```

| Mode | Source of rows | Shown when |
| --- | --- | --- |
| Folder | `DirectoryListing` for the current folder | Default |
| Search | `SearchIndex` matches across the whole snapshot | The search field has text |
| Duplicates | `DuplicateFinder` groups under the current folder | Duplicates is on |

## Where to start

| To change | Start here |
| --- | --- |
| Keyboard behavior and selection | [AnalysisInput](../OpenDisk/Views/Analysis/AnalysisInput.swift) and [AnalysisSelection](../OpenDisk/Models/AnalysisSelection.swift) |
| Which folder and chart appear | [DiskAnalyzer](../OpenDisk/Services/DiskAnalyzer.swift) |
| Chart geometry and hit testing | [RingsChartLayout](../OpenDisk/Views/Charts/RingsChartLayout.swift) and [TreemapLayout](../OpenDisk/Views/Charts/TreemapLayout.swift) |
| Row sorting and filtering | [AnalysisListing](../OpenDisk/Models/AnalysisListing.swift) |
| Scan lifecycle and cancellation | [ScanSession](../OpenDisk/Services/Scanning/ScanSession.swift) |
| Filesystem traversal and cache replay | [ScanEngine](../OpenDisk/Services/Scanning/ScanEngine.swift) |
| Confirmation, undo, and disposal | [Collector](../OpenDisk/Models/Collector.swift) and [FileDisposal](../OpenDisk/Services/FileDisposal.swift) |

## Decisions to preserve

### Share one chart snapshot

Both chart styles consume the same [ChartItem](../OpenDisk/Models/ChartItem.swift) tree. Switching styles reuses the current scan. The treemap groups bytes below the visibility threshold as “Smaller items” so the remaining tiles keep their proportions. This group and free space have no file actions.

During a scan, the treemap matches folders by path. It animates boundaries only while the same tiles share the same splits. Otherwise the chart dissolves to the new arrangement. Hit testing uses the displayed rectangles.

### Keep node IDs local to a snapshot

[FileTree](../OpenDisk/Services/Scanning/FileTree.swift) stores nodes and names in arrays. Integer links connect each node to its parent, first child, and next sibling. This keeps allocation costs down on large scans.

```mermaid
flowchart LR
    Root["/ (root)"] -- first child --> A[Users]
    A -- next sibling --> B[Library]
    B -- next sibling --> C[notes.txt]
    A -- first child --> D[angolli]
```

Removing a folder detaches its subtree. Compaction can later reclaim those slots and renumber surviving nodes. Resolve paths again after replacing a snapshot.

| Count | Meaning |
| --- | --- |
| `nodeCount` | Allocated slots, including detached nodes. Use for indexed storage. |
| `reachableNodeCount` | Nodes reachable from the root, including the root itself. |
| `itemCount` | Reachable files and folders below the root. Use for completed scan totals. |

Rollup and compaction already visit the live tree, so they cache the count. Any operation that changes which nodes are linked must invalidate it. [Compaction tests](../OpenDiskTests/IncrementalCompactionTests.swift) cover detaching, relinking, and remapping.

### Fall back to a full scan when replay is unreliable

[ScanCache](../OpenDisk/Services/Scanning/ScanCache.swift) separates snapshots by root and exclusions. Loading checks the root, device, and serialized tree. A cached snapshot can appear while the scanner checks for changes.

```mermaid
flowchart TD
    Start([Scan requested]) --> Saved{Saved scan for this root?}
    Saved -- no --> Full[Full traversal]
    Saved -- "yes, older than 6 hours" --> Show[Show the saved tree meanwhile] --> Full
    Saved -- "yes, within 6 hours" --> Race[Update the saved tree and run a full traversal together]
    Race -- first to finish --> Done([Publish and save])
    Full --> Done
```

| Signal | Result |
| --- | --- |
| No saved scan | Full traversal |
| Saved scan older than 6 hours | Saved tree appears at once, full traversal replaces it |
| Saved scan within 6 hours | Update and full traversal race |
| Dropped or wrapped events, root changed | Update stops, full traversal continues |
| Unknown hard link in a changed folder | Update stops, full traversal continues |

[IncrementalUpdater](../OpenDisk/Services/Scanning/IncrementalUpdater.swift) revisits changed directories, retries unreadable folders, and normalizes hard links so shared storage counts once. Dropped events, a replay timeout, or a failed consistency check trigger a fresh traversal.

### Let only the current request publish

The main actor owns observable state. Scan cancellation covers access preparation, availability checks, and traversal. A generation identifies the active request, and sequence numbers order partial snapshots within that request.

```mermaid
sequenceDiagram
    participant V as View
    participant A as DiskAnalyzer
    participant W as Background work
    V->>A: open folder A
    A->>W: prepare A
    V->>A: open folder B
    A--xW: cancel A
    A->>W: prepare B
    W-->>A: result for A (late)
    Note over A: ignored, no longer current
    W-->>A: result for B
    A-->>V: publish B
```

Search, duplicate detection, and directory preparation can finish after the user changes context. Cancel superseded work and check that the result still belongs to the current request before publishing it. [Session tests](../OpenDiskTests/DiskAnalyzerTests.swift) exercise these races.

### Bound search memory and use one ordering

[SearchIndex](../OpenDisk/Services/Search/SearchIndex.swift) excludes collected paths before counting and ranking matches. Each partition keeps its best 500, then merges them into a bounded heap. Rank by size descending, filename ascending, then scan order (the item's id in the tree).

```mermaid
flowchart LR
    Tree[Snapshot] --> P1[Partition 1]
    Tree --> P2[Partition 2]
    Tree --> P3[Partition n]
    P1 -- best 500 --> Heap[Bounded heap]
    P2 -- best 500 --> Heap
    P3 -- best 500 --> Heap
    Heap --> Results[Ranked results and total match count]
```

| Rank by | Direction |
| --- | --- |
| 1. Size | Largest first |
| 2. Filename | A to Z |
| 3. Scan order | Lowest item id first |

Apply that order when admitting candidates, merging partitions, and rendering results. Sorting only at the end cannot recover a better candidate discarded earlier. See the [cutoff test](../OpenDiskTests/SearchIndexTests.swift).

### Treat collection and disposal as separate actions

[StorageLocation](../OpenDisk/Models/StorageLocation.swift) distinguishes files from virtual rows. Only real paths can become disposal targets. Collecting files is undoable. Confirming disposal binds the chosen method to a specific collection revision.

```mermaid
flowchart LR
    Pick[Collect] --> Collected[Collector]
    Collected -- undo --> Pick
    Collected -- confirm --> Check{Checks hold?}
    Check -- yes --> Dispose[Trash or delete]
    Check -- no --> Skipped[Skipped]
    Dispose -- success --> Gone[Removed]
    Dispose -- failure --> Failed[Kept with error]
```

[FileSnapshot](../OpenDisk/Services/FileSnapshot.swift) records identity and regular-file metadata. “Keep This Copy” protects both sides of each comparison. A folder that replaces collected children inherits all their checks. If either file changes, disposal skips that target. [Duplicate tests](../OpenDiskTests/DuplicateFinderTests.swift) exercise this across nested folders.

Only successful targets leave the collection. Cancellation stops subsequent operations. Failed targets retain their error messages for review.

These checks cannot make a path-based filesystem operation atomic. Processed bytes describe the items handled. Actual free space can differ because of Trash, snapshots, and shared storage.

## Verification

| Check | Command or place | Covers |
| --- | --- | --- |
| Unit tests | `swift test --no-parallel` | Scanning, updates, search, duplicates, collection, layout |
| UI tests | [UI suite](../OpenDiskUITests/OpenDiskUITests.swift) in CI | Navigation, search, selection, the Collector, cancellation |
| Benchmarks | [benchmarks](benchmarks.md) | The main data paths in Release |

Run `swift test --no-parallel` for headless tests. The [UI suite](../OpenDiskUITests/OpenDiskUITests.swift) uses a [Debug fixture](../OpenDisk/App/UITestFixture.swift) that scans a temporary folder and refuses both disposal methods. The [benchmarks](benchmarks.md) measure the main data paths in Release.
