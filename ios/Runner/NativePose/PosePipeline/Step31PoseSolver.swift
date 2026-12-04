import Foundation
import simd

// MARK: - Step 3.1 Standalone On-Device 3D Pose Engine (+ Step 3 Fallback)
//
// Exact Swift port of the verified Step 3.1 architecture:
//   1. LockedFloorCalibrator:
//        - IMU gravity + Camera Intrinsics K -> orthonormal floor frame (nUp, fRight, fFwd, Rw)
//        - 20-frame stationary upright lock for hCamM, originFloor, originWorldXZ, standDistM
//        - Dynamic per-session H36M RAW camera-pitch debiasing (strictly neutral-gated via 2D + locked floor,
//          NEVER hardcoded, clamped to [0°, 16°], applied ONLY to MotionAGFormer RAW relative 3D prior)
//   2. RigidFootTracker:
//        - Halpe-26 4-point (Ankle, Heel, BigToe, SmallToe) 8-iter Gauss-Newton rigid foot fitting
//        - Temporal anchor pinning (28px BigToe step unlock) + standing-baseline-relative Heel Lift (cm)
//   3. Step31PoseSolver:
//        - Hard grounded ankles, ray-sphere knee seed, occlusion-aware c^3 hip weighting,
//          upright 92% span_ratio hip attenuation, Pelvis & Shoulder anatomical rigid frames,
//          drop synthetic Spine(7) ray (Step 3.1), direct Pelvis<->Thorax torso_len coupling (Step 3.1),
//          independent Two-Sphere Knee Solver v3, causal One-Euro filter (4.5 Hz, beta=0.08).
//        - Supports runtime `useStep31 = false` to fall back cleanly to frozen Step 3 baseline.

// MARK: - Personalized SMPL Body Profile

struct Step31SMPLProfile {
    var heightCm: Double = 176.0
    var shinCm: Double = 41.2
    var thighCm: Double = 43.7
    var hipWidthCm: Double = 31.2
    var shoulderWidthCm: Double = 36.0
    var upperArmCm: Double = 27.5
    var forearmCm: Double = 24.5
    var shoeCm: Double = 2.0

    // Closed-mesh SMPL barefoot elevation ratios above y = 0 sole
    static let ankleRatio = 0.0444
    static let heelRatio = 0.0186
    static let bigToeRatio = 0.0091
    static let smallToeRatio = 0.0077
    static let toeForwardRatio = 0.065
    static let heelBackRatio = 0.031

    var ankleHeightCm: Double { Self.ankleRatio * heightCm + shoeCm }
    var heelHeightCm: Double { Self.heelRatio * heightCm + shoeCm }
    var bigToeHeightCm: Double { Self.bigToeRatio * heightCm + shoeCm }
    var smallToeHeightCm: Double { Self.smallToeRatio * heightCm + shoeCm }
    var torsoLenCm: Double { heightCm * 0.285 }
    var neckLenCm: Double { heightCm * 0.085 }
    var headLenCm: Double { heightCm * 0.085 }
    var fullChainHeightCm: Double { shinCm + thighCm + torsoLenCm }

    static func from(heightCm: Double, bodyProfile: [String: Double]) -> Step31SMPLProfile {
        let h = (bodyProfile["heightCm"] ?? heightCm).isFinite && (bodyProfile["heightCm"] ?? heightCm) > 100
            ? (bodyProfile["heightCm"] ?? heightCm) : 176.0
        var p = Step31SMPLProfile()
        p.heightCm = h
        p.shinCm = bodyProfile["shinCm"] ?? bodyProfile["lowerLegCm"] ?? (h * 0.235)
        p.thighCm = bodyProfile["thighCm"] ?? bodyProfile["upperLegCm"] ?? (h * 0.249)
        p.hipWidthCm = bodyProfile["hipWidthCm"] ?? (h * 0.178)
        p.shoulderWidthCm = bodyProfile["shoulderWidthCm"] ?? (h * 0.205)
        p.upperArmCm = bodyProfile["upperArmCm"] ?? (h * 0.155)
        p.forearmCm = bodyProfile["forearmCm"] ?? (h * 0.140)
        p.shoeCm = bodyProfile["shoeCm"] ?? 2.0
        return p
    }
}

// MARK: - Locked Floor Frame & Dynamic Neutral-Gated Pitch Calibrator

struct LockedFloorState {
    let nUp: SIMD3<Double>          // Unit floor normal in OpenCV camera frame (points UP, i.e. ~ (0, -1, 0))
    let fRight: SIMD3<Double>       // Unit floor right axis in camera frame
    let fFwd: SIMD3<Double>         // Unit floor forward axis (away from camera, +Z) in camera frame
    let rw: simd_double3x3          // Rows = [fRight, nUp, fFwd]: camera -> world (y-up)
    let rwT: simd_double3x3         // Transpose: world -> camera
    let hCamM: Double               // Camera height above floor (m)
    let pitchDeg: Double            // Camera downward pitch (deg)
    let rollDeg: Double             // Camera roll (deg)
    let originFloorCamM: SIMD3<Double> // Session floor origin on y=0 in camera meters
    let originWorldXZCm: SIMD2<Double> // Session floor origin (x, z) in world cm
    let standDistM: Double          // Initial standing distance from camera (m)
    let calPitchRad: Double         // Dynamically estimated H36M RAW pitch bias (rad), [0°, 16°]
    let pitchCalibrated: Bool       // True when neutral standing gate succeeded with low variance
    let pitchSampleCount: Int
    let pitchStdDeg: Double
    let isLocked: Bool
    let lockProgress: Double        // 0...1 real accumulation progress

    func floorPointCamM(u: Double, v: Double) -> SIMD3<Double> {
        originFloorCamM + u * fRight + v * fFwd
    }

    func camToWorldCm(_ pCamCm: SIMD3<Double>) -> SIMD3<Double> {
        var w = rw * pCamCm
        w.y += hCamM * 100.0
        return w
    }

    func worldCmToCamCm(_ pWorldCm: SIMD3<Double>) -> SIMD3<Double> {
        var w = pWorldCm
        w.y -= hCamM * 100.0
        return rwT * w
    }
}

final class LockedFloorCalibrator {
    private let targetLockFrames = 10
    private var hCamSamples: [Double] = []
    private var pitchSamples: [Double] = []
    private var rollSamples: [Double] = []
    private var originSamplesCamM: [SIMD3<Double>] = []

    // Dynamic neutral-gated H36M RAW pitch bias samples (degrees)
    private var rawPitchBiasDegSamples: [Double] = []
    private var prevCoco17: [PoseKeypoint]?

    private(set) var lockedState: LockedFloorState?
    private var lockedGravity: SIMD3<Double>?
    private var bumpFrames = 0

    func reset() {
        hCamSamples.removeAll()
        pitchSamples.removeAll()
        rollSamples.removeAll()
        originSamplesCamM.removeAll()
        rawPitchBiasDegSamples.removeAll()
        prevCoco17 = nil
        lockedState = nil
        lockedGravity = nil
        bumpFrames = 0
    }

    static func ray(u: Double, v: Double, K: CalibrationStore.Intrinsics) -> SIMD3<Double> {
        let fx = max(K.fx, 1.0), fy = max(K.fy, 1.0)
        return simd_normalize(SIMD3<Double>((u - K.cx) / fx, (v - K.cy) / fy, 1.0))
    }

    static func intersectHorizontalPlane(
        ray r: SIMD3<Double>,
        nUp: SIMD3<Double>,
        hCamM: Double,
        planeHeightM: Double
    ) -> SIMD3<Double>? {
        let denom = simd_dot(nUp, r)
        guard abs(denom) > 0.03 else { return nil }
        let lambda = (planeHeightM - hCamM) / denom
        guard lambda.isFinite, lambda > 0.35, lambda < 12.0 else { return nil }
        let p = lambda * r
        guard p.z > 0.25 else { return nil }
        return p
    }

    static func buildFloorBasis(gravity g: SIMD3<Double>?) -> (nUp: SIMD3<Double>, fRight: SIMD3<Double>, fFwd: SIMD3<Double>, rw: simd_double3x3, pitchDeg: Double, rollDeg: Double) {
        let nUp: SIMD3<Double>
        if let g, simd_length(g) > 0.5 {
            nUp = simd_normalize(SIMD3<Double>(-g.x, g.y, -g.z))
        } else {
            nUp = SIMD3<Double>(0, -1, 0)
        }
        let pitchDeg = asin(max(-1.0, min(1.0, -nUp.z))) * 180.0 / .pi
        let rollDeg = atan2(-nUp.x, -nUp.y) * 180.0 / .pi

        let camFwd = SIMD3<Double>(0, 0, 1)
        var fFwd = camFwd - simd_dot(camFwd, nUp) * nUp
        if simd_length(fFwd) < 1e-4 { fFwd = SIMD3<Double>(0, 1, 0) }
        fFwd = simd_normalize(fFwd)
        var fRight = simd_cross(nUp, fFwd)
        if fRight.x < 0 { fRight = -fRight }
        fRight = simd_normalize(fRight)

        // simd_double3x3 initializer takes COLUMNS, so transpose of [fRight, nUp, fFwd] as columns gives rows = [fRight, nUp, fFwd]
        let rwT = simd_double3x3(columns: (fRight, nUp, fFwd))
        let rw = rwT.transpose
        return (nUp, fRight, fFwd, rw, pitchDeg, rollDeg)
    }

