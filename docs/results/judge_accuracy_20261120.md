# 자세 판정 정확도 평가 — 사람 라벨 없이 (2026-11-20)

- 사전 등록: [judge_accuracy_20261120_prereg.md](judge_accuracy_20261120_prereg.md)(87cbe3e, 결과를 보기 전 커밋). 기준 코드 main 79e2024. 앱 기본값·모델은 바꾸지 않았다.
- 숫자: [judge_accuracy_20261120.json](judge_accuracy_20261120.json), 키별 행 [judge_accuracy_20261120_rules.csv](judge_accuracy_20261120_rules.csv). 스크립트: `scripts/judge_eval/`.
- **라벨 정의(데이터셋 단위)**: 정답 세트 = Fit3D(전문 수행자), 오답 세트 = Exercise3D(비전문가 수행). 렙마다 라벨을 따로 붙이지 않았다. Exercise3D 항목별 비교(D)에는 2차 PT 엄격 AI 시각 라벨을 썼다.

## 방법 (짧게)
- **P(앱 경로)**: 영상(30 fps) → RTMPose-m Halpe26 → 원래 XS(앱 번들과 같은 weight) → 3D 판정. standard 기본, 모든 키 판정.
- **H**: P와 같은 2D + Fit3D 모캡 3D. 렙 구간이 P와 같아 **3D 오차만의 영향**을 본다(A1).
- **G**: 모캡에서 투영한 2D + 모캡 3D. 렙도 모캡 2D로 센다(A2, C).
- Fit3D 8명 × 6동작 × 카메라 4대 = 192클립, 진실 렙 980개(`rep_ann`). Fit3D 카메라는 모두 대각(58–75°)이다.
- **게이트**: on = 앱 그대로. side/front = 평가 전용으로 시점 게이트를 강제한 것(측면 규칙 / 무릎 모임). 대각 카메라에서 앱은 푸시업 규칙을 하나도 판정하지 않기 때문이다(Fit3D 푸시업 판정 렙 0/169, 로우 23/155).
- Exercise3D: 13세트 × 3카메라 = 39클립, 앱이 센 렙 377개.
- 투영 확인: 모캡 2D와 RTMPose 2D의 픽셀 차 중앙값은 팔·다리 5–8 px, 엉덩이 19–22 px(모캡 엉덩이 정의 차이).

## 요약
1. **렙 세기**: 앱 경로 정확 일치 스쿼트 62%, 푸시업 59%, 로우 81%(클립 32개씩). 평균 절대 오차 0.4–0.5렙. 스쿼트·푸시업은 더 세고(176/160, 169/160), 로우는 덜 센다(155/168).
2. **앱 게이트 그대로면 Fit3D 대각 영상에서 판정되는 규칙이 거의 없다.** 스쿼트는 무릎 모임만, 로우는 23렙만, 푸시업은 0렙.
3. **3D 오차가 판정을 뒤집는 규칙**(A1 κ < 0.4): pushup_hip_pike(κ 0.22, 앱 72% vs 모캡 24%), squat_knee_valgus(0.28), pushup_head_up(0.30), deadlift_lean_back(0, 앱 0% vs 모캡 15%), barbell_dead_row의 row_torso_swing(0).
   **3D 오차에 강한 규칙**(κ ≥ 0.8): pushup_no_lockout(0.80), squat_shallow(0.90), row_torso_swing(1.00). 다만 발화가 드물어 표본이 작다(아래 표).
4. **정답 세트에서도 울리는 규칙**(모캡 G로 판정해도): pushup_no_lockout 56%, squat_knee_valgus 46%, pushup_hip_pike 27%, squat_no_lockout 19%. 포즈 오차가 아니라 **규칙 정의·기준값 문제**다. 넷 다 기본 전달은 꺼져 있다(D-M-04).
5. **결함 주입(C)**: 지표가 결함 크기에 따라 단조롭게 움직이고, 기준값을 넘으면 울린다. 반면 다음은 쓸 수 없다.
   - pushup_head_drop: 45° 고개 숙임에도 지표 0.145 < 기준 0.376. 사실상 울리지 않는다.
   - squat/pushup_no_lockout: 주입해도 반응이 없다(렙 구간에 위 자세가 안 들어간다, 기준에서 이미 38–75% 발화).
   - row_head_up 45°에서 32%, row_torso_swing은 40–50° 흔들어야 울린다(기준 39.9°).
