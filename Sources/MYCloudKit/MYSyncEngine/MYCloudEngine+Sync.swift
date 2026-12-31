//
//  Created by Mustafa Yusuf on 06/05/25.
//

import CloudKit

extension MYSyncEngine {
    /// Syncs the first transaction in the queue to CloudKit.
    ///
    /// This method ensures serialized syncing of transactions to prevent issues with `CKRecord.Reference`
    /// pointing to records that haven't yet been synced. It processes one transaction at a time, based on
    /// the first element in the queue. Depending on the type of transaction, it either creates, updates,
    /// deletes a record or deletes a zone.
    ///
    /// Syncing is skipped if another sync is already in progress. On encountering retryable errors like
    /// `.zoneNotFound`, it tries to resolve them (e.g. creating the missing zone) and retries the sync.
    ///
    /// The method updates `syncState` to reflect the current progress and handles retries, caching, and errors.

    func sync() async -> SyncState {
        guard await refreshCloudKitAccountStatusIfNeeded() else {
            return .stopped(
                queueCount: queue.count,
                error: NSError(domain: "CloudKit account cannot sync", code: 403)
            )
        }
        /// Batch sync in order of what is returned in `MYSyncDelegate.syncableRecordTypesInDependencyOrder()`
        guard let orderedRecordTypes = delegate?.syncableRecordTypesInDependencyOrder(),
              !orderedRecordTypes.isEmpty else {
            assertionFailure("MYSyncDelegate must be set before syncing data, and `syncableRecordTypesInDependencyOrder` must not return an empty array")
            return .idle
        }
                
        for recordType in orderedRecordTypes {
            var privateTransactions: [Transaction] = []
            var sharedTransactions: [Transaction] = []

            let picked = beginSending { $0.record.recordType == recordType }
            defer { finishSending(picked) }
            for transaction in picked {
                switch transaction.databaseScope(using: cache) {
                    case .private:
                        privateTransactions.append(transaction)
                    case .shared:
                        sharedTransactions.append(transaction)
                    default:
                        assertionFailure("Unsupported database scope")
                }
            }
            
            if privateTransactions.isEmpty && sharedTransactions.isEmpty {
                /// good, continue to the next record type sync all that depend on it are synced
            } else {
                var batchedTransactions: [[Transaction]] = []
                batchedTransactions.append(contentsOf: privateTransactions.chunked(into: 200))
                batchedTransactions.append(contentsOf: sharedTransactions.chunked(into: 200))
                for transactions in batchedTransactions {
                    do {
                        try await syncTransactions(transactions, recordType: recordType)
                    } catch {
                        if SyncRetryPolicy.isICloudFull(error) {
                            await syncDeletesWhileICloudIsFull(
                                recordTypes: Array(orderedRecordTypes.drop { $0 != recordType })
                            )
                        }
                        return .stopped(queueCount: self.queue.count, error: error)
                    }
                }
            }
        }
        
        return .completed(date: .now)
    }
    
