import 'dart:io';
import 'dart:math' as math;

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:gal/gal.dart';
import 'package:go_router/go_router.dart';
import 'package:path_provider/path_provider.dart';
import 'package:screenshot/screenshot.dart';
import 'package:share_plus/share_plus.dart';
import 'package:video_player/video_player.dart';

import '../../../core/constants/route_constants.dart';
import '../../../core/i18n/locale_provider.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_theme.dart';
import '../../../data/dto/workout_metadata_dto.dart';
import '../../../services/workout_records_service.dart';
import '../data/kori_feedback_lines.dart';
import '../data/workout_evidence.dart';
import '../data/workout_result_evidence.dart';
import 'deep_analysis_report_screen.dart';

const _monthsEn = [
  'Jan',
  'Feb',
  'Mar',
  'Apr',
  'May',
  'Jun',
  'Jul',
  'Aug',
  'Sep',
  'Oct',
  'Nov',
  'Dec',
];
const _weekdaysKo = ['월', '화', '수', '목', '금', '토', '일'];
const _weekdaysEn = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];

/// 운동한 날짜·시각 라벨. 예) `9월 9일 (수) 오후 3:20`, `Wed, Sep 9, 3:20 PM`
String _formatWorkoutDateTime(DateTime date, bool isKo) {
  final hour12raw = date.hour % 12;
  final hour12 = hour12raw == 0 ? 12 : hour12raw;
  final minute = date.minute.toString().padLeft(2, '0');
  final isAm = date.hour < 12;
  if (isKo) {
    final period = isAm ? '오전' : '오후';
    return '${date.month}월 ${date.day}일 (${_weekdaysKo[date.weekday - 1]}) '
        '$period $hour12:$minute';
  }
  final period = isAm ? 'AM' : 'PM';
  return '${_weekdaysEn[date.weekday - 1]}, ${_monthsEn[date.month - 1]} '
      '${date.day}, $hour12:$minute $period';
}

String _groupThousands(num n) {
  final raw = n.abs().toString();
  if (raw.contains('e')) return n.toString();
  final parts = raw.split('.');
  final digits = parts.first;
  final fraction = parts.length > 1 && parts[1] != '0' ? '.${parts[1]}' : '';
  final buf = StringBuffer();
  for (var i = 0; i < digits.length; i++) {
    if (i > 0 && (digits.length - i) % 3 == 0) buf.write(',');
    buf.write(digits[i]);
  }
  return (n < 0 ? '-' : '') + buf.toString() + fraction;
}

class WorkoutResultScreen extends ConsumerStatefulWidget {
  const WorkoutResultScreen({super.key, required this.result});
  final Map<String, dynamic> result;

  @override
  ConsumerState<WorkoutResultScreen> createState() =>
      _WorkoutResultScreenState();
}

