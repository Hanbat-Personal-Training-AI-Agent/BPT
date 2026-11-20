# 결함 카탈로그 측정 가능성 지도 (2026-11-20, 평가 전에 고정)

- 대상: [docs/coaching/fault_catalog.csv](../coaching/fault_catalog.csv) 54개 결함(6개 운동).
- 브랜치 `ai/fault-expansion-20261120` (기준 `ai/rules-tune-20261120` 4f557c8). 이 문서는 평가를 돌리기 전에 커밋한다.
- 분류
  - **(a) 앱 실시간 측정 가능**: 앱 파이프라인 출력만으로 잰다. 3D = XS(MotionAGFormer) H36M17(0 골반, 1/4 오른/왼 고관절, 2/5 무릎, 3/6 발목, 7 척추, 8 흉곽, 9 목, 10 머리, 11/14 왼/오른 어깨, 12/15 팔꿈치, 13/16 손목), 위쪽 = 카메라 −y(`FormGeometry.up3D`, 중력 보정은 기기에서만). 2D = RTMPose Halpe26(COCO17 + 17 머리끝, 18 목, 19 골반 중앙, 20/21 왼/오른 엄지발가락, 22/23 새끼발가락, 24/25 왼/오른 뒤꿈치).
  - **(b) 심층 분석에서만**: SMPL 메시/GVHMR(척추 3분절·쇄골 관절 회전, 표면)이 있어야 근사할 수 있다. 실시간 앱에서는 판정하지 않는다.
  - **(c) 측정 불가**: 바·고정점·좌석 같은 물체, 손가락·손바닥, 접촉·통증·하중이 필요하다. 지금 어느 경로에도 그 관측이 없다.
- 기호: θ = 3D 몸통각(골반→흉곽 대 수직, 앞으로 숙이면 +, `signedTorsoAngle3D`), L = 3D 몸통 길이 |흉곽−골반|, "측면 키" = 앱 측면 시점 게이트를 거치는 키. 렙 구간 = 앱이 연 렙(내려가기 시작~렙 셈).
- "상태" 열: 기존 = 이미 판정하는 키, **신규** = 이번에 지표·키를 추가하고 평가하는 것, 미구현 = (a)이지만 이번 평가 자료(Fit3D·Exercise3D)에 해당 운동의 오답 세트가 없거나 평가기가 없어 만들지 않는 것.

## 요약
| | (a) 앱 | 이번 신규 | (b) 심층 전용 | (c) 불가 |
|---|---|---|---|---|
| 바벨 로우 (12) | 7 | 3 | 1 | 4 |
| 스쿼트 (9) | 7 | 1 | 1 | 1 |
| 푸시업 (10) | 9 | 1 | 0 | 1 |
| 데드리프트 (7) | 5 | 0 | 1 | 1 |
| 벤치프레스 (8) | 4 | 0 | 1 | 3 |
| 랫풀다운 (8) | 6 | 0 | 0 | 2 |
| 합계 (54) | 38 | 5 | 4 | 12 |

이번에 새로 평가하는 키 5개: `squat_heel_rise`(지표는 있었고 판정이 꺼져 있었음), `pushup_elbow_flare`, `row_setup_upright`, `row_leg_drive`, `row_shrug`(3D 지표 신규). 같은 방법으로 엄격 모드 기준값을 다시 정하는 기존 키 3개: `row_torso_swing`, `row_standing_up`, `row_short_pull`.