    private func syncTransactions(_ transactions: [Transaction], recordType: String) async throws {
        guard let databaseScope = transactions.first?.databaseScope(using: cache) else {
            return
        }
        let plan = Self.planBatch(transactions, using: cache)
        /// Transactions that can't be converted to a `CKRecord` are removed from the queue or retried.
        plan.unparsable.forEach {
            self.handleError(NSError(domain: "Cannot parse CKRecord", code: 500), for: $0)
        }

        var transactionsCompleted: [Transaction] = plan.completed
        var transactionsFailed: [Transaction: Error] = [:]

        let database = ckContainer.database(with: databaseScope)
        let recordIDTransactionMap = plan.recordIDTransactionMap
        let zoneIDTransactionMap = plan.zoneIDTransactionMap
        let recordsToSave = plan.recordsToSave
        let recordsToDelete = plan.recordsToDelete
        let zonesToDelete = plan.zonesToDelete
        let recordsToCascadeDelete = plan.recordsToCascadeDelete
        var missingZoneTransactionsByZoneID: [CKRecordZone.ID: [Transaction]] = [:]
        var missingZoneTransactionsToBeRetried: [Transaction] = []

        self.logger.log(
            "🌀 Syncing \(recordsToSave.count) '\(recordType)'\n🗑️ Deleting \(recordsToDelete.count) '\(recordType)'",
            level: .debug
        )
        var missingZoneIDs: [CKRecordZone.ID] = []
        
        /// Once CloudKit reports an account-wide error or asks us to wait, send nothing else in this pass.
        func shouldStopSyncing() -> Bool {
            transactionsFailed.values.contains(where: SyncRetryPolicy.stopsSync)
        }
        
        // MARK: Save & Delete Records
        if !recordsToSave.isEmpty || !recordsToDelete.isEmpty {
            do {
                let modifyRecordsResult = try await Self.modifyRecordsSplittingOnLimitExceeded(
                    saving: recordsToSave,
                    deleting: recordsToDelete,
                    logger: logger
                ) { saving, deleting in
                    try await database.modifyRecords(
                        saving: saving,
                        deleting: deleting,
                        savePolicy: .allKeys,
                        atomically: false
                    )
                }
                
                var successSavesCount: Int = .zero
                var failureSavesCount: Int = .zero
                
                var successDeleteCount: Int = .zero
                var failureDeleteCount: Int = .zero
                
                for result in modifyRecordsResult.saveResults {
                    let recordID = result.key
                    guard let transaction = recordIDTransactionMap[recordID] else {
                        assertionFailure("How?")
                        continue
                    }
                    switch result.value {
                        case .success(let record):
                            self.cache.saveEncodedSystemFields(
                                data: record.encodedSystemFields,
                                for: record.recordID.recordName
                            )
                            successSavesCount += 1
                            transactionsCompleted.append(transaction)
                        case .failure(let error):
                            if let error = error as? CKError {
                                switch error.code {
                                    case .zoneNotFound, .userDeletedZone:
                                        /// Zone missing – likely first time syncing. Create it and retry.
                                        self.logger.log(
                                            "📦 Zone '\(recordID.zoneID.zoneName)' not found — attempting to create it",
                                            level: .warning
                                        )
                                        if !missingZoneIDs.contains(recordID.zoneID) {
                                            missingZoneIDs.append(recordID.zoneID)
                                            // A zone with a change token existed before and is re-created empty: its old
                                            // token would make the next fetch fail with `changeTokenExpired`. A brand-new
                                            // zone has nothing to clear, so skip scanning the system fields cache.
                                            if recordID.zoneID.ownerName == CKCurrentUserDefaultName,
                                               self.userDefaults.getServerChangeToken(for: recordID.zoneID) != nil {
                                                self.discardChangeTracking(forZones: [recordID.zoneID])
                                            }
                                        }
                                        
                                        missingZoneTransactionsByZoneID[recordID.zoneID, default: []].append(transaction)
                                    default:
                                        transactionsFailed.updateValue(error, forKey: transaction)
                                        failureSavesCount += 1
                                }
                            } else {
                                transactionsFailed.updateValue(error, forKey: transaction)
                                failureSavesCount += 1
                            }
                    }
                }
                
                if successSavesCount > 0 {
                    self.logger.log(
                        "✅ Successfully synced \(successSavesCount) '\(recordType)'",
                        level: .debug
                    )
                }
                
                if failureSavesCount > 0 {
                    self.logger.log(
                        "🛑 Failed to sync \(failureSavesCount) '\(recordType)'",
                    )
                }
                
                for result in modifyRecordsResult.deleteResults {
                    let recordID = result.key
                    guard let transaction = recordIDTransactionMap[recordID] else {
                        assertionFailure("How?")
                        continue
                    }
                    switch result.value {
                        case .success:
                            transactionsCompleted.append(transaction)
                            successDeleteCount += 1
                        case .failure(let error):
                            if let error = error as? CKError {
                                switch error.code {
                                    case .userDeletedZone, .permissionFailure, .zoneNotFound:
                                        /// false positives
                                        self.cache.removeCache(for: transaction)
                                        transactionsCompleted.append(transaction)
                                        successDeleteCount += 1
                                    default:
                                        transactionsFailed.updateValue(error, forKey: transaction)
                                        failureDeleteCount += 1
                                }
                            } else {
                                transactionsFailed.updateValue(error, forKey: transaction)
                                failureDeleteCount += 1
                            }
                    }
                }
                
                if successDeleteCount > 0 {
                    self.logger.log(
                        "✅ Successfully deleted \(successDeleteCount) '\(recordType)'",
                        level: .debug
                    )
                }
                
                if failureDeleteCount > 0 {
                    self.logger.log(
                        "🛑 Failed to delete \(failureDeleteCount) '\(recordType)'",
                    )
                }
            } catch {
                self.interceptError(error)
                self.logger.log(
                    "🛑 Failed to modifyReccords for '\(recordType)'\nSave: \(recordsToSave.count)\nDelete: \(recordsToDelete)",
                )
                
                transactions.forEach {
                    transactionsFailed.updateValue(error, forKey: $0)
                }
            }
        }
        
        // MARK: Save & Delete Zones
        if shouldStopSyncing() {
            self.logger.log(
                "⏸️ Skipping remaining CloudKit requests for '\(recordType)' until CloudKit allows syncing again",
                level: .warning
            )
        } else if !missingZoneIDs.isEmpty || !zonesToDelete.isEmpty {
            /// making sure if there is a save and delete in the same request, respect the delete and mark the save as completed
            let zonesToDeleteSet = Set(zonesToDelete)
            missingZoneIDs.removeAll { zonesToDeleteSet.contains($0) }
            
            do {
                let modifyRecordZonesResult = try await database.modifyRecordZones(
                    saving: missingZoneIDs.map { .init(zoneID: $0) },
                    deleting: zonesToDelete
                )
                for result in modifyRecordZonesResult.saveResults {
                    let zoneID = result.key
                    switch result.value {
                        case .success:
                            self.logger.log(
                                "✅ Created zone '\(zoneID.zoneName)'",
                                level: .debug
                            )
                            missingZoneTransactionsToBeRetried.append(
                                contentsOf: missingZoneTransactionsByZoneID[zoneID, default: []]
                            )
                        case .failure(let error):
                            self.logger.log(
                                "🛑 Failed to create zone '\(zoneID.zoneName)'",
                                error: error
                            )
                            for transaction in missingZoneTransactionsByZoneID[zoneID, default: []] {
                                transactionsFailed.updateValue(error, forKey: transaction)
                            }
                    }
                }
                
                var successZoneDeleteCount: Int = .zero
                var failureZoneDeleteCount: Int = .zero
                for result in modifyRecordZonesResult.deleteResults {
                    let zoneID = result.key
                    guard let transaction = zoneIDTransactionMap[zoneID] else {
                        assertionFailure("How?")
                        continue
                    }
                    
                    switch result.value {
                        case .success:
                            transactionsCompleted.append(transaction)
                            successZoneDeleteCount += 1
                        case .failure(let error):
                            transactionsFailed.updateValue(error, forKey: transaction)
                            failureZoneDeleteCount += 1
                    }
                }
                
                if successZoneDeleteCount > 0 {
                    self.logger.log(
                        "✅ Successfully deleted \(successZoneDeleteCount) zones (\(recordType))",
                        level: .debug
                    )
                }
                
                if failureZoneDeleteCount > 0 {
                    self.logger.log(
                        "🛑 Failed to delete \(failureZoneDeleteCount) zones (\(recordType))",
                    )
                }
                
            } catch {
                self.interceptError(error)
                self.logger.log(
                    "🛑 Failed to delete \(zonesToDelete) record zones for '\(recordType)'",
                )
                transactions.forEach { transactionsFailed.updateValue(error, forKey: $0) }
            }
        }
        
        // MARK: Cascade Delete Records
        for recordID in recordsToCascadeDelete {
            guard !shouldStopSyncing() else {
                break
            }
            guard let transaction = recordIDTransactionMap[recordID] else {
                assertionFailure("How?")
                continue
            }
            do {
                try await cascadeDeleteChildRecords(
                    for: recordID,
                    in: database.databaseScope
                )
                transactionsCompleted.append(transaction)
            } catch {
                self.interceptError(error)
                transactionsFailed.updateValue(error, forKey: transaction)
            }
        }
        
        let completedTransactionIDs = Set(transactionsCompleted.map { $0.id })
        transactionsFailed.forEach { transaction, error in
            self.handleError(error, for: transaction)
        }
        // Remove in place: records queued while this pass was in flight must stay in the queue.
        mutateQueue { $0.removeAll { completedTransactionIDs.contains($0.id) } }
        transactionsCompleted.forEach { self.cache.removeCache(for: $0) }

        if !transactionsFailed.isEmpty {
            throw SyncRetryPolicy.mostSignificantError(in: Array(transactionsFailed.values))
                ?? NSError(domain: "Something went wrong", code: 500)
        }
        
        if !missingZoneTransactionsToBeRetried.isEmpty {
            try await self.syncTransactions(missingZoneTransactionsToBeRetried, recordType: recordType)
        }

        /// Runs once this batch's deletes have completed, so queue order is preserved.
        if !plan.deferred.isEmpty {
            try await self.syncTransactions(plan.deferred, recordType: recordType)
        }
    }
}

