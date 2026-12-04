"""SMPL-X Joint Rotation Kinematics & Mesh Surface Geometry Analyzer for BPT Deep Analysis.

Uses GVHMR's full-video gravity-aligned SMPL-X parameters (global_orient, body_pose) and
personalized fixed-β SMPL mesh surface geometry summaries to compute biomechanical metrics
that cannot be obtained from 3D joint positions / interior angles alone:

  - Pelvis 3-DOF orientation (tilt, obliquity, axial rotation) in a heading-aligned gravity frame
  - Spine segment rotations (spine1/2/3) & Thorax–Pelvis relative rotation (separating Hip Hinge
    from Spine Flexion, and identifying Squat Butt Wink candidates via pelvis+spine coupling)
  - Hip 3-DOF ISB JCS decomposition (flexion/extension, abduction/adduction, internal/external rot)
  - Shoulder / Upper-arm elevation, horizontal flexion, and swing-twist axial rotation
  - Neck/Head relative flexion
  - Personalized SMPL mesh surface distances (chest-to-floor, heel/forefoot-to-floor,
    hand-to-floor, arm-to-torso clearance, floor penetration check)

All kinematics are computed in SO(3) with confidence-weighted temporal geodesic continuity
(preserving real posture errors — never applying a normal-pose prior).
"""
from __future__ import annotations

import numpy as np

from deep_metrics import COCO_ANGLE_JOINTS, TRUNK_JOINTS, finite_number, metric_support, rounded

# SMPL-X 21 body joint indices inside body_pose (shape N x 63 -> N x 21 x 3)
SMPLX_BODY_JOINTS = {
    "left_hip": 0,
    "right_hip": 1,
    "spine1": 2,
    "left_knee": 3,
    "right_knee": 4,
    "spine2": 5,
    "left_ankle": 6,
    "right_ankle": 7,
    "spine3": 8,
    "left_foot": 9,
    "right_foot": 10,
    "neck": 11,
    "left_collar": 12,
    "right_collar": 13,
    "head": 14,
    "left_shoulder": 15,
    "right_shoulder": 16,
    "left_elbow": 17,
    "right_elbow": 18,
    "left_wrist": 19,
    "right_wrist": 20,
}

# Explicit non-observable / non-claimed clinical items (surfaced in reports)
NON_OBSERVABLE_LIMITATIONS = [
    "개별 요추뼈의 직접 굴곡각이나 척추 디스크 부하는 영상에서 직접 측정할 수 없어.",
    "실제 견갑골의 후인·하강, 근육 활성도(EMG), 관절 토크, 복압, 발바닥 압력 분포는 추정하지 않아.",
    "고관절·어깨 축 회전과 척추 분절 회전은 SMPL 모델 추정치이며, 실제 해부학적 움직임과 오차가 있을 수 있어.",
]


# ── SO(3) math (pure NumPy, vectorized) ───────────────────────────────────────

def rodrigues(rotvec: np.ndarray) -> np.ndarray:
    """Convert axis-angle (..., 3) to SO(3) rotation matrices (..., 3, 3)."""
    rv = np.asarray(rotvec, dtype=float)
    orig_shape = rv.shape[:-1]
    rv = rv.reshape(-1, 3)
    theta = np.linalg.norm(rv, axis=-1, keepdims=True)
    small = theta < 1e-8
    axis = np.where(small, 0.0, rv / np.where(small, 1.0, theta))
    kx, ky, kz = axis[:, 0], axis[:, 1], axis[:, 2]
    zeros = np.zeros_like(kx)
    K = np.stack([
        np.stack([zeros, -kz, ky], axis=-1),
        np.stack([kz, zeros, -kx], axis=-1),
        np.stack([-ky, kx, zeros], axis=-1),
    ], axis=-2)
    I = np.broadcast_to(np.eye(3), (len(rv), 3, 3)).copy()
    sin_t = np.sin(theta)[..., None]
    cos_t = np.cos(theta)[..., None]
    R = I + sin_t * K + (1.0 - cos_t) * (K @ K)
    return R.reshape(*orig_shape, 3, 3)


def rotmat_to_rotvec(R: np.ndarray) -> np.ndarray:
    """Convert SO(3) rotation matrices (..., 3, 3) to axis-angle (..., 3)."""
    R = np.asarray(R, dtype=float)
    orig_shape = R.shape[:-2]
    Rm = R.reshape(-1, 3, 3)
    trace = np.clip((Rm[:, 0, 0] + Rm[:, 1, 1] + Rm[:, 2, 2] - 1.0) * 0.5, -1.0, 1.0)
    theta = np.arccos(trace)
    out = np.zeros((len(Rm), 3), dtype=float)
    skew = np.stack([
        Rm[:, 2, 1] - Rm[:, 1, 2],
        Rm[:, 0, 2] - Rm[:, 2, 0],
        Rm[:, 1, 0] - Rm[:, 0, 1],
    ], axis=-1)
    small = theta < 1e-6
    near_pi = theta > (np.pi - 1e-4)
    normal = (~small) & (~near_pi)
    if normal.any():
        out[normal] = skew[normal] * (theta[normal] / (2.0 * np.sin(theta[normal])))[:, None]
    if small.any():
        out[small] = 0.5 * skew[small]
    if near_pi.any():
        for idx in np.flatnonzero(near_pi):
            M = 0.5 * (Rm[idx] + np.eye(3))
            col = int(np.argmax(np.diag(M)))
            v = M[:, col]
            n = np.linalg.norm(v)
            axis = v / n if n > 1e-8 else np.array([1.0, 0.0, 0.0])
            out[idx] = axis * theta[idx]
    return out.reshape(*orig_shape, 3)


