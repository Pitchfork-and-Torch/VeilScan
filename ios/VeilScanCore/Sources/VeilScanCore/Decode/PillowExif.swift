/// One EXIF value, typed the way Pillow hands it to Python.
public enum ExifValue: Equatable, Sendable {
    /// Pillow gives `bytes` (BYTE and UNDEFINED fields).
    case bytes([UInt8])
    /// Pillow gives `str` (ASCII fields, Latin-1 decoded, one trailing NUL removed).
    case string(String)
    case int(Int)
    case double(Double)
    /// A tuple, an `IFDRational`, or an integer too large for `Int`: the text `str(value)` prints.
    case other(String)
}

/// Port of the EXIF mapping Pillow 13 builds for `Image.open(data).getexif()`.
///
/// Covers JPEG APP1, PNG `eXIf` and the text-chunk profiles Pillow reads, the WebP `EXIF`
/// chunk, and the main IFD of a TIFF. Tags come out in the order Python iterates them,
/// which is the slot order of a CPython `set` of the tag numbers.
///
/// Whether Pillow can open the file is modelled closely for JPEG, PNG (including the pixel
/// load Pillow runs before it reads a late `eXIf` chunk) and the WebP container. A TIFF is
/// tested against the common rules of Pillow's tag setup rather than every path through it.
public enum PillowExif {
    public typealias Entry = (tag: Int, value: ExifValue)

    /// What `Image.open(data).getexif()` yields: `exif.items()` and `exif.get_ifd(0x8769).items()`,
    /// each in Pillow's iteration order, every tag, no filtering.
    ///
    /// Nil when Pillow's open or `getexif` would fail, when reading the items would raise,
    /// or when the mapping is empty.
    ///
    /// `exifPointerFirst` selects which Python call sequence the order follows. False is
    /// `exif.items()` then `exif.get_ifd(0x8769)`. True is `exif.get_ifd(0x8769)` before
    /// `exif.items()`: reading the pointer first moves tag 0x8769 ahead of the other tags in
    /// Pillow's bookkeeping, which can change where colliding tags land. The values are the same.
    public static func read(
        _ data: [UInt8], exifPointerFirst: Bool = false
    ) -> (ifd0: [Entry], exifIFD: [Entry])? {
        let meta: Meta?
        if data.starts(withBytes: [0xFF, 0xD8, 0xFF]) {
            meta = readJPEG(data)
        } else if data.starts(withBytes: PNG.signature) {
            meta = readPNG(data)
        } else if isWebP(data) {
            meta = readWebP(data)
        } else if tiffPrefix(data) != nil {
            meta = readTIFF(data)
        } else {
            meta = nil
        }
        guard let meta else { return nil }
        return getexif(meta, exifPointerFirst: exifPointerFirst)
    }

    /// `str(value)` exactly as Python prints it.
    public static func pythonString(_ value: ExifValue) -> String {
        switch value {
        case .bytes(let b): return bytesRepr(b)
        case .string(let s): return s
        case .int(let v): return String(v)
        case .double(let x): return PyFormat.repr(x)
        case .other(let s): return s
        }
    }

    /// `PIL.ExifTags.TAGS` (tag number to name), the same table Pillow ships.
    public static let tagNames: [Int: String] = [
        1: "InteropIndex", 11: "ProcessingSoftware", 254: "NewSubfileType", 255: "SubfileType", 256: "ImageWidth",
        257: "ImageLength", 258: "BitsPerSample", 259: "Compression", 262: "PhotometricInterpretation",
        263: "Thresholding", 264: "CellWidth", 265: "CellLength", 266: "FillOrder", 269: "DocumentName",
        270: "ImageDescription", 271: "Make", 272: "Model", 273: "StripOffsets", 274: "Orientation",
        277: "SamplesPerPixel", 278: "RowsPerStrip", 279: "StripByteCounts", 280: "MinSampleValue",
        281: "MaxSampleValue", 282: "XResolution", 283: "YResolution", 284: "PlanarConfiguration", 285: "PageName",
        288: "FreeOffsets", 289: "FreeByteCounts", 290: "GrayResponseUnit", 291: "GrayResponseCurve",
        292: "T4Options", 293: "T6Options", 296: "ResolutionUnit", 297: "PageNumber", 301: "TransferFunction",
        305: "Software", 306: "DateTime", 315: "Artist", 316: "HostComputer", 317: "Predictor", 318: "WhitePoint",
        319: "PrimaryChromaticities", 320: "ColorMap", 321: "HalftoneHints", 322: "TileWidth", 323: "TileLength",
        324: "TileOffsets", 325: "TileByteCounts", 330: "SubIFDs", 332: "InkSet", 333: "InkNames",
        334: "NumberOfInks", 336: "DotRange", 337: "TargetPrinter", 338: "ExtraSamples", 339: "SampleFormat",
        340: "SMinSampleValue", 341: "SMaxSampleValue", 342: "TransferRange", 343: "ClipPath", 344: "XClipPathUnits",
        345: "YClipPathUnits", 346: "Indexed", 347: "JPEGTables", 351: "OPIProxy", 512: "JPEGProc",
        513: "JpegIFOffset", 514: "JpegIFByteCount", 515: "JpegRestartInterval", 517: "JpegLosslessPredictors",
        518: "JpegPointTransforms", 519: "JpegQTables", 520: "JpegDCTables", 521: "JpegACTables",
        529: "YCbCrCoefficients", 530: "YCbCrSubSampling", 531: "YCbCrPositioning", 532: "ReferenceBlackWhite",
        700: "XMLPacket", 4096: "RelatedImageFileFormat", 4097: "RelatedImageWidth", 4098: "RelatedImageLength",
        18246: "Rating", 18249: "RatingPercent", 32781: "ImageID", 33421: "CFARepeatPatternDim", 33422: "CFAPattern",
        33423: "BatteryLevel", 33432: "Copyright", 33434: "ExposureTime", 33437: "FNumber", 33723: "IPTCNAA",
        34377: "ImageResources", 34665: "ExifOffset", 34675: "InterColorProfile", 34850: "ExposureProgram",
        34852: "SpectralSensitivity", 34853: "GPSInfo", 34855: "ISOSpeedRatings", 34856: "OECF", 34857: "Interlace",
        34858: "TimeZoneOffset", 34859: "SelfTimerMode", 34864: "SensitivityType", 34865: "StandardOutputSensitivity",
        34866: "RecommendedExposureIndex", 34867: "ISOSpeed", 34868: "ISOSpeedLatitudeyyy",
        34869: "ISOSpeedLatitudezzz", 36864: "ExifVersion", 36867: "DateTimeOriginal", 36868: "DateTimeDigitized",
        36880: "OffsetTime", 36881: "OffsetTimeOriginal", 36882: "OffsetTimeDigitized",
        37121: "ComponentsConfiguration", 37122: "CompressedBitsPerPixel", 37377: "ShutterSpeedValue",
        37378: "ApertureValue", 37379: "BrightnessValue", 37380: "ExposureBiasValue", 37381: "MaxApertureValue",
        37382: "SubjectDistance", 37383: "MeteringMode", 37384: "LightSource", 37385: "Flash", 37386: "FocalLength",
        37387: "FlashEnergy", 37388: "SpatialFrequencyResponse", 37389: "Noise", 37393: "ImageNumber",
        37394: "SecurityClassification", 37395: "ImageHistory", 37396: "SubjectLocation", 37397: "ExposureIndex",
        37398: "TIFF/EPStandardID", 37500: "MakerNote", 37510: "UserComment", 37520: "SubsecTime",
        37521: "SubsecTimeOriginal", 37522: "SubsecTimeDigitized", 37888: "AmbientTemperature", 37889: "Humidity",
        37890: "Pressure", 37891: "WaterDepth", 37892: "Acceleration", 37893: "CameraElevationAngle",
        40091: "XPTitle", 40092: "XPComment", 40093: "XPAuthor", 40094: "XPKeywords", 40095: "XPSubject",
        40960: "FlashPixVersion", 40961: "ColorSpace", 40962: "ExifImageWidth", 40963: "ExifImageHeight",
        40964: "RelatedSoundFile", 40965: "ExifInteroperabilityOffset", 41483: "FlashEnergy",
        41484: "SpatialFrequencyResponse", 41486: "FocalPlaneXResolution", 41487: "FocalPlaneYResolution",
        41488: "FocalPlaneResolutionUnit", 41492: "SubjectLocation", 41493: "ExposureIndex", 41495: "SensingMethod",
        41728: "FileSource", 41729: "SceneType", 41730: "CFAPattern", 41985: "CustomRendered", 41986: "ExposureMode",
        41987: "WhiteBalance", 41988: "DigitalZoomRatio", 41989: "FocalLengthIn35mmFilm", 41990: "SceneCaptureType",
        41991: "GainControl", 41992: "Contrast", 41993: "Saturation", 41994: "Sharpness",
        41995: "DeviceSettingDescription", 41996: "SubjectDistanceRange", 42016: "ImageUniqueID",
        42032: "CameraOwnerName", 42033: "BodySerialNumber", 42034: "LensSpecification", 42035: "LensMake",
        42036: "LensModel", 42037: "LensSerialNumber", 42080: "CompositeImage", 42081: "CompositeImageCount",
        42082: "CompositeImageExposureTimes", 42240: "Gamma", 50341: "PrintImageMatching", 50706: "DNGVersion",
        50707: "DNGBackwardVersion", 50708: "UniqueCameraModel", 50709: "LocalizedCameraModel",
        50710: "CFAPlaneColor", 50711: "CFALayout", 50712: "LinearizationTable", 50713: "BlackLevelRepeatDim",
        50714: "BlackLevel", 50715: "BlackLevelDeltaH", 50716: "BlackLevelDeltaV", 50717: "WhiteLevel",
        50718: "DefaultScale", 50719: "DefaultCropOrigin", 50720: "DefaultCropSize", 50721: "ColorMatrix1",
        50722: "ColorMatrix2", 50723: "CameraCalibration1", 50724: "CameraCalibration2", 50725: "ReductionMatrix1",
        50726: "ReductionMatrix2", 50727: "AnalogBalance", 50728: "AsShotNeutral", 50729: "AsShotWhiteXY",
        50730: "BaselineExposure", 50731: "BaselineNoise", 50732: "BaselineSharpness", 50733: "BayerGreenSplit",
        50734: "LinearResponseLimit", 50735: "CameraSerialNumber", 50736: "LensInfo", 50737: "ChromaBlurRadius",
        50738: "AntiAliasStrength", 50739: "ShadowScale", 50740: "DNGPrivateData", 50741: "MakerNoteSafety",
        50778: "CalibrationIlluminant1", 50779: "CalibrationIlluminant2", 50780: "BestQualityScale",
        50781: "RawDataUniqueID", 50827: "OriginalRawFileName", 50828: "OriginalRawFileData", 50829: "ActiveArea",
        50830: "MaskedAreas", 50831: "AsShotICCProfile", 50832: "AsShotPreProfileMatrix", 50833: "CurrentICCProfile",
        50834: "CurrentPreProfileMatrix", 50879: "ColorimetricReference", 50931: "CameraCalibrationSignature",
        50932: "ProfileCalibrationSignature", 50934: "AsShotProfileName", 50935: "NoiseReductionApplied",
        50936: "ProfileName", 50937: "ProfileHueSatMapDims", 50938: "ProfileHueSatMapData1",
        50939: "ProfileHueSatMapData2", 50940: "ProfileToneCurve", 50941: "ProfileEmbedPolicy",
        50942: "ProfileCopyright", 50964: "ForwardMatrix1", 50965: "ForwardMatrix2", 50966: "PreviewApplicationName",
        50967: "PreviewApplicationVersion", 50968: "PreviewSettingsName", 50969: "PreviewSettingsDigest",
        50970: "PreviewColorSpace", 50971: "PreviewDateTime", 50972: "RawImageDigest", 50973: "OriginalRawFileDigest",
        50974: "SubTileBlockSize", 50975: "RowInterleaveFactor", 50981: "ProfileLookTableDims",
        50982: "ProfileLookTableData", 51008: "OpcodeList1", 51009: "OpcodeList2", 51022: "OpcodeList3",
        51041: "NoiseProfile", 51044: "FrameRate",
    ]

