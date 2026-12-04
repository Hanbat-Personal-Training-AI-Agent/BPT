import AVFoundation
internal import Combine
import CoreImage
import CoreML
import simd
import SwiftUI
import UIKit

// MARK: - Options

private enum CameraPreviewOptions {
    static let nativeFaultEvidenceEnabled = DemoConfig.environment["BPT_NATIVE_FAULT_EVIDENCE"] == "1"
    static let motionObserverEnabled = ExerciseMotionVariant.environment(DemoConfig.environment["BPT_MOTION_OBSERVER"]) != nil
    /// Xcode scheme environment: BPT_CAMERA_HANDS=1 (all on), 0 (all off), unset (exercise policy).
    static let handBranchOverride: Bool? = {
        switch ProcessInfo.processInfo.environment["BPT_CAMERA_HANDS"] {
        case "1": return true
        case "0": return false
        default: return nil
        }
    }()
    /// MotionAGFormer-XS live 3D (MotionAGFormerLive → Pose3DConstraints → 3D posture judgement).
    /// ai/lift-app ONLY: true here, with motionagformer_xs.mlpackage bundled. integration/ai keeps false until the user
    /// approves the flip (docs/results/lift_app.md). BPT_CAMERA_3D=0 in the Xcode scheme turns it off for A/B profiling;
    /// then the evaluators judge in 2D (form3DRequired off) and the HUD gets no pose3d state.
    static let enableMotion3DForCamera = ProcessInfo.processInfo.environment["BPT_CAMERA_3D"] != "0"
    /// Output row 26 − lookahead (5 = 167 ms at 30 fps; see lift_app.md lookahead study).
    static let motion3DLookahead = Int(ProcessInfo.processInfo.environment["BPT_3D_LOOKAHEAD"] ?? "") ?? 5
    /// One XS inference per N frames, N rows read from it (every frame still gets its own 3D).
    static let motion3DCadence = Int(ProcessInfo.processInfo.environment["BPT_3D_CADENCE"] ?? "") ?? 1
    /// XS on its own serial queue (2D capture queue is free for the next frame); "0" = inline on the capture queue.
    static let motion3DAsync = ProcessInfo.processInfo.environment["BPT_3D_ASYNC"] != "0"
    /// MediaPipe wrists into the XS input (MotionAGFormerWristSource); the hand branch then runs for every exercise.
    static let motion3DWristFromHands = ProcessInfo.processInfo.environment["BPT_3D_HAND_WRISTS"] != "0"
    /// CoreMotion gravity as "up" for the 3D trunk/hip metrics (D-D-07: oblique trunk needs gravity). Off until the
    /// XS-frame axis mapping (FormGeometry.cameraUp) is checked on a device; BPT_3D_GRAVITY=1 turns it on.
    static let motion3DGravity = ProcessInfo.processInfo.environment["BPT_3D_GRAVITY"] == "1"
    /// EXPERIMENTAL confidence-aware relation constraint after Pose3DConstraints (AdaptiveRelationConstraint, ai/setup-constraint).
    /// Off unless BPT_ADAPTIVE_3D=1: not validated as a default (docs/results/setup_constraint_prereg.md).
    static let adaptive3D = ProcessInfo.processInfo.environment["BPT_ADAPTIVE_3D"] == "1"
    /// Explicit experiment only. Live camera/contact anchoring is NOT implemented: both are unknown.
    /// Assertions below are a controlled harness, never detected conditions or GT-seeded wrist locations.
    static let supportCorridor = ProcessInfo.processInfo.environment["BPT_PUSHUP_SUPPORT_CORRIDOR"] == "1"
    static let fixedSupportReplay = ProcessInfo.processInfo.environment["BPT_SUPPORT_FIXED_REPLAY"] == "1"
    static func controlledSupport(at pts: Double) -> Bool {
        guard VideoCameraOptions.isActive, fixedSupportReplay,
              let value = ProcessInfo.processInfo.environment["BPT_SUPPORT_CONTACT_PTS"] else { return false }
        let bounds = value.split(separator: ":", omittingEmptySubsequences: false)
        guard bounds.count == 2, let start = Double(bounds[0]), let end = Double(bounds[1]),
              start.isFinite, end.isFinite, start < end else { return false }
        return pts.isFinite && pts >= start && pts <= end
    }
    /// Old independent experiment, OFF unless explicitly requested; never activated by supportCorridor.
    static let wristAnchor = ProcessInfo.processInfo.environment["BPT_WRIST_ANCHOR"] == "1"
    /// RTMPose input: 3:4 person crop from the previous frame's keypoints (RTMPoseCropTracker).
    /// false = old input, whole frame stretched to 192×256 every frame.
    static let personCropInput = true
    static let handCropSize = 256.0
    static let wristConfidenceThreshold = 0.3
    /// Both wrist crops returned the same hand (landmark-box IoU > 0.5): neither MediaPipe wrist is used
    /// (MotionAGFormerWristSource.sameHand). ai/lift-refine only; BPT_HAND_DEDUPE=0 = old behaviour.
    static let handDedupe = ProcessInfo.processInfo.environment["BPT_HAND_DEDUPE"] != "0"
    static let debugLogEveryNFrames = 60
}

// MARK: - Frame data (lightweight, no arrays)

struct CameraFrameData: Identifiable {
    let id: Int
    let frameIndex: Int
    /// The keypoints, hands and image size here are in the analysis frame; the overlay maps them onto the preview with
    /// this (`.up` in portrait).
    let rotation: CaptureRotation
    let imageWidth: Double
    let imageHeight: Double
    /// What the overlay draws: the XS input 2D (accepted wrists only), display-smoothed.
    let coco17: [PoseKeypoint]
    let rawCoco17: [PoseKeypoint]
    let handResults: [HandLandmarkResult]
    let exerciseTitle: String
    let statusText: String
    let rep: Int
    let done: Bool
    /// Inferred wrist endpoints/segments are dashed, without confident joint dots.
    var supportUncertainJoints: Set<Int> = []
    /// Typed scoped shades: neutral withholding, relative-only consistency, or measured rule geometry/deviation.
    var shade: [OverlaySegment: OverlayShade] = [:]
    /// Halpe-26 foot keypoints & head-top (17) + live intrinsics & IMU gravity for Floor-Plane Calibration Overlay.
    var feet: FootKeypoints? = nil
    var headTop: PoseKeypoint? = nil
    var intrinsics: CalibrationStore.Intrinsics? = nil
    var imuGravity: SIMD3<Double>? = nil
    /// Step 3.1 locked floor, 4-step spatial prep state, contextual AR coaching & 3D pose output.
    var lockedFloor: LockedFloorState? = nil
    var prepSnapshot: SpatialPrepSnapshot? = nil
    var contextualAR: ContextualARSnapshot? = nil
    var step31Output: Step31PoseOutput? = nil
    /// Body segments currently experiencing a STRONG confirmed fault (neon red highlight; everything else stays neon lime).
    var strongRedSegments: Set<OverlaySegment> = []
}

struct CameraProcessingResult {
    let frameIndex: Int
    /// Quarter turn from the camera buffer to the analysis frame everything below is in (gravity down the image).
    let rotation: CaptureRotation
    let imageWidth: Double
    let imageHeight: Double
    /// The XS input 2D (RTMPose + accepted MediaPipe wrists): drawn by the overlay, so a drawn wrist never sits on a
    /// hand the XS input refused.
    let visualCoco17: [PoseKeypoint]
    let rawCoco17: [PoseKeypoint]
    let feet: FootKeypoints?
    let handResults: [HandLandmarkResult]
    var headTop: PoseKeypoint? = nil
    var intrinsics: CalibrationStore.Intrinsics? = nil
    var imuGravity: SIMD3<Double>? = nil
    /// CACurrentMediaTime when the frame reached processFrame (input → judgement latency).
    var arrivedAt: CFTimeInterval = 0
    /// Original capture/video sample PTS, carried with this frame through XS lookahead. Never a latency clock.
    var sourcePTS: Double?
    var sourceTimeValue: Int64?
    var sourceTimeScale: Int32?
    var sourceTimeEpoch: Int64 = 0
    var sourceTimeFlags: UInt32 = 0
    var ingress: CameraFrameIngress?
    var sourceIndex: Int?
    var terminalEpoch: Int?
    var coachingCandidateEpoch: Int?
    var motionObserverEpoch: Int?
    var motionObserverAccountProfile: MotionObserverAccountProfile?
    var terminalDetector2D: [PoseKeypoint]?
    /// XS input wrists replaced by MediaPipe (left, right); raw wrists stay in rawCoco17.
    var wristsReplaced = (left: false, right: false)
    /// Both wrist crops returned the same hand and neither MediaPipe wrist was used (CameraPreviewOptions.handDedupe).
    var sameHandDropped = false
    /// WristFloorAnchor states (left, right) when that experiment is on; then visualCoco17 = rawCoco17 = XS input.
    var wristAnchor: [String]?
    var supportCorridor: PushUpSupportEvidence2D.Output?
}

// MARK: - Camera capture manager

private final class CameraCaptureManager: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {

    let session = AVCaptureSession()
    private(set) var isFrontCamera = false
    private let processingQueue = DispatchQueue(label: "com.coremlpose.camera.processing", qos: .userInitiated)
    nonisolated(unsafe) private var isProcessingFrame = false
    nonisolated(unsafe) private var frameIndex = 0
    /// (frame, index, arrival time). Arrival = when the frame reached the app (camera: captureOutput entry; video
    /// mode: its pacing slot), the start of the input → judgement latency.
    typealias FrameHandler = @Sendable (CMSampleBuffer, Int, CFTimeInterval, CameraSourceFrame?) -> Bool
    private let frameRoute = CameraIngressRoute<FrameHandler>()
    private let cameraRoutes = CameraIngressRoute<[ObjectIdentifier:FrameHandler]>()
    private var configuredOutput: AVCaptureVideoDataOutput?
    var onFrame: FrameHandler? {
        get { frameRoute.snapshot() }
        set {
            frameRoute.install(newValue)
            if let output = configuredOutput {
                // Removed camera outputs must not retain old models/handlers or acquire a new setup's handler.
                cameraRoutes.install(newValue.map { [ObjectIdentifier(output):$0] } ?? [:])
            }
        }
    }
    /// Video-as-camera: the processing queue is busy with a frame (drop rule of alwaysDiscardsLateVideoFrames).
    private let busyLock = NSLock()
    nonisolated(unsafe) private var externalBusy = false
    // Per-set recording of the processed frames + perf counters (WorkoutSessionBridge.swift). Processing queue.
    nonisolated(unsafe) private var recorder: WorkoutSetRecorder?
    /// For squat spatial prep, recording stays disarmed until both feet align & workout actually begins!
    nonisolated(unsafe) var recordingArmed: Bool = true
    nonisolated(unsafe) var recordingRotation = 0
    nonisolated(unsafe) var perfLog: WorkoutPerfLog?
    nonisolated(unsafe) private(set) var activeFOVDegrees: Double = 68.0

    /// Called only by main-actor setup, never from processingQueue. Drain capture work before replacing its state.
    func drainProcessingForSetup() { processingQueue.sync {} }

    func afterPendingExternalFrames(_ completion: @escaping @Sendable () -> Void) {
        TerminalEvidenceIngressFence.afterPending(on: processingQueue, completion: completion)
    }

    func startRecording(to url: URL) {
        processingQueue.async { [weak self] in self?.recorder = WorkoutSetRecorder(url: url) }
    }

    /// Closes the current set file; completion (any thread) gets its URL or nil.
    func finishRecording(_ completion: @escaping @Sendable (URL?, [Int: Double], Double) -> Void) {
        processingQueue.async { [weak self] in
            guard let recorder = self?.recorder else { return completion(nil, [:], 0) }
            self?.recorder = nil
            let times = recorder.frameTimesMs, duration = recorder.durationMs
            recorder.finish { completion($0, times, duration) }
        }
    }

    func configure() throws {
        session.beginConfiguration()
        session.sessionPreset = .hd1280x720

        let preferredDevice = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
            ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)

        guard let device = preferredDevice else {
            session.commitConfiguration()
            throw NSError(domain: "CameraCaptureManager", code: 1, userInfo: [NSLocalizedDescriptionKey: "No camera device found (neither front nor back wide angle)."])
        }
        isFrontCamera = (device.position == .front)
        let fov = Double(device.activeFormat.videoFieldOfView)
        if fov.isFinite, fov > 10 { activeFOVDegrees = fov }

        do {
            let input = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(input) else {
                session.commitConfiguration()
                throw NSError(domain: "CameraCaptureManager", code: 2, userInfo: [NSLocalizedDescriptionKey: "Cannot add camera input to session."])
            }
            session.addInput(input)
        } catch {
            session.commitConfiguration()
            throw error
        }

        let output = AVCaptureVideoDataOutput()
        configuredOutput = output
        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
        output.setSampleBufferDelegate(self, queue: processingQueue)
        guard session.canAddOutput(output) else {
            session.commitConfiguration()
            throw NSError(domain: "CameraCaptureManager", code: 3, userInfo: [NSLocalizedDescriptionKey: "Cannot add video output to session."])
        }
        session.addOutput(output)

        if let connection = output.connection(with: .video) {
            if connection.isVideoMirroringSupported {
                connection.isVideoMirrored = isFrontCamera
            }
            if connection.isVideoOrientationSupported {
                connection.videoOrientation = .portrait
            }
            if connection.isCameraIntrinsicMatrixDeliverySupported {
                connection.isCameraIntrinsicMatrixDeliveryEnabled = true
            }
        }

        session.commitConfiguration()
    }

    func start() {
        processingQueue.async { [weak self] in
            self?.session.startRunning()
        }
    }

    func stop() {
        processingQueue.async { [weak self] in
            self?.session.stopRunning()
        }
    }

    nonisolated func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard !isProcessingFrame else { perfLog?.frameDropped(); return }
        isProcessingFrame = true
        handleFrame(sampleBuffer, arrival: CACurrentMediaTime(), source: nil, handler: cameraRoutes.snapshot()?[ObjectIdentifier(output)])
        isProcessingFrame = false
    }

    /// The per-frame entry both sources share (processing queue).
    nonisolated private func handleFrame(_ sampleBuffer: CMSampleBuffer, arrival: CFTimeInterval,
                                         source: CameraSourceFrame?, handler: FrameHandler?) {
        let idx = frameIndex
        frameIndex += 1
        guard handler?(sampleBuffer, idx, arrival, source) == true else {
            perfLog?.frameDropped(); VideoRunLog.shared?.count("dropped"); return
        }
        if recordingArmed {
            recorder?.append(sampleBuffer, frameIndex: idx, rotationDegrees: recordingRotation)
        }
        perfLog?.frameProcessed()
        VideoRunLog.shared?.count("processed")
    }

    /// Video-as-camera (VideoCameraSource): same queue and entry as captureOutput. A frame that arrives while the
    /// previous one is still being processed is dropped, as AVCaptureVideoDataOutput does with
    /// alwaysDiscardsLateVideoFrames. Returns false when dropped.
    nonisolated func deliverExternal(_ sampleBuffer: CMSampleBuffer, arrival: CFTimeInterval,
                                     source: CameraSourceFrame?, handler: @escaping FrameHandler) -> Bool {
        busyLock.lock()
        if externalBusy {
            busyLock.unlock()
            perfLog?.frameDropped()
            VideoRunLog.shared?.count("dropped")
            return false
        }
        externalBusy = true
        busyLock.unlock()
        VideoRunLog.shared?.count("arrived")
        processingQueue.async { [self] in
            handleFrame(sampleBuffer, arrival: arrival, source: source, handler: handler)
            busyLock.lock()
            externalBusy = false
            busyLock.unlock()
        }
        return true
    }

    nonisolated func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer,
                                   from connection: AVCaptureConnection) {
        perfLog?.frameDropped()
    }
}

// MARK: - ViewModel

@MainActor
final class CameraPoseViewModel: ObservableObject {
    @Published var currentFrame: CameraFrameData?
    @Published var statusText = "Initializing..."
    @Published var cameraPermissionDenied = false
    /// Test mode only (video mode, BPT_CAMERA_VIDEO): the last rep's real judgement as a small caption; nil otherwise.
    @Published var debugCaption: String?

    private let exercise: NativePoseExercise
    private let captureManager = CameraCaptureManager()
    private let ciContext = CIContext(options: nil)

    var captureSession: AVCaptureSession {
        captureManager.session
    }

    var isFrontCamera: Bool {
        captureManager.isFrontCamera
    }

    // Flutter channel: rep/status (HUD is rendered on the Flutter side), onFeedback {key, n?, scope}
    // (kori_feedback_lines.dart), onSetEnd; startSet / endSet / setVoiceMuted come back.
    private let bridge: WorkoutChannel?
    private var lastReportedRep: Int?
    private var lastReportedStatus: String?
    private var lastReportedDone: Bool?
    private var formLog: WorkoutFormLog?
    private var lastLoggedRep = 0
    private var betweenSets = false
    nonisolated private let terminalCapture = TerminalEvidenceCapture()
    private var terminalFlushing = false
    private var terminalJudgingEpoch: Int?
    private var terminalSetIndex: Int?
    private var terminalEndRequest: (epoch: Int, flush: Bool, host: Double)?
    private var terminalDrainTimer: Timer?

    private func finalizeTerminalDrain(forceIncomplete: Bool = false) {
        guard let request = terminalEndRequest, let status = terminalCapture.drainStatus(request.epoch),
              status.pending == 0 || forceIncomplete else { return }
        terminalEndRequest = nil
        terminalDrainTimer?.invalidate(); terminalDrainTimer = nil
        let complete = request.flush && !status.failed && !forceIncomplete
        candidateEnd(epoch: request.epoch, reason: complete ? "set_end" : "incomplete_source_drain", hostTime: request.host)
        VideoRunLog.shared?.write("terminal_end", ["epoch": request.epoch, "reason": "set_end", "flush_complete": request.flush,
            "incomplete": !complete, "source_drain_pending": status.pending, "source_drain_failed": status.failed,
            "active_rep_start": formTracker?.diagnosticActiveRepStart as Any? ?? NSNull()])
        terminalCapture.finish(request.epoch)
    }

