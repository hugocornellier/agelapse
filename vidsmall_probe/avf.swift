import AVFoundation
Task {
  for p in CommandLine.arguments.dropFirst() {
    let a = AVURLAsset(url: URL(fileURLWithPath: p))
    var s = (p as NSString).lastPathComponent
    do {
      let playable = try await a.load(.isPlayable), readable = try await a.load(.isReadable)
      let export = try await a.load(.isExportable)
      s += " playable=\(playable) readable=\(readable) exportable=\(export)"
      for t in try await a.loadTracks(withMediaType: .video) {
        let fd = try await t.load(.formatDescriptions)
        let c = fd.map { d -> String in let v = CMFormatDescriptionGetMediaSubType(d); return String(bytes: [24,16,8,0].map { UInt8((v >> $0) & 255) }, encoding: .ascii)! }
        let tp = try await t.load(.isPlayable), td = try await t.load(.isDecodable)
        s += " track=\(c) trackPlayable=\(tp) decodable=\(td)"
        let r = try AVAssetReader(asset: a)
        let o = AVAssetReaderTrackOutput(track: t, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        r.add(o); var n = 0
        if r.startReading() { while let b = o.copyNextSampleBuffer() { if CMSampleBufferGetImageBuffer(b) != nil { n += 1 } } }
        s += " readerFrames=\(n) readerStatus=\(r.status.rawValue) err=\((r.error as NSError?)?.code ?? 0)"
      }
      let g = AVAssetImageGenerator(asset: a)
      do { let i = try await g.image(at: CMTime(value: 1, timescale: 2)).image; s += " still=\(i.width)x\(i.height)" } catch { s += " still=ERR(\((error as NSError).code))" }
      let item = await AVPlayerItem(asset: a); let pl = await AVPlayer(playerItem: item)
      for _ in 0..<50 { if await item.status != .unknown { break }; try await Task.sleep(nanoseconds: 100_000_000) }
      s += " playerItem=\(await item.status.rawValue)(1 ready,2 failed) size=\(await item.presentationSize)"
      let out = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
      await item.add(out); await pl.play(); var got = 0
      for _ in 0..<30 { try await Task.sleep(nanoseconds: 50_000_000); let t = await item.currentTime(); if out.hasNewPixelBuffer(forItemTime: t), out.copyPixelBuffer(forItemTime: t, itemTimeForDisplay: nil) != nil { got += 1 } }
      s += " playedPictures=\(got)"
    } catch { s += " ERROR \(error)" }
    print(s)
  }
  exit(0)
}
RunLoop.main.run()
