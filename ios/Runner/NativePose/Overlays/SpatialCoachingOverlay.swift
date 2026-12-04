import SwiftUI
import simd

// MARK: - BPT Design Tokens (matching lib/core/theme/app_colors.dart & UI/UX Spec §15)

enum BPTARPalette {
    static let lime = Color(red: 0xBF / 255.0, green: 0xED / 255.0, blue: 0x5F / 255.0)     // #BFED5F (AppColors.green)
    static let white = Color(red: 0xED / 255.0, green: 0xF1 / 255.0, blue: 0xF4 / 255.0)    // #EDF1F4 (AppColors.white)
    static let amber = Color(red: 0xED / 255.0, green: 0xC0 / 255.0, blue: 0x83 / 255.0)    // #EDC083 (Warm Amber)
    static let coral = Color(red: 0xFE / 255.0, green: 0x98 / 255.0, blue: 0x94 / 255.0)    // #FE9894 (AppColors.pink)
    static let graphite = Color(red: 0x1E / 255.0, green: 0x1E / 255.0, blue: 0x1E / 255.0) // #1E1E1E (AppColors.grey)
}

// MARK: - Minimal Spatial AR Canvas Drawing (Floor-Locked Prep + Contextual Workout AR)

enum SpatialCoachingRenderer {

    typealias Project3D = (SIMD3<Double>) -> CGPoint?

    static func drawPrep(
        prep: SpatialPrepSnapshot,
        floor: LockedFloorState,
        context: inout GraphicsContext,
        size: CGSize,
        project: Project3D
    ) {
        let masterAlpha = prep.fadeOutAlpha
        guard masterAlpha > 0.01 else { return }

        // 1. STEP 01 full-body brackets + BPT Lime 1-loop screen-border trace (used in STEP 01 lock AND STEP 03 foot-ready confirmation!)
        if prep.showCornerBrackets {
            drawCornerBrackets(context: &context, size: size, isFramed: prep.isFullBodyFramed, alpha: masterAlpha)
        }
        if prep.floorSweepProgress > 0.001 && prep.floorSweepProgress < 0.30 {
            let borderFade = max(0.0, 1.0 - prep.floorSweepProgress / 0.28)
            drawScreenBorderTrace(context: &context, size: size, progress: 1.0, alpha: borderFade * masterAlpha)
        } else if prep.borderTraceProgress > 0.005 {
            drawScreenBorderTrace(context: &context, size: size, progress: prep.borderTraceProgress, alpha: masterAlpha)
        }

        // 2. Radial "스르륵 짠!" 3D Floor Grid Sweep on STEP 01 lock, OR subtle settled grid in STEP 02
        if prep.floorSweepProgress > 0.001 && prep.step == .spaceCalibration {
            drawFloorGridSweep(
                floor: floor,
                centerXZ: prep.sessionOriginWorldXZ,
                sweepProgress: prep.floorSweepProgress,
                alpha: masterAlpha,
                context: &context,
                project: project
            )
        } else if prep.showFloorGrid {
            drawLocalizedFloorGrid(
                floor: floor,
                centerXZ: prep.sessionOriginWorldXZ,
                baseOpacity: prep.floorGridOpacity * masterAlpha,
                limeFlash: prep.floorLockFlash,
                context: &context,
                project: project
            )
        }

        // 3. STEP 02 / 03 / 04: Flat ground-plane U-shaped heel markers + minimal toe rotation arcs
        if prep.showFootMarkers {
            let markerFade = (prep.step == .spaceCalibration)
                ? max(0.0, min(1.0, (prep.floorSweepProgress - 0.55) / 0.40))
                : 1.0
            let effAlpha = masterAlpha * markerFade
            if let tL = prep.targetLeft, effAlpha > 0.01 {
                drawFlatFootGuide(
                    target: tL,
                    live: prep.liveLeft,
                    isLeft: true,
                    floor: floor,
                    showToeArc: prep.showToeArcs,
                    showCheckmark: prep.showCheckmarks,
                    alpha: effAlpha,
                    context: &context,
                    project: project
                )
            }
            if let tR = prep.targetRight, effAlpha > 0.01 {
                drawFlatFootGuide(
                    target: tR,
                    live: prep.liveRight,
                    isLeft: false,
                    floor: floor,
                    showToeArc: prep.showToeArcs,
                    showCheckmark: prep.showCheckmarks,
                    alpha: effAlpha,
                    context: &context,
                    project: project
                )
            }
        }
    }

