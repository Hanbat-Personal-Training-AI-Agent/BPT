import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/constants/route_constants.dart';
import '../../../core/i18n/locale_provider.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/utils/workout_orientation.dart';
import '../../../core/widgets/app_toast.dart';
import '../../../data/mock_data.dart';
import '../../../data/dto/workout_metadata_dto.dart';
import '../../home/providers/home_provider.dart';
import '../../../services/kori_voice_service.dart';
import '../../auth/providers/auth_provider.dart';
import '../../onboarding/services/calibration_result_store.dart';
import '../data/kori_feedback_lines.dart';
import '../data/native_pose_channel.dart';
import '../data/experimental_coaching_candidate.dart';
import '../data/motion_observer_profile.dart';
import '../widgets/experimental_coaching_candidate_banner.dart';
import '../data/workout_evidence.dart';
import '../widgets/exercise_setup_panel.dart';
import '../data/deep_analysis_queue.dart';
import 'deep_analysis_report_screen.dart';

/// Preparation phases shown before the native camera PlatformView appears.
enum _PrepPhase { alignHint, countdown, live }

class NativePoseWorkoutScreen extends ConsumerStatefulWidget {
  const NativePoseWorkoutScreen({
    super.key,
    required this.exerciseId,
    this.targetReps = 15,
    this.targetSets = 3,
    this.setWeightsKg = const [],
    this.setReps = const [],
    this.restSeconds = _defaultRestSeconds,
    this.formStrictness = 'standard',
  });

  static const int _defaultRestSeconds = 60;

  static const String viewType = 'bpt/native_pose_camera';
  static const Set<String> supportedExerciseIds = {
    'deadlift',
    'benchpress',
    'squat',
    'barbell-row',
    'pushup',
  };

  final String exerciseId;
  final int targetReps;
  final int targetSets;

  /// 운동 시작 화면에서 정한 세트별 무게. 비어 있으면 운동별 기본 무게를 쓴다.
  final List<int> setWeightsKg;

  /// 세트별 목표 반복 수. 비어 있으면 모든 세트가 [targetReps].
  final List<int> setReps;

  /// 세트 사이 쉬는 시간(초).
  final int restSeconds;

  /// 자세 판정 엄격도: 'strict'(PT 엄격) · 'standard'(표준, 기본) · 'relaxed'(여유).
  /// 네이티브 FormStrictness로 그대로 넘긴다. 모르는 값은 표준으로 처리된다.
  final String formStrictness;

  @override
  ConsumerState<NativePoseWorkoutScreen> createState() =>
      _NativePoseWorkoutScreenState();
}

