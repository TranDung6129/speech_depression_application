import 'package:flutter/material.dart';

import '../services/self_report_queue.dart';
import '../services/storage_service.dart';
import '../theme/app_theme.dart';

/// Lưu câu trả lời: đưa vào hàng đợi rồi xoá dấu "phiên đang chờ tự chấm".
Future<void> submitSelfReport(
  SelfReport report, {
  SelfReportQueue? queue,
  StorageService? storage,
}) async {
  await (queue ?? SelfReportQueue.instance).enqueue(report);
  await (storage ?? StorageService.instance).clearPendingSelfReport();
}

/// Hai câu hỏi sau phiên (WP2 bản 4.1 mục 4).
///
/// Không có giá trị mặc định, không có nút bỏ qua, không hiện điểm, xu hướng
/// hay nhận xét nào. Thanh trượt chưa có tay cầm cho tới khi người dùng chạm,
/// để không mồi một con số nào.
class SelfReportForm extends StatefulWidget {
  final String sessionId;

  /// Gọi sau khi câu trả lời đã vào hàng đợi.
  final VoidCallback onSubmitted;

  /// Thay cho [submitSelfReport] trong test.
  final Future<void> Function(SelfReport)? submit;

  const SelfReportForm({
    super.key,
    required this.sessionId,
    required this.onSubmitted,
    this.submit,
  });

  @override
  State<SelfReportForm> createState() => _SelfReportFormState();
}

class _SelfReportFormState extends State<SelfReportForm> {
  OtherSpeakerReport? _otherSpeaker;
  int? _mood;
  bool _busy = false;

  bool get _complete => _otherSpeaker != null && _mood != null;

  Future<void> _send() async {
    if (!_complete || _busy) return;
    setState(() => _busy = true);
    final report = SelfReport(
      sessionId: widget.sessionId,
      moodSelfRating: _mood!,
      otherSpeaker: _otherSpeaker!,
      answeredAt: DateTime.now(),
    );
    await (widget.submit ?? submitSelfReport)(report);
    if (!mounted) return;
    widget.onSubmitted();
  }

  @override
  Widget build(BuildContext context) {
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    final track = Theme.of(context).colorScheme.surfaceContainerHighest;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: ListView(
            children: [
              const Text('Two quick questions', style: TextStyle(fontSize: 22)),
              const SizedBox(height: 20),
              const Text('Was anyone else speaking while you recorded?',
                  style: TextStyle(fontSize: 15)),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                children: OtherSpeakerReport.values
                    .map((o) => ChoiceChip(
                          key: ValueKey('other_${o.code}'),
                          label: Text(o.label),
                          // Không dấu ✓: chip không rộng ra, hàng không xuống
                          // dòng, thanh trượt bên dưới không bị đẩy đi.
                          showCheckmark: false,
                          selected: _otherSpeaker == o,
                          onSelected: (_) => setState(() => _otherSpeaker = o),
                        ))
                    .toList(),
              ),
              const SizedBox(height: 28),
              const Text('How is your mood right now?',
                  style: TextStyle(fontSize: 15)),
              const SizedBox(height: 6),
              SliderTheme(
                data: _mood == null
                    // Chưa chạm: không tay cầm, hai nửa thanh giống hệt nhau
                    // (cùng màu, cùng độ dày), để vị trí giữa không thành giá
                    // trị gợi ý. Vùng chạm giữ nguyên nên bố cục không nhảy
                    // sau lần chạm đầu.
                    ? SliderTheme.of(context).copyWith(
                        thumbShape: SliderComponentShape.noThumb,
                        trackShape: const RectangularSliderTrackShape(),
                        trackHeight: 6,
                        activeTrackColor: track,
                        inactiveTrackColor: track,
                        overlayColor: Colors.transparent,
                        activeTickMarkColor: muted.withValues(alpha: 0.4),
                        inactiveTickMarkColor: muted.withValues(alpha: 0.4),
                      )
                    : SliderTheme.of(context).copyWith(
                        inactiveTrackColor: track,
                        activeTickMarkColor: muted.withValues(alpha: 0.4),
                        inactiveTickMarkColor: muted.withValues(alpha: 0.4),
                      ),
                child: Slider(
                  key: const ValueKey('mood_slider'),
                  min: 0,
                  max: 10,
                  divisions: 10,
                  value: (_mood ?? 5).toDouble(),
                  label: _mood?.toString(),
                  onChanged: (v) => setState(() => _mood = v.round()),
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: Row(
                  children: [
                    Text('0 · Very low',
                        style: TextStyle(fontSize: 12, color: muted)),
                    const Spacer(),
                    Text('Very good · 10',
                        style: TextStyle(fontSize: 12, color: muted)),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              Text(
                _mood == null ? 'Tap the line to choose' : 'You chose $_mood',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13, color: muted),
              ),
            ],
          ),
        ),
        SizedBox(
          width: double.infinity,
          child: FilledButton(
            key: const ValueKey('self_report_submit'),
            onPressed: _complete && !_busy ? _send : null,
            style: FilledButton.styleFrom(
              backgroundColor: AppColors.blueDeep,
              padding: const EdgeInsets.symmetric(vertical: 15),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(AppRadius.structuredButton),
              ),
              elevation: 0,
            ),
            child: const Text('Send', style: TextStyle(fontSize: 14)),
          ),
        ),
      ],
    );
  }
}

/// Màn tự chấm đứng riêng, dùng khi mở lại app trong 60 phút sau một phiên
/// chưa kịp trả lời. Không đóng được bằng nút quay lại: không có bỏ qua.
class SelfReportScreen extends StatelessWidget {
  final String sessionId;

  const SelfReportScreen({super.key, required this.sessionId});

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      child: Scaffold(
        body: SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 24, 20, 24),
            child: SelfReportForm(
              sessionId: sessionId,
              onSubmitted: () => Navigator.of(context).pop(true),
            ),
          ),
        ),
      ),
    );
  }
}
