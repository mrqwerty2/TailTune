package dev.tailtune.standalone

import java.net.Inet4Address
import java.net.InetAddress
import org.junit.Assert.*
import org.junit.Test

class MetadataHttpTest {
    @Test fun parsesOnlyBoundedGetRequestsAndRejectsDuplicateAuthorization() {
        fun request(value: String) = MetadataHttp.request(value.byteInputStream()) { 0 }
        val valid = request("GET /v1/manifest HTTP/1.1\r\nAuthorization: Bearer pair\r\n\r\n")
        assertEquals("/v1/manifest", valid?.path)
        assertEquals("Bearer pair", valid?.authorization)
        assertNull(request("POST /v1/manifest HTTP/1.1\r\n\r\n"))
        assertNull(request("GET /v1/manifest HTTP/1.1\r\nAuthorization: bad\r\nauthorization: good\r\n\r\n"))
        assertNull(request("GET /v1/manifest HTTP/1.1\r\nContent-Length: 1\r\n\r\n"))
        assertNull(request("GET /" + "a".repeat(4096) + " HTTP/1.1\r\n\r\n"))
    }

    @Test fun rejectsAbsentWrongAndRevokedCredentials() {
        assertTrue(MetadataHttp.authorized("shared", "Bearer shared"))
        assertFalse(MetadataHttp.authorized("shared", "Bearer old"))
        assertFalse(MetadataHttp.authorized("shared", null))
        assertFalse(MetadataHttp.authorized(null, "Bearer shared"))
    }

    @Test fun limitsRequestsToVersionedMetadataAndOpaqueCoverIDs() {
        val id = artworkID("al-nav-1")
        assertEquals(64, id.length)
        assertEquals(id, artworkID("al-nav-1"))
        assertNotEquals(id, artworkID("al-nav-2"))
        assertEquals(MetadataHttp.Route.Manifest, MetadataHttp.route("/v1/manifest"))
        assertEquals(MetadataHttp.Route.Bucket(31, id), MetadataHttp.route("/v1/bucket/31/$id"))
        assertEquals(MetadataHttp.Route.Art(id), MetadataHttp.route("/v1/art/$id"))
        assertNull(MetadataHttp.route("/v1/art/../../music/track"))
        assertNull(MetadataHttp.route("/v1/bucket/64/$id"))
        assertNull(MetadataHttp.route("/v1/download/$id"))
    }

    @Test fun refusesPublicAndOffSubnetPeers() {
        fun ip(value: String) = InetAddress.getByName(value) as Inet4Address
        val server = ip("192.168.43.1")
        assertTrue(MetadataHttp.sameSubnet(server, ip("192.168.43.90"), 24))
        assertFalse(MetadataHttp.sameSubnet(server, ip("192.168.3.90"), 24))
        assertFalse(MetadataHttp.sameSubnet(server, ip("172.5.43.90"), 16))
        assertFalse(MetadataHttp.sameSubnet(ip("8.8.8.8"), ip("8.8.8.9"), 24))
        assertFalse(MetadataHttp.sameSubnet(server, ip("192.168.43.90"), 0))
    }
}
