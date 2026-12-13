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

let interactiveRoles: Set<String> = [
    "AXButton", "AXTextField", "AXTextArea", "AXSearchField", "AXLink",
    "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXComboBox", "AXMenuButton", "AXTab",
    "AXMenuItem", "AXSlider", "AXDisclosureTriangle", "AXSegmentedControl",
    "AXStaticText", "AXHeading"
]

let containerRoles: Set<String> = [
    "AXGroup", "AXGenericElement", "AXWebArea", "AXScrollArea", "AXSplitGroup",
    "AXToolbar", "AXList", "AXLayoutArea", "AXTabGroup", "AXWindow", "AXSheet",
    "AXSection", "AXLandmarkMain", "AXLandmarkNavigation", "AXLandmarkBanner",
    "AXLandmarkSearch", "AXTable", "AXRow", "AXCell", "AXMenu", "AXMenuBar"
]

let primaryInteractiveRoles: Set<String> = [
    "AXButton", "AXTextField", "AXTextArea", "AXSearchField", "AXLink",
    "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXComboBox", "AXMenuButton", "AXTab",
    "AXMenuItem", "AXSlider", "AXDisclosureTriangle", "AXSegmentedControl",
    "AXHeading"
]

func isCustomWebDropdownTrigger(
    role: String,
    inWebArea: Bool,
    hasPopup: Bool,
    isExpanded: Bool = false,
    hasExpandedAttr: Bool = false,
    hasLabel: Bool = true,
    hasPressAction: Bool = false,
    size: CGSize
) -> Bool {
    guard inWebArea && (role == "AXGroup" || role == "AXGenericElement") else { return false }
    guard size.width >= 24 && size.width <= 460 && size.height >= 16 && size.height <= 64 else { return false }
    if hasPopup {
        return hasLabel || hasPressAction
    }
    // Chromium exposes AXExpanded=false (non-nil) on almost every plain <div> wrapper in macOS AX.
    // Never promote an unlabeled generic container; require an explicit label plus active expansion or AXPress.
    guard hasLabel else { return false }
    return isExpanded || (hasExpandedAttr && hasPressAction)
}