6. **정답 세트 vs 오답 세트(E), 전달 키 기준**: standard에서 오답 세트 검출률은 스쿼트 2%, 푸시업 0%, 로우 0%다. 정답 세트 오경보율은 0%, 0%, 2%다. **standard는 오답 렙을 거의 못 잡는다.** strict는 오답 세트 5% / 19% / 24%, 정답 세트 0% / 0% / 6%다.
7. **AI 라벨 항목별(D)**: 앱 키가 있는 개선점 항목(머리 처짐, 로우 머리·당김 높이·상체 각도·반동, 스쿼트 깊이·몸통 숙임)의 standard 적중률은 모두 0%다. good 라벨 렙에서는 squat_knee_valgus 45%, squat_no_lockout 28%가 울린다.

## 렙 세기 (진실 = rep_ann)
| 운동 | 경로 | 정확 일치 | MAE | 센 렙 / 진실 렙 | 짝지어진 진실 렙 |
|---|---|---|---|---|---|
| squat | P | 20/32 (62%) | 0.50 | 176/160 | 100% |
| squat | G | 28/32 (88%) | 0.12 | 164/160 | 100% |
| pushup | P | 19/32 (59%) | 0.41 | 169/160 | 97% |
| pushup | G | 18/32 (56%) | 0.59 | 159/160 | 95% |
| barbell_row | P | 26/32 (81%) | 0.47 | 155/168 | 95% |
| barbell_row | G | 29/32 (91%) | 0.12 | 164/168 | 99% |
| diamond_pushup | P | 18/32 (56%) | 0.53 | 171/164 | 99% |
| barbell_dead_row | P | 28/32 (88%) | 0.41 | 151/164 | 90% |
| deadlift | P | 16/32 (50%) | 0.62 | 154/164 | 94% |
| deadlift | G | 10/32 (31%) | 1.88 | 112/164 | 63% |
- 데드리프트 G가 나쁜 것은 모캡 엉덩이 점이 COCO 엉덩이와 달라 2D 렙 세기가 흔들리기 때문으로 보인다(앱 경로 P는 50%).

## A. 판정 일치
판정 렙 = 두 쪽 모두 그 키를 판정한 렙. 정밀도·재현율은 H(A1) 또는 G(A2)를 기준으로 한 앱(P) 값.

### A1 앱 vs 모캡 3D (같은 렙) — 게이트 강제
| 운동 | 키 | 판정 렙 | 모캡 발화 | 앱 발화 | 일치 | κ | 정밀도 | 재현율 |
|---|---|---|---|---|---|---|---|---|
| squat | squat_knee_valgus (front) | 176 | 84 | 85 | 0.64 | 0.28 | 0.62 | 0.63 |
| squat | squat_shallow | 80 | 5 | 6 | 0.99 | 0.90 | 0.83 | 1.00 |
| squat | squat_no_lockout | 176 | 34 | 42 | 0.83 | 0.50 | 0.55 | 0.68 |
| squat | squat_hips_first | 175 | 0 | 1 | 0.99 | – | – | – |
| squat | squat_lean_drift / depth_fade | 16 | 1 / 2 | 2 / 3 | 0.94 | 0.64 / 0.77 | | |
| pushup | pushup_hip_pike | 176 | 42 | 126 | 0.52 | **0.22** | 0.33 | 1.00 |
| pushup | pushup_no_lockout | 176 | 90 | 100 | 0.90 | **0.80** | 0.86 | 0.96 |
| pushup | pushup_head_up | 176 | 8 | 21 | 0.89 | 0.30 | 0.24 | 0.62 |
| pushup | pushup_hip_sag / head_drop | 176 | 0 | 0 | 1.00 | – | – | – |
| pushup | pushup_shallow | 80 | 1 | 1 | 1.00 | 1.00 | | |
| diamond_pushup | pushup_hip_pike | 180 | 50 | 120 | 0.61 | 0.32 | 0.42 | 1.00 |
| diamond_pushup | pushup_no_lockout | 181 | 102 | 114 | 0.84 | 0.68 | 0.82 | 0.92 |
| diamond_pushup | pushup_head_up | 181 | 8 | 36 | 0.81 | 0.17 | 0.14 | 0.62 |
| barbell_row | row_torso_swing | 155 | 4 | 4 | 1.00 | 1.00 | 1.00 | 1.00 |
| barbell_row | row_standing_up / short_pull | 65 | 1 / 1 | 1 / 2 | 1.00 / 0.98 | 1.00 / 0.66 | | |
| barbell_row | row_head_up | 147 | 0 | 0 | 1.00 | – | | |
| barbell_dead_row | row_torso_swing | 151 | 0 | 8 | 0.95 | 0 | 0 | – |
| deadlift | deadlift_lean_back | 154 | 23 | 0 | 0.85 | 0 | – | 0 |
| deadlift | deadlift_hips_first / no_lockout | 153 | 5 / 3 | 1 / 8 | 0.96 / 0.94 | −0.01 / 0.16 | | |
- 게이트 on(앱 그대로): 스쿼트 무릎 모임 176렙 κ 0.27, 로우 반동 23렙 κ 1.00(3/3). 다른 키는 판정 렙이 없거나 양쪽 0.

