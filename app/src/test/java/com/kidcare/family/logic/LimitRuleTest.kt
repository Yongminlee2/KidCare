package com.kidcare.family.logic

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class LimitRuleTest {

    private val minute = 60_000L

    private fun decide(
        limits: UsageLimits,
        pkg: String = "video",
        allowed: Boolean = false,
        now: Long = 1_000_000L,
        minuteOfDay: Int = 12 * 60,
        app: Long = 0,
        total: Long = 0,
    ) = LimitRule.decide(limits, pkg, allowed, now, minuteOfDay, app, total)

    @Test
    fun `밤은 자정을 넘긴다`() {
        assertTrue(LimitRule.isNight(23 * 60, 22 * 60, 7 * 60))
        assertTrue(LimitRule.isNight(3 * 60, 22 * 60, 7 * 60))
        assertFalse(LimitRule.isNight(7 * 60, 22 * 60, 7 * 60))
        assertFalse(LimitRule.isNight(12 * 60, 22 * 60, 7 * 60))
        assertTrue(LimitRule.isNight(13 * 60, 12 * 60, 14 * 60))
        assertFalse(LimitRule.isNight(12 * 60, 12 * 60, 12 * 60))
    }

    @Test
    fun `아무 제한도 없으면 막지 않는다`() {
        assertNull(decide(UsageLimits(), app = 999 * minute, total = 999 * minute))
        assertFalse(UsageLimits().configured)
    }

    @Test
    fun `앱 시간은 그 앱만 막는다`() {
        val limits = UsageLimits(appMinutes = mapOf("video" to 60))
        assertNull(decide(limits, app = 59 * minute))
        assertEquals(BlockReason.APP, decide(limits, app = 60 * minute))
        assertNull(decide(limits, pkg = "book", app = 600 * minute))
    }

    @Test
    fun `전체 시간이 다 되면 다른 앱도 막는다`() {
        val limits = UsageLimits(totalMinutes = 180)
        assertNull(decide(limits, total = 179 * minute))
        assertEquals(BlockReason.TOTAL, decide(limits, pkg = "book", total = 180 * minute))
    }

    @Test
    fun `밤이 다른 이유보다 먼저다`() {
        val limits = UsageLimits(totalMinutes = 1, nightEnabled = true)
        assertEquals(BlockReason.NIGHT, decide(limits, minuteOfDay = 23 * 60, total = 10 * minute))
    }

    @Test
    fun `전화 같은 앱은 늘 된다`() {
        val limits = UsageLimits(totalMinutes = 1, nightEnabled = true, appMinutes = mapOf("dialer" to 0))
        assertNull(decide(limits, pkg = "dialer", allowed = true, minuteOfDay = 23 * 60, total = 999 * minute))
    }

    @Test
    fun `풀어주기 동안에는 아무것도 막지 않고 끝나면 다시 막는다`() {
        val limits = UsageLimits(nightEnabled = true, unlockUntil = 2_000_000L)
        assertNull(decide(limits, now = 1_999_999L, minuteOfDay = 23 * 60))
        assertEquals(BlockReason.NIGHT, decide(limits, now = 2_000_000L, minuteOfDay = 23 * 60))
    }
}
