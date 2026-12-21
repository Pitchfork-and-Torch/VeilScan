/// VP8 keyframe decoder. Reconstruction, loop filter and fancy chroma upsample follow libwebp.
enum WebPLossy {
    struct Failure: Error {}

    /// Raw VP8 bytes, starting at the frame tag.
    static func decode(_ data: [UInt8]) throws -> (width: Int, height: Int, rgba: [UInt8]) {
        let decoder = Decoder(data)
        try decoder.parseHeaders()
        try decoder.parseFrame()
        return (decoder.width, decoder.height, decoder.emitRGBA())
    }
}

private let kBPS = 32
private let kYOff = kBPS * 1 + 8
private let kUOff = kYOff + kBPS * 16 + kBPS
private let kVOff = kUOff + 16
private let kYUVSize = kBPS * 17 + kBPS * 9

private let kZigzag: [Int] = [0, 1, 4, 8, 5, 2, 3, 6, 9, 12, 13, 10, 7, 11, 14, 15]
private let kBands: [Int] = [0, 1, 2, 3, 6, 4, 5, 6, 6, 6, 6, 6, 6, 6, 6, 7, 0]
private let kCat3: [UInt8] = [173, 148, 140]
private let kCat4: [UInt8] = [176, 155, 140, 135]
private let kCat5: [UInt8] = [180, 157, 141, 134, 130]
private let kCat6: [UInt8] = [254, 254, 243, 230, 196, 177, 153, 140, 133, 130, 129]
private let kScan: [Int] = [
    0 + 0 * kBPS, 4 + 0 * kBPS, 8 + 0 * kBPS, 12 + 0 * kBPS,
    0 + 4 * kBPS, 4 + 4 * kBPS, 8 + 4 * kBPS, 12 + 4 * kBPS,
    0 + 8 * kBPS, 4 + 8 * kBPS, 8 + 8 * kBPS, 12 + 8 * kBPS,
    0 + 12 * kBPS, 4 + 12 * kBPS, 8 + 12 * kBPS, 12 + 12 * kBPS,
]
private let kDcTable: [UInt8] = [
    4, 5, 6, 7, 8, 9, 10, 10, 11, 12, 13, 14, 15, 16, 17,
    17, 18, 19, 20, 20, 21, 21, 22, 22, 23, 23, 24, 25, 25, 26,
    27, 28, 29, 30, 31, 32, 33, 34, 35, 36, 37, 37, 38, 39, 40,
    41, 42, 43, 44, 45, 46, 46, 47, 48, 49, 50, 51, 52, 53, 54,
    55, 56, 57, 58, 59, 60, 61, 62, 63, 64, 65, 66, 67, 68, 69,
    70, 71, 72, 73, 74, 75, 76, 76, 77, 78, 79, 80, 81, 82, 83,
    84, 85, 86, 87, 88, 89, 91, 93, 95, 96, 98, 100, 101, 102, 104,
    106, 108, 110, 112, 114, 116, 118, 122, 124, 126, 128, 130, 132, 134, 136,
    138, 140, 143, 145, 148, 151, 154, 157,
]
private let kAcTable: [UInt16] = [
    4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18,
    19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33,
    34, 35, 36, 37, 38, 39, 40, 41, 42, 43, 44, 45, 46, 47, 48,
    49, 50, 51, 52, 53, 54, 55, 56, 57, 58, 60, 62, 64, 66, 68,
    70, 72, 74, 76, 78, 80, 82, 84, 86, 88, 90, 92, 94, 96, 98,
    100, 102, 104, 106, 108, 110, 112, 114, 116, 119, 122, 125, 128, 131, 134,
    137, 140, 143, 146, 149, 152, 155, 158, 161, 164, 167, 170, 173, 177, 181,
    185, 189, 193, 197, 201, 205, 209, 213, 217, 221, 225, 229, 234, 239, 245,
    249, 254, 259, 264, 269, 274, 279, 284,
]

private enum VP8Tables {
    static let coeffsProba0: [UInt8] = [
        128, 128, 128, 128, 128, 128, 128, 128, 128, 128, 128, 128, 128, 128, 128, 128,
        128, 128, 128, 128, 128, 128, 128, 128, 128, 128, 128, 128, 128, 128, 128, 128,
        128, 253, 136, 254, 255, 228, 219, 128, 128, 128, 128, 128, 189, 129, 242, 255,
        227, 213, 255, 219, 128, 128, 128, 106, 126, 227, 252, 214, 209, 255, 255, 128,
        128, 128, 1, 98, 248, 255, 236, 226, 255, 255, 128, 128, 128, 181, 133, 238,
        254, 221, 234, 255, 154, 128, 128, 128, 78, 134, 202, 247, 198, 180, 255, 219,
        128, 128, 128, 1, 185, 249, 255, 243, 255, 128, 128, 128, 128, 128, 184, 150,
        247, 255, 236, 224, 128, 128, 128, 128, 128, 77, 110, 216, 255, 236, 230, 128,
        128, 128, 128, 128, 1, 101, 251, 255, 241, 255, 128, 128, 128, 128, 128, 170,
        139, 241, 252, 236, 209, 255, 255, 128, 128, 128, 37, 116, 196, 243, 228, 255,
        255, 255, 128, 128, 128, 1, 204, 254, 255, 245, 255, 128, 128, 128, 128, 128,
        207, 160, 250, 255, 238, 128, 128, 128, 128, 128, 128, 102, 103, 231, 255, 211,
        171, 128, 128, 128, 128, 128, 1, 152, 252, 255, 240, 255, 128, 128, 128, 128,
        128, 177, 135, 243, 255, 234, 225, 128, 128, 128, 128, 128, 80, 129, 211, 255,
        194, 224, 128, 128, 128, 128, 128, 1, 1, 255, 128, 128, 128, 128, 128, 128,
        128, 128, 246, 1, 255, 128, 128, 128, 128, 128, 128, 128, 128, 255, 128, 128,
        128, 128, 128, 128, 128, 128, 128, 128, 198, 35, 237, 223, 193, 187, 162, 160,
        145, 155, 62, 131, 45, 198, 221, 172, 176, 220, 157, 252, 221, 1, 68, 47,
        146, 208, 149, 167, 221, 162, 255, 223, 128, 1, 149, 241, 255, 221, 224, 255,
        255, 128, 128, 128, 184, 141, 234, 253, 222, 220, 255, 199, 128, 128, 128, 81,
        99, 181, 242, 176, 190, 249, 202, 255, 255, 128, 1, 129, 232, 253, 214, 197,
        242, 196, 255, 255, 128, 99, 121, 210, 250, 201, 198, 255, 202, 128, 128, 128,
        23, 91, 163, 242, 170, 187, 247, 210, 255, 255, 128, 1, 200, 246, 255, 234,
        255, 128, 128, 128, 128, 128, 109, 178, 241, 255, 231, 245, 255, 255, 128, 128,
        128, 44, 130, 201, 253, 205, 192, 255, 255, 128, 128, 128, 1, 132, 239, 251,
        219, 209, 255, 165, 128, 128, 128, 94, 136, 225, 251, 218, 190, 255, 255, 128,
        128, 128, 22, 100, 174, 245, 186, 161, 255, 199, 128, 128, 128, 1, 182, 249,
        255, 232, 235, 128, 128, 128, 128, 128, 124, 143, 241, 255, 227, 234, 128, 128,
        128, 128, 128, 35, 77, 181, 251, 193, 211, 255, 205, 128, 128, 128, 1, 157,
        247, 255, 236, 231, 255, 255, 128, 128, 128, 121, 141, 235, 255, 225, 227, 255,
        255, 128, 128, 128, 45, 99, 188, 251, 195, 217, 255, 224, 128, 128, 128, 1,
        1, 251, 255, 213, 255, 128, 128, 128, 128, 128, 203, 1, 248, 255, 255, 128,
        128, 128, 128, 128, 128, 137, 1, 177, 255, 224, 255, 128, 128, 128, 128, 128,
        253, 9, 248, 251, 207, 208, 255, 192, 128, 128, 128, 175, 13, 224, 243, 193,
        185, 249, 198, 255, 255, 128, 73, 17, 171, 221, 161, 179, 236, 167, 255, 234,
        128, 1, 95, 247, 253, 212, 183, 255, 255, 128, 128, 128, 239, 90, 244, 250,
        211, 209, 255, 255, 128, 128, 128, 155, 77, 195, 248, 188, 195, 255, 255, 128,
        128, 128, 1, 24, 239, 251, 218, 219, 255, 205, 128, 128, 128, 201, 51, 219,
        255, 196, 186, 128, 128, 128, 128, 128, 69, 46, 190, 239, 201, 218, 255, 228,
        128, 128, 128, 1, 191, 251, 255, 255, 128, 128, 128, 128, 128, 128, 223, 165,
        249, 255, 213, 255, 128, 128, 128, 128, 128, 141, 124, 248, 255, 255, 128, 128,
        128, 128, 128, 128, 1, 16, 248, 255, 255, 128, 128, 128, 128, 128, 128, 190,
        36, 230, 255, 236, 255, 128, 128, 128, 128, 128, 149, 1, 255, 128, 128, 128,
        128, 128, 128, 128, 128, 1, 226, 255, 128, 128, 128, 128, 128, 128, 128, 128,
        247, 192, 255, 128, 128, 128, 128, 128, 128, 128, 128, 240, 128, 255, 128, 128,
        128, 128, 128, 128, 128, 128, 1, 134, 252, 255, 255, 128, 128, 128, 128, 128,
        128, 213, 62, 250, 255, 255, 128, 128, 128, 128, 128, 128, 55, 93, 255, 128,
        128, 128, 128, 128, 128, 128, 128, 128, 128, 128, 128, 128, 128, 128, 128, 128,
        128, 128, 128, 128, 128, 128, 128, 128, 128, 128, 128, 128, 128, 128, 128, 128,
        128, 128, 128, 128, 128, 128, 128, 128, 202, 24, 213, 235, 186, 191, 220, 160,
        240, 175, 255, 126, 38, 182, 232, 169, 184, 228, 174, 255, 187, 128, 61, 46,
        138, 219, 151, 178, 240, 170, 255, 216, 128, 1, 112, 230, 250, 199, 191, 247,
        159, 255, 255, 128, 166, 109, 228, 252, 211, 215, 255, 174, 128, 128, 128, 39,
        77, 162, 232, 172, 180, 245, 178, 255, 255, 128, 1, 52, 220, 246, 198, 199,
        249, 220, 255, 255, 128, 124, 74, 191, 243, 183, 193, 250, 221, 255, 255, 128,
        24, 71, 130, 219, 154, 170, 243, 182, 255, 255, 128, 1, 182, 225, 249, 219,
        240, 255, 224, 128, 128, 128, 149, 150, 226, 252, 216, 205, 255, 171, 128, 128,
        128, 28, 108, 170, 242, 183, 194, 254, 223, 255, 255, 128, 1, 81, 230, 252,
        204, 203, 255, 192, 128, 128, 128, 123, 102, 209, 247, 188, 196, 255, 233, 128,
        128, 128, 20, 95, 153, 243, 164, 173, 255, 203, 128, 128, 128, 1, 222, 248,
        255, 216, 213, 128, 128, 128, 128, 128, 168, 175, 246, 252, 235, 205, 255, 255,
        128, 128, 128, 47, 116, 215, 255, 211, 212, 255, 255, 128, 128, 128, 1, 121,
        236, 253, 212, 214, 255, 255, 128, 128, 128, 141, 84, 213, 252, 201, 202, 255,
        219, 128, 128, 128, 42, 80, 160, 240, 162, 185, 255, 205, 128, 128, 128, 1,
        1, 255, 128, 128, 128, 128, 128, 128, 128, 128, 244, 1, 255, 128, 128, 128,
        128, 128, 128, 128, 128, 238, 1, 255, 128, 128, 128, 128, 128, 128, 128, 128,
    ]

