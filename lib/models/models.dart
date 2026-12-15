/// ---------------------------------------------------------------------------
/// Phiên thu ba phần (WP2 mục 2)
/// ---------------------------------------------------------------------------
///
/// Một phiên = ba file cùng `session_id`, phân biệt bằng `task_part`:
///  A. im lặng 5 giây, đo nền nhiễu;
///  B. đọc một văn bản cố định (`text_id`), giống nhau cho mọi người, mọi phiên;
///  C. nói tự do theo một lời nhắc (`prompt_id`) xoay vòng theo danh sách.
///
/// Mặc định mỗi ngày một phiên. Đơn vị phân tích là quỹ đạo của một người
/// (`user_id + timestamp`), không phải một phiên đơn lẻ (mục 3).
library;

enum TaskPart { a, b, c }

extension TaskPartCode on TaskPart {
  /// Giá trị ghi vào `task_part`.
  String get code => switch (this) {
        TaskPart.a => 'A',
        TaskPart.b => 'B',
        TaskPart.c => 'C',
      };
}

/// Nơi thu, để tách phiên ở nhà với phiên tại phòng khám (mục 5.1).
enum RecordingContext { home, clinic, lab }

extension RecordingContextLabel on RecordingContext {
  String get label => switch (this) {
        RecordingContext.home => 'At home',
        RecordingContext.clinic => 'At the clinic',
        RecordingContext.lab => 'In the lab',
      };
}

/// Loại phiên (WP2 bản 4.1 mục 2). Bản thường luôn là `daily`.
enum SessionKind { daily, controlled }

extension SessionKindLabel on SessionKind {
  String get label => switch (this) {
        SessionKind.daily => 'Daily session',
        SessionKind.controlled => 'Controlled condition',
      };
}

/// Vị trí điện thoại khi thu nhiều máy cùng lúc. Bản thường luôn là
/// `handheld`.
enum DeviceRole { handheld, table, other }

extension DeviceRoleLabel on DeviceRole {
  String get label => switch (this) {
        DeviceRole.handheld => 'In hand, about 30 cm',
        DeviceRole.table => 'On the table, about 1 m',
        DeviceRole.other => 'Other',
      };
}

/// Bối cảnh thu của một phiên trong đợt thu (WP2 bản 4.1 mục 2, 6).
///
/// `roomId`, `cellId` chỉ có ở bản nội bộ.
class CaptureContext {
  final SessionKind? sessionKind;
  final DeviceRole? deviceRole;
  final String? roomId;
  final String? cellId;

  const CaptureContext({
    this.sessionKind,
    this.deviceRole,
    this.roomId,
    this.cellId,
  });

  /// Giá trị cố định của bản thường.
  static const release = CaptureContext(
    sessionKind: SessionKind.daily,
    deviceRole: DeviceRole.handheld,
  );

  /// Đủ bốn trường để mở nút bắt đầu ở bản nội bộ.
  bool get isComplete =>
      sessionKind != null &&
      deviceRole != null &&
      roomId != null &&
      cellId != null;

  CaptureContext copyWith({
    SessionKind? sessionKind,
    DeviceRole? deviceRole,
    String? roomId,
    String? cellId,
  }) =>
      CaptureContext(
        sessionKind: sessionKind ?? this.sessionKind,
        deviceRole: deviceRole ?? this.deviceRole,
        roomId: roomId ?? this.roomId,
        cellId: cellId ?? this.cellId,
      );
}

/// Phiên có được tính vào lịch, số phiên và đường xu hướng không: chỉ phiên
/// hằng ngày của máy cầm tay, không bị từ chối vì im lặng. Cùng quy tắc với
/// server, để một lần thu nhiều máy chỉ đếm là một phiên.
bool countsInCalendar({
  String? sessionKind,
  String? deviceRole,
  required List<String> qualityFlags,
}) =>
    (sessionKind == null || sessionKind == 'daily') &&
    (deviceRole == null || deviceRole == 'handheld') &&
    !qualityFlags.contains(QualityFlag.rejectedSilent);

