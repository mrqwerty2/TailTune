package dev.tailtune.standalone

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import java.security.KeyStore
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

internal fun isMetadataPIN(pin: String) = pin.length in 4..6 && pin.all { it in '0'..'9' }

internal fun newMetadataPIN(random: () -> Int = { SecureRandom().nextInt(1_000_000) }): String =
    random().toString().padStart(6, '0')

internal fun initialMetadataPIN(hasStoredPIN: Boolean, generate: () -> String = { newMetadataPIN() }): String? =
    if (hasStoredPIN) null else generate()

internal fun metadataSecret(): String =
    Base64.getUrlEncoder().withoutPadding().encodeToString(ByteArray(32).also(SecureRandom()::nextBytes))

/** The challenge is issued only through the authenticated BLE characteristic. */
internal class MetadataPairingWindow(private val now: () -> Long, private val random: () -> String = ::metadataSecret) {
    private var expiresAt = 0L
    private var nextWindowAt = 0L
    private var remaining = 0
    private var challenge: String? = null

    @Synchronized fun open(): String? {
        val time = now()
        if (time < expiresAt) return challenge.takeIf { remaining > 0 }
        if (time < nextWindowAt) return null
        expiresAt = time + 120_000
        nextWindowAt = time + 300_000
        remaining = 5
        return random().also { challenge = it }
    }

    @Synchronized fun close() {
        expiresAt = 0L
        remaining = 0
        challenge = null
    }

    enum class Result { CLOSED, LOCKED, ACCEPTED }

    @Synchronized fun claim(proof: String?): Result {
        val time = now()
        if (time >= expiresAt || remaining == 0) return if (time < nextWindowAt) Result.LOCKED else Result.CLOSED
        if (!isCurrent(proof)) return Result.CLOSED
        remaining--
        return Result.ACCEPTED
    }

    @Synchronized fun isCurrent(proof: String?): Boolean {
        val expected = challenge ?: return false
        return now() < expiresAt && proof != null && MessageDigest.isEqual(
            proof.toByteArray(Charsets.US_ASCII), expected.toByteArray(Charsets.US_ASCII),
        )
    }
}

internal class MetadataPairing(context: Context) {
    private val settings = context.getSharedPreferences("metadata_pairing", Context.MODE_PRIVATE)
    private var cachedToken: Pair<String, String>? = null
    val token: String? get() = synchronized(storageLock) {
        val value = settings.getString("encrypted-token", null) ?: return@synchronized null
        cachedToken?.takeIf { it.first == value }?.second ?: unseal("token", value)?.also {
            cachedToken = value to it
        }
    }
    val canVerifyPIN: Boolean get() = settings.contains("encrypted-pin")
    val hasPIN: Boolean get() = settings.contains("encrypted-pin") || settings.contains("pin-verifier")
    fun displayedPIN(): String? = settings.getString("encrypted-pin", null)?.let { unseal("pin", it) }
    var endpoint: String?
        get() = settings.getString("endpoint", null)
        set(value) { settings.edit().putString("endpoint", value).apply() }
    var status: String
        get() = settings.getString("status", "disabled") ?: "disabled"
        set(value) { settings.edit().putString("status", value).apply() }

    fun initialize() = synchronized(storageLock) {
        val pin = initialMetadataPIN(hasPIN)
        if (pin != null && !configure(pin)) return@synchronized
        ensureToken()
    }

    private fun ensureToken() {
        if (settings.contains("encrypted-token")) return
        val legacy = settings.getString("token", null)
        val value = legacy ?: metadataSecret()
        runCatching {
            settings.edit().putString("encrypted-token", seal("token", value)).remove("token").commit()
        }
    }

    fun revokeTrustedDevices(): Boolean = synchronized(storageLock) {
        runCatching {
            settings.edit().putString("encrypted-token", seal("token", metadataSecret())).remove("token")
                .remove("lastPairing").remove("authentication").commit()
        }.getOrDefault(false)
    }

    fun configure(pin: String): Boolean = synchronized(storageLock) {
        if (!isMetadataPIN(pin)) return@synchronized false
        runCatching {
            settings.edit().putString("encrypted-pin", seal("pin", pin)).remove("pin-verifier").commit()
        }.getOrDefault(false)
    }

    private fun key(create: Boolean): SecretKey {
        val alias = "tailtune-metadata-pairing-storage-v2"
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        return store.getKey(alias, null) as? SecretKey ?: run {
            check(create)
            KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").apply {
                init(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                    .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                    .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).build())
            }.generateKey()
        }
    }

    private fun seal(field: String, text: String): String = MetadataSecretEnvelope.seal(key(true), field, text)

    private fun unseal(field: String, text: String): String? = runCatching {
        MetadataSecretEnvelope.open(key(false), field, text)
    }.getOrNull()

    var lastPairing: String?
        get() = settings.getString("lastPairing", null)
        set(value) { settings.edit().putString("lastPairing", value).apply() }
    var authentication: String?
        get() = settings.getString("authentication", null)
        set(value) { if (authentication != value) settings.edit().putString("authentication", value).apply() }

    fun listeningAddress(): String? = endpoint?.substringBeforeLast(':')

    companion object {
        private val storageLock = Any()
    }
}


internal object MetadataSecretEnvelope {
    private const val IV_LENGTH = 12

    fun seal(key: SecretKey, field: String, text: String): String = Cipher.getInstance("AES/GCM/NoPadding").run {
        init(Cipher.ENCRYPT_MODE, key)
        updateAAD(field.toByteArray(Charsets.US_ASCII))
        val ciphertext = doFinal(text.toByteArray(Charsets.US_ASCII))
        require(iv.size == IV_LENGTH)
        Base64.getEncoder().encodeToString(iv + ciphertext)
    }

    fun open(key: SecretKey, field: String, text: String): String = Cipher.getInstance("AES/GCM/NoPadding").run {
        val bytes = Base64.getDecoder().decode(text)
        require(bytes.size >= IV_LENGTH + 16)
        init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, bytes, 0, IV_LENGTH))
        updateAAD(field.toByteArray(Charsets.US_ASCII))
        doFinal(bytes, IV_LENGTH, bytes.size - IV_LENGTH).toString(Charsets.US_ASCII)
    }
}
