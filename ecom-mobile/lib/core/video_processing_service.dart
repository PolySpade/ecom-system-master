/// Video Processing Service - the single post-save FFmpeg worker.
///
/// Mobile port of the desktop watermark pass: timestamp top-left, label
/// top-right on the #667eea brand box, "Barcode: X" bottom-left, white text
/// on dark boxes. The running timestamp uses drawtext's `pts:localtime`
/// expansion seeded with the recording's start epoch, so it advances during
/// playback exactly like the reference's per-frame stamps.
///
/// On Android FFmpeg runs in-process through ffmpeg_kit_flutter_new (the
/// bundled build includes libx264), and the font comes from the system
/// fonts directory (/system/fonts) instead of C:\Windows\Fonts.
///
/// Two job kinds share ONE serialized queue, because two concurrent FFmpeg
/// sessions would only fight each other for a phone's CPU and heat budget:
///
/// - [PostSaveJob] - a recording just finished. Applies the optional
///   downscale and the watermark overlays. Its CRF comes from the
///   compression setting when auto-compress is on, so switching compression
///   on costs NO extra encode: the pass already runs.
/// - [CompressJob] - an existing library file. No watermark filters (they
///   are already burned in), just a re-encode at the configured CRF.
///
/// Failure policy (never lose the video): the encode writes to a temp file
/// which is verified before a backup-swap replaces the original. Any
/// failure restores the original and the recording is simply left as it
/// was.
library;

import 'dart:io';

import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new/ffprobe_kit.dart';
import 'package:ffmpeg_kit_flutter_new/return_code.dart';
import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:path/path.dart' as p;

import 'logger.dart';

/// Outcome of a processing job.
enum ProcessingOutcome {
  /// The file was re-encoded and swapped in.
  completed,

  /// Watermarking was requested but no usable system font exists; the
  /// original is untouched.
  skippedNoFont,

  /// Nothing needed doing (no filters and no compression requested).
  skippedNoWork,

  /// The encode or the swap failed; the original is untouched.
  failed,
}

/// Quality presets behind the Settings radio group. The stored value is the
/// x264 CRF, so a hand-edited settings.json can still use any CRF.
enum CompressionQuality {
  high(23, 'High quality', '~60% smaller'),
  balanced(28, 'Balanced', '~80% smaller'),
  small(32, 'Small', '~90% smaller');

  const CompressionQuality(this.crf, this.label, this.savingHint);

  final int crf;
  final String label;
  final String savingHint;

  /// Nearest preset for a stored CRF, so an out-of-range hand-edited value
  /// still shows a sensible selection.
  static CompressionQuality forCrf(int crf) {
    var best = CompressionQuality.balanced;
    var bestDelta = (balanced.crf - crf).abs();
    for (final q in CompressionQuality.values) {
      final delta = (q.crf - crf).abs();
      if (delta < bestDelta) {
        best = q;
        bestDelta = delta;
      }
    }
    return best;
  }
}

/// CRF used when a recording is watermarked but compression is off - high
/// quality, since the point of that pass is the overlay, not size.
const int kWatermarkOnlyCrf = 20;

/// The kind of work a job represents (drives the UI label).
enum JobKind { postSave, compress, merge }

/// One saved recording to run the post-save pass over.
class PostSaveJob {
  const PostSaveJob({
    required this.videoPath,
    required this.barcode,
    required this.label,
    required this.recordingStart,
    this.watermark = true,
    this.crf = kWatermarkOnlyCrf,
  });

  /// Full path of the saved (final-location) video file.
  final String videoPath;

  /// Normalized barcode (bottom-left watermark text).
  final String barcode;

  /// Video Label (top-right watermark text), e.g. "Normal (Standard)".
  final String label;

  /// Recording start time - seeds the running timestamp (top-left).
  final DateTime recordingStart;

  /// Whether to burn in the three watermark overlays.
  final bool watermark;

  /// x264 CRF for this encode. [kWatermarkOnlyCrf] when compression is off;
  /// the configured quality preset's CRF when it is on.
  final int crf;
}

/// One already-saved library file to re-encode smaller. Carries no
/// watermark filters: if the recording was watermarked, the overlays are
/// already part of the picture.
class CompressJob {
  const CompressJob({required this.videoPath, required this.crf});

  /// Full path of the file to compress in place.
  final String videoPath;