    static func drawContextualCoaching(
        ar: ContextualARSnapshot,
        floor: LockedFloorState,
        context: inout GraphicsContext,
        project: Project3D
    ) {
        guard ar.alpha > 0.01, let cue = ar.cue else { return }
        let color = (ar.isSuccessFlash ? BPTARPalette.lime : BPTARPalette.amber).opacity(ar.alpha)

        switch cue {
        case .kneeValgus(let side):
            guard let knee = (side == .left ? ar.kneeLeftCamM : ar.kneeRightCamM),
                  let stanceLat = ar.stanceLatCam else { return }
            // Outward push direction along user's actual 3D stance/toe plane (away from midline)
            let outward = (side == .left ? 1.0 : -1.0) * simd_normalize(stanceLat)
            let toeDir = (side == .left ? ar.toeDirLeftCam : ar.toeDirRightCam) ?? .zero
            let pushDir = simd_normalize(0.75 * outward + 0.25 * toeDir)
            let start3D = knee + 0.05 * outward
            let end3D = knee + 0.20 * pushDir
            if let p0 = project(start3D), let p1 = project(end3D) {
                drawCleanArrow(from: p0, to: p1, color: color, lineWidth: 3.0, headLength: 11.0, context: &context)
                // Subtle localized ring right on the affected knee
                let r: CGFloat = 10
                context.stroke(
                    Path(ellipseIn: CGRect(x: p0.x - r, y: p0.y - r, width: r * 2, height: r * 2)),
                    with: .color(color.opacity(0.65)),
                    style: StrokeStyle(lineWidth: 2.0, lineCap: .round)
                )
            }

        case .heelLift(let side):
            guard let heel = (side == .left ? ar.heelLeftCamM : ar.heelRightCamM) else { return }
            // Project lifted heel straight down onto y = 0 floor plane for flat U-shaped ground contact cue
            let heelY = simd_dot(floor.nUp, heel) + floor.hCamM
            let floorHeel = heel - heelY * floor.nUp
            let toeDir = (side == .left ? ar.toeDirLeftCam : ar.toeDirRightCam) ?? floor.fFwd
            let fDir = simd_normalize(toeDir - simd_dot(toeDir, floor.nUp) * floor.nUp)
            var rDir = simd_cross(floor.nUp, fDir)
            if simd_length(rDir) < 1e-4 { rDir = floor.fRight }
            rDir = simd_normalize(rDir)

            // Draw flat ground-plane U-shaped heel contact target (reusing prep UI vocabulary!)
            drawHeelUContour(centerFloor: floorHeel, fwd: fDir, right: rDir, halfW: 0.048, depth: 0.085,
                             strokeColor: color, fillColor: color.opacity(0.14), lineWidth: 2.4,
                             context: &context, project: project)
            // Short downward arrow pointing onto floor heel contact
            let arrowTop = floorHeel + 0.16 * floor.nUp
            let arrowBot = floorHeel + 0.02 * floor.nUp
            if let p0 = project(arrowTop), let p1 = project(arrowBot) {
                drawCleanArrow(from: p0, to: p1, color: color, lineWidth: 2.8, headLength: 10.0, context: &context)
            }

        case .hipShift(let shiftTowardLeft):
            guard let pel = ar.pelvisCamM, let stanceLat = ar.stanceLatCam else { return }
            let dir = (shiftTowardLeft ? 1.0 : -1.0) * simd_normalize(stanceLat)
            let pStart = pel - 0.04 * dir
            let pEnd = pel + 0.18 * dir
            if let q0 = project(pStart), let q1 = project(pEnd) {
                drawCleanArrow(from: q0, to: q1, color: color, lineWidth: 3.0, headLength: 11.0, context: &context)
            }

        case .depthTarget(let targetHipYCm):
            guard let pel = ar.pelvisCamM, let stanceLat = ar.stanceLatCam else { return }
            let curY = simd_dot(floor.nUp, pel) + floor.hCamM
            let targetYM = targetHipYCm / 100.0
            let targetCenter = pel + (targetYM - curY) * floor.nUp
            let lat = simd_normalize(stanceLat)
            if let qL = project(targetCenter - 0.18 * lat), let qR = project(targetCenter + 0.18 * lat) {
                var line = Path()
                line.move(to: qL)
                line.addLine(to: qR)
                context.stroke(line, with: .color(color.opacity(0.85)),
                               style: StrokeStyle(lineWidth: 2.0, lineCap: .round, dash: [6, 5]))
            }
        }
    }

    // MARK: - Primitives

    private static func drawCornerBrackets(context: inout GraphicsContext, size: CGSize, isFramed: Bool, alpha: Double) {
        let color = (isFramed ? BPTARPalette.white : BPTARPalette.white.opacity(0.75)).opacity(alpha * 0.88)
        let left = size.width * 0.14
        let right = size.width * 0.86
        let top = size.height * 0.18
        let bottom = size.height * 0.74
        let arm: CGFloat = 26

        var path = Path()
        // Top-left
        path.move(to: CGPoint(x: left, y: top + arm))
        path.addLine(to: CGPoint(x: left, y: top))
        path.addLine(to: CGPoint(x: left + arm, y: top))
        // Top-right
        path.move(to: CGPoint(x: right - arm, y: top))
        path.addLine(to: CGPoint(x: right, y: top))
        path.addLine(to: CGPoint(x: right, y: top + arm))
        // Bottom-left
        path.move(to: CGPoint(x: left, y: bottom - arm))
        path.addLine(to: CGPoint(x: left, y: bottom))
        path.addLine(to: CGPoint(x: left + arm, y: bottom))
        // Bottom-right
        path.move(to: CGPoint(x: right - arm, y: bottom))
        path.addLine(to: CGPoint(x: right, y: bottom))
        path.addLine(to: CGPoint(x: right, y: bottom - arm))

        context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
    }

