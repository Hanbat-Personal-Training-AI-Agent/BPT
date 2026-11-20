# 자세 판정 정확도 평가 — 사전 등록 (2026-11-20, 결과를 보기 전)

- 기준 코드: main 79e2024. 브랜치 `eval/judge-accuracy-20261120`. 앱 기본값·모델은 바꾸지 않는다.
- pose-replay에 평가 전용 플래그 둘을 더한다(앱 경로 아님, 이 문서와 같은 커밋):
  - `--gt3d-dir DIR`: XS 대신 `DIR/<영상>_gt3d.csv`의 H36M17 3D를 프레임마다 state ok로 넣는다. 2D·렙 세기·규칙은 그대로다.
  - `--front-view-ratio R`: `common.frontViewShoulderRatio`(기본 0.5)를 바꾼다. 99 = 모든 렙을 측면으로, 0 = 모든 렙을 정면으로 본다.
- 앱 경로(P): 영상 → RTMPose-m Halpe26(`mhalpe26`, 앱 workout 기본) → 원래 XS(`ios/Runner/NativePose/Models/motionagformer_xs.mlpackage`, 앱 번들과 같은 weight sha1 63cacf1) → 제약 on, lookahead 5 → 3D 판정(앱 기본). 모든 키를 판정한다(`enabledFeedbackKeys = allKeys`). 엄격도 기본 standard.
- 렙 라벨 정의(데이터셋 단위): **정답 세트 = Fit3D(전문 수행자), 오답 세트 = Exercise3D(비전문가 수행)**. 렙마다 따로 라벨을 붙이지 않는다.

## 데이터
- Fit3D train 8명(s03 s04 s05 s07 s08 s09 s10 s11). 앱 운동에 해당하는 동작: squat→squat, pushup·diamond_pushup→pushup, barbell_row·barbell_dead_row→row, 아카이브에 있으면 deadlift→deadlift. 주 표는 squat·pushup·barbell_row, 변형(diamond_pushup, barbell_dead_row, deadlift)은 따로 적는다.
- 카메라 4대 모두(시점 58–74°). 영상은 ffmpeg `fps=30`으로 30 fps로 바꾼다(앱 카메라 속도). 900×900.
- 진실 렙: `rep_ann.json` 경계(렙 k = [b_k, b_{k+1}]).
- GT 3D: `joints3d_25` → H36M17(`scripts/eval_3d_angles.py` FIT3D_TO_H36M) → 카메라 좌표 X_cam = R(X − T)(x 오른쪽, y 아래, z 앞 = XS 출력 규약), 골반 기준. 3D 지표는 비율·각도라 단위와 무관하다. "위"는 앱처럼 카메라 −y다.
- GT 2D: 같은 관절을 카메라(내부 변수, 왜곡 포함)로 투영해 COCO17을 만든다. 눈·귀는 H36M 코(9)와 머리(10) 중점, 코는 9. 카메라에 가까운 쪽 관절 신뢰도 1.0, 먼 쪽 0.9(앱의 가까운 쪽 선택을 흉내). 발가락·뒤꿈치는 없다(Halpe 확장 없음 → squat_heel_rise는 GT 판정 불가).
- 30 fps 프레임 시각 t의 GT는 round(50·t) 프레임.
- Exercise3D: 로컬 `outputs/exercise3d_synced` 13세트 × 3카메라 = 39클립(30 fps). 클라우드·Codex 없음.
- Exercise3D AI 라벨: ai/ex3d-form-labels `docs/results/ex3d_form_labels_strict.csv`(2차 PT 엄격, 550fc9b). 사람 라벨이 아니다.

## 실행
- **P**(앱 경로): Fit3D 영상과 Ex3D 영상. standard는 영상에서, strict·relaxed는 P가 쓴 2D CSV를 `--keypoints-csv`로 다시 넣고 같은 XS로 3D를 올린다.
- **H**(혼합): P의 2D CSV + GT 3D(`--gt3d-dir`). 렙 세기는 2D만 쓰므로 렙 구간이 P와 똑같다 → 같은 렙끼리 짝지어 3D 오차의 영향만 본다.
- **G**(모캡): GT 2D + GT 3D. 렙 구간은 GT 2D로 센다.
- 시점 게이트: 주 결과는 앱 그대로(게이트 on). 보조 결과는 게이트를 끈다(측면 규칙: `--front-view-ratio 99 --side-cutoff 99`, 무릎 모임: `--front-view-ratio 0`). Fit3D 카메라가 모두 대각이라 앱 게이트로는 측면 규칙이 거의 판정되지 않을 수 있기 때문이다.
- 실행 시간이 4시간을 넘을 것 같으면 P는 클립마다 시점 각이 작은 카메라 2대만 쓴다(결과를 보기 전 결정).

## A. 판정 일치(주 지표)
- **A1**: P vs H, 같은 렙. 키마다 두 쪽 모두 판정한(`delivery_assessed_keys_3d`에 있는) 렙만 센다. 보고: 판정 렙 수, 양쪽 발화율, 일치율, Cohen κ(한쪽이 상수면 n/a와 개수), H를 기준으로 한 P의 정밀도·재현율.
- **A2**: P vs G. 진실 렙마다 시간이 가장 많이 겹치는 P 렙과 G 렙(겹침 ≥ 짧은 쪽의 50%)을 고른다. 둘 다 있는 진실 렙만 짝짓는다. 지표는 A1과 같다.
- **렙 세기**: P와 G 각각 클립별 센 렙 vs 진실 렙. 정확 일치 비율, 평균 절대 오차, 진실 렙 중 짝지어진 비율.
- 게이트 on / off 둘 다 보고한다.

## B. 정답 세트 오경보율
- Fit3D 렙당 키별 발화율(P, H, G). standard 주, strict·relaxed도 P로 보고.

