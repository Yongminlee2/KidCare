package com.kidcare.family.child

import android.content.Context
import com.kidcare.family.core.LimitRepository
import com.kidcare.family.core.model.AppUsageDoc
import com.kidcare.family.core.model.LimitsDoc
import com.kidcare.family.core.model.UsageDoc
import com.kidcare.family.logic.DayPicker
import com.kidcare.family.logic.UsageLimits
import java.time.ZoneId
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/** 사용 시간 제한을 서버에서 받아 폰에 저장하고, 부모가 물으면 사용 기록을 올린다. */
class LimitSync(private val context: Context) {

    suspend fun refresh(familyId: String, childUid: String) {
        val doc = LimitRepository.fetchLimits(familyId, childUid)
        LimitStore(context).save(familyId, doc.toLimits())
    }

    suspend fun reportUsage(familyId: String, childUid: String) {
        val doc = withContext(Dispatchers.Default) { buildUsage(System.currentTimeMillis()) }
        LimitRepository.saveUsage(familyId, childUid, doc)
    }

    private fun buildUsage(now: Long): UsageDoc {
        val reader = UsageReader(context)
        val usage = reader.todayMillis(now)
        val allowed = reader.alwaysAllowed()
        val apps = reader.launchableApps()
            .filterKeys { it !in allowed }
            .map { (pkg, label) -> AppUsageDoc(pkg, label, ((usage[pkg] ?: 0L) / 60_000L).toInt()) }
            .sortedWith(compareByDescending<AppUsageDoc> { it.minutes }.thenBy { it.label })
        return UsageDoc(
            dayKey = DayPicker.todayKey(ZoneId.systemDefault(), now),
            updatedAt = now,
            totalMinutes = (reader.totalMillis(usage) / 60_000L).toInt(),
            apps = apps,
            usageAccess = reader.hasUsageAccess(),
            blocker = reader.isBlockerEnabled(),
            uninstallGuard = UninstallGuard.isActive(context),
            canLock = true,
        )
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
)
