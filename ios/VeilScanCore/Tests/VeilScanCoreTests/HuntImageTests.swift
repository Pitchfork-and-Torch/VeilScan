import Foundation
import XCTest

@testable import VeilScanCore

/// Image hunt readers: EXIF text, PNG structure, frames, and hidden rows.
final class HuntImageTests: XCTestCase {
    func testUserCommentPrefixes() {
        XCTAssertEqual(ExifText.decodeUserComment(Array("ASCII\0\0\0hello".utf8), little: true), "hello")
        let le = Array("UNICODE\0".utf8) + utf16le("hi there")
        XCTAssertEqual(ExifText.decodeUserComment(le, little: true), "hi there")
        let be = Array("UNICODE\0".utf8) + utf16be("hi there")
        XCTAssertEqual(ExifText.decodeUserComment(be, little: false), "hi there")
        XCTAssertTrue(ExifText.looksUTF16(utf16le("plain words")))
        XCTAssertFalse(ExifText.looksUTF16(Array("plain words".utf8)))
    }

    func testReadExifWalksIFDsWithBounds() {
        let tiff = tiffXP("FLAG{walk}")
        let read = ExifText.readExif(tiff)
        XCTAssertTrue(read.texts.contains { $0.name == "XPComment" && $0.text == "FLAG{walk}" })
        XCTAssertEqual(ExifText.readExif([]).texts, [])
        XCTAssertEqual(ExifText.readExif([0x49, 0x49, 0x2A, 0x00, 0xFF, 0xFF, 0xFF, 0xFF]).texts, [])
        // An IFD that points at itself ends.
        let loop: [UInt8] = [0x49, 0x49, 0x2A, 0x00, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x08, 0x00, 0x00, 0x00]
        XCTAssertEqual(ExifText.readExif(loop).texts, [])
    }

    func testExifBlocksFindJPEGAndPNG() {
        let tiff = tiffXP("note")
        let jpeg = jpegWithExif(tiff)
        let blocks = ExifText.exifBlocks(jpeg, kind: "jpeg")
        XCTAssertEqual(blocks.count, 1)
        let read = ExifText.readExif(Array(jpeg[blocks[0].start..<blocks[0].end]))
        XCTAssertTrue(read.texts.contains { $0.name == "XPComment" && $0.text == "note" })

        let png = pngWithExif(tiff)
        let pngBlocks = ExifText.exifBlocks(png, kind: "png")
        XCTAssertEqual(pngBlocks.count, 1)
        let pngRead = ExifText.readExif(Array(png[pngBlocks[0].start..<pngBlocks[0].end]))
        XCTAssertTrue(pngRead.texts.contains { $0.text == "note" })
    }

    func testThumbnailSpan() {
        let thumb = Array("JPEGDATA".utf8)
        let tiff = tiffThumbnail(thumb)
        let read = ExifText.readExif(tiff)
        XCTAssertEqual(read.thumbnail?.length, thumb.count)
        if let span = read.thumbnail {
            XCTAssertEqual(Array(tiff[span.offset..<(span.offset + span.length)]), thumb)
        }
    }

    func testType13ExifPointerIsSkipped() {
        let comment = Array("ASCII\0\0\0type13".utf8)
        let tiff = tiffType13(comment)
        XCTAssertEqual(ExifText.readExif(tiff).texts, [])
    }

    func testReadStructureOnACleanPNG() {
        let data = HuntFixtures.png(width: 64, height: 64)
        guard let st = PNGStructure.readStructure(data) else {
            return XCTFail("structure")
        }
        XCTAssertEqual(st.width, 64)
        XCTAssertEqual(st.height, 64)
        XCTAssertEqual(st.depth, 8)
        XCTAssertEqual(st.color, 2)
        XCTAssertEqual(st.stride, PNGStructure.rowStride(width: 64, depth: 8, color: 2))
        XCTAssertEqual(st.stride, 1 + 64 * 3)
        XCTAssertEqual(st.rawBytes, st.expected)
        XCTAssertTrue(st.streamEnded)
        XCTAssertFalse(st.corrupt)
        XCTAssertFalse(st.rawCapped)
        XCTAssertEqual(st.badCRC, [])
        XCTAssertEqual(st.hiddenRows, 0)
        XCTAssertEqual(st.surplus, [])
        XCTAssertEqual(st.afterZlib, [])
        XCTAssertEqual(st.chunks.first?.name, "IHDR")
        XCTAssertEqual(st.chunks.last?.name, "IEND")
        XCTAssertNil(PNGStructure.readStructure(Array("not a png".utf8)))
    }

    func testHiddenRowsAreCounted() {
        var data = HuntFixtures.png(width: 8, height: 4)
        // Declare two rows while the pixels hold four.
        let ihdr = PNGStructure.ihdrBody(width: 8, height: 2, depth: 8, color: 2)
        data.replaceSubrange(16..<29, with: ihdr)
        let crc = CRC32.checksum(Array("IHDR".utf8) + ihdr)
        data[29] = UInt8(crc >> 24)
        data[30] = UInt8((crc >> 16) & 0xFF)
        data[31] = UInt8((crc >> 8) & 0xFF)
        data[32] = UInt8(crc & 0xFF)
        guard let st = PNGStructure.readStructure(data) else {
            return XCTFail("structure")
        }
        XCTAssertEqual(st.height, 2)
        XCTAssertEqual(st.hiddenRows, 2)
        XCTAssertEqual(st.rowsPresent, 4)
    }