    private func requestTerminalDrain(epoch: Int, flushSucceeded: Bool, hostTime: Double) {
        guard terminalCapture.accepts(epoch) else { return }
        terminalEndRequest = (epoch, flushSucceeded, hostTime)
        finalizeTerminalDrain()
        if terminalEndRequest != nil {
            terminalDrainTimer?.invalidate()
            // Diagnostic bounded shutdown, not a form/extension threshold.
            terminalDrainTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.terminalEndRequest?.epoch == epoch else { return }
                    self.finalizeTerminalDrain(forceIncomplete: true)
                }
            }
        }
    }
    private var terminalCandidate = TerminalObservationCandidate()
    private var terminalCandidateTimer: Timer?

    private func candidateLog<T: Encodable>(_ type: String, _ value: T) {
        guard VideoRunLog.terminalCandidate else { return }
        guard let data = try? JSONEncoder().encode(value), let payload = try? JSONSerialization.jsonObject(with: data) else {
            VideoRunLog.shared?.invalidateTerminalEvidence()
            return
        }
        VideoRunLog.shared?.write(type, ["payload": payload, "candidate_protocol": "bpt.terminal-candidate.v1"])
    }
    private func candidateReports() {
        for report in terminalCandidate.drain() { candidateLog("terminal_candidate_report", report) }
        if terminalCandidate.pendingRep == nil { terminalCandidateTimer?.invalidate(); terminalCandidateTimer = nil }
    }
    private func candidateEnd(epoch: Int, reason: String, hostTime: Double? = nil) {
        guard VideoRunLog.terminalCandidate else { return }
        let now = hostTime ?? CACurrentMediaTime()
        VideoRunLog.shared?.write("terminal_candidate_end", ["epoch": epoch, "reason": reason, "host_time": now])
        terminalCandidate.end(epoch: epoch, reason: reason, hostTime: now)
        candidateReports()
    }
    private var recording = false
    private var perfTimer: Timer?

    // Models (loaded once)
    private var rtmpose: MLModel?
    private var handLandmarkers: MediaPipeHandLandmarkerPair?

    // Evaluators (only one active)
    private var deadliftEvaluator: DeadliftEvaluator?
    private var benchPressEvaluator: BenchPressEvaluator?
    private var squatEvaluator: SquatEvaluator?
    private var barbellRowEvaluator: BarbellRowEvaluator?
    private var pushUpEvaluator: PushUpEvaluator?
    /// Phone held in landscape (CaptureRotation): CoreMotion gravity through the hysteresis tracker, which is only
    /// touched on the capture processing queue. The BPT_FORCE_CAPTURE_ROTATION launch override needs no CoreMotion.
    nonisolated(unsafe) private var rotationTracker = CaptureRotationTracker(rotation: CaptureRotation.forced ?? .up)
    nonisolated(unsafe) private let rotationMotion = CaptureRotation.forced == nil ? DeviceMotionMonitor() : nil

    /// Only touched on the capture processing queue (one frame at a time), like the workspace.
    nonisolated(unsafe) private var cropTracker = RTMPoseCropTracker()
    /// Live 3D. Only touched on `liftQueue` (serial, frame order kept).
    nonisolated(unsafe) private var lifter: MotionAGFormerLive<CameraProcessingResult>?
    nonisolated private let motionProfileGate = MotionObserverAccountProfileGate()
    nonisolated private let motionObserverSession = ExerciseMotionObserver.SourceSession()
    private var motionObserverLog: ExerciseMotionObserverLog?
    // Tracks produced batches until their main-actor logging has finished. The
    // processing and lift queue fences alone do not drain unstructured Tasks.
    nonisolated private let motionObserverDeliveries = DispatchGroup()
    private var motionObserverFinishAtSetEnd = false

    private func finishMotionObserverAfterDrain() {
        guard let log = motionObserverLog else { return }
        let logID = ObjectIdentifier(log)
        let revision = motionObserverSession.revision()
        captureManager.afterPendingExternalFrames { [weak self] in
            guard let self else { return }
            self.liftQueue.async { [self] in
                let pending = self.lifter?.pendingFrameCount ?? 0
                self.motionObserverDeliveries.notify(queue: .main) { [weak self = self] in
                    MainActor.assumeIsolated {
                        guard let self, let log = self.motionObserverLog,
                              ObjectIdentifier(log) == logID else { return }
                        guard self.motionObserverSession.revision() == revision else {
                            log.markIncomplete(.drainSuperseded)
                            return
                        }
                        log.finish(drained: true, pendingFrames: pending)
                        self.motionObserverLog = nil
                    }
                }
            }
        }
    }

    nonisolated private func recordMotionObserverProcessingFailure(revision: Int) {
        guard CameraPreviewOptions.motionObserverEnabled else { return }
        let deliveries = motionObserverDeliveries
        deliveries.enter()
        Task { @MainActor [weak self] in
            defer { deliveries.leave() }
            guard let self, self.motionObserverSession.revision() == revision else { return }
            self.motionObserverLog?.markIncomplete(.processingFailure)
        }
    }
    /// Push-up support experiment; capture queue only. Immutable result accompanies each source frame.
    nonisolated(unsafe) private var supportEvidence = PushUpSupportEvidence2D(enabled: CameraPreviewOptions.supportCorridor)
    nonisolated(unsafe) private var supportEpoch = 0
    nonisolated private let supportControl = PushUpSupportExperimentControl()
    nonisolated(unsafe) private var wristAnchor: WristFloorAnchor?
    nonisolated(unsafe) private var wristAnchorLastFrame = Int.min / 2
    nonisolated(unsafe) private var wristAnchorResetPending = false
    /// The push-up set is underway (a rep counted, or the setup became ready): the wrist anchor may take its reference.
    nonisolated(unsafe) private var wristAnchorActive = false
    private let liftQueue = DispatchQueue(label: "com.bpt.camera.lift3d", qos: .userInitiated)
    private var lastReportedPose3D: String?
    private var motion: DeviceMotionMonitor?
    nonisolated(unsafe) private let floorMotion = DeviceMotionMonitor()
    nonisolated let macStreamer = MacSensorStreamer(endpoint: "http://172.25.1.21:8765/api/frame")
    // Standalone On-Device Step 3.1 Multi-Exercise Pose Engines & Spatial Prep / Contextual AR Coaching Engine
    private let floorCalibrator = LockedFloorCalibrator()
    /// Separate trackers prevent showFrame(t) from corrupting handleLifted(t-12) temporal anchors & heel baselines!
    private let prepFootTracker = RigidFootTracker()
    private let liftFootTracker = RigidFootTracker()
    private var lastSpatialFaultAt: CFTimeInterval = 0
    private let step31Solver = Step31PoseSolver()
    private let pushUpStep31Solver = PushUpStep31Solver()
    private let barbellRowStep31Solver = BarbellRowStep31Solver()
    private lazy var spatialEngine = SpatialPrepAndCoachingEngine(exercise: exercise)
    private var latestFloor: LockedFloorState?
    private var latestPrep: SpatialPrepSnapshot?
    private var latestContextualAR: ContextualARSnapshot?
    private var latestStep31: Step31PoseOutput?
    private var latestPushUpStep31: PushUpStep31Output?
    private var latestRowStep31: BarbellRowStep31Output?
    private var lastSpatialPrepSentKey: String = ""
    private var lastSpatialPrepSentAt: CFTimeInterval = 0
    private var latestRaw3DForPitch: [SIMD3<Double>]?
    /// Per-segment expiration timestamp for strong confirmed fault neon-red highlights.
    private var strongRedUntil: [OverlaySegment: CFTimeInterval] = [:]

    private func markStrongFault(
        key: String,
        cue: ContextualARCue? = nil,
        step31: Step31PoseOutput? = nil,
        now: CFTimeInterval = CACurrentMediaTime(),
        holdSec: CFTimeInterval = 1.6
    ) {
        let segs: [OverlaySegment]
        switch key {
        case "squat_knee_valgus":
            if case .kneeValgus(.left) = cue {
                segs = [.edge(11, 13), .edge(13, 15)]
            } else if case .kneeValgus(.right) = cue {
                segs = [.edge(12, 14), .edge(14, 16)]
            } else if let s = step31 {
                var out: [OverlaySegment] = []
                if s.leftValgusCm >= 4.5 || s.leftValgusCm >= s.rightValgusCm {
                    out += [.edge(11, 13), .edge(13, 15)]
                }
                if s.rightValgusCm >= 4.5 || s.rightValgusCm > s.leftValgusCm {
                    out += [.edge(12, 14), .edge(14, 16)]
                }
                segs = out
            } else {
                segs = [.edge(11, 13), .edge(13, 15), .edge(12, 14), .edge(14, 16)]
            }
        case "squat_heel_rise":
            if case .heelLift(.left) = cue {
                segs = [.edge(13, 15)]
            } else if case .heelLift(.right) = cue {
                segs = [.edge(14, 16)]
            } else if let s = step31 {
                let lH = s.leftFoot?.heelLiftCm ?? 0
                let rH = s.rightFoot?.heelLiftCm ?? 0
                segs = (lH >= rH) ? [.edge(13, 15)] : [.edge(14, 16)]
            } else {
                segs = [.edge(13, 15), .edge(14, 16)]
            }
        case "squat_excessive_lean", "squat_hips_first", "squat_torso_lean":
            segs = [.edge(5, 11), .edge(6, 12), .edge(5, 6)]
        case "squat_shallow":
            segs = [.edge(11, 12), .edge(11, 13), .edge(12, 14)]
        case "squat_fast_descent":
            segs = [.edge(11, 13), .edge(12, 14), .edge(5, 11), .edge(6, 12)]
        case "squat_hip_shift":
            segs = [.edge(11, 12), .edge(5, 11), .edge(6, 12)]
        case "pushup_hip_sag", "pushup_hip_pike":
            segs = [.edge(5, 11), .edge(6, 12), .edge(11, 12), .edge(11, 13), .edge(12, 14)]
        case "pushup_shallow", "pushup_no_lockout", "pushup_elbow_flare":
            segs = [.edge(5, 7), .edge(7, 9), .edge(6, 8), .edge(8, 10)]
        case "row_torso_swing", "row_standing_up":
            segs = [.edge(5, 11), .edge(6, 12), .edge(5, 6), .edge(11, 12)]
        case "row_short_pull":
            segs = [.edge(5, 7), .edge(7, 9), .edge(6, 8), .edge(8, 10)]
        default:
            segs = []
        }
        let expiry = now + holdSec
        for seg in segs {
            strongRedUntil[seg] = max(strongRedUntil[seg] ?? 0, expiry)
        }
    }

    private func activeStrongRedSegments(
        now: CFTimeInterval,
        shade: [OverlaySegment: OverlayShade]
    ) -> Set<OverlaySegment> {
        var red = Set<OverlaySegment>()
        // 1. Confirmed strong fault hold timers (exact affected segments)
        for (seg, exp) in strongRedUntil where exp > now {
            red.insert(seg)
        }
        strongRedUntil = strongRedUntil.filter { $0.value > now }

        // 2. Active Squat Step 3.1 sustained AR fault cue (only strong sustained faults, never green success flash!)
        if exercise == .squat, let ar = latestContextualAR, ar.alpha > 0.15, !ar.isSuccessFlash, let cue = ar.cue {
            switch cue {
            case .kneeValgus(.left):
                red.formUnion([.edge(11, 13), .edge(13, 15)])
            case .kneeValgus(.right):
                red.formUnion([.edge(12, 14), .edge(14, 16)])
            case .heelLift(.left):
                red.insert(.edge(13, 15))
            case .heelLift(.right):
                red.insert(.edge(14, 16))
            case .hipShift:
                red.formUnion([.edge(11, 12), .edge(5, 11), .edge(6, 12)])
            case .depthTarget:
                red.formUnion([.edge(11, 12), .edge(11, 13), .edge(12, 14)])
            }
        }

        // 3. Push-up / Barbell Row: also turn red ONLY when live rule severity is strongly over threshold (>= 0.90)
        if exercise != .squat {
            for (seg, s) in shade where s.severity >= 0.90 {
                red.insert(seg)
            }
        }
        return red
    }
    private var liveSMPLProfile: Step31SMPLProfile {
        Step31SMPLProfile.from(heightCm: calibratedHeightCm, bodyProfile: calibratedBodyProfile)
    }
    var calibratedHeightCm: Double {
        if let h = setupOptions?.bodyProfile["heightCm"], h.isFinite, h > 100 { return h }
        return 177.0
    }
    var calibratedBodyProfile: [String: Double] { setupOptions?.bodyProfile ?? [:] }
    private var nativeFaultEvidence: FormFaultEvidence?
    nonisolated private let ingressGeneration = CameraIngressGeneration()

    private func closeNativeFaultEvidence(_ reason: String) {
        nativeFaultEvidence?.finish(reason:reason,sourceDrained:false)
        nativeFaultEvidence = nil
        formTracker?.faultEvidence = nil
        formTracker?.faultSource = nil
    }

    private func bindNativeFaultSource(_ result: CameraProcessingResult, flush: Bool) {
        guard let evidence = nativeFaultEvidence else { return }
        guard let ingress = result.ingress, ingress.faultRunID == evidence.runID else {
            closeNativeFaultEvidence("source_session_mismatch"); return
        }
        formTracker?.faultSource = FormFaultSource(frame:result.frameIndex,
            sourceIndex:result.sourceIndex,
            timeValue:result.sourceTimeValue,timeScale:result.sourceTimeScale,session:evidence.runID+"/"+ingress.sourceID,
            kind:VideoCameraOptions.isActive ? "video" : "camera",flush:flush,
            timeEpoch:result.sourceTimeEpoch,timeFlags:result.sourceTimeFlags)
    }
    nonisolated private var perfLog: WorkoutPerfLog? { captureManager.perfLog }
    /// Video-as-camera (test-only, BPT_CAMERA_VIDEO); nil with the real camera.
    private var videoSource: VideoCameraSource?
    @Published var videoDisplayLayer: AVSampleBufferDisplayLayer?
    /// Frame being judged (handleLifted), for the run log's Flutter reply latencies.
    private var judgingFrame: (index: Int, arrival: CFTimeInterval)?
    /// Personalized exercise setup (experimental): only when Flutter sent `exerciseSetup: true`.
    private let setupOptions: ExerciseSetup.Options?
    private var exerciseSetup: ExerciseSetup?
    private var setupVariant: String?
    private var setupSeeded = false
    /// This judged frame's setup state for VideoRunLog (debug only: why "ready" did or did not come).
    private var setupLog: [String: Any]?
    private var lastSetupSignature: String?
    private var lastSetupSent: CFTimeInterval = 0
    /// Scoped overlay evidence from the last judged frame (display only); only severity is smoothed.
    private var liveSeverity = OverlayState()
    private var severityTrack = OverlaySeverityTrack()
    private var overlaySmoother = OverlaySmoother()
    /// Screen auto-lock while the workout camera runs (a set has no touches): the value before we disabled it, nil when
    /// we hold nothing. Restored when the camera stops or the app goes to the background, set again on return.
    private var idleTimerBefore: Bool?
    private var cameraRunning = false
    private var lifecycleObservers: [NSObjectProtocol] = []

    /// Form judgement mode from Flutter (`formStrictness` creation param; default standard = app values).
    private let strictness: FormStrictness

    init(exercise: NativePoseExercise, bridge: WorkoutChannel? = nil, setupOptions: ExerciseSetup.Options? = nil,
         strictness: FormStrictness = .standard) {
        self.exercise = exercise
        self.bridge = bridge
        self.setupOptions = setupOptions
        self.setupVariant = setupOptions?.variant
        self.strictness = strictness
    }

    func requestCameraAndStart() {
        if VideoCameraOptions.isActive { return setup() }
        AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
            Task { @MainActor in
                guard let self else { return }
                if granted {
                    self.setup()
                } else {
                    self.cameraPermissionDenied = true
                    self.statusText = "Camera permission denied"
                }
            }
        }
    }

    func stopCamera() {
        ingressGeneration.stopIngress()
        closeNativeFaultEvidence("camera_stop")
        if CameraPreviewOptions.motionObserverEnabled { motionObserverSession.end(); motionProfileGate.clear() }
        if coachingCandidateEnabled { resetCoachingCandidate(end: true) }
        if VideoRunLog.terminalEvidence, let epoch = terminalCapture.beginFlush() {
            candidateEnd(epoch: epoch, reason: "camera_stop")
            VideoRunLog.shared?.write("terminal_end", ["epoch": epoch, "reason": "camera_stop", "flush_complete": false, "incomplete": true])
            terminalCapture.finish(epoch)
        }
        terminalDrainTimer?.invalidate(); terminalDrainTimer = nil; terminalEndRequest = nil
        cameraRunning = false
        keepScreenAwake(false, reason: "camera_stop")
        lifecycleObservers.forEach { NotificationCenter.default.removeObserver($0) }
        lifecycleObservers = []
        videoSource?.stop()
        captureManager.stop()
        motion?.stop()
        floorMotion.stop()
        captureManager.finishRecording { _, _, _ in }
        if let tracker = formTracker { formLog?.close(tracker) }
        formLog = nil
        motionObserverLog?.close(reason: .cameraStop); motionObserverLog = nil
        motionObserverFinishAtSetEnd = false
        perfTimer?.invalidate()
        perfTimer = nil
        captureManager.perfLog?.close()
        captureManager.perfLog = nil
        bridge?.voice.stop()
        rotationMotion?.stop()
    }

    private func keepScreenAwake(_ on: Bool, reason: String) {
        let app = UIApplication.shared
        if on, idleTimerBefore == nil {
            idleTimerBefore = app.isIdleTimerDisabled
            app.isIdleTimerDisabled = true
        } else if !on, let before = idleTimerBefore {
            app.isIdleTimerDisabled = before
            idleTimerBefore = nil
        } else {
            return
        }
        print("[Workout] idle timer disabled=\(app.isIdleTimerDisabled) (\(reason))")
        VideoRunLog.shared?.write("idle_timer", ["disabled": app.isIdleTimerDisabled, "reason": reason])
    }

    private func observeAppLifecycle() {
        guard lifecycleObservers.isEmpty else { return }
        let center = NotificationCenter.default
        lifecycleObservers = [
            center.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: captureManager.session, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.motionObserverLog?.markIncomplete(.captureInterrupted)
                    self?.closeNativeFaultEvidence("capture_interrupted")
                }
            },
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    if self.coachingCandidateEnabled { self.resetCoachingCandidate(end: true) }
                    if CameraPreviewOptions.motionObserverEnabled { self.motionObserverSession.end(); self.motionProfileGate.clear() }
                    self.motionObserverLog?.markIncomplete(.background)
                    self.closeNativeFaultEvidence("background")
                    self.keepScreenAwake(false, reason: "background")
                }
            },
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.cameraRunning else { return }
                    if self.coachingCandidateEnabled, !self.betweenSets { self.resetCoachingCandidate() }
                    if CameraPreviewOptions.motionObserverEnabled, !self.betweenSets { self.motionProfileGate.clear(); self.motionObserverSession.begin() }
                    self.keepScreenAwake(true, reason: "foreground")
                }
            },
        ]
    }

    private var experimentalCoaching = ExperimentalCoaching()
    private var coachingCandidateProcessor = CoachingCandidateRuntime.Processor()
    nonisolated private let coachingCandidateSession = CoachingCandidateRuntime.SourceSession()
    private let coachingCandidateEnabled = DemoConfig.environment["BPT_EXPERIMENTAL_COACHING"] == "1" && DemoConfig.environment["BPT_EXPERIMENTAL_CRITERIA_CANDIDATE"] == "1"
    private func resetCoachingCandidate(end: Bool = false) {
        if let clear = coachingCandidateProcessor.reset() { bridge?.sendCoachingCandidateClear(clear) }
        if end { coachingCandidateSession.end() } else { coachingCandidateSession.begin() }
    }
    private var coachingCandidateProcessedFrames = 0
    private var coachingCandidateMappedFrames = 0
    private var coachingCandidateStoppedFrames = 0
    private var coachingCandidateKnownDecisions = 0
    private var coachingCandidateLastSource: [String: Any] = [:]
    private var coachingCandidateSelfTest=CoachingCandidateSelfTest()
    private let coachingCandidateCaptureID="native-session:"+UUID().uuidString
    private lazy var coachingCandidateConfiguration:Result<CoachingCandidateEngine.Configuration?,Error> = Result { try CoachingCandidateRuntime.configuration(environment:DemoConfig.environment) }
    private var experimentalSourceKey: String?
    private var experimentalSourceIndex: Int?
    private let experimentalCoachingEnabled = DemoConfig.environment["BPT_EXPERIMENTAL_COACHING"] == "1"

    private var formTracker: FormWarningTracker? {
        squatEvaluator?.formTracker ?? pushUpEvaluator?.formTracker ?? barbellRowEvaluator?.formTracker
            ?? benchPressEvaluator?.formTracker ?? deadliftEvaluator?.formTracker
    }

    /// Every frame: forward the tracker's feedback events and log each newly closed rep report.
    private func reportForm() {
        guard let tracker = formTracker else { return }
        liveSeverity = tracker.liveSeverity()
        let newReport = tracker.reports.last.flatMap { $0.repIndex > lastLoggedRep ? $0 : nil }
        // Bench press closes a rep's report 0.5 s after the count (lockout window), so log by rep index.
        for report in tracker.reports where report.repIndex > lastLoggedRep {
            formLog?.append(report)
            if VideoRunLog.terminalEvidence, let epoch = terminalJudgingEpoch, terminalCapture.accepts(epoch) {
                if VideoRunLog.terminalCandidate, [.squat, .pushUp].contains(tracker.exercise) {
                    let metrics = tracker.exercise == .squat ? ["knee": "knee_max", "hip": "hip_angle_max"] : ["elbow": "elbow_max"]
                    let original = TerminalObservationCandidate.Original(epoch: epoch, exercise: tracker.exercise.rawValue,
                        rep: report.repIndex, startFrame: report.startFrame, endFrame: report.endFrame, side: report.side,
                        threshold: tracker.exercise == .squat ? tracker.squat.noLockoutBelowSetMaxDegrees : tracker.pushUp.noLockoutBelowSetMaxDegrees,
                        originalMaxima: Dictionary(uniqueKeysWithValues: metrics.compactMap { k, v in report.metrics3D[v].map { (k, $0) } }))
                    let host = CACurrentMediaTime()
                    candidateLog("terminal_candidate_begin", TerminalObservationCandidate.Begin(original: original, hostTime: host))
                    terminalCandidate.begin(original, hostTime: host)
                    candidateReports()
                    terminalCandidateTimer?.invalidate()
                    terminalCandidateTimer = Timer.scheduledTimer(withTimeInterval: terminalCandidate.config.timeoutSeconds, repeats: false) { [weak self] _ in
                        MainActor.assumeIsolated {
                            guard let self, self.terminalCapture.accepts(epoch), self.terminalCandidate.pendingRep == original.rep else { return }
                            let now = CACurrentMediaTime()
                            VideoRunLog.shared?.write("terminal_candidate_tick", ["epoch": epoch, "rep": original.rep, "host_time": now])
                            self.terminalCandidate.expire(epoch: epoch, rep: original.rep, hostTime: now)
                            self.candidateReports()
                        }
                    }
                }
                VideoRunLog.shared?.write("terminal_rep", ["epoch": epoch, "rep": report.repIndex,
                    "start_frame": report.startFrame, "end_frame": report.endFrame,
                    "side": report.side, "form_source": report.formSource])
            }
            lastLoggedRep = report.repIndex
            DemoPoseLog.shared?.write("rep", ["rep": report.repIndex, "warnings": report.warnings,
                                              "warnings_3d": report.warnings3D ?? [], "form_source": report.formSource])
            if let log = VideoRunLog.shared {
                var line = report.dictionary
                line["judged_frame"] = judgingFrame?.index ?? -1
                log.write("rep", line)
            }
        }
        let events = tracker.drainEvents()
        // TRIAL BRANCH ONLY: BPT_DEBUG_CAPTION=0 (bpt_demo.json) hides the test-mode caption for demo recordings.
        if VideoCameraOptions.isActive, DemoConfig.environment["BPT_DEBUG_CAPTION"] != "0", let report = newReport {
            debugCaption = report.debugCaption(sent: events.map(\.key), enabled: tracker.common.enabledFeedbackKeys)
        }
        let nowArb = CACurrentMediaTime()
        for event in events {
            // Feedback arbitration: suppress contradictory praise_good right after a verified Step 3.1 spatial fault
            if exercise == .squat && event.key == "praise_good" && (nowArb - lastSpatialFaultAt) < 2.8 {
                print("[FormDiag] eval=legacy_form_tracker key=\(event.key) spoken=N reason=suppressed_by_spatial_fault")
                continue
            }
            print("[FormDiag] eval=legacy_form_tracker key=\(event.key) scope=\(event.scope.rawValue) spoken=Y")
            markStrongFault(key: event.key)
            guard let log = VideoRunLog.shared else { bridge?.sendFeedback(event); continue }
            let frame = judgingFrame
            var line: [String: Any] = ["key": event.key, "scope": event.scope.rawValue, "frame": frame?.index ?? -1]
            if let n = event.n { line["n"] = n }
            log.write("feedback_sent", line)
            bridge?.sendFeedback(event) { reply in
                var done = line
                done["reply"] = reply.map { "\($0)" } ?? NSNull()
                if let arrival = frame?.arrival { done["e2e_ms"] = (CACurrentMediaTime() - arrival) * 1000 }
                log.write("feedback_reply", done)
            }
        }
    }

    // MARK: Sets (Flutter startSet / endSet)

    private func startSet(_ index: Int) {
        if index > 1 {
            spatialEngine.enterExercisingImmediately()
            spatialEngine.resetCoaching()
        }
        if CameraPreviewOptions.motionObserverEnabled { motionProfileGate.clear(); motionObserverSession.begin() }
        if coachingCandidateEnabled { resetCoachingCandidate() }
        if VideoRunLog.terminalEvidence {
            if let old = terminalCapture.beginFlush() {
                candidateEnd(epoch: old, reason: "superseded_set")
                VideoRunLog.shared?.write("terminal_end", ["epoch": old, "reason": "superseded_set", "flush_complete": false, "incomplete": true])
            }
            terminalDrainTimer?.invalidate(); terminalDrainTimer = nil; terminalEndRequest = nil
            let epoch = terminalCapture.begin()
            terminalSetIndex = index
            var terminalStart:[String:Any] = ["epoch": epoch, "exercise": exercise.rawValue,
                "set": index, "time_basis": "sample_pts_seconds", "lookahead": CameraPreviewOptions.motion3DLookahead,
                "cadence": CameraPreviewOptions.motion3DCadence, "raw_source": "xs_output_before_constraints"]
            if experimentalCoachingEnabled, DemoConfig.environment["BPT_EXPERIMENTAL_CRITERIA_CANDIDATE"]=="1" {
                do {
                    if let config=try coachingCandidateConfiguration.get() {
                        terminalStart["coaching_candidate_config"]=["schema":"bpt.core3-candidate-config.v1","experimentID":config.experimentID,"experimentDeclaredAt":config.experimentDeclaredAt,"evaluationMode":config.evaluationMode,"source":config.source,"variant":config.variant,"captureId":coachingCandidateCaptureID,"parameters":config.parameters,"parameterProvenance":config.provenance,"registryVersion":CoachingCandidateEngine.registry["revision"]!]
                    }
                } catch { terminalStart["coaching_candidate_configuration_error"]=true }
            }
            VideoRunLog.shared?.write("terminal_start",terminalStart)
            if VideoRunLog.terminalCandidate {
                candidateLog("terminal_candidate_config", terminalCandidate.config)
                terminalCandidate.start(epoch: epoch)
                VideoRunLog.shared?.write("terminal_candidate_start", ["epoch": epoch])
            }
        }
        VideoRunLog.shared?.write("start_set", ["set": index])
        betweenSets = false
        guard WorkoutDebugFlags.setRecording, let directory = WorkoutSetRecorder.directory() else { return }
        recording = true
        // Squat recording starts ONLY once feet are aligned & Spatial Prep transitions into .exercising!
        captureManager.recordingArmed = (exercise != .squat) || (spatialEngine.step == .exercising)
        WorkoutSetRecorder.prune(directory: directory, keep: WorkoutSetRecorder.keepFiles - 1)
        let name = WorkoutSetRecorder.fileName(exercise: exercise.rawValue, setIndex: index)
        captureManager.startRecording(to: directory.appendingPathComponent(name))
    }

    /// Set-scope feedback (참고 keys, n = reps in the set), then onSetEnd once the file is closed.
    private func endSet(_ index: Int) {
        VideoRunLog.shared?.write("end_set_received", ["set": index, "between_sets": betweenSets])
        guard !betweenSets, let generation = ingressGeneration.snapshot() else { return }
        betweenSets = true
        if CameraPreviewOptions.motionObserverEnabled { motionObserverSession.end(); motionProfileGate.clear() }
        if coachingCandidateEnabled { resetCoachingCandidate(end: true) }
        let evidenceEpoch = VideoRunLog.terminalEvidence ? terminalCapture.beginFlush() : nil
        let evidenceEndHost = CACurrentMediaTime()
        recording = false
        // The last `lookahead` frames are still in the 3D window: judge them (window clamped at the newest frame)
        // before the set summary.
        guard lifter != nil else { return finishEndSet(index, generation:generation, evidenceEpoch: evidenceEpoch, evidenceEndHost: evidenceEndHost) }
        liftQueue.async { [weak self] in
            guard let self, self.ingressGeneration.accepts(generation) else { return }
            let flushed = try? self.lifter?.flush()
            let tail = flushed ?? []
            let flushSucceeded = flushed != nil
            VideoRunLog.shared?.write("end_set_flush", ["set": index, "tail_frames": tail.count,
                                                        "tail_states": tail.map { $0.1.state.rawValue },
                                                        "tail_frame_index": tail.map { $0.1.frameIndex }])
            let observerDeliveries = self.motionObserverDeliveries
            if CameraPreviewOptions.motionObserverEnabled { observerDeliveries.enter() }
            Task { @MainActor in
                defer { if CameraPreviewOptions.motionObserverEnabled { observerDeliveries.leave() } }
                guard self.ingressGeneration.accepts(generation) else {
                    for (result,_) in tail { self.terminalCapture.delivered(epoch:result.terminalEpoch,frame:result.frameIndex,failed:true) }
                    return
                }
                let currentEvidence = self.terminalCapture.accepts(evidenceEpoch)
                if currentEvidence { self.terminalFlushing = true }
                for (result, frame3D) in tail { self.handleLifted(result, frame3D) }
                if currentEvidence { self.terminalFlushing = false }
                self.finishEndSet(index, generation:generation, evidenceEpoch: evidenceEpoch, flushSucceeded: flushSucceeded, evidenceEndHost: evidenceEndHost)
            }
        }
    }

    private func finishEndSet(_ index: Int, generation: String, evidenceEpoch: Int? = nil, flushSucceeded: Bool = false, evidenceEndHost: Double? = nil) {
        guard ingressGeneration.accepts(generation) else { return }
        if !flushSucceeded { motionObserverLog?.markIncomplete(.flushFailure) }
        if motionObserverFinishAtSetEnd {
            motionObserverFinishAtSetEnd = false
            finishMotionObserverAfterDrain()
        }
        defer {
            if VideoRunLog.terminalEvidence, let epoch = evidenceEpoch, terminalCapture.accepts(epoch) {
                requestTerminalDrain(epoch: epoch, flushSucceeded: flushSucceeded, hostTime: evidenceEndHost ?? CACurrentMediaTime())
            }
        }
        // 심층분석용 반복 목록에 마지막 벤치 반복까지 넣는다. 녹화가 꺼진 기본 동작은 그대로 둔다.
        if WorkoutDebugFlags.setRecording {
            benchPressEvaluator?.finishPendingFormRep()
            reportForm()
        }
        let tracker = formTracker
        let useStep31Squat = (exercise == .squat && latestStep31 != nil)
        let legacyWorst = tracker.flatMap {
            FeedbackJoint.worst(setCounts: $0.endSet(), enabled: $0.common.enabledFeedbackKeys,
                                ruleOrder: FormWarningTracker.ruleOrder($0.exercise))
        }
        let step31RuleOrder = ["squat_knee_valgus", "squat_heel_rise", "squat_hip_shift", "squat_hips_first", "squat_fast_descent", "squat_shallow", "squat_lean_drift"]
        let step31Worst = useStep31Squat
            ? FeedbackJoint.worst(setCounts: spatialEngine.setWarningCounts,
                                  enabled: Set(step31RuleOrder),
                                  ruleOrder: step31RuleOrder)
            : nil
        let worstJoint = useStep31Squat ? step31Worst : legacyWorst
        let drainedEvents = tracker?.drainEvents() ?? []
        if !useStep31Squat {
            for event in drainedEvents {
                guard let log = VideoRunLog.shared else { bridge?.sendFeedback(event); continue }
                var line: [String: Any] = ["key": event.key, "scope": event.scope.rawValue, "frame": -1, "set": index]
                if let n = event.n { line["n"] = n }
                log.write("feedback_sent", line)
                bridge?.sendFeedback(event) { reply in
                    var done = line
                    done["reply"] = reply.map { "\($0)" } ?? NSNull()
                    log.write("feedback_reply", done)
                }
            }
        }
        VideoRunLog.shared?.write("set_end_sent", ["set": index, "worst_joint": worstJoint ?? NSNull()])
        let reports = tracker?.reports ?? []
        let step31RepWarnings = spatialEngine.completedRepWarnings
        captureManager.finishRecording { [weak self] url, times, duration in
            Task { @MainActor in
                guard let self, self.ingressGeneration.accepts(generation) else { return }
                var reps: [[String: Any]] = []
                var previousEnd = 0.0
                for (rIdx, report) in reports.enumerated() {
                    guard let first = times[report.startFrame], let last = times[report.endFrame] else { continue }
                    // 앞 반복의 마지막 관측 프레임을 공유해도 다음 반복을 통째로 버리지 않는다.
                    let start = max(first, previousEnd)
                    let end = min(duration, last + 1000 / 30)
                    guard end - start >= 100 else { continue }
                    let effectiveWarnings = (useStep31Squat && rIdx < step31RepWarnings.count)
                        ? step31RepWarnings[rIdx]
                        : report.warnings
                    reps.append(["repIndex": reps.count + 1, "startMs": start, "endMs": end,
                                 "side": report.side, "onDeviceWarnings": effectiveWarnings,
                                 "onDeviceRepIndex": report.repIndex,
                                 "onDeviceMetrics2D": report.metrics2D.filter { $0.value.isFinite },
                                 "onDeviceMetrics3D": report.metrics3D.filter { $0.value.isFinite }])
                    previousEnd = end
                }
                let metadata: [String: Any] = ["schemaVersion": 1, "sessionId": UUID().uuidString,
                                               "timebase": "video_ms", "reps": reps]
                self.bridge?.sendSetEnd(setIndex: index, videoLocalPath: url?.path, worstJoint: worstJoint,
                                         deepAnalysis: url == nil || reps.isEmpty ? nil : metadata)
            }
        }
    }

    private func startPerfLog() {
        guard WorkoutDebugFlags.perfLog, let log = WorkoutPerfLog(exercise: exercise.rawValue) else { return }
        captureManager.perfLog = log
        UIDevice.current.isBatteryMonitoringEnabled = true
        perfTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                log.flush(battery: UIDevice.current.batteryLevel, recording: self.recording)
            }
        }
    }

    private func setup() {
        ingressGeneration.activate(nil)
        // A capture task can sync-wait on liftQueue (BPT_3D_ASYNC=0), so drain processing first.
        // Neither queue waits for the main actor. Late old-source callbacks fail their entry gate.
        captureManager.drainProcessingForSetup()
        liftQueue.sync {}
        closeNativeFaultEvidence("setup_replaced")
        if coachingCandidateEnabled { resetCoachingCandidate() }
        let workspace: RTMPoseInputWorkspace
        do {
            rtmpose = try loadModel(named: RTMPoseModel.workout.rawValue)
            workspace = try RTMPoseInputWorkspace()
        } catch {
            statusText = "Failed to load RTMPose: \(error.localizedDescription)"
            return
        }

        switch exercise {
        case .deadlift: deadliftEvaluator = DeadliftEvaluator()
        case .benchPress: benchPressEvaluator = BenchPressEvaluator()
        case .squat: squatEvaluator = SquatEvaluator()
        case .barbellRow: barbellRowEvaluator = BarbellRowEvaluator()
        case .pushUp: pushUpEvaluator = PushUpEvaluator()
        }
        if let tracker = formTracker {
            strictness.apply(to: tracker)
            formLog = WorkoutFormLog(exercise: tracker.exercise)
        }

        if CameraPreviewOptions.enableMotion3DForCamera {
            // 3D is part of the analysis: no silent 2D-only fallback when the model is missing.
            do {
                let xs = try loadModel(named: "motionagformer_xs")
                lifter = MotionAGFormerLive(lookahead: CameraPreviewOptions.motion3DLookahead,
                                            cadence: CameraPreviewOptions.motion3DCadence,
                                            predict: MotionAGFormerCoreML.predictor(xs))
                if CameraPreviewOptions.motionObserverEnabled {
                    let name: String
                    switch exercise { case .pushUp: name = "pushup"; case .squat: name = "squat"; case .barbellRow: name = "barbell_row"; default: name = exercise.rawValue }
                    do {
                        if let config = try ExerciseMotionObserver.Configuration.parse(environment: DemoConfig.environment, exercise: name, isVideo: VideoCameraOptions.isActive) {
                            let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                            motionObserverLog = try ExerciseMotionObserverLog(directory: documents.appendingPathComponent("motion_observer_runs", isDirectory: true))
                            lifter?.motionObserver = ExerciseMotionObserver(configuration: config)
                        }
                    } catch { VideoRunLog.shared?.write("motion_observer_configuration_error", ["reason": "profile_or_configuration_unavailable", "adopted_for_feedback": false]) }
                }
                lifter?.constraints.reflectFlippedKnee = exercise == .squat  // Fit3D S6: squat only
                if CameraPreviewOptions.adaptive3D, let formExercise = formTracker?.exercise {
                    lifter?.adaptive = AdaptiveRelationConstraint(exercise: formExercise)
                }
                // Test-only (video mode driver): the clip subject's calibration bone lengths, as a calibration result would give.
                lifter?.constraints.calibrationTargetsCm = VideoCameraOptions.boneTargetsCm
                formTracker?.common.personalBodyCm = VideoCameraOptions.personalBodyCm
                formTracker?.common.form3DRequired = true
                if VideoCameraOptions.allFeedbackKeys {
                    // NON-DEFAULT test flag: show what every warning key WOULD send to the user.
                    formTracker?.common.enabledFeedbackKeys = FormWarningTracker.allKeys
                }
                if CameraPreviewOptions.motion3DGravity {
                    motion = DeviceMotionMonitor()
                    motion?.start()
                }
            } catch {
                statusText = "Failed to load MotionAGFormer-XS: \(error.localizedDescription)"
                return
            }
        }

        if !CameraPreviewOptions.supportCorridor && (CameraPreviewOptions.wristAnchor || WristFloorAnchor.enabledByFlutter) && exercise == .pushUp { wristAnchor = WristFloorAnchor() }
        let handEnabled = (CameraPreviewOptions.enableMotion3DForCamera && CameraPreviewOptions.motion3DWristFromHands)
            || exercise.handBranchEnabled(override: CameraPreviewOptions.handBranchOverride)
        if handEnabled {
            handLandmarkers = MediaPipeHandLandmarkerPair()
            print("CameraPosePreview hand landmarkers initialized: \(handLandmarkers?.statusDescription ?? "nil")")
        }

        if !VideoCameraOptions.isActive {
            floorMotion.start()
            do { try captureManager.configure() }
            catch { statusText = "Failed to configure camera: \(error.localizedDescription)"; return }
        }

        if CameraPreviewOptions.nativeFaultEvidenceEnabled, let tracker = formTracker {
            do {
                let documents = FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0]
                let runID = UUID().uuidString
                let evidence = try FormFaultEvidence.file(directory:documents.appendingPathComponent("native_fault_evidence",isDirectory:true),
                    runID:runID,binding:["provenance":"live_observed_judgements_only", "exercise":tracker.exercise.rawValue,
                        "expectedInputManifestAvailable":false])
                nativeFaultEvidence = evidence; tracker.faultEvidence = evidence
            } catch {
                VideoRunLog.shared?.write("native_fault_capture_error",["reason":"open_failed"])
            }
        }

        let rtmposeModel = self.rtmpose
        let handLandmarkRunner = self.handLandmarkers
        let context = self.ciContext

        let sourceBinding = CameraIngressBinding(faultRunID:nativeFaultEvidence?.runID)
        ingressGeneration.activate(sourceBinding.generation)
        let frameHandler: CameraCaptureManager.FrameHandler = { [weak self, context] sampleBuffer, frameIdx, arrival, source in
            guard let self, let rtmposeModel, self.ingressGeneration.acceptsIngress(sourceBinding.generation) else { return false }
            let ingress = sourceBinding.frame(processingFrame:frameIdx,source:source)
            self.processFrame(sampleBuffer,frameIdx:frameIdx,arrival:arrival,ingress:ingress,
                rtmpose:rtmposeModel,workspace:workspace,
                handLandmarkers:handLandmarkRunner,ciContext:context)
            return self.ingressGeneration.accepts(ingress)
        }
        captureManager.onFrame = frameHandler
        if VideoCameraOptions.isActive {
            let manager = captureManager
            let source = VideoCameraSource(urls:VideoCameraOptions.clips,loops:VideoCameraOptions.loops,
                deliver:{ sampleBuffer,arrival in
                    manager.deliverExternal(sampleBuffer,arrival:arrival,source:nil,handler:frameHandler)
                },deliverIndexed:{ sampleBuffer,arrival,source in
                    manager.deliverExternal(sampleBuffer,arrival:arrival,source:source,handler:frameHandler)
                },onFinish:{ [weak self] in Task { @MainActor in
                    guard let self, self.ingressGeneration.acceptsIngress(sourceBinding.generation) else { return }
                    self.videoFinished()
                } })
            videoSource = source; videoDisplayLayer = source.displayLayer
        }

        bridge?.onObserverProfile = { [weak self] method, args in
            guard let self, CameraPreviewOptions.motionObserverEnabled else { return ["accepted": false, "reason": "observer_disabled"] }
            let enabled = DemoConfig.environment["BPT_MOTION_OBSERVER_ACCOUNT_PROFILE"] == "1"
            if method == "beginMotionObserverProfileBinding" {
                guard !VideoCameraOptions.isActive else { self.motionProfileGate.clear(); return ["accepted": false, "reason": "recorded_video_profile_forbidden"] }
                _ = self.motionObserverSession.rotateIfCurrent(self.motionObserverSession.snapshot())
                guard enabled, let binding = args["binding"] as? String else { self.motionProfileGate.clear(); return ["accepted": false, "reason": "disabled_or_invalid_binding"] }
                let accepted = self.motionProfileGate.begin(binding)
                return ["accepted": accepted, "profileCleared": true]
            }
            let result = self.motionProfileGate.accept(args, sourceSession: self.motionObserverSession.snapshot(), enabled: enabled, isVideo: VideoCameraOptions.isActive)
            if result["accepted"] as? Bool != true, result["reason"] as? String != "stale_binding" {
                _ = self.motionObserverSession.rotateIfCurrent(self.motionObserverSession.snapshot())
            }
            self.motionObserverLog?.write(["type": "account_profile_binding", "outcome": result, "scope": "same_account_live_camera_assumption"])
            return result
        }
        bridge?.onCandidateDiagnostics = { [weak self] in
            guard let self else { return [:] }
            var value = self.coachingCandidateSession.diagnostics()
            value.merge(["schema": "bpt.coaching-candidate-live-diagnostics.v1", "testFixture": true,
                "enabled": self.coachingCandidateEnabled, "terminalEvidenceEnabled": VideoRunLog.terminalEvidence,
                "processedFrames": self.coachingCandidateProcessedFrames, "mappedFrames": self.coachingCandidateMappedFrames,
                "stoppedGenerationFrames": self.coachingCandidateStoppedFrames,
                "knownCandidateDecisions": self.coachingCandidateKnownDecisions,
                "lastSource": self.coachingCandidateLastSource], uniquingKeysWith: { _, new in new })
            return value
        }
        bridge?.onCandidateSelfTest = { [weak self] stage in
            guard let self,DemoConfig.environment["BPT_COACHING_CANDIDATE_TEST_FIXTURE"]=="1",let declaredAt=DemoConfig.environment["BPT_COACHING_CANDIDATE_DECLARED_AT"],let packet=try? self.coachingCandidateSelfTest.run(stage:stage,declaredAt:declaredAt) else {return nil}
            if stage=="positive" {self.bridge?.sendCoachingCandidateProposal(packet)} else {self.bridge?.sendCoachingCandidateClear(packet)}
            return ["schema":"bpt.coaching-candidate-synthetic-witness.v1","synthetic":true,"stage":stage,"captureId":packet["captureId"] ?? NSNull(),"source":packet["source"] ?? [:]]
        }
        bridge?.onStartSet = { [weak self] in self?.startSet($0) }
        bridge?.onEndSet = { [weak self] in self?.endSet($0) }
        rotationMotion?.start()
        if let options = setupOptions, lifter != nil, let formExercise = formTracker?.exercise {
            exerciseSetup = ExerciseSetup(exercise: formExercise, reference: options.reference)
            bridge?.onResetSetup = { [weak self] in self?.resetSetup() }
            bridge?.onSetSetupVariant = { [weak self] variant, reference in
                self?.setupVariant = variant
                if let reference { self?.exerciseSetup?.reference = reference }
                self?.lastSetupSignature = nil
            }
        }
        startSet(1)
        startPerfLog()
        if let videoSource { videoSource.start() } else { captureManager.start() }
        cameraRunning = true
        keepScreenAwake(true, reason: "camera_start")
        observeAppLifecycle()
        statusText = "Running"
        VideoRunLog.shared?.write("camera_started", [
            "exercise": exercise.rawValue, "hands": handEnabled, "xs": lifter != nil,
            "lookahead": CameraPreviewOptions.motion3DLookahead, "cadence": CameraPreviewOptions.motion3DCadence,
            "async": CameraPreviewOptions.motion3DAsync, "wrists_from_hands": CameraPreviewOptions.motion3DWristFromHands,
            "gravity": CameraPreviewOptions.motion3DGravity,
            "forced_capture_rotation": CaptureRotation.forced.map { $0.rawValue as Any } ?? NSNull(),
            "enabled_feedback_keys": Array(formTracker?.common.enabledFeedbackKeys ?? []).sorted(),
            "form3d_required": formTracker?.common.form3DRequired ?? false,
            "reflect_flipped_knee": lifter?.constraints.reflectFlippedKnee ?? false,
            "adaptive_3d": CameraPreviewOptions.adaptive3D, "exercise_setup": exerciseSetup != nil, "wrist_anchor": wristAnchor != nil,
            "bone_targets": VideoCameraOptions.boneTargetsCm.map { ["file": VideoCameraOptions.environment["BPT_BONE_TARGETS"] ?? "",
                                                                     "segments": $0.count] as Any } ?? NSNull(),
            "hand_dedupe": CameraPreviewOptions.handDedupe,
            "idle_timer_disabled": UIApplication.shared.isIdleTimerDisabled,
            "rtmpose": RTMPoseModel.workout.rawValue,
        ])
        print("CameraPosePreview started exercise=\(exercise.rawValue) hand=\(handEnabled) 3d=\(lifter != nil) lookahead=\(CameraPreviewOptions.motion3DLookahead) cadence=\(CameraPreviewOptions.motion3DCadence) async=\(CameraPreviewOptions.motion3DAsync)")
    }

    private nonisolated func processFrame(
        _ sampleBuffer: CMSampleBuffer,
        frameIdx: Int,
        arrival: CFTimeInterval,
        ingress: CameraFrameIngress,
        rtmpose: MLModel,
        workspace: RTMPoseInputWorkspace,
        handLandmarkers: MediaPipeHandLandmarkerPair?,
        ciContext: CIContext
    ) {
        guard ingressGeneration.acceptsIngress(ingress) else { return }
        let terminalEpoch = VideoRunLog.terminalEvidence ? terminalCapture.capture(frame: frameIdx) : nil
        let candidateEpoch = coachingCandidateEnabled ? coachingCandidateSession.snapshot() : nil
        let observerRevision = CameraPreviewOptions.motionObserverEnabled ? motionObserverSession.revision() : 0
        var observerEpoch = CameraPreviewOptions.motionObserverEnabled ? motionObserverSession.snapshot() : nil
        var accountProfile = motionProfileGate.snapshot(session: observerEpoch)
        var terminalHandedOff = false
        defer {
            if !terminalHandedOff { terminalCapture.delivered(epoch: terminalEpoch, frame: frameIdx, failed: true) }
        }
        autoreleasepool {
            do {
                let arrivedAt = arrival
                let timestampMs = Self.timestampMs(sampleBuffer, fallback: frameIdx)
                // From here on everything (crop, RTMPose, hands, evaluators, 3D input) is in the analysis frame.
                let rotation = updateCaptureRotation()
                captureManager.recordingRotation = -rotation.rawValue
                let cgImage = try Self.cgImageFromSampleBuffer(sampleBuffer, ciContext: ciContext, rotation: rotation)
                guard let estimate = try cropTracker.estimate(cgImage, model: rtmpose, workspace: workspace,
                                                              personCrop: CameraPreviewOptions.personCropInput) else {
                    return
                }
                let decoded = estimate.decoded, inverseAffine = estimate.inverseAffine
                let rawCoco17 = estimate.coco17

                // Hand branch
                let handResults: [HandLandmarkResult]
                let leftHand: HandLandmarkResult?
                let rightHand: HandLandmarkResult?
                if let handLandmarkers = handLandmarkers {
                    let handImage = UIImage(cgImage: cgImage)
                    let handFrame = BundledVideoHandFrameProcessor.runWristCropHands(
                        image: handImage,
                        rawCoco17: rawCoco17,
                        imageWidth: Double(cgImage.width),
                        imageHeight: Double(cgImage.height),
                        timestampMs: timestampMs,
                        handLandmarkers: handLandmarkers,
                        cropSize: CameraPreviewOptions.handCropSize,
                        confidenceThreshold: CameraPreviewOptions.wristConfidenceThreshold
                    )
                    handResults = handFrame.handResults
                    leftHand = handFrame.leftHand
                    rightHand = handFrame.rightHand
                } else {
                    handResults = []
                    leftHand = nil
                    rightHand = nil
                }

                // XS input wrists: MediaPipe where accepted (same-hand dedupe, reject crossed, forearm gate), else RTMPose.
                // The overlay draws the same 2D, so its wrist never jumps to the other hand (lift-refine).
                let point = { (hand: HandLandmarkResult?) in hand?.wristFramePoint.map { PosePoint(x: $0.x, y: $0.y) } }
                let landmarks = { (hand: HandLandmarkResult?) in hand?.frameLandmarks.map { PosePoint(x: $0.x, y: $0.y) } ?? [] }
                let sameHand = CameraPreviewOptions.handDedupe
                    && MotionAGFormerWristSource.sameHand(landmarks(leftHand), landmarks(rightHand))
                let wrists = (lifter == nil || CameraPreviewOptions.motion3DWristFromHands)
                    ? MotionAGFormerWristSource.input(raw: rawCoco17, left: point(leftHand), right: point(rightHand), sameHand: sameHand)
                    : MotionAGFormerWristSource.Result(input: rawCoco17)
                // Push-up wrist floor anchor (experimental): one wrist value for the overlay, the XS input and the
                // evaluators; a gap of 0.5 s without a person starts it over (as the 3D window).
                var anchoredInput = wrists.input
                var anchorStates: [String]?
                if wristAnchor != nil {
                    if wristAnchorResetPending || frameIdx - wristAnchorLastFrame > 15 {
                        wristAnchor?.reset()
                        wristAnchorResetPending = false
                    }
                    wristAnchorLastFrame = frameIdx
                    if let anchored = wristAnchor?.update(anchoredInput, active: wristAnchorActive) {
                        anchoredInput = anchored.keypoints
                        anchorStates = WristFloorAnchor.wrists.map { anchored.states[$0.0]?.rawValue ?? "none" }
                    }
                }
                let input2D = anchoredInput
                let visualCoco17 = input2D
                let sourceTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                let sourcePTS = CMTimeGetSeconds(sourceTime)
                var supportOutput: PushUpSupportEvidence2D.Output?
                if CameraPreviewOptions.supportCorridor && exercise == .pushUp {
                    let control = supportControl.snapshot()
                    if estimate.recheckSwitched == true { supportEpoch += 1; supportEvidence.reset() }
                    // Inverse-affine crop region changes are conservative reset boundaries, even though coordinates
                    // have been transformed back into the analysis image. No old crop identity is assumed stable.
                    let crop = "\(inverseAffine.a),\(inverseAffine.b),\(inverseAffine.c),\(inverseAffine.d),\(inverseAffine.e),\(inverseAffine.f)"
                    supportOutput = supportEvidence.update(.init(keypoints: input2D, sourcePTS: sourcePTS,
                        width: Double(cgImage.width), height: Double(cgImage.height), rotation: rotation.rawValue,
                        epoch: "\(control.generation)/\(supportEpoch)/\(crop)", supportActive: control.eligible && CameraPreviewOptions.controlledSupport(at: sourcePTS),
                        cameraEvidence: VideoCameraOptions.isActive && CameraPreviewOptions.fixedSupportReplay
                            ? .controlledReplayAssertion : .unknown, sameHandRejected: sameHand))
                }

                if CameraPreviewOptions.motionObserverEnabled, estimate.recheckSwitched == true { motionProfileGate.clear(); accountProfile = nil; observerEpoch = motionObserverSession.rotateIfCurrent(observerEpoch) }
                let extraPoints = PoseCoordinateTransforms.applyInverseAffineToExtra(decoded: decoded, inverseAffine: inverseAffine)
                let headTopPt: PoseKeypoint? = extraPoints.first
                let liveIntrinsics = Self.extractIntrinsics(
                    from: sampleBuffer,
                    width: Double(cgImage.width),
                    height: Double(cgImage.height),
                    fovDeg: captureManager.activeFOVDegrees
                )
                let fmState = floorMotion.state
                let liveGrav: SIMD3<Double>? = (fmState.isAvailable && fmState.gravity.count == 3)
                    ? SIMD3<Double>(fmState.gravity[0], fmState.gravity[1], fmState.gravity[2])
                    : nil

                let profileSnapshot = setupOptions?.bodyProfile ?? [:]
                let exerciseName = exercise.rawValue
                macStreamer.enqueueIfIdle(
                    cgImage: cgImage,
                    frameIndex: frameIdx,
                    tHost: arrivedAt,
                    rotation: rotation.rawValue,
                    exercise: exerciseName,
                    intrinsics: liveIntrinsics,
                    gravity: liveGrav,
                    bodyProfile: profileSnapshot,
                    coco17: rawCoco17,
                    extra9: extraPoints
                )

                var result = CameraProcessingResult(
                    frameIndex: frameIdx,
                    rotation: rotation,
                    imageWidth: Double(cgImage.width),
                    imageHeight: Double(cgImage.height),
                    visualCoco17: visualCoco17,
                    rawCoco17: CameraPreviewOptions.supportCorridor ? rawCoco17 : (anchorStates != nil ? input2D : rawCoco17),
                    feet: PoseCoordinateTransforms.applyInverseAffineToFeet(
                        decoded: decoded,
                        inverseAffine: inverseAffine
                    ),
                    handResults: handResults,
                    headTop: headTopPt,
                    intrinsics: liveIntrinsics,
                    imuGravity: liveGrav
                )
                result.arrivedAt = arrivedAt
                result.supportCorridor = supportOutput
                result.sourcePTS = sourcePTS.isFinite ? sourcePTS : nil
                result.sourceTimeValue = sourceTime.isValid ? sourceTime.value : nil
                result.sourceTimeScale = sourceTime.isValid ? sourceTime.timescale : nil
                result.sourceTimeEpoch = sourceTime.epoch
                result.sourceTimeFlags = sourceTime.flags.rawValue
                result.ingress = ingress
                result.sourceIndex = ingress.sourceIndex
                result.terminalEpoch = terminalEpoch
                result.coachingCandidateEpoch = candidateEpoch
                result.motionObserverEpoch = observerEpoch
                result.motionObserverAccountProfile = accountProfile
                if terminalEpoch != nil || candidateEpoch != nil { result.terminalDetector2D = rawCoco17 }
                result.wristAnchor = anchorStates

                guard lifter != nil else {
                    terminalCapture.delivered(epoch: terminalEpoch, frame: frameIdx, failed: true)
                    terminalHandedOff = true
                    Task { @MainActor [weak self] in
                        self?.handleProcessingResult(result)
                    }
                    return
                }
                // 3D path: the XS input gets the MediaPipe wrists (same frame, computed above); the overlay shows the
                // 2D at once, the evaluators get frame t with its own 3D `lookahead` frames later.
                result.wristsReplaced = (wrists.replacedLeft, wrists.replacedRight)
                result.sameHandDropped = sameHand && leftHand != nil && rightHand != nil
                perfLog?.sample("pose2d_hands", ms: (CACurrentMediaTime() - arrivedAt) * 1000)
                let shown = result
                terminalHandedOff = true
                Task { @MainActor [weak self] in self?.showFrame(shown) }
                let bookkeeping = terminalCapture
                let lift = { [weak self] in
                    guard let self, self.ingressGeneration.accepts(shown.ingress) else {
                        bookkeeping.delivered(epoch: shown.terminalEpoch, frame: frameIdx, failed: true)
                        return
                    }
                    let t0 = CACurrentMediaTime()
                    let observerSource: ExerciseMotionObserver.Source?
                    if let epoch = shown.motionObserverEpoch, self.motionObserverSession.accepts(epoch) {
                        observerSource = ExerciseMotionObserver.Source(session: epoch, frame: frameIdx,
                            sourceIndex: shown.sourceIndex,
                            pts: shown.sourcePTS, timeValue: shown.sourceTimeValue, timeScale: shown.sourceTimeScale,
                            rotation: shown.rotation.rawValue, width: cgImage.width, height: cgImage.height, isVideo: VideoCameraOptions.isActive, profileBinding: shown.motionObserverAccountProfile?.binding)
                    } else { observerSource = nil }
                    do {
                        let before = self.lifter?.inferences ?? 0
                        let ready = try self.lifter?.push(frameIndex: frameIdx, coco17: input2D, imageWidth: cgImage.width,
                                                          imageHeight: cgImage.height, captureRotation: shown.rotation, observerSource: observerSource, observerProfile: shown.motionObserverAccountProfile,
                                                          payload: shown) ?? []
                        let liftMs = (CACurrentMediaTime() - t0) * 1000
                        self.perfLog?.sample("lift3d", ms: liftMs)
                        if let log = VideoRunLog.shared {
                            log.count("xs_inferences", (self.lifter?.inferences ?? 0) - before)
                            log.count("lift_us", Int(liftMs * 1000))
                        }
                        let observerDeliveries = self.motionObserverDeliveries
                        if CameraPreviewOptions.motionObserverEnabled { observerDeliveries.enter() }
                        Task { @MainActor [weak self] in
                            defer { if CameraPreviewOptions.motionObserverEnabled { observerDeliveries.leave() } }
                            for (r, frame3D) in ready {
                                if let self { self.handleLifted(r, frame3D) }
                                else { bookkeeping.delivered(epoch: r.terminalEpoch, frame: r.frameIndex, failed: true) }
                            }
                        }
                    } catch {
                        self.terminalCapture.delivered(epoch: shown.terminalEpoch, frame: frameIdx, failed: true)
                        self.recordMotionObserverProcessingFailure(revision: observerRevision)
                        print("CameraPosePreview 3D error frame=\(frameIdx): \(error)")
                    }
                }
                if CameraPreviewOptions.motion3DAsync { liftQueue.async(execute: lift) } else { liftQueue.sync(execute: lift) }
            } catch {
                recordMotionObserverProcessingFailure(revision: observerRevision)
                if frameIdx % CameraPreviewOptions.debugLogEveryNFrames == 0 {
                    print("CameraPosePreview frame processing error: \(error)")
                }
            }
        }
    }

    @MainActor
    private func displayKeypoints(_ result: CameraProcessingResult) -> [PoseKeypoint] {
        let smoothed = overlaySmoother.smooth(result.visualCoco17, at: CACurrentMediaTime())
        return result.supportCorridor?.display(over: smoothed) ?? smoothed
    }

    /// Overlay only (3D path): the newest 2D right away, status/rep from the last judged frame.
    @MainActor
    private func showFrame(_ result: CameraProcessingResult) {
        guard ingressGeneration.accepts(result.ingress) else { return }
        if currentFrame?.rotation != result.rotation { overlaySmoother = OverlaySmoother() }

        let now = CACurrentMediaTime()
        let smpl = liveSMPLProfile
        let K = result.intrinsics ?? CalibrationStore.Intrinsics(
            fx: max(result.imageWidth, result.imageHeight) * 0.85,
            fy: max(result.imageWidth, result.imageHeight) * 0.85,
            cx: result.imageWidth * 0.5,
            cy: result.imageHeight * 0.5,
            source: "fallback"
        )
        var floor = floorCalibrator.update(
            coco17: result.rawCoco17,
            feet: result.feet,
            headTop: result.headTop,
            intrinsics: K,
            gravity: result.imuGravity,
            smpl: smpl,
            raw3D: latestRaw3DForPitch,
            imageWidth: result.imageWidth,
            imageHeight: result.imageHeight
        )
        let wasPrepping = (latestPrep?.step ?? .spaceCalibration) != .exercising
        let (leftFoot, rightFoot) = prepFootTracker.update(
            coco17: result.rawCoco17,
            feet: result.feet,
            K: K,
            floor: floor,
            smpl: smpl,
            canSampleHeelBaseline: false
        )
        let prep = spatialEngine.updatePrep(
            now: now,
            coco17: result.rawCoco17,
            headTop: result.headTop,
            imageWidth: result.imageWidth,
            imageHeight: result.imageHeight,
            intrinsics: K,
            floor: &floor,
            floorCalibrator: floorCalibrator,
            gravity: result.imuGravity,
            leftFoot: leftFoot,
            rightFoot: rightFoot,
            smpl: smpl
        )
        // Arm set recording & reset heel/evaluator baselines (keep standing shift baseline from STEP 02-03!)
        if wasPrepping && prep.step == .exercising {
            liftFootTracker.resetHeelBaseline()
            squatEvaluator?.reset()
            spatialEngine.resetCoaching()
            strongRedUntil.removeAll()
            lastSpatialFaultAt = 0
            captureManager.recordingArmed = true
            print("SpatialPrep -> .exercising: armed 60s set recording & reset heel/evaluator baselines!")
        }
        latestFloor = floor
        latestPrep = prep
        if result.frameIndex % 30 == 0 && prep.step != .exercising {
            print(String(format: "SpatialPrep f=%d step=%d prog=%.2f border=%.2f sweep=%.2f floorLock=%@ hCam=%.2fm origZ=%.2fm msg=%@",
                         result.frameIndex, prep.step.rawValue, prep.stepProgress, prep.borderTraceProgress,
                         prep.floorSweepProgress, floor.isLocked ? "Y" : "N", floor.hCamM,
                         prep.sessionOriginWorldXZ.y, prep.koriMessageKey))
        }

        // Push spatialPrep state to Flutter HUD (4-bar progress + Cory guidance + smooth transition into REPS/SET)
        let prepSig = "\(prep.step.rawValue)/\(Int((prep.stepProgress * 20).rounded()))/\(prep.koriMessageKey)/\(prep.showMinimap)/\(prep.koriVoiceTriggerId ?? "")"
        if prepSig != lastSpatialPrepSentKey && (now - lastSpatialPrepSentAt >= 0.10 || prep.step.rawValue == 0) {
            lastSpatialPrepSentKey = prepSig
            lastSpatialPrepSentAt = now
            var payload: [String: Any] = [
                "step": prep.step.rawValue,
                "active": prep.step != .exercising,
                "progress": prep.stepProgress,
                "fadeOutAlpha": prep.fadeOutAlpha,
                "messageKey": prep.koriMessageKey,
                "messageKo": prep.koriMessageKo,
                "messageEn": prep.koriMessageEn,
                "showMinimap": prep.showMinimap,
                "floorLocked": floor.isLocked,
                "pitchCalibrated": floor.pitchCalibrated,
                "calPitchDeg": (floor.calPitchRad * 180.0 / .pi * 10.0).rounded() / 10.0,
            ]
            if let vid = prep.koriVoiceTriggerId {
                payload["voiceId"] = vid
            }
            bridge?.sendUpdate(
                rep: lastReportedRep ?? 0,
                status: lastReportedStatus ?? "",
                done: lastReportedDone ?? false,
                spatialPrep: payload
            )
        }

        let updatedShade = severityTrack.update(liveSeverity, at: now)
        let strongRed = activeStrongRedSegments(now: now, shade: updatedShade)
        currentFrame = CameraFrameData(
            id: result.frameIndex, frameIndex: result.frameIndex, rotation: result.rotation, imageWidth: result.imageWidth,
            imageHeight: result.imageHeight, coco17: displayKeypoints(result),
            rawCoco17: result.rawCoco17, handResults: result.handResults, exerciseTitle: exercise.displayName,
            statusText: lastReportedStatus ?? "", rep: lastReportedRep ?? 0, done: lastReportedDone ?? false,
            supportUncertainJoints: result.supportCorridor?.uncertainJoints ?? [],
            shade: updatedShade,
            feet: result.feet, headTop: result.headTop, intrinsics: K, imuGravity: result.imuGravity,
            lockedFloor: floor, prepSnapshot: prep, contextualAR: latestContextualAR, step31Output: latestStep31,
            strongRedSegments: strongRed)
    }

    /// 3D path: frame t with its own 2D and 3D (state never hidden: it goes to the evaluators and to Flutter).
    @MainActor
    private func handleLifted(_ result: CameraProcessingResult, _ frame3D: Lifted3DFrame) {
        guard ingressGeneration.accepts(result.ingress) else {
            terminalCapture.delivered(epoch:result.terminalEpoch,frame:result.frameIndex,failed:true)
            return
        }
        if result.motionObserverEpoch != nil {
            if frame3D.diagnosticFlushed {
                motionObserverLog?.recordSuppressed(.flushTail)
            } else if !motionObserverSession.accepts(result.motionObserverEpoch) {
                motionObserverLog?.recordSuppressed(.stoppedGeneration)
            } else if let observation = frame3D.motionObservation {
                motionObserverLog?.write(observation.dictionary)
            } else {
                motionObserverLog?.recordSuppressed(frame3D.raw == nil ? .noRawModelOutput : .unavailable)
            }
        }
        defer {
            terminalCapture.delivered(epoch: result.terminalEpoch, frame: result.frameIndex)
            finalizeTerminalDrain()
        }
        if let state = motion?.state, state.isAvailable, state.gravity.count == 3 {
            formTracker?.up3D = FormGeometry.cameraUp(gravity: SIMD3(state.gravity[0], state.gravity[1], state.gravity[2]),
                                                      frontCamera: isFrontCamera)
        }
        let t0 = CACurrentMediaTime()
        terminalJudgingEpoch = result.terminalEpoch
        judgingFrame = (result.frameIndex, result.arrivedAt)
        bindNativeFaultSource(result,flush:terminalFlushing || frame3D.diagnosticFlushed)

        // Store latest RAW 3D for dynamic neutral-gated pitch calibration during STEP 01
        if let raw = frame3D.raw, raw.count == 17 {
            latestRaw3DForPitch = raw
        }

        // Run Standalone On-Device Step 3.1 Exercise-Specific Pose Solver when floor is locked!
        var activePose3D = result.supportCorridor?.assessment3D(frame3D.masked3D) ?? frame3D.masked3D
        if let raw = frame3D.raw, raw.count == 17, let floor = latestFloor, floor.isLocked {
            let K = result.intrinsics ?? CalibrationStore.Intrinsics(
                fx: max(result.imageWidth, result.imageHeight) * 0.85,
                fy: max(result.imageWidth, result.imageHeight) * 0.85,
                cx: result.imageWidth * 0.5,
                cy: result.imageHeight * 0.5,
                source: "fallback"
            )
            let smpl = liveSMPLProfile
            switch exercise {
            case .squat:
                // Use dedicated liftFootTracker + SAME-frame 2D standing knee gate (zero 12-frame lag contamination!)
                func knee2DDeg(_ a: PoseKeypoint, _ b: PoseKeypoint, _ c: PoseKeypoint) -> Double? {
                    guard min(a.confidence, b.confidence, c.confidence) >= 0.35 else { return nil }
                    let u = SIMD2<Double>(a.x - b.x, a.y - b.y)
                    let v = SIMD2<Double>(c.x - b.x, c.y - b.y)
                    let den = simd_length(u) * simd_length(v)
                    guard den > 1e-4 else { return nil }
                    return acos(max(-1.0, min(1.0, simd_dot(u, v) / den))) * 180.0 / .pi
                }
                let kL2D = result.rawCoco17.count == 17 ? knee2DDeg(result.rawCoco17[11], result.rawCoco17[13], result.rawCoco17[15]) : nil
                let kR2D = result.rawCoco17.count == 17 ? knee2DDeg(result.rawCoco17[12], result.rawCoco17[14], result.rawCoco17[16]) : nil
                let liftedStanding: Bool = {
                    guard spatialEngine.step == .exercising else { return false }
                    if let l = kL2D, let r = kR2D { return min(l, r) >= 158.0 }
                    if let k = kL2D ?? kR2D { return k >= 158.0 }
                    return false
                }()
                let (lFoot, rFoot) = liftFootTracker.update(
                    coco17: result.rawCoco17, feet: result.feet, K: K, floor: floor, smpl: smpl,
                    canSampleHeelBaseline: liftedStanding
                )
                let s31 = step31Solver.solve(
                    raw3D: raw,
                    coco17: result.rawCoco17,
                    headTop: result.headTop,
                    leftFoot: lFoot,
                    rightFoot: rFoot,
                    K: K,
                    floor: floor,
                    smpl: smpl,
                    timestamp: t0
                )
                latestStep31 = s31
                perfLog?.sample("step31_ik", ms: s31.solveMs)
                activePose3D = s31.h36mAssessment3D
                let arSnap = spatialEngine.updateCoaching(now: t0, pose: s31, floor: floor)
                latestContextualAR = arSnap
                if let diag = arSnap.diagnosticSummary {
                    print("[FormDiag] f=\(result.frameIndex) \(diag)")
                }
                if let liveKey = arSnap.liveFeedbackKey, spatialEngine.step == .exercising {
                    lastSpatialFaultAt = t0
                    markStrongFault(key: liveKey, cue: arSnap.cue, step31: s31, now: t0)
                    bridge?.sendFeedback(FormFeedbackEvent(key: liveKey, n: nil, scope: .rep))
                }
                if result.frameIndex % CameraPreviewOptions.debugLogEveryNFrames == 0 {
                    let pitchDeg = floor.calPitchRad * 180.0 / .pi
                    print(String(format: "Step3.1[squat] frame=%d ik=%.2fms pitch=%.1f°(cal=%@) kneeL=%.1f° kneeR=%.1f° torso=%.1f° valgus=(%.1f,%.1f)cm heelLift=(%.1f,%.1f)cm rep=%.1fpx",
                                 result.frameIndex, s31.solveMs, pitchDeg, floor.pitchCalibrated ? "Y" : "N",
                                 s31.leftKneeAngleDeg, s31.rightKneeAngleDeg, s31.torsoForwardDeg,
                                 s31.leftValgusCm, s31.rightValgusCm,
                                 s31.leftFoot?.heelLiftCm ?? 0, s31.rightFoot?.heelLiftCm ?? 0, s31.reprojMedianPx))
                }

            case .pushUp:
                // Push-up 4-Anchor (Palm-Offset + Forefoot) + Two-Sphere Elbows & Knees + Unconstrained Trunk (§3–§8)
                let p31 = pushUpStep31Solver.solve(
                    raw3D: raw,
                    coco17: result.rawCoco17,
                    feet: result.feet,
                    headTop: result.headTop,
                    K: K,
                    floor: floor,
                    smpl: smpl,
                    timestamp: t0
                )
                latestPushUpStep31 = p31
                perfLog?.sample("step31_ik", ms: p31.solveMs)
                // §19: Only promote to evaluator when contact & reprojection are trustworthy
                if p31.reprojMedianPx < 32.0 && p31.twoSphereFallbacks <= 1 && p31.contactPhase != .uprightCalibration {
                    activePose3D = p31.h36mAssessment3D
                }
                if result.frameIndex % CameraPreviewOptions.debugLogEveryNFrames == 0 {
                    print(String(format: "Step3.1[pushup] frame=%d ik=%.2fms phase=%@ el=(%.1f,%.1f)° flare=(%.1f,%.1f)° hipDev=%+.1fcm body=%.1f° fb=%d rep=%.1fpx",
                                 result.frameIndex, p31.solveMs, p31.contactPhase.rawValue,
                                 p31.leftElbowDeg, p31.rightElbowDeg, p31.leftFlareDeg, p31.rightFlareDeg,
                                 p31.hipDeviationCm, p31.bodyLineAngleDeg, p31.twoSphereFallbacks, p31.reprojMedianPx))
                }

            case .barbellRow:
                // Barbell Row 4-pt Rigid Feet + Soft Huber Grip + Two-Sphere Elbows + Unconstrained Torso (§9–§16)
                let (lFoot, rFoot) = liftFootTracker.update(coco17: result.rawCoco17, feet: result.feet, K: K, floor: floor, smpl: smpl)
                let r31 = barbellRowStep31Solver.solve(
                    raw3D: raw,
                    coco17: result.rawCoco17,
                    headTop: result.headTop,
                    leftFoot: lFoot,
                    rightFoot: rFoot,
                    K: K,
                    floor: floor,
                    smpl: smpl,
                    timestamp: t0
                )
                latestRowStep31 = r31
                perfLog?.sample("step31_ik", ms: r31.solveMs)
                if r31.reprojMedianPx < 32.0 && r31.twoSphereFallbacks <= 1 {
                    activePose3D = r31.h36mAssessment3D
                }
                if result.frameIndex % CameraPreviewOptions.debugLogEveryNFrames == 0 {
                    print(String(format: "Step3.1[row] frame=%d ik=%.2fms grip=%@(%.1f/%.1fcm) torso=%.1f° el=(%.1f,%.1f)° tilt=%+.1f° fb=%d rep=%.1fpx",
                                 result.frameIndex, r31.solveMs, r31.gripState.rawValue,
                                 r31.gripWidthCm, r31.lockedGripWidthCm ?? 0,
                                 r31.torsoForwardDeg, r31.leftElbowDeg, r31.rightElbowDeg,
                                 r31.barTiltDeg, r31.twoSphereFallbacks, r31.reprojMedianPx))
                }

            default:
                break
            }
        }

        // Only evaluate & count workout reps once Spatial Prep is complete (or for non-squat exercises)
        let evalActive = (exercise != .squat) || (spatialEngine.step == .exercising)
        let (statusText, rep, done): (String, Int, Bool)
        if evalActive {
            (statusText, rep, done) = runEvaluator(frameIndex: result.frameIndex, rawCoco17: result.supportCorridor?.assessment2D(result.rawCoco17) ?? result.rawCoco17,
                                                   feet: result.feet, pose3D: activePose3D, pose3DState: result.supportCorridor?.assessmentState(frame3D.state) ?? frame3D.state)
        } else {
            (statusText, rep, done) = ("prep", lastReportedRep ?? 0, false)
        }
        // Compute once under the existing opt-in flag, then reuse for both log paths.
        var experimentalLine: [String: Any]?
        if experimentalCoachingEnabled {
            let sourceIndex = result.sourceIndex
            let sourceKey = "\(VideoCameraOptions.isActive)/\(result.terminalEpoch.map(String.init) ?? "unknown")/\(result.imageWidth)/\(result.imageHeight)/\(result.rotation.rawValue)/\(isFrontCamera)"
            if sourceKey != experimentalSourceKey || sourceIndex.flatMap({ current in experimentalSourceIndex.map { current <= $0 } }) == true {
                experimentalCoaching = ExperimentalCoaching()
            }
            experimentalSourceKey = sourceKey
            experimentalSourceIndex = sourceIndex
            // Device gravity is not synchronized to this delayed source frame.
            let observation = ExperimentalCoaching.Frame(time: result.sourcePTS ?? .nan, exercise: formTracker?.exercise.rawValue ?? exercise.rawValue,
                phase: formTracker?.observationPhase,
                state: (result.supportCorridor?.assessmentState(frame3D.state) ?? frame3D.state).rawValue, raw: frame3D.raw,
                corrected: result.supportCorridor?.assessment3D(frame3D.masked3D) ?? frame3D.masked3D,
                confidence: result.supportCorridor?.assessmentConfidence(frame3D.confidence) ?? frame3D.confidence,
                invalid: frame3D.invalidJoints.union(result.supportCorridor?.invalid3DJoints ?? []), up: nil)
            let output = experimentalCoaching.update(observation)
            if let data = try? JSONEncoder().encode(output),
               var line = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                line["frame"] = result.frameIndex
                line["time_basis"] = "sample_pts"
                line["arrival_host"] = result.arrivedAt
                line["exercise"] = exercise.rawValue
                line["phase"] = formTracker?.observationPhase ?? NSNull()
                line["state"] = observation.state
                line["raw_model_state"] = frame3D.state.rawValue
                experimentalLine = line
            }
        }
        // Explicit experiment only: consume the same raw XS and assessment arrays in memory.
        // A generation captured before lookahead rejects callbacks from a stopped/superseded source.
        var liveCandidate: CoachingCandidateRuntime.Output?
        if coachingCandidateEnabled, coachingCandidateSession.accepts(result.coachingCandidateEpoch) {
            let source: [String: Any] = ["epoch": (result.terminalEpoch ?? result.coachingCandidateEpoch) as Any? ?? NSNull(),
                "frame": result.frameIndex,
                "source_index": result.sourceIndex as Any? ?? NSNull(),
                "source_pts": TerminalEvidence.number(result.sourcePTS),
                "source_time_value": result.sourceTimeValue as Any? ?? NSNull(),
                "source_time_scale": result.sourceTimeScale as Any? ?? NSNull(), "time_basis": "sample_pts_seconds"]
            let context: [String: Any] = ["exercise": formTracker?.exercise.rawValue ?? exercise.rawValue,
                "phase": formTracker?.observationPhase as Any? ?? NSNull(), "side": formTracker?.side?.rawValue as Any? ?? NSNull(),
                "side_view": formTracker?.sideView as Any? ?? NSNull(),
                "source_kind": VideoCameraOptions.isActive ? "video_frame" : "camera_capture_index",
                "flush_tail": terminalFlushing || frame3D.diagnosticFlushed, "rotation": result.rotation.rawValue,
                "size": [result.imageWidth, result.imageHeight], "source_mirrored": VideoCameraOptions.isActive ? VideoCameraOptions.mirror : isFrontCamera]
            let frame = CoachingCandidateEngine.Frame.live(source: source, context: context,
                raw3D: frame3D.raw, assessment3D: result.supportCorridor?.assessment3D(frame3D.masked3D) ?? frame3D.masked3D,
                raw2D: result.terminalDetector2D?.map { SIMD3($0.x, $0.y, $0.confidence) },
                confidence: result.supportCorridor?.assessmentConfidence(frame3D.confidence) ?? frame3D.confidence,
                invalid: frame3D.invalidJoints.union(result.supportCorridor?.invalid3DJoints ?? []),
                state: (result.supportCorridor?.assessmentState(frame3D.state) ?? frame3D.state).rawValue,
                captureID: coachingCandidateCaptureID)
            liveCandidate = coachingCandidateProcessor.process(frame, configuration: coachingCandidateConfiguration)
            if DemoConfig.environment["BPT_COACHING_CANDIDATE_TEST_FIXTURE"] == "1" {
                coachingCandidateProcessedFrames += 1
                if frame.index != nil { coachingCandidateMappedFrames += 1 }
                coachingCandidateLastSource = frame.source
                coachingCandidateKnownDecisions += (liveCandidate?.candidate?["rules"] as? [[String: Any]] ?? []).filter {
                    ["positive_evidence", "negative_evidence"].contains($0["state"] as? String ?? "")
                }.count
            }
            if let clear = liveCandidate?.clear { bridge?.sendCoachingCandidateClear(clear) }
            if let proposal = liveCandidate?.proposal { bridge?.sendCoachingCandidateProposal(proposal) }
        } else if coachingCandidateEnabled, DemoConfig.environment["BPT_COACHING_CANDIDATE_TEST_FIXTURE"] == "1" {
            coachingCandidateStoppedFrames += 1
        }
        if VideoRunLog.terminalEvidence, terminalCapture.accepts(result.terminalEpoch), let epoch = result.terminalEpoch {
            if VideoRunLog.terminalCandidate {
                let snapshot = formTracker?.terminalCandidateSnapshot
                let side = snapshot?.side
                var rawAngles: [String: Double] = [:]
                if let side, let raw = frame3D.raw, raw.count == 17 {
                    let ids = FormGeometry.h36mSide(side == "left" ? .left : .right)
                    for (name, points) in [("elbow", (ids.shoulder, ids.elbow, ids.wrist)), ("knee", (ids.hip, ids.knee, ids.ankle)), ("hip", (ids.shoulder, ids.hip, ids.knee))] {
                        if let value = FormGeometry.angle3D(raw[points.0], raw[points.1], raw[points.2]), value.isFinite { rawAngles[name] = value }
                    }
                }
                let input = TerminalObservationCandidate.Frame(epoch: epoch, frame: result.frameIndex,
                    sourceIndex: result.sourceIndex,
                    sourceTime: result.sourcePTS, hostTime: CACurrentMediaTime(), activeRepStart: formTracker?.diagnosticActiveRepStart,
                    side: side, phase: snapshot?.phase, required2D: snapshot?.required2D ?? false, sideView: snapshot?.sideView,
                    state: (result.supportCorridor?.assessmentState(frame3D.state) ?? frame3D.state).rawValue,
                    flushed: terminalFlushing || frame3D.diagnosticFlushed,
                    coordinateKey: "\(result.imageWidth)/\(result.imageHeight)/\(result.rotation.rawValue)/\(isFrontCamera)",
                    assessmentAngles: snapshot?.angles ?? [:], rawAngles: rawAngles)
                var capturedInput = input
                capturedInput.setEndFlushTail = terminalFlushing
                candidateLog("terminal_candidate_frame", capturedInput)
                terminalCandidate.observe(capturedInput)
                candidateReports()
            }
            func flat(_ p: [SIMD3<Double>]?) -> Any {
                TerminalEvidence.vector(p?.flatMap { [$0.x, $0.y, $0.z] })
            }
            func kp(_ p: [PoseKeypoint]) -> Any {
                TerminalEvidence.vector(p.flatMap { [$0.x, $0.y, $0.confidence] })
            }
            let assessment = result.supportCorridor?.assessment3D(frame3D.masked3D) ?? frame3D.masked3D
            let confidence = result.supportCorridor?.assessmentConfidence(frame3D.confidence) ?? frame3D.confidence
            let up = formTracker?.up3D
            var terminalLine: [String: Any] = ["epoch": epoch, "frame": result.frameIndex,
                "source_index": result.sourceIndex as Any? ?? NSNull(),
                "source_kind": VideoCameraOptions.isActive ? "video_frame" : "camera_capture_index",
                "source_pts": TerminalEvidence.number(result.sourcePTS),
                "source_time_value": result.sourceTimeValue as Any? ?? NSNull(),
                "source_time_scale": result.sourceTimeScale as Any? ?? NSNull(), "time_basis": "sample_pts_seconds",
                "size": [result.imageWidth, result.imageHeight], "rotation": result.rotation.rawValue,
                "front_camera": isFrontCamera, "source_mirrored": VideoCameraOptions.isActive ? VideoCameraOptions.mirror : isFrontCamera,
                "raw_2d": result.terminalDetector2D.map(kp) ?? NSNull(), "input_2d": kp(result.visualCoco17),
                "assessment_2d": kp(result.supportCorridor?.assessment2D(result.rawCoco17) ?? result.rawCoco17),
                "raw_3d": flat(frame3D.raw), "constrained_3d": flat(frame3D.pose3D), "adapted_3d": flat(frame3D.adapted),
                "assessment_3d": flat(assessment), "confidence_h36m": TerminalEvidence.vector(confidence),
                "invalid": frame3D.invalidJoints.union(result.supportCorridor?.invalid3DJoints ?? []).sorted(),
                "raw_state": frame3D.state.rawValue,
                "assessment_state": (result.supportCorridor?.assessmentState(frame3D.state) ?? frame3D.state).rawValue,
                "phase": formTracker?.observationPhase as Any? ?? NSNull(),
                "active_rep_start": formTracker?.diagnosticActiveRepStart as Any? ?? NSNull(), "side": formTracker?.side?.rawValue as Any? ?? NSNull(),
                "side_view": formTracker?.sideView as Any? ?? NSNull(), "status": statusText, "rep": rep,
                "filled": frame3D.filled, "row": frame3D.row as Any? ?? NSNull(), "flush_tail": terminalFlushing || frame3D.diagnosticFlushed,
                "unit_px": TerminalEvidence.number(frame3D.unit),
                "judgement_up": TerminalEvidence.vector(up.map { [$0.x, $0.y, $0.z] }),
                "up_time_basis": "judgement_time_not_source_sensor", "source_gravity_available": false]
            if experimentalCoachingEnabled {
                let source: [String: Any] = ["frame": result.frameIndex, "source_index": terminalLine["source_index"]!,
                    "source_pts": TerminalEvidence.number(result.sourcePTS), "source_time_value": result.sourceTimeValue as Any? ?? NSNull(),
                    "source_time_scale": result.sourceTimeScale as Any? ?? NSNull(), "time_basis": "sample_pts_seconds", "epoch": epoch]
                let context: [String: Any] = ["exercise": formTracker?.exercise.rawValue ?? exercise.rawValue,
                    "phase": formTracker?.observationPhase as Any? ?? NSNull(), "side": formTracker?.side?.rawValue as Any? ?? NSNull(),
                    "side_view": formTracker?.sideView as Any? ?? NSNull(), "source_kind": terminalLine["source_kind"]!,
                    "flush_tail": terminalFlushing || frame3D.diagnosticFlushed, "gravitySynchronized": false]
                // No profiles or targets are loaded. Observations cannot deliver posture feedback.
                if let metrics = experimentalLine?["metrics"] as? [String: Any] {
                    do { terminalLine["coaching_criteria"] = try CoachingCriteriaBridge.summary(metrics: metrics, source: source, context: context) }
                    catch { terminalLine["coaching_criteria"] = CoachingCriteriaBridge.failure(source: source, context: context, reason: "criteria_evaluation_failed") }
                } else {
                    terminalLine["coaching_criteria"] = CoachingCriteriaBridge.failure(source: source, context: context, reason: "observation_encoding_failed")
                }
            }
            // Test-only explanation for queued frames rejected by an ended source generation.
            if coachingCandidateEnabled, liveCandidate == nil, DemoConfig.environment["BPT_COACHING_CANDIDATE_TEST_FIXTURE"] == "1" {
                terminalLine["coaching_candidate_status"] = "stopped_generation"
            }
            // Reuse the one in-memory evaluation; logging never advances candidate windows.
            if let candidate = liveCandidate?.terminal {
                terminalLine["coaching_candidate"] = candidate
            }
            if let proposal = liveCandidate?.proposal { terminalLine["coaching_candidate_proposal"] = proposal }
            if let error = liveCandidate?.error { terminalLine["coaching_candidate_error"] = error }
            VideoRunLog.shared?.write("terminal_frame", terminalLine)
        }
        let now = CACurrentMediaTime()
        if let line = experimentalLine {
            DemoPoseLog.shared?.write("experimental_coaching", line)
            VideoRunLog.shared?.write("experimental_coaching", line)
        }
        if let demo = DemoPoseLog.shared {
            let round = { (v: Double, k: Double) -> Double in (v * k).rounded() / k }
            var kp2d: [Double] = []
            for p in result.rawCoco17 { kp2d += [round(p.x, 10), round(p.y, 10), round(p.confidence, 1000)] }
            var line: [String: Any] = ["frame": result.frameIndex, "arrival_host": result.arrivedAt,
                                       "state": frame3D.state.rawValue, "rep": rep, "exercise": exercise.rawValue]
            line["size"] = [result.imageWidth, result.imageHeight]
            line["rotation"] = result.rotation.rawValue
            line["kp2d"] = kp2d
            if let joints = frame3D.pose3D {
                var flat: [Double] = []
                for j in joints { flat += [round(j.x, 1e4), round(j.y, 1e4), round(j.z, 1e4)] }
                line["pose3d"] = flat
            }
            if let unit = frame3D.unit { line["unit_px"] = unit }
            demo.write("frame", line)
        }
        perfLog?.sample("evaluate", ms: (now - t0) * 1000)
        perfLog?.sample("latency_input_to_judgement", ms: (now - result.arrivedAt) * 1000)
        perfLog?.judged()
        var pose3D = Pose3DBridge.payload(frame3D)
        var pose3DKey = Pose3DBridge.key(frame3D)
        if let support = result.supportCorridor {
            // Preserve the raw model state; the independent assessment veto has explicit provenance.
            pose3D["assessment_state"] = (support.assessmentState(frame3D.state) ?? frame3D.state).rawValue
            pose3D["support_invalid"] = support.invalid3DJoints.sorted()
            pose3DKey += "/support:" + support.invalid3DJoints.sorted().map(String.init).joined(separator: ",")
        }
        // the setup panel lives before the first rep; foot items only when the active 2D model gives Halpe26 feet
        let setup = rep == 0 ? updateSetup(frame3D, feet: result.feet, coco17: result.rawCoco17, now: now) : nil
        if rep >= 1 || setupSeeded { wristAnchorActive = true; supportControl.markReady() }
        if rep != lastReportedRep || statusText != lastReportedStatus || done != lastReportedDone || pose3DKey != lastReportedPose3D
            || setup != nil {
            lastReportedRep = rep
            lastReportedStatus = statusText
            lastReportedDone = done
            lastReportedPose3D = pose3DKey
            if let log = VideoRunLog.shared {
                let arrival = result.arrivedAt, frame = result.frameIndex
                bridge?.sendUpdate(rep: rep, status: statusText, done: done, pose3d: pose3D, setup: setup) { _ in
                    log.write("update_reply", ["frame": frame, "rep": rep, "status": statusText,
                                               "state3d": frame3D.state.rawValue,
                                               "e2e_ms": (CACurrentMediaTime() - arrival) * 1000])
                }
            } else {
                bridge?.sendUpdate(rep: rep, status: statusText, done: done, pose3d: pose3D, setup: setup)
            }
        }
        if let log = VideoRunLog.shared {
            log.count("judged")
            var line: [String: Any] = [
                "frame": result.frameIndex, "arrival": log.rel(result.arrivedAt), "state": frame3D.state.rawValue,
                "capture_rotation": result.rotation.rawValue,
                "status": statusText, "rep": rep, "judge_ms": (now - result.arrivedAt) * 1000,
                "eval_ms": (now - t0) * 1000, "wrists": [result.wristsReplaced.left, result.wristsReplaced.right],
            ]
            if result.sameHandDropped { line["same_hand"] = true }
            if let row = frame3D.row { line["row"] = row }
            if rep == 0, let s = setupLog { line["setup"] = s }
            if let support = result.supportCorridor {
                var diagnostic = support.diagnostics
                diagnostic["assessment_state"] = (support.assessmentState(frame3D.state) ?? frame3D.state).rawValue
                diagnostic["assessment_invalid"] = support.invalid3DJoints.sorted()
                diagnostic["camera_evidence"] = VideoCameraOptions.isActive && CameraPreviewOptions.fixedSupportReplay
                    ? "controlled_replay_assertion" : "unknown"
                diagnostic["contact_source"] = "explicit_controlled_replay_interval_and_readiness_eligibility"
                line["support_corridor"] = diagnostic
            }
            if let a = result.wristAnchor { line["wrist_anchor"] = a }
            if let src = result.sourceIndex { line["src"] = src }
            // RTMPose keypoints the evaluators used (frame px, 1 decimal) and the raw MediaPipe wrist per crop side, for
            // the left/right analysis against the Exercise3D labels (scripts/ex3d_lr_swap_device.py).
            line["kp"] = result.rawCoco17.flatMap { [($0.x * 10).rounded() / 10, ($0.y * 10).rounded() / 10,
                                                     ($0.confidence * 1000).rounded() / 1000] }
            var hands: [String: [Double]] = [:]
            for hand in result.handResults {
                if let w = hand.wristFramePoint { hands[hand.side.rawValue] = [(w.x * 10).rounded() / 10, (w.y * 10).rounded() / 10] }
            }
            if !hands.isEmpty { line["hands"] = hands }
            line["size"] = [Int(result.imageWidth), Int(result.imageHeight)]
            if frame3D.state == .warmingUp { line["filled"] = frame3D.filled }
            if let a = frame3D.adaptive {
                if !a.filled.isEmpty { line["adaptive_filled"] = a.filled.keys.sorted() }
                if !a.invalid.isEmpty { line["adaptive_invalid"] = a.invalid }
                let events = a.relations.compactMapValues(\.event)
                if !events.isEmpty { line["adaptive_events"] = events }
            }
            if let c = frame3D.constraints {
                line["invalid"] = Array(c.invalidJoints).sorted()
                if c.kneesReflected > 0 { line["knees_reflected"] = c.kneesReflected }
                if c.kneeHyperextended { line["knee_flip"] = true }
                if !c.angleCorrections.isEmpty { line["angle_corr"] = c.angleCorrections }
                line["bone_corr"] = (c.boneMaxCorrection * 1000).rounded() / 1000
            }
            log.write("judged", line)
        }
        if result.frameIndex % CameraPreviewOptions.debugLogEveryNFrames == 0 {
            print("CameraPosePreview frame=\(result.frameIndex) status=\(statusText) rep=\(rep) 3d=\(frame3D.state.rawValue) row=\(frame3D.row.map(String.init) ?? "-") wrists=\(result.wristsReplaced)")
        }
    }

    /// Experimental exercise setup for this judged frame; the payload when it changed meaningfully (≤ 5 Hz), else nil.
    /// On the first ready it seeds the adaptive relations (only when that constraint is on).
    @MainActor
    private func updateSetup(_ frame3D: Lifted3DFrame, feet: FootKeypoints?, coco17: [PoseKeypoint], now: CFTimeInterval) -> [String: Any]? {
        guard exerciseSetup != nil else { return nil }
        let up = formTracker?.up3D ?? FormGeometry.up3D
        guard let state = exerciseSetup?.update(frame3D.usable3D, confidence: frame3D.confidence ?? [],
                                                usable: frame3D.usable3D != nil, up: up, unit: frame3D.unit ?? 1,
                                                feet: feet, coco17: coco17),
              let setup = exerciseSetup else { return nil }
        setupLog = ["phase": state.phase.rawValue, "progress": state.progress, "moving": state.moving,
                    "motion_2d": state.motion2D.map { ($0 * 1000).rounded() / 1000 } ?? NSNull()]
        if state.phase == .ready && !setupSeeded {
            setupSeeded = true
            let seeds = setup.seeds(AdaptiveRelationConstraint.relations(for: setup.exercise))
            let generation = ingressGeneration.snapshot()
            liftQueue.async { [weak self] in
                guard let self, let generation, self.ingressGeneration.accepts(generation) else { return }
                for (name, seed) in seeds { self.lifter?.adaptive?.seedReference(name: name, refPx: seed.ref, spreadPx: seed.spread) }
            }
            VideoRunLog.shared?.write("setup_ready", ["snapshot": setup.ready ?? [:], "seeds": Array(seeds.keys).sorted()])
        }
        let signature = ExerciseSetupBridge.signature(state)
        guard signature != lastSetupSignature, now - lastSetupSent >= 0.2 else { return nil }
        lastSetupSignature = signature
        lastSetupSent = now
        return ExerciseSetupBridge.payload(state, exercise: setup.exercise, variant: setupVariant, snapshot: setup.ready)
    }

    /// Flutter "다시 설정": measure the setup again and drop the relations it seeded.
    private func resetSetup() {
        floorCalibrator.reset()
        prepFootTracker.reset()
        liftFootTracker.reset()
        lastSpatialFaultAt = 0
        step31Solver.reset()
        pushUpStep31Solver.reset()
        barbellRowStep31Solver.reset()
        spatialEngine.resetPrep()
        latestFloor = nil
        latestPrep = nil
        latestContextualAR = nil
        latestStep31 = nil
        latestPushUpStep31 = nil
        latestRowStep31 = nil
        strongRedUntil.removeAll()
        lastSpatialPrepSentKey = ""
        captureManager.recordingArmed = (exercise != .squat)
        if CameraPreviewOptions.motionObserverEnabled { motionProfileGate.clear(); _ = motionObserverSession.rotateIfCurrent(motionObserverSession.snapshot()) }
        supportControl.reset()
        wristAnchorResetPending = true
        wristAnchorActive = false
        exerciseSetup?.reset()
        setupSeeded = false
        lastSetupSignature = nil
        let generation = ingressGeneration.snapshot()
        liftQueue.async { [weak self] in
            guard let self, let generation, self.ingressGeneration.accepts(generation) else { return }
            self.lifter?.adaptive?.reset()
        }
    }

    @MainActor
    private func handleProcessingResult(_ result: CameraProcessingResult) {
        guard ingressGeneration.accepts(result.ingress) else {
            terminalCapture.delivered(epoch:result.terminalEpoch,frame:result.frameIndex,failed:true)
            return
        }
        bindNativeFaultSource(result,flush:false)
        if currentFrame?.rotation != result.rotation { overlaySmoother = OverlaySmoother() }
        let (statusText, rep, done) = self.runEvaluator(frameIndex: result.frameIndex, rawCoco17: result.supportCorridor?.assessment2D(result.rawCoco17) ?? result.rawCoco17,
                                                        feet: result.feet, pose3D: nil, pose3DState: nil)
        if rep >= 1 { wristAnchorActive = true; supportControl.markReady() }

        let now2D = CACurrentMediaTime()
        let updatedShade2D = severityTrack.update(liveSeverity, at: now2D)
        let strongRed2D = activeStrongRedSegments(now: now2D, shade: updatedShade2D)
        let frameData = CameraFrameData(
            id: result.frameIndex,
            frameIndex: result.frameIndex,
            rotation: result.rotation,
            imageWidth: result.imageWidth,
            imageHeight: result.imageHeight,
            coco17: displayKeypoints(result),
            rawCoco17: result.rawCoco17,
            handResults: result.handResults,
            exerciseTitle: self.exercise.displayName,
            statusText: statusText,
            rep: rep,
            done: done,
            supportUncertainJoints: result.supportCorridor?.uncertainJoints ?? [],
            shade: updatedShade2D,
            feet: result.feet,
            headTop: result.headTop,
            intrinsics: result.intrinsics,
            imuGravity: result.imuGravity,
            strongRedSegments: strongRed2D
        )

        self.currentFrame = frameData

        // Only notify Flutter when the meaningful state actually changes.
        if rep != lastReportedRep || statusText != lastReportedStatus || done != lastReportedDone {
            lastReportedRep = rep
            lastReportedStatus = statusText
            lastReportedDone = done
            bridge?.sendUpdate(rep: rep, status: statusText, done: done)
        }

        if result.frameIndex % CameraPreviewOptions.debugLogEveryNFrames == 0 {
            print("CameraPosePreview frame=\(result.frameIndex) exercise=\(self.exercise.rawValue) status=\(statusText) rep=\(rep) done=\(done) hands=\(result.handResults.count)")
        }
    }

    private func runEvaluator(frameIndex: Int, rawCoco17: [PoseKeypoint], feet: FootKeypoints?,
                              pose3D: [SIMD3<Double>]?, pose3DState: Pose3DState?) -> (status: String, rep: Int, done: Bool) {
        switch exercise {
        case .deadlift:
            if let eval = deadliftEvaluator {
                let r = eval.evaluate(frameIndex: frameIndex, coco17: rawCoco17, pose3D: pose3D, pose3DState: pose3DState)
                reportForm()
                return (r.status.rawValue, r.rep, r.done)
            }
        case .benchPress:
            if let eval = benchPressEvaluator {
                let r = eval.evaluate(frameIndex: frameIndex, coco17: rawCoco17, pose3D: pose3D, pose3DState: pose3DState)
                reportForm()
                return (r.status.rawValue, r.rep, r.done)
            }
        case .squat:
            if let eval = squatEvaluator {
                let r = eval.evaluate(frameIndex: frameIndex, coco17: rawCoco17, pose3D: pose3D, pose3DState: pose3DState, feet: feet)
                reportForm()
                return (r.status.rawValue, r.rep, r.done)
            }
        case .barbellRow:
            if let eval = barbellRowEvaluator {
                let r = eval.evaluate(frameIndex: frameIndex, coco17: rawCoco17, pose3D: pose3D, pose3DState: pose3DState)
                reportForm()
                return (r.status.rawValue, r.rep, r.done)
            }
        case .pushUp:
            if let eval = pushUpEvaluator {
                let r = eval.evaluate(frameIndex: frameIndex, coco17: rawCoco17, pose3D: pose3D, pose3DState: pose3DState)
                reportForm()
                return (r.status.rawValue, r.rep, r.done)
            }
        }
        return ("inactive", 0, false)
    }

    /// Video-as-camera: the clip list ended. Like the real app with main's workout screen, no endSet arrives, so the
    /// frames still in the 3D window are not flushed and no set-scope keys / onSetEnd are produced.
    private func videoFinished() {
        guard let generation = ingressGeneration.snapshot() else { return }
        if CameraPreviewOptions.motionObserverEnabled { motionObserverSession.end(); motionProfileGate.clear() }
        // Explicit capture-harness hook only: close through the real production flush lifecycle.
        if VideoRunLog.terminalEvidence, DemoConfig.environment["BPT_TERMINAL_EOF_FLUSH"] == "1", !betweenSets,
           let index = terminalSetIndex, let epoch = terminalCapture.snapshot() {
            captureManager.afterPendingExternalFrames { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.ingressGeneration.accepts(generation),
                          !self.betweenSets, self.terminalCapture.snapshot() == epoch else { return }
                    VideoRunLog.shared?.write("terminal_eof_flush", ["epoch": epoch, "set": index,
                        "trigger": "video_eof_test_hook", "processing_queue_drained": true])
                    self.motionObserverFinishAtSetEnd = true
                    self.endSet(index)
                }
            }
            return
        }
        finishMotionObserverAfterDrain()
        if coachingCandidateEnabled { resetCoachingCandidate(end: true) }
        if VideoRunLog.terminalEvidence, let epoch = terminalCapture.beginFlush() {
            candidateEnd(epoch: epoch, reason: "video_end_without_set_flush")
            VideoRunLog.shared?.write("terminal_end", ["epoch": epoch, "reason": "video_end_without_set_flush", "flush_complete": false, "incomplete": true])
            terminalCapture.finish(epoch)
        }
        guard let log = VideoRunLog.shared else { return }
        let tracker = formTracker
        log.write("session_end", [
            "reps": tracker?.reports.count ?? 0,
            "frames_3d": tracker?.sessionFrames3D ?? 0,
            "bad_3d_frames": tracker?.sessionBad3DFrames ?? 0,
            "warning_rep_counts": tracker?.warningRepCounts ?? [:],
            "set_warning_rep_counts": tracker?.setWarningRepCounts ?? [:],
            "last_rep": lastReportedRep ?? 0,
            "last_status": lastReportedStatus ?? "",
            "end_set_received": betweenSets,
        ])
    }

    private func loadModel(named name: String) throws -> MLModel {
        let config = MLModelConfiguration()
        config.computeUnits = .all
        guard let url = Bundle.main.url(forResource: name, withExtension: "mlmodelc")
            ?? Bundle.main.url(forResource: name, withExtension: "mlpackage") else {
            throw NSError(domain: "CameraPosePreview", code: 1, userInfo: [NSLocalizedDescriptionKey: "Missing model: \(name)"])
        }
        return try MLModel(contentsOf: url, configuration: config)
    }

    /// The frame in the analysis frame: the turn rides on the render this needs anyway (no extra pass).
    private nonisolated static func cgImageFromSampleBuffer(
        _ sampleBuffer: CMSampleBuffer,
        ciContext: CIContext,
        rotation: CaptureRotation
    ) throws -> CGImage {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            throw NSError(domain: "CameraPosePreview", code: 2, userInfo: [NSLocalizedDescriptionKey: "Missing pixel buffer"])
        }
        let ciImage = rotation.analysisImage(CIImage(cvPixelBuffer: pixelBuffer))
        guard let cgImage = ciContext.createCGImage(ciImage, from: ciImage.extent) else {
            throw NSError(domain: "CameraPosePreview", code: 3, userInfo: [NSLocalizedDescriptionKey: "CGImage creation failed"])
        }
        return cgImage
    }

    /// Processing queue: this frame's rotation (the launch override, else the latest gravity sample). A new rotation
    /// drops the person crop, which is in the old frame's pixels; the next frame searches the whole frame again.
    private nonisolated func updateCaptureRotation() -> CaptureRotation {
        let before = rotationTracker.rotation
        guard let state = rotationMotion?.state, state.isAvailable else { return before }
        let rotation = rotationTracker.update(gravityX: state.gravity[0], gravityY: state.gravity[1])
        if rotation != before {
            cropTracker.reset()
            print("CameraPosePreview capture rotation \(before.rawValue) -> \(rotation.rawValue)")
        }
        return rotation
    }

    private nonisolated static func timestampMs(_ sampleBuffer: CMSampleBuffer, fallback: Int) -> Int {
        let timestamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let seconds = CMTimeGetSeconds(timestamp)
        if seconds.isFinite && seconds >= 0.0 {
            return Int((seconds * 1000.0).rounded())
        }
        return fallback * 33
    }

    private nonisolated static func extractIntrinsics(
        from sampleBuffer: CMSampleBuffer,
        width: Double,
        height: Double,
        fovDeg: Double
    ) -> CalibrationStore.Intrinsics {
        if let attachment = CMGetAttachment(sampleBuffer,
                                            key: kCMSampleBufferAttachmentKey_CameraIntrinsicMatrix,
                                            attachmentModeOut: nil) as? Data,
           attachment.count >= MemoryLayout<matrix_float3x3>.size {
            let matrix: matrix_float3x3 = attachment.withUnsafeBytes { $0.load(as: matrix_float3x3.self) }
            let fx = Double(matrix.columns.0.x), fy = Double(matrix.columns.1.y)
            let cx = Double(matrix.columns.2.x), cy = Double(matrix.columns.2.y)
            let looksRotated = abs(2 * cx - width) > 0.25 * width || abs(2 * cy - height) > 0.25 * height
            if looksRotated {
                return CalibrationStore.Intrinsics(fx: fy, fy: fx, cx: width / 2, cy: height / 2,
                                                   source: "attachment_rotated")
            }
            return CalibrationStore.Intrinsics(fx: fx, fy: fy, cx: cx, cy: cy, source: "attachment")
        }
        let fov = (fovDeg.isFinite && fovDeg > 10) ? fovDeg : 68.0
        let focal = (max(width, height) / 2) / tan(fov * .pi / 180 / 2)
        return CalibrationStore.Intrinsics(fx: focal, fy: focal, cx: width / 2, cy: height / 2,
                                           source: "fov_estimate")
    }
}

