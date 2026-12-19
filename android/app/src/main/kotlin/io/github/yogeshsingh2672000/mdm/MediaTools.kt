package io.github.yogeshsingh2672000.mdm

import android.content.Context
import android.util.Log
import com.yausername.ffmpeg.FFmpeg
import com.yausername.youtubedl_android.YoutubeDL
import com.yausername.youtubedl_android.YoutubeDLRequest
import java.io.File
import java.util.concurrent.Executors
import java.util.concurrent.locks.ReentrantReadWriteLock
import kotlin.concurrent.read
import kotlin.concurrent.write

/**
 * yt-dlp (finds the video on a web page) and FFmpeg (joins picture and sound),
 * both bundled by youtubedl-android. Every call runs on a background thread.
 */
class MediaTools(
    private val app: Context,
    private val onProgress: (id: String, percent: Float, etaSeconds: Long, line: String) -> Unit,
) {
    private val pool = Executors.newCachedThreadPool()
    private var ready = false

    /**
     * yt-dlp's program file is replaced when it updates. Searches and downloads
     * share it (read lock); an update waits for them and blocks new ones (write
     * lock), so yt-dlp is never read while half-written ("bad local file header").
     */
    private val ytdlpFile = ReentrantReadWriteLock()

    private fun ensureReady() {
        synchronized(this) {
            if (!ready) {
                YoutubeDL.getInstance().init(app)
                FFmpeg.getInstance().init(app)
                ready = true
            }
        }
    }

    /** Runs [work] in the background and hands its result (or error) to [done]. */
    fun background(work: () -> Any?, done: (Result<Any?>) -> Unit) {
        pool.execute {
            done(
                runCatching {
                    ensureReady()
                    work()
                },
            )
        }
    }

    private fun YoutubeDLRequest.withHeaders(headers: Map<String, String>, cookies: String?): YoutubeDLRequest {
        for ((name, value) in headers) addOption("--add-header", "$name:$value")
        // The site's login from MDM's browser, for sites that want one.
        if (cookies != null) addOption("--cookies", cookies)
        // youtubedl-android turns yt-dlp's cache off by default. With it on, the
        // JavaScript challenge YouTube sets is solved once per player version
        // instead of for every video, which makes later links much faster.
        addOption("--cache-dir", File(app.cacheDir, "yt-dlp").absolutePath)
        return this
    }

    /** Everything yt-dlp knows about [url], as its JSON text. */
    fun extract(url: String, headers: Map<String, String>, cookies: String?): String {
        val request = YoutubeDLRequest(url)
            .addOption("--dump-single-json")
            .addOption("--no-playlist")
            .withHeaders(headers, cookies)
        val response = ytdlpFile.read { YoutubeDL.getInstance().execute(request, null, null) }
        // yt-dlp's warnings (a failed YouTube challenge means slowed-down links), for adb logcat.
        Log.i("MDM", "yt-dlp looked up the link in ${response.elapsedTime} ms")
        if (response.err.isNotBlank()) Log.w("MDM", "yt-dlp: ${response.err.takeLast(3000)}")
        return response.out
    }

    /**
     * Lets yt-dlp download [format] itself: for streams made of many small
     * pieces (HLS/DASH), which it fetches 8 at a time. Resumes where it stopped.
     */
    fun download(
        id: String,
        url: String,
        format: String,
        output: String,
        headers: Map<String, String>,
        cookies: String?,
        mergeFormat: String?,
    ): String {
        val request = YoutubeDLRequest(url)
            .addOption("-f", format)
            .addOption("-o", output)
            .addOption("--no-playlist")
            .addOption("--continue")
            .addOption("--newline")
            .addOption("--concurrent-fragments", 8)
            // Servers answer "slow down" (429/503) to busy downloads: wait longer
            // each time instead of retrying at once, and stop rather than leave a
            // gap in the video (MDM resumes the download).
            .addOption("--fragment-retries", 15)
            .addOption("--retry-sleep", "fragment:exp=1:30")
            .addOption("--retry-sleep", "http:exp=1:30")
            .addOption("--abort-on-unavailable-fragments")
            .withHeaders(headers, cookies)
        if (mergeFormat != null) request.addOption("--merge-output-format", mergeFormat)
        ytdlpFile.read {
            YoutubeDL.getInstance().execute(request, id, false) { percent, eta, line ->
                onProgress(id, percent, eta, line)
            }
        }
        return output
    }

    fun cancel(id: String): Boolean = YoutubeDL.getInstance().destroyProcessById(id)

    /** Runs FFmpeg with [args]. Returns its exit code and the end of its output. */
    fun ffmpeg(args: List<String>): Map<String, Any> {
        val binary = File(app.applicationInfo.nativeLibraryDir, "libffmpeg.so")
        val packages = File(app.noBackupFilesDir, "youtubedl-android/packages")
        val process = ProcessBuilder(listOf(binary.absolutePath) + args)
            .redirectErrorStream(true)
            .apply {
                environment()["LD_LIBRARY_PATH"] =
                    "${packages.absolutePath}/ffmpeg/usr/lib:${packages.absolutePath}/python/usr/lib"
            }
            .start()
        val output = process.inputStream.bufferedReader().readText()
        val code = process.waitFor()
        return mapOf("code" to code, "log" to output.takeLast(4000))
    }

    /** Updates yt-dlp to its newest release; returns DONE or ALREADY_UP_TO_DATE. */
    fun update(): String = ytdlpFile.write {
        YoutubeDL.getInstance().updateYoutubeDL(app, YoutubeDL.UpdateChannel.STABLE)?.name ?: "UNKNOWN"
    }

    fun version(): String? = YoutubeDL.getInstance().version(app)
}
