"""Aggregate the judgement-accuracy runs (prereg docs/results/judge_accuracy_20261120_prereg.md) into JSON + CSV.

  analyze.py FIT3D_ROOT EX3D_ROOT LABELS_CSV OUT_PREFIX
Writes OUT_PREFIX.json (all tables) and OUT_PREFIX_rules.csv (per-rule rows). Numbers only, no frames.
"""
import csv, glob, json, math, os, sys
from collections import defaultdict

QUIET = {'squat_no_lockout', 'squat_knee_valgus', 'pushup_no_lockout', 'pushup_hip_pike', 'pushup_shallow', 'pushup_head_up'}
NO_LINES = {'bench_hips_up', 'bench_shallow', 'bench_no_lockout', 'deadlift_hips_first', 'deadlift_no_lockout', 'deadlift_lean_back'}
WITHHELD = {'relaxed': {'pushup_hand_position', 'row_short_pull', 'row_standing_up'}}
NON_POSTURE = {'setup_side_view', 'praise_fixed', 'praise_good', 'setup_full_body', 'tracking_lost'}
RULES = {
    'squat': ['squat_hips_first', 'squat_knee_valgus', 'squat_shallow', 'squat_heel_rise', 'squat_no_lockout',
              'squat_lean_drift', 'squat_depth_fade'],
    'pushup': ['pushup_hip_sag', 'pushup_hip_pike', 'pushup_shallow', 'pushup_no_lockout', 'pushup_head_drop',
               'pushup_head_up', 'pushup_hand_position', 'pushup_depth_fade'],
    'row': ['row_torso_swing', 'row_standing_up', 'row_short_pull', 'row_shrug', 'row_head_up'],
    'deadlift': ['deadlift_hips_first', 'deadlift_no_lockout', 'deadlift_lean_back'],
}
SETUP = 'setup_side_view'
LABEL_MAP = {
    'sq2_valgus': 'squat_knee_valgus', 'sq2_hips_first': 'squat_hips_first', 'sq2_depth': 'squat_shallow',
    'sq2_lockout': 'squat_no_lockout', 'sq2_weight_forward': 'squat_heel_rise', 'sq2_torso_lean': 'squat_lean_drift',
    'pu2_hip_sag': 'pushup_hip_sag', 'pu2_hip_pike': 'pushup_hip_pike', 'pu2_depth': 'pushup_shallow',
    'pu2_lockout': 'pushup_no_lockout', 'pu2_head_drop': 'pushup_head_drop', 'pu2_head_up': 'pushup_head_up',
    'pu2_hand': 'pushup_hand_position', 'row2_torso_hold': 'row_torso_swing', 'row2_torso_angle': 'row_standing_up',
    'row2_pull_height': 'row_short_pull', 'row2_head': 'row_head_up', 'row2_shrug': 'row_shrug',
}
METRIC = {  # fault key -> 3D metric shown next to detection
    'squat_knee_valgus': 'knee_ankle_gap_ratio_min', 'squat_shallow': 'knee_min', 'squat_hips_first': 'hips_first_torso_rise',
    'squat_no_lockout': 'knee_max', 'pushup_hip_sag': 'hip_dev_max', 'pushup_hip_pike': 'hip_dev_min',
    'pushup_shallow': 'elbow_min', 'pushup_no_lockout': 'elbow_max', 'pushup_head_drop': 'head_dev_change_max',
    'pushup_head_up': 'head_dev_change_min', 'row_torso_swing': 'torso_range', 'row_standing_up': 'torso_mean',
    'row_short_pull': 'elbow_behind_max', 'row_head_up': 'head_dev_change_min',
}


def delivered(key, mode='standard'):
    return key not in QUIET and key not in NO_LINES and key not in WITHHELD.get(mode, set()) and key not in NON_POSTURE


def app_ex(ex):
    return {'barbell_row': 'row', 'pushup': 'pushup', 'squat': 'squat', 'deadlift': 'deadlift'}[ex]


def load(path):
    if not os.path.exists(path): return None
    j = json.load(open(path))
    reps = []
    for r in j['reps']:
        ev = r.get('delivery_decision_evidence') or {}
        assessed = ev.get('selected_delivery_assessed_keys')
        reps.append({'i': r['rep_index'], 'sf': r['start_frame'], 'ef': r['end_frame'],
                     't0': r.get('start_time'), 't1': r.get('end_time'), 'w': set(r['warnings']),
                     'a': set(assessed) if assessed is not None else None, 'src': r['form_source'],
                     'm3': r.get('metrics_3d') or {}})
    return {'reps': reps, 'count': j['session']['rep_count'], 'ex': app_ex(j['exercise'])}


