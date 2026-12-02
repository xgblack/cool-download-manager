import Foundation
import CoreData
import Security
import Darwin

/// Canonical locations for the native client.  The old `~/.cooldm` path is
/// intentionally absent: a new installation starts from these system-owned
/// directories and never probes the legacy location.
public enum AppPaths {
    public static let bundleIdentifier = "com.cooldownloadmanager"
    public static let browserIntegrationLaunchArgument = "--browser-integration"

    public static func applicationSupportDirectory(
        fileManager: FileManager = .default
    ) -> URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent(bundleIdentifier, isDirectory: true)
    }

    public static func cachesDirectory(
        fileManager: FileManager = .default
    ) -> URL {
        let base = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches", isDirectory: true)
        return base.appendingPathComponent(bundleIdentifier, isDirectory: true)
    }

    public static func metadataStoreURL(
        fileManager: FileManager = .default
    ) -> URL {
        applicationSupportDirectory(fileManager: fileManager)
            .appendingPathComponent("metadata.sqlite")
    }

    public static func nativeMessagingSocketURL(
        fileManager: FileManager = .default
    ) -> URL {
        applicationSupportDirectory(fileManager: fileManager)
            .appendingPathComponent("native-messaging.sock")
    }

    public static func hostPerformanceURL(
        fileManager: FileManager = .default
    ) -> URL {
        cachesDirectory(fileManager: fileManager)
            .appendingPathComponent("host-performance.json")
    }
}

public enum MetadataDatabaseError: Error, LocalizedError, Sendable, Equatable {
    case loadFailed(URL, String)
    case saveFailed(URL, String)

    public var errorDescription: String? {
        switch self {
        case .loadFailed(let url, let reason):
            return "无法打开元数据数据库 \(url.path)：\(reason)"
        case .saveFailed(let url, let reason):
            return "无法保存元数据数据库 \(url.path)：\(reason)"
        }
    }
}

/// A single Core Data stack shared by the metadata façades. The model is built
/// in code so SwiftPM does not need to copy a model bundle. Known older models
/// are migrated under the writer lock before any metadata façade is opened.
public final class MetadataDatabase: @unchecked Sendable {
    public static let modelVersion = "5"

    private final class Registry: @unchecked Sendable {
        let lock = NSLock()
        final class Box {
            weak var value: MetadataDatabase?
            init(_ value: MetadataDatabase? = nil) { self.value = value }
        }
        final class Pending {
            let group = DispatchGroup()
            var database: MetadataDatabase?
            var error: Error?

            init() {
                group.enter()
            }
        }
        var values: [String: Box] = [:]
        var pending: [String: Pending] = [:]
    }

    private static let registry = Registry()

    public let rootURL: URL
    public let storeURL: URL

    private let container: NSPersistentContainer
    private let context: NSManagedObjectContext
    private let lock: MetadataWriterLock?

    /// Returns the process-wide stack for one metadata root. Every façade in
    /// the application uses this entry point so relationship updates share a
    /// context and never open competing SQLite connections.
    public static func shared(rootURL: URL) throws -> MetadataDatabase {
        let key = rootURL.standardizedFileURL.path
        registry.lock.lock()
        if let existing = registry.values[key]?.value {
            registry.lock.unlock()
            return existing
        }

        if let pending = registry.pending[key] {
            registry.lock.unlock()
            pending.group.wait()
            registry.lock.lock()
            let database = pending.database
            let error = pending.error
            registry.lock.unlock()
            if let database {
                return database
            }
            if let error {
                throw error
            }
            throw MetadataDatabaseError.loadFailed(
                rootURL.appendingPathComponent("metadata.sqlite"),
                "共享元数据数据库初始化未返回结果"
            )
        }

        let pending = Registry.Pending()
        registry.pending[key] = pending
        registry.lock.unlock()

        do {
            let created = try MetadataDatabase(rootURL: rootURL)
            registry.lock.lock()
            registry.values[key] = Registry.Box(created)
            registry.pending[key] = nil
            pending.database = created
            registry.lock.unlock()
            pending.group.leave()
            return created
        } catch {
            registry.lock.lock()
            registry.pending[key] = nil
            pending.error = error
            registry.lock.unlock()
            pending.group.leave()
            throw error
        }
    }

