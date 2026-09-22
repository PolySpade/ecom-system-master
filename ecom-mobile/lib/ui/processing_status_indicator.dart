/// Processing Status Indicator - small self-contained readout of the
/// post-save worker's queue state (status panel surface).
library;

import 'package:flutter/material.dart';

import '../core/video_processing_service.dart';

/// Live one-line queue status, driven by
/// [VideoProcessingService.queueStatus]. Names the current job kind so the
/// operator can tell a watermark pass from a compression run.
class ProcessingStatusIndicator extends StatelessWidget {
  const ProcessingStatusIndicator({super.key, required this.service});

  final VideoProcessingService service;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<ProcessingQueueStatus>(
      valueListenable: service.queueStatus,
      builder: (context, status, _) {
        // pendingCount includes the in-flight job.
        final waiting = status.isProcessing
            ? status.pendingCount - 1
            : status.pendingCount;
        final verb = status.currentKind == JobKind.compress
            ? 'Compressing'
            : 'Processing';
        final String text;
        if (status.isProcessing) {
          text = waiting > 0 ? '$verb... ($waiting queued)' : '$verb...';
        } else if (waiting > 0) {
          text = 'Queued: $waiting';
        } else {
          text = 'Video processing: idle';
        }

        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (status.isProcessing)
              const SizedBox(
                width: 12,
                height: 12,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            else
              Icon(
                Icons.movie_filter_outlined,
                size: 14,
                color: Theme.of(context).colorScheme.outline,
              ),
            const SizedBox(width: 6),
            // Flexible, not a bare Text: this line sits in the narrow
            // landscape side panel, where "Compressing... (3 queued)" is
            // wider than the panel and would otherwise overflow.
            Flexible(
              child: Text(
                text,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          ],
        );
      },
    );
  }
}