def kappa(tp, fp, fn, tn):
    n = tp + fp + fn + tn
    if n == 0: return None
    po = (tp + tn) / n
    pe = ((tp + fp) * (tp + fn) + (fn + tn) * (fp + tn)) / n / n
    return None if abs(1 - pe) < 1e-12 else (po - pe) / (1 - pe)


def wilson(k, n, z=1.96):
    if not n: return None
    p = k / n; d = 1 + z * z / n; c = (p + z * z / (2 * n)) / d
    h = z * math.sqrt(p * (1 - p) / n + z * z / (4 * n * n)) / d
    return [round(max(0, c - h), 3), round(min(1, c + h), 3)]


def match_truth(reps, ann, fps_src=50):
    """truth rep k -> app rep with max time overlap >= 50 % of the shorter interval."""
    out = {}
    for k, (a, b) in enumerate(zip(ann, ann[1:])):
        ta, tb = a / fps_src, b / fps_src
        best, bo = None, 0
        for r in reps:
            if r['t0'] is None: continue
            ov = min(tb, r['t1']) - max(ta, r['t0'])
            short = min(tb - ta, r['t1'] - r['t0'])
            if short > 0 and ov / short >= 0.5 and ov > bo: best, bo = r, ov
        if best: out[k] = best
    return out


def agree(pairs, key):
    """pairs: [(ref rep, test rep)] -> agreement of `key` on reps both assessed."""
    tp = fp = fn = tn = 0
    for ref, test in pairs:
        if ref['a'] is None or test['a'] is None or key not in ref['a'] or key not in test['a']: continue
        r, t = key in ref['w'], key in test['w']
        tp += r and t; fp += t and not r; fn += r and not t; tn += not r and not t
    n = tp + fp + fn + tn
    k = kappa(tp, fp, fn, tn)
    return {'n': n, 'ref_fire': tp + fn, 'test_fire': tp + fp, 'agree': round((tp + tn) / n, 3) if n else None,
            'kappa': round(k, 3) if k is not None else None,
            'precision': round(tp / (tp + fp), 3) if tp + fp else None, 'recall': round(tp / (tp + fn), 3) if tp + fn else None,
            'tp': tp, 'fp': fp, 'fn': fn, 'tn': tn}


def fit3d(root):
    idx = json.load(open(f'{root}/index.json'))
    res = {'clips': len(idx), 'views': sorted(m['view_deg'] for m in idx.values())}
    runs = {}
    for d in glob.glob(f'{root}/[PHG]_*/'):
        tag = os.path.basename(d.rstrip('/'))
        runs[tag] = {}
        for n, m in idx.items():
            ex = {'squat': 'squat', 'pushup': 'pushup', 'row': 'barbell_row', 'deadlift': 'deadlift'}[m['app_exercise']]
            r = load(f'{d}/{n}_{ex}_mhalpe26.json')
            if r: runs[tag][n] = r
    res['runs'] = {t: len(v) for t, v in runs.items()}
    groups = defaultdict(list)
    for n, m in idx.items(): groups[m['exercise']].append(n)
    # rep counting
    rc = {}
    for tag in ('P_on', 'G_on'):
        for ex, names in groups.items():
            rows = [(runs[tag][n]['count'], idx[n]['truth_reps'], len(match_truth(runs[tag][n]['reps'], idx[n]['rep_ann'])))
                    for n in names if n in runs.get(tag, {})]
            if not rows: continue
            rc[f'{tag}/{ex}'] = {'clips': len(rows), 'exact': sum(c == t for c, t, _ in rows),
                                 'mae': round(sum(abs(c - t) for c, t, _ in rows) / len(rows), 2),
                                 'counted': sum(c for c, _, _ in rows), 'truth': sum(t for _, t, _ in rows),
                                 'truth_matched': sum(mm for _, _, mm in rows)}
    res['rep_count'] = rc
    # A1 (P vs H, same reps) and A2 (P vs G, truth-matched), per gate
    A = {}; A1_unpaired = {}
    for gate in ('on', 'side', 'front'):
        for ex, names in groups.items():
            keys = RULES[idx[names[0]]['app_exercise']] + [SETUP]
            p1, p2 = [], []
            for n in names:
                P, H, G = (runs.get(f'{x}_{gate}', {}).get(n) for x in 'PHG')
                if P and H:  # same 2D -> same reps; pair only reps with identical frames (CSV rounding can differ)
                    hk = {(r['sf'], r['ef']): r for r in H['reps']}
                    same = [(hk[(r['sf'], r['ef'])], r) for r in P['reps'] if (r['sf'], r['ef']) in hk]
                    p1 += same; A1_unpaired[f'{gate}/{ex}'] = A1_unpaired.get(f'{gate}/{ex}', 0) + len(P['reps']) - len(same)
                if P and G:
                    mp, mg = match_truth(P['reps'], idx[n]['rep_ann']), match_truth(G['reps'], idx[n]['rep_ann'])
                    p2 += [(mg[k], mp[k]) for k in mp if k in mg]
            for key in keys:
                A[f'A1/{gate}/{ex}/{key}'] = agree(p1, key)
                A[f'A2/{gate}/{ex}/{key}'] = agree(p2, key)
            A[f'A1/{gate}/{ex}/_pairs'] = len(p1); A[f'A2/{gate}/{ex}/_pairs'] = len(p2)
    res['A'] = A; res['A1_unpaired_P_reps'] = A1_unpaired
    # B: Fit3D per-rule fire rate per rep (assessed reps), runs P/H/G x gates x modes
    Bt = {}
    for tag, rr in runs.items():
        for ex, names in groups.items():
            reps = [r for n in names if n in rr for r in rr[n]['reps']]
            if not reps: continue
            for key in RULES[idx[names[0]]['app_exercise']] + [SETUP]:
                ass = [r for r in reps if r['a'] is not None and key in r['a']]
                f = sum(key in r['w'] for r in ass)
                Bt[f'{tag}/{ex}/{key}'] = {'assessed': len(ass), 'fired': f, 'reps': len(reps),
                                          'rate': round(f / len(ass), 3) if ass else None}
    res['B'] = Bt
    res['_runs'] = runs
    res['_groups'] = groups
    return res


