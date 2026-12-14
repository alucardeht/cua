import AppKit
import ApplicationServices
import CoreGraphics
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import ImageIO
import ObjectiveC
import QuartzCore
import ScreenCaptureKit
import UniformTypeIdentifiers

// MARK: - Persistent ScreenCaptureKit Stream & Frame Buffer

final class StreamSlot: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let windowID: Int
    let lock = NSCondition()
    var stream: SCStream?
    var latestCGImage: CGImage?
    var latestPixelBuffer: CVPixelBuffer?
    var latestTimestamp: Date = .distantPast
    var lastAccess: Date = Date()
    var configuredSize: CGSize = .zero
    var expectedWindowSize: CGSize = .zero
    var frameGen: UInt64 = 0

    init(windowID: Int) {
        self.windowID = windowID
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.lock()
        if self.stream === stream {
            self.stream = nil
            lock.broadcast()
        }
        lock.unlock()
    }

    func setStream(_ stream: SCStream?, configuredSize: CGSize, expectedWindowSize: CGSize) {
        lock.lock()
        self.stream = stream
        self.configuredSize = configuredSize
        self.expectedWindowSize = expectedWindowSize
        lock.broadcast()
        lock.unlock()
    }

    func currentStream() -> SCStream? {
        lock.lock()
        defer { lock.unlock() }
        return stream
    }

    func takeStream() -> SCStream? {
        lock.lock()
        defer { lock.unlock() }
        let s = stream
        stream = nil
        lock.broadcast()
        return s
    }

    func currentFrameGen() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return frameGen
    }

    func waitForNewFrame(afterGen: UInt64, timeoutSec: Double) -> (changed: Bool, gen: UInt64) {
        let clampedTimeout = max(0.0, timeoutSec)
        let deadline = Date().addingTimeInterval(clampedTimeout)
        lock.lock()
        defer { lock.unlock() }
        while frameGen == afterGen && stream != nil {
            if Date() >= deadline {
                break
            }
            lock.wait(until: deadline)
        }
        return (frameGen != afterGen, frameGen)
    }

    func snapshotImage(maxAgeMs: Double? = nil, expectedSize: CGSize? = nil) -> CGImage? {
        lock.lock()
        lastAccess = Date()
        if let exp = expectedSize, exp.width > 0, exp.height > 0, expectedWindowSize.width > 0, expectedWindowSize.height > 0 {
            if abs(exp.width - expectedWindowSize.width) > 4.0 || abs(exp.height - expectedWindowSize.height) > 4.0 {
                lock.unlock()
                return nil
            }
        }
        if let maxAge = maxAgeMs {
            let ageMs = Date().timeIntervalSince(latestTimestamp) * 1000.0
            if ageMs > maxAge {
                lock.unlock()
                return nil
            }
        }
        if let cached = latestCGImage {
            lock.unlock()
            return cached
        }
        let pb = latestPixelBuffer
        lock.unlock()
        guard let pixelBuf = pb, let cg = cgImageFromPixelBuffer(pixelBuf) else {
            return nil
        }
        lock.lock()
        if latestPixelBuffer === pixelBuf {
            latestCGImage = cg
        }
        lock.unlock()
        return cg
    }

    func updateImage(_ cg: CGImage) {
        lock.lock()
        latestCGImage = cg
        latestPixelBuffer = nil
        latestTimestamp = Date()
        lastAccess = Date()
        frameGen &+= 1
        lock.broadcast()
        lock.unlock()
    }

    func updatePixelBuffer(_ pb: CVPixelBuffer) {
        lock.lock()
        latestPixelBuffer = pb
        latestCGImage = nil
        latestTimestamp = Date()
        frameGen &+= 1
        lock.broadcast()
        lock.unlock()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let first = attachments.first,
           let statusRaw = first[.status] as? Int,
           let status = SCFrameStatus(rawValue: statusRaw),
           status != .complete {
            return
        }
        guard let pixelBuf = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        // Retain CVPixelBuffer lazily (zero CPU BGRA memcpy until snapshotImage() is actually requested)
        updatePixelBuffer(pixelBuf)
    }
}