    private static func solveAutoHCamM(
        footRay rFoot: SIMD3<Double>,
        headRay rHead: SIMD3<Double>,
        nUp: SIMD3<Double>,
        deltaHM: Double,
        footHeightM: Double
    ) -> Double? {
        let a0 = rFoot
        let a1 = -rHead
        let b = -deltaHM * nUp
        let g00 = simd_dot(a0, a0)
        let g01 = simd_dot(a0, a1)
        let g11 = simd_dot(a1, a1)
        let det = g00 * g11 - g01 * g01
        guard abs(det) > 1e-6 else { return nil }
        let rhs0 = simd_dot(a0, b)
        let rhs1 = simd_dot(a1, b)
        let lambda = (g11 * rhs0 - g01 * rhs1) / det
        let mu = (-g01 * rhs0 + g00 * rhs1) / det
        guard lambda > 0.6, lambda < 7.5, mu > 0.6, mu < 7.5 else { return nil }
        let hCamM = -lambda * simd_dot(nUp, rFoot) + footHeightM
        guard hCamM > 0.20, hCamM < 2.60 else { return nil }
        return hCamM
    }

    private static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let s = values.sorted()
        let m = s.count / 2
        return s.count % 2 == 1 ? s[m] : 0.5 * (s[m - 1] + s[m])
    }

    private static func stdDev(_ values: [Double]) -> Double {
        guard values.count >= 2 else { return 0 }
        let mean = values.reduce(0, +) / Double(values.count)
        let variance = values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count)
        return sqrt(variance)
    }

    private static func angle2D(_ a: PoseKeypoint, _ b: PoseKeypoint, _ c: PoseKeypoint) -> Double {
        let v1x = a.x - b.x, v1y = a.y - b.y
        let v2x = c.x - b.x, v2y = c.y - b.y
        let d = hypot(v1x, v1y) * hypot(v2x, v2y)
        guard d > 1e-6 else { return 0 }
        return acos(max(-1.0, min(1.0, (v1x * v2x + v1y * v2y) / d))) * 180.0 / .pi
    }

    /// Updates floor lock and (when raw3D is available & neutral gate passes) dynamic H36M RAW pitch calibration.
    func update(
        coco17: [PoseKeypoint],
        feet: FootKeypoints?,
        headTop: PoseKeypoint?,
        intrinsics K: CalibrationStore.Intrinsics,
        gravity: SIMD3<Double>?,
        smpl: Step31SMPLProfile,
        raw3D: [SIMD3<Double>]? = nil,
        imageWidth: Double,
        imageHeight: Double
    ) -> LockedFloorState {
        defer { prevCoco17 = coco17 }

        // Check for significant tripod bump (> 2.5 deg IMU shift sustained for 8 frames) -> auto unlock
        if lockedState != nil, let g = gravity, let g0 = lockedGravity,
           simd_length(g) > 0.5, simd_length(g0) > 0.5 {
            let cosA = max(-1.0, min(1.0, simd_dot(simd_normalize(g), simd_normalize(g0))))
            let shiftDeg = acos(cosA) * 180.0 / .pi
            if shiftDeg > 2.5 {
                bumpFrames += 1
                if bumpFrames >= 8 { reset() }
            } else {
                bumpFrames = 0
            }
        }

        // If already locked, optionally finish collecting dynamic RAW pitch samples during quiet standing
        if let locked = lockedState {
            if !locked.pitchCalibrated, let raw3D, raw3D.count == 17 {
                if tryIngestNeutralPitchSample(coco17: coco17, feet: feet, K: K, smpl: smpl, state: locked, raw3D: raw3D) {
                    if rawPitchBiasDegSamples.count >= 6 {
                        let std = Self.stdDev(rawPitchBiasDegSamples)
                        let med = Self.median(rawPitchBiasDegSamples)
                        let calDeg = (std <= 2.5) ? max(0.0, min(16.0, med)) : 0.0
                        let updated = LockedFloorState(
                            nUp: locked.nUp, fRight: locked.fRight, fFwd: locked.fFwd,
                            rw: locked.rw, rwT: locked.rwT, hCamM: locked.hCamM,
                            pitchDeg: locked.pitchDeg, rollDeg: locked.rollDeg,
                            originFloorCamM: locked.originFloorCamM, originWorldXZCm: locked.originWorldXZCm,
                            standDistM: locked.standDistM,
                            calPitchRad: calDeg * .pi / 180.0,
                            pitchCalibrated: true,
                            pitchSampleCount: rawPitchBiasDegSamples.count,
                            pitchStdDeg: std,
                            isLocked: true, lockProgress: 1.0
                        )
                        lockedState = updated
                        return updated
                    }
                }
            }
            return locked
        }

        // Accumulate live floor observation while user stands upright & still in frame
        let basis = Self.buildFloorBasis(gravity: gravity)
        let hasFullBody = coco17.count == 17
            && [5, 6, 11, 12, 13, 14, 15, 16].allSatisfy { coco17[$0].confidence >= 0.45 }

        // Check stillness
        var still = true
        if let prev = prevCoco17, prev.count == 17, coco17.count == 17 {
            let shPrev = SIMD2((prev[5].x + prev[6].x) * 0.5, (prev[5].y + prev[6].y) * 0.5)
            let shNow = SIMD2((coco17[5].x + coco17[6].x) * 0.5, (coco17[5].y + coco17[6].y) * 0.5)
            still = simd_length(shNow - shPrev) <= 12.0
        }

        // Estimate hCamM from HeadTop + Foot (or Ankle fallback) + SMPL height
        var sampleHCamM: Double?
        let totalHM = (smpl.heightCm + smpl.shoeCm) / 100.0
        let headPt: PoseKeypoint? = {
            if let ht = headTop, ht.confidence >= 0.35 { return ht }
            if coco17.count == 17, coco17[0].confidence >= 0.45, coco17[5].confidence >= 0.45, coco17[6].confidence >= 0.45 {
                let midShY = (coco17[5].y + coco17[6].y) * 0.5
                let estTopY = coco17[0].y - 0.55 * max(midShY - coco17[0].y, 10.0)
                return PoseKeypoint(x: coco17[0].x, y: max(2.0, estTopY), confidence: coco17[0].confidence)
            }
            return nil
        }()

        if hasFullBody, still, let head = headPt {
            let rHead = Self.ray(u: head.x, v: head.y, K: K)
            // Prefer BigToe/Heel midpoint, else Ankle midpoint
            let footPts: [(PoseKeypoint, Double)] = {
                var pts: [(PoseKeypoint, Double)] = []
                if let f = feet {
                    if f.leftHeel.confidence >= 0.35 { pts.append((f.leftHeel, smpl.heelHeightCm / 100.0)) }
                    if f.rightHeel.confidence >= 0.35 { pts.append((f.rightHeel, smpl.heelHeightCm / 100.0)) }
                }
                if pts.isEmpty {
                    pts.append((coco17[15], smpl.ankleHeightCm / 100.0))
                    pts.append((coco17[16], smpl.ankleHeightCm / 100.0))
                }
                return pts
            }()
            if !footPts.isEmpty {
                let avgX = footPts.map(\.0.x).reduce(0, +) / Double(footPts.count)
                let avgY = footPts.map(\.0.y).reduce(0, +) / Double(footPts.count)
                let avgH = footPts.map(\.1).reduce(0, +) / Double(footPts.count)
                let rFoot = Self.ray(u: avgX, v: avgY, K: K)
                sampleHCamM = Self.solveAutoHCamM(footRay: rFoot, headRay: rHead, nUp: basis.nUp,
                                                  deltaHM: totalHM - avgH, footHeightM: avgH)
            }
        }

        let liveHCamM = sampleHCamM ?? (hCamSamples.isEmpty ? 1.05 : Self.median(hCamSamples))
        var liveOrigin = SIMD3<Double>(0, 0, 2.2)
        if hasFullBody {
            var solePts: [SIMD3<Double>] = []
            if let f = feet {
                for (kp, hM) in [(f.leftBigToe, smpl.bigToeHeightCm / 100.0),
                                 (f.rightBigToe, smpl.bigToeHeightCm / 100.0),
                                 (f.leftHeel, smpl.heelHeightCm / 100.0),
                                 (f.rightHeel, smpl.heelHeightCm / 100.0)] where kp.confidence >= 0.35 {
                    if let p = Self.intersectHorizontalPlane(ray: Self.ray(u: kp.x, v: kp.y, K: K),
                                                             nUp: basis.nUp, hCamM: liveHCamM, planeHeightM: hM) {
                        solePts.append(p - hM * basis.nUp)
                    }
                }
            }
            if solePts.isEmpty {
                for idx in [15, 16] {
                    let hM = smpl.ankleHeightCm / 100.0
                    if let p = Self.intersectHorizontalPlane(ray: Self.ray(u: coco17[idx].x, v: coco17[idx].y, K: K),
                                                             nUp: basis.nUp, hCamM: liveHCamM, planeHeightM: hM) {
                        solePts.append(p - hM * basis.nUp)
                    }
                }
            }
            if !solePts.isEmpty {
                liveOrigin = solePts.reduce(SIMD3<Double>.zero, +) / Double(solePts.count)
            }
        }

        // Only accumulate lock samples when user is upright, framed, and still
        let kneeL = coco17.count == 17 ? Self.angle2D(coco17[11], coco17[13], coco17[15]) : 0
        let kneeR = coco17.count == 17 ? Self.angle2D(coco17[12], coco17[14], coco17[16]) : 0
        let upright = hasFullBody && still && min(kneeL, kneeR) >= 145.0
        if upright, let hSample = sampleHCamM {
            hCamSamples.append(hSample)
            pitchSamples.append(basis.pitchDeg)
            rollSamples.append(basis.rollDeg)
            originSamplesCamM.append(liveOrigin)

            // Also ingest neutral RAW pitch sample if raw3D is already flowing
            if let raw3D, raw3D.count == 17 {
                let tmpOriginW = basis.rw * (liveOrigin * 100.0)
                let tmpState = LockedFloorState(
                    nUp: basis.nUp, fRight: basis.fRight, fFwd: basis.fFwd,
                    rw: basis.rw, rwT: basis.rw.transpose, hCamM: liveHCamM,
                    pitchDeg: basis.pitchDeg, rollDeg: basis.rollDeg,
                    originFloorCamM: liveOrigin, originWorldXZCm: SIMD2(tmpOriginW.x, tmpOriginW.z),
                    standDistM: max(1.0, liveOrigin.z), calPitchRad: 0, pitchCalibrated: false,
                    pitchSampleCount: 0, pitchStdDeg: 0, isLocked: false, lockProgress: 0
                )
                _ = tryIngestNeutralPitchSample(coco17: coco17, feet: feet, K: K, smpl: smpl, state: tmpState, raw3D: raw3D)
            }
        }

        let progress = min(1.0, Double(hCamSamples.count) / Double(targetLockFrames))
        if hCamSamples.count >= targetLockFrames {
            let medH = Self.median(hCamSamples)
            let medOrigin = SIMD3<Double>(
                Self.median(originSamplesCamM.map(\.x)),
                Self.median(originSamplesCamM.map(\.y)),
                Self.median(originSamplesCamM.map(\.z))
            )
            // Project origin strictly onto y=0 floor plane
            let origY = simd_dot(basis.nUp, medOrigin) + medH
            let originFloor = medOrigin - origY * basis.nUp
            let originW = basis.rw * (originFloor * 100.0)

            let pitchReady = rawPitchBiasDegSamples.count >= 5
            let pitchStd = pitchReady ? Self.stdDev(rawPitchBiasDegSamples) : 99.0
            let calDeg = (pitchReady && pitchStd <= 2.5)
                ? max(0.0, min(16.0, Self.median(rawPitchBiasDegSamples)))
                : 0.0

            let state = LockedFloorState(
                nUp: basis.nUp, fRight: basis.fRight, fFwd: basis.fFwd,
                rw: basis.rw, rwT: basis.rw.transpose, hCamM: medH,
                pitchDeg: Self.median(pitchSamples), rollDeg: Self.median(rollSamples),
                originFloorCamM: originFloor,
                originWorldXZCm: SIMD2(originW.x, originW.z),
                standDistM: max(1.0, simd_dot(originFloor, basis.fFwd)),
                calPitchRad: calDeg * .pi / 180.0,
                pitchCalibrated: pitchReady,
                pitchSampleCount: rawPitchBiasDegSamples.count,
                pitchStdDeg: pitchStd,
                isLocked: true, lockProgress: 1.0
            )
            lockedState = state
            lockedGravity = gravity
            return state
        }

        let liveOriginW = basis.rw * (liveOrigin * 100.0)
        return LockedFloorState(
            nUp: basis.nUp, fRight: basis.fRight, fFwd: basis.fFwd,
            rw: basis.rw, rwT: basis.rw.transpose, hCamM: liveHCamM,
            pitchDeg: basis.pitchDeg, rollDeg: basis.rollDeg,
            originFloorCamM: liveOrigin,
            originWorldXZCm: SIMD2(liveOriginW.x, liveOriginW.z),
            standDistM: max(1.0, liveOrigin.z),
            calPitchRad: 0, pitchCalibrated: false, pitchSampleCount: rawPitchBiasDegSamples.count,
            pitchStdDeg: 0, isLocked: false, lockProgress: progress
        )
    }

    /// Guarantee floor lock when STEP 01's 1.8s hold finishes so STEP 01 never deadlocks on baggy clothes / slight sway.
    func forceLockIfNeeded(currentFloor: LockedFloorState, gravity: SIMD3<Double>?) -> LockedFloorState {
        if let locked = lockedState { return locked }
        let medH = hCamSamples.isEmpty ? max(0.35, min(2.20, currentFloor.hCamM)) : Self.median(hCamSamples)
        let medOrigin: SIMD3<Double>
        if !originSamplesCamM.isEmpty {
            medOrigin = SIMD3<Double>(
                Self.median(originSamplesCamM.map(\.x)),
                Self.median(originSamplesCamM.map(\.y)),
                Self.median(originSamplesCamM.map(\.z))
            )
        } else {
            medOrigin = currentFloor.originFloorCamM
        }
        let origY = simd_dot(currentFloor.nUp, medOrigin) + medH
        let originFloor = medOrigin - origY * currentFloor.nUp
        let originW = currentFloor.rw * (originFloor * 100.0)

        let pitchReady = rawPitchBiasDegSamples.count >= 5
        let pitchStd = pitchReady ? Self.stdDev(rawPitchBiasDegSamples) : 99.0
        let calDeg = (pitchReady && pitchStd <= 2.5)
            ? max(0.0, min(16.0, Self.median(rawPitchBiasDegSamples)))
            : 0.0

        let state = LockedFloorState(
            nUp: currentFloor.nUp, fRight: currentFloor.fRight, fFwd: currentFloor.fFwd,
            rw: currentFloor.rw, rwT: currentFloor.rwT, hCamM: medH,
            pitchDeg: pitchSamples.isEmpty ? currentFloor.pitchDeg : Self.median(pitchSamples),
            rollDeg: rollSamples.isEmpty ? currentFloor.rollDeg : Self.median(rollSamples),
            originFloorCamM: originFloor,
            originWorldXZCm: SIMD2(originW.x, originW.z),
            standDistM: max(1.0, simd_dot(originFloor, currentFloor.fFwd)),
            calPitchRad: calDeg * .pi / 180.0,
            pitchCalibrated: pitchReady,
            pitchSampleCount: rawPitchBiasDegSamples.count,
            pitchStdDeg: pitchStd,
            isLocked: true, lockProgress: 1.0
        )
        lockedState = state
        lockedGravity = gravity
        return state
    }

    /// Strict Q2 neutral standing gate: uses ONLY 2D pixels + locked floor (NEVER RAW 3D)
    /// so a user's real forward lean during setup is NEVER confused with MotionAGFormer pitch bias!
    private func tryIngestNeutralPitchSample(
        coco17: [PoseKeypoint],
        feet: FootKeypoints?,
        K: CalibrationStore.Intrinsics,
        smpl: Step31SMPLProfile,
        state: LockedFloorState,
        raw3D: [SIMD3<Double>]
    ) -> Bool {
        guard coco17.count == 17 else { return false }
        // 1. High confidence on full body
        let req = [5, 6, 11, 12, 13, 14, 15, 16]
        guard req.allSatisfy({ coco17[$0].confidence >= 0.70 }) else { return false }

        // 2. 2D upright alignment (rejects real forward lean!)
        let midSh = SIMD2((coco17[5].x + coco17[6].x) * 0.5, (coco17[5].y + coco17[6].y) * 0.5)
        let midHip = SIMD2((coco17[11].x + coco17[12].x) * 0.5, (coco17[11].y + coco17[12].y) * 0.5)
        let midAnk = SIMD2((coco17[15].x + coco17[16].x) * 0.5, (coco17[15].y + coco17[16].y) * 0.5)
        let bodyHPx = max(midAnk.y - midSh.y, 1.0)
        guard abs(midSh.x - midHip.x) / bodyHPx <= 0.065,
              abs(midSh.x - midAnk.x) / bodyHPx <= 0.075 else { return false }

        // 3. 2D knee straightness
        let kL = Self.angle2D(coco17[11], coco17[13], coco17[15])
        let kR = Self.angle2D(coco17[12], coco17[14], coco17[16])
        guard min(kL, kR) >= 162.0 else { return false }

        // 4. Stillness
        if let prev = prevCoco17, prev.count == 17 {
            let pSh = SIMD2((prev[5].x + prev[6].x) * 0.5, (prev[5].y + prev[6].y) * 0.5)
            let pHip = SIMD2((prev[11].x + prev[12].x) * 0.5, (prev[11].y + prev[12].y) * 0.5)
            guard max(simd_length(midSh - pSh), simd_length(midHip - pHip)) <= 5.0 else { return false }
        }

        // 5. Metric upright span_ratio >= 0.94 from locked floor + 2D shoulder ray
        let rSh = Self.ray(u: midSh.x, v: midSh.y, K: K)
        guard rSh.z > 0.2 else { return false }
        let thEst = (state.originFloorCamM.z / rSh.z) * rSh
        let thYCm = (simd_dot(state.nUp, thEst) + state.hCamM) * 100.0
        let spanRatio = (thYCm - smpl.ankleHeightCm) / max(smpl.fullChainHeightCm, 1.0)
        guard spanRatio >= 0.94 else { return false }

        // Measure RAW 3D ankle->thorax pitch tilt in world frame (H36M: 3=RAnk, 6=LAnk, 8=Thorax)
        let pwAnk = state.rw * (0.5 * (raw3D[3] + raw3D[6]))
        let pwTh = state.rw * raw3D[8]
        let v = pwTh - pwAnk
        guard v.y > 1e-4 else { return false }
        let tiltDeg = atan2(-v.z, v.y) * 180.0 / .pi
        guard tiltDeg.isFinite, tiltDeg > -5.0, tiltDeg < 22.0 else { return false }
        rawPitchBiasDegSamples.append(tiltDeg)
        return true
    }
}

