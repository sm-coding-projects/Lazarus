import Foundation

// Hand-assembled container formats: ZIP/OOXML, TIFF-based RAW, ISO-BMFF (CR3).
// Everything is deterministic for a given seed.

// MARK: - Deterministic randomness

struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func bytes(_ count: Int) -> Data {
        var d = Data(count: count)
        d.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            var i = 0
            while i < count {
                var v = next()
                for _ in 0..<8 where i < count {
                    raw[i] = UInt8(truncatingIfNeeded: v)
                    v >>= 8
                    i += 1
                }
            }
        }
        return d
    }
}

// MARK: - Byte helpers

extension Data {
    mutating func u16le(_ v: UInt16) { append(contentsOf: [UInt8(v & 0xFF), UInt8(v >> 8)]) }
    mutating func u32le(_ v: UInt32) { for s in stride(from: 0, to: 32, by: 8) { append(UInt8((v >> UInt32(s)) & 0xFF)) } }
    mutating func u16be(_ v: UInt16) { append(contentsOf: [UInt8(v >> 8), UInt8(v & 0xFF)]) }
    mutating func u32be(_ v: UInt32) { for s in stride(from: 24, through: 0, by: -8) { append(UInt8((v >> UInt32(s)) & 0xFF)) } }
    mutating func ascii(_ s: String) { append(contentsOf: Array(s.utf8)) }
}

// MARK: - CRC-32 (ZIP)

enum CRC32 {
    private static let table: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    static func checksum(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for b in data { crc = table[Int((crc ^ UInt32(b)) & 0xFF)] ^ (crc >> 8) }
        return crc ^ 0xFFFF_FFFF
    }
}

// MARK: - ZIP (deflate) and OOXML

struct ZipWriter {
    private var body = Data()
    private var central = Data()
    private var count: UInt16 = 0

    mutating func add(_ name: String, _ contents: Data) throws {
        let crc = CRC32.checksum(contents)
        // NSData's .zlib is raw DEFLATE (no zlib header), which is what ZIP method 8 stores.
        let deflated = try (contents as NSData).compressed(using: .zlib) as Data
        let useDeflate = deflated.count < contents.count
        let stored = useDeflate ? deflated : contents
        let method: UInt16 = useDeflate ? 8 : 0
        let nameBytes = Data(name.utf8)
        let offset = UInt32(body.count)
        let dosTime: UInt16 = 0x6000  // 12:00:00
        let dosDate: UInt16 = 0x58C1  // 2024-06-01

        body.u32le(0x0403_4B50)
        body.u16le(20); body.u16le(0x0800); body.u16le(method)
        body.u16le(dosTime); body.u16le(dosDate)
        body.u32le(crc); body.u32le(UInt32(stored.count)); body.u32le(UInt32(contents.count))
        body.u16le(UInt16(nameBytes.count)); body.u16le(0)
        body.append(nameBytes); body.append(stored)

        central.u32le(0x0201_4B50)
        central.u16le(20); central.u16le(20); central.u16le(0x0800); central.u16le(method)
        central.u16le(dosTime); central.u16le(dosDate)
        central.u32le(crc); central.u32le(UInt32(stored.count)); central.u32le(UInt32(contents.count))
        central.u16le(UInt16(nameBytes.count)); central.u16le(0); central.u16le(0)
        central.u16le(0); central.u16le(0); central.u32le(0); central.u32le(offset)
        central.append(nameBytes)
        count += 1
    }

    func finish() -> Data {
        var out = body
        let cdOffset = UInt32(out.count)
        out.append(central)
        out.u32le(0x0605_4B50)
        out.u16le(0); out.u16le(0); out.u16le(count); out.u16le(count)
        out.u32le(UInt32(central.count)); out.u32le(cdOffset); out.u16le(0)
        return out
    }
}

enum OOXML {
    private static let rels = """
    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\
    <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="%@"/>\
    </Relationships>
    """