class _NativePoseWorkoutScreenState
    extends ConsumerState<NativePoseWorkoutScreen> with WidgetsBindingObserver {
  // "카메라를 몸 전체가 보이도록 맞춰주세요" guidance duration before the countdown.
  static const Duration _alignHintDuration = Duration(milliseconds: 1800);

  Timer? _alignTimer;
  Timer? _countdownTimer;
  Timer? _elapsedTimer;
  Timer? _restTimer;
  MethodChannel? _channel;

  _PrepPhase _phase = _PrepPhase.alignHint;
  int _count = 3;

  // Rep/set tracking, driven by the native evaluator updates over the channel.
  int _currentSet = 1;
  int _setStartRep = 0; // native cumulative rep at the start of the current set
  int _latestNativeRep = 0; // most recent native cumulative rep
  bool _setComplete = false;
  bool _workoutComplete = false;
  DateTime? _liveStartedAt;

  // 상단 경과 시간 + "잠깐 쉬기" 일시정지 상태.
  int _elapsedSeconds = 0;
  bool _isPaused = false;

  /// 소리 끄기 버튼. 켜져 있으면 코리 음성을 말하지 않는다.
  bool _voiceMuted = false;

  // 코리 피드백: 네이티브 판정이 `onFeedback` 으로 보낸 대사 키만 보여준다
  // (kori_feedback_lines.dart). 첫 피드백 전에는 운동별 기본 팁을 보여준다.
  String? _feedbackKey;
  ExperimentalCoachingCandidate? _experimentalCandidate;
  final _experimentalInbox = ExperimentalCoachingCandidateInbox();
  int _candidateChannelGeneration = 0;
  MotionObserverProfileBridge? _motionProfileBridge;
  bool _motionProfileReadyRequested = false;
  int _motionProfileBoundary = 0;
  ProviderSubscription<CalibrationResultStore>? _motionProfileSubscription;
  // 실시간 3D 상태 (onPoseUpdate.pose3d). null = 3D 경로 없음.
  NativePose3DStatus? _pose3d;
  // 4단계 Spatial 운동 준비 상태 (STEP 01..04 -> exercising).
  NativeSpatialPrepStatus? _spatialPrep;
  String? _lastPrepVoiceId;

  // 실험용 개인화 준비 자세 (--dart-define=BPT_EXERCISE_SETUP=true 일 때만, 기본 꺼짐). 첫 세트 첫 렙 전까지 패널을 띄운다.
  static const bool _setupEnabled = CalibrationResultStore.enabled;
  NativeSetupStatus? _setupStatus;
  String _setupVariant = 'bodyweight';
  Map<String, double> _setupReference = const {};
  Map<String, double>? _bodyProfile;
  bool _setupDismissed = true;
  int? _feedbackCount;
  int _badCountThisSet = 0;
  final Set<String> _warningKeysThisSet = {};

  /// 운동 전체에서 네이티브 판정이 보낸 경고 키별 횟수 (기록의 feedbackCounts).
  final Map<String, int> _nativeFeedbackCounts = {};

  // 브레이크 타임: 세트 사이 휴식 타이머 + 세트별 기록.
  late int _restTotal = widget.restSeconds;
  late int _restRemaining = widget.restSeconds;
  final List<_SetResult> _setResults = [];
  final Map<int, Map<String, dynamic>> _setMedia = {};
  final String _recordId = newClientRecordId();
  final Map<int, Completer<void>> _setClosures = {};
  bool _finishing = false;

  /// [setNumber] 번째 세트(1부터)에 들 무게.
  int _weightForSetNumber(int setNumber) {
    final weights = widget.setWeightsKg;
    if (setNumber >= 1 && setNumber <= weights.length) {
      return weights[setNumber - 1];
    }
    return ref.read(defaultWeightKgProvider(widget.exerciseId));
  }

  int get _weightForSet => _weightForSetNumber(_currentSet);

  List<int> get _plannedWeights =>
      List.generate(widget.targetSets, (i) => _weightForSetNumber(i + 1));

  /// [setNumber] 번째 세트(1부터)의 목표 반복 수.
  int _repsForSetNumber(int setNumber) {
    final reps = widget.setReps;
    if (setNumber >= 1 && setNumber <= reps.length) return reps[setNumber - 1];
    return widget.targetReps;
  }

  int get _targetRepsThisSet => _repsForSetNumber(_currentSet);

  List<int> get _plannedReps =>
      List.generate(widget.targetSets, (i) => _repsForSetNumber(i + 1));

  int get _totalPlannedReps => _plannedReps.fold(0, (sum, r) => sum + r);

  bool get _isSupportedExercise =>
      NativePoseWorkoutScreen.supportedExerciseIds.contains(widget.exerciseId);
  bool get _isIOS => !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;

  int get _repsThisSet {
    final v = _latestNativeRep - _setStartRep;
    if (v < 0) return 0;
    if (v > _targetRepsThisSet) return _targetRepsThisSet;
    return v;
  }

  @override
  void initState() {
    super.initState();
    // 스쿼트 iOS는 별도 검은 대기 화면 없이 즉시 카메라 STEP 01(운동 공간 설정)로 자연스럽게 진입한다.
    if (widget.exerciseId == 'squat' && _isIOS) {
      _phase = _PrepPhase.live;
      _liveStartedAt = DateTime.now();
      _spatialPrep = const NativeSpatialPrepStatus(
        step: 1,
        active: true,
        progress: 0.08,
        messageKey: 'prep_stand',
        messageKo: '운동할 자리에 가만히 서 있어 줘!',
        messageEn: 'Stand still in your workout spot!',
      );
      _elapsedTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (!mounted) return;
        if (!_isPaused && _spatialPrep?.active != true) {
          setState(() => _elapsedSeconds += 1);
        }
      });
    } else {
      _alignTimer = Timer(_alignHintDuration, _startCountdown);
    }
    if (_setupEnabled) _loadSetup();
    if (MotionObserverProfileBridge.enabled) {
      WidgetsBinding.instance.addObserver(this);
      _motionProfileSubscription = ref.listenManual(
        calibrationResultStoreProvider,
        (_, next) {
          final bridge = _motionProfileBridge;
          if (bridge != null) unawaited(bridge.bind(next));
        },
      );
    }
  }

  // ── 실험용 준비 자세 (BPT_EXERCISE_SETUP) ─────────────────────────────────
  Future<void> _loadSetup() async {
    final store = ref.read(calibrationResultStoreProvider);
    final profile = await store.bodyProfile();
    final reference =
        await store.loadReference(widget.exerciseId, _setupVariant);
    if (!mounted || !store.isCurrent) return;
    setState(() {
      _bodyProfile = profile;
      _setupReference = reference;
    });
    // 카메라 뷰가 먼저 만들어졌으면 기준을 네이티브에 다시 알려 준다.
    _channel?.invokeMethod<void>(NativePoseChannel.setSetupVariant,
        {'variant': _setupVariant, 'reference': reference});
  }

  Map<String, Object> get _setupCreationParams => {
        'exerciseSetup': true,
        'setupVariant': _setupVariant,
        'setupReference': _setupReference,
        if (_bodyProfile != null) 'bodyProfile': _bodyProfile!,
      };

  void _resetSetup() {
    _channel?.invokeMethod<void>(NativePoseChannel.resetSetup);
    _lastPrepVoiceId = null;
    setState(() {
      _setupStatus = null;
      _feedbackKey = null;
      _feedbackCount = null;
      if (widget.exerciseId == 'squat' && _isIOS) {
        _spatialPrep = const NativeSpatialPrepStatus(
          step: 1,
          active: true,
          progress: 0.08,
          messageKey: 'prep_stand',
          messageKo: '운동할 자리에 가만히 서 있어 줘!',
          messageEn: 'Stand still in your workout spot!',
        );
      }
    });
  }

  Future<void> _saveSetupReference() async {
    final snapshot = _setupStatus?.snapshot;
    if (snapshot == null) return;
    final store = ref.read(calibrationResultStoreProvider);
    final saved =
        await store.saveReference(widget.exerciseId, _setupVariant, snapshot);
    if (!mounted || !store.isCurrent || !saved) return;
    setState(() => _setupReference = snapshot);
    _channel?.invokeMethod<void>(NativePoseChannel.setSetupVariant,
        {'variant': _setupVariant, 'reference': snapshot});
  }

  Future<void> _changeSetupVariant(String variant) async {
    final store = ref.read(calibrationResultStoreProvider);
    final reference = await store.loadReference(widget.exerciseId, variant);
    if (!mounted || !store.isCurrent) return;
    setState(() {
      _setupVariant = variant;
      _setupReference = reference;
    });
    _channel?.invokeMethod<void>(NativePoseChannel.setSetupVariant,
        {'variant': variant, 'reference': reference});
  }

  void _startCountdown() {
    if (!mounted) return;
    setState(() {
      _phase = _PrepPhase.countdown;
      _count = 3;
    });
    _countdownTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      if (_count <= 1) {
        timer.cancel();
        setState(() {
          _phase = _PrepPhase.live;
          _liveStartedAt = DateTime.now();
        });
        _elapsedTimer = Timer.periodic(const Duration(seconds: 1), (_) {
          if (!mounted) return;
          if (!_isPaused) setState(() => _elapsedSeconds += 1);
        });
      } else {
        setState(() => _count -= 1);
      }
    });
  }

  void _onPlatformViewCreated(int id) {
    _channel = MethodChannel('${NativePoseWorkoutScreen.viewType}/$id');
    final generation = ++_candidateChannelGeneration;
    if (MotionObserverProfileBridge.enabled) {
      _motionProfileBridge?.dispose();
      final channel = _channel!;
      _motionProfileBridge = MotionObserverProfileBridge(
        invoke: (method, args) => channel.invokeMethod(method, args),
        declaration: MotionProfileDeclaration.fromEnvironment(),
      );
      _motionProfileReadyRequested = false;
    }
    _channel!.setMethodCallHandler(
      (call) => _handleNativeCall(call, generation: generation),
    );
    if (_voiceMuted) _notifyVoiceMuted();
  }

  Future<dynamic> _handleNativeCall(MethodCall call, {int? generation}) async {
    if (call.method == 'onPoseUpdate') {
      if (mounted &&
          (generation == null || generation == _candidateChannelGeneration) &&
          MotionObserverProfileBridge.enabled &&
          !_motionProfileReadyRequested) {
        _motionProfileReadyRequested = true;
        final bridge = _motionProfileBridge;
        if (bridge != null) {
          unawaited(bridge.bind(ref.read(calibrationResultStoreProvider)));
        }
      }
      final args = (call.arguments as Map).cast<String, dynamic>();
      final rep = (args['rep'] as num?)?.toInt() ?? _latestNativeRep;
      final pose3d = NativePose3DStatus.parse(args);
      if (pose3d != null &&
          mounted &&
          (pose3d.state != _pose3d?.state ||
              pose3d.filled != _pose3d?.filled ||
              pose3d.occluded.length != (_pose3d?.occluded.length ?? 0))) {
        setState(() => _pose3d = pose3d);
      }
      if (_setupEnabled) {
        final setup = NativeSetupStatus.parse(args);
        if (setup != null && mounted) setState(() => _setupStatus = setup);
      }
      final spatialPrep = NativeSpatialPrepStatus.parse(args);
      if (spatialPrep != null && mounted) {
        final finishedPrepNow =
            (_spatialPrep?.active == true) && !spatialPrep.active;
        setState(() {
          _spatialPrep = spatialPrep;
          if (finishedPrepNow) {
            _liveStartedAt = DateTime.now();
            _setStartRep = rep;
            _feedbackKey = null;
            _feedbackCount = null;
          }
        });
        final vid = spatialPrep.voiceId;
        if (vid != null &&
            vid != _lastPrepVoiceId &&
            !_voiceMuted &&
            !_isPaused) {
          _lastPrepVoiceId = vid;
          final msg = spatialPrep.message(isKo: _isKo);
          if (msg.isNotEmpty) {
            KoriVoiceService.speak(msg, isKo: _isKo, interrupt: false);
          }
        }
      }
      _onNativeUpdate(rep);
    } else if (call.method ==
        NativePoseChannel.onExperimentalCoachingCandidate) {
      if (generation != null && generation != _candidateChannelGeneration) {
        return {'presented': false};
      }
      if (!_experimentalInbox.accept(call.arguments,
          active:
              mounted && !_isPaused && !_setComplete && !_workoutComplete)) {
        return {'presented': false};
      }
      final candidate = _experimentalInbox.current!;
      setState(() => _experimentalCandidate = candidate);
      Future<void>.delayed(const Duration(seconds: 3), () {
        if (mounted &&
            _experimentalCandidate?.proposalId == candidate.proposalId) {
          _experimentalInbox.clear();
          setState(() => _experimentalCandidate = null);
        }
      });
      return {
        'presented': true,
        'proposalId': candidate.proposalId,
        'tts': false
      };
    } else if (call.method == 'onExperimentalCoachingCandidateClear') {
      if (generation != null && generation != _candidateChannelGeneration) {
        return {'cleared': false};
      }
      final cleared = _experimentalInbox.expire(call.arguments);
      if (cleared && mounted) setState(() => _experimentalCandidate = null);
      return {'cleared': cleared, 'tts': false};
    } else if (call.method == NativePoseChannel.onSetEnd) {
      _experimentalInbox.clear();
      if (mounted) setState(() => _experimentalCandidate = null);
      final args = (call.arguments as Map).cast<String, dynamic>();
      final index = (args['setIndex'] as num).toInt();
      if (mounted) setState(() => _setMedia[index] = args);
      unawaited(ref
          .read(deepAnalysisQueueProvider.notifier)
          .enqueueSet(args, widget.exerciseId, recordId: _recordId));
      final pending = _setClosures[index];
      if (pending != null && !pending.isCompleted) pending.complete();
    } else if (call.method == NativePoseChannel.onFeedback) {
      // { key: 'squat_shallow', n?: 3, scope: 'rep'|'set' } — key는 kori_feedback_lines.dart 목록 기준.
      final feedback = NativeFeedback.parse(call.arguments);
      if (feedback == null) return null;
      if (feedback.isSetScope) {
        _onNativeSetSummary(feedback.key, feedback.n);
      } else {
        _onNativeFeedback(feedback.key, feedback.n);
      }
    }
    return null;
  }

  void _onNativeFeedback(String key, int? count) {
    final line = koriFeedbackLines[key];
    if (!mounted || _isPaused || line == null) return;
    if (_setComplete || _workoutComplete) return;
    setState(() {
      _feedbackKey = key;
      _feedbackCount = count;
      if (line.kind == KoriFeedbackKind.warning) {
        _badCountThisSet += 1;
        _warningKeysThisSet.add(key);
        // {n}이 있는 세트 요약형 경고는 해당 렙 수만큼, 나머지는 1회로 센다.
        _nativeFeedbackCounts.update(key, (c) => c + (count ?? 1),
            ifAbsent: () => count ?? 1);
      }
    });
    _speakFeedback();
  }

  /// 세트 끝 요약 경고(scope "set", n = 세트 안 렙 수). 세트 요약 음성과 겹치지 않게
  /// 말풍선·음성 없이 운동 기록의 경고 횟수에만 더한다.
  void _onNativeSetSummary(String key, int? count) {
    if (!mounted || koriFeedbackLines[key]?.kind != KoriFeedbackKind.warning) {
      return;
    }
    _nativeFeedbackCounts.update(key, (c) => c + (count ?? 1),
        ifAbsent: () => count ?? 1);
  }

  /// 세트 경계를 네이티브에 알린다(세트 요약 경고, 세트별 기록, 3D 마지막 프레임 판정).
  void _notifySet(String method) {
    if (method == NativePoseChannel.endSet && _channel != null) {
      _setClosures.putIfAbsent(_currentSet, Completer<void>.new);
    }
    final bridge = _motionProfileBridge;
    final store = MotionObserverProfileBridge.enabled ? ref.read(calibrationResultStoreProvider) : null;
    final channelGeneration = _candidateChannelGeneration;
    final set = _currentSet;
    final boundary = ++_motionProfileBoundary;
    if (method == NativePoseChannel.endSet) bridge?.cancelPendingStart();
    final sent = _channel?.invokeMethod(method, {'setIndex': set});
    if (method == NativePoseChannel.startSet && bridge != null && store != null) {
      unawaited(bridge.bindAfterStart(sent, store, stillCurrent: () =>
          mounted && identical(bridge, _motionProfileBridge) &&
          channelGeneration == _candidateChannelGeneration && boundary == _motionProfileBoundary &&
          set == _currentSet && !_setComplete && !_workoutComplete));
    }
  }

  void _toggleVoiceMuted() {
    setState(() => _voiceMuted = !_voiceMuted);
    if (_voiceMuted) KoriVoiceService.stop();
    _notifyVoiceMuted();
  }

  /// 네이티브 운동 음성에도 음소거 상태를 알린다.
  void _notifyVoiceMuted() {
    _channel
        ?.invokeMethod(NativePoseChannel.setVoiceMuted, {'muted': _voiceMuted});
  }

  bool get _isKo => ref.read(appStringsProvider).locale == 'ko';

  /// 지금 말풍선에 뜬 코리 대사를 코리 목소리로 말한다. 자세 경고만 말하던 것을
  /// 끊고, 칭찬·안내는 말하는 중이면 건너뛴다 (렙이 빨리 이어질 때 끊김 방지).
  void _speakFeedback() {
    if (_voiceMuted) return;
    final line = koriFeedbackLines[_feedbackKey];
    if (line == null) return;
    final isKo = _isKo;
    KoriVoiceService.speak(line.render(isKo: isKo, n: _feedbackCount),
        isKo: isKo, interrupt: line.kind == KoriFeedbackKind.warning);
  }

  /// 방금 끝낸 세트의 완료/기록 경고 코멘트. 경고 키0개는 자세 정상의 증거가 아니다.
  void _speakSetSummary() {
    if (_voiceMuted) return;
    final result = _setResults.last;
    final line = result.fixCount == 0
        ? koriFeedbackLines['praise_clean_set']!
        : koriFeedbackLines['set_summary']!;
    final isKo = _isKo;
    KoriVoiceService.speak(
        line.render(isKo: isKo, reps: result.reps, k: result.fixCount),
        isKo: isKo);
  }

  // TODO(temp): 시뮬레이터에서는 카메라가 없어 반복 수가 안 들어오므로,
  // 네이티브 카메라가 보내는 반복 수 이벤트를 대신 흉내 내는 테스트용 동작.
  void _debugAddRep() => _onNativeUpdate(_latestNativeRep + 1);

  void _debugFinishSet() => _onNativeUpdate(_setStartRep + _targetRepsThisSet);

  void _onNativeUpdate(int rep) {
    if (!mounted || _isPaused) return;
    final setCompleteBefore = _setComplete;
    final setEndedBefore = _setComplete || _workoutComplete;
    setState(() {
      _latestNativeRep = rep;
      // Don't advance set state while a set-complete / done prompt is showing;
      // reps performed during the rest period are discarded on "next set".
      if (_setComplete || _workoutComplete) return;
      if (rep - _setStartRep >= _targetRepsThisSet) {
        _setResults.add(
          _SetResult(
            reps: _targetRepsThisSet,
            weightKg: _weightForSet,
            badCount: _badCountThisSet,
            fixCount: _warningKeysThisSet.length,
          ),
        );
        if (_currentSet < widget.targetSets) {
          _setComplete = true;
          _startRestTimer();
        } else {
          _workoutComplete = true;
        }
      }
    });
    if (!setEndedBefore && (_setComplete || _workoutComplete)) {
      _notifySet(NativePoseChannel.endSet);
    }
    if (_setComplete && !setCompleteBefore) _speakSetSummary();
  }

  void _togglePause() {
    _experimentalInbox.clear();
    setState(() {
      _isPaused = !_isPaused;
      _experimentalCandidate = null;
    });
  }

  void _startRestTimer() {
    _restTimer?.cancel();
    _restTotal = widget.restSeconds;
    _restRemaining = widget.restSeconds;
    _restTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      if (_restRemaining <= 0) {
        timer.cancel();
        return;
      }
      setState(() => _restRemaining -= 1);
    });
  }

  void _adjustRest(int deltaSeconds) {
    setState(() {
      _restTotal = (_restTotal + deltaSeconds)
          .clamp(15, math.max(300, widget.restSeconds));
      _restRemaining = (_restRemaining + deltaSeconds).clamp(0, _restTotal);
    });
  }

  void _skipRest() {
    _restTimer?.cancel();
    _startNextSet();
  }

  void _startNextSet() {
    _restTimer?.cancel();
    setState(() {
      _currentSet += 1;
      _setStartRep = _latestNativeRep; // snapshot: discard rest-period reps
      _setComplete = false;
      _badCountThisSet = 0;
      _warningKeysThisSet.clear();
      _feedbackKey = null;
      _feedbackCount = null;
    });
    _notifySet(NativePoseChannel.startSet);
  }

  /// "끝내기"를 실수로 눌렀을 수 있으니 한 번 더 확인한다. 모달이 떠 있는 동안은
  /// 일시정지해서 반복 수가 세지지 않게 하고, 닫으면 원래 상태로 돌려놓는다.
  Future<void> _confirmEnd() async {
    final wasPaused = _isPaused;
    if (!wasPaused) setState(() => _isPaused = true);

    final doneReps =
        _setResults.fold<int>(0, (sum, r) => sum + r.reps) + _repsThisSet;
    final isKo = ref.read(appStringsProvider).locale == 'ko';
    final confirmed = await showDialog<bool>(
      context: context,
      barrierColor: Colors.black.withValues(alpha: 0.7),
      builder: (_) => _EndConfirmDialog(isKo: isKo, doneReps: doneReps),
    );
    if (!mounted) return;

    if (confirmed == true) {
      _finishWorkout();
    } else if (!wasPaused) {
      setState(() => _isPaused = false);
    }
  }

  Future<void> _finishWorkout() async {
    if (!mounted || _finishing) return;
    _finishing = true;
    if (!_setComplete && !_workoutComplete) {
      _notifySet(NativePoseChannel.endSet);
    }
    // AVAssetWriter가 파일을 닫은 뒤 결과 화면으로 이동한다.
    try {
      await Future.wait(_setClosures.values.map((c) => c.future))
          .timeout(const Duration(seconds: 8));
    } on TimeoutException {
      // 원래 운동 기록은 영상 저장 실패와 무관하게 남긴다.
    }
    if (!mounted) return;

    // 실제로 수행한 세트만 모은다. 끝난 세트 + 진행 중이던 세트(1회 이상 했을 때).
    // 쉬는 시간/완료 화면에서는 방금 끝낸 세트가 이미 _setResults 에 들어 있다.
    final performedSets = [
      ..._setResults,
      if (!_setComplete && !_workoutComplete && _repsThisSet > 0)
        _SetResult(
          reps: _repsThisSet,
          weightKg: _weightForSet,
          badCount: _badCountThisSet,
          fixCount: _warningKeysThisSet.length,
        ),
    ];
    final totalReps = performedSets.fold<int>(0, (sum, r) => sum + r.reps);

    // 한 회도 안 하고 끝내면 기록을 남기지 않고 운동 선택 화면으로 돌아간다.
    if (totalReps == 0) {
      final isKo = ref.read(appStringsProvider).locale == 'ko';
      showAppToast(
        context,
        isKo
            ? '수행한 횟수가 없어서 기록을 저장하지 않았어.'
            : 'No reps completed, so nothing was saved.',
      );
      context.go(RouteConstants.exerciseSelection);
      return;
    }

    final exercise = findExercise(widget.exerciseId);
    final elapsedSeconds = _elapsedSeconds > 0
        ? _elapsedSeconds
        : (_liveStartedAt == null
            ? 0
            : DateTime.now().difference(_liveStartedAt!).inSeconds);

    final totalBad = performedSets.fold<int>(0, (sum, r) => sum + r.badCount);

    // 결과 화면부터는 세로. (가로 운동은 아래에 남는 가이드 화면이 가로로 걸어 둠)
    if (isLandscapeWorkout(widget.exerciseId)) lockPortrait();
    context.pushReplacement(
      RouteConstants.workoutResult,
      extra: {
        'exerciseId': widget.exerciseId,
        'exerciseName': exercise.name,
        'exerciseNameKr': exercise.nameKr,
        'totalReps': totalReps,
        // Required legacy wire fields cannot encode unknown: 0/0 are explicit placeholders.
        'correctReps': 0,
        'incorrectReps': 0,
        'poseMetricsSummary': WorkoutEvidence.nativeSummary(
          completedReps: totalReps,
          recordedWarningEvents: totalBad,
          sets: performedSets
              .map((r) => <String, dynamic>{
                    'reps': r.reps,
                    'weightKg': r.weightKg,
                    'badCount': r.badCount,
                  })
              .toList(),
        ),
        'elapsedSeconds': elapsedSeconds,
        'postureScore': null,
        'feedbackHistory': null,
        'feedbackCounts': Map<String, int>.of(_nativeFeedbackCounts),
        'targetReps': _totalPlannedReps,
        // Keep the planned goal separate; actual performed sets live in workoutEvidence/totalSets.
        'targetSets': widget.targetSets,
        'clientRecordId': _recordId,
        'setResults': performedSets.indexed
            .map((entry) => {
                  ...?_setMedia[entry.$1 + 1],
                  'reps': entry.$2.reps,
                  'weightKg': entry.$2.weightKg,
                  'badCount': entry.$2.badCount,
                })
            .toList(),
      },
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && MotionObserverProfileBridge.enabled && mounted) {
      // Wait for a genuine new native update after foreground before rebinding.
      // Tracker/person switches intentionally stay cleared until a new set or owner bind.
      _motionProfileReadyRequested = false;
    }
  }

  @override
  void dispose() {
    if (MotionObserverProfileBridge.enabled) { WidgetsBinding.instance.removeObserver(this); }
    _motionProfileSubscription?.close();
    _motionProfileBridge?.dispose();
    _alignTimer?.cancel();
    _countdownTimer?.cancel();
    _elapsedTimer?.cancel();
    _restTimer?.cancel();
    _channel?.setMethodCallHandler(null);
    KoriVoiceService.stop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_setupEnabled) {
      ref.listen(authSessionIdentityProvider, (previous, next) {
        if (previous == next || !mounted) return;
        // Dispose the camera's creation-time body dimensions as well as Dart UI.
        // An account switch must not retain another account's native setup view.
        _bodyProfile = null;
        _setupReference = const {};
        context.go(RouteConstants.home);
      });
    }
    final s = ref.watch(appStringsProvider);
    final isKo = s.locale == 'ko';
    final exercise = findExercise(widget.exerciseId);
    final exName = isKo ? exercise.nameKr : exercise.name;

    // 실시간 트래킹 중에는 뒤로가기 대신 "끝내기" 버튼으로만 나가도록 숨긴다.
    final isLiveTracking =
        _phase == _PrepPhase.live && !_setComplete && !_workoutComplete;

    // 운동 완료 화면에서는 뒤로가기(버튼·스와이프)를 막고 "결과 보러 가기"로만 나간다.
    return PopScope(
      canPop: !_workoutComplete,
      child: Scaffold(
        backgroundColor: Colors.black,
        body: Stack(
          children: [
            Positioned.fill(child: _buildBody(context, exName, isKo)),
            if (!_isPaused &&
                !_setComplete &&
                !_workoutComplete &&
                _experimentalCandidate != null)
              Positioned(
                  top: 80,
                  left: 16,
                  right: 16,
                  child: ExperimentalCoachingCandidateBanner(
                      candidate: _experimentalCandidate!, isKo: isKo)),
            if (!isLiveTracking && !_setComplete && !_workoutComplete)
              Positioned.fill(
                child: SafeArea(
                  child: Align(
                    alignment: Alignment.topLeft,
                    child: Padding(
                      padding: const EdgeInsets.only(left: 8, top: 4),
                      child: Material(
                        color: Colors.transparent,
                        child: InkWell(
                          borderRadius: BorderRadius.circular(24),
                          onTap: () => Navigator.of(context).maybePop(),
                          child: Container(
                            width: 44,
                            height: 44,
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.45),
                              shape: BoxShape.circle,
                            ),
                            child: const Icon(
                              Icons.arrow_back_ios_rounded,
                              color: Colors.white,
                              size: 20,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildBody(
    BuildContext context,
    String exerciseName,
    bool isKo,
  ) {
    // Don't create the native UiKitView until the countdown has completed.
    if (_phase != _PrepPhase.live) {
      return _PrepOverlay(
        phase: _phase,
        count: _count,
        exerciseName: exerciseName,
      );
    }

    return Stack(
      fit: StackFit.expand,
      children: [
        // 네이티브 카메라는 iOS + 지원 운동에서만 띄운다. 그 외에는 검은 배경으로
        // 두고 나머지 운동 흐름(HUD·휴식·완료)은 그대로 진행한다.
        if (_isSupportedExercise && _isIOS)
          UiKitView(
            viewType: NativePoseWorkoutScreen.viewType,
            creationParams: {
              'exerciseId': widget.exerciseId,
              if (_setupEnabled) ..._setupCreationParams,
              // 실험용 푸시업 손목 바닥 고정 (--dart-define=BPT_WRIST_ANCHOR=true 일 때만, 기본 꺼짐)
              if (const bool.fromEnvironment('BPT_WRIST_ANCHOR'))
                'wristAnchor': true,
              'formStrictness': widget.formStrictness,
            },
            creationParamsCodec: const StandardMessageCodec(),
            onPlatformViewCreated: _onPlatformViewCreated,
          )
        else
          const ColoredBox(color: Colors.black),
        if (!_setComplete && !_workoutComplete)
          Positioned.fill(
            child: SafeArea(
              child: _LiveHud(
                isKo: isKo,
                exerciseId: widget.exerciseId,
                exerciseName: exerciseName,
                elapsedSeconds: _elapsedSeconds,
                reps: _repsThisSet,
                targetReps: _targetRepsThisSet,
                currentSet: _currentSet,
                totalSets: widget.targetSets,
                feedbackKey: _feedbackKey,
                feedbackCount: _feedbackCount,
                isPaused: _isPaused,
                onTogglePause: _togglePause,
                onEnd: _confirmEnd,
                onRecalibrate: _resetSetup,
                voiceMuted: _voiceMuted,
                onToggleVoice: _toggleVoiceMuted,
                spatialPrep: _spatialPrep,
              ),
            ),
          ),
        if (_setupEnabled &&
            !_setupDismissed &&
            _currentSet == 1 &&
            _latestNativeRep == 0 &&
            !_setComplete &&
            !_workoutComplete)
          Positioned(
            left: 12,
            right: 12,
            top: 150,
            child: SafeArea(
              child: ExerciseSetupPanel(
                isKo: isKo,
                exerciseId: widget.exerciseId,
                exerciseName: exerciseName,
                status: _setupStatus,
                variant: _setupVariant,
                bodyProfile: _bodyProfile,
                hasReference: _setupReference.isNotEmpty,
                onVariantChanged: _changeSetupVariant,
                onReset: _resetSetup,
                onSaveReference: _saveSetupReference,
                onDismiss: () => setState(() => _setupDismissed = true),
              ),
            ),
          ),
        if (!_setComplete &&
            !_workoutComplete &&
            _spatialPrep?.active != true &&
            _pose3d?.message(isKo: isKo) != null)
          Positioned(
            left: 16,
            right: 16,
            top: 96,
            child: SafeArea(
              child: _Pose3DBanner(text: _pose3d!.message(isKo: isKo)!),
            ),
          ),
        // TODO(temp): 디버그 빌드에서만 보이는 테스트 버튼. 실제 기기 카메라
        // 연동 검증이 끝나면 제거할 것.
        if (kDebugMode && !_setComplete && !_workoutComplete)
          Positioned(
            // 가로 화면에서는 다이내믹 아일랜드가 옆 가장자리 가운데에 있어서,
            // 그 위에 놓이면 눌리지 않는다. 안전 영역 안쪽에 둔다.
            right: 16 + MediaQuery.paddingOf(context).right,
            top: 0,
            bottom: 0,
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  _DebugButton(label: '+1회 (테스트용)', onTap: _debugAddRep),
                  const SizedBox(height: 10),
                  _DebugButton(label: '세트 채우기 (테스트용)', onTap: _debugFinishSet),
                ],
              ),
            ),
          ),
        if (_setComplete)
          Positioned.fill(
            child: _BreakTimeOverlay(
              isKo: isKo,
              exerciseName: exerciseName,
              completedSet: _currentSet,
              totalSets: widget.targetSets,
              restRemaining: _restRemaining,
              restTotal: _restTotal,
              setResults: _setResults,
              plannedReps: _plannedReps,
              plannedWeightsKg: _plannedWeights,
              onAdjustRest: _adjustRest,
              onSkipRest: _skipRest,
              onNext: _startNextSet,
            ),
          ),
        if (_workoutComplete)
          _WorkoutCompleteOverlay(
            totalSets: widget.targetSets,
            isKo: isKo,
            onFinish: _finishWorkout,
          ),
        if ((_setComplete || _workoutComplete) &&
            _setMedia[_currentSet] != null)
          Positioned(
            top: MediaQuery.paddingOf(context).top + 8,
            right: 20,
            child: DeepAnalysisStatus(
                sessionId: (_setMedia[_currentSet]!['deepAnalysis']
                    as Map?)?['sessionId'] as String?),
          ),
      ],
    );
  }
}

class _DebugButton extends StatelessWidget {
  const _DebugButton({required this.label, required this.onTap});
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.6),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: AppColors.red, width: 1.5),
        ),
        child: Text(
          label,
          style: const TextStyle(
            color: AppColors.red,
            fontSize: 12,
            fontWeight: FontWeight.w800,
          ),
        ),
      ),
    );
  }
}

