import '../models/models.dart';
import 'quality_gate.dart';
import 'upload_queue.dart';

/// Phiên đi đâu sau cổng chất lượng.
enum CommitOutcome {
  /// Lưu vào lịch sử và hàng đợi tải lên.
  saved,

  /// Bản nội bộ: phiên im lặng vẫn vào hàng đợi (cờ `rejected_silent`),
  /// nhưng không vào lịch sử và không tính vào lịch.
  rejectedKept,

  /// Bản thường: phiên im lặng bị xoá như cũ.
  rejectedDiscarded,
}

/// Lưu hoặc bỏ phiên theo kết quả cổng chất lượng (WP2 bản 4.1 mục 3.1).
///
/// Tách khỏi màn hình để test được mà không cần micro.
Future<CommitOutcome> commitSession({
  required GateResult gate,
  required bool internalCampaign,
  required LocalSession local,
  required UploadJob job,
  required Future<void> Function(LocalSession) saveLocal,
  required Future<void> Function(UploadJob) enqueue,
  required Future<void> Function() discard,
}) async {
  if (gate.rejected && !internalCampaign) {
    await discard();
    return CommitOutcome.rejectedDiscarded;
  }
  if (!gate.rejected) await saveLocal(local);
  await enqueue(job);
  return gate.rejected ? CommitOutcome.rejectedKept : CommitOutcome.saved;
}
