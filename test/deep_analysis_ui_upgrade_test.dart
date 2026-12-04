import 'package:bpt/features/onboarding/services/calibration_upload_service.dart';
import 'package:bpt/features/workout/data/deep_analysis_service.dart';
import 'package:bpt/features/workout/screens/deep_analysis_report_screen.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class _StubDeepService extends DeepAnalysisService {
  _StubDeepService()
      : super(
          config: const CalibrationUploadConfig(
            apiBaseUrl: 'https://api.example/v1',
            storageHosts: ['storage.example'],
          ),
          tokenProvider: () async => null,
          userId: 'user-1',
        );

  bool wifiReady = false;
  bool cellularReady = true;
  int uploads = 0;
  int retries = 0;
  DeepAnalysisJob nextJob = const DeepAnalysisJob('running', 75);
  List<Map<String, dynamic>> saved = [];

  @override
  Future<List<Map<String, dynamic>>> loadQueue() async => saved;

  @override
  Future<void> saveQueue(List<Map<String, dynamic>> rows) async {
    saved = rows;
  }

  @override
  Future<bool> canUpload(DeepAnalysisCapture capture) async => wifiReady;

  @override
  Future<bool> canUploadOverCellular(DeepAnalysisCapture capture) async =>
      cellularReady;

  @override
  Future<String> upload(DeepAnalysisCapture capture, CancelToken cancel,
      {void Function(String)? onProgress}) async {
    uploads++;
    return 'job-1';
  }

  @override
  Future<DeepAnalysisJob> fetchJob(String jobId, CancelToken cancel) async =>
      nextJob;

  @override
  Future<String> retryJob(String jobId, CancelToken cancel) async {
    retries++;
    return 'job-retry-1';
  }
}

