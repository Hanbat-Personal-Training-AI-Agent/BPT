# 자세 규칙 기준값 조정 — 사전 등록 (2026-11-20, 시험 세트 결과를 보기 전)

- 기준: `eval/judge-accuracy-20261120` 850464c(평가 결과 [judge_accuracy_20261120.md](judge_accuracy_20261120.md)). 브랜치 `ai/rules-tune-20261120`.
- 이 평가 전에 본 것: 위 평가의 **전체(8명·13세트 합친)** 숫자. 아래 분할로 나눈 규칙별 결과는 아직 보지 않았다.
- **앱 기본값은 바꾸지 않는다.** 후보는 새 엄격도 `tuned`(pose-replay `--strictness tuned`)로만 켜진다. Flutter 값으로는 선택되지 않는다(`FormStrictness(flutterValue:)`는 strict/standard/relaxed만 받는다). 채택은 사용자 승인 사항이다.
- **라벨 정의(데이터셋 단위)**: 정답 세트 = Fit3D(전문 수행자), 오답 세트 = Exercise3D(비전문가 수행). 렙마다 라벨을 따로 붙이지 않는다. 정답 세트에서 울리면 오경보, 오답 세트에서 울리면 검출로 센다.

## 분할 (사람·세션 단위, 렙 단위로 나누지 않는다)
- Fit3D 조정 세트: s03 s05 s08 s10. 시험 세트: s04 s07 s09 s11. 한 사람의 모든 동작·카메라가 한쪽에만 들어간다.
- Exercise3D 조정 세트: squat_0000 squat_0002, pushup_0000 pushup_0002, barbellrow_0000 barbellrow_0002. 시험 세트: 나머지(squat_0001 0003, pushup_0001 0003 0004, barbellrow_0001 0003). 세트의 카메라 3대는 같은 쪽에 둔다.
  - Exercise3D는 사람 대응표가 없다(manifest `SUBJECT_MAPPING_UNAVAILABLE`, 선언된 사람 수 3). 그래서 세션(세트) 단위로 나눈다. 같은 사람이 양쪽에 있을 수 있다(한계).
- 기준값·게이트·규칙 켜고 끄기는 조정 세트만 보고 정한다. 시험 세트는 마지막에 한 번 돌린다.

## 경로
- 앱 경로 P: P_standard가 쓴 RTMPose-m Halpe26 2D CSV(`--keypoints-dir`) → 원래 XS(weight sha1 63cacf1) → 제약 on, lookahead 5 → 3D 판정. 모캡이 아니라 앱 출력으로 정한다.
- 운동: squat, pushup, barbell_row(앱 row). 보조 오경보 확인: diamond_pushup(pushup), barbell_dead_row(row). deadlift는 다루지 않는다(키 전부 기본 꺼짐, Ex3D 영상 없음).
- 판정 단위: 앱이 센 렙. "발화" = 그 렙의 `warnings`(3D 판정 조건 성립)에 키가 있음. 전달 등급(개선=연속 2렙, 참고=세트 끝)은 따지지 않는다(앞 평가와 같다).
- **분모 = 그 운동에서 앱이 센 모든 렙**(시점 게이트로 판정하지 않은 렙도 "안 울림"으로 센다). 사용자가 실제로 받는 것을 재기 위해서다. 판정 렙 수도 같이 적는다.

## 조정 방법
1. **지표 실행 M**: 후보 코드에서 모든 측면·정면 규칙을 시점과 무관하게 판정하게 하고(판정 전용 우회, 렙 세기·게이트 상태는 그대로), 새 락아웃 지표를 켠 채 조정·시험 세트 모두를 한 번 돌린다. 렙마다 규칙 값 q를 얻는다(기준값과 무관한 값).
2. 규칙마다 q를 "q > t면 발화" 방향으로 맞춘다.
   | 키 | q |
   |---|---|
   | squat_hips_first | hips_first_torso_rise (그리고 hip 상승 속도 > 어깨 상승 속도일 때만) |
   | squat_shallow | knee_min − 첫 3렙 knee_min 중앙값 |
   | squat_no_lockout | 새 지표: max(세트 최대 − lockout_knee_max, 세트 최대 − lockout_hip_angle_max) |
   | squat_knee_valgus | −knee_ankle_gap_ratio_min |
   | squat_lean_drift / squat_depth_fade | 마지막 3렙 평균 − 첫 3렙 평균(torso_at_bottom / knee_min) |
   | pushup_hip_sag | hip_dev_max |
   | pushup_hip_pike | −hip_dev_min |
   | pushup_shallow | elbow_min − 첫 3렙 중앙값 |
   | pushup_no_lockout | 새 지표: 세트 최대 − lockout_elbow_max |
   | pushup_head_drop | head_dev_change_max |
   | pushup_head_up | −head_dev_change_min |
   | pushup_depth_fade | 추세(elbow_min) |
   | row_torso_swing | torso_max − torso_min |
   | row_standing_up | 첫 3렙 torso_mean 중앙값 − torso_mean |
   | row_short_pull | 첫 3렙 elbow_behind_max 중앙값 − elbow_behind_max |
   | row_head_up | −head_dev_change_min |
   - 그대로 두는 키: pushup_hand_position(셋업, 첫 렙만), row_shrug(앱에서 꺼짐, 3D 지표 없음), squat_heel_rise(꺼짐).