// MARK: - Halpe-26 4-Point Rigid Foot Tracker + Temporal Anchor + Heel Lift

struct RigidFootResult {
    let ankleCamM: SIMD3<Double>
    let heelCamM: SIMD3<Double>
    let bigToeCamM: SIMD3<Double>
    let soleCenterCamM: SIMD3<Double>
    let yawRad: Double              // Foot forward yaw in floor (fRight, fFwd) plane
    let heelLiftCm: Double          // Standing-baseline-relative vertical heel lift (cm)
    let confidence: Double
    let reprojPx: Double
}

final class RigidFootTracker {
    private struct SideState {
        var x: Double = 0           // Floor world X (m)
        var z: Double = 2.0         // Floor world Z (m)
        var yaw: Double = 0         // Foot yaw in floor XZ plane (rad)
        var anchorCamM: SIMD3<Double>?
        var anchorToePx: SIMD2<Double>?
        var anchorCount: Int = 0
        // Locked-Z standing heel baseline (prevents 4pt rigid fitter from absorbing real heel lift into fake +z!)
        var baseHeelZSamples: [Double] = []
        var baseHeelCmSamples: [Double] = []
        var baseHeelYSamples: [Double] = []
        var baseToeYSamples: [Double] = []
    }

    private var leftState = SideState()
    private var rightState = SideState()