class _WorkoutResultScreenState extends ConsumerState<WorkoutResultScreen>
    with SingleTickerProviderStateMixin {
  late AnimationController _animCtrl;
  late Animation<double> _fadeAnim;
  final _screenshotController = ScreenshotController();

  @override
  void initState() {
    super.initState();
    _animCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 500),
    );
    _fadeAnim = CurvedAnimation(parent: _animCtrl, curve: Curves.easeOut);
    _animCtrl.forward();

    final isHistory = widget.result['isHistory'] as bool? ?? false;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!isHistory) {
        _saveRecord();
      }
    });
  }

  /// Transmits strictly lightweight On-Device AI Metadata to Spring Boot
  Future<void> _saveRecord() async {
    final r = widget.result;
    final dto = WorkoutMetadataRequestDto(
      weightKg: _heaviestSetWeightKg(),
      weightRecorded:
          WorkoutResultEvidence.fromResult(r).recordedWeightKg != null,
      clientRecordId: r['clientRecordId'] as String? ?? newClientRecordId(),
      exerciseId: r['exerciseId'] as String? ?? 'squat',
      exerciseName: r['exerciseName'] as String? ?? 'Squat',
      date: DateTime.now(),
      totalReps: r['totalReps'] as int? ?? 0,
      correctReps: r['correctReps'] as int? ?? 0,
      incorrectReps: r['incorrectReps'] as int? ?? 0,
      durationSeconds: r['elapsedSeconds'] as int? ?? 0,
      postureScore: (r['postureScore'] as num?)?.toDouble(),
      poseMetricsSummary:
          WorkoutEvidence.summaryObject(r['poseMetricsSummary']),
      feedbackNotes: (r['feedbackHistory'] as List?)?.cast<String>() ?? [],
      targetReps: r['targetReps'] as int? ?? 0,
      targetSets: r['targetSets'] as int? ?? 1,
      setsDetail: _setsDetail(),
      feedbackCounts: (r['feedbackCounts'] as Map?)?.map(
              (k, v) => MapEntry(k.toString(), (v as num?)?.toInt() ?? 0)) ??
          const {},
    );

    await ref.read(workoutRecordsProvider.notifier).addMetadataRecord(dto);
  }

  /// 운동 화면이 넘긴 세트별 기록(`setResults`)을 서버 setsDetail 로 바꾼다.
  List<WorkoutSetDetail> _setsDetail() {
    final records = WorkoutResultEvidence.fromResult(widget.result).sets;
    return [
      for (final record in records)
        WorkoutSetDetail(
          setNumber: record.number,
          reps: record.reps,
          weightKg: record.weightKg?.toDouble(),
          warningEvents: record.warningEvents,
          videoLocalPath: record.localVideoPath,
          videoRemoteUrl: record.remoteVideoUrl,
        ),
    ];
  }

  /// 기록에는 무게를 하나만 저장하므로, 세트마다 무게가 다르면 가장 무거운
  /// 세트의 무게를 대표값으로 쓴다. 누락은 기존 wire의 0 자리표시자로
  /// 유지하며 운동별 데모 무게를 실제 기록으로 저장하지 않는다.
  double _heaviestSetWeightKg() =>
      WorkoutResultEvidence.fromResult(widget.result)
          .recordedWeightKg
          ?.toDouble() ??
      0;

  Future<void> _onSharePressed() async {
    try {
      final bytes = await _screenshotController.capture(pixelRatio: 3);
      if (bytes == null) return;
      await Share.shareXFiles([
        XFile.fromData(bytes,
            name: 'bpt_workout_result.png', mimeType: 'image/png'),
      ]);
    } catch (_) {
      // 공유 시트를 열지 못해도 화면 이용에는 지장이 없으므로 조용히 무시한다.
    }
  }

  @override
  void dispose() {
    _animCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = ref.watch(appStringsProvider);
    final isKo = s.locale == 'ko';
    final r = widget.result;

    final isHistory = r['isHistory'] as bool? ?? false;
    final date = r['date'] as DateTime? ?? DateTime.now();
    final exerciseName = isKo
        ? (r['exerciseNameKr'] as String? ?? r['exerciseName'] as String? ?? '')
        : (r['exerciseName'] as String? ?? '');

    final totalReps = r['totalReps'] as int? ?? 0;
    final elapsedSec = r['elapsedSeconds'] as int? ?? 0;
    final targetReps = r['targetReps'] as int? ?? 0;
    final evidence = WorkoutResultEvidence.fromResult(r);
    final setRecords = evidence.sets;
    final recordedMistakes = sortedRecordedMistakes(r['feedbackCounts']);

    final achievementPct =
        WorkoutEvidence.completionPercent(totalReps, targetReps);
    final achieved = achievementPct == 100;

    final historyTitle = _formatWorkoutDateTime(date, isKo);

    return Theme(
      data: AppTheme.darkTheme,
      child: Scaffold(
        backgroundColor: AppColors.black,
        body: SafeArea(
          bottom: false,
          child: Column(
            children: [
              _Header(
                isHistory: isHistory,
                isKo: isKo,
                historyTitle: historyTitle,
                onShare: _onSharePressed,
              ),
              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
                  child: FadeTransition(
                    opacity: _fadeAnim,
                    child: Screenshot(
                      controller: _screenshotController,
                      child: ColoredBox(
                        color: AppColors.black,
                        child: Padding(
                          padding: const EdgeInsets.only(top: 12),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              _HeroCard(
                                isKo: isKo,
                                date: date,
                                exerciseName: exerciseName,
                                achieved: achieved,
                                achievementPct: achievementPct,
                              ),
                              const SizedBox(height: 8),
                              Text(
                                  isKo
                                      ? '전체 자세 판정: 미확인 · 완료율은 수행 횟수 기준'
                                      : 'Overall form unassessed · completion uses performed reps',
                                  style: TextStyle(
                                      color:
                                          Colors.white.withValues(alpha: 0.65),
                                      fontSize: 12)),
                              const SizedBox(height: 16),
                              _StatsRow(
                                isKo: isKo,
                                sets: evidence.completedSets,
                                totalReps: totalReps,
                                volume: evidence.volumeKg,
                                elapsedSec: elapsedSec,
                              ),
                              const SizedBox(height: 16),
                              _SetRecordsCard(
                                isKo: isKo,
                                records: setRecords,
                                complete: evidence.completeBreakdown,
                              ),
                              if (recordedMistakes.isNotEmpty) ...[
                                const SizedBox(height: 16),
                                _WarningBreakdownCard(
                                  isKo: isKo,
                                  mistakes: recordedMistakes,
                                ),
                              ],
                              const SizedBox(height: 16),
                              _FeedbackCard(
                                isKo: isKo,
                                records: setRecords,
                                complete: evidence.completeBreakdown,
                                mistakes: recordedMistakes,
                              ),
                              const SizedBox(height: 16),
                              _ReplaySection(isKo: isKo, records: setRecords),
                              const SizedBox(height: 16),
                              DeepAnalysisSection(
                                  recordId: r['clientRecordId'] as String?),
                            ],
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
        bottomNavigationBar: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
            child: _BottomActions(
              isKo: isKo,
              onOtherWorkout: () =>
                  context.go(RouteConstants.exerciseSelection),
              onViewReport: () => context.go(RouteConstants.report),
            ),
          ),
        ),
      ),
    );
  }
}

// ── Header (고정, 스크롤 영향 없음) ─────────────────────────────────────────
class _Header extends StatelessWidget {
  const _Header({
    required this.isHistory,
    required this.isKo,
    required this.historyTitle,
    required this.onShare,
  });
  final bool isHistory;
  final bool isKo;
  final String historyTitle;
  final VoidCallback onShare;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 8),
      child: Row(
        children: [
          if (isHistory) ...[
            GestureDetector(
              onTap: () => context.pop(),
              behavior: HitTestBehavior.opaque,
              child: const Icon(Icons.arrow_back_ios_new_rounded,
                  color: Colors.white, size: 18),
            ),
            const SizedBox(width: 12),
          ],
          Expanded(
            child: Text(
              isHistory
                  ? historyTitle
                  : (isKo ? '오늘 운동 끝! 수고했어' : 'Workout done! Nice work'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 19,
                fontWeight: FontWeight.w900,
              ),
            ),
          ),
          if (!isHistory)
            GestureDetector(
              onTap: onShare,
              behavior: HitTestBehavior.opaque,
              child: Text(
                isKo ? '공유' : 'Share',
                style: const TextStyle(
                  color: AppColors.green,
                  fontSize: 14,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

// ── Hero Card (날짜/운동명/목표달성 배지 + 코리 + 반짝임 장식) ─────────────
class _HeroCard extends StatelessWidget {
  const _HeroCard({
    required this.isKo,
    required this.date,
    required this.exerciseName,
    required this.achieved,
    required this.achievementPct,
  });
  final bool isKo;
  final DateTime date;
  final String exerciseName;
  final bool achieved;
  final int? achievementPct;

  static const double _cardHeight = 112;
  static const double _characterSize = 230;

  @override
  Widget build(BuildContext context) {
    return Stack(
      clipBehavior: Clip.none,
      children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(28),
          child: Container(
            width: double.infinity,
            height: _cardHeight,
            color: AppColors.green,
            padding: const EdgeInsets.fromLTRB(26, 0, 0, 0),
            child: Stack(
              clipBehavior: Clip.none,
              alignment: Alignment.centerLeft,
              children: [
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      _formatWorkoutDateTime(date, isKo),
                      style: TextStyle(
                        color: AppColors.black.withValues(alpha: 0.55),
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    Text(
                      exerciseName,
                      style: const TextStyle(
                        color: AppColors.black,
                        fontSize: 27,
                        fontWeight: FontWeight.w900,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 5),
                      decoration: BoxDecoration(
                        color: AppColors.black,
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(
                        achieved
                            ? (isKo ? '목표 횟수 완료!' : 'Rep goal completed!')
                            : (isKo
                                ? (achievementPct == null
                                    ? '목표 횟수 미기록'
                                    : '목표 횟수 $achievementPct% 완료')
                                : (achievementPct == null
                                    ? 'Rep goal not recorded'
                                    : '$achievementPct% of rep goal completed')),
                        style: TextStyle(
                          color: achieved ? Colors.white : AppColors.green,
                          fontSize: 11,
                          fontWeight: FontWeight.w900,
                        ),
                      ),
                    ),
                  ],
                ),
                Positioned(
                  top: 8,
                  right: 25,
                  child: Image.asset(
                    'assets/images/character/cheering.png',
                    width: _characterSize,
                    height: _characterSize,
                    fit: BoxFit.contain,
                  ),
                ),
              ],
            ),
          ),
        ),
        Positioned(
          top: -7,
          right: 60,
          child: Transform.rotate(
            angle: 45 * math.pi / 180,
            child: Image.asset(
              'assets/images/decoration/spark_purple.png',
              width: 50,
              height: 50,
            ),
          ),
        ),
      ],
    );
  }
}

// ── Stats Row (세트 / 총 반복 / 볼륨 / 시간) ────────────────────────────────
class _StatsRow extends StatelessWidget {
  const _StatsRow({
    required this.isKo,
    required this.sets,
    required this.totalReps,
    required this.volume,
    required this.elapsedSec,
  });
  final bool isKo;
  final int? sets;
  final int totalReps;
  final num? volume;
  final int elapsedSec;

  @override
  Widget build(BuildContext context) {
    final m = (elapsedSec ~/ 60).toString().padLeft(2, '0');
    final sec = (elapsedSec % 60).toString().padLeft(2, '0');
    return Row(
      children: [
        Expanded(
          child: _ResultStatTile(
              value: sets?.toString() ?? '—',
              label: isKo ? '완료 세트' : 'Completed sets'),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: _ResultStatTile(
              value: '$totalReps', label: isKo ? '총 반복' : 'Total reps'),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: _ResultStatTile(
              value: volume == null ? '—' : _groupThousands(volume!),
              label: isKo ? '볼륨 kg' : 'Volume kg'),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: _ResultStatTile(value: '$m:$sec', label: isKo ? '시간' : 'Time'),
        ),
      ],
    );
  }
}

class _ResultStatTile extends StatelessWidget {
  const _ResultStatTile({required this.value, required this.label});
  final String value;
  final String label;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 6),
      decoration: BoxDecoration(
        color: AppColors.grey,
        borderRadius: BorderRadius.circular(18),
      ),
      child: Column(
        children: [
          Text(
            value,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 18,
              fontWeight: FontWeight.w900,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            label,
            style: TextStyle(
              color: Colors.white.withValues(alpha: 0.5),
              fontSize: 11,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }
}

// ── 세트별 기록 ──────────────────────────────────────────────────────────
class _SetRecordsCard extends StatelessWidget {
  const _SetRecordsCard({
    required this.isKo,
    required this.records,
    required this.complete,
  });
  final bool isKo;
  final List<ObservedWorkoutSet> records;
  final bool complete;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: AppColors.grey,
        borderRadius: BorderRadius.circular(22),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            isKo ? '세트별 기록' : 'Set breakdown',
            style: const TextStyle(
              color: Colors.white,
              fontWeight: FontWeight.w900,
              fontSize: 16,
            ),
          ),
          const SizedBox(height: 10),
          if (!complete)
            Text(
              records.isEmpty
                  ? (isKo
                      ? '세트별 기록이 없어. 확인된 합계만 표시했어.'
                      : 'Set breakdown unavailable. Only recorded totals are shown.')
                  : (isKo
                      ? '일부 세트 기록만 있어. 전체 배분은 미확인이야.'
                      : 'Some sets are recorded. The full breakdown is unknown.'),
              style: TextStyle(
                  color: Colors.white.withValues(alpha: 0.65), fontSize: 12),
            ),
          for (var i = 0; i < records.length; i++) ...[
            if (i > 0) const SizedBox(height: 8),
            _SetRecordRow(
              index: records[i].number,
              record: records[i],
              isKo: isKo,
            ),
          ],
        ],
      ),
    );
  }
}

class _SetRecordRow extends StatelessWidget {
  const _SetRecordRow({
    required this.index,
    required this.record,
    required this.isKo,
  });
  final int index;
  final ObservedWorkoutSet record;
  final bool isKo;

  @override
  Widget build(BuildContext context) {
    final noRecordedWarnings = record.warningEvents == 0;
    final tag = record.warningEvents == null
        ? (isKo ? '경고 기록 미확인' : 'Warning record unavailable')
        : noRecordedWarnings
            ? (isKo ? '완료' : 'Completed')
            : (isKo
                ? '경고 ${record.warningEvents}회'
                : 'Warnings x${record.warningEvents}');
    final tagColor = noRecordedWarnings || record.warningEvents == null
        ? Colors.white.withValues(alpha: 0.65)
        : AppColors.red;

    return Row(
      children: [
        Container(
          width: 26,
          height: 26,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: Colors.white.withValues(alpha: 0.08),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Text(
            '$index',
            style: const TextStyle(
              color: AppColors.green,
              fontWeight: FontWeight.w900,
              fontSize: 12,
            ),
          ),
        ),
        const SizedBox(width: 14),
        Text(
          isKo
              ? '${record.reps}회 · ${record.weightKg == null ? '무게 미기록' : '${record.weightKg}kg'}'
              : '${record.reps} reps · ${record.weightKg == null ? 'Weight not recorded' : '${record.weightKg}kg'}',
          style: const TextStyle(
            color: Colors.white,
            fontSize: 14,
            fontWeight: FontWeight.w600,
          ),
        ),
        const Spacer(),
        Text(
          tag,
          style: TextStyle(
            color: tagColor,
            fontWeight: FontWeight.w800,
            fontSize: 13,
          ),
        ),
      ],
    );
  }
}

// ── 기록된 자세 오류 (오류별 횟수·코칭 요약) ──────────────────────────────────
class _WarningBreakdownCard extends StatelessWidget {
  const _WarningBreakdownCard({
    required this.isKo,
    required this.mistakes,
  });
  final bool isKo;
  final List<MapEntry<String, int>> mistakes;

  static const _barColors = [
    Color(0xFF47FFCE),
    AppColors.pink,
    AppColors.purple,
    Color(0xFF54BDFF),
    AppColors.green,
  ];

  @override
  Widget build(BuildContext context) {
    final totalCount = mistakes.fold<int>(0, (sum, e) => sum + e.value);
    final maxCount =
        mistakes.fold<int>(0, (m, e) => e.value > m ? e.value : m);

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: AppColors.grey,
        borderRadius: BorderRadius.circular(22),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                isKo ? '기록된 자세 오류' : 'Recorded form warnings',
                style: const TextStyle(
                  color: Colors.white,
                  fontWeight: FontWeight.w900,
                  fontSize: 16,
                ),
              ),
              Text(
                isKo ? '총 $totalCount회' : 'Total $totalCount',
                style: TextStyle(
                  color: Colors.white.withValues(alpha: 0.45),
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          for (var i = 0; i < mistakes.length; i++) ...[
            if (i > 0) const SizedBox(height: 12),
            _WarningBreakdownRow(
              isKo: isKo,
              warningKey: mistakes[i].key,
              count: mistakes[i].value,
              maxCount: maxCount,
              color: _barColors[i % _barColors.length],
            ),
          ],
        ],
      ),
    );
  }
}

class _WarningBreakdownRow extends StatelessWidget {
  const _WarningBreakdownRow({
    required this.isKo,
    required this.warningKey,
    required this.count,
    required this.maxCount,
    required this.color,
  });
  final bool isKo;
  final String warningKey;
  final int count;
  final int maxCount;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final labels = koriMistakeLabels[warningKey];
    final label = labels == null ? warningKey : (isKo ? labels.$1 : labels.$2);
    final tip = koriFeedbackLines[warningKey]?.render(isKo: isKo, n: count);
    final fraction = maxCount <= 0 ? 0.0 : (count / maxCount).clamp(0.0, 1.0);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                label,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Text(
              isKo ? '$count회' : 'x$count',
              style: TextStyle(
                color: color,
                fontSize: 14,
                fontWeight: FontWeight.w900,
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        ClipRRect(
          borderRadius: BorderRadius.circular(4),
          child: LayoutBuilder(
            builder: (context, constraints) => Stack(
              children: [
                Container(
                  height: 6,
                  width: constraints.maxWidth,
                  color: Colors.white.withValues(alpha: 0.08),
                ),
                Container(
                  height: 6,
                  width: constraints.maxWidth * fraction,
                  color: color,
                ),
              ],
            ),
          ),
        ),
        if (tip != null && tip.isNotEmpty) ...[
          const SizedBox(height: 5),
          Text(
            tip,
            style: TextStyle(
              color: Colors.white.withValues(alpha: 0.6),
              fontSize: 12,
              fontWeight: FontWeight.w500,
              height: 1.35,
            ),
          ),
        ],
      ],
    );
  }
}