// MARK: - SwiftUI View

struct CameraPosePreview: View {
    let exercise: NativePoseExercise
    @StateObject private var model: CameraPoseViewModel

    init(exercise: NativePoseExercise, bridge: WorkoutChannel? = nil, setupOptions: ExerciseSetup.Options? = nil,
         strictness: FormStrictness = .standard) {
        self.exercise = exercise
        _model = StateObject(wrappedValue: CameraPoseViewModel(exercise: exercise, bridge: bridge, setupOptions: setupOptions,
                                                               strictness: strictness))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if model.cameraPermissionDenied {
                VStack(spacing: 12) {
                    Image(systemName: "camera.fill")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("Camera Access Required")
                        .font(.title3.bold())
                    Text("Enable camera access in Settings to use live pose analysis.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                }
            } else {
                CameraLiveView(
                    exercise: exercise,
                    session: model.captureSession,
                    videoLayer: model.videoDisplayLayer,
                    isMirrored: model.isFrontCamera,
                    frame: model.currentFrame,
                    statusText: model.statusText,
                    debugCaption: model.debugCaption,
                    calibratedHeightCm: model.calibratedHeightCm,
                    bodyProfile: model.calibratedBodyProfile,
                    macStreamer: model.macStreamer
                )
            }
        }
        .ignoresSafeArea()
        .navigationTitle(exercise.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            model.requestCameraAndStart()
        }
        .onDisappear {
            model.stopCamera()
        }
    }
}

// MARK: - Live camera preview with overlays

private struct CameraLiveView: View {
    let exercise: NativePoseExercise
    let session: AVCaptureSession
    /// Video-as-camera preview (test-only); nil = the camera preview.
    let videoLayer: AVSampleBufferDisplayLayer?
    let isMirrored: Bool
    let frame: CameraFrameData?
    let statusText: String
    /// Test mode only (video mode): the last rep's judgement.
    let debugCaption: String?
    let calibratedHeightCm: Double
    let bodyProfile: [String: Double]
    @ObservedObject var macStreamer: MacSensorStreamer

