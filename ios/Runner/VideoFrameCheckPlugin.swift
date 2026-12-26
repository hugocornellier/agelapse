import AVFoundation

#if os(iOS)
import Flutter
#else
import FlutterMacOS
#endif

/// Decodes a video from start to end and counts its pictures.
/// Registered via MethodChannel "com.agelapse/video_frame_check".
///
/// The same file is in ios/Runner and macos/Runner; keep them identical.
class VideoFrameCheckPlugin: NSObject, FlutterPlugin {
    /// Checks still decoding, by id. Main thread only.
    private var running: [Int: Check] = [:]

    private final class Check {
        private let lock = NSLock()
        private var cancelled = false

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }

        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }
    }

    static func register(with registrar: FlutterPluginRegistrar) {
        #if os(iOS)
        let messenger = registrar.messenger()
        #else
        let messenger = registrar.messenger
        #endif
        let channel = FlutterMethodChannel(
            name: "com.agelapse/video_frame_check", binaryMessenger: messenger
        )
        registrar.addMethodCallDelegate(VideoFrameCheckPlugin(), channel: channel)
    }

    func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let args = call.arguments as? [String: Any]
        guard let id = args?["id"] as? Int else {
            result(FlutterError(code: "INVALID_ARGS", message: "Missing id", details: nil))
            return
        }
        switch call.method {
        case "countFrames":
            guard let path = args?["path"] as? String else {
                result(FlutterError(code: "INVALID_ARGS", message: "Missing path", details: nil))
                return
            }
            let check = Check()
            running[id] = check
            // Nobody waits for this, and the video plays meanwhile.
            Task.detached(priority: .utility) {
                let reply = await Self.countFrames(path: path, check: check)
                await MainActor.run {
                    self.running[id] = nil
                    result(reply)
                }
            }
        case "cancel":
            running[id]?.cancel()
            result(nil)
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    /// The number of pictures decoded before the end or the first error, and
    /// that error's AVFoundation code (0 if there was none).
    private static func countFrames(path: String, check: Check) async -> [String: Any] {
        var frames = 0
        do {
            let asset = AVURLAsset(url: URL(fileURLWithPath: path))
            guard let track = try await asset.loadTracks(withMediaType: .video).first else {
                return reply(frames, AVError(.fileFormatNotRecognized))
            }
            // True for every damaged file; false says nothing about the file.
            guard try await track.load(.isDecodable) else {
                return reply(frames, AVError(.decoderNotFound))
            }
            let reader = try AVAssetReader(asset: asset)
            // Asking for 8 bit pictures of a 10 bit video doubles the time.
            let format = try await track.load(.formatDescriptions).first
            let bits = format.flatMap {
                CMFormatDescriptionGetExtension(
                    $0, extensionKey: kCMFormatDescriptionExtension_BitsPerComponent)
            } as? Int
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: (bits ?? 8) > 8
                    ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                    : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            ])
            output.alwaysCopiesSampleData = false
            reader.add(output)
            guard reader.startReading() else { return reply(frames, reader.error) }
            var more = true
            while more && !check.isCancelled {
                // Each picture of a 4K video is 12 MB; let go of it at once.
                autoreleasepool {
                    if let sample = output.copyNextSampleBuffer() {
                        if CMSampleBufferGetImageBuffer(sample) != nil { frames += 1 }
                    } else {
                        more = false
                    }
                }
            }
            if check.isCancelled { reader.cancelReading() }
            return reply(frames, reader.status == .failed ? reader.error : nil)
        } catch {
            return reply(frames, error)
        }
    }

    private static func reply(_ frames: Int, _ error: Error?) -> [String: Any] {
        [
            "frames": frames,
            "errorCode": (error as NSError?)?.code ?? 0,
            "error": error?.localizedDescription ?? "",
        ]
    }
}
