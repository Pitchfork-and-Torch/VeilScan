/// EXIF text by a bounded TIFF IFD walk. Shared by JPEG APP1, PNG eXIf, TIFF, and WEBP EXIF.
///
/// Reads what a generic tag dump garbles: XP* tags (UTF-16LE) and UserComment
/// by its character-code prefix. Finds the IFD1 thumbnail.
/// Port of `veilscan.hunt.exif_text`.
public enum ExifText {
    public struct Item: Equatable, Sendable {
        public var name: String
        public var text: String
        public var ifd: String
        /// Where the value starts inside the TIFF block.
        public var offset: Int
    }

    public struct Read: Sendable {
        public var texts: [Item] = []
        /// (offset, length) inside the TIFF block.
        public var thumbnail: (offset: Int, length: Int)?
    }

    /// One EXIF block of a file.
    public struct Block: Equatable, Sendable {
        public var start: Int
        public var end: Int
        /// Where the holding segment or chunk begins.
        public var spanStart: Int

        public init(start: Int, end: Int, spanStart: Int) {
            self.start = start
            self.end = end
            self.spanStart = spanStart
        }
    }

    static let maxEntries = 512
    static let maxIFDs = 16
    static let maxValue = 1 << 20

    static let exifIFD = 0x8769
    static let gpsIFD = 0x8825
    static let interopIFD = 0xA005
    static let userComment = 0x9286
    static let xpTags: [Int: String] = [
        0x9C9B: "XPTitle", 0x9C9C: "XPComment", 0x9C9D: "XPAuthor", 0x9C9E: "XPKeywords", 0x9C9F: "XPSubject",
    ]
    static let thumbOffset = 0x0201
    static let thumbLength = 0x0202

    static func typeSize(_ type: Int) -> Int {
        switch type {
        case 1, 2, 6, 7: return 1
        case 3, 8: return 2
        case 4, 9, 11: return 4
        case 5, 10, 12: return 8
        default: return 0
        }
    }

    static func clean(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for u in text.unicodeScalars { scalars.append(u == "\0" ? " " : u) }
        return String(scalars).pyStrip()
    }

    /// UTF-16 with a replacement character for each unpaired surrogate and for a
    /// dangling last byte, as Python decodes with `errors="replace"`.
    static func decodeUTF16(_ raw: ArraySlice<UInt8>, little: Bool) -> String {
        var scalars = String.UnicodeScalarView()
        let replacement: Unicode.Scalar = "\u{FFFD}"
        var i = raw.startIndex
        let end = raw.endIndex
        func unit(_ at: Int) -> UInt32 {
            little ? UInt32(raw[at]) | UInt32(raw[at + 1]) << 8 : UInt32(raw[at]) << 8 | UInt32(raw[at + 1])
        }
        while end - i >= 2 {
            let u = unit(i)
            i += 2
            if u < 0xD800 || u > 0xDFFF {
                scalars.append(Unicode.Scalar(u)!)
                continue
            }
            if u >= 0xDC00 {
                scalars.append(replacement)
                continue
            }
            if end - i < 2 {
                // A high surrogate with nothing whole after it takes the rest of the input.
                scalars.append(replacement)
                i = end
                break
            }
            let low = unit(i)
            if low >= 0xDC00 && low <= 0xDFFF {
                i += 2
                scalars.append(Unicode.Scalar(0x10000 + ((u - 0xD800) << 10) + (low - 0xDC00))!)
            } else {
                scalars.append(replacement)
            }
        }
        if i < end { scalars.append(replacement) }
        return String(scalars)
    }

    /// Decode UTF-16. Byte order from a BOM, else from where the zero bytes sit, else `little`.
    static func utf16(_ raw: [UInt8], little: Bool?) -> String {
        if raw.starts(withBytes: [0xFF, 0xFE]) { return clean(decodeUTF16(raw[2...], little: true)) }
        if raw.starts(withBytes: [0xFE, 0xFF]) { return clean(decodeUTF16(raw[2...], little: false)) }
        var even = 0
        var odd = 0
        for (i, b) in raw.enumerated() where b == 0 {
            if i & 1 == 0 { even += 1 } else { odd += 1 }
        }
        var little = little
        if even != odd {
            little = odd > even
        } else if little == nil {
            little = true
        }
        return clean(decodeUTF16(raw[0..<(raw.count / 2 * 2)], little: little ?? true))
    }

    /// True for ASCII-range text stored as UTF-16: every other byte is zero.
    public static func looksUTF16(_ raw: [UInt8]) -> Bool {
        if raw.count < 8 || raw.starts(withBytes: [0xFF, 0xFE]) || raw.starts(withBytes: [0xFE, 0xFF]) {
            return raw.count >= 8
        }
        let pairs = raw.count / 2
        var even = 0
        var odd = 0
        for i in 0..<pairs {
            if raw[2 * i] == 0 { even += 1 }
            if raw[2 * i + 1] == 0 { odd += 1 }
        }
        return Double(max(even, odd)) >= Double(pairs) * 0.8 && Double(min(even, odd)) <= Double(pairs) * 0.1
    }

    public static func decodeUserComment(_ raw: [UInt8], little: Bool) -> String {
        let code = raw.slice(0, 8)
        let body = raw.slice(8)
        if code == [0x55, 0x4E, 0x49, 0x43, 0x4F, 0x44, 0x45, 0] { return utf16(body, little: little) }
        if code == [0x41, 0x53, 0x43, 0x49, 0x49, 0, 0, 0] { return clean(body.latin1String()) }
        if code == [0x4A, 0x49, 0x53, 0, 0, 0, 0, 0] {
            return clean(ShiftJIS.decode(body) ?? body.latin1String())
        }
        // Undefined code: writers often put text with no prefix at all.
        let whole = code.contains(where: { $0 != 0 }) ? raw : body
        if looksUTF16(whole) { return utf16(whole, little: little) }
        return clean(whole.utf8String() ?? whole.latin1String())
    }

    static func readable(_ text: String) -> Bool {
        var total = 0
        var ok = 0
        for u in text.unicodeScalars {
            total += 1
            if PyChar.isPrintable(u) || u == "\t" || u == "\n" || u == "\r" { ok += 1 }
        }
        if total < 1 { return false }
        return Double(ok) / Double(total) >= 0.85
    }