    // MARK: - What the container hands to getexif

    private enum ExifSource {
        case bytes([UInt8])
        /// A `str` where Pillow needs `bytes`: loading it raises.
        case text
    }

    private enum XMPSource {
        case none
        case bytes([UInt8])
        /// A non-empty `str`, or any other true value: the bytes pattern cannot search it.
        case unsearchable
    }

    private struct Meta {
        /// `info["exif"]`.
        var exif: ExifSource?
        /// `info["Raw profile type exif"]`.
        var rawProfile: String?
        /// `info["XML:com.adobe.xmp"]`.
        var xmpText: String?
        /// `info["xmp"]`.
        var xmp: XMPSource = .none
        /// The TIFF file itself, when the image is a TIFF.
        var tiff: (little: Bool, big: Bool, offset: Int)?
        var file: [UInt8] = []
        /// JPEG only: the open reads the resolution tags out of the EXIF block.
        var probesResolution = false
    }

    /// 2 * `Image.MAX_IMAGE_PIXELS`: above it `Image.open` raises.
    private static let bombLimit = 2 * 89_478_485

    private static func bomb(_ w: Int, _ h: Int) -> Bool {
        max(1, w).multipliedReportingOverflow(by: max(1, h)).overflow || max(1, w) * max(1, h) > bombLimit
    }

    // MARK: - CPython set order

    /// The slot layout of a CPython `set` holding small non-negative ints, which decides
    /// the order Python iterates EXIF tags in. An int hashes to itself.
    private struct PyIntSet {
        private var table = [Int](repeating: -1, count: 8)
        private var mask = 7
        private var used = 0

        init() {}

        /// `set(d)` for a dict: one resize up front, then the keys in dict order.
        init(dictKeys keys: [Int]) {
            if keys.count * 5 >= mask * 3 { resize(minUsed: keys.count * 2) }
            for k in keys { add(k) }
        }

        var ordered: [Int] { table.filter { $0 >= 0 } }

        private static func insertClean(_ table: inout [Int], _ mask: Int, _ key: Int) {
            var perturb = UInt(key)
            var i = key & mask
            while true {
                if table[i] < 0 {
                    table[i] = key
                    return
                }
                if i + 9 <= mask {
                    for j in 1...9 where table[i + j] < 0 {
                        table[i + j] = key
                        return
                    }
                }
                perturb >>= 5
                i = Int((UInt(i) &* 5 &+ 1 &+ perturb) & UInt(mask))
            }
        }

        private mutating func resize(minUsed: Int) {
            var size = 8
            while size <= minUsed { size <<= 1 }
            if size == 8 && table.count == 8 { return }
            let old = table
            table = [Int](repeating: -1, count: size)
            mask = size - 1
            for k in old where k >= 0 { PyIntSet.insertClean(&table, mask, k) }
        }

        mutating func add(_ key: Int) {
            var perturb = UInt(key)
            var i = key & mask
            while true {
                let probes = i + 9 <= mask ? 9 : 0
                for j in 0...probes {
                    let e = table[i + j]
                    if e == key { return }
                    if e < 0 {
                        table[i + j] = key
                        used += 1
                        if used * 5 >= mask * 3 { resize(minUsed: used > 50000 ? used * 2 : used * 4) }
                        return
                    }
                }
                perturb >>= 5
                i = Int((UInt(i) &* 5 &+ 1 &+ perturb) & UInt(mask))
            }
        }
    }

    // MARK: - TIFF directories

    private struct Directory {
        /// Tags in the order they were stored.
        var order: [Int] = []
        var fields: [Int: (type: Int, data: [UInt8])] = [:]

        mutating func remove(_ tag: Int) {
            guard fields.removeValue(forKey: tag) != nil else { return }
            order.removeAll { $0 == tag }
        }
    }

    private static let unitSize: [Int: Int] = [
        1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 6: 1, 7: 1, 8: 2, 9: 4, 10: 8, 11: 4, 12: 8, 13: 4, 16: 8,
    ]

    private static func uint(_ buf: [UInt8], _ at: Int, _ n: Int, _ little: Bool) -> UInt64 {
        var v: UInt64 = 0
        if little {
            for i in stride(from: n - 1, through: 0, by: -1) { v = v << 8 | UInt64(buf[at + i]) }
        } else {
            for i in 0..<n { v = v << 8 | UInt64(buf[at + i]) }
        }
        return v
    }