    static func docx(paragraphs: [String]) throws -> Data {
        var zip = ZipWriter()
        try zip.add("[Content_Types].xml", Data("""
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">\
        <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>\
        <Default Extension="xml" ContentType="application/xml"/>\
        <Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>\
        </Types>
        """.utf8))
        try zip.add("_rels/.rels", Data(String(format: rels, "word/document.xml").utf8))
        let body = paragraphs.map { "<w:p><w:r><w:t>\($0)</w:t></w:r></w:p>" }.joined()
        try zip.add("word/document.xml", Data("""
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body>\(body)</w:body></w:document>
        """.utf8))
        return zip.finish()
    }

    static func xlsx(rows: [[Int]]) throws -> Data {
        var zip = ZipWriter()
        try zip.add("[Content_Types].xml", Data("""
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">\
        <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>\
        <Default Extension="xml" ContentType="application/xml"/>\
        <Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>\
        <Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>\
        </Types>
        """.utf8))
        try zip.add("_rels/.rels", Data(String(format: rels, "xl/workbook.xml").utf8))
        try zip.add("xl/workbook.xml", Data("""
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">\
        <sheets><sheet name="Budget" sheetId="1" r:id="rId1"/></sheets></workbook>
        """.utf8))
        try zip.add("xl/_rels/workbook.xml.rels", Data("""
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\
        <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>\
        </Relationships>
        """.utf8))
        let sheetRows = rows.enumerated().map { r, cells in
            "<row r=\"\(r + 1)\">" + cells.map { "<c t=\"n\"><v>\($0)</v></c>" }.joined() + "</row>"
        }.joined()
        try zip.add("xl/worksheets/sheet1.xml", Data("""
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>\(sheetRows)</sheetData></worksheet>
        """.utf8))
        return zip.finish()
    }
}

// MARK: - TIFF-based RAW (CR2, NEF, ARW, DNG)

/// Writes a minimal baseline TIFF: one IFD, an uncompressed RGB strip, Make/Model tags, and the
/// vendor markers carvers use to tell RAW flavours apart.
enum TIFFRaw {
    enum Flavor { case cr2, nef, arw, dng }

