import AVFoundation
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Produces every sample file. Image, PDF and movie samples come from real system encoders, so
/// carver tests see genuine encoder output. RAW samples are hand-assembled (marked `synthetic`).
struct SampleFactory {
    let outputDir: URL
    private(set) var samples: [TestImageManifest.Sample] = []
    private(set) var data: [String: Data] = [:]

    init(outputDir: URL) { self.outputDir = outputDir }

    mutating func makeAll() throws {
        try add("photo-1.jpg", "jpeg", jpeg(width: 160, height: 120, seed: 1))
        try add("photo-2.jpg", "jpeg", jpeg(width: 320, height: 240, seed: 2))
        // ~0.5–1 MB of mostly noise: spans many clusters, used in the fragmentation scenario.
        try add("photo-big.jpg", "jpeg", jpeg(width: 1200, height: 900, seed: 3, noise: 0.85, quality: 0.92))
        try add("trip-1.jpg", "jpeg", jpeg(width: 200, height: 150, seed: 4))
        try add("trip-2.jpg", "jpeg", jpeg(width: 200, height: 150, seed: 5))
        try add("photo-3.png", "png", encode(image(width: 180, height: 120, seed: 6), type: .png))
        do {
            try add("photo-4.heic", "heic", encode(image(width: 256, height: 192, seed: 7), type: .heic, quality: 0.8))
        } catch {
            warn("HEIC encoder unavailable (\(error)); skipping photo-4.heic")
        }
        try add("report.pdf", "pdf", pdf(pages: 3, seed: 8))
        try add("letter.docx", "docx", OOXML.docx(paragraphs: ["Dear Lazarus,", "This letter was deleted on purpose.", "Regards"]))
        try add("resume.docx", "docx", OOXML.docx(paragraphs: ["Résumé", "Long Unicode file name test"]))
        try add("budget.xlsx", "xlsx", OOXML.xlsx(rows: (1...20).map { r in (1...6).map { r * $0 } }))
        var zip = ZipWriter()
        try zip.add("readme.txt", Data(String(repeating: "Lazarus archive sample.\n", count: 40).utf8))
        var rng = SplitMix64(seed: 9)
        try zip.add("data.bin", rng.bytes(3000))
        try add("bundle.zip", "zip", zip.finish())
        do {
            // Fast-start MP4 (moov before mdat) and a QuickTime MOV with moov at the end, so
            // carvers have to handle both box orders.
            try add("clip.mp4", "mp4", movie(fileType: .mp4, fastStart: true, seed: 10))
            try add("clip.mov", "mov", movie(fileType: .mov, fastStart: false, seed: 11))
        } catch {
            warn("Video encoding failed (\(error)); skipping clip.mp4/clip.mov")
        }
        try add("canon.cr2", "cr2", TIFFRaw.make(.cr2, seed: 12), synthetic: true)
        try add("nikon.nef", "nef", TIFFRaw.make(.nef, seed: 13), synthetic: true)
        try add("sony.arw", "arw", TIFFRaw.make(.arw, seed: 14), synthetic: true)
        try add("adobe.dng", "dng", TIFFRaw.make(.dng, seed: 15), synthetic: true)
        try add("canon.cr3", "cr3", BMFF.cr3(seed: 16), synthetic: true)
        try add("notes.txt", "txt", Data("Shopping list\n- eggs\n- milk\n".utf8))
        var filler = SplitMix64(seed: 17)
        try add("filler-a.bin", "bin", filler.bytes(64 * 1024))
        try add("filler-b.bin", "bin", filler.bytes(64 * 1024))
    }

    var available: Set<String> { Set(data.keys) }

    private mutating func add(_ name: String, _ format: String, _ bytes: Data, synthetic: Bool = false) throws {
        try bytes.write(to: outputDir.appendingPathComponent(name))
        data[name] = bytes
        samples.append(.init(name: name, format: format, size: bytes.count, sha256: bytes.sha256Hex, synthetic: synthetic))
    }

    // MARK: Images

