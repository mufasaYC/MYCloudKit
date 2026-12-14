//
//  Created by Mustafa Yusuf on 16/10/26.
//

import Foundation

extension MYSyncEngine {
    /// The persisted queue of pending transactions.
    ///
    /// Records are queued from any thread while a sync pass, which runs off the main thread,
    /// removes completed transactions. Every change happens under one lock so none are lost.
    ///
    /// Processes sharing the cache through an App Group, such as an app, its widgets and its extensions, each run
    /// an engine of their own, and the saved queue is the one they share. Each change is made to the saved queue,
    /// under a lock every process takes, and a queue another process has saved since is read again first, so one
    /// process saving never drops what another queued.
    final class TransactionQueue {
        private var transactions: [Transaction]
        /// The saved version `transactions` was last read from or saved as.
        private var version: Cache.TransactionQueueVersion?
        private let lock = NSLock()
        private let cache: Cache

        init(cache: Cache) {
            self.cache = cache
            (transactions, version) = cache.withTransactionQueueLock {
                (cache.retrieveTransactionQueue(), cache.transactionQueueVersion())
            }
        }

        /// A snapshot of the pending transactions, including those another process has queued.
        var snapshot: [Transaction] {
            lock.lock()
            defer { lock.unlock() }
            cache.withTransactionQueueLock {
                reloadIfSavedElsewhere()
            }
            return transactions
        }

        /// Changes the queue atomically and persists it once.
        ///
        /// - Important: Never call the delegate or anything that may queue records from `body`; the lock is not reentrant.
        @discardableResult
        func mutate<T>(_ body: (inout [Transaction]) -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return cache.withTransactionQueueLock {
                reloadIfSavedElsewhere()
                let result = body(&transactions)
                // Written under the lock so an older snapshot can never overwrite a newer one on disk.
                cache.cacheTransactionQueue(transactions)
                version = cache.transactionQueueVersion()
                return result
            }
        }

        /// Reads the saved queue again when another process has saved it since. A queue that can't be read keeps
        /// this one, which the next change saves over it. Called holding both locks.
        private func reloadIfSavedElsewhere() {
            let savedVersion = cache.transactionQueueVersion()
            guard savedVersion != version else {
                return
            }
            if let saved = cache.readTransactionQueue() {
                transactions = saved
            }
            version = savedVersion
        }
    }
}
