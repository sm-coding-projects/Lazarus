# Lazarus

Lazarus is a native macOS app for Apple Silicon that recovers deleted files from external drives.

> **Status: early development.** Drive selection and the privileged disk access helper work. Scanning, recovery and releases are in
> progress. See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for the design and the build order.

## Requirements

- macOS 14 Sonoma or later, Apple Silicon
- Xcode 16 or later, to build

## Building

```sh
git clone https://github.com/sm-coding-projects/Lazarus.git
cd Lazarus

# Run the unit tests for the core modules
swift test --package-path Packages/LazarusKit

# Build the app
xcodebuild -project Lazarus.xcodeproj -scheme Lazarus -configuration Debug build
```

Or open `Lazarus.xcodeproj` in Xcode and press Run.

### Bundle identifier and signing

Local builds are ad-hoc signed, so they run without an Apple Developer account. To use your own
bundle identifier (`com.<yourname>.lazarus`) and team, create `Config/Local.xcconfig`. Git ignores
this file.

```
LAZARUS_BUNDLE_ID_PREFIX = com.yourname
DEVELOPMENT_TEAM = ABCDE12345
CODE_SIGN_IDENTITY = Developer ID Application
```

## The disk access helper

Reading a raw drive needs root. Lazarus keeps the app itself unprivileged and installs a small
launch daemon, `LazarusHelper`, through `SMAppService`:

1. On first launch Lazarus asks to install the helper.
2. macOS then asks you to turn it on in **System Settings › General › Login Items & Extensions ›
   Allow in the Background**.
3. The helper only opens drives **read-only** and hands the open device to the app. It never parses
   disk data, never writes, and refuses to open the disk your Mac started up from.

To remove it, choose **Lazarus › Uninstall Disk Access Helper**, then delete the app.

Debug builds show a **Test Read** button on the drive screen. It reads the first sector through the
helper, so you can check the whole path.

## Project layout

| Path | Contents |
|---|---|
| `App/` | SwiftUI app target |
| `LazarusHelper/` | Privileged launch daemon (XPC service) |
| `Packages/LazarusKit/` | Core modules as a local Swift package: `DiskAccess` and `LazarusCore` (XPC protocol, code-signing requirements) now, with `FilesystemParsers`, `CarvingEngine`, and `RecoveryWriter` to come |
| `Config/` | Shared build settings |
| `docs/` | Architecture notes |

## License

MIT. See [LICENSE](LICENSE).
