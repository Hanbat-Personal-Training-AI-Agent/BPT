"""Tuning-split decisions for the fault expansion (prereg + 수정 1·2). Never reads test-split outcomes for decisions.

  tune_fx.py OUT.json
Runs (FX = ~/bpt-runs/fault-expansion-20261120): fit3d/{X,XB,XS,HX}, ex3d/X, C2 (fault grid), judge-eval C (row re-tunes),
judge-eval ex3d/P_standard (app gate state per rep).
"""
import json, math, sys
from fx import *  # noqa: F403


def runs(tag): return fit3d_all(f'{FX}/fit3d/{tag}')


def same_reps(a, b):
    k = {(r['sf'], r['ef']): i for i, r in enumerate(b['reps'])}
    return [(i, k[(r['sf'], r['ef'])]) for i, r in enumerate(a['reps']) if (r['sf'], r['ef']) in k]


def truth_match(R, ann, targets):
    """Target truth reps (50 fps annotation) -> best-overlapping app rep index or None."""
    out = []
    for k in targets:
        ta, tb = ann[k] / 50, ann[k + 1] / 50
        best = max(range(len(R['reps'])), key=lambda i: min(tb, R['reps'][i]['t1']) - max(ta, R['reps'][i]['t0']), default=None)
        out.append(best if best is not None and min(tb, R['reps'][best]['t1']) - max(ta, R['reps'][best]['t0']) > 0 else None)
    return out


def ex_of_key(key):
    return TUNED[key][0] if key in TUNED else 'row' if key in RETUNE else PT[key][0]


def fire_fn(key, t=None):
    """f(rep, q) -> bool|None."""
    if key in PT: return lambda r, q: fires_pt(r, key)
    return lambda r, q: None if q.get(key) is None else q[key] > t


def value_fn(key):
    if key in PT:
        name = PT[key][2]
        return lambda r, q: (90 - r['m'][name]) if key == 'row_setup_upright' and name in r['m'] else r['m'].get(name)
    return lambda r, q: q.get(key)


def judged(r, key):
    return r['w3'] is not None and value_fn(key)(r, {}) is not None if key in PT else True


def first_rep_only(key): return key in PT and PT[key][1]


def rates(clips, key, f, Q):
    """Per-rep keys: (fired reps, all reps, judged reps). First-rep keys: per clip, its first 3D-judged rep."""
    fired = tot = jud = 0
    for n, R in clips.items():
        if first_rep_only(key):
            first = next((i for i, r in enumerate(R['reps']) if r['w3'] is not None), None)
            tot += 1
            if first is None: continue
            v = f(R['reps'][first], Q[n][first]); jud += v is not None; fired += v is True
        else:
            for r, q in zip(R['reps'], Q[n]):
                tot += 1; v = f(r, q); jud += v is not None; fired += v is True
    return fired, tot, jud


def kappa_same(A, H, names, key, f, QA, QH):
    tp = fp = fn = tn = 0; xs, ys = [], []
    v = value_fn(key)
    for n in names:
        if n not in H: continue
        for i, j in same_reps(A[n], H[n]):
            if first_rep_only(key) and i != 0: continue
            a, b = f(A[n]['reps'][i], QA[n][i]), f(H[n]['reps'][j], QH[n][j])
            if a is None or b is None: continue
            tp += a and b; fp += a and not b; fn += b and not a; tn += not a and not b
            x, y = v(A[n]['reps'][i], QA[n][i]), v(H[n]['reps'][j], QH[n][j])
            if x is not None and y is not None and math.isfinite(x) and math.isfinite(y): xs.append(x); ys.append(y)
    k = kappa(tp, fp, fn, tn)
    return {'kappa': None if k is None else round(k, 3), 'n': tp + fp + fn + tn, 'app_fire': tp + fp, 'ref_fire': tp + fn,
            'r': None if pearson(xs, ys) is None else round(pearson(xs, ys), 3), 'r_n': len(xs)}