func isEditableNestedWebArea(node: AXUIElement, snap: AXBatchSnapshot, inWebArea: Bool, webDepth: Int, winBounds: CGRect) -> Bool {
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

func extractElementIfUseful(node: AXUIElement, snap: AXBatchSnapshot, winInfo: WinInfo, inWebArea: Bool, inTabGroup: Bool = false, webDepth: Int = 0, seenKeys: inout Set<String>) -> AXElemEntry? {
    var role = snap.role
    let rawLabel = !snap.title.isEmpty ? snap.title : (!snap.desc.isEmpty ? snap.desc : snap.placeholder)
    let cleanLabel = rawLabel.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    let cleanVal = snap.value.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    let hasLabel = !cleanLabel.isEmpty || !cleanVal.isEmpty

    var prefetchedActions: [String]? = nil
    if role == "AXWebArea" && isEditableNestedWebArea(node: node, snap: snap, inWebArea: inWebArea, webDepth: webDepth, winBounds: winInfo.bounds) {
        role = "AXTextArea"
    } else if inWebArea && (role == "AXGroup" || role == "AXGenericElement"),
              let sz = snap.size,
              sz.width >= 24 && sz.width <= 460 && sz.height >= 16 && sz.height <= 64,
              (snap.hasPopup || (hasLabel && (snap.isExpanded || snap.hasExpandedAttr))) {
        var hasPress = false
        if (snap.hasPopup && !hasLabel) || (!snap.hasPopup && !snap.isExpanded && snap.hasExpandedAttr && hasLabel) {
            let acts = copyAXActions(node)
            prefetchedActions = acts
            hasPress = acts.contains("AXPress") || acts.contains("AXOpen")
        }
        if isCustomWebDropdownTrigger(
            role: role,
            inWebArea: inWebArea,
            hasPopup: snap.hasPopup,
            isExpanded: snap.isExpanded,
            hasExpandedAttr: snap.hasExpandedAttr,
            hasLabel: hasLabel,
            hasPressAction: hasPress,
            size: sz
        ) {
            role = "AXComboBox"
        }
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

    if cleanLabel.isEmpty && cleanVal.isEmpty && (role == "AXStaticText" || role == "AXHeading" || role == "AXLink") {
        return nil
    }

    let actions: [String]
    if role == "AXStaticText" || role == "AXHeading" || interactiveRoles.contains(role) {
        actions = prefetchedActions ?? []
    } else {
        actions = prefetchedActions ?? copyAXActions(node)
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


func isTabEntry(_ entry: AXElemEntry, inTabStrip: Bool = false) -> Bool {
    if entry.isTab || entry.role == "AXTab" || entry.subrole == "AXTabButton" {
        return true
    }
    if entry.role == "AXRadioButton" && (!entry.inWebArea || inTabStrip) {
        return entry.subrole != "AXSwitch"
    }
    return false
}

func flushPendingWebUpdates(appElem: AXUIElement, winInfo: WinInfo, aggressive: Bool = false) {
    var probe: AXUIElement?
    _ = AXUIElementCopyElementAtPosition(appElem, Float(winInfo.bounds.midX), Float(winInfo.bounds.midY), &probe)
    if aggressive {
        _ = copyAXAttr(appElem, kAXFocusedUIElementAttribute)
        let innerX = Float(winInfo.bounds.minX + max(24.0, winInfo.bounds.width * 0.25))
        let innerY = Float(winInfo.bounds.minY + min(220.0, max(120.0, winInfo.bounds.height * 0.35)))
        var probe2: AXUIElement?
        _ = AXUIElementCopyElementAtPosition(appElem, innerX, innerY, &probe2)
    }
}

func collectPortalTailRoots(from webArea: AXUIElement) -> [AXUIElement] {
    var roots: [AXUIElement] = []
    func appendUnique(_ list: [AXUIElement]) {
        for el in list {
            if !roots.contains(where: { CFEqual($0, el) }) {
                roots.append(el)
            }
        }
    }
    guard let topChildren = copyAXAttr(webArea, kAXChildrenAttribute) as? [AXUIElement], !topChildren.isEmpty else {
        return []
    }
    if topChildren.count >= 2 {
        appendUnique(Array(topChildren.dropFirst().suffix(8)))
    }
    // Unwrap up to 2 levels of single-root SPA wrappers (e.g. <div id="root"> or <div id="app">)
    // where React/Angular apps mount popovers/portals as trailing children inside the app root.
    var wrapper = topChildren.first
    for _ in 0..<2 {
        guard let cur = wrapper,
              let sub = copyAXAttr(cur, kAXChildrenAttribute) as? [AXUIElement],
              !sub.isEmpty else {
            break
        }
        if sub.count >= 2 {
            appendUnique(Array(sub.dropFirst().suffix(6)))
            if topChildren.count == 1 && sub.count <= 3 {
                wrapper = sub.first
                continue
            }
            break
        }
        wrapper = sub.first
    }
    return roots
}

func waitForPopulatedWebAreaIfEmpty(webRoot: AXUIElement, appElem: AXUIElement, winInfo: WinInfo, budgetMs: Int = 600) {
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

func shouldPruneCollapsedNode(parentTiny: Bool, isTiny: Bool, offWin: Bool) -> Bool {
    return parentTiny && (isTiny || offWin)
}

func landmarkTierForNode(role: String, subrole: String, inherited: Int) -> Int {
    if role == "AXLandmarkMain" || subrole == "AXLandmarkMain"
        || role == "AXDialog" || role == "AXSheet" || role == "AXPopover"
        || subrole == "AXApplicationDialog" || subrole == "AXApplicationAlertDialog" {
        return 0
    }
    if role == "AXLandmarkContentInfo" || subrole == "AXLandmarkContentInfo" {
        return 3
    }
    if role == "AXLandmarkBanner" || subrole == "AXLandmarkBanner"
        || role == "AXLandmarkNavigation" || subrole == "AXLandmarkNavigation" {
        return 2
    }
    return inherited
}

func selectEmittedTabs(_ allTabs: [AXElemEntry], compact: Bool, compactThreshold: Int = 6, maxEmitted: Int = 24) -> (emitted: [AXElemEntry], hiddenCount: Int) {
    if allTabs.isEmpty {
        return ([], 0)
    }
    if compact && allTabs.count > compactThreshold {
        if let active = allTabs.first(where: { $0.selected }) {
            return ([active], allTabs.count - 1)
        }
        return ([allTabs[0]], allTabs.count - 1)
    }
    if allTabs.count <= maxEmitted {
        return (allTabs, 0)
    }
    if let selIdx = allTabs.firstIndex(where: { $0.selected }) {
        let half = maxEmitted / 2
        let start = max(0, min(selIdx - half, allTabs.count - maxEmitted))
        let slice = Array(allTabs[start..<(start + maxEmitted)])
        return (slice, allTabs.count - slice.count)
    }
    let slice = Array(allTabs.prefix(maxEmitted))
    return (slice, allTabs.count - slice.count)
}

func extractURLCandidate(_ raw: String) -> String? {
    let cleaned = raw
        .replacingOccurrences(of: "\n", with: " ")
        .replacingOccurrences(of: "\"", with: "")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleaned.isEmpty, !cleaned.contains(" ") else { return nil }
    let low = cleaned.lowercased()
    let hasScheme = low.hasPrefix("http://") || low.hasPrefix("https://") || low.hasPrefix("file://")
        || low.hasPrefix("chrome://") || low.hasPrefix("vivaldi://") || low.hasPrefix("about:")
    let looksLikeHost = low.hasPrefix("localhost") || (cleaned.contains(".") && !cleaned.hasPrefix(".") && !cleaned.hasSuffix("."))
    guard hasScheme || looksLikeHost else { return nil }
    return String(cleaned.prefix(120))
}

func extractActiveURL(entries: [AXElemEntry], webArea: AXUIElement?) -> String? {
    if let wa = webArea, let rawURL = copyAXAttr(wa, "AXURL") {
        if let u = rawURL as? URL, let cand = extractURLCandidate(u.absoluteString) {
            return cand
        }
        if let s = rawURL as? String, let cand = extractURLCandidate(s) {
            return cand
        }
        let desc = String(describing: rawURL)
        if let cand = extractURLCandidate(desc) {
            return cand
        }
    }
    for e in entries {
        if (e.role == "AXTextField" || e.role == "AXSearchField" || e.role == "AXComboBox"),
           e.rect.minY < 110,
           let cand = extractURLCandidate(e.value) {
            return cand
        }
    }
    return nil
}

func offscreenDirection(relRect: CGRect, winSize: CGSize, viewportRect: CGRect? = nil) -> String {
    let vp = viewportRect ?? CGRect(origin: .zero, size: winSize)
    // Chromium on macOS clamps offscreen AX elements to the viewport edge with width or height collapsed to 1px.
    if relRect.height <= 2.0 {
        if relRect.minY >= vp.maxY - 6 { return "below" }
        if relRect.maxY <= vp.minY + 6 { return "above" }
    }
    if relRect.width <= 2.0 {
        if relRect.minX >= vp.maxX - 6 { return "right" }
        if relRect.maxX <= vp.minX + 6 { return "left" }
    }
    if relRect.minY >= vp.maxY - 4 { return "below" }
    if relRect.maxY <= vp.minY + 4 { return "above" }
    if relRect.minX >= vp.maxX - 4 { return "right" }
    if relRect.maxX <= vp.minX + 4 { return "left" }
    if relRect.maxX > vp.minX && relRect.maxY > vp.minY && relRect.minX < vp.maxX && relRect.minY < vp.maxY {
        return "in_view"
    }
    return "left"
}

func searchOffscreenAX(winInfo: WinInfo, query: String, role: String? = nil, maxMatches: Int = 10) -> [(entry: AXElemEntry, direction: String)] {
    guard AXIsProcessTrusted() else { return [] }
    let qNorm = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !qNorm.isEmpty else { return [] }
    let roleFilter = role?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let appElem = AXUIElementCreateApplication(winInfo.pid)
    AXUIElementSetMessagingTimeout(appElem, 0.8)
    let webArea = AXCache.shared.getLastWebArea(windowID: winInfo.windowID)
    let root: AXUIElement = webArea
        ?? pickTargetAXWindow(appElem: appElem, winInfo: winInfo)
        ?? appElem
    let viewportRel: CGRect? = {
        guard let wa = webArea, let waRect = copyAXRect(wa) else { return nil }
        return CGRect(
            x: waRect.origin.x - winInfo.bounds.origin.x,
            y: waRect.origin.y - winInfo.bounds.origin.y,
            width: waRect.width,
            height: waRect.height
        )
    }()

    var queue: [AXUIElement] = [root]
    var idx = 0
    var visited = 0
    var seenKeys: Set<String> = []
    var matches: [(entry: AXElemEntry, direction: String)] = []

    while idx < queue.count && visited < 2200 && matches.count < maxMatches {
        let node = queue[idx]
        idx += 1
        let snap = copyAXBatchSnapshot(node)
        if snap.subrole == "AXEmptyGroup" && snap.children.isEmpty {
            continue
        }
        visited += 1

        if !containerRoles.contains(snap.role), let r = snap.rect, max(r.width, r.height) >= 4, min(r.width, r.height) >= 1 {
            let rawLabel = !snap.title.isEmpty ? snap.title : (!snap.desc.isEmpty ? snap.desc : snap.placeholder)
            let cleanLabel = rawLabel.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanVal = snap.value.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            if cleanLabel.lowercased().contains(qNorm) || cleanVal.lowercased().contains(qNorm) {
                let roleOk = matchesRoleFilter(
                    role: snap.role,
                    subrole: snap.subrole,
                    isTab: false,
                    filter: roleFilter,
                    relaxButtonPopup: true
                )
                if roleOk {
                    let rel = CGRect(
                        x: r.origin.x - winInfo.bounds.origin.x,
                        y: r.origin.y - winInfo.bounds.origin.y,
                        width: r.width,
                        height: r.height
                    )
                    let dir = offscreenDirection(relRect: rel, winSize: winInfo.bounds.size, viewportRect: viewportRel)
                    let dedup = "\(snap.role)|\(cleanLabel)|\(cleanVal)|\(Int(rel.minX / 8))|\(Int(rel.minY / 8))"
                    if seenKeys.insert(dedup).inserted {
                        let entry = AXElemEntry(
                            id: "",
                            element: node,
                            role: snap.role,
                            subrole: snap.subrole,
                            title: String(cleanLabel.prefix(64)),
                            value: String(cleanVal.prefix(64)),
                            rect: rel,
                            enabled: snap.enabled,
                            selected: snap.selected,
                            inWebArea: true,
                            isTab: false,
                            actions: []
                        )
                        matches.append((entry, dir))
                    }
                }
            }
        }
        if !snap.children.isEmpty {
            for ch in snap.children.prefix(180) where queue.count < 4000 {
                queue.append(ch)
            }
        }
    }
    return matches
}

func walkAndCacheAX(winInfo: WinInfo, maxNodes: Int = 3200, maxElements: Int = 180, preserveIDs: Bool = false, compactTabs: Bool = true) -> [AXElemEntry] {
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
        // Also inspect sibling popup/popover/dialog/sheet AXWindows belonging to the same app that
        // overlap or sit near winInfo.bounds (e.g. native dropdown menus or floating popovers).
        let siblingWindows = collectAXWindows(appElem: appElem)
        let expandedWin = winInfo.bounds.insetBy(dx: -40, dy: -40)
        for sib in siblingWindows.prefix(12) {
            if let tw = targetWin, CFEqual(sib, tw) { continue }
            let sibRole = copyAXString(sib, kAXRoleAttribute)
            let sibSub = copyAXString(sib, kAXSubroleAttribute)
            let isOverlayWin = (sibRole == "AXPopover" || sibRole == "AXSheet" || sibRole == "AXMenu"
                || sibSub == "AXDialog" || sibSub == "AXSystemDialog" || sibSub == "AXUnknown"
                || sibSub == "AXFloatingWindow")
            guard isOverlayWin, let sibRect = copyAXRect(sib), sibRect.intersects(expandedWin) else { continue }
            var popQ: [AXUIElement] = [sib]
            var popIdx = 0
            while popIdx < popQ.count && popIdx < 160 && chromeMenuEntries.count < 40 {
                let pNode = popQ[popIdx]
                popIdx += 1
                let pSnap = copyAXBatchSnapshot(pNode)
                if let entry = extractElementIfUseful(node: pNode, snap: pSnap, winInfo: winInfo, inWebArea: false, inTabGroup: false, seenKeys: &seenKeys) {
                    if entry.role != "AXStaticText" {
                        chromeMenuEntries.append(entry)
                    }
                }
                let pCh = resolveNodeChildren(node: pNode, snap: pSnap, inWebArea: false)
                for ch in pCh.prefix(80) where popQ.count < 240 {
                    popQ.append(ch)
                }
            }
        }
    }

    flushPendingWebUpdates(appElem: appElem, winInfo: winInfo, aggressive: freshlyEnabled && isKnownBrowser)
    runPass1()

    let browserNeedsWebArea = isKnownBrowser && webAreas.isEmpty
    if freshlyEnabled && (browserNeedsWebArea || (webAreas.isEmpty && tabEntries.isEmpty && chromeControlEntries.count <= 8)) {
        let start = Date()
        let deadline = start.addingTimeInterval(browserNeedsWebArea ? 1.60 : 0.65)
        var reappliedManual = false
        var reappliedEnhanced = false
        while Date() < deadline {
            usleep(60_000)
            let elapsed = Date().timeIntervalSince(start)
            if !reappliedManual && elapsed >= 0.20 {
                reappliedManual = true
                _ = AXUIElementSetAttributeValue(appElem, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            }
            if !reappliedEnhanced && elapsed >= 1.05 {
                reappliedEnhanced = true
                _ = AXUIElementSetAttributeValue(appElem, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            }
            flushPendingWebUpdates(appElem: appElem, winInfo: winInfo, aggressive: true)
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
    var pageWebEntries: [(entry: AXElemEntry, tier: Int)] = []
    var pageSidebarEntries: [AXElemEntry] = []
    var pageTexts: [(entry: AXElemEntry, tier: Int)] = []
    var outerWebEntries: [(entry: AXElemEntry, tier: Int)] = []
    var outerSidebarEntries: [AXElemEntry] = []
    var outerTexts: [(entry: AXElemEntry, tier: Int)] = []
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
        var deepestTailWebArea: AXUIElement? = webAreas.first?.0
        var deepestTailDepth: Int = 1
        var pass2Truncated = false

        for (webRoot, webRect) in webAreas {
            var webQueue: [(node: AXUIElement, underTabGroup: Bool, webDepth: Int, parentTiny: Bool, parentWasList: Bool, clickableRow: (element: AXUIElement, rect: CGRect, key: String)?, landmarkTier: Int)] = [(webRoot, false, 1, false, false, nil, 1)]
            var wIdx = 0
            let emittedTabBudget = compactTabs ? min(tabEntries.count, tabEntries.count > 6 ? 1 : 6) : min(tabEntries.count, 24)
            while wIdx < webQueue.count && visited < maxNodes && (visited + webPruned) < maxNodes * 4 && (emittedTabBudget + pageWebEntries.count) < maxElements {
                if !hasNestedWebArea && (emittedTabBudget + chromeEntries.count + outerWebEntries.count) >= maxElements {
                    pass2Truncated = true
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
                let nodeTier = landmarkTierForNode(role: snap.role, subrole: snap.subrole, inherited: isNestedWeb ? 1 : cur.landmarkTier)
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
                            if pageTexts.count < 70 { pageTexts.append((entry, nodeTier)) }
                        } else {
                            pageWebEntries.append((entry, nodeTier))
                        }
                    } else {
                        if isLeftSidebar {
                            if outerSidebarEntries.count < 40 { outerSidebarEntries.append(entry) }
                        } else if entry.role == "AXStaticText" {
                            if outerTexts.count < 70 { outerTexts.append((entry, nodeTier)) }
                        } else {
                            outerWebEntries.append((entry, nodeTier))
                        }
                    }
                }

                let children = resolveNodeChildren(node: cur.node, snap: snap, inWebArea: true)
                if snap.role == "AXWebArea", !children.isEmpty, (isNestedWeb || !hasNestedWebArea) {
                    deepestTailWebArea = cur.node
                    deepestTailDepth = nextDepth
                }
                if !children.isEmpty {
                    for ch in children.prefix(250) where webQueue.count < maxNodes * 2 {
                        webQueue.append((ch, inTabStrip, nextDepth, isTiny, isListContainer, nextClickableRow, nodeTier))
                    }
                }
            }
            if wIdx < webQueue.count {
                pass2Truncated = true
            }
        }

        // Tail-Portal Rescue: when a dense SPA truncates at maxElements/maxNodes, scan trailing children
        // of the deepest AXWebArea (and unwrapped single-root SPA wrappers like #root/#app) where
        // React/Angular/MUI/Radix overlay portals, dropdowns, listboxes, and modals mount, promoting
        // clickable listbox rows and hoisting newly discovered overlay controls to tier 0.
        if pass2Truncated, let tailWeb = deepestTailWebArea {
            let tailRoots = collectPortalTailRoots(from: tailWeb)
            var portalQueue: [(node: AXUIElement, parentTiny: Bool, parentWasList: Bool, clickableRow: (element: AXUIElement, rect: CGRect, key: String)?)] = tailRoots.map { ($0, false, false, nil) }
            var pIdx = 0
            var pVisited = 0
            var portalInteractive: [(entry: AXElemEntry, tier: Int)] = []
            while pIdx < portalQueue.count && pVisited < 520 && portalInteractive.count < 48 {
                let pCur = portalQueue[pIdx]
                pIdx += 1
                let pSnap = copyAXBatchSnapshot(pCur.node)
                if pSnap.subrole == "AXLandmarkContentInfo" {
                    continue
                }
                let pTiny = pSnap.role != "AXWebArea"
                    && ((pSnap.rect != nil && (pSnap.rect!.width <= 2.0 || pSnap.rect!.height <= 2.0)) || pSnap.subrole == "AXEmptyGroup")
                let pOffWin = (pSnap.rect != nil && !pSnap.rect!.intersects(winInfo.bounds))
                if shouldPruneCollapsedNode(parentTiny: pCur.parentTiny, isTiny: pTiny, offWin: pOffWin) {
                    continue
                }
                pVisited += 1
                let pIsList = (pSnap.role == "AXList" || pSnap.role == "AXMenu" || pSnap.role == "AXPopover" || pSnap.subrole == "AXContentList")
                var pClickableRow = pIsList ? nil : pCur.clickableRow
                if pClickableRow == nil, pCur.parentWasList,
                   (pSnap.role == "AXGroup" || pSnap.role == "AXGenericElement"),
                   let r = pSnap.rect, pSnap.children.count >= 1, pSnap.children.count <= 8 {
                    let rel = CGRect(
                        x: r.origin.x - winInfo.bounds.origin.x,
                        y: r.origin.y - winInfo.bounds.origin.y,
                        width: r.width,
                        height: r.height
                    )
                    let visibleCompact = rel.maxX > 0 && rel.maxY > 0
                        && rel.minX < winInfo.bounds.width && rel.minY < winInfo.bounds.height
                        && rel.width >= 20 && rel.width <= 600 && rel.height >= 16 && rel.height <= 88
                    if visibleCompact, copyAXActions(pCur.node).contains("AXPress") {
                        let rKey = "\(Int(rel.minX / 4))|\(Int(rel.minY / 4))|\(Int(rel.height / 4))"
                        pClickableRow = (pCur.node, rel, rKey)
                    }
                }
                if var pEntry = extractElementIfUseful(node: pCur.node, snap: pSnap, winInfo: winInfo, inWebArea: true, inTabGroup: false, webDepth: deepestTailDepth, seenKeys: &seenKeys) {
                    if let row = pCur.clickableRow {
                        if pEntry.role != "AXStaticText" {
                            nativeInteractiveRowKeys.insert(row.key)
                        } else if !nativeInteractiveRowKeys.contains(row.key) && !promotedRowKeys.contains(row.key) {
                            let lbl = (!pEntry.title.isEmpty ? pEntry.title : pEntry.value).trimmingCharacters(in: .whitespacesAndNewlines)
                            if !lbl.isEmpty {
                                promotedRowKeys.insert(row.key)
                                pEntry = AXElemEntry(
                                    id: "",
                                    element: row.element,
                                    role: "AXMenuItem",
                                    subrole: "",
                                    title: String(lbl.prefix(64)),
                                    value: "",
                                    rect: row.rect,
                                    enabled: pEntry.enabled,
                                    selected: false,
                                    inWebArea: true,
                                    isTab: false,
                                    actions: ["AXPress"]
                                )
                            }
                        }
                    }
                    if pEntry.role != "AXStaticText" {
                        portalInteractive.append((pEntry, 0))
                    } else if pCur.parentWasList {
                        // ARIA role="option" leaves inside role="listbox" portals may surface as AXStaticText with AXPress
                        let acts = copyAXActions(pCur.node)
                        if acts.contains("AXPress") {
                            let lbl = (!pEntry.title.isEmpty ? pEntry.title : pEntry.value).trimmingCharacters(in: .whitespacesAndNewlines)
                            if !lbl.isEmpty {
                                let promoted = AXElemEntry(
                                    id: "",
                                    element: pCur.node,
                                    role: "AXMenuItem",
                                    subrole: "",
                                    title: String(lbl.prefix(64)),
                                    value: "",
                                    rect: pEntry.rect,
                                    enabled: pEntry.enabled,
                                    selected: pEntry.selected,
                                    inWebArea: true,
                                    isTab: false,
                                    actions: acts
                                )
                                portalInteractive.append((promoted, 0))
                            }
                        }
                    }
                }
                let pChildren = resolveNodeChildren(node: pCur.node, snap: pSnap, inWebArea: true)
                if !pChildren.isEmpty {
                    for ch in pChildren.prefix(120) where portalQueue.count < 960 {
                        portalQueue.append((ch, pTiny, pIsList, pClickableRow))
                    }
                }
            }
            if !portalInteractive.isEmpty {
                if hasNestedWebArea {
                    pageWebEntries.insert(contentsOf: portalInteractive, at: 0)
                } else {
                    outerWebEntries.insert(contentsOf: portalInteractive, at: 0)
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

    func sortByLandmark(_ tagged: [(entry: AXElemEntry, tier: Int)]) -> [AXElemEntry] {
        return tagged.enumerated()
            .sorted { a, b in
                if a.element.tier != b.element.tier { return a.element.tier < b.element.tier }
                return a.offset < b.offset
            }
            .map { $0.element.entry }
    }

    let orderedPageWeb = sortByLandmark(pageWebEntries)
    let orderedPageTexts = sortByLandmark(pageTexts)
    let orderedOuterWeb = sortByLandmark(outerWebEntries)
    let orderedOuterTexts = sortByLandmark(outerTexts)

    let (emittedTabs, _) = selectEmittedTabs(tabEntries, compact: compactTabs)

    var combined: [AXElemEntry] = []
    combined.append(contentsOf: emittedTabs)

    if hasNestedWebArea && (!orderedPageWeb.isEmpty || !orderedPageTexts.isEmpty || !pageSidebarEntries.isEmpty) {
        if !chromeMenuEntries.isEmpty && combined.count < maxElements {
            combined.append(contentsOf: chromeMenuEntries.prefix(min(30, maxElements - combined.count)))
        }
        let filteredPageTexts = dedupTexts(orderedPageTexts, against: emittedTabs + orderedPageWeb + pageSidebarEntries)
        combined.append(contentsOf: orderedPageWeb)
        if combined.count < maxElements {
            combined.append(contentsOf: filteredPageTexts.prefix(maxElements - combined.count))
        }
        if combined.count < maxElements {
            combined.append(contentsOf: pageSidebarEntries.prefix(maxElements - combined.count))
        }
        // Keep essential top navigation/address bar at the tail while dropping left-rail & bottom status-bar chrome noise
        var topBarCount = 0
        var essentialOuterChrome: [AXElemEntry] = []
        for e in orderedOuterWeb {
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
        let filteredTexts = dedupTexts(orderedOuterTexts, against: emittedTabs + chromeEntries + orderedOuterWeb + outerSidebarEntries)
        combined.append(contentsOf: chromeEntries)
        combined.append(contentsOf: orderedOuterWeb)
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
        emittedTabCount: emittedTabs.count,
        preserveIDs: preserveIDs
    )
    if let dw = deepestWebArea {
        AXCache.shared.setLastWebArea(windowID: winInfo.windowID, element: dw)
    }
    AXCache.shared.setLastURL(windowID: winInfo.windowID, url: extractActiveURL(entries: orderedOuterWeb + chromeEntries + numbered, webArea: deepestWebArea))
    AXCache.shared.setNestedPageOutcome(
        windowID: winInfo.windowID,
        hasNestedWeb: hasNestedWebArea,
        pageContentCount: orderedPageWeb.count + orderedPageTexts.count + pageSidebarEntries.count
    )
    let hasAnyWebContent = !webAreas.isEmpty && (!orderedOuterWeb.isEmpty || !orderedPageWeb.isEmpty || !orderedOuterTexts.isEmpty || !orderedPageTexts.isEmpty)
    if (!isKnownBrowser && numbered.count > 4) || hasAnyWebContent {
        AXEnablementCache.shared.markReady(pid: winInfo.pid)
    }
    return numbered
}

