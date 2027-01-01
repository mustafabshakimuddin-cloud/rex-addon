package community.reel.app.system

import android.content.Context
import android.content.pm.PackageManager
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Build
import android.provider.Settings
import community.reel.app.ReelApplication
import community.reel.core.AppLog
import community.reel.core.AppStores
import community.reel.core.Platform
import community.reel.core.PlayerSession
import community.reel.core.StreamSource
import community.reel.core.cast.CastCenter
import community.reel.core.cast.CastPlay
import community.reel.core.cast.CastReceiver
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import java.net.Inet4Address
import java.net.InetAddress

/**
 * What casting needs from Android: a TV announces itself on the Wi-Fi while Reel is open, a phone
 * looks for TVs while the list is open or one is in use.
 */
class CastNetwork(private val app: ReelApplication, private val stores: AppStores) {
    private val advertiser = Advertiser(app)
    private val finder = Finder(app) { stores.cast?.found = it }
    /** The list of TVs is on screen. */
    var isLooking = false
        set(value) { field = value; look() }

    init {
        stores.setUpCasting(app.isTelevision) { deviceName(app) }
        stores.receiver?.let(::receive)
        stores.cast?.let { cast ->
            Platform.scope.launch {
                cast.changes.collect {
                    look()
                    if (cast.isPlaying && app.isForeground) CastService.start(app)
                }
            }
        }
    }

    fun appeared() {
        stores.receiver?.start()
        stores.cast?.resume()
        look()
    }

    fun disappeared() {
        stores.cast?.goingAway()
        // A video from a phone may play on with Reel out of sight; its remote stays connected.
        if (stores.receiver?.playing == null) stores.receiver?.stop()
        look()
    }

    /** The user just allowed the local network: listen or look again. */
    fun allowed() {
        stores.receiver?.let { it.stop(); it.start() }
        finder.stop()
        look()
    }

    private fun look() {
        val cast = stores.cast ?: return
        if (isLooking || (cast.isOn && app.isForeground && !cast.isPlaying)) finder.start() else finder.stop()
    }

    private fun receive(receiver: CastReceiver) {
        receiver.onPlay = { play ->
            stores.playback.choosingSource = null
            stores.playback.cancel()
            stores.playback.session = session(play)
        }
        receiver.onStop = { stores.playback.session = null }
        Platform.scope.launch {
            receiver.changes.collect {
                if (!app.isForeground && receiver.playing == null && receiver.port != null) receiver.stop()
                val port = receiver.port
                if (port != null) advertiser.show(deviceName(app), port, receiver.id) else advertiser.hide()
            }
        }
    }

    private fun session(play: CastPlay) = PlayerSession(play.target, play.url,
        StreamSource(id = play.id, addon = "Phone", quality = play.quality, release = play.release, size = play.size, sizeBytes = play.fileBytes ?: 0.0, cached = true),
        play.at.takeIf { it > 0 }, isCloud = true, cast = play)

    companion object {
        /** From Android 17 an app asks before it talks to other devices on the Wi-Fi. */
        const val PERMISSION = "android.permission.ACCESS_LOCAL_NETWORK"

        fun needsPermission(context: Context): Boolean =
            Build.VERSION.SDK_INT >= 37 && context.checkSelfPermission(PERMISSION) != PackageManager.PERMISSION_GRANTED

        /** The name set in the device's own settings, or its model. */
        fun deviceName(context: Context): String =
            runCatching { Settings.Global.getString(context.contentResolver, Settings.Global.DEVICE_NAME) }.getOrNull()?.takeIf { it.isNotBlank() } ?: Build.MODEL ?: "Android"
    }
}

/** A TV's entry on the network: its name, the port and which TV it is. */
private class Advertiser(context: Context) {
    private val manager = context.getSystemService(NsdManager::class.java)
    private var listener: NsdManager.RegistrationListener? = null
    private var shown: Pair<String, Int>? = null

    fun show(name: String, port: Int, id: String) {
        if (shown == name to port) return
        hide()
        shown = name to port
        val info = NsdServiceInfo().apply {
            serviceName = name
            serviceType = CastReceiver.SERVICE
            setPort(port)
            setAttribute("id", id)
        }
        val listener = object : NsdManager.RegistrationListener {
            override fun onRegistrationFailed(info: NsdServiceInfo, code: Int) { AppLog.record("Phone to TV", "The network didn't take this TV's name ($code)") }
            override fun onUnregistrationFailed(info: NsdServiceInfo, code: Int) {}
            override fun onServiceRegistered(info: NsdServiceInfo) {}
            override fun onServiceUnregistered(info: NsdServiceInfo) {}
        }
        this.listener = listener
        runCatching { manager.registerService(info, NsdManager.PROTOCOL_DNS_SD, listener) }
    }

