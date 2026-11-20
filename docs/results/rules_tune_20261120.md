# 자세 규칙 기준값 조정 — 시험 세트 결과 (2026-11-20)

- 사전 등록: [rules_tune_20261120_prereg.md](rules_tune_20261120_prereg.md) (수정 1–3 포함, 시험 세트 실행 전에 고정). 조정 결과: [rules_tune_20261120_tuning.json](rules_tune_20261120_tuning.json). 이 문서의 숫자: [rules_tune_20261120.json](rules_tune_20261120.json).
- 코드: 4a4bdd6 `FormStrictness.tuned`(기본 꺼짐, pose-replay `--strictness tuned` 전용). **앱 기본값은 바꾸지 않았다.**
- 실행: `scripts/rules_tune/run.py ~/bpt-runs/rules-tune-20261120 T --strictness tuned`(앱 경로), `... HT --strictness tuned`(같은 2D + Fit3D 모캡 3D), 그다음 `evaluate.py`. 중단됐던 첫 T 실행(Ex3D squat_0001 cam3, squat_0003 없음)은 `T.interrupted`로 옮겨 두고 처음부터 다시 돌렸다.

## 방법 (요약)
- **라벨(데이터셋 단위)**: 정답 세트 = Fit3D(전문 수행자), 오답 세트 = Exercise3D(비전문가 수행). 렙마다 라벨을 붙이지 않았다. 정답 세트에서 울리면 오경보, 오답 세트에서 울리면 검출로 센다.
- 시험 세트: Fit3D s04 s07 s09 s11(주 동작 80클립 + 변형), Exercise3D squat_0001 0003, pushup_0001 0003 0004, barbellrow_0001 0003(21클립 = 7세트 × 카메라 3대).
- 분모 = 앱이 센 모든 렙. "발화" = 렙 `warnings`에 키가 있음. standard·strict는 앞 평가 실행(P_standard, P_strict)에서 시험 세트만 다시 셌다.
- tuned의 내용(조정 세트로 정함): 기준값 17개를 다시 정했다. 11개 키는 전달하지 않는다(판정·기록은 함): squat_hips_first, knee_valgus, shallow, no_lockout, pushup_hip_pike, no_lockout, head_drop, head_up, row_torso_swing, standing_up, head_up. 전달하는 키는 squat_lean_drift·depth_fade, pushup_depth_fade(셋 다 판정 렙 < 20이라 standard 값 유지), 그리고 기준값을 바꾼 **pushup_hip_sag(0.14 → 0.0)**, **pushup_shallow(15° → 5°, 조용한 키에서 전달로)**, **row_short_pull(0.10 → 0.045)**. 시점 게이트 완화 조건을 넘은 키는 없다(`viewFreeKeys` 빈 값). no_lockout 락아웃 구간(30프레임)은 켜져 있다.

## 시험 세트 결과 (앱 경로)
칸 = 오답 세트 검출 / 정답 세트 오경보(괄호는 오경보 95% Wilson 상한). `*` = 그 모드에서 전달하지 않는 키(판정만 함).

### 스쿼트 (Ex3D 60렙, Fit3D 92렙)
| 키 | standard | strict | tuned |
|---|---|---|---|
| squat_hips_first | 5.0% / 0.0% (4.0) | 8.3% / 0.0% | 6.7% / 0.0% * |
| squat_knee_valgus | 25.0% / 56.5% (66.2) * | 6.7% / 0.0% * | 20.0% / 6.5% (13.5) * |
| squat_shallow | 0% / 0% | 0% / 0% | 0% / 0% * |
| squat_no_lockout | 15.0% / 0.0% * | 15.0% / 0.0% * | 0% / 0% * |
| squat_lean_drift | 0% / 0% | 0% / 0% | 0% / 0% |
| squat_depth_fade | 0% / 0% | 0% / 0% | 0% / 0% |
| **경고 ≥ 1 (렙)** | 5.0% / 0.0% | 8.3% / 0.0% | **0.0% / 0.0%** |
| 경고 ≥ 1 (클립) | 1/6 / 0/16 | 1/6 / 0/16 | 0/6 / 0/16 |

