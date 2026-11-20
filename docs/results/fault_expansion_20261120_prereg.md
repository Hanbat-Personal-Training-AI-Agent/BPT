# 자세 경고 확장 — 사전 등록 (2026-11-20, 조정·시험 결과를 보기 전)

- 브랜치 `ai/fault-expansion-20261120`(기준 `ai/rules-tune-20261120` 4f557c8). 측정 지도: [fault_expansion_20261120_map.md](fault_expansion_20261120_map.md)(78275a9).
- 이 문서를 쓰기 전에 본 것: 앞 두 평가([judge_accuracy_20261120.md](judge_accuracy_20261120.md) 전체 숫자, [rules_tune_20261120.md](rules_tune_20261120.md) 조정·시험 숫자). 새 지표 5개의 값은 아직 한 번도 계산하지 않았다.
- **앱 기본값(standard)은 바꾸지 않는다.** 새 키와 다시 정한 로우 기준값은 `strict` 모드에만 들어간다(새 판정 층 `FormCommonConfig.faultExpansion`, strict만 켬). strict를 기본 모드로 할지는 사용자 결정이다.
- **라벨(데이터셋 단위)**: 정답 세트 = Fit3D(전문 수행자), 오답 세트 = Exercise3D(비전문가 수행). 렙마다 라벨을 따로 붙이지 않는다. 정답 세트에서 울리면 오경보, 오답 세트에서 울리면 검출로 센다.

## 대상 키
| 키 | 운동 | 등급 | q (q > t면 발화) |
|---|---|---|---|
| squat_heel_rise | squat | 개선 | `heel_rise_max`(2D Halpe26 뒤꿈치−엄지발가락 높이차/정강이, 렙 첫 값 − 최소값; 3D 판정은 같은 프레임 2D 값을 빌림) |
| pushup_elbow_flare | pushup | 개선 | `elbow_flare_bottom`(3D, 팔꿈치 최소 프레임 양팔 상완 벌림각 평균, 도) |
| row_setup_upright | row | 개선 | 90 − `torso_mean`(3D 지면 대비 몸통각, 도) |
| row_leg_drive | row | 개선 | `knee_ext_pull`(3D, 렙 시작~팔꿈치 최대 후방 프레임 무릎각 최대 − 렙 첫 무릎각, 도) |
| row_shrug | row | 개선 | `shoulder_elev_rise`(3D, 몸통축 방향 어깨 중점 상승/L, 렙 첫 프레임 대비 최대) |
| row_torso_swing (재조정) | row | 우선 | `torso_max − torso_min` |
| row_standing_up (재조정) | row | 개선 | 첫 3렙 `torso_mean` 중앙값 − 이번 값 |
| row_short_pull (재조정) | row | 개선 | 첫 3렙 `elbow_behind_max` 중앙값 − 이번 값 |
정의는 지도 문서와 같다. 새 지표는 `faultExpansion`이 켜졌을 때만 계산·기록한다(standard 보고서는 그대로).

## 분할 (rules_tune 사전 등록과 같음)
- Fit3D 조정: s03 s05 s08 s10. 시험: s04 s07 s09 s11. 주 동작(squat, pushup, barbell_row)만 판정 기준에 쓰고, 변형(diamond_pushup, barbell_dead_row)은 보조 오경보로 적는다.
- Exercise3D 조정: squat_0000 0002, pushup_0000 0002, barbellrow_0000 0002. 시험: 나머지 7세트. 카메라 3대는 같은 쪽.
- 기준값·전달 여부·게이트는 조정 세트만 보고 정한다. 시험 세트는 마지막에 한 번 돌린다.

