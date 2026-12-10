// encode.swift — re-encodes one video for the web with macOS's own encoder.
//
//   encode <input> <output.mp4> <maxWidth> <maxHeight> <bitsPerPixel> <maxBitrate> [poster.jpg]
//
// · scales the video down to fit maxWidth × maxHeight (never up)
// · H.264 High, bitrate from the frame size (bitsPerPixel), capped at maxBitrate
// · at most 30 fps, no audio (the moodboard plays everything muted)
// · "fast start", so playback begins before the whole file has downloaded
// · optional poster: the first frame as a JPEG, same size as the video
// · CODEC=hevc in the environment encodes H.265 (hvc1) instead of H.264
// · if the original is already H.264, fits the box and is smaller than the
//   new file, the original is kept as it is (re-encoding would only add weight)

import AVFoundation
import CoreImage
import ImageIO
import UniformTypeIdentifiers

func fail(_ message: String) -> Never {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    exit(1)
}

let args = CommandLine.arguments
guard args.count >= 7,
      let maxW = Double(args[3]), let maxH = Double(args[4]),
      let bpp = Double(args[5]), let maxBitrate = Double(args[6]) else {
    fail("usage: encode <input> <output.mp4> <maxWidth> <maxHeight> <bitsPerPixel> <maxBitrate> [poster.jpg]")
}
let inputURL = URL(fileURLWithPath: args[1])
let outputURL = URL(fileURLWithPath: args[2])
let posterURL = args.count >= 8 ? URL(fileURLWithPath: args[7]) : nil

let asset = AVURLAsset(url: inputURL)
guard let track = asset.tracks(withMediaType: .video).first else { fail("no video track: \(args[1])") }

// Displayed size (rotation applied), then fit inside the box, even numbers for H.264
let shown = track.naturalSize.applying(track.preferredTransform)
let srcW = abs(shown.width), srcH = abs(shown.height)
let scale = min(1.0, maxW / srcW, maxH / srcH)
func even(_ v: Double) -> Int { max(2, Int((v / 2).rounded()) * 2) }
let outW = even(srcW * scale), outH = even(srcH * scale)

let useHEVC = ProcessInfo.processInfo.environment["CODEC"] == "hevc"
let fps = min(30.0, Double(track.nominalFrameRate > 0 ? track.nominalFrameRate : 30))
let bitrate = Int(min(maxBitrate, max(400_000, Double(outW * outH) * fps * bpp)))

// Video composition: applies the rotation and scales each frame to the output size
let composition = AVMutableVideoComposition(asset: asset) { request in
    let img = request.sourceImage
    let sx = Double(outW) / img.extent.width, sy = Double(outH) / img.extent.height
    request.finish(with: img.transformed(by: CGAffineTransform(scaleX: sx, y: sy)), context: nil)
}
composition.renderSize = CGSize(width: outW, height: outH)
composition.frameDuration = CMTime(value: 1, timescale: CMTimeScale(fps.rounded()))

// Reader
let reader: AVAssetReader
do { reader = try AVAssetReader(asset: asset) } catch { fail("reader: \(error)") }
let output = AVAssetReaderVideoCompositionOutput(
    videoTracks: [track],
    videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
output.videoComposition = composition
output.alwaysCopiesSampleData = false
guard reader.canAdd(output) else { fail("reader can't add output") }
reader.add(output)

// Writer
try? FileManager.default.removeItem(at: outputURL)
let writer: AVAssetWriter
do { writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4) } catch { fail("writer: \(error)") }
writer.shouldOptimizeForNetworkUse = true
var compression: [String: Any] = [
    AVVideoAverageBitRateKey: bitrate,
    AVVideoMaxKeyFrameIntervalKey: Int(fps * 2),
    AVVideoAllowFrameReorderingKey: true,
]
compression[AVVideoProfileLevelKey] = useHEVC ? "HEVC_Main_AutoLevel" : AVVideoProfileLevelH264HighAutoLevel
let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
    AVVideoCodecKey: useHEVC ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
    AVVideoWidthKey: outW,
    AVVideoHeightKey: outH,
    AVVideoCompressionPropertiesKey: compression,
])
input.expectsMediaDataInRealTime = false
guard writer.canAdd(input) else { fail("writer can't add input") }
writer.add(input)

guard reader.startReading() else { fail("start reading: \(String(describing: reader.error))") }
guard writer.startWriting() else { fail("start writing: \(String(describing: writer.error))") }
writer.startSession(atSourceTime: .zero)

let done = DispatchSemaphore(value: 0)
let queue = DispatchQueue(label: "encode")
// Frame rate cap: drop frames closer together than 1/fps (60 fps → 30 fps)
let minGap = 1.0 / fps * 0.9
var lastTime = -Double.infinity
input.requestMediaDataWhenReady(on: queue) {
    while input.isReadyForMoreMediaData {
        guard let sample = output.copyNextSampleBuffer() else {
            // No more frames: close the file, once
            input.markAsFinished()
            writer.finishWriting { done.signal() }
            return
        }
        let t = CMSampleBufferGetPresentationTimeStamp(sample).seconds
        if t - lastTime < minGap { continue }
        lastTime = t
        if !input.append(sample) {
            reader.cancelReading()
            input.markAsFinished()
            writer.finishWriting { done.signal() }
            return
        }
    }
}
done.wait()

if reader.status == .failed { fail("read failed: \(String(describing: reader.error))") }
if writer.status != .completed { fail("write failed: \(String(describing: writer.error))") }

// Poster: first frame, same size as the video
if let posterURL {
    let gen = AVAssetImageGenerator(asset: asset)
    gen.appliesPreferredTrackTransform = true
    gen.maximumSize = CGSize(width: outW, height: outH)
    gen.requestedTimeToleranceBefore = .zero
    gen.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 10)
    do {
        let image = try gen.copyCGImage(at: .zero, actualTime: nil)
        try? FileManager.default.removeItem(at: posterURL)
        guard let dest = CGImageDestinationCreateWithURL(posterURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            fail("poster: can't create \(posterURL.path)")
        }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.72] as CFDictionary)
        if !CGImageDestinationFinalize(dest) { fail("poster: can't write \(posterURL.path)") }
    } catch {
        fail("poster: \(error)")
    }
}

// Keep the original when it is already light enough and plays everywhere
func fileSize(_ url: URL) -> Int {
    (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
}
let isH264 = (track.formatDescriptions as! [CMFormatDescription]).first
    .map { CMFormatDescriptionGetMediaSubType($0) == kCMVideoCodecType_H264 } ?? false
if !useHEVC, scale >= 1.0, isH264, fileSize(inputURL) < fileSize(outputURL) {
    try? FileManager.default.removeItem(at: outputURL)
    do { try FileManager.default.copyItem(at: inputURL, to: outputURL) } catch { fail("copy: \(error)") }
    print("\(outW)x\(outH) original kept (already lighter)")
} else {
    print("\(outW)x\(outH) \(bitrate / 1000)kbps")
}
