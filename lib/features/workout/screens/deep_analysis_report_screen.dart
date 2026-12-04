import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:gal/gal.dart';
import 'package:share_plus/share_plus.dart';
import 'package:video_player/video_player.dart';

import '../../../core/theme/app_colors.dart';
import '../data/deep_analysis_queue.dart';
import '../data/deep_assessment_evidence.dart';
import '../data/deep_analysis_service.dart';
import '../data/kori_feedback_lines.dart';
import '../widgets/deep_review_widgets.dart';

export '../widgets/deep_review_widgets.dart';

class DeepAnalysisReportScreen extends ConsumerStatefulWidget {
  const DeepAnalysisReportScreen({super.key, required this.jobId});
  final String jobId;

  @override
  ConsumerState<DeepAnalysisReportScreen> createState() =>
      _DeepAnalysisReportScreenState();
}

class _DeepAnalysisReportScreenState
    extends ConsumerState<DeepAnalysisReportScreen>
    with WidgetsBindingObserver {
  final _cancel = CancelToken();
  VideoPlayerController? _video;
  VideoPlayerController? _initializingVideo;
  final _disposedVideos = Expando<bool>();
  Map<String, dynamic>? _result;
  List<DeepReviewEvent> _events = const [];
  DeepOverlayMode _overlayMode = DeepOverlayMode.original;
  bool _modeInitialized = false;
  bool _switchingOverlay = false;
  bool _autoPauseOnFault = true;
  double _playbackSpeed = 1.0;
  DeepReviewEvent? _activeEvent;
  final Set<String> _pausedEventIds = <String>{};
  double _lastPositionSec = 0.0;
  Timer? _refresh;
  bool _loading = false;
  bool _saving = false;
  bool _accountChanged = false;
  String? _loadError;
  late final ProviderSubscription<DeepAnalysisService> _serviceSubscription;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _serviceSubscription =
        ref.listenManual(deepAnalysisServiceProvider, (previous, next) {
      if (previous == null || identical(previous, next)) return;
      _cancel.cancel('account changed');
      _refresh?.cancel();
      final video = _video;
      video?.removeListener(_onVideoTick);
      setState(() {
        _accountChanged = true;
        _video = null;
        _result = null;
      });
      unawaited(_disposeVideo(video));
      unawaited(_disposeVideo(_initializingVideo));
      _initializingVideo = null;
    });
    Future.microtask(_load);
    _refresh = Timer.periodic(const Duration(minutes: 50), (_) => _load());
  }

  Future<void> _disposeVideo(VideoPlayerController? video) async {
    if (video == null || _disposedVideos[video] == true) return;
    _disposedVideos[video] = true;
    video.removeListener(_onVideoTick);
    await video.dispose();
  }

  bool get _hasOriginalVideo {
    final raw = _result?['originalVideoUrl'];
    return raw is String && raw.isNotEmpty;
  }

  bool get _hasMeshOverlay {
    final raw = _result?['meshVideoUrl'];
    return raw is String && raw.isNotEmpty;
  }

  Uri _selectedVideoUri(DeepAnalysisService service, Map<String, dynamic> res) {
    switch (_overlayMode) {
      case DeepOverlayMode.original:
        return service.originalVideoUri(res) ?? service.videoUri(res);
      case DeepOverlayMode.mesh:
        return service.meshVideoUri(res) ?? service.videoUri(res);
      case DeepOverlayMode.skeleton:
        return service.videoUri(res);
    }
  }

  Future<void> _load() async {
    if (_loading || !mounted || _accountChanged) return;
    setState(() {
      _loading = true;
      _loadError = null;
    });
    VideoPlayerController? next;
    try {
      final service = ref.read(deepAnalysisServiceProvider);
      final job = await service.fetchJob(widget.jobId, _cancel);
      if (!mounted || _accountChanged) return;
      if (job.status != 'done') {
        setState(() {
          _loadError = job.status == 'failed'
              ? _deepErrorLabel(job.error)
              : '심층분석이 아직 진행 중이야 (${job.progress}%). 잠시 후 다시 확인해 줘.';
        });
        return;
      }
      final res = job.result!;
      final report = (res['report'] as Map).cast<String, dynamic>();
      if (!_modeInitialized) {
        _overlayMode = service.originalVideoUri(res) != null
            ? DeepOverlayMode.original
            : DeepOverlayMode.skeleton;
        _modeInitialized = true;
      }
      next = VideoPlayerController.networkUrl(_selectedVideoUri(service, res));
      _initializingVideo = next;
      await next.initialize();
      if (!mounted || _accountChanged) return;
      final previous = _video;
      await next.seekTo(previous?.value.position ?? Duration.zero);
      await next.setPlaybackSpeed(_playbackSpeed);
      if (previous?.value.isPlaying == true) await next.play();
      if (!mounted || _accountChanged) return;
      previous?.removeListener(_onVideoTick);
      next.addListener(_onVideoTick);
      setState(() {
        _video = next;
        _result = res;
        _events = DeepReviewEvent.fromReport(report);
      });
      next = null;
      _initializingVideo = null;
      await _disposeVideo(previous);
    } catch (_) {
      if (mounted && !_accountChanged) {
        setState(() => _loadError = '심층분석 결과를 불러오지 못했어. 네트워크를 확인하고 다시 시도해 줘.');
      }
    } finally {
      await _disposeVideo(next);
      _initializingVideo = null;
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _switchOverlayMode(DeepOverlayMode mode) async {
    final res = _result;
    if (res == null || _switchingOverlay || _overlayMode == mode) return;
    if (mode == DeepOverlayMode.original && !_hasOriginalVideo) return;
    if (mode == DeepOverlayMode.mesh && !_hasMeshOverlay) return;
    setState(() {
      _overlayMode = mode;
      _switchingOverlay = true;
    });
    VideoPlayerController? next;
    try {
      final service = ref.read(deepAnalysisServiceProvider);
      final previous = _video;
      final pos = previous?.value.position ?? Duration.zero;
      final wasPlaying = previous?.value.isPlaying == true;
      next = VideoPlayerController.networkUrl(_selectedVideoUri(service, res));
      _initializingVideo = next;
      await next.initialize();
      if (!mounted || _accountChanged) return;
      await next.seekTo(pos);
      await next.setPlaybackSpeed(_playbackSpeed);
      if (wasPlaying) await next.play();
      previous?.removeListener(_onVideoTick);
      next.addListener(_onVideoTick);
      setState(() => _video = next);
      next = null;
      _initializingVideo = null;
      await _disposeVideo(previous);
    } catch (_) {
      if (mounted && !_accountChanged) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('보기 모드 전환에 실패했어. 잠시 후 다시 시도해 줘.')),
        );
      }
    } finally {
      await _disposeVideo(next);
      _initializingVideo = null;
      if (mounted) setState(() => _switchingOverlay = false);
    }
  }

  void _onVideoTick() {
    final video = _video;
    if (video == null || !mounted || _accountChanged) return;
    final val = video.value;
    final curSec = val.position.inMilliseconds / 1000.0;
    // 사용자가 되감기한 경우 이후 시점 이벤트의 자동정지 기록을 초기화한다 (§14).
    if (curSec + 0.5 < _lastPositionSec) {
      _pausedEventIds.removeWhere((id) {
        final ev = _events.where((e) => e.id == id).firstOrNull;
        return ev != null && ev.peakSec > curSec + 0.1;
      });
    }
    _lastPositionSec = curSec;
    if (!_autoPauseOnFault || !val.isPlaying || _events.isEmpty) return;

    for (final ev in _events) {
      if (_pausedEventIds.contains(ev.id)) continue;
      if ((curSec - ev.peakSec).abs() <= 0.16 ||
          (curSec >= ev.peakSec && curSec <= ev.peakSec + 0.30)) {
        _pausedEventIds.add(ev.id);
        unawaited(video.pause());
        unawaited(video.seekTo(ev.position));
        HapticFeedback.lightImpact();
        setState(() => _activeEvent = ev);
        break;
      }
    }
  }

  DeepReviewEvent? _nextEvent(double curSec) {
    for (final e in _events) {
      if (e.peakSec > curSec + 0.25 && e.id != _activeEvent?.id) return e;
    }
    return null;
  }

  DeepReviewEvent? _prevEvent(double curSec) {
    DeepReviewEvent? prev;
    for (final e in _events) {
      if (e.peakSec < curSec - 0.30 && e.id != _activeEvent?.id) prev = e;
    }
    return prev;
  }

  Future<void> _jumpToEvent(DeepReviewEvent ev) async {
    final video = _video;
    if (video == null || _accountChanged) return;
    _pausedEventIds.add(ev.id);
    _lastPositionSec = ev.peakSec;
    try {
      await video.pause();
      await video.seekTo(ev.position);
      HapticFeedback.selectionClick();
      if (mounted) setState(() => _activeEvent = ev);
    } catch (_) {}
  }

  Future<void> _togglePlayPause() async {
    final video = _video;
    if (video == null || _accountChanged) return;
    if (video.value.isPlaying) {
      await video.pause();
    } else {
      if (_activeEvent != null) {
        _pausedEventIds.add(_activeEvent!.id);
        setState(() => _activeEvent = null);
      }
      await video.play();
    }
  }

  Future<void> _replay() async {
    final video = _video;
    if (video == null || _accountChanged) return;
    _pausedEventIds.clear();
    _lastPositionSec = 0.0;
    setState(() => _activeEvent = null);
    await video.seekTo(Duration.zero);
    await video.play();
  }

  Future<void> _selectSpeed(double speed) async {
    setState(() => _playbackSpeed = speed);
    await _video?.setPlaybackSpeed(speed);
  }

  Future<void> _seek(Duration time) async {
    final video = _video;
    if (video == null || _accountChanged) return;
    final sec = time.inMilliseconds / 1000.0;
    _pausedEventIds.removeWhere((id) {
      final ev = _events.where((e) => e.id == id).firstOrNull;
      return ev != null && ev.peakSec > sec + 0.1;
    });
    final matched =
        _events.where((e) => (e.peakSec - sec).abs() <= 0.30).firstOrNull;
    try {
      await video.seekTo(time);
      _lastPositionSec = sec;
      if (matched != null) {
        _pausedEventIds.add(matched.id);
        await video.pause();
        if (mounted) setState(() => _activeEvent = matched);
      } else {
        if (mounted) setState(() => _activeEvent = null);
      }
    } catch (_) {}
  }

  void _openFullSummary(Map<String, dynamic> report) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: AppColors.black,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => FractionallySizedBox(
        heightFactor: 0.86,
        child: SafeArea(
          child: DeepAnalysisReport(
            report: report,
            video: const SizedBox.shrink(),
            onSeek: (d) {
              Navigator.pop(ctx);
              unawaited(_seek(d));
            },
            onDownload: _saving ? null : _download,
            downloading: _saving,
          ),
        ),
      ),
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(_load());
    if (state == AppLifecycleState.paused) unawaited(_video?.pause());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _refresh?.cancel();
    _serviceSubscription.close();
    _cancel.cancel();
    unawaited(_disposeVideo(_video));
    unawaited(_disposeVideo(_initializingVideo));
    super.dispose();
  }

  Future<void> _download() async {
    final share = await showModalBottomSheet<bool>(
        context: context,
        builder: (context) => SafeArea(
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                ListTile(
                    leading: const Icon(Icons.photo_library_outlined),
                    title: const Text('사진에 저장'),
                    onTap: () => Navigator.pop(context, false)),
                ListTile(
                    leading: const Icon(Icons.ios_share),
                    title: const Text('공유하기'),
                    onTap: () => Navigator.pop(context, true)),
              ]),
            ));
    if (share == null || !mounted || _accountChanged) return;
    final box = context.findRenderObject() as RenderBox?;
    final origin =
        box == null ? null : box.localToGlobal(Offset.zero) & box.size;
    setState(() => _saving = true);
    File? file;
    try {
      if (!share && !await Gal.hasAccess() && !await Gal.requestAccess()) {
        return;
      }
      if (!mounted || _accountChanged) return;
      file = await ref
          .read(deepAnalysisServiceProvider)
          .downloadVideo(widget.jobId, _cancel);
      if (!mounted || _accountChanged) return;
      if (share) {
        await Share.shareXFiles([XFile(file.path, mimeType: 'video/mp4')],
            sharePositionOrigin: origin);
      } else {
        await Gal.putVideo(file.path);
        if (mounted && !_accountChanged) {
          ScaffoldMessenger.of(context)
              .showSnackBar(const SnackBar(content: Text('영상을 저장했어!')));
        }
      }
    } catch (_) {
      if (mounted && !_accountChanged) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('저장을 다시 시도해 줘.')));
      }
    } finally {
      try {
        await file?.parent.delete(recursive: true);
      } catch (_) {}
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_accountChanged) {
      return Scaffold(
        backgroundColor: AppColors.black,
        appBar: AppBar(title: const Text('심층분석')),
        body: const Center(child: Text('계정이 바뀌었어. 기록에서 다시 열어 줘.')),
      );
    }
    if (_result == null || _video == null) {
      return Scaffold(
        backgroundColor: AppColors.black,
        appBar: AppBar(title: const Text('심층분석')),
        body: Center(
          child: _loading
              ? const CircularProgressIndicator(color: AppColors.green)
              : Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (_loadError != null) ...[
                        Text(
                          _loadError!,
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                              color: Colors.white70, fontSize: 14),
                        ),
                        const SizedBox(height: 12),
                      ],
                      TextButton(
                          onPressed: _load, child: const Text('영상 다시 불러오기')),
                    ],
                  ),
                ),
        ),
      );
    }

    final report = (_result!['report'] as Map).cast<String, dynamic>();
    return ValueListenableBuilder<VideoPlayerValue>(
      valueListenable: _video!,
      builder: (context, value, _) {
        final curSec = value.position.inMilliseconds / 1000.0;
        final totalMs = value.duration.inMilliseconds;
        final isEnded = totalMs > 0 &&
            !value.isPlaying &&
            value.position.inMilliseconds >= totalMs - 150;
        final prevEv = _prevEvent(curSec);
        final nextEv = _nextEvent(curSec);

        return DeepReviewModeView(
          report: report,
          events: _events,
          position: value.position,
          duration: value.duration,
          isPlaying: value.isPlaying,
          isEnded: isEnded,
          playbackSpeed: _playbackSpeed,
          overlayMode: _overlayMode,
          hasOriginalVideo: _hasOriginalVideo,
          hasMeshOverlay: _hasMeshOverlay,
          switchingOverlay: _switchingOverlay,
          autoPauseOnFault: _autoPauseOnFault,
          activeEvent: _activeEvent,
          videoAspectRatio:
              value.aspectRatio > 0.2 ? value.aspectRatio : 9 / 16,
          videoSurface: VideoPlayer(_video!),
          onBack: () => Navigator.of(context).maybePop(),
          onTogglePlayPause: _togglePlayPause,
          onReplay: _replay,
          onPrevFeedback: prevEv == null ? null : () => _jumpToEvent(prevEv),
          onNextFeedback: nextEv == null ? null : () => _jumpToEvent(nextEv),
          onSelectSpeed: _selectSpeed,
          onSelectOverlayMode: _switchOverlayMode,
          onToggleAutoPause: () =>
              setState(() => _autoPauseOnFault = !_autoPauseOnFault),
          onSeek: _seek,
          onSelectEvent: _jumpToEvent,
          onOpenSummary: () => _openFullSummary(report),
          onDownload: _saving ? null : _download,
          downloading: _saving,
        );
      },
    );
  }
}

