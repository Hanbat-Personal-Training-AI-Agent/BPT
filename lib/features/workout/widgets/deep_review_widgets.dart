import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../core/theme/app_colors.dart';

/// 심층분석 Review Mode 영상 표시 모드 (§6). 기본값은 원본 영상.
enum DeepOverlayMode { original, skeleton, mesh }

/// 단일 분석 이벤트(자세 개선 필요 또는 SMPL 심층분석 소견).
class DeepReviewEvent {
  const DeepReviewEvent({
    required this.id,
    required this.rep,
    required this.peakSec,
    required this.title,
    required this.coachingCue,
    required this.isSmpl,
    required this.bodyPart,
    this.startSec,
    this.endSec,
    this.confidence,
    this.metricLabel,
    this.detailMetrics = const [],
    this.correctionTip,
    this.improvedInNextRep = false,
  });

  final String id;
  final int rep;
  final double peakSec;
  final double? startSec;
  final double? endSec;
  final String title;
  final String coachingCue;
  final bool isSmpl;
  final String bodyPart;
  final double? confidence;
  final String? metricLabel;
  final List<Map<String, dynamic>> detailMetrics;
  final String? correctionTip;
  final bool improvedInNextRep;

  Duration get position => Duration(milliseconds: (peakSec * 1000).round());

  static num? _fin(Object? v) => v is num && v.isFinite ? v : null;

  static List<DeepReviewEvent> fromReport(Map<String, dynamic> report) {
    final out = <DeepReviewEvent>[];
    void addFrom(List<dynamic>? raw, {required bool isSmpl}) {
      if (raw == null) return;
      for (var i = 0; i < raw.length; i++) {
        final item = raw[i];
        if (item is! Map) continue;
        final peak = _fin(item['peakSec']) ?? _fin(item['startSec']);
        if (peak == null || peak < 0) continue;
        final rep = (item['rep'] as num?)?.toInt() ?? 1;
        final faultId = item['faultId']?.toString() ?? 'event_$i';
        final title = item['title']?.toString() ?? faultId;
        final cue = item['coachingCue']?.toString() ?? '';
        final val = _fin(item['value']);
        final thr = _fin(item['threshold']);
        final unitRaw = item['unit']?.toString() ?? '';
        final unit = unitRaw == 'deg' ? '°' : unitRaw;
        String? metric;
        if (val != null) {
          final vStr = unitRaw == 'ratio'
              ? val.toStringAsFixed(2)
              : val.toStringAsFixed(1);
          final tStr = thr == null
              ? ''
              : ' (기준 ${unitRaw == 'ratio' ? thr.toStringAsFixed(2) : thr.toStringAsFixed(1)}$unit)';
          metric = '$vStr$unit$tStr';
        }
        final details = <Map<String, dynamic>>[];
        if (item['detailMetrics'] is List) {
          for (final d in item['detailMetrics'] as List) {
            if (d is Map) details.add(d.cast<String, dynamic>());
          }
        } else if (val != null) {
          details.add({
            'label': title,
            'value': val,
            'unit': unit,
            'baseline': thr != null
                ? '기준치 ${unitRaw == 'ratio' ? thr.toStringAsFixed(2) : thr.toStringAsFixed(1)}$unit'
                : '반복 내 측정값',
          });
        }
        out.add(DeepReviewEvent(
          id: '${isSmpl ? 'smpl' : 'ex'}_${rep}_${faultId}_${peak.toStringAsFixed(2)}',
          rep: rep,
          peakSec: peak.toDouble(),
          startSec: _fin(item['startSec'])?.toDouble(),
          endSec: _fin(item['endSec'])?.toDouble(),
          title: title,
          coachingCue: cue,
          isSmpl: isSmpl,
          bodyPart: item['bodyPart']?.toString() ?? '',
          confidence: _fin(item['confidence'])?.toDouble(),
          metricLabel: metric,
          detailMetrics: details,
          correctionTip: item['correctionTip']?.toString(),
          improvedInNextRep: item['improvedInNextRep'] == true,
        ));
      }
    }

    addFrom(report['exerciseFindings'] as List?, isSmpl: false);
    final smpl = report['smplKinematics'];
    if (smpl is Map) {
      addFrom(smpl['findings'] as List?, isSmpl: true);
    }
    out.sort((a, b) => a.peakSec.compareTo(b.peakSec));
    return out;
  }
}

/// Review Mode 전용 색상 역할 (§16: BPT 브랜드 토큰 재사용, 역할 분리).
class ReviewPalette {
  static const Color bg = AppColors.black; // #101010
  static const Color surface = AppColors.grey; // #1E1E1E
  static const Color surfaceElevated =
      Color(0xFF2A2A2A); // 카드 안 버튼 (grey + 흰 8%)
  static const Color hairline = Color(0xFF333333);
  static const Color lime = AppColors.green; // #BFED5F (긍정 · 재생 진행 · Primary)
  static const Color lavender = AppColors.purple; // #AC88F6 (SMPL 출처 · 선택 모드)
  static const Color coral = AppColors.red; // 앱 공통 경고색 (실제 개선 필요 자세)
  static const Color textPrimary = AppColors.white;
  // 다른 화면처럼 흰 글씨의 투명도로 위계를 나눈다.
  static const Color textSecondary = Color(0xA6FFFFFF); // 흰 65%
  static const Color textMuted = Color(0x80FFFFFF); // 흰 50%
}

String formatReviewTime(double seconds) {
  if (!seconds.isFinite || seconds < 0) return '0:00';
  final total = seconds.floor();
  return '${total ~/ 60}:${(total % 60).toString().padLeft(2, '0')}';
}

/// 4영역 독립 Review Mode 레이아웃 (§3–§18).
/// 1) 상단 Navigation + Compact Rep & Segmented View Mode
/// 2) 중앙 Video Analysis Viewport (원본 비율 유지 · 국소 분석 그래픽 · 3D 보기 · 종료 요약)
/// 3) 하단 상부 코리 Contextual Feedback 카드 + 상세 분석 확장
/// 4) 하단 통합 Timeline (반복 구간 + 재생 위치 + 클러스터링 이벤트 마커) & Playback Controls
class DeepReviewModeView extends StatelessWidget {
  const DeepReviewModeView({
    super.key,
    required this.report,
    required this.events,
    required this.position,
    required this.duration,
    required this.isPlaying,
    required this.isEnded,
    required this.playbackSpeed,
    required this.overlayMode,
    required this.hasOriginalVideo,
    required this.hasMeshOverlay,
    required this.switchingOverlay,
    required this.autoPauseOnFault,
    required this.activeEvent,
    required this.videoAspectRatio,
    required this.videoSurface,
    required this.onBack,
    required this.onTogglePlayPause,
    required this.onReplay,
    required this.onNextFeedback,
    required this.onPrevFeedback,
    required this.onSelectSpeed,
    required this.onSelectOverlayMode,
    required this.onToggleAutoPause,
    required this.onSeek,
    required this.onSelectEvent,
    this.onOpenSummary,
    this.onDownload,
    this.downloading = false,
  });

  final Map<String, dynamic> report;
  final List<DeepReviewEvent> events;
  final Duration position;
  final Duration duration;
  final bool isPlaying;
  final bool isEnded;
  final double playbackSpeed;
  final DeepOverlayMode overlayMode;
  final bool hasOriginalVideo;
  final bool hasMeshOverlay;
  final bool switchingOverlay;
  final bool autoPauseOnFault;
  final DeepReviewEvent? activeEvent;
  final double videoAspectRatio;
  final Widget videoSurface;
  final VoidCallback onBack;
  final VoidCallback onTogglePlayPause;
  final VoidCallback onReplay;
  final VoidCallback? onNextFeedback;
  final VoidCallback? onPrevFeedback;
  final ValueChanged<double> onSelectSpeed;
  final ValueChanged<DeepOverlayMode> onSelectOverlayMode;
  final VoidCallback onToggleAutoPause;
  final ValueChanged<Duration> onSeek;
  final ValueChanged<DeepReviewEvent> onSelectEvent;
  final VoidCallback? onOpenSummary;
  final VoidCallback? onDownload;
  final bool downloading;

