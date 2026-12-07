class FirebaseConfig {
  final String apiKey;
  final String projectId;
  final String iosBundleId;

  const FirebaseConfig({
    required this.apiKey,
    required this.projectId,
    required this.iosBundleId,
  });
}

class DefaultFirebaseOptions {
  static const FirebaseConfig currentPlatform = FirebaseConfig(
    apiKey: 'AIzaSyD5eDqh70ZNN9KQ8DMaPYEaeCZ4d6wlu1Q',
    projectId: 'emom-timer-sync',
    iosBundleId: 'com.rohitraghuwanshi.emomTimerFlutter',
  );
}
