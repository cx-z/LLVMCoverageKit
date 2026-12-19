#if CODE_COVERAGE_KIT_ENABLED
import CryptoKit
import Darwin
import Foundation

final class CoverageSnapshotStore {
    static let directoryName = "CodeCoverageKit"

    enum StoreError: LocalizedError {
        case applicationSupportUnavailable
        case aggregateAlreadyExists
        case invalidRelativePath
        case profileMissing(String)
        case profileMismatch(String)

        var errorDescription: String? {
            switch self {
            case .aggregateAlreadyExists:
                return "合并对象目录已经存在，未覆盖原材料。"
            case .applicationSupportUnavailable:
                return "无法访问 Application Support，覆盖率快照不能持久化。"
            case .invalidRelativePath:
                return "覆盖率快照记录包含无效的相对路径。"
            case .profileMissing(let runID):
                return "Run \(runID) 的 .profraw 文件不存在。"
            case .profileMismatch(let runID):
                return "Run \(runID) 的 .profraw 大小或 SHA-256 与清单不一致。"
            }
        }
    }

    private struct DeviceIdentity: Codable {
        let schemaVersion: Int
        let deviceID: String

        enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version"
            case deviceID = "device_id"
        }
    }

    private struct StoredCycle: Decodable {
        let cycleID: String

        enum CodingKeys: String, CodingKey { case cycleID = "cycle_id" }
    }

    let durability: CoverageDurableFile
    private let vFileManager: FileManager
    let rootURL: URL
    let durabilityRootURL: URL
    private let vEncoder: JSONEncoder
    private let vDecoder = JSONDecoder()

    /// 固定 Collector 独占根目录；只规范化可信外层 anchor，保留 SDK 内部软链接供拒绝检查。
    init(fileManager: FileManager = .default, rootURL: URL? = nil, durability: CoverageDurableFile = CoverageDurableFile()) throws {
        self.durability = durability
        vFileManager = fileManager
        if let rootURL {
            var t_anchor = rootURL.deletingLastPathComponent()
            while !fileManager.fileExists(atPath: t_anchor.path) { t_anchor.deleteLastPathComponent() }
            durabilityRootURL = try Self.p_canonicalAnchor(t_anchor)
            self.rootURL = URL(fileURLWithPath: durabilityRootURL.path + rootURL.path.dropFirst(t_anchor.path.count), isDirectory: true)
        } else {
            guard let t_applicationSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
                throw StoreError.applicationSupportUnavailable
            }
            // The OS-owned Library is the stable anchor; Application Support and all SDK descendants may be newly created.
            let t_anchor = t_applicationSupport.deletingLastPathComponent()
            durabilityRootURL = try Self.p_canonicalAnchor(t_anchor)
            let t_support = URL(fileURLWithPath: durabilityRootURL.path + t_applicationSupport.path.dropFirst(t_anchor.path.count), isDirectory: true)
            self.rootURL = Self.rootURL(applicationSupportURL: t_support)
        }
        vEncoder = JSONEncoder()
        vEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try p_createDirectory(self.rootURL)
        try p_createDirectory(p_snapshotsRootURL())
    }

    /// 返回 SDK 在 Application Support 下独占使用的中性存储根目录。
    static func rootURL(applicationSupportURL: URL) -> URL {
        applicationSupportURL.appendingPathComponent(directoryName, isDirectory: true)
    }

    /// Canonicalizes only the trusted existing container anchor, independent of Foundation's missing-file aliases.
    private static func p_canonicalAnchor(_ url: URL) throws -> URL {
        guard let t_path = realpath(url.path, nil) else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { free(t_path) }
        return URL(fileURLWithPath: String(cString: t_path), isDirectory: true)
    }

    /// 读取或首次耐久提交匿名 device_id；恢复时重新同步其目录链，不凭文件可读就宣告提交完成。
    func loadOrCreateDeviceID() throws -> String {
        let t_url = rootURL.appendingPathComponent("device.json")
        if let t_data = try? Data(contentsOf: t_url),
           let t_identity = try? vDecoder.decode(DeviceIdentity.self, from: t_data),
           t_identity.schemaVersion == 1,
           UUID(uuidString: t_identity.deviceID) != nil {
            try durability.synchronizeExisting(t_url, syncThrough: durabilityRootURL)
            return t_identity.deviceID
        }
        let t_deviceID = UUID().uuidString.lowercased()
        let t_identity = DeviceIdentity(schemaVersion: 1, deviceID: t_deviceID)
        try p_writeAtomically(try vEncoder.encode(t_identity), to: t_url)
        return t_deviceID
    }

    /// 先耐久提交原始 LLVM profile，再耐久提交身份清单，全部成功后才报告本地保存完成。
    func createSnapshot(
        profileData: Data,
        metadata: CoverageBuildMetadata,
        deviceID: String,
        launchID: String,
        appState: String,
        triggerReason: String,
        captureSequence: Int? = nil
    ) throws -> CoverageSnapshotRecord {
        let t_runID = UUID().uuidString.lowercased()
        let t_buildDirectory = p_snapshotsRootURL().appendingPathComponent(metadata.buildID, isDirectory: true)
        try p_createDirectory(t_buildDirectory)
        let t_profileURL = t_buildDirectory.appendingPathComponent("\(t_runID).profraw")
        try p_writeAtomically(profileData, to: t_profileURL)
        let t_record = CoverageSnapshotRecord(
            captureSequence: captureSequence,
            schemaVersion: 1,
            runID: t_runID,
            cycleID: metadata.cycleID,
            buildID: metadata.buildID,
            deviceID: deviceID,
            processID: getpid(),
            launchID: launchID,
            capturedAt: Self.p_timestamp(Date()),
            appState: appState,
            triggerReason: triggerReason,
            profileRelativePath: "snapshots/\(metadata.buildID)/\(t_runID).profraw",
            size: profileData.count,
            sha256: Self.p_sha256Hex(profileData),
            uploadStatus: .pending,
            retryCount: 0,
            lastError: nil,
            serverReceivedAt: nil,
            analyzable: nil
        )
        try update(record: t_record)
        return t_record
    }

    /// 耐久替换指定 Run 清单；直接上传成功也必须在此提交后才能对外报告。
    func update(record: CoverageSnapshotRecord) throws {
        guard UUID(uuidString: record.runID) != nil, UUID(uuidString: record.buildID) != nil else {
            throw StoreError.invalidRelativePath
        }
        let t_directory = p_snapshotsRootURL().appendingPathComponent(record.buildID, isDirectory: true)
        try p_createDirectory(t_directory)
        let t_manifestURL = t_directory.appendingPathComponent("\(record.runID).json")
        try p_writeAtomically(try vEncoder.encode(record), to: t_manifestURL)
    }

    /// 只恢复指定 Cycle 的完成依据和未确认 payload；其他 Cycle 保持原样，不参与补传。
    func loadRecords(cycleID: String? = nil, preservingUploading runIDs: Set<String> = []) throws -> [CoverageSnapshotRecord] {
        let t_records = try loadManifests(cycleID: cycleID, preservingUploading: runIDs)
        let t_delivered = deliveredSourceIDs(records: t_records, cycleID: cycleID)
        for t_record in t_records where t_record.uploadStatus != .uploaded && !t_delivered.contains(t_record.runID) {
            try validateProfile(record: t_record)
            try durability.synchronizeExisting(profileURL(record: t_record), syncThrough: durabilityRootURL)
        }
        return t_records
    }

    /// Collector 队列先按 Cycle 头筛选，再恢复当前状态；不重写、同步或验证其他 Cycle 的 payload。
    func loadManifests(cycleID: String? = nil, preservingUploading runIDs: Set<String> = []) throws -> [CoverageSnapshotRecord] {
        try validateOwnedPath(rootURL.appendingPathComponent("snapshots"), directory: true)
        let t_buildDirectories = try vFileManager.contentsOfDirectory(
            at: p_snapshotsRootURL(),
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )
        var t_records: [CoverageSnapshotRecord] = []
        var t_seenRunIDs = Set<String>()
        for t_directory in t_buildDirectories {
            try validateOwnedPath(t_directory, directory: true)
            let t_values = try t_directory.resourceValues(forKeys: [.isDirectoryKey])
            guard t_values.isDirectory == true else { continue }
            let t_manifestURLs = try vFileManager.contentsOfDirectory(
                at: t_directory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ).filter { $0.pathExtension == "json" }
            for t_manifestURL in t_manifestURLs {
                try validateOwnedPath(t_manifestURL)
                let t_data = try Data(contentsOf: t_manifestURL)
                guard try belongsToCycle(t_data, cycleID: cycleID) else { continue }
                var t_record = try vDecoder.decode(CoverageSnapshotRecord.self, from: t_data)
                try validateRecordIdentity(t_record)
                guard t_manifestURL.lastPathComponent == t_record.runID + ".json",
                      t_directory.lastPathComponent == t_record.buildID,
                      t_record.profileRelativePath == "snapshots/\(t_record.buildID)/\(t_record.runID).profraw",
                      t_seenRunIDs.insert(t_record.runID).inserted else { throw StoreError.invalidRelativePath }
                if t_record.uploadStatus == .uploading && !runIDs.contains(t_record.runID) {
                    t_record.uploadStatus = .pending
                    t_record.lastError = "上次上传流程被进程退出中断，已恢复为待上传。"
                    try update(record: t_record)
                }
                try durability.synchronizeExisting(t_manifestURL, syncThrough: durabilityRootURL)
                t_records.append(t_record)
            }
        }
        return t_records.sorted { $0.capturedAt < $1.capturedAt }
    }

    /// 只读取 raw 清单路由所需的 cycle_id；nil 供隔离 Store 检查，客户端始终提供当前包 Cycle。
    func belongsToCycle(_ data: Data, cycleID: String?) throws -> Bool {
        guard let cycleID else { return true }
        return try vDecoder.decode(StoredCycle.self, from: data).cycleID == cycleID
    }

    /// 解析固定根下的相对路径；避免 Foundation 根据文件是否存在改写 /private 路径别名。
    func profileURL(record: CoverageSnapshotRecord) throws -> URL {
        guard !record.profileRelativePath.hasPrefix("/"),
              !record.profileRelativePath.split(separator: "/").contains("..") else {
            throw StoreError.invalidRelativePath
        }
        let t_url = rootURL.appendingPathComponent(record.profileRelativePath)
        let t_rootPath = rootURL.path + "/"
        guard t_url.path.hasPrefix(t_rootPath) else {
            throw StoreError.invalidRelativePath
        }
        return t_url
    }

    /// 重新读取文件并核对大小和 SHA-256，上传前确保磁盘内容仍与记录身份一致。
    func validateProfile(record: CoverageSnapshotRecord) throws {
        let t_url = try profileURL(record: record)
        guard vFileManager.fileExists(atPath: t_url.path) else {
            throw StoreError.profileMissing(record.runID)
        }
        let t_data = try Data(contentsOf: t_url, options: [.mappedIfSafe])
        guard t_data.count == record.size, Self.p_sha256Hex(t_data) == record.sha256 else {
            throw StoreError.profileMismatch(record.runID)
        }
    }

    /// 创建模块拥有的目录，并将其排除出设备备份以避免 Debug 数据进入云端。
    private func p_createDirectory(_ url: URL) throws {
        try durability.createDirectory(url)
        var t_url = url
        var t_values = URLResourceValues()
        t_values.isExcludedFromBackup = true
        try? t_url.setResourceValues(t_values)
    }

    /// 返回按 Build 分组的快照根目录，不访问或创建其他业务文件。
    private func p_snapshotsRootURL() -> URL {
        rootURL.appendingPathComponent("snapshots", isDirectory: true)
    }

    /// 同步完整字节、原子发布、同步目录并完成 Darwin 存储 flush 后才报告提交成功。
    private func p_writeAtomically(_ data: Data, to url: URL) throws {
        try durability.write(data, to: url, syncThrough: durabilityRootURL)
    }

    /// 生成包含时区且能被服务端稳定解析的 ISO-8601 时间字符串。
    private static func p_timestamp(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }

    /// 计算协议要求的小写十六进制 SHA-256。
    private static func p_sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
#endif
