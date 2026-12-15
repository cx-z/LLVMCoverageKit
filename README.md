# LLVMCoverageKit

**English** | [简体中文](README.zh-CN.md)

LLVMCoverageKit is the iOS Runtime Code Coverage SDK for CodeCoverageHub, based on LLVM Source-based Code Coverage. It provides local Code Coverage Collection, persistent profiles, and explicit upload for centralized analysis.

Designed for Real-device Testing and Manual QA Testing in internal iOS builds, it records execution outside an IDE coverage session. CodeCoverageServer owns Code Coverage Analysis and Git Diff Coverage; Web reports and GitLab Merge Request Coverage display the resulting line coverage.

**The iOS LLVM coverage collection SDK for CodeCoverageHub.**

Part of [CodeCoverageHub](https://github.com/cx-z/CodeCoverageHub/blob/main/README.md), this SDK collects LLVM profiles in internal iOS test packages, persists snapshots locally, and uploads them to [CodeCoverageServer](https://github.com/cx-z/CodeCoverageServer/blob/main/README.md) on explicit user action. The server combines registered Builds and GitLab MRs to produce reports. The SDK includes an optional UIKit diagnostics console.

The Swift Package, library product, Swift module, and CocoaPods Pod are all `CodeCoverageKit`. iOS 15+ is supported. Package support for macOS 12+ enables host-independent tests; host APIs and the console require UIKit / iOS.

## Relationship to Hub and the server

| Project | Responsibility |
| --- | --- |
| [CodeCoverageHub](https://github.com/cx-z/CodeCoverageHub/blob/main/README.md) | Platform introduction, architecture, and overall integration navigation |
| LLVMCoverageKit (this repository) | Local collection, persistence, restricted Run uploads, and diagnostics console |
| [CodeCoverageServer](https://github.com/cx-z/CodeCoverageServer/blob/main/README.md) | Project and Cycle registration, Build / Run receipt, LLVM analysis, historical mapping, and reports |
| [GitLabCoverageExtension](https://github.com/cx-z/GitLabCoverageExtension/blob/main/README.md) | Optional MR diff line coverage presentation using server results |
| [JaCoCoCoverageKit](https://github.com/cx-z/JaCoCoCoverageKit/blob/main/README.md) | Companion mobile collection component |

```mermaid
flowchart LR
    Build["coveragectl + Xcode"] -->|"Register Build / Mach-O / dSYM"| Server["CodeCoverageServer"]
    Build -->|"Inject Build metadata"| App["iOS App + LLVMCoverageKit"]
    App -->|"User-initiated profile Run upload"| Server
    Server --> Web["Web reports"]
    Server --> Extension["GitLabCoverageExtension"]
```

The host depends only on the SDK; the server and extension run independently. The SDK does not read a developer's Git checkout, register Archive artifacts, or calculate MR coverage. `coveragectl` owns build identity, metadata, and Build registration; the server validates and analyzes. See [Build and Metadata](Documentation/BuildAndMetadata.md) for the responsibility split.

## Prerequisites

1. Deploy a compatible service using the [server guide](https://github.com/cx-z/CodeCoverageServer/blob/main/README.md), register the application project, and submit an MR in Web to obtain a `cycle_id`.
2. Prepare host-supported Xcode, an internal Coverage Debug configuration, and compatible `coveragectl` tooling. This repository does not include that build tool. If your selected version lacks public acquisition instructions, clarify availability through [this repository's Issues](https://github.com/cx-z/LLVMCoverageKit/issues) before continuing.
3. Confirm server support for the SDK upload formats. Version 0.1.5 requires gzip Runs, indexed aggregate objects, and strict canonical metadata echoes. Update the compatible server before distributing SDK test packages.

One service can receive iOS and Android data, but LLVM profiles enter only the matching LLVM pipeline. Reachability alone does not prove project, Build, or analysis dependency readiness.

## Add the dependency

Use SwiftPM for targets allowed to include the dependency in every configuration:

```swift
.package(url: "https://github.com/cx-z/LLVMCoverageKit.git", exact: "<approved-version>")
```

Xcode cannot restrict a Swift Package product dependency by build configuration on one App Target. When Release must physically exclude the SDK, use a configuration-scoped dependency, for example CocoaPods:

```ruby
pod 'CodeCoverageKit',
    :git => 'https://github.com/cx-z/LLVMCoverageKit.git',
    :tag => '<approved-version>',
    :configurations => ['Debug']
```

Replace the example version and configuration with your approved version and internal test configuration. The host owns the `:configurations` boundary; do not omit it when Release must exclude SDK code. Link only `CodeCoverageKit`, without directly depending on the internal `CodeCoverageRuntimeBridge`.

## Host integration steps

1. Enable LLVM coverage mapping on the host App Target's internal test configuration. Set `ENABLE_CODE_COVERAGE` and `CLANG_COVERAGE_MAPPING` as described in [Getting Started](Documentation/GettingStarted.md).
2. Call `CodeCoverage.start()` once behind the host's Debug condition and expose the console.
3. Run `coveragectl prepare` before Archive and inject its generated `CodeCoverageBuildMetadata.json` into the App Bundle through a host build phase.
4. Run `coveragectl register` on the same Archive and distribute only after registration and GET verification succeed. Verify metadata after IPA export as documented.
5. Install the registered Coverage Debug package, confirm Cycle / Build identity in the console, run tests, and upload explicitly.

Host API example:

```swift
#if INTERNAL_COVERAGE
import CodeCoverageKit

CodeCoverage.start()

if CodeCoverage.isAvailable {
    let console = CodeCoverage.makeConsoleViewController()
    navigationController?.pushViewController(console, animated: true)
}
#endif
```

`INTERNAL_COVERAGE` is defined by the host for authorized internal test configurations. Custom UIs can call `CodeCoverage.snapshot(completion:)` and `CodeCoverage.uploadPending(completion:)`; do not access the internal collector, store, upload client, or LLVM bridge directly.

## Collection, uploads, and server analysis

- `start()` begins local collection, background transitions snapshot again, and relaunch restores persisted records. Lifecycle collection does not access the network; overwrite installs preserve pending data.
- `uploadPending` or the console first creates a fresh snapshot, then serially sends pending objects. Every Run request uses multipart gzip. Compression failure preserves raw data and stops the batch without uncompressed fallback.
- The single SDK dependency includes a pinned LLVM merge engine, enabled by `CodeCoverage.start()`. No second Pod, product, import, or host engine configuration is needed.
- Same-Build cross-launch offline merging must pass format, budget, and benefit checks; otherwise raw objects upload individually. Same-launch latest-only substitution remains disabled, and valid unconfirmed raw inputs retain upload eligibility.
- Provenance is confirmed delivered only after a strict receipt is validated and persisted; original local materials remain intact. See [Offline Profile Merge](Documentation/OfflineProfileMerge.md) for budgets, fallback, and device verification boundaries.
- The SDK never merges profiles across Builds. The server analyzes each Build independently and decides historical inheritance using source and mapping evidence.

Metadata contains only a restricted Run token for probe and Run upload endpoints, not packaging or operator credentials. The SDK never displays it, but it can still be extracted from an internal IPA; Coverage packages must remain internal artifacts.

## Build and support boundaries

- SwiftPM Debug compiles the implementation behind `CODE_COVERAGE_KIT_ENABLED`; the Release source surface is empty. Physical exclusion still requires configuration isolation and inspection of the final app.
- CocoaPods compiles the same implementation only for host-declared configurations.
- Ordinary Debug and Release inject no dynamic metadata or restricted Token. Release contains no Debug entry or callable SDK facade.
- The SDK does not enable host coverage mapping, inject metadata, sign apps, register Builds, or distribute IPAs.
- User-configurable server addresses accept only private / link-local IPv4 or `.local` roots. The SDK never uploads automatically.
- This repository includes no Objective-C host API, sample app, server, ProjectRegistry, or binary distribution. Source dependencies must pin a reviewed version or commit.

## Integration completion checks

- The test package contains correct Build metadata and the console shows the expected Cycle / Build.
- Launch and background transitions increase local pending without increasing server Run counts.
- Relaunch and overwrite installation preserve pending records; health and no-business-data probe actions work.
- An explicit upload receives valid receipts and the server produces successful analysis for it.
- Ordinary Debug / Release contain no dynamic metadata or restricted Token, and Release meets host dependency isolation requirements.

## Documentation and development

| Goal | Documentation |
| --- | --- |
| Complete integration steps | [Getting Started](Documentation/GettingStarted.md) |
| Build identity and metadata | [Build and Metadata](Documentation/BuildAndMetadata.md) |
| Server address and snapshot uploads | [Configuration](Documentation/Configuration.md), [Runtime Behavior](Documentation/RuntimeBehavior.md) |
| Offline merging and fallback | [Offline Profile Merge](Documentation/OfflineProfileMerge.md) |
| Troubleshooting and maintenance | [Troubleshooting](Documentation/Troubleshooting.md), [Maintainer Guide](Documentation/MaintainerGuide.md) |
| Contribution and version changes | [Contributing](CONTRIBUTING.md), [Changelog](CHANGELOG.md) |

The repository contains `Package.swift`, the Swift runtime, an internal Objective-C / Clang bridge, and host-independent tests. Using the selected Xcode, run from this repository root:

```bash
xcrun swift test --enable-code-coverage
xcrun swift build -c release
xcodebuild -scheme CodeCoverageKit \
    -destination 'generic/platform=iOS Simulator' build
```

Set `DEVELOPER_DIR=/path/to/Xcode.app/Contents/Developer` for these commands when a specific Xcode is required. Automated builds do not replace real-device lifecycle, permission, weak-network, resource-budget, or sudden-reboot verification.

## License

[Apache License 2.0](LICENSE).
