"""GVHMR → 반복 리포트 → 원본 위 3D 관절 투영 + 측면 패널 MP4."""
import json
import itertools
import time
import uuid
import os
import subprocess
import tempfile
import traceback
from pathlib import Path

import numpy as np

from checks import Rejected
from deep_analysis import frame_angles, metrics, verify_upload
from deep_metrics import COCO_ANGLE_JOINTS, TRUNK_JOINTS, attach_exercise_biomechanics, finite_number
from smpl_kinematics import attach_smpl_deep_analysis

RUNTIME_INSTANCE = uuid.uuid4().hex
RUNTIME_JOB_ORDINAL = itertools.count(1)

BONES = [(0, 1), (1, 2), (2, 3), (0, 4), (4, 5), (5, 6), (0, 7), (7, 8), (8, 9), (9, 10),
         (8, 11), (11, 12), (12, 13), (8, 14), (14, 15), (15, 16)]

# Clean RTMPose/COCO-17 anatomical skeleton (torso frame + limbs, no face-poking line)
COCO_BONES = [
    (5, 6), (11, 12), (5, 11), (6, 12),          # torso box
    (5, 7), (7, 9), (6, 8), (8, 10),             # arms
    (11, 13), (13, 15), (12, 14), (14, 16),      # legs
]
COCO_DISPLAY_JOINTS = (5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16)
# Mapping from COCO-17 index -> BPT H36M-17 index
COCO_TO_H36M = {
    0: 9, 5: 11, 6: 14, 7: 12, 8: 15, 9: 13, 10: 16,
    11: 4, 12: 1, 13: 5, 14: 2, 15: 6, 16: 3,
}
FAULT_BODYPART_BONES = {
    "ankle": {(13, 15), (14, 16)},
    "foot": {(13, 15), (14, 16)},
    "knee": {(11, 13), (13, 15), (12, 14), (14, 16)},
    "hip": {(11, 12), (11, 13), (12, 14)},
    "torso": {(5, 6), (11, 12), (5, 11), (6, 12)},
    "spine": {(5, 6), (11, 12), (5, 11), (6, 12)},
    "pelvis_spine": {(5, 6), (11, 12), (5, 11), (6, 12)},
    "chest": {(5, 6), (5, 11), (6, 12)},
    "shoulder": {(5, 6), (5, 7), (6, 8)},
    "elbow": {(5, 7), (7, 9), (6, 8), (8, 10)},
}


# H36M displayed joints depend on these observed COCO joints; central joints are inferred.
H36M_SUPPORT_JOINTS = [[11, 12], [12], [14], [16], [11], [13], [15], [5, 6, 11, 12],
                      [5, 6], [0, 5, 6], [0, 3, 4], [5], [7], [9], [6], [8], [10]]


def overlay_support(joint_support, tracked, frame):
    if tracked is None:
        return np.zeros(17, dtype=bool), "추적 정보 없음 · 보류"
    if not tracked[frame]:
        return np.zeros(17, dtype=bool), "추적 보간 · 보류"
    if joint_support is None:
        return np.zeros(17, dtype=bool), "관절 정보 없음 · 보류"
    valid = np.array([joint_support[frame, indices].min() >= .35 for indices in H36M_SUPPORT_JOINTS])
    return valid, "낮은 지지도 · 회색" if not valid.all() else "2D 검출 지지도"


def panel_lines(current, frame, angles, joint_support=None, tracked_mask=None):
    """Display only supported estimates; report values remain unchanged."""
    _, support_label = overlay_support(joint_support, tracked_mask, frame)
    lines = ["BPT 심층분석 · 3D 추정", support_label,
             f"{current['repIndex']}회" if current else "준비 / 반복 사이"]
    if not current:
        return lines
    side = current["side"]
    groups = dict(COCO_ANGLE_JOINTS[side], torso=TRUNK_JOINTS)
    primary = current.get("primaryJoint")
    groups.update(romDeg=groups.get(primary, []), tempoSeconds=groups.get(primary, []))

    def available(key):
        indices = groups[key]
        value = (current.get("romDeg") if key == "romDeg" else
                 current.get("tempoSeconds", {}).get("total") if key == "tempoSeconds" else
                 angles[side][key][frame])
        return (current.get("metricValidity", {}).get(key, {}).get("assessment") == "available"
                and finite_number(value)
                and tracked_mask is not None and bool(tracked_mask[frame])
                and joint_support is not None and bool(indices)
                and bool(np.all(np.isfinite(joint_support[frame, indices])))
                and bool(np.all(joint_support[frame, indices] >= .35)))

    for key, label in (("knee", "무릎"), ("hip", "고관절"), ("elbow", "팔꿈치"),
                       ("shoulder", "어깨"), ("torso", "몸통")):
        value = angles[side][key][frame]
        lines.append(f"{label} {value:.1f}°" if available(key) and np.isfinite(value)
                     else f"{label} 판정 보류")
    lines.append(f"가동 범위 {current['romDeg']:.1f}°" if available("romDeg")
                 else "가동 범위 판정 보류")
    lines.append(f"반복 시간 {current['tempoSeconds']['total']:.2f}초" if available("tempoSeconds")
                 else "반복 시간 판정 보류")
    # Comparison concerns only the report's assessed rules, not all pose estimates.
    comparison = current.get("comparison", "not_comparable")
    if not all(available(key) for key in groups):
        lines.append("평가 항목 비교 보류")
    else:
        lines.append({"agree": "평가 항목 일치", "different": "평가 항목 다름",
                      "not_comparable": "판정 비교 대상 아님"}.get(comparison, "평가 항목 비교 보류"))
    return lines


