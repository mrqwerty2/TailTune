package dev.tailtune.standalone

import org.junit.Assert.*
import dev.tailtune.standalone.MetadataPairingWindow.Result
import org.junit.Test

class MetadataPairingTest {
    @Test fun acceptsFourToSixASCIIDigitsPreservingLeadingZeros() {
        for (valid in listOf("0042", "00042", "000042")) assertTrue(isMetadataPIN(valid))
        for (invalid in listOf("42", "0000042", " 0042", "００４２", "+042")) assertFalse(isMetadataPIN(invalid))
        assertEquals("000042", newMetadataPIN { 42 })
    }

    @Test fun initializationGeneratesOnlyForNewInstallations() {
        assertNull(initialMetadataPIN(true) { error("An existing PIN must not be rotated") })
        assertEquals("000001", initialMetadataPIN(false) { newMetadataPIN { 1 } })
        assertEquals("999999", initialMetadataPIN(false) { newMetadataPIN { 999999 } })
        assertEquals(43, metadataSecret().length)
        assertNotEquals(metadataSecret(), metadataSecret())
    }

    @Test fun restoresTheExactPINAndTokenFromEncryptedStorage() {
        val material = ByteArray(32) { it.toByte() }
        val key = javax.crypto.spec.SecretKeySpec(material, "AES")
        val token = metadataSecret()
        val storedPIN = MetadataSecretEnvelope.seal(key, "pin", "000042")
        val storedToken = MetadataSecretEnvelope.seal(key, "token", token)
        val afterRestart = javax.crypto.spec.SecretKeySpec(material.copyOf(), "AES")
        assertEquals("000042", MetadataSecretEnvelope.open(afterRestart, "pin", storedPIN))
        assertEquals(token, MetadataSecretEnvelope.open(afterRestart, "token", storedToken))
        assertThrows(javax.crypto.AEADBadTagException::class.java) {
            MetadataSecretEnvelope.open(afterRestart, "pin", storedToken)
        }
        assertNotEquals(storedPIN, MetadataSecretEnvelope.seal(key, "pin", "000042"))
    }

    @Test fun protectedBootstrapIsRequiredAndIncorrectPINAttemptsRemainBounded() {
        var time = 0L
        var next = 0
        val window = MetadataPairingWindow(now = { time }, random = { "challenge-${next++}" })
        assertEquals(Result.CLOSED, window.claim(null))
        val first = requireNotNull(window.open())
        assertEquals(first, window.open())
        repeat(5) {
            assertEquals(Result.CLOSED, window.claim("incorrect"))
            assertEquals(Result.ACCEPTED, window.claim(first))
        }
        assertEquals(Result.LOCKED, window.claim(first))
        assertNull(window.open())
        time = 300_000
        val resumed = requireNotNull(window.open())
        assertNotEquals(first, resumed)
        assertEquals(Result.CLOSED, window.claim(first))
        assertEquals(Result.ACCEPTED, window.claim(resumed))
        assertTrue(window.isCurrent(resumed))
        window.close()
        assertEquals(Result.LOCKED, window.claim(resumed))
    }

    @Test fun expiryAndRestartInvalidateTheChallenge() {
        var time = 0L
        val window = MetadataPairingWindow(now = { time })
        val challenge = requireNotNull(window.open())
        assertEquals(Result.CLOSED, MetadataPairingWindow(now = { time }).claim(challenge))
        time = 120_000
        assertEquals(Result.LOCKED, window.claim(challenge))
        time = 300_000
        assertEquals(Result.CLOSED, window.claim(challenge))
    }

    @Test fun readsChallengeFromPairingRequestWithoutGrantingMetadataAccess() {
        val request = MetadataHttp.request(
            ("POST /v1/pair/start HTTP/1.1\r\nX-TailTune-Pairing-Challenge: sample\r\n" +
                "X-TailTune-Pairing-Public: public\r\nContent-Length: 0\r\n\r\n").byteInputStream()
        ) { 0 }
        assertEquals("sample", request?.pairingChallenge)
        assertEquals("public", request?.pairingPublic)
        assertNull(request?.authorization)
    }

    @Test fun srpServerMatchesTheCrossPlatformVectorAndRejectsWrongProof() {
        val decoder = java.util.Base64.getDecoder()
        val username = MetadataSrp.username("a".repeat(64), "c".repeat(43))
        val publicKey = decoder.decode("AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAAAAA==")
        val attempt = requireNotNull(MetadataSrp.start(username, "0042", publicKey, ByteArray(16) { it.toByte() },
            java.math.BigInteger.valueOf(73)))
        assertArrayEquals(decoder.decode("TiFXsYouON9Lthn1KVzjabMxo8ltjNhcJxXkeAAnD7xNxVlQ179pDJkYvixhag8JT/3g2PhETRRrpsBo/xOnrQTrAZaciHsGx7FKMxMYDA7zlYXtPq080EBd31blak+iY/+c9iV1MiuGYA+/jeA3or1m8nzJ7mTsYvXe6JAcxVjNXAG/PfM8/zAvjbB+pwph/jiWygaQhms5MHfyCflZvmk6QfsoBbsK8s78CzhqCmo1BU8VQyol9BSGJ/+wJW/7DQU4+00+g9B1134oPIVEd6eNZ1xMVcFQ4+Docp4cLUd+Zg8oRni+8h41QFBwAt+FLJ89FhF+Qc2JaRCJVN/k7g=="), attempt.publicKey)
        assertArrayEquals(decoder.decode("K/oSVHkCyGpyltX8gbia5BSgQ0U23Qgot9Tu0mybtXM="), attempt.finish(decoder.decode("/9GTyfGpI3rOc0rhD0/9JJuL6ZNgvEtBmBrq8bsuwxE=")))
        assertNull(attempt.finish(ByteArray(32)))
        assertNull(MetadataSrp.start(username, "0042", ByteArray(256)))
    }
}
