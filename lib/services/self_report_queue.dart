import 'dart:async';
import 'dart:convert';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../config.dart';
import 'auth_service.dart';
import 'upload_queue.dart';

/// Thang tự chấm khí sắc đang dùng; đổi câu chữ hay thang thì tăng phiên bản.
const String moodScaleVersion = 'mood-0-10-v1';

/// Câu trả lời "Có người khác nói trong lúc thu không?".
enum OtherSpeakerReport { no, yesLittle, yesMuch, unsure }

extension OtherSpeakerReportCode on OtherSpeakerReport {
  /// Giá trị gửi lên `other_speaker_report`.
  String get code => switch (this) {
        OtherSpeakerReport.no => 'no',
        OtherSpeakerReport.yesLittle => 'yes_little',
        OtherSpeakerReport.yesMuch => 'yes_much',
        OtherSpeakerReport.unsure => 'unsure',
      };

  String get label => switch (this) {
        OtherSpeakerReport.no => 'No',
        OtherSpeakerReport.yesLittle => 'Yes, a little',
        OtherSpeakerReport.yesMuch => 'Yes, a lot',
        OtherSpeakerReport.unsure => 'Not sure',
      };
}

/// Bản tự báo cáo chờ phiên lên server lâu nhất bấy nhiêu, rồi bị bỏ.
const Duration selfReportMaxAge = Duration(days: 7);

/// Khoảng chờ dài nhất giữa hai lần thử.
const Duration maxSelfReportBackoff = Duration(minutes: 30);

/// Một bản tự báo cáo sau phiên (WP2 bản 4.1 mục 4).
class SelfReport {
  final String sessionId;
  final int moodSelfRating;
  final OtherSpeakerReport otherSpeaker;
  final DateTime answeredAt;

  int attempts;
  DateTime? nextAttemptAt;
  String? lastError;

  SelfReport({
    required this.sessionId,
    required this.moodSelfRating,
    required this.otherSpeaker,
    required this.answeredAt,
    this.attempts = 0,
    this.nextAttemptAt,
    this.lastError,
  }) : assert(moodSelfRating >= 0 && moodSelfRating <= 10);

  /// Thân `POST /v1/self-reports`.
  Map<String, dynamic> toBody() => {
        'session_id': sessionId,
        'mood_self_rating': moodSelfRating,
        'other_speaker_report': otherSpeaker.code,
        'rating_scale_version': moodScaleVersion,
        'answered_at_utc': answeredAt.toUtc().toIso8601String(),
      };

  bool isDue(DateTime now) =>
      nextAttemptAt == null || now.isAfter(nextAttemptAt!);

  /// Quá [selfReportMaxAge] kể từ lúc trả lời: phiên coi như không bao giờ
  /// lên server, bỏ bản tự báo cáo.
  bool isExpired(DateTime now) => now.difference(answeredAt) > selfReportMaxAge;

  /// Backoff như hàng đợi phiên (2s, 4s, 8s...) nhưng chặn trên ở
  /// [maxSelfReportBackoff], vì lỗi tạm thời được thử lại tới hết 7 ngày.
  Duration get backoff {
    final d = AppConfig.retryBaseDelay * (1 << attempts.clamp(0, 20));
    return d > maxSelfReportBackoff ? maxSelfReportBackoff : d;
  }

  Map<String, dynamic> toJson() => {
        ...toBody(),
        'attempts': attempts,
        'next_attempt_at': nextAttemptAt?.toIso8601String(),
        'last_error': lastError,
      };

  factory SelfReport.fromJson(Map<String, dynamic> j) => SelfReport(
        sessionId: j['session_id'] as String,
        moodSelfRating: j['mood_self_rating'] as int,
        otherSpeaker: OtherSpeakerReport.values.firstWhere(
          (o) => o.code == j['other_speaker_report'],
          orElse: () => OtherSpeakerReport.unsure,
        ),
        answeredAt: DateTime.parse(j['answered_at_utc'] as String),
        attempts: j['attempts'] as int? ?? 0,
        nextAttemptAt: j['next_attempt_at'] == null
            ? null
            : DateTime.parse(j['next_attempt_at'] as String),
        lastError: j['last_error'] as String?,
      );
}

