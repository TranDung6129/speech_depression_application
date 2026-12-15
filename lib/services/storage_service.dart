import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/models.dart';

/// Lưu trữ cục bộ: danh sách phiên đã thu và cài đặt nhắc.
///
/// Bản triển khai thật nên chuyển sang sqflite/Isar: số phiên tăng theo ngày.
class StorageService {
  StorageService._();
  static final StorageService instance = StorageService._();

  static const _kSessions = 'capture_sessions';
  static const _kReminderHour = 'reminder_hour';
  static const _kReminderMinute = 'reminder_minute';
  static const _kRecordingContext = 'recording_context';

  // Bối cảnh đợt thu, nhớ riêng từng trường theo máy (bản 4.1 mục 2).
  static const _kSessionKind = 'campaign_session_kind';
  static const _kDeviceRole = 'campaign_device_role';
  static const _kRoomId = 'campaign_room_id';
  static const _kCellId = 'campaign_cell_id';

  static const _kPendingSelfReport = 'pending_self_report';

  /// Quá thời gian này thì không hỏi bù: giá trị muộn không còn là khí sắc
  /// lúc thu (bản 4.1 mục 4).
  static const selfReportWindow = Duration(minutes: 60);

  // Khoá của bản app trước (nhật ký + đánh giá bốn câu), chỉ còn để dọn.
  static const _legacyKeys = [
    'journal_entries',
    'assessment_draft',
    'assessment_sessions',
    'assessment_interval_days',
  ];

  // getInstance() đã tự giữ một bản duy nhất; không giữ thêm ở đây để test
  // đặt lại được giá trị giả.
  Future<SharedPreferences> get _p => SharedPreferences.getInstance();

  // ---- Phiên ----

  Future<List<LocalSession>> loadSessions() async {
    final prefs = await _p;
    final raw = prefs.getStringList(_kSessions) ?? [];
    final sessions = raw
        .map((s) => LocalSession.fromJson(jsonDecode(s) as Map<String, dynamic>))
        .toList();
    sessions.sort((a, b) => b.recordedAt.compareTo(a.recordedAt));
    return sessions;
  }

  Future<void> saveSession(LocalSession session) async {
    final prefs = await _p;
    final raw = prefs.getStringList(_kSessions) ?? [];
    raw.add(jsonEncode(session.toJson()));
    await prefs.setStringList(_kSessions, raw);
  }

  Future<void> markUploaded(String sessionId) async {
    final prefs = await _p;
    final sessions = await loadSessions();
    await prefs.setStringList(
      _kSessions,
      sessions
          .map((s) => s.id == sessionId ? s.copyWith(uploaded: true) : s)
          .map((s) => jsonEncode(s.toJson()))
          .toList(),
    );
  }

  /// Ngày nào đã có phiên — dùng vẽ lịch. Chỉ hai trạng thái đã thu / chưa
  /// thu, không tô màu theo bất kỳ số đo nào.
  Future<Set<DateTime>> recordedDays() async {
    final sessions = await loadSessions();
    return sessions
        .where((s) => countsInCalendar(
              sessionKind: s.sessionKind,
              deviceRole: s.deviceRole,
              qualityFlags: s.qualityFlags,
            ))
        .map((s) =>
            DateTime(s.recordedAt.year, s.recordedAt.month, s.recordedAt.day))
        .toSet();
  }

  // ---- Cài đặt ----

  /// Giờ nhắc hằng ngày. Lịch mặc định là một phiên mỗi ngày, cùng khung giờ
  /// (mục 3). Khoảng cách thực tế giữa các phiên đọc từ timestamp, không suy
  /// ra từ cài đặt này.
  Future<(int, int)> reminderTime() async {
    final prefs = await _p;
    return (
      prefs.getInt(_kReminderHour) ?? 20,
      prefs.getInt(_kReminderMinute) ?? 0,
    );
  }

  Future<void> setReminderTime(int hour, int minute) async {
    final prefs = await _p;
    await prefs.setInt(_kReminderHour, hour);
    await prefs.setInt(_kReminderMinute, minute);
  }