def command(args):
    return subprocess.run(args, check=True, capture_output=True, timeout=180).stdout


def normalize(source, target):
    # PTS 기준을 보존해 저 FPS 카메라 영상도 30 FPS로 복제한다. 잘라서 경계를 바꾸지 않는다.
    probe = json.loads(command(["ffprobe", "-v", "error", "-show_streams", "-show_format", "-of", "json", str(source)]))
    streams = [s for s in probe["streams"] if s["codec_type"] == "video"]
    if len(streams) != 1:
        raise Rejected(422, "video_unreadable")
    video = streams[0]
    duration = float(video.get("duration", probe["format"].get("duration", 0)))
    if not np.isfinite(duration) or not 1 <= duration <= 60.1:
        raise Rejected(422, "video_duration")
    if (max(video["width"], video["height"]) > 1280 or min(video["width"], video["height"]) > 720
            or video.get("codec_name") != "h264"):
        raise Rejected(422, "video_dimensions")
    command(["ffmpeg", "-v", "error", "-y", "-i", str(source), "-an", "-vf",
             "setpts=PTS-STARTPTS,fps=30,scale=1280:1280:force_original_aspect_ratio=decrease:force_divisible_by=2",
             "-c:v", "libx264", "-pix_fmt", "yuv420p", "-movflags", "+faststart", str(target)])


def _active_fault_windows(report, n_frames, fps=30.0):
    """Build per-frame active fault highlights from exerciseFindings & smplKinematics.findings."""
    windows = []
    for src_list in (
        report.get("exerciseFindings") or [],
        (report.get("smplKinematics") or {}).get("findings") or [],
    ):
        for f in src_list:
            if not isinstance(f, dict):
                continue
            peak = f.get("peakSec")
            start = f.get("startSec")
            end = f.get("endSec")
            if isinstance(start, (int, float)) and isinstance(end, (int, float)) and end > start:
                lo = max(0, int(round((start - 0.15) * fps)))
                hi = min(n_frames - 1, int(round((end + 0.25) * fps)))
            elif isinstance(peak, (int, float)):
                lo = max(0, int(round((peak - 0.45) * fps)))
                hi = min(n_frames - 1, int(round((peak + 0.45) * fps)))
            else:
                continue
            bp = str(f.get("bodyPart") or "")
            bones = FAULT_BODYPART_BONES.get(bp, set())
            kind = "smpl" if f.get("source") == "smpl_kinematics" else "warning"
            windows.append((lo, hi, bones, kind, bp))
    return windows


