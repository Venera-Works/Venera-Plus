package com.github.veneraworks.veneraplus

import android.Manifest
import android.app.Activity
import android.content.ContentResolver
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.provider.Settings
import android.util.Log
import android.view.KeyEvent
import android.view.ViewConfiguration
import androidx.activity.result.ActivityResultCallback
import androidx.activity.result.ActivityResultLauncher
import androidx.activity.result.contract.ActivityResultContract
import androidx.activity.result.contract.ActivityResultContracts
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import androidx.documentfile.provider.DocumentFile
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.LifecycleOwner
import dev.flutter.packages.file_selector_android.FileUtils
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import openlistcore.Openlistcore
import io.flutter.plugins.GeneratedPluginRegistrant
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.util.UUID
import java.util.Locale
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger

class MainActivity : FlutterFragmentActivity() {
    private var downloadBridge: DownloadBridge? = null
    private var appUpdateChannel: MethodChannel? = null
    private var installPermissionRequest: MethodChannel.Result? = null
    private var readerSystemBarsHidden = false
    private var pendingReaderSystemBarsHidden: Boolean? = null

    private val volumeTimer = Handler(Looper.getMainLooper())
    private var pendingVolumeLongPress: Runnable? = null
    private var volumeEvents: EventChannel.EventSink? = null
    private val volumeKeys = VolumeKeyHandler(
        longPressTimeoutMillis = ViewConfiguration.getLongPressTimeout().toLong(),
        scheduleLongPress = { delay, callback ->
            val task = Runnable { callback() }
            pendingVolumeLongPress = task
            volumeTimer.postDelayed(task, delay)
        },
        cancelLongPress = {
            pendingVolumeLongPress?.let { volumeTimer.removeCallbacks(it) }
            pendingVolumeLongPress = null
        },
        emit = { event ->
            if (hasWindowFocus() && lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)) {
                volumeEvents?.success(event)
            }
        },
    )

    private val storageRequestCode = 0x10
    private var storagePermissionRequest: ((Boolean) -> Unit)? = null

    private val nextLocalRequestCode = AtomicInteger()

    private val sharedTexts = ArrayList<String>()

    private var textShareHandler: ((String) -> Unit)? = null
    private val openListExecutor = Executors.newCachedThreadPool()
    private val openListNetwork by lazy { OpenListNetworkState(applicationContext) }

    override fun onResume() {
        // 在 Flutter 恢复后台同步等任务前重置网络稳定时间。
        openListNetwork.resumed()
        super.onResume()
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        if (intent?.action == Intent.ACTION_SEND) {
            if (intent.type == "text/plain") {
                val text = intent.getStringExtra(Intent.EXTRA_TEXT)
                if (text != null)
                    handleSharedText(text)
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        if (intent.action == Intent.ACTION_SEND) {
            if (intent.type == "text/plain") {
                val text = intent.getStringExtra(Intent.EXTRA_TEXT)
                if (text != null)
                    handleSharedText(text)
            }
        }
    }

    override fun onPostResume() {
        super.onPostResume()
        // Flutter 会在 onPostResume 中恢复系统栏配置。
        restoreReaderSystemBars()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        if (!hasFocus) volumeKeys.cancelPresses()
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) restoreReaderSystemBars()
    }

    private fun restoreReaderSystemBars() {
        val hidden = pendingReaderSystemBarsHidden ?: readerSystemBarsHidden.takeIf { it } ?: return
        try {
            applyReaderSystemBars(hidden)
        } catch (error: Exception) {
            Log.w("ReaderSystemBars", "Failed to restore system bars", error)
        }
    }

    private fun applyReaderSystemBars(hidden: Boolean) {
        // 窗口暂时不可用时保留最新有效请求，重新获得焦点后重试。
        pendingReaderSystemBarsHidden = hidden
        WindowCompat.setDecorFitsSystemWindows(window, false)
        val controller = WindowCompat.getInsetsController(window, window.decorView)
        if (hidden) {
            controller.systemBarsBehavior =
                WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            controller.hide(WindowInsetsCompat.Type.systemBars())
        } else {
            controller.systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_DEFAULT
            controller.show(WindowInsetsCompat.Type.systemBars())
        }
        readerSystemBarsHidden = hidden
        pendingReaderSystemBarsHidden = null
    }

    private fun handleSharedText(text: String) {
        if (textShareHandler != null) {
            textShareHandler?.invoke(text)
        } else {
            sharedTexts.add(text)
        }
    }

    private fun <I, O> startContractForResult(
        contract: ActivityResultContract<I, O>,
        input: I,
        callback: ActivityResultCallback<O>
    ) {
        val key = "activity_rq_for_result#${nextLocalRequestCode.getAndIncrement()}"
        val registry = activityResultRegistry
        var launcher: ActivityResultLauncher<I>? = null
        val observer = object : LifecycleEventObserver {
            override fun onStateChanged(source: LifecycleOwner, event: Lifecycle.Event) {
                if (Lifecycle.Event.ON_DESTROY == event) {
                    launcher?.unregister()
                    lifecycle.removeObserver(this)
                }
            }
        }
        lifecycle.addObserver(observer)
        val newCallback = ActivityResultCallback<O> {
            launcher?.unregister()
            lifecycle.removeObserver(observer)
            callback.onActivityResult(it)
        }
        launcher = registry.register(key, contract, newCallback)
        launcher.launch(input)
    }

    private fun getSyncDeviceName(): String? {
        val model = readMarketName() ?: usableSyncMetadata(Build.MODEL)
        val brand = usableSyncMetadata(Build.BRAND)
            ?: usableSyncMetadata(Build.MANUFACTURER)
        if (model == null) return brand?.let(::formatAndroidBrand)
        if (brand == null || model.startsWith(brand, ignoreCase = true)) {
            return model
        }
        return "${formatAndroidBrand(brand)} $model"
    }

    private fun readMarketName(): String? {
        for (property in arrayOf(
            "ro.product.marketname",
            "ro.product.vendor.marketname",
            "ro.product.odm.marketname",
        )) {
            readSyncSystemProperty(property)?.let { return it }
        }
        return null
    }

    private fun readSyncSystemProperty(property: String): String? {
        val process = try {
            ProcessBuilder("/system/bin/getprop", property).start()
        } catch (_: IOException) {
            return null
        } catch (_: SecurityException) {
            return null
        }

        return try {
            val output = process.inputStream.bufferedReader().use { it.readText() }.trim()
            if (process.waitFor() != 0 || output.startsWith("getprop:", ignoreCase = true)) {
                null
            } else {
                usableSyncMetadata(output)
            }
        } catch (_: IOException) {
            null
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
            null
        } finally {
            process.destroy()
        }
    }

    private fun usableSyncMetadata(value: String?): String? {
        val trimmed = value?.trim() ?: return null
        return trimmed.takeIf {
            it.isNotEmpty() &&
                !it.equals("unknown", ignoreCase = true) &&
                !it.equals("android", ignoreCase = true)
        }
    }

    private fun formatAndroidBrand(brand: String): String {
        return when (brand.lowercase(Locale.ROOT)) {
            "asus" -> "ASUS"
            "google" -> "Google"
            "lenovo" -> "Lenovo"
            "oneplus" -> "OnePlus"
            "poco" -> "POCO"
            "redmi" -> "Redmi"
            "samsung" -> "Samsung"
            "xiaomi" -> "Xiaomi"
            else -> brand.lowercase(Locale.ROOT).replaceFirstChar {
                it.titlecase(Locale.ROOT)
            }
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        closeAppUpdateChannel()
        downloadBridge?.close()
        downloadBridge = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onDestroy() {
        volumeKeys.configure(false)
        volumeKeys.cancelPresses()
        volumeEvents = null
        closeAppUpdateChannel()
        downloadBridge?.close()
        downloadBridge = null
        super.onDestroy()
    }

    private fun closeAppUpdateChannel() {
        appUpdateChannel?.setMethodCallHandler(null)
        appUpdateChannel = null
        installPermissionRequest?.success(false)
        installPermissionRequest = null
    }

    private fun canInstallPackages(): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.O || packageManager.canRequestPackageInstalls()

    private fun requestInstallPermission(result: MethodChannel.Result) {
        if (canInstallPackages()) {
            result.success(true)
            return
        }
        if (installPermissionRequest != null) {
            result.error("install_permission_pending", "Installation permission is already being requested", null)
            return
        }
        installPermissionRequest = result
        try {
            val intent = Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:$packageName"))
            startContractForResult(ActivityResultContracts.StartActivityForResult(), intent) {
                if (installPermissionRequest === result) {
                    installPermissionRequest = null
                    result.success(canInstallPackages())
                }
            }
        } catch (error: Exception) {
            installPermissionRequest = null
            throw error
        }
    }

    private fun installAppUpdate(requestedFile: File) {
        val file = requestedFile.canonicalFile
        val directory = File(cacheDir, "app_updates").canonicalFile
        require(file.parentFile == directory && file.extension == "apk" && file.isFile) {
            "APK must be in the app update cache"
        }
        val uri = FileProvider.getUriForFile(this, "$packageName.app_update", file)
        val intent = Intent(Intent.ACTION_VIEW)
            .setDataAndType(uri, "application/vnd.android.package-archive")
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        startActivity(intent)
    }

    private fun requestDownloadNotifications() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return
        if (ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED) return
        val preferences = getSharedPreferences("download_service", MODE_PRIVATE)
        if (preferences.getBoolean("notification_requested", false)) return
        preferences.edit().putBoolean("notification_requested", true).apply()
        startContractForResult(ActivityResultContracts.RequestPermission(), Manifest.permission.POST_NOTIFICATIONS) { _ -> }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        GeneratedPluginRegistrant.registerWith(flutterEngine)
        LocalStorageMigrationSaf(applicationContext.contentResolver)
            .register(flutterEngine.dartExecutor.binaryMessenger)
        closeAppUpdateChannel()
        appUpdateChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger, "venera/app_update",
        ).also { channel ->
            channel.setMethodCallHandler { call, result ->
                try {
                    when (call.method) {
                        "supportedAbis" -> result.success(Build.SUPPORTED_ABIS.toList())
                        "requestInstallPermission" -> requestInstallPermission(result)
                        "install" -> {
                            val path = call.arguments as? String
                                ?: throw IllegalArgumentException("APK path is required")
                            installAppUpdate(File(path))
                            result.success(null)
                        }
                        else -> result.notImplemented()
                    }
                } catch (error: Exception) {
                    result.error("app_update", error.message, null)
                }
            }
        }
        downloadBridge?.close()
        downloadBridge = DownloadBridge(
            this, flutterEngine.dartExecutor.binaryMessenger,
            isVisible = { lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED) },
            requestNotifications = ::requestDownloadNotifications,
        )
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "venera/method_channel"
        ).setMethodCallHandler { call, res ->
            when (call.method) {
                "getSyncDeviceName" -> res.success(getSyncDeviceName())
                "getProxy" -> res.success(getProxy())
                "setScreenOn" -> {
                    val set = call.argument<Boolean>("set") ?: false
                    if (set) {
                        window.addFlags(android.view.WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                    } else {
                        window.clearFlags(android.view.WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                    }
                    res.success(null)
                }

                "setReaderSystemBarsHidden" -> {
                    val hidden = if (call.arguments is Map<*, *>) {
                        call.argument<Any?>("hidden") as? Boolean
                    } else {
                        null
                    }
                    if (hidden == null) {
                        res.error("INVALID_ARGUMENTS", "hidden must be a boolean", null)
                        return@setMethodCallHandler
                    }
                    try {
                        applyReaderSystemBars(hidden)
                    } catch (error: Exception) {
                        Log.w("ReaderSystemBars", "Failed to change system bars", error)
                        res.error("SYSTEM_BARS_ERROR", error.message, null)
                        return@setMethodCallHandler
                    }
                    res.success(null)
                }

                "getDirectoryPath" -> {
                    val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE)
                    intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION or Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
                    startContractForResult(ActivityResultContracts.StartActivityForResult(), intent) { activityResult ->
                        if (activityResult.resultCode != Activity.RESULT_OK) {
                            res.success(null)
                            return@startContractForResult
                        }
                        val pickedDirectoryUri = activityResult.data?.data
                        if (pickedDirectoryUri == null)
                            res.success(null)
                        else
                            onPickedDirectory(pickedDirectoryUri, res)
                    }
                }

                else -> res.notImplemented()
            }
        }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "venera/openlist")
            .setMethodCallHandler { call, result ->
                if (call.method == "networkState") {
                    result.success(openListNetwork.snapshot())
                    return@setMethodCallHandler
                }
                if (call.method != "invoke") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                val request = call.arguments as? String
                if (request == null) {
                    result.error("invalid_request", "request is required", null)
                    return@setMethodCallHandler
                }
                openListExecutor.execute {
                    try {
                        val response = Openlistcore.invoke(request)
                        runOnUiThread { result.success(response) }
                    } catch (error: Exception) {
                        runOnUiThread { result.error("openlist", error.message, null) }
                    }
                }
            }

        val channel = EventChannel(flutterEngine.dartExecutor.binaryMessenger, "venera/volume")
        channel.setStreamHandler(
            object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
                    volumeEvents = events
                    val options = arguments as? Map<*, *>
                    volumeKeys.configure(true, options?.get("longPressUpBack") == true)
                }

                override fun onCancel(arguments: Any?) {
                    volumeKeys.configure(false)
                    volumeEvents = null
                }
            })

        val storageChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "venera/storage")
        storageChannel.setMethodCallHandler { _, res ->
            requestStoragePermission { result ->
                res.success(result)
            }
        }

        val selectFileChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "venera/select_file")
        selectFileChannel.setMethodCallHandler { req, res ->
            when (req.method) {
                "selectFile" -> openFile(res, req.arguments<String>() ?: "*/*")
                "selectFiles" -> openFiles(res, req.arguments<String>() ?: "*/*")
                "prepareFile" -> prepareSelectedFile(res, req.arguments<String>()!!)
                "releaseFile" -> releaseSelectedFile(res, req.arguments<String>()!!)
                else -> res.notImplemented()
            }
        }

        val shareTextChannel = EventChannel(flutterEngine.dartExecutor.binaryMessenger, "venera/text_share")
        shareTextChannel.setStreamHandler(
            object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
                    textShareHandler = {text ->
                        events.success(text)
                    }
                    if (sharedTexts.isNotEmpty()) {
                        for (text in sharedTexts) {
                            events.success(text)
                        }
                        sharedTexts.clear()
                    }
                }

                override fun onCancel(arguments: Any?) {
                    textShareHandler = null
                }
            })
    }

    private fun getProxy(): String {
        val host = System.getProperty("http.proxyHost")
        val port = System.getProperty("http.proxyPort")
        return if (host != null && port != null) {
            "$host:$port"
        } else {
            "No Proxy"
        }
    }

    override fun onKeyDown(keyCode: Int, event: KeyEvent?): Boolean {
        val key = volumeKey(keyCode)
        if (key != null && hasWindowFocus() &&
            lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) &&
            volumeKeys.onKeyDown(
                key,
                event?.repeatCount ?: 0,
                event?.eventTime ?: SystemClock.uptimeMillis(),
            )) {
            return true
        }
        return super.onKeyDown(keyCode, event)
    }

    override fun onKeyUp(keyCode: Int, event: KeyEvent?): Boolean {
        val key = volumeKey(keyCode)
        if (key != null && volumeKeys.onKeyUp(
                key,
                event?.eventTime ?: SystemClock.uptimeMillis(),
                event?.isCanceled == true,
            )) return true
        return super.onKeyUp(keyCode, event)
    }

    private fun volumeKey(keyCode: Int): VolumeKey? = when (keyCode) {
        KeyEvent.KEYCODE_VOLUME_UP -> VolumeKey.UP
        KeyEvent.KEYCODE_VOLUME_DOWN -> VolumeKey.DOWN
        else -> null
    }

    override fun onPause() {
        volumeKeys.cancelPresses()
        super.onPause()
    }

    /// Ensure that the directory is accessible by dart:io
    private fun onPickedDirectory(uri: Uri, result: MethodChannel.Result) {
        if (hasStoragePermission()) {
            var plain = uri.toString()
            if(plain.contains("%3A")) {
                plain = Uri.decode(plain)
            }
            val externalStoragePrefix = "content://com.android.externalstorage.documents/tree/primary:";
            if(plain.startsWith(externalStoragePrefix)) {
                val path = plain.substring(externalStoragePrefix.length)
                result.success(Environment.getExternalStorageDirectory().absolutePath + "/" + path)
            }
            // The uri cannot be parsed to plain path, use copy method
        }
        // dart:io cannot access the directory without permission.
        // so we need to copy the directory to cache directory
        val contentResolver = contentResolver
        var tmp = cacheDir
        var dirName = DocumentFile.fromTreeUri(this, uri)?.name
        tmp = File(tmp, dirName!!)
        if(tmp.exists()) {
            tmp.deleteRecursively()
        }
        tmp.mkdir()
        Thread {
            try {
                copyDirectory(contentResolver, uri, tmp)
                result.success(tmp.absolutePath)
            }
            catch (e: Exception) {
                result.error("copy error", e.message, null)
            }
        }.start()

    }

    private fun copyDirectory(resolver: ContentResolver, srcUri: Uri, destDir: File) {
        val src = DocumentFile.fromTreeUri(this, srcUri) ?: return
        for (file in src.listFiles()) {
            if (file.isDirectory) {
                val newDir = File(destDir, file.name!!)
                newDir.mkdir()
                copyDirectory(resolver, file.uri, newDir)
            } else {
                val newFile = File(destDir, file.name!!)
                resolver.openInputStream(file.uri)?.use { input ->
                    FileOutputStream(newFile).use { output ->
                        input.copyTo(output, bufferSize = DEFAULT_BUFFER_SIZE)
                        output.flush()
                    }
                }
            }
        }
    }

    private fun hasStoragePermission(): Boolean {
        return if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            ContextCompat.checkSelfPermission(
                this,
                Manifest.permission.READ_EXTERNAL_STORAGE
            ) == PackageManager.PERMISSION_GRANTED && ContextCompat.checkSelfPermission(
                this,
                Manifest.permission.WRITE_EXTERNAL_STORAGE
            ) == PackageManager.PERMISSION_GRANTED
        } else {
            Environment.isExternalStorageManager()
        }
    }

    private fun requestStoragePermission(result: (Boolean) -> Unit) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            val readPermission = ContextCompat.checkSelfPermission(
                this,
                Manifest.permission.READ_EXTERNAL_STORAGE
            ) == PackageManager.PERMISSION_GRANTED

            val writePermission = ContextCompat.checkSelfPermission(
                this,
                Manifest.permission.WRITE_EXTERNAL_STORAGE
            ) == PackageManager.PERMISSION_GRANTED

            if (!readPermission || !writePermission) {
                storagePermissionRequest = result
                ActivityCompat.requestPermissions(
                    this,
                    arrayOf(
                        Manifest.permission.READ_EXTERNAL_STORAGE,
                        Manifest.permission.WRITE_EXTERNAL_STORAGE
                    ),
                    storageRequestCode
                )
            } else {
                result(true)
            }
        } else {
            if (!Environment.isExternalStorageManager()) {
                try {
                    val intent = Intent(Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION)
                    intent.addCategory("android.intent.category.DEFAULT")
                    intent.data = Uri.parse("package:$packageName")
                    startContractForResult(ActivityResultContracts.StartActivityForResult(), intent){ _ ->
                        result(Environment.isExternalStorageManager())
                    }
                } catch (e: Exception) {
                    result(false)
                }
            } else {
                result(true)
            }
        }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == storageRequestCode) {
            storagePermissionRequest?.invoke(grantResults.all {
                it == PackageManager.PERMISSION_GRANTED
            })
            storagePermissionRequest = null
        }
    }

    private fun openFiles(result: MethodChannel.Result, mimeType: String) {
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = mimeType
            putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
        }
        startContractForResult(ActivityResultContracts.StartActivityForResult(), intent) { activityResult ->
            if (activityResult.resultCode != Activity.RESULT_OK) {
                result.success(emptyList<Any>())
                return@startContractForResult
            }
            val data = activityResult.data
            val clip = data?.clipData
            val uris = if (clip != null) {
                (0 until clip.itemCount).map { clip.getItemAt(it).uri }
            } else {
                listOfNotNull(data?.data)
            }
            try {
                result.success(uris.distinct().map { uri ->
                    val document = DocumentFile.fromSingleUri(this, uri)
                    mapOf("uri" to uri.toString(), "name" to (document?.name ?: "document.pdf"))
                })
            } catch (e: Exception) {
                result.error("selection_error", e.message, null)
            }
        }
    }

    private fun prepareSelectedFile(result: MethodChannel.Result, source: String) {
        Thread {
            var temporaryDirectory: File? = null
            try {
                val uri = Uri.parse(source)
                if (hasStoragePermission()) {
                    val path = try { FileUtils.getPathFromUri(this, uri) } catch (_: Exception) { null }
                    if (path != null && File(path).isFile && File(path).canRead()) {
                        runOnUiThread { result.success(mapOf("path" to path, "temporary" to false)) }
                        return@Thread
                    }
                }
                val document = DocumentFile.fromSingleUri(this, uri)
                    ?: throw IllegalArgumentException("Cannot open selected document")
                val name = File(document.name ?: "document.pdf").name
                val directory = File(cacheDir, "selected_files/${UUID.randomUUID()}")
                temporaryDirectory = directory
                check(directory.mkdirs()) { "Cannot create temporary directory" }
                val file = File(directory, name)
                require(file.canonicalFile.parentFile == directory.canonicalFile) { "Invalid document name" }
                val input = contentResolver.openInputStream(uri)
                    ?: throw IllegalArgumentException("Cannot read selected document")
                input.use { sourceStream ->
                    FileOutputStream(file).use { output -> sourceStream.copyTo(output) }
                }
                runOnUiThread { result.success(mapOf("path" to file.absolutePath, "temporary" to true)) }
            } catch (e: Exception) {
                temporaryDirectory?.deleteRecursively()
                runOnUiThread { result.error("prepare_error", e.message, null) }
            }
        }.start()
    }

    private fun releaseSelectedFile(result: MethodChannel.Result, path: String) {
        Thread {
            try {
                val root = File(cacheDir, "selected_files").canonicalFile
                val directory = File(path).canonicalFile.parentFile
                require(directory != null && directory.parentFile == root) { "Invalid temporary file path" }
                directory.deleteRecursively()
                runOnUiThread { result.success(null) }
            } catch (e: Exception) {
                runOnUiThread { result.error("release_error", e.message, null) }
            }
        }.start()
    }

    private fun openFile(result: MethodChannel.Result, mimeType: String) {
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT)
        intent.addCategory(Intent.CATEGORY_OPENABLE)
        intent.type = mimeType
        startContractForResult(ActivityResultContracts.StartActivityForResult(), intent){ activityResult ->
            if (activityResult.resultCode != Activity.RESULT_OK) {
                result.success(null)
                return@startContractForResult
            }
            val uri = activityResult.data?.data
            if (uri == null) {
                result.success(null)
                return@startContractForResult
            }
            val contentResolver = contentResolver
            val file = DocumentFile.fromSingleUri(this, uri)
            if (file == null) {
                result.success(null)
                return@startContractForResult
            }
            val fileName = file.name
            if (fileName == null) {
                result.success(null)
                return@startContractForResult
            }
            if(hasStoragePermission()) {
                try {
                    val filePath = FileUtils.getPathFromUri(this, uri)
                    result.success(filePath)
                    return@startContractForResult
                }
                catch (e: Exception) {
                    // ignore
                }
            }
            // use copy method
            val tmp = File(cacheDir, fileName)
            if(tmp.exists()) {
                tmp.delete()
            }
            Log.i("VeneraPlus", "copy file (${fileName}) to ${tmp.absolutePath}")
            Thread {
                try {
                    contentResolver.openInputStream(uri)?.use { input ->
                        FileOutputStream(tmp).use { output ->
                            input.copyTo(output, bufferSize = DEFAULT_BUFFER_SIZE)
                            output.flush()
                        }
                    }
                    result.success(tmp.absolutePath)
                }
                catch (e: Exception) {
                    result.error("copy error", e.message, null)
                }
            }.start()
        }
    }
}