num? _finiteNumber(Object? value) =>
    value is num && value.isFinite ? value : null;

Map _reportMap(Object? value) => value is Map ? value : const {};

String _measurement(Object? value, String unit) =>
    _finiteNumber(value) == null ? '확인 불가' : '$value$unit';

/// 서버 제목 속 '14.682°'처럼 긴 소수를 소수 1자리로 줄인다.
String _roundNumbers(String text) => text.replaceAllMapped(
    RegExp(r'(\d+\.\d{2,})'),
    (m) => double.parse(m.group(1)!)
        .toStringAsFixed(1)
        .replaceFirst(RegExp(r'\.0$'), ''));

String _timestamp(num seconds) {
  if (!seconds.isFinite) return '확인 불가';
  final total = seconds.floor();
  return '${total ~/ 60}:${(total % 60).toString().padLeft(2, '0')}';
}

/// 실제 플레이어와 같은 seek 콜백을 합성 리포트에서도 검증한다.
class DeepAnalysisReport extends StatelessWidget {
  const DeepAnalysisReport(
      {super.key,
      required this.report,
      required this.video,
      required this.onSeek,
      this.onDownload,
      this.downloading = false});
  final Map<String, dynamic> report;
  final Widget video;
  final ValueChanged<Duration> onSeek;
  final VoidCallback? onDownload;
  final bool downloading;

