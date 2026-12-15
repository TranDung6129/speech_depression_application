import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:voice_journal/config.dart';
import 'package:voice_journal/models/models.dart';
import 'package:voice_journal/screens/home_screen.dart';
import 'package:voice_journal/screens/self_report_screen.dart';
import 'package:voice_journal/screens/session_screen.dart';
import 'package:voice_journal/services/audio_metrics.dart';
import 'package:voice_journal/services/device_context.dart';
import 'package:voice_journal/services/quality_gate.dart';
import 'package:voice_journal/services/self_report_queue.dart';
import 'package:voice_journal/services/session_commit.dart';
import 'package:voice_journal/services/session_config.dart';
import 'package:voice_journal/services/session_metadata.dart';
import 'package:voice_journal/services/storage_service.dart';
import 'package:voice_journal/services/upload_queue.dart';

/// Kiểm thử cho WP2 bản 4.1 (đợt thu nhiều máy, bản nội bộ).

PartMetrics _part(double speech) => PartMetrics(
      durationTotalSec: speech + 5,
      speechSec: speech,
      speechRatio: speech / (speech + 5),
      noiseFloorDb: -60,
      speechDb: -30,
      peakDb: -3,
      snrDb: 30,
      clippingRatio: 0,
    );

SessionMetrics _metrics({double b = 30, double c = 30}) =>
    SessionMetrics({'A': _part(0), 'B': _part(b), 'C': _part(c)});

Map<String, dynamic> _configJson({bool campaign = true}) => {
      'min_speech_sec': 45,
      'part_a_sec': 10,
      'part_b_target_speech_sec': 25,
      'part_c_min_speech_sec': 25,
      'text_id': 'vi-b-test',
      'text': 'Văn bản thử.',
      'prompts': [
        {'prompt_id': 'c01', 'text': 'Một'},
      ],
      'quality': {
        'min_snr_db': 10,
        'max_clipping_ratio': 0.01,
        'reject_speech_sec': 3,
      },
      if (campaign)
        'rooms': [
          {'room_id': 'r1', 'label': 'Office'},
          'r2',
        ],
      if (campaign)
        'cells': [
          {'cell_id': 'quiet'},
          {'cell_id': 'tv', 'label': 'TV on'},
        ],
    };

const _internalCapture = CaptureContext(
  sessionKind: SessionKind.controlled,
  deviceRole: DeviceRole.table,
  roomId: 'r1',
  cellId: 'tv',
);

List<Map<String, dynamic>> _meta(
        {required CaptureContext capture, required bool internal}) =>
    buildSessionMetadata(
      sessionId: 's1',
      userId: 'u1',
      startedAt: {for (final p in TaskPart.values) p: DateTime(2026, 12, 15)},
      timezone: '+07:00',
      textId: 'vi-b-test',
      promptId: 'c01',
      device: const DeviceInfo(
          model: 'Pixel 7', osVersion: 'Android 14', appVersion: '0.2.0+2'),
      deviceId: 'dev-1',
      mic: const MicSource(name: 'unprocessed', unprocessed: true),
      context: RecordingContext.lab,
      metrics: _metrics(),
      belowThreshold: false,
      qualityFlags: const [],
      capture: capture,
      internalCampaign: internal,
    );

