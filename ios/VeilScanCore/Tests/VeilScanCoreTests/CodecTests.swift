import XCTest

@testable import VeilScanCore

final class CodecTests: XCTestCase {
    private let plain = Array(String(repeating: "veilscan codec fixture\n", count: 8).utf8)
    private let plainHash = "ffe025eb5804d148dbd0deadde62bca84ad657f13082d4dad9199b8951886626"

    private func fixture(_ name: String) throws -> [UInt8] {
        try Repo.bytes("ios/VeilScanCore/Tests/VeilScanCoreTests/Fixtures/codecs/\(name)")
    }

    func testBzip2RoundTripAndErrors() throws {
        let blob = try fixture("plain.bz2")
        let ok = Bzip2.decode(blob)
        XCTAssertTrue(ok.finished)
        XCTAssertFalse(ok.failed)
        XCTAssertEqual(ok.output, plain)
        XCTAssertEqual(SHA256.hex(ok.output), plainHash)
        XCTAssertEqual(ok.consumed, blob.count)

        let cut = Bzip2.decode(Array(blob.prefix(blob.count / 2)))
        XCTAssertFalse(cut.finished)
        XCTAssertFalse(cut.failed)
        XCTAssertLessThan(cut.output.count, plain.count)

        var bad = blob
        bad[10] ^= 0x01
        XCTAssertTrue(Bzip2.decode(bad).failed)

        let capped = Bzip2.decode(blob, limit: 10)
        XCTAssertEqual(capped.output.count, 10)
        XCTAssertTrue(capped.overLimit)
        XCTAssertFalse(capped.finished)
    }

    func testXZAndAloneRoundTrip() throws {
        for name in ["plain.xz", "plain.lzma"] {
            let blob = try fixture(name)
            let ok = XZ.decode(blob)
            XCTAssertTrue(ok.finished, name)
            XCTAssertEqual(ok.output, plain, name)
            XCTAssertEqual(ok.consumed, blob.count, name)

            let cut = XZ.decode(Array(blob.dropLast(3)))
            XCTAssertFalse(cut.finished, name)
            XCTAssertFalse(cut.failed, name)
        }
        var bad = try fixture("plain.xz")
        bad[bad.count - 6] ^= 0x01
        XCTAssertTrue(XZ.decode(bad).failed)
    }

    func testGzipChecksCRCBeforeISIZE() throws {
        let blob = try fixture("plain.gz")
        let ok = Gzip.decode(blob)
        XCTAssertTrue(ok.finished)
        XCTAssertEqual(ok.output, plain)
        XCTAssertEqual(ok.consumed, blob.count)

        // zlib raises once the four CRC bytes are present, even if ISIZE is missing.
        var bad = blob
        bad[bad.count - 8] ^= 0x01
        XCTAssertTrue(Gzip.decode(Array(bad.dropLast(4))).failed)

        let cut = Gzip.decode(Array(blob.dropLast(2)))
        XCTAssertFalse(cut.finished)
        XCTAssertFalse(cut.failed)
        XCTAssertEqual(cut.output, plain)

        XCTAssertTrue(Gzip.decode([0x1F, 0x00]).failed)
        let capped = Gzip.decode(blob, limit: 8)
        XCTAssertEqual(capped.output.count, 8)
        XCTAssertTrue(capped.overLimit)
    }

    func testZipMembers() throws {
        let blob = try fixture("plain.zip")
        guard let zip = ZipArchive(blob) else { return XCTFail("zip") }
        XCTAssertEqual(zip.entries.map(\.name), ["note.txt", "stored.txt"])
        XCTAssertEqual(try zip.read(zip.entries[0]).get(), plain)
        XCTAssertEqual(try zip.read(zip.entries[1]).get(), Array("stored".utf8))
        XCTAssertNil(ZipArchive(Array(blob.dropLast(8))))
    }

    func testTarMembersAndTruncation() throws {
        let blob = try fixture("plain.tar")
        guard let tar = TarArchive(blob) else { return XCTFail("tar") }
        XCTAssertEqual(tar.entries.count, 1)
        XCTAssertEqual(tar.entries[0].name, "note.txt")
        XCTAssertTrue(tar.entries[0].isFile)
        XCTAssertEqual(tar.entries[0].size, plain.count)
        XCTAssertEqual(tar.read(tar.entries[0]), plain)
        XCTAssertNil(TarArchive([]))
        XCTAssertNotNil(TarArchive([UInt8](repeating: 0, count: 512)))

        // A header whose checksum no longer matches is rejected at open.
        var bad = blob
        bad[0] ^= 0x01
        XCTAssertNil(TarArchive(bad))
    }
}
