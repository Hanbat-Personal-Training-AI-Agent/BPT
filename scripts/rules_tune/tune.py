"""Choose the tuned thresholds, gate relaxation and kept keys on the TUNING split only (prereg sections 3–7).

  tune.py OUT.json
Reads ~/bpt-runs/rules-tune-20261120/{fit3d,ex3d}/M (app path, every key view-free, lockout window on) and fit3d/HM
(same 2D + mocap 3D), plus judge-eval P_standard (app gate state per rep) and the judge-eval fault grid (head_drop).
"""
import json, math, sys
from common import *


def parity(runs):
    """M ran with standard thresholds: the simulator must reproduce its 3D warnings exactly."""
    bad = tot = 0
    for name, r in runs.items():
        ex = ex_of_set(name[0]) if isinstance(name, tuple) else fit3d_index()[name]['app_exercise']
        for rep, q in zip(r['reps'], quantities(r['reps'])):
            if rep['w3'] is None: continue
            for key in KEYS[ex]:
                t = STANDARD[key]
                tot += 1; bad += fires(q.get(key), t) != (key in rep['w3'])
    return {'checked': tot, 'mismatch': bad}


def choose(cq, iq, step):
    """Smallest t (most detection) with correct-set fire rate <= 5 %, rounded up to `step`."""
    vals = sorted((v for v in cq if v is not None and v != -math.inf), reverse=True)
    # Amendment 1 (tuning data only, before the test run): <= 5 % of all reps AND of the reps the rule judged
    # (q defined), so rules that judge few reps (trends, baselines) cannot fire on every judged rep.
    n = min(len(cq), sum(v is not None for v in cq)); allowed = int(0.05 * n)
    t = vals[allowed] if allowed < len(vals) else (vals[-1] if vals else 0.0) - step
    t = math.ceil(t / step - 1e-9) * step
    while sum(fires(v, t) for v in cq) > 0.05 * n: t += step
    return round(t, 4)


def rate(qs, t):
    return sum(fires(v, t) for v in qs) / len(qs) if qs else None


def gate_pass(ex, key, prep):
    """App gate for this key on this rep (from the judge-eval P_standard run of the same clip, same reps)."""
    if prep is None: return None
    if ex == 'squat':
        f = prep['m'].get('front_view_fraction')
        if f is None: return None
        return (f >= 0.5) if key == 'squat_knee_valgus' else (f < 0.5)
    return prep['a'] is not None and any(k in prep['a'] for k in SIDE_KEYS[ex])


