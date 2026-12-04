"""Unit tests for SMPL-X Joint Rotation Kinematics (SO(3) JCS) and SMPL Mesh Surface Geometry."""
import json
import numpy as np
import pytest

import smpl_kinematics as sk
from test_deep_analysis import manifest, skeleton, supported_metrics


def test_rodrigues_and_cardan_xzy_exact_roundtrip():
    # Verify exact ISB Cardan R = Rx(alpha) @ Rz(beta) @ Ry(gamma)
    a, b, g = np.radians(24.0), np.radians(-11.0), np.radians(17.0)
    Rx = sk.rodrigues(np.array([[a, 0.0, 0.0]]))[0]
    Rz = sk.rodrigues(np.array([[0.0, 0.0, b]]))[0]
    Ry = sk.rodrigues(np.array([[0.0, g, 0.0]]))[0]
    R = Rx @ Rz @ Ry
    da, db, dg = sk.decompose_cardan_xzy_deg(R[None])
    assert da[0] == pytest.approx(24.0, abs=1e-4)
    assert db[0] == pytest.approx(-11.0, abs=1e-4)
    assert dg[0] == pytest.approx(17.0, abs=1e-4)


def test_heading_alignment_makes_pelvic_tilt_invariant_to_camera_angle():
    # Standing at 45° oblique yaw around +Y, then pitching pelvis anteriorly by +20°
    n = 60
    yaw = np.radians(45.0)
    Ry = sk.rodrigues(np.array([[0.0, yaw, 0.0]]))[0]
    go_0 = np.zeros((n, 3))
    go_45 = np.zeros((n, 3))
    for i in range(n):
        tilt = np.radians(20.0 * np.sin(np.pi * i / (n - 1)))
        Rx = sk.rodrigues(np.array([[tilt, 0.0, 0.0]]))[0]
        go_0[i] = sk.rotmat_to_rotvec(Rx[None])[0]
        go_45[i] = sk.rotmat_to_rotvec((Ry @ Rx)[None])[0]
    bp = np.zeros((n, 63))
    s0 = sk.compute_smpl_kinematics_series(go_0, bp)
    s45 = sk.compute_smpl_kinematics_series(go_45, bp)
    assert np.allclose(s0["pelvicTiltDeg"], s45["pelvicTiltDeg"], atol=0.5)
    assert s45["pelvicTiltDeg"].max() == pytest.approx(20.0, abs=1.0)


def test_squat_butt_wink_candidate_requires_pelvis_and_spine_coupling():
    n = 120
    m = manifest(count=2)
    for i, r in enumerate(m["reps"]):
        r["startMs"], r["endMs"] = i * 2000, (i + 1) * 2000
    joints = skeleton()
    jc = np.full((n, 17), 0.85)
    tm = np.ones(n, dtype=bool)
    report = supported_metrics(joints, 30, m, confidence=jc.mean(axis=1), joint_confidence=jc, tracked_mask=tm)

    go = np.zeros((n, 3))
    bp = np.zeros((n, 63))
    # Rep 1 bottom: posterior pelvic tilt (-14°) AND lower-spine flexion (+11° across spine1+spine2)
    b = report["reps"][0]["bottomFrame"]
    lo, hi = max(0, b - 6), min(n, b + 7)
    go[lo:hi, 0] = np.radians(-14.0)
    bp[lo:hi, sk.SMPLX_BODY_JOINTS["spine1"] * 3] = np.radians(6.0)
    bp[lo:hi, sk.SMPLX_BODY_JOINTS["spine2"] * 3] = np.radians(5.0)
    # Rep 2 stays clean -> should mark improvedInNextRep = True
    sk.attach_smpl_deep_analysis(
        report, global_orient=go, body_pose=bp, fps=30,
        confidence=jc.mean(axis=1), joint_confidence=jc, tracked_mask=tm,
    )
    findings = report["smplKinematics"]["findings"]
    bw = [f for f in findings if f["faultId"] == "smpl_squat_butt_wink_candidate"]
    assert len(bw) == 1
    assert bw[0]["rep"] == 1
    assert bw[0]["improvedInNextRep"] is True
    assert len(report["smplKinematics"]["chartSeries"]) > 10
    assert len(report["smplKinematics"]["limitations"]) >= 3
    json.dumps(report, allow_nan=False)


