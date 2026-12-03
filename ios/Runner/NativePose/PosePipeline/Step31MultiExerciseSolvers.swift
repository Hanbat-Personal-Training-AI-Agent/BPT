import Foundation
import simd

// MARK: - Common Step 3.1 Multi-Exercise Geometric Solvers (Push-up & Barbell Row)
//
// Preserves Squat Step 3.1 (Step31PoseSolver.swift) bit-for-bit without regression (§1).
// Reuses shared geometric primitives (Personalized SMPL, LockedFloorState, Camera Ray-Plane,
// Occlusion-aware c^3 observation, Causal 1-Euro Filter, Generalized Two-Sphere Solver)
// while strictly separating exercise-specific contact structures and kinematic chains.
//
// Core invariant (§2, §7, §16, §29):
//   Reconstruct ACTUAL user movement faithfully — NEVER force normal push-up plank alignment,
//   normal elbow flare, L/R symmetry, horizontal barbell, or fixed row torso angle.

// MARK: - Generalized Two-Bone / Two-Sphere Joint Solver (Knees & Elbows)

struct TwoSphereJointResult {
    let positionCamCm: SIMD3<Double>
    let bendPlaneNormal: SIMD3<Double>?
    let didFallback: Bool
    let nearFullExtension: Bool
    let branchFlipped: Bool
}

enum Step31TwoSphereSolver {
    /// Solves the middle joint M (Knee or Elbow) on the exact intersection circle of two spheres:
    ///   ||M - parent|| = lenA,   ||M - child|| = lenB
    ///
    /// - For knees, an optional anatomical `hingeForwardHint` biases against impossible knee hyperextension.
    /// - For elbows, `hingeForwardHint` MUST be `nil` so real elbow flare / T-bar / rear pull is preserved (§6.4, §15).
    static func solveJoint(
        parent: SIMD3<Double>,
        child: SIMD3<Double>,
        lenA: Double,
        lenB: Double,
        ray: SIMD3<Double>,
        conf: Double,
        prior: SIMD3<Double>,
        prevJoint: SIMD3<Double>?,
        prevPlaneNormal: SIMD3<Double>?,
        hingeForwardHint: SIMD3<Double>? = nil
    ) -> TwoSphereJointResult {
        let dVec = child - parent
        let d = simd_length(dVec)
        let maxD = lenA + lenB - 0.35
        let minD = abs(lenA - lenB) + 1.0

        // §6.3: Detect numerically impossible sphere intersections instead of arbitrary placement
        guard d > 1e-4, d > minD else {
            return TwoSphereJointResult(
                positionCamCm: prior,
                bendPlaneNormal: prevPlaneNormal,
                didFallback: true,
                nearFullExtension: false,
                branchFlipped: false
            )
        }

        let axis = dVec / d
        let nearExt = d >= (lenA + lenB) * 0.985

        // Build orthonormal basis (u, v) on the plane perpendicular to parent -> child
        var ref = prior - parent
        ref -= simd_dot(ref, axis) * axis
        if simd_length(ref) < 1e-3, let hint = hingeForwardHint {
            ref = hint - simd_dot(hint, axis) * axis
        }
        if simd_length(ref) < 1e-3 {
            let fallbackAxis = abs(axis.x) < 0.8 ? SIMD3<Double>(1, 0, 0) : SIMD3<Double>(0, 1, 0)
            ref = fallbackAxis - simd_dot(fallbackAxis, axis) * axis
        }
        let u = Step31PoseSolver.unit(ref)
        let v = Step31PoseSolver.unit(simd_cross(axis, u))

        // Nearly fully extended or slightly over-stretched chain
        if d >= maxD {
            let frac = lenA / max(lenA + lenB, 1e-4)
            let pOut = parent + (frac * d) * axis + 0.45 * u
            let planeN = Step31PoseSolver.unit(simd_cross(axis, u))
            return TwoSphereJointResult(
                positionCamCm: pOut,
                bendPlaneNormal: planeN,
                didFallback: d > (lenA + lenB + 2.5),
                nearFullExtension: true,
                branchFlipped: false
            )
        }

        let a = (lenA * lenA - lenB * lenB + d * d) / (2.0 * d)
        let radSq = lenA * lenA - a * a
        guard radSq > 1e-4 else {
            return TwoSphereJointResult(
                positionCamCm: parent + a * axis + 0.35 * u,
                bendPlaneNormal: prevPlaneNormal,
                didFallback: true,
                nearFullExtension: true,
                branchFlipped: false
            )
        }
        let rad = sqrt(radSq)
        let center = parent + a * axis
        let rayValid = conf >= 0.25 && simd_length(ray) > 0.5
        // Occlusion-aware c^3 observation weight so occluded joints don't get pulled to false rays
        let wRay = 1.9 * pow(max(0.0, min(1.0, conf)), 2.5)
        let wPrior = 0.08
        let wTemp = prevJoint != nil ? 0.14 : 0.0
        let wPlane = prevPlaneNormal != nil ? 16.0 : 0.0

        var bestPos = prior
        var bestNormal = prevPlaneNormal
        var bestCost = Double.infinity

        // Full 360° search (36 steps = 10° resolution) — NEVER restricts elbow abduction/flare!
        let steps = 36
        for k in 0..<steps {
            let phi = (Double(k) / Double(steps)) * 2.0 * .pi
            let radial = cos(phi) * u + sin(phi) * v
            let cand = center + rad * radial

            let rayErr2: Double
            if rayValid {
                let proj = simd_dot(cand, ray) * ray
                rayErr2 = simd_length_squared(cand - proj)
            } else {
                rayErr2 = 0.0
            }
            let priorErr2 = simd_length_squared(cand - prior)
            let tempErr2 = prevJoint.map { simd_length_squared(cand - $0) } ?? 0.0

            let candNormal = Step31PoseSolver.unit(simd_cross(axis, radial))
            let planePenalty: Double
            if let prevN = prevPlaneNormal {
                planePenalty = wPlane * (1.0 - max(-1.0, min(1.0, simd_dot(candNormal, prevN))))
            } else {
                planePenalty = 0.0
            }

            // Optional knee-only hinge penalty (strictly prevents backward knee hyperextension; nil for elbows!)
            let hingePenalty: Double
            if let hint = hingeForwardHint {
                let dotH = simd_dot(radial, hint)
                hingePenalty = dotH < -0.15 ? 85.0 * (-0.15 - dotH) : 0.0
            } else {
                hingePenalty = 0.0
            }

            let cost = wRay * rayErr2 + wPrior * priorErr2 + wTemp * tempErr2 + planePenalty + hingePenalty
            if cost < bestCost {
                bestCost = cost
                bestPos = cand
                bestNormal = candNormal
            }
        }

        // Detect sudden >45cm depth-branch flip relative to previous frame (§18)
        let flipped: Bool
        if let prev = prevJoint {
            flipped = simd_length(bestPos - prev) > 45.0
        } else {
            flipped = false
        }

        return TwoSphereJointResult(
            positionCamCm: bestPos,
            bendPlaneNormal: bestNormal,
            didFallback: false,
            nearFullExtension: nearExt,
            branchFlipped: flipped
        )
    }
}

// MARK: - Push-up Contact Trackers & State Machine (§3–§5)

enum PushUpContactPhase: String {
    case uprightCalibration
    case descendingToFloor
    case acquiringHands
    case acquiringToes
    case ready
    case exercising
    case kneePushUpUnsupported
    case repositioning
}