void main() {
  group('metadata (mục 6)', () {
    test('internal build: five campaign fields on all three parts', () {
      final meta = _meta(capture: _internalCapture, internal: true);
      for (final m in meta) {
        expect(m['session_kind'], 'controlled');
        expect(m['device_role'], 'table');
        expect(m['room_id'], 'r1');
        expect(m['cell_id'], 'tv');
        expect(m['build_flavor'], 'internal');
      }
      expect(() => jsonEncode(meta), returnsNormally);
    });

    test('release build: no room_id or cell_id, defaults daily/handheld', () {
      final meta = _meta(capture: CaptureContext.release, internal: false);
      for (final m in meta) {
        expect(m.containsKey('room_id'), isFalse);
        expect(m.containsKey('cell_id'), isFalse);
        expect(m['session_kind'], 'daily');
        expect(m['device_role'], 'handheld');
        expect(m['build_flavor'], 'release');
      }
    });
  });

  group('config rooms and cells', () {
    test('read from top level or from the campaign block', () {
      final top = SessionConfig.fromJson(_configJson());
      expect(top.hasCampaignLists, isTrue);
      expect(top.rooms!.map((r) => r.id), ['r1', 'r2']);
      expect(top.cells!.map((c) => c.id), ['quiet', 'tv']);

      final j = _configJson(campaign: false)
        ..['campaign'] = {
          'rooms': ['a'],
          'cells': ['b'],
        };
      expect(SessionConfig.fromJson(j).hasCampaignLists, isTrue);
    });

    test('old server without rooms or cells', () {
      expect(
          SessionConfig.fromJson(_configJson(campaign: false)).hasCampaignLists,
          isFalse);
      final onlyRooms = _configJson()..remove('cells');
      expect(SessionConfig.fromJson(onlyRooms).hasCampaignLists, isFalse);
    });
  });

  group('start button (mục 2)', () {
    Future<void> pumpIntro(WidgetTester tester,
        {required Map<String, dynamic> config,
        Map<String, Object> saved = const {},
        bool internal = true}) async {
      // Màn cao để mọi mục của ListView đều được dựng.
      tester.view.physicalSize = const Size(1080, 4000);
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.reset);
      SharedPreferences.setMockInitialValues({
        'session_config_cache': jsonEncode(config),
        ...saved,
      });
      await tester.pumpWidget(
          MaterialApp(home: SessionScreen(internalCampaign: internal)));
      // GET /config thất bại trong test, app rơi về bản đã lưu.
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 200)));
      await tester.pumpAndSettle();
    }

    FilledButton startButton(WidgetTester tester) => tester.widget(find
        .ancestor(of: find.text('Start'), matching: find.byType(FilledButton)));

    Future<void> tapChip(WidgetTester tester, String key) async {
      await tester.ensureVisible(find.byKey(ValueKey(key)));
      await tester.tap(find.byKey(ValueKey(key)));
      await tester.pumpAndSettle();
    }

    testWidgets('locked until all four fields are chosen', (tester) async {
      await pumpIntro(tester, config: _configJson());
      expect(find.text('1. 10 seconds of quiet'), findsOneWidget);
      expect(startButton(tester).onPressed, isNull);

      await tapChip(tester, 'kind_daily');
      await tapChip(tester, 'role_handheld');
      await tapChip(tester, 'room_r1');
      expect(startButton(tester).onPressed, isNull, reason: 'no condition');

      await tapChip(tester, 'cell_quiet');
      expect(startButton(tester).onPressed, isNotNull);
    });

    testWidgets('remembers last choice per device', (tester) async {
      await pumpIntro(tester, config: _configJson(), saved: {
        'campaign_session_kind': 'daily',
        'campaign_device_role': 'table',
        'campaign_room_id': 'r2',
        'campaign_cell_id': 'tv',
      });
      expect(startButton(tester).onPressed, isNotNull);
    });

    testWidgets('a remembered room the server no longer lists is cleared',
        (tester) async {
      await pumpIntro(tester, config: _configJson(), saved: {
        'campaign_session_kind': 'daily',
        'campaign_device_role': 'table',
        'campaign_room_id': 'gone',
        'campaign_cell_id': 'tv',
      });
      expect(startButton(tester).onPressed, isNull);
    });

    testWidgets('locked with error when /config lacks rooms or cells',
        (tester) async {
      await pumpIntro(tester, config: _configJson()..remove('rooms'), saved: {
        'campaign_session_kind': 'daily',
        'campaign_device_role': 'handheld',
      });
      expect(find.text('Campaign config missing'), findsOneWidget);
      expect(startButton(tester).onPressed, isNull);
    });

    testWidgets('release build shows no campaign picker', (tester) async {
      await pumpIntro(tester,
          config: _configJson(campaign: false), internal: false);
      expect(find.text('Session type'), findsNothing);
      expect(find.text('Campaign config missing'), findsNothing);
      expect(startButton(tester).onPressed, isNotNull);
    });
  });

  test('speech counter says enough only in the internal build', () {
    String label(bool internal, double sec) => speechCounterLabel(
        speechSec: sec, minSpeechSec: 45, internalCampaign: internal);
    expect(label(true, 30), 'Speaking time 30 s of 45 s');
    expect(label(true, 45), 'Speaking time 45 s of 45 s · enough');
    expect(label(false, 60), 'Speaking time 60 s of 45 s');
  });

  test('plain flutter test runs the release build', () {
    // Không truyền --dart-define: mọi đường "bản thường" ở file này chạy
    // đúng như app phát hành.
    expect(AppConfig.internalCampaign, isFalse);
    expect(AppConfig.buildFlavorFor(AppConfig.internalCampaign), 'release');
  });

  test('part C finish: always on in internal build, gated in release', () {
    final config = SessionConfig.fromJson(_configJson());
    bool can(bool internal, double c, double total) => canFinishPartC(
        config: config,
        internalCampaign: internal,
        partCSpeechSec: c,
        totalSpeechSec: total);
    // Máy trên bàn thu nhỏ: bộ đếm gần như không tăng.
    expect(can(true, 0, 0), isTrue);
    expect(can(false, 0, 0), isFalse);
    expect(can(false, 30, 40), isFalse, reason: 'total below 45 s');
    expect(can(false, 20, 50), isFalse, reason: 'part C below 25 s');
    expect(can(false, 25, 45), isTrue);
  });

  group('silent session (mục 3.1)', () {
    final config = SessionConfig.fromJson(_configJson());
    final gate = QualityGate.evaluate(
        metrics: _metrics(b: 1, c: 0.5),
        config: config,
        unprocessedSource: true,
        stoppedEarly: false);
    final local = LocalSession(
        id: 's1',
        recordedAt: DateTime(2026, 12, 15),
        speechSec: gate.speechSec,
        minSpeechSec: 45,
        qualityFlags: gate.flags);

    Future<(CommitOutcome, List<LocalSession>, List<UploadJob>, bool)> run(
        bool internal) async {
      final saved = <LocalSession>[];
      final queued = <UploadJob>[];
      var discarded = false;
      final meta = _meta(capture: _internalCapture, internal: internal);
      for (final m in meta) {
        m['quality_flags'] = gate.flags;
      }
      final outcome = await commitSession(
        gate: gate,
        internalCampaign: internal,
        local: local,
        job: UploadJob(
            id: 's1',
            audioPaths: const {'A': 'a', 'B': 'b', 'C': 'c'},
            metadataJson: jsonEncode(meta),
            recordedAt: DateTime(2026, 12, 15)),
        saveLocal: (s) async => saved.add(s),
        enqueue: (j) async => queued.add(j),
        discard: () async => discarded = true,
      );
      return (outcome, saved, queued, discarded);
    }

    test('gate rejects and flags rejected_silent', () {
      expect(gate.rejected, isTrue);
      expect(gate.flags, contains(QualityFlag.rejectedSilent));
    });

    test('internal build queues it with the flag, outside the calendar',
        () async {
      final (outcome, saved, queued, discarded) = await run(true);
      expect(outcome, CommitOutcome.rejectedKept);
      expect(discarded, isFalse);
      expect(saved, isEmpty);
      expect(queued, hasLength(1));
      final meta = jsonDecode(queued.single.metadataJson) as List;
      for (final m in meta) {
        expect(m['quality_flags'], contains('rejected_silent'));
      }
    });

    test('home screen does not count it', () {
      final merged = mergeSessions([
        {
          'session_id': 'kept',
          'timestamp_utc': '2026-12-15T02:00:00',
          'quality_flags': <String>[],
        },
        {
          'session_id': 'silent',
          'timestamp_utc': '2026-12-15T03:00:00',
          'quality_flags': ['rejected_silent'],
        },
      ], const []);
      expect(merged.keys, ['kept']);
    });

    test('home counts only daily sessions from the handheld phone', () {
      Map<String, dynamic> row(String id, {String? kind, String? role}) => {
            'session_id': id,
            'timestamp_utc': '2026-12-15T02:00:00',
            'quality_flags': <String>[],
            'session_kind': kind,
            'device_role': role,
          };
      final merged = mergeSessions([
        row('old'),
        row('hand', kind: 'daily', role: 'handheld'),
        row('table', kind: 'daily', role: 'table'),
        row('ctrl', kind: 'controlled', role: 'handheld'),
      ], [
        LocalSession(
          id: 'local-table',
          recordedAt: DateTime(2026, 12, 15),
          speechSec: 50,
          minSpeechSec: 45,
          qualityFlags: const [],
          deviceRole: 'table',
        ),
      ]);
      expect(merged.keys.toSet(), {'old', 'hand'});
    });

    test('release build still deletes it', () async {
      final (outcome, saved, queued, discarded) = await run(false);
      expect(outcome, CommitOutcome.rejectedDiscarded);
      expect(discarded, isTrue);
      expect(saved, isEmpty);
      expect(queued, isEmpty);
    });
  });

  group('self-report screen (mục 4)', () {
    test('only for daily + handheld in the internal build', () {
      for (final kind in SessionKind.values) {
        for (final role in DeviceRole.values) {
          final ask = shouldAskSelfReport(
            internalCampaign: true,
            context: CaptureContext(sessionKind: kind, deviceRole: role),
          );
          expect(ask, kind == SessionKind.daily && role == DeviceRole.handheld,
              reason: '$kind $role');
        }
      }
      expect(
          shouldAskSelfReport(
              internalCampaign: false, context: CaptureContext.release),
          isFalse,
          reason: 'release waits for PI approval');
      expect(
          shouldAskSelfReport(
              internalCampaign: false,
              context: CaptureContext.release,
              releaseEnabled: true),
          isTrue);
    });

    testWidgets('send stays locked until the slider is touched',
        (tester) async {
      SelfReport? sent;
      var done = false;
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SelfReportForm(
            sessionId: 's1',
            submit: (r) async => sent = r,
            onSubmitted: () => done = true,
          ),
        ),
      ));
      FilledButton send() =>
          tester.widget(find.byKey(const ValueKey('self_report_submit')));

      expect(send().onPressed, isNull);
      expect(find.text('Skip'), findsNothing);

      await tester.tap(find.byKey(const ValueKey('other_yes_little')));
      await tester.pump();
      expect(send().onPressed, isNull, reason: 'mood not chosen');

      // Chạm gần đầu phải thanh trượt.
      final slider = find.byKey(const ValueKey('mood_slider'));
      final box = tester.getRect(slider);
      await tester.tapAt(Offset(box.right - 30, box.center.dy));
      await tester.pump();
      expect(send().onPressed, isNotNull);

      await tester.tap(find.byKey(const ValueKey('self_report_submit')));
      await tester.pump();
      expect(done, isTrue);
      expect(sent!.otherSpeaker, OtherSpeakerReport.yesLittle);
      expect(sent!.moodSelfRating, greaterThanOrEqualTo(8));
      final body = sent!.toBody();
      expect(body['rating_scale_version'], 'mood-0-10-v1');
      expect(body['other_speaker_report'], 'yes_little');
      expect(body['session_id'], 's1');
      expect(body['answered_at_utc'], endsWith('Z'));
    });

    test('resent after the network comes back', () async {
      SharedPreferences.setMockInitialValues({});
      var online = false;
      var now = DateTime(2026, 12, 15, 9);
      final requests = <http.Request>[];
      final client = MockClient((req) async {
        if (!online) throw const SocketException('offline');
        requests.add(req);
        return http.Response('{}', 201);
      });
      final queue = SelfReportQueue(
        client: client,
        isOnline: () async => true,
        token: () => 'tok',
        onUnauthorized: () async {},
        now: () => now,
      );
      await queue.enqueue(SelfReport(
        sessionId: 's1',
        moodSelfRating: 6,
        otherSpeaker: OtherSpeakerReport.no,
        answeredAt: now,
      ));
      await queue.flush();
      expect(queue.jobs, hasLength(1));
      expect(queue.jobs.single.attempts, greaterThanOrEqualTo(1));

      // Còn trong hàng đợi sau khi khởi động lại app.
      final reloaded = SelfReportQueue(
        client: client,
        isOnline: () async => true,
        token: () => 'tok',
        onUnauthorized: () async {},
        now: () => now,
      );
      await reloaded.load();
      expect(reloaded.jobs, hasLength(1));

      online = true;
      now = now.add(const Duration(minutes: 5));
      await reloaded.flush();
      expect(reloaded.jobs, isEmpty);
      expect(requests, hasLength(1));
      expect(requests.single.url.path, '/v1/self-reports');
      expect(requests.single.headers['Authorization'], 'Bearer tok');
      final body = jsonDecode(requests.single.body) as Map<String, dynamic>;
      expect(body['mood_self_rating'], 6);
      expect(body['other_speaker_report'], 'no');
    });

    test('waits for the session upload, and retries a 404', () async {
      SharedPreferences.setMockInitialValues({});
      var uploading = true;
      var status = 404;
      var now = DateTime(2026, 12, 15, 9);
      final requests = <http.Request>[];
      final queue = SelfReportQueue(
        client: MockClient((req) async {
          requests.add(req);
          return http.Response('{}', status);
        }),
        isOnline: () async => true,
        token: () => 'tok',
        onUnauthorized: () async {},
        now: () => now,
        sessionUploadPending: (_) => uploading,
      );
      await queue.enqueue(SelfReport(
        sessionId: 's1',
        moodSelfRating: 4,
        otherSpeaker: OtherSpeakerReport.no,
        answeredAt: now,
      ));
      await queue.flush();
      expect(requests, isEmpty, reason: 'session WAVs still uploading');

      uploading = false;
      await queue.flush();
      expect(requests, hasLength(1));
      expect(queue.jobs, hasLength(1), reason: '404 means try again later');

      // Nhiều lần 404 liền (quá số lượt của hàng đợi phiên) vẫn không bỏ.
      for (var i = 0; i < 10; i++) {
        now = now.add(const Duration(hours: 1));
        await queue.flush();
      }
      expect(requests, hasLength(11));
      expect(queue.jobs, hasLength(1));
      expect(queue.jobs.single.backoff,
          lessThanOrEqualTo(const Duration(minutes: 30)));

      status = 201;
      now = now.add(const Duration(minutes: 31));
      await queue.flush();
      expect(queue.jobs, isEmpty);
      queue.dispose();
    });

    for (final status in [403, 422]) {
      test('$status stops for good and is logged', () async {
        SharedPreferences.setMockInitialValues({});
        var now = DateTime(2026, 12, 15, 9);
        final logs = <String>[];
        var calls = 0;
        final queue = SelfReportQueue(
          client: MockClient((_) async {
            calls++;
            return http.Response('{"detail":"no"}', status);
          }),
          isOnline: () async => true,
          token: () => 'tok',
          onUnauthorized: () async {},
          now: () => now,
          sessionUploadPending: (_) => false,
          log: logs.add,
        );
        await queue.enqueue(SelfReport(
          sessionId: 's1',
          moodSelfRating: 5,
          otherSpeaker: OtherSpeakerReport.no,
          answeredAt: now,
        ));
        await queue.flush();
        expect(queue.jobs, isEmpty);
        expect(logs.single, contains('s1'));
        expect(logs.single, contains('$status'));

        now = now.add(const Duration(days: 1));
        await queue.flush();
        expect(calls, 1, reason: 'never sent again');

        // Bỏ cả trong bộ nhớ máy, không quay lại sau khi mở lại app.
        final reloaded = SelfReportQueue(
            isOnline: () async => true,
            token: () => 'tok',
            onUnauthorized: () async {},
            sessionUploadPending: (_) => false);
        await reloaded.load();
        expect(reloaded.jobs, isEmpty);
        queue.dispose();
      });
    }

    test('dropped and logged when the session is not up after 7 days',
        () async {
      SharedPreferences.setMockInitialValues({});
      final answered = DateTime(2026, 12, 15, 9);
      var now = answered;
      final logs = <String>[];
      var calls = 0;
      final queue = SelfReportQueue(
        client: MockClient((_) async {
          calls++;
          return http.Response('{}', 201);
        }),
        isOnline: () async => true,
        token: () => 'tok',
        onUnauthorized: () async {},
        now: () => now,
        // Ba tệp WAV của phiên không bao giờ tải lên được.
        sessionUploadPending: (_) => true,
        log: logs.add,
      );
      await queue.enqueue(SelfReport(
        sessionId: 's1',
        moodSelfRating: 2,
        otherSpeaker: OtherSpeakerReport.no,
        answeredAt: answered,
      ));

      now = answered.add(const Duration(days: 6, hours: 23));
      await queue.flush();
      expect(queue.jobs, hasLength(1), reason: 'still inside 7 days');
      expect(logs, isEmpty);

      now = answered.add(const Duration(days: 7, minutes: 1));
      await queue.flush();
      expect(queue.jobs, isEmpty);
      expect(calls, 0);
      expect(logs.single, contains('s1'));
      expect(logs.single, contains('7 days'));
      queue.dispose();
    });

    test('pending self-report comes back within 60 minutes only', () async {
      SharedPreferences.setMockInitialValues({});
      final storage = StorageService.instance;
      final ended = DateTime(2026, 12, 15, 9);
      await storage.setPendingSelfReport('s1', ended);

      final within = await storage.pendingSelfReport(
          now: ended.add(const Duration(minutes: 59)));
      expect(within?.sessionId, 's1');

      final late = await storage.pendingSelfReport(
          now: ended.add(const Duration(minutes: 61)));
      expect(late, isNull);
      // Quá hạn thì đã bị xoá, không hỏi bù về sau.
      expect(
          await storage.pendingSelfReport(
              now: ended.add(const Duration(minutes: 1))),
          isNull);
    });

    test('submitting clears the pending marker', () async {
      SharedPreferences.setMockInitialValues({});
      final storage = StorageService.instance;
      final now = DateTime.now();
      await storage.setPendingSelfReport('s1', now);
      final queue = SelfReportQueue(
        client: MockClient((_) async => http.Response('{}', 201)),
        isOnline: () async => false,
        token: () => 'tok',
        onUnauthorized: () async {},
      );
      await submitSelfReport(
        SelfReport(
            sessionId: 's1',
            moodSelfRating: 3,
            otherSpeaker: OtherSpeakerReport.unsure,
            answeredAt: now),
        queue: queue,
        storage: storage,
      );
      expect(queue.jobs, hasLength(1));
      expect(await storage.pendingSelfReport(), isNull);
    });
  });
}
