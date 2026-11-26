package com.kidcare.family.logic

/** 안드로이드 사용 기록(UsageEvents)에서 우리가 보는 세 가지 일. */
data class UsageEvent(val packageName: String, val type: Type, val at: Long) {
    enum class Type { FOREGROUND, BACKGROUND, SCREEN_OFF }
}

/**
 * 앱별로 화면 맨 앞에 있었던 시간을 더한다.
 *
 * 한 번에 앱 하나만 "앞"에 있다고 본다(분할 화면의 둘째 앱은 세지 않는다). 화면이 꺼지면
 * 닫는다 — 안 그러면 영상 앱을 켠 채 잠근 폰이 밤새 사용 시간으로 쌓인다.
 *
 * 안드로이드 API 에 의존하지 않는다. JVM 단위 테스트 대상.
 */
object UsageCalculator {

    /** [from] 이상 [to] 미만 구간의 앱별 밀리초. [from] 전부터 켜 있던 앱은 [from] 부터 센다. */
    fun foregroundMillis(events: List<UsageEvent>, from: Long, to: Long): Map<String, Long> {
        val total = HashMap<String, Long>()
        var current: String? = null
        var since = 0L

        fun close(at: Long) {
            val pkg = current ?: return
            val start = maxOf(since, from)
            val end = minOf(at, to)
            if (end > start) total[pkg] = (total[pkg] ?: 0L) + (end - start)
            current = null
        }

        for (event in events.sortedBy { it.at }) {
            when (event.type) {
                UsageEvent.Type.FOREGROUND -> if (current != event.packageName) {
                    close(event.at)
                    current = event.packageName
                    since = event.at
                }
                UsageEvent.Type.BACKGROUND -> if (current == event.packageName) close(event.at)
                UsageEvent.Type.SCREEN_OFF -> close(event.at)
            }
        }
        close(to)
        return total
    }
}
