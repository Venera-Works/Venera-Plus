import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/features/reader/auto_reading.dart';
import 'package:venera_plus/features/reader/reader.dart';
import 'package:venera_plus/features/reader/reader_page.dart' show ReaderState;
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/res.dart';

class _Source extends Fake implements ComicSource {
  final requests = <(String, String, String, String?)>[];
  final responses = <Completer<Res<bool>>>[];
  int loads = 0;

  @override
  ChapterCommentsLoader get chapterCommentsLoader => (_, _, _, _) async {
    loads++;
    return const Res(<Comment>[], subData: 1);
  };

  @override
  SendChapterCommentFunc get sendChapterCommentFunc => (id, ep, text, reply) {
    requests.add((id, ep, text, reply));
    final result = Completer<Res<bool>>();
    responses.add(result);
    return result.future;
  };
}

// 只提供内嵌评论所需的阅读器祖先，暂停与恢复使用实际控制器。
class _Host extends Reader {
  _Host(this.child, this.controller)
    : super(
        type: ComicType.local,
        cid: 'book',
        name: 'Book',
        chapters: null,
        history: History.fromMap({
          'id': 'book',
          'type': 0,
          'time': 1000,
          'title': 'Book',
          'ep': 1,
          'page': 1,
        }),
        author: '',
        tags: const [],
      );

  final Widget child;
  final AutoReadingController controller;

  @override
  State<Reader> createState() => _HostState();
}

class _HostState extends State<Reader> implements ReaderState {
  @override
  AutoReadingController get autoReading => (widget as _Host).controller;

  @override
  Widget build(BuildContext context) => (widget as _Host).child;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  testWidgets('章节回复保留新草稿、改回原文和失败正文，未编辑时成功清空', (tester) async {
    final source = _Source();
    await tester.pumpWidget(
      MaterialApp(
        home: ChapterCommentsPage(
          comicId: 'book',
          epId: 'ep',
          comicTitle: 'Book',
          chapterTitle: 'One',
          source: source,
          replyComment: Comment.fromJson({
            'id': 'parent',
            'userName': 'User',
            'content': 'Root',
          }),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final input = find.byType(TextField);
    final controller = tester.widget<TextField>(input).controller!;
    for (final edit in ['new', 'undo', 'failure', 'unchanged']) {
      await tester.enterText(input, 'draft');
      await tester.tap(find.byIcon(Icons.send));
      await tester.pump();
      expect(source.requests.last, ('book', 'ep', 'draft', 'parent'));
      if (edit == 'new' || edit == 'undo') {
        await tester.enterText(input, 'next');
      }
      if (edit == 'undo') {
        await tester.enterText(input, 'draft');
      }
      source.responses.last.complete(
        edit == 'failure' ? const Res.error('failed') : const Res(true),
      );
      await tester.pumpAndSettle();
      expect(
        controller.text,
        edit == 'new'
            ? 'next'
            : edit == 'unchanged'
            ? ''
            : 'draft',
      );
    }
    expect(source.loads, 4);
  });

  testWidgets('内嵌评论失焦后等待请求，完成或销毁时释放自动阅读暂停', (tester) async {
    final source = _Source();
    final auto = AutoReadingController(
      settings: () => const AutoReadingSettings(),
      advance: (_) => AutoReadingStep.advanced,
      canAdvance: () => true,
    )..start();
    addTearDown(auto.dispose);
    Widget host(Widget child) =>
        MaterialApp(home: _Host(Scaffold(body: child), auto));
    await tester.pumpWidget(
      host(
        EmbeddedChapterCommentsPage(
          comicId: 'book',
          epId: 'ep',
          comicTitle: 'Book',
          chapterTitle: 'One',
          source: source,
        ),
      ),
    );
    await tester.pump();
    final input = find.byType(TextField);
    Future<void> submit() async {
      await tester.enterText(input, 'draft');
      await tester.pump();
      expect(auto.status, AutoReadingStatus.paused);
      await tester.tap(find.byIcon(Icons.send));
      await tester.pump();
      expect(source.requests.last, ('book', 'ep', 'draft', null));
    }

    await submit();
    await tester.enterText(input, 'next');
    final field = tester.widget<TextField>(input);
    field.focusNode!.unfocus();
    await tester.pump();
    expect(field.focusNode!.hasFocus, isFalse);
    expect(auto.status, AutoReadingStatus.paused);
    source.responses.single.complete(const Res(true));
    await tester.pump();
    await tester.pump();
    expect(field.controller!.text, 'next');
    expect(auto.status, AutoReadingStatus.running);
    expect(source.loads, 2);
    await submit();
    await tester.pumpWidget(host(const SizedBox.shrink()));
    await tester.pump();
    expect(auto.status, AutoReadingStatus.running);
    source.responses.last.complete(const Res(true));
    await tester.pump();
    expect(source.loads, 2);
    expect(tester.takeException(), isNull);
    auto.stop();
  });
}