extension MYSyncEngine {
    /// The CloudKit work for one batch of transactions, before anything is sent.
    struct BatchPlan {
        var recordIDTransactionMap: [CKRecord.ID: Transaction] = [:]
        var zoneIDTransactionMap: [CKRecordZone.ID: Transaction] = [:]
        var recordsToSave: [CKRecord] = []
        var recordsToDelete: [CKRecord.ID] = []
        var zonesToDelete: [CKRecordZone.ID] = []
        var recordsToCascadeDelete: [CKRecord.ID] = []

        /// Transactions already satisfied by another operation in this batch.
        var completed: [Transaction] = []

        /// Transactions that must run after this batch finishes, to keep queue order.
        var deferred: [Transaction] = []

        /// Transactions that could not be converted to a `CKRecord`.
        var unparsable: [Transaction] = []
    }

    /// Resolves a batch of queued transactions into the records and zones to save and delete.
    ///
    /// Transactions are applied in queue order:
    /// - A save followed by a delete of the same record only deletes it.
    /// - A delete followed by a save of the same record deletes it first, then saves it in a follow-up pass.
    /// - Repeated saves of the same record upload only the newest. Each save holds the whole record, so the older
    ///   ones are complete with it. Queuing already replaces older saves; this covers a save queued while an older
    ///   one was being sent, and queues persisted by earlier versions.
    static func planBatch(_ transactions: [Transaction], using cache: Cache) -> BatchPlan {
        var plan = BatchPlan()

        for transaction in transactions {
            guard let ckRecord = transaction.asCKRecord(using: cache) else {
                plan.unparsable.append(transaction)
                continue
            }
            switch transaction.operationType {
                case .createOrUpdate:
                    if plan.recordsToDelete.contains(ckRecord.recordID) {
                        plan.deferred.append(transaction)
                    } else if let older = plan.recordIDTransactionMap[ckRecord.recordID],
                              older.operationType == .createOrUpdate,
                              let index = plan.recordsToSave.firstIndex(where: { $0.recordID == ckRecord.recordID }) {
                        plan.recordsToSave[index] = ckRecord
                        plan.recordIDTransactionMap.updateValue(transaction, forKey: ckRecord.recordID)
                        plan.completed.append(older)
                    } else if plan.recordIDTransactionMap[ckRecord.recordID] == nil {
                        plan.recordsToSave.append(ckRecord)
                        plan.recordIDTransactionMap.updateValue(transaction, forKey: ckRecord.recordID)
                    }
                case .deleteZone:
                    if plan.zoneIDTransactionMap[ckRecord.recordID.zoneID] == nil {
                        plan.zonesToDelete.append(ckRecord.recordID.zoneID)
                        plan.zoneIDTransactionMap.updateValue(transaction, forKey: ckRecord.recordID.zoneID)
                    }
                case .deleteRecord:
                    if let saveIndex = plan.recordsToSave.firstIndex(where: { $0.recordID == ckRecord.recordID }) {
                        plan.recordsToSave.remove(at: saveIndex)
                        if let transaction = plan.recordIDTransactionMap[ckRecord.recordID] {
                            plan.completed.append(transaction)
                        } else {
                            assertionFailure("How?")
                        }
                    }

                    if !plan.recordsToDelete.contains(ckRecord.recordID) {
                        plan.recordsToDelete.append(ckRecord.recordID)
                        plan.recordIDTransactionMap.updateValue(transaction, forKey: ckRecord.recordID)
                    }
                case .deleteChildRecords:
                    plan.recordsToCascadeDelete.append(ckRecord.recordID)
                    plan.recordIDTransactionMap.updateValue(transaction, forKey: ckRecord.recordID)
            }
        }

        return plan
    }
}

