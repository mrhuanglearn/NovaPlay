import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('iOS NativePlayerViewController guards seekSlider against durationMs <= 0 so dragging never seeks to 0', () {
    final vcSwift =
        File('packages/novaplay_ios/ios/Classes/Player/NativePlayerViewController.swift').readAsStringSync();

    final sliderIdx = vcSwift.indexOf('let slider = ThinSliderView(');
    expect(sliderIdx, greaterThanOrEqualTo(0));
    final sliderBlock = vcSwift.substring(sliderIdx, sliderIdx + 950);
    expect(sliderBlock, contains('guard !self.controller.isLive, dur > 0 else'));
    expect(vcSwift, contains('slider.isUserInteractionEnabled = !live && dur > 0'));
  });

  test('iOS MPV kernel uses synchronous loadfile fallback, refreshes duration on FILE_LOADED, and falls back to post-load seek',
      () {
    final mpvSwift = File('packages/novaplay_ios/ios/Classes/Player/IosMpvKernel.swift').readAsStringSync();

    // 1. Synchronous loadfile on worker queue so -4 fallback to 4-arg loadfile works on libmpv < 0.38
    expect(mpvSwift, contains('uzv_ios_mpv_command5(inst, "loadfile", url, "replace", "-1", startOpt)'));
    expect(mpvSwift, isNot(contains('uzv_ios_mpv_command_async5(inst, 0, "loadfile"')));
    expect(mpvSwift, contains('Locale(identifier: "en_US_POSIX")'));

    // 2. FILE_LOADED (case 8) reads duration and verifies initial startMs seek
    final fileLoadedIdx = mpvSwift.indexOf('case 8: // FILE_LOADED');
    final endFileIdx = mpvSwift.indexOf('case 7: // END_FILE');
    expect(fileLoadedIdx, greaterThanOrEqualTo(0));
    expect(endFileIdx, greaterThan(fileLoadedIdx));
    final fileLoadedBlock = mpvSwift.substring(fileLoadedIdx, endFileIdx);
    expect(fileLoadedBlock, contains('"duration"'));
    expect(fileLoadedBlock, contains('pendingWorkerInitialStartMs'));

    // 3. Manual seek cancels pendingWorkerInitialStartMs so FILE_LOADED cannot yank user seek back to introEndMs
    final seekIdx = mpvSwift.indexOf('func seekTo(_ ms: Int64)');
    final subIdx = mpvSwift.indexOf('func addExternalSubtitle(');
    expect(seekIdx, greaterThanOrEqualTo(0));
    expect(subIdx, greaterThan(seekIdx));
    final seekBlock = mpvSwift.substring(seekIdx, subIdx);
    expect(seekBlock, contains('pendingWorkerInitialStartMs = 0'));
  });

  test('iOS AVPlayer and VLC kernels apply startMs reliably on episode switch and keep durationMs updated', () {
    final kernelSwift = File('packages/novaplay_ios/ios/Classes/Player/IosPlayerKernel.swift').readAsStringSync();

    // 1. AVPlayer must NOT seek an unattached .unknown AVPlayerItem before replaceCurrentItem
    final loadAvIdx = kernelSwift.indexOf('private func loadWithAvPlayer(');
    final loadMpvIdx = kernelSwift.indexOf('private func loadWithMpvPlayer(');
    expect(loadAvIdx, greaterThanOrEqualTo(0));
    expect(loadMpvIdx, greaterThan(loadAvIdx));
    final loadAvBlock = kernelSwift.substring(loadAvIdx, loadMpvIdx);
    expect(loadAvBlock, isNot(contains('item.seek(to: target')));
    expect(loadAvBlock, contains('avPendingInitialStartMs'));
    expect(loadAvBlock, contains('avAppliedInitialSeek'));

    // 2. AVPlayer observes item.duration via KVO and cleans it up
    expect(kernelSwift, contains('durationObs = item.observe(\\.duration'));
    final cleanupIdx = kernelSwift.indexOf('private func cleanupAvItemObservers()');
    expect(cleanupIdx, greaterThanOrEqualTo(0));
    final cleanupBlock = kernelSwift.substring(cleanupIdx, cleanupIdx + 500);
    expect(cleanupBlock, contains('durationObs?.invalidate(); durationObs = nil'));

    // 3. VLC passes :start-time= option when startMs > 0, updates durationMs even during seek,
    //    and never uses `if let ... = VLCTime(...)` directly because MobileVLCKit imports VLCTime(number:) as non-optional.
    expect(kernelSwift, contains(':start-time='));
    expect(RegExp(r'if\s+let\s+\w+\s*=\s*VLCTime\(').hasMatch(kernelSwift), isFalse);

    // 4. Manual seek clears both AVPlayer and VLC pending initial start targets
    final seekIdx = kernelSwift.indexOf('func seekTo(_ ms: Int64)');
    expect(seekIdx, greaterThanOrEqualTo(0));
    final seekBlock = kernelSwift.substring(seekIdx, seekIdx + 900);
    expect(seekBlock, contains('avAppliedInitialSeek = true'));
    expect(seekBlock, contains('avPendingInitialStartMs = 0'));
  });

  test('IosPlayerController clears autoSkippedIntro on manual seek and supports short-episode head/tail skip', () {
    final ctrlSwift = File('packages/novaplay_ios/ios/Classes/Player/IosPlayerController.swift').readAsStringSync();

    // 1. Manual seekTo clears autoSkippedIntroThisEpisode so post-seek playing transition never calls seekTo(0)
    final seekIdx = ctrlSwift.indexOf('func seekTo(_ ms: Int64)');
    final seekByIdx = ctrlSwift.indexOf('func seekBy(seconds: Int)');
    expect(seekIdx, greaterThanOrEqualTo(0));
    expect(seekByIdx, greaterThan(seekIdx));
    final seekBlock = ctrlSwift.substring(seekIdx, seekByIdx);
    expect(seekBlock, contains('autoSkippedIntroThisEpisode = false'));

    // 2. Short dramas (>= 30s) can skip outro instead of requiring 180_000ms (3 minutes)
    expect(ctrlSwift, contains('minAutoOutroDurationMs: Int64 = 30_000'));
    expect(ctrlSwift, contains('minMainContentMs: Int64 = 15_000'));
    expect(ctrlSwift, isNot(contains('dur < introEndMs + 60_000')));
    expect(ctrlSwift, contains('reconcileAutoSkippedIntroIfNeeded()'));
  });
}
