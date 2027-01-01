import 'dart:async';
import 'dart:io';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/network/remote_storage/android_network_readiness.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';

const _account = StorageAccount(
  id: 'demo',
  backend: StorageBackend.openlist,
  driver: '115 Open',
  name: 'Drive',
  authorization: {'access_token': 'access', 'refresh_token': 'refresh'},
);

class _Rpc implements OpenListRpcClient {
  final calls = <String>[];
  bool rateLimited = false;
  @override
  Future<Map<String, dynamic>> invoke(
    String method,
    Map<String, dynamic> request,
  ) async {
    calls.add(method);
    if (rateLimited && method == 'list') {
      return {
        'error': {'code': 'rate_limited', 'message': 'rate limited'},
      };
    }
    return {
      'data': {
        'ready': true,
        if (method == 'accounts')
          'accounts': [
            {'id': _account.id, 'addition': _account.authorization},
          ],
        if (method == 'list') 'entries': [],
      },
    };
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('test/115-network');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final offline = throwsA(
    isA<RemoteStorageException>().having(
      (e) => e.code,
      'code',
      'network_unavailable',
    ),
  );
  late String signal;
  late int stable, polls;
  late Directory tmp;
  setUp(() {
    tmp = Directory.systemTemp.createTempSync('venera-network-');
    App.dataPath = tmp.path;
    appdata.settings.replaceAll({});
    final previous = appdata.implicitData;
    appdata.implicitData = {};
    addTearDown(() => appdata.implicitData = previous);
    signal = 'offline';
    stable = 5000;
    polls = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'networkState');
      expect(call.arguments, isNull);
      polls++;
      return {'signal': signal, 'stableMs': stable};
    });
  });
  tearDown(() async {
    messenger.setMockMethodCallHandler(channel, null);
    await tmp.delete(recursive: true);
  });

  test('local signals require stability and a usable fallback route', () async {
    final gate = AndroidNetworkReadiness(channel: channel);
    for (final status in ['portal', 'offline', 'suspended', 'unverified']) {
      signal = status;
      await expectLater(gate.checkNow(), offline);
    }
    signal = 'validated';
    stable = 349;
    await expectLater(gate.checkNow(), offline);
    stable++;
    await gate.checkNow();
    signal = 'routed';
    stable = 2499;
    await expectLater(gate.checkNow(), offline);
    stable++;
    await gate.checkNow();
  });
  test('系统无法判断网络状态时沿用原有请求逻辑', () async {
    final gate = AndroidNetworkReadiness(channel: channel);
    for (final status in ['unknown', 'unexpected']) {
      signal = status;
      await gate.wait();
      await gate.checkNow();
    }
    messenger.setMockMethodCallHandler(channel, (_) async {
      throw PlatformException(code: 'unavailable');
    });
    await gate.wait();
    messenger.setMockMethodCallHandler(channel, null);
    await gate.checkNow();
  });

  test('a wake burst shares one bounded check then samples again', () async {
    final gate = AndroidNetworkReadiness(
      channel: channel,
      budget: const Duration(seconds: 1),
    );
    final first = gate.wait();
    expect(gate.wait(), same(first));
    await pumpEventQueue();
    expect(polls, 1);
    signal = 'validated';
    await first;
    expect(polls, 2);
    signal = 'portal';
    await expectLater(gate.checkNow(), offline);
  });
  test(
    'offline 115 does not dispatch, invalidate or replay a listing',
    () async {
      final gate = AndroidNetworkReadiness(
        channel: channel,
        budget: const Duration(milliseconds: 50),
      );
      final storage = RemoteStorageAccounts(networkReadiness: gate);
      addTearDown(storage.dispose);
      appdata.settings[remoteStorageAccountsSetting] = [_account.toJson()];
      final rpc = _Rpc();
      storage.configureOpenList(rpc, dataDir: tmp.path);
      await storage.ensureInitialized();
      expect(rpc.calls, contains('accounts'));
      expect(polls, 0);
      final store = storage.storeFor(_account.id);
      addTearDown(() => storage.release(store));
      await expectLater(store.list('/'), offline);
      expect(rpc.calls, isNot(contains('list')));
      expect(rpc.calls, isNot(contains('saveAccount')));
      expect(storage.account(_account.id)!.authUnconfirmed, isFalse);
      signal = 'validated';
      await storage
          .readSchedulerFor(_account)
          .run(() => store.list('/'))
          .timeout(const Duration(seconds: 2));
      expect(rpc.calls.where((m) => m == 'list'), hasLength(1));
    },
  );
  test('offline mount stays pending without invoking saveAccount', () async {
    final gate = AndroidNetworkReadiness(
      channel: channel,
      budget: const Duration(milliseconds: 50),
    );
    final storage = RemoteStorageAccounts(networkReadiness: gate);
    addTearDown(storage.dispose);
    final rpc = _Rpc();
    storage.configureOpenList(rpc, dataDir: tmp.path);
    final saved = await storage.save(_account.copyWith(id: ''));
    expect(polls, greaterThan(0));
    expect(saved.status, StorageAuthorizationStatus.unknown);
    expect(saved.authUnconfirmed, isFalse);
    expect(rpc.calls, isNot(contains('saveAccount')));
    expect(rpc.calls, isNot(contains('list')));
  });

  test('other drivers do not wait on Android 115 connectivity', () async {
    final storage = RemoteStorageAccounts(
      networkReadiness: AndroidNetworkReadiness(channel: channel),
    );
    addTearDown(storage.dispose);
    const other = StorageAccount(
      id: 'other',
      name: 'Other',
      backend: StorageBackend.openlist,
      driver: 'GoogleDrive',
      authorization: {},
    );
    await storage.readSchedulerFor(other).run(() async {});
    expect(polls, 0);
  });

  test('a direct 115 RPC records only the first cooldown step', () async {
    signal = 'validated';
    final storage = RemoteStorageAccounts(
      networkReadiness: AndroidNetworkReadiness(channel: channel),
    );
    addTearDown(storage.dispose);
    appdata.settings[remoteStorageAccountsSetting] = [_account.toJson()];
    final rpc = _Rpc()..rateLimited = true;
    storage.configureOpenList(rpc, dataDir: tmp.path);
    await storage.ensureInitialized();
    final store = storage.storeFor(_account.id);
    addTearDown(() => storage.release(store));
    await expectLater(
      store.list('/'),
      throwsA(
        isA<RemoteStorageException>().having(
          (e) => e.isRateLimited,
          'rate limited',
          true,
        ),
      ),
    );
    final deadline = storage.readSchedulerFor(_account).cooldownUntil!;
    expect(
      deadline.difference(DateTime.now()).inSeconds,
      inInclusiveRange(55, 60),
    );
    expect(rpc.calls.where((m) => m == 'list'), hasLength(1));
  });

  test(
    'replacing the OpenList session while offline discards the pending operation',
    () async {
      final checking = Completer<void>();
      final network = Completer<void>();
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (!checking.isCompleted) checking.complete();
        await network.future;
        return {'signal': 'validated', 'stableMs': 400};
      });
      final storage = RemoteStorageAccounts(
        networkReadiness: AndroidNetworkReadiness(channel: channel),
      );
      addTearDown(storage.dispose);
      appdata.settings[remoteStorageAccountsSetting] = [_account.toJson()];
      final old = _Rpc(), replacement = _Rpc();
      storage.configureOpenList(old, dataDir: tmp.path);
      await storage.ensureInitialized();
      final store = storage.storeFor(_account.id);
      addTearDown(() => storage.release(store));
      final result = expectLater(
        store.list('/'),
        throwsA(
          isA<RemoteStorageException>().having(
            (e) => e.code,
            'code',
            'cancelled',
          ),
        ),
      );
      await checking.future.timeout(const Duration(seconds: 2));
      storage.configureOpenList(replacement, dataDir: tmp.path);
      network.complete();
      await result;
      expect(old.calls, isNot(contains('list')));
      expect(replacement.calls, isEmpty);
    },
  );

  for (final transfer in [true, false]) {
    test(
      'cancel during admission cannot send late RPC transfer=$transfer',
      () async {
        final rpc = _Rpc();
        final gate = Completer<void>();
        final started = Completer<void>();
        final store = OpenListFileStore(
          _account,
          rpc,
          dispatch: (send) async {
            started.complete();
            await gate.future;
            return send();
          },
        );
        final result = expectLater(
          transfer ? store.download('/a', 'a') : store.list('/'),
          throwsA(
            isA<RemoteStorageException>().having(
              (e) => e.code,
              'code',
              'cancelled',
            ),
          ),
        );
        await started.future;
        await store.cancelAll();
        await result.timeout(const Duration(seconds: 1));
        gate.complete();
        await pumpEventQueue();
        expect(rpc.calls, isEmpty);
      },
    );
  }
  test(
    'recovery selects foreground first and does not collapse 500/800 ms intervals',
    () {
      fakeAsync((clock) {
        final wake = Completer<void>();
        final scheduler = RemoteReadScheduler(
          maxConcurrent: 2,
          minInterval: const Duration(milliseconds: 500),
          backgroundMinInterval: const Duration(milliseconds: 800),
          now: () => DateTime(2026).add(clock.elapsed),
          beforeDispatch: () => wake.future,
        );
        final events = <(String, int)>[];
        void queue(String label, RemoteReadPriority priority) {
          scheduler.run(() async {
            expect(scheduler.isExecuting, isTrue);
            events.add((label, clock.elapsed.inMilliseconds));
          }, context: RemoteReadContext(priority: priority));
        }

        queue('a', RemoteReadPriority.background);
        queue('b', RemoteReadPriority.background);
        clock.elapse(const Duration(seconds: 1));
        queue('c', RemoteReadPriority.foreground);
        wake.complete();
        clock.flushMicrotasks();
        expect(events, [('c', 1000)]);
        clock.elapse(const Duration(milliseconds: 1300));
        expect(events, [('c', 1000), ('a', 1500), ('b', 2300)]);
      });
    },
  );
}
