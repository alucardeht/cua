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

final class AXEnablementCache: @unchecked Sendable {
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

final class AXCache: @unchecked Sendable {
    static let shared = AXCache()
    private let lock = NSLock()
    private var entriesByWindow: [Int: [AXElemEntry]] = [:]
    private var allTabsByWindow: [Int: [AXElemEntry]] = [:]
    private var emittedTabCountByWindow: [Int: Int] = [:]
    private var nextIdByWindow: [Int: Int] = [:]
    private var updatedAtByWindow: [Int: Date] = [:]
    private var coordSpaceByWindow: [Int: CGSize] = [:]
    private var lastTitleByWindow: [Int: String] = [:]
    private var lastWalkedTitleByWindow: [Int: String] = [:]
    private var lastURLByWindow: [Int: String] = [:]
    private var lastWebAreaByWindow: [Int: AXUIElement] = [:]
    private var everHadNestedWebByWindow: [Int: Bool] = [:]
    private var lostNestedPageByWindow: [Int: Bool] = [:]

    private static func stableKey(_ e: AXElemEntry) -> String {
        let r = e.isTab ? "tab" : e.role
        return "\(r)|\(e.title)|\(Int(e.rect.minX / 24))|\(Int(e.rect.minY / 24))"
    }

    func assignAndStore(windowID: Int, rawEntries: [AXElemEntry], allTabs: [AXElemEntry], emittedTabCount: Int? = nil, preserveIDs: Bool) -> [AXElemEntry] {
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
        emittedTabCountByWindow[windowID] = emittedTabCount ?? numbered.filter { $0.isTab }.count
        updatedAtByWindow[windowID] = Date()
        return numbered
    }

