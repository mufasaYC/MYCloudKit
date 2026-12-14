import CloudKit
import XCTest
@testable import MYCloudKit

final class QueueConcurrencyTests: XCTestCase {
    private typealias Transaction = MYSyncEngine.Transaction

    func testConcurrentAppendsAreKeptWhileCompletedTransactionsAreRemoved() {
        let directoryURL = temporaryDirectoryURL()
        defer { try? FileManager.default.removeItem(at: directoryURL) }

        let queue = MYSyncEngine.TransactionQueue(cache: makeCache(at: directoryURL))
        let completed = (0..<200).map { makeTransaction(recordName: "completed-\($0)") }
        queue.mutate { $0.append(contentsOf: completed) }
        let completedIDs = Set(completed.map(\.id))

        let appended = (0..<500).map { makeTransaction(recordName: "new-\($0)") }
        DispatchQueue.concurrentPerform(iterations: appended.count + 1) { index in
            if index == appended.count {
                // A sync pass finishing while records are queued from other threads.
                queue.mutate { $0.removeAll { completedIDs.contains($0.id) } }
            } else {
                queue.mutate { $0.append(appended[index]) }
            }
        }

        XCTAssertEqual(Set(queue.snapshot.map(\.id)), Set(appended.map(\.id)))
    }

    func testQueueIsPersisted() {
        let directoryURL = temporaryDirectoryURL()
        defer { try? FileManager.default.removeItem(at: directoryURL) }

        let transaction = makeTransaction(recordName: "persisted")
        MYSyncEngine.TransactionQueue(cache: makeCache(at: directoryURL)).mutate { $0.append(transaction) }

        XCTAssertEqual(
            MYSyncEngine.TransactionQueue(cache: makeCache(at: directoryURL)).snapshot.map(\.id),
            [transaction.id]
        )
    }

    func testQueuesInTwoProcessesKeepEachOthersTransactions() {
        let directoryURL = temporaryDirectoryURL()
        defer { try? FileManager.default.removeItem(at: directoryURL) }

        // Two processes in one App Group, such as an app and its widget, each with its own queue.
        let app = MYSyncEngine.TransactionQueue(cache: makeCache(at: directoryURL))
        let widget = MYSyncEngine.TransactionQueue(cache: makeCache(at: directoryURL))
        let fromApp = makeTransaction(recordName: "app")
        let fromWidget = makeTransaction(recordName: "widget")

        app.mutate { $0.append(fromApp) }
        widget.mutate { $0.append(fromWidget) }
        let later = makeTransaction(recordName: "later")
        app.mutate { $0.append(later) }

        let expected = [fromApp.id, fromWidget.id, later.id]
        XCTAssertEqual(app.snapshot.map(\.id), expected)
        XCTAssertEqual(widget.snapshot.map(\.id), expected)
        XCTAssertEqual(MYSyncEngine.TransactionQueue(cache: makeCache(at: directoryURL)).snapshot.map(\.id), expected)
    }

    func testTransactionsSentByAnotherProcessStayRemoved() {
        let directoryURL = temporaryDirectoryURL()
        defer { try? FileManager.default.removeItem(at: directoryURL) }

        let app = MYSyncEngine.TransactionQueue(cache: makeCache(at: directoryURL))
        let sent = makeTransaction(recordName: "sent")
        let waiting = makeTransaction(recordName: "waiting")
        app.mutate { $0.append(contentsOf: [sent, waiting]) }

        // Another process sends one and removes it.
        let widget = MYSyncEngine.TransactionQueue(cache: makeCache(at: directoryURL))
        widget.mutate { $0.removeAll { $0.id == sent.id } }

        let edit = makeTransaction(recordName: "edit")
        app.mutate { $0.append(edit) }

        XCTAssertEqual(app.snapshot.map(\.id), [waiting.id, edit.id])
        XCTAssertEqual(widget.snapshot.map(\.id), [waiting.id, edit.id])
    }

    func testConcurrentChangesFromTwoProcessesAreAllKept() {
        let directoryURL = temporaryDirectoryURL()
        defer { try? FileManager.default.removeItem(at: directoryURL) }

        let queues = [
            MYSyncEngine.TransactionQueue(cache: makeCache(at: directoryURL)),
            MYSyncEngine.TransactionQueue(cache: makeCache(at: directoryURL)),
        ]
        let appended = (0..<300).map { makeTransaction(recordName: "item-\($0)") }
        DispatchQueue.concurrentPerform(iterations: appended.count) { index in
            queues[index % queues.count].mutate { $0.append(appended[index]) }
        }

        for queue in queues {
            XCTAssertEqual(Set(queue.snapshot.map(\.id)), Set(appended.map(\.id)))
        }
    }

    func testAnUnreadableSavedQueueKeepsTheQueueInMemory() throws {
        let directoryURL = temporaryDirectoryURL()
        defer { try? FileManager.default.removeItem(at: directoryURL) }

        let queue = MYSyncEngine.TransactionQueue(cache: makeCache(at: directoryURL))
        let transaction = makeTransaction(recordName: "kept")
        queue.mutate { $0.append(transaction) }
        try Data("not a queue".utf8).write(to: directoryURL.appendingPathComponent("transaction_cache.json"))

        XCTAssertEqual(queue.snapshot.map(\.id), [transaction.id])
        queue.mutate { _ in }
        XCTAssertEqual(
            MYSyncEngine.TransactionQueue(cache: makeCache(at: directoryURL)).snapshot.map(\.id),
            [transaction.id]
        )
    }

    func testSavesInOneProcessKeepAnotherProcesssTransactions() {
        let directoryURL = temporaryDirectoryURL()
        defer { try? FileManager.default.removeItem(at: directoryURL) }

        let app = MYSyncEngine.TransactionQueue(cache: makeCache(at: directoryURL))
        let widget = MYSyncEngine.TransactionQueue(cache: makeCache(at: directoryURL))
        let fromWidget = makeTransaction(recordName: "widget")
        widget.mutate { $0.append(fromWidget) }
        let fromApp = makeTransaction(recordName: "app")
        _ = app.enqueueSaves([fromApp])

        XCTAssertEqual(
            MYSyncEngine.TransactionQueue(cache: makeCache(at: directoryURL)).snapshot.map(\.id),
            [fromWidget.id, fromApp.id]
        )
    }

    func testDiscardingQueuedChangesFiltersByGroup() {
        let journal = makeTransaction(recordName: "journal", zoneName: "Journals")
        let ungrouped = makeTransaction(recordName: "ungrouped", zoneName: nil)

        XCTAssertTrue(MYSyncEngine.transaction(journal, isIn: ["Journals"]))
        XCTAssertFalse(MYSyncEngine.transaction(journal, isIn: ["Zens"]))
        XCTAssertFalse(MYSyncEngine.transaction(ungrouped, isIn: ["Journals"]))
        XCTAssertTrue(MYSyncEngine.transaction(ungrouped, isIn: nil))
    }

    private func makeTransaction(recordName: String, zoneName: String? = "Journals") -> Transaction {
        .init(
            id: .init(),
            operationType: .createOrUpdate,
            record: .init(recordName: recordName, recordType: "Item", zoneName: zoneName, parentRecordName: nil),
            properties: [:]
        )
    }

    private func makeCache(at directoryURL: URL) -> MYSyncEngine.Cache {
        .init(cacheDirectoryURL: directoryURL, logger: .init(currentLevel: .none))
    }

    private func temporaryDirectoryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("MYCloudKitTests")
            .appendingPathComponent(UUID().uuidString)
    }
}
