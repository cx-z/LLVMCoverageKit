import Foundation
import CryptoKit
import Darwin
import XCTest
@testable import CodeCoverageKit

final class CoverageRetirementTests: XCTestCase {
    /// Direct completion retires bytes before its manifest, without waiting for analyzability or deleting device identity.
    func testDirectCompletionRetiresPayloadThenManifest() throws {
        let (t_root, t_store, t_records) = try p_fixture()
        defer { try? FileManager.default.removeItem(at: t_root) }
        let t_record = try p_uploaded(t_records[0], store: t_store)
        var t_removed: [String] = []
        let t_cleanup = try CoverageSnapshotStore(rootURL: t_root, durability: CoverageDurableFile(removalFault: { t_step, t_url in
            if t_step == .beforeRemove { t_removed.append(t_url.lastPathComponent) }
        }))
        let t_result = try t_cleanup.retireCompletedData()
        XCTAssertNil(t_result.error)
        XCTAssertEqual(t_removed.prefix(2), [t_record.runID + ".profraw", t_record.runID + ".json"])
        XCTAssertEqual(t_result.records.map(\.runID), [t_records[1].runID])
        XCTAssertTrue(FileManager.default.fileExists(atPath: t_root.appendingPathComponent("device.json").path))
        XCTAssertNil(try t_cleanup.retireCompletedData().error)
    }

    /// A strict aggregate receipt alone permits exact-source retirement while unrelated raw records remain pending.
    func testAggregateRetiresExactSourcesWithoutRelabellingRaw() throws {
        let (t_root, t_store, t_records) = try p_fixture(count: 3)
        defer { try? FileManager.default.removeItem(at: t_root) }
        let t_aggregate = try p_aggregate(Array(t_records.prefix(2)), store: t_store)
        try p_confirm(t_aggregate, store: t_store)
        let t_receiptURL = t_root.appendingPathComponent("receipts/\(t_aggregate.runID).json")
        let t_cleanup = try CoverageSnapshotStore(rootURL: t_root, durability: CoverageDurableFile(removalFault: { t_step, t_url in
            if t_step == .beforeRemove && t_url.pathExtension == "profraw" {
                let t_manifest = t_url.deletingPathExtension().appendingPathExtension("json")
                let t_record = try JSONDecoder().decode(CoverageSnapshotRecord.self, from: Data(contentsOf: t_manifest))
                XCTAssertEqual(t_record.uploadStatus, .pending)
                XCTAssertTrue(FileManager.default.fileExists(atPath: t_receiptURL.path))
            }
        }))
        let t_result = try t_cleanup.retireCompletedData()
        XCTAssertNil(t_result.error)
        XCTAssertEqual(t_result.records.map(\.runID), [t_records[2].runID])
        XCTAssertFalse(FileManager.default.fileExists(atPath: t_receiptURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: try t_store.aggregateDirectory(t_aggregate).path))
    }