### 푸시업 (Ex3D 89렙, Fit3D 83렙)
| 키 | standard | strict | tuned |
|---|---|---|---|
| pushup_hip_sag | 0% / 0% (4.4) | 22.5% / 0.0% | **67.4% / 0.0%** (4.4) |
| pushup_hip_pike | 0% / 0% * | 19.1% / 0.0% * | 0% / 0% * |
| pushup_shallow | 0% / 0% * | 0% / 0% * | 1.1% / 0.0% |
| pushup_no_lockout | 10.1% / 0.0% * | 10.1% / 0.0% * | 5.6% / 0.0% * |
| pushup_head_drop | 0% / 0% | 0% / 0% | 0% / 0% * |
| pushup_head_up | 0% / 0% * | 5.6% / 0.0% * | 0% / 0% * |
| pushup_depth_fade | 0% / 0% | 0% / 0% | 0% / 0% |
| pushup_hand_position | 0% / 0% | 0% / 0% | 0% / 0% |
| **경고 ≥ 1 (렙)** | 0.0% / 0.0% | 22.5% / 0.0% | **67.4% / 0.0%** |
| 경고 ≥ 1 (클립) | 0/9 / 0/16 | 3/9 / 0/16 | 6/9 / 0/16 |

### 바벨 로우 (Ex3D 49렙, Fit3D 72렙)
| 키 | standard | strict | tuned |
|---|---|---|---|
| row_torso_swing | 0% / 4.2% (11.5) | 46.9% / 12.5% (22.1) | 38.8% / 8.3% * |
| row_standing_up | 0% / 0% | 0% / 0% | 2.0% / 0.0% * |
| row_short_pull | 0% / 0% (5.1) | 0% / 0% | 2.0% / **6.9%** (15.2) |
| row_head_up | 0% / 0% | 0% / 0% | 32.7% / 5.6% * |
| **경고 ≥ 1 (렙)** | 0.0% / 4.2% | 46.9% / 12.5% | **2.0% / 6.9%** |
| 경고 ≥ 1 (클립) | 0/5 / 3/15 | 4/5 / 6/15 | 1/5 / 4/15 |

변형 동작(diamond_pushup, barbell_dead_row) 오경보: tuned에서 전달 키 모두 0%.

### 카메라별 Ex3D 검출 (tuned)
- pushup_hip_sag: cam1 0/29, cam2 30/30, cam3 30/30. 측면 카메라에서는 **모든 렙**이 울리고, 정면 cam1은 게이트에 막힌다.
- squat_knee_valgus(전달 안 함): cam2만 12/20. row_head_up(전달 안 함): cam1 9/20, cam2 7/19, cam3 0/10.

## 중요: 시험 세트 Fit3D 스쿼트·푸시업은 앱 경로에서 측면 규칙이 한 번도 판정되지 않았다
Fit3D 카메라가 대각(54–78°)뿐이라 앱 시점 게이트가 측면 규칙 판정을 막는다. 시험 세트 Fit3D 스쿼트·푸시업에서 측면 규칙을 판정한 렙은 **0개**다(knee_valgus만 92/92 판정). 그래서 위 표의 스쿼트·푸시업 "정답 세트 오경보 0%"는 측정한 값이 아니라 판정 0건이다. 로우는 판정 렙이 11–23개다. 사전 등록대로 조정 세트 오경보는 게이트를 끈 M 실행으로 쟀다. 같은 방식으로 시험 세트도 확인했다(아래).

### 사후 확인: 게이트를 끈 M/HM 실행, 시험 세트 (사전 등록의 성공 기준이 아님)
시험 실행 뒤에 추가한 분석이다. 기준값·전달 키는 바꾸지 않았다. 같은 렙 q에 standard 기준값과 tuned 기준값을 적용했다. 칸 = 검출 / 오경보 / 모캡 κ(HM 대비, 같은 렙).

| 키 (tuned에서 전달) | standard t | tuned t | standard | tuned |
|---|---|---|---|---|
| pushup_hip_sag | 0.14 | 0.0 | 0% / 0% / – | 77.5% / **18.1%** / 0.40 |
| pushup_shallow | 15° | 5° | 0% / 0% / – | 1.1% / **9.6%** / 1.00 (n=35) |
| row_short_pull | 0.10 | 0.045 | 0% / 2.8% / 0.65 | 2.0% / **9.7%** / 0.13 (n=30) |

기준값을 바꾼 세 키 모두 게이트 없이 재면 **시험 세트 오경보가 5%를 넘는다**(조정 세트에서는 4.7%, 1.2%, 1.2%). 조정 세트(4명)에 맞춘 기준값이 다른 4명으로 일반화되지 않았다.

전달하지 않는 키 중 참고할 만한 것(같은 사후 분석): squat_knee_valgus 오경보 56.5% → 6.5%(검출 66.7% → 43.3%, κ 0.26 → 0.00), pushup_hip_pike 75.9% → 8.4%(검출 21.3% → 0%), row_torso_swing 검출 0% → 42.9%이지만 오경보 5.6% → 25.0%, row_head_up 검출 32.7% / 오경보 11.1%.