func cgImageFromPixelBuffer(_ pixelBuf: CVPixelBuffer) -> CGImage? {
    CVPixelBufferLockBaseAddress(pixelBuf, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pixelBuf, .readOnly) }
    guard let baseAddr = CVPixelBufferGetBaseAddress(pixelBuf) else { return nil }
    let width = CVPixelBufferGetWidth(pixelBuf)
    let height = CVPixelBufferGetHeight(pixelBuf)
    let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuf)
    guard width > 0, height > 0 else { return nil }
    let byteCount = bytesPerRow * height
    let data = Data(bytes: baseAddr, count: byteCount)
    guard let provider = CGDataProvider(data: data as CFData) else { return nil }
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    return CGImage(
        width: width,
        height: height,
        bitsPerComponent: 8,
        bitsPerPixel: 32,
        bytesPerRow: bytesPerRow,
        space: colorSpace,
        bitmapInfo: bitmapInfo,
        provider: provider,
        decode: nil,
        shouldInterpolate: false,
        intent: .defaultIntent
    )
}

final class CaptureManager: @unchecked Sendable {
    static let shared = CaptureManager()
    private let lock = NSLock()
    private var slots: [Int: StreamSlot] = [:]
    private let sampleQueue = DispatchQueue(label: "cua.macos.sck.sample", qos: .userInteractive)
    private let hwQueue = DispatchQueue(label: "cua.macos.hwcap", qos: .userInitiated)
    private var hwTimedOutUntil: Date = .distantPast
    private var sckTimedOutUntil: Date = .distantPast
    private var lastRoiHashByWindow: [Int: UInt64] = [:]
    private var lastInlineImageHashByWindow: [Int: UInt64] = [:]

    func reapIdleStreams(maxIdleSeconds: TimeInterval = 20.0) {
        let now = Date()
        var toStop: [StreamSlot] = []
        lock.lock()
        for (wid, slot) in slots {
            slot.lock.lock()
            let idle = now.timeIntervalSince(slot.lastAccess)
            slot.lock.unlock()
            if idle > maxIdleSeconds {
                toStop.append(slot)
                slots.removeValue(forKey: wid)
            }
        }
        lock.unlock()
        for slot in toStop {
            if let stream = slot.takeStream() {
                Task { try? await stream.stopCapture() }
            }
        }
    }

    func activeWindowIDs() -> Set<Int> {
        lock.lock()
        let ids = Set(slots.keys).union(lastRoiHashByWindow.keys).union(lastInlineImageHashByWindow.keys)
        lock.unlock()
        return ids
    }

    func hasActiveStream(windowID: Int) -> Bool {
        lock.lock()
        let slot = slots[windowID]
        lock.unlock()
        return slot?.currentStream() != nil
    }

    func currentFrameGen(windowID: Int) -> UInt64 {
        lock.lock()
        let slot = slots[windowID]
        lock.unlock()
        return slot?.currentFrameGen() ?? 0
    }

    func waitForNewFrame(windowID: Int, afterGen: UInt64, timeoutSec: Double) -> (changed: Bool, gen: UInt64) {
        lock.lock()
        let slot = slots[windowID]
        lock.unlock()
        guard let activeSlot = slot, activeSlot.currentStream() != nil else {
            return (false, afterGen)
        }
        return activeSlot.waitForNewFrame(afterGen: afterGen, timeoutSec: timeoutSec)
    }

    func closeStream(windowID: Int? = nil) {
        var toStop: [StreamSlot] = []
        lock.lock()
        if let wid = windowID {
            if let slot = slots.removeValue(forKey: wid) {
                toStop.append(slot)
            }
            lastRoiHashByWindow.removeValue(forKey: wid)
            lastInlineImageHashByWindow.removeValue(forKey: wid)
        } else {
            toStop = Array(slots.values)
            slots.removeAll()
            lastRoiHashByWindow.removeAll()
            lastInlineImageHashByWindow.removeAll()
            hwTimedOutUntil = .distantPast
            sckTimedOutUntil = .distantPast
        }
        lock.unlock()
        for slot in toStop {
            if let stream = slot.takeStream() {
                let sem = DispatchSemaphore(value: 0)
                Task {
                    try? await stream.stopCapture()
                    sem.signal()
                }
                _ = sem.wait(timeout: .now() + 1.0)
            }
        }
    }