    /// Every unlink/sync/flush interruption leaves usable confirmation until the remaining responsibility is finished.
    func testAggregateRemovalFaultsRecoverIdempotently() throws {
        for t_boundary in CoverageDurableFile.RemovalBoundary.allCases {
            for t_target in ["raw", "manifest", "payload.profdata", "object.json", "receipt"] {
                let (t_root, t_store, t_records) = try p_fixture()
                defer { try? FileManager.default.removeItem(at: t_root) }
                let t_aggregate = try p_aggregate(t_records, store: t_store)
                try p_confirm(t_aggregate, store: t_store)
                let t_name = t_target == "raw" ? t_records[0].runID + ".profraw" :
                    t_target == "manifest" ? t_records[0].runID + ".json" :
                    t_target == "receipt" ? t_aggregate.runID + ".json" : t_target
                var t_injected = false
                let t_faultStore = try CoverageSnapshotStore(rootURL: t_root, durability: CoverageDurableFile(removalFault: { t_step, t_url in
                    if !t_injected && t_step == t_boundary && t_url.lastPathComponent == t_name {
                        t_injected = true
                        throw CocoaError(.fileWriteUnknown)
                    }
                }))
                XCTAssertNotNil(try t_faultStore.retireCompletedData().error)
                XCTAssertTrue(t_injected)
                if t_target != "receipt" {
                    XCTAssertTrue(FileManager.default.fileExists(atPath: t_root.appendingPathComponent("receipts/\(t_aggregate.runID).json").path),
                        "Failed dependency deletion must retain its receipt even if unlink already happened: \(t_boundary), \(t_target)")
                }
                let t_restarted = try CoverageSnapshotStore(rootURL: t_root)
                let t_restored = try t_restarted.loadRecords()
                let t_delivered = t_restarted.deliveredSourceIDs(records: t_restored)
                XCTAssertTrue(CoverageUploadPlan(records: t_restored, validRunIDs: [], deliveredRunIDs: t_delivered).records.isEmpty)
                XCTAssertNil(try t_restarted.retireCompletedData().error)
                XCTAssertTrue(try t_restarted.loadRecords().isEmpty)
                XCTAssertTrue(t_restarted.deliveredSourceIDs(records: []).isEmpty)
                XCTAssertNil(try t_restarted.retireCompletedData().error)
            }
        }
    }

    /// Direct uploaded manifests remain authoritative after raw deletion fails or stops at any durability boundary.
    func testDirectRemovalFaultsNeverRestorePendingOrMissingPayload() throws {
        for t_boundary in CoverageDurableFile.RemovalBoundary.allCases {
            let (t_root, t_store, t_records) = try p_fixture()
            defer { try? FileManager.default.removeItem(at: t_root) }
            _ = try p_uploaded(t_records[0], store: t_store)
            let t_faultStore = try CoverageSnapshotStore(rootURL: t_root, durability: CoverageDurableFile(removalFault: { t_step, t_url in
                if t_step == t_boundary && t_url.lastPathComponent == t_records[0].runID + ".profraw" { throw CocoaError(.fileWriteUnknown) }
            }))
            XCTAssertNotNil(try t_faultStore.retireCompletedData().error)
            let t_restarted = try CoverageSnapshotStore(rootURL: t_root)
            XCTAssertEqual(try t_restarted.loadRecords().first { $0.runID == t_records[0].runID }?.uploadStatus, .uploaded)
            XCTAssertNil(try t_restarted.retireCompletedData().error)
            XCTAssertEqual(try t_restarted.loadRecords().map(\.runID), [t_records[1].runID])
        }
    }

