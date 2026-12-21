import Foundation
import VeilScanCore

// Drivers for differential checks of the archive and compression readers.

private func codecJSON(_ r: CodecResult) -> JSONValue {
    var o = JSONObject()
    o["sha256"] = .string(SHA256.hex(r.output))
    o["size"] = .int(r.output.count)
    o["finished"] = .bool(r.finished)
    o["failed"] = .bool(r.failed)
    o["over_limit"] = .bool(r.overLimit)
    o["consumed"] = .int(r.consumed)
    return .object(o)
}

private func parseLimit(_ text: String) -> Int? {
    guard let v = Int(text) else { fail("bad limit \(text)") }
    return v < 0 ? nil : v
}

/// One JSON line per job. A job is `MODE LIMIT PATH`; LIMIT -1 is unbounded.
private func runStreamBatch(_ args: [String], single: ([UInt8], Int?) -> CodecResult, file: ([UInt8], Int?) -> CodecResult) {
    guard args.count == 1 else { fail("usage: <codec>-batch JOBS.txt") }
    let text = String(decoding: readFile(args[0]), as: UTF8.self)
    var lines: [String] = []
    for line in text.split(separator: "\n") {
        let parts = line.split(separator: " ", maxSplits: 2).map(String.init)
        guard parts.count == 3 else { fail("bad job: \(line)") }
        let data = readFile(parts[2])
        let limit = parseLimit(parts[1])
        let r = parts[0] == "file" ? file(data, limit) : single(data, limit)
        lines.append(codecJSON(r).serialized(indent: nil, ensureASCII: true))
    }
    print(lines.joined(separator: "\n"))
}

private func hexBytes(_ text: String) -> [UInt8] {
    var out: [UInt8] = []
    var i = text.startIndex
    while i < text.endIndex {
        let j = text.index(i, offsetBy: 2, limitedBy: text.endIndex) ?? text.endIndex
        guard let b = UInt8(text[i..<j], radix: 16) else { fail("bad hex \(text)") }
        out.append(b)
        i = j
    }
    return out
}

/// The read sizes of the chunked test: a small generator both sides can run.
private struct ChunkSizes {
    var state: UInt64
    mutating func next() -> Int {
        state = (state &* 6364136223846793005 &+ 1442695040888963407) & 0xFFFF_FFFF_FFFF_FFFF
        let r = Int(state >> 33)
        switch r % 7 {
        case 0: return 1 + r % 7
        case 1: return 1 + r % 300
        case 2: return 4096
        case 3: return 1 + r % 9000
        case 4: return 8192
        case 5: return 1 + r % 70000
        default: return 65536
        }
    }
}

/// Three ways to read one member: the capped loop, everything at once, and odd-sized reads.
private func memberJSON(room: Int, seed: UInt64, open: () throws -> MemberStream, all: () -> [UInt8]?) -> JSONObject {
    var o = JSONObject()
    do {
        switch readCapped(try open(), room: room) {
        case .data(let d): o["capped"] = .string("data:\(d.count):\(SHA256.hex(d))")
        case .overLimit: o["capped"] = "over"
        case .failed: o["capped"] = "fail"
        }
    } catch {
        o["capped"] = "fail"
    }
    if let d = all() {
        o["all"] = .string("data:\(d.count):\(SHA256.hex(d))")
    } else {
        o["all"] = "fail"
    }
    var sizes = ChunkSizes(state: seed)
    var hash = SHA256()
    var total = 0
    var failed = false
    do {
        let stream = try open()
        while true {
            let piece = try stream.read(sizes.next())
            if piece.isEmpty { break }
            hash.update(piece)
            total += piece.count
        }
    } catch {
        failed = true
    }
    o["chunked"] = .string("\(failed ? "fail" : "data"):\(total):\(hash.finalize().hexString())")
    return o
}

private func runBench(_ data: [UInt8], _ decode: ([UInt8]) -> CodecResult) {
    let t0 = DispatchTime.now().uptimeNanoseconds
    let r = decode(data)
    let dt = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9
    print("out \(r.output.count) bytes, \(String(format: "%.1f", Double(r.output.count) / 1e6 / dt)) MB/s, finished \(r.finished)")
}