## 바벨 로우
| 결함 | 분류 | 지표(정확한 정의) | 상태 |
|---|---|---|---|
| row_anchor_facing | (c) | 랜드마인 고정점 위치가 필요하다. 사람 관절만으로는 방향을 알 수 없다 | — |
| row_anchor_unstable | (c) | 고정점·손잡이 물체 추적이 필요하다 | — |
| row_torso_swing | (a) | `torso_max − torso_min`(렙 안 θ, unwrap) | 기존, 엄격값 재조정 |
| row_standing_up | (a) | 첫 3렙 `torso_mean` 중앙값 − 이번 렙 `torso_mean`(wrap) | 기존, 엄격값 재조정 |
| row_setup_upright | (a) | α = 90° − `torso_mean`(지면 대비 몸통각, 이번 렙). 변형(Pendlay·Yates) 선택 입력이 없어 일반 벤트오버 기준 하나로 잰다. 중력 대신 카메라 −y를 위로 쓴다 | **신규** |
| row_short_pull | (a) | 첫 3렙 `elbow_behind_max` 중앙값 − 이번 렙 값; elbow_behind = 팔꿈치의 몸통 시상면 뒤쪽 거리/L(3D) | 기존, 엄격값 재조정 |
| row_shrug | (a) | 3D: e(t) = (어깨 중점(11,14) − 척추(7))·û / L, û = 골반→흉곽 단위벡터. `shoulder_elev_rise` = max e − 렙 첫 프레임 e. H36M17에 귀가 없어 카탈로그의 귀−어깨 거리 대신 몸통축 방향 어깨 상승을 쓴다(2D 귀 지표 `ear_shoulder_drop`은 그대로 꺼 둠) | **신규**(3D 지표) |
| row_head_up | (a) | −`head_dev_change_min`(머리(10)의 골반−흉곽 선 대비 거리 변화/L) | 기존 |
| row_leg_drive | (a) | `knee_ext_pull` = max(무릎각, 렙 시작~팔꿈치 최대 후방 프레임) − 렙 첫 프레임 무릎각(근측 3D 무릎 내각). 정적 굴곡은 차이에서 빠진다. 실제 힘 기여는 재지 않는다 | **신규** |
| row_pendlay_no_reset | (c) | 바−바닥 접촉·정지가 필요하다. 손목 최저점만으로는 바닥 도달을 확정할 수 없다 | — |
| row_grip_mismatch | (c) | 손바닥 방향이 필요하다. Halpe26에 손가락이 없고 선택 그립 입력도 없다 | — |
| row_spinal_control | (b) | SMPL 척추 3분절(spine1–3) 상대 굴곡과 골반 회전. H36M17의 척추점 하나로는 분절 곡률을 알 수 없다 | 심층 전용 |

## 스쿼트
| 결함 | 분류 | 지표 | 상태 |
|---|---|---|---|
| squat_hips_first | (a) | 하단(무릎 최소) 후 8프레임 θ 상승 > t 그리고 골반 상승 속도 > 어깨 상승 속도(2D 이미지 y, /몸통 길이) | 기존 |
| squat_knee_valgus | (a) | `knee_ankle_gap_ratio_min`: 하단 이후 (무릎 간격/발목 간격), 좌우축 투영(2D 정면 또는 3D) | 기존 |
| squat_heel_rise | (a) | 2D Halpe26: h(t) = (뒤꿈치 y − 엄지발가락 y)/정강이 길이(근측, 영상 y 아래 +, 신뢰도 ≥ 0.30). `heel_rise_max` = 렙 첫 값 − 렙 최소값. 3D 판정은 같은 프레임 2D 값을 빌려 쓴다(3D에 발 관절 없음) | **신규**(판정 켬) |
| squat_shallow | (a) | `knee_min` − 첫 3렙 중앙값 | 기존 |
| squat_no_lockout | (a) | 세트 최대 − 렙 최대(무릎·고관절 내각) | 기존 |
| squat_lean_drift | (a) | 마지막 3렙 − 첫 3렙 평균 `torso_at_bottom` | 기존 |
| squat_depth_fade | (a) | 마지막 3렙 − 첫 3렙 평균 `knee_min` | 기존 |
| squat_spinal_control | (b) | SMPL 척추 분절 굴곡·골반 후방 경사(butt wink) | 심층 전용 |
| squat_bar_balance | (c) | 바 위치·발 지지면이 필요하다(로우바에서는 손목이 바 위치를 대신하지 못함) | — |

## 푸시업
| 결함 | 분류 | 지표 | 상태 |
|---|---|---|---|
| pushup_hip_sag | (a) | `hip_dev_max`: 골반의 흉곽−발목 중점 선 대비 바닥쪽 거리/선 길이(3D) | 기존 |
| pushup_hip_pike | (a) | −`hip_dev_min` | 기존 |
| pushup_shallow | (a) | `elbow_min` − 첫 3렙 중앙값 | 기존 |
| pushup_no_lockout | (a) | 세트 최대 − 렙 `elbow_max` | 기존 |
| pushup_head_drop | (a) | `head_dev_change_max` | 기존 |
| pushup_head_up | (a) | −`head_dev_change_min` | 기존 |
| pushup_hand_position | (a) | 첫 렙 상단 손목의 어깨 대비 머리쪽 수평 거리/팔 길이 | 기존 |
| pushup_depth_fade | (a) | 마지막 3렙 − 첫 3렙 평균 `elbow_min` | 기존 |
| pushup_elbow_flare | (a) | 3D 몸통 좌표계: â = 골반→흉곽 단위, l̂ = 왼 고관절−오른 고관절을 â에 수직으로 만든 단위(왼팔은 +l̂, 오른팔은 −l̂가 바깥). 상완 u = 팔꿈치 − 어깨. 벌림각 φ = atan2(u·l̂_바깥, −u·â)(머리 위에서 본 상완−몸통 각, 붙이면 작고 벌리면 90°쪽). `elbow_flare_bottom` = 팔꿈치 최소 프레임에서 양팔 φ 평균. 카탈로그 주의대로 보편 컷오프가 아니라 정답 세트 분포로 기준값을 정한다 | **신규** |
| pushup_hand_rotation | (c) | 손가락·손바닥 방향이 필요하다 | — |