    static let coeffsUpdateProba: [UInt8] = [
        255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
        255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
        255, 176, 246, 255, 255, 255, 255, 255, 255, 255, 255, 255, 223, 241, 252, 255,
        255, 255, 255, 255, 255, 255, 255, 249, 253, 253, 255, 255, 255, 255, 255, 255,
        255, 255, 255, 244, 252, 255, 255, 255, 255, 255, 255, 255, 255, 234, 254, 254,
        255, 255, 255, 255, 255, 255, 255, 255, 253, 255, 255, 255, 255, 255, 255, 255,
        255, 255, 255, 255, 246, 254, 255, 255, 255, 255, 255, 255, 255, 255, 239, 253,
        254, 255, 255, 255, 255, 255, 255, 255, 255, 254, 255, 254, 255, 255, 255, 255,
        255, 255, 255, 255, 255, 248, 254, 255, 255, 255, 255, 255, 255, 255, 255, 251,
        255, 254, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
        255, 255, 255, 255, 255, 255, 253, 254, 255, 255, 255, 255, 255, 255, 255, 255,
        251, 254, 254, 255, 255, 255, 255, 255, 255, 255, 255, 254, 255, 254, 255, 255,
        255, 255, 255, 255, 255, 255, 255, 254, 253, 255, 254, 255, 255, 255, 255, 255,
        255, 250, 255, 254, 255, 254, 255, 255, 255, 255, 255, 255, 254, 255, 255, 255,
        255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
        255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
        255, 255, 255, 255, 255, 255, 255, 255, 217, 255, 255, 255, 255, 255, 255, 255,
        255, 255, 255, 225, 252, 241, 253, 255, 255, 254, 255, 255, 255, 255, 234, 250,
        241, 250, 253, 255, 253, 254, 255, 255, 255, 255, 254, 255, 255, 255, 255, 255,
        255, 255, 255, 255, 223, 254, 254, 255, 255, 255, 255, 255, 255, 255, 255, 238,
        253, 254, 254, 255, 255, 255, 255, 255, 255, 255, 255, 248, 254, 255, 255, 255,
        255, 255, 255, 255, 255, 249, 254, 255, 255, 255, 255, 255, 255, 255, 255, 255,
        255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 253, 255, 255, 255,
        255, 255, 255, 255, 255, 255, 247, 254, 255, 255, 255, 255, 255, 255, 255, 255,
        255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 253, 254, 255,
        255, 255, 255, 255, 255, 255, 255, 252, 255, 255, 255, 255, 255, 255, 255, 255,
        255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 254, 254,
        255, 255, 255, 255, 255, 255, 255, 255, 253, 255, 255, 255, 255, 255, 255, 255,
        255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 254,
        253, 255, 255, 255, 255, 255, 255, 255, 255, 250, 255, 255, 255, 255, 255, 255,
        255, 255, 255, 255, 254, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
        255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
        255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
        186, 251, 250, 255, 255, 255, 255, 255, 255, 255, 255, 234, 251, 244, 254, 255,
        255, 255, 255, 255, 255, 255, 251, 251, 243, 253, 254, 255, 254, 255, 255, 255,
        255, 255, 253, 254, 255, 255, 255, 255, 255, 255, 255, 255, 236, 253, 254, 255,
        255, 255, 255, 255, 255, 255, 255, 251, 253, 253, 254, 254, 255, 255, 255, 255,
        255, 255, 255, 254, 254, 255, 255, 255, 255, 255, 255, 255, 255, 254, 254, 254,
        255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
        255, 255, 255, 255, 254, 255, 255, 255, 255, 255, 255, 255, 255, 255, 254, 254,
        255, 255, 255, 255, 255, 255, 255, 255, 255, 254, 255, 255, 255, 255, 255, 255,
        255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 254,
        255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
        255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
        255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
        255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
        255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
        255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
        255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
        255, 255, 255, 255, 255, 255, 255, 255, 248, 255, 255, 255, 255, 255, 255, 255,
        255, 255, 255, 250, 254, 252, 254, 255, 255, 255, 255, 255, 255, 255, 248, 254,
        249, 253, 255, 255, 255, 255, 255, 255, 255, 255, 253, 253, 255, 255, 255, 255,
        255, 255, 255, 255, 246, 253, 253, 255, 255, 255, 255, 255, 255, 255, 255, 252,
        254, 251, 254, 254, 255, 255, 255, 255, 255, 255, 255, 254, 252, 255, 255, 255,
        255, 255, 255, 255, 255, 248, 254, 253, 255, 255, 255, 255, 255, 255, 255, 255,
        253, 255, 254, 254, 255, 255, 255, 255, 255, 255, 255, 255, 251, 254, 255, 255,
        255, 255, 255, 255, 255, 255, 245, 251, 254, 255, 255, 255, 255, 255, 255, 255,
        255, 253, 253, 254, 255, 255, 255, 255, 255, 255, 255, 255, 255, 251, 253, 255,
        255, 255, 255, 255, 255, 255, 255, 252, 253, 254, 255, 255, 255, 255, 255, 255,
        255, 255, 255, 254, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 252, 255,
        255, 255, 255, 255, 255, 255, 255, 255, 249, 255, 254, 255, 255, 255, 255, 255,
        255, 255, 255, 255, 255, 254, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
        253, 255, 255, 255, 255, 255, 255, 255, 255, 250, 255, 255, 255, 255, 255, 255,
        255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
        255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 254, 255, 255, 255, 255, 255,
        255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
    ]

