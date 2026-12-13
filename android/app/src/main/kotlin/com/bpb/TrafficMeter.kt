package com.bpb

import java.util.Locale

/**
 * Per-second traffic, split into proxied and direct, sampled from Xray's outbound stats.
 * Xray resets its counters on every query, so this is the only reader: the VPN service
 * samples it each second and the app reads [rate] / [total] from here.
 */
object TrafficMeter {
    data class Sample(
        val proxyUp: Long = 0,
        val proxyDown: Long = 0,
        val directUp: Long = 0,
        val directDown: Long = 0,
    ) {
        operator fun plus(o: Sample) =
            Sample(proxyUp + o.proxyUp, proxyDown + o.proxyDown, directUp + o.directUp, directDown + o.directDown)
    }

    /**
     * Outbounds that are neither proxy nor direct traffic, and exits whose traffic is already
     * counted on the outbound carrying it: chain-N dials through proxy-N, Psiphon's "exit"
     * reaches its servers through the proxies too, and Domain Fronting's redirect-out-*
     * hands connections to its decrypting inbounds, whose tls-repack-* outbounds carry them.
     */
    private val IGNORED = setOf("block", "dns-out", "exit")

    /** Bytes in the last second. */
    @Volatile
    var rate = Sample()
        private set

    /** Bytes since the connection started. */
    @Volatile
    var total = Sample()
        private set

    /** Bytes other apps' traffic entered the TUN with (the tun inbound), since connecting. */
    data class TunSample(val up: Long = 0, val down: Long = 0) {
        operator fun plus(o: TunSample) = TunSample(up + o.up, down + o.down)
    }

    @Volatile
    var tunTotal = TunSample()
        private set

    fun reset() {
        rate = Sample()
        total = Sample()
        tunTotal = TunSample()
    }

    /** Reads (and thereby resets) Xray's counters; call once per second while connected. */
    fun sample() {
        val raw = try {
            CoreManager.controller.outboundTraffic()
        } catch (e: Exception) {
            return
        }
        val inbound = try {
            CoreManager.controller.inboundTraffic()
        } catch (e: Exception) {
            ""
        }
        var proxyUp = 0L
        var proxyDown = 0L
        var directUp = 0L
        var directDown = 0L
        for ((tag, bytes) in parseCounters(raw)) {
            val (up, down) = bytes
            if (tag in IGNORED || tag.startsWith("chain-") || tag.startsWith("redirect-out-")) continue
            if (tag == "direct") {
                directUp += up
                directDown += down
            } else {
                proxyUp += up
                proxyDown += down
            }
        }
        val sample = Sample(proxyUp, proxyDown, directUp, directDown)
        rate = sample
        total += sample
        tunTotal += parseCounters(inbound)["tun"]?.let { (up, down) -> TunSample(up, down) } ?: TunSample()
    }

    /** 1536 → "1.5 KB", like the app's formatBytes. */
    fun format(bytes: Long): String = when {
        bytes < 1024 -> "$bytes B"
        bytes < 1024 * 1024 -> String.format(Locale.US, "%.1f KB", bytes / 1024.0)
        bytes < 1024L * 1024 * 1024 -> String.format(Locale.US, "%.1f MB", bytes / 1024.0 / 1024)
        else -> String.format(Locale.US, "%.2f GB", bytes / 1024.0 / 1024 / 1024)
    }
}

/** "tag,uplink|downlink,bytes;..." → tag to (uplink, downlink) bytes; skips junk entries. */
internal fun parseCounters(raw: String): Map<String, Pair<Long, Long>> {
    val out = mutableMapOf<String, Pair<Long, Long>>()
    for (entry in raw.split(';')) {
        val parts = entry.split(',')
        if (parts.size != 3) continue
        val bytes = parts[2].toLongOrNull() ?: continue
        if (bytes <= 0) continue
        val up = when (parts[1]) {
            "uplink" -> true
            "downlink" -> false
            else -> continue
        }
        val previous = out[parts[0]] ?: (0L to 0L)
        out[parts[0]] = if (up) {
            previous.first + bytes to previous.second
        } else {
            previous.first to previous.second + bytes
        }
    }
    return out
}
