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

// MARK: - Private SkyLight & ApplicationServices SPI Bridge

private typealias CGSMainConnFn = @convention(c) () -> UInt32
private typealias CGSSetWinLevelFn = @convention(c) (UInt32, UInt32, Int32) -> Int32
private typealias SLSGetWindowOwnerFn = @convention(c) (UInt32, UInt32, UnsafeMutablePointer<UInt32>) -> Int32
private typealias SLSGetConnectionPSNFn = @convention(c) (UInt32, UnsafeMutableRawPointer) -> Int32
private typealias SLPSGetFrontProcessFn = @convention(c) (UnsafeMutableRawPointer) -> Int32
private typealias GetProcessForPIDFn = @convention(c) (Int32, UnsafeMutableRawPointer) -> Int32
private typealias GetProcessPIDFn = @convention(c) (UnsafeRawPointer, UnsafeMutablePointer<Int32>) -> Int32
private typealias SLPSPostEventRecordToFn = @convention(c) (UnsafeRawPointer, UnsafePointer<UInt8>) -> Int32
private typealias SLEventPostToPidFn = @convention(c) (Int32, CGEvent) -> Void
private typealias SLEventSetIntFieldFn = @convention(c) (CGEvent, UInt32, Int64) -> Void
private typealias CGEventSetWinLocFn = @convention(c) (CGEvent, Double, Double) -> Void
private typealias SLEventSetAuthMsgFn = @convention(c) (CGEvent, AnyObject) -> Void
private typealias AuthMsgFactoryFn = @convention(c) (AnyObject, Selector, UnsafeMutableRawPointer, Int32, UInt32) -> Unmanaged<AnyObject>?
private typealias SLSHWCaptureWindowListFn = @convention(c) (Int32, UnsafeMutablePointer<UInt32>, Int32, UInt32) -> Unmanaged<CFArray>?
private typealias AXGetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError

private let kWindowServerInvalidConnection: Int32 = 1002
private let kHWCaptureIgnoreGlobalClipShape: UInt32 = 1 << 11
private let kHWCaptureBestResolution: UInt32 = 1 << 8
private let kHWCaptureShadowFreeNominal: UInt32 = 0x0218

private final class SkyLightBridge: @unchecked Sendable {
    static let shared = SkyLightBridge()

    private let lock = NSLock()
    private var _connInvalid = false

    private let mainConnFn: CGSMainConnFn?
    private let setWinLevelFn: CGSSetWinLevelFn?
    private let getWindowOwnerFn: SLSGetWindowOwnerFn?
    private let getConnectionPSNFn: SLSGetConnectionPSNFn?
    private let getFrontProcessFn: SLPSGetFrontProcessFn?
    private let getProcessForPIDFn: GetProcessForPIDFn?
    private let getProcessPIDFn: GetProcessPIDFn?
    private let postEventRecordToFn: SLPSPostEventRecordToFn?
    private let postToPidFn: SLEventPostToPidFn?
    private let setIntFieldFn: SLEventSetIntFieldFn?
    private let setWindowLocFn: CGEventSetWinLocFn?
    private let setAuthMsgFn: SLEventSetAuthMsgFn?
    private let msgSendFn: AuthMsgFactoryFn?
    private let authMsgClass: AnyClass?
    private let authMsgSel: Selector?
    private let hwCaptureFn: SLSHWCaptureWindowListFn?
    private let axGetWindowFn: AXGetWindowFn?

    let isWindowLocationLocal: Bool

    private init() {
        isWindowLocationLocal = ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27

        let sl = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY | RTLD_GLOBAL)
            ?? dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY | RTLD_GLOBAL)
        let cg = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY | RTLD_GLOBAL)
        let asvc = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_LAZY | RTLD_GLOBAL)
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)

        func sym<T>(_ handles: [UnsafeMutableRawPointer?], _ names: [String]) -> T? {
            for h in handles {
                guard let handle = h else { continue }
                for name in names {
                    if let p = dlsym(handle, name) {
                        return unsafeBitCast(p, to: T.self)
                    }
                }
            }
            return nil
        }

        mainConnFn = sym([sl, cg], ["CGSMainConnectionID", "SLSMainConnectionID"])
        setWinLevelFn = sym([sl, cg], ["SLSSetWindowLevel", "CGSSetWindowLevel"])
        getWindowOwnerFn = sym([sl, cg], ["SLSGetWindowOwner", "CGSGetWindowOwner"])
        getConnectionPSNFn = sym([sl, cg], ["SLSGetConnectionPSN"])
        getFrontProcessFn = sym([sl], ["_SLPSGetFrontProcess"])
        getProcessForPIDFn = sym([asvc, rtldDefault], ["GetProcessForPID"])
        getProcessPIDFn = sym([asvc, rtldDefault], ["GetProcessPID"])
        postEventRecordToFn = sym([sl], ["SLPSPostEventRecordTo"])
        postToPidFn = sym([sl], ["SLEventPostToPid"])
        setIntFieldFn = sym([sl], ["SLEventSetIntegerValueField"])
        setWindowLocFn = sym([sl, cg], ["CGEventSetWindowLocation"])
        setAuthMsgFn = sym([sl], ["SLEventSetAuthenticationMessage"])
        msgSendFn = sym([sl, rtldDefault], ["objc_msgSend"])
        hwCaptureFn = sym([sl, cg], ["SLSHWCaptureWindowList", "CGSHWCaptureWindowList"])
        axGetWindowFn = sym([asvc, rtldDefault], ["_AXUIElementGetWindow"])

        if let cls = NSClassFromString("SLSEventAuthenticationMessage") {
            let sel = NSSelectorFromString("messageWithEventRecord:pid:version:")
            if (cls as AnyObject).responds(to: sel) {
                authMsgClass = cls
                authMsgSel = sel
            } else {
                authMsgClass = nil
                authMsgSel = nil
            }
        } else {
            authMsgClass = nil
            authMsgSel = nil
        }
    }

    var isAvailable: Bool { mainConnFn != nil && setWinLevelFn != nil }
    var hasPostToPid: Bool { postToPidFn != nil }
    var hasFocusWithoutRaise: Bool { postEventRecordToFn != nil && getFrontProcessFn != nil && (getConnectionPSNFn != nil || getProcessForPIDFn != nil) }
    var hasAuthMessage: Bool { authMsgClass != nil && authMsgSel != nil && setAuthMsgFn != nil && msgSendFn != nil }
    var hasHWCapture: Bool { mainConnFn != nil && hwCaptureFn != nil }
    var hasAXGetWindow: Bool { axGetWindowFn != nil }
    var windowServerConnectionInvalid: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _connInvalid
    }

    private func notePostStatus(_ status: Int32) -> Bool {
        if status == kWindowServerInvalidConnection {
            lock.lock()
            _connInvalid = true
            lock.unlock()
        }
        return status == 0
    }

    @discardableResult
    func setWindowLevel(windowID: UInt32, level: Int32) -> Bool {
        guard let main = mainConnFn, let setter = setWinLevelFn else { return false }
        return setter(main(), windowID, level) == 0
    }

    func resolvePSN(windowID: UInt32, pid: Int32) -> [UInt32]? {
        var psn = [UInt32](repeating: 0, count: 2)
        if windowID > 0, let main = mainConnFn, let getOwner = getWindowOwnerFn, let getPSN = getConnectionPSNFn {
            var ownerCID: UInt32 = 0
            if getOwner(main(), windowID, &ownerCID) == 0, ownerCID != 0, getPSN(ownerCID, &psn) == 0 {
                return psn
            }
        }
        if let getForPid = getProcessForPIDFn, getForPid(pid, &psn) == 0 {
            return psn
        }
        return nil
    }

    func liveFrontmostPID() -> Int32? {
        if let getFront = getFrontProcessFn, let getPid = getProcessPIDFn {
            var psn = [UInt32](repeating: 0, count: 2)
            if getFront(&psn) == 0 {
                var pid: Int32 = 0
                if getPid(&psn, &pid) == 0, pid > 0 {
                    return pid
                }
            }
        }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier
    }

    private func focusRecord(windowID: UInt32, focus: Bool) -> [UInt8] {
        var buf = [UInt8](repeating: 0, count: 0xF8)
        buf[0x04] = 0xF8
        buf[0x08] = 0x0D
        var widLE = windowID.littleEndian
        withUnsafeBytes(of: &widLE) { bytes in
            buf.replaceSubrange(0x3C..<0x40, with: bytes)
        }
        buf[0x8A] = focus ? 0x01 : 0x02
        return buf
    }

    private func makeKeyWindowRecord(windowID: UInt32, eventKind: UInt8) -> [UInt8] {
        var buf = [UInt8](repeating: 0, count: 0xF8)
        buf[0x04] = 0xF8
        buf[0x08] = eventKind
        buf[0x3A] = 0x10
        for i in 0x20..<0x30 {
            buf[i] = 0xFF
        }
        var widLE = windowID.littleEndian
        withUnsafeBytes(of: &widLE) { bytes in
            buf.replaceSubrange(0x3C..<0x40, with: bytes)
        }
        return buf
    }

    /// Activate `windowID` inside `pid` for AppKit/Chromium routing without raising or stealing global focus.
    /// Never defocuses the user's frontmost process (defocus causes macOS to drop user typing until clicked).
    func activateWithoutRaise(pid: Int32, windowID: UInt32) -> Bool {
        guard let postRec = postEventRecordToFn,
              var targetPSN = resolvePSN(windowID: windowID, pid: pid) else {
            return false
        }
        var record = focusRecord(windowID: windowID, focus: true)
        return notePostStatus(postRec(&targetPSN, &record))
    }

    func restoreFocusAfterWithoutRaise(previousPID: Int32?, previousWID: UInt32?, targetPID: Int32, targetWID: UInt32) {
        guard let postRec = postEventRecordToFn else { return }
        if var targetPSN = resolvePSN(windowID: targetWID, pid: targetPID) {
            var defocus = focusRecord(windowID: targetWID, focus: false)
            _ = notePostStatus(postRec(&targetPSN, &defocus))
        }
        if let prevPID = previousPID, prevPID != targetPID, let prevWID = previousWID,
           var prevPSN = resolvePSN(windowID: prevWID, pid: prevPID) {
            var focus = focusRecord(windowID: prevWID, focus: true)
            _ = notePostStatus(postRec(&prevPSN, &focus))
        }
    }

    @discardableResult
    func postWindowKeyRecords(pid: Int32, currentWID: UInt32?, targetWID: UInt32) -> Bool {
        guard let postRec = postEventRecordToFn,
              var psn = resolvePSN(windowID: targetWID, pid: pid) else {
            return false
        }
        var ok = true
        if let cur = currentWID, cur != targetWID {
            var defocus = focusRecord(windowID: cur, focus: false)
            ok = notePostStatus(postRec(&psn, &defocus)) && ok
            usleep(15_000)
        }
        var focus = focusRecord(windowID: targetWID, focus: true)
        ok = notePostStatus(postRec(&psn, &focus)) && ok
        usleep(15_000)
        for kind: UInt8 in [0x01, 0x02] {
            var rec = makeKeyWindowRecord(windowID: targetWID, eventKind: kind)
            ok = notePostStatus(postRec(&psn, &rec)) && ok
        }
        return ok
    }

    func setIntegerField(_ ev: CGEvent, field: UInt32, value: Int64) {
        if let setter = setIntFieldFn {
            setter(ev, field, value)
        } else if let cgField = CGEventField(rawValue: field) {
            ev.setIntegerValueField(cgField, value: value)
        }
    }

    func setWindowLocation(_ ev: CGEvent, x: Double, y: Double) {
        setWindowLocFn?(ev, x, y)
    }

    private func extractEventRecord(_ ev: CGEvent) -> UnsafeMutableRawPointer? {
        let rawPtr = Unmanaged.passUnretained(ev).toOpaque()
        for offset in [24, 32, 16] {
            if let p = rawPtr.advanced(by: offset).loadUnaligned(as: UnsafeMutableRawPointer?.self) {
                return p
            }
        }
        return nil
    }

    private func attachAuthMessageIfSupported(_ ev: CGEvent, pid: Int32) {
        guard let cls = authMsgClass,
              let sel = authMsgSel,
              let sendFn = msgSendFn,
              let setAuthFn = setAuthMsgFn,
              let record = extractEventRecord(ev) else {
            return
        }
        autoreleasepool {
            if let unm = sendFn(cls as AnyObject, sel, record, pid, 0) {
                let msg = unm.takeUnretainedValue()
                setAuthFn(ev, msg)
            }
        }
    }

    /// Returns `true` when delivered via SkyLight `SLEventPostToPid`, `false` when using public fallback.
    @discardableResult
    func postEventToPid(_ ev: CGEvent, pid: Int32, attachAuthMessage: Bool) -> Bool {
        if attachAuthMessage {
            attachAuthMessageIfSupported(ev, pid: pid)
        }
        if let slPost = postToPidFn {
            slPost(pid, ev)
            return true
        }
        ev.postToPid(pid)
        return false
    }

    func hwCaptureWindow(windowID: UInt32, options: UInt32 = kHWCaptureShadowFreeNominal) -> CGImage? {
        guard let main = mainConnFn, let hwCap = hwCaptureFn else { return nil }
        let cid = Int32(bitPattern: main())
        var wid = windowID
        guard let unm = hwCap(cid, &wid, 1, options) else {
            return nil
        }
        let arr = unm.takeRetainedValue() as NSArray
        guard let first = arr.firstObject else { return nil }
        let cfObj = first as CFTypeRef
        guard CFGetTypeID(cfObj) == CGImage.typeID else { return nil }
        return (cfObj as! CGImage)
    }

    func axWindowID(for element: AXUIElement) -> Int? {
        guard let getter = axGetWindowFn else { return nil }
        var wid: CGWindowID = 0
        guard getter(element, &wid) == .success, wid > 0 else { return nil }
        return Int(wid)
    }
}

private let kFieldEventNumber: UInt32 = 0
private let kFieldClickState: UInt32 = 1
private let kFieldButtonNumber: UInt32 = 3
private let kFieldMouseSubtype: UInt32 = 7
private let kFieldTargetPid: UInt32 = 40
private let kFieldWindowNumber: UInt32 = 51
private let kFieldClickGroupID: UInt32 = 58
private let kFieldWindowUnderPointer: UInt32 = 91
private let kFieldWindowCanHandle: UInt32 = 92

// MARK: - Window Metadata Helpers

private struct WinInfo {
    let windowID: Int
    let pid: Int32
    let appName: String
    let title: String
    let bounds: CGRect
    let layer: Int
    let onScreen: Bool
}

private func listDesktopWindows(includeOffscreen: Bool = false) -> [WinInfo] {
    let opts: CGWindowListOption = includeOffscreen ? [.excludeDesktopElements] : [.optionOnScreenOnly, .excludeDesktopElements]
    guard let list = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else {
        return []
    }
    let selfPID = ProcessInfo.processInfo.processIdentifier
    var out: [WinInfo] = []
    for raw in list {
        guard let wid = raw[kCGWindowNumber as String] as? Int, wid > 0 else { continue }
        guard let pidNum = raw[kCGWindowOwnerPID as String] as? Int32, pidNum != selfPID else { continue }
        let layer = raw[kCGWindowLayer as String] as? Int ?? 0
        if layer != 0 { continue }
        let owner = raw[kCGWindowOwnerName as String] as? String ?? ""
        if owner == "Window Server" || owner == "Dock" || owner == "Control Center" || owner == "Notification Center" || owner == "cua-driver" {
            continue
        }
        guard let bDict = raw[kCGWindowBounds as String] as? [String: Any],
              let rect = CGRect(dictionaryRepresentation: bDict as CFDictionary) else { continue }
        if rect.width < 40 || rect.height < 40 { continue }
        let alpha = raw[kCGWindowAlpha as String] as? Double ?? 1.0
        if alpha <= 0.01 { continue }
        let title = raw[kCGWindowName as String] as? String ?? ""
        let onScreen = raw[kCGWindowIsOnscreen as String] as? Bool ?? true
        out.append(WinInfo(windowID: wid, pid: pidNum, appName: owner, title: title, bounds: rect, layer: layer, onScreen: onScreen))
    }
    return out
}

private func findWindow(_ windowID: Int) -> WinInfo? {
    if let single = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(windowID)) as? [[String: Any]],
       let raw = single.first,
       let wid = raw[kCGWindowNumber as String] as? Int, wid == windowID,
       let pidNum = raw[kCGWindowOwnerPID as String] as? Int32,
       let bDict = raw[kCGWindowBounds as String] as? [String: Any],
       let rect = CGRect(dictionaryRepresentation: bDict as CFDictionary),
       rect.width >= 40, rect.height >= 40 {
        let layer = raw[kCGWindowLayer as String] as? Int ?? 0
        let owner = raw[kCGWindowOwnerName as String] as? String ?? ""
        let title = raw[kCGWindowName as String] as? String ?? ""
        let onScreen = raw[kCGWindowIsOnscreen as String] as? Bool ?? true
        return WinInfo(windowID: wid, pid: pidNum, appName: owner, title: title, bounds: rect, layer: layer, onScreen: onScreen)
    }
    if let hit = listDesktopWindows(includeOffscreen: false).first(where: { $0.windowID == windowID }) {
        return hit
    }
    return listDesktopWindows(includeOffscreen: true).first(where: { $0.windowID == windowID })
}

// MARK: - Persistent ScreenCaptureKit Stream & Frame Buffer

private final class StreamSlot: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let windowID: Int
    let lock = NSLock()
    var stream: SCStream?
    var latestCGImage: CGImage?
    var latestPixelBuffer: CVPixelBuffer?
    var latestTimestamp: Date = .distantPast
    var lastAccess: Date = Date()
    var configuredSize: CGSize = .zero
    var expectedWindowSize: CGSize = .zero

    init(windowID: Int) {
        self.windowID = windowID
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.lock()
        if self.stream === stream {
            self.stream = nil
        }
        lock.unlock()
    }

    func setStream(_ stream: SCStream?, configuredSize: CGSize, expectedWindowSize: CGSize) {
        lock.lock()
        self.stream = stream
        self.configuredSize = configuredSize
        self.expectedWindowSize = expectedWindowSize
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
        return s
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
        lock.unlock()
    }

    func updatePixelBuffer(_ pb: CVPixelBuffer) {
        lock.lock()
        latestPixelBuffer = pb
        latestCGImage = nil
        latestTimestamp = Date()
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

private func cgImageFromPixelBuffer(_ pixelBuf: CVPixelBuffer) -> CGImage? {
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

private final class CaptureManager: @unchecked Sendable {
    static let shared = CaptureManager()
    private let lock = NSLock()
    private var slots: [Int: StreamSlot] = [:]
    private let sampleQueue = DispatchQueue(label: "cua.macos.sck.sample", qos: .userInteractive)
    private let hwQueue = DispatchQueue(label: "cua.macos.hwcap", qos: .userInitiated)
    private var hwTimedOutUntil: Date = .distantPast
    private var sckTimedOutUntil: Date = .distantPast
    private var lastRoiHashByWindow: [Int: UInt64] = [:]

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
        let ids = Set(slots.keys).union(lastRoiHashByWindow.keys)
        lock.unlock()
        return ids
    }

    func closeStream(windowID: Int? = nil) {
        var toStop: [StreamSlot] = []
        lock.lock()
        if let wid = windowID {
            if let slot = slots.removeValue(forKey: wid) {
                toStop.append(slot)
            }
            lastRoiHashByWindow.removeValue(forKey: wid)
        } else {
            toStop = Array(slots.values)
            slots.removeAll()
            lastRoiHashByWindow.removeAll()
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

    @discardableResult
    func recordObservedRoiHash(windowID: Int, cg: CGImage, checkFlat: Bool = false) -> Bool {
        guard let gray = renderGrayscale64x64(cg) else { return false }
        let h = hashGray64x64(gray)
        lock.lock()
        lastRoiHashByWindow[windowID] = h
        lock.unlock()
        return checkFlat ? isUniformFlatGray64(gray) : false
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

    func quickRoiSignature(windowID: Int, maxEdge: Int = 640, expectedSize: CGSize? = nil) -> UInt64? {
        guard let (rawCG, _) = captureCGImage(windowID: windowID, maxEdge: maxEdge, preferCachedMaxAgeMs: 0.0, expectedSize: expectedSize) else {
            return nil
        }
        return hashCGImage64x64(rawCG)
    }
}

private func computeCoordSpace(winBounds: CGRect, maxEdge: Int) -> CGSize {
    let rawW = max(2.0, Double(winBounds.width))
    let rawH = max(2.0, Double(winBounds.height))
    let ratio = min(1.0, Double(maxEdge) / max(rawW, rawH))
    let tw = max(2, (Int(rawW * ratio) / 2) * 2)
    let th = max(2, (Int(rawH * ratio) / 2) * 2)
    return CGSize(width: tw, height: th)
}

private func prepareCGImage(_ cg: CGImage, maxEdge: Int, exactTargetSize: CGSize? = nil, crop: CGRect? = nil) -> CGImage {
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

private func encodeJPEG(_ img: CGImage, quality: Double) -> (Data, Int, Int)? {
    let outData = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(outData, UTType.jpeg.identifier as CFString, 1, nil) else {
        return nil
    }
    let opts = [kCGImageDestinationLossyCompressionQuality: max(0.3, min(0.95, quality))] as CFDictionary
    CGImageDestinationAddImage(dest, img, opts)
    guard CGImageDestinationFinalize(dest) else { return nil }
    return (outData as Data, img.width, img.height)
}

@discardableResult
private func writeImageFile(_ img: CGImage, toPath rawPath: String, quality: Double = 0.85) -> String? {
    let expanded = (rawPath as NSString).expandingTildeInPath
    let url = URL(fileURLWithPath: expanded).standardizedFileURL
    do {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    } catch {
        return nil
    }
    let ext = url.pathExtension.lowercased()
    let uti = (ext == "png") ? UTType.png.identifier : UTType.jpeg.identifier
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, uti as CFString, 1, nil) else {
        return nil
    }
    let opts: CFDictionary? = (ext == "png") ? nil : ([kCGImageDestinationLossyCompressionQuality: max(0.3, min(0.95, quality))] as CFDictionary)
    CGImageDestinationAddImage(dest, img, opts)
    guard CGImageDestinationFinalize(dest) else { return nil }
    return url.path
}

// MARK: - Accessibility Tree Walker & In-Memory Live Handle Cache

private struct AXElemEntry {
    let id: String
    let element: AXUIElement
    let role: String
    let subrole: String
    let title: String
    let value: String
    let rect: CGRect // window-relative
    let enabled: Bool
    let selected: Bool
    let inWebArea: Bool
    let isTab: Bool
    let actions: [String]
}

private final class AXEnablementCache: @unchecked Sendable {
    static let shared = AXEnablementCache()
    private let lock = NSLock()
    private var enabledByPid: [Int32: (sec: Int, usec: Int32)] = [:]

    private func processStartStamp(_ pid: Int32) -> (sec: Int, usec: Int32)? {
        var kp = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, UInt32(mib.count), &kp, &size, nil, 0) == 0, size > 0 else {
            return nil
        }
        return (kp.kp_proc.p_starttime.tv_sec, Int32(kp.kp_proc.p_starttime.tv_usec))
    }

    /// Returns `true` if enablement was freshly applied and the PID is not yet verified ready.
    @discardableResult
    func applyIfNeeded(pid: Int32, appElem: AXUIElement, appName: String = "") -> Bool {
        let stamp = processStartStamp(pid)
        lock.lock()
        let already = stamp != nil && enabledByPid[pid].map { $0.sec == stamp!.sec && $0.usec == stamp!.usec } == true
        lock.unlock()
        if already {
            return false
        }
        // Start with AXManualAccessibility only on Chromium/Electron to avoid Blink AXMode::kComplete
        // (kInlineTextBoxes) renderer CHECK crashes; Gecko (Firefox/Zen) ignores AXManualAccessibility
        // and requires AXEnhancedUserInterface to expose its web DOM.
        _ = AXUIElementSetAttributeValue(appElem, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        let lowApp = appName.lowercased()
        if lowApp.contains("firefox") || lowApp.contains("zen") {
            _ = AXUIElementSetAttributeValue(appElem, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        }
        return true
    }

    func markReady(pid: Int32) {
        guard let st = processStartStamp(pid) else { return }
        lock.lock()
        enabledByPid[pid] = st
        lock.unlock()
    }

    func reset(pid: Int32? = nil) {
        lock.lock()
        if let p = pid {
            enabledByPid.removeValue(forKey: p)
        } else {
            enabledByPid.removeAll()
        }
        lock.unlock()
    }
}

private final class AXCache: @unchecked Sendable {
    static let shared = AXCache()
    private let lock = NSLock()
    private var entriesByWindow: [Int: [AXElemEntry]] = [:]
    private var allTabsByWindow: [Int: [AXElemEntry]] = [:]
    private var nextIdByWindow: [Int: Int] = [:]
    private var updatedAtByWindow: [Int: Date] = [:]
    private var coordSpaceByWindow: [Int: CGSize] = [:]
    private var lastTitleByWindow: [Int: String] = [:]
    private var lastWalkedTitleByWindow: [Int: String] = [:]
    private var lastWebAreaByWindow: [Int: AXUIElement] = [:]
    private var everHadNestedWebByWindow: [Int: Bool] = [:]
    private var lostNestedPageByWindow: [Int: Bool] = [:]

    private static func stableKey(_ e: AXElemEntry) -> String {
        let r = e.isTab ? "tab" : e.role
        return "\(r)|\(e.title)|\(Int(e.rect.minX / 24))|\(Int(e.rect.minY / 24))"
    }

    func assignAndStore(windowID: Int, rawEntries: [AXElemEntry], allTabs: [AXElemEntry], preserveIDs: Bool) -> [AXElemEntry] {
        lock.lock()
        defer { lock.unlock() }
        var numbered: [AXElemEntry] = []
        numbered.reserveCapacity(rawEntries.count)

        if preserveIDs, let prev = entriesByWindow[windowID], !prev.isEmpty {
            var prevBuckets: [String: [String]] = [:]
            var prevNonTabCounts: [String: Int] = [:]
            for old in prev {
                let k = Self.stableKey(old)
                prevBuckets[k, default: []].append(old.id)
                if !old.isTab {
                    prevNonTabCounts[k, default: 0] += 1
                }
            }
            let nonTabRaw = rawEntries.filter { !$0.isTab }
            let overlapSample = nonTabRaw.isEmpty ? rawEntries : nonTabRaw
            var sampleCounts = nonTabRaw.isEmpty ? prevBuckets.mapValues { $0.count } : prevNonTabCounts
            var matchedOverlap = 0
            for item in overlapSample {
                let k = Self.stableKey(item)
                if let avail = sampleCounts[k], avail > 0 {
                    matchedOverlap += 1
                    sampleCounts[k] = avail - 1
                }
            }
            let prevNextNum = max(nextIdByWindow[windowID] ?? (prev.count + 1), prev.count + 1)
            let screenTurnedOver = (overlapSample.count >= 4 && matchedOverlap * 5 < overlapSample.count)
                || (prevNextNum > 999 && overlapSample.count >= 4 && matchedOverlap * 2 < overlapSample.count)

            if !screenTurnedOver {
                var nextNum = prevNextNum
                var usedIDs: Set<String> = []
                var preAssigned: [String?] = Array(repeating: nil, count: rawEntries.count)
                for (idx, item) in rawEntries.enumerated() {
                    let k = Self.stableKey(item)
                    if var bucket = prevBuckets[k], !bucket.isEmpty {
                        let cand = bucket.removeFirst()
                        prevBuckets[k] = bucket
                        if !usedIDs.contains(cand) {
                            preAssigned[idx] = cand
                            usedIDs.insert(cand)
                        }
                    }
                }
                var freeCursor = 1
                for (idx, item) in rawEntries.enumerated() {
                    let chosenID: String
                    if let kept = preAssigned[idx] {
                        chosenID = kept
                    } else if nextNum > 600 {
                        while usedIDs.contains("e\(freeCursor)") {
                            freeCursor += 1
                        }
                        chosenID = "e\(freeCursor)"
                        usedIDs.insert(chosenID)
                        freeCursor += 1
                    } else {
                        while usedIDs.contains("e\(nextNum)") {
                            nextNum += 1
                        }
                        chosenID = "e\(nextNum)"
                        usedIDs.insert(chosenID)
                        nextNum += 1
                    }
                    numbered.append(AXElemEntry(
                        id: chosenID,
                        element: item.element,
                        role: item.role,
                        subrole: item.subrole,
                        title: item.title,
                        value: item.value,
                        rect: item.rect,
                        enabled: item.enabled,
                        selected: item.selected,
                        inWebArea: item.inWebArea,
                        isTab: item.isTab,
                        actions: item.actions
                    ))
                }
                nextIdByWindow[windowID] = nextNum
            } else {
                for (i, item) in rawEntries.enumerated() {
                    numbered.append(AXElemEntry(
                        id: "e\(i + 1)",
                        element: item.element,
                        role: item.role,
                        subrole: item.subrole,
                        title: item.title,
                        value: item.value,
                        rect: item.rect,
                        enabled: item.enabled,
                        selected: item.selected,
                        inWebArea: item.inWebArea,
                        isTab: item.isTab,
                        actions: item.actions
                    ))
                }
                nextIdByWindow[windowID] = rawEntries.count + 1
            }
        } else {
            for (i, item) in rawEntries.enumerated() {
                numbered.append(AXElemEntry(
                    id: "e\(i + 1)",
                    element: item.element,
                    role: item.role,
                    subrole: item.subrole,
                    title: item.title,
                    value: item.value,
                    rect: item.rect,
                    enabled: item.enabled,
                    selected: item.selected,
                    inWebArea: item.inWebArea,
                    isTab: item.isTab,
                    actions: item.actions
                ))
            }
            nextIdByWindow[windowID] = numbered.count + 1
        }

        entriesByWindow[windowID] = numbered
        allTabsByWindow[windowID] = allTabs
        updatedAtByWindow[windowID] = Date()
        return numbered
    }

    func store(windowID: Int, entries: [AXElemEntry]) {
        lock.lock()
        entriesByWindow[windowID] = entries
        nextIdByWindow[windowID] = entries.count + 1
        updatedAtByWindow[windowID] = Date()
        lock.unlock()
    }

    func getAllTabs(windowID: Int) -> [AXElemEntry] {
        lock.lock()
        let tabs = allTabsByWindow[windowID] ?? entriesByWindow[windowID]?.filter { $0.isTab } ?? []
        lock.unlock()
        return tabs
    }

    func invalidate(windowID: Int) {
        lock.lock()
        updatedAtByWindow.removeValue(forKey: windowID)
        lock.unlock()
    }

    func isFresh(windowID: Int, maxAge: TimeInterval = 3.0) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let entries = entriesByWindow[windowID], !entries.isEmpty,
              let updated = updatedAtByWindow[windowID] else {
            return false
        }
        return Date().timeIntervalSince(updated) <= maxAge
    }

    func getEntries(windowID: Int) -> [AXElemEntry] {
        lock.lock()
        let entries = entriesByWindow[windowID] ?? []
        lock.unlock()
        return entries
    }

    func setCoordSpace(windowID: Int, size: CGSize) {
        lock.lock()
        coordSpaceByWindow[windowID] = size
        lock.unlock()
    }

    func getCoordSpace(windowID: Int) -> CGSize? {
        lock.lock()
        let sz = coordSpaceByWindow[windowID]
        lock.unlock()
        return sz
    }

    func setLastTitle(windowID: Int, title: String) {
        lock.lock()
        lastTitleByWindow[windowID] = title
        lock.unlock()
    }

    func getLastTitle(windowID: Int) -> String? {
        lock.lock()
        let title = lastTitleByWindow[windowID]
        lock.unlock()
        return title
    }

    func setLastWalkedTitle(windowID: Int, title: String) {
        lock.lock()
        lastWalkedTitleByWindow[windowID] = title
        lock.unlock()
    }

    func getLastWalkedTitle(windowID: Int) -> String? {
        lock.lock()
        let title = lastWalkedTitleByWindow[windowID]
        lock.unlock()
        return title
    }

    func setLastWebArea(windowID: Int, element: AXUIElement) {
        lock.lock()
        lastWebAreaByWindow[windowID] = element
        lock.unlock()
    }

    func getLastWebArea(windowID: Int) -> AXUIElement? {
        lock.lock()
        let el = lastWebAreaByWindow[windowID]
        lock.unlock()
        return el
    }

    func hadNestedWebArea(windowID: Int) -> Bool {
        lock.lock()
        let v = everHadNestedWebByWindow[windowID] ?? false
        lock.unlock()
        return v
    }

    func setNestedPageOutcome(windowID: Int, hasNestedWeb: Bool, pageContentCount: Int) {
        lock.lock()
        if hasNestedWeb && pageContentCount > 0 {
            everHadNestedWebByWindow[windowID] = true
            lostNestedPageByWindow[windowID] = false
        } else if everHadNestedWebByWindow[windowID] == true {
            lostNestedPageByWindow[windowID] = (pageContentCount == 0)
        } else {
            lostNestedPageByWindow[windowID] = false
        }
        lock.unlock()
    }

    func lostNestedPageContent(windowID: Int) -> Bool {
        lock.lock()
        let v = lostNestedPageByWindow[windowID] ?? false
        lock.unlock()
        return v
    }

    func cachedWindowIDs() -> Set<Int> {
        lock.lock()
        let ids = Set(entriesByWindow.keys)
            .union(allTabsByWindow.keys)
            .union(coordSpaceByWindow.keys)
            .union(lastTitleByWindow.keys)
        lock.unlock()
        return ids
    }

    func clear(windowID: Int? = nil) {
        lock.lock()
        if let wid = windowID {
            entriesByWindow.removeValue(forKey: wid)
            allTabsByWindow.removeValue(forKey: wid)
            nextIdByWindow.removeValue(forKey: wid)
            updatedAtByWindow.removeValue(forKey: wid)
            coordSpaceByWindow.removeValue(forKey: wid)
            lastTitleByWindow.removeValue(forKey: wid)
            lastWalkedTitleByWindow.removeValue(forKey: wid)
            lastWebAreaByWindow.removeValue(forKey: wid)
            everHadNestedWebByWindow.removeValue(forKey: wid)
            lostNestedPageByWindow.removeValue(forKey: wid)
        } else {
            entriesByWindow.removeAll()
            allTabsByWindow.removeAll()
            nextIdByWindow.removeAll()
            updatedAtByWindow.removeAll()
            coordSpaceByWindow.removeAll()
            lastTitleByWindow.removeAll()
            lastWalkedTitleByWindow.removeAll()
            lastWebAreaByWindow.removeAll()
            everHadNestedWebByWindow.removeAll()
            lostNestedPageByWindow.removeAll()
        }
        lock.unlock()
    }

    func lookup(windowID: Int, id: String? = nil, query: String? = nil, role: String? = nil, nth: Int = 0) -> AXElemEntry? {
        lock.lock()
        let list = entriesByWindow[windowID] ?? []
        let extraTabs = allTabsByWindow[windowID] ?? []
        lock.unlock()
        if let idStr = id?.trimmingCharacters(in: .whitespacesAndNewlines), !idStr.isEmpty {
            if let exact = list.first(where: { $0.id == idStr }) {
                return exact
            }
            if query?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
                return nil
            }
        }
        let roleFilter = role?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        func roleMatches(_ item: AXElemEntry, _ rf: String?) -> Bool {
            guard let f = rf, !f.isEmpty else { return true }
            let normRole = item.isTab ? "tab" : simplifyRole(item.role, subrole: item.subrole)
            if f == "tab" {
                return item.isTab || normRole == "tab"
            }
            return normRole == f || item.role.lowercased() == f
        }

        let qRaw = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if qRaw.isEmpty {
            if let rf = roleFilter, !rf.isEmpty {
                let pool = (rf == "tab" && !extraTabs.isEmpty) ? extraTabs : list
                let matches = pool.filter { roleMatches($0, rf) }
                if !matches.isEmpty {
                    let safeIdx = max(0, min(nth, matches.count - 1))
                    return matches[safeIdx]
                }
            }
            return nil
        }

        let q = qRaw.lowercased()

        func containsWholeToken(_ haystack: String, token: String) -> Bool {
            let tokens = haystack.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
            if tokens.contains(token) { return true }
            let qTokens = token.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
            if qTokens.count > 1 && tokens.count >= qTokens.count {
                for start in 0...(tokens.count - qTokens.count) {
                    if Array(tokens[start..<(start + qTokens.count)]) == qTokens {
                        return true
                    }
                }
            }
            return false
        }

        func searchPool(_ pool: [AXElemEntry]) -> AXElemEntry? {
            var scored: [(entry: AXElemEntry, score: Int, order: Int)] = []
            for (idx, item) in pool.enumerated() {
                if !roleMatches(item, roleFilter) { continue }
                let tClean = item.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let vClean = item.value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let base: Int
                if tClean == q || vClean == q {
                    base = 100
                } else if containsWholeToken(tClean, token: q) || containsWholeToken(vClean, token: q) {
                    base = 80
                } else if tClean.hasPrefix(q) || vClean.hasPrefix(q) {
                    base = 70
                } else if tClean.contains(q) {
                    base = 50
                } else if vClean.contains(q) {
                    base = 30
                } else {
                    continue
                }
                var total = base
                if item.role != "AXStaticText" && item.role != "AXHeading" {
                    total += 12
                }
                if item.isTab {
                    total += 8
                }
                if item.enabled {
                    total += 4
                }
                scored.append((item, total, idx))
            }
            scored.sort { a, b in
                if a.score != b.score { return a.score > b.score }
                return a.order < b.order
            }
            if nth >= 0 && nth < scored.count {
                return scored[nth].entry
            }
            return scored.first?.entry
        }

        if let hit = searchPool(list) {
            return hit
        }
        if !extraTabs.isEmpty && (roleFilter == nil || roleFilter == "" || roleFilter == "tab") {
            return searchPool(extraTabs)
        }
        return nil
    }
}

private func simplifyRole(_ axRole: String, subrole: String = "") -> String {
    if axRole == "AXRadioButton" && subrole == "AXTabButton" {
        return "tab"
    }
    switch axRole {
    case "AXButton": return "button"
    case "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox": return "input"
    case "AXLink": return "link"
    case "AXCheckBox": return "checkbox"
    case "AXRadioButton": return "radio"
    case "AXMenuItem": return "menuitem"
    case "AXPopUpButton", "AXMenuButton": return "combobox"
    case "AXTab", "AXTabGroup": return "tab"
    case "AXStaticText": return "text"
    case "AXHeading": return "heading"
    case "AXImage": return "image"
    default:
        let stripped = axRole.hasPrefix("AX") ? String(axRole.dropFirst(2)) : axRole
        return stripped.lowercased()
    }
}

private func unwrapAXValueIfValid(_ raw: AnyObject?) -> CFTypeRef? {
    guard let obj = raw else { return nil }
    let cfObj = obj as CFTypeRef
    if CFGetTypeID(cfObj) == AXValueGetTypeID() {
        let axVal = cfObj as! AXValue
        if AXValueGetType(axVal) == .axError {
            return nil
        }
    }
    return cfObj
}

private func copyAXAttr(_ elem: AXUIElement, _ attr: String) -> CFTypeRef? {
    var ref: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(elem, attr as CFString, &ref)
    return err == .success ? ref : nil
}

private func copyAXString(_ elem: AXUIElement, _ attr: String) -> String {
    guard let ref = copyAXAttr(elem, attr) else { return "" }
    if let s = ref as? String { return s }
    if let n = ref as? NSNumber { return n.stringValue }
    return ""
}

private func copyAXBool(_ elem: AXUIElement, _ attr: String) -> Bool? {
    guard let ref = copyAXAttr(elem, attr) else { return nil }
    if let n = ref as? NSNumber { return n.boolValue }
    return nil
}

private func copyAXRect(_ elem: AXUIElement) -> CGRect? {
    guard let posRef = copyAXAttr(elem, kAXPositionAttribute),
          let sizeRef = copyAXAttr(elem, kAXSizeAttribute) else {
        return nil
    }
    var pt = CGPoint.zero
    var sz = CGSize.zero
    guard CFGetTypeID(posRef) == AXValueGetTypeID(),
          CFGetTypeID(sizeRef) == AXValueGetTypeID(),
          AXValueGetValue(posRef as! AXValue, .cgPoint, &pt),
          AXValueGetValue(sizeRef as! AXValue, .cgSize, &sz),
          sz.width > 0, sz.height > 0 else {
        return nil
    }
    return CGRect(origin: pt, size: sz)
}

private func copyAXActions(_ elem: AXUIElement) -> [String] {
    var names: CFArray?
    guard AXUIElementCopyActionNames(elem, &names) == .success,
          let arr = names as? [String] else {
        return []
    }
    return arr
}

private struct AXBatchSnapshot {
    var role: String = ""
    var subrole: String = ""
    var title: String = ""
    var desc: String = ""
    var value: String = ""
    var placeholder: String = ""
    var pos: CGPoint?
    var size: CGSize?
    var enabled: Bool = true
    var selected: Bool = false
    var hasPopup: Bool = false
    var hasExpandedAttr: Bool = false
    var children: [AXUIElement] = []

    var rect: CGRect? {
        guard let p = pos, let s = size, s.width > 0, s.height > 0 else { return nil }
        return CGRect(origin: p, size: s)
    }
}

private let kBatchAttrNames: CFArray = [
    kAXRoleAttribute,
    kAXSubroleAttribute,
    kAXTitleAttribute,
    kAXDescriptionAttribute,
    kAXValueAttribute,
    kAXPositionAttribute,
    kAXSizeAttribute,
    kAXEnabledAttribute,
    kAXSelectedAttribute,
    "AXPlaceholderValue",
    kAXChildrenAttribute,
    "AXHasPopup",
    "AXExpanded"
] as CFArray

private func axRefToString(_ ref: CFTypeRef?) -> String {
    guard let r = ref else { return "" }
    if let s = r as? String { return s }
    if let n = r as? NSNumber { return n.stringValue }
    return ""
}

private func axRefToBool(_ ref: CFTypeRef?) -> Bool? {
    guard let r = ref else { return nil }
    if let n = r as? NSNumber { return n.boolValue }
    return nil
}

private func copyAXBatchSnapshot(_ elem: AXUIElement) -> AXBatchSnapshot {
    var valuesRef: CFArray?
    if AXUIElementCopyMultipleAttributeValues(elem, kBatchAttrNames, AXCopyMultipleAttributeOptions(rawValue: 0), &valuesRef) == .success,
       let arr = valuesRef as? [AnyObject], arr.count >= 13 {
        var snap = AXBatchSnapshot()
        snap.role = axRefToString(unwrapAXValueIfValid(arr[0]))
        snap.subrole = axRefToString(unwrapAXValueIfValid(arr[1]))
        snap.title = axRefToString(unwrapAXValueIfValid(arr[2]))
        snap.desc = axRefToString(unwrapAXValueIfValid(arr[3]))
        snap.value = axRefToString(unwrapAXValueIfValid(arr[4]))
        if let posRef = unwrapAXValueIfValid(arr[5]), CFGetTypeID(posRef) == AXValueGetTypeID() {
            var pt = CGPoint.zero
            if AXValueGetValue(posRef as! AXValue, .cgPoint, &pt) {
                snap.pos = pt
            }
        }
        if let szRef = unwrapAXValueIfValid(arr[6]), CFGetTypeID(szRef) == AXValueGetTypeID() {
            var sz = CGSize.zero
            if AXValueGetValue(szRef as! AXValue, .cgSize, &sz) {
                snap.size = sz
            }
        }
        snap.enabled = axRefToBool(unwrapAXValueIfValid(arr[7])) ?? true
        snap.selected = axRefToBool(unwrapAXValueIfValid(arr[8])) ?? false
        snap.placeholder = axRefToString(unwrapAXValueIfValid(arr[9]))
        if let ch = unwrapAXValueIfValid(arr[10]) as? [AXUIElement] {
            snap.children = ch
        }
        snap.hasPopup = axRefToBool(unwrapAXValueIfValid(arr[11])) ?? false
        snap.hasExpandedAttr = (unwrapAXValueIfValid(arr[12]) != nil)
        return snap
    }

    var snap = AXBatchSnapshot()
    snap.role = copyAXString(elem, kAXRoleAttribute)
    snap.subrole = copyAXString(elem, kAXSubroleAttribute)
    snap.title = copyAXString(elem, kAXTitleAttribute)
    snap.desc = copyAXString(elem, kAXDescriptionAttribute)
    snap.value = copyAXString(elem, kAXValueAttribute)
    if let r = copyAXRect(elem) {
        snap.pos = r.origin
        snap.size = r.size
    }
    snap.enabled = copyAXBool(elem, kAXEnabledAttribute) ?? true
    snap.selected = copyAXBool(elem, kAXSelectedAttribute) ?? false
    snap.placeholder = copyAXString(elem, "AXPlaceholderValue")
    snap.children = (copyAXAttr(elem, kAXChildrenAttribute) as? [AXUIElement]) ?? []
    snap.hasPopup = copyAXBool(elem, "AXHasPopup") ?? false
    snap.hasExpandedAttr = (copyAXAttr(elem, "AXExpanded") != nil)
    return snap
}

private func collectAXWindows(appElem: AXUIElement) -> [AXUIElement] {
    var wins: [AXUIElement] = (copyAXAttr(appElem, kAXWindowsAttribute) as? [AXUIElement]) ?? []
    for attr in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
        if let wRef = copyAXAttr(appElem, attr) {
            let w = wRef as! AXUIElement
            if !wins.contains(where: { CFEqual($0, w) }) {
                wins.insert(w, at: 0)
            }
        }
    }
    return wins
}

private func pickTargetAXWindow(appElem: AXUIElement, winInfo: WinInfo) -> AXUIElement? {
    let wins = collectAXWindows(appElem: appElem)
    guard !wins.isEmpty else { return nil }
    if let exact = wins.first(where: { SkyLightBridge.shared.axWindowID(for: $0) == winInfo.windowID }) {
        return exact
    }
    var best: AXUIElement?
    var bestScore = Double.greatestFiniteMagnitude
    for w in wins {
        if let rect = copyAXRect(w) {
            let dx = abs(rect.origin.x - winInfo.bounds.origin.x)
            let dy = abs(rect.origin.y - winInfo.bounds.origin.y)
            let dw = abs(rect.width - winInfo.bounds.width)
            let dh = abs(rect.height - winInfo.bounds.height)
            let score = dx + dy + dw + dh
            if score < bestScore {
                bestScore = score
                best = w
            }
        } else if !winInfo.title.isEmpty && copyAXString(w, kAXTitleAttribute) == winInfo.title {
            return w
        }
    }
    return best ?? wins.first
}

private func freshAXWindowTitle(winInfo: WinInfo) -> String? {
    guard AXIsProcessTrusted() else { return nil }
    let appElem = AXUIElementCreateApplication(winInfo.pid)
    AXUIElementSetMessagingTimeout(appElem, 0.3)
    guard let axWin = pickTargetAXWindow(appElem: appElem, winInfo: winInfo) else { return nil }
    let title = copyAXString(axWin, kAXTitleAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
    return title.isEmpty ? nil : title
}

private func keyWindowID(forPID pid: Int32) -> UInt32? {
    if AXIsProcessTrusted() {
        let appElem = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElem, 0.35)
        for attr in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            if let fwRef = copyAXAttr(appElem, attr) {
                let fw = fwRef as! AXUIElement
                if let wid = SkyLightBridge.shared.axWindowID(for: fw) {
                    return UInt32(wid)
                }
            }
        }
    }
    if let firstVisible = listDesktopWindows(includeOffscreen: false).first(where: { $0.pid == pid }) {
        return UInt32(firstVisible.windowID)
    }
    return nil
}

private let interactiveRoles: Set<String> = [
    "AXButton", "AXTextField", "AXTextArea", "AXSearchField", "AXLink",
    "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXComboBox", "AXMenuButton", "AXTab",
    "AXMenuItem", "AXSlider", "AXDisclosureTriangle", "AXSegmentedControl",
    "AXStaticText", "AXHeading"
]

private let containerRoles: Set<String> = [
    "AXGroup", "AXGenericElement", "AXWebArea", "AXScrollArea", "AXSplitGroup",
    "AXToolbar", "AXList", "AXLayoutArea", "AXTabGroup", "AXWindow", "AXSheet",
    "AXSection", "AXLandmarkMain", "AXLandmarkNavigation", "AXLandmarkBanner",
    "AXLandmarkSearch", "AXTable", "AXRow", "AXCell", "AXMenu", "AXMenuBar"
]

private let primaryInteractiveRoles: Set<String> = [
    "AXButton", "AXTextField", "AXTextArea", "AXSearchField", "AXLink",
    "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXComboBox", "AXMenuButton", "AXTab",
    "AXMenuItem", "AXSlider", "AXDisclosureTriangle", "AXSegmentedControl",
    "AXHeading"
]

private func isCustomWebDropdownTrigger(role: String, inWebArea: Bool, hasPopup: Bool, hasExpandedAttr: Bool, size: CGSize) -> Bool {
    guard inWebArea && (role == "AXGroup" || role == "AXGenericElement") else { return false }
    guard hasPopup || hasExpandedAttr else { return false }
    return size.width >= 24 && size.width <= 460 && size.height >= 16 && size.height <= 64
}

private func isEditableNestedWebArea(node: AXUIElement, snap: AXBatchSnapshot, inWebArea: Bool, webDepth: Int, winBounds: CGRect) -> Bool {
    guard inWebArea && snap.role == "AXWebArea" && webDepth >= 2 else { return false }
    guard let r = snap.rect, r.width >= 20, r.height >= 20 else { return false }
    // Never misclassify a full-window inner page AXWebArea as a text input
    let fillsWindow = r.width >= winBounds.width * 0.92 && r.height >= winBounds.height * 0.72
    let rawLabel = (!snap.title.isEmpty ? snap.title : (!snap.desc.isEmpty ? snap.desc : snap.placeholder)).lowercased()
    if !fillsWindow && (rawLabel.contains("editor") || rawLabel.contains("rich text")) {
        return true
    }
    if copyAXBool(node, "AXEditable") == true {
        return true
    }
    var settable: DarwinBoolean = false
    if !fillsWindow && AXUIElementIsAttributeSettable(node, kAXValueAttribute as CFString, &settable) == .success && settable.boolValue {
        return true
    }
    return false
}

private func extractElementIfUseful(node: AXUIElement, snap: AXBatchSnapshot, winInfo: WinInfo, inWebArea: Bool, inTabGroup: Bool = false, webDepth: Int = 0, seenKeys: inout Set<String>) -> AXElemEntry? {
    var role = snap.role
    if role == "AXWebArea" && isEditableNestedWebArea(node: node, snap: snap, inWebArea: inWebArea, webDepth: webDepth, winBounds: winInfo.bounds) {
        role = "AXTextArea"
    } else if let sz = snap.size, isCustomWebDropdownTrigger(role: role, inWebArea: inWebArea, hasPopup: snap.hasPopup, hasExpandedAttr: snap.hasExpandedAttr, size: sz) {
        role = "AXComboBox"
    }
    guard !containerRoles.contains(role), let r = snap.rect else {
        return nil
    }

    let rel = CGRect(
        x: r.origin.x - winInfo.bounds.origin.x,
        y: r.origin.y - winInfo.bounds.origin.y,
        width: r.width,
        height: r.height
    )
    let inBounds = rel.maxX > 0 && rel.maxY > 0 && rel.minX < winInfo.bounds.width && rel.minY < winInfo.bounds.height
    guard inBounds, rel.width >= 6, rel.height >= 6 else { return nil }

    let rawLabel = !snap.title.isEmpty ? snap.title : (!snap.desc.isEmpty ? snap.desc : snap.placeholder)
    let cleanLabel = rawLabel.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    let cleanVal = snap.value.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)

    if cleanLabel.isEmpty && cleanVal.isEmpty && (role == "AXStaticText" || role == "AXHeading" || role == "AXLink") {
        return nil
    }

    let actions: [String]
    if role == "AXStaticText" || role == "AXHeading" || interactiveRoles.contains(role) {
        actions = []
    } else {
        actions = copyAXActions(node)
        let isInteractive = actions.contains("AXPress") || actions.contains("AXOpen")
        guard isInteractive else { return nil }
    }

    let dedup = "\(role)|\(cleanLabel)|\(cleanVal)|\(Int(rel.minX / 4))|\(Int(rel.minY / 4))"
    guard !seenKeys.contains(dedup) else { return nil }
    seenKeys.insert(dedup)

    let tabFlag = (role == "AXTab")
        || (snap.subrole == "AXTabButton")
        || (role == "AXRadioButton" && (!inWebArea || inTabGroup) && snap.subrole != "AXSwitch")
    let resolvedSelected = snap.selected || ((tabFlag || role == "AXRadioButton" || role == "AXCheckBox") && cleanVal == "1")

    return AXElemEntry(
        id: "",
        element: node,
        role: role,
        subrole: snap.subrole,
        title: String(cleanLabel.prefix(64)),
        value: String(cleanVal.prefix(64)),
        rect: rel,
        enabled: snap.enabled,
        selected: resolvedSelected,
        inWebArea: inWebArea,
        isTab: tabFlag,
        actions: actions
    )
}

private func resolvedAXActions(for entry: AXElemEntry) -> [String] {
    AXUIElementSetMessagingTimeout(entry.element, 0.7)
    return !entry.actions.isEmpty ? entry.actions : copyAXActions(entry.element)
}

private func isTabEntry(_ entry: AXElemEntry, inTabStrip: Bool = false) -> Bool {
    if entry.isTab || entry.role == "AXTab" || entry.subrole == "AXTabButton" {
        return true
    }
    if entry.role == "AXRadioButton" && (!entry.inWebArea || inTabStrip) {
        return entry.subrole != "AXSwitch"
    }
    return false
}

private func flushPendingWebUpdates(appElem: AXUIElement, winInfo: WinInfo) {
    var probe: AXUIElement?
    _ = AXUIElementCopyElementAtPosition(appElem, Float(winInfo.bounds.midX), Float(winInfo.bounds.midY), &probe)
}

private func waitForPopulatedWebAreaIfEmpty(webRoot: AXUIElement, appElem: AXUIElement, winInfo: WinInfo, budgetMs: Int = 600) {
    flushPendingWebUpdates(appElem: appElem, winInfo: winInfo)
    let initial = (copyAXAttr(webRoot, kAXChildrenAttribute) as? [AXUIElement]) ?? []
    if !initial.isEmpty { return }
    let start = Date()
    var retriedAttrs = false
    let deadline = start.addingTimeInterval(Double(budgetMs) / 1000.0)
    while Date() < deadline {
        usleep(50_000)
        flushPendingWebUpdates(appElem: appElem, winInfo: winInfo)
        let ch = (copyAXAttr(webRoot, kAXChildrenAttribute) as? [AXUIElement]) ?? []
        if !ch.isEmpty { return }
        if !retriedAttrs && Date().timeIntervalSince(start) >= 0.14 {
            retriedAttrs = true
            _ = AXUIElementSetAttributeValue(appElem, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            _ = AXUIElementSetAttributeValue(appElem, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        }
    }
}

private func shouldPruneCollapsedNode(parentTiny: Bool, isTiny: Bool, offWin: Bool) -> Bool {
    return parentTiny && (isTiny || offWin)
}

private func walkAndCacheAX(winInfo: WinInfo, maxNodes: Int = 3200, maxElements: Int = 150, preserveIDs: Bool = false) -> [AXElemEntry] {
    guard AXIsProcessTrusted() else { return [] }
    let appElem = AXUIElementCreateApplication(winInfo.pid)
    AXUIElementSetMessagingTimeout(appElem, 1.5)
    let freshlyEnabled = AXEnablementCache.shared.applyIfNeeded(pid: winInfo.pid, appElem: appElem, appName: winInfo.appName)
    let isKnownBrowser = knownBrowserAppNames.contains(winInfo.appName)

    let targetWin = pickTargetAXWindow(appElem: appElem, winInfo: winInfo)
    if let tw = targetWin {
        let walkedTitle = copyAXString(tw, kAXTitleAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
        if !walkedTitle.isEmpty {
            AXCache.shared.setLastWalkedTitle(windowID: winInfo.windowID, title: walkedTitle)
        }
    }
    let root = targetWin ?? appElem
    AXUIElementSetMessagingTimeout(root, 1.5)

    var seenKeys: Set<String> = []
    var tabEntries: [AXElemEntry] = []
    var chromeControlEntries: [AXElemEntry] = []
    var chromeMenuEntries: [AXElemEntry] = []
    var webAreas: [(AXUIElement, CGRect)] = []
    var visited = 0

    let secondaryChildRoles: Set<String> = [
        "AXScrollArea", "AXTable", "AXOutline", "AXList", "AXSplitGroup",
        "AXWindow", "AXTabGroup", "AXSheet", "AXLayoutArea"
    ]

    func resolveNodeChildren(node: AXUIElement, snap: AXBatchSnapshot, inWebArea: Bool) -> [AXUIElement] {
        if !snap.children.isEmpty {
            return snap.children
        }
        // Chromium/Blink web nodes expose children strictly via kAXChildrenAttribute; secondary AppKit attributes only apply to native scroll/table containers
        guard !inWebArea, secondaryChildRoles.contains(snap.role) || snap.role.isEmpty else {
            return []
        }
        for childAttr in ["AXVisibleChildren", kAXContentsAttribute] {
            if let children = copyAXAttr(node, childAttr) as? [AXUIElement], !children.isEmpty {
                return children
            }
        }
        return []
    }

    func runPass1() {
        seenKeys.removeAll(keepingCapacity: true)
        tabEntries.removeAll(keepingCapacity: true)
        chromeControlEntries.removeAll(keepingCapacity: true)
        chromeMenuEntries.removeAll(keepingCapacity: true)
        webAreas.removeAll(keepingCapacity: true)
        visited = 0

        // Pass 1: Walk window chrome while deferring AXWebArea subtrees, skipping AXMenuBar, and 2-hop pruning collapsed containers
        var chromeQueue: [(node: AXUIElement, underMenu: Bool, underTabGroup: Bool, parentTiny: Bool)] = [(root, false, false, false)]
        var cIdx = 0
        var cPruned = 0
        while cIdx < chromeQueue.count && visited < 800 && (visited + cPruned) < 3200 {
            let cur = chromeQueue[cIdx]
            cIdx += 1

            let snap = copyAXBatchSnapshot(cur.node)
            let role = snap.role
            if role == "AXMenuBar" {
                continue
            }
            let isTiny = (role != "AXWindow" && role != "AXWebArea" && role != "AXApplication")
                && ((snap.rect != nil && (snap.rect!.width <= 2.0 || snap.rect!.height <= 2.0)) || snap.subrole == "AXEmptyGroup")
            let offWin = (snap.rect != nil && !snap.rect!.intersects(winInfo.bounds))
            if shouldPruneCollapsedNode(parentTiny: cur.parentTiny, isTiny: isTiny, offWin: offWin) {
                cPruned += 1
                continue
            }
            visited += 1
            if role == "AXWebArea" {
                let rel: CGRect
                if let r = snap.rect {
                    rel = CGRect(
                        x: r.origin.x - winInfo.bounds.origin.x,
                        y: r.origin.y - winInfo.bounds.origin.y,
                        width: r.width,
                        height: r.height
                    )
                } else {
                    rel = CGRect(origin: .zero, size: winInfo.bounds.size)
                }
                if rel.maxX > 0 && rel.maxY > 0 && rel.minX < winInfo.bounds.width && rel.minY < winInfo.bounds.height {
                    webAreas.append((cur.node, rel))
                }
                continue
            }

            let inMenu = cur.underMenu || role == "AXMenu"
            let inTabStrip = cur.underTabGroup || role == "AXTabGroup"

            if let entry = extractElementIfUseful(node: cur.node, snap: snap, winInfo: winInfo, inWebArea: false, inTabGroup: inTabStrip, seenKeys: &seenKeys) {
                if entry.role == "AXMenuItem" || inMenu {
                    if chromeMenuEntries.count < 40 {
                        chromeMenuEntries.append(entry)
                    }
                } else if isTabEntry(entry, inTabStrip: inTabStrip) {
                    if tabEntries.count < 80 {
                        tabEntries.append(entry)
                    }
                } else if chromeControlEntries.count < 60 {
                    chromeControlEntries.append(entry)
                }
            }

            let children = resolveNodeChildren(node: cur.node, snap: snap, inWebArea: false)
            if !children.isEmpty {
                for ch in children.prefix(220) where chromeQueue.count < 1600 {
                    chromeQueue.append((ch, inMenu, inTabStrip, isTiny))
                }
            }
        }
    }

    flushPendingWebUpdates(appElem: appElem, winInfo: winInfo)
    runPass1()

    let browserNeedsWebArea = isKnownBrowser && webAreas.isEmpty
    if freshlyEnabled && (browserNeedsWebArea || (webAreas.isEmpty && tabEntries.isEmpty && chromeControlEntries.count <= 8)) {
        let start = Date()
        let deadline = start.addingTimeInterval(0.65)
        var reapplied = false
        while Date() < deadline {
            usleep(60_000)
            if !reapplied && Date().timeIntervalSince(start) >= 0.20 {
                reapplied = true
                _ = AXUIElementSetAttributeValue(appElem, "AXManualAccessibility" as CFString, kCFBooleanTrue)
                _ = AXUIElementSetAttributeValue(appElem, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            }
            flushPendingWebUpdates(appElem: appElem, winInfo: winInfo)
            runPass1()
            if !webAreas.isEmpty || (!isKnownBrowser && (!tabEntries.isEmpty || chromeControlEntries.count > 8)) {
                break
            }
        }
    }

    let filteredChromeControls = webAreas.isEmpty ? chromeControlEntries : chromeControlEntries.filter { e in
        !(e.title.isEmpty && e.value.isEmpty && e.rect.width <= 24 && e.rect.height <= 24 && e.rect.minY < 32)
    }
    var chromeEntries: [AXElemEntry] = []
    chromeEntries.append(contentsOf: filteredChromeControls)
    let remainingChromeSlots = max(0, 90 - (min(tabEntries.count, 24) + chromeEntries.count))
    if remainingChromeSlots > 0 && !chromeMenuEntries.isEmpty {
        let menuCap = (webAreas.isEmpty && (tabEntries.count + chromeEntries.count) < 10) ? remainingChromeSlots : min(10, remainingChromeSlots)
        chromeEntries.append(contentsOf: chromeMenuEntries.prefix(menuCap))
    }

    let nativeChromeTabsFound = !tabEntries.isEmpty
    let pass1TabCount = tabEntries.count
    let pass1Visited = visited
    let pass1SeenKeys = seenKeys
    // Pass 2: Walk AXWebArea(s), hoisting real browser tabs + inner page content ahead of browser chrome
    var pageWebEntries: [AXElemEntry] = []
    var pageSidebarEntries: [AXElemEntry] = []
    var pageTexts: [AXElemEntry] = []
    var outerWebEntries: [AXElemEntry] = []
    var outerSidebarEntries: [AXElemEntry] = []
    var outerTexts: [AXElemEntry] = []
    var hasNestedWebArea = false
    var deepestWebArea: AXUIElement? = webAreas.first?.0

    if freshlyEnabled, let firstWeb = webAreas.first {
        waitForPopulatedWebAreaIfEmpty(webRoot: firstWeb.0, appElem: appElem, winInfo: winInfo, budgetMs: 600)
    }

    func runPass2() {
        if tabEntries.count > pass1TabCount {
            tabEntries.removeSubrange(pass1TabCount..<tabEntries.count)
        }
        visited = pass1Visited
        seenKeys = pass1SeenKeys
        pageWebEntries.removeAll(keepingCapacity: true)
        pageSidebarEntries.removeAll(keepingCapacity: true)
        pageTexts.removeAll(keepingCapacity: true)
        outerWebEntries.removeAll(keepingCapacity: true)
        outerSidebarEntries.removeAll(keepingCapacity: true)
        outerTexts.removeAll(keepingCapacity: true)
        hasNestedWebArea = false
        deepestWebArea = webAreas.first?.0

        var promotedRowKeys: Set<String> = []
        var nativeInteractiveRowKeys: Set<String> = []
        var webPruned = 0

        for (webRoot, webRect) in webAreas {
            var webQueue: [(node: AXUIElement, underTabGroup: Bool, webDepth: Int, parentTiny: Bool, parentWasList: Bool, clickableRow: (element: AXUIElement, rect: CGRect, key: String)?)] = [(webRoot, false, 1, false, false, nil)]
            var wIdx = 0
            while wIdx < webQueue.count && visited < maxNodes && (visited + webPruned) < maxNodes * 4 && (min(tabEntries.count, 24) + pageWebEntries.count) < maxElements {
                if !hasNestedWebArea && (min(tabEntries.count, 24) + chromeEntries.count + outerWebEntries.count) >= maxElements {
                    break
                }
                let cur = webQueue[wIdx]
                wIdx += 1

                let snap = copyAXBatchSnapshot(cur.node)
                let isTiny = snap.role != "AXWebArea"
                    && ((snap.rect != nil && (snap.rect!.width <= 2.0 || snap.rect!.height <= 2.0)) || snap.subrole == "AXEmptyGroup")
                let offWin = (snap.rect != nil && !snap.rect!.intersects(winInfo.bounds))
                if shouldPruneCollapsedNode(parentTiny: cur.parentTiny, isTiny: isTiny, offWin: offWin) {
                    webPruned += 1
                    continue
                }
                visited += 1

                let isNestedWeb = !CFEqual(cur.node, webRoot) && snap.role == "AXWebArea"
                let nextDepth = isNestedWeb ? (cur.webDepth + 1) : cur.webDepth
                if nextDepth >= 2 {
                    hasNestedWebArea = true
                    if isNestedWeb {
                        deepestWebArea = cur.node
                    }
                }
                let inTabStrip = cur.underTabGroup || snap.role == "AXTabGroup"
                let isListContainer = (snap.role == "AXList" || snap.role == "AXMenu" || snap.subrole == "AXContentList")
                var nextClickableRow = isListContainer ? nil : cur.clickableRow
                if nextClickableRow == nil, cur.parentWasList,
                   (snap.role == "AXGroup" || snap.role == "AXGenericElement"),
                   let r = snap.rect, snap.children.count >= 1, snap.children.count <= 8 {
                    let rel = CGRect(
                        x: r.origin.x - winInfo.bounds.origin.x,
                        y: r.origin.y - winInfo.bounds.origin.y,
                        width: r.width,
                        height: r.height
                    )
                    let visibleCompact = rel.maxX > 0 && rel.maxY > 0
                        && rel.minX < winInfo.bounds.width && rel.minY < winInfo.bounds.height
                        && rel.width >= 20 && rel.width <= 600 && rel.height >= 16 && rel.height <= 88
                    if visibleCompact, copyAXActions(cur.node).contains("AXPress") {
                        let rKey = "\(Int(rel.minX / 4))|\(Int(rel.minY / 4))|\(Int(rel.height / 4))"
                        nextClickableRow = (cur.node, rel, rKey)
                    }
                }

                if var entry = extractElementIfUseful(node: cur.node, snap: snap, winInfo: winInfo, inWebArea: true, inTabGroup: inTabStrip, webDepth: nextDepth, seenKeys: &seenKeys) {
                    if let row = cur.clickableRow {
                        if entry.role != "AXStaticText" {
                            nativeInteractiveRowKeys.insert(row.key)
                        } else if !nativeInteractiveRowKeys.contains(row.key) && !promotedRowKeys.contains(row.key) {
                            let lbl = (!entry.title.isEmpty ? entry.title : entry.value).trimmingCharacters(in: .whitespacesAndNewlines)
                            if !lbl.isEmpty {
                                promotedRowKeys.insert(row.key)
                                entry = AXElemEntry(
                                    id: "",
                                    element: row.element,
                                    role: "AXMenuItem",
                                    subrole: "",
                                    title: String(lbl.prefix(64)),
                                    value: "",
                                    rect: row.rect,
                                    enabled: entry.enabled,
                                    selected: false,
                                    inWebArea: true,
                                    isTab: false,
                                    actions: ["AXPress"]
                                )
                            }
                        }
                    }
                    let isLeftSidebar = webRect.width > 960
                        && (entry.role == "AXLink" || entry.role == "AXStaticText")
                        && entry.rect.maxX < (webRect.minX + 240)
                        && entry.rect.minY > (webRect.minY + 68)
                    // Only hoist actual browser tab-bar tabs (Vivaldi outer browser.html at depth 1 when Pass 1 had no native tabs); keep in-page ARIA tabs inside pageWebEntries
                    let isBrowserStripTab = entry.isTab && cur.webDepth == 1 && !nativeChromeTabsFound
                    if isBrowserStripTab {
                        if tabEntries.count < 80 {
                            tabEntries.append(entry)
                        }
                    } else if cur.webDepth >= 2 {
                        if isLeftSidebar {
                            if pageSidebarEntries.count < 40 { pageSidebarEntries.append(entry) }
                        } else if entry.role == "AXStaticText" {
                            if pageTexts.count < 50 { pageTexts.append(entry) }
                        } else {
                            pageWebEntries.append(entry)
                        }
                    } else if outerWebEntries.count < 110 {
                        if isLeftSidebar {
                            if outerSidebarEntries.count < 40 { outerSidebarEntries.append(entry) }
                        } else if entry.role == "AXStaticText" {
                            if outerTexts.count < 50 { outerTexts.append(entry) }
                        } else {
                            outerWebEntries.append(entry)
                        }
                    }
                }

                let children = resolveNodeChildren(node: cur.node, snap: snap, inWebArea: true)
                if !children.isEmpty {
                    for ch in children.prefix(250) where webQueue.count < maxNodes * 2 {
                        webQueue.append((ch, inTabStrip, nextDepth, isTiny, isListContainer, nextClickableRow))
                    }
                }
            }
        }
    }

    runPass2()
    // Re-probe once if a nested-page browser (e.g. Vivaldi outer browser.html) transiently returned 0 inner-page controls during a modal/DOM re-render
    if isKnownBrowser && !webAreas.isEmpty
        && pageWebEntries.isEmpty && pageTexts.isEmpty && pageSidebarEntries.isEmpty
        && AXCache.shared.hadNestedWebArea(windowID: winInfo.windowID) {
        usleep(85_000)
        flushPendingWebUpdates(appElem: appElem, winInfo: winInfo)
        runPass2()
    }

    func dedupTexts(_ texts: [AXElemEntry], against allInteractive: [AXElemEntry]) -> [AXElemEntry] {
        return texts.filter { st in
            let stLabel = !st.value.isEmpty ? st.value : st.title
            let stCenter = CGPoint(x: st.rect.midX, y: st.rect.midY)
            return !allInteractive.contains { inter in
                let il = !inter.title.isEmpty ? inter.title : inter.value
                guard !stLabel.isEmpty && (il == stLabel || il.contains(stLabel)) else { return false }
                let nearOrigin = abs(inter.rect.minX - st.rect.minX) < 28 && abs(inter.rect.minY - st.rect.minY) < 18
                return inter.rect.insetBy(dx: -4, dy: -4).contains(stCenter) || nearOrigin
            }
        }
    }

    // Cap emitted browser tabs to 24 (always keeping the selected tab + nearest tabs) while preserving all tabs in AXCache for lookup/Tab-Guard
    let emittedTabs: [AXElemEntry]
    let maxEmittedTabs = 24
    if tabEntries.count <= maxEmittedTabs {
        emittedTabs = tabEntries
    } else if let selIdx = tabEntries.firstIndex(where: { $0.selected }) {
        let half = maxEmittedTabs / 2
        let start = max(0, min(selIdx - half, tabEntries.count - maxEmittedTabs))
        emittedTabs = Array(tabEntries[start..<(start + maxEmittedTabs)])
    } else {
        emittedTabs = Array(tabEntries.prefix(maxEmittedTabs))
    }

    var combined: [AXElemEntry] = []
    combined.append(contentsOf: emittedTabs)

    if hasNestedWebArea && (!pageWebEntries.isEmpty || !pageTexts.isEmpty || !pageSidebarEntries.isEmpty) {
        if !chromeMenuEntries.isEmpty && combined.count < maxElements {
            combined.append(contentsOf: chromeMenuEntries.prefix(min(30, maxElements - combined.count)))
        }
        let filteredPageTexts = dedupTexts(pageTexts, against: emittedTabs + pageWebEntries + pageSidebarEntries)
        combined.append(contentsOf: pageWebEntries)
        if combined.count < maxElements {
            combined.append(contentsOf: filteredPageTexts.prefix(maxElements - combined.count))
        }
        if combined.count < maxElements {
            combined.append(contentsOf: pageSidebarEntries.prefix(maxElements - combined.count))
        }
        // Keep essential top navigation/address bar at the tail while dropping left-rail & bottom status-bar chrome noise
        var topBarCount = 0
        var essentialOuterChrome: [AXElemEntry] = []
        for e in outerWebEntries {
            let isLeftRail = e.rect.minX <= 12 && e.rect.width <= 44 && e.rect.minY > 40
            let isBottomStatus = e.rect.minY >= winInfo.bounds.height - 42 && e.rect.height <= 36
            let isTrafficLight = e.title.isEmpty && e.value.isEmpty && e.rect.width <= 24 && e.rect.height <= 24 && e.rect.minY < 32
            if isLeftRail || isBottomStatus || isTrafficLight {
                continue
            }
            let isAddressInput = (e.role == "AXTextField" || e.role == "AXSearchField" || e.role == "AXComboBox") && e.rect.minY < 110
            if isAddressInput {
                essentialOuterChrome.append(e)
            } else if e.rect.minY < 96 && topBarCount < 8 {
                essentialOuterChrome.append(e)
                topBarCount += 1
            }
        }
        if combined.count < maxElements {
            combined.append(contentsOf: essentialOuterChrome.prefix(maxElements - combined.count))
        }
        // Avoid duplicating chromeMenuEntries already hoisted above
        if combined.count < maxElements {
            combined.append(contentsOf: filteredChromeControls.prefix(maxElements - combined.count))
        }
    } else {
        let filteredTexts = dedupTexts(outerTexts, against: emittedTabs + chromeEntries + outerWebEntries + outerSidebarEntries)
        combined.append(contentsOf: chromeEntries)
        combined.append(contentsOf: outerWebEntries)
        if combined.count < maxElements {
            combined.append(contentsOf: filteredTexts.prefix(maxElements - combined.count))
        }
        if combined.count < maxElements {
            combined.append(contentsOf: outerSidebarEntries.prefix(maxElements - combined.count))
        }
    }

    let numbered = AXCache.shared.assignAndStore(
        windowID: winInfo.windowID,
        rawEntries: Array(combined.prefix(maxElements)),
        allTabs: tabEntries,
        preserveIDs: preserveIDs
    )
    if let dw = deepestWebArea {
        AXCache.shared.setLastWebArea(windowID: winInfo.windowID, element: dw)
    }
    AXCache.shared.setNestedPageOutcome(
        windowID: winInfo.windowID,
        hasNestedWeb: hasNestedWebArea,
        pageContentCount: pageWebEntries.count + pageTexts.count + pageSidebarEntries.count
    )
    if (!isKnownBrowser && numbered.count > 4) || !webAreas.isEmpty {
        AXEnablementCache.shared.markReady(pid: winInfo.pid)
    }
    return numbered
}

private func formatAXEntry(_ e: AXElemEntry, sx: Double, sy: Double) -> String {
    let r = e.isTab ? "tab" : simplifyRole(e.role, subrole: e.subrole)
    let lbl = e.title.isEmpty ? "" : " \"\(e.title)\""
    let val = (!e.isTab && !e.value.isEmpty && e.value != e.title) ? " val=\"\(e.value)\"" : ""
    let flags = (e.selected ? " sel" : "") + (e.enabled ? "" : " dis")
    let cx = Int((e.rect.midX * sx).rounded())
    let cy = Int((e.rect.midY * sy).rounded())
    return "\(e.id) \(r)\(lbl)\(val) @\(cx),\(cy)\(flags)"
}

private func formatAXLines(_ entries: [AXElemEntry], winBounds: CGRect, coordSpace: CGSize) -> String {
    if entries.isEmpty {
        return "(no accessible controls found; visual canvas/game)"
    }
    let sx = winBounds.width > 0 ? (coordSpace.width / winBounds.width) : 1.0
    let sy = winBounds.height > 0 ? (coordSpace.height / winBounds.height) : 1.0
    return entries.map { formatAXEntry($0, sx: sx, sy: sy) }.joined(separator: "\n")
}

private func formatAXDiff(prev: [AXElemEntry], curr: [AXElemEntry], winBounds: CGRect, coordSpace: CGSize) -> String? {
    if prev.isEmpty || curr.isEmpty {
        return nil
    }
    let sx = winBounds.width > 0 ? (coordSpace.width / winBounds.width) : 1.0
    let sy = winBounds.height > 0 ? (coordSpace.height / winBounds.height) : 1.0

    func semKey(_ e: AXElemEntry) -> String {
        let r = e.isTab ? "tab" : e.role
        return "\(r)|\(e.title)|\(Int(e.rect.minX / 24))|\(Int(e.rect.minY / 24))"
    }

    var prevBuckets: [String: [AXElemEntry]] = [:]
    for e in prev {
        prevBuckets[semKey(e), default: []].append(e)
    }

    var diffLines: [String] = []
    var changedOrAdded = 0
    var unchanged = 0

    for e in curr {
        let k = semKey(e)
        if var bucket = prevBuckets[k], !bucket.isEmpty {
            let old = bucket.removeFirst()
            prevBuckets[k] = bucket
            let moved = abs(old.rect.minX - e.rect.minX) > 16 || abs(old.rect.minY - e.rect.minY) > 16
            if old.value != e.value || old.selected != e.selected || old.enabled != e.enabled || old.id != e.id || moved {
                diffLines.append("~ \(formatAXEntry(e, sx: sx, sy: sy))")
                changedOrAdded += 1
            } else {
                unchanged += 1
            }
        } else {
            diffLines.append("+ \(formatAXEntry(e, sx: sx, sy: sy))")
            changedOrAdded += 1
        }
    }

    var removedCount = 0
    for (_, remList) in prevBuckets {
        for old in remList {
            let r = old.isTab ? "tab" : simplifyRole(old.role, subrole: old.subrole)
            let lbl = old.title.isEmpty ? "" : " \"\(old.title)\""
            diffLines.append("- \(r)\(lbl)")
            removedCount += 1
        }
    }

    if (changedOrAdded + removedCount) > max(12, curr.count / 2) {
        return nil
    }
    let header = "--- AX DIFF (total=\(curr.count) unchanged=\(unchanged)) ---"
    if diffLines.isEmpty {
        return "\(header)\n(no DOM changes)"
    }
    return "\(header)\n" + diffLines.joined(separator: "\n")
}

// MARK: - Floating Non-Activating Virtual Cursor Overlay

private enum CursorActionEffect: Sendable {
    case move
    case leftClick
    case rightClick
    case doubleClick
    case scroll(dx: Int32, dy: Int32)
    case dragStart
}

private func normalizeWindowTitleFull(_ raw: String) -> String {
    var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if s.hasPrefix("("), let closeIdx = s.firstIndex(of: ")") {
        let inside = s[s.index(after: s.startIndex)..<closeIdx]
        let isCount = !inside.isEmpty && inside.allSatisfy { $0.isNumber || $0 == "." || $0 == "," || $0 == "+" }
        if isCount {
            s = String(s[s.index(after: closeIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
    return s.lowercased()
}

private func normalizeWindowTitleForTabMatch(_ raw: String) -> String {
    return String(normalizeWindowTitleFull(raw).prefix(64))
}

private func splitEllipsisTitle(_ normalized: String) -> (prefix: String, suffix: String)? {
    if let r = normalized.range(of: "…") {
        let pre = String(normalized[..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
        let suf = String(normalized[r.upperBound...]).trimmingCharacters(in: .whitespaces)
        return (pre, suf)
    }
    if let r = normalized.range(of: "...") {
        let pre = String(normalized[..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
        let suf = String(normalized[r.upperBound...]).trimmingCharacters(in: .whitespaces)
        return (pre, suf)
    }
    return nil
}

/// Ellipsis-aware title equivalence (handles Vivaldi/Chromium middle-ellipsized titles and 64-char prefixes).
private func titlesMatchForTabGuard(_ aRaw: String, _ bRaw: String) -> Bool {
    let a = normalizeWindowTitleFull(aRaw)
    let b = normalizeWindowTitleFull(bRaw)
    if a.isEmpty || b.isEmpty { return false }
    if a == b { return true }
    if let (pre, suf) = splitEllipsisTitle(a), !pre.isEmpty {
        if b.hasPrefix(pre) && (suf.isEmpty || b.hasSuffix(suf) || b.contains(suf)) {
            return true
        }
    }
    if let (pre, suf) = splitEllipsisTitle(b), !pre.isEmpty {
        if a.hasPrefix(pre) && (suf.isEmpty || a.hasSuffix(suf) || a.contains(suf)) {
            return true
        }
    }
    let minLen = min(a.count, b.count)
    if minLen >= 48 && (a.hasPrefix(b) || b.hasPrefix(a)) {
        return true
    }
    return false
}

private struct WindowOcclusionInfo {
    let onScreen: Bool
    let pointVisible: Bool
    let liveTitle: String?
    let windowBounds: CGRect
    let frontRects: [CGRect]
}

private func subtractOccludingRects(_ base: CGRect, occluders: [CGRect]) -> [CGRect] {
    guard base.width > 0.5, base.height > 0.5 else { return [] }
    var visible: [CGRect] = [base]
    for occ in occluders {
        guard !visible.isEmpty else { break }
        if !occ.intersects(base) { continue }
        var next: [CGRect] = []
        next.reserveCapacity(min(64, visible.count + 4))
        for r in visible {
            let inter = r.intersection(occ)
            if inter.isNull || inter.width <= 0.5 || inter.height <= 0.5 {
                next.append(r)
                continue
            }
            // Top strip
            if inter.minY > r.minY + 0.5 {
                next.append(CGRect(x: r.minX, y: r.minY, width: r.width, height: inter.minY - r.minY))
            }
            // Bottom strip
            if r.maxY > inter.maxY + 0.5 {
                next.append(CGRect(x: r.minX, y: inter.maxY, width: r.width, height: r.maxY - inter.maxY))
            }
            // Left middle strip
            if inter.minX > r.minX + 0.5 {
                next.append(CGRect(x: r.minX, y: inter.minY, width: inter.minX - r.minX, height: inter.height))
            }
            // Right middle strip
            if r.maxX > inter.maxX + 0.5 {
                next.append(CGRect(x: inter.maxX, y: inter.minY, width: r.maxX - inter.maxX, height: inter.height))
            }
        }
        visible = next.count > 64 ? Array(next.prefix(64)) : next
    }
    return visible
}

private func windowOcclusionState(windowID: Int, absPoint: CGPoint?) -> WindowOcclusionInfo {
    let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
    guard let list = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else {
        return WindowOcclusionInfo(onScreen: false, pointVisible: false, liveTitle: nil, windowBounds: .zero, frontRects: [])
    }
    let selfPID = ProcessInfo.processInfo.processIdentifier
    var frontRects: [CGRect] = []
    for raw in list {
        guard let wid = raw[kCGWindowNumber as String] as? Int, wid > 0 else { continue }
        guard let pidNum = raw[kCGWindowOwnerPID as String] as? Int32, pidNum != selfPID else { continue }
        let layer = raw[kCGWindowLayer as String] as? Int ?? 0
        if layer < 0 { continue }
        let alpha = raw[kCGWindowAlpha as String] as? Double ?? 1.0
        if alpha <= 0.01 { continue }
        guard let bDict = raw[kCGWindowBounds as String] as? [String: Any],
              let rect = CGRect(dictionaryRepresentation: bDict as CFDictionary) else { continue }
        if wid == windowID {
            let title = (raw[kCGWindowName as String] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let clippedFront = frontRects.filter { $0.intersects(rect) }
            let visible: Bool
            if let pt = absPoint {
                visible = rect.contains(pt) && !clippedFront.contains(where: { $0.contains(pt) })
            } else {
                visible = !subtractOccludingRects(rect, occluders: clippedFront).isEmpty
            }
            return WindowOcclusionInfo(
                onScreen: true,
                pointVisible: visible,
                liveTitle: (title?.isEmpty == false) ? title : nil,
                windowBounds: rect,
                frontRects: clippedFront
            )
        }
        if rect.width >= 30 && rect.height >= 30 {
            let owner = raw[kCGWindowOwnerName as String] as? String ?? ""
            let winTitle = raw[kCGWindowName as String] as? String ?? ""
            let sharing = raw[kCGWindowSharingState as String] as? Int ?? 1
            let isOtherCuaOverlay = (winTitle == "__cua_overlay__")
                || ((owner == "cua" || owner == "cua-driver") && (layer > 0 || sharing == 0))
            if !isOtherCuaOverlay && owner != "Window Server" && owner != "Dock" && owner != "Control Center" && owner != "Notification Center" && owner != "cua-driver" {
                frontRects.append(rect)
            }
        }
    }
    return WindowOcclusionInfo(onScreen: false, pointVisible: false, liveTitle: nil, windowBounds: .zero, frontRects: [])
}

private func fittsGlideDuration(distance: CGFloat) -> Double {
    if distance < 14.0 { return 0.0 }
    let d = Double(distance)
    return min(0.195, max(0.072, 0.056 + 0.024 * log2(1.0 + d / 24.0)))
}

@MainActor
private final class NonActivatingOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class FlippedOverlayCanvasView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
private final class VirtualCursorHost {
    static let shared = VirtualCursorHost()

    private static let indigoColor = CGColor(red: 91.0 / 255.0, green: 92.0 / 255.0, blue: 246.0 / 255.0, alpha: 1.0)
    private static let indigoTrailColor = CGColor(red: 99.0 / 255.0, green: 102.0 / 255.0, blue: 241.0 / 255.0, alpha: 1.0)
    private static let indigoRingColor = CGColor(red: 118.0 / 255.0, green: 120.0 / 255.0, blue: 255.0 / 255.0, alpha: 1.0)
    private static let amberRingColor = CGColor(red: 245.0 / 255.0, green: 158.0 / 255.0, blue: 11.0 / 255.0, alpha: 1.0)
    private static let darkHaloColor = CGColor(red: 15.0 / 255.0, green: 20.0 / 255.0, blue: 38.0 / 255.0, alpha: 0.28)
    private static let pureWhiteColor = CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)

    private var panel: NonActivatingOverlayPanel?
    private var rootLayer: CALayer?
    private var visibleMaskLayer: CAShapeLayer?
    private var targetBoxLayer: CAShapeLayer?
    private var trailLayers: [CAShapeLayer] = []
    private var rippleLayerA: CAShapeLayer?
    private var rippleLayerB: CAShapeLayer?
    private var scrollCueLayer: CAShapeLayer?
    private var keyBadgeLayer: CALayer?
    private var keyBadgeTextLayer: CATextLayer?
    private var cursorContainerLayer: CALayer?
    private var cursorHaloLayer: CAShapeLayer?
    private var cursorBodyLayer: CAShapeLayer?

    private var activeScreenCGRect: CGRect = .zero
    private var backingScale: CGFloat = 2.0

    // Physics & trajectory state (in global CoreGraphics coordinates)
    private var hasPosition = false
    private var curPos: CGPoint = .zero
    private var curVel: CGPoint = .zero
    private var prevTargetPos: CGPoint = .zero
    private var moveActive = false
    private var moveElapsed: Double = 0
    private var moveDuration: Double = 0.12
    private var bezierP0: CGPoint = .zero
    private var bezierC1: CGPoint = .zero
    private var bezierC2: CGPoint = .zero
    private var bezierP1: CGPoint = .zero
    private var arcSign: CGFloat = 1.0
    private var dragActive = false
    private var dragTarget: CGPoint = .zero

    // Trail ring buffer (recent rendered tip positions in CG coordinates)
    private let trailCapacity = 8
    private var trailPoints: [CGPoint] = []
    private var trailIntensity: CGFloat = 0.0

    // Transient micro-effects
    private var pendingClickEffect: CursorActionEffect? = nil
    private var clickSquishAge: Double = -1.0
    private var rippleAgeA: Double = -1.0
    private var rippleAgeB: Double = -1.0
    private var rippleColorA: CGColor = VirtualCursorHost.indigoRingColor
    private var rippleCenter: CGPoint = .zero
    private var targetBoxAge: Double = -1.0
    private var targetBoxRectCG: CGRect = .zero
    private var lastTargetBoxPathRect: CGRect = .zero
    private var scrollCueAge: Double = -1.0
    private var scrollDir: (dx: Int32, dy: Int32) = (0, 0)
    private var keyBadgeAge: Double = -1.0

    // Persistent window/tab binding + smooth visibility fade + idle auto-hide
    private var boundWindowID: Int? = nil
    private var boundTabTitle: String = ""
    private var batchDepth = 0
    private var batchExecuting: Bool { batchDepth > 0 }
    private var desiredOpacity: Float = 0.0
    private var currentOpacity: Float = 0.0
    private var lastTickTime: CFTimeInterval = 0
    private var lastActionTime: CFTimeInterval = 0
    private var lastDragOccCheck: CFTimeInterval = 0
    private var frameTimer: Timer?
    private var visibilityTimer: Timer?

    private let disabled = ProcessInfo.processInfo.environment["CUA_DISABLE_OVERLAY"] == "1"

    private static func buildFigmaModernCurvePath() -> CGPath {
        let p = CGMutablePath()
        p.move(to: CGPoint(x: 0.0, y: 0.0))
        p.addLine(to: CGPoint(x: 6.4, y: 24.4))
        p.addQuadCurve(to: CGPoint(x: 7.9, y: 24.7), control: CGPoint(x: 6.8, y: 25.6))
        p.addCurve(to: CGPoint(x: 13.4, y: 16.8), control1: CGPoint(x: 9.9, y: 21.8), control2: CGPoint(x: 11.6, y: 18.6))
        p.addCurve(to: CGPoint(x: 21.6, y: 12.2), control1: CGPoint(x: 15.2, y: 15.0), control2: CGPoint(x: 18.2, y: 13.8))
        p.addQuadCurve(to: CGPoint(x: 21.7, y: 10.9), control: CGPoint(x: 22.7, y: 11.7))
        p.closeSubpath()
        return p
    }

    private func screenInfo(containing cgPt: CGPoint) -> (screen: NSScreen, cgRect: CGRect)? {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return nil }
        let primaryH = CGDisplayBounds(CGMainDisplayID()).height
        for sc in screens {
            let sf = sc.frame
            let cgR = CGRect(x: sf.origin.x, y: primaryH - sf.origin.y - sf.size.height, width: sf.size.width, height: sf.size.height)
            if cgR.contains(cgPt) {
                return (sc, cgR)
            }
        }
        guard let fallback = NSScreen.main ?? screens.first else { return nil }
        let sf = fallback.frame
        let cgR = CGRect(x: sf.origin.x, y: primaryH - sf.origin.y - sf.size.height, width: sf.size.width, height: sf.size.height)
        return (fallback, cgR)
    }

    private func toLocal(_ cgPt: CGPoint) -> CGPoint {
        return CGPoint(x: cgPt.x - activeScreenCGRect.origin.x, y: cgPt.y - activeScreenCGRect.origin.y)
    }

    private func toLocal(_ cgRect: CGRect) -> CGRect {
        return CGRect(
            x: cgRect.origin.x - activeScreenCGRect.origin.x,
            y: cgRect.origin.y - activeScreenCGRect.origin.y,
            width: cgRect.width,
            height: cgRect.height
        )
    }

    private func updateVisibleRegionMask(windowBounds: CGRect, frontRects: [CGRect]) {
        guard let maskLayer = visibleMaskLayer else { return }
        let visibleCG = subtractOccludingRects(windowBounds, occluders: frontRects)
        let path = CGMutablePath()
        for r in visibleCG {
            let localR = toLocal(r)
            if localR.width > 0.5 && localR.height > 0.5 {
                path.addRect(localR)
            }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        maskLayer.path = path
        CATransaction.commit()
    }

    private func ensurePanel(for cgPt: CGPoint) -> Bool {
        if disabled { return false }
        guard let (sc, cgRect) = screenInfo(containing: cgPt) else { return false }
        let scale = max(1.0, sc.backingScaleFactor)

        if let p = panel, let root = rootLayer {
            if p.frame != sc.frame {
                // Display switch: reset cursor trail/position so it never shoots across monitors
                hasPosition = false
                moveActive = false
                trailPoints.removeAll()
                trailIntensity = 0.0
                p.setFrame(sc.frame, display: false)
                activeScreenCGRect = cgRect
                root.frame = CGRect(origin: .zero, size: sc.frame.size)
                visibleMaskLayer?.frame = root.bounds
                applyContentsScale(scale)
            } else if abs(backingScale - scale) > 0.01 {
                applyContentsScale(scale)
            }
            return true
        }

        let contentView = FlippedOverlayCanvasView(frame: CGRect(origin: .zero, size: sc.frame.size))
        contentView.wantsLayer = true
        let root = CALayer()
        root.frame = CGRect(origin: .zero, size: sc.frame.size)
        root.isGeometryFlipped = true
        root.opacity = 0.0
        let maskLayer = CAShapeLayer()
        maskLayer.frame = root.bounds
        maskLayer.fillColor = CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        root.mask = maskLayer
        contentView.layer = root

        let p = NonActivatingOverlayPanel(
            contentRect: sc.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.title = "__cua_overlay__"
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false
        p.sharingType = .none
        p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.floatingWindow)) + 1)
        p.collectionBehavior = [.stationary, .ignoresCycle, .fullScreenAuxiliary]
        p.contentView = contentView

        let targetBox = CAShapeLayer()
        targetBox.fillColor = CGColor(red: 91.0 / 255.0, green: 92.0 / 255.0, blue: 246.0 / 255.0, alpha: 0.11)
        targetBox.strokeColor = VirtualCursorHost.indigoColor
        targetBox.lineWidth = 2.0
        targetBox.opacity = 0.0
        root.addSublayer(targetBox)

        var trails: [CAShapeLayer] = []
        for _ in 0..<(trailCapacity - 1) {
            let seg = CAShapeLayer()
            seg.fillColor = nil
            seg.strokeColor = VirtualCursorHost.indigoTrailColor
            seg.lineCap = .round
            seg.lineJoin = .round
            seg.opacity = 0.0
            root.addSublayer(seg)
            trails.append(seg)
        }

        let ripA = CAShapeLayer()
        ripA.fillColor = nil
        ripA.strokeColor = VirtualCursorHost.indigoRingColor
        ripA.lineWidth = 2.2
        ripA.opacity = 0.0
        root.addSublayer(ripA)

        let ripB = CAShapeLayer()
        ripB.fillColor = nil
        ripB.strokeColor = VirtualCursorHost.amberRingColor
        ripB.lineWidth = 2.0
        ripB.opacity = 0.0
        root.addSublayer(ripB)

        let scCue = CAShapeLayer()
        scCue.fillColor = nil
        scCue.strokeColor = VirtualCursorHost.indigoColor
        scCue.lineWidth = 2.2
        scCue.lineCap = .round
        scCue.lineJoin = .round
        scCue.opacity = 0.0
        root.addSublayer(scCue)

        let kBadge = CALayer()
        kBadge.backgroundColor = CGColor(red: 18.0 / 255.0, green: 21.0 / 255.0, blue: 30.0 / 255.0, alpha: 0.90)
        kBadge.borderColor = CGColor(red: 118.0 / 255.0, green: 120.0 / 255.0, blue: 255.0 / 255.0, alpha: 0.72)
        kBadge.borderWidth = 1.2
        kBadge.cornerRadius = 7.0
        kBadge.shadowColor = CGColor(red: 0, green: 0, blue: 0, alpha: 1)
        kBadge.shadowOpacity = 0.35
        kBadge.shadowRadius = 4.0
        kBadge.shadowOffset = CGSize(width: 0, height: 2)
        kBadge.opacity = 0.0

        let kText = CATextLayer()
        kText.foregroundColor = VirtualCursorHost.pureWhiteColor
        kText.alignmentMode = .center
        kText.font = NSFont.systemFont(ofSize: 12.0, weight: .semibold)
        kText.fontSize = 12.0
        kBadge.addSublayer(kText)
        root.addSublayer(kBadge)

        let cursorPath = Self.buildFigmaModernCurvePath()
        let container = CALayer()
        container.bounds = CGRect(x: 0, y: 0, width: 1, height: 1)
        container.anchorPoint = CGPoint(x: 0, y: 0)

        let halo = CAShapeLayer()
        halo.path = cursorPath
        halo.fillColor = nil
        halo.strokeColor = VirtualCursorHost.darkHaloColor
        halo.lineWidth = 4.6
        halo.lineJoin = .round
        halo.lineCap = .round
        container.addSublayer(halo)

        let body = CAShapeLayer()
        body.path = cursorPath
        body.fillColor = VirtualCursorHost.indigoColor
        body.strokeColor = VirtualCursorHost.pureWhiteColor
        body.lineWidth = 2.4
        body.lineJoin = .round
        body.lineCap = .round
        body.shadowPath = cursorPath
        body.shadowColor = CGColor(red: 10.0 / 255.0, green: 14.0 / 255.0, blue: 28.0 / 255.0, alpha: 1.0)
        body.shadowOpacity = 0.34
        body.shadowRadius = 4.0
        body.shadowOffset = CGSize(width: 1.2, height: 2.2)
        container.addSublayer(body)

        root.addSublayer(container)

        self.panel = p
        self.rootLayer = root
        self.visibleMaskLayer = maskLayer
        self.targetBoxLayer = targetBox
        self.trailLayers = trails
        self.rippleLayerA = ripA
        self.rippleLayerB = ripB
        self.scrollCueLayer = scCue
        self.keyBadgeLayer = kBadge
        self.keyBadgeTextLayer = kText
        self.cursorContainerLayer = container
        self.cursorHaloLayer = halo
        self.cursorBodyLayer = body
        self.activeScreenCGRect = cgRect
        applyContentsScale(scale)
        return true
    }

    private func applyContentsScale(_ scale: CGFloat) {
        backingScale = scale
        rootLayer?.contentsScale = scale
        visibleMaskLayer?.contentsScale = scale
        targetBoxLayer?.contentsScale = scale
        for seg in trailLayers { seg.contentsScale = scale }
        rippleLayerA?.contentsScale = scale
        rippleLayerB?.contentsScale = scale
        scrollCueLayer?.contentsScale = scale
        keyBadgeLayer?.contentsScale = scale
        keyBadgeTextLayer?.contentsScale = scale
        cursorHaloLayer?.contentsScale = scale
        cursorBodyLayer?.contentsScale = scale
    }

    private func ensureWatchdog() {
        guard visibilityTimer == nil else { return }
        let t = Timer(timeInterval: 0.35, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.checkVisibilityWatchdog()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        visibilityTimer = t
    }

    private func ensureFrameLoop() {
        guard frameTimer == nil else { return }
        lastTickTime = CACurrentMediaTime()
        let t = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.tickFrame()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        frameTimer = t
    }

    private func stopFrameLoop() {
        frameTimer?.invalidate()
        frameTimer = nil
    }

    func setBatchExecuting(_ active: Bool) {
        if active {
            batchDepth += 1
            lastActionTime = CACurrentMediaTime()
        } else {
            batchDepth = max(0, batchDepth - 1)
        }
    }

    func syncWindowTitle(windowID: Int, title: String) {
        guard boundWindowID == windowID else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            boundTabTitle = trimmed
        }
    }

    func performAction(
        to targetCG: CGPoint,
        windowID: Int,
        windowBounds: CGRect,
        windowTitle: String,
        targetRectCG: CGRect?,
        effect: CursorActionEffect,
        glideDuration: Double
    ) {
        guard ensurePanel(for: targetCG) else { return }
        lastActionTime = CACurrentMediaTime()
        let switchedWindow = (boundWindowID != nil && boundWindowID != windowID)
        boundWindowID = windowID
        let trimmedTitle = windowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty {
            boundTabTitle = trimmedTitle
        }

        let occ = windowOcclusionState(windowID: windowID, absPoint: targetCG)
        let effWinBounds = (occ.onScreen && occ.windowBounds.width > 1 && occ.windowBounds.height > 1) ? occ.windowBounds : windowBounds
        let isVisible = occ.onScreen && occ.pointVisible
        updateVisibleRegionMask(windowBounds: effWinBounds, frontRects: occ.frontRects)

        if !isVisible {
            // Target is occluded/off-screen: snap silently and hide immediately (never glide into foreground apps or spin 120Hz timer)
            curPos = targetCG
            prevTargetPos = targetCG
            bezierP1 = targetCG
            curVel = .zero
            hasPosition = true
            moveActive = false
            dragActive = false
            pendingClickEffect = nil
            trailPoints = [targetCG]
            trailIntensity = 0.0
            desiredOpacity = 0.0
            currentOpacity = 0.0
            stopFrameLoop()
            panel?.orderOut(nil)
            return
        }

        if switchedWindow || !hasPosition || !effWinBounds.contains(curPos) {
            let spawnX = max(effWinBounds.minX + 6.0, min(effWinBounds.maxX - 6.0, targetCG.x - 38.0))
            let spawnY = max(effWinBounds.minY + 6.0, min(effWinBounds.maxY - 6.0, targetCG.y + 26.0))
            let spawn = CGPoint(x: spawnX, y: spawnY)
            curPos = spawn
            prevTargetPos = spawn
            curVel = .zero
            trailPoints = [spawn]
            trailIntensity = 0.0
            hasPosition = true
        }

        let dx = targetCG.x - curPos.x
        let dy = targetCG.y - curPos.y
        let dist = hypot(dx, dy)

        if case .dragStart = effect {
            dragActive = true
            dragTarget = targetCG
        } else {
            dragActive = false
        }

        if dist >= 4.0 && glideDuration > 0.01 {
            let nx = -dy / max(dist, 1.0)
            let ny = dx / max(dist, 1.0)
            let arc = min(44.0, 0.13 * dist) * arcSign
            arcSign = -arcSign
            bezierP0 = curPos
            bezierC1 = CGPoint(x: curPos.x + dx * 0.30 + nx * arc, y: curPos.y + dy * 0.30 + ny * arc)
            bezierC2 = CGPoint(x: curPos.x + dx * 0.72 + nx * arc * 0.75, y: curPos.y + dy * 0.72 + ny * arc * 0.75)
            bezierP1 = targetCG
            moveDuration = glideDuration
            moveElapsed = 0.0
            moveActive = true
            pendingClickEffect = effect
        } else {
            bezierP0 = curPos
            bezierC1 = targetCG
            bezierC2 = targetCG
            bezierP1 = targetCG
            moveDuration = 0.001
            moveElapsed = 0.001
            moveActive = false
            triggerImmediateEffect(effect, at: targetCG)
            pendingClickEffect = nil
        }

        if let tr = targetRectCG {
            let clipped = tr.intersection(effWinBounds)
            if !clipped.isNull && clipped.width >= 6 && clipped.height >= 6 && clipped.width < effWinBounds.width * 0.85 {
                targetBoxRectCG = clipped
                targetBoxAge = 0.0
            }
        }

        desiredOpacity = 1.0
        panel?.orderFrontRegardless()
        ensureWatchdog()
        ensureFrameLoop()
    }

    func dragUpdate(to cgPt: CGPoint, windowID: Int) {
        guard !disabled, boundWindowID == windowID, ensurePanel(for: cgPt) else { return }
        let now = CACurrentMediaTime()
        lastActionTime = now
        if now - lastDragOccCheck >= 0.08 {
            lastDragOccCheck = now
            let occ = windowOcclusionState(windowID: windowID, absPoint: cgPt)
            updateVisibleRegionMask(windowBounds: occ.windowBounds, frontRects: occ.frontRects)
            if !(occ.onScreen && occ.pointVisible) {
                desiredOpacity = 0.0
                currentOpacity = 0.0
                panel?.orderOut(nil)
            } else if desiredOpacity <= 0.01 {
                desiredOpacity = 1.0
                panel?.orderFrontRegardless()
            }
        }
        dragActive = true
        moveActive = false
        pendingClickEffect = nil
        dragTarget = cgPt
        if desiredOpacity > 0.01 {
            ensureFrameLoop()
        }
    }

    func dragEnd(at cgPt: CGPoint, windowID: Int) {
        guard !disabled, boundWindowID == windowID else { return }
        lastActionTime = CACurrentMediaTime()
        dragActive = false
        dragTarget = cgPt
        bezierP1 = cgPt
        clickSquishAge = 0.055
        if desiredOpacity > 0.01 {
            ensureFrameLoop()
        }
    }

    func showKeyBadge(spec: String, windowID: Int, windowBounds: CGRect, windowTitle: String) {
        let canReuseCur = (boundWindowID == windowID) && hasPosition && windowBounds.contains(curPos)
        let anchor = canReuseCur ? curPos : CGPoint(x: windowBounds.midX, y: windowBounds.minY + 72.0)
        guard ensurePanel(for: anchor) else { return }
        lastActionTime = CACurrentMediaTime()
        boundWindowID = windowID
        let trimmedTitle = windowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty {
            boundTabTitle = trimmedTitle
        }
        let occ = windowOcclusionState(windowID: windowID, absPoint: anchor)
        updateVisibleRegionMask(windowBounds: occ.windowBounds, frontRects: occ.frontRects)
        guard occ.onScreen && occ.pointVisible else { return }
        if !canReuseCur {
            curPos = anchor
            prevTargetPos = anchor
            bezierP1 = anchor
            trailPoints = [anchor]
            hasPosition = true
        }
        let label = formatKeySpecLabel(spec)
        if let badge = keyBadgeLayer, let txt = keyBadgeTextLayer {
            let width = max(34.0, CGFloat(label.count) * 9.5 + 18.0)
            let height: CGFloat = 24.0
            let loc = toLocal(curPos)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            badge.frame = CGRect(x: loc.x + 22.0, y: loc.y + 18.0, width: width, height: height)
            txt.frame = CGRect(x: 0, y: 4.0, width: width, height: height - 6.0)
            txt.string = label
            CATransaction.commit()
        }
        keyBadgeAge = 0.0
        desiredOpacity = 1.0
        panel?.orderFrontRegardless()
        ensureWatchdog()
        ensureFrameLoop()
    }

    private func formatKeySpecLabel(_ spec: String) -> String {
        let parts = spec.lowercased().split(separator: "+").map { String($0).trimmingCharacters(in: .whitespaces) }
        var out = ""
        for part in parts {
            switch part {
            case "cmd", "command", "meta": out += "⌘"
            case "shift": out += "⇧"
            case "alt", "opt", "option": out += "⌥"
            case "ctrl", "control": out += "⌃"
            case "return", "enter": out += "↵"
            case "escape", "esc": out += "⎋"
            case "tab": out += "⇥"
            case "delete", "backspace": out += "⌫"
            case "space": out += "␣"
            case "up": out += "↑"
            case "down": out += "↓"
            case "left": out += "←"
            case "right": out += "→"
            default: out += part.uppercased()
            }
        }
        return out.isEmpty ? spec.uppercased() : out
    }

    private func triggerImmediateEffect(_ effect: CursorActionEffect, at pt: CGPoint) {
        switch effect {
        case .move:
            break
        case .leftClick, .dragStart:
            clickSquishAge = 0.0
            rippleCenter = pt
            rippleColorA = Self.indigoRingColor
            rippleAgeA = 0.0
            rippleAgeB = -1.0
        case .rightClick:
            clickSquishAge = 0.0
            rippleCenter = pt
            rippleColorA = Self.amberRingColor
            rippleAgeA = 0.0
            rippleAgeB = 0.0
        case .doubleClick:
            clickSquishAge = 0.0
            rippleCenter = pt
            rippleColorA = Self.indigoRingColor
            rippleAgeA = 0.0
            rippleAgeB = -0.075
        case .scroll(let dx, let dy):
            scrollDir = (dx, dy)
            scrollCueAge = 0.0
        }
    }

    private func checkVisibilityWatchdog() {
        guard let wid = boundWindowID else {
            visibilityTimer?.invalidate()
            visibilityTimer = nil
            return
        }
        let now = CACurrentMediaTime()
        if !batchExecuting && lastActionTime > 0 && (now - lastActionTime) > 8.0 {
            // Auto-hide cleanly after 8s idle and stop polling WindowServer
            hideNow(windowID: wid)
            return
        }
        let occ = windowOcclusionState(windowID: wid, absPoint: hasPosition ? curPos : nil)
        if occ.onScreen {
            updateVisibleRegionMask(windowBounds: occ.windowBounds, frontRects: occ.frontRects)
        }
        var shouldShow = occ.onScreen && occ.pointVisible
        if shouldShow && !batchExecuting, let liveT = occ.liveTitle, !boundTabTitle.isEmpty {
            if !titlesMatchForTabGuard(liveT, boundTabTitle) {
                shouldShow = false
            }
        }
        let nextOpacity: Float = shouldShow ? 1.0 : 0.0
        if abs(nextOpacity - desiredOpacity) > 0.01 {
            desiredOpacity = nextOpacity
            if desiredOpacity > 0.0 {
                panel?.orderFrontRegardless()
            }
            ensureFrameLoop()
        }
        if !occ.onScreen && findWindow(wid) == nil {
            hideNow(windowID: wid)
        }
    }

    private static func minJerk(_ u: Double) -> CGFloat {
        let c = max(0.0, min(1.0, u))
        return CGFloat(10.0 * c * c * c - 15.0 * c * c * c * c + 6.0 * c * c * c * c * c)
    }

    private static func evalCubicBezier(_ p0: CGPoint, _ c1: CGPoint, _ c2: CGPoint, _ p1: CGPoint, _ s: CGFloat) -> CGPoint {
        let ms = 1.0 - s
        let x = ms * ms * ms * p0.x + 3.0 * ms * ms * s * c1.x + 3.0 * ms * s * s * c2.x + s * s * s * p1.x
        let y = ms * ms * ms * p0.y + 3.0 * ms * ms * s * c1.y + 3.0 * ms * s * s * c2.y + s * s * s * p1.y
        return CGPoint(x: x, y: y)
    }

    private func tickFrame() {
        let now = CACurrentMediaTime()
        let rawDt = now - lastTickTime
        lastTickTime = now
        let dt = max(1.0 / 240.0, min(1.0 / 60.0, rawDt))

        // 1. Evaluate active trajectory target
        let targetPos: CGPoint
        if dragActive {
            targetPos = dragTarget
        } else if moveActive {
            moveElapsed += dt
            let u = min(1.0, moveElapsed / max(0.001, moveDuration))
            targetPos = Self.evalCubicBezier(bezierP0, bezierC1, bezierC2, bezierP1, Self.minJerk(u))
            if u >= 1.0 {
                moveActive = false
                if let eff = pendingClickEffect {
                    triggerImmediateEffect(eff, at: bezierP1)
                    pendingClickEffect = nil
                }
            }
        } else {
            targetPos = bezierP1
        }

        // 2. Second-order spring-damper integration (f=8.8Hz, zeta=0.80, r=0.25, 3 sub-steps)
        let fHz: Double = dragActive ? 14.0 : 8.8
        let zeta: Double = dragActive ? 0.92 : 0.80
        let rResp: Double = 0.25
        let k1 = zeta / (Double.pi * fHz)
        let k2 = 1.0 / pow(2.0 * Double.pi * fHz, 2.0)
        let k3 = (rResp * zeta) / (2.0 * Double.pi * fHz)
        let subSteps = 3
        let sdt = dt / Double(subSteps)
        for _ in 0..<subSteps {
            let xdx = Double(targetPos.x - prevTargetPos.x) / sdt
            let xdy = Double(targetPos.y - prevTargetPos.y) / sdt
            prevTargetPos = targetPos
            curPos.x += CGFloat(sdt) * curVel.x
            curPos.y += CGFloat(sdt) * curVel.y
            let ax = (Double(targetPos.x) + k3 * xdx - Double(curPos.x) - k1 * Double(curVel.x)) / k2
            let ay = (Double(targetPos.y) + k3 * xdy - Double(curPos.y) - k1 * Double(curVel.y)) / k2
            curVel.x += CGFloat(sdt * ax)
            curVel.y += CGFloat(sdt * ay)
        }

        let speed = hypot(curVel.x, curVel.y)
        let distToTarget = hypot(targetPos.x - curPos.x, targetPos.y - curPos.y)
        let settledMotion = !moveActive && !dragActive && distToTarget < 0.35 && speed < 3.0
        if settledMotion {
            curPos = targetPos
            curVel = .zero
        }

        // 3. Trail buffer + smooth velocity-driven intensity decay
        if trailPoints.isEmpty {
            trailPoints = [curPos]
        } else if hypot(curPos.x - trailPoints.last!.x, curPos.y - trailPoints.last!.y) >= 1.5 || speed > 25.0 {
            trailPoints.append(curPos)
            if trailPoints.count > trailCapacity {
                trailPoints.removeFirst(trailPoints.count - trailCapacity)
            }
        }
        let targetTrail = (speed > 38.0) ? min(1.0, (speed - 38.0) / 360.0) : 0.0
        let trailLerp: CGFloat = (targetTrail > trailIntensity) ? 0.38 : 0.20
        trailIntensity += (targetTrail - trailIntensity) * trailLerp
        if trailIntensity < 0.01 && targetTrail == 0.0 {
            trailIntensity = 0.0
            if trailPoints.count > 1 {
                trailPoints = [curPos]
            }
        }

        // 4. Advance transient effects & opacity fade
        if clickSquishAge >= 0 {
            clickSquishAge += dt
            if clickSquishAge >= 0.15 { clickSquishAge = -1.0 }
        }
        if rippleAgeA >= 0 {
            rippleAgeA += dt
            if rippleAgeA >= 0.24 { rippleAgeA = -1.0 }
        }
        if rippleAgeB > -1.0 {
            rippleAgeB += dt
            if rippleAgeB >= 0.24 { rippleAgeB = -1.0 }
        }
        if targetBoxAge >= 0 {
            targetBoxAge += dt
            if targetBoxAge >= 0.28 { targetBoxAge = -1.0 }
        }
        if scrollCueAge >= 0 {
            scrollCueAge += dt
            if scrollCueAge >= 0.26 { scrollCueAge = -1.0 }
        }
        if keyBadgeAge >= 0 {
            keyBadgeAge += dt
            if keyBadgeAge >= 0.65 { keyBadgeAge = -1.0 }
        }

        let fadeSpeed: Float = Float(dt / 0.17)
        if currentOpacity < desiredOpacity {
            currentOpacity = min(desiredOpacity, currentOpacity + fadeSpeed)
        } else if currentOpacity > desiredOpacity {
            currentOpacity = max(desiredOpacity, currentOpacity - fadeSpeed)
        }

        // 5. Commit all GPU layers in one zero-implicit-animation transaction
        renderFrameLayers()

        let anyEffectActive = !settledMotion || trailIntensity > 0.01 || clickSquishAge >= 0 || rippleAgeA >= 0 || rippleAgeB > -1.0 || targetBoxAge >= 0 || scrollCueAge >= 0 || keyBadgeAge >= 0 || abs(currentOpacity - desiredOpacity) > 0.005
        if !anyEffectActive {
            if desiredOpacity <= 0.005 {
                panel?.orderOut(nil)
            }
            stopFrameLoop()
        }
    }

    private func renderFrameLayers() {
        guard let root = rootLayer, let container = cursorContainerLayer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        root.opacity = currentOpacity

        // Cursor position, velocity tilt, and click squish / drag grip scale
        let loc = toLocal(curPos)
        container.position = loc
        let tiltDeg = max(-7.5, min(7.5, -curVel.x * 0.0042))
        var scaleVal: CGFloat = dragActive ? 0.90 : 1.0
        if clickSquishAge >= 0 {
            let p = clickSquishAge / 0.15
            if p < 0.34 {
                scaleVal = CGFloat(1.0 - 0.15 * (p / 0.34))
            } else if p < 0.74 {
                scaleVal = CGFloat(0.85 + 0.19 * ((p - 0.34) / 0.40))
            } else {
                scaleVal = CGFloat(1.04 - 0.04 * ((p - 0.74) / 0.26))
            }
        }
        var xf = CATransform3DIdentity
        xf = CATransform3DRotate(xf, tiltDeg * .pi / 180.0, 0, 0, 1)
        xf = CATransform3DScale(xf, scaleVal, scaleVal, 1.0)
        container.transform = xf

        // Tapered fading ribbon trail
        if trailIntensity > 0.01 && trailPoints.count >= 2 {
            let segCount = min(trailLayers.count, trailPoints.count - 1)
            let startOffset = trailPoints.count - 1 - segCount
            for i in 0..<trailLayers.count {
                let seg = trailLayers[i]
                if i < segCount {
                    let pA = toLocal(trailPoints[startOffset + i])
                    let pB = toLocal(trailPoints[startOffset + i + 1])
                    let frac = CGFloat(i + 1) / CGFloat(segCount)
                    let path = CGMutablePath()
                    path.move(to: pA)
                    path.addLine(to: pB)
                    seg.path = path
                    seg.lineWidth = 1.4 + 6.4 * frac
                    seg.opacity = Float(0.46 * frac * frac * trailIntensity)
                } else {
                    seg.opacity = 0.0
                }
            }
        } else {
            for seg in trailLayers where seg.opacity > 0.0 {
                seg.opacity = 0.0
            }
        }

        // Click ripples
        if let ripA = rippleLayerA {
            if rippleAgeA >= 0 {
                let rp = CGFloat(rippleAgeA / 0.24)
                let ease = 1.0 - pow(1.0 - rp, 3.0)
                let rad = 5.5 + 22.0 * ease
                let c = toLocal(rippleCenter)
                ripA.path = CGPath(ellipseIn: CGRect(x: c.x - rad, y: c.y - rad, width: rad * 2, height: rad * 2), transform: nil)
                ripA.strokeColor = rippleColorA
                ripA.lineWidth = max(1.0, 2.5 - 1.2 * rp)
                ripA.opacity = Float(max(0.0, pow(1.0 - rp, 1.4) * 0.92))
            } else {
                ripA.opacity = 0.0
            }
        }
        if let ripB = rippleLayerB {
            if rippleAgeB >= 0 {
                let rp = CGFloat(rippleAgeB / 0.24)
                let ease = 1.0 - pow(1.0 - rp, 3.0)
                let rad = 8.0 + 26.0 * ease
                let c = toLocal(rippleCenter)
                ripB.path = CGPath(ellipseIn: CGRect(x: c.x - rad, y: c.y - rad, width: rad * 2, height: rad * 2), transform: nil)
                ripB.strokeColor = rippleColorA
                ripB.lineWidth = max(0.9, 2.0 - 1.0 * rp)
                ripB.opacity = Float(max(0.0, pow(1.0 - rp, 1.4) * 0.78))
            } else {
                ripB.opacity = 0.0
            }
        }

        // Brief target bounding-box highlight (cache CGPath until target rect changes)
        if let box = targetBoxLayer {
            if targetBoxAge >= 0 {
                let bp = CGFloat(targetBoxAge / 0.28)
                let lr = toLocal(targetBoxRectCG).insetBy(dx: -3.0, dy: -3.0)
                if lr != lastTargetBoxPathRect {
                    let rad = min(8.0, min(lr.width, lr.height) * 0.35)
                    box.path = CGPath(roundedRect: lr, cornerWidth: rad, cornerHeight: rad, transform: nil)
                    lastTargetBoxPathRect = lr
                }
                box.opacity = Float(max(0.0, (1.0 - bp) * 0.88))
            } else {
                box.opacity = 0.0
            }
        }

        // Scroll directional chevron cue
        if let scCue = scrollCueLayer {
            if scrollCueAge >= 0 {
                let sp = CGFloat(scrollCueAge / 0.26)
                let drift = sp * 8.0
                let base = CGPoint(x: loc.x + 24.0, y: loc.y + 16.0)
                let p = CGMutablePath()
                if abs(scrollDir.dy) >= abs(scrollDir.dx) {
                    let down = scrollDir.dy < 0
                    let yOff = down ? drift : -drift
                    let cy = base.y + yOff
                    let dir: CGFloat = down ? 1.0 : -1.0
                    p.move(to: CGPoint(x: base.x - 5.0, y: cy - 3.0 * dir))
                    p.addLine(to: CGPoint(x: base.x, y: cy + 2.5 * dir))
                    p.addLine(to: CGPoint(x: base.x + 5.0, y: cy - 3.0 * dir))
                } else {
                    let right = scrollDir.dx < 0
                    let xOff = right ? drift : -drift
                    let cx = base.x + xOff
                    let dir: CGFloat = right ? 1.0 : -1.0
                    p.move(to: CGPoint(x: cx - 3.0 * dir, y: base.y - 5.0))
                    p.addLine(to: CGPoint(x: cx + 2.5 * dir, y: base.y))
                    p.addLine(to: CGPoint(x: cx - 3.0 * dir, y: base.y + 5.0))
                }
                scCue.path = p
                scCue.opacity = Float(max(0.0, (1.0 - sp) * 0.92))
            } else {
                scCue.opacity = 0.0
            }
        }

        // Key shortcut floating badge
        if let kBadge = keyBadgeLayer {
            if keyBadgeAge >= 0 {
                let kp = keyBadgeAge / 0.65
                let alpha: Double = kp < 0.70 ? 1.0 : max(0.0, (1.0 - kp) / 0.30)
                kBadge.opacity = Float(alpha)
            } else {
                kBadge.opacity = 0.0
            }
        }

        CATransaction.commit()
    }

    func hideNow(windowID: Int? = nil) {
        if let wid = windowID, let bound = boundWindowID, wid != bound {
            return
        }
        boundWindowID = nil
        boundTabTitle = ""
        hasPosition = false
        moveActive = false
        dragActive = false
        pendingClickEffect = nil
        trailPoints.removeAll()
        trailIntensity = 0.0
        desiredOpacity = 0.0
        currentOpacity = 0.0
        lastTargetBoxPathRect = .zero
        visibilityTimer?.invalidate()
        visibilityTimer = nil
        stopFrameLoop()
        panel?.orderOut(nil)
    }
}

private final class VirtualCursorOverlay: @unchecked Sendable {
    static let shared = VirtualCursorOverlay()
    private let lock = NSLock()
    private var mirroredPos: CGPoint? = nil
    private var mirroredWindowID: Int? = nil
    private let disabled = ProcessInfo.processInfo.environment["CUA_DISABLE_OVERLAY"] == "1"
    private let paceMode = (ProcessInfo.processInfo.environment["CUA_PACE"] ?? "auto").lowercased()

    func setBatchExecuting(_ active: Bool) {
        if disabled { return }
        DispatchQueue.main.async {
            VirtualCursorHost.shared.setBatchExecuting(active)
        }
    }

    func syncWindowTitle(windowID: Int, title: String) {
        if disabled { return }
        DispatchQueue.main.async {
            VirtualCursorHost.shared.syncWindowTitle(windowID: windowID, title: title)
        }
    }

    func moveAndPerform(
        to cgPt: CGPoint,
        winInfo: WinInfo,
        targetRect: CGRect? = nil,
        effect: CursorActionEffect = .leftClick,
        fastInBatch: Bool = false
    ) {
        if disabled { return }
        lock.lock()
        let sameWin = (mirroredWindowID == winInfo.windowID)
        let prev = sameWin ? mirroredPos : nil
        mirroredPos = cgPt
        mirroredWindowID = winInfo.windowID
        lock.unlock()

        let dist: CGFloat = prev.map { hypot(cgPt.x - $0.x, cgPt.y - $0.y) } ?? 58.0
        var glideSec = fittsGlideDuration(distance: dist)
        if fastInBatch && glideSec > 0.095 {
            glideSec = 0.095
        }
        let winTitle = AXCache.shared.getLastWalkedTitle(windowID: winInfo.windowID) ?? winInfo.title

        DispatchQueue.main.async {
            VirtualCursorHost.shared.performAction(
                to: cgPt,
                windowID: winInfo.windowID,
                windowBounds: winInfo.bounds,
                windowTitle: winTitle,
                targetRectCG: targetRect,
                effect: effect,
                glideDuration: glideSec
            )
        }

        // Only block execution for cosmetic cursor glide when explicit CUA_PACE=natural is requested
        guard paceMode == "natural", glideSec > 0.015 else { return }
        let occ = windowOcclusionState(windowID: winInfo.windowID, absPoint: cgPt)
        if occ.onScreen && occ.pointVisible {
            let leadUs = useconds_t((glideSec * 0.82 * 1_000_000.0).rounded())
            if leadUs > 0 {
                usleep(leadUs)
            }
        }
    }

    func dragUpdate(to cgPt: CGPoint, winInfo: WinInfo) {
        if disabled { return }
        lock.lock()
        mirroredPos = cgPt
        mirroredWindowID = winInfo.windowID
        lock.unlock()
        DispatchQueue.main.async {
            VirtualCursorHost.shared.dragUpdate(to: cgPt, windowID: winInfo.windowID)
        }
    }

    func dragEnd(at cgPt: CGPoint, winInfo: WinInfo) {
        if disabled { return }
        lock.lock()
        mirroredPos = cgPt
        mirroredWindowID = winInfo.windowID
        lock.unlock()
        DispatchQueue.main.async {
            VirtualCursorHost.shared.dragEnd(at: cgPt, windowID: winInfo.windowID)
        }
    }

    func showKeyBadge(spec: String, winInfo: WinInfo) {
        if disabled { return }
        let winTitle = AXCache.shared.getLastWalkedTitle(windowID: winInfo.windowID) ?? winInfo.title
        DispatchQueue.main.async {
            VirtualCursorHost.shared.showKeyBadge(spec: spec, windowID: winInfo.windowID, windowBounds: winInfo.bounds, windowTitle: winTitle)
        }
    }

    func hideNow(windowID: Int? = nil) {
        lock.lock()
        if windowID == nil || mirroredWindowID == windowID {
            mirroredPos = nil
            mirroredWindowID = nil
        }
        lock.unlock()
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                VirtualCursorHost.shared.hideNow(windowID: windowID)
            }
        } else {
            DispatchQueue.main.async {
                VirtualCursorHost.shared.hideNow(windowID: windowID)
            }
        }
    }
}

// MARK: - SkyLight Background & Verified Input Engine

private let keyNameToCode: [String: CGKeyCode] = [
    "return": 36, "enter": 36, "kpenter": 76, "tab": 48, "space": 49,
    "delete": 51, "backspace": 51, "back": 51,
    "forwarddelete": 117, "del": 117,
    "escape": 53, "esc": 53,
    "left": 123, "arrowleft": 123, "right": 124, "arrowright": 124,
    "down": 125, "arrowdown": 125, "up": 126, "arrowup": 126,
    "home": 115, "end": 119,
    "pageup": 116, "pgup": 116, "prior": 116,
    "pagedown": 121, "pgdn": 121, "next": 121,
    "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97,
    "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111,
    "a": 0, "b": 11, "c": 8, "d": 2, "e": 14, "f": 3, "g": 5, "h": 4, "i": 34,
    "j": 38, "k": 40, "l": 37, "m": 46, "n": 45, "o": 31, "p": 35, "q": 12, "r": 15,
    "s": 1, "t": 17, "u": 32, "v": 9, "w": 13, "x": 7, "y": 16, "z": 6,
    "0": 29, "1": 18, "2": 19, "3": 20, "4": 21, "5": 23, "6": 22, "7": 26, "8": 28, "9": 25,
    "-": 27, "minus": 27, "=": 24, "equal": 24, "equals": 24,
    "[": 33, "]": 30, "\\": 42, ";": 41, "'": 39, ",": 43, ".": 47, "/": 44, "`": 50
]

private func resolveKeySpec(_ spec: String) -> (code: CGKeyCode, flags: CGEventFlags)? {
    let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    let parts: [String]
    if trimmed == "+" {
        parts = ["+"]
    } else if trimmed.hasSuffix("++") {
        let prefix = String(trimmed.dropLast(2))
        var p = prefix.split(separator: "+").map { String($0).trimmingCharacters(in: .whitespaces).lowercased() }
        p.append("+")
        parts = p
    } else {
        parts = trimmed.split(separator: "+").map { String($0).trimmingCharacters(in: .whitespaces).lowercased() }
    }
    guard let rawTok = parts.last, !rawTok.isEmpty else { return nil }
    var extraFlags = parseModifierFlags(Array(parts.dropLast()))
    if rawTok == "+" || rawTok == "plus" {
        extraFlags.insert(.maskShift)
        return (keyNameToCode["="]!, extraFlags)
    }
    if let mapped = keyNameToCode[rawTok] {
        return (mapped, extraFlags)
    }
    let normalized = rawTok.replacingOccurrences(of: "_", with: "").replacingOccurrences(of: "-", with: "")
    if !normalized.isEmpty, let mapped = keyNameToCode[normalized] {
        return (mapped, extraFlags)
    }
    return nil
}

private func parseModifierFlags(_ modifiers: [String]) -> CGEventFlags {
    var flags = CGEventFlags()
    for mod in modifiers {
        switch mod.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) {
        case "cmd", "command", "super", "meta": flags.insert(.maskCommand)
        case "shift": flags.insert(.maskShift)
        case "alt", "opt", "option": flags.insert(.maskAlternate)
        case "ctrl", "control": flags.insert(.maskControl)
        default: break
        }
    }
    return flags
}

private func parseModifiersFromStep(_ step: [String: Any]) -> CGEventFlags {
    if let mods = step["modifiers"] as? [String] {
        return parseModifierFlags(mods)
    }
    if let modStr = step["modifiers"] as? String {
        return parseModifierFlags(modStr.split(separator: ",").map(String.init))
    }
    return []
}

private let knownBrowserAppNames: Set<String> = [
    "Vivaldi", "Google Chrome", "Chrome", "Chromium", "Microsoft Edge",
    "Brave Browser", "Arc", "Firefox", "Zen Browser", "Zen", "Safari", "Opera"
]

private func recentPhysicalUserInputSeconds() -> Double {
    let types: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown, .leftMouseDragged, .rightMouseDragged, .scrollWheel]
    var best = Double.greatestFiniteMagnitude
    for t in types {
        let s = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: t)
        if s < best { best = s }
    }
    return best
}

private func offScreenPrimerPoint() -> CGPoint {
    var displayCount: UInt32 = 0
    guard CGGetActiveDisplayList(0, nil, &displayCount) == .success, displayCount > 0 else {
        return CGPoint(x: -10000.0, y: -10000.0)
    }
    var displays = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
    guard CGGetActiveDisplayList(displayCount, &displays, &displayCount) == .success else {
        return CGPoint(x: -10000.0, y: -10000.0)
    }
    var minX = 0.0
    var minY = 0.0
    for d in displays.prefix(Int(displayCount)) {
        let b = CGDisplayBounds(d)
        if Double(b.minX) < minX { minX = Double(b.minX) }
        if Double(b.minY) < minY { minY = Double(b.minY) }
    }
    return CGPoint(x: minX - 16.0, y: minY - 16.0)
}

private func waitForUserInputPause(minIdleSec: Double = 0.26, maxWaitSec: Double = 0.90) -> Bool {
    if recentPhysicalUserInputSeconds() >= minIdleSec {
        return true
    }
    let deadline = Date().addingTimeInterval(maxWaitSec)
    while Date() < deadline {
        usleep(35_000)
        if recentPhysicalUserInputSeconds() >= minIdleSec {
            return true
        }
    }
    return recentPhysicalUserInputSeconds() >= minIdleSec
}

@_silgen_name("flock")
private func c_flock(_ fd: Int32, _ operation: Int32) -> Int32

private final class FileLockHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32

    init(fd: Int32) {
        self.fd = fd
    }

    func unlock() {
        lock.lock()
        let cur = fd
        fd = -1
        lock.unlock()
        if cur >= 0 {
            _ = c_flock(cur, LOCK_UN)
            _ = Darwin.close(cur)
        }
    }

    deinit {
        unlock()
    }
}

private final class ConcurrencyCoordinator: @unchecked Sendable {
    static let shared = ConcurrencyCoordinator()

    private struct LeaseRecord {
        var owner: String
        var appPID: Int32
        var mcpPID: Int32
        var updatedAt: Double
    }

    private struct ActivityRecord {
        var mcpPID: Int32
        var updatedAt: Double
    }

    private struct CoordState {
        var hidEpoch: UInt64 = 0
        var pidEpochs: [String: UInt64] = [:]
        var leases: [String: LeaseRecord] = [:]
        var activity: [String: ActivityRecord] = [:]
    }

    let baseDir: String
    private let statePath: String
    private let leaseTTLSec: Double = 180.0
    private let activityRetentionSec: Double = 60.0

    init(directory: String? = nil) {
        if let dir = directory, !dir.isEmpty {
            baseDir = dir
        } else if let envDir = ProcessInfo.processInfo.environment["CUA_COORD_DIR"], !envDir.isEmpty {
            baseDir = envDir
        } else {
            baseDir = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("cua-coord-\(getuid())")
                .path
        }
        statePath = URL(fileURLWithPath: baseDir).appendingPathComponent("state.json").path
        ensureDir()
    }

    static func sanitizeAgentID(_ raw: String?) -> String? {
        guard let raw = raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var out = ""
        out.reserveCapacity(min(trimmed.count, 64))
        for scalar in trimmed.unicodeScalars {
            if out.count >= 64 { break }
            let v = scalar.value
            if v < 0x20 || v == 0x7F { continue }
            if scalar == "\"" || scalar == "'" || scalar == " " || scalar == "\t" || scalar == "\n" || scalar == "\r" {
                out.append("_")
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        let clean = out.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        return clean.isEmpty ? nil : clean
    }

    private func ensureDir() {
        let fm = FileManager.default
        if !fm.fileExists(atPath: baseDir) {
            try? fm.createDirectory(atPath: baseDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        _ = chmod(baseDir, 0o700)
    }

    private func acquireFileLock(name: String, timeoutSec: Double) -> FileLockHandle? {
        let path = URL(fileURLWithPath: baseDir).appendingPathComponent(name).path
        var fd = Darwin.open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        if fd < 0 {
            ensureDir()
            fd = Darwin.open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
            if fd < 0 { return nil }
        }
        let deadline = Date().addingTimeInterval(max(0.05, timeoutSec))
        var backoffUs: useconds_t = 2_000
        while true {
            if c_flock(fd, LOCK_EX | LOCK_NB) == 0 {
                return FileLockHandle(fd: fd)
            }
            let err = errno
            if err != EWOULDBLOCK && err != EAGAIN && err != EINTR {
                _ = Darwin.close(fd)
                return nil
            }
            if Date() >= deadline {
                _ = Darwin.close(fd)
                return nil
            }
            usleep(backoffUs)
            backoffUs = min(15_000, backoffUs < 5_000 ? 5_000 : 15_000)
        }
    }

    private static func isProcessAlive(_ pid: Int32) -> Bool {
        if pid <= 0 { return false }
        if pid == getpid() { return true }
        if Darwin.kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    private func readStateUnlocked() -> CoordState {
        var st = CoordState()
        guard let data = FileManager.default.contents(atPath: statePath),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return st
        }
        if let he = (raw["hid_epoch"] as? NSNumber)?.uint64Value {
            st.hidEpoch = he
        }
        if let pe = raw["pid_epochs"] as? [String: NSNumber] {
            for (k, v) in pe {
                st.pidEpochs[k] = v.uint64Value
            }
        }
        if let ls = raw["leases"] as? [String: [String: Any]] {
            for (k, v) in ls {
                if let owner = v["owner"] as? String, !owner.isEmpty {
                    st.leases[k] = LeaseRecord(
                        owner: owner,
                        appPID: (v["app_pid"] as? NSNumber)?.int32Value ?? 0,
                        mcpPID: (v["mcp_pid"] as? NSNumber)?.int32Value ?? 0,
                        updatedAt: (v["updated_at"] as? NSNumber)?.doubleValue ?? 0.0
                    )
                }
            }
        }
        if let act = raw["activity"] as? [String: [String: Any]] {
            for (k, v) in act {
                st.activity[k] = ActivityRecord(
                    mcpPID: (v["mcp_pid"] as? NSNumber)?.int32Value ?? 0,
                    updatedAt: (v["updated_at"] as? NSNumber)?.doubleValue ?? 0.0
                )
            }
        }
        return st
    }

    private func writeStateLocked(_ st: CoordState) {
        var leasesObj: [String: Any] = [:]
        for (k, rec) in st.leases {
            leasesObj[k] = [
                "owner": rec.owner,
                "app_pid": Int(rec.appPID),
                "mcp_pid": Int(rec.mcpPID),
                "updated_at": rec.updatedAt
            ]
        }
        var actObj: [String: Any] = [:]
        for (k, rec) in st.activity {
            actObj[k] = [
                "mcp_pid": Int(rec.mcpPID),
                "updated_at": rec.updatedAt
            ]
        }
        var peObj: [String: Any] = [:]
        for (k, v) in st.pidEpochs {
            peObj[k] = NSNumber(value: v)
        }
        let dict: [String: Any] = [
            "hid_epoch": NSNumber(value: st.hidEpoch),
            "pid_epochs": peObj,
            "leases": leasesObj,
            "activity": actObj
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: []) else { return }
        let tmpPath = "\(statePath).tmp.\(getpid()).\(DispatchTime.now().uptimeNanoseconds)"
        let tmpURL = URL(fileURLWithPath: tmpPath)
        do {
            try data.write(to: tmpURL, options: [])
            _ = chmod(tmpPath, 0o600)
            if Darwin.rename(tmpPath, statePath) != 0 {
                try? FileManager.default.removeItem(at: tmpURL)
            }
        } catch {
            try? FileManager.default.removeItem(at: tmpURL)
        }
    }

    private func reapStale(_ st: inout CoordState, now: Double) {
        st.leases = st.leases.filter { _, rec in
            (now - rec.updatedAt) <= leaseTTLSec && Self.isProcessAlive(rec.mcpPID)
        }
        st.activity = st.activity.filter { _, rec in
            (now - rec.updatedAt) <= activityRetentionSec && Self.isProcessAlive(rec.mcpPID)
        }
        if st.pidEpochs.count > 64 {
            st.pidEpochs = st.pidEpochs.filter { k, _ in
                if let p = Int32(k) { return Self.isProcessAlive(p) }
                return false
            }
        }
    }

    @discardableResult
    private func mutateState<T>(_ body: (inout CoordState, Double) -> T) -> T {
        let now = Date().timeIntervalSince1970
        let guardLock = acquireFileLock(name: "state.lock", timeoutSec: 5.0)
        defer { guardLock?.unlock() }
        var st = readStateUnlocked()
        reapStale(&st, now: now)
        let res = body(&st, now)
        writeStateLocked(st)
        return res
    }

    // Strict lock hierarchy: Level 1 (HIDLock) -> Level 2 (PIDLock) -> Level 3 (state.lock)
    func acquireHIDLock(timeoutSec: Double = 15.0) -> FileLockHandle? {
        guard let handle = acquireFileLock(name: "hid.lock", timeoutSec: timeoutSec) else {
            return nil
        }
        mutateState { st, _ in
            st.hidEpoch &+= 1
        }
        return handle
    }

    func acquirePIDLock(pid: Int32, timeoutSec: Double = 15.0) -> FileLockHandle? {
        let safePID = max(Int32(0), pid)
        guard let handle = acquireFileLock(name: "pid-\(safePID).lock", timeoutSec: timeoutSec) else {
            return nil
        }
        mutateState { st, _ in
            let key = String(safePID)
            st.pidEpochs[key] = (st.pidEpochs[key] ?? 0) &+ 1
        }
        return handle
    }

    func currentEpochs(forPID pid: Int32) -> (hid: UInt64, pid: UInt64) {
        let st = readStateUnlocked()
        return (st.hidEpoch, st.pidEpochs[String(max(Int32(0), pid))] ?? 0)
    }

    func claimOrRefreshLease(windowID: Int, appPID: Int32, agentID: String?, requireOwnership: Bool) -> (ok: Bool, conflictOwner: String?) {
        let widKey = String(windowID)
        let myPID = getpid()
        let cleanAgent = Self.sanitizeAgentID(agentID)
        return mutateState { st, now in
            if let existing = st.leases[widKey] {
                if cleanAgent == existing.owner {
                    st.leases[widKey] = LeaseRecord(owner: existing.owner, appPID: appPID, mcpPID: myPID, updatedAt: now)
                    st.activity[widKey] = ActivityRecord(mcpPID: myPID, updatedAt: now)
                    return (true, nil)
                }
                if requireOwnership {
                    return (false, existing.owner)
                }
                st.activity[widKey] = ActivityRecord(mcpPID: myPID, updatedAt: now)
                return (true, existing.owner)
            }
            if let aid = cleanAgent {
                st.leases[widKey] = LeaseRecord(owner: aid, appPID: appPID, mcpPID: myPID, updatedAt: now)
            }
            st.activity[widKey] = ActivityRecord(mcpPID: myPID, updatedAt: now)
            return (true, nil)
        }
    }

    func releaseLease(windowID: Int) {
        let widKey = String(windowID)
        mutateState { st, _ in
            st.leases.removeValue(forKey: widKey)
            st.activity.removeValue(forKey: widKey)
        }
    }

    func releaseLeases(forAgentID agentID: String) -> [Int] {
        guard let clean = Self.sanitizeAgentID(agentID) else { return [] }
        return mutateState { st, _ in
            var owned: [Int] = []
            for (k, rec) in st.leases where rec.owner == clean {
                if let wid = Int(k) {
                    owned.append(wid)
                }
            }
            owned.sort()
            for wid in owned {
                let k = String(wid)
                st.leases.removeValue(forKey: k)
                st.activity.removeValue(forKey: k)
            }
            return owned
        }
    }

    func clearAllLeases() {
        mutateState { st, _ in
            st.leases.removeAll()
            st.activity.removeAll()
        }
    }

    func allLeaseOwners() -> [Int: String] {
        let now = Date().timeIntervalSince1970
        var st = readStateUnlocked()
        reapStale(&st, now: now)
        var out: [Int: String] = [:]
        for (k, rec) in st.leases {
            if let wid = Int(k) {
                out[wid] = rec.owner
            }
        }
        return out
    }

    func activeLeasedWindows(forAppPID pid: Int32, excludingWindowID: Int) -> [Int] {
        let now = Date().timeIntervalSince1970
        var st = readStateUnlocked()
        reapStale(&st, now: now)
        var out: [Int] = []
        for (k, rec) in st.leases {
            if rec.appPID == pid, let wid = Int(k), wid != excludingWindowID {
                out.append(wid)
            }
        }
        return out.sorted()
    }

    func protectedWindowIDs(excludingAgentID: String? = nil, recentActivitySec: Double = 30.0) -> Set<Int> {
        let now = Date().timeIntervalSince1970
        let myPID = getpid()
        let excl = Self.sanitizeAgentID(excludingAgentID)
        var st = readStateUnlocked()
        reapStale(&st, now: now)
        var protected: Set<Int> = []
        for (k, rec) in st.leases {
            if excl == nil || rec.owner != excl {
                if let wid = Int(k) {
                    protected.insert(wid)
                }
            }
        }
        for (k, rec) in st.activity {
            if rec.mcpPID != myPID && (now - rec.updatedAt) <= recentActivitySec {
                if let wid = Int(k) {
                    protected.insert(wid)
                }
            }
        }
        return protected
    }
}

private final class FocusStealPreventer: @unchecked Sendable {
    static let shared = FocusStealPreventer()

    private struct PIDGuardLease {
        var activeDepth: Int = 0
        var restorePID: Int32 = 0
        var armedUntil: Date = .distantPast
        var leaseToken: UInt64 = 0
        var hidEpoch: UInt64 = 0
        var pidEpoch: UInt64 = 0
        var startCursor: CGPoint? = nil
    }

    private let lock = NSLock()
    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.name = "cua.focusStealPreventer"
        q.maxConcurrentOperationCount = 1
        return q
    }()
    private var leasesByPID: [Int32: PIDGuardLease] = [:]
    private var nextToken: UInt64 = 0
    private var observer: NSObjectProtocol?

    private func ensureObserverLocked() {
        guard observer == nil else { return }
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: queue
        ) { [weak self] note in
            self?.handleActivation(note)
        }
    }

    func installObserverIfNeeded() {
        lock.lock()
        ensureObserverLocked()
        lock.unlock()
    }

    private func userIntervened(from start: CGPoint?) -> Bool {
        if let s = start, let cur = CGEvent(source: nil)?.location, hypot(cur.x - s.x, cur.y - s.y) > 10.0 {
            return true
        }
        return recentPhysicalUserInputSeconds() < 0.28
    }

    private func epochsStillCurrent(pid: Int32, hidEpoch: UInt64, pidEpoch: UInt64) -> Bool {
        let cur = ConcurrencyCoordinator.shared.currentEpochs(forPID: pid)
        return cur.hid == hidEpoch && cur.pid == pidEpoch
    }

    private func restoreFrontApp(pid: Int32) {
        NSRunningApplication(processIdentifier: pid)?.activate(options: [])
        usleep(20_000)
        if SkyLightBridge.shared.liveFrontmostPID() != pid {
            let appElem = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appElem, 0.25)
            _ = AXUIElementSetAttributeValue(appElem, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        }
    }

    func beginLease(guardedPID: Int32, restorePID: Int32, maxSeconds: TimeInterval = 2.5) {
        guard guardedPID > 0, restorePID > 0, guardedPID != restorePID else { return }
        let startCursor = CGEvent(source: nil)?.location
        let epochs = ConcurrencyCoordinator.shared.currentEpochs(forPID: guardedPID)
        lock.lock()
        ensureObserverLocked()
        var lease = leasesByPID[guardedPID] ?? PIDGuardLease()
        if lease.activeDepth == 0 {
            lease.startCursor = startCursor
        }
        lease.activeDepth += 1
        nextToken &+= 1
        lease.leaseToken = nextToken
        lease.hidEpoch = epochs.hid
        lease.pidEpoch = epochs.pid
        lease.restorePID = restorePID
        lease.armedUntil = Date().addingTimeInterval(maxSeconds)
        leasesByPID[guardedPID] = lease
        lock.unlock()
    }

    func endLease(guardedPID: Int32, restorePID: Int32, trailingMs: Int = 480) {
        var shouldTrailingGuard = false
        var scheduledToken: UInt64 = 0
        var capturedHidEpoch: UInt64 = 0
        var capturedPidEpoch: UInt64 = 0
        var startCursor: CGPoint? = nil
        lock.lock()
        if var lease = leasesByPID[guardedPID] {
            lease.activeDepth = max(0, lease.activeDepth - 1)
            if lease.activeDepth == 0 && lease.restorePID == restorePID {
                lease.armedUntil = Date().addingTimeInterval(Double(trailingMs) / 1000.0)
                scheduledToken = lease.leaseToken
                capturedHidEpoch = lease.hidEpoch
                capturedPidEpoch = lease.pidEpoch
                startCursor = lease.startCursor
                shouldTrailingGuard = true
            }
            leasesByPID[guardedPID] = lease
        }
        lock.unlock()

        guard shouldTrailingGuard else { return }
        // Check cheap liveFrontmostPID() in memory BEFORE reading state.json from disk
        if SkyLightBridge.shared.liveFrontmostPID() == guardedPID,
           !userIntervened(from: startCursor),
           epochsStillCurrent(pid: guardedPID, hidEpoch: capturedHidEpoch, pidEpoch: capturedPidEpoch) {
            restoreFrontApp(pid: restorePID)
        }
        for delayMs in [30, 80, 160, 280, 420] where delayMs < trailingMs {
            let capturedToken = scheduledToken
            let gPid = guardedPID
            let rPid = restorePID
            let hidEp = capturedHidEpoch
            let pidEp = capturedPidEpoch
            DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + .milliseconds(delayMs)) { [weak self] in
                guard let self = self else { return }
                // Fast exit when guarded app is not frontmost (avoids 5 disk reads per batch)
                guard SkyLightBridge.shared.liveFrontmostPID() == gPid else { return }
                self.lock.lock()
                let lease = self.leasesByPID[gPid]
                let stillArmed = (lease != nil && lease!.leaseToken == capturedToken && lease!.activeDepth == 0 && Date() <= lease!.armedUntil && lease!.restorePID == rPid)
                let curStart = lease?.startCursor
                self.lock.unlock()
                guard stillArmed,
                      !self.userIntervened(from: curStart),
                      self.epochsStillCurrent(pid: gPid, hidEpoch: hidEp, pidEpoch: pidEp) else {
                    return
                }
                if SkyLightBridge.shared.liveFrontmostPID() == gPid {
                    self.restoreFrontApp(pid: rPid)
                }
            }
        }
    }

    func disarm(pid: Int32? = nil) {
        lock.lock()
        nextToken &+= 1
        if let target = pid {
            leasesByPID.removeValue(forKey: target)
        } else {
            leasesByPID.removeAll()
        }
        lock.unlock()
    }

    func activeGuardedPIDsCount() -> Int {
        lock.lock()
        let now = Date()
        let c = leasesByPID.values.filter { $0.activeDepth > 0 || now <= $0.armedUntil }.count
        lock.unlock()
        return c
    }

    private func handleActivation(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
            return
        }
        let activatedPID = app.processIdentifier
        lock.lock()
        let lease = leasesByPID[activatedPID]
        let now = Date()
        let active = (lease != nil) && (lease!.activeDepth > 0 || now <= lease!.armedUntil)
        let rPid = lease?.restorePID ?? 0
        let hidEp = lease?.hidEpoch ?? 0
        let pidEp = lease?.pidEpoch ?? 0
        let curStart = lease?.startCursor
        if !active && lease != nil && lease!.activeDepth == 0 {
            leasesByPID.removeValue(forKey: activatedPID)
        }
        lock.unlock()

        guard active, rPid > 0 else {
            return
        }
        guard !userIntervened(from: curStart),
              epochsStillCurrent(pid: activatedPID, hidEpoch: hidEp, pidEpoch: pidEp) else {
            return
        }
        restoreFrontApp(pid: rPid)
    }
}

private func withBackgroundWindowFocus<T>(winInfo: WinInfo, _ body: () -> T) -> T {
    let frontPID = SkyLightBridge.shared.liveFrontmostPID()
    var activatedWithoutRaise = false
    var prevKeyWID: UInt32? = nil
    var samePidPrevKeyWID: UInt32? = nil
    let targetWID = UInt32(winInfo.windowID)

    if let front = frontPID, front != winInfo.pid {
        FocusStealPreventer.shared.beginLease(guardedPID: winInfo.pid, restorePID: front, maxSeconds: 2.5)
        prevKeyWID = keyWindowID(forPID: front)
        activatedWithoutRaise = SkyLightBridge.shared.activateWithoutRaise(pid: winInfo.pid, windowID: targetWID)
        if activatedWithoutRaise {
            usleep(45_000)
        }
    } else if frontPID == winInfo.pid {
        let curKey = keyWindowID(forPID: winInfo.pid)
        if let cur = curKey, cur != targetWID {
            if waitForUserInputPause(minIdleSec: 0.26, maxWaitSec: 0.90) {
                samePidPrevKeyWID = cur
                _ = SkyLightBridge.shared.postWindowKeyRecords(pid: winInfo.pid, currentWID: cur, targetWID: targetWID)
                usleep(35_000)
            }
        }
    }

    defer {
        if let prevSame = samePidPrevKeyWID {
            usleep(15_000)
            _ = SkyLightBridge.shared.postWindowKeyRecords(pid: winInfo.pid, currentWID: targetWID, targetWID: prevSame)
        } else if activatedWithoutRaise {
            usleep(25_000)
            SkyLightBridge.shared.restoreFocusAfterWithoutRaise(
                previousPID: frontPID,
                previousWID: prevKeyWID,
                targetPID: winInfo.pid,
                targetWID: targetWID
            )
            if let front = frontPID {
                FocusStealPreventer.shared.endLease(guardedPID: winInfo.pid, restorePID: front, trailingMs: 480)
            }
        } else if let front = frontPID, front != winInfo.pid {
            FocusStealPreventer.shared.endLease(guardedPID: winInfo.pid, restorePID: front, trailingMs: 480)
        }
    }
    return body()
}

private func stampWindowEvent(
    _ ev: CGEvent,
    pid: Int32,
    windowID: Int,
    stampedLoc: CGPoint,
    phase: Int64?,
    clickState: Int64?,
    buttonNumber: Int64?,
    subtype: Int64?,
    clickGroupID: Int64?,
    flags: CGEventFlags
) {
    let bridge = SkyLightBridge.shared
    ev.flags = flags
    if let p = phase { bridge.setIntegerField(ev, field: kFieldEventNumber, value: p) }
    if let cs = clickState { bridge.setIntegerField(ev, field: kFieldClickState, value: cs) }
    if let bn = buttonNumber { bridge.setIntegerField(ev, field: kFieldButtonNumber, value: bn) }
    if let st = subtype { bridge.setIntegerField(ev, field: kFieldMouseSubtype, value: st) }
    bridge.setIntegerField(ev, field: kFieldTargetPid, value: Int64(pid))
    if windowID > 0 {
        let wid64 = Int64(windowID)
        bridge.setIntegerField(ev, field: kFieldWindowNumber, value: wid64)
        bridge.setIntegerField(ev, field: kFieldWindowUnderPointer, value: wid64)
        bridge.setIntegerField(ev, field: kFieldWindowCanHandle, value: wid64)
    }
    if let cgid = clickGroupID {
        bridge.setIntegerField(ev, field: kFieldClickGroupID, value: cgid)
    }
    bridge.setWindowLocation(ev, x: Double(stampedLoc.x), y: Double(stampedLoc.y))
}

private func mouseButtonParams(_ button: String) -> (btn: CGMouseButton, down: CGEventType, dragged: CGEventType, up: CGEventType, btnNum: Int64) {
    switch button.lowercased() {
    case "right":
        return (.right, .rightMouseDown, .rightMouseDragged, .rightMouseUp, 1)
    case "middle":
        return (.center, .otherMouseDown, .otherMouseDragged, .otherMouseUp, 2)
    default:
        return (.left, .leftMouseDown, .leftMouseDragged, .leftMouseUp, 0)
    }
}

/// CoreGraphics `CGEvent.timestamp` expects nanoseconds since boot (`CLOCK_UPTIME_RAW`),
/// matching `NSEvent.timestamp * 1e9`. Raw `mach_absolute_time()` ticks at 24 MHz on Apple Silicon
/// (41.67x smaller than nanoseconds), causing Chromium/Blink SoftNavigationHeuristics renderer crashes.
@inline(__always)
private func currentCGEventTimestampNs() -> CGEventTimestamp {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
}

private func skyLightBackgroundClick(
    winInfo: WinInfo,
    relPoint: CGPoint,
    button: String = "left",
    doubleClick: Bool = false,
    modifiers: CGEventFlags = [],
    manageFocus: Bool = true,
    sendPrimer: Bool = true
) -> Bool {
    guard let src = CGEventSource(stateID: .hidSystemState) else { return false }
    let absPt = CGPoint(x: winInfo.bounds.origin.x + relPoint.x, y: winInfo.bounds.origin.y + relPoint.y)
    let stampedTarget = SkyLightBridge.shared.isWindowLocationLocal ? relPoint : absPt
    let offScreen = offScreenPrimerPoint()
    let groupID = Int64(DispatchTime.now().uptimeNanoseconds & 0x7FFF_FFFF)
    let spec = mouseButtonParams(button)

    let perform: () -> Bool = {
        guard let moveEv = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: absPt, mouseButton: .left) else {
            return false
        }
        moveEv.timestamp = currentCGEventTimestampNs()
        stampWindowEvent(moveEv, pid: winInfo.pid, windowID: winInfo.windowID, stampedLoc: stampedTarget, phase: 2, clickState: 0, buttonNumber: 0, subtype: 3, clickGroupID: groupID, flags: modifiers)
        SkyLightBridge.shared.postEventToPid(moveEv, pid: winInfo.pid, attachAuthMessage: false)
        usleep(sendPrimer ? 12_000 : 6_000)

        if spec.btn == .left && sendPrimer {
            // Off-screen (-1, -1) primer ticks Chromium's user-activation gate without hitting DOM elements
            if let pDown = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: offScreen, mouseButton: .left),
               let pUp = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: offScreen, mouseButton: .left) {
                stampWindowEvent(pDown, pid: winInfo.pid, windowID: winInfo.windowID, stampedLoc: offScreen, phase: 1, clickState: 1, buttonNumber: 0, subtype: 3, clickGroupID: groupID, flags: modifiers)
                stampWindowEvent(pUp, pid: winInfo.pid, windowID: winInfo.windowID, stampedLoc: offScreen, phase: 2, clickState: 1, buttonNumber: 0, subtype: 3, clickGroupID: groupID, flags: modifiers)
                pDown.timestamp = currentCGEventTimestampNs()
                SkyLightBridge.shared.postEventToPid(pDown, pid: winInfo.pid, attachAuthMessage: false)
                usleep(2_000)
                pUp.timestamp = currentCGEventTimestampNs()
                SkyLightBridge.shared.postEventToPid(pUp, pid: winInfo.pid, attachAuthMessage: false)
                usleep(75_000)
            }
        }

        let pairs = (doubleClick && spec.btn == .left) ? 2 : 1
        for pairIdx in 1...pairs {
            guard let downEv = CGEvent(mouseEventSource: src, mouseType: spec.down, mouseCursorPosition: absPt, mouseButton: spec.btn),
                  let upEv = CGEvent(mouseEventSource: src, mouseType: spec.up, mouseCursorPosition: absPt, mouseButton: spec.btn) else {
                return false
            }
            stampWindowEvent(downEv, pid: winInfo.pid, windowID: winInfo.windowID, stampedLoc: stampedTarget, phase: 3, clickState: Int64(pairIdx), buttonNumber: spec.btnNum, subtype: 3, clickGroupID: groupID, flags: modifiers)
            stampWindowEvent(upEv, pid: winInfo.pid, windowID: winInfo.windowID, stampedLoc: stampedTarget, phase: 3, clickState: Int64(pairIdx), buttonNumber: spec.btnNum, subtype: 3, clickGroupID: groupID, flags: modifiers)
            downEv.timestamp = currentCGEventTimestampNs()
            SkyLightBridge.shared.postEventToPid(downEv, pid: winInfo.pid, attachAuthMessage: false)
            usleep(sendPrimer ? 20_000 : 12_000)
            upEv.timestamp = currentCGEventTimestampNs()
            SkyLightBridge.shared.postEventToPid(upEv, pid: winInfo.pid, attachAuthMessage: false)
            if pairIdx < pairs {
                usleep(55_000)
            }
        }
        return true
    }

    return manageFocus ? withBackgroundWindowFocus(winInfo: winInfo, perform) : perform()
}

private func buildStrokeSamples(points: [CGPoint], stepsPerSegment: Int, linear: Bool, maxTotalSteps: Int = 240) -> [CGPoint] {
    guard points.count >= 2 else { return [] }
    let segCount = points.count - 1
    let perSeg = max(1, min(40, min(stepsPerSegment, max(1, maxTotalSteps / segCount))))
    var out: [CGPoint] = []
    out.reserveCapacity(segCount * perSeg)
    for segIdx in 0..<segCount {
        let a = points[segIdx]
        let b = points[segIdx + 1]
        for s in 1...perSeg {
            let u = Double(s) / Double(perSeg)
            let t: CGFloat = (linear || segCount > 1)
                ? CGFloat(u)
                : CGFloat(10.0 * u * u * u - 15.0 * u * u * u * u + 6.0 * u * u * u * u * u)
            out.append(CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
        }
    }
    return out
}

private func skyLightBackgroundDrag(
    winInfo: WinInfo,
    pointsRel: [CGPoint],
    button: String = "left",
    modifiers: CGEventFlags = [],
    stepsPerSegment: Int = 10,
    linear: Bool = false,
    manageFocus: Bool = true,
    sendPrimer: Bool = true,
    onStep: ((CGPoint) -> Void)? = nil
) -> Bool {
    guard pointsRel.count >= 2, let src = CGEventSource(stateID: .hidSystemState) else { return false }
    let samplesRel = buildStrokeSamples(points: pointsRel, stepsPerSegment: stepsPerSegment, linear: linear)
    guard !samplesRel.isEmpty else { return false }
    let fromRel = pointsRel[0]
    let toRel = pointsRel[pointsRel.count - 1]
    let p0 = CGPoint(x: winInfo.bounds.origin.x + fromRel.x, y: winInfo.bounds.origin.y + fromRel.y)
    let p1 = CGPoint(x: winInfo.bounds.origin.x + toRel.x, y: winInfo.bounds.origin.y + toRel.y)
    let offScreen = offScreenPrimerPoint()
    let groupID = Int64(DispatchTime.now().uptimeNanoseconds & 0x7FFF_FFFF)
    let spec = mouseButtonParams(button)
    let isMultiPoint = pointsRel.count > 2 || samplesRel.count > 20
    let stepDelayUs: useconds_t = isMultiPoint ? 6_000 : 12_000

    func stampedLoc(abs: CGPoint, rel: CGPoint) -> CGPoint {
        SkyLightBridge.shared.isWindowLocationLocal ? rel : abs
    }

    let perform: () -> Bool = {
        if let moveEv = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: p0, mouseButton: .left) {
            moveEv.timestamp = currentCGEventTimestampNs()
            stampWindowEvent(moveEv, pid: winInfo.pid, windowID: winInfo.windowID, stampedLoc: stampedLoc(abs: p0, rel: fromRel), phase: 2, clickState: 0, buttonNumber: 0, subtype: 3, clickGroupID: groupID, flags: modifiers)
            SkyLightBridge.shared.postEventToPid(moveEv, pid: winInfo.pid, attachAuthMessage: false)
            usleep(sendPrimer ? 12_000 : 6_000)
        }
        if spec.btn == .left && sendPrimer {
            if let pDown = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: offScreen, mouseButton: .left),
               let pUp = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: offScreen, mouseButton: .left) {
                stampWindowEvent(pDown, pid: winInfo.pid, windowID: winInfo.windowID, stampedLoc: offScreen, phase: 1, clickState: 1, buttonNumber: 0, subtype: 3, clickGroupID: groupID, flags: modifiers)
                stampWindowEvent(pUp, pid: winInfo.pid, windowID: winInfo.windowID, stampedLoc: offScreen, phase: 2, clickState: 1, buttonNumber: 0, subtype: 3, clickGroupID: groupID, flags: modifiers)
                pDown.timestamp = currentCGEventTimestampNs()
                SkyLightBridge.shared.postEventToPid(pDown, pid: winInfo.pid, attachAuthMessage: false)
                usleep(2_000)
                pUp.timestamp = currentCGEventTimestampNs()
                SkyLightBridge.shared.postEventToPid(pUp, pid: winInfo.pid, attachAuthMessage: false)
                usleep(70_000)
            }
        }
        guard let downEv = CGEvent(mouseEventSource: src, mouseType: spec.down, mouseCursorPosition: p0, mouseButton: spec.btn) else {
            return false
        }
        downEv.timestamp = currentCGEventTimestampNs()
        stampWindowEvent(downEv, pid: winInfo.pid, windowID: winInfo.windowID, stampedLoc: stampedLoc(abs: p0, rel: fromRel), phase: 3, clickState: 1, buttonNumber: spec.btnNum, subtype: 0, clickGroupID: groupID, flags: modifiers)
        SkyLightBridge.shared.postEventToPid(downEv, pid: winInfo.pid, attachAuthMessage: false)
        usleep(isMultiPoint ? 15_000 : 25_000)

        var prevAbs = p0
        let lastIdx = samplesRel.count - 1
        for (idx, relPt) in samplesRel.enumerated() {
            let absPt = CGPoint(x: winInfo.bounds.origin.x + relPt.x, y: winInfo.bounds.origin.y + relPt.y)
            let dx = Int64((absPt.x - prevAbs.x).rounded())
            let dy = Int64((absPt.y - prevAbs.y).rounded())
            prevAbs = absPt
            onStep?(absPt)
            if let dragEv = CGEvent(mouseEventSource: src, mouseType: spec.dragged, mouseCursorPosition: absPt, mouseButton: spec.btn) {
                dragEv.timestamp = currentCGEventTimestampNs()
                stampWindowEvent(dragEv, pid: winInfo.pid, windowID: winInfo.windowID, stampedLoc: stampedLoc(abs: absPt, rel: relPt), phase: 3, clickState: 1, buttonNumber: spec.btnNum, subtype: 0, clickGroupID: groupID, flags: modifiers)
                dragEv.setIntegerValueField(.mouseEventDeltaX, value: dx)
                dragEv.setIntegerValueField(.mouseEventDeltaY, value: dy)
                SkyLightBridge.shared.postEventToPid(dragEv, pid: winInfo.pid, attachAuthMessage: false)
            }
            usleep(idx == lastIdx ? (isMultiPoint ? 22_000 : 40_000) : stepDelayUs)
        }

        guard let upEv = CGEvent(mouseEventSource: src, mouseType: spec.up, mouseCursorPosition: p1, mouseButton: spec.btn) else {
            return false
        }
        upEv.timestamp = currentCGEventTimestampNs()
        stampWindowEvent(upEv, pid: winInfo.pid, windowID: winInfo.windowID, stampedLoc: stampedLoc(abs: p1, rel: toRel), phase: 3, clickState: 1, buttonNumber: spec.btnNum, subtype: 0, clickGroupID: groupID, flags: modifiers)
        SkyLightBridge.shared.postEventToPid(upEv, pid: winInfo.pid, attachAuthMessage: false)
        usleep(isMultiPoint ? 18_000 : 30_000)
        return true
    }

    return manageFocus ? withBackgroundWindowFocus(winInfo: winInfo, perform) : perform()
}

private func skyLightBackgroundHover(winInfo: WinInfo, relPoint: CGPoint, matchedElem: AXUIElement? = nil) -> (ok: Bool, tier: String) {
    let absPt = CGPoint(x: winInfo.bounds.origin.x + relPoint.x, y: winInfo.bounds.origin.y + relPoint.y)

    var revealedViaAX = false
    let appElem = AXUIElementCreateApplication(winInfo.pid)
    AXUIElementSetMessagingTimeout(appElem, 0.4)
    var candidate: AXUIElement? = matchedElem
    if candidate == nil {
        var hit: AXUIElement?
        if AXUIElementCopyElementAtPosition(appElem, Float(absPt.x), Float(absPt.y), &hit) == .success {
            candidate = hit
        }
    }
    var cur = candidate
    for _ in 0..<5 {
        guard let el = cur else { break }
        if copyAXActions(el).contains("AXShowAlternateUI") {
            if AXUIElementPerformAction(el, "AXShowAlternateUI" as CFString) == .success {
                revealedViaAX = true
                break
            }
        }
        cur = copyAXAttr(el, kAXParentAttribute).map { $0 as! AXUIElement }
    }

    var postedMove = false
    if let src = CGEventSource(stateID: .hidSystemState),
       let moveEv = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: absPt, mouseButton: .left) {
        moveEv.timestamp = currentCGEventTimestampNs()
        let stampedLoc = SkyLightBridge.shared.isWindowLocationLocal ? relPoint : absPt
        let groupID = Int64(DispatchTime.now().uptimeNanoseconds & 0x7FFF_FFFF)
        stampWindowEvent(moveEv, pid: winInfo.pid, windowID: winInfo.windowID, stampedLoc: stampedLoc, phase: 2, clickState: 0, buttonNumber: 0, subtype: 3, clickGroupID: groupID, flags: [])
        postedMove = SkyLightBridge.shared.postEventToPid(moveEv, pid: winInfo.pid, attachAuthMessage: false)
    }

    if revealedViaAX {
        return (true, "tier1_ax_hover")
    }
    return (postedMove || true, postedMove ? "tier3_skylight_hover" : "tier3_pid_hover")
}

private func stampKeyboardWindowFields(_ ev: CGEvent, pid: Int32, windowID: Int) {
    SkyLightBridge.shared.setIntegerField(ev, field: kFieldTargetPid, value: Int64(pid))
    if windowID > 0 {
        let wid64 = Int64(windowID)
        SkyLightBridge.shared.setIntegerField(ev, field: kFieldWindowNumber, value: wid64)
        SkyLightBridge.shared.setIntegerField(ev, field: kFieldWindowUnderPointer, value: wid64)
        SkyLightBridge.shared.setIntegerField(ev, field: kFieldWindowCanHandle, value: wid64)
    }
}

private func postKeyChordBackground(winInfo: WinInfo, spec: String, globalHID: Bool = false, manageFocus: Bool = true, holdMs: Int = 0) -> Bool {
    guard let resolved = resolveKeySpec(spec) else {
        return false
    }
    let code = resolved.code
    let extraFlags = resolved.flags

    guard let src = CGEventSource(stateID: .hidSystemState),
          let down = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true),
          let up = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false) else {
        return false
    }
    // Omit Command on keyUp so non-frontmost Catalyst/AppKit apps do not latch Cmd+key repeats
    down.flags = extraFlags
    up.flags = extraFlags.subtracting(.maskCommand)
    let clampedHoldMs = max(0, min(3000, holdMs))
    let holdUs: useconds_t = clampedHoldMs > 0 ? useconds_t(clampedHoldMs * 1000) : 8_000

    if globalHID {
        down.timestamp = currentCGEventTimestampNs()
        down.post(tap: .cghidEventTap)
        usleep(holdUs)
        up.timestamp = currentCGEventTimestampNs()
        up.post(tap: .cghidEventTap)
        return true
    }

    // Menu bar Cmd+* shortcuts require un-authenticated HID-route delivery; page keys (Return/Tab/Esc/arrows) need SLSEventAuthenticationMessage on macOS 14+
    let attachAuth = !extraFlags.contains(.maskCommand)
    let dispatch: () -> Bool = {
        stampKeyboardWindowFields(down, pid: winInfo.pid, windowID: winInfo.windowID)
        stampKeyboardWindowFields(up, pid: winInfo.pid, windowID: winInfo.windowID)
        down.timestamp = currentCGEventTimestampNs()
        SkyLightBridge.shared.postEventToPid(down, pid: winInfo.pid, attachAuthMessage: attachAuth)
        usleep(holdUs)
        up.timestamp = currentCGEventTimestampNs()
        SkyLightBridge.shared.postEventToPid(up, pid: winInfo.pid, attachAuthMessage: attachAuth)
        return true
    }
    return manageFocus ? withBackgroundWindowFocus(winInfo: winInfo, dispatch) : dispatch()
}

private enum TypingChunk {
    case text([UInt16])
    case control(CGKeyCode)
}

private func buildTypingChunks(_ text: String, maxUnits: Int = 16) -> [TypingChunk] {
    // Normalize CRLF -> LF first because Swift treats "\r\n" as one Character grapheme cluster
    let normalized = text
        .replacingOccurrences(of: "\r\n", with: "\n")
        .replacingOccurrences(of: "\r", with: "\n")
    var chunks: [TypingChunk] = []
    var curUnits: [UInt16] = []
    func flushText() {
        if !curUnits.isEmpty {
            chunks.append(.text(curUnits))
            curUnits.removeAll(keepingCapacity: true)
        }
    }
    for ch in normalized {
        if ch == "\n" {
            flushText()
            chunks.append(.control(36))
            continue
        }
        if ch == "\t" {
            flushText()
            chunks.append(.control(48))
            continue
        }
        let u16 = Array(String(ch).utf16)
        if curUnits.count + u16.count > maxUnits {
            flushText()
        }
        curUnits.append(contentsOf: u16)
    }
    flushText()
    return chunks
}

private func postUnicodeTextBackground(
    pid: Int32,
    windowID: Int,
    text: String,
    globalHID: Bool = false,
    chunkUnits: Int? = nil,
    interChunkUs: useconds_t? = nil,
    shiftEnterNewlines: Bool = false
) -> Bool {
    guard !text.isEmpty else { return true }
    guard let src = CGEventSource(stateID: .hidSystemState) else { return false }
    let hasNewline = text.unicodeScalars.contains("\n") || text.unicodeScalars.contains("\r")
    let isLongOrMultiline = text.utf16.count > 40 || hasNewline
    let maxUnits = chunkUnits ?? (isLongOrMultiline ? 12 : 16)
    let holdUs: useconds_t = isLongOrMultiline ? 4_000 : 3_000
    let gapUs: useconds_t = interChunkUs ?? (isLongOrMultiline ? 6_000 : 2_000)
    let chunks = buildTypingChunks(text, maxUnits: maxUnits)
    for chunk in chunks {
        let down: CGEvent?
        let up: CGEvent?
        let isControl: Bool
        var evFlags: CGEventFlags = []
        switch chunk {
        case .control(let vKey):
            down = CGEvent(keyboardEventSource: src, virtualKey: vKey, keyDown: true)
            up = CGEvent(keyboardEventSource: src, virtualKey: vKey, keyDown: false)
            isControl = true
            if vKey == 36 && shiftEnterNewlines {
                evFlags = .maskShift
            }
        case .text(var units):
            down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true)
            up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false)
            down?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
            isControl = false
        }
        guard let dEv = down, let uEv = up else { return false }
        dEv.flags = evFlags
        uEv.flags = evFlags
        if globalHID {
            dEv.timestamp = currentCGEventTimestampNs()
            dEv.post(tap: .cghidEventTap)
            usleep(holdUs)
            uEv.timestamp = currentCGEventTimestampNs()
            uEv.post(tap: .cghidEventTap)
        } else {
            stampKeyboardWindowFields(dEv, pid: pid, windowID: windowID)
            stampKeyboardWindowFields(uEv, pid: pid, windowID: windowID)
            dEv.timestamp = currentCGEventTimestampNs()
            SkyLightBridge.shared.postEventToPid(dEv, pid: pid, attachAuthMessage: true)
            usleep(holdUs)
            uEv.timestamp = currentCGEventTimestampNs()
            SkyLightBridge.shared.postEventToPid(uEv, pid: pid, attachAuthMessage: true)
        }
        usleep(isControl ? max(gapUs, 18_000) : gapUs)
    }
    return true
}

private func postMouseEventHID(type: CGEventType, button: CGMouseButton, absPoint: CGPoint, clickState: Int64 = 1, flags: CGEventFlags = [], deltaX: Int64 = 0, deltaY: Int64 = 0) -> Bool {
    guard let src = CGEventSource(stateID: .hidSystemState),
          let ev = CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: absPoint, mouseButton: button) else {
        return false
    }
    ev.timestamp = currentCGEventTimestampNs()
    ev.flags = flags
    if clickState > 1 {
        ev.setIntegerValueField(.mouseEventClickState, value: clickState)
    }
    if deltaX != 0 {
        ev.setIntegerValueField(.mouseEventDeltaX, value: deltaX)
    }
    if deltaY != 0 {
        ev.setIntegerValueField(.mouseEventDeltaY, value: deltaY)
    }
    ev.post(tap: .cghidEventTap)
    return true
}

private func isElementInWebContent(_ element: AXUIElement) -> Bool {
    var cur: AXUIElement? = element
    for _ in 0..<24 {
        guard let el = cur else { break }
        let r = copyAXString(el, kAXRoleAttribute)
        if r == "AXWebArea" { return true }
        if r == "AXWindow" || r == "AXApplication" { return false }
        cur = copyAXAttr(el, kAXParentAttribute).map { $0 as! AXUIElement }
    }
    return false
}

private func isToggleOrTabRole(_ role: String) -> Bool {
    return role == "AXRadioButton" || role == "AXCheckBox" || role == "AXTab"
}

private func toggleOrTabVerifyTimeoutMs(isTab: Bool, isTier1AX: Bool) -> Int {
    if isTab {
        return isTier1AX ? 220 : 340
    }
    return isTier1AX ? 140 : 180
}

private func verifyToggleOrTabChanged(element: AXUIElement, role: String, winInfo: WinInfo, beforeVal: String, beforeSel: Bool, beforeTitle: String, timeoutMs: Int = 140) -> Bool {
    let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
    let isCheckBox = (role == "AXCheckBox")
    while true {
        var roleRef: CFTypeRef?
        let probeErr = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef)
        if probeErr == .invalidUIElement {
            // SPA DOM node detached/re-rendered in response to the click
            return true
        }
        let nowVal = copyAXString(element, kAXValueAttribute)
        let nowSel = copyAXBool(element, kAXSelectedAttribute) ?? beforeSel
        let nowTitle = freshAXWindowTitle(winInfo: winInfo) ?? findWindow(winInfo.windowID)?.title ?? beforeTitle
        let valChanged: Bool
        if isCheckBox {
            valChanged = nowVal != beforeVal
        } else {
            valChanged = !nowVal.isEmpty && nowVal != beforeVal && (role != "AXRadioButton" || nowVal == "1")
        }
        let selChanged = isCheckBox ? (nowSel != beforeSel) : (nowSel && !beforeSel)
        let titleChanged = !beforeTitle.isEmpty && !nowTitle.isEmpty && !titlesMatchForTabGuard(beforeTitle, nowTitle)
        if valChanged || selChanged || titleChanged {
            return true
        }
        if Date() >= deadline {
            return false
        }
        usleep(28_000)
    }
}

private let hitTestClickableRoles: Set<String> = [
    "AXButton", "AXLink", "AXMenuItem", "AXTab", "AXCheckBox",
    "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXDisclosureTriangle", "AXSegmentedControl"
]

private func performAXHitTestPress(winInfo: WinInfo, absX: CGFloat, absY: CGFloat, actionName: String = "AXPress") -> (ok: Bool, tier: String) {
    let app = AXUIElementCreateApplication(winInfo.pid)
    AXUIElementSetMessagingTimeout(app, 0.6)
    var hit: AXUIElement?
    guard AXUIElementCopyElementAtPosition(app, Float(absX), Float(absY), &hit) == .success,
          var cur = hit else {
        return (false, "none")
    }
    if isElementInWebContent(cur) {
        return (false, "web_skip_hit")
    }
    let beforeTitle = findWindow(winInfo.windowID)?.title ?? winInfo.title
    for _ in 0..<4 {
        let role = copyAXString(cur, kAXRoleAttribute)
        if role == "AXWebArea" { break }
        if hitTestClickableRoles.contains(role) {
            let acts = copyAXActions(cur)
            let chosen = acts.contains(actionName) ? actionName : (acts.contains("AXOpen") ? "AXOpen" : nil)
            if let act = chosen {
                let beforeVal = copyAXString(cur, kAXValueAttribute)
                let beforeSel = copyAXBool(cur, kAXSelectedAttribute) ?? false
                let err = withBackgroundWindowFocus(winInfo: winInfo) {
                    AXUIElementPerformAction(cur, act as CFString)
                }
                if err == .success {
                    if isToggleOrTabRole(role) {
                        if verifyToggleOrTabChanged(element: cur, role: role, winInfo: winInfo, beforeVal: beforeVal, beforeSel: beforeSel, beforeTitle: beforeTitle, timeoutMs: 120) {
                            return (true, "tier2_ax_hittest_verified")
                        }
                        return (false, "tier2_noop")
                    }
                    return (true, "tier2_ax_hittest")
                }
            }
        }
        if let parentRef = copyAXAttr(cur, kAXParentAttribute) {
            cur = (parentRef as! AXUIElement)
        } else {
            break
        }
    }
    return (false, "none")
}

private func selectAXContainerIfSupported(_ element: AXUIElement) -> Bool {
    var cur: AXUIElement? = element
    for _ in 0..<6 {
        guard let el = cur else { break }
        let role = copyAXString(el, kAXRoleAttribute)
        if role == "AXRow" || role == "AXCell" || role == "AXListItem" || role == "AXImage" {
            if copyAXBool(el, kAXSelectedAttribute) != nil {
                var settable: DarwinBoolean = false
                if AXUIElementIsAttributeSettable(el, kAXSelectedAttribute as CFString, &settable) == .success && settable.boolValue {
                    if AXUIElementSetAttributeValue(el, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success,
                       copyAXBool(el, kAXSelectedAttribute) == true {
                        return true
                    }
                }
            }
        }
        cur = copyAXAttr(el, kAXParentAttribute).map { $0 as! AXUIElement }
    }
    return false
}

private let kScrollContainerAttrNames: CFArray = [
    kAXRoleAttribute,
    kAXPositionAttribute,
    kAXSizeAttribute,
    kAXChildrenAttribute
] as CFArray

private let kScrollNodeAttrNames: CFArray = [
    kAXPositionAttribute,
    kAXSizeAttribute,
    kAXChildrenAttribute
] as CFArray

/// Reveal-scroll via AXScrollToVisible for Chromium/Electron pages that drop background wheel events.
private func performAXRevealScroll(winInfo: WinInfo, absPt: CGPoint, matched: AXElemEntry?, dyLines: Int, dxLines: Int) -> Bool {
    // Skip expensive AX tree walk on visual canvas/game windows with no accessible DOM
    if AXCache.shared.getEntries(windowID: winInfo.windowID).count < 3 {
        return false
    }
    let appElem = AXUIElementCreateApplication(winInfo.pid)
    AXUIElementSetMessagingTimeout(appElem, 0.8)

    var container: AXUIElement? = nil
    var usedCachedWebArea = false

    if (matched == nil || matched?.inWebArea == true), let cachedWeb = AXCache.shared.getLastWebArea(windowID: winInfo.windowID) {
        if let rc = copyAXRect(cachedWeb),
           rc.intersection(winInfo.bounds).width >= 20,
           rc.intersection(winInfo.bounds).height >= 20,
           (rc.contains(absPt) || (matched == nil && Double(rc.width * rc.height) >= 15_000)),
           let ch = copyAXAttr(cachedWeb, kAXChildrenAttribute) as? [AXUIElement], !ch.isEmpty {
            container = cachedWeb
            usedCachedWebArea = true
        }
    }

    if container == nil {
        var seed: AXUIElement? = matched?.element
        if seed == nil {
            var hit: AXUIElement?
            if AXUIElementCopyElementAtPosition(appElem, Float(absPt.x), Float(absPt.y), &hit) == .success {
                seed = hit
            }
        }

        var cur = seed
        for _ in 0..<40 {
            guard let el = cur else { break }
            let r = copyAXString(el, kAXRoleAttribute)
            if r == "AXScrollArea" || r == "AXWebArea" {
                container = el
                break
            }
            cur = copyAXAttr(el, kAXParentAttribute).map { $0 as! AXUIElement }
        }
    }

    // Batched bounded fallback (or outer Vivaldi browser.html unwrap) to find deepest scrollable container at absPt
    let startRoot: AXUIElement? = container ?? pickTargetAXWindow(appElem: appElem, winInfo: winInfo)
    if !usedCachedWebArea, let axStart = startRoot, (container == nil || copyAXString(axStart, kAXRoleAttribute) == "AXWebArea") {
        var q: [(elem: AXUIElement, depth: Int)] = [(axStart, 0)]
        var idx = 0
        var bestDepth = -1
        var bestContains = false
        var bestArea = 0.0
        while idx < q.count && idx < 300 {
            let (n, depth) = q[idx]; idx += 1
            var valsRef: CFArray?
            var r = ""
            var ch: [AXUIElement] = []
            var nodeRect: CGRect? = nil
            if AXUIElementCopyMultipleAttributeValues(n, kScrollContainerAttrNames, AXCopyMultipleAttributeOptions(rawValue: 0), &valsRef) == .success,
               let arr = valsRef as? [AnyObject], arr.count >= 4 {
                r = axRefToString(unwrapAXValueIfValid(arr[0]))
                if let posRef = unwrapAXValueIfValid(arr[1]), CFGetTypeID(posRef) == AXValueGetTypeID(),
                   let szRef = unwrapAXValueIfValid(arr[2]), CFGetTypeID(szRef) == AXValueGetTypeID() {
                    var pt = CGPoint.zero
                    var sz = CGSize.zero
                    if AXValueGetValue(posRef as! AXValue, .cgPoint, &pt),
                       AXValueGetValue(szRef as! AXValue, .cgSize, &sz),
                       sz.width > 0, sz.height > 0 {
                        nodeRect = CGRect(origin: pt, size: sz)
                    }
                }
                if let chArr = unwrapAXValueIfValid(arr[3]) as? [AXUIElement] {
                    ch = chArr
                }
            } else {
                r = copyAXString(n, kAXRoleAttribute)
                ch = (copyAXAttr(n, kAXChildrenAttribute) as? [AXUIElement]) ?? []
                if r == "AXWebArea" || r == "AXScrollArea" {
                    nodeRect = copyAXRect(n)
                }
            }
            if (r == "AXWebArea" || r == "AXScrollArea"), !ch.isEmpty, let rc = nodeRect {
                let area = Double(rc.width * rc.height)
                let contains = rc.contains(absPt)
                if contains && area >= 15_000 {
                    if !bestContains || depth > bestDepth || (depth == bestDepth && area > bestArea) {
                        container = n
                        bestDepth = depth
                        bestContains = true
                        bestArea = area
                    }
                } else if !bestContains && area > 20_000 && (depth > bestDepth || area > bestArea) {
                    container = n
                    bestDepth = depth
                    bestArea = area
                }
            }
            if !ch.isEmpty && q.count < 600 {
                for child in ch.prefix(120) {
                    q.append((child, depth + 1))
                }
            }
        }
    }

    guard let scrollBox = container, let boxRect = copyAXRect(scrollBox) else {
        return false
    }
    let viewport = boxRect.intersection(winInfo.bounds)
    guard viewport.width >= 20, viewport.height >= 20 else { return false }

    let direction: String
    let stepsCount: Int
    if abs(dyLines) >= abs(dxLines) && dyLines != 0 {
        direction = dyLines < 0 ? "down" : "up"
        stepsCount = max(1, abs(dyLines))
    } else if dxLines != 0 {
        direction = dxLines < 0 ? "right" : "left"
        stepsCount = max(1, abs(dxLines))
    } else {
        return false
    }
    let distancePts = Double(stepsCount) * 52.0

    struct RevealNode {
        let el: AXUIElement
        let rect: CGRect
        let isLeaf: Bool
    }
    var nodes: [RevealNode] = []
    var q: [AXUIElement] = (copyAXAttr(scrollBox, kAXChildrenAttribute) as? [AXUIElement]) ?? []
    var idx = 0
    while idx < q.count && idx < 1100 {
        let n = q[idx]; idx += 1
        var valsRef: CFArray?
        var ch: [AXUIElement] = []
        var nodeRect: CGRect? = nil
        if AXUIElementCopyMultipleAttributeValues(n, kScrollNodeAttrNames, AXCopyMultipleAttributeOptions(rawValue: 0), &valsRef) == .success,
           let arr = valsRef as? [AnyObject], arr.count >= 3 {
            if let posRef = unwrapAXValueIfValid(arr[0]), CFGetTypeID(posRef) == AXValueGetTypeID(),
               let szRef = unwrapAXValueIfValid(arr[1]), CFGetTypeID(szRef) == AXValueGetTypeID() {
                var pt = CGPoint.zero
                var sz = CGSize.zero
                if AXValueGetValue(posRef as! AXValue, .cgPoint, &pt),
                   AXValueGetValue(szRef as! AXValue, .cgSize, &sz),
                   sz.width > 0, sz.height > 0 {
                    nodeRect = CGRect(origin: pt, size: sz)
                }
            }
            if let chArr = unwrapAXValueIfValid(arr[2]) as? [AXUIElement] {
                ch = chArr
            }
        } else {
            ch = (copyAXAttr(n, kAXChildrenAttribute) as? [AXUIElement]) ?? []
            nodeRect = copyAXRect(n)
        }
        if let r = nodeRect {
            nodes.append(RevealNode(el: n, rect: r, isLeaf: ch.isEmpty))
        }
        if !ch.isEmpty && q.count < 1600 {
            q.append(contentsOf: ch.prefix(120))
        }
    }

    // 1. Pick element whose off-viewport edge is closest to target distance
    var bestGeoIdx: Int? = nil
    var bestGap = Double.greatestFiniteMagnitude
    for (i, nd) in nodes.enumerated() {
        let r = nd.rect
        let edge: Double
        let goal: Double
        let beyond: Bool
        let fits: Bool
        switch direction {
        case "down":
            edge = Double(r.maxY); goal = Double(viewport.maxY) + distancePts
            beyond = edge > Double(viewport.maxY) + 1.0; fits = r.height <= viewport.height
        case "up":
            edge = Double(r.minY); goal = Double(viewport.minY) - distancePts
            beyond = edge < Double(viewport.minY) - 1.0; fits = r.height <= viewport.height
        case "right":
            edge = Double(r.maxX); goal = Double(viewport.maxX) + distancePts
            beyond = edge > Double(viewport.maxX) + 1.0; fits = r.width <= viewport.width
        default:
            edge = Double(r.minX); goal = Double(viewport.minX) - distancePts
            beyond = edge < Double(viewport.minX) - 1.0; fits = r.width <= viewport.width
        }
        guard beyond && fits else { continue }
        let gap = abs(edge - goal)
        if gap < bestGap {
            bestGap = gap
            bestGeoIdx = i
        }
    }
    if let pick = bestGeoIdx, AXUIElementPerformAction(nodes[pick].el, "AXScrollToVisible" as CFString) == .success {
        return true
    }

    // 2. Chromium clamps off-screen nodes to <=1.5pt edge slivers; pick k-th sliver in document order
    let vertical = (direction == "up" || direction == "down")
    var clampedIndices: [Int] = []
    var visibleCenters: [CGFloat] = []
    for (i, nd) in nodes.enumerated() where nd.isLeaf {
        let r = nd.rect
        let isSliver = vertical ? (r.height <= 1.5) : (r.width <= 1.5)
        let atEdge: Bool
        switch direction {
        case "down": atEdge = r.minY >= viewport.maxY - 2.5
        case "up": atEdge = r.minY <= viewport.minY + 1.5
        case "right": atEdge = r.minX >= viewport.maxX - 2.5
        default: atEdge = r.minX <= viewport.minX + 1.5
        }
        if isSliver && atEdge {
            clampedIndices.append(i)
        } else if !isSliver && viewport.intersects(r) {
            visibleCenters.append(vertical ? r.midY : r.midX)
        }
    }
    guard !clampedIndices.isEmpty else { return false }

    var pitch = 24.0
    if visibleCenters.count >= 2 {
        let sorted = visibleCenters.sorted()
        var diffs: [Double] = []
        for j in 1..<sorted.count {
            let d = Double(sorted[j] - sorted[j - 1])
            if d >= 6.0 && d <= Double(vertical ? viewport.height : viewport.width) * 0.5 {
                diffs.append(d)
            }
        }
        if !diffs.isEmpty {
            diffs.sort()
            pitch = diffs[diffs.count / 2]
        }
    }
    let span = Double(vertical ? viewport.height : viewport.width)
    let k = max(1, Int(((distancePts - span * 0.5) / pitch + 0.5).rounded()))
    let clampedPickPos = (direction == "up" || direction == "left")
        ? max(0, clampedIndices.count - k)
        : min(clampedIndices.count - 1, k - 1)
    let targetNode = nodes[clampedIndices[clampedPickPos]].el
    return AXUIElementPerformAction(targetNode, "AXScrollToVisible" as CFString) == .success
}

private func anyHIDIdleSeconds() -> Double {
    // kCGAnyInputEventType (~0 = 0xFFFFFFFF); CGEventType.null is kCGEventNull (0) and NEVER updates on user input.
    if let anyType = CGEventType(rawValue: UInt32.max) {
        return CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: anyType)
    }
    return recentPhysicalUserInputSeconds()
}

private func shouldHoldForegroundAfterStep(actions: [[String: Any]], currentIndex: Int, allowActivate: Bool) -> Bool {
    guard allowActivate, currentIndex + 1 < actions.count else { return false }
    for idx in (currentIndex + 1)..<actions.count {
        let step = actions[idx]
        let k = (step["click"] is String) ? "click" : ((step["type"] as? String) ?? "").lowercased()
        let fg = (step["foreground"] as? Bool) ?? false
        if k == "wait_ms" {
            let ms = step["ms"] as? Int ?? 200
            if ms > 1500 { return false }
            continue
        }
        if fg || k == "key" { return true }
        return false
    }
    return false
}

private func runTier4ForegroundAssist(
    winInfo: WinInfo,
    acquireLocks: Bool = true,
    _ body: () -> Bool
) -> (ok: Bool, userActiveAborted: Bool, lockTimedOut: Bool) {
    var hidLock: FileLockHandle? = nil
    var pidLock: FileLockHandle? = nil
    if acquireLocks {
        guard let hl = ConcurrencyCoordinator.shared.acquireHIDLock(timeoutSec: 15.0) else {
            return (false, false, true)
        }
        hidLock = hl
        guard let pl = ConcurrencyCoordinator.shared.acquirePIDLock(pid: winInfo.pid, timeoutSec: 15.0) else {
            hl.unlock()
            return (false, false, true)
        }
        pidLock = pl
    }
    defer {
        pidLock?.unlock()
        hidLock?.unlock()
    }
    let idle = anyHIDIdleSeconds()
    if idle < 0.35 {
        usleep(450_000)
        let idleAfter = anyHIDIdleSeconds()
        if idleAfter < 0.30 {
            return (false, true, false)
        }
    }
    let prevPID = SkyLightBridge.shared.liveFrontmostPID()
    let origCursor = CGEvent(source: nil)?.location
    var expectedLastWarp: CGPoint? = nil
    defer {
        let userMovedMouse: Bool = {
            guard let ref = expectedLastWarp ?? origCursor, let cur = CGEvent(source: nil)?.location else { return false }
            return hypot(cur.x - ref.x, cur.y - ref.y) > 16.0
        }()
        if !userMovedMouse {
            if let pt = origCursor {
                CGWarpMouseCursorPosition(pt)
            }
            if let prev = prevPID, prev != winInfo.pid {
                NSRunningApplication(processIdentifier: prev)?.activate(options: [])
                usleep(18_000)
                if SkyLightBridge.shared.liveFrontmostPID() != prev {
                    let prevApp = AXUIElementCreateApplication(prev)
                    AXUIElementSetMessagingTimeout(prevApp, 0.25)
                    _ = AXUIElementSetAttributeValue(prevApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
                }
            }
        }
    }
    FocusStealPreventer.shared.disarm(pid: winInfo.pid)
    if SkyLightBridge.shared.liveFrontmostPID() != winInfo.pid {
        NSRunningApplication(processIdentifier: winInfo.pid)?.activate(options: [])
        usleep(35_000)
        if SkyLightBridge.shared.liveFrontmostPID() != winInfo.pid {
            let targetApp = AXUIElementCreateApplication(winInfo.pid)
            AXUIElementSetMessagingTimeout(targetApp, 0.25)
            _ = AXUIElementSetAttributeValue(targetApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            usleep(30_000)
        }
    }
    guard SkyLightBridge.shared.liveFrontmostPID() == winInfo.pid else {
        return (false, false, false)
    }
    let ok = body()
    expectedLastWarp = CGEvent(source: nil)?.location
    usleep(30_000)
    return (ok, false, false)
}

private func isTextInputRole(_ role: String) -> Bool {
    switch role {
    case "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXSecureTextField",
         "input", "textarea", "combobox":
        return true
    default:
        return false
    }
}

private func normalizeFieldText(_ raw: String) -> String {
    var s = raw
        .replacingOccurrences(of: "\r\n", with: "\n")
        .replacingOccurrences(of: "\r", with: "\n")
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased()
    for prefix in ["https://", "http://"] {
        if s.hasPrefix(prefix) {
            s.removeFirst(prefix.count)
            break
        }
    }
    if s.hasPrefix("www.") {
        s.removeFirst(4)
    }
    while s.hasSuffix("/") && s.count > 1 {
        s.removeLast()
    }
    return s
}

private func collapseLineSpaces(_ raw: String) -> String {
    let lines = raw.components(separatedBy: "\n").map { line in
        line.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ")
    }
    return lines.joined(separator: "\n")
}

private func textValueMatches(readback: String, expected: String, appended: Bool = false) -> Bool {
    if expected.isEmpty {
        return appended ? true : readback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    let normRb = normalizeFieldText(readback)
    let normExp = normalizeFieldText(expected)
    if normExp.isEmpty { return true }
    if readback == expected || normRb == normExp { return true }
    if appended {
        return readback.contains(expected) || normRb.contains(normExp)
    }
    let flatRb = collapseLineSpaces(normRb)
    let flatExp = collapseLineSpaces(normExp)
    if flatRb == flatExp { return true }
    if flatExp.count >= 24 {
        let minLen = max(1, Int(Double(flatExp.count) * 0.96))
        let maxLen = Int(Double(flatExp.count) * 1.05) + 4
        let edgeLen = min(24, flatExp.count)
        let expHead = String(flatExp.prefix(edgeLen))
        let expTail = String(flatExp.suffix(edgeLen))
        if flatRb.count >= minLen && flatRb.count <= maxLen
            && flatRb.hasPrefix(expHead) && flatRb.hasSuffix(expTail) {
            return true
        }
    }
    return false
}

private func selectAllWithinAXElement(_ element: AXUIElement, utf16Length: Int) -> Bool {
    guard utf16Length > 0 else { return false }
    var settable: DarwinBoolean = false
    let canSet = AXUIElementIsAttributeSettable(element, kAXSelectedTextRangeAttribute as CFString, &settable) == .success && settable.boolValue
    guard canSet else { return false }
    var range = CFRange(location: 0, length: utf16Length)
    guard let axRange = AXValueCreate(.cfRange, &range) else { return false }
    return AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, axRange) == .success
}

private func meanImageLuma(_ img: CGImage) -> Double {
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

private func composeCollageCGImage(tiles: [(CGImage, String)], maxWidth: Int = 1536) -> CGImage? {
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
    let labelColor = CGColor(colorSpace: cs, components: [0.95, 0.96, 0.98, 1.0])!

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
        let attrStr = CFAttributedStringCreate(nil, item.1 as CFString, attrs as CFDictionary)!
        let line = CTLineCreateWithAttributedString(attrStr)
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: CGFloat(x + 8), y: CGFloat(slotY + tileH + 7))
        CTLineDraw(line, ctx)
    }
    return ctx.makeImage()
}

private func axSnapshotSignature(_ entries: [AXElemEntry]) -> String {
    let items = entries.filter { !$0.isTab }.prefix(80).map { e in
        "\(e.role):\(e.title):\(e.value):\(e.selected):\(e.enabled)"
    }.joined(separator: "|")
    return "\(entries.count)#\(items)"
}

private func findBestSelectOption(entries: [AXElemEntry], optionQuery: String, trigger: AXElemEntry?) -> AXElemEntry? {
    let q = optionQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !q.isEmpty else { return nil }
    var best: (entry: AXElemEntry, score: Int, order: Int)? = nil
    for (idx, item) in entries.enumerated() {
        if item.isTab { continue }
        if let trig = trigger {
            if CFEqual(item.element, trig.element) { continue }
            let sameBox = abs(item.rect.minX - trig.rect.minX) <= 4 && abs(item.rect.minY - trig.rect.minY) <= 4
                && abs(item.rect.width - trig.rect.width) <= 4 && abs(item.rect.height - trig.rect.height) <= 4
            if sameBox && (item.id == trig.id || item.role == trig.role || item.role == "AXComboBox" || item.role == "AXPopUpButton" || item.role == "AXMenuButton") {
                continue
            }
        }
        let tClean = item.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let vClean = item.value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let base: Int
        if tClean == q || vClean == q {
            base = 100
        } else if tClean.hasPrefix(q) || vClean.hasPrefix(q) {
            base = 75
        } else if tClean.contains(q) {
            base = 55
        } else if vClean.contains(q) {
            base = 35
        } else {
            continue
        }
        var score = base
        if item.role == "AXMenuItem" { score += 25 }
        else if item.role != "AXStaticText" && item.role != "AXHeading" { score += 12 }
        if item.enabled { score += 4 }
        if let curBest = best {
            if score > curBest.score || (score == curBest.score && idx < curBest.order) {
                best = (item, score, idx)
            }
        } else {
            best = (item, score, idx)
        }
    }
    return best?.entry
}

private func detectUserSwitchedTab(winInfo: WinInfo, prevEntries: [AXElemEntry], prevTitle: String?, actions: [[String: Any]]) -> String? {
    guard knownBrowserAppNames.contains(winInfo.appName),
          let prevRaw = prevTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !prevRaw.isEmpty,
          !prevEntries.isEmpty else {
        return nil
    }
    let nonMutatingKinds: Set<String> = ["wait_ms", "wait_text", "wait_gone", "wait_change", "capture"]
    var firstMutating: [String: Any]? = nil
    var firstKind = ""
    for raw in actions {
        let step: [String: Any] = (raw["click"] as? String).map { ["type": "click", "id": $0] } ?? raw
        let k = (step["type"] as? String ?? "").lowercased()
        if nonMutatingKinds.contains(k) { continue }
        firstMutating = step
        firstKind = k
        break
    }
    guard let mutStep = firstMutating else { return nil }

    let browserTabs = AXCache.shared.getAllTabs(windowID: winInfo.windowID)

    // Allow explicit browser tab-strip clicks or browser tab-bar shortcuts (never bypass for in-page ARIA role="tab")
    if firstKind == "click" || firstKind == "ax_action" {
        if let cid = (mutStep["id"] as? String) ?? (mutStep["element"] as? String) {
            if let entry = prevEntries.first(where: { $0.id == cid }),
               entry.isTab && (!entry.inWebArea || browserTabs.contains(where: { $0.title == entry.title && abs($0.rect.minX - entry.rect.minX) <= 4 && abs($0.rect.minY - entry.rect.minY) <= 4 })) {
                return nil
            }
        }
        if (mutStep["role"] as? String)?.lowercased() == "tab" {
            let q = ((mutStep["query"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !q.isEmpty && browserTabs.contains(where: {
                let bt = $0.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return !bt.isEmpty && (bt == q || bt.contains(q) || q.contains(bt))
            }) {
                return nil
            }
        }
    }
    if firstKind == "key" {
        let lk = ((mutStep["value"] as? String) ?? (mutStep["key"] as? String) ?? "").lowercased()
        if lk.contains("cmd+t") || lk.contains("cmd+w") || lk.contains("cmd+l") || lk.contains("cmd+n")
            || lk.contains("ctrl+tab") || lk.contains("cmd+shift+[") || lk.contains("cmd+shift+]")
            || lk.contains("cmd+opt+left") || lk.contains("cmd+opt+right") || lk.contains("cmd+alt+left") || lk.contains("cmd+alt+right") {
            return nil
        }
    }

    let liveRaw = (!winInfo.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        ? winInfo.title
        : (freshAXWindowTitle(winInfo: winInfo) ?? "")).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !liveRaw.isEmpty else { return nil }

    guard !titlesMatchForTabGuard(prevRaw, liveRaw) else { return nil }

    let prevFull = normalizeWindowTitleFull(prevRaw)
    let liveFull = normalizeWindowTitleFull(liveRaw)
    let liveLead = splitEllipsisTitle(liveFull)?.prefix ?? liveFull

    let unselectedTabs = browserTabs.filter { $0.isTab && !$0.selected }
    for tab in unselectedTabs {
        let tn = normalizeWindowTitleFull(tab.title)
        guard tn.count >= 3 else { continue }
        // Skip generic/shared substrings that were already part of the previous tab title
        if prevFull.contains(tn) && !titlesMatchForTabGuard(liveRaw, tab.title) {
            continue
        }
        if titlesMatchForTabGuard(liveRaw, tab.title)
            || liveFull.hasPrefix(tn)
            || liveFull.hasSuffix(" - \(tn)")
            || liveFull.hasSuffix(" | \(tn)")
            || liveFull.hasSuffix(" — \(tn)")
            || (tn.count >= 6 && liveFull.contains(tn))
            || (liveLead.count >= 6 && tn.hasPrefix(liveLead)) {
            return firstKind
        }
    }
    return nil
}

private func executeBatchActions(
    winInfo: WinInfo,
    actions: [[String: Any]],
    allowActivate: Bool,
    maxEdge: Int,
    stopOnError: Bool = true,
    agentID: String? = nil
) -> (logs: [[String: Any]], captures: [(CGImage, String)], axFresh: Bool, hadCanvasDraw: Bool) {
    let nonMutatingKinds: Set<String> = ["wait_ms", "wait_text", "wait_gone", "wait_change", "capture"]
    var firstMutatingKind: String? = nil
    for raw in actions {
        let k: String = (raw["click"] is String) ? "click" : (raw["type"] as? String ?? "").lowercased()
        if !nonMutatingKinds.contains(k) {
            firstMutatingKind = k
            break
        }
    }
    let leaseCheck = ConcurrencyCoordinator.shared.claimOrRefreshLease(
        windowID: winInfo.windowID,
        appPID: winInfo.pid,
        agentID: agentID,
        requireOwnership: firstMutatingKind != nil
    )
    if !leaseCheck.ok {
        let ownerName = leaseCheck.conflictOwner ?? "other"
        var leaseLogs: [[String: Any]] = [[
            "type": firstMutatingKind ?? "act",
            "ok": false,
            "tier": "window_owned_by_other_agent",
            "detail": "owner=\(ownerName)"
        ]]
        if stopOnError && actions.count > 1 {
            for rem in actions.dropFirst() {
                let remKind: String = (rem["click"] is String) ? "click" : (rem["type"] as? String ?? "?").lowercased()
                leaseLogs.append(["type": remKind, "ok": false, "tier": "skipped_after_failure"])
            }
        }
        return (leaseLogs, [], false, false)
    }

    let tabGuardPrevEntries = AXCache.shared.getEntries(windowID: winInfo.windowID)
    let tabGuardPrevTitle = AXCache.shared.getLastTitle(windowID: winInfo.windowID)
    if let blockedKind = detectUserSwitchedTab(winInfo: winInfo, prevEntries: tabGuardPrevEntries, prevTitle: tabGuardPrevTitle, actions: actions) {
        var guardLogs: [[String: Any]] = [["type": blockedKind, "ok": false, "tier": "user_switched_tab"]]
        if stopOnError && actions.count > 1 {
            for rem in actions.dropFirst() {
                let remKind: String = (rem["click"] is String) ? "click" : (rem["type"] as? String ?? "?").lowercased()
                guardLogs.append(["type": remKind, "ok": false, "tier": "skipped_after_failure"])
            }
        }
        return (guardLogs, [], false, false)
    }

    if AXCache.shared.getEntries(windowID: winInfo.windowID).isEmpty {
        _ = walkAndCacheAX(winInfo: winInfo)
    }
    let coordSpace = AXCache.shared.getCoordSpace(windowID: winInfo.windowID) ?? winInfo.bounds.size
    let invSX = coordSpace.width > 0 ? (winInfo.bounds.width / coordSpace.width) : 1.0
    let invSY = coordSpace.height > 0 ? (winInfo.bounds.height / coordSpace.height) : 1.0
    var logs: [[String: Any]] = []
    var captures: [(CGImage, String)] = []
    var cacheDirty = false
    var axFresh = false
    var hadCanvasDraw = false

    // Lazy per-PID coordination lock (Level 2); released before any Level 1 HID lock or long wait to keep AB-BA deadlocks impossible
    var pidLockHandle: FileLockHandle? = nil
    @discardableResult
    func ensurePIDLock() -> Bool {
        if pidLockHandle != nil { return true }
        guard let h = ConcurrencyCoordinator.shared.acquirePIDLock(pid: winInfo.pid, timeoutSec: 15.0) else {
            return false
        }
        pidLockHandle = h
        return true
    }
    func releasePIDLock() {
        pidLockHandle?.unlock()
        pidLockHandle = nil
    }

    // Batch-level focus lease & Chromium (-1,-1) primer state so multi-step forms/modals avoid per-step focus churn
    var batchFocusActive = false
    var batchFrontPID: Int32? = nil
    var batchPrevKeyWID: UInt32? = nil
    var batchSamePidPrevKeyWID: UInt32? = nil
    var batchActivatedWithoutRaise = false
    var windowPrimed = false

    @discardableResult
    func acquireBatchFocus() -> Bool {
        if batchFocusActive { return true }
        let front = SkyLightBridge.shared.liveFrontmostPID()
        let targetWID = UInt32(winInfo.windowID)
        if let f = front, f != winInfo.pid {
            batchFocusActive = true
            batchFrontPID = f
            FocusStealPreventer.shared.beginLease(guardedPID: winInfo.pid, restorePID: f, maxSeconds: 8.0)
            batchPrevKeyWID = keyWindowID(forPID: f)
            batchActivatedWithoutRaise = SkyLightBridge.shared.activateWithoutRaise(pid: winInfo.pid, windowID: targetWID)
            if batchActivatedWithoutRaise {
                usleep(45_000)
            }
        } else if front == winInfo.pid {
            let curKey = keyWindowID(forPID: winInfo.pid)
            if let cur = curKey, cur != targetWID {
                if !waitForUserInputPause(minIdleSec: 0.26, maxWaitSec: 0.90) {
                    return false
                }
                batchFocusActive = true
                batchFrontPID = front
                batchSamePidPrevKeyWID = cur
                _ = SkyLightBridge.shared.postWindowKeyRecords(pid: winInfo.pid, currentWID: cur, targetWID: targetWID)
                usleep(35_000)
            } else {
                batchFocusActive = true
                batchFrontPID = front
            }
        } else {
            batchFocusActive = true
            batchFrontPID = front
        }
        return true
    }

    func releaseBatchFocus() {
        guard batchFocusActive else { return }
        batchFocusActive = false
        if let prevSame = batchSamePidPrevKeyWID {
            usleep(15_000)
            _ = SkyLightBridge.shared.postWindowKeyRecords(
                pid: winInfo.pid,
                currentWID: UInt32(winInfo.windowID),
                targetWID: prevSame
            )
            batchSamePidPrevKeyWID = nil
        } else if batchActivatedWithoutRaise {
            usleep(20_000)
            SkyLightBridge.shared.restoreFocusAfterWithoutRaise(
                previousPID: batchFrontPID,
                previousWID: batchPrevKeyWID,
                targetPID: winInfo.pid,
                targetWID: UInt32(winInfo.windowID)
            )
            if let f = batchFrontPID {
                FocusStealPreventer.shared.endLease(guardedPID: winInfo.pid, restorePID: f, trailingMs: 480)
            }
            batchActivatedWithoutRaise = false
        } else if let f = batchFrontPID, f != winInfo.pid {
            FocusStealPreventer.shared.endLease(guardedPID: winInfo.pid, restorePID: f, trailingMs: 480)
        }
        batchFrontPID = nil
        batchPrevKeyWID = nil
        windowPrimed = false
    }

    func releaseSamePidMicroLeaseIfNeeded() {
        if batchSamePidPrevKeyWID != nil {
            releaseBatchFocus()
        }
    }

    var batchFgActive = false
    var batchFgHidLock: FileLockHandle? = nil
    var batchFgPidLock: FileLockHandle? = nil
    var batchFgPrevPID: Int32? = nil
    var batchFgOrigCursor: CGPoint? = nil
    var batchFgLastWarp: CGPoint? = nil

    func releaseBatchForeground(restoreFocusAndCursor: Bool = true) {
        guard batchFgActive else { return }
        batchFgActive = false
        if restoreFocusAndCursor {
            let userMovedMouse: Bool = {
                guard let ref = batchFgLastWarp ?? batchFgOrigCursor, let cur = CGEvent(source: nil)?.location else { return false }
                return hypot(cur.x - ref.x, cur.y - ref.y) > 16.0
            }()
            if !userMovedMouse {
                if let pt = batchFgOrigCursor {
                    CGWarpMouseCursorPosition(pt)
                }
                if let prev = batchFgPrevPID, prev != winInfo.pid {
                    NSRunningApplication(processIdentifier: prev)?.activate(options: [])
                    usleep(18_000)
                    if SkyLightBridge.shared.liveFrontmostPID() != prev {
                        let prevApp = AXUIElementCreateApplication(prev)
                        AXUIElementSetMessagingTimeout(prevApp, 0.25)
                        _ = AXUIElementSetAttributeValue(prevApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
                    }
                }
            }
        }
        batchFgPrevPID = nil
        batchFgOrigCursor = nil
        batchFgLastWarp = nil
        batchFgPidLock?.unlock()
        batchFgPidLock = nil
        batchFgHidLock?.unlock()
        batchFgHidLock = nil
    }

    func runInBatchForeground(holdAfter: Bool, _ body: () -> Bool) -> (ok: Bool, userActiveAborted: Bool, lockTimedOut: Bool) {
        if !batchFgActive {
            releaseBatchFocus()
            releasePIDLock()
            guard let hl = ConcurrencyCoordinator.shared.acquireHIDLock(timeoutSec: 15.0) else {
                return (false, false, true)
            }
            guard let pl = ConcurrencyCoordinator.shared.acquirePIDLock(pid: winInfo.pid, timeoutSec: 15.0) else {
                hl.unlock()
                return (false, false, true)
            }
            let idle = anyHIDIdleSeconds()
            if idle < 0.35 {
                usleep(450_000)
                if anyHIDIdleSeconds() < 0.30 {
                    pl.unlock()
                    hl.unlock()
                    return (false, true, false)
                }
            }
            batchFgHidLock = hl
            batchFgPidLock = pl
            batchFgPrevPID = SkyLightBridge.shared.liveFrontmostPID()
            batchFgOrigCursor = CGEvent(source: nil)?.location
            batchFgLastWarp = nil
            batchFgActive = true
            FocusStealPreventer.shared.disarm(pid: winInfo.pid)
            if SkyLightBridge.shared.liveFrontmostPID() != winInfo.pid {
                NSRunningApplication(processIdentifier: winInfo.pid)?.activate(options: [])
                usleep(35_000)
                if SkyLightBridge.shared.liveFrontmostPID() != winInfo.pid {
                    let targetApp = AXUIElementCreateApplication(winInfo.pid)
                    AXUIElementSetMessagingTimeout(targetApp, 0.25)
                    _ = AXUIElementSetAttributeValue(targetApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
                    usleep(30_000)
                }
            }
            guard SkyLightBridge.shared.liveFrontmostPID() == winInfo.pid else {
                releaseBatchForeground(restoreFocusAndCursor: true)
                return (false, false, false)
            }
        } else {
            let userMovedMouse: Bool = {
                guard let ref = batchFgLastWarp ?? batchFgOrigCursor, let cur = CGEvent(source: nil)?.location else { return false }
                return hypot(cur.x - ref.x, cur.y - ref.y) > 16.0
            }()
            if userMovedMouse || SkyLightBridge.shared.liveFrontmostPID() != winInfo.pid {
                releaseBatchForeground(restoreFocusAndCursor: false)
                return (false, true, false)
            }
        }
        let ok = body()
        batchFgLastWarp = CGEvent(source: nil)?.location
        usleep(30_000)
        if !holdAfter {
            releaseBatchForeground(restoreFocusAndCursor: true)
        }
        return (ok, false, false)
    }

    VirtualCursorOverlay.shared.setBatchExecuting(true)
    defer {
        releaseBatchForeground()
        releaseBatchFocus()
        releasePIDLock()
        VirtualCursorOverlay.shared.setBatchExecuting(false)
    }

    func absRect(for entry: AXElemEntry?) -> CGRect? {
        guard let e = entry else { return nil }
        return CGRect(
            x: winInfo.bounds.origin.x + e.rect.origin.x,
            y: winInfo.bounds.origin.y + e.rect.origin.y,
            width: e.rect.width,
            height: e.rect.height
        )
    }

    func appendStepLog(_ entry: [String: Any], stepIndex: Int) -> Bool {
        logs.append(entry)
        let stepOk = (entry["ok"] as? Bool) ?? false
        if !stepOk && stopOnError {
            for rem in actions.dropFirst(stepIndex + 1) {
                let remKind: String = (rem["click"] is String)
                    ? "click"
                    : (rem["type"] as? String ?? "?").lowercased()
                logs.append(["type": remKind, "ok": false, "tier": "skipped_after_failure"])
            }
            return false
        }
        return true
    }

    for (stepIdx, rawStep) in actions.enumerated() {
        var step = rawStep
        if let cid = rawStep["click"] as? String {
            step = ["type": "click", "id": cid]
        }
        let kind = (step["type"] as? String ?? "").lowercased()
        let nextKind = (stepIdx + 1 < actions.count) ? ((actions[stepIdx + 1]["type"] as? String ?? "").lowercased()) : ""
        let eid = step["id"] as? String ?? (step["element"] as? String)
        let query = step["query"] as? String
        let role = step["role"] as? String
        let nth = step["nth"] as? Int ?? 0

        if kind == "wait_ms" {
            let ms = max(10, min(5000, step["ms"] as? Int ?? 200))
            if batchFgActive {
                if ms > 1500 || !shouldHoldForegroundAfterStep(actions: actions, currentIndex: stepIdx, allowActivate: allowActivate) {
                    releaseBatchForeground()
                }
            } else if ms > 250 {
                releaseBatchFocus()
                releasePIDLock()
            } else {
                releaseSamePidMicroLeaseIfNeeded()
            }
            axFresh = false
            usleep(useconds_t(ms) * 1000)
            if !appendStepLog(["type": "wait_ms", "ms": ms, "ok": true, "tier": "timer"], stepIndex: stepIdx) { break }
            continue
        }

        if kind == "wait_text" || kind == "wait_gone" {
            releaseBatchForeground()
            releaseBatchFocus()
            releasePIDLock()
            let targetQ = (query ?? (step["text"] as? String) ?? (step["value"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if targetQ.isEmpty {
                if !appendStepLog(["type": kind, "query": "", "ok": false, "tier": "missing_query"], stepIndex: stepIdx) { break }
                continue
            }
            let rawTimeout = (step["timeout_ms"] as? NSNumber)?.intValue ?? (step["ms"] as? NSNumber)?.intValue ?? 2500
            let timeoutMs = max(100, min(8000, rawTimeout))
            let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
            let wantGone = (kind == "wait_gone")
            var satisfied = false
            var pollIter = 0
            while true {
                _ = walkAndCacheAX(winInfo: winInfo, preserveIDs: true)
                let present = AXCache.shared.lookup(windowID: winInfo.windowID, query: targetQ, role: role) != nil
                if wantGone ? !present : present {
                    satisfied = true
                    break
                }
                if Date() >= deadline { break }
                pollIter += 1
                let pollSleepUs: useconds_t = pollIter <= 3 ? (wantGone ? 60_000 : 50_000) : (pollIter <= 8 ? 110_000 : 180_000)
                usleep(pollSleepUs)
            }
            cacheDirty = false
            axFresh = true
            if !appendStepLog(["type": kind, "query": targetQ, "ok": satisfied, "tier": "ax_poll"], stepIndex: stepIdx) { break }
            continue
        }

        if kind == "wait_change" {
            releaseBatchForeground()
            releaseBatchFocus()
            releasePIDLock()
            let rawTimeout = (step["timeout_ms"] as? NSNumber)?.intValue ?? (step["ms"] as? NSNumber)?.intValue ?? 2500
            let timeoutMs = max(100, min(8000, rawTimeout))
            let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
            var baseEntries = AXCache.shared.getEntries(windowID: winInfo.windowID)
            if baseEntries.isEmpty {
                baseEntries = walkAndCacheAX(winInfo: winInfo, preserveIDs: true)
            }
            let baseSig = axSnapshotSignature(baseEntries)
            let baseTitle = AXCache.shared.getLastWalkedTitle(windowID: winInfo.windowID) ?? winInfo.title
            var changed = false
            var pollIter = 0
            while true {
                pollIter += 1
                let pollSleepUs: useconds_t = pollIter <= 3 ? 60_000 : (pollIter <= 8 ? 110_000 : 180_000)
                usleep(pollSleepUs)
                let curEntries = walkAndCacheAX(winInfo: winInfo, preserveIDs: true)
                let curTitle = AXCache.shared.getLastWalkedTitle(windowID: winInfo.windowID) ?? winInfo.title
                if curTitle != baseTitle || axSnapshotSignature(curEntries) != baseSig {
                    changed = true
                    break
                }
                if Date() >= deadline { break }
            }
            cacheDirty = false
            axFresh = true
            if !appendStepLog(["type": "wait_change", "ok": changed, "tier": "ax_poll"], stepIndex: stepIdx) { break }
            continue
        }

        let stepExplicitFG = (step["foreground"] as? Bool ?? false) && allowActivate
        let stepContinuesFG = batchFgActive && allowActivate && (stepExplicitFG || kind == "key")
        if !stepContinuesFG && kind != "wait_ms" {
            releaseBatchForeground()
        }
        if !nonMutatingKinds.contains(kind) && kind != "select_file" && !stepExplicitFG && !stepContinuesFG {
            if kind == "key" {
                let previewKey = step["value"] as? String ?? (step["key"] as? String ?? "")
                if resolveKeySpec(previewKey) == nil {
                    if !appendStepLog(["type": "key", "key": previewKey, "ok": false, "tier": "unknown_key", "detail": "key=\(previewKey)"], stepIndex: stepIdx) { break }
                    continue
                }
            }
            if !ensurePIDLock() {
                if !appendStepLog(["type": kind, "ok": false, "tier": "pid_lock_timeout"], stepIndex: stepIdx) { break }
                continue
            }
        }

        if kind == "key" {
            let keySpec = step["value"] as? String ?? (step["key"] as? String ?? "")
            let explicitFG = step["foreground"] as? Bool ?? false
            let holdMs = max(0, min(3000, (step["hold_ms"] as? NSNumber)?.intValue ?? 0))
            let lowerKey = keySpec.lowercased()
            let isCmdShortcut = lowerKey.contains("cmd+") || lowerKey.contains("command+") || lowerKey.contains("meta+")
            if resolveKeySpec(keySpec) == nil {
                if !appendStepLog(["type": "key", "key": keySpec, "ok": false, "tier": "unknown_key", "detail": "key=\(keySpec)"], stepIndex: stepIdx) { break }
                continue
            }
            if !keySpec.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                VirtualCursorOverlay.shared.showKeyBadge(spec: keySpec, winInfo: winInfo)
            }
            var ok = false
            var tier = "tier3_skylight_key"
            if (explicitFG || batchFgActive) && allowActivate {
                let holdAfter = shouldHoldForegroundAfterStep(actions: actions, currentIndex: stepIdx, allowActivate: allowActivate)
                let res = runInBatchForeground(holdAfter: holdAfter) {
                    postKeyChordBackground(winInfo: winInfo, spec: keySpec, globalHID: true, manageFocus: false, holdMs: holdMs)
                }
                ok = res.ok
                tier = res.lockTimedOut ? "hid_lock_timeout" : (res.userActiveAborted ? "aborted_user_active" : "tier4_foreground")
            } else {
                if !acquireBatchFocus() {
                    ok = false
                    tier = "yielded_user_active"
                } else {
                    ok = postKeyChordBackground(winInfo: winInfo, spec: keySpec, globalHID: false, manageFocus: false, holdMs: holdMs)
                    if !ok && allowActivate {
                        releaseBatchFocus()
                        releasePIDLock()
                        let res = runTier4ForegroundAssist(winInfo: winInfo) {
                            postKeyChordBackground(winInfo: winInfo, spec: keySpec, globalHID: true, manageFocus: false, holdMs: holdMs)
                        }
                        ok = res.ok
                        tier = res.lockTimedOut ? "hid_lock_timeout" : (res.userActiveAborted ? "aborted_user_active" : "tier4_foreground")
                    } else if isCmdShortcut && nextKind.isEmpty {
                        releaseBatchFocus()
                    }
                }
            }
            releaseSamePidMicroLeaseIfNeeded()
            if ok { cacheDirty = true; axFresh = false }
            if ok && keySpec.contains("+") && !nextKind.isEmpty && nextKind != "wait_ms" {
                let pauseUs: useconds_t = (nextKind == "wait_text" || nextKind == "wait_gone" || nextKind == "wait_change") ? 25_000 : 80_000
                usleep(pauseUs)
            }
            if !appendStepLog(["type": "key", "key": keySpec, "ok": ok, "tier": tier], stepIndex: stepIdx) { break }
            continue
        }

        if cacheDirty && (query != nil || (eid != nil && AXCache.shared.lookup(windowID: winInfo.windowID, id: eid) == nil)) {
            _ = walkAndCacheAX(winInfo: winInfo, preserveIDs: true)
            cacheDirty = false
        }

        var matched = AXCache.shared.lookup(windowID: winInfo.windowID, id: eid, query: query, role: role, nth: nth)
        let hasExplicitCoords = (step["x"] as? NSNumber != nil) && (step["y"] as? NSNumber != nil)
        let hasQuerySelector = (query != nil && !query!.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        if matched == nil && hasQuerySelector && !AXCache.shared.isFresh(windowID: winInfo.windowID, maxAge: 2.5) {
            _ = walkAndCacheAX(winInfo: winInfo, preserveIDs: true)
            cacheDirty = false
            matched = AXCache.shared.lookup(windowID: winInfo.windowID, id: eid, query: query, role: role, nth: nth)
        }

        let hasTargetSelector = (eid != nil && !eid!.isEmpty) || (query != nil && !query!.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        let requireTarget: Set<String> = ["click", "ax_action", "select"]
        let targetedKinds: Set<String> = ["click", "ax_action", "type", "set_value", "hover", "move", "select", "select_file"]
        if targetedKinds.contains(kind) && ((hasTargetSelector && matched == nil && !hasExplicitCoords) || (requireTarget.contains(kind) && matched == nil && !hasExplicitCoords)) {
            if !appendStepLog(["type": kind, "ok": false, "tier": "target_not_found"], stepIndex: stepIdx) { break }
            continue
        }

        var cachedMatchedActions: [String]? = nil
        func getMatchedActions() -> [String] {
            if let cached = cachedMatchedActions { return cached }
            let resolved = matched.map { resolvedAXActions(for: $0) } ?? []
            cachedMatchedActions = resolved
            return resolved
        }
        var liveMatchedAbsRect: CGRect? = nil
        if let m = matched, let lr = copyAXRect(m.element), lr.width > 0, lr.height > 0 {
            liveMatchedAbsRect = lr
        }
        func currentRelRect(for m: AXElemEntry) -> CGRect {
            if let lr = liveMatchedAbsRect {
                return CGRect(
                    x: lr.origin.x - winInfo.bounds.origin.x,
                    y: lr.origin.y - winInfo.bounds.origin.y,
                    width: lr.width,
                    height: lr.height
                )
            }
            return m.rect
        }
        func isOutOfViewport(_ m: AXElemEntry) -> Bool {
            let r = currentRelRect(for: m)
            return r.minX < 2 || r.minY < 2 || r.maxX > winInfo.bounds.width - 2 || r.maxY > winInfo.bounds.height - 2
        }

        var relX: Double? = (step["x"] as? NSNumber).map { $0.doubleValue * Double(invSX) }
        var relY: Double? = (step["y"] as? NSNumber).map { $0.doubleValue * Double(invSY) }
        if relX == nil || relY == nil, let m = matched {
            let r = currentRelRect(for: m)
            relX = Double(r.midX)
            relY = Double(r.midY)
        }

        if kind == "select_file" {
            axFresh = false
            let rawPath = ((step["path"] as? String) ?? (step["value"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if rawPath.isEmpty {
                if !appendStepLog(["type": "select_file", "ok": false, "tier": "missing_path"], stepIndex: stepIdx) { break }
                continue
            }
            let expanded = (rawPath as NSString).expandingTildeInPath
            let absPath = URL(fileURLWithPath: expanded).standardizedFileURL.path
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: absPath, isDirectory: &isDir), !isDir.boolValue else {
                if !appendStepLog(["type": "select_file", "path": absPath, "ok": false, "tier": "file_not_found"], stepIndex: stepIdx) { break }
                continue
            }

            func hasOpenFileSheet() -> Bool {
                let appElem = AXUIElementCreateApplication(winInfo.pid)
                AXUIElementSetMessagingTimeout(appElem, 0.35)
                let wins = collectAXWindows(appElem: appElem)
                for w in wins {
                    let sub = copyAXString(w, kAXSubroleAttribute)
                    let roleW = copyAXString(w, kAXRoleAttribute)
                    if sub == "AXDialog" || sub == "AXSystemDialog" || roleW == "AXSheet" {
                        return true
                    }
                    if let ch = copyAXAttr(w, kAXChildrenAttribute) as? [AXUIElement] {
                        for c in ch.prefix(12) {
                            if copyAXString(c, kAXRoleAttribute) == "AXSheet" {
                                return true
                            }
                        }
                    }
                }
                // Sandboxed macOS apps (Safari, Preview, TextEdit) may host NSOpenPanel in the XPC panel service
                if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
                    for raw in list {
                        let owner = (raw[kCGWindowOwnerName as String] as? String ?? "").lowercased()
                        if owner.contains("openandsavepanelservice") {
                            let alpha = raw[kCGWindowAlpha as String] as? Double ?? 1.0
                            if alpha > 0.01,
                               let bDict = raw[kCGWindowBounds as String] as? [String: Any],
                               let rect = CGRect(dictionaryRepresentation: bDict as CFDictionary),
                               rect.width >= 200, rect.height >= 120 {
                                return true
                            }
                        }
                    }
                }
                return false
            }

            // Serialize trigger click + NSOpenPanel under Level 1 HID -> Level 2 PID locks
            releaseBatchFocus()
            releasePIDLock()
            guard let sfHIDLock = ConcurrencyCoordinator.shared.acquireHIDLock(timeoutSec: 15.0) else {
                if !appendStepLog(["type": "select_file", "path": absPath, "ok": false, "tier": "hid_lock_timeout"], stepIndex: stepIdx) { break }
                continue
            }
            guard let sfPIDLock = ConcurrencyCoordinator.shared.acquirePIDLock(pid: winInfo.pid, timeoutSec: 15.0) else {
                sfHIDLock.unlock()
                if !appendStepLog(["type": "select_file", "path": absPath, "ok": false, "tier": "pid_lock_timeout"], stepIndex: stepIdx) { break }
                continue
            }
            let sfOutcome: (ok: Bool, tier: String) = {
                defer {
                    releaseBatchFocus()
                    sfPIDLock.unlock()
                    sfHIDLock.unlock()
                }
                let hadTrigger = (matched != nil || (relX != nil && relY != nil))
                var sheetDetected = hasOpenFileSheet()
                if hadTrigger {
                    var trigClicked = false
                    if let m = matched, getMatchedActions().contains("AXPress") {
                        if let rx = relX, let ry = relY {
                            let absVis = CGPoint(x: winInfo.bounds.origin.x + CGFloat(rx), y: winInfo.bounds.origin.y + CGFloat(ry))
                            VirtualCursorOverlay.shared.moveAndPerform(to: absVis, winInfo: winInfo, targetRect: absRect(for: matched), effect: .leftClick)
                        }
                        trigClicked = (AXUIElementPerformAction(m.element, "AXPress" as CFString) == .success)
                    }
                    if !trigClicked, let rx = relX, let ry = relY {
                        if !acquireBatchFocus() {
                            return (false, "yielded_user_active")
                        }
                        let absVis = CGPoint(x: winInfo.bounds.origin.x + CGFloat(rx), y: winInfo.bounds.origin.y + CGFloat(ry))
                        VirtualCursorOverlay.shared.moveAndPerform(to: absVis, winInfo: winInfo, targetRect: absRect(for: matched), effect: .leftClick)
                        if skyLightBackgroundClick(winInfo: winInfo, relPoint: CGPoint(x: rx, y: ry), manageFocus: false, sendPrimer: !windowPrimed) {
                            windowPrimed = true
                            trigClicked = true
                        }
                    }
                    let sheetDeadline = Date().addingTimeInterval(2.5)
                    usleep(280_000)
                    while Date() < sheetDeadline {
                        if hasOpenFileSheet() {
                            sheetDetected = true
                            break
                        }
                        usleep(90_000)
                    }
                    if !sheetDetected {
                        return (false, "dialog_not_opened")
                    }
                }

                releaseBatchFocus()
                var dialogClosedAfter = !sheetDetected
                let res = runTier4ForegroundAssist(winInfo: winInfo, acquireLocks: false) {
                    guard postKeyChordBackground(winInfo: winInfo, spec: "cmd+shift+g", globalHID: true, manageFocus: false) else {
                        return false
                    }
                    usleep(320_000)
                    _ = postKeyChordBackground(winInfo: winInfo, spec: "cmd+a", globalHID: true, manageFocus: false)
                    usleep(40_000)
                    _ = postKeyChordBackground(winInfo: winInfo, spec: "delete", globalHID: true, manageFocus: false)
                    usleep(40_000)
                    guard postUnicodeTextBackground(pid: winInfo.pid, windowID: winInfo.windowID, text: absPath, globalHID: true, chunkUnits: 16, interChunkUs: 3_000) else {
                        return false
                    }
                    usleep(180_000)
                    guard postKeyChordBackground(winInfo: winInfo, spec: "return", globalHID: true, manageFocus: false) else {
                        return false
                    }
                    usleep(480_000)
                    guard postKeyChordBackground(winInfo: winInfo, spec: "return", globalHID: true, manageFocus: false) else {
                        return false
                    }
                    if sheetDetected {
                        let closeDeadline = Date().addingTimeInterval(1.4)
                        var retriedConfirm = false
                        let retryAt = Date().addingTimeInterval(0.55)
                        while Date() < closeDeadline {
                            usleep(90_000)
                            if !hasOpenFileSheet() {
                                dialogClosedAfter = true
                                break
                            }
                            if !retriedConfirm && Date() >= retryAt {
                                retriedConfirm = true
                                _ = postKeyChordBackground(winInfo: winInfo, spec: "return", globalHID: true, manageFocus: false)
                            }
                        }
                        if !dialogClosedAfter {
                            // Dismiss orphaned "Go to the folder" sub-sheet and/or NSOpenPanel so the browser window is never left modal-locked
                            for _ in 0..<2 where hasOpenFileSheet() {
                                _ = postKeyChordBackground(winInfo: winInfo, spec: "escape", globalHID: true, manageFocus: false)
                                usleep(140_000)
                            }
                        }
                    } else {
                        usleep(320_000)
                    }
                    return true
                }
                let sfOk = res.ok && (!sheetDetected || dialogClosedAfter)
                let sfTier: String
                if res.lockTimedOut {
                    sfTier = "hid_lock_timeout"
                } else if res.userActiveAborted {
                    sfTier = "aborted_user_active"
                } else if !res.ok {
                    sfTier = "tier4_select_file_failed"
                } else if sheetDetected && !dialogClosedAfter {
                    sfTier = "select_file_dialog_still_open"
                } else {
                    sfTier = sheetDetected ? "tier4_select_file_verified" : "tier4_select_file"
                }
                return (sfOk, sfTier)
            }()
            if sfOutcome.ok { cacheDirty = true }
            if !appendStepLog(["type": "select_file", "path": absPath, "ok": sfOutcome.ok, "tier": sfOutcome.tier], stepIndex: stepIdx) { break }
            continue
        }

        if kind == "select" {
            let optionQ = ((step["option"] as? String) ?? (step["value"] as? String) ?? (step["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if optionQ.isEmpty {
                if !appendStepLog(["type": "select", "ok": false, "tier": "missing_option"], stepIndex: stepIdx) { break }
                continue
            }
            var targetBoxCG = absRect(for: matched)
            if let m = matched {
                let liveVal = copyAXString(m.element, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
                let liveTitle = copyAXString(m.element, kAXTitleAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
                let liveDesc = copyAXString(m.element, kAXDescriptionAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
                if liveVal.caseInsensitiveCompare(optionQ) == .orderedSame
                    || liveTitle.caseInsensitiveCompare(optionQ) == .orderedSame
                    || liveDesc.caseInsensitiveCompare(optionQ) == .orderedSame {
                    if !appendStepLog(["type": "select", "option": optionQ, "ok": true, "tier": "already_selected"], stepIndex: stepIdx) { break }
                    continue
                }
                if isOutOfViewport(m), getMatchedActions().contains("AXScrollToVisible") {
                    _ = AXUIElementPerformAction(m.element, "AXScrollToVisible" as CFString)
                    usleep(45_000)
                    if let updatedRect = copyAXRect(m.element), updatedRect.width > 0, updatedRect.height > 0 {
                        liveMatchedAbsRect = updatedRect
                        relX = Double(updatedRect.midX - winInfo.bounds.origin.x)
                        relY = Double(updatedRect.midY - winInfo.bounds.origin.y)
                        targetBoxCG = updatedRect
                    }
                }
            }
            if let rx = relX, let ry = relY {
                let absVisPt = CGPoint(x: winInfo.bounds.origin.x + CGFloat(rx), y: winInfo.bounds.origin.y + CGFloat(ry))
                VirtualCursorOverlay.shared.moveAndPerform(to: absVisPt, winInfo: winInfo, targetRect: targetBoxCG, effect: .leftClick)
            }

            let beforeOpenSig = axSnapshotSignature(AXCache.shared.getEntries(windowID: winInfo.windowID))
            var opened = false
            var openedViaAX = false
            var selectYielded = false
            if let m = matched {
                let acts = getMatchedActions()
                if !m.inWebArea && acts.contains("AXShowMenu") {
                    if !acquireBatchFocus() {
                        selectYielded = true
                    } else {
                        opened = (AXUIElementPerformAction(m.element, "AXShowMenu" as CFString) == .success)
                        openedViaAX = opened
                    }
                } else if acts.contains("AXPress") {
                    if !m.inWebArea && !acquireBatchFocus() {
                        selectYielded = true
                    } else {
                        opened = (AXUIElementPerformAction(m.element, "AXPress" as CFString) == .success)
                        openedViaAX = opened
                    }
                }
            }
            if !opened && !selectYielded, let rx = relX, let ry = relY {
                if !acquireBatchFocus() {
                    selectYielded = true
                } else {
                    let clicked = skyLightBackgroundClick(
                        winInfo: winInfo,
                        relPoint: CGPoint(x: rx, y: ry),
                        button: "left",
                        doubleClick: false,
                        modifiers: [],
                        manageFocus: false,
                        sendPrimer: !windowPrimed
                    )
                    if clicked { windowPrimed = true }
                    opened = clicked
                }
            }

            if selectYielded {
                releaseSamePidMicroLeaseIfNeeded()
                if !appendStepLog(["type": "select", "option": optionQ, "ok": false, "tier": "yielded_user_active"], stepIndex: stepIdx) { break }
                continue
            }
            if !opened {
                releaseSamePidMicroLeaseIfNeeded()
                if !appendStepLog(["type": "select", "option": optionQ, "ok": false, "tier": "select_open_failed"], stepIndex: stepIdx) { break }
                continue
            }

            let rawTimeout = (step["timeout_ms"] as? NSNumber)?.intValue ?? (step["ms"] as? NSNumber)?.intValue ?? 2000
            let timeoutMs = max(100, min(8000, rawTimeout))
            let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
            let fallbackClickAt = Date().addingTimeInterval(min(0.35, Double(timeoutMs) / 3000.0))
            var triedFallbackClick = false
            var optEntry: AXElemEntry? = nil
            while true {
                let walked = walkAndCacheAX(winInfo: winInfo, preserveIDs: true)
                if let cand = findBestSelectOption(entries: walked, optionQuery: optionQ, trigger: matched) {
                    optEntry = cand
                    break
                }
                if openedViaAX && !triedFallbackClick && Date() >= fallbackClickAt,
                   let rx = relX, let ry = relY,
                   axSnapshotSignature(walked) == beforeOpenSig {
                    triedFallbackClick = true
                    if !acquireBatchFocus() {
                        selectYielded = true
                        break
                    }
                    let clicked = skyLightBackgroundClick(
                        winInfo: winInfo,
                        relPoint: CGPoint(x: rx, y: ry),
                        button: "left",
                        doubleClick: false,
                        modifiers: [],
                        manageFocus: false,
                        sendPrimer: !windowPrimed
                    )
                    if clicked {
                        windowPrimed = true
                        openedViaAX = false
                    }
                }
                if Date() >= deadline { break }
                usleep(50_000)
            }

            if selectYielded {
                releaseSamePidMicroLeaseIfNeeded()
                if !appendStepLog(["type": "select", "option": optionQ, "ok": false, "tier": "yielded_user_active"], stepIndex: stepIdx) { break }
                continue
            }

            guard let chosen = optEntry else {
                if acquireBatchFocus() {
                    _ = postKeyChordBackground(winInfo: winInfo, spec: "escape", globalHID: false, manageFocus: false)
                }
                releaseSamePidMicroLeaseIfNeeded()
                cacheDirty = true
                axFresh = false
                if !appendStepLog(["type": "select", "option": optionQ, "ok": false, "tier": "option_not_found"], stepIndex: stepIdx) { break }
                continue
            }

            let optAbs = CGPoint(x: winInfo.bounds.origin.x + chosen.rect.midX, y: winInfo.bounds.origin.y + chosen.rect.midY)

            var clickedOpt = false
            var usedAXOpt = false
            let optActs = resolvedAXActions(for: chosen)
            if optActs.contains("AXPress") {
                if !chosen.inWebArea && !acquireBatchFocus() {
                    selectYielded = true
                } else {
                    VirtualCursorOverlay.shared.moveAndPerform(to: optAbs, winInfo: winInfo, targetRect: absRect(for: chosen), effect: .leftClick)
                    clickedOpt = (AXUIElementPerformAction(chosen.element, "AXPress" as CFString) == .success)
                    usedAXOpt = clickedOpt
                }
            }
            if !clickedOpt && !selectYielded {
                if !acquireBatchFocus() {
                    selectYielded = true
                } else {
                    VirtualCursorOverlay.shared.moveAndPerform(to: optAbs, winInfo: winInfo, targetRect: absRect(for: chosen), effect: .leftClick)
                    let c = skyLightBackgroundClick(
                        winInfo: winInfo,
                        relPoint: CGPoint(x: chosen.rect.midX, y: chosen.rect.midY),
                        button: "left",
                        doubleClick: false,
                        modifiers: [],
                        manageFocus: false,
                        sendPrimer: !windowPrimed
                    )
                    if c { windowPrimed = true }
                    clickedOpt = c
                }
            }

            if selectYielded {
                releaseSamePidMicroLeaseIfNeeded()
                if !appendStepLog(["type": "select", "option": optionQ, "ok": false, "tier": "yielded_user_active"], stepIndex: stepIdx) { break }
                continue
            }

            let selOk = clickedOpt
            var selTier = (openedViaAX && usedAXOpt) ? "tier1_select" : "tier3_select"
            var usedPostWalkFresh = false
            if clickedOpt {
                usleep(35_000)
                let afterVal = matched.map { copyAXString($0.element, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
                let afterTitle = matched.map { copyAXString($0.element, kAXTitleAttribute).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
                let afterDesc = matched.map { copyAXString($0.element, kAXDescriptionAttribute).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
                let matchedUpdated = afterVal.caseInsensitiveCompare(optionQ) == .orderedSame
                    || afterTitle.caseInsensitiveCompare(optionQ) == .orderedSame
                    || afterDesc.caseInsensitiveCompare(optionQ) == .orderedSame
                if matchedUpdated {
                    selTier = (openedViaAX && usedAXOpt) ? "tier1_select_verified" : "tier3_select_verified"
                } else {
                    var postWalk = walkAndCacheAX(winInfo: winInfo, preserveIDs: true)
                    if findBestSelectOption(entries: postWalk, optionQuery: optionQ, trigger: matched) == nil {
                        selTier = (openedViaAX && usedAXOpt) ? "tier1_select_verified" : "tier3_select_verified"
                        usedPostWalkFresh = true
                    } else if usedAXOpt && acquireBatchFocus() {
                        let c = skyLightBackgroundClick(
                            winInfo: winInfo,
                            relPoint: CGPoint(x: chosen.rect.midX, y: chosen.rect.midY),
                            button: "left",
                            doubleClick: false,
                            modifiers: [],
                            manageFocus: false,
                            sendPrimer: !windowPrimed
                        )
                        if c {
                            windowPrimed = true
                            usedAXOpt = false
                            usleep(35_000)
                            let reVal = matched.map { copyAXString($0.element, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
                            let reTitle = matched.map { copyAXString($0.element, kAXTitleAttribute).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
                            let reDesc = matched.map { copyAXString($0.element, kAXDescriptionAttribute).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
                            let reUpdated = reVal.caseInsensitiveCompare(optionQ) == .orderedSame
                                || reTitle.caseInsensitiveCompare(optionQ) == .orderedSame
                                || reDesc.caseInsensitiveCompare(optionQ) == .orderedSame
                            if reUpdated {
                                selTier = "tier3_select_verified"
                            } else {
                                postWalk = walkAndCacheAX(winInfo: winInfo, preserveIDs: true)
                                if findBestSelectOption(entries: postWalk, optionQuery: optionQ, trigger: matched) == nil {
                                    selTier = "tier3_select_verified"
                                    usedPostWalkFresh = true
                                }
                            }
                        }
                    }
                }
            }
            releaseSamePidMicroLeaseIfNeeded()
            if usedPostWalkFresh {
                cacheDirty = false
                axFresh = true
            } else {
                cacheDirty = true
                axFresh = false
            }
            if !appendStepLog(["type": "select", "option": optionQ, "ok": selOk, "tier": selTier], stepIndex: stepIdx) { break }
            continue
        }

        if kind == "hover" || kind == "move" {
            axFresh = false
            let explicitFG = step["foreground"] as? Bool ?? false
            let rx = relX ?? Double(winInfo.bounds.width * 0.5)
            let ry = relY ?? Double(winInfo.bounds.height * 0.5)
            let absPt = CGPoint(x: winInfo.bounds.origin.x + CGFloat(rx), y: winInfo.bounds.origin.y + CGFloat(ry))
            VirtualCursorOverlay.shared.moveAndPerform(to: absPt, winInfo: winInfo, targetRect: absRect(for: matched), effect: .move)
            if explicitFG && allowActivate {
                releaseBatchFocus()
                releasePIDLock()
                let fgRes = runTier4ForegroundAssist(winInfo: winInfo) {
                    CGWarpMouseCursorPosition(absPt)
                    return postMouseEventHID(type: .mouseMoved, button: .left, absPoint: absPt)
                }
                let tier = fgRes.lockTimedOut ? "hid_lock_timeout" : (fgRes.userActiveAborted ? "aborted_user_active" : "tier4_foreground_hover")
                if !appendStepLog(["type": kind, "ok": fgRes.ok, "tier": tier], stepIndex: stepIdx) { break }
            } else {
                let res = skyLightBackgroundHover(winInfo: winInfo, relPoint: CGPoint(x: rx, y: ry), matchedElem: matched?.element)
                if !appendStepLog(["type": kind, "ok": res.ok, "tier": res.tier], stepIndex: stepIdx) { break }
            }
            continue
        }

        if kind == "click" || kind == "ax_action" {
            let buttonStr = (step["button"] as? String ?? "left").lowercased()
            let doubleClick = step["double"] as? Bool ?? false
            let explicitFG = step["foreground"] as? Bool ?? false
            let modifiers = parseModifiersFromStep(step)
            let hasModifiers = !modifiers.isEmpty
            let isVisualCanvas = AXCache.shared.getEntries(windowID: winInfo.windowID).count < 3
            let isCoordinateCanvasClick = isVisualCanvas || (matched == nil && hasExplicitCoords)
            var ok = false
            var tier = "none"
            var cursorShown = false
            func showClickCursor() {
                guard !cursorShown, let rx = relX, let ry = relY else { return }
                cursorShown = true
                let absVisPt = CGPoint(x: winInfo.bounds.origin.x + CGFloat(rx), y: winInfo.bounds.origin.y + CGFloat(ry))
                let clickEff: CursorActionEffect = (buttonStr == "right") ? .rightClick : (doubleClick ? .doubleClick : .leftClick)
                VirtualCursorOverlay.shared.moveAndPerform(to: absVisPt, winInfo: winInfo, targetRect: liveMatchedAbsRect ?? absRect(for: matched), effect: clickEff)
            }

            if kind == "click", !explicitFG, !hasModifiers, buttonStr == "left", !doubleClick, let m = matched, m.isTab {
                let liveSel = copyAXBool(m.element, kAXSelectedAttribute) ?? m.selected
                let liveVal = copyAXString(m.element, kAXValueAttribute)
                if liveSel || liveVal == "1" {
                    ok = true
                    tier = "already_selected"
                }
            }

            if !ok, buttonStr == "right", !explicitFG, let m = matched, getMatchedActions().contains("AXShowMenu") {
                if !acquireBatchFocus() {
                    ok = false
                    tier = "yielded_user_active"
                } else {
                    showClickCursor()
                    let err = AXUIElementPerformAction(m.element, "AXShowMenu" as CFString)
                    if err == .success {
                        ok = true
                        tier = "tier1_ax_menu"
                    }
                }
            }

            // Tier 1: Cached AXUIElement handle -> AXScrollToVisible + verified AXPress / AXSelected
            if !ok, tier != "yielded_user_active", !explicitFG, !hasModifiers, let m = matched, buttonStr == "left", !doubleClick {
                if isOutOfViewport(m), getMatchedActions().contains("AXScrollToVisible") {
                    _ = AXUIElementPerformAction(m.element, "AXScrollToVisible" as CFString)
                    usleep(45_000)
                    if let updatedRect = copyAXRect(m.element), updatedRect.width > 0, updatedRect.height > 0 {
                        liveMatchedAbsRect = updatedRect
                        relX = Double(updatedRect.midX - winInfo.bounds.origin.x)
                        relY = Double(updatedRect.midY - winInfo.bounds.origin.y)
                    }
                }
                let actName = (step["action"] as? String) ?? "AXPress"
                // Chromium AXPress on web text inputs succeeds without granting DOM keyboard focus; route clicks on web inputs through real SkyLight click + AXFocused.
                let skipAXForWebInput = (kind == "click") && m.inWebArea && isTextInputRole(m.role)
                let shouldTryAX = !skipAXForWebInput && ((kind == "ax_action") || getMatchedActions().contains(actName))
                if shouldTryAX {
                    let checkToggle = (isToggleOrTabRole(m.role) || m.isTab) && kind == "click"
                    let beforeWinTitle = checkToggle ? (freshAXWindowTitle(winInfo: winInfo) ?? winInfo.title) : winInfo.title
                    let beforeVal = checkToggle ? copyAXString(m.element, kAXValueAttribute) : ""
                    let beforeSel = checkToggle ? (copyAXBool(m.element, kAXSelectedAttribute) ?? m.selected) : m.selected
                    if !m.inWebArea && !acquireBatchFocus() {
                        ok = false
                        tier = "yielded_user_active"
                    } else {
                        showClickCursor()
                        let err = AXUIElementPerformAction(m.element, actName as CFString)
                        if err == .success {
                            if checkToggle {
                                if verifyToggleOrTabChanged(element: m.element, role: m.role, winInfo: winInfo, beforeVal: beforeVal, beforeSel: beforeSel, beforeTitle: beforeWinTitle, timeoutMs: toggleOrTabVerifyTimeoutMs(isTab: m.isTab, isTier1AX: true)) {
                                    ok = true
                                    tier = "tier1_ax_verified"
                                }
                            } else {
                                ok = true
                                tier = "tier1_ax_cached"
                            }
                        }
                    }
                }
                if !ok && tier != "yielded_user_active" && kind == "click" && (m.role == "AXRow" || m.role == "AXCell" || m.role == "AXImage" || m.role == "AXListItem" || (!m.inWebArea && (m.role == "AXStaticText" || m.role == "AXTextField"))) {
                    showClickCursor()
                    if selectAXContainerIfSupported(m.element) {
                        ok = true
                        tier = "tier1_ax_select"
                    }
                }
            }

            // Tier 2: Coordinate Hit-Test via AXUIElementCopyElementAtPosition (non-web elements advertising AXPress)
            if !ok, tier != "yielded_user_active", !explicitFG, !hasModifiers, matched == nil, let rx = relX, let ry = relY, buttonStr == "left", !doubleClick {
                showClickCursor()
                let absX = winInfo.bounds.origin.x + CGFloat(rx)
                let absY = winInfo.bounds.origin.y + CGFloat(ry)
                let ht = performAXHitTestPress(winInfo: winInfo, absX: absX, absY: absY, actionName: (step["action"] as? String) ?? "AXPress")
                if ht.ok {
                    ok = true
                    tier = ht.tier
                }
            }

            // Tier 3: SkyLight Background Click (reuses batch focus lease + first Chromium primer)
            if !ok, tier != "yielded_user_active", !explicitFG, let rx = relX, let ry = relY {
                let isToggle = matched.map { isToggleOrTabRole($0.role) || $0.isTab } ?? false
                let beforeTitle = isToggle ? (freshAXWindowTitle(winInfo: winInfo) ?? winInfo.title) : winInfo.title
                let beforeVal = (isToggle ? matched.map { copyAXString($0.element, kAXValueAttribute) } : nil) ?? ""
                let beforeSel = (isToggle ? matched.map { copyAXBool($0.element, kAXSelectedAttribute) ?? $0.selected } : nil) ?? false
                let beforeHash = (allowActivate && isCoordinateCanvasClick) ? CaptureManager.shared.quickRoiSignature(windowID: winInfo.windowID, expectedSize: winInfo.bounds.size) : nil

                if !acquireBatchFocus() {
                    ok = false
                    tier = "yielded_user_active"
                } else {
                    showClickCursor()
                    let relPt = CGPoint(x: rx, y: ry)
                    let dispatched = skyLightBackgroundClick(
                        winInfo: winInfo,
                        relPoint: relPt,
                        button: buttonStr,
                        doubleClick: doubleClick,
                        modifiers: modifiers,
                        manageFocus: false,
                        sendPrimer: !windowPrimed
                    )
                    if dispatched && buttonStr == "left" {
                        windowPrimed = true
                        if let m = matched, isTextInputRole(m.role) {
                            AXUIElementSetAttributeValue(m.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                        }
                    }

                    if dispatched {
                        if let m = matched, isToggle {
                            let verified = verifyToggleOrTabChanged(element: m.element, role: m.role, winInfo: winInfo, beforeVal: beforeVal, beforeSel: beforeSel, beforeTitle: beforeTitle, timeoutMs: toggleOrTabVerifyTimeoutMs(isTab: m.isTab, isTier1AX: false))
                            ok = verified
                            tier = verified ? "tier3_skylight_bg_verified" : "tier3_skylight_unverified"
                        } else {
                            ok = true
                            tier = "tier3_skylight_bg"
                        }

                        // Tier 4 foreground HID fallback for canvas/games or coordinate-only canvas clicks where visual signature did not change
                        if allowActivate, isCoordinateCanvasClick, let bh = beforeHash {
                            usleep(85_000)
                            if let ah = CaptureManager.shared.quickRoiSignature(windowID: winInfo.windowID, expectedSize: winInfo.bounds.size), ah == bh {
                                releaseBatchFocus()
                                releasePIDLock()
                                let absPt = CGPoint(x: winInfo.bounds.origin.x + CGFloat(rx), y: winInfo.bounds.origin.y + CGFloat(ry))
                                let spec = mouseButtonParams(buttonStr)
                                let pairs = (doubleClick && spec.btn == .left) ? 2 : 1
                                let res = runTier4ForegroundAssist(winInfo: winInfo) {
                                    CGWarpMouseCursorPosition(absPt)
                                    for pairIdx in 1...pairs {
                                        let d = postMouseEventHID(type: spec.down, button: spec.btn, absPoint: absPt, clickState: Int64(pairIdx), flags: modifiers)
                                        usleep(24_000)
                                        let u = postMouseEventHID(type: spec.up, button: spec.btn, absPoint: absPt, clickState: Int64(pairIdx), flags: modifiers)
                                        if !(d && u) { return false }
                                        if pairIdx < pairs { usleep(55_000) }
                                    }
                                    return true
                                }
                                if res.lockTimedOut {
                                    tier = "hid_lock_timeout"
                                    ok = false
                                } else if res.userActiveAborted {
                                    tier = "aborted_user_active"
                                    ok = false
                                } else if res.ok {
                                    ok = true
                                    tier = "tier4_foreground_canvas"
                                }
                            }
                        }
                    }
                }
            } else if explicitFG && allowActivate, let rx = relX, let ry = relY {
                showClickCursor()
                let absPt = CGPoint(x: winInfo.bounds.origin.x + CGFloat(rx), y: winInfo.bounds.origin.y + CGFloat(ry))
                let spec = mouseButtonParams(buttonStr)
                let pairs = (doubleClick && spec.btn == .left) ? 2 : 1
                let holdAfter = shouldHoldForegroundAfterStep(actions: actions, currentIndex: stepIdx, allowActivate: allowActivate)
                let res = runInBatchForeground(holdAfter: holdAfter) {
                    CGWarpMouseCursorPosition(absPt)
                    for pairIdx in 1...pairs {
                        let d = postMouseEventHID(type: spec.down, button: spec.btn, absPoint: absPt, clickState: Int64(pairIdx), flags: modifiers)
                        usleep(24_000)
                        let u = postMouseEventHID(type: spec.up, button: spec.btn, absPoint: absPt, clickState: Int64(pairIdx), flags: modifiers)
                        if !(d && u) { return false }
                        if pairIdx < pairs { usleep(55_000) }
                    }
                    return true
                }
                ok = res.ok
                tier = res.lockTimedOut ? "hid_lock_timeout" : (res.userActiveAborted ? "aborted_user_active" : "tier4_foreground")
            }

            releaseSamePidMicroLeaseIfNeeded()
            if ok && tier != "already_selected" { cacheDirty = true; axFresh = false }
            if ok && tier != "already_selected" && !nextKind.isEmpty && nextKind != "wait_ms" {
                let pauseUs: useconds_t = (nextKind == "wait_text" || nextKind == "wait_gone" || nextKind == "wait_change") ? 25_000 : 70_000
                usleep(pauseUs)
            }
            if !appendStepLog(["type": kind, "ok": ok, "tier": tier], stepIndex: stepIdx) { break }
            continue
        }

        if kind == "type" || kind == "set_value" {
            let textVal = step["value"] as? String ?? (step["text"] as? String ?? "")
            let submit = step["submit"] as? Bool ?? false
            let shouldAppend = step["append"] as? Bool ?? false
            let shouldClear = step["clear"] as? Bool ?? !shouldAppend
            let explicitFG = step["foreground"] as? Bool ?? false
            let shiftEnterNewlines = step["shift_enter_newlines"] as? Bool ?? false
            var ok = false
            var tier = "none"
            var stepDetail: String? = nil

            var typeTargetBox = liveMatchedAbsRect ?? absRect(for: matched)
            if let m = matched, isOutOfViewport(m), getMatchedActions().contains("AXScrollToVisible") {
                _ = AXUIElementPerformAction(m.element, "AXScrollToVisible" as CFString)
                usleep(45_000)
                if let updatedRect = copyAXRect(m.element), updatedRect.width > 0, updatedRect.height > 0 {
                    liveMatchedAbsRect = updatedRect
                    relX = Double(updatedRect.midX - winInfo.bounds.origin.x)
                    relY = Double(updatedRect.midY - winInfo.bounds.origin.y)
                    typeTargetBox = updatedRect
                }
            }

            func runExplicitForegroundType() {
                if let rx = relX, let ry = relY {
                    let absVisPt = CGPoint(x: winInfo.bounds.origin.x + CGFloat(rx), y: winInfo.bounds.origin.y + CGFloat(ry))
                    VirtualCursorOverlay.shared.moveAndPerform(to: absVisPt, winInfo: winInfo, targetRect: typeTargetBox, effect: .leftClick, fastInBatch: true)
                }
                let holdAfter = shouldHoldForegroundAfterStep(actions: actions, currentIndex: stepIdx, allowActivate: allowActivate)
                let res = runInBatchForeground(holdAfter: holdAfter) {
                    if let rx = relX, let ry = relY {
                        let absPt = CGPoint(x: winInfo.bounds.origin.x + CGFloat(rx), y: winInfo.bounds.origin.y + CGFloat(ry))
                        CGWarpMouseCursorPosition(absPt)
                        _ = postMouseEventHID(type: .leftMouseDown, button: .left, absPoint: absPt)
                        usleep(20_000)
                        _ = postMouseEventHID(type: .leftMouseUp, button: .left, absPoint: absPt)
                        usleep(55_000)
                    }
                    if shouldClear {
                        _ = postKeyChordBackground(winInfo: winInfo, spec: "cmd+a", globalHID: true, manageFocus: false)
                        usleep(55_000)
                        _ = postKeyChordBackground(winInfo: winInfo, spec: "delete", globalHID: true, manageFocus: false)
                        usleep(45_000)
                    }
                    let typed = postUnicodeTextBackground(pid: winInfo.pid, windowID: winInfo.windowID, text: textVal, globalHID: true, shiftEnterNewlines: shiftEnterNewlines)
                    if typed && submit {
                        usleep(65_000)
                        _ = postKeyChordBackground(winInfo: winInfo, spec: "return", globalHID: true, manageFocus: false)
                    }
                    return typed
                }
                ok = res.ok
                tier = res.lockTimedOut ? "hid_lock_timeout" : (res.userActiveAborted ? "aborted_user_active" : "tier4_foreground_type")
                if ok { stepDetail = nil }
            }

            if explicitFG && allowActivate {
                runExplicitForegroundType()
            }

            let beforeVal = (!ok ? matched.map { copyAXString($0.element, kAXValueAttribute) } : nil) ?? ""
            // Never bypass real keystrokes with direct AXValue assignment on web inputs (breaks React/Angular controlled state), even when another window of the same browser is key
            let allowDirectAXSet = !explicitFG && shouldClear && !(shiftEnterNewlines && textVal.contains("\n")) && ((kind == "set_value") || (matched?.inWebArea == false))
            if !ok && allowDirectAXSet && !shouldAppend, let m = matched {
                AXUIElementSetAttributeValue(m.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                var settable: DarwinBoolean = false
                let canSet = AXUIElementIsAttributeSettable(m.element, kAXValueAttribute as CFString, &settable) == .success && settable.boolValue
                if canSet && AXUIElementSetAttributeValue(m.element, kAXValueAttribute as CFString, textVal as CFString) == .success {
                    for _ in 0..<8 {
                        let readback = copyAXString(m.element, kAXValueAttribute)
                        if textValueMatches(readback: readback, expected: textVal, appended: false)
                            || (m.subrole == "AXSecureTextField" && !readback.isEmpty) {
                            ok = true
                            tier = "tier1_ax_set_value"
                            break
                        }
                        usleep(12_000)
                    }
                    if ok, let rx = relX, let ry = relY {
                        let absVisPt = CGPoint(x: winInfo.bounds.origin.x + CGFloat(rx), y: winInfo.bounds.origin.y + CGFloat(ry))
                        VirtualCursorOverlay.shared.moveAndPerform(to: absVisPt, winInfo: winInfo, targetRect: typeTargetBox, effect: .leftClick, fastInBatch: true)
                    }
                    if ok && submit {
                        usleep(40_000)
                        if acquireBatchFocus() {
                            _ = postKeyChordBackground(winInfo: winInfo, spec: "return", globalHID: false, manageFocus: false)
                        } else {
                            ok = false
                            tier = "yielded_user_active"
                        }
                    }
                }
            }

            if !ok && !explicitFG {
                let beforeTitle = submit ? (freshAXWindowTitle(winInfo: winInfo) ?? winInfo.title) : winInfo.title
                if !acquireBatchFocus() {
                    ok = false
                    tier = "yielded_user_active"
                } else {
                    if let rx = relX, let ry = relY {
                        let absVisPt = CGPoint(x: winInfo.bounds.origin.x + CGFloat(rx), y: winInfo.bounds.origin.y + CGFloat(ry))
                        let fastType = (nextKind == "type" || nextKind == "set_value") || (stepIdx > 0)
                        VirtualCursorOverlay.shared.moveAndPerform(to: absVisPt, winInfo: winInfo, targetRect: typeTargetBox, effect: .leftClick, fastInBatch: fastType)
                    }
                    func focusTargetField(refreshRect: Bool) -> Bool {
                        if refreshRect, let m = matched, let lr = copyAXRect(m.element), lr.width > 0, lr.height > 0 {
                            liveMatchedAbsRect = lr
                            relX = Double(lr.midX - winInfo.bounds.origin.x)
                            relY = Double(lr.midY - winInfo.bounds.origin.y)
                        }
                        if let rx = relX, let ry = relY {
                            let clicked = skyLightBackgroundClick(
                                winInfo: winInfo,
                                relPoint: CGPoint(x: rx, y: ry),
                                button: "left",
                                doubleClick: false,
                                modifiers: [],
                                manageFocus: false,
                                sendPrimer: !windowPrimed
                            )
                            if clicked { windowPrimed = true }
                        }
                        guard let m = matched else {
                            usleep(20_000)
                            return true
                        }
                        AXUIElementSetAttributeValue(m.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                        for _ in 0..<7 {
                            if copyAXBool(m.element, kAXFocusedAttribute) == true {
                                return true
                            }
                            usleep(10_000)
                        }
                        // Second attempt: refresh rect in case layout shifted, AXPress if web, re-click, and re-assert focus
                        if m.inWebArea && getMatchedActions().contains("AXPress") {
                            _ = AXUIElementPerformAction(m.element, "AXPress" as CFString)
                        }
                        if let lr = copyAXRect(m.element), lr.width > 0, lr.height > 0 {
                            liveMatchedAbsRect = lr
                            relX = Double(lr.midX - winInfo.bounds.origin.x)
                            relY = Double(lr.midY - winInfo.bounds.origin.y)
                        }
                        if let rx = relX, let ry = relY {
                            _ = skyLightBackgroundClick(
                                winInfo: winInfo,
                                relPoint: CGPoint(x: rx, y: ry),
                                button: "left",
                                doubleClick: false,
                                modifiers: [],
                                manageFocus: false,
                                sendPrimer: false
                            )
                        }
                        AXUIElementSetAttributeValue(m.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                        for _ in 0..<6 {
                            if copyAXBool(m.element, kAXFocusedAttribute) == true {
                                return true
                            }
                            usleep(10_000)
                        }
                        return copyAXBool(m.element, kAXFocusedAttribute) == true
                    }

                    func clearTargetField(focusConfirmed: Bool) -> Bool {
                        guard shouldClear else { return true }
                        if let m = matched {
                            let curVal = copyAXString(m.element, kAXValueAttribute)
                            if curVal.isEmpty { return true }
                            // Never fire cmd+a on a matched element whose focus is not confirmed (prevents whole-page selection).
                            guard focusConfirmed else { return false }
                            // Step A: Element-scoped AX range selection (cannot leak selection to the rest of the page).
                            if selectAllWithinAXElement(m.element, utf16Length: curVal.utf16.count) {
                                usleep(14_000)
                                _ = postKeyChordBackground(winInfo: winInfo, spec: "delete", globalHID: false, manageFocus: false)
                                for _ in 0..<10 {
                                    if copyAXString(m.element, kAXValueAttribute).isEmpty {
                                        return true
                                    }
                                    usleep(10_000)
                                }
                            }
                            // Step B: Confirmed-focus cmd+a + delete with synchronized clear wait before typing.
                            _ = postKeyChordBackground(winInfo: winInfo, spec: "cmd+a", globalHID: false, manageFocus: false)
                            usleep(55_000)
                            _ = postKeyChordBackground(winInfo: winInfo, spec: "delete", globalHID: false, manageFocus: false)
                            for _ in 0..<16 {
                                if copyAXString(m.element, kAXValueAttribute).isEmpty {
                                    return true
                                }
                                usleep(10_000)
                            }
                            // Extra settle so any late Chromium delete finishes before typing begins.
                            usleep(35_000)
                            return true
                        }
                        if relX != nil {
                            _ = postKeyChordBackground(winInfo: winInfo, spec: "cmd+a", globalHID: false, manageFocus: false)
                            usleep(55_000)
                            _ = postKeyChordBackground(winInfo: winInfo, spec: "delete", globalHID: false, manageFocus: false)
                            usleep(45_000)
                        }
                        return true
                    }

                    func verifyReadback(m: AXElemEntry, expected: String, maxWaitMs: Int) -> (verified: Bool, afterVal: String, nowFocused: Bool) {
                        let polls = max(4, maxWaitMs / 12)
                        var lastVal = ""
                        var seenFocus = false
                        for _ in 0..<polls {
                            lastVal = copyAXString(m.element, kAXValueAttribute)
                            seenFocus = (copyAXBool(m.element, kAXFocusedAttribute) ?? false) || seenFocus
                            if m.subrole == "AXSecureTextField" {
                                if seenFocus && (expected.isEmpty || !lastVal.isEmpty) {
                                    return (true, lastVal, seenFocus)
                                }
                            } else if textValueMatches(readback: lastVal, expected: expected, appended: shouldAppend) {
                                return (true, lastVal, seenFocus)
                            }
                            usleep(12_000)
                        }
                        return (false, lastVal, seenFocus)
                    }

                    let focusConfirmed = focusTargetField(refreshRect: false)
                    let curVal = matched.map { copyAXString($0.element, kAXValueAttribute) } ?? beforeVal
                    var didType = false
                    var alreadyUpdated = false
                    var preSubmitVerified = false
                    if !textVal.isEmpty && !shouldAppend && textValueMatches(readback: curVal, expected: textVal, appended: false) && curVal != beforeVal {
                        didType = true
                        alreadyUpdated = true
                    } else if matched != nil && !focusConfirmed && shouldClear && !curVal.isEmpty {
                        ok = false
                        tier = "tier3_focus_failed"
                        stepDetail = "field_not_focused"
                    } else {
                        let cleared = clearTargetField(focusConfirmed: focusConfirmed)
                        if !cleared {
                            ok = false
                            tier = "tier3_focus_failed"
                            stepDetail = "clear_refused_unfocused"
                        } else {
                            didType = postUnicodeTextBackground(pid: winInfo.pid, windowID: winInfo.windowID, text: textVal, globalHID: false, shiftEnterNewlines: shiftEnterNewlines)
                            if didType && submit, let m = matched {
                                // Verify readback BEFORE pressing Return so inline omnibox autocomplete is stripped instead of navigating to the wrong URL, and post-Return redirects never cause false failures
                                let preWaitMs = textVal.count > 200 ? 320 : 160
                                let preCheck = verifyReadback(m: m, expected: textVal, maxWaitMs: preWaitMs)
                                let isLikelyOmnibox = !m.inWebArea || (m.rect.minY < 110 && isTextInputRole(m.role)) || textVal.lowercased().hasPrefix("http://") || textVal.lowercased().hasPrefix("https://")
                                if preCheck.verified {
                                    preSubmitVerified = true
                                } else if isLikelyOmnibox && !shouldAppend && !textVal.isEmpty {
                                    let expLow = textVal.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                                    let actLow = preCheck.afterVal.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                                    if actLow.count > expLow.count && actLow.hasPrefix(expLow) {
                                        // Delete the browser's highlighted inline-autocomplete suffix before hitting Return
                                        _ = postKeyChordBackground(winInfo: winInfo, spec: "delete", globalHID: false, manageFocus: false)
                                        usleep(28_000)
                                        let postStrip = verifyReadback(m: m, expected: textVal, maxWaitMs: 120)
                                        if postStrip.verified {
                                            preSubmitVerified = true
                                        }
                                    }
                                }
                                if !preSubmitVerified && !shouldAppend && m.subrole != "AXSecureTextField" {
                                    let retryFocused = focusTargetField(refreshRect: true)
                                    if retryFocused && clearTargetField(focusConfirmed: true) {
                                        let retyped = postUnicodeTextBackground(
                                            pid: winInfo.pid,
                                            windowID: winInfo.windowID,
                                            text: textVal,
                                            globalHID: false,
                                            chunkUnits: 8,
                                            interChunkUs: 10_000,
                                            shiftEnterNewlines: shiftEnterNewlines
                                        )
                                        if retyped {
                                            usleep(30_000)
                                            let retryCheck = verifyReadback(m: m, expected: textVal, maxWaitMs: 180)
                                            if retryCheck.verified {
                                                preSubmitVerified = true
                                            } else if isLikelyOmnibox {
                                                let expLow = textVal.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                                                let actLow = retryCheck.afterVal.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                                                if actLow.count > expLow.count && actLow.hasPrefix(expLow) {
                                                    _ = postKeyChordBackground(winInfo: winInfo, spec: "delete", globalHID: false, manageFocus: false)
                                                    usleep(28_000)
                                                    preSubmitVerified = verifyReadback(m: m, expected: textVal, maxWaitMs: 120).verified
                                                }
                                            }
                                        }
                                    }
                                }
                                usleep(35_000)
                                _ = postKeyChordBackground(winInfo: winInfo, spec: "return", globalHID: false, manageFocus: false)
                            } else if didType && submit {
                                usleep(45_000)
                                _ = postKeyChordBackground(winInfo: winInfo, spec: "return", globalHID: false, manageFocus: false)
                            }
                            if didType {
                                usleep(textVal.count > 200 ? 28_000 : (nextKind == "type" ? 10_000 : 16_000))
                            }
                        }
                    }

                    if alreadyUpdated {
                        if submit {
                            usleep(35_000)
                            _ = postKeyChordBackground(winInfo: winInfo, spec: "return", globalHID: false, manageFocus: false)
                        }
                        ok = true
                        tier = "tier1_ax_set_value_async"
                    } else if didType {
                        if preSubmitVerified {
                            ok = true
                            tier = "tier3_skylight_type_verified"
                        } else if let m = matched {
                            let waitBudgetMs = textVal.count > 200 ? 400 : 180
                            var check = verifyReadback(m: m, expected: textVal, maxWaitMs: waitBudgetMs)
                            // One clean automatic retry with gentler chunk pacing if text was truncated or missed.
                            if !check.verified && !submit && !shouldAppend && m.subrole != "AXSecureTextField" {
                                let retryFocused = focusTargetField(refreshRect: true)
                                if retryFocused && clearTargetField(focusConfirmed: true) {
                                    let retyped = postUnicodeTextBackground(
                                        pid: winInfo.pid,
                                        windowID: winInfo.windowID,
                                        text: textVal,
                                        globalHID: false,
                                        chunkUnits: 8,
                                        interChunkUs: 10_000,
                                        shiftEnterNewlines: shiftEnterNewlines
                                    )
                                    if retyped {
                                        usleep(35_000)
                                        check = verifyReadback(m: m, expected: textVal, maxWaitMs: textVal.count > 200 ? 420 : 200)
                                    }
                                }
                            }
                            if check.verified {
                                ok = true
                                tier = "tier3_skylight_type_verified"
                            } else if submit {
                                let nowTitle = freshAXWindowTitle(winInfo: winInfo) ?? beforeTitle
                                if !titlesMatchForTabGuard(beforeTitle, nowTitle) || check.nowFocused {
                                    ok = true
                                    tier = "tier3_skylight_type"
                                } else {
                                    ok = false
                                    tier = "tier3_type_unverified"
                                    stepDetail = "expected_len=\(textVal.count) actual_len=\(check.afterVal.count)"
                                }
                            } else {
                                ok = false
                                let trimmedAfter = check.afterVal.trimmingCharacters(in: .whitespacesAndNewlines)
                                tier = (!trimmedAfter.isEmpty && check.afterVal != beforeVal) ? "tier3_type_truncated" : "tier3_type_unverified"
                                stepDetail = "expected_len=\(textVal.count) actual_len=\(check.afterVal.count)"
                            }
                        } else {
                            ok = true
                            tier = "tier3_skylight_type"
                        }
                    }
                }
            }

            releaseSamePidMicroLeaseIfNeeded()
            if ok { cacheDirty = true; axFresh = false }
            if ok && !nextKind.isEmpty && nextKind != "wait_ms" && !(tier == "tier3_skylight_type_verified" && (nextKind == "type" || nextKind == "set_value")) {
                let pauseUs: useconds_t = (nextKind == "type" || nextKind == "set_value")
                    ? 12_000
                    : ((nextKind == "wait_text" || nextKind == "wait_gone" || nextKind == "wait_change") ? 20_000 : 35_000)
                usleep(pauseUs)
            }
            var logEntry: [String: Any] = ["type": kind, "ok": ok, "tier": tier]
            if let d = stepDetail, !d.isEmpty {
                logEntry["detail"] = d
            }
            if !appendStepLog(logEntry, stepIndex: stepIdx) { break }
            continue
        }

        if kind == "scroll" {
            let dir = (step["direction"] as? String ?? "").lowercased()
            let amount = max(1, min(30, (step["amount"] as? NSNumber)?.intValue ?? 3))
            let explicitFG = step["foreground"] as? Bool ?? false
            var dy = Int32((step["delta"] as? NSNumber)?.intValue ?? (step["dy"] as? NSNumber)?.intValue ?? 0)
            var dx = Int32((step["dx"] as? NSNumber)?.intValue ?? 0)
            if dy == 0 && dx == 0 {
                switch dir {
                case "up": dy = Int32(amount * 2)
                case "down": dy = -Int32(amount * 2)
                case "left": dx = Int32(amount * 2)
                case "right": dx = -Int32(amount * 2)
                default: dy = -5
                }
            }

            let rx = relX ?? Double(winInfo.bounds.width * 0.5)
            let ry = relY ?? Double(winInfo.bounds.height * 0.5)
            let relPt = CGPoint(x: rx, y: ry)
            let absPt = CGPoint(x: winInfo.bounds.origin.x + CGFloat(rx), y: winInfo.bounds.origin.y + CGFloat(ry))

            var ok = false
            var tier = "tier3_skylight_scroll"

            if explicitFG && allowActivate {
                VirtualCursorOverlay.shared.moveAndPerform(to: absPt, winInfo: winInfo, targetRect: nil, effect: .scroll(dx: dx, dy: dy))
                releaseBatchFocus()
                releasePIDLock()
                let res = runTier4ForegroundAssist(winInfo: winInfo) {
                    CGWarpMouseCursorPosition(absPt)
                    guard let src = CGEventSource(stateID: .hidSystemState),
                          let ev = CGEvent(scrollWheelEvent2Source: src, units: .line, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) else {
                        return false
                    }
                    ev.location = absPt
                    ev.timestamp = currentCGEventTimestampNs()
                    ev.post(tap: .cghidEventTap)
                    return true
                }
                ok = res.ok
                tier = res.lockTimedOut ? "hid_lock_timeout" : (res.userActiveAborted ? "aborted_user_active" : "tier4_foreground_scroll")
            } else if performAXRevealScroll(winInfo: winInfo, absPt: absPt, matched: matched, dyLines: Int(dy), dxLines: Int(dx)) {
                VirtualCursorOverlay.shared.moveAndPerform(to: absPt, winInfo: winInfo, targetRect: nil, effect: .scroll(dx: dx, dy: dy))
                ok = true
                tier = "tier1_ax_reveal_scroll"
            }

            if !ok && !explicitFG {
                if !acquireBatchFocus() {
                    ok = false
                    tier = "yielded_user_active"
                } else {
                    VirtualCursorOverlay.shared.moveAndPerform(to: absPt, winInfo: winInfo, targetRect: nil, effect: .scroll(dx: dx, dy: dy))
                    ok = {
                        guard let src = CGEventSource(stateID: .hidSystemState) else { return false }
                        let stampedLoc = SkyLightBridge.shared.isWindowLocationLocal ? relPt : absPt
                        let groupID = Int64(DispatchTime.now().uptimeNanoseconds & 0x7FFF_FFFF)
                        if let moveEv = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: absPt, mouseButton: .left) {
                            moveEv.timestamp = currentCGEventTimestampNs()
                            stampWindowEvent(moveEv, pid: winInfo.pid, windowID: winInfo.windowID, stampedLoc: stampedLoc, phase: 2, clickState: 0, buttonNumber: 0, subtype: 3, clickGroupID: groupID, flags: [])
                            SkyLightBridge.shared.postEventToPid(moveEv, pid: winInfo.pid, attachAuthMessage: false)
                            usleep(12_000)
                        }
                        guard let ev = CGEvent(scrollWheelEvent2Source: src, units: .line, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) else {
                            return false
                        }
                        ev.location = absPt
                        ev.timestamp = currentCGEventTimestampNs()
                        stampWindowEvent(ev, pid: winInfo.pid, windowID: winInfo.windowID, stampedLoc: stampedLoc, phase: nil, clickState: nil, buttonNumber: nil, subtype: nil, clickGroupID: nil, flags: [])
                        SkyLightBridge.shared.postEventToPid(ev, pid: winInfo.pid, attachAuthMessage: false)
                        return true
                    }()
                }
            }
            releaseSamePidMicroLeaseIfNeeded()
            if ok { cacheDirty = true; axFresh = false }
            if !appendStepLog(["type": "scroll", "delta": dy, "dx": dx, "ok": ok, "tier": tier], stepIndex: stepIdx) { break }
            continue
        }

        if kind == "drag" || kind == "stroke" || kind == "path" {
            func resolveDragEndpoint(prefix: String) -> (pt: CGPoint?, missing: Bool, usedSelector: Bool) {
                let dEid = (step["\(prefix)id"] as? String) ?? (step["\(prefix)element"] as? String)
                let dQuery = step["\(prefix)query"] as? String
                let dRole = step["\(prefix)role"] as? String
                let dNth = step["\(prefix)nth"] as? Int ?? 0
                let hasSel = (dEid != nil && !dEid!.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    || (dQuery != nil && !dQuery!.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if hasSel {
                    if let m = AXCache.shared.lookup(windowID: winInfo.windowID, id: dEid, query: dQuery, role: dRole, nth: dNth) {
                        if let lr = copyAXRect(m.element), lr.width > 0, lr.height > 0 {
                            return (CGPoint(x: lr.midX - winInfo.bounds.origin.x, y: lr.midY - winInfo.bounds.origin.y), false, true)
                        }
                        return (CGPoint(x: m.rect.midX, y: m.rect.midY), false, true)
                    }
                    return (nil, true, true)
                }
                if let nx = (step["\(prefix)x"] as? NSNumber)?.doubleValue,
                   let ny = (step["\(prefix)y"] as? NSNumber)?.doubleValue {
                    return (CGPoint(x: nx * Double(invSX), y: ny * Double(invSY)), false, false)
                }
                return (CGPoint.zero, false, false)
            }

            var pointsRel: [CGPoint] = []
            var usedSelectorEndpoints = false
            if let rawPoints = step["points"] as? [Any] {
                for item in rawPoints {
                    if let pair = item as? [NSNumber], pair.count >= 2 {
                        pointsRel.append(CGPoint(x: pair[0].doubleValue * Double(invSX), y: pair[1].doubleValue * Double(invSY)))
                    } else if let dict = item as? [String: Any],
                              let px = (dict["x"] as? NSNumber)?.doubleValue,
                              let py = (dict["y"] as? NSNumber)?.doubleValue {
                        pointsRel.append(CGPoint(x: px * Double(invSX), y: py * Double(invSY)))
                    }
                }
                if step["closed"] as? Bool == true, let firstPt = pointsRel.first, let lastPt = pointsRel.last,
                   hypot(lastPt.x - firstPt.x, lastPt.y - firstPt.y) > 0.5 {
                    pointsRel.append(firstPt)
                }
                guard pointsRel.count >= 2 else {
                    if !appendStepLog(["type": kind, "ok": false, "tier": "invalid_points"], stepIndex: stepIdx) { break }
                    continue
                }
            } else if kind == "stroke" || kind == "path" {
                if !appendStepLog(["type": kind, "ok": false, "tier": "invalid_points"], stepIndex: stepIdx) { break }
                continue
            } else {
                let startRes = resolveDragEndpoint(prefix: "from_")
                let endRes = resolveDragEndpoint(prefix: "to_")
                guard !startRes.missing, !endRes.missing, let fromRel = startRes.pt, let toRel = endRes.pt else {
                    if !appendStepLog(["type": kind, "ok": false, "tier": "target_not_found"], stepIndex: stepIdx) { break }
                    continue
                }
                usedSelectorEndpoints = startRes.usedSelector || endRes.usedSelector
                pointsRel = [fromRel, toRel]
            }

            let buttonStr = (step["button"] as? String ?? "left").lowercased()
            let defaultSteps = pointsRel.count > 2 ? 6 : 10
            let stepsPerSeg = (step["steps_per_segment"] as? NSNumber)?.intValue ?? (step["steps"] as? NSNumber)?.intValue ?? defaultSteps
            let curveMode = (step["curve"] as? String ?? "").lowercased()
            let useLinear = (curveMode == "linear") || (curveMode != "ease" && (pointsRel.count > 2 || kind != "drag"))
            let modifiers = parseModifiersFromStep(step)
            let explicitFG = step["foreground"] as? Bool ?? false
            let isVisualCanvas = AXCache.shared.getEntries(windowID: winInfo.windowID).count < 3
            let isCanvasStroke = isVisualCanvas || (kind != "drag") || !usedSelectorEndpoints
            let p0 = CGPoint(x: winInfo.bounds.origin.x + pointsRel[0].x, y: winInfo.bounds.origin.y + pointsRel[0].y)
            let p1 = CGPoint(x: winInfo.bounds.origin.x + pointsRel[pointsRel.count - 1].x, y: winInfo.bounds.origin.y + pointsRel[pointsRel.count - 1].y)

            func runForegroundStroke() -> (ok: Bool, aborted: Bool, lockTimedOut: Bool) {
                let spec = mouseButtonParams(buttonStr)
                let samplesRel = buildStrokeSamples(points: pointsRel, stepsPerSegment: stepsPerSeg, linear: useLinear)
                guard !samplesRel.isEmpty else { return (false, false, false) }
                let isMulti = pointsRel.count > 2 || samplesRel.count > 20
                let stepDelayUs: useconds_t = isMulti ? 6_000 : 12_000
                var userMovedAbort = false
                let res = runTier4ForegroundAssist(winInfo: winInfo) {
                    CGWarpMouseCursorPosition(p0)
                    usleep(18_000)
                    guard postMouseEventHID(type: spec.down, button: spec.btn, absPoint: p0, clickState: 1, flags: modifiers) else { return false }
                    usleep(isMulti ? 15_000 : 25_000)
                    var prevAbs = p0
                    let lastIdx = samplesRel.count - 1
                    for (idx, relPt) in samplesRel.enumerated() {
                        if let livePos = CGEvent(source: nil)?.location, hypot(livePos.x - prevAbs.x, livePos.y - prevAbs.y) > 18.0 {
                            userMovedAbort = true
                            _ = postMouseEventHID(type: spec.up, button: spec.btn, absPoint: prevAbs, clickState: 1, flags: modifiers)
                            return false
                        }
                        let pt = CGPoint(x: winInfo.bounds.origin.x + relPt.x, y: winInfo.bounds.origin.y + relPt.y)
                        let dx = Int64((pt.x - prevAbs.x).rounded())
                        let dy = Int64((pt.y - prevAbs.y).rounded())
                        prevAbs = pt
                        CGWarpMouseCursorPosition(pt)
                        _ = postMouseEventHID(type: spec.dragged, button: spec.btn, absPoint: pt, clickState: 1, flags: modifiers, deltaX: dx, deltaY: dy)
                        VirtualCursorOverlay.shared.dragUpdate(to: pt, winInfo: winInfo)
                        usleep(idx == lastIdx ? (isMulti ? 22_000 : 35_000) : stepDelayUs)
                    }
                    return postMouseEventHID(type: spec.up, button: spec.btn, absPoint: p1, clickState: 1, flags: modifiers)
                }
                return (res.ok, res.userActiveAborted || userMovedAbort, res.lockTimedOut)
            }

            var ok = false
            var dragTier = "tier3_skylight_drag"
            if explicitFG && allowActivate {
                VirtualCursorOverlay.shared.moveAndPerform(to: p0, winInfo: winInfo, targetRect: nil, effect: .dragStart)
                releaseBatchFocus()
                releasePIDLock()
                let res = runForegroundStroke()
                ok = res.ok
                dragTier = res.lockTimedOut ? "hid_lock_timeout" : (res.aborted ? "aborted_user_active" : "tier4_foreground_drag")
                VirtualCursorOverlay.shared.dragEnd(at: p1, winInfo: winInfo)
            } else if !acquireBatchFocus() {
                ok = false
                dragTier = "yielded_user_active"
            } else {
                let beforeHash = (allowActivate && isCanvasStroke) ? CaptureManager.shared.quickRoiSignature(windowID: winInfo.windowID, expectedSize: winInfo.bounds.size) : nil
                VirtualCursorOverlay.shared.moveAndPerform(to: p0, winInfo: winInfo, targetRect: nil, effect: .dragStart)
                ok = skyLightBackgroundDrag(
                    winInfo: winInfo,
                    pointsRel: pointsRel,
                    button: buttonStr,
                    modifiers: modifiers,
                    stepsPerSegment: stepsPerSeg,
                    linear: useLinear,
                    manageFocus: false,
                    sendPrimer: !windowPrimed,
                    onStep: { pt in
                        VirtualCursorOverlay.shared.dragUpdate(to: pt, winInfo: winInfo)
                    }
                )
                if ok && buttonStr == "left" {
                    windowPrimed = true
                }
                dragTier = ok ? "tier3_skylight_drag" : "tier3_drag_failed"
                if allowActivate && isCanvasStroke, let bh = beforeHash {
                    var shouldEscalate = !ok
                    if ok {
                        usleep(85_000)
                        if let ah = CaptureManager.shared.quickRoiSignature(windowID: winInfo.windowID, expectedSize: winInfo.bounds.size), ah == bh {
                            shouldEscalate = true
                        }
                    }
                    if shouldEscalate {
                        releaseBatchFocus()
                        releasePIDLock()
                        let fgRes = runForegroundStroke()
                        if fgRes.lockTimedOut {
                            ok = false
                            dragTier = "hid_lock_timeout"
                        } else if fgRes.aborted {
                            ok = false
                            dragTier = "aborted_user_active"
                        } else if fgRes.ok {
                            ok = true
                            dragTier = "tier4_foreground_canvas_drag"
                        }
                    }
                }
                VirtualCursorOverlay.shared.dragEnd(at: p1, winInfo: winInfo)
            }
            releaseSamePidMicroLeaseIfNeeded()
            if ok {
                cacheDirty = true
                axFresh = false
                if kind != "drag" || !usedSelectorEndpoints {
                    hadCanvasDraw = true
                }
            }
            if !appendStepLog(["type": kind, "ok": ok, "tier": dragTier], stepIndex: stepIdx) { break }
            continue
        }

        if kind == "capture" {
            releaseSamePidMicroLeaseIfNeeded()
            var reqCrop: CGRect? = nil
            if let cropArr = step["crop"] as? [NSNumber], cropArr.count == 4 {
                let cx = cropArr[0].doubleValue
                let cy = cropArr[1].doubleValue
                let cw = cropArr[2].doubleValue
                let ch = cropArr[3].doubleValue
                if cw >= 2 && ch >= 2 {
                    reqCrop = CGRect(x: cx, y: cy, width: cw, height: ch)
                }
            }
            let avoidBlack = step["avoid_black"] as? Bool ?? true
            let label = (step["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let tileLabel = (label != nil && !label!.isEmpty) ? label! : "Frame \(captures.count + 1)"
            let savePath = (step["save_path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

            var chosenCG: CGImage? = nil
            var srcKind = "failed"
            if let (rawCG, sk) = CaptureManager.shared.captureCGImage(windowID: winInfo.windowID, maxEdge: maxEdge, preferCachedMaxAgeMs: 40.0, expectedSize: winInfo.bounds.size) {
                var prepared = prepareCGImage(rawCG, maxEdge: maxEdge, exactTargetSize: coordSpace, crop: reqCrop)
                srcKind = sk
                if avoidBlack && meanImageLuma(prepared) < 14.0 {
                    usleep(350_000)
                    if let (retryCG, rsk) = CaptureManager.shared.captureCGImage(windowID: winInfo.windowID, maxEdge: maxEdge, preferCachedMaxAgeMs: 0.0, expectedSize: winInfo.bounds.size) {
                        prepared = prepareCGImage(retryCG, maxEdge: maxEdge, exactTargetSize: coordSpace, crop: reqCrop)
                        srcKind = "\(rsk)_retry"
                    }
                }
                chosenCG = prepared
            }
            if let outCG = chosenCG {
                if let sp = savePath, !sp.isEmpty {
                    _ = writeImageFile(outCG, toPath: sp)
                }
                captures.append((outCG, tileLabel))
                if !appendStepLog(["type": "capture", "ok": true, "tier": srcKind], stepIndex: stepIdx) { break }
            } else {
                if !appendStepLog(["type": "capture", "ok": false, "tier": "capture_failed"], stepIndex: stepIdx) { break }
            }
            continue
        }

        if !appendStepLog(["type": kind, "ok": false, "error": "unsupported action", "tier": "unsupported"], stepIndex: stepIdx) {
            break
        }
    }
    return (logs, captures, axFresh, hadCanvasDraw)
}

private final class AsyncBox<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}

// MARK: - MCP JSON-RPC 2.0 Transport & Tool Router

private enum TransportMode {
    case newlineJSON
    case contentLength
}

private let stdoutLock = NSLock()

private func writeJSONRPC(_ payload: [String: Any], mode: TransportMode) {
    guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []) else { return }
    stdoutLock.lock()
    defer { stdoutLock.unlock() }
    switch mode {
    case .newlineJSON:
        var out = data
        out.append(0x0A)
        FileHandle.standardOutput.write(out)
    case .contentLength:
        let header = "Content-Length: \(data.count)\r\n\r\n".data(using: .utf8)!
        FileHandle.standardOutput.write(header)
        FileHandle.standardOutput.write(data)
    }
}

private func makeToolTextContent(_ text: String, isError: Bool = false) -> [String: Any] {
    return [
        "content": [["type": "text", "text": text]],
        "isError": isError
    ]
}

private func cgDisplayBoundsContaining(_ pt: CGPoint) -> CGRect {
    var count: UInt32 = 0
    if CGGetOnlineDisplayList(0, nil, &count) == .success && count > 0 {
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        if CGGetOnlineDisplayList(count, &ids, &count) == .success {
            for i in 0..<Int(count) {
                let r = CGDisplayBounds(ids[i])
                if r.contains(pt) {
                    return r
                }
            }
        }
    }
    return CGDisplayBounds(CGMainDisplayID())
}

private func cascadeBrowserWindowIfNeeded(newWin: WinInfo, siblingCount: Int) {
    guard siblingCount > 0, AXIsProcessTrusted() else { return }
    let step = min(4, max(1, siblingCount))
    let dx = CGFloat(step * 48)
    let dy = CGFloat(step * 36)
    let screenCG = cgDisplayBoundsContaining(newWin.bounds.origin)
    let maxX = screenCG.maxX - min(newWin.bounds.width, screenCG.width)
    let maxY = screenCG.maxY - min(newWin.bounds.height, screenCG.height)
    let targetX = max(screenCG.minX, min(maxX, newWin.bounds.origin.x + dx))
    let targetY = max(screenCG.minY + 28.0, min(maxY, newWin.bounds.origin.y + dy))
    guard hypot(targetX - newWin.bounds.origin.x, targetY - newWin.bounds.origin.y) >= 8.0 else { return }
    let appElem = AXUIElementCreateApplication(newWin.pid)
    AXUIElementSetMessagingTimeout(appElem, 0.35)
    guard let axWin = pickTargetAXWindow(appElem: appElem, winInfo: newWin) else { return }
    var pt = CGPoint(x: targetX, y: targetY)
    if let axPt = AXValueCreate(.cgPoint, &pt) {
        _ = AXUIElementSetAttributeValue(axWin, kAXPositionAttribute as CFString, axPt)
    }
}

@discardableResult
private func runProcessWithTimeout(executable: String, arguments: [String], timeoutSec: TimeInterval = 6.0) -> Bool {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: executable)
    p.arguments = arguments
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    let doneSem = DispatchSemaphore(value: 0)
    p.terminationHandler = { _ in doneSem.signal() }
    do {
        try p.run()
    } catch {
        return false
    }
    if doneSem.wait(timeout: .now() + max(0.5, timeoutSec)) == .timedOut {
        p.terminate()
        _ = doneSem.wait(timeout: .now() + 0.5)
        return false
    }
    return p.terminationStatus == 0
}

private func openDedicatedBrowserWindow(appHint: String?, urlStr: String?, agentID: String? = nil) -> Int? {
    // Strict lock order: Level 1 HIDLock -> Level 2 PIDLock (if browser PID already running)
    guard let hidLock = ConcurrencyCoordinator.shared.acquireHIDLock(timeoutSec: 15.0) else {
        return nil
    }
    defer { hidLock.unlock() }

    let beforeWins = listDesktopWindows(includeOffscreen: false)
    let beforeWIDs = Set(beforeWins.map { $0.windowID })
    let origFrontPID = SkyLightBridge.shared.liveFrontmostPID()
    let origFrontKeyWID = origFrontPID.flatMap { keyWindowID(forPID: $0) }

    let resolvedApp: String = {
        if let hint = appHint?.trimmingCharacters(in: .whitespacesAndNewlines), !hint.isEmpty {
            return hint
        }
        if let runningBrowser = beforeWins.first(where: { knownBrowserAppNames.contains($0.appName) }) {
            return runningBrowser.appName
        }
        return "Safari"
    }()
    let cleanURL = (urlStr?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "about:blank"
    let lowerApp = resolvedApp.lowercased()
    let targetExistingPID = beforeWins.first(where: { $0.appName.lowercased() == lowerApp || lowerApp.contains($0.appName.lowercased()) })?.pid

    var pidLock: FileLockHandle? = nil
    if let tPID = targetExistingPID {
        pidLock = ConcurrencyCoordinator.shared.acquirePIDLock(pid: tPID, timeoutSec: 15.0)
        if pidLock == nil {
            return nil
        }
    }
    defer { pidLock?.unlock() }

    var beganLeaseForPID: Int32? = nil
    if let fPID = origFrontPID, let tPID = targetExistingPID, fPID != tPID {
        FocusStealPreventer.shared.beginLease(guardedPID: tPID, restorePID: fPID, maxSeconds: 3.0)
        beganLeaseForPID = tPID
    }
    defer {
        if let fPID = origFrontPID, let gPID = beganLeaseForPID {
            FocusStealPreventer.shared.endLease(guardedPID: gPID, restorePID: fPID, trailingMs: 480)
        }
    }

    if lowerApp.contains("safari") {
        let sanitizedURL = cleanURL.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
        let escapedURL = sanitizedURL.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        _ = runProcessWithTimeout(
            executable: "/usr/bin/osascript",
            arguments: ["-e", "tell application \"Safari\" to make new document with properties {URL:\"\(escapedURL)\"}"],
            timeoutSec: 6.0
        )
    } else if lowerApp.contains("firefox") || lowerApp.contains("zen") {
        // -n is required so macOS forwards --args to an already-running browser singleton
        _ = runProcessWithTimeout(
            executable: "/usr/bin/open",
            arguments: ["-g", "-n", "-a", resolvedApp, "--args", "-new-window", cleanURL],
            timeoutSec: 6.0
        )
    } else {
        _ = runProcessWithTimeout(
            executable: "/usr/bin/open",
            arguments: ["-g", "-n", "-a", resolvedApp, "--args", "--new-window", cleanURL],
            timeoutSec: 6.0
        )
    }

    var newWin: WinInfo? = nil
    let deadline = Date().addingTimeInterval(2.0)
    while Date() < deadline {
        usleep(80_000)
        let curWins = listDesktopWindows(includeOffscreen: false)
        if let found = curWins.first(where: { !beforeWIDs.contains($0.windowID) && ($0.appName.lowercased() == lowerApp || lowerApp.contains($0.appName.lowercased()) || knownBrowserAppNames.contains($0.appName)) }) {
            newWin = found
            break
        }
    }

    if let nw = newWin {
        _ = ConcurrencyCoordinator.shared.claimOrRefreshLease(
            windowID: nw.windowID,
            appPID: nw.pid,
            agentID: agentID,
            requireOwnership: false
        )
        let activeSiblings = ConcurrencyCoordinator.shared.activeLeasedWindows(forAppPID: nw.pid, excludingWindowID: nw.windowID)
        if !activeSiblings.isEmpty {
            cascadeBrowserWindowIfNeeded(newWin: nw, siblingCount: activeSiblings.count)
        }
    }

    if let fPID = origFrontPID {
        if let nw = newWin, nw.pid == fPID, let prevKey = origFrontKeyWID, prevKey != UInt32(nw.windowID) {
            usleep(25_000)
            _ = SkyLightBridge.shared.postWindowKeyRecords(pid: fPID, currentWID: UInt32(nw.windowID), targetWID: prevKey)
        } else if let nw = newWin, nw.pid != fPID, beganLeaseForPID == nil {
            // Cold launch created a new PID that was not known before launch; arm and immediately end a trailing restore guard
            FocusStealPreventer.shared.beginLease(guardedPID: nw.pid, restorePID: fPID, maxSeconds: 1.5)
            FocusStealPreventer.shared.endLease(guardedPID: nw.pid, restorePID: fPID, trailingMs: 480)
        }
    }
    return newWin?.windowID
}

private func handleToolCall(name: String, args: [String: Any]) -> [String: Any] {
    let t0 = DispatchTime.now().uptimeNanoseconds
    let agentID = ConcurrencyCoordinator.sanitizeAgentID(args["agent_id"] as? String)

    switch name {
    case "cua_windows":
        let openNewWindow = args["new_window"] as? Bool ?? false
        let appPathArg = (args["open_app"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let urlArg = (args["open_url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        var spawnedWID: Int? = nil
        if openNewWindow && ((appPathArg != nil && !appPathArg!.isEmpty) || (urlArg != nil && !urlArg!.isEmpty)) {
            spawnedWID = openDedicatedBrowserWindow(appHint: appPathArg, urlStr: urlArg, agentID: agentID)
        } else if let appPath = appPathArg, !appPath.isEmpty {
            let origFront = SkyLightBridge.shared.liveFrontmostPID()
            _ = runProcessWithTimeout(executable: "/usr/bin/open", arguments: ["-g", "-a", appPath], timeoutSec: 6.0)
            usleep(250_000)
            if let fPID = origFront, let live = SkyLightBridge.shared.liveFrontmostPID(), live != fPID {
                FocusStealPreventer.shared.beginLease(guardedPID: live, restorePID: fPID, maxSeconds: 1.2)
                FocusStealPreventer.shared.endLease(guardedPID: live, restorePID: fPID, trailingMs: 360)
            }
        } else if let urlStr = urlArg, !urlStr.isEmpty {
            let origFront = SkyLightBridge.shared.liveFrontmostPID()
            _ = runProcessWithTimeout(executable: "/usr/bin/open", arguments: ["-g", urlStr], timeoutSec: 6.0)
            usleep(250_000)
            if let fPID = origFront, let live = SkyLightBridge.shared.liveFrontmostPID(), live != fPID {
                FocusStealPreventer.shared.beginLease(guardedPID: live, restorePID: fPID, maxSeconds: 1.2)
                FocusStealPreventer.shared.endLease(guardedPID: live, restorePID: fPID, trailingMs: 360)
            }
        }
        let wins = listDesktopWindows(includeOffscreen: false)
        let leaseOwners = ConcurrencyCoordinator.shared.allLeaseOwners()
        let frontPID = SkyLightBridge.shared.liveFrontmostPID() ?? 0
        let frontKeyWID: Int? = {
            guard frontPID > 0 else { return nil }
            if let kw = keyWindowID(forPID: frontPID) { return Int(kw) }
            return wins.first(where: { $0.pid == frontPID })?.windowID
        }()
        let lines = wins.map { w in
            let isFocusedWin = (frontKeyWID != nil) ? (w.windowID == frontKeyWID) : (w.pid == frontPID)
            let fTag = isFocusedWin ? " FOCUSED" : ""
            let oTag = leaseOwners[w.windowID].map { " owner=\($0)" } ?? ""
            return "wid=\(w.windowID) pid=\(w.pid) app=\"\(w.appName)\" title=\"\(String(w.title.prefix(64)))\" rect=(\(Int(w.bounds.minX)),\(Int(w.bounds.minY)) \(Int(w.bounds.width))x\(Int(w.bounds.height)))\(fTag)\(oTag)"
        }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
        let spawnedTag = spawnedWID.map { " new_window_id=\($0)" } ?? ""
        let summary = "windows=\(wins.count)\(spawnedTag) latency_ms=\(String(format: "%.1f", ms)) ax_trusted=\(AXIsProcessTrusted()) sc_access=\(CGPreflightScreenCaptureAccess())\n" + lines.joined(separator: "\n")
        return makeToolTextContent(summary)

    case "cua_observe":
        guard let wid = (args["window_id"] as? NSNumber)?.intValue, wid > 0 else {
            return makeToolTextContent("Missing positive integer window_id", isError: true)
        }
        guard let winInfo = findWindow(wid) else {
            return makeToolTextContent("Window \(wid) not found", isError: true)
        }
        _ = ConcurrencyCoordinator.shared.claimOrRefreshLease(
            windowID: wid,
            appPID: winInfo.pid,
            agentID: agentID,
            requireOwnership: false
        )
        let wantAX = args["ax"] as? Bool ?? true
        let wantImg = args["image"] as? Bool ?? true
        let maxEdge = max(384, min(1920, (args["max_edge"] as? NSNumber)?.intValue ?? 1280))
        let savePath = (args["save_path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        var reqCrop: CGRect? = nil
        if let cropArr = args["crop"] as? [NSNumber], cropArr.count == 4 {
            let cx = cropArr[0].doubleValue
            let cy = cropArr[1].doubleValue
            let cw = cropArr[2].doubleValue
            let ch = cropArr[3].doubleValue
            if cw >= 2 && ch >= 2 {
                reqCrop = CGRect(x: cx, y: cy, width: cw, height: ch)
            }
        }

        var coordSpace = computeCoordSpace(winBounds: winInfo.bounds, maxEdge: maxEdge)
        let needCapture = wantImg || (savePath != nil && !(savePath!.isEmpty))
        var entries: [AXElemEntry] = []
        let captureBox = AsyncBox<(Data, Int, Int, String, CGImage)?>(nil)

        if wantAX && needCapture {
            let group = DispatchGroup()
            group.enter()
            let csCopy = coordSpace
            let boundsSize = winInfo.bounds.size
            DispatchQueue.global(qos: .userInitiated).async {
                captureBox.value = CaptureManager.shared.captureJPEG(
                    windowID: wid,
                    maxEdge: maxEdge,
                    quality: 0.72,
                    crop: reqCrop,
                    targetCoordSize: csCopy,
                    expectedSize: boundsSize
                )
                group.leave()
            }
            entries = walkAndCacheAX(winInfo: winInfo)
            group.wait()
        } else {
            if wantAX {
                entries = walkAndCacheAX(winInfo: winInfo)
            }
            if needCapture {
                captureBox.value = CaptureManager.shared.captureJPEG(
                    windowID: wid,
                    maxEdge: maxEdge,
                    quality: 0.72,
                    crop: reqCrop,
                    targetCoordSize: coordSpace,
                    expectedSize: winInfo.bounds.size
                )
            }
        }
        var content: [[String: Any]] = []

        var imgInfo = "image=skipped"
        var obsFlatFrame = false
        if needCapture {
            if let (jpegData, iw, ih, srcKind, outCG) = captureBox.value {
                if reqCrop == nil {
                    coordSpace = CGSize(width: iw, height: ih)
                    let lostInner = AXCache.shared.lostNestedPageContent(windowID: wid)
                    let checkFlat = wantAX && (entries.isEmpty || lostInner || entries.allSatisfy({ $0.isTab }))
                    obsFlatFrame = CaptureManager.shared.recordObservedRoiHash(windowID: wid, cg: outCG, checkFlat: checkFlat)
                }
                imgInfo = "image=\(iw)x\(ih) jpeg_bytes=\(jpegData.count) src=\(srcKind)"
                if let sp = savePath, !sp.isEmpty {
                    if let saved = writeImageFile(outCG, toPath: sp) {
                        imgInfo += " saved=\(saved)"
                    } else {
                        imgInfo += " save_error=write_failed"
                    }
                }
                if wantImg {
                    content.append([
                        "type": "image",
                        "data": jpegData.base64EncodedString(),
                        "mimeType": "image/jpeg"
                    ])
                }
            } else {
                imgInfo = "image=failed(sc_access=\(CGPreflightScreenCaptureAccess()))"
            }
        }
        AXCache.shared.setCoordSpace(windowID: wid, size: coordSpace)
        let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
        let obsTitle = (wantAX ? AXCache.shared.getLastWalkedTitle(windowID: wid) : nil) ?? freshAXWindowTitle(winInfo: winInfo) ?? winInfo.title
        let shortObsTitle = String(obsTitle.prefix(64))
        AXCache.shared.setLastTitle(windowID: wid, title: obsTitle)
        VirtualCursorOverlay.shared.syncWindowTitle(windowID: wid, title: obsTitle)
        let crashTag = obsFlatFrame ? " renderer_crashed_or_blank=true" : ""
        let header = "wid=\(wid) app=\"\(winInfo.appName)\" title=\"\(shortObsTitle)\" size=\(Int(winInfo.bounds.width))x\(Int(winInfo.bounds.height)) coord_space=\(Int(coordSpace.width))x\(Int(coordSpace.height)) ax_count=\(entries.count) \(imgInfo)\(crashTag) latency_ms=\(String(format: "%.1f", ms))"
        let crashHint = obsFlatFrame ? "\n--- RENDERER WARNING ---\nPage returned 0 content controls and a nearly blank/uniform frame (likely browser renderer crash or unloaded tab). Avoid repeating the same failing sequence more than twice; reload once or switch browsers." : ""
        let body = wantAX ? (header + crashHint + "\n" + formatAXLines(entries, winBounds: winInfo.bounds, coordSpace: coordSpace)) : header
        content.insert(["type": "text", "text": body], at: 0)
        return ["content": content, "isError": false]

    case "cua_act":
        guard let wid = (args["window_id"] as? NSNumber)?.intValue, wid > 0 else {
            return makeToolTextContent("Missing positive integer window_id", isError: true)
        }
        guard let winInfo = findWindow(wid) else {
            return makeToolTextContent("Window \(wid) not found", isError: true)
        }
        guard let actions = args["actions"] as? [[String: Any]], !actions.isEmpty else {
            return makeToolTextContent("Missing non-empty actions array", isError: true)
        }
        let allowActivate = args["allow_activate"] as? Bool ?? true
        let observeAfter = args["observe_after"] as? Bool ?? true
        let stopOnError = args["stop_on_error"] as? Bool ?? true
        let imagePolicy = (args["image"] as? String ?? "auto").lowercased()
        let axMode = (args["ax_mode"] as? String ?? "auto").lowercased()
        let maxEdge = max(384, min(1920, (args["max_edge"] as? NSNumber)?.intValue ?? 1280))
        let collagePath = (args["collage_path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

        let prevEntries = AXCache.shared.getEntries(windowID: wid)
        let prevTitle = AXCache.shared.getLastTitle(windowID: wid)

        let (logs, captures, axFresh, hadCanvasDraw) = executeBatchActions(
            winInfo: winInfo,
            actions: actions,
            allowActivate: allowActivate,
            maxEdge: maxEdge,
            stopOnError: stopOnError,
            agentID: agentID
        )
        let verifiedTiers: Set<String> = [
            "tier3_skylight_type_verified", "tier1_ax_set_value", "tier1_ax_set_value_async",
            "already_selected", "tier1_select_verified", "tier3_select_verified", "ax_poll", "timer"
        ]
        let allStepsVerified = !logs.isEmpty && logs.allSatisfy {
            (($0["ok"] as? Bool) == true) && verifiedTiers.contains(($0["tier"] as? String) ?? "")
        }
        let lastKind = ((actions.last?["type"] as? String) ?? "").lowercased()
        let defaultSettleMs = (!observeAfter || axFresh || allStepsVerified || ["wait_ms", "wait_text", "wait_gone", "wait_change"].contains(lastKind)) ? 0 : 90
        let settleMs: Int
        if let explicitSettle = (args["settle_ms"] as? NSNumber)?.intValue {
            settleMs = max(0, min(5000, explicitSettle))
        } else {
            settleMs = defaultSettleMs
        }
        let firstTier = (logs.first?["tier"] as? String) ?? ""
        let isTabSwitchedGuard = (firstTier == "user_switched_tab")
        let isOwnershipBlocked = (firstTier == "window_owned_by_other_agent")
        let skipPostObserve = isTabSwitchedGuard || isOwnershipBlocked
        if settleMs > 0 && !skipPostObserve {
            usleep(useconds_t(settleMs) * 1000)
        }

        let winAfter = findWindow(wid) ?? winInfo
        let liveAfterTitleGuess = (!winAfter.title.isEmpty ? winAfter.title : (AXCache.shared.getLastWalkedTitle(windowID: wid) ?? ""))
        let preserveOnWalk: Bool = {
            guard let pt = prevTitle, !pt.isEmpty, !liveAfterTitleGuess.isEmpty else { return false }
            return titlesMatchForTabGuard(pt, liveAfterTitleGuess)
        }()
        var coordSpace = computeCoordSpace(winBounds: winAfter.bounds, maxEdge: maxEdge)
        let eagerCapture = observeAfter && !skipPostObserve && imagePolicy == "always"
        let eagerCapBox = AsyncBox<(Data, Int, Int, String, CGImage)?>(nil)
        let entries: [AXElemEntry]
        if observeAfter && !skipPostObserve {
            if eagerCapture {
                let capGroup = DispatchGroup()
                capGroup.enter()
                let csCopy = coordSpace
                let boundsSize = winAfter.bounds.size
                let capWid = winAfter.windowID
                DispatchQueue.global(qos: .userInitiated).async {
                    eagerCapBox.value = CaptureManager.shared.captureJPEG(
                        windowID: capWid,
                        maxEdge: maxEdge,
                        quality: 0.72,
                        preferCachedMaxAgeMs: 25.0,
                        targetCoordSize: csCopy,
                        expectedSize: boundsSize
                    )
                    capGroup.leave()
                }
                if settleMs == 0 && axFresh {
                    let cached = AXCache.shared.getEntries(windowID: wid)
                    entries = cached.isEmpty ? walkAndCacheAX(winInfo: winAfter, preserveIDs: preserveOnWalk) : cached
                } else {
                    entries = walkAndCacheAX(winInfo: winAfter, preserveIDs: preserveOnWalk)
                }
                capGroup.wait()
            } else if settleMs == 0 && axFresh {
                let cached = AXCache.shared.getEntries(windowID: wid)
                entries = cached.isEmpty ? walkAndCacheAX(winInfo: winAfter, preserveIDs: preserveOnWalk) : cached
            } else {
                entries = walkAndCacheAX(winInfo: winAfter, preserveIDs: preserveOnWalk)
            }
        } else {
            entries = []
        }
        let headerTitle = ((observeAfter && !skipPostObserve) ? AXCache.shared.getLastWalkedTitle(windowID: wid) : nil) ?? (!winAfter.title.isEmpty ? winAfter.title : nil) ?? freshAXWindowTitle(winInfo: winAfter) ?? winAfter.title
        let shortTitle = String(headerTitle.prefix(64))
        let nonVisualFailTiers: Set<String> = ["target_not_found", "missing_query", "missing_option", "missing_path", "file_not_found", "invalid_points", "unknown_key", "skipped_after_failure", "user_switched_tab", "yielded_user_active", "aborted_user_active", "window_owned_by_other_agent", "pid_lock_timeout", "hid_lock_timeout", "ax_poll"]
        let anyFailed = logs.contains { ($0["ok"] as? Bool) == false }
        let hasVisualFailure = logs.contains {
            (($0["ok"] as? Bool) == false) && !nonVisualFailTiers.contains(($0["tier"] as? String) ?? "")
        }
        let titleStableForDiff = (prevTitle != nil) && titlesMatchForTabGuard(prevTitle!, headerTitle)
        let canDiff = observeAfter && !skipPostObserve && ((axMode == "diff") || (axMode == "auto" && !prevEntries.isEmpty && titleStableForDiff && !anyFailed))
        let diffTextOpt: String? = canDiff ? formatAXDiff(prev: prevEntries, curr: entries, winBounds: winAfter.bounds, coordSpace: coordSpace) : nil
        let axDiffUnchanged = (diffTextOpt != nil && diffTextOpt!.contains("(no DOM changes)"))
        let visualMutatingKinds: Set<String> = ["click", "select", "key", "scroll", "drag", "stroke", "path", "ax_action", "hover", "select_file"]
        let hadMutatingStep = logs.contains { l in
            ((l["ok"] as? Bool) == true) && visualMutatingKinds.contains((l["type"] as? String) ?? "")
        }
        let lostInnerPage = AXCache.shared.lostNestedPageContent(windowID: wid)
        let zeroContentEntries = entries.isEmpty || lostInnerPage || (entries.allSatisfy({ $0.isTab }) && prevEntries.contains(where: { !$0.isTab }))

        let needImage = observeAfter && !skipPostObserve && (imagePolicy == "always" || (imagePolicy == "auto" && (entries.count < 3 || zeroContentEntries || hasVisualFailure || hadCanvasDraw)))

        var content: [[String: Any]] = []
        var imgInfo = "image=omitted"
        var visualChangedTag = ""
        var actFlatFrame = false
        if needImage {
            let capRes = eagerCapture ? eagerCapBox.value : CaptureManager.shared.captureJPEG(windowID: winAfter.windowID, maxEdge: maxEdge, quality: 0.72, preferCachedMaxAgeMs: 25.0, targetCoordSize: coordSpace, expectedSize: winAfter.bounds.size)
            if let (jpegData, iw, ih, srcKind, outCG) = capRes {
                coordSpace = CGSize(width: iw, height: ih)
                actFlatFrame = CaptureManager.shared.recordObservedRoiHash(windowID: wid, cg: outCG, checkFlat: zeroContentEntries)
                imgInfo = "image=\(iw)x\(ih) src=\(srcKind)"
                content.append([
                    "type": "image",
                    "data": jpegData.base64EncodedString(),
                    "mimeType": "image/jpeg"
                ])
            }
        } else if observeAfter && !skipPostObserve && imagePolicy == "auto" && axDiffUnchanged && hadMutatingStep {
            // Defense-in-depth: hash prepared coordSpace sRGB image (identical pipeline to cua_observe) to prevent Retina false positives
            if let (rawCG, srcKind) = CaptureManager.shared.captureCGImage(windowID: winAfter.windowID, maxEdge: maxEdge, preferCachedMaxAgeMs: 0.0, expectedSize: winAfter.bounds.size) {
                let prepared = prepareCGImage(rawCG, maxEdge: maxEdge, exactTargetSize: coordSpace)
                if let curHash = CaptureManager.shared.hashCGImage64x64(prepared) {
                    let prevHash = CaptureManager.shared.lastObservedRoiHash(windowID: wid)
                    CaptureManager.shared.recordObservedRoiHash(windowID: wid, hash: curHash)
                    if let ph = prevHash, curHash != ph {
                        if let (jpegData, iw, ih) = encodeJPEG(prepared, quality: 0.72) {
                            coordSpace = CGSize(width: iw, height: ih)
                            imgInfo = "image=\(iw)x\(ih) src=\(srcKind)"
                            visualChangedTag = " visual_changed=true"
                            content.append([
                                "type": "image",
                                "data": jpegData.base64EncodedString(),
                                "mimeType": "image/jpeg"
                            ])
                        }
                    }
                }
            }
        }
        var collageInfo = ""
        if let cp = collagePath, !cp.isEmpty, !captures.isEmpty {
            if let collageCG = composeCollageCGImage(tiles: captures, maxWidth: 1536),
               let savedCollage = writeImageFile(collageCG, toPath: cp) {
                collageInfo = " collage_saved=\(savedCollage) collage_size=\(collageCG.width)x\(collageCG.height) tiles=\(captures.count)"
            } else {
                collageInfo = " collage_error=compose_failed"
            }
        } else if !captures.isEmpty {
            collageInfo = " captures=\(captures.count)"
        }
        if observeAfter && !skipPostObserve {
            AXCache.shared.setCoordSpace(windowID: wid, size: coordSpace)
            AXCache.shared.setLastTitle(windowID: wid, title: headerTitle)
        }
        if !skipPostObserve {
            VirtualCursorOverlay.shared.syncWindowTitle(windowID: wid, title: headerTitle)
        }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
        let logsText = logs.map { l in
            let base = "  - \(l["type"] ?? "?"): ok=\(l["ok"] ?? false) tier=\(l["tier"] ?? "?")"
            if let detail = l["detail"] as? String, !detail.isEmpty {
                return "\(base) (\(detail))"
            }
            return base
        }.joined(separator: "\n")
        let actCrashTag = actFlatFrame ? " renderer_crashed_or_blank=true" : ""
        var textOut = "wid=\(wid) title=\"\(shortTitle)\" coord_space=\(Int(coordSpace.width))x\(Int(coordSpace.height)) executed=\(logs.count) any_failed=\(anyFailed) \(imgInfo)\(visualChangedTag)\(actCrashTag)\(collageInfo) latency_ms=\(String(format: "%.1f", ms))\n\(logsText)"
        if actFlatFrame {
            textOut += "\n--- RENDERER WARNING ---\nPage returned 0 content controls and a nearly blank/uniform frame (likely browser renderer crash or unloaded tab). Avoid repeating the same failing sequence more than twice; reload once or switch browsers."
        }
        if isOwnershipBlocked {
            let ownerDetail = (logs.first?["detail"] as? String) ?? "owner=other"
            textOut += "\n--- WINDOW LEASE CONFLICT ---\nWindow \(wid) is actively leased by another agent (\(ownerDetail)). Open your own dedicated window via cua_windows(new_window: true, agent_id: ...) or pass the matching agent_id."
        } else if isTabSwitchedGuard {
            let expectedTab = prevTitle ?? ""
            textOut += "\n--- TAB GUARD ---\nActive browser tab changed from \"\(expectedTab)\" to \"\(shortTitle)\". Yielded without sending input; re-observe or open a dedicated browser window (new_window: true)."
        } else if observeAfter {
            if let diffText = diffTextOpt {
                textOut += "\n" + diffText
            } else {
                textOut += "\n--- AX (\(entries.count)) ---\n" + formatAXLines(entries, winBounds: winAfter.bounds, coordSpace: coordSpace)
            }
        }
        content.insert(["type": "text", "text": textOut], at: 0)
        return ["content": content, "isError": false]

    case "cua_close_stream":
        let wid = (args["window_id"] as? NSNumber)?.intValue
        let forceClose = args["force"] as? Bool ?? false
        if let targetWID = wid {
            CaptureManager.shared.closeStream(windowID: targetWID)
            AXCache.shared.clear(windowID: targetWID)
            VirtualCursorOverlay.shared.hideNow(windowID: targetWID)
            ConcurrencyCoordinator.shared.releaseLease(windowID: targetWID)
            return makeToolTextContent("closed window_id=\(targetWID)")
        }
        if let aid = agentID, !forceClose {
            let owned = ConcurrencyCoordinator.shared.releaseLeases(forAgentID: aid)
            for w in owned {
                CaptureManager.shared.closeStream(windowID: w)
                AXCache.shared.clear(windowID: w)
                VirtualCursorOverlay.shared.hideNow(windowID: w)
            }
            let listStr = owned.map(String.init).joined(separator: ",")
            return makeToolTextContent("closed agent_id=\(aid) windows=[\(listStr)]")
        }
        if !forceClose {
            let protected = ConcurrencyCoordinator.shared.protectedWindowIDs(excludingAgentID: nil, recentActivitySec: 30.0)
            if !protected.isEmpty {
                let candidates = CaptureManager.shared.activeWindowIDs().union(AXCache.shared.cachedWindowIDs())
                var closedList: [Int] = []
                for w in candidates.sorted() where !protected.contains(w) {
                    CaptureManager.shared.closeStream(windowID: w)
                    AXCache.shared.clear(windowID: w)
                    VirtualCursorOverlay.shared.hideNow(windowID: w)
                    ConcurrencyCoordinator.shared.releaseLease(windowID: w)
                    closedList.append(w)
                }
                let closedStr = closedList.map(String.init).joined(separator: ",")
                let skippedStr = protected.sorted().map(String.init).joined(separator: ",")
                return makeToolTextContent("closed window_id=SCOPED closed=[\(closedStr)] skipped_active=[\(skippedStr)]")
            }
        }
        CaptureManager.shared.closeStream(windowID: nil)
        AXCache.shared.clear(windowID: nil)
        VirtualCursorOverlay.shared.hideNow(windowID: nil)
        ConcurrencyCoordinator.shared.clearAllLeases()
        return makeToolTextContent("closed window_id=ALL")

    default:
        return makeToolTextContent("Unknown tool: \(name)", isError: true)
    }
}

private let mcpToolsSchema: [[String: Any]] = [
    [
        "name": "cua_windows",
        "description": "List visible desktop windows (window_id, pid, app, title, rect, focus, owner) or open an app/URL without stealing focus.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "open_app": ["type": "string", "description": "Optional app name or path to launch in background (-g)"],
                "open_url": ["type": "string", "description": "Optional URL to open in background (-g)"],
                "new_window": ["type": "boolean", "description": "Optional; when true with open_app or open_url, opens a dedicated browser window sharing the active logged-in profile without stealing focus, auto-cascades away from sibling leased windows, and reports new_window_id"],
                "agent_id": ["type": "string", "description": "Optional stable caller identifier for multi-agent window lease ownership"]
            ],
            "additionalProperties": false
        ]
    ],
    [
        "name": "cua_observe",
        "description": "Single-turn Skyshot: capture a persistent ScreenCaptureKit JPEG screenshot AND cached AXUIElement list (id e1..eN) of window_id in unified coord_space pixels without stealing focus; supports optional crop and save_path.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "window_id": ["type": "integer"],
                "image": ["type": "boolean", "description": "Default true; set false for instant text-only AX refresh"],
                "ax": ["type": "boolean", "description": "Default true"],
                "max_edge": ["type": "integer", "description": "Longest edge cap in px (default 1280)"],
                "save_path": ["type": "string", "description": "Optional .png or .jpg path to write captured frame directly without shell scripts"],
                "crop": ["type": "array", "items": ["type": "integer"], "description": "Optional [x, y, w, h] crop rectangle in coord_space pixels"],
                "agent_id": ["type": "string", "description": "Optional stable caller identifier to claim/refresh this window lease"]
            ],
            "required": ["window_id"],
            "additionalProperties": false
        ]
    ],
    [
        "name": "cua_act",
        "description": "Execute a batched sequence of background-first actions in unified coord_space (Tier 1 verified AX -> Tier 2 non-web AX hit-test -> Tier 3 SkyLight SLEventPostToPid/SLPSPostEventRecordTo occluded-safe delivery -> Tier 4 HID assist for canvas/games) with floating virtual pointer feedback and post-action AX diff/snapshot. Chain multi-step modal/form flows in one call using wait_text, wait_gone, or wait_change instead of separate turns. Call cua_observe first before acting; pass agent_id when multiple agents share one browser across dedicated windows.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "window_id": ["type": "integer"],
                "actions": [
                    "type": "array",
                    "items": [
                        "type": "object",
                        "description": "e.g. {\"type\":\"click\",\"id\":\"e4\"} (optional modifiers, foreground) or {\"type\":\"hover\",\"id\":\"e4\"} or {\"type\":\"select\",\"id\":\"e5\",\"option\":\"Programming\"} (also accepts query/role or x,y) or {\"type\":\"select_file\",\"path\":\"/abs/path/file.png\",\"id\":\"e6\"} (optional trigger id/query/x,y; drives native file picker without touching clipboard) or {\"type\":\"type\",\"id\":\"e2\",\"value\":\"hi\",\"submit\":true} (already focuses, clears by default, and verifies text — pass append:true, clear:false, or shift_enter_newlines:true for chats) or {\"type\":\"key\",\"value\":\"cmd+l\",\"hold_ms\":0} (optional foreground) or {\"type\":\"scroll\",\"delta\":-5,\"dx\":0} or {\"type\":\"drag\",\"from_x\":100,\"from_y\":200,\"to_x\":300,\"to_y\":200} or {\"type\":\"stroke\",\"points\":[[100,100],[180,140],[220,220]],\"closed\":false} (continuous multi-point path without lifting button; also works on drag.points) or {\"type\":\"wait_text\",\"query\":\"Confirm\",\"ms\":2500} or {\"type\":\"wait_gone\",\"query\":\"Confirm\",\"ms\":2500} or {\"type\":\"wait_change\",\"ms\":2500} or {\"type\":\"wait_ms\",\"ms\":500} or {\"type\":\"capture\",\"crop\":[100,100,640,360],\"label\":\"Step 1\"}"
                    ]
                ],
                "observe_after": ["type": "boolean", "description": "Default true"],
                "ax_mode": ["type": "string", "enum": ["auto", "diff", "full"], "description": "Default auto (compact AX diff when title stays the same and changes are localized, full AX otherwise)"],
                "image": ["type": "string", "enum": ["auto", "always", "never"], "description": "Default auto (inline JPEG only on canvas/visual apps or step failure)"],
                "allow_activate": ["type": "boolean", "description": "Default true; permit HID-idle-gated foreground assist for canvas/games if background tiers do not change pixels"],
                "stop_on_error": ["type": "boolean", "description": "Default true; halt remaining batch steps immediately after any failed step"],
                "settle_ms": ["type": "integer", "description": "Optional post-batch settle delay in ms (default 90, 0 after wait steps)"],
                "max_edge": ["type": "integer", "description": "Default 1280"],
                "collage_path": ["type": "string", "description": "Optional .png or .jpg path to stitch all capture actions in this batch into a single <=1536px labeled grid collage natively"],
                "agent_id": ["type": "string", "description": "Optional stable caller identifier; verifies/refreshes cooperative window lease before mutating"]
            ],
            "required": ["window_id", "actions"],
            "additionalProperties": false
        ]
    ],
    [
        "name": "cua_close_stream",
        "description": "Close active ScreenCaptureKit stream and release window lease cleanly for one window_id, one agent_id, or unprotected windows.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "window_id": ["type": "integer"],
                "agent_id": ["type": "string", "description": "Optional caller identifier; when window_id is omitted, closes only windows leased by this agent_id"],
                "force": ["type": "boolean", "description": "Default false; set true to force-close all windows including active leases"]
            ],
            "additionalProperties": false
        ]
    ]
]

private func processJSONRPCMessage(_ msg: [String: Any], mode: TransportMode) {
    let idVal = msg["id"]
    guard let method = msg["method"] as? String else { return }

    // Ignore notifications without id (e.g., notifications/initialized)
    guard let reqID = idVal else { return }

    let params = msg["params"] as? [String: Any] ?? [:]
    switch method {
    case "initialize":
        let requestedVer = params["protocolVersion"] as? String ?? "2024-11-05"
        let supportedVer = ["2025-03-26", "2024-11-05"].contains(requestedVer) ? requestedVer : "2024-11-05"
        writeJSONRPC([
            "jsonrpc": "2.0",
            "id": reqID,
            "result": [
                "protocolVersion": supportedVer,
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "cua", "version": "1.0.0"]
            ]
        ], mode: mode)

    case "ping":
        writeJSONRPC(["jsonrpc": "2.0", "id": reqID, "result": [:]], mode: mode)

    case "tools/list":
        writeJSONRPC(["jsonrpc": "2.0", "id": reqID, "result": ["tools": mcpToolsSchema]], mode: mode)

    case "tools/call":
        let toolName = params["name"] as? String ?? ""
        let toolArgs = params["arguments"] as? [String: Any] ?? [:]
        let result = handleToolCall(name: toolName, args: toolArgs)
        writeJSONRPC(["jsonrpc": "2.0", "id": reqID, "result": result], mode: mode)

    default:
        writeJSONRPC([
            "jsonrpc": "2.0",
            "id": reqID,
            "error": ["code": -32601, "message": "Method not found: \(method)"]
        ], mode: mode)
    }
}

private func consumeNextJSONRPCFrame(from buffer: inout Data) -> (Data, TransportMode)? {
    while !buffer.isEmpty {
        // Strip leading whitespace/blank lines using actual startIndex (never assume 0)
        var scan = buffer.startIndex
        while scan < buffer.endIndex {
            let b = buffer[scan]
            if b == 0x0A || b == 0x0D || b == 0x20 || b == 0x09 {
                scan = buffer.index(after: scan)
            } else {
                break
            }
        }
        if scan > buffer.startIndex {
            buffer = Data(buffer[scan...])
        }
        if buffer.isEmpty { return nil }

        // Detect LSP/MCP header block (Content-Length or Content-Type before Content-Length) vs newline JSON
        let firstByte = buffer[buffer.startIndex]
        if firstByte != 0x7B && firstByte != 0x5B { // not '{' or '['
            let sep = Data("\r\n\r\n".utf8)
            if let headerEnd = buffer.range(of: sep) {
                let headerStr = String(data: buffer[buffer.startIndex..<headerEnd.lowerBound], encoding: .utf8) ?? ""
                var length: Int? = nil
                for line in headerStr.components(separatedBy: "\r\n") {
                    if line.lowercased().hasPrefix("content-length:") {
                        let rawLen = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                        if let parsed = Int(rawLen), parsed >= 0 {
                            length = parsed
                        }
                    }
                }
                guard let validLen = length else {
                    // Malformed header block without valid Content-Length: drop header and continue
                    buffer = Data(buffer[headerEnd.upperBound...])
                    continue
                }
                let bodyStart = headerEnd.upperBound
                let avail = buffer.distance(from: bodyStart, to: buffer.endIndex)
                guard avail >= validLen else { return nil }
                let bodyEnd = buffer.index(bodyStart, offsetBy: validLen)
                let body = Data(buffer[bodyStart..<bodyEnd])
                buffer = Data(buffer[bodyEnd...])
                if body.isEmpty { continue }
                return (body, .contentLength)
            }
            // Wait for complete header unless this is a stray non-JSON newline line
            if buffer.count > 4096, let nl = buffer.firstIndex(of: 0x0A) {
                buffer = Data(buffer[buffer.index(after: nl)...])
                continue
            }
            return nil
        }

        if let nl = buffer.firstIndex(of: 0x0A) {
            let lineData = Data(buffer[buffer.startIndex..<nl])
            buffer = Data(buffer[buffer.index(after: nl)...])
            if !lineData.isEmpty {
                return (lineData, .newlineJSON)
            }
        } else {
            return nil
        }
    }
    return nil
}

private func runMCPServer() {
    var buffer = Data()
    let stdinFD = FileHandle.standardInput.fileDescriptor
    var chunk = [UInt8](repeating: 0, count: 65536)
    let rpcQueue = OperationQueue()
    rpcQueue.name = "cua.macos.mcp.rpc"
    rpcQueue.maxConcurrentOperationCount = 4
    rpcQueue.qualityOfService = .userInitiated

    while true {
        let n = Darwin.read(stdinFD, &chunk, chunk.count)
        if n <= 0 {
            break
        }
        buffer.append(chunk, count: n)

        while let (frame, mode) = consumeNextJSONRPCFrame(from: &buffer) {
            guard let msg = try? JSONSerialization.jsonObject(with: frame) as? [String: Any] else {
                continue
            }
            let method = msg["method"] as? String
            if method == "tools/call" {
                rpcQueue.addOperation {
                    processJSONRPCMessage(msg, mode: mode)
                }
            } else {
                processJSONRPCMessage(msg, mode: mode)
            }
        }
    }
    rpcQueue.waitUntilAllOperationsAreFinished()
    CaptureManager.shared.closeStream()
    exit(0)
}

private nonisolated(unsafe) var gSignalSources: [DispatchSourceSignal] = []

private func installSafeShutdownSignals() {
    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    let q = DispatchQueue.global(qos: .userInitiated)
    for sig in [SIGINT, SIGTERM] {
        let src = DispatchSource.makeSignalSource(signal: sig, queue: q)
        src.setEventHandler {
            CaptureManager.shared.closeStream()
            exit(0)
        }
        src.resume()
        gSignalSources.append(src)
    }
}

@main
struct CUAMacOSMain {
    static func main() {
        installSafeShutdownSignals()

        let args = CommandLine.arguments
        if args.contains("--version") {
            print("cua 1.0.0 (macos-swift)")
            return
        }
        if args.contains("--unit-test") {
            var failures: [String] = []
            func expect(_ cond: Bool, _ label: String) {
                if !cond { failures.append(label) }
            }
            // Key alias resolution (underscore, hyphen, shorthand, opt modifier, unknown)
            expect(resolveKeySpec("Page_Down")?.code == 121, "Page_Down")
            expect(resolveKeySpec("page-up")?.code == 116, "page-up")
            expect(resolveKeySpec("pgdn")?.code == 121, "pgdn")
            expect(resolveKeySpec("BackSpace")?.code == 51, "BackSpace")
            expect(resolveKeySpec("Arrow_Down")?.code == 125, "Arrow_Down")
            expect(resolveKeySpec("cmd+a")?.code == 0 && resolveKeySpec("cmd+a")?.flags.contains(.maskCommand) == true, "cmd+a")
            expect(resolveKeySpec("opt+left")?.code == 123 && resolveKeySpec("opt+left")?.flags.contains(.maskAlternate) == true, "opt_modifier")
            expect(resolveKeySpec("cmd++")?.code == 24 && resolveKeySpec("cmd++")?.flags.contains(.maskShift) == true, "cmd++")
            expect(resolveKeySpec("__Unknown_Key__") == nil, "unknown_key_nil")

            // Text input role detection
            expect(isTextInputRole("AXTextField"), "AXTextField")
            expect(isTextInputRole("AXTextArea"), "AXTextArea")
            expect(isTextInputRole("AXComboBox"), "AXComboBox")
            expect(!isTextInputRole("AXButton"), "AXButton_not_input")

            // Honest text verification (rejects truncated head/tail and un-cleared concatenation)
            let promo = "Dozens of calm offline games for toddlers ages 2-5, with 7 free forever. Zero ads, zero subscriptions, and all island games unlocked with one purchase."
            expect(textValueMatches(readback: promo, expected: promo), "exact_match")
            expect(!textValueMatches(readback: "unlocked with one purchase.", expected: promo), "reject_truncated_head")
            expect(!textValueMatches(readback: "Dozens of calm offline games", expected: promo), "reject_truncated_tail")
            expect(!textValueMatches(readback: "OLD STALE TEXT " + promo, expected: promo), "reject_concatenated_stale")
            expect(textValueMatches(readback: "https://example.com/", expected: "example.com"), "url_norm_match")
            expect(textValueMatches(readback: "Line 1\r\n\r\nLine 2", expected: "Line 1\n\nLine 2"), "crlf_norm_match")
            expect(textValueMatches(readback: "Prefix: hello world", expected: "hello world", appended: true), "append_mode_match")
            expect(!textValueMatches(readback: "still non-empty", expected: "", appended: false), "empty_clear_rejects_nonempty")

            // Typing chunking across LF, CRLF, and multi-byte unicode
            let chunks = buildTypingChunks("Olá — 幼児\nLinha 2", maxUnits: 12)
            let hasReturnChunk = chunks.contains { if case .control(36) = $0 { return true }; return false }
            expect(hasReturnChunk, "newline_control_chunk")
            let crlfChunks = buildTypingChunks("Line A\r\nLine B", maxUnits: 12)
            let crlfReturnCount = crlfChunks.filter { if case .control(36) = $0 { return true }; return false }.count
            expect(crlfReturnCount == 1, "crlf_single_return_chunk")

            // Visible-region rect subtraction (overlapping occluders leave exact disjoint visible strips)
            let baseWin = CGRect(x: 0, y: 0, width: 1000, height: 800)
            let occ1 = CGRect(x: 0, y: 0, width: 600, height: 800)
            let occ2 = CGRect(x: 400, y: 0, width: 300, height: 800)
            let visStrips = subtractOccludingRects(baseWin, occluders: [occ1, occ2])
            let visArea = visStrips.reduce(0.0) { $0 + Double($1.width * $1.height) }
            expect(abs(visArea - 300.0 * 800.0) < 1.0, "subtract_overlapping_occluders_area")
            expect(subtractOccludingRects(baseWin, occluders: [baseWin]).isEmpty, "subtract_full_occlusion_empty")

            // 2-hop collapsed-container pruning (preserves 0px anchor -> visible popover, prunes collapsed drawers)
            expect(!shouldPruneCollapsedNode(parentTiny: false, isTiny: true, offWin: false), "prune_allow_first_tiny_hop")
            expect(!shouldPruneCollapsedNode(parentTiny: true, isTiny: false, offWin: false), "prune_keep_visible_popover_under_zero_anchor")
            expect(shouldPruneCollapsedNode(parentTiny: true, isTiny: true, offWin: false), "prune_collapsed_drawer_descendant")
            expect(shouldPruneCollapsedNode(parentTiny: true, isTiny: false, offWin: true), "prune_offscreen_under_tiny")

            // Multi-point continuous stroke sampling (2-point quintic ease vs multi-point linear uniform + total cap)
            let twoPtEase = buildStrokeSamples(points: [CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 0)], stepsPerSegment: 4, linear: false)
            expect(twoPtEase.count == 4 && abs(twoPtEase.last!.x - 100.0) < 0.01 && twoPtEase[0].x < 20.0, "stroke_two_point_quintic_ease")
            let polyLinear = buildStrokeSamples(points: [CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 0), CGPoint(x: 100, y: 100)], stepsPerSegment: 4, linear: true)
            expect(polyLinear.count == 8 && abs(polyLinear[0].x - 25.0) < 0.01 && abs(polyLinear[3].x - 100.0) < 0.01 && abs(polyLinear.last!.y - 100.0) < 0.01, "stroke_multipoint_linear_uniform")

            // Prepared-image hash determinism across identical Retina 2x captures (no false visual_changed)
            if let cs = CGColorSpace(name: CGColorSpace.sRGB),
               let rCtx = CGContext(data: nil, width: 200, height: 120, bitsPerComponent: 8, bytesPerRow: 200 * 4, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                rCtx.setFillColor(red: 0.2, green: 0.4, blue: 0.7, alpha: 1.0)
                rCtx.fill(CGRect(x: 0, y: 0, width: 200, height: 120))
                rCtx.setFillColor(red: 0.9, green: 0.3, blue: 0.2, alpha: 1.0)
                rCtx.fill(CGRect(x: 30, y: 20, width: 60, height: 40))
                if let rawRetina = rCtx.makeImage() {
                    let prepA = prepareCGImage(rawRetina, maxEdge: 1280, exactTargetSize: CGSize(width: 100, height: 60))
                    let prepB = prepareCGImage(rawRetina, maxEdge: 1280, exactTargetSize: CGSize(width: 100, height: 60))
                    let hA = CaptureManager.shared.hashCGImage64x64(prepA)
                    let hB = CaptureManager.shared.hashCGImage64x64(prepB)
                    expect(hA != nil && hA == hB, "prepared_retina_hash_deterministic")
                }
            }

            // Uniform flat frame detection (catches solid gray crashed renderer tabs with scrollbar border, rejects real UI)
            if let cs = CGColorSpace(name: CGColorSpace.sRGB),
               let flatCtx = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 64 * 4, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                flatCtx.setFillColor(red: 0.45, green: 0.45, blue: 0.45, alpha: 1.0)
                flatCtx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
                flatCtx.setFillColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1.0)
                flatCtx.fill(CGRect(x: 62, y: 0, width: 2, height: 64))
                if let flatCG = flatCtx.makeImage() {
                    expect(CaptureManager.shared.isUniformFlatFrame(flatCG), "flat_crashed_frame_detected")
                }
                flatCtx.setFillColor(red: 0.95, green: 0.95, blue: 0.95, alpha: 1.0)
                flatCtx.fill(CGRect(x: 0, y: 0, width: 32, height: 64))
                if let splitCG = flatCtx.makeImage() {
                    expect(!CaptureManager.shared.isUniformFlatFrame(splitCG), "non_flat_ui_frame_rejected")
                }
            }

            // Bounded stable-ID reset on SPA screen turnover (<20% non-tab overlap resets IDs back to e1..eN)
            let dummyEl = AXUIElementCreateSystemWide()
            func makeDummyEntry(_ title: String, _ x: CGFloat, isTab: Bool = false) -> AXElemEntry {
                AXElemEntry(id: "", element: dummyEl, role: isTab ? "AXTab" : "AXButton", subrole: "", title: title, value: "", rect: CGRect(x: x, y: 100, width: 80, height: 30), enabled: true, selected: false, inWebArea: !isTab, isTab: isTab, actions: [])
            }
            let testWID = 999_991
            _ = AXCache.shared.assignAndStore(windowID: testWID, rawEntries: [makeDummyEntry("TabA", 10, isTab: true), makeDummyEntry("Old1", 100), makeDummyEntry("Old2", 200), makeDummyEntry("Old3", 300), makeDummyEntry("Old4", 400)], allTabs: [], preserveIDs: false)
            let afterSmall = AXCache.shared.assignAndStore(windowID: testWID, rawEntries: [makeDummyEntry("TabA", 10, isTab: true), makeDummyEntry("Old1", 100), makeDummyEntry("Old2", 200), makeDummyEntry("Old3", 300), makeDummyEntry("Added", 500)], allTabs: [], preserveIDs: true)
            expect(afterSmall.first(where: { $0.title == "Old2" })?.id == "e3", "stable_id_preserved_on_small_diff")
            let afterTurnover = AXCache.shared.assignAndStore(windowID: testWID, rawEntries: [makeDummyEntry("TabA", 10, isTab: true), makeDummyEntry("New1", 100), makeDummyEntry("New2", 200), makeDummyEntry("New3", 300), makeDummyEntry("New4", 400)], allTabs: [], preserveIDs: true)
            expect(afterTurnover.first(where: { $0.title == "TabA" })?.id == "e1" && afterTurnover.last?.id == "e5", "stable_id_resets_on_spa_turnover")
            AXCache.shared.clear(windowID: testWID)

            // JSON-RPC framing with leading blank lines, spaces, Content-Type header, and case-insensitive Content-Length
            let body2 = "{\"jsonrpc\":\"2.0\",\"id\":2}"
            var buf = Data("\n  \r\n{\"jsonrpc\":\"2.0\",\"id\":1}\n\nContent-Type: application/json\r\ncontent-length: \(body2.utf8.count)\r\n\r\n\(body2)".utf8)
            let f1 = consumeNextJSONRPCFrame(from: &buf)
            let f2 = consumeNextJSONRPCFrame(from: &buf)
            expect(f1 != nil && String(data: f1!.0, encoding: .utf8) == "{\"jsonrpc\":\"2.0\",\"id\":1}", "framing_leading_ws_newline")
            expect(f2 != nil && f2!.1 == .contentLength && String(data: f2!.0, encoding: .utf8) == body2, "framing_content_type_and_length")
            expect(consumeNextJSONRPCFrame(from: &buf) == nil, "framing_empty_tail")

            // Multi-agent ConcurrencyCoordinator: PID lock exclusion, HID/PID epoch bumps, leases, and protected close
            let tmpCoordDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cua-unit-coord-\(getpid())-\(DispatchTime.now().uptimeNanoseconds)").path
            defer { try? FileManager.default.removeItem(atPath: tmpCoordDir) }
            let coord = ConcurrencyCoordinator(directory: tmpCoordDir)
            expect(ConcurrencyCoordinator.sanitizeAgentID("  Agent \"One\" \n ") == "Agent__One", "sanitize_agent_id")
            expect(ConcurrencyCoordinator.sanitizeAgentID("   ") == nil, "sanitize_blank_agent_id")

            let ep0 = coord.currentEpochs(forPID: 4242)
            let pLock1 = coord.acquirePIDLock(pid: 4242, timeoutSec: 1.0)
            expect(pLock1 != nil, "pid_lock_acquire")
            let ep1 = coord.currentEpochs(forPID: 4242)
            expect(ep1.pid == ep0.pid + 1 && ep1.hid == ep0.hid, "pid_lock_bumps_pid_epoch_only")
            // Contended PID lock must time out cleanly while held by another handle
            let pLockContended = coord.acquirePIDLock(pid: 4242, timeoutSec: 0.08)
            expect(pLockContended == nil, "pid_lock_mutual_exclusion")
            pLock1?.unlock()
            let pLockAfter = coord.acquirePIDLock(pid: 4242, timeoutSec: 0.5)
            expect(pLockAfter != nil, "pid_lock_reacquire_after_unlock")
            pLockAfter?.unlock()

            let hLock = coord.acquireHIDLock(timeoutSec: 1.0)
            expect(hLock != nil, "hid_lock_acquire")
            let ep2 = coord.currentEpochs(forPID: 4242)
            expect(ep2.hid == ep0.hid + 1, "hid_lock_bumps_hid_epoch")
            hLock?.unlock()

            let cA = coord.claimOrRefreshLease(windowID: 9001, appPID: 4242, agentID: "agent-a", requireOwnership: true)
            expect(cA.ok && cA.conflictOwner == nil, "lease_claim_agent_a")
            let cB = coord.claimOrRefreshLease(windowID: 9001, appPID: 4242, agentID: "agent-b", requireOwnership: true)
            expect(!cB.ok && cB.conflictOwner == "agent-a", "lease_conflict_agent_b")
            let cUntagged = coord.claimOrRefreshLease(windowID: 9001, appPID: 4242, agentID: nil, requireOwnership: true)
            expect(!cUntagged.ok && cUntagged.conflictOwner == "agent-a", "lease_conflict_untagged_writer")
            let cRead = coord.claimOrRefreshLease(windowID: 9001, appPID: 4242, agentID: "agent-b", requireOwnership: false)
            expect(cRead.ok && coord.allLeaseOwners()[9001] == "agent-a", "observe_does_not_steal_lease")
            expect(coord.protectedWindowIDs(excludingAgentID: nil).contains(9001), "protected_window_ids_includes_leased")
            expect(!coord.protectedWindowIDs(excludingAgentID: "agent-a").contains(9001), "protected_window_ids_excludes_self")
            let released = coord.releaseLeases(forAgentID: "agent-a")
            expect(released == [9001] && coord.allLeaseOwners()[9001] == nil, "release_leases_by_agent_id")

            // Ellipsis-aware browser title equivalence (Vivaldi middle-ellipsis, unread badge, 64-char prefix, distinct tabs)
            expect(titlesMatchForTabGuard(
                "Configurações da ação de conversão - Brinvia - Google Ads - Vivaldi",
                "Configurações da ação de conver… Brinvia - Google Ads - Vivaldi"
            ), "vivaldi_middle_ellipsis_match")
            expect(titlesMatchForTabGuard(
                "(3) Configurações da ação de conversão - Brinvia - Google Ads - Vivaldi",
                "Configurações da ação de conver… Brinvia - Google Ads - Vivaldi"
            ), "vivaldi_badge_plus_ellipsis_match")
            expect(!titlesMatchForTabGuard(
                "Configurações da ação de conversão - Brinvia - Google Ads - Vivaldi",
                "1 HORA - VMZ - Baka - YouTube - Vivaldi"
            ), "distinct_tab_rejected")

            // Per-PID FocusStealPreventer isolation across concurrent targets
            let fsp = FocusStealPreventer.shared
            fsp.disarm()
            fsp.beginLease(guardedPID: 99101, restorePID: 99000, maxSeconds: 2.0)
            fsp.beginLease(guardedPID: 99102, restorePID: 99000, maxSeconds: 2.0)
            expect(fsp.activeGuardedPIDsCount() == 2, "focus_guard_concurrent_pids")
            fsp.disarm(pid: 99101)
            expect(fsp.activeGuardedPIDsCount() == 1, "focus_guard_per_pid_disarm")
            fsp.disarm()
            expect(fsp.activeGuardedPIDsCount() == 0, "focus_guard_full_disarm")

            // Crop-before-scale prepareCGImage preserves exact requested crop dimensions
            if let cs = CGColorSpace(name: CGColorSpace.sRGB),
               let ctx = CGContext(data: nil, width: 2000, height: 1200, bitsPerComponent: 8, bytesPerRow: 2000 * 4, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
               let bigCG = ctx.makeImage() {
                let cropped = prepareCGImage(bigCG, maxEdge: 1000, exactTargetSize: CGSize(width: 1000, height: 600), crop: CGRect(x: 100, y: 50, width: 320, height: 240))
                expect(cropped.width == 320 && cropped.height == 240, "prepare_cgimage_crop_before_scale_dims")
            }

            // CGEvent timestamp must use CLOCK_UPTIME_RAW nanoseconds matching NSEvent.timestamp / systemUptime (not 24 MHz mach_absolute_time)
            if let testEv = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: CGPoint(x: 10, y: 10), mouseButton: .left) {
                testEv.timestamp = currentCGEventTimestampNs()
                if let nsEv = NSEvent(cgEvent: testEv) {
                    let up = ProcessInfo.processInfo.systemUptime
                    expect(abs(nsEv.timestamp - up) < 0.5, "cgevent_timestamp_matches_system_uptime")
                } else {
                    expect(false, "cgevent_to_nsevent_conversion")
                }
            }

            // AXCache nested-page loss detection (Vivaldi outer browser.html present while inner page vanished)
            AXCache.shared.clear(windowID: 998877)
            expect(!AXCache.shared.lostNestedPageContent(windowID: 998877), "nested_page_initial_false")
            AXCache.shared.setNestedPageOutcome(windowID: 998877, hasNestedWeb: true, pageContentCount: 12)
            expect(AXCache.shared.hadNestedWebArea(windowID: 998877), "nested_page_recorded")
            expect(!AXCache.shared.lostNestedPageContent(windowID: 998877), "nested_page_healthy")
            AXCache.shared.setNestedPageOutcome(windowID: 998877, hasNestedWeb: false, pageContentCount: 0)
            expect(AXCache.shared.lostNestedPageContent(windowID: 998877), "nested_page_loss_detected")
            AXCache.shared.clear(windowID: 998877)
            expect(!AXCache.shared.hadNestedWebArea(windowID: 998877), "nested_page_cleared")

            expect(toggleOrTabVerifyTimeoutMs(isTab: true, isTier1AX: true) == 220, "tab_verify_timeout_tier1")
            expect(toggleOrTabVerifyTimeoutMs(isTab: true, isTier1AX: false) == 340, "tab_verify_timeout_tier3")
            expect(toggleOrTabVerifyTimeoutMs(isTab: false, isTier1AX: true) == 140, "toggle_verify_timeout_tier1")
            expect(toggleOrTabVerifyTimeoutMs(isTab: false, isTier1AX: false) == 180, "toggle_verify_timeout_tier3")

            let fgClickChain: [[String: Any]] = [
                ["type": "click", "x": 100, "y": 100, "foreground": true],
                ["type": "wait_ms", "ms": 250],
                ["type": "click", "x": 100, "y": 140, "foreground": true],
                ["type": "wait_ms", "ms": 400]
            ]
            expect(shouldHoldForegroundAfterStep(actions: fgClickChain, currentIndex: 0, allowActivate: true), "fg_hold_before_wait_and_fg_click")
            expect(shouldHoldForegroundAfterStep(actions: fgClickChain, currentIndex: 1, allowActivate: true), "fg_hold_during_wait_before_fg_click")
            expect(!shouldHoldForegroundAfterStep(actions: fgClickChain, currentIndex: 2, allowActivate: true), "fg_release_before_trailing_wait")
            expect(!shouldHoldForegroundAfterStep(actions: fgClickChain, currentIndex: 0, allowActivate: false), "fg_hold_disabled_when_no_activate")

            let fgKeyChain: [[String: Any]] = [
                ["type": "click", "x": 100, "y": 100, "foreground": true],
                ["type": "wait_ms", "ms": 250],
                ["type": "key", "value": "down"],
                ["type": "key", "value": "return"]
            ]
            expect(shouldHoldForegroundAfterStep(actions: fgKeyChain, currentIndex: 0, allowActivate: true), "fg_hold_before_key_chain")
            expect(shouldHoldForegroundAfterStep(actions: fgKeyChain, currentIndex: 2, allowActivate: true), "fg_hold_between_keys")
            expect(!shouldHoldForegroundAfterStep(actions: fgKeyChain, currentIndex: 3, allowActivate: true), "fg_release_at_end_of_key_chain")

            let longWaitChain: [[String: Any]] = [
                ["type": "click", "x": 100, "y": 100, "foreground": true],
                ["type": "wait_ms", "ms": 2500],
                ["type": "click", "x": 100, "y": 140, "foreground": true]
            ]
            expect(!shouldHoldForegroundAfterStep(actions: longWaitChain, currentIndex: 0, allowActivate: true), "fg_release_before_long_wait")

            expect(isCustomWebDropdownTrigger(role: "AXGroup", inWebArea: true, hasPopup: true, hasExpandedAttr: false, size: CGSize(width: 140, height: 32)), "custom_web_dropdown_haspopup")
            expect(isCustomWebDropdownTrigger(role: "AXGenericElement", inWebArea: true, hasPopup: false, hasExpandedAttr: true, size: CGSize(width: 140, height: 32)), "custom_web_dropdown_expanded")
            expect(!isCustomWebDropdownTrigger(role: "AXGroup", inWebArea: true, hasPopup: false, hasExpandedAttr: false, size: CGSize(width: 140, height: 32)), "custom_web_dropdown_reject_plain_div")
            expect(!isCustomWebDropdownTrigger(role: "AXGroup", inWebArea: true, hasPopup: false, hasExpandedAttr: true, size: CGSize(width: 400, height: 300)), "custom_web_dropdown_reject_tall_accordion")
            expect(!isCustomWebDropdownTrigger(role: "AXGroup", inWebArea: false, hasPopup: true, hasExpandedAttr: true, size: CGSize(width: 140, height: 32)), "custom_web_dropdown_reject_non_web")

            let payload: [String: Any] = ["ok": failures.isEmpty, "failures": failures]
            if let d = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted]),
               let s = String(data: d, encoding: .utf8) {
                print(s)
            }
            exit(failures.isEmpty ? 0 : 1)
        }
        if args.contains("--self-check") {
            let info: [String: Any] = [
                "ax_trusted": AXIsProcessTrusted(),
                "sc_access": CGPreflightScreenCaptureAccess(),
                "skylight_available": SkyLightBridge.shared.isAvailable,
                "skylight_post_to_pid": SkyLightBridge.shared.hasPostToPid,
                "skylight_focus_without_raise": SkyLightBridge.shared.hasFocusWithoutRaise,
                "skylight_auth_msg": SkyLightBridge.shared.hasAuthMessage,
                "skylight_hw_capture": SkyLightBridge.shared.hasHWCapture,
                "ax_get_window": SkyLightBridge.shared.hasAXGetWindow,
                "windows_count": listDesktopWindows().count
            ]
            if let d = try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted]),
               let s = String(data: d, encoding: .utf8) {
                print(s)
            }
            return
        }
        _ = MainActor.assumeIsolated {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            app.finishLaunching()
            FocusStealPreventer.shared.installObserverIfNeeded()
            return app
        }

        if let idx = args.firstIndex(of: "--cli"), idx + 1 < args.count {
            let raw = args[idx + 1]
            guard let data = raw.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tool = obj["tool"] as? String else {
                fputs("Usage: --cli '{\"tool\":\"cua_windows\",\"args\":{}}'\n", stderr)
                exit(2)
            }
            let toolArgs = obj["args"] as? [String: Any] ?? [:]
            DispatchQueue.global(qos: .userInitiated).async {
                let res = handleToolCall(name: tool, args: toolArgs)
                if let out = try? JSONSerialization.data(withJSONObject: res, options: [.prettyPrinted]),
                   let s = String(data: out, encoding: .utf8) {
                    print(s)
                }
                CaptureManager.shared.closeStream()
                exit(0)
            }
            MainActor.assumeIsolated {
                NSApplication.shared.run()
            }
            return
        }

        // Default or --mcp mode: accessory NSApplication (allows non-activating cursor overlay) + AppKit event loop
        DispatchQueue.global(qos: .userInitiated).async {
            runMCPServer()
        }
        Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { _ in
            CaptureManager.shared.reapIdleStreams()
        }
        MainActor.assumeIsolated {
            NSApplication.shared.run()
        }
    }
}
