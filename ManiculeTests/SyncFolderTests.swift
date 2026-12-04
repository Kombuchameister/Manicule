import XCTest
@testable import Manicule

/// Sync through a folder the user picked in iCloud Drive, for a build without the iCloud capability: the iPad and the
/// Mac each pick the same folder, and notebooks go between them through it.
@MainActor
final class SyncFolderTests: XCTestCase {
    private let paper = PageDefaults(template: .grid, paperColor: .white, pageSize: .letter)

    private func makeDefaults() -> UserDefaults {
        let suite = "manicule-tests-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return UserDefaults(suiteName: suite)!
    }

    private func makeNotebook(_ title: String, on root: StorageRoot) async throws -> UUID {
        let manifest = NotebookManifest(title: title, defaults: paper, pages: [paper.newPage()])
        try await NotebookPackage(root: root, id: manifest.id).create(manifest)
        return manifest.id
    }

    func testTheCopyIsMadeInAFolderOfItsOwnUnlessThePickedFolderIsOne() throws {
        let picked = temporaryRoot(self).url
        XCTAssertEqual(SyncFolder.copy(in: picked).url.lastPathComponent, SyncFolder.copyName)

        // Another device picked the copy's own folder: it is used as it is, not nested again.
        try Data("copy".utf8).write(to: picked.appending(path: "copy-id"))
        XCTAssertEqual(SyncFolder.copy(in: picked).url.standardizedFileURL, picked.standardizedFileURL)
    }

    func testAPickedFolderIsFoundAgainAfterARelaunch() throws {
        let picked = temporaryRoot(self).url, defaults = makeDefaults()
        XCTAssertNil(SyncFolder.open(defaults: defaults))
        try SyncFolder.remember(picked, defaults: defaults)
        let opened = try XCTUnwrap(SyncFolder.open(defaults: defaults))
        XCTAssertEqual(opened.picked.standardizedFileURL.resolvingSymlinksInPath(), picked.standardizedFileURL.resolvingSymlinksInPath())
        SyncFolder.forget(defaults: defaults)
        XCTAssertNil(SyncFolder.open(defaults: defaults))
    }

    func testTwoDevicesSyncANotebookThroughThePickedFolder() async throws {
        let picked = temporaryRoot(self).url
        let ipad = temporaryRoot(self), mac = temporaryRoot(self)
        let id = try await makeNotebook("Lecture 4", on: ipad)

        let sender = SyncCenter(root: ipad, defaults: makeDefaults())
        try await sender.choose(folder: picked)
        XCTAssertEqual(sender.availability, .available)
        XCTAssertNotNil(sender.pickedFolder)
        XCTAssertTrue(sender.isEnabled, "choosing a folder turns sync on")
        XCTAssertNil(sender.question, "choosing the folder is the answer to whether to sync")
        await sender.syncNow()
        XCTAssertNil(sender.lastError)
        XCTAssertNotNil(sender.lastReport, "the first pass ran")

        let receiver = SyncCenter(root: mac, defaults: makeDefaults())
        try await receiver.choose(folder: picked)
        await receiver.syncNow()
        XCTAssertNil(receiver.lastError)
        let title = try await NotebookPackage(root: mac, id: id).readManifest().manifest.title
        XCTAssertEqual(title, "Lecture 4")

        await receiver.forgetFolder()
        XCTAssertNil(receiver.pickedFolder)
        XCTAssertFalse(receiver.canSync, "with the folder forgotten, a test build has nothing to sync with")
    }
}