  /// x264 CRF from the configured quality preset.
  final int crf;
}

/// Several segments of one logical recording, to be joined into a single
/// file. Produced when a recording is interrupted and then resumed: Android
/// gives no way to append to a finalized MP4, so each stretch is recorded
/// separately and stitched afterwards.
class MergeJob {
  const MergeJob({required this.segmentPaths, required this.outputPath});

  /// Segment files in playback order. Each is already watermarked (and
  /// compressed, if enabled) by its own post-save pass, so the join itself
  /// is a stream copy.
  final List<String> segmentPaths;

  /// Where the joined file lands. Normally the FIRST segment's path, so
  /// the recording keeps the filename its barcode and start time produced.
  final String outputPath;
}

/// Live queue state for the UI status indicator.
class ProcessingQueueStatus {
  const ProcessingQueueStatus({
    required this.pendingCount,
    required this.isProcessing,
    this.currentKind,
  });

  final int pendingCount;
  final bool isProcessing;

  /// What the in-flight job is doing, so the UI can say "Compressing..."
  /// rather than showing an unlabelled spinner. Null when idle.
  final JobKind? currentKind;

  @override
  bool operator ==(Object other) =>
      other is ProcessingQueueStatus &&
      other.pendingCount == pendingCount &&
      other.isProcessing == isProcessing &&
      other.currentKind == currentKind;

  @override
  int get hashCode => Object.hash(pendingCount, isProcessing, currentKind);
}

/// Font candidates checked in order under the Android system fonts
/// directory. Roboto ships on every stock Android; the rest cover common
/// OEM variations.
const List<String> _fontCandidates = [
  'Roboto-Regular.ttf',
  'NotoSans-Regular.ttf',
  'DroidSans.ttf',
  'NotoSerif-Regular.ttf',
];

/// Returns the first available system font file usable by drawtext, or
/// null when none exists. [fontsDir] is overridable for tests.
String? findSystemFontFile({String fontsDir = '/system/fonts'}) {
  for (final name in _fontCandidates) {
    final path = p.join(fontsDir, name);
    if (File(path).existsSync()) {
      return path;
    }
  }
  return null;
}

/// Escapes [text] for use inside a single-quoted drawtext `text='...'`
/// value: backslashes are doubled, embedded single quotes close/reopen the
/// quoted section, and `:`/`,` are backslash-escaped (FFmpeg applies
/// backslash escaping INSIDE single quotes at the filtergraph level and
/// treats a bare `:` there as an option separator).
String escapeDrawtextText(String text) {
  return text
      .replaceAll('\\', '\\\\')
      .replaceAll("'", r"'\''")
      .replaceAll(':', r'\:')
      .replaceAll(',', r'\,')
      .replaceAll('\n', ' ')
      .replaceAll('\r', ' ');
}

/// Normalizes a font path for embedding in a filtergraph: forward slashes,
/// any colon escaped (harmless on Android paths, required on Windows-style
/// test paths).
String _filterFontPath(String fontFile) {
  return fontFile.replaceAll('\\', '/').replaceAll(':', r'\:');
}

/// Builds the full -vf filtergraph: three drawtext overlays matching the
/// ecom-py layout. [startEpochSeconds] seeds the running timestamp.
String buildWatermarkFilter({
  required String fontFile,
  required String barcode,
  required String label,
  required int startEpochSeconds,
}) {
  final font = _filterFontPath(fontFile);
  final common = 'fontsize=24:fontcolor=white:boxborderw=6:box=1';

  // Timestamp top-left: running clock, default localtime format
  // '%Y-%m-%d %H:%M:%S' matches ecom-py's strftime format exactly.
  final timestamp =
      "drawtext=fontfile='$font'"
      ":text='%{pts\\:localtime\\:$startEpochSeconds}'"
      ':$common:boxcolor=black@0.7:x=10:y=10';

  // Label top-right on the #667eea brand box.
  final labelText = escapeDrawtextText(label);
  final labelFilter =
      "drawtext=fontfile='$font':expansion=none"
      ":text='$labelText'"
      ':$common:boxcolor=0x667eea@1.0:x=w-tw-10:y=10';

  // Barcode bottom-left.
  final barcodeText = escapeDrawtextText('Barcode: $barcode');
  final barcodeFilter =
      "drawtext=fontfile='$font':expansion=none"
      ":text='$barcodeText'"
      ':$common:boxcolor=black@0.7:x=10:y=h-th-10';

  return '$timestamp,$labelFilter,$barcodeFilter';
}