    func reset() {
        leftState = SideState()
        rightState = SideState()
    }

    func resetHeelBaseline() {
        leftState.baseHeelZSamples.removeAll()
        leftState.baseHeelCmSamples.removeAll()
        leftState.baseHeelYSamples.removeAll()
        leftState.baseToeYSamples.removeAll()
        rightState.baseHeelZSamples.removeAll()
        rightState.baseHeelCmSamples.removeAll()
        rightState.baseHeelYSamples.removeAll()
        rightState.baseToeYSamples.removeAll()
    }

    private static func med(_ arr: [Double]) -> Double {
        guard !arr.isEmpty else { return 0 }
        let s = arr.sorted()
        let m = s.count / 2
        return s.count % 2 == 1 ? s[m] : 0.5 * (s[m - 1] + s[m])
    }

    func update(
        coco17: [PoseKeypoint],
        feet: FootKeypoints?,
        K: CalibrationStore.Intrinsics,
        floor: LockedFloorState,
        smpl: Step31SMPLProfile,
        canSampleHeelBaseline: Bool = false
    ) -> (left: RigidFootResult?, right: RigidFootResult?) {
        guard coco17.count == 17 else { return (nil, nil) }
        let resL = fitSide(
            isLeft: true,
            ankle: coco17[15],
            heel: feet?.leftHeel,
            bigToe: feet?.leftBigToe,
            smallToe: feet?.leftSmallToe,
            K: K, floor: floor, smpl: smpl,
            canSampleHeelBaseline: canSampleHeelBaseline,
            state: &leftState
        )
        let resR = fitSide(
            isLeft: false,
            ankle: coco17[16],
            heel: feet?.rightHeel,
            bigToe: feet?.rightBigToe,
            smallToe: feet?.rightSmallToe,
            K: K, floor: floor, smpl: smpl,
            canSampleHeelBaseline: canSampleHeelBaseline,
            state: &rightState
        )
        return (resL, resR)
    }

    private func fitSide(
        isLeft: Bool,
        ankle: PoseKeypoint,
        heel: PoseKeypoint?,
        bigToe: PoseKeypoint?,
        smallToe: PoseKeypoint?,
        K: CalibrationStore.Intrinsics,
        floor: LockedFloorState,
        smpl: Step31SMPLProfile,
        canSampleHeelBaseline: Bool,
        state: inout SideState
    ) -> RigidFootResult? {
        let hM = smpl.heightCm / 100.0
        let shoeM = smpl.shoeCm / 100.0
        let dAnkM = Step31SMPLProfile.ankleRatio * hM + shoeM
        let dHeelM = Step31SMPLProfile.heelRatio * hM + shoeM
        let dBigM = Step31SMPLProfile.bigToeRatio * hM + shoeM
        let dSmallM = Step31SMPLProfile.smallToeRatio * hM + shoeM
        let hScale = hM / 1.76
        let latSign: Double = isLeft ? -1.0 : 1.0

        // Rigid foot local template in meters matching verified Python Step 3.1: (forward, lateral, heightAboveFloor)
        struct FootLandmark {
            let kp: PoseKeypoint
            let fwd: Double
            let lat: Double
            let y: Double
            let baseWeight: Double
        }

        var obs: [FootLandmark] = []
        if ankle.confidence >= 0.25 {
            obs.append(.init(kp: ankle, fwd: 0.0, lat: 0.0, y: dAnkM, baseWeight: 0.55))
        }
        if let heel, heel.confidence >= 0.25 {
            obs.append(.init(kp: heel, fwd: -0.055 * hScale, lat: 0.0, y: dHeelM, baseWeight: 0.90))
        }
        if let bigToe, bigToe.confidence >= 0.25 {
            obs.append(.init(kp: bigToe, fwd: 0.155 * hScale, lat: -0.024 * latSign, y: dBigM, baseWeight: 1.15))
        }
        if let smallToe, smallToe.confidence >= 0.25 {
            obs.append(.init(kp: smallToe, fwd: 0.130 * hScale, lat: 0.048 * latSign, y: dSmallM, baseWeight: 0.85))
        }
        guard obs.count >= 2 else { return nil }

        // Initialize from previous state or ray-plane intersection of highest-weight landmark
        var x = state.x, z = state.z, yaw = state.yaw
        if state.anchorCamM == nil {
            let seed = obs.max(by: { $0.kp.confidence * $0.baseWeight < $1.kp.confidence * $1.baseWeight })!
            if let pCam = LockedFloorCalibrator.intersectHorizontalPlane(
                ray: LockedFloorCalibrator.ray(u: seed.kp.x, v: seed.kp.y, K: K),
                nUp: floor.nUp, hCamM: floor.hCamM, planeHeightM: seed.y
            ) {
                let pw = floor.rw * pCam
                x = pw.x
                z = pw.z
                yaw = -.pi / 2.0  // default facing toward camera (-Z world)
                // Estimate initial yaw from heel -> bigToe if both present
                if let heel, let bigToe, heel.confidence >= 0.35, bigToe.confidence >= 0.35,
                   let ph = LockedFloorCalibrator.intersectHorizontalPlane(ray: LockedFloorCalibrator.ray(u: heel.x, v: heel.y, K: K), nUp: floor.nUp, hCamM: floor.hCamM, planeHeightM: dHeelM),
                   let pt = LockedFloorCalibrator.intersectHorizontalPlane(ray: LockedFloorCalibrator.ray(u: bigToe.x, v: bigToe.y, K: K), nUp: floor.nUp, hCamM: floor.hCamM, planeHeightM: dBigM) {
                    let d = floor.rw * (pt - ph)
                    if hypot(d.x, d.z) > 0.04 {
                        yaw = atan2(d.z, d.x)
                    }
                }
            } else {
                return nil
            }
        }

        // Helper: floor-frame (x, z, yaw) + local (fwd, lat, y) -> camera meters
        let rwT = floor.rwT
        func toCamM(_ x0: Double, _ z0: Double, _ yaw0: Double, _ fwd: Double, _ lat: Double, _ y: Double) -> SIMD3<Double> {
            let cy = cos(yaw0), sy = sin(yaw0)
            // forward = (cy, 0, sy), right-lateral = (-sy, 0, cy)
            let wx = x0 + fwd * cy - lat * sy
            let wz = z0 + fwd * sy + lat * cy
            let wy = y - floor.hCamM
            return rwT * SIMD3<Double>(wx, wy, wz)
        }

        // 8-iteration damped Gauss-Newton on (x, z, yaw)
        let fx = max(K.fx, 1.0), fy = max(K.fy, 1.0)
        for _ in 0..<8 {
            var H = simd_double3x3(0)
            var g = SIMD3<Double>.zero
            let epsPos = 1e-4, epsYaw = 1e-3
            for lm in obs {
                let p = toCamM(x, z, yaw, lm.fwd, lm.lat, lm.y)
                guard p.z > 0.25 else { continue }
                let u = K.cx + fx * (p.x / p.z)
                let v = K.cy + fy * (p.y / p.z)
                let ru = u - lm.kp.x, rv = v - lm.kp.y
                let err = hypot(ru, rv)
                // Huber robust weight (protects against baggy sweatpants ankle drop!)
                let huber = err > 12.0 ? (12.0 / err) : 1.0
                let w = lm.baseWeight * lm.kp.confidence * huber

                // Numerical Jacobian (3 params -> ultra-fast, 3 evals)
                let px = toCamM(x + epsPos, z, yaw, lm.fwd, lm.lat, lm.y)
                let pz = toCamM(x, z + epsPos, yaw, lm.fwd, lm.lat, lm.y)
                let py = toCamM(x, z, yaw + epsYaw, lm.fwd, lm.lat, lm.y)

                let ju = SIMD3<Double>(
                    (K.cx + fx * (px.x / px.z) - u) / epsPos,
                    (K.cx + fx * (pz.x / pz.z) - u) / epsPos,
                    (K.cx + fx * (py.x / py.z) - u) / epsYaw
                )
                let jv = SIMD3<Double>(
                    (K.cy + fy * (px.y / px.z) - v) / epsPos,
                    (K.cy + fy * (pz.y / pz.z) - v) / epsPos,
                    (K.cy + fy * (py.y / py.z) - v) / epsYaw
                )

                // Accumulate H += w * (ju*ju^T + jv*jv^T), g += w * (ru*ju + rv*jv)
                H[0] += w * (ju.x * ju + jv.x * jv)
                H[1] += w * (ju.y * ju + jv.y * jv)
                H[2] += w * (ju.z * ju + jv.z * jv)
                g += w * (ru * ju + rv * jv)
            }
            // Light Levenberg-Marquardt damping matching Python diag([1e-3, 1e-3, 1e-2])
            H[0][0] += 1e-3; H[1][1] += 1e-3; H[2][2] += 1e-2

            let det = H.determinant
            guard abs(det) > 1e-10 else { break }
            let delta = -(H.inverse * g)
            guard delta.x.isFinite, delta.y.isFinite, delta.z.isFinite else { break }
            x += max(-0.15, min(0.15, delta.x))
            z += max(-0.15, min(0.15, delta.y))
            yaw += max(-0.35, min(0.35, delta.z))
            if simd_length(delta) < 1e-4 { break }
        }

        // Compute reprojection error
        var errSum = 0.0
        for lm in obs {
            let p = toCamM(x, z, yaw, lm.fwd, lm.lat, lm.y)
            if p.z > 0.25 {
                errSum += hypot(K.cx + fx * (p.x / p.z) - lm.kp.x, K.cy + fy * (p.y / p.z) - lm.kp.y)
            }
        }
        let meanRep = errSum / Double(obs.count)

        let fittedAnkCamM = toCamM(x, z, yaw, 0, 0, dAnkM)
        let fittedHeelCamM = toCamM(x, z, yaw, -0.055 * hScale, 0, dHeelM)
        let fittedToeCamM = toCamM(x, z, yaw, 0.155 * hScale, -0.024 * latSign, dBigM)
        let soleCenterCamM = toCamM(x, z, yaw, 0.025 * hScale, 0, 0.0)

        // Temporal Foot Anchor (L_skate): unlock if BigToe moves > 28px; preserve real vertical heel lift!
        // IMPORTANT: if the user repositions their foot (> 28px), ALSO clear the locked-Z heel baseline
        // so standing depth from the old foot spot never fabricates fake heel lift at the new spot!
        let refPx: SIMD2<Double> = {
            if let bt = bigToe, bt.confidence >= 0.35 { return SIMD2(bt.x, bt.y) }
            if let hl = heel, hl.confidence >= 0.35 { return SIMD2(hl.x, hl.y) }
            return SIMD2(ankle.x, ankle.y)
        }()
        let footRelocated: Bool = {
            guard let prevPx = state.anchorToePx else { return false }
            return simd_length(refPx - prevPx) > 28.0
        }()
        if footRelocated {
            state.baseHeelZSamples.removeAll()
            state.baseHeelCmSamples.removeAll()
            state.baseHeelYSamples.removeAll()
            state.baseToeYSamples.removeAll()
        }

        // Locked-Z real Heel Lift measurement: locks standing heel Z while upright so 4pt rigid fitting
        // CANNOT absorb real heel lift into fake +z depth, AND requires >= 22px visible heel rise vs planted big toe!
        var heelLiftCm = 0.0
        if let heel, let bigToe, heel.confidence >= 0.45, bigToe.confidence >= 0.45 {
            let rHeel = LockedFloorCalibrator.ray(u: heel.x, v: heel.y, K: K)
            if rHeel.z > 0.2 {
                if canSampleHeelBaseline {
                    let zSample = max(fittedHeelCamM.z, 0.5)
                    let pRay = (zSample / rHeel.z) * rHeel
                    let cmSample = (simd_dot(floor.nUp, pRay) + floor.hCamM) * 100.0
                    state.baseHeelZSamples.append(zSample)
                    state.baseHeelCmSamples.append(cmSample)
                    state.baseHeelYSamples.append(heel.y)
                    state.baseToeYSamples.append(bigToe.y)
                    if state.baseHeelZSamples.count > 30 {
                        state.baseHeelZSamples.removeFirst()
                        state.baseHeelCmSamples.removeFirst()
                        state.baseHeelYSamples.removeFirst()
                        state.baseToeYSamples.removeFirst()
                    }
                }
                // Require at least 8 stable standing baseline frames before measuring heel lift
                if state.baseHeelZSamples.count >= 8 {
                    let z0 = Self.med(state.baseHeelZSamples)
                    let cm0 = Self.med(state.baseHeelCmSamples)
                    let pNow = (z0 / rHeel.z) * rHeel
                    let cmNow = (simd_dot(floor.nUp, pNow) + floor.hCamM) * 100.0
                    let basePxDiff = Self.med(state.baseToeYSamples) - Self.med(state.baseHeelYSamples)
                    let pxLift = (bigToe.y - heel.y) - basePxDiff
                    // 09:38 완화(거리 비례 10~18px)를 되돌림: 실기기에서 오경보가 늘어 이전 고정값 22px로 복원.
                    if pxLift >= 22.0 {
                        heelLiftCm = max(0.0, cmNow - cm0)
                    }
                }
            }
        }

        var finalAnkCamM = fittedAnkCamM
        if let prevAnchor = state.anchorCamM, !footRelocated {
            if state.anchorCount < 20 {
                state.anchorCamM = 0.85 * prevAnchor + 0.15 * fittedAnkCamM
                state.anchorToePx = 0.85 * (state.anchorToePx ?? refPx) + 0.15 * refPx
                state.anchorCount += 1
            }
            let liftM = (max(0.0, heelLiftCm - 2.2) / 100.0) * 0.78
            finalAnkCamM = (state.anchorCamM ?? fittedAnkCamM) + liftM * floor.nUp
        } else {
            state.anchorCamM = fittedAnkCamM
            state.anchorToePx = refPx
            state.anchorCount = 1
        }

        state.x = x; state.z = z; state.yaw = yaw
        let avgConf = obs.map(\.kp.confidence).reduce(0, +) / Double(obs.count)
        return RigidFootResult(
            ankleCamM: finalAnkCamM,
            heelCamM: fittedHeelCamM,
            bigToeCamM: fittedToeCamM,
            soleCenterCamM: soleCenterCamM,
            yawRad: yaw,
            heelLiftCm: heelLiftCm,
            confidence: avgConf,
            reprojPx: meanRep
        )
    }
}

