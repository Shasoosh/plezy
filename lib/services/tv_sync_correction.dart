/// Automatic audio/subtitle offsets for a TV that shifts sound or picture by a
/// fixed amount depending on the format being played.
///
/// The values were measured on a TCL C7K 98" and a C7L 75" (both firmware
/// V8-0012T01-LF1V643) with flash/beep/subtitle test files. Other TVs do not
/// need them, so the correction is opt-in, with one profile per model.
library;

import '../mpv/mpv.dart';
import '../utils/app_logger.dart';
import 'player_sync_offsets.dart';
import 'settings_service.dart';

/// Milliseconds to add to the player's `audio-delay` and `sub-delay`.
typedef TvSyncCorrection = ({int audioMs, int subtitleMs});

const TvSyncCorrection noTvSyncCorrection = (audioMs: 0, subtitleMs: 0);

/// Which TV's measurements to apply. Stored by name.
enum TvSyncProfile { off, c7k, c7l }

/// The correction for one format. A negative audio value plays the sound
/// earlier; a positive subtitle value shows subtitles later. [audioCodec] is
/// the backend's name for it (`audio/eac3`, `ac3`, ...), if known.
TvSyncCorrection tvSyncCorrectionFor({
  required TvSyncProfile profile,
  required int width,
  required double fps,
  required bool hdr,
  String? audioCodec,
  bool mpv = false,
}) => switch (profile) {
  TvSyncProfile.off => noTvSyncCorrection,
  TvSyncProfile.c7k => _c7k(width: width, fps: fps, hdr: hdr),
  TvSyncProfile.c7l => (
    audioMs: 0,
    subtitleMs: mpv
        ? _c7lMpvSubtitleMs(width, fps, audioCodec?.toLowerCase() ?? '')
        : _c7lExoSubtitleMs(width, fps, hdr, audioCodec?.toLowerCase() ?? ''),
  ),
};

/// The C7K shifts by video format alone.
TvSyncCorrection _c7k({required int width, required double fps, required bool hdr}) {
  // 47.952 fps and up: only the subtitles run slightly early.
  if (fps >= 31) return (audioMs: 0, subtitleMs: 100);

  // Above 1920 wide (4K): subtitles are early, by less at higher rates in SDR.
  if (width > 1920) {
    if (hdr || (fps >= 24.5 && fps < 27)) return (audioMs: 0, subtitleMs: 250);
    return (audioMs: 0, subtitleMs: fps < 24.5 ? 300 : 200);
  }

  // 1080p and below: HDR has early subtitles, SDR has late sound.
  return hdr ? (audioMs: 0, subtitleMs: 400) : (audioMs: -400, subtitleMs: 0);
}

/// The C7L keeps sound in step; only its subtitles are early. The two players
/// measure differently: under ExoPlayer the amount also depends heavily on the
/// audio codec.
int _c7lExoSubtitleMs(int width, double fps, bool hdr, String codec) {
  // Dolby Digital (Plus): nearly in step at every size measured.
  if (codec.contains('ac3') || codec.contains('ac-3') || codec.contains('ec-3')) return 50;
  if (codec.contains('dts') || codec == 'dca') return 0;

  final uhd = width > 1920;
  if (fps >= 31) return uhd ? 50 : 100;
  if (fps >= 27) return uhd ? 100 : 200;
  return uhd && (hdr || fps >= 24.5) ? 250 : 300;
}

/// Under mpv, Dolby is as early as everything else and DTS a little more so.
int _c7lMpvSubtitleMs(int width, double fps, String codec) {
  final uhd = width > 1920;
  if (fps >= 31) return uhd ? 100 : 125;
  if (codec.contains('dts') || codec == 'dca') return 350;
  if (fps >= 27) return 200;
  return uhd && fps >= 24.5 ? 250 : 300;
}