    public init(rootURL: URL, readOnly: Bool = false) throws {
        self.rootURL = rootURL.standardizedFileURL
        try FileManager.default.createDirectory(at: self.rootURL, withIntermediateDirectories: true)
        self.storeURL = self.rootURL.appendingPathComponent("metadata.sqlite")
        if readOnly {
            self.lock = nil
        } else {
            self.lock = try MetadataWriterLock(
                url: self.rootURL.appendingPathComponent("metadata.sqlite.lock")
            )
        }

        let model = Self.makeModel()
        try MetadataMigration.prepareStore(at: storeURL, model: model, readOnly: readOnly)
        let container = NSPersistentContainer(name: "CoolDownloadManagerMetadata", managedObjectModel: model)
        let description = NSPersistentStoreDescription(url: storeURL)
        description.type = NSSQLiteStoreType
        if readOnly {
            description.setOption(true as NSNumber, forKey: NSReadOnlyPersistentStoreOption)
        }
        description.shouldMigrateStoreAutomatically = false
        description.shouldInferMappingModelAutomatically = false
        container.persistentStoreDescriptions = [description]

        var loadError: Error?
        let semaphore = DispatchSemaphore(value: 0)
        container.loadPersistentStores { _, error in
            loadError = error
            semaphore.signal()
        }
        semaphore.wait()
        if let loadError {
            let nsError = loadError as NSError
            let reason = nsError.code == NSPersistentStoreIncompatibleVersionHashError
                ? "元数据库模型不受当前版本支持。旧数据已保留，请使用支持该模型的应用版本。"
                : loadError.localizedDescription
            throw MetadataDatabaseError.loadFailed(storeURL, reason)
        }

        self.container = container
        let context = container.newBackgroundContext()
        context.name = "com.cooldownloadmanager.metadata"
        context.mergePolicy = NSMergePolicy(merge: .mergeByPropertyObjectTrumpMergePolicyType)
        context.undoManager = nil
        self.context = context
    }

    public func perform<T>(_ body: (NSManagedObjectContext) throws -> T) rethrows -> T {
        try context.performAndWait {
            try body(context)
        }
    }

    /// Mutations and their save share the context queue. On any failure, discard
    /// pending Core Data changes before another façade can use this context.
    /// External effects (for example Keychain writes) are not rolled back.
    func transaction<T>(_ body: (NSManagedObjectContext) throws -> T) throws -> T {
        try perform { context in
            do {
                let result = try body(context)
                if context.hasChanges { try context.save() }
                return result
            } catch {
                context.rollback()
                throw error
            }
        }
    }

    public func saveIfNeeded() throws {
        try context.performAndWait {
            guard context.hasChanges else { return }
            do {
                try context.save()
            } catch {
                context.rollback()
                throw MetadataDatabaseError.saveFailed(storeURL, error.localizedDescription)
            }
        }
    }

    public func reset() throws {
        try context.performAndWait {
            context.reset()
        }
    }

    static func makeModel() -> NSManagedObjectModel {
        let model = makeVersion4Model()
        let capture = NSEntityDescription()
        capture.name = "BrowserCapture"
        capture.managedObjectClassName = "NSManagedObject"
        capture.properties = [
            ("captureId", NSAttributeType.stringAttributeType, false),
            ("payloadJSON", .stringAttributeType, true),
            ("state", .stringAttributeType, false),
            ("taskID", .integer64AttributeType, true),
            ("createdAt", .dateAttributeType, false)
        ].map { name, type, optional in
            let attribute = NSAttributeDescription()
            attribute.name = name
            attribute.attributeType = type
            attribute.isOptional = optional
            return attribute
        }
        capture.uniquenessConstraints = [["captureId"]]
        model.entities.append(capture)
        model.versionIdentifiers = [modelVersion]
        return model
    }

    // Keep historical models unchanged for migration hash matching.
    static func makeVersion4Model() -> NSManagedObjectModel {
        let model = makeVersion3Model()
        let task = model.entitiesByName["DownloadTask"]!
        let entry = NSAttributeDescription()
        entry.name = "browserEntryLink"
        entry.attributeType = .stringAttributeType
        entry.isOptional = true
        task.properties.append(entry)
        let pending = NSAttributeDescription()
        pending.name = "browserPendingStart"
        pending.attributeType = .booleanAttributeType
        pending.isOptional = true
        task.properties.append(pending)
        model.versionIdentifiers = ["4"]
        return model
    }

    static func makeVersion3Model() -> NSManagedObjectModel {
        let model = makeVersion2Model()
        let task = model.entitiesByName["DownloadTask"]!
        for name in ["startedAt", "completedAt"] {
            let attribute = NSAttributeDescription()
            attribute.name = name
            attribute.attributeType = .dateAttributeType
            attribute.isOptional = true
            task.properties.append(attribute)
        }
        model.versionIdentifiers = ["3"]
        return model
    }

