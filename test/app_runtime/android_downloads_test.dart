import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/app_runtime/android_downloads.dart';
import 'package:venera_plus/features/local_comics/download.dart';
import 'package:venera_plus/features/local_comics/local.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/comic_type.dart';

import '../support/sqlite.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('venera/downloads');
  const codec = StandardMethodCodec();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];
  final owners = <AndroidDownloads>[];
  late Directory root;
  late LocalManager manager;
  late _Task first;

  AndroidDownloads attach() {
    final owner = AndroidDownloads(manager: manager, channel: channel);
    owners.add(owner);
    owner.start();
    return owner;
  }

  Iterable<MethodCall> methods(String name) =>
      calls.where((call) => call.method == name);
  Map<dynamic, dynamic> args(MethodCall call) => call.arguments as Map;

  Future<void> event(String method, Map<dynamic, dynamic> arguments) async {
    final done = Completer<void>();
    messenger.handlePlatformMessage(
      channel.name,
      codec.encodeMethodCall(MethodCall(method, arguments)),
      (_) => done.complete(),
    );
    await done.future;
    await pumpEventQueue();
  }

  setUp(() {
    LocalManager.resetForTesting();
    root = Directory.systemTemp.createTempSync('android-downloads-');
    App.dataPath = root.path;
    manager = LocalManager();
    first = _Task('first');
    manager.downloadingTasks.add(first);
    calls.clear();
    owners.clear();
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return call.method == 'start' ? true : null;
    });
  });

  tearDown(() async {
    for (final owner in owners) {
      await owner.close();
    }
    await manager.pendingDownloadTaskWrites;
    LocalManager.resetForTesting();
    messenger.setMockMethodCallHandler(channel, null);
    root.deleteSync(recursive: true);
  });

  test(
    'restored tasks stay paused; active queue owns one foreground session',
    () async {
      final owner = attach();
      await pumpEventQueue();
      expect(calls.map((call) => call.method), ['bind']);
      first.resume();
      await pumpEventQueue();
      expect(methods('start'), hasLength(1));
      first.amount = 0.45;
      first.waiting = true;
      first.emit();
      await pumpEventQueue();
      expect(args(methods('update').last)['progress'], 450);
      expect(args(methods('update').last)['waiting'], isTrue);
      expect(args(methods('update').last).containsKey('title'), isFalse);
      owner.didChangeAppLifecycleState(AppLifecycleState.paused);
      await pumpEventQueue();
      expect(methods('stop'), isEmpty);
      final start = args(methods('start').single);
      await event('networkAvailable', {'owner': start['owner']});
      expect(first.wakes, 1);
      first.pause();
      await pumpEventQueue();
      expect(methods('stop'), hasLength(1));
      owner.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await event('networkAvailable', {'owner': start['owner']});
      expect(first.resumes, 1);
      expect(first.wakes, 1);
      expect(methods('start'), hasLength(1));
    },
  );

  for (final (scenario, fail, reason, retryFirst) in [
    ('成功后保持会话接续 C', false, null, false),
    ('失败时回滚并停止', true, null, false),
    ('等待时收到通知暂停，C 保存手动暂停且 C/D 均不启动', false, 'notification_pause', false),
    ('等待时收到系统停止，C/D 均不启动且保留系统停止语义', false, 'system_timeout', false),
    ('Retry A 后收到通知暂停，仅 A 保存手动暂停', false, 'notification_pause', true),
    ('Retry A 后收到系统停止，A/C/D 均不自动启动', false, 'system_timeout', true),
    ('Retry A 后收到系统停止，B 回滚时也不重建会话', true, 'system_timeout', true),
  ]) {
    test('后台完成 B 的落盘$scenario', () async {
      final pausedA = retryFirst && reason == 'notification_pause';
      final pausedC = !retryFirst && reason == 'notification_pause';
      File('${root.path}/local_path').writeAsStringSync(root.path);
      App.cachePath = root.path;
      LocalManager.debugSkipComicSourceInit = true;
      await manager.init();
      first.failed = true;
      final second = _Task('second');
      final third = _Task('third')..amount = 0.25;
      final fourth = reason == null ? null : _Task('fourth');
      manager.downloadingTasks.addAll([second, third, ?fourth]);
      var visible = true;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return call.method == 'start' ? visible : null;
      });
      final owner = attach();
      second.resume();
      await pumpEventQueue();
      final started = args(methods('start').single);
      final session = started['session'];
      visible = false;
      owner.didChangeAppLifecycleState(AppLifecycleState.paused);

      final checkpoint = _HeldCheckpoint(fail: fail);
      final completed = IOOverrides.runWithIOOverrides(
        () => manager.completeTask(second),
        checkpoint,
      );
      final result = fail
          ? expectLater(completed, throwsA(isA<FileSystemException>()))
          : completed;
      Future<void>? retried;
      Future<void>? stopped;
      try {
        await checkpoint.writing.future.timeout(const Duration(seconds: 5));
        await pumpEventQueue();
        expect(manager.downloadingTasks, [first, third, ?fourth]);
        expect(manager.activeDownloadTask, isNull);
        expect(third.resumes, 0);
        expect(methods('stop'), isEmpty);
        expect(methods('start'), hasLength(1));
        expect(args(methods('update').last)['session'], session);
        if (reason != null) {
          if (retryFirst) {
            retried = manager.resumeTask(first);
            expect(manager.activeDownloadTask, same(first));
            expect(first.resumes, 1);
          }
          stopped = event('stopped', {...started, 'reason': reason});
          await pumpEventQueue();
          expect(manager.foregroundDownloadTask, isNull);
          expect(first.isPausedByUser, pausedA);
          expect(third.isPausedByUser, pausedC);
          expect(first.isPaused, isTrue);
          expect(third.resumes, 0);
          expect(fourth!.resumes, 0);
          expect(methods('start'), hasLength(1));
        }
      } finally {
        checkpoint.release.complete();
        await result;
        await retried;
        await stopped;
      }

      if (fail) {
        expect(manager.downloadingTasks, [first, second, third, ?fourth]);
        expect(manager.foregroundDownloadTask, isNull);
        second.failed = true;
        second.pause();
        manager.downloadTaskFailed(second);
        await manager.pendingDownloadTaskWrites;
        if (reason == null) {
          await pumpEventQueue();
          expect(third.resumes, 0);
          expect(args(methods('stop').single)['session'], session);
          return;
        }
      }

      if (reason != null) {
        await pumpEventQueue();
        expect(manager.activeDownloadTask, isNull);
        expect(manager.downloadingTasks, [
          first,
          if (fail) second,
          third,
          fourth,
        ]);
        expect(third.resumes, 0);
        expect(fourth!.resumes, 0);
        expect(fourth.isPausedByUser, isFalse);
        expect(first.resumes, retryFirst ? 1 : 0);
        expect(first.isPausedByUser, pausedA);
        expect(methods('start'), hasLength(1));
        expect(methods('stop'), isEmpty);
        final snapshot =
            jsonDecode(
                  File(
                    '${root.path}/downloading_tasks.json',
                  ).readAsStringSync(),
                )
                as List;
        expect(
          {for (final task in snapshot) task['id']: task['pausedByUser']},
          {
            first.id: pausedA,
            if (fail) second.id: false,
            third.id: pausedC,
            fourth.id: false,
          },
        );
        return;
      }
      await pumpEventQueue();
      expect(manager.find(second.id, second.comicType), isNotNull);
      expect(manager.activeDownloadTask, same(third));
      expect(third.resumes, 1);
      expect(first.resumes, 0);
      expect(methods('start'), hasLength(1));
      expect(methods('stop'), isEmpty);
      expect(args(methods('update').last)['session'], session);
      expect(args(methods('update').last)['progress'], 250);
      expect(second.listeners, 0);
      expect(third.listeners, 1);

      await manager.completeTask(third);
      await pumpEventQueue();
      expect(manager.downloadingTasks.single, same(first));
      expect(args(methods('stop').single)['session'], session);
      expect(third.listeners, 0);
    }, skip: !isSqliteAvailable());
  }

  for (final reason in [
    'notification_pause',
    'system_timeout',
    'task_removed',
    'heartbeat_timeout',
  ]) {
    test(
      '$reason pauses and persists without reviving on foreground/network',
      () async {
        final owner = attach();
        first.resume();
        await pumpEventQueue();
        final start = args(methods('start').single);
        await event('stopped', {...start, 'session': 0, 'reason': reason});
        expect(first.isPaused, isFalse);
        await event('stopped', {...start, 'reason': reason});
        expect(first.isPaused, isTrue);
        final byUser = reason == 'notification_pause';
        expect(first.isPausedByUser, byUser);
        final snapshot =
            jsonDecode(
                  File(
                    '${root.path}/downloading_tasks.json',
                  ).readAsStringSync(),
                )
                as List;
        expect(snapshot.single['pausedByUser'], byUser);
        owner.didChangeAppLifecycleState(AppLifecycleState.resumed);
        await event('networkAvailable', start);
        expect(first.resumes, 1);
        expect(first.wakes, 0);
        expect(methods('start'), hasLength(1));
      },
    );
  }

  test(
    'early native stop cannot turn a late start ack into a live replacement lease',
    () async {
      final gate = Completer<bool>();
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        if (call.method == 'start' && methods('start').length == 1) {
          return gate.future;
        }
        return call.method == 'start' ? true : null;
      });
      attach();
      first.resume();
      await pumpEventQueue();
      final oldStart = args(methods('start').single);
      await event('stopped', {...oldStart, 'reason': 'foreground_error'});
      expect(first.isPaused, isTrue);
      first.resume();
      gate.complete(true);
      await pumpEventQueue();
      expect(methods('start'), hasLength(2));
      expect(
        args(methods('start').last)['session'],
        isNot(oldStart['session']),
      );
      expect(args(methods('stop').single)['session'], oldStart['session']);
      expect(first.isPaused, isFalse);
    },
  );

  test(
    'refused start is not retried every progress tick or in background',
    () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return call.method == 'start' ? false : null;
      });
      final owner = attach();
      first.resume();
      await pumpEventQueue();
      for (var i = 0; i < 3; i++) {
        first.emit();
        await pumpEventQueue();
      }
      owner.didChangeAppLifecycleState(AppLifecycleState.paused);
      await pumpEventQueue();
      expect(methods('start'), hasLength(1));
      final old = args(methods('start').single)['session'];
      owner.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await pumpEventQueue();
      expect(methods('start'), hasLength(2));
      expect(args(methods('start').last)['session'], isNot(old));
    },
  );

  test(
    'close drains a pending start and late old close leaves new handler intact',
    () async {
      final gate = Completer<bool>();
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        if (call.method == 'start' && methods('start').length == 1) {
          return gate.future;
        }
        return call.method == 'start' ? true : null;
      });
      final old = attach();
      first.resume();
      await pumpEventQueue();
      final oldStart = args(methods('start').single);
      final closing = old.close();
      expect(identical(closing, old.close()), isTrue);
      var closed = false;
      unawaited(closing.then((_) => closed = true));
      attach();
      await pumpEventQueue();
      final currentStart = args(methods('start').last);
      expect(currentStart['owner'], isNot(oldStart['owner']));
      expect(closed, isFalse);
      gate.complete(true);
      await closing;
      expect(args(methods('dispose').single)['owner'], oldStart['owner']);
      await event('stopped', {...oldStart, 'reason': 'system_timeout'});
      expect(first.isPaused, isFalse);
      await event('stopped', {...currentStart, 'reason': 'notification_pause'});
      expect(first.isPaused, isTrue);
      expect(first.listeners, 1);
    },
  );
}

