//
//  CollectionSyncEngineLocalSaveTests.swift
//  SwiftfulDataManagers
//
//  Tests for how CollectionSyncEngine writes the collection to local persistence.
//

import Foundation
import Testing
@testable import SwiftfulDataManagers

@Suite("CollectionSyncEngine Local Save Tests")
@MainActor
struct CollectionSyncEngineLocalSaveTests {

    // MARK: - Test Model

    struct TestItem: DataSyncModelProtocol {
        let id: String
        var title: String
    }

    // MARK: - Helpers

    func createEngine(
        collection: [TestItem] = []
    ) -> (CollectionSyncEngine<TestItem>, BurstRemoteCollectionService<TestItem>, RecordingCollectionPersistence<TestItem>) {
        let remote = BurstRemoteCollectionService<TestItem>(collection: collection)
        let local = RecordingCollectionPersistence<TestItem>()
        let engine = CollectionSyncEngine<TestItem>(
            remote: remote,
            managerKey: "local_save_items",
            local: local,
            logger: nil
        )
        return (engine, remote, local)
    }

    func items(_ range: Range<Int>) -> [TestItem] {
        range.map { TestItem(id: "item_\($0)", title: "Item \($0)") }
    }

    /// Waits until `condition` holds and no save is running, or 5 seconds pass.
    func waitUntilSaved(
        _ local: RecordingCollectionPersistence<TestItem>,
        where condition: () -> Bool
    ) async -> Bool {
        for _ in 0..<500 {
            if condition() && local.runningSaves == 0 {
                // A follow-up save, if one is due, starts within this pause.
                try? await Task.sleep(for: .milliseconds(30))
                if condition() && local.runningSaves == 0 {
                    return true
                }
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    // MARK: - Tests

    @Test("A burst of listener updates is saved in at most two full saves")
    func testUpdateBurstIsSavedOnce() async {
        let (engine, remote, local) = createEngine()
        await engine.startListening()
        _ = await waitUntilSaved(local) { local.saveCount >= 1 }
        let savesBeforeBurst = local.saveCount

        // A listener's first snapshot: every document, one after another.
        remote.emitUpdates(items(0..<200))

        let saved = await waitUntilSaved(local) { local.stored.count == 200 }
        #expect(saved)
        #expect(engine.currentCollection.count == 200)
        #expect(local.saveCount - savesBeforeBurst <= 2)
        #expect(local.mostSavesRunningAtOnce == 1)
    }

    @Test("Updates that arrive during a save are stored by a follow-up save")
    func testUpdatesDuringSaveAreStored() async {
        let (engine, remote, local) = createEngine()
        await engine.startListening()
        _ = await waitUntilSaved(local) { local.saveCount >= 1 }
        let savesBeforeBursts = local.saveCount

        remote.emitUpdates(items(0..<100))
        // Let the first burst's save start, then deliver more while it runs.
        for _ in 0..<200 where local.runningSaves == 0 {
            try? await Task.sleep(for: .milliseconds(1))
        }
        #expect(local.runningSaves == 1)
        remote.emitUpdates(items(100..<200))

        let saved = await waitUntilSaved(local) { local.stored.count == 200 }
        #expect(saved)
        #expect(Set(local.stored.map(\.id)) == Set(items(0..<200).map(\.id)))
        #expect(local.saveCount - savesBeforeBursts <= 3)
        #expect(local.mostSavesRunningAtOnce == 1)
    }

    @Test("A burst of listener deletions is saved in at most two full saves")
    func testDeletionBurstIsSavedOnce() async {
        let (engine, remote, local) = createEngine(collection: items(0..<200))
        await engine.startListening()
        _ = await waitUntilSaved(local) { local.stored.count == 200 }
        let savesBeforeBurst = local.saveCount

        remote.emitDeletions(ids: items(0..<150).map(\.id))

        let saved = await waitUntilSaved(local) { local.stored.count == 50 }
        #expect(saved)
        #expect(engine.currentCollection.count == 50)
        #expect(local.saveCount - savesBeforeBurst <= 2)
        #expect(local.mostSavesRunningAtOnce == 1)
    }

    @Test("stopListening empties local persistence even while a save is running")
    func testStopListeningClearsDuringSave() async {
        let (engine, remote, local) = createEngine()
        await engine.startListening()
        _ = await waitUntilSaved(local) { local.saveCount >= 1 }

        remote.emitUpdates(items(0..<100))
        // Stop once every update has been applied and its save is still running.
        for _ in 0..<500 where !(engine.currentCollection.count == 100 && local.runningSaves > 0) {
            try? await Task.sleep(for: .milliseconds(1))
        }
        #expect(engine.currentCollection.count == 100)
        #expect(local.runningSaves == 1)

        engine.stopListening()

        let cleared = await waitUntilSaved(local) { local.stored.isEmpty && local.saveCount >= 3 }
        #expect(cleared)
        #expect(engine.currentCollection.isEmpty)
        #expect(local.mostSavesRunningAtOnce == 1)
    }

    @Test("Bulk load is written to local persistence")
    func testBulkLoadIsSaved() async {
        let (engine, _, local) = createEngine(collection: items(0..<25))

        await engine.startListening()

        let saved = await waitUntilSaved(local) { local.stored.count == 25 }
        #expect(saved)
        #expect(local.saveCount == 1)
    }
}

// MARK: - Test Doubles

/// A remote whose listener can deliver many changes with no pause between them.
@MainActor
final class BurstRemoteCollectionService<T: DataSyncModelProtocol>: RemoteCollectionService {

    private var collection: [T]
    private var updatesContinuation: AsyncThrowingStream<T, Error>.Continuation?
    private var deletionsContinuation: AsyncThrowingStream<String, Error>.Continuation?

    init(collection: [T] = []) {
        self.collection = collection
    }

    func emitUpdates(_ documents: [T]) {
        for document in documents {
            updatesContinuation?.yield(document)
        }
    }

    func emitDeletions(ids: [String]) {
        for id in ids {
            deletionsContinuation?.yield(id)
        }
    }

    func getCollection() async throws -> [T] {
        collection
    }

    func getDocument(id: String) async throws -> T {
        guard let document = collection.first(where: { $0.id == id }) else {
            throw CocoaError(.fileNoSuchFile)
        }
        return document
    }

    func streamDocument(id: String) -> AsyncThrowingStream<T?, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func saveDocument(_ model: T) async throws { }

    func updateDocument(id: String, data: [String: any DMCodableSendable]) async throws { }

    func streamCollection() -> AsyncThrowingStream<[T], Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func streamCollection(query: QueryBuilder) -> AsyncThrowingStream<[T], Error> {
        streamCollection()
    }

    func streamCollectionUpdates() -> (
        updates: AsyncThrowingStream<T, Error>,
        deletions: AsyncThrowingStream<String, Error>
    ) {
        let (updates, updatesContinuation) = AsyncThrowingStream<T, Error>.makeStream()
        let (deletions, deletionsContinuation) = AsyncThrowingStream<String, Error>.makeStream()
        self.updatesContinuation = updatesContinuation
        self.deletionsContinuation = deletionsContinuation
        return (updates, deletions)
    }

    func deleteDocument(id: String) async throws { }

    func getDocuments(query: QueryBuilder) async throws -> [T] {
        collection
    }

    func streamCollectionUpdates(query: QueryBuilder) -> (
        updates: AsyncThrowingStream<T, Error>,
        deletions: AsyncThrowingStream<String, Error>
    ) {
        streamCollectionUpdates()
    }
}

/// A local persistence that records how full-collection saves were made.
/// Each save takes a moment, as a real one does, so saves started close
/// together overlap.
@MainActor
final class RecordingCollectionPersistence<T: DataSyncModelProtocol>: LocalCollectionPersistence {

    private(set) var stored: [T] = []
    private(set) var saveCount: Int = 0
    private(set) var runningSaves: Int = 0
    private(set) var mostSavesRunningAtOnce: Int = 0
    private var pendingWrites: [PendingWrite] = []

    func saveCollection(managerKey: String, _ collection: [T]) async throws {
        saveCount += 1
        runningSaves += 1
        mostSavesRunningAtOnce = max(mostSavesRunningAtOnce, runningSaves)
        try? await Task.sleep(for: .milliseconds(40))
        stored = collection
        runningSaves -= 1
    }

    func getCollection(managerKey: String) throws -> [T] {
        stored
    }

    func saveDocument(managerKey: String, _ document: T) throws {
        if let index = stored.firstIndex(where: { $0.id == document.id }) {
            stored[index] = document
        } else {
            stored.append(document)
        }
    }

    func deleteDocument(managerKey: String, id: String) throws {
        stored.removeAll(where: { $0.id == id })
    }

    func savePendingWrites(managerKey: String, _ writes: [PendingWrite]) throws {
        pendingWrites = writes
    }

    func getPendingWrites(managerKey: String) throws -> [PendingWrite] {
        pendingWrites
    }

    func clearPendingWrites(managerKey: String) throws {
        pendingWrites = []
    }
}