void main() {
  test('CalibrationUploadConfig.fromEnvironment has production Modal/R2 defaults',
      () {
    final config = CalibrationUploadConfig.fromEnvironment();
    expect(config.apiBaseUrl, CalibrationUploadConfig.defaultApiBaseUrl);
    expect(
      config.storageHosts,
      contains(CalibrationUploadConfig.defaultStorageHosts),
    );
    expect(config.configurationIssue, isNull);
  });

  testWidgets(
      'DeepAnalysisSection surfaces Wi-Fi wait, cellular upload, progress, and failure retry',
      (tester) async {
    final service = _StubDeepService()
      ..saved = [
        {
          'sessionId': 's-wifi',
          'recordId': 'rec-1',
          'setNumber': 1,
          'status': 'waiting',
          'waitingReason': 'wifi',
          'videoPath': '/tmp/set1.mp4',
          'manifest': {
            'schemaVersion': 1,
            'sessionId': 's-wifi',
            'exerciseId': 'squat',
            'timebase': 'video_ms',
            'reps': [
              {
                'repIndex': 1,
                'startMs': 0,
                'endMs': 2000,
                'side': 'left',
                'onDeviceWarnings': []
              }
            ],
          },
        },
        {
          'sessionId': 's-fail',
          'recordId': 'rec-1',
          'setNumber': 2,
          'status': 'failed',
          'jobId': 'job-fail',
          'retryable': true,
          'error': 'timeout',
        },
      ];
    final container = ProviderContainer(overrides: [
      deepAnalysisServiceProvider.overrideWithValue(service),
    ]);
    addTearDown(container.dispose);
    addTearDown(service.close);

    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(
        home: Scaffold(body: DeepAnalysisSection(recordId: 'rec-1')),
      ),
    ));
    await tester.pump();

    expect(find.text('코리의 3D 심층분석'), findsOneWidget);
    expect(find.text('1세트 심층분석 · Wi-Fi 대기 중'), findsOneWidget);
    expect(find.text('바로 업로드'), findsOneWidget);
    expect(find.text('2세트 심층분석 · 심층분석 실패'), findsOneWidget);
    expect(find.text('다시 시도'), findsOneWidget);
    expect(find.textContaining('분석 시간이 초과'), findsOneWidget);

    await tester.tap(find.text('바로 업로드'));
    await tester.pump();
    expect(service.uploads, 1);
    expect(find.text('GPU 3D 분석 진행 중 75%'), findsOneWidget);

    await tester.tap(find.text('다시 시도'));
    await tester.pump();
    expect(service.retries, 1);

    await tester.pumpWidget(const SizedBox());
    container.dispose();
  });

  testWidgets(
      'DeepAnalysisStatus opens set selector sheet for multi-set completed records',
      (tester) async {
    final service = _StubDeepService()
      ..saved = [
        {
          'sessionId': 's1',
          'recordId': 'rec-multi',
          'setNumber': 1,
          'status': 'done',
          'jobId': 'job-1',
        },
        {
          'sessionId': 's2',
          'recordId': 'rec-multi',
          'setNumber': 2,
          'status': 'done',
          'jobId': 'job-2',
        },
      ];
    final container = ProviderContainer(overrides: [
      deepAnalysisServiceProvider.overrideWithValue(service),
    ]);
    addTearDown(container.dispose);
    addTearDown(service.close);

    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(
        home: Scaffold(body: DeepAnalysisStatus(recordId: 'rec-multi')),
      ),
    ));
    await tester.pump();

    await tester.tap(find.text('완료'));
    await tester.pumpAndSettle();
    expect(find.text('1세트 심층분석 보기'), findsOneWidget);
    expect(find.text('2세트 심층분석 보기'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    container.dispose();
  });

  testWidgets(
      'DeepAnalysisReport renders structured 3D squat exerciseFindings and seeks on tap',
      (tester) async {
    final seeks = <Duration>[];
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: DeepAnalysisReport(
          video: const SizedBox(height: 80),
          onSeek: seeks.add,
          report: const {
            'bodyShape': {'source': 'calibration', 'calibrationJobId': 'c1'},
            'consistency': {'romStdDeg': 4.2, 'tempoCv': 0.12},
            'exerciseFindings': [
              {
                'faultId': 'squat_knee_valgus',
                'exerciseId': 'squat',
                'rep': 2,
                'bodyPart': 'knee',
                'side': 'left',
                'severity': 'warning',
                'metric': 'kneeAnkleRatioMin',
                'value': 0.62,
                'threshold': 0.78,
                'unit': 'ratio',
                'peakSec': 14.5,
                'confidence': 0.85,
                'title': '무릎 안쪽 모임',
                'coachingCue': '무릎 바깥으로 벌려!',
                'improvedInNextRep': true,
              },
            ],
            'timeline': [],
            'reps': [
              {'repIndex': 1, 'confidence': 0.9, 'primaryJoint': 'knee'},
              {'repIndex': 2, 'confidence': 0.9, 'primaryJoint': 'knee'},
            ],
          },
        ),
      ),
    ));

    expect(find.text('내 체형 적용'), findsOneWidget);
    expect(find.text('반복별 3D 자세 분석'), findsOneWidget);
    expect(find.text('2회 · 왼쪽'), findsOneWidget);
    expect(find.text('무릎 안쪽 모임'), findsOneWidget);
    expect(find.text('다음 반복에서 개선됨'), findsOneWidget);

    await tester.tap(find.text('무릎 안쪽 모임'));
    expect(seeks, [const Duration(milliseconds: 14500)]);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'DeepAnalysisReport renders SMPL SO(3) rotation timeline, findings seek, and limitations',
      (tester) async {
    final seeks = <Duration>[];
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: DeepAnalysisReport(
          video: const SizedBox(height: 80),
          onSeek: seeks.add,
          report: const {
            'bodyShape': {'source': 'calibration', 'calibrationJobId': 'c1'},
            'consistency': {'romStdDeg': 3.5, 'tempoCv': 0.08},
            'timeline': [],
            'reps': [
              {'repIndex': 1, 'confidence': 0.88, 'primaryJoint': 'knee'},
              {'repIndex': 2, 'confidence': 0.91, 'primaryJoint': 'knee'},
            ],
            'smplKinematics': {
              'usesMeshSurface': true,
              'chartSeries': [
                {'t': 0.0, 'pelvicTiltDeg': 2.0, 'thoraxPelvisFlexionDeg': 1.0},
                {'t': 1.0, 'pelvicTiltDeg': -12.5, 'thoraxPelvisFlexionDeg': 11.4},
                {'t': 2.0, 'pelvicTiltDeg': 1.5, 'thoraxPelvisFlexionDeg': 1.2},
              ],
              'findings': [
                {
                  'faultId': 'smpl_squat_butt_wink_candidate',
                  'rep': 1,
                  'peakSec': 1.0,
                  'title': '최하점 골반 말림(버트윙크) 후보',
                  'coachingCue': '골반 후방 경사와 하부 척추 분절 굴곡이 함께 나타났어.',
                  'improvedInNextRep': true,
                },
              ],
              'limitations': [
                '개별 요추(L1~L5) 굴곡과 추간판 하중은 단일 RGB 영상의 SMPL 모델로 직접 측정할 수 없어.',
              ],
            },
          },
        ),
      ),
    ));

    expect(find.text('3D 관절 움직임'), findsOneWidget);
    expect(find.text('체형 표면 포함'), findsOneWidget);
    expect(find.text('1회 · 최하점 골반 말림(버트윙크) 후보'), findsOneWidget);
    expect(find.text('다음 반복에서 개선됨'), findsOneWidget);
    expect(find.textContaining('요추(L1~L5)'), findsOneWidget);

    await tester.tap(find.text('1회 · 최하점 골반 말림(버트윙크) 후보'));
    expect(seeks, [const Duration(milliseconds: 1000)]);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'DeepReviewModeView renders 4-zone Review Mode with segmented ViewMode, Detail sheet, 3D modal, and end-of-video state',
      (tester) async {
    var mode = DeepOverlayMode.original;
    var nextJumps = 0;
    var toggledPlay = 0;
    var autoPause = true;
    final report = <String, dynamic>{
      'exerciseId': 'squat',
      'bodyShape': {'source': 'calibration', 'calibrationJobId': 'c1'},
      'reps': [
        {'repIndex': 1, 'startMs': 800, 'endMs': 3500},
        {'repIndex': 4, 'startMs': 10000, 'endMs': 12200},
      ],
      'exerciseFindings': [
        {
          'faultId': 'squat_heel_rise',
          'rep': 4,
          'peakSec': 11.07,
          'bodyPart': 'ankle',
          'severity': 'warning',
          'value': 10.2,
          'threshold': 3.8,
          'unit': 'cm',
          'confidence': 0.88,
          'title': '뒤꿈치 들림',
          'coachingCue': '뒤꿈치가 살짝 들렸어. 발 전체로 바닥을 눌러 줘.',
          'improvedInNextRep': true,
        },
      ],
      'smplKinematics': {
        'findings': [
          {
            'faultId': 'smpl_squat_butt_wink_candidate',
            'source': 'smpl_kinematics',
            'rep': 4,
            'peakSec': 11.15,
            'bodyPart': 'pelvis_spine',
            'severity': 'info',
            'value': 15.4,
            'threshold': 8.0,
            'unit': 'deg',
            'confidence': 0.85,
            'title': '골반 말림 후보',
            'coachingCue': '가장 깊게 앉았을 때 골반이 뒤로 말리는 움직임이 나타났어.',
            'detailMetrics': [
              {
                'label': '골반 후방 경사 변화',
                'value': -15.4,
                'unit': '°',
                'baseline': '하강 중반 기준 대비 최하점 (SMPL Pelvis SO(3))',
              },
            ],
            'correctionTip': '스탠스 너비를 살짝 넓혀 봐.',
          },
        ],
        'limitations': [
          '개별 요추(L1~L5) 분절 굴곡은 단일 RGB 영상으로 직접 측정할 수 없어.',
        ],
      },
      'smpl3dSnapshots': [
        {
          'frame': 332,
          't': 11.07,
          'bodyPart': 'pelvis_spine',
          'joints': List.generate(17, (i) => [0.0, i * 0.05, 0.0]),
          'verts': [
            [0.0, 0.1, 0.0],
            [0.1, 0.2, 0.0]
          ],
          'regions': [1, 2],
          'novelViewDisclaimer': '단안 영상에서 추정한 SMPL 3D 포즈의 시점 변환(Novel View)입니다.',
        },
      ],
    };
    final events = DeepReviewEvent.fromReport(report);
    expect(events, hasLength(2));

    await tester.pumpWidget(MaterialApp(
      home: DeepReviewModeView(
        report: report,
        events: events,
        position: const Duration(milliseconds: 11150),
        duration: const Duration(milliseconds: 21500),
        isPlaying: false,
        isEnded: false,
        playbackSpeed: 1.0,
        overlayMode: mode,
        hasOriginalVideo: true,
        hasMeshOverlay: true,
        switchingOverlay: false,
        autoPauseOnFault: autoPause,
        activeEvent: events.last,
        videoAspectRatio: 9 / 16,
        videoSurface: const ColoredBox(color: Colors.black26),
        onBack: () {},
        onTogglePlayPause: () => toggledPlay++,
        onReplay: () {},
        onNextFeedback: () => nextJumps++,
        onPrevFeedback: null, // disabled when no prev event
        onSelectSpeed: (_) {},
        onSelectOverlayMode: (m) => mode = m,
        onToggleAutoPause: () => autoPause = !autoPause,
        onSeek: (_) {},
        onSelectEvent: (_) {},
      ),
    ));

    expect(find.text('스쿼트 심층분석'), findsOneWidget);
    expect(find.text('4 / 2회'), findsOneWidget);
    expect(find.text('원본'), findsOneWidget);
    expect(find.text('관절'), findsOneWidget);
    expect(find.text('3D'), findsOneWidget);
    expect(find.text('3D 분석'), findsNWidgets(2));
    expect(find.textContaining('골반이 뒤로 말리는'), findsOneWidget);
    expect(find.text('상세 분석'), findsOneWidget);
    expect(find.text('3D 보기'), findsOneWidget);
    expect(find.text('자동 멈춤'), findsOneWidget);
    // Nearby events (11.07s & 11.15s) clustered into a single '2' marker!
    expect(find.text('2'), findsOneWidget);

    await tester.tap(find.text('3D'));
    expect(mode, DeepOverlayMode.mesh);
    await tester.tap(find.byIcon(Icons.skip_next_rounded));
    expect(nextJumps, 1);
    await tester.tap(find.byIcon(Icons.play_arrow_rounded));
    expect(toggledPlay, 1);

    // Open Detail Analysis Sheet
    await tester.tap(find.text('상세 분석'));
    await tester.pumpAndSettle();
    expect(find.text('골반 후방 경사 변화'), findsOneWidget);
    expect(find.textContaining('요추(L1~L5)'), findsOneWidget);
    Navigator.of(tester.element(find.text('골반 후방 경사 변화'))).pop();
    await tester.pumpAndSettle();

    // Open 3D Novel View Modal
    await tester.tap(find.text('3D 보기'));
    await tester.pumpAndSettle();
    expect(find.text('3D 시점 보기'), findsOneWidget);
    expect(find.text('측면'), findsOneWidget);
    expect(find.textContaining('다른 각도에서'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