struct WristContactAnchor {
    let wristCamM: SIMD3<Double>
    let palmFloorCamM: SIMD3<Double>
    let palmWorldXZ: SIMD2<Double>
    let confidence: Double          // Includes grazing-ray attenuation & contact stability
    let slidingCm: Double
    let isLocked: Bool
    let isEstimatedContact: Bool    // Always true for Halpe-26 (no dedicated palm landmarks)
}

/// §4: Palm-to-Wrist Offset Plane Anchor (`n^T W + d = h_w`) with grazing-ray attenuation & 3-frame unlock hysteresis.
final class WristContactTracker {
    private struct SideState {
        var anchorCamM: SIMD3<Double>?
        var anchorPx: SIMD2<Double>?
        var lockCount: Int = 0
        var moveStreak: Int = 0
        var prevFloorXZ: SIMD2<Double>?
    }

    private var left = SideState()
    private var right = SideState()

    func reset() {
        left = SideState()
        right = SideState()
    }

    func update(
        coco17: [PoseKeypoint],
        K: CalibrationStore.Intrinsics,
        floor: LockedFloorState,
        smpl: Step31SMPLProfile
    ) -> (left: WristContactAnchor?, right: WristContactAnchor?) {
        guard coco17.count == 17, floor.isLocked else { return (nil, nil) }
        // Personalized palm-surface to wrist-center vertical offset (meters): ~7.7cm for 176cm user
        let hWristM = (0.036 * smpl.heightCm + 1.4) / 100.0
        let l = updateSide(kp: coco17[9], state: &left, hWristM: hWristM, K: K, floor: floor)
        let r = updateSide(kp: coco17[10], state: &right, hWristM: hWristM, K: K, floor: floor)
        return (l, r)
    }

    private func updateSide(
        kp: PoseKeypoint,
        state: inout SideState,
        hWristM: Double,
        K: CalibrationStore.Intrinsics,
        floor: LockedFloorState
    ) -> WristContactAnchor? {
        guard kp.confidence >= 0.30 else { return nil }
        let r = LockedFloorCalibrator.ray(u: kp.x, v: kp.y, K: K)
        let denomAbs = abs(simd_dot(floor.nUp, r))
        // §4.3: Attenuate confidence smoothly when camera ray is nearly parallel to the floor!
        guard denomAbs >= 0.055 else { return nil }
        let grazingFactor = max(0.15, min(1.0, (denomAbs - 0.055) / 0.185))

        guard let wObs = LockedFloorCalibrator.intersectHorizontalPlane(
            ray: r, nUp: floor.nUp, hCamM: floor.hCamM, planeHeightM: hWristM
        ) else {
            return nil
        }

        let pxNow = SIMD2<Double>(kp.x, kp.y)
        var finalW = wObs
        var isLocked = false

        if let prevA = state.anchorCamM, let prevPx = state.anchorPx {
            let movePx = simd_length(pxNow - prevPx)
            if movePx <= 28.0 {
                state.moveStreak = 0
                if state.lockCount < 20 {
                    state.anchorCamM = 0.85 * prevA + 0.15 * wObs
                    state.anchorPx = 0.85 * prevPx + 0.15 * pxNow
                    state.lockCount += 1
                }
                finalW = state.anchorCamM ?? wObs
                isLocked = state.lockCount >= 4
            } else {
                // §4.4: Require 3 consecutive moved frames before unlocking so 1-frame jitter doesn't break contact
                state.moveStreak += 1
                if state.moveStreak >= 3 {
                    state.anchorCamM = wObs
                    state.anchorPx = pxNow
                    state.lockCount = 1
                    state.moveStreak = 0
                } else {
                    finalW = prevA
                    isLocked = state.lockCount >= 4
                }
            }
        } else {
            state.anchorCamM = wObs
            state.anchorPx = pxNow
            state.lockCount = 1
            state.moveStreak = 0
        }

        let palmFloorCamM = finalW - hWristM * floor.nUp
        let palmW = floor.rw * palmFloorCamM
        let palmXZ = SIMD2<Double>(palmW.x, palmW.z)
        let slideCm = state.prevFloorXZ.map { simd_length(palmXZ - $0) * 100.0 } ?? 0.0
        state.prevFloorXZ = palmXZ

        let stabilityBonus = isLocked ? 1.0 : 0.72
        let conf = max(0.0, min(1.0, kp.confidence * grazingFactor * stabilityBonus))

        return WristContactAnchor(
            wristCamM: finalW,
            palmFloorCamM: palmFloorCamM,
            palmWorldXZ: palmXZ,
            confidence: conf,
            slidingCm: slideCm,
            isLocked: isLocked,
            isEstimatedContact: true
        )
    }
}

struct ForefootContactAnchor {
    let toeCamM: SIMD3<Double>
    let ankleCamM: SIMD3<Double>    // Derived from toe + free ankle pitch, NEVER hard-locked to floor!
    let toeWorldXZ: SIMD2<Double>
    let confidence: Double
    let forefootSlidingCm: Double
    let isLocked: Bool
}

/// §5: Forefoot / Toe-Tip Contact Anchor for Push-up (NO heel lock, FREE ankle pitch & toe flexion!).
final class ForefootContactTracker {
    private struct SideState {
        var toeCamM: SIMD3<Double>?
        var toePx: SIMD2<Double>?
        var lockCount: Int = 0
        var moveStreak: Int = 0
        var prevToeXZ: SIMD2<Double>?
    }

    private var left = SideState()
    private var right = SideState()

    func reset() {
        left = SideState()
        right = SideState()
    }

    func update(
        coco17: [PoseKeypoint],
        feet: FootKeypoints?,
        K: CalibrationStore.Intrinsics,
        floor: LockedFloorState,
        smpl: Step31SMPLProfile
    ) -> (left: ForefootContactAnchor?, right: ForefootContactAnchor?) {
        guard coco17.count == 17, floor.isLocked else { return (nil, nil) }
        let hToeM = smpl.bigToeHeightCm / 100.0
        let toeToAnkM = max(0.11, smpl.heightCm * 0.088 / 100.0)
        let l = updateSide(
            bigToe: feet?.leftBigToe, smallToe: feet?.leftSmallToe, ankle: coco17[15],
            state: &left, hToeM: hToeM, toeToAnkM: toeToAnkM, K: K, floor: floor
        )
        let r = updateSide(
            bigToe: feet?.rightBigToe, smallToe: feet?.rightSmallToe, ankle: coco17[16],
            state: &right, hToeM: hToeM, toeToAnkM: toeToAnkM, K: K, floor: floor
        )
        return (l, r)
    }

