package com.kidcare.family.logic

/**
 * 부모가 정한 사용 제한.
 *
 * @param totalMinutes 폰 전체 하루 시간. 0 이면 제한 없음.
 * @param appMinutes 앱 패키지 → 그 앱의 하루 시간. **0 은 "아예 못 씀"**(막아 둔 앱)이다.
 * @param nightStartMinute 밤에 못 쓰는 시간의 시작(자정부터 분). [nightEndMinute] 보다 크면 자정을 넘긴다.
 * @param unlockUntil "30분 풀어주기"가 끝나는 시각(UTC 밀리초). 그전에는 아무것도 막지 않는다.
 * @param locked 전체 잠금. 부모가 풀 때까지 전화와 허용해 둔 앱만 쓸 수 있다.
 * @param alwaysOn 부모가 "잠가도 쓰기"로 고른 앱.
 * @param lockable 원래는 잠가도 되는 기본 앱(문자·카메라 등) 중 부모가 "보통"으로 바꾼 것.
 */
data class UsageLimits(
    val totalMinutes: Int = 0,
    val appMinutes: Map<String, Int> = emptyMap(),
    val nightEnabled: Boolean = false,
    val nightStartMinute: Int = 22 * 60,
    val nightEndMinute: Int = 7 * 60,
    val unlockUntil: Long = 0L,
    val locked: Boolean = false,
    val alwaysOn: Set<String> = emptySet(),
    val lockable: Set<String> = emptySet(),
) {
    /** 하나라도 걸려 있는가. 아니면 아이 폰은 아무것도 감시하지 않는다. */
    val configured: Boolean
        get() = locked || totalMinutes > 0 || appMinutes.isNotEmpty() || nightEnabled

    /** 전체 잠금·밤·폰 전체 시간에서 빠지는 앱인가. [basic] 은 아이 폰이 기본 앱으로 본 것. */
    fun isExempt(packageName: String, basic: Boolean): Boolean =
        packageName in alwaysOn || (basic && packageName !in lockable)

    /**
     * 이 앱을 판정하는 데 사용 시간이 필요한가. 잠금·막은 앱·밤 시간은 시계만 보면 되므로
     * '사용 기록 접근'이 꺼져 있어도 걸린다.
     */
    fun needsUsage(packageName: String, exempt: Boolean = false): Boolean {
        val own = appMinutes[packageName]
        if (own == 0) return false
        if (exempt) return own != null
        return !locked && (totalMinutes > 0 || own != null)
    }
}

enum class BlockReason { LOCKED, BLOCKED, NIGHT, TOTAL, APP }

/** 지금 이 앱을 가려야 하는가. 안드로이드 API 에 의존하지 않는다. JVM 단위 테스트 대상. */
object LimitRule {

    fun isNight(minuteOfDay: Int, start: Int, end: Int): Boolean = when {
        start == end -> false
        start < end -> minuteOfDay in start until end
        else -> minuteOfDay >= start || minuteOfDay < end
    }

    /**
     * 가려야 하면 이유, 아니면 null.
     *
     * [alwaysAllowed](전화·긴급전화·홈 화면·이 앱 등)는 어떤 제한에도 안 걸린다. [exempt] 는
     * 부모가 허용해 둔 앱으로, 전체 제한은 안 받지만 그 앱을 콕 집어 막거나 시간을 정하면
     * 걸린다. 순서는 "더 크게 막는 것 먼저"다 — 밤이면서 시간도 다 썼을 때 아이에게
     * "밤이라서"라고 말해야 내일 아침에 풀릴 줄 안다.
     */
    fun decide(
        limits: UsageLimits,
        packageName: String,
        alwaysAllowed: Boolean,
        nowMillis: Long,
        minuteOfDay: Int,
        appUsedMillis: Long,
        totalUsedMillis: Long,
        exempt: Boolean = false,
    ): BlockReason? {
        if (alwaysAllowed || nowMillis < limits.unlockUntil) return null
        if (limits.locked && !exempt) return BlockReason.LOCKED
        val appLimit = limits.appMinutes[packageName]
        if (appLimit == 0) return BlockReason.BLOCKED
        if (!exempt) {
            if (limits.nightEnabled &&
                isNight(minuteOfDay, limits.nightStartMinute, limits.nightEndMinute)
            ) {
                return BlockReason.NIGHT
            }
            if (limits.totalMinutes > 0 && totalUsedMillis >= limits.totalMinutes * MINUTE_MILLIS) {
                return BlockReason.TOTAL
            }
        }
        if (appLimit == null) return null
        return if (appUsedMillis >= appLimit * MINUTE_MILLIS) BlockReason.APP else null
    }

    private const val MINUTE_MILLIS = 60_000L
}
