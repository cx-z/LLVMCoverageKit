# CodeCoverageKit

`CodeCoverageKit` is a Swift Package with a pinned LLVM binary dependency for collecting LLVM coverage profiles from internal iOS builds. It snapshots `.profraw` data locally, survives app restarts and overwrite installs, uploads only after an explicit user action, and includes an optional UIKit diagnostics console.

## Package layout

```text
CodeCoverageKit/
  Package.swift
  Sources/
    CodeCoverageRuntimeBridge/  Internal Objective-C/Clang LLVM bridge
    CodeCoverageKit/            Swift runtime, storage, upload, configuration and UI
  Tests/CodeCoverageKitTests/   Host-independent contract and runtime tests
```

The package, library product and Swift module are all named `CodeCoverageKit`. `CodeCoverageRuntimeBridge` is an implementation-only target and is not a separate product.

Supported package platforms are iOS 15+ and macOS 12+. The host-facing facade and console require UIKit/iOS; macOS support exists so host-independent Package tests can run without an app.

## Host API

```swift
#if INTERNAL_COVERAGE // Host-defined for its internal Coverage Debug configuration.
import CodeCoverageKit

CodeCoverage.start()

if CodeCoverage.isAvailable {
    let console = CodeCoverage.makeConsoleViewController()
    navigationController?.pushViewController(console, animated: true)
}
#endif
```

Hosts that provide their own UI can call `CodeCoverage.snapshot(completion:)` and `CodeCoverage.uploadPending(completion:)`. The host does not access the collector, store, upload client or LLVM bridge directly.

Lifecycle collection is local-only. `start()` captures at launch, backgrounding captures again, and returning to the foreground restores persisted state. Uploading happens only through `uploadPending` or the console button; that action first creates a fresh snapshot and then serially uploads pending representatives, using gzip in all network environments. Latest-only same-launch substitution is disabled after concurrent hit-equivalence failures; all valid unconfirmed raw inputs upload individually unless the built-in enabled offline merger passes the format, budget and benefit checks. All original local files remain intact.

Version 0.1.5 requires the Coverage server to support gzip Run uploads and indexed aggregate objects with strict canonical metadata echoes. Update the server before distributing the SDK; compression failures preserve raw data and stop the batch without uncompressed fallback. Format, fallback and internal acceptance boundaries are documented in [Offline Profile Merge](Documentation/OfflineProfileMerge.md).

## Integration overview

1. Add the SDK through SwiftPM for targets that may include it in every configuration, or through CocoaPods when one app target must exclude it from Release.
2. Enable LLVM coverage mapping on the app target for the intended internal Debug configuration.
3. Call `CodeCoverage.start()` once and expose the optional console behind the host's existing debug-only condition.
4. Use `coveragectl prepare` before Archive and inject its generated `CodeCoverageBuildMetadata.json` through a build phase.
5. Use `coveragectl register` on that same Archive before signing or distribution completes.

SwiftPM remote dependency:

```swift
.package(url: "https://github.com/cx-z/CodeCoverageKit.git", exact: "<approved-version>")
```

CocoaPods Debug-only dependency:

```ruby
pod 'CodeCoverageKit',
    :git => 'https://github.com/cx-z/CodeCoverageKit.git',
    :tag => '<approved-version>',
    :configurations => ['Debug']
```

The host owns the `:configurations` boundary. Do not declare this Pod without a Debug-only configuration when Release must contain no SDK code or resources.

The metadata contains a restricted Run token. It can call only probe and Run-upload endpoints, is never displayed by the SDK, and must never be confused with an operator token. It can still be extracted from an IPA, so Coverage builds remain internal artifacts.

See [Getting Started](Documentation/GettingStarted.md), [Build and Metadata](Documentation/BuildAndMetadata.md), and [Runtime Behavior](Documentation/RuntimeBehavior.md) for executable setup details.

## Build boundaries

- SwiftPM Debug compiles the implementation behind `CODE_COVERAGE_KIT_ENABLED`; its Release source surface remains empty.
- CocoaPods compiles the same implementation only for host configurations that declare the Pod.
- Hosts requiring physical Release exclusion must use a configuration-scoped dependency and verify the final app contains no SDK symbols or Coverage Build metadata.
- The SDK does not enable coverage mapping for the host, inject metadata, sign an app, register a Build or distribute an IPA.
- The SDK accepts only private/link-local IPv4 or `.local` server roots and never uploads automatically.

## Quick acceptance

- The Coverage Debug app contains neutral Build metadata and shows the expected Cycle/Build.
- Launch and backgrounding create pending profiles without increasing the server Run count.
- An overwrite install preserves URL and pending records.
- Health and the no-business-data probe succeed on a reachable LAN.
- One explicit upload drains pending, reports no failures and creates an analyzable Run.
- Ordinary Debug and Release contain neither dynamic metadata nor a restricted token.

## Development

Use the build machine's selected Xcode by default:

```bash
cd /path/to/CodeCoverageKit

xcrun swift test --enable-code-coverage

xcrun swift build -c release

xcodebuild -scheme CodeCoverageKit \
    -destination 'generic/platform=iOS Simulator' build
```

Set `DEVELOPER_DIR=/path/to/Xcode.app/Contents/Developer` for all commands when a host project or build machine requires a specific Xcode installation.

More references:

- [Configuration](Documentation/Configuration.md)
- [Troubleshooting](Documentation/Troubleshooting.md)
- [Maintainer Guide](Documentation/MaintainerGuide.md)
- [Contributing](CONTRIBUTING.md)
- [Changelog](CHANGELOG.md)

## Current scope

This repository does not include the Coverage server, `coveragectl`, a sample app, Objective-C host APIs, ProjectRegistry, or a binary distribution. Source distribution is available through SwiftPM and CocoaPods from this repository; hosts must pin an approved version or commit.

## License

CodeCoverageKit is available under the [Apache License 2.0](LICENSE).

Offline cross-launch merging is built into the single SDK dependency and enabled by `CodeCoverage.start()`. Hosts need no second Pod/product/import or engine configuration. Provisional internal budgets and pending true-device acceptance are described in [OfflineProfileMerge](Documentation/OfflineProfileMerge.md). Current uploads preserve every unconfirmed raw input; latest-only same-launch substitution remains disabled.