    /// Smooth clockwise rounded-rectangle perimeter trace in BPT Lime (#BFED5F) during STEP 01 hold.
    private static func drawScreenBorderTrace(context: inout GraphicsContext, size: CGSize, progress: Double, alpha: Double) {
        guard alpha > 0.01 else { return }
        let pad: CGFloat = 10
        let r: CGFloat = 38
        let x0 = pad, y0 = pad, x1 = size.width - pad, y1 = size.height - pad
        let w = x1 - x0, h = y1 - y0
        guard w > 2 * r, h > 2 * r else { return }

        var pts: [CGPoint] = []
        func pushLine(_ ax: CGFloat, _ ay: CGFloat, _ bx: CGFloat, _ by: CGFloat, _ n: Int) {
            for i in 0..<n {
                let t = CGFloat(i) / CGFloat(n)
                pts.append(CGPoint(x: ax + (bx - ax) * t, y: ay + (by - ay) * t))
            }
        }
        func pushArc(_ cx: CGFloat, _ cy: CGFloat, _ a0: CGFloat, _ a1: CGFloat, _ n: Int) {
            for i in 0..<n {
                let a = a0 + (a1 - a0) * CGFloat(i) / CGFloat(n)
                pts.append(CGPoint(x: cx + r * cos(a), y: cy + r * sin(a)))
            }
        }
        pushLine(x0 + w * 0.5, y0, x1 - r, y0, 20)
        pushArc(x1 - r, y0 + r, -.pi * 0.5, 0, 12)
        pushLine(x1, y0 + r, x1, y1 - r, 48)
        pushArc(x1 - r, y1 - r, 0, .pi * 0.5, 12)
        pushLine(x1 - r, y1, x0 + r, y1, 32)
        pushArc(x0 + r, y1 - r, .pi * 0.5, .pi, 12)
        pushLine(x0, y1 - r, x0, y0 + r, 48)
        pushArc(x0 + r, y0 + r, .pi, .pi * 1.5, 12)
        pushLine(x0 + r, y0, x0 + w * 0.5, y0, 20)
        pts.append(CGPoint(x: x0 + w * 0.5, y: y0))

        var cum: [CGFloat] = [0]
        for i in 1..<pts.count {
            cum.append(cum[i - 1] + hypot(pts[i].x - pts[i - 1].x, pts[i].y - pts[i - 1].y))
        }
        let targetLen = (cum.last ?? 0) * CGFloat(max(0.0, min(1.0, progress)))

        // Faint neutral perimeter track
        let track = Path(roundedRect: CGRect(x: x0, y: y0, width: w, height: h), cornerRadius: r)
        context.stroke(track, with: .color(Color.black.opacity(0.28 * alpha)), lineWidth: 5.5)
        context.stroke(track, with: .color(BPTARPalette.white.opacity(0.24 * alpha)), lineWidth: 3.0)

        guard targetLen > 1 else { return }
        var trace = Path()
        trace.move(to: pts[0])
        var tip = pts[0]
        for i in 1..<pts.count {
            if cum[i] <= targetLen {
                trace.addLine(to: pts[i])
                tip = pts[i]
            } else {
                let seg = max(cum[i] - cum[i - 1], 1e-4)
                let f = (targetLen - cum[i - 1]) / seg
                tip = CGPoint(x: pts[i - 1].x + (pts[i].x - pts[i - 1].x) * f,
                              y: pts[i - 1].y + (pts[i].y - pts[i - 1].y) * f)
                trace.addLine(to: tip)
                break
            }
        }
        context.stroke(trace, with: .color(Color.black.opacity(0.42 * alpha)),
                       style: StrokeStyle(lineWidth: 9.0, lineCap: .round, lineJoin: .round))
        context.stroke(trace, with: .color(BPTARPalette.lime.opacity(0.98 * alpha)),
                       style: StrokeStyle(lineWidth: 5.5, lineCap: .round, lineJoin: .round))
        if progress > 0.02 && progress < 0.995 {
            context.fill(Path(ellipseIn: CGRect(x: tip.x - 4.5, y: tip.y - 4.5, width: 9, height: 9)),
                         with: .color(BPTARPalette.white.opacity(0.98 * alpha)))
        }
    }

    /// Expanding radial BPT Lime floor-grid scan wave ("스르륵 짠!") right after STEP 01 locks.
    private static func drawFloorGridSweep(
        floor: LockedFloorState,
        centerXZ: SIMD2<Double>,
        sweepProgress sp: Double,
        alpha: Double,
        context: inout GraphicsContext,
        project: Project3D
    ) {
        let easeOut = 1.0 - pow(1.0 - min(1.0, sp / 0.72), 3.0)
        let waveR = 1.55 * easeOut
        let overallAlpha = (sp < 0.78 ? 1.0 : max(0.24, 1.0 - (sp - 0.78) / 0.22)) * alpha
        let stepM = 0.25
        let halfN = 5

        func floorPt(_ u: Double, _ v: Double) -> SIMD3<Double> {
            floor.rwT * SIMD3<Double>(centerXZ.x + u, -floor.hCamM, centerXZ.y + v)
        }

        // Subtle translucent radial BPT Lime floor wash inside expanding ring (crisp on bright beige tiles!)
        if waveR > 0.06 {
            var disc = Path()
            var first = true
            for k in 0...36 {
                let a = Double(k) / 36.0 * 2.0 * .pi
                if let q = project(floorPt(waveR * cos(a), waveR * sin(a))) {
                    if first { disc.move(to: q); first = false } else { disc.addLine(to: q) }
                }
            }
            disc.closeSubpath()
            let fillOp = max(0.0, (1.0 - sp * 0.75)) * 0.16 * alpha
            context.fill(disc, with: .color(BPTARPalette.lime.opacity(fillOp)))
        }

        func drawSeg(_ u0: Double, _ v0: Double, _ u1: Double, _ v1: Double) {
            let rMid = hypot(0.5 * (u0 + u1), 0.5 * (v0 + v1))
            guard rMid <= waveR + 0.06 else { return }
            let radialFall = max(0.0, 1.0 - rMid / 1.42)
            let frontDist = abs(waveR - rMid)
            let waveHi = frontDist < 0.30 ? (1.0 - frontDist / 0.30) : 0.0
            let op = (0.38 + 0.58 * waveHi) * radialFall * overallAlpha
            guard op >= 0.02 else { return }
            if let p0 = project(floorPt(u0, v0)),
               let p1 = project(floorPt(u1, v1)) {
                var seg = Path(); seg.move(to: p0); seg.addLine(to: p1)
                let lw = CGFloat(1.6 + 1.8 * waveHi)
                context.stroke(seg, with: .color(Color.black.opacity(op * 0.52)), lineWidth: lw + 2.0)
                context.stroke(seg, with: .color(BPTARPalette.lime.opacity(min(1.0, op))), lineWidth: lw)
            }
        }
        for i in (-halfN)...halfN {
            let u = Double(i) * stepM
            for j in (-halfN)..<halfN { drawSeg(u, Double(j) * stepM, u, Double(j + 1) * stepM) }
        }
        for j in (-halfN)...halfN {
            let v = Double(j) * stepM
            for i in (-halfN)..<halfN { drawSeg(Double(i) * stepM, v, Double(i + 1) * stepM, v) }
        }
        if sp < 0.88 && waveR > 0.04 {
            let ringAlpha = (1.0 - sp / 0.88) * 0.92 * alpha
            var ring = Path()
            var first = true
            for k in 0...36 {
                let a = Double(k) / 36.0 * 2.0 * .pi
                if let q = project(floorPt(waveR * cos(a), waveR * sin(a))) {
                    if first { ring.move(to: q); first = false } else { ring.addLine(to: q) }
                }
            }
            ring.closeSubpath()
            context.stroke(ring, with: .color(Color.black.opacity(ringAlpha * 0.55)), lineWidth: 5.5)
            context.stroke(ring, with: .color(BPTARPalette.lime.opacity(ringAlpha)), lineWidth: 3.2)
        }
    }

