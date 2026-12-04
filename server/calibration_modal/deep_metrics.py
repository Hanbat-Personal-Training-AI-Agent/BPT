"""중력 정렬 H36M-17 좌표의 반복별 지표와 근거. 모델·영상 없이 검증한다."""
import csv
import os
from pathlib import Path

import numpy as np

from checks import Rejected

RULE_COLUMNS = ("fault_id", "exercise_id", "metric", "threshold", "severity", "title_ko", "body_ko", "device_key")
RULE_PATH = Path(__file__).with_name("deep_rules.csv")
# 팀 결함 카탈로그(docs/coaching/fault_catalog.csv)는 "배포 설정이 아니다"(gap_analysis.md). 저장소에 있다는
# 것만으로 심층분석 규칙이 바뀌지 않도록 BPT_DEEP_TEAM_CATALOG=1일 때만 읽는다(release_merge_20261105.md).
# 끄면 존재하지 않는 경로(rescore_saved_assessment_evidence.py의 absent 경로와 같은 방식) → deep_rules.csv.
CATALOG_PATH = (Path(__file__).resolve().parent.parent.parent / "docs/coaching/fault_catalog.csv"
                if os.environ.get("BPT_DEEP_TEAM_CATALOG") == "1" else Path(__file__).with_name("absent-team-catalog.csv"))


TEAM_COLUMNS = ("exercise", "fault_id", "name_ko", "severity", "phase", "signal",
                "metric_definition", "threshold_strict", "threshold_standard", "threshold_relaxed",
                "measurable_now", "needs", "cue_ko", "sources")


def load_rule_catalog():
    path = CATALOG_PATH if CATALOG_PATH.is_file() else RULE_PATH
    with path.open(encoding="utf-8-sig", newline="") as source:
        reader = csv.DictReader(source)
        columns = set(reader.fieldnames or [])
        if set(TEAM_COLUMNS).issubset(columns):
            rows = list(reader)
            if any(not all(isinstance(row.get(key), str) for key in TEAM_COLUMNS) for row in rows):
                raise Rejected(422, "invalid_fault_catalog")
            # Team thresholds are expressions with units, variants and prerequisites. Never
            # turn P:R>15deg into a threshold for our different trunk standard deviation.
            return [], path.name, [{"key": row["fault_id"], "exercise": row["exercise"],
                                     "reason": "metric_contract_not_implemented"} for row in rows]
        if not set(RULE_COLUMNS).issubset(columns):
            raise Rejected(422, "invalid_fault_catalog")
        rules = list(reader)
    try:
        for rule in rules:
            assert rule["severity"] in ("info", "warning", "critical")
            assert np.isfinite(float(rule["threshold"]))
            assert all(isinstance(rule[key], str) for key in RULE_COLUMNS)
    except (ValueError, TypeError, AssertionError):
        raise Rejected(422, "invalid_fault_catalog") from None
    return rules, path.name, []


def load_rules():
    rules, source, _ = load_rule_catalog()
    return rules, source


# Exact reviewed contracts only. Do not parse arbitrary threshold expressions.
DEPTH_FADE_CONTRACTS = {
    "squat_depth_fade": ("squat", "D=mean(최근3회 k_min)-mean(처음3회 k_min); 최소 6회; 계획 ROM 변경 제외", "P:D>10deg", 10),
    "pushup_depth_fade": ("pushup", "D=mean(최근3회 e_min)-mean(처음3회 e_min); 최소 6회", "P:D>15deg", 15),
}


def catalog_measurements(reps, exercise, source):
    if source != CATALOG_PATH.name or not CATALOG_PATH.is_file():
        return []
    with CATALOG_PATH.open(encoding="utf-8-sig", newline="") as stream:
        rows = list(csv.DictReader(stream))
    output = []
    for row in rows:
        contract = DEPTH_FADE_CONTRACTS.get(row.get("fault_id"))
        if not contract or (row.get("exercise"), row.get("metric_definition"), row.get("threshold_standard")) != contract[:3] or exercise != contract[0]:
            continue
        enough = len(reps) >= 6
        chosen = reps[:3] + reps[-3:] if enough else []
        supported = enough and all(r["confidence"] >= .35 and finite_number(r.get("depthAngleDeg")) and r.get("metricValidity", {}).get("depthAngleDeg", {}).get("assessment") == "available" for r in chosen)
        reasons = ["same_view_variant_and_planned_rom_not_confirmed"]
        if not enough:
            reasons.append("requires_six_reps")
        elif not supported:
            reasons.append("invalid_geometry" if any(not finite_number(r.get("depthAngleDeg")) for r in chosen)
                           else "low_detection_support")
        output.append({"key": row["fault_id"], "metric": "recent3_mean_min_angle_minus_first3_mean_min_angle",
                       "value": rounded(np.mean([r["depthAngleDeg"] for r in reps[-3:]]) -
                                        np.mean([r["depthAngleDeg"] for r in reps[:3]])) if supported else None,
                       "unit": "deg", "threshold": contract[3], "thresholdProfile": "standard",
                       "assessment": "withheld", "reasons": reasons,
                       "baselineReps": [r["repIndex"] for r in reps[:3]] if enough else [],
                       "comparisonReps": [r["repIndex"] for r in reps[-3:]] if enough else []})
    return output


def angle(a, b, c):
    u, v = a - b, c - b
    norm = np.linalg.norm(u, axis=-1) * np.linalg.norm(v, axis=-1)
    # A finite collapsed chain is invalid only for its dependent measurements.
    # Never remove the bad sample and recompute an attractive finite-subset ROM.
    cosine = np.full_like(norm, np.nan, dtype=float)
    np.divide(np.sum(u * v, axis=-1), norm, out=cosine, where=norm >= 1e-8)
    return np.degrees(np.arccos(np.clip(cosine, -1, 1)))