    static let bModesProba: [UInt8] = [
        231, 120, 48, 89, 115, 113, 120, 152, 112, 152, 179, 64, 126, 170, 118, 46,
        70, 95, 175, 69, 143, 80, 85, 82, 72, 155, 103, 56, 58, 10, 171, 218,
        189, 17, 13, 152, 114, 26, 17, 163, 44, 195, 21, 10, 173, 121, 24, 80,
        195, 26, 62, 44, 64, 85, 144, 71, 10, 38, 171, 213, 144, 34, 26, 170,
        46, 55, 19, 136, 160, 33, 206, 71, 63, 20, 8, 114, 114, 208, 12, 9,
        226, 81, 40, 11, 96, 182, 84, 29, 16, 36, 134, 183, 89, 137, 98, 101,
        106, 165, 148, 72, 187, 100, 130, 157, 111, 32, 75, 80, 66, 102, 167, 99,
        74, 62, 40, 234, 128, 41, 53, 9, 178, 241, 141, 26, 8, 107, 74, 43,
        26, 146, 73, 166, 49, 23, 157, 65, 38, 105, 160, 51, 52, 31, 115, 128,
        104, 79, 12, 27, 217, 255, 87, 17, 7, 87, 68, 71, 44, 114, 51, 15,
        186, 23, 47, 41, 14, 110, 182, 183, 21, 17, 194, 66, 45, 25, 102, 197,
        189, 23, 18, 22, 88, 88, 147, 150, 42, 46, 45, 196, 205, 43, 97, 183,
        117, 85, 38, 35, 179, 61, 39, 53, 200, 87, 26, 21, 43, 232, 171, 56,
        34, 51, 104, 114, 102, 29, 93, 77, 39, 28, 85, 171, 58, 165, 90, 98,
        64, 34, 22, 116, 206, 23, 34, 43, 166, 73, 107, 54, 32, 26, 51, 1,
        81, 43, 31, 68, 25, 106, 22, 64, 171, 36, 225, 114, 34, 19, 21, 102,
        132, 188, 16, 76, 124, 62, 18, 78, 95, 85, 57, 50, 48, 51, 193, 101,
        35, 159, 215, 111, 89, 46, 111, 60, 148, 31, 172, 219, 228, 21, 18, 111,
        112, 113, 77, 85, 179, 255, 38, 120, 114, 40, 42, 1, 196, 245, 209, 10,
        25, 109, 88, 43, 29, 140, 166, 213, 37, 43, 154, 61, 63, 30, 155, 67,
        45, 68, 1, 209, 100, 80, 8, 43, 154, 1, 51, 26, 71, 142, 78, 78,
        16, 255, 128, 34, 197, 171, 41, 40, 5, 102, 211, 183, 4, 1, 221, 51,
        50, 17, 168, 209, 192, 23, 25, 82, 138, 31, 36, 171, 27, 166, 38, 44,
        229, 67, 87, 58, 169, 82, 115, 26, 59, 179, 63, 59, 90, 180, 59, 166,
        93, 73, 154, 40, 40, 21, 116, 143, 209, 34, 39, 175, 47, 15, 16, 183,
        34, 223, 49, 45, 183, 46, 17, 33, 183, 6, 98, 15, 32, 183, 57, 46,
        22, 24, 128, 1, 54, 17, 37, 65, 32, 73, 115, 28, 128, 23, 128, 205,
        40, 3, 9, 115, 51, 192, 18, 6, 223, 87, 37, 9, 115, 59, 77, 64,
        21, 47, 104, 55, 44, 218, 9, 54, 53, 130, 226, 64, 90, 70, 205, 40,
        41, 23, 26, 57, 54, 57, 112, 184, 5, 41, 38, 166, 213, 30, 34, 26,
        133, 152, 116, 10, 32, 134, 39, 19, 53, 221, 26, 114, 32, 73, 255, 31,
        9, 65, 234, 2, 15, 1, 118, 73, 75, 32, 12, 51, 192, 255, 160, 43,
        51, 88, 31, 35, 67, 102, 85, 55, 186, 85, 56, 21, 23, 111, 59, 205,
        45, 37, 192, 55, 38, 70, 124, 73, 102, 1, 34, 98, 125, 98, 42, 88,
        104, 85, 117, 175, 82, 95, 84, 53, 89, 128, 100, 113, 101, 45, 75, 79,
        123, 47, 51, 128, 81, 171, 1, 57, 17, 5, 71, 102, 57, 53, 41, 49,
        38, 33, 13, 121, 57, 73, 26, 1, 85, 41, 10, 67, 138, 77, 110, 90,
        47, 114, 115, 21, 2, 10, 102, 255, 166, 23, 6, 101, 29, 16, 10, 85,
        128, 101, 196, 26, 57, 18, 10, 102, 102, 213, 34, 20, 43, 117, 20, 15,
        36, 163, 128, 68, 1, 26, 102, 61, 71, 37, 34, 53, 31, 243, 192, 69,
        60, 71, 38, 73, 119, 28, 222, 37, 68, 45, 128, 34, 1, 47, 11, 245,
        171, 62, 17, 19, 70, 146, 85, 55, 62, 70, 37, 43, 37, 154, 100, 163,
        85, 160, 1, 63, 9, 92, 136, 28, 64, 32, 201, 85, 75, 15, 9, 9,
        64, 255, 184, 119, 16, 86, 6, 28, 5, 64, 255, 25, 248, 1, 56, 8,
        17, 132, 137, 255, 55, 116, 128, 58, 15, 20, 82, 135, 57, 26, 121, 40,
        164, 50, 31, 137, 154, 133, 25, 35, 218, 51, 103, 44, 131, 131, 123, 31,
        6, 158, 86, 40, 64, 135, 148, 224, 45, 183, 128, 22, 26, 17, 131, 240,
        154, 14, 1, 209, 45, 16, 21, 91, 64, 222, 7, 1, 197, 56, 21, 39,
        155, 60, 138, 23, 102, 213, 83, 12, 13, 54, 192, 255, 68, 47, 28, 85,
        26, 85, 85, 128, 128, 32, 146, 171, 18, 11, 7, 63, 144, 171, 4, 4,
        246, 35, 27, 10, 146, 174, 171, 12, 26, 128, 190, 80, 35, 99, 180, 80,
        126, 54, 45, 85, 126, 47, 87, 176, 51, 41, 20, 32, 101, 75, 128, 139,
        118, 146, 116, 128, 85, 56, 41, 15, 176, 236, 85, 37, 9, 62, 71, 30,
        17, 119, 118, 255, 17, 18, 138, 101, 38, 60, 138, 55, 70, 43, 26, 142,
        146, 36, 19, 30, 171, 255, 97, 27, 20, 138, 45, 61, 62, 219, 1, 81,
        188, 64, 32, 41, 20, 117, 151, 142, 20, 21, 163, 112, 19, 12, 61, 195,
        128, 48, 4, 24,
    ]

}

@inline(__always) private func clip8(_ v: Int) -> UInt8 {
    (v & ~0xFF) == 0 ? UInt8(v) : (v < 0 ? 0 : 255)
}

@inline(__always) private func sclip1(_ v: Int) -> Int { v < -128 ? -128 : (v > 127 ? 127 : v) }
@inline(__always) private func sclip2(_ v: Int) -> Int { v < -16 ? -16 : (v > 15 ? 15 : v) }
@inline(__always) private func abs0(_ v: Int) -> Int { v < 0 ? -v : v }
@inline(__always) private func avg3(_ a: Int, _ b: Int, _ c: Int) -> UInt8 { UInt8((a + 2 * b + c + 2) >> 2) }
@inline(__always) private func avg2(_ a: Int, _ b: Int) -> UInt8 { UInt8((a + b + 1) >> 1) }
@inline(__always) private func ac3mul1(_ a: Int) -> Int {
    let ua = UInt32(truncatingIfNeeded: a)
    let shifted = Int32(bitPattern: ua &* 20091) >> 16
    return Int(Int32(bitPattern: UInt32(bitPattern: shifted) &+ ua))
}

@inline(__always) private func ac3mul2(_ a: Int) -> Int {
    Int(Int32(bitPattern: UInt32(truncatingIfNeeded: a) &* 35468) >> 16)
}

@inline(__always) private func bitsLog2Floor(_ n: UInt32) -> Int {
    var v = n
    var b = 0
    while v > 1 { v >>= 1; b += 1 }
    return b
}

/// Boolean decoder. Bytes are loaded one at a time; the range update matches libwebp.
private struct BoolReader {
    let data: [UInt8]
    var pos = 0
    var value: UInt64 = 0
    var range: UInt32 = 254
    var bits = -8
    var eof = false

    init(_ data: [UInt8]) { self.data = data }

    mutating func load() {
        if pos < data.count {
            bits += 8
            value = (value &<< 8) | UInt64(data[pos])
            pos += 1
        } else if !eof {
            value &<<= 8
            bits += 8
            eof = true
        } else {
            bits = 0
        }
    }

    mutating func start() -> Bool {
        range = 254
        value = 0
        bits = -8
        eof = false
        pos = 0
        load()
        return Int((value >> bits) & 0xFF) <= Int(range)
    }

    mutating func getBit(_ prob: Int) -> Int {
        var r = range
        if bits < 0 { load() }
        let posBits = bits
        let split = (r * UInt32(prob)) >> 8
        let sample = UInt32((value >> posBits) & 0xFF)
        let bit = sample > split ? 1 : 0
        if bit != 0 {
            r -= split
            value &-= UInt64(split + 1) << posBits
        } else {
            r = split + 1
        }
        let shift = 7 ^ bitsLog2Floor(r)
        r <<= shift
        bits -= shift
        range = r &- 1
        return bit
    }

    mutating func getSigned(_ v: Int) -> Int {
        if bits < 0 { load() }
        let posBits = bits
        let split = range >> 1
        let sample = UInt32((value >> posBits) & 0xFF)
        let mask = (Int32(bitPattern: split) &- Int32(bitPattern: sample)) >> 31
        bits -= 1
        range = range &+ UInt32(bitPattern: mask)
        range |= 1
        value &-= UInt64((split &+ 1) & UInt32(bitPattern: mask)) << posBits
        return (v ^ Int(mask)) &- Int(mask)
    }

    mutating func get(_ n: Int) -> Int {
        var v = 0
        var left = n
        while left > 0 {
            left -= 1
            v |= getBit(0x80) << left
        }
        return v
    }

    mutating func getSignedValue(_ n: Int) -> Int {
        let value = get(n)
        return getBit(0x80) != 0 ? -value : value
    }
}

private struct MBInfo {
    var nz: UInt8 = 0
    var nzDC: UInt8 = 0
}

private struct MBData {
    var coeffs = [Int16](repeating: 0, count: 384)
    var isI4x4 = false
    var imodes = [UInt8](repeating: 0, count: 16)
    var uvmode: UInt8 = 0
    var nonZeroY: UInt32 = 0
    var nonZeroUV: UInt32 = 0
    var skip: UInt8 = 0
    var segment: UInt8 = 0
}

private struct FilterInfo {
    var limit: UInt8 = 0
    var ilevel: UInt8 = 0
    var inner: UInt8 = 0
    var hev: UInt8 = 0
}

private struct Quant {
    var y1 = [0, 0]
    var y2 = [0, 0]
    var uv = [0, 0]
}

private final class Decoder {
    let data: [UInt8]
    var width = 0
    var height = 0
    var mbW = 0
    var mbH = 0
    var br = BoolReader([])
    var parts: [BoolReader] = []
    var numPartsMinusOne = 0

    var useSegment = false
    var updateMap = false
    var absoluteDelta = true
    var segQuant = [Int](repeating: 0, count: 4)
    var segFilter = [Int](repeating: 0, count: 4)
    var segProbs = [UInt8](repeating: 255, count: 3)

    var filterSimple = false
    var filterLevel = 0
    var filterSharpness = 0
    var useLFDelta = false
    var refLF = [Int](repeating: 0, count: 4)
    var modeLF = [Int](repeating: 0, count: 4)
    var filterType = 0
    var strengths = Array(repeating: Array(repeating: FilterInfo(), count: 2), count: 4)

    var bands = [UInt8](repeating: 0, count: 4 * 8 * 3 * 11)
    var useSkip = false
    var skipP: UInt8 = 0
    var quant = Array(repeating: Quant(), count: 4)

