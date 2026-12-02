import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('UzvIosMpvBridge C interface RX byte sampler sums physical links without double-counting VPN/loopback',
      () async {
    final bridgeC = File('packages/novaplay_ios/ios/Classes/Player/UzvIosMpvBridge.c').readAsStringSync();
    expect(bridgeC, contains('uzv_ios_sum_iface_rx_samples'));

    final tmpDir = await Directory.systemTemp.createTemp('uzv_iface_rx_test_');
    addTearDown(() => tmpDir.delete(recursive: true));

    final bridgeAbsPath = File('packages/novaplay_ios/ios/Classes/Player/UzvIosMpvBridge.c').absolute.path;
    final harnessFile = File('${tmpDir.path}/harness.c');
    await harnessFile.writeAsString('''
#include <assert.h>
#include "$bridgeAbsPath"

int main(void) {
    const unsigned int UP = 0x1;
    const unsigned int LOOPBACK = 0x8;

    // 1. Empty / null safety
    assert(uzv_ios_sum_iface_rx_samples(NULL, 0, UP, LOOPBACK) == 0);

    // 2. Wi-Fi (en0) + Cellular (pdp_ip0) + VPN tunnel (utun2) + Loopback (lo0) + down en1:
    //    Only active physical interfaces (en0 + pdp_ip0) are summed; utun2 & lo0 are NOT double-counted.
    const UzvIfaceRxSample mixed[] = {
        {"lo0", UP | LOOPBACK, true, 999999},
        {"en0", UP, true, 120000},
        {"en0", UP, false, 120000}, // non-AF_LINK address entry must be ignored
        {"en1", 0, true, 500000},   // interface down must be ignored
        {"pdp_ip0", UP, true, 30000},
        {"utun2", UP, true, 150000},
    };
    assert(uzv_ios_sum_iface_rx_samples(mixed, sizeof(mixed) / sizeof(mixed[0]), UP, LOOPBACK) == 150000);

    // 3. Fallback interface (e.g. USB/bridge) when no en*/pdp_ip* link is up, still excluding lo*/utun*/ipsec*
    const UzvIfaceRxSample bridge_only[] = {
        {"lo0", UP | LOOPBACK, true, 50000},
        {"utun0", UP, true, 80000},
        {"bridge100", UP, true, 42000},
    };
    assert(uzv_ios_sum_iface_rx_samples(bridge_only, sizeof(bridge_only) / sizeof(bridge_only[0]), UP, LOOPBACK) == 42000);
    return 0;
}
''');

    final binPath = '${tmpDir.path}/harness_bin';
    final compile = await Process.run('cc', [
      '-std=c11',
      '-Wall',
      '-Wextra',
      '-Werror',
      '-Ipackages/novaplay_ios/ios/Classes/Player',
      harnessFile.path,
      '-ldl',
      '-lpthread',
      '-o',
      binPath,
    ]);
    expect(compile.exitCode, 0, reason: 'cc failed:\n${compile.stdout}\n${compile.stderr}');

    final run = await Process.run(binPath, const []);
    expect(run.exitCode, 0, reason: 'harness failed:\n${run.stdout}\n${run.stderr}');
  });

  test('UzvIosMpvBridge.c itself compiles cleanly on host C11 compiler', () async {
    final tmpDir = await Directory.systemTemp.createTemp('uzv_bridge_compile_');
    addTearDown(() => tmpDir.delete(recursive: true));
    final objPath = '${tmpDir.path}/UzvIosMpvBridge.o';
    final compile = await Process.run('cc', [
      '-std=c11',
      '-Wall',
      '-Wextra',
      '-Werror',
      '-c',
      'packages/novaplay_ios/ios/Classes/Player/UzvIosMpvBridge.c',
      '-Ipackages/novaplay_ios/ios/Classes/Player',
      '-o',
      objPath,
    ]);
    expect(compile.exitCode, 0, reason: 'UzvIosMpvBridge.c compile failed:\n${compile.stdout}\n${compile.stderr}');
  });

  test('iOS AVPlayer, MPV, and VLC seek-buffering and live speed contracts stay aligned', () {
    final bridgeH = File('packages/novaplay_ios/ios/Classes/Player/UzvIosMpvBridge.h').readAsStringSync();
    final mpvSwift = File('packages/novaplay_ios/ios/Classes/Player/IosMpvKernel.swift').readAsStringSync();
    final kernelSwift = File('packages/novaplay_ios/ios/Classes/Player/IosPlayerKernel.swift').readAsStringSync();
    final uiSwift = File('packages/novaplay_ios/ios/Classes/Player/IosPlayerUi.swift').readAsStringSync();
    final vcSwift = File('packages/novaplay_ios/ios/Classes/Player/NativePlayerViewController.swift').readAsStringSync();

    // 1. C bridge exposes interface RX byte counter
    expect(bridgeH, contains('uint64_t uzv_ios_read_iface_rx_bytes(void);'));

    // 2. MPV: obsTimePos must NOT prematurely clear isSeeking before PLAYBACK_RESTART (case 21)
    final obsTimeIdx = mpvSwift.indexOf('case Self.obsTimePos:');
    final obsDurIdx = mpvSwift.indexOf('case Self.obsDuration:');
    expect(obsTimeIdx, greaterThanOrEqualTo(0));
    expect(obsDurIdx, greaterThan(obsTimeIdx));
    final obsTimeBlock = mpvSwift.substring(obsTimeIdx, obsDurIdx);
    expect(obsTimeBlock, isNot(contains('self.isSeeking = false')));
    expect(obsTimeBlock, contains('guard !self.isSeeking else { return }'));

    // 3. VLC: .opening / .buffering must always report "buffering" even when player.isPlaying is true
    final vlcStateIdx = kernelSwift.indexOf('case .opening, .buffering:');
    final vlcPlayingIdx = kernelSwift.indexOf('case .playing:', vlcStateIdx >= 0 ? vlcStateIdx : 0);
    expect(vlcStateIdx, greaterThanOrEqualTo(0));
    expect(vlcPlayingIdx, greaterThan(vlcStateIdx));
    final vlcBufferingBlock = kernelSwift.substring(vlcStateIdx, vlcPlayingIdx);
    expect(vlcBufferingBlock, isNot(contains('self.updateState("playing")')));
    expect(vlcBufferingBlock, contains('self.updateState("buffering")'));

    // 4. AVPlayer + unified periodic metrics polling during stalled seeks
    expect(kernelSwift, contains('avAwaitingFrameAfterSeek'));
    expect(kernelSwift, contains('isPlaybackBufferEmpty'));
    expect(kernelSwift, contains('func pollPlaybackMetrics()'));
    expect(kernelSwift, contains('uzv_ios_read_iface_rx_bytes()'));
    expect(kernelSwift, contains('lastFallbackIfaceSpeed'));

    // VLC must not freeze vlcPostSeekAnchorMs behind a 15s target distance cap and must bump seekSerial on .ended
    expect(kernelSwift, isNot(contains('abs(pos - self.vlcSeekTargetMs) <= 15_000')));
    final vlcEndedIdx = kernelSwift.indexOf('case .ended:');
    expect(vlcEndedIdx, greaterThan(vlcPlayingIdx));
    final vlcEndedBlock = kernelSwift.substring(vlcEndedIdx, vlcEndedIdx + 260);
    expect(vlcEndedBlock, contains('self.seekSerial &+= 1'));

    // MPV must clear isSeeking on failed async seek command replies (case 5) and guard PLAYBACK_RESTART by seekGeneration
    expect(mpvSwift, contains('case 5:'));
    expect(mpvSwift, contains('seekGeneration'));

    // mpvEngineDidUpdateMetrics must preserve fallback interface speed instead of overwriting to 0
    final mpvMetricsIdx = kernelSwift.indexOf('func mpvEngineDidUpdateMetrics()');
    final mpvFailIdx = kernelSwift.indexOf('func mpvEngineDidFail(', mpvMetricsIdx >= 0 ? mpvMetricsIdx : 0);
    expect(mpvMetricsIdx, greaterThan(0));
    expect(mpvFailIdx, greaterThan(mpvMetricsIdx));
    final mpvMetricsBlock = kernelSwift.substring(mpvMetricsIdx, mpvFailIdx);
    expect(mpvMetricsBlock, contains('sampleFallbackInterfaceSpeed'));

    // 5. RingSpinnerView & NativePlayerViewController wire periodic polling and spinner continuity
    expect(uiSwift, contains('func ensureSpinning()'));
    expect(vcSwift, contains('controller.kernel.pollPlaybackMetrics()'));
    expect(vcSwift, contains('loadingSpinner.ensureSpinning()'));
  });
}
