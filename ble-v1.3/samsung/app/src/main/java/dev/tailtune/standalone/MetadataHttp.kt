package dev.tailtune.standalone

import java.io.InputStream
import java.net.Inet4Address
import java.security.MessageDigest

internal object MetadataHttp {
    const val PORT = 48332
    private val revision = Regex("[a-f0-9]{64}")
    private val bucketPath = Regex("/v1/bucket/(0|[1-9][0-9]?)/([a-f0-9]{64})")

    sealed interface Route {
        data object Manifest : Route
        data class Bucket(val number: Int, val revision: String) : Route
        data class Art(val id: String) : Route
    }

    data class Request(val method: String, val path: String, val authorization: String?, val etag: String?, val pairingChallenge: String?,
        val pairingPublic: String?, val pairingID: String?, val pairingProof: String?,
    )

    fun request(input: InputStream, now: () -> Long): Request? {
        val deadline = now() + 4000
        val bytes = ArrayList<Byte>(512)
        val end = byteArrayOf(13, 10, 13, 10)
        var matched = 0
        while (bytes.size < 4096 && now() < deadline) {
            val next = input.read()
            if (next < 0 || next > 126 || next < 32 && next !in 9..13) return null
            bytes.add(next.toByte())
            matched = if (next.toByte() == end[matched]) matched + 1 else if (next == 13) 1 else 0
            if (matched == end.size) {
                val lines = bytes.toByteArray().toString(Charsets.US_ASCII).split("\r\n")
                val first = lines.first().split(' ')
                if (first.size != 3 || first[2] != "HTTP/1.1") return null
                if (first[0] != "GET" && !(first[0] == "POST" && first[1] in setOf("/v1/pair/start", "/v1/pair/finish"))) return null
                val headers = mutableMapOf<String, String>()
                for (line in lines.drop(1).takeWhile { it.isNotEmpty() }) {
                    val separator = line.indexOf(':')
                    if (separator <= 0) return null
                    val name = line.substring(0, separator).lowercase(java.util.Locale.ROOT)
                    if (headers.put(name, line.substring(separator + 1).trim()) != null) return null
                }
                if ("transfer-encoding" in headers || headers["content-length"]?.let { it != "0" } == true) return null
                return Request(first[0], first[1], headers["authorization"], headers["if-none-match"], headers["x-tailtune-pairing-challenge"],
                    headers["x-tailtune-pairing-public"], headers["x-tailtune-pairing-id"], headers["x-tailtune-pairing-proof"])
            }
        }
        return null
    }

    fun authorized(expected: String?, header: String?): Boolean =
        expected != null && header != null &&
            MessageDigest.isEqual("Bearer $expected".toByteArray(Charsets.UTF_8), header.toByteArray(Charsets.UTF_8))

    fun route(path: String): Route? {
        if (path == "/v1/manifest") return Route.Manifest
        bucketPath.matchEntire(path)?.let {
            val slot = it.groupValues[1].toInt()
            if (slot in 0..63) return Route.Bucket(slot, it.groupValues[2])
        }
        if (!path.startsWith("/v1/art/")) return null
        val id = path.removePrefix("/v1/art/")
        return id.takeIf(revision::matches)?.let { Route.Art(it) }
    }

    fun isPrivate(address: Inet4Address): Boolean {
        val (first, second) = address.address.map { it.toInt() and 255 }
        return first == 10 || first == 172 && second in 16..31 || first == 192 && second == 168
    }

    fun sameSubnet(local: Inet4Address, remote: Inet4Address, prefix: Int): Boolean {
        if (prefix !in 8..30 || !isPrivate(local) || !isPrivate(remote)) return false
        val mask = -1 shl (32 - prefix)
        fun value(ip: Inet4Address) = ip.address.fold(0) { acc, octet -> (acc shl 8) or (octet.toInt() and 255) }
        return (value(local) and mask) == (value(remote) and mask)
    }
}
