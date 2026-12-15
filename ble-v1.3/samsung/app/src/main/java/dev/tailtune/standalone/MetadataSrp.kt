package dev.tailtune.standalone

import java.math.BigInteger
import java.security.MessageDigest
import java.security.SecureRandom

/** SRP-6a, RFC 5054 2048-bit group, SHA-256, with padded keys and proofs. */
internal object MetadataSrp {
    private val modulus = BigInteger(
        "AC6BDB41324A9A9BF166DE5E1389582FAF72B6651987EE07FC3192943DB56050" +
        "A37329CBB4A099ED8193E0757767A13DD52312AB4B03310DCD7F48A9DA04FD50" +
        "E8083969EDB767B0CF6095179A163AB3661A05FBD5FAAAE82918A9962F0B93B8" +
        "55F97993EC975EEAA80D740ADBF4FF747359D041D5C33EA71D281E446B14773B" +
        "CA97B43A23FB801676BD207A436C6481F1D2B9078717461A5B9D32E688F87748" +
        "544523B524B0D57D5EA77A2775D2ECFA032CFBDBF52FB3786160279004E57AE6" +
        "AF874E7303CE53299CCC041C7BC308D82A5698F3A8D0C38271AE35F8E9DBFBB6" +
        "94B5C803D89F7AE435DE236D525F54759B65E372FCD68EF20FA7111F9E4AFF73",
        16,
    )
    private val generator = BigInteger.valueOf(2)
    private const val width = 256
    private val multiplier = number(hash(pad(modulus), pad(generator)))
    private val groupProof = hash(pad(modulus)).zip(hash(pad(generator))) { a, b ->
        (a.toInt() xor b.toInt()).toByte()
    }.toByteArray()

    data class Attempt(
        val id: String,
        val salt: ByteArray,
        val publicKey: ByteArray,
        private val expectedProof: ByteArray,
        private val key: ByteArray,
        private val clientKey: ByteArray,
    ) {
        fun finish(proof: ByteArray): ByteArray? =
            if (MessageDigest.isEqual(expectedProof, proof)) hash(clientKey, expectedProof, key) else null
    }

    fun start(
        username: String, pin: String, publicKey: ByteArray, random: SecureRandom = SecureRandom(),
    ): Attempt? {
        val salt = ByteArray(16).also(random::nextBytes)
        var exponent: BigInteger
        do { exponent = BigInteger(256, random) } while (exponent.signum() == 0)
        return start(username, pin, publicKey, salt, exponent)
    }

    internal fun start(
        username: String, pin: String, publicKey: ByteArray, salt: ByteArray, exponent: BigInteger,
    ): Attempt? {
        if (publicKey.size != width || salt.size != 16) return null
        val a = number(publicKey)
        if (a.signum() <= 0 || a >= modulus) return null
        val x = number(hash(salt, hash("$username:$pin".toByteArray(Charsets.US_ASCII))))
        val verifier = generator.modPow(x, modulus)
        val b = (multiplier * verifier + generator.modPow(exponent, modulus)).mod(modulus)
        if (b.signum() == 0) return null
        val serverKey = pad(b)
        val u = number(hash(publicKey, serverKey))
        if (u.signum() == 0) return null
        val key = hash(pad((a * verifier.modPow(u, modulus)).modPow(exponent, modulus)))
        val proof = hash(groupProof, hash(username.toByteArray(Charsets.US_ASCII)), salt, publicKey, serverKey, key)
        return Attempt(metadataSecret(), salt, serverKey, proof, key, publicKey)
    }

    fun username(fingerprint: String, challenge: String) = "TailTune:$fingerprint:$challenge"

    private fun hash(vararg parts: ByteArray): ByteArray = MessageDigest.getInstance("SHA-256").run {
        parts.forEach(::update)
        digest()
    }

    private fun number(bytes: ByteArray) = BigInteger(1, bytes)

    private fun pad(value: BigInteger): ByteArray {
        val bytes = value.toByteArray()
        if (bytes.size > width) return bytes.copyOfRange(bytes.size - width, bytes.size)
        return ByteArray(width - bytes.size) + bytes
    }
}