## 실행
- 앱 경로: rules_tune과 같은 RTMPose-m Halpe26 2D CSV(Fit3D `P_on`, Ex3D `P_video`) → 원래 XS → 3D 판정.
- **X**(지표 실행): 앱 경로, `--strictness strict`(faultExpansion 켬), `--view-free-keys all`(판정 전용 시점 우회). 조정·시험 모두 한 번. 렙마다 q를 얻는다.
- **HX**: 같은 2D + Fit3D 모캡 3D(`--gt3d-dir`), 나머지는 X와 같다(Fit3D만).
- **GX**: 모캡 투영 2D + 모캡 3D, 클립당 카메라 1대(judge-eval `index_faults.json`, 시점각이 가장 작은 카메라). 2D CSV에 Halpe26 발점을 넣는다: 엄지발가락 = Fit3D 25관절의 발 앞쪽 점(왼 18, 오른 20), 새끼발가락 = 17/19, 뒤꿈치 = 발목 − 0.3 × (발가락 − 발목)(Fit3D에 뒤꿈치 점이 없어 만든 점), 머리끝 = 머리(10), 목 = 목(9), 골반 = 골반(0). 결함 주입의 0 크기(기준)다.
- **결함 주입 C2**: GX에 결함을 넣는다(judge-eval `fit3d_gt.py inject`와 같은 방식: 렙 안에서 sin² 가중 w, 9프레임 평활, 월드 좌표). 크기:
  - squat_heel_rise: 발을 발가락 축으로 회전(뒤꿈치 올림) 5, 10, 15, 20, 30° × w. 발목·뒤꿈치가 따라 오르고 무릎 위는 그대로.
  - pushup_elbow_flare: 팔꿈치를 어깨−손목 축 둘레로 바깥쪽 10, 20, 30, 45° × w 회전(손목 고정).
  - row_setup_upright: 골반 위 상체를 위쪽으로 5, 10, 15, 20, 30° 회전(모든 렙, 렙 안 일정).
  - row_leg_drive: 무릎을 골반−발목 선 쪽으로 0.2, 0.4, 0.6, 0.8 × w 이동(무릎 폄).
  - row_shrug: 어깨·팔을 몸통축 머리쪽으로 0.02, 0.04, 0.06, 0.08, 0.12 × L × w 이동.
  - 재조정 로우 키 3개: judge-eval C 결과(같은 G 경로, 지표는 기준값과 무관)를 그대로 쓴다.
- 무거운 작업은 `lockf -k /tmp/bpt-heavy.lock`. Fit3D 영상·이미지는 열지 않는다(관절 JSON·카메라 값만 씀). Ex3D는 로컬에서만.

## 기준값 (조정 세트)
1. 키마다 X 조정 세트 Fit3D 주 동작 렙의 q로, q > t 비율이 **모든 렙 분모와 판정 렙(q 있음) 분모 둘 다 ≤ 5%**인 t 중 Ex3D 조정 렙 검출률이 가장 큰 것(같으면 오경보가 작은 쪽). 시점 게이트를 끈 X로 잰다. t는 덜 민감한 쪽으로 반올림(각도 0.5°, 비율 0.005).
2. 조정 세트 Fit3D에서 판정 렙이 20개 미만이면 근거 없음 → 그 키는 전달하지 않는다(재조정 로우 키는 standard 값으로 둔다).

## 전달 조건 (조정 세트, 모두 만족해야 strict에서 전달)
1. **분리**: 게이트 없는 X에서 Ex3D 검출률 − Fit3D 오경보율 ≥ 5%p.
2. **결함 주입 단조성**: 조정 피험자(s03 s05 s08 s10) C2에서, 주입 렙 중 q > t 비율이 크기를 키울 때 줄지 않고(5%p 이내 감소는 허용), 가장 큰 크기에서 ≥ 50%. 같은 렙의 q 중앙값도 크기에 따라 줄지 않는다.
3. **모캡 일치**: 조정 Fit3D 같은 렙에서 X 판정과 HX 판정의 κ ≥ 0.4. 두 쪽 중 하나라도 발화가 0이라 κ를 정의할 수 없으면 "판정 불가"로 적고 이 조건은 건너뛴다. squat_heel_rise는 2D 전용이라 X와 HX가 같은 값이므로 대신 X 대 GX(모캡 투영 2D, 만든 뒤꿈치)를 렙 시간 겹침(짧은 쪽 50% 이상)으로 짝지어 κ를 잰다.
- 못 넘은 새 키: strict에서 판정·기록만 하고 전달하지 않는다(심층 분석으로 넘김). 못 넘은 재조정 로우 키: strict도 standard 값으로 둔다(지금 strict 7°보다 오경보를 늘리지 않기 위해).