/// Màn tự chấm chỉ hiện ở máy cầm tay trong phiên hằng ngày (bản nội bộ),
/// để mỗi lần thu nhiều máy chỉ có một bản tự báo cáo.
bool shouldAskSelfReport({
  required bool internalCampaign,
  required CaptureContext context,
  bool releaseEnabled = false,
}) {
  if (!internalCampaign) return releaseEnabled;
  return context.sessionKind == SessionKind.daily &&
      context.deviceRole == DeviceRole.handheld;
}

/// Cờ chất lượng (mục 6). Cờ chỉ ghi nhận, không loại bỏ phiên.
class QualityFlag {
  QualityFlag._();

  static const lowSnr = 'low_snr';
  static const clipping = 'clipping';
  static const belowMeasurementThreshold = 'below_measurement_threshold';
  static const osProcessingPossible = 'os_processing_possible';

  /// Người dùng dừng trước khi phần C đủ (mục 2.4): vẫn lưu, kèm cờ.
  static const stoppedEarly = 'stopped_early';

  /// Phiên gần như im lặng mà bản nội bộ vẫn giữ và gửi (bản 4.1 mục 3.1).
  static const rejectedSilent = 'rejected_silent';
}

/// Bản ghi cục bộ của một phiên đã lưu, cho màn hình chính và lịch sử.
///
/// Chỉ có số liệu về việc thu (khi nào, bao nhiêu giây tiếng nói, cờ chất
/// lượng). Không có điểm, nhãn hay mức rủi ro — bệnh nhân không bao giờ thấy
/// những thứ đó (mục 11).
class LocalSession {
  final String id;
  final DateTime recordedAt;
  final double speechSec;
  final double minSpeechSec;
  final List<String> qualityFlags;
  final bool uploaded;

  /// Bối cảnh đợt thu; trống ở phiên cũ (coi như daily / handheld).
  final String? sessionKind;
  final String? deviceRole;

  const LocalSession({
    required this.id,
    required this.recordedAt,
    required this.speechSec,
    required this.minSpeechSec,
    required this.qualityFlags,
    this.uploaded = false,
    this.sessionKind,
    this.deviceRole,
  });

  bool get belowThreshold =>
      qualityFlags.contains(QualityFlag.belowMeasurementThreshold);

  LocalSession copyWith({bool? uploaded}) => LocalSession(
        id: id,
        recordedAt: recordedAt,
        speechSec: speechSec,
        minSpeechSec: minSpeechSec,
        qualityFlags: qualityFlags,
        uploaded: uploaded ?? this.uploaded,
        sessionKind: sessionKind,
        deviceRole: deviceRole,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'recorded_at': recordedAt.toIso8601String(),
        'speech_sec': speechSec,
        'min_speech_sec': minSpeechSec,
        'quality_flags': qualityFlags,
        'uploaded': uploaded,
        if (sessionKind != null) 'session_kind': sessionKind,
        if (deviceRole != null) 'device_role': deviceRole,
      };

  factory LocalSession.fromJson(Map<String, dynamic> json) => LocalSession(
        id: json['id'] as String,
        recordedAt: DateTime.parse(json['recorded_at'] as String),
        speechSec: (json['speech_sec'] as num).toDouble(),
        minSpeechSec: (json['min_speech_sec'] as num).toDouble(),
        qualityFlags: (json['quality_flags'] as List<dynamic>).cast<String>(),
        uploaded: json['uploaded'] as bool? ?? false,
        sessionKind: json['session_kind'] as String?,
        deviceRole: json['device_role'] as String?,
      );
}

/// Hướng dẫn cải thiện cho từng cờ, hiển thị cho bệnh nhân sau phiên.
/// Chỉ nói về điều kiện thu, không bao giờ nói về giọng hay sức khoẻ.
String? guidanceFor(String flag) => switch (flag) {
      QualityFlag.lowSnr =>
        'There was quite a lot of background noise. Next time, try a quieter room.',
      QualityFlag.clipping =>
        'The sound was a little too loud for the microphone. Next time, hold the phone a bit further away.',
      QualityFlag.belowMeasurementThreshold =>
        'The recording was on the short side. Next time, try to keep talking a little longer.',
      QualityFlag.stoppedEarly =>
        'The session ended early. That is okay — it has still been saved.',
      _ => null,
    };