  static const _exNames = {
    'squat': '스쿼트',
    'pushup': '푸시업',
    'barbell-row': '바벨로우',
    'benchpress': '벤치프레스',
    'deadlift': '데드리프트',
  };

  static const _speedChoices = [0.5, 0.75, 1.0, 1.5, 2.0];

  ({String badge, int? repIndex, String phase}) _repContext(
      double curSec, List<Map> reps) {
    if (reps.isEmpty) {
      return (badge: '전체 영상', repIndex: null, phase: '분석 영상');
    }
    final ms = curSec * 1000.0;
    final firstStart = (reps.first['startMs'] as num?)?.toDouble() ?? 0;
    final lastEnd = (reps.last['endMs'] as num?)?.toDouble() ?? 0;
    if (isEnded || (lastEnd > 0 && ms > lastEnd + 250)) {
      return (badge: '종료 구간', repIndex: null, phase: '재생 완료');
    }
    if (ms < firstStart - 150) {
      return (badge: '준비 구간', repIndex: null, phase: '준비 구간');
    }
    for (final r in reps) {
      final s = (r['startMs'] as num?)?.toDouble() ?? 0;
      final e = (r['endMs'] as num?)?.toDouble() ?? 0;
      if (ms >= s && ms <= e) {
        final idx = (r['repIndex'] as num?)?.toInt() ?? 1;
        final total = reps.length;
        return (
          badge: '$idx / $total회',
          repIndex: idx,
          phase: '$idx회째',
        );
      }
    }
    // 반복 사이 구간: 직전 완료 반복을 유지해 0으로 초기화되는 혼동을 막는다 (§4).
    int? prevIdx;
    for (final r in reps) {
      final e = (r['endMs'] as num?)?.toDouble() ?? 0;
      if (ms > e) prevIdx = (r['repIndex'] as num?)?.toInt();
    }
    if (prevIdx != null) {
      return (
        badge: '$prevIdx / ${reps.length}회',
        repIndex: prevIdx,
        phase: '$prevIdx회 완료',
      );
    }
    return (badge: '준비 구간', repIndex: null, phase: '준비 구간');
  }

  Map<String, dynamic>? _matching3dSnapshot(
      double curSec, DeepReviewEvent? ev) {
    final snaps = (report['smpl3dSnapshots'] as List? ?? const [])
        .whereType<Map>()
        .toList();
    if (snaps.isEmpty) return null;
    final targetT = ev?.peakSec ?? curSec;
    Map? best;
    var bestDiff = double.infinity;
    for (final s in snaps) {
      final t = (s['t'] as num?)?.toDouble();
      if (t == null) continue;
      final d = (t - targetT).abs();
      if (d < bestDiff) {
        bestDiff = d;
        best = s;
      }
    }
    if (best != null && bestDiff <= 1.2) {
      return best.cast<String, dynamic>();
    }
    return snaps.first.cast<String, dynamic>();
  }