    func testSingleFramePNGHasNoLaterFrames() {
        let data = HuntFixtures.png()
        XCTAssertEqual(HuntFrames.frameCount(data, kind: "png"), 1)
        var state = HuntFrames.FrameRead()
        let later = HuntFrames.iterFrames(data, kind: "png", maxFrames: 16, maxPixels: 64_000_000, state: &state)
        XCTAssertEqual(later.count, 0)
        XCTAssertTrue(HuntFrames.losslessFrames(data, kind: "png"))
        XCTAssertFalse(HuntFrames.losslessFrames(data, kind: "gif"))
    }

    func testJPEGHiddenRowsNeedAFrame() {
        XCTAssertNil(HuntJPEG.hiddenRows(Array("not a jpeg".utf8)))
        XCTAssertNil(HuntJPEG.hiddenRows(HuntFixtures.png()))
    }

    func testPassRegistryHasImagePasses() {
        let jpeg = HuntPasses.passes(for: "jpeg").map(\.name)
        for name in ["exif-text", "jpeg-height", "jsteg", "qr"] {
            XCTAssertTrue(jpeg.contains(name), name)
        }
        let png = HuntPasses.passes(for: "png").map(\.name)
        for name in ["exif-text", "png-structure", "frames", "palette", "zsteg", "qr"] {
            XCTAssertTrue(png.contains(name), name)
        }
        XCTAssertTrue(HuntPasses.passes(for: "bmp").contains { $0.name == "bmp-height" })
        XCTAssertTrue(HuntPasses.passes(for: "gif").contains { $0.name == "frames" })
    }

    func testCleanPNGHuntHasNoImageHit() throws {
        let result = try Hunt.run(data: HuntFixtures.png(width: 32, height: 32), path: nil)
        XCTAssertEqual(result.flags, [])
        XCTAssertFalse(result.findings.contains { $0.method == "png-hidden-rows" || $0.method == "frames" })
    }

    // MARK: - Bytes

    private func utf16le(_ text: String) -> [UInt8] {
        var out: [UInt8] = []
        for u in text.utf16 {
            out.append(UInt8(u & 0xFF))
            out.append(UInt8(u >> 8))
        }
        return out
    }

    private func utf16be(_ text: String) -> [UInt8] {
        var out: [UInt8] = []
        for u in text.utf16 {
            out.append(UInt8(u >> 8))
            out.append(UInt8(u & 0xFF))
        }
        return out
    }

    private func le16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)] }
    private func le32(_ v: Int) -> [UInt8] { le16(v & 0xFFFF) + le16((v >> 16) & 0xFFFF) }

    /// Little-endian TIFF with one XPComment.
    private func tiffXP(_ text: String) -> [UInt8] {
        let raw = utf16le(text) + [0, 0]
        let valueAt = 8 + 2 + 12 + 4
        var out: [UInt8] = [0x49, 0x49, 0x2A, 0x00] + le32(8)
        out += le16(1)
        out += le16(0x9C9C) + le16(1) + le32(raw.count) + le32(valueAt)
        out += le32(0)
        out += raw
        return out
    }

    private func tiffThumbnail(_ thumb: [UInt8]) -> [UInt8] {
        // IFD0 empty, next at 14. IFD1: offset and length, thumbnail after the directory.
        let ifd1 = 14
        let thumbAt = ifd1 + 2 + 24 + 4
        var out: [UInt8] = [0x49, 0x49, 0x2A, 0x00] + le32(8)
        out += le16(0) + le32(ifd1)
        out += le16(2)
        out += le16(0x0201) + le16(4) + le32(1) + le32(thumbAt)
        out += le16(0x0202) + le16(4) + le32(1) + le32(thumb.count)
        out += le32(0)
        out += thumb
        return out
    }

    private func tiffType13(_ comment: [UInt8]) -> [UInt8] {
        let exifAt = 8 + 2 + 12 + 4
        let valueAt = exifAt + 2 + 12 + 4
        var out: [UInt8] = [0x49, 0x49, 0x2A, 0x00] + le32(8)
        out += le16(1)
        out += le16(0x8769) + le16(13) + le32(1) + le32(exifAt)
        out += le32(0)
        out += le16(1)
        out += le16(0x9286) + le16(7) + le32(comment.count) + le32(valueAt)
        out += le32(0)
        out += comment
        return out
    }

    private func jpegWithExif(_ tiff: [UInt8]) -> [UInt8] {
        let payload = Array("Exif\0\0".utf8) + tiff
        let len = payload.count + 2
        // Minimal JPEG markers around the APP1. The reader walks markers only.
        return [0xFF, 0xD8, 0xFF, 0xE1, UInt8(len >> 8), UInt8(len & 0xFF)] + payload + [0xFF, 0xD9]
    }

    private func pngWithExif(_ tiff: [UInt8]) -> [UInt8] {
        var data = HuntFixtures.png()
        let chunk = HuntFixtures.pngChunk("eXIf", tiff)
        // After IHDR: signature 8 + IHDR 25 = 33.
        data.insert(contentsOf: chunk, at: 33)
        return data
    }
}
