package io.github.yogeshsingh2672000.mdm

import android.app.Activity
import android.content.Intent
import android.os.Bundle

/**
 * Receives "Share → MDM" from other apps: passes the shared text on, brings MDM
 * to the front and closes itself straight away.
 */
class ShareActivity : Activity() {
    companion object {
        /** The text of a share intent, or null when [intent] isn't one. */
        fun textFrom(intent: Intent?): String? {
            if (intent?.action != Intent.ACTION_SEND) return null
            val text = intent.getStringExtra(Intent.EXTRA_TEXT) ?: return null
            val subject = intent.getStringExtra(Intent.EXTRA_SUBJECT)
            // Some apps put the link in the subject and a description in the text.
            return if (subject != null && !text.contains("http") && subject.contains("http")) subject else text
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        textFrom(intent)?.let { MdmPlatform.share(it) }
        startActivity(
            Intent(this, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_REORDER_TO_FRONT),
        )
        finish()
    }
}