3. **기준값**: 조정 세트 정답 세트(Fit3D 해당 운동, 주 동작만) 렙 중 q > t 비율 ≤ 5%인 t 가운데 오답 세트(Ex3D 조정 세션) 검출률이 가장 큰 것. 같으면 오경보가 작은 쪽. 오경보는 **시점 게이트를 끈 M 기준**으로 잰다(앱 게이트로는 Fit3D 대각 카메라 렙이 거의 판정되지 않아 오경보가 0으로 보이기 때문). t는 덜 민감한 쪽으로 반올림한다(각도 0.5°, 비율 0.005).
4. **규칙을 켜 둘 조건**(조정 세트): 검출률 − 오경보율 ≥ 5%p. 앞 평가에서 κ < 0.4였던 키(pushup_hip_pike, squat_knee_valgus, pushup_head_up)는 추가로, 조정 세트 Fit3D에서 같은 렙의 모캡 3D(H, 같은 2D) 판정과 새 기준값의 κ ≥ 0.4여야 한다. 못 넘으면 tuned에서 전달하지 않는다(판정·기록은 한다).
5. **시점 게이트 완화**: 키별로, 조정 세트에서 (a) Fit3D 대각 카메라(54–78°)에서 앱 q와 모캡 q의 피어슨 r ≥ 0.6, (b) Ex3D 같은 물리적 렙(카메라끼리 시간 겹침 ≥ 짧은 쪽 50%)에서 앱 게이트가 막는 카메라의 q와 통과하는 카메라의 q의 r ≥ 0.6. 둘 다 넘으면(b에 쌍이 10개 미만이면 a만) 그 키는 tuned에서 시점과 무관하게 판정한다. 못 넘으면 앱 게이트 그대로다. 완화는 판정 전용이다(렙 세기·`setup_side_view`는 그대로).
6. **no_lockout 렙 구간**: 기존 렙 구간(내려가기 시작~렙 셈)은 위 자세(락아웃)를 담지 않는다. tuned에서만 렙 시작 전 최대 30프레임(앞 렙이 끝난 뒤 프레임, 앞 렙의 락아웃 또는 첫 렙 전 선 자세)을 렙 프레임에 더해 lockout_* 최댓값을 잰다. 판정은 기존처럼 세트 최대 대비(belowSetMax). 그래서 렙 k의 발화는 앞 렙의 락아웃을 본다(참고 등급이라 세트 끝에 말하므로 한 렙 밀림은 전달에 영향이 없다). 기존 지표 이름·정의(`knee_max`, `elbow_max`, 오버레이, fault evidence)는 그대로 둔다.
7. **pushup_head_drop**: 지표는 그대로 두고 3번 방법으로 기준값을 다시 정한다. 추가로 앞 평가 결함 주입(C, 모캡 G 경로)에서 고개 숙임 30°·45° 렙의 head_dev_change_max가 새 기준값을 넘는 비율을 적는다. 4번 조건을 못 넘으면 tuned에서 뺀다.

## 시험 세트 보고
- 키·운동별: 오답 세트 검출률, 정답 세트 오경보율(분모 = 모든 렙, 95% Wilson 구간), standard / strict / tuned. standard·strict는 앞 평가 실행(P_standard, P_strict)에서 시험 세트만 골라 다시 센다.
- 운동별 렙 단위 "경고 ≥ 1개"(각 모드에서 전달되는 키 기준)와 세트(클립) 단위 "경고 ≥ 1렙" 비율.
- 바꾼 키의 모캡 일치: 시험 세트 Fit3D에서 tuned P vs tuned H(같은 2D + 모캡 3D)의 κ, 같은 렙.
- 렙 세기: tuned 실행의 클립별 렙 끝 프레임이 P_standard와 같은지.
- **성공 기준**(키별): 시험 세트 정답 세트 오경보율 ≤ 5%이고 오답 세트 검출률이 standard보다 높을 것. 못 넘은 키는 그대로 적는다.
- Ex3D 검출률은 카메라별로도 적는다(시점에 따른 3D 오차가 검출로 보일 수 있어서).

## 한계(미리 적음)
- 렙 라벨이 데이터셋 단위라 "오답 세트 검출"에는 실제로는 바른 렙도 섞여 있다. 검출률 상한이 100%가 아니다.
- 정답 세트(Fit3D)는 대각 카메라(54–78°)뿐, 오답 세트(Ex3D)는 측면·후면 카메라가 섞여 있다. 시점 차이가 두 세트 차이에 섞인다.
- 조정 세트가 Fit3D 4명, Ex3D 6세션으로 작다.

## 수정 (조정 세트만 보고, 시험 세트 실행 전, 2026-11-20)
- **수정 1**: 오경보 ≤ 5%를 "모든 렙" 분모와 "그 규칙이 판정한 렙(q 있음)" 분모 **둘 다**에 건다. 모든 렙 분모만 쓰면 판정 렙이 적은 규칙(기준 렙 3개 뒤에만 판정하는 shallow·standing_up·short_pull, 6렙부터인 추세 규칙)이 판정한 렙마다 울리는 기준값(예: squat_depth_fade −27°, squat_shallow 0°)이 뽑혔다.
- **수정 2**: 조정 세트 정답 세트에서 판정 렙이 20개 미만인 규칙은 기준값 근거가 없다고 보고 앱 값과 standard 전달을 그대로 둔다(squat_lean_drift 4렙, squat_depth_fade 4렙, pushup_depth_fade 6렙 — Fit3D 세트가 5–6렙이라 추세 규칙이 거의 판정되지 않는다).
- **수정 3**: 게이트 완화 조건 (a)에 r을 계산한 렙 ≥ 20을 더한다(squat_lean_drift가 4렙의 r로 통과했다).
- 시뮬레이터 확인: 조정 스크립트의 q 계산이 M 실행(standard 기준값)의 3D 경고를 그대로 재현한다(Fit3D 4660, Ex3D 2195 판정, 불일치 0).
- 조정 결과(시험 세트 전 고정): [rules_tune_20261120_tuning.json](rules_tune_20261120_tuning.json), 코드 `FormStrictness.tuned*`.