def cross_cam(EX, EP, sets, key, ex):
    v = value_fn(key); bx, by = [], []
    for s in sets:
        cams = sorted(c for (ss, c) in EX if ss == s)
        gates = {}
        for c in cams:
            P = EP.get((s, c)); pk = {(r['sf'], r['ef']): r for r in (P['reps'] if P else [])}
            gates[c] = [gate_pass(ex, 'x', pk.get((r['sf'], r['ef']))) for r in EX[(s, c)]['reps']]
        for c in cams:
            for d in cams:
                if c == d: continue
                for i, j in overlap_match(EX[(s, c)]['reps'], EX[(s, d)]['reps']):
                    if gates[c][i] is False and gates[d][j] is True:
                        a, b = v(EX[(s, c)]['reps'][i], {}), v(EX[(s, d)]['reps'][j], {})
                        if key not in PT:
                            a = qmap(EX[(s, c)]['reps'], ex)[i].get(key); b = qmap(EX[(s, d)]['reps'], ex)[j].get(key)
                        if a is not None and b is not None and math.isfinite(a) and math.isfinite(b): bx.append(a); by.append(b)
    r = pearson(bx, by)
    return None if r is None else round(r, 3), len(bx)


def injection(key, t, subjects):
    """Share of injected target reps that fire, per magnitude (base = un-injected GX)."""
    ex = ex_of_key(key)
    exname = {'squat': 'squat', 'pushup': 'pushup', 'row': 'barbell_row'}[ex]
    if key in RETUNE:
        root = f'{EV}/fit3d/C/{key}'; mags = sorted((d for d in os.listdir(root) if d[0].isdigit()), key=float)
        dirs = [('0', f'{root}/base')] + [(m, f'{root}/{m}/out') for m in mags]
    else:
        root = f'{FX}/C2/{key}'
        mags = sorted((d for d in os.listdir(root) if d[0].isdigit()), key=float) if os.path.isdir(root) else []
        dirs = [('0', f'{FX}/C2/base/out')] + [(m, f'{root}/{m}/out') for m in mags]
    idx = json.load(open(f'{EV}/fit3d/index_faults.json'))
    names = [n for n, m in idx.items() if m['exercise'] == exname and m['subject'] in subjects]
    res = {}
    f = fire_fn(key, t); v = value_fn(key)
    for mag, d in dirs:
        tg = None
        if key in RETUNE and mag != '0': tg = json.load(open(f'{root}/{mag}/targets.json'))
        hit = tot = 0; vals = []
        for n in names:
            R = load(f'{d}/{n}_{JSON_EX[idx[n]["app_exercise"]]}_mhalpe26.json')
            if not R or not R['reps']: continue
            Q = qmap(R['reps'], ex)
            ann = idx[n]['rep_ann']
            targets = tg[n] if tg else list(range(len(ann) - 1))
            if first_rep_only(key):
                first = next((i for i, r in enumerate(R['reps']) if r['w3'] is not None), None)
                tot += 1
                if first is not None: hit += f(R['reps'][first], Q[first]) is True
                continue
            for i in truth_match(R, ann, targets):
                tot += 1
                if i is None: continue
                hit += f(R['reps'][i], Q[i]) is True
                x = v(R['reps'][i], Q[i])
                if x is not None: vals.append(x)
        res[mag] = {'n': tot, 'fire': round(hit / tot, 3) if tot else None, 'median': None if not vals else round(median(vals), 4)}
    seq = [res[m]['fire'] for m, _ in dirs if res[m]['fire'] is not None]
    mono = len(seq) >= 2 and all(b >= a - 0.05 for a, b in zip(seq, seq[1:])) and seq[-1] >= 0.5
    if key not in PT:
        med = [res[m]['median'] for m, _ in dirs if res[m]['median'] is not None]
        mono = mono and all(b >= a for a, b in zip(med, med[1:]))
    return res, mono


