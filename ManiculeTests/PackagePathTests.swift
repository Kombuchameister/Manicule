import XCTest
@testable import Manicule

/// File names read from a notebook's own files (its manifest, its cards) never reach outside the notebook, however the
/// files were damaged or made.
final class PackagePathTests: XCTestCase {
    func testOnlyPlainFileNamesAreTaken() {
        for name in ["a.pdf", "8F3A2C1E.m4a", ".hidden"] { XCTAssertTrue(NotebookPackage.isPlainFileName(name), name) }
        for name in ["", ".", "..", "../x.pdf", "a/b.pdf", "/etc/hosts", "x\u{0}y"] { XCTAssertFalse(NotebookPackage.isPlainFileName(name), name) }
    }

    func testAnAssetNamedOutsideThePackageResolvesInsideIt() {
        let package = NotebookPackage(root: temporaryRoot(self), id: UUID())
        let assets = package.assetsDirectory.standardizedFileURL.path(percentEncoded: false)
        for name in ["../../../secret.txt", "../manifest.json", "/etc/hosts"] {
            let resolved = package.assetURL(name).standardizedFileURL.path(percentEncoded: false)
            XCTAssertTrue(resolved.hasPrefix(assets), resolved)
        }
        XCTAssertEqual(package.assetURL("a.pdf").lastPathComponent, "a.pdf")
    }

    func testAClippingNamedOutsideItsFolderResolvesInsideIt() {
        let package = temporaryRoot(self).package(UUID())
        let cards = CardFiles.directory(in: package).standardizedFileURL.path(percentEncoded: false)
        XCTAssertTrue(CardFiles.imageURL("../../x.png", in: package).standardizedFileURL.path(percentEncoded: false).hasPrefix(cards))
    }

    func testAManifestNamingFilesOutsideThePackageIsNotBelieved() {
        let recording = JSONValue.object(["id": .string(UUID().uuidString), "file": .string("../../secret.m4a")])
        XCTAssertNil(ManifestCodec.decodeRecording(recording))
        XCTAssertNil(ManifestCodec.decodeBackground(.object(["kind": .string("image"), "file": .string("../x.png")])).assetFile)
        XCTAssertNil(ManifestCodec.decodeBackground(.object(["kind": .string("pdf"), "file": .string("../x.pdf"), "index": .number(0)])).assetFile)
        XCTAssertEqual(ManifestCodec.decodeBackground(.object(["kind": .string("pdf"), "file": .string("a.pdf"), "index": .number(0)])).assetFile, "a.pdf")

        let id = UUID()
        var entry = ManifestCodec.decodeRecording(.object(["id": .string(id.uuidString), "file": .string("talk.m4a")]))
        entry?.extra["transcript"] = .string("../../notes.txt")
        XCTAssertNil(entry?.transcriptFile)
    }
}