    var intraT: [UInt8] = []
    var intraL = [UInt8](repeating: 0, count: 4)
    var topY: [[UInt8]] = []
    var topU: [[UInt8]] = []
    var topV: [[UInt8]] = []
    var mbInfo: [MBInfo] = []
    var mbData: [MBData] = []
    var fInfo: [FilterInfo] = []
    var yuv = [UInt8](repeating: 0, count: kYUVSize)
    var yPlane: [UInt8] = []
    var uPlane: [UInt8] = []
    var vPlane: [UInt8] = []
    var yStride = 0
    var uvStride = 0

    init(_ data: [UInt8]) { self.data = data }

    func parseHeaders() throws {
        guard data.count >= 10 else { throw WebPLossy.Failure() }
        let bits = Int(data[0]) | Int(data[1]) << 8 | Int(data[2]) << 16
        let key = (bits & 1) == 0
        let profile = (bits >> 1) & 7
        let show = (bits >> 4) & 1
        let partLen = bits >> 5
        guard key, profile <= 3, show == 1 else { throw WebPLossy.Failure() }
        guard data[3] == 0x9D, data[4] == 0x01, data[5] == 0x2A else { throw WebPLossy.Failure() }
        width = (Int(data[6]) | Int(data[7]) << 8) & 0x3FFF
        height = (Int(data[8]) | Int(data[9]) << 8) & 0x3FFF
        guard width > 0, height > 0 else { throw WebPLossy.Failure() }
        mbW = (width + 15) >> 4
        mbH = (height + 15) >> 4
        guard partLen <= data.count - 10 else { throw WebPLossy.Failure() }
        br = BoolReader(Array(data[10..<(10 + partLen)]))
        guard br.start() else { throw WebPLossy.Failure() }
        _ = br.getBit(0x80) // colorspace
        _ = br.getBit(0x80) // clamp
        try parseSegment()
        try parseFilter()
        try parsePartitions(Array(data[(10 + partLen)...]))
        parseQuant()
        _ = br.getBit(0x80) // refresh entropy, ignored on a key frame path after the check above
        parseProba()
        guard !br.eof else { throw WebPLossy.Failure() }
        allocate()
        precomputeFilter()
    }

    private func parseSegment() throws {
        useSegment = br.getBit(0x80) != 0
        if useSegment {
            updateMap = br.getBit(0x80) != 0
            if br.getBit(0x80) != 0 {
                absoluteDelta = br.getBit(0x80) != 0
                for s in 0..<4 {
                    segQuant[s] = br.getBit(0x80) != 0 ? br.getSignedValue(7) : 0
                }
                for s in 0..<4 {
                    segFilter[s] = br.getBit(0x80) != 0 ? br.getSignedValue(6) : 0
                }
            }
            if updateMap {
                for s in 0..<3 {
                    segProbs[s] = br.getBit(0x80) != 0 ? UInt8(br.get(8)) : 255
                }
            }
        } else {
            updateMap = false
        }
        if br.eof { throw WebPLossy.Failure() }
    }

    private func parseFilter() throws {
        filterSimple = br.getBit(0x80) != 0
        filterLevel = br.get(6)
        filterSharpness = br.get(3)
        useLFDelta = br.getBit(0x80) != 0
        if useLFDelta, br.getBit(0x80) != 0 {
            for i in 0..<4 where br.getBit(0x80) != 0 { refLF[i] = br.getSignedValue(6) }
            for i in 0..<4 where br.getBit(0x80) != 0 { modeLF[i] = br.getSignedValue(6) }
        }
        filterType = filterLevel == 0 ? 0 : (filterSimple ? 1 : 2)
        if br.eof { throw WebPLossy.Failure() }
    }

    private func parsePartitions(_ buf: [UInt8]) throws {
        numPartsMinusOne = (1 << br.get(2)) - 1
        let last = numPartsMinusOne
        guard buf.count >= 3 * last else { throw WebPLossy.Failure() }
        var start = last * 3
        var left = buf.count - start
        parts = []
        for p in 0..<last {
            var size = Int(buf[p * 3]) | Int(buf[p * 3 + 1]) << 8 | Int(buf[p * 3 + 2]) << 16
            if size > left { size = left }
            var reader = BoolReader(Array(buf[start..<(start + size)]))
            guard reader.start() else { throw WebPLossy.Failure() }
            parts.append(reader)
            start += size
            left -= size
        }
        var reader = BoolReader(Array(buf[start...]))
        guard reader.start() else { throw WebPLossy.Failure() }
        parts.append(reader)
    }

    private func clipQ(_ v: Int, _ m: Int) -> Int { v < 0 ? 0 : (v > m ? m : v) }

    private func parseQuant() {
        let base = br.get(7)
        let dqy1dc = br.getBit(0x80) != 0 ? br.getSignedValue(4) : 0
        let dqy2dc = br.getBit(0x80) != 0 ? br.getSignedValue(4) : 0
        let dqy2ac = br.getBit(0x80) != 0 ? br.getSignedValue(4) : 0
        let dquvdc = br.getBit(0x80) != 0 ? br.getSignedValue(4) : 0
        let dquvac = br.getBit(0x80) != 0 ? br.getSignedValue(4) : 0
        for i in 0..<4 {
            var q: Int
            if useSegment {
                q = segQuant[i]
                if !absoluteDelta { q += base }
            } else if i > 0 {
                quant[i] = quant[0]
                continue
            } else {
                q = base
            }
            var m = Quant()
            m.y1[0] = Int(kDcTable[clipQ(q + dqy1dc, 127)])
            m.y1[1] = Int(kAcTable[clipQ(q, 127)])
            m.y2[0] = Int(kDcTable[clipQ(q + dqy2dc, 127)]) * 2
            m.y2[1] = (Int(kAcTable[clipQ(q + dqy2ac, 127)]) * 101581) >> 16
            if m.y2[1] < 8 { m.y2[1] = 8 }
            m.uv[0] = Int(kDcTable[clipQ(q + dquvdc, 117)])
            m.uv[1] = Int(kAcTable[clipQ(q + dquvac, 127)])
            quant[i] = m
        }
    }

    private func parseProba() {
        for t in 0..<4 {
            for b in 0..<8 {
                for c in 0..<3 {
                    for p in 0..<11 {
                        let idx = ((t * 8 + b) * 3 + c) * 11 + p
                        if br.getBit(Int(VP8Tables.coeffsUpdateProba[idx])) != 0 {
                            bands[idx] = UInt8(br.get(8))
                        } else {
                            bands[idx] = VP8Tables.coeffsProba0[idx]
                        }
                    }
                }
            }
        }
        useSkip = br.getBit(0x80) != 0
        if useSkip { skipP = UInt8(br.get(8)) }
    }

    private func proba(_ type: Int, _ band: Int, _ ctx: Int) -> Int {
        ((type * 8 + band) * 3 + ctx) * 11
    }

    private func allocate() {
        intraT = [UInt8](repeating: 0, count: 4 * mbW)
        topY = Array(repeating: [UInt8](repeating: 0, count: 16), count: mbW)
        topU = Array(repeating: [UInt8](repeating: 0, count: 8), count: mbW)
        topV = Array(repeating: [UInt8](repeating: 0, count: 8), count: mbW)
        mbInfo = Array(repeating: MBInfo(), count: mbW + 1)
        mbData = Array(repeating: MBData(), count: mbW)
        fInfo = Array(repeating: FilterInfo(), count: mbW)
        yStride = mbW * 16
        uvStride = mbW * 8
        yPlane = [UInt8](repeating: 0, count: yStride * mbH * 16)
        uPlane = [UInt8](repeating: 0, count: uvStride * mbH * 8)
        vPlane = [UInt8](repeating: 0, count: uvStride * mbH * 8)
        intraL = [UInt8](repeating: 0, count: 4)
    }

    private func precomputeFilter() {
        guard filterType > 0 else { return }
        for s in 0..<4 {
            var base = filterLevel
            if useSegment {
                base = segFilter[s]
                if !absoluteDelta { base += filterLevel }
            }
            for i4 in 0...1 {
                var info = FilterInfo()
                var level = base
                if useLFDelta {
                    level += refLF[0]
                    if i4 == 1 { level += modeLF[0] }
                }
                if level < 0 { level = 0 }
                if level > 63 { level = 63 }
                if level > 0 {
                    var ilevel = level
                    if filterSharpness > 0 {
                        ilevel >>= filterSharpness > 4 ? 2 : 1
                        if ilevel > 9 - filterSharpness { ilevel = 9 - filterSharpness }
                    }
                    if ilevel < 1 { ilevel = 1 }
                    info.ilevel = UInt8(ilevel)
                    info.limit = UInt8(2 * level + ilevel)
                    info.hev = level >= 40 ? 2 : (level >= 15 ? 1 : 0)
                }
                info.inner = UInt8(i4)
                strengths[s][i4] = info
            }
        }
    }

    func parseFrame() throws {
        for mbY in 0..<mbH {
            mbInfo[0] = MBInfo()
            intraL = [UInt8](repeating: 0, count: 4)
            for mbX in 0..<mbW {
                parseIntraMode(mbX)
            }
            if br.eof { throw WebPLossy.Failure() }
            var token = parts[mbY & numPartsMinusOne]
            for mbX in 0..<mbW {
                try decodeMB(mbX, token: &token)
            }
            parts[mbY & numPartsMinusOne] = token
            reconstructRow(mbY)
            if filterType > 0 { filterRow(mbY) }
        }
    }