## 키별 성공 기준 판정 (사전 등록: 시험 세트 오경보 ≤ 5%, 검출 > standard)
| 키 | 변경 | 앱 경로 판정 | 비고 |
|---|---|---|---|
| pushup_hip_sag | 0.14 → 0.0 | 통과(67.4% > 0%, 오경보 0%) | 오경보 0%는 판정 0건. 게이트 없이 18.1%. Ex3D 측면 카메라 렙 100% 발화 → 결함 검출이 아니라 3D 편향으로 보인다 |
| pushup_shallow | 15° → 5°, 전달 | 통과(1.1% > 0%) | 검출 1렙. 게이트 없이 오경보 9.6% |
| row_short_pull | 0.10 → 0.045 | **실패**(오경보 6.9%) | |
| squat_lean_drift / depth_fade, pushup_depth_fade | 그대로 | 실패(검출 0%) | 판정 렙이 적어 조정 근거 없음(수정 2) |
| 전달 안 함 11개 | 기준값만 바꿈 | 해당 없음 | squat_hips_first를 빼서 스쿼트 전달 경고가 5.0% → 0%로 줄었다 |

## 바꾼 키의 모캡 일치 (사전 등록: 시험 세트 Fit3D, tuned P vs tuned H, 같은 렙)
- 스쿼트·푸시업: 판정 렙 0개라 계산할 수 없다(knee_valgus만 n=92, κ 0.00 — 앱 6렙, 모캡 0렙 발화).
- 로우: torso_swing κ 1.00(n=23), head_up 0.43(n=16), standing_up 0.00(n=11, 모캡 1렙만), short_pull 0.00(n=11, 앱 5렙, 모캡 0렙).
- 참고로 앞 평가의 게이트 강제 standard κ: squat_no_lockout 0.46, pushup_no_lockout 0.80, pushup_hip_pike 0.19, pushup_head_up 0.08, squat_knee_valgus 0.26.

## 렙 세기
tuned 실행의 클립별 렙 끝 프레임이 P_standard와 시험 세트 **101/101**, 전체 **199/199** 클립에서 같다. 렙 세기는 바뀌지 않았다.

## 그 밖의 확인
- pushup_head_drop: 결함 주입(C, 모캡 G 경로)에서 새 기준값 0.15를 넘은 비율은 고개 숙임 30°에서 35%, 45°에서 47.5%(standard 0.376에서는 45°에 2%). 조정 세트 조건(검출 − 오경보 ≥ 5%p)을 못 넘어 tuned에서 뺐다.
- no_lockout 락아웃 구간: 시험 세트 게이트 없는 오경보가 squat 18.5% → 10.9%, pushup 33.7% → 20.5%로 줄었다. 검출은 squat 0%(변화 없음), pushup 12.4% → 5.6%로 줄었다. 아직 쓸 수 없다.
- Swift `swift test`(ios/CalibrationEngineKit): 367개, 실패 0(4개 건너뜀). 이 브랜치는 Dart를 건드리지 않았다.

## 결론
- **tuned를 기본값으로 쓰지 않는 것을 권한다.** 푸시업 검출이 0% → 67.4%로 오른 것은 거의 전부 pushup_hip_sag 기준값 0 때문이다. 이 값에서는 Ex3D 측면 카메라 렙이 모두 울리고, 게이트 없이 잰 시험 세트 정답 세트 오경보가 18.1%다. 스쿼트는 전달 경고가 5.0% → 0%로 줄었다. 로우는 오경보가 4.2% → 6.9%로 늘었고 검출은 2.0%에 그친다.
- 아직 약한 규칙: pushup_hip_sag·hip_pike(골반 높이 3D 편향, 시점 의존), squat_knee_valgus(모캡 κ 0), squat/pushup_no_lockout, pushup_head_drop·head_up, squat_hips_first(모캡 κ 0), row_short_pull·standing_up, 추세·기준 렙 규칙(Fit3D 세트가 5–6렙이라 판정되지 않음). row_torso_swing은 모캡 κ 1.0이지만 13.5°에서는 오경보가 25%다.
- 다음 단계로 쓸 수 있는 것: Fit3D 측면에 가까운 시점이나 더 많은 수행자가 있어야 측면 규칙 오경보를 앱 경로로 잴 수 있다. 기준값은 렙 수가 더 많은 데이터에서 다시 정해야 한다.

## 한계
- 렙 라벨이 데이터셋 단위라 오답 세트 검출에는 실제로는 바른 렙도 섞여 있다. 정답 세트는 대각 카메라, 오답 세트는 측면·후면 카메라라 시점 차이가 두 세트 차이에 섞인다.
- Ex3D는 사람 대응표가 없어 세션 단위로 나눴다. 같은 사람이 조정·시험 양쪽에 있을 수 있다.
- 시험 세트가 Fit3D 4명, Ex3D 7세트로 작다(오경보 0/83의 95% 상한 4.4%).