    private func updateSide(
        bigToe: PoseKeypoint?,
        smallToe: PoseKeypoint?,
        ankle: PoseKeypoint,
        state: inout SideState,
        hToeM: Double,
        toeToAnkM: Double,
        K: CalibrationStore.Intrinsics,
        floor: LockedFloorState
    ) -> ForefootContactAnchor? {
        // Prefer Halpe BigToe/SmallToe midpoint for true forefoot contact; fall back to ankle with lower confidence
        let contactKp: PoseKeypoint
        let usedToe: Bool
        if let bt = bigToe, bt.confidence >= 0.30 {
            if let st = smallToe, st.confidence >= 0.30 {
                contactKp = PoseKeypoint(x: 0.6 * bt.x + 0.4 * st.x, y: 0.6 * bt.y + 0.4 * st.y,
                                         confidence: max(bt.confidence, st.confidence))
            } else {
                contactKp = bt
            }
            usedToe = true
        } else if let st = smallToe, st.confidence >= 0.30 {
            contactKp = st
            usedToe = true
        } else if ankle.confidence >= 0.30 {
            contactKp = ankle
            usedToe = false
        } else {
            return nil
        }

        let rToe = LockedFloorCalibrator.ray(u: contactKp.x, v: contactKp.y, K: K)
        let denomAbs = abs(simd_dot(floor.nUp, rToe))
        guard denomAbs >= 0.055 else { return nil }
        let grazing = max(0.15, min(1.0, (denomAbs - 0.055) / 0.185))
        let planeH = usedToe ? hToeM : (hToeM + 0.07)
        guard let toeObs = LockedFloorCalibrator.intersectHorizontalPlane(
            ray: rToe, nUp: floor.nUp, hCamM: floor.hCamM, planeHeightM: planeH
        ) else {
            return nil
        }

        let pxNow = SIMD2<Double>(contactKp.x, contactKp.y)
        var finalToe = toeObs
        var isLocked = false

        if let prevT = state.toeCamM, let prevPx = state.toePx {
            if simd_length(pxNow - prevPx) <= 28.0 {
                state.moveStreak = 0
                if state.lockCount < 20 {
                    state.toeCamM = 0.85 * prevT + 0.15 * toeObs
                    state.toePx = 0.85 * prevPx + 0.15 * pxNow
                    state.lockCount += 1
                }
                finalToe = state.toeCamM ?? toeObs
                isLocked = state.lockCount >= 4
            } else {
                state.moveStreak += 1
                if state.moveStreak >= 3 {
                    state.toeCamM = toeObs
                    state.toePx = pxNow
                    state.lockCount = 1
                    state.moveStreak = 0
                } else {
                    finalToe = prevT
                    isLocked = state.lockCount >= 4
                }
            }
        } else {
            state.toeCamM = toeObs
            state.toePx = pxNow
            state.lockCount = 1
            state.moveStreak = 0
        }

        // Free-pitch ankle position: project observed ankle ray onto sphere of radius `toeToAnkM` around locked forefoot!
        var ankleCamM = finalToe + toeToAnkM * floor.nUp
        if ankle.confidence >= 0.30 {
            let rAnk = LockedFloorCalibrator.ray(u: ankle.x, v: ankle.y, K: K)
            let depth = max(0.45, simd_dot(finalToe, rAnk))
            let pAnk = depth * rAnk
            let dir = pAnk - finalToe
            let dn = simd_length(dir)
            if dn > 0.02 {
                // Allow realistic toe-to-ankle distance while preserving free pitch rotation!
                let clampedLen = max(toeToAnkM * 0.72, min(toeToAnkM * 1.32, dn))
                ankleCamM = finalToe + (clampedLen / dn) * dir
                // Non-penetration below floor
                let ay = simd_dot(floor.nUp, ankleCamM) + floor.hCamM
                if ay < hToeM + 0.02 {
                    ankleCamM += ((hToeM + 0.02) - ay) * floor.nUp
                }
            }
        }

        let toeW = floor.rw * finalToe
        let toeXZ = SIMD2<Double>(toeW.x, toeW.z)
        let slideCm = state.prevToeXZ.map { simd_length(toeXZ - $0) * 100.0 } ?? 0.0
        state.prevToeXZ = toeXZ

        let conf = max(0.0, min(1.0, contactKp.confidence * grazing * (usedToe ? 1.0 : 0.65)))
        return ForefootContactAnchor(
            toeCamM: finalToe,
            ankleCamM: ankleCamM,
            toeWorldXZ: toeXZ,
            confidence: conf,
            forefootSlidingCm: slideCm,
            isLocked: isLocked
        )
    }
}

// MARK: - Push-up Step 3.1 Output & Solver (§3–§8, §20.2)

struct PushUpStep31Output {
    let jointsWorldCm: [SIMD3<Double>]
    let jointsCamCm: [SIMD3<Double>]
    let h36mAssessment3D: [SIMD3<Double>]
    let contactPhase: PushUpContactPhase
    let leftWristAnchor: WristContactAnchor?
    let rightWristAnchor: WristContactAnchor?
    let leftToeAnchor: ForefootContactAnchor?
    let rightToeAnchor: ForefootContactAnchor?
    let leftElbowDeg: Double
    let rightElbowDeg: Double
    let leftFlareDeg: Double
    let rightFlareDeg: Double
    let hipDeviationCm: Double       // > 0 = Hip Sag (pelvis drops below shoulder-ankle line), < 0 = Hip Pike
    let bodyLineAngleDeg: Double     // Shoulder-Pelvis-Ankle 3D angle (180° = straight)
    let handWidthRatio: Double       // ||W_L - W_R|| / shoulderWidth
    let elbowUncLeftDeg: Double
    let elbowUncRightDeg: Double
    let nearFullExtension: Bool
    let twoSphereFallbacks: Int
    let branchFlipCount: Int
    let reprojMedianPx: Double
    let solveMs: Double
}

final class PushUpStep31Solver {
    /// §17.2: RAW Pitch Correction is OFF by default for Push-up (horizontal body ≠ upright Squat calibration).
    var applyRawPitchCorrection: Bool = false

    private let wristTracker = WristContactTracker()
    private let forefootTracker = ForefootContactTracker()
    private let euro = OneEuro3DFilter(minCutoff: 4.5, beta: 0.08, dCutoff: 1.5)
    private var prevCamCm: [SIMD3<Double>]?
    private var prevPlaneL: SIMD3<Double>?
    private var prevPlaneR: SIMD3<Double>?
    private var prevKneePlaneL: SIMD3<Double>?
    private var prevKneePlaneR: SIMD3<Double>?
    private var readyStreak: Int = 0

    func reset() {
        wristTracker.reset()
        forefootTracker.reset()
        euro.reset()
        prevCamCm = nil
        prevPlaneL = nil; prevPlaneR = nil
        prevKneePlaneL = nil; prevKneePlaneR = nil
        readyStreak = 0
    }

