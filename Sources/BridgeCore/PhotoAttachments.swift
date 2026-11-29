import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Photos sent with a message, written as private files for Autolith to attach.
/// Autolith copies each file into its own store while the message is sent, so the
/// caller removes them afterwards.
public enum PhotoAttachments {
    public static let countLimit = 4
    public static let byteLimit = 6 * 1024 * 1024

    /// Decode base64 JPEG or PNG `encoded` photos and write each to a new 0600 file in the private
    /// `directory`. Nothing is left behind when any photo is rejected.
    public static func store(_ encoded: [Any], in directory: URL) throws -> [URL] {
        guard !encoded.isEmpty else { return [] }
        guard encoded.count <= countLimit else { throw BridgeError.invalid("Attach at most \(countLimit) photos.") }
        let photos = try encoded.map { item -> (data: Data, suffix: String) in
            guard let text = item as? String, let data = Data(base64Encoded: text), !data.isEmpty else {
                throw BridgeError.invalid("A photo could not be read.")
            }
            guard data.count <= byteLimit else { throw BridgeError.invalid("A photo is larger than 6 MB.") }
            guard let suffix = suffix(of: data) else { throw BridgeError.invalid("Photos must be JPEG or PNG.") }
            return (data, suffix)
        }
        try PrivateFile.createDirectory(at: directory)
        var written: [URL] = []
        do {
            for photo in photos {
                let url = directory.appendingPathComponent(UUID().uuidString + "." + photo.suffix)
                try writeFile(photo.data, to: url)
                written.append(url)
            }
        } catch {
            remove(written)
            throw error
        }
        return written
    }

    public static func remove(_ urls: [URL]) {
        for url in urls { unlink(url.path) }
    }

    static func suffix(of data: Data) -> String? {
        if data.starts(with: [0xFF, 0xD8, 0xFF]) { return "jpg" }
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return "png" }
        return nil
    }

    private static func writeFile(_ data: Data, to url: URL) throws {
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw BridgeError.invalid("Could not store the photo.") }
        defer { close(descriptor) }
        try data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            var offset = 0
            while offset < buffer.count {
                let count = write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { unlink(url.path); throw BridgeError.invalid("Could not store the photo.") }
                offset += count
            }
        }
    }
}
