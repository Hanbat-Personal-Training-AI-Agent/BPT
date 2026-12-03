"""Unit tests for full-video 3D squat biomechanics in deep_metrics.attach_exercise_biomechanics."""
import json
import numpy as np

import deep_metrics
from test_deep_analysis import manifest, skeleton, supported_metrics


def _make_squat_joints(n_reps=2, fps=30, rep_frames=60):
    n = n_reps * rep_frames
    half = rep_frames // 2
    joints = np.zeros((n, 17, 3), dtype=float)
    for rep in range(n_reps):
        s, e = rep * rep_frames, (rep + 1) * rep_frames
        flex = np.radians(np.r_[np.linspace(5, 110, half + 1), np.linspace(110, 5, rep_frames - half)[1:]])
        # Pelvis descends smoothly from 1.0m to 0.55m
        pelvis_y = 1.0 - 0.45 * np.sin(flex * 0.8)
        joints[s:e, 0] = np.column_stack((np.zeros(rep_frames), pelvis_y, np.zeros(rep_frames)))
        joints[s:e, 1] = np.column_stack((np.full(rep_frames, -0.15), pelvis_y, np.zeros(rep_frames)))
        joints[s:e, 4] = np.column_stack((np.full(rep_frames, 0.15), pelvis_y, np.zeros(rep_frames)))
        # Knees slightly wider than ankles (healthy tracking)
        knee_y = 0.52 - 0.04 * np.sin(flex * 0.8)
        knee_z = 0.20 * np.sin(flex * 0.8)
        joints[s:e, 2] = np.column_stack((np.full(rep_frames, -0.22), knee_y, knee_z))
        joints[s:e, 5] = np.column_stack((np.full(rep_frames, 0.22), knee_y, knee_z))
        # Ankles planted at y=0.08m, width 0.36m (±0.18m)
        joints[s:e, 3] = np.column_stack((np.full(rep_frames, -0.18), np.full(rep_frames, 0.08), np.zeros(rep_frames)))
        joints[s:e, 6] = np.column_stack((np.full(rep_frames, 0.18), np.full(rep_frames, 0.08), np.zeros(rep_frames)))
        # Thorax ~25 deg forward lean at bottom
        torso_z = 0.22 * np.sin(flex * 0.8)
        joints[s:e, 7] = np.column_stack((np.zeros(rep_frames), pelvis_y + 0.25, torso_z * 0.5))
        joints[s:e, 8] = np.column_stack((np.zeros(rep_frames), pelvis_y + 0.50, torso_z))
        joints[s:e, 11] = np.column_stack((np.full(rep_frames, 0.18), pelvis_y + 0.50, torso_z))
        joints[s:e, 14] = np.column_stack((np.full(rep_frames, -0.18), pelvis_y + 0.50, torso_z))
        joints[s:e, 12] = joints[s:e, 11] + [0, -0.25, 0.05]
        joints[s:e, 15] = joints[s:e, 14] + [0, -0.25, 0.05]
        joints[s:e, 13] = joints[s:e, 12] + [0, -0.25, 0.05]
        joints[s:e, 16] = joints[s:e, 15] + [0, -0.25, 0.05]
    return joints


def _run(joints, count=2, rep_ms=2000, joint_conf=None, tracked=None, contact_prob=None):
    m = manifest(count=count)
    for i, r in enumerate(m["reps"]):
        r["startMs"] = i * rep_ms
        r["endMs"] = (i + 1) * rep_ms
    n = len(joints)
    jc = np.full((n, 17), 0.85) if joint_conf is None else joint_conf
    tm = np.ones(n, dtype=bool) if tracked is None else tracked
    report = supported_metrics(joints, 30, m, confidence=jc.mean(axis=1), joint_confidence=jc, tracked_mask=tm)
    return deep_metrics.attach_exercise_biomechanics(
        report, joints, 30, confidence=jc.mean(axis=1), joint_confidence=jc, tracked_mask=tm, contact_prob=contact_prob
    )


def test_clean_squat_produces_zero_exercise_findings():
    joints = _make_squat_joints(2)
    report = _run(joints, count=2)
    assert report["analysisEngine"]["version"] == "deep-squat-v2"
    assert report["exerciseFindings"] == []
    assert len(report["squatRepMetrics"]) == 2
    json.dumps(report, allow_nan=False)


def test_detects_fast_descent():
    joints = _make_squat_joints(2, rep_frames=24)  # 0.8s rep -> ~0.37s descent
    report = _run(joints, count=2, rep_ms=800)
    fast = [f for f in report["exerciseFindings"] if f["faultId"] == "squat_fast_descent"]
    assert len(fast) == 2


def test_detects_valgus_and_next_rep_improvement():
    joints = _make_squat_joints(2)
    # Rep 1 bottom frames (22..38): collapse left knee inward by 10cm inside ankle
    joints[22:38, 5, 0] = 0.05
    report = _run(joints, count=2)
    valgus = [f for f in report["exerciseFindings"] if f["faultId"] == "squat_knee_valgus"]
    assert len(valgus) == 1
    assert valgus[0]["rep"] == 1
    assert valgus[0]["side"] == "left"
    assert valgus[0]["bodyPart"] == "knee"
    assert valgus[0]["improvedInNextRep"] is True


def test_detects_heel_lift_corroborated_by_contact_prob():
    joints = _make_squat_joints(2)
    contact = np.full((len(joints), 6), 0.9)
    # Rep 1: raise right ankle 4.5cm + drop right foot contact probability
    joints[22:38, 3, 1] += 0.045
    contact[22:38, 3] = 0.20
    report = _run(joints, count=2, contact_prob=contact)
    heels = [f for f in report["exerciseFindings"] if f["faultId"] == "squat_heel_rise"]
    assert len(heels) == 1
    assert heels[0]["side"] == "right"
    assert heels[0]["improvedInNextRep"] is True


def test_detects_hip_shift_and_excessive_lean():
    joints = _make_squat_joints(2)
    # Rep 1: shift pelvis +12cm to left (+x) and pitch thorax sharply forward (>65 deg)
    joints[22:38, 0, 0] += 0.12
    joints[22:38, 1, 0] += 0.12
    joints[22:38, 4, 0] += 0.12
    joints[22:38, 11, 2] += 0.95
    joints[22:38, 14, 2] += 0.95
    joints[22:38, 11, 1] -= 0.20
    joints[22:38, 14, 1] -= 0.20
    report = _run(joints, count=2)
    ids = {f["faultId"] for f in report["exerciseFindings"]}
    assert "squat_hip_shift" in ids
    assert "squat_excessive_lean" in ids


def test_withholds_findings_when_joint_support_is_low():
    joints = _make_squat_joints(2)
    joints[22:38, 5, 0] = 0.05  # severe valgus, but knee confidence is occluded
    jc = np.full((len(joints), 17), 0.85)
    jc[22:38, 13] = 0.10
    report = _run(joints, count=2, joint_conf=jc)
    assert [f for f in report["exerciseFindings"] if f["faultId"] == "squat_knee_valgus"] == []


def test_translation_invariance_holds():
    joints = _make_squat_joints(2)
    joints[22:38, 5, 0] = 0.05
    r1 = _run(joints, count=2)
    r2 = _run(joints + np.array([3.5, -1.2, 4.7]), count=2)
    assert r1["exerciseFindings"] == r2["exerciseFindings"]
    assert r1["squatRepMetrics"] == r2["squatRepMetrics"]
