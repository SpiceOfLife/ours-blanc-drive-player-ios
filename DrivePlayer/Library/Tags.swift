import Foundation

struct Tags {
    var title, artist, album, albumArtist, genre: String?
    var track = 0, disc = 0
    var art: Data?
}

/// Reads tags from the start of an audio file fetched with Range requests: ID3v2 (mp3), MP4 ilst (m4a), FLAC.
enum TagReader {
    typealias Fetch = (_ from: Int, _ to: Int) async throws -> Data

    static let headSize = 256 * 1024
    static let maxTag = 4 * 1024 * 1024

    static func read(size: Int, fetch: Fetch) async throws -> Tags? {
        var head = try await fetch(0, min(size, headSize) - 1)
        if head.count >= 10, head.starts(with: [0x49, 0x44, 0x33]) { // "ID3"
            let len = synchsafe(head, 6) + 10
            if len > head.count, len <= maxTag { head = try await fetch(0, min(size, len) - 1) }
            return id3(head)
        }
        if head.count >= 8, head[4..<8] == Data("ftyp".utf8) { return try await mp4(head, size: size, fetch: fetch) }
        if head.starts(with: Array("fLaC".utf8)) { return try await flac(head, size: size, fetch: fetch) }
        return nil
    }

    // MARK: ID3v2

    private static func synchsafe(_ d: Data, _ o: Int) -> Int {
        let b = [UInt8](d[o..<o + 4])
        return Int(b[0] & 0x7f) << 21 | Int(b[1] & 0x7f) << 14 | Int(b[2] & 0x7f) << 7 | Int(b[3] & 0x7f)
    }

    static func id3(_ data: Data) -> Tags {
        let d = [UInt8](data)
        var t = Tags()
        let ver = d[3]
        let flags = d[5]
        let end = min(d.count, synchsafe(data, 6) + 10)
        var p = 10
        if flags & 0x40 != 0, p + 4 <= end { // extended header
            p += ver == 4 ? synchsafe(data, p) : Int(be32(d, p)) + 4
        }
        let idLen = ver == 2 ? 3 : 4, hdr = ver == 2 ? 6 : 10
        var unsync = flags & 0x80 != 0
        if ver == 4 { unsync = false } // v2.4: per-frame
        while p + hdr <= end {
            guard let id = String(bytes: d[p..<p + idLen], encoding: .ascii), id.first?.isLetter == true || id.first?.isNumber == true,
                  d[p] != 0 else { break }
            let size: Int
            if ver == 2 { size = Int(d[p + 3]) << 16 | Int(d[p + 4]) << 8 | Int(d[p + 5]) }
            else if ver == 4 { size = synchsafe(data, p + 4) }
            else { size = Int(be32(d, p + 4)) }
            let fs = p + hdr, fe = fs + size
            guard size > 0, fe <= end else { break }
            var body = Array(d[fs..<fe])
            if unsync || (ver == 4 && d[p + 9] & 0x02 != 0) { body = deunsync(body) }
            switch id {
            case "TIT2", "TT2": t.title = text(body)
            case "TPE1", "TP1": t.artist = text(body)
            case "TALB", "TAL": t.album = text(body)
            case "TPE2", "TP2": t.albumArtist = text(body)
            case "TCON", "TCO": t.genre = genre(text(body))
            case "TRCK", "TRK": t.track = leadingInt(text(body))
            case "TPOS", "TPA": t.disc = leadingInt(text(body))
            case "APIC": if t.art == nil { t.art = apic(body, v22: false) }
            case "PIC": if t.art == nil { t.art = apic(body, v22: true) }
            default: break
            }
            p = fe
        }
        return t
    }

    private static func be32(_ d: [UInt8], _ o: Int) -> UInt32 {
        UInt32(d[o]) << 24 | UInt32(d[o + 1]) << 16 | UInt32(d[o + 2]) << 8 | UInt32(d[o + 3])
    }

    private static func deunsync(_ b: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []; out.reserveCapacity(b.count)
        var i = 0
        while i < b.count {
            out.append(b[i])
            if b[i] == 0xFF, i + 1 < b.count, b[i + 1] == 0 { i += 1 }
            i += 1
        }
        return out
    }