    func solve(
        raw3D: [SIMD3<Double>],
        coco17: [PoseKeypoint],
        feet: FootKeypoints?,
        headTop: PoseKeypoint?,
        K: CalibrationStore.Intrinsics,
        floor: LockedFloorState,
        smpl: Step31SMPLProfile,
        timestamp: Double
    ) -> PushUpStep31Output {
        let t0 = CFAbsoluteTimeGetCurrent()
        let h36m2d = Step31PoseSolver.coco17ToH36M2D(coco17, headTop: headTop)

        // Step 1-2: Acquire Conditional Contact Anchors (Palms + Forefeet)
        let (wL, wR) = wristTracker.update(coco17: coco17, K: K, floor: floor, smpl: smpl)
        let (tL, tR) = forefootTracker.update(coco17: coco17, feet: feet, K: K, floor: floor, smpl: smpl)

        // Transform RAW MotionAGFormer prior into locked floor world cm (NO forced pitch corr by default!)
        var pw = raw3D.map { floor.rw * $0 }
        if applyRawPitchCorrection && floor.pitchCalibrated && abs(floor.calPitchRad) > 1e-4 {
            let cp = cos(floor.calPitchRad), sp = sin(floor.calPitchRad)
            pw = pw.map { SIMD3<Double>($0.x, cp * $0.y - sp * $0.z, sp * $0.y + cp * $0.z) }
        }

        // Personalized metric scale from both upper & lower limb segments
        var ratios: [Double] = []
        let scalePairs: [(Int, Int, Double)] = [
            (1, 2, smpl.thighCm), (4, 5, smpl.thighCm),
            (2, 3, smpl.shinCm), (5, 6, smpl.shinCm),
            (11, 12, smpl.upperArmCm), (14, 15, smpl.upperArmCm),
            (12, 13, smpl.forearmCm), (15, 16, smpl.forearmCm),
        ]
        for (a, b, L) in scalePairs {
            let d = simd_length(pw[b] - pw[a])
            if d > 1e-4 { ratios.append(L / d) }
        }
        ratios.sort()
        let scale = ratios.isEmpty ? 100.0 : ratios[ratios.count / 2]
        let pwCm = pw.map { $0 * scale }
        let pCamRel = pwCm.map { floor.rwT * $0 }

        // Anchor translation from all active contact points (4-anchor weighted average!)
        var shifts: [(SIMD3<Double>, Double)] = []
        if let wR, wR.confidence > 0.20 { shifts.append((wR.wristCamM * 100.0 - pCamRel[16], wR.confidence)) }
        if let wL, wL.confidence > 0.20 { shifts.append((wL.wristCamM * 100.0 - pCamRel[13], wL.confidence)) }
        if let tR, tR.confidence > 0.20 { shifts.append((tR.ankleCamM * 100.0 - pCamRel[3], tR.confidence * 0.85)) }
        if let tL, tL.confidence > 0.20 { shifts.append((tL.ankleCamM * 100.0 - pCamRel[6], tL.confidence * 0.85)) }

        let t0Cm: SIMD3<Double>
        if !shifts.isEmpty {
            let wSum = shifts.reduce(0.0) { $0 + $1.1 }
            t0Cm = shifts.reduce(.zero) { $0 + $1.0 * $1.1 } / max(wSum, 1e-4)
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
        let hWristCm = 0.036 * smpl.heightCm + 1.4

        // Strong rigid limb bone specs (§2.1) — torso & shoulder width use SOFT bands below so Hip Sag/Pike & scapula are preserved!
        let rigidLimbs: [(Int, Int, Double, Double, Double)] = [
            // Lower limbs
            (3, 2, smpl.shinCm, tR != nil ? 0.15 : 0.5, tR != nil ? 0.85 : 0.5),
            (6, 5, smpl.shinCm, tL != nil ? 0.15 : 0.5, tL != nil ? 0.85 : 0.5),
            (2, 1, smpl.thighCm, 0.48, 0.52),
            (5, 4, smpl.thighCm, 0.48, 0.52),
            // Pelvis rigid width
            (0, 1, smpl.hipWidthCm * 0.5, 0.5, 0.5),
            (0, 4, smpl.hipWidthCm * 0.5, 0.5, 0.5),
            (1, 4, smpl.hipWidthCm, 0.5, 0.5),
            // Upper limbs
            (16, 15, smpl.forearmCm, wR != nil ? 0.12 : 0.5, wR != nil ? 0.88 : 0.5),
            (13, 12, smpl.forearmCm, wL != nil ? 0.12 : 0.5, wL != nil ? 0.88 : 0.5),
            (15, 14, smpl.upperArmCm, 0.48, 0.52),
            (12, 11, smpl.upperArmCm, 0.48, 0.52),
            // Neck & head
            (8, 9, smpl.neckLenCm, 0.4, 0.6),
            (9, 10, smpl.headLenCm, 0.4, 0.6),
        ]

        // Soft anatomical bands (§2.1, §7): allows trunk flexion, Hip Sag, Hip Pike, scapular protraction!
        func projectSoftBand(_ i: Int, _ j: Int, minL: Double, maxL: Double, wi: Double, wj: Double) {
            let diff = P[j] - P[i]
            let d = simd_length(diff)
            guard d > 1e-4 else { return }
            let target: Double
            if d < minL { target = minL }
            else if d > maxL { target = maxL }
            else { return }
            let corr = ((d - target) / d) * diff
            P[i] += wi * corr
            P[j] -= wj * corr
        }

        // Synthetic H36M joints excluded from independent ray pulling (§17.1)
        let syntheticJoints: Set<Int> = [0, 7, 8, 9]
        var fallbacks = 0
        var flips = 0

        // 14 lightweight PBD iterations with bidirectional conflict guard (§8)
        for it in 0..<14 {
            // Conditional Contact Anchors (weighted by contact confidence, NEVER freezing occluded far wrist!)
            if let wR { P[16] += (0.85 * wR.confidence) * (wR.wristCamM * 100.0 - P[16]) }
            if let wL { P[13] += (0.85 * wL.confidence) * (wL.wristCamM * 100.0 - P[13]) }
            if let tR { P[3] += (0.65 * tR.confidence) * (tR.ankleCamM * 100.0 - P[3]) }
            if let tL { P[6] += (0.65 * tL.confidence) * (tL.ankleCamM * 100.0 - P[6]) }

            // Real observed 2D rays only (occlusion-aware c^3 on hips & far joints)
            for j in 0..<17 where !syntheticJoints.contains(j) {
                if (j == 16 && (wR?.confidence ?? 0) > 0.72) || (j == 13 && (wL?.confidence ?? 0) > 0.72) { continue }
                if confs[j] >= 0.30 {
                    let r = rays[j]
                    let depth = simd_dot(P[j], r)
                    if depth > 35.0 {
                        let wj = (j == 1 || j == 4)
                            ? (0.38 * pow(confs[j], 3))
                            : (0.42 * min(1.0, confs[j]))
                        P[j] += wj * (depth * r - P[j])
                    }
                }
            }

            // Gentle RAW prior & temporal pull (never freezes branch!)
            for j in 0..<17 {
                P[j] += 0.03 * (pPrior[j] - P[j])
                if let prev = prevCamCm { P[j] += 0.045 * (prev[j] - P[j]) }
            }

            // Rigid limb lengths
            for (ib, jb, target, wi, wj) in rigidLimbs {
                let diff = P[jb] - P[ib]
                let d = simd_length(diff)
                if d > 1e-4 {
                    let corr = ((d - target) / d) * diff
                    P[ib] += wi * corr
                    P[jb] -= wj * corr
                }
            }

            // Flexible trunk & scapular bands (§7: preserves Hip Sag, Hip Pike, trunk flexion!)
            projectSoftBand(0, 8, minL: smpl.torsoLenCm * 0.86, maxL: smpl.torsoLenCm * 1.10, wi: 0.45, wj: 0.45)
            projectSoftBand(11, 14, minL: smpl.shoulderWidthCm * 0.85, maxL: smpl.shoulderWidthCm * 1.15, wi: 0.45, wj: 0.45)

            // Sync synthetic midpoints
            P[0] = 0.5 * (P[1] + P[4])
            P[8] = 0.5 * (P[11] + P[14])
            P[7] = 0.5 * (P[0] + P[8])

            // Two-Sphere Elbows & Knees on final passes (§6.1–6.4: ZERO forced elbow flare!)
            if it == 10 || it == 13 {
                let elL = Step31TwoSphereSolver.solveJoint(
                    parent: P[11], child: P[13], lenA: smpl.upperArmCm, lenB: smpl.forearmCm,
                    ray: rays[12], conf: confs[12], prior: P[12],
                    prevJoint: prevCamCm?[12], prevPlaneNormal: prevPlaneL, hingeForwardHint: nil
                )
                let elR = Step31TwoSphereSolver.solveJoint(
                    parent: P[14], child: P[16], lenA: smpl.upperArmCm, lenB: smpl.forearmCm,
                    ray: rays[15], conf: confs[15], prior: P[15],
                    prevJoint: prevCamCm?[15], prevPlaneNormal: prevPlaneR, hingeForwardHint: nil
                )
                let knL = Step31TwoSphereSolver.solveJoint(
                    parent: P[4], child: P[6], lenA: smpl.thighCm, lenB: smpl.shinCm,
                    ray: rays[5], conf: confs[5], prior: P[5],
                    prevJoint: prevCamCm?[5], prevPlaneNormal: prevKneePlaneL, hingeForwardHint: -nUp
                )
                let knR = Step31TwoSphereSolver.solveJoint(
                    parent: P[1], child: P[3], lenA: smpl.thighCm, lenB: smpl.shinCm,
                    ray: rays[2], conf: confs[2], prior: P[2],
                    prevJoint: prevCamCm?[2], prevPlaneNormal: prevKneePlaneR, hingeForwardHint: -nUp
                )
                P[12] = elL.positionCamCm; P[15] = elR.positionCamCm
                P[5] = knL.positionCamCm; P[2] = knR.positionCamCm
                if it == 13 {
                    prevPlaneL = elL.bendPlaneNormal; prevPlaneR = elR.bendPlaneNormal
                    prevKneePlaneL = knL.bendPlaneNormal; prevKneePlaneR = knR.bendPlaneNormal
                    if elL.didFallback { fallbacks += 1 }
                    if elR.didFallback { fallbacks += 1 }
                    if knL.didFallback { fallbacks += 1 }
                    if knR.didFallback { fallbacks += 1 }
                    if elL.branchFlipped { flips += 1 }
                    if elR.branchFlipped { flips += 1 }
                }
            }

            // Floor non-penetration (allows knees/hips to drop very low on real Hip Sag / knee push-up!)
            for j in [2, 3, 5, 6, 12, 13, 15, 16] {
                let minY = (j == 13 || j == 16) ? (hWristCm - 2.0) : 2.5
                let yj = simd_dot(nUp, P[j]) + hCamCm
                if yj < minY { P[j] += (minY - yj) * nUp }
            }
        }

        // Causal 1-Euro filter + contact & Two-Sphere preservation cleanup (§20)
        var pFilt = euro.filter(P, timestamp: timestamp)
        if let wR, wR.confidence > 0.72 { pFilt[16] = P[16] }
        if let wL, wL.confidence > 0.72 { pFilt[13] = P[13] }
        P = pFilt
        let finalElL = Step31TwoSphereSolver.solveJoint(
            parent: P[11], child: P[13], lenA: smpl.upperArmCm, lenB: smpl.forearmCm,
            ray: rays[12], conf: confs[12], prior: P[12],
            prevJoint: prevCamCm?[12], prevPlaneNormal: prevPlaneL, hingeForwardHint: nil
        )
        let finalElR = Step31TwoSphereSolver.solveJoint(
            parent: P[14], child: P[16], lenA: smpl.upperArmCm, lenB: smpl.forearmCm,
            ray: rays[15], conf: confs[15], prior: P[15],
            prevJoint: prevCamCm?[15], prevPlaneNormal: prevPlaneR, hingeForwardHint: nil
        )
        P[12] = finalElL.positionCamCm
        P[15] = finalElR.positionCamCm
        prevCamCm = P

        let pWorldCm = P.map { floor.camToWorldCm($0) }
        let pelCam = P[0]
        let assessment3D = P.map { ($0 - pelCam) / 100.0 }

        // Push-up Biomechanical Metrics (purely measured, ZERO forced correction!)
        let elLDeg = Step31PoseSolver.angle3D(pWorldCm[11], pWorldCm[12], pWorldCm[13])
        let elRDeg = Step31PoseSolver.angle3D(pWorldCm[14], pWorldCm[15], pWorldCm[16])

        // Elbow abduction (flare) angle relative to torso spine axis (Thorax -> Pelvis)
        let torsoAxis = Step31PoseSolver.unit(pWorldCm[0] - pWorldCm[8])
        func flareDeg(shoulder: SIMD3<Double>, elbow: SIMD3<Double>) -> Double {
            let ua = Step31PoseSolver.unit(elbow - shoulder)
            return acos(max(-1.0, min(1.0, simd_dot(ua, torsoAxis)))) * 180.0 / .pi
        }
        let flareL = flareDeg(shoulder: pWorldCm[11], elbow: pWorldCm[12])
        let flareR = flareDeg(shoulder: pWorldCm[14], elbow: pWorldCm[15])

        // Hip Sag (+) vs Hip Pike (-) relative to 3D Shoulder-Mid <-> Ankle-Mid line!
        let shMid = pWorldCm[8]
        let ankMid = 0.5 * (pWorldCm[3] + pWorldCm[6])
        let bodyLineAngle = Step31PoseSolver.angle3D(shMid, pWorldCm[0], ankMid)
        let shToAnk = ankMid - shMid
        let shToAnkLen = max(simd_length(shToAnk), 1.0)
        let tProj = max(0.0, min(1.0, simd_dot(pWorldCm[0] - shMid, shToAnk) / (shToAnkLen * shToAnkLen)))
        let linePt = shMid + tProj * shToAnk
        // Positive = pelvis BELOW line (Hip Sag), Negative = pelvis ABOVE line (Hip Pike)
        let hipDevCm = linePt.y - pWorldCm[0].y

        let handWidthRatio = simd_length(pWorldCm[13] - pWorldCm[16]) / max(smpl.shoulderWidthCm, 20.0)

        // §3.2: Contact Phase Classification (detects knee push-up cleanly without forcing full plank!)
        let handsOk = (wL?.isLocked == true) || (wR?.isLocked == true)
        let toesOk = (tL?.isLocked == true) || (tR?.isLocked == true)
        let kneeMinY = min(pWorldCm[2].y, pWorldCm[5].y)
        let shY = pWorldCm[8].y
        let phase: PushUpContactPhase
        if !floor.isLocked {
            phase = .uprightCalibration
            readyStreak = 0
        } else if shY > smpl.heightCm * 0.58 {
            phase = .descendingToFloor
            readyStreak = 0
        } else if !handsOk {
            phase = .acquiringHands
            readyStreak = 0
        } else if kneeMinY < 10.0 && pWorldCm[0].y > 18.0 && !toesOk {
            phase = .kneePushUpUnsupported
            readyStreak = 0
        } else if !toesOk {
            phase = .acquiringToes
            readyStreak = 0
        } else {
            readyStreak += 1
            phase = readyStreak >= 6 ? .exercising : .ready
        }

        // §19: Honest per-joint uncertainty (elevates near full extension & on fallback/low contact conf!)
        let cArmL = min(confs[11], confs[12], confs[13])
        let cArmR = min(confs[14], confs[15], confs[16])
        let uncL = min(28.0, 2.5 + 18.0 * pow(1.0 - cArmL, 2) + (finalElL.nearFullExtension ? 5.0 : 0.0) + (finalElL.didFallback ? 8.0 : 0.0))
        let uncR = min(28.0, 2.5 + 18.0 * pow(1.0 - cArmR, 2) + (finalElR.nearFullExtension ? 5.0 : 0.0) + (finalElR.didFallback ? 8.0 : 0.0))

        var errs: [Double] = []
        for j in 0..<17 where !syntheticJoints.contains(j) && confs[j] >= 0.35 && P[j].z > 30.0 {
            let up = K.cx + K.fx * (P[j].x / P[j].z)
            let vp = K.cy + K.fy * (P[j].y / P[j].z)
            errs.append(hypot(up - h36m2d[j].x, vp - h36m2d[j].y))
        }
        errs.sort()
        let medRep = errs.isEmpty ? 0.0 : errs[errs.count / 2]

        return PushUpStep31Output(
            jointsWorldCm: pWorldCm,
            jointsCamCm: P,
            h36mAssessment3D: assessment3D,
            contactPhase: phase,
            leftWristAnchor: wL,
            rightWristAnchor: wR,
            leftToeAnchor: tL,
            rightToeAnchor: tR,
            leftElbowDeg: elLDeg,
            rightElbowDeg: elRDeg,
            leftFlareDeg: flareL,
            rightFlareDeg: flareR,
            hipDeviationCm: hipDevCm,
            bodyLineAngleDeg: bodyLineAngle,
            handWidthRatio: handWidthRatio,
            elbowUncLeftDeg: uncL,
            elbowUncRightDeg: uncR,
            nearFullExtension: finalElL.nearFullExtension || finalElR.nearFullExtension,
            twoSphereFallbacks: fallbacks,
            branchFlipCount: flips,
            reprojMedianPx: medRep,
            solveMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        )
    }
}

// MARK: - Barbell Row Grip Tracker & Step 3.1 Solver (§9–§16, §20.3)

enum BarbellGripState: String {
    case preGrip
    case acquiringGrip
    case gripping
    case repositioningGrip
    case oneHandReleased
}

/// §10–§11: Estimates initial bilateral grip distance `d_grip` & applies Soft Huber (σ=4cm) bilateral constraint
/// WITHOUT constraining barbell translation, tilt, yaw, or L/R symmetry!
final class BarbellGripTracker {
    private var gripSamplesCm: [Double] = []
    private(set) var lockedGripCm: Double?
    private(set) var gripConfidence: Double = 0.0
    private(set) var state: BarbellGripState = .preGrip
    private var regripSamplesCm: [Double] = []