    private static func drawLocalizedFloorGrid(
        floor: LockedFloorState,
        centerXZ: SIMD2<Double>,
        baseOpacity: Double,
        limeFlash: Double,
        context: inout GraphicsContext,
        project: Project3D
    ) {
        // Small localized 1.5m x 1.5m radial-faded grid ONLY around target stance area with dark contrast underlay
        let step = 0.25
        let halfN = 3
        let baseColor = limeFlash > 0.05 ? BPTARPalette.lime : BPTARPalette.white
        let boost = limeFlash > 0.05 ? (baseOpacity + 0.35 * limeFlash) : baseOpacity

        func floorPt(_ u: Double, _ v: Double) -> SIMD3<Double> {
            floor.rwT * SIMD3<Double>(centerXZ.x + u, -floor.hCamM, centerXZ.y + v)
        }

        for i in (-halfN)...halfN {
            let u = Double(i) * step
            for j in (-halfN)..<halfN {
                let v0 = Double(j) * step, v1 = Double(j + 1) * step
                let rDist = hypot(u, 0.5 * (v0 + v1))
                let falloff = max(0.0, 1.0 - rDist / 0.98)
                guard falloff > 0.05 else { continue }
                let op = boost * falloff
                if let p0 = project(floorPt(u, v0)),
                   let p1 = project(floorPt(u, v1)) {
                    var seg = Path(); seg.move(to: p0); seg.addLine(to: p1)
                    context.stroke(seg, with: .color(Color.black.opacity(op * 0.55)), lineWidth: 2.6)
                    context.stroke(seg, with: .color(baseColor.opacity(op)), lineWidth: 1.3)
                }
            }
        }
        for j in (-halfN)...halfN {
            let v = Double(j) * step
            for i in (-halfN)..<halfN {
                let u0 = Double(i) * step, u1 = Double(i + 1) * step
                let rDist = hypot(0.5 * (u0 + u1), v)
                let falloff = max(0.0, 1.0 - rDist / 0.98)
                guard falloff > 0.05 else { continue }
                let op = boost * falloff
                if let p0 = project(floorPt(u0, v)),
                   let p1 = project(floorPt(u1, v)) {
                    var seg = Path(); seg.move(to: p0); seg.addLine(to: p1)
                    context.stroke(seg, with: .color(Color.black.opacity(op * 0.55)), lineWidth: 2.6)
                    context.stroke(seg, with: .color(baseColor.opacity(op)), lineWidth: 1.3)
                }
            }
        }
    }

