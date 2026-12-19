#if CODE_COVERAGE_KIT_ENABLED
import CryptoKit
import Darwin
import Foundation

/// Narrow retirement operations; like all Store access, these are confined to the idle Collector queue.
extension CoverageSnapshotStore {
    /// Validates typed raw identity before it can authorize deletion or recovery without a payload.
    func validateRecordIdentity(_ record: CoverageSnapshotRecord) throws {
        guard record.schemaVersion == 1,
              [record.runID, record.cycleID, record.buildID, record.deviceID, record.launchID].allSatisfy({ UUID(uuidString: $0) != nil }),
              record.size > 0, record.sha256.count == 64, record.sha256.allSatisfy(\.isHexDigit),
              record.profileRelativePath == "snapshots/\(record.buildID)/\(record.runID).profraw" else {
            throw StoreError.invalidRelativePath
        }
    }

    /// Rejects symlinks and unexpected types throughout the SDK-owned path; absent retirement targets are allowed.
    func validateOwnedPath(_ url: URL, directory: Bool = false) throws {
        let t_root = rootURL
        let t_url = url
        guard !t_url.pathComponents.contains(".."), !t_url.pathComponents.contains("."),
              t_url == t_root || t_url.path.hasPrefix(t_root.path + "/") else { throw StoreError.invalidRelativePath }
        let t_suffix = t_url.path.dropFirst(t_root.path.count).split(separator: "/")
        var t_current = t_root
        for t_index in 0...t_suffix.count {
            if t_index > 0 { t_current.appendPathComponent(String(t_suffix[t_index - 1])) }
            var t_stat = stat()
            if lstat(t_current.path, &t_stat) != 0 {
                if errno == ENOENT { return }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            let t_expected = t_index < t_suffix.count || directory ? S_IFDIR : S_IFREG
            guard t_stat.st_mode & S_IFMT == t_expected else { throw StoreError.invalidRelativePath }
        }
    }

    /// Matches all immutable original metadata and payload bindings, never just a Run ID or capture order.
    func matches(_ record: CoverageSnapshotRecord, source: CoverageAggregationSource, aggregate: CoverageAggregateRecord) -> Bool {
        record.cycleID == aggregate.cycleID && record.buildID == aggregate.buildID && record.deviceID == aggregate.deviceID &&
            (try? CoverageAggregationSource(record: record)) == source
    }

    /// Retires completed material within the selected Cycle; cross-Cycle files never enter dependency or deletion decisions.
    func retireCompletedData(cycleID: String? = nil) throws -> (records: [CoverageSnapshotRecord], error: Error?) {
        let t_records = try loadManifests(cycleID: cycleID)
        let t_byID = Dictionary(uniqueKeysWithValues: t_records.map { ($0.runID, $0) })
        let t_receipts = validReceipts(cycleID: cycleID)
        let t_buildIDs = Set(t_records.map(\.buildID)).union(t_receipts.map { $0.aggregate.buildID })
        let t_objects = try retirementObjects(cycleID: cycleID, buildIDs: t_buildIDs)
        var t_error: Error?
        var t_pinnedRecords = Set<String>()
        var t_pinnedReceipts = Set<String>()
        var t_blocked = Set<String>()
        for t_receipt in t_receipts {
            for t_source in t_receipt.aggregate.sources {
                if let t_record = t_byID[t_source.runID], !matches(t_record, source: t_source, aggregate: t_receipt.aggregate) {
                    t_blocked.insert(t_source.runID)
                    t_pinnedReceipts.insert(t_receipt.aggregate.runID)
                    t_error = t_error ?? StoreError.profileMismatch(t_source.runID)
                }
            }
        }
        // Unconfirmed old objects need exact independent completion proof, retained across partial later uploads.
        for t_object in t_objects where !t_receipts.contains(where: { $0.aggregate.runID == t_object.runID }) {
            let t_complete = t_object.sources.allSatisfy {
                isConfirmed($0, aggregate: t_object, records: t_byID, receipts: t_receipts) && !t_blocked.contains($0.runID)
            }
            if t_complete {
                do { try retireAggregate(t_object); continue }
                catch { t_error = t_error ?? error }
            }
            for t_source in t_object.sources {
                if let t_record = t_byID[t_source.runID], t_record.uploadStatus == .uploaded,
                   matches(t_record, source: t_source, aggregate: t_object) { t_pinnedRecords.insert(t_source.runID) }
                for t_receipt in t_receipts where sameSource(t_source, in: t_object, receipt: t_receipt) {
                    t_pinnedReceipts.insert(t_receipt.aggregate.runID)
                }
            }
        }
        for t_receipt in t_receipts {
            do { try retireAggregate(t_receipt.aggregate) }
            catch { t_pinnedReceipts.insert(t_receipt.aggregate.runID); t_error = t_error ?? error }
        }
        let t_delivered = deliveredSourceIDs(records: t_records, cycleID: cycleID)
        for t_record in t_records where !t_blocked.contains(t_record.runID) &&
            (t_record.uploadStatus == .uploaded || t_delivered.contains(t_record.runID)) {
            do {
                let t_raw = try profileURL(record: t_record)
                try retirePayload(t_raw, size: t_record.size, sha256: t_record.sha256, runID: t_record.runID)
                try retireTemporaries(in: t_raw.deletingLastPathComponent(), raw: t_record)
                if !t_pinnedRecords.contains(t_record.runID) {
                    try durability.removeFile(t_raw.deletingPathExtension().appendingPathExtension("json"), syncThrough: durabilityRootURL)
                    try durability.removeEmptyDirectory(t_raw.deletingLastPathComponent(), syncThrough: durabilityRootURL)
                }
            } catch {
                // A manifest may already be unlinked when sync fails; physical absence cannot release its receipt yet.
                for t_receipt in t_receipts where t_receipt.aggregate.sources.contains(where: {
                    matches(t_record, source: $0, aggregate: t_receipt.aggregate)
                }) { t_pinnedReceipts.insert(t_receipt.aggregate.runID) }
                t_error = t_error ?? error
            }
        }
        for t_receipt in t_receipts {
            let t_object = t_receipt.aggregate
            do {
                var t_remaining = t_pinnedReceipts.contains(t_object.runID)
                for t_source in t_object.sources {
                    let t_raw = rootURL.appendingPathComponent("snapshots/\(t_object.buildID)/\(t_source.runID).profraw")
                    if t_byID[t_source.runID] == nil {
                        try retirePayload(t_raw, size: t_source.size, sha256: t_source.sha256, runID: t_source.runID)
                        try durability.removeEmptyDirectory(t_raw.deletingLastPathComponent(), syncThrough: durabilityRootURL)
                    }
                    if FileManager.default.fileExists(atPath: t_raw.path) || FileManager.default.fileExists(atPath: t_raw.deletingPathExtension().appendingPathExtension("json").path) {
                        t_remaining = true
                    }
                }
                guard !t_remaining else { continue }
                let t_url = rootURL.appendingPathComponent("receipts/\(t_object.runID).json")
                try retireTemporaries(in: t_url.deletingLastPathComponent(), receipt: t_receipt)
                try validateOwnedPath(t_url)
                try durability.removeFile(t_url, syncThrough: durabilityRootURL)
            } catch { t_error = t_error ?? error }
        }
        let t_remaining = t_records.filter {
            FileManager.default.fileExists(atPath: rootURL.appendingPathComponent("snapshots/\($0.buildID)/\($0.runID).json").path)
        }
        return (t_remaining, t_error)
    }

    /// Tests exact independent proof, requiring any surviving raw manifest to agree with the old object's source.
    private func isConfirmed(_ source: CoverageAggregationSource, aggregate: CoverageAggregateRecord,
                             records: [String: CoverageSnapshotRecord], receipts: [CoverageAggregateReceipt]) -> Bool {
        if let t_record = records[source.runID] {
            guard matches(t_record, source: source, aggregate: aggregate) else { return false }
            if t_record.uploadStatus == .uploaded { return true }
        }
        return receipts.contains { sameSource(source, in: aggregate, receipt: $0) }
    }

    /// Compares a source across envelopes without letting an object's failed attempt status imply delivery.
    private func sameSource(_ source: CoverageAggregationSource, in aggregate: CoverageAggregateRecord,
                            receipt: CoverageAggregateReceipt) -> Bool {
        aggregate.cycleID == receipt.aggregate.cycleID && aggregate.buildID == receipt.aggregate.buildID &&
            aggregate.deviceID == receipt.aggregate.deviceID && receipt.aggregate.sources.contains(source)
    }

    /// Reads selected-Cycle objects only in its known Builds; untouched other-Cycle or unidentified directories need no migration.
    private func retirementObjects(cycleID: String?, buildIDs: Set<String>) throws -> [CoverageAggregateRecord] {
        let t_root = rootURL.appendingPathComponent("aggregates")
        try validateOwnedPath(t_root, directory: true)
        guard FileManager.default.fileExists(atPath: t_root.path) else { return [] }
        var t_objects: [CoverageAggregateRecord] = []
        for t_build in try FileManager.default.contentsOfDirectory(at: t_root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            if cycleID != nil && !buildIDs.contains(t_build.lastPathComponent) { continue }
            try validateOwnedPath(t_build, directory: true)
            for t_directory in try FileManager.default.contentsOfDirectory(at: t_build, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                try validateOwnedPath(t_directory, directory: true)
                let t_url = t_directory.appendingPathComponent("object.json")
                try validateOwnedPath(t_url)
                if !FileManager.default.fileExists(atPath: t_url.path) {
                    // Persist a prior interrupted unlink before its supporting completion evidence may be released.
                    try durability.synchronizeRemovalParent(t_url, syncThrough: durabilityRootURL)
                    try durability.removeEmptyDirectory(t_directory, syncThrough: durabilityRootURL)
                    continue
                }
                let t_object = try JSONDecoder().decode(CoverageAggregateRecord.self, from: Data(contentsOf: t_url))
                if let cycleID, t_object.cycleID != cycleID { continue }
                try t_object.validate()
                guard try aggregateDirectory(t_object).path == t_directory.path else { throw StoreError.invalidRelativePath }
                t_objects.append(t_object)
            }
            try durability.removeEmptyDirectory(t_build, syncThrough: durabilityRootURL)
        }
        return t_objects
    }

    /// Removes one completed or independently superseded object's bytes before its mutable manifest.
    private func retireAggregate(_ aggregate: CoverageAggregateRecord) throws {
        let t_directory = try aggregateDirectory(aggregate)
        try validateOwnedPath(t_directory, directory: true)
        let t_objectURL = t_directory.appendingPathComponent("object.json")
        try validateOwnedPath(t_objectURL)
        if FileManager.default.fileExists(atPath: t_objectURL.path) { _ = try loadAggregate(aggregate) }
        try retirePayload(t_directory.appendingPathComponent("payload.profdata"), size: aggregate.size, sha256: aggregate.sha256, runID: aggregate.runID)
        try retireTemporaries(in: t_directory, aggregate: aggregate)
        try durability.removeFile(t_objectURL, syncThrough: durabilityRootURL)
        try durability.removeEmptyDirectory(t_directory, syncThrough: durabilityRootURL)
        try durability.removeEmptyDirectory(t_directory.deletingLastPathComponent(), syncThrough: durabilityRootURL)
    }

    /// Verifies extant bytes with a bounded buffer; confirmed missing files need only namespace synchronization.
    private func retirePayload(_ url: URL, size: Int, sha256: String, runID: String) throws {
        try validateOwnedPath(url)
        if FileManager.default.fileExists(atPath: url.path), try !payloadMatches(url, size: size, sha256: sha256) {
            throw StoreError.profileMismatch(runID)
        }
        try durability.removeFile(url, syncThrough: durabilityRootURL)
    }

    /// Hashes with a 64 KiB buffer and drains Foundation read temporaries per chunk, avoiding payload-sized autorelease growth.
    private func payloadMatches(_ url: URL, size: Int, sha256: String) throws -> Bool {
        let t_handle = try FileHandle(forReadingFrom: url)
        defer { try? t_handle.close() }
        var t_hasher = SHA256()
        var t_size = 0
        while try autoreleasepool(invoking: {
            guard let t_data = try t_handle.read(upToCount: 64 * 1024), !t_data.isEmpty else { return false }
            t_size += t_data.count
            guard t_size <= size else { return false }
            t_hasher.update(data: t_data)
            return true
        }) {
            // Both the Swift Data and bridged Foundation temporaries leave scope before the next chunk.
        }
        return t_size == size && t_hasher.finalize().map { String(format: "%02x", $0) }.joined() == sha256
    }

    /// Raw remnants require decoded Run identity; only a uniquely owned aggregate directory can bind anonymous payload bytes.
    private func retireTemporaries(in directory: URL, raw: CoverageSnapshotRecord? = nil,
                                   aggregate: CoverageAggregateRecord? = nil, receipt: CoverageAggregateReceipt? = nil) throws {
        try validateOwnedPath(directory, directory: true)
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        for t_url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            guard t_url.lastPathComponent.hasPrefix(".commit-"), UUID(uuidString: String(t_url.lastPathComponent.dropFirst(8))) != nil else { continue }
            try validateOwnedPath(t_url)
            let t_size = (try FileManager.default.attributesOfItem(atPath: t_url.path)[.size] as? NSNumber)?.intValue ?? -1
            var t_matches = false
            if t_size <= 256 * 1024 {
                let t_data = try Data(contentsOf: t_url)
                if let raw, let t_record = try? JSONDecoder().decode(CoverageSnapshotRecord.self, from: t_data) {
                    t_matches = t_record.cycleID == raw.cycleID && t_record.buildID == raw.buildID && t_record.deviceID == raw.deviceID &&
                        (try? CoverageAggregationSource(record: t_record)) == (try? CoverageAggregationSource(record: raw))
                }
                if let aggregate, let t_record = try? JSONDecoder().decode(CoverageAggregateRecord.self, from: t_data) {
                    t_matches = t_record.hasSameIdentity(as: aggregate)
                }
                if let receipt, let t_record = try? JSONDecoder().decode(CoverageAggregateReceipt.self, from: t_data), (try? t_record.validate()) != nil {
                    t_matches = t_record.aggregate.hasSameIdentity(as: receipt.aggregate)
                }
            }
            if let aggregate, t_size == aggregate.size, !t_matches { t_matches = try payloadMatches(t_url, size: aggregate.size, sha256: aggregate.sha256) }
            if t_matches { try durability.removeFile(t_url, syncThrough: durabilityRootURL) }
        }
    }
}
#endif