    func reset() {
        gripSamplesCm.removeAll()
        regripSamplesCm.removeAll()
        lockedGripCm = nil
        gripConfidence = 0.0
        state = .preGrip
    }

    func update(
        wristL: SIMD3<Double>,
        wristR: SIMD3<Double>,
        confL: Double,
        confR: Double,
        shoulderWidthCm: Double
    ) -> (targetGripCm: Double?, confidence: Double, state: BarbellGripState) {
        let obsDistCm = simd_length(wristL - wristR)
        let bothVisible = confL >= 0.55 && confR >= 0.55
        let validBand = obsDistCm >= max(24.0, shoulderWidthCm * 0.70) && obsDistCm <= min(115.0, shoulderWidthCm * 2.60)

        if confL < 0.25 && confR < 0.25 {
            state = .preGrip
            return (lockedGripCm, gripConfidence * 0.5, state)
        }
        if (confL < 0.25) != (confR < 0.25) {
            state = lockedGripCm != nil ? .gripping : .oneHandReleased
            return (lockedGripCm, gripConfidence * 0.75, state)
        }

        if lockedGripCm == nil {
            if bothVisible && validBand {
                gripSamplesCm.append(obsDistCm)
                if gripSamplesCm.count >= 8 {
                    let sorted = gripSamplesCm.sorted()
                    let med = sorted[sorted.count / 2]
                    let spread = sorted.last! - sorted.first!
                    if spread <= 14.0 {
                        lockedGripCm = med
                        gripConfidence = max(0.4, min(1.0, 1.0 - spread / 22.0))
                        state = .gripping
                    } else {
                        gripSamplesCm.removeFirst()
                        state = .acquiringGrip
                    }
                } else {
                    state = .acquiringGrip
                }
            } else {
                state = .preGrip
            }
        } else if let cur = lockedGripCm {
            // §11: Allow real user re-grip! If both high-conf wrists shift >10cm for 10 frames, update d_grip cleanly
            if confL >= 0.68 && confR >= 0.68 && validBand && abs(obsDistCm - cur) > 10.0 {
                regripSamplesCm.append(obsDistCm)
                state = .repositioningGrip
                if regripSamplesCm.count >= 10 {
                    let s = regripSamplesCm.sorted()
                    lockedGripCm = s[s.count / 2]
                    regripSamplesCm.removeAll()
                    state = .gripping
                }
            } else {
                regripSamplesCm.removeAll()
                state = .gripping
            }
        }
        return (lockedGripCm, gripConfidence, state)
    }