    private func getOrCreateSlot(windowID: Int) -> StreamSlot {
        lock.lock()
        defer { lock.unlock() }
        if let s = slots[windowID] {
            return s
        }
        let s = StreamSlot(windowID: windowID)
        slots[windowID] = s
        return s
    }

    private func matchesExpectedBounds(_ cg: CGImage, expectedSize: CGSize?) -> Bool {
        guard let exp = expectedSize, exp.width > 0, exp.height > 0 else { return true }
        let ew = Double(exp.width)
        let eh = Double(exp.height)
        let cw = Double(cg.width)
        let ch = Double(cg.height)
        let match1x = abs(cw - ew) <= 8.0 && abs(ch - eh) <= 8.0
        let match2x = abs(cw - ew * 2.0) <= 16.0 && abs(ch - eh * 2.0) <= 16.0
        return match1x || match2x
    }

    private func captureHWWithTimeout(windowID: UInt32, timeoutSec: Double = 0.45) -> CGImage? {
        lock.lock()
        let disabled = Date() < hwTimedOutUntil
        lock.unlock()
        if disabled { return nil }

        let boxLock = NSLock()
        let box = AsyncBox<CGImage?>(nil)
        let sem = DispatchSemaphore(value: 0)
        hwQueue.async {
            let img = SkyLightBridge.shared.hwCaptureWindow(windowID: windowID, options: kHWCaptureShadowFreeNominal)
            boxLock.lock()
            box.value = img
            boxLock.unlock()
            sem.signal()
        }
        if sem.wait(timeout: .now() + timeoutSec) == .timedOut {
            lock.lock()
            hwTimedOutUntil = Date().addingTimeInterval(15.0)
            lock.unlock()
            return nil
        }
        boxLock.lock()
        let result = box.value
        boxLock.unlock()
        return result
    }