  @override
  Widget build(BuildContext context) => Column(children: [
        video,
        Expanded(
            child: ListView(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
                children: [
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Row(children: [
                  const Expanded(
                    child: Text('전체 분석 요약',
                        style: TextStyle(
                            color: Colors.white,
                            fontSize: 19,
                            fontWeight: FontWeight.w900)),
                  ),
                  // 결과 화면 '영상 저장' 버튼과 같은 알약 모양.
                  GestureDetector(
                    onTap: onDownload,
                    behavior: HitTestBehavior.opaque,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 6),
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.08),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Row(mainAxisSize: MainAxisSize.min, children: [
                        const Icon(Icons.download_rounded,
                            size: 14, color: AppColors.green),
                        const SizedBox(width: 4),
                        Text(downloading ? '영상 준비 중…' : '영상 저장 · 공유',
                            style: const TextStyle(
                                color: AppColors.green,
                                fontSize: 12,
                                fontWeight: FontWeight.w800)),
                      ]),
                    ),
                  ),
                ]),
              ),
              if (report['bodyShape'] is Map || report['consistency'] is Map)
                _overviewCard(),
              if ((report['exerciseFindings'] as List? ?? []).isNotEmpty)
                _exerciseFindingsCard(),
              if (report['smplKinematics'] is Map) _smplKinematicsCard(),
              if (_reportMap(report['rules'])['placeholder'] == true)
                const Padding(
                    padding: EdgeInsets.only(bottom: 12),
                    child: Text('코칭 기준은 아직 검증 중이야. 영상에서 추정한 수치와 소견은 참고해서 봐 줘.',
                        style: TextStyle(
                            color: AppColors.pink,
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            height: 1.45))),
              if ((report['unassessedCatalog'] as List? ?? []).isNotEmpty)
                Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Text('일부 자세 항목은 이 영상으로 확인하지 못했어.',
                        style: TextStyle(
                            color: Colors.white.withValues(alpha: 0.65),
                            fontSize: 12))),
              for (final entry
                  in (report['timeline'] as List? ?? []).asMap().entries)
                _timelineItem(entry.value as Map, entry.key),
              for (final rep in report['reps'] as List? ?? [])
                _metrics(rep as Map),
              for (final note in report['notes'] as List? ?? [])
                Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text('$note',
                        style: TextStyle(
                            fontSize: 12,
                            color: Colors.white.withValues(alpha: 0.5)))),
            ])),
      ]);

  Widget _overviewCard() {
    final shape = _reportMap(report['bodyShape']);
    final consistency = _reportMap(report['consistency']);
    final reps = (report['reps'] as List? ?? const []).length;
    final findings = (report['exerciseFindings'] as List? ?? const []).length;
    final isCalibrated = shape['source'] == 'calibration';
    final romStd = _finiteNumber(consistency['romStdDeg']);
    final tempoCv = _finiteNumber(consistency['tempoCv']);
    return Container(
      margin: const EdgeInsets.only(bottom: 16),
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: AppColors.grey,
        borderRadius: BorderRadius.circular(22),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Text(
                '3D 심층분석 요약',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 16,
                  fontWeight: FontWeight.w900,
                ),
              ),
              const Spacer(),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: (isCalibrated ? AppColors.green : Colors.white24)
                      .withValues(alpha: isCalibrated ? 0.18 : 0.14),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  isCalibrated ? '내 체형 적용' : '영상 추정 체형',
                  style: TextStyle(
                    color: isCalibrated ? AppColors.green : Colors.white70,
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            [
              '분석 반복 $reps회',
              if (findings > 0) '3D 자세 소견 $findings건',
              if (romStd != null) 'ROM 편차 ${romStd.toStringAsFixed(1)}°',
              if (tempoCv != null)
                '리듬 변동 ${(tempoCv * 100).toStringAsFixed(0)}%',
            ].join(' · '),
            style: const TextStyle(color: Colors.white70, fontSize: 12),
          ),
        ],
      ),
    );
  }

  Widget _exerciseFindingsCard() {
    final findings = (report['exerciseFindings'] as List? ?? const [])
        .whereType<Map>()
        .toList();
    if (findings.isEmpty) return const SizedBox.shrink();
    String sideLabel(Object? side) => switch (side) {
          'left' => '왼쪽',
          'right' => '오른쪽',
          'bilateral' => '양쪽',
          _ => '중앙',
        };
    return Container(
      margin: const EdgeInsets.only(bottom: 16),
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: AppColors.grey,
        borderRadius: BorderRadius.circular(22),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Text(
                '반복별 3D 자세 분석',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 16,
                  fontWeight: FontWeight.w900,
                ),
              ),
              const Spacer(),
              Text(
                '${findings.length}건',
                style: const TextStyle(
                  color: AppColors.pink,
                  fontSize: 12,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          for (var i = 0; i < findings.length; i++) ...[
            if (i > 0) Divider(color: Colors.white.withValues(alpha: 0.08)),
            () {
              final f = findings[i];
              final peakSec =
                  _finiteNumber(f['peakSec']) ?? _finiteNumber(f['startSec']);
              final conf = _finiteNumber(f['confidence']);
              final improved = f['improvedInNextRep'] == true;
              final rawUnit = f['unit']?.toString() ?? '';
              final unit = rawUnit == 'deg' ? '°' : rawUnit;
              final val = _finiteNumber(f['value']);
              final valText = val == null
                  ? ''
                  : rawUnit == 'ratio'
                      ? '비율 ${val.toStringAsFixed(2)}'
                      : '${val.toStringAsFixed(1)}$unit';
              return InkWell(
                onTap: peakSec == null || peakSec < 0
                    ? null
                    : () => onSeek(
                        Duration(milliseconds: (peakSec * 1000).round())),
                borderRadius: BorderRadius.circular(10),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 7, vertical: 2),
                            decoration: BoxDecoration(
                              color: AppColors.pink.withValues(alpha: 0.2),
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Text(
                              '${f['rep']}회 · ${sideLabel(f['side'])}',
                              style: const TextStyle(
                                color: AppColors.pink,
                                fontSize: 11,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              '${f['title'] ?? f['faultId']}',
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 14,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                          if (peakSec != null && peakSec >= 0)
                            Text(
                              '${_timestamp(peakSec)} ▶',
                              style: const TextStyle(
                                color: AppColors.green,
                                fontSize: 12,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                        ],
                      ),
                      if (f['coachingCue'] is String &&
                          (f['coachingCue'] as String).isNotEmpty) ...[
                        const SizedBox(height: 4),
                        Text(
                          f['coachingCue'] as String,
                          style: TextStyle(
                              color: Colors.white.withValues(alpha: 0.65),
                              fontSize: 13,
                              height: 1.4),
                        ),
                      ],
                      const SizedBox(height: 4),
                      Wrap(
                        spacing: 8,
                        children: [
                          if (valText.isNotEmpty)
                            Text(
                              '측정값 $valText',
                              style: TextStyle(
                                  color: Colors.white.withValues(alpha: 0.5),
                                  fontSize: 12),
                            ),
                          if (conf != null)
                            Text(
                              '관측 지지도 ${(conf * 100).round()}%',
                              style: TextStyle(
                                  color: Colors.white.withValues(alpha: 0.5),
                                  fontSize: 12),
                            ),
                          if (improved)
                            const Text(
                              '다음 반복에서 개선됨',
                              style: TextStyle(
                                color: AppColors.green,
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
              );
            }(),
          ],
        ],
      ),
    );
  }

  Widget _smplKinematicsCard() {
    final smpl = _reportMap(report['smplKinematics']);
    final reps = (smpl['reps'] as List? ?? const []).whereType<Map>().toList();
    final findings =
        (smpl['findings'] as List? ?? const []).whereType<Map>().toList();
    final chart =
        (smpl['chartSeries'] as List? ?? const []).whereType<Map>().toList();
    final limitations =
        (smpl['limitations'] as List? ?? const []).whereType<String>().toList();
    if (reps.isEmpty && findings.isEmpty && chart.isEmpty) {
      return const SizedBox.shrink();
    }
    final usesMesh = smpl['usesMeshSurface'] == true;

    return Container(
      margin: const EdgeInsets.only(bottom: 16),
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: AppColors.grey,
        borderRadius: BorderRadius.circular(22),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Expanded(
                child: Text(
                  '3D 관절 움직임',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 16,
                    fontWeight: FontWeight.w900,
                  ),
                ),
              ),
              if (usesMesh)
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: AppColors.purple.withValues(alpha: 0.18),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: const Text(
                    '체형 표면 포함',
                    style: TextStyle(
                      color: AppColors.purple,
                      fontSize: 11,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ),
            ],
          ),
          if (chart.length >= 2) ...[
            const SizedBox(height: 10),
            const Row(
              children: [
                _ChartLegendDot(color: AppColors.green, label: '골반 경사'),
                SizedBox(width: 12),
                _ChartLegendDot(color: AppColors.pink, label: '흉곽–골반 굴곡'),
                SizedBox(width: 12),
                _ChartLegendDot(color: AppColors.purple, label: '축 회전'),
              ],
            ),
            const SizedBox(height: 6),
            SizedBox(
              height: 92,
              width: double.infinity,
              child: CustomPaint(
                painter: _PelvisSpineRotationPainter(chart),
              ),
            ),
          ],
          if (findings.isNotEmpty) ...[
            const SizedBox(height: 10),
            for (var i = 0; i < findings.length; i++) ...[
              if (i > 0) Divider(color: Colors.white.withValues(alpha: 0.08)),
              () {
                final f = findings[i];
                final peakSec = _finiteNumber(f['peakSec']);
                final improved = f['improvedInNextRep'] == true;
                return InkWell(
                  onTap: peakSec == null || peakSec < 0
                      ? null
                      : () => onSeek(
                          Duration(milliseconds: (peakSec * 1000).round())),
                  borderRadius: BorderRadius.circular(8),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 5),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Text(
                              '${f['rep']}회 · ${f['title'] ?? f['faultId']}',
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 14,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            const Spacer(),
                            if (peakSec != null && peakSec >= 0)
                              Text(
                                '${_timestamp(peakSec)} ▶',
                                style: const TextStyle(
                                  color: AppColors.green,
                                  fontSize: 11,
                                  fontWeight: FontWeight.w800,
                                ),
                              ),
                          ],
                        ),
                        if (f['coachingCue'] is String) ...[
                          const SizedBox(height: 3),
                          Text(
                            f['coachingCue'] as String,
                            style: TextStyle(
                                color: Colors.white.withValues(alpha: 0.65),
                                fontSize: 13,
                                height: 1.4),
                          ),
                        ],
                        if (improved)
                          const Padding(
                            padding: EdgeInsets.only(top: 3),
                            child: Text(
                              '다음 반복에서 개선됨',
                              style: TextStyle(
                                color: AppColors.green,
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                );
              }(),
            ],
          ] else if (reps.isNotEmpty) ...[
            const SizedBox(height: 8),
            () {
              final first = reps.first;
              final pt = _reportMap(first['pelvicTiltDeg']);
              final tpf = _reportMap(first['thoraxPelvisFlexionDeg']);
              final hipRot = _reportMap(first['hipInternalRotDeg']);
              final surf = _reportMap(first['meshSurface']);
              final parts = <String>[
                if (_finiteNumber(pt['range']) != null)
                  '골반 경사 변동 ${(_finiteNumber(pt['range'])!).toStringAsFixed(1)}°',
                if (_finiteNumber(tpf['range']) != null)
                  '흉곽–골반 굴곡 변동 ${(_finiteNumber(tpf['range'])!).toStringAsFixed(1)}°',
                if (_finiteNumber(hipRot['bilateralAsymMax']) != null)
                  '좌우 고관절 회전차 ${(_finiteNumber(hipRot['bilateralAsymMax'])!).toStringAsFixed(1)}°',
                if (_finiteNumber(surf['chestFloorCmMin']) != null)
                  '가슴–바닥 최소 ${(_finiteNumber(surf['chestFloorCmMin'])!).toStringAsFixed(0)}cm',
              ];
              return Text(
                parts.isEmpty ? '3D 관절 회전 지표를 계산했어.' : parts.join(' · '),
                style: const TextStyle(
                    color: Colors.white70, fontSize: 12, height: 1.4),
              );
            }(),
          ],
          if (limitations.isNotEmpty) ...[
            const SizedBox(height: 10),
            for (final line in limitations)
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text(
                  '• $line',
                  style: TextStyle(
                      color: Colors.white.withValues(alpha: 0.4),
                      fontSize: 12,
                      height: 1.4),
                ),
              ),
          ],
        ],
      ),
    );
  }

  Widget _timelineItem(Map item, int index) {
    var color = switch (item['severity']) {
      'critical' || 'error' => AppColors.red,
      'warning' => AppColors.pink,
      _ => AppColors.purple,
    };
    final candidateTime = _finiteNumber(item['t']);
    final seconds =
        candidateTime != null && candidateTime >= 0 ? candidateTime : null;
    final faults =
        (report['faults'] is List ? report['faults'] as List : const [])
            .whereType<Map>()
            .toList();
    Map? recordedFault;
    for (final fault in faults) {
      final evidence = fault['evidence'];
      if (fault['rep'] == item['rep'] &&
          fault['title'] == item['title'] &&
          evidence is List &&
          evidence.isNotEmpty &&
          evidence.first is Map &&
          evidence.first['t'] == item['t']) {
        recordedFault = fault;
        break;
      }
    }
    // Legacy fault names/thresholds remain in the stored report for traceability.
    // No current server contract validates them as posture-correctness judgments.
    final summary = item['rep'] == null && faults.isNotEmpty;
    final placeholderFinding =
        _reportMap(report['rules'])['placeholder'] == true &&
            {'warning', 'critical', 'error'}.contains(item['severity']);
    if (summary || recordedFault != null || placeholderFinding) {
      color = AppColors.purple;
    }
    final title = summary
        ? '측정 기록 · 잠정 소견 ${faults.length}개'
        : recordedFault != null
            ? _roundNumbers(_recordedObservation(recordedFault))
            : placeholderFinding
                ? '잠정 측정 소견'
                : _roundNumbers('${item['title']}');
    final body = summary || recordedFault != null || placeholderFinding
        ? '추정값 차이가 기록된 구간이야. 자세의 정상·이상 판정은 보류했어.'
        : '${item['body']}';
    // 결과 화면 세트 기록 줄처럼: 회색 둥근 칸 + 시간 칩 + 흰 제목.
    // 경고색(빨강·분홍)은 실제 경고에만, 측정 기록은 보라 칩 + 흰 제목.
    return Padding(
        key: ValueKey('deep-analysis-timeline-$index'),
        padding: const EdgeInsets.only(bottom: 8),
        child: Material(
          color: AppColors.grey,
          borderRadius: BorderRadius.circular(18),
          clipBehavior: Clip.antiAlias,
          child: ListTile(
            contentPadding: const EdgeInsets.fromLTRB(14, 6, 10, 6),
            horizontalTitleGap: 12,
            minLeadingWidth: 0,
            leading: Container(
              constraints: const BoxConstraints(minWidth: 46),
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
              decoration: BoxDecoration(
                color: color.withValues(alpha: 0.16),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Text(seconds == null ? '시간 확인 불가' : _timestamp(seconds),
                  textAlign: TextAlign.center,
                  style: TextStyle(
                      color: color,
                      fontSize: 12,
                      fontWeight: FontWeight.w900,
                      fontFeatures: const [FontFeature.tabularFigures()])),
            ),
            title: Text(title,
                style: TextStyle(
                    color: color == AppColors.purple ? Colors.white : color,
                    fontSize: 14,
                    fontWeight: FontWeight.w800)),
            subtitle: Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(body,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      color: Colors.white.withValues(alpha: 0.65),
                      fontSize: 12,
                      height: 1.4)),
            ),
            trailing: seconds == null
                ? null
                : const Icon(Icons.play_circle_fill_rounded,
                    color: AppColors.green, size: 22),
            onTap: seconds == null
                ? null
                : () =>
                    onSeek(Duration(milliseconds: (seconds * 1000).round())),
          ),
        ));
  }

  Widget _metrics(Map rep) {
    final evidence =
        DeepAssessmentEvidence.parseReport(report)?.reps[rep['repIndex']];
    final validity = rep['validity'] as Map?;
    final confidence = _finiteNumber(rep['confidence']);
    final held = confidence == null ||
        confidence < .35 ||
        validity?['confidenceSource'] == 'missing' ||
        validity?['detectionSupport'] == 'insufficient';
    final metricValidity = rep['metricValidity'] as Map? ?? const {};
    String metricNote(String key, [Object? value]) {
      final metric = evidence?.metrics[key];
      if (metric == null) {
        return (metricValidity[key] as Map?)?['assessment'] == 'withheld'
            ? (_finiteNumber(value) == null ? ' (판정 보류)' : ' (추정값 · 판정 보류)')
            : ' (측정 근거 미확인)';
      }
      return metric.measurement.available
          ? ' (영상 추정값)'
          : (_finiteNumber(value) == null ? ' (측정 보류)' : ' (추정값 · 측정 근거 부족)');
    }

    final angles = _reportMap(rep['anglesDeg']);
    final tempo = _reportMap(rep['tempoSeconds']);
    final path = _reportMap(rep['handPath']);
    final trunk = _reportMap(rep['trunkStability']);
    final symmetry =
        _reportMap(_reportMap(rep['symmetryDeg'])[rep['primaryJoint']]);
    final fatigue = _reportMap(rep['fatigueDrift']);
    String angleText(String key, String label) {
      final a = _reportMap(angles[key]);
      if ((_finiteNumber(a['top']) == null ||
              _finiteNumber(a['bottom']) == null) &&
          _finiteNumber(a['min']) != null &&
          _finiteNumber(a['max']) != null) {
        return '$label · 최소 ${_measurement(a['min'], '°')} / 최대 ${_measurement(a['max'], '°')} · 위·아래 시점 확인 불가${metricNote(key, a['min'])}';
      }
      return '$label · 위 ${_measurement(a['top'], '°')} / 아래 ${_measurement(a['bottom'], '°')}${metricNote(key, a['top'])}';
    }

    final deviceNotes = (rep['onDeviceWarnings'] as List? ?? [])
        .map((key) =>
            koriFeedbackLines[key]?.render(isKo: true) ?? '다른 자세 메모가 있어.')
        .join(' · ');
    final comparison = evidence?.nativeComparison == null
        ? '기기와 같은 기준으로 비교했는지 확인할 수 없어'
        : evidence!.nativeComparison!.unassessedKeys.isEmpty
            ? '기기와 직접 비교할 공통 측정 기준이 없어'
            : '기기 메모와 같은 측정 방식·기준인지 확인하지 못해 일치 여부를 판정하지 않았어';
    return ExpansionTile(
        title: Text('${rep['repIndex']}회 · ${held ? '추정값 · 판정 보류' : '자세히 보기'}'),
        childrenPadding: const EdgeInsets.all(12),
        children: [
          ..._assessmentDetails(evidence),
          if (held)
            const Text('영상에서 자세를 확인할 근거가 부족해. 아래 수치는 추정값이고 자세 판정은 보류했어.',
                style: TextStyle(color: AppColors.pink)),
          if (!held &&
              metricValidity.values.any((value) =>
                  value is Map &&
                  value['assessment'] == 'withheld' &&
                  (value['reasons'] as List? ?? []).any(const {
                    'joint_support_missing',
                    'low_joint_support',
                    'tracking_mask_missing',
                    'tracking_interpolated',
                    'low_detection_support',
                  }.contains)))
            const Text(
                '일부 관절이나 추적 근거가 부족해서 해당 수치의 판정을 보류했어. 아래 표시된 추정값은 참고만 해 줘.',
                style: TextStyle(color: AppColors.pink)),
          if (metricValidity.values.any((value) =>
              value is Map &&
              (value['reasons'] as List? ?? []).any(const {
                'invalid_geometry',
                'invalid_baseline_geometry'
              }.contains)))
            const Text('일부 관절값을 계산할 수 없어 해당 측정을 보류했어. 확인 불가 항목은 숫자로 해석하지 마.',
                style: TextStyle(color: AppColors.pink)),
          if ((validity?['reasons'] as List? ?? [])
              .contains('low_baseline_support'))
            Text((validity?['reasons'] as List? ?? [])
                    .contains('invalid_baseline_geometry')
                ? '처음 반복의 관절값을 계산할 수 없어 세트 중 자세 변화는 비교하지 않았어.'
                : '처음 반복의 영상 근거가 부족해서 세트 중 자세 변화는 비교하지 않았어.'),
          if ((rep['unassessedCatalog'] as List? ?? []).isNotEmpty ||
              (rep['catalogMeasurements'] as List? ?? []).any(
                  (item) => item is Map && item['assessment'] == 'withheld'))
            const Text('일부 자세 항목은 판정에 필요한 조건을 확인하지 못했어.'),
          Text(
              '주요 관절 각도 범위 ROM ${_measurement(rep['romDeg'], '°')}${metricNote('romDeg', rep['romDeg'])} · 깊이 최소각 ${_measurement(rep['depthAngleDeg'], '°')}${metricNote('depthAngleDeg', rep['depthAngleDeg'])} · 골반 높이 변화 ${_measurement(rep['depthMeters'], 'm')}${metricNote('depthMeters', rep['depthMeters'])}'),
          if (evidence?.metrics['romDeg'] != null)
            const Text('ROM은 이 반복 전체의 주요 관절 최대각−최소각, 깊이 최소각은 같은 구간의 최소각이야.'),
          if (evidence?.metrics['depthMeters'] != null)
            const Text(
                '골반 높이 변화는 추정된 공간의 수직 이동 범위야. 실제 신체 치수를 기준으로 검증한 거리는 아니야.'),
          for (final entry in const {
            'knee': '무릎',
            'hip': '고관절',
            'elbow': '팔꿈치',
            'shoulder': '위팔·몸통 사이 각도(어깨 대리지표)',
            'torso': '몸통(중력 기준)'
          }.entries)
            Text(angleText(entry.key, entry.value)),
          if (evidence != null)
            const Text(
                '세 점의 가운데 관절 각도: 무릎은 고관절–무릎–발목, 고관절은 어깨–고관절–무릎, 팔꿈치는 어깨–팔꿈치–손목, 어깨 대리지표는 고관절–어깨–팔꿈치야.'),
          Text(
              '늘림 ${_measurement(tempo['eccentric'], '초')} · 멈춤 ${_measurement(tempo['pause'], '초')} · 수축 ${_measurement(tempo['concentric'], '초')}${metricNote('tempoSeconds', tempo['total'])}'),
          if (evidence?.metrics['tempoSeconds'] != null)
            const Text(
                '멈춤은 전환 각도에서 3° 이내인 연속 구간으로 추정해. 늘림·수축 시간은 주요 관절의 전환 시점을 기준으로 나눠.'),
          Text(
              '손목 경로(골반 기준 양 손목 중점) ${_measurement(path['length'], 'm')} · 수평 이동 ${_measurement(path['horizontalExcursion'], 'm')}${metricNote('handPath', path['length'])}'),
          Text(
              '몸통 기울기 변동(표준편차) ${_measurement(trunk['stdDeg'], '°')}${metricNote('trunkStdDeg', trunk['stdDeg'])} · 좌우 최대 차이 ${_measurement(symmetry['max'], '°')}${metricNote('symmetryMaxDeg', symmetry['max'])}'),
          if (evidence?.metrics['symmetryMaxDeg'] != null)
            const Text(
                '좌우 차이는 같은 시점의 주요 관절 각도 차이 중 최대값이야. 무릎 간격이나 좌우 힘의 차이를 뜻하지 않아.'),
          if (evidence != null || fatigue['comparable'] == true) ...[
            Text(
                '기준 반복 대비 ROM 감소 ${_measurement(fatigue['romDropDeg'], '°')}${metricNote('romDropDeg', fatigue['romDropDeg'])}'),
            if (evidence != null) ...[
              Text(
                  '기준 반복 대비 최소각 변화 ${_measurement(fatigue['depthDriftDeg'], '°')}${metricNote('depthDriftDeg', fatigue['depthDriftDeg'])}'),
              Text(
                  '기준 반복 대비 시간 변화 비율 ${_measurement(fatigue['tempoDriftRatio'], '')}${metricNote('tempoDriftRatio', fatigue['tempoDriftRatio'])}'),
              const Text(
                  'ROM 감소는 기준 범위−현재 범위, 최소각 변화는 현재−기준, 시간 변화 비율은 현재 시간÷기준 시간−1이야.'),
            ],
          ],
          Text('기기 메모: ${deviceNotes.isEmpty ? '별도 경고는 없었어.' : deviceNotes}'),
          Text(
              '$comparison · ${confidence == null || validity?['confidenceSource'] == 'missing' ? '검출 지지도 확인 불가' : '검출 지지도 ${(confidence * 100).round()}%'}'),
          if ((rep['unassessedDeviceWarnings'] as List? ?? []).isNotEmpty)
            const Text('기기 경고 중 아직 비교하지 못한 항목이 있어.'),
          for (final fault in rep['faults'] as List? ?? [])
            _faultButton(fault as Map),
        ]);
  }

  List<Widget> _assessmentDetails(DeepRepEvidence? evidence) {
    if (evidence == null) {
      return [
        const Text('이 기록은 측정 정의와 비교 기준을 확인할 수 없어. 수치는 참고용 추정값이야.',
            style: TextStyle(color: AppColors.pink))
      ];
    }
    final reasons = evidence.metrics.values
        .where((m) => !m.measurement.available)
        .expand((m) => m.measurement.reasons)
        .toSet();
    final baselines =
        evidence.metrics.values.where((m) => m.referenceReps.isNotEmpty);
    return [
      const Text('3차원 영상 추정값이야. 수치가 확인되어도 올바른 자세인지 판정할 검증된 기준은 없어.',
          style: TextStyle(color: AppColors.pink)),
      const Text(
          '각 관절의 위·아래 값은 주요 관절 각도가 가장 크거나 작은 시점의 값이야. 관절 각도는 세 점 사이의 각도야. 몸통은 중력 방향과의 기울기, 손목 경로는 골반에 대한 양 손목 중점의 이동이야. 어깨 대리지표는 임상적 어깨 가동범위나 견갑 움직임을 뜻하지 않아.'),
      if (reasons.any({
        'joint_support_missing',
        'low_joint_support',
        'tracking_mask_missing',
        'tracking_interpolated',
        'low_detection_support'
      }.contains))
        const Text('일부 관절·추적 근거가 부족해 해당 측정만 보류했어. 확인 가능한 다른 관절 수치는 함께 볼 수 있어.'),
      if (reasons
          .any({'invalid_geometry', 'invalid_baseline_geometry'}.contains))
        const Text('계산할 수 없는 관절값이 있어 해당 측정은 확인 불가야.'),
      if (reasons.contains('requires_baseline_reps'))
        const Text('기준 반복을 모으는 구간이라 변화량 수치는 참고로만 표시하고 비교 판정은 보류했어.'),
      if (reasons.contains('low_baseline_support'))
        const Text('기준 반복의 관절·추적 근거가 부족해 변화량 비교를 보류했어.'),
      if (baselines.isNotEmpty)
        Text(
            '변화량 기준: ${baselines.first.referenceReps.map((i) => '$i회').join(', ')}의 중앙값. 같은 세트 안의 변화이며 권장 자세 기준은 아니야.'),
      if (evidence.metrics.length < 15)
        const Text(
            '일부 측정의 정의나 기준 반복이 이 기록과 맞는지 확인할 수 없어. 해당 수치는 측정 근거 미확인으로 표시했어.'),
    ];
  }

  String _recordedObservation(Map fault) {
    const labels = {
      'symmetryMaxDeg': '좌우 관절각 최대 차이',
      'trunkStdDeg': '몸통 기울기 표준편차',
      'depthDriftDeg': '기준 반복 대비 최소각 변화',
      'romDropDeg': '기준 반복 대비 ROM 감소',
      'tempoDriftRatio': '기준 반복 대비 시간 변화 비율',
    };
    final label = labels[fault['metric']];
    if (label == null) return '잠정 측정 소견';
    return '$label ${_measurement(fault['value'], fault['metric'] == 'tempoDriftRatio' ? '' : '°')}';
  }

  Widget _faultButton(Map fault) {
    final evidence = fault['evidence'];
    final rawTime =
        evidence is List && evidence.isNotEmpty && evidence.first is Map
            ? _finiteNumber((evidence.first as Map)['t'])
            : null;
    final time = rawTime != null && rawTime >= 0 ? rawTime : null;
    final confidence = _finiteNumber(fault['confidence']);
    final support =
        confidence == null ? '검출 지지도 확인 불가' : '${(confidence * 100).round()}%';
    return TextButton(
        onPressed: time == null
            ? null
            : () => onSeek(Duration(milliseconds: (time * 1000).round())),
        child: Text(
            '${_recordedObservation(fault)} · ${time == null ? '측정 시간 확인 불가' : '측정 근거 보기'} (자세 판정 보류 · 검출 지지도 $support)'));
  }
}