def test_pelvic_tilt_alone_does_not_trigger_butt_wink():
    n = 120
    m = manifest(count=2)
    for i, r in enumerate(m["reps"]):
        r["startMs"], r["endMs"] = i * 2000, (i + 1) * 2000
    jc = np.full((n, 17), 0.85)
    tm = np.ones(n, dtype=bool)
    report = supported_metrics(skeleton(), 30, m, confidence=jc.mean(axis=1), joint_confidence=jc, tracked_mask=tm)
    go = np.zeros((n, 3))
    b = report["reps"][0]["bottomFrame"]
    go[max(0, b - 6):min(n, b + 7), 0] = np.radians(-15.0)  # pelvis tilted without spine flexion
    bp = np.zeros((n, 63))
    sk.attach_smpl_deep_analysis(
        report, global_orient=go, body_pose=bp, fps=30,
        confidence=jc.mean(axis=1), joint_confidence=jc, tracked_mask=tm,
    )
    bw = [f for f in report["smplKinematics"]["findings"] if f["faultId"] == "smpl_squat_butt_wink_candidate"]
    assert bw == []


def test_pushup_chest_surface_depth_and_row_spine_flexion_separation():
    n = 120
    jc = np.full((n, 17), 0.85)
    tm = np.ones(n, dtype=bool)
    # Push-up with personalized mesh chest-to-floor distance staying shallow (28cm)
    m_pu = manifest(count=2)
    m_pu["exerciseId"] = "pushup"
    for i, r in enumerate(m_pu["reps"]):
        r["startMs"], r["endMs"] = i * 2000, (i + 1) * 2000
    rep_pu = supported_metrics(skeleton(), 30, m_pu, confidence=jc.mean(axis=1), joint_confidence=jc, tracked_mask=tm)
    mesh_surf = {"chest_floor_m": np.full(n, 0.28, dtype=np.float32)}
    sk.attach_smpl_deep_analysis(
        rep_pu, global_orient=np.zeros((n, 3)), body_pose=np.zeros((n, 63)), fps=30,
        confidence=jc.mean(axis=1), joint_confidence=jc, tracked_mask=tm, mesh_surface=mesh_surf,
    )
    assert rep_pu["smplKinematics"]["usesMeshSurface"] is True
    assert any(f["faultId"] == "smpl_pushup_chest_surface_depth" for f in rep_pu["smplKinematics"]["findings"])

    # Barbell row: spine flexes 18° mid-rep -> flagged independently of hip hinge
    m_row = manifest(count=2)
    m_row["exerciseId"] = "barbell-row"
    for i, r in enumerate(m_row["reps"]):
        r["startMs"], r["endMs"] = i * 2000, (i + 1) * 2000
    rep_row = supported_metrics(skeleton(), 30, m_row, confidence=jc.mean(axis=1), joint_confidence=jc, tracked_mask=tm)
    bp_row = np.zeros((n, 63))
    bp_row[20:40, sk.SMPLX_BODY_JOINTS["spine1"] * 3] = np.radians(10.0)
    bp_row[20:40, sk.SMPLX_BODY_JOINTS["spine2"] * 3] = np.radians(9.0)
    sk.attach_smpl_deep_analysis(
        rep_row, global_orient=np.zeros((n, 3)), body_pose=bp_row, fps=30,
        confidence=jc.mean(axis=1), joint_confidence=jc, tracked_mask=tm,
    )
    assert any(f["faultId"] == "smpl_row_spine_flexion_vs_hinge" for f in rep_row["smplKinematics"]["findings"])