    private func parseIntraMode(_ mbX: Int) {
        var block = mbData[mbX]
        if updateMap {
            if br.getBit(Int(segProbs[0])) == 0 {
                block.segment = UInt8(br.getBit(Int(segProbs[1])))
            } else {
                block.segment = UInt8(br.getBit(Int(segProbs[2])) + 2)
            }
        } else {
            block.segment = 0
        }
        if useSkip { block.skip = UInt8(br.getBit(Int(skipP))) }
        block.isI4x4 = br.getBit(145) == 0
        if !block.isI4x4 {
            let ymode: UInt8
            if br.getBit(156) != 0 {
                ymode = br.getBit(128) != 0 ? 1 : 3
            } else {
                ymode = br.getBit(163) != 0 ? 2 : 0
            }
            block.imodes[0] = ymode
            for i in 0..<4 {
                intraT[4 * mbX + i] = ymode
                intraL[i] = ymode
            }
        } else {
            for y in 0..<4 {
                var ymode = Int(intraL[y])
                for x in 0..<4 {
                    let top = Int(intraT[4 * mbX + x])
                    let base = (top * 10 + ymode) * 9
                    ymode = readBMode(base)
                    intraT[4 * mbX + x] = UInt8(ymode)
                    block.imodes[y * 4 + x] = UInt8(ymode)
                }
                intraL[y] = UInt8(ymode)
            }
        }
        if br.getBit(142) == 0 {
            block.uvmode = 0
        } else if br.getBit(114) == 0 {
            block.uvmode = 2
        } else {
            block.uvmode = br.getBit(183) != 0 ? 1 : 3
        }
        mbData[mbX] = block
    }

    private func readBMode(_ base: Int) -> Int {
        let p = VP8Tables.bModesProba
        if br.getBit(Int(p[base])) == 0 { return 0 }
        if br.getBit(Int(p[base + 1])) == 0 { return 1 }
        if br.getBit(Int(p[base + 2])) == 0 { return 2 }
        if br.getBit(Int(p[base + 3])) == 0 {
            if br.getBit(Int(p[base + 4])) == 0 { return 3 }
            return br.getBit(Int(p[base + 5])) == 0 ? 4 : 5
        }
        if br.getBit(Int(p[base + 6])) == 0 { return 6 }
        if br.getBit(Int(p[base + 7])) == 0 { return 7 }
        return br.getBit(Int(p[base + 8])) == 0 ? 8 : 9
    }

    private func decodeMB(_ mbX: Int, token: inout BoolReader) throws {
        var block = mbData[mbX]
        var skip = useSkip && block.skip != 0
        if !skip {
            skip = parseResiduals(mbX, token: &token, block: &block)
        } else {
            mbInfo[mbX + 1].nz = 0
            mbInfo[0].nz = 0
            if !block.isI4x4 {
                mbInfo[mbX + 1].nzDC = 0
                mbInfo[0].nzDC = 0
            }
            block.nonZeroY = 0
            block.nonZeroUV = 0
            for i in 0..<384 { block.coeffs[i] = 0 }
        }
        if filterType > 0 {
            var info = strengths[Int(block.segment)][block.isI4x4 ? 1 : 0]
            if !skip { info.inner = 1 }
            fInfo[mbX] = info
        }
        mbData[mbX] = block
        if token.eof { throw WebPLossy.Failure() }
    }

    private func parseResiduals(_ mbX: Int, token: inout BoolReader, block: inout MBData) -> Bool {
        let q = quant[Int(block.segment)]
        for i in 0..<384 { block.coeffs[i] = 0 }
        var first = 0
        var acType = 3
        if !block.isI4x4 {
            var dc = [Int16](repeating: 0, count: 16)
            let ctx = Int(mbInfo[mbX + 1].nzDC) + Int(mbInfo[0].nzDC)
            let nz = getCoeffs(&token, type: 1, ctx: ctx, dq: q.y2, n: 0, out: &dc, outBase: 0)
            let flag: UInt8 = nz > 0 ? 1 : 0
            mbInfo[mbX + 1].nzDC = flag
            mbInfo[0].nzDC = flag
            if nz > 1 {
                transformWHT(dc, &block.coeffs)
            } else {
                let dc0 = Int16((Int(dc[0]) + 3) >> 3)
                var i = 0
                while i < 16 * 16 {
                    block.coeffs[i] = dc0
                    i += 16
                }
            }
            first = 1
            acType = 0
        }
        var tnz = mbInfo[mbX + 1].nz & 0x0F
        var lnz = mbInfo[0].nz & 0x0F
        var nonZeroY: UInt32 = 0
        var dst = 0
        for _ in 0..<4 {
            var l = Int(lnz & 1)
            var nzCoeffs: UInt32 = 0
            for _ in 0..<4 {
                let ctx = l + Int(tnz & 1)
                let nz = getCoeffs(&token, type: acType, ctx: ctx, dq: q.y1, n: first, out: &block.coeffs, outBase: dst)
                l = nz > first ? 1 : 0
                tnz = (tnz >> 1) | UInt8(l << 7)
                nzCoeffs = nzCode(nzCoeffs, nz, block.coeffs[dst] != 0)
                dst += 16
            }
            tnz >>= 4
            lnz = (lnz >> 1) | UInt8(l << 7)
            nonZeroY = (nonZeroY << 8) | nzCoeffs
        }
        var outT = tnz
        var outL = lnz >> 4
        var nonZeroUV: UInt32 = 0
        var ch = 0
        while ch < 4 {
            var nzCoeffs: UInt32 = 0
            tnz = mbInfo[mbX + 1].nz >> (4 + ch)
            lnz = mbInfo[0].nz >> (4 + ch)
            for _ in 0..<2 {
                var l = Int(lnz & 1)
                for _ in 0..<2 {
                    let ctx = l + Int(tnz & 1)
                    let nz = getCoeffs(&token, type: 2, ctx: ctx, dq: q.uv, n: 0, out: &block.coeffs, outBase: dst)
                    l = nz > 0 ? 1 : 0
                    tnz = (tnz >> 1) | UInt8(l << 3)
                    nzCoeffs = nzCode(nzCoeffs, nz, block.coeffs[dst] != 0)
                    dst += 16
                }
                tnz >>= 2
                lnz = (lnz >> 1) | UInt8(l << 5)
            }
            nonZeroUV |= nzCoeffs << (4 * ch)
            outT |= (tnz << 4) << ch
            outL |= (lnz & 0xF0) << ch
            ch += 2
        }
        mbInfo[mbX + 1].nz = outT
        mbInfo[0].nz = outL
        block.nonZeroY = nonZeroY
        block.nonZeroUV = nonZeroUV
        return nonZeroY == 0 && nonZeroUV == 0
    }

    private func nzCode(_ nzCoeffs: UInt32, _ nz: Int, _ dcNZ: Bool) -> UInt32 {
        var code = nzCoeffs << 2
        if nz > 3 { code |= 3 }
        else if nz > 1 { code |= 2 }
        else if dcNZ { code |= 1 }
        return code
    }

    private func getCoeffs(
        _ br: inout BoolReader, type: Int, ctx: Int, dq: [Int], n start: Int,
        out: inout [Int16], outBase: Int
    ) -> Int {
        var n = start
        var pCtx = ctx
        while n < 16 {
            let band = kBands[n]
            var p = proba(type, band, pCtx)
            if br.getBit(Int(bands[p])) == 0 { return n }
            while br.getBit(Int(bands[p + 1])) == 0 {
                n += 1
                if n == 16 { return 16 }
                p = proba(type, kBands[n], 0)
            }
            let v: Int
            if br.getBit(Int(bands[p + 2])) == 0 {
                v = 1
                pCtx = 1
            } else {
                v = largeValue(&br, p)
                pCtx = 2
            }
            let q = dq[n > 0 ? 1 : 0]
            out[outBase + kZigzag[n]] = Int16(br.getSigned(v) * q)
            n += 1
        }
        return 16
    }

    private func largeValue(_ br: inout BoolReader, _ p: Int) -> Int {
        if br.getBit(Int(bands[p + 3])) == 0 {
            if br.getBit(Int(bands[p + 4])) == 0 { return 2 }
            return 3 + br.getBit(Int(bands[p + 5]))
        }
        if br.getBit(Int(bands[p + 6])) == 0 {
            if br.getBit(Int(bands[p + 7])) == 0 { return 5 + br.getBit(159) }
            var v = 7 + 2 * br.getBit(165)
            v += br.getBit(145)
            return v
        }
        let bit1 = br.getBit(Int(bands[p + 8]))
        let bit0 = br.getBit(Int(bands[p + 9 + bit1]))
        let cat = 2 * bit1 + bit0
        let tab: [UInt8]
        switch cat {
        case 0: tab = kCat3
        case 1: tab = kCat4
        case 2: tab = kCat5
        default: tab = kCat6
        }
        var v = 0
        for prob in tab { v += v + br.getBit(Int(prob)) }
        return v + 3 + (8 << cat)
    }

    private func transformWHT(_ input: [Int16], _ out: inout [Int16]) {
        var tmp = [Int](repeating: 0, count: 16)
        for i in 0..<4 {
            let a0 = Int(input[0 + i]) + Int(input[12 + i])
            let a1 = Int(input[4 + i]) + Int(input[8 + i])
            let a2 = Int(input[4 + i]) - Int(input[8 + i])
            let a3 = Int(input[0 + i]) - Int(input[12 + i])
            tmp[0 + i] = a0 + a1
            tmp[8 + i] = a0 - a1
            tmp[4 + i] = a3 + a2
            tmp[12 + i] = a3 - a2
        }
        var dst = 0
        for i in 0..<4 {
            let dc = tmp[0 + i * 4] + 3
            let a0 = dc + tmp[3 + i * 4]
            let a1 = tmp[1 + i * 4] + tmp[2 + i * 4]
            let a2 = tmp[1 + i * 4] - tmp[2 + i * 4]
            let a3 = dc - tmp[3 + i * 4]
            out[dst] = Int16((a0 + a1) >> 3)
            out[dst + 16] = Int16((a3 + a2) >> 3)
            out[dst + 32] = Int16((a0 - a1) >> 3)
            out[dst + 48] = Int16((a3 - a2) >> 3)
            dst += 64
        }
    }

