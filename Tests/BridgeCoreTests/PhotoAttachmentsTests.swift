import XCTest
@testable import BridgeCore

final class PhotoAttachmentsTests: XCTestCase {
    private let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3])
    private let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 9])

    private func withDirectory(_ body: (URL) throws -> Void) throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: parent) }
        try body(parent.appendingPathComponent("uploads"))
    }

    func testStoresPrivateFilesAndRemovesThem() throws {
        try withDirectory { directory in
            let files = try PhotoAttachments.store([jpeg.base64EncodedString(), png.base64EncodedString()], in: directory)
            XCTAssertEqual(files.map(\.pathExtension), ["jpg", "png"])
            XCTAssertEqual(try Data(contentsOf: files[0]), jpeg)
            let mode = try FileManager.default.attributesOfItem(atPath: files[1].path)[.posixPermissions] as? Int
            XCTAssertEqual(mode, 0o600)
            PhotoAttachments.remove(files)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
        }
    }

    func testRejectsOtherDataWithoutWritingAnything() throws {
        try withDirectory { directory in
            let encoded = [jpeg.base64EncodedString(), Data("GIF89a".utf8).base64EncodedString()]
            XCTAssertThrowsError(try PhotoAttachments.store(encoded, in: directory))
            XCTAssertThrowsError(try PhotoAttachments.store(["not base64!"], in: directory))
            XCTAssertThrowsError(try PhotoAttachments.store(Array(repeating: jpeg.base64EncodedString(), count: 5), in: directory))
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
            XCTAssertEqual(try PhotoAttachments.store([], in: directory), [])
        }
    }
}
