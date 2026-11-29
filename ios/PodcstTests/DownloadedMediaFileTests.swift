import Foundation
import XCTest
@testable import Podcst

private let size = 20_480
private let half = size / 2

@MainActor
final class DownloadedMediaFileTests: XCTestCase {
    func testCompletedDownloadPublishesBytesAndDurableManifestTogether() throws {
        let body = Data((0..<size).map { UInt8($0 % 256) })
        let paths = try fixture(body: body)
        let manifest = try DownloadedMediaFile.install(from: paths.temporary, response: response(), in: paths.destination)

        XCTAssertEqual(try Data(contentsOf: paths.destination.appendingPathComponent("media")), body)
        XCTAssertTrue(manifest.isComplete)
        XCTAssertTrue(manifest.durable)
        XCTAssertEqual(manifest.metadata?.totalBytes, Int64(body.count))
        XCTAssertEqual(manifest.metadata?.contentType, "audio/mpeg")
        XCTAssertEqual(manifest.metadata?.validator, "\"version-1\"")
        XCTAssertEqual(manifest.metadata?.capability, .completeFileRequired)
        XCTAssertEqual(DownloadedMediaFile.manifest(in: paths.destination)?.storedBytes, Int64(body.count))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.temporary.path))
        XCTAssertEqual(try siblings(of: paths.destination), ["installed"])
        XCTAssertEqual(try paths.destination.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        #if !targetEnvironment(simulator)
        let attributes = try FileManager.default.attributesOfItem(atPath: paths.destination.appendingPathComponent("media").path)
        XCTAssertEqual(attributes[.protectionKey] as? String, FileProtectionType.completeUntilFirstUserAuthentication.rawValue)
        #endif
    }

    func testCompletedResponseWithoutContentLengthCanBePlayedFromDisk() throws {
        let paths = try fixture()
        let manifest = try DownloadedMediaFile.install(from: paths.temporary, response: response(length: nil), in: paths.destination)

        XCTAssertEqual(manifest.metadata?.totalBytes, Int64(size))
        XCTAssertEqual(DownloadedMediaFile.manifest(in: paths.destination)?.storedBytes, Int64(size))
    }

    func testTruncatedResponseNeverPublishesACompleteFile() throws {
        try assertRejected(response: response(length: size * 2), expected: .invalidResponse)
    }

    func testResumedResponsePublishesTheFullyAssembledFile() throws {
        let paths = try fixture()
        let manifest = try DownloadedMediaFile.install(
            from: paths.temporary,
            response: response(status: 206, length: half, headers: ["Content-Range": "bytes \(half)-\(size - 1)/\(size)"]),
            in: paths.destination
        )

        XCTAssertEqual(manifest.storedBytes, Int64(size))
        XCTAssertEqual(try Data(contentsOf: paths.destination.appendingPathComponent("media")), Data(repeating: 0x5A, count: size))
        XCTAssertEqual(DownloadedMediaFile.manifest(in: paths.destination)?.metadata?.totalBytes, Int64(size))
    }

    func testResumedResponseRejectsASuffixFileWithoutTheEarlierBytes() throws {
        try assertRejected(
            response: response(status: 206, length: size, headers: ["Content-Range": "bytes \(size)-\(size * 2 - 1)/\(size * 2)"]),
            expected: .invalidResponse
        )
    }

    func testResumedResponseRejectsAnIncompleteOrMalformedRange() throws {
        for range in ["bytes 0-\(half - 1)/\(size)", "bytes \(half)-\(size - 1)/*", "bytes -\(half)-\(size - 1)/\(size)", "bytes \(size)-\(size - 1)/\(size)", "bytes \(half)-\(size - 1)/\(size)/", "items \(half)-\(size - 1)/\(size)", "bytes \(half)-\(size - 1)/9223372036854775808"] {
            try assertRejected(
                response: response(status: 206, length: half, headers: ["Content-Range": range]),
                expected: .invalidResponse
            )
        }
        try assertRejected(
            response: response(status: 206, length: half + 1, headers: ["Content-Range": "bytes \(half)-\(size - 1)/\(size)"]),
            expected: .invalidResponse
        )
    }

    func testHTTPFailuresAndEncodedBodiesAreNeverPublished() throws {
        try assertRejected(response: response(status: 403), expected: .unavailable(403))
        try assertRejected(response: response(status: 500), expected: .unavailable(500))
        try assertRejected(response: response(headers: ["Content-Encoding": "gzip"]), expected: .invalidResponse)
    }

    func testInvalidContentLengthAndEmptyBodiesAreRejected() throws {
        for length in ["-1", "+\(size)", "\(size),\(size)", "overflow", "9223372036854775808"] {
            try assertRejected(response: response(headers: ["Content-Length": length]), expected: .invalidResponse)
        }
        let paths = try fixture(body: Data())
        XCTAssertThrowsError(try DownloadedMediaFile.install(from: paths.temporary, response: response(length: 0), in: paths.destination)) {
            XCTAssertEqual($0 as? MediaFailure, .invalidResponse)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.destination.path))
    }

    func testSmallFilesAndTextPagesAreRejectedAsJunk() throws {
        for (count, contentType, accepted) in [
            (10_239, "audio/mpeg", false), (10_240, "audio/mpeg", true), (100_000, "audio/mpeg", true),
            (100_000, "text/html", false), (153_599, "text/plain", false), (153_600, "text/plain", true), (200_000, "text/plain", true),
        ] {
            let paths = try fixture(body: Data(repeating: 0x5A, count: count))
            let response = try response(length: count, contentType: contentType)
            if accepted {
                XCTAssertEqual(try DownloadedMediaFile.install(from: paths.temporary, response: response, in: paths.destination).storedBytes, Int64(count))
            } else {
                XCTAssertThrowsError(try DownloadedMediaFile.install(from: paths.temporary, response: response, in: paths.destination)) {
                    XCTAssertEqual($0 as? MediaFailure, .invalidResponse)
                }
                XCTAssertFalse(FileManager.default.fileExists(atPath: paths.destination.path))
            }
        }
    }

    func testOversizedFilesAreRejectedBeforePublication() throws {
        let paths = try fixture()
        let file = try FileHandle(forWritingTo: paths.temporary)
        try file.truncate(atOffset: UInt64(DownloadedMediaFile.maximumBytes + 1))
        try file.close()

        XCTAssertThrowsError(try DownloadedMediaFile.install(from: paths.temporary, response: response(length: nil), in: paths.destination)) {
            XCTAssertEqual($0 as? MediaFailure, .invalidResponse)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.destination.path))
    }

    func testASecondCompletionCannotReplaceAnExistingCompleteDownload() throws {
        let paths = try fixture()
        _ = try DownloadedMediaFile.install(from: paths.temporary, response: response(), in: paths.destination)
        let replacement = Data(repeating: 0xA5, count: size)
        try replacement.write(to: paths.temporary)

        XCTAssertThrowsError(try DownloadedMediaFile.install(from: paths.temporary, response: response(), in: paths.destination)) {
            XCTAssertEqual($0 as? MediaFailure, .storageUnavailable)
        }
        XCTAssertEqual(try Data(contentsOf: paths.destination.appendingPathComponent("media")), Data(repeating: 0x5A, count: size))
        XCTAssertEqual(try Data(contentsOf: paths.temporary), replacement)
        XCTAssertEqual(DownloadedMediaFile.manifest(in: paths.destination)?.storedBytes, Int64(size))
        XCTAssertEqual(try siblings(of: paths.destination), ["installed", "pending"])
    }

    func testRestorationRejectsFilesWhoseSizeNoLongerMatchesTheManifest() throws {
        for corrupted in [half, size * 2] {
            let paths = try fixture()
            _ = try DownloadedMediaFile.install(from: paths.temporary, response: response(), in: paths.destination)
            try Data(repeating: 0x5A, count: corrupted).write(to: paths.destination.appendingPathComponent("media"))

            XCTAssertNil(DownloadedMediaFile.manifest(in: paths.destination))
        }
    }

    private func assertRejected(response: HTTPURLResponse, expected: MediaFailure, file: StaticString = #filePath, line: UInt = #line) throws {
        let paths = try fixture()
        XCTAssertThrowsError(try DownloadedMediaFile.install(from: paths.temporary, response: response, in: paths.destination), file: file, line: line) {
            XCTAssertEqual($0 as? MediaFailure, expected, file: file, line: line)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.destination.path), file: file, line: line)
        XCTAssertEqual(try Data(contentsOf: paths.temporary), Data(repeating: 0x5A, count: size), file: file, line: line)
        XCTAssertEqual(try siblings(of: paths.destination), ["pending"], file: file, line: line)
    }

    private func fixture(body: Data? = nil) throws -> (temporary: URL, destination: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("download-file-test-\(UUID())", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let temporary = root.appendingPathComponent("pending")
        try (body ?? Data(repeating: 0x5A, count: size)).write(to: temporary)
        return (temporary, root.appendingPathComponent("installed", isDirectory: true))
    }

    private func response(status: Int = 200, length: Int? = size, contentType: String = "audio/mpeg", headers: [String: String] = [:]) throws -> HTTPURLResponse {
        var fields = ["Content-Type": contentType, "ETag": "\"version-1\""]
        if let length { fields["Content-Length"] = String(length) }
        fields.merge(headers) { _, value in value }
        return try XCTUnwrap(HTTPURLResponse(url: URL(string: "https://example.test/episode.mp3?token=private")!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: fields))
    }

    private func siblings(of destination: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(at: destination.deletingLastPathComponent(), includingPropertiesForKeys: nil).map(\.lastPathComponent).sorted()
    }
}
