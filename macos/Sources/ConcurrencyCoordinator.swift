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

let knownBrowserAppNames: Set<String> = [
    "Vivaldi", "Google Chrome", "Chrome", "Chromium", "Microsoft Edge",
    "Brave Browser", "Arc", "Firefox", "Zen Browser", "Zen", "Safari", "Opera"
]

func recentPhysicalUserInputSeconds() -> Double {
    let types: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown, .leftMouseDragged, .rightMouseDragged, .scrollWheel]
    var best = Double.greatestFiniteMagnitude
    for t in types {
        let s = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: t)
        if s < best { best = s }
    }
    return best
}

func recentPhysicalKeyboardSeconds() -> Double {
    return CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown)
}

func waitForKeyboardIdle(minIdleSec: Double = 0.35, maxWaitSec: Double = 1.2) -> Bool {
    if recentPhysicalKeyboardSeconds() >= minIdleSec {
        return true
    }
    let deadline = Date().addingTimeInterval(maxWaitSec)
    while Date() < deadline {
        usleep(40_000)
        if recentPhysicalKeyboardSeconds() >= minIdleSec {
            return true
        }
    }
    return recentPhysicalKeyboardSeconds() >= minIdleSec
}

func offScreenPrimerPoint() -> CGPoint {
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

func waitForUserInputPause(minIdleSec: Double = 0.26, maxWaitSec: Double = 0.90) -> Bool {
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
func c_flock(_ fd: Int32, _ operation: Int32) -> Int32

final class FileLockHandle: @unchecked Sendable {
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

final class ConcurrencyCoordinator: @unchecked Sendable {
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
    private func mutateState<T>(lockTimeoutSec: Double = 5.0, _ body: (inout CoordState, Double) -> T) -> T? {
        let now = Date().timeIntervalSince1970
        guard let guardLock = acquireFileLock(name: "state.lock", timeoutSec: lockTimeoutSec) else {
            return nil
        }
        defer { guardLock.unlock() }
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
        _ = mutateState { st, _ in
            st.hidEpoch &+= 1
        }
        return handle
    }

    func acquirePIDLock(pid: Int32, timeoutSec: Double = 15.0) -> FileLockHandle? {
        let safePID = max(Int32(0), pid)
        guard let handle = acquireFileLock(name: "pid-\(safePID).lock", timeoutSec: timeoutSec) else {
            return nil
        }
        _ = mutateState { st, _ in
            let key = String(safePID)
            st.pidEpochs[key] = (st.pidEpochs[key] ?? 0) &+ 1
        }
        return handle
    }

    func currentEpochs(forPID pid: Int32) -> (hid: UInt64, pid: UInt64) {
        let st = readStateUnlocked()
        return (st.hidEpoch, st.pidEpochs[String(max(Int32(0), pid))] ?? 0)
    }

    func claimOrRefreshLease(windowID: Int, appPID: Int32, agentID: String?, requireOwnership: Bool, lockTimeoutSec: Double = 5.0) -> (ok: Bool, conflictOwner: String?) {
        let widKey = String(windowID)
        let myPID = getpid()
        let cleanAgent = Self.sanitizeAgentID(agentID)
        let outcome = mutateState(lockTimeoutSec: lockTimeoutSec) { st, now -> (ok: Bool, conflictOwner: String?) in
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
        if let res = outcome {
            return res
        }
        return requireOwnership ? (false, "state_lock_timeout") : (true, nil)
    }

    func releaseLease(windowID: Int) {
        let widKey = String(windowID)
        _ = mutateState { st, _ in
            st.leases.removeValue(forKey: widKey)
            st.activity.removeValue(forKey: widKey)
        }
    }

    func releaseLeases(forAgentID agentID: String) -> [Int] {
        guard let clean = Self.sanitizeAgentID(agentID) else { return [] }
        return mutateState { st, _ -> [Int] in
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
        } ?? []
    }

    func clearAllLeases() {
        _ = mutateState { st, _ in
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

final class FocusStealPreventer: @unchecked Sendable {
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

