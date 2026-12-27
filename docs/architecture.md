# OpenDisk architecture

OpenDisk is a SwiftUI app. Each analysis view owns a scan, a selection, and a collection of files awaiting review. The direct download and Mac App Store builds share this code.

For individual API contracts, Option-click a symbol in Xcode to read its DocC documentation. Start with `FileTree`, `ScanSession`, or `FileDisposal`.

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

Removing a folder detaches its subtree. Compaction can later reclaim those slots and renumber surviving nodes. Resolve paths again after replacing a snapshot.

| Count | Meaning |
| --- | --- |
| `nodeCount` | Allocated slots, including detached nodes. Use for indexed storage. |
| `reachableNodeCount` | Nodes reachable from the root, including the root itself. |
| `itemCount` | Reachable files and folders below the root. Use for completed scan totals. |

Rollup and compaction already visit the live tree, so they cache the count. Any operation that changes which nodes are linked must invalidate it. [Compaction tests](../OpenDiskTests/IncrementalCompactionTests.swift) cover detaching, relinking, and remapping.

### Fall back to a full scan when replay is unreliable

[ScanCache](../OpenDisk/Services/Scanning/ScanCache.swift) separates snapshots by root and exclusions. Loading checks the root, device, and serialized tree. A cached snapshot can appear while the scanner checks for changes.

[IncrementalUpdater](../OpenDisk/Services/Scanning/IncrementalUpdater.swift) revisits changed directories, retries unreadable folders, and normalizes hard links so shared storage counts once. Dropped events, a replay timeout, or a failed consistency check trigger a fresh traversal.

### Let only the current request publish

The main actor owns observable state. Scan cancellation covers access preparation, availability checks, and traversal. A generation identifies the active request, and sequence numbers order partial snapshots within that request.

Search, duplicate detection, and directory preparation can finish after the user changes context. Cancel superseded work and check that the result still belongs to the current request before publishing it. [Session tests](../OpenDiskTests/DiskAnalyzerTests.swift) exercise these races.

### Bound search memory and use one ordering

[SearchIndex](../OpenDisk/Services/Search/SearchIndex.swift) excludes collected paths before counting and ranking matches. Each partition keeps its best 500, then merges them into a bounded heap. Rank by size descending, filename ascending, then full path ascending.

Apply that order when admitting candidates, merging partitions, and rendering results. Sorting only at the end cannot recover a better candidate discarded earlier. See the [cutoff test](../OpenDiskTests/SearchIndexTests.swift).

### Treat collection and disposal as separate actions

[StorageLocation](../OpenDisk/Models/HiddenSpace.swift) distinguishes files from virtual rows. Only real paths can become disposal targets. Collecting files is undoable. Confirming disposal binds the chosen method to a specific collection revision.

[FileSnapshot](../OpenDisk/Services/FileSnapshot.swift) records identity and regular-file metadata. “Keep This Copy” protects both sides of each comparison. A folder that replaces collected children inherits all their checks. If either file changes, disposal skips that target. [Duplicate tests](../OpenDiskTests/DuplicateFinderTests.swift) exercise this across nested folders.

Only successful targets leave the collection. Cancellation stops subsequent operations. Failed targets retain their error messages for review.

These checks cannot make a path-based filesystem operation atomic. Processed bytes describe the items handled. Actual free space can differ because of Trash, snapshots, and shared storage.

## Verification

Run `swift test --no-parallel` for headless tests. The [UI suite](../OpenDiskUITests/OpenDiskUITests.swift) uses a [Debug fixture](../OpenDisk/App/UITestFixture.swift) that scans a temporary folder and refuses both disposal methods. The [benchmarks](benchmarks.md) measure the main data paths in Release.