    static func drawFlatFootGuide(
        target: TargetFootPose,
        live: LiveFootPose?,
        isLeft: Bool,
        floor: LockedFloorState,
        showToeArc: Bool,
        showCheckmark: Bool,
        alpha: Double,
        context: inout GraphicsContext,
        project: Project3D
    ) {
        let status = live?.status ?? .unaligned
        let isAligned = (status == .aligned) || showCheckmark
        let baseColor: Color = isAligned ? BPTARPalette.lime : BPTARPalette.white

        // Build target foot forward & right unit vectors on the locked floor plane (in camera frame)
        let fDir = simd_normalize(floor.rwT * SIMD3<Double>(target.toeForwardWorldXZ.x, 0, target.toeForwardWorldXZ.y))
        var rDir = simd_cross(floor.nUp, fDir)
        if simd_length(rDir) < 1e-4 { rDir = floor.fRight }
        rDir = simd_normalize(rDir)

        let halfW = target.footWidthM * 0.56
        let footLen = target.footLengthM

        // 0. Live Foot Shape RIGHT UNDER the user's actual shoe on y=0 during STEP 02 & STEP 03!
        //    Moves live with the user's shoe so they can visually slide their own footprint into the target guide.
        if !showCheckmark, let live, live.status != .occluded {
            let liveFDir = simd_normalize(floor.rwT * SIMD3<Double>(cos(live.yawRad), 0, sin(live.yawRad)))
            var liveRDir = simd_cross(floor.nUp, liveFDir)
            if simd_length(liveRDir) < 1e-4 { liveRDir = floor.fRight }
            liveRDir = simd_normalize(liveRDir)

            let liveColor = isAligned ? BPTARPalette.lime : BPTARPalette.amber
            drawLiveFootOutline(
                heelFloor: live.heelCamM, fwd: liveFDir, right: liveRDir,
                halfW: halfW * 0.96, footLen: footLen * 0.98,
                strokeColor: liveColor.opacity(alpha * (isAligned ? 0.92 : 0.95)),
                fillColor: liveColor.opacity(alpha * (isAligned ? 0.18 : 0.24)),
                lineWidth: isAligned ? 2.4 : 2.8,
                dashed: !isAligned,
                context: &context, project: project
            )
        }

        // 1. Crisp flat rounded-capsule footprint outline on y=0 + emphasized U-shaped heel contour (bright-floor safe!)
        drawRoundedFootOutline(
            heelFloor: target.heelCamM, fwd: fDir, right: rDir,
            halfW: halfW, footLen: footLen,
            strokeColor: baseColor.opacity(alpha * (isAligned ? 0.98 : 0.92)),
            fillColor: baseColor.opacity(alpha * (isAligned ? 0.26 : 0.16)),
            lineWidth: isAligned ? 3.2 : 2.8,
            context: &context, project: project
        )

        // Emphasized U-shaped heel arc (spec §8.2: heel position visually primary during alignment!)
        drawHeelUContour(
            centerFloor: target.heelCamM, fwd: fDir, right: rDir,
            halfW: halfW * 1.12, depth: footLen * 0.38,
            strokeColor: baseColor.opacity(alpha * 0.99),
            fillColor: .clear,
            lineWidth: 4.2,
            context: &context, project: project
        )

        // Clear heel center anchor dot with dark outline
        if let hc = project(target.heelCamM + 0.02 * fDir) {
            let r: CGFloat = 4.2
            context.fill(Path(ellipseIn: CGRect(x: hc.x - r - 1.5, y: hc.y - r - 1.5, width: (r + 1.5) * 2, height: (r + 1.5) * 2)),
                         with: .color(Color.black.opacity(0.60 * alpha)))
            context.fill(Path(ellipseIn: CGRect(x: hc.x - r, y: hc.y - r, width: r * 2, height: r * 2)),
                         with: .color(baseColor.opacity(alpha * 0.98)))
        }

        // 2. STEP 02: High-contrast Warm Amber adjustment arrow ONLY on the unaligned foot
        if !showToeArc && !showCheckmark && !isAligned, let live, live.status != .occluded, live.heelErrCm > 8.0 {
            let liveFloor = live.heelCamM - (simd_dot(floor.nUp, live.heelCamM) + floor.hCamM) * floor.nUp
            let toTarget = target.heelCamM - liveFloor
            let dist = simd_length(toTarget)
            if dist > 0.05 {
                let dir = toTarget / dist
                let aStart = liveFloor + min(0.05, dist * 0.25) * dir
                let aEnd = liveFloor + min(0.24, dist * 0.85) * dir
                if let p0 = project(aStart), let p1 = project(aEnd) {
                    drawCleanArrow(from: p0, to: p1, color: Color.black.opacity(0.65 * alpha),
                                   lineWidth: 6.2, headLength: 11.5, context: &context)
                    drawCleanArrow(from: p0, to: p1, color: BPTARPalette.amber.opacity(alpha * 0.98),
                                   lineWidth: 3.4, headLength: 10.5, context: &context)
                }
            }
        }

        // 3. STEP 03: Subtle centerline + short Warm Amber outward rotation arc ONLY on the foot needing rotation
        if showToeArc && !isAligned, let live, live.status != .occluded, abs(live.toeAngleErrDeg) > 4.0 {
            // Thin target direction ray from heel toward toe
            if let pH = project(target.heelCamM), let pT = project(target.heelCamM + (footLen * 0.92) * fDir) {
                var ray = Path(); ray.move(to: pH); ray.addLine(to: pT)
                context.stroke(ray, with: .color(BPTARPalette.white.opacity(alpha * 0.55)),
                               style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [4, 4]))
            }
            // Short rotation arc around toe area in Warm Amber
            let radius = footLen * 0.72
            let sign: Double = (live.toeAngleErrDeg >= 0 ? 1.0 : -1.0) * (isLeft ? 1.0 : -1.0)
            var arcPts: [CGPoint] = []
            for s in 0...10 {
                let t = Double(s) / 10.0
                let ang = (-0.28 + 0.56 * t) * sign
                let p3 = target.heelCamM + radius * (cos(ang) * fDir + sin(ang) * rDir)
                if let q = project(p3) { arcPts.append(q) }
            }
            if arcPts.count >= 3 {
                var arc = Path()
                arc.move(to: arcPts[0])
                for pt in arcPts.dropFirst() { arc.addLine(to: pt) }
                context.stroke(arc, with: .color(BPTARPalette.amber.opacity(alpha * 0.95)),
                               style: StrokeStyle(lineWidth: 2.3, lineCap: .round, lineJoin: .round))
                drawArrowHead(from: arcPts[arcPts.count - 2], to: arcPts[arcPts.count - 1],
                              color: BPTARPalette.amber.opacity(alpha * 0.95), headLength: 8.0, lineWidth: 2.3, context: &context)
            }
        }

