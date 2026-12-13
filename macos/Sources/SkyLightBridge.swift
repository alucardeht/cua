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

typealias CGSMainConnFn = @convention(c) () -> UInt32
typealias CGSSetWinLevelFn = @convention(c) (UInt32, UInt32, Int32) -> Int32
typealias SLSGetWindowOwnerFn = @convention(c) (UInt32, UInt32, UnsafeMutablePointer<UInt32>) -> Int32
typealias SLSGetConnectionPSNFn = @convention(c) (UInt32, UnsafeMutableRawPointer) -> Int32
typealias SLPSGetFrontProcessFn = @convention(c) (UnsafeMutableRawPointer) -> Int32
typealias GetProcessForPIDFn = @convention(c) (Int32, UnsafeMutableRawPointer) -> Int32
typealias GetProcessPIDFn = @convention(c) (UnsafeRawPointer, UnsafeMutablePointer<Int32>) -> Int32
typealias SLPSPostEventRecordToFn = @convention(c) (UnsafeRawPointer, UnsafePointer<UInt8>) -> Int32
typealias SLEventPostToPidFn = @convention(c) (Int32, CGEvent) -> Void
typealias SLEventSetIntFieldFn = @convention(c) (CGEvent, UInt32, Int64) -> Void
typealias CGEventSetWinLocFn = @convention(c) (CGEvent, Double, Double) -> Void
typealias SLSHWCaptureWindowListFn = @convention(c) (Int32, UnsafeMutablePointer<UInt32>, Int32, UInt32) -> Unmanaged<CFArray>?
typealias AXGetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError

let kWindowServerInvalidConnection: Int32 = 1002
let kHWCaptureIgnoreGlobalClipShape: UInt32 = 1 << 11
let kHWCaptureBestResolution: UInt32 = 1 << 8
let kHWCaptureShadowFreeNominal: UInt32 = 0x0218

final class SkyLightBridge: @unchecked Sendable {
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
        hwCaptureFn = sym([sl, cg], ["SLSHWCaptureWindowList", "CGSHWCaptureWindowList"])
        axGetWindowFn = sym([asvc, rtldDefault], ["_AXUIElementGetWindow"])
    }

    var isAvailable: Bool { mainConnFn != nil && setWinLevelFn != nil }
    var hasPostToPid: Bool { postToPidFn != nil }
    var hasFocusWithoutRaise: Bool { postEventRecordToFn != nil && getFrontProcessFn != nil && (getConnectionPSNFn != nil || getProcessForPIDFn != nil) }
    var hasAuthMessage: Bool { false }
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

    /// Returns `true` when delivered via SkyLight `SLEventPostToPid`, `false` when using public fallback.
    @discardableResult
    func postEventToPid(_ ev: CGEvent, pid: Int32, attachAuthMessage: Bool = false) -> Bool {
        _ = attachAuthMessage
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
        return asCGImage(first as CFTypeRef)
    }

    func axWindowID(for element: AXUIElement) -> Int? {
        guard let getter = axGetWindowFn else { return nil }
        var wid: CGWindowID = 0
        guard getter(element, &wid) == .success, wid > 0 else { return nil }
        return Int(wid)
    }
}

let kFieldEventNumber: UInt32 = 0
let kFieldClickState: UInt32 = 1
let kFieldButtonNumber: UInt32 = 3
let kFieldMouseSubtype: UInt32 = 7
let kFieldTargetPid: UInt32 = 40
let kFieldWindowNumber: UInt32 = 51
let kFieldClickGroupID: UInt32 = 58
let kFieldWindowUnderPointer: UInt32 = 91
let kFieldWindowCanHandle: UInt32 = 92

// MARK: - Window Metadata Helpers

struct WinInfo {
    let windowID: Int
    let pid: Int32
    let appName: String
    let title: String
    let bounds: CGRect
    let layer: Int
    let onScreen: Bool
}

func listDesktopWindows(includeOffscreen: Bool = false) -> [WinInfo] {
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

func findWindow(_ windowID: Int) -> WinInfo? {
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