class _ChartLegendDot extends StatelessWidget {
  const _ChartLegendDot({required this.color, required this.label});
  final Color color;
  final String label;

  @override
  Widget build(BuildContext context) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
          const SizedBox(width: 4),
          Text(label,
              style: const TextStyle(color: Colors.white60, fontSize: 11)),
        ],
      );
}

class _PelvisSpineRotationPainter extends CustomPainter {
  _PelvisSpineRotationPainter(this.series);
  final List<Map> series;

  @override
  void paint(Canvas canvas, Size size) {
    if (series.length < 2) return;
    final keys = [
      ('pelvicTiltDeg', AppColors.green),
      ('thoraxPelvisFlexionDeg', AppColors.pink),
      ('thoraxPelvisAxialDeg', AppColors.purple),
    ];
    var minV = -15.0;
    var maxV = 15.0;
    for (final pt in series) {
      for (final (k, _) in keys) {
        final v = _finiteNumber(pt[k])?.toDouble();
        if (v != null) {
          if (v < minV) minV = v;
          if (v > maxV) maxV = v;
        }
      }
    }
    final span = (maxV - minV).clamp(10.0, 360.0);
    // Zero reference line
    final zeroY = size.height * (1 - ((0 - minV) / span).clamp(0.0, 1.0));
    canvas.drawLine(
      Offset(0, zeroY),
      Offset(size.width, zeroY),
      Paint()
        ..color = Colors.white.withValues(alpha: 0.14)
        ..strokeWidth = 1,
    );
    for (final (k, color) in keys) {
      final path = Path();
      var started = false;
      for (var i = 0; i < series.length; i++) {
        final v = _finiteNumber(series[i][k])?.toDouble();
        if (v == null) continue;
        final x = size.width * i / (series.length - 1);
        final y = size.height * (1 - ((v - minV) / span).clamp(0.0, 1.0));
        if (!started) {
          path.moveTo(x, y);
          started = true;
        } else {
          path.lineTo(x, y);
        }
      }
      if (started) {
        canvas.drawPath(
          path,
          Paint()
            ..color = color
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2.0
            ..strokeCap = StrokeCap.round
            ..strokeJoin = StrokeJoin.round,
        );
      }
    }
  }

