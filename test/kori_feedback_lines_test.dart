import 'package:bpt/features/workout/data/kori_feedback_lines.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('기획 문서의 키가 모두 있다', () {
    const keys = [
      // Existing log-only draft keys are registered, but this does not enable delivery.
      'bench_hips_up', 'bench_shallow', 'bench_no_lockout',
      'deadlift_hips_first', 'deadlift_no_lockout', 'deadlift_lean_back',
      'deadlift_stance_width', 'deadlift_grip_width', 'deadlift_bar_path',
      'pushup_hip_sag', 'pushup_hip_pike', 'pushup_shallow', 'pushup_no_lockout',
      'pushup_head_drop', 'pushup_head_up', 'pushup_hand_position',
      'pushup_depth_fade', 'pushup_elbow_flare', 'pushup_hand_width',
      'pushup_hand_under_shoulder',
      'squat_hips_first', 'squat_shallow', 'squat_no_lockout', 'squat_lean_drift',
      'squat_depth_fade', 'squat_knee_valgus', 'squat_heel_rise',
      'squat_hip_shift', 'squat_stance_width', 'squat_above_parallel',
      'squat_torso_shin', 'squat_fast_descent', 'squat_excessive_lean',
      'row_torso_swing', 'row_standing_up', 'row_short_pull', 'row_head_up',
      'row_shrug', 'row_setup_upright', 'row_leg_drive', 'row_bar_path',
      'row_grip_width', 'row_stance_width',
      'setup_side_view', 'setup_full_body', 'setup_phone_upright',
      'setup_front_view', 'tracking_lost', 'praise_fixed', 'praise_good', 'praise_clean_set',
      'set_summary',
    ];
    expect(koriFeedbackLines.keys.toSet(), keys.toSet());
  });

  test('모든 자세 경고 키는 결과/리포트용 라벨을 가진다', () {
    final warningKeys = koriFeedbackLines.values
        .where((line) => line.kind == KoriFeedbackKind.warning)
        .map((line) => line.key)
        .toSet();
    expect(koriMistakeLabels.keys.toSet(), containsAll(warningKeys));
  });

  test('sortedRecordedMistakes는 알려진 양수 경고만 빈도순으로 정렬한다', () {
    final sorted = sortedRecordedMistakes({
      'squat_heel_rise': 1,
      'squat_hip_shift': 3,
      'squat_fast_descent': 2,
      'squat_excessive_lean': 0,
      'unknown_key': 9,
    });
    expect(
      sorted.map((e) => (e.key, e.value)).toList(),
      [
        ('squat_hip_shift', 3),
        ('squat_fast_descent', 2),
        ('squat_heel_rise', 1),
      ],
    );
  });

  test('{reps} {k} 를 채운다', () {
    expect(
      koriFeedbackLines['praise_clean_set']!.render(isKo: true, reps: 12),
      '12회 완료! 수고했어!',
    );
    expect(
      koriFeedbackLines['set_summary']!.render(isKo: true, k: 2),
      '수고했어! 고칠 거 2개',
    );
  });

  test('마지막 문장을 보조 문구로 나눈다', () {
    expect(splitKoriLine('잠깐! 엉덩이 처졌어. 배에 힘 줘!'),
        (title: '잠깐! 엉덩이 처졌어.', subtitle: '배에 힘 줘!'));
    expect(splitKoriLine('좋아, 방금 렙 딱 좋았어!'),
        (title: '좋아, 방금 렙 딱 좋았어!', subtitle: ''));
  });
}
