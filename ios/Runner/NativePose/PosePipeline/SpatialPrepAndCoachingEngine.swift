import Foundation
import simd

// MARK: - Spatial Prep & Contextual AR Coaching State Machine
//
// Implements the BPT Minimal Spatial UX & Contextual AR Coaching design:
//   - 4-Step Exercise Prep Flow (Squat-first, extensible to Push-up / Barbell Row):
//       STEP 01: Full-body framing & Ground Plane + Neutral Pitch Lock
//       STEP 02: Locked non-drifting U-shaped Heel Alignment (independent L/R, hysteresis)
//       STEP 03: Toe-Out Direction Alignment (12°..38° outward, relaxed heel hold)
//       STEP 04: Completion feedback (Lime + checkmarks) -> automatic fade-out into exercising
//   - Conditional Top-Down Minimap (hidden by default; appears ONLY when user struggles >= 4s)
//   - Contextual AR Coaching during workout:
//       Normal posture -> ZERO AR overlays (clean camera view!)
//       Sustained fault + high observability -> single highest-priority localized Amber AR cue
//       Correction -> brief 0.75s BPT Lime flash -> fade-out

enum SpatialPrepStep: Int {
    case exercising = 0
    case spaceCalibration = 1
    case heelAlignment = 2
    case toeDirectionAlignment = 3
    case readyComplete = 4
}

enum FootAlignStatus: Equatable {
    case unaligned
    case needsAdjust
    case aligned
    case occluded
}

struct TargetFootPose {
    let heelWorldXZ: SIMD2<Double>    // Locked floor world (x, z) in meters
    let heelCamM: SIMD3<Double>       // Projected onto locked floor (y=0) in camera meters
    let toeForwardWorldXZ: SIMD2<Double> // Unit vector on floor XZ
    let targetYawRad: Double          // Target yaw in floor XZ
    let footLengthM: Double
    let footWidthM: Double
}

struct LiveFootPose {
    let heelWorldXZ: SIMD2<Double>
    let heelCamM: SIMD3<Double>
    let yawRad: Double
    let confidence: Double
    let heelErrCm: Double
    let deltaWorldXZCm: SIMD2<Double> // target - live in floor world cm
    let toeAngleErrDeg: Double        // signed error to target toe-out window (+ = rotate more outward)
    let status: FootAlignStatus
}

struct SpatialPrepSnapshot {
    let step: SpatialPrepStep
    let stepProgress: Double          // 0...1 real progress within active step
    let borderTraceProgress: Double   // 0...1 smooth 1.8s BPT Lime screen-border trace during STEP 01 hold
    let floorSweepProgress: Double    // 0...1 radial BPT Lime 3D floor-grid reveal wave ("스르륵 짠!") after STEP 01 lock
    let floorLockFlash: Double        // 0...1 brief Lime flash right when STEP 01 locks
    let fadeOutAlpha: Double          // 1 during prep, fades to 0 at end of STEP 04
    let showCornerBrackets: Bool
    let showFloorGrid: Bool
    let floorGridOpacity: Double
    let showFootMarkers: Bool
    let showToeArcs: Bool
    let showCheckmarks: Bool
    let showMinimap: Bool
    let isFullBodyFramed: Bool
    let koriMessageKey: String
    let koriMessageKo: String
    let koriMessageEn: String
    let koriVoiceTriggerId: String?   // Changes only when a new spoken line should be played
    let targetLeft: TargetFootPose?
    let targetRight: TargetFootPose?
    let liveLeft: LiveFootPose?
    let liveRight: LiveFootPose?
    let stanceForwardWorldXZ: SIMD2<Double>
    let stanceRightWorldXZ: SIMD2<Double> // User's right -> left lateral unit vector in floor XZ
    let sessionOriginWorldXZ: SIMD2<Double>
}

// MARK: - Contextual AR Coaching Types

enum CoachingSide: String, Equatable {
    case left, right
}

enum ContextualARCue: Equatable {
    case kneeValgus(side: CoachingSide)
    case heelLift(side: CoachingSide)
    case hipShift(shiftTowardLeft: Bool)
    case depthTarget(targetHipYCm: Double)

    var priority: Int {
        switch self {
        case .kneeValgus: return 1
        case .heelLift: return 2
        case .hipShift: return 3
        case .depthTarget: return 4
        }
    }

    var feedbackKey: String {
        switch self {
        case .kneeValgus: return "squat_knee_valgus"
        case .heelLift: return "squat_heel_rise"
        case .hipShift: return "squat_hip_shift"
        case .depthTarget: return "squat_shallow"
        }
    }
}

enum ContextualARPhase: Equatable {
    case idle
    case guiding(ContextualARCue)
    case corrected(ContextualARCue)
}

struct ContextualARSnapshot {
    let phase: ContextualARPhase
    let alpha: Double                  // Smooth 0...1 fade
    let cue: ContextualARCue?
    let isSuccessFlash: Bool           // True during brief Lime correction confirmation
    // Live 3D anchors in camera meters for exact perspective projection
    let kneeLeftCamM: SIMD3<Double>?
    let kneeRightCamM: SIMD3<Double>?
    let ankleLeftCamM: SIMD3<Double>?
    let ankleRightCamM: SIMD3<Double>?
    let heelLeftCamM: SIMD3<Double>?
    let heelRightCamM: SIMD3<Double>?
    let pelvisCamM: SIMD3<Double>?
    let toeDirLeftCam: SIMD3<Double>?  // Real 3D toe direction in camera frame
    let toeDirRightCam: SIMD3<Double>?
    let stanceLatCam: SIMD3<Double>?   // User R->L horizontal lateral axis in camera frame
    let nUpCam: SIMD3<Double>
    let floorOriginCamM: SIMD3<Double>
    let floorHCamM: Double
    let liveFeedbackKey: String?       // Verified high-confidence live Cory cue (NEVER unverified shadow rules)
    var shadowFeedbackKeys: [String] = [] // Unverified Step 3.1 rep-end warnings logged in shadow mode only
    var diagnosticSummary: String? = nil  // Structured Section-5 warning evidence log line
}