    // Developer Debug Overlay (OFF by default for clean production BPT UX; enable via BPT_DEBUG_OVERLAY=1)
    private let debugOverlayEnabled = ProcessInfo.processInfo.environment["BPT_DEBUG_OVERLAY"] == "1"
    @State private var showFloorCalib = false
    @State private var floorHudExpanded = false
    @State private var hCamCm: Double = 95.0
    @State private var shoeCm: Double = 0.0
    @State private var gridYawDeg: Double = 0.0
    @State private var invertRoll = false
    @StateObject private var recorder = FloorCalibRecorder()

    var body: some View {
        let liveEval: FloorCalibEvaluation? = {
            guard debugOverlayEnabled, showFloorCalib, let frame else { return nil }
            return FloorCalibMath.evaluate(
                frame: frame,
                heightCm: calibratedHeightCm,
                bodyProfile: bodyProfile,
                hCamCm: hCamCm,
                shoeCm: shoeCm,
                gridYawDeg: gridYawDeg,
                invertRoll: invertRoll
            )
        }()

        GeometryReader { proxy in
            ZStack(alignment: .topLeading) {
                Group {
                    if let videoLayer {
                        VideoPreviewLayerView(layer: videoLayer)
                    } else {
                        CameraPreviewLayerView(session: session, isMirrored: isMirrored)
                    }
                }
                    .frame(width: proxy.size.width, height: proxy.size.height)

                // Subtle Focus Transition during foot alignment (Spec §10.2: no zoom, light upper dimming only)
                if let prep = frame?.prepSnapshot,
                   (prep.step == .heelAlignment || prep.step == .toeDirectionAlignment) {
                    LinearGradient(
                        colors: [Color.black.opacity(0.22), Color.black.opacity(0.08), Color.clear],
                        startPoint: .top,
                        endPoint: UnitPoint(x: 0.5, y: 0.62)
                    )
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }

                if let frame {
                    Canvas { context, size in
                        let upright = previewShowsAnalysisFrame(size)
                        let shown = upright ? (width: frame.imageWidth, height: frame.imageHeight)
                            : frame.rotation.bufferSize(width: frame.imageWidth, height: frame.imageHeight)
                        let rect = aspectFillRect(imageWidth: shown.width, imageHeight: shown.height, in: size)
                        let K = frame.intrinsics ?? CalibrationStore.Intrinsics(
                            fx: max(frame.imageWidth, frame.imageHeight) * 0.85,
                            fy: max(frame.imageWidth, frame.imageHeight) * 0.85,
                            cx: frame.imageWidth * 0.5,
                            cy: frame.imageHeight * 0.5,
                            source: "fallback"
                        )
                        let project3D: (SIMD3<Double>) -> CGPoint? = { p3 in
                            guard p3.z > 0.15 else { return nil }
                            let u = K.cx + K.fx * (p3.x / p3.z)
                            let v = K.cy + K.fy * (p3.y / p3.z)
                            guard u.isFinite, v.isFinite, abs(u) < frame.imageWidth * 4, abs(v) < frame.imageHeight * 4 else { return nil }
                            return viewPoint(PoseKeypoint(x: u, y: v, confidence: 1), frame: frame, rect: rect, upright: upright)
                        }

                        // 1. Minimal Spatial Prep AR (STEP 01..04) OR Active Workout Neon Body Overlay + Strong-Fault Red Highlight
                        let isPrepping = (exercise == .squat) && ((frame.prepSnapshot?.step ?? .spaceCalibration) != .exercising)
                        if isPrepping {
                            if let floor = frame.lockedFloor, let prep = frame.prepSnapshot {
                                SpatialCoachingRenderer.drawPrep(
                                    prep: prep, floor: floor, context: &context, size: size, project: project3D
                                )
                            }
                        } else {
                            drawNeonWorkoutOverlay(frame: frame, context: &context, size: size)
                            if let floor = frame.lockedFloor, let ar = frame.contextualAR, ar.alpha > 0.01 {
                                SpatialCoachingRenderer.drawContextualCoaching(
                                    ar: ar, floor: floor, context: &context, project: project3D
                                )
                            }
                        }

                        // 2. Developer Debug Mode ONLY (never shown in normal user view!)
                        if debugOverlayEnabled {
                            if showFloorCalib, let eval = liveEval {
                                drawFloorCalib(eval: eval, frame: frame, context: &context, size: size)
                            }
                        }
                    }
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .allowsHitTesting(false)

                    // Large Half-Screen Top-Down Foot Alignment Guide during STEP 02-04
                    if let prep = frame.prepSnapshot,
                       (prep.step == .heelAlignment || prep.step == .toeDirectionAlignment || prep.step == .readyComplete),
                       prep.fadeOutAlpha > 0.01 {
                        VStack {
                            Spacer(minLength: 108)
                            TopDownFootMinimapView(prep: prep, containerSize: proxy.size)
                                .transition(.opacity.combined(with: .scale(scale: 0.96)))
                            Spacer(minLength: 170)
                        }
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .allowsHitTesting(false)
                        .animation(.easeOut(duration: 0.22), value: prep.step)
                    }
                } else {
                    VStack(spacing: 12) {
                        ProgressView()
                            .tint(BPTARPalette.lime)
                        Text(statusText)
                            .font(.callout)
                            .foregroundStyle(.white.opacity(0.72))
                    }
                    .frame(width: proxy.size.width, height: proxy.size.height)
                }

                // Developer-only Floor/Mac HUD (completely hidden in normal user view)
                if debugOverlayEnabled {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Button {
                            showFloorCalib.toggle()
                        } label: {
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(showFloorCalib ? Color.cyan : Color.gray)
                                    .frame(width: 7, height: 7)
                                Text(showFloorCalib ? "바닥 격자 ON" : "바닥 격자 OFF")
                                    .font(.system(size: 11, weight: .bold))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.black.opacity(0.72), in: Capsule())
                            .overlay(Capsule().stroke(showFloorCalib ? Color.cyan.opacity(0.7) : Color.white.opacity(0.2), lineWidth: 1))
                        }

                        if showFloorCalib {
                            Button {
                                floorHudExpanded.toggle()
                            } label: {
                                Text(floorHudExpanded ? "접기 ▲" : "패널 ▼")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.9))
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 6)
                                    .background(Color.black.opacity(0.68), in: Capsule())
                            }
                        }