/// Full-screen preparation UI shown before the native camera appears.
class _PrepOverlay extends StatelessWidget {
  const _PrepOverlay({
    required this.phase,
    required this.count,
    required this.exerciseName,
  });

  final _PrepPhase phase;
  final int count;
  final String exerciseName;

  @override
  Widget build(BuildContext context) {
    final isCountdown = phase == _PrepPhase.countdown;

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              exerciseName,
              style: const TextStyle(
                color: AppColors.green,
                fontSize: 16,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 28),
            if (isCountdown) ...[
              const Text(
                '자, 준비하자!',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 20,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 28),
              Container(
                width: 128,
                height: 128,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: AppColors.green.withValues(alpha: 0.14),
                  border: Border.all(color: AppColors.green, width: 3),
                ),
                child: Text(
                  '$count',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 64,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
            ] else ...[
              Image.asset(
                'assets/images/character/advice.png',
                width: 110,
                height: 110,
              ),
              const SizedBox(height: 24),
              const Text(
                '몸 전체가 잘 보이게 카메라 맞춰줘!',
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 19,
                  fontWeight: FontWeight.w800,
                  height: 1.4,
                ),
              ),
              const SizedBox(height: 24),
              const SizedBox(
                width: 26,
                height: 26,
                child: CircularProgressIndicator(
                  strokeWidth: 2.4,
                  valueColor: AlwaysStoppedAnimation<Color>(AppColors.green),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// 실시간 트래킹 화면 HUD: 상단 바(운동명·경과시간) + REPS/SET 카드 +
/// 코리 피드백 말풍선 + 세트 진행 바 + 하단 액션 버튼.
class _LiveHud extends StatelessWidget {
  const _LiveHud({
    required this.isKo,
    required this.exerciseId,
    required this.exerciseName,
    required this.elapsedSeconds,
    required this.reps,
    required this.targetReps,
    required this.currentSet,
    required this.totalSets,
    required this.feedbackKey,
    required this.feedbackCount,
    required this.isPaused,
    required this.onTogglePause,
    required this.onEnd,
    required this.onRecalibrate,
    required this.voiceMuted,
    required this.onToggleVoice,
    this.spatialPrep,
  });

  final bool isKo;
  final String exerciseId;
  final String exerciseName;
  final int elapsedSeconds;
  final int reps;
  final int targetReps;
  final int currentSet;
  final int totalSets;

  /// null이면 첫 피드백 전 기본 팁.
  final String? feedbackKey;
  final int? feedbackCount;
  final bool isPaused;
  final VoidCallback onTogglePause;
  final VoidCallback onEnd;
  final VoidCallback onRecalibrate;
  final bool voiceMuted;
  final VoidCallback onToggleVoice;
  final NativeSpatialPrepStatus? spatialPrep;

  bool get _isPrepActive => spatialPrep != null && spatialPrep!.active;

  String get _elapsedLabel {
    final m = (elapsedSeconds ~/ 60).toString().padLeft(2, '0');
    final sec = (elapsedSeconds % 60).toString().padLeft(2, '0');
    return '$m:$sec';
  }

  /// 가로 화면 위쪽 박스(운동명·시간, 소리, REPS)가 같이 쓰는 모서리 둥글기.
  static const double _landscapeRadius = 16;

  Widget _nameTimePill({double radius = 20}) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: AppColors.grey,
        borderRadius: BorderRadius.circular(radius),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(
              color: _isPrepActive ? AppColors.green : AppColors.red,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 8),
          Text(
            exerciseName,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 15,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(width: 8),
          Text(
            _elapsedLabel,
            style: TextStyle(
              color: Colors.white.withValues(alpha: 0.45),
              fontSize: 14,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }

  Widget _repsCard({bool horizontal = false}) => _StatCard(
        radius: horizontal ? _landscapeRadius : 18,
        label: 'REPS',
        value: '$reps',
        suffix: isKo ? '/ $targetReps회' : '/ $targetReps',
        filled: false,
        horizontal: horizontal,
      );

  Widget _setCard() => _StatCard(
        label: 'SET',
        value: '$currentSet',
        suffix: isKo ? '/ $totalSets세트' : '/ $totalSets',
        filled: true,
      );

  Widget _feedbackRow() => _KoriFeedbackRow(
        isKo: isKo,
        exerciseId: exerciseId,
        feedbackKey: feedbackKey,
        feedbackCount: feedbackCount,
        spatialPrep: _isPrepActive ? spatialPrep : null,
      );

  Widget _actionButtons() => Row(
        children: [
          Expanded(child: _EndButton(isKo: isKo, onTap: onEnd)),
          const SizedBox(width: 8),
          Expanded(
            child: _PauseButton(
              isKo: isKo,
              isPaused: isPaused,
              onTap: onTogglePause,
            ),
          ),
        ],
      );

  @override
  Widget build(BuildContext context) {
    if (MediaQuery.orientationOf(context) == Orientation.landscape) {
      return _buildLandscape();
    }
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              _nameTimePill(),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _SoundToggleButton(muted: voiceMuted, onTap: onToggleVoice),
                  const SizedBox(width: 6),
                  if (_isPrepActive)
                    _TopIconActionButton(
                      icon: Icons.refresh_rounded,
                      backgroundColor: AppColors.grey,
                      iconColor: Colors.white,
                      onTap: onRecalibrate,
                    )
                  else
                    _TopIconActionButton(
                      icon: isPaused
                          ? Icons.play_arrow_rounded
                          : Icons.pause_rounded,
                      backgroundColor:
                          isPaused ? AppColors.green : AppColors.pink,
                      iconColor: AppColors.black,
                      onTap: onTogglePause,
                    ),
                  const SizedBox(width: 6),
                  _TopIconActionButton(
                    icon: Icons.stop_rounded,
                    backgroundColor: AppColors.grey,
                    iconColor: Colors.white,
                    onTap: onEnd,
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        AnimatedSwitcher(
          duration: const Duration(milliseconds: 280),
          switchInCurve: Curves.easeOut,
          switchOutCurve: Curves.easeOut,
          child: _isPrepActive
              ? Opacity(
                  key: const ValueKey('prep_4bar'),
                  opacity: spatialPrep!.fadeOutAlpha.clamp(0.0, 1.0),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: _SpatialPrepProgressBar(
                      step: spatialPrep!.step,
                      progress: spatialPrep!.progress,
                    ),
                  ),
                )
              : Padding(
                  key: const ValueKey('workout_counters'),
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _repsCard(),
                      const Spacer(),
                      _setCard(),
                    ],
                  ),
                ),
        ),
        const Spacer(),
        Padding(
          padding: EdgeInsets.fromLTRB(16, 0, 16, _isPrepActive ? 8 : 6),
          child: _feedbackRow(),
        ),
        if (!_isPrepActive)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: _SetProgressBar(currentSet: currentSet, totalSets: totalSets),
          ),
      ],
    );
  }

  /// 가로 화면: 가운데(몸)는 비우고 네 모서리에 나눠 둔다.
  /// 왼쪽 위 운동명·시간·소리와 그 아래 가로로 긴 REPS, 오른쪽 위 SET,
  /// 왼쪽 아래 코리, 오른쪽 아래 진행 바·버튼.
  Widget _buildLandscape() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
      child: Column(
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      _nameTimePill(radius: _landscapeRadius),
                      const SizedBox(width: 8),
                      _SoundToggleButton(
                          muted: voiceMuted,
                          onTap: onToggleVoice,
                          radius: _landscapeRadius),
                    ],
                  ),
                  const SizedBox(height: 8),
                  _repsCard(horizontal: true),
                ],
              ),
              const Spacer(),
              _setCard(),
            ],
          ),
          const Spacer(),
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Expanded(child: _feedbackRow()),
              const SizedBox(width: 16),
              SizedBox(
                width: 280,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _SetProgressBar(
                        currentSet: currentSet, totalSets: totalSets),
                    const SizedBox(height: 10),
                    _actionButtons(),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _StatCard extends StatelessWidget {
  const _StatCard({
    required this.label,
    required this.value,
    required this.suffix,
    required this.filled,
    this.horizontal = false,
    this.radius = 18,
  });

  final String label;
  final String value;
  final String suffix;
  final bool filled;

  /// 가로로 긴 카드 (가로 화면의 REPS): 라벨 · 숫자 · 목표를 한 줄로.
  final bool horizontal;
  final double radius;

  /// 굵은 숫자. w900는 폰트가 지원하는 최대 굵기라, 안쪽을 살짝 두껍게
  /// 덧그려서(faux bold) 실제로 더 두꺼워 보이게 만든다.
  Widget _boldValue(Color fg, double fontSize) {
    return Stack(
      children: [
        Text(
          value,
          style: TextStyle(
            fontSize: fontSize,
            fontWeight: FontWeight.w900,
            height: 1,
            foreground: Paint()
              ..style = PaintingStyle.stroke
              ..strokeWidth = 1.6
              ..color = fg,
          ),
        ),
        Text(
          value,
          style: TextStyle(
            color: fg,
            fontSize: fontSize,
            fontWeight: FontWeight.w900,
            height: 1,
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final fg = filled ? AppColors.black : Colors.white;
    if (horizontal) {
      return Container(
        height: 56,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: filled ? AppColors.green : AppColors.grey,
          borderRadius: BorderRadius.circular(radius),
        ),
        // 라벨과 목표는 큰 숫자의 아래쪽 글자선에 맞춘다.
        child: Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic,
          children: [
            Text(
              label,
              style: TextStyle(
                color: fg.withValues(alpha: filled ? 0.6 : 0.5),
                fontSize: 11,
                fontWeight: FontWeight.w800,
                letterSpacing: 0.5,
              ),
            ),
            const SizedBox(width: 12),
            _boldValue(fg, 32),
            const SizedBox(width: 8),
            Text(
              suffix,
              style: TextStyle(
                color: fg.withValues(alpha: filled ? 0.65 : 0.45),
                fontSize: 12,
                fontWeight: FontWeight.w700,
              ),
            ),
          ],
        ),
      );
    }
    return Container(
      width: 68,
      height: 98,
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
      decoration: BoxDecoration(
        color: filled ? AppColors.green : AppColors.grey,
        borderRadius: BorderRadius.circular(18),
      ),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Text(
            label,
            style: TextStyle(
              color: fg.withValues(alpha: filled ? 0.6 : 0.5),
              fontSize: 11,
              fontWeight: FontWeight.w800,
              letterSpacing: 0.5,
            ),
          ),
          FittedBox(
            fit: BoxFit.scaleDown,
            child: _boldValue(fg, 40),
          ),
          Text(
            suffix,
            style: TextStyle(
              color: fg.withValues(alpha: filled ? 0.65 : 0.45),
              fontSize: 12,
              fontWeight: FontWeight.w700,
            ),
          ),
        ],
      ),
    );
  }
}

/// 음소거 토글 버튼: 탭할 때마다 스피커 ↔ 음소거 아이콘으로 바뀐다.
class _SoundToggleButton extends StatelessWidget {
  const _SoundToggleButton(
      {required this.muted, required this.onTap, this.radius = 12});

  final bool muted;
  final VoidCallback onTap;
  final double radius;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 40,
        height: 40,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: AppColors.grey,
          borderRadius: BorderRadius.circular(radius),
        ),
        child: Icon(
          muted ? Icons.volume_off_rounded : Icons.volume_up_rounded,
          color: Colors.white,
          size: 18,
        ),
      ),
    );
  }
}