def smooth_so3_sequence(R_seq: np.ndarray, weights: np.ndarray | None = None, window: int = 5) -> np.ndarray:
    """Confidence-weighted geodesic tangent-space smoothing on SO(3) (no pose prior!).

    Preserves genuine posture excursions while removing high-frequency frame-to-frame
    rotation jitter in the Lie algebra so(3) around each frame's local tangent frame.
    """
    R_seq = np.asarray(R_seq, dtype=float)
    n = len(R_seq)
    if n < 3 or window < 3:
        return R_seq.copy()
    half = window // 2
    w = np.ones(n, dtype=float) if weights is None else np.clip(np.asarray(weights, dtype=float), 0.05, 1.0)
    out = np.empty_like(R_seq)
    for i in range(n):
        lo, hi = max(0, i - half), min(n, i + half + 1)
        R0_T = R_seq[i].T
        rel = np.einsum("ij,njk->nik", R0_T, R_seq[lo:hi])
        vecs = rotmat_to_rotvec(rel)
        # Gaussian temporal kernel × per-frame observation confidence weight
        offsets = np.arange(lo, hi) - i
        gauss = np.exp(-0.5 * (offsets / max(1.0, half * 0.65)) ** 2)
        kw = gauss * w[lo:hi]
        kw = kw / np.maximum(kw.sum(), 1e-8)
        mean_vec = np.sum(vecs * kw[:, None], axis=0)
        out[i] = R_seq[i] @ rodrigues(mean_vec)
    return out


def decompose_cardan_xzy_deg(R: np.ndarray) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    """Exact ISB anatomical Cardan decomposition R = R_x(alpha) @ R_z(beta) @ R_y(gamma) in degrees.

    In SMPL rest convention (+X left, +Y up, +Z forward):
      alpha (X): sagittal pitch / flexion-extension
      beta  (Z): coronal lateral bend / abduction-adduction
      gamma (Y): transverse axial / internal-external rotation
    """
    R = np.asarray(R, dtype=float)
    beta = np.arcsin(np.clip(-R[..., 0, 1], -1.0, 1.0))
    alpha = np.arctan2(R[..., 2, 1], R[..., 1, 1])
    gamma = np.arctan2(R[..., 0, 2], R[..., 0, 0])
    return np.degrees(alpha), np.degrees(beta), np.degrees(gamma)


def swing_twist_x_deg(R: np.ndarray) -> np.ndarray:
    """Extract signed twist angle (deg) around the local X axis via swing-twist decomposition."""
    R = np.asarray(R, dtype=float)
    # Using quaternion from rotation matrix, project onto twist axis (1, 0, 0):
    # q = (w, x, y, z) -> twist = 2 * atan2(x, w)
    orig_shape = R.shape[:-2]
    Rm = R.reshape(-1, 3, 3)
    rv = rotmat_to_rotvec(Rm)
    theta = np.linalg.norm(rv, axis=-1, keepdims=True)
    half = 0.5 * theta
    axis = np.where(theta < 1e-8, 0.0, rv / np.where(theta < 1e-8, 1.0, theta))
    qw = np.cos(half[:, 0])
    qx = axis[:, 0] * np.sin(half[:, 0])
    twist = 2.0 * np.arctan2(qx, qw)
    # Wrap to (-180, 180]
    deg = (np.degrees(twist) + 180.0) % 360.0 - 180.0
    return deg.reshape(orig_shape)


def _heading_align_matrix(R_pelvis_world: np.ndarray) -> np.ndarray:
    """Compute a constant horizontal yaw matrix aligning standing pelvis +Z to world +Z."""
    n = len(R_pelvis_world)
    base_n = min(15, n)
    fwd = R_pelvis_world[:base_n, :, 2].mean(axis=0)  # pelvis +Z in world
    horiz = np.array([fwd[0], 0.0, fwd[2]], dtype=float)
    norm = float(np.linalg.norm(horiz))
    if norm < 1e-5:
        return np.eye(3, dtype=float)
    yaw = float(np.arctan2(horiz[0], horiz[2]))  # angle from +Z toward +X
    # Rotate by -yaw around +Y to bring standing forward to +Z
    c, s = np.cos(-yaw), np.sin(-yaw)
    return np.array([[c, 0.0, s], [0.0, 1.0, 0.0], [-s, 0.0, c]], dtype=float)


# ── SMPL Mesh Surface Region Extractor (verified on SMPL template) ────────────

