package io.github.yogeshsingh2672000.mdm

import android.content.Context
import android.content.Intent
import android.os.Bundle
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor

/**
 * The app's screen. Its Flutter engine outlives it: when the screen closes
 * (for example after swiping MDM away), downloads keep running in the
 * background service and the next screen reattaches to the same engine.
 */
class MainActivity : FlutterActivity() {
    companion object {
        private const val ENGINE_ID = "mdm"
    }

    override fun provideFlutterEngine(context: Context): FlutterEngine {
        val cache = FlutterEngineCache.getInstance()
        cache.get(ENGINE_ID)?.let { return it }
        val engine = FlutterEngine(context.applicationContext)
        engine.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint.createDefault())
        cache.put(ENGINE_ID, engine)
        return engine
    }

    override fun shouldDestroyEngineWithHost(): Boolean = false

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MdmPlatform.attach(flutterEngine, applicationContext).activity = this
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        MdmPlatform.instance?.let { if (it.activity === this) it.activity = null }
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        ShareActivity.textFrom(intent)?.let { MdmPlatform.share(it) }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        ShareActivity.textFrom(intent)?.let { MdmPlatform.share(it) }
    }

    @Deprecated("Deprecated in Android, still how plain activities get permission results")
    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        MdmPlatform.instance?.onPermissionResult(requestCode, grantResults)
    }
}