    /// `ImageFileDirectory_v2.load`: the first field of each tag wins, a field whose value
    /// cannot be placed is skipped, and a read past the end of the buffer stops the walk
    /// with the fields read so far.
    private static func loadDirectory(_ buf: [UInt8], at offset: Int, little: Bool, big: Bool) -> Directory {
        var dir = Directory()
        let n = buf.count
        let countSize = big ? 8 : 2
        guard offset >= 0, offset <= n, n - offset >= countSize else { return dir }
        let tagCount = uint(buf, offset, countSize, little)
        var pos = offset + countSize
        let entrySize = big ? 20 : 12
        let inline = big ? 8 : 4
        var total = 0
        var seen: UInt64 = 0
        while seen < tagCount {
            seen += 1
            guard n - pos >= entrySize else { return dir }
            let tag = Int(uint(buf, pos, 2, little))
            let type = Int(uint(buf, pos + 2, 2, little))
            let count = uint(buf, pos + 4, big ? 8 : 4, little)
            let valueAt = pos + (big ? 12 : 8)
            pos += entrySize
            if dir.fields[tag] != nil { continue }
            guard let unit = unitSize[type] else { continue }
            let (size, overflow) = count.multipliedReportingOverflow(by: UInt64(unit))
            let data: [UInt8]
            if overflow || size > UInt64(inline) {
                let at = uint(buf, valueAt, inline, little)
                if at >= 1 << 63 { continue }
                // The running total is never rolled back, so one oversized field hides
                // every later out-of-line field.
                if overflow || size > UInt64(n) || total + Int(size) > n {
                    total = n + 1
                    continue
                }
                total += Int(size)
                guard at <= UInt64(n), n - Int(at) >= Int(size) else { return dir }
                data = Array(buf[Int(at)..<Int(at) + Int(size)])
            } else {
                data = Array(buf[valueAt..<valueAt + Int(size)])
            }
            if data.isEmpty { continue }
            dir.order.append(tag)
            dir.fields[tag] = (type, data)
        }
        return dir
    }

    // MARK: - Field values

    private enum Element {
        case int(Int)
        case huge(UInt64)
        case double(Double)
        /// An `IFDRational`, held as the float Python prints for it.
        case rational(Double)

        var number: Double {
            switch self {
            case .int(let v): return Double(v)
            case .huge(let v): return Double(v)
            case .double(let x), .rational(let x): return x
            }
        }

        var text: String {
            switch self {
            case .int(let v): return String(v)
            case .huge(let v): return String(v)
            case .double(let x), .rational(let x): return PyFormat.repr(x)
            }
        }
    }

    /// A field as `ImageFileDirectory_v2` returns it, with one-element tuples already unwrapped.
    private enum Field {
        case bytes([UInt8])
        case string(String)
        case single(Element)
        case tuple([Element])

        var exifValue: ExifValue {
            switch self {
            case .bytes(let b): return .bytes(b)
            case .string(let s): return .string(s)
            case .single(.int(let v)): return .int(v)
            case .single(.double(let x)): return .double(x)
            case .single(let e): return .other(e.text)
            case .tuple(let es): return .other("(" + es.map { $0.text }.joined(separator: ", ") + ")")
            }
        }
    }

    /// Main-IFD tags Pillow declares as holding exactly one value. Extra values are dropped.
    private static let singleValueTags: Set<Int> = [
        254, 255, 256, 257, 259, 262, 263, 264, 265, 266, 269, 270, 271, 272, 274, 277, 278, 282, 283, 284, 285, 286,
        287, 288, 289, 290, 292, 293, 296, 305, 306, 315, 316, 317, 322, 323, 332, 333, 334, 337, 347, 512, 513, 514,
        515, 531, 32995, 32997, 32998, 33432, 33723, 34665, 34675, 34853, 36864, 37724, 40960, 40965, 41730, 45056,
        45057, 45058, 45060, 45313, 45569, 45570, 45571, 45572, 45573, 45574, 45575, 45576, 45577, 45578, 45579,
        45580, 45581, 50741, 50780, 50839,
    ]

    private static let exifGroupSingleValueTags: Set<Int> = [36864, 40960, 40965, 41730]

    /// Main-IFD tags whose ASCII value Pillow swaps for a number when it names a known setting.
    private static let enumValues: [Int: [String: Int]] = [
        259: [
            "Uncompressed": 1, "CCITT 1d": 2, "Group 3 Fax": 3, "Group 4 Fax": 4, "LZW": 5, "JPEG": 6,
            "PackBits": 32773,
        ],
        262: [
            "WhiteIsZero": 0, "BlackIsZero": 1, "RGB": 2, "RGB Palette": 3, "Transparency Mask": 4, "CMYK": 5,
            "YCbCr": 6, "CieLAB": 8, "CFA": 32803, "LinearRaw": 32892,
        ],
        284: ["Contiguous": 1, "Separate": 2],
        296: ["none": 1, "inch": 2, "cm": 3],
        317: ["none": 1, "Horizontal Differencing": 2],
        50741: ["Unsafe": 0, "Safe": 1],
    ]

    /// Decode one stored field. `exifGroup` is true inside the Exif IFD, where Pillow uses a
    /// different tag table. Nil is the one case where Pillow raises instead of returning:
    /// PhotometricInterpretation with several values.
    private static func field(tag: Int, type: Int, data: [UInt8], little: Bool, exifGroup: Bool) -> Field? {
        switch type {
        case 1, 7:
            return .bytes(data)
        case 2:
            let text = (data.last == 0 ? Array(data.dropLast()) : data).latin1String()
            if !exifGroup, let v = enumValues[tag]?[text] { return .single(.int(v)) }
            return .string(text)
        default:
            break
        }
        var elements: [Element] = []
        func signed(_ at: Int, _ n: Int) -> Int {
            let v = uint(data, at, n, little)
            let bits = UInt64(n * 8)
            return v >> (bits - 1) == 0 ? Int(v) : Int(v) - (1 << Int(bits))
        }
        func ratio(_ a: Double, _ b: Double) -> Double {
            if b == 0 { return .nan }
            return a == 0 ? 0 : a / b
        }
        switch type {
        case 3:
            for i in 0..<data.count / 2 { elements.append(.int(Int(uint(data, i * 2, 2, little)))) }
        case 4, 13:
            for i in 0..<data.count / 4 { elements.append(.int(Int(uint(data, i * 4, 4, little)))) }
        case 6:
            for b in data { elements.append(.int(Int(Int8(bitPattern: b)))) }
        case 8:
            for i in 0..<data.count / 2 { elements.append(.int(signed(i * 2, 2))) }
        case 9:
            for i in 0..<data.count / 4 { elements.append(.int(signed(i * 4, 4))) }
        case 11:
            for i in 0..<data.count / 4 {
                let bits = UInt32(uint(data, i * 4, 4, little))
                elements.append(.double(Double(Float(bitPattern: bits))))
            }
        case 12:
            for i in 0..<data.count / 8 {
                elements.append(.double(Double(bitPattern: uint(data, i * 8, 8, little))))
            }
        case 16:
            for i in 0..<data.count / 8 {
                let v = uint(data, i * 8, 8, little)
                elements.append(v > UInt64(Int.max) ? .huge(v) : .int(Int(v)))
            }
        case 5:
            for i in 0..<data.count / 8 {
                let a = uint(data, i * 8, 4, little)
                let b = uint(data, i * 8 + 4, 4, little)
                elements.append(.rational(ratio(Double(a), Double(b))))
            }
        case 10:
            for i in 0..<data.count / 8 {
                elements.append(.rational(ratio(Double(signed(i * 8, 4)), Double(signed(i * 8 + 4, 4)))))
            }
        default:
            return .bytes(data)
        }
        if elements.count == 1 { return .single(elements[0]) }
        let single = exifGroup ? exifGroupSingleValueTags.contains(tag) : singleValueTags.contains(tag)
        if single {
            if tag == 262 && !exifGroup { return nil }
            return .single(elements[0])
        }
        return .tuple(elements)
    }

    // MARK: - getexif

    private static let exifPrefix: [UInt8] = [0x45, 0x78, 0x69, 0x66, 0, 0]

    /// The six four-byte headers Pillow accepts as TIFF. True means little-endian.
    private static func tiffPrefix(_ data: [UInt8]) -> Bool? {
        guard data.count >= 4 else { return nil }
        switch (data[0], data[1], data[2], data[3]) {
        case (0x4D, 0x4D, 0x00, 0x2A), (0x4D, 0x4D, 0x2A, 0x00), (0x4D, 0x4D, 0x00, 0x2B): return false
        case (0x49, 0x49, 0x2A, 0x00), (0x49, 0x49, 0x00, 0x2A), (0x49, 0x49, 0x2B, 0x00): return true
        default: return nil
        }
    }

