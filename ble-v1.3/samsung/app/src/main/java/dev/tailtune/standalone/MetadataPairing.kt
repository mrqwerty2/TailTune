package dev.tailtune.standalone

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import java.security.KeyStore
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Base64
import javax.crypto.KeyGenerator
import javax.crypto.Mac
import javax.crypto.SecretKey

internal fun isMetadataPIN(pin: String) = pin.length == 4 && pin.all { it in '0'..'9' }

/** Only a local user action opens the window. Restarting the service closes it. */
internal class MetadataPairingWindow(private val now: () -> Long) {
    private var expiresAt = 0L
    private var nextWindowAt = 0L
    private var remaining = 0

    @Synchronized fun open(): Boolean {
        val time = now()
        if (time < expiresAt) return remaining > 0
        if (time < nextWindowAt) return false
        expiresAt = time + 120_000
        nextWindowAt = time + 300_000
        remaining = 5
        return true
    }

    @Synchronized fun close() {
        expiresAt = 0L
        remaining = 0
    }

    enum class Result { CLOSED, LOCKED, INVALID, ACCEPTED }

    @Synchronized fun state(): Result {
        val time = now()
        if (time < expiresAt && remaining > 0) return Result.ACCEPTED
        return if (time < nextWindowAt) Result.LOCKED else Result.CLOSED
    }

    @Synchronized fun authorize(verify: () -> Boolean): Result {
        val current = state()
        if (current != Result.ACCEPTED) return current
        remaining--
        if (!verify()) return Result.INVALID
        close()
        return Result.ACCEPTED
    }
}

internal class MetadataPairing(context: Context) {
    private val settings = context.getSharedPreferences("metadata_pairing", Context.MODE_PRIVATE)
    val token: String? get() = settings.getString("token", null)
    val hasPIN: Boolean get() = settings.contains("pin-verifier")
    var endpoint: String?
        get() = settings.getString("endpoint", null)
        set(value) { settings.edit().putString("endpoint", value).apply() }
    var status: String
        get() = settings.getString("status", "disabled") ?: "disabled"
        set(value) { settings.edit().putString("status", value).apply() }

    fun ensureToken() {
        if (token != null) return
        val random = ByteArray(32).also(SecureRandom()::nextBytes)
        settings.edit().putString("token", Base64.getUrlEncoder().withoutPadding().encodeToString(random)).apply()
    }

    fun configure(pin: String): Boolean {
        if (!isMetadataPIN(pin)) return false
        return runCatching {
            val verifier = Base64.getEncoder().encodeToString(digest(pin, create = true))
            settings.edit().putString("pin-verifier", verifier).commit()
        }.getOrDefault(false)
    }

    fun matches(pin: String): Boolean {
        if (!isMetadataPIN(pin)) return false
        val stored = settings.getString("pin-verifier", null) ?: return false
        return runCatching {
            MessageDigest.isEqual(Base64.getDecoder().decode(stored), digest(pin, create = false))
        }.getOrDefault(false)
    }

    private fun digest(pin: String, create: Boolean): ByteArray {
        val alias = "tailtune-metadata-pairing-pin-v1"
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        val key = store.getKey(alias, null) as? SecretKey ?: run {
            check(create)
            KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_HMAC_SHA256, "AndroidKeyStore").apply {
                init(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_SIGN)
                    .setDigests(KeyProperties.DIGEST_SHA256).build())
            }.generateKey()
        }
        return Mac.getInstance("HmacSHA256").apply { init(key) }.doFinal(pin.toByteArray(Charsets.US_ASCII))
    }

    fun disable() {
        settings.edit().remove("token").remove("endpoint").remove("pin-verifier")
            .remove("lastPairing").remove("authentication").putString("status", "disabled").apply()
    }

    var lastPairing: String?
        get() = settings.getString("lastPairing", null)
        set(value) { settings.edit().putString("lastPairing", value).apply() }
    var authentication: String?
        get() = settings.getString("authentication", null)
        set(value) { if (authentication != value) settings.edit().putString("authentication", value).apply() }

    fun listeningAddress(): String? = endpoint?.substringBeforeLast(':')

    fun code(): String? = token?.let { secret -> endpoint?.let { "TT14.$it.$secret" } }
    fun descriptor(): String? = endpoint?.let { "TT14P.$it" }
}
