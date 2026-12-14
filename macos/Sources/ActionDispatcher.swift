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

func detectUserSwitchedTab(winInfo: WinInfo, prevEntries: [AXElemEntry], prevTitle: String?, actions: [[String: Any]]) -> String? {
    guard knownBrowserAppNames.contains(winInfo.appName),
          let prevRaw = prevTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !prevRaw.isEmpty,
          !prevEntries.isEmpty else {
        return nil
    }
    let nonMutatingKinds: Set<String> = ["wait_ms", "wait_text", "wait_gone", "wait_change", "capture", "annotate"]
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

// MARK: - Unit-Testable Dispatch Policies

struct TypeReadbackOutcome: Equatable {
    let ok: Bool
    let tier: String
    let detail: String?
}

func evaluateTypeReadbackOutcome(
    readback: String,
    expected: String,
    beforeVal: String,
    appended: Bool,
    submit: Bool,
    isSecret: Bool,
    userTypedDuring: Bool,
    titleChanged: Bool,
    nowFocused: Bool
) -> TypeReadbackOutcome {
    let matched = isSecret
        ? (nowFocused && (expected.isEmpty || !readback.isEmpty))
        : textValueMatches(readback: readback, expected: expected, appended: appended)
    if matched {
        return TypeReadbackOutcome(ok: true, tier: "tier3_skylight_type_verified", detail: nil)
    }
    if userTypedDuring {
        return TypeReadbackOutcome(
            ok: false,
            tier: "tier3_type_user_interfered",
            detail: describeTextMismatch(readback: readback, expected: expected, isSecret: isSecret)
        )
    }
    if submit {
        if titleChanged || nowFocused {
            return TypeReadbackOutcome(ok: true, tier: "tier3_skylight_type", detail: nil)
        }
        return TypeReadbackOutcome(
            ok: false,
            tier: "tier3_type_unverified",
            detail: describeTextMismatch(readback: readback, expected: expected, isSecret: isSecret)
        )
    }
    let trimmedAfter = readback.trimmingCharacters(in: .whitespacesAndNewlines)
    let tier = (!trimmedAfter.isEmpty && readback != beforeVal) ? "tier3_type_truncated" : "tier3_type_unverified"
    return TypeReadbackOutcome(
        ok: false,
        tier: tier,
        detail: describeTextMismatch(readback: readback, expected: expected, isSecret: isSecret)
    )
}

func shouldRequireKeyboardIdleForAction(kind: String) -> Bool {
    return kind == "type" || kind == "set_value" || kind == "key"
}

func resolveTargetWaitBudgetMs(explicitWaitForMs: Int?, hadMutatingStep: Bool, isOptional: Bool) -> Int {
    if let explicit = explicitWaitForMs {
        return max(0, min(10_000, explicit))
    }
    if isOptional {
        return 0
    }
    return hadMutatingStep ? 1500 : 0
}

func formatOverlayActionStatus(verb: String, target: String?, stepIndex: Int, totalSteps: Int) -> String {
    let cleanTarget = (target ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let clipped: String
    if cleanTarget.isEmpty {
        clipped = ""
    } else if cleanTarget.count > 22 {
        clipped = " " + String(cleanTarget.prefix(21)) + "…"
    } else {
        clipped = " " + cleanTarget
    }
    let suffix = totalSteps > 1 ? " (\(stepIndex + 1)/\(totalSteps))" : ""
    return "\(verb)\(clipped)\(suffix)"
}

// MARK: - Step Target Context

private struct StepTargetContext {
    let step: [String: Any]
    let stepIdx: Int
    let kind: String
    let nextKind: String
    let eid: String?
    let query: String?
    let role: String?
    let nth: Int
    let hasExplicitCoords: Bool
    var matched: AXElemEntry?
    var liveMatchedAbsRect: CGRect?
    var relX: Double?
    var relY: Double?
    private var cachedMatchedActions: [String]? = nil

    init(
        step: [String: Any],
        stepIdx: Int,
        kind: String,
        nextKind: String,
        eid: String?,
        query: String?,
        role: String?,
        nth: Int,
        hasExplicitCoords: Bool,
        matched: AXElemEntry?,
        winInfo: WinInfo,
        invSX: CGFloat,
        invSY: CGFloat
    ) {
        self.step = step
        self.stepIdx = stepIdx
        self.kind = kind
        self.nextKind = nextKind
        self.eid = eid
        self.query = query
        self.role = role
        self.nth = nth
        self.hasExplicitCoords = hasExplicitCoords
        self.matched = matched
        if let m = matched, let lr = copyAXRect(m.element), lr.width > 0, lr.height > 0 {
            self.liveMatchedAbsRect = lr
        }
        var rx: Double? = (step["x"] as? NSNumber).map { $0.doubleValue * Double(invSX) }
        var ry: Double? = (step["y"] as? NSNumber).map { $0.doubleValue * Double(invSY) }
        if rx == nil || ry == nil, let m = matched {
            let r: CGRect
            if let lr = self.liveMatchedAbsRect {
                r = CGRect(
                    x: lr.origin.x - winInfo.bounds.origin.x,
                    y: lr.origin.y - winInfo.bounds.origin.y,
                    width: lr.width,
                    height: lr.height
                )
            } else {
                r = m.rect
            }
            rx = Double(r.midX)
            ry = Double(r.midY)
        }
        self.relX = rx
        self.relY = ry
    }

    mutating func getMatchedActions() -> [String] {
        if let cached = cachedMatchedActions { return cached }
        let resolved = matched.map { resolvedAXActions(for: $0) } ?? []
        cachedMatchedActions = resolved
        return resolved
    }

    func currentRelRect(for m: AXElemEntry, winBounds: CGRect) -> CGRect {
        if let lr = liveMatchedAbsRect {
            return CGRect(
                x: lr.origin.x - winBounds.origin.x,
                y: lr.origin.y - winBounds.origin.y,
                width: lr.width,
                height: lr.height
            )
        }
        return m.rect
    }

    func isOutOfViewport(_ m: AXElemEntry, winBounds: CGRect) -> Bool {
        let r = currentRelRect(for: m, winBounds: winBounds)
        return r.minX < 2 || r.minY < 2 || r.maxX > winBounds.width - 2 || r.maxY > winBounds.height - 2
    }
}

// MARK: - Batch Action Session

private final class BatchActionSession {
    let winInfo: WinInfo
    let actions: [[String: Any]]
    let allowActivate: Bool
    let maxEdge: Int
    let stopOnError: Bool
    let agentID: String?
    let nonMutatingKinds: Set<String> = ["wait_ms", "wait_text", "wait_gone", "wait_change", "capture", "annotate"]

    var coordSpace: CGSize = .zero
    var invSX: CGFloat = 1.0
    var invSY: CGFloat = 1.0

    var logs: [[String: Any]] = []
    var captures: [(CGImage, String)] = []
    var cacheDirty = false
    var axFresh = false
    var hadCanvasDraw = false
    var hadMutatingStep = false

    // Lazy per-PID coordination lock (Level 2); released before any Level 1 HID lock or long wait to keep AB-BA deadlocks impossible
    private var pidLockHandle: FileLockHandle? = nil

    // Batch-level focus lease & Chromium (-1,-1) primer state so multi-step forms/modals avoid per-step focus churn
    private var batchFocusActive = false
    private var batchFrontPID: Int32? = nil
    private var batchPrevKeyWID: UInt32? = nil
    private var batchSamePidPrevKeyWID: UInt32? = nil
    private var batchActivatedWithoutRaise = false
    var windowPrimed = false

    // Batch-level foreground assist state
    var batchFgActive = false
    private var batchFgHidLock: FileLockHandle? = nil
    private var batchFgPidLock: FileLockHandle? = nil
    private var batchFgPrevPID: Int32? = nil
    private var batchFgOrigCursor: CGPoint? = nil
    private var batchFgLastWarp: CGPoint? = nil

    init(
        winInfo: WinInfo,
        actions: [[String: Any]],
        allowActivate: Bool,
        maxEdge: Int,
        stopOnError: Bool,
        agentID: String?
    ) {
        self.winInfo = winInfo
        self.actions = actions
        self.allowActivate = allowActivate
        self.maxEdge = maxEdge
        self.stopOnError = stopOnError
        self.agentID = agentID
    }

    // MARK: Lock & Focus Lifecycle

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

    @discardableResult
    func acquireBatchFocus(requireKeyboardIdle: Bool = false) -> Bool {
        if requireKeyboardIdle {
            if !waitForKeyboardIdle(minIdleSec: 0.35, maxWaitSec: 1.2) {
                return false
            }
        }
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

    func absRect(for entry: AXElemEntry?) -> CGRect? {
        guard let e = entry else { return nil }
        return CGRect(
            x: winInfo.bounds.origin.x + e.rect.origin.x,
            y: winInfo.bounds.origin.y + e.rect.origin.y,
            width: e.rect.width,
            height: e.rect.height
        )
    }

    private func sleepOrWaitForFrame(sliceMs: Int, deadline: Date, lastFrameGen: inout UInt64) {
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0 else { return }
        let waitSec = min(Double(sliceMs) / 1000.0, remaining)
        guard waitSec > 0.001 else { return }
        if CaptureManager.shared.hasActiveStream(windowID: winInfo.windowID) {
            let tStart = Date()
            let res = CaptureManager.shared.waitForNewFrame(windowID: winInfo.windowID, afterGen: lastFrameGen, timeoutSec: waitSec)
            lastFrameGen = res.gen
            if res.changed {
                let elapsedMs = Date().timeIntervalSince(tStart) * 1000.0
                if elapsedMs < 25.0 {
                    let padMs = min(25.0 - elapsedMs, max(0.0, deadline.timeIntervalSinceNow * 1000.0))
                    if padMs > 1.0 {
                        usleep(useconds_t(padMs * 1000.0))
                    }
                }
            }
        } else {
            usleep(useconds_t(waitSec * 1_000_000.0))
        }
    }

    private func overlayStatus(verb: String, ctx: StepTargetContext) -> String {
        let label = (ctx.matched?.title.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? ctx.query
            ?? ctx.eid
        return formatOverlayActionStatus(verb: verb, target: label, stepIndex: ctx.stepIdx, totalSteps: actions.count)
    }

    @discardableResult
    func appendStepLog(_ entry: [String: Any], stepIndex: Int) -> Bool {
        logs.append(entry)
        let stepOk = (entry["ok"] as? Bool) ?? false
        let stepType = (entry["type"] as? String ?? "").lowercased()
        let stepTier = (entry["tier"] as? String ?? "")
        if stepOk && !nonMutatingKinds.contains(stepType)
            && stepTier != "optional_not_found"
            && stepTier != "optional_timeout"
            && stepTier != "already_selected"
            && stepTier != "already_in_view" {
            hadMutatingStep = true
        }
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

    // MARK: Entrypoint

    func run() -> (logs: [[String: Any]], captures: [(CGImage, String)], axFresh: Bool, hadCanvasDraw: Bool) {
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
        coordSpace = AXCache.shared.getCoordSpace(windowID: winInfo.windowID) ?? winInfo.bounds.size
        invSX = coordSpace.width > 0 ? (winInfo.bounds.width / coordSpace.width) : 1.0
        invSY = coordSpace.height > 0 ? (winInfo.bounds.height / coordSpace.height) : 1.0

        VirtualCursorOverlay.shared.setBatchExecuting(true)
        defer {
            releaseBatchForeground()
            releaseBatchFocus()
            releasePIDLock()
            VirtualCursorOverlay.shared.setBatchExecuting(false)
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
            let isOptional = (step["optional"] as? Bool) ?? false
            let explicitWaitForMs = (step["wait_for_ms"] as? NSNumber)?.intValue

            if kind == "wait_ms" {
                if !handleWaitMs(step: step, stepIdx: stepIdx) { break }
                continue
            }
            if kind == "wait_text" || kind == "wait_gone" {
                if !handleWaitTextOrGone(step: step, stepIdx: stepIdx, kind: kind, query: query, role: role, isOptional: isOptional) { break }
                continue
            }
            if kind == "wait_change" {
                if !handleWaitChange(step: step, stepIdx: stepIdx, isOptional: isOptional) { break }
                continue
            }

            let stepExplicitFG = (step["foreground"] as? Bool ?? false) && allowActivate
            let stepContinuesFG = batchFgActive && allowActivate && (stepExplicitFG || kind == "key")
            if !stepContinuesFG && kind != "wait_ms" {
                releaseBatchForeground()
            }
            let needsPIDLock = !nonMutatingKinds.contains(kind) && kind != "select_file" && !stepExplicitFG && !stepContinuesFG
            if needsPIDLock {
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
                if !handleKey(step: step, stepIdx: stepIdx, nextKind: nextKind) { break }
                continue
            }

            if cacheDirty && (query != nil || (eid != nil && AXCache.shared.lookup(windowID: winInfo.windowID, id: eid) == nil)) {
                _ = walkAndCacheAX(winInfo: winInfo, preserveIDs: true)
                cacheDirty = false
            }

            var matched = AXCache.shared.lookup(windowID: winInfo.windowID, id: eid, query: query, role: role, nth: nth)
            let hasExplicitCoords = (step["x"] as? NSNumber != nil) && (step["y"] as? NSNumber != nil)
            let hasQuerySelector = (query != nil && !query!.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            let browserMissingWebArea = knownBrowserAppNames.contains(winInfo.appName) && AXCache.shared.getLastWebArea(windowID: winInfo.windowID) == nil
            if matched == nil && hasQuerySelector && (browserMissingWebArea || !AXCache.shared.isFresh(windowID: winInfo.windowID, maxAge: 2.5)) {
                _ = walkAndCacheAX(winInfo: winInfo, preserveIDs: true)
                cacheDirty = false
                matched = AXCache.shared.lookup(windowID: winInfo.windowID, id: eid, query: query, role: role, nth: nth)
            }

            let hasTargetSelector = (eid != nil && !eid!.isEmpty) || hasQuerySelector
            let requireTarget: Set<String> = ["click", "ax_action", "select"]
            let targetedKinds: Set<String> = ["click", "ax_action", "type", "set_value", "hover", "move", "select", "select_file", "annotate"]
            if matched == nil && hasTargetSelector && !hasExplicitCoords && (targetedKinds.contains(kind) || kind == "scroll_to") {
                let waitBudgetMs = resolveTargetWaitBudgetMs(
                    explicitWaitForMs: explicitWaitForMs,
                    hadMutatingStep: hadMutatingStep,
                    isOptional: isOptional
                )
                if waitBudgetMs > 0 {
                    releaseBatchForeground()
                    releaseBatchFocus()
                    releasePIDLock()
                    let waitDeadline = Date().addingTimeInterval(Double(waitBudgetMs) / 1000.0)
                    var lastGen = CaptureManager.shared.currentFrameGen(windowID: winInfo.windowID)
                    var pollIter = 0
                    while Date() < waitDeadline {
                        pollIter += 1
                        let sliceMs = pollIter <= 3 ? 45 : (pollIter <= 8 ? 80 : 120)
                        sleepOrWaitForFrame(sliceMs: sliceMs, deadline: waitDeadline, lastFrameGen: &lastGen)
                        _ = walkAndCacheAX(winInfo: winInfo, preserveIDs: true)
                        cacheDirty = false
                        axFresh = true
                        if let found = AXCache.shared.lookup(windowID: winInfo.windowID, id: eid, query: query, role: role, nth: nth) {
                            matched = found
                            break
                        }
                    }
                    if matched != nil && needsPIDLock {
                        if !ensurePIDLock() {
                            if !appendStepLog(["type": kind, "ok": false, "tier": "pid_lock_timeout"], stepIndex: stepIdx) { break }
                            continue
                        }
                    }
                }
            }

            if targetedKinds.contains(kind) && ((hasTargetSelector && matched == nil && !hasExplicitCoords) || (requireTarget.contains(kind) && matched == nil && !hasExplicitCoords)) {
                if isOptional {
                    var optLog: [String: Any] = ["type": kind, "ok": true, "tier": "optional_not_found"]
                    if let qStr = query, !qStr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        optLog["detail"] = "query=\(qStr.trimmingCharacters(in: .whitespacesAndNewlines))"
                    } else if let eStr = eid, !eStr.isEmpty {
                        optLog["detail"] = "id=\(eStr)"
                    }
                    if !appendStepLog(optLog, stepIndex: stepIdx) { break }
                    continue
                }
                var missLog: [String: Any] = ["type": kind, "ok": false, "tier": "target_not_found"]
                if let qStr = query, !qStr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let near = AXCache.shared.closestMatches(windowID: winInfo.windowID, query: qStr, role: role, limit: 3)
                    if !near.isEmpty {
                        missLog["detail"] = "closest=[\(near.joined(separator: ", "))]"
                    }
                }
                if !appendStepLog(missLog, stepIndex: stepIdx) { break }
                continue
            }

            if kind == "scroll_to" {
                if !handleScrollTo(step: step, stepIdx: stepIdx, query: query, role: role, matched: matched, isOptional: isOptional) { break }
                continue
            }

            var ctx = StepTargetContext(
                step: step,
                stepIdx: stepIdx,
                kind: kind,
                nextKind: nextKind,
                eid: eid,
                query: query,
                role: role,
                nth: nth,
                hasExplicitCoords: hasExplicitCoords,
                matched: matched,
                winInfo: winInfo,
                invSX: invSX,
                invSY: invSY
            )

            switch kind {
            case "select_file":
                if !handleSelectFile(&ctx) { return (logs, captures, axFresh, hadCanvasDraw) }
            case "select":
                if !handleSelect(&ctx, isOptional: isOptional) { return (logs, captures, axFresh, hadCanvasDraw) }
            case "hover", "move":
                if !handleHover(&ctx) { return (logs, captures, axFresh, hadCanvasDraw) }
            case "click", "ax_action":
                if !handleClick(&ctx) { return (logs, captures, axFresh, hadCanvasDraw) }
            case "type", "set_value":
                if !handleType(&ctx) { return (logs, captures, axFresh, hadCanvasDraw) }
            case "scroll":
                if !handleScroll(&ctx) { return (logs, captures, axFresh, hadCanvasDraw) }
            case "drag", "stroke", "path":
                if !handleDragOrStroke(step: step, stepIdx: stepIdx, kind: kind, isOptional: isOptional) { return (logs, captures, axFresh, hadCanvasDraw) }
            case "capture":
                if !handleCapture(step: step, stepIdx: stepIdx) { return (logs, captures, axFresh, hadCanvasDraw) }
            case "annotate":
                if !handleAnnotate(&ctx) { return (logs, captures, axFresh, hadCanvasDraw) }
            default:
                if !appendStepLog(["type": kind, "ok": false, "error": "unsupported action", "tier": "unsupported"], stepIndex: stepIdx) {
                    return (logs, captures, axFresh, hadCanvasDraw)
                }
            }
        }
        return (logs, captures, axFresh, hadCanvasDraw)
    }

    // MARK: Per-Action Handlers

    private func handleWaitMs(step: [String: Any], stepIdx: Int) -> Bool {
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
        return appendStepLog(["type": "wait_ms", "ms": ms, "ok": true, "tier": "timer"], stepIndex: stepIdx)
    }

    private func handleWaitTextOrGone(step: [String: Any], stepIdx: Int, kind: String, query: String?, role: String?, isOptional: Bool = false) -> Bool {
        releaseBatchForeground()
        releaseBatchFocus()
        releasePIDLock()
        let targetQ = (query ?? (step["text"] as? String) ?? (step["value"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if targetQ.isEmpty {
            return appendStepLog(["type": kind, "query": "", "ok": false, "tier": "missing_query"], stepIndex: stepIdx)
        }
        let rawTimeout = (step["timeout_ms"] as? NSNumber)?.intValue ?? (step["ms"] as? NSNumber)?.intValue ?? 2500
        let timeoutMs = max(100, min(8000, rawTimeout))
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        let wantGone = (kind == "wait_gone")
        var lastGen = CaptureManager.shared.currentFrameGen(windowID: winInfo.windowID)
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
            let sliceMs = pollIter <= 3 ? (wantGone ? 60 : 50) : (pollIter <= 8 ? 110 : 180)
            sleepOrWaitForFrame(sliceMs: sliceMs, deadline: deadline, lastFrameGen: &lastGen)
        }
        cacheDirty = false
        axFresh = true
        if !satisfied && isOptional {
            return appendStepLog(["type": kind, "query": targetQ, "ok": true, "tier": "optional_timeout"], stepIndex: stepIdx)
        }
        return appendStepLog(["type": kind, "query": targetQ, "ok": satisfied, "tier": "ax_poll"], stepIndex: stepIdx)
    }

    private func handleWaitChange(step: [String: Any], stepIdx: Int, isOptional: Bool = false) -> Bool {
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
        var lastGen = CaptureManager.shared.currentFrameGen(windowID: winInfo.windowID)
        var changed = false
        var pollIter = 0
        while true {
            pollIter += 1
            let sliceMs = pollIter <= 3 ? 60 : (pollIter <= 8 ? 110 : 180)
            sleepOrWaitForFrame(sliceMs: sliceMs, deadline: deadline, lastFrameGen: &lastGen)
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
        if !changed && isOptional {
            return appendStepLog(["type": "wait_change", "ok": true, "tier": "optional_timeout"], stepIndex: stepIdx)
        }
        return appendStepLog(["type": "wait_change", "ok": changed, "tier": "ax_poll"], stepIndex: stepIdx)
    }

    private func handleKey(step: [String: Any], stepIdx: Int, nextKind: String) -> Bool {
        let keySpec = step["value"] as? String ?? (step["key"] as? String ?? "")
        let explicitFG = step["foreground"] as? Bool ?? false
        let holdMs = max(0, min(3000, (step["hold_ms"] as? NSNumber)?.intValue ?? 0))
        let lowerKey = keySpec.lowercased()
        let isCmdShortcut = lowerKey.contains("cmd+") || lowerKey.contains("command+") || lowerKey.contains("meta+")
        if resolveKeySpec(keySpec) == nil {
            return appendStepLog(["type": "key", "key": keySpec, "ok": false, "tier": "unknown_key", "detail": "key=\(keySpec)"], stepIndex: stepIdx)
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
            if !acquireBatchFocus(requireKeyboardIdle: true) {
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
        return appendStepLog(["type": "key", "key": keySpec, "ok": ok, "tier": tier], stepIndex: stepIdx)
    }

    private func handleScrollTo(step: [String: Any], stepIdx: Int, query: String?, role: String?, matched: AXElemEntry?, isOptional: Bool = false) -> Bool {
        let targetQ = (query ?? (step["text"] as? String) ?? (step["value"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if targetQ.isEmpty && matched == nil {
            return appendStepLog(["type": "scroll_to", "ok": false, "tier": "missing_query"], stepIndex: stepIdx)
        }
        let sxOut = winInfo.bounds.width > 0 ? (coordSpace.width / winInfo.bounds.width) : 1.0
        let syOut = winInfo.bounds.height > 0 ? (coordSpace.height / winInfo.bounds.height) : 1.0
        let viewportRel: CGRect? = {
            guard let wa = AXCache.shared.getLastWebArea(windowID: winInfo.windowID),
                  let waRect = copyAXRect(wa) else { return nil }
            return CGRect(
                x: waRect.origin.x - winInfo.bounds.origin.x,
                y: waRect.origin.y - winInfo.bounds.origin.y,
                width: waRect.width,
                height: waRect.height
            )
        }()
        if let m = matched {
            let r0 = copyAXRect(m.element).map { CGRect(x: $0.origin.x - winInfo.bounds.origin.x, y: $0.origin.y - winInfo.bounds.origin.y, width: $0.width, height: $0.height) } ?? m.rect
            if offscreenDirection(relRect: r0, winSize: winInfo.bounds.size, viewportRect: viewportRel) == "in_view" {
                let cx = Int((r0.midX * sxOut).rounded())
                let cy = Int((r0.midY * syOut).rounded())
                return appendStepLog(["type": "scroll_to", "ok": true, "tier": "already_in_view", "detail": "\(m.id) @\(cx),\(cy)"], stepIndex: stepIdx)
            }
            let beforeAbs = copyAXRect(m.element)
            if AXUIElementPerformAction(m.element, "AXScrollToVisible" as CFString) == .success {
                usleep(65_000)
                let afterAbs = copyAXRect(m.element)
                if didRectMoveForScroll(before: beforeAbs, after: afterAbs, vertical: true) || didRectMoveForScroll(before: beforeAbs, after: afterAbs, vertical: false) {
                    _ = walkAndCacheAX(winInfo: winInfo, preserveIDs: true)
                    cacheDirty = false
                    axFresh = true
                    let rNow = afterAbs.map { CGRect(x: $0.origin.x - winInfo.bounds.origin.x, y: $0.origin.y - winInfo.bounds.origin.y, width: $0.width, height: $0.height) } ?? r0
                    let cx = Int((rNow.midX * sxOut).rounded())
                    let cy = Int((rNow.midY * syOut).rounded())
                    return appendStepLog(["type": "scroll_to", "ok": true, "tier": "tier1_ax_scroll_to", "detail": "now @\(cx),\(cy)"], stepIndex: stepIdx)
                }
            }
        }
        let offHits = searchOffscreenAX(winInfo: winInfo, query: targetQ, role: role, maxMatches: 6)
        guard let targetHit = offHits.first else {
            if isOptional {
                return appendStepLog(["type": "scroll_to", "ok": true, "tier": "optional_not_found", "detail": "query=\(targetQ)"], stepIndex: stepIdx)
            }
            var missLog: [String: Any] = ["type": "scroll_to", "ok": false, "tier": "target_not_found"]
            let near = AXCache.shared.closestMatches(windowID: winInfo.windowID, query: targetQ, role: role, limit: 3)
            if !near.isEmpty {
                missLog["detail"] = "closest=[\(near.joined(separator: ", "))]"
            }
            return appendStepLog(missLog, stepIndex: stepIdx)
        }
        if targetHit.direction == "in_view" {
            _ = walkAndCacheAX(winInfo: winInfo, preserveIDs: true)
            cacheDirty = false
            axFresh = true
            let cx = Int((targetHit.entry.rect.midX * sxOut).rounded())
            let cy = Int((targetHit.entry.rect.midY * syOut).rounded())
            return appendStepLog(["type": "scroll_to", "ok": true, "tier": "already_in_view", "detail": "now @\(cx),\(cy)"], stepIndex: stepIdx)
        }
        let beforeAbs = copyAXRect(targetHit.entry.element)
        var scrolledOk = false
        var scrollTier = "tier1_ax_scroll_to"
        var finalRect = targetHit.entry.rect
        if AXUIElementPerformAction(targetHit.entry.element, "AXScrollToVisible" as CFString) == .success {
            usleep(70_000)
            if let afterAbs = copyAXRect(targetHit.entry.element) {
                let afterRel = CGRect(x: afterAbs.origin.x - winInfo.bounds.origin.x, y: afterAbs.origin.y - winInfo.bounds.origin.y, width: afterAbs.width, height: afterAbs.height)
                if offscreenDirection(relRect: afterRel, winSize: winInfo.bounds.size, viewportRect: viewportRel) == "in_view"
                    || didRectMoveForScroll(before: beforeAbs, after: afterAbs, vertical: true)
                    || didRectMoveForScroll(before: beforeAbs, after: afterAbs, vertical: false) {
                    scrolledOk = true
                    finalRect = afterRel
                }
            }
        }
        if !scrolledOk && (targetHit.direction == "below" || targetHit.direction == "above") {
            if acquireBatchFocus() {
                if let wa = AXCache.shared.getLastWebArea(windowID: winInfo.windowID) {
                    AXUIElementSetAttributeValue(wa, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                }
                let keyName = (targetHit.direction == "below") ? "pagedown" : "pageup"
                for _ in 0..<4 {
                    _ = postKeyChordBackground(winInfo: winInfo, spec: keyName, globalHID: false, manageFocus: false)
                    usleep(85_000)
                    if let afterAbs = copyAXRect(targetHit.entry.element) {
                        let afterRel = CGRect(x: afterAbs.origin.x - winInfo.bounds.origin.x, y: afterAbs.origin.y - winInfo.bounds.origin.y, width: afterAbs.width, height: afterAbs.height)
                        finalRect = afterRel
                        if offscreenDirection(relRect: afterRel, winSize: winInfo.bounds.size, viewportRect: viewportRel) == "in_view" {
                            scrolledOk = true
                            scrollTier = "tier3_bg_key_scroll_to"
                            break
                        }
                        if didRectMoveForScroll(before: beforeAbs, after: afterAbs, vertical: true) {
                            scrolledOk = true
                            scrollTier = "tier3_bg_key_scroll_to"
                        }
                    }
                }
                releaseSamePidMicroLeaseIfNeeded()
            }
        }
        if scrolledOk {
            _ = walkAndCacheAX(winInfo: winInfo, preserveIDs: true)
            cacheDirty = false
            axFresh = true
        }
        let cx = Int((finalRect.midX * sxOut).rounded())
        let cy = Int((finalRect.midY * syOut).rounded())
        let dirNow = offscreenDirection(relRect: finalRect, winSize: winInfo.bounds.size)
        let detailStr = (dirNow == "in_view") ? "now @\(cx),\(cy)" : "still \(dirNow)"
        return appendStepLog(["type": "scroll_to", "ok": scrolledOk, "tier": scrolledOk ? scrollTier : "scroll_to_no_move", "detail": detailStr], stepIndex: stepIdx)
    }

    private func hasOpenFileSheet() -> Bool {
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

    private func focusedTextInputElement() -> AXUIElement? {
        let sysWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sysWide, 0.15)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(sysWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let ref = focusedRef,
              CFGetTypeID(ref) == AXUIElementGetTypeID() else {
            return nil
        }
        let el = unsafeBitCast(ref, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(el, 0.15)
        let r = copyAXString(el, kAXRoleAttribute)
        return (r == "AXTextField" || r == "AXComboBox") ? el : nil
    }

    private func handleSelectFile(_ ctx: inout StepTargetContext) -> Bool {
        axFresh = false
        let rawPath = ((ctx.step["path"] as? String) ?? (ctx.step["value"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if rawPath.isEmpty {
            return appendStepLog(["type": "select_file", "ok": false, "tier": "missing_path"], stepIndex: ctx.stepIdx)
        }
        let expanded = (rawPath as NSString).expandingTildeInPath
        let absPath = URL(fileURLWithPath: expanded).standardizedFileURL.path
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: absPath, isDirectory: &isDir), !isDir.boolValue else {
            return appendStepLog(["type": "select_file", "path": absPath, "ok": false, "tier": "file_not_found"], stepIndex: ctx.stepIdx)
        }

        // Serialize trigger click + NSOpenPanel under Level 1 HID -> Level 2 PID locks
        releaseBatchFocus()
        releasePIDLock()
        guard let sfHIDLock = ConcurrencyCoordinator.shared.acquireHIDLock(timeoutSec: 15.0) else {
            return appendStepLog(["type": "select_file", "path": absPath, "ok": false, "tier": "hid_lock_timeout"], stepIndex: ctx.stepIdx)
        }
        guard let sfPIDLock = ConcurrencyCoordinator.shared.acquirePIDLock(pid: winInfo.pid, timeoutSec: 15.0) else {
            sfHIDLock.unlock()
            return appendStepLog(["type": "select_file", "path": absPath, "ok": false, "tier": "pid_lock_timeout"], stepIndex: ctx.stepIdx)
        }
        let sfOutcome: (ok: Bool, tier: String) = {
            defer {
                releaseBatchFocus()
                sfPIDLock.unlock()
                sfHIDLock.unlock()
            }
            let hadTrigger = (ctx.matched != nil || (ctx.relX != nil && ctx.relY != nil))
            var sheetDetected = hasOpenFileSheet()
            func waitForFileSheet(timeoutSec: Double) -> Bool {
                let deadline = Date().addingTimeInterval(timeoutSec)
                usleep(180_000)
                while Date() < deadline {
                    if hasOpenFileSheet() {
                        return true
                    }
                    usleep(85_000)
                }
                return hasOpenFileSheet()
            }
            if hadTrigger && !sheetDetected {
                if let m = ctx.matched, ctx.getMatchedActions().contains("AXPress") {
                    if let rx = ctx.relX, let ry = ctx.relY {
                        let absVis = CGPoint(x: winInfo.bounds.origin.x + CGFloat(rx), y: winInfo.bounds.origin.y + CGFloat(ry))
                        VirtualCursorOverlay.shared.moveAndPerform(to: absVis, winInfo: winInfo, targetRect: absRect(for: ctx.matched), effect: .leftClick, statusLabel: overlayStatus(verb: "Upload", ctx: ctx))
                    }
                    if AXUIElementPerformAction(m.element, "AXPress" as CFString) == .success {
                        sheetDetected = waitForFileSheet(timeoutSec: 0.65)
                    }
                }
                if !sheetDetected, let rx = ctx.relX, let ry = ctx.relY {
                    if !acquireBatchFocus() {
                        return (false, "yielded_user_active")
                    }
                    let absVis = CGPoint(x: winInfo.bounds.origin.x + CGFloat(rx), y: winInfo.bounds.origin.y + CGFloat(ry))
                    VirtualCursorOverlay.shared.moveAndPerform(to: absVis, winInfo: winInfo, targetRect: absRect(for: ctx.matched), effect: .leftClick, statusLabel: overlayStatus(verb: "Upload", ctx: ctx))
                    if skyLightBackgroundClick(winInfo: winInfo, relPoint: CGPoint(x: rx, y: ry), manageFocus: false, sendPrimer: !windowPrimed) {
                        windowPrimed = true
                        sheetDetected = waitForFileSheet(timeoutSec: 0.9)
                    }
                }
                if !sheetDetected, allowActivate, let rx = ctx.relX, let ry = ctx.relY {
                    releaseBatchFocus()
                    let absPt = CGPoint(x: winInfo.bounds.origin.x + CGFloat(rx), y: winInfo.bounds.origin.y + CGFloat(ry))
                    let fgClick = runTier4ForegroundAssist(winInfo: winInfo, acquireLocks: false) {
                        CGWarpMouseCursorPosition(absPt)
                        let d = postMouseEventHID(type: .leftMouseDown, button: .left, absPoint: absPt, clickState: 1)
                        usleep(24_000)
                        let u = postMouseEventHID(type: .leftMouseUp, button: .left, absPoint: absPt, clickState: 1)
                        return d && u
                    }
                    if fgClick.userActiveAborted {
                        return (false, "yielded_user_active")
                    }
                    if fgClick.ok {
                        sheetDetected = waitForFileSheet(timeoutSec: 1.5)
                    }
                }
                if !sheetDetected {
                    return (false, "dialog_not_opened")
                }
            }

            releaseBatchFocus()
            var dialogClosedAfter = !sheetDetected
            let res = runTier4ForegroundAssist(winInfo: winInfo, acquireLocks: false) {
                let preFocusField = focusedTextInputElement()
                guard postKeyChordBackground(winInfo: winInfo, spec: "cmd+shift+g", globalHID: true, manageFocus: false) else {
                    return false
                }
                // Adaptive poll for the Go-to-Folder text field appearing instead of a blind 320ms sleep
                var goToField: AXUIElement? = nil
                let goOpenDeadline = Date().addingTimeInterval(0.32)
                usleep(45_000)
                while Date() < goOpenDeadline {
                    if let fld = focusedTextInputElement(),
                       preFocusField == nil || !CFEqual(fld, preFocusField!) {
                        goToField = fld
                        break
                    }
                    usleep(20_000)
                }
                if goToField != nil {
                    usleep(20_000)
                }
                _ = postKeyChordBackground(winInfo: winInfo, spec: "cmd+a", globalHID: true, manageFocus: false)
                usleep(22_000)
                _ = postKeyChordBackground(winInfo: winInfo, spec: "delete", globalHID: true, manageFocus: false)
                usleep(22_000)
                guard postUnicodeTextBackground(pid: winInfo.pid, windowID: winInfo.windowID, text: absPath, globalHID: true, chunkUnits: 16, interChunkUs: 3_000) else {
                    return false
                }
                let baseName = URL(fileURLWithPath: absPath).lastPathComponent
                if let fld = goToField ?? focusedTextInputElement() {
                    let typeDeadline = Date().addingTimeInterval(0.18)
                    while Date() < typeDeadline {
                        let curTxt = copyAXString(fld, kAXValueAttribute)
                        if !baseName.isEmpty && curTxt.contains(baseName) {
                            break
                        }
                        usleep(18_000)
                    }
                    usleep(25_000)
                } else {
                    usleep(120_000)
                }
                guard postKeyChordBackground(winInfo: winInfo, spec: "return", globalHID: true, manageFocus: false) else {
                    return false
                }
                // Adaptive poll for Go-to-Folder sheet dismissing and file selection settling
                if goToField != nil {
                    usleep(90_000)
                    let navDeadline = Date().addingTimeInterval(0.42)
                    while Date() < navDeadline {
                        if focusedTextInputElement() == nil {
                            usleep(60_000)
                            break
                        }
                        usleep(25_000)
                    }
                } else {
                    usleep(380_000)
                }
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
        return appendStepLog(["type": "select_file", "path": absPath, "ok": sfOutcome.ok, "tier": sfOutcome.tier], stepIndex: ctx.stepIdx)
    }

    private func handleSelect(_ ctx: inout StepTargetContext, isOptional: Bool = false) -> Bool {
        let optionQ = ((ctx.step["option"] as? String) ?? (ctx.step["value"] as? String) ?? (ctx.step["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if optionQ.isEmpty {
            return appendStepLog(["type": "select", "ok": false, "tier": "missing_option"], stepIndex: ctx.stepIdx)
        }
        var targetBoxCG = absRect(for: ctx.matched)
        if let m = ctx.matched {
            let liveVal = copyAXString(m.element, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
            let liveTitle = copyAXString(m.element, kAXTitleAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
            let liveDesc = copyAXString(m.element, kAXDescriptionAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
            if liveVal.caseInsensitiveCompare(optionQ) == .orderedSame
                || liveTitle.caseInsensitiveCompare(optionQ) == .orderedSame
                || liveDesc.caseInsensitiveCompare(optionQ) == .orderedSame {
                return appendStepLog(["type": "select", "option": optionQ, "ok": true, "tier": "already_selected"], stepIndex: ctx.stepIdx)
            }
            if ctx.isOutOfViewport(m, winBounds: winInfo.bounds), ctx.getMatchedActions().contains("AXScrollToVisible") {
                _ = AXUIElementPerformAction(m.element, "AXScrollToVisible" as CFString)
                usleep(45_000)
                if let updatedRect = copyAXRect(m.element), updatedRect.width > 0, updatedRect.height > 0 {
                    ctx.liveMatchedAbsRect = updatedRect
                    ctx.relX = Double(updatedRect.midX - winInfo.bounds.origin.x)
                    ctx.relY = Double(updatedRect.midY - winInfo.bounds.origin.y)
                    targetBoxCG = updatedRect
                }
            }
        }
        if let rx = ctx.relX, let ry = ctx.relY {
            let absVisPt = CGPoint(x: winInfo.bounds.origin.x + CGFloat(rx), y: winInfo.bounds.origin.y + CGFloat(ry))
            VirtualCursorOverlay.shared.moveAndPerform(to: absVisPt, winInfo: winInfo, targetRect: targetBoxCG, effect: .leftClick, statusLabel: overlayStatus(verb: "Select", ctx: ctx))
        }

        let isNativeSelect = ctx.matched.map { isNativeHTMLSelectControl($0) } ?? false
        let useAXOpen = (ctx.matched != nil) && (!(ctx.matched!.inWebArea) || isNativeSelect || !SkyLightBridge.shared.hasPostToPid || ctx.relX == nil || ctx.relY == nil)
        var opened = false
        var openedViaAX = false
        var selectYielded = false
        if useAXOpen, let m = ctx.matched {
            let acts = ctx.getMatchedActions()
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
        if !opened && !selectYielded, let rx = ctx.relX, let ry = ctx.relY {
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
            return appendStepLog(["type": "select", "option": optionQ, "ok": false, "tier": "yielded_user_active"], stepIndex: ctx.stepIdx)
        }
        if !opened {
            releaseSamePidMicroLeaseIfNeeded()
            return appendStepLog(["type": "select", "option": optionQ, "ok": false, "tier": "select_open_failed"], stepIndex: ctx.stepIdx)
        }

        let rawTimeout = (ctx.step["timeout_ms"] as? NSNumber)?.intValue ?? (ctx.step["ms"] as? NSNumber)?.intValue ?? 2000
        let timeoutMs = max(100, min(8000, rawTimeout))
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        var optEntry: AXElemEntry? = nil
        while true {
            let walked = walkAndCacheAX(winInfo: winInfo, preserveIDs: true)
            if let cand = findBestSelectOption(entries: walked, optionQuery: optionQ, trigger: ctx.matched) {
                optEntry = cand
                break
            }
            if Date() >= deadline { break }
            usleep(50_000)
        }

        guard let chosen = optEntry else {
            if acquireBatchFocus() {
                _ = postKeyChordBackground(winInfo: winInfo, spec: "escape", globalHID: false, manageFocus: false)
            }
            releaseSamePidMicroLeaseIfNeeded()
            cacheDirty = true
            axFresh = false
            if isOptional {
                return appendStepLog(["type": "select", "option": optionQ, "ok": true, "tier": "optional_not_found"], stepIndex: ctx.stepIdx)
            }
            return appendStepLog(["type": "select", "option": optionQ, "ok": false, "tier": "option_not_found"], stepIndex: ctx.stepIdx)
        }

        let optAbs = CGPoint(x: winInfo.bounds.origin.x + chosen.rect.midX, y: winInfo.bounds.origin.y + chosen.rect.midY)
        var clickedOpt = false
        var usedAXOpt = false
        let useAXOpt = !chosen.inWebArea || isNativeSelect || !SkyLightBridge.shared.hasPostToPid
        if useAXOpt {
            let optActs = resolvedAXActions(for: chosen)
            if optActs.contains("AXPress") {
                if !chosen.inWebArea && !isNativeSelect && !acquireBatchFocus() {
                    selectYielded = true
                } else {
                    VirtualCursorOverlay.shared.moveAndPerform(to: optAbs, winInfo: winInfo, targetRect: absRect(for: chosen), effect: .leftClick)
                    if isNativeSelect {
                        _ = AXUIElementSetAttributeValue(chosen.element, kAXSelectedAttribute as CFString, kCFBooleanTrue)
                        usleep(35_000)
                    }
                    clickedOpt = (AXUIElementPerformAction(chosen.element, "AXPress" as CFString) == .success)
                    usedAXOpt = clickedOpt
                }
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
            return appendStepLog(["type": "select", "option": optionQ, "ok": false, "tier": "yielded_user_active"], stepIndex: ctx.stepIdx)
        }

        var selOk = clickedOpt
        var selTier = (openedViaAX && usedAXOpt) ? "tier1_select" : "tier3_select"
        var usedPostWalkFresh = false
        var nativeSelectVerified = false
        if clickedOpt {
            let maxPolls = isNativeSelect ? 8 : 4
            for pollIdx in 0..<maxPolls {
                usleep(45_000)
                let afterVal = ctx.matched.map { copyAXString($0.element, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
                let afterTitle = ctx.matched.map { copyAXString($0.element, kAXTitleAttribute).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
                let afterDesc = ctx.matched.map { copyAXString($0.element, kAXDescriptionAttribute).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
                let matchedUpdated = afterVal.caseInsensitiveCompare(optionQ) == .orderedSame
                    || afterTitle.caseInsensitiveCompare(optionQ) == .orderedSame
                    || afterDesc.caseInsensitiveCompare(optionQ) == .orderedSame
                if matchedUpdated {
                    nativeSelectVerified = true
                    selTier = (openedViaAX && usedAXOpt) ? "tier1_select_verified" : "tier3_select_verified"
                    break
                }
                if pollIdx == maxPolls - 1 && !isNativeSelect {
                    let postWalk = walkAndCacheAX(winInfo: winInfo, preserveIDs: true)
                    if findBestSelectOption(entries: postWalk, optionQuery: optionQ, trigger: ctx.matched) == nil {
                        selTier = (openedViaAX && usedAXOpt) ? "tier1_select_verified" : "tier3_select_verified"
                        usedPostWalkFresh = true
                    }
                }
            }
            if isNativeSelect && !nativeSelectVerified {
                selOk = false
                selTier = "tier1_select_unverified"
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
        return appendStepLog(["type": "select", "option": optionQ, "ok": selOk, "tier": selTier], stepIndex: ctx.stepIdx)
    }

    private func handleHover(_ ctx: inout StepTargetContext) -> Bool {
        axFresh = false
        let explicitFG = ctx.step["foreground"] as? Bool ?? false
        let rx = ctx.relX ?? Double(winInfo.bounds.width * 0.5)
        let ry = ctx.relY ?? Double(winInfo.bounds.height * 0.5)
        let absPt = CGPoint(x: winInfo.bounds.origin.x + CGFloat(rx), y: winInfo.bounds.origin.y + CGFloat(ry))
        VirtualCursorOverlay.shared.moveAndPerform(to: absPt, winInfo: winInfo, targetRect: absRect(for: ctx.matched), effect: .move, statusLabel: overlayStatus(verb: "Hover", ctx: ctx))
        if explicitFG && allowActivate {
            releaseBatchFocus()
            releasePIDLock()
            let fgRes = runTier4ForegroundAssist(winInfo: winInfo) {
                CGWarpMouseCursorPosition(absPt)
                return postMouseEventHID(type: .mouseMoved, button: .left, absPoint: absPt)
            }
            let tier = fgRes.lockTimedOut ? "hid_lock_timeout" : (fgRes.userActiveAborted ? "aborted_user_active" : "tier4_foreground_hover")
            return appendStepLog(["type": ctx.kind, "ok": fgRes.ok, "tier": tier], stepIndex: ctx.stepIdx)
        }
        let res = skyLightBackgroundHover(winInfo: winInfo, relPoint: CGPoint(x: rx, y: ry), matchedElem: ctx.matched?.element)
        return appendStepLog(["type": ctx.kind, "ok": res.ok, "tier": res.tier], stepIndex: ctx.stepIdx)
    }

    private func handleClick(_ ctx: inout StepTargetContext) -> Bool {
        let buttonStr = (ctx.step["button"] as? String ?? "left").lowercased()
        let doubleClick = ctx.step["double"] as? Bool ?? false
        let holdMs = max(0, min(3000, (ctx.step["hold_ms"] as? NSNumber)?.intValue ?? 0))
        let explicitFG = ctx.step["foreground"] as? Bool ?? false
        let modifiers = parseModifiersFromStep(ctx.step)
        let hasModifiers = !modifiers.isEmpty
        let isBrowserWindow = knownBrowserAppNames.contains(winInfo.appName) || AXCache.shared.getLastWebArea(windowID: winInfo.windowID) != nil
        let isVisualCanvas = !isBrowserWindow && AXCache.shared.getEntries(windowID: winInfo.windowID).count < 3
        let isCoordinateCanvasClick = isVisualCanvas || (!isBrowserWindow && ctx.matched == nil && ctx.hasExplicitCoords)
        var ok = false
        var tier = "none"
        var cursorShown = false

        let clickStatusLabel = overlayStatus(verb: doubleClick ? "Double-click" : (buttonStr == "right" ? "Right-click" : "Click"), ctx: ctx)
        func showClickCursor(rxOpt: Double?, ryOpt: Double?, targetRect: CGRect?) {
            guard !cursorShown, let rx = rxOpt, let ry = ryOpt else { return }
            cursorShown = true
            let absVisPt = CGPoint(x: winInfo.bounds.origin.x + CGFloat(rx), y: winInfo.bounds.origin.y + CGFloat(ry))
            let clickEff: CursorActionEffect = (buttonStr == "right") ? .rightClick : (doubleClick ? .doubleClick : .leftClick)
            VirtualCursorOverlay.shared.moveAndPerform(to: absVisPt, winInfo: winInfo, targetRect: targetRect, effect: clickEff, statusLabel: clickStatusLabel)
        }

        if ctx.kind == "click", !explicitFG, !hasModifiers, buttonStr == "left", !doubleClick, let m = ctx.matched, m.isTab {
            let liveSel = copyAXBool(m.element, kAXSelectedAttribute) ?? m.selected
            let liveVal = copyAXString(m.element, kAXValueAttribute)
            if liveSel || liveVal == "1" {
                ok = true
                tier = "already_selected"
            }
        }

        if !ok, buttonStr == "right", !explicitFG, let m = ctx.matched, ctx.getMatchedActions().contains("AXShowMenu") {
            if !acquireBatchFocus() {
                ok = false
                tier = "yielded_user_active"
            } else {
                showClickCursor(rxOpt: ctx.relX, ryOpt: ctx.relY, targetRect: ctx.liveMatchedAbsRect ?? absRect(for: ctx.matched))
                if AXUIElementPerformAction(m.element, "AXShowMenu" as CFString) == .success {
                    ok = true
                    tier = "tier1_ax_menu"
                }
            }
        }

        // Tier 1: Cached AXUIElement handle -> AXScrollToVisible, then AXPress for native UI / tabs / toggles / native <select> / explicit ax_action.
        if !ok, tier != "yielded_user_active", !explicitFG, !hasModifiers, let m = ctx.matched, buttonStr == "left", !doubleClick {
            if ctx.isOutOfViewport(m, winBounds: winInfo.bounds), ctx.getMatchedActions().contains("AXScrollToVisible") {
                _ = AXUIElementPerformAction(m.element, "AXScrollToVisible" as CFString)
                usleep(45_000)
                if let updatedRect = copyAXRect(m.element), updatedRect.width > 0, updatedRect.height > 0 {
                    ctx.liveMatchedAbsRect = updatedRect
                    ctx.relX = Double(updatedRect.midX - winInfo.bounds.origin.x)
                    ctx.relY = Double(updatedRect.midY - winInfo.bounds.origin.y)
                }
            }
            let actName = (ctx.step["action"] as? String) ?? "AXPress"
            let preferSkyLight = (holdMs > 0) || shouldPreferSkyLightForWebClick(
                entry: m,
                kind: ctx.kind,
                hasPostToPid: SkyLightBridge.shared.hasPostToPid,
                hasCoords: (ctx.relX != nil && ctx.relY != nil)
            )
            let shouldTryAX = !preferSkyLight && ((ctx.kind == "ax_action") || ctx.getMatchedActions().contains(actName))
            if shouldTryAX {
                let checkToggle = (isToggleOrTabRole(m.role) || m.isTab) && ctx.kind == "click"
                let beforeWinTitle = checkToggle ? (freshAXWindowTitle(winInfo: winInfo) ?? winInfo.title) : winInfo.title
                let beforeVal = checkToggle ? copyAXString(m.element, kAXValueAttribute) : ""
                let beforeSel = checkToggle ? (copyAXBool(m.element, kAXSelectedAttribute) ?? m.selected) : m.selected
                if !m.inWebArea && !acquireBatchFocus() {
                    ok = false
                    tier = "yielded_user_active"
                } else {
                    showClickCursor(rxOpt: ctx.relX, ryOpt: ctx.relY, targetRect: ctx.liveMatchedAbsRect ?? absRect(for: ctx.matched))
                    if AXUIElementPerformAction(m.element, actName as CFString) == .success {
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
            if !ok && tier != "yielded_user_active" && ctx.kind == "click" && !preferSkyLight && (m.role == "AXRow" || m.role == "AXCell" || m.role == "AXImage" || m.role == "AXListItem" || (!m.inWebArea && (m.role == "AXStaticText" || m.role == "AXTextField"))) {
                showClickCursor(rxOpt: ctx.relX, ryOpt: ctx.relY, targetRect: ctx.liveMatchedAbsRect ?? absRect(for: ctx.matched))
                if selectAXContainerIfSupported(m.element) {
                    ok = true
                    tier = "tier1_ax_select"
                }
            }
        }

        // Tier 2: Coordinate Hit-Test via AXUIElementCopyElementAtPosition (non-web elements advertising AXPress)
        if !ok, tier != "yielded_user_active", !explicitFG, !hasModifiers, ctx.matched == nil, let rx = ctx.relX, let ry = ctx.relY, buttonStr == "left", !doubleClick, holdMs == 0 {
            showClickCursor(rxOpt: ctx.relX, ryOpt: ctx.relY, targetRect: ctx.liveMatchedAbsRect ?? absRect(for: ctx.matched))
            let absX = winInfo.bounds.origin.x + CGFloat(rx)
            let absY = winInfo.bounds.origin.y + CGFloat(ry)
            let ht = performAXHitTestPress(winInfo: winInfo, absX: absX, absY: absY, actionName: (ctx.step["action"] as? String) ?? "AXPress")
            if ht.ok {
                ok = true
                tier = ht.tier
            }
        }

        // Tier 3: SkyLight Background Click (reuses batch focus lease + first Chromium primer)
        if !ok, tier != "yielded_user_active", !explicitFG, let rx = ctx.relX, let ry = ctx.relY {
            let isToggle = ctx.matched.map { isToggleOrTabRole($0.role) || $0.isTab } ?? false
            let beforeTitle = isToggle ? (freshAXWindowTitle(winInfo: winInfo) ?? winInfo.title) : winInfo.title
            let beforeVal = (isToggle ? ctx.matched.map { copyAXString($0.element, kAXValueAttribute) } : nil) ?? ""
            let beforeSel = (isToggle ? ctx.matched.map { copyAXBool($0.element, kAXSelectedAttribute) ?? $0.selected } : nil) ?? false
            let beforeHash = (allowActivate && isCoordinateCanvasClick) ? CaptureManager.shared.quickRoiSignature(windowID: winInfo.windowID, expectedSize: winInfo.bounds.size) : nil

            if !acquireBatchFocus() {
                ok = false
                tier = "yielded_user_active"
            } else {
                showClickCursor(rxOpt: ctx.relX, ryOpt: ctx.relY, targetRect: ctx.liveMatchedAbsRect ?? absRect(for: ctx.matched))
                let relPt = CGPoint(x: rx, y: ry)
                let dispatched = skyLightBackgroundClick(
                    winInfo: winInfo,
                    relPoint: relPt,
                    button: buttonStr,
                    doubleClick: doubleClick,
                    modifiers: modifiers,
                    manageFocus: false,
                    sendPrimer: !windowPrimed,
                    holdMs: holdMs
                )
                if dispatched && buttonStr == "left" {
                    windowPrimed = true
                    if let m = ctx.matched, isTextInputRole(m.role) {
                        AXUIElementSetAttributeValue(m.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                    }
                }

                if dispatched {
                    if let m = ctx.matched, isToggle {
                        let verified = verifyToggleOrTabChanged(element: m.element, role: m.role, winInfo: winInfo, beforeVal: beforeVal, beforeSel: beforeSel, beforeTitle: beforeTitle, timeoutMs: toggleOrTabVerifyTimeoutMs(isTab: m.isTab, isTier1AX: false))
                        ok = verified
                        tier = verified ? "tier3_skylight_bg_verified" : "tier3_skylight_unverified"
                    } else {
                        ok = true
                        tier = "tier3_skylight_bg"
                    }

                    if allowActivate, isCoordinateCanvasClick, let bh = beforeHash {
                        usleep(85_000)
                        if let ah = CaptureManager.shared.quickRoiSignature(windowID: winInfo.windowID, expectedSize: winInfo.bounds.size), ah == bh {
                            releaseBatchFocus()
                            releasePIDLock()
                            let absPt = CGPoint(x: winInfo.bounds.origin.x + CGFloat(rx), y: winInfo.bounds.origin.y + CGFloat(ry))
                            let spec = mouseButtonParams(buttonStr)
                            let pairs = (doubleClick && spec.btn == .left) ? 2 : 1
                            let fgHoldUs: useconds_t = holdMs > 0 ? useconds_t(holdMs * 1000) : 24_000
                            let res = runTier4ForegroundAssist(winInfo: winInfo) {
                                CGWarpMouseCursorPosition(absPt)
                                for pairIdx in 1...pairs {
                                    let d = postMouseEventHID(type: spec.down, button: spec.btn, absPoint: absPt, clickState: Int64(pairIdx), flags: modifiers)
                                    usleep(fgHoldUs)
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
        } else if explicitFG && allowActivate, let rx = ctx.relX, let ry = ctx.relY {
            showClickCursor(rxOpt: ctx.relX, ryOpt: ctx.relY, targetRect: ctx.liveMatchedAbsRect ?? absRect(for: ctx.matched))
            let absPt = CGPoint(x: winInfo.bounds.origin.x + CGFloat(rx), y: winInfo.bounds.origin.y + CGFloat(ry))
            let spec = mouseButtonParams(buttonStr)
            let pairs = (doubleClick && spec.btn == .left) ? 2 : 1
            let fgHoldUs: useconds_t = holdMs > 0 ? useconds_t(holdMs * 1000) : 24_000
            let holdAfter = shouldHoldForegroundAfterStep(actions: actions, currentIndex: ctx.stepIdx, allowActivate: allowActivate)
            let res = runInBatchForeground(holdAfter: holdAfter) {
                CGWarpMouseCursorPosition(absPt)
                for pairIdx in 1...pairs {
                    let d = postMouseEventHID(type: spec.down, button: spec.btn, absPoint: absPt, clickState: Int64(pairIdx), flags: modifiers)
                    usleep(fgHoldUs)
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
        if ok && tier != "already_selected" && !ctx.nextKind.isEmpty && ctx.nextKind != "wait_ms" {
            let pauseUs: useconds_t = (ctx.nextKind == "wait_text" || ctx.nextKind == "wait_gone" || ctx.nextKind == "wait_change") ? 25_000 : 70_000
            usleep(pauseUs)
        }
        return appendStepLog(["type": ctx.kind, "ok": ok, "tier": tier], stepIndex: ctx.stepIdx)
    }

    private func verifyFieldReadback(m: AXElemEntry, expected: String, appended: Bool, maxWaitMs: Int) -> (verified: Bool, afterVal: String, nowFocused: Bool) {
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
            } else if textValueMatches(readback: lastVal, expected: expected, appended: appended) {
                return (true, lastVal, seenFocus)
            }
            usleep(12_000)
        }
        return (false, lastVal, seenFocus)
    }

    private func handleType(_ ctx: inout StepTargetContext) -> Bool {
        let textVal = ctx.step["value"] as? String ?? (ctx.step["text"] as? String ?? "")
        let submit = ctx.step["submit"] as? Bool ?? false
        let shouldAppend = ctx.step["append"] as? Bool ?? false
        let shouldClear = ctx.step["clear"] as? Bool ?? !shouldAppend
        let explicitFG = ctx.step["foreground"] as? Bool ?? false
        let shiftEnterNewlines = ctx.step["shift_enter_newlines"] as? Bool ?? false
        var ok = false
        var tier = "none"
        var stepDetail: String? = nil

        var typeTargetBox = ctx.liveMatchedAbsRect ?? absRect(for: ctx.matched)
        if let m = ctx.matched, ctx.isOutOfViewport(m, winBounds: winInfo.bounds), ctx.getMatchedActions().contains("AXScrollToVisible") {
            _ = AXUIElementPerformAction(m.element, "AXScrollToVisible" as CFString)
            usleep(45_000)
            if let updatedRect = copyAXRect(m.element), updatedRect.width > 0, updatedRect.height > 0 {
                ctx.liveMatchedAbsRect = updatedRect
                ctx.relX = Double(updatedRect.midX - winInfo.bounds.origin.x)
                ctx.relY = Double(updatedRect.midY - winInfo.bounds.origin.y)
                typeTargetBox = updatedRect
            }
        }

        let typeStatusLabel = overlayStatus(verb: "Type", ctx: ctx)
        if explicitFG && allowActivate {
            if let rx = ctx.relX, let ry = ctx.relY {
                let absVisPt = CGPoint(x: winInfo.bounds.origin.x + CGFloat(rx), y: winInfo.bounds.origin.y + CGFloat(ry))
                VirtualCursorOverlay.shared.moveAndPerform(to: absVisPt, winInfo: winInfo, targetRect: typeTargetBox, effect: .leftClick, fastInBatch: true, statusLabel: typeStatusLabel)
            }
            let holdAfter = shouldHoldForegroundAfterStep(actions: actions, currentIndex: ctx.stepIdx, allowActivate: allowActivate)
            let fgRx = ctx.relX
            let fgRy = ctx.relY
            let res = runInBatchForeground(holdAfter: holdAfter) {
                if let rx = fgRx, let ry = fgRy {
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
            if ok && !submit, let m = ctx.matched {
                let fgCheck = verifyFieldReadback(m: m, expected: textVal, appended: shouldAppend, maxWaitMs: textVal.count > 200 ? 320 : 180)
                if fgCheck.verified {
                    tier = "tier4_foreground_type_verified"
                } else {
                    ok = false
                    tier = "tier4_type_mismatch"
                    stepDetail = describeTextMismatch(readback: fgCheck.afterVal, expected: textVal, isSecret: m.subrole == "AXSecureTextField")
                }
            }
        }

        let beforeVal = (!ok ? ctx.matched.map { copyAXString($0.element, kAXValueAttribute) } : nil) ?? ""
        // Never bypass real keystrokes with direct AXValue assignment on web inputs (breaks React/Angular controlled state)
        let allowDirectAXSet = !explicitFG && shouldClear && !(shiftEnterNewlines && textVal.contains("\n")) && ((ctx.kind == "set_value") || (ctx.matched?.inWebArea == false))
        if !ok && allowDirectAXSet && !shouldAppend, let m = ctx.matched {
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
                if ok, let rx = ctx.relX, let ry = ctx.relY {
                    let absVisPt = CGPoint(x: winInfo.bounds.origin.x + CGFloat(rx), y: winInfo.bounds.origin.y + CGFloat(ry))
                    VirtualCursorOverlay.shared.moveAndPerform(to: absVisPt, winInfo: winInfo, targetRect: typeTargetBox, effect: .leftClick, fastInBatch: true, statusLabel: typeStatusLabel)
                }
                if ok && submit {
                    usleep(40_000)
                    if acquireBatchFocus(requireKeyboardIdle: true) {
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
            if !acquireBatchFocus(requireKeyboardIdle: true) {
                ok = false
                tier = "yielded_user_active"
            } else {
                if let rx = ctx.relX, let ry = ctx.relY {
                    let absVisPt = CGPoint(x: winInfo.bounds.origin.x + CGFloat(rx), y: winInfo.bounds.origin.y + CGFloat(ry))
                    let fastType = (ctx.nextKind == "type" || ctx.nextKind == "set_value") || (ctx.stepIdx > 0)
                    VirtualCursorOverlay.shared.moveAndPerform(to: absVisPt, winInfo: winInfo, targetRect: typeTargetBox, effect: .leftClick, fastInBatch: fastType, statusLabel: typeStatusLabel)
                }

                let matchedElem = ctx.matched
                var workRelX = ctx.relX
                var workRelY = ctx.relY
                let matchedActions = ctx.getMatchedActions()

                func focusTargetField(refreshRect: Bool) -> Bool {
                    if refreshRect, let m = matchedElem, let lr = copyAXRect(m.element), lr.width > 0, lr.height > 0 {
                        workRelX = Double(lr.midX - winInfo.bounds.origin.x)
                        workRelY = Double(lr.midY - winInfo.bounds.origin.y)
                    }
                    if !refreshRect, let m = matchedElem, isTextInputRole(m.role), m.role != "AXComboBox",
                       copyAXBool(m.element, kAXFocusedAttribute) == true {
                        return true
                    }
                    if let rx = workRelX, let ry = workRelY {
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
                    guard let m = matchedElem else {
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
                    if m.inWebArea && m.role != "AXComboBox" && m.role != "AXPopUpButton" && matchedActions.contains("AXPress") {
                        _ = AXUIElementPerformAction(m.element, "AXPress" as CFString)
                    }
                    if let lr = copyAXRect(m.element), lr.width > 0, lr.height > 0 {
                        workRelX = Double(lr.midX - winInfo.bounds.origin.x)
                        workRelY = Double(lr.midY - winInfo.bounds.origin.y)
                    }
                    if let rx = workRelX, let ry = workRelY, m.role != "AXComboBox", m.role != "AXPopUpButton" {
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
                    if let m = matchedElem {
                        let curVal = copyAXString(m.element, kAXValueAttribute)
                        if curVal.isEmpty { return true }
                        guard focusConfirmed else { return false }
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
                        _ = postKeyChordBackground(winInfo: winInfo, spec: "cmd+a", globalHID: false, manageFocus: false)
                        usleep(55_000)
                        _ = postKeyChordBackground(winInfo: winInfo, spec: "delete", globalHID: false, manageFocus: false)
                        for _ in 0..<16 {
                            if copyAXString(m.element, kAXValueAttribute).isEmpty {
                                return true
                            }
                            usleep(10_000)
                        }
                        usleep(35_000)
                        return true
                    }
                    if workRelX != nil {
                        _ = postKeyChordBackground(winInfo: winInfo, spec: "cmd+a", globalHID: false, manageFocus: false)
                        usleep(55_000)
                        _ = postKeyChordBackground(winInfo: winInfo, spec: "delete", globalHID: false, manageFocus: false)
                        usleep(45_000)
                    }
                    return true
                }

                let focusConfirmed = focusTargetField(refreshRect: false)
                let curVal = matchedElem.map { copyAXString($0.element, kAXValueAttribute) } ?? beforeVal
                var didType = false
                var userTypedDuring = false
                var alreadyUpdated = false
                var preSubmitVerified = false
                var didSendSubmit = false

                if !textVal.isEmpty && !shouldAppend && textValueMatches(readback: curVal, expected: textVal, appended: false) && curVal != beforeVal {
                    didType = true
                    alreadyUpdated = true
                } else if matchedElem != nil && !focusConfirmed && shouldClear && !curVal.isEmpty {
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
                        let typeRes = postUnicodeTextBackgroundDetailed(
                            pid: winInfo.pid,
                            windowID: winInfo.windowID,
                            text: textVal,
                            globalHID: false,
                            shiftEnterNewlines: shiftEnterNewlines,
                            abortOnUserTyping: !submit
                        )
                        didType = typeRes.ok
                        userTypedDuring = typeRes.userTypedDuring

                        if userTypedDuring && !didType && !submit && !shouldAppend, let m = matchedElem, m.subrole != "AXSecureTextField" {
                            // Wait for user to finish typing, then perform one clean clear-and-retype recovery
                            if waitForKeyboardIdle(minIdleSec: 0.45, maxWaitSec: 1.5) {
                                let retryFocused = focusTargetField(refreshRect: true)
                                if retryFocused && clearTargetField(focusConfirmed: true) {
                                    let retryRes = postUnicodeTextBackgroundDetailed(
                                        pid: winInfo.pid,
                                        windowID: winInfo.windowID,
                                        text: textVal,
                                        globalHID: false,
                                        chunkUnits: 8,
                                        interChunkUs: 10_000,
                                        shiftEnterNewlines: shiftEnterNewlines,
                                        abortOnUserTyping: true
                                    )
                                    didType = retryRes.ok
                                    userTypedDuring = retryRes.userTypedDuring
                                }
                            }
                        }

                        if didType && submit, let m = matchedElem {
                            let preWaitMs = textVal.count > 200 ? 320 : 160
                            let preCheck = verifyFieldReadback(m: m, expected: textVal, appended: shouldAppend, maxWaitMs: preWaitMs)
                            let isLikelyOmnibox = !m.inWebArea || (m.rect.minY < 110 && isTextInputRole(m.role)) || textVal.lowercased().hasPrefix("http://") || textVal.lowercased().hasPrefix("https://")
                            if preCheck.verified {
                                preSubmitVerified = true
                            } else if isLikelyOmnibox && !shouldAppend && !textVal.isEmpty {
                                let expLow = textVal.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                                let actLow = preCheck.afterVal.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                                if actLow.count > expLow.count && actLow.hasPrefix(expLow) {
                                    _ = postKeyChordBackground(winInfo: winInfo, spec: "delete", globalHID: false, manageFocus: false)
                                    usleep(28_000)
                                    if verifyFieldReadback(m: m, expected: textVal, appended: shouldAppend, maxWaitMs: 120).verified {
                                        preSubmitVerified = true
                                    }
                                }
                            }
                            if !preSubmitVerified && !shouldAppend && m.subrole != "AXSecureTextField" {
                                let retryFocused = focusTargetField(refreshRect: true)
                                if retryFocused && clearTargetField(focusConfirmed: true) {
                                    let retyped = postUnicodeTextBackgroundDetailed(
                                        pid: winInfo.pid,
                                        windowID: winInfo.windowID,
                                        text: textVal,
                                        globalHID: false,
                                        chunkUnits: 8,
                                        interChunkUs: 10_000,
                                        shiftEnterNewlines: shiftEnterNewlines,
                                        abortOnUserTyping: false
                                    )
                                    userTypedDuring = userTypedDuring || retyped.userTypedDuring
                                    if retyped.ok {
                                        usleep(30_000)
                                        let retryCheck = verifyFieldReadback(m: m, expected: textVal, appended: shouldAppend, maxWaitMs: 180)
                                        if retryCheck.verified {
                                            preSubmitVerified = true
                                        } else if isLikelyOmnibox {
                                            let expLow = textVal.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                                            let actLow = retryCheck.afterVal.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                                            if actLow.count > expLow.count && actLow.hasPrefix(expLow) {
                                                _ = postKeyChordBackground(winInfo: winInfo, spec: "delete", globalHID: false, manageFocus: false)
                                                usleep(28_000)
                                                preSubmitVerified = verifyFieldReadback(m: m, expected: textVal, appended: shouldAppend, maxWaitMs: 120).verified
                                            }
                                        }
                                    }
                                }
                            }
                            if preSubmitVerified || m.subrole == "AXSecureTextField" {
                                usleep(35_000)
                                _ = postKeyChordBackground(winInfo: winInfo, spec: "return", globalHID: false, manageFocus: false)
                                didSendSubmit = true
                            }
                        } else if didType && submit {
                            usleep(45_000)
                            _ = postKeyChordBackground(winInfo: winInfo, spec: "return", globalHID: false, manageFocus: false)
                            didSendSubmit = true
                        }
                        if didType {
                            usleep(textVal.count > 200 ? 28_000 : (ctx.nextKind == "type" ? 10_000 : 16_000))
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
                    } else if let m = matchedElem {
                        let waitBudgetMs = textVal.count > 200 ? 400 : 180
                        var check = verifyFieldReadback(m: m, expected: textVal, appended: shouldAppend, maxWaitMs: waitBudgetMs)
                        if !check.verified && !submit && !shouldAppend && m.subrole != "AXSecureTextField" {
                            if waitForKeyboardIdle(minIdleSec: 0.35, maxWaitSec: 1.0) {
                                let retryFocused = focusTargetField(refreshRect: true)
                                if retryFocused && clearTargetField(focusConfirmed: true) {
                                    let retyped = postUnicodeTextBackgroundDetailed(
                                        pid: winInfo.pid,
                                        windowID: winInfo.windowID,
                                        text: textVal,
                                        globalHID: false,
                                        chunkUnits: 8,
                                        interChunkUs: 10_000,
                                        shiftEnterNewlines: shiftEnterNewlines,
                                        abortOnUserTyping: true
                                    )
                                    userTypedDuring = retyped.userTypedDuring
                                    if retyped.ok {
                                        usleep(35_000)
                                        check = verifyFieldReadback(m: m, expected: textVal, appended: shouldAppend, maxWaitMs: textVal.count > 200 ? 420 : 200)
                                    }
                                }
                            }
                        }
                        let nowTitle = didSendSubmit ? (freshAXWindowTitle(winInfo: winInfo) ?? beforeTitle) : beforeTitle
                        let titleChanged = didSendSubmit && !titlesMatchForTabGuard(beforeTitle, nowTitle)
                        let outcome = evaluateTypeReadbackOutcome(
                            readback: check.afterVal,
                            expected: textVal,
                            beforeVal: beforeVal,
                            appended: shouldAppend,
                            submit: didSendSubmit,
                            isSecret: m.subrole == "AXSecureTextField",
                            userTypedDuring: userTypedDuring,
                            titleChanged: titleChanged,
                            nowFocused: check.nowFocused
                        )
                        ok = outcome.ok
                        tier = outcome.tier
                        stepDetail = outcome.detail
                    } else {
                        ok = !userTypedDuring
                        tier = userTypedDuring ? "tier3_type_user_interfered" : "tier3_skylight_type"
                    }
                } else if userTypedDuring {
                    ok = false
                    tier = "tier3_type_user_interfered"
                    if let m = matchedElem {
                        let rb = copyAXString(m.element, kAXValueAttribute)
                        stepDetail = describeTextMismatch(readback: rb, expected: textVal, isSecret: m.subrole == "AXSecureTextField")
                    }
                }
                ctx.relX = workRelX
                ctx.relY = workRelY
            }
        }

        releaseSamePidMicroLeaseIfNeeded()
        if ok { cacheDirty = true; axFresh = false }
        if ok && !ctx.nextKind.isEmpty && ctx.nextKind != "wait_ms" && !(tier == "tier3_skylight_type_verified" && (ctx.nextKind == "type" || ctx.nextKind == "set_value")) {
            let pauseUs: useconds_t = (ctx.nextKind == "type" || ctx.nextKind == "set_value")
                ? 12_000
                : ((ctx.nextKind == "wait_text" || ctx.nextKind == "wait_gone" || ctx.nextKind == "wait_change") ? 20_000 : 35_000)
            usleep(pauseUs)
        }
        var logEntry: [String: Any] = ["type": ctx.kind, "ok": ok, "tier": tier]
        if let d = stepDetail, !d.isEmpty {
            logEntry["detail"] = d
        }
        return appendStepLog(logEntry, stepIndex: ctx.stepIdx)
    }

    private func handleScroll(_ ctx: inout StepTargetContext) -> Bool {
        let dir = (ctx.step["direction"] as? String ?? "").lowercased()
        let amount = max(1, min(30, (ctx.step["amount"] as? NSNumber)?.intValue ?? 3))
        let explicitFG = ctx.step["foreground"] as? Bool ?? false
        var dy = Int32((ctx.step["delta"] as? NSNumber)?.intValue ?? (ctx.step["dy"] as? NSNumber)?.intValue ?? 0)
        var dx = Int32((ctx.step["dx"] as? NSNumber)?.intValue ?? 0)
        if dy == 0 && dx == 0 {
            switch dir {
            case "up": dy = Int32(amount * 2)
            case "down": dy = -Int32(amount * 2)
            case "left": dx = Int32(amount * 2)
            case "right": dx = -Int32(amount * 2)
            default: dy = -5
            }
        }

        let rx = ctx.relX ?? Double(winInfo.bounds.width * 0.5)
        let ry = ctx.relY ?? Double(winInfo.bounds.height * 0.5)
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
        } else if performAXRevealScroll(winInfo: winInfo, absPt: absPt, matched: ctx.matched, dyLines: Int(dy), dxLines: Int(dx)) {
            VirtualCursorOverlay.shared.moveAndPerform(to: absPt, winInfo: winInfo, targetRect: nil, effect: .scroll(dx: dx, dy: dy))
            ok = true
            tier = "tier1_ax_reveal_scroll"
        }

        if !ok && !explicitFG {
            let preScrollHash: UInt64? = CaptureManager.shared.captureCGImage(windowID: winInfo.windowID, maxEdge: 320, preferCachedMaxAgeMs: 0.0, expectedSize: winInfo.bounds.size).flatMap { CaptureManager.shared.hashCGImage64x64($0.0) }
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
                if ok, let beforeH = preScrollHash {
                    usleep(75_000)
                    var afterH = CaptureManager.shared.captureCGImage(windowID: winInfo.windowID, maxEdge: 320, preferCachedMaxAgeMs: 0.0, expectedSize: winInfo.bounds.size).flatMap { CaptureManager.shared.hashCGImage64x64($0.0) }
                    if let ah = afterH, ah == beforeH, dy != 0,
                       (knownBrowserAppNames.contains(winInfo.appName) || AXCache.shared.getLastWebArea(windowID: winInfo.windowID) != nil) {
                        if let wa = AXCache.shared.getLastWebArea(windowID: winInfo.windowID) {
                            AXUIElementSetAttributeValue(wa, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                        }
                        let usePageKey = abs(dy) >= 8
                        let keyName = usePageKey ? (dy < 0 ? "pagedown" : "pageup") : (dy < 0 ? "down" : "up")
                        let reps = usePageKey ? max(1, min(3, (abs(Int(dy)) + 9) / 10)) : max(2, min(6, abs(Int(dy))))
                        var keySent = false
                        for _ in 0..<reps {
                            if postKeyChordBackground(winInfo: winInfo, spec: keyName, globalHID: false, manageFocus: false) {
                                keySent = true
                            }
                            usleep(25_000)
                        }
                        if keySent {
                            usleep(75_000)
                            afterH = CaptureManager.shared.captureCGImage(windowID: winInfo.windowID, maxEdge: 320, preferCachedMaxAgeMs: 0.0, expectedSize: winInfo.bounds.size).flatMap { CaptureManager.shared.hashCGImage64x64($0.0) }
                            if let kh = afterH, kh != beforeH {
                                ok = true
                                tier = "tier3_bg_key_scroll"
                            }
                        }
                    }
                    if allowActivate, let ah = afterH, ah == beforeH {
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
                    }
                }
            }
        }
        releaseSamePidMicroLeaseIfNeeded()
        if ok { cacheDirty = true; axFresh = false }
        return appendStepLog(["type": "scroll", "delta": dy, "dx": dx, "ok": ok, "tier": tier], stepIndex: ctx.stepIdx)
    }

    private func handleDragOrStroke(step: [String: Any], stepIdx: Int, kind: String, isOptional: Bool = false) -> Bool {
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
                return appendStepLog(["type": kind, "ok": false, "tier": "invalid_points"], stepIndex: stepIdx)
            }
        } else if kind == "stroke" || kind == "path" {
            return appendStepLog(["type": kind, "ok": false, "tier": "invalid_points"], stepIndex: stepIdx)
        } else {
            let startRes = resolveDragEndpoint(prefix: "from_")
            let endRes = resolveDragEndpoint(prefix: "to_")
            guard !startRes.missing, !endRes.missing, let fromRel = startRes.pt, let toRel = endRes.pt else {
                if isOptional {
                    return appendStepLog(["type": kind, "ok": true, "tier": "optional_not_found"], stepIndex: stepIdx)
                }
                var dragMiss: [String: Any] = ["type": kind, "ok": false, "tier": "target_not_found"]
                let missQ = startRes.missing ? (step["from_query"] as? String) : (step["to_query"] as? String)
                if let qStr = missQ, !qStr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let near = AXCache.shared.closestMatches(windowID: winInfo.windowID, query: qStr, limit: 3)
                    if !near.isEmpty {
                        dragMiss["detail"] = "closest=[\(near.joined(separator: ", "))]"
                    }
                }
                return appendStepLog(dragMiss, stepIndex: stepIdx)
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
            let dragWinInfo = winInfo
            ok = skyLightBackgroundDrag(
                winInfo: dragWinInfo,
                pointsRel: pointsRel,
                button: buttonStr,
                modifiers: modifiers,
                stepsPerSegment: stepsPerSeg,
                linear: useLinear,
                manageFocus: false,
                sendPrimer: !windowPrimed,
                onStep: { pt in
                    VirtualCursorOverlay.shared.dragUpdate(to: pt, winInfo: dragWinInfo)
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
        return appendStepLog(["type": kind, "ok": ok, "tier": dragTier], stepIndex: stepIdx)
    }

    private func handleCapture(step: [String: Any], stepIdx: Int) -> Bool {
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

        if let sp = savePath, !sp.isEmpty, validateSafeImageOutputPath(sp) == nil {
            return appendStepLog(["type": "capture", "ok": false, "tier": "invalid_save_path"], stepIndex: stepIdx)
        }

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
                if writeImageFile(outCG, toPath: sp) == nil {
                    return appendStepLog(["type": "capture", "ok": false, "tier": "save_failed"], stepIndex: stepIdx)
                }
            }
            captures.append((outCG, tileLabel))
            return appendStepLog(["type": "capture", "ok": true, "tier": srcKind], stepIndex: stepIdx)
        }
        return appendStepLog(["type": "capture", "ok": false, "tier": "capture_failed"], stepIndex: stepIdx)
    }

    private func handleAnnotate(_ ctx: inout StepTargetContext) -> Bool {
        let rawLabel = ((ctx.step["label"] as? String)
            ?? (ctx.step["text"] as? String)
            ?? (ctx.step["value"] as? String)
            ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveLabel = !rawLabel.isEmpty
            ? rawLabel
            : (ctx.matched?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
        let hasPoint = (ctx.relX != nil && ctx.relY != nil)
        if effectiveLabel.isEmpty && !hasPoint {
            return appendStepLog(["type": "annotate", "ok": false, "tier": "missing_label"], stepIndex: ctx.stepIdx)
        }
        let rx = ctx.relX ?? Double(winInfo.bounds.width * 0.5)
        let ry = ctx.relY ?? Double(min(110.0, winInfo.bounds.height * 0.20))
        let absPt = CGPoint(x: winInfo.bounds.origin.x + CGFloat(rx), y: winInfo.bounds.origin.y + CGFloat(ry))
        let targetBox = ctx.liveMatchedAbsRect ?? absRect(for: ctx.matched)
        let durationMs = max(300, min(10_000, (ctx.step["ms"] as? NSNumber)?.intValue ?? 2500))
        VirtualCursorOverlay.shared.showAnnotation(
            at: absPt,
            targetRect: targetBox,
            label: effectiveLabel,
            winInfo: winInfo,
            durationMs: durationMs
        )
        let sxOut = winInfo.bounds.width > 0 ? (coordSpace.width / winInfo.bounds.width) : 1.0
        let syOut = winInfo.bounds.height > 0 ? (coordSpace.height / winInfo.bounds.height) : 1.0
        let cx = Int((CGFloat(rx) * sxOut).rounded())
        let cy = Int((CGFloat(ry) * syOut).rounded())
        let detail = effectiveLabel.isEmpty ? "@\(cx),\(cy) \(durationMs)ms" : "\"\(String(effectiveLabel.prefix(36)))\" @\(cx),\(cy) \(durationMs)ms"
        return appendStepLog(["type": "annotate", "ok": true, "tier": "overlay_annotate", "detail": detail], stepIndex: ctx.stepIdx)
    }
}

func executeBatchActions(
    winInfo: WinInfo,
    actions: [[String: Any]],
    allowActivate: Bool,
    maxEdge: Int,
    stopOnError: Bool = true,
    agentID: String? = nil
) -> (logs: [[String: Any]], captures: [(CGImage, String)], axFresh: Bool, hadCanvasDraw: Bool) {
    let session = BatchActionSession(
        winInfo: winInfo,
        actions: actions,
        allowActivate: allowActivate,
        maxEdge: maxEdge,
        stopOnError: stopOnError,
        agentID: agentID
    )
    return session.run()
}

final class AsyncBox<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}