def _aligned_coco_2d_and_z(camera, intrinsic, vitpose_coco17=None):
    """Compute pixel-accurate COCO-17 2D coordinates (blending ViTPose-H 2D with 3D SMPL fallback) and 3D Z."""
    n = len(camera)
    proj = np.einsum("njc,kc->njk", camera, intrinsic)
    z3d_all = np.maximum(proj[:, :, 2], 0.05)
    uv3d_all = proj[:, :, :2] / z3d_all[:, :, None]

    uv = np.zeros((n, 17, 2), dtype=np.float32)
    z_out = np.full((n, 17), 2.5, dtype=np.float32)
    valid = np.zeros((n, 17), dtype=bool)
    delta_2d = np.zeros((n, 2), dtype=np.float32)

    for c, h_idx in COCO_TO_H36M.items():
        uv[:, c] = uv3d_all[:, h_idx]
        z_out[:, c] = z3d_all[:, h_idx]
        valid[:, c] = proj[:, h_idx, 2] > 0.05

    if vitpose_coco17 is not None and len(vitpose_coco17) == n:
        kp = np.asarray(vitpose_coco17, dtype=np.float32)
        for i in range(n):
            diffs = []
            for c, h_idx in COCO_TO_H36M.items():
                if kp[i, c, 2] >= 0.50 and proj[i, h_idx, 2] > 0.05:
                    diffs.append(kp[i, c, :2] - uv3d_all[i, h_idx])
            if diffs:
                delta_2d[i] = np.median(diffs, axis=0)
        # Smooth alignment offset across 5 frames to avoid sudden jumps
        if n >= 5:
            k5 = np.array([0.1, 0.2, 0.4, 0.2, 0.1], dtype=np.float32)
            for ax in range(2):
                delta_2d[:, ax] = np.convolve(np.pad(delta_2d[:, ax], 2, mode="edge"), k5, mode="valid")
        for c, h_idx in COCO_TO_H36M.items():
            conf = kp[:, c, 2]
            w = np.clip((conf - 0.30) / 0.25, 0.0, 1.0)[:, None]
            uv_fallback = uv3d_all[:, h_idx] + delta_2d
            uv[:, c] = w * kp[:, c, :2] + (1.0 - w) * uv_fallback
            valid[:, c] = (conf >= 0.30) | (proj[:, h_idx, 2] > 0.05)

    # Light 3-frame temporal smoothing [0.2, 0.6, 0.2] to eliminate 1px jitter while keeping fast motion crisp
    if n >= 3:
        k3 = np.array([0.2, 0.6, 0.2], dtype=np.float32)
        for c in COCO_DISPLAY_JOINTS:
            for ax in range(2):
                uv[:, c, ax] = np.convolve(np.pad(uv[:, c, ax], 1, mode="edge"), k3, mode="valid")
    return uv, z_out, valid, delta_2d


def _build_mesh_part_masks(v_rest, j_rest):
    """Derive anatomical vertex boolean masks on the SMPL neutral rest mesh (6890, 3) for localized highlights."""
    v = np.asarray(v_rest, dtype=np.float32)
    j = np.asarray(j_rest, dtype=np.float32)
    pelvis_y, hip_y = float(j[0, 1]), float(0.5 * (j[1, 1] + j[4, 1]))
    knee_y = float(0.5 * (j[2, 1] + j[5, 1]))
    ankle_y = float(0.5 * (j[3, 1] + j[6, 1]))
    spine_y, thorax_y = float(j[7, 1]), float(j[8, 1])
    sh_half_x = max(0.14, float(abs(j[11, 0] - j[14, 0]) * 0.52))

    y = v[:, 1]
    ax = np.abs(v[:, 0])
    central = ax <= sh_half_x * 1.18
    pelvis_spine = central & (y >= hip_y - 0.12) & (y <= spine_y + 0.14)
    torso = central & (y >= hip_y - 0.06) & (y <= thorax_y + 0.08)
    chest = central & (y >= spine_y) & (y <= thorax_y + 0.06)
    hip = central & (y >= hip_y - 0.18) & (y <= pelvis_y + 0.10)
    knee = (y >= knee_y - 0.13) & (y <= knee_y + 0.15)
    ankle = (y <= ankle_y + 0.14)
    arms = (ax > sh_half_x * 0.92) & (y >= hip_y - 0.05) & (y <= thorax_y + 0.12)
    return {
        "pelvis_spine": pelvis_spine,
        "spine": pelvis_spine,
        "torso": torso,
        "chest": chest,
        "hip": hip,
        "knee": knee,
        "ankle": ankle,
        "foot": ankle,
        "shoulder": arms,
        "elbow": arms,
    }


def _build_overlay_track(camera, intrinsic, vitpose_coco17, width, height, fps=30.0, target_fps=10.0):
    """Build compact 10fps normalized [0..1] 2D joint track for client-side localized Contextual Analysis Overlays."""
    n = len(camera)
    if n == 0 or width <= 0 or height <= 0:
        return None
    uv_all, _, valid_all, _ = _aligned_coco_2d_and_z(camera, intrinsic, vitpose_coco17)
    step = max(1, int(round(fps / target_fps)))
    keep_joints = (5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16)
    frames = []
    for i in range(0, n, step):
        pts = {}
        for c in keep_joints:
            if valid_all[i, c]:
                pts[str(c)] = [
                    round(float(uv_all[i, c, 0] / width), 4),
                    round(float(uv_all[i, c, 1] / height), 4),
                ]
        frames.append({"t": round(i / fps, 3), "j": pts})
    return {"width": int(width), "height": int(height), "fps": round(fps / step, 2), "frames": frames}