// MARK: - Causal 1-Euro Filter (3D x 17 joints)

final class OneEuro3DFilter {
    let minCutoff: Double
    let beta: Double
    let dCutoff: Double
    private var prevX: [SIMD3<Double>]?
    private var prevDX: [SIMD3<Double>]?
    private var prevTime: Double?

    init(minCutoff: Double = 4.5, beta: Double = 0.08, dCutoff: Double = 1.5) {
        self.minCutoff = minCutoff
        self.beta = beta
        self.dCutoff = dCutoff
    }

    func reset() {
        prevX = nil; prevDX = nil; prevTime = nil
    }

    private func alpha(cutoff: Double, dt: Double) -> Double {
        let tau = 1.0 / (2.0 * .pi * max(cutoff, 1e-4))
        return 1.0 / (1.0 + tau / max(dt, 1e-4))
    }

    func filter(_ x: [SIMD3<Double>], timestamp: Double) -> [SIMD3<Double>] {
        guard let px = prevX, let pdx = prevDX, let pt = prevTime, px.count == x.count else {
            prevX = x
            prevDX = Array(repeating: .zero, count: x.count)
            prevTime = timestamp
            return x
        }
        let dt = max(1.0 / 120.0, min(0.25, timestamp - pt))
        let aD = alpha(cutoff: dCutoff, dt: dt)
        var out = x
        var nextDX = pdx
        for i in 0..<x.count {
            let dx = (x[i] - px[i]) / dt
            let edx = aD * dx + (1.0 - aD) * pdx[i]
            let speed = simd_length(edx)
            let cutoff = minCutoff + beta * speed
            let a = alpha(cutoff: cutoff, dt: dt)
            out[i] = a * x[i] + (1.0 - a) * px[i]
            nextDX[i] = edx
        }
        prevX = out
        prevDX = nextDX
        prevTime = timestamp
        return out
    }
}

// MARK: - Step 3.1 Output & Biomechanics Snapshot

struct Step31PoseOutput {
    let jointsWorldCm: [SIMD3<Double>]   // 17 H36M joints in locked floor world cm (y=0 is floor)
    let jointsCamCm: [SIMD3<Double>]     // 17 H36M joints in OpenCV camera cm
    let h36mAssessment3D: [SIMD3<Double>] // Pelvis-centered camera-frame meters for FormWarningTracker
    let leftFoot: RigidFootResult?
    let rightFoot: RigidFootResult?
    let leftKneeAngleDeg: Double
    let rightKneeAngleDeg: Double
    let torsoForwardDeg: Double
    let hipHeightCm: Double
    let kneeHeightCm: Double
    let leftValgusCm: Double             // > 0 = medial knee collapse relative to real 3D ankle->toe direction
    let rightValgusCm: Double            // > 0 = medial knee collapse relative to real 3D ankle->toe direction
    let pelvisLateralShiftCm: Double     // + = toward user's left foot, - = toward user's right foot
    let leftLegConfidence: Double
    let rightLegConfidence: Double
    let hipConfidence: Double
    let uncLeftDeg: Double
    let uncRightDeg: Double
    let reprojMedianPx: Double
    let solveMs: Double
    let usedStep31: Bool
}

// MARK: - Step 3.1 Kinematic Pose Solver (+ Step 3 Fallback)

final class Step31PoseSolver {
    /// Set `false` to fall back cleanly to frozen Step 3 baseline.
    var useStep31: Bool = true

    private let euro = OneEuro3DFilter(minCutoff: 4.5, beta: 0.08, dCutoff: 1.5)
    private var prevCamCm: [SIMD3<Double>]?
    private var baseShiftSamples: [Double] = []
    private var baseShift2DSamples: [Double] = []

    func reset() {
        euro.reset()
        prevCamCm = nil
        baseShiftSamples.removeAll()
        baseShift2DSamples.removeAll()
    }

    func resetShiftBaseline() {
        baseShiftSamples.removeAll()
        baseShift2DSamples.removeAll()
    }

    static func unit(_ v: SIMD3<Double>) -> SIMD3<Double> {
        let n = simd_length(v)
        return n > 1e-8 ? (v / n) : SIMD3<Double>(0, 0, 1)
    }

    static func angle3D(_ a: SIMD3<Double>, _ b: SIMD3<Double>, _ c: SIMD3<Double>) -> Double {
        let v1 = a - b, v2 = c - b
        let d = simd_length(v1) * simd_length(v2)
        guard d > 1e-8 else { return 180.0 }
        return acos(max(-1.0, min(1.0, simd_dot(v1, v2) / d))) * 180.0 / .pi
    }

