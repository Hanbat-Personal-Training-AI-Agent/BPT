"""Markdown tables from analyze.py JSON.  usage: tables.py RESULT.json"""
import json, sys

d = json.load(open(sys.argv[1]))
EXS = ['squat', 'pushup', 'barbell_row', 'diamond_pushup', 'barbell_dead_row', 'deadlift']
f = lambda x, p=2: '–' if x is None else (f'{x:.{p}f}' if isinstance(x, float) else str(x))
pct = lambda k, n: f'{k}/{n} ({k / n:.0%})' if n else '–'

print('### 렙 세기 (클립 = 영상 1개)\n\n| 운동 | 경로 | 클립 | 정확 일치 | MAE | 센 렙 / 진실 렙 | 짝지어진 진실 렙 |\n|---|---|---|---|---|---|---|')
for ex in EXS:
    for tag in ('P_on', 'G_on'):
        r = d['rep_count'].get(f'{tag}/{ex}')
        if r: print(f"| {ex} | {tag[0]} | {r['clips']} | {pct(r['exact'], r['clips'])} | {r['mae']} | {r['counted']}/{r['truth']} | {pct(r['truth_matched'], r['truth'])} |")

for a, title in (('A1', 'A1 P vs H (같은 렙, 3D만 다름)'), ('A2', 'A2 P vs G (진실 렙 짝)')):
    for gate in ('on', 'side', 'front'):
        rows = []
        for ex in EXS:
            for k, v in d['A'].items():
                p = k.split('/')
                if p[0] == a and p[1] == gate and p[2] == ex and isinstance(v, dict) and v['n']:
                    rows.append(f"| {ex} | {p[3]} | {v['n']} | {v['ref_fire']} | {v['test_fire']} | {f(v['agree'])} | {f(v['kappa'])} | {f(v['precision'])} | {f(v['recall'])} |")
        if rows:
            print(f'\n### {title}, 게이트 {gate}\n\n| 운동 | 키 | 판정 렙 | 기준 발화 | P 발화 | 일치 | κ | 정밀도 | 재현율 |\n|---|---|---|---|---|---|---|---|---|')
            print('\n'.join(rows))

print('\n### B 정답 세트(Fit3D) 키별 발화율 — 판정 렙 중 발화\n\n| 운동 | 키 | P on | P side | H side | G side | P front | G front | P strict | P relaxed |\n|---|---|---|---|---|---|---|---|---|---|')
keys = sorted({tuple(k.split('/')[1:]) for k in d['B']})
for ex, key in keys:
    if ex not in EXS: continue
    cells = []
    for tag in ('P_on', 'P_side', 'H_side', 'G_side', 'P_front', 'G_front', 'P_strict', 'P_relaxed'):
        v = d['B'].get(f'{tag}/{ex}/{key}')
        cells.append(pct(v['fired'], v['assessed']) if v and v['assessed'] else '–')
    if any(c != '–' for c in cells): print(f'| {ex} | {key} | ' + ' | '.join(cells) + ' |')

print('\n### E 렙 단위 구분 (경고 ≥ 1개인 렙 비율; 전달 키 / 판정된 모든 자세 키)\n\n| 운동 | 모드 | 정답 세트 Fit3D 오경보율 | 오답 세트 Ex3D 검출률 |\n|---|---|---|---|')
for ex, ex3 in (('squat', 'squat'), ('pushup', 'pushup'), ('barbell_row', 'row'), ('diamond_pushup', None), ('barbell_dead_row', None)):
    for mode in ('strict', 'standard', 'relaxed'):
        a = d['E_discrimination'].get(f'fit3d/{mode}/{ex}'); b = d['E_discrimination'].get(f'ex3d/{mode}/{ex3}') if ex3 else None
        cell = lambda v: f"{pct(v['any_delivered'], v['reps'])} / {pct(v['any_judged'], v['reps'])}" if v else '–'
        print(f'| {ex} | {mode} | {cell(a)} | {cell(b)} |')

print('\n### E 키별 (P, 앱 게이트) — 판정 렙 중 발화: 정답 세트 / 오답 세트\n\n| 키 | strict | standard | relaxed |\n|---|---|---|---|')
mapx = {'squat': 'squat', 'pushup': 'pushup', 'row': 'barbell_row', 'deadlift': 'deadlift'}
for k in sorted({k.split('/', 2)[2] for k in d['E_rules_ex3d']}):
    app, key = k.split('/')
    cells = []
    for mode in ('strict', 'standard', 'relaxed'):
        a = d['B'].get(f'P_{mode}/{mapx[app]}/{key}'); b = d['E_rules_ex3d'].get(f'ex3d/P_{mode}/{k}')
        cells.append(f"{pct(a['fired'], a['assessed']) if a and a['assessed'] else '–'} / {pct(b['fired'], b['assessed']) if b and b['assessed'] else '–'}")
    if any(c != '– / –' for c in cells): print(f'| {key} | ' + ' | '.join(cells) + ' |')

print(f"\n### D AI 라벨(2차 PT 엄격) 대응 키 — 카메라 렙 {d['D_matched_cam_reps']}개 짝\n\n| 라벨 → 키 | tip·error 렙 발화(적중률) | good 렙 발화 | 판정 안 됨 |\n|---|---|---|---|")
for k, v in sorted(d['D'].items()):
    print(f"| {k} | {pct(v['bad_fire'], v['bad_n'])} | {pct(v['good_fire'], v['good_n'])} | {v['not_assessed']} |")

print('\n### C 결함 주입 — 크기별 검출률 (G 경로, 클립당 카메라 1대)\n\n| 키 | 지표 | 크기: 검출 / 대상 렙 (지표 중앙값) | 50% 검출 최소 크기 | 렙 세기 바뀐 클립(최대) |\n|---|---|---|---|---|')
for key, c in d['C'].items():
    cells = ', '.join(f"{'기준' if r['mag'] == 0 else f(r['mag'], 2 if r['mag'] < 1 else 0)}: {r['detected']}/{r['target_reps'] - r['unmatched']} ({f(r['metric_median'], 3)})" for r in c['rows'])
    print(f"| {key} | {c['rows'][0]['metric']} | {cells} | {f(c['min_mag_50pct'], 2)} | {max(r['clips_count_changed'] for r in c['rows'])} |")