extension MYSyncEngine {
    /// Sends the queued deletes after iCloud refused a save because the user's storage is full.
    ///
    /// iCloud refuses saves while storage is full but still accepts deletes, and deleting is how the user
    /// frees space. The refused save stops the pass, so without this the deletes queued behind it, such as
    /// the photos the user removed to make room, are never sent and iCloud stays full.
    ///
    /// A failing delete batch doesn't stop the others, since deletes don't depend on each other. An error
    /// that stops syncing, such as a retry-after, ends this pass like any other.
    ///
    /// - Parameter recordTypes: The record types to send deletes for, in dependency order, starting with
    ///   the type whose save iCloud refused.
    private func syncDeletesWhileICloudIsFull(recordTypes: [MYRecordType]) async {
        logger.log("🗄️ iCloud is full — sending the queued deletes, which free space", level: .warning)

        for recordType in recordTypes {
            let transactions = Self.transactionsToSendWhileICloudIsFull(
                queue.filter { $0.record.recordType == recordType }
            )
            var privateTransactions: [Transaction] = []
            var sharedTransactions: [Transaction] = []
            for transaction in transactions {
                switch transaction.databaseScope(using: cache) {
                    case .private:
                        privateTransactions.append(transaction)
                    case .shared:
                        sharedTransactions.append(transaction)
                    default:
                        assertionFailure("Unsupported database scope")
                }
            }

            for batch in privateTransactions.chunked(into: 200) + sharedTransactions.chunked(into: 200) {
                do {
                    try await syncTransactions(batch, recordType: recordType)
                } catch let error where SyncRetryPolicy.stopsSync(error) {
                    return
                } catch {
                    continue
                }
            }
        }
    }