## 시점 게이트 (키별)
- 기본은 앱 게이트 그대로다: 로우·푸시업 = 세션 측면 판정, 스쿼트 = 렙 정면 비율 < 0.5.
- rules_tune 5번과 같은 조건이면 그 키는 strict에서 시점과 무관하게 판정한다: (a) 조정 Fit3D 대각 카메라에서 X q와 HX q의 피어슨 r ≥ 0.6(렙 ≥ 20), (b) Ex3D 같은 물리적 렙에서 앱 게이트가 막는 카메라 q와 통과하는 카메라 q의 r ≥ 0.6(쌍 < 10이면 a만). squat_heel_rise는 2D 지표라 (a) 대신 X 대 GX r을 쓴다.

## 시험 세트 보고
- 실행 **S**: 앱 경로, 새 strict(정한 기준값·게이트), 게이트 우회 없음. 비교: judge-eval의 P_standard, P_strict(이전 strict)를 시험 세트만 다시 센다.
- 운동별: 전달되는 경고 종류 수(standard / 이전 strict / 새 strict), 키별 검출·오경보(분모 = 앱이 센 모든 렙, 95% Wilson), 렙 단위 "경고 ≥ 1개"(그 모드에서 전달되는 키 기준).
- 같은 렙을 게이트 없는 X(시험 세트)로도 적는다(Fit3D가 대각 카메라뿐이라 앱 게이트로는 측면 키 오경보가 판정 0건이 되기 때문).
- 키별 성공 기준: 시험 세트 게이트 없는 Fit3D 오경보 ≤ 5%이고 Ex3D 검출 > standard. 못 넘은 것은 그대로 적는다.
- 결함 주입: 키별·크기별 주입 렙 발화 비율(조정·시험 피험자 따로).
- 모캡 κ(시험 세트, X 대 HX), Ex3D 카메라별 검출, 변형 동작 오경보, 렙 세기(S 클립별 렙 끝 프레임 = P_standard).

## 한계 (미리 적음)
- 렙 라벨이 데이터셋 단위라 오답 세트 검출에는 바른 렙도 섞여 있다(검출 상한이 100%가 아님). 정답 세트는 대각 카메라, 오답 세트는 측면·후면이 섞여 시점 차이가 두 세트 차이에 섞인다.
- Fit3D 뒤꿈치는 관측점이 아니라 만든 점이다. 뒤꿈치 결함 주입과 모캡 κ는 이 근사에 기댄다.
- 위쪽은 카메라 −y다(재생에는 중력이 없다). 절대 몸통각 키(row_setup_upright)는 카메라 기울기에 영향을 받는다.
- 조정 세트가 Fit3D 4명, Ex3D 6세트로 작고 앞 평가에서 조정 기준값이 시험 세트로 일반화되지 않은 적이 있다.

