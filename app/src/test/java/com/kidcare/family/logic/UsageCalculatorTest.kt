package com.kidcare.family.logic

import com.kidcare.family.logic.UsageEvent.Type.BACKGROUND
import com.kidcare.family.logic.UsageEvent.Type.FOREGROUND
import com.kidcare.family.logic.UsageEvent.Type.SCREEN_OFF
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class UsageCalculatorTest {

    private fun on(pkg: String, at: Long) = UsageEvent(pkg, FOREGROUND, at)
    private fun off(pkg: String, at: Long) = UsageEvent(pkg, BACKGROUND, at)

    @Test
    fun `앞에 있던 시간을 앱별로 더한다`() {
        val result = UsageCalculator.foregroundMillis(
            listOf(on("a", 100), off("a", 400), on("b", 400), off("b", 500), on("a", 600), off("a", 700)),
            from = 0, to = 1000,
        )
        assertEquals(400L, result["a"])
        assertEquals(100L, result["b"])
    }

    @Test
    fun `자정 전부터 켜 있던 앱은 자정부터 센다`() {
        val result = UsageCalculator.foregroundMillis(listOf(on("a", 50), off("a", 300)), from = 100, to = 1000)
        assertEquals(200L, result["a"])
    }

    @Test
    fun `아직 켜 있는 앱은 지금까지 센다`() {
        val result = UsageCalculator.foregroundMillis(listOf(on("a", 700)), from = 0, to = 1000)
        assertEquals(300L, result["a"])
    }

    @Test
    fun `화면이 꺼지면 그만 센다`() {
        val result = UsageCalculator.foregroundMillis(
            listOf(on("a", 100), UsageEvent("android", SCREEN_OFF, 200)), from = 0, to = 100_000,
        )
        assertEquals(100L, result["a"])
    }

    @Test
    fun `같은 앱 안에서 화면이 바뀌어도 이중으로 세지 않는다`() {
        val result = UsageCalculator.foregroundMillis(
            listOf(on("a", 100), off("a", 200), on("a", 200), on("a", 250), off("a", 400)), from = 0, to = 1000,
        )
        assertEquals(300L, result["a"])
    }

    @Test
    fun `다음 앱이 먼저 올라와도 앞 앱의 늦은 종료가 방해하지 않는다`() {
        val result = UsageCalculator.foregroundMillis(
            listOf(on("a", 100), on("b", 200), off("a", 210), off("b", 300)), from = 0, to = 1000,
        )
        assertEquals(100L, result["a"])
        assertEquals(100L, result["b"])
        assertNull(result["c"])
    }
}
