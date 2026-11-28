package com.kidcare.family.child

import android.app.AppOpsManager
import android.app.usage.UsageEvents
import android.app.usage.UsageStatsManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Process
import android.provider.Settings
import android.provider.Telephony
import android.telecom.TelecomManager
import com.kidcare.family.logic.UsageCalculator
import com.kidcare.family.logic.UsageEvent
import java.time.Instant
import java.time.ZoneId
import java.util.concurrent.ConcurrentHashMap

/**
 * 아이 폰의 사용 시간과 앱 목록. 계산은 [UsageCalculator] 가 하고 여기는 안드로이드에서
 * 재료를 꺼낸다.
 */
class UsageReader(private val context: Context) {

    private val packages: PackageManager get() = context.packageManager

    /** '사용 기록 접근' 권한. 설정 화면에서 사람이 켜야 한다. */
    fun hasUsageAccess(): Boolean {
        val ops = context.getSystemService(AppOpsManager::class.java)
        val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            ops.unsafeCheckOpNoThrow(AppOpsManager.OPSTR_GET_USAGE_STATS, Process.myUid(), context.packageName)
        } else {
            @Suppress("DEPRECATION")
            ops.checkOpNoThrow(AppOpsManager.OPSTR_GET_USAGE_STATS, Process.myUid(), context.packageName)
        }
        return mode == AppOpsManager.MODE_ALLOWED
    }

    /** 접근성 설정에서 앱 가리기([LimitAccessibilityService])가 켜져 있는가. */
    fun isBlockerEnabled(): Boolean {
        val enabled = Settings.Secure.getString(
            context.contentResolver, Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES,
        ).orEmpty()
        val own = ComponentName(context, LimitAccessibilityService::class.java)
        return enabled.split(':').any { ComponentName.unflattenFromString(it) == own }
    }

    /** 오늘 자정부터 [nowMillis] 까지 앱별 사용 시간(밀리초). 권한이 없으면 빈 표. */
    fun todayMillis(nowMillis: Long): Map<String, Long> {
        if (!hasUsageAccess()) return emptyMap()
        val zone = ZoneId.systemDefault()
        val dayStart = Instant.ofEpochMilli(nowMillis).atZone(zone).toLocalDate()
            .atStartOfDay(zone).toInstant().toEpochMilli()
        val manager = context.getSystemService(UsageStatsManager::class.java)
        // 자정 전에 켜서 아직 쓰는 앱을 놓치지 않게 앞쪽을 넉넉히 읽고, 계산이 자정에서 자른다.
        val raw = manager.queryEvents(dayStart - LOOKBACK_MILLIS, nowMillis) ?: return emptyMap()
        val events = ArrayList<UsageEvent>()
        val item = UsageEvents.Event()
        while (raw.hasNextEvent()) {
            raw.getNextEvent(item)
            val type = when (item.eventType) {
                ACTIVITY_RESUMED -> UsageEvent.Type.FOREGROUND
                ACTIVITY_PAUSED -> UsageEvent.Type.BACKGROUND
                SCREEN_NON_INTERACTIVE, DEVICE_SHUTDOWN -> UsageEvent.Type.SCREEN_OFF
                else -> continue
            }
            events.add(UsageEvent(item.packageName.orEmpty(), type, item.timeStamp))
        }
        return UsageCalculator.foregroundMillis(events, dayStart, nowMillis)
    }

    /**
     * 홈 화면에 아이콘이 있는 앱들: 패키지 → 이름. 이름 읽기는 앱마다 그 앱의 리소스를 열어
     * 느리므로(부모가 사용 시간을 물을 때 기다리는 시간의 대부분이었다) 한 번 읽은 이름은
     * 프로세스가 사는 동안 기억한다.
     */
    fun launchableApps(): Map<String, String> = launchers().associate {
        val pkg = it.activityInfo.packageName
        pkg to labels.getOrPut(pkg) { it.loadLabel(packages).toString() }
    }

    /**
     * 이 화면을 가려도 되는가. **홈 화면에 아이콘이 있는 앱만** 가린다. 아이콘이 없는 것은
     * 아이가 직접 여는 앱이 아니라 시스템이 띄우는 화면이다 — 재난 알림, 권한 창, 설치 확인
     * 같은 것을 밤 시간이라고 가리면 안 된다.
     *
     * 사용 기록 접근이 아직 꺼져 있으면 설정 앱은 열어 둔다. 밤 시간에 접근성부터 켜면 설정이
     * 곧바로 가려져 남은 권한을 켤 길이 없다.
     */
    fun isBlockable(packageName: String, locked: Boolean = false): Boolean {
        // 전체 잠금 중에는 이 예외가 없다 — 설정이 열려 있으면 아이가 잠금을 꺼 버린다.
        if (packageName == SETTINGS_PACKAGE && !locked && !hasUsageAccess()) return false
        return packages.getLaunchIntentForPackage(packageName) != null &&
            packageName !in alwaysAllowed()
    }

    private fun launchers() = packages.queryIntentActivities(
        Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER), 0,
    )

    /**
     * 어떤 제한에도 안 걸리는 앱: 이 앱, 홈 화면, 시스템 화면, 전화·연락처·긴급전화, 문자,
     * 기본 카메라, 시계·알람, 메모. 전체 잠금 중에도 이것들은 쓸 수 있다.
     *
     * 시계를 넣는 이유: 밤 시간이 아침까지면 알람시계 화면까지 가려져 알람을 못 끈다.
     * 설정 앱은 홈 화면 후보(FallbackHome)로 잡히지만 일부러 뺀다 — 넣으면 막혀 있는 동안
     * 아이가 설정에서 이 기능을 꺼 버릴 수 있다.
     */
    fun alwaysAllowed(): Set<String> {
        val home = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_HOME)
        val homes = packages.queryIntentActivities(home, 0)
            .map { it.activityInfo.packageName }
            .filter { it != SETTINGS_PACKAGE }
        val dialer = context.getSystemService(TelecomManager::class.java)?.defaultDialerPackage
        val sms = Telephony.Sms.getDefaultSmsPackage(context)
        return buildSet {
            add(context.packageName)
            addAll(homes)
            dialer?.let { add(it) }
            sms?.let { add(it) }
            addAll(SYSTEM_ALLOWED)
        }
    }

    /** 폰 전체 시간에 넣는 앱들의 합. 늘 되는 앱(전화 등)은 시간을 먹지 않는다. */
    fun totalMillis(usage: Map<String, Long>): Long {
        val counted = launchers().mapTo(HashSet()) { it.activityInfo.packageName } - alwaysAllowed()
        return usage.filterKeys { it in counted }.values.sum()
    }

    private companion object {
        /** [launchableApps] 가 읽어 둔 앱 이름. */
        val labels = ConcurrentHashMap<String, String>()

        // UsageEvents.Event 의 값. 상수 이름이 안드로이드 버전마다 달라 숫자로 둔다.
        const val ACTIVITY_RESUMED = 1
        const val ACTIVITY_PAUSED = 2
        const val SCREEN_NON_INTERACTIVE = 16
        const val DEVICE_SHUTDOWN = 26

        const val LOOKBACK_MILLIS = 12 * 60 * 60 * 1000L
        const val SETTINGS_PACKAGE = "com.android.settings"

        val SYSTEM_ALLOWED = listOf(
            "com.android.systemui",
            // 전화·통화 화면
            "com.android.phone", "com.android.server.telecom", "com.android.incallui",
            "com.samsung.android.incallui", "com.samsung.android.dialer",
            "com.google.android.dialer", "com.android.dialer", "com.skt.prod.dialer",
            // 카메라
            "com.sec.android.app.camera", "com.android.camera", "com.android.camera2",
            "com.google.android.GoogleCamera",
            // 긴급 상황·재난 알림
            "com.android.cellbroadcastreceiver", "com.google.android.cellbroadcastreceiver",
            "com.android.emergency", "com.sec.android.app.safetyassurance",
            "com.google.android.apps.safetyhub",
            // 시계·알람
            "com.sec.android.app.clockpackage", "com.google.android.deskclock", "com.android.deskclock",
            // 연락처
            "com.samsung.android.app.contacts", "com.google.android.contacts", "com.android.contacts",
            // 문자
            "com.samsung.android.messaging", "com.google.android.apps.messaging", "com.android.mms",
            "com.android.messaging",
            // 메모
            "com.samsung.android.app.notes", "com.samsung.android.app.memo",
            "com.google.android.keep", "com.sec.android.app.memo", "com.android.notes",
        )
    }
}