// MARK: - Engine Implementation

final class SpatialPrepAndCoachingEngine {
    let exercise: NativePoseExercise

    // Prep state
    private let holdDurationSec: Double = 1.65
    private let footConfirmDurationSec: Double = 1.35
    private let floorSweepSec: Double = 1.25
    private(set) var step: SpatialPrepStep = .spaceCalibration
    private var stepEnteredAt: Double = 0
    private var holdStartedAt: Double?
    private var holdProgress: Double = 0
    private var footConfirmStartedAt: Double?
    private var footConfirmProgress: Double = 0
    private var prevShoulderMid: SIMD2<Double>?
    private var floorLockedAt: Double?
    private var readyEnteredAt: Double?
    private var lockedTargetLeft: TargetFootPose?
    private var lockedTargetRight: TargetFootPose?
    private var lockedStanceFwdXZ = SIMD2<Double>(0, -1)
    private var lockedStanceLatXZ = SIMD2<Double>(1, 0) // R -> L
    private var lockedOriginXZ = SIMD2<Double>(0, 2.0)

    // Alignment hysteresis & stability counters
    private var leftHeelAligned = false
    private var rightHeelAligned = false
    private var leftToeAligned = false
    private var rightToeAligned = false
    private var bothHeelsHoldFrames = 0
    private var bothToesHoldFrames = 0

    // Conditional minimap struggle detector
    private var showMinimap = false
    private var errorHistory: [(t: Double, err: Double)] = []
    private var lastVoiceKey: String = ""
    private var lastVoiceTime: Double = -10.0

    // Contextual AR Coaching state
    private var arPhase: ContextualARPhase = .idle
    private var arPhaseChangedAt: Double = 0
    private var candidateCue: ContextualARCue?
    private var candidateStreak = 0
    private var cleanStreak = 0
    private var lastCoachFeedbackTime: Double = -10.0
    private var pendingDepthCueHipYCm: Double?
    private var currentRepMinKneeDeg: Double = 180.0
    private var currentRepMinHipMinusKneeCm: Double = 99.0
    private var currentRepHighConfFrames = 0
    private var wasInSquatRep = false
    private var repStartAt: Double = 0
    private var repBottomAt: Double = 0
    private var repBottomTorsoDeg: Double = 0
    private var repMaxTorsoDeg: Double = 0
    private var repBottomHipYCm: Double = 999.0
    private var repBottomShYCm: Double = 999.0
    private var repEarlyAscentFrames = 0
    private var repHipsFirstFired = false
    private var repMaxDropCm: Double = 0
    private var standingHipYSamples: [Double] = []

    // Step 3.1 set/rep warning telemetry (single source of truth for Squat on-device warnings & worstJoint)
    private(set) var setWarningCounts: [String: Int] = [:]
    private(set) var completedRepWarnings: [[String]] = []
    private var currentRepWarnings: Set<String> = []

    init(exercise: NativePoseExercise) {
        self.exercise = exercise
        self.step = (exercise == .squat) ? .spaceCalibration : .exercising
    }

    func resetPrep() {
        step = (exercise == .squat) ? .spaceCalibration : .exercising
        stepEnteredAt = 0
        holdStartedAt = nil
        holdProgress = 0
        footConfirmStartedAt = nil
        footConfirmProgress = 0
        prevShoulderMid = nil
        floorLockedAt = nil
        readyEnteredAt = nil
        lockedTargetLeft = nil
        lockedTargetRight = nil
        leftHeelAligned = false
        rightHeelAligned = false
        leftToeAligned = false
        rightToeAligned = false
        bothHeelsHoldFrames = 0
        bothToesHoldFrames = 0
        showMinimap = false
        errorHistory.removeAll()
        lastVoiceKey = ""
        resetCoaching()
    }

    func resetCoaching() {
        arPhase = .idle
        candidateCue = nil
        candidateStreak = 0
        cleanStreak = 0
        pendingDepthCueHipYCm = nil
        currentRepMinKneeDeg = 180.0
        currentRepMinHipMinusKneeCm = 99.0
        currentRepHighConfFrames = 0
        wasInSquatRep = false
        repMaxDropCm = 0
        repHipsFirstFired = false
        repEarlyAscentFrames = 0
        standingHipYSamples.removeAll()
        setWarningCounts.removeAll()
        completedRepWarnings.removeAll()
        currentRepWarnings.removeAll()
    }

    /// Skip prep straight to exercising (e.g., for non-squat exercises or second set)
    func enterExercisingImmediately() {
        step = .exercising
        showMinimap = false
    }

    // MARK: - Prep Update

