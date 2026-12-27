# Performance benchmarks

Run the [benchmark suite](../OpenDiskBenchmarks/Benchmarks.swift) from the repository root on macOS with Xcode installed.

```sh
OPENDISK_BENCHMARKS=1 swift test -c release --no-parallel --filter OpenDiskBenchmarks
```

The suite runs headlessly. It builds a deterministic tree in memory and writes duplicate files to a temporary directory that it removes after the run. Ordinary unit tests skip these workloads.

| Workload | Input |
| --- | --- |
| Tree construction and size rollup | 10 folders with 100,000 files each |
| Compaction | Three of those folders detached |
| Index construction and queries | One million filenames, a query matching every file, and a query matching one file |
| Directory sorting | 100,000 entries with repeated sizes and shuffled names |
| Chart construction | The complete tree with normal visibility thresholds |
| Cache encoding and decoding | The same tree serialized in memory |
| Duplicate detection | Eight pairs of 1 MiB files |

## Reading a result

Each row reports the median of three timed runs after one warm-up. **Process peak** is the highest resident memory use since the test process started. Later rows inherit earlier peaks. Use Instruments for allocations attributable to one operation.

For a comparison, run the base and changed revisions on the same Mac with the same Xcode version. Keep power settings and background activity consistent. Repeat the comparison if the difference is small.

[CI](../.github/workflows/macos.yml) writes the table to the GitHub Actions run summary. The compatibility check excludes the benchmark job. Investigate repeatable changes before choosing thresholds. These workloads measure individual operations, so use a separate real-volume scan to evaluate end-to-end scan speed.
