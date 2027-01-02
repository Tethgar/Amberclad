import XCTest
@testable import DownloadsKit

final class DownloadFileSystemTests: XCTestCase {
    func testAppendWrapsRealFilesystemFailure() throws {
        let fileSystem = DefaultDownloadFileSystem()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AmbercladDownloadTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let blockingFile = root.appendingPathComponent("not-a-directory")
        try Data("blocker".utf8).write(to: blockingFile)
        let target = blockingFile.appendingPathComponent("file.part")

        XCTAssertThrowsError(try fileSystem.append(data: Data([1]), to: target)) { error in
            XCTAssertEqual(error as? TransferError, .fileFailure(kind: .permissionDenied))
        }
    }

    func testPosixDiskFullIsClassifiedWithoutNetworkFallback() {
        let error = NSError(domain: NSPOSIXErrorDomain, code: 28)
        XCTAssertEqual(TransferError.fileFailure(for: error), .fileFailure(kind: .diskFull))
    }
}