## C. 결함 주입 민감도 (규칙 논리 검증, 2D→3D 모델 아님)
- G 경로에서 GT 3D(세계 좌표, z 위)에 결함을 넣고, 넣은 관절로 2D도 다시 투영한다. 클립마다 시점 각이 가장 작은 카메라 1대. standard. 게이트: 측면 규칙은 끄고(측면 강제), 무릎 모임은 정면 강제.
- 포락선 w(t) = sin²(π u), u = 렙 안 위치(0–1). 렙 바닥·당김 정점에서 최대.
- 결함과 크기:
  | 키 | 주입 | 크기 | 대상 렙 |
  |---|---|---|---|
  | squat_knee_valgus | 무릎을 좌우축 방향으로 두 발목 중점 쪽으로 f·w 비율만큼 | f 0.1–0.6 | 모두 |
  | squat_shallow | 렙 시작 자세 쪽으로 d·w 만큼 섞음(진폭 축소) | d 0.1–0.6 | 4번째부터 |
  | squat_hips_first | 올라오는 절반에서 상체(7–16)를 골반 중심 앞으로 θ·sin(π·2(u−0.5)) 회전 | θ 5–30° | 모두 |
  | squat_no_lockout | 위 자세를 바닥 자세 쪽으로 β·(1−w) 섞음 | β 0.1–0.5 | 마지막 2렙 |
  | pushup_hip_sag / hip_pike | 골반·엉덩이(0,1,4) 전부, 척추(7)·무릎(2,5) 절반을 아래/위로 h·w·(어깨–발목 길이) | h 0.02–0.16 | 모두 |
  | pushup_shallow | 진폭 축소(squat_shallow와 같음) | d 0.1–0.6 | 4번째부터 |
  | pushup_no_lockout | squat_no_lockout과 같음 | β 0.1–0.5 | 마지막 2렙 |
  | pushup_head_drop / head_up | 머리(9,10)를 흉곽(8) 중심 좌우축으로 아래/위 θ·w 회전 | θ 10–45° | 모두 |
  | row_torso_swing | 상체(7–16)를 골반 중심 위로 θ·w 회전 | θ 5–50° | 모두 |
  | row_standing_up | 상체를 위로 θ 일정 회전(렙 양끝 5프레임 램프) | θ 5–30° | 4번째부터 |
  | row_short_pull | 팔꿈치·손목(12,13,15,16)을 렙 시작 위치(어깨 기준) 쪽으로 d·w 섞음 | d 0.2–0.8 | 4번째부터 |
  | row_head_up | 머리 위로 θ·w 회전 | θ 10–45° | 모두 |
- 보고: 크기별 검출률(대상 렙 중 키 발화 비율), 같은 렙의 주입 전 발화율, 앱이 잰 지표 변화(3D metrics), 검출률 ≥ 50%가 되는 최소 크기, 주입으로 렙 세기가 바뀐 비율.
- 시험하지 않는 키: 추세 키(squat_lean_drift, squat_depth_fade, pushup_depth_fade), pushup_hand_position, squat_heel_rise(GT 발 없음), row_shrug(앱에서 꺼짐), setup_side_view.

## D. Exercise3D AI 라벨 비교(약한 기준)
- P(standard) 렙이 라벨 `anchor_frame`을 포함하면 그 물리적 렙과 짝짓는다(compare_device.py와 같은 방식).
- 대응표(라벨 항목 → 앱 키): sq2_valgus→squat_knee_valgus, sq2_hips_first→squat_hips_first, sq2_depth→squat_shallow, sq2_lockout→squat_no_lockout, sq2_weight_forward→squat_heel_rise, sq2_torso_lean→squat_lean_drift(약한 대응), pu2_hip_sag→pushup_hip_sag, pu2_hip_pike→pushup_hip_pike, pu2_depth→pushup_shallow, pu2_lockout→pushup_no_lockout, pu2_head_drop→pushup_head_drop, pu2_head_up→pushup_head_up, pu2_hand→pushup_hand_position, row2_torso_hold→row_torso_swing, row2_torso_angle→row_standing_up(약한 대응: 앱은 기준 대비 변화), row2_pull_height→row_short_pull(약한 대응), row2_head→row_head_up, row2_shrug→row_shrug(앱에서 꺼짐 → 판정 없음).
- 앱 규칙이 없는 항목: sq2_butt_wink, sq2_bottom_tempo, pu2_elbow_flare, pu2_scapula, row2_back_round, row2_retraction.
- 보고: 키별로 라벨 tip/error 렙 중 발화 비율(적중률), 라벨 good 렙 중 발화 비율, 판정 렙 수. unsure 제외.

## E. 정답 세트 vs 오답 세트 렙 단위 구분
- 운동 × 엄격도(strict/standard/relaxed)별: 렙 중 경고 ≥ 1개인 비율. Fit3D(정답 세트) = 오경보율, Ex3D(오답 세트) = 검출률.
  - 경고 = 그 모드에서 **전달되는** 키(기본 꺼진 D-M-04 6키·모드 withheld 제외, setup_side_view 제외) 중 발화. 보조로 "판정된 모든 자세 키" 기준도 낸다.
- 키별 발화율(두 세트).
- 두 세트 모두 P 경로, 앱 게이트 그대로.

## 한계(미리 적음)
- Fit3D 카메라는 모두 대각(58–74°)이다. 측면 영상 정확도는 이 평가로 알 수 없다.
- GT 2D의 얼굴·발 점은 합성이다. 3D 판정 경로에서 얼굴 점은 측면 선택에만 쓰인다.
- 결함 주입은 관절 위치를 직접 옮긴 것이라 뼈 길이가 조금 바뀔 수 있다.