    func updatePrep(
        now: Double,
        coco17: [PoseKeypoint],
        headTop: PoseKeypoint?,
        imageWidth: Double,
        imageHeight: Double,
        intrinsics K: CalibrationStore.Intrinsics,
        floor: inout LockedFloorState,
        floorCalibrator: LockedFloorCalibrator,
        gravity: SIMD3<Double>?,
        leftFoot: RigidFootResult?,
        rightFoot: RigidFootResult?,
        smpl: Step31SMPLProfile
    ) -> SpatialPrepSnapshot {
        if stepEnteredAt == 0 { stepEnteredAt = now }

        // Non-squat exercises stay on standard flow for now (Phase 1 priority is Squat per spec §18)
        if exercise != .squat {
            step = .exercising
        }

        // Full-body framing check: tolerant of real room distances (only reject if ankles are literally clipped off!)
        let hasBody = coco17.count == 17
            && [5, 6, 11, 12, 13, 14].allSatisfy { coco17[$0].confidence >= 0.40 }
            && [15, 16].allSatisfy { coco17[$0].confidence >= 0.28 }
        let topY = min(headTop?.confidence ?? 0 >= 0.35 ? headTop!.y : coco17[0].y,
                       min(coco17[5].y, coco17[6].y))
        let ankleMaxY = hasBody ? max(coco17[15].y, coco17[16].y) : imageHeight
        let feetTooLow = hasBody && ankleMaxY >= imageHeight * 0.975
        let inFrameY = hasBody && topY > imageHeight * 0.015 && !feetTooLow
        let minX = hasBody ? min(coco17[5].x, coco17[6].x, coco17[15].x, coco17[16].x) : 0
        let maxX = hasBody ? max(coco17[5].x, coco17[6].x, coco17[15].x, coco17[16].x) : imageWidth
        let inFrameX = hasBody && minX > imageWidth * 0.02 && maxX < imageWidth * 0.98
        let isFramed = inFrameY && inFrameX

        // Stillness check for smooth Lime screen-border hold
        var isStill = true
        if hasBody {
            let shMid = SIMD2((coco17[5].x + coco17[6].x) * 0.5, (coco17[5].y + coco17[6].y) * 0.5)
            if let prev = prevShoulderMid {
                isStill = simd_length(shMid - prev) <= 11.5
            }
            prevShoulderMid = shMid
        }

        // Facing front check during STEP 01 (tolerant of slight natural angle)
        let shSpanPx = hasBody ? abs(coco17[5].x - coco17[6].x) : 0
        let torsoPx = hasBody ? max(1.0, abs((coco17[11].y + coco17[12].y) * 0.5 - (coco17[5].y + coco17[6].y) * 0.5)) : 1.0
        let isFacingFront = hasBody && (shSpanPx / torsoPx >= 0.18)

        var msgKey = "prep_stand"
        var msgKo = "운동할 자리에 가만히 서 있어 줘!"
        var msgEn = "Stand still in your workout spot!"
        var progress = 0.0
        var borderProgress = 0.0
        var sweepProgress = 0.0
        var floorFlash = 0.0
        var fadeAlpha = 1.0
        var liveL: LiveFootPose?
        var liveR: LiveFootPose?

        switch step {
        case .spaceCalibration:
            if let lockedAt = floorLockedAt {
                // Floor locked after full 1.8s hold -> play 1.05s radial BPT Lime floor-grid sweep ("스르륵 짠!")
                let dtSweep = now - lockedAt
                sweepProgress = min(1.0, dtSweep / floorSweepSec)
                borderProgress = 1.0
                floorFlash = max(0.0, 1.0 - sweepProgress)
                progress = 1.0
                msgKey = "prep_floor_ok"
                msgKo = "좋아, 운동할 자리 확인했어!"
                msgEn = "Got it! Workout space locked."
                if dtSweep >= floorSweepSec {
                    step = .heelAlignment
                    stepEnteredAt = now
                    errorHistory.removeAll()
                    showMinimap = false
                }
            } else if feetTooLow {
                holdStartedAt = nil; holdProgress = 0
                msgKey = "prep_step_back_feet"
                msgKo = "발이 아래에 가려져! 조금만 뒤로 가 줘!"
                msgEn = "Step back so your feet show above the guide!"
                progress = 0.08
            } else if !hasBody || !isFramed {
                holdStartedAt = nil; holdProgress = 0
                msgKey = "prep_step_back"
                msgKo = "머리부터 발끝까지 다 보여야 해. 조금만 뒤로 가 줘!"
                msgEn = "Step back a little so I can see you head to toe!"
                progress = 0.08
            } else if !isFacingFront {
                holdStartedAt = nil; holdProgress = 0
                msgKey = "prep_face_front"
                msgKo = "운동할 자리에 서서 나를 정면으로 바라봐 줘!"
                msgEn = "Face me straight on from your workout spot!"
                progress = 0.14
            } else {
                // Framed & facing front: hold still for full 1.8s tracing BPT Lime screen border!
                if isStill {
                    if holdStartedAt == nil { holdStartedAt = now }
                    let timeP = min(1.0, (now - (holdStartedAt ?? now)) / holdDurationSec)
                    holdProgress = timeP
                } else {
                    holdProgress = max(0.0, holdProgress - 0.12)
                    holdStartedAt = now - holdProgress * holdDurationSec
                }
                borderProgress = holdProgress
                progress = max(0.15, holdProgress)
                if holdProgress < 0.35 {
                    msgKey = "prep_stand_still"
                    msgKo = "운동할 자리에 가만히 서 있어 줘!"
                    msgEn = "Hold still in your workout spot!"
                } else {
                    msgKey = "prep_hold_still"
                    msgKo = "좋아! 잠깐만 그대로 있어 줘."
                    msgEn = "Nice! Hold still for a second."
                }
                if holdProgress >= 1.0 {
                    // Guarantee floor lock after full 1.65s hold (never deadlock STEP 01!)
                    if !floor.isLocked {
                        floor = floorCalibrator.forceLockIfNeeded(currentFloor: floor, gravity: gravity)
                    }
                    floorLockedAt = now
                    lockFootTargets(
                        floor: floor,
                        smpl: smpl,
                        leftFoot: leftFoot,
                        rightFoot: rightFoot,
                        K: K,
                        imageHeight: imageHeight
                    )
                }
            }

        case .heelAlignment:
            guard let tL = lockedTargetLeft, let tR = lockedTargetRight else {
                lockFootTargets(
                    floor: floor,
                    smpl: smpl,
                    leftFoot: leftFoot,
                    rightFoot: rightFoot,
                    K: K,
                    imageHeight: imageHeight
                )
                break
            }
            let (lPose, rPose) = evaluateFeet(
                leftFoot: leftFoot, rightFoot: rightFoot,
                targetL: tL, targetR: tR, floor: floor,
                isToePhase: false
            )
            liveL = lPose; liveR = rPose

            let bothAligned = (lPose.status == .aligned && rPose.status == .aligned)
            if bothAligned {
                bothHeelsHoldFrames += 1
            } else {
                bothHeelsHoldFrames = max(0, bothHeelsHoldFrames - 2)
            }
            let alignedCount = (lPose.status == .aligned ? 0.45 : 0.0) + (rPose.status == .aligned ? 0.45 : 0.0)
            progress = min(1.0, alignedCount + 0.10 * min(1.0, Double(bothHeelsHoldFrames) / 8.0))

            // Conditional minimap check (struggling >= 4.0s without converging)
            let combinedErr = lPose.heelErrCm + rPose.heelErrCm
            updateMinimapVisibility(now: now, err: combinedErr, alreadyAligned: bothAligned)

            // Specific Cory guidance matching spec §8.4 & §11.7 & §16.2
            if lPose.status == .occluded || rPose.status == .occluded {
                msgKey = "prep_foot_occluded"
                msgKo = "발이 잘 안 보여. 발끝까지 보이게 조금만 움직여 줘."
                msgEn = "I can't see your feet clearly. Adjust slightly so both feet show."
            } else if showMinimap {
                msgKey = "prep_minimap_help"
                msgKo = "조금 헷갈리지? 위에서 보면 더 쉬울 거야!"
                msgEn = "A bit tricky? The top view makes it easier!"
            } else if bothAligned {
                msgKey = "prep_heels_ok"
                msgKo = "딱 맞았어! 이제 발끝만 맞춰 보자."
                msgEn = "Spot on! Now let's align your toes."
            } else if lPose.status == .aligned && rPose.status != .aligned {
                msgKey = "prep_adjust_right_heel"
                msgKo = directionalFootCue(isLeft: false, deltaXZCm: rPose.deltaWorldXZCm)
                msgEn = "Nice! Now line up your right heel."
            } else if rPose.status == .aligned && lPose.status != .aligned {
                msgKey = "prep_adjust_left_heel"
                msgKo = directionalFootCue(isLeft: true, deltaXZCm: lPose.deltaWorldXZCm)
                msgEn = "Nice! Now line up your left heel."
            } else {
                msgKey = "prep_align_heels"
                msgKo = "이제 양발 뒤꿈치를 가이드에 맞춰 줘!"
                msgEn = "Line up both heels with the floor guides!"
            }

            if bothHeelsHoldFrames >= 8 {
                step = .toeDirectionAlignment
                stepEnteredAt = now
                bothToesHoldFrames = 0
                footConfirmStartedAt = nil
                footConfirmProgress = 0
                errorHistory.removeAll()
                showMinimap = false
            }

        case .toeDirectionAlignment:
            guard let tL = lockedTargetLeft, let tR = lockedTargetRight else { break }
            let (lPose, rPose) = evaluateFeet(
                leftFoot: leftFoot, rightFoot: rightFoot,
                targetL: tL, targetR: tR, floor: floor,
                isToePhase: true
            )
            liveL = lPose; liveR = rPose

            // Only bounce back to STEP 02 if a heel drifted FAR (> 18cm) continuously (spec §9.5)
            if lPose.status != .occluded && rPose.status != .occluded && max(lPose.heelErrCm, rPose.heelErrCm) > 18.0 {
                leftHeelAligned = false; rightHeelAligned = false
                bothHeelsHoldFrames = 0
                footConfirmStartedAt = nil
                footConfirmProgress = 0
                step = .heelAlignment
                stepEnteredAt = now
                break
            }

            let bothToesOk = (lPose.status == .aligned && rPose.status == .aligned)
            if bothToesOk {
                if footConfirmStartedAt == nil { footConfirmStartedAt = now }
                footConfirmProgress = min(1.0, (now - (footConfirmStartedAt ?? now)) / footConfirmDurationSec)
                bothToesHoldFrames += 1
            } else {
                footConfirmProgress = max(0.0, footConfirmProgress - 0.10)
                footConfirmStartedAt = footConfirmProgress > 0.01 ? (now - footConfirmProgress * footConfirmDurationSec) : nil
                bothToesHoldFrames = max(0, bothToesHoldFrames - 1)
            }
            borderProgress = footConfirmProgress
            let toePart = (lPose.status == .aligned ? 0.35 : 0.0) + (rPose.status == .aligned ? 0.35 : 0.0)
            progress = min(1.0, toePart + 0.30 * footConfirmProgress)

            let combinedAngErr = abs(lPose.toeAngleErrDeg) + abs(rPose.toeAngleErrDeg)
            updateMinimapVisibility(now: now, err: combinedAngErr, alreadyAligned: bothToesOk)

            if lPose.status == .occluded || rPose.status == .occluded {
                msgKey = "prep_foot_occluded"
                msgKo = "발이 잘 안 보여. 잠깐만 위치를 확인할게."
                msgEn = "Hold on, checking your feet position."
            } else if showMinimap {
                msgKey = "prep_minimap_toe"
                msgKo = "조금 헷갈리지? 위에서 보면서 발끝만 살짝 돌려 줘!"
                msgEn = "Check the top view and turn your toes slightly!"
            } else if bothToesOk {
                msgKey = "prep_foot_confirm_hold"
                msgKo = "딱 좋아! 잠깐만 그대로 있어 줘."
                msgEn = "Perfect! Hold that stance for a second."
            } else if lPose.status == .aligned && rPose.status != .aligned {
                msgKey = rPose.toeAngleErrDeg >= 0 ? "prep_right_toe_out" : "prep_right_toe_in"
                msgKo = rPose.toeAngleErrDeg >= 0 ? "오른발 끝을 조금 더 바깥으로 돌려 봐." : "오른발 끝은 살짝 안쪽으로 돌려 줘."
                msgEn = rPose.toeAngleErrDeg >= 0 ? "Turn your right toes out a bit." : "Turn your right toes slightly inward."
            } else if rPose.status == .aligned && lPose.status != .aligned {
                msgKey = lPose.toeAngleErrDeg >= 0 ? "prep_left_toe_out" : "prep_left_toe_in"
                msgKo = lPose.toeAngleErrDeg >= 0 ? "왼발 끝을 조금 더 바깥으로 돌려 봐." : "왼발 끝은 살짝 안쪽으로 돌려 줘."
                msgEn = lPose.toeAngleErrDeg >= 0 ? "Turn your left toes out a bit." : "Turn your left toes slightly inward."
            } else {
                msgKey = "prep_align_toes"
                msgKo = "좋아! 이제 발끝만 살짝 바깥으로 돌려 줘!"
                msgEn = "Great! Now point your toes slightly outward!"
            }

            if footConfirmProgress >= 1.0 {
                step = .readyComplete
                readyEnteredAt = now
                showMinimap = false
            }

        case .readyComplete:
            progress = 1.0
            borderProgress = 1.0
            msgKey = "prep_ready_start"
            msgKo = "딱 좋아! 이제 시작해 보자!"
            msgEn = "Perfect! Let's begin!"
            let dt = now - (readyEnteredAt ?? now)
            // Keep steady Lime + checkmarks briefly (0.65s), then smoothly fade out over 0.35s into exercising!
            if dt > 0.65 {
                fadeAlpha = max(0.0, 1.0 - (dt - 0.65) / 0.35)
            }
            if dt >= 1.00 {
                step = .exercising
                fadeAlpha = 0.0
            }

        case .exercising:
            progress = 1.0
            fadeAlpha = 0.0
            msgKey = ""
            msgKo = ""
            msgEn = ""
        }

        // Voice trigger debounce (never repeat same cue or talk over itself every frame)
        var voiceId: String? = nil
        if step != .exercising, !msgKey.isEmpty {
            let cooldown: Double = (msgKey == lastVoiceKey) ? 6.5 : 1.4
            if now - lastVoiceTime >= cooldown {
                lastVoiceKey = msgKey
                lastVoiceTime = now
                voiceId = "\(msgKey)_\(Int(now * 10))"
            }
        }

        let gridOpacity: Double = {
            switch step {
            case .spaceCalibration:
                return floor.lockProgress > 0.25 ? (0.14 + 0.14 * floor.lockProgress) : 0.0
            case .heelAlignment:
                return 0.26
            case .toeDirectionAlignment:
                return 0.14
            case .readyComplete:
                return 0.12 * fadeAlpha
            case .exercising:
                return 0.0
            }
        }()

        let showMarkersNow = (step == .heelAlignment || step == .toeDirectionAlignment || step == .readyComplete)
            || (step == .spaceCalibration && floorLockedAt != nil && sweepProgress >= 0.55)

        return SpatialPrepSnapshot(
            step: step,
            stepProgress: progress,
            borderTraceProgress: borderProgress,
            floorSweepProgress: sweepProgress,
            floorLockFlash: floorFlash,
            fadeOutAlpha: fadeAlpha,
            showCornerBrackets: step == .spaceCalibration && floorLockedAt == nil,
            showFloorGrid: gridOpacity > 0.005 || sweepProgress > 0.001,
            floorGridOpacity: gridOpacity,
            showFootMarkers: showMarkersNow,
            showToeArcs: step == .toeDirectionAlignment,
            showCheckmarks: step == .readyComplete,
            showMinimap: showMinimap && (step == .heelAlignment || step == .toeDirectionAlignment),
            isFullBodyFramed: isFramed,
            koriMessageKey: msgKey,
            koriMessageKo: msgKo,
            koriMessageEn: msgEn,
            koriVoiceTriggerId: voiceId,
            targetLeft: lockedTargetLeft,
            targetRight: lockedTargetRight,
            liveLeft: liveL,
            liveRight: liveR,
            stanceForwardWorldXZ: lockedStanceFwdXZ,
            stanceRightWorldXZ: lockedStanceLatXZ,
            sessionOriginWorldXZ: lockedOriginXZ
        )
    }