        // 4. STEP 04: Small crisp checkmark next to aligned foot
        if showCheckmark, let cPt = project(target.heelCamM + (footLen * 0.45) * fDir) {
            var chk = Path()
            chk.move(to: CGPoint(x: cPt.x - 6, y: cPt.y))
            chk.addLine(to: CGPoint(x: cPt.x - 1.5, y: cPt.y + 4.5))
            chk.addLine(to: CGPoint(x: cPt.x + 7, y: cPt.y - 5.5))
            context.stroke(chk, with: .color(BPTARPalette.lime.opacity(alpha)),
                           style: StrokeStyle(lineWidth: 2.6, lineCap: .round, lineJoin: .round))
        }
    }

    private static func drawRoundedFootOutline(
        heelFloor: SIMD3<Double>,
        fwd: SIMD3<Double>,
        right: SIMD3<Double>,
        halfW: Double,
        footLen: Double,
        strokeColor: Color,
        fillColor: Color,
        lineWidth: CGFloat,
        context: inout GraphicsContext,
        project: Project3D
    ) {
        let backR = halfW * 0.85
        let frontR = halfW * 1.05
        let toeCenter = heelFloor + (footLen - frontR) * fwd
        let heelCenter = heelFloor + backR * 0.35 * fwd

        var pts: [CGPoint] = []
        // Front semicircle (toe)
        for i in 0...10 {
            let a = Double(i) / 10.0 * .pi // 0..pi: +right -> +fwd -> -right
            let p = toeCenter + frontR * cos(a) * right + frontR * sin(a) * fwd
            if let q = project(p) { pts.append(q) }
        }
        // Back semicircle (heel)
        for i in 0...10 {
            let a = .pi + Double(i) / 10.0 * .pi // pi..2pi: -right -> -fwd -> +right
            let p = heelCenter + backR * cos(a) * right + backR * sin(a) * fwd
            if let q = project(p) { pts.append(q) }
        }
        guard pts.count >= 6 else { return }
        var path = Path()
        path.move(to: pts[0])
        for p in pts.dropFirst() { path.addLine(to: p) }
        path.closeSubpath()
        // Subtle dark floor pad + crisp dark contrast underlay so markers remain unmissable on bright beige floors (Spec §15.2)
        context.fill(path, with: .color(Color.black.opacity(0.32)))
        context.fill(path, with: .color(fillColor))
        context.stroke(path, with: .color(Color.black.opacity(0.72)),
                       style: StrokeStyle(lineWidth: lineWidth + 3.2, lineCap: .round, lineJoin: .round))
        context.stroke(path, with: .color(strokeColor), style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))
    }

    /// Flat live footprint drawn directly under the user's actual shoe on y=0 (dashed Warm Amber while aligning -> Lime when matched).
    private static func drawLiveFootOutline(
        heelFloor: SIMD3<Double>,
        fwd: SIMD3<Double>,
        right: SIMD3<Double>,
        halfW: Double,
        footLen: Double,
        strokeColor: Color,
        fillColor: Color,
        lineWidth: CGFloat,
        dashed: Bool,
        context: inout GraphicsContext,
        project: Project3D
    ) {
        let backR = halfW * 0.85
        let frontR = halfW * 1.05
        let toeCenter = heelFloor + (footLen - frontR) * fwd
        let heelCenter = heelFloor + backR * 0.35 * fwd

        var pts: [CGPoint] = []
        for i in 0...10 {
            let a = Double(i) / 10.0 * .pi
            let p = toeCenter + frontR * cos(a) * right + frontR * sin(a) * fwd
            if let q = project(p) { pts.append(q) }
        }
        for i in 0...10 {
            let a = .pi + Double(i) / 10.0 * .pi
            let p = heelCenter + backR * cos(a) * right + backR * sin(a) * fwd
            if let q = project(p) { pts.append(q) }
        }
        guard pts.count >= 6 else { return }
        var path = Path()
        path.move(to: pts[0])
        for p in pts.dropFirst() { path.addLine(to: p) }
        path.closeSubpath()

        context.fill(path, with: .color(Color.black.opacity(0.24)))
        context.fill(path, with: .color(fillColor))
        let dashPattern: [CGFloat] = dashed ? [7, 5] : []
        context.stroke(path, with: .color(Color.black.opacity(0.65)),
                       style: StrokeStyle(lineWidth: lineWidth + 2.8, lineCap: .round, lineJoin: .round, dash: dashPattern))
        context.stroke(path, with: .color(strokeColor),
                       style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round, dash: dashPattern))
    }

    private static func drawHeelUContour(
        centerFloor: SIMD3<Double>,
        fwd: SIMD3<Double>,
        right: SIMD3<Double>,
        halfW: Double,
        depth: Double,
        strokeColor: Color,
        fillColor: Color,
        lineWidth: CGFloat,
        context: inout GraphicsContext,
        project: Project3D
    ) {
        var pts: [CGPoint] = []
        // Start slightly forward on -right side, curve around heel back, end forward on +right side
        if let q0 = project(centerFloor - halfW * right + depth * fwd) { pts.append(q0) }
        for i in 0...12 {
            let a = .pi + Double(i) / 12.0 * .pi
            let p = centerFloor + halfW * cos(a) * right + (halfW * 0.85) * sin(a) * fwd
            if let q = project(p) { pts.append(q) }
        }
        if let qEnd = project(centerFloor + halfW * right + depth * fwd) { pts.append(qEnd) }
        guard pts.count >= 4 else { return }
        var path = Path()
        path.move(to: pts[0])
        for p in pts.dropFirst() { path.addLine(to: p) }
        if fillColor != .clear {
            context.fill(path, with: .color(fillColor))
        }
        context.stroke(path, with: .color(Color.black.opacity(0.74)),
                       style: StrokeStyle(lineWidth: lineWidth + 3.2, lineCap: .round, lineJoin: .round))
        context.stroke(path, with: .color(strokeColor), style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))
    }

    private static func drawCleanArrow(
        from p0: CGPoint,
        to p1: CGPoint,
        color: Color,
        lineWidth: CGFloat,
        headLength: CGFloat,
        context: inout GraphicsContext
    ) {
        var shaft = Path()
        shaft.move(to: p0)
        shaft.addLine(to: p1)
        context.stroke(shaft, with: .color(color), style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
        drawArrowHead(from: p0, to: p1, color: color, headLength: headLength, lineWidth: lineWidth, context: &context)
    }

    private static func drawArrowHead(
        from p0: CGPoint,
        to p1: CGPoint,
        color: Color,
        headLength: CGFloat,
        lineWidth: CGFloat,
        context: inout GraphicsContext
    ) {
        let dx = p1.x - p0.x, dy = p1.y - p0.y
        let len = hypot(dx, dy)
        guard len > 1 else { return }
        let ux = dx / len, uy = dy / len
        let angle: CGFloat = 0.48
        let c = cos(angle), s = sin(angle)
        let left = CGPoint(x: p1.x - headLength * (ux * c - uy * s), y: p1.y - headLength * (ux * s + uy * c))
        let right = CGPoint(x: p1.x - headLength * (ux * c + uy * s), y: p1.y - headLength * (-ux * s + uy * c))
        var head = Path()
        head.move(to: left)
        head.addLine(to: p1)
        head.addLine(to: right)
        context.stroke(head, with: .color(color), style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))
    }
}

