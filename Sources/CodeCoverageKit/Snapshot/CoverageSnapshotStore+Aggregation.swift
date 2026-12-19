#if CODE_COVERAGE_KIT_ENABLED
import Foundation

extension CoverageSnapshotStore {
    /// Resolves only typed UUID-based SDK-owned paths; aggregate artifacts never enter the raw manifest enumerator.
    func aggregateDirectory(_ record: CoverageAggregateRecord) throws -> URL {
        guard UUID(uuidString: record.buildID) != nil, UUID(uuidString: record.runID) != nil else {
            throw StoreError.invalidRelativePath
        }
        return rootURL.appendingPathComponent("aggregates").appendingPathComponent(record.buildID).appendingPathComponent(record.runID)
    }

    /// Creates a new immutable object only, commits payload before its fixed manifest, and refuses to replace existing materials.
    func saveAggregate(_ record: CoverageAggregateRecord, payload: Data) throws -> URL {
        try record.validate()
        guard payload.count == record.size, CoverageCanonicalJSON.sha256(payload) == record.sha256 else {
            throw StoreError.profileMismatch(record.runID)
        }
        let t_directory = try aggregateDirectory(record)
        guard !FileManager.default.fileExists(atPath: t_directory.path) else { throw StoreError.aggregateAlreadyExists }
        let t_payload = t_directory.appendingPathComponent("payload.profdata")
        try durability.write(payload, to: t_payload, syncThrough: durabilityRootURL)
        try durability.write(JSONEncoder().encode(record), to: t_directory.appendingPathComponent("object.json"), syncThrough: durabilityRootURL)
        return t_payload
    }

    /// Restores mutable attempt state only after proving it still belongs to the fixed network object.
    func loadAggregate(_ expected: CoverageAggregateRecord) throws -> CoverageAggregateRecord {
        let t_url = try aggregateDirectory(expected).appendingPathComponent("object.json")
        let t_record = try JSONDecoder().decode(CoverageAggregateRecord.self, from: Data(contentsOf: t_url))
        try t_record.validate()
        guard t_record.hasSameIdentity(as: expected) else { throw StoreError.profileMismatch(expected.runID) }
        return t_record
    }

    /// Durably updates only attempt diagnostics; raw sources never acquire another object's uploaded state.
    func saveAggregateState(_ record: CoverageAggregateRecord) throws {
        _ = try loadAggregate(record)
        try durability.write(JSONEncoder().encode(record), to: aggregateDirectory(record).appendingPathComponent("object.json"), syncThrough: durabilityRootURL)
    }

    /// Publishes the strict receipt before the Collector can derive any completed source obligation.
    func saveReceipt(_ receipt: CoverageAggregateReceipt) throws {
        try receipt.validate()
        let t_url = rootURL.appendingPathComponent("receipts").appendingPathComponent(receipt.aggregate.runID + ".json")
        try durability.write(JSONEncoder().encode(receipt), to: t_url, syncThrough: durabilityRootURL)
    }

    /// Restores rejections only in the restored records' Builds; ignored-Cycle objects never affect active retry decisions.
    func rejectedAggregates(records: [CoverageSnapshotRecord]) -> [CoverageAggregateRecord] {
        guard Set(records.map(\.runID)).count == records.count else { return [] }
        let t_records = Dictionary(uniqueKeysWithValues: records.map { ($0.runID, $0) })
        let t_buildIDs = Set(records.map(\.buildID))
        guard !t_buildIDs.isEmpty else { return [] }
        let t_root = rootURL.appendingPathComponent("aggregates")
        guard let t_enumerator = FileManager.default.enumerator(at: t_root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return [] }
        var t_rejected: [CoverageAggregateRecord] = []
        for case let t_url as URL in t_enumerator where t_url.lastPathComponent == "object.json" {
            guard t_buildIDs.contains(t_url.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent) else { continue }
            guard let t_data = try? Data(contentsOf: t_url),
                  let t_object = try? JSONDecoder().decode(CoverageAggregateRecord.self, from: t_data),
                  t_object.permanentError != nil, (try? t_object.validate()) != nil,
                  (try? aggregateDirectory(t_object).resolvingSymlinksInPath().path) == t_url.deletingLastPathComponent().resolvingSymlinksInPath().path else { continue }
            let t_matching = t_object.sources.allSatisfy { t_source in
                guard let t_record = t_records[t_source.runID], t_record.cycleID == t_object.cycleID,
                      t_record.buildID == t_object.buildID, t_record.deviceID == t_object.deviceID else { return false }
                return (try? CoverageAggregationSource(record: t_record)) == t_source
            }
            if t_matching { t_rejected.append(t_object) }
        }
        return t_rejected
    }

    /// Restores exact delivery only from the selected Cycle's receipts, allowing already-retired source files to be absent.
    func deliveredSourceIDs(records: [CoverageSnapshotRecord], cycleID: String? = nil) -> Set<String> {
        guard Set(records.map(\.runID)).count == records.count else { return [] }
        let t_records = Dictionary(uniqueKeysWithValues: records.map { ($0.runID, $0) })
        var t_delivered = Set<String>()
        for t_receipt in validReceipts(cycleID: cycleID) {
            for t_source in t_receipt.aggregate.sources {
                if let t_record = t_records[t_source.runID], !matches(t_record, source: t_source, aggregate: t_receipt.aggregate) { continue }
                t_delivered.insert(t_source.runID)
            }
        }
        return t_delivered
    }

    /// Revalidates and syncs selected-Cycle receipts; other Cycles never acquire active delivery or cleanup duties.
    func validReceipts(cycleID: String? = nil) -> [CoverageAggregateReceipt] {
        let t_directory = rootURL.appendingPathComponent("receipts")
        guard (try? validateOwnedPath(t_directory, directory: true)) != nil else { return [] }
        let t_urls = (try? FileManager.default.contentsOfDirectory(at: t_directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        var t_receipts: [CoverageAggregateReceipt] = []
        for t_url in t_urls where t_url.pathExtension == "json" {
            do {
                try validateOwnedPath(t_url)
                let t_receipt = try JSONDecoder().decode(CoverageAggregateReceipt.self, from: Data(contentsOf: t_url))
                if let cycleID, t_receipt.aggregate.cycleID != cycleID { continue }
                try t_receipt.validate()
                guard t_url.lastPathComponent == t_receipt.aggregate.runID + ".json" else { continue }
                try durability.synchronizeExisting(t_url, syncThrough: durabilityRootURL)
                t_receipts.append(t_receipt)
            } catch { continue } // Unproven receipt means conservative retransmission, never guessed delivery.
        }
        return t_receipts
    }
}
#endif