### A2 앱 vs 모캡 전체(2D·3D, 진실 렙 짝) — 게이트 강제
| 운동 | 키 | 판정 렙 | 모캡 발화 | 앱 발화 | κ | 정밀도 | 재현율 |
|---|---|---|---|---|---|---|---|
| squat | squat_knee_valgus (front) | 160 | 74 | 77 | 0.28 | 0.61 | 0.64 |
| squat | squat_no_lockout | 160 | 31 | 38 | 0.17 | 0.32 | 0.39 |
| squat | squat_shallow | 68 | 0 | 1 | – | | |
| pushup | pushup_hip_pike | 157 | 34 | 107 | 0.19 | 0.30 | 0.94 |
| pushup | pushup_no_lockout | 157 | 92 | 99 | 0.53 | 0.79 | 0.85 |
| pushup | pushup_head_up | 157 | 6 | 16 | 0.13 | 0.12 | 0.33 |
| diamond_pushup | pushup_head_drop | 160 | 11 | 1 | −0.01 | 0 | 0 |
| barbell_row | row_torso_swing | 158 | 7 | 4 | 0.72 | 1.00 | 0.57 |
| barbell_dead_row | row_torso_swing | 147 | 5 | 6 | 0.72 | 0.67 | 0.80 |
| deadlift | deadlift_lean_back | 102 | 20 | 0 | 0 | – | 0 |
- A2는 A1보다 κ가 낮다(no_lockout 0.50 → 0.17, 0.80 → 0.53). 2D가 달라지면 렙 구간과 렙 안 최대각이 바뀌기 때문이다.

## B. 정답 세트(Fit3D) 오경보율 — 판정 렙 중 발화
| 키 | 앱 P (게이트 강제) | 모캡 3D H | 모캡 G | 기본 전달 |
|---|---|---|---|---|
| pushup_hip_pike | 72% (126/176) | 24% | 27% | 꺼짐 |
| pushup_no_lockout | 57% | 51% | 56% | 꺼짐 |
| squat_knee_valgus (게이트 on) | 48% (84/176) | 48% | 46% | 꺼짐 |
| squat_no_lockout | 24% | 19% | 19% | 꺼짐 |
| pushup_head_up | 12% | 5% | 2% | 꺼짐 |
| squat_shallow | 8% | 6% | 0% | 켜짐 |
| row_torso_swing | 3% (on 13%, 3/23) | 3% | 3% | 켜짐 |
| row_short_pull / standing_up | 3% / 2% | 2% / 2% | 0% / 0% | 켜짐 |
| squat_hips_first, pushup_hip_sag, head_drop, row_head_up | 0–1% | 0% | 0–1% | 켜짐 |
- 모드별(앱 게이트 on): strict는 squat_knee_valgus를 0%로, row_torso_swing을 39%(9/23)로 바꾼다. relaxed는 row_short_pull 55%(6/11), row_standing_up 27%(3/11)를 울린다.

## C. 결함 주입 — 규칙 논리 검증
G 경로, 클립마다 카메라 1대(8명), 게이트 강제. "기준" = 주입 전 같은 렙. 괄호는 앱이 잰 3D 지표 중앙값.

