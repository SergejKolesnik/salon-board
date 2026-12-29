package PACKAGE_NAME

import android.app.Activity
import android.content.Intent
import android.os.Build
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.SecretKeyFactory
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.PBEKeySpec
import javax.crypto.spec.SecretKeySpec

/** Writes only authenticated ciphertext through the Android document picker. */
class PhoneBackup(private val activity: Activity) {
    private var reply: MethodChannel.Result? = null
    private var encrypted: ByteArray? = null
    private val request = 48127

    fun start(call: MethodCall, result: MethodChannel.Result) {
        val password = call.argument<String>("password")
        val data = call.argument<ByteArray>("data")
        if (reply != null || password == null || password.length < 12 || data == null ||
            Build.VERSION.SDK_INT < 26) {
            result.error("unavailable", "Backup unavailable", null)
            return
        }
        reply = result
        Thread {
            try {
                val random = SecureRandom()
                val salt = ByteArray(16).also(random::nextBytes)
                val nonce = ByteArray(12).also(random::nextBytes)
                val spec = PBEKeySpec(password.toCharArray(), salt, 600000, 256)
                val key = SecretKeyFactory.getInstance("PBKDF2WithHmacSHA256").generateSecret(spec)
                spec.clearPassword()
                val cipher = Cipher.getInstance("AES/GCM/NoPadding")
                cipher.init(Cipher.ENCRYPT_MODE, SecretKeySpec(key.encoded, "AES"), GCMParameterSpec(128, nonce))
                val bytes = "BB01".toByteArray() + salt + nonce + cipher.doFinal(data)
                activity.runOnUiThread {
                    if (activity.isDestroyed) return@runOnUiThread
                    encrypted = bytes
                    try {
                        activity.startActivityForResult(Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                            addCategory(Intent.CATEGORY_OPENABLE)
                            type = "application/octet-stream"
                            putExtra(Intent.EXTRA_TITLE, "BodyBalance-${System.currentTimeMillis()}.bbak")
                        }, request)
                    } catch (_: Exception) { finish("failed") }
                }
            } catch (_: Exception) { activity.runOnUiThread { finish("failed") } }
        }.start()
    }

    fun handle(code: Int, status: Int, intent: Intent?): Boolean {
        if (code != request || reply == null) return false
        val uri = intent?.data
        val bytes = encrypted
        if (status != Activity.RESULT_OK || uri == null || bytes == null) {
            finish("cancelled")
            return true
        }
        Thread {
            val outcome = try {
                val provider = activity.contentResolver
                require(uri.scheme == "content")
                requireNotNull(provider.openOutputStream(uri, "wt")).use { it.write(bytes) }
                requireNotNull(provider.openInputStream(uri)).use {
                    val copy = ByteArray(bytes.size)
                    java.io.DataInputStream(it).readFully(copy)
                    check(it.read() == -1 && bytes.contentEquals(copy))
                }
                "verified"
            } catch (_: Exception) { "failed" }
            activity.runOnUiThread { finish(outcome) }
        }.start()
        return true
    }

    private fun finish(outcome: String) {
        encrypted = null
        reply?.success(outcome)
        reply = null
    }
}
