abstract final class BuildConfig {
  static const int versionCode = int.fromEnvironment(
    'ds.code',
    defaultValue: 1,
  );
  static const String versionName = String.fromEnvironment(
    'ds.name',
    defaultValue: '0.1.0',
  );

  static const int buildTime = int.fromEnvironment('ds.time');
  static const String commitHash = String.fromEnvironment(
    'ds.hash',
    defaultValue: 'N/A',
  );

  /// Releases 页（插件分发渠道，docs/plugin/PLUGIN-DISTRIBUTION.md §一）
  static const String releasesUrl =
      'https://github.com/lvsehuiyicm/OpenDsPlayer/releases';
}