| 키 (기준값) | 주입 크기 → 검출률 | 50% 검출 최소 크기 | 판단 |
|---|---|---|---|
| squat_knee_valgus (< 1.0) | 기준 48% (1.00) · 0.1 65% · 0.3 75% · 0.5 100% (0.65) | 0.1 | 논리 맞음. 정상 렙이 이미 기준값 근처라 오경보가 크다 |
| squat_shallow (기준 렙 +15°) | 기준 0% (63°) · 0.2 12% (81°) · 0.3 69% (90°) · 0.4 88% | 0.3 (무릎 약 +27°) | 맞음 |
| squat_hips_first (> 8°) | 기준 0% · 15° 15% · 20° 40% · 30° 73% (10.9) | 30° 상체 숙임 | 맞음, 둔함 |
| squat_no_lockout | 기준 38% (132°) · 0.1–0.5 44–75% (128–135°) | 반응 없음 | **쓸 수 없음**: 렙 구간에 위 자세가 없다 |
| pushup_hip_sag (> 0.14) | 기준 0% · 0.12 25% (0.121) · 0.16 82% (0.163) | 0.16 (몸길이의 16%) | 맞음, 둔함 |
| pushup_hip_pike (< −0.08) | 기준 30% · 0.08 60% · 0.12 95% | 0.08 | 맞음, 정상 렙 오경보 30% |
| pushup_shallow (+15°) | 기준 6% (84°) · 0.3 75% (105°) | 0.3 (팔꿈치 약 +20°) | 맞음 |
| pushup_no_lockout | 기준 75% (148°) · 0.1–0.5 62–88% | 반응 없음 | **쓸 수 없음** |
| pushup_head_drop (> 0.376) | 45°에서 2% (0.145) | 없음 | **사실상 울리지 않음** |
| pushup_head_up (< −0.15) | 기준 15% · 30° 38% · 45° 50% | 45° | 둔함 |
| row_torso_swing (> 39.9°) | 기준 2% (4.7°) · 30° 17% · 40° 39% · 50° 83% (45°) | 50° | 맞음, 표준값이 매우 느슨함 |
| row_standing_up (기준 렙 −10°) | 기준 0% · 10° 39% · 15° 56% · 20° 83% | 15° | 맞음 |
| row_short_pull (−0.10) | 기준 0% (0.24) · 0.2 56% · 0.4 88% | 0.2 | 맞음 |
| row_head_up (< −0.15) | 기준 2% · 45° 32% (−0.113) | 없음 | 둔함 |
- 주입으로 렙 수가 바뀐 클립은 대부분 0–1개였다. 예외는 no_lockout(푸시업 최대 7클립)과 row_short_pull(4클립)이다.

## E. 정답 세트 vs 오답 세트 — 렙 단위
경고 ≥ 1개인 렙 비율. 앞 = 그 모드에서 전달되는 키, 뒤 = 판정된 모든 자세 키. 앱 게이트 그대로.

| 운동 | 모드 | 정답 세트 Fit3D 오경보율 | 오답 세트 Ex3D 검출률 |
|---|---|---|---|
| squat | strict | 0% / 0% (176렙) | 5% / 21% (120렙) |
| squat | standard | 0% / 48% | 2% / 38% |
| squat | relaxed | 0% / 0% | 2% / 17% |
| pushup | strict | 0% / 0% (169렙, 판정 0렙) | 19% / 46% (149렙) |
| pushup | standard | 0% / 0% | 0% / 7% |
| pushup | relaxed | 0% / 0% | 0% / 7% |
| barbell_row | strict | 6% / 6% (155렙) | 24% / 24% (108렙) |
| barbell_row | standard | 2% / 2% | 0% / 0% |
| barbell_row | relaxed | 2% / 5% | 0% / 20% |
- Fit3D 푸시업은 대각 카메라라 앱이 판정을 하지 않아 0%다. 게이트를 강제하면(보조, standard 전달 키) Fit3D 오경보율은 스쿼트 4%(7/176), 푸시업 1%(2/176), 로우 4%(6/155)다.
- squat standard "모든 키" 48% / 38%는 대부분 squat_knee_valgus다. 두 세트에서 비율이 같아 구분하지 못한다(정답 48%, 오답 45%).

키별(앱 게이트, 판정 렙 중 발화, 정답 / 오답):
| 키 | strict | standard | relaxed |
|---|---|---|---|
| row_torso_swing | 39% / 31% | 13% / 0% | 13% / 0% |
| row_standing_up | 0% / 0% | 0% / 0% | 27% / 29% |
| row_short_pull | 0% / 0% | 0% / 0% | 55% / 10% |
| squat_knee_valgus | 0% / 7% | 48% / 45% | 0% / 0% |
| squat_no_lockout | – / 28% | – / 28% | – / 28% |
| squat_hips_first | – / 9% | – / 5% | – / 5% |
| pushup_hip_sag | – / 28% | – / 0% | – / 0% |
| pushup_hip_pike | – / 37% | – / 0% | – / 0% |
| pushup_head_up | – / 9% | – / 0% | – / 0% |
| pushup_no_lockout | – / 10% | – / 10% | – / 10% |
| pushup_head_drop, shallow, depth_fade, squat_shallow, lean_drift, depth_fade, row_head_up | 0% | 0% | 0% |