    static func make(_ flavor: Flavor, width: Int = 48, height: Int = 32, seed: UInt64) -> Data {
        let bigEndian = flavor == .nef  // Nikon writes Motorola byte order: covers both orders
        let (make, model): (String, String) = switch flavor {
        case .cr2: ("Canon", "Canon EOS Lazarus")
        case .nef: ("NIKON CORPORATION", "NIKON LZ-1")
        case .arw: ("SONY", "ILCE-LAZ")
        case .dng: ("Lazarus", "DNG Test Camera")
        }

        var rng = SplitMix64(seed: seed)
        let pixels = rng.bytes(width * height * 3)
        let headerSize = flavor == .cr2 ? 16 : 8

        // (tag, type, count, inline value or out-of-line payload)
        enum Value { case short([UInt16]), long([UInt32]), ascii(String), bytes([UInt8]) }
        var entries: [(UInt16, Value)] = [
            (256, .long([UInt32(width)])),
            (257, .long([UInt32(height)])),
            (258, .short([8, 8, 8])),
            (259, .short([1])),
            (262, .short([2])),
            (271, .ascii(make)),
            (272, .ascii(model)),
            (273, .long([0])),  // StripOffsets, patched below
            (277, .short([3])),
            (278, .long([UInt32(height)])),
            (279, .long([UInt32(pixels.count)])),
        ]
        if flavor == .dng {
            entries.append((50706, .bytes([1, 4, 0, 0])))  // DNGVersion 1.4
            entries.append((50708, .ascii("Lazarus DNG Test Camera")))  // UniqueCameraModel
        }

        func typeAndCount(_ v: Value) -> (UInt16, Int, Int) {  // type, count, byte size
            switch v {
            case .short(let a): (3, a.count, a.count * 2)
            case .long(let a): (4, a.count, a.count * 4)
            case .ascii(let s): (2, s.utf8.count + 1, s.utf8.count + 1)
            case .bytes(let a): (1, a.count, a.count)
            }
        }

        let ifdOffset = headerSize
        let ifdSize = 2 + entries.count * 12 + 4
        var extraOffset = ifdOffset + ifdSize
        var extraLayout: [Int: Int] = [:]  // entry index → offset
        for (i, e) in entries.enumerated() {
            let size = typeAndCount(e.1).2
            if size > 4 {
                extraLayout[i] = extraOffset
                extraOffset += size + (size & 1)  // word-align
            }
        }
        let stripOffset = extraOffset

        var out = Data()
        func u16(_ v: UInt16) { bigEndian ? out.u16be(v) : out.u16le(v) }
        func u32(_ v: UInt32) { bigEndian ? out.u32be(v) : out.u32le(v) }
        func payload(_ v: Value) -> Data {
            var d = Data()
            switch v {
            case .short(let a): for x in a { bigEndian ? d.u16be(x) : d.u16le(x) }
            case .long(let a): for x in a { bigEndian ? d.u32be(x) : d.u32le(x) }
            case .ascii(let s): d.ascii(s); d.append(0)
            case .bytes(let a): d.append(contentsOf: a)
            }
            return d
        }

        out.ascii(bigEndian ? "MM" : "II")
        u16(42)
        u32(UInt32(ifdOffset))
        if flavor == .cr2 {
            out.ascii("CR"); out.append(contentsOf: [2, 0])  // CR2 marker + version 2.0
            u32(0)  // RAW IFD offset (none in this minimal sample)
        }

        u16(UInt16(entries.count))
        for (i, e) in entries.enumerated() {
            let value: Value = e.0 == 273 ? .long([UInt32(stripOffset)]) : e.1
            let (type, count, size) = typeAndCount(value)
            u16(e.0); u16(type); u32(UInt32(count))
            if size > 4 {
                u32(UInt32(extraLayout[i]!))
            } else {
                var inline = payload(value)
                inline.append(Data(count: 4 - inline.count))
                out.append(inline)
            }
        }
        u32(0)  // no next IFD

        for (i, e) in entries.enumerated() where extraLayout[i] != nil {
            precondition(out.count == extraLayout[i]!)
            let p = payload(e.1)
            out.append(p)
            if p.count & 1 == 1 { out.append(0) }
        }
        precondition(out.count == stripOffset)
        out.append(pixels)
        return out
    }
}

// MARK: - ISO-BMFF (CR3)

enum BMFF {
    static func box(_ type: String, _ payload: Data) -> Data {
        var d = Data()
        d.u32be(UInt32(8 + payload.count))
        d.ascii(type)
        d.append(payload)
        return d
    }

    /// Canon CR3 layout: `ftyp crx` → `moov` (with Canon's metadata `uuid` box) → `mdat`.
    static func cr3(seed: UInt64) -> Data {
        var ftyp = Data()
        ftyp.ascii("crx "); ftyp.u32be(1); ftyp.ascii("crx "); ftyp.ascii("isom")

        var canonUUID = Data([0x85, 0xC0, 0xB6, 0x87, 0x82, 0x0F, 0x11, 0xE0,
                              0x81, 0x11, 0xF4, 0xCE, 0x46, 0x2B, 0x6A, 0x48])
        canonUUID.append(box("CNCV", Data("CanonCR3_001/00.10.00/00.00.00".utf8)))
        var mvhd = Data(count: 100)
        mvhd[3] = 0  // version/flags
        let moov = box("moov", box("uuid", canonUUID) + box("mvhd", mvhd))

        var rng = SplitMix64(seed: seed)
        return box("ftyp", ftyp) + moov + box("mdat", rng.bytes(6000))
    }
}