def _build_smpl_3d_snapshots(report, world_joints, world_verts_sub=None, rest_verts=None, rest_joints=None, fps=30.0):
    """Extract actual estimated SMPL 3D keyframes (Novel View data) at each feedback timestamp."""
    n = len(world_joints)
    if n == 0:
        return []
    # Precompute region label for subsampled vertices (0=neutral, 1=pelvis_spine, 2=torso, 3=knee, 4=ankle, 5=arm)
    sub_regions = None
    if rest_verts is not None and rest_joints is not None:
        masks = _build_mesh_part_masks(rest_verts, rest_joints)
        sub_idx = np.arange(0, len(rest_verts), 24)
        reg = np.zeros(len(sub_idx), dtype=np.int32)
        reg[masks["shoulder"][sub_idx]] = 5
        reg[masks["torso"][sub_idx]] = 2
        reg[masks["pelvis_spine"][sub_idx]] = 1
        reg[masks["knee"][sub_idx]] = 3
        reg[masks["ankle"][sub_idx]] = 4
        sub_regions = reg.tolist()

    wanted_frames = {}
    for src_list in (
        report.get("exerciseFindings") or [],
        (report.get("smplKinematics") or {}).get("findings") or [],
    ):
        for f in src_list:
            if not isinstance(f, dict):
                continue
            pf = f.get("peakFrame")
            if not isinstance(pf, int):
                ps = f.get("peakSec")
                if isinstance(ps, (int, float)):
                    pf = int(round(ps * fps))
            if isinstance(pf, int) and 0 <= pf < n:
                wanted_frames.setdefault(pf, str(f.get("bodyPart") or ""))

    snapshots = []
    for pf in sorted(wanted_frames)[:12]:
        j = np.asarray(world_joints[pf], dtype=np.float32)
        center = j[0].copy()  # pelvis origin in meters, Y-up
        j_rel = np.round(j - center, 3).tolist()
        snap = {
            "frame": pf,
            "t": round(pf / fps, 3),
            "bodyPart": wanted_frames[pf],
            "joints": j_rel,
            "novelViewDisclaimer": "단안 영상에서 추정한 SMPL 3D 포즈의 시점 변환(Novel View)입니다.",
        }
        if world_verts_sub is not None and pf < len(world_verts_sub):
            v_rel = np.round(np.asarray(world_verts_sub[pf], dtype=np.float32) - center, 3).tolist()
            snap["verts"] = v_rel
            if sub_regions is not None and len(sub_regions) == len(v_rel):
                snap["regions"] = sub_regions
        snapshots.append(snap)
    return snapshots


