/// 운동 중 코리 피드백 대사 목록 (기획 문서 "코리 피드백 대사"의 키·대사 그대로).
///
/// 네이티브 평가기가 `onFeedback` 으로 키를 보내면 이 목록에서 대사를 찾아 말풍선에
/// 띄운다. `{n}`(해당 렙 수), `{reps}`(세트 렙 수), `{k}`(고칠 점 개수)는 [render]에서
/// 채운다. 벤치프레스·데드리프트 초안은 등록되어 있지만 기본 전달은 보류되어 있다.
library;

enum KoriFeedbackKind {
  /// 자세 경고 (분홍 말풍선, 걱정하는 코리).
  warning,

  /// 칭찬 (초록 말풍선, 응원하는 코리).
  praise,

  /// 촬영 위치·인식 안내 (보라 말풍선, 생각하는 코리).
  setup,
}

class KoriFeedbackLine {
  const KoriFeedbackLine({
    required this.key,
    required this.kind,
    required this.ko,
    required this.en,
  });

  final String key;
  final KoriFeedbackKind kind;
  final String ko;
  final String en;

  String render({required bool isKo, int? n, int? reps, int? k}) {
    var text = isKo ? ko : en;
    if (n != null) text = text.replaceAll('{n}', '$n');
    if (reps != null) text = text.replaceAll('{reps}', '$reps');
    if (k != null) text = text.replaceAll('{k}', '$k');
    return text;
  }
}

/// 말풍선 두 줄(굵은 제목 + 보조 문구)로 나눈다. 마지막 문장을 보조 문구로 쓰고,
/// 한 문장이면 제목만 쓴다.
({String title, String subtitle}) splitKoriLine(String text) {
  final boundary = RegExp(r'[.!?](?=\s)');
  final matches = boundary.allMatches(text).toList();
  if (matches.isEmpty) return (title: text.trim(), subtitle: '');
  final cut = matches.last.end;
  return (
    title: text.substring(0, cut).trim(),
    subtitle: text.substring(cut).trim(),
  );
}

