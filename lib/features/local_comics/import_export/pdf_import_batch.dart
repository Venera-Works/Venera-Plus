import 'package:venera_plus/foundation/file_interaction.dart';
import 'package:venera_plus/foundation/log.dart';

import 'document_import.dart';

enum PdfImportStatus { imported, skipped, failed, cancelled }

enum PdfImportSkipReason { duplicateFile, duplicateTitle, unsupportedFileType }

class PdfImportResult {
  const PdfImportResult({
    required this.name,
    required this.status,
    this.skipReason,
    this.error,
  });

  final String name;
  final PdfImportStatus status;
  final PdfImportSkipReason? skipReason;
  final Object? error;
}

class PdfImportBatchResult {
  PdfImportBatchResult(List<PdfImportResult> items)
    : items = List.unmodifiable(items);

  final List<PdfImportResult> items;

  int count(PdfImportStatus status) =>
      items.where((item) => item.status == status).length;
}

class PdfImportBatchProgress {
  const PdfImportBatchProgress({
    required this.fileIndex,
    required this.fileCount,
    required this.fileName,
    this.currentPage = 0,
    this.pageCount,
    this.copiedBytes,
    this.totalBytes,
  });

  final int fileIndex;
  final int fileCount;
  final String fileName;
  final int currentPage;
  final int? pageCount;
  final int? copiedBytes;
  final int? totalBytes;
}

typedef PdfImportOperation =
    Future<void> Function(
      File file,
      String title,
      DocumentImportProgress onProgress,
      DocumentImportCancellation cancellation,
    );

typedef PdfSelectionImportOperation =
    Future<void> Function(
      FileSelection selection,
      File file,
      DocumentImportProgress onProgress,
      DocumentImportCancellation cancellation,
    );

class PdfImportBatch {
  const PdfImportBatch({
    required PdfImportOperation importFile,
    required bool Function(String title) containsTitle,
  }) : _importFile = importFile,
       _containsTitle = containsTitle,
       _importSelection = null;

  const PdfImportBatch.documents(PdfSelectionImportOperation importSelection)
    : _importSelection = importSelection,
      _importFile = null,
      _containsTitle = null;

  final PdfImportOperation? _importFile;
  final bool Function(String title)? _containsTitle;
  final PdfSelectionImportOperation? _importSelection;

  Future<PdfImportBatchResult> run(
    List<FileSelection> files, {
    required DocumentImportCancellation cancellation,
    void Function(PdfImportBatchProgress progress)? onProgress,
  }) async {
    final results = <PdfImportResult>[];
    final seenFiles = <String>{};
    final importedTitles = <String>{};
    for (var index = 0; index < files.length; index++) {
      final selection = files[index];
      try {
        cancellation.throwIfCancelled();
        onProgress?.call(
          PdfImportBatchProgress(
            fileIndex: index,
            fileCount: files.length,
            fileName: selection.name,
          ),
        );
        final title = File(selection.name).basenameWithoutExt.trim();
        final PdfImportSkipReason? skipReason;
        if (File(selection.name).extension.toLowerCase() != 'pdf') {
          skipReason = PdfImportSkipReason.unsupportedFileType;
        } else if (!seenFiles.add(selection.identifier)) {
          skipReason = PdfImportSkipReason.duplicateFile;
        } else if (_containsTitle != null &&
            (importedTitles.contains(title) || _containsTitle(title))) {
          skipReason = PdfImportSkipReason.duplicateTitle;
        } else {
          skipReason = null;
        }
        if (skipReason != null) {
          results.add(
            PdfImportResult(
              name: selection.name,
              status: PdfImportStatus.skipped,
              skipReason: skipReason,
            ),
          );
          continue;
        }
        final file = await selection.prepare();
        cancellation.throwIfCancelled();
        void reportProgress(int current, int total) {
          final isCopy = _importSelection != null;
          onProgress?.call(
            PdfImportBatchProgress(
              fileIndex: index,
              fileCount: files.length,
              fileName: selection.name,
              currentPage: isCopy ? 0 : current,
              pageCount: isCopy ? null : total,
              copiedBytes: isCopy ? current : null,
              totalBytes: isCopy ? total : null,
            ),
          );
        }

        if (_importSelection case final import) {
          if (import != null) {
            await import(selection, file, reportProgress, cancellation);
          } else {
            await _importFile!(file, title, reportProgress, cancellation);
            importedTitles.add(title);
          }
        }
        // 入库已经完成时，随后收到的取消只影响后续文件。
        results.add(
          PdfImportResult(
            name: selection.name,
            status: PdfImportStatus.imported,
          ),
        );
      } on DocumentImportDuplicateTitle {
        results.add(
          PdfImportResult(
            name: selection.name,
            status: PdfImportStatus.skipped,
            skipReason: PdfImportSkipReason.duplicateTitle,
          ),
        );
      } on DocumentImportCancelled {
        cancellation.cancel();
        results.add(
          PdfImportResult(
            name: selection.name,
            status: PdfImportStatus.cancelled,
          ),
        );
      } catch (error, stack) {
        Log.error('Import PDF', '${selection.name}: $error', stack);
        results.add(
          PdfImportResult(
            name: selection.name,
            status: PdfImportStatus.failed,
            error: error,
          ),
        );
      } finally {
        try {
          await selection.dispose();
        } catch (error, stack) {
          Log.error('Import PDF cleanup', error.toString(), stack);
        }
      }
    }
    return PdfImportBatchResult(results);
  }
}