    private func reconstructRow(_ mbY: Int) {
        for j in 0..<16 { yuv[kYOff + j * kBPS - 1] = 129 }
        for j in 0..<8 {
            yuv[kUOff + j * kBPS - 1] = 129
            yuv[kVOff + j * kBPS - 1] = 129
        }
        if mbY > 0 {
            yuv[kYOff - 1 - kBPS] = 129
            yuv[kUOff - 1 - kBPS] = 129
            yuv[kVOff - 1 - kBPS] = 129
        } else {
            for i in 0..<(16 + 4 + 1) { yuv[kYOff - kBPS - 1 + i] = 127 }
            for i in 0..<9 {
                yuv[kUOff - kBPS - 1 + i] = 127
                yuv[kVOff - kBPS - 1 + i] = 127
            }
        }
        for mbX in 0..<mbW {
            if mbX > 0 {
                for j in -1..<16 {
                    let dst = kYOff + j * kBPS - 4
                    let src = kYOff + j * kBPS + 12
                    for k in 0..<4 { yuv[dst + k] = yuv[src + k] }
                }
                for j in -1..<8 {
                    for k in 0..<4 {
                        yuv[kUOff + j * kBPS - 4 + k] = yuv[kUOff + j * kBPS + 4 + k]
                        yuv[kVOff + j * kBPS - 4 + k] = yuv[kVOff + j * kBPS + 4 + k]
                    }
                }
            }
            let block = mbData[mbX]
            if mbY > 0 {
                for i in 0..<16 { yuv[kYOff - kBPS + i] = topY[mbX][i] }
                for i in 0..<8 {
                    yuv[kUOff - kBPS + i] = topU[mbX][i]
                    yuv[kVOff - kBPS + i] = topV[mbX][i]
                }
            }
            var bits = block.nonZeroY
            if block.isI4x4 {
                if mbY > 0 {
                    if mbX >= mbW - 1 {
                        let v = topY[mbX][15]
                        for i in 0..<4 { yuv[kYOff - kBPS + 16 + i] = v }
                    } else {
                        for i in 0..<4 { yuv[kYOff - kBPS + 16 + i] = topY[mbX + 1][i] }
                    }
                }
                // 4x4 modes that look past the right edge reuse the top-right samples
                // on the last row of each 4x4 band (libwebp top_right[BPS]).
                let tr0 = yuv[kYOff - kBPS + 16]
                let tr1 = yuv[kYOff - kBPS + 17]
                let tr2 = yuv[kYOff - kBPS + 18]
                let tr3 = yuv[kYOff - kBPS + 19]
                for row in 1...3 {
                    let dst = kYOff - kBPS + row * 4 * kBPS + 16
                    yuv[dst] = tr0
                    yuv[dst + 1] = tr1
                    yuv[dst + 2] = tr2
                    yuv[dst + 3] = tr3
                }
                for n in 0..<16 {
                    let dst = kYOff + kScan[n]
                    predict4(Int(block.imodes[n]), dst)
                    doTransform(bits >> 30, block.coeffs, n * 16, dst)
                    bits <<= 2
                }
            } else {
                predict16(checkMode(mbX, mbY, Int(block.imodes[0])), kYOff)
                if bits != 0 {
                    for n in 0..<16 {
                        doTransform(bits >> 30, block.coeffs, n * 16, kYOff + kScan[n])
                        bits <<= 2
                    }
                }
            }
            let uvMode = checkMode(mbX, mbY, Int(block.uvmode))
            predict8(uvMode, kUOff)
            predict8(uvMode, kVOff)
            doUV(block.nonZeroUV, block.coeffs, 16 * 16, kUOff)
            doUV(block.nonZeroUV >> 8, block.coeffs, 20 * 16, kVOff)
            if mbY < mbH - 1 {
                for i in 0..<16 { topY[mbX][i] = yuv[kYOff + 15 * kBPS + i] }
                for i in 0..<8 {
                    topU[mbX][i] = yuv[kUOff + 7 * kBPS + i]
                    topV[mbX][i] = yuv[kVOff + 7 * kBPS + i]
                }
            }
            let yOut = mbY * 16 * yStride + mbX * 16
            let uvOut = mbY * 8 * uvStride + mbX * 8
            for j in 0..<16 {
                for i in 0..<16 { yPlane[yOut + j * yStride + i] = yuv[kYOff + j * kBPS + i] }
            }
            for j in 0..<8 {
                for i in 0..<8 {
                    uPlane[uvOut + j * uvStride + i] = yuv[kUOff + j * kBPS + i]
                    vPlane[uvOut + j * uvStride + i] = yuv[kVOff + j * kBPS + i]
                }
            }
        }
    }

    private func checkMode(_ mbX: Int, _ mbY: Int, _ mode: Int) -> Int {
        guard mode == 0 else { return mode }
        if mbX == 0 { return mbY == 0 ? 6 : 5 }
        return mbY == 0 ? 4 : 0
    }

    private func doTransform(_ code: UInt32, _ coeffs: [Int16], _ base: Int, _ dst: Int) {
        switch code {
        case 3: transformOne(coeffs, base, dst)
        case 2: transformAC3(coeffs, base, dst)
        case 1: transformDC(coeffs, base, dst)
        default: break
        }
    }

    private func doUV(_ bits: UInt32, _ coeffs: [Int16], _ base: Int, _ dst: Int) {
        if bits & 0xFF == 0 { return }
        if bits & 0xAA != 0 {
            transformOne(coeffs, base, dst)
            transformOne(coeffs, base + 16, dst + 4)
            transformOne(coeffs, base + 32, dst + 4 * kBPS)
            transformOne(coeffs, base + 48, dst + 4 * kBPS + 4)
        } else {
            if coeffs[base] != 0 { transformDC(coeffs, base, dst) }
            if coeffs[base + 16] != 0 { transformDC(coeffs, base + 16, dst + 4) }
            if coeffs[base + 32] != 0 { transformDC(coeffs, base + 32, dst + 4 * kBPS) }
            if coeffs[base + 48] != 0 { transformDC(coeffs, base + 48, dst + 4 * kBPS + 4) }
        }
    }

    private func store(_ dst: Int, _ x: Int, _ y: Int, _ v: Int) {
        let i = dst + x + y * kBPS
        yuv[i] = clip8(Int(yuv[i]) + (v >> 3))
    }

    private func transformOne(_ input: [Int16], _ base: Int, _ dst: Int) {
        var c = [Int](repeating: 0, count: 16)
        for i in 0..<4 {
            let a = Int(input[base + i]) + Int(input[base + 8 + i])
            let b = Int(input[base + i]) - Int(input[base + 8 + i])
            let c0 = ac3mul2(Int(input[base + 4 + i])) - ac3mul1(Int(input[base + 12 + i]))
            let d0 = ac3mul1(Int(input[base + 4 + i])) + ac3mul2(Int(input[base + 12 + i]))
            c[i * 4 + 0] = a + d0
            c[i * 4 + 1] = b + c0
            c[i * 4 + 2] = b - c0
            c[i * 4 + 3] = a - d0
        }
        for i in 0..<4 {
            let dc = c[i] + 4
            let a = dc + c[8 + i]
            let b = dc - c[8 + i]
            let c0 = ac3mul2(c[4 + i]) - ac3mul1(c[12 + i])
            let d0 = ac3mul1(c[4 + i]) + ac3mul2(c[12 + i])
            store(dst, 0, i, a + d0)
            store(dst, 1, i, b + c0)
            store(dst, 2, i, b - c0)
            store(dst, 3, i, a - d0)
        }
    }

    private func transformAC3(_ input: [Int16], _ base: Int, _ dst: Int) {
        let a = Int(input[base]) + 4
        let c4 = ac3mul2(Int(input[base + 4]))
        let d4 = ac3mul1(Int(input[base + 4]))
        let c1 = ac3mul2(Int(input[base + 1]))
        let d1 = ac3mul1(Int(input[base + 1]))
        store2(dst, 0, a + d4, d1, c1)
        store2(dst, 1, a + c4, d1, c1)
        store2(dst, 2, a - c4, d1, c1)
        store2(dst, 3, a - d4, d1, c1)
    }

    private func store2(_ dst: Int, _ y: Int, _ dc: Int, _ d: Int, _ c: Int) {
        store(dst, 0, y, dc + d)
        store(dst, 1, y, dc + c)
        store(dst, 2, y, dc - c)
        store(dst, 3, y, dc - d)
    }

    private func transformDC(_ input: [Int16], _ base: Int, _ dst: Int) {
        let dc = Int(input[base]) + 4
        for y in 0..<4 {
            for x in 0..<4 { store(dst, x, y, dc) }
        }
    }

    private func predict16(_ mode: Int, _ dst: Int) {
        switch mode {
        case 1: trueMotion(dst, 16)
        case 2:
            for j in 0..<16 {
                for i in 0..<16 { yuv[dst + j * kBPS + i] = yuv[dst - kBPS + i] }
            }
        case 3:
            for j in 0..<16 {
                let v = yuv[dst + j * kBPS - 1]
                for i in 0..<16 { yuv[dst + j * kBPS + i] = v }
            }
        case 4:
            var dc = 8
            for j in 0..<16 { dc += Int(yuv[dst + j * kBPS - 1]) }
            put(dst, 16, UInt8(dc >> 4))
        case 5:
            var dc = 8
            for i in 0..<16 { dc += Int(yuv[dst - kBPS + i]) }
            put(dst, 16, UInt8(dc >> 4))
        case 6:
            put(dst, 16, 0x80)
        default:
            var dc = 16
            for j in 0..<16 { dc += Int(yuv[dst + j * kBPS - 1]) + Int(yuv[dst - kBPS + j]) }
            put(dst, 16, UInt8(dc >> 5))
        }
    }

    private func predict8(_ mode: Int, _ dst: Int) {
        switch mode {
        case 1: trueMotion(dst, 8)
        case 2:
            for j in 0..<8 {
                for i in 0..<8 { yuv[dst + j * kBPS + i] = yuv[dst - kBPS + i] }
            }
        case 3:
            for j in 0..<8 {
                let v = yuv[dst + j * kBPS - 1]
                for i in 0..<8 { yuv[dst + j * kBPS + i] = v }
            }
        case 4:
            var dc = 4
            for i in 0..<8 { dc += Int(yuv[dst + i * kBPS - 1]) }
            put(dst, 8, UInt8(dc >> 3))
        case 5:
            var dc = 4
            for i in 0..<8 { dc += Int(yuv[dst - kBPS + i]) }
            put(dst, 8, UInt8(dc >> 3))
        case 6:
            put(dst, 8, 0x80)
        default:
            var dc = 8
            for i in 0..<8 { dc += Int(yuv[dst - kBPS + i]) + Int(yuv[dst + i * kBPS - 1]) }
            put(dst, 8, UInt8(dc >> 4))
        }
    }

