package io.github.yogeshsingh2672000.mdm

import android.Manifest
import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.MediaScannerConnection
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.os.StatFs
import android.util.Log
import androidx.core.content.FileProvider
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.Executors
import javax.crypto.Cipher
import javax.crypto.spec.IvParameterSpec
import javax.crypto.spec.SecretKeySpec

/** The native half of MDM's `mdm/platform` channel (see platform_bridge.dart). */
class MdmPlatform private constructor(
    private val app: Context,
    engine: FlutterEngine,
) : MethodChannel.MethodCallHandler {
    companion object {
        private const val REQUEST_NOTIFICATIONS = 41
        private const val REQUEST_STORAGE = 42

        var instance: MdmPlatform? = null
            private set

        @Volatile private var pendingShare: String? = null

        fun attach(engine: FlutterEngine, context: Context): MdmPlatform =
            instance ?: MdmPlatform(context.applicationContext, engine).also { instance = it }

        /** Hands shared text to Flutter, now if it's listening, else when it asks. */
        fun share(text: String) {
            pendingShare = text
            instance?.deliverShare()
        }
    }

    private val channel = MethodChannel(engine.dartExecutor.binaryMessenger, "mdm/platform")
    private val main = Handler(Looper.getMainLooper())
    private var dartReady = false
    private var pendingPermission: Pair<Int, MethodChannel.Result>? = null
    private val media = MediaTools(app) { id, percent, eta, line ->
        main.post {
            channel.invokeMethod(
                "ytdlpProgress",
                mapOf("id" to id, "percent" to percent.toDouble(), "eta" to eta, "line" to line),
            )
        }
    }

    /** Runs [work] on MediaTools' background thread and answers [result] on the main thread. */
    private fun mediaCall(result: MethodChannel.Result, work: () -> Any?) {
        media.background(work) { outcome ->
            main.post {
                outcome.fold(
                    onSuccess = { result.success(it) },
                    onFailure = {
                        Log.e("MDM", "media call failed", it)
                        result.error("media", describe(it), null)
                    },
                )
            }
        }
    }

    /** The screen currently showing MDM (needed to ask for permissions). */
    var activity: Activity? = null

    init {
        channel.setMethodCallHandler(this)
    }

    private fun deliverShare() {
        main.post {
            if (!dartReady) return@post
            val text = pendingShare ?: return@post
            pendingShare = null
            channel.invokeMethod("sharedText", text)
        }
    }

    /**
     * A failure in words: the message, or else the error's type, and the cause's
     * message too. (In release builds class names are shortened, so a bare type
     * name like "sg" tells the user nothing.)
     */
    private fun describe(error: Throwable): String {
        val parts = mutableListOf<String>()
        var e: Throwable? = error
        while (e != null && parts.size < 3) {
            val text = e.message?.trim()?.takeIf { it.isNotEmpty() }
            parts.add(text ?: e.javaClass.simpleName.ifEmpty { "error" })
            e = e.cause
        }
        return parts.distinct().joinToString("\n").takeLast(2000)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "downloadDir" -> result.success(downloadDir().absolutePath)
            "appDataDir" -> result.success(app.filesDir.absolutePath)
            "freeSpace" -> result.success(freeSpace(call.argument<String>("path")))
            "initialSharedText" -> {
                dartReady = true
                val text = pendingShare
                pendingShare = null
                result.success(text)
            }
            "requestNotifications" -> requestPermission(
                REQUEST_NOTIFICATIONS,
                if (Build.VERSION.SDK_INT >= 33) Manifest.permission.POST_NOTIFICATIONS else null,
                result,
            )
            "requestStorage" -> requestPermission(
                REQUEST_STORAGE,
                if (Build.VERSION.SDK_INT < 30) Manifest.permission.WRITE_EXTERNAL_STORAGE else null,
                result,
            )
            "serviceUpdate" -> {
                DownloadService.update(
                    app,
                    call.argument<String>("title") ?: "MDM",
                    call.argument<String>("text") ?: "",
                    call.argument<Int>("progress"),
                )
                result.success(null)
            }
            "serviceStop" -> {
                DownloadService.stop(app)
                result.success(null)
            }
            // Back on the main screen: keep MDM's screen and hide it, like apps
            // opened from the icon do, instead of closing it.
            "moveToBack" -> result.success(activity?.moveTaskToBack(true) ?: false)
            "notify" -> {
                Notifications.done(
                    app,
                    call.argument<Int>("id") ?: 0,
                    call.argument<String>("title") ?: "",
                    call.argument<String>("text") ?: "",
                )
                result.success(null)
            }
            "scanFile" -> {
                call.argument<String>("path")?.let { MediaScannerConnection.scanFile(app, arrayOf(it), null, null) }
                result.success(null)
            }
            "openFile" -> result.success(
                openFile(call.argument<String>("path") ?: "", call.argument<String>("mime") ?: "*/*"),
            )
            "shareFile" -> {
                shareFile(call.argument<String>("path") ?: "", call.argument<String>("mime") ?: "*/*")
                result.success(null)
            }
            "extract" -> mediaCall(result) {
                media.extract(
                    call.argument<String>("url") ?: "",
                    call.argument<Map<String, String>>("headers") ?: emptyMap(),
                    call.argument<String>("cookies"),
                )
            }
            "ytdlpDownload" -> mediaCall(result) {
                media.download(
                    id = call.argument<String>("id") ?: "",
                    url = call.argument<String>("url") ?: "",
                    format = call.argument<String>("format") ?: "best",
                    output = call.argument<String>("output") ?: "",
                    headers = call.argument<Map<String, String>>("headers") ?: emptyMap(),
                    cookies = call.argument<String>("cookies"),
                    mergeFormat = call.argument<String>("merge"),
                )
            }
            "aesDecrypt" -> aesDecrypt(call, result)
            "ytdlpCancel" -> result.success(media.cancel(call.argument<String>("id") ?: ""))
            "ffmpeg" -> mediaCall(result) { media.ffmpeg(call.argument<List<String>>("args") ?: emptyList()) }
            "ytdlpUpdate" -> mediaCall(result) { media.update() }
            "ytdlpVersion" -> mediaCall(result) { media.version() }
            "partsDir" -> result.success(
                File(app.getExternalFilesDir(null) ?: app.filesDir, "parts").apply { mkdirs() }.absolutePath,
            )
            else -> result.notImplemented()
        }
    }

    /**
     * AES-128-CBC for encrypted stream pieces. Android's crypto uses the
     * processor's AES instructions: hundreds of MB/s, where Dart code manages
     * a few dozen. Padding is left for the caller to check.
     */
    private fun aesDecrypt(call: MethodCall, result: MethodChannel.Result) {
        val data = call.argument<ByteArray>("data")
        val key = call.argument<ByteArray>("key")
        val iv = call.argument<ByteArray>("iv")
        if (data == null || key == null || iv == null) {
            result.error("aes", "missing data, key or iv", null)
            return
        }
        if (!aesUsed) {
            aesUsed = true
            Log.i("MDM", "Decrypting stream pieces with Android's AES")
        }
        crypto.execute {
            val out = runCatching {
                Cipher.getInstance("AES/CBC/NoPadding")
                    .apply { init(Cipher.DECRYPT_MODE, SecretKeySpec(key, "AES"), IvParameterSpec(iv)) }
                    .doFinal(data)
            }
            main.post { out.fold({ result.success(it) }, { result.error("aes", it.message, null) }) }
        }
    }

    private val crypto = Executors.newFixedThreadPool(2)
    private var aesUsed = false

    /** Download/MDM when MDM may write there, else a folder in MDM's own storage. */
    private fun downloadDir(): File {
        val canUsePublic = Build.VERSION.SDK_INT >= 30 ||
            app.checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) == PackageManager.PERMISSION_GRANTED
        if (canUsePublic) {
            @Suppress("DEPRECATION")
            val dir = File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS), "MDM")
            if (writable(dir)) return dir
        }
        val own = File(app.getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS) ?: app.filesDir, "MDM")
        own.mkdirs()
        return own
    }

    private fun writable(dir: File): Boolean = try {
        dir.mkdirs()
        val probe = File(dir, ".mdm-write-test")
        probe.writeText("")
        probe.delete()
        true
    } catch (e: Exception) {
        false
    }

    private fun freeSpace(path: String?): Long? {
        var dir: File? = path?.let { File(it) }
        while (dir != null && !dir.exists()) dir = dir.parentFile
        return try {
            StatFs((dir ?: app.filesDir).absolutePath).availableBytes
        } catch (e: Exception) {
            null
        }
    }

    private fun requestPermission(code: Int, permission: String?, result: MethodChannel.Result) {
        if (permission == null || app.checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED) {
            result.success(true)
            return
        }
        val screen = activity
        if (screen == null) {
            result.success(false)
            return
        }
        pendingPermission?.second?.success(false)
        pendingPermission = code to result
        screen.requestPermissions(arrayOf(permission), code)
    }

    fun onPermissionResult(code: Int, grants: IntArray) {
        val pending = pendingPermission ?: return
        if (pending.first != code) return
        pendingPermission = null
        pending.second.success(grants.isNotEmpty() && grants[0] == PackageManager.PERMISSION_GRANTED)
    }

    private fun uriFor(path: String): Uri =
        FileProvider.getUriForFile(app, "${app.packageName}.files", File(path))

    /**
     * Opens [path] in another app. When no app claims the exact type (.ts as
     * video/mp2t, for one), asks again for the general kind (video/…), which
     * more players accept.
     */
    private fun openFile(path: String, mime: String): Boolean {
        val general = mime.substringBefore('/') + "/*"
        for (type in listOf(mime, general).distinct()) {
            try {
                val intent = Intent(Intent.ACTION_VIEW)
                    .setDataAndType(uriFor(path), type)
                    .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
                app.startActivity(intent)
                return true
            } catch (e: ActivityNotFoundException) {
                // Try the general type next.
            } catch (e: IllegalArgumentException) {
                return false
            }
        }
        return false
    }

    private fun shareFile(path: String, mime: String) {
        try {
            val send = Intent(Intent.ACTION_SEND)
                .setType(mime)
                .putExtra(Intent.EXTRA_STREAM, uriFor(path))
                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            app.startActivity(
                Intent.createChooser(send, null).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            )
        } catch (e: Exception) {
            // Nothing can share it.
        }
    }
}
