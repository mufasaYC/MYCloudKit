**`MYCloudKit`** is a framework designed to simplify and automate CloudKit syncing, deletion, and fetching operations for your app. This guide explains how to integrate and use the various features of `MYCloudKit`.

## 🛠 Getting Your Model Ready to Sync

To sync your models with CloudKit using **`MYCloudKit`**, you must conform them to the **`MYRecordConvertible`** protocol. This enables the sync engine to understand how to convert your custom data types into CKRecords.

### ✅ Step-by-step Guide

1. **Conform Your Model to `MYRecordConvertible`** 

Add protocol conformance to your struct or class.

2. **Implement Record Identification**
    - `myRecordID`: A unique identifier (e.g., UUID or your model’s primary key).
    - `myRecordType`: The record type (e.g., "Task", "Note").
3. **Group Records with `myRootGroupID`** (optional)

This lets you group related records (like all tasks in a project) into a CloudKit zone. Especially useful when sharing.

> If you project has tasks, tags, subtasks and more other such models, make sure everyone's `myRootGroupID` is the `projectID`.

4. **Define Hierarchies with `myParentID`** (optional)

Use this to model parent-child relationships like folders and files. 

If A is the parent of B and B is the parent of C, sharing A would share A, B and C. Sharing B would only share B and C.

> Prefer `.reference(...)` in `myProperties` unless you specifically want record-level sharing.

5. **Map Properties to CloudKit-Compatible Values**

Use the `myProperties` dictionary to define each field using `MYRecordValue` (e.g. .string, .bool, .reference, etc.).

> CloudKit reserves `creationDate`, `creatorUserRecordID`, `lastModifiedUserRecordID`, `modificationDate`, `recordChangeTag`, `recordID`, and `recordType` for record metadata. MYCloudKit fails with a descriptive assertion if `myProperties` contains one of these keys. Rename the mapped key—for example, use `createdAt` instead of `creationDate`.

> Wrap a value in `.encrypted(...)`, e.g. `"body": .encrypted(.string(body))`, to store it in the record's `encryptedValues` instead of a plain field. CloudKit can't change whether an existing field is encrypted, so use a new key for data that was previously synced unencrypted. Assets are already encrypted by CloudKit, and references can't be encrypted.

### Example: Syncing a Task Model

```swift
struct Task: MYRecordConvertible {
    let id: String
    let title: String
    let isDone: Bool
    let project: Project

    var myRecordID: String { id }
    var myRecordType: String { "Task" }
    var myRootGroupID: String? { project.id }

    var myProperties: [String: MYRecordValue] {
        [
            "title": .string(title),
            "isDone": .bool(isDone),
            "project": .reference(project, deleteRule: .deleteSelf)
        ]
    }
}
```

> ✅ With this setup, `MYCloudKit` knows how to save, update, delete, and share your Task model in CloudKit.

## Steps for Syncing, Deleting, and Fetching

1. Set Up MYSyncEngine

Before you start syncing, initialize the MYSyncEngine, which is responsible for managing all CloudKit operations:

```swift
let syncEngine = MYSyncEngine()
syncEngine.delegate = self  // Implement MYSyncDelegate to handle syncing and fetching
```

By default, the engine fetches and subscribes to changes in both the private and shared
CloudKit databases. If your app does not use sharing, limit it to the private database to
avoid unnecessary CloudKit work:

```swift
let syncEngine = MYSyncEngine(databaseScopes: [.private])
```

You can likewise use `databaseScopes: [.shared]` for a shared-only fetch configuration.
The public database is not supported.

`databaseScopes` controls what is fetched and subscribed to. Synced records are always uploaded
to the database that owns their zone.

> Note: If you're going to be fetching/syncing from outside the main app target, make sure you provide `userDefaultsSuiteName` of the App Group so we can fetch correctly and efficiently. Every process in the App Group, such as your app, its widgets and its extensions, then shares one queue of changes waiting to sync, so a change queued in one is never lost when another saves its own.

> Provide the correct `containerIdentifier` if you're not using the default one. 

> CloudKit requests run at its default, discretionary priority, so the system holds them while it sees your app as in the background. A process it never sees in the foreground, such as a command-line tool, should pass `qualityOfService: .userInitiated` so its requests run straight away.

2. Syncing Records

To sync records, call the `sync(_:)` method on the `MYSyncEngine`. This will enqueue the record for syncing with CloudKit. The engine automatically handles uploading the record, retrying if necessary, and ensuring dependent records are synced in the correct order.