def frame_angles(joints, side):
    hip, knee, ankle, shoulder, elbow, wrist = ((4, 5, 6, 11, 12, 13) if side == "left"
                                               else (1, 2, 3, 14, 15, 16))
    pelvis = (joints[:, 1] + joints[:, 4]) / 2
    shoulders = (joints[:, 11] + joints[:, 14]) / 2
    return {"knee": angle(joints[:, hip], joints[:, knee], joints[:, ankle]),
            "hip": angle(joints[:, shoulder], joints[:, hip], joints[:, knee]),
            "elbow": angle(joints[:, shoulder], joints[:, elbow], joints[:, wrist]),
            "shoulder": angle(joints[:, hip], joints[:, shoulder], joints[:, elbow]),
            "torso": angle(shoulders, pelvis, pelvis + np.array([0, 1, 0]))}


COCO_ANGLE_JOINTS = {
    "left": {"knee": [11, 13, 15], "hip": [5, 11, 13], "elbow": [5, 7, 9], "shoulder": [11, 5, 7]},
    "right": {"knee": [12, 14, 16], "hip": [6, 12, 14], "elbow": [6, 8, 10], "shoulder": [12, 6, 8]},
}
TRUNK_JOINTS = [5, 6, 11, 12]


def metric_support(joint_support, tracked, frame_support, start, end, joints):
    """Conservative support for every required joint/frame, not an accuracy probability."""
    reasons = []
    minimum = None
    if joint_support is None:
        reasons.append("joint_support_missing")
    else:
        minimum = float(joint_support[start:end, joints].min())
        if minimum < .35:
            reasons.append("low_joint_support")
    if tracked is None:
        reasons.append("tracking_mask_missing")
    elif not tracked[start:end].all():
        reasons.append("tracking_interpolated")
    if np.any(frame_support[start:end] < .35):
        reasons.append("low_detection_support")
    return {"assessment": "withheld" if reasons else "available", "reasons": reasons,
            "minimumJointSupport": None if minimum is None else round(minimum, 3)}


def rep_metric_support(joint_support, tracked, frame_support, start, end, side, primary):
    groups = dict(COCO_ANGLE_JOINTS[side], torso=TRUNK_JOINTS)
    groups.update(depthAngleDeg=groups[primary], romDeg=groups[primary], tempoSeconds=groups[primary],
                  depthMeters=[11, 12], handPath=[9, 10, 11, 12], trunkStdDeg=TRUNK_JOINTS,
                  symmetryMaxDeg=COCO_ANGLE_JOINTS["left"][primary] + COCO_ANGLE_JOINTS["right"][primary])
    # Entire spans include BOTH ROM extrema and all samples used in tempo/path/std metrics.
    return {name: metric_support(joint_support, tracked, frame_support, start, end, indices)
            for name, indices in groups.items()}


def rounded(value):
    return round(float(value), 3) if finite_number(value) else None


def finite_number(value):
    return isinstance(value, (int, float, np.number)) and bool(np.isfinite(value))


def whole_value(values, operation):
    """Use the entire declared span, or no value; never drop invalid samples."""
    values = np.asarray(values, dtype=float)
    return float(operation(values)) if values.size and np.isfinite(values).all() else None


def geometry_support(support, valid):
    if valid:
        return support
    return {**support, "assessment": "withheld", "reasons": [*support["reasons"], "invalid_geometry"]}


def difference(a, b):
    return rounded(a - b) if finite_number(a) and finite_number(b) else None



def assessment_evidence(reps, exercise, fps):
    """Describe estimands and support separately from unvalidated form judgments.

    These definitions describe this scorer, not a native warning contract. A
    shared warning name cannot establish matching geometry, thresholds, windows,
    baseline policy, or synchronized samples.
    """
    output = []
    for rep in reps:
        primary = rep["primaryJoint"]
        angle_coordinate = "joint_interior_angle"
        torso_coordinate = "unsigned_gravity_aligned_torso_inclination"
        definitions = {
            "knee": ("H36M hip-knee-ankle interior angle; min/max/range over every declared-span frame; top/bottom at primary-angle extrema", "deg", angle_coordinate),
            "hip": ("H36M shoulder-hip-knee interior angle; min/max/range over every declared-span frame; top/bottom at primary-angle extrema", "deg", angle_coordinate),
            "elbow": ("H36M shoulder-elbow-wrist interior angle; min/max/range over every declared-span frame; top/bottom at primary-angle extrema", "deg", angle_coordinate),
            "shoulder": ("H36M hip-shoulder-elbow interior angle; min/max/range over every declared-span frame; top/bottom at primary-angle extrema", "deg", angle_coordinate),
            "torso": ("Unsigned angle between midpoint hips to midpoint shoulders and world +Y; min/max/range over every declared-span frame", "deg", torso_coordinate),
            "depthAngleDeg": (f"Minimum {primary} interior angle over every declared-span frame; not displacement or validated depth target", "deg", angle_coordinate),
            "romDeg": (f"Maximum minus minimum {primary} interior angle over every declared-span frame", "deg", angle_coordinate),
            "depthMeters": ("Maximum minus minimum midpoint-hip world Y over every declared-span frame; model-estimated metric scale", "m", "world_pelvis_vertical"),
            "tempoSeconds": ("Declared interval duration; turn is primary minimum except deadlift maximum; pause is contiguous samples within 3 degrees of turn, (last-first)/fps; remaining durations allocated by tempoOrder", "s", "time_from_primary_angle"),
            "handPath": ("Bilateral wrist midpoint minus midpoint hips: sum of frame-to-frame distances, max XZ distance from first frame, and Y range; samples retain each pelvis-relative wrist; not barbell tracking", "m", "pelvis_relative_wrist_midpoint"),
            "trunkStdDeg": ("Population standard deviation of unsigned midpoint-hips to midpoint-shoulders angle to world +Y over every declared-span frame; not torso range", "deg", torso_coordinate),
            "symmetryMaxDeg": (f"Maximum simultaneous absolute left-minus-right {primary} interior angle over every declared-span frame; not knee-gap ratio", "deg", angle_coordinate),
            "depthDriftDeg": (f"Current minimum {primary} angle minus median minimum angle of first up to three declared reps", "deg", angle_coordinate),
            "romDropDeg": (f"Median {primary} angle range of first up to three declared reps minus current range", "deg", angle_coordinate),
            "tempoDriftRatio": ("Current declared duration divided by median duration of first up to three declared reps minus one", "ratio", "time_from_primary_angle"),
        }
        metrics = []
        for key, (definition, unit, coordinate) in definitions.items():
            baseline = key in ("depthDriftDeg", "romDropDeg", "tempoDriftRatio")
            metrics.append({"key": key, "definition": definition, "unit": unit,
                            "coordinateType": coordinate,
                            "referenceType": "first_up_to_three_reps_median" if baseline else "within_declared_rep",
                            "referenceReps": [r["repIndex"] for r in reps[:3]] if baseline else [],
                            "measurement": dict(rep["metricValidity"][key]),
                            "postureAssessment": {"assessment": "withheld", "reasons": ["validated_posture_target_missing"]}})
        aliases = sorted(set(rep["onDeviceWarnings"]) | set(rep["serverWarnings"]))
        output.append({"repIndex": rep["repIndex"], "startMs": rep["startMs"],
                       "endMs": rep["endMs"], "side": rep["side"], "metrics": metrics,
                       "nativeComparison": {"assessment": "withheld",
                                            "reasons": ["native_metric_contract_missing" if aliases else "no_shared_metric_contract"],
                                            "comparableKeys": [], "unassessedKeys": aliases}})
    return {"schema": "bpt.deep-assessment-evidence.v1",
            "exerciseId": exercise, "fps": fps, "sourceTimeBasis": "video_ms",
            "coordinateSystem": "h36m17_gravity_aligned_world_m",
            "referenceType": "estimated_geometry_not_ground_truth", "reps": output}

