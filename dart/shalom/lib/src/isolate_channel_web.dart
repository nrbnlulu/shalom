typedef ChannelSend = void Function(Object? message);

typedef WorkerEntry = Future<void> Function(
  ChannelSend send,
  Stream<Object?> inbox,
);

const workersSupported = false;

Future<(ChannelSend, void Function())> startWorker(
  WorkerEntry entry, {
  required void Function(Object? message) onMessage,
  required void Function(Object error, StackTrace stack) onError,
  required void Function(String? error) onExit,
}) => throw UnsupportedError('Worker isolates are not available on the web');