/// Hàng đợi riêng cho tự báo cáo, cùng cơ chế thử lại với [UploadQueue]:
/// tồn tại qua lần khởi động app, backoff luỹ thừa, chạy lại khi có mạng.
///
/// Tách khỏi hàng đợi phiên vì tự báo cáo là nhãn, phải đi đường riêng và
/// không bao giờ lẫn vào metadata hay vector đặc trưng của phiên.
class SelfReportQueue extends ChangeNotifier {
  SelfReportQueue({
    http.Client? client,
    Future<bool> Function()? isOnline,
    String? Function()? token,
    Future<void> Function()? onUnauthorized,
    DateTime Function()? now,
    bool Function(String sessionId)? sessionUploadPending,
    void Function(String message)? log,
  })  : _client = client,
        _log = log ?? _defaultLog,
        _sessionUploadPending = sessionUploadPending ?? _defaultUploadPending,
        _isOnline = isOnline ?? _defaultOnline,
        _token = token ?? _defaultToken,
        _onUnauthorized = onUnauthorized ?? AuthService.instance.signOut,
        _now = now ?? DateTime.now;

  static final SelfReportQueue instance = SelfReportQueue();

  static const _kQueue = 'self_report_queue_v1';

  final http.Client? _client;
  final Future<bool> Function() _isOnline;
  final String? Function() _token;
  final Future<void> Function() _onUnauthorized;
  final DateTime Function() _now;
  final bool Function(String sessionId) _sessionUploadPending;
  final void Function(String message) _log;

  final List<SelfReport> _jobs = [];
  Future<void>? _running;
  StreamSubscription<List<ConnectivityResult>>? _connSub;
  Timer? _retryTimer;

  List<SelfReport> get jobs => List.unmodifiable(_jobs);
  int get pendingCount => _jobs.length;

  static void _defaultLog(String message) =>
      debugPrint('[self-report] $message');

  static Future<bool> _defaultOnline() async {
    final c = await Connectivity().checkConnectivity();
    return c.any((r) => r != ConnectivityResult.none);
  }

  /// Phiên còn nằm trong hàng đợi tải lên (kể cả đã hết lượt thử): server
  /// chưa có phiên thì chưa nhận tự báo cáo của nó.
  static bool _defaultUploadPending(String sessionId) =>
      UploadQueue.instance.jobs.any((j) => j.id == sessionId);

  static String? _defaultToken() =>
      AuthService.instance.isSignedIn ? AuthService.instance.token : null;

  /// Gọi một lần lúc khởi động app.
  Future<void> start() async {
    await load();
    _connSub = Connectivity().onConnectivityChanged.listen((results) {
      if (results.any((r) => r != ConnectivityResult.none)) {
        unawaited(flush());
      }
    });
    unawaited(flush());
  }