Example of syncing a Task record:

```swift
let task = Task(id: "task123", title: "Finish homework", isDone: false)
syncEngine.sync(task)
```

To queue many records at once (for example, re-uploading a whole group), pass an array. The records are queued in order and the queue is saved once:

```swift
syncEngine.sync([project] + project.tasks)
```

> It is your responsibility to sync data sensibly. Don't sync a newly created Task first and then the Project it belongs to (provided it has never been synced) which is conceptually incorrect. A new Project should be synced first and then the newly created Task. This is to ensure that Project that the Task to reference in CloudKit is already present before it (either in the queue or in CloudKit itself).
> Currently the logic is that the last write wins, in a future commit we will allow you to resolve the conflict via the `MYSyncDelegate`.

3. Deleting Records

To delete records, use the `delete(_:)` method. You can delete either a single record or an entire group of records (such as a Task and all its subtasks). The engine ensures dependent records are deleted in the right order and also handles zone deletion if needed.

Example of deleting a Task:

```swift
syncEngine.delete(task)
```

`delete(_:)` also takes an array of records.

To drop changes that are queued but not yet uploaded, for example right before deleting all of the user's data, call `discardQueuedChanges(inGroupIDs:)`. Pass `nil` to drop everything:

```swift
syncEngine.discardQueuedChanges()
```

> By default CloudKit doesn't cascade delete all records that may reference a task. If you want this, we have exposed a parameter `shouldDeleteChildRecords` which defaults to `false`. You can set this to `true`, if you desire that behaviour.

4. Fetching Records

To fetch records from CloudKit, use the `fetch()` method. This fetches records modified or created since the last sync from the database scopes configured when initializing the engine, ensuring your app stays up-to-date.

Example of fetching records:

```swift
await syncEngine.fetch()
```

You can observe the fetchState to track whether the fetch operation is in progress, completed, or failed.

5. Handle Record Relationships

`MYCloudKit` supports hierarchical relationships between records. For example, a Task may reference a Project record. To ensure proper syncing, define the correct parent-child relationships using `myParentID` and myRootGroupID in your MYRecordConvertible models.

6. Use CloudKit Sharing

For apps that support sharing, `MYCloudKit` integrates with CloudKit’s `CKShare` feature. You can create shares at the record level (for individual records and their nested records using a proper child-parent hierarchy) or zone level (for whole groups of records).

### Example of creating a share for a Task:

```swift
let (share, container) = try await syncEngine.createShare(with: "Shared Task List", for: task)
let controller = UICloudSharingController(share: share, container: container)
// present that controller or wrap it in a UIViewControllerRepresentable :P
```

> ⚠ Note: Don't spend hours debugging why sharing isn't working. Add `CKSharingSupported` in your info.plist and set it to `true` / `YES`.

To accept a share, make sure you have implemented the following function in your `SceneDelegate` , that is all that is required to enable sync. Pretty simple, right?

```swift
func windowScene(_ windowScene: UIWindowScene, userDidAcceptCloudKitShareWith cloudKitShareMetadata: CKShare.Metadata) {
        Task {
            try await syncEngine.acceptShare(
                cloudKitShareMetadata: cloudKitShareMetadata
            )
        }
    }
```

7. MYSyncDelegate

Don't forget to conform to the `MYSyncDelegate` protocol. This delegate handles all sync-related communication between your app’s local storage and CloudKit.

You’ll implement methods to:

- Save and delete synced records locally
- Remove entire record groups (zones)
- Recover from sync failures by correcting broken records
- Provide the list of record types your app uses (in order of dependency)

### When a Group's Zone Is Deleted