def attach_exercise_biomechanics(report, joints, fps, confidence=None, joint_confidence=None, tracked_mask=None, contact_prob=None):
    """Attach full-video exercise-specific 3D biomechanics findings to a report (non-breaking additive fields)."""
    joints = np.asarray(joints, dtype=float)
    exercise = report.get("exerciseId")
    if (joints.ndim != 3 or joints.shape[1:] != (17, 3) or not np.isfinite(joints).all()
            or not np.isfinite(fps) or fps <= 0):
        return report
    joint_support = None if joint_confidence is None else np.clip(np.asarray(joint_confidence, dtype=float), 0, 1)
    tracked = None if tracked_mask is None else np.asarray(tracked_mask, dtype=bool)
    support = (np.zeros(len(joints)) if joint_support is None else joint_support.mean(axis=1)) if confidence is None else np.clip(np.asarray(confidence, dtype=float), 0, 1)
    all_angles = {s: frame_angles(joints, s) for s in ("left", "right")}
    if exercise == "squat":
        findings, rep_metrics = _evaluate_squat_biomechanics(
            joints, fps, report["reps"], all_angles, joint_support, tracked, support, contact_prob=contact_prob
        )
        report["exerciseFindings"] = findings
        report["squatRepMetrics"] = rep_metrics
        report["analysisEngine"] = {"version": "deep-squat-v2", "model": "gvhmr-smplx-h36m17"}
    else:
        report["exerciseFindings"] = []
        report["analysisEngine"] = {"version": "deep-base-v1", "model": "gvhmr-smplx-h36m17"}
    return report


