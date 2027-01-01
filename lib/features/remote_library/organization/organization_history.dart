import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/material.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/message.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';

import 'organization_plan.dart';
import 'organization_session.dart';

/// 本地追加式记录。中断时只把已经收到成功回执的文件标为完成。
class OrganizationLog {
  OrganizationLog(this.library);
  final RemoteLibrary library;
  late final File _file;

  Directory get _directory {
    final key = sha256.convert(
      utf8.encode(
        jsonEncode([library.accountId, library.id, library.sourceKey]),
      ),
    );
    return Directory('${App.dataPath}/organization/$key');
  }

  Future<void> _append(Map<String, Object?> event) async {
    await _file.writeAsString(
      '${jsonEncode(event)}\n',
      mode: FileMode.append,
      flush: true,
    );
  }

  Future<void> begin(
    List<String> roots,
    List<OrganizationChange> changes,
  ) async {
    final dir = await _directory.create(recursive: true);
    final time = DateTime.now().microsecondsSinceEpoch;
    _file = await File('${dir.path}/$time.jsonl').create(exclusive: true);
    await _append({
      'time': time,
      'roots': roots,
      'changes': {
        for (final item in changes) item.destination: item.source?.path,
      },
    });
  }

  Future<void> createdDirectory(String path) => _append({'created': path});
  Future<void> completed(String path) => _append({'completed': path});
  Future<void> interrupted(bool verified, String? intermediate) => _append({
    'state': verified ? 'local' : 'stopped',
    'intermediate': ?intermediate,
  });
  Future<void> finish(Iterable<RemoteEntry> files) => _append({
    'state': 'done',
    'versions': {for (final file in files) file.path: _version(file)},
  });

  static String? _version(RemoteEntry file) =>
      file.organizationVersion ?? file.eTag;

  Future<List<File>> _files() async {
    final dir = _directory;
    if (!await dir.exists()) return [];
    final files = await dir
        .list(followLinks: false)
        .where((item) => item is File && item.path.endsWith('.jsonl'))
        .cast<File>()
        .toList();
    return files..sort((a, b) => b.path.compareTo(a.path));
  }
}

class _Record {
  _Record(
    this.time,
    this.roots,
    this.changes,
    this.done,
    this.state,
    this.intermediate,
    this.versions,
  );
  final DateTime time;
  final List<String> roots;
  final Map<String, String?> changes;
  final Set<String> done;
  final String? state;
  final String? intermediate;
  final Map<String, String?> versions;

  static Future<_Record> read(File file) async {
    final rows = await file.readAsLines();
    final first = jsonDecode(rows.first) as Map;
    final completed = <String>{};
    final versions = <String, String?>{};
    String? status;
    String? intermediate;
    for (final row in rows.skip(1)) {
      final data = jsonDecode(row) as Map;
      if (data['completed'] case final String path) completed.add(path);
      if (data['state'] case final String state) status = state;
      if (data['intermediate'] case final String path) intermediate = path;
      if (data['versions'] case final Map map) {
        versions.addAll(Map<String, String?>.from(map));
      }
    }
    return _Record(
      DateTime.fromMicrosecondsSinceEpoch(first['time'] as int),
      List<String>.from(first['roots'] as List),
      Map<String, String?>.from(first['changes'] as Map),
      completed,
      status,
      intermediate,
      versions,
    );
  }

  bool get reversible =>
      state == 'done' &&
      changes.isNotEmpty &&
      changes.entries.every(
        (e) =>
            e.value != null && versions[e.key] != null && done.contains(e.key),
      );
}

class OrganizationHistoryPage extends StatefulWidget {
  const OrganizationHistoryPage({super.key, required this.library});
  final RemoteLibrary library;

  @override
  State<OrganizationHistoryPage> createState() =>
      _OrganizationHistoryPageState();
}

class _OrganizationHistoryPageState extends State<OrganizationHistoryPage> {
  late Future<List<File>> _files = OrganizationLog(widget.library)._files();
  bool _busy = false;