  Future<RecordingContext> recordingContext() async {
    final prefs = await _p;
    final name = prefs.getString(_kRecordingContext);
    return RecordingContext.values.firstWhere(
      (c) => c.name == name,
      orElse: () => RecordingContext.home,
    );
  }

  Future<void> setRecordingContext(RecordingContext context) async {
    final prefs = await _p;
    await prefs.setString(_kRecordingContext, context.name);
  }

  /// Lựa chọn bối cảnh đợt thu lần trước trên máy này. Trường chưa từng
  /// chọn thì để trống, bắt người dùng chọn.
  Future<CaptureContext> captureContext() async {
    final prefs = await _p;
    T? byName<T extends Enum>(List<T> values, String key) {
      final name = prefs.getString(key);
      for (final v in values) {
        if (v.name == name) return v;
      }
      return null;
    }

    return CaptureContext(
      sessionKind: byName(SessionKind.values, _kSessionKind),
      deviceRole: byName(DeviceRole.values, _kDeviceRole),
      roomId: prefs.getString(_kRoomId),
      cellId: prefs.getString(_kCellId),
    );
  }

  Future<void> setCaptureContext(CaptureContext c) async {
    final prefs = await _p;
    Future<void> put(String key, String? value) async {
      if (value == null) {
        await prefs.remove(key);
      } else {
        await prefs.setString(key, value);
      }
    }

    await put(_kSessionKind, c.sessionKind?.name);
    await put(_kDeviceRole, c.deviceRole?.name);
    await put(_kRoomId, c.roomId);
    await put(_kCellId, c.cellId);
  }

  // ---- Phiên đang chờ tự chấm ----

  /// Ghi lại trước khi hiện màn tự chấm, để app bị đóng giữa chừng thì lần
  /// mở sau còn hỏi lại được.
  Future<void> setPendingSelfReport(String sessionId, DateTime endedAt) async {
    final prefs = await _p;
    await prefs.setString(
      _kPendingSelfReport,
      jsonEncode({
        'session_id': sessionId,
        'ended_at': endedAt.toUtc().toIso8601String(),
      }),
    );
  }

  Future<void> clearPendingSelfReport() async {
    final prefs = await _p;
    await prefs.remove(_kPendingSelfReport);
  }

  /// Phiên còn chờ tự chấm và chưa quá [selfReportWindow] kể từ khi phiên
  /// kết thúc. Quá hạn thì xoá luôn và trả `null`.
  Future<PendingSelfReport?> pendingSelfReport({DateTime? now}) async {
    final prefs = await _p;
    final raw = prefs.getString(_kPendingSelfReport);
    if (raw == null) return null;
    try {
      final j = jsonDecode(raw) as Map<String, dynamic>;
      final pending = PendingSelfReport(
        sessionId: j['session_id'] as String,
        endedAt: DateTime.parse(j['ended_at'] as String),
      );
      final age = (now ?? DateTime.now()).difference(pending.endedAt);
      if (age >= Duration.zero && age <= selfReportWindow) return pending;
    } catch (_) {
      // Bản ghi hỏng: bỏ.
    }
    await prefs.remove(_kPendingSelfReport);
    return null;
  }

  /// Xoá toàn bộ dữ liệu trên máy, kể cả file âm thanh chưa tải lên.
  Future<void> wipeAll() async {
    final prefs = await _p;
    await prefs.remove(_kSessions);
    await prefs.remove(_kPendingSelfReport);
    for (final key in _legacyKeys) {
      await prefs.remove(key);
    }
    if (kIsWeb) return;
    try {
      final dir = await getApplicationDocumentsDirectory();
      for (final name in const ['sessions', 'recordings']) {
        final folder = Directory('${dir.path}/$name');
        if (await folder.exists()) await folder.delete(recursive: true);
      }
    } catch (_) {
      // Không có thư mục tài liệu (ví dụ trong test) thì không có gì để xoá.
    }
  }
}

class PendingSelfReport {
  final String sessionId;
  final DateTime endedAt;

  const PendingSelfReport({required this.sessionId, required this.endedAt});
}