    func captureCGImage(windowID: Int, maxEdge: Int = 1280, preferCachedMaxAgeMs: Double = 180.0, expectedSize: CGSize? = nil) -> (CGImage, String)? {
        guard CGPreflightScreenCaptureAccess() else { return nil }
        lock.lock()
        let existingSlot = slots[windowID]
        lock.unlock()

        if let slot = existingSlot {
            if let exp = expectedSize, exp.width > 0, exp.height > 0 {
                slot.lock.lock()
                let prevExp = slot.expectedWindowSize
                slot.lock.unlock()
                if prevExp.width > 0, prevExp.height > 0,
                   (abs(exp.width - prevExp.width) > 4.0 || abs(exp.height - prevExp.height) > 4.0) {
                    closeStream(windowID: windowID)
                } else if let img = slot.snapshotImage(maxAgeMs: preferCachedMaxAgeMs, expectedSize: expectedSize) {
                    return (img, "scstream_ram")
                }
            } else if let img = slot.snapshotImage(maxAgeMs: preferCachedMaxAgeMs) {
                return (img, "scstream_ram")
            }
        }

        // Fast zero-shadow hardware window capture (~10-35ms) when window is not display-edge clipped
        var clippedHWFallback: CGImage? = nil
        if let hw = captureHWWithTimeout(windowID: UInt32(windowID), timeoutSec: 0.45) {
            if matchesExpectedBounds(hw, expectedSize: expectedSize) {
                return (hw, "slshw_capture")
            }
            clippedHWFallback = hw
        }

        // Fallback to ScreenCaptureKit (with tight 0.45s ceiling) for off-screen / clipped windows
        lock.lock()
        let isSCKTimedOut = Date() < sckTimedOutUntil
        lock.unlock()

        if !isSCKTimedOut {
            let resLock = NSLock()
            let resultBox = AsyncBox<(CGImage, String)?>(nil)
            let sem = DispatchSemaphore(value: 0)
            Task {
                var signaled = false
                func finish(_ img: CGImage?, _ kind: String) {
                    let shouldSignal: Bool = resLock.withLock {
                        if signaled { return false }
                        if let cg = img {
                            resultBox.value = (cg, kind)
                        }
                        signaled = true
                        return true
                    }
                    if shouldSignal { sem.signal() }
                }
                defer {
                    finish(nil, "")
                }

                guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false),
                      let scWin = content.windows.first(where: { Int($0.windowID) == windowID }) else {
                    return
                }
                let rawW = max(2, Int(scWin.frame.width))
                let rawH = max(2, Int(scWin.frame.height))
                let ratio = min(1.0, Double(maxEdge) / Double(max(rawW, rawH)))
                let targetW = max(2, (Int(Double(rawW) * ratio) / 2) * 2)
                let targetH = max(2, (Int(Double(rawH) * ratio) / 2) * 2)

                let cfg = SCStreamConfiguration()
                cfg.width = targetW
                cfg.height = targetH
                cfg.pixelFormat = kCVPixelFormatType_32BGRA
                cfg.showsCursor = false
                cfg.scalesToFit = true
                cfg.capturesAudio = false
                if #available(macOS 13.0, *) {
                    cfg.excludesCurrentProcessAudio = true
                }
                cfg.queueDepth = 2
                cfg.minimumFrameInterval = CMTime(value: 1, timescale: 15)

                let filter = SCContentFilter(desktopIndependentWindow: scWin)
                let slot = self.getOrCreateSlot(windowID: windowID)

                // Instant cold capture via SCScreenshotManager first (does not wait for window dirty-rect repaint)
                if #available(macOS 14.0, *) {
                    if let shot = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) {
                        slot.updateImage(shot)
                        finish(shot, "scscreenshot")
                    }
                }

                // Warm up persistent SCStream purely in background after immediate shot is delivered
                if slot.currentStream() == nil {
                    let stream = SCStream(filter: filter, configuration: cfg, delegate: slot)
                    if (try? stream.addStreamOutput(slot, type: .screen, sampleHandlerQueue: self.sampleQueue)) != nil {
                        slot.setStream(stream, configuredSize: CGSize(width: targetW, height: targetH), expectedWindowSize: scWin.frame.size)
                        do {
                            try await stream.startCapture()
                        } catch {
                            _ = slot.takeStream()
                        }
                        if slot.currentStream() != nil {
                            for _ in 0..<12 {
                                if let ready = slot.snapshotImage() {
                                    finish(ready, "scstream_cold_first")
                                    return
                                }
                                try? await Task.sleep(nanoseconds: 10_000_000)
                            }
                        }
                    }
                }

                if let stale = slot.snapshotImage() {
                    finish(stale, "scstream_stale")
                }
            }
            let waitRes = sem.wait(timeout: .now() + 0.45)
            if waitRes == .timedOut {
                lock.lock()
                if Date() < hwTimedOutUntil {
                    sckTimedOutUntil = Date().addingTimeInterval(15.0)
                }
                lock.unlock()
            }
            resLock.lock()
            let fetched = resultBox.value
            resLock.unlock()
            if let pair = fetched {
                return pair
            }
        }
        if let cliCG = captureViaScreencaptureCLI(windowID: windowID) {
            return (cliCG, "screencapture_fallback")
        }
        if let hwFallback = clippedHWFallback {
            return (hwFallback, "slshw_capture_clipped")
        }
        return nil
    }

    private func captureViaScreencaptureCLI(windowID: Int) -> CGImage? {
        let tmpURL = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cua_sc_\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: tmpURL) }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        proc.arguments = ["-x", "-o", "-l", String(windowID), tmpURL.path]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        let doneSem = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in doneSem.signal() }
        do {
            try proc.run()
        } catch {
            return nil
        }
        if doneSem.wait(timeout: .now() + 3.0) == .timedOut {
            proc.terminate()
            _ = doneSem.wait(timeout: .now() + 0.5)
            return nil
        }
        guard proc.terminationStatus == 0,
              let src = CGImageSourceCreateWithURL(tmpURL as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return nil
        }
        return cg
    }

    func captureJPEG(windowID: Int, maxEdge: Int = 1280, quality: Double = 0.72, preferCachedMaxAgeMs: Double = 180.0, crop: CGRect? = nil, targetCoordSize: CGSize? = nil, expectedSize: CGSize? = nil) -> (Data, Int, Int, String, CGImage)? {
        guard let (rawCG, sourceKind) = captureCGImage(windowID: windowID, maxEdge: maxEdge, preferCachedMaxAgeMs: preferCachedMaxAgeMs, expectedSize: expectedSize) else {
            return nil
        }
        let prepared = prepareCGImage(rawCG, maxEdge: maxEdge, exactTargetSize: targetCoordSize, crop: crop)
        guard let (data, w, h) = encodeJPEG(prepared, quality: quality) else {
            return nil
        }
        return (data, w, h, sourceKind, prepared)
    }

    func renderGrayscale64x64(_ rawCG: CGImage) -> [UInt8]? {
        let side = 64
        var gray = [UInt8](repeating: 0, count: side * side)
        guard let cs = CGColorSpace(name: CGColorSpace.linearGray),
              let ctx = CGContext(data: &gray, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side, space: cs, bitmapInfo: 0) else {
            return nil
        }
        ctx.interpolationQuality = .low
        ctx.draw(rawCG, in: CGRect(x: 0, y: 0, width: side, height: side))
        return gray
    }

    func hashGray64x64(_ gray: [UInt8]) -> UInt64 {
        var hash: UInt64 = 14695981039346656037
        for b in gray {
            hash ^= UInt64(b)
            hash &*= 1099511628211
        }
        return hash
    }

    func hashCGImage64x64(_ rawCG: CGImage) -> UInt64? {
        guard let gray = renderGrayscale64x64(rawCG) else { return nil }
        return hashGray64x64(gray)
    }

    /// Detects flat/solid blank or crashed renderer tabs from a 64x64 grayscale buffer (ignoring outer borders).
    func isUniformFlatGray64(_ gray: [UInt8]) -> Bool {
        let side = 64
        guard gray.count == side * side else { return false }
        var hist = [Int](repeating: 0, count: 256)
        var total = 0
        for y in stride(from: 6, to: side - 6, by: 2) {
            let rowOff = y * side
            for x in stride(from: 6, to: side - 6, by: 2) {
                hist[Int(gray[rowOff + x])] += 1
                total += 1
            }
        }
        guard total > 0 else { return false }
        var acc = 0
        let half = total / 2
        var median = 0
        for v in 0..<256 {
            acc += hist[v]
            if acc > half {
                median = v
                break
            }
        }
        let lo = max(0, median - 6)
        let hi = min(255, median + 6)
        var nearCount = 0
        for v in lo...hi {
            nearCount += hist[v]
        }
        return (nearCount * 100) >= (total * 92)
    }

    /// Detects flat/solid blank or crashed renderer tabs (ignoring thin outer window/scrollbar borders).
    func isUniformFlatFrame(_ rawCG: CGImage) -> Bool {
        guard let gray = renderGrayscale64x64(rawCG) else { return false }
        return isUniformFlatGray64(gray)
    }

    func recordObservedRoiAndCheckFlat(windowID: Int, cg: CGImage, checkFlat: Bool = false) -> (isFlat: Bool, hash: UInt64?) {
        guard let gray = renderGrayscale64x64(cg) else { return (false, nil) }
        let h = hashGray64x64(gray)
        lock.lock()
        lastRoiHashByWindow[windowID] = h
        lock.unlock()
        return (checkFlat ? isUniformFlatGray64(gray) : false, h)
    }

    @discardableResult
    func recordObservedRoiHash(windowID: Int, cg: CGImage, checkFlat: Bool = false) -> Bool {
        return recordObservedRoiAndCheckFlat(windowID: windowID, cg: cg, checkFlat: checkFlat).isFlat
    }

    func recordObservedRoiHash(windowID: Int, hash: UInt64) {
        lock.lock()
        lastRoiHashByWindow[windowID] = hash
        lock.unlock()
    }

    func lastObservedRoiHash(windowID: Int) -> UInt64? {
        lock.lock()
        defer { lock.unlock() }
        return lastRoiHashByWindow[windowID]
    }

    func recordInlineImageHash(windowID: Int, hash: UInt64) {
        lock.lock()
        lastInlineImageHashByWindow[windowID] = hash
        lock.unlock()
    }

    func lastInlineImageHash(windowID: Int) -> UInt64? {
        lock.lock()
        defer { lock.unlock() }
        return lastInlineImageHashByWindow[windowID]
    }

    func quickRoiSignature(windowID: Int, maxEdge: Int = 640, expectedSize: CGSize? = nil) -> UInt64? {
        guard let (rawCG, _) = captureCGImage(windowID: windowID, maxEdge: maxEdge, preferCachedMaxAgeMs: 0.0, expectedSize: expectedSize) else {
            return nil
        }
        return hashCGImage64x64(rawCG)
    }
}

