import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:uuid/uuid.dart';

import '../config.dart';
import '../models/models.dart';
import '../services/audio_metrics.dart';
import '../services/auth_service.dart';
import '../services/device_context.dart';
import '../services/quality_gate.dart';
import '../services/recorder_service.dart';
import '../services/session_commit.dart';
import '../services/session_config.dart';
import '../services/session_metadata.dart';
import '../services/storage_service.dart';
import '../services/upload_queue.dart';
import '../theme/app_theme.dart';
import '../widgets/recording_visuals.dart';
import 'self_report_screen.dart';

/// Một phiên thu ba phần (WP2 mục 2):
///
///  A. `part_a_sec` giây im lặng — đo nền nhiễu;
///  B. đọc văn bản cố định — cùng một đoạn cho mọi người, mọi phiên;
///  C. nói tự do theo lời nhắc của hôm nay.
///
/// Mỗi phần là một file riêng. App đếm tiếng nói thật theo thời gian thực
/// (VAD chỉ để đếm, không để cắt); nút hoàn tất chỉ bật khi phần C đã đủ.
/// Dừng sớm thì phiên vẫn được lưu kèm cờ, không bỏ.
///
/// Màn hình này không hiển thị điểm, nhãn hay mức rủi ro ở bất kỳ bước nào.
///
/// Bản nội bộ (WP2 bản 4.1): màn mở đầu thêm bối cảnh đợt thu, phiên im lặng
/// vẫn được gửi, và máy cầm tay trong phiên hằng ngày hỏi tự chấm sau phiên.
class SessionScreen extends StatefulWidget {
  /// Mặc định theo cờ build; test truyền thẳng để thử cả hai bản.
  final bool internalCampaign;

  const SessionScreen({
    super.key,
    this.internalCampaign = AppConfig.internalCampaign,
  });

  @override
  State<SessionScreen> createState() => _SessionScreenState();
}

/// Nút hoàn tất phần C có bật không.
///
/// Bản thường: chỉ khi phần C đã đủ tiếng nói (mục 2.4).
///
/// Bản nội bộ: luôn bật. Nhiều máy thu cùng một lời nói và được bấm "xong"
/// cùng lúc (bản 4.1 mục 1); máy đặt xa thu nhỏ, bộ đếm của nó có thể không
/// bao giờ đủ. Phiên ngắn vẫn bị gắn cờ khi đo trên file.
bool canFinishPartC({
  required SessionConfig config,
  required bool internalCampaign,
  required double partCSpeechSec,
  required double totalSpeechSec,
}) {
  if (internalCampaign) return true;
  return partCSpeechSec >= config.partCMinSpeechSec &&
      totalSpeechSec >= config.minSpeechSec;
}

/// Dòng đếm giây tiếng nói trên màn phần B và C.
///
/// Bản nội bộ thêm "enough" khi B + C đạt min_speech_sec: nút Finish luôn
/// bấm được, nên người thu dựa vào dòng này để biết máy cầm tay đã đủ chưa.
String speechCounterLabel({
  required double speechSec,
  required double minSpeechSec,
  required bool internalCampaign,
}) {
  final base =
      'Speaking time ${speechSec.round()} s of ${minSpeechSec.round()} s';
  if (internalCampaign && speechSec >= minSpeechSec) return '$base · enough';
  return base;
}

enum _Stage {
  intro,
  partA,
  partB,
  partCReady,
  partC,
  analyzing,
  selfReport,
  saved,
  rejected,
}

class _SessionScreenState extends State<SessionScreen> {
  final _recorder = RecorderService.instance;
  final _storage = StorageService.instance;

  _Stage _stage = _Stage.intro;
  RecordingContext _context = RecordingContext.home;
  CaptureContext _capture = CaptureContext.release;
  SessionConfig? _config;
  bool _loadingConfig = true;
  String? _errorMessage;

  late String _sessionId;
  late Directory _dir;
  late MicSource _mic;
  late SessionPrompt _prompt;
  final Map<TaskPart, String> _paths = {};
  final Map<TaskPart, DateTime> _startedAt = {};

  StreamSubscription<double>? _dbSub;
  Timer? _ticker;
  Duration _elapsed = Duration.zero;
  final List<double> _waveLevels = [];
  final List<double> _partALevels = [];
  double _noiseFloorDb = AudioMetrics.dbFloor;
  LiveSpeechCounter? _bCounter;
  LiveSpeechCounter? _cCounter;
  bool _busy = false;