/// Builds the complete post-save -vf chain for a recording: an optional
/// downscale to [targetHeight] (safety net in case the CameraX preset
/// recorded above the configured resolution; min(h, ih) never upscales),
/// followed by the three-part watermark. Returns an empty string when
/// nothing applies (callers skip the encode entirely then).
String buildRecordingPostFilter({
  required String barcode,
  required String label,
  required DateTime? startTime,
  required int targetHeight,
  String? fontFile,
}) {
  final parts = <String>[];

  if (targetHeight > 0) {
    parts.add('scale=-2:min($targetHeight\\,ih)');
  }

  final font = fontFile ?? findSystemFontFile();
  if (font != null && startTime != null) {
    parts.add(
      buildWatermarkFilter(
        fontFile: font,
        barcode: barcode,
        label: label,
        startEpochSeconds: startTime.millisecondsSinceEpoch ~/ 1000,
      ),
    );
  }

  return parts.join(',');
}

/// Builds the ffmpeg argument list for a re-encode. `veryfast` keeps the
/// encode light enough for a phone CPU; [crf] decides the size/quality
/// trade-off. Audio is absent from recordings (enableAudio: false) so no
/// audio args are needed, but `-an` makes that explicit.
///
/// [filter] may be empty - a compression pass applies no filters at all,
/// and passing an empty `-vf` would be a syntax error.
///
/// `-movflags +faststart` puts the moov atom first so a compressed file
/// starts playing immediately when opened or shared.
List<String> buildFfmpegArgs({
  required String inputPath,
  required String outputPath,
  required int crf,
  String filter = '',
}) {
  return [
    '-y',
    '-hide_banner',
    '-loglevel',
    'error',
    '-i',
    inputPath,
    if (filter.isNotEmpty) ...['-vf', filter],
    '-c:v',
    'libx264',
    '-preset',
    'veryfast',
    '-crf',
    '$crf',
    '-an',
    '-movflags',
    '+faststart',
    outputPath,
  ];
}

/// How far the re-encoded duration may drift from the original before the
/// result is rejected as truncated. Container rounding and the final GOP
/// account for well under a second; two is comfortably clear of that while
/// still catching an encode that died partway.
const double maxDurationDriftSeconds = 2.0;

/// Reads a video's duration in seconds, or null when it cannot be
/// determined (seam for tests).
Future<double?> probeDurationSeconds(String path) async {
  try {
    final session = await FFprobeKit.getMediaInformation(path);
    final raw = session.getMediaInformation()?.getDuration();
    if (raw == null) return null;
    return double.tryParse(raw);
  } catch (_) {
    return null;
  }
}

/// Escapes a path for a concat-demuxer list file. The demuxer takes
/// single-quoted paths, and a literal quote has to close, escape, reopen.
String escapeConcatPath(String path) {
  return path.replaceAll("'", r"'\''");
}

/// Renders the concat-demuxer list file contents for [segmentPaths].
String buildConcatList(List<String> segmentPaths) {
  // `p` is the path package alias in this library, so the callback
  // parameter is named explicitly rather than shadowing it.
  return segmentPaths
      .map((segment) => "file '${escapeConcatPath(segment)}'")
      .join('\n');
}

/// Builds the ffmpeg argument list for joining segments.
///
/// `-c copy` means no re-encode: the segments were produced by the same
/// camera configuration, so their streams are already compatible and the
/// join is lossless and fast. `-safe 0` is required because the list holds
/// absolute paths.
List<String> buildConcatArgs({
  required String listPath,
  required String outputPath,
}) {
  return [
    '-y',
    '-hide_banner',
    '-loglevel',
    'error',
    '-f',
    'concat',
    '-safe',
    '0',
    '-i',
    listPath,
    '-c',
    'copy',
    '-movflags',
    '+faststart',
    outputPath,
  ];
}

/// Result of one FFmpeg invocation (seam for tests).
class FfmpegRunResult {
  const FfmpegRunResult(this.exitCode, [this.output = '']);

  final int exitCode;
  final String output;
}

