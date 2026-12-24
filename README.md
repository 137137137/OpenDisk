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

<a href="https://opendisk.app"><b>Download</b></a> &nbsp;·&nbsp;
<a href="https://apps.apple.com/app/opendisk/id6793260558">Mac App Store</a> &nbsp;·&nbsp;
<a href="https://formulae.brew.sh/cask/opendisk">Homebrew</a>

<br/><br/>

<img src="docs/demo.gif" alt="OpenDisk scanning a Mac, zooming into a folder, and collecting Caches for deletion" width="860"/>

</div>

OpenDisk scans your drive and shows you where the space went, so you can find the big stuff and delete it. It's a free alternative to DaisyDisk, and it scans about twice as fast.

## Install

**Download** from [opendisk.app](https://opendisk.app), unzip, and open it. It offers to move itself into Applications and updates itself.

**Homebrew**

```sh
brew install --cask opendisk
```

**Mac App Store:** [OpenDisk on the App Store](https://apps.apple.com/app/opendisk/id6793260558). Apple's sandbox means this version only scans the drives and folders you pick, so the download is the better choice if you want to scan your whole Mac.

Requires macOS 14 or later, on Apple Silicon or Intel.

## What you can do with it

- Scan a 1 TB drive in about 17 seconds. Results fill in while it's still scanning.
- Rescan in a couple of seconds, because OpenDisk only looks at what changed since last time.
- Click into any folder to dig deeper, and hover to see exact sizes.
- Search every file on the drive by name, with results as you type.
- Drag things you don't need into the Collector, see how much space you'll get back, and delete them all at once.
- See purgeable space and caches, so the numbers match what macOS reports.
- See external drives as soon as you plug them in.

## Speed

Full scan of a 1 TB drive on an Apple Silicon Mac, with a cold cache.

| App | Time |
| :-- | --: |
| **OpenDisk** | **17s** |
| DaisyDisk | 37s |

Rescanning the same drive with OpenDisk is 20 to 28 times faster than the first scan.

## Good to know

**Why does it need Full Disk Access?** Without it, macOS hides parts of the disk and the totals come up short. OpenDisk asks on first launch. You can also turn it on in System Settings > Privacy & Security > Full Disk Access.

**Is deleting safe?** When you empty the Collector you choose between deleting permanently, which frees the space right away, and moving to the Trash, which lets you put things back later. Either way, check what's in it first. OpenDisk won't let you delete system folders, your home folder, or your Library.

**Can it clean archived AI chats?** After a completed home-folder or whole-disk scan in the downloaded version, Purgeable Space lists recognized archived local sessions older than two days from Claude Desktop, Claude Code, Kimi Code, Cursor, Goose, and OpenCode. Review each group in the Collector before pruning. Records are checked again before removal; changed, malformed, or symlinked records are skipped. Support is limited to recognized local schemas, covered by synthetic session fixtures rather than every release of the affected apps. Quit the affected apps and agents before cleanup: revalidation does not lock their files against concurrent updates. If the window subtitle says **AI session scan incomplete**, results cover only the stores that could be read; close the affected apps and rescan.

Session files can move to the Trash, while session index and database entries are removed permanently. Restoring files from the Trash does not restore their index entries. Database rows are backed up under `~/.local/share/opendisk/session-backups`; these private backups contain chat data and have no automatic restore command. The application folders and database files stay in place. Reclaimable bytes are unknown for database-only entries, and removing rows does not immediately shrink a SQLite database file. A failure can leave some files already moved or removed; rescan before retrying.

Automatic cleanup covers local storage only. Codex is excluded because its deletion API can affect related threads and provider-managed state beyond the reviewed local archive. OpenDisk does not invoke that deletion API or delete cloud chats.

**Does it send any data?** No. The downloaded version checks opendisk.app for updates, and that's the only network request it makes. There are no analytics or accounts.

## Build from source

You need Xcode 16 or later. Xcode 26 or later enables the macOS 26 features (Liquid Glass, scroll edge effects).

```sh
git clone https://github.com/137137137/OpenDisk.git
cd OpenDisk
xcodebuild -project OpenDisk.xcodeproj -scheme OpenDisk CODE_SIGNING_ALLOWED=NO build
```

Or open `OpenDisk.xcodeproj` in Xcode and press Run.

## How it's fast

- It reads directory entries in bulk with `getattrlistbulk(2)` instead of calling `stat` on every file.
- It runs a small pool of readers, about 8 for a whole drive. APFS locks directory reads, so adding more threads makes it slower.
- It stops at mount points and snapshots, so scanning `/` never counts the same disk twice.
- It keeps each finished scan and replays filesystem events on the next run, so it only rescans folders that changed.

## Contributing

Bug reports and pull requests are welcome. For bigger changes, open an issue first so we can agree on the approach.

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
