package com.kidcare.family.child

import android.content.Intent
import android.graphics.drawable.Drawable
import android.os.Bundle
import android.provider.Settings
import android.util.Log
import android.view.View
import androidx.appcompat.app.AppCompatActivity
import androidx.lifecycle.lifecycleScope
import com.kidcare.family.R
import com.kidcare.family.core.AuthGateway
import com.kidcare.family.core.LimitRepository
import com.kidcare.family.core.RoleStore
import com.kidcare.family.core.model.UsageDoc
import com.kidcare.family.databinding.ActivityChildUsageBinding
import com.kidcare.family.databinding.ItemAppLimitBinding
import com.kidcare.family.guardian.TimelineText
import com.kidcare.family.logic.DayPicker
import java.time.ZoneId
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/**
 * 아이가 자기 폰 사용 시간을 보는 화면. 오늘은 폰의 기록으로 바로 계산하고, 지난 날은 올려 둔
 * 문서를 읽되 없으면 폰에 남아 있는 기록으로 계산한다.
 */
class ChildUsageActivity : AppCompatActivity() {

    private lateinit var binding: ActivityChildUsageBinding

    /** 지난 날을 보는 중이면 그 날(dayKey), 오늘이면 null. */
    private var pastDay: String? = null
    private var loadJob: Job? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        binding = ActivityChildUsageBinding.inflate(layoutInflater)
        setContentView(binding.root)
        binding.toolbar.setNavigationOnClickListener { finish() }
        binding.prevDayButton.setOnClickListener { changeDay(-1) }
        binding.nextDayButton.setOnClickListener { changeDay(1) }
        binding.permissionButton.setOnClickListener {
            startActivity(Intent(Settings.ACTION_USAGE_ACCESS_SETTINGS))
        }
    }

    override fun onResume() {
        super.onResume()
        load()
    }

    private fun today() = DayPicker.todayKey(ZoneId.systemDefault(), System.currentTimeMillis())

    private fun changeDay(days: Long) {
        val today = today()
        pastDay = DayPicker.shift(pastDay ?: today, days).takeIf { it < today }
        load()
    }

    private fun load() {
        loadJob?.cancel()
        val day = pastDay
        binding.dayHeader.text = TimelineText.dayHeader(
            this,
            DayPicker.header(day ?: today(), ZoneId.systemDefault(), System.currentTimeMillis()),
        )
        binding.nextDayButton.isEnabled = day != null
        binding.nextDayButton.alpha = if (day != null) 1f else 0.35f
        binding.permissionButton.visibility =
            if (UsageReader(this).hasUsageAccess()) View.GONE else View.VISIBLE
        binding.totalText.text = "…"
        binding.appList.removeAllViews()
        val familyId = RoleStore(this).familyId ?: return
        loadJob = lifecycleScope.launch {
            val doc = day?.let { stored(familyId, it) } ?: onPhone(familyId, day)
            val icons = withContext(Dispatchers.Default) {
                (doc.apps + doc.others).filter { it.minutes > 0 }.mapNotNull { app ->
                    runCatching { packageManager.getApplicationIcon(app.packageName) }
                        .getOrNull()?.let { app.packageName to it }
                }.toMap()
            }
            render(doc, day != null, icons)
        }
    }

    private suspend fun stored(familyId: String, day: String): UsageDoc? = try {
        AuthGateway.currentUid()?.let { LimitRepository.fetchUsageDay(familyId, it, day) }
    } catch (e: CancellationException) {
        throw e
    } catch (e: Exception) {
        Log.d("ChildUsageActivity", "올려 둔 기록을 못 읽었다", e)
        null
    }

    private suspend fun onPhone(familyId: String, day: String?): UsageDoc =
        withContext(Dispatchers.Default) {
            val now = day?.let { DayPicker.rangeOf(it, ZoneId.systemDefault()).last }
                ?: System.currentTimeMillis()
            LimitSync(applicationContext)
                .buildUsage(now, LimitStore(applicationContext).load(familyId), "")
        }

    private fun render(doc: UsageDoc, past: Boolean, icons: Map<String, Drawable>) {
        val used = (doc.apps + doc.others).filter { it.minutes > 0 }.sortedByDescending { it.minutes }
        binding.totalText.text = when {
            past && used.isEmpty() -> getString(R.string.timeline_empty)
            past -> getString(R.string.timeline_summary_day, duration(doc.totalMinutes))
            !doc.usageAccess -> ""
            else -> getString(R.string.limits_today_format, duration(doc.totalMinutes))
        }
        val longest = used.firstOrNull()?.minutes ?: return
        for (app in used) {
            val row = ItemAppLimitBinding.inflate(layoutInflater, binding.appList, false)
            row.appRow.isClickable = false
            row.appBlockSwitch.visibility = View.GONE
            row.appName.text = app.label
            row.appDetail.text = duration(app.minutes)
            row.appInitial.text = app.label.take(1).uppercase()
            icons[app.packageName]?.let {
                row.appIcon.setImageDrawable(it)
                row.appIcon.visibility = View.VISIBLE
                row.appInitial.visibility = View.INVISIBLE
            }
            row.appBar.progress = (app.minutes * 100 / longest).coerceAtLeast(3)
            binding.appList.addView(row.root)
        }
    }

    private fun duration(minutes: Int) = TimelineText.duration(this, minutes * 60_000L)
}
