import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import Security
import os

/// LOCAL: the P1P/P1S camera. These printers have no RTSP stream and report no
/// `ipcam.rtsp_url`. Their camera is a TLS socket on port 6000: after an
/// 80-byte sign-in (user "bblp" and the LAN access code), each picture arrives
/// as a 16-byte header (little-endian payload length first) and one JPEG.
///
/// The player and all camera screens work with a camera address string. For
/// these printers it is the synthetic `bambujpeg://<host>:6000/`, which only
/// this file connects to.
enum StudioP1Camera {
    static let scheme = "bambujpeg"
    static let port: UInt16 = 6000
    /// The JPEG sizes seen from a P1S are well under 1 MB; anything far larger is not a picture.
    static let maximumPicture = 4 << 20

    static func url(host: String) -> String { "\(scheme)://\(host):\(port)/" }

    static func isP1Series(_ snapshot: StudioPrinterSnapshot?) -> Bool {
        guard let snapshot else { return false }
        if ["C11", "C12"].contains(snapshot.printerModel ?? "") { return true }
        return ["Bambu Lab P1S", "Bambu Lab P1P"].contains(snapshot.productName ?? "")
    }

    static func isCameraURL(_ url: String) -> Bool { url.hasPrefix(scheme + "://") }

    static func valid(_ url: String, host: String) -> Bool {
        !host.isEmpty && host.utf8.allSatisfy({ (33...126).contains($0) }) && !host.contains("/") && url == self.url(host: host)
    }

    /// The sign-in: four little-endian words (0x40, 0x3000, 0, 0), then the
    /// user name and access code, each in a zero-padded 32-byte field.
    static func authentication(accessCode: String) -> Data? {
        let user = Data("bblp".utf8), code = Data(accessCode.utf8)
        guard !code.isEmpty, code.count <= 32 else { return nil }
        var data = Data()
        for word: UInt32 in [0x40, 0x3000, 0, 0] { withUnsafeBytes(of: word.littleEndian) { data.append(contentsOf: $0) } }
        data.append(user); data.append(Data(count: 32 - user.count))
        data.append(code); data.append(Data(count: 32 - code.count))
        return data
    }

    /// Splits the byte stream into JPEG pictures.
    struct Reader {
        enum Failure: Error { case malformed }
        private var buffer = Data()

        mutating func append(_ chunk: Data) throws -> [Data] {
            buffer.append(chunk)
            var pictures: [Data] = []
            while buffer.count >= 16 {
                let start = buffer.startIndex
                let length = Int(buffer[start]) | Int(buffer[start + 1]) << 8 | Int(buffer[start + 2]) << 16 | Int(buffer[start + 3]) << 24
                guard length > 4, length <= StudioP1Camera.maximumPicture else { throw Failure.malformed }
                guard buffer.count >= 16 + length else { break }
                let picture = buffer.subdata(in: (start + 16)..<(start + 16 + length))
                buffer = buffer.subdata(in: (start + 16 + length)..<buffer.endIndex)
                // A JPEG starts with FF D8; anything else means we lost our place in the stream.
                guard picture.count > 4, picture[picture.startIndex] == 0xFF, picture[picture.startIndex + 1] == 0xD8 else {
                    throw Failure.malformed
                }
                pictures.append(picture)
            }
            return pictures
        }
    }