    /// Soft Huber bilateral grip-distance pull (σ = 4.0cm). Preserves bar translation, tilt, yaw & asymmetric pull!
    static func applySoftHuberGrip(
        wristL: inout SIMD3<Double>,
        wristR: inout SIMD3<Double>,
        confL: Double,
        confR: Double,
        targetGripCm: Double,
        gripConf: Double
    ) {
        let diff = wristL - wristR
        let d = simd_length(diff)
        guard d > 5.0 else { return }
        let err = d - targetGripCm
        let sigma = 4.0
        let huberW = abs(err) <= sigma ? 1.0 : (sigma / abs(err))
        let corr = (0.35 * gripConf * huberW * (err / d)) * diff
        // Move the MORE occluded wrist more, keeping the well-observed near wrist faithful to its 2D ray!
        let invL = 1.0 / max(confL * confL, 0.08)
        let invR = 1.0 / max(confR * confR, 0.08)
        let wL = invL / (invL + invR)
        let wR = invR / (invL + invR)
        wristL -= wL * corr
        wristR += wR * corr
    }
}

struct BarbellRowStep31Output {
    let jointsWorldCm: [SIMD3<Double>]
    let jointsCamCm: [SIMD3<Double>]
    let h36mAssessment3D: [SIMD3<Double>]
    let leftFoot: RigidFootResult?
    let rightFoot: RigidFootResult?
    let torsoForwardDeg: Double      // Completely unconstrained — preserves real Hip Hinge & Torso Swing Δθ!
    let leftElbowDeg: Double
    let rightElbowDeg: Double
    let elbowPullHeightCm: Double    // Mean elbow height relative to pelvis (for pull ROM)
    let gripWidthCm: Double
    let lockedGripWidthCm: Double?
    let barTiltDeg: Double           // Actual L/R wrist height tilt (preserved, NEVER forced horizontal!)
    let gripState: BarbellGripState
    let elbowUncLeftDeg: Double
    let elbowUncRightDeg: Double
    let twoSphereFallbacks: Int
    let branchFlipCount: Int
    let reprojMedianPx: Double
    let solveMs: Double
}

final class BarbellRowStep31Solver {
    /// §17.2: Configurable RAW pitch correction (OFF by default on hinged row until empirically validated).
    var applyRawPitchCorrection: Bool = false