                        Button {
                            macStreamer.toggleEnabled()
                        } label: {
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(macStreamer.isEnabled ? (macStreamer.isConnected ? Color.green : Color.orange) : Color.gray)
                                    .frame(width: 7, height: 7)
                                Text(macStreamer.statusLabel)
                                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .background(Color.black.opacity(0.72), in: Capsule())
                            .overlay(Capsule().stroke(macStreamer.isConnected ? Color.green.opacity(0.7) : Color.white.opacity(0.2), lineWidth: 1))
                        }
                    }

                    if showFloorCalib && floorHudExpanded {
                        FloorCalibHUDCard(
                            eval: liveEval,
                            calibratedHeightCm: calibratedHeightCm,
                            hasSmplProfile: bodyProfile["heightCm"] != nil,
                            shinCm: bodyProfile["shinCm"],
                            hCamCm: $hCamCm,
                            shoeCm: $shoeCm,
                            gridYawDeg: $gridYawDeg,
                            invertRoll: $invertRoll,
                            recorder: recorder
                        )
                    }
                }
                .padding(.top, 114)
                .padding(.leading, 12)
                }

                // HUD (rep/status) is rendered by Flutter at the bottom of the screen — no native HUD. Test mode only
                // (video mode): the last rep's judgement, small, under the status bar.
                if let debugCaption {
                    Text(debugCaption)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.white)
                        .padding(6)
                        .background(Color.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                        .padding(.top, 54)
                        .padding(.leading, 8)
                }
            }
            .background(Color.black)
            .clipped()
            .onChange(of: frame?.frameIndex) { _ in
                if let eval = liveEval, recorder.isRecording {
                    recorder.ingest(eval)
                }
            }
        }
    }

    /// The camera preview follows the interface orientation (CameraPreviewUIView), so in a landscape UI (push-up, #67) it
    /// shows the scene upright, like the analysis frame. The video-as-camera layer always shows the buffer.
    private func previewShowsAnalysisFrame(_ size: CGSize) -> Bool {
        videoLayer == nil && size.width > size.height
    }

    /// Draws 3D IMU+K floor checkerboard, H_user height pole, and Halpe-26 foot keypoints vs SMPL y=0 sole markers.
    private func drawFloorCalib(eval: FloorCalibEvaluation, frame: CameraFrameData, context: inout GraphicsContext, size: CGSize) {
        let upright = previewShowsAnalysisFrame(size)
        let shown = upright ? (width: frame.imageWidth, height: frame.imageHeight)
            : frame.rotation.bufferSize(width: frame.imageWidth, height: frame.imageHeight)
        let rect = aspectFillRect(imageWidth: shown.width, imageHeight: shown.height, in: size)

        func project(_ p3: SIMD3<Double>) -> CGPoint? {
            guard p3.z > 0.15 else { return nil }
            let u = eval.intrinsics.cx + eval.intrinsics.fx * (p3.x / p3.z)
            let v = eval.intrinsics.cy + eval.intrinsics.fy * (p3.y / p3.z)
            guard u.isFinite, v.isFinite, abs(u) < frame.imageWidth * 4, abs(v) < frame.imageHeight * 4 else { return nil }
            return viewPoint(PoseKeypoint(x: u, y: v, confidence: 1), frame: frame, rect: rect, upright: upright)
        }

        // 1. 25cm checkerboard tiles centered on user's mid-sole origin on y = 0
        let tile: Double = 0.25
        let halfX = 6 // +-1.5m
        let backZ = -4 // -1.0m closer to camera
        let frontZ = 6 // +1.5m behind user
        for ix in (-halfX)..<halfX {
            for iz in backZ..<frontZ {
                let x0 = Double(ix) * tile, x1 = Double(ix + 1) * tile
                let z0 = Double(iz) * tile, z1 = Double(iz + 1) * tile
                let p00 = eval.floorPoint(u: x0, v: z0)
                let p10 = eval.floorPoint(u: x1, v: z0)
                let p11 = eval.floorPoint(u: x1, v: z1)
                let p01 = eval.floorPoint(u: x0, v: z1)
                if let q00 = project(p00), let q10 = project(p10), let q11 = project(p11), let q01 = project(p01) {
                    var path = Path()
                    path.move(to: q00)
                    path.addLine(to: q10)
                    path.addLine(to: q11)
                    path.addLine(to: q01)
                    path.closeSubpath()
                    let isLight = ((ix + iz) & 1) == 0
                    context.fill(path, with: .color(isLight ? Color.cyan.opacity(0.11) : Color.black.opacity(0.10)))
                }
            }
        }

        // 2. Grid lines (0.25m minor, 0.50m major)
        for ix in (-halfX)...halfX {
            let x = Double(ix) * tile
            let major = (ix % 2 == 0)
            var path = Path()
            var started = false
            for iz in backZ...frontZ {
                if let pt = project(eval.floorPoint(u: x, v: Double(iz) * tile)) {
                    if !started { path.move(to: pt); started = true } else { path.addLine(to: pt) }
                } else { started = false }
            }
            context.stroke(path, with: .color(major ? Color.cyan.opacity(0.55) : Color.cyan.opacity(0.22)),
                           lineWidth: major ? 1.2 : 0.7)
        }
        for iz in backZ...frontZ {
            let z = Double(iz) * tile
            let major = (iz % 2 == 0)
            var path = Path()
            var started = false
            for ix in (-halfX)...halfX {
                if let pt = project(eval.floorPoint(u: Double(ix) * tile, v: z)) {
                    if !started { path.move(to: pt); started = true } else { path.addLine(to: pt) }
                } else { started = false }
            }
            context.stroke(path, with: .color(major ? Color.cyan.opacity(0.55) : Color.cyan.opacity(0.22)),
                           lineWidth: major ? 1.2 : 0.7)
        }

        // 3. Floor origin axes (Red +0.5m X, Blue +0.5m Z) & Green H_user vertical height pole
        if let oPt = project(eval.originFloor) {
            if let xPt = project(eval.floorPoint(u: 0.5, v: 0)) {
                var p = Path(); p.move(to: oPt); p.addLine(to: xPt)
                context.stroke(p, with: .color(.red.opacity(0.85)), lineWidth: 2.2)
            }
            if let zPt = project(eval.floorPoint(u: 0, v: 0.5)) {
                var p = Path(); p.move(to: oPt); p.addLine(to: zPt)
                context.stroke(p, with: .color(.blue.opacity(0.85)), lineWidth: 2.2)
            }
            let totalH = (eval.heightCm + eval.shoeCm) / 100.0
            let headExpected3D = eval.originFloor + totalH * eval.nUp
            if let topPt = project(headExpected3D) {
                var pole = Path(); pole.move(to: oPt); pole.addLine(to: topPt)
                context.stroke(pole, with: .color(Color.green.opacity(0.75)), style: StrokeStyle(lineWidth: 2.0, dash: [6, 4]))
                let r: CGFloat = 5
                context.fill(Path(ellipseIn: CGRect(x: topPt.x - r, y: topPt.y - r, width: r * 2, height: r * 2)),
                             with: .color(.green))
            }
        }

        // 4. Sole projection rings on y=0 + Halpe-26 foot keypoints (Ankle=Yellow, Heel=Orange, BigToe=Green, SmallToe=Mint)
        for sole3D in eval.soleRings3D {
            var ring = Path()
            let radius = 0.08
            var first = true
            for s in 0...20 {
                let a = Double(s) / 20.0 * 2.0 * .pi
                let p = sole3D + radius * cos(a) * eval.fRight + radius * sin(a) * eval.fFwd
                if let q = project(p) {
                    if first { ring.move(to: q); first = false } else { ring.addLine(to: q) }
                }
            }
            context.stroke(ring, with: .color(.green.opacity(0.9)), lineWidth: 2.0)
        }

        func drawFootDot(_ kp: PoseKeypoint?, color: Color, radius: CGFloat) {
            guard let kp, kp.confidence >= 0.25 else { return }
            let pt = viewPoint(kp, frame: frame, rect: rect, upright: upright)
            let circle = CGRect(x: pt.x - radius, y: pt.y - radius, width: radius * 2, height: radius * 2)
            context.fill(Path(ellipseIn: circle), with: .color(color))
            context.stroke(Path(ellipseIn: circle), with: .color(.black.opacity(0.8)), lineWidth: 1.2)
        }

        if frame.rawCoco17.count > 16 {
            drawFootDot(frame.rawCoco17[15], color: .yellow, radius: 5.0)
            drawFootDot(frame.rawCoco17[16], color: .yellow, radius: 5.0)
        }
        if let f = frame.feet {
            drawFootDot(f.leftHeel, color: .orange, radius: 5.0)
            drawFootDot(f.rightHeel, color: .orange, radius: 5.0)
            drawFootDot(f.leftBigToe, color: .green, radius: 5.2)
            drawFootDot(f.rightBigToe, color: .green, radius: 5.2)
            drawFootDot(f.leftSmallToe, color: .mint, radius: 4.0)
            drawFootDot(f.rightSmallToe, color: .mint, radius: 4.0)
        }
        drawFootDot(frame.headTop, color: .cyan, radius: 5.0)
    }

    /// Exercise-specific neon overlay: active body parts glow neon lime normally,
    /// and ONLY turn neon red on the affected segment when a strong fault occurs.
    private func drawNeonWorkoutOverlay(frame: CameraFrameData, context: inout GraphicsContext, size: CGSize) {
        let upright = previewShowsAnalysisFrame(size)
        let shown = upright ? (width: frame.imageWidth, height: frame.imageHeight)
            : frame.rotation.bufferSize(width: frame.imageWidth, height: frame.imageHeight)
        let rect = aspectFillRect(imageWidth: shown.width, imageHeight: shown.height, in: size)
        let targetSegments: [OverlaySegment]
        switch exercise {
        case .squat:
            // Torso + Pelvis + Legs (primary Squat segments)
            targetSegments = [
                .edge(5, 6), .edge(5, 11), .edge(6, 12), .edge(11, 12),
                .edge(11, 13), .edge(13, 15), .edge(12, 14), .edge(14, 16)
            ]
        case .barbellRow:
            // Shoulders + Arms + Torso + Pelvis + Thighs (hinge & pull segments)
            targetSegments = [
                .edge(5, 6), .edge(5, 7), .edge(7, 9), .edge(6, 8), .edge(8, 10),
                .edge(5, 11), .edge(6, 12), .edge(11, 12), .edge(11, 13), .edge(12, 14)
            ]
        default:
            // Push-up & general: full body plank + pressing arms
            targetSegments = OverlaySegment.edges
        }
        PoseOverlayRenderer.drawNeonWorkout(
            frame.coco17,
            segments: targetSegments,
            redSegments: frame.strongRedSegments,
            in: &context
        ) {
            viewPoint($0, frame: frame, rect: rect, upright: upright)
        }
    }

    /// Scoped body observations: neutral when withheld/relative-only; known issues retain their limited scope. No head/hands.
    private func drawSkeleton(frame: CameraFrameData, context: inout GraphicsContext, size: CGSize) {
        let upright = previewShowsAnalysisFrame(size)
        let shown = upright ? (width: frame.imageWidth, height: frame.imageHeight)
            : frame.rotation.bufferSize(width: frame.imageWidth, height: frame.imageHeight)
        let rect = aspectFillRect(imageWidth: shown.width, imageHeight: shown.height, in: size)
        PoseOverlayRenderer.draw(frame.coco17, shade: frame.shade, uncertainJoints: frame.supportUncertainJoints, in: &context) {
            viewPoint($0, frame: frame, rect: rect, upright: upright)
        }
    }

    /// Analysis-frame keypoint → view point over the preview (the buffer, or the upright scene in a landscape UI).
    private func viewPoint(_ keypoint: PoseKeypoint, frame: CameraFrameData, rect: CGRect, upright: Bool) -> CGPoint {
        if upright {
            return CGPoint(x: rect.minX + CGFloat(keypoint.x / frame.imageWidth) * rect.width,
                           y: rect.minY + CGFloat(keypoint.y / frame.imageHeight) * rect.height)
        }
        let buffer = frame.rotation.bufferSize(width: frame.imageWidth, height: frame.imageHeight)
        let p = frame.rotation.bufferPoint(x: keypoint.x, y: keypoint.y, bufferWidth: buffer.width, bufferHeight: buffer.height)
        return CGPoint(
            x: rect.minX + CGFloat(p.x / buffer.width) * rect.width,
            y: rect.minY + CGFloat(p.y / buffer.height) * rect.height
        )
    }

    private func aspectFillRect(imageWidth: Double, imageHeight: Double, in size: CGSize) -> CGRect {
        guard imageWidth > 0, imageHeight > 0, size.width > 0, size.height > 0 else {
            return .zero
        }
        let scale = max(size.width / CGFloat(imageWidth), size.height / CGFloat(imageHeight))
        let width = CGFloat(imageWidth) * scale
        let height = CGFloat(imageHeight) * scale
        return CGRect(
            x: (size.width - width) * 0.5,
            y: (size.height - height) * 0.5,
            width: width,
            height: height
        )
    }
}

