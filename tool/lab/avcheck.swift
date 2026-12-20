// Lab helper: checks a video the way Apple's media stack sees it.
//   swift tool/lab/avcheck.swift <file> <output prefix>
// Prints the tracks, decodes every picture and sound sample, saves three
// pictures (10 %, 50 %, 90 %) as PNGs, and re-saves the file the way the
// iPhone app does (passthrough export to MP4). Exits 1 when anything fails.
import AVFoundation
import Foundation
import ImageIO
import UniformTypeIdentifiers

func fourCC(_ code: FourCharCode) -> String {
  let bytes = [24, 16, 8, 0].map { UInt8((code >> UInt32($0)) & 0xff) }
  return String(bytes: bytes, encoding: .ascii) ?? "\(code)"
}

func savePNG(_ image: CGImage, _ path: String) {
  let url = URL(fileURLWithPath: path) as CFURL
  guard let dest = CGImageDestinationCreateWithURL(url, UTType.png.identifier as CFString, 1, nil) else { return }
  CGImageDestinationAddImage(dest, image, nil)
  CGImageDestinationFinalize(dest)
}

let args = CommandLine.arguments
let file = URL(fileURLWithPath: args[1])
let prefix = args[2]
var failed = false
let asset = AVURLAsset(url: file)

do {
  let duration = try await asset.load(.duration)
  print("file: \(file.lastPathComponent)")
  print(String(format: "duration: %.3f s", duration.seconds))
  let tracks = try await asset.load(.tracks)
  for t in tracks {
    let fds = try await t.load(.formatDescriptions)
    let codec = fds.first.map { fourCC(CMFormatDescriptionGetMediaSubType($0)) } ?? "?"
    let range = try await t.load(.timeRange)
    let size = try await t.load(.naturalSize)
    print(String(format: "track: %@ %@ %.0fx%.0f start %.3f s length %.3f s", t.mediaType.rawValue, codec,
                 size.width, size.height, range.start.seconds, range.duration.seconds))
  }

  // Decode everything.
  let reader = try AVAssetReader(asset: asset)
  var outputs: [(String, AVAssetReaderTrackOutput)] = []
  for t in tracks where t.mediaType == .video || t.mediaType == .audio {
    let settings: [String: Any] = t.mediaType == .video
      ? [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
      : [AVFormatIDKey: kAudioFormatLinearPCM]
    let output = AVAssetReaderTrackOutput(track: t, outputSettings: settings)
    output.alwaysCopiesSampleData = false
    reader.add(output)
    outputs.append((t.mediaType.rawValue, output))
  }
  reader.startReading()
  var counts = Array(repeating: 0, count: outputs.count)
  var lastTimes = Array(repeating: 0.0, count: outputs.count)
  var active = Set(outputs.indices)
  while !active.isEmpty {
    for i in active.sorted() {
      if let buffer = outputs[i].1.copyNextSampleBuffer() {
        counts[i] += CMSampleBufferGetNumSamples(buffer)
        let start = CMSampleBufferGetPresentationTimeStamp(buffer)
        let length = CMSampleBufferGetDuration(buffer)
        let end = length.isNumeric ? CMTimeAdd(start, length) : start
        if end.isNumeric { lastTimes[i] = max(lastTimes[i], end.seconds) }
      } else {
        active.remove(i)
      }
    }
  }
  if reader.status != .completed {
    failed = true
    print("decode: FAILED \(reader.status.rawValue) \(reader.error?.localizedDescription ?? "")")
  }
  for (i, (kind, _)) in outputs.enumerated() {
    print(String(format: "decoded: %@ %d samples, up to %.3f s", kind, counts[i], lastTimes[i]))
  }

  // Pictures.
  if tracks.contains(where: { $0.mediaType == .video }) {
    let generator = AVAssetImageGenerator(asset: asset)
    generator.appliesPreferredTrackTransform = true
    for fraction in [0.1, 0.5, 0.9] {
      let at = CMTime(seconds: duration.seconds * fraction, preferredTimescale: 600)
      let (image, actual) = try await generator.image(at: at)
      savePNG(image, "\(prefix)-\(Int(fraction * 100)).png")
      print(String(format: "picture: %.1f s (%dx%d)", actual.seconds, image.width, image.height))
    }
  }

  // Re-save like the iPhone app (joining, tidying sound).
  let exported = URL(fileURLWithPath: "\(prefix)-export.mp4")
  try? FileManager.default.removeItem(at: exported)
  if let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) {
    do {
      try await session.export(to: exported, as: .mp4)
      let size = (try? FileManager.default.attributesOfItem(atPath: exported.path)[.size] as? Int) ?? 0
      print("export: OK \(size) bytes")
    } catch {
      failed = true
      print("export: FAILED \(error)")
    }
    try? FileManager.default.removeItem(at: exported)
  }
} catch {
  failed = true
  print("FAILED: \(error)")
}
print(failed ? "RESULT: FAIL" : "RESULT: OK")
exit(failed ? 1 : 0)
