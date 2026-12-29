abstract interface class NotificationService {
  Future<void> init();

  Future<void> show({
    required int id,
    required String title,
    required String body,
  });
}