func computeCoordSpace(winBounds: CGRect, maxEdge: Int) -> CGSize {
    let rawW = max(2.0, Double(winBounds.width))
    let rawH = max(2.0, Double(winBounds.height))
    let ratio = min(1.0, Double(maxEdge) / max(rawW, rawH))
    let tw = max(2, (Int(rawW * ratio) / 2) * 2)
    let th = max(2, (Int(rawH * ratio) / 2) * 2)
    return CGSize(width: tw, height: th)
}

func prepareCGImage(_ cg: CGImage, maxEdge: Int, exactTargetSize: CGSize? = nil, crop: CGRect? = nil) -> CGImage {
    let w = cg.width
    let h = cg.height
    var desiredW = w
    var desiredH = h
    if let exact = exactTargetSize, Int(exact.width) > 0, Int(exact.height) > 0 {
        desiredW = Int(exact.width)
        desiredH = Int(exact.height)
    } else if max(w, h) > maxEdge {
        let ratio = Double(maxEdge) / Double(max(w, h))
        desiredW = max(2, (Int(Double(w) * ratio) / 2) * 2)
        desiredH = max(2, (Int(Double(h) * ratio) / 2) * 2)
    }

    // Crop in source bitmap coordinates before downscaling so zoomed crops never resample the full frame
    if let reqCrop = crop, desiredW > 0, desiredH > 0 {
        let targetRect = CGRect(x: 0, y: 0, width: desiredW, height: desiredH)
        let clamped = reqCrop.standardized.intersection(targetRect).integral
        if clamped.width >= 2 && clamped.height >= 2 {
            let sx = Double(w) / Double(desiredW)
            let sy = Double(h) / Double(desiredH)
            let srcRect = CGRect(
                x: floor(Double(clamped.minX) * sx),
                y: floor(Double(clamped.minY) * sy),
                width: ceil(Double(clamped.width) * sx),
                height: ceil(Double(clamped.height) * sy)
            ).intersection(CGRect(x: 0, y: 0, width: w, height: h))
            if srcRect.width >= 2 && srcRect.height >= 2, let croppedSrc = cg.cropping(to: srcRect) {
                let outW = Int(clamped.width)
                let outH = Int(clamped.height)
                if croppedSrc.width == outW && croppedSrc.height == outH {
                    return croppedSrc
                }
                if let cs = CGColorSpace(name: CGColorSpace.sRGB),
                   let ctx = CGContext(data: nil, width: outW, height: outH, bitsPerComponent: 8, bytesPerRow: outW * 4, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
                    ctx.interpolationQuality = .medium
                    ctx.draw(croppedSrc, in: CGRect(x: 0, y: 0, width: outW, height: outH))
                    if let scaled = ctx.makeImage() {
                        return scaled
                    }
                }
                return croppedSrc
            }
        }
    }

    if desiredW != w || desiredH != h {
        if let cs = CGColorSpace(name: CGColorSpace.sRGB),
           let ctx = CGContext(data: nil, width: desiredW, height: desiredH, bitsPerComponent: 8, bytesPerRow: desiredW * 4, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
            ctx.interpolationQuality = .medium
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: desiredW, height: desiredH))
            if let scaled = ctx.makeImage() {
                return scaled
            }
        }
    }
    return cg
}

