package com.github.veneraworks.veneraplus

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.os.Build
import android.os.SystemClock

/** Only local OS signals. No URLs, network identifiers, DNS or HTTP probes. */
internal class OpenListNetworkState(context: Context) {
    private val manager = context.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
    private var lastNetwork: Network? = null
    private var lastSignal = ""
    private var since = 0L

    fun resumed() {
        lastSignal = ""
        snapshot()
    }

    fun snapshot(): Map<String, Any> {
        var active: Network? = null
        val signal = try {
            val connectivity = manager ?: return mapOf("signal" to "unknown", "stableMs" to 0L)
            active = connectivity.activeNetwork
            val caps = connectivity.getNetworkCapabilities(active)
            when {
                active == null || caps == null -> "offline"
                caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_CAPTIVE_PORTAL) -> "portal"
                !caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) -> "offline"
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.P &&
                    !caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_SUSPENDED) -> "suspended"
                caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED) -> "validated"
                else -> {
                    // Some ROMs cannot reach the system validation service. A
                    // usable default route (including VPN) needs a longer grace.
                    val links = connectivity.getLinkProperties(active)
                    if (links != null && links.dnsServers.isNotEmpty() &&
                        (caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN) ||
                            links.routes.any { it.isDefaultRoute })) "routed" else "unverified"
                }
            }
        } catch (_: RuntimeException) {
            "unknown"
        }
        val now = SystemClock.elapsedRealtime()
        if (lastNetwork != active || lastSignal != signal) {
            lastNetwork = active
            lastSignal = signal
            since = now
        }
        return mapOf("signal" to signal, "stableMs" to now - since)
    }
}