    private func put(_ dst: Int, _ size: Int, _ v: UInt8) {
        for j in 0..<size {
            for i in 0..<size { yuv[dst + j * kBPS + i] = v }
        }
    }

    private func trueMotion(_ dst: Int, _ size: Int) {
        let tl = Int(yuv[dst - kBPS - 1])
        for y in 0..<size {
            let left = Int(yuv[dst + y * kBPS - 1])
            for x in 0..<size {
                yuv[dst + y * kBPS + x] = clip8(left + Int(yuv[dst - kBPS + x]) - tl)
            }
        }
    }

    private func predict4(_ mode: Int, _ dst: Int) {
        func p(_ x: Int, _ y: Int) -> Int { Int(yuv[dst + x + y * kBPS]) }
        func set(_ x: Int, _ y: Int, _ v: UInt8) { yuv[dst + x + y * kBPS] = v }
        let top = { (x: Int) -> Int in Int(self.yuv[dst - kBPS + x]) }
        let left = { (y: Int) -> Int in Int(self.yuv[dst - 1 + y * kBPS]) }
        switch mode {
        case 1:
            trueMotion(dst, 4)
        case 2:
            let vals = [
                avg3(top(-1), top(0), top(1)),
                avg3(top(0), top(1), top(2)),
                avg3(top(1), top(2), top(3)),
                avg3(top(2), top(3), top(4)),
            ]
            for y in 0..<4 { for x in 0..<4 { set(x, y, vals[x]) } }
        case 3:
            let a = left(-1), b = left(0), c = left(1), d = left(2), e = left(3)
            let r0 = avg3(a, b, c), r1 = avg3(b, c, d), r2 = avg3(c, d, e), r3 = avg3(d, e, e)
            for x in 0..<4 {
                set(x, 0, r0); set(x, 1, r1); set(x, 2, r2); set(x, 3, r3)
            }
        case 4:
            let i = left(0), j = left(1), k = left(2), l = left(3)
            let x = left(-1), a = top(0), b = top(1), c = top(2), d = top(3)
            set(0, 3, avg3(j, k, l))
            set(1, 3, avg3(i, j, k)); set(0, 2, avg3(i, j, k))
            set(2, 3, avg3(x, i, j)); set(1, 2, avg3(x, i, j)); set(0, 1, avg3(x, i, j))
            let m = avg3(a, x, i)
            set(3, 3, m); set(2, 2, m); set(1, 1, m); set(0, 0, m)
            set(3, 2, avg3(b, a, x)); set(2, 1, avg3(b, a, x)); set(1, 0, avg3(b, a, x))
            set(3, 1, avg3(c, b, a)); set(2, 0, avg3(c, b, a))
            set(3, 0, avg3(d, c, b))
            _ = p
        case 5:
            let i = left(0), j = left(1), k = left(2)
            let x = left(-1), a = top(0), b = top(1), c = top(2), d = top(3)
            set(0, 0, avg2(x, a)); set(1, 2, avg2(x, a))
            set(1, 0, avg2(a, b)); set(2, 2, avg2(a, b))
            set(2, 0, avg2(b, c)); set(3, 2, avg2(b, c))
            set(3, 0, avg2(c, d))
            set(0, 3, avg3(k, j, i))
            set(0, 2, avg3(j, i, x))
            set(0, 1, avg3(i, x, a)); set(1, 3, avg3(i, x, a))
            set(1, 1, avg3(x, a, b)); set(2, 3, avg3(x, a, b))
            set(2, 1, avg3(a, b, c)); set(3, 3, avg3(a, b, c))
            set(3, 1, avg3(b, c, d))
        case 6:
            let a = top(0), b = top(1), c = top(2), d = top(3)
            let e = top(4), f = top(5), g = top(6), h = top(7)
            set(0, 0, avg3(a, b, c))
            set(1, 0, avg3(b, c, d)); set(0, 1, avg3(b, c, d))
            set(2, 0, avg3(c, d, e)); set(1, 1, avg3(c, d, e)); set(0, 2, avg3(c, d, e))
            let m = avg3(d, e, f)
            set(3, 0, m); set(2, 1, m); set(1, 2, m); set(0, 3, m)
            set(3, 1, avg3(e, f, g)); set(2, 2, avg3(e, f, g)); set(1, 3, avg3(e, f, g))
            set(3, 2, avg3(f, g, h)); set(2, 3, avg3(f, g, h))
            set(3, 3, avg3(g, h, h))
        case 7:
            let a = top(0), b = top(1), c = top(2), d = top(3)
            let e = top(4), f = top(5), g = top(6), h = top(7)
            set(0, 0, avg2(a, b))
            set(1, 0, avg2(b, c)); set(0, 2, avg2(b, c))
            set(2, 0, avg2(c, d)); set(1, 2, avg2(c, d))
            set(3, 0, avg2(d, e)); set(2, 2, avg2(d, e))
            set(0, 1, avg3(a, b, c))
            set(1, 1, avg3(b, c, d)); set(0, 3, avg3(b, c, d))
            set(2, 1, avg3(c, d, e)); set(1, 3, avg3(c, d, e))
            set(3, 1, avg3(d, e, f)); set(2, 3, avg3(d, e, f))
            set(3, 2, avg3(e, f, g))
            set(3, 3, avg3(f, g, h))
        case 8:
            let i = left(0), j = left(1), k = left(2), l = left(3)
            let x = left(-1), a = top(0), b = top(1), c = top(2)
            set(0, 0, avg2(i, x)); set(2, 1, avg2(i, x))
            set(0, 1, avg2(j, i)); set(2, 2, avg2(j, i))
            set(0, 2, avg2(k, j)); set(2, 3, avg2(k, j))
            set(0, 3, avg2(l, k))
            set(3, 0, avg3(a, b, c))
            set(2, 0, avg3(x, a, b))
            set(1, 0, avg3(i, x, a)); set(3, 1, avg3(i, x, a))
            set(1, 1, avg3(j, i, x)); set(3, 2, avg3(j, i, x))
            set(1, 2, avg3(k, j, i)); set(3, 3, avg3(k, j, i))
            set(1, 3, avg3(l, k, j))
        case 9:
            let i = left(0), j = left(1), k = left(2), l = left(3)
            set(0, 0, avg2(i, j))
            set(2, 0, avg2(j, k)); set(0, 1, avg2(j, k))
            set(2, 1, avg2(k, l)); set(0, 2, avg2(k, l))
            set(1, 0, avg3(i, j, k))
            set(3, 0, avg3(j, k, l)); set(1, 1, avg3(j, k, l))
            set(3, 1, avg3(k, l, l)); set(1, 2, avg3(k, l, l))
            let fill = UInt8(l)
            set(3, 2, fill); set(2, 2, fill); set(0, 3, fill)
            set(1, 3, fill); set(2, 3, fill); set(3, 3, fill)
        default:
            var dc = 4
            for i in 0..<4 { dc += top(i) + left(i) }
            let v = UInt8(dc >> 3)
            for y in 0..<4 { for x in 0..<4 { set(x, y, v) } }
        }
    }

    private func filterRow(_ mbY: Int) {
        for mbX in 0..<mbW {
            let info = fInfo[mbX]
            let limit = Int(info.limit)
            if limit == 0 { continue }
            let yDst = mbY * 16 * yStride + mbX * 16
            if filterType == 1 {
                if mbX > 0 { simpleH(yDst, yStride, limit + 4, 16) }
                if info.inner != 0 {
                    simpleH(yDst + 4, yStride, limit, 16)
                    simpleH(yDst + 8, yStride, limit, 16)
                    simpleH(yDst + 12, yStride, limit, 16)
                }
                if mbY > 0 { simpleV(yDst, yStride, limit + 4, 16) }
                if info.inner != 0 {
                    simpleV(yDst + 4 * yStride, yStride, limit, 16)
                    simpleV(yDst + 8 * yStride, yStride, limit, 16)
                    simpleV(yDst + 12 * yStride, yStride, limit, 16)
                }
            } else {
                let uv = mbY * 8 * uvStride + mbX * 8
                let ilevel = Int(info.ilevel)
                let hev = Int(info.hev)
                if mbX > 0 {
                    complexH(&yPlane, yDst, yStride, 16, limit + 4, ilevel, hev, six: true)
                    complexH(&uPlane, uv, uvStride, 8, limit + 4, ilevel, hev, six: true)
                    complexH(&vPlane, uv, uvStride, 8, limit + 4, ilevel, hev, six: true)
                }
                if info.inner != 0 {
                    for k in 1...3 {
                        complexH(&yPlane, yDst + 4 * k, yStride, 16, limit, ilevel, hev, six: false)
                    }
                    complexH(&uPlane, uv + 4, uvStride, 8, limit, ilevel, hev, six: false)
                    complexH(&vPlane, uv + 4, uvStride, 8, limit, ilevel, hev, six: false)
                }
                if mbY > 0 {
                    complexV(&yPlane, yDst, yStride, 16, limit + 4, ilevel, hev, six: true)
                    complexV(&uPlane, uv, uvStride, 8, limit + 4, ilevel, hev, six: true)
                    complexV(&vPlane, uv, uvStride, 8, limit + 4, ilevel, hev, six: true)
                }
                if info.inner != 0 {
                    for k in 1...3 {
                        complexV(&yPlane, yDst + 4 * k * yStride, yStride, 16, limit, ilevel, hev, six: false)
                    }
                    complexV(&uPlane, uv + 4 * uvStride, uvStride, 8, limit, ilevel, hev, six: false)
                    complexV(&vPlane, uv + 4 * uvStride, uvStride, 8, limit, ilevel, hev, six: false)
                }
            }
        }
    }