private struct CameraPreviewLayerView: UIViewRepresentable {
    let session: AVCaptureSession
    let isMirrored: Bool

    func makeUIView(context: Context) -> CameraPreviewUIView {
        let view = CameraPreviewUIView()
        view.configure(session: session, isMirrored: isMirrored)
        return view
    }

    func updateUIView(_ uiView: CameraPreviewUIView, context: Context) {
        uiView.configure(session: session, isMirrored: isMirrored)
    }
}

private final class CameraPreviewUIView: UIView {
    override class var layerClass: AnyClass {
        AVCaptureVideoPreviewLayer.self
    }

    private var previewLayer: AVCaptureVideoPreviewLayer {
        layer as! AVCaptureVideoPreviewLayer
    }

    /// The preview follows the interface orientation (push-up runs in a landscape UI, #67); the capture buffer stays
    /// portrait and the analysis turns it upright from gravity (CaptureRotation).
    private var previewOrientation: AVCaptureVideoOrientation {
        switch window?.windowScene?.interfaceOrientation {
        case .landscapeLeft: .landscapeLeft
        case .landscapeRight: .landscapeRight
        case .portraitUpsideDown: .portraitUpsideDown
        default: .portrait
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if let connection = previewLayer.connection, connection.isVideoOrientationSupported,
           connection.videoOrientation != previewOrientation {
            connection.videoOrientation = previewOrientation
        }
    }

    func configure(session: AVCaptureSession, isMirrored: Bool) {
        if previewLayer.session !== session {
            previewLayer.session = session
        }
        previewLayer.videoGravity = .resizeAspectFill

        guard let connection = previewLayer.connection else { return }
        if connection.isVideoOrientationSupported {
            connection.videoOrientation = previewOrientation
        }
        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = isMirrored
        }
    }
}