const List<KoriFeedbackLine> _lines = [
  // 벤치·데드 초안: 네이티브 기본 전달 필터는 유지. 측정 가능한 변화만 표현.
  KoriFeedbackLine(
    key: 'bench_hips_up',
    kind: KoriFeedbackKind.warning,
    ko: '엉덩이 높이가 달라 보여. 벤치 지지를 확인해 줘.',
    en: 'Your hip height appears to change. Check your support on the bench.',
  ),
  KoriFeedbackLine(
    key: 'bench_shallow',
    kind: KoriFeedbackKind.warning,
    ko: '내리는 범위가 기준보다 줄어 보여. 설정한 가동범위를 확인해 줘.',
    en: 'The lowering range appears reduced. Check your planned range of motion.',
  ),
  KoriFeedbackLine(
    key: 'bench_no_lockout',
    kind: KoriFeedbackKind.warning,
    ko: '상단에서 팔 폄이 줄어 보인 렙이 {n}번 있었어. 설정한 끝 자세를 확인해 줘.',
    en: 'Arm extension appeared reduced on {n} reps. Check your planned top position.',
  ),
  KoriFeedbackLine(
    key: 'deadlift_hips_first',
    kind: KoriFeedbackKind.warning,
    ko: '엉덩이가 먼저 올라오는 것 같아. 가슴과 함께 움직이는지 확인해 줘.',
    en: 'Your hips appear to rise first. Check that your chest moves with them.',
  ),
  KoriFeedbackLine(
    key: 'deadlift_no_lockout',
    kind: KoriFeedbackKind.warning,
    ko: '상단 엉덩이 폄을 확인할 렙이 {n}번 있었어. 설정한 끝 자세를 확인해 줘.',
    en: 'Hip extension needs checking on {n} reps. Check your planned top position.',
  ),
  KoriFeedbackLine(
    key: 'deadlift_lean_back',
    kind: KoriFeedbackKind.warning,
    ko: '상단에서 뒤로 기운 것처럼 보인 렙이 {n}번 있었어. 끝 자세를 확인해 줘.',
    en: 'You appeared to lean back at the top on {n} reps. Check your finish position.',
  ),
  KoriFeedbackLine(
    key: 'deadlift_stance_width',
    kind: KoriFeedbackKind.warning,
    ko: '발은 골반~어깨너비로!',
    en: 'Set your feet between hip and shoulder width!',
  ),
  KoriFeedbackLine(
    key: 'deadlift_grip_width',
    kind: KoriFeedbackKind.warning,
    ko: '그립은 어깨보다 살짝 넓게!',
    en: 'Grip just outside shoulder width!',
  ),
  KoriFeedbackLine(
    key: 'deadlift_bar_path',
    kind: KoriFeedbackKind.warning,
    ko: '바를 발 중앙 위로!',
    en: 'Keep the bar over mid-foot!',
  ),

  // 푸시업
  KoriFeedbackLine(
    key: 'pushup_hip_sag',
    kind: KoriFeedbackKind.warning,
    ko: '엉덩이 처졌어! 배에 힘!',
    en: 'Wait! Your hips sagged. Brace your core!',
  ),
  KoriFeedbackLine(
    key: 'pushup_hip_pike',
    kind: KoriFeedbackKind.warning,
    ko: '엉덩이 내려! 몸 일자로',
    en: 'Hips too high! Bring your body into a straight line',
  ),
  KoriFeedbackLine(
    key: 'pushup_shallow',
    kind: KoriFeedbackKind.warning,
    ko: '더 깊게 내려가!',
    en: 'That one was shallow! Go down a little more',
  ),
  KoriFeedbackLine(
    key: 'pushup_no_lockout',
    kind: KoriFeedbackKind.warning,
    ko: '올라올 때 팔 끝까지 펴!',
    en: "You didn't fully straighten your arms on {n} reps. Lock out your elbows at the top.",
  ),
  KoriFeedbackLine(
    key: 'pushup_head_drop',
    kind: KoriFeedbackKind.warning,
    ko: '고개 떨구지 마!',
    en: 'Your head dropped on {n} reps. Keep your neck in line with your body!',
  ),
  KoriFeedbackLine(
    key: 'pushup_head_up',
    kind: KoriFeedbackKind.warning,
    ko: '고개 숙여! 바닥 봐',
    en: 'You lifted your head on {n} reps. Look at the floor just ahead of your hands!',
  ),
  KoriFeedbackLine(
    key: 'pushup_hand_position',
    kind: KoriFeedbackKind.warning,
    ko: '손은 어깨 바로 밑에!',
    en: 'Place your hands right under your shoulders!',
  ),
  KoriFeedbackLine(
    key: 'pushup_depth_fade',
    kind: KoriFeedbackKind.warning,
    ko: '점점 얕아져! 끝까지 깊게',
    en: 'Your reps got shallower as you went. Only do as many as you can at full depth!',
  ),
  KoriFeedbackLine(
    key: 'pushup_elbow_flare',
    kind: KoriFeedbackKind.warning,
    ko: '팔꿈치 몸쪽으로 모아!',
    en: 'Tuck your elbows a bit closer to your body!',
  ),
  KoriFeedbackLine(
    key: 'pushup_hand_width',
    kind: KoriFeedbackKind.warning,
    ko: '손은 어깨보다 살짝 넓게!',
    en: 'Hands just wider than your shoulders!',
  ),
  KoriFeedbackLine(
    key: 'pushup_hand_under_shoulder',
    kind: KoriFeedbackKind.warning,
    ko: '손을 어깨 바로 밑에!',
    en: 'Put your hands right under your shoulders!',
  ),

  // 스쿼트
  KoriFeedbackLine(
    key: 'squat_hips_first',
    kind: KoriFeedbackKind.warning,
    ko: '엉덩이만 먼저 올라와! 가슴도 같이',
    en: 'Wait! Your hips are rising first. Lift your chest with them!',
  ),
  KoriFeedbackLine(
    key: 'squat_shallow',
    kind: KoriFeedbackKind.warning,
    ko: '더 앉아!',
    en: 'That one was shallow! Sit as deep as before',
  ),
  KoriFeedbackLine(
    key: 'squat_no_lockout',
    kind: KoriFeedbackKind.warning,
    ko: '끝까지 일어서!',
    en: "You didn't stand all the way up on {n} reps. Fully extend your knees and hips at the top.",
  ),
  KoriFeedbackLine(
    key: 'squat_lean_drift',
    kind: KoriFeedbackKind.warning,
    ko: '상체 세워!',
    en: 'Your torso leaned further as you went. Keep your starting posture to the last rep.',
  ),
  KoriFeedbackLine(
    key: 'squat_depth_fade',
    kind: KoriFeedbackKind.warning,
    ko: '점점 얕아져! 끝까지 앉아',
    en: 'Your reps got shallower as you went.',
  ),
  KoriFeedbackLine(
    key: 'squat_knee_valgus',
    kind: KoriFeedbackKind.warning,
    ko: '무릎 바깥으로 벌려!',
    en: 'Wait! Your knees are caving in. Push them out toward your toes!',
  ),
  KoriFeedbackLine(
    key: 'squat_heel_rise',
    kind: KoriFeedbackKind.warning,
    ko: '뒤꿈치가 살짝 들렸어. 발 전체로 바닥을 눌러 줘!',
    en: 'Your heels lifted! Press the floor with your whole foot',
  ),
  KoriFeedbackLine(
    key: 'squat_hip_shift',
    kind: KoriFeedbackKind.warning,
    ko: '골반이 한쪽으로 쏠렸어. 양발 중앙으로 무게를 맞춰 봐!',
    en: 'Your hips shifted to one side. Center your weight between both feet!',
  ),
  KoriFeedbackLine(
    key: 'squat_fast_descent',
    kind: KoriFeedbackKind.warning,
    ko: '조금만 천천히 제어하면서 내려가 봐!',
    en: 'Lower a bit slower with control!',
  ),
  KoriFeedbackLine(
    key: 'squat_stance_width',
    kind: KoriFeedbackKind.warning,
    ko: '발 어깨너비로 맞춰!',
    en: 'Set your feet about shoulder width apart!',
  ),
  KoriFeedbackLine(
    key: 'squat_above_parallel',
    kind: KoriFeedbackKind.warning,
    ko: '허벅지 수평까지 앉아!',
    en: 'Sit until your thighs are parallel!',
  ),
  KoriFeedbackLine(
    key: 'squat_torso_shin',
    kind: KoriFeedbackKind.warning,
    ko: '상체를 정강이랑 나란히!',
    en: 'Keep your back in line with your shins!',
  ),
  KoriFeedbackLine(
    key: 'squat_excessive_lean',
    kind: KoriFeedbackKind.warning,
    ko: '상체가 너무 숙여졌어! 가슴을 살짝 세워 줘.',
    en: 'Your torso leaned too far forward! Lift your chest.',
  ),

  // 바벨로우
  KoriFeedbackLine(
    key: 'row_torso_swing',
    kind: KoriFeedbackKind.warning,
    ko: '반동 쓰지 마! 상체 고정',
    en: "Wait! You're swinging your body. Keep your torso still!",
  ),
  KoriFeedbackLine(
    key: 'row_standing_up',
    kind: KoriFeedbackKind.warning,
    ko: '상체 더 숙여!',
    en: "You're standing up more and more! Hinge over like at the start",
  ),
  KoriFeedbackLine(
    key: 'row_short_pull',
    kind: KoriFeedbackKind.warning,
    ko: '배꼽까지 당겨!',
    en: 'Pull all the way! Elbows further back',
  ),
  KoriFeedbackLine(
    key: 'row_head_up',
    kind: KoriFeedbackKind.warning,
    ko: '고개 숙여! 바닥 봐',
    en: 'You lifted your head on {n} reps. Neck in line with your body, eyes on the floor!',
  ),
  KoriFeedbackLine(
    key: 'row_shrug',
    kind: KoriFeedbackKind.warning,
    ko: '어깨 내려!',
    en: 'Your shoulders went up! Drop them and pull',
  ),
  KoriFeedbackLine(
    key: 'row_setup_upright',
    kind: KoriFeedbackKind.warning,
    ko: '상체 거의 수평까지 숙여!',
    en: 'Hinge until your torso is nearly flat!',
  ),
  KoriFeedbackLine(
    key: 'row_leg_drive',
    kind: KoriFeedbackKind.warning,
    ko: '다리 반동 쓰지 마!',
    en: "Don't drive with your legs!",
  ),
  KoriFeedbackLine(
    key: 'row_bar_path',
    kind: KoriFeedbackKind.warning,
    ko: '바를 발 중앙 위로!',
    en: 'Keep the bar over mid-foot!',
  ),
  KoriFeedbackLine(
    key: 'row_grip_width',
    kind: KoriFeedbackKind.warning,
    ko: '그립은 어깨보다 살짝 넓게!',
    en: 'Grip just wider than your shoulders!',
  ),
  KoriFeedbackLine(
    key: 'row_stance_width',
    kind: KoriFeedbackKind.warning,
    ko: '발은 골반~어깨너비로!',
    en: 'Set your feet between hip and shoulder width!',
  ),

  // 공통
  KoriFeedbackLine(
    key: 'setup_side_view',
    kind: KoriFeedbackKind.setup,
    ko: '옆에서 찍어 줘!',
    en: 'Put your phone to the side so I can see your profile!',
  ),
  KoriFeedbackLine(
    key: 'setup_full_body',
    kind: KoriFeedbackKind.setup,
    ko: '몸이 다 보여야 해!',
    en: 'Stand so I can see you from head to toe!',
  ),
  KoriFeedbackLine(
    key: 'setup_phone_upright',
    kind: KoriFeedbackKind.setup,
    ko: '폰 똑바로 세워 줘!',
    en: 'Your phone is tilted! Stand it upright',
  ),
  KoriFeedbackLine(
    key: 'setup_front_view',
    kind: KoriFeedbackKind.setup,
    ko: '앞에서 찍어 줘!',
    en: "This time I'll watch from the front! Put your phone in front of you",
  ),
  KoriFeedbackLine(
    key: 'tracking_lost',
    kind: KoriFeedbackKind.setup,
    ko: '잠깐 놓쳤어! 계속해',
    en: 'I lost track of you for a moment. Keep going!',
  ),
  KoriFeedbackLine(
    key: 'praise_fixed',
    kind: KoriFeedbackKind.praise,
    ko: '관찰한 항목이 나아졌어!',
    en: 'That measured issue improved!',
  ),
  // 실제 판정으로 문제없이 판정된 렙 칭찬(판정 불가 렙에는 안 옴, 3렙마다 최대 1번 — FormWarningTracker).
  KoriFeedbackLine(
    key: 'praise_good',
    kind: KoriFeedbackKind.praise,
    ko: '좋아, 잘하고 있어!',
    en: 'Nice, keep it up!',
  ),
  KoriFeedbackLine(
    // Legacy ID: selected when no warning keys were delivered, not evidence of correct form.
    key: 'praise_clean_set',
    kind: KoriFeedbackKind.praise,
    ko: '{reps}회 완료! 수고했어!',
    en: '{reps} reps completed! Nice effort',
  ),
  KoriFeedbackLine(
    key: 'set_summary',
    kind: KoriFeedbackKind.setup,
    ko: '수고했어! 고칠 거 {k}개',
    en: "Nice work! I noted {k} things to fix",
  ),
];

