import 'dart:async';
import 'dart:isolate';

typedef ChannelSend = void Function(Object? message);

/// Runs in the worker isolate. Must be a top-level or static function.
typedef WorkerEntry = Future<void> Function(
  ChannelSend send,
  Stream<Object?> inbox,
);

const workersSupported = true;

/// Start [entry] in a new isolate. [onMessage] receives everything it sends and
/// [onError] its uncaught errors, which do not stop it. [onExit] fires once if
/// the isolate dies or returns, with the error [entry] threw, if any.
Future<(ChannelSend, void Function())> startWorker(
  WorkerEntry entry, {
  required void Function(Object? message) onMessage,
  required void Function(Object error, StackTrace stack) onError,
  required void Function(String? error) onExit,
}) async {
  final port = ReceivePort();
  final ready = Completer<SendPort>();
  String? failure;
  port.listen((message) {
    switch (message) {
      case SendPort():
        ready.complete(message);
      case null:
        port.close();
        if (!ready.isCompleted) {
          ready.completeError(StateError(failure ?? 'Worker exited'));
        }
        onExit(failure);
      case ['shalom.worker.error', final Object error]:
        failure = '$error';
      default:
        onMessage(message);
    }
  });
  final errors = ReceivePort();
  errors.listen((error) {
    final [Object? message, Object? stack] = error as List;
    onError(RemoteError('$message', '$stack'), StackTrace.fromString('$stack'));
  });
  await Isolate.spawn(
    _boot,
    (port.sendPort, entry),
    onError: errors.sendPort,
    onExit: port.sendPort,
    errorsAreFatal: false,
    debugName: 'shalom-worker',
  );
  final send = await ready.future;
  return (
    send.send,
    () {
      port.close();
      errors.close();
    },
  );
}

Future<void> _boot((SendPort, WorkerEntry) args) async {
  final (host, entry) = args;
  final inbox = ReceivePort();
  host.send(inbox.sendPort);
  try {
    await entry(host.send, inbox);
  } catch (error, stack) {
    host.send(['shalom.worker.error', '$error\n$stack']);
    // Timers or ports left open must not keep a failed worker alive.
    Isolate.exit();
  } finally {
    inbox.close();
  }
}