    /// The transactions of one record type to send while iCloud is full, in queue order.
    ///
    /// - Record deletes and child-record deletes are sent: they free space.
    /// - A save is sent only when a later delete of the same record follows it. `planBatch` then completes
    ///   the save without uploading it, as it would in a normal pass, so it can't re-create the record later.
    /// - Every other save, and zone deletes, stay queued until iCloud has space again.
    static func transactionsToSendWhileICloudIsFull(_ transactions: [Transaction]) -> [Transaction] {
        struct RecordKey: Hashable {
            let recordName: String
            let zoneName: String?

            init(_ transaction: Transaction) {
                recordName = transaction.record.recordName
                zoneName = transaction.record.zoneName
            }
        }

        var lastDeleteIndex: [RecordKey: Int] = [:]
        for (index, transaction) in transactions.enumerated() where transaction.operationType == .deleteRecord {
            lastDeleteIndex[RecordKey(transaction)] = index
        }

        return transactions.enumerated().compactMap { index, transaction in
            switch transaction.operationType {
                case .deleteRecord, .deleteChildRecords:
                    return transaction
                case .createOrUpdate:
                    guard let deleteIndex = lastDeleteIndex[RecordKey(transaction)], deleteIndex > index else {
                        return nil
                    }
                    return transaction
                case .deleteZone:
                    return nil
            }
        }
    }
}

