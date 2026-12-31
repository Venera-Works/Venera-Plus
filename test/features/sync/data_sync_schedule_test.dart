import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/features/sync/sync.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/file_system.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/res.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';

const config = ['https://example.com/dav/VeneraNext', 'user', 'password'];

void main() {
  void scheduleTest(
    String name,
    Future<void> Function(_ScheduleClock, _Calls) body,
  ) {
    test(name, () async {
      final clock = _ScheduleClock();
      final directory = Directory.systemTemp.createTempSync('sync-schedule-');
      final previousSettings = Map<String, dynamic>.from(
        appdata.toJson()['settings'],
      );
      final previousImplicit = Map<String, dynamic>.from(appdata.implicitData);
      DataSync.resetForTesting();
      DataSync.debugDisableWindowCloseHandler = true;
      DataSync.debugNow = clock.now;
      App.dataPath = directory.path;
      Log.isMuted = true;
      appdata.settings['webdav'] = config;
      appdata.implicitData.clear();
      appdata.implicitData.addAll({
        'webdavSyncMode': 'scheduled',
        'webdavSyncLastAttempt': clock.now().millisecondsSinceEpoch,
      });
      final calls = _Calls();
      calls.install();
      try {
        await runZoned(
          () => body(clock, calls),
          zoneSpecification: ZoneSpecification(
            createTimer: (self, parent, zone, duration, callback) {
              if (duration == Duration.zero) {
                return parent.createTimer(zone, duration, callback);
              }
              return clock.createTimer(duration, zone.bindCallback(callback));
            },
          ),
        );
      } finally {
        DataSync.resetForTesting();
        try {
          await appdata.saveData(false);
        } catch (_) {}
        if (directory.existsSync()) {
          directory.deleteSync(recursive: true);
        }
        appdata.implicitData.clear();
        appdata.implicitData.addAll(previousImplicit);
        previousSettings.forEach((key, value) => appdata.settings[key] = value);
        Log.clear();
        Log.isMuted = false;
      }
    });
  }

  scheduleTest('legacy preference migration and invalid interval fallback', (
    clock,
    calls,
  ) async {
    appdata.implicitData.remove('webdavSyncMode');
    expect(DataSync.mode, DataSyncMode.manual);
    appdata.implicitData['webdavAutoSync'] = true;
    expect(DataSync.mode, DataSyncMode.realtime);
    appdata.implicitData['webdavSyncMode'] = 'scheduled';
    expect(DataSync.mode, DataSyncMode.scheduled);
    appdata.implicitData['webdavSyncIntervalMinutes'] = -1;
    expect(DataSync.intervalMinutes, 30);
    appdata.implicitData['webdavSyncIntervalMinutes'] = 60;
    expect(DataSync.intervalMinutes, 60);
  });

  scheduleTest('编辑已有调度只对实际修改排队，并按新间隔上传', (clock, calls) async {
    final sync = DataSync();
    Future<Res<bool>> save(int minutes) => sync.configure(
      config: config,
      excludedFields: '',
      syncMode: DataSyncMode.scheduled,
      minutes: minutes,
    );
    expect((await save(30)).data, isTrue);
    expect(sync.hasPendingChanges, isFalse);
    expect((await save(15)).data, isTrue);
    expect(sync.hasPendingChanges, isTrue);
    expect(appdata.exportSyncSettings()['webdavSyncIntervalMinutes'], 15);
    await clock.elapse(const Duration(minutes: 14));
    expect(calls.uploads, 0);
    await clock.elapse(const Duration(minutes: 1));
    expect(calls.uploads, 1);
    expect(sync.hasPendingChanges, isFalse);
    expect((await save(15)).data, isTrue);
    expect(sync.hasPendingChanges, isFalse);
    expect(calls.downloads, 0);
  });

  scheduleTest('cloud location keeps the selected automatic mode', (
    clock,
    calls,
  ) async {
    appdata.settings['remoteStorageAccounts'] = [
      const StorageAccount(
        id: 'cloud',
        backend: StorageBackend.openlist,
        driver: 'BaiduNetdisk',
        name: 'Cloud',
        authorization: {},
      ).toJson(),
    ];
    final result = await DataSync().configure(
      config: const [],
      remoteLocation: const RemoteLocation(
        accountId: 'cloud',
        directory: '/sync/',
      ),
      excludedFields: '',
      syncMode: DataSyncMode.scheduled,
      minutes: 30,
      initialUpload: true,
    );
    expect(result.success, isTrue);
    expect(DataSync.mode, DataSyncMode.scheduled);
    expect(DataSync().hasConfiguration, isTrue);
  });

  scheduleTest(
    'changes are batched until due; idle intervals only check downloads',
    (clock, calls) async {
      final sync = DataSync();
      for (var i = 0; i < 10; i++) {
        sync.onDataChanged();
      }
      await clock.elapse(const Duration(minutes: 29));
      sync.checkForAutomaticSync(); // Resume cannot bypass the interval.
      expect(calls.uploads, 0);
      expect(calls.downloads, 0);
      await clock.elapse(const Duration(minutes: 1));
      expect(calls.uploads, 1);
      expect(calls.downloads, 0);
      expect(sync.hasPendingChanges, isFalse);
      await clock.elapse(const Duration(minutes: 30));
      expect(calls.uploads, 1);
      expect(calls.downloads, 1);
    },
  );

  scheduleTest('pending changes and deadline survive restart', (
    clock,
    calls,
  ) async {
    DataSync().onDataChanged();
    await appdata.saveData(false);
    final saved =
        jsonDecode(File('${App.dataPath}/implicitData.json').readAsStringSync())
            as Map;
    expect(saved['webdavSyncPending'], isTrue);
    DataSync.resetForTesting();
    await clock.elapse(const Duration(minutes: 10));
    DataSync.debugDisableWindowCloseHandler = true;
    DataSync.debugNow = clock.now;
    calls.install();
    appdata.implicitData.clear();
    appdata.implicitData.addAll(Map<String, dynamic>.from(saved));
    DataSync();
    expect(calls.uploads, 0);
    DataSync.resetForTesting();
    await clock.elapse(const Duration(minutes: 25));
    DataSync.debugDisableWindowCloseHandler = true;
    DataSync.debugNow = clock.now;
    calls.install();
    DataSync();
    await clock.elapse();
    expect(calls.uploads, 1);
    expect(calls.downloads, 0);
  });

  scheduleTest('failed attempt keeps pending edits and waits before retry', (
    clock,
    calls,
  ) async {
    DataSync.debugUploadOverride = () async {
      calls.uploads++;
      return const Res.error('offline');
    };
    final sync = DataSync()..onDataChanged();
    await clock.elapse(const Duration(minutes: 30));
    expect(sync.lastError, 'offline');
    expect(sync.hasPendingChanges, isTrue);
    sync.checkForAutomaticSync();
    await clock.elapse(const Duration(minutes: 29));
    expect(calls.uploads, 1);
    calls.install();
    await clock.elapse(const Duration(minutes: 1));
    expect(calls.uploads, 2);
    expect(sync.hasPendingChanges, isFalse);
  });

  scheduleTest(
    'edits during upload remain pending without an immediate second upload',
    (clock, calls) async {
      final upload = Completer<Res<bool>>();
      DataSync.debugUploadOverride = () {
        calls.uploads++;
        return upload.future;
      };
      final sync = DataSync()..onDataChanged();
      await clock.elapse(const Duration(minutes: 30));
      sync.onDataChanged();
      sync.checkForAutomaticSync();
      upload.complete(const Res(true));
      await clock.elapse();
      expect(sync.hasPendingChanges, isTrue);
      expect(calls.uploads, 1);
      calls.install();
      await clock.elapse(const Duration(minutes: 30));
      expect(calls.uploads, 2);
      expect(sync.hasPendingChanges, isFalse);
    },
  );

  scheduleTest(
    'an edit during a network check stays pending until the next interval',
    (clock, calls) async {
      final sync = DataSync();
      DataSync.debugDownloadOverride = () async {
        calls.downloads++;
        sync.onDataChanged();
        return const Res(true);
      };
      await clock.elapse(const Duration(minutes: 30));
      expect(calls.downloads, 1);
      expect(sync.hasPendingChanges, isTrue);
      expect(calls.uploads, 0);
      await clock.elapse(const Duration(minutes: 30));
      expect(calls.uploads, 1);
      expect(sync.hasPendingChanges, isFalse);
    },
  );

  scheduleTest('download without a newer snapshot keeps local edits pending', (
    clock,
    calls,
  ) async {
    final sync = DataSync()..onDataChanged();
    await sync.downloadData();
    expect(calls.downloads, 1);
    expect(sync.hasPendingChanges, isTrue);
    await clock.elapse(const Duration(minutes: 30));
    expect(calls.uploads, 1);
    expect(sync.hasPendingChanges, isFalse);
  });

  scheduleTest(
    'manual sync works immediately and postpones the next scheduled check',
    (clock, calls) async {
      final sync = DataSync()..onDataChanged();
      await clock.elapse(const Duration(minutes: 20));
      await sync.uploadData();
      await clock.elapse(const Duration(minutes: 10));
      sync.checkForAutomaticSync();
      expect(calls.uploads, 1);
      expect(calls.downloads, 0);
      await clock.elapse(const Duration(minutes: 20));
      expect(calls.downloads, 1);
    },
  );

  scheduleTest('手动模式立即上传，实时模式合并五秒内的修改', (clock, calls) async {
    appdata.implicitData['webdavSyncMode'] = 'manual';
    final sync = DataSync()..onDataChanged();
    sync.checkForAutomaticSync();
    await clock.elapse(const Duration(hours: 2));
    expect(calls.uploads + calls.downloads, 0);
    expect(sync.statusSnapshot.shouldShow, isTrue);
    await sync.uploadData();
    expect(calls.uploads, 1);
    appdata.implicitData['webdavSyncMode'] = 'realtime';
    sync.onDataChanged();
    await clock.elapse(const Duration(seconds: 4));
    expect(calls.uploads, 1);
    await clock.elapse(const Duration(seconds: 1));
    expect(calls.uploads, 2);
  });

  scheduleTest(
    'configuration rollback retains endpoint, mode, fields and schedule',
    (clock, calls) async {
      final sync = DataSync()..onDataChanged();
      appdata.settings['disableSyncFields'] = 'readerMode';
      final previous = Map<String, dynamic>.from(appdata.implicitData);
      DataSync.debugUploadOverride = () async => const Res.error('denied');
      final result = await sync.configure(
        config: ['https://example.com/new', 'new-user', 'new-password'],
        excludedFields: 'language',
        syncMode: DataSyncMode.realtime,
        minutes: 60,
        initialUpload: true,
      );
      expect(result.error, isTrue);
      expect(appdata.settings['webdav'], config);
      expect(appdata.settings['disableSyncFields'], 'readerMode');
      expect(appdata.implicitData, previous);
      calls.install();
      await clock.elapse(const Duration(minutes: 30));
      expect(calls.uploads, 1);
    },
  );

  scheduleTest(
    'saving manual mode cancels timer, and changing interval reschedules it',
    (clock, calls) async {
      final sync = DataSync();
      await sync.configure(
        config: config,
        excludedFields: '',
        syncMode: DataSyncMode.manual,
        minutes: 15,
        initialUpload: true,
      );
      sync.onDataChanged();
      await clock.elapse(const Duration(hours: 1));
      expect(calls.uploads + calls.downloads, 0);
      await sync.configure(
        config: config,
        excludedFields: '',
        syncMode: DataSyncMode.scheduled,
        minutes: 15,
        initialUpload: true,
      );
      sync.checkForAutomaticSync();
      expect(calls.uploads, 1);
      await clock.elapse(const Duration(minutes: 14));
      expect(calls.downloads, 0);
      await clock.elapse(const Duration(minutes: 1));
      expect(calls.downloads, 1);
      await sync.configure(
        config: [],
        excludedFields: '',
        syncMode: DataSyncMode.scheduled,
        minutes: 15,
        initialUpload: true,
      );
      await clock.elapse(const Duration(hours: 1));
      expect(sync.isEnabled, isFalse);
      expect(calls.downloads, 1);
    },
  );

  scheduleTest('future timestamp recovers and dispose cancels automatic work', (
    clock,
    calls,
  ) async {
    appdata.implicitData['webdavSyncLastAttempt'] = clock
        .now()
        .add(const Duration(days: 1))
        .millisecondsSinceEpoch;
    final sync = DataSync();
    await clock.elapse();
    expect(calls.downloads, 1);
    sync.dispose();
    DataSync.instance = null;
    await clock.elapse(const Duration(hours: 2));
    expect(calls.downloads, 1);
  });

  scheduleTest(
    'configure in realtime triggers upload if data changed during initial upload',
    (clock, calls) async {
      final uploadCompleter = Completer<Res<bool>>();
      DataSync.debugUploadOverride = () {
        calls.uploads++;
        return uploadCompleter.future;
      };
      final sync = DataSync();
      final configureFuture = sync.configure(
        config: config,
        excludedFields: '',
        syncMode: DataSyncMode.realtime,
        minutes: 30,
        initialUpload: true,
      );
      await pumpEventQueue();
      expect(calls.uploads, 1);
      sync.onDataChanged();
      expect(sync.hasPendingChanges, isTrue);

      calls.install();
      uploadCompleter.complete(const Res(true));
      final result = await configureFuture;
      expect(result.success, isTrue);
      await clock.elapse(const Duration(seconds: 5));
      expect(calls.uploads, 2);
      expect(sync.hasPendingChanges, isFalse);
    },
  );

  scheduleTest(
    'configure rollback in realtime triggers upload if data changed during failed initial upload',
    (clock, calls) async {
      appdata.implicitData['webdavSyncMode'] = 'realtime';
      final sync = DataSync();

      var callCount = 0;
      final uploadCompleter = Completer<Res<bool>>();
      DataSync.debugUploadOverride = () {
        callCount++;
        calls.uploads++;
        if (callCount == 1) {
          return uploadCompleter.future;
        }
        return Future.value(const Res(true));
      };

      final configureFuture = sync.configure(
        config: ['https://example.com/new', 'user2', 'pass2'],
        excludedFields: '',
        syncMode: DataSyncMode.realtime,
        minutes: 30,
        initialUpload: true,
      );
      await pumpEventQueue();
      expect(calls.uploads, 1);

      sync.onDataChanged();

      uploadCompleter.complete(const Res.error('network failure'));
      final result = await configureFuture;
      expect(result.error, isTrue);
      await clock.elapse(const Duration(seconds: 5));
      expect(calls.uploads, 2);
      expect(sync.hasPendingChanges, isFalse);
    },
  );

  scheduleTest('阅读空闲三十秒后上传，下一次阅读上传距离上次至少两分钟', (clock, calls) async {
    appdata.implicitData['webdavSyncMode'] = 'realtime';
    final sync = DataSync();
    await clock.elapse();
    sync.onReadingChanged();
    expect(sync.hasPendingChanges, isTrue);
    await clock.elapse(const Duration(seconds: 29));
    expect(calls.uploads, 0);
    await clock.elapse(const Duration(seconds: 1));
    expect(calls.uploads, 1);
    sync.onReadingChanged();
    await clock.elapse(const Duration(seconds: 119));
    expect(calls.uploads, 1);
    await clock.elapse(const Duration(seconds: 1));
    expect(calls.uploads, 2);
    expect(sync.hasPendingChanges, isFalse);
  });

  scheduleTest('每四秒翻页持续四分钟，只在每两分钟结束时合并上传', (clock, calls) async {
    appdata.implicitData['webdavSyncMode'] = 'realtime';
    final sync = DataSync();
    await clock.elapse();
    for (var i = 1; i <= 60; i++) {
      sync.onReadingChanged();
      await clock.elapse(const Duration(seconds: 4));
      expect(calls.uploads, i ~/ 30, reason: '第 $i 次翻页');
    }
    expect(sync.hasPendingChanges, isFalse);
  });

  scheduleTest('翻页不推迟收藏上传，退出和后台重复触发只提交一次最新进度', (clock, calls) async {
    appdata.implicitData['webdavSyncMode'] = 'realtime';
    final sync = DataSync();
    await clock.elapse();
    sync.onReadingChanged();
    await clock.elapse(const Duration(seconds: 10));
    sync.onDataChanged();
    await clock.elapse(const Duration(seconds: 4));
    sync.onReadingChanged();
    expect(calls.uploads, 0);
    await clock.elapse(const Duration(seconds: 1));
    expect(calls.uploads, 1);
    sync.onReadingChanged();
    await Future.wait([sync.flushRealtimeUpload(), sync.flushRealtimeUpload()]);
    await clock.elapse(const Duration(minutes: 3));
    expect(calls.uploads, 2);
    expect(sync.hasPendingChanges, isFalse);
  });

  scheduleTest('退出或切后台不绕过手动、定时模式和自动暂停', (clock, calls) async {
    final sync = DataSync();
    await clock.elapse();
    for (final mode in ['manual', 'scheduled', 'realtime']) {
      appdata.implicitData['webdavSyncMode'] = mode;
      if (mode == 'realtime') {
        appdata.implicitData['webdavAuthorizationPaused'] = true;
      }
      sync.onReadingChanged();
      await sync.flushRealtimeUpload();
      expect(calls.uploads, 0);
      expect(sync.hasPendingChanges, isTrue);
    }
  });

  scheduleTest('关闭窗口时等待在途上传，并只补传一次最后的阅读修改', (clock, calls) async {
    appdata.implicitData['webdavSyncMode'] = 'realtime';
    final sync = DataSync();
    await clock.elapse();
    final first = Completer<Res<bool>>();
    final last = Completer<Res<bool>>();
    DataSync.debugUploadOverride = () =>
        ++calls.uploads == 1 ? first.future : last.future;
    sync.onReadingChanged();
    await clock.elapse(const Duration(seconds: 30));
    expect(calls.uploads, 1);
    sync.onReadingChanged();
    sync.onReadingChanged();
    var exited = false;
    final closing = sync.waitForUploadBeforeExit().then((_) => exited = true);
    first.complete(const Res(true));
    await clock.elapse();
    expect(calls.uploads, 2);
    expect(exited, isFalse);
    last.complete(const Res(true));
    await closing;
    await clock.elapse(const Duration(minutes: 3));
    expect(exited, isTrue);
    expect(calls.uploads, 2);
    expect(sync.hasPendingChanges, isFalse);
  });

  scheduleTest('持续修改最多等待三十秒再上传', (clock, calls) async {
    appdata.implicitData['webdavSyncMode'] = 'realtime';
    final sync = DataSync();
    await clock.elapse();
    calls.downloads = 0;
    for (var i = 0; i < 15; i++) {
      sync.onDataChanged();
      await clock.elapse(const Duration(seconds: 2));
      expect(calls.uploads, i == 14 ? 1 : 0);
    }
    expect(sync.hasPendingChanges, isFalse);
  });

  scheduleTest('退出前立即上传尚在合并等待的修改', (clock, calls) async {
    appdata.implicitData['webdavSyncMode'] = 'realtime';
    final sync = DataSync();
    await clock.elapse();
    sync.onDataChanged();
    expect(calls.uploads, 0);
    await sync.debugWaitForUploadBeforeClose();
    expect(calls.uploads, 1);
    expect(sync.hasPendingChanges, isFalse);
    await clock.elapse(const Duration(seconds: 30));
    expect(calls.uploads, 1);
  });

  scheduleTest('上传中积累的修改在结束后合并上传', (clock, calls) async {
    appdata.implicitData['webdavSyncMode'] = 'realtime';
    final sync = DataSync();
    await clock.elapse();
    final gate = Completer<Res<bool>>();
    DataSync.debugUploadOverride = () {
      calls.uploads++;
      return gate.future;
    };
    final upload = sync.uploadData();
    for (var i = 0; i < 5; i++) {
      sync.onDataChanged();
    }
    calls.install();
    gate.complete(const Res(true));
    await upload;
    expect(calls.uploads, 1);
    expect(sync.hasPendingChanges, isTrue);
    await clock.elapse(const Duration(seconds: 5));
    expect(calls.uploads, 2);
    expect(sync.hasPendingChanges, isFalse);
  });

  scheduleTest('失败后再次修改重新合并等待，不沿用已过期的上传期限', (clock, calls) async {
    appdata.implicitData['webdavSyncMode'] = 'realtime';
    final sync = DataSync();
    await clock.elapse();
    final gate = Completer<Res<bool>>();
    DataSync.debugUploadOverride = () {
      calls.uploads++;
      return gate.future;
    };
    final upload = sync.uploadData();
    sync.onDataChanged();
    await clock.elapse(const Duration(seconds: 31));
    gate.complete(const Res.error('network failure'));
    await upload;
    calls.install();
    sync.onDataChanged();
    await clock.elapse(const Duration(seconds: 4));
    expect(calls.uploads, 1);
    expect(sync.hasPendingChanges, isTrue);
    await clock.elapse(const Duration(seconds: 1));
    expect(calls.uploads, 2);
    expect(sync.hasPendingChanges, isFalse);
  });

  scheduleTest(
    'storage save failure during configure and rollback releases configuring flag',
    (clock, calls) async {
      final sync = DataSync();
      final appDataFile = FilePath.join(App.dataPath, 'appdata.json');
      final blockingDir = Directory(appDataFile)..createSync();

      final result = await sync.configure(
        config: config,
        excludedFields: '',
        syncMode: DataSyncMode.manual,
        minutes: 30,
        initialUpload: true,
      );
      expect(result.error, isTrue);

      blockingDir.deleteSync();

      final retryResult = await sync.configure(
        config: config,
        excludedFields: '',
        syncMode: DataSyncMode.manual,
        minutes: 30,
        initialUpload: true,
      );
      expect(retryResult.error, isFalse);
    },
  );
}

class _ScheduleClock {
  DateTime current = DateTime(2026, 9, 27);
  final timers = <_ScheduledTimer>[];
  DateTime now() => current;

  Timer createTimer(Duration duration, void Function() callback) {
    final timer = _ScheduledTimer(current.add(duration), callback);
    timers.add(timer);
    return timer;
  }

  Future<void> elapse([Duration duration = Duration.zero]) async {
    current = current.add(duration);
    for (final timer in timers.toList()) {
      if (timer.isActive && !timer.due.isAfter(current)) timer.fire();
    }
    await pumpEventQueue();
  }
}

class _ScheduledTimer implements Timer {
  _ScheduledTimer(this.due, this.callback);
  final DateTime due;
  final void Function() callback;
  @override
  bool isActive = true;
  @override
  int tick = 0;
  @override
  void cancel() => isActive = false;
  void fire() {
    isActive = false;
    tick++;
    callback();
  }
}

class _Calls {
  int uploads = 0;
  int downloads = 0;
  void install() {
    DataSync.debugUploadOverride = () async {
      uploads++;
      return const Res(true);
    };
    DataSync.debugDownloadOverride = () async {
      downloads++;
      return const Res(true);
    };
  }
}