    /// The historical v2 definition must remain unchanged so its entity hashes
    /// continue to identify existing stores, including all inverse relationships.
    static func makeVersion2Model() -> NSManagedObjectModel {
        let model = NSManagedObjectModel()

        func attribute(
            _ name: String,
            _ type: NSAttributeType,
            optional: Bool = false,
            indexed: Bool = false
        ) -> NSAttributeDescription {
            let value = NSAttributeDescription()
            value.name = name
            value.attributeType = type
            value.isOptional = optional
            value.isIndexed = indexed
            return value
        }

        let task = NSEntityDescription()
        task.name = "DownloadTask"
        task.managedObjectClassName = "NSManagedObject"
        let taskProperties: [NSPropertyDescription] = [
            attribute("id", .integer64AttributeType, indexed: true),
            attribute("sourceKind", .stringAttributeType),
            attribute("link", .stringAttributeType),
            attribute("headersJSON", .stringAttributeType, optional: true),
            attribute("downloadPage", .stringAttributeType, optional: true),
            attribute("suggestedName", .stringAttributeType, optional: true),
            attribute("folder", .stringAttributeType),
            attribute("name", .stringAttributeType),
            attribute("status", .stringAttributeType),
            attribute("downloadedBytes", .integer64AttributeType),
            attribute("totalBytes", .integer64AttributeType, optional: true),
            attribute("etag", .stringAttributeType, optional: true),
            attribute("lastModified", .stringAttributeType, optional: true),
            attribute("supportsResume", .booleanAttributeType, optional: true),
            attribute("createdAt", .dateAttributeType),
            attribute("updatedAt", .dateAttributeType),
            attribute("error", .stringAttributeType, optional: true),
            attribute("fileChecksum", .stringAttributeType, optional: true),
            attribute("taskSettingsJSON", .stringAttributeType, optional: true),
            attribute("incompleteFileName", .stringAttributeType, optional: true),
            attribute("revision", .integer64AttributeType),
            attribute("queueOrder", .integer64AttributeType, optional: true),
            attribute("categoryOrder", .integer64AttributeType, optional: true),
            attribute("credentialReference", .stringAttributeType, optional: true),
            attribute("sourceRefreshReason", .stringAttributeType, optional: true),
            attribute("hlsResumeSnapshotJSON", .stringAttributeType, optional: true),
            attribute("hlsRenditionsJSON", .stringAttributeType, optional: true)
        ]
        task.properties = taskProperties

        let part = NSEntityDescription()
        part.name = "DownloadPart"
        part.managedObjectClassName = "NSManagedObject"
        part.properties = [
            attribute("partID", .integer64AttributeType),
            attribute("from", .integer64AttributeType),
            attribute("to", .integer64AttributeType, optional: true),
            attribute("downloaded", .integer64AttributeType),
            attribute("completed", .booleanAttributeType)
        ]

        let queue = NSEntityDescription()
        queue.name = "DownloadQueue"
        queue.managedObjectClassName = "NSManagedObject"
        queue.properties = [
            attribute("id", .integer64AttributeType, indexed: true),
            attribute("name", .stringAttributeType),
            attribute("maxConcurrent", .integer64AttributeType),
            attribute("scheduledTimesJSON", .stringAttributeType),
            attribute("stopQueueOnEmpty", .booleanAttributeType),
            attribute("completionAction", .stringAttributeType)
        ]

        let category = NSEntityDescription()
        category.name = "DownloadCategory"
        category.managedObjectClassName = "NSManagedObject"
        category.properties = [
            attribute("id", .integer64AttributeType, indexed: true),
            attribute("name", .stringAttributeType),
            attribute("icon", .stringAttributeType),
            attribute("path", .stringAttributeType),
            attribute("usePath", .booleanAttributeType),
            attribute("acceptedFileTypesJSON", .stringAttributeType),
            attribute("acceptedURLPatternsJSON", .stringAttributeType)
        ]

        let host = NSEntityDescription()
        host.name = "PerHostSettings"
        host.managedObjectClassName = "NSManagedObject"
        host.properties = [
            attribute("host", .stringAttributeType, indexed: true),
            attribute("userAgent", .stringAttributeType, optional: true),
            attribute("threadCount", .integer64AttributeType, optional: true),
            attribute("speedLimit", .integer64AttributeType, optional: true),
            attribute("usernameKey", .stringAttributeType, optional: true),
            attribute("passwordKey", .stringAttributeType, optional: true),
            attribute("sortOrder", .integer64AttributeType, optional: true)
        ]

        let taskParts = NSRelationshipDescription()
        taskParts.name = "parts"
        taskParts.destinationEntity = part
        taskParts.minCount = 0
        taskParts.maxCount = 0
        taskParts.deleteRule = .cascadeDeleteRule
        taskParts.isOrdered = false

        let partTask = NSRelationshipDescription()
        partTask.name = "task"
        partTask.destinationEntity = task
        partTask.minCount = 1
        partTask.maxCount = 1
        partTask.deleteRule = .nullifyDeleteRule
        taskParts.inverseRelationship = partTask
        partTask.inverseRelationship = taskParts

        let taskQueue = NSRelationshipDescription()
        taskQueue.name = "queue"
        taskQueue.destinationEntity = queue
        taskQueue.minCount = 0
        taskQueue.maxCount = 1
        taskQueue.deleteRule = .nullifyDeleteRule

        let queueTasks = NSRelationshipDescription()
        queueTasks.name = "items"
        queueTasks.destinationEntity = task
        queueTasks.minCount = 0
        queueTasks.maxCount = 0
        queueTasks.deleteRule = .nullifyDeleteRule
        taskQueue.inverseRelationship = queueTasks
        queueTasks.inverseRelationship = taskQueue

        let taskCategory = NSRelationshipDescription()
        taskCategory.name = "category"
        taskCategory.destinationEntity = category
        taskCategory.minCount = 0
        taskCategory.maxCount = 1
        taskCategory.deleteRule = .nullifyDeleteRule

        let categoryTasks = NSRelationshipDescription()
        categoryTasks.name = "items"
        categoryTasks.destinationEntity = task
        categoryTasks.minCount = 0
        categoryTasks.maxCount = 0
        categoryTasks.deleteRule = .nullifyDeleteRule
        taskCategory.inverseRelationship = categoryTasks
        categoryTasks.inverseRelationship = taskCategory

        task.properties += [taskParts, taskQueue, taskCategory]
        part.properties += [partTask]
        queue.properties += [queueTasks]
        category.properties += [categoryTasks]
        model.entities = [task, part, queue, category, host]
        model.versionIdentifiers = ["2"]
        return model
    }
}