// MARK: - HUD

private struct CameraHUD: View {
    let frame: CameraFrameData

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(frame.exerciseTitle.capitalized)
                .font(.caption.bold())
                .foregroundStyle(.white)

            Text("Status: \(frame.statusText)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.white.opacity(0.92))

            Text("Rep: \(frame.rep)  Done: \(frame.done ? "yes" : "no")")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.white.opacity(0.92))

            Text("Hands: \(frame.handResults.count)  Frame: \(frame.frameIndex)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.white.opacity(0.7))
        }
        .padding(8)
        .background(Color.black.opacity(0.68))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }
}

// MARK: - Live Front-Camera Floor-Plane & Personal SMPL Foot-to-Floor Verification

private struct FloorLandmarkError {
    let name: String
    let smplCm: Double
    let measCm: Double?
    let errCm: Double?          // measCm - smplCm
    let naiveDepthBiasCm: Double? // D_naive(y=0) - D_smpl(y=smplCm)
    let confidence: Double
}

private struct FloorCalibEvaluation {
    let intrinsics: CalibrationStore.Intrinsics
    let nUp: SIMD3<Double>
    let fRight: SIMD3<Double>
    let fFwd: SIMD3<Double>
    let originFloor: SIMD3<Double>
    let soleRings3D: [SIMD3<Double>]
    let pitchDeg: Double
    let rollDeg: Double
    let hasIMU: Bool
    let heightCm: Double
    let hCamCm: Double
    let autoHCamCm: Double?
    let shoeCm: Double
    let personDistM: Double?
    let headDistM: Double?
    let toeDistM: Double?
    let anchorSource: String
    let measHeadCm: Double?
    let ankle: FloorLandmarkError
    let heel: FloorLandmarkError
    let bigToe: FloorLandmarkError
    let smallToe: FloorLandmarkError

    func floorPoint(u: Double, v: Double) -> SIMD3<Double> {
        originFloor + u * fRight + v * fFwd
    }
}

private enum FloorCalibMath {
    // Closed-mesh SMPL barefoot elevation ratios above sole (y = 0), fitted on 177.0cm / 95.0kg
    static let ankleBareRatio: Double = 0.0444     // 7.86 cm @ 177cm
    static let heelBareRatio: Double = 0.0186      // 3.30 cm @ 177cm
    static let bigToeBareRatio: Double = 0.0091    // 1.61 cm @ 177cm
    static let smallToeBareRatio: Double = 0.0077  // 1.37 cm @ 177cm
    // Fore-aft horizontal offsets along foot axis relative to ankle line (facing front)
    static let toeForwardRatio: Double = 0.065     // +11.5 cm forward of ankle
    static let heelBackRatio: Double = 0.031       // -5.5 cm behind ankle

    static func ray(u: Double, v: Double, K: CalibrationStore.Intrinsics) -> SIMD3<Double> {
        let fx = max(K.fx, 1.0), fy = max(K.fy, 1.0)
        return simd_normalize(SIMD3<Double>((u - K.cx) / fx, (v - K.cy) / fy, 1.0))
    }

    static func intersectHorizontalPlane(ray r: SIMD3<Double>, nUp: SIMD3<Double>, hCamM: Double, planeHeightM: Double) -> SIMD3<Double>? {
        // Plane: dot(nUp, P) + (hCamM - planeHeightM) = 0  =>  lambda = (planeHeightM - hCamM) / dot(nUp, r)
        let denom = simd_dot(nUp, r)
        guard abs(denom) > 0.03 else { return nil }
        let lambda = (planeHeightM - hCamM) / denom
        guard lambda.isFinite, lambda > 0.35, lambda < 12.0 else { return nil }
        let p = lambda * r
        guard p.z > 0.25 else { return nil }
        return p
    }

    static func measureHeightAtForwardDist(
        ray r: SIMD3<Double>,
        fFwdRaw: SIMD3<Double>,
        nUp: SIMD3<Double>,
        hCamM: Double,
        targetForwardM: Double
    ) -> Double? {
        let denom = simd_dot(r, fFwdRaw)
        guard denom > 0.15 else { return nil }
        let lambda = targetForwardM / denom
        guard lambda.isFinite, lambda > 0.35, lambda < 12.0 else { return nil }
        let p = lambda * r
        return (simd_dot(nUp, p) + hCamM) * 100.0
    }

    static func solveAutoHCam(
        footRay rFoot: SIMD3<Double>,
        headRay rHead: SIMD3<Double>,
        nUp: SIMD3<Double>,
        deltaHM: Double,
        footHeightM: Double
    ) -> Double? {
        // Least squares for lambda * rFoot - mu * rHead = -deltaH * nUp
        // A = [rFoot, -rHead] (3x2), b = -deltaH * nUp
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
        guard lambda > 0.5, lambda < 8.0, mu > 0.5, mu < 8.0 else { return nil }
        let footPlaneDistBelowCam = -lambda * simd_dot(nUp, rFoot)
        let hCamM = footPlaneDistBelowCam + footHeightM
        guard hCamM > 0.2, hCamM < 2.8 else { return nil }
        return hCamM * 100.0
    }

    static func evaluate(
        frame: CameraFrameData,
        heightCm: Double,
        bodyProfile: [String: Double],
        hCamCm: Double,
        shoeCm: Double,
        gridYawDeg: Double,
        invertRoll: Bool
    ) -> FloorCalibEvaluation {
        let K = frame.intrinsics ?? CalibrationStore.Intrinsics(
            fx: max(frame.imageWidth, frame.imageHeight) * 0.85,
            fy: max(frame.imageWidth, frame.imageHeight) * 0.85,
            cx: frame.imageWidth / 2,
            cy: frame.imageHeight / 2,
            source: "fallback"
        )

        let hasIMU: Bool
        let nUp: SIMD3<Double>
        if let g = frame.imuGravity, simd_length(g) > 0.5 {
            hasIMU = true
            let gx = invertRoll ? g.x : -g.x
            nUp = simd_normalize(SIMD3<Double>(gx, g.y, -g.z))
        } else {
            hasIMU = false
            nUp = SIMD3<Double>(0, -1, 0)
        }

        let pitchDeg = asin(max(-1.0, min(1.0, -nUp.z))) * 180.0 / .pi
        let rollDeg = atan2(-nUp.x, -nUp.y) * 180.0 / .pi

        // Orthonormal floor basis (fRightRaw, fFwdRaw) perpendicular to nUp
        let camFwd = SIMD3<Double>(0, 0, 1)
        var fFwdRaw = camFwd - simd_dot(camFwd, nUp) * nUp
        if simd_length(fFwdRaw) < 1e-4 { fFwdRaw = SIMD3<Double>(0, 1, 0) }
        fFwdRaw = simd_normalize(fFwdRaw)
        var fRightRaw = simd_cross(nUp, fFwdRaw)
        if fRightRaw.x < 0 { fRightRaw = -fRightRaw }
        fRightRaw = simd_normalize(fRightRaw)

        let yawRad = gridYawDeg * .pi / 180.0
        let fRight = simd_normalize(cos(yawRad) * fRightRaw + sin(yawRad) * fFwdRaw)
        let fFwd = simd_normalize(-sin(yawRad) * fRightRaw + cos(yawRad) * fFwdRaw)

        let hCamM = hCamCm / 100.0
        let totalHM = (heightCm + shoeCm) / 100.0

        // SMPL theoretical heights above y = 0 sole (cm)
        let dAnkleCm = ankleBareRatio * heightCm + shoeCm
        let dHeelCm = heelBareRatio * heightCm + shoeCm
        let dBigToeCm = bigToeBareRatio * heightCm + shoeCm
        let dSmallToeCm = smallToeBareRatio * heightCm + shoeCm

        let lAnkle = frame.rawCoco17.count > 15 ? frame.rawCoco17[15] : nil
        let rAnkle = frame.rawCoco17.count > 16 ? frame.rawCoco17[16] : nil
        let lHeel = frame.feet?.leftHeel
        let rHeel = frame.feet?.rightHeel
        let lBigToe = frame.feet?.leftBigToe
        let rBigToe = frame.feet?.rightBigToe
        let lSmallToe = frame.feet?.leftSmallToe
        let rSmallToe = frame.feet?.rightSmallToe
        let headTop = frame.headTop

        func validPoints(_ a: PoseKeypoint?, _ b: PoseKeypoint?, minConf: Double = 0.28) -> [PoseKeypoint] {
            [a, b].compactMap { kp in
                guard let kp, kp.confidence >= minConf else { return nil }
                return kp
            }
        }

        // Compute toe-plane horizontal distance (using SMPL big-toe height)
        var soleRings: [SIMD3<Double>] = []
        var toeDists: [Double] = []
        for kp in validPoints(lBigToe, rBigToe) {
            let r = ray(u: kp.x, v: kp.y, K: K)
            if let p = intersectHorizontalPlane(ray: r, nUp: nUp, hCamM: hCamM, planeHeightM: dBigToeCm / 100.0) {
                let pSole = p - (dBigToeCm / 100.0) * nUp
                soleRings.append(pSole)
                toeDists.append(simd_dot(pSole, fFwdRaw))
            }
        }
        // Fallback sole rings from heels if toes absent
        if soleRings.isEmpty {
            for kp in validPoints(lHeel, rHeel) {
                let r = ray(u: kp.x, v: kp.y, K: K)
                if let p = intersectHorizontalPlane(ray: r, nUp: nUp, hCamM: hCamM, planeHeightM: dHeelCm / 100.0) {
                    let pSole = p - (dHeelCm / 100.0) * nUp
                    soleRings.append(pSole)
                    toeDists.append(simd_dot(pSole, fFwdRaw) - (toeForwardRatio + heelBackRatio) * heightCm / 100.0)
                }
            }
        }

        let toeDistM: Double? = toeDists.isEmpty ? nil : (toeDists.reduce(0, +) / Double(toeDists.count))

        // Foot-independent crown-plane distance from HeadTop + SMPL total height (when tripod is >=25cm below crown)
        var headDistM: Double? = nil
        if let head = headTop, head.confidence >= 0.30, (totalHM - hCamM) > 0.25 {
            let rHead = ray(u: head.x, v: head.y, K: K)
            if abs(simd_dot(nUp, rHead)) > 0.10,
               let pHead = intersectHorizontalPlane(ray: rHead, nUp: nUp, hCamM: hCamM, planeHeightM: totalHM) {
                let dH = simd_dot(pHead, fFwdRaw)
                if dH > 0.8, dH < 6.0 { headDistM = dH }
            }
        }

        // Decide anatomical ankle-line forward distance D_ankle:
        // If HeadTop + SMPL gives a clean distance within 0.45m of toe distance (or toes missing), use Head+SMPL so ALL 4 foot landmarks are independently evaluated!
        let toeFwdM = toeForwardRatio * (heightCm / 100.0)
        let heelBackM = heelBackRatio * (heightCm / 100.0)
        let ankleDistM: Double?
        let anchorSource: String
        if let dH = headDistM {
            if let dT = toeDistM, abs(dH - (dT + toeFwdM)) > 0.45 {
                ankleDistM = dT + toeFwdM
                anchorSource = "BigToe(SMPL)"
            } else {
                ankleDistM = dH
                anchorSource = "Head+SMPL"
            }
        } else if let dT = toeDistM {
            ankleDistM = dT + toeFwdM
            anchorSource = "BigToe(SMPL)"
        } else {
            ankleDistM = nil
            anchorSource = "대기"
        }

        // Auto h_cam estimate from HeadTop + BigToe (or Heel) using known SMPL height
        var autoHCamCm: Double? = nil
        if let head = headTop, head.confidence >= 0.30 {
            let rHead = ray(u: head.x, v: head.y, K: K)
            let toePts = validPoints(lBigToe, rBigToe)
            let heelPts = validPoints(lHeel, rHeel)
            if !toePts.isEmpty {
                let mx = toePts.map(\.x).reduce(0, +) / Double(toePts.count)
                let my = toePts.map(\.y).reduce(0, +) / Double(toePts.count)
                let rFoot = ray(u: mx, v: my, K: K)
                let deltaHM = (heightCm - bigToeBareRatio * heightCm) / 100.0
                autoHCamCm = solveAutoHCam(footRay: rFoot, headRay: rHead, nUp: nUp, deltaHM: deltaHM, footHeightM: dBigToeCm / 100.0)
            } else if !heelPts.isEmpty {
                let mx = heelPts.map(\.x).reduce(0, +) / Double(heelPts.count)
                let my = heelPts.map(\.y).reduce(0, +) / Double(heelPts.count)
                let rFoot = ray(u: mx, v: my, K: K)
                let deltaHM = (heightCm - heelBareRatio * heightCm) / 100.0
                autoHCamCm = solveAutoHCam(footRay: rFoot, headRay: rHead, nUp: nUp, deltaHM: deltaHM, footHeightM: dHeelCm / 100.0)
            }
        }

        // Helper to evaluate a foot landmark pair (L/R)
        func evalLandmark(name: String, a: PoseKeypoint?, b: PoseKeypoint?, smplCm: Double, foreOffsetFromAnkleM: Double) -> FloorLandmarkError {
            let pts = validPoints(a, b, minConf: 0.25)
            let avgConf = pts.isEmpty ? 0.0 : (pts.map(\.confidence).reduce(0, +) / Double(pts.count))
            guard !pts.isEmpty else {
                return FloorLandmarkError(name: name, smplCm: smplCm, measCm: nil, errCm: nil, naiveDepthBiasCm: nil, confidence: 0)
            }
            var heights: [Double] = []
            var depthBiases: [Double] = []
            for kp in pts {
                let r = ray(u: kp.x, v: kp.y, K: K)
                if let dAnk = ankleDistM {
                    let targetD = max(0.4, dAnk - foreOffsetFromAnkleM)
                    if let hMeas = measureHeightAtForwardDist(ray: r, fFwdRaw: fFwdRaw, nUp: nUp, hCamM: hCamM, targetForwardM: targetD) {
                        heights.append(hMeas)
                    }
                }
                if let pNaive = intersectHorizontalPlane(ray: r, nUp: nUp, hCamM: hCamM, planeHeightM: 0.0),
                   let pSmpl = intersectHorizontalPlane(ray: r, nUp: nUp, hCamM: hCamM, planeHeightM: smplCm / 100.0) {
                    let dNaive = simd_dot(pNaive, fFwdRaw)
                    let dSmpl = simd_dot(pSmpl, fFwdRaw)
                    depthBiases.append((dNaive - dSmpl) * 100.0)
                }
            }
            let meas = heights.isEmpty ? nil : (heights.reduce(0, +) / Double(heights.count))
            let err = meas.map { $0 - smplCm }
            let bias = depthBiases.isEmpty ? nil : (depthBiases.reduce(0, +) / Double(depthBiases.count))
            return FloorLandmarkError(name: name, smplCm: smplCm, measCm: meas, errCm: err, naiveDepthBiasCm: bias, confidence: avgConf)
        }

        let ankleErr = evalLandmark(name: "발목(15/16)", a: lAnkle, b: rAnkle, smplCm: dAnkleCm, foreOffsetFromAnkleM: 0.0)
        let heelErr = evalLandmark(name: "뒤꿈치(24/25)", a: lHeel, b: rHeel, smplCm: dHeelCm, foreOffsetFromAnkleM: -heelBackM)
        let bigToeErr = evalLandmark(name: "엄지(20/21)", a: lBigToe, b: rBigToe, smplCm: dBigToeCm, foreOffsetFromAnkleM: toeFwdM)
        let smallToeErr = evalLandmark(name: "새끼(22/23)", a: lSmallToe, b: rSmallToe, smplCm: dSmallToeCm, foreOffsetFromAnkleM: toeFwdM * 0.85)

        // Independent check: HeadTop measured height above y = 0 at toe-anchored ankle distance
        var measHeadCm: Double? = nil
        if let head = headTop, head.confidence >= 0.30, let dT = toeDistM {
            let rHead = ray(u: head.x, v: head.y, K: K)
            measHeadCm = measureHeightAtForwardDist(ray: rHead, fFwdRaw: fFwdRaw, nUp: nUp, hCamM: hCamM, targetForwardM: dT + toeFwdM)
        }

        // Origin of floor checkerboard: user's mid-sole on y = 0 (or 2.2m directly ahead if no feet detected)
        let originFloor: SIMD3<Double>
        if !soleRings.isEmpty {
            let sum = soleRings.reduce(SIMD3<Double>(0, 0, 0), +)
            let mid = sum / Double(soleRings.count)
            // Ensure strictly on y = 0 plane
            let signedY = simd_dot(nUp, mid) + hCamM
            originFloor = mid - signedY * nUp
        } else {
            originFloor = -hCamM * nUp + 2.2 * fFwdRaw
        }

        return FloorCalibEvaluation(
            intrinsics: K,
            nUp: nUp,
            fRight: fRight,
            fFwd: fFwd,
            originFloor: originFloor,
            soleRings3D: soleRings,
            pitchDeg: pitchDeg,
            rollDeg: rollDeg,
            hasIMU: hasIMU,
            heightCm: heightCm,
            hCamCm: hCamCm,
            autoHCamCm: autoHCamCm,
            shoeCm: shoeCm,
            personDistM: ankleDistM,
            headDistM: headDistM,
            toeDistM: toeDistM,
            anchorSource: anchorSource,
            measHeadCm: measHeadCm,
            ankle: ankleErr,
            heel: heelErr,
            bigToe: bigToeErr,
            smallToe: smallToeErr
        )
    }
}

