//
//  Created by Mustafa Yusuf on 06/05/25.
//

import CloudKit
import Foundation

extension MYSyncEngine {
    
    /// Creates or updates a transaction for a given record that conforms to `MYRecordConvertible`.
    /// - Parameter record: The record that needs to be created or updated.
    /// - Returns: A transaction, or `nil` when the record uses a CloudKit-reserved field key or an asset could not be staged.
    func getCreateUpdateTransaction(for record: any MYRecordConvertible) -> Transaction? {
        Self.createUpdateTransaction(for: record, using: cache)
    }

    /// Builds a create/update transaction, staging any asset data in `cache`.
    ///
    /// Staging is all-or-nothing: if any asset fails to be written, the partially staged files are removed
    /// and `nil` is returned, so a record is never uploaded without its asset.
    static func createUpdateTransaction(
        for record: any MYRecordConvertible,
        using cache: Cache
    ) -> Transaction? {
        let logger = cache.logger
        let invalidKeys = CKRecord.reservedCustomFieldKeys(in: record.myProperties.keys)
        guard invalidKeys.isEmpty else {
            let message = CKRecord.reservedCustomFieldKeyMessage(
                keys: invalidKeys,
                recordType: record.myRecordType
            )
            logger.log(message, level: .error)
            assertionFailure(message)
            return nil
        }

        var transaction: Transaction = .init(
            id: .init(),
            operationType: .createOrUpdate,
            record: .init(
                recordName: record.myRecordID,
                recordType: record.myRecordType,
                zoneName: record.myRootGroupID,
                parentRecordName: record.myParentID
            ),
            properties: [:]
        )
        
        var properties: [String: Transaction.RecordValue] = [:]
        var encryptedKeys: Set<String> = []
        
        // Mapping properties of the record to transaction properties
        for (key, value) in record.myProperties {
            var value = value
            if case .encrypted(let wrapped) = value {
                value = wrapped
                switch wrapped {
                    case .asset, .fileURL:
                        break
                    default:
                        assert(wrapped.isEncryptable, "CloudKit can only encrypt numbers, strings, dates, data and arrays of these")
                        if wrapped.isEncryptable {
                            encryptedKeys.insert(key)
                        }
                }
            }
            switch value {
                case .int(let int):
                    properties.updateValue(.int(int), forKey: key)
                case .double(let double):
                    properties.updateValue(.double(double), forKey: key)
                case .float(let float):
                    properties.updateValue(.float(float), forKey: key)
                case .bool(let bool):
                    properties.updateValue(.bool(bool), forKey: key)
                case .date(let date):
                    properties.updateValue(.date(date), forKey: key)
                case .asset(let data):
                    if let data {
                        do {
                            // Saving the asset data and updating the properties with asset URL
                            let url = try cache.saveAssetData(data, with: key, for: transaction)
                            properties.updateValue(.asset(url), forKey: key)
                        } catch {
                            // Never queue a record without its asset; discard anything already staged
                            logger.log(
                                "📁 Error in saving the asset data, not queuing \(record.myRecordType) (\(record.myRecordID))",
                                error: error
                            )
                            cache.removeCache(for: transaction)
                            return nil
                        }
                    } else {
                        properties.updateValue(.asset(nil), forKey: key)
                    }
                case .codable(let codable):
                    if let codable {
                        do {
                            let data = try JSONEncoder().encode(codable)
                            properties.updateValue(.codable(data), forKey: key)
                        } catch {
                            logger.log("🛑 Error in encoding Codable value", error: error)
                        }
                    } else {
                        properties.updateValue(.codable(nil), forKey: key)
                    }
                case .fileURL(let url):
                    properties.updateValue(.asset(url), forKey: key)
                case .string(let string):
                    properties.updateValue(.string(string), forKey: key)
                case .reference(let reference, let deleteRule):
                    if let reference {
                        // Creating reference for a related record and adding it to the properties
                        properties.updateValue(
                            .reference(
                                .init(
                                    recordName: reference.myRecordID,
                                    recordType: reference.myRecordType,
                                    zoneName: reference.myRootGroupID,
                                    parentRecordName: nil
                                ),
                                deleteRule: deleteRule
                            ),
                            forKey: key
                        )
                    } else {
                        // In case no reference exists, set the delete rule to none
                        properties.updateValue(.reference(nil, deleteRule: .none), forKey: key)
                    }
                case .array(let values):
                    /// `kind` is going to see the kind of items you're adding to the array and see if it is homogeneous
                    var kind: String? = nil
                    var recordValues: [Transaction.RecordValue] = []
                    for value in values {
                        switch value {
                            case .int(let int):
                                if kind == nil { kind = "int" }
                                assert(kind == "int", "array of different types is not supported")
                                recordValues.append(.int(int))
                            case .double(let double):
                                if kind == nil { kind = "double" }
                                assert(kind == "double", "array of different types is not supported")
                                recordValues.append(.double(double))
                            case .float(let float):
                                if kind == nil { kind = "double" }
                                assert(kind == "double", "array of different types is not supported")
                                if let float {
                                    recordValues.append(.double(Double(float)))
                                }
                            case .bool(let bool):
                                if kind == nil { kind = "bool" }
                                assert(kind == "bool", "array of different types is not supported")
                                recordValues.append(.bool(bool))
                            case .date(let date):
                                if kind == nil { kind = "date" }
                                assert(kind == "date", "array of different types is not supported")
                                recordValues.append(.date(date))
                            case .asset:
                                assertionFailure("Array of data is not supported by CloudKit")
                                continue
                            case .fileURL:
                                assertionFailure("Array of files is not supported by CloudKit")
                                continue
                            case .string(let string):
                                if kind == nil { kind = "string" }
                                assert(kind == "string", "array of different types is not supported")
                                recordValues.append(.string(string))
                            case .codable:
                                assertionFailure("Array of Codable values is not supported by MYCloudKit yet, just make it an array yourself please")
                                continue
                            case .reference(let reference, let deleteRule):
                                if kind == nil { kind = "reference" }
                                assert(kind == "reference", "array of different types is not supported")
                                if let reference {
                                    // Creating reference for a related record and adding it to the properties
                                    recordValues.append(
                                        .reference(
                                            .init(
                                                recordName: reference.myRecordID,
                                                recordType: reference.myRecordType,
                                                zoneName: reference.myRootGroupID,
                                                parentRecordName: nil
                                            ),
                                            deleteRule: deleteRule
                                        )
                                    )
                                }
                            case .array:
                                assertionFailure("You're testing me? Array of arrays in CloudKit? Nice try! :P")
                                continue
                            case .encrypted:
                                assertionFailure("Encrypt the whole array instead of its elements")
                                continue
                        }
                    }
                    properties.updateValue(.array(recordValues), forKey: key)
                case .encrypted:
                    continue
            }
        }
        
        // Assigning the mapped properties to the transaction
        transaction.properties = properties
        transaction.encryptedKeys = encryptedKeys.isEmpty ? nil : encryptedKeys
        
        return transaction
    }
    