    /// `bytes.fromhex` of a profile's text after its three header lines. Nil when Python raises.
    private static func profileBytes(_ text: String) -> [UInt8]? {
        var lines = 0
        var out: [UInt8] = []
        var high: UInt8?
        for u in text.unicodeScalars {
            if lines < 3 {
                if u == "\n" { lines += 1 }
                continue
            }
            if u == "\n" { continue }
            let v = u.value
            if high == nil && (v == 0x20 || (v >= 0x09 && v <= 0x0D)) { continue }
            let digit: UInt8
            switch v {
            case 0x30...0x39: digit = UInt8(v - 0x30)
            case 0x41...0x46: digit = UInt8(v - 0x41 + 10)
            case 0x61...0x66: digit = UInt8(v - 0x61 + 10)
            default: return nil
            }
            if let h = high {
                out.append(h << 4 | digit)
                high = nil
            } else {
                high = digit
            }
        }
        return high == nil ? out : nil
    }

    /// The digit after the first `tiff:Orientation="` or `tiff:Orientation>`.
    private static func xmpOrientation(_ xmp: [UInt8]) -> Int? {
        let key = Array("tiff:Orientation".utf8)
        var from = 0
        while true {
            let at = xmp.find(key, from: from)
            if at < 0 { return nil }
            var i = at + key.count
            if i < xmp.count && xmp[i] == 0x3E {
                i += 1
            } else if i + 1 < xmp.count && xmp[i] == 0x3D && xmp[i + 1] == 0x22 {
                i += 2
            } else {
                from = at + 1
                continue
            }
            if i < xmp.count && xmp[i] >= 0x30 && xmp[i] <= 0x39 { return Int(xmp[i]) - 0x30 }
            from = at + 1
        }
    }

    private static func getexif(_ meta: Meta, exifPointerFirst: Bool) -> (ifd0: [Entry], exifIFD: [Entry])? {
        var buf: [UInt8] = []
        var little = true
        var big = false
        var info: Directory?

        var blob: [UInt8]?
        switch meta.exif {
        case .bytes(let b)?:
            blob = b
        case .text?:
            return nil
        case nil:
            if let profile = meta.rawProfile {
                guard let b = profileBytes(profile) else { return nil }
                blob = b
            } else if let tiff = meta.tiff {
                buf = meta.file
                little = tiff.little
                big = tiff.big
                info = loadDirectory(buf, at: tiff.offset, little: little, big: big)
            }
        }
        if var b = blob {
            for _ in 0..<2 where b.starts(withBytes: exifPrefix) { b.removeFirst(6) }
            if !b.isEmpty {
                // A header that is short, not TIFF, or BigTIFF makes the load raise.
                guard b.count >= 8, let le = tiffPrefix(b), b[2] != 43 else { return nil }
                buf = b
                little = le
                info = loadDirectory(buf, at: Int(uint(buf, 4, 4, little)), little: little, big: false)
            }
        }

        // Tags already read out of the directory, in the order Python touched them.
        var readOrder: [Int] = []
        var readValues: [Int: ExifValue] = [:]

        func touch(_ tag: Int) -> Bool {
            if readValues[tag] != nil { return true }
            guard let f = info?.fields[tag] else { return true }
            guard let v = field(tag: tag, type: f.type, data: f.data, little: little, exifGroup: false) else {
                return false
            }
            readOrder.append(tag)
            readValues[tag] = v.exifValue
            info?.remove(tag)
            return true
        }

        if info?.fields[274] == nil {
            var found: Int?
            if let text = meta.xmpText, !text.isEmpty {
                found = xmpOrientation(Array(text.utf8))
            } else {
                switch meta.xmp {
                case .none: break
                case .bytes(let b): found = b.isEmpty ? nil : xmpOrientation(b)
                case .unsearchable: return nil
                }
            }
            if let found {
                readOrder.append(274)
                readValues[274] = .int(found)
            }
        }

        if meta.probesResolution, info?.fields[296] != nil || readValues[296] != nil {
            guard touch(296) else { return nil }
            if info?.fields[282] != nil {
                guard touch(282) else { return nil }
                // Pillow indexes the value as a pair. A one-item string or bytes value runs
                // off its end, which fails the open.
                switch readValues[282] {
                case .string(let s)?:
                    let scalars = Array(s.unicodeScalars)
                    if scalars.isEmpty { return nil }
                    if scalars.count == 1, scalars[0].value >= 0x30, scalars[0].value <= 0x39 { return nil }
                case .bytes(let b)? where b.count == 1:
                    return nil
                default:
                    break
                }
            }
        }

        if readOrder.isEmpty && (info?.order.isEmpty ?? true) { return nil }
        if exifPointerFirst { guard touch(0x8769) else { return nil } }

        var keys = PyIntSet(dictKeys: readOrder)
        if let info {
            for k in PyIntSet(dictKeys: info.order).ordered { keys.add(k) }
        }
        var ifd0: [Entry] = []
        for tag in keys.ordered {
            guard touch(tag), let v = readValues[tag] else { return nil }
            ifd0.append((tag, v))
        }

        var exifIFD: [Entry] = []
        if case .int(let offset)? = readValues[0x8769], offset >= 0 {
            let sub = loadDirectory(buf, at: offset, little: little, big: big)
            for tag in PyIntSet(dictKeys: sub.order).ordered {
                guard let f = sub.fields[tag],
                    let v = field(tag: tag, type: f.type, data: f.data, little: little, exifGroup: true)
                else { continue }
                exifIFD.append((tag, v.exifValue))
            }
        }
        return (ifd0, exifIFD)
    }

    // MARK: - JPEG

    /// `JpegImageFile._open`: the marker walk up to the first scan. Nil when the open fails.
    private static func readJPEG(_ data: [UInt8]) -> Meta? {
        let n = data.count
        var pos = 3
        var meta = Meta()
        var exif: [UInt8]?
        var hasDPI = false
        var iccParts: [[UInt8]] = []
        var width = 0
        var height = 0
        var hasMode = false

        /// The segment after a marker: a two-byte length, then the payload.
        func segment() -> [UInt8]? {
            guard n - pos >= 2 else { return nil }
            let length = data.u16be(pos) - 2
            pos += 2
            if length <= 0 { return [] }
            guard n - pos >= length else { return nil }
            defer { pos += length }
            return Array(data[pos..<pos + length])
        }

        var pending = true
        scan: while true {
            // `pending` means the last byte read was 0xFF and a marker code follows.
            if !pending {
                guard pos < n else { break }
                let b = data[pos]
                pos += 1
                if b != 0xFF { continue }
            }
            pending = false
            guard pos < n else { break }
            let code = data[pos]
            pos += 1
            switch code {
            case 0xFF:
                pending = true
            case 0x00, 0xC8, 0xD0...0xD9, 0xF0...0xFD:
                break
            case 0xC4, 0xCC, 0xDA, 0xDC, 0xDD, 0xDF, 0xFE:
                guard segment() != nil else { return nil }
                if code == 0xDA { break scan }
            case 0xDB:
                guard let s = segment() else { return nil }
                var i = 0
                while i < s.count {
                    let length = 1 + (s[i] >> 4 == 0 ? 64 : 128)
                    if s.count - i < length { return nil }
                    i += length
                }
            case 0xC0...0xC3, 0xC5...0xC7, 0xC9...0xCB, 0xCD...0xCF, 0xDE:
                guard let s = segment(), s.count >= 6 else { return nil }
                height = s.u16be(1)
                width = s.u16be(3)
                if s[0] != 8 { return nil }
                if s[5] != 1 && s[5] != 3 && s[5] != 4 { return nil }
                hasMode = true
                if !iccParts.isEmpty {
                    guard let first = iccParts.min(by: { $0.lexicographicallyPrecedes($1) }), first.count >= 14
                    else { return nil }
                    iccParts = []
                }
                if (s.count - 6) % 3 != 0 { return nil }
            case 0xE0...0xEF:
                guard let s = segment() else { return nil }
                if code == 0xE0 && s.starts(withBytes: Array("JFIF".utf8)) {
                    if s.count < 7 { return nil }
                    if s.count >= 12 && (s[7] == 1 || s[7] == 2) { hasDPI = true }
                } else if code == 0xE1 && s.starts(withBytes: exifPrefix) {
                    if exif == nil { exif = s } else { exif?.append(contentsOf: s[6...]) }
                } else if code == 0xE1 && s.starts(withBytes: Array("http://ns.adobe.com/xap/1.0/\u{0}".utf8)) {
                    meta.xmp = .bytes(Array(s[29...]))
                } else if code == 0xE2 && s.starts(withBytes: Array("FPXR\u{0}".utf8)) {
                    break
                } else if code == 0xE2 && s.starts(withBytes: Array("ICC_PROFILE\u{0}".utf8)) {
                    iccParts.append(s)
                } else if code == 0xED && s.starts(withBytes: Array("Photoshop 3.0\u{0}".utf8)) {
                    if !photoshopBlocksParse(s) { return nil }
                } else if code == 0xEE && s.starts(withBytes: Array("Adobe".utf8)) {
                    if s.count < 7 { return nil }
                }
            default:
                return nil
            }
        }
        guard hasMode, width > 0, height > 0, !bomb(width, height) else { return nil }
        if let exif { meta.exif = .bytes(exif) }
        meta.probesResolution = !hasDPI && exif != nil
        return meta
    }