/// Seam for executing FFmpeg (fake-able in tests). Defaults to an
/// in-process ffmpeg_kit session.
typedef FfmpegRunner = Future<FfmpegRunResult> Function(List<String> args);

/// Default [FfmpegRunner]: runs the args through ffmpeg_kit and maps the
/// session's return code (null = crashed session -> -1).
Future<FfmpegRunResult> runFfmpegKit(List<String> args) async {
  final session = await FFmpegKit.executeWithArguments(args);
  final returnCode = await session.getReturnCode();
  final logs = await session.getAllLogsAsString() ?? '';
  if (ReturnCode.isSuccess(returnCode)) {
    return FfmpegRunResult(0, logs);
  }
  return FfmpegRunResult(returnCode?.getValue() ?? -1, logs);
}

/// Serialized post-save worker: one FFmpeg session at a time, shared by
/// the post-save pass and library compression.
class VideoProcessingService {
  VideoProcessingService(
    this._logger, {
    FfmpegRunner? runFfmpeg,
    String? Function()? findFont,
    Future<double?> Function(String path)? probeDuration,
  })  : _runFfmpeg = runFfmpeg ?? runFfmpegKit,
        _findFont = findFont ?? findSystemFontFile,
        _probeDuration = probeDuration ?? probeDurationSeconds;

  final Logger _logger;
  final FfmpegRunner _runFfmpeg;
  final String? Function() _findFont;
  final Future<double?> Function(String path) _probeDuration;

  Future<void> _tail = Future<void>.value();
  int _pendingCount = 0;
  bool _processing = false;
  JobKind? _currentKind;

  /// Jobs queued or in flight.
  int get pendingCount => _pendingCount;

  /// Whether a job is currently being processed.
  bool get isProcessing => _processing;

  /// Live queue state for the UI (status bar indicator).
  final ValueNotifier<ProcessingQueueStatus> queueStatus =
      ValueNotifier<ProcessingQueueStatus>(
    const ProcessingQueueStatus(pendingCount: 0, isProcessing: false),
  );

  void _notifyStatus() {
    queueStatus.value = ProcessingQueueStatus(
      pendingCount: _pendingCount,
      isProcessing: _processing,
      currentKind: _currentKind,
    );
  }

  /// Enqueues the post-save pass for a finished recording.
  Future<ProcessingOutcome> enqueuePostSave(PostSaveJob job) {
    return _enqueue(JobKind.postSave, () => _processPostSave(job));
  }

  /// Enqueues an in-place compression of an existing library file.
  Future<ProcessingOutcome> enqueueCompress(CompressJob job) {
    return _enqueue(JobKind.compress, () => _processCompress(job));
  }

  /// Enqueues joining the segments of an interrupted-and-resumed recording
  /// into one file. Enqueued AFTER the segments' own post-save passes, and
  /// the queue is FIFO, so the join always sees finished segments.
  Future<ProcessingOutcome> enqueueMerge(MergeJob job) {
    return _enqueue(JobKind.merge, () => _processMerge(job));
  }

  /// Shared queue plumbing. The returned Future completes with the job's
  /// outcome once it has run, and never throws.
  Future<ProcessingOutcome> _enqueue(
    JobKind kind,
    Future<ProcessingOutcome> Function() run,
  ) {
    _pendingCount++;
    _notifyStatus();

    final result = _tail.then((_) async {
      _processing = true;
      _currentKind = kind;
      _notifyStatus();
      try {
        return await run();
      } catch (e) {
        _logger.error('Error in $kind job: $e');
        return ProcessingOutcome.failed;
      } finally {
        _processing = false;
        _currentKind = null;
        _pendingCount--;
        _notifyStatus();
      }
    });

    // Chain the tail regardless of individual job outcome.
    _tail = result.then((_) {});
    return result;
  }