    private static func text(_ b: [UInt8]) -> String? {
        guard let enc = b.first else { return nil }
        return clean(decode(Array(b.dropFirst()), enc))
    }

    static func decode(_ b: [UInt8], _ enc: UInt8) -> String? {
        switch enc {
        case 1:
            var bytes = b
            while bytes.count >= 2, bytes[bytes.count - 1] == 0, bytes[bytes.count - 2] == 0 { bytes.removeLast(2) }
            return String(data: Data(bytes), encoding: .utf16)
        case 2:
            return String(data: Data(b), encoding: .utf16BigEndian)
        case 3:
            return String(data: Data(b), encoding: .utf8)
        default:
            // Latin-1 in theory; Japanese files are often Shift_JIS in practice.
            if b.contains(where: { $0 >= 0x80 }) {
                if let s = String(data: Data(b), encoding: .utf8) { return s }
                if let s = String(data: Data(b), encoding: .shiftJIS) { return s }
            }
            return String(data: Data(b), encoding: .isoLatin1)
        }
    }

    private static func clean(_ s: String?) -> String? {
        guard var s else { return nil }
        if let z = s.firstIndex(of: "\0") { s = String(s[..<z]) }
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    private static func leadingInt(_ s: String?) -> Int {
        Int(s?.prefix { $0.isNumber } ?? "") ?? 0
    }

    private static func genre(_ s: String?) -> String? {
        guard let s else { return nil }
        // "(13)" style numeric genres are left as-is unless they carry text after them.
        if s.hasPrefix("("), let close = s.firstIndex(of: ")") {
            let rest = s[s.index(after: close)...].trimmingCharacters(in: .whitespaces)
            return rest.isEmpty ? nil : rest
        }
        return s
    }

    private static func apic(_ b: [UInt8], v22: Bool) -> Data? {
        guard b.count > 4 else { return nil }
        let enc = b[0]
        var i = 1
        if v22 { i += 3 } else { while i < b.count, b[i] != 0 { i += 1 }; i += 1 } // mime
        i += 1 // picture type
        // description
        if enc == 1 || enc == 2 {
            while i + 1 < b.count, !(b[i] == 0 && b[i + 1] == 0) { i += 2 }
            i += 2
        } else {
            while i < b.count, b[i] != 0 { i += 1 }
            i += 1
        }
        guard i < b.count else { return nil }
        return Data(b[i...])
    }

    // MARK: MP4

    private static func mp4(_ head: Data, size: Int, fetch: Fetch) async throws -> Tags? {
        // Walk top-level boxes to find moov, fetching it if it lies beyond the head.
        var off = 0
        var guardCount = 0
        while off + 8 <= size, guardCount < 64 {
            guardCount += 1
            let h: [UInt8]
            if off + 16 <= head.count { h = [UInt8](head[off..<off + 16]) }
            else { h = [UInt8](try await fetch(off, min(size, off + 16) - 1)) }
            guard h.count >= 8 else { return nil }
            var len = Int(be32(h, 0))
            let type = String(bytes: h[4..<8], encoding: .ascii) ?? ""
            if len == 1, h.count >= 16 {
                len = Int(UInt64(be32(h, 8)) << 32 | UInt64(be32(h, 12)))
            } else if len == 0 { len = size - off }
            guard len >= 8 else { return nil }
            if type == "moov" {
                guard len <= 16 * 1024 * 1024 else { return nil }
                let moov = off + len <= head.count ? Data(head[off..<off + len]) : try await fetch(off, off + len - 1)
                return parseMoov([UInt8](moov))
            }
            off += len
        }
        return nil
    }

    private static func children(_ d: [UInt8], _ start: Int, _ end: Int) -> [(String, Int, Int)] {
        var out: [(String, Int, Int)] = []
        var p = start
        while p + 8 <= end {
            let len = Int(be32(d, p))
            guard len >= 8, p + len <= end else { break }
            out.append((String(bytes: d[p + 4..<p + 8], encoding: .isoLatin1) ?? "", p + 8, p + len))
            p += len
        }
        return out
    }

    private static func parseMoov(_ d: [UInt8]) -> Tags? {
        guard let udta = children(d, 8, d.count).first(where: { $0.0 == "udta" }),
              let meta = children(d, udta.1, udta.2).first(where: { $0.0 == "meta" }),
              let ilst = children(d, meta.1 + 4, meta.2).first(where: { $0.0 == "ilst" }) else { return nil }
        var t = Tags()
        for item in children(d, ilst.1, ilst.2) {
            guard let data = children(d, item.1, item.2).first(where: { $0.0 == "data" }), data.2 - data.1 >= 8 else { continue }
            let payload = Array(d[data.1 + 8..<data.2])
            let s = String(data: Data(payload), encoding: .utf8)
            switch item.0 {
            case "\u{A9}nam": t.title = s
            case "\u{A9}ART": t.artist = s
            case "\u{A9}alb": t.album = s
            case "aART": t.albumArtist = s
            case "\u{A9}gen": t.genre = s
            case "trkn": if payload.count >= 4 { t.track = Int(payload[2]) << 8 | Int(payload[3]) }
            case "disk": if payload.count >= 4 { t.disc = Int(payload[2]) << 8 | Int(payload[3]) }
            case "covr": if t.art == nil { t.art = Data(payload) }
            default: break
            }
        }
        return t
    }

    // MARK: FLAC

    private static func flac(_ head: Data, size: Int, fetch: Fetch) async throws -> Tags? {
        var d = [UInt8](head)
        var p = 4
        var t = Tags()
        while p + 4 <= size {
            if p + 4 > d.count { break }
            let last = d[p] & 0x80 != 0, type = d[p] & 0x7f
            let len = Int(d[p + 1]) << 16 | Int(d[p + 2]) << 8 | Int(d[p + 3])
            let s = p + 4, e = s + len
            if (type == 4 || type == 6), e > d.count {
                guard e <= maxTag else { break }
                d = [UInt8](try await fetch(0, min(size, e) - 1))
            }
            guard e <= d.count else { break }
            if type == 4 { vorbis(Array(d[s..<e]), &t) }
            if type == 6, t.art == nil { t.art = flacPicture(Array(d[s..<e])) }
            if last { break }
            p = e
        }
        return t
    }

    private static func le32(_ d: [UInt8], _ o: Int) -> Int {
        Int(d[o]) | Int(d[o + 1]) << 8 | Int(d[o + 2]) << 16 | Int(d[o + 3]) << 24
    }

    private static func vorbis(_ d: [UInt8], _ t: inout Tags) {
        guard d.count >= 8 else { return }
        var p = 4 + le32(d, 0)
        guard p + 4 <= d.count else { return }
        let n = le32(d, p); p += 4
        for _ in 0..<n {
            guard p + 4 <= d.count else { return }
            let l = le32(d, p); p += 4
            guard p + l <= d.count, let kv = String(data: Data(d[p..<p + l]), encoding: .utf8) else { return }
            p += l
            guard let eq = kv.firstIndex(of: "=") else { continue }
            let k = kv[..<eq].uppercased(), v = String(kv[kv.index(after: eq)...])
            switch k {
            case "TITLE": t.title = v
            case "ARTIST": t.artist = v
            case "ALBUM": t.album = v
            case "ALBUMARTIST", "ALBUM ARTIST": t.albumArtist = v
            case "GENRE": t.genre = v
            case "TRACKNUMBER": t.track = leadingInt(v)
            case "DISCNUMBER": t.disc = leadingInt(v)
            default: break
            }
        }
    }

    private static func flacPicture(_ d: [UInt8]) -> Data? {
        func be(_ o: Int) -> Int { o + 4 <= d.count ? Int(be32(d, o)) : 0 }
        var p = 4
        p += 4 + be(p) // mime
        p += 4 + be(p) // description
        p += 16
        let l = be(p); p += 4
        guard l > 0, p + l <= d.count else { return nil }
        return Data(d[p..<p + l])
    }
}