  GateResult? _gate;
  int _sessionCount = 0;

  bool get _internal => widget.internalCampaign;

  @override
  void initState() {
    super.initState();
    _loadConfig();
  }

  @override
  void dispose() {
    _dbSub?.cancel();
    _ticker?.cancel();
    if (_recorder.isRecording) _recorder.cancel();
    super.dispose();
  }

  Future<void> _loadConfig() async {
    final results = await Future.wait([
      SessionConfigService.instance.load(),
      _storage.recordingContext(),
      _storage.captureContext(),
    ]);
    if (!mounted) return;
    final config = results[0] as SessionConfig?;
    var capture = results[2] as CaptureContext;
    // Phòng hay ô đã nhớ mà server không còn liệt kê thì bắt chọn lại.
    bool listed(List<CampaignOption>? options, String? id) =>
        id != null && (options?.any((o) => o.id == id) ?? false);
    capture = CaptureContext(
      sessionKind: capture.sessionKind,
      deviceRole: capture.deviceRole,
      roomId: listed(config?.rooms, capture.roomId) ? capture.roomId : null,
      cellId: listed(config?.cells, capture.cellId) ? capture.cellId : null,
    );
    setState(() {
      _config = config;
      _context = results[1] as RecordingContext;
      if (_internal) _capture = capture;
      _loadingConfig = false;
    });
  }

  // ---------------------------------------------------------------------------
  // Luồng thu
  // ---------------------------------------------------------------------------

  Future<void> _begin() async {
    if (!_canStart || _busy) return;
    final config = _config!;
    setState(() {
      _busy = true;
      _errorMessage = null;
    });

    if (!await _recorder.ensurePermission()) {
      setState(() {
        _busy = false;
        _errorMessage = 'Microphone access is needed to record the session.';
      });
      return;
    }

    await _storage.setRecordingContext(_context);
    if (_internal) await _storage.setCaptureContext(_capture);
    _mic = await DeviceContext.instance.pickMicSource();
    _sessionId = const Uuid().v4();
    _dir = await RecorderService.sessionDirectory(_sessionId);
    _prompt = config.promptFor(DateTime.now());

    _busy = false;
    await _startPart(TaskPart.a);
    if (!mounted || _stage != _Stage.partA) return;

    // Phần A tự kết thúc sau đúng `part_a_sec` giây.
    final ms = (config.partASec * 1000).round();
    Timer(Duration(milliseconds: ms), () async {
      if (!mounted || _stage != _Stage.partA) return;
      await _stopPart();
      _noiseFloorDb = LiveSpeechCounter.floorFrom(_partALevels);
      _bCounter = LiveSpeechCounter(_noiseFloorDb);
      await _startPart(TaskPart.b);
    });
  }