func normalizeSRGB8(_ img: CGImage, opaque: Bool) -> CGImage {
    let isOpaqueAlpha = (img.alphaInfo == .none || img.alphaInfo == .noneSkipFirst || img.alphaInfo == .noneSkipLast)
    let isStd8 = (img.bitsPerComponent == 8) && (img.colorSpace?.name == CGColorSpace.sRGB)
    if isStd8 && (!opaque || isOpaqueAlpha) {
        return img
    }
    let bitmapInfo = (opaque ? CGImageAlphaInfo.noneSkipFirst.rawValue : CGImageAlphaInfo.premultipliedFirst.rawValue)
        | CGBitmapInfo.byteOrder32Little.rawValue
    guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(
              data: nil,
              width: img.width,
              height: img.height,
              bitsPerComponent: 8,
              bytesPerRow: img.width * 4,
              space: cs,
              bitmapInfo: bitmapInfo
          ) else {
        return img
    }
    if opaque {
        ctx.setFillColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: img.width, height: img.height))
    }
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
    return ctx.makeImage() ?? img
}

func encodeJPEG(_ img: CGImage, quality: Double) -> (Data, Int, Int)? {
    let srcImg = normalizeSRGB8(img, opaque: true)
    let outData = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(outData, UTType.jpeg.identifier as CFString, 1, nil) else {
        return nil
    }
    let opts = [kCGImageDestinationLossyCompressionQuality: max(0.3, min(0.95, quality))] as CFDictionary
    CGImageDestinationAddImage(dest, srcImg, opts)
    guard CGImageDestinationFinalize(dest) else { return nil }
    return (outData as Data, srcImg.width, srcImg.height)
}