/// 상단 우측 컴팩트 아이콘 버튼 (소리 버튼과 동일한 크기·모서리로 쉬기/끝내기 배치).
class _TopIconActionButton extends StatelessWidget {
  const _TopIconActionButton({
    required this.icon,
    required this.backgroundColor,
    required this.iconColor,
    required this.onTap,
  });

  final IconData icon;
  final Color backgroundColor;
  final Color iconColor;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 40,
        height: 40,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: backgroundColor,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Icon(icon, color: iconColor, size: 19),
      ),
    );
  }
}

/// 코리 피드백 말풍선. [feedbackKey] 대사를 보여주고, null이면 운동별 기본 팁.
class _KoriFeedbackRow extends StatelessWidget {
  // 첫 피드백 대사가 오기 전 기본 상태에서 운동별로 보여주는 한 줄 주의사항.
  static const Map<String, String> _idleTipsKo = {
    'squat': '무릎이 발끝 방향을 향하게 해줘',
    'benchpress': '가슴까지 천천히 바를 내려줘',
    'deadlift': '허리는 곧게 펴고 내려가',
    'barbell-row': '허리 고정하고 팔꿈치로 당겨줘',
    'pushup': '몸을 일자로 유지하면서 내려가',
  };
  static const Map<String, String> _idleTipsEn = {
    'squat': 'Keep your knees pointed toward your toes',
    'benchpress': 'Lower the bar slowly to your chest',
    'deadlift': 'Keep your back straight as you go down',
    'barbell-row': 'Brace your core and pull with your elbows',
    'pushup': 'Keep your body in a straight line',
  };

