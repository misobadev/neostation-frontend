abstract final class RommDownloadConcurrency {
  static const int defaultValue = 3;
  static const int min = 1;
  static const int max = 8;

  static int normalize(int value) => value.clamp(min, max);
}