def render(video, output, camera, world, intrinsic, report, joint_support=None, tracked_mask=None, vitpose_coco17=None):
    """Render calm, analytical skeleton overlay: thin neutral lines, selective accent ONLY on active fault segments."""
    import cv2

    cap = cv2.VideoCapture(str(video))
    width, height = int(cap.get(cv2.CAP_PROP_FRAME_WIDTH)), int(cap.get(cv2.CAP_PROP_FRAME_HEIGHT))
    n_frames = len(camera)
    uv_all, z_all, valid_all, _ = _aligned_coco_2d_and_z(camera, intrinsic, vitpose_coco17)
    fault_windows = _active_fault_windows(report, n_frames, fps=30.0)

    thin_w = max(2, int(round(min(width, height) / 300.0)))
    accent_w = thin_w + 1
    dot_r = max(2, int(round(min(width, height) / 260.0)))

    # Calm analytical palette (BGR): neutral cool light-gray, muted coral (#E87B6C), BPT lavender (#AC88F6)
    NEUTRAL_BONE = (224, 218, 212)
    FAR_BONE = (176, 172, 168)
    CORAL_ACCENT = (108, 123, 232)
    LAVENDER_ACCENT = (246, 136, 172)

    process = subprocess.Popen(["ffmpeg", "-v", "error", "-y", "-f", "rawvideo", "-pix_fmt", "bgr24",
                                "-s", f"{width}x{height}", "-r", "30", "-i", "pipe:0", "-an",
                                "-c:v", "libx264", "-preset", "fast", "-crf", "21", "-pix_fmt", "yuv420p",
                                "-movflags", "+faststart", str(output)], stdin=subprocess.PIPE,
                               stderr=subprocess.DEVNULL)
    try:
        for i in range(n_frames):
            ok, frame = cap.read()
            if not ok:
                raise Rejected(422, "video_unreadable")
            pts = np.clip(np.round(uv_all[i]), -10000, 10000).astype(int)
            zs = z_all[i]
            vis = valid_all[i]

            warn_bones, smpl_bones = set(), set()
            for lo, hi, bones, kind, _ in fault_windows:
                if lo <= i <= hi:
                    (smpl_bones if kind == "smpl" else warn_bones).update(bones)

            z_med = float(np.median(zs[list(COCO_DISPLAY_JOINTS)]))
            ordered = sorted(COCO_BONES, key=lambda pair: float(zs[pair[0]] + zs[pair[1]]) * 0.5, reverse=True)

            # Pass 1: calm neutral non-fault skeleton (low emphasis, never distracting)
            base_layer = frame.copy()
            accent_segs = []
            accent_pts = []
            neutral_pts = []

            for a, b in ordered:
                if not (vis[a] and vis[b]):
                    continue
                is_far = (float(zs[a] + zs[b]) * 0.5) > (z_med + 0.08)
                pa, pb = tuple(pts[a]), tuple(pts[b])
                in_warn = (a, b) in warn_bones or (b, a) in warn_bones
                in_smpl = (a, b) in smpl_bones or (b, a) in smpl_bones
                if in_warn:
                    accent_segs.append((pa, pb, CORAL_ACCENT))
                    accent_pts.append((pa, CORAL_ACCENT))
                    accent_pts.append((pb, CORAL_ACCENT))
                elif in_smpl:
                    accent_segs.append((pa, pb, LAVENDER_ACCENT))
                    accent_pts.append((pa, LAVENDER_ACCENT))
                    accent_pts.append((pb, LAVENDER_ACCENT))
                else:
                    col = FAR_BONE if is_far else NEUTRAL_BONE
                    cv2.line(base_layer, pa, pb, col, thin_w, cv2.LINE_AA)
                    neutral_pts.append(pa)
                    neutral_pts.append(pb)

            for pt in set(neutral_pts):
                cv2.circle(base_layer, pt, dot_r, (238, 240, 244), -1, cv2.LINE_AA)

            # Subtle neutral blend (58% opacity) so body remains primary
            cv2.addWeighted(base_layer, 0.58, frame, 0.42, 0.0, dst=frame)
            if accent_segs:
                accent_layer = frame.copy()
                for pa, pb, col in accent_segs:
                    cv2.line(accent_layer, pa, pb, col, accent_w, cv2.LINE_AA)
                for pt, col in accent_pts:
                    cv2.circle(accent_layer, pt, dot_r + 1, col, -1, cv2.LINE_AA)
                    cv2.circle(accent_layer, pt, max(1, dot_r - 1), (255, 255, 255), -1, cv2.LINE_AA)
                cv2.addWeighted(accent_layer, 0.90, frame, 0.10, 0.0, dst=frame)

            process.stdin.write(frame.tobytes())
        process.stdin.close()
        if process.wait(timeout=180) != 0:
            raise RuntimeError("overlay_encode_failed")
    finally:
        cap.release()
        if process.poll() is None:
            process.kill()
            process.wait()