## 데드리프트 (평가 자료에 오답 세트 없음: Exercise3D에 데드리프트 영상 없음)
| 결함 | 분류 | 지표 | 상태 |
|---|---|---|---|
| deadlift_hips_first | (a) | 최저 골반 후 10프레임 θ 상승 > t 그리고 골반 속도 > 어깨 속도 | 기존(전달 꺼짐) |
| deadlift_no_lockout | (a) | 세트 최대 − 렙 최대(고관절·무릎) | 기존(전달 꺼짐) |
| deadlift_lean_back | (a) | θ_min < −t | 기존(전달 꺼짐) |
| deadlift_bar_drift | (a, 대리량) | 손목 중점의 발목 중점 대비 전방 수평 거리/다리 길이(바 = 손목 대리) | 미구현 |
| deadlift_spinal_control | (b) | SMPL 척추 분절 굴곡 | 심층 전용 |
| deadlift_arm_pull | (a) | 렙 첫 팔꿈치각 − 이륙 구간 최소 팔꿈치각(3D) | 미구현 |
| deadlift_knee_bar_collision | (c) | 바·무릎 접촉이 필요하다 | — |

## 벤치프레스 (평가 자료 없음)
| 결함 | 분류 | 지표 | 상태 |
|---|---|---|---|
| bench_hips_up | (a) | 렙 시작 대비 골반 상승/몸통 길이(2D) | 기존(전달 꺼짐) |
| bench_shallow | (a) | `elbow_min` − 첫 3렙 중앙값 | 기존(전달 꺼짐) |
| bench_no_lockout | (a) | 세트 최대 − 렙 `elbow_max` | 기존(전달 꺼짐) |
| bench_bounce | (c) | 바−흉부 접촉·압박이 필요하다 | — |
| bench_grip_width | (a, 대리량) | 3D 손목 간격/어깨 간격(견봉 대신 어깨 관절) | 미구현 |
| bench_wrist_stack | (c) | 손 장축(손가락)이 필요하다 | — |
| bench_bar_path | (c) | 바 중심·목/흉부 상대 위치가 필요하다 | — |
| bench_scapular_support | (b) | SMPL 쇄골(collar) 관절 회전으로 견갑 후인·하강 근사 | 심층 전용 |

## 랫풀다운 (앱에 평가기 없음, 평가 자료 없음)
| 결함 | 분류 | 지표 | 상태 |
|---|---|---|---|
| lat_behind_neck | (a, 대리량) | 3D 손목 중점의 머리(10) 대비 전후 위치(몸통 전방축 투영) | 미구현 |
| lat_torso_swing | (a) | 렙 안 θ 범위 | 미구현 |
| lat_excessive_lean | (a) | β = −θ_max(뒤 기울임) | 미구현 |
| lat_short_pull | (a) | `elbow_min` − 기준 | 미구현 |
| lat_no_return | (a) | 세트 최대 − 렙 `elbow_max` | 미구현 |
| lat_overpull | (a) | 팔꿈치 수직 하강 종료 후 elbow_behind 증가 | 미구현 |
| lat_seat_lift | (c) | 좌석·패드 접촉이 필요하다 | — |
| lat_grip_mismatch | (c) | 손바닥·손잡이 방향이 필요하다 | — |

## 심층 분석 전용 (b) 4개
row_spinal_control, squat_spinal_control, deadlift_spinal_control, bench_scapular_support.

## 측정 불가 (c) 12개
row_anchor_facing, row_anchor_unstable, row_pendlay_no_reset, row_grip_mismatch, squat_bar_balance, pushup_hand_rotation, deadlift_knee_bar_collision, bench_bounce, bench_wrist_stack, bench_bar_path, lat_seat_lift, lat_grip_mismatch.

## 한계
- (a)는 "앱 출력으로 값을 정의할 수 있다"는 뜻이지 정확하다는 뜻이 아니다. 정확도는 [사전 등록](fault_expansion_20261120_prereg.md)의 절차로 키별로 확인한다.
- (a, 대리량)은 물체 대신 손목을 쓴다. 카탈로그가 요구하는 바 관측과 같지 않다.
- 데드리프트·벤치프레스·랫풀다운은 오답 세트가 없어 이번 평가에서 기준값을 정할 수 없다.