extension MYSyncEngine.SyncRetryPolicy {
    /// Whether a failed pass means the user's iCloud storage is full.
    static func isICloudFull(_ error: Error) -> Bool {
        guard case .pause(let ckError) = kind(of: error) else {
            return false
        }
        return ckError.code == .quotaExceeded
    }
}

extension MYSyncEngine {
    /// Handles CloudKit-related errors that occur during a transaction and determines how to proceed.
    ///
    /// This method interprets the `CKError` (or a general `Error`), categorizes it,
    /// and either retries the transaction, drops it permanently, or prepares a fix
    /// by fetching referenced records if needed.
    ///
    /// - Parameters:
    ///   - error: The `Error` encountered while syncing the transaction.
    ///   - transaction: The `MYTransaction` representing the current sync operation.
    func handleError(_ error: Error, for transaction: Transaction) {
        
        /// Internal enum to categorize how to handle different error types.
        enum KindOfError {
            case retryWithoutError   // Retry silently without logging
            case retryWithError      // Retry with error tracking and retry limit
            case dontSyncThis        // Drop from queue and attempt to recover or skip
        }
        
        let reason: String
        let errorKind: KindOfError
        
        /// Removes the transaction from the queue and informs the delegate.
        /// If the error was due to missing references, re-enqueues those first.
        func removeTransactionFromQueue(silenty: Bool = false) {
            guard queue.contains(where: { $0.id == transaction.id }) else {
                logger.log("🤔 Transaction not found in queue", level: .error)
                return
            }
            // Ask the delegate outside the queue lock: it may queue records itself.
            if !silenty,
               let recordsToSync = delegate?.handleUnsyncableRecord(
                recordID: transaction.record.recordName,
                recordType: transaction.record.recordType,
                reason: reason,
                error: error
               ) {
                let transactions = recordsToSync.compactMap { record in
                    getCreateUpdateTransaction(for: record)
                }
                mutateQueue { queue in
                    // Gone if it was discarded meanwhile; don't bring its fixes back.
                    guard let index = queue.firstIndex(where: { $0.id == transaction.id }) else {
                        return
                    }
                    queue.insert(contentsOf: transactions, at: index)
                }
            } else {
                cache.removeCache(for: transaction)
                mutateQueue { queue in
                    queue.removeAll { $0.id == transaction.id }
                }
            }
        }
        
        // Special handling for CloudKit errors
        if let error = error as? CKError {
            switch error.code {
                case .zoneNotFound, .userDeletedZone:
                    switch transaction.operationType {
                        case .createOrUpdate:
                            // These are unexpected here — handled earlier in sync
                            reason = "None"
                            errorKind = .retryWithoutError
                            logger.log(reason, error: error)
                        case .deleteZone, .deleteRecord, .deleteChildRecords:
                            // this is a success technically for delete records
                            reason = "None"
                            errorKind = .dontSyncThis
                            removeTransactionFromQueue(silenty: true)
                            return
                    }
                    
                    // Retryable errors — transient issues like network/server problems
                case .accountTemporarilyUnavailable, .networkUnavailable, .networkFailure,
                        .serverResponseLost, .zoneBusy, .serviceUnavailable, .requestRateLimited,
                        .operationCancelled, .notAuthenticated:
                    reason = "None"
                    errorKind = .retryWithoutError
                    
                    // Setup/config errors — dev needs to fix
                case .badContainer, .badDatabase, .missingEntitlement:
                    reason = "None"
                    errorKind = .retryWithoutError
                    
                    // Invalid data — usually due to unsynced references
                case .invalidArguments:
                    reason = "Invalid Arguments — this record has an unsynced reference. Return the referenced records and try syncing again."
                    errorKind = .dontSyncThis
                    
                    // Unexpected — only one record is synced at a time
                case .partialFailure:
                    // TODO: find out which partially failed and if not this record, mark it as success
                    reason = "Partial Failure."
                    errorKind = .retryWithError
                    
                    // CloudKit not supported by user's iCloud account
                case .managedAccountRestricted:
                    reason = "User's account doesn't have access to CloudKit."
                    errorKind = .retryWithoutError
                    
                    // Permissions issue for current user/account
                case .permissionFailure:
                    reason = "User doesn't have permission to modify this record."
                    errorKind = .dontSyncThis
                    
                    // Shouldn’t occur in transaction-based sync
                case .alreadyShared, .participantMayNeedVerification, .tooManyParticipants, .participantAlreadyInvited:
                    reason = "Share failure — should not apply to transactions."
                    errorKind = .dontSyncThis
                    
                    // Asset issues — usually should’ve been cleaned up after successful sync
                case .assetFileNotFound, .assetFileModified, .assetNotAvailable:
                    reason = "Asset error — file was not found or has changed. Retry the sync."
                    errorKind = .retryWithError
                    
                    // Save conflict between device and server record
                case .serverRecordChanged:
                    reason = "Record conflict between server and device."
                    errorKind = .retryWithError
                    
                    // Referenced record is missing in CloudKit
                case .referenceViolation:
                    reason = "Reference violation — record references another that isn’t synced. Return the referenced record(s) and try again."
                    errorKind = .dontSyncThis
                    
                    // Schema issues — field constraints or requirements not met
                case .constraintViolation:
                    reason = "Constraint violation — check CloudKit Dashboard for required fields or rules not adhered to."
                    errorKind = .dontSyncThis
                    
                    // iCloud quota/limit issues
                case .quotaExceeded:
                    reason = "Quota exceeded — iCloud storage full."
                    errorKind = .retryWithoutError
                    
                case .limitExceeded:
                    reason = "Limit exceeded."
                    errorKind = .retryWithoutError
                    
                    // Sync tokens no longer valid
                case .changeTokenExpired:
                    reason = "Change token has expired."
                    errorKind = .retryWithError
                    
                    // Item doesn’t exist anymore
                case .unknownItem:
                    reason = "Unknown item — possibly deleted or inaccessible."
                    errorKind = .retryWithError
                    if transaction.operationType == .createOrUpdate {
                        // The cached system fields point at a record the server no longer has; retry as a new record.
                        cache.deleteEncodedSystemFields(for: transaction.record.recordName)
                    }
                    
                case .internalError:
                    reason = "Internal CloudKit error — rare."
                    errorKind = .retryWithoutError
                    
                case .incompatibleVersion:
                    reason = "Incompatible CloudKit version — possibly outdated Xcode or SDK."
                    errorKind = .retryWithoutError
                    
                case .resultsTruncated:
                    reason = "CloudKit response too large — truncated."
                    errorKind = .retryWithError
                    
                case .serverRejectedRequest:
                    reason = "Server rejected request multiple times."
                    errorKind = .retryWithError
                    
                case .batchRequestFailed:
                    // TODO: find out which partially failed and if not this record, mark it as success
                    reason = "Batch request failed."
                    errorKind = .retryWithError
                    
                    // Catch-all for unknown CKError codes
                @unknown default:
                    reason = "@unknown CKError — please investigate."
                    errorKind = .retryWithError
            }
            
        } else {
            // Non-CKError — retry with logging
            reason = error.localizedDescription
            errorKind = .retryWithError
        }
        
        logger.log(reason, error: error)
        
        // Handle the error based on its category
        switch errorKind {
            case .retryWithoutError:
                // Do nothing, transaction stays in queue and will retry
                break
                
            case .retryWithError:
                // Count the attempt atomically; `nil` means the transaction already left the queue.
                let hasAttemptsLeft: Bool? = mutateQueue { queue in
                    guard let index = queue.firstIndex(where: { $0.id == transaction.id }) else {
                        return nil
                    }
                    guard queue[index].attempts < maxRetryAttempts else {
                        return false
                    }
                    queue[index].attempts += 1
                    return true
                }
                switch hasAttemptsLeft {
                    case true?:
                        break
                    case false?:
                        removeTransactionFromQueue()
                    case nil:
                        logger.log("🤔 Transaction not found in queue", level: .error)
                }
                
            case .dontSyncThis:
                removeTransactionFromQueue()
        }
    }
}