When a zone is deleted in CloudKit (for example the user deleted the app's data in iCloud Settings), you get `didReceiveGroupIDsToDelete(_:)`. You decide what happens to the local data. Delete it to match iCloud, or keep it and queue the group's records with `sync(_:)`. MYCloudKit re-creates the zone and uploads them as new records:

```swift
func didReceiveGroupIDsToDelete(_ ids: [String]) async -> Bool {
    syncEngine.sync(await store.records(inGroups: ids))
    return true
}
```

### Record Type Order Matters

The most important method is:

```swift
func syncableRecordTypesInDependencyOrder() -> [MYRecordType]
```

This function tells `MYCloudKit` the order in which your records should be given back to you in order to save. The order **must respect reference and parent-child dependencies**.

If a record (e.g. Task) references another record (e.g. Project), then Project must appear *before* Task in the array. So when you receive the array of records to save, we'll send [Project] first to you to save and then the [Task] so that when Task is referencing the Project, it is locally present in your database!
func syncableRecordTypesInDependencyOrder() -> [MYRecordType] {
return [
"Project",   // Zone root / parent
"Task",      // References Project
"Subtask"    // References Task
]
}

### ✅ Example:

```swift
func syncableRecordTypesInDependencyOrder() -> [MYRecordType] {
    return [
        "Project",   // Root
        "Tag",       // Tasks may reference them so they're before Task
        "Task",      // References Project and Tags
        "Subtask"    // References Task
    ]
}
```

7. Handling Sync Errors and Retries

`MYCloudKit` automatically retries failed sync operations up to a configurable limit (`maxRetryAttempts` provided while initialising `CKSyncEngine`). If a record fails to sync, you can inspect the error and decide whether to fix the issue and retry or exclude the record.

You can implement the `handleUnsyncableRecord` method in `MYSyncDelegate` to customize error handling:

```swift
func handleUnsyncableRecord(recordID: String, recordType: String, reason: String, error: Error) -> [any MYRecordConvertible]? {
    // Return a fixed version of the record for retrying, or nil to skip syncing
    return nil
}
```

The engine also takes care not to hammer CloudKit when syncing fails:

- **Throttling:** when CloudKit returns a `retryAfterSeconds`, no sync is attempted before that time, whether it is triggered by an edit, `beginSync()` or a foreground. A single retry is scheduled for when it expires.
- **Transient errors:** network and server errors without a hint are retried automatically with exponential backoff (2s, 4s, 8s, … up to about 5 minutes, with jitter). The backoff resets after a successful sync.
- **Account-wide errors:** on `.quotaExceeded`, iCloud account errors or a misconfigured container, syncing pauses and `syncPausedError` is set. Edits stay queued, and syncing resumes when the app returns to the foreground (on a Mac, when it becomes active) or you call `beginSync()`, for example after the user frees up iCloud storage.
- **Relaunching:** edits still queued when the app quit are sent as soon as the engine is created at the next launch, without waiting for a new edit.
- **Oversized requests:** a batch rejected with `.limitExceeded` is split into smaller requests instead of being retried unchanged.

```swift
syncEngine.$syncPausedError
    .sink { error in
        // e.g. show "iCloud storage is full" when error?.code == .quotaExceeded
    }
```

8. Receiving Push Notifications

To ensure your app stays in sync with remote changes (e.g., when another device modifies shared records), make sure to call `.fetch()` on the `MYSyncEngine` when your app receives a CloudKit push notification.

This is especially important for background and foreground updates.

### ✅ Example: Handle Push in AppDelegate

```swift
func application(
    _ application: UIApplication,
    didReceiveRemoteNotification userInfo: [AnyHashable : Any]
) async -> UIBackgroundFetchResult {
    await AppState.shared.syncEngine.fetch()
    return .newData
}
```
> Note: These push notifications aren't received on simulator. Works only on a real device. 
> This allows your app to stay updated by fetching the latest changes from CloudKit as soon as a silent push notification is received. MYCloudKit automatically sets up silent push notifications for changes in the configured private and/or shared databases.

## Apps using `MYCloudKit`

<!-- apps-using-mycloudkit:start -->
| Icon | App | Developer | Category |
| :--: | :-- | :-- | :-- |
| <a href="https://apps.apple.com/us/app/tasks-to-do-lists-reminders/id1502903102?uo=4"><img src="https://is1-ssl.mzstatic.com/image/thumb/Purple221/v4/6c/04/0c/6c040cad-bd51-c8ce-3c80-3be2d89a677b/AppIcon-0-0-1x_U007epad-0-0-0-1-0-0-sRGB-85-220.png/100x100bb.jpg" width="56" height="56" alt="Tasks: To Do Lists &amp; Reminders app icon"></a> | <a href="https://apps.apple.com/us/app/tasks-to-do-lists-reminders/id1502903102?uo=4"><strong>Tasks: To Do Lists &amp; Reminders</strong></a> | Msquare Labs Technologies Private Limited | Productivity |
| <a href="https://apps.apple.com/us/app/auralog-migraine-pain-tracker/id6752360306?uo=4"><img src="https://is1-ssl.mzstatic.com/image/thumb/Purple211/v4/a0/74/2e/a0742e71-5ffe-fc66-cdf1-10245c03ed9e/Auralog_4-0-0-1x_U007ephone-0-0-0-1-0-0-sRGB-85-220.png/100x100bb.jpg" width="56" height="56" alt="Auralog: Migraine Pain Tracker app icon"></a> | <a href="https://apps.apple.com/us/app/auralog-migraine-pain-tracker/id6752360306?uo=4"><strong>Auralog: Migraine Pain Tracker</strong></a> | Aberfeldy Studios, LLC | Medical |
| <a href="https://apps.apple.com/us/app/pediapal-child-health-monitor/id6739232517?uo=4"><img src="https://is1-ssl.mzstatic.com/image/thumb/Purple211/v4/72/db/02/72db0200-910f-2aa9-197c-e0d6098f2b59/AppIcon-0-0-1x_U007ephone-0-0-0-1-0-0-sRGB-85-220.png/100x100bb.jpg" width="56" height="56" alt="Pediapal: Child Health Monitor app icon"></a> | <a href="https://apps.apple.com/us/app/pediapal-child-health-monitor/id6739232517?uo=4"><strong>Pediapal: Child Health Monitor</strong></a> | Aberfeldy Studios, LLC | Health &amp; Fitness |
| <a href="https://apps.apple.com/us/app/art-of-fauna-cozy-puzzles/id1630468596?uo=4"><img src="https://is1-ssl.mzstatic.com/image/thumb/Purple221/v4/27/cf/03/27cf03e2-7ded-804a-4cad-5e961dba4731/AppIconNormal-0-0-1x_U007epad-0-0-0-1-0-0-sRGB-85-220.png/100x100bb.jpg" width="56" height="56" alt="Art of Fauna: Cozy Puzzles app icon"></a> | <a href="https://apps.apple.com/us/app/art-of-fauna-cozy-puzzles/id1630468596?uo=4"><strong>Art of Fauna: Cozy Puzzles</strong></a> | Klemens Strasser | Games |
| <a href="https://apps.apple.com/us/app/art-of-flora-cozy-jigsaw/id6743834964?uo=4"><img src="https://is1-ssl.mzstatic.com/image/thumb/Purple221/v4/85/06/71/850671e3-d233-6770-3a50-05a37bb3b815/AppIcon-0-0-1x_U007epad-0-0-0-1-0-0-sRGB-85-220.png/100x100bb.jpg" width="56" height="56" alt="Art of Flora: Cozy Jigsaw app icon"></a> | <a href="https://apps.apple.com/us/app/art-of-flora-cozy-jigsaw/id6743834964?uo=4"><strong>Art of Flora: Cozy Jigsaw</strong></a> | Klemens Strasser | Games |
| <a href="https://apps.apple.com/us/app/pocketshelf-tbr-book-tracker/id6745476834?uo=4"><img src="https://is1-ssl.mzstatic.com/image/thumb/Purple221/v4/52/d0/1e/52d01e25-1820-bb1c-b069-deee6141e0a5/AppIcon-0-0-1x_U007epad-0-0-0-1-0-0-sRGB-85-220.png/100x100bb.jpg" width="56" height="56" alt="PocketShelf: TBR Book Tracker app icon"></a> | <a href="https://apps.apple.com/us/app/pocketshelf-tbr-book-tracker/id6745476834?uo=4"><strong>PocketShelf: TBR Book Tracker</strong></a> | Klemens Strasser | Book |
<!-- apps-using-mycloudkit:end -->

Is your app built with `MYCloudKit`? Add its numeric App Store ID to
[`app.json`](app.json):

```json
{
  "appStoreIds": [
    1234567890
  ]
}
```

The app's name, developer, icon, category, and link are fetched from Apple's
public App Store lookup API. Open a pull request with the new ID; GitHub
validates it and updates the showcase on the pull request automatically. A
post-merge refresh handles contributions from forks, which GitHub does not let
the repository bot modify directly.

### Sample project

[Bad Habit Tracker App](https://github.com/mufasaYC/Bad-Habits) is a small
example project demonstrating `MYCloudKit`.

## ☁️ Built with Care

`MYCloudKit` is crafted to simplify CloudKit syncing so you can focus on building great apps and not wrestling with APIs as I have for the initial years.

If you found this helpful or you’re using it in your app, I’d love to hear from you!

Feel free to reach out on [X (Twitter)](https://x.com/mufasayc), [Instagram](https://instagram.com/mufasayc), or wherever you hang out. 

I’m probably there as @mufasayc.