let codecCommands: [String: CLICommand] = [
    "bzip2-decode": { args in
        guard args.count == 2 else { fail("usage: bzip2-decode FILE LIMIT") }
        printJSON(codecJSON(Bzip2.decode(readFile(args[0]), limit: parseLimit(args[1]))), indent: nil)
    },
    "bzip2-batch": { args in
        runStreamBatch(args, single: { Bzip2.decode($0, limit: $1) }, file: { Bzip2.decodeFile($0, limit: $1) })
    },
    "zip-batch": { args in
        // One job per line: PATH ROOM SEED PASSWORDS, passwords as comma-separated hex or "-".
        guard args.count == 1 else { fail("usage: zip-batch JOBS.txt") }
        let text = String(decoding: readFile(args[0]), as: UTF8.self)
        var lines: [String] = []
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: " ").map(String.init)
            guard parts.count == 4, let room = Int(parts[1]), let seed = UInt64(parts[2]) else { fail("bad job: \(line)") }
            let passwords: [[UInt8]?] = parts[3] == "-" ? [nil] : parts[3].split(separator: ",").map { hexBytes(String($0)) }
            var o = JSONObject()
            guard let zip = ZipArchive(readFile(parts[0])) else {
                o["ok"] = false
                lines.append(JSONValue.object(o).serialized(indent: nil, ensureASCII: true))
                continue
            }
            o["ok"] = true
            o["comment"] = .string(zip.comment.hexString())
            var entries: [JSONValue] = []
            for entry in zip.entries {
                var e = JSONObject()
                e["name"] = .string(entry.name)
                e["dir"] = .bool(entry.isDirectory)
                e["enc"] = .bool(entry.isEncrypted)
                e["method"] = .int(entry.method)
                e["csize"] = .int(entry.compressedSize)
                e["usize"] = .int(entry.uncompressedSize)
                e["crc"] = .int(Int(entry.crc32))
                e["offset"] = .int(entry.localHeaderOffset)
                e["flags"] = .int(entry.flags)
                var reads: [JSONValue] = []
                for password in passwords {
                    reads.append(.object(memberJSON(
                        room: room, seed: seed,
                        open: { try zip.open(entry, password: password) },
                        all: { try? zip.read(entry, password: password).get() }
                    )))
                }
                e["reads"] = .array(reads)
                entries.append(.object(e))
            }
            o["entries"] = .array(entries)
            lines.append(JSONValue.object(o).serialized(indent: nil, ensureASCII: true))
        }
        print(lines.joined(separator: "\n"))
    },
    "xz-decode": { args in
        guard args.count == 2 else { fail("usage: xz-decode FILE LIMIT") }
        printJSON(codecJSON(XZ.decode(readFile(args[0]), limit: parseLimit(args[1]))), indent: nil)
    },
    "xz-batch": { args in
        runStreamBatch(args, single: { XZ.decode($0, limit: $1) }, file: { XZ.decodeFile($0, limit: $1) })
    },
    "gzip-batch": { args in
        runStreamBatch(args, single: { Gzip.decode($0, limit: $1) }, file: { Gzip.decode($0, limit: $1) })
    },
    "tar-batch": { args in
        // One job per line: PATH ROOM SEED.
        guard args.count == 1 else { fail("usage: tar-batch JOBS.txt") }
        let text = String(decoding: readFile(args[0]), as: UTF8.self)
        var lines: [String] = []
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: " ").map(String.init)
            guard parts.count == 3, let room = Int(parts[1]), let seed = UInt64(parts[2]) else { fail("bad job: \(line)") }
            var o = JSONObject()
            guard let tar = TarArchive(readFile(parts[0])) else {
                o["ok"] = false
                lines.append(JSONValue.object(o).serialized(indent: nil, ensureASCII: true))
                continue
            }
            o["ok"] = true
            o["listing_failed"] = .bool(tar.listingFailed)
            var entries: [JSONValue] = []
            for entry in tar.entries {
                var e = JSONObject()
                e["name"] = .string(entry.name)
                e["size"] = .int(entry.size)
                e["file"] = .bool(entry.isFile)
                e["type"] = .int(Int(entry.typeFlag))
                e["offset"] = .int(entry.dataOffset)
                e["reads"] = .array([
                    .object(memberJSON(
                        room: room, seed: seed,
                        open: { try tar.open(entry) },
                        all: {
                            guard let stream = try? tar.open(entry) else { return nil }
                            var out: [UInt8] = []
                            do {
                                while true {
                                    let piece = try stream.read(64 * 1024)
                                    if piece.isEmpty { break }
                                    out.append(contentsOf: piece)
                                }
                            } catch {
                                return nil
                            }
                            return out
                        }
                    )),
                ])
                entries.append(.object(e))
            }
            o["entries"] = .array(entries)
            lines.append(JSONValue.object(o).serialized(indent: nil, ensureASCII: true))
        }
        print(lines.joined(separator: "\n"))
    },
    "bzip2-bench": { args in
        guard args.count == 1 else { fail("usage: bzip2-bench FILE") }
        runBench(readFile(args[0])) { Bzip2.decode($0) }
    },
    "xz-bench": { args in
        guard args.count == 1 else { fail("usage: xz-bench FILE") }
        runBench(readFile(args[0])) { XZ.decode($0) }
    },
]