extension MYSyncEngine {
    
    /// Recursively deletes all child records of a given parent `CKRecord.ID` across all record types.
    ///
    /// This function uses a breadth-first traversal to find all records that have the given record as their parent,
    /// and deletes them in a cascading manner. It relies on a `MYCloudEngineDelegate` to provide all record types.
    ///
    /// - Parameters:
    ///   - recordID: The parent `CKRecord.ID` whose child records need to be deleted.
    ///   - scope: The `CKDatabase.Scope` where the records exist (`.private`, `.shared`, etc.).
    /// - Throws: Any errors thrown during record querying or deletion.
    ///
    /// > relevant record types are returned by the delegate's `syncableRecordTypesInDependencyOrder()` method.
    private func cascadeDeleteChildRecords(for recordID: CKRecord.ID, in scope: CKDatabase.Scope) async throws {
        guard let recordTypes = delegate?.syncableRecordTypesInDependencyOrder() else {
            return
        }
        
        let database = ckContainer.database(with: scope)
        
        try await withThrowingTaskGroup(of: Void.self) { [weak self] group in
            for recordType in recordTypes {
                group.addTask {
                    let query = CKQuery(recordType: recordType, predicate: NSPredicate(format: "parent == %@", recordID))
                    let childRecordIDs = (try await self?.getRecordIDs(with: query, zoneID: recordID.zoneID, scope: scope) ?? [])

                    try await withThrowingTaskGroup(of: Void.self) { childGroup in
                        for childRecordID in childRecordIDs {
                            childGroup.addTask {
                                try await self?.cascadeDeleteChildRecords(for: childRecordID, in: scope)
                            }
                        }
                        try await childGroup.waitForAll()
                    }

                    if !childRecordIDs.isEmpty {
                        _ = try await database.modifyRecords(saving: [], deleting: childRecordIDs)
                    }
                }
            }

            try await group.waitForAll()
        }
    }
    