def render_mesh_overlay(video, output, verts_cam, faces, camera, intrinsic, report,
                        vitpose_coco17=None, rest_verts=None, rest_joints=None, alpha=0.33):
    """Render calm, neutral light-gray SMPL mesh with localized per-vertex highlighting on analyzed body parts only."""
    try:
        import cv2
        import torch
        from pytorch3d.renderer import (
            BlendParams, MeshRasterizer, MeshRenderer, PointLights,
            RasterizationSettings, SoftPhongShader, TexturesVertex,
        )
        from pytorch3d.structures import Meshes
        from pytorch3d.utils import cameras_from_opencv_projection
    except Exception as err:
        print(f"[warn] mesh overlay skipped (renderer unavailable): {err}", flush=True)
        return False

    if not torch.cuda.is_available():
        return False

    cap = cv2.VideoCapture(str(video))
    width, height = int(cap.get(cv2.CAP_PROP_FRAME_WIDTH)), int(cap.get(cv2.CAP_PROP_FRAME_HEIGHT))
    n_frames = len(verts_cam)
    _, _, _, delta_2d = _aligned_coco_2d_and_z(camera, intrinsic, vitpose_coco17)
    fault_windows = _active_fault_windows(report, n_frames, fps=30.0)
    part_masks = _build_mesh_part_masks(rest_verts, rest_joints) if (rest_verts is not None and rest_joints is not None) else {}

    verts = np.asarray(verts_cam, dtype=np.float32).copy()
    fx, fy = float(intrinsic[0, 0]), float(intrinsic[1, 1])
    z_pelvis = np.maximum(camera[:, 0, 2], 0.5).astype(np.float32)
    verts[:, :, 0] += (delta_2d[:, 0] * z_pelvis / fx)[:, None]
    verts[:, :, 1] += (delta_2d[:, 1] * z_pelvis / fy)[:, None]

    rw, rh = max(180, width // 2), max(320, height // 2)
    K_scaled = np.asarray(intrinsic, dtype=np.float32).copy()
    K_scaled[0, :] *= (rw / width)
    K_scaled[1, :] *= (rh / height)

    device = torch.device("cuda")
    faces_t = torch.from_numpy(np.asarray(faces, dtype=np.int64)).to(device)
    K_t = torch.from_numpy(K_scaled).to(device)
    R_eye = torch.eye(3, dtype=torch.float32, device=device)
    t_zero = torch.zeros(3, dtype=torch.float32, device=device)
    img_sz = torch.tensor([rh, rw], dtype=torch.float32, device=device)
    part_masks_t = {k: torch.from_numpy(m).to(device) for k, m in part_masks.items()}

    # Calm studio lighting for clear surface form without glossy plastic glare
    lights = PointLights(
        device=device,
        location=[[0.2, -1.2, -2.6]],
        ambient_color=((0.56, 0.56, 0.58),),
        diffuse_color=((0.44, 0.44, 0.46),),
        specular_color=((0.08, 0.08, 0.10),),
    )
    raster_settings = RasterizationSettings(
        image_size=(rh, rw), blur_radius=0.0, faces_per_pixel=1, bin_size=None,
    )
    blend_params = BlendParams(background_color=(0.0, 0.0, 0.0))

    # Neutral desaturated cool light-gray base + localized BPT accents (RGB 0..1)
    BASE_GRAY = torch.tensor([0.78, 0.80, 0.84], device=device)
    CORAL_RGB = torch.tensor([0.92, 0.50, 0.44], device=device)
    LAVENDER_RGB = torch.tensor([0.67, 0.53, 0.96], device=device)

    process = subprocess.Popen(["ffmpeg", "-v", "error", "-y", "-f", "rawvideo", "-pix_fmt", "bgr24",
                                "-s", f"{width}x{height}", "-r", "30", "-i", "pipe:0", "-an",
                                "-c:v", "libx264", "-preset", "fast", "-crf", "21", "-pix_fmt", "yuv420p",
                                "-movflags", "+faststart", str(output)], stdin=subprocess.PIPE,
                               stderr=subprocess.DEVNULL)
    batch_size = 16
    try:
        with torch.no_grad():
            for s in range(0, n_frames, batch_size):
                e = min(n_frames, s + batch_size)
                b = e - s
                v_batch = torch.from_numpy(verts[s:e]).to(device)
                f_batch = faces_t.unsqueeze(0).expand(b, -1, -1)
                colors = BASE_GRAY.view(1, 1, 3).expand(b, v_batch.shape[1], 3).clone()
                for idx_local in range(b):
                    fi = s + idx_local
                    # Highlight ONLY the vertices of the analyzed body part; keep rest of body calm light-gray
                    for lo, hi, _, kind, bp in fault_windows:
                        if lo <= fi <= hi:
                            m_t = part_masks_t.get(bp)
                            if m_t is not None:
                                colors[idx_local, m_t] = LAVENDER_RGB if kind == "smpl" else CORAL_RGB

                meshes = Meshes(verts=v_batch, faces=f_batch, textures=TexturesVertex(verts_features=colors))
                cams = cameras_from_opencv_projection(
                    R=R_eye.unsqueeze(0).expand(b, -1, -1),
                    tvec=t_zero.unsqueeze(0).expand(b, -1),
                    camera_matrix=K_t.unsqueeze(0).expand(b, -1, -1),
                    image_size=img_sz.unsqueeze(0).expand(b, -1),
                )
                renderer = MeshRenderer(
                    rasterizer=MeshRasterizer(cameras=cams, raster_settings=raster_settings),
                    shader=SoftPhongShader(device=device, cameras=cams, lights=lights, blend_params=blend_params),
                )
                imgs = renderer(meshes).cpu().numpy()

                for idx_local in range(b):
                    ok, frame = cap.read()
                    if not ok:
                        raise Rejected(422, "video_unreadable")
                    rgba = imgs[idx_local]
                    rgb_u8 = np.clip(rgba[:, :, :3] * 255.0, 0, 255).astype(np.uint8)
                    bgr_mesh = cv2.resize(cv2.cvtColor(rgb_u8, cv2.COLOR_RGB2BGR), (width, height), interpolation=cv2.INTER_LINEAR)
                    mask = cv2.resize((rgba[:, :, 3] > 0.05).astype(np.float32), (width, height), interpolation=cv2.INTER_LINEAR)
                    # Clean translucent surface blend with ZERO harsh outline or glow
                    a = (mask * alpha)[:, :, None]
                    out_f = frame.astype(np.float32) * (1.0 - a) + bgr_mesh.astype(np.float32) * a
                    process.stdin.write(np.clip(out_f, 0, 255).astype(np.uint8).tobytes())
        process.stdin.close()
        if process.wait(timeout=180) != 0:
            raise RuntimeError("mesh_overlay_encode_failed")
        return True
    except Exception as err:
        print(f"[warn] mesh overlay render failed: {err}", flush=True)
        return False
    finally:
        cap.release()
        if process.poll() is None:
            process.kill()
            process.wait()
        torch.cuda.empty_cache()


def analyze(source, directory, m, progress, beta=None):
    import gvhmr_runner as runner

    analyze_started = time.perf_counter()
    phase_started = analyze_started
    timings = {}
    normalized = directory / "normalized.mp4"
    normalize(source, normalized)
    timings["normalizeVideo"] = round(time.perf_counter() - phase_started, 3)
    progress(15)
    phase_started = time.perf_counter()
    meta = runner.run(normalized, directory / "gvhmr", max_seconds=61, keep_video=True, beta=beta)
    timings["infer"] = round(time.perf_counter() - phase_started, 3)
    if meta["other_people"]:
        raise Rejected(422, "multiple_people")
    progress(75)
    phase_started = time.perf_counter()
    with np.load(directory / "gvhmr/result.npz", allow_pickle=False) as result:
        joint_support = np.clip(result["vitpose_coco17"][:, :, 2], 0, 1) * (meta["person_frames"] / meta["frames"])
        support = joint_support.mean(axis=1)
        tracked_mask = result["tracked_mask"] if "tracked_mask" in result else None
        contact_prob = result["contact_prob"] if "contact_prob" in result else None
        report = metrics(result["h36m17_world"], 30, m, confidence=support,
                         joint_confidence=joint_support, tracked_mask=tracked_mask)
        attach_exercise_biomechanics(report, result["h36m17_world"], 30, confidence=support,
                                     joint_confidence=joint_support, tracked_mask=tracked_mask,
                                     contact_prob=contact_prob)
        if "smplx_global_global_orient" in result and "smplx_global_body_pose" in result:
            mesh_surface = {
                k.removeprefix("mesh_surface_"): result[k]
                for k in result.files
                if k.startswith("mesh_surface_")
            } or None
            attach_smpl_deep_analysis(
                report,
                global_orient=result["smplx_global_global_orient"],
                body_pose=result["smplx_global_body_pose"],
                fps=30,
                confidence=support,
                joint_confidence=joint_support,
                tracked_mask=tracked_mask,
                mesh_surface=mesh_surface,
            )
        report["timingSeconds"] = meta["timing_s"]
        report["runnerElapsedSeconds"] = meta.get("elapsed_s")
        absolute = meta.get("device_used_peak_mib", {})
        report["resourceUsage"] = {"deviceUsedPeakMiB": max(absolute.values(), default=None),
                                   "stageDeviceUsedPeakMiB": absolute,
                                   "stageDeltaMiB": meta.get("vram_peak_mib", {}),
                                   "samplingIntervalMs": meta.get("vram_sampling_interval_ms", 20),
                                   "measurement": "cuda_mem_get_info_total_minus_free_device_wide_sampled"}
        timings["metrics"] = round(time.perf_counter() - phase_started, 3)
        phase_started = time.perf_counter()
        output = directory / "overlay.mp4"
        render(directory / "gvhmr/input_30fps.mp4", output, result["h36m17_cam"], result["h36m17_world"], result["K"],
               report, joint_support=joint_support, tracked_mask=tracked_mask, vitpose_coco17=result["vitpose_coco17"])
        # Attach compact client-side contextual 2D overlay track & real estimated SMPL 3D Novel View snapshots
        if meta.get("width") and meta.get("height"):
            track = _build_overlay_track(
                result["h36m17_cam"], result["K"], result["vitpose_coco17"],
                int(meta["width"]), int(meta["height"]), fps=30.0, target_fps=10.0,
            )
            if track:
                report["overlayTrack"] = track
        rest_verts_path = directory / "gvhmr/smpl_rest_verts.npy"
        rest_joints_path = directory / "gvhmr/smpl_rest_joints.npy"
        world_sub_path = directory / "gvhmr/smpl_world_verts_sub.npy"
        rest_v = np.load(rest_verts_path) if rest_verts_path.is_file() else None
        rest_j = np.load(rest_joints_path) if rest_joints_path.is_file() else None
        world_sub = np.load(world_sub_path) if world_sub_path.is_file() else None
        snaps = _build_smpl_3d_snapshots(
            report, result["h36m17_world"], world_verts_sub=world_sub,
            rest_verts=rest_v, rest_joints=rest_j, fps=30.0,
        )
        if snaps:
            report["smpl3dSnapshots"] = snaps

        verts_path = directory / "gvhmr/smpl_incam_verts.npy"
        faces_path = directory / "gvhmr/smpl_faces.npy"
        if verts_path.is_file() and faces_path.is_file():
            mesh_output = directory / "overlay_mesh.mp4"
            ok_mesh = render_mesh_overlay(
                directory / "gvhmr/input_30fps.mp4", mesh_output,
                np.load(verts_path), np.load(faces_path),
                result["h36m17_cam"], result["K"], report,
                vitpose_coco17=result["vitpose_coco17"],
                rest_verts=rest_v, rest_joints=rest_j,
            )
            if not ok_mesh and mesh_output.exists():
                mesh_output.unlink(missing_ok=True)
    timings["render"] = round(time.perf_counter() - phase_started, 3)
    progress(95)
    timings["analyze"] = round(time.perf_counter() - analyze_started, 3)
    report["processingTimingSeconds"] = timings
    return report, output


def run(job, bucket, state, analyze_video=analyze):
    key = f"deep-job:{job['jobId']}"
    worker_started = time.perf_counter()
    job_ordinal = next(RUNTIME_JOB_ORDINAL)
    worker_times = {}

    def progress(value):
        state.put(key, job | {"status": "running", "progressRate": value})

    try:
        progress(5)
        phase_started = time.perf_counter()
        m = verify_upload(bucket, job["prefix"], job["sizes"], job["sessionId"])
        worker_times["validateInput"] = round(time.perf_counter() - phase_started, 3)
        if m != job["manifest"]:
            raise Rejected(422, "invalid_reps")
        with tempfile.TemporaryDirectory(prefix="bpt-deep-") as temp:
            directory = Path(temp)
            source = directory / "video.mp4"
            phase_started = time.perf_counter()
            data = bucket.get(job["prefix"] + "video.mp4")
            if len(data) != job["sizes"]["video.mp4"]:
                raise Rejected(422, "invalid_file_size")
            source.write_bytes(data)
            worker_times["downloadInput"] = round(time.perf_counter() - phase_started, 3)
            phase_started = time.perf_counter()
            shape = job.get("shape") or {}
            report, output = analyze_video(source, directory, m, progress, shape.get("smplBeta"))
            worker_times["analyzeVideo"] = round(time.perf_counter() - phase_started, 3)
            report["runtime"] = {"instanceId": RUNTIME_INSTANCE, "jobOrdinal": job_ordinal,
                                 "firstJobInProcess": job_ordinal == 1, "modelLoadPolicy": "per_job",
                                 "scope": "worker_process_reuse_not_proof_of_modal_cold_or_warm_start"}
            # 체형 스캔 β가 없으면 GVHMR이 영상에서 추정한 체형으로 대신 계산했음을 남긴다.
            report["bodyShape"] = ({"source": "calibration", "calibrationJobId": shape["calibrationJobId"]}
                                   if shape else {"source": "gvhmr_fallback"})
            report_key = f"deep-results/{job['userId']}/{job['jobId']}/report.json"
            video_key = f"deep-results/{job['userId']}/{job['jobId']}/overlay.mp4"
            original_output = directory / "gvhmr/input_30fps.mp4"
            original_video_key = None
            mesh_output = directory / "overlay_mesh.mp4"
            mesh_video_key = None
            phase_started = time.perf_counter()
            bucket.put_json(report_key, report)
            bucket.put_bytes(video_key, output.read_bytes(), "video/mp4")
            if original_output.is_file() and original_output.stat().st_size > 0:
                original_video_key = f"deep-results/{job['userId']}/{job['jobId']}/original.mp4"
                bucket.put_bytes(original_video_key, original_output.read_bytes(), "video/mp4")
            if mesh_output.is_file() and mesh_output.stat().st_size > 0:
                mesh_video_key = f"deep-results/{job['userId']}/{job['jobId']}/overlay_mesh.mp4"
                bucket.put_bytes(mesh_video_key, mesh_output.read_bytes(), "video/mp4")
            worker_times["uploadArtifacts"] = round(time.perf_counter() - phase_started, 3)
        worker_times["total"] = round(time.perf_counter() - worker_started, 3)
        worker_timing = {"seconds": worker_times,
                         "scope": "entry_through_artifact_upload_and_cleanup_excluding_terminal_state_commit"}
        done_payload = job | {"status": "done", "workerTiming": worker_timing, "progressRate": 100, "report": report,
                              "reportKey": report_key, "videoKey": video_key}
        if original_video_key:
            done_payload["originalVideoKey"] = original_video_key
        if mesh_video_key:
            done_payload["meshVideoKey"] = mesh_video_key
        state.put(key, done_payload)
    except Exception as error:
        code = getattr(error, "code", "internal_error")
        state.put(key, job | {"status": "failed", "error": code})
        # 에러 원문에는 사용자 경로나 저장소 응답이 포함될 수 있으므로 앱에는 코드만, 원문은 서버 로그에만 남긴다.
        traceback.print_exc()
        return {"error": code}
    return {"status": "done"}