final Map<String, KoriFeedbackLine> koriFeedbackLines = {
  for (final line in _lines) line.key: line,
};

/// 결과 화면·리포트 "자주 나온 실수"에 쓰는 경고 키별 짧은 이름 (한국어, 영어).
const Map<String, (String, String)> koriMistakeLabels = {
  'bench_hips_up': ('엉덩이 높이 변화', 'Hip height change'),
  'bench_shallow': ('내리는 범위 감소', 'Lowering range reduced'),
  'bench_no_lockout': ('상단 팔 폄 확인', 'Check top arm extension'),
  'deadlift_hips_first': ('엉덩이 선행 상승 후보', 'Possible early hip rise'),
  'deadlift_no_lockout': ('상단 엉덩이 폄 확인', 'Check top hip extension'),
  'deadlift_lean_back': ('상단 뒤 기울임 후보', 'Possible backward lean'),
  'deadlift_stance_width': ('발 간격', 'Stance width'),
  'deadlift_grip_width': ('그립 간격', 'Grip width'),
  'deadlift_bar_path': ('바 경로 이탈', 'Bar path off mid-foot'),

  'pushup_hip_sag': ('엉덩이 처짐', 'Hips sagging'),
  'pushup_hip_pike': ('엉덩이 들림', 'Hips piking'),
  'pushup_shallow': ('내려가는 깊이 부족', 'Shallow depth'),
  'pushup_no_lockout': ('팔 덜 폄', 'No lockout'),
  'pushup_head_drop': ('고개 떨굼', 'Head dropping'),
  'pushup_head_up': ('고개 듦', 'Head lifted'),
  'pushup_hand_position': ('손 위치', 'Hand position'),
  'pushup_depth_fade': ('갈수록 얕아짐', 'Depth fading'),
  'pushup_elbow_flare': ('팔꿈치 벌어짐', 'Elbows flaring'),
  'pushup_hand_width': ('손 간격', 'Hand width'),
  'pushup_hand_under_shoulder': ('손 위치(어깨 아래)', 'Hands under shoulders'),

  'squat_hips_first': ('엉덩이 먼저 올라옴', 'Hips rising first'),
  'squat_shallow': ('앉는 깊이 부족', 'Shallow depth'),
  'squat_no_lockout': ('덜 일어섬', 'No lockout'),
  'squat_lean_drift': ('상체 점점 숙여짐', 'Torso leaning more'),
  'squat_depth_fade': ('갈수록 얕아짐', 'Depth fading'),
  'squat_knee_valgus': ('무릎 안쪽 모임', 'Knees caving in'),
  'squat_heel_rise': ('뒤꿈치 들림', 'Heels lifting'),
  'squat_hip_shift': ('골반 좌우 쏠림', 'Lateral hip shift'),
  'squat_stance_width': ('발 너비', 'Stance width'),
  'squat_above_parallel': ('허벅지 수평 미달', 'Above parallel'),
  'squat_torso_shin': ('상체·정강이 각도 차이', 'Torso-shin mismatch'),
  'squat_fast_descent': ('너무 빠른 하강', 'Fast descent'),
  'squat_excessive_lean': ('상체 과도한 숙임', 'Excessive forward lean'),

  'row_torso_swing': ('상체 반동', 'Torso swinging'),
  'row_standing_up': ('상체 일어섬', 'Standing up'),
  'row_short_pull': ('당기기 부족', 'Short pull'),
  'row_head_up': ('고개 듦', 'Head lifted'),
  'row_shrug': ('어깨 으쓱', 'Shoulder shrug'),
  'row_setup_upright': ('상체 숙임 부족', 'Torso too upright'),
  'row_leg_drive': ('다리 반동', 'Leg drive'),
  'row_bar_path': ('바 경로 이탈', 'Bar path off mid-foot'),
  'row_grip_width': ('그립 간격', 'Grip width'),
  'row_stance_width': ('발 간격', 'Stance width'),
};

/// 결과·기록의 `feedbackCounts`에서 앱이 아는 자세 경고 키만 추려 횟수 내림차순으로 돌려준다.
List<MapEntry<String, int>> sortedRecordedMistakes(Object? rawCounts) {
  if (rawCounts is! Map) return const [];
  final entries = <MapEntry<String, int>>[];
  for (final e in rawCounts.entries) {
    final key = e.key?.toString();
    final value = e.value;
    if (key == null || value is! num) continue;
    final count = value.toInt();
    if (count > 0 && koriMistakeLabels.containsKey(key)) {
      entries.add(MapEntry(key, count));
    }
  }
  entries.sort((a, b) {
    final byCount = b.value.compareTo(a.value);
    return byCount != 0 ? byCount : a.key.compareTo(b.key);
  });
  return entries;
}

/// 경고 키의 운동 id (키 앞부분 기준). 알 수 없으면 null.
String? koriMistakeExerciseId(String key) {
  if (key.startsWith('bench_')) return 'benchpress';
  if (key.startsWith('deadlift_')) return 'deadlift';
  if (key.startsWith('pushup_')) return 'pushup';
  if (key.startsWith('squat_')) return 'squat';
  if (key.startsWith('row_')) return 'barbell-row';
  return null;
}
