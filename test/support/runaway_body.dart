import 'dart:async';

/// A response body that keeps coming: one chunk of [chunkSize] bytes per
/// turn of the event loop, for as long as it is listened to. It tells a test
/// how far a reader went before it gave the body up, and that it did: a body
/// never listened to is not [cancelled], and keeps its connection open.
///
/// It does end, after [maxChunks] chunks, far past any limit a test sets: a
/// reader with no limit then fails its test on what it read, instead of
/// filling memory until the test times out.
class RunawayBody {
  RunawayBody(this.chunkSize, {this.maxChunks = 1000}) {
    _controller = StreamController<List<int>>(
      onListen: _pump,
      onCancel: () => cancelled = true,
    );
  }

  final int chunkSize;
  final int maxChunks;
  late final StreamController<List<int>> _controller;

  /// Whether the reader gave the body up before its end.
  bool cancelled = false;

  /// How many chunks were sent before the reader gave up.
  int chunksSent = 0;

  Stream<List<int>> get stream => _controller.stream;

  Future<void> _pump() async {
    while (chunksSent < maxChunks) {
      // Before the chunk, so a reader that gives the body up at once is sent
      // nothing.
      await Future<void>.delayed(Duration.zero);
      if (cancelled) return;
      chunksSent++;
      _controller.add(List.filled(chunkSize, 7));
    }
    if (!cancelled) await _controller.close();
  }
}