    func getEmittedTabCount(windowID: Int) -> Int {
        lock.lock()
        let count = emittedTabCountByWindow[windowID] ?? entriesByWindow[windowID]?.filter { $0.isTab }.count ?? 0
        lock.unlock()
        return count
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

    func setLastURL(windowID: Int, url: String?) {
        lock.lock()
        if let u = url, !u.isEmpty {
            lastURLByWindow[windowID] = u
        } else {
            lastURLByWindow.removeValue(forKey: windowID)
        }
        lock.unlock()
    }

    func getLastURL(windowID: Int) -> String? {
        lock.lock()
        let u = lastURLByWindow[windowID]
        lock.unlock()
        return u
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
            emittedTabCountByWindow.removeValue(forKey: wid)
            nextIdByWindow.removeValue(forKey: wid)
            updatedAtByWindow.removeValue(forKey: wid)
            coordSpaceByWindow.removeValue(forKey: wid)
            lastTitleByWindow.removeValue(forKey: wid)
            lastWalkedTitleByWindow.removeValue(forKey: wid)
            lastURLByWindow.removeValue(forKey: wid)
            lastWebAreaByWindow.removeValue(forKey: wid)
            everHadNestedWebByWindow.removeValue(forKey: wid)
            lostNestedPageByWindow.removeValue(forKey: wid)
        } else {
            entriesByWindow.removeAll()
            allTabsByWindow.removeAll()
            emittedTabCountByWindow.removeAll()
            nextIdByWindow.removeAll()
            updatedAtByWindow.removeAll()
            coordSpaceByWindow.removeAll()
            lastTitleByWindow.removeAll()
            lastWalkedTitleByWindow.removeAll()
            lastURLByWindow.removeAll()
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
        func roleMatches(_ item: AXElemEntry, _ rf: String?, relaxButtonPopup: Bool = false) -> Bool {
            return matchesRoleFilter(
                role: item.role,
                subrole: item.subrole,
                isTab: item.isTab,
                filter: rf,
                relaxButtonPopup: relaxButtonPopup
            )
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

        func searchPool(_ pool: [AXElemEntry], relaxButtonPopup: Bool = false) -> AXElemEntry? {
            var scored: [(entry: AXElemEntry, score: Int, order: Int)] = []
            for (idx, item) in pool.enumerated() {
                if !roleMatches(item, roleFilter, relaxButtonPopup: relaxButtonPopup) { continue }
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

        if let hit = searchPool(list, relaxButtonPopup: false) {
            return hit
        }
        // HTML <button aria-haspopup="menu"> is exposed by Chromium as AXPopUpButton ("combobox");
        // allow role:"button" to match it as a secondary fallback when no AXButton matches.
        if roleFilter == "button", let popupHit = searchPool(list, relaxButtonPopup: true) {
            return popupHit
        }
        if !extraTabs.isEmpty && (roleFilter == nil || roleFilter == "" || roleFilter == "tab") {
            return searchPool(extraTabs, relaxButtonPopup: false)
        }
        return nil
    }

    func closestMatches(windowID: Int, query: String, role: String? = nil, limit: Int = 3) -> [String] {
        lock.lock()
        let list = entriesByWindow[windowID] ?? []
        let extraTabs = allTabsByWindow[windowID] ?? []
        lock.unlock()
        return Self.rankClosestMatches(entries: list, extraTabs: extraTabs, query: query, role: role, limit: limit)
    }

    static func rankClosestMatches(entries: [AXElemEntry], extraTabs: [AXElemEntry] = [], query: String, role: String? = nil, limit: Int = 3) -> [String] {
        let qNorm = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !qNorm.isEmpty, limit > 0 else { return [] }
        let qTokens = Set(qNorm.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { $0.count >= 2 })
        let roleFilter = role?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        func runSearch(filterRole: String?) -> [String] {
            let pool: [AXElemEntry] = (filterRole == "tab" && !extraTabs.isEmpty) ? extraTabs : entries
            var seenLabels: Set<String> = []
            var scored: [(label: String, score: Int, order: Int)] = []
            for (idx, item) in pool.enumerated() {
                let normRole = item.isTab ? "tab" : simplifyRole(item.role, subrole: item.subrole)
                if let rf = filterRole, !rf.isEmpty, normRole != rf, item.role.lowercased() != rf {
                    continue
                }
                let rawText = !item.title.isEmpty ? item.title : item.value
                let clean = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !clean.isEmpty else { continue }
                let low = clean.lowercased()
                var score = 0
                if low.contains(qNorm) || qNorm.contains(low) {
                    score += 60
                }
                if !qTokens.isEmpty {
                    let itemTokens = Set(low.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { $0.count >= 2 })
                    var overlap = 0
                    for qt in qTokens {
                        if itemTokens.contains(qt) {
                            overlap += 20
                        } else if itemTokens.contains(where: { $0.contains(qt) || qt.contains($0) }) {
                            overlap += 10
                        }
                    }
                    score += overlap
                }
                guard score > 0 else { continue }
                if item.role != "AXStaticText" && item.role != "AXHeading" {
                    score += 6
                }
                let idTag = item.id.isEmpty ? "" : "\(item.id) "
                let desc = "\(idTag)\(normRole) \"\(String(clean.prefix(48)))\""
                if seenLabels.insert(desc).inserted {
                    scored.append((desc, score, idx))
                }
            }
            scored.sort { a, b in
                if a.score != b.score { return a.score > b.score }
                return a.order < b.order
            }
            return Array(scored.prefix(limit).map { $0.label })
        }

        let strict = runSearch(filterRole: roleFilter)
        if !strict.isEmpty || roleFilter == nil || roleFilter!.isEmpty {
            return strict
        }
        return runSearch(filterRole: nil)
    }
}


func formatAXEntry(_ e: AXElemEntry, sx: Double, sy: Double) -> String {
    let r = e.isTab ? "tab" : simplifyRole(e.role, subrole: e.subrole)
    let lbl = e.title.isEmpty ? "" : " \"\(e.title)\""
    let val = (!e.isTab && !e.value.isEmpty && e.value != e.title) ? " val=\"\(e.value)\"" : ""
    let flags = (e.selected ? " sel" : "") + (e.enabled ? "" : " dis")
    let cx = Int((e.rect.midX * sx).rounded())
    let cy = Int((e.rect.midY * sy).rounded())
    return "\(e.id) \(r)\(lbl)\(val) @\(cx),\(cy)\(flags)"
}

func formatAXLines(_ entries: [AXElemEntry], winBounds: CGRect, coordSpace: CGSize) -> String {
    if entries.isEmpty {
        return "(no accessible controls found; visual canvas/game)"
    }
    let sx = winBounds.width > 0 ? (coordSpace.width / winBounds.width) : 1.0
    let sy = winBounds.height > 0 ? (coordSpace.height / winBounds.height) : 1.0
    return entries.map { formatAXEntry($0, sx: sx, sy: sy) }.joined(separator: "\n")
}

func formatAXDiff(prev: [AXElemEntry], curr: [AXElemEntry], winBounds: CGRect, coordSpace: CGSize) -> String? {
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
        return "\(header)\n(no AX changes)"
    }
    return "\(header)\n" + diffLines.joined(separator: "\n")
}

