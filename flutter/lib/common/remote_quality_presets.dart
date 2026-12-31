/// Opt-in remote quality presets. Defaults stay Balanced / 30 FPS; a preset is
/// only applied when the user explicitly selects it.
class RemoteQualityPreset {
  const RemoteQualityPreset({
    required this.id,
    required this.label,
    required this.imageQuality,
    required this.customImageQuality,
    required this.customFps,
  });

  final String id;
  final String label;
  final String imageQuality;
  final int customImageQuality;
  final int customFps;

  Map<String, String> get options => {
        kRemoteImageQualityOptionKey: imageQuality,
        kCustomImageQualityOptionKey: '$customImageQuality',
        kCustomFpsOptionKey: '$customFps',
      };
}

const String kRemoteImageQualityOptionKey = 'image_quality';
const String kCustomImageQualityOptionKey = 'custom_image_quality';
const String kCustomFpsOptionKey = 'custom-fps';
const String _kCustomImageQuality = 'custom';

/// Locally validated baseline: custom image quality 50 + custom FPS 60.
/// This is a request, not a guarantee: server QoS may reduce FPS/bitrate.
const RemoteQualityPreset kRemoteQualityPreset60Fps = RemoteQualityPreset(
  id: '60fps-custom-50',
  label: '60 FPS (50%)',
  imageQuality: _kCustomImageQuality,
  customImageQuality: 50,
  customFps: 60,
);

const List<RemoteQualityPreset> kRemoteQualityPresets = [
  kRemoteQualityPreset60Fps,
];

bool matchesRemoteQualityPreset(
  RemoteQualityPreset preset, {
  required String imageQuality,
  required int customImageQuality,
  required int customFps,
}) =>
    preset.imageQuality == imageQuality &&
    preset.customImageQuality == customImageQuality &&
    preset.customFps == customFps;

/// Applies a preset through an injected option setter; production passes
/// `bind.mainSetUserDefaultOption`. Only the preset's own keys are written;
/// QoS thresholds, defaults, and server settings are left untouched.
Future<void> applyRemoteQualityPreset(
  RemoteQualityPreset preset,
  Future<void> Function(String key, String value) setOption,
) async {
  for (final entry in preset.options.entries) {
    await setOption(entry.key, entry.value);
  }
}
