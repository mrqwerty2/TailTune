package dev.tailtune.standalone

import org.junit.Assert.*
import dev.tailtune.standalone.MetadataPairingWindow.Result
import org.junit.Test

class MetadataPairingTest {
    @Test fun leadingZeroPINIsKeptAsFourASCIIDigits() {
        assertTrue(isMetadataPIN("0042"))
        for (invalid in listOf("42", "00420", " 0042", "００４２", "+042")) {
            assertFalse(isMetadataPIN(invalid))
        }
        val request = MetadataHttp.request(
            "POST /v1/pair HTTP/1.1\r\nAuthorization: TailTune-PIN 0042\r\nContent-Length: 0\r\n\r\n".byteInputStream()
        ) { 0 }
        assertEquals("POST", request?.method)
        assertEquals("TailTune-PIN 0042", request?.authorization)
        assertFalse(MetadataHttp.authorized("strong-credential", request?.authorization))
    }

    @Test fun pairingWindowIsBoundedAndCannotBeRearmedToRefillAttempts() {
        var time = 0L
        val window = MetadataPairingWindow { time }
        assertEquals(Result.CLOSED, window.authorize { false })
        assertTrue(window.open())
        repeat(5) { assertEquals(Result.INVALID, window.authorize { false }) }
        assertEquals(Result.LOCKED, window.authorize { false })
        assertFalse(window.open())
        time = 121_000
        assertFalse(window.open())
        time = 300_000
        assertTrue(window.open())
        assertEquals(Result.ACCEPTED, window.authorize { true })
        assertEquals(Result.LOCKED, window.authorize { false })
        assertFalse(window.open())
    }

    @Test fun expiredOrRestartedWindowCannotAcceptAttempts() {
        var time = 0L
        val window = MetadataPairingWindow { time }
        assertTrue(window.open())
        assertEquals(Result.CLOSED, MetadataPairingWindow { time }.authorize { true })
        time = 120_000
        assertEquals(Result.LOCKED, window.authorize { false })
        time = 300_000
        assertEquals(Result.CLOSED, window.authorize { false })
    }
}
