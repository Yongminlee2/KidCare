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

    private fun buildUsage(now: Long, limits: UsageLimits, iconsVersion: String): UsageDoc {
        val reader = UsageReader(context)
        val usage = reader.todayMillis(now)
        val essential = reader.essentialApps()
        val basic = reader.basicApps()
        val apps = reader.launchableApps()
            .filterKeys { it !in essential }
            .map { (pkg, label) ->
                AppUsageDoc(pkg, label, ((usage[pkg] ?: 0L) / 60_000L).toInt(), basic = pkg in basic)
            }
            .sortedWith(compareByDescending<AppUsageDoc> { it.minutes }.thenBy { it.label })
        return UsageDoc(
            dayKey = DayPicker.todayKey(ZoneId.systemDefault(), now),
            updatedAt = now,
            totalMinutes = (reader.totalMillis(usage, limits) / 60_000L).toInt(),
            apps = apps,
            usageAccess = reader.hasUsageAccess(),
            blocker = reader.isBlockerEnabled(),
            uninstallGuard = UninstallGuard.isActive(context),
            canLock = true,
            iconsVersion = iconsVersion,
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
    alwaysOn = alwaysOn.toSet(),
    lockable = lockable.toSet(),
)