def build_smpl_surface_regions(v_template: np.ndarray, joints_h36m_rest: np.ndarray) -> dict[str, np.ndarray]:
    """Derive anatomical vertex region masks directly from the SMPL neutral rest template.

    Never hardcodes arbitrary vertex indices: every region is geometrically defined from
    rest-pose SMPL vertices (6890, 3) and H36M rest joints (17, 3) (+X left, +Y up, +Z forward).
    """
    v = np.asarray(v_template, dtype=float)
    j = np.asarray(joints_h36m_rest, dtype=float)
    pelvis, r_hip, r_knee, r_ankle = j[0], j[1], j[2], j[3]
    l_hip, l_knee, l_ankle = j[4], j[5], j[6]
    spine, thorax, l_sh, r_sh = j[7], j[8], j[11], j[14]
    l_elbow, l_wrist, r_elbow, r_wrist = j[12], j[13], j[15], j[16]

    half_torso_w = max(0.10, float(abs(l_sh[0] - r_sh[0]) * 0.42))
    # Anterior chest surface: between spine and thorax, anterior (+Z), medial to shoulders
    chest_cand = (
        (v[:, 1] >= spine[1] + 0.03) & (v[:, 1] <= thorax[1] + 0.02)
        & (np.abs(v[:, 0]) <= half_torso_w * 0.75)
        & (v[:, 2] > thorax[2] + 0.05)
    )
    # Lateral torso surface (for arm-to-torso clearance)
    torso_l = (
        (v[:, 1] >= pelvis[1] + 0.05) & (v[:, 1] <= thorax[1])
        & (v[:, 0] > 0.06) & (v[:, 0] < l_sh[0] + 0.02)
    )
    torso_r = (
        (v[:, 1] >= pelvis[1] + 0.05) & (v[:, 1] <= thorax[1])
        & (v[:, 0] < -0.06) & (v[:, 0] > r_sh[0] - 0.02)
    )
    # Foot plantar soles split into heel vs forefoot along +Z
    foot_y_max = float(min(l_ankle[1], r_ankle[1]) - 0.02)
    l_foot_all = (v[:, 1] <= foot_y_max) & (v[:, 0] > 0.0)
    r_foot_all = (v[:, 1] <= foot_y_max) & (v[:, 0] < 0.0)
    l_sole_y = float(np.percentile(v[l_foot_all, 1], 20)) if l_foot_all.any() else foot_y_max
    r_sole_y = float(np.percentile(v[r_foot_all, 1], 20)) if r_foot_all.any() else foot_y_max
    l_sole = l_foot_all & (v[:, 1] <= l_sole_y + 0.02)
    r_sole = r_foot_all & (v[:, 1] <= r_sole_y + 0.02)
    l_heel = l_sole & (v[:, 2] <= l_ankle[2] + 0.02)
    r_heel = r_sole & (v[:, 2] <= r_ankle[2] + 0.02)
    l_forefoot = l_sole & (v[:, 2] > l_ankle[2] + 0.05)
    r_forefoot = r_sole & (v[:, 2] > r_ankle[2] + 0.05)

    # Hands (distal to wrists along ±X in T-pose)
    l_hand = (v[:, 0] >= l_wrist[0] - 0.02) & (np.abs(v[:, 1] - l_wrist[1]) <= 0.12)
    r_hand = (v[:, 0] <= r_wrist[0] + 0.02) & (np.abs(v[:, 1] - r_wrist[1]) <= 0.12)

    # Upper arms (between shoulder and elbow along ±X in T-pose)
    l_arm = (v[:, 0] >= l_sh[0] + 0.04) & (v[:, 0] <= l_elbow[0] + 0.04) & (np.abs(v[:, 1] - l_sh[1]) <= 0.12)
    r_arm = (v[:, 0] <= r_sh[0] - 0.04) & (v[:, 0] >= r_elbow[0] - 0.04) & (np.abs(v[:, 1] - r_sh[1]) <= 0.12)

    # Pelvis / glute inferior surface (for body-shape-aware squat depth)
    pelvis_low = (
        (v[:, 1] >= r_hip[1] - 0.14) & (v[:, 1] <= pelvis[1] - 0.03)
        & (np.abs(v[:, 0]) <= abs(l_hip[0] - r_hip[0]) * 0.9)
    )
    # Anterior thighs (between hip and knee)
    l_thigh = (v[:, 1] >= l_knee[1] + 0.05) & (v[:, 1] <= l_hip[1] - 0.05) & (v[:, 0] > 0.02) & (v[:, 2] > 0.0)
    r_thigh = (v[:, 1] >= r_knee[1] + 0.05) & (v[:, 1] <= r_hip[1] - 0.05) & (v[:, 0] < -0.02) & (v[:, 2] > 0.0)

    def idx(mask):
        return np.flatnonzero(mask).astype(np.int32)

    return {
        "chest_surface": idx(chest_cand),
        "torso_left": idx(torso_l),
        "torso_right": idx(torso_r),
        "left_heel_sole": idx(l_heel),
        "right_heel_sole": idx(r_heel),
        "left_forefoot_sole": idx(l_forefoot),
        "right_forefoot_sole": idx(r_forefoot),
        "left_hand_surface": idx(l_hand),
        "right_hand_surface": idx(r_hand),
        "left_upper_arm": idx(l_arm),
        "right_upper_arm": idx(r_arm),
        "pelvis_inferior": idx(pelvis_low),
        "left_thigh_front": idx(l_thigh),
        "right_thigh_front": idx(r_thigh),
    }


