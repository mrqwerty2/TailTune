package dev.tailtune.remote.ble

import android.Manifest
import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothGattServer
import android.bluetooth.BluetoothGattServerCallback
import android.bluetooth.BluetoothGattService
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.BluetoothStatusCodes
import android.bluetooth.le.AdvertiseCallback
import android.bluetooth.le.AdvertiseData
import android.bluetooth.le.AdvertiseSettings
import android.bluetooth.le.BluetoothLeAdvertiser
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.ParcelUuid
import android.util.Log
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import org.json.JSONObject

/**
 * BLE peripheral transport for TailTune.
 *
 * Important: Bluetooth binder callbacks only validate/copy packets and send the GATT acknowledgement.
 * JSON/library/player work runs on a dedicated single-thread worker to prevent ANRs and Bluetooth stalls.
 */
class TailTuneGattServer(
    context: Context,
    api: TailTuneBleApi,
    private val metadataPairing: (() -> ByteArray)? = null,
) : AutoCloseable {
    private val appContext = context.applicationContext
    private val manager = appContext.getSystemService(BluetoothManager::class.java)
    private val adapter: BluetoothAdapter? = manager?.adapter
    private val router = TailTuneBleRpcRouter(api)
    private val worker = ThreadPoolExecutor(
        1, 1, 0L, TimeUnit.MILLISECONDS, ArrayBlockingQueue(256),
        { runnable -> Thread(runnable, "TailTune-BLE-RPC").apply { isDaemon = true } },
        ThreadPoolExecutor.AbortPolicy(),
    )

    private fun submit(work: () -> Unit) {
        if (closed.get()) return
        try { worker.execute(work) }
        catch (_: RejectedExecutionException) {
            Log.w(TAG, "BLE work queue full or stopped: dropping packet/event")
        }
    }
    private val closed = AtomicBoolean(false)
    // Requests use 0x00000001...0x7fffffff. Server-pushed events use the high-bit namespace,
    // preventing interleaved response/event fragments from sharing an assembler key on iOS.
    private val nextEventMessageId = AtomicLong(0x8000_0000L)

    private val lock = Any()
    private val registrationLock = Any()
    private val handler = Handler(Looper.getMainLooper())
    private var generation: Generation? = null

    sealed class StartResult {
        data object Started : StartResult()
        data class Unavailable(val reason: String) : StartResult()
    }

    fun start(): StartResult = synchronized(registrationLock) { startRegistration() }

    @SuppressLint("MissingPermission")
    private fun startRegistration(): StartResult {
        val next = synchronized(lock) {
            if (closed.get()) return StartResult.Unavailable("BLE server is closed")
            if (generation != null) return StartResult.Started
            val btAdapter = adapter ?: return StartResult.Unavailable("Bluetooth adapter unavailable")
            if (!hasConnectPermission() || !hasAdvertisePermission()) {
                return StartResult.Unavailable("Bluetooth permissions are not granted")
            }
            if (!btAdapter.isEnabled) return StartResult.Unavailable("Bluetooth is disabled")
            val advertiser = btAdapter.bluetoothLeAdvertiser
            if (!btAdapter.isMultipleAdvertisementSupported || advertiser == null) {
                return StartResult.Unavailable("This Android Bluetooth stack does not support BLE peripheral advertising")
            }

            Generation(advertiser).also { generation = it }
        }

        // Android can wait several seconds for registration. Playback broadcasts and shutdown
        // must be able to acquire the transport lock while registration is pending.
        val opened = try {
            manager?.openGattServer(appContext, next)
        } catch (_: RuntimeException) {
            null
        }
        synchronized(lock) {
            if (generation !== next) {
                runCatching { opened?.close() }
                return StartResult.Unavailable("BLE registration was cancelled")
            }
            next.server = opened
            if (opened == null) {
                release(next)
                return StartResult.Unavailable("Could not open GATT server")
            }
            val added = runCatching { opened.addService(next.service) }.getOrDefault(false)
            if (!added) {
                release(next)
                return StartResult.Unavailable("Could not register GATT service")
            }
            Log.i(TAG, "TailTune BLE GATT server starting")
            return StartResult.Started
        }
    }

    private inner class Generation(val advertiser: BluetoothLeAdvertiser) :
        BluetoothGattServerCallback() {
        var server: BluetoothGattServer? = null
        val sessions = GattSessions<BluetoothDevice>()
        var indicationTimeout: Runnable? = null
        var advertisingStarted = false

        val service = BluetoothGattService(
            TailTuneBleConstants.SERVICE_UUID,
            BluetoothGattService.SERVICE_TYPE_PRIMARY,
        )
        val rx = BluetoothGattCharacteristic(
            TailTuneBleConstants.RX_UUID,
            BluetoothGattCharacteristic.PROPERTY_WRITE,
            BluetoothGattCharacteristic.PERMISSION_WRITE,
        )
        val tx = BluetoothGattCharacteristic(
            TailTuneBleConstants.TX_UUID,
            BluetoothGattCharacteristic.PROPERTY_INDICATE,
            BluetoothGattCharacteristic.PERMISSION_READ,
        )
        val pairing = BluetoothGattCharacteristic(
            TailTuneBleConstants.METADATA_PAIRING_UUID,
            BluetoothGattCharacteristic.PROPERTY_READ,
            BluetoothGattCharacteristic.PERMISSION_READ_ENCRYPTED_MITM,
        )
        val cccd = BluetoothGattDescriptor(
            TailTuneBleConstants.CCCD_UUID,
            BluetoothGattDescriptor.PERMISSION_READ or BluetoothGattDescriptor.PERMISSION_WRITE,
        )

        init {
            tx.addDescriptor(cccd)
            service.addCharacteristic(rx)
            service.addCharacteristic(tx)
            if (metadataPairing != null) service.addCharacteristic(pairing)
        }

        val advertiseCallback = object : AdvertiseCallback() {
            override fun onStartSuccess(settingsInEffect: AdvertiseSettings?) {
                synchronized(lock) {
                    if (generation === this@Generation) Log.i(TAG, "TailTune BLE advertising")
                }
            }

            override fun onStartFailure(errorCode: Int) {
                synchronized(lock) {
                    if (generation !== this@Generation) return
                    Log.e(TAG, "TailTune BLE advertise failed: $errorCode")
                    release(this@Generation)
                }
            }
        }

        override fun onServiceAdded(status: Int, service: BluetoothGattService) {
            synchronized(lock) {
                if (generation !== this || service.uuid != this.service.uuid || advertisingStarted) return
                if (status != BluetoothGatt.GATT_SUCCESS) {
                    Log.e(TAG, "GATT service registration failed: $status")
                    release(this)
                    return
                }
                try {
                    advertisingStarted = true
                    startAdvertising(this)
                } catch (_: RuntimeException) {
                    Log.e(TAG, "Could not start BLE advertising")
                    release(this)
                }
            }
        }

        override fun onConnectionStateChange(device: BluetoothDevice, status: Int, newState: Int) {
            synchronized(lock) {
                if (generation !== this) return
                when (newState) {
                    BluetoothProfile.STATE_CONNECTED -> if (status == BluetoothGatt.GATT_SUCCESS) {
                        sessions.connect(device.address, device)
                    }
                    BluetoothProfile.STATE_DISCONNECTED -> sessions.disconnect(device.address)
                }
            }
        }

        override fun onMtuChanged(device: BluetoothDevice, mtu: Int) {
            synchronized(lock) {
                if (generation !== this) return
                sessions.current(device.address)?.mtu = mtu.coerceIn(23, 517)
            }
        }

        override fun onCharacteristicReadRequest(
            device: BluetoothDevice, requestId: Int, offset: Int, characteristic: BluetoothGattCharacteristic,
        ) {
            synchronized(lock) {
                if (generation !== this) return
                val session = sessions.current(device.address) ?: return
                // The Android GATT stack enforces the encrypted MITM read permission.
                if (characteristic !== pairing) {
                    server?.sendResponse(device, requestId, BluetoothGatt.GATT_INSUFFICIENT_AUTHENTICATION, offset, null)
                    return
                }
                if (offset == 0) session.pairingRead = metadataPairing?.invoke()
                val value = session.pairingRead
                if (value == null || offset !in 0..value.size) {
                    server?.sendResponse(device, requestId, BluetoothGatt.GATT_INVALID_OFFSET, offset, null)
                    return
                }
                val end = minOf(value.size, offset + session.mtu - 1)
                server?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, offset, value.copyOfRange(offset, end))
            }
        }

        @SuppressLint("MissingPermission")
        override fun onCharacteristicWriteRequest(
            device: BluetoothDevice,
            requestId: Int,
            characteristic: BluetoothGattCharacteristic,
            preparedWrite: Boolean,
            responseNeeded: Boolean,
            offset: Int,
            value: ByteArray,
        ) {
            synchronized(lock) {
                if (generation !== this) return
                val session = sessions.current(device.address) ?: return
                val status = when {
                    characteristic !== rx || preparedWrite || offset != 0 ->
                        BluetoothGatt.GATT_REQUEST_NOT_SUPPORTED
                    value.size !in TailTuneBleConstants.FRAME_HEADER_BYTES..517 ->
                        BluetoothGatt.GATT_INVALID_ATTRIBUTE_LENGTH
                    else -> BluetoothGatt.GATT_SUCCESS
                }
                val acknowledged = !responseNeeded ||
                    server?.sendResponse(device, requestId, status, offset, null) == true
                if (!acknowledged || status != BluetoothGatt.GATT_SUCCESS) return

                val packet = value.copyOf()
                submit { handleRequest(this, session, packet) }
            }
        }

        @SuppressLint("MissingPermission")
        override fun onDescriptorWriteRequest(
            device: BluetoothDevice,
            requestId: Int,
            descriptor: BluetoothGattDescriptor,
            preparedWrite: Boolean,
            responseNeeded: Boolean,
            offset: Int,
            value: ByteArray,
        ) {
            synchronized(lock) {
                if (generation !== this) return
                val session = sessions.current(device.address) ?: return
                val enable = value.contentEquals(BluetoothGattDescriptor.ENABLE_INDICATION_VALUE)
                val disable = value.contentEquals(BluetoothGattDescriptor.DISABLE_NOTIFICATION_VALUE)
                val supported = descriptor === cccd && !preparedWrite && offset == 0 && (enable || disable)
                if (supported) sessions.subscribe(session, enable)
                val status = if (supported) BluetoothGatt.GATT_SUCCESS else BluetoothGatt.GATT_REQUEST_NOT_SUPPORTED
                if (responseNeeded) server?.sendResponse(device, requestId, status, offset, null)
            }
        }

        @SuppressLint("MissingPermission")
        override fun onDescriptorReadRequest(
            device: BluetoothDevice,
            requestId: Int,
            offset: Int,
            descriptor: BluetoothGattDescriptor,
        ) {
            synchronized(lock) {
                if (generation !== this) return
                val session = sessions.current(device.address) ?: return
                if (descriptor !== cccd || offset != 0) {
                    server?.sendResponse(device, requestId, BluetoothGatt.GATT_REQUEST_NOT_SUPPORTED, offset, null)
                    return
                }
                val value = if (session.subscribed) BluetoothGattDescriptor.ENABLE_INDICATION_VALUE
                    else BluetoothGattDescriptor.DISABLE_NOTIFICATION_VALUE
                server?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, 0, value)
            }
        }

        override fun onNotificationSent(device: BluetoothDevice, status: Int) {
            synchronized(lock) {
                if (generation !== this) return
                if (!sessions.acknowledge(device.address, status == BluetoothGatt.GATT_SUCCESS)) return
                cancelIndicationTimeout(this)
                pumpIndications(this)
            }
        }
    }

    fun hasSubscribers(): Boolean = synchronized(lock) {
        generation?.sessions?.hasSubscribers() == true
    }

    fun broadcastState(snapshot: JSONObject) = broadcastEvent("state", snapshot)

    fun broadcastQueueChanged() = broadcastEvent("queue_changed", JSONObject())

    fun broadcastLibraryChanged() = broadcastEvent("library_changed", JSONObject())

    fun broadcastEvent(name: String, data: JSONObject) {
        if (closed.get() || name.length > 64) return
        val (current, recipients) = synchronized(lock) {
            val current = generation ?: return
            current to current.sessions.subscribed()
        }
        if (recipients.isEmpty()) return
        val message = JSONObject()
            .put("v", TailTuneBleConstants.PROTOCOL_VERSION)
            .put("event", name)
            .put("data", data)
            .toString()
            .toByteArray(Charsets.UTF_8)
        if (message.size > TailTuneBleConstants.MAX_MESSAGE_BYTES) return

        val messageId = allocateEventMessageId()
        submit {
            recipients.forEach { session -> enqueueResponse(current, session, messageId, message) }
        }
    }

    private fun allocateEventMessageId(): Long {
        while (true) {
            val current = nextEventMessageId.getAndUpdate { value ->
                if (value >= 0xffff_ffffL) 0x8000_0000L else value + 1L
            }
            if (current in 0x8000_0000L..0xffff_ffffL) return current
        }
    }

    fun stop() {
        synchronized(lock) { generation?.let(::release) }
    }

    override fun close() {
        synchronized(lock) {
            if (!closed.compareAndSet(false, true)) return
            generation?.let(::release)
            // Any request already handed to the playback engine can finish.
            worker.shutdown()
        }
    }

    @SuppressLint("MissingPermission")
    private fun release(current: Generation) {
        generation = null
        cancelIndicationTimeout(current)
        val devices = current.sessions.connectedDevices()
        current.sessions.clear()
        worker.queue.clear()
        if (current.advertisingStarted) {
            runCatching { current.advertiser.stopAdvertising(current.advertiseCallback) }
        }
        val server = current.server
        current.server = null
        devices.forEach { device -> runCatching { server?.cancelConnection(device) } }
        runCatching { server?.close() }
    }

    @SuppressLint("MissingPermission")
    private fun startAdvertising(current: Generation) {
        val settings = AdvertiseSettings.Builder()
            .setAdvertiseMode(AdvertiseSettings.ADVERTISE_MODE_BALANCED)
            .setTxPowerLevel(AdvertiseSettings.ADVERTISE_TX_POWER_MEDIUM)
            .setConnectable(true)
            .setTimeout(0)
            .build()
        val data = AdvertiseData.Builder()
            .addServiceUuid(ParcelUuid(TailTuneBleConstants.SERVICE_UUID))
            .setIncludeDeviceName(false)
            .setIncludeTxPowerLevel(false)
            .build()
        current.advertiser.startAdvertising(settings, data, current.advertiseCallback)
    }

    private fun handleRequest(
        current: Generation,
        session: GattSessions.Session<BluetoothDevice>,
        packet: ByteArray,
    ) {
        try {
            if (!isCurrent(current, session)) return
            val (messageId, request) = session.assembler.ingest(packet) ?: return
            // Claim the request under the same lock used for disconnect. The router itself can
            // wait for the playback thread, so never hold the transport lock while calling it.
            if (!isCurrent(current, session) || !session.claimRequest(messageId)) return
            val response = router.handle(messageId, request)
            enqueueResponse(current, session, messageId, response)
        } catch (failure: Exception) {
            Log.w(TAG, "Rejected BLE packet: ${failure.message}")
        }
    }

    private fun isCurrent(current: Generation, session: GattSessions.Session<BluetoothDevice>) =
        synchronized(lock) { generation === current && current.sessions.isCurrent(session) }

    private fun enqueueResponse(
        current: Generation,
        session: GattSessions.Session<BluetoothDevice>,
        messageId: Long,
        message: ByteArray,
    ) {
        val mtu = synchronized(lock) {
            if (generation !== current || !current.sessions.isCurrent(session) || !session.subscribed) return
            session.mtu
        }
        val frames = try {
            TailTuneBleFrameCodec.encodeMessage(message, messageId, mtu - 3)
        } catch (failure: Exception) {
            Log.w(TAG, "Could not frame BLE response: ${failure.message}")
            return
        }
        synchronized(lock) {
            if (generation !== current) return
            current.sessions.enqueue(session, frames)
            pumpIndications(current)
        }
    }

    private fun cancelIndicationTimeout(current: Generation) {
        current.indicationTimeout?.let(handler::removeCallbacks)
        current.indicationTimeout = null
    }

    @SuppressLint("MissingPermission")
    private fun pumpIndications(current: Generation) {
        val server = current.server ?: return
        while (true) {
            val indication = current.sessions.beginIndication() ?: return
            val device = indication.session.device
            val started = runCatching {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    server.notifyCharacteristicChanged(device, current.tx, true, indication.frame) ==
                        BluetoothStatusCodes.SUCCESS
                } else {
                    @Suppress("DEPRECATION")
                    current.tx.value = indication.frame
                    @Suppress("DEPRECATION")
                    server.notifyCharacteristicChanged(device, current.tx, true)
                }
            }.getOrDefault(false)
            if (!started) {
                current.sessions.finish(indication, success = false)
                continue
            }

            val timeout = Runnable {
                synchronized(lock) {
                    if (generation !== current || current.sessions.inFlight !== indication) return@synchronized
                    // When no callback arrives, a fresh registration is the only way to
                    // resume sending without confusing a late callback with a new indication.
                    Log.w(TAG, "BLE indication timed out, reopening GATT transport")
                    release(current)
                    submit {
                        val result = start()
                        if (result is StartResult.Unavailable) Log.w(TAG, result.reason)
                    }
                }
            }
            current.indicationTimeout = timeout
            handler.postDelayed(timeout, INDICATION_TIMEOUT_MS)
            return
        }
    }

    private fun hasConnectPermission(): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.S ||
            appContext.checkSelfPermission(Manifest.permission.BLUETOOTH_CONNECT) == PackageManager.PERMISSION_GRANTED

    private fun hasAdvertisePermission(): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.S ||
            appContext.checkSelfPermission(Manifest.permission.BLUETOOTH_ADVERTISE) == PackageManager.PERMISSION_GRANTED

    companion object {
        private const val INDICATION_TIMEOUT_MS = 8_000L
        private const val TAG = "TailTune-BLE"
    }
}