    /// Old rejected objects pin only small direct completion records until every source is independently delivered.
    func testOldRejectedObjectRetiresAfterSeparateDirectConfirmations() throws {
        let (t_root, t_store, t_records) = try p_fixture()
        defer { try? FileManager.default.removeItem(at: t_root) }
        var t_old = try p_aggregate(t_records, store: t_store)
        t_old.permanentError = "fixture conflict"
        try t_store.saveAggregateState(t_old)
        _ = try p_uploaded(t_records[0], store: t_store)
        XCTAssertNil(try t_store.retireCompletedData().error)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try t_store.profileURL(record: t_records[0]).path))
        XCTAssertEqual(try t_store.loadRecords().count, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: try t_store.aggregateDirectory(t_old).path))
        let t_restarted = try CoverageSnapshotStore(rootURL: t_root)
        _ = try p_uploaded(t_records[1], store: t_restarted)
        XCTAssertNil(try t_restarted.retireCompletedData().error)
        XCTAssertTrue(try t_restarted.loadRecords().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try t_store.aggregateDirectory(t_old).path))
    }

    /// A self-contained receipt stays only as long as an older unconfirmed object needs one of its source identities.
    func testOldTimeoutObjectPinsReceiptAcrossPartialRetirement() throws {
        let (t_root, t_store, t_records) = try p_fixture(count: 3)
        defer { try? FileManager.default.removeItem(at: t_root) }
        let t_old = try p_aggregate(Array(t_records.prefix(2)), store: t_store)
        let t_new = try p_aggregate([t_records[0], t_records[2]], store: t_store)
        try p_confirm(t_new, store: t_store)
        XCTAssertNil(try t_store.retireCompletedData().error)
        XCTAssertEqual(try t_store.loadRecords().map(\.runID), [t_records[1].runID])
        XCTAssertEqual(t_store.deliveredSourceIDs(records: []), Set([t_records[0].runID, t_records[2].runID]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: try t_store.aggregateDirectory(t_new).path))
        let t_restarted = try CoverageSnapshotStore(rootURL: t_root)
        _ = try p_uploaded(t_records[1], store: t_restarted)
        XCTAssertNil(try t_restarted.retireCompletedData().error)
        XCTAssertTrue(try t_restarted.loadRecords().isEmpty)
        XCTAssertTrue(t_restarted.deliveredSourceIDs(records: []).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try t_store.aggregateDirectory(t_old).path))
    }

    /// Deleting an independently completed old object must finish before direct confirmation manifests are released.
    func testOldObjectDeletionFailureProtectsIndependentEvidence() throws {
        for t_boundary in CoverageDurableFile.RemovalBoundary.allCases {
            let (t_root, t_store, t_records) = try p_fixture()
            defer { try? FileManager.default.removeItem(at: t_root) }
            let t_old = try p_aggregate(t_records, store: t_store)
            for t_record in t_records { _ = try p_uploaded(t_record, store: t_store) }
            let t_faultStore = try CoverageSnapshotStore(rootURL: t_root, durability: CoverageDurableFile(removalFault: { t_step, t_url in
                if t_step == t_boundary && t_url.lastPathComponent == "object.json" { throw CocoaError(.fileWriteUnknown) }
            }))
            XCTAssertNotNil(try t_faultStore.retireCompletedData().error)
            XCTAssertEqual(try t_store.loadRecords().count, 2)
            XCTAssertNil(try t_store.retireCompletedData().error)
            XCTAssertTrue(try t_store.loadRecords().isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: try t_store.aggregateDirectory(t_old).path))
        }
    }

    /// Pending/permanent/retryable raw and rejected aggregate materials never retire just because a request failed.
    func testUnconfirmedAndFailedMaterialsRemain() throws {
        let (t_root, t_store, t_records) = try p_fixture(count: 3)
        defer { try? FileManager.default.removeItem(at: t_root) }
        for (t_index, t_status) in [CoverageSnapshotRecord.UploadStatus.pending, .failedRetryable, .failedPermanent].enumerated() {
            var t_record = t_records[t_index]
            t_record.uploadStatus = t_status
            try t_store.update(record: t_record)
        }
        var t_old = try p_aggregate(Array(t_records.prefix(2)), store: t_store)
        t_old.permanentError = "fixture 409"
        try t_store.saveAggregateState(t_old)
        XCTAssertNil(try t_store.retireCompletedData().error)
        XCTAssertEqual(try t_store.loadRecords().count, 3)
        for t_record in t_records { try t_store.validateProfile(record: t_record) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: try t_store.aggregateDirectory(t_old).appendingPathComponent("payload.profdata").path))
    }

    /// Receipt/source mismatch and physical payload drift retain the anomalous data and its completion evidence.
    func testMismatchesNeverAuthorizeDeletion() throws {
        let (t_root, t_store, t_records) = try p_fixture()
        defer { try? FileManager.default.removeItem(at: t_root) }
        let t_aggregate = try p_aggregate(t_records, store: t_store)
        try p_confirm(t_aggregate, store: t_store)
        var t_changed = t_records[0]
        t_changed.captureSequence = 99
        try t_store.update(record: t_changed)
        try Data("unexpected changed raw".utf8).write(to: t_store.profileURL(record: t_records[1]))
        XCTAssertNotNil(try t_store.retireCompletedData().error)
        XCTAssertEqual(try t_store.loadManifests().count, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: t_root.appendingPathComponent("receipts/\(t_aggregate.runID).json").path))
        for t_record in t_records { XCTAssertTrue(FileManager.default.fileExists(atPath: try t_store.profileURL(record: t_record).path)) }
    }

    /// Corrupt receipts retain unconfirmed bytes, and unconfirmed missing raw still produces a real recovery error.
    func testCorruptReceiptAndUnconfirmedMissingRawAreNotCleanup() throws {
        let (t_root, t_store, t_records) = try p_fixture()
        defer { try? FileManager.default.removeItem(at: t_root) }
        let t_aggregate = try p_aggregate(t_records, store: t_store)
        try p_confirm(t_aggregate, store: t_store)
        try Data("corrupt".utf8).write(to: t_root.appendingPathComponent("receipts/\(t_aggregate.runID).json"))
        XCTAssertEqual(try t_store.retireCompletedData().records.count, 2)
        try FileManager.default.removeItem(at: t_store.profileURL(record: t_records[0]))
        XCTAssertThrowsError(try t_store.loadRecords())
    }

    /// Overlapping valid receipts remain valid as another receipt removes shared raw and manifests first.
    func testOverlappingReceiptsAndPartiallyAbsentSources() throws {
        let (t_root, t_store, t_records) = try p_fixture(count: 3)
        defer { try? FileManager.default.removeItem(at: t_root) }
        for t_pair in [Array(t_records.prefix(2)), Array(t_records.suffix(2))] {
            try p_confirm(p_aggregate(t_pair, store: t_store), store: t_store)
        }
        try FileManager.default.removeItem(at: t_store.profileURL(record: t_records[0]))
        try FileManager.default.removeItem(at: t_store.profileURL(record: t_records[0]).deletingPathExtension().appendingPathExtension("json"))
        XCTAssertEqual(try t_store.loadRecords().count, 2)
        XCTAssertNil(try t_store.retireCompletedData().error)
        XCTAssertTrue(try t_store.loadRecords().isEmpty)
        XCTAssertTrue(t_store.deliveredSourceIDs(records: []).isEmpty)
    }

    /// Symlink payloads cannot cause deletion of their external target or release the manifest that protects recovery.
    func testSymlinkPayloadIsRetained() throws {
        let (t_root, t_store, t_records) = try p_fixture()
        defer { try? FileManager.default.removeItem(at: t_root) }
        _ = try p_uploaded(t_records[0], store: t_store)
        let t_raw = try t_store.profileURL(record: t_records[0])
        let t_external = t_root.appendingPathComponent("external-preserved")
        try Data("preserved".utf8).write(to: t_external)
        try FileManager.default.removeItem(at: t_raw)
        try FileManager.default.createSymbolicLink(at: t_raw, withDestinationURL: t_external)
        XCTAssertNotNil(try t_store.retireCompletedData().error)
        XCTAssertEqual(try Data(contentsOf: t_external), Data("preserved".utf8))
        XCTAssertEqual(try t_store.loadManifests().count, 2)
    }

    /// Only an attributable commit remnant retires; unknown files and nonempty Build directories survive.
    func testKnownTemporaryRetiresButUnknownMaterialRemains() throws {
        let (t_root, t_store, t_records) = try p_fixture()
        defer { try? FileManager.default.removeItem(at: t_root) }
        let t_record = try p_uploaded(t_records[0], store: t_store)
        let t_directory = try t_store.profileURL(record: t_record).deletingLastPathComponent()
        let t_known = t_directory.appendingPathComponent(".commit-\(UUID().uuidString)")
        let t_unknown = t_directory.appendingPathComponent(".commit-\(UUID().uuidString)")
        try JSONEncoder().encode(t_record).write(to: t_known)
        try Data("unconfirmed unique bytes".utf8).write(to: t_unknown)
        XCTAssertNil(try t_store.retireCompletedData().error)
        XCTAssertFalse(FileManager.default.fileExists(atPath: t_known.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: t_unknown.path))
    }

    /// Equal raw bytes do not prove Run identity; anonymous remnants survive both direct and aggregate retirement and restart.
    func testAnonymousRawTemporaryMatchingConfirmedBytesSurvives() throws {
        for t_merge in [false, true] {
            let (t_root, t_store, t_records) = try p_fixture()
            defer { try? FileManager.default.removeItem(at: t_root) }
            let t_confirmed = t_records[0]
            let t_profile = try Data(contentsOf: t_store.profileURL(record: t_confirmed))
            let t_pending = try t_store.createSnapshot(profileData: t_profile, metadata: CoverageTestFixtures.metadata(),
                deviceID: t_confirmed.deviceID, launchID: UUID().uuidString.lowercased(), appState: "active", triggerReason: "manual_snapshot")
            let t_temporary = try t_store.profileURL(record: t_confirmed).deletingLastPathComponent()
                .appendingPathComponent(".commit-\(UUID().uuidString)")
            try t_store.durability.write(t_profile, to: t_temporary, syncThrough: t_store.durabilityRootURL)
            if t_merge {
                try p_confirm(p_aggregate(t_records, store: t_store), store: t_store)
            } else {
                _ = try p_uploaded(t_confirmed, store: t_store)
            }
            for t_cleanup in [t_store, try CoverageSnapshotStore(rootURL: t_root)] {
                let t_result = try t_cleanup.retireCompletedData()
                XCTAssertNil(t_result.error)
                XCTAssertTrue(FileManager.default.fileExists(atPath: t_temporary.path), "Equal bytes cannot identify an anonymous raw commit's Run")
                if FileManager.default.fileExists(atPath: t_temporary.path) {
                    XCTAssertEqual(try Data(contentsOf: t_temporary), t_profile)
                }
                XCTAssertFalse(FileManager.default.fileExists(atPath: try t_store.profileURL(record: t_confirmed).path))
                XCTAssertEqual(try t_cleanup.loadRecords().first { $0.runID == t_pending.runID }, t_pending)
                XCTAssertEqual(try Data(contentsOf: t_store.profileURL(record: t_pending)), t_profile)
            }
        }
    }

    /// A new Collector under another package identity captures only that identity while old unconfirmed bytes stay unchanged.
    func testNewCycleAndSameCycleNewBuildKeepOldIdentity() async throws {
        for t_changeCycle in [false, true] {
            let (t_root, t_store, t_records) = try p_fixture()
            defer { try? FileManager.default.removeItem(at: t_root) }
            let t_original = try Data(contentsOf: t_store.profileURL(record: t_records[0]))
            var t_value = try JSONSerialization.jsonObject(with: CoverageTestFixtures.metadataData(buildID: UUID().uuidString.lowercased())) as! [String: Any]
            if t_changeCycle { t_value["cycle_id"] = UUID().uuidString.lowercased() }
            let t_metadata = try CoverageBuildMetadata.decode(JSONSerialization.data(withJSONObject: t_value))
            let t_collector = CoverageCollector(store: t_store, metadata: t_metadata)
            let t_report = try await withCheckedThrowingContinuation { t_continuation in
                t_collector.captureManually { t_continuation.resume(with: $0) }
            }
            let t_all = try t_store.loadRecords()
            let t_new = try XCTUnwrap(t_all.first { $0.runID == t_report.runID })
            XCTAssertEqual(t_new.cycleID, t_metadata.cycleID)
            XCTAssertEqual(t_new.buildID, t_metadata.buildID)
            XCTAssertEqual(try Data(contentsOf: t_store.profileURL(record: t_records[0])), t_original)
            XCTAssertEqual(t_all.first { $0.runID == t_records[0].runID }, t_records[0])
            XCTAssertEqual(CoverageMergePreparation.groups(t_all, limits: nil).count, 2)
        }
    }

    /// A replacement Cycle captures/uploads only its own Runs; old pending, interrupted, confirmed and opaque files stay untouched.
    func testOverwriteCycleOnlyRestoresAndUploadsCurrentCycle() async throws {
        let (t_root, t_store, t_records) = try p_fixture(count: 3)
        defer { try? FileManager.default.removeItem(at: t_root) }
        let t_oldAggregate = try p_aggregate(Array(t_records.prefix(2)), store: t_store)
        try p_confirm(t_oldAggregate, store: t_store)
        var t_interrupted = t_records[2]
        t_interrupted.uploadStatus = .uploading
        try t_store.update(record: t_interrupted)
        try FileManager.default.removeItem(at: t_store.profileURL(record: t_interrupted))
        let t_opaque = try t_store.profileURL(record: t_records[0]).deletingLastPathComponent().appendingPathComponent("old-format.json")
        try JSONSerialization.data(withJSONObject: ["cycle_id": t_records[0].cycleID, "obsolete_format": true]).write(to: t_opaque)
        let t_oldFiles = FileManager.default.enumerator(at: t_root, includingPropertiesForKeys: nil)!.compactMap { $0 as? URL }
            .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
        let t_before = try Dictionary(uniqueKeysWithValues: t_oldFiles.map { ($0, try Data(contentsOf: $0)) })
        let t_metadata = try p_otherCycleMetadata()
        let t_host = "192.168.1.111"
        defer { CoverageURLProtocolStub.unregister(host: t_host) }
        CoverageURLProtocolStub.register(host: t_host) { t_request in
            let t_id = t_request.value(forHTTPHeaderField: "Content-Type")!.components(separatedBy: "boundary=code-coverage-kit-run-").last!
            do {
                let t_url = t_root.appendingPathComponent("snapshots/\(t_metadata.buildID)/\(t_id).json")
                let t_record = try JSONDecoder().decode(CoverageSnapshotRecord.self, from: Data(contentsOf: t_url))
                XCTAssertEqual(t_record.cycleID, t_metadata.cycleID)
                XCTAssertEqual(t_record.buildID, t_metadata.buildID)
                let t_body: [String: Any] = ["status": "accepted", "run_id": t_id, "cycle_id": t_record.cycleID,
                    "build_id": t_record.buildID, "sha256": t_record.sha256, "size": t_record.size,
                    "received_at": "2026-01-01T00:00:00Z", "analyzable": false]
                return CoverageURLProtocolStub.StubResponse(statusCode: 202, body: try JSONSerialization.data(withJSONObject: t_body))
            } catch {
                XCTFail("An upload escaped the current package Cycle: \(error)")
                return CoverageURLProtocolStub.StubResponse(statusCode: 422)
            }
        }
        let t_collector = CoverageCollector(uploadClient: CoverageUploadClient(session: CoverageURLProtocolStub.makeSession()), store: t_store, metadata: t_metadata)
        t_collector.start()
        let t_started = await withCheckedContinuation { t_continuation in t_collector.fetchSummary { t_continuation.resume(returning: $0) } }
        XCTAssertEqual(t_started.pendingCount, 1)
        XCTAssertEqual(t_started.deliveredSourceCount, 0)
        XCTAssertNil(t_started.lastError)
        let _: CoverageCollector.Summary = try await withCheckedThrowingContinuation { t_continuation in
            t_collector.captureInBackground { t_continuation.resume(with: $0) }
        }
        let _: CoverageCollector.SnapshotReport = try await withCheckedThrowingContinuation { t_continuation in
            t_collector.captureManually { t_continuation.resume(with: $0) }
        }
        let t_restored = await withCheckedContinuation { t_continuation in t_collector.restoreFromDisk { t_continuation.resume(returning: $0) } }
        XCTAssertEqual(t_restored.pendingCount, 3)
        let t_report: CoverageCollector.UploadReport = try await withCheckedThrowingContinuation { t_continuation in
            t_collector.uploadAllPending(configuration: try! CoverageTestFixtures.configuration(host: t_host)) { t_continuation.resume(with: $0) }
        }
        XCTAssertEqual(t_report.uploadedRunIDs.count, 4)
        XCTAssertTrue(Set(t_report.uploadedRunIDs).isDisjoint(with: t_records.map(\.runID)))
        XCTAssertTrue(t_report.failedRunIDs.isEmpty)
        XCTAssertNil(t_report.summary.lastError)
        XCTAssertEqual(t_report.summary.pendingCount, 0)
        XCTAssertEqual(t_report.summary.deliveredSourceCount, 0)
        XCTAssertTrue(try t_store.loadRecords(cycleID: t_metadata.cycleID).isEmpty)
        for (t_url, t_bytes) in t_before { XCTAssertEqual(try Data(contentsOf: t_url), t_bytes) }
    }

    /// Scoped retirement excludes another Cycle's receipts and payloads while both current direct and merged cleanup still finish.
    func testCycleScopedRetirementIgnoresOtherCycleEvidence() throws {
        for t_merge in [false, true] {
            let (t_root, t_store, t_records) = try p_fixture()
            defer { try? FileManager.default.removeItem(at: t_root) }
            let t_old = try p_aggregate(t_records, store: t_store)
            try p_confirm(t_old, store: t_store)
            let t_oldReceipt = t_root.appendingPathComponent("receipts/\(t_old.runID).json")
            let t_oldReceiptBytes = try Data(contentsOf: t_oldReceipt)
            let t_metadata = try p_otherCycleMetadata()
            let t_current = try (0..<2).map { _ in
                try t_store.createSnapshot(profileData: Data(repeating: 9, count: 128), metadata: t_metadata,
                    deviceID: t_records[0].deviceID, launchID: UUID().uuidString.lowercased(), appState: "active", triggerReason: "manual_snapshot")
            }
            if t_merge {
                try p_confirm(p_aggregate(t_current, store: t_store), store: t_store)
            } else {
                for t_record in t_current { _ = try p_uploaded(t_record, store: t_store) }
            }
            XCTAssertTrue(t_store.deliveredSourceIDs(records: [], cycleID: t_metadata.cycleID).isDisjoint(with: t_records.map(\.runID)))
            let t_result = try t_store.retireCompletedData(cycleID: t_metadata.cycleID)
            XCTAssertNil(t_result.error)
            XCTAssertTrue(t_result.records.isEmpty)
            XCTAssertTrue(t_store.validReceipts(cycleID: t_metadata.cycleID).isEmpty)
            XCTAssertEqual(try Data(contentsOf: t_oldReceipt), t_oldReceiptBytes)
            XCTAssertTrue(FileManager.default.fileExists(atPath: try t_store.aggregateDirectory(t_old).appendingPathComponent("payload.profdata").path))
            for t_record in t_records { try t_store.validateProfile(record: t_record) }
        }
    }

    /// Creates a second package identity for the one supported overwrite-install boundary without changing any saved Run.
    private func p_otherCycleMetadata() throws -> CoverageBuildMetadata {
        var t_value = try JSONSerialization.jsonObject(with: CoverageTestFixtures.metadataData(buildID: UUID().uuidString.lowercased())) as! [String: Any]
        t_value["cycle_id"] = UUID().uuidString.lowercased()
        return try CoverageBuildMetadata.decode(JSONSerialization.data(withJSONObject: t_value))
    }

    /// Builds 32 MiB on disk with a fixed buffer; paired isolated runs report whole-process RSS with/without retirement.
    func testLargePayloadRetirementResourceSample() throws {
        let (t_root, t_store, t_records) = try p_fixture()
        defer { try? FileManager.default.removeItem(at: t_root) }
        let t_raw = try t_store.profileURL(record: t_records[0])
        let t_handle = try FileHandle(forWritingTo: t_raw)
        let t_chunk = Data(repeating: 42, count: 64 * 1024)
        var t_hasher = SHA256()
        for _ in 0..<512 {
            try t_handle.write(contentsOf: t_chunk)
            t_hasher.update(data: t_chunk)
        }
        try t_handle.close()
        try t_store.durability.synchronizeExisting(t_raw, syncThrough: t_store.durabilityRootURL)
        var t_value = try JSONSerialization.jsonObject(with: JSONEncoder().encode(t_records[0])) as! [String: Any]
        t_value["size"] = 32 * 1024 * 1024
        t_value["sha256"] = t_hasher.finalize().map { String(format: "%02x", $0) }.joined()
        let t_record = try JSONDecoder().decode(CoverageSnapshotRecord.self, from: JSONSerialization.data(withJSONObject: t_value))
        _ = try p_uploaded(t_record, store: t_store)
        let t_baseline = ProcessInfo.processInfo.environment["CCK_RETIREMENT_RESOURCE_MODE"] == "baseline"
        let t_started = DispatchTime.now().uptimeNanoseconds
        if !t_baseline {
            XCTAssertNil(try t_store.retireCompletedData().error)
            XCTAssertFalse(FileManager.default.fileExists(atPath: t_raw.path))
        }
        var t_usage = rusage()
        XCTAssertEqual(getrusage(RUSAGE_SELF, &t_usage), 0)
        let t_ms = (DispatchTime.now().uptimeNanoseconds - t_started) / 1_000_000
        print("retirement-resource mode=\(t_baseline ? "baseline" : "cleanup") bytes=33554432 peak_rss=\(t_usage.ru_maxrss) elapsed_ms=\(t_ms)")
    }

    /// Creates isolated durable raw sources from different launches; synthetic payloads test storage, not LLVM semantics.
    private func p_fixture(count: Int = 2) throws -> (URL, CoverageSnapshotStore, [CoverageSnapshotRecord]) {
        let t_root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let t_store = try CoverageSnapshotStore(rootURL: t_root)
        let t_device = try t_store.loadOrCreateDeviceID()
        let t_records = try (0..<count).map { t_index in
            try t_store.createSnapshot(profileData: Data(repeating: UInt8(t_index + 1), count: 1024), metadata: CoverageTestFixtures.metadata(),
                deviceID: t_device, launchID: UUID().uuidString.lowercased(), appState: "active", triggerReason: "manual_snapshot", captureSequence: 1)
        }
        return (t_root, t_store, t_records)
    }

    /// Simulates the existing durable direct-ack commit; analyzability deliberately remains false.
    private func p_uploaded(_ record: CoverageSnapshotRecord, store: CoverageSnapshotStore) throws -> CoverageSnapshotRecord {
        var t_record = record
        t_record.uploadStatus = .uploaded
        t_record.serverReceivedAt = "2026-01-01T00:00:00Z"
        t_record.analyzable = false
        try store.update(record: t_record)
        return t_record
    }

    /// Persists a fixed synthetic aggregate object with explicit raw sources for retirement state tests only.
    private func p_aggregate(_ records: [CoverageSnapshotRecord], store: CoverageSnapshotStore) throws -> CoverageAggregateRecord {
        let t_payload = Data(repeating: 7, count: 128)
        let t_record = try CoverageAggregateRecord(records: records, payload: t_payload, launchID: UUID().uuidString.lowercased())
        _ = try store.saveAggregate(t_record, payload: t_payload)
        return t_record
    }

    /// Persists the exact indexed accepted echo, independent of server analysis completion.
    private func p_confirm(_ aggregate: CoverageAggregateRecord, store: CoverageSnapshotStore) throws {
        let t_accepted = CoverageUploadClient.AcceptedRun(profileFormat: "indexed", metadataSHA256: aggregate.metadataSHA256,
            runID: aggregate.runID, cycleID: aggregate.cycleID, buildID: aggregate.buildID, sha256: aggregate.sha256, size: aggregate.size,
            receivedAt: "2026-01-01T00:00:00Z", analyzable: false, statusCode: 202, compressedBodySize: 100, uncompressedBodySize: 200)
        try store.saveReceipt(CoverageAggregateReceipt(aggregate: aggregate, accepted: t_accepted))
    }
}