  Future<void> _startPart(TaskPart part) async {
    final path = '${_dir.path}/part_${part.code}.wav';
    try {
      await _recorder.start(path, _mic);
    } catch (e) {
      debugPrint('Recording start error: $e');
      await _abandon();
      if (!mounted) return;
      setState(() {
        _stage = _Stage.intro;
        _errorMessage = 'Recording could not start. Please try again.';
      });
      return;
    }
    _paths[part] = path;
    _startedAt[part] = DateTime.now();
    _elapsed = Duration.zero;
    _waveLevels.clear();

    _dbSub = _recorder.dbStream.listen((db) {
      if (!mounted) return;
      setState(() {
        switch (part) {
          case TaskPart.a:
            _partALevels.add(db);
          case TaskPart.b:
            _bCounter?.add(db);
          case TaskPart.c:
            _cCounter?.add(db);
        }
        _waveLevels.add(((db + 60) / 60).clamp(0.0, 1.0));
        if (_waveLevels.length > 60) _waveLevels.removeAt(0);
      });
    });
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() => _elapsed += const Duration(seconds: 1));
    });

    setState(() {
      _stage = switch (part) {
        TaskPart.a => _Stage.partA,
        TaskPart.b => _Stage.partB,
        TaskPart.c => _Stage.partC,
      };
    });
  }

  Future<void> _stopPart() async {
    await _dbSub?.cancel();
    _dbSub = null;
    _ticker?.cancel();
    await _recorder.stop();
  }

  Future<void> _finishReading() async {
    if (_busy) return;
    _busy = true;
    await _stopPart();
    _cCounter = LiveSpeechCounter(_noiseFloorDb);
    _busy = false;
    if (mounted) setState(() => _stage = _Stage.partCReady);
  }

  Future<void> _finishSession({bool stoppedEarly = false}) async {
    if (_busy) return;
    _busy = true;
    if (_recorder.isRecording) await _stopPart();
    if (mounted) setState(() => _stage = _Stage.analyzing);

    // Phần chưa kịp thu (dừng sớm) được ghi thành WAV rỗng để phiên vẫn đủ
    // ba file, kèm cờ `stopped_early`.
    for (final part in TaskPart.values) {
      if (_paths.containsKey(part)) continue;
      final path = '${_dir.path}/part_${part.code}.wav';
      await File(path).writeAsBytes(AudioMetrics.emptyWav());
      _paths[part] = path;
      _startedAt[part] = DateTime.now();
    }

    final config = _config!;
    final SessionMetrics metrics;
    try {
      metrics = await compute(
        AudioMetrics.measureSessionFiles,
        {for (final e in _paths.entries) e.key.code: e.value},
      );
    } catch (e) {
      debugPrint('Measuring failed: $e');
      await _abandon();
      if (!mounted) return;
      setState(() {
        _busy = false;
        _stage = _Stage.intro;
        _errorMessage = 'The recording could not be read. Please try again.';
      });
      return;
    }

    final gate = QualityGate.evaluate(
      metrics: metrics,
      config: config,
      unprocessedSource: _mic.unprocessed,
      stoppedEarly: stoppedEarly,
    );

    final endedAt = DateTime.now();
    final device = await DeviceContext.instance.info();
    final deviceId = await DeviceContext.instance.deviceId();
    final startA = _startedAt[TaskPart.a]!;
    final metadata = buildSessionMetadata(
      sessionId: _sessionId,
      userId: AuthService.instance.userId ?? '',
      startedAt: _startedAt,
      timezone: DeviceContext.timezone(startA),
      textId: config.textId,
      promptId: _prompt.id,
      device: device,
      deviceId: deviceId,
      mic: _mic,
      context: _context,
      metrics: metrics,
      belowThreshold: gate.belowThreshold,
      qualityFlags: gate.flags,
      capture: _capture,
      internalCampaign: _internal,
    );

    // Im lặng gần như toàn bộ: bản thường xoá phiên; bản nội bộ vẫn gửi kèm
    // cờ `rejected_silent`. Cả hai đều không tính vào lịch.
    final outcome = await commitSession(
      gate: gate,
      internalCampaign: _internal,
      local: LocalSession(
        id: _sessionId,
        recordedAt: startA,
        speechSec: gate.speechSec,
        minSpeechSec: config.minSpeechSec,
        qualityFlags: gate.flags,
        sessionKind: _capture.sessionKind?.name,
        deviceRole: _capture.deviceRole?.name,
      ),
      job: UploadJob(
        id: _sessionId,
        audioPaths: {for (final e in _paths.entries) e.key.code: e.value},
        metadataJson: jsonEncode(metadata),
        recordedAt: startA,
      ),
      saveLocal: _storage.saveSession,
      enqueue: UploadQueue.instance.enqueue,
      discard: _abandon,
    );

    if (outcome != CommitOutcome.saved) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _gate = gate;
        _stage = _Stage.rejected;
      });
      return;
    }

    final count = (await _storage.loadSessions()).length;
    final ask = shouldAskSelfReport(
      internalCampaign: _internal,
      context: _capture,
      releaseEnabled: AppConfig.selfReportInRelease,
    );
    // Ghi trước khi hiện màn tự chấm: app bị đóng giữa chừng thì lần mở sau
    // (trong 60 phút) còn hỏi lại được.
    if (ask) await _storage.setPendingSelfReport(_sessionId, endedAt);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _gate = gate;
      _sessionCount = count;
      _stage = ask ? _Stage.selfReport : _Stage.saved;
    });
  }

  /// Bỏ phiên chưa lưu: chỉ dùng khi không có gì để đo (dừng trong phần A,
  /// phiên im lặng, lỗi thu).
  Future<void> _abandon() async {
    await _dbSub?.cancel();
    _ticker?.cancel();
    if (_recorder.isRecording) await _recorder.cancel();
    try {
      if (await _dir.exists()) {
        await _dir.delete(recursive: true);
      }
    } catch (_) {}
  }

  Future<void> _onClose() async {
    switch (_stage) {
      case _Stage.intro:
      case _Stage.saved:
      case _Stage.rejected:
        Navigator.of(context).pop(_stage == _Stage.saved);
        return;
      case _Stage.analyzing:
      case _Stage.selfReport:
        // Không có nút bỏ qua tự chấm.
        return;
      case _Stage.partA:
        await _abandon();
        if (mounted) Navigator.of(context).pop(false);
        return;
      case _Stage.partB:
      case _Stage.partCReady:
      case _Stage.partC:
        final stop = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('End the session now?',
                style: TextStyle(fontSize: 17)),
            content: const Text(
              'What you have recorded so far will still be saved.',
              style: TextStyle(fontSize: 13),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(context).pop(false),
                child: const Text('Keep going'),
              ),
              TextButton(
                onPressed: () => Navigator.of(context).pop(true),
                child: const Text('End and save'),
              ),
            ],
          ),
        );
        if (stop == true) await _finishSession(stoppedEarly: true);
    }
  }

  // ---------------------------------------------------------------------------
  // Giao diện
  // ---------------------------------------------------------------------------

  double get _speechSoFar =>
      (_bCounter?.speechSec ?? 0) + (_cCounter?.speechSec ?? 0);

  bool get _partCEnough {
    final c = _config;
    if (c == null) return false;
    return canFinishPartC(
      config: c,
      internalCampaign: _internal,
      partCSpeechSec: _cCounter?.speechSec ?? 0,
      totalSpeechSec: _speechSoFar,
    );
  }

  bool get _liveNoisy {
    final c = _config;
    final counter = _stage == _Stage.partC ? _cCounter : _bCounter;
    final snr = counter?.liveSnrDb;
    return c != null && snr != null && snr < c.minSnrDb;
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _onClose();
      },
      child: Scaffold(
        body: SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _topBar(),
                const SizedBox(height: 16),
                Expanded(child: _body()),
                if (_errorMessage != null) ...[
                  _banner(_errorMessage!),
                  const SizedBox(height: 12),
                ],
                // Màn tự chấm có nút gửi riêng.
                if (_stage != _Stage.selfReport) _actions(),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _topBar() {
    final step = switch (_stage) {
      _Stage.partA => 0,
      _Stage.partB => 1,
      _Stage.partCReady || _Stage.partC => 2,
      _ => -1,
    };
    return Row(
      children: [
        IconButton(
          onPressed: _stage == _Stage.analyzing || _stage == _Stage.selfReport
              ? null
              : _onClose,
          icon: const Icon(Icons.close, size: 20),
        ),
        const SizedBox(width: 4),
        Expanded(
          child: Row(
            children: List.generate(3, (i) {
              final done = step > i ||
                  _stage == _Stage.saved ||
                  _stage == _Stage.selfReport;
              final active = step == i;
              return Expanded(
                child: Container(
                  height: 4,
                  margin: EdgeInsets.only(right: i == 2 ? 0 : 4),
                  decoration: BoxDecoration(
                    color: done
                        ? AppColors.blueMid
                        : active
                            ? AppColors.bluePale
                            : AppColors.coolTrack,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              );
            }),
          ),
        ),
        const SizedBox(width: 12),
      ],
    );
  }

  Widget _body() {
    return switch (_stage) {
      _Stage.intro => _intro(),
      _Stage.partA => _partA(),
      _Stage.partB => _partB(),
      _Stage.partCReady || _Stage.partC => _partC(),
      _Stage.analyzing => const Center(child: CircularProgressIndicator()),
      _Stage.selfReport => SelfReportForm(
          sessionId: _sessionId,
          onSubmitted: () {
            if (mounted) setState(() => _stage = _Stage.saved);
          },
        ),
      _Stage.saved => _saved(),
      _Stage.rejected => _rejected(),
    };
  }

  Widget _intro() {
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    return ListView(
      children: [
        const Text("Today's session", style: TextStyle(fontSize: 22)),
        const SizedBox(height: 8),
        Text(
          'Three short steps, about two minutes in total. '
          'Find a quiet spot and hold the phone about a hand-width from your mouth.',
          style: TextStyle(fontSize: 13, height: 1.5, color: muted),
        ),
        const SizedBox(height: 20),
        _stepRow(Icons.volume_off_outlined, '1. ${_quietLabel()}',
            'We measure the background sound of the room.'),
        _stepRow(Icons.menu_book_outlined, '2. Read a short passage',
            'The same passage every time, at your normal pace.'),
        _stepRow(Icons.record_voice_over_outlined, '3. Talk freely',
            'Answer a simple everyday question in your own words.'),
        const SizedBox(height: 20),
        Text('Where are you recording?',
            style: TextStyle(fontSize: 13, color: muted)),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          children: RecordingContext.values
              .map((c) => ChoiceChip(
                    label: Text(c.label),
                    selected: _context == c,
                    onSelected: (_) => setState(() => _context = c),
                  ))
              .toList(),
        ),
        if (_internal) ..._campaignPicker(),
        if (!_loadingConfig && _config == null) ...[
          const SizedBox(height: 20),
          _banner('The session setup could not be downloaded. '
              'Please connect to the internet once, then try again.'),
        ],
      ],
    );
  }

  /// "10 seconds of quiet": số giây lấy từ `part_a_sec` của server (mọi bản).
  String _quietLabel() {
    final c = _config;
    if (c == null) return 'A few seconds of quiet';
    final n = c.partASec.round();
    final word = n == 1 ? 'second' : 'seconds';
    return '$n $word of quiet';
  }

  /// Bản nội bộ: đủ bốn trường bối cảnh và server có danh sách phòng, ô.
  bool get _canStart {
    final c = _config;
    if (_loadingConfig || c == null) return false;
    if (!_internal) return true;
    return c.hasCampaignLists && _capture.isComplete;
  }

  /// Bối cảnh thu của đợt thu nội bộ (WP2 bản 4.1 mục 2). Chỉ chọn từ danh
  /// sách, không cho gõ tay.
  List<Widget> _campaignPicker() {
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    final c = _config;
    Widget label(String text) => Padding(
          padding: const EdgeInsets.only(top: 18, bottom: 8),
          child: Text(text, style: TextStyle(fontSize: 13, color: muted)),
        );
    Widget chips<T>(List<T> values, T? selected, String Function(T) text,
            String Function(T) key, void Function(T) pick) =>
        Wrap(
          spacing: 8,
          runSpacing: 4,
          children: values
              .map((v) => ChoiceChip(
                    key: ValueKey(key(v)),
                    label: Text(text(v)),
                    selected: selected == v,
                    onSelected: (_) => setState(() => pick(v)),
                  ))
              .toList(),
        );

    final widgets = <Widget>[
      label('Session type'),
      chips<SessionKind>(
          SessionKind.values,
          _capture.sessionKind,
          (k) => k.label,
          (k) => 'kind_${k.name}',
          (k) => _capture = _capture.copyWith(sessionKind: k)),
      label('Phone position'),
      chips<DeviceRole>(
          DeviceRole.values,
          _capture.deviceRole,
          (r) => r.label,
          (r) => 'role_${r.name}',
          (r) => _capture = _capture.copyWith(deviceRole: r)),
    ];
    if (_loadingConfig || c == null) return widgets;
    if (!c.hasCampaignLists) {
      return [
        ...widgets,
        const SizedBox(height: 18),
        _banner('Campaign config missing'),
      ];
    }
    return [
      ...widgets,
      label('Room'),
      chips<String>(
          c.rooms!.map((o) => o.id).toList(),
          _capture.roomId,
          (id) => c.rooms!.firstWhere((o) => o.id == id).label,
          (id) => 'room_$id',
          (id) => _capture = _capture.copyWith(roomId: id)),
      label('Condition'),
      chips<String>(
          c.cells!.map((o) => o.id).toList(),
          _capture.cellId,
          (id) => c.cells!.firstWhere((o) => o.id == id).label,
          (id) => 'cell_$id',
          (id) => _capture = _capture.copyWith(cellId: id)),
    ];
  }

  Widget _stepRow(IconData icon, String title, String body) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 36,
            height: 36,
            decoration: BoxDecoration(
              color: AppColors.blueTint,
              borderRadius: BorderRadius.circular(11),
            ),
            child: Icon(icon, size: 18, color: AppColors.blueDeep),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: const TextStyle(fontSize: 14)),
                const SizedBox(height: 2),
                Text(body,
                    style: TextStyle(
                        fontSize: 12,
                        color: Theme.of(context).colorScheme.onSurfaceVariant)),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _partA() {
    final total = _config!.partASec.round();
    final left = (total - _elapsed.inSeconds).clamp(0, total);
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        const Text('Please stay quiet',
            textAlign: TextAlign.center, style: TextStyle(fontSize: 22)),
        const SizedBox(height: 10),
        Text(
          'Measuring the background sound of the room…',
          textAlign: TextAlign.center,
          style: TextStyle(
              fontSize: 13,
              color: Theme.of(context).colorScheme.onSurfaceVariant),
        ),
        const SizedBox(height: 32),
        Text('$left',
            style: const TextStyle(fontSize: 48, color: AppColors.blueDeep)),
      ],
    );
  }

  Widget _partB() {
    final c = _config!;
    return ListView(
      children: [
        _partLabel('Step 2 of 3', 'Read this aloud at your normal pace'),
        const SizedBox(height: 14),
        Container(
          padding: const EdgeInsets.all(18),
          decoration: BoxDecoration(
            color: Theme.of(context).colorScheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(AppRadius.structuredCard),
          ),
          child:
              Text(c.text, style: const TextStyle(fontSize: 18, height: 1.6)),
        ),
        const SizedBox(height: 18),
        _liveStatus(),
      ],
    );
  }

  Widget _partC() {
    final ready = _stage == _Stage.partCReady;
    return ListView(
      children: [
        _partLabel('Step 3 of 3', 'Talk freely about this'),
        const SizedBox(height: 14),
        Container(
          padding: const EdgeInsets.all(18),
          decoration: BoxDecoration(
            color: Theme.of(context).colorScheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(AppRadius.structuredCard),
          ),
          child: Text(_prompt.text,
              style: const TextStyle(fontSize: 18, height: 1.5)),
        ),
        const SizedBox(height: 10),
        Text(
          'There is no right or wrong answer. Pauses are fine.',
          style: TextStyle(
              fontSize: 12,
              color: Theme.of(context).colorScheme.onSurfaceVariant),
        ),
        const SizedBox(height: 18),
        if (!ready) _liveStatus(),
      ],
    );
  }

  Widget _partLabel(String step, String title) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(step,
            style: TextStyle(
                fontSize: 11,
                color: Theme.of(context).colorScheme.onSurfaceVariant)),
        const SizedBox(height: 4),
        Text(title, style: const TextStyle(fontSize: 18)),
      ],
    );
  }

  /// Sóng, đồng hồ, số giây tiếng nói đã đếm và cảnh báo ồn — phần "cổng
  /// chất lượng chạy trực tiếp" của buổi demo (mục 13).
  Widget _liveStatus() {
    final c = _config!;
    final progress = (_speechSoFar / c.minSpeechSec).clamp(0.0, 1.0);
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    return Column(
      children: [
        LiveWaveform(
          levels: _waveLevels,
          palette: LiveWaveform.coolPalette,
          barCount: 5,
          maxHeight: 40,
          barWidth: 3,
        ),
        const SizedBox(height: 10),
        Text('Recording · ${formatDuration(_elapsed)}',
            style: TextStyle(fontSize: 12, color: muted)),
        const SizedBox(height: 14),
        LinearProgressIndicator(
          value: progress,
          minHeight: 6,
          borderRadius: BorderRadius.circular(3),
          backgroundColor: AppColors.coolTrack,
          color: AppColors.blueMid,
        ),
        const SizedBox(height: 6),
        Text(
          speechCounterLabel(
            speechSec: _speechSoFar,
            minSpeechSec: c.minSpeechSec,
            internalCampaign: _internal,
          ),
          key: const ValueKey('speech_counter'),
          style: TextStyle(
            fontSize: 12,
            color: _internal && _speechSoFar >= c.minSpeechSec
                ? Theme.of(context).colorScheme.primary
                : muted,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          'Room noise ${_noiseFloorDb.round()} dB',
          style: TextStyle(fontSize: 11, color: muted.withValues(alpha: 0.7)),
        ),
        if (_liveNoisy) ...[
          const SizedBox(height: 12),
          _banner('It seems noisy here. If you can, move somewhere quieter '
              'for your next session.'),
        ],
      ],
    );
  }

  Widget _saved() {
    final gate = _gate!;
    final tips = gate.flags.map(guidanceFor).whereType<String>().toList();
    final suggestNew = gate.flags.contains(QualityFlag.lowSnr) ||
        gate.flags.contains(QualityFlag.clipping);
    return ListView(
      children: [
        const SizedBox(height: 24),
        Container(
          width: 56,
          height: 56,
          decoration: const BoxDecoration(
              shape: BoxShape.circle, color: AppColors.blueTint),
          child: const Icon(Icons.check_rounded,
              color: AppColors.blueDeep, size: 28),
        ),
        const SizedBox(height: 16),
        const Text('Session saved, thank you',
            textAlign: TextAlign.center, style: TextStyle(fontSize: 20)),
        const SizedBox(height: 8),
        Text(
          'You have recorded $_sessionCount '
          '${_sessionCount == 1 ? 'session' : 'sessions'} so far.',
          textAlign: TextAlign.center,
          style: TextStyle(
              fontSize: 13,
              color: Theme.of(context).colorScheme.onSurfaceVariant),
        ),
        const SizedBox(height: 20),
        if (tips.isEmpty)
          _banner('Recording quality looked good.', positive: true)
        else
          ...tips.map((t) => Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: _banner(t),
              )),
        if (suggestNew) ...[
          const SizedBox(height: 8),
          Text(
            'This session is kept as it is. If you like, you can record one '
            'more new session after moving to a better spot.',
            textAlign: TextAlign.center,
            style: TextStyle(
                fontSize: 12,
                color: Theme.of(context).colorScheme.onSurfaceVariant),
          ),
        ],
      ],
    );
  }

  Widget _rejected() {
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        const Icon(Icons.mic_off_outlined, size: 40),
        const SizedBox(height: 16),
        const Text('We could not hear any speaking',
            textAlign: TextAlign.center, style: TextStyle(fontSize: 20)),
        const SizedBox(height: 8),
        Text(
          _internal
              ? 'This session does not count, but it has been kept for the '
                  'recording study. Please check that nothing is covering the '
                  'microphone, then start a new session.'
              : 'This session was not saved and does not count. Please check '
                  'that nothing is covering the microphone, then start a new '
                  'session.',
          textAlign: TextAlign.center,
          style: TextStyle(
              fontSize: 13,
              color: Theme.of(context).colorScheme.onSurfaceVariant),
        ),
      ],
    );
  }

  Widget _banner(String text, {bool positive = false}) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
      decoration: BoxDecoration(
        color: positive ? AppColors.greenTint : AppColors.amberTint,
        borderRadius: BorderRadius.circular(AppRadius.structuredButton),
      ),
      child: Text(
        text,
        textAlign: TextAlign.center,
        style: TextStyle(
          fontSize: 12,
          color: positive ? AppColors.greenDeep : const Color(0xFF633806),
        ),
      ),
    );
  }

  Widget _actions() {
    final (label, onPressed) = switch (_stage) {
      _Stage.intro => ('Start', (!_canStart || _busy) ? null : _begin),
      _Stage.partA => ('Measuring…', null),
      _Stage.partB => ("I've finished reading", _finishReading),
      _Stage.partCReady => ('Start talking', () => _startPart(TaskPart.c)),
      _Stage.partC => (
          _partCEnough ? 'Finish' : 'Keep talking a little more',
          _partCEnough ? () => _finishSession() : null,
        ),
      _Stage.analyzing || _Stage.selfReport => ('Saving…', null),
      _Stage.saved => ('Done', () => Navigator.of(context).pop(true)),
      _Stage.rejected => ('Close', () => Navigator.of(context).pop(false)),
    };

    return SizedBox(
      width: double.infinity,
      child: FilledButton(
        onPressed: onPressed,
        style: FilledButton.styleFrom(
          backgroundColor: AppColors.blueDeep,
          padding: const EdgeInsets.symmetric(vertical: 15),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(AppRadius.structuredButton),
          ),
          elevation: 0,
        ),
        child: Text(label, style: const TextStyle(fontSize: 14)),
      ),
    );
  }
}