  const _KoriFeedbackRow({
    required this.isKo,
    required this.exerciseId,
    required this.feedbackKey,
    required this.feedbackCount,
    this.spatialPrep,
  });
  final bool isKo;
  final String exerciseId;
  final String? feedbackKey;
  final int? feedbackCount;
  final NativeSpatialPrepStatus? spatialPrep;

  @override
  Widget build(BuildContext context) {
    final String characterAsset;
    final Color bubbleColor;
    final Color textColor;
    final String title;
    final String subtitle;

    if (spatialPrep != null &&
        spatialPrep!.active &&
        spatialPrep!.message(isKo: isKo).isNotEmpty) {
      final isReady = spatialPrep!.step == 4 ||
          spatialPrep!.messageKey == 'prep_floor_ok' ||
          spatialPrep!.messageKey == 'prep_heels_ok' ||
          spatialPrep!.messageKey == 'prep_done';
      characterAsset = isReady
          ? 'assets/images/character/cheering.png'
          : 'assets/images/character/advice.png';
      bubbleColor = AppColors.green;
      textColor = AppColors.black;
      final parts = splitKoriLine(spatialPrep!.message(isKo: isKo));
      title = parts.title;
      subtitle = parts.subtitle;
    } else {
      final line = koriFeedbackLines[feedbackKey];
      if (line == null) {
        characterAsset = 'assets/images/character/considering.png';
        bubbleColor = AppColors.purple;
        textColor = AppColors.black;
        title = isKo
            ? (_idleTipsKo[exerciseId] ?? '준비되면 시작해보자!')
            : (_idleTipsEn[exerciseId] ?? "Start whenever you're ready!");
        subtitle = '';
      } else {
        switch (line.kind) {
          case KoriFeedbackKind.praise:
            characterAsset = 'assets/images/character/cheering.png';
            bubbleColor = AppColors.green;
            textColor = AppColors.black;
          case KoriFeedbackKind.warning:
            characterAsset = 'assets/images/character/worrying.png';
            bubbleColor = AppColors.pink;
            textColor = AppColors.black;
          case KoriFeedbackKind.setup:
            characterAsset = 'assets/images/character/considering.png';
            bubbleColor = AppColors.purple;
            textColor = AppColors.black;
        }
        final parts = splitKoriLine(line.render(isKo: isKo, n: feedbackCount));
        title = parts.title;
        subtitle = parts.subtitle;
      }
    }

    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Image.asset(
          characterAsset,
          width: 54,
          height: 54,
        ),
        const SizedBox(width: 6),
        Expanded(
          child: Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(
              color: bubbleColor,
              borderRadius: const BorderRadius.only(
                topLeft: Radius.circular(18),
                topRight: Radius.circular(18),
                bottomRight: Radius.circular(18),
                bottomLeft: Radius.circular(4),
              ),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: textColor,
                    fontSize: 14,
                    fontWeight: FontWeight.w800,
                    height: 1.18,
                  ),
                ),
                if (subtitle.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: textColor.withValues(alpha: 0.78),
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      height: 1.15,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ],
    );
  }
}