    /// Text tags and the thumbnail span of one TIFF-structured block.
    public static func readExif(_ tiff: [UInt8]) -> Read {
        var out = Read()
        let n = tiff.count
        if n < 8 { return out }
        let little: Bool
        if tiff[0] == 0x49 && tiff[1] == 0x49 {
            little = true
        } else if tiff[0] == 0x4D && tiff[1] == 0x4D {
            little = false
        } else {
            return out
        }
        func u16(_ i: Int) -> Int { little ? tiff.u16le(i) : tiff.u16be(i) }
        func u32(_ i: Int) -> Int { little ? tiff.u32le(i) : tiff.u32be(i) }
        if u16(2) != 42 { return out }
        var seen = Set<Int>()
        var todo: [(offset: Int, label: String)] = [(u32(4), "IFD0")]
        var next = 0
        var mainIFDs = 0
        var thumbOff: Int?
        var thumbLen: Int?
        while next < todo.count && seen.count < maxIFDs {
            let (offset, label) = todo[next]
            next += 1
            if seen.contains(offset) || offset < 8 || offset + 2 > n { continue }
            seen.insert(offset)
            let count = u16(offset)
            if count > maxEntries { continue }
            let names = label == "GPS" ? ExifTags.gpsTags : ExifTags.tags
            let mainIFD = label.hasPrefix("IFD")
            for i in 0..<count {
                let pos = offset + 2 + 12 * i
                if pos + 12 > n { break }
                let tag = u16(pos)
                let type = u16(pos + 2)
                let cnt = u32(pos + 4)
                let size = typeSize(type) * cnt
                if size == 0 || size > maxValue { continue }
                let valueAt = size <= 4 ? pos + 8 : u32(pos + 8)
                if valueAt + size > n { continue }
                // Type 13 has no size in the reader, so a pointer stored that way is skipped.
                if (tag == exifIFD || tag == gpsIFD || tag == interopIFD) && type == 4 && cnt == 1 {
                    todo.append((u32(valueAt), tag == exifIFD ? "Exif" : (tag == gpsIFD ? "GPS" : "Interop")))
                    continue
                }
                if mainIFD && label != "IFD0" && (tag == thumbOffset || tag == thumbLength) && (type == 3 || type == 4)
                    && cnt == 1
                {
                    let value = type == 3 ? u16(valueAt) : u32(valueAt)
                    if tag == thumbOffset {
                        thumbOff = value
                    } else {
                        thumbLen = value
                    }
                    continue
                }
                let raw = tiff.slice(valueAt, valueAt + size)
                var name = names[tag] ?? String(tag)
                var text = ""
                if let xp = xpTags[tag], label != "GPS" {
                    name = xp
                    text = utf16(raw, little: true)
                } else if tag == userComment && label != "GPS" {
                    text = decodeUserComment(raw, little: little)
                } else if type == 2 {
                    text = clean(raw.utf8String() ?? raw.latin1String())
                } else if (type == 1 || type == 7) && size >= 8 && looksUTF16(raw) {
                    text = utf16(raw, little: little)
                }
                if !text.isEmpty && readable(text) {
                    out.texts.append(Item(name: name, text: text.pyPrefix(4096), ifd: label, offset: valueAt))
                }
            }
            let nextAt = offset + 2 + 12 * count
            if mainIFD && nextAt + 4 <= n {
                let link = u32(nextAt)
                if link != 0 {
                    mainIFDs += 1
                    todo.append((link, "IFD\(mainIFDs)"))
                }
            }
        }
        if let thumbOff, let thumbLen, thumbLen != 0, thumbOff > 0, thumbOff + thumbLen <= n {
            out.thumbnail = (thumbOff, thumbLen)
        }
        return out
    }

    /// Every EXIF block in a JPEG, PNG, WEBP, or TIFF.
    ///
    /// `spanStart` is where the holding segment or chunk begins, so a caller can
    /// treat the whole block as metadata.
    public static func exifBlocks(_ data: [UInt8], kind: String) -> [Block] {
        var out: [Block] = []
        let n = data.count
        if kind == "tiff" { return [Block(start: 0, end: n, spanStart: 0)] }
        if kind == "jpeg" && data.starts(withBytes: [0xFF, 0xD8]) {
            var i = 2
            while i + 4 <= n && data[i] == 0xFF {
                let marker = data[i + 1]
                if marker == 0xDA || marker == 0xD9 { break }
                let seglen = data.u16be(i + 2)
                if seglen < 2 || i + 2 + seglen > n { break }
                if marker == 0xE1 && data.hasBytes([0x45, 0x78, 0x69, 0x66, 0, 0], at: i + 4) {
                    out.append(Block(start: i + 10, end: i + 2 + seglen, spanStart: i))
                }
                i += 2 + seglen
            }
        } else if kind == "png" && data.starts(withBytes: HuntImage.pngMagic) {
            var pos = 8
            while pos + 8 <= n {
                let length = data.u32be(pos)
                if pos + 12 + length > n { break }
                if data.hasBytes([0x65, 0x58, 0x49, 0x66], at: pos + 4) {
                    out.append(Block(start: pos + 8, end: pos + 8 + length, spanStart: pos))
                }
                if data.hasBytes([0x49, 0x45, 0x4E, 0x44], at: pos + 4) { break }
                pos += 12 + length
            }
        } else if kind == "webp" && data.starts(withBytes: [0x52, 0x49, 0x46, 0x46])
            && data.hasBytes([0x57, 0x45, 0x42, 0x50], at: 8)
        {
            var pos = 12
            while pos + 8 <= n {
                let length = data.u32le(pos + 4)
                if pos + 8 + length > n { break }
                if data.hasBytes([0x45, 0x58, 0x49, 0x46], at: pos) {
                    var start = pos + 8
                    if data.hasBytes([0x45, 0x78, 0x69, 0x66, 0, 0], at: start) { start += 6 }
                    out.append(Block(start: start, end: pos + 8 + length, spanStart: pos))
                }
                pos += 8 + length + (length & 1)
            }
        }
        return out
    }
}

/// Tag names of the reference imaging library (`PIL.ExifTags.TAGS` and `GPSTAGS`).
enum ExifTags {
    static let tags: [Int: String] = [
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

    static let gpsTags: [Int: String] = [
        0: "GPSVersionID", 1: "GPSLatitudeRef", 2: "GPSLatitude", 3: "GPSLongitudeRef", 4: "GPSLongitude",
        5: "GPSAltitudeRef", 6: "GPSAltitude", 7: "GPSTimeStamp", 8: "GPSSatellites", 9: "GPSStatus",
        10: "GPSMeasureMode", 11: "GPSDOP", 12: "GPSSpeedRef", 13: "GPSSpeed", 14: "GPSTrackRef", 15: "GPSTrack",
        16: "GPSImgDirectionRef", 17: "GPSImgDirection", 18: "GPSMapDatum", 19: "GPSDestLatitudeRef",
        20: "GPSDestLatitude", 21: "GPSDestLongitudeRef", 22: "GPSDestLongitude", 23: "GPSDestBearingRef",
        24: "GPSDestBearing", 25: "GPSDestDistanceRef", 26: "GPSDestDistance", 27: "GPSProcessingMethod",
        28: "GPSAreaInformation", 29: "GPSDateStamp", 30: "GPSDifferential", 31: "GPSHPositioningError",
    ]
}

/// Strict Shift JIS decoding with the tables of the Python `shift_jis` codec:
/// ASCII, half-width katakana, and JIS X 0208.
enum ShiftJIS {
    /// Nil when any byte sequence is not assigned.
    static func decode(_ raw: [UInt8]) -> String? {
        var scalars = String.UnicodeScalarView()
        var i = 0
        let n = raw.count
        while i < n {
            let c = Int(raw[i])
            if c < 0x80 {
                scalars.append(Unicode.Scalar(UInt8(c)))
                i += 1
            } else if c >= 0xA1 && c <= 0xDF {
                scalars.append(Unicode.Scalar(UInt32(0xFEC0 + c))!)
                i += 1
            } else if (c >= 0x81 && c <= 0x9F) || (c >= 0xE0 && c <= 0xEA) {
                if i + 1 >= n { return nil }
                let t = Int(raw[i + 1])
                if t < 0x40 || t == 0x7F || t > 0xFC { return nil }
                let row = c < 0xE0 ? c - 0x81 : c - 0xE0 + 31
                let column = t < 0x7F ? t - 0x40 : t - 0x41
                let code = table[row * 188 + column]
                if code == 0 { return nil }
                scalars.append(Unicode.Scalar(UInt32(code))!)
                i += 2
            } else {
                return nil
            }
        }
        return String(scalars)
    }

