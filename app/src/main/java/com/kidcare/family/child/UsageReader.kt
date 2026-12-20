package com.kidcare.family.child

import android.app.AppOpsManager
import android.app.usage.UsageEvents
import android.app.usage.UsageStatsManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.drawable.Drawable
import android.os.Build
import android.os.Process
import android.provider.Settings
import android.provider.Telephony
import android.telecom.TelecomManager
import com.google.firebase.firestore.Blob
import com.kidcare.family.core.model.AppIconDoc
import com.kidcare.family.logic.UsageCalculator
import com.kidcare.family.logic.UsageEvent
import com.kidcare.family.logic.UsageLimits
import java.io.ByteArrayOutputStream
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

    /**
     * [sinceMillis] 뒤에 마지막으로 앞에 나온 앱. 접근성 신호를 안 보내거나 늦게 보내는 앱이
     * 있어(실기기: 플레이 스토어를 다시 열면 한참 신호가 없었다) 사용 기록으로도 확인한다.
     * 그 사이 바뀐 것이 없거나 권한이 없으면 null.
     */
    fun resumedSince(sinceMillis: Long, nowMillis: Long): String? {
        if (!hasUsageAccess()) return null
        val manager = context.getSystemService(UsageStatsManager::class.java)
        val raw = manager.queryEvents(sinceMillis, nowMillis) ?: return null
        val item = UsageEvents.Event()
        var last: String? = null
        while (raw.hasNextEvent()) {
            raw.getNextEvent(item)
            if (item.eventType == ACTIVITY_RESUMED) last = item.packageName
        }
        return last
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
     * 홈 화면에 아이콘은 없지만 1분 넘게 쓴 화면(통화 화면 등): 패키지 → 이름. 막을 수는 없고
     * 보여주기만 한다. 홈 화면과 시스템 UI 는 앱이 아니라 화면 그 자체라 뺀다.
     */
    fun usedWithoutIcon(usage: Map<String, Long>, launchable: Set<String>): Map<String, String> {
        val screen = homeApps() + "com.android.systemui"
        return usage.filter { (pkg, millis) -> millis >= 60_000L && pkg !in launchable && pkg !in screen }
            .keys.mapNotNull { pkg ->
                runCatching {
                    pkg to labels.getOrPut(pkg) {
                        packages.getApplicationInfo(pkg, 0).loadLabel(packages).toString()
                    }
                }.getOrNull()
            }.toMap()
    }

    private fun homeApps(): Set<String> {
        val home = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_HOME)
        return packages.queryIntentActivities(home, 0)
            .map { it.activityInfo.packageName }
            .filterTo(HashSet()) { it != SETTINGS_PACKAGE }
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
            packageName !in essentialApps()
    }

    private fun launchers() = packages.queryIntentActivities(
        Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER), 0,
    )

    /**
     * 어떤 제한에도 안 걸리고 부모도 막을 수 없는 것: 이 앱, 홈 화면, 시스템 화면, 전화·긴급전화.
     * 아이가 부모나 119 에 전화할 길은 어떤 설정으로도 닫지 않는다.
     *
     * 설정 앱은 홈 화면 후보(FallbackHome)로 잡히지만 일부러 뺀다 — 넣으면 막혀 있는 동안
     * 아이가 설정에서 이 기능을 꺼 버릴 수 있다.
     */
    fun essentialApps(): Set<String> {
        val homes = homeApps()
        val dialer = context.getSystemService(TelecomManager::class.java)?.defaultDialerPackage
        return buildSet {
            add(context.packageName)
            addAll(homes)
            dialer?.let { add(it) }
            addAll(ESSENTIAL)
        }
    }

    /**
     * 따로 정하지 않으면 잠가도 쓸 수 있는 기본 앱: 문자·연락처·카메라·시계·메모. 부모가 하나씩
     * 바꿀 수 있다. 시계가 여기 있는 이유: 밤 시간이 아침까지면 알람시계 화면까지 가려져
     * 알람을 못 끈다.
     */
    fun basicApps(): Set<String> {
        val sms = Telephony.Sms.getDefaultSmsPackage(context)
        return if (sms == null) BASIC else BASIC + sms
    }

    /** 전체 제한에서 빠지는 앱인가. 설정은 어떻게 골라도 빠지지 않는다. */
    fun isExempt(packageName: String, limits: UsageLimits): Boolean =
        packageName != SETTINGS_PACKAGE &&
            limits.isExempt(packageName, packageName in basicApps())

    /** 폰 전체 시간에 넣는 앱들의 합. 전화와 허용한 앱은 시간을 먹지 않는다. */
    fun totalMillis(usage: Map<String, Long>, limits: UsageLimits): Long {
        val counted = launchers().mapTo(HashSet()) { it.activityInfo.packageName } - essentialApps()
        return usage.filterKeys { it in counted && !isExempt(it, limits) }.values.sum()
    }

    /** 앱 목록이나 앱 버전이 바뀌면 달라지는 값. 아이콘을 다시 올릴지 정한다. */
    fun iconsVersion(): String {
        val stamps = launchers().map { it.activityInfo.packageName }.distinct().sorted().map { pkg ->
            val updated = runCatching { packages.getPackageInfo(pkg, 0).lastUpdateTime }.getOrDefault(0L)
            "$pkg:$updated"
        }
        // 앞의 숫자는 아이콘을 담는 방식의 판. 바꾸면 모든 아이 폰이 다시 올린다.
        return "2-${stamps.hashCode()}"
    }

    /**
     * 부모 화면에 보일 앱 아이콘. 이 폰에 보이는 모양 그대로 작은 그림으로 만든다.
     *
     * ponytail: 문서 하나에 담는다(Firestore 한 문서 1MiB). 넘치는 앱은 글자 아이콘으로 보인다 —
     * 앱이 수백 개인 폰이 문제가 되면 문서를 나눈다.
     */
    fun appIcons(): List<AppIconDoc> {
        var total = 0
        val result = ArrayList<AppIconDoc>()
        for (info in launchers().distinctBy { it.activityInfo.packageName }) {
            val pkg = info.activityInfo.packageName
            val bytes = runCatching { render(info.loadIcon(packages)) }.getOrNull() ?: continue
            total += bytes.size
            if (total > MAX_ICON_BYTES) break
            result.add(AppIconDoc(pkg, Blob.fromBytes(bytes)))
        }
        return result
    }

    private fun render(icon: Drawable): ByteArray {
        val bitmap = Bitmap.createBitmap(ICON_PIXELS, ICON_PIXELS, Bitmap.Config.ARGB_8888)
        icon.setBounds(0, 0, ICON_PIXELS, ICON_PIXELS)
        icon.draw(Canvas(bitmap))
        val out = ByteArrayOutputStream()
        @Suppress("DEPRECATION")
        bitmap.compress(Bitmap.CompressFormat.WEBP, 80, out)
        bitmap.recycle()
        return out.toByteArray()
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

        const val ICON_PIXELS = 72
        const val MAX_ICON_BYTES = 900_000

        val ESSENTIAL = listOf(
            "com.android.systemui",
            // 전화·통화 화면
            "com.android.phone", "com.android.server.telecom", "com.android.incallui",
            "com.samsung.android.incallui", "com.samsung.android.dialer",
            "com.google.android.dialer", "com.android.dialer", "com.skt.prod.dialer",
            // 긴급 상황·재난 알림
            "com.android.cellbroadcastreceiver", "com.google.android.cellbroadcastreceiver",
            "com.android.emergency", "com.sec.android.app.safetyassurance",
            "com.google.android.apps.safetyhub",
        )

        val BASIC = setOf(
            // 카메라
            "com.sec.android.app.camera", "com.android.camera", "com.android.camera2",
            "com.google.android.GoogleCamera",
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
