import 'package:bpt/core/i18n/locale_provider.dart';
import 'package:bpt/data/dto/workout_metadata_dto.dart';
import 'package:bpt/features/workout/screens/workout_result_screen.dart';
import 'package:bpt/models/workout_record_model.dart';
import 'package:bpt/services/local_storage_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  late SharedPreferences prefs;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    await (FontLoader('Pretendard')
          ..addFont(rootBundle.load('assets/fonts/Pretendard-Regular.otf')))
        .load();
  });

  Future<void> showResult(
    WidgetTester tester,
    Map<String, dynamic> result, {
    String locale = 'ko',
  }) async {
    tester.view.physicalSize = const Size(430, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        selectedLanguageProvider.overrideWith((ref) => locale),
      ],
      child: MaterialApp(
        theme: ThemeData(fontFamily: 'Pretendard'),
        home: WorkoutResultScreen(result: {'isHistory': true, ...result}),
      ),
    ));
    await tester.pump(const Duration(seconds: 1));
  }

  testWidgets(
      'WorkoutResultScreen shows per-warning counts and tips for squat faults',
      (tester) async {
    await showResult(tester, {
      'exerciseId': 'squat',
      'exerciseName': 'Squat',
      'exerciseNameKr': '스쿼트',
      'totalReps': 9,
      'targetReps': 9,
      'targetSets': 1,
      'setResults': [
        {'reps': 9, 'weightKg': 0, 'badCount': 6},
      ],
      'feedbackCounts': {
        'squat_knee_valgus': 3,
        'squat_hip_shift': 2,
        'squat_heel_rise': 1,
        'squat_fast_descent': 1,
        'squat_excessive_lean': 1,
        'unknown_future_key': 9,
      },
    });

    expect(find.text('기록된 자세 오류'), findsOneWidget);
    expect(find.text('총 8회'), findsOneWidget);
    expect(find.text('무릎 안쪽 모임'), findsOneWidget);
    expect(find.text('3회'), findsOneWidget);
    expect(find.text('골반 좌우 쏠림'), findsOneWidget);
    expect(find.text('2회'), findsOneWidget);
    expect(find.text('뒤꿈치 들림'), findsOneWidget);
    expect(find.text('너무 빠른 하강'), findsOneWidget);
    expect(find.text('상체 과도한 숙임'), findsOneWidget);
    expect(find.text('unknown_future_key'), findsNothing);
    expect(
      find.textContaining('1세트에 경고가 기록됐어.\n가장 자주 나온 오류는 무릎 안쪽 모임(3회)야.'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
      'reopening saved history record preserves feedbackCounts into result screen',
      (tester) async {
    final record = WorkoutRecordModel.fromDto(
      WorkoutMetadataRequestDto.fromJson({
        'clientRecordId': 'squat-history-1',
        'exerciseId': 'squat',
        'exerciseName': 'Squat',
        'totalReps': 5,
        'targetReps': 5,
        'targetSets': 1,
        'setsDetail': [
          {'setNumber': 1, 'reps': 5, 'weightKg': 0, 'badCount': 2},
        ],
        'feedbackCounts': {
          'squat_hip_shift': 2,
          'squat_hips_first': 1,
        },
      }),
    );

    final reopened = {
      'exerciseId': record.exerciseId,
      'exerciseName': record.exerciseName,
      'exerciseNameKr': '스쿼트',
      'totalReps': record.totalReps,
      'targetReps': record.targetReps,
      'targetSets': record.targetSets,
      ...record.resultEvidenceFields,
      'isHistory': true,
    };

    expect(
      reopened['feedbackCounts'],
      {'squat_hip_shift': 2, 'squat_hips_first': 1},
    );

    await showResult(tester, reopened);
    expect(find.text('기록된 자세 오류'), findsOneWidget);
    expect(find.text('골반 좌우 쏠림'), findsOneWidget);
    expect(find.text('엉덩이 먼저 올라옴'), findsOneWidget);
    expect(find.text('총 3회'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('hides warning breakdown card when feedbackCounts is empty',
      (tester) async {
    await showResult(tester, {
      'exerciseId': 'squat',
      'exerciseName': 'Squat',
      'exerciseNameKr': '스쿼트',
      'totalReps': 5,
      'targetReps': 5,
      'targetSets': 1,
      'setResults': [
        {'reps': 5, 'weightKg': 0, 'badCount': 0},
      ],
      'feedbackCounts': <String, int>{},
    });

    expect(find.text('기록된 자세 오류'), findsNothing);
    expect(find.textContaining('기록된 경고는 없어.'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
