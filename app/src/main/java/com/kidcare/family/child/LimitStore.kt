package com.kidcare.family.child

import android.content.Context
import android.content.SharedPreferences
import com.kidcare.family.logic.UsageLimits
import org.json.JSONArray
import org.json.JSONObject

/**
 * 부모가 정한 사용 시간 제한을 아이 폰에 저장한다. 앱 가리기는 인터넷 없이도, 재부팅
 * 직후에도 돌아야 하므로 판정할 때마다 서버를 읽지 않고 여기를 읽는다.
 *
 * 가족 ID 를 함께 저장해 두고, 다른 가족으로 다시 연결하면 옛 제한은 없는 것으로 본다.
 */
class LimitStore(context: Context) {

    private val prefs = context.getSharedPreferences("kidcare_limits", Context.MODE_PRIVATE)

    fun save(familyId: String, limits: UsageLimits) {
        val apps = JSONObject()
        limits.appMinutes.forEach { (pkg, minutes) -> apps.put(pkg, minutes) }
        val json = JSONObject()
            .put("total", limits.totalMinutes)
            .put("apps", apps)
            .put("night", limits.nightEnabled)
            .put("nightStart", limits.nightStartMinute)
            .put("nightEnd", limits.nightEndMinute)
            .put("unlockUntil", limits.unlockUntil)
            .put("locked", limits.locked)
            .put("alwaysOn", JSONArray(limits.alwaysOn))
            .put("lockable", JSONArray(limits.lockable))
        prefs.edit().putString(KEY_FAMILY, familyId).putString(KEY_JSON, json.toString()).apply()
    }

    fun load(familyId: String): UsageLimits {
        if (prefs.getString(KEY_FAMILY, null) != familyId) return UsageLimits()
        val text = prefs.getString(KEY_JSON, null) ?: return UsageLimits()
        return runCatching {
            val json = JSONObject(text)
            val apps = json.getJSONObject("apps")
            UsageLimits(
                totalMinutes = json.getInt("total"),
                appMinutes = apps.keys().asSequence().associateWith { apps.getInt(it) },
                nightEnabled = json.getBoolean("night"),
                nightStartMinute = json.getInt("nightStart"),
                nightEndMinute = json.getInt("nightEnd"),
                unlockUntil = json.getLong("unlockUntil"),
                locked = json.optBoolean("locked"),
                alwaysOn = json.optJSONArray("alwaysOn").toStringSet(),
                lockable = json.optJSONArray("lockable").toStringSet(),
            )
        }.getOrDefault(UsageLimits())
    }

    /** 저장 값이 바뀌면 [onChange] 를 부른다. 돌려받은 함수를 부르면 그만 듣는다. */
    fun watch(onChange: () -> Unit): () -> Unit {
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { _, _ -> onChange() }
        prefs.registerOnSharedPreferenceChangeListener(listener)
        return { prefs.unregisterOnSharedPreferenceChangeListener(listener) }
    }

    private fun JSONArray?.toStringSet(): Set<String> =
        if (this == null) emptySet() else (0 until length()).mapTo(HashSet()) { getString(it) }

    private companion object {
        const val KEY_FAMILY = "family_id"
        const val KEY_JSON = "limits"
    }
}