    /// Walk the Photoshop resource blocks the way Pillow does. A short block just ends the
    /// walk, but a missing name-length byte is an error that fails the open.
    private static func photoshopBlocksParse(_ s: [UInt8]) -> Bool {
        var offset = 14
        let marker = Array("8BIM".utf8)
        while s.hasBytes(marker, at: offset) {
            offset += 4
            if s.count - offset < 2 { return true }
            let code = s.u16be(offset)
            offset += 2
            if offset >= s.count { return false }
            offset += 1 + Int(s[offset])
            offset += offset & 1
            if offset > s.count || s.count - offset < 4 { return true }
            let size = s.u32be(offset)
            offset += 4
            if code == 0x03ED && min(size, max(0, s.count - offset)) < 14 { return true }
            offset += size
            offset += offset & 1
        }
        return true
    }

    // MARK: - PNG

    private static func isChunkID(_ data: [UInt8], _ at: Int) -> Bool {
        for i in 0..<4 {
            let b = data[at + i]
            let word = (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || b == 0x5F
            if !word { return false }
        }
        return true
    }

    /// `PngImageFile._open`, then the chunks after the image data that `load` reads.
    /// Nil when the open fails or a chunk handler raises.
    private static func readPNG(_ data: [UInt8]) -> Meta? {
        let n = data.count
        var meta = Meta()
        var pos = 8
        var mode = ""
        var width = 0
        var height = 0
        var bitsPerPixel = 0
        var interlaced = false
        var frames: Int?
        var hasFrameBox = false
        var defaultImage = false
        var sequence: Int?
        var textMemory = 0

        enum Step { case next, image, end, fail }

        /// `_safe_zlib_decompress`: a damaged stream gives nil, a cut-off one gives what
        /// decoded, and more than 1 MiB of output is an error.
        func inflateText(_ z: [UInt8]) -> (bytes: [UInt8]?, tooLarge: Bool) {
            let r = Inflate.decode(z, format: .zlib, limit: 1 << 20)
            if r.failed { return (nil, false) }
            if r.overLimit { return (nil, true) }
            return (r.output, false)
        }

        func store(key: [UInt8], text: String, rawValue: [UInt8]?) -> Bool {
            if key == Array("exif".utf8) {
                if let rawValue { meta.exif = .bytes(rawValue) } else { meta.exif = .text }
            } else if key == Array("Raw profile type exif".utf8) {
                meta.rawProfile = text
            } else if key == Array("XML:com.adobe.xmp".utf8) {
                meta.xmpText = text
            } else if key == Array("xmp".utf8) {
                meta.xmp = text.isEmpty ? .none : .unsearchable
            }
            textMemory += text.unicodeScalars.count
            return textMemory <= 64 << 20
        }

        /// Run the handler for the chunk whose payload starts at `pos`.
        func handle(_ id: String, _ length: Int) -> Step {
            if id == "IDAT" { return .image }
            if id == "IEND" { return .end }
            if id == "fdAT" {
                guard length >= 4, n - pos >= 4 else { return .fail }
                let seq = data.u32be(pos)
                guard let last = sequence, last == seq - 1 else { return .fail }
                sequence = seq
                pos += 4
                return .image
            }
            guard n - pos >= length else { return .fail }
            let s = pos
            let e = pos + length
            pos = e
            switch id {
            case "IHDR":
                if length < 13 { return .fail }
                width = data.u32be(s)
                height = data.u32be(s + 4)
                if let l = PNG.layout(bitDepth: Int(data[s + 8]), colorType: Int(data[s + 9])) {
                    mode = l.mode
                    bitsPerPixel = l.samples * Int(data[s + 8])
                }
                if data[s + 12] != 0 { interlaced = true }
                if data[s + 11] != 0 { return .fail }
            case "tRNS":
                if mode == "RGB" && length < 6 { return .fail }
                if (mode == "1" || mode == "L" || mode == "I;16") && length < 2 { return .fail }
            case "gAMA":
                if length < 4 { return .fail }
            case "cHRM":
                if length < 32 { return .fail }
            case "sRGB":
                if length < 1 { return .fail }
            case "pHYs":
                if length < 9 { return .fail }
            case "iCCP":
                let nul = data.find([0], from: s, to: e)
                let method = nul < 0 ? s : nul + 1
                if method >= e || data[method] != 0 { return .fail }
                if inflateText(Array(data[(method + 1)..<e])).tooLarge { return .fail }
            case "tEXt":
                let nul = data.find([0], from: s, to: e)
                let key = Array(data[s..<(nul < 0 ? e : nul)])
                let value = nul < 0 ? [] : Array(data[(nul + 1)..<e])
                if !key.isEmpty, !store(key: key, text: value.latin1String(), rawValue: value) { return .fail }
            case "zTXt":
                let nul = data.find([0], from: s, to: e)
                let key = Array(data[s..<(nul < 0 ? e : nul)])
                var value: [UInt8] = []
                if nul >= 0 && nul + 1 < e {
                    if data[nul + 1] != 0 { return .fail }
                    let r = inflateText(Array(data[(nul + 2)..<e]))
                    if r.tooLarge { return .fail }
                    value = r.bytes ?? []
                }
                if !key.isEmpty, !store(key: key, text: value.latin1String(), rawValue: nil) { return .fail }
            case "iTXt":
                let nul = data.find([0], from: s, to: e)
                if nul < 0 || e - (nul + 1) < 2 { break }
                let key = Array(data[s..<nul])
                let compressed = data[nul + 1] != 0
                let method = data[nul + 2]
                let langEnd = data.find([0], from: nul + 3, to: e)
                if langEnd < 0 { break }
                let transEnd = data.find([0], from: langEnd + 1, to: e)
                if transEnd < 0 { break }
                var value = Array(data[(transEnd + 1)..<e])
                if compressed {
                    if method != 0 { break }
                    let r = inflateText(value)
                    if r.tooLarge { return .fail }
                    guard let bytes = r.bytes else { break }
                    value = bytes
                }
                if key == Array("XML:com.adobe.xmp".utf8) { meta.xmp = .bytes(value) }
                guard Array(data[(nul + 3)..<langEnd]).utf8String() != nil,
                    Array(data[(langEnd + 1)..<transEnd]).utf8String() != nil,
                    let text = value.utf8String()
                else { break }
                if !store(key: key, text: text, rawValue: nil) { return .fail }
            case "eXIf":
                meta.exif = .bytes(exifPrefix + data[s..<e])
            case "acTL":
                if length < 8 { return .fail }
                if frames != nil {
                    frames = nil
                } else {
                    let count = data.u32be(s)
                    if count != 0 && count <= 0x8000_0000 { frames = count }
                }
            case "fcTL":
                if length < 26 { return .fail }
                let seq = data.u32be(s)
                if let last = sequence { if last != seq - 1 { return .fail } } else if seq != 0 { return .fail }
                sequence = seq
                if data.u32be(s + 12) + data.u32be(s + 4) > width || data.u32be(s + 16) + data.u32be(s + 8) > height {
                    return .fail
                }
                hasFrameBox = true
            default:
                break
            }
            return .next
        }

        var sawImage = false
        var imageLength = 0
        open: while true {
            guard n - pos >= 8, isChunkID(data, pos + 4) else { return nil }
            let length = data.u32be(pos)
            let id = Array(data[(pos + 4)..<(pos + 8)]).latin1String()
            let crcStart = pos + 4
            pos += 8
            switch handle(id, length) {
            case .fail:
                return nil
            case .end:
                break open
            case .image:
                sawImage = true
                imageLength = id == "fdAT" ? length - 4 : length
                if !hasFrameBox && frames != nil { defaultImage = true }
                break open
            case .next:
                guard n - pos >= 4, CRC32.checksum(data[crcStart..<pos]) == UInt32(data.u32be(pos)) else {
                    return nil
                }
                pos += 4
            }
        }
        guard !mode.isEmpty, width > 0, height > 0, !bomb(width, height) else { return nil }
        if meta.exif != nil { return meta }

        // `getexif` loads the image before it looks again, which reads the rest of the file.
        guard sawImage else { return nil }
        let animated = (frames ?? 1) + (defaultImage ? 1 : 0) > 1
        let imageStart = pos
        let loaded: Int? = data.withUnsafeBufferPointer { buffer -> Int? in
            guard let base = buffer.baseAddress else { return nil }
            let loader = PillowPNGLoad(
                input: base, width: width, height: height, bitsPerPixel: bitsPerPixel, interlaced: interlaced)
            var start = imageStart
            var length = imageLength
            while true {
                // Pillow reads the chunk in blocks; a read that comes back empty is a cut-off file.
                var offset = 0
                while offset < length {
                    let want = min(PillowPNGLoad.blockSize, length - offset)
                    let from = min(n, start + offset)
                    let to = min(n, from + want)
                    offset += want
                    if to <= from { return nil }
                    switch loader.feed(from: from, to: to) {
                    case .failed: return nil
                    case .done: return min(n, start + length)
                    case .more: break
                    }
                }
                // Only more image data may follow while the decoder still wants input.
                let next = min(n, min(n, start + length) + 4)
                guard n - next >= 8, isChunkID(data, next + 4) else { return nil }
                let size = data.u32be(next)
                let id = Array(data[(next + 4)..<(next + 8)]).latin1String()
                if id == "IDAT" || id == "DDAT" {
                    start = next + 8
                    length = size
                } else if id == "fdAT" {
                    guard size >= 4, n - (next + 8) >= 4 else { return nil }
                    let seq = data.u32be(next + 8)
                    guard let lastSeq = sequence, lastSeq == seq - 1 else { return nil }
                    sequence = seq
                    start = next + 12
                    length = size - 4
                } else {
                    return nil
                }
            }
        }
        guard let loaded else { return nil }
        pos = loaded
        while true {
            pos = min(n, pos + 4)
            guard n - pos >= 8, isChunkID(data, pos + 4) else { break }
            let length = data.u32be(pos)
            let id = Array(data[(pos + 4)..<(pos + 8)]).latin1String()
            pos += 8
            if id == "IEND" || (id == "fcTL" && animated) { break }
            switch handle(id, length) {
            case .fail:
                return nil
            case .image:
                let rest = id == "fdAT" ? length - 4 : length
                guard n - pos >= rest else { return nil }
                pos += rest
            case .next, .end:
                break
            }
        }
        return meta
    }

    // MARK: - WebP

    private static func isWebP(_ d: [UInt8]) -> Bool {
        guard d.count >= 16, d.hasBytes(Array("RIFF".utf8), at: 0), d.hasBytes(Array("WEBP".utf8), at: 8) else {
            return false
        }
        return d.hasBytes(Array("VP8 ".utf8), at: 12) || d.hasBytes(Array("VP8X".utf8), at: 12)
            || d.hasBytes(Array("VP8L".utf8), at: 12)
    }

    private static let maxChunkPayload = 0xFFFF_FFFF - 8 - 1

    private enum WebPStatus { case ok, needData, error }

    private static func tag(_ d: [UInt8], _ at: Int, _ name: String) -> Bool {
        d.hasBytes(Array(name.utf8), at: at)
    }

    private static func u24le(_ d: [UInt8], _ at: Int) -> Int {
        Int(d[at]) | Int(d[at + 1]) << 8 | Int(d[at + 2]) << 16
    }

    /// Frame size from a VP8 key frame header, or nil when libwebp rejects it.
    private static func vp8Info(_ d: [UInt8], _ at: Int, _ size: Int, chunkSize: Int) -> (Int, Int)? {
        guard size >= 10, d[at + 3] == 0x9D, d[at + 4] == 0x01, d[at + 5] == 0x2A else { return nil }
        let bits = u24le(d, at)
        let w = d.u16le(at + 6) & 0x3FFF
        let h = d.u16le(at + 8) & 0x3FFF
        if bits & 1 != 0 || (bits >> 1) & 7 > 3 || (bits >> 4) & 1 == 0 || bits >> 5 >= chunkSize { return nil }
        if w == 0 || h == 0 { return nil }
        return (w, h)
    }

    private static func vp8lInfo(_ d: [UInt8], _ at: Int, _ size: Int) -> (Int, Int)? {
        guard size >= 5, d[at] == 0x2F, d[at + 4] >> 5 == 0 else { return nil }
        let bits = d.u32le(at + 1)
        return ((bits & 0x3FFF) + 1, ((bits >> 14) & 0x3FFF) + 1)
    }

    /// libwebp `WebPGetFeatures` on `size` bytes at `base`: status and image size.
    private static func webpFeatures(_ d: [UInt8], _ base: Int, _ total: Int) -> (WebPStatus, Int, Int) {
        var p = base
        var size = total
        if size < 12 { return (.needData, 0, 0) }
        var riffSize = 0
        if tag(d, p, "RIFF") {
            if !tag(d, p + 8, "WEBP") { return (.error, 0, 0) }
            let s = d.u32le(p + 4)
            if s < 12 || s > maxChunkPayload { return (.error, 0, 0) }
            riffSize = s
            p += 12
            size -= 12
        }
        if size < 8 { return (.needData, 0, 0) }
        var hasVP8X = false
        var canvas = (0, 0)
        var flags = 0
        if tag(d, p, "VP8X") {
            if d.u32le(p + 4) != 10 { return (.error, 0, 0) }
            if size < 18 { return (.needData, 0, 0) }
            flags = d.u32le(p + 8)
            canvas = (1 + u24le(d, p + 12), 1 + u24le(d, p + 15))
            if canvas.0 * canvas.1 >= 1 << 32 { return (.error, 0, 0) }
            p += 18
            size -= 18
            hasVP8X = true
        }
        if riffSize == 0 && hasVP8X { return (.error, 0, 0) }
        if hasVP8X && flags & 2 != 0 { return (.ok, canvas.0, canvas.1) }
        // Past the VP8X header, running out of data still counts as a readable header.
        let short: (WebPStatus, Int, Int) = hasVP8X ? (.ok, canvas.0, canvas.1) : (.needData, 0, 0)
        if size < 4 { return short }
        if (riffSize > 0 && hasVP8X) || (riffSize == 0 && !hasVP8X && tag(d, p, "ALPH")) {
            var skipped = 22
            while true {
                if size < 8 { return short }
                let chunk = d.u32le(p + 4)
                if chunk > maxChunkPayload { return (.error, 0, 0) }
                let disk = (8 + chunk + 1) & ~1
                skipped += disk
                if riffSize > 0 && skipped > riffSize { return (.error, 0, 0) }
                if tag(d, p, "VP8 ") || tag(d, p, "VP8L") { break }
                if size < disk { return short }
                p += disk
                size -= disk
            }
        }
        if size < 8 { return short }
        var lossless = tag(d, p, "VP8L")
        var compressed = size
        if tag(d, p, "VP8 ") || lossless {
            let s = d.u32le(p + 4)
            if riffSize >= 12 && s > riffSize - 12 { return (.error, 0, 0) }
            compressed = s
            p += 8
            size -= 8
        } else {
            lossless = size >= 5 && d[p] == 0x2F && d[p + 4] >> 5 == 0
        }
        if compressed > maxChunkPayload { return (.error, 0, 0) }
        let image: (Int, Int)?
        if lossless {
            if size < 5 { return short }
            image = vp8lInfo(d, p, size)
        } else {
            if size < 10 { return short }
            image = vp8Info(d, p, size, chunkSize: compressed)
        }
        guard let image else { return (.error, 0, 0) }
        if hasVP8X && image != canvas { return (.error, 0, 0) }
        return (.ok, image.0, image.1)
    }

    /// libwebp `WebPDemux` on a whole file. Nil when the demuxer rejects it, which is when
    /// Pillow cannot open the image. Returns the canvas size and the stored metadata chunks.
    private static func webpDemux(_ d: [UInt8]) -> (width: Int, height: Int, chunks: [(at: Int, size: Int)])? {
        struct Frame {
            var x = 0
            var y = 0
            var width = 0
            var height = 0
            var number = 0
            var complete = false
            var image = (at: 0, size: 0)
            var alpha = (at: 0, size: 0)
        }
        guard d.count >= 20, tag(d, 0, "RIFF"), tag(d, 8, "WEBP") else { return nil }
        let riffSize = d.u32le(4)
        if riffSize < 8 || riffSize > maxChunkPayload { return nil }
        let riffEnd = riffSize + 8
        if d.count < riffEnd { return nil }
        let end = riffEnd
        var start = 12
        var frames: [Frame] = []
        var chunks: [(at: Int, size: Int)] = []
        var flags = 0
        var canvas = (-1, -1)
        var loopCount = 1
        let extended = tag(d, 12, "VP8X")

        func storeFrame(_ number: Int, _ minSize: Int, _ frame: inout Frame) -> WebPStatus {
            var alphaChunks = 0
            var imageChunks = 0
            if end - start < 8 || end - start < minSize { return .needData }
            var status = WebPStatus.ok
            var done = false
            repeat {
                let chunkStart = start
                let payload = d.u32le(start + 4)
                start += 8
                if payload > maxChunkPayload { return .error }
                let padded = payload + (payload & 1)
                let available = min(padded, end - start)
                let chunkSize = 8 + available
                if padded > riffEnd - start { return .error }
                if padded > end - start { status = .needData }
                let isAlpha = tag(d, chunkStart, "ALPH")
                let isLossless = tag(d, chunkStart, "VP8L")
                let isImage = isLossless || tag(d, chunkStart, "VP8 ")
                if isAlpha && alphaChunks == 0 {
                    alphaChunks += 1
                    frame.alpha = (chunkStart, chunkSize)
                    frame.number = number
                    start += available
                } else if isImage && isLossless && alphaChunks > 0 {
                    return .error
                } else if isImage && imageChunks == 0 {
                    let (featureStatus, w, h) = webpFeatures(d, chunkStart, chunkSize)
                    if status == .needData && featureStatus == .needData { return .needData }
                    if featureStatus != .ok { return .error }
                    imageChunks += 1
                    frame.image = (chunkStart, chunkSize)
                    frame.width = w
                    frame.height = h
                    frame.number = number
                    frame.complete = status == .ok
                    start += available
                } else {
                    start -= 8
                    done = true
                }
                if start == riffEnd {
                    done = true
                } else if end - start < 8 {
                    status = .needData
                }
            } while !done && status == .ok
            return status
        }

        func addFrame(_ frame: Frame) -> Bool {
            if let last = frames.last, !last.complete { return false }
            frames.append(frame)
            return true
        }

        func parseSingleImage() -> WebPStatus {
            if !frames.isEmpty { return .error }
            if 8 > riffEnd - start { return .error }
            if end - start < 8 { return .needData }
            var frame = Frame()
            let status = storeFrame(1, 0, &frame)
            if status == .error { return .error }
            if !extended && frame.width > 0 && frame.height > 0 { canvas = (frame.width, frame.height) }
            return addFrame(frame) ? status : .error
        }

        func parseAnimationFrame(_ chunkSize: Int) -> WebPStatus {
            if 16 > riffEnd - start || chunkSize < 16 { return .error }
            if end - start < 16 { return .needData }
            var frame = Frame()
            frame.x = 2 * u24le(d, start)
            frame.y = 2 * u24le(d, start + 3)
            frame.width = 1 + u24le(d, start + 6)
            frame.height = 1 + u24le(d, start + 9)
            start += 16
            if frame.width * frame.height >= 1 << 32 { return .error }
            let payloadSize = chunkSize - 16
            let before = start
            var status = storeFrame(frames.count + 1, payloadSize, &frame)
            if status != .error && start - before > payloadSize { status = .error }
            if status != .error && flags & 2 != 0 && frame.number > 0 {
                if !addFrame(frame) { status = .error }
            }
            return status
        }

        var status = WebPStatus.error
        if tag(d, 12, "VP8 ") || tag(d, 12, "VP8L") {
            status = parseSingleImage()
        } else if extended {
            if end - start < 8 { return nil }
            var size = d.u32le(start + 4)
            start += 8
            if size > maxChunkPayload || size < 10 { return nil }
            size += size & 1
            if size > riffEnd - start || end - start < size { return nil }
            flags = Int(d[start])
            canvas = (1 + u24le(d, start + 4), 1 + u24le(d, start + 7))
            if canvas.0 * canvas.1 >= 1 << 32 { return nil }
            start += size
            if 8 > riffEnd - start || end - start < 8 { return nil }

            var animChunks = 0
            status = .ok
            repeat {
                var keep = true
                let chunkStart = start
                let chunkSize = d.u32le(start + 4)
                start += 8
                if chunkSize > maxChunkPayload { return nil }
                let padded = chunkSize + (chunkSize & 1)
                if padded > riffEnd - start { return nil }
                var skip = false
                if tag(d, chunkStart, "VP8X") {
                    return nil
                } else if tag(d, chunkStart, "ALPH") || tag(d, chunkStart, "VP8 ") || tag(d, chunkStart, "VP8L") {
                    if animChunks > 0 || flags & 2 != 0 { return nil }
                    start -= 8
                    status = parseSingleImage()
                } else if tag(d, chunkStart, "ANIM") {
                    if end - start < 14 {
                        status = .needData
                    } else if animChunks == 0 {
                        animChunks += 1
                        loopCount = d.u16le(start + 4)
                        start += padded
                    } else {
                        keep = false
                        skip = true
                    }
                } else if tag(d, chunkStart, "ANMF") {
                    if animChunks == 0 { return nil }
                    status = parseAnimationFrame(padded)
                } else if tag(d, chunkStart, "ICCP") {
                    keep = flags & 0x20 != 0
                    skip = true
                } else if tag(d, chunkStart, "EXIF") {
                    keep = flags & 0x08 != 0
                    skip = true
                } else if tag(d, chunkStart, "XMP ") {
                    keep = flags & 0x04 != 0
                    skip = true
                } else {
                    skip = true
                }
                if skip {
                    if padded <= end - start {
                        if keep { chunks.append((chunkStart, chunkSize)) }
                        start += padded
                    } else {
                        status = .needData
                    }
                }
                if start == riffEnd { break }
                if end - start < 8 { status = .needData }
            } while status == .ok
        }
        guard status == .ok else { return nil }

        if canvas.0 <= 0 || canvas.1 <= 0 || frames.isEmpty { return nil }
        if !extended {
            if frames[0].width <= 0 || frames[0].height <= 0 { return nil }
        } else {
            if loopCount < 0 || flags & ~0x3E != 0 { return nil }
            let animation = flags & 2 != 0
            for f in frames {
                if !animation && f.number > 1 { return nil }
                if !f.complete { return nil }
                if f.alpha.size == 0 && f.image.size == 0 { return nil }
                if f.alpha.size > 0 && f.alpha.at > f.image.at { return nil }
                if f.width <= 0 || f.height <= 0 { return nil }
                if animation {
                    if f.width + f.x > canvas.0 || f.height + f.y > canvas.1 { return nil }
                } else if f.x != 0 || f.y != 0 || f.width != canvas.0 || f.height != canvas.1 {
                    return nil
                }
            }
        }
        return (canvas.0, canvas.1, chunks)
    }

    private static func readWebP(_ data: [UInt8]) -> Meta? {
        // Pillow checks the size in the first 30 bytes before it hands the file to libwebp.
        if data.count >= 30 {
            if tag(data, 12, "VP8 "), data[23] == 0x9D, data[24] == 0x01, data[25] == 0x2A {
                if bomb(data.u16le(26) & 0x3FFF, data.u16le(28) & 0x3FFF) { return nil }
            } else if tag(data, 12, "VP8X") {
                if bomb(u24le(data, 24) + 1, u24le(data, 27) + 1) { return nil }
            } else if tag(data, 12, "VP8L"), data[20] == 0x2F {
                let bits = data.u32le(21)
                if bomb((bits & 0x3FFF) + 1, ((bits >> 14) & 0x3FFF) + 1) { return nil }
            }
        }
        guard webpFeatures(data, 0, data.count).0 == .ok, let demux = webpDemux(data) else { return nil }
        if bomb(demux.width, demux.height) { return nil }
        var meta = Meta()
        if let c = demux.chunks.first(where: { tag(data, $0.at, "EXIF") }), c.size > 0 {
            meta.exif = .bytes(Array(data[(c.at + 8)..<(c.at + 8 + c.size)]))
        }
        if let c = demux.chunks.first(where: { tag(data, $0.at, "XMP ") }), c.size > 0 {
            meta.xmp = .bytes(Array(data[(c.at + 8)..<(c.at + 8 + c.size)]))
        }
        return meta
    }

    // MARK: - TIFF

    /// Pixel layouts Pillow opens for both byte orders:
    /// photometric, sample format, fill order, bits per sample, extra samples.
    private static let tiffLayouts: Set<String> = [
        "0,1,1,1,", "0,1,1,2,", "0,1,1,4,", "0,1,1,8,", "0,1,2,1,", "0,1,2,2,", "0,1,2,4,", "0,1,2,8,", "0,3,1,32,",
        "1,1,1,1,", "1,1,1,16,", "1,1,1,2,", "1,1,1,4,", "1,1,1,8,", "1,1,1,8.8,0", "1,1,1,8.8,1", "1,1,1,8.8,2",
        "1,1,2,1,", "1,1,2,2,", "1,1,2,4,", "1,1,2,8,", "1,2,1,16,", "1,2,1,32,", "1,2,1,8,", "1,3,1,32,",
        "2,1,1,16.16.16,", "2,1,1,16.16.16.16,", "2,1,1,16.16.16.16,0", "2,1,1,16.16.16.16,1", "2,1,1,16.16.16.16,2",
        "2,1,1,8.8.8,", "2,1,1,8.8.8.8,", "2,1,1,8.8.8.8,0", "2,1,1,8.8.8.8,1", "2,1,1,8.8.8.8,2", "2,1,1,8.8.8.8,999",
        "2,1,1,8.8.8.8.8,0.0", "2,1,1,8.8.8.8.8,1.0", "2,1,1,8.8.8.8.8,2.0", "2,1,1,8.8.8.8.8.8,0.0.0",
        "2,1,1,8.8.8.8.8.8,1.0.0", "2,1,1,8.8.8.8.8.8,2.0.0", "2,1,2,8.8.8,", "3,1,1,1,", "3,1,1,2,", "3,1,1,4,",
        "3,1,1,8,", "3,1,1,8.8,0", "3,1,1,8.8,2", "3,1,2,1,", "3,1,2,2,", "3,1,2,4,", "3,1,2,8,",
        "5,1,1,16.16.16.16,", "5,1,1,8.8.8.8,", "5,1,1,8.8.8.8.8,0", "5,1,1,8.8.8.8.8.8,0.0", "6,1,1,8,",
        "6,1,1,8.8.8,", "8,1,1,8.8.8,",
    ]

    /// Layouts Pillow opens only in little-endian files.
    private static let tiffLittleLayouts: Set<String> = ["0,1,1,16,", "1,1,1,12,", "1,1,1,32,", "1,1,2,16,"]

    private static let tiffCompressions: Set<Int> = [
        1, 2, 3, 4, 5, 6, 7, 8, 32771, 32773, 32809, 32946, 34676, 34677, 34925, 50000, 50001,
    ]

    private static func readTIFF(_ data: [UInt8]) -> Meta? {
        guard let little = tiffPrefix(data), data.count >= 8 else { return nil }
        let big = data[2] == 43
        if big && data.count < 16 { return nil }
        let first = big ? uint(data, 8, 8, little) : uint(data, 4, 4, little)
        if first == 0 || first >= 1 << 63 { return nil }
        let dir = loadDirectory(data, at: Int(first), little: little, big: big)

        /// nil: absent. `.some(nil)`: reading the tag raises.
        func get(_ tag: Int) -> Field?? {
            guard let f = dir.fields[tag] else { return nil }
            return .some(field(tag: tag, type: f.type, data: f.data, little: little, exifGroup: false))
        }
        func number(_ tag: Int, default value: Double) -> Double? {
            switch get(tag) {
            case nil: return value
            case .some(.some(.single(let e))): return e.number
            default: return nil
            }
        }
        func numbers(_ tag: Int, default value: [Double]) -> [Double]? {
            switch get(tag) {
            case nil: return value
            case .some(.some(.single(let e))): return [e.number]
            case .some(.some(.tuple(let es))): return es.map { $0.number }
            default: return nil
            }
        }
        func whole(_ values: [Double]) -> String? {
            var parts: [String] = []
            for v in values {
                guard let i = Int(exactly: v) else { return nil }
                parts.append(String(i))
            }
            return parts.joined(separator: ".")
        }

        if dir.fields[0xBC01] != nil { return nil }
        guard let compressionValue = number(259, default: 1), let compression = Int(exactly: compressionValue),
            tiffCompressions.contains(compression)
        else { return nil }
        let planar = number(284, default: 1)
        var photo: Double?
        if case .some(nil) = get(262) { photo = 0 } else { photo = number(262, default: 0) }
        if compression == 6 { photo = 6 }
        let fillOrder = number(266, default: 1)
        guard case .some(.some(.single(.int(let xsize)))) = get(256),
            case .some(.some(.single(.int(let ysize)))) = get(257)
        else { return nil }

        guard var sampleFormat = numbers(339, default: [1]) else { return nil }
        if sampleFormat.count > 1 && sampleFormat.max() == sampleFormat.min() { sampleFormat = [sampleFormat[0]] }
        guard var bits = numbers(258, default: [1]), var extra = numbers(338, default: []) else { return nil }
        let jpegColor = compression == 6 && (photo == 2 || photo == 6)
        guard var samples = number(277, default: jpegColor ? 3 : 1) else { return nil }
        if planar == 2 && !extra.isEmpty && extra.max() == 0 {
            bits = Array(bits.dropLast(extra.count))
            samples -= Double(extra.count)
            extra = []
        }
        if samples > 6 { return nil }
        if samples < Double(bits.count) {
            guard let count = Int(exactly: samples) else { return nil }
            bits = count >= 0 ? Array(bits.prefix(count)) : Array(bits.dropLast(-count))
        } else if samples > Double(bits.count) && bits.count == 1 {
            guard let count = Int(exactly: samples) else { return nil }
            bits = [Double](repeating: bits[0], count: count)
        }
        if Double(bits.count) != samples { return nil }

        func opens(fillOrder: Double?) -> Bool {
            guard let photo, let fillOrder, sampleFormat.count == 1,
                let parts = whole([photo, sampleFormat[0], fillOrder]), let b = whole(bits), let x = whole(extra)
            else { return false }
            let key = parts.replacingDots() + "," + b + "," + x
            return tiffLayouts.contains(key) || (data[0] == 0x49 && tiffLittleLayouts.contains(key))
        }
        if !opens(fillOrder: fillOrder) { return nil }

        if compression != 1 {
            if fillOrder == 2 && !opens(fillOrder: 1) { return nil }
        } else if dir.fields[273] != nil {
            switch get(278) {
            case nil, .some(.some(.single)): break
            default: return nil
            }
        } else if dir.fields[324] != nil {
            guard case .some(.some(.single(.int))) = get(322), case .some(.some(.single(.int))) = get(323) else {
                return nil
            }
        } else {
            return nil
        }
        if photo == 3 {
            switch get(320) {
            case .some(.some(.single)), .some(.some(.tuple)), .some(.some(.bytes)): break
            default: return nil
            }
        }
        if xsize <= 0 || ysize <= 0 || bomb(xsize, ysize) { return nil }

        var meta = Meta()
        meta.file = data
        meta.tiff = (little, big && little, Int(first))
        switch get(700) {
        case nil: break
        case .some(.some(.bytes(let b))): meta.xmp = .bytes(b)
        case .some(.some(.string(let s))): meta.xmp = s.isEmpty ? .none : .unsearchable
        case .some(.some(.single(let e))): meta.xmp = e.number == 0 ? .none : .unsearchable
        default: meta.xmp = .unsearchable
        }
        return meta
    }

    // MARK: - Python text forms

    /// Python `repr(bytes)`.
    private static func bytesRepr(_ b: [UInt8]) -> String {
        let quote: UInt8 = b.contains(0x27) && !b.contains(0x22) ? 0x22 : 0x27
        let hex = Array("0123456789abcdef".utf8)
        var out: [UInt8] = [0x62, quote]
        for c in b {
            switch c {
            case quote, 0x5C: out += [0x5C, c]
            case 0x09: out += [0x5C, 0x74]
            case 0x0A: out += [0x5C, 0x6E]
            case 0x0D: out += [0x5C, 0x72]
            case 0x20...0x7E: out.append(c)
            default: out += [0x5C, 0x78, hex[Int(c >> 4)], hex[Int(c & 15)]]
            }
        }
        out.append(quote)
        return String(decoding: out, as: UTF8.self)
    }
}

extension String {
    /// "2.1.1" to "2,1,1": the first three parts of a TIFF layout key.
    fileprivate func replacingDots() -> String {
        String(map { $0 == "." ? "," : $0 })
    }
}