    /// Syncs the given record
    /// - Parameter record: The record to be synchronized.
    /// - Note: Make sure the `myRecordType` is defined in the `syncableRecordTypesInDependencyOrder()`
    public func sync(_ record: any MYRecordConvertible) {
        sync([record])
    }
    
    /// Syncs the given records, in order.
    ///
    /// Prefer this over calling `sync(_:)` in a loop when queuing many records (e.g. re-uploading a whole group):
    /// the queue is persisted once instead of once per record.
    /// - Parameter records: The records to be synchronized, parents and referenced records first.
    /// - Note: Make sure each `myRecordType` is defined in the `syncableRecordTypesInDependencyOrder()`
    public func sync(_ records: [any MYRecordConvertible]) {
        guard !records.isEmpty else {
            return
        }
        assertSyncable(records)
        
        // Get the transactions for creating or updating the records
        let transactions = records.compactMap { getCreateUpdateTransaction(for: $0) }
        guard !transactions.isEmpty else {
            return
        }
        
        // Add the transactions to the queue, replacing older saves of the same records, and trigger the sync operation
        let replaced = enqueueSaves(transactions)
        replaced.forEach { cache.removeCache(for: $0) }
        if !replaced.isEmpty {
            self.logger.log(
                "🔄 Replaced \(replaced.count) older queued save(s) with the newest",
                level: .debug
            )
        }

        // Log the action of adding the transactions
        for record in records {
            self.logger.log(
                "🌀 Queued sync for \(record.myRecordType) (\(record.myRecordID))",
                level: .debug
            )
        }
        
        self.queueUpdated()
    }
    
