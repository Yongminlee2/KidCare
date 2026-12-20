package com.kidcare.family.child

import android.content.Context
import android.util.Log
import com.kidcare.family.core.LimitRepository
import com.kidcare.family.core.model.AppIconsDoc
import com.kidcare.family.core.model.AppUsageDoc
import com.kidcare.family.core.model.LimitsDoc
import com.kidcare.family.core.model.UsageDoc
import com.kidcare.family.logic.DayPicker
import com.kidcare.family.logic.UsageLimits
import java.time.ZoneId
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/** 사용 시간 제한을 서버에서 받아 폰에 저장하고, 부모가 물으면 사용 기록을 올린다. */
class LimitSync(private val context: Context) {

    suspend fun refresh(familyId: String, childUid: String) {
        val doc = LimitRepository.fetchLimits(familyId, childUid)
        LimitStore(context).save(familyId, doc.toLimits())
    }

    suspend fun reportUsage(familyId: String, childUid: String) {
        val iconsVersion = uploadIconsIfChanged(familyId, childUid)
        val limits = LimitStore(context).load(familyId)
        val doc = withContext(Dispatchers.Default) {
            buildUsage(System.currentTimeMillis(), limits, iconsVersion)
        }
        LimitRepository.saveUsage(familyId, childUid, doc)
        try {
            uploadHistory(familyId, childUid)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            Log.w("LimitSync", "지난 사용 기록을 못 올렸다", e)
        }
    }

    /**
     * 아직 안 올린 지난 날의 사용 시간을 날짜별로 올린다. 안드로이드가 사용 기록을 며칠만
     * 갖고 있어 [HISTORY_DAYS] 보다 앞은 되살릴 수 없다.
     */
    suspend fun uploadHistory(familyId: String, childUid: String) {
        if (!UsageReader(context).hasUsageAccess()) return
        val zone = ZoneId.systemDefault()
        val sent = context.getSharedPreferences("kidcare_history", Context.MODE_PRIVATE)
        val today = DayPicker.todayKey(zone, System.currentTimeMillis())
        val limits = LimitStore(context).load(familyId)
        for (day in DayPicker.daysAfter(sent.getString(familyId, null), today, HISTORY_DAYS)) {
            val doc = withContext(Dispatchers.Default) {
                buildUsage(DayPicker.rangeOf(day, zone).last, limits, "")
            }
            val used = doc.apps.filter { it.minutes > 0 }
            val others = doc.others.filter { it.minutes > 0 }
            if (used.isNotEmpty() || others.isNotEmpty()) {
                LimitRepository.saveUsageDay(
                    familyId, childUid, doc.copy(apps = used, others = others),
                )
            }
            sent.edit().putString(familyId, day).apply()
        }
    }

    /** 아이콘은 크므로 앱 목록이 바뀐 때에만 올린다. 실패해도 사용 기록은 올라가야 한다. */
    private suspend fun uploadIconsIfChanged(familyId: String, childUid: String): String = try {
        val reader = UsageReader(context)
        val version = withContext(Dispatchers.Default) { reader.iconsVersion() }
        val sent = context.getSharedPreferences("kidcare_icons", Context.MODE_PRIVATE)
        if (sent.getString(familyId, null) != version) {
            val icons = withContext(Dispatchers.Default) { reader.appIcons() }
            LimitRepository.saveIcons(familyId, childUid, AppIconsDoc(version, icons))
            sent.edit().putString(familyId, version).apply()
        }
        version
    } catch (e: CancellationException) {
        throw e
    } catch (e: Exception) {
        Log.w("LimitSync", "앱 아이콘을 못 올렸다", e)
        ""
    }

    /** [now] 가 속한 날의 자정부터 [now] 까지. 아이 폰의 사용 시간 화면도 이것으로 그린다. */
    fun buildUsage(now: Long, limits: UsageLimits, iconsVersion: String): UsageDoc {
        val reader = UsageReader(context)
        val usage = reader.todayMillis(now)
        val essential = reader.essentialApps()
        val basic = reader.basicApps()
        val launchable = reader.launchableApps()
        val (others, apps) = (launchable + reader.usedWithoutIcon(usage, launchable.keys))
            .map { (pkg, label) ->
                AppUsageDoc(pkg, label, ((usage[pkg] ?: 0L) / 60_000L).toInt(), basic = pkg in basic)
            }
            .sortedWith(compareByDescending<AppUsageDoc> { it.minutes }.thenBy { it.label })
            .partition { it.packageName in essential || it.packageName !in launchable }
        return UsageDoc(
            dayKey = DayPicker.todayKey(ZoneId.systemDefault(), now),
            updatedAt = now,
            totalMinutes = (reader.totalMillis(usage, limits) / 60_000L).toInt(),
            apps = apps,
            others = others,
            usageAccess = reader.hasUsageAccess(),
            blocker = reader.isBlockerEnabled(),
            uninstallGuard = UninstallGuard.isActive(context),
            canLock = true,
            iconsVersion = iconsVersion,
        )
    }

    private companion object {
        const val HISTORY_DAYS = 7L
    }
}

fun LimitsDoc.toLimits() = UsageLimits(
    totalMinutes = totalMinutes,
    appMinutes = apps.filter { it.packageName.isNotEmpty() && it.minutes >= 0 }
        .associate { it.packageName to it.minutes },
    nightEnabled = nightEnabled,
    nightStartMinute = nightStartMinute,
    nightEndMinute = nightEndMinute,
    unlockUntil = unlockUntil,
    locked = locked,
    alwaysOn = alwaysOn.toSet(),
    lockable = lockable.toSet(),
)
