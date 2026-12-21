import Foundation
import XCTest

@testable import VeilScanCore

/// Paths into the repository checkout that holds this package.
enum Repo {
    /// Repository root, found by walking up from this source file.
    static let root: URL = {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return url
    }()

    static func url(_ relative: String) -> URL {
        root.appendingPathComponent(relative)
    }

    static func bytes(_ relative: String) throws -> [UInt8] {
        [UInt8](try Data(contentsOf: url(relative)))
    }

    static func json(_ relative: String) throws -> JSONValue {
        try JSONValue.parse(try bytes(relative))
    }
}