    private static func raySphereKneeSeed(
        ray r: SIMD3<Double>,
        ankle: SIMD3<Double>,
        shin: Double,
        prior: SIMD3<Double>
    ) -> SIMD3<Double> {
        let b = -2.0 * simd_dot(r, ankle)
        let c = simd_dot(ankle, ankle) - shin * shin
        let disc = b * b - 4.0 * c
        if disc >= 0 {
            let sd = sqrt(disc)
            let t1 = (-b - sd) * 0.5, t2 = (-b + sd) * 0.5
            var best: SIMD3<Double>?
            var bestD = Double.infinity
            for t in [t1, t2] where t > 40.0 {
                let cand = t * r
                let d = simd_length(cand - prior)
                if d < bestD { bestD = d; best = cand }
            }
            if let best { return best }
        }
        let depth = max(40.0, simd_dot(prior, r))
        let p = depth * r
        let dir = p - ankle
        let dn = simd_length(dir)
        return dn > 1e-4 ? ankle + (shin / dn) * dir : prior
    }

    /// Exact Two-Sphere Knee Solver v3 (matches verified Python Step 3.1 exactly)
    private static func twoSphereKneeSolveV3(
        hip: SIMD3<Double>,
        ankle: SIMD3<Double>,
        thigh: Double,
        shin: Double,
        ray: SIMD3<Double>,
        conf: Double,
        prior: SIMD3<Double>,
        fwdCam: SIMD3<Double>
    ) -> SIMD3<Double> {
        let dVec = hip - ankle
        let d = simd_length(dVec)
        let maxD = thigh + shin - 0.35
        let minD = abs(thigh - shin) + 1.0
        guard d > 1e-4, d > minD else { return prior }
        let axis = dVec / d

        var e1 = fwdCam - simd_dot(fwdCam, axis) * axis
        if simd_length(e1) < 1e-4 {
            let ref = abs(axis.x) < 0.8 ? SIMD3<Double>(1, 0, 0) : SIMD3<Double>(0, 1, 0)
            e1 = ref - simd_dot(ref, axis) * axis
        }
        e1 = unit(e1)

        if d >= maxD {
            let frac = shin / (shin + thigh)
            return ankle + (frac * d) * axis + 0.7 * e1
        }

        let a = (shin * shin - thigh * thigh + d * d) / (2.0 * d)
        let radSq = shin * shin - a * a
        guard radSq > 1e-4 else { return ankle + a * axis + 0.5 * e1 }
        let rad = sqrt(radSq)
        let center = ankle + a * axis
        let e2 = unit(simd_cross(axis, e1))

        let rayValid = conf >= 0.25 && simd_length(ray) > 0.5
        var bestK = prior
        var bestCost = Double.infinity
        let lo = -0.18 * Double.pi
        let step = (0.36 * Double.pi) / 24.0
        for k in 0...24 {
            let phi = lo + Double(k) * step
            let cand = center + rad * (cos(phi) * e1 + sin(phi) * e2)
            let rayErr2: Double
            if rayValid {
                let proj = simd_dot(cand, ray) * ray
                rayErr2 = simd_length_squared(cand - proj)
            } else {
                rayErr2 = 0.0
            }
            let priorErr2 = simd_length_squared(cand - prior)
            let s = sin(phi)
            let cost = (1.8 * conf) * rayErr2 + 0.08 * priorErr2 + (s * s) * 12.0
            if cost < bestCost {
                bestCost = cost
                bestK = cand
            }
        }
        return bestK
    }

    static func coco17ToH36M2D(_ coco17: [PoseKeypoint], headTop: PoseKeypoint?) -> [PoseKeypoint] {
        func mid(_ a: PoseKeypoint, _ b: PoseKeypoint) -> PoseKeypoint {
            PoseKeypoint(x: 0.5 * (a.x + b.x), y: 0.5 * (a.y + b.y), confidence: min(a.confidence, b.confidence))
        }
        let pel = mid(coco17[11], coco17[12])
        let thx = mid(coco17[5], coco17[6])
        let spine = mid(pel, thx)
        let neck = thx
        let head = (headTop != nil && headTop!.confidence >= 0.45) ? headTop! : coco17[0]
        return [
            pel,        // 0 Pelvis
            coco17[12], // 1 R Hip
            coco17[14], // 2 R Knee
            coco17[16], // 3 R Ankle
            coco17[11], // 4 L Hip
            coco17[13], // 5 L Knee
            coco17[15], // 6 L Ankle
            spine,      // 7 Spine (synthetic midpoint)
            thx,        // 8 Thorax
            neck,       // 9 Neck
            head,       // 10 Head
            coco17[5],  // 11 L Shoulder
            coco17[7],  // 12 L Elbow
            coco17[9],  // 13 L Wrist
            coco17[6],  // 14 R Shoulder
            coco17[8],  // 15 R Elbow
            coco17[10], // 16 R Wrist
        ]
    }