def main(out):
    idx = fit3d_index()
    M = fit3d_runs(f'{RT}/fit3d/M'); HM = fit3d_runs(f'{RT}/fit3d/HM')
    EM = ex3d_runs(f'{RT}/ex3d/M'); EP = ex3d_runs(f'{EV}/ex3d/P_standard')
    res = {'parity_fit3d_M': parity(M), 'parity_ex3d_M': parity(EM)}
    tune_f = [n for n in M if idx[n]['subject'] in TUNE_SUBJ and idx[n]['exercise'] in MAIN]
    tune_e = [k for k in EM if k[0] in TUNE_SETS]
    QF = {n: quantities(M[n]['reps']) for n in tune_f}
    QH = {n: quantities(HM[n]['reps']) for n in tune_f if n in HM}
    QE = {k: quantities(EM[k]['reps']) for k in tune_e}
    rules = {}
    for ex, keys in KEYS.items():
        fn = [n for n in tune_f if idx[n]['app_exercise'] == ex]
        en = [k for k in tune_e if ex_of_set(k[0]) == ex]
        for key in keys:
            cq = [q.get(key) for n in fn for q in QF[n]]
            iq = [q.get(key) for k in en for q in QE[k]]
            n_def = sum(v is not None for v in cq)
            # Amendment 2: fewer than 20 judged correct-set reps = no basis for a threshold -> keep the app value.
            untestable = n_def < 20
            t = STANDARD[key] if untestable else choose(cq, iq, STEP[key])
            row = {'t': t, 'standard_t': STANDARD[key], 'tune_correct_reps': len(cq), 'tune_incorrect_reps': len(iq),
                   'tune_fa': round(rate(cq, t), 3), 'tune_det': round(rate(iq, t), 3),
                   'tune_fa_standard_gatefree': round(rate(cq, STANDARD[key]), 3), 'tune_det_standard_gatefree': round(rate(iq, STANDARD[key]), 3)}
            # kappa vs mocap 3D, same reps (gate-free), at t
            tp = fp = fn_ = tn = 0; xs, ys = [], []
            for n in fn:
                if n not in QH: continue
                hk = {(r['sf'], r['ef']): q for r, q in zip(HM[n]['reps'], QH[n])}
                for r, q in zip(M[n]['reps'], QF[n]):
                    h = hk.get((r['sf'], r['ef']))
                    if h is None or key not in q or key not in h: continue
                    a, b = q[key], h[key]
                    if a is None or b is None: continue
                    pa, pb = a > t, b > t
                    tp += pa and pb; fp += pa and not pb; fn_ += pb and not pa; tn += not pa and not pb
                    if math.isfinite(a) and math.isfinite(b): xs.append(a); ys.append(b)
            k = kappa(tp, fp, fn_, tn)
            row.update({'kappa_vs_mocap': None if k is None else round(k, 3), 'kappa_n': tp + fp + fn_ + tn,
                        'mocap_fire': tp + fn_, 'app_fire': tp + fp, 'r_vs_mocap': None if pearson(xs, ys) is None else round(pearson(xs, ys), 3),
                        'r_n': len(xs)})
            # cross-camera (Ex3D tuning sets): blocked-camera q vs mean passing-camera q, same physical rep
            bx, by = [], []
            for s in {k[0] for k in en}:
                cams = sorted(c for (ss, c) in en if ss == s)
                gates = {}
                for c in cams:
                    P = EP.get((s, c)); reps = EM[(s, c)]['reps']
                    pk = {(r['sf'], r['ef']): r for r in (P['reps'] if P else [])}
                    gates[c] = [gate_pass(ex, key, pk.get((r['sf'], r['ef']))) for r in reps]
                for c in cams:
                    for d in cams:
                        if c == d: continue
                        for i, j in overlap_match(EM[(s, c)]['reps'], EM[(s, d)]['reps']):
                            if gates[c][i] is False and gates[d][j] is True:
                                a, b = QE[(s, c)][i].get(key), QE[(s, d)][j].get(key)
                                if a is not None and b is not None and math.isfinite(a) and math.isfinite(b): bx.append(a); by.append(b)
            rc = pearson(bx, by)
            row.update({'r_cross_cam': None if rc is None else round(rc, 3), 'r_cross_cam_n': len(bx)})
            ra = row['r_vs_mocap']
            row['view_free'] = bool(ra is not None and ra >= 0.6 and len(xs) >= 20 and (len(bx) < 10 or (rc is not None and rc >= 0.6)))
            keep = row['tune_det'] - row['tune_fa'] >= 0.05
            row['tune_correct_judged'] = n_def; row['untestable'] = untestable
            if untestable: keep = key not in ('squat_no_lockout', 'squat_knee_valgus', 'pushup_no_lockout', 'pushup_hip_pike',
                                              'pushup_shallow', 'pushup_head_up')  # standard delivery
            if key in ('pushup_hip_pike', 'squat_knee_valgus', 'pushup_head_up'):
                keep = keep and k is not None and k >= 0.4
            row['keep'] = keep
            rules[key] = row
    # head_drop: fault-injection check (judge-eval C grid, mocap G path), share of target reps over the new t
    hd = {}
    croot = f'{EV}/fit3d/C/pushup_head_drop'
    cidx = json.load(open(f'{croot}/index.json'))
    for mag in ('10', '20', '30', '45'):
        tg = json.load(open(f'{croot}/{mag}/targets.json'))
        vals = []
        for n, meta in cidx.items():
            R = load(f'{croot}/{mag}/out/{n}_pushup_mhalpe26.json')
            if not R: continue
            ann = meta['rep_ann']
            for k in tg[n]:
                ta, tb = ann[k] / 50, ann[k + 1] / 50
                best = max(R['reps'], key=lambda r: min(tb, r['t1']) - max(ta, r['t0']), default=None)
                if best and 'head_dev_change_max' in best['m']: vals.append(best['m']['head_dev_change_max'])
        t = rules['pushup_head_drop']['t']
        hd[mag] = {'reps': len(vals), 'over_t': round(sum(v > t for v in vals) / len(vals), 3) if vals else None,
                   'median': round(median(vals), 3) if vals else None}
    rules['pushup_head_drop']['fault_injection'] = hd
    res['rules'] = rules
    res['tuned_values'] = {FIELD[k][0]: round(FIELD[k][1] * v['t'], 4) for k, v in rules.items()}
    res['view_free'] = sorted(k for k, v in rules.items() if v['view_free'])
    res['withheld'] = sorted(k for k, v in rules.items() if not v['keep'])
    json.dump(res, open(out, 'w'), indent=1)
    for k, v in rules.items():
        print(f"{k:20s} t={v['t']:<8} std={v['standard_t']:<6} FA={v['tune_fa']:.3f} det={v['tune_det']:.3f} "
              f"(std gatefree FA {v['tune_fa_standard_gatefree']:.3f} det {v['tune_det_standard_gatefree']:.3f}) "
              f"judged={v['tune_correct_judged']} k={v['kappa_vs_mocap']} r={v['r_vs_mocap']} rx={v['r_cross_cam']}({v['r_cross_cam_n']}) free={v['view_free']} keep={v['keep']}")
    print('parity', res['parity_fit3d_M'], res['parity_ex3d_M'])
    print('head_drop fault', hd)


if __name__ == '__main__':
    main(sys.argv[1])