  Future<ProcessingOutcome> _processPostSave(PostSaveJob job) async {
    final input = File(job.videoPath);
    if (!input.existsSync()) {
      _logger.warning('Post-save skipped - file not found: ${job.videoPath}');
      return ProcessingOutcome.failed;
    }

    final compressing = job.crf != kWatermarkOnlyCrf;
    String filter = '';

    if (job.watermark) {
      final fontFile = _findFont();
      if (fontFile == null) {
        // Without a font there are no overlays to burn in. If compression
        // was also requested the encode is still worth running; if not,
        // there is nothing to do at all.
        _logger.warning(
          'No usable font found - skipping watermark for '
          '${p.basename(job.videoPath)} (video saved unwatermarked)',
        );
        if (!compressing) return ProcessingOutcome.skippedNoFont;
      } else {
        filter = buildWatermarkFilter(
          fontFile: fontFile,
          barcode: job.barcode,
          label: job.label,
          startEpochSeconds:
              job.recordingStart.millisecondsSinceEpoch ~/ 1000,
        );
      }
    } else if (!compressing) {
      return ProcessingOutcome.skippedNoWork;
    }

    return _encodeInPlace(
      videoPath: job.videoPath,
      crf: job.crf,
      filter: filter,
      what: job.watermark ? 'Post-save pass' : 'Compression',
    );
  }

  Future<ProcessingOutcome> _processCompress(CompressJob job) async {
    if (!File(job.videoPath).existsSync()) {
      _logger.warning('Compression skipped - file not found: ${job.videoPath}');
      return ProcessingOutcome.failed;
    }
    return _encodeInPlace(
      videoPath: job.videoPath,
      crf: job.crf,
      what: 'Compression',
    );
  }

  /// Joins [MergeJob.segmentPaths] into [MergeJob.outputPath].
  ///
  /// Stream copy, so no quality is lost and no re-encode happens. The
  /// output cannot be written straight over a segment that ffmpeg is
  /// reading, so it goes to a temp file which is verified and only then
  /// swapped in; the other segments are deleted once the swap succeeds.
  ///
  /// On any failure every segment is left exactly as it was, so the
  /// recording degrades to the separate files it already was rather than
  /// being lost.
  Future<ProcessingOutcome> _processMerge(MergeJob job) async {
    final segments = job.segmentPaths;
    if (segments.length < 2) {
      _logger.warning(
        'Merge skipped - needs at least two segments, got ${segments.length}',
      );
      return ProcessingOutcome.skippedNoWork;
    }
    for (final segment in segments) {
      if (!File(segment).existsSync()) {
        _logger.warning('Merge skipped - segment missing: $segment');
        return ProcessingOutcome.failed;
      }
    }

    final dir = p.dirname(job.outputPath);
    final base = p.basenameWithoutExtension(job.outputPath);
    final tmpPath = p.join(dir, '$base.merge_tmp.mp4');
    final listPath = p.join(dir, '$base.merge_list.txt');
    final tmpFile = File(tmpPath);
    final listFile = File(listPath);
    final name = p.basename(job.outputPath);

    // Expected total, used to catch a join that silently dropped a segment.
    var expectedDuration = 0.0;
    for (final segment in segments) {
      expectedDuration += await _probeDuration(segment) ?? 0;
    }

    try {
      listFile.writeAsStringSync(buildConcatList(segments));

      final result = await _runFfmpeg(
        buildConcatArgs(listPath: listPath, outputPath: tmpPath),
      );

      if (result.exitCode != 0 ||
          !tmpFile.existsSync() ||
          tmpFile.lengthSync() == 0) {
        _logger.warning(
          'Merge failed for $name (exit ${result.exitCode}): '
          '${result.output} - keeping segments separate',
        );
        _deleteQuietly(tmpFile);
        return ProcessingOutcome.failed;
      }

      // Tolerance scales with segment count: each join contributes its own
      // container rounding.
      final merged = await _probeDuration(tmpPath);
      if (merged != null &&
          expectedDuration > 0 &&
          (expectedDuration - merged).abs() >
              maxDurationDriftSeconds * segments.length) {
        _logger.warning(
          'Merge produced the wrong length for $name '
          '(${expectedDuration.toStringAsFixed(1)}s of segments -> '
          '${merged.toStringAsFixed(1)}s) - keeping segments separate',
        );
        _deleteQuietly(tmpFile);
        return ProcessingOutcome.failed;
      }

      // The output path is normally the first segment, so that file has to
      // go before the temp can take its name.
      for (final segment in segments) {
        _deleteQuietly(File(segment));
      }
      await tmpFile.rename(job.outputPath);

      _logger.info(
        'Merged ${segments.length} segment(s) into $name '
        '(${_mb(File(job.outputPath).lengthSync())})',
      );
      return ProcessingOutcome.completed;
    } catch (e) {
      _deleteQuietly(tmpFile);
      _logger.error('Error merging segments into ${job.outputPath}: $e');
      return ProcessingOutcome.failed;
    } finally {
      _deleteQuietly(listFile);
    }
  }