private final class MetadataWriterLock: @unchecked Sendable {
    private let descriptor: Int32

    init(url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let descriptor = Darwin.open(url.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw DownloadCoreError.permissionDenied(url.path) }
        if flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            let error = errno
            _ = Darwin.close(descriptor)
            if error == EWOULDBLOCK || error == EAGAIN {
                throw DownloadCoreError.storageLocked(url)
            }
            throw DownloadCoreError.permissionDenied(url.path)
        }
        self.descriptor = descriptor
    }

    deinit {
        _ = flock(descriptor, LOCK_UN)
        _ = Darwin.close(descriptor)
    }
}

/// Small Keychain façade used by settings repositories.  Values are keyed by
/// a stable service/account pair and never serialized into Core Data.
public final class KeychainStore: @unchecked Sendable {
    public static let shared = KeychainStore()
    public let service: String

    public init(service: String = AppPaths.bundleIdentifier) {
        self.service = service
    }

    public func read(account: String) throws -> String? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data else { return nil }
            return String(data: data, encoding: .utf8)
        case errSecItemNotFound:
            return nil
        default:
            throw KeychainStoreError.status(status)
        }
    }

    public func write(_ value: String?, account: String) throws {
        let base: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account
        ]
        if let value {
            let data = Data(value.utf8)
            let status = SecItemCopyMatching(base as CFDictionary, nil)
            if status == errSecSuccess {
                let updateStatus = SecItemUpdate(base as CFDictionary, [kSecValueData: data] as CFDictionary)
                guard updateStatus == errSecSuccess else { throw KeychainStoreError.status(updateStatus) }
            } else if status == errSecItemNotFound {
                var item = base
                item[kSecValueData] = data
                let addStatus = SecItemAdd(item as CFDictionary, nil)
                guard addStatus == errSecSuccess else { throw KeychainStoreError.status(addStatus) }
            } else {
                throw KeychainStoreError.status(status)
            }
        } else {
            let status = SecItemDelete(base as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw KeychainStoreError.status(status)
            }
        }
    }
}

public enum KeychainStoreError: Error, LocalizedError, Sendable, Equatable {
    case status(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .status(let status):
            return "Keychain 操作失败（\(status)）"
        }
    }
}

public enum MetadataJSON {
    public static func encode<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    public static func decode<T: Decodable>(_ type: T.Type, from value: String) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try decoder.decode(type, from: Data(value.utf8))
    }
}
