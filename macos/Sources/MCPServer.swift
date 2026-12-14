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

// MARK: - MCP JSON-RPC 2.0 Transport & Tool Router

enum TransportMode {
    case newlineJSON
    case contentLength
}

let stdoutLock = NSLock()

func writeJSONRPC(_ payload: [String: Any], mode: TransportMode) {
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

func makeToolTextContent(_ text: String, isError: Bool = false) -> [String: Any] {
    return [
        "content": [["type": "text", "text": text]],
        "isError": isError
    ]
}

func cgDisplayBoundsContaining(_ pt: CGPoint) -> CGRect {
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

func cascadeBrowserWindowIfNeeded(newWin: WinInfo, siblingCount: Int) {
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
func runProcessWithTimeout(executable: String, arguments: [String], timeoutSec: TimeInterval = 6.0) -> Bool {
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

func validateOpenURL(_ raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty,
          !trimmed.hasPrefix("-"),
          !trimmed.contains("\0"),
          !trimmed.contains("\n"),
          !trimmed.contains("\r") else {
        return nil
    }
    let low = trimmed.lowercased()
    if low == "about:blank" {
        return "about:blank"
    }
    guard low.hasPrefix("https://") || low.hasPrefix("http://") else {
        return nil
    }
    guard let comps = URLComponents(string: trimmed),
          let scheme = comps.scheme?.lowercased(),
          (scheme == "http" || scheme == "https"),
          let host = comps.host, !host.isEmpty else {
        return nil
    }
    return trimmed
}

func validateOpenApp(_ raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty,
          !trimmed.hasPrefix("-"),
          !trimmed.contains("\0"),
          !trimmed.contains("\n"),
          !trimmed.contains("\r") else {
        return nil
    }
    return trimmed
}

func openDedicatedBrowserWindow(appHint: String?, urlStr: String?, agentID: String? = nil) -> Int? {
    let cleanURL: String
    if let rawURL = urlStr?.trimmingCharacters(in: .whitespacesAndNewlines), !rawURL.isEmpty {
        guard let validURL = validateOpenURL(rawURL) else { return nil }
        cleanURL = validURL
    } else {
        cleanURL = "about:blank"
    }
    let validatedHint: String?
    if let rawHint = appHint?.trimmingCharacters(in: .whitespacesAndNewlines), !rawHint.isEmpty {
        guard let validApp = validateOpenApp(rawHint) else { return nil }
        validatedHint = validApp
    } else {
        validatedHint = nil
    }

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
        if let hint = validatedHint {
            return hint
        }
        if let runningBrowser = beforeWins.first(where: { knownBrowserAppNames.contains($0.appName) }) {
            return runningBrowser.appName
        }
        return "Safari"
    }()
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

func handleToolCall(name: String, args: [String: Any], allowCLIBridge: Bool = false) -> [String: Any] {
    let t0 = DispatchTime.now().uptimeNanoseconds
    let agentID = ConcurrencyCoordinator.sanitizeAgentID(args["agent_id"] as? String)

    switch name {
    case "cua_windows":
        let openNewWindow = args["new_window"] as? Bool ?? false
        let rawAppArg = (args["open_app"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawURLArg = (args["open_url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        var appPathArg: String? = nil
        if let rawApp = rawAppArg, !rawApp.isEmpty {
            guard let validApp = validateOpenApp(rawApp) else {
                return makeToolTextContent("Invalid open_app value: must be a non-empty app name or path without leading '-' or control characters", isError: true)
            }
            appPathArg = validApp
        }
        var urlArg: String? = nil
        if let rawURL = rawURLArg, !rawURL.isEmpty {
            guard let validURL = validateOpenURL(rawURL) else {
                return makeToolTextContent("Invalid open_url value: only http://, https://, and about:blank URLs without control characters are allowed", isError: true)
            }
            urlArg = validURL
        }
        var spawnedWID: Int? = nil
        if openNewWindow && (appPathArg != nil || urlArg != nil) {
            spawnedWID = openDedicatedBrowserWindow(appHint: appPathArg, urlStr: urlArg, agentID: agentID)
        } else if let appPath = appPathArg {
            let origFront = SkyLightBridge.shared.liveFrontmostPID()
            _ = runProcessWithTimeout(executable: "/usr/bin/open", arguments: ["-g", "-a", appPath], timeoutSec: 6.0)
            usleep(250_000)
            if let fPID = origFront, let live = SkyLightBridge.shared.liveFrontmostPID(), live != fPID {
                FocusStealPreventer.shared.beginLease(guardedPID: live, restorePID: fPID, maxSeconds: 1.2)
                FocusStealPreventer.shared.endLease(guardedPID: live, restorePID: fPID, trailingMs: 360)
            }
        } else if let urlStr = urlArg {
            let origFront = SkyLightBridge.shared.liveFrontmostPID()
            _ = runProcessWithTimeout(executable: "/usr/bin/open", arguments: ["-g", "--", urlStr], timeoutSec: 6.0)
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
        let savePath = (args["save_path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let sp = savePath, !sp.isEmpty, validateSafeImageOutputPath(sp) == nil {
            return makeToolTextContent("Invalid or unsafe save_path: must be a regular .png/.jpg/.jpeg file and not a symlink", isError: true)
        }
        let needCapture = wantImg || (savePath != nil && !(savePath!.isEmpty))
        let maxEdgeCap = needCapture ? 1920 : 4096
        let defaultObsMaxEdge = (savePath != nil && !(savePath!.isEmpty)) ? 1280 : 1024
        let maxEdge = max(384, min(maxEdgeCap, (args["max_edge"] as? NSNumber)?.intValue ?? defaultObsMaxEdge))
        let tabsMode = ((args["tabs"] as? String) ?? "compact").lowercased()
        let compactTabs = (tabsMode != "all")
        let filterQuery = (args["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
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
            entries = walkAndCacheAX(winInfo: winInfo, compactTabs: compactTabs)
            group.wait()
        } else {
            if wantAX {
                entries = walkAndCacheAX(winInfo: winInfo, compactTabs: compactTabs)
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
                var obsHash: UInt64? = nil
                if reqCrop == nil {
                    coordSpace = CGSize(width: iw, height: ih)
                    let lostInner = AXCache.shared.lostNestedPageContent(windowID: wid)
                    let checkFlat = wantAX && (entries.isEmpty || lostInner || entries.allSatisfy({ $0.isTab }))
                    let roiRes = CaptureManager.shared.recordObservedRoiAndCheckFlat(windowID: wid, cg: outCG, checkFlat: checkFlat)
                    obsFlatFrame = roiRes.isFlat
                    obsHash = roiRes.hash
                }
                imgInfo = "image=\(iw)x\(ih) jpeg_bytes=\(jpegData.count) src=\(srcKind)"
                if let sp = savePath, !sp.isEmpty {
                    if validateSafeImageOutputPath(sp) == nil {
                        imgInfo += " save_error=invalid_or_unsafe_path"
                    } else if let saved = writeImageFile(outCG, toPath: sp) {
                        imgInfo += " saved=\(saved)"
                    } else {
                        imgInfo += " save_error=write_failed"
                    }
                }
                if wantImg {
                    if reqCrop == nil, let h = obsHash {
                        CaptureManager.shared.recordInlineImageHash(windowID: wid, hash: h)
                    }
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
        let urlTag = AXCache.shared.getLastURL(windowID: wid).map { " url=\"\($0)\"" } ?? ""
        let totalTabCount = AXCache.shared.getAllTabs(windowID: wid).count
        let emittedTabCount = AXCache.shared.getEmittedTabCount(windowID: wid)
        let tabsTag = (wantAX && totalTabCount > emittedTabCount)
            ? " tabs=\(totalTabCount)(showing \(emittedTabCount); pass tabs=\"all\" to list)"
            : ""
        let header = "wid=\(wid) app=\"\(winInfo.appName)\" title=\"\(shortObsTitle)\"\(urlTag) size=\(Int(winInfo.bounds.width))x\(Int(winInfo.bounds.height)) coord_space=\(Int(coordSpace.width))x\(Int(coordSpace.height)) ax_count=\(entries.count)\(tabsTag) \(imgInfo)\(crashTag) latency_ms=\(String(format: "%.1f", ms))"
        let crashHint = obsFlatFrame ? "\n--- RENDERER WARNING ---\nPage returned 0 content controls and a nearly blank/uniform frame (likely browser renderer crash or unloaded tab). Avoid repeating the same failing sequence more than twice; reload once or switch browsers." : ""
        let axSection: String
        if !wantAX {
            axSection = ""
        } else if !filterQuery.isEmpty {
            let qLow = filterQuery.lowercased()
            let inViewMatches = entries.filter {
                $0.title.lowercased().contains(qLow) || $0.value.lowercased().contains(qLow)
            }
            let offMatches = searchOffscreenAX(winInfo: winInfo, query: filterQuery, maxMatches: 10).filter { $0.direction != "in_view" }
            var parts: [String] = []
            if !inViewMatches.isEmpty {
                parts.append(formatAXLines(inViewMatches, winBounds: winInfo.bounds, coordSpace: coordSpace))
            } else {
                parts.append("(no in-view matches for \"\(filterQuery)\")")
            }
            if !offMatches.isEmpty {
                let offLines = offMatches.map { hit in
                    let r = simplifyRole(hit.entry.role, subrole: hit.entry.subrole)
                    let lbl = !hit.entry.title.isEmpty ? hit.entry.title : hit.entry.value
                    return "  offscreen(\(hit.direction)) \(r) \"\(lbl)\""
                }
                parts.append("--- OFFSCREEN MATCHES (use scroll_to) ---\n" + offLines.joined(separator: "\n"))
            }
            axSection = "\n" + parts.joined(separator: "\n")
        } else {
            axSection = "\n" + formatAXLines(entries, winBounds: winInfo.bounds, coordSpace: coordSpace)
        }
        let body = header + crashHint + axSection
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
        let maxEdgeCap = (imagePolicy == "never") ? 4096 : 1920
        let maxEdge = max(384, min(maxEdgeCap, (args["max_edge"] as? NSNumber)?.intValue ?? 1024))
        let collagePath = (args["collage_path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cp = collagePath, !cp.isEmpty, validateSafeImageOutputPath(cp) == nil {
            return makeToolTextContent("Invalid or unsafe collage_path: must be a regular .png/.jpg/.jpeg file and not a symlink", isError: true)
        }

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
            "already_selected", "already_in_view", "tier1_ax_scroll_to", "tier1_select_verified", "tier3_select_verified",
            "ax_poll", "timer", "overlay_annotate", "optional_not_found", "optional_timeout"
        ]
        let allStepsVerified = !logs.isEmpty && logs.allSatisfy {
            (($0["ok"] as? Bool) == true) && verifiedTiers.contains(($0["tier"] as? String) ?? "")
        }
        let lastKind = ((actions.last?["type"] as? String) ?? "").lowercased()
        let defaultSettleMs = (!observeAfter || axFresh || allStepsVerified || ["wait_ms", "wait_text", "wait_gone", "wait_change", "annotate"].contains(lastKind)) ? 0 : 90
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
        let nonVisualFailTiers: Set<String> = ["target_not_found", "missing_query", "missing_option", "missing_path", "missing_label", "file_not_found", "invalid_points", "unknown_key", "skipped_after_failure", "user_switched_tab", "yielded_user_active", "aborted_user_active", "window_owned_by_other_agent", "pid_lock_timeout", "hid_lock_timeout", "ax_poll"]
        let anyFailed = logs.contains { ($0["ok"] as? Bool) == false }
        let hasVisualFailure = logs.contains {
            (($0["ok"] as? Bool) == false) && !nonVisualFailTiers.contains(($0["tier"] as? String) ?? "")
        }
        let titleStableForDiff = (prevTitle != nil) && titlesMatchForTabGuard(prevTitle!, headerTitle)
        let canDiff = observeAfter && !skipPostObserve && ((axMode == "diff") || (axMode == "auto" && !prevEntries.isEmpty && titleStableForDiff && !anyFailed))
        let diffTextOpt: String? = canDiff ? formatAXDiff(prev: prevEntries, curr: entries, winBounds: winAfter.bounds, coordSpace: coordSpace) : nil
        let axDiffUnchanged = (diffTextOpt != nil && (diffTextOpt!.contains("(no AX changes)") || diffTextOpt!.contains("(no DOM changes)")))
        let visualMutatingKinds: Set<String> = ["click", "select", "key", "scroll", "scroll_to", "drag", "stroke", "path", "ax_action", "hover", "select_file"]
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
                let roiRes = CaptureManager.shared.recordObservedRoiAndCheckFlat(windowID: wid, cg: outCG, checkFlat: zeroContentEntries)
                actFlatFrame = roiRes.isFlat
                let prevInlineHash = CaptureManager.shared.lastInlineImageHash(windowID: wid)
                let dedupSkip = (imagePolicy == "auto") && !anyFailed && roiRes.hash != nil && prevInlineHash != nil && (roiRes.hash == prevInlineHash)
                if dedupSkip {
                    imgInfo = "image=unchanged"
                } else {
                    imgInfo = "image=\(iw)x\(ih) src=\(srcKind)"
                    if let h = roiRes.hash {
                        CaptureManager.shared.recordInlineImageHash(windowID: wid, hash: h)
                    }
                    content.append([
                        "type": "image",
                        "data": jpegData.base64EncodedString(),
                        "mimeType": "image/jpeg"
                    ])
                }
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
                            CaptureManager.shared.recordInlineImageHash(windowID: wid, hash: curHash)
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
            if validateSafeImageOutputPath(cp) == nil {
                collageInfo = " collage_error=invalid_or_unsafe_path"
            } else if let collageCG = composeCollageCGImage(tiles: captures, maxWidth: 1536),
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
        let actUrlTag = AXCache.shared.getLastURL(windowID: wid).map { " url=\"\($0)\"" } ?? ""
        var textOut = "wid=\(wid) title=\"\(shortTitle)\"\(actUrlTag) coord_space=\(Int(coordSpace.width))x\(Int(coordSpace.height)) executed=\(logs.count) any_failed=\(anyFailed) \(imgInfo)\(visualChangedTag)\(actCrashTag)\(collageInfo) latency_ms=\(String(format: "%.1f", ms))\n\(logsText)"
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

    case "_cli_inspect":
        guard allowCLIBridge else {
            return makeToolTextContent("Unknown tool: \(name)", isError: true)
        }
        guard let wid = (args["window_id"] as? NSNumber)?.intValue, wid > 0 else {
            return makeToolTextContent("Missing positive integer window_id", isError: true)
        }
        guard let winInfo = findWindow(wid) else {
            return makeToolTextContent("Window \(wid) not found", isError: true)
        }
        let maxElements = max(20, min(300, (args["max_elements"] as? NSNumber)?.intValue ?? 180))
        let compactTabs = (args["compact_tabs"] as? Bool) ?? false
        let preserveIDs = (args["preserve_ids"] as? Bool) ?? false
        let entries = walkAndCacheAX(winInfo: winInfo, maxElements: maxElements, preserveIDs: preserveIDs, compactTabs: compactTabs)
        // Store 1:1 window-logical coordSpace so subsequent CLI cua_act calls use exact window-relative points
        AXCache.shared.setCoordSpace(windowID: wid, size: winInfo.bounds.size)
        let obsTitle = AXCache.shared.getLastWalkedTitle(windowID: wid) ?? freshAXWindowTitle(winInfo: winInfo) ?? winInfo.title
        AXCache.shared.setLastTitle(windowID: wid, title: obsTitle)
        let elemDicts: [[String: Any]] = entries.map { e in
            let bx = Int(e.rect.minX.rounded())
            let by = Int(e.rect.minY.rounded())
            let bw = max(1, Int(e.rect.width.rounded()))
            let bh = max(1, Int(e.rect.height.rounded()))
            return [
                "id": e.id,
                "role": e.role,
                "subrole": e.subrole,
                "label": e.title,
                "value": e.value,
                "bounds": [bx, by, bw, bh],
                "center": [bx + bw / 2, by + bh / 2],
                "enabled": e.enabled,
                "selected": e.selected,
                "in_web_content": e.inWebArea,
                "is_tab": e.isTab,
            ]
        }
        let payload: [String: Any] = [
            "window_id": wid,
            "pid": Int(winInfo.pid),
            "app": winInfo.appName,
            "title": obsTitle,
            "url": AXCache.shared.getLastURL(windowID: wid) ?? "",
            "bounds": [Int(winInfo.bounds.minX.rounded()), Int(winInfo.bounds.minY.rounded()), Int(winInfo.bounds.width.rounded()), Int(winInfo.bounds.height.rounded())],
            "elements": elemDicts,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: []),
           let jsonStr = String(data: data, encoding: .utf8) {
            return makeToolTextContent(jsonStr)
        }
        return makeToolTextContent("Failed to serialize _cli_inspect payload", isError: true)

    default:
        return makeToolTextContent("Unknown tool: \(name)", isError: true)
    }
}

func processJSONRPCMessage(_ msg: [String: Any], mode: TransportMode, allowCLIBridge: Bool = false) {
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
        let result = handleToolCall(name: toolName, args: toolArgs, allowCLIBridge: allowCLIBridge)
        writeJSONRPC(["jsonrpc": "2.0", "id": reqID, "result": result], mode: mode)

    default:
        writeJSONRPC([
            "jsonrpc": "2.0",
            "id": reqID,
            "error": ["code": -32601, "message": "Method not found: \(method)"]
        ], mode: mode)
    }
}

func consumeNextJSONRPCFrame(from buffer: inout Data) -> (Data, TransportMode)? {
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

func runMCPServer(allowCLIBridge: Bool = false) {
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
                    processJSONRPCMessage(msg, mode: mode, allowCLIBridge: allowCLIBridge)
                }
            } else {
                processJSONRPCMessage(msg, mode: mode, allowCLIBridge: allowCLIBridge)
            }
        }
    }
    rpcQueue.waitUntilAllOperationsAreFinished()
    CaptureManager.shared.closeStream()
    exit(0)
}

