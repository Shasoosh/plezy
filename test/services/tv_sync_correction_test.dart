import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/mpv/mpv.dart';
import 'package:plezy/services/player_sync_offsets.dart';
import 'package:plezy/services/settings_service.dart';
import 'package:plezy/services/tv_sync_correction.dart';

import '../test_helpers/prefs.dart';

void main() {
  TvSyncCorrection of(int width, double fps, {bool hdr = false}) =>
      tvSyncCorrectionFor(profile: TvSyncProfile.c7kLateAudio, width: width, fps: fps, hdr: hdr);

  TvSyncCorrection? read(Map<String, dynamic> stats) =>
      tvSyncCorrectionFromStats(stats, profile: TvSyncProfile.c7kLateAudio);

  int c7l(int width, double fps, {bool hdr = false, String codec = 'aac'}) {
    final correction = tvSyncCorrectionFor(
      profile: TvSyncProfile.c7l,
      width: width,
      fps: fps,
      hdr: hdr,
      audioCodec: codec,
    );
    expect(correction.audioMs, 0, reason: 'the C7L keeps sound in step');
    return correction.subtitleMs;
  }

  test('C7L subtitles follow frame rate and size', () {
    expect(c7l(1920, 23.976), 300);
    expect(c7l(1280, 23.976), 300);
    expect(c7l(1920, 23.976, hdr: true), 300);
    expect(c7l(1920, 25, codec: 'flac'), 300);
    expect(c7l(3840, 23.976), 300);
    expect(c7l(3840, 25), 250);
    expect(c7l(3840, 23.976, hdr: true), 250);
    expect(c7l(1920, 29.97), 200);
    expect(c7l(3840, 29.97), 100);
    expect(c7l(1920, 50), 100);
    expect(c7l(3840, 59.94), 50);
  });

  test('C7L Dolby and DTS audio need little or nothing', () {
    for (final codec in ['ac3', 'eac3', 'audio/ac3', 'audio/eac3-joc']) {
      expect(c7l(1920, 25, codec: codec), 50, reason: codec);
      expect(c7l(3840, 23.976, hdr: true, codec: codec), 50, reason: codec);
    }
    for (final codec in ['dts', 'audio/vnd.dts', 'audio/vnd.dts.hd']) {
      expect(c7l(1920, 25, codec: codec), 0, reason: codec);
    }
  });

  test('C7L under mpv has its own values', () {
    int mpv(String width, String fps, String codec) => tvSyncCorrectionFromStats({
      'video-params/w': width,
      'container-fps': fps,
      'audio-codec-name': codec,
    }, profile: TvSyncProfile.c7l)!.subtitleMs;

    for (final codec in ['aac', 'flac', 'ac3', 'eac3']) {
      expect(mpv('1920', '25', codec), 300, reason: codec);
    }
    expect(mpv('1920', '25', 'dts'), 350);
    expect(mpv('3840', '23.976', 'aac'), 300);
    expect(mpv('3840', '25', 'aac'), 250);
    expect(mpv('3840', '29.97', 'aac'), 200);
    expect(mpv('1920', '50', 'eac3'), 125);
    expect(mpv('3840', '59.94', 'aac'), 100);
  });

  test('the C7L profile waits for the audio codec, then does without it', () {
    const stats = {'videoWidth': 1920, 'videoFps': 25.0};
    expect(tvSyncCorrectionFromStats(stats, profile: TvSyncProfile.c7l), isNull);
    expect(tvSyncCorrectionFromStats(stats, profile: TvSyncProfile.c7l, requireAudio: false), (
      audioMs: 0,
      subtitleMs: 300,
    ));
    expect(tvSyncCorrectionFromStats({...stats, 'audioMimeType': 'audio/ac3'}, profile: TvSyncProfile.c7l), (
      audioMs: 0,
      subtitleMs: 50,
    ));
  });

  test('the earlier on/off setting carries over as the C7K profile', () async {
    resetSharedPreferencesForTest();
    SettingsService.resetForTesting();
    final settings = await SettingsService.getInstance();
    expect(settings.read(SettingsService.tvSyncProfile), TvSyncProfile.off);

    await settings.write(SettingsService.legacyTvSyncCorrection, true);
    expect(settings.read(SettingsService.tvSyncProfile), TvSyncProfile.c7k);

    await settings.write(SettingsService.tvSyncProfile, TvSyncProfile.off);
    expect(settings.read(SettingsService.tvSyncProfile), TvSyncProfile.off);
  });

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
    expect(read({'videoWidth': 1920, 'videoFps': 25.0, 'colorTransfer': 3}), (audioMs: -400, subtitleMs: 0));
    expect(read({'videoWidth': 1920, 'videoFps': 23.976, 'colorTransfer': 6}), (audioMs: 0, subtitleMs: 400));
    expect(read({'video-params/w': '3840', 'container-fps': '23.976', 'video-params/gamma': 'pq'}), (
      audioMs: 0,
      subtitleMs: 250,
    ));
  });

  test('an unknown format is not guessed, and a tunneled session is left alone', () {
    expect(read({}), isNull);
    expect(read({'videoWidth': 1920}), isNull);
    expect(read({'videoWidth': 1920, 'videoFps': 25.0, 'tunnelingStatus': 'Active'}), noTvSyncCorrection);
  });

  // Every reading, in ms early, for test files S07E01 to S07E21.
  const files = [
    (1920, 23.976, false, 'aac'),
    (3840, 23.976, false, 'aac'),
    (1920, 23.976, true, 'aac'),
    (1920, 47.952, false, 'aac'),
    (1920, 25.0, false, 'aac'),
    (1920, 50.0, false, 'aac'),
    (1920, 29.97, false, 'aac'),
    (1920, 59.94, false, 'aac'),
    (3840, 23.976, true, 'aac'),
    (3840, 25.0, false, 'aac'),
    (3840, 29.97, false, 'aac'),
    (3840, 59.94, false, 'aac'),
    (3840, 59.94, true, 'aac'),
    (1280, 23.976, false, 'aac'),
    (1920, 25.0, false, 'ac3'),
    (1920, 25.0, false, 'eac3'),
    (1920, 23.976, false, 'ac3'),
    (1920, 25.0, false, 'dts'),
    (1920, 25.0, false, 'flac'),
    (3840, 25.0, false, 'ac3'),
    (3840, 23.976, true, 'eac3'),
  ];
  final readings = <String, (TvSyncProfile, bool, bool, List<int>)>{
    'C7K mpv': (
      TvSyncProfile.c7k,
      true,
      false,
      [
        400, 350, 300, 100, 350, 150, 250, 120, 300, 250, 200, 100, 100, 300, 300, 350, 350, 350, 350, 300, 300, //
      ],
    ),
    'C7K ExoPlayer': (
      TvSyncProfile.c7k,
      false,
      false,
      [
        250, 300, 350, 100, 250, 100, 150, 70, 250, 300, 100, 50, 50, 250, 350, 350, 350, 300, 250, 250, 300, //
      ],
    ),
    'C7K ExoPlayer tunneled': (
      TvSyncProfile.c7k,
      false,
      true,
      [
        300, 300, 300, 100, 300, 100, 150, 70, 250, 200, 100, 50, 50, 250, 50, 50, 150, 50, 350, 100, 150, //
      ],
    ),
    'C7L mpv': (
      TvSyncProfile.c7l,
      true,
      false,
      [
        300, 350, 350, 125, 300, 160, 200, 120, 300, 250, 200, 100, 100, 300, 300, 300, 300, 400, 300, 300, 300, //
      ],
    ),
    'C7L ExoPlayer': (
      TvSyncProfile.c7l,
      false,
      false,
      [
        300, 300, 300, 100, 300, 100, 200, 100, 250, 250, 100, 50, 50, 300, 50, 50, 50, 0, 300, 50, 50, //
      ],
    ),
  };

  for (final MapEntry(key: name, value: (profile, mpv, tunneled, early)) in readings.entries) {
    test('$name leaves every test file within 50 ms', () {
      for (var i = 0; i < files.length; i++) {
        final (width, fps, hdr, codec) = files[i];
        final correction = tvSyncCorrectionFor(
          profile: profile,
          width: width,
          fps: fps,
          hdr: hdr,
          audioCodec: codec,
          mpv: mpv,
          tunneled: tunneled,
        );
        expect(correction.audioMs, 0, reason: 'file ${i + 1}');
        expect(correction.subtitleMs, closeTo(early[i], 50), reason: 'file ${i + 1}');
      }
    });
  }

  test('a tunneled session uses the server\'s frame rate', () {
    expect(
      tvSyncCorrectionFromStats({
        'videoWidth': 1920,
        'videoFps': null,
        'contentFps': 23.976,
        'audioMimeType': 'audio/eac3',
        'tunnelingStatus': 'Active',
      }, profile: TvSyncProfile.c7k),
      (audioMs: 0, subtitleMs: 150),
    );
  });

  group('corrector', () {
    late _FakePlayer player;
    late TvSyncCorrector corrector;

    setUp(() async {
      resetSharedPreferencesForTest();
      SettingsService.resetForTesting();
      final settings = await SettingsService.getInstance();
      await settings.write(SettingsService.tvSyncProfile, TvSyncProfile.c7kLateAudio);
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

      await SettingsService.instance.write(SettingsService.tvSyncProfile, TvSyncProfile.off);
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