/// 상단 4단계 가로형 Progress Bar (신체 분석 화면의 기존 BPT 4-Segment 스타일 재사용).
class _SpatialPrepProgressBar extends StatelessWidget {
  const _SpatialPrepProgressBar({required this.step, required this.progress});
  final int step; // 1..4
  final double progress; // 0..1 within active step

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        for (var i = 0; i < 4; i++) ...[
          if (i > 0) const SizedBox(width: 6),
          Expanded(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(3),
              child: LinearProgressIndicator(
                value: (i + 1) < step
                    ? 1.0
                    : (i + 1) == step
                        ? (step == 4 ? 1.0 : progress.clamp(0.12, 1.0))
                        : 0.0,
                minHeight: 5,
                backgroundColor: Colors.white.withValues(alpha: 0.18),
                valueColor: const AlwaysStoppedAnimation(AppColors.green),
              ),
            ),
          ),
        ],
      ],
    );
  }
}

/// 세트 진행 바: 완료(+진행중) 세트만큼 라임색으로 채워진다.
class _SetProgressBar extends StatelessWidget {
  const _SetProgressBar({required this.currentSet, required this.totalSets});
  final int currentSet;
  final int totalSets;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: List.generate(totalSets, (i) {
        final filled = i < currentSet;
        return Expanded(
          child: Container(
            margin: EdgeInsets.only(right: i == totalSets - 1 ? 0 : 8),
            height: 5,
            decoration: BoxDecoration(
              color: filled
                  ? AppColors.green
                  : Colors.white.withValues(alpha: 0.15),
              borderRadius: BorderRadius.circular(3),
            ),
          ),
        );
      }),
    );
  }
}

class _PauseButton extends StatelessWidget {
  const _PauseButton({
    required this.isKo,
    required this.isPaused,
    required this.onTap,
  });
  final bool isKo;
  final bool isPaused;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        height: 52,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: AppColors.pink,
          borderRadius: BorderRadius.circular(16),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              isPaused ? Icons.play_arrow_rounded : Icons.pause_rounded,
              color: AppColors.black,
              size: 18,
            ),
            const SizedBox(width: 6),
            Text(
              isPaused
                  ? (isKo ? '이어서 하기' : 'Resume')
                  : (isKo ? '잠깐 쉬기' : 'Pause'),
              style: const TextStyle(
                color: AppColors.black,
                fontSize: 14,
                fontWeight: FontWeight.w900,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _EndButton extends StatelessWidget {
  const _EndButton({required this.isKo, required this.onTap});
  final bool isKo;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        height: 52,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.08),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: Colors.white.withValues(alpha: 0.15)),
        ),
        child: Text(
          isKo ? '끝내기' : 'End',
          style: const TextStyle(
            color: Colors.white,
            fontSize: 14,
            fontWeight: FontWeight.w900,
          ),
        ),
      ),
    );
  }
}

/// "끝내기" 확인 모달. 왼쪽에 말하는 코리, 오른쪽에 안내 문구.
class _EndConfirmDialog extends StatelessWidget {
  const _EndConfirmDialog({required this.isKo, required this.doneReps});
  final bool isKo;
  final int doneReps;

  @override
  Widget build(BuildContext context) {
    final title = isKo ? '벌써 끝낼 거야?' : 'Done already?';
    // 한 회도 안 했으면 기록이 저장되지 않는다는 걸 미리 알려준다.
    final message = doneReps == 0
        ? (isKo
            ? '아직 한 회도 안 했어.\n지금 끝내면 기록이 안 남아!'
            : "You haven't done a rep yet.\nNothing will be saved.")
        : (isKo
            ? '지금까지 한 $doneReps회까지만\n기록으로 남길게!'
            : "I'll save the $doneReps reps\nyou've done so far.");

    return Dialog(
      backgroundColor: AppColors.grey,
      insetPadding: const EdgeInsets.symmetric(horizontal: 24),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(28),
        side: const BorderSide(color: Color(0xFF5C5C5C)),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(18, 22, 18, 18),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Image.asset(
                  'assets/images/character/face2.png',
                  width: 76,
                  height: 76,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: const TextStyle(
                          color: AppColors.white,
                          fontSize: 19,
                          fontWeight: FontWeight.w900,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        message,
                        style: TextStyle(
                          color: AppColors.white.withValues(alpha: 0.65),
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          height: 1.4,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 22),
            // 운동 화면 하단 버튼과 같은 배치: 왼쪽 끝내기, 오른쪽 계속하기.
            Row(
              children: [
                Expanded(
                  child: _DialogButton(
                    label: isKo ? '끝내기' : 'End',
                    primary: false,
                    onTap: () => Navigator.of(context).pop(true),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _DialogButton(
                    label: isKo ? '계속하기' : 'Keep going',
                    primary: true,
                    onTap: () => Navigator.of(context).pop(false),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _DialogButton extends StatelessWidget {
  const _DialogButton({
    required this.label,
    required this.primary,
    required this.onTap,
  });
  final String label;
  final bool primary;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        height: 52,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color:
              primary ? AppColors.green : Colors.white.withValues(alpha: 0.08),
          borderRadius: BorderRadius.circular(16),
          border: primary
              ? null
              : Border.all(color: Colors.white.withValues(alpha: 0.15)),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: primary ? AppColors.black : Colors.white,
            fontSize: 15,
            fontWeight: FontWeight.w900,
          ),
        ),
      ),
    );
  }
}

/// 완료된 세트 1개의 기록 (반복 수 / 무게 / 나쁜 피드백 횟수).
class _SetResult {
  const _SetResult({
    required this.reps,
    required this.weightKg,
    required this.badCount,
    required this.fixCount,
  });
  final int reps;
  final int weightKg;

  /// 전달된 경고 이벤트 수. 올바른/잘못된 반복 수가 아니다.
  final int badCount;

  /// 이 세트에서 나온 서로 다른 경고 종류 수 (set_summary 의 {k}).
  final int fixCount;
}

/// 브레이크 타임 화면: 세트 사이 휴식 타이머 + 코리 코멘트 + 세트별 기록.
class _BreakTimeOverlay extends StatelessWidget {
  const _BreakTimeOverlay({
    required this.isKo,
    required this.exerciseName,
    required this.completedSet,
    required this.totalSets,
    required this.restRemaining,
    required this.restTotal,
    required this.setResults,
    required this.plannedReps,
    required this.plannedWeightsKg,
    required this.onAdjustRest,
    required this.onSkipRest,
    required this.onNext,
  });

  final bool isKo;
  final String exerciseName;
  final int completedSet;
  final int totalSets;
  final int restRemaining;
  final int restTotal;
  final List<_SetResult> setResults;
  final List<int> plannedReps;
  final List<int> plannedWeightsKg;
  final ValueChanged<int> onAdjustRest;
  final VoidCallback onSkipRest;
  final VoidCallback onNext;

  Widget _header() {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Text(
          exerciseName,
          style: TextStyle(
            color: Colors.white.withValues(alpha: 0.6),
            fontSize: 14,
            fontWeight: FontWeight.w700,
          ),
        ),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          decoration: BoxDecoration(
            color: AppColors.green,
            borderRadius: BorderRadius.circular(20),
          ),
          child: Text(
            isKo
                ? '$completedSet / $totalSets세트 완료'
                : '$completedSet / $totalSets sets done',
            style: const TextStyle(
              color: AppColors.black,
              fontSize: 13,
              fontWeight: FontWeight.w800,
            ),
          ),
        ),
      ],
    );
  }

  Widget _title() => Text(
        isKo ? '숨 좀 돌리자!' : 'Catch your breath!',
        style: const TextStyle(
          color: Colors.white,
          fontSize: 22,
          fontWeight: FontWeight.w900,
        ),
      );

  Widget _adjustButtons() => Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          _RestAdjustButton(
            label: isKo ? '-15초' : '-15s',
            onTap: () => onAdjustRest(-15),
          ),
          const SizedBox(width: 10),
          _RestAdjustButton(
            label: isKo ? '+15초' : '+15s',
            onTap: () => onAdjustRest(15),
          ),
          const SizedBox(width: 10),
          _RestAdjustButton(
            label: isKo ? '바로 할래' : 'Skip',
            onTap: onSkipRest,
          ),
        ],
      );

  Widget _koriMessage() {
    final lastResult = setResults.isEmpty ? null : setResults.last;
    return _KoriBreakMessage(
      isKo: isKo,
      reps: lastResult?.reps ?? 0,
      fixCount: lastResult?.fixCount ?? 0,
    );
  }

  Widget _soFarCard() => _SoFarCard(
        isKo: isKo,
        results: setResults,
        completedSet: completedSet,
        totalSets: totalSets,
        plannedReps: plannedReps,
        plannedWeightsKg: plannedWeightsKg,
      );