  @override
  bool shouldRepaint(covariant _PelvisSpineRotationPainter old) =>
      old.series != series;
}

String _deepErrorLabel(Object? code) => switch (code?.toString()) {
      'multiple_people' => '영상에 다른 사람이 함께 잡혀 분석하지 못했어.',
      'no_person' => '영상에서 운동하는 사람을 충분히 찾지 못했어.',
      'video_too_long' || 'video_duration' => '영상 길이는 1~60초 사이여야 분석할 수 있어.',
      'video_too_short' => '영상이 너무 짧아(1초 미만) 분석하지 못했어.',
      'video_dimensions' || 'video_unreadable' => '녹화 영상 형식을 읽지 못했어.',
      'video_missing' => '기기에 녹화 영상 파일이 남아 있지 않아.',
      'config_missing' => '심층분석 서버 주소 설정을 확인해 줘.',
      'timeout' => '서버 분석 시간이 초과됐어. 다시 시도해 줘.',
      'weights_missing' => '서버 모델 준비 중이야. 잠시 후 다시 시도해 줘.',
      _ => '심층분석 중 오류가 발생했어.',
    };

Future<void> _openDeepReportScreen(BuildContext context, String jobId) async {
  final landscape = MediaQuery.orientationOf(context) == Orientation.landscape;
  await SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
  if (!context.mounted) return;
  await Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => DeepAnalysisReportScreen(jobId: jobId)));
  if (landscape && context.mounted) {
    await SystemChrome.setPreferredOrientations(
        [DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight]);
  }
}