def main(out):
    idx = fit3d_index()
    X, XB, XS, HX = runs('X'), runs('XB'), runs('XS'), runs('HX')
    EX = ex3d_runs(f'{FX}/ex3d/X'); EP = ex3d_runs(f'{EV}/ex3d/P_standard')
    GX = {}
    for n in json.load(open(f'{EV}/fit3d/index_faults.json')):
        m = idx[n]
        if m['exercise'] in ('squat', 'pushup', 'barbell_row'):
            R = load(f'{FX}/C2/base/out/{n}_{JSON_EX[m["app_exercise"]]}_mhalpe26.json')
            if R: GX[n] = R
    exname = {'squat': 'squat', 'pushup': 'pushup', 'row': 'barbell_row', 'deadlift': 'deadlift'}
    res = {'keys': {}}
    allkeys = list(TUNED) + list(RETUNE) + list(PT)
    for key in allkeys:
        ex = ex_of_key(key)
        tf = {n: X[n] for n in X if idx[n]['subject'] in TUNE_SUBJ and idx[n]['exercise'] == exname[ex]}
        te = {k: EX[k] for k in EX if k[0] in TUNE_SETS and ex_of_set(k[0]) == ex}
        QX = {n: qmap(R['reps'], ex) for n, R in X.items()}
        QE = {k: qmap(R['reps'], ex) for k, R in te.items()}
        row = {'exercise': ex}
        if key in PT:
            t = None
        else:
            cq = [q.get(key) for n in tf for q in QX[n]]; iq = [q.get(key) for k in te for q in QE[k]]
            n_def = sum(v is not None for v in cq)
            row['tune_correct_judged'] = n_def
            step = TUNED[key][3] if key in TUNED else STEP[key]
            t = choose(cq, iq, step) if n_def >= 20 else (STANDARD[key] if key in RETUNE else None)
            row['t'] = t; row['untestable'] = n_def < 20
            if t is None: res['keys'][key] = row; continue
        f = fire_fn(key, t)
        for tag, runs_ in (('X', X), ('XB', XB), ('XS', XS)):
            sub = {n: runs_[n] for n in tf if n in runs_}
            Q = {n: qmap(R['reps'], ex) for n, R in sub.items()}
            fi, tot, jud = rates(sub, key, f, Q)
            row[f'fa_{tag}'] = [fi, tot, jud]
        fi, tot, jud = rates(te, key, f, QE)
        row['det_X'] = [fi, tot, jud]
        fa = row['fa_XS' if key in PT else 'fa_X']; det = row['det_X']
        row['sep'] = round(det[0] / max(det[1], 1) - fa[0] / max(fa[1], 1), 3)
        ref = XS if key in PT else X
        QR = {n: qmap(R['reps'], ex) for n, R in ref.items()}
        QH = {n: qmap(R['reps'], ex) for n, R in HX.items()}
        row['mocap'] = kappa_same(ref, HX, list(tf), key, f, QR, QH)
        if key == 'squat_heel_rise':  # 2D-only: app 2D vs mocap-projected 2D (GX), time-overlap pairs
            tp = fp = fn_ = tn = 0
            for n, G in GX.items():
                if n not in tf: continue
                for i, j in overlap_match(X[n]['reps'], G['reps']):
                    a = f(X[n]['reps'][i], QX[n][i]); b = f(G['reps'][j], qmap(G['reps'], ex)[j])
                    if a is None or b is None: continue
                    tp += a and b; fp += a and not b; fn_ += b and not a; tn += not a and not b
            k = kappa(tp, fp, fn_, tn); row['mocap'] = {'kappa': None if k is None else round(k, 3), 'n': tp + fp + fn_ + tn,
                                                      'app_fire': tp + fp, 'ref_fire': tp + fn_, 'vs': 'GX'}
        rc, rcn = cross_cam(te, EP, {k[0] for k in te}, key, ex)
        row['r_cross_cam'] = [rc, rcn]
        ra = row['mocap']['r'] if 'r' in row['mocap'] else None
        row['view_free'] = bool(ra is not None and ra >= 0.6 and row['mocap']['r_n'] >= 20 and (rcn < 10 or (rc is not None and rc >= 0.6)))
        inj, mono = injection(key, t, TUNE_SUBJ) if ex != 'deadlift' else ({}, None)
        row['injection_tune'] = inj; row['injection_monotonic'] = mono
        k = row['mocap']['kappa']
        kappa_ok = k is None or k >= 0.4
        if key in PT:
            row['deliver'] = ex != 'deadlift' and bool(mono) and kappa_ok
            row['fa_over_20pct'] = fa[0] / max(fa[1], 1) > 0.2
        else:
            row['deliver'] = (not row['untestable']) and row['sep'] >= 0.05 and bool(mono) and kappa_ok
        res['keys'][key] = row
        print(key, json.dumps({k2: row[k2] for k2 in row if k2 not in ('injection_tune',)}), 'inj', {m: v['fire'] for m, v in inj.items()})
    res['strict_values'] = {(TUNED[k][2] if k in TUNED else RETUNE[k]): v['t'] for k, v in res['keys'].items()
                            if (k in TUNED or k in RETUNE) and v.get('deliver')}
    res['retune_fallback_standard'] = sorted(k for k in RETUNE if not res['keys'][k].get('deliver'))
    res['withheld'] = sorted(k for k, v in res['keys'].items() if (k in TUNED or k in PT) and not v.get('deliver'))
    res['view_free'] = sorted(k for k, v in res['keys'].items() if v.get('view_free'))
    json.dump(res, open(out, 'w'), indent=1)
    print('strict values', res['strict_values']); print('withheld', res['withheld']); print('view_free', res['view_free'])


if __name__ == '__main__':
    main(sys.argv[1])
