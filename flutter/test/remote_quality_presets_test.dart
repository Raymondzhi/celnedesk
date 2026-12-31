import 'package:flutter_hbb/common/remote_quality_presets.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('60 FPS preset uses the locally validated custom 50 / 60 values', () {
    expect(kRemoteQualityPreset60Fps.imageQuality, kRemoteImageQualityCustom);
    expect(kRemoteQualityPreset60Fps.customImageQuality, 50);
    expect(kRemoteQualityPreset60Fps.customFps, 60);
    expect(kRemoteImageQualityOptionKey, kOptionImageQuality);

    // Selecting a preset must not change the product defaults.
    expect(kRemoteImageQualityBalanced, 'balanced');
    expect(kDefaultFps, 30);
    expect(kDefaultQuality, 50);
  });

  test('preset matching requires all three values', () {
    expect(
        matchesRemoteQualityPreset(
          kRemoteQualityPreset60Fps,
          imageQuality: kRemoteImageQualityCustom,
          customImageQuality: 50,
          customFps: 60,
        ),
        isTrue);
    expect(
        matchesRemoteQualityPreset(
          kRemoteQualityPreset60Fps,
          imageQuality: kRemoteImageQualityBalanced,
          customImageQuality: 50,
          customFps: 60,
        ),
        isFalse);
    expect(
        matchesRemoteQualityPreset(
          kRemoteQualityPreset60Fps,
          imageQuality: kRemoteImageQualityCustom,
          customImageQuality: 100,
          customFps: 60,
        ),
        isFalse);
    expect(
        matchesRemoteQualityPreset(
          kRemoteQualityPreset60Fps,
          imageQuality: kRemoteImageQualityCustom,
          customImageQuality: 50,
          customFps: 30,
        ),
        isFalse);
  });

  test('applying the preset writes only its three options', () async {
    final writes = <String, String>{};
    final order = <String>[];
    await applyRemoteQualityPreset(kRemoteQualityPreset60Fps, (key, value) async {
      writes[key] = value;
      order.add(key);
    });
    expect(writes, {
      'image_quality': 'custom',
      'custom_image_quality': '50',
      'custom-fps': '60',
    });
    expect(order, ['image_quality', 'custom_image_quality', 'custom-fps']);
  });

  test('preset list is opt-in and has unique ids', () {
    expect(kRemoteQualityPresets, isNotEmpty);
    expect(kRemoteQualityPresets.map((p) => p.id).toSet().length,
        kRemoteQualityPresets.length);
    expect(kRemoteQualityPresets, contains(kRemoteQualityPreset60Fps));
  });
}