    private func lockFootTargets(
        floor: LockedFloorState,
        smpl: Step31SMPLProfile,
        leftFoot: RigidFootResult?,
        rightFoot: RigidFootResult?,
        K: CalibrationStore.Intrinsics,
        imageHeight: Double
    ) {
        // Lock session origin on floor XZ (NEVER drifts while user moves feet!)
        let origW = floor.rw * floor.originFloorCamM
        lockedOriginXZ = SIMD2<Double>(origW.x, origW.z)

        // Target camera-to-body oblique angle: ~42° (sweet spot keeping both knees, hips, and heels clearly observable!)
        let obliqueRad = -Double.pi * 0.5 - (42.0 * .pi / 180.0)
        let fwdXZ = simd_normalize(SIMD2<Double>(cos(obliqueRad), sin(obliqueRad)))
        var latRtoL = simd_normalize(SIMD2<Double>(-fwdXZ.y, fwdXZ.x))
        if let lF = leftFoot, let rF = rightFoot {
            let lW = floor.rw * lF.ankleCamM
            let rW = floor.rw * rF.ankleCamM
            let obsRtoL = SIMD2<Double>(lW.x - rW.x, lW.z - rW.z)
            if simd_length(obsRtoL) > 0.05 && simd_dot(latRtoL, obsRtoL) < 0 {
                latRtoL = -latRtoL
            }
        }
        lockedStanceFwdXZ = fwdXZ
        lockedStanceLatXZ = latRtoL

        // Natural comfortable squat heel-center spacing (~26-28cm heel-to-heel => ~38cm outer shoe width!)
        let stanceWidthM = max(0.22, min(0.30, (smpl.hipWidthCm * 0.85) / 100.0))
        let halfW = stanceWidthM * 0.5
        let footLenM = smpl.heightCm * 0.150 / 100.0
        let footWidM = footLenM * 0.39

        // Natural comfortable toe-out: 16° outward for each foot
        let toeOutRad = 16.0 * .pi / 180.0
        let toeDirL = simd_normalize(cos(toeOutRad) * fwdXZ + sin(toeOutRad) * latRtoL)
        let toeDirR = simd_normalize(cos(toeOutRad) * fwdXZ - sin(toeOutRad) * latRtoL)

        func floorXZToCamM(_ xz: SIMD2<Double>) -> SIMD3<Double> {
            floor.rwT * SIMD3<Double>(xz.x, -floor.hCamM, xz.y)
        }
        func projectV(_ xz: SIMD2<Double>) -> Double {
            let c = floorXZToCamM(xz)
            guard c.z > 0.15 else { return imageHeight * 2.0 }
            return K.cy + K.fy * (c.y / c.z)
        }

        // Lock target feet RIGHT ON user's actual final stationary feet (NEVER pull user closer to camera!)
        var centerXZ: SIMD2<Double>
        if let lF = leftFoot, let rF = rightFoot {
            let lW = floor.rw * lF.heelCamM
            let rW = floor.rw * rF.heelCamM
            centerXZ = SIMD2<Double>(0.5 * (lW.x + rW.x), 0.5 * (lW.z + rW.z))
        } else {
            centerXZ = lockedOriginXZ
        }
        for _ in 0..<13 {
            let hL = centerXZ + halfW * latRtoL
            let hR = centerXZ - halfW * latRtoL
            let tL = hL + footLenM * toeDirL
            let tR = hR + footLenM * toeDirR
            let maxV = max(projectV(hL), projectV(hR), projectV(tL), projectV(tR))
            if maxV <= imageHeight * 0.85 {
                break
            }
            centerXZ.y += 0.05 // +5cm further into room (+Z world) ONLY if feet would be behind Cory!
        }
        lockedOriginXZ = centerXZ

        let heelLXZ = centerXZ + halfW * latRtoL
        let heelRXZ = centerXZ - halfW * latRtoL

        lockedTargetLeft = TargetFootPose(
            heelWorldXZ: heelLXZ,
            heelCamM: floorXZToCamM(heelLXZ),
            toeForwardWorldXZ: toeDirL,
            targetYawRad: atan2(toeDirL.y, toeDirL.x),
            footLengthM: footLenM,
            footWidthM: footWidM
        )
        lockedTargetRight = TargetFootPose(
            heelWorldXZ: heelRXZ,
            heelCamM: floorXZToCamM(heelRXZ),
            toeForwardWorldXZ: toeDirR,
            targetYawRad: atan2(toeDirR.y, toeDirR.x),
            footLengthM: footLenM,
            footWidthM: footWidM
        )
    }