  /// Re-encodes [videoPath] and replaces it with the result.
  ///
  /// The original can never be lost: the encode goes to a temp file which
  /// must exist, be non-empty, and hold approximately the original's
  /// duration before the backup-swap runs. Any failure leaves the original
  /// exactly as it was.
  Future<ProcessingOutcome> _encodeInPlace({
    required String videoPath,
    required int crf,
    required String what,
    String filter = '',
  }) async {
    final input = File(videoPath);
    final dir = p.dirname(videoPath);
    final base = p.basenameWithoutExtension(videoPath);
    final tmpPath = p.join(dir, '$base.enc_tmp.mp4');
    final bakPath = p.join(dir, '$base.enc_bak.mp4');
    final tmpFile = File(tmpPath);
    final name = p.basename(videoPath);
    final sizeBefore = input.lengthSync();

    try {
      final result = await _runFfmpeg(
        buildFfmpegArgs(
          inputPath: videoPath,
          outputPath: tmpPath,
          crf: crf,
          filter: filter,
        ),
      );

      if (result.exitCode != 0 ||
          !tmpFile.existsSync() ||
          tmpFile.lengthSync() == 0) {
        _logger.warning(
          '$what failed for $name (exit ${result.exitCode}): '
          '${result.output} - keeping original',
        );
        _deleteQuietly(tmpFile);
        return ProcessingOutcome.failed;
      }

      if (!await _durationMatches(videoPath, tmpPath, name, what)) {
        _deleteQuietly(tmpFile);
        return ProcessingOutcome.failed;
      }

      // Backup-swap so the original can never be lost: original -> .bak,
      // tmp -> original, delete .bak. Any failure restores the backup.
      final bakFile = File(bakPath);
      await input.rename(bakPath);
      try {
        await tmpFile.rename(videoPath);
      } catch (e) {
        await bakFile.rename(videoPath);
        _deleteQuietly(tmpFile);
        _logger.error('Error swapping $name: $e - original restored');
        return ProcessingOutcome.failed;
      }
      _deleteQuietly(bakFile);

      final sizeAfter = File(videoPath).lengthSync();
      final delta = sizeBefore > 0
          ? ((sizeBefore - sizeAfter) / sizeBefore) * 100
          : 0.0;
      // A watermark-only pass can legitimately GROW the file (re-encoding
      // an already-efficient recording at a higher quality), so report the
      // direction rather than printing a negative "smaller".
      final change = delta >= 0
          ? '${delta.toStringAsFixed(1)}% smaller'
          : '${(-delta).toStringAsFixed(1)}% larger';
      _logger.info(
        '$what applied: $name '
        '(${_mb(sizeBefore)} -> ${_mb(sizeAfter)}, $change)',
      );
      return ProcessingOutcome.completed;
    } catch (e) {
      _deleteQuietly(tmpFile);
      _logger.error('Error running $what on $videoPath: $e');
      return ProcessingOutcome.failed;
    }
  }

  /// Guards against a truncated or stalled encode replacing a good
  /// recording with a short one. A probe that cannot read either file
  /// returns null and is treated as "cannot tell" - the swap proceeds,
  /// since the exit code and size checks already passed.
  Future<bool> _durationMatches(
    String originalPath,
    String encodedPath,
    String name,
    String what,
  ) async {
    final original = await _probeDuration(originalPath);
    final encoded = await _probeDuration(encodedPath);
    if (original == null || encoded == null || original <= 0) return true;

    final drift = (original - encoded).abs();
    if (drift <= maxDurationDriftSeconds) return true;

    _logger.warning(
      '$what produced a truncated file for $name '
      '(${original.toStringAsFixed(1)}s -> ${encoded.toStringAsFixed(1)}s) '
      '- keeping original',
    );
    return false;
  }

  static String _mb(int bytes) =>
      '${(bytes / (1024 * 1024)).toStringAsFixed(1)}MB';

  void _deleteQuietly(File file) {
    try {
      if (file.existsSync()) {
        file.deleteSync();
      }
    } catch (_) {
      // Cleanup failures are non-fatal.
    }
  }
}