## D. Exercise3D AI 라벨(2차 PT 엄격) 항목별 — standard, 앱 경로
| 라벨 → 앱 키 | tip·error 렙 적중률 | good 렙 발화 | 판정 안 됨 |
|---|---|---|---|
| pu2_head_drop → pushup_head_drop | 0/100 | – | 50 |
| row2_head → row_head_up | 0/84 | – | 25 |
| row2_pull_height → row_short_pull | 0/59 | – | 50 |
| row2_torso_angle → row_standing_up | 0/59 | – | 50 |
| row2_torso_hold → row_torso_swing | 0/42 | 0/42 | 25 |
| sq2_torso_lean → squat_lean_drift | 0/26 | 0/5 | 89 |
| sq2_depth → squat_shallow | 0/14 | 0/30 | 76 |
| sq2_valgus → squat_knee_valgus | – | 25/55 (45%) | 65 |
| sq2_lockout → squat_no_lockout | – | 18/65 (28%) | 55 |
| pu2_lockout → pushup_no_lockout | – | 9/100 (9%) | 50 |
| sq2_hips_first → squat_hips_first | – | 3/65 (5%) | 55 |
| pu2_hip_sag / hip_pike / head_up / depth | – | 0/100 · 0/100 · 0/100 · 0/70 | 50–80 |
- 라벨이 개선점으로 보는 것들은 앱 규칙과 정의가 다르다. 예를 들어 로우 상체 각도와 당김 높이는 절대값이고, 앱은 첫 3렙 대비 변화를 본다. 정적 머리 처짐도 앱은 렙 안 변화량으로 잰다. 그래서 적중률이 0%다.

## 규칙 신뢰도 정리
| 묶음 | 규칙 | 근거 |
|---|---|---|
| 믿을 만함 (논리 맞음, 3D 오차에 강함, 정답 세트 오경보 ≤ 8%) | squat_shallow, pushup_shallow, row_torso_swing, row_standing_up, row_short_pull | A1 κ 0.66–1.0, C 단조 반응. 단 발화 표본이 작다. 표준 row_torso_swing은 40–50°라야 울린다 |
| 논리는 맞지만 둔함 | squat_hips_first(30°), pushup_hip_sag(몸길이 16%), pushup_head_up, row_head_up | C에서 큰 결함에만 반응 |
| 3D 오차에 약함 | pushup_hip_pike(κ 0.22), pushup_head_up(0.30), squat_knee_valgus(0.28), deadlift_lean_back(0) | A1 |
| 정답 세트에서 울림 (정의·기준값 문제) | pushup_no_lockout 56%, squat_knee_valgus 46%, pushup_hip_pike 27%, squat_no_lockout 19% (모캡 G 기준) | B |
| 쓸 수 없음 | squat_no_lockout, pushup_no_lockout(주입 무반응), pushup_head_drop(45°도 못 잡음) | C |
| 평가 못 함 | squat_heel_rise(모캡 발 없음, 기본 꺼짐), row_shrug(꺼짐), pushup_hand_position, 추세 키(lean_drift, depth_fade: 판정 렙 4–31개) | |

## 한계
- Fit3D 카메라가 모두 대각이다. 앱 게이트 그대로는 대부분 판정되지 않아, 판정 일치는 게이트를 강제한 결과다. 측면 영상에서의 정확도는 따로 재야 한다.
- 모캡 2D의 얼굴 점은 코·머리 중점으로 합성했다. 엉덩이 점은 COCO와 정의가 다르다(데드리프트 렙 세기에 영향).
- 결함 주입은 관절 위치를 직접 옮겼다. 진폭 축소에서는 뼈 길이가 조금 줄어든다. 클립 8개라 크기별 대상 렙이 14–41개다.
- Exercise3D 영상은 3D 시점(사선·측면·정면)이 섞여 있다. E의 오답 세트 검출률은 앱 게이트를 통과한 렙만 판정된 값이다.

## 재현
- 실행 폴더(Mac): `~/bpt-runs/judge-eval-20261120/`. Fit3D 원본에서 뽑은 파일과 30 fps 영상은 평가 뒤 지웠다. 모캡 CSV, 재생 JSON은 남겼다.
- 코드: 이 브랜치의 `scripts/judge_eval/fit3d_gt.py`(prep / fault), `run_fit3d.py`(runs / faults / ex3d), `analyze.py`, `tables.py`. pose-replay는 이 브랜치 87cbe3e를 release로 빌드했다.
- 모델 weight sha1: XS 63cacf1, RTMPose-m Halpe26 123e052.
- 실행 시간(Mac, 벽시계): Fit3D 추출(Drive 스트리밍) 약 1시간 55분, Fit3D 192클립 재생 1시간 31분, Exercise3D 약 10분, 결함 주입 1분 미만. 전체 약 3시간 40분.