final class _HeldCheckpoint extends IOOverrides {
  _HeldCheckpoint({required this.fail});

  final bool fail;
  final writing = Completer<void>();
  final release = Completer<void>();

  @override
  File createFile(String path) {
    final file = super.createFile(path);
    return path.endsWith('downloading_tasks.json.new') && !writing.isCompleted
        ? _HeldCheckpointFile(file, this)
        : file;
  }
}

class _HeldCheckpointFile extends Fake implements File {
  _HeldCheckpointFile(this.file, this.checkpoint);

  final File file;
  final _HeldCheckpoint checkpoint;

  @override
  Future<File> writeAsString(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) async {
    checkpoint.writing.complete();
    await checkpoint.release.future;
    if (checkpoint.fail) throw FileSystemException('测试队列落盘失败', file.path);
    return file.writeAsString(
      contents,
      mode: mode,
      encoding: encoding,
      flush: flush,
    );
  }

  @override
  Future<File> rename(String newPath) => file.rename(newPath);
}

class _Task extends DownloadTask {
  _Task(this.id);
  @override
  final String id;
  int listeners = 0;
  int resumes = 0;
  int wakes = 0;
  bool paused = true;
  bool failed = false;
  bool waiting = false;
  double amount = 0;
  void emit() => notifyListeners();
  @override
  void addListener(VoidCallback listener) {
    listeners++;
    super.addListener(listener);
  }

  @override
  void removeListener(VoidCallback listener) {
    listeners--;
    super.removeListener(listener);
  }

  @override
  bool get isPaused => paused;
  @override
  bool get isError => failed;
  @override
  bool get isWaitingToRetry => !paused && waiting;
  @override
  void retryNow() {
    if (isWaitingToRetry) wakes++;
  }

  @override
  void resume() {
    paused = false;
    failed = false;
    resumes++;
    emit();
  }

  @override
  void pause() {
    paused = true;
    emit();
  }

  @override
  void cancel() => pause();
  @override
  ComicType get comicType => const ComicType(17);
  @override
  String get title => 'Private comic title';
  @override
  String? get cover => null;
  @override
  String get message => 'Downloading';
  @override
  int get speed => 0;
  @override
  double get progress => amount;
  @override
  Map<String, dynamic> toJson() => {'id': id, 'pausedByUser': isPausedByUser};
  @override
  LocalComic toLocalComic() => LocalComic(
    id: id,
    title: title,
    subtitle: '',
    tags: const [],
    directory: id,
    chapters: null,
    cover: '',
    comicType: comicType,
    downloadedChapters: const [],
    createdAt: DateTime(2026),
  );
}