class DeepAnalysisStatus extends ConsumerWidget {
  const DeepAnalysisStatus(
      {super.key, this.sessionId, this.recordId, this.label});
  final String? sessionId;
  final String? recordId;
  final String? label;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final rows = ref
        .watch(deepAnalysisQueueProvider)
        .values
        .where((row) => sessionId != null
            ? row['sessionId'] == sessionId
            : recordId != null && row['recordId'] == recordId)
        .toList()
      ..sort((a, b) => ((a['setNumber'] as num?)?.toInt() ?? 0)
          .compareTo((b['setNumber'] as num?)?.toInt() ?? 0));
    if (rows.isEmpty) return const SizedBox.shrink();
    final visible = rows.where((row) => row['status'] != 'failed').toList();
    if (visible.isEmpty) {
      return TextButton(
        onPressed: () {
          final firstFailed = rows.first;
          final sid = firstFailed['sessionId'] as String?;
          if (sid != null) {
            ref.read(deepAnalysisQueueProvider.notifier).retrySession(sid);
          }
        },
        child: Text(
          '${label == null ? '' : '$label · '}심층분석 실패',
          style: const TextStyle(fontSize: 12, color: AppColors.pink),
        ),
      );
    }
    final completed = visible
        .where((row) => row['status'] == 'done' && row['jobId'] is String)
        .toList();
    final done = visible.every((row) => row['status'] == 'done');
    final waitingWifi = !done &&
        visible.every((row) =>
            row['status'] == 'waiting' && row['waitingReason'] == 'wifi');
    final statusText = done
        ? '완료'
        : waitingWifi
            ? 'Wi-Fi 대기 중'
            : '심층분석 중…';
    return TextButton(
      onPressed: completed.isEmpty
          ? null
          : completed.length == 1 && done
              ? () => _openDeepReportScreen(
                  context, completed.single['jobId'] as String)
              : () async {
                  await showModalBottomSheet<void>(
                    context: context,
                    backgroundColor: AppColors.grey,
                    builder: (sheetCtx) => SafeArea(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          for (final row in completed)
                            ListTile(
                              title: Text(
                                '${row['setNumber']}세트 심층분석 보기',
                                style: const TextStyle(color: Colors.white),
                              ),
                              trailing: const Icon(
                                Icons.chevron_right_rounded,
                                color: AppColors.green,
                              ),
                              onTap: () {
                                Navigator.pop(sheetCtx);
                                _openDeepReportScreen(
                                    context, row['jobId'] as String);
                              },
                            ),
                        ],
                      ),
                    ),
                  );
                },
      child: Text('${label == null ? '' : '$label · '}$statusText',
          style: TextStyle(
              fontSize: 12,
              color: done
                  ? AppColors.green
                  : waitingWifi
                      ? AppColors.pink
                      : Colors.white70)),
    );
  }
}

