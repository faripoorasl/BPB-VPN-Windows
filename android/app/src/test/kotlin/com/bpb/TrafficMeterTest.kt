package com.bpb

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class TrafficMeterTest {
    @Test
    fun `parses the counter shape the Go side emits`() {
        val parsed = parseCounters("proxy-1,uplink,120;proxy-1,downlink,4500;direct,uplink,7;")
        assertEquals(120L to 4500L, parsed["proxy-1"])
        assertEquals(7L to 0L, parsed["direct"])
        assertEquals(2, parsed.size)
    }

    @Test
    fun `splits one tag into accumulated uplink and downlink`() {
        val parsed = parseCounters("tun,uplink,10;tun,downlink,20;tun,uplink,30;")
        assertEquals(40L to 20L, parsed["tun"])
    }

    @Test
    fun `skips junk entries without losing the good ones`() {
        val parsed = parseCounters(
            ";;tun,uplink,5;tun,weird,9;tun,uplink,abc;tun,uplink,0;tun,downlink,-3;tun,uplink,6",
        )
        assertEquals(11L to 0L, parsed["tun"])
    }

    @Test
    fun `an empty raw parses to nothing`() {
        assertTrue(parseCounters("").isEmpty())
        assertFalse(parseCounters("").containsKey("tun"))
    }
}