// ── 코리 피드백 카드 ────────────────────────────────────────────────────
class _FeedbackCard extends StatelessWidget {
  const _FeedbackCard({
    required this.isKo,
    required this.records,
    required this.complete,
    this.mistakes = const [],
  });
  final bool isKo;
  final List<ObservedWorkoutSet> records;
  final bool complete;
  final List<MapEntry<String, int>> mistakes;

  @override
  Widget build(BuildContext context) {
    final badIndices = [
      for (var i = 0; i < records.length; i++)
        if ((records[i].warningEvents ?? 0) > 0) records[i].number,
    ];
    final top = mistakes.isNotEmpty ? mistakes.first : null;
    final topLabels = top == null ? null : koriMistakeLabels[top.key];
    final topLabel =
        topLabels == null ? null : (isKo ? topLabels.$1 : topLabels.$2);
    final totalMistakes = mistakes.fold<int>(0, (sum, e) => sum + e.value);

    final String message;
    final String character;
    if (!complete ||
        records.isEmpty ||
        records.any((r) => r.warningEvents == null)) {
      if (top != null && topLabel != null) {
        character = 'assets/images/character/worrying.png';
        message = isKo
            ? '자세 오류가 총 $totalMistakes회 기록됐어.\n가장 자주 나온 오류는 $topLabel(${top.value}회)야.'
            : '$totalMistakes form warnings were recorded.\nMost frequent: $topLabel (x${top.value}).';
      } else {
        character = 'assets/images/character/face2.png';
        message = isKo
            ? '경고 기록의 범위를 확인할 수 없어.\n수행 기록을 확인해줘.'
            : 'Warning evidence is unavailable.\nReview the completion record.';
      }
    } else if (badIndices.isEmpty && top == null) {
      character = 'assets/images/character/face2.png';
      message = isKo
          ? '기록된 경고는 없어.\n세트 마치느라 수고했어!'
          : 'No warnings were recorded.\nNice work completing your sets!';
    } else if (badIndices.isEmpty && top != null && topLabel != null) {
      character = 'assets/images/character/worrying.png';
      message = isKo
          ? '자세 오류가 총 $totalMistakes회 기록됐어.\n가장 자주 나온 오류는 $topLabel(${top.value}회)야.'
          : '$totalMistakes form warnings were recorded.\nMost frequent: $topLabel (x${top.value}).';
    } else {
      character = 'assets/images/character/worrying.png';
      final setsLabelKo = badIndices.join('·');
      final setsLabelEn = badIndices.join(', ');
      if (top != null && topLabel != null) {
        message = isKo
            ? '$setsLabelKo세트에 경고가 기록됐어.\n가장 자주 나온 오류는 $topLabel(${top.value}회)야.'
            : 'Warnings were recorded on set $setsLabelEn.\nMost frequent: $topLabel (x${top.value}).';
      } else {
        message = isKo
            ? '$setsLabelKo세트에 경고가 기록됐어.\n세부 내용을 확인해줘.'
            : 'Warnings were recorded on set $setsLabelEn.\nReview the details.';
      }
    }

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: AppColors.pink,
        borderRadius: BorderRadius.circular(22),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          // 레이아웃 높이는 기존(46)으로 고정하고 이미지만 위아래로 넘쳐 보이게 해서
          // 카드 높이는 늘리지 않는다.
          SizedBox(
            width: 72,
            height: 56,
            child: OverflowBox(
              maxWidth: 72,
              maxHeight: 72,
              child: Image.asset(character,
                  width: 72, height: 72, fit: BoxFit.contain),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              message,
              style: const TextStyle(
                color: AppColors.black,
                fontSize: 14,
                fontWeight: FontWeight.w800,
                height: 1.5,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// ── 동작 다시보기 ────────────────────────────────────────────────────────
class _ReplaySection extends StatefulWidget {
  const _ReplaySection({required this.isKo, required this.records});
  final bool isKo;
  final List<ObservedWorkoutSet> records;

  @override
  State<_ReplaySection> createState() => _ReplaySectionState();
}

class _ReplaySectionState extends State<_ReplaySection> {
  late int _index;
  VideoPlayerController? _controller;
  bool _savingVideo = false;

  /// iOS는 실행마다 앱 컨테이너 경로가 바뀔 수 있어서, 저장된 절대 경로가 없으면
  /// 지금 Documents 아래 같은 파일 이름으로 다시 찾는다.
  String? _docsDir;

  @override
  void initState() {
    super.initState();
    _index = _defaultIndex();
    getApplicationDocumentsDirectory().then((dir) {
      if (mounted) setState(() => _docsDir = dir.path);
    }).catchError((_) {});
  }

  int _defaultIndex() {
    if (widget.records.isEmpty) return 0;
    var best = 0;
    var bestBad = -1;
    for (var i = 0; i < widget.records.length; i++) {
      if (_recording(widget.records[i]) != null &&
          (widget.records[i].warningEvents ?? 0) > bestBad) {
        bestBad = widget.records[i].warningEvents ?? 0;
        best = i;
      }
    }
    return best;
  }

  Uri? _recording(ObservedWorkoutSet? record) {
    if (record == null) return null;
    final path = record.localVideoPath;
    if (path != null) {
      try {
        if (File(path).existsSync()) return Uri.file(path);
        final docs = _docsDir;
        if (docs != null) {
          final moved = '$docs/workout_videos/${path.split('/').last}';
          if (File(moved).existsSync()) return Uri.file(moved);
        }
      } on FileSystemException {
        // Missing local media can still have an explicitly recorded remote URL.
      }
    }
    final remote = Uri.tryParse(record.remoteVideoUrl ?? '');
    return remote != null &&
            remote.host.isNotEmpty &&
            (remote.scheme == 'https' || remote.scheme == 'http')
        ? remote
        : null;
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  void _switchSet(int delta) {
    final next = (_index + delta).clamp(0, widget.records.length - 1);
    if (next == _index) return;
    _controller?.pause();
    _controller?.dispose();
    setState(() {
      _controller = null;
      _index = next;
    });
  }

  /// 지금 보고 있는 세트의 기기 녹화 파일을 갤러리에 저장한다.
  Future<void> _saveCurrentSetVideo() async {
    if (_savingVideo || widget.records.isEmpty) return;
    final source = _recording(widget.records[_index]);
    if (source == null) return;
    final isKo = widget.isKo;
    final setNo = widget.records[_index].number;
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _savingVideo = true);
    File? tmp;
    try {
      if (source.scheme == 'file') {
        if (!await Gal.hasAccess() && !await Gal.requestAccess()) {
          throw const FileSystemException();
        }
        await Gal.putVideo(source.toFilePath());
      } else {
        tmp = File(
            '${Directory.systemTemp.path}/bpt_set${setNo}_${DateTime.now().millisecondsSinceEpoch}.mp4');
        await Dio().download(source.toString(), tmp.path);
        await Gal.putVideo(tmp.path, album: 'BPT');
      }
      messenger.showSnackBar(SnackBar(
        content: Text(isKo
            ? '$setNo세트 영상을 갤러리에 저장했어!'
            : 'Set $setNo video saved to your gallery!'),
        backgroundColor: AppColors.grey,
      ));
    } catch (_) {
      messenger.showSnackBar(SnackBar(
        content: Text(isKo
            ? '영상 저장에 실패했어. 다시 시도해줘.'
            : 'Failed to save video. Try again.'),
        backgroundColor: AppColors.red,
      ));
    } finally {
      try {
        await tmp?.delete();
      } catch (_) {}
      if (mounted) setState(() => _savingVideo = false);
    }
  }

  Future<void> _togglePlay() async {
    if (widget.records.isEmpty) return;
    final source = _recording(widget.records[_index]);
    if (source == null) return;
    final controller = _controller;
    if (controller == null) {
      final c = source.scheme == 'file'
          ? VideoPlayerController.file(File(source.toFilePath()))
          : VideoPlayerController.networkUrl(source);
      try {
        await c.initialize();
        c.setLooping(true);
        if (!mounted) {
          c.dispose();
          return;
        }
        setState(() => _controller = c);
        c.play();
      } catch (_) {
        // 네트워크 문제 등으로 재생 준비가 안 되면 조용히 무시한다.
      }
      return;
    }
    setState(() {
      controller.value.isPlaying ? controller.pause() : controller.play();
    });
  }

  @override
  Widget build(BuildContext context) {
    final isKo = widget.isKo;
    final record = widget.records.isEmpty ? null : widget.records[_index];
    final hasRecording = _recording(record) != null;
    final durationLabel = _controller?.value.isInitialized == true
        ? _controller!.value.duration.inSeconds.toString()
        : null;

    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: AppColors.grey,
        borderRadius: BorderRadius.circular(22),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                isKo ? '동작 다시보기' : 'Watch replay',
                style: const TextStyle(
                  color: Colors.white,
                  fontWeight: FontWeight.w900,
                  fontSize: 16,
                ),
              ),
              GestureDetector(
                onTap:
                    _savingVideo || !hasRecording ? null : _saveCurrentSetVideo,
                behavior: HitTestBehavior.opaque,
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (_savingVideo)
                        const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            valueColor: AlwaysStoppedAnimation(AppColors.green),
                          ),
                        )
                      else
                        const Icon(Icons.download_rounded,
                            size: 14, color: AppColors.green),
                      const SizedBox(width: 4),
                      Text(
                        isKo ? '영상 저장' : 'Save video',
                        style: const TextStyle(
                          color: AppColors.green,
                          fontSize: 12,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          if (_controller?.value.isInitialized == true) ...[
            Center(
              child: GestureDetector(
                onTap: _togglePlay,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(14),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 420),
                    child: AspectRatio(
                      aspectRatio: _controller!.value.aspectRatio,
                      child: VideoPlayer(_controller!),
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 14),
          ],
          Row(
            children: [
              _ReplayArrowButton(
                icon: Icons.chevron_left_rounded,
                onTap: _index > 0 ? () => _switchSet(-1) : null,
              ),
              Expanded(
                child: Column(
                  children: [
                    GestureDetector(
                      onTap: hasRecording ? _togglePlay : null,
                      child: Container(
                        width: 56,
                        height: 56,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color:
                              hasRecording ? AppColors.green : AppColors.grey,
                          shape: BoxShape.circle,
                        ),
                        child: Icon(
                          (_controller?.value.isPlaying ?? false)
                              ? Icons.pause_rounded
                              : Icons.play_arrow_rounded,
                          color: AppColors.black,
                          size: 28,
                        ),
                      ),
                    ),
                    const SizedBox(height: 10),
                    Text(
                      !hasRecording
                          ? record == null
                              ? (isKo
                                  ? '녹화된 운동 영상이 없어.'
                                  : 'No workout recording is available.')
                              : (isKo
                                  ? '이 세트의 녹화 영상이 없어.'
                                  : 'No recording is available for this set.')
                          : isKo
                              ? '${record!.number}세트${durationLabel == null ? '' : ' · $durationLabel초'}'
                              : 'Set ${record!.number}${durationLabel == null ? '' : ' · ${durationLabel}s'}',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 8),
                    _ReplayProgressBar(controller: _controller),
                  ],
                ),
              ),
              _ReplayArrowButton(
                icon: Icons.chevron_right_rounded,
                onTap: _index < widget.records.length - 1
                    ? () => _switchSet(1)
                    : null,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _ReplayArrowButton extends StatelessWidget {
  const _ReplayArrowButton({required this.icon, required this.onTap});
  final IconData icon;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final enabled = onTap != null;
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 36,
        height: 36,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: enabled ? 0.08 : 0.03),
          shape: BoxShape.circle,
        ),
        child: Icon(
          icon,
          color: Colors.white.withValues(alpha: enabled ? 0.8 : 0.25),
          size: 22,
        ),
      ),
    );
  }
}

class _ReplayProgressBar extends StatelessWidget {
  const _ReplayProgressBar({required this.controller});
  final VideoPlayerController? controller;

  @override
  Widget build(BuildContext context) {
    final controller = this.controller;
    if (controller == null) {
      return Container(
        width: 90,
        height: 4,
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(4),
        ),
      );
    }
    return ValueListenableBuilder<VideoPlayerValue>(
      valueListenable: controller,
      builder: (context, value, _) {
        final total = value.duration.inMilliseconds;
        final progress = total == 0
            ? 0.0
            : (value.position.inMilliseconds / total).clamp(0.0, 1.0);
        return ClipRRect(
          borderRadius: BorderRadius.circular(4),
          child: SizedBox(
            width: 90,
            height: 4,
            child: LinearProgressIndicator(
              value: progress,
              backgroundColor: Colors.white.withValues(alpha: 0.12),
              valueColor: const AlwaysStoppedAnimation(AppColors.green),
            ),
          ),
        );
      },
    );
  }
}

// ── 하단 액션 버튼 (다른 운동하러가기 / 기록 보기) ───────────────────────────────
class _BottomActions extends StatelessWidget {
  const _BottomActions({
    required this.isKo,
    required this.onOtherWorkout,
    required this.onViewReport,
  });
  final bool isKo;
  final VoidCallback onOtherWorkout;
  final VoidCallback onViewReport;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Expanded(
          child: GestureDetector(
            onTap: onOtherWorkout,
            child: Container(
              height: 56,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.06),
                borderRadius: BorderRadius.circular(16),
              ),
              child: Text(
                isKo ? '다른 운동' : 'Another',
                style: const TextStyle(
                  color: Colors.white,
                  fontWeight: FontWeight.w800,
                  fontSize: 15,
                ),
              ),
            ),
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          flex: 2,
          child: GestureDetector(
            onTap: onViewReport,
            child: Container(
              height: 56,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: AppColors.green,
                borderRadius: BorderRadius.circular(16),
              ),
              child: Text(
                isKo ? '기록 보기' : 'View report',
                style: const TextStyle(
                  color: AppColors.black,
                  fontWeight: FontWeight.w900,
                  fontSize: 16,
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}