    private func simpleH(_ p0: Int, _ stride: Int, _ thresh: Int, _ size: Int) {
        let t = 2 * thresh + 1
        for i in 0..<size {
            let p = p0 + i * stride
            if needsFilter(yPlane, p, 1, t) { filter2(&yPlane, p, 1) }
        }
    }

    private func simpleV(_ p0: Int, _ stride: Int, _ thresh: Int, _ size: Int) {
        let t = 2 * thresh + 1
        for i in 0..<size {
            let p = p0 + i
            if needsFilter(yPlane, p, stride, t) { filter2(&yPlane, p, stride) }
        }
    }

    private func needsFilter(_ plane: [UInt8], _ p: Int, _ step: Int, _ t: Int) -> Bool {
        let p1 = Int(plane[p - 2 * step]), p0 = Int(plane[p - step])
        let q0 = Int(plane[p]), q1 = Int(plane[p + step])
        return 4 * abs0(p0 - q0) + abs0(p1 - q1) <= t
    }

    private func filter2(_ plane: inout [UInt8], _ p: Int, _ step: Int) {
        let p1 = Int(plane[p - 2 * step]), p0 = Int(plane[p - step])
        let q0 = Int(plane[p]), q1 = Int(plane[p + step])
        let a = 3 * (q0 - p0) + sclip1(p1 - q1)
        let a1 = sclip2((a + 4) >> 3)
        let a2 = sclip2((a + 3) >> 3)
        plane[p - step] = clip8(p0 + a2)
        plane[p] = clip8(q0 - a1)
    }

    private func complexH(
        _ plane: inout [UInt8], _ p0: Int, _ stride: Int, _ size: Int,
        _ thresh: Int, _ ithresh: Int, _ hev: Int, six: Bool
    ) {
        let t = 2 * thresh + 1
        for i in 0..<size {
            let p = p0 + i * stride
            if needsFilter2(plane, p, 1, t, ithresh) {
                if hevTest(plane, p, 1, hev) { filter2(&plane, p, 1) }
                else if six { filter6(&plane, p, 1) }
                else { filter4(&plane, p, 1) }
            }
        }
    }

    private func complexV(
        _ plane: inout [UInt8], _ p0: Int, _ stride: Int, _ size: Int,
        _ thresh: Int, _ ithresh: Int, _ hev: Int, six: Bool
    ) {
        let t = 2 * thresh + 1
        for i in 0..<size {
            let p = p0 + i
            if needsFilter2(plane, p, stride, t, ithresh) {
                if hevTest(plane, p, stride, hev) { filter2(&plane, p, stride) }
                else if six { filter6(&plane, p, stride) }
                else { filter4(&plane, p, stride) }
            }
        }
    }

    private func needsFilter2(_ plane: [UInt8], _ p: Int, _ step: Int, _ t: Int, _ it: Int) -> Bool {
        let p3 = Int(plane[p - 4 * step]), p2 = Int(plane[p - 3 * step]), p1 = Int(plane[p - 2 * step])
        let p0 = Int(plane[p - step]), q0 = Int(plane[p])
        let q1 = Int(plane[p + step]), q2 = Int(plane[p + 2 * step]), q3 = Int(plane[p + 3 * step])
        if 4 * abs0(p0 - q0) + abs0(p1 - q1) > t { return false }
        return abs0(p3 - p2) <= it && abs0(p2 - p1) <= it && abs0(p1 - p0) <= it
            && abs0(q3 - q2) <= it && abs0(q2 - q1) <= it && abs0(q1 - q0) <= it
    }

    private func hevTest(_ plane: [UInt8], _ p: Int, _ step: Int, _ thresh: Int) -> Bool {
        abs0(Int(plane[p - 2 * step]) - Int(plane[p - step])) > thresh
            || abs0(Int(plane[p + step]) - Int(plane[p])) > thresh
    }

    private func filter4(_ plane: inout [UInt8], _ p: Int, _ step: Int) {
        let p1 = Int(plane[p - 2 * step]), p0 = Int(plane[p - step])
        let q0 = Int(plane[p]), q1 = Int(plane[p + step])
        let a = 3 * (q0 - p0)
        let a1 = sclip2((a + 4) >> 3)
        let a2 = sclip2((a + 3) >> 3)
        let a3 = (a1 + 1) >> 1
        plane[p - 2 * step] = clip8(p1 + a3)
        plane[p - step] = clip8(p0 + a2)
        plane[p] = clip8(q0 - a1)
        plane[p + step] = clip8(q1 - a3)
    }

    private func filter6(_ plane: inout [UInt8], _ p: Int, _ step: Int) {
        let p2 = Int(plane[p - 3 * step]), p1 = Int(plane[p - 2 * step]), p0 = Int(plane[p - step])
        let q0 = Int(plane[p]), q1 = Int(plane[p + step]), q2 = Int(plane[p + 2 * step])
        let a = sclip1(3 * (q0 - p0) + sclip1(p1 - q1))
        let a1 = (27 * a + 63) >> 7
        let a2 = (18 * a + 63) >> 7
        let a3 = (9 * a + 63) >> 7
        plane[p - 3 * step] = clip8(p2 + a3)
        plane[p - 2 * step] = clip8(p1 + a2)
        plane[p - step] = clip8(p0 + a1)
        plane[p] = clip8(q0 - a1)
        plane[p + step] = clip8(q1 - a2)
        plane[p + 2 * step] = clip8(q2 - a3)
    }

    func emitRGBA() -> [UInt8] {
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        // Fancy upsample over the full frame, matching libwebp EmitFancyRGB.
        upsampleLine(topY: 0, botY: nil, topUV: 0, botUV: 0, topDst: 0, botDst: nil, &rgba)
        var y = 0
        while y + 2 < height {
            let topUV = (y >> 1) * uvStride
            let botUV = topUV + uvStride
            let topRow = y + 1
            upsampleLine(
                topY: topRow * yStride, botY: (topRow + 1) * yStride,
                topUV: topUV, botUV: botUV,
                topDst: topRow * width * 4, botDst: (topRow + 1) * width * 4, &rgba)
            y += 2
        }
        if height > 1 && height & 1 == 0 {
            let last = height - 1
            let uv = (last >> 1) * uvStride
            upsampleLine(
                topY: last * yStride, botY: nil, topUV: uv, botUV: uv,
                topDst: last * width * 4, botDst: nil, &rgba)
        }
        return rgba
    }

    private func upsampleLine(
        topY: Int, botY: Int?, topUV: Int, botUV: Int, topDst: Int, botDst: Int?, _ rgba: inout [UInt8]
    ) {
        let len = width
        let lastPair = (len - 1) >> 1
        var tl = loadUV(topUV, 0)
        var left = loadUV(botUV, 0)
        var uv0 = (3 &* tl &+ left &+ 0x0002_0002) >> 2
        yuvPixel(yPlane[topY], uv0, topDst, &rgba)
        if let botY, let botDst {
            uv0 = (3 &* left &+ tl &+ 0x0002_0002) >> 2
            yuvPixel(yPlane[botY], uv0, botDst, &rgba)
        }
        if lastPair >= 1 {
            for x in 1...lastPair {
                let t = loadUV(topUV, x)
                let uv = loadUV(botUV, x)
                let avg = tl &+ t &+ left &+ uv &+ 0x0008_0008
                let diag12 = (avg &+ 2 &* (t &+ left)) >> 3
                let diag03 = (avg &+ 2 &* (tl &+ uv)) >> 3
                var a = (diag12 &+ tl) >> 1
                var b = (diag03 &+ t) >> 1
                yuvPixel(yPlane[topY + 2 * x - 1], a, topDst + (2 * x - 1) * 4, &rgba)
                yuvPixel(yPlane[topY + 2 * x], b, topDst + (2 * x) * 4, &rgba)
                if let botY, let botDst {
                    a = (diag03 &+ left) >> 1
                    b = (diag12 &+ uv) >> 1
                    yuvPixel(yPlane[botY + 2 * x - 1], a, botDst + (2 * x - 1) * 4, &rgba)
                    yuvPixel(yPlane[botY + 2 * x], b, botDst + (2 * x) * 4, &rgba)
                }
                tl = t
                left = uv
            }
        }
        if len & 1 == 0 {
            uv0 = (3 &* tl &+ left &+ 0x0002_0002) >> 2
            yuvPixel(yPlane[topY + len - 1], uv0, topDst + (len - 1) * 4, &rgba)
            if let botY, let botDst {
                uv0 = (3 &* left &+ tl &+ 0x0002_0002) >> 2
                yuvPixel(yPlane[botY + len - 1], uv0, botDst + (len - 1) * 4, &rgba)
            }
        }
    }

    private func loadUV(_ row: Int, _ x: Int) -> UInt32 {
        UInt32(uPlane[row + x]) | (UInt32(vPlane[row + x]) << 16)
    }

    private func yuvPixel(_ y: UInt8, _ uv: UInt32, _ dst: Int, _ rgba: inout [UInt8]) {
        let yy = Int(y)
        let u = Int(uv & 0xFF)
        let v = Int(uv >> 16)
        rgba[dst] = clipYUV(multHi(yy, 19077) + multHi(v, 26149) - 14234)
        rgba[dst + 1] = clipYUV(multHi(yy, 19077) - multHi(u, 6419) - multHi(v, 13320) + 8708)
        rgba[dst + 2] = clipYUV(multHi(yy, 19077) + multHi(u, 33050) - 17685)
        rgba[dst + 3] = 255
    }

    private func multHi(_ v: Int, _ coeff: Int) -> Int { (v * coeff) >> 8 }

    private func clipYUV(_ v: Int) -> UInt8 {
        let mask = (256 << 6) - 1
        if (v & ~mask) == 0 { return UInt8(v >> 6) }
        return v < 0 ? 0 : 255
    }
}