private final class FloorCalibRecorder: ObservableObject {
    @Published var isRecording = false
    @Published var progress: Double = 0.0
    @Published var summaryText: String? = nil

    private var startedAt: CFTimeInterval = 0
    private let durationSec: Double = 3.0
    private var samples: [FloorCalibEvaluation] = []

    func start() {
        samples.removeAll()
        startedAt = CACurrentMediaTime()
        progress = 0.0
        summaryText = nil
        isRecording = true
    }

    func ingest(_ eval: FloorCalibEvaluation) {
        guard isRecording else { return }
        samples.append(eval)
        let elapsed = CACurrentMediaTime() - startedAt
        progress = min(1.0, elapsed / durationSec)
        if elapsed >= durationSec {
            finish()
        }
    }

    private func median(_ vals: [Double]) -> Double? {
        guard !vals.isEmpty else { return nil }
        let s = vals.sorted()
        let m = s.count / 2
        return (s.count % 2 == 1) ? s[m] : 0.5 * (s[m - 1] + s[m])
    }

    private func iqr(_ vals: [Double]) -> Double? {
        guard vals.count >= 4 else { return nil }
        let s = vals.sorted()
        let q1 = s[s.count / 4]
        let q3 = s[(s.count * 3) / 4]
        return q3 - q1
    }

    private func finish() {
        isRecording = false
        progress = 1.0
        guard let last = samples.last else {
            summaryText = "측정 실패 (프레임 없음)"
            return
        }

        let pitches = samples.map(\.pitchDeg)
        let rolls = samples.map(\.rollDeg)
        let autoHs = samples.compactMap(\.autoHCamCm)
        let headHs = samples.compactMap(\.measHeadCm)
        let dists = samples.compactMap(\.personDistM)

        func stats(_ getter: (FloorCalibEvaluation) -> FloorLandmarkError) -> [String: Any] {
            let smpl = getter(last).smplCm
            let meas = samples.compactMap { getter($0).measCm }
            let errs = samples.compactMap { getter($0).errCm }
            let biases = samples.compactMap { getter($0).naiveDepthBiasCm }
            return [
                "smpl_cm": (smpl * 100).rounded() / 100,
                "meas_median_cm": median(meas).map { ($0 * 100).rounded() / 100 } ?? NSNull(),
                "err_median_cm": median(errs).map { ($0 * 100).rounded() / 100 } ?? NSNull(),
                "err_iqr_cm": iqr(errs).map { ($0 * 100).rounded() / 100 } ?? NSNull(),
                "naive_depth_bias_cm": median(biases).map { ($0 * 100).rounded() / 100 } ?? NSNull(),
                "valid_frames": errs.count,
            ]
        }

        let ankleS = stats(\.ankle)
        let heelS = stats(\.heel)
        let bigToeS = stats(\.bigToe)
        let smallToeS = stats(\.smallToe)

        let report: [String: Any] = [
            "timestamp": ISO8601DateFormatter().string(from: Date()),
            "frames": samples.count,
            "height_cm": last.heightCm,
            "shoe_cm": last.shoeCm,
            "h_cam_tape_cm": last.hCamCm,
            "h_cam_auto_median_cm": median(autoHs).map { ($0 * 100).rounded() / 100 } ?? NSNull(),
            "h_cam_diff_cm": median(autoHs).map { (($0 - last.hCamCm) * 100).rounded() / 100 } ?? NSNull(),
            "imu_pitch_deg": median(pitches).map { ($0 * 100).rounded() / 100 } ?? NSNull(),
            "imu_roll_deg": median(rolls).map { ($0 * 100).rounded() / 100 } ?? NSNull(),
            "intrinsics": [
                "fx": (last.intrinsics.fx * 10).rounded() / 10,
                "fy": (last.intrinsics.fy * 10).rounded() / 10,
                "cx": (last.intrinsics.cx * 10).rounded() / 10,
                "cy": (last.intrinsics.cy * 10).rounded() / 10,
                "source": last.intrinsics.source,
            ],
            "anchor_source": last.anchorSource,
            "person_dist_m": median(dists).map { ($0 * 100).rounded() / 100 } ?? NSNull(),
            "meas_head_cm": median(headHs).map { ($0 * 10).rounded() / 10 } ?? NSNull(),
            "landmarks": [
                "ankle": ankleS,
                "heel": heelS,
                "big_toe": bigToeS,
                "small_toe": smallToeS,
            ],
        ]

        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]),
           let json = String(data: data, encoding: .utf8) {
            print("[FLOOR_CALIB_REPORT] \(json)")
            if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
                let url = docs.appendingPathComponent("floor_foot_calib_report.json")
                try? data.write(to: url, options: .atomic)
            }
        }

        let fmt: (Any?) -> String = { v in
            if let d = v as? Double { return String(format: "%+.1f", d) }
            return "—"
        }
        let autoStr = median(autoHs).map { String(format: "%.1fcm", $0) } ?? "—"
        summaryText = "완료(\(samples.count)f) 자동h:\(autoStr) | Δ발목:\(fmt(ankleS["err_median_cm"])) Δ뒤꿈치:\(fmt(heelS["err_median_cm"])) Δ엄지:\(fmt(bigToeS["err_median_cm"]))cm"
    }
}

private struct FloorCalibHUDCard: View {
    let eval: FloorCalibEvaluation?
    let calibratedHeightCm: Double
    let hasSmplProfile: Bool
    let shinCm: Double?
    @Binding var hCamCm: Double
    @Binding var shoeCm: Double
    @Binding var gridYawDeg: Double
    @Binding var invertRoll: Bool
    @ObservedObject var recorder: FloorCalibRecorder

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Header: SMPL Profile + IMU + Intrinsics
            HStack(spacing: 6) {
                Text(hasSmplProfile ? "SMPL 실측" : "기본 프로필")
                    .font(.system(size: 10, weight: .bold))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(hasSmplProfile ? Color.green.opacity(0.35) : Color.orange.opacity(0.35), in: RoundedRectangle(cornerRadius: 4))
                Text(String(format: "키 %.1fcm", calibratedHeightCm))
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                if let shin = shinCm {
                    Text(String(format: "정강이 %.1f", shin))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.75))
                }
            }

            if let e = eval {
                HStack(spacing: 8) {
                    Text(String(format: "IMU P:%+.1f° R:%+.1f°", e.pitchDeg, e.rollDeg))
                        .foregroundStyle(e.hasIMU ? .cyan : .red)
                    Text(String(format: "f:%.0f(%@)", e.intrinsics.fx, e.intrinsics.source == "attachment" ? "K" : "FOV"))
                        .foregroundStyle(.white.opacity(0.8))
                }
                .font(.system(size: 10, design: .monospaced))

                // h_cam tape vs auto
                HStack(spacing: 4) {
                    Text(String(format: "h_cam %.0fcm", hCamCm))
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                    smallBtn("-5") { hCamCm = max(20, hCamCm - 5) }
                    smallBtn("-1") { hCamCm = max(20, hCamCm - 1) }
                    smallBtn("+1") { hCamCm = min(220, hCamCm + 1) }
                    smallBtn("+5") { hCamCm = min(220, hCamCm + 5) }
                    if let autoH = e.autoHCamCm {
                        smallBtn(String(format: "자동%.0f", autoH), tint: .cyan) {
                            hCamCm = (autoH).rounded()
                        }
                    }
                }

                // Footwear & Grid Yaw & Roll sign
                HStack(spacing: 4) {
                    shoeBtn("맨발", val: 0.0)
                    shoeBtn("양말", val: 0.5)
                    shoeBtn("운동화", val: 2.5)
                    smallBtn("Y-") { gridYawDeg -= 5 }
                    smallBtn("Y+") { gridYawDeg += 5 }
                    smallBtn(invertRoll ? "R반전" : "R정", tint: invertRoll ? .orange : .gray) {
                        invertRoll.toggle()
                    }
                }

                // Distance & Crown height cross-check
                HStack(spacing: 8) {
                    let distStr = e.personDistM.map { String(format: "%.2fm", $0) } ?? "—"
                    let headStr = e.measHeadCm.map { String(format: "%.1fcm", $0) } ?? "—"
                    Text("거리:\(distStr)(\(e.anchorSource))")
                    Text("머리높이:\(headStr)")
                        .foregroundStyle(.green)
                }
                .font(.system(size: 10, design: .monospaced))

                // SMPL vs Halpe-26 Foot Elevation Table
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text("관절").frame(width: 64, alignment: .leading)
                        Text("SMPL").frame(width: 36, alignment: .trailing)
                        Text("실측").frame(width: 40, alignment: .trailing)
                        Text("Δh").frame(width: 40, alignment: .trailing)
                        Text("미보정ΔD").frame(width: 48, alignment: .trailing)
                    }
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.65))

                    landmarkRow(e.ankle, dotColor: .yellow)
                    landmarkRow(e.heel, dotColor: .orange)
                    landmarkRow(e.bigToe, dotColor: .green)
                    landmarkRow(e.smallToe, dotColor: .mint)
                }
                .padding(.vertical, 3)
                .padding(.horizontal, 5)
                .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 6))

                // 3-second precision measurement button
                HStack(spacing: 6) {
                    Button {
                        if !recorder.isRecording { recorder.start() }
                    } label: {
                        Text(recorder.isRecording
                             ? String(format: "측정 중... %.0f%%", recorder.progress * 100)
                             : "3초 정밀측정 (SMPL vs Halpe)")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.black)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(recorder.isRecording ? Color.yellow : Color.cyan, in: RoundedRectangle(cornerRadius: 6))
                    }
                }

                if let summary = recorder.summaryText {
                    Text(summary)
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.green)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text("카메라 프레임 대기 중...")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.7))
            }
        }
        .foregroundStyle(.white)
        .padding(8)
        .frame(width: 268, alignment: .leading)
        .background(Color.black.opacity(0.76), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.cyan.opacity(0.35), lineWidth: 1))
    }

    private func landmarkRow(_ m: FloorLandmarkError, dotColor: Color) -> some View {
        let measStr = m.measCm.map { String(format: "%.1f", $0) } ?? "—"
        let errStr = m.errCm.map { String(format: "%+.1f", $0) } ?? "—"
        let biasStr = m.naiveDepthBiasCm.map { String(format: "+%.1f", $0) } ?? "—"
        let errColor: Color = {
            guard let err = m.errCm else { return .white.opacity(0.5) }
            if abs(err) <= 2.5 { return .green }
            if abs(err) <= 5.0 { return .yellow }
            return .red
        }()
        return HStack {
            HStack(spacing: 3) {
                Circle().fill(dotColor).frame(width: 5, height: 5)
                Text(m.name)
            }
            .frame(width: 64, alignment: .leading)
            Text(String(format: "%.1f", m.smplCm)).frame(width: 36, alignment: .trailing)
            Text(measStr).frame(width: 40, alignment: .trailing)
            Text(errStr).foregroundStyle(errColor).frame(width: 40, alignment: .trailing)
            Text(biasStr).foregroundStyle(.orange).frame(width: 48, alignment: .trailing)
        }
        .font(.system(size: 9.5, design: .monospaced))
    }

    private func smallBtn(_ title: String, tint: Color = .white.opacity(0.22), action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white)
                .padding(.horizontal, 5)
                .padding(.vertical, 3)
                .background(tint.opacity(0.45), in: RoundedRectangle(cornerRadius: 4))
        }
    }

    private func shoeBtn(_ title: String, val: Double) -> some View {
        let active = abs(shoeCm - val) < 0.05
        return Button { shoeCm = val } label: {
            Text(title)
                .font(.system(size: 9.5, weight: active ? .bold : .regular))
                .foregroundStyle(active ? .black : .white)
                .padding(.horizontal, 5)
                .padding(.vertical, 3)
                .background(active ? Color.green : Color.white.opacity(0.18), in: RoundedRectangle(cornerRadius: 4))
        }
    }
}

// MARK: - Thin Live Front-Camera + IMU + Intrinsics + Halpe-26 + SMPL Streamer to Mac

final class MacSensorStreamer: ObservableObject, @unchecked Sendable {
    @Published private(set) var isEnabled: Bool = true
    @Published private(set) var isConnected: Bool = false
    @Published private(set) var fps: Double = 0.0

    var statusLabel: String {
        if !isEnabled { return "Mac OFF" }
        if isConnected { return String(format: "Mac %.0ffps", fps) }
        return "Mac 대기"
    }

    private let url: URL?
    private let session: URLSession
    private let queue = DispatchQueue(label: "com.bpt.mac.sensor.streamer", qos: .userInitiated)
    private let lock = NSLock()
    private var enabledFlag: Bool = true
    private var inFlight: Bool = false
    private var lastRetryFailAt: CFTimeInterval = 0
    private var consecutiveFailures: Int = 0
    private var sentTimestamps: [CFTimeInterval] = []
    private var lastUiUpdateAt: CFTimeInterval = 0

    init(endpoint: String) {
        self.url = URL(string: endpoint)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 0.9
        cfg.timeoutIntervalForResource = 1.2
        cfg.waitsForConnectivity = false
        self.session = URLSession(configuration: cfg)
    }

    func toggleEnabled() {
        lock.lock()
        enabledFlag.toggle()
        let next = enabledFlag
        lock.unlock()
        DispatchQueue.main.async {
            self.isEnabled = next
            if !next {
                self.isConnected = false
                self.fps = 0
            }
        }
    }

    func enqueueIfIdle(
        cgImage: CGImage,
        frameIndex: Int,
        tHost: CFTimeInterval,
        rotation: Int,
        exercise: String,
        intrinsics: CalibrationStore.Intrinsics,
        gravity: SIMD3<Double>?,
        bodyProfile: [String: Double],
        coco17: [PoseKeypoint],
        extra9: [PoseKeypoint]
    ) {
        guard let url else { return }
        let now = CACurrentMediaTime()
        lock.lock()
        if !enabledFlag || inFlight {
            lock.unlock()
            return
        }
        // If server is unreachable, back off 1.0s -> 3.0s so standalone app usage wastes near-zero CPU/battery.
        let retryInterval: CFTimeInterval = consecutiveFailures >= 4 ? 3.0 : 1.0
        if !isConnected && (now - lastRetryFailAt) < retryInterval {
            lock.unlock()
            return
        }
        inFlight = true
        lock.unlock()

        queue.async { [weak self] in
            guard let self else { return }
            let targetW: CGFloat = 360.0
            let scale = min(1.0, targetW / CGFloat(max(cgImage.width, 1)))
            let outW = max(1, Int((CGFloat(cgImage.width) * scale).rounded()))
            let outH = max(1, Int((CGFloat(cgImage.height) * scale).rounded()))

            let uiImg = UIImage(cgImage: cgImage)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1.0
            format.opaque = true
            let renderer = UIGraphicsImageRenderer(size: CGSize(width: outW, height: outH), format: format)
            let jpegData = renderer.jpegData(withCompressionQuality: 0.62) { _ in
                uiImg.draw(in: CGRect(x: 0, y: 0, width: outW, height: outH))
            }

            let meta: [String: Any] = [
                "frameIndex": frameIndex,
                "tHost": tHost,
                "rotation": rotation,
                "exercise": exercise,
                "imageWidth": cgImage.width,
                "imageHeight": cgImage.height,
                "jpegWidth": outW,
                "jpegHeight": outH,
                "intrinsics": [
                    "fx": intrinsics.fx,
                    "fy": intrinsics.fy,
                    "cx": intrinsics.cx,
                    "cy": intrinsics.cy,
                    "source": intrinsics.source,
                ],
                "imuGravity": gravity.map { [$0.x, $0.y, $0.z] } ?? NSNull(),
                "bodyProfile": bodyProfile,
                "coco17": coco17.map { [$0.x, $0.y, $0.confidence] },
                "extra9": extra9.map { [$0.x, $0.y, $0.confidence] },
            ]

            guard let metaData = try? JSONSerialization.data(withJSONObject: meta, options: []) else {
                self.finishSend(ok: false)
                return
            }

            // Binary packet: [4-byte big-endian meta length][UTF-8 JSON meta][JPEG bytes]
            var payload = Data(capacity: 4 + metaData.count + jpegData.count)
            var lenBE = UInt32(metaData.count).bigEndian
            withUnsafeBytes(of: &lenBE) { payload.append(contentsOf: $0) }
            payload.append(metaData)
            payload.append(jpegData)

            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            req.httpBody = payload

            self.session.dataTask(with: req) { [weak self] _, response, error in
                let ok = (error == nil) && ((response as? HTTPURLResponse)?.statusCode == 200)
                self?.finishSend(ok: ok)
            }.resume()
        }
    }

    private func finishSend(ok: Bool) {
        let now = CACurrentMediaTime()
        var currentFps: Double = 0
        var shouldUpdateUI = false
        lock.lock()
        inFlight = false
        if ok {
            consecutiveFailures = 0
            sentTimestamps.append(now)
            sentTimestamps.removeAll { now - $0 > 2.0 }
            if sentTimestamps.count >= 2 {
                let dt = sentTimestamps.last! - sentTimestamps.first!
                if dt > 0.1 { currentFps = Double(sentTimestamps.count - 1) / dt }
            }
            if !isConnected || (now - lastUiUpdateAt) >= 0.4 {
                lastUiUpdateAt = now
                shouldUpdateUI = true
            }
        } else {
            lastRetryFailAt = now
            consecutiveFailures = min(consecutiveFailures + 1, 100)
            sentTimestamps.removeAll()
            if isConnected || (now - lastUiUpdateAt) >= 0.8 {
                lastUiUpdateAt = now
                shouldUpdateUI = true
            }
        }
        lock.unlock()

        if shouldUpdateUI {
            DispatchQueue.main.async {
                self.isConnected = ok
                self.fps = ok ? currentFps : 0.0
            }
        }
    }
}
