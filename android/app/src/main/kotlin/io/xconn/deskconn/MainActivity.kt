package io.xconn.deskconn

import android.Manifest
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.net.VpnService
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.provider.OpenableColumns
import android.provider.MediaStore
import android.util.Patterns
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.plugin.common.MethodChannel
import java.io.File

class MainActivity : FlutterActivity() {
    private val shellChannel = "deskconn/shell_notification"
    private val notifChannel = "deskconn/notification"
    private val fileChannel = "deskconn/file"
    private val shareChannel = "deskconn/share"
    private val vpnPermissionChannel = "deskconn/vpn_permission"
    private val vpnPermissionRequestId = 1109
    private var pendingVpnPermission: MethodChannel.Result? = null
    private val notifId = 1107
    private val storagePermissionRequestId = 1108
    private var pendingSharedFiles: List<Map<String, Any?>> = emptyList()
    private var pendingSave: Triple<String, ByteArray, MethodChannel.Result>? = null
    private var engineReused = false

    override fun provideFlutterEngine(context: Context): FlutterEngine {
        val cache = FlutterEngineCache.getInstance()
        cache.get(ENGINE_ID)?.let {
            engineReused = true
            return it
        }
        return FlutterEngine(context.applicationContext).also {
            cache.put(ENGINE_ID, it)
            VpnBridge.attach(it, context)
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        ensureNotificationChannel()
        try {
            startService(Intent(this, TaskRemovedService::class.java))
        } catch (e: IllegalStateException) {
        }
        // A relaunch from Recents or a recreated activity still carries the share
        // it started with, already handled unless Dart hadn't taken it yet.
        val relaunched = if (savedInstanceState != null) {
            !savedInstanceState.getBoolean(SHARE_PENDING)
        } else {
            (intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY) != 0
        }
        pendingSharedFiles = if (relaunched) emptyList() else consumeSharedFiles(intent)
        if (!relaunched) openTarget(intent)?.let { deliverOpenTarget(it) }
        if (engineReused) setFrameworkHandlesBack(true)
        if (dartAskedForShares && pendingSharedFiles.isNotEmpty()) {
            val files = pendingSharedFiles
            pendingSharedFiles = emptyList()
            flutterEngine?.dartExecutor?.binaryMessenger?.let {
                MethodChannel(it, shareChannel).invokeMethod("sharedFiles", files)
            }
        }
    }

    // Flutter's default behavior for back-with-nothing-left-to-pop is to
    // finish() the Activity, which destroys this FlutterEngine and every live
    // WAMP/WebRTC connection along with it.
    override fun popSystemNavigator(): Boolean {
        moveTaskToBack(true)
        return true
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        val sharedFiles = consumeSharedFiles(intent)
        if (sharedFiles.isNotEmpty()) {
            if (!dartAskedForShares) {
                // Dart isn't listening yet (e.g. the process was just started): it
                // asks for these with consumeInitialSharedFiles once it starts.
                pendingSharedFiles = pendingSharedFiles + sharedFiles
                return
            }
            flutterEngine?.dartExecutor?.binaryMessenger?.let {
                MethodChannel(it, shareChannel).invokeMethod("sharedFiles", sharedFiles)
            }
            return
        }

        openTarget(intent)?.let {
            deliverOpenTarget(it)
            return
        }

        val realm = intent.getStringExtra("realm") ?: return
        val method = when (intent.action) {
            "deskconn.OPEN_Terminal" -> "openTerminal"
            "deskconn.CLOSE_Terminal" -> "closeTerminal"
            else -> return
        }
        flutterEngine?.dartExecutor?.binaryMessenger?.let {
            MethodChannel(it, shellChannel).invokeMethod(method, mapOf("realm" to realm))
        }
    }

    // A tap on the notification: the desktop and app it describes. Taken from the intent once, so a
    // relaunch doesn't open it again.
    private fun openTarget(intent: Intent?): Map<String, String>? {
        if (intent?.action != AppNotification.ACTION_OPEN_TARGET) return null
        val realm = intent.getStringExtra("realm") ?: return null
        val target = mutableMapOf("realm" to realm)
        intent.getStringExtra("app")?.let { target["app"] = it }
        intent.action = null
        return target
    }

    private fun deliverOpenTarget(target: Map<String, String>) {
        val messenger = flutterEngine?.dartExecutor?.binaryMessenger
        if (!dartAskedForOpenTarget || messenger == null) {
            // Dart isn't listening yet: it asks with takeOpenTarget once it starts.
            pendingOpenTarget = target
            return
        }
        MethodChannel(messenger, notifChannel).invokeMethod("open", target)
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        outState.putBoolean(SHARE_PENDING, pendingSharedFiles.isNotEmpty())
    }

    override fun onDestroy() {
        if (isFinishing) {
            getSharedPreferences("id.flutter.background_service", Context.MODE_PRIVATE)
                .edit().putBoolean("is_manually_stopped", true).apply()
        }
        super.onDestroy()
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        for (name in listOf(notifChannel, fileChannel, shareChannel, vpnPermissionChannel)) {
            MethodChannel(messenger, name).setMethodCallHandler(null)
        }
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, notifChannel)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "show" -> {
                        @Suppress("UNCHECKED_CAST")
                        val target = call.argument<Map<String, Any?>>("target")
                        showNotification(
                            AppNotification.Content(
                                title = call.argument<String>("title") ?: "Deskconn",
                                text = call.argument<String>("text") ?: "Connected to your desktop",
                                lines = call.argument<List<String>>("lines") ?: emptyList(),
                                progress = call.argument<Int>("progress"),
                                targetRealm = target?.get("realm") as? String,
                                targetApp = target?.get("app") as? String,
                            )
                        )
                        result.success(null)
                    }
                    "hide" -> { hideNotification(); result.success(null) }
                    "finished" -> {
                        @Suppress("UNCHECKED_CAST")
                        val target = call.argument<Map<String, Any?>>("target")
                        AppNotification.showFinished(
                            this,
                            call.argument<Int>("id") ?: 0,
                            AppNotification.Content(
                                title = call.argument<String>("title") ?: "Deskconn",
                                text = call.argument<String>("text") ?: "",
                                targetRealm = target?.get("realm") as? String,
                                targetApp = target?.get("app") as? String,
                            ),
                            opensDownloads = call.argument<Boolean>("opensDownloads") ?: false,
                            openFileUri = call.argument<String>("openFileUri"),
                            openFileMime = call.argument<String>("openFileUri")?.let {
                                mimeTypeOf(android.net.Uri.parse(it), call.argument<String>("openFileName") ?: "")
                            } ?: "*/*",
                        )
                        result.success(null)
                    }
                    "takeOpenTarget" -> {
                        dartAskedForOpenTarget = true
                        result.success(pendingOpenTarget)
                        pendingOpenTarget = null
                    }
                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, fileChannel)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "findInDownloads" -> {
                        val filename = call.argument<String>("filename") ?: run {
                            result.error("INVALID_ARGS", "filename required", null); return@setMethodCallHandler
                        }
                        val size = call.argument<Number>("size")?.toLong() ?: run {
                            result.error("INVALID_ARGS", "size required", null); return@setMethodCallHandler
                        }
                        try {
                            result.success(findInDownloads(filename, size))
                        } catch (e: Exception) {
                            result.success(null)
                        }
                    }
                    "openFile" -> {
                        val uri = call.argument<String>("uri")
                        val name = call.argument<String>("name") ?: ""
                        if (uri == null) { result.success(false); return@setMethodCallHandler }
                        try {
                            val parsed = android.net.Uri.parse(uri)
                            startActivity(AppNotification.openFileIntent(parsed, mimeTypeOf(parsed, name)))
                            result.success(true)
                        } catch (e: Exception) {
                            result.success(false)
                        }
                    }
                    "openDownloads" -> {
                        try {
                            startActivity(Intent(android.app.DownloadManager.ACTION_VIEW_DOWNLOADS).apply {
                                flags = Intent.FLAG_ACTIVITY_NEW_TASK
                            })
                            result.success(true)
                        } catch (e: Exception) {
                            result.success(false)
                        }
                    }
                    "saveToDownloads" -> {
                        val filename = call.argument<String>("filename") ?: run {
                            result.error("INVALID_ARGS", "filename required", null); return@setMethodCallHandler
                        }
                        val bytes = call.argument<ByteArray>("bytes") ?: run {
                            result.error("INVALID_ARGS", "bytes required", null); return@setMethodCallHandler
                        }
                        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q &&
                            checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) != PackageManager.PERMISSION_GRANTED
                        ) {
                            pendingSave = Triple(filename, bytes, result)
                            requestPermissions(
                                arrayOf(Manifest.permission.WRITE_EXTERNAL_STORAGE),
                                storagePermissionRequestId
                            )
                            return@setMethodCallHandler
                        }
                        try {
                            val (path, uri) = saveToDownloads(filename, bytes)
                            result.success(mapOf("path" to path, "uri" to uri))
                        } catch (e: Exception) {
                            result.error("SAVE_FAILED", e.message, null)
                        }
                    }
                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, vpnPermissionChannel)
            .setMethodCallHandler { call, result ->
                if (call.method != "prepare") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                val intent = VpnService.prepare(this)
                if (intent == null) {
                    result.success(true)
                } else {
                    pendingVpnPermission?.success(false)
                    pendingVpnPermission = result
                    startActivityForResult(intent, vpnPermissionRequestId)
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, shareChannel)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "consumeInitialSharedFiles" -> {
                        dartAskedForShares = true
                        val files = pendingSharedFiles
                        pendingSharedFiles = emptyList()
                        result.success(files)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode == vpnPermissionRequestId) {
            pendingVpnPermission?.success(resultCode == RESULT_OK)
            pendingVpnPermission = null
            return
        }
        super.onActivityResult(requestCode, resultCode, data)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        if (requestCode == notifId) {
            if (grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED) {
                AppNotification.reshow(this)
            }
            super.onRequestPermissionsResult(requestCode, permissions, grantResults)
            return
        }

        if (requestCode != storagePermissionRequestId) {
            super.onRequestPermissionsResult(requestCode, permissions, grantResults)
            return
        }

        val (filename, bytes, result) = pendingSave ?: return
        pendingSave = null

        if (grantResults.isEmpty() || grantResults[0] != PackageManager.PERMISSION_GRANTED) {
            result.error("PERMISSION_DENIED", "Storage permission was denied", null)
            return
        }

        try {
            val path = saveToDownloads(filename, bytes)
            result.success(path)
        } catch (e: Exception) {
            result.error("SAVE_FAILED", e.message, null)
        }
    }

    // Reads a share's files, then clears the share from the activity's intent so
    // later reads of it in this process don't see it again. The system keeps the
    // original intent for a recreated activity: onCreate's relaunched check is
    // what stops that replaying the share.
    private fun consumeSharedFiles(intent: Intent?): List<Map<String, Any?>> {
        val files = extractSharedFiles(intent)
        if (files.isNotEmpty() && intent != null) {
            setIntent(Intent(intent).apply {
                action = Intent.ACTION_MAIN
                removeExtra(Intent.EXTRA_STREAM)
                removeExtra(Intent.EXTRA_TEXT)
                clipData = null
            })
        }
        return files
    }

    private fun extractSharedFiles(intent: Intent?): List<Map<String, Any?>> {
        if (intent == null) return emptyList()
        val uris = mutableListOf<Uri>()
        when (intent.action) {
            Intent.ACTION_SEND -> {
                readStreamUri(intent)?.let { uris.add(it) }
            }
            Intent.ACTION_SEND_MULTIPLE -> {
                @Suppress("DEPRECATION")
                val streams = intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)
                if (streams != null) uris.addAll(streams)
            }
            else -> return emptyList()
        }

        if (uris.isEmpty()) {
            intent.clipData?.let { clip ->
                for (i in 0 until clip.itemCount) {
                    clip.getItemAt(i).uri?.let { uris.add(it) }
                }
            }
        }

        if (uris.isEmpty() && intent.action == Intent.ACTION_SEND) {
            val text = intent.getStringExtra(Intent.EXTRA_TEXT)?.trim()
            if (!text.isNullOrEmpty()) {
                return copySharedTextToCache(text)?.let { listOf(it) } ?: emptyList()
            }
        }

        return uris.mapNotNull { copySharedUriToCache(it, intent.type) }
    }

    private fun copySharedTextToCache(text: String): Map<String, Any?>? {
        return try {
            val dir = File(cacheDir, "shared")
            dir.mkdirs()
            val baseName = if (Patterns.WEB_URL.matcher(text).matches()) "shared-link" else "shared-text"
            var target = File(dir, "$baseName.txt")
            var n = 1
            while (target.exists()) {
                target = File(dir, "$baseName ($n).txt")
                n++
            }
            target.writeText(text)
            mapOf(
                "path" to target.absolutePath,
                "name" to target.name,
                "mimeType" to "text/plain",
                "size" to target.length()
            )
        } catch (e: Exception) {
            null
        }
    }

    @Suppress("DEPRECATION")
    private fun readStreamUri(intent: Intent): Uri? = intent.getParcelableExtra(Intent.EXTRA_STREAM)

    private fun copySharedUriToCache(uri: Uri, mimeType: String?): Map<String, Any?>? {
        return try {
            val (displayName, declaredSize) = querySharedFileInfo(uri)
            val safeName = sanitizeFilename(displayName ?: "shared-file")
            val dir = File(cacheDir, "shared")
            dir.mkdirs()
            var target = File(dir, safeName)
            if (target.exists()) {
                val dot = safeName.lastIndexOf('.')
                val stem = if (dot > 0) safeName.substring(0, dot) else safeName
                val ext = if (dot > 0) safeName.substring(dot) else ""
                var n = 1
                while (target.exists()) {
                    target = File(dir, "$stem ($n)$ext")
                    n++
                }
            }

            contentResolver.openInputStream(uri)?.use { input ->
                target.outputStream().use { output -> input.copyTo(output) }
            } ?: return null

            mapOf(
                "path" to target.absolutePath,
                "name" to target.name,
                "mimeType" to mimeType,
                "size" to if (declaredSize >= 0) declaredSize else target.length()
            )
        } catch (e: Exception) {
            null
        }
    }

    private fun querySharedFileInfo(uri: Uri): Pair<String?, Long> {
        if (uri.scheme == "file") {
            val file = File(uri.path ?: return Pair(null, -1))
            return Pair(file.name, file.length())
        }

        var name: String? = null
        var size = -1L
        contentResolver.query(uri, null, null, null, null)?.use { cursor ->
            if (cursor.moveToFirst()) {
                val nameIndex = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                if (nameIndex >= 0) name = cursor.getString(nameIndex)
                val sizeIndex = cursor.getColumnIndex(OpenableColumns.SIZE)
                if (sizeIndex >= 0 && !cursor.isNull(sizeIndex)) size = cursor.getLong(sizeIndex)
            }
        }
        return Pair(name, size)
    }

    private fun sanitizeFilename(name: String): String {
        val cleaned = name.replace(Regex("""[\\/:*?"<>|]"""), "_").trim()
        return cleaned.ifEmpty { "shared-file" }
    }

    // The size of a file by this name in Downloads, if there is one: since Android 10, only the
    // ones this app saved can be seen.
    // A copy of this file in Downloads: by its name, or the "name (n).ext" Android gives a second
    // copy, and its size. Its URI opens it (none before Android 10). Since Android 10 only the
    // ones this app saved can be seen.
    private fun findInDownloads(filename: String, size: Long): Map<String, Any?>? {
        val dot = filename.lastIndexOf('.')
        val stem = if (dot > 0) filename.substring(0, dot) else filename
        val ext = if (dot > 0) filename.substring(dot) else ""
        fun isCopy(name: String) = name == filename ||
            (name.startsWith("$stem (") && name.endsWith(")$ext") &&
                name.substring(stem.length + 2, name.length - ext.length - 1).all { it.isDigit() })
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            contentResolver.query(
                MediaStore.Downloads.EXTERNAL_CONTENT_URI,
                arrayOf(MediaStore.Downloads._ID, MediaStore.Downloads.DISPLAY_NAME, MediaStore.Downloads.SIZE),
                "${MediaStore.Downloads.SIZE} = ? AND ${MediaStore.Downloads.IS_PENDING} = 0",
                arrayOf(size.toString()),
                "${MediaStore.Downloads.DATE_ADDED} DESC"
            )?.use { cursor ->
                while (cursor.moveToNext()) {
                    if (!isCopy(cursor.getString(1) ?: continue)) continue
                    val uri = android.content.ContentUris.withAppendedId(
                        MediaStore.Downloads.EXTERNAL_CONTENT_URI, cursor.getLong(0)
                    )
                    return mapOf("size" to cursor.getLong(2), "uri" to uri.toString())
                }
            }
            return null
        }
        @Suppress("DEPRECATION")
        val dir = Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS)
        val match = dir.listFiles()?.firstOrNull { isCopy(it.name) && it.length() == size } ?: return null
        return mapOf("size" to match.length(), "uri" to null)
    }

    // A file's type, for the app that opens it: what Android knows of it, else its extension.
    private fun mimeTypeOf(uri: android.net.Uri, name: String): String =
        contentResolver.getType(uri)
            ?: android.webkit.MimeTypeMap.getSingleton()
                .getMimeTypeFromExtension(name.substringAfterLast('.', "").lowercase())
            ?: "*/*"

    private fun saveToDownloads(filename: String, bytes: ByteArray): Pair<String, String?> {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val mime = getMimeType(filename)
            val values = ContentValues().apply {
                put(MediaStore.Downloads.DISPLAY_NAME, filename)
                put(MediaStore.Downloads.MIME_TYPE, mime)
                put(MediaStore.Downloads.IS_PENDING, 1)
            }
            val uri = contentResolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
                ?: throw Exception("MediaStore insert failed")
            contentResolver.openOutputStream(uri)?.use { it.write(bytes) }
                ?: throw Exception("Failed to open output stream")
            values.clear()
            values.put(MediaStore.Downloads.IS_PENDING, 0)
            contentResolver.update(uri, values, null, null)
            // Android names a second copy "name (1).ext": the name it actually got.
            val saved = contentResolver.query(uri, arrayOf(MediaStore.Downloads.DISPLAY_NAME), null, null, null)
                ?.use { if (it.moveToFirst()) it.getString(0) else null } ?: filename
            Pair("Downloads/$saved", uri.toString())
        } else {
            @Suppress("DEPRECATION")
            val dir = Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS)
            dir.mkdirs()
            var target = File(dir, filename)
            if (target.exists()) {
                val dot = filename.lastIndexOf('.')
                val stem = if (dot > 0) filename.substring(0, dot) else filename
                val ext = if (dot > 0) filename.substring(dot) else ""
                var n = 1
                while (target.exists()) { target = File(dir, "$stem ($n)$ext"); n++ }
            }
            target.writeBytes(bytes)
            // Before Android 10 there's no content URI to open it by: its notice opens Downloads.
            Pair(target.absolutePath, null)
        }
    }

    private fun getMimeType(filename: String): String = when (filename.substringAfterLast('.', "").lowercase()) {
        "jpg", "jpeg" -> "image/jpeg"
        "png" -> "image/png"
        "gif" -> "image/gif"
        "webp" -> "image/webp"
        "svg" -> "image/svg+xml"
        "pdf" -> "application/pdf"
        "mp4", "m4v" -> "video/mp4"
        "mkv" -> "video/x-matroska"
        "mov" -> "video/quicktime"
        "avi" -> "video/x-msvideo"
        "mp3" -> "audio/mpeg"
        "wav" -> "audio/wav"
        "ogg" -> "audio/ogg"
        "flac" -> "audio/flac"
        "aac", "m4a" -> "audio/aac"
        "txt", "md", "log" -> "text/plain"
        "json" -> "application/json"
        "xml" -> "application/xml"
        "html", "htm" -> "text/html"
        "zip" -> "application/zip"
        "gz" -> "application/gzip"
        "tar" -> "application/x-tar"
        "apk" -> "application/vnd.android.package-archive"
        else -> "application/octet-stream"
    }

    private fun ensureNotificationChannel() = AppNotification.ensureChannel(this)

    private fun showNotification(content: AppNotification.Content) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), notifId)
        }
        AppNotification.show(this, content)
    }

    private fun hideNotification() = AppNotification.hide(this)

    private var pendingOpenTarget: Map<String, String>? = null

    companion object {
        const val ENGINE_ID = "deskconn_main"

        // Whether Dart has asked for the launch's shared files, so it is
        // listening for later ones; until then a share waits in
        // pendingSharedFiles. It belongs to the cached engine, which outlives
        // any one activity. There is only ever one MainActivity (singleTask: a
        // second one would take the engine and leave this one black), so later
        // shares arrive in onNewIntent.
        private var dartAskedForShares = false

        // Whether Dart has asked for a tapped notification's target, so it hears of later taps:
        // kept with the cached engine, like dartAskedForShares.
        private var dartAskedForOpenTarget = false
        private const val SHARE_PENDING = "share_pending"
    }
}
