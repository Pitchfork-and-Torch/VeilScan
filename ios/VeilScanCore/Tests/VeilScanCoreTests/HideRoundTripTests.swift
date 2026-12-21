import XCTest

@testable import VeilScanCore

final class HideRoundTripTests: XCTestCase {
    private let sentence = "the secret message is hello world"
    private let token = "abc123 xyz"

    func testLSBRoundTripThroughTheDecoder() throws {
        let hidden = try HideMessage.embed(
            data: samplePNG(), name: "cover.png", message: token, method: .lsb)
        XCTAssertEqual(hidden.filename, "cover-hidden.png")
        XCTAssertFalse(hidden.sealed)
        let decoded = KeylessDecoder.decode(hidden.bytes)
        XCTAssertTrue(decoded.found)
        XCTAssertEqual(decoded.text, token)
        XCTAssertEqual(decoded.layout, "hide-lsb")
        let hunt = try Hunt.run(data: hidden.bytes, path: hidden.filename)
        XCTAssertTrue(hunt.findings.contains { $0.text == token })
    }

    func testPNGCommentRoundTripThroughTheDecoder() throws {
        let hidden = try HideMessage.embed(
            data: samplePNG(), name: "cover.png", message: sentence, method: .pngMetadata)
        XCTAssertEqual(Container.pngText(hidden.bytes).first?.text, sentence)
        let decoded = KeylessDecoder.decode(hidden.bytes)
        XCTAssertTrue(decoded.found)
        XCTAssertEqual(decoded.text, sentence)
        let hunt = try Hunt.run(data: hidden.bytes, path: hidden.filename)
        XCTAssertTrue(hunt.findings.contains { $0.text == sentence })
        let source = try XCTUnwrap(try? ImageCodec.decode(samplePNG()))
        let output = try XCTUnwrap(try? ImageCodec.decode(hidden.bytes))
        XCTAssertEqual(output.rgb().pixels, source.rgb().pixels)
    }

    func testTrailerRoundTripThroughTheDecoder() throws {
        let carrier = Array("plain carrier file for the trailer test.\n".utf8)
        let hidden = try HideMessage.embed(
            data: carrier, name: "notes.txt", message: token, method: .trailer)
        XCTAssertEqual(hidden.filename, "notes-hidden.txt")
        XCTAssertTrue(hidden.bytes.starts(withBytes: carrier))
        let decoded = KeylessDecoder.decode(hidden.bytes)
        XCTAssertEqual(decoded.text, token)
        XCTAssertEqual(decoded.layout, "hide-trailer")
        let hunt = try Hunt.run(data: hidden.bytes, path: hidden.filename)
        XCTAssertTrue(hunt.findings.contains { $0.text == token })
        var damaged = hidden.bytes
        damaged[damaged.count - 1] ^= 0xFF
        XCTAssertNil(HideMessage.read(data: damaged))
        XCTAssertNotEqual(KeylessDecoder.decode(damaged).text, token)
    }

    func testPassphraseRoundTripStaysUnreadWithoutIt() throws {
        let hidden = try HideMessage.embed(
            data: samplePNG(), name: "cover.png", message: sentence, method: .lsb, passphrase: "correct horse")
        XCTAssertTrue(hidden.sealed)
        let locked = KeylessDecoder.decode(hidden.bytes)
        XCTAssertNotEqual(locked.text, sentence)
        XCTAssertTrue(locked.notes.contains(HideMessage.sealedNote))
        let wrong = KeylessDecoder.decode(hidden.bytes, passphrase: "nope")
        XCTAssertNotEqual(wrong.text, sentence)
        XCTAssertTrue(wrong.notes.contains(HideMessage.rejectedNote))
        let opened = KeylessDecoder.decode(hidden.bytes, passphrase: "correct horse")
        XCTAssertEqual(opened.text, sentence)
        let hunt = try Hunt.run(
            data: hidden.bytes, path: hidden.filename, options: HuntOptions(passphrase: "correct horse"))
        XCTAssertTrue(hunt.findings.contains { $0.text == sentence })
    }

    func testSealedPNGChunkAndTrailer() throws {
        let png = try HideMessage.embed(
            data: samplePNG(), name: "shot.png", message: sentence, method: .pngMetadata, passphrase: "lamp")
        XCTAssertEqual(KeylessDecoder.decode(png.bytes, passphrase: "lamp").text, sentence)
        XCTAssertNotEqual(KeylessDecoder.decode(png.bytes).text, sentence)
        let trailer = try HideMessage.embed(
            data: Array("abcdef".utf8), name: "blob.bin", message: token, method: .trailer, passphrase: "lamp")
        XCTAssertEqual(KeylessDecoder.decode(trailer.bytes, passphrase: "lamp").text, token)
        XCTAssertNil(HideMessage.read(data: trailer.bytes)?.text)
    }

    func testRejectsAnEmptyMessageAndATinyImage() throws {
        XCTAssertThrowsError(
            try HideMessage.embed(data: samplePNG(), name: "a.png", message: "   ", method: .pngMetadata)
        ) { error in
            XCTAssertEqual(error as? HideError, .emptyMessage)
        }
        XCTAssertThrowsError(
            try HideMessage.embed(data: Array("not an image".utf8), name: "a.txt", message: sentence, method: .lsb)
        ) { error in
            XCTAssertEqual(error as? HideError, .needsImage)
        }
        let tiny = try XCTUnwrap(
            PNGWriter.encode(width: 2, height: 2, channels: 3, pixels: [UInt8](repeating: 9, count: 12)))
        XCTAssertThrowsError(
            try HideMessage.embed(data: tiny, name: "tiny.png", message: sentence, method: .lsb)
        ) { error in
            guard case HideError.imageTooSmall = error else {
                return XCTFail("expected a size error, got \(error)")
            }
        }
    }

    private func samplePNG(width: Int = 64, height: Int = 48) -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: width * height * 3)
        for i in 0..<(width * height) {
            pixels[i * 3] = UInt8((i * 3) & 0xFF)
            pixels[i * 3 + 1] = UInt8((i * 5) & 0xFF)
            pixels[i * 3 + 2] = 180
        }
        return PNGWriter.encode(width: width, height: height, channels: 3, pixels: pixels) ?? []
    }
}
