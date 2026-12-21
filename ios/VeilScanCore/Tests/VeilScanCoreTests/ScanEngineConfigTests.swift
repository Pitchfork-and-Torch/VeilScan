import Foundation
import XCTest

@testable import VeilScanCore

/// Reader for the YAML the `configs/` files use: nested maps by indentation, lists of
/// scalars, plain or quoted scalars, and comments.
enum ConfigYAML {
    struct SyntaxError: Error, CustomStringConvertible {
        var description: String
    }

    private struct Line {
        var indent: Int
        var text: String
    }

    static func parse(_ text: String) throws -> JSONValue {
        var lines: [Line] = []
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            var body = String(raw)
            if body.hasSuffix("\r") { body.removeLast() }
            if body.contains("\t") { throw SyntaxError(description: "tab in \(body)") }
            body = stripComment(body)
            let trimmed = body.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed == "---" { continue }
            let indent = body.prefix { $0 == " " }.count
            lines.append(Line(indent: indent, text: trimmed))
        }
        var index = 0
        let value = try block(lines, &index, indent: lines.first?.indent ?? 0)
        if index != lines.count { throw SyntaxError(description: "unexpected indentation at \(lines[index].text)") }
        return value
    }

    private static func stripComment(_ line: String) -> String {
        var quote: Character?
        var previous: Character = " "
        var out = ""
        for ch in line {
            if let q = quote {
                if ch == q { quote = nil }
            } else if ch == "\"" || ch == "'" {
                quote = ch
            } else if ch == "#" && (previous == " " || out.isEmpty) {
                break
            }
            out.append(ch)
            previous = ch
        }
        return out
    }

    private static func block(_ lines: [Line], _ index: inout Int, indent: Int) throws -> JSONValue {
        guard index < lines.count else { return .null }
        if lines[index].text.hasPrefix("- ") || lines[index].text == "-" {
            var items: [JSONValue] = []
            while index < lines.count, lines[index].indent == indent, lines[index].text.hasPrefix("-") {
                let rest = String(lines[index].text.dropFirst()).trimmingCharacters(in: .whitespaces)
                index += 1
                items.append(scalar(rest))
            }
            return .array(items)
        }
        var object = JSONObject()
        while index < lines.count, lines[index].indent == indent {
            let text = lines[index].text
            guard let colon = text.firstIndex(of: ":") else {
                throw SyntaxError(description: "expected key: value in \(text)")
            }
            let key = String(text[..<colon]).trimmingCharacters(in: .whitespaces)
            let rest = String(text[text.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            index += 1
            if !rest.isEmpty {
                object[key] = scalar(rest)
            } else if index < lines.count, lines[index].indent > indent {
                object[key] = try block(lines, &index, indent: lines[index].indent)
            } else if index < lines.count, lines[index].indent == indent, lines[index].text.hasPrefix("-") {
                object[key] = try block(lines, &index, indent: indent)
            } else {
                object[key] = .null
            }
        }
        return .object(object)
    }

    private static func scalar(_ text: String) -> JSONValue {
        if text.count >= 2, let first = text.first, first == "\"" || first == "'", text.last == first {
            return .string(String(text.dropFirst().dropLast()))
        }
        switch text {
        case "null", "~", "Null", "NULL": return .null
        case "true", "True", "TRUE": return .bool(true)
        case "false", "False", "FALSE": return .bool(false)
        default: break
        }
        if let i = Int(text) { return .int(i) }
        let numeric = text.allSatisfy { "0123456789+-.eE".contains($0) }
        if numeric, let d = Double(text) { return .double(d) }
        return .string(text)
    }
}

/// `VeilConfig.default` is a literal. These tests keep it equal to the files in `configs/`.
final class ScanEngineConfigTests: XCTestCase {
    func testYAMLReader() throws {
        let text = """
            # comment
            a: 1
            b: 0.20   # trailing
            c: "x # y"
            d: null
            list:
              - one
              - 2
            flush:
            - p
            - q
            map:
              k: true
              deeper:
                z: -1.5e-3
            last: word
            """
        let v = try ConfigYAML.parse(text)
        XCTAssertEqual(v["a"], .int(1))
        XCTAssertEqual(v["b"], .double(0.2))
        XCTAssertEqual(v["c"], .string("x # y"))
        XCTAssertEqual(v["d"], .null)
        XCTAssertEqual(v["list"], .array([.string("one"), .int(2)]))
        XCTAssertEqual(v["flush"], .array([.string("p"), .string("q")]))
        XCTAssertEqual(v["map"]?["k"], .bool(true))
        XCTAssertEqual(v["map"]?["deeper"]?["z"], .double(-1.5e-3))
        XCTAssertEqual(v["last"], .string("word"))
        XCTAssertEqual(v.objectValue?.keys, ["a", "b", "c", "d", "list", "flush", "map", "last"])
    }

    func testDefaultMatchesDefaultYAML() throws {
        let text = String(decoding: try Repo.bytes("configs/default.yaml"), as: UTF8.self)
        let yaml = try XCTUnwrap(try ConfigYAML.parse(text).objectValue)
        let cfg = VeilConfig.default

        // A key the literal does not know about must fail here, not pass silently.
        let known: Set<String> = [
            "threshold", "tile_size", "tile_overlap", "device", "tier", "jpeg_quality_probe", "peak_ok", "fusion",
            "operating_point_path", "weights", "apply_calibration", "calibration_path",
        ]
        XCTAssertEqual(Set(yaml.keys).subtracting(known), [], "configs/default.yaml has keys VeilConfig does not mirror")

        XCTAssertEqual(yaml["threshold"]?.doubleValue, cfg.threshold)
        XCTAssertEqual(yaml["tile_size"]?.intValue, cfg.tileSize)
        XCTAssertEqual(yaml["tile_overlap"]?.intValue, cfg.tileOverlap)
        XCTAssertEqual(yaml["device"]?.stringValue, cfg.device)
        XCTAssertEqual(yaml["tier"]?.stringValue, cfg.tier)
        XCTAssertEqual(yaml["jpeg_quality_probe"]?.intValue, cfg.jpegQualityProbe)
        XCTAssertEqual(yaml["apply_calibration"]?.boolValue ?? true, cfg.applyCalibration)
        // Null paths select the packaged calibration and operating point, which the
        // literal resolves to the values checked in the other tests.
        XCTAssertEqual(yaml["operating_point_path"] ?? .null, .null)
        XCTAssertEqual(yaml["calibration_path"] ?? .null, .null)

        let peak = try XCTUnwrap(yaml["peak_ok"]?.arrayValue).map { $0.stringValue }
        XCTAssertEqual(peak, cfg.peakOK)

        let weights = try XCTUnwrap(yaml["weights"]?.objectValue)
        XCTAssertEqual(weights.count, 22)
        XCTAssertEqual(Set(weights.keys), Set(cfg.weights.keys))
        for key in weights.keys {
            XCTAssertEqual(weights[key]?.doubleValue, cfg.weights[key], "weight \(key)")
        }

        let fusion = try XCTUnwrap(yaml["fusion"]?.objectValue)
        let f = cfg.fusion
        let mirrored: [String: JSONValue] = [
            "mode": .string(f.mode), "jpeg_freq_weight": .double(f.jpegFreqWeight), "full_mean": .double(f.fullMean),
            "ok_mean": .double(f.okMean), "top_mean": .double(f.topMean), "peak": .double(f.peak),
            "top_k": .int(f.topK), "uncertainty": .string(f.uncertainty), "t_lsb": .double(f.tLSB),
            "t_freq": .double(f.tFreq), "t_class": .double(f.tClass),
        ]
        XCTAssertEqual(Set(fusion.keys), Set(mirrored.keys))
        for key in fusion.keys {
            let want = try XCTUnwrap(fusion[key])
            let have = try XCTUnwrap(mirrored[key])
            if let text = want.stringValue {
                XCTAssertEqual(text, have.stringValue, "fusion \(key)")
            } else {
                XCTAssertEqual(want.doubleValue, have.doubleValue, "fusion \(key)")
            }
        }
        XCTAssertNil(f.operatingPointID)
        XCTAssertFalse(f.jpegLike)
    }

    private func check(_ op: OperatingPoint, against file: String, line: UInt = #line) throws {
        let js = try Repo.json(file)
        XCTAssertEqual(js["id"]?.stringValue, op.id, line: line)
        XCTAssertEqual(js["status"]?.stringValue, op.status, line: line)
        XCTAssertEqual(js["threshold"]?.doubleValue, op.threshold, line: line)
        XCTAssertEqual(js["t_lsb"]?.doubleValue, op.tLSB, line: line)
        XCTAssertEqual(js["t_freq"]?.doubleValue, op.tFreq, line: line)
        XCTAssertEqual(js["t_class"]?.doubleValue, op.tClass, line: line)
        XCTAssertEqual(js["fpr_est"]?.doubleValue, op.fprEst, line: line)
        XCTAssertEqual(js["n"]?.intValue, op.n, line: line)
        XCTAssertEqual(js["fusion_mode"]?.stringValue, op.fusionMode, line: line)
    }

    func testOperatingPointsMatchFiles() throws {
        try check(.generator, against: "configs/operating_point.json")
        try check(.camera, against: "configs/operating_point.camera.json")
        XCTAssertEqual(VeilConfig.default.operatingPoint, .generator)
        XCTAssertEqual(VeilConfig.default.cameraOperatingPoint, .camera)
        XCTAssertEqual(OperatingPoint.generator.status, "locked")
        XCTAssertEqual(OperatingPoint.camera.status, "locked")
    }

    func testCalibrationMatchesFile() throws {
        let js = try Repo.json("configs/calibration.json")
        XCTAssertEqual(js["method"]?.stringValue, "affine_logit")
        let cal = VeilConfig.default.calibration
        let detectors = try XCTUnwrap(js["detectors"]?.objectValue)
        XCTAssertEqual(Set(detectors.keys), Set(cal.detectors.keys))
        for key in detectors.keys {
            XCTAssertEqual(detectors[key]?["a"]?.doubleValue, cal.detectors[key]?.a)
            XCTAssertEqual(detectors[key]?["b"]?.doubleValue, cal.detectors[key]?.b)
        }
        XCTAssertEqual(js["ensemble"]?["a"]?.doubleValue, cal.ensemble?.a)
        XCTAssertEqual(js["ensemble"]?["b"]?.doubleValue, cal.ensemble?.b)
    }

    func testMergeOperatingPoint() {
        let base = VeilConfig.default.fusion
        let merged = VeilConfig.mergeOperatingPoint(base, .generator)
        XCTAssertEqual(merged.tLSB, 0.229836)
        XCTAssertEqual(merged.tFreq, 0.179105)
        XCTAssertEqual(merged.tClass, 0.908002)
        XCTAssertEqual(merged.operatingPointID, "op-v0.4.0-locked-n50")
        XCTAssertEqual(merged.mode, "legacy")
        XCTAssertEqual(merged.peak, base.peak)

        XCTAssertEqual(VeilConfig.mergeOperatingPoint(base, nil), base)
        var draft = OperatingPoint.generator
        draft.status = "draft"
        XCTAssertEqual(VeilConfig.mergeOperatingPoint(base, draft), base)
        let partial = OperatingPoint(id: "", status: "provisional", threshold: nil, tFreq: 0.3, fusionMode: "specialist_or")
        let m = VeilConfig.mergeOperatingPoint(base, partial)
        XCTAssertEqual(m.tLSB, base.tLSB)
        XCTAssertEqual(m.tFreq, 0.3)
        XCTAssertNil(m.operatingPointID)
        XCTAssertEqual(m.mode, "specialist_or")
    }

    func testCalibrationMath() {
        // Identity parameters still pass through logit and sigmoid, with p held inside 1e-4.
        XCTAssertEqual(Calibration.applyAffine(AffineMap(), 0.0), 1e-4, accuracy: 1e-15)
        XCTAssertEqual(Calibration.applyAffine(AffineMap(), 1.0), 0.9999000000000001, accuracy: 1e-15)
        XCTAssertEqual(Calibration.applyAffine(AffineMap(), 0.37), 0.37, accuracy: 1e-15)
        XCTAssertEqual(Calibration.applyAffine(nil, 0.0), 0.0)
        XCTAssertEqual(Calibration.applyAffine(nil, 1.7), 1.0)
        XCTAssertEqual(Calibration.applyAffine(AffineMap(a: 2.0, b: -0.5), 0.6), 0.5771123001044768, accuracy: 1e-15)
    }
}
