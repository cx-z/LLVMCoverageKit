# Bundled LLVM instrumentation profile library

This SDK-owned static XCFramework is built from official LLVM 20.1.8 sources using the build script recorded below and the production C bridge. `Tools/ProfileMerge/build.py` is the current maintenance entry point. The library is not the App instrumentation runtime. No LLVM source patches are applied.

Slices: iOS arm64, iOS Simulator arm64/x86_64, macOS arm64/x86_64. Deployment targets: iOS 15, macOS 12. Recipe: Xcode 26.3, CMake 3.31.6, Ninja 1.11.1.4; MinSizeRel, EH/RTTI enabled, hidden visibility, profile-data static dependency closure. The build script pins and authenticates LLVM and CMake source archives.

`checksums.json` schema 1 separates artifact build provenance from current maintenance-tool integrity:

- `files` binds the versioned binary/header/license/documentation files; `bridge_sha256` binds the production bridge source.
- `build_script_sha256` retains the original recorded build-source hash. `build_script_source` points to its exact historical bytes in `BuildSources/build.py.txt`. `build_script_source_revision` identifies a Git source version containing those matching bytes, not a claim that the build ran at that commit.
- `maintenance_tools` independently binds the current repository-relative `build.py` and its `paths.py` helper. A path/CLI maintenance change does not rewrite the historical build hash or imply that the binaries were rebuilt.

The historical snapshot is preserved as text for audit only; it is never executed. It allows offline verification of the recorded source without `.git` history. The maintenance-path adaptation changed the current script while the bundled libraries and recorded source hash stayed unchanged; both source versions are now explicitly distinguished.

Run `python3 Tools/ProfileMerge/verify_vendor.py` from this SDK checkout, or invoke that script by absolute path from another cwd. The verifier reads files only, uses bounded hashing, exits nonzero on drift/missing evidence, and never builds/downloads LLVM or modifies the manifest. Run its regression suite with `python3 -m unittest discover -s Tools/ProfileMerge/tests -v`.

Both CocoaPods and the root Swift Package consume the same library artifact. `NOTICE.txt` combines the SDK and LLVM notices for CocoaPods acknowledgements; LLVM is Apache-2.0 WITH LLVM-exception.

The bridge accepts supported single-segment raw v10 inputs. Additional aligned raw header signatures cause conservative fallback before LLVM iteration, which can otherwise hide empty concatenated segments. See `Documentation/OfflineProfileMerge.md` for the complete format and acceptance boundaries.

For a maintenance-only tool change, review the diff, update only the corresponding `maintenance_tools` hashes, and run the verifier/tests; preserve the artifact hashes and historical build-source snapshot. For a new library build, use a fresh directory, run the production bridge and fixed-binary hit-equivalence validation, replace the framework/license and exact build-source snapshot, and update provenance/checksums together. Do not refresh artifact hashes merely to silence an unexplained mismatch. Commit the actual static library slices, not LFS pointers or machine-specific active configuration. The complete multi-architecture dependency occupies about 145 MB before Git compression; this is not the linked App increment. Device equality, performance and sudden-reboot acceptance remain separate.
