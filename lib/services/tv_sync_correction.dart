/// Automatic audio/subtitle offsets for a TV that shifts sound or picture by a
/// fixed amount depending on the format being played.
///
/// The values were measured on a TCL C7K 98" and a C7L 75" (both firmware
/// V8-0012T01-LF1V643) with flash/beep/subtitle test files. Other TVs do not
/// need them, so the correction is opt-in, with a profile for each model.
library;

import '../mpv/mpv.dart';
import '../utils/app_logger.dart';
import 'player_sync_offsets.dart';
import 'settings_service.dart';

/// Milliseconds to add to the player's `audio-delay` and `sub-delay`.
typedef TvSyncCorrection = ({int audioMs, int subtitleMs});

const TvSyncCorrection noTvSyncCorrection = (audioMs: 0, subtitleMs: 0);

/// Which TV's measurements to apply. Stored by name.
///
/// [c7k] and [c7l] keep the sound as it is and delay subtitles. [c7kLateAudio]
/// is for a C7K that has got into a state, cleared by a full restart, where
/// 1080p SDR sound runs late.
enum TvSyncProfile { off, c7k, c7l, c7kLateAudio }

/// What a correction depends on.
typedef _Format = ({int width, double fps, bool hdr, String codec});

bool _isUhd(_Format f) => f.width > 1920;
bool _isDolby(_Format f) => f.codec.contains('ac3') || f.codec.contains('ac-3') || f.codec.contains('ec-3');
bool _isDts(_Format f) => f.codec.contains('dts') || f.codec == 'dca';

/// The correction for one format. A negative audio value plays the sound
/// earlier; a positive subtitle value shows subtitles later. [audioCodec] is
/// the backend's name for it (`audio/eac3`, `ac3`, ...), if known. [tunneled]
/// only applies to ExoPlayer.
TvSyncCorrection tvSyncCorrectionFor({
  required TvSyncProfile profile,
  required int width,
  required double fps,
  required bool hdr,
  String? audioCodec,
  bool mpv = false,
  bool tunneled = false,
}) {
  final f = (width: width, fps: fps, hdr: hdr, codec: audioCodec?.toLowerCase() ?? '');
  TvSyncCorrection subtitles(int ms) => (audioMs: 0, subtitleMs: ms);
  return switch (profile) {
    TvSyncProfile.off => noTvSyncCorrection,
    TvSyncProfile.c7k => subtitles(
      mpv
          ? _c7kMpv(f)
          : tunneled
          ? _c7kTunneled(f)
          : _c7kExo(f),
    ),
    // Not measured tunneled; it uses the untunneled ExoPlayer values.
    TvSyncProfile.c7l => subtitles(mpv ? _c7lMpv(f) : _c7lExo(f)),
    // Tunneling itself cures the late sound.
    TvSyncProfile.c7kLateAudio => tunneled ? noTvSyncCorrection : _c7kLateAudio(f),
  };
}

// Subtitle delays, each from readings of the same 21 test files.

int _c7kMpv(_Format f) {
  if (f.fps >= 31) return _isUhd(f) ? 100 : 125;
  if (f.fps >= 27) return _isUhd(f) ? 200 : 250;
  return _isUhd(f) ? 300 : 350;
}

int _c7kExo(_Format f) {
  if (f.fps >= 31) return _isUhd(f) ? 50 : 100;
  if (f.fps >= 27) return _isUhd(f) ? 100 : 150;
  if (_isUhd(f)) return 300;
  if (_isDts(f)) return 300;
  return _isDolby(f) || f.hdr ? 350 : 250;
}

int _c7kTunneled(_Format f) {
  if (_isDts(f)) return 50;
  if (_isDolby(f)) {
    if (f.fps >= 31) return 50;
    if (f.fps < 24.5) return 150;
    return _isUhd(f) ? 100 : 50;
  }
  if (f.fps >= 31) return _isUhd(f) ? 50 : 100;
  if (f.fps >= 27) return _isUhd(f) ? 100 : 150;
  if (!_isUhd(f)) return 300;
  if (f.fps >= 24.5) return 200;
  return f.hdr ? 250 : 300;
}

int _c7lExo(_Format f) {
  // Dolby Digital (Plus): nearly in step at every size measured.
  if (_isDolby(f)) return 50;
  if (_isDts(f)) return 0;
  if (f.fps >= 31) return _isUhd(f) ? 50 : 100;
  if (f.fps >= 27) return _isUhd(f) ? 100 : 200;
  return _isUhd(f) && (f.hdr || f.fps >= 24.5) ? 250 : 300;
}

/// Under mpv, Dolby is as early as everything else and DTS a little more so.
int _c7lMpv(_Format f) {
  if (f.fps >= 31) return _isUhd(f) ? 100 : 125;
  if (_isDts(f)) return 350;
  if (f.fps >= 27) return 200;
  return _isUhd(f) && f.fps >= 24.5 ? 250 : 300;
}

/// The late-audio state, measured by video format alone.
TvSyncCorrection _c7kLateAudio(_Format f) {
  // 47.952 fps and up: only the subtitles run slightly early.
  if (f.fps >= 31) return (audioMs: 0, subtitleMs: 100);

  // Above 1920 wide (4K): subtitles are early, by less at higher rates in SDR.
  if (_isUhd(f)) {
    if (f.hdr || (f.fps >= 24.5 && f.fps < 27)) return (audioMs: 0, subtitleMs: 250);
    return (audioMs: 0, subtitleMs: f.fps < 24.5 ? 300 : 200);
  }

  // 1080p and below: HDR has early subtitles, SDR has late sound.
  return f.hdr ? (audioMs: 0, subtitleMs: 400) : (audioMs: -400, subtitleMs: 0);
}

/// The correction for what [Player.getStats] reports, or null while the size,
/// frame rate or (when [requireAudio], for a profile that uses it) audio codec
/// is still unknown.
///
/// ExoPlayer and mpv report the format under different keys.
TvSyncCorrection? tvSyncCorrectionFromStats(
  Map<String, dynamic> stats, {
  required TvSyncProfile profile,
  bool requireAudio = true,
}) {
  final tunneled = stats['tunnelingStatus'] == 'Active';
  // Writing an audio delay would turn tunneling off.
  if (tunneled && profile == TvSyncProfile.c7kLateAudio) return noTvSyncCorrection;

  double? number(Object? raw) {
    final value = raw is num ? raw.toDouble() : double.tryParse(raw?.toString() ?? '');
    return value != null && value > 0 ? value : null;
  }

  final width = number(stats['video-params/w'] ?? stats['videoWidth']);
  // A tunneled ExoPlayer session renders no frames back to measure a rate
  // from, which leaves the server's.
  final fps = number(stats['container-fps'] ?? stats['videoFps'] ?? stats['contentFps']);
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
  if (profile != TvSyncProfile.c7kLateAudio && requireAudio && (audioCodec == null || audioCodec.isEmpty)) return null;

  return tvSyncCorrectionFor(
    profile: profile,
    width: width.toInt(),
    fps: fps,
    hdr: hdr,
    audioCodec: audioCodec,
    // Only mpv reports its own property names, including as ExoPlayer's fallback.
    mpv: stats.containsKey('video-params/w'),
    tunneled: tunneled,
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
