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

// MARK: - SkyLight Background & Verified Input Engine

let keyNameToCode: [String: CGKeyCode] = [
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

func resolveKeySpec(_ spec: String) -> (code: CGKeyCode, flags: CGEventFlags)? {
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

func parseModifierFlags(_ modifiers: [String]) -> CGEventFlags {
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

func parseModifiersFromStep(_ step: [String: Any]) -> CGEventFlags {
    if let mods = step["modifiers"] as? [String] {
        return parseModifierFlags(mods)
    }
    if let modStr = step["modifiers"] as? String {
        return parseModifierFlags(modStr.split(separator: ",").map(String.init))
    }
    return []
}


func withBackgroundWindowFocus<T>(winInfo: WinInfo, _ body: () -> T) -> T {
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

func stampWindowEvent(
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

func mouseButtonParams(_ button: String) -> (btn: CGMouseButton, down: CGEventType, dragged: CGEventType, up: CGEventType, btnNum: Int64) {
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
func currentCGEventTimestampNs() -> CGEventTimestamp {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
}

func skyLightBackgroundClick(
    winInfo: WinInfo,
    relPoint: CGPoint,
    button: String = "left",
    doubleClick: Bool = false,
    modifiers: CGEventFlags = [],
    manageFocus: Bool = true,
    sendPrimer: Bool = true,
    holdMs: Int = 0
) -> Bool {
    guard let src = CGEventSource(stateID: .hidSystemState) else { return false }
    let absPt = CGPoint(x: winInfo.bounds.origin.x + relPoint.x, y: winInfo.bounds.origin.y + relPoint.y)
    let stampedTarget = SkyLightBridge.shared.isWindowLocationLocal ? relPoint : absPt
    let offScreen = offScreenPrimerPoint()
    let groupID = Int64(DispatchTime.now().uptimeNanoseconds & 0x7FFF_FFFF)
    let spec = mouseButtonParams(button)
    let clampedHoldMs = max(0, min(3000, holdMs))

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
        let downHoldUs: useconds_t = clampedHoldMs > 0 ? useconds_t(clampedHoldMs * 1000) : (sendPrimer ? 20_000 : 12_000)
        for pairIdx in 1...pairs {
            guard let downEv = CGEvent(mouseEventSource: src, mouseType: spec.down, mouseCursorPosition: absPt, mouseButton: spec.btn),
                  let upEv = CGEvent(mouseEventSource: src, mouseType: spec.up, mouseCursorPosition: absPt, mouseButton: spec.btn) else {
                return false
            }
            stampWindowEvent(downEv, pid: winInfo.pid, windowID: winInfo.windowID, stampedLoc: stampedTarget, phase: 3, clickState: Int64(pairIdx), buttonNumber: spec.btnNum, subtype: 3, clickGroupID: groupID, flags: modifiers)
            stampWindowEvent(upEv, pid: winInfo.pid, windowID: winInfo.windowID, stampedLoc: stampedTarget, phase: 3, clickState: Int64(pairIdx), buttonNumber: spec.btnNum, subtype: 3, clickGroupID: groupID, flags: modifiers)
            downEv.timestamp = currentCGEventTimestampNs()
            SkyLightBridge.shared.postEventToPid(downEv, pid: winInfo.pid, attachAuthMessage: false)
            usleep(downHoldUs)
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

func buildStrokeSamples(points: [CGPoint], stepsPerSegment: Int, linear: Bool, maxTotalSteps: Int = 240) -> [CGPoint] {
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

func skyLightBackgroundDrag(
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

func skyLightBackgroundHover(winInfo: WinInfo, relPoint: CGPoint, matchedElem: AXUIElement? = nil) -> (ok: Bool, tier: String) {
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
        cur = asAXUIElement(copyAXAttr(el, kAXParentAttribute))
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

func stampKeyboardWindowFields(_ ev: CGEvent, pid: Int32, windowID: Int) {
    SkyLightBridge.shared.setIntegerField(ev, field: kFieldTargetPid, value: Int64(pid))
    if windowID > 0 {
        let wid64 = Int64(windowID)
        SkyLightBridge.shared.setIntegerField(ev, field: kFieldWindowNumber, value: wid64)
        SkyLightBridge.shared.setIntegerField(ev, field: kFieldWindowUnderPointer, value: wid64)
        SkyLightBridge.shared.setIntegerField(ev, field: kFieldWindowCanHandle, value: wid64)
    }
}

func postKeyChordBackground(winInfo: WinInfo, spec: String, globalHID: Bool = false, manageFocus: Bool = true, holdMs: Int = 0) -> Bool {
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

enum TypingChunk {
    case text([UInt16])
    case control(CGKeyCode)
}

func buildTypingChunks(_ text: String, maxUnits: Int = 16) -> [TypingChunk] {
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

struct TypingDispatchResult {
    let ok: Bool
    let userTypedDuring: Bool
}

func postUnicodeTextBackgroundDetailed(
    pid: Int32,
    windowID: Int,
    text: String,
    globalHID: Bool = false,
    chunkUnits: Int? = nil,
    interChunkUs: useconds_t? = nil,
    shiftEnterNewlines: Bool = false,
    abortOnUserTyping: Bool = true
) -> TypingDispatchResult {
    guard !text.isEmpty else { return TypingDispatchResult(ok: true, userTypedDuring: false) }
    let src = CGEventSource(stateID: globalHID ? .hidSystemState : .privateState) ?? CGEventSource(stateID: .hidSystemState)
    guard let eventSrc = src else { return TypingDispatchResult(ok: false, userTypedDuring: false) }
    let hasNewline = text.unicodeScalars.contains("\n") || text.unicodeScalars.contains("\r")
    let isLongOrMultiline = text.utf16.count > 40 || hasNewline
    let maxUnits = chunkUnits ?? (isLongOrMultiline ? 12 : 16)
    let holdUs: useconds_t = isLongOrMultiline ? 4_000 : 3_000
    let gapUs: useconds_t = interChunkUs ?? (isLongOrMultiline ? 6_000 : 2_000)
    let chunks = buildTypingChunks(text, maxUnits: maxUnits)
    let startWall = Date()
    var detectedUserTyping = false

    func checkPhysicalUserKeystroke() -> Bool {
        guard !globalHID else { return false }
        let elapsed = Date().timeIntervalSince(startWall)
        guard elapsed >= 0.025 else { return false }
        let keyIdle = recentPhysicalKeyboardSeconds()
        return keyIdle < (elapsed - 0.015) && keyIdle < 0.25
    }

    for (idx, chunk) in chunks.enumerated() {
        if idx > 0 && checkPhysicalUserKeystroke() {
            detectedUserTyping = true
            if abortOnUserTyping {
                return TypingDispatchResult(ok: false, userTypedDuring: true)
            }
        }
        let down: CGEvent?
        let up: CGEvent?
        let isControl: Bool
        var evFlags: CGEventFlags = []
        switch chunk {
        case .control(let vKey):
            down = CGEvent(keyboardEventSource: eventSrc, virtualKey: vKey, keyDown: true)
            up = CGEvent(keyboardEventSource: eventSrc, virtualKey: vKey, keyDown: false)
            isControl = true
            if vKey == 36 && shiftEnterNewlines {
                evFlags = .maskShift
            }
        case .text(var units):
            down = CGEvent(keyboardEventSource: eventSrc, virtualKey: 0, keyDown: true)
            up = CGEvent(keyboardEventSource: eventSrc, virtualKey: 0, keyDown: false)
            down?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
            isControl = false
        }
        guard let dEv = down, let uEv = up else { return TypingDispatchResult(ok: false, userTypedDuring: detectedUserTyping) }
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
            SkyLightBridge.shared.postEventToPid(dEv, pid: pid, attachAuthMessage: false)
            usleep(holdUs)
            uEv.timestamp = currentCGEventTimestampNs()
            SkyLightBridge.shared.postEventToPid(uEv, pid: pid, attachAuthMessage: false)
        }
        usleep(isControl ? max(gapUs, 18_000) : gapUs)
    }
    if checkPhysicalUserKeystroke() {
        detectedUserTyping = true
    }
    return TypingDispatchResult(ok: true, userTypedDuring: detectedUserTyping)
}

func postUnicodeTextBackground(
    pid: Int32,
    windowID: Int,
    text: String,
    globalHID: Bool = false,
    chunkUnits: Int? = nil,
    interChunkUs: useconds_t? = nil,
    shiftEnterNewlines: Bool = false
) -> Bool {
    return postUnicodeTextBackgroundDetailed(
        pid: pid,
        windowID: windowID,
        text: text,
        globalHID: globalHID,
        chunkUnits: chunkUnits,
        interChunkUs: interChunkUs,
        shiftEnterNewlines: shiftEnterNewlines,
        abortOnUserTyping: false
    ).ok
}

func postMouseEventHID(type: CGEventType, button: CGMouseButton, absPoint: CGPoint, clickState: Int64 = 1, flags: CGEventFlags = [], deltaX: Int64 = 0, deltaY: Int64 = 0) -> Bool {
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


func verifyToggleOrTabChanged(element: AXUIElement, role: String, winInfo: WinInfo, beforeVal: String, beforeSel: Bool, beforeTitle: String, timeoutMs: Int = 140) -> Bool {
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

let hitTestClickableRoles: Set<String> = [
    "AXButton", "AXLink", "AXMenuItem", "AXTab", "AXCheckBox",
    "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXDisclosureTriangle", "AXSegmentedControl"
]

func performAXHitTestPress(winInfo: WinInfo, absX: CGFloat, absY: CGFloat, actionName: String = "AXPress") -> (ok: Bool, tier: String) {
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
        if let parent = asAXUIElement(copyAXAttr(cur, kAXParentAttribute)) {
            cur = parent
        } else {
            break
        }
    }
    return (false, "none")
}

func selectAXContainerIfSupported(_ element: AXUIElement) -> Bool {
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
        cur = asAXUIElement(copyAXAttr(el, kAXParentAttribute))
    }
    return false
}

let kScrollContainerAttrNames: CFArray = [
    kAXRoleAttribute,
    kAXPositionAttribute,
    kAXSizeAttribute,
    kAXChildrenAttribute
] as CFArray

let kScrollNodeAttrNames: CFArray = [
    kAXPositionAttribute,
    kAXSizeAttribute,
    kAXChildrenAttribute
] as CFArray

func didRectMoveForScroll(before: CGRect?, after: CGRect?, vertical: Bool, minDeltaPt: CGFloat = 2.0) -> Bool {
    guard let b = before, let a = after else { return false }
    if vertical {
        return abs(a.minY - b.minY) >= minDeltaPt || abs(a.maxY - b.maxY) >= minDeltaPt
    }
    return abs(a.minX - b.minX) >= minDeltaPt || abs(a.maxX - b.maxX) >= minDeltaPt
}

/// Reveal-scroll via AXScrollToVisible for Chromium/Electron pages that drop background wheel events.
func performAXRevealScroll(winInfo: WinInfo, absPt: CGPoint, matched: AXElemEntry?, dyLines: Int, dxLines: Int) -> Bool {
    // Skip expensive AX tree walk on visual canvas/game windows with no accessible DOM
    if AXCache.shared.getEntries(windowID: winInfo.windowID).count < 3 {
        return false
    }
    let appElem = AXUIElementCreateApplication(winInfo.pid)
    AXUIElementSetMessagingTimeout(appElem, 0.8)

    var container: AXUIElement? = nil
    var usedCachedWebArea = false

    // Prefer an inner AXScrollArea directly under absPt (for multi-pane SPAs) before falling back to root AXWebArea.
    var hitSeed: AXUIElement? = matched?.element
    if hitSeed == nil {
        var hit: AXUIElement?
        if AXUIElementCopyElementAtPosition(appElem, Float(absPt.x), Float(absPt.y), &hit) == .success {
            hitSeed = hit
        }
    }
    var walkCur = hitSeed
    for _ in 0..<30 {
        guard let el = walkCur else { break }
        let r = copyAXString(el, kAXRoleAttribute)
        if r == "AXScrollArea", let rc = copyAXRect(el),
           rc.intersection(winInfo.bounds).width >= 60,
           rc.intersection(winInfo.bounds).height >= 60,
           Double(rc.width * rc.height) >= 15_000,
           let ch = copyAXAttr(el, kAXChildrenAttribute) as? [AXUIElement], !ch.isEmpty {
            container = el
            usedCachedWebArea = true
            break
        }
        if r == "AXWebArea" {
            break
        }
        walkCur = asAXUIElement(copyAXAttr(el, kAXParentAttribute))
    }

    if container == nil, (matched == nil || matched?.inWebArea == true), let cachedWeb = AXCache.shared.getLastWebArea(windowID: winInfo.windowID) {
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
        var cur = hitSeed
        for _ in 0..<40 {
            guard let el = cur else { break }
            let r = copyAXString(el, kAXRoleAttribute)
            if r == "AXScrollArea" || r == "AXWebArea" {
                container = el
                break
            }
            cur = asAXUIElement(copyAXAttr(el, kAXParentAttribute))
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
                if let posVal = asAXValue(unwrapAXValueIfValid(arr[1])),
                   let szVal = asAXValue(unwrapAXValueIfValid(arr[2])) {
                    var pt = CGPoint.zero
                    var sz = CGSize.zero
                    if AXValueGetValue(posVal, .cgPoint, &pt),
                       AXValueGetValue(szVal, .cgSize, &sz),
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
            if let posVal = asAXValue(unwrapAXValueIfValid(arr[0])),
               let szVal = asAXValue(unwrapAXValueIfValid(arr[1])) {
                var pt = CGPoint.zero
                var sz = CGSize.zero
                if AXValueGetValue(posVal, .cgPoint, &pt),
                   AXValueGetValue(szVal, .cgSize, &sz),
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

    let vertical = (direction == "up" || direction == "down")

    // Pick a visible anchor inside the same pane/column as absPt to verify actual scroll movement.
    var anchorEl: AXUIElement? = nil
    var bestAnchorScore = Double.greatestFiniteMagnitude
    for nd in nodes where nd.isLeaf {
        let r = nd.rect
        let isSliver = vertical ? (r.height <= 1.5) : (r.width <= 1.5)
        guard !isSliver, viewport.intersects(r), r.width >= 10, r.height >= 10 else { continue }
        let dist = hypot(Double(r.midX - absPt.x), Double(r.midY - absPt.y))
        if dist < bestAnchorScore {
            bestAnchorScore = dist
            anchorEl = nd.el
        }
    }

    func attemptRevealAndVerify(_ target: AXUIElement) -> Bool {
        let targetBefore = copyAXRect(target)
        let anchorBefore = anchorEl.flatMap { copyAXRect($0) }
        guard AXUIElementPerformAction(target, "AXScrollToVisible" as CFString) == .success else {
            return false
        }
        usleep(45_000)
        let targetAfter = copyAXRect(target)
        let anchorAfter = anchorEl.flatMap { copyAXRect($0) }
        return didRectMoveForScroll(before: targetBefore, after: targetAfter, vertical: vertical)
            || didRectMoveForScroll(before: anchorBefore, after: anchorAfter, vertical: vertical)
    }

    // 1. Pick element whose off-viewport edge is closest to target distance, strongly preferring the column at absPt.
    var bestGeoIdx: Int? = nil
    var bestScore = Double.greatestFiniteMagnitude
    for (i, nd) in nodes.enumerated() {
        let r = nd.rect
        let edge: Double
        let goal: Double
        let beyond: Bool
        let fits: Bool
        let crossPenalty: Double
        switch direction {
        case "down":
            edge = Double(r.maxY); goal = Double(viewport.maxY) + distancePts
            beyond = edge > Double(viewport.maxY) + 1.0; fits = r.height <= viewport.height
            let inCol = absPt.x >= r.minX - 40 && absPt.x <= r.maxX + 40
            crossPenalty = inCol ? 0.0 : Double(abs(r.midX - absPt.x)) * 2.5 + 300.0
        case "up":
            edge = Double(r.minY); goal = Double(viewport.minY) - distancePts
            beyond = edge < Double(viewport.minY) - 1.0; fits = r.height <= viewport.height
            let inCol = absPt.x >= r.minX - 40 && absPt.x <= r.maxX + 40
            crossPenalty = inCol ? 0.0 : Double(abs(r.midX - absPt.x)) * 2.5 + 300.0
        case "right":
            edge = Double(r.maxX); goal = Double(viewport.maxX) + distancePts
            beyond = edge > Double(viewport.maxX) + 1.0; fits = r.width <= viewport.width
            let inRow = absPt.y >= r.minY - 40 && absPt.y <= r.maxY + 40
            crossPenalty = inRow ? 0.0 : Double(abs(r.midY - absPt.y)) * 2.5 + 300.0
        default:
            edge = Double(r.minX); goal = Double(viewport.minX) - distancePts
            beyond = edge < Double(viewport.minX) - 1.0; fits = r.width <= viewport.width
            let inRow = absPt.y >= r.minY - 40 && absPt.y <= r.maxY + 40
            crossPenalty = inRow ? 0.0 : Double(abs(r.midY - absPt.y)) * 2.5 + 300.0
        }
        guard beyond && fits else { continue }
        let score = abs(edge - goal) + crossPenalty
        if score < bestScore {
            bestScore = score
            bestGeoIdx = i
        }
    }
    if let pick = bestGeoIdx, attemptRevealAndVerify(nodes[pick].el) {
        return true
    }

    // 2. Chromium clamps off-screen nodes to <=1.5pt edge slivers; pick k-th sliver in document order (preferring same column)
    var clampedIndices: [Int] = []
    var sameColClamped: [Int] = []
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
            let inBand = vertical
                ? (absPt.x >= r.minX - 60 && absPt.x <= r.maxX + 60)
                : (absPt.y >= r.minY - 60 && absPt.y <= r.maxY + 60)
            if inBand {
                sameColClamped.append(i)
            }
        } else if !isSliver && viewport.intersects(r) {
            visibleCenters.append(vertical ? r.midY : r.midX)
        }
    }
    let activeClamped = !sameColClamped.isEmpty ? sameColClamped : clampedIndices
    guard !activeClamped.isEmpty else { return false }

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
        ? max(0, activeClamped.count - k)
        : min(activeClamped.count - 1, k - 1)
    let targetNode = nodes[activeClamped[clampedPickPos]].el
    return attemptRevealAndVerify(targetNode)
}

func anyHIDIdleSeconds() -> Double {
    // kCGAnyInputEventType (~0 = 0xFFFFFFFF); CGEventType.null is kCGEventNull (0) and NEVER updates on user input.
    if let anyType = CGEventType(rawValue: UInt32.max) {
        return CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: anyType)
    }
    return recentPhysicalUserInputSeconds()
}

func shouldHoldForegroundAfterStep(actions: [[String: Any]], currentIndex: Int, allowActivate: Bool) -> Bool {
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

func runTier4ForegroundAssist(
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