    /// Recursively fetches all matching `CKRecord.ID`s for a given query in a specific zone and database scope.
    ///
    /// This function handles CloudKit pagination using `CKQueryOperation.Cursor` under the hood.
    ///
    /// - Parameters:
    ///   - query: The `CKQuery` defining the predicate and sort descriptors for fetching records.
    ///   - cursor: An optional `CKQueryOperation.Cursor` if continuing a paginated query (used in recursion).
    ///   - zoneID: The `CKRecordZone.ID` indicating the zone to query within.
    ///   - scope: The `CKDatabase.Scope` (`.private` or `.shared`) determining the target database. We are not supporting `public` as of now
    /// - Returns: An array of  `CKRecord.ID`.
    /// - Throws: Rethrows any errors from the CKOperations
    private func getRecordIDs(
        with query: CKQuery,
        cursor: CKQueryOperation.Cursor? = nil,
        zoneID: CKRecordZone.ID,
        scope: CKDatabase.Scope
    ) async throws -> [CKRecord.ID] {
        
        var recordIDs: [CKRecord.ID] = []
        let database = ckContainer.database(with: scope)

        let result: (matchResults: [(CKRecord.ID, Result<CKRecord, any Error>)], queryCursor: CKQueryOperation.Cursor?)

        if let cursor {
            // Continue from the previous query cursor
            result = try await database.records(continuingMatchFrom: cursor, desiredKeys: [])
        } else {
            // Start a fresh query in the given zone
            result = try await database.records(matching: query, inZoneWith: zoneID, desiredKeys: [])
        }

        // Collect all matched record IDs
        recordIDs.append(contentsOf: result.matchResults.map { $0.0 })
        /*
         /// better, do this in the future, think what can go wrong first
         for (recordID, matchResult) in result.matchResults {
             switch matchResult {
                 case .success:
                     recordIDs.append(recordID)
                 case .failure(let error):
                     throw error
             }
         }
         */

        // If there's a cursor, recurse to fetch the next batch
        if let nextCursor = result.queryCursor {
            let moreIDs = try await getRecordIDs(
                with: query,
                cursor: nextCursor,
                zoneID: zoneID,
                scope: scope
            )
            recordIDs.append(contentsOf: moreIDs)
        }

        return recordIDs
    }
}