def _evaluate_squat_biomechanics(joints, fps, reps, all_angles, joint_support, tracked, support, contact_prob=None):
    """Full-video gravity-aligned H36M-17 (+ optional GVHMR contact_prob) squat biomechanics.

    Produces structured, support-gated, translation-invariant observations aligned with
    exercise_form_reference.md and kori_feedback_lines.dart without altering legacy rule contracts.
    """
    if contact_prob is not None:
        contact_prob = np.asarray(contact_prob, dtype=float)
        if contact_prob.shape != (len(joints), 6) or not np.isfinite(contact_prob).all():
            contact_prob = None

    findings = []
    rep_metrics = []
    rep_fault_ids = {}
    rep_metric_avail = {}

    for rep in reps:
        start, end = [int(np.ceil(rep[key] * fps / 1000 - 1e-6)) for key in ("startMs", "endMs")]
        seg = joints[start:end]
        n = len(seg)
        rep_idx = rep["repIndex"]
        rep_fault_ids[rep_idx] = set()
        avail = {}

        def check_support(coco_indices):
            s = metric_support(joint_support, tracked, support, start, end, coco_indices)
            return s["assessment"] == "available", s

        pelvis = (seg[:, 1] + seg[:, 4]) / 2.0
        thorax = (seg[:, 11] + seg[:, 14]) / 2.0
        l_hip, r_hip = seg[:, 4], seg[:, 1]
        l_knee, r_knee = seg[:, 5], seg[:, 2]
        l_ankle, r_ankle = seg[:, 6], seg[:, 3]

        # Body coronal lateral axis (R_hip -> L_hip projected onto horizontal XZ plane)
        lat_vec = (l_hip - r_hip).mean(axis=0)
        lat_vec = np.array([lat_vec[0], 0.0, lat_vec[2]], dtype=float)
        lat_norm = float(np.linalg.norm(lat_vec))
        lat = lat_vec / lat_norm if lat_norm >= 0.05 else None

        lk_deg = all_angles["left"]["knee"][start:end]
        rk_deg = all_angles["right"]["knee"][start:end]
        torso_deg = all_angles[rep["side"]]["torso"][start:end]
        min_k_series = np.minimum(lk_deg, rk_deg)
        knees_finite = bool(np.isfinite(min_k_series).all())
        torso_finite = bool(np.isfinite(torso_deg).all())

        bottom_local = int(np.argmin(min_k_series)) if knees_finite else 0
        min_knee_deg = float(min_k_series[bottom_local]) if knees_finite else None
        active = (min_k_series < 135.0) if knees_finite else np.zeros(n, dtype=bool)
        if not active.any() and knees_finite:
            lo = max(0, bottom_local - 1)
            hi = min(n, bottom_local + 2)
            active[lo:hi] = True

        squat_metrics = {}

        def add_finding(fault_id, body_part, side, severity, metric_name, value, threshold, unit,
                        mask_or_idx, title, cue, conf_info):
            if isinstance(mask_or_idx, np.ndarray) and mask_or_idx.dtype == np.bool_ and mask_or_idx.any():
                idxs = np.flatnonzero(mask_or_idx)
                s_idx, e_idx = int(idxs[0]), int(idxs[-1])
                peak_idx = int(idxs[len(idxs) // 2])
            else:
                peak_idx = int(mask_or_idx)
                s_idx = max(0, peak_idx - 1)
                e_idx = min(n - 1, peak_idx + 1)
            peak_frame = start + peak_idx
            min_js = conf_info.get("minimumJointSupport")
            conf_vals = [rep["confidence"], float(support[peak_frame])]
            if min_js is not None:
                conf_vals.append(float(min_js))
            findings.append({
                "faultId": fault_id,
                "exerciseId": "squat",
                "rep": rep_idx,
                "bodyPart": body_part,
                "side": side,
                "severity": severity,
                "metric": metric_name,
                "value": rounded(value),
                "threshold": threshold,
                "unit": unit,
                "startSec": rounded((start + s_idx) / fps),
                "endSec": rounded((start + e_idx) / fps),
                "durationSec": rounded(max(1, e_idx - s_idx + 1) / fps),
                "peakSec": rounded(peak_frame / fps),
                "peakFrame": peak_frame,
                "confidence": rounded(min(conf_vals)),
                "title": title,
                "coachingCue": cue,
                "improvedInNextRep": None,
            })
            rep_fault_ids[rep_idx].add(fault_id)

        # 1. Knee Valgus (3D coronal knee-to-ankle width ratio & per-side medial collapse)
        ok_valgus, sup_valgus = check_support([11, 12, 13, 14, 15, 16])
        ok_valgus = ok_valgus and lat is not None and knees_finite
        avail["squat_knee_valgus"] = ok_valgus
        if ok_valgus:
            ankle_gaps = np.abs(np.sum((l_ankle - r_ankle) * lat, axis=1))
            base_ankle_gap = max(0.08, float(np.median(ankle_gaps)))
            knee_gaps = np.abs(np.sum((l_knee - r_knee) * lat, axis=1))
            ka_ratios = knee_gaps / base_ankle_gap
            val_l_cm = np.maximum(0.0, np.sum((l_ankle - l_knee) * lat, axis=1)) * 100.0
            val_r_cm = np.maximum(0.0, np.sum((r_knee - r_ankle) * lat, axis=1)) * 100.0
            active_idxs = np.flatnonzero(active)
            ka_min_local = int(active_idxs[int(np.argmin(ka_ratios[active_idxs]))])
            ka_min = float(ka_ratios[ka_min_local])
            val_l_max = float(val_l_cm[active_idxs].max())
            val_r_max = float(val_r_cm[active_idxs].max())
            squat_metrics["kneeAnkleRatioMin"] = rounded(ka_min)
            squat_metrics["valgusLeftCmMax"] = rounded(val_l_max)
            squat_metrics["valgusRightCmMax"] = rounded(val_r_max)
            val_mask = active & (ka_ratios < 0.78) & (np.maximum(val_l_cm, val_r_cm) >= 3.5)
            if min_knee_deg is not None and min_knee_deg < 135.0 and val_mask.any():
                if val_l_max >= 3.5 and val_r_max >= 3.5:
                    v_side = "bilateral"
                elif val_l_max >= val_r_max:
                    v_side = "left"
                else:
                    v_side = "right"
                add_finding(
                    "squat_knee_valgus", "knee", v_side, "warning", "kneeAnkleRatioMin",
                    ka_min, 0.78, "ratio", val_mask, "무릎 안쪽 모임",
                    "무릎 바깥으로 벌려! 발끝 방향으로 밀며 내려갔다 올라와 봐.", sup_valgus,
                )

        # 2. Heel Lift (world Y ankle rise vs rep-start + GVHMR foot contact probability)
        ok_hl_l, sup_hl_l = check_support([15])
        ok_hl_r, sup_hl_r = check_support([16])
        avail["squat_heel_rise"] = (ok_hl_l or ok_hl_r) and knees_finite
        if (ok_hl_l or ok_hl_r) and knees_finite:
            base_n = min(3, n)
            hl_l_series = (l_ankle[:, 1] - float(np.median(l_ankle[:base_n, 1]))) * 100.0
            hl_r_series = (r_ankle[:, 1] - float(np.median(r_ankle[:base_n, 1]))) * 100.0
            hl_l_max = float(hl_l_series[active].max()) if ok_hl_l else 0.0
            hl_r_max = float(hl_r_series[active].max()) if ok_hl_r else 0.0
            squat_metrics["heelRiseLeftCmMax"] = rounded(max(0.0, hl_l_max)) if ok_hl_l else None
            squat_metrics["heelRiseRightCmMax"] = rounded(max(0.0, hl_r_max)) if ok_hl_r else None
            c_l = float(contact_prob[start:end, 1][active].min()) if contact_prob is not None else None
            c_r = float(contact_prob[start:end, 3][active].min()) if contact_prob is not None else None
            if c_l is not None:
                squat_metrics["leftFootContactMin"] = rounded(c_l)
                squat_metrics["rightFootContactMin"] = rounded(c_r)
            l_hit = ok_hl_l and (hl_l_max >= 3.8) and (c_l is None or c_l < 0.65 or hl_l_max >= 5.5)
            r_hit = ok_hl_r and (hl_r_max >= 3.8) and (c_r is None or c_r < 0.65 or hl_r_max >= 5.5)
            if min_knee_deg is not None and min_knee_deg < 135.0 and (l_hit or r_hit):
                if l_hit and r_hit:
                    h_side, h_val, h_sup = "bilateral", max(hl_l_max, hl_r_max), sup_hl_l
                    h_mask = active & ((hl_l_series >= 3.8) | (hl_r_series >= 3.8))
                elif l_hit:
                    h_side, h_val, h_sup = "left", hl_l_max, sup_hl_l
                    h_mask = active & (hl_l_series >= 3.8)
                else:
                    h_side, h_val, h_sup = "right", hl_r_max, sup_hl_r
                    h_mask = active & (hl_r_series >= 3.8)
                add_finding(
                    "squat_heel_rise", "ankle", h_side, "warning", "heelRiseCmMax",
                    h_val, 3.8, "cm", h_mask, "뒤꿈치 들림",
                    "뒤꿈치가 살짝 들렸어. 발 전체로 바닥을 꾹 눌러 줘!", h_sup,
                )

        # 3. Lateral Hip Shift (relative to mid-ankle along coronal axis minus standing offset)
        ok_shift, sup_shift = check_support([11, 12, 15, 16])
        ok_shift = ok_shift and lat is not None and knees_finite
        avail["squat_hip_shift"] = ok_shift
        if ok_shift:
            mid_ankle = 0.5 * (l_ankle + r_ankle)
            shift_series = np.sum((pelvis - mid_ankle) * lat, axis=1) * 100.0
            base_shift = float(np.median(shift_series[:min(3, n)]))
            delta_shift = shift_series - base_shift
            deep_mask = (min_k_series < 130.0)
            eval_mask = deep_mask if deep_mask.any() else active
            eval_idxs = np.flatnonzero(eval_mask)
            peak_local = int(eval_idxs[int(np.argmax(np.abs(delta_shift[eval_idxs])))])
            peak_shift = float(delta_shift[peak_local])
            squat_metrics["hipShiftCmMax"] = rounded(abs(peak_shift))
            shift_mask = eval_mask & (np.abs(delta_shift) >= 8.5)
            if min_knee_deg is not None and min_knee_deg < 130.0 and shift_mask.any():
                s_side = "left" if peak_shift > 0 else "right"
                add_finding(
                    "squat_hip_shift", "hip", s_side, "warning", "hipShiftCmMax",
                    abs(peak_shift), 8.5, "cm", shift_mask, "골반 좌우 쏠림",
                    "골반이 한쪽으로 쏠렸어. 양발 중앙으로 무게를 맞춰 봐!", sup_shift,
                )

        # 4. Hips-First / Good-Morning Ascent (early ascent after bottom)
        ok_trunk, sup_trunk = check_support(TRUNK_JOINTS)
        ok_hf = ok_trunk and knees_finite and torso_finite
        avail["squat_hips_first"] = ok_hf
        if ok_hf and min_knee_deg is not None and min_knee_deg < 115.0:
            win_end = min(n, bottom_local + max(4, int(round(fps * 0.27))))
            if win_end > bottom_local + 1:
                hip_rise = (pelvis[bottom_local:win_end, 1] - pelvis[bottom_local, 1]) * 100.0
                sh_rise = (thorax[bottom_local:win_end, 1] - thorax[bottom_local, 1]) * 100.0
                t_jump = torso_deg[bottom_local:win_end] - torso_deg[bottom_local]
                hf_cond = (hip_rise >= 4.0) & ((hip_rise - sh_rise) >= 3.5) & (t_jump >= 10.0)
                squat_metrics["earlyAscentTorsoJumpDeg"] = rounded(float(t_jump.max()))
                if hf_cond.any():
                    hit_offset = int(np.flatnonzero(hf_cond)[0])
                    add_finding(
                        "squat_hips_first", "hip", "center", "warning", "earlyAscentTorsoJumpDeg",
                        float(t_jump[hit_offset]), 10.0, "deg", bottom_local + hit_offset,
                        "엉덩이 먼저 올라옴", "엉덩이만 먼저 올라와! 가슴이랑 골반을 같이 올려 줘!", sup_trunk,
                    )

        # 5. Excessive Forward Torso Lean
        avail["squat_excessive_lean"] = ok_trunk and torso_finite and knees_finite
        if ok_trunk and torso_finite and knees_finite:
            torso_max_local = int(np.argmax(torso_deg))
            torso_max = float(torso_deg[torso_max_local])
            squat_metrics["torsoMaxDeg"] = rounded(torso_max)
            lean_mask = torso_deg > 58.0
            if min_knee_deg is not None and min_knee_deg < 130.0 and lean_mask.any():
                add_finding(
                    "squat_excessive_lean", "torso", "center", "warning", "torsoMaxDeg",
                    torso_max, 58.0, "deg", lean_mask, "상체 과도한 숙임",
                    "상체가 너무 앞으로 숙여졌어! 가슴을 살짝 세우고 발 중앙에 중심을 둬.", sup_trunk,
                )

        # 6. Fast Descent / Divebomb
        ecc = rep["tempoSeconds"]["eccentric"]
        ok_tempo = rep["metricValidity"]["tempoSeconds"]["assessment"] == "available" and finite_number(ecc)
        avail["squat_fast_descent"] = ok_tempo
        if ok_tempo and min_knee_deg is not None and min_knee_deg < 130.0:
            if 0.05 < float(ecc) < 0.50:
                add_finding(
                    "squat_fast_descent", "tempo", "center", "info", "eccentricSeconds",
                    float(ecc), 0.50, "s", bottom_local, "너무 빠른 하강",
                    "조금만 천천히 내려가 봐! 1초 이상 제어하면서 앉으면 훨씬 안정적이야.",
                    rep["metricValidity"]["tempoSeconds"],
                )

        # 7. Above Parallel Depth (hip height above knee height at bottom)
        ok_depth, sup_depth = check_support([11, 12, 13, 14])
        ok_depth = ok_depth and knees_finite
        avail["squat_above_parallel"] = ok_depth
        if ok_depth and min_knee_deg is not None:
            mid_knee_y = 0.5 * (l_knee[bottom_local, 1] + r_knee[bottom_local, 1])
            hip_minus_knee_cm = float((pelvis[bottom_local, 1] - mid_knee_y) * 100.0)
            squat_metrics["hipMinusKneeBottomCm"] = rounded(hip_minus_knee_cm)
            if hip_minus_knee_cm > 5.0 and min_knee_deg > 102.0:
                add_finding(
                    "squat_above_parallel", "knee", "center", "warning", "hipMinusKneeBottomCm",
                    hip_minus_knee_cm, 5.0, "cm", bottom_local, "허벅지 수평 미달",
                    "허벅지가 바닥과 수평이 될 때까지 조금만 더 깊게 앉아 봐!", sup_depth,
                )

        rep_metrics.append({"repIndex": rep_idx, **squat_metrics})
        rep_metric_avail[rep_idx] = avail

    # Track next-rep improvement for personalized coaching history
    for f in findings:
        next_rep = f["rep"] + 1
        fid = f["faultId"]
        if next_rep in rep_metric_avail and rep_metric_avail[next_rep].get(fid):
            f["improvedInNextRep"] = fid not in rep_fault_ids[next_rep]

    return findings, rep_metrics


def metrics(joints, fps, manifest, confidence=None, joint_confidence=None, tracked_mask=None):
    """world(y 위), 미터. confidence는 프레임별 2D 검출 지지도로 정확도 확률이 아니다."""
    joints = np.asarray(joints, dtype=float)
    if (joints.ndim != 3 or joints.shape[1:] != (17, 3) or not np.isfinite(joints).all()
            or not np.isfinite(fps) or fps <= 0):
        raise Rejected(422, "invalid_skeleton")
    joint_support = None if joint_confidence is None else np.asarray(joint_confidence, dtype=float)
    if joint_support is not None:
        if joint_support.shape != (len(joints), 17) or not np.isfinite(joint_support).all():
            raise Rejected(422, "invalid_joint_confidence")
        joint_support = np.clip(joint_support, 0, 1)
    tracked = None if tracked_mask is None else np.asarray(tracked_mask)
    if tracked is not None and (tracked.shape != (len(joints),) or tracked.dtype != np.bool_):
        raise Rejected(422, "invalid_tracking_mask")
    support = (np.zeros(len(joints)) if joint_support is None else joint_support.mean(axis=1)) if confidence is None else np.asarray(confidence, dtype=float)
    if support.shape != (len(joints),) or not np.isfinite(support).all():
        raise Rejected(422, "invalid_confidence")
    support = np.clip(support, 0, 1)
    exercise = manifest["exerciseId"]
    primary = {"squat": "knee", "deadlift": "hip"}.get(exercise, "elbow")
    all_angles = {s: frame_angles(joints, s) for s in ("left", "right")}
    if not any(np.isfinite(values).any() for side in all_angles.values() for values in side.values()):
        raise Rejected(422, "invalid_skeleton")
    reps = []
    for rep in manifest["reps"]:
        start, end = [int(np.ceil(rep[key] * fps / 1000 - 1e-6)) for key in ("startMs", "endMs")]
        if start < 0 or end > len(joints) or end - start < 3:
            raise Rejected(422, "rep_out_of_video")
        angles = {k: v[start:end] for k, v in all_angles[rep["side"]].items()}
        signal = angles[primary]
        valid_angles = {key: bool(np.isfinite(value).all()) for key, value in angles.items()}
        primary_valid = valid_angles[primary]
        low = high = top = bottom = turn = None
        before = pause = after = total = None
        if primary_valid:
            low, high = int(np.argmin(signal)), int(np.argmax(signal))
            # 로우는 팔꿈치를 굽힌 때가 위, 데드리프트는 고관절을 편 때가 위다.
            top, bottom = (low, high) if exercise == "barbell-row" else (high, low)
            turn = high if exercise == "deadlift" else low
            distance = np.abs(signal - signal[turn])
            left = right = turn
            while left > 0 and distance[left - 1] <= 3:
                left -= 1
            while right + 1 < len(signal) and distance[right + 1] <= 3:
                right += 1
            before, pause = left / fps, (right - left) / fps
            total = (rep["endMs"] - rep["startMs"]) / 1000
            after = max(0, total - before - pause)
        concentric_first = exercise in ("barbell-row", "deadlift")
        symmetry = {key: np.abs(all_angles["left"][key][start:end] - all_angles["right"][key][start:end])
                    for key in ("knee", "hip", "elbow", "shoulder")}
        symmetry_valid = {key: bool(np.isfinite(value).all()) for key, value in symmetry.items()}
        # 몸통 이동을 뺀 손목 경로. 바벨 자체를 검출한 좌표로 해석하지 않는다.
        segment = joints[start:end]
        pelvis = (segment[:, 1] + segment[:, 4]) / 2
        wrists = segment[:, [13, 16]] - pelvis[:, None]
        mid = wrists.mean(axis=1)
        relative = mid - mid[0]
        trunk = ((segment[:, 11] + segment[:, 14]) / 2 - pelvis)
        hand_valid = all(np.isfinite(all_angles[side]["elbow"][start:end]).all() for side in all_angles)
        samples = np.unique(np.linspace(0, end - start - 1, min(90, end - start)).astype(int))
        summary = {key: {"min": rounded(whole_value(v, np.min)), "max": rounded(whole_value(v, np.max)),
                         "rom": rounded(whole_value(v, np.ptp)),
                         "top": rounded(v[top]) if valid_angles[key] and top is not None else None,
                         "bottom": rounded(v[bottom]) if valid_angles[key] and bottom is not None else None}
                   for key, v in angles.items()}
        validity = rep_metric_support(joint_support, tracked, support, start, end, rep["side"], primary)
        geometry = dict(valid_angles, depthAngleDeg=primary_valid, romDeg=primary_valid, tempoSeconds=primary_valid,
                        handPath=hand_valid, trunkStdDeg=valid_angles["torso"], symmetryMaxDeg=symmetry_valid[primary])
        validity = {key: geometry_support(value, geometry.get(key, True)) for key, value in validity.items()}
        if not primary_valid:
            # Other angles may remain usable, but their primary-selected phases do not.
            validity["phase"] = {**validity[primary], "reasons": list(validity[primary]["reasons"])}
        frame_of = lambda index: start + index if index is not None else None
        reps.append({**rep, "primaryJoint": primary, "anglesDeg": summary,
                     "metricValidity": validity,
                     "topFrame": frame_of(top), "bottomFrame": frame_of(bottom),
                     "topTime": rounded(frame_of(top) / fps) if top is not None else None,
                     "bottomTime": rounded(frame_of(bottom) / fps) if bottom is not None else None,
                     "depthAngleDeg": rounded(whole_value(signal, np.min)), "romDeg": rounded(whole_value(signal, np.ptp)),
                     "depthMeters": rounded(np.ptp(pelvis[:, 1])),
                     "tempoSeconds": {"eccentric": rounded(after if concentric_first else before),
                                      "pause": rounded(pause), "concentric": rounded(before if concentric_first else after),
                                      "total": rounded(total)},
                     "tempoOrder": "concentric_pause_eccentric" if concentric_first else "eccentric_pause_concentric",
                     "handPath": {"source": "wrist_midpoint_pelvis_relative", "unit": "m",
                                  "length": rounded(np.linalg.norm(np.diff(mid, axis=0), axis=1).sum()) if hand_valid else None,
                                  "horizontalExcursion": rounded(np.linalg.norm(relative[:, [0, 2]], axis=1).max()) if hand_valid else None,
                                  "verticalRange": rounded(np.ptp(mid[:, 1])) if hand_valid else None,
                                  "samples": [{"t": rounded((start + int(i)) / fps),
                                               "left": np.round(wrists[i, 0], 4).tolist(),
                                               "right": np.round(wrists[i, 1], 4).tolist()} for i in samples] if hand_valid else []},
                     "symmetryDeg": {k: {"mean": rounded(whole_value(v, np.mean)), "max": rounded(whole_value(v, np.max))} for k, v in symmetry.items()},
                     "trunkStability": {"stdDeg": rounded(whole_value(angles["torso"], np.std)),
                                        "rangeDeg": rounded(whole_value(angles["torso"], np.ptp)),
                                        "swayMeters": rounded(np.linalg.norm(trunk[:, [0, 2]] - trunk[0, [0, 2]], axis=1).max()) if valid_angles["torso"] else None},
                     "confidence": rounded(support[start:end].mean()),
                     "_evidence": {"depthDriftDeg": frame_of(low), "romDropDeg": frame_of(low),
                                   "tempoDriftRatio": frame_of(turn),
                                   "symmetryMaxDeg": start + int(np.argmax(symmetry[primary])) if symmetry_valid[primary] else None,
                                   "trunkStdDeg": start + int(np.argmax(np.abs(angles["torso"] - np.median(angles["torso"])))) if valid_angles["torso"] else None}})
    if not reps:
        raise Rejected(422, "invalid_reps")
    if not any(finite_number(a["min"]) for r in reps for a in r["anglesDeg"].values()):
        raise Rejected(422, "invalid_skeleton")
    baseline = {key: whole_value([r[key] for r in reps[:3]], np.median) for key in ("romDeg", "depthAngleDeg")}
    base_tempo = whole_value([r["tempoSeconds"]["total"] for r in reps[:3]], np.median)
    rules, source, unassessed_catalog = load_rule_catalog()
    faults = []
    drift_sources = {"depthDriftDeg": "depthAngleDeg", "romDropDeg": "romDeg", "tempoDriftRatio": "tempoSeconds"}
    baseline_supported = {metric: all(r["metricValidity"][source]["assessment"] == "available" for r in reps[:3])
                          for metric, source in drift_sources.items()}
    baseline_geometry = {"depthDriftDeg": finite_number(baseline["depthAngleDeg"]),
                         "romDropDeg": finite_number(baseline["romDeg"]), "tempoDriftRatio": finite_number(base_tempo)}
    for i, rep in enumerate(reps):
        drift = {"depthDriftDeg": difference(rep["depthAngleDeg"], baseline["depthAngleDeg"]),
                 "romDropDeg": difference(baseline["romDeg"], rep["romDeg"]),
                 "tempoDriftRatio": rounded(rep["tempoSeconds"]["total"] / base_tempo - 1)
                     if finite_number(rep["tempoSeconds"]["total"]) and finite_number(base_tempo) and base_tempo > 0 else None}
        for metric, metric_source in drift_sources.items():
            original = rep["metricValidity"][metric_source]
            reasons = list(original["reasons"])
            if i < 3:
                reasons.append("requires_baseline_reps")
            elif not baseline_supported[metric]:
                reasons.append("low_baseline_support")
                if not baseline_geometry[metric]:
                    reasons.append("invalid_baseline_geometry")
            observed_minima = [original["minimumJointSupport"]] + [r["metricValidity"][metric_source]["minimumJointSupport"] for r in reps[:3]]
            minimum = min(observed_minima) if all(v is not None for v in observed_minima) else None
            rep["metricValidity"][metric] = {**original, "assessment": "withheld" if reasons else "available", "reasons": reasons,
                                             "minimumJointSupport": minimum}
        rep["fatigueDrift"] = {**drift, "comparable": all(rep["metricValidity"][k]["assessment"] == "available" for k in drift)}
        values = {**drift, "symmetryMaxDeg": rep["symmetryDeg"][primary]["max"],
                  "trunkStdDeg": rep["trunkStability"]["stdDeg"]}
        rep["validity"] = {"confidenceSource": "missing" if confidence is None and joint_support is None else "2d_detection_support",
                           "detectionSupport": "insufficient" if rep["confidence"] < .35 else "available",
                           "reasons": (["missing_detection_support"] if confidence is None and joint_support is None else
                                       ["low_detection_support"] if rep["confidence"] < .35 else [])}
        if i >= 3 and not all(baseline_supported.values()):
            rep["validity"]["reasons"].append("low_baseline_support")
        if any("invalid_geometry" in v["reasons"] for v in rep["metricValidity"].values()):
            rep["validity"]["reasons"].append("invalid_geometry")
        if i >= 3 and not all(baseline_geometry.values()):
            rep["validity"]["reasons"].append("invalid_baseline_geometry")
        if joint_support is None:
            rep["validity"]["reasons"].append("joint_support_missing")
        if tracked is None:
            rep["validity"]["reasons"].append("tracking_mask_missing")
        elif not tracked[int(np.ceil(rep["startMs"] * fps / 1000 - 1e-6)):int(np.ceil(rep["endMs"] * fps / 1000 - 1e-6))].all():
            rep["validity"]["reasons"].append("tracking_interpolated")
        evaluated, findings, rep_faults = set(), set(), []
        evidence = rep.pop("_evidence")
        for rule in rules:
            metric = rule["metric"]
            if rule["exercise_id"] not in (exercise, "*") or metric not in values:
                continue
            if (rep["metricValidity"][metric]["assessment"] != "available"
                    or not finite_number(values[metric]) or evidence[metric] is None):
                continue
            device_key = rule["device_key"]
            # No native metric contract (definition/window/baseline/threshold)
            # is present in the input. Alias equality alone is not comparison.
            threshold = float(rule["threshold"])
            if values[metric] <= threshold:
                continue
            if device_key:
                findings.add(device_key)
            frame = evidence[metric]
            fault = {"key": rule["fault_id"], "deviceKey": device_key or None, "rep": rep["repIndex"],
                     "severity": rule["severity"], "title": rule["title_ko"], "body": rule["body_ko"],
                     "metric": metric, "value": values[metric], "threshold": threshold,
                     "confidence": rounded(min(rep["confidence"], support[frame], rep["metricValidity"][metric]["minimumJointSupport"])),
                     "evidence": [{"frame": frame, "t": rounded(frame / fps), "view": "overlay"}]}
            faults.append(fault)
            rep_faults.append(fault)
        device = set(rep["onDeviceWarnings"])
        rep.update(serverWarnings=sorted(findings), evaluatedKeys=sorted(evaluated), faults=rep_faults,
                   comparison=("not_comparable" if not evaluated else
                               "agree" if device.intersection(evaluated) == findings else "different"),
                   unassessedDeviceWarnings=sorted(device - evaluated))
    summary = {"title": "총평", "body": (f"{len(reps)}회 움직임을 살펴봤어. 표시한 구간부터 같이 확인해 보자!" if faults
                                                else f"{len(reps)}회 기록했어! 반복마다 깊이와 리듬을 비교해 봐."),
               "severity": "warning" if faults else "info", "repCount": len(reps), "faultCount": len(faults)}
    timeline = [{"t": 0, "title": summary["title"], "body": summary["body"], "severity": summary["severity"], "rep": None}]
    for rep in reps:
        tempo = rep["tempoSeconds"]
        if "invalid_geometry" in rep["validity"]["reasons"] and any(
                rep["metricValidity"][k]["assessment"] == "withheld" for k in ("romDeg", "tempoSeconds")):
            body = "관절값을 계산할 수 없는 구간이 있어 해당 측정은 보류했어. 다른 항목은 각각 확인해 줘."
        elif any(rep["metricValidity"][k]["assessment"] == "withheld" for k in ("romDeg", "tempoSeconds")):
            body = "필요한 관절이나 추적 지지도가 부족해 자세 판정을 보류했어. 상세 각도와 시간은 참고용 추정값이야."
        else:
            body = (f"추정 가동 범위 {rep['romDeg']:.0f}°야. 늘림 {tempo['eccentric']:.1f}초 · 멈춤 {tempo['pause']:.1f}초 · 수축 {tempo['concentric']:.1f}초로 추정했어.")
            if "invalid_baseline_geometry" in rep["validity"]["reasons"]:
                body += " 처음 3회의 관절값을 계산할 수 없어 반복 간 변화 판정은 보류했어."
            elif "low_baseline_support" in rep["validity"]["reasons"]:
                body += " 처음 3회의 검출 지지도가 부족해 반복 간 변화 판정은 보류했어."
        timeline.append({"t": rep["startMs"] / 1000, "title": f"{rep['repIndex']}회 · 움직임 살펴보기",
                         "body": body,
                         "severity": "info", "rep": rep["repIndex"]})
    timeline += [{"t": f["evidence"][0]["t"], "title": f["title"], "body": f["body"], "severity": f["severity"], "rep": f["rep"]} for f in faults]
    timeline[1:] = sorted(timeline[1:], key=lambda item: item["t"])
    return {"schemaVersion": 1, "exerciseId": exercise, "fps": fps, "summary": summary, "reps": reps,
            "timeline": timeline, "faults": faults, "unassessedCatalog": unassessed_catalog,
            "assessmentEvidence": assessment_evidence(reps, exercise, fps),
            "catalogMeasurements": catalog_measurements(reps, exercise, source),
            "consistency": {"baselineReps": min(3, len(reps)), "romStdDeg": rounded(whole_value([r["romDeg"] for r in reps], np.std)),
                            "tempoCv": rounded(whole_value([r["tempoSeconds"]["total"] for r in reps], np.std) / base_tempo)
                                if finite_number(base_tempo) and base_tempo > 0 and all(finite_number(r["tempoSeconds"]["total"]) for r in reps) else None},
            "rules": {"source": source, "placeholder": source == RULE_PATH.name},
            "notes": ["최대 60초 영상에 온전히 담긴 반복만 살펴봤어.",
                      "3D 추정값이야. 손목 경로는 바벨 위치와 다를 수 있어.",
                      "신뢰도는 2D 검출 지지도야. 자세 판정이 맞을 확률은 아니야.",
                      "회색 골격은 관절이나 추적 지지도가 부족한 부분이야. 지표마다 판정 가능 여부가 달라.",
                      "처음 3회와 비교한 변화야. 피로의 원인을 확정하진 않아."] +
                     (["코칭 카탈로그의 지표·변형 조건이 아직 연결되지 않아 해당 판정은 보류했어."] if unassessed_catalog else []) +
                     (["계산할 수 없는 관절 구간이 있어 해당 측정값은 보류했어. 보류한 항목은 정상이나 이상으로 확정하지 않았어."]
                      if any("invalid_geometry" in r["validity"]["reasons"] for r in reps) else [])}