  Future<void> _reverse(_Record record) async {
    final session = OrganizationSession(widget.library);
    setState(() => _busy = true);
    try {
      final files = await session.scan(
        record.roots,
        cancelToken: CancelToken(),
        onProgress: (_) {},
      );
      final lookup = {for (final file in files) file.path: file};
      final changes = <OrganizationChange>[];
      final caps = await session.capabilities();
      for (final entry in record.changes.entries) {
        final file = lookup[entry.key];
        if (file == null ||
            !caps.move ||
            !session.canMove(file) ||
            OrganizationLog._version(file) != record.versions[entry.key]) {
          throw StateError(
            'Cannot undo. File changed or unavailable: @path'.tlParams({
              'path': entry.key,
            }),
          );
        }
        changes.add(
          OrganizationChange(
            groupId: 'undo',
            source: file,
            destination: entry.value!,
          ),
        );
      }
      final preview = await session.preview(changes);
      if (!mounted) return;
      var confirmed = false;
      await showConfirmDialog(
        context: context,
        title: 'Undo file moves?'.tl,
        content:
            '$preview\n\n${'Only files with matching versions will be moved back. Empty folders are kept.'.tl}',
        confirmText: 'Undo',
        onConfirm: () => confirmed = true,
      );
      if (!confirmed || !mounted) return;
      final message = await session.execute(changes, onProgress: (_) {});
      if (mounted) context.showMessage(message: message);
    } catch (error) {
      final message = switch (error) {
        StateError() => error.message,
        FormatException() => error.message,
        _ => 'Unable to complete the operation. Please try again.'.tl,
      };
      if (mounted) context.showMessage(message: message);
    } finally {
      session.dispose();
      if (mounted) {
        setState(() {
          _busy = false;
          _files = OrganizationLog(widget.library)._files();
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy,
    child: Scaffold(
      appBar: Appbar(title: Text('Organization history'.tl)),
      body: SafeArea(
        child: FutureBuilder<List<File>>(
          future: _files,
          builder: (context, snapshot) {
            if (snapshot.hasError) {
              return Center(
                child: Text('Could not read organization history.'.tl),
              );
            }
            if (_busy || !snapshot.hasData) {
              return const Center(child: CircularProgressIndicator());
            }
            final files = snapshot.data!;
            if (files.isEmpty) {
              return Center(child: Text('No organization history yet.'.tl));
            }
            return ListView.builder(
              itemCount: files.length,
              itemBuilder: (context, index) => _HistoryItem(
                key: ValueKey(files[index].path),
                file: files[index],
                onUndo: _reverse,
              ),
            );
          },
        ),
      ),
    ),
  );
}

class _HistoryItem extends StatefulWidget {
  const _HistoryItem({super.key, required this.file, required this.onUndo});
  final File file;
  final ValueChanged<_Record> onUndo;
  @override
  State<_HistoryItem> createState() => _HistoryItemState();
}

class _HistoryItemState extends State<_HistoryItem> {
  late final _record = _Record.read(widget.file);
  @override
  Widget build(BuildContext context) => FutureBuilder<_Record>(
    future: _record,
    builder: (context, snapshot) {
      if (snapshot.hasError) {
        return ListTile(title: Text('Could not read organization history.'.tl));
      }
      final record = snapshot.data;
      if (record == null) return const LinearProgressIndicator();
      final state = switch (record.state) {
        'done' => 'Verified'.tl,
        'local' => 'Check local records'.tl,
        _ => 'Interrupted. Check the remote files.'.tl,
      };
      return ExpansionTile(
        title: Text(record.time.toString().split('.').first),
        subtitle: Text(
          '$state · ${record.done.length}/${record.changes.length}',
        ),
        children: [
          if (record.intermediate case final location?)
            ListTile(
              leading: const Icon(Icons.warning_amber_outlined),
              title: SelectableText(
                'Check this intermediate path: @path'.tlParams({
                  'path': location,
                }),
              ),
            ),
          if (record.reversible)
            TextButton.icon(
              onPressed: () => widget.onUndo(record),
              icon: const Icon(Icons.undo),
              label: Text('Undo file moves'.tl),
            ),
          for (final change in record.changes.entries)
            ListTile(
              leading: Icon(
                record.done.contains(change.key)
                    ? Icons.check_circle_outline
                    : Icons.help_outline,
              ),
              title: Text(change.key),
              subtitle: Text(change.value ?? 'Create metadata'.tl),
            ),
        ],
      );
    },
  );
}