    func solve(
        raw3D: [SIMD3<Double>],
        coco17: [PoseKeypoint],
        headTop: PoseKeypoint?,
        leftFoot: RigidFootResult?,
        rightFoot: RigidFootResult?,
        K: CalibrationStore.Intrinsics,
        floor: LockedFloorState,
        smpl: Step31SMPLProfile,
        timestamp: Double
    ) -> Step31PoseOutput {
        let t0 = CFAbsoluteTimeGetCurrent()
        let h36m2d = Self.coco17ToH36M2D(coco17, headTop: headTop)

        // 1. Convert RAW 3D to locked floor world frame & apply dynamic pitch debiasing ONLY on RAW prior (Step 3.1)
        var pw = raw3D.map { floor.rw * $0 }
        if useStep31, abs(floor.calPitchRad) > 1e-4 {
            let cp = cos(floor.calPitchRad), sp = sin(floor.calPitchRad)
            for i in 0..<17 {
                let v = pw[i]
                pw[i] = SIMD3<Double>(v.x, cp * v.y - sp * v.z, sp * v.y + cp * v.z)
            }
        }
        // Metric scale RAW prior to user's SMPL leg lengths
        var ratios: [Double] = []
        for (a, b, Lr) in [(1, 2, smpl.thighCm), (4, 5, smpl.thighCm), (2, 3, smpl.shinCm), (5, 6, smpl.shinCm)] {
            let lp = simd_length(pw[b] - pw[a])
            if lp > 1e-4 { ratios.append(Lr / lp) }
        }
        let scale = ratios.isEmpty ? 100.0 : ratios.sorted()[ratios.count / 2]
        var pwCm = pw.map { $0 * scale }
        let minAnkY = min(pwCm[3].y, pwCm[6].y)
        let dAnkleCm = smpl.ankleHeightCm
        for i in 0..<17 { pwCm[i].y += (dAnkleCm - minAnkY) }

        let pCamRel = pwCm.map { floor.rwT * $0 }

        // Anchor to 4-pt rigid feet (when 4-pt rigid foot succeeded, anchor confidence is 1.0 matching Python Step 3.1)
        let anchorR = rightFoot.map { $0.ankleCamM * 100.0 }
        let anchorL = leftFoot.map { $0.ankleCamM * 100.0 }
        let cR = rightFoot != nil ? 1.0 : 0.0
        let cL = leftFoot != nil ? 1.0 : 0.0

        var shifts: [SIMD3<Double>] = []
        if let anchorR, cR > 0.2 { shifts.append(anchorR - pCamRel[3]) }
        if let anchorL, cL > 0.2 { shifts.append(anchorL - pCamRel[6]) }
        let t0Cm: SIMD3<Double>
        if !shifts.isEmpty {
            t0Cm = shifts.reduce(.zero, +) / Double(shifts.count)
        } else {
            let r0 = LockedFloorCalibrator.ray(u: h36m2d[0].x, v: h36m2d[0].y, K: K)
            t0Cm = ((floor.standDistM * 100.0) / max(r0.z, 0.2)) * r0 - pCamRel[0]
        }

        var P = pCamRel.map { $0 + t0Cm }
        let pPrior = P

        var rays = Array(repeating: SIMD3<Double>.zero, count: 17)
        var confs = Array(repeating: 0.0, count: 17)
        for j in 0..<17 {
            confs[j] = h36m2d[j].confidence
            if confs[j] >= 0.25 {
                rays[j] = LockedFloorCalibrator.ray(u: h36m2d[j].x, v: h36m2d[j].y, K: K)
            }
        }

        let nUp = floor.nUp
        let hCamCm = floor.hCamM * 100.0
        let shin = smpl.shinCm, thigh = smpl.thighCm

        // Stance lateral and forward directions in camera frame
        var stanceLatCam: SIMD3<Double>?
        if let anchorR, let anchorL {
            let vRL = anchorL - anchorR
            let vRLH = vRL - simd_dot(vRL, nUp) * nUp
            if simd_length(vRLH) > 10.0 { stanceLatCam = Self.unit(vRLH) }
        }
        var bodyFwdCam = SIMD3<Double>(0, 0, -1)
        if let lat = stanceLatCam {
            bodyFwdCam = Self.unit(simd_cross(nUp, lat))
            if let yawR = rightFoot?.yawRad {
                let fR = Self.unit(floor.rwT * SIMD3<Double>(cos(yawR), 0, sin(yawR)))
                if simd_dot(bodyFwdCam, fR) < 0 { bodyFwdCam = -bodyFwdCam }
            } else if simd_dot(bodyFwdCam, SIMD3<Double>(0, 0, -1)) < 0 {
                bodyFwdCam = -bodyFwdCam
            }
        }
        let fwdRCam = Self.unit(bodyFwdCam - 0.22 * (stanceLatCam ?? .zero))
        let fwdLCam = Self.unit(bodyFwdCam + 0.22 * (stanceLatCam ?? .zero))

        // Ray-sphere knee seeds
        if let anchorR, cR > 0.35, confs[2] >= 0.35 {
            P[3] = anchorR
            let kp = prevCamCm?[2] ?? pPrior[2]
            P[2] = Self.raySphereKneeSeed(ray: rays[2], ankle: anchorR, shin: shin, prior: 0.55 * pPrior[2] + 0.45 * kp)
        }
        if let anchorL, cL > 0.35, confs[5] >= 0.35 {
            P[6] = anchorL
            let kp = prevCamCm?[5] ?? pPrior[5]
            P[5] = Self.raySphereKneeSeed(ray: rays[5], ankle: anchorL, shin: shin, prior: 0.55 * pPrior[5] + 0.45 * kp)
        }

        let torsoLen = smpl.torsoLenCm
        let neckLen = smpl.neckLenCm
        let headLen = smpl.headLenCm
        let fullChainH = smpl.fullChainHeightCm

        // Upright factor (92% rule from 2D shoulder ray + locked floor)
        var uprightFactor = 0.0
        if let anchorR, let anchorL, confs[8] >= 0.45, rays[8].z > 0.2 {
            let midAnkZ = 0.5 * (anchorR.z + anchorL.z)
            let thEst = (midAnkZ / rays[8].z) * rays[8]
            let thY = simd_dot(nUp, thEst) + hCamCm
            let ankY = 0.5 * (simd_dot(nUp, anchorR) + simd_dot(nUp, anchorL)) + hCamCm
            let spanRatio = (thY - ankY) / max(fullChainH, 1.0)
            uprightFactor = max(0.0, min(1.0, (spanRatio - 0.92) / 0.06))
        }

        // Bone constraints
        var boneSpecs: [(Int, Int, Double, Double, Double)] = [
            (3, 2, shin, cR > 0.5 ? 0.02 : 0.5, cR > 0.5 ? 0.98 : 0.5),
            (6, 5, shin, cL > 0.5 ? 0.02 : 0.5, cL > 0.5 ? 0.98 : 0.5),
            (2, 1, thigh, 0.45, 0.55),
            (5, 4, thigh, 0.45, 0.55),
            (0, 1, smpl.hipWidthCm * 0.5, 0.5, 0.5),
            (0, 4, smpl.hipWidthCm * 0.5, 0.5, 0.5),
            (1, 4, smpl.hipWidthCm, 0.5, 0.5),
            (0, 7, torsoLen * 0.5, 0.4, 0.6),
            (7, 8, torsoLen * 0.5, 0.5, 0.5),
        ]
        if useStep31 {
            boneSpecs.append((0, 8, torsoLen, 0.65, 0.35))
            boneSpecs.append((0, 1, smpl.hipWidthCm * 0.5, 0.15, 0.85))
            boneSpecs.append((0, 4, smpl.hipWidthCm * 0.5, 0.15, 0.85))
        }
        boneSpecs.append(contentsOf: [
            (8, 9, neckLen, 0.4, 0.6),
            (9, 10, headLen, 0.4, 0.6),
            (8, 11, smpl.shoulderWidthCm * 0.5, 0.4, 0.6),
            (8, 14, smpl.shoulderWidthCm * 0.5, 0.4, 0.6),
            (11, 14, smpl.shoulderWidthCm, 0.5, 0.5),
            (11, 12, smpl.upperArmCm, 0.35, 0.65),
            (12, 13, smpl.forearmCm, 0.35, 0.65),
            (14, 15, smpl.upperArmCm, 0.35, 0.65),
            (15, 16, smpl.forearmCm, 0.35, 0.65),
        ])

        // 18 PBD iterations
        let hipAtt = 1.0 - 0.85 * uprightFactor
        for it in 0..<18 {
            if let anchorR, cR > 0.05 { P[3] += (0.96 * cR) * (anchorR - P[3]) }
            if let anchorL, cL > 0.05 { P[6] += (0.96 * cL) * (anchorL - P[6]) }

            for j in 0..<17 {
                if useStep31 && j == 7 { continue }  // Drop synthetic Spine(7) midpoint ray!
                if (j == 3 && anchorR != nil && cR > 0.65) || (j == 6 && anchorL != nil && cL > 0.65) { continue }
                if confs[j] >= 0.30 {
                    let r = rays[j]
                    let depth = simd_dot(P[j], r)
                    if depth > 40.0 {
                        let wj = (j == 0 || j == 1 || j == 4)
                            ? (0.42 * pow(confs[j], 3) * hipAtt)
                            : (0.45 * min(1.0, confs[j]))
                        P[j] += wj * (depth * r - P[j])
                    }
                }
            }

            // Weak prior & temporal pull
            for j in 0..<17 {
                P[j] += 0.025 * (pPrior[j] - P[j])
                if let prev = prevCamCm { P[j] += 0.04 * (prev[j] - P[j]) }
            }

            // Pelvis obliquity (±2.5 cm) & yaw (±16 deg) rigid anatomical frame
            let vHip = P[4] - P[1]
            let dyHip = simd_dot(vHip, nUp)
            if abs(dyHip) > 2.5 {
                let excess = dyHip - (dyHip >= 0 ? 2.5 : -2.5)
                let cTot = max(confs[1] + confs[4], 1e-4)
                P[4] -= (confs[1] / cTot) * excess * nUp
                P[1] += (confs[4] / cTot) * excess * nUp
            }
            var uPelvisH: SIMD3<Double>?
            if let lat = stanceLatCam {
                let vh = P[4] - P[1]
                let vhH = vh - simd_dot(vh, nUp) * nUp
                let vn = simd_length(vhH)
                if vn > 10.0 {
                    let uHip = vhH / vn
                    let cosT = max(-1.0, min(1.0, simd_dot(uHip, lat)))
                    if acos(abs(cosT)) * 180.0 / .pi > 16.0 {
                        let targetLat = cosT >= 0 ? lat : -lat
                        let blended = Self.unit(0.60 * uHip + 0.40 * targetLat)
                        let midH = 0.5 * (P[1] + P[4])
                        let halfV = 0.5 * (smpl.hipWidthCm * blended + simd_dot(vh, nUp) * nUp)
                        P[1] = midH - halfV; P[4] = midH + halfV
                        uPelvisH = blended
                    } else {
                        uPelvisH = uHip
                    }
                }
            }

            // Shoulder obliquity (±6 cm) & twist (±20 deg) anatomical frame
            let vSh = P[11] - P[14]
            let dySh = simd_dot(vSh, nUp)
            if abs(dySh) > 6.0 {
                let excess = dySh - (dySh >= 0 ? 6.0 : -6.0)
                let cTot = max(confs[11] + confs[14], 1e-4)
                P[11] -= (confs[14] / cTot) * excess * nUp
                P[14] += (confs[11] / cTot) * excess * nUp
            }
            let refLat = uPelvisH ?? stanceLatCam
            if let refLat {
                let vs = P[11] - P[14]
                let vsH = vs - simd_dot(vs, nUp) * nUp
                let sn = simd_length(vsH)
                if sn > 10.0 {
                    let uSh = vsH / sn
                    let cosST = max(-1.0, min(1.0, simd_dot(uSh, refLat)))
                    if acos(abs(cosST)) * 180.0 / .pi > 20.0 {
                        let targetLat = cosST >= 0 ? refLat : -refLat
                        let blendedSh = Self.unit(0.55 * uSh + 0.45 * targetLat)
                        let midSh = 0.5 * (P[11] + P[14])
                        let halfSh = 0.5 * (smpl.shoulderWidthCm * blendedSh + simd_dot(vs, nUp) * nUp)
                        P[14] = midSh - halfSh; P[11] = midSh + halfSh
                    }
                }
                let midPt = 0.5 * (P[0] + P[8])
                let latOff = simd_dot(P[7] - midPt, refLat)
                if abs(latOff) > 4.0 {
                    P[7] -= (latOff - (latOff >= 0 ? 4.0 : -4.0)) * refLat
                }
            }

            // Bone length projections
            for (ib, jb, target, wi, wj) in boneSpecs {
                let diff = P[jb] - P[ib]
                let d = simd_length(diff)
                if d > 1e-4 {
                    let corr = ((d - target) / d) * diff
                    P[ib] += wi * corr
                    P[jb] -= wj * corr
                }
            }

            if useStep31 {
                let d0 = P[0] - 0.5 * (P[1] + P[4])
                P[1] += d0; P[4] += d0
            } else {
                P[0] = 0.5 * (P[1] + P[4])
            }
            P[8] = 0.5 * (P[11] + P[14])

            // Two-Sphere Knee Solver v3 on final iterations
            if it == 13 || it == 15 || it == 17 {
                let kPrR = 0.5 * P[2] + 0.5 * (prevCamCm?[2] ?? P[2])
                let kPrL = 0.5 * P[5] + 0.5 * (prevCamCm?[5] ?? P[5])
                P[2] = Self.twoSphereKneeSolveV3(hip: P[1], ankle: P[3], thigh: thigh, shin: shin,
                                                 ray: rays[2], conf: confs[2], prior: kPrR, fwdCam: fwdRCam)
                P[5] = Self.twoSphereKneeSolveV3(hip: P[4], ankle: P[6], thigh: thigh, shin: shin,
                                                 ray: rays[5], conf: confs[5], prior: kPrL, fwdCam: fwdLCam)
            }

            // Floor contact non-penetration
            for j in [3, 6] {
                let ya = simd_dot(nUp, P[j]) + hCamCm
                if ya < dAnkleCm - 1.0 { P[j] += ((dAnkleCm - 1.0) - ya) * nUp }
            }
        }

        // Causal One-Euro Filter + 2 final bone & two-sphere cleanup passes
        var pFilt = euro.filter(P, timestamp: timestamp)
        if anchorR != nil && cR > 0.65 { pFilt[3] = P[3] }
        if anchorL != nil && cL > 0.65 { pFilt[6] = P[6] }
        P = pFilt
        for _ in 0..<2 {
            for (ib, jb, target, wi, wj) in boneSpecs {
                let diff = P[jb] - P[ib]
                let d = simd_length(diff)
                if d > 1e-4 {
                    let corr = ((d - target) / d) * diff
                    P[ib] += wi * corr; P[jb] -= wj * corr
                }
            }
            if useStep31 {
                let d0 = P[0] - 0.5 * (P[1] + P[4])
                P[1] += d0; P[4] += d0
            } else {
                P[0] = 0.5 * (P[1] + P[4])
            }
            P[8] = 0.5 * (P[11] + P[14])
            P[2] = Self.twoSphereKneeSolveV3(hip: P[1], ankle: P[3], thigh: thigh, shin: shin,
                                             ray: rays[2], conf: confs[2], prior: P[2], fwdCam: fwdRCam)
            P[5] = Self.twoSphereKneeSolveV3(hip: P[4], ankle: P[6], thigh: thigh, shin: shin,
                                             ray: rays[5], conf: confs[5], prior: P[5], fwdCam: fwdLCam)
        }
        prevCamCm = P

        // Convert to locked floor world cm (y=0 floor)
        let pWorldCm = P.map { floor.camToWorldCm($0) }
        // Pelvis-centered camera-frame meters for downstream evaluators (FormWarningTracker expects camera axes, y-down)
        let pelCam = P[0]
        let assessment3D = P.map { ($0 - pelCam) / 100.0 }

        // Biomechanical metrics in locked floor coordinates
        let rk = Self.angle3D(pWorldCm[1], pWorldCm[2], pWorldCm[3])
        let lk = Self.angle3D(pWorldCm[4], pWorldCm[5], pWorldCm[6])

        // Stance forward & lateral axes in world XZ
        var latW = pWorldCm[6] - pWorldCm[3]; latW.y = 0
        latW = simd_length(latW) > 5.0 ? Self.unit(latW) : SIMD3<Double>(1, 0, 0)
        var fwdW = Self.unit(simd_cross(SIMD3<Double>(0, 1, 0), latW))
        if fwdW.z > 0 { fwdW = -fwdW }  // user faces toward camera (-Z world)

        let torsoV = pWorldCm[8] - pWorldCm[0]
        let torsoFwdDeg = atan2(simd_dot(torsoV, fwdW), max(torsoV.y, 1e-4)) * 180.0 / .pi

        // Real 3D Knee Valgus relative to BOTH own ankle coronal line & clamped anatomical toe direction!
        // Prevents false alarms when user pushes knees outward (kaRatio >= 0.88 or knee is outside/over own ankle).
        let ankleGapH = hypot(pWorldCm[6].x - pWorldCm[3].x, pWorldCm[6].z - pWorldCm[3].z)
        let kneeGapH = hypot(pWorldCm[5].x - pWorldCm[2].x, pWorldCm[5].z - pWorldCm[2].z)
        let kaRatio = kneeGapH / max(ankleGapH, 10.0)
        let fwd2 = SIMD2<Double>(fwdW.x, fwdW.z)
        let lat2 = SIMD2<Double>(latW.x, latW.z)
        // Net bilateral inward collapse (positive = knees narrowing toward midline; negative/zero = pure lateral sway/translation!)
        let inAnkL = simd_dot(SIMD2<Double>(pWorldCm[5].x - pWorldCm[6].x, pWorldCm[5].z - pWorldCm[6].z), -lat2)
        let inAnkR = simd_dot(SIMD2<Double>(pWorldCm[2].x - pWorldCm[3].x, pWorldCm[2].z - pWorldCm[3].z), lat2)
        let netInwardCollapseCm = inAnkL + inAnkR

        func computeValgusCm(kneeW: SIMD3<Double>, ankleW: SIMD3<Double>, foot: RigidFootResult?, isLeft: Bool) -> Double {
            // Require a valid standing stance width (>= 20cm) so walking/feet-together jitter never explodes kaRatio!
            guard ankleGapH >= 20.0 else { return 0.0 }
            // Bilateral guard: if knees are nearly as wide as or wider than ankles, there is NO valgus collapse!
            guard kaRatio < 0.88 else { return 0.0 }
            // Lateral-sway guard: if the opposite knee moved outward more than this knee moved inward (pure lateral shift), withhold!
            guard netInwardCollapseCm >= 2.0 else { return 0.0 }

            let knRel = SIMD2<Double>(kneeW.x - ankleW.x, kneeW.z - ankleW.z)
            let outDir = lat2 * (isLeft ? 1.0 : -1.0) // points OUTWARD away from midline
            let midDir = -outDir                       // points INWARD toward midline

            // Own-ankle guard: knee MUST genuinely cave INWARD inside its own ankle (> 2.5cm medial)
            let kneeInwardOfAnkleCm = simd_dot(knRel, midDir)
            guard kneeInwardOfAnkleCm > 2.5 else { return 0.0 }

            // Clamp observed toe-out to anatomical [10°, 30°] so noisy 2D shoe yaw never fabricates valgus
            var toeOutRad = 18.0 * .pi / 180.0
            if let foot {
                let obsToe = SIMD2<Double>(cos(foot.yawRad), sin(foot.yawRad))
                let fComp = simd_dot(obsToe, fwd2)
                let oComp = simd_dot(obsToe, outDir)
                if fComp > 0.2 {
                    let rawAng = atan2(oComp, fComp)
                    toeOutRad = max(10.0 * .pi / 180.0, min(30.0 * .pi / 180.0, rawAng))
                }
            }
            let toeDir = simd_normalize(cos(toeOutRad) * fwd2 + sin(toeOutRad) * outDir)
            let alongToe = simd_dot(knRel, toeDir)
            guard alongToe > 4.0 else { return 0.0 }
            let perp = knRel - alongToe * toeDir
            let medialToToeCm = simd_dot(perp, midDir)
            guard medialToToeCm > 0.0 else { return 0.0 }
            return min(medialToToeCm, kneeInwardOfAnkleCm)
        }
        let valgusL = computeValgusCm(kneeW: pWorldCm[5], ankleW: pWorldCm[6], foot: leftFoot, isLeft: true)
        let valgusR = computeValgusCm(kneeW: pWorldCm[2], ankleW: pWorldCm[3], foot: rightFoot, isLeft: false)

        // Pelvis lateral shift relative to standing neutral + 2D coronal shift guard!
        // Prevents oblique hip-hinge backward motion & loose clothing Z-noise from faking lateral hip shift.
        let midAnkW = 0.5 * (pWorldCm[3] + pWorldCm[6])
        let rawShiftCm = simd_dot(pWorldCm[0] - midAnkW, latW)
        let hipMidX2D = 0.5 * (coco17[11].x + coco17[12].x)
        let ankMidX2D = 0.5 * (coco17[15].x + coco17[16].x)
        let shMidY2D = 0.5 * (coco17[5].y + coco17[6].y)
        let hipMidY2D = 0.5 * (coco17[11].y + coco17[12].y)
        let torsoPx2D = max(40.0, abs(hipMidY2D - shMidY2D))
        let shift2DNorm = (hipMidX2D - ankMidX2D) / torsoPx2D

        if 0.5 * (rk + lk) >= 155.0 && min(confs[1], confs[4], confs[3], confs[6]) >= 0.45 {
            baseShiftSamples.append(rawShiftCm)
            baseShift2DSamples.append(shift2DNorm)
            if baseShiftSamples.count > 30 {
                baseShiftSamples.removeFirst()
                baseShift2DSamples.removeFirst()
            }
        }
        let pelvisShiftCm: Double
        if baseShiftSamples.count >= 5 && baseShift2DSamples.count >= 5 {
            let s3 = baseShiftSamples.sorted()
            let s2 = baseShift2DSamples.sorted()
            let delta3D = rawShiftCm - s3[s3.count / 2]
            let delta2D = abs(shift2DNorm - s2[s2.count / 2])
            // Require visible 2D horizontal shift (>= 22% of torso height) to confirm true lateral weight shift!
            pelvisShiftCm = (delta2D >= 0.22) ? delta3D : 0.0
        } else {
            pelvisShiftCm = 0.0
        }

        // Observability confidence & uncertainty
        let cLegL = min(confs[4], confs[5], confs[6])
        let cLegR = min(confs[1], confs[2], confs[3])
        let uncL = min(22.0, max(2.0, 2.2 + 18.0 * pow(1.0 - cLegL, 2) + (confs[4] < 0.60 ? 3.5 : 0.0)))
        let uncR = min(22.0, max(2.0, 2.2 + 18.0 * pow(1.0 - cLegR, 2) + (confs[1] < 0.60 ? 3.5 : 0.0)))

        // Median 2D reprojection error
        var errs: [Double] = []
        for j in 0..<17 where confs[j] >= 0.35 && P[j].z > 30.0 {
            let up = K.cx + K.fx * (P[j].x / P[j].z)
            let vp = K.cy + K.fy * (P[j].y / P[j].z)
            errs.append(hypot(up - h36m2d[j].x, vp - h36m2d[j].y))
        }
        errs.sort()
        let medRep = errs.isEmpty ? 0.0 : errs[errs.count / 2]

        let solveMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        return Step31PoseOutput(
            jointsWorldCm: pWorldCm,
            jointsCamCm: P,
            h36mAssessment3D: assessment3D,
            leftFoot: leftFoot,
            rightFoot: rightFoot,
            leftKneeAngleDeg: rk > 0 ? lk : 180.0,
            rightKneeAngleDeg: rk,
            torsoForwardDeg: torsoFwdDeg,
            hipHeightCm: pWorldCm[0].y,
            kneeHeightCm: 0.5 * (pWorldCm[2].y + pWorldCm[5].y),
            leftValgusCm: valgusL,
            rightValgusCm: valgusR,
            pelvisLateralShiftCm: pelvisShiftCm,
            leftLegConfidence: cLegL,
            rightLegConfidence: cLegR,
            hipConfidence: min(confs[1], confs[4]),
            uncLeftDeg: uncL,
            uncRightDeg: uncR,
            reprojMedianPx: medRep,
            solveMs: solveMs,
            usedStep31: useStep31
        )
    }
}
