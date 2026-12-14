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

// MARK: - Floating Non-Activating Virtual Cursor Overlay

enum CursorActionEffect: Sendable {
    case move
    case leftClick
    case rightClick
    case doubleClick
    case scroll(dx: Int32, dy: Int32)
    case dragStart
}


struct WindowOcclusionInfo {
    let onScreen: Bool
    let pointVisible: Bool
    let liveTitle: String?
    let windowBounds: CGRect
    let frontRects: [CGRect]
}

func subtractOccludingRects(_ base: CGRect, occluders: [CGRect]) -> [CGRect] {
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

func windowOcclusionState(windowID: Int, absPoint: CGPoint?) -> WindowOcclusionInfo {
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

func fittsGlideDuration(distance: CGFloat) -> Double {
    if distance < 14.0 { return 0.0 }
    let d = Double(distance)
    return min(0.195, max(0.072, 0.056 + 0.024 * log2(1.0 + d / 24.0)))
}

@MainActor
final class NonActivatingOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class FlippedOverlayCanvasView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
final class VirtualCursorHost {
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
    private var statusPillLayer: CALayer?
    private var statusPillTextLayer: CATextLayer?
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
    private var targetBoxDuration: Double = 0.28
    private var targetBoxRectCG: CGRect = .zero
    private var lastTargetBoxPathRect: CGRect = .zero
    private var scrollCueAge: Double = -1.0
    private var scrollDir: (dx: Int32, dy: Int32) = (0, 0)
    private var keyBadgeAge: Double = -1.0
    private var statusPillAge: Double = -1.0
    private var statusPillDuration: Double = 0.85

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

        let sPill = CALayer()
        sPill.backgroundColor = CGColor(red: 15.0 / 255.0, green: 20.0 / 255.0, blue: 34.0 / 255.0, alpha: 0.90)
        sPill.borderColor = CGColor(red: 118.0 / 255.0, green: 120.0 / 255.0, blue: 255.0 / 255.0, alpha: 0.80)
        sPill.borderWidth = 1.2
        sPill.cornerRadius = 8.0
        sPill.shadowColor = CGColor(red: 0, green: 0, blue: 0, alpha: 1)
        sPill.shadowOpacity = 0.35
        sPill.shadowRadius = 4.5
        sPill.shadowOffset = CGSize(width: 0, height: 2)
        sPill.opacity = 0.0

        let sText = CATextLayer()
        sText.foregroundColor = VirtualCursorHost.pureWhiteColor
        sText.alignmentMode = .center
        sText.truncationMode = .end
        sText.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        sText.fontSize = 11.5
        sPill.addSublayer(sText)
        root.addSublayer(sPill)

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
        self.statusPillLayer = sPill
        self.statusPillTextLayer = sText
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
        statusPillLayer?.contentsScale = scale
        statusPillTextLayer?.contentsScale = scale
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

    private func layoutStatusPill(label: String, anchorCG: CGPoint, targetRectCG: CGRect?, winBounds: CGRect, durationSec: Double) {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let pill = statusPillLayer, let txt = statusPillTextLayer else { return }
        let display = trimmed.count > 44 ? String(trimmed.prefix(43)) + "…" : trimmed
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11.5, weight: .semibold)]
        let measuredW = ceil((display as NSString).size(withAttributes: attrs).width)
        let pillW = max(56.0, min(280.0, measuredW + 20.0))
        let pillH: CGFloat = 24.0

        let localWin = toLocal(winBounds)
        let rawX: CGFloat
        let rawY: CGFloat
        if let tr = targetRectCG, !tr.isNull, tr.width >= 4, tr.height >= 4 {
            let ltr = toLocal(tr)
            rawX = ltr.midX - pillW * 0.5
            let aboveY = ltr.minY - pillH - 8.0
            if aboveY >= localWin.minY + 6.0 {
                rawY = aboveY
            } else {
                rawY = ltr.maxY + 8.0
            }
        } else {
            let la = toLocal(anchorCG)
            rawX = la.x + 20.0
            rawY = la.y - pillH - 10.0
        }

        let minX = localWin.minX + 6.0
        let maxX = max(minX, localWin.maxX - pillW - 6.0)
        let minY = localWin.minY + 6.0
        let maxY = max(minY, localWin.maxY - pillH - 6.0)
        let clampedX = max(minX, min(maxX, rawX))
        let clampedY = max(minY, min(maxY, rawY))

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pill.frame = CGRect(x: clampedX, y: clampedY, width: pillW, height: pillH)
        txt.frame = CGRect(x: 8.0, y: 4.5, width: pillW - 16.0, height: pillH - 6.0)
        txt.string = display
        CATransaction.commit()
        statusPillAge = 0.0
        statusPillDuration = max(0.35, durationSec)
    }

    func performAction(
        to targetCG: CGPoint,
        windowID: Int,
        windowBounds: CGRect,
        windowTitle: String,
        targetRectCG: CGRect?,
        effect: CursorActionEffect,
        glideDuration: Double,
        statusLabel: String? = nil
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
                targetBoxDuration = 0.28
                targetBoxAge = 0.0
            }
        }
        if let lbl = statusLabel, !lbl.isEmpty {
            layoutStatusPill(label: lbl, anchorCG: targetCG, targetRectCG: targetRectCG, winBounds: effWinBounds, durationSec: 0.90)
        }

        desiredOpacity = 1.0
        panel?.orderFrontRegardless()
        ensureWatchdog()
        ensureFrameLoop()
    }

    func showAnnotation(
        at pointCG: CGPoint,
        targetRectCG: CGRect?,
        label: String,
        windowID: Int,
        windowBounds: CGRect,
        windowTitle: String,
        durationMs: Int
    ) {
        guard ensurePanel(for: pointCG) else { return }
        lastActionTime = CACurrentMediaTime()
        boundWindowID = windowID
        let trimmedTitle = windowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty {
            boundTabTitle = trimmedTitle
        }
        let occ = windowOcclusionState(windowID: windowID, absPoint: pointCG)
        let effWinBounds = (occ.onScreen && occ.windowBounds.width > 1 && occ.windowBounds.height > 1) ? occ.windowBounds : windowBounds
        updateVisibleRegionMask(windowBounds: effWinBounds, frontRects: occ.frontRects)
        guard occ.onScreen && occ.pointVisible else { return }

        let durSec = max(0.35, min(10.0, Double(durationMs) / 1000.0))
        if !hasPosition || !effWinBounds.contains(curPos) {
            curPos = pointCG
            prevTargetPos = pointCG
            bezierP1 = pointCG
            trailPoints = [pointCG]
            trailIntensity = 0.0
            hasPosition = true
        }
        let rawBox = targetRectCG ?? CGRect(x: pointCG.x - 18.0, y: pointCG.y - 18.0, width: 36.0, height: 36.0)
        let clipped = rawBox.intersection(effWinBounds)
        if !clipped.isNull && clipped.width >= 6 && clipped.height >= 6 {
            targetBoxRectCG = clipped
            lastTargetBoxPathRect = .zero
            targetBoxDuration = durSec
            targetBoxAge = 0.0
        }
        let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanLabel.isEmpty {
            layoutStatusPill(label: cleanLabel, anchorCG: pointCG, targetRectCG: clipped.isNull ? nil : clipped, winBounds: effWinBounds, durationSec: durSec)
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
        let annotationActive = (targetBoxAge >= 0 && targetBoxDuration > 0.5) || (statusPillAge >= 0 && statusPillDuration > 1.0)
        if !batchExecuting && !annotationActive && lastActionTime > 0 && (now - lastActionTime) > 8.0 {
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
            if targetBoxAge >= targetBoxDuration { targetBoxAge = -1.0 }
        }
        if scrollCueAge >= 0 {
            scrollCueAge += dt
            if scrollCueAge >= 0.26 { scrollCueAge = -1.0 }
        }
        if keyBadgeAge >= 0 {
            keyBadgeAge += dt
            if keyBadgeAge >= 0.65 { keyBadgeAge = -1.0 }
        }
        if statusPillAge >= 0 {
            statusPillAge += dt
            if statusPillAge >= statusPillDuration { statusPillAge = -1.0 }
        }

        let fadeSpeed: Float = Float(dt / 0.17)
        if currentOpacity < desiredOpacity {
            currentOpacity = min(desiredOpacity, currentOpacity + fadeSpeed)
        } else if currentOpacity > desiredOpacity {
            currentOpacity = max(desiredOpacity, currentOpacity - fadeSpeed)
        }

        // 5. Commit all GPU layers in one zero-implicit-animation transaction
        renderFrameLayers()

        let anyEffectActive = !settledMotion || trailIntensity > 0.01 || clickSquishAge >= 0 || rippleAgeA >= 0 || rippleAgeB > -1.0 || targetBoxAge >= 0 || scrollCueAge >= 0 || keyBadgeAge >= 0 || statusPillAge >= 0 || abs(currentOpacity - desiredOpacity) > 0.005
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

        // Brief or persistent target bounding-box highlight (cache CGPath until target rect changes)
        if let box = targetBoxLayer {
            if targetBoxAge >= 0 {
                let dur = max(0.05, targetBoxDuration)
                let bp = CGFloat(targetBoxAge / dur)
                let lr = toLocal(targetBoxRectCG).insetBy(dx: -3.0, dy: -3.0)
                if lr != lastTargetBoxPathRect {
                    let rad = min(8.0, min(lr.width, lr.height) * 0.35)
                    box.path = CGPath(roundedRect: lr, cornerWidth: rad, cornerHeight: rad, transform: nil)
                    lastTargetBoxPathRect = lr
                }
                let alpha: CGFloat = (dur > 0.5)
                    ? (bp < 0.80 ? 0.92 : max(0.0, (1.0 - bp) / 0.20) * 0.92)
                    : max(0.0, (1.0 - bp) * 0.88)
                box.opacity = Float(alpha)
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

        // Action status pill / annotation callout badge
        if let sPill = statusPillLayer {
            if statusPillAge >= 0 {
                let sp = statusPillAge / max(0.1, statusPillDuration)
                let alpha: Double = sp < 0.78 ? 0.96 : max(0.0, (1.0 - sp) / 0.22) * 0.96
                sPill.opacity = Float(alpha)
            } else {
                sPill.opacity = 0.0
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
        targetBoxAge = -1.0
        statusPillAge = -1.0
        lastTargetBoxPathRect = .zero
        visibilityTimer?.invalidate()
        visibilityTimer = nil
        stopFrameLoop()
        panel?.orderOut(nil)
    }
}

final class VirtualCursorOverlay: @unchecked Sendable {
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
        fastInBatch: Bool = false,
        statusLabel: String? = nil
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
                glideDuration: glideSec,
                statusLabel: statusLabel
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

    func showAnnotation(
        at cgPt: CGPoint,
        targetRect: CGRect? = nil,
        label: String,
        winInfo: WinInfo,
        durationMs: Int = 2500
    ) {
        if disabled { return }
        let winTitle = AXCache.shared.getLastWalkedTitle(windowID: winInfo.windowID) ?? winInfo.title
        DispatchQueue.main.async {
            VirtualCursorHost.shared.showAnnotation(
                at: cgPt,
                targetRectCG: targetRect,
                label: label,
                windowID: winInfo.windowID,
                windowBounds: winInfo.bounds,
                windowTitle: winTitle,
                durationMs: durationMs
            )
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