    private let gripTracker = BarbellGripTracker()
    private let euro = OneEuro3DFilter(minCutoff: 4.5, beta: 0.08, dCutoff: 1.5)
    private var prevCamCm: [SIMD3<Double>]?
    private var prevElbowPlaneL: SIMD3<Double>?
    private var prevElbowPlaneR: SIMD3<Double>?
    private var prevKneePlaneL: SIMD3<Double>?
    private var prevKneePlaneR: SIMD3<Double>?

    func reset() {
        gripTracker.reset()
        euro.reset()
        prevCamCm = nil
        prevElbowPlaneL = nil; prevElbowPlaneR = nil
        prevKneePlaneL = nil; prevKneePlaneR = nil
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
    ) -> BarbellRowStep31Output {
        let t0 = CFAbsoluteTimeGetCurrent()
        let h36m2d = Step31PoseSolver.coco17ToH36M2D(coco17, headTop: headTop)

        var pw = raw3D.map { floor.rw * $0 }
        if applyRawPitchCorrection && floor.pitchCalibrated && abs(floor.calPitchRad) > 1e-4 {
            let cp = cos(floor.calPitchRad), sp = sin(floor.calPitchRad)
            pw = pw.map { SIMD3<Double>($0.x, cp * $0.y - sp * $0.z, sp * $0.y + cp * $0.z) }
        }

        // Personalized metric scale from limbs
        var ratios: [Double] = []
        for (a, b, L) in [(1, 2, smpl.thighCm), (4, 5, smpl.thighCm), (2, 3, smpl.shinCm), (5, 6, smpl.shinCm),
                          (11, 12, smpl.upperArmCm), (14, 15, smpl.upperArmCm)] {
            let d = simd_length(pw[b] - pw[a])
            if d > 1e-4 { ratios.append(L / d) }
        }
        ratios.sort()
        let scale = ratios.isEmpty ? 100.0 : ratios[ratios.count / 2]
        var pwCm = pw.map { $0 * scale }
        let minAnkY = min(pwCm[3].y, pwCm[6].y)
        let dAnkleCm = smpl.ankleHeightCm
        for i in 0..<17 { pwCm[i].y += (dAnkleCm - minAnkY) }

        let pCamRel = pwCm.map { floor.rwT * $0 }

        // Reuse Squat's 4-pt rigid feet anchors (§9)
        let anchorR = rightFoot.map { $0.ankleCamM * 100.0 }
        let anchorL = leftFoot.map { $0.ankleCamM * 100.0 }
        let cR = rightFoot != nil ? 1.0 : 0.0
        let cL = leftFoot != nil ? 1.0 : 0.0

        var shifts: [SIMD3<Double>] = []
        if let anchorR { shifts.append(anchorR - pCamRel[3]) }
        if let anchorL { shifts.append(anchorL - pCamRel[6]) }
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

        // Stance forward direction for knee hinge anti-hyperextension hint ONLY
        var bodyFwdCam = SIMD3<Double>(0, 0, -1)
        if let anchorR, let anchorL {
            let vRLH = (anchorL - anchorR) - simd_dot(anchorL - anchorR, nUp) * nUp
            if simd_length(vRLH) > 10.0 {
                var f = Step31PoseSolver.unit(simd_cross(nUp, Step31PoseSolver.unit(vRLH)))
                if simd_dot(f, SIMD3<Double>(0, 0, -1)) < 0 { f = -f }
                bodyFwdCam = f
            }
        }

        // Update grip tracker (§10)
        let gripRes = gripTracker.update(
            wristL: P[13], wristR: P[16],
            confL: confs[13], confR: confs[16],
            shoulderWidthCm: smpl.shoulderWidthCm
        )

        // Rigid limb bone specs (NO upright 92% rule, NO fixed torso angle, NO fixed hip/knee!)
        let rigidLimbs: [(Int, Int, Double, Double, Double)] = [
            (3, 2, smpl.shinCm, cR > 0.5 ? 0.03 : 0.5, cR > 0.5 ? 0.97 : 0.5),
            (6, 5, smpl.shinCm, cL > 0.5 ? 0.03 : 0.5, cL > 0.5 ? 0.97 : 0.5),
            (2, 1, smpl.thighCm, 0.45, 0.55),
            (5, 4, smpl.thighCm, 0.45, 0.55),
            (0, 1, smpl.hipWidthCm * 0.5, 0.5, 0.5),
            (0, 4, smpl.hipWidthCm * 0.5, 0.5, 0.5),
            (1, 4, smpl.hipWidthCm, 0.5, 0.5),
            (11, 12, smpl.upperArmCm, 0.35, 0.65),
            (12, 13, smpl.forearmCm, 0.40, 0.60),
            (14, 15, smpl.upperArmCm, 0.35, 0.65),
            (15, 16, smpl.forearmCm, 0.40, 0.60),
            (8, 9, smpl.neckLenCm, 0.4, 0.6),
            (9, 10, smpl.headLenCm, 0.4, 0.6),
        ]

        let syntheticJoints: Set<Int> = [0, 7, 8, 9]
        var fallbacks = 0
        var flips = 0

        for it in 0..<16 {
            if let anchorR { P[3] += 0.95 * (anchorR - P[3]) }
            if let anchorL { P[6] += 0.95 * (anchorL - P[6]) }

            for j in 0..<17 where !syntheticJoints.contains(j) {
                if (j == 3 && anchorR != nil) || (j == 6 && anchorL != nil) { continue }
                if confs[j] >= 0.30 {
                    let r = rays[j]
                    let depth = simd_dot(P[j], r)
                    if depth > 40.0 {
                        // NO upright hip attenuation! Pure occlusion-aware weighting.
                        let wj = (j == 1 || j == 4)
                            ? (0.40 * pow(confs[j], 3))
                            : (0.44 * min(1.0, confs[j]))
                        P[j] += wj * (depth * r - P[j])
                    }
                }
            }

            for j in 0..<17 {
                P[j] += 0.028 * (pPrior[j] - P[j])
                if let prev = prevCamCm { P[j] += 0.042 * (prev[j] - P[j]) }
            }

            // §11: Soft Bilateral Grip Distance Constraint (Huber σ = 4cm; bar translation & tilt 100% FREE!)
            if let targetGrip = gripRes.targetGripCm, gripRes.confidence >= 0.35 {
                var wL = P[13], wR = P[16]
                BarbellGripTracker.applySoftHuberGrip(
                    wristL: &wL, wristR: &wR,
                    confL: confs[13], confR: confs[16],
                    targetGripCm: targetGrip, gripConf: gripRes.confidence
                )
                P[13] = wL; P[16] = wR
            }

            for (ib, jb, target, wi, wj) in rigidLimbs {
                let diff = P[jb] - P[ib]
                let d = simd_length(diff)
                if d > 1e-4 {
                    let corr = ((d - target) / d) * diff
                    P[ib] += wi * corr
                    P[jb] -= wj * corr
                }
            }

            // Flexible trunk & shoulder bands (preserves hip hinge, spinal flexion, scapular retraction, torso rotation!)
            let tDiff = P[8] - P[0]
            let td = simd_length(tDiff)
            if td > 1e-4 {
                let clamped = max(smpl.torsoLenCm * 0.88, min(smpl.torsoLenCm * 1.08, td))
                if abs(td - clamped) > 1e-4 {
                    let corr = ((td - clamped) / td) * tDiff
                    P[0] += 0.45 * corr; P[8] -= 0.45 * corr
                }
            }
            let sDiff = P[11] - P[14]
            let sd = simd_length(sDiff)
            if sd > 1e-4 {
                let clamped = max(smpl.shoulderWidthCm * 0.85, min(smpl.shoulderWidthCm * 1.15, sd))
                if abs(sd - clamped) > 1e-4 {
                    let corr = ((sd - clamped) / sd) * sDiff
                    P[14] += 0.45 * corr; P[11] -= 0.45 * corr
                }
            }

            P[0] = 0.5 * (P[1] + P[4])
            P[8] = 0.5 * (P[11] + P[14])
            P[7] = 0.5 * (P[0] + P[8])

            // Two-Sphere Knees & Elbows (§15: elbows completely unconstrained — rear travel & asymmetry preserved!)
            if it == 11 || it == 15 {
                let knR = Step31TwoSphereSolver.solveJoint(
                    parent: P[1], child: P[3], lenA: smpl.thighCm, lenB: smpl.shinCm,
                    ray: rays[2], conf: confs[2], prior: P[2],
                    prevJoint: prevCamCm?[2], prevPlaneNormal: prevKneePlaneR, hingeForwardHint: bodyFwdCam
                )
                let knL = Step31TwoSphereSolver.solveJoint(
                    parent: P[4], child: P[6], lenA: smpl.thighCm, lenB: smpl.shinCm,
                    ray: rays[5], conf: confs[5], prior: P[5],
                    prevJoint: prevCamCm?[5], prevPlaneNormal: prevKneePlaneL, hingeForwardHint: bodyFwdCam
                )
                let elL = Step31TwoSphereSolver.solveJoint(
                    parent: P[11], child: P[13], lenA: smpl.upperArmCm, lenB: smpl.forearmCm,
                    ray: rays[12], conf: confs[12], prior: P[12],
                    prevJoint: prevCamCm?[12], prevPlaneNormal: prevElbowPlaneL, hingeForwardHint: nil
                )
                let elR = Step31TwoSphereSolver.solveJoint(
                    parent: P[14], child: P[16], lenA: smpl.upperArmCm, lenB: smpl.forearmCm,
                    ray: rays[15], conf: confs[15], prior: P[15],
                    prevJoint: prevCamCm?[15], prevPlaneNormal: prevElbowPlaneR, hingeForwardHint: nil
                )
                P[2] = knR.positionCamCm; P[5] = knL.positionCamCm
                P[12] = elL.positionCamCm; P[15] = elR.positionCamCm
                if it == 15 {
                    prevKneePlaneR = knR.bendPlaneNormal; prevKneePlaneL = knL.bendPlaneNormal
                    prevElbowPlaneL = elL.bendPlaneNormal; prevElbowPlaneR = elR.bendPlaneNormal
                    if elL.didFallback { fallbacks += 1 }
                    if elR.didFallback { fallbacks += 1 }
                    if elL.branchFlipped { flips += 1 }
                    if elR.branchFlipped { flips += 1 }
                }
            }

            // Floor non-penetration for feet
            for j in [3, 6] {
                let ya = simd_dot(nUp, P[j]) + hCamCm
                if ya < dAnkleCm - 1.0 { P[j] += ((dAnkleCm - 1.0) - ya) * nUp }
            }
        }

        // Causal 1-Euro filter + contact & Two-Sphere cleanup
        var pFilt = euro.filter(P, timestamp: timestamp)
        if anchorR != nil { pFilt[3] = P[3] }
        if anchorL != nil { pFilt[6] = P[6] }
        P = pFilt
        let finalElL = Step31TwoSphereSolver.solveJoint(
            parent: P[11], child: P[13], lenA: smpl.upperArmCm, lenB: smpl.forearmCm,
            ray: rays[12], conf: confs[12], prior: P[12],
            prevJoint: prevCamCm?[12], prevPlaneNormal: prevElbowPlaneL, hingeForwardHint: nil
        )
        let finalElR = Step31TwoSphereSolver.solveJoint(
            parent: P[14], child: P[16], lenA: smpl.upperArmCm, lenB: smpl.forearmCm,
            ray: rays[15], conf: confs[15], prior: P[15],
            prevJoint: prevCamCm?[15], prevPlaneNormal: prevElbowPlaneR, hingeForwardHint: nil
        )
        P[12] = finalElL.positionCamCm
        P[15] = finalElR.positionCamCm
        prevCamCm = P

        let pWorldCm = P.map { floor.camToWorldCm($0) }
        let pelCam = P[0]
        let assessment3D = P.map { ($0 - pelCam) / 100.0 }

        // Barbell Row Metrics (purely measured, 100% preserving torso swing & bar tilt!)
        let tv = pWorldCm[8] - pWorldCm[0]
        let tvHoriz = hypot(tv.x, tv.z)
        let torsoDeg = atan2(tvHoriz, max(tv.y, 1e-4)) * 180.0 / .pi
        let elLDeg = Step31PoseSolver.angle3D(pWorldCm[11], pWorldCm[12], pWorldCm[13])
        let elRDeg = Step31PoseSolver.angle3D(pWorldCm[14], pWorldCm[15], pWorldCm[16])
        let elbowPullCm = 0.5 * (pWorldCm[12].y + pWorldCm[15].y) - pWorldCm[0].y
        let gripW = simd_length(pWorldCm[13] - pWorldCm[16])
        let barDiff = pWorldCm[13] - pWorldCm[16]
        let barTiltDeg = atan2(barDiff.y, max(hypot(barDiff.x, barDiff.z), 1e-4)) * 180.0 / .pi

        let cArmL = min(confs[11], confs[12], confs[13])
        let cArmR = min(confs[14], confs[15], confs[16])
        let uncL = min(28.0, 2.5 + 18.0 * pow(1.0 - cArmL, 2) + (finalElL.nearFullExtension ? 5.0 : 0.0) + (finalElL.didFallback ? 8.0 : 0.0))
        let uncR = min(28.0, 2.5 + 18.0 * pow(1.0 - cArmR, 2) + (finalElR.nearFullExtension ? 5.0 : 0.0) + (finalElR.didFallback ? 8.0 : 0.0))

        var errs: [Double] = []
        for j in 0..<17 where !syntheticJoints.contains(j) && confs[j] >= 0.35 && P[j].z > 30.0 {
            let up = K.cx + K.fx * (P[j].x / P[j].z)
            let vp = K.cy + K.fy * (P[j].y / P[j].z)
            errs.append(hypot(up - h36m2d[j].x, vp - h36m2d[j].y))
        }
        errs.sort()
        let medRep = errs.isEmpty ? 0.0 : errs[errs.count / 2]

        return BarbellRowStep31Output(
            jointsWorldCm: pWorldCm,
            jointsCamCm: P,
            h36mAssessment3D: assessment3D,
            leftFoot: leftFoot,
            rightFoot: rightFoot,
            torsoForwardDeg: torsoDeg,
            leftElbowDeg: elLDeg,
            rightElbowDeg: elRDeg,
            elbowPullHeightCm: elbowPullCm,
            gripWidthCm: gripW,
            lockedGripWidthCm: gripRes.targetGripCm,
            barTiltDeg: barTiltDeg,
            gripState: gripRes.state,
            elbowUncLeftDeg: uncL,
            elbowUncRightDeg: uncR,
            twoSphereFallbacks: fallbacks,
            branchFlipCount: flips,
            reprojMedianPx: medRep,
            solveMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        )
    }
}
