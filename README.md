<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/logo-dark.svg">
  <img src="docs/logo.svg" alt="OpenDisk" width="360">
</picture>

<p>See what's filling up your Mac and clear it out. Free and open source.</p>

[![release](https://img.shields.io/github/release/137137137/OpenDisk.svg?style=flat)](https://github.com/137137137/OpenDisk/releases/latest)
[![license](https://img.shields.io/github/license/137137137/OpenDisk.svg)](LICENSE)
[![platform](https://img.shields.io/badge/macOS-14%2B-blue.svg?style=flat)](#install)
[![GitHub downloads](https://img.shields.io/github/downloads/137137137/OpenDisk/total?label=github%20downloads)](https://github.com/137137137/OpenDisk/releases)

<a href="https://opendisk.app"><img src="docs/link-download.svg" alt="Download" height="84"></a>
&nbsp;
<a href="https://apps.apple.com/app/opendisk/id6793260558"><img src="docs/link-app-store.svg" alt="Mac App Store" height="84"></a>
&nbsp;
<a href="https://formulae.brew.sh/cask/opendisk"><img src="docs/link-homebrew.svg" alt="Homebrew" height="84"></a>

<br/><br/>

<img src="docs/demo.gif" alt="OpenDisk scanning a sample drive, sped up, first filling in the ring chart, then filling in the treemap" width="860"/>

</div>

OpenDisk scans your drive and shows you where the space went, so you can find the big stuff and delete it. It's a free alternative to DaisyDisk, and it scans about twice as fast.

## Install

<p align="center">
  <a href="https://opendisk.app/downloads/OpenDisk.zip"><img src="docs/download-badge.svg" alt="Direct download: OpenDisk.zip" height="48"></a>
  &nbsp;&nbsp;
  <a href="https://formulae.brew.sh/cask/opendisk"><img src="docs/homebrew-badge.svg" alt="Install with Homebrew" height="48"></a>
  &nbsp;&nbsp;
  <a href="https://apps.apple.com/app/opendisk/id6793260558"><img src="docs/mac-app-store-badge.svg" alt="Download on the Mac App Store" height="48"></a>
</p>

```sh
brew install --cask opendisk
```

- **Direct download and Homebrew** scan your whole Mac. The app offers to move itself into Applications and updates itself.
- **Mac App Store** runs in Apple's sandbox, so it only scans the drives and folders you pick.

Requires macOS 14 or later, on Apple Silicon or Intel.

## Features

- Scan a 1 TB drive in about 17 seconds. Results fill in while it's still scanning.
- Rescan in a couple of seconds, because OpenDisk only looks at what changed since last time.
- Switch between **Rings** and **Treemap** with the two chart buttons in the toolbar, at the top right of the window. Color the treemap by folder or by file kind in **Settings → Chart**.
- Click into any folder to dig deeper, and hover to see exact sizes.
- Search every file on the drive by name, with results as you type.
- Drag files into the Collector and press ⌥⌘L to pin the list for review. Move them to Trash or delete them permanently. Failed items stay in the list with an explanation.
- See purgeable space and caches, so the numbers match what macOS reports.
- See external drives as soon as you plug them in.

<p align="center">
  <img src="docs/treemap.png" alt="OpenDisk’s treemap shows Projects as the largest folder in Studio, with Short Film and Podcast nested inside." width="860"/>
  <br/>
  <em>In this sample treemap, rectangle size shows disk usage. Click a folder’s name to open it.</em>
</p>

## Speed

Full scan of a 1 TB drive on an Apple Silicon Mac, with a cold cache.

| App | Time |
| :-- | --: |
| **OpenDisk** | **17s** |
| DaisyDisk | 37s |

Rescanning the same drive with OpenDisk is 20 to 28 times faster than the first scan.

## Good to know

**Why does it need Full Disk Access?** Without it, macOS hides parts of the disk and the totals come up short. OpenDisk asks on first launch. You can also turn it on in System Settings > Privacy & Security > Full Disk Access.

**Is deleting safe?** Review the Collector before you confirm. You can move items to the Trash or delete them permanently. OpenDisk reports the size of the items it processed. The change in available space can differ, especially with APFS snapshots or shared files. Items in the Trash still use space until you empty it. OpenDisk won't let you delete system folders, your home folder, or your Library.

**Does it send any data?** No. The downloaded version checks opendisk.app for updates, and that's the only network request it makes. There are no analytics or accounts.

## Build from source

You need Xcode 16 or later. Xcode 26 or later enables the macOS 26 features (Liquid Glass, scroll edge effects).

```sh
git clone https://github.com/137137137/OpenDisk.git
cd OpenDisk
xcodebuild -project OpenDisk.xcodeproj -scheme OpenDisk CODE_SIGNING_ALLOWED=NO build
```

Or open `OpenDisk.xcodeproj` in Xcode and press Run.

## Compatibility checks

OpenDisk supports macOS 14 and later. [OpenDisk CI](.github/workflows/macos.yml) runs on pull requests and pushes to `main`.

- It builds both Release apps (direct download and Mac App Store) for Apple Silicon and Intel with a macOS 14.0 deployment target. Code that uses an API newer than macOS 14 without an availability check fails this build.
- It checks that both app bundles and each executable architecture still declare macOS 14.0 as their minimum.
- It runs the unit tests on macOS 27 and on macOS 15, the oldest macOS that GitHub hosts.
- It exercises navigation, search, selection, the Collector, and scan cancellation on macOS 26 using temporary files.
- It reports [Release benchmarks](docs/benchmarks.md) separately from the `macOS compatibility` check.

[GitHub retired its macOS 14 runners](https://github.blog/changelog/2026-10-01-github-actions-macos-14-runner-image-retirement/), so nothing runs on Sonoma itself. Testing there still needs a Mac or VM running Sonoma.

Run the builds and headless unit tests from the repository root.

```sh
bash .github/ci/build-macos.sh
swift test --no-parallel
```

`swift test` runs the unit tests without launching OpenDisk. The Swift package leaves out the app entry point and the UI tests.

## How it's fast

- It reads directory entries in bulk with `getattrlistbulk(2)` instead of calling `stat` on every file.
- It runs a small pool of readers, about 8 for a whole drive. APFS locks directory reads, so adding more threads makes it slower.
- It stops at mount points and snapshots, so scanning `/` never counts the same disk twice.
- It keeps each finished scan and replays filesystem events on the next run, so it only rescans folders that changed.

## Contributing

Bug reports and pull requests are welcome. For bigger changes, open an issue first so we can agree on the approach.

See the [architecture guide](docs/architecture.md) for design decisions and the [benchmark guide](docs/benchmarks.md) for measuring a change.

To report a security problem, please follow the [security policy](SECURITY.md) instead of opening a public issue.

## Star history

<a href="https://star-history.com/#137137137/OpenDisk&Date">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/svg?repos=137137137/OpenDisk&type=Date&theme=dark" />
    <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/svg?repos=137137137/OpenDisk&type=Date" />
    <img alt="Star history chart" src="https://api.star-history.com/svg?repos=137137137/OpenDisk&type=Date" />
  </picture>
</a>

## License

[MIT](LICENSE). Updates use [Sparkle](https://sparkle-project.org). Thanks to [inket/FullDiskAccess](https://github.com/inket/FullDiskAccess).