private let kAllowedImageOutputExtensions: Set<String> = ["png", "jpg", "jpeg"]

func validateSafeImageOutputPath(_ rawPath: String) -> URL? {
    let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty,
          !trimmed.contains("\0"),
          !trimmed.contains("\n"),
          !trimmed.contains("\r") else {
        return nil
    }
    let expanded = (trimmed as NSString).expandingTildeInPath
    let url = URL(fileURLWithPath: expanded).standardizedFileURL
    let ext = url.pathExtension.lowercased()
    guard kAllowedImageOutputExtensions.contains(ext) else {
        return nil
    }
    var st = stat()
    if Darwin.lstat(url.path, &st) == 0 {
        let mode = st.st_mode & S_IFMT
        // Reject symlinks, directories, FIFOs, sockets, and device nodes
        if mode != S_IFREG {
            return nil
        }
    }
    // Walk every existing ancestor component up to "/" to reject symlinked ancestors (allow macOS system /tmp, /var, /var/tmp, /etc)
    var probe = url.deletingLastPathComponent()
    while probe.path != "/" && !probe.path.isEmpty {
        var pst = stat()
        if Darwin.lstat(probe.path, &pst) == 0 {
            let pmode = pst.st_mode & S_IFMT
            if pmode == S_IFLNK {
                let p = probe.path
                if p != "/tmp" && p != "/var" && p != "/var/tmp" && p != "/etc" {
                    return nil
                }
            } else if pmode != S_IFDIR {
                return nil
            }
        }
        let next = probe.deletingLastPathComponent()
        if next.path == probe.path { break }
        probe = next
    }
    return url
}