    private func evaluateFeet(
        leftFoot: RigidFootResult?,
        rightFoot: RigidFootResult?,
        targetL: TargetFootPose,
        targetR: TargetFootPose,
        floor: LockedFloorState,
        isToePhase: Bool
    ) -> (LiveFootPose, LiveFootPose) {
        func evalOne(_ foot: RigidFootResult?, target: TargetFootPose, isLeft: Bool,
                     heelWasAligned: inout Bool, toeWasAligned: inout Bool) -> LiveFootPose {
            guard let foot, foot.confidence >= 0.32 else {
                return LiveFootPose(
                    heelWorldXZ: target.heelWorldXZ, heelCamM: target.heelCamM,
                    yawRad: target.targetYawRad, confidence: foot?.confidence ?? 0,
                    heelErrCm: 0, deltaWorldXZCm: .zero, toeAngleErrDeg: 0,
                    status: .occluded
                )
            }
            let hW = floor.rw * foot.heelCamM
            let hXZ = SIMD2<Double>(hW.x, hW.z)
            let deltaCm = (target.heelWorldXZ - hXZ) * 100.0
            let errCm = simd_length(deltaCm)

            // Hysteresis for heel alignment (enter <= 10cm, leave > 14.5cm for realistic 2m monocular comfort)
            if heelWasAligned {
                if errCm > 14.5 { heelWasAligned = false }
            } else {
                if errCm <= 10.0 { heelWasAligned = true }
            }

            // Compute outward toe angle relative to stance forward
            let footFwd = SIMD2<Double>(cos(foot.yawRad), sin(foot.yawRad))
            let outwardAxis = isLeft ? lockedStanceLatXZ : -lockedStanceLatXZ
            let outwardDeg = atan2(simd_dot(footFwd, outwardAxis), max(1e-4, simd_dot(footFwd, lockedStanceFwdXZ))) * 180.0 / .pi
            // Acceptable personalized toe-out range: 6°..36° outward (hysteresis 3°..40° once aligned)
            let minOk = toeWasAligned ? 3.0 : 6.0
            let maxOk = toeWasAligned ? 40.0 : 36.0
            let toeErrDeg: Double
            if outwardDeg < minOk {
                toeErrDeg = 16.0 - outwardDeg // positive = turn outward
                toeWasAligned = false
            } else if outwardDeg > maxOk {
                toeErrDeg = 16.0 - outwardDeg // negative = turn inward
                toeWasAligned = false
            } else {
                toeErrDeg = 0.0
                toeWasAligned = true
            }

            let status: FootAlignStatus
            if isToePhase {
                status = toeWasAligned ? .aligned : .needsAdjust
            } else {
                status = heelWasAligned ? .aligned : (errCm > 12.0 ? .needsAdjust : .unaligned)
            }

            let liveFloorHeelCamM = floor.rwT * SIMD3<Double>(hXZ.x, -floor.hCamM, hXZ.y)
            return LiveFootPose(
                heelWorldXZ: hXZ,
                heelCamM: liveFloorHeelCamM,
                yawRad: foot.yawRad,
                confidence: foot.confidence,
                heelErrCm: errCm,
                deltaWorldXZCm: deltaCm,
                toeAngleErrDeg: toeErrDeg,
                status: status
            )
        }

        let l = evalOne(leftFoot, target: targetL, isLeft: true, heelWasAligned: &leftHeelAligned, toeWasAligned: &leftToeAligned)
        let r = evalOne(rightFoot, target: targetR, isLeft: false, heelWasAligned: &rightHeelAligned, toeWasAligned: &rightToeAligned)
        return (l, r)
    }

