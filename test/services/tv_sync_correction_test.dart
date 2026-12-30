import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/mpv/mpv.dart';
import 'package:plezy/services/player_sync_offsets.dart';
import 'package:plezy/services/settings_service.dart';
import 'package:plezy/services/tv_sync_correction.dart';

import '../test_helpers/prefs.dart';

void main() {
  TvSyncCorrection of(int width, double fps, {bool hdr = false}) =>
      tvSyncCorrectionFor(width: width, fps: fps, hdr: hdr);

  test('each measured format gets its own offsets', () {
    expect(of(1920, 23.976), (audioMs: -400, subtitleMs: 0));
    expect(of(1280, 23.976), (audioMs: -400, subtitleMs: 0));
    expect(of(1920, 29.97), (audioMs: -400, subtitleMs: 0));
    expect(of(1920, 23.976, hdr: true), (audioMs: 0, subtitleMs: 400));
    expect(of(3840, 23.976), (audioMs: 0, subtitleMs: 300));
    expect(of(3840, 25), (audioMs: 0, subtitleMs: 250));
    expect(of(3840, 29.97), (audioMs: 0, subtitleMs: 200));
    expect(of(3840, 23.976, hdr: true), (audioMs: 0, subtitleMs: 250));
    expect(of(1920, 47.952), (audioMs: 0, subtitleMs: 100));
    expect(of(3840, 59.94, hdr: true), (audioMs: 0, subtitleMs: 100));
  });

  test('reads both backends\' stats', () {
    expect(tvSyncCorrectionFromStats({'videoWidth': 1920, 'videoFps': 25.0, 'colorTransfer': 3}), (
      audioMs: -400,
      subtitleMs: 0,
    ));
    expect(tvSyncCorrectionFromStats({'videoWidth': 1920, 'videoFps': 23.976, 'colorTransfer': 6}), (
      audioMs: 0,
      subtitleMs: 400,
    ));
    expect(
      tvSyncCorrectionFromStats({'video-params/w': '3840', 'container-fps': '23.976', 'video-params/gamma': 'pq'}),
      (audioMs: 0, subtitleMs: 250),
    );
  });

  test('an unknown format is not guessed, and a tunneled session is left alone', () {
    expect(tvSyncCorrectionFromStats({}), isNull);
    expect(tvSyncCorrectionFromStats({'videoWidth': 1920}), isNull);
    expect(
      tvSyncCorrectionFromStats({'videoWidth': 1920, 'videoFps': 25.0, 'tunnelingStatus': 'Active'}),
      noTvSyncCorrection,
    );
  });

  group('corrector', () {
    late _FakePlayer player;
    late TvSyncCorrector corrector;

    setUp(() async {
      resetSharedPreferencesForTest();
      SettingsService.resetForTesting();
      final settings = await SettingsService.getInstance();
      await settings.write(SettingsService.tvSyncCorrection, true);
      player = _FakePlayer();
      corrector = TvSyncCorrector(retryDelay: Duration.zero, attempts: 3);
    });

    test('adds to the viewer\'s offset without replacing it', () async {
      final offsets = PlayerSyncOffsets.of(player);
      offsets.recordApplied(PlayerSyncOffsets.audioProperty, 100);
      player.stats = [
        {},
        {'videoWidth': 1920, 'videoFps': 23.976},
      ];

      await corrector.apply(player, isCurrent: () => true);

      expect(player.writes, [('audio-delay', '-0.3')]);
      expect(offsets.audioMs, 100, reason: 'the correction is not the viewer\'s setting');

      await offsets.write(PlayerSyncOffsets.audioProperty, 0);
      expect(player.writes.last, ('audio-delay', '-0.4'));
    });

    test('does not rewrite on a seek, and clears when turned off', () async {
      player.stats = [
        {'videoWidth': 1920, 'videoFps': 23.976},
      ];
      await corrector.apply(player, isCurrent: () => true);
      await corrector.apply(player, isCurrent: () => true);
      expect(player.writes, hasLength(1));

      await SettingsService.instance.write(SettingsService.tvSyncCorrection, false);
      await corrector.apply(player, isCurrent: () => true);
      expect(player.writes.last, ('audio-delay', '0.0'));
    });

    test('writes nothing for a player that is gone', () async {
      player.stats = [
        {'videoWidth': 1920, 'videoFps': 23.976},
      ];
      await corrector.apply(player, isCurrent: () => false);
      expect(player.writes, isEmpty);
    });
  });
}

class _FakePlayer implements Player {
  final List<(String, String)> writes = [];
  List<Map<String, dynamic>> stats = [{}];

  @override
  Future<Map<String, dynamic>> getStats() async => stats.length > 1 ? stats.removeAt(0) : stats.first;

  @override
  Future<void> setProperty(String name, String value) async => writes.add((name, value));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
