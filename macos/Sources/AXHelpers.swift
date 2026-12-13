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

struct AXElemEntry {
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


func simplifyRole(_ axRole: String, subrole: String = "") -> String {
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

func asAXUIElement(_ ref: CFTypeRef?) -> AXUIElement? {
    guard let r = ref, CFGetTypeID(r) == AXUIElementGetTypeID() else { return nil }
    return unsafeBitCast(r, to: AXUIElement.self)
}

func asAXValue(_ ref: CFTypeRef?) -> AXValue? {
    guard let r = ref, CFGetTypeID(r) == AXValueGetTypeID() else { return nil }
    return unsafeBitCast(r, to: AXValue.self)
}

func asCGImage(_ ref: CFTypeRef?) -> CGImage? {
    guard let r = ref, CFGetTypeID(r) == CGImage.typeID else { return nil }
    return unsafeBitCast(r, to: CGImage.self)
}

func unwrapAXValueIfValid(_ raw: AnyObject?) -> CFTypeRef? {
    guard let obj = raw else { return nil }
    let cfObj = obj as CFTypeRef
    if let axVal = asAXValue(cfObj) {
        if AXValueGetType(axVal) == .axError {
            return nil
        }
    }
    return cfObj
}

func copyAXAttr(_ elem: AXUIElement, _ attr: String) -> CFTypeRef? {
    var ref: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(elem, attr as CFString, &ref)
    return err == .success ? ref : nil
}

func copyAXString(_ elem: AXUIElement, _ attr: String) -> String {
    guard let ref = copyAXAttr(elem, attr) else { return "" }
    if let s = ref as? String { return s }
    if let n = ref as? NSNumber { return n.stringValue }
    return ""
}

func copyAXBool(_ elem: AXUIElement, _ attr: String) -> Bool? {
    guard let ref = copyAXAttr(elem, attr) else { return nil }
    if let n = ref as? NSNumber { return n.boolValue }
    return nil
}

func copyAXRect(_ elem: AXUIElement) -> CGRect? {
    guard let posVal = asAXValue(copyAXAttr(elem, kAXPositionAttribute)),
          let sizeVal = asAXValue(copyAXAttr(elem, kAXSizeAttribute)) else {
        return nil
    }
    var pt = CGPoint.zero
    var sz = CGSize.zero
    guard AXValueGetValue(posVal, .cgPoint, &pt),
          AXValueGetValue(sizeVal, .cgSize, &sz),
          sz.width > 0, sz.height > 0 else {
        return nil
    }
    return CGRect(origin: pt, size: sz)
}

func copyAXActions(_ elem: AXUIElement) -> [String] {
    var names: CFArray?
    guard AXUIElementCopyActionNames(elem, &names) == .success,
          let arr = names as? [String] else {
        return []
    }
    return arr
}

struct AXBatchSnapshot {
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
    var isExpanded: Bool = false
    var hasExpandedAttr: Bool = false
    var children: [AXUIElement] = []

    var rect: CGRect? {
        guard let p = pos, let s = size, s.width > 0, s.height > 0 else { return nil }
        return CGRect(origin: p, size: s)
    }
}

let kBatchAttrNames: CFArray = [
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

func axRefToString(_ ref: CFTypeRef?) -> String {
    guard let r = ref else { return "" }
    if let s = r as? String { return s }
    if let n = r as? NSNumber { return n.stringValue }
    return ""
}

func axRefToBool(_ ref: CFTypeRef?) -> Bool? {
    guard let r = ref else { return nil }
    if let n = r as? NSNumber { return n.boolValue }
    return nil
}

func copyAXBatchSnapshot(_ elem: AXUIElement) -> AXBatchSnapshot {
    var valuesRef: CFArray?
    if AXUIElementCopyMultipleAttributeValues(elem, kBatchAttrNames, AXCopyMultipleAttributeOptions(rawValue: 0), &valuesRef) == .success,
       let arr = valuesRef as? [AnyObject], arr.count >= 13 {
        var snap = AXBatchSnapshot()
        snap.role = axRefToString(unwrapAXValueIfValid(arr[0]))
        snap.subrole = axRefToString(unwrapAXValueIfValid(arr[1]))
        snap.title = axRefToString(unwrapAXValueIfValid(arr[2]))
        snap.desc = axRefToString(unwrapAXValueIfValid(arr[3]))
        snap.value = axRefToString(unwrapAXValueIfValid(arr[4]))
        if let posVal = asAXValue(unwrapAXValueIfValid(arr[5])) {
            var pt = CGPoint.zero
            if AXValueGetValue(posVal, .cgPoint, &pt) {
                snap.pos = pt
            }
        }
        if let szVal = asAXValue(unwrapAXValueIfValid(arr[6])) {
            var sz = CGSize.zero
            if AXValueGetValue(szVal, .cgSize, &sz) {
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
        let expVal = axRefToBool(unwrapAXValueIfValid(arr[12]))
        snap.isExpanded = (expVal == true)
        snap.hasExpandedAttr = (expVal != nil)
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
    let expVal = copyAXBool(elem, "AXExpanded")
    snap.isExpanded = (expVal == true)
    snap.hasExpandedAttr = (expVal != nil)
    return snap
}

func collectAXWindows(appElem: AXUIElement) -> [AXUIElement] {
    var wins: [AXUIElement] = (copyAXAttr(appElem, kAXWindowsAttribute) as? [AXUIElement]) ?? []
    for attr in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
        if let w = asAXUIElement(copyAXAttr(appElem, attr)) {
            if !wins.contains(where: { CFEqual($0, w) }) {
                wins.insert(w, at: 0)
            }
        }
    }
    return wins
}

func pickTargetAXWindow(appElem: AXUIElement, winInfo: WinInfo) -> AXUIElement? {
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

func freshAXWindowTitle(winInfo: WinInfo) -> String? {
    guard AXIsProcessTrusted() else { return nil }
    let appElem = AXUIElementCreateApplication(winInfo.pid)
    AXUIElementSetMessagingTimeout(appElem, 0.3)
    guard let axWin = pickTargetAXWindow(appElem: appElem, winInfo: winInfo) else { return nil }
    let title = copyAXString(axWin, kAXTitleAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
    return title.isEmpty ? nil : title
}

func keyWindowID(forPID pid: Int32) -> UInt32? {
    if AXIsProcessTrusted() {
        let appElem = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElem, 0.35)
        for attr in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            if let fw = asAXUIElement(copyAXAttr(appElem, attr)) {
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


func resolvedAXActions(for entry: AXElemEntry) -> [String] {
    AXUIElementSetMessagingTimeout(entry.element, 0.7)
    return !entry.actions.isEmpty ? entry.actions : copyAXActions(entry.element)
}


func normalizeWindowTitleFull(_ raw: String) -> String {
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

func normalizeWindowTitleForTabMatch(_ raw: String) -> String {
    return String(normalizeWindowTitleFull(raw).prefix(64))
}

func splitEllipsisTitle(_ normalized: String) -> (prefix: String, suffix: String)? {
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
func titlesMatchForTabGuard(_ aRaw: String, _ bRaw: String) -> Bool {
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


func isElementInWebContent(_ element: AXUIElement) -> Bool {
    var cur: AXUIElement? = element
    for _ in 0..<24 {
        guard let el = cur else { break }
        let r = copyAXString(el, kAXRoleAttribute)
        if r == "AXWebArea" { return true }
        if r == "AXWindow" || r == "AXApplication" { return false }
        cur = asAXUIElement(copyAXAttr(el, kAXParentAttribute))
    }
    return false
}

func isNativeHTMLSelectControl(
    role: String,
    inWebArea: Bool,
    value: String,
    liveValue: String = "",
    hasShowMenuAction: Bool = false,
    hasMenuChild: Bool = false
) -> Bool {
    guard inWebArea && role == "AXPopUpButton" else { return false }
    if !liveValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        || !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return true
    }
    return hasShowMenuAction || hasMenuChild
}

func isNativeHTMLSelectControl(_ entry: AXElemEntry) -> Bool {
    guard entry.inWebArea && entry.role == "AXPopUpButton" else { return false }
    let liveVal = copyAXString(entry.element, kAXValueAttribute)
    if isNativeHTMLSelectControl(role: entry.role, inWebArea: entry.inWebArea, value: entry.value, liveValue: liveVal) {
        return true
    }
    let acts = resolvedAXActions(for: entry)
    let hasShowMenu = acts.contains("AXShowMenu")
    if hasShowMenu {
        return true
    }
    if let children = copyAXAttr(entry.element, kAXChildrenAttribute) as? [AXUIElement] {
        for child in children.prefix(4) {
            let cr = copyAXString(child, kAXRoleAttribute)
            if cr == "AXMenu" || cr == "AXMenuItem" {
                return true
            }
        }
    }
    return false
}

func shouldPreferSkyLightForWebClick(entry: AXElemEntry, kind: String, hasPostToPid: Bool, hasCoords: Bool) -> Bool {
    guard kind == "click", entry.inWebArea, hasPostToPid, hasCoords else { return false }
    if entry.isTab || isToggleOrTabRole(entry.role) { return false }
    if isNativeHTMLSelectControl(entry) { return false }
    return true
}

func isToggleOrTabRole(_ role: String) -> Bool {
    return role == "AXRadioButton" || role == "AXCheckBox" || role == "AXTab"
}

func toggleOrTabVerifyTimeoutMs(isTab: Bool, isTier1AX: Bool) -> Int {
    if isTab {
        return isTier1AX ? 220 : 340
    }
    return isTier1AX ? 140 : 180
}


func isTextInputRole(_ role: String) -> Bool {
    switch role {
    case "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXSecureTextField",
         "input", "textarea", "combobox":
        return true
    default:
        return false
    }
}

func normalizeFieldText(_ raw: String) -> String {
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

func canonicalRoleFilter(_ raw: String?) -> String? {
    guard let f = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !f.isEmpty else {
        return nil
    }
    switch f {
    case "dropdown", "select", "axpopupbutton", "axcombobox":
        return "combobox"
    case "textbox", "edit", "textarea", "searchfield", "axtextfield", "axtextarea", "axsearchfield":
        return "input"
    case "hyperlink", "axlink":
        return "link"
    case "tabitem", "axtab":
        return "tab"
    case "axbutton", "menubutton", "axmenubutton":
        return "button"
    case "axcheckbox":
        return "checkbox"
    case "axradiobutton":
        return "radio"
    case "axmenuitem":
        return "menuitem"
    default:
        return f
    }
}

func matchesRoleFilter(role: String, subrole: String, isTab: Bool, filter: String?, relaxButtonPopup: Bool = false) -> Bool {
    guard let rawF = filter?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !rawF.isEmpty else {
        return true
    }
    let normRole = isTab ? "tab" : simplifyRole(role, subrole: subrole)
    let canonF = canonicalRoleFilter(rawF) ?? rawF
    if canonF == "tab" {
        return isTab || normRole == "tab"
    }
    if normRole == rawF || normRole == canonF || role.lowercased() == rawF {
        return true
    }
    if relaxButtonPopup && canonF == "button" && (role == "AXPopUpButton" || role == "AXMenuButton") {
        return true
    }
    return false
}

func collapseLineSpaces(_ raw: String) -> String {
    let normalizedNBSP = raw
        .replacingOccurrences(of: "\u{00A0}", with: " ")
        .replacingOccurrences(of: "\u{2007}", with: " ")
        .replacingOccurrences(of: "\u{202F}", with: " ")
    let lines = normalizedNBSP.components(separatedBy: "\n").map { line in
        line.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
    return lines.joined(separator: "\n")
}

func textValueMatches(readback: String, expected: String, appended: Bool = false) -> Bool {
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
    return flatRb == flatExp
}

func describeTextMismatch(readback: String, expected: String, isSecret: Bool = false) -> String {
    let base = "expected_len=\(expected.count) actual_len=\(readback.count)"
    if isSecret {
        return base
    }
    let flatExp = Array(collapseLineSpaces(normalizeFieldText(expected)))
    let flatRb = Array(collapseLineSpaces(normalizeFieldText(readback)))
    let minCount = min(flatExp.count, flatRb.count)
    var diffAt = minCount
    for i in 0..<minCount {
        if flatExp[i] != flatRb[i] {
            diffAt = i
            break
        }
    }
    func snippet(_ chars: [Character], around idx: Int) -> String {
        let lo = max(0, idx - 12)
        let hi = min(chars.count, idx + 16)
        guard lo < hi else { return "" }
        return String(chars[lo..<hi])
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\"", with: "'")
    }
    let expSnip = snippet(flatExp, around: diffAt)
    let actSnip = snippet(flatRb, around: diffAt)
    return "\(base) diff_at=\(diffAt) exp=\"\(expSnip)\" act=\"\(actSnip)\""
}

func selectAllWithinAXElement(_ element: AXUIElement, utf16Length: Int) -> Bool {
    guard utf16Length > 0 else { return false }
    var settable: DarwinBoolean = false
    let canSet = AXUIElementIsAttributeSettable(element, kAXSelectedTextRangeAttribute as CFString, &settable) == .success && settable.boolValue
    guard canSet else { return false }
    var range = CFRange(location: 0, length: utf16Length)
    guard let axRange = AXValueCreate(.cfRange, &range) else { return false }
    return AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, axRange) == .success
}


func axSnapshotSignature(_ entries: [AXElemEntry]) -> String {
    let items = entries.filter { !$0.isTab }.prefix(80).map { e in
        "\(e.role):\(e.title):\(e.value):\(e.selected):\(e.enabled)"
    }.joined(separator: "|")
    return "\(entries.count)#\(items)"
}

func findBestSelectOption(entries: [AXElemEntry], optionQuery: String, trigger: AXElemEntry?) -> AXElemEntry? {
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