    private func directionalFootCue(isLeft: Bool, deltaXZCm: SIMD2<Double>) -> String {
        let footName = isLeft ? "왼발" : "오른발"
        let latAxis = isLeft ? lockedStanceLatXZ : -lockedStanceLatXZ
        let outCm = simd_dot(deltaXZCm, latAxis)
        let fwdCm = simd_dot(deltaXZCm, lockedStanceFwdXZ)
        if abs(outCm) >= abs(fwdCm) {
            return outCm >= 0 ? "\(footName)만 조금 더 바깥으로 옮겨 봐." : "\(footName)을 살짝 안쪽으로 옮겨 줘."
        } else {
            return fwdCm >= 0 ? "\(footName)을 살짝 앞으로 옮겨 줘." : "\(footName)을 살짝 뒤로 옮겨 줘."
        }
    }

    private func updateMinimapVisibility(now: Double, err: Double, alreadyAligned: Bool) {
        // Replaced abstract top-down minimap with always-on top live zoomed foot magnifier during STEP 02-03!
        showMinimap = false
        errorHistory.removeAll()
    }

    // MARK: - Contextual AR Coaching Update (During Exercising)

    func updateCoaching(
        now: Double,
        pose: Step31PoseOutput,
        floor: LockedFloorState
    ) -> ContextualARSnapshot {
        let minKnee = min(pose.leftKneeAngleDeg, pose.rightKneeAngleDeg)
        let avgKnee = 0.5 * (pose.leftKneeAngleDeg + pose.rightKneeAngleDeg)
        if avgKnee >= 158.0 {
            standingHipYSamples.append(pose.hipHeightCm)
            if standingHipYSamples.count > 30 { standingHipYSamples.removeFirst() }
        }
        let standHipY: Double = {
            guard !standingHipYSamples.isEmpty else { return 90.0 }
            let s = standingHipYSamples.sorted()
            return s[s.count / 2]
        }()
        let hipDropCm = standHipY - pose.hipHeightCm
        let inSquat = (avgKnee < 145.0) || (hipDropCm > 10.0)
        var repEndFeedbackKey: String? = nil

        // Bilateral continuous rep tracking + full exercise_form_reference.md rep-level checks
        if step == .exercising && inSquat {
            if !wasInSquatRep {
                wasInSquatRep = true
                repStartAt = now
                repBottomAt = now
                currentRepMinKneeDeg = avgKnee
                repMaxDropCm = hipDropCm
                currentRepMinHipMinusKneeCm = pose.hipHeightCm - pose.kneeHeightCm
                currentRepHighConfFrames = 0
                repBottomTorsoDeg = pose.torsoForwardDeg
                repMaxTorsoDeg = pose.torsoForwardDeg
                repBottomHipYCm = pose.hipHeightCm
                repBottomShYCm = pose.jointsWorldCm[8].y
                repEarlyAscentFrames = 0
                repHipsFirstFired = false
                currentRepWarnings.removeAll()
            }
            repMaxDropCm = max(repMaxDropCm, hipDropCm)
            repMaxTorsoDeg = max(repMaxTorsoDeg, pose.torsoForwardDeg)
            if avgKnee < currentRepMinKneeDeg {
                currentRepMinKneeDeg = avgKnee
                repBottomAt = now
                repBottomTorsoDeg = pose.torsoForwardDeg
                repBottomHipYCm = pose.hipHeightCm
                repBottomShYCm = pose.jointsWorldCm[8].y
                repEarlyAscentFrames = 0
            } else if currentRepMinKneeDeg < 120.0 && repEarlyAscentFrames < 8 {
                // Good Morning / Hips-First early ascent check (§1.5 #4)
                repEarlyAscentFrames += 1
                let hipRise = pose.hipHeightCm - repBottomHipYCm
                let shRise = pose.jointsWorldCm[8].y - repBottomShYCm
                if hipRise > 4.0 && (hipRise - shRise) > 3.5 && (pose.torsoForwardDeg - repBottomTorsoDeg) >= 9.0 {
                    repHipsFirstFired = true
                }
            }
            if pose.hipConfidence >= 0.65 && max(pose.leftLegConfidence, pose.rightLegConfidence) >= 0.65 {
                currentRepHighConfFrames += 1
                currentRepMinHipMinusKneeCm = min(currentRepMinHipMinusKneeCm, pose.hipHeightCm - pose.kneeHeightCm)
            }
        }
        if wasInSquatRep && (avgKnee > 148.0 || (avgKnee > currentRepMinKneeDeg + 35.0 && hipDropCm < 9.0)) {
            if currentRepMinKneeDeg < 130.0 && repMaxDropCm > 12.0 {
                let descSec = max(0.0, repBottomAt - repStartAt)
                if repHipsFirstFired {
                    repEndFeedbackKey = "squat_hips_first"
                } else if descSec > 0.05 && descSec < 0.50 {
                    repEndFeedbackKey = "squat_fast_descent"
                } else if currentRepHighConfFrames >= 5 && currentRepMinHipMinusKneeCm > 5.0 && currentRepMinKneeDeg > 102.0 {
                    pendingDepthCueHipYCm = pose.kneeHeightCm
                    repEndFeedbackKey = "squat_shallow"
                } else if repMaxTorsoDeg > 58.0 {
                    repEndFeedbackKey = "squat_lean_drift"
                } else {
                    pendingDepthCueHipYCm = nil
                }
                if let rk = repEndFeedbackKey {
                    currentRepWarnings.insert(rk)
                }
                for key in currentRepWarnings {
                    setWarningCounts[key, default: 0] += 1
                }
                completedRepWarnings.append(Array(currentRepWarnings).sorted())
                currentRepWarnings.removeAll()
            }
            wasInSquatRep = false
            currentRepMinKneeDeg = 180.0
            currentRepMinHipMinusKneeCm = 99.0
            currentRepHighConfFrames = 0
            repMaxDropCm = 0
        }

        // Evaluate candidate fault calibrated to exercise_form_reference.md (zero false alarms!)
        var detected: ContextualARCue? = nil
        var shadowKeys: [String] = []
        if let rk = repEndFeedbackKey {
            // Unverified Step 3.1 rep-end rules (squat_hips_first / fast_descent / lean_drift / shallow) run in SHADOW MODE ONLY:
            // logged for diagnostics without spamming TTS/AR (Legacy FormWarningTracker owns rep-level feedback!).
            shadowKeys.append(rk)
        }
        if step == .exercising && inSquat {
            // Priority 1: Knee Valgus — require loaded squat depth (minKnee < 120°), high leg confidence, and >= 5.5cm collapse
            if minKnee < 120.0 && pose.rightLegConfidence >= 0.65 && pose.rightValgusCm >= 5.5 {
                detected = .kneeValgus(side: .right)
            } else if minKnee < 120.0 && pose.leftLegConfidence >= 0.65 && pose.leftValgusCm >= 5.5 {
                detected = .kneeValgus(side: .left)
            }
            // Priority 2: Locked-Z Heel Lift — require loaded squat depth (minKnee < 130°), >= 22px rise + >= 6.5cm lift
            else if minKnee < 130.0, let rF = pose.rightFoot, rF.confidence >= 0.55, rF.heelLiftCm >= 6.5 {
                detected = .heelLift(side: .right)
            } else if minKnee < 130.0, let lF = pose.leftFoot, lF.confidence >= 0.55, lF.heelLiftCm >= 6.5 {
                detected = .heelLift(side: .left)
            }
            // Priority 3 & 4: Hip Shift and Next-Rep Depth Target withheld to Shadow Mode (prevents false alarms when walking/finishing set)
            pendingDepthCueHipYCm = nil
        }

        // Lifecycle state machine: idle -> guiding (5-frame hysteresis to reject 2-frame dorsiflexion blips) -> corrected -> idle
        var liveFeedbackKey: String? = nil
        var diagSummary: String? = nil
        switch arPhase {
        case .idle:
            if let det = detected {
                if det == candidateCue {
                    candidateStreak += 1
                } else {
                    candidateCue = det
                    candidateStreak = 1
                }
                if candidateStreak >= 5 {
                    arPhase = .guiding(det)
                    arPhaseChangedAt = now
                    cleanStreak = 0
                    currentRepWarnings.insert(det.feedbackKey)
                    let spoken = (now - lastCoachFeedbackTime >= 3.2)
                    if spoken {
                        liveFeedbackKey = det.feedbackKey
                        lastCoachFeedbackTime = now
                    }
                    diagSummary = String(
                        format: "eval=step31_ar key=%@ minK=%.1f val=(%.1f,%.1f) hl=(%.1f,%.1f) cLeg=(%.2f,%.2f) cFt=(%.2f,%.2f) streak=%d spoken=%@",
                        det.feedbackKey, minKnee, pose.leftValgusCm, pose.rightValgusCm,
                        pose.leftFoot?.heelLiftCm ?? 0, pose.rightFoot?.heelLiftCm ?? 0,
                        pose.leftLegConfidence, pose.rightLegConfidence,
                        pose.leftFoot?.confidence ?? 0, pose.rightFoot?.confidence ?? 0,
                        candidateStreak, spoken ? "Y" : "N"
                    )
                }
            } else {
                candidateCue = nil
                candidateStreak = 0
            }

        case .guiding(let activeCue):
            if let det = detected {
                cleanStreak = 0
                // Allow upgrading to strictly higher priority fault
                if det.priority < activeCue.priority {
                    arPhase = .guiding(det)
                    arPhaseChangedAt = now
                }
            } else {
                cleanStreak += 1
                if cleanStreak >= 5 {
                    // Fault resolved! Brief Lime positive flash!
                    arPhase = .corrected(activeCue)
                    arPhaseChangedAt = now
                    candidateCue = nil
                    candidateStreak = 0
                }
            }

        case .corrected:
            if now - arPhaseChangedAt >= 0.75 {
                arPhase = .idle
                arPhaseChangedAt = now
            }
        }

        if diagSummary == nil && !shadowKeys.isEmpty {
            diagSummary = String(
                format: "eval=step31_shadow keys=%@ minK=%.1f drop=%.1f torso=%.1f spoken=N",
                shadowKeys.joined(separator: ","), currentRepMinKneeDeg, repMaxDropCm, repMaxTorsoDeg
            )
        }

        // Compute smooth fade alpha
        let alpha: Double
        let activeCue: ContextualARCue?
        let isSuccess: Bool
        switch arPhase {
        case .idle:
            alpha = 0.0; activeCue = nil; isSuccess = false
        case .guiding(let c):
            alpha = min(1.0, (now - arPhaseChangedAt) / 0.22)
            activeCue = c; isSuccess = false
        case .corrected(let c):
            let dt = now - arPhaseChangedAt
            alpha = dt < 0.45 ? 1.0 : max(0.0, 1.0 - (dt - 0.45) / 0.30)
            activeCue = c; isSuccess = true
        }

        // Build 3D camera anchors for projection
        let pCamM = pose.jointsCamCm.map { $0 / 100.0 }
        let toeDirL = pose.leftFoot.map { floor.rwT * SIMD3<Double>(cos($0.yawRad), 0, sin($0.yawRad)) }
        let toeDirR = pose.rightFoot.map { floor.rwT * SIMD3<Double>(cos($0.yawRad), 0, sin($0.yawRad)) }
        let stanceLatCam = floor.rwT * SIMD3<Double>(lockedStanceLatXZ.x, 0, lockedStanceLatXZ.y)

        return ContextualARSnapshot(
            phase: arPhase,
            alpha: alpha,
            cue: activeCue,
            isSuccessFlash: isSuccess,
            kneeLeftCamM: pCamM[5],
            kneeRightCamM: pCamM[2],
            ankleLeftCamM: pCamM[6],
            ankleRightCamM: pCamM[3],
            heelLeftCamM: pose.leftFoot?.heelCamM,
            heelRightCamM: pose.rightFoot?.heelCamM,
            pelvisCamM: pCamM[0],
            toeDirLeftCam: toeDirL,
            toeDirRightCam: toeDirR,
            stanceLatCam: stanceLatCam,
            nUpCam: floor.nUp,
            floorOriginCamM: floor.originFloorCamM,
            floorHCamM: floor.hCamM,
            liveFeedbackKey: liveFeedbackKey,
            shadowFeedbackKeys: shadowKeys,
            diagnosticSummary: diagSummary
        )
    }
}
