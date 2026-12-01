package com.github.veneraworks.veneraplus

import android.content.ContentResolver
import android.net.Uri
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document
import android.util.Base64
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import java.io.File
import java.io.IOException

internal class LocalStorageMigrationSaf(private val resolver: ContentResolver) {
    private data class Entry(val uri: Uri, val name: String, val mime: String, val size: Long?)
    private class Conflict(val path: String, message: String) : IOException(message)

    fun register(messenger: BinaryMessenger) {
        MethodChannel(
            messenger, "venera/local_storage_migration", StandardMethodCodec.INSTANCE,
            messenger.makeBackgroundTaskQueue(),
        ).setMethodCallHandler { call, result ->
            val path = call.argument<String>("path").orEmpty()
            try {
                when (call.method) {
                    "create" -> result.success(
                        create(path, call.argument<Boolean>("directory") == true).toString(),
                    )
                    "copy" -> {
                        copy(
                            requireNotNull(call.argument<String>("source")), path,
                            requireNotNull(call.argument<String>("document")),
                            requireNotNull(call.argument<Number>("existingLength")).toLong(),
                        )
                        result.success(null)
                    }
                    "removeProbe" -> {
                        val entry = owned(path, requireNotNull(call.argument<String>("document")))
                        if (entry.size != null && entry.size != 0L) throw conflict(path)
                        if (!DocumentsContract.deleteDocument(resolver, entry.uri)) {
                            throw IOException("Could not remove the migration probe")
                        }
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            } catch (error: Conflict) {
                result.error("conflict", error.message, error.path)
            } catch (error: Exception) {
                result.error("io", error.message, path)
            }
        }
    }

    private fun create(path: String, directory: Boolean): Uri {
        val (parent, name) = parentAndName(path)
        val before = children(parent)
        if (before.any { it.name == name }) throw conflict(path)
        val mime = if (directory) Document.MIME_TYPE_DIR else "application/octet-stream"
        // 调用 Provider 的创建操作，不能使用会返回同名旧文档的路径级 create。
        val created = try {
            DocumentsContract.createDocument(resolver, parent, mime, name)
        } catch (_: Exception) {
            null
        } ?: throw Conflict(path, "The storage provider could not create a new entry")
        if (created.authority != parent.authority) throw conflict(path)
        val uri = DocumentsContract.buildDocumentUriUsingTree(parent, DocumentsContract.getDocumentId(created))
        if (before.any { it.uri == uri }) throw conflict(path)
        val after = children(parent)
        val owned = after.singleOrNull { it.uri == uri } ?: throw conflict(path)
        val matching = after.filter { it.name == name }
        if (matching.singleOrNull() != owned ||
            directory != (owned.mime == Document.MIME_TYPE_DIR) ||
            (!directory && owned.size != null && owned.size != 0L)
        ) {
            // 有创建前后的文档身份差异，才可移除自动改名或重复的新文档。
            if (owned.size == null || owned.size == 0L) {
                DocumentsContract.deleteDocument(resolver, owned.uri)
            }
            throw conflict(path)
        }
        return uri
    }

    private fun copy(source: String, path: String, document: String, existingLength: Long) {
        val sourceEntry = if (source.startsWith(PREFIX)) entry(source) else null
        val target = owned(path, document)
        if (target.mime == Document.MIME_TYPE_DIR ||
            (target.size != null && target.size > 0L && target.size != existingLength)
        ) throw conflict(path)
        val file = File(source)
        val size = if (sourceEntry == null) file.length() else sourceEntry.size
        val input = if (sourceEntry == null) file.inputStream() else
            resolver.openInputStream(sourceEntry.uri) ?: throw IOException("Could not read $source")
        val copied = input.use { from ->
            // 残页已经过前缀核对，重试从源文件开头顺序写入，完成后校验长度。
            val output = resolver.openOutputStream(target.uri, "w")
                ?: throw IOException("Could not open the new document for writing")
            output.use { to -> from.copyTo(to) }
        }
        if (size != null && size > 0L && copied != size) throw IOException("Incomplete read from $source")
        val reported = owned(path, document).size
        val written = if (reported == null || (reported == 0L && copied > 0L)) {
            val verify = resolver.openInputStream(target.uri) ?: throw IOException("Could not verify the new document")
            verify.use { stream ->
                val buffer = ByteArray(DEFAULT_BUFFER_SIZE)
                var length = 0L
                while (true) {
                    val count = stream.read(buffer)
                    if (count < 0) break
                    length += count
                }
                length
            }
        } else reported
        if (written != copied) throw IOException("Incomplete file copy")
    }

    private fun owned(path: String, document: String): Entry {
        val current = entry(path)
        if (current.uri.toString() != document) throw conflict(path)
        return current
    }

    private fun entry(path: String): Entry {
        val (parent, name) = parentAndName(path)
        return children(parent).singleOrNull { it.name == name } ?: throw conflict(path)
    }

    private fun parentAndName(path: String): Pair<Uri, String> {
        val split = path.lastIndexOf('/')
        val name = path.substring(split + 1)
        require(split >= PREFIX.length && validName(name))
        val (tree, parts) = treePath(path.substring(0, split))
        var parent = DocumentsContract.buildDocumentUriUsingTree(tree, DocumentsContract.getTreeDocumentId(tree))
        for (part in parts) {
            val child = children(parent).singleOrNull { it.name == part }
                ?: throw conflict(path)
            if (child.mime != Document.MIME_TYPE_DIR) throw conflict(path)
            parent = child.uri
        }
        return parent to name
    }

    private fun treePath(path: String): Pair<Uri, List<String>> {
        require(path.startsWith(PREFIX))
        val relative = path.removePrefix(PREFIX)
        val (tree, suffix) = if (relative.startsWith("tree:")) {
            val encoded = relative.substringBefore('/').removePrefix("tree:")
            val uri = Uri.parse(String(Base64.decode(encoded, Base64.URL_SAFE), Charsets.UTF_8))
            uri to relative.substringAfter('/', "")
        } else {
            // 与插件的旧路径解析规则相同，使用匹配最长的外部存储 tree grant。
            val candidates = resolver.persistedUriPermissions.map { it.uri }
                .filter { it.authority == "com.android.externalstorage.documents" && DocumentsContract.isTreeUri(it) }
                .map { it to DocumentsContract.getTreeDocumentId(it) }
            val (uri, id) = candidates.filter { (_, id) -> relative == id || relative.startsWith("$id/") }
                .maxByOrNull { (_, id) -> id.length } ?: throw IOException("Missing SAF directory grant")
            uri to relative.removePrefix(id).removePrefix("/")
        }
        require(DocumentsContract.isTreeUri(tree))
        val parts = if (suffix.isEmpty()) emptyList() else suffix.split('/')
        require(parts.all(::validName))
        return tree to parts
    }

    private fun children(parent: Uri): List<Entry> {
        val list = DocumentsContract.buildChildDocumentsUriUsingTree(parent, DocumentsContract.getDocumentId(parent))
        val columns = arrayOf(Document.COLUMN_DOCUMENT_ID, Document.COLUMN_DISPLAY_NAME, Document.COLUMN_MIME_TYPE, Document.COLUMN_SIZE)
        val cursor = resolver.query(list, columns, null, null, null)
            ?: throw IOException("Could not list the SAF directory")
        return cursor.use {
            buildList {
                while (it.moveToNext()) {
                    add(Entry(
                        DocumentsContract.buildDocumentUriUsingTree(parent, it.getString(0)),
                        it.getString(1), it.getString(2), if (it.isNull(3)) null else it.getLong(3),
                    ))
                }
            }
        }
    }

    private fun validName(name: String) = name.isNotBlank() && name != "." && name != ".." &&
        '/' !in name && '\\' !in name && '\u0000' !in name

    private fun conflict(path: String) = Conflict(path, "The storage provider could not confirm entry ownership")

    private companion object {
        const val PREFIX = "android://"
    }
}