    private func image(width: Int, height: Int, seed: UInt64, noise: Double = 0.15) -> CGImage {
        var rng = SplitMix64(seed: seed)
        let hue = Double(rng.next() % 360) / 360
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                let t = Double(x) / Double(width), u = Double(y) / Double(height)
                let n = Double(rng.next() % 256) / 255 * noise
                pixels[i] = UInt8(min(255, (0.5 + 0.5 * sin(6.28 * (hue + t)) * (1 - noise) + n) * 200))
                pixels[i + 1] = UInt8(min(255, (u * (1 - noise) + n) * 255))
                pixels[i + 2] = UInt8(min(255, ((1 - t) * (1 - noise) + n) * 230))
            }
        }
        let ctx = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        return ctx.makeImage()!
    }

    private func jpeg(width: Int, height: Int, seed: UInt64, noise: Double = 0.15, quality: Double = 0.8) throws -> Data {
        try encode(image(width: width, height: height, seed: seed, noise: noise), type: .jpeg, quality: quality, exif: true)
    }

    private func encode(_ image: CGImage, type: UTType, quality: Double = 0.9, exif: Bool = false) throws -> Data {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil) else {
            throw GeneratorError("No encoder for \(type.identifier)")
        }
        var props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        if exif {
            props[kCGImagePropertyExifDictionary] = [kCGImagePropertyExifDateTimeOriginal: "2024:06:01 12:00:00"]
            props[kCGImagePropertyTIFFDictionary] = [kCGImagePropertyTIFFMake: "Lazarus", kCGImagePropertyTIFFModel: "Test Generator"]
        }
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw GeneratorError("Encoding \(type.identifier) failed") }
        return out as Data
    }

    // MARK: PDF

    private func pdf(pages: Int, seed: UInt64) throws -> Data {
        let out = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let info: [CFString: Any] = [kCGPDFContextTitle: "Lazarus Sample Report", kCGPDFContextCreator: "Lazarus test generator"]
        guard let consumer = CGDataConsumer(data: out),
              let ctx = CGContext(consumer: consumer, mediaBox: &box, info as CFDictionary)
        else { throw GeneratorError("PDF context failed") }
        var rng = SplitMix64(seed: seed)
        for _ in 0..<pages {
            ctx.beginPDFPage(nil)
            for _ in 0..<40 {
                ctx.setFillColor(red: CGFloat(rng.next() % 255) / 255, green: CGFloat(rng.next() % 255) / 255, blue: 0.5, alpha: 1)
                ctx.fill(CGRect(x: Int(rng.next() % 500), y: Int(rng.next() % 700), width: 40, height: 20))
            }
            ctx.endPDFPage()
        }
        ctx.closePDF()
        return out as Data
    }

    // MARK: Movies

    private func movie(fileType: AVFileType, fastStart: Bool, seed: UInt64) throws -> Data {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("lazarus-\(UUID()).\(fileType == .mp4 ? "mp4" : "mov")")
        defer { try? FileManager.default.removeItem(at: url) }
        let (width, height, frames) = (96, 64, 12)

        let writer = try AVAssetWriter(outputURL: url, fileType: fileType)
        writer.shouldOptimizeForNetworkUse = fastStart
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? GeneratorError("startWriting failed") }
        writer.startSession(atSourceTime: .zero)

        var rng = SplitMix64(seed: seed)
        for frame in 0..<frames {
            while !input.isReadyForMoreMediaData { usleep(1000) }
            var buffer: CVPixelBuffer?
            guard let pool = adaptor.pixelBufferPool,
                  CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer
            else { throw GeneratorError("No pixel buffer") }
            CVPixelBufferLockBaseAddress(buffer, [])
            let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            let shade = UInt8(truncatingIfNeeded: rng.next())
            for y in 0..<height {
                for x in 0..<width {
                    let p = base + y * stride + x * 4
                    p[0] = UInt8(truncatingIfNeeded: x * 2 + frame * 10)
                    p[1] = UInt8(truncatingIfNeeded: y * 3)
                    p[2] = shade
                    p[3] = 255
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 12))
        }
        input.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        guard writer.status == .completed else { throw writer.error ?? GeneratorError("Movie writing failed") }
        return try Data(contentsOf: url)
    }
}

extension Data {
    var sha256Hex: String { SHA256.hash(data: self).map { String(format: "%02x", $0) }.joined() }
}
