import AVFoundation
let sem = DispatchSemaphore(value: 0)
Task {
  for p in CommandLine.arguments.dropFirst() {
    let t0 = Date()
    do {
      let asset = AVURLAsset(url: URL(fileURLWithPath: p))
      let track = try await asset.loadTracks(withMediaType: .video)[0]
      let r = try AVAssetReader(asset: asset)
      let bits = try await track.load(.formatDescriptions).first.flatMap { CMFormatDescriptionGetExtension($0, extensionKey: kCMFormatDescriptionExtension_BitsPerComponent) } as? Int ?? 8
      let o = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: bits > 8 ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
      o.alwaysCopiesSampleData = false; r.add(o); r.startReading()
      var n = 0, empty = 0, last = -1.0
      while let s = o.copyNextSampleBuffer() { if CMSampleBufferGetImageBuffer(s) != nil { n += 1; last = CMSampleBufferGetPresentationTimeStamp(s).seconds } else { empty += 1 } }
      print((p as NSString).lastPathComponent, "decoded", n, "noimage", empty, "status", r.status.rawValue, r.error.map { "\(($0 as NSError).code) \($0.localizedDescription) UNDER \((($0 as NSError).userInfo[NSUnderlyingErrorKey] as? NSError).map{"\($0.domain) \($0.code)"} ?? "none")" } ?? "", "last", last, String(format: "%.2fs", Date().timeIntervalSince(t0)))
    } catch { print(p, "ERR", error) }
  }
  sem.signal()
}
sem.wait()
