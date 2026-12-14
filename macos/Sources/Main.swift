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

nonisolated(unsafe) var gSignalSources: [DispatchSourceSignal] = []

func installSafeShutdownSignals() {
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

            // NBSP normalization (rich-text editors) and canonical role alias matching
            expect(textValueMatches(readback: "Hello\u{00A0}world  test", expected: "Hello world test"), "nbsp_rich_text_match")
            expect(matchesRoleFilter(role: "AXPopUpButton", subrole: "", isTab: false, filter: "dropdown"), "role_alias_dropdown")
            expect(matchesRoleFilter(role: "AXTextField", subrole: "", isTab: false, filter: "textbox"), "role_alias_textbox")
            expect(matchesRoleFilter(role: "AXPopUpButton", subrole: "", isTab: false, filter: "button", relaxButtonPopup: true), "role_alias_button_popup_relaxed")
            expect(!matchesRoleFilter(role: "AXPopUpButton", subrole: "", isTab: false, filter: "button", relaxButtonPopup: false), "role_alias_button_popup_strict")

            // Nested ancestor symlink must be rejected even when leaf directory exists inside target
            let nestedTmp = NSTemporaryDirectory() + "cua-nested-sym-\(getpid())"
            let realNested = nestedTmp + "/real/sub"
            let linkAncestor = nestedTmp + "/link"
            try? FileManager.default.createDirectory(atPath: realNested, withIntermediateDirectories: true)
            _ = symlink(nestedTmp + "/real", linkAncestor)
            expect(validateSafeImageOutputPath(linkAncestor + "/sub/out.png") == nil, "safe_img_reject_nested_ancestor_symlink")
            try? FileManager.default.removeItem(atPath: nestedTmp)

            // Offscreen direction detection including Chromium 1px edge-clamped AX rects
            let vp = CGRect(x: 0, y: 87, width: 1280, height: 733)
            let winSz = CGSize(width: 1280, height: 820)
            expect(offscreenDirection(relRect: CGRect(x: 24, y: 819, width: 176, height: 1), winSize: winSz, viewportRect: vp) == "below", "offscreen_chromium_clamped_below")
            expect(offscreenDirection(relRect: CGRect(x: 24, y: 87, width: 176, height: 1), winSize: winSz, viewportRect: vp) == "above", "offscreen_chromium_clamped_above")
            expect(offscreenDirection(relRect: CGRect(x: 1279, y: 200, width: 1, height: 32), winSize: winSz, viewportRect: vp) == "right", "offscreen_chromium_clamped_right")
            expect(offscreenDirection(relRect: CGRect(x: 0, y: 200, width: 1, height: 32), winSize: winSz, viewportRect: vp) == "left", "offscreen_chromium_clamped_left")
            expect(offscreenDirection(relRect: CGRect(x: 100, y: 200, width: 120, height: 32), winSize: winSz, viewportRect: vp) == "in_view", "offscreen_normal_in_view")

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

            expect(isCustomWebDropdownTrigger(role: "AXGroup", inWebArea: true, hasPopup: true, isExpanded: false, hasExpandedAttr: false, hasLabel: true, hasPressAction: false, size: CGSize(width: 140, height: 32)), "custom_web_dropdown_haspopup_labeled")
            expect(isCustomWebDropdownTrigger(role: "AXGroup", inWebArea: true, hasPopup: true, isExpanded: false, hasExpandedAttr: false, hasLabel: false, hasPressAction: true, size: CGSize(width: 140, height: 32)), "custom_web_dropdown_haspopup_pressable")
            expect(isCustomWebDropdownTrigger(role: "AXGenericElement", inWebArea: true, hasPopup: false, isExpanded: false, hasExpandedAttr: true, hasLabel: true, hasPressAction: true, size: CGSize(width: 140, height: 32)), "custom_web_dropdown_expanded_labeled_pressable")
            expect(isCustomWebDropdownTrigger(role: "AXGenericElement", inWebArea: true, hasPopup: false, isExpanded: true, hasExpandedAttr: true, hasLabel: true, hasPressAction: false, size: CGSize(width: 140, height: 32)), "custom_web_dropdown_actively_expanded_labeled")
            expect(!isCustomWebDropdownTrigger(role: "AXGroup", inWebArea: true, hasPopup: false, isExpanded: false, hasExpandedAttr: true, hasLabel: false, hasPressAction: true, size: CGSize(width: 140, height: 32)), "custom_web_dropdown_reject_unlabeled_chromium_div_with_expanded_false")
            expect(!isCustomWebDropdownTrigger(role: "AXGroup", inWebArea: true, hasPopup: false, isExpanded: false, hasExpandedAttr: true, hasLabel: true, hasPressAction: false, size: CGSize(width: 140, height: 32)), "custom_web_dropdown_reject_non_pressable_collapsed_div")
            expect(!isCustomWebDropdownTrigger(role: "AXGroup", inWebArea: true, hasPopup: false, isExpanded: false, hasExpandedAttr: false, hasLabel: true, hasPressAction: true, size: CGSize(width: 140, height: 32)), "custom_web_dropdown_reject_plain_div")
            expect(!isCustomWebDropdownTrigger(role: "AXGroup", inWebArea: true, hasPopup: false, isExpanded: true, hasExpandedAttr: true, hasLabel: true, hasPressAction: true, size: CGSize(width: 400, height: 300)), "custom_web_dropdown_reject_tall_accordion")
            expect(!isCustomWebDropdownTrigger(role: "AXGroup", inWebArea: false, hasPopup: true, isExpanded: true, hasExpandedAttr: true, hasLabel: true, hasPressAction: true, size: CGSize(width: 140, height: 32)), "custom_web_dropdown_reject_non_web")

            // Scroll displacement verification helper (rejects 0-px silent no-op AXScrollToVisible)
            expect(!didRectMoveForScroll(before: CGRect(x: 100, y: 200, width: 80, height: 24), after: CGRect(x: 100, y: 200, width: 80, height: 24), vertical: true), "scroll_verify_reject_zero_move")
            expect(!didRectMoveForScroll(before: CGRect(x: 100, y: 200, width: 80, height: 24), after: CGRect(x: 100, y: 201, width: 80, height: 24), vertical: true), "scroll_verify_reject_sub2pt_jitter")
            expect(didRectMoveForScroll(before: CGRect(x: 100, y: 200, width: 80, height: 24), after: CGRect(x: 100, y: 140, width: 80, height: 24), vertical: true), "scroll_verify_accept_vertical_move")
            expect(!didRectMoveForScroll(before: CGRect(x: 100, y: 200, width: 80, height: 24), after: CGRect(x: 180, y: 200, width: 80, height: 24), vertical: true), "scroll_verify_reject_wrong_axis")
            expect(didRectMoveForScroll(before: CGRect(x: 100, y: 200, width: 80, height: 24), after: CGRect(x: 180, y: 200, width: 80, height: 24), vertical: false), "scroll_verify_accept_horizontal_move")

            // Compact tab selection, landmark priority, URL extraction, fuzzy suggestions, and strict schema validation
            let manyTabs = (1...10).map { i in
                AXElemEntry(id: "e\(i)", element: dummyEl, role: "AXTab", subrole: "", title: "Tab \(i)", value: "", rect: CGRect(x: 10, y: CGFloat(i * 20), width: 120, height: 18), enabled: true, selected: i == 7, inWebArea: false, isTab: true, actions: [])
            }
            let compactSel = selectEmittedTabs(manyTabs, compact: true)
            expect(compactSel.emitted.count == 1 && compactSel.emitted[0].title == "Tab 7" && compactSel.hiddenCount == 9, "compact_tabs_emits_only_selected")
            let allSel = selectEmittedTabs(manyTabs, compact: false)
            expect(allSel.emitted.count == 10 && allSel.hiddenCount == 0, "all_tabs_emits_all")
            let fewTabs = Array(manyTabs.prefix(5))
            let fewCompact = selectEmittedTabs(fewTabs, compact: true)
            expect(fewCompact.emitted.count == 5 && fewCompact.hiddenCount == 0, "compact_tabs_keeps_small_tab_bars")

            expect(landmarkTierForNode(role: "AXLandmarkMain", subrole: "", inherited: 1) == 0, "landmark_main_tier0")
            expect(landmarkTierForNode(role: "AXGroup", subrole: "AXLandmarkBanner", inherited: 1) == 2, "landmark_banner_tier2")
            expect(landmarkTierForNode(role: "AXGroup", subrole: "AXLandmarkContentInfo", inherited: 1) == 3, "landmark_footer_tier3")
            expect(landmarkTierForNode(role: "AXGroup", subrole: "", inherited: 3) == 3, "landmark_inherits_parent")

            expect(extractURLCandidate("https://example.com/panel/domains/?domain=example.org") == "https://example.com/panel/domains/?domain=example.org", "url_extract_https")
            expect(extractURLCandidate("localhost:3000/dashboard") == "localhost:3000/dashboard", "url_extract_localhost")
            expect(extractURLCandidate("search query with spaces") == nil, "url_reject_search_text")
            expect(offscreenDirection(relRect: CGRect(x: 100, y: 1200, width: 120, height: 24), winSize: CGSize(width: 1200, height: 900)) == "below", "offscreen_dir_below")
            expect(offscreenDirection(relRect: CGRect(x: 100, y: -40, width: 120, height: 24), winSize: CGSize(width: 1200, height: 900)) == "above", "offscreen_dir_above")
            expect(offscreenDirection(relRect: CGRect(x: 100, y: 300, width: 120, height: 24), winSize: CGSize(width: 1200, height: 900)) == "in_view", "offscreen_dir_in_view")

            let samplePool = [
                AXElemEntry(id: "e1", element: dummyEl, role: "AXLink", subrole: "", title: "Learn more", value: "", rect: CGRect(x: 100, y: 200, width: 80, height: 20), enabled: true, selected: false, inWebArea: true, isTab: false, actions: []),
                AXElemEntry(id: "e2", element: dummyEl, role: "AXLink", subrole: "", title: "Change DNS servers", value: "", rect: CGRect(x: 100, y: 300, width: 160, height: 20), enabled: true, selected: false, inWebArea: true, isTab: false, actions: []),
                AXElemEntry(id: "e3", element: dummyEl, role: "AXButton", subrole: "", title: "Save changes", value: "", rect: CGRect(x: 100, y: 400, width: 140, height: 30), enabled: true, selected: false, inWebArea: true, isTab: false, actions: []),
                AXElemEntry(id: "e4", element: dummyEl, role: "AXPopUpButton", subrole: "", title: "Export", value: "", rect: CGRect(x: 400, y: 200, width: 90, height: 30), enabled: true, selected: false, inWebArea: true, isTab: false, actions: []),
                AXElemEntry(id: "e5", element: dummyEl, role: "AXPopUpButton", subrole: "", title: "Country", value: "Brazil", rect: CGRect(x: 400, y: 250, width: 120, height: 30), enabled: true, selected: false, inWebArea: true, isTab: false, actions: []),
                AXElemEntry(id: "e6", element: dummyEl, role: "AXCheckBox", subrole: "", title: "Hide cards", value: "0", rect: CGRect(x: 400, y: 300, width: 120, height: 24), enabled: true, selected: false, inWebArea: true, isTab: false, actions: [])
            ]
            let fuzzyHits = AXCache.rankClosestMatches(entries: samplePool, query: "change dns", limit: 3)
            expect(!fuzzyHits.isEmpty && fuzzyHits[0].contains("Change DNS servers"), "fuzzy_closest_matches_ranks_dns_link")
            let roleRelaxedHits = AXCache.rankClosestMatches(entries: samplePool, query: "Export", role: "button", limit: 3)
            expect(!roleRelaxedHits.isEmpty && roleRelaxedHits[0].contains("combobox \"Export\""), "closest_matches_relaxes_role_when_strict_empty")

            let roleLookupWID = 999_992
            _ = AXCache.shared.assignAndStore(windowID: roleLookupWID, rawEntries: samplePool, allTabs: [], preserveIDs: false)
            expect(AXCache.shared.lookup(windowID: roleLookupWID, query: "Export", role: "button")?.title == "Export", "lookup_button_fallback_matches_popup_button")
            expect(AXCache.shared.lookup(windowID: roleLookupWID, query: "Save changes", role: "button")?.title == "Save changes", "lookup_button_prefers_exact_button")
            AXCache.shared.clear(windowID: roleLookupWID)

            expect(shouldPreferSkyLightForWebClick(entry: samplePool[2], kind: "click", hasPostToPid: true, hasCoords: true), "web_button_uses_single_skylight_click")
            expect(shouldPreferSkyLightForWebClick(entry: samplePool[3], kind: "click", hasPostToPid: true, hasCoords: true), "web_aria_popup_button_uses_single_skylight_click")
            expect(!shouldPreferSkyLightForWebClick(entry: samplePool[4], kind: "click", hasPostToPid: true, hasCoords: true), "web_native_select_keeps_tier1_ax")
            expect(!shouldPreferSkyLightForWebClick(entry: samplePool[5], kind: "click", hasPostToPid: true, hasCoords: true), "web_checkbox_keeps_verified_tier1_ax")
            expect(!shouldPreferSkyLightForWebClick(entry: samplePool[2], kind: "ax_action", hasPostToPid: true, hasCoords: true), "explicit_ax_action_keeps_tier1_ax")

            func hasBareUntypedObject(_ node: Any) -> Bool {
                if let dict = node as? [String: Any] {
                    if (dict["type"] as? String) == "object" {
                        let props = dict["properties"] as? [String: Any]
                        if props == nil || props!.isEmpty {
                            return true
                        }
                    }
                    for (_, v) in dict {
                        if hasBareUntypedObject(v) { return true }
                    }
                } else if let arr = node as? [Any] {
                    for v in arr {
                        if hasBareUntypedObject(v) { return true }
                    }
                }
                return false
            }
            for toolDef in mcpToolsSchema {
                let tName = (toolDef["name"] as? String) ?? "?"
                expect(!hasBareUntypedObject(toolDef["inputSchema"] as Any), "schema_no_bare_object_\(tName)")
            }
            let toolNames = mcpToolsSchema.compactMap { $0["name"] as? String }
            expect(toolNames == ["cua_windows", "cua_observe", "cua_act", "cua_close_stream"], "schema_exact_4_tools")

            // Strict textValueMatches must reject mid-string user keystroke/typo in long strings (no fuzzy edge-only pass)
            let promoWithMiddleTypo = promo.replacingOccurrences(of: "zero subscriptions", with: "zeroX subscriptions")
            expect(!textValueMatches(readback: promoWithMiddleTypo, expected: promo), "strict_reject_middle_typo_insertion")
            let promoWithMiddleDrop = promo.replacingOccurrences(of: "zero subscriptions", with: "zero subsciptions")
            expect(!textValueMatches(readback: promoWithMiddleDrop, expected: promo), "strict_reject_middle_typo_drop")
            let mismatchDesc = describeTextMismatch(readback: promoWithMiddleTypo, expected: promo, isSecret: false)
            expect(mismatchDesc.contains("diff_at=") && mismatchDesc.contains("exp=") && mismatchDesc.contains("act="), "mismatch_detail_pinpoints_diff")
            let secretMismatch = describeTextMismatch(readback: "wrongPass", expected: "rightPass", isSecret: true)
            expect(!secretMismatch.contains("wrongPass") && !secretMismatch.contains("rightPass") && !secretMismatch.contains("diff_at="), "secret_mismatch_redacted")

            // Policy unit tests: user-typing interference vs verified vs truncated
            let interfered = evaluateTypeReadbackOutcome(
                readback: "Hello Xworld", expected: "Hello world", beforeVal: "",
                appended: false, submit: false, isSecret: false, userTypedDuring: true, titleChanged: false, nowFocused: true
            )
            expect(!interfered.ok && interfered.tier == "tier3_type_user_interfered" && (interfered.detail?.contains("diff_at=") == true), "type_policy_user_interfered")
            let verifiedOutcome = evaluateTypeReadbackOutcome(
                readback: "Hello   world", expected: "Hello world", beforeVal: "",
                appended: false, submit: false, isSecret: false, userTypedDuring: false, titleChanged: false, nowFocused: true
            )
            expect(verifiedOutcome.ok && verifiedOutcome.tier == "tier3_skylight_type_verified", "type_policy_verified")
            expect(shouldRequireKeyboardIdleForAction(kind: "type") && shouldRequireKeyboardIdleForAction(kind: "key") && !shouldRequireKeyboardIdleForAction(kind: "click"), "keyboard_idle_policy")

            // Native HTML <select> detection handles empty initial <option value=""> via AXShowMenu or AXMenu child
            expect(isNativeHTMLSelectControl(role: "AXPopUpButton", inWebArea: true, value: "", liveValue: "", hasShowMenuAction: true, hasMenuChild: false), "empty_native_select_via_show_menu")
            expect(isNativeHTMLSelectControl(role: "AXPopUpButton", inWebArea: true, value: "", liveValue: "", hasShowMenuAction: false, hasMenuChild: true), "empty_native_select_via_menu_child")
            expect(!isNativeHTMLSelectControl(role: "AXPopUpButton", inWebArea: true, value: "", liveValue: "", hasShowMenuAction: false, hasMenuChild: false), "aria_popup_button_not_native_select")

            // URL & app launch security validators
            expect(validateOpenURL("https://example.com/path?a=1") != nil, "open_url_https_ok")
            expect(validateOpenURL("http://localhost:3000/") != nil, "open_url_http_localhost_ok")
            expect(validateOpenURL("about:blank") == "about:blank", "open_url_about_blank_ok")
            expect(validateOpenURL("--gpu-launcher=id") == nil, "open_url_reject_leading_dash")
            expect(validateOpenURL("javascript:alert(1)") == nil, "open_url_reject_javascript")
            expect(validateOpenURL("file:///Applications/Calculator.app") == nil, "open_url_reject_file_scheme")
            expect(validateOpenURL("https://example.com\n--evil") == nil, "open_url_reject_newline")
            expect(validateOpenApp("Google Chrome") == "Google Chrome", "open_app_ok")
            expect(validateOpenApp("-n") == nil && validateOpenApp("Chrome\n--evil") == nil, "open_app_reject_flags_and_newlines")

            // Image output path security validator (extension allowlist + symlink rejection)
            let tmpImgDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cua-unit-img-\(getpid())-\(DispatchTime.now().uptimeNanoseconds)")
            try? FileManager.default.createDirectory(at: tmpImgDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmpImgDir) }
            expect(validateSafeImageOutputPath(tmpImgDir.appendingPathComponent("ok.png").path) != nil, "save_path_png_ok")
            expect(validateSafeImageOutputPath(tmpImgDir.appendingPathComponent("ok.jpeg").path) != nil, "save_path_jpeg_ok")
            expect(validateSafeImageOutputPath(tmpImgDir.appendingPathComponent("evil.sh").path) == nil, "save_path_reject_sh")
            expect(validateSafeImageOutputPath(tmpImgDir.appendingPathComponent("noext").path) == nil, "save_path_reject_noext")
            let symTarget = tmpImgDir.appendingPathComponent("real.png")
            let symLink = tmpImgDir.appendingPathComponent("link.png")
            try? Data().write(to: symTarget)
            try? FileManager.default.createSymbolicLink(at: symLink, withDestinationURL: symTarget)
            expect(validateSafeImageOutputPath(symLink.path) == nil, "save_path_reject_symlink")

            // ConcurrencyCoordinator.mutateState must NOT overwrite state.json when state.lock is held
            let tmpLockDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cua-unit-statelock-\(getpid())-\(DispatchTime.now().uptimeNanoseconds)")
            defer { try? FileManager.default.removeItem(at: tmpLockDir) }
            let lockCoord = ConcurrencyCoordinator(directory: tmpLockDir.path)
            _ = lockCoord.claimOrRefreshLease(windowID: 7777, appPID: 1234, agentID: "seed-agent", requireOwnership: true)
            let stateLockPath = tmpLockDir.appendingPathComponent("state.lock").path
            let heldFD = Darwin.open(stateLockPath, O_CREAT | O_RDWR, 0o600)
            if heldFD >= 0 {
                _ = c_flock(heldFD, LOCK_EX | LOCK_NB)
                let blockedClaim = lockCoord.claimOrRefreshLease(windowID: 8888, appPID: 1234, agentID: "blocked-agent", requireOwnership: true, lockTimeoutSec: 0.08)
                expect(!blockedClaim.ok && blockedClaim.conflictOwner == "state_lock_timeout", "state_lock_timeout_refuses_unlocked_write")
                expect(lockCoord.allLeaseOwners()[8888] == nil && lockCoord.allLeaseOwners()[7777] == "seed-agent", "state_json_uncorrupted_on_lock_timeout")
                _ = c_flock(heldFD, LOCK_UN)
                _ = Darwin.close(heldFD)
            }

            // _cli_inspect must be rejected on public MCP surface when allowCLIBridge is false
            let pubInspect = handleToolCall(name: "_cli_inspect", args: ["window_id": 1], allowCLIBridge: false)
            expect((pubInspect["isError"] as? Bool) == true, "cli_inspect_blocked_in_public_mcp")

            // Adaptive target wait budget policy (0ms on first step / optional; 1500ms after mutating step; clamped explicit override)
            expect(resolveTargetWaitBudgetMs(explicitWaitForMs: nil, hadMutatingStep: false, isOptional: false) == 0, "wait_budget_first_step_zero")
            expect(resolveTargetWaitBudgetMs(explicitWaitForMs: nil, hadMutatingStep: true, isOptional: false) == 1500, "wait_budget_after_mutation_default")
            expect(resolveTargetWaitBudgetMs(explicitWaitForMs: nil, hadMutatingStep: true, isOptional: true) == 0, "wait_budget_optional_zero")
            expect(resolveTargetWaitBudgetMs(explicitWaitForMs: 3200, hadMutatingStep: false, isOptional: true) == 3200, "wait_budget_explicit_override")
            expect(resolveTargetWaitBudgetMs(explicitWaitForMs: 99_999, hadMutatingStep: false, isOptional: false) == 10_000, "wait_budget_clamped_max")
            expect(resolveTargetWaitBudgetMs(explicitWaitForMs: -50, hadMutatingStep: true, isOptional: false) == 0, "wait_budget_clamped_min")

            // Overlay action status pill formatting (single step vs batch index vs truncation)
            expect(formatOverlayActionStatus(verb: "Click", target: "Save", stepIndex: 0, totalSteps: 1) == "Click Save", "overlay_status_single")
            expect(formatOverlayActionStatus(verb: "Type", target: "Email", stepIndex: 1, totalSteps: 4) == "Type Email (2/4)", "overlay_status_batch")
            let longOverlay = formatOverlayActionStatus(verb: "Click", target: "Very long button label exceeding limit", stepIndex: 0, totalSteps: 1)
            expect(longOverlay.hasPrefix("Click ") && longOverlay.hasSuffix("…"), "overlay_status_truncates_long_label")

            // CaptureManager inline image hash recording and per-window clear on closeStream
            let hashWID = 999_993
            CaptureManager.shared.recordInlineImageHash(windowID: hashWID, hash: 0x1234_5678_ABCD)
            expect(CaptureManager.shared.lastInlineImageHash(windowID: hashWID) == 0x1234_5678_ABCD, "inline_image_hash_recorded")
            CaptureManager.shared.closeStream(windowID: hashWID)
            expect(CaptureManager.shared.lastInlineImageHash(windowID: hashWID) == nil, "inline_image_hash_cleared_on_close")

            // StreamSlot frameGen increments on updateImage
            if let cs = CGColorSpace(name: CGColorSpace.sRGB),
               let sCtx = CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
               let sampleCG = sCtx.makeImage() {
                let testSlot = StreamSlot(windowID: 999_994)
                let g0 = testSlot.currentFrameGen()
                testSlot.updateImage(sampleCG)
                let g1 = testSlot.currentFrameGen()
                expect(g1 == g0 + 1, "stream_slot_framegen_increments")
                let waited = testSlot.waitForNewFrame(afterGen: g0, timeoutSec: 0.05)
                expect(waited.changed && waited.gen == g1, "stream_slot_wait_immediate_when_gen_advanced")
            }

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

        let cliBridgeEnabled = args.contains("--cli-bridge")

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
                let res = handleToolCall(name: tool, args: toolArgs, allowCLIBridge: cliBridgeEnabled)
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
            runMCPServer(allowCLIBridge: cliBridgeEnabled)
        }
        Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { _ in
            CaptureManager.shared.reapIdleStreams()
        }
        MainActor.assumeIsolated {
            NSApplication.shared.run()
        }
    }
}