    static let table: [UInt16] = {
        var out = [UInt16]()
        out.reserveCapacity(packed.utf8.count / 4)
        var value: UInt16 = 0
        var digits = 0
        for c in packed.utf8 {
            let d = c <= 0x39 ? c - 0x30 : c - 0x61 + 10
            value = value << 4 | UInt16(d)
            digits += 1
            if digits == 4 {
                out.append(value)
                value = 0
                digits = 0
            }
        }
        return out
    }()

    /// Code points of the double-byte region, four hex digits each, zero for an unassigned pair.
    /// Rows are lead bytes 0x81-0x9F then 0xE0-0xEA; columns are trail bytes 0x40-0xFC without 0x7F.
    static let packed = """
        300030013002ff0cff0e30fbff1aff1bff1fff01309b309c00b4ff4000a8ff3effe3ff3f30fd30fe309d309e30034edd30053006300730fc\
        20152010ff0fff3c301c2016ff5c2026202520182019201c201dff08ff0930143015ff3bff3dff5bff5d30083009300a300b300c300d300e\
        300f30103011ff0b221200b100d700f7ff1d2260ff1cff1e22662267221e22342642264000b0203220332103ffe5ff0400a200a3ff05ff03\
        ff06ff0aff2000a72606260525cb25cf25ce25c725c625a125a025b325b225bd25bc203b3012219221902191219330130000000000000000\
        00000000000000000000000000002208220b2286228722822283222a2229000000000000000000000000000000002227222800ac21d221d4\
        2200220300000000000000000000000000000000000000000000222022a523122202220722612252226a226b221a223d221d2235222b222c\
        0000000000000000000000000000212b2030266f266d266a2020202100b6000000000000000025ef00000000000000000000000000000000\
        0000000000000000000000000000ff10ff11ff12ff13ff14ff15ff16ff17ff18ff190000000000000000000000000000ff21ff22ff23ff24\
        ff25ff26ff27ff28ff29ff2aff2bff2cff2dff2eff2fff30ff31ff32ff33ff34ff35ff36ff37ff38ff39ff3a000000000000000000000000\
        ff41ff42ff43ff44ff45ff46ff47ff48ff49ff4aff4bff4cff4dff4eff4fff50ff51ff52ff53ff54ff55ff56ff57ff58ff59ff5a00000000\
        00000000304130423043304430453046304730483049304a304b304c304d304e304f3050305130523053305430553056305730583059305a\
        305b305c305d305e305f3060306130623063306430653066306730683069306a306b306c306d306e306f3070307130723073307430753076\
        307730783079307a307b307c307d307e307f3080308130823083308430853086308730883089308a308b308c308d308e308f309030913092\
        30930000000000000000000000000000000000000000000030a130a230a330a430a530a630a730a830a930aa30ab30ac30ad30ae30af30b0\
        30b130b230b330b430b530b630b730b830b930ba30bb30bc30bd30be30bf30c030c130c230c330c430c530c630c730c830c930ca30cb30cc\
        30cd30ce30cf30d030d130d230d330d430d530d630d730d830d930da30db30dc30dd30de30df30e030e130e230e330e430e530e630e730e8\
        30e930ea30eb30ec30ed30ee30ef30f030f130f230f330f430f530f600000000000000000000000000000000039103920393039403950396\
        039703980399039a039b039c039d039e039f03a003a103a303a403a503a603a703a803a90000000000000000000000000000000003b103b2\
        03b303b403b503b603b703b803b903ba03bb03bc03bd03be03bf03c003c103c303c403c503c603c703c803c9000000000000000000000000\
        0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000\
        000000000000000004100411041204130414041504010416041704180419041a041b041c041d041e041f0420042104220423042404250426\
        042704280429042a042b042c042d042e042f0000000000000000000000000000000000000000000000000000000000000430043104320433\
        0434043504510436043704380439043a043b043c043d043e043f0440044104420443044404450446044704480449044a044b044c044d044e\
        044f000000000000000000000000000000000000000000000000000025002502250c251025182514251c252c25242534253c25012503250f\
        2513251b251725232533252b253b254b2520252f25282537253f251d25302525253825420000000000000000000000000000000000000000\
        0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000\
        0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000\
        0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000\
        0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000\
        0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000\
        0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000\
        0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000\
        0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000\
        0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000\
        0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000\
        0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000\
        0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000\
        0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000\
        0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000\
        0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000\
        0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000\
        0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000\
        0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000\
        0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000\
        0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000\
        0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000\
        0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000\
        0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000\
        0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000\
        0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000\
        00000000000000000000000000000000000000004e9c55165a03963f54c0611b632859f690228475831c7a5060aa63e16e2565ed846682a6\
        9bf56893572765a162715b9b59d0867b98f47d627dbe9b8e62167c9f88b75b895eb563096697684895c7978d674f4ee54f0a4f4d4f9d5049\
        56f2593759d45a015c0960df610f61706613690570ba754f757079fb7dad7def80c3840e88638b029055907a533b4e954ea557df80b290c1\
        78ef4e0058f16ea290387a328328828b9c2f5141537054bd54e156e059fb5f1598f26deb80e4852d9662967096a097fb540b53f35b8770cf\
        7fbd8fc296e8536f9d5c7aba4e11789381fc6e26561855046b1d851a9c3b59e553a96d6674dc958f56424e91904b96f2834f990c53e155b6\
        5b305f71662066f368046c386cf36d29745b76c87a4e983482f1885b8a6092ed6db275ab76ca99c560a68b018d8a95b2698e53ad51865712\
        583059445bb45ef6602863a963f46cbf6f14708e7114715971d5733f7e01827682d185979060925b9d1b586965bc6c5a752551f9592e5965\
        5f805fdc62bc65fa6a2a6b276bb4738b7fc189569d2c9d0e9ec45ca16c96837b51045c4b61b681c6687672614e594ffa537860696e297a4f\
        97f34e0b53164eee4f554f3d4fa14f7352a053ef5609590f5ac15bb65be179d16687679c67b66b4c6cb3706b73c2798d79be7a3c7b8782b1\
        82db8304837783ef83d387668ab256298ca88fe6904e971e868a4fc45ce862117259753b81e582bd86fe8cc096c5991399d54ecb4f1a89e3\
        56de584a58ca5efb5feb602a6094606261d0621262d065399b41666668b06d777070754c76867d7582a587f9958b968e8c9d51f152be5916\
        54b35bb35d16616869826daf788d84cb88578a7293a79ab86d6c99a886d957a367ff86ce920e5283568754045ed362e164b9683c68386bbb\
        737278ba7a6b899a89d28d6b8f0390ed95a3969497695b665cb3697d984d984e639b7b206a2b6a7f68b69c0d6f5f5272559d607062ec6d3b\
        6e076ed1845b89108f444e149c3953f6691b6a3a9784682a515c7ac384b291dc938c565b9d286822830584317ca5520882c574e64e7e4f83\
        51a05bd2520a52d852e75dfb559a582a59e65b8c5b985bdb5e725e7960a3611f616361be63db656267d1685368fa6b3e6b536c576f226f97\
        6f4574b0751876e3770b7aff7ba17c217de97f367ff0809d8266839e89b38acc8cab908494519593959195a2966597d3992882184e38542b\
        5cb85dcc73a9764c773c5ca97feb8d0b96c19811985498584f014f0e5371559c566857fa59475b095bc45c905e0c5e7e5fcc63ee673a65d7\
        65e2671f68cb68c46a5f5e306bc56c176c7d757f79485b637a007d005fbd898f8a188cb48d778ecc8f1d98e29a0e9b3c4e80507d51005993\
        5b9c622f628064ec6b3a72a0759179477fa987fb8abc8b7063ac83ca97a05409540355ab68546a588a70782767759ecd53745ba2811a8650\
        90064e184e454ec74f1153ca54385bae5f1360256551673d6c426c726ce3707874037a767aae7b087d1a7cfe7d6665e7725b53bb5c455de8\
        62d262e063196e20865a8a318ddd92f86f0179a69b5a4ea84eab4eac4f9b4fa050d151477af6517151f653545321537f53eb55ac58835ce1\
        5f375f4a602f6050606d631f65596a4b6cc172c272ed77ef80f881058208854e90f793e197ff99579a5a4ef051dd5c2d6681696d5c4066f2\
        6975738968507c8150c552e457475dfe932665a46b236b3d7434798179bd7b4b7dca82b983cc887f895f8b398fd191d1541f92804e5d5036\
        53e5533a72d7739677e982e68eaf99c699c899d25177611a865e55b07a7a50765bd3904796854e326adb91e75c515c4863987a9f6c939774\
        8f617aaa718a96887c8268177e706851936c52f2541b85ab8a137fa48ecd90e15366888879414fc250be521151445553572d73ea578b5951\
        5f625f8460756176616761a963b2643a656c666f68426e1375667a3d7cfb7d4c7d997e4b7f6b830e834a86cd8a088a638b668efd981a9d8f\
        82b88fce9be85287621f64836fc09699684150916b206c7a6f547a747d5088408a2367084ef6503950265065517c5238526355a7570f5805\
        5acc5efa61b261f862f36372691c6a29727d72ac732e7814786f7d79770c80a9898b8b198ce28ed290639375967a98559a139e785143539f\
        53b35e7b5f266e1b6e90738473fe7d4382378a008afa96504e4e500b53e4547c56fa59d15b645df15eab5f276238654567af6e5672d07cca\
        88b480a180e183f0864e8a878de8923796c798679f134e944e924f0d53485449543e5a2f5f8c5fa1609f68a76a8e745a78818a9e8aa48b77\
        91904e5e9bc94ea44f7c4faf501950165149516c529f52b952fe539a53e35411540e5589575157a2597d5b545b5d5b8f5de55de75df75e78\
        5e835e9a5eb75f186052614c629762d863a7653b6602664366f4676d6821689769cb6c5f6d2a6d696e2f6e9d75327687786c7a3f7ce07d05\
        7d187d5e7db18015800380af80b18154818f822a8352884c88618b1b8ca28cfc90ca91759271783f92fc95a4964d980599999ad89d3b525b\
        52ab53f7540858d562f76fe08c6a8f5f9eb9514b523b544a56fd7a4091779d609ed273446f09817075115ffd60da9aa872db8fbc6b649803\
        4eca56f0576458be5a5a606861c7660f6606683968b16df775d57d3a826e9b424e9b4f5053c955065d6f5de65dee67fb6c99747378028a50\
        939688df57505ea7632b50b550ac518d670054c9585e59bb5bb05f69624d63a1683d6b736e08707d91c7728078157826796d658e7d3083dc\
        88c18f09969b5264572867507f6a8ca151b45742962a583a698a80b454b25d0e57fc78959dfa4f5c524a548b643e6628671467f57a847b56\
        7d22932f685c9bad7b395319518a52375bdf62f664ae64e6672d6bba85a996d176909bd6634c93069bab76bf66524e09509853c25c7160e8\
        64926563685f71e673ca75237b977e8286958b838cdb9178991065ac66ab6b8b4ed54ed44f3a4f7f523a53f853f255e356db58eb59cb59c9\
        59ff5b505c4d5e025e2b5fd7601d6307652f5b5c65af65bd65e8679d6b626b7b6c0f7345794979c17cf87d197d2b80a2810281f389968a5e\
        8a698a668a8c8aee8cc78cdc96cc98fc6b6f4e8b4f3c4f8d51505b575bfa6148630166426b216ecb6cbb723e74bd75d478c1793a800c8033\
        81ea84948f9e6c509e7f5f0f8b589d2b7afa8ef85b8d96eb4e0353f157f759315ac95ba460896e7f6f0675be8cea5b9f85007be0507267f4\
        829d5c61854a7e1e820e51995c0463688d66659c716e793e7d1780058b1d8eca906e86c790aa501f52fa5c3a6753707c7235914c91c8932b\
        82e55bc25f3160f94e3b53d65b88624b67316b8a72e973e07a2e816b8da391529996511253d7546a5bff63886a397dac970056da53ce5468\
        5b975c315dde4fee610162fe6d3279c079cb7d427e4d7fd281ed821f8490884689728b908e748f2f9031914b916c96c6919c4ec04f4f5145\
        53415f93620e67d46c416e0b73637e2691cd928353d459195bbf6dd1795d7e2e7c9b587e719f51fa88538ff04fca5cfb662577ac7ae3821c\
        99ff51c65faa65ec696f6b896df36e966f6476fe7d145de190759187980651e6521d6240669166d96e1a5eb67dd27f7266f885af85f78af8\
        52a953d959735e8f5f90605592e4966450b7511f52dd5320534753ec54e8554655315617596859be5a3c5bb55c065c0f5c115c1a5e845e8a\
        5ee05f70627f628462db638c63776607660c662d6676677e68a26a1f6a356cbc6d886e096e58713c7126716775c77701785d7901796579f0\
        7ae07b117ca77d39809683d6848b8549885d88f38a1f8a3c8a548a738c618cde91a49266937e9418969c97984e0a4e084e1e4e5751975270\
        57ce583458cc5b225e3860c564fe676167566d4472b675737a6384b88b7291b89320563157f498fe62ed690d6b9671ed7e548077827289e6\
        98df87558fb15c3b4f384fe14fb555075a205bdd5be95fc3614e632f65b0664b68ee699b6d786df1753375b9771f795e79e67d3381e382af\
        85aa89aa8a3a8eab8f9b903291dd97074eba4ec15203587558ec5c0b751a5c3d814e8a0a8fc59663976d7b258acf9808916256f353a89017\
        543957825e2563a86c34708a77617c8b7fe088709042915493109318968f745e9ac45d075d69657067a28da896db636e6749691983c59817\
        96c088fe6f84647a5bf84e16702c755d662f51c4523652e259d35f8160276210653f6574661f667468f268166b636e057272751f76db7cbe\
        805658f088fd897f8aa08a938acb901d91929752975965897a0e810696bb5e2d60dc621a65a56614679077f37a4d7c4d7e3e810a8cac8d64\
        8de18e5f78a9520762d963a5644262988a2d7a837bc08aac96ea7d76820c87494ed95148534353605ba35c025c165ddd6226624764b06813\
        68346cc96d456d1767d36f5c714e717d65cb7a7f7bad7dda7e4a7fa8817a821b823985a68a6e8cce8df59078907792ad929195839bae524d\
        55846f387136516879857e5581b37cce564c58515ca863aa66fe66fd695a72d9758f758e790e795679df7c977d207d4486078a34963b9061\
        9f2050e7527553cc53e2500955aa58ee594f723d5b8b5c64531d60e360f3635c6383633f63bb64cd65e966f95de369cd69fd6f1571e54e89\
        75e976f87a937cdf7dcf7d9c806183498358846c84bc85fb88c58d709001906d9397971c9a1250cf5897618e81d385358d0890204fc35074\
        52475373606f6349675f6e2c8db3901f4fd75c5e8cca65cf7d9a53528896517663c35b585b6b5c0a640d6751905c4ed6591a592a6c708a51\
        553e581559a560f0625367c182356955964099c49a284f5358065bfe80105cb15e2f5f856020614b623466ff6cf06ede80ce817f82d4888b\
        8cb89000902e968a9edb9bdb4ee353f059277b2c918d984c9df96edd7027535355445b856258629e62d36ca26fef74228a1794386fc18afe\
        833851e786f853ea53e94f4690548fb0596a81315dfd7aea8fbf68da8c3772f89c486a3d8ab04e3953585606576662c563a265e66b4e6de1\
        6e5b70ad77ed7aef7baa7dbb803d80c686cb8a95935b56e358c75f3e65ad66966a806bb575378ac7502477e557305f1b6065667a6c6075f4\
        7a1a7f6e81f48718904599b37bc9755c7af97b5184c4901079e97a9283365ae177404e2d4ef25b995fe062bd663c67f16ce8866b88778a3b\
        914e92f399d06a177026732a82e784578caf4e01514651cb558b5bf55e165e335e815f145f355f6b5fb461f2631166a2671d6f6e7252753a\
        773a80748139817887768abf8adc8d858df3929a957798029ce552c5635776f467156c8873cd8cc393ae96736d25589c690e69cc8ffd939a\
        75db901a585a680263b469fb4f436f2c67d88fbb85267db49354693f6f70576a58f75b2c7d2c722a540a91e39db44ead4f4e505c50755243\
        8c9e544858245b9a5e1d5e955ead5ef75f1f608c62b5633a63d068af6c407887798e7a0b7de082478a028ae68e44901390b8912d91d89f0e\
        6ce5645864e265756ef476847b1b906993d16eba54f25fb964a48f4d8fed92445178586b59295c555e976dfb7e8f751c8cbc8ee2985b70b9\
        4f1d6bbf6fb1753096fb514e54105835585759ac5c605f926597675c6e21767b83df8ced901490fd934d7825783a52aa5ea6571f59746012\
        5012515a51ac51cd520055105854585859575b955cf65d8b60bc6295642d6771684368bc68df76d76dd86e6f6d9b706f71c85f5375d87977\
        7b497b547b527cd67d7152308463856985e48a0e8b048c468e0f9003900f94199676982d9a3095d850cd52d5540c58025c0e61a7649e6d1e\
        77b37ae580f48404905392855ce09d07533f5f975fb36d9c7279776379bf7be46bd272ec8aad68036a6151f87a8169345c4a9cf682eb5bc5\
        9149701e56785c6f60c765666c8c8c5a90419813545166c7920d594890a351854e4d51ea85998b0e7058637a934b696299b47e0475775357\
        69608edf96e36c5d4e8c5c3c5f108fe953028cd1808986795eff65e54e73516559825c3f97ee4efb598a5fcd8a8d6fe179b079625be78471\
        732b71b15e745ff5637b649a71c37c984e435efc4e4b57dc56a260a96fc37d0d80fd813381bf8fb2899786a45df4628a64ad898767776ce2\
        6d3e743678345a467f7582ad99ac4ff35ec362dd63926557676f76c3724c80cc80ba8f29914d500d57f95a9268856973716472fd8cb758f2\
        8ce0966a9019877f79e477e784294f2f5265535a62cd67cf6cca767d7b947c95823685848feb66dd6f2072067e1b83ab99c19ea651fd7bb1\
        78727bb880877b486ae85e61808c75517560516b92626e8c767a91979aea4f107f70629c7b4f95a59ce9567a585986e496bc4f345224534a\
        53cd53db5e06642c6591677f6c3e6c4e724872af73ed75547e41822c85e98ca97bc491c67169981298ef633d6669756a76e478d0854386ee\
        532a5351542659835e875f7c60b26249627962ab65906bd46ccc75b276ae789179d87dcb7f7780a588ab8ab98cbb907f975e98db6a0b7c38\
        50995c3e5fae67876bd8743577097f8e9f3b67ca7a175339758b9aed5f66819d83f180985f3c5fc575627b46903c686759eb5a9b7d10767e\
        8b2c4ff55f6a6a196c376f0274e2796888688a558c795edf63cf75c579d282d7932892f2849c86ed9c2d54c15f6c658c6d5c70158ca78cd3\
        983b654f74f64e0d4ed857e0592b5a665bcc51a85e035e9c60166276657765a7666e6d6e72367b268150819a82998b5c8ca08ce68d74961c\
        96444fae64ab6b66821e8461856a90e85c01695398a8847a85574f0f526f5fa95e45670d798f8179890789866df55f1762556cb84ecf7269\
        9b925206543b567458b361a4626e711a596e7c897cde7d1b96f06587805e4e194f75517558405e635e735f0a67c44e26853d9589965b7c73\
        980150fb58c1765678a7522577a585117b86504f590972477bc77de88fba8fd4904d4fbf52c95a295f0197ad4fdd821792ea570363556b69\
        752b88dc8f147a4252df58936155620a66ae6bcd7c3f83e950234ff853055446583159495b9d5cf05cef5d295e9662b16367653e65b9670b\
        6cd56ce170f978327e2b80de82b3840c84ec870289128a2a8c4a90a692d298fd9cf39d6c4e4f4ea1508d5256574a59a85e3d5fd85fd9623f\
        66b4671b67d068d251927d2180aa81a88b008c8c8cbf927e96325420982c531750d5535c58a864b26734726777667a4691e652c36ca16b86\
        58005e4c5954672c7ffb51e176c6646978e89b549ebb57cb59b96627679a6bce54e969d95e55819c67959baa67fe9c52685d4ea64fe353c8\
        62b9672b6cab8fc44fad7e6d9ebf4e0761626e806f2b85135473672a9b455df37b955cac5bc6871c6e4a84d17a14810859997c8d6c117720\
        52d959227121725f77db97279d61690b5a7f5a1851a5540d547d660e76df8ff792989cf459ea725d6ec5514d68c97dbf7dec97629eba6478\
        6a21830259845b5f6bdb731b76f27db280178499513267289ed976ee676252ff99055c24623b7c7e8cb0554f60b67d0b958053014e5f51b6\
        591c723a803691ce5f2577e253845f797d0485ac8a338e8d975667f385ae9453610961086cb976528aed8f38552f4f51512a52c753cb5ba5\
        5e7d60a0618263d6670967da6e676d8c733673377531795088d58a98904a909190f596c4878d59154e884f594e0e8a898f3f981050ad5e7c\
        59965bb95eb863da63fa64c166dc694a69d86d0b6eb6719475287aaf7f8a8000844984c989818b218e0a9065967d990a617e62916b326c83\
        6d747fcc7ffc6dc07f8587ba88f8676583b1983c96f76d1b7d61843d916a4e7153755d506b046feb85cd862d89a75229540f5c65674e68a8\
        7406748375e288cf88e191cc96e296785f8b73877acb844e63a0756552896d416e9c74097559786b7c9296867adc9f8d4fb6616e65c5865c\
        4e864eae50da4e2151cc5bee659968816dbc731f764277ad7a1c7ce7826f8ad2907c91cf96759818529b7dd1502b539867976dcb71d07433\
        81e88f2a96a39c579e9f746058416d997d2f985e4ee44f364f8b51b752b15dba601c73b2793c82d3923496b796f6970a9e979f6266a66b74\
        521752a370c888c25ec9604b61906f2371497c3e7df4806f84ee9023932c54429b6f6ad370898cc28def973252b45a415eca5f046717697c\
        69946d6a6f0f726272fc7bed8001807e874b90ce516d9e937984808b93328ad6502d548c8a716b6a8cc4810760d167a09df24e994e989c10\
        8a6b85c1856869006e7e78978155000000000000000000000000000000000000000000000000000000000000000000000000000000000000\
        00000000000000000000000000000000000000000000000000000000000000000000000000000000000000005f0c4e104e154e2a4e314e36\
        4e3c4e3f4e424e564e584e824e858c6b4e8a82125f0d4e8e4e9e4e9f4ea04ea24eb04eb34eb64ece4ecd4ec44ec64ec24ed74ede4eed4edf\
        4ef74f094f5a4f304f5b4f5d4f574f474f764f884f8f4f984f7b4f694f704f914f6f4f864f9651184fd44fdf4fce4fd84fdb4fd14fda4fd0\
        4fe44fe5501a50285014502a502550054f1c4ff650215029502c4ffe4fef50115006504350476703505550505048505a5056506c50785080\
        509a508550b450b250c950ca50b350c250d650de50e550ed50e350ee50f950f5510951015102511651155114511a5121513a5137513c513b\
        513f51405152514c515451627af85169516a516e5180518256d8518c5189518f519151935195519651a451a651a251a951aa51ab51b351b1\
        51b251b051b551bd51c551c951db51e0865551e951ed51f051f551fe5204520b5214520e5227522a522e52335239524f5244524b524c525e\
        5254526a527452695273527f527d528d529452925271528852918fa88fa752ac52ad52bc52b552c152cd52d752de52e352e698ed52e052f3\
        52f552f852f9530653087538530d5310530f5315531a5323532f5331533353385340534653454e175349534d51d6535e5369536e5918537b\
        53775382539653a053a653a553ae53b053b653c37c1296d953df66fc71ee53ee53e853ed53fa5401543d5440542c542d543c542e54365429\
        541d544e548f5475548e545f5471547754705492547b5480547654845490548654c754a254b854a554ac54c454c854a854ab54c254a454be\
        54bc54d854e554e6550f551454fd54ee54ed54fa54e2553955405563554c552e555c55455556555755385533555d5599558054af558a559f\
        557b557e5598559e55ae557c558355a9558755a855da55c555df55c455dc55e455d4561455f7561655fe55fd561b55f9564e565071df5634\
        563656325638566b5664562f566c566a56865680568a56a05694568f56a556ae56b656b456c256bc56c156c356c056c856ce56d156d356d7\
        56ee56f9570056ff570457095708570b570d57135718571655c7571c572657375738574e573b5740574f576957c057885761577f57895793\
        57a057b357a457aa57b057c357c657d457d257d3580a57d657e3580b5819581d587258215862584b58706bc05852583d5879588558b9589f\
        58ab58ba58de58bb58b858ae58c558d358d158d758d958d858e558dc58e458df58ef58fa58f958fb58fc58fd5902590a5910591b68a65925\
        592c592d59325938593e7ad259555950594e595a5958596259605967596c596959785981599d4f5e4fab59a359b259c659e859dc598d59d9\
        59da5a255a1f5a115a1c5a095a1a5a405a6c5a495a355a365a625a6a5a9a5abc5abe5acb5ac25abd5ae35ad75ae65ae95ad65afa5afb5b0c\
        5b0b5b165b325ad05b2a5b365b3e5b435b455b405b515b555b5a5b5b5b655b695b705b735b755b7865885b7a5b805b835ba65bb85bc35bc7\
        5bc95bd45bd05be45be65be25bde5be55beb5bf05bf65bf35c055c075c085c0d5c135c205c225c285c385c395c415c465c4e5c535c505c4f\
        5b715c6c5c6e4e625c765c795c8c5c915c94599b5cab5cbb5cb65cbc5cb75cc55cbe5cc75cd95ce95cfd5cfa5ced5d8c5cea5d0b5d155d17\
        5d5c5d1f5d1b5d115d145d225d1a5d195d185d4c5d525d4e5d4b5d6c5d735d765d875d845d825da25d9d5dac5dae5dbd5d905db75dbc5dc9\
        5dcd5dd35dd25dd65ddb5deb5df25df55e0b5e1a5e195e115e1b5e365e375e445e435e405e4e5e575e545e5f5e625e645e475e755e765e7a\
        9ebc5e7f5ea05ec15ec25ec85ed05ecf5ed65ee35edd5eda5edb5ee25ee15ee85ee95eec5ef15ef35ef05ef45ef85efe5f035f095f5d5f5c\
        5f0b5f115f165f295f2d5f385f415f485f4c5f4e5f2f5f515f565f575f595f615f6d5f735f775f835f825f7f5f8a5f885f915f875f9e5f99\
        5f985fa05fa85fad5fbc5fd65ffb5fe45ff85ff15fdd60b35fff60216060601960106029600e6031601b6015602b6026600f603a605a6041\
        606a6077605f604a6046604d6063604360646042606c606b60596081608d60e76083609a6084609b60966097609260a7608b60e160b860e0\
        60d360b45ff060bd60c660b560d8614d6115610660f660f7610060f460fa6103612160fb60f1610d610e6147613e61286127614a613f613c\
        612c6134613d614261446173617761586159615a616b6174616f61656171615f615d6153617561996196618761ac6194619a618a619161ab\
        61ae61cc61ca61c961f761c861c361c661ba61cb7f7961cd61e661e361f661fa61f461ff61fd61fc61fe620062086209620d620c6214621b\
        621e6221622a622e6230623262336241624e625e6263625b62606268627c62826289627e62926293629662d46283629462d762d162bb62cf\
        62ff62c664d462c862dc62cc62ca62c262c7629b62c9630c62ee62f163276302630862ef62f56350633e634d641c634f6396638e638063ab\
        637663a3638f6389639f63b5636b636963be63e963c063c663e363c963d263f663c4641664346406641364266436651d64176428640f6467\
        646f6476644e652a6495649364a564a9648864bc64da64d264c564c764bb64d864c264f164e7820964e064e162ac64e364ef652c64f664f4\
        64f264fa650064fd6518651c650565246523652b65346535653765366538754b654865566555654d6558655e655d65726578658265838b8a\
        659b659f65ab65b765c365c665c165c465cc65d265db65d965e065e165f16772660a660365fb6773663566366634661c664f664466496641\
        665e665d666466676668665f6662667066836688668e668966846698669d66c166b966c966be66bc66c466b866d666da66e0663f66e666e9\
        66f066f566f7670f6716671e672667279738672e673f67366741673867376746675e67606759676367646789677067a9677c676a678c678b\
        67a667a1678567b767ef67b467ec67b367e967b867e467de67dd67e267ee67b967ce67c667e76a9c681e684668296840684d6832684e68b3\
        682b685968636877687f689f688f68ad6894689d689b68836aae68b9687468b568a068ba690f688d687e690168ca690868d86922692668e1\
        690c68cd68d468e768d569366912690468d768e3692568f968e068ef6928692a691a6923692168c669796977695c6978696b6954697e696e\
        69396974693d695969306961695e695d6981696a69b269ae69d069bf69c169d369be69ce5be869ca69dd69bb69c369a76a2e699169a0699c\
        699569b469de69e86a026a1b69ff6b0a69f969f269e76a0569b16a1e69ed6a1469eb6a0a6a126ac16a236a136a446a0c6a726a366a786a47\
        6a626a596a666a486a386a226a906a8d6aa06a846aa26aa36a9786176abb6ac36ac26ab86ab36aac6ade6ad16adf6aaa6ada6aea6afb6b05\
        86166afa6b126b169b316b1f6b386b3776dc6b3998ee6b476b436b496b506b596b546b5b6b5f6b616b786b796b7f6b806b846b836b8d6b98\
        6b956b9e6ba46baa6bab6baf6bb26bb16bb36bb76bbc6bc66bcb6bd36bdf6bec6beb6bf36bef9ebe6c086c136c146c1b6c246c236c5e6c55\
        6c626c6a6c826c8d6c9a6c816c9b6c7e6c686c736c926c906cc46cf16cd36cbd6cd76cc56cdd6cae6cb16cbe6cba6cdb6cef6cd96cea6d1f\
        884d6d366d2b6d3d6d386d196d356d336d126d0c6d636d936d646d5a6d796d596d8e6d956fe46d856df96e156e0a6db56dc76de66db86dc6\
        6dec6dde6dcc6de86dd26dc56dfa6dd96de46dd56dea6dee6e2d6e6e6e2e6e196e726e5f6e3e6e236e6b6e2b6e766e4d6e1f6e436e3a6e4e\
        6e246eff6e1d6e386e826eaa6e986ec96eb76ed36ebd6eaf6ec46eb26ed46ed56e8f6ea56ec26e9f6f416f11704c6eec6ef86efe6f3f6ef2\
        6f316eef6f326ecc6f3e6f136ef76f866f7a6f786f816f806f6f6f5b6ff36f6d6f826f7c6f586f8e6f916fc26f666fb36fa36fa16fa46fb9\
        6fc66faa6fdf6fd56fec6fd46fd86ff16fee6fdb7009700b6ffa70117001700f6ffe701b701a6f74701d7018701f7030703e703270517063\
        7099709270af70f170ac70b870b370ae70df70cb70dd70d9710970fd711c711971657155718871667162714c7156716c718f71fb71847195\
        71a871ac71d771b971be71d271c971d471ce71e071ec71e771f571fc71f971ff720d7210721b7228722d722c72307232723b723c723f7240\
        7246724b72587274727e7282728172877292729672a272a772b972b272c372c672c472ce72d272e272e072e172f972f7500f7317730a731c\
        7316731d7334732f73297325733e734e734f9ed87357736a7368737073787375737b737a73c873b373ce73bb73c073e573ee73de74a27405\
        746f742573f87432743a7455743f745f74597441745c746974707463746a7476747e748b749e74a774ca74cf74d473f174e074e374e774e9\
        74ee74f274f074f174f874f7750475037505750c750e750d75157513751e7526752c753c7544754d754a7549755b7546755a756975647567\
        756b756d75787576758675877574758a758975827594759a759d75a575a375c275b375c375b575bd75b875bc75b175cd75ca75d275d975e3\
        75de75fe75ff75fc760175f075fa75f275f3760b760d7609761f7627762076217622762476347630763b764776487646765c765876617662\
        76687669766a7667766c7670767276767678767c768076837688768b768e769676937699769a76b076b476b876b976ba76c276cd76d676d2\
        76de76e176e576e776ea862f76fb77087707770477297724771e77257726771b773777387747775a7768776b775b7765777f777e7779778e\
        778b779177a0779e77b077b677b977bf77bc77bd77bb77c777cd77d777da77dc77e377ee77fc780c781279267820792a7845788e78747886\
        787c789a788c78a378b578aa78af78d178c678cb78d478be78bc78c578ca78ec78e778da78fd78f47907791279117919792c792b79407960\
        7957795f795a79557953797a797f798a799d79a79f4b79aa79ae79b379b979ba79c979d579e779ec79e179e37a087a0d7a187a197a207a1f\
        79807a317a3b7a3e7a377a437a577a497a617a627a699f9d7a707a797a7d7a887a977a957a987a967aa97ac87ab07ab67ac57ac47abf9083\
        7ac77aca7acd7acf7ad57ad37ad97ada7add7ae17ae27ae67aed7af07b027b0f7b0a7b067b337b187b197b1e7b357b287b367b507b7a7b04\
        7b4d7b0b7b4c7b457b757b657b747b677b707b717b6c7b6e7b9d7b987b9f7b8d7b9c7b9a7b8b7b927b8f7b5d7b997bcb7bc17bcc7bcf7bb4\
        7bc67bdd7be97c117c147be67be57c607c007c077c137bf37bf77c177c0d7bf67c237c277c2a7c1f7c377c2b7c3d7c4c7c437c547c4f7c40\
        7c507c587c5f7c647c567c657c6c7c757c837c907ca47cad7ca27cab7ca17ca87cb37cb27cb17cae7cb97cbd7cc07cc57cc27cd87cd27cdc\
        7ce29b3b7cef7cf27cf47cf67cfa7d067d027d1c7d157d0a7d457d4b7d2e7d327d3f7d357d467d737d567d4e7d727d687d6e7d4f7d637d93\
        7d897d5b7d8f7d7d7d9b7dba7dae7da37db57dc77dbd7dab7e3d7da27daf7ddc7db87d9f7db07dd87ddd7de47dde7dfb7df27de17e057e0a\
        7e237e217e127e317e1f7e097e0b7e227e467e667e3b7e357e397e437e377e327e3a7e677e5d7e567e5e7e597e5a7e797e6a7e697e7c7e7b\
        7e837dd57e7d8fae7e7f7e887e897e8c7e927e907e937e947e967e8e7e9b7e9c7f387f3a7f457f4c7f4d7f4e7f507f517f557f547f587f5f\
        7f607f687f697f677f787f827f867f837f887f877f8c7f947f9e7f9d7f9a7fa37faf7fb27fb97fae7fb67fb88b717fc57fc67fca7fd57fd4\
        7fe17fe67fe97ff37ff998dc80068004800b801280188019801c80218028803f803b804a804680528058805a805f80628068807380728070\
        80768079807d807f808480868085809b8093809a80ad519080ac80db80e580d980dd80c480da80d6810980ef80f1811b81298123812f814b\
        968b8146813e8153815180fc8171816e81658166817481838188818a8180818281a0819581a481a3815f819381a981b081b581be81b881bd\
        81c081c281ba81c981cd81d181d981d881c881da81df81e081e781fa81fb81fe8201820282058207820a820d821082168229822b82388233\
        824082598258825d825a825f826482628268826a826b822e827182778278827e828d829282ab829f82bb82ac82e182e382df82d282f482f3\
        82fa8393830382fb82f982de830682dc830982d9833583348316833283318340833983508345832f832b831783188385839a83aa839f83a2\
        83968323838e8387838a837c83b58373837583a0838983a883f4841383eb83ce83fd840383d8840b83c183f7840783e083f2840d84228420\
        83bd8438850683fb846d842a843c855a84848477846b84ad846e848284698446842c846f8479843584ca846284b984bf849f84d984cd84bb\
        84da84d084c184c684d684a1852184ff84f485178518852c851f8515851484fc854085638558854885418602854b8555858085a485888591\
        858a85a8856d8594859b85ea8587859c8577857e859085c985ba85cf85b985d085d585dd85e585dc85f9860a8613860b85fe85fa86068622\
        861a8630863f864d4e558654865f86678671869386a386a986aa868b868c86b686af86c486c686b086c9882386ab86d486de86e986ec86df\
        86db86ef8712870687088700870386fb87118709870d86f9870a8734873f8737873b87258729871a8760875f8778874c874e877487578768\
        876e875987538763876a880587a2879f878287af87cb87bd87c087d096d687ab87c487b387c787c687bb87ef87f287e0880f880d87fe87f6\
        87f7880e87d2881188168815882288218831883688398827883b8844884288528859885e8862886b8881887e889e8875887d88b588728882\
        8897889288ae889988a2888d88a488b088bf88b188c388c488d488d888d988dd88f9890288fc88f488e888f28904890c890a89138943891e\
        8925892a892b89418944893b89368938894c891d8960895e89668964896d896a896f89748977897e89838988898a8993899889a189a989a6\
        89ac89af89b289ba89bd89bf89c089da89dc89dd89e789f489f88a038a168a108a0c8a1b8a1d8a258a368a418a5b8a528a468a488a7c8a6d\
        8a6c8a628a858a828a848aa88aa18a918aa58aa68a9a8aa38ac48acd8ac28ada8aeb8af38ae78ae48af18b148ae08ae28af78ade8adb8b0c\
        8b078b1a8ae18b168b108b178b208b3397ab8b268b2b8b3e8b288b418b4c8b4f8b4e8b498b568b5b8b5a8b6b8b5f8b6c8b6f8b748b7d8b80\
        8b8c8b8e8b928b938b968b998b9a8c3a8c418c3f8c488c4c8c4e8c508c558c628c6c8c788c7a8c828c898c858c8a8c8d8c8e8c948c7c8c98\
        621d8cad8caa8cbd8cb28cb38cae8cb68cc88cc18ce48ce38cda8cfd8cfa8cfb8d048d058d0a8d078d0f8d0d8d109f4e8d138ccd8d148d16\
        8d678d6d8d718d738d818d998dc28dbe8dba8dcf8dda8dd68dcc8ddb8dcb8dea8deb8ddf8de38dfc8e088e098dff8e1d8e1e8e108e1f8e42\
        8e358e308e348e4a8e478e498e4c8e508e488e598e648e608e2a8e638e558e768e728e7c8e818e878e858e848e8b8e8a8e938e918e948e99\
        8eaa8ea18eac8eb08ec68eb18ebe8ec58ec88ecb8edb8ee38efc8efb8eeb8efe8f0a8f058f158f128f198f138f1c8f1f8f1b8f0c8f268f33\
        8f3b8f398f458f428f3e8f4c8f498f468f4e8f578f5c8f628f638f648f9c8f9f8fa38fad8faf8fb78fda8fe58fe28fea8fef90878ff49005\
        8ff98ffa901190159021900d901e9016900b90279036903590398ff8904f905090519052900e9049903e90569058905e9068906f907696a8\
        90729082907d90819080908a9089908f90a890af90b190b590e290e4624890db91029112911991329130914a915691589163916591699173\
        9172918b9189918291a291ab91af91aa91b591b491ba91c091c191c991cb91d091d691df91e191db91fc91f591f6921e91ff9214922c9215\
        9211925e925792459249926492489295923f924b9250929c92969293929b925a92cf92b992b792e9930f92fa9344932e93199322931a9323\
        933a9335933b935c9360937c936e935693b093ac93ad939493b993d693d793e893e593d893c393dd93d093c893e4941a9414941394039407\
        94109436942b94359421943a944194529444945b94609462945e946a9229947094759477947d945a947c947e9481947f95829587958a9594\
        95969598959995a095a895a795ad95bc95bb95b995be95ca6ff695c395cd95cc95d595d495d695dc95e195e595e296219628962e962f9642\
        964c964f964b9677965c965e965d965f96669672966c968d96989695969796aa96a796b196b296b096b496b696b896b996ce96cb96c996cd\
        894d96dc970d96d596f99704970697089713970e9711970f971697199724972a97309739973d973e97449746974897429749975c97609764\
        9766976852d2976b977197799785977c9781977a9786978b978f9790979c97a897a697a397b397b497c397c697c897cb97dc97ed9f4f97f2\
        7adf97f697f5980f980c9838982498219837983d9846984f984b986b986f987098719874987398aa98af98b198b698c498c398c698e998eb\
        990399099912991499189921991d991e99249920992c992e993d993e9942994999459950994b99519952994c99559997999899a599ad99ae\
        99bc99df99db99dd99d899d199ed99ee99f199f299fb99f89a019a0f9a0599e29a199a2b9a379a459a429a409a439a3e9a559a4d9a5b9a57\
        9a5f9a629a659a649a699a6b9a6a9aad9ab09abc9ac09acf9ad19ad39ad49ade9adf9ae29ae39ae69aef9aeb9aee9af49af19af79afb9b06\
        9b189b1a9b1f9b229b239b259b279b289b299b2a9b2e9b2f9b329b449b439b4f9b4d9b4e9b519b589b749b939b839b919b969b979b9f9ba0\
        9ba89bb49bc09bca9bb99bc69bcf9bd19bd29be39be29be49bd49be19c3a9bf29bf19bf09c159c149c099c139c0c9c069c089c129c0a9c04\
        9c2e9c1b9c259c249c219c309c479c329c469c3e9c5a9c609c679c769c789ce79cec9cf09d099d089ceb9d039d069d2a9d269daf9d239d1f\
        9d449d159d129d419d3f9d3e9d469d489d5d9d5e9d649d519d509d599d729d899d879dab9d6f9d7a9d9a9da49da99db29dc49dc19dbb9db8\
        9dba9dc69dcf9dc29dd99dd39df89de69ded9def9dfd9e1a9e1b9e1e9e759e799e7d9e819e889e8b9e8c9e929e959e919e9d9ea59ea99eb8\
        9eaa9ead97619ecc9ece9ecf9ed09ed49edc9ede9edd9ee09ee59ee89eef9ef49ef69ef79ef99efb9efc9efd9f079f0876b79f159f219f2c\
        9f3e9f4a9f529f549f639f5f9f609f619f669f679f6c9f6a9f779f729f769f959f9c9fa0582f69c79059746451dc71990000000000000000\
        0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000\
        0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000\
        0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000
        """
}