// MARK: - Large Half-Screen Top-Down Foot Alignment Guide (STEP 02-04)

struct TopDownFootMinimapView: View {
    let prep: SpatialPrepSnapshot
    let containerSize: CGSize

    var body: some View {
        let cardW = max(260, containerSize.width - 36)
        let cardH = max(290, min(containerSize.height * 0.48, containerSize.height - 270))
        let leftAligned = prep.liveLeft?.status == .aligned || prep.showCheckmarks
        let rightAligned = prep.liveRight?.status == .aligned || prep.showCheckmarks
        let bothAligned = leftAligned && rightAligned

        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Text(bothAligned ? "발 정렬 완료!" : "위에서 본 발 위치")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(bothAligned ? BPTARPalette.lime : BPTARPalette.white)

                Spacer()

                HStack(spacing: 6) {
                    statusChip(label: "오른발", aligned: rightAligned)
                    statusChip(label: "왼발", aligned: leftAligned)
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 14)

            Canvas { context, size in
                let center = CGPoint(x: size.width * 0.5, y: size.height * 0.56)
                let pxPerMeter: CGFloat = min(size.width, size.height) * 1.15 // ~0.85m top-down view

                let fwd = prep.stanceForwardWorldXZ
                let latRtoL = prep.stanceRightWorldXZ

                func toMini(_ worldXZ: SIMD2<Double>) -> CGPoint {
                    let rel = worldXZ - prep.sessionOriginWorldXZ
                    // Left-right mirrored top-down guide (matches user's screen orientation)
                    let mx = simd_dot(rel, latRtoL) // right foot -> -x (left), left foot -> +x (right)
                    let my = simd_dot(rel, fwd)     // forward -> up (-y)
                    return CGPoint(
                        x: center.x + CGFloat(mx) * pxPerMeter,
                        y: center.y - CGFloat(my) * pxPerMeter
                    )
                }

                func miniAngle(_ yawRad: Double) -> CGFloat {
                    let v = SIMD2<Double>(cos(yawRad), sin(yawRad))
                    let mx = simd_dot(v, latRtoL)
                    let my = simd_dot(v, fwd)
                    return CGFloat(atan2(mx, my))
                }

                // Subtle 20cm top-down spatial grid for clear left/right/front/back reference
                let gridStepM: CGFloat = 0.20
                let gridPx = gridStepM * pxPerMeter
                if gridPx > 12 {
                    var grid = Path()
                    for k in -4...4 {
                        let gx = center.x + CGFloat(k) * gridPx
                        if gx > 8 && gx < size.width - 8 {
                            grid.move(to: CGPoint(x: gx, y: 12))
                            grid.addLine(to: CGPoint(x: gx, y: size.height - 12))
                        }
                        let gy = center.y + CGFloat(k) * gridPx
                        if gy > 12 && gy < size.height - 12 {
                            grid.move(to: CGPoint(x: 12, y: gy))
                            grid.addLine(to: CGPoint(x: size.width - 12, y: gy))
                        }
                    }
                    context.stroke(grid, with: .color(BPTARPalette.white.opacity(0.08)), lineWidth: 1.0)
                }

                // Subtle "↑ 앞" direction cue at top center
                let fwdLabel = Text("↑ 앞")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(BPTARPalette.white.opacity(0.50))
                context.draw(fwdLabel, at: CGPoint(x: size.width * 0.5, y: 14), anchor: .center)

                func drawCapsuleFoot(
                    heelXZ: SIMD2<Double>, yawRad: Double, lenM: Double, widM: Double,
                    stroke: Color, fill: Color, lineWidth: CGFloat, dashed: Bool, showHeelU: Bool
                ) {
                    let cPt = toMini(heelXZ + (lenM * 0.38) * SIMD2(cos(yawRad), sin(yawRad)))
                    let ang = miniAngle(yawRad)
                    let w = CGFloat(widM) * pxPerMeter
                    let h = CGFloat(lenM) * pxPerMeter
                    let rect = CGRect(x: -w * 0.5, y: -h * 0.5, width: w, height: h)
                    let shape = Path(roundedRect: rect, cornerRadius: w * 0.45)

                    var ctx = context
                    ctx.translateBy(x: cPt.x, y: cPt.y)
                    ctx.rotate(by: Angle(radians: Double(ang)))
                    if fill != .clear { ctx.fill(shape, with: .color(fill)) }
                    ctx.stroke(
                        shape,
                        with: .color(stroke),
                        style: StrokeStyle(
                            lineWidth: lineWidth,
                            lineCap: .round,
                            lineJoin: .round,
                            dash: dashed ? [9, 6] : []
                        )
                    )

                    if showHeelU {
                        // Emphasized solid U-shaped heel pocket at the bottom (+y) of the target capsule
                        var uPath = Path()
                        let r = w * 0.48
                        let yBot = h * 0.5 - r
                        uPath.move(to: CGPoint(x: -r, y: yBot - h * 0.14))
                        for i in 0...12 {
                            let a = Double.pi * (1.0 - Double(i) / 12.0) // pi (-x) -> pi/2 (+y bottom) -> 0 (+x)
                            uPath.addLine(to: CGPoint(x: r * CGFloat(cos(a)), y: yBot + r * CGFloat(sin(a))))
                        }
                        uPath.addLine(to: CGPoint(x: r, y: yBot - h * 0.14))
                        ctx.stroke(uPath, with: .color(stroke),
                                   style: StrokeStyle(lineWidth: lineWidth + 1.2, lineCap: .round, lineJoin: .round))
                    }
                }

                // Draw target outlines (fixed, stable) + live feet (moving) + Warm Amber guidance arrows
                let pairs: [(TargetFootPose?, LiveFootPose?, String)] = [
                    (prep.targetLeft, prep.liveLeft, "L"),
                    (prep.targetRight, prep.liveRight, "R")
                ]
                for (t, live, tag) in pairs {
                    guard let t else { continue }
                    let aligned = (live?.status == .aligned) || prep.showCheckmarks

                    // 1. Fixed Target Foot Guide
                    drawCapsuleFoot(
                        heelXZ: t.heelWorldXZ, yawRad: t.targetYawRad,
                        lenM: t.footLengthM, widM: t.footWidthM,
                        stroke: (aligned ? BPTARPalette.lime : BPTARPalette.white).opacity(aligned ? 0.98 : 0.86),
                        fill: (aligned ? BPTARPalette.lime : BPTARPalette.white).opacity(aligned ? 0.18 : 0.08),
                        lineWidth: 3.0,
                        dashed: !aligned,
                        showHeelU: true
                    )

                    // Target L / R tag inside target footprint
                    let tagPt = toMini(t.heelWorldXZ + (t.footLengthM * 0.42) * SIMD2(cos(t.targetYawRad), sin(t.targetYawRad)))
                    let tagText = Text(tag)
                        .font(.system(size: 16, weight: .heavy, design: .rounded))
                        .foregroundColor((aligned ? BPTARPalette.lime : BPTARPalette.white).opacity(0.65))
                    context.draw(tagText, at: tagPt, anchor: .center)

                    // 2. Live Foot (moves in real time with user's actual shoe)
                    if let live, live.status != .occluded {
                        let liveColor = aligned ? BPTARPalette.lime : BPTARPalette.amber
                        drawCapsuleFoot(
                            heelXZ: live.heelWorldXZ, yawRad: live.yawRad,
                            lenM: t.footLengthM * 0.94, widM: t.footWidthM * 0.94,
                            stroke: liveColor,
                            fill: liveColor.opacity(aligned ? 0.36 : 0.30),
                            lineWidth: 3.6,
                            dashed: false,
                            showHeelU: false
                        )

                        // Heel center dot on live foot
                        let lh = toMini(live.heelWorldXZ)
                        context.fill(
                            Path(ellipseIn: CGRect(x: lh.x - 4.5, y: lh.y - 4.5, width: 9, height: 9)),
                            with: .color(liveColor)
                        )

                        // Warm Amber directional arrow (with arrowhead) when not aligned
                        if !aligned {
                            let p0 = lh
                            let p1 = toMini(t.heelWorldXZ)
                            let dx = p1.x - p0.x, dy = p1.y - p0.y
                            let dist = hypot(dx, dy)
                            if dist > 12 {
                                var shaft = Path(); shaft.move(to: p0); shaft.addLine(to: p1)
                                context.stroke(shaft, with: .color(BPTARPalette.amber),
                                               style: StrokeStyle(lineWidth: 3.6, lineCap: .round))
                                let ux = dx / dist, uy = dy / dist
                                let headLen: CGFloat = 13.0
                                let c = cos(CGFloat(0.48)), s = sin(CGFloat(0.48))
                                let left = CGPoint(x: p1.x - headLen * (ux * c - uy * s), y: p1.y - headLen * (ux * s + uy * c))
                                let right = CGPoint(x: p1.x - headLen * (ux * c + uy * s), y: p1.y - headLen * (-ux * s + uy * c))
                                var head = Path()
                                head.move(to: left); head.addLine(to: p1); head.addLine(to: right)
                                context.stroke(head, with: .color(BPTARPalette.amber),
                                               style: StrokeStyle(lineWidth: 3.6, lineCap: .round, lineJoin: .round))
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
        }
        .frame(width: cardW, height: cardH)
        .background(BPTARPalette.graphite.opacity(0.84), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .stroke(bothAligned ? BPTARPalette.lime : BPTARPalette.white.opacity(0.24), lineWidth: bothAligned ? 2.8 : 1.5)
        )
        .shadow(color: Color.black.opacity(0.48), radius: 18, x: 0, y: 8)
        .opacity(prep.fadeOutAlpha)
    }

    @ViewBuilder
    private func statusChip(label: String, aligned: Bool) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(aligned ? BPTARPalette.lime : BPTARPalette.amber)
                .frame(width: 7, height: 7)
            Text(label)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(aligned ? BPTARPalette.lime : BPTARPalette.white.opacity(0.85))
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(Color.black.opacity(0.42), in: Capsule())
    }
}