/// The correction for what [Player.getStats] reports, or null while the size,
/// frame rate or (when [requireAudio], for a profile that uses it) audio codec
/// is still unknown.
///
/// ExoPlayer and mpv report the format under different keys. A session that is
/// actually tunneled needs no correction, and writing an audio delay would
/// turn tunneling off.
TvSyncCorrection? tvSyncCorrectionFromStats(
  Map<String, dynamic> stats, {
  required TvSyncProfile profile,
  bool requireAudio = true,
}) {
  if (stats['tunnelingStatus'] == 'Active') return noTvSyncCorrection;

  double? number(Object? raw) {
    final value = raw is num ? raw.toDouble() : double.tryParse(raw?.toString() ?? '');
    return value != null && value > 0 ? value : null;
  }

  final width = number(stats['video-params/w'] ?? stats['videoWidth']);
  final fps = number(stats['container-fps'] ?? stats['videoFps']);
  if (width == null || fps == null) return null;

  // Android's MediaFormat transfer constants: 6 is ST 2084 (PQ), 7 is HLG.
  final transfer = number(stats['colorTransfer'])?.toInt();
  final gamma = stats['video-params/gamma'];
  final hdr =
      transfer == 6 ||
      transfer == 7 ||
      gamma == 'pq' ||
      gamma == 'hlg' ||
      stats['videoMimeType'] == 'video/dolby-vision';

  final audioCodec = (stats['audio-codec-name'] ?? stats['audioMimeType'])?.toString();
  if (profile == TvSyncProfile.c7l && requireAudio && (audioCodec == null || audioCodec.isEmpty)) return null;

  return tvSyncCorrectionFor(
    profile: profile,
    width: width.toInt(),
    fps: fps,
    hdr: hdr,
    audioCodec: audioCodec,
    // Only mpv reports its own property names, including as ExoPlayer's fallback.
    mpv: stats.containsKey('video-params/w'),
  );
}

/// Reads the playing format from a player and applies its correction on top of
/// the viewer's own sync offsets.
final class TvSyncCorrector {
  TvSyncCorrector({this.retryDelay = const Duration(milliseconds: 250), this.attempts = 20});

  /// ExoPlayer measures the frame rate from the first rendered frames of a
  /// file that does not declare one, so the first reads may come up empty.
  final Duration retryDelay;
  final int attempts;

  int _generation = 0;

  /// Call whenever playback (re)starts or the audio track changes. A newer call
  /// supersedes this one, and [isCurrent] turns false once the player is gone.
  /// [settle] gives a track switch time to show up in the stats.
  Future<void> apply(Player player, {required bool Function() isCurrent, Duration settle = Duration.zero}) async {
    final generation = ++_generation;
    bool superseded() => generation != _generation || !isCurrent();

    final offsets = PlayerSyncOffsets.of(player);
    try {
      final profile = SettingsService.instance.read(SettingsService.tvSyncProfile);
      if (profile == TvSyncProfile.off) {
        await offsets.setCorrection(audioMs: 0, subtitleMs: 0);
        return;
      }

      if (settle > Duration.zero) await Future<void>.delayed(settle);

      TvSyncCorrection? correction;
      for (var attempt = 0; attempt < attempts && correction == null; attempt++) {
        if (attempt > 0) await Future<void>.delayed(retryDelay);
        if (superseded()) return;
        // The last read does without the codec: a file may have no audio.
        correction = tvSyncCorrectionFromStats(
          await player.getStats(),
          profile: profile,
          requireAudio: attempt < attempts - 1,
        );
        if (superseded()) return;
      }
      if (correction == null) appLogger.d('TV sync correction: video format unknown, none applied');

      final resolved = correction ?? noTvSyncCorrection;
      await offsets.setCorrection(audioMs: resolved.audioMs, subtitleMs: resolved.subtitleMs);
    } catch (e, stackTrace) {
      appLogger.w('TV sync correction failed', error: e, stackTrace: stackTrace);
    }
  }
}
