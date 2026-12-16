part of 'remote_pdf.dart';

const _pdfCacheBudget = 32 * 1024 * 1024;

// 只在已打开文档的页提示停滞时切换。重切已缓存的窗口，不重新请求首尾索引。
void _switchToRandomAccess((int, int) params) {
  final (id, count) = params;
  final state = _nativePdfs[id]!;
  state.closeDocument();
  state.pending.clear();
  state.requiresFullDownload = false;
  state.randomPageCount = count;
  final windows = Map.of(state.blocks);
  state.blocks.clear();
  state.cachedBytes = 0;
  state.window = 4096;
  for (final entry in windows.entries) {
    state.store(entry.key * _pdfWindow, entry.value);
  }
}

class _SafPdfNeedsFile implements Exception {
  const _SafPdfNeedsFile();
}

Future<T> _withSafCopy<T>(
  _PdfOperation operation,
  Future<T> Function(String) action,
) async {
  operation.throwIfCancelled();
  final directory = await Directory.systemTemp.createTemp('venera-pdf-');
  try {
    final file = File('${directory.path}/original.pdf');
    final output = await file.open(mode: FileMode.write);
    try {
      for (var offset = 0; offset < operation.size; offset += _pdfMaxRead) {
        final length = math.min(_pdfMaxRead, operation.size - offset);
        await output.writeFrom(await operation.readRange(offset, length));
      }
    } finally {
      await output.close();
    }
    operation.throwIfCancelled();
    return await action(file.path);
  } finally {
    await directory.delete(recursive: true);
  }
}