def rep_any(reps, mode, all_keys=False):
    k = 0
    for r in reps:
        fired = [w for w in r['w'] if w not in NON_POSTURE and (all_keys or delivered(w, mode))]
        k += bool(fired)
    return k


def ex3d(root):
    runs = {}
    for mode in ('strict', 'standard', 'relaxed', 'video'):
        for f in glob.glob(f'{root}/P_{mode}/*/*_mhalpe26.json'):
            seq = os.path.basename(os.path.dirname(f)); cam = os.path.basename(f).split('_')[0]
            r = load(f)
            if r: runs.setdefault(mode, {})[(seq, cam)] = r
    return runs


def main():
    froot, eroot, labels, outp = sys.argv[1:5]
    F = fit3d(froot)
    E = ex3d(eroot)
    out = {k: v for k, v in F.items() if not k.startswith('_')}
    runs, groups = F['_runs'], F['_groups']
    # E: discrimination per exercise x mode (P CSV runs for both sets)
    disc = {}
    for mode in ('strict', 'standard', 'relaxed'):
        for ex, names in groups.items():
            reps = [r for n in names if n in runs.get(f'P_{mode}', {}) for r in runs[f'P_{mode}'][n]['reps']]
            disc[f'fit3d/{mode}/{ex}'] = {'reps': len(reps), 'any_delivered': rep_any(reps, mode), 'any_judged': rep_any(reps, mode, True)}
        for app in ('squat', 'pushup', 'row'):
            reps = [r for (s, c), v in E.get(mode, {}).items() if v['ex'] == app for r in v['reps']]
            disc[f'ex3d/{mode}/{app}'] = {'reps': len(reps), 'any_delivered': rep_any(reps, mode), 'any_judged': rep_any(reps, mode, True)}
    for v in disc.values():
        for k in ('any_delivered', 'any_judged'):
            v[k + '_rate'] = round(v[k] / v['reps'], 3) if v['reps'] else None
            v[k + '_ci'] = wilson(v[k], v['reps'])
    out['E_discrimination'] = disc
    # E per rule (Ex3D)
    er = {}
    for mode in ('strict', 'standard', 'relaxed'):
        for app, keys in RULES.items():
            reps = [r for (s, c), v in E.get(mode, {}).items() if v['ex'] == app for r in v['reps']]
            if not reps: continue
            for key in keys + [SETUP]:
                ass = [r for r in reps if r['a'] is not None and key in r['a']]
                f = sum(key in r['w'] for r in ass)
                er[f'ex3d/P_{mode}/{app}/{key}'] = {'assessed': len(ass), 'fired': f, 'reps': len(reps),
                                                   'rate': round(f / len(ass), 3) if ass else None}
    out['E_rules_ex3d'] = er
    # D: AI labels vs P (video run = app path), per mapped key
    lab = defaultdict(dict)
    for r in csv.DictReader(open(labels)):
        lab[(r['set'], int(r['phys_rep']))][r['criterion']] = r
    D = defaultdict(lambda: {'bad_n': 0, 'bad_fire': 0, 'good_n': 0, 'good_fire': 0, 'not_assessed': 0})
    matched = 0
    for (seq, cam), v in E.get('video', {}).items():
        anchors = {p: int(next(iter(c.values()))['anchor_frame']) for (s, p), c in lab.items() if s == seq}
        for p, a in anchors.items():
            hit = [r for r in v['reps'] if r['sf'] <= a <= r['ef']]
            if not hit: continue
            r = hit[0]; matched += 1
            for crit, row in lab[(seq, p)].items():
                key = LABEL_MAP.get(crit)
                if not key or row['label'] == 'unsure': continue
                d = D[f'{crit}->{key}']
                if r['a'] is None or key not in r['a']: d['not_assessed'] += 1; continue
                bad = row['label'] in ('tip', 'error')
                d['bad_n' if bad else 'good_n'] += 1
                d['bad_fire' if bad else 'good_fire'] += key in r['w']
    for d in D.values():
        d['hit_rate'] = round(d['bad_fire'] / d['bad_n'], 3) if d['bad_n'] else None
        d['good_fire_rate'] = round(d['good_fire'] / d['good_n'], 3) if d['good_n'] else None
    out['D'] = dict(D); out['D_matched_cam_reps'] = matched
    out['ex3d_rep_count'] = {m: {app: sum(v['count'] for v in E.get(m, {}).values() if v['ex'] == app) for app in ('squat', 'pushup', 'row')}
                             for m in E}
    # C: fault detection
    C = {}
    croot = f'{froot}/C'
    for key in sorted(os.listdir(croot)) if os.path.isdir(croot) else []:
        idx = json.load(open(f'{croot}/{key}/index.json'))
        exj = {'squat': 'squat', 'pushup': 'pushup', 'row': 'barbell_row'}[next(iter(idx.values()))['app_exercise']]
        mags = sorted((d for d in os.listdir(f'{croot}/{key}') if d[0].isdigit() and os.path.isdir(f'{croot}/{key}/{d}')), key=float)
        base = {n: load(f'{croot}/{key}/base/{n}_{exj}_mhalpe26.json') for n in idx}
        rows = []
        for mag in ['0'] + mags:
            det = n_t = lost = cnt_change = 0; vals = []
            for n, m in idx.items():
                if mag == '0':
                    targets = json.load(open(f'{croot}/{key}/{mags[0]}/targets.json'))[n]; R = base[n]
                else:
                    targets = json.load(open(f'{croot}/{key}/{mag}/targets.json'))[n]
                    R = load(f'{croot}/{key}/{mag}/out/{n}_{exj}_mhalpe26.json')
                if not R: continue
                cnt_change += R['count'] != base[n]['count']
                mt = match_truth(R['reps'], m['rep_ann'])
                for k in targets:
                    n_t += 1
                    if k not in mt: lost += 1; continue
                    r = mt[k]
                    det += key in r['w']
                    mk = METRIC[key]
                    v = (r['m3'].get('torso_max', math.nan) - r['m3'].get('torso_min', math.nan)) if mk == 'torso_range' else r['m3'].get(mk)
                    if v is not None and not math.isnan(v): vals.append(v)
            vals.sort()
            rows.append({'mag': float(mag), 'target_reps': n_t, 'unmatched': lost, 'detected': det,
                         'rate': round(det / (n_t - lost), 3) if n_t - lost else None,
                         'metric': METRIC[key], 'metric_median': round(vals[len(vals) // 2], 3) if vals else None,
                         'clips_count_changed': cnt_change})
        first = next((r['mag'] for r in rows if r['mag'] > 0 and (r['rate'] or 0) >= 0.5), None)
        C[key] = {'rows': rows, 'min_mag_50pct': first}
    out['C'] = C
    json.dump(out, open(outp + '.json', 'w'), indent=1, ensure_ascii=False)
    with open(outp + '_rules.csv', 'w', newline='') as f:
        w = csv.writer(f); w.writerow(['table', 'key', 'n', 'ref_fire', 'test_fire', 'agree', 'kappa', 'precision', 'recall', 'assessed', 'fired', 'rate'])
        for k, v in out['A'].items():
            if isinstance(v, dict): w.writerow(['A', k, v['n'], v['ref_fire'], v['test_fire'], v['agree'], v['kappa'], v['precision'], v['recall'], '', '', ''])
        for t in ('B', 'E_rules_ex3d'):
            for k, v in out[t].items(): w.writerow([t, k, '', '', '', '', '', '', '', v['assessed'], v['fired'], v['rate']])
    print('ok')


if __name__ == '__main__':
    main()