  Widget _nextButton() => GestureDetector(
        onTap: onNext,
        child: Container(
          width: double.infinity,
          height: 56,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: AppColors.green,
            borderRadius: BorderRadius.circular(16),
          ),
          child: Text(
            isKo ? '${completedSet + 1}세트 시작' : 'Start set ${completedSet + 1}',
            style: const TextStyle(
              color: AppColors.black,
              fontSize: 16,
              fontWeight: FontWeight.w900,
            ),
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    if (MediaQuery.orientationOf(context) == Orientation.landscape) {
      return _buildLandscape();
    }
    return Container(
      color: AppColors.black,
      child: SafeArea(
        child: SingleChildScrollView(
          physics: const NeverScrollableScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _header(),
              const SizedBox(height: 20),
              Center(child: _title()),
              const SizedBox(height: 20),
              Center(
                child: _RestRing(
                  isKo: isKo,
                  remaining: restRemaining,
                  total: restTotal,
                ),
              ),
              const SizedBox(height: 20),
              _adjustButtons(),
              const SizedBox(height: 20),
              _koriMessage(),
              const SizedBox(height: 16),
              _soFarCard(),
              const SizedBox(height: 20),
              _nextButton(),
            ],
          ),
        ),
      ),
    );
  }

  /// 가로 화면: 왼쪽에 휴식 타이머, 오른쪽에 코리 한마디·지금까지 기록·다음 세트 버튼.
  Widget _buildLandscape() {
    return Container(
      color: AppColors.black,
      child: SafeArea(
        child: Padding(
          // 가로 화면은 위쪽 안전 영역이 0이라 위 여백을 따로 넉넉히 둔다.
          padding: const EdgeInsets.fromLTRB(20, 28, 20, 12),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                child: Column(
                  children: [
                    _header(),
                    const Spacer(),
                    _title(),
                    const SizedBox(height: 12),
                    // 가로 화면은 높이가 낮아서 타이머를 줄인다.
                    SizedBox(
                      width: 170,
                      height: 170,
                      child: FittedBox(
                        child: _RestRing(
                          isKo: isKo,
                          remaining: restRemaining,
                          total: restTotal,
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    _adjustButtons(),
                    const Spacer(),
                  ],
                ),
              ),
              const SizedBox(width: 20),
              Expanded(
                child: Column(
                  children: [
                    Expanded(
                      child: SingleChildScrollView(
                        child: Column(
                          children: [
                            _koriMessage(),
                            const SizedBox(height: 12),
                            _soFarCard(),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    _nextButton(),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 휴식 시간 원형 타이머. 남은 시간이 줄어들수록 링이 채워지며 애니메이션된다.
class _RestRing extends StatefulWidget {
  const _RestRing({
    required this.isKo,
    required this.remaining,
    required this.total,
  });
  final bool isKo;
  final int remaining;
  final int total;

  @override
  State<_RestRing> createState() => _RestRingState();
}

class _RestRingState extends State<_RestRing>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late Animation<double> _animation;

  double get _progress {
    if (widget.total <= 0) return 1;
    return (1 - widget.remaining / widget.total).clamp(0.0, 1.0);
  }

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 900),
    );
    _animation = AlwaysStoppedAnimation(_progress);
  }

  @override
  void didUpdateWidget(covariant _RestRing oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.remaining != widget.remaining ||
        oldWidget.total != widget.total) {
      _animation = Tween<double>(begin: _animation.value, end: _progress)
          .animate(CurvedAnimation(parent: _controller, curve: Curves.easeOut));
      _controller.forward(from: 0);
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  String get _label {
    final m = (widget.remaining ~/ 60).toString().padLeft(2, '0');
    final s = (widget.remaining % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _animation,
      builder: (context, child) {
        return SizedBox(
          width: 220,
          height: 220,
          child: Stack(
            alignment: Alignment.center,
            children: [
              SizedBox(
                width: 220,
                height: 220,
                child: CircularProgressIndicator(
                  value: _animation.value,
                  strokeWidth: 10,
                  backgroundColor: Colors.white.withValues(alpha: 0.08),
                  valueColor: const AlwaysStoppedAnimation(AppColors.green),
                ),
              ),
              Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Stack(
                    children: [
                      // w900는 폰트가 지원하는 최대 굵기라, 안쪽을 살짝 두껍게
                      // 덧그려서(faux bold) 실제로 더 두꺼워 보이게 만든다.
                      Text(
                        _label,
                        style: TextStyle(
                          fontSize: 48,
                          fontWeight: FontWeight.w900,
                          height: 1,
                          foreground: Paint()
                            ..style = PaintingStyle.stroke
                            ..strokeWidth = 2
                            ..color = Colors.white,
                        ),
                      ),
                      Text(
                        _label,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 48,
                          fontWeight: FontWeight.w900,
                          height: 1,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    widget.isKo ? '남은 휴식' : 'Rest left',
                    style: TextStyle(
                      color: Colors.white.withValues(alpha: 0.5),
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }
}

class _RestAdjustButton extends StatefulWidget {
  const _RestAdjustButton({required this.label, required this.onTap});
  final String label;
  final VoidCallback onTap;

  @override
  State<_RestAdjustButton> createState() => _RestAdjustButtonState();
}

class _RestAdjustButtonState extends State<_RestAdjustButton> {
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    return AnimatedScale(
      scale: _pressed ? 0.92 : 1,
      duration: const Duration(milliseconds: 100),
      curve: Curves.easeOut,
      child: Material(
        color: AppColors.grey,
        borderRadius: BorderRadius.circular(14),
        child: InkWell(
          onTap: widget.onTap,
          onHighlightChanged: (value) => setState(() => _pressed = value),
          borderRadius: BorderRadius.circular(14),
          splashColor: AppColors.green.withValues(alpha: 0.45),
          highlightColor: AppColors.green.withValues(alpha: 0.25),
          child: Container(
            height: 40,
            padding: const EdgeInsets.symmetric(horizontal: 20),
            alignment: Alignment.center,
            child: Text(
              widget.label,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 13,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 방금 끝낸 세트에 대한 코리의 코멘트 (idle 상태와 같은 보라색 말풍선 스타일).
class _KoriBreakMessage extends StatelessWidget {
  const _KoriBreakMessage({
    required this.isKo,
    required this.reps,
    required this.fixCount,
  });
  final bool isKo;
  final int reps;
  final int fixCount;

  @override
  Widget build(BuildContext context) {
    // 전달된 경고 키가 없으면 완료 격려. 판정 범위/가시성이나 자세의 정상 여부를 뜻하지 않는다.
    final line = fixCount == 0
        ? koriFeedbackLines['praise_clean_set']!
        : koriFeedbackLines['set_summary']!;
    final (:title, :subtitle) =
        splitKoriLine(line.render(isKo: isKo, reps: reps, k: fixCount));

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(16, 14, 18, 14),
      decoration: const BoxDecoration(
        color: AppColors.purple,
        borderRadius: BorderRadius.all(Radius.circular(24)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Image.asset(
            'assets/images/character/face2.png',
            width: 64,
            height: 64,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: const TextStyle(
                    color: AppColors.black,
                    fontSize: 15,
                    fontWeight: FontWeight.w800,
                    height: 1.15,
                  ),
                ),
                if (subtitle.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    style: const TextStyle(
                      color: AppColors.black,
                      fontSize: 15,
                      fontWeight: FontWeight.w800,
                      height: 1.15,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

const double _soFarRowHeight = 40;

/// "지금까지" 세트 기록 카드. 최대 3줄만 보이고, 방금 끝낸 세트가 가운데 오도록
/// 자동 스크롤되며, 그 밖의 세트는 카드 안에서 위/아래로 스크롤해 볼 수 있다.
class _SoFarCard extends StatefulWidget {
  const _SoFarCard({
    required this.isKo,
    required this.results,
    required this.completedSet,
    required this.totalSets,
    required this.plannedReps,
    required this.plannedWeightsKg,
  });
  final bool isKo;
  final List<_SetResult> results;
  final int completedSet;
  final int totalSets;
  // 아직 안 한 세트는 계획된 반복 수·무게를 보여준다.
  final List<int> plannedReps;
  final List<int> plannedWeightsKg;

  @override
  State<_SoFarCard> createState() => _SoFarCardState();
}

class _SoFarCardState extends State<_SoFarCard> {
  final _scrollController = ScrollController();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _centerCompleted());
  }

  @override
  void didUpdateWidget(covariant _SoFarCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.completedSet != widget.completedSet) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _centerCompleted());
    }
  }

  void _centerCompleted() {
    if (!_scrollController.hasClients) return;
    final targetIndex = widget.completedSet - 1; // 0-based
    final desired = (targetIndex - 1) * _soFarRowHeight;
    final maxExtent = _scrollController.position.maxScrollExtent;
    _scrollController.animateTo(
      desired.clamp(0.0, maxExtent),
      duration: const Duration(milliseconds: 400),
      curve: Curves.easeOut,
    );
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final visibleRows = widget.totalSets < 3 ? widget.totalSets : 3;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppColors.grey,
        borderRadius: BorderRadius.circular(20),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            widget.isKo ? '지금까지' : 'So far',
            style: const TextStyle(
              color: Colors.white,
              fontSize: 14,
              fontWeight: FontWeight.w800,
            ),
          ),
          const SizedBox(height: 4),
          SizedBox(
            height: _soFarRowHeight * visibleRows,
            child: ListView.builder(
              controller: _scrollController,
              padding: EdgeInsets.zero,
              itemExtent: _soFarRowHeight,
              itemCount: widget.totalSets,
              itemBuilder: (context, index) {
                final setNumber = index + 1;
                final done = setNumber <= widget.completedSet;
                final result = done ? widget.results[index] : null;
                return _SetRow(
                  isKo: widget.isKo,
                  setNumber: setNumber,
                  done: done,
                  reps: result?.reps ??
                      (index < widget.plannedReps.length
                          ? widget.plannedReps[index]
                          : 0),
                  weightKg: result?.weightKg ??
                      (index < widget.plannedWeightsKg.length
                          ? widget.plannedWeightsKg[index]
                          : 0),
                  badCount: result?.badCount ?? 0,
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

class _SetRow extends StatelessWidget {
  const _SetRow({
    required this.isKo,
    required this.setNumber,
    required this.done,
    required this.reps,
    required this.weightKg,
    required this.badCount,
  });
  final bool isKo;
  final int setNumber;
  final bool done;
  final int reps;
  final int weightKg;
  final int badCount;

  @override
  Widget build(BuildContext context) {
    final String? trailingText;
    final Color trailingColor;
    if (!done) {
      trailingText = null;
      trailingColor = Colors.transparent;
    } else if (badCount == 0) {
      trailingText = isKo ? '완료' : 'Completed';
      trailingColor = Colors.white.withValues(alpha: 0.65);
    } else {
      trailingText = isKo ? '교정 $badCount회' : 'Fix x$badCount';
      trailingColor = AppColors.pink;
    }

    return SizedBox(
      height: _soFarRowHeight,
      child: Row(
        children: [
          Container(
            width: 24,
            height: 24,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: done
                  ? Colors.white.withValues(alpha: 0.16)
                  : Colors.white.withValues(alpha: 0.1),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Text(
              '$setNumber',
              style: TextStyle(
                color:
                    done ? Colors.white : Colors.white.withValues(alpha: 0.4),
                fontWeight: FontWeight.w800,
                fontSize: 12,
              ),
            ),
          ),
          const SizedBox(width: 12),
          Text(
            isKo
                ? '$reps회 · ${weightKg}kg${done ? '' : ' 예정'}'
                : '$reps reps · ${weightKg}kg${done ? '' : ' upcoming'}',
            style: TextStyle(
              color: done ? Colors.white : Colors.white.withValues(alpha: 0.35),
              fontSize: 14,
              fontWeight: FontWeight.w600,
            ),
          ),
          const Spacer(),
          if (trailingText != null)
            Text(
              trailingText,
              style: TextStyle(
                color: trailingColor,
                fontSize: 13,
                fontWeight: FontWeight.w800,
              ),
            ),
        ],
      ),
    );
  }
}

/// Final overlay shown after the last set is finished.
/// 코리가 튀어나오며 등장하고, 위쪽에서 폭죽 조각이 터진다.
class _WorkoutCompleteOverlay extends StatefulWidget {
  const _WorkoutCompleteOverlay({
    required this.totalSets,
    required this.isKo,
    required this.onFinish,
  });

  final int totalSets;
  final bool isKo;
  final VoidCallback onFinish;

  @override
  State<_WorkoutCompleteOverlay> createState() =>
      _WorkoutCompleteOverlayState();
}

class _WorkoutCompleteOverlayState extends State<_WorkoutCompleteOverlay>
    with SingleTickerProviderStateMixin {
  static const _totalDuration = Duration(milliseconds: 3200);

  late final AnimationController _ctrl =
      AnimationController(vsync: this, duration: _totalDuration)..forward();
  late final List<_ConfettiPiece> _pieces =
      _ConfettiPiece.bursts(math.Random());

  // 코리: 처음 0.6초 동안 통통 튀며 커진다.
  late final Animation<double> _koriScale = CurvedAnimation(
    parent: _ctrl,
    curve: const Interval(0, 0.2, curve: Curves.elasticOut),
  );
  // 글씨·버튼: 코리 뒤에 이어서 서서히 나타난다.
  late final Animation<double> _textFade = CurvedAnimation(
    parent: _ctrl,
    curve: const Interval(0.1, 0.3, curve: Curves.easeOut),
  );

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isKo = widget.isKo;
    final title = isKo ? '운동 끝! 해냈다!' : 'Workout done!';
    final subtitle = isKo
        ? '${widget.totalSets}세트 전부 해치웠어.\n오늘도 진짜 수고했어!'
        : 'You crushed all ${widget.totalSets} sets.\nAwesome work today!';
    final btnLabel = isKo ? '결과 보러 가기' : 'See my results';
    final isLandscape =
        MediaQuery.orientationOf(context) == Orientation.landscape;

    // 코리 (그림 높이 [height], 원래 세로 화면은 270).
    Widget kori(double height) => ScaleTransition(
          scale: _koriScale,
          child: SizedBox(
            width: height * 26 / 27,
            height: height + 10,
            child: Stack(
              alignment: Alignment.center,
              children: [
                Image.asset(
                  'assets/images/character/congrats.png',
                  height: height,
                  fit: BoxFit.contain,
                ),
              ],
            ),
          ),
        );

    final texts = FadeTransition(
      opacity: _textFade,
      child: Column(
        children: [
          Text(
            title,
            textAlign: TextAlign.center,
            style: const TextStyle(
              color: AppColors.white,
              fontSize: 28,
              fontWeight: FontWeight.w900,
            ),
          ),
          const SizedBox(height: 12),
          Text(
            subtitle,
            textAlign: TextAlign.center,
            style: const TextStyle(
              color: AppColors.white,
              fontSize: 17,
              fontWeight: FontWeight.w700,
              height: 1.4,
            ),
          ),
        ],
      ),
    );

    final button = FadeTransition(
      opacity: _textFade,
      child: GestureDetector(
        onTap: widget.onFinish,
        child: Container(
          width: double.infinity,
          height: 56,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: AppColors.green,
            borderRadius: BorderRadius.circular(18),
          ),
          child: Text(
            btnLabel,
            style: const TextStyle(
              color: AppColors.black,
              fontSize: 17,
              fontWeight: FontWeight.w800,
            ),
          ),
        ),
      ),
    );

    return Container(
      color: AppColors.black,
      child: Stack(
        fit: StackFit.expand,
        children: [
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 16),
              child: isLandscape
                  // 가로 화면: 왼쪽에 코리, 오른쪽에 문구와 버튼.
                  ? Row(
                      children: [
                        Expanded(child: Center(child: kori(220))),
                        const SizedBox(width: 24),
                        Expanded(
                          child: Column(
                            children: [
                              const Spacer(),
                              texts,
                              const Spacer(),
                              button,
                            ],
                          ),
                        ),
                      ],
                    )
                  : Column(
                      children: [
                        const Spacer(),
                        kori(270),
                        const SizedBox(height: 24),
                        texts,
                        const Spacer(),
                        button,
                      ],
                    ),
            ),
          ),
          // 폭죽 (터치는 뒤로 통과)
          IgnorePointer(
            child: CustomPaint(
              painter: _ConfettiPainter(
                pieces: _pieces,
                animation: _ctrl,
                totalSeconds: _totalDuration.inMilliseconds / 1000,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 폭죽 조각 하나. 위치·속도는 화면 크기 비율(0~1) 기준이라 기기 크기와 무관하다.
class _ConfettiPiece {
  _ConfettiPiece({
    required this.origin,
    required this.velocity,
    required this.delay,
    required this.color,
    required this.size,
    required this.spin,
    required this.isCircle,
  });

  final Offset origin;
  final Offset velocity; // 화면 비율 / 초
  final double delay; // 초
  final Color color;
  final double size;
  final double spin; // 회전 속도 (rad/s)
  final bool isCircle;

  static const _colors = [
    AppColors.green,
    AppColors.purple,
    AppColors.pink,
    AppColors.red,
    AppColors.white,
  ];

  // 화면 위쪽 세 지점에서 시간차를 두고 터진다.
  static List<_ConfettiPiece> bursts(math.Random rng) {
    const centers = [Offset(0.5, 0.22), Offset(0.22, 0.3), Offset(0.78, 0.28)];
    const delays = [0.1, 0.45, 0.8];
    final pieces = <_ConfettiPiece>[];
    for (var b = 0; b < centers.length; b++) {
      for (var i = 0; i < 38; i++) {
        final angle = rng.nextDouble() * math.pi * 2;
        final speed = 0.25 + rng.nextDouble() * 0.45;
        pieces.add(_ConfettiPiece(
          origin: centers[b],
          // 위로 조금 더 튀도록 y 속도를 보정한다.
          velocity: Offset(
              math.cos(angle) * speed * 0.8, math.sin(angle) * speed - 0.25),
          delay: delays[b] + rng.nextDouble() * 0.08,
          color: _colors[rng.nextInt(_colors.length)],
          size: 5 + rng.nextDouble() * 6,
          spin: (rng.nextDouble() - 0.5) * 14,
          isCircle: rng.nextDouble() < 0.35,
        ));
      }
    }
    return pieces;
  }
}

class _ConfettiPainter extends CustomPainter {
  _ConfettiPainter({
    required this.pieces,
    required this.animation,
    required this.totalSeconds,
  }) : super(repaint: animation);

  final List<_ConfettiPiece> pieces;
  final Animation<double> animation;
  final double totalSeconds;

  static const _gravity = 0.9; // 화면 비율 / 초²
  static const _life = 1.8; // 조각 하나가 보이는 시간(초)

  @override
  void paint(Canvas canvas, Size size) {
    final now = animation.value * totalSeconds;
    final paint = Paint();
    for (final p in pieces) {
      final t = now - p.delay;
      if (t <= 0 || t >= _life) continue;
      // 공기 저항처럼 점점 느려지는 수평 이동 + 중력 낙하
      final drag = 1 - math.exp(-2.2 * t);
      final x = p.origin.dx + p.velocity.dx * drag / 2.2;
      final y = p.origin.dy +
          p.velocity.dy * drag / 2.2 +
          0.5 * _gravity * t * t * 0.5;
      final fade =
          t > _life * 0.6 ? 1 - (t - _life * 0.6) / (_life * 0.4) : 1.0;
      paint.color = p.color.withValues(alpha: fade.clamp(0.0, 1.0));

      canvas.save();
      canvas.translate(x * size.width, y * size.height);
      canvas.rotate(p.spin * t);
      if (p.isCircle) {
        canvas.drawCircle(Offset.zero, p.size / 2, paint);
      } else {
        canvas.drawRect(
          Rect.fromCenter(
              center: Offset.zero, width: p.size, height: p.size * 0.55),
          paint,
        );
      }
      canvas.restore();
    }
  }

  @override
  bool shouldRepaint(_ConfettiPainter old) => false;
}

/// 실시간 3D 상태 안내 (3D를 쓸 수 없을 때만 보임).
class _Pose3DBanner extends StatelessWidget {
  const _Pose3DBanner({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: Alignment.topCenter,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.6),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          child: Text(text,
              style: const TextStyle(color: Colors.white, fontSize: 13)),
        ),
      ),
    );
  }
}