## 수정 1 (사용자 요구 추가, 어떤 지표도 계산하기 전, 2026-11-20)
- **PT 셋업·비율 키 추가**: squat_stance_width, squat_above_parallel, squat_torso_shin, pushup_hand_width, pushup_hand_under_shoulder, row_grip_width, row_stance_width, row_bar_path(전달 후보), deadlift_stance_width·grip_width·bar_path(기록만). 정의·목표·근거는 [지도](fault_expansion_20261120_map.md) "추가" 절. 기준값은 PT 표준을 옮긴 고정값이며 **Fit3D로 조정하지 않는다**.
- **row_setup_upright는 조정 키에서 PT 키로 옮긴다**(30°, 카탈로그 strict). 조정 키는 squat_heel_rise, pushup_elbow_flare, row_leg_drive, row_shrug 4개와 재조정 로우 키 3개다.
- **PT 키 전달 조건**: 측정이 맞는지만 본다 — (2) 결함 주입 단조성, (3) 모캡 κ ≥ 0.4(정의될 때). 분리 조건 (1)은 걸지 않는다(PT 기준이라 전문가도 벗어날 수 있다). Fit3D 오경보와 Ex3D 검출은 그대로 적고, **Fit3D 오경보 > 20%면 숫자와 함께 표시하되 PT 값은 바꾸지 않는다**.
- PT 키 결함 주입(GX, 조정 피험자로 판정): 스탠스 좁힘 = 발목·발점과 무릎(절반)을 몸 중심선 쪽으로 현재 반간격의 0.1–0.5배 이동(× w 대신 렙 전체 일정); 그립 좁힘 = 손목·팔꿈치(절반)를 같은 방식으로 0.1–0.5배; 손 위치 = 손목·팔꿈치(절반)를 머리쪽으로 5, 10, 15, 20 cm(렙 전체); 바 경로 = 손목·팔꿈치(절반)를 전방으로 5, 10, 15, 20 cm × w; 몸통−정강이 = 골반 위 상체를 앞으로 5, 10, 20, 30° × w; 깊이 = judge-eval squat_shallow와 같은 축소 0.1–0.5 × w. 첫 렙 키는 첫 렙 발화로 센다.
- **개인 신체**: Fit3D 피험자마다 모캡 3D(G3d, m)에서 뼈 길이·어깨/골반 폭 중앙값(cm)을 계산해 캘리브레이션 대신 쓴다(`--bone-targets` byClip). 실행 **XB** = X + 개인 신체, **HX** = 같은 2D + 모캡 3D + 개인 신체(정답 cm). X는 개인 신체 없음(인구 평균 다리 길이 + 세션 폭).
- **cm 정확도 보고**: Fit3D 전체(조정+시험) 같은 렙(시작·끝 프레임 일치)에서 stance_cm, grip_cm, hand_offset_cm, bar_midfoot_cm, depth_cm, rom_cm, shoulder_width_cm, hip_width_cm의 MAE(cm)와 torso_shin MAE(도)를 XB 대 HX, X 대 HX로 적는다. 판정 기준이 아니라 보고다.
- PT 키 오경보·검출: Fit3D는 XB(개인 신체 있음, 앱 의도 경로)와 X(없음) 둘 다, Ex3D는 X(캘리브레이션 없음)로 적는다. 시험 세트 최종 실행 S도 Fit3D는 개인 신체를 준다.

## 수정 2 (사용자 요구, 지표 결과를 보기 전, 2026-11-20)
- Fit3D 개인 신체를 세 조건으로 비교한다. (1) **SMPL-X β, 앱 경로**: Fit3D가 주는 피험자별 SMPL-X 적합(`train/<subj>/smplx/squat.json`, 프레임별 β의 중앙값)으로 SMPL-X 중립 휴식 자세 메시를 만들고, 22개 공통 관절(골반 정렬, 능형 1e-3) 최소제곱으로 SMPL 중립 β를 구한 뒤, 앱 캘리브레이션 서버와 **같은 함수**(`server/calibration_modal/body.py`의 `project_to_height`(키 = SMPL-X 메시 키) → `h36m_joints`(앱 자산 `smpl_neutral_h36m.npz`) → `bone_lengths_cm`)로 뼈 길이·어깨/골반 폭을 낸다. 실행 **XS**. SMPL-X→SMPL 변환 단계는 앱에 없는 단계다(앱 캘리브레이션은 처음부터 SMPL β). (2) **모캡 뼈 길이(상한)**: 실행 XB. (3) **개인 신체 없음**: 실행 X.
- cm 정확도(MAE)는 세 조건 모두 HX(모캡 3D + 모캡 신체) 대비로 적는다. PT 키 오경보는 세 조건 모두 적고, 시험 세트 최종 실행 S의 Fit3D는 조건 (1)(앱 경로)로 돌린다.
- SMPL/SMPL-X 모델과 H36M 회귀 행렬은 팀 Modal 볼륨(bpt-weights, bpt-gvhmr)에서 로컬로 받아 쓰며 저장소에 넣지 않는다. Fit3D 자료는 올리지 않는다.