@discardableResult
func writeImageFile(_ img: CGImage, toPath rawPath: String, quality: Double = 0.85) -> String? {
    guard let url = validateSafeImageOutputPath(rawPath) else {
        return nil
    }
    let parentDir = url.deletingLastPathComponent()
    do {
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
    } catch {
        return nil
    }
    // Re-check target via lstat right before atomic replace
    var st = stat()
    if Darwin.lstat(url.path, &st) == 0 && (st.st_mode & S_IFMT) != S_IFREG {
        return nil
    }
    let ext = url.pathExtension.lowercased()
    let isPNG = (ext == "png")
    let srcImg = normalizeSRGB8(img, opaque: !isPNG)
    let uti = isPNG ? UTType.png.identifier : UTType.jpeg.identifier
    let tmpURL = parentDir.appendingPathComponent(".cua_img_\(getpid())_\(DispatchTime.now().uptimeNanoseconds).\(ext)")
    guard let dest = CGImageDestinationCreateWithURL(tmpURL as CFURL, uti as CFString, 1, nil) else {
        return nil
    }
    let opts: CFDictionary? = isPNG ? nil : ([kCGImageDestinationLossyCompressionQuality: max(0.3, min(0.95, quality))] as CFDictionary)
    CGImageDestinationAddImage(dest, srcImg, opts)
    guard CGImageDestinationFinalize(dest) else {
        try? FileManager.default.removeItem(at: tmpURL)
        return nil
    }
    if Darwin.rename(tmpURL.path, url.path) != 0 {
        try? FileManager.default.removeItem(at: tmpURL)
        return nil
    }
    return url.path
}


func meanImageLuma(_ img: CGImage) -> Double {
    let size = 16
    var pixels = [UInt8](repeating: 0, count: size * size * 4)
    guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(data: &pixels, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        return 128.0
    }
    ctx.interpolationQuality = .low
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: size, height: size))
    var sum = 0.0
    for i in stride(from: 0, to: pixels.count, by: 4) {
        sum += 0.299 * Double(pixels[i]) + 0.587 * Double(pixels[i + 1]) + 0.114 * Double(pixels[i + 2])
    }
    return sum / Double(size * size)
}

func composeCollageCGImage(tiles: [(CGImage, String)], maxWidth: Int = 1536) -> CGImage? {
    guard !tiles.isEmpty else { return nil }
    let cols = (tiles.count <= 1) ? 1 : ((tiles.count <= 4) ? 2 : 3)
    let rows = (tiles.count + cols - 1) / cols
    let pad = 12
    let hdrH = 26
    let firstW = max(1, tiles[0].0.width)
    let firstH = max(1, tiles[0].0.height)
    let availTileW = max(160, (maxWidth - pad * (cols + 1)) / cols)
    let tileW = min(firstW, availTileW)
    let tileH = max(90, Int((Double(firstH) * Double(tileW) / Double(firstW)).rounded()))
    let slotH = hdrH + tileH
    let totalW = pad + cols * (tileW + pad)
    let totalH = pad + rows * (slotH + pad)

    guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(data: nil, width: totalW, height: totalH, bitsPerComponent: 8, bytesPerRow: totalW * 4, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else {
        return nil
    }
    ctx.setFillColor(red: 0.08, green: 0.09, blue: 0.10, alpha: 1.0)
    ctx.fill(CGRect(x: 0, y: 0, width: totalW, height: totalH))

    let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 13, nil)
    guard let labelColor = CGColor(colorSpace: cs, components: [0.95, 0.96, 0.98, 1.0]) else {
        return nil
    }

    for (idx, item) in tiles.enumerated() {
        let col = idx % cols
        let row = idx / cols
        let x = pad + col * (tileW + pad)
        // CoreGraphics native origin is bottom-left
        let slotY = totalH - pad - (row + 1) * slotH - row * pad
        let hdrRect = CGRect(x: x, y: slotY + tileH, width: tileW, height: hdrH)
        ctx.setFillColor(red: 0.12, green: 0.13, blue: 0.16, alpha: 1.0)
        ctx.fill(hdrRect)

        let imgRect = CGRect(x: x, y: slotY, width: tileW, height: tileH)
        ctx.interpolationQuality = .high
        ctx.draw(item.0, in: imgRect)

        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: labelColor
        ]
        if let attrStr = CFAttributedStringCreate(nil, item.1 as CFString, attrs as CFDictionary) {
            let line = CTLineCreateWithAttributedString(attrStr)
            ctx.textMatrix = .identity
            ctx.textPosition = CGPoint(x: CGFloat(x + 8), y: CGFloat(slotY + tileH + 7))
            CTLineDraw(line, ctx)
        }
    }
    return ctx.makeImage()
}