def extract_mesh_surface_series(smpl_verts_world: np.ndarray, regions: dict[str, np.ndarray],
                                contact_prob: np.ndarray | None = None) -> dict[str, np.ndarray]:
    """Compute compact per-frame SMPL mesh surface geometry metrics in gravity-aligned world (meters, Y-up)."""
    v = np.asarray(smpl_verts_world, dtype=np.float32)  # (N, 6890, 3)
    n = len(v)

    def min_y(key):
        ids = regions.get(key)
        if ids is None or len(ids) == 0:
            return np.full(n, np.nan, dtype=np.float32)
        return v[:, ids, 1].min(axis=1)

    def mean_y(key):
        ids = regions.get(key)
        if ids is None or len(ids) == 0:
            return np.full(n, np.nan, dtype=np.float32)
        return v[:, ids, 1].mean(axis=1)

    def min_pair_dist(key_a, key_b):
        ia, ib = regions.get(key_a), regions.get(key_b)
        if ia is None or ib is None or len(ia) == 0 or len(ib) == 0:
            return np.full(n, np.nan, dtype=np.float32)
        # Subsample up to 48 vertices per region for fast exact clearance
        sa = ia[::max(1, len(ia) // 48)]
        sb = ib[::max(1, len(ib) // 48)]
        pa = v[:, sa, None, :]  # (N, A, 1, 3)
        pb = v[:, None, sb, :]  # (N, 1, B, 3)
        d = np.linalg.norm(pa - pb, axis=-1)
        return d.min(axis=(1, 2)).astype(np.float32)

    l_heel_y = min_y("left_heel_sole")
    r_heel_y = min_y("right_heel_sole")
    l_fore_y = min_y("left_forefoot_sole")
    r_fore_y = min_y("right_forefoot_sole")
    chest_y = min_y("chest_surface")
    l_hand_y = min_y("left_hand_surface")
    r_hand_y = min_y("right_hand_surface")
    pelvis_inf_y = min_y("pelvis_inferior")
    body_min_y = v[:, :, 1].min(axis=1)

    # Estimate floor Y from foot-sole vertices during grounded frames (contact_prob > 0.65 when available)
    foot_low = np.nanmin(np.stack([l_heel_y, r_heel_y, l_fore_y, r_fore_y], axis=-1), axis=-1)
    if contact_prob is not None and len(contact_prob) == n:
        grounded = np.max(contact_prob[:, :4], axis=1) >= 0.65
        ref_vals = foot_low[grounded] if grounded.sum() >= 5 else foot_low
    else:
        ref_vals = foot_low
    floor_y = float(np.nanpercentile(ref_vals, 5)) if np.isfinite(ref_vals).any() else 0.0

    return {
        "floor_y_m": np.array([floor_y], dtype=np.float32),
        "chest_floor_m": (chest_y - floor_y).astype(np.float32),
        "left_heel_floor_m": (l_heel_y - floor_y).astype(np.float32),
        "right_heel_floor_m": (r_heel_y - floor_y).astype(np.float32),
        "left_forefoot_floor_m": (l_fore_y - floor_y).astype(np.float32),
        "right_forefoot_floor_m": (r_fore_y - floor_y).astype(np.float32),
        "left_hand_floor_m": (l_hand_y - floor_y).astype(np.float32),
        "right_hand_floor_m": (r_hand_y - floor_y).astype(np.float32),
        "pelvis_surface_floor_m": (pelvis_inf_y - floor_y).astype(np.float32),
        "floor_penetration_m": np.maximum(0.0, floor_y - body_min_y).astype(np.float32),
        "arm_torso_clearance_left_m": min_pair_dist("left_upper_arm", "torso_left"),
        "arm_torso_clearance_right_m": min_pair_dist("right_upper_arm", "torso_right"),
        "thigh_torso_clearance_left_m": min_pair_dist("left_thigh_front", "chest_surface"),
        "thigh_torso_clearance_right_m": min_pair_dist("right_thigh_front", "chest_surface"),
    }


# ── Full-Video SMPL Joint Rotation & Mesh Surface Deep Analysis ───────────────

def compute_smpl_kinematics_series(global_orient: np.ndarray, body_pose: np.ndarray,
                                   frame_support: np.ndarray | None = None) -> dict[str, np.ndarray]:
    """Compute per-frame anatomical joint rotation trajectories (deg) from SMPL-X pose parameters."""
    go = np.asarray(global_orient, dtype=float)
    bp = np.asarray(body_pose, dtype=float).reshape(len(go), 21, 3)

    # Smooth SO(3) rotations using observation confidence weights (no normal-pose prior)
    R_pelvis_w = smooth_so3_sequence(rodrigues(go), weights=frame_support, window=5)
    R_align = _heading_align_matrix(R_pelvis_w)
    R_pelvis_ex = np.einsum("ij,njk->nik", R_align, R_pelvis_w)
    pelvic_tilt, pelvic_obliq, pelvic_axial = decompose_cardan_xzy_deg(R_pelvis_ex)

    def joint_R(name):
        return smooth_so3_sequence(rodrigues(bp[:, SMPLX_BODY_JOINTS[name]]), weights=frame_support, window=5)

    R_s1 = joint_R("spine1")
    R_s2 = joint_R("spine2")
    R_s3 = joint_R("spine3")
    s1_flex, s1_lat, s1_ax = decompose_cardan_xzy_deg(R_s1)
    s2_flex, s2_lat, s2_ax = decompose_cardan_xzy_deg(R_s2)
    s3_flex, s3_lat, s3_ax = decompose_cardan_xzy_deg(R_s3)

    # Lower-trunk relative rotation: composed SO(3) chain R_s1 @ R_s2 (NOT scalar sum)
    R_lower_trunk = R_s1 @ R_s2
    lt_flex, lt_lat, lt_ax = decompose_cardan_xzy_deg(R_lower_trunk)

    # Thorax relative to Pelvis: composed chain R_s1 @ R_s2 @ R_s3
    R_thorax_rel = R_lower_trunk @ R_s3
    th_pelv_flex, th_pelv_lat, th_pelv_ax = decompose_cardan_xzy_deg(R_thorax_rel)

    # Hips (left / right): ISB X-Z-Y with anatomical sign conventions
    R_lh, R_rh = joint_R("left_hip"), joint_R("right_hip")
    lh_x, lh_z, lh_y = decompose_cardan_xzy_deg(R_lh)
    rh_x, rh_z, rh_y = decompose_cardan_xzy_deg(R_rh)
    # Hip flexion = -alpha_x; Abduction = +beta_z (L) / -beta_z (R); Internal rot = -gamma_y (L) / +gamma_y (R)
    l_hip_flex, r_hip_flex = -lh_x, -rh_x
    l_hip_abd, r_hip_abd = lh_z, -rh_z
    l_hip_irot, r_hip_irot = -lh_y, rh_y

    # Shoulders / Upper arm (collar @ shoulder relative to thorax)
    R_ls = joint_R("left_collar") @ joint_R("left_shoulder")
    R_rs = joint_R("right_collar") @ joint_R("right_shoulder")
    u_l = R_ls @ np.array([1.0, 0.0, 0.0])
    u_r = R_rs @ np.array([-1.0, 0.0, 0.0])
    l_sh_abd = np.degrees(np.arccos(np.clip(-u_l[:, 1], -1.0, 1.0)))
    r_sh_abd = np.degrees(np.arccos(np.clip(-u_r[:, 1], -1.0, 1.0)))
    l_sh_hflex = np.degrees(np.arctan2(u_l[:, 2], np.maximum(np.abs(u_l[:, 0]), 1e-4)))
    r_sh_hflex = np.degrees(np.arctan2(u_r[:, 2], np.maximum(np.abs(u_r[:, 0]), 1e-4)))
    # Upper-arm internal rotation via swing-twist around arm axis X
    l_arm_irot = swing_twist_x_deg(R_ls)
    r_arm_irot = -swing_twist_x_deg(R_rs)

    # Neck + Head relative to thorax
    R_neck_head = joint_R("neck") @ joint_R("head")
    neck_flex, neck_lat, neck_ax = decompose_cardan_xzy_deg(R_neck_head)

    return {
        "pelvicTiltDeg": pelvic_tilt,
        "pelvicObliquityDeg": pelvic_obliq,
        "pelvicAxialRotDeg": pelvic_axial,
        "spine1FlexionDeg": s1_flex,
        "spine2FlexionDeg": s2_flex,
        "spine3FlexionDeg": s3_flex,
        "lowerTrunkFlexionDeg": lt_flex,
        "thoraxPelvisFlexionDeg": th_pelv_flex,
        "thoraxPelvisLateralDeg": th_pelv_lat,
        "thoraxPelvisAxialDeg": th_pelv_ax,
        "leftHipFlexionDeg": l_hip_flex,
        "rightHipFlexionDeg": r_hip_flex,
        "leftHipAbductionDeg": l_hip_abd,
        "rightHipAbductionDeg": r_hip_abd,
        "leftHipInternalRotDeg": l_hip_irot,
        "rightHipInternalRotDeg": r_hip_irot,
        "leftShoulderAbductionDeg": l_sh_abd,
        "rightShoulderAbductionDeg": r_sh_abd,
        "leftShoulderHorizFlexDeg": l_sh_hflex,
        "rightShoulderHorizFlexDeg": r_sh_hflex,
        "leftUpperArmInternalRotDeg": l_arm_irot,
        "rightUpperArmInternalRotDeg": r_arm_irot,
        "neckFlexionDeg": neck_flex,
    }


def attach_smpl_deep_analysis(
    report: dict,
    *,
    global_orient: np.ndarray,
    body_pose: np.ndarray,
    fps: float,
    confidence: np.ndarray | None = None,
    joint_confidence: np.ndarray | None = None,
    tracked_mask: np.ndarray | None = None,
    mesh_surface: dict[str, np.ndarray] | None = None,
) -> dict:
    """Attach SMPL Joint-Rotation Kinematics & Mesh-Surface Deep Analysis to a report.

    Adds `smplKinematics` (per-rep summaries + downsampled timeline series for charts +
    exercise-specific SMPL findings + non-observable limitations) while keeping
    schemaVersion 1 and all existing fields 100% backward compatible.
    """
    go = np.asarray(global_orient, dtype=float)
    bp = np.asarray(body_pose, dtype=float)
    n = len(go)
    if go.shape != (n, 3) or bp.shape != (n, 63) or not np.isfinite(go).all() or not np.isfinite(bp).all():
        return report

    joint_support = None if joint_confidence is None else np.clip(np.asarray(joint_confidence, dtype=float), 0, 1)
    tracked = None if tracked_mask is None else np.asarray(tracked_mask, dtype=bool)
    support = (
        np.zeros(n) if joint_support is None else joint_support.mean(axis=1)
    ) if confidence is None else np.clip(np.asarray(confidence, dtype=float), 0, 1)

    series = compute_smpl_kinematics_series(go, bp, frame_support=support)
    exercise = report.get("exerciseId", "squat")
    reps = report.get("reps", [])
    rep_summaries = []
    smpl_findings = []
    rep_finding_ids: dict[int, set[str]] = {}
    rep_avail: dict[int, dict[str, bool]] = {}

    for rep in reps:
        start, end = [int(np.ceil(rep[k] * fps / 1000 - 1e-6)) for k in ("startMs", "endMs")]
        if start < 0 or end > n or end - start < 3:
            continue
        rep_idx = rep["repIndex"]
        rep_finding_ids[rep_idx] = set()
        avail: dict[str, bool] = {}

        def sup(coco_ids):
            s = metric_support(joint_support, tracked, support, start, end, coco_ids)
            return s["assessment"] == "available", s

        ok_trunk, s_trunk = sup(TRUNK_JOINTS)
        ok_legs, s_legs = sup([11, 12, 13, 14, 15, 16])
        ok_arms, s_arms = sup([5, 6, 7, 8, 9, 10])
        bottom_f = rep.get("bottomFrame")
        bot_local = (bottom_f - start) if isinstance(bottom_f, int) and start <= bottom_f < end else (end - start) // 2
        top_f = rep.get("topFrame")
        top_local = (top_f - start) if isinstance(top_f, int) and start <= top_f < end else 0

        pt = series["pelvicTiltDeg"][start:end]
        po = series["pelvicObliquityDeg"][start:end]
        pa = series["pelvicAxialRotDeg"][start:end]
        sf1 = series["spine1FlexionDeg"][start:end]
        sf2 = series["spine2FlexionDeg"][start:end]
        sf3 = series["spine3FlexionDeg"][start:end]
        ltf = series["lowerTrunkFlexionDeg"][start:end]
        tpf = series["thoraxPelvisFlexionDeg"][start:end]
        tpl = series["thoraxPelvisLateralDeg"][start:end]
        tpa = series["thoraxPelvisAxialDeg"][start:end]
        lhf, rhf = series["leftHipFlexionDeg"][start:end], series["rightHipFlexionDeg"][start:end]
        lhi, rhi = series["leftHipInternalRotDeg"][start:end], series["rightHipInternalRotDeg"][start:end]
        lsa, rsa = series["leftShoulderAbductionDeg"][start:end], series["rightShoulderAbductionDeg"][start:end]
        lai, rai = series["leftUpperArmInternalRotDeg"][start:end], series["rightUpperArmInternalRotDeg"][start:end]
        nf = series["neckFlexionDeg"][start:end]

        base_pt = float(np.median(pt[:min(3, len(pt))]))
        base_tpf = float(np.median(tpf[:min(3, len(tpf))]))
        base_ltf = float(np.median(ltf[:min(3, len(ltf))]))

        # Bottom-phase pelvic tilt & lower-trunk composed rotation change (separated from standing/mid-descent)
        bot_lo = max(0, bot_local - 2)
        bot_hi = min(len(pt), bot_local + 3)
        pt_at_bottom = float(pt[bot_local])
        mid_idx = max(0, bot_local // 2)
        pt_ref = max(base_pt, float(pt[mid_idx]))
        posterior_tilt_shift = float(pt[bot_lo:bot_hi].min() - pt_ref)  # negative = posterior tuck
        lower_trunk_bottom_delta = float(ltf[bot_lo:bot_hi].max() - float(ltf[mid_idx]))
        lower_trunk_vs_standing = float(ltf[bot_lo:bot_hi].max() - base_ltf)
        thorax_pelvis_flex_delta = float(tpf.max() - base_tpf)
        hip_rot_asym_max = float(np.abs(lhi - rhi).max())
        sh_rot_asym_max = float(np.abs(lai - rai).max())
        sh_abd_max = float(max(lsa.max(), rsa.max()))
        hip_flex_range = float(max(np.ptp(lhf), np.ptp(rhf)))
        spine_flex_range = float(np.ptp(tpf))

        surface_rep = {}
        if mesh_surface is not None:
            for k, out_key in (
                ("chest_floor_m", "chestFloorCmMin"),
                ("left_heel_floor_m", "leftHeelFloorCmMax"),
                ("right_heel_floor_m", "rightHeelFloorCmMax"),
                ("pelvis_surface_floor_m", "pelvisSurfaceFloorCmMin"),
                ("floor_penetration_m", "floorPenetrationCmMax"),
                ("arm_torso_clearance_left_m", "armTorsoClearanceLeftCmMin"),
                ("arm_torso_clearance_right_m", "armTorsoClearanceRightCmMin"),
                ("thigh_torso_clearance_left_m", "thighTorsoClearanceLeftCmMin"),
                ("thigh_torso_clearance_right_m", "thighTorsoClearanceRightCmMin"),
            ):
                arr = mesh_surface.get(k)
                if arr is not None and len(arr) >= end:
                    seg_arr = arr[start:end]
                    if np.isfinite(seg_arr).all():
                        val_cm = float(seg_arr.max() * 100.0) if out_key.endswith("Max") else float(seg_arr.min() * 100.0)
                        surface_rep[out_key] = rounded(val_cm)

        summary = {
            "repIndex": rep_idx,
            "pelvicTiltDeg": {"top": rounded(pt[top_local]), "bottom": rounded(pt_at_bottom), "range": rounded(np.ptp(pt)),
                              "posteriorShiftDeg": rounded(posterior_tilt_shift)},
            "pelvicObliquityRangeDeg": rounded(np.ptp(po)),
            "pelvicAxialRotRangeDeg": rounded(np.ptp(pa)),
            "thoraxPelvisFlexionDeg": {"min": rounded(tpf.min()), "max": rounded(tpf.max()),
                                       "delta": rounded(thorax_pelvis_flex_delta), "range": rounded(spine_flex_range)},
            "thoraxPelvisLateralRangeDeg": rounded(np.ptp(tpl)),
            "thoraxPelvisAxialRangeDeg": rounded(np.ptp(tpa)),
            "spineSegmentsRangeDeg": {
                "spine1": rounded(np.ptp(sf1)),
                "spine2": rounded(np.ptp(sf2)),
                "spine3": rounded(np.ptp(sf3)),
            },
            "hipFlexionRangeDeg": {"left": rounded(np.ptp(lhf)), "right": rounded(np.ptp(rhf))},
            "hipInternalRotDeg": {"leftMax": rounded(lhi.max()), "rightMax": rounded(rhi.max()),
                                  "bilateralAsymMax": rounded(hip_rot_asym_max)},
            "shoulderAbductionMaxDeg": {"left": rounded(lsa.max()), "right": rounded(rsa.max())},
            "upperArmInternalRotDeg": {"leftMax": rounded(lai.max()), "rightMax": rounded(rai.max()),
                                       "bilateralAsymMax": rounded(sh_rot_asym_max)},
            "neckFlexionRangeDeg": rounded(np.ptp(nf)),
            "meshSurface": surface_rep,
            "support": {
                "trunk": s_trunk["assessment"],
                "legs": s_legs["assessment"],
                "arms": s_arms["assessment"],
            },
        }
        rep_summaries.append(summary)

        def add_smpl_finding(fault_id, body_part, side, severity, metric_name, value, threshold, unit,
                             local_idx, title, cue, sup_dict, detail_metrics=None, correction_tip=None):
            peak_f = start + int(np.clip(local_idx, 0, end - start - 1))
            min_js = sup_dict.get("minimumJointSupport")
            cvals = [rep["confidence"], float(support[peak_f])]
            if min_js is not None:
                cvals.append(float(min_js))
            entry = {
                "faultId": fault_id,
                "source": "smpl_kinematics",
                "exerciseId": exercise,
                "rep": rep_idx,
                "bodyPart": body_part,
                "side": side,
                "severity": severity,
                "metric": metric_name,
                "value": rounded(value),
                "threshold": threshold,
                "unit": unit,
                "peakSec": rounded(peak_f / fps),
                "peakFrame": peak_f,
                "confidence": rounded(min(cvals)),
                "title": title,
                "coachingCue": cue,
                "improvedInNextRep": None,
            }
            if detail_metrics:
                entry["detailMetrics"] = detail_metrics
            if correction_tip:
                entry["correctionTip"] = correction_tip
            smpl_findings.append(entry)
            rep_finding_ids[rep_idx].add(fault_id)

        # ── Exercise-Specific SMPL Joint-Rotation & Mesh-Surface Evaluations ──
        if exercise == "squat":
            # 1. Butt Wink Candidate: requires BOTH posterior pelvic tilt shift AND composed lower-trunk flexion increase near bottom
            avail["smpl_squat_butt_wink_candidate"] = ok_trunk and ok_legs
            if ok_trunk and ok_legs and posterior_tilt_shift <= -8.0 and lower_trunk_bottom_delta >= 6.0:
                add_smpl_finding(
                    "smpl_squat_butt_wink_candidate", "pelvis_spine", "center", "info",
                    "posteriorPelvicTiltShiftDeg", abs(posterior_tilt_shift), 8.0, "deg", bot_local,
                    "골반 말림 후보",
                    "가장 깊게 앉았을 때 골반이 뒤로 말리는 움직임이 나타났어.",
                    s_trunk,
                    detail_metrics=[
                        {
                            "label": "골반 후방 경사 변화",
                            "value": rounded(posterior_tilt_shift),
                            "unit": "°",
                            "baseline": "하강 중반 기준 대비 최하점 변화 (SMPL Pelvis SO(3))",
                        },
                        {
                            "label": "하부 몸통 분절 상대 굴곡 변화",
                            "value": rounded(lower_trunk_bottom_delta),
                            "unit": "°",
                            "baseline": "하강 중반 기준 대비 최하점 (SMPL spine1–2 합성 회전; 기립 대비 "
                                        f"{lower_trunk_vs_standing:+.1f}°)",
                        },
                    ],
                    correction_tip="발목 가동성과 스탠스 너비를 조금 넓혀 보고, 골반이 말리기 직전 깊이까지 안정적으로 컨트롤해 봐.",
                )
            # 2. Bilateral Hip/Thigh Rotation Asymmetry
            avail["smpl_squat_hip_rotation_asymmetry"] = ok_legs
            if ok_legs and hip_rot_asym_max >= 18.0:
                peak_i = int(np.argmax(np.abs(lhi - rhi)))
                side = "left" if lhi[peak_i] > rhi[peak_i] else "right"
                add_smpl_finding(
                    "smpl_squat_hip_rotation_asymmetry", "hip", side, "info",
                    "hipRotationAsymmetryDeg", hip_rot_asym_max, 18.0, "deg", peak_i,
                    "좌우 고관절 회전 비대칭",
                    "양쪽 대퇴의 내·외회전 각도 차이가 컸어. 양발 벌림 각도와 고관절 열림을 균형 있게 맞춰 봐.",
                    s_legs,
                )
            # 3. Thorax–Pelvis Axial Twist during squat
            avail["smpl_thorax_pelvis_twist"] = ok_trunk
            if ok_trunk and float(np.ptp(tpa)) >= 14.0:
                peak_i = int(np.argmax(np.abs(tpa - np.median(tpa))))
                add_smpl_finding(
                    "smpl_thorax_pelvis_twist", "spine", "center", "info",
                    "thoraxPelvisAxialRangeDeg", float(np.ptp(tpa)), 14.0, "deg", peak_i,
                    "흉곽–골반 비틀림 변화",
                    "반복 중 흉곽이 골반에 비해 비틀리는 움직임이 관측됐어. 코어 브레이싱을 유지해 봐.",
                    s_trunk,
                )

        elif exercise == "pushup":
            # 1. Personalized Chest Surface to Floor Depth (mesh geometry)
            chest_cm = surface_rep.get("chestFloorCmMin")
            avail["smpl_pushup_chest_surface_depth"] = ok_trunk and chest_cm is not None
            if ok_trunk and chest_cm is not None and chest_cm > 22.0:
                add_smpl_finding(
                    "smpl_pushup_chest_surface_depth", "chest", "center", "warning",
                    "chestFloorCmMin", chest_cm, 22.0, "cm", bot_local,
                    "가슴–바닥 표면 거리 부족",
                    f"개인 체형 메쉬 기준 최하점 가슴 표면 높이가 약 {chest_cm:.0f}cm로 추정됐어. 조금 더 깊게 내려가 봐.",
                    s_trunk,
                )
            # 2. Spine Extension / Sag vs Pelvic Tilt Coupling
            avail["smpl_pushup_trunk_segment_sag"] = ok_trunk
            if ok_trunk and float(tpf.min() - base_tpf) <= -12.0:
                peak_i = int(np.argmin(tpf))
                add_smpl_finding(
                    "smpl_pushup_trunk_segment_sag", "pelvis_spine", "center", "warning",
                    "thoraxPelvisExtensionDeg", abs(float(tpf.min() - base_tpf)), 12.0, "deg", peak_i,
                    "몸통 분절 처짐(신전 과다)",
                    "골반과 흉곽 사이가 아래로 꺾이는 움직임이 보였어. 복부와 둔근에 힘을 유지해 일자를 지켜 봐.",
                    s_trunk,
                )
            # 3. Upper Arm Abduction Flare (> 75° from trunk)
            avail["smpl_pushup_arm_flare"] = ok_arms
            if ok_arms and sh_abd_max >= 75.0:
                side = "left" if lsa.max() >= rsa.max() else "right"
                peak_i = int(np.argmax(lsa if side == "left" else rsa))
                add_smpl_finding(
                    "smpl_pushup_arm_flare", "shoulder", side, "warning",
                    "shoulderAbductionMaxDeg", sh_abd_max, 75.0, "deg", peak_i,
                    "상완 과도한 외전(팔꿈치 벌어짐)",
                    "상완이 몸통에서 크게 벌어졌어. 팔꿈치를 몸쪽 45°~60° 방향으로 살짝 모아 봐.",
                    s_arms,
                )

        elif exercise == "barbell-row":
            # 1. Separate Hip Hinge vs Spine Segment Flexion
            avail["smpl_row_spine_flexion_vs_hinge"] = ok_trunk
            if ok_trunk and spine_flex_range >= 12.0:
                peak_i = int(np.argmax(np.abs(tpf - base_tpf)))
                add_smpl_finding(
                    "smpl_row_spine_flexion_vs_hinge", "spine", "center", "warning",
                    "thoraxPelvisFlexionRangeDeg", spine_flex_range, 12.0, "deg", peak_i,
                    "몸통 분절 굴곡·반동 변화",
                    f"고관절 힌지(변동 {hip_flex_range:.0f}°)와 별개로 흉곽–골반 분절 각도가 {spine_flex_range:.0f}° 변했어. 척추 중립을 고정한 채 당겨 봐.",
                    s_trunk,
                )
            # 2. Thorax–Pelvis Axial Rotation during Pull
            avail["smpl_row_axial_twist"] = ok_trunk
            if ok_trunk and float(np.ptp(tpa)) >= 14.0:
                peak_i = int(np.argmax(np.abs(tpa - np.median(tpa))))
                add_smpl_finding(
                    "smpl_row_axial_twist", "spine", "center", "info",
                    "thoraxPelvisAxialRangeDeg", float(np.ptp(tpa)), 14.0, "deg", peak_i,
                    "당김 구간 몸통 비틀림",
                    "당기는 동안 흉곽과 골반의 축 회전이 커졌어. 좌우 균일하게 당겨 봐.",
                    s_trunk,
                )
            # 3. Shoulder / Upper Arm Rotation Asymmetry
            avail["smpl_row_arm_asymmetry"] = ok_arms
            if ok_arms and sh_rot_asym_max >= 20.0:
                peak_i = int(np.argmax(np.abs(lai - rai)))
                side = "left" if lai[peak_i] > rai[peak_i] else "right"
                add_smpl_finding(
                    "smpl_row_arm_asymmetry", "shoulder", side, "info",
                    "upperArmRotationAsymmetryDeg", sh_rot_asym_max, 20.0, "deg", peak_i,
                    "좌우 상완 회전 비대칭",
                    "양쪽 어깨·상완의 회전 움직임에 비대칭이 보였어. 양팔이 대칭 궤적으로 당겨지는지 확인해 봐.",
                    s_arms,
                )

        rep_avail[rep_idx] = avail

    # Track next-rep improvement for SMPL findings too
    for f in smpl_findings:
        nxt = f["rep"] + 1
        if nxt in rep_avail and rep_avail[nxt].get(f["faultId"]):
            f["improvedInNextRep"] = f["faultId"] not in rep_finding_ids[nxt]

    # Downsampled pelvis/spine rotation chart series (<= 90 points across video for lightweight JSON)
    sample_idx = np.unique(np.linspace(0, n - 1, min(90, n)).astype(int))
    chart_series = [
        {
            "t": rounded(int(i) / fps),
            "pelvicTiltDeg": rounded(series["pelvicTiltDeg"][i]),
            "thoraxPelvisFlexionDeg": rounded(series["thoraxPelvisFlexionDeg"][i]),
            "spine1FlexionDeg": rounded(series["spine1FlexionDeg"][i]),
            "thoraxPelvisAxialDeg": rounded(series["thoraxPelvisAxialDeg"][i]),
        }
        for i in sample_idx
    ]

    report["smplKinematics"] = {
        "schemaVersion": 1,
        "coordinateSystem": "smplx_gravity_heading_aligned_isb_xzy",
        "smoothing": "confidence_weighted_so3_geodesic_no_pose_prior",
        "usesMeshSurface": mesh_surface is not None,
        "reps": rep_summaries,
        "findings": smpl_findings,
        "chartSeries": chart_series,
        "limitations": NON_OBSERVABLE_LIMITATIONS,
    }
    if "analysisEngine" in report:
        report["analysisEngine"] = {
            **report["analysisEngine"],
            "smplKinematicsVersion": "smpl-jcs-mesh-v1",
        }
    return report