class DeepAnalysisSection extends ConsumerWidget {
  const DeepAnalysisSection({super.key, required this.recordId});
  final String? recordId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final rows = ref
        .watch(deepAnalysisQueueProvider)
        .values
        .where((row) => recordId != null && row['recordId'] == recordId)
        .toList()
      ..sort((a, b) => ((a['setNumber'] as num?)?.toInt() ?? 0)
          .compareTo((b['setNumber'] as num?)?.toInt() ?? 0));
    if (rows.isEmpty) return const SizedBox.shrink();
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppColors.grey,
        borderRadius: BorderRadius.circular(22),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            '코리의 3D 심층분석',
            style: TextStyle(
              color: Colors.white,
              fontSize: 16,
              fontWeight: FontWeight.w900,
            ),
          ),
          const SizedBox(height: 8),
          for (final row in rows) _DeepAnalysisSetRow(row: row),
        ],
      ),
    );
  }
}

class _DeepAnalysisSetRow extends ConsumerWidget {
  const _DeepAnalysisSetRow({required this.row});
  final Map<String, dynamic> row;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sessionId = row['sessionId'] as String;
    final setNumber = (row['setNumber'] as num?)?.toInt() ?? 1;
    final status = row['status'] as String? ?? 'waiting';
    final progress = (row['progress'] as num?)?.toInt() ?? 0;
    final waitingReason = row['waitingReason'] as String?;
    final error = row['error'];
    final canRetry = status == 'failed' &&
        ((row['jobId'] is String && row['retryable'] == true) ||
            (row['jobId'] == null &&
                row['videoPath'] is String &&
                row['manifest'] is Map));

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: DeepAnalysisStatus(
                  sessionId: sessionId,
                  label: '$setNumber세트 심층분석',
                ),
              ),
              if (status == 'waiting' && waitingReason == 'wifi')
                TextButton(
                  onPressed: () => ref
                      .read(deepAnalysisQueueProvider.notifier)
                      .uploadNowOnCellular(sessionId),
                  child: const Text(
                    '바로 업로드',
                    style: TextStyle(
                      color: AppColors.green,
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              if (canRetry)
                TextButton(
                  onPressed: () => ref
                      .read(deepAnalysisQueueProvider.notifier)
                      .retrySession(sessionId),
                  child: const Text(
                    '다시 시도',
                    style: TextStyle(
                      color: AppColors.pink,
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
            ],
          ),
          if (status == 'running' && progress > 0 && progress < 100) ...[
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                value: progress / 100,
                minHeight: 4,
                backgroundColor: Colors.white12,
                valueColor: const AlwaysStoppedAnimation(AppColors.green),
              ),
            ),
            const SizedBox(height: 4),
            Text(
              'GPU 3D 분석 진행 중 $progress%',
              style: const TextStyle(color: Colors.white54, fontSize: 11),
            ),
          ] else if (status == 'uploading') ...[
            const Text(
              '세트 영상을 서버로 올리고 있어…',
              style: TextStyle(color: Colors.white54, fontSize: 11),
            ),
          ] else if (status == 'waiting' && waitingReason == 'wifi') ...[
            const Text(
              '8MB가 넘는 영상은 Wi-Fi 연결 시 자동으로 올라가.',
              style: TextStyle(color: Colors.white54, fontSize: 11),
            ),
          ] else if (status == 'failed') ...[
            Text(
              _deepErrorLabel(error),
              style: const TextStyle(color: AppColors.pink, fontSize: 11),
            ),
          ],
        ],
      ),
    );
  }
}