    fun hide() {
        listener?.let { runCatching { manager.unregisterService(it) } }
        listener = null
        shown = null
    }
}

/** Looks for TVs with Reel open. Everything runs on the main thread. */
private class Finder(context: Context, private val onChange: (List<CastCenter.Found>) -> Unit) {
    private val manager = context.getSystemService(NsdManager::class.java)
    private val main = context.mainExecutor()
    private var discovery: NsdManager.DiscoveryListener? = null
    private val found = linkedMapOf<String, CastCenter.Found>()
    private val watching = mutableMapOf<String, Any>()
    // Before Android 14 only one name can be looked up at a time.
    private val waiting = ArrayDeque<NsdServiceInfo>()
    private var resolving = false

    fun start() {
        if (discovery != null) return
        val listener = object : NsdManager.DiscoveryListener {
            override fun onServiceFound(info: NsdServiceInfo) { main.execute { if (discovery === this) look(info) } }
            override fun onServiceLost(info: NsdServiceInfo) { main.execute { if (discovery === this) { unwatch(info.serviceName); found.remove(info.serviceName); publish() } } }
            override fun onDiscoveryStarted(type: String) {}
            override fun onDiscoveryStopped(type: String) {}
            override fun onStartDiscoveryFailed(type: String, code: Int) { main.execute { if (discovery === this) discovery = null } }
            override fun onStopDiscoveryFailed(type: String, code: Int) {}
        }
        discovery = listener
        runCatching { manager.discoverServices(CastReceiver.SERVICE, NsdManager.PROTOCOL_DNS_SD, listener) }.onFailure { discovery = null }
    }

    fun stop() {
        val listener = discovery ?: return
        discovery = null
        watching.keys.toList().forEach(::unwatch)
        waiting.clear()
        found.clear()
        runCatching { manager.stopServiceDiscovery(listener) }
        publish()
    }

    private fun look(info: NsdServiceInfo) {
        if (Build.VERSION.SDK_INT >= 34) watch(info) else { waiting += info; resolveNext() }
    }

    @androidx.annotation.RequiresApi(34)
    private fun watch(info: NsdServiceInfo) {
        val name = info.serviceName
        if (name in watching) return
        val callback = object : NsdManager.ServiceInfoCallback {
            override fun onServiceInfoCallbackRegistrationFailed(code: Int) { watching.remove(name) }
            override fun onServiceUpdated(info: NsdServiceInfo) = add(name, info, info.hostAddresses)
            override fun onServiceLost() { found.remove(name); publish() }
            override fun onServiceInfoCallbackUnregistered() {}
        }
        watching[name] = callback
        runCatching { manager.registerServiceInfoCallback(info, main, callback) }.onFailure { watching.remove(name) }
    }

    private fun unwatch(name: String) {
        val callback = watching.remove(name) ?: return
        if (Build.VERSION.SDK_INT >= 34) runCatching { manager.unregisterServiceInfoCallback(callback as NsdManager.ServiceInfoCallback) }
    }

    @Suppress("DEPRECATION")
    private fun resolveNext() {
        if (resolving) return
        val next = waiting.removeFirstOrNull() ?: return
        resolving = true
        fun done() { resolving = false; resolveNext() }
        runCatching {
            manager.resolveService(next, object : NsdManager.ResolveListener {
                override fun onResolveFailed(info: NsdServiceInfo, code: Int) { main.execute { done() } }
                override fun onServiceResolved(info: NsdServiceInfo) { main.execute { if (discovery != null) add(next.serviceName, info, listOfNotNull(info.host)); done() } }
            })
        }.onFailure { done() }
    }

    private fun add(name: String, info: NsdServiceInfo, addresses: List<InetAddress>) {
        val address = addresses.firstOrNull { it is Inet4Address } ?: addresses.firstOrNull() ?: return
        val id = info.attributes["id"]?.toString(Charsets.UTF_8)?.takeIf { it.length in 8..64 } ?: return
        found[name] = CastCenter.Found(id, name.take(60), address.hostAddress ?: return, info.port)
        publish()
    }

    private fun publish() = onChange(found.values.distinctBy { it.id })

    private fun Context.mainExecutor(): java.util.concurrent.Executor = androidx.core.content.ContextCompat.getMainExecutor(this)
}