  @override
  Widget build(BuildContext context) {
    final curSec = position.inMilliseconds / 1000.0;
    final totalSec =
        duration.inMilliseconds > 0 ? duration.inMilliseconds / 1000.0 : 1.0;
    final reps =
        (report['reps'] as List? ?? const []).whereType<Map>().toList();
    final exName = _exNames[report['exerciseId']?.toString()] ?? '운동';
    final repCtx = _repContext(curSec, reps);
    final shownEvent = activeEvent ??
        events.where((e) => (e.peakSec - curSec).abs() <= 0.35).firstOrNull;
    final repHasEvents =
        repCtx.repIndex != null && events.any((e) => e.rep == repCtx.repIndex);
    final isCleanRep =
        repCtx.repIndex != null && shownEvent == null && !repHasEvents;
    final snap3d = _matching3dSnapshot(curSec, shownEvent);

    final safeAspect = videoAspectRatio > 0.2 ? videoAspectRatio : 9 / 16;
    final isPortraitVideo = safeAspect < 1.0;

    return Scaffold(
      backgroundColor: ReviewPalette.bg,
      body: SafeArea(
        child: Column(
          children: [
            // ── ZONE 1: 상단 Navigation (§4) ──
            _buildTopBar(context, exName, snap3d),

            // ── ZONE 2: 중앙 Full-Width Video Analysis Viewport (좌우 여백 없이 크게 표시 + 핀치 줌) (§5, §9, §10) ──
            Expanded(
              child: Container(
                width: double.infinity,
                color: Colors.black,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    ClipRect(
                      child: InteractiveViewer(
                        minScale: 1.0,
                        maxScale: 3.0,
                        child: SizedBox.expand(
                          child: FittedBox(
                            fit:
                                isPortraitVideo ? BoxFit.cover : BoxFit.contain,
                            alignment: isPortraitVideo
                                ? const Alignment(0, 0.14)
                                : Alignment.center,
                            child: SizedBox(
                              width: 1000,
                              height: 1000 / safeAspect,
                              child: Stack(
                                fit: StackFit.expand,
                                children: [
                                  videoSurface,
                                  // 국소 분석 그래픽 (원본/관절/3D Mesh와 동일 좌표계 공유) (§5, §9)
                                  if (shownEvent != null &&
                                      report['overlayTrack'] is Map)
                                    IgnorePointer(
                                      child: CustomPaint(
                                        painter: ContextualAnalysisPainter(
                                          overlayTrack:
                                              (report['overlayTrack'] as Map)
                                                  .cast<String, dynamic>(),
                                          currentSec: curSec,
                                          event: shownEvent,
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                    // 상단 컨텍스트 바: REP + [원본 | 관절 | 3D Mesh] (영상 상단 여백에 슬림 배치)
                    Positioned(
                      left: 0,
                      right: 0,
                      top: 0,
                      child: Container(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [
                              Colors.black.withValues(alpha: 0.56),
                              Colors.transparent,
                            ],
                          ),
                        ),
                        child: _buildContextBar(context, repCtx, reps),
                      ),
                    ),
                    if (switchingOverlay)
                      Container(
                        color: Colors.black45,
                        child: const Center(
                          child: SizedBox(
                            width: 24,
                            height: 24,
                            child: CircularProgressIndicator(
                              strokeWidth: 2.2,
                              color: ReviewPalette.lime,
                            ),
                          ),
                        ),
                      ),
                    // 선택적 3D 시점 보기 버튼 (실제 SMPL 3D 스냅샷 존재 시에만 노출) (§10)
                    if (snap3d != null && !isEnded)
                      Positioned(
                        right: 12,
                        bottom: 12,
                        child: _CompactViewportChip(
                          icon: Icons.threed_rotation_rounded,
                          label: '3D 보기',
                          onTap: () =>
                              _open3dModal(context, snap3d, shownEvent),
                        ),
                      ),
                    // 재생 종료 요약 오버레이 (§17F)
                    if (isEnded)
                      _EndOfVideoOverlay(
                        repCount: reps.length,
                        eventCount: events.length,
                        onReplay: onReplay,
                        onFirstFeedback: events.isEmpty
                            ? null
                            : () => onSelectEvent(events.first),
                        onOpenSummary: onOpenSummary,
                      ),
                  ],
                ),
              ),
            ),

            // ── ZONE 3: 코리의 Contextual Feedback 카드 (영상 아래 독립 영역 · 안정적 높이) (§11, §12) ──
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
              child: _KoriReviewCard(
                event: shownEvent,
                repContext: repCtx,
                isCleanRep: isCleanRep,
                isEnded: isEnded,
                hasEvents: events.isNotEmpty,
                onOpenDetail: () => _openDetailSheet(context, shownEvent),
              ),
            ),

            // ── ZONE 4: 통합 Timeline & Playback Control (§13, §14, §15) ──
            Container(
              color: ReviewPalette.bg,
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ReviewTimelineBar(
                    reps: reps,
                    events: events,
                    activeEvent: shownEvent,
                    currentSec: curSec,
                    totalSec: totalSec,
                    onSeek: onSeek,
                    onSelectEvent: onSelectEvent,
                  ),
                  const SizedBox(height: 8),
                  _buildPlaybackBar(context),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTopBar(
      BuildContext context, String exName, Map<String, dynamic>? snap3d) {
    // 결과·리포트 화면과 같은 헤더: 뒤로가기 화살표 18 + 제목 19/w900.
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 6, 8, 6),
      child: Row(
        children: [
          Semantics(
            label: '뒤로 가기',
            button: true,
            child: GestureDetector(
              onTap: onBack,
              behavior: HitTestBehavior.opaque,
              child: const Padding(
                padding: EdgeInsets.symmetric(vertical: 8),
                child: Icon(Icons.arrow_back_ios_new_rounded,
                    color: Colors.white, size: 18),
              ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              '$exName 심층분석',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 19,
                fontWeight: FontWeight.w900,
              ),
            ),
          ),
          PopupMenuButton<String>(
            tooltip: '더보기',
            color: ReviewPalette.surfaceElevated,
            icon: const Icon(Icons.more_horiz_rounded,
                color: ReviewPalette.textPrimary),
            onSelected: (value) {
              if (value == 'summary') onOpenSummary?.call();
              if (value == 'download') onDownload?.call();
              if (value == '3d' && snap3d != null) {
                _open3dModal(context, snap3d, activeEvent);
              }
            },
            itemBuilder: (_) => [
              if (onOpenSummary != null)
                const PopupMenuItem(
                  value: 'summary',
                  child: Text('전체 분석 요약 · 지표',
                      style: TextStyle(color: Colors.white)),
                ),
              if (snap3d != null)
                const PopupMenuItem(
                  value: '3d',
                  child:
                      Text('3D 시점 보기', style: TextStyle(color: Colors.white)),
                ),
              if (onDownload != null)
                PopupMenuItem(
                  value: 'download',
                  enabled: !downloading,
                  child: Text(downloading ? '영상 준비 중…' : '영상 저장 · 공유',
                      style: const TextStyle(color: Colors.white)),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildContextBar(
    BuildContext context,
    ({String badge, int? repIndex, String phase}) repCtx,
    List<Map> reps,
  ) {
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      child: Row(
        children: [
          // Compact Rep Counter (§4)
          GestureDetector(
            onTap: reps.isEmpty ? null : () => _openRepSheet(context, reps),
            child: Container(
              height: 34,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              decoration: BoxDecoration(
                color: ReviewPalette.bg.withValues(alpha: 0.72),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    repCtx.badge,
                    style: const TextStyle(
                      color: ReviewPalette.textPrimary,
                      fontSize: 13,
                      fontWeight: FontWeight.w800,
                      fontFeatures: [FontFeature.tabularFigures()],
                    ),
                  ),
                  if (reps.isNotEmpty) ...[
                    const SizedBox(width: 3),
                    const Icon(Icons.keyboard_arrow_down_rounded,
                        size: 16, color: ReviewPalette.textSecondary),
                  ],
                ],
              ),
            ),
          ),
          const Spacer(),
          // 3-Option Segmented View Mode Selector (§6: 원본 | 관절 | 3D Mesh)
          Container(
            height: 34,
            padding: const EdgeInsets.all(3),
            decoration: BoxDecoration(
              color: ReviewPalette.bg.withValues(alpha: 0.72),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _SegmentTab(
                  label: '원본',
                  selected: overlayMode == DeepOverlayMode.original,
                  enabled: hasOriginalVideo ||
                      overlayMode == DeepOverlayMode.original,
                  onTap: () => onSelectOverlayMode(DeepOverlayMode.original),
                ),
                _SegmentTab(
                  label: '관절',
                  selected: overlayMode == DeepOverlayMode.skeleton,
                  enabled: true,
                  onTap: () => onSelectOverlayMode(DeepOverlayMode.skeleton),
                ),
                _SegmentTab(
                  label: '3D',
                  selected: overlayMode == DeepOverlayMode.mesh,
                  enabled:
                      hasMeshOverlay || overlayMode == DeepOverlayMode.mesh,
                  onTap: () => onSelectOverlayMode(DeepOverlayMode.mesh),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPlaybackBar(BuildContext context) {
    return Row(
      children: [
        // 자동정지 토글 (§14)
        GestureDetector(
          onTap: onToggleAutoPause,
          child: Container(
            height: 36,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            decoration: BoxDecoration(
              color: autoPauseOnFault
                  ? ReviewPalette.lime.withValues(alpha: 0.14)
                  : ReviewPalette.surfaceElevated,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  autoPauseOnFault
                      ? Icons.pause_circle_filled_rounded
                      : Icons.pause_circle_outline_rounded,
                  size: 16,
                  color: autoPauseOnFault
                      ? ReviewPalette.lime
                      : ReviewPalette.textSecondary,
                ),
                const SizedBox(width: 5),
                Text(
                  '자동 멈춤',
                  style: TextStyle(
                    color: autoPauseOnFault
                        ? ReviewPalette.lime
                        : ReviewPalette.textSecondary,
                    fontSize: 12,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ],
            ),
          ),
        ),
        const Spacer(),
        // 통합 재생 컨트롤 (§13: 이전 피드백 | 재생/일시정지 | 다음 피드백)
        _PlaybackIconButton(
          icon: Icons.skip_previous_rounded,
          semanticLabel: '이전 피드백',
          onTap: onPrevFeedback,
        ),
        const SizedBox(width: 10),
        GestureDetector(
          onTap: isEnded ? onReplay : onTogglePlayPause,
          child: Semantics(
            label: isEnded ? '다시 재생' : (isPlaying ? '일시정지' : '재생'),
            button: true,
            child: Container(
              width: 52,
              height: 52,
              alignment: Alignment.center,
              decoration: const BoxDecoration(
                color: ReviewPalette.lime,
                shape: BoxShape.circle,
              ),
              child: Icon(
                isEnded
                    ? Icons.replay_rounded
                    : (isPlaying
                        ? Icons.pause_rounded
                        : Icons.play_arrow_rounded),
                color: AppColors.black,
                size: 28,
              ),
            ),
          ),
        ),
        const SizedBox(width: 10),
        _PlaybackIconButton(
          icon: Icons.skip_next_rounded,
          semanticLabel: '다음 피드백',
          onTap: onNextFeedback,
        ),
        const Spacer(),
        // 배속 선택 (§14: 0.5x / 0.75x / 1.0x / 1.5x / 2.0x)
        PopupMenuButton<double>(
          tooltip: '재생 배속',
          color: ReviewPalette.surfaceElevated,
          onSelected: onSelectSpeed,
          itemBuilder: (_) => [
            for (final s in _speedChoices)
              PopupMenuItem<double>(
                value: s,
                child: Text(
                  '${s}x',
                  style: TextStyle(
                    color:
                        s == playbackSpeed ? ReviewPalette.lime : Colors.white,
                    fontWeight:
                        s == playbackSpeed ? FontWeight.w800 : FontWeight.w500,
                  ),
                ),
              ),
          ],
          child: Container(
            height: 36,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: ReviewPalette.surfaceElevated,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Text(
              '${playbackSpeed}x',
              style: const TextStyle(
                color: ReviewPalette.textPrimary,
                fontSize: 12,
                fontWeight: FontWeight.w800,
              ),
            ),
          ),
        ),
      ],
    );
  }

  void _openRepSheet(BuildContext context, List<Map> reps) {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: ReviewPalette.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                '반복 구간 이동',
                style: TextStyle(
                  color: ReviewPalette.textPrimary,
                  fontSize: 16,
                  fontWeight: FontWeight.w900,
                ),
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final r in reps)
                    () {
                      final idx = (r['repIndex'] as num?)?.toInt() ?? 1;
                      final startMs = (r['startMs'] as num?)?.toInt() ?? 0;
                      final repEvs = events.where((e) => e.rep == idx).toList();
                      final hasPosture = repEvs.any((e) => !e.isSmpl);
                      final hasSmpl = repEvs.any((e) => e.isSmpl);
                      return ActionChip(
                        backgroundColor: ReviewPalette.surfaceElevated,
                        side: BorderSide(
                          color: hasPosture
                              ? ReviewPalette.coral.withValues(alpha: 0.7)
                              : (hasSmpl
                                  ? ReviewPalette.lavender
                                      .withValues(alpha: 0.7)
                                  : ReviewPalette.hairline),
                        ),
                        label: Text(
                          '$idx회${hasPosture ? ' · 개선' : (hasSmpl ? ' · 3D' : '')}',
                          style: const TextStyle(
                            color: ReviewPalette.textPrimary,
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        onPressed: () {
                          Navigator.pop(ctx);
                          onSeek(Duration(milliseconds: startMs));
                        },
                      );
                    }(),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _openDetailSheet(BuildContext context, DeepReviewEvent? event) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: ReviewPalette.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (_) => DeepDetailAnalysisSheet(
        report: report,
        event: event,
        onSeek: (d) {
          Navigator.pop(context);
          onSeek(d);
        },
      ),
    );
  }

  void _open3dModal(BuildContext context, Map<String, dynamic> snapshot,
      DeepReviewEvent? event) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: ReviewPalette.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (_) => SmplNovelViewModal(
        snapshot: snapshot,
        event: event,
      ),
    );
  }
}

class _SegmentTab extends StatelessWidget {
  const _SegmentTab({
    required this.label,
    required this.selected,
    required this.enabled,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: enabled ? onTap : null,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        padding: const EdgeInsets.symmetric(horizontal: 12),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: selected ? ReviewPalette.lime : Colors.transparent,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: selected
                ? AppColors.black
                : (enabled
                    ? ReviewPalette.textSecondary
                    : ReviewPalette.textMuted),
            fontSize: 12,
            fontWeight: selected ? FontWeight.w800 : FontWeight.w700,
          ),
        ),
      ),
    );
  }
}

class _PlaybackIconButton extends StatelessWidget {
  const _PlaybackIconButton({
    required this.icon,
    required this.semanticLabel,
    required this.onTap,
  });

  final IconData icon;
  final String semanticLabel;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final enabled = onTap != null;
    return Semantics(
      label: semanticLabel,
      button: true,
      enabled: enabled,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(18),
        child: Container(
          width: 40,
          height: 40,
          alignment: Alignment.center,
          decoration: const BoxDecoration(
            color: ReviewPalette.surfaceElevated,
            shape: BoxShape.circle,
          ),
          child: Icon(
            icon,
            size: 21,
            color:
                enabled ? ReviewPalette.textPrimary : ReviewPalette.textMuted,
          ),
        ),
      ),
    );
  }
}

class _CompactViewportChip extends StatelessWidget {
  const _CompactViewportChip({
    required this.icon,
    required this.label,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: ReviewPalette.bg.withValues(alpha: 0.72),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 16, color: ReviewPalette.lime),
            const SizedBox(width: 5),
            Text(
              label,
              style: const TextStyle(
                color: ReviewPalette.textPrimary,
                fontSize: 12,
                fontWeight: FontWeight.w800,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 영상 재생 종료 상태 오버레이 (§17F).
class _EndOfVideoOverlay extends StatelessWidget {
  const _EndOfVideoOverlay({
    required this.repCount,
    required this.eventCount,
    required this.onReplay,
    this.onFirstFeedback,
    this.onOpenSummary,
  });

  final int repCount;
  final int eventCount;
  final VoidCallback onReplay;
  final VoidCallback? onFirstFeedback;
  final VoidCallback? onOpenSummary;

  @override
  Widget build(BuildContext context) {
    return Container(
      color: Colors.black.withValues(alpha: 0.72),
      padding: const EdgeInsets.all(20),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const Icon(Icons.check_circle_outline_rounded,
              color: ReviewPalette.lime, size: 40),
          const SizedBox(height: 10),
          const Text(
            '영상 검토를 마쳤어',
            style: TextStyle(
              color: ReviewPalette.textPrimary,
              fontSize: 19,
              fontWeight: FontWeight.w900,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            '총 $repCount회 분석 · 피드백 포인트 $eventCount건',
            style: const TextStyle(
              color: ReviewPalette.textSecondary,
              fontSize: 13,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 16),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            alignment: WrapAlignment.center,
            children: [
              ElevatedButton.icon(
                onPressed: onReplay,
                style: ElevatedButton.styleFrom(
                  backgroundColor: ReviewPalette.lime,
                  foregroundColor: AppColors.black,
                  minimumSize: const Size(0, 44),
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14)),
                ),
                icon: const Icon(Icons.replay_rounded, size: 17),
                label: const Text('다시 재생',
                    style: TextStyle(fontWeight: FontWeight.w800)),
              ),
              if (onFirstFeedback != null)
                OutlinedButton(
                  onPressed: onFirstFeedback,
                  style: OutlinedButton.styleFrom(
                    foregroundColor: ReviewPalette.textPrimary,
                    minimumSize: const Size(0, 44),
                    side:
                        BorderSide(color: Colors.white.withValues(alpha: 0.3)),
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14)),
                  ),
                  child: const Text('피드백 다시 보기'),
                ),
              if (onOpenSummary != null)
                OutlinedButton(
                  onPressed: onOpenSummary,
                  style: OutlinedButton.styleFrom(
                    foregroundColor: ReviewPalette.lime,
                    minimumSize: const Size(0, 44),
                    side: const BorderSide(color: ReviewPalette.lime),
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14)),
                  ),
                  child: const Text('전체 요약 보기'),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

/// 코리의 Contextual Feedback 카드 (§11, §12: 말풍선은 코칭 내용에 집중, 재생 버튼 없음).
class _KoriReviewCard extends StatelessWidget {
  const _KoriReviewCard({
    required this.event,
    required this.repContext,
    required this.isCleanRep,
    required this.isEnded,
    required this.hasEvents,
    required this.onOpenDetail,
  });

  final DeepReviewEvent? event;
  final ({String badge, int? repIndex, String phase}) repContext;
  final bool isCleanRep;
  final bool isEnded;
  final bool hasEvents;
  final VoidCallback onOpenDetail;

  String get _koriAsset {
    if (event != null) {
      return event!.isSmpl
          ? 'assets/images/character/advice.png'
          : 'assets/images/character/worrying.png';
    }
    if (isCleanRep || isEnded) return 'assets/images/character/cheering.png';
    return 'assets/images/character/considering.png';
  }

  @override
  Widget build(BuildContext context) {
    final ev = event;
    final tagColor = ev != null
        ? (ev.isSmpl ? ReviewPalette.lavender : ReviewPalette.coral)
        : (isCleanRep ? ReviewPalette.lime : ReviewPalette.textSecondary);
    final tagIcon = ev != null
        ? (ev.isSmpl ? Icons.auto_awesome_rounded : Icons.info_outline_rounded)
        : (isCleanRep ? Icons.check_rounded : Icons.analytics_rounded);
    final tagLabel = ev != null
        ? (ev.isSmpl ? '3D 분석' : '자세 개선')
        : (isCleanRep ? '안정적' : '심층 리뷰');

    final headline = ev != null
        ? '${ev.rep}회 · ${ev.title}'
        : (isEnded
            ? '세트 전체 분석 완료'
            : (isCleanRep
                ? '${repContext.phase} · 안정적인 반복'
                : '${repContext.phase} · 코리의 리뷰'));
    final body = ev != null
        ? ev.coachingCue
        : (isEnded
            ? (hasEvents
                ? '아래 타임라인 마커나 상세 분석에서 개선 포인트를 다시 확인할 수 있어.'
                : '전반적으로 안정적인 세트였어. 상세 분석에서 반복별 추이를 확인해 봐.')
            : (isCleanRep
                ? '좋아, 이번 반복은 안정적이었어!'
                : (hasEvents
                    ? '아래 다음 피드백 버튼으로 개선이 필요한 순간을 바로 확인할 수 있어.'
                    : '영상을 재생하며 자세와 3D 관절 변화를 살펴봐.')));

    return Container(
      constraints: const BoxConstraints(minHeight: 92),
      padding: const EdgeInsets.fromLTRB(14, 12, 16, 12),
      // 앱 공통 카드: 회색 바탕 + 반경 22. 소견 종류는 태그 색으로만 구분한다.
      decoration: BoxDecoration(
        color: ReviewPalette.surface,
        borderRadius: BorderRadius.circular(22),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Image.asset(
            _koriAsset,
            width: 52,
            height: 52,
            fit: BoxFit.contain,
            errorBuilder: (_, __, ___) => const SizedBox(width: 52, height: 52),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: AnimatedSwitcher(
              duration: const Duration(milliseconds: 160),
              child: Column(
                key: ValueKey('${ev?.id ?? repContext.badge}_$isEnded'),
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 8, vertical: 3),
                        decoration: BoxDecoration(
                          color: tagColor.withValues(alpha: 0.16),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(tagIcon, size: 13, color: tagColor),
                            const SizedBox(width: 4),
                            Text(
                              tagLabel,
                              style: TextStyle(
                                color: tagColor,
                                fontSize: 11,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const Spacer(),
                      GestureDetector(
                        onTap: onOpenDetail,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 5),
                          decoration: BoxDecoration(
                            color: Colors.white.withValues(alpha: 0.08),
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: const Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                '상세 분석',
                                style: TextStyle(
                                  color: ReviewPalette.lime,
                                  fontSize: 12,
                                  fontWeight: FontWeight.w800,
                                ),
                              ),
                              SizedBox(width: 2),
                              Icon(
                                Icons.chevron_right_rounded,
                                size: 16,
                                color: ReviewPalette.lime,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    headline,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: ReviewPalette.textPrimary,
                      fontSize: 16,
                      fontWeight: FontWeight.w900,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    body,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: ReviewPalette.textSecondary,
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                      height: 1.4,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 3-Lane 피드백 타임라인 (§15: 반복 구간 + 재생 Track + 근접 이벤트 클러스터링).
class ReviewTimelineBar extends StatelessWidget {
  const ReviewTimelineBar({
    super.key,
    required this.reps,
    required this.events,
    required this.activeEvent,
    required this.currentSec,
    required this.totalSec,
    required this.onSeek,
    required this.onSelectEvent,
  });

  final List<Map> reps;
  final List<DeepReviewEvent> events;
  final DeepReviewEvent? activeEvent;
  final double currentSec;
  final double totalSec;
  final ValueChanged<Duration> onSeek;
  final ValueChanged<DeepReviewEvent> onSelectEvent;

  /// 가까운 Timestamp(<= 0.65s) 이벤트를 클러스터로 묶어 마커 겹침을 방지한다 (§15).
  List<List<DeepReviewEvent>> _clusterEvents() {
    if (events.isEmpty) return const [];
    final clusters = <List<DeepReviewEvent>>[];
    for (final ev in events) {
      if (clusters.isEmpty ||
          (ev.peakSec - clusters.last.last.peakSec).abs() > 0.65) {
        clusters.add([ev]);
      } else {
        clusters.last.add(ev);
      }
    }
    return clusters;
  }

  @override
  Widget build(BuildContext context) {
    final safeTotal = totalSec > 0 ? totalSec : 1.0;
    final frac = (currentSec / safeTotal).clamp(0.0, 1.0);
    final clusters = _clusterEvents();

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        // 1) 반복 구간 트랙
        if (reps.isNotEmpty)
          SizedBox(
            height: 18,
            child: LayoutBuilder(
              builder: (context, constraints) {
                final w = constraints.maxWidth;
                return Stack(
                  children: [
                    for (final r in reps)
                      () {
                        final s =
                            ((r['startMs'] as num?)?.toDouble() ?? 0) / 1000.0;
                        final e =
                            ((r['endMs'] as num?)?.toDouble() ?? 0) / 1000.0;
                        final left = (s / safeTotal).clamp(0.0, 1.0) * w;
                        final width =
                            (((e - s) / safeTotal).clamp(0.01, 1.0) * w)
                                .clamp(14.0, w - left);
                        final isCurrent = currentSec >= s && currentSec <= e;
                        final idx = (r['repIndex'] as num?)?.toInt() ?? 1;
                        return Positioned(
                          left: left,
                          width: width - 2,
                          top: 0,
                          bottom: 0,
                          child: Container(
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: isCurrent
                                  ? ReviewPalette.lime.withValues(alpha: 0.20)
                                  : ReviewPalette.surfaceElevated,
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text(
                              '$idx',
                              overflow: TextOverflow.clip,
                              style: TextStyle(
                                color: isCurrent
                                    ? ReviewPalette.lime
                                    : ReviewPalette.textMuted,
                                fontSize: 11,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                          ),
                        );
                      }(),
                  ],
                );
              },
            ),
          ),
        const SizedBox(height: 6),

        // 2) Seek Track + Playhead + 클러스터링된 이벤트 마커
        SizedBox(
          height: 30,
          child: LayoutBuilder(
            builder: (context, constraints) {
              final w = constraints.maxWidth;
              return GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTapDown: (d) {
                  final r = (d.localPosition.dx / w).clamp(0.0, 1.0);
                  onSeek(
                      Duration(milliseconds: (r * safeTotal * 1000).round()));
                },
                onHorizontalDragUpdate: (d) {
                  final r = (d.localPosition.dx / w).clamp(0.0, 1.0);
                  onSeek(
                      Duration(milliseconds: (r * safeTotal * 1000).round()));
                },
                child: Stack(
                  alignment: Alignment.centerLeft,
                  children: [
                    Container(
                      height: 4,
                      decoration: BoxDecoration(
                        color: ReviewPalette.hairline,
                        borderRadius: BorderRadius.circular(4),
                      ),
                    ),
                    // 오류 지속 구간 하이라이트 (duration 있는 이벤트)
                    for (final ev in events)
                      if (ev.startSec != null &&
                          ev.endSec != null &&
                          ev.endSec! > ev.startSec!)
                        Positioned(
                          left: (ev.startSec! / safeTotal).clamp(0.0, 1.0) * w,
                          width: (((ev.endSec! - ev.startSec!) / safeTotal)
                                  .clamp(0.01, 1.0) *
                              w),
                          child: Container(
                            height: 4,
                            color: (ev.isSmpl
                                    ? ReviewPalette.lavender
                                    : ReviewPalette.coral)
                                .withValues(alpha: 0.55),
                          ),
                        ),
                    FractionallySizedBox(
                      widthFactor: frac,
                      child: Container(
                        height: 4,
                        decoration: BoxDecoration(
                          color: ReviewPalette.lime,
                          borderRadius: BorderRadius.circular(4),
                        ),
                      ),
                    ),
                    // Playhead
                    Positioned(
                      left: (frac * w - 5).clamp(0.0, w - 10),
                      child: Container(
                        width: 10,
                        height: 10,
                        decoration: const BoxDecoration(
                          color: ReviewPalette.lime,
                          shape: BoxShape.circle,
                        ),
                      ),
                    ),
                    // 클러스터 이벤트 마커 (넉넉한 28px 터치 영역)
                    for (final cluster in clusters)
                      () {
                        final centerSec = cluster
                                .map((e) => e.peakSec)
                                .reduce((a, b) => a + b) /
                            cluster.length;
                        final isSelected = activeEvent != null &&
                            cluster.any((e) => e.id == activeEvent!.id);
                        final hasPosture = cluster.any((e) => !e.isSmpl);
                        final color = hasPosture
                            ? ReviewPalette.coral
                            : ReviewPalette.lavender;
                        final left =
                            ((centerSec / safeTotal).clamp(0.0, 1.0) * w - 14)
                                .clamp(0.0, w - 28);
                        return Positioned(
                          left: left,
                          width: 28,
                          height: 28,
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: () {
                              if (cluster.length == 1) {
                                onSelectEvent(cluster.first);
                              } else {
                                _openClusterChooser(context, cluster);
                              }
                            },
                            child: Center(
                              child: AnimatedContainer(
                                duration: const Duration(milliseconds: 140),
                                width: cluster.length > 1
                                    ? (isSelected ? 18 : 16)
                                    : (isSelected ? 14 : 10),
                                height: cluster.length > 1
                                    ? (isSelected ? 18 : 16)
                                    : (isSelected ? 14 : 10),
                                alignment: Alignment.center,
                                decoration: BoxDecoration(
                                  color: color,
                                  shape: hasPosture
                                      ? BoxShape.circle
                                      : BoxShape.rectangle,
                                  borderRadius: hasPosture
                                      ? null
                                      : BorderRadius.circular(3),
                                  border: Border.all(
                                    color: isSelected
                                        ? Colors.white
                                        : ReviewPalette.bg,
                                    width: isSelected ? 2 : 1.2,
                                  ),
                                ),
                                child: cluster.length > 1
                                    ? Text(
                                        '${cluster.length}',
                                        style: const TextStyle(
                                          color: AppColors.black,
                                          fontSize: 10,
                                          fontWeight: FontWeight.w900,
                                        ),
                                      )
                                    : null,
                              ),
                            ),
                          ),
                        );
                      }(),
                  ],
                ),
              );
            },
          ),
        ),

        // 3) 시간 & 범례
        Row(
          children: [
            Text(
              '${formatReviewTime(currentSec)} / ${formatReviewTime(safeTotal)}',
              style: const TextStyle(
                color: ReviewPalette.textSecondary,
                fontSize: 12,
                fontWeight: FontWeight.w700,
                fontFeatures: [FontFeature.tabularFigures()],
              ),
            ),
            const Spacer(),
            const _LegendItem(
                color: ReviewPalette.coral, isCircle: true, label: '자세 개선'),
            const SizedBox(width: 10),
            const _LegendItem(
                color: ReviewPalette.lavender, isCircle: false, label: '3D 분석'),
          ],
        ),
      ],
    );
  }

  void _openClusterChooser(
      BuildContext context, List<DeepReviewEvent> cluster) {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: ReviewPalette.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '같은 구간 피드백 (${cluster.length}건)',
                style: const TextStyle(
                  color: ReviewPalette.textPrimary,
                  fontSize: 16,
                  fontWeight: FontWeight.w900,
                ),
              ),
              const SizedBox(height: 8),
              for (final ev in cluster)
                ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(
                    ev.isSmpl
                        ? Icons.auto_awesome_rounded
                        : Icons.info_outline_rounded,
                    color: ev.isSmpl
                        ? ReviewPalette.lavender
                        : ReviewPalette.coral,
                    size: 18,
                  ),
                  title: Text(
                    '${ev.rep}회 · ${ev.title}',
                    style: const TextStyle(
                        color: ReviewPalette.textPrimary,
                        fontSize: 14,
                        fontWeight: FontWeight.w700),
                  ),
                  subtitle: Text(
                    formatReviewTime(ev.peakSec),
                    style: const TextStyle(
                        color: ReviewPalette.textSecondary, fontSize: 12),
                  ),
                  onTap: () {
                    Navigator.pop(ctx);
                    onSelectEvent(ev);
                  },
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _LegendItem extends StatelessWidget {
  const _LegendItem({
    required this.color,
    required this.isCircle,
    required this.label,
  });

  final Color color;
  final bool isCircle;
  final String label;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 8,
          height: 8,
          decoration: BoxDecoration(
            color: color,
            shape: isCircle ? BoxShape.circle : BoxShape.rectangle,
            borderRadius: isCircle ? null : BorderRadius.circular(2),
          ),
        ),
        const SizedBox(width: 4),
        Text(
          label,
          style: const TextStyle(
            color: ReviewPalette.textSecondary,
            fontSize: 11,
            fontWeight: FontWeight.w700,
          ),
        ),
      ],
    );
  }
}

/// 국소 Contextual Analysis Graphic Painter (§9: 실제 `overlayTrack` 2D 좌표 기반).
/// 전신 오버레이 대신 현재 이벤트 부위의 기준축·방향·호만 차분하게 표시한다.
class ContextualAnalysisPainter extends CustomPainter {
  ContextualAnalysisPainter({
    required this.overlayTrack,
    required this.currentSec,
    required this.event,
  });

  final Map<String, dynamic> overlayTrack;
  final double currentSec;
  final DeepReviewEvent event;

  Map<int, Offset> _jointsAt(Size size) {
    final frames = (overlayTrack['frames'] as List? ?? const []);
    if (frames.isEmpty) return const {};
    Map? nearest;
    var best = double.infinity;
    for (final f in frames) {
      if (f is! Map) continue;
      final t = (f['t'] as num?)?.toDouble();
      if (t == null) continue;
      final d = (t - currentSec).abs();
      if (d < best) {
        best = d;
        nearest = f;
      }
    }
    if (nearest == null || nearest['j'] is! Map) return const {};
    final raw = nearest['j'] as Map;
    final out = <int, Offset>{};
    for (final e in raw.entries) {
      final k = int.tryParse(e.key.toString());
      final v = e.value;
      if (k != null && v is List && v.length >= 2) {
        final nx = (v[0] as num).toDouble();
        final ny = (v[1] as num).toDouble();
        out[k] = Offset(nx * size.width, ny * size.height);
      }
    }
    return out;
  }

  @override
  void paint(Canvas canvas, Size size) {
    final j = _jointsAt(size);
    if (j.isEmpty) return;

    final s = (size.width / 360.0).clamp(0.75, 4.0);
    final accent = event.isSmpl ? ReviewPalette.lavender : ReviewPalette.coral;
    final bp = event.bodyPart;

    final accentPaint = Paint()
      ..color = accent.withValues(alpha: 0.90)
      ..strokeWidth = 2.6 * s
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;

    final refPaint = Paint()
      ..color = Colors.white.withValues(alpha: 0.60)
      ..strokeWidth = 1.6 * s
      ..style = PaintingStyle.stroke;

    // 1) 골반 후방 경사 / Butt Wink 후보: 골반 영역 강조 + 골반축 & 하부 몸통 분절 분리 표시
    if (bp == 'pelvis_spine' || bp == 'spine') {
      final lh = j[11], rh = j[12], ls = j[5], rs = j[6];
      if (lh != null && rh != null) {
        final pelvisMid = Offset((lh.dx + rh.dx) / 2, (lh.dy + rh.dy) / 2);
        // 국소 골반 강조 링 (낮은 강도)
        canvas.drawCircle(
          pelvisMid,
          24 * s,
          Paint()
            ..color = accent.withValues(alpha: 0.16)
            ..style = PaintingStyle.fill,
        );
        canvas.drawLine(lh, rh, accentPaint);
        // 회전 방향 호
        canvas.drawArc(
          Rect.fromCircle(center: pelvisMid, radius: 24 * s),
          -math.pi * 0.75,
          math.pi * 0.65,
          false,
          accentPaint,
        );
        if (ls != null && rs != null) {
          final shMid = Offset((ls.dx + rs.dx) / 2, (ls.dy + rs.dy) / 2);
          final lowerTrunk = Offset(
            pelvisMid.dx + (shMid.dx - pelvisMid.dx) * 0.48,
            pelvisMid.dy + (shMid.dy - pelvisMid.dy) * 0.48,
          );
          canvas.drawLine(pelvisMid, lowerTrunk, refPaint);
        }
      }
      return;
    }

    // 2) 뒤꿈치 들림: 발 접촉 기준선 + 들림 방향 표시
    if (bp == 'ankle' || bp == 'foot') {
      for (final idx in const [15, 16]) {
        final ankle = j[idx];
        if (ankle == null) continue;
        final groundY = ankle.dy + 16 * s;
        canvas.drawLine(
          Offset(ankle.dx - 22 * s, groundY),
          Offset(ankle.dx + 22 * s, groundY),
          refPaint,
        );
        canvas.drawLine(
          Offset(ankle.dx, groundY),
          Offset(ankle.dx, ankle.dy),
          accentPaint,
        );
        canvas.drawCircle(
          ankle,
          5 * s,
          Paint()..color = accent.withValues(alpha: 0.92),
        );
      }
      return;
    }

    // 3) 몸통 기울기: 실제 몸통 축 + 중력 수직 기준선 + 각도 호
    if (bp == 'torso' || bp == 'chest') {
      final lh = j[11], rh = j[12], ls = j[5], rs = j[6];
      if (lh != null && rh != null && ls != null && rs != null) {
        final hip = Offset((lh.dx + rh.dx) / 2, (lh.dy + rh.dy) / 2);
        final sh = Offset((ls.dx + rs.dx) / 2, (ls.dy + rs.dy) / 2);
        final len = (sh - hip).distance.clamp(24.0 * s, 180.0 * s);
        // 중력 수직 기준선
        canvas.drawLine(hip, Offset(hip.dx, hip.dy - len), refPaint);
        // 실제 몸통 축
        canvas.drawLine(hip, sh, accentPaint);
        final trunkAngle = math.atan2(sh.dy - hip.dy, sh.dx - hip.dx);
        const vertAngle = -math.pi / 2;
        canvas.drawArc(
          Rect.fromCircle(center: hip, radius: 26 * s),
          vertAngle,
          trunkAngle - vertAngle,
          false,
          accentPaint,
        );
      }
      return;
    }

    // 4) 무릎 안쪽 이동: 관측 무릎 위치 + 고관절–발목 기준선
    if (bp == 'knee') {
      for (final pair in const [(11, 13, 15), (12, 14, 16)]) {
        final hip = j[pair.$1], knee = j[pair.$2], ankle = j[pair.$3];
        if (hip == null || knee == null || ankle == null) continue;
        canvas.drawLine(hip, ankle, refPaint);
        canvas.drawCircle(
          knee,
          8 * s,
          Paint()
            ..color = accent.withValues(alpha: 0.25)
            ..style = PaintingStyle.fill,
        );
        canvas.drawCircle(knee, 4 * s, Paint()..color = accent);
      }
    }
  }

  @override
  bool shouldRepaint(covariant ContextualAnalysisPainter old) =>
      old.currentSec != currentSec || old.event.id != event.id;
}

/// 확장 상세 분석 시트 (§12, §17E: 실제 검증된 측정값 · 기준 자세 · 신뢰도 · 분석 한계).
class DeepDetailAnalysisSheet extends StatelessWidget {
  const DeepDetailAnalysisSheet({
    super.key,
    required this.report,
    required this.event,
    required this.onSeek,
  });

  final Map<String, dynamic> report;
  final DeepReviewEvent? event;
  final ValueChanged<Duration> onSeek;

  static String _formatMetricValue(dynamic value, dynamic unit) {
    final u = unit?.toString() ?? '';
    if (value is int) return '$value$u';
    if (value is num) {
      final formatted =
          u == 'ratio' ? value.toStringAsFixed(2) : value.toStringAsFixed(1);
      return '$formatted$u';
    }
    return '${value ?? ''}$u';
  }

  @override
  Widget build(BuildContext context) {
    final smpl = report['smplKinematics'] is Map
        ? (report['smplKinematics'] as Map).cast<String, dynamic>()
        : const <String, dynamic>{};
    final limitations =
        (smpl['limitations'] as List? ?? const []).whereType<String>().toList();
    final shape = report['bodyShape'] is Map
        ? (report['bodyShape'] as Map).cast<String, dynamic>()
        : const <String, dynamic>{};
    final ev = event;

    return SafeArea(
      child: DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.56,
        minChildSize: 0.35,
        maxChildSize: 0.85,
        builder: (_, controller) => ListView(
          controller: controller,
          padding: const EdgeInsets.fromLTRB(18, 12, 18, 24),
          children: [
            Center(
              child: Container(
                width: 36,
                height: 4,
                margin: const EdgeInsets.only(bottom: 14),
                decoration: BoxDecoration(
                  color: ReviewPalette.hairline,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            Text(
              ev != null ? '${ev.rep}회 · ${ev.title}' : '심층분석 상세 지표',
              style: const TextStyle(
                color: ReviewPalette.textPrimary,
                fontSize: 19,
                fontWeight: FontWeight.w900,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              shape['source'] == 'calibration'
                  ? '내 체형으로 만든 3D 모델 기준'
                  : '영상에서 추정한 3D 체형 기준',
              style: const TextStyle(
                  color: ReviewPalette.textSecondary,
                  fontSize: 13,
                  fontWeight: FontWeight.w600),
            ),
            if (ev != null) ...[
              const SizedBox(height: 14),
              for (final m in ev.detailMetrics)
                Container(
                  margin: const EdgeInsets.only(bottom: 8),
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.06),
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              m['label']?.toString() ?? '',
                              style: const TextStyle(
                                color: ReviewPalette.textPrimary,
                                fontSize: 14,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                          Text(
                            _formatMetricValue(m['value'], m['unit']),
                            style: const TextStyle(
                              color: ReviewPalette.lime,
                              fontSize: 18,
                              fontWeight: FontWeight.w900,
                            ),
                          ),
                        ],
                      ),
                      if (m['baseline'] is String) ...[
                        const SizedBox(height: 4),
                        Text(
                          m['baseline'] as String,
                          style: const TextStyle(
                              color: ReviewPalette.textMuted,
                              fontSize: 12,
                              height: 1.4),
                        ),
                      ],
                    ],
                  ),
                ),
              Row(
                children: [
                  Text(
                    '발생 시점 ${formatReviewTime(ev.peakSec)}',
                    style: const TextStyle(
                        color: ReviewPalette.textSecondary,
                        fontSize: 13,
                        fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(width: 12),
                  if (ev.confidence != null)
                    Text(
                      '관측 신뢰도 ${(ev.confidence! * 100).round()}%',
                      style: const TextStyle(
                          color: ReviewPalette.textSecondary,
                          fontSize: 13,
                          fontWeight: FontWeight.w600),
                    ),
                ],
              ),
              if (ev.correctionTip != null && ev.correctionTip!.isNotEmpty) ...[
                const SizedBox(height: 14),
                const Text(
                  '교정 방향',
                  style: TextStyle(
                    color: ReviewPalette.textPrimary,
                    fontSize: 16,
                    fontWeight: FontWeight.w900,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  ev.correctionTip!,
                  style: const TextStyle(
                    color: ReviewPalette.textPrimary,
                    fontSize: 14,
                    fontWeight: FontWeight.w500,
                    height: 1.5,
                  ),
                ),
              ],
            ],
            if (limitations.isNotEmpty) ...[
              const SizedBox(height: 18),
              const Text(
                '관측 한계 및 참고 사항',
                style: TextStyle(
                  color: ReviewPalette.textSecondary,
                  fontSize: 13,
                  fontWeight: FontWeight.w800,
                ),
              ),
              const SizedBox(height: 6),
              for (final lim in limitations)
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Text(
                    '• $lim',
                    style: const TextStyle(
                      color: ReviewPalette.textMuted,
                      fontSize: 12,
                      height: 1.45,
                    ),
                  ),
                ),
            ],
          ],
        ),
      ),
    );
  }
}

/// 선택적 3D 분석 보기 모달 (§10: 실제 추정된 SMPL 3D 스냅샷의 Novel View 회전·확대).
class SmplNovelViewModal extends StatefulWidget {
  const SmplNovelViewModal({
    super.key,
    required this.snapshot,
    this.event,
  });

  final Map<String, dynamic> snapshot;
  final DeepReviewEvent? event;

  @override
  State<SmplNovelViewModal> createState() => _SmplNovelViewModalState();
}

class _SmplNovelViewModalState extends State<SmplNovelViewModal> {
  double _yawDeg = 55; // 기본 사선/측면 시점으로 골반·몸통 회전 확인 용이
  double _pitchDeg = 10;
  double _zoom = 1.0;

  @override
  Widget build(BuildContext context) {
    // 서버 문구(Novel View 등 전문 용어) 대신 앱 말투로 같은 뜻을 보여 준다.
    const disclaimer = '영상에서 추정한 3D 자세를 다른 각도에서 본 모습이야.';
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 36,
              height: 4,
              margin: const EdgeInsets.only(bottom: 12),
              decoration: BoxDecoration(
                color: ReviewPalette.hairline,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            Row(
              children: [
                const Text(
                  '3D 시점 보기',
                  style: TextStyle(
                    color: ReviewPalette.textPrimary,
                    fontSize: 19,
                    fontWeight: FontWeight.w900,
                  ),
                ),
                const Spacer(),
                Text(
                  formatReviewTime(
                      (widget.snapshot['t'] as num?)?.toDouble() ?? 0),
                  style: const TextStyle(
                      color: ReviewPalette.lime,
                      fontSize: 13,
                      fontWeight: FontWeight.w800),
                ),
              ],
            ),
            const SizedBox(height: 10),
            GestureDetector(
              onPanUpdate: (d) => setState(() {
                _yawDeg = (_yawDeg + d.delta.dx * 0.7) % 360;
                _pitchDeg = (_pitchDeg + d.delta.dy * 0.4).clamp(-45.0, 45.0);
              }),
              child: Container(
                height: 280,
                width: double.infinity,
                decoration: BoxDecoration(
                  color: ReviewPalette.bg,
                  borderRadius: BorderRadius.circular(18),
                ),
                child: CustomPaint(
                  painter: _Smpl3dSnapshotPainter(
                    snapshot: widget.snapshot,
                    yawRad: _yawDeg * math.pi / 180.0,
                    pitchRad: _pitchDeg * math.pi / 180.0,
                    zoom: _zoom,
                    highlightBodyPart: widget.event?.bodyPart ??
                        widget.snapshot['bodyPart']?.toString() ??
                        '',
                    isSmpl: widget.event?.isSmpl ?? true,
                  ),
                ),
              ),
            ),
            const SizedBox(height: 10),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                for (final preset in const [
                  ('정면', 0.0),
                  ('측면', 90.0),
                  ('후면', 180.0),
                ])
                  OutlinedButton(
                    onPressed: () => setState(() => _yawDeg = preset.$2),
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size(64, 40),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10)),
                      foregroundColor: (_yawDeg - preset.$2).abs() < 15
                          ? AppColors.black
                          : ReviewPalette.textSecondary,
                      backgroundColor: (_yawDeg - preset.$2).abs() < 15
                          ? ReviewPalette.lime
                          : ReviewPalette.surfaceElevated,
                      side: BorderSide.none,
                    ),
                    child: Text(preset.$1,
                        style: const TextStyle(
                            fontSize: 13, fontWeight: FontWeight.w800)),
                  ),
                IconButton(
                  tooltip: '확대',
                  onPressed: () =>
                      setState(() => _zoom = (_zoom + 0.2).clamp(0.8, 1.8)),
                  icon: const Icon(Icons.zoom_in_rounded,
                      color: ReviewPalette.textPrimary),
                ),
                IconButton(
                  tooltip: '축소',
                  onPressed: () =>
                      setState(() => _zoom = (_zoom - 0.2).clamp(0.8, 1.8)),
                  icon: const Icon(Icons.zoom_out_rounded,
                      color: ReviewPalette.textPrimary),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              disclaimer,
              textAlign: TextAlign.center,
              style:
                  const TextStyle(color: ReviewPalette.textMuted, fontSize: 12),
            ),
          ],
        ),
      ),
    );
  }
}

class _Smpl3dSnapshotPainter extends CustomPainter {
  _Smpl3dSnapshotPainter({
    required this.snapshot,
    required this.yawRad,
    required this.pitchRad,
    required this.zoom,
    required this.highlightBodyPart,
    required this.isSmpl,
  });

  final Map<String, dynamic> snapshot;
  final double yawRad;
  final double pitchRad;
  final double zoom;
  final String highlightBodyPart;
  final bool isSmpl;

  static const _h36mBones = [
    (0, 1),
    (1, 2),
    (2, 3),
    (0, 4),
    (4, 5),
    (5, 6),
    (0, 7),
    (7, 8),
    (8, 9),
    (9, 10),
    (8, 11),
    (11, 12),
    (12, 13),
    (8, 14),
    (14, 15),
    (15, 16),
  ];

  int get _targetRegionCode => switch (highlightBodyPart) {
        'pelvis_spine' || 'spine' || 'hip' => 1,
        'torso' || 'chest' => 2,
        'knee' => 3,
        'ankle' || 'foot' => 4,
        'shoulder' || 'elbow' => 5,
        _ => -1,
      };

  Offset _project(List pt, Size size) {
    final x0 = (pt[0] as num).toDouble();
    final y0 = (pt[1] as num).toDouble();
    final z0 = (pt[2] as num).toDouble();
    final cy = math.cos(yawRad), sy = math.sin(yawRad);
    final x1 = x0 * cy + z0 * sy;
    final z1 = -x0 * sy + z0 * cy;
    final cp = math.cos(pitchRad), sp = math.sin(pitchRad);
    final y2 = y0 * cp - z1 * sp;
    final scale = math.min(size.width, size.height) * 0.44 * zoom;
    return Offset(size.width / 2 + x1 * scale, size.height * 0.54 - y2 * scale);
  }

  @override
  void paint(Canvas canvas, Size size) {
    final accent = isSmpl ? ReviewPalette.lavender : ReviewPalette.coral;
    final targetCode = _targetRegionCode;

    // 1) Subsampled real estimated SMPL body surface vertices
    final verts = snapshot['verts'] as List?;
    final regions = snapshot['regions'] as List?;
    if (verts != null) {
      final baseP = Paint()..color = const Color(0x55B8C0CC);
      final hiP = Paint()..color = accent.withValues(alpha: 0.72);
      for (var i = 0; i < verts.length; i++) {
        final v = verts[i];
        if (v is! List || v.length < 3) continue;
        final isHi = regions != null &&
            i < regions.length &&
            (regions[i] as num).toInt() == targetCode;
        canvas.drawCircle(
            _project(v, size), isHi ? 2.6 : 1.7, isHi ? hiP : baseP);
      }
    }

    // 2) Estimated SMPL H36M-17 3D skeleton
    final joints = snapshot['joints'] as List?;
    if (joints == null || joints.length < 17) return;
    final pts = [for (final j in joints) _project(j as List, size)];
    final bonePaint = Paint()
      ..color = Colors.white.withValues(alpha: 0.75)
      ..strokeWidth = 2.0
      ..strokeCap = StrokeCap.round;
    final hiBonePaint = Paint()
      ..color = accent
      ..strokeWidth = 3.0
      ..strokeCap = StrokeCap.round;

    for (final (a, b) in _h36mBones) {
      final isTrunk = (a == 0 && b == 7) || (a == 7 && b == 8);
      final isLeg = (a == 2 && b == 3) || (a == 5 && b == 6);
      final hi = (targetCode == 1 && isTrunk) ||
          (targetCode == 2 && isTrunk) ||
          (targetCode == 4 && isLeg);
      canvas.drawLine(pts[a], pts[b], hi ? hiBonePaint : bonePaint);
    }
  }

  @override
  bool shouldRepaint(covariant _Smpl3dSnapshotPainter old) =>
      old.yawRad != yawRad || old.pitchRad != pitchRad || old.zoom != zoom;
}