    /// One JPEG as a display-ready, uncompressed sample (decoded here, so the
    /// display layer never has to decode JPEG itself).
    static func sample(jpeg: Data, at uptime: TimeInterval) -> CMSampleBuffer? {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let width = image.width, height = image.height
        guard width > 0, height > 0, width <= 8192, height <= 8192 else { return nil }
        var pixelBuffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                                           kCVPixelBufferCGImageCompatibilityKey: true,
                                           kCVPixelBufferCGBitmapContextCompatibilityKey: true]
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &pixelBuffer) == kCVReturnSuccess,
              let pixelBuffer else { return nil }
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let context = CGContext(data: CVPixelBufferGetBaseAddress(pixelBuffer), width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixelBuffer, formatDescriptionOut: &format) == noErr,
              let format else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(seconds: uptime, preferredTimescale: 90_000),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixelBuffer, formatDescription: format,
                                                       sampleTiming: &timing, sampleBufferOut: &sample) == noErr,
              let sample else { return nil }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let first = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(first, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }

    private static let log = Logger(subsystem: "org.polyform.Studio", category: "camera-playback")

    /// The P1 counterpart of StudioLANCameraStream.run: connect, sign in, and
    /// hand each picture to the sink until stopped. A dropped connection
    /// reconnects at most once per 10 s.
    static func run(host: String, serial: String, accessCode: String, chain: [Data], url: String, remote: Bool,
                    sink: StudioCameraFrameSink, events: @escaping StudioLANCameraPlayer.StreamEvents) async -> String {
        guard valid(url, host: host) else { return "The printer doesn't report a usable camera address." }
        guard !remote else { return "The P1-series camera works only on the same network as the printer." }
        guard let anchors = try? StudioPrinterTrust.bundledAnchors() else { return "The printer certificate bundle is missing." }
        guard let signIn = authentication(accessCode: accessCode) else { return "The access code can't be used for the camera." }
        var lastReopen: TimeInterval?
        var everPlayed = false
        while true {
            let (ended, played) = await playOnce(host: host, serial: serial, chain: chain, anchors: anchors,
                                                  signIn: signIn, sink: sink)
            everPlayed = everPlayed || played
            guard let lost = ended else { return "" }
            let now = ProcessInfo.processInfo.systemUptime
            // A first connection that never showed a picture ends playback: a
            // refusal or a wrong code would otherwise reconnect forever.
            guard played || everPlayed, lastReopen.map({ now - $0 >= StudioLANCameraStream.minimumReopenInterval }) ?? true else { return lost }
            lastReopen = now
            log.info("P1 camera reconnecting")
            await sink.settle()
            await events(.reconnecting)
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, sink.isOpen else { return "" }
        }
    }

    /// nil: stopped by the player. Otherwise why the connection ended.
    private static func playOnce(host: String, serial: String, chain: [Data], anchors: [SecCertificate],
                                 signIn: Data, sink: StudioCameraFrameSink) async -> (String?, Bool) {
        let session = StudioCameraTLSSession(host: host, serial: serial, intermediates: Array(chain.dropFirst()),
                                             anchors: anchors, port: port)
        defer { session.close() }
        var played = false
        do {
            try await session.open()
            try await session.send(signIn)
            sink.newSession()
            var reader = Reader()
            while !Task.isCancelled, sink.isOpen {
                // The P1S may send a picture only every few seconds while idle.
                let chunk = try await session.receiveChunk(timeout: 15)
                let now = ProcessInfo.processInfo.systemUptime
                let samples = try reader.append(chunk).compactMap { sample(jpeg: $0, at: now) }
                guard !samples.isEmpty else { continue }
                let stamp = UInt32(truncatingIfNeeded: Int64((now * 90_000).rounded()))
                let submitted = sink.submit(samples.map { .init(sample: $0, timestamp: stamp, keyframe: true) })
                if submitted.failed { return (StudioLANCameraFailureText.display, played) }
                guard submitted.accepted else { return (nil, played) }
                played = true
            }
            return (nil, played)
        } catch is CancellationError {
            return (nil, played)
        } catch StudioCameraAccessCheck.Failure.trust {
            return ("The camera's certificate didn't match this printer.", played)
        } catch StudioCameraAccessCheck.Failure.timeout {
            return (played ? "The camera stopped sending pictures." : "The camera didn't send a picture. Check the access code, and that LAN-only liveview is on at the printer.", played)
        } catch is Reader.Failure {
            return ("The camera sent something that isn't a picture.", played)
        } catch {
            if Task.isCancelled || !sink.isOpen { return (nil, played) }
            return (played ? "The camera connection ended." : "The printer closed the camera connection. Check the access code, and that LAN-only liveview is on at the printer.", played)
        }
    }

    /// The camera check for these printers: sign in and wait for one picture.
    static func check(host: String, serial: String, accessCode: String, chain: [Data], url: String) async -> StudioCameraAccessResult {
        guard valid(url, host: host) else { return .init(outcome: .failed("The printer doesn't report a usable camera address.")) }
        guard let anchors = try? StudioPrinterTrust.bundledAnchors() else {
            return .init(outcome: .failed("The printer certificate bundle is missing. Reinstall this version of Polyform Slicer."))
        }
        guard let signIn = authentication(accessCode: accessCode) else { return .init(outcome: .failed("The access code can't be used for the camera.")) }
        let session = StudioCameraTLSSession(host: host, serial: serial, intermediates: Array(chain.dropFirst()),
                                             anchors: anchors, port: port)
        defer { session.close() }
        do {
            try await session.open()
            try await session.send(signIn)
            var reader = Reader()
            let deadline = ProcessInfo.processInfo.systemUptime + 15
            while ProcessInfo.processInfo.systemUptime < deadline {
                let chunk = try await session.receiveChunk(timeout: max(1, deadline - ProcessInfo.processInfo.systemUptime))
                if let first = try reader.append(chunk).first, sample(jpeg: first, at: 0) != nil {
                    var result = StudioCameraAccessResult(outcome: .accepted)
                    result.codecs = ["JPEG"]
                    return result
                }
            }
            return .init(outcome: .failed("The camera didn't send a picture within 15 seconds."))
        } catch StudioCameraAccessCheck.Failure.trust {
            return .init(outcome: .failed("The camera's certificate didn't match this printer."))
        } catch StudioCameraAccessCheck.Failure.timeout {
            return .init(outcome: .failed("The camera didn't send a picture within 15 seconds."))
        } catch {
            return .init(outcome: .failed("The printer closed the camera connection. Check the access code, and that LAN-only liveview is on at the printer."))
        }
    }
}
