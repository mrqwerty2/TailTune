package dev.tailtune.standalone

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.SystemClock
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import java.io.File
import java.net.Inet4Address
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.net.Socket
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.Principal
import java.security.PrivateKey
import java.security.SecureRandom
import java.security.cert.X509Certificate
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.SynchronousQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLEngine
import javax.net.ssl.SSLServerSocket
import javax.net.ssl.SSLSocket
import javax.net.ssl.X509ExtendedKeyManager
import javax.security.auth.x500.X500Principal

internal class MetadataServer(
    private val context: Context,
    library: MusicLibrary,
    loadCover: (String) -> ByteArray?,
    private val changed: () -> Unit,
) : AutoCloseable {
    private data class Interface(val address: Inet4Address, val prefix: Int)
    private val pairing = MetadataPairing(context)
    private val window = MetadataPairingWindow(SystemClock::elapsedRealtime)
    private val catalog = MetadataCatalog(library)
    private val artwork = MetadataArtwork(File(context.filesDir, "metadata-artwork"), loadCover)
    private val lifecycle = Executors.newSingleThreadScheduledExecutor()
    private val workers = ThreadPoolExecutor(0, 2, 20, TimeUnit.SECONDS, SynchronousQueue())
    private val clients = ConcurrentHashMap.newKeySet<Socket>()
    private val refreshPending = AtomicBoolean(false)
    @Volatile private var closed = false
    @Volatile private var listener: SSLServerSocket? = null
    @Volatile var host: String? = null
        private set
    private var bound: Interface? = null
    private var identity: Pair<SSLContext, String>? = null

    init {
        pairing.endpoint = null
        pairing.lastPairing = null
        pairing.authentication = null
        pairing.status = if (pairing.token == null) "disabled" else "starting"
    }

    val status: String get() = pairing.status

    fun openPairingWindow(): Int {
        if (!pairing.hasPIN || pairing.token == null || listener?.isClosed != false) {
            refresh()
            return PAIR_UNAVAILABLE
        }
        return if (window.open()) {
            pairing.lastPairing = "open"
            PAIR_OPEN
        } else {
            pairing.lastPairing = "locked"
            PAIR_LOCKED
        }
    }

    fun closePairingWindow() = window.close()

    private fun publishStatus(value: String) {
        if (pairing.status == value) return
        pairing.status = value
        if (!closed) changed()
    }

    fun refresh() {
        if (closed || pairing.token == null && listener == null ||
            !refreshPending.compareAndSet(false, true)) return
        runCatching { lifecycle.execute {
            refreshPending.set(false)
            if (!closed) runCatching { reconcile() }.onFailure {
                stopListener()
                if (!closed) publishStatus("listenFailed")
            }
        } }
    }

    private fun reconcile() {
        val next = if (pairing.token != null) localInterface() else null
        if (next == bound && listener?.isClosed == false) return
        stopListener()
        if (closed) return
        if (next == null) {
            if (pairing.token == null) window.close()
            publishStatus(if (pairing.token == null) "disabled" else "noAddress")
            return
        }
        val (tls, pin) = identity ?: tlsIdentity().also { identity = it }
        val server = tls.serverSocketFactory.createServerSocket() as SSLServerSocket
        try {
            server.reuseAddress = true
            server.enabledProtocols = server.supportedProtocols.filter { it == "TLSv1.2" || it == "TLSv1.3" }.toTypedArray()
            server.enabledCipherSuites = server.enabledCipherSuites.filter {
                it.startsWith("TLS_AES_") || it == "TLS_CHACHA20_POLY1305_SHA256" ||
                    it.startsWith("TLS_ECDHE_RSA_WITH_AES_") && "_GCM_" in it
            }.toTypedArray()
            server.bind(InetSocketAddress(next.address, MetadataHttp.PORT), 4)
            synchronized(this) {
                if (closed || pairing.token == null) { server.close(); return }
                listener = server
                bound = next
                val address = next.address.hostAddress ?: error("No local address")
                host = address
                pairing.endpoint = "$address:${MetadataHttp.PORT}:$pin"
            }
            pairing.status = "listening"
            changed()
            Thread({ accept(server, next) }, "TailTune-Metadata-Listener").apply { isDaemon = true; start() }
        } catch (error: Exception) {
            server.close()
            throw error
        }
    }

    private fun localInterface(): Interface? {
        val manager = context.getSystemService(ConnectivityManager::class.java)
        @Suppress("DEPRECATION")
        val wifi = manager?.allNetworks.orEmpty().filter {
            manager?.getNetworkCapabilities(it)?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true
        }.mapNotNull { manager?.getLinkProperties(it)?.interfaceName }.toSet()
        return NetworkInterface.getNetworkInterfaces()?.toList().orEmpty().asSequence()
            .filter { it.isUp && (it.name in wifi || listOf("wlan", "ap", "swlan", "softap").any(it.name::startsWith)) }
            .sortedBy { if (it.name in wifi) 0 else 1 }
            .flatMap { it.interfaceAddresses.asSequence() }
            .mapNotNull { entry ->
                val ip = entry.address as? Inet4Address ?: return@mapNotNull null
                val prefix = entry.networkPrefixLength.toInt()
                Interface(ip, prefix).takeIf { MetadataHttp.sameSubnet(ip, ip, prefix) }
            }.firstOrNull()
    }

    private fun accept(server: SSLServerSocket, network: Interface) {
        try {
            while (!closed && listener === server) {
                val client = server.accept() as SSLSocket
                val remote = client.inetAddress as? Inet4Address
                if (remote == null || !MetadataHttp.sameSubnet(network.address, remote, network.prefix)) {
                    client.close()
                    continue
                }
                clients.add(client)
                if (listener !== server || !runCatching {
                    workers.execute {
                        try {
                            val deadline = lifecycle.schedule({ runCatching { client.close() } }, 22, TimeUnit.SECONDS)
                            try { client.use { serve(it) } } finally { deadline.cancel(false) }
                        } catch (_: Exception) {
                            runCatching { client.close() }
                        } finally { clients.remove(client) }
                    }
                }.isSuccess) {
                    clients.remove(client)
                    client.close()
                }
            }
        } catch (_: java.io.IOException) {
            runCatching { server.close() }
            if (listener === server) refresh()
        }
    }

    private fun serve(socket: SSLSocket) {
        socket.soTimeout = 4000
        socket.startHandshake()
        val request = MetadataHttp.request(socket.inputStream.buffered(), SystemClock::elapsedRealtime)
            ?: return respond(socket, 400)
        if (request.path == "/v1/pair" && request.method == "POST") {
            val attempt = request.authorization?.takeIf { it.startsWith("TailTune-PIN ") }?.removePrefix("TailTune-PIN ")
            val token = pairing.token ?: return respond(socket, 401)
            return when (window.authorize { attempt != null && pairing.matches(attempt) && token == pairing.token }) {
                MetadataPairingWindow.Result.CLOSED -> {
                    pairing.lastPairing = "closed"
                    respond(socket, 429, pairingState = "closed")
                }
                MetadataPairingWindow.Result.LOCKED -> {
                    pairing.lastPairing = "locked"
                    respond(socket, 429, pairingState = "locked")
                }
                MetadataPairingWindow.Result.INVALID -> {
                    pairing.lastPairing = "invalid"
                    respond(socket, 401)
                }
                MetadataPairingWindow.Result.ACCEPTED -> {
                    pairing.lastPairing = "accepted"
                    respond(socket, 200, token.toByteArray(Charsets.US_ASCII), "text/plain")
                }
            }
        }
        if (request.method != "GET") return respond(socket, 400)
        val route = MetadataHttp.route(request.path)
        val authorized = MetadataHttp.authorized(pairing.token, request.authorization)
        if (!authorized) {
            if (route == MetadataHttp.Route.Manifest && request.authorization != null) pairing.authentication = "rejected"
            return respond(socket, 401)
        }
        if (route == null) return respond(socket, 404)
        if (route == MetadataHttp.Route.Manifest) pairing.authentication = "accepted"
        val index = catalog.index()
        when (route) {
            MetadataHttp.Route.Manifest -> respond(socket, 200, index.manifest)
            is MetadataHttp.Route.Bucket -> {
                val bucket = index.buckets[route.number]
                if (bucket.revision != route.revision) respond(socket, 409)
                else respond(socket, 200, bucket.bytes)
            }
            is MetadataHttp.Route.Art -> {
                val id = index.artwork[route.id] ?: return respond(socket, 404)
                val data = artwork.image(route.id, id) ?: return respond(socket, 404)
                val tag = "\"${sha256(data)}\""
                if (tag == request.etag) respond(socket, 304, etag = tag)
                else respond(socket, 200, data, "image/jpeg", tag)
            }
        }
    }

    private fun respond(
        socket: SSLSocket, status: Int, bytes: ByteArray = byteArrayOf(),
        type: String = "application/json", etag: String? = null, pairingState: String? = null,
    ) {
        val reason = when (status) {
            200 -> "OK"
            304 -> "Not Modified"
            400 -> "Bad Request"
            401 -> "Unauthorized"
            409 -> "Conflict"
            429 -> "Too Many Requests"
            else -> "Not Found"
        }
        val headers = "HTTP/1.1 $status $reason\r\nConnection: close\r\nCache-Control: no-store\r\n" +
            "Content-Type: $type\r\nContent-Length: ${bytes.size}\r\n" +
            (etag?.let { "ETag: $it\r\n" } ?: "") +
            (pairingState?.let { "X-TailTune-Pairing-State: $it\r\n" } ?: "") + "\r\n"
        socket.outputStream.buffered().apply {
            write(headers.toByteArray(Charsets.US_ASCII))
            write(bytes)
            flush()
        }
    }

    @Synchronized private fun stopListener() {
        val previous = listener
        listener = null
        bound = null
        host = null
        pairing.endpoint = null
        runCatching { previous?.close() }
        clients.forEach { runCatching { it.close() } }
        if (previous != null && !closed) changed()
    }

    override fun close() {
        closed = true
        window.close()
        stopListener()
        lifecycle.shutdownNow()
        workers.shutdownNow()
    }

    private fun tlsIdentity(): Pair<SSLContext, String> {
        // Existing entries cannot gain the raw RSA authorizations used by Android TLS.
        // Leave the old key intact and issue a new local certificate for this listener.
        val alias = "tailtune-local-metadata-tls-v2"
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        if (!store.containsAlias(alias)) {
            KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_RSA, "AndroidKeyStore").apply {
                initialize(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_SIGN or KeyProperties.PURPOSE_DECRYPT)
                    .setKeySize(2048)
                    .setDigests(KeyProperties.DIGEST_NONE, KeyProperties.DIGEST_SHA256,
                        KeyProperties.DIGEST_SHA384, KeyProperties.DIGEST_SHA512)
                    .setSignaturePaddings(KeyProperties.SIGNATURE_PADDING_RSA_PKCS1, KeyProperties.SIGNATURE_PADDING_RSA_PSS)
                    .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE, KeyProperties.ENCRYPTION_PADDING_RSA_PKCS1)
                    .setCertificateSubject(X500Principal("CN=TailTune Local Metadata"))
                    .build())
                generateKeyPair()
            }
        }
        val entry = store.getEntry(alias, null) as KeyStore.PrivateKeyEntry
        val chain = entry.certificateChain.map { it as X509Certificate }.toTypedArray()
        val keys = object : X509ExtendedKeyManager() {
            override fun getClientAliases(keyType: String?, issuers: Array<out Principal>?) = null
            override fun chooseClientAlias(keyType: Array<out String>?, issuers: Array<out Principal>?, socket: Socket?) = null
            override fun getServerAliases(keyType: String?, issuers: Array<out Principal>?) =
                if (keyType == "RSA") arrayOf(alias) else null
            override fun chooseServerAlias(keyType: String?, issuers: Array<out Principal>?, socket: Socket?) =
                getServerAliases(keyType, issuers)?.first()
            override fun chooseEngineServerAlias(keyType: String?, issuers: Array<out Principal>?, engine: SSLEngine?) =
                getServerAliases(keyType, issuers)?.first()
            override fun getCertificateChain(requested: String?): Array<X509Certificate>? = chain.takeIf { requested == alias }
            override fun getPrivateKey(requested: String?): PrivateKey? = entry.privateKey.takeIf { requested == alias }
        }
        val tls = SSLContext.getInstance("TLS").apply { init(arrayOf(keys), null, null) }
        return tls to sha256(chain.first().encoded)
    }
    companion object {
        const val PAIR_UNAVAILABLE = 0
        const val PAIR_OPEN = 1
        const val PAIR_LOCKED = 2
    }
}