  @override
  void dispose() {
    _connSub?.cancel();
    _retryTimer?.cancel();
    super.dispose();
  }

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getStringList(_kQueue) ?? [];
    _jobs
      ..clear()
      ..addAll(raw.map(
          (s) => SelfReport.fromJson(jsonDecode(s) as Map<String, dynamic>)));
    notifyListeners();
  }

  Future<void> _save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(
        _kQueue, _jobs.map((j) => jsonEncode(j.toJson())).toList());
    notifyListeners();
  }

  /// Lưu vào hàng đợi rồi thử gửi ngay. Trả về khi đã lưu, không đợi mạng.
  Future<void> enqueue(SelfReport report) async {
    // Một phiên chỉ có một bản tự báo cáo.
    _jobs.removeWhere((j) => j.sessionId == report.sessionId);
    _jobs.add(report);
    await _save();
    unawaited(flush());
  }

  /// Chỉ một lượt chạy một lúc: đang có lượt thì trả về chính lượt đó.
  /// enqueue gọi flush không đợi, nên hai lượt chồng nhau sẽ gửi một bản
  /// hai lần.
  Future<void> flush() =>
      _running ??= _flushOnce().whenComplete(() => _running = null);

  Future<void> _flushOnce() async {
    if (_token() == null) return;
    if (!await _isOnline()) return;
    try {
      for (final job in List<SelfReport>.from(_jobs)) {
        if (job.isExpired(_now())) {
          _jobs.remove(job);
          _log('dropped ${job.sessionId}: session not uploaded within '
              '${selfReportMaxAge.inDays} days (last error: '
              '${job.lastError ?? 'none'})');
          await _save();
          continue;
        }
        if (!job.isDue(_now())) continue;
        // Server chỉ nhận tự báo cáo cho phiên đã có (khoá ngoại tới
        // `sessions`). Chờ ba tệp WAV tải xong; UploadQueue gọi lại flush.
        if (_sessionUploadPending(job.sessionId)) continue;
        final result = await _attempt(job);
        switch (result) {
          case _Result.sent:
            _jobs.remove(job);
          case _Result.drop:
            _jobs.remove(job);
            _log('dropped ${job.sessionId}: ${job.lastError}');
          case _Result.failed:
          case _Result.stop:
            job.attempts += 1;
            job.nextAttemptAt = _now().add(job.backoff);
        }
        await _save();
        if (result == _Result.stop) break;
      }
    } finally {
      _scheduleRetry();
    }
  }

  /// Lỗi server (5xx) không kéo theo đổi mạng, nên tự hẹn lần thử kế tiếp
  /// theo backoff thay vì đợi lần mở app sau.
  void _scheduleRetry() {
    _retryTimer?.cancel();
    final due = _jobs
        .where((j) => j.nextAttemptAt != null)
        .map((j) => j.nextAttemptAt!)
        .fold<DateTime?>(null, (a, b) => a == null || b.isBefore(a) ? b : a);
    if (due == null) return;
    var wait = due.difference(_now());
    if (wait.isNegative) wait = Duration.zero;
    _retryTimer = Timer(wait + const Duration(milliseconds: 100), () {
      unawaited(flush());
    });
  }

  Future<_Result> _attempt(SelfReport job) async {
    final client = _client ?? http.Client();
    try {
      final response = await client
          .post(
            Uri.parse('${AppConfig.apiBaseUrl}/v1/self-reports'),
            headers: {
              'Authorization': 'Bearer ${_token()}',
              'Content-Type': 'application/json',
            },
            body: jsonEncode(job.toBody()),
          )
          .timeout(const Duration(seconds: 30));

      // 409: server đã có bản tự báo cáo cho phiên này.
      if ((response.statusCode >= 200 && response.statusCode < 300) ||
          response.statusCode == 409) {
        return _Result.sent;
      }
      if (response.statusCode == 404) {
        // Server chưa có phiên: thử lại theo backoff, không bỏ ngay.
        job.lastError = 'Session not on server yet';
        return _Result.failed;
      }
      if (response.statusCode == 401) {
        job.lastError = 'Signed out';
        await _onUnauthorized();
        return _Result.stop;
      }
      // 403 (phiên của người khác), 422 (giá trị sai) và các 4xx khác: gửi
      // lại y nguyên cũng bị từ chối, nên dừng hẳn. 408/429 là tạm thời.
      final code = response.statusCode;
      if (code >= 400 && code < 500 && code != 408 && code != 429) {
        job.lastError = 'Server rejected ($code): ${_short(response.body)}';
        return _Result.drop;
      }
      job.lastError = 'Server error (${response.statusCode})';
      return _Result.failed;
    } catch (_) {
      job.lastError = 'Could not connect';
      return _Result.failed;
    } finally {
      if (_client == null) client.close();
    }
  }

  Future<void> clear() async {
    _retryTimer?.cancel();
    _jobs.clear();
    await _save();
  }
}

String _short(String body) =>
    body.length <= 200 ? body : '${body.substring(0, 200)}…';

/// sent: server đã nhận. failed: thử lại sau. drop: bỏ hẳn, ghi log.
/// stop: dừng lượt flush này (mất đăng nhập).
enum _Result { sent, failed, drop, stop }