    /// Deletes the given record and optionally deletes its child records.
    /// - Parameters:
    ///   - record: The record to be deleted.
    ///   - shouldDeleteChildRecords: A flag indicating whether child records of the given record should also be deleted. Defaults to `false`.
    ///   Set it to `true` if you this record is the `myParentID` for other records and you want them to all be cascade deleted.
    public func delete(_ record: any MYRecordConvertible, shouldDeleteChildRecords: Bool = false) {
        delete([record], shouldDeleteChildRecords: shouldDeleteChildRecords)
    }
    
    /// Deletes the given records, in order, and optionally deletes their child records.
    ///
    /// The queue is persisted once instead of once per record.
    /// - Parameters:
    ///   - records: The records to be deleted.
    ///   - shouldDeleteChildRecords: Whether child records of each record should also be deleted. Defaults to `false`.
    public func delete(_ records: [any MYRecordConvertible], shouldDeleteChildRecords: Bool = false) {
        guard !records.isEmpty else {
            return
        }
        assertSyncable(records)
        
        let transactions = records.flatMap { record in
            Self.deleteTransactions(for: record, shouldDeleteChildRecords: shouldDeleteChildRecords)
        }
        mutateQueue { $0.append(contentsOf: transactions) }
        
        // Log the action of adding the delete transactions
        for record in records {
            self.logger.log(
                "🗑️ Queued delete for \(record.myRecordType) (\(record.myRecordID))",
                level: .debug
            )
        }
        
        self.queueUpdated()
    }
    
    /// Removes changes that are queued but not yet sent to CloudKit.
    ///
    /// Use this before deleting the user's data, so edits queued earlier don't upload afterwards.
    /// A sync pass already in flight may still send the changes it picked up.
    /// - Parameter groupIDs: Only discard changes whose `myRootGroupID` is one of these. Pass `nil` to discard every queued change.
    public func discardQueuedChanges(inGroupIDs groupIDs: [String]? = nil) {
        let groupIDs = groupIDs.map(Set.init)
        let discarded: [Transaction] = mutateQueue { queue in
            let discarded = queue.filter { Self.transaction($0, isIn: groupIDs) }
            queue.removeAll { Self.transaction($0, isIn: groupIDs) }
            return discarded
        }
        discarded.forEach { cache.removeCache(for: $0) }
        
        self.logger.log(
            "🗑️ Discarded \(discarded.count) queued changes",
            level: .debug
        )
    }
    
    static func transaction(_ transaction: Transaction, isIn groupIDs: Set<String>?) -> Bool {
        guard let groupIDs else {
            return true
        }
        guard let zoneName = transaction.record.zoneName else {
            return false
        }
        return groupIDs.contains(zoneName)
    }
    
    static func deleteTransactions(
        for record: any MYRecordConvertible,
        shouldDeleteChildRecords: Bool
    ) -> [Transaction] {
        let transactionRecord: Transaction.Record = .init(
            recordName: record.myRecordID,
            recordType: record.myRecordType,
            zoneName: record.myRootGroupID,
            parentRecordName: record.myParentID
        )
        
        func transaction(_ operationType: Transaction.OperationType) -> Transaction {
            .init(
                id: .init(),
                operationType: operationType,
                record: transactionRecord,
                properties: [:]
            )
        }
        
        if record.myRecordID == record.myRootGroupID {
            // If the record to be deleted is the root group, delete the zone
            return [transaction(.deleteZone)]
        }
        
        // If the flag is true, delete child records as well, then the record itself
        return (shouldDeleteChildRecords ? [transaction(.deleteChildRecords)] : []) + [transaction(.deleteRecord)]
    }
    
    private func assertSyncable(_ records: [any MYRecordConvertible]) {
        guard let delegate else {
            return
        }
        let recordTypes = delegate.syncableRecordTypesInDependencyOrder()
        for record in records {
            assert(
                recordTypes.contains(record.myRecordType),
                "\(record.myRecordType) is not mentioned in MYSyncDelegate's `syncableRecordTypesInDependencyOrder()`"
            )
        }
    }
}

private extension MYRecordValue {
    var isEncryptable: Bool {
        switch self {
            case .int, .double, .float, .bool, .date, .string, .codable:
                return true
            case .array(let values):
                return values.allSatisfy(\.isEncryptable)
            case .asset, .fileURL, .reference, .encrypted:
                return false
        }
    }
}
