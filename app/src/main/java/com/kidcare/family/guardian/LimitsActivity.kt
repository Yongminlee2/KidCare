package com.kidcare.family.guardian

import android.content.res.ColorStateList
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.os.Bundle
import android.text.InputFilter
import android.text.SpannableStringBuilder
import android.text.Spanned
import android.text.style.ForegroundColorSpan
import android.util.Log
import android.view.View
import android.view.animation.DecelerateInterpolator
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.LinearLayout
import androidx.activity.OnBackPressedCallback
import androidx.appcompat.app.AppCompatActivity
import androidx.core.content.ContextCompat
import androidx.lifecycle.lifecycleScope
import com.google.android.material.chip.Chip
import com.google.android.material.dialog.MaterialAlertDialogBuilder
import com.google.android.material.timepicker.MaterialTimePicker
import com.google.android.material.timepicker.TimeFormat
import com.google.firebase.firestore.FirebaseFirestore
import com.google.firebase.firestore.Source
import com.kidcare.family.R
import com.kidcare.family.core.AuthGateway
import com.kidcare.family.core.FamilyRepository
import com.kidcare.family.core.LimitRepository
import com.kidcare.family.core.RoleStore
import com.kidcare.family.core.errorMessage
import com.kidcare.family.core.model.AppLimitDoc
import com.kidcare.family.core.model.FavoriteDoc
import com.kidcare.family.core.model.LimitsDoc
import com.kidcare.family.core.model.UsageDoc
import com.kidcare.family.databinding.ActivityLimitsBinding
import com.kidcare.family.databinding.ItemAppLimitBinding
import com.kidcare.family.logic.DayPicker
import java.text.DateFormat
import java.time.ZoneId
import java.util.Date
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.coroutines.tasks.await
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

/**
 * 부모가 아이 폰의 사용 시간 제한을 정하는 화면.
 *
 * 설정은 [저장]을 눌러야 나간다 — 앱 여러 개를 고르는 동안 하나마다 아이 폰에 명령을
 * 보내면 쓰기가 그만큼 늘고, 부모가 정하다 만 중간 상태가 아이 폰에 먼저 걸린다.
 * "30분 풀어주기"만 곧바로 나간다.
 *
 * "저장했어요"와 "아이 폰에 적용했어요"를 나눠 말한다. 아이 폰이 꺼져 있으면 설정은
 * 서버에 있을 뿐 아직 안 걸린 것이다. "적용했어요"는 아이 폰이 설정을 받았고, 사용 기록까지
 * 올려 권한 두 개가 켜져 있다고 확인된 때에만 말한다 — 옛 버전 앱은 설정 받기 명령에
 * 완료라고 답하지만 아무것도 가리지 않는다.
 */
class LimitsActivity : AppCompatActivity() {

    private lateinit var binding: ActivityLimitsBinding
    private lateinit var familyId: String
    private lateinit var childUid: String

    /** 서버에 저장돼 있는 값. null 이면 아직 못 읽었다 — 그동안 편집을 막는다. */
    private var saved: LimitsDoc? = null
    private var draft = LimitsDoc()
    private var usage: UsageDoc? = null
    /** 지난 날을 보는 중이면 그 날(dayKey), 오늘이면 null. */
    private var pastDay: String? = null
    private var pastUsage: UsageDoc? = null
    private var pastLoading = false
    private var pastJob: Job? = null
    private var isIosChild = false
    private var childOutdated = false
    private var ribbonGrown = false

    /** 아이 폰의 앱 아이콘(패키지 → 그림). */
    private var icons: Map<String, Bitmap> = emptyMap()
    private var iconsVersion = ""
    private var iconsJob: Job? = null
    private var usageJob: Job? = null
    private var saveJob: Job? = null

    private val dirty: Boolean
        get() = saved?.let { it.copy(unlockUntil = 0L) != draft.copy(unlockUntil = 0L) } == true

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        binding = ActivityLimitsBinding.inflate(layoutInflater)
        setContentView(binding.root)
        // 둥근 모서리 밖으로 띠의 조각과 줄의 바탕색이 삐져나오지 않게.
        binding.usageRibbon.clipToOutline = true

        val store = RoleStore(this)
        val family = store.familyId
        val child = store.selectedChildUid
        if (family == null || child == null) {
            finish()
            return
        }
        familyId = family
        childUid = child

        binding.toolbar.setNavigationOnClickListener { onBackPressedDispatcher.onBackPressed() }
        onBackPressedDispatcher.addCallback(this, object : OnBackPressedCallback(true) {
            override fun handleOnBackPressed() {
                if (!dirty) finish() else confirmDiscard()
            }
        })
        binding.refreshButton.setOnClickListener { askUsage() }
        binding.prevDayButton.setOnClickListener { changeDay(-1) }
        binding.nextDayButton.setOnClickListener { changeDay(1) }
        binding.unlockButton.setOnClickListener { toggleUnlock() }
        binding.blockAllButton.setOnClickListener { blockAll() }
        binding.unblockAllButton.setOnClickListener {
            changeAndSave(draft.copy(apps = draft.apps.filterNot { it.minutes == 0 }))
        }
        binding.saveButton.setOnClickListener { save() }
        binding.totalSwitch.setOnClickListener {
            draft = draft.copy(totalMinutes = if (binding.totalSwitch.isChecked) DEFAULT_TOTAL_MINUTES else 0)
            render()
        }
        binding.totalButton.setOnClickListener {
            pickMinutes(getString(R.string.limits_total_title), TOTAL_CHOICES, draft.totalMinutes) {
                draft = draft.copy(totalMinutes = it)
                render()
            }
        }
        binding.nightSwitch.setOnClickListener {
            draft = draft.copy(nightEnabled = binding.nightSwitch.isChecked)
            render()
        }
        binding.nightStartButton.setOnClickListener {
            pickTime(draft.nightStartMinute) { draft = draft.copy(nightStartMinute = it); render() }
        }
        binding.nightEndButton.setOnClickListener {
            pickTime(draft.nightEndMinute) { draft = draft.copy(nightEndMinute = it); render() }
        }

        render()
        load()
    }

    /**
     * 폰에 남아 있는 값을 먼저 그리고, 서버 값으로 바꾼다. 부모가 그 사이에 고치기 시작했으면
     * 고친 것을 덮지 않는다.
     */
    private fun load() {
        lifecycleScope.launch {
            try {
                show(Source.CACHE)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                Log.d(TAG, "저장해 둔 값이 없다", e)
            }
            try {
                isIosChild = FirebaseFirestore.getInstance()
                    .collection("families").document(familyId)
                    .collection("members").document(childUid)
                    .get().await().getString("platform") == "ios"
                if (!isIosChild) show(Source.DEFAULT)
                render()
                if (!isIosChild) askUsage()
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                showStatus(errorMessage(this@LimitsActivity, e))
            }
        }
    }

    private suspend fun show(source: Source) {
        val doc = LimitRepository.fetchLimits(familyId, childUid, source)
        if (!dirty) draft = doc
        saved = doc
        render()
        LimitRepository.fetchUsage(familyId, childUid, source)?.let { usage = it }
        render()
        loadIcons()
    }

    private fun loadIcons() {
        val version = usage?.iconsVersion.orEmpty()
        if (version.isEmpty() || version == iconsVersion || iconsJob?.isActive == true) return
        iconsJob = lifecycleScope.launch {
            try {
                val doc = LimitRepository.fetchIcons(familyId, childUid, version) ?: return@launch
                icons = withContext(Dispatchers.Default) {
                    doc.icons.mapNotNull { icon ->
                        val bytes = icon.image.toBytes()
                        BitmapFactory.decodeByteArray(bytes, 0, bytes.size)?.let { icon.packageName to it }
                    }.toMap()
                }
                iconsVersion = doc.version
                render()
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                Log.w(TAG, "앱 아이콘을 못 받았다", e)
            }
        }
    }

    /** 아이 폰에 오늘 사용 시간을 올려 달라고 하고, 대답이 오면 다시 그린다. */
    private fun askUsage() {
        if (isIosChild || usageJob?.isActive == true) return
        usageJob = lifecycleScope.launch {
            // 앞서 받은 값이 있으면 "몇 시에 확인" 줄은 그대로 두고 그 뒤에 덧붙인다.
            binding.usageNote.text = listOf(binding.usageNote.text, getString(R.string.limits_asking))
                .filter { it.isNotEmpty() }.joinToString(" · ")
            val answer = refreshUsage()
            // 아이 폰이 방금 지난 날들을 올렸을 수 있다.
            if (pastDay != null && pastUsage == null) loadPastDay() else render()
            if (answer == ChildApply.Answer.NONE) binding.usageNote.setText(R.string.limits_no_answer)
        }
    }

    private suspend fun refreshUsage(): ChildApply.Answer {
        val result = ChildApply.refreshUsage(familyId, childUid)
        childOutdated = result.answer == ChildApply.Answer.OUTDATED
        result.usage?.let { usage = it }
        loadIcons()
        return result.answer
    }

    private fun today() = DayPicker.todayKey(ZoneId.systemDefault(), System.currentTimeMillis())

    private fun changeDay(days: Long) {
        val today = today()
        pastDay = DayPicker.shift(pastDay ?: today, days).takeIf { it < today }
        loadPastDay()
    }

    private fun loadPastDay() {
        pastJob?.cancel()
        pastUsage = null
        val day = pastDay
        pastLoading = day != null
        render()
        if (day == null) return
        pastJob = lifecycleScope.launch {
            try {
                pastUsage = LimitRepository.fetchUsageDay(familyId, childUid, day)
                pastLoading = false
                render()
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                showStatus(errorMessage(this@LimitsActivity, e))
            }
        }
    }

    /** 설정이 아이 폰에 실제로 걸렸는지 확인해 그 결과를 말한다. */
    private suspend fun applyToChild(written: Boolean) {
        val answer = if (written) refreshUsage() else ChildApply.Answer.NONE
        render()
        val ready = usage?.let { it.usageAccess && it.blocker } == true
        val message = getString(
            when {
                answer == ChildApply.Answer.OUTDATED -> R.string.limits_child_outdated
                answer != ChildApply.Answer.DONE -> R.string.limits_saved_waiting
                usage?.canLock != true && draft.apps.any { it.minutes == 0 } ->
                    R.string.limits_child_outdated
                !ready && draft.toLimitsConfigured() -> R.string.limits_permission_missing
                else -> R.string.limits_saved_applied
            },
        )
        // 삭제 막기 안내는 "적용했어요" 뒤에 덧붙인다 — 바꿔치면 적용됐는지 알 수 없다.
        val suggestGuard = answer == ChildApply.Answer.DONE && ready &&
            usage?.uninstallGuard == false && draft.toLimitsConfigured()
        showStatus(if (suggestGuard) message + "\n" + getString(R.string.limits_guard_missing) else message)
    }

    private fun LimitsDoc.toLimitsConfigured() =
        locked || totalMinutes > 0 || apps.isNotEmpty() || nightEnabled

    private fun save() {
        if (saveJob?.isActive == true) return
        val doc = draft
        saveJob = lifecycleScope.launch {
            showStatus(getString(R.string.limits_saving))
            try {
                // 오프라인이면 쓰기는 대기열에 남아 나중에 나간다(KidCareApp 주석).
                val written = withTimeoutOrNull(ChildApply.SEND_TIMEOUT_MILLIS) {
                    LimitRepository.saveLimits(familyId, childUid, doc)
                    true
                } ?: false
                saved = doc
                render()
                applyToChild(written)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                showStatus(errorMessage(this@LimitsActivity, e))
            }
        }
    }

    private fun toggleUnlock() {
        if (saveJob?.isActive == true || saved == null) return
        saveJob = lifecycleScope.launch {
            showStatus(getString(R.string.limits_saving))
            try {
                val now = FamilyRepository.serverNow(familyId, AuthGateway.currentUid())
                val until = if (isUnlocked(now)) 0L else now + UNLOCK_MILLIS
                val written = withTimeoutOrNull(ChildApply.SEND_TIMEOUT_MILLIS) {
                    LimitRepository.setUnlockUntil(familyId, childUid, until)
                    true
                } ?: false
                saved = saved?.copy(unlockUntil = until)
                draft = draft.copy(unlockUntil = until)
                render()
                applyToChild(written)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                showStatus(errorMessage(this@LimitsActivity, e))
            }
        }
    }

    private fun isUnlocked(now: Long = System.currentTimeMillis()) = draft.unlockUntil > now

    // ------------------------------------------------------------------ 그리기

    private fun render() {
        val loaded = saved != null && !isIosChild
        val past = pastDay
        val report = usage?.takeIf { it.dayKey == today() }
        val shown = if (past == null) report else pastUsage

        // 사용 기록 접근이 꺼진 폰이 올린 0분은 "안 썼다"가 아니라 "모른다"이다.
        val measured = shown?.takeIf { it.usageAccess }
        binding.todayText.text = when {
            past != null && measured != null ->
                getString(R.string.timeline_summary_day, duration(measured.totalMinutes))
            past != null && pastLoading -> "…"
            past != null -> getString(R.string.timeline_empty)
            measured == null -> getString(R.string.limits_today_unknown)
            else -> getString(R.string.limits_today_format, duration(measured.totalMinutes))
        }
        binding.dayHeader.text = TimelineText.dayHeader(
            this, DayPicker.header(past ?: today(), ZoneId.systemDefault(), System.currentTimeMillis()),
        )
        binding.prevDayButton.isEnabled = !isIosChild
        binding.nextDayButton.isEnabled = past != null
        binding.prevDayButton.alpha = if (binding.prevDayButton.isEnabled) 1f else 0.35f
        binding.nextDayButton.alpha = if (binding.nextDayButton.isEnabled) 1f else 0.35f
        binding.usageNote.text = listOfNotNull(
            getString(R.string.lock_title_on).takeIf { draft.locked && !isUnlocked() },
            report?.let { getString(R.string.limits_checked_format, clock(it.updatedAt)) },
        ).joinToString(" · ")

        val warning = when {
            isIosChild -> R.string.limits_ios
            childOutdated -> R.string.limits_child_outdated
            usage?.let { !it.usageAccess || !it.blocker } == true -> R.string.limits_permission_missing
            else -> null
        }
        binding.warningText.visibility = if (warning == null) View.GONE else View.VISIBLE
        warning?.let { binding.warningText.setText(it) }

        binding.refreshButton.isEnabled = !isIosChild
        // 걸린 제한이 없으면 풀어줄 것도 없다.
        binding.unlockButton.isEnabled =
            loaded && (isUnlocked() || saved?.toLimitsConfigured() == true)
        binding.unlockButton.text = if (isUnlocked()) {
            getString(R.string.limits_relock)
        } else {
            getString(R.string.limits_unlock)
        }
        if (isUnlocked()) {
            binding.usageNote.text = getString(R.string.limits_unlocked_until, clock(draft.unlockUntil))
        }

        binding.totalSwitch.isEnabled = loaded
        binding.totalSwitch.isChecked = draft.totalMinutes > 0
        binding.totalButton.visibility = if (draft.totalMinutes > 0) View.VISIBLE else View.GONE
        binding.totalButton.text = duration(draft.totalMinutes)

        binding.nightSwitch.isEnabled = loaded
        binding.nightSwitch.isChecked = draft.nightEnabled
        binding.nightRow.visibility = if (draft.nightEnabled) View.VISIBLE else View.GONE
        binding.nightStartButton.text =
            "${getString(R.string.limits_night_start)} ${timeText(draft.nightStartMinute)}"
        binding.nightEndButton.text =
            "${getString(R.string.limits_night_end)} ${timeText(draft.nightEndMinute)}"

        if (past != null) binding.usageNote.text = ""
        renderRibbon(shown, allApps = past != null)
        // 흰 바탕 버튼의 꺼진 회색은 색 카드 위에서 얼룩처럼 보여, 바탕은 두고 흐리게만 한다.
        binding.unlockButton.backgroundTintList = ColorStateList.valueOf(color(R.color.on_hero))
        binding.unlockButton.alpha = if (binding.unlockButton.isEnabled) 1f else 0.45f
        renderFavorites(loaded)
        binding.blockAllButton.isEnabled = loaded
        binding.unblockAllButton.isEnabled = loaded && draft.apps.any { it.minutes == 0 }
        renderApps(loaded)
        binding.saveButton.isEnabled = loaded && dirty
    }

    /** 그 날 시간이 어느 앱에 갔는지. 지난 날은 아래 목록이 오늘 것이라 범례에 모두 적는다. 처음 값이 들어올 때 한 번만 왼쪽에서 자란다. */
    private fun renderRibbon(report: UsageDoc?, allApps: Boolean) {
        val used = report?.takeIf { it.usageAccess }?.let { it.apps + it.others }.orEmpty()
            .filter { it.minutes > 0 }
            .sortedByDescending { it.minutes }
        val visible = if (used.isEmpty()) View.GONE else View.VISIBLE
        binding.usageRibbon.visibility = visible
        binding.usageLegend.visibility = visible
        binding.usageRibbon.removeAllViews()
        if (used.isEmpty()) return

        fun segment(minutes: Int, tint: Int) {
            val piece = View(this)
            piece.setBackgroundColor(tint)
            val size = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.MATCH_PARENT, minutes.toFloat())
            size.marginEnd = (2 * resources.displayMetrics.density).toInt()
            binding.usageRibbon.addView(piece, size)
        }
        used.take(RIBBON_APPS).forEach { segment(it.minutes, appColor(it.packageName)) }
        val rest = used.drop(RIBBON_APPS).sumOf { it.minutes }
        if (rest > 0) segment(rest, color(R.color.on_hero_soft))

        val legend = SpannableStringBuilder()
        used.take(if (allApps) used.size else LEGEND_APPS).forEach {
            if (legend.isNotEmpty()) legend.append('\n')
            val dot = legend.length
            legend.append("● ")
            legend.setSpan(
                ForegroundColorSpan(appColor(it.packageName)), dot, dot + 1,
                Spanned.SPAN_EXCLUSIVE_EXCLUSIVE,
            )
            legend.append(it.label).append("  ").append(duration(it.minutes))
        }
        binding.usageLegend.text = legend

        if (!ribbonGrown) {
            ribbonGrown = true
            binding.usageRibbon.pivotX = 0f
            binding.usageRibbon.scaleX = 0f
            binding.usageRibbon.animate().scaleX(1f).setDuration(700L)
                .setInterpolator(DecelerateInterpolator()).start()
        }
    }

    private fun appColor(packageName: String) =
        color(APP_COLORS[(packageName.hashCode() and 0x7fffffff) % APP_COLORS.size])

    private fun renderApps(loaded: Boolean) {
        binding.appList.removeAllViews()
        binding.appsSheet.visibility = View.GONE
        if (!loaded) return
        val limits = draft.apps.associateBy { it.packageName }
        // 전화 앱처럼 막을 수 없는 앱은 시간만 보여준다.
        val fixed = usage?.others.orEmpty().mapTo(HashSet()) { it.packageName }
        val used = (usage?.apps.orEmpty() + usage?.others.orEmpty()).associateBy { it.packageName }
        val today = usage?.dayKey == DayPicker.todayKey(ZoneId.systemDefault(), System.currentTimeMillis())
        val measured = today && usage?.usageAccess == true
        // 정해 둔 앱은 아이 폰 목록에서 사라져도(삭제) 보여야 지울 수 있다. 순서는 **저장된**
        // 설정을 따른다 — 고르는 중인 값으로 정렬하면 스위치를 켜는 순간 줄이 달아난다.
        val pinned = saved?.apps.orEmpty().mapTo(HashSet()) { it.packageName }
        val rows = (used.keys + limits.keys).map { pkg ->
            val label = used[pkg]?.label ?: limits[pkg]?.label ?: pkg
            Triple(pkg, label, if (today) used[pkg]?.minutes ?: 0 else 0)
        }.sortedWith(
            compareByDescending<Triple<String, String, Int>> { it.first in pinned }
                .thenByDescending { it.third }
                .thenBy { it.second },
        )
        binding.appsSheet.visibility = if (rows.isEmpty()) View.GONE else View.VISIBLE
        val longest = rows.maxOfOrNull { it.third } ?: 0
        for ((pkg, label, minutes) in rows) {
            val row = ItemAppLimitBinding.inflate(layoutInflater, binding.appList, false)
            val locked = pkg in fixed
            val limit = if (locked) null else limits[pkg]?.minutes
            val blocked = limit == 0
            val basic = used[pkg]?.basic == true
            val exempt = locked || isExempt(pkg, basic)
            row.appName.text = label
            row.appInitial.text = label.take(1).uppercase()
            row.appInitial.backgroundTintList = ColorStateList.valueOf(appColor(pkg))
            icons[pkg]?.let {
                row.appIcon.setImageBitmap(it)
                row.appIcon.visibility = View.VISIBLE
                row.appInitial.visibility = View.INVISIBLE
            }
            row.appRow.setBackgroundColor(
                color(if (blocked) R.color.berry_soft else R.color.paper_card),
            )
            row.appBar.visibility = if (measured && minutes > 0) View.VISIBLE else View.GONE
            row.appBar.setIndicatorColor(appColor(pkg))
            if (longest > 0) row.appBar.progress = (minutes * 100 / longest).coerceAtLeast(3)
            val usedText = if (measured) duration(minutes) else "—"
            val rule = when {
                blocked -> getString(R.string.limits_blocked)
                limit != null -> getString(R.string.limits_app_row_format, usedText, duration(limit))
                exempt -> getString(R.string.limits_always)
                else -> getString(R.string.limits_none)
            }
            // 시간 제한 형식에는 오늘 사용 시간이 이미 들어 있다.
            row.appDetail.text = if (measured && !blocked && limit == null) {
                getString(R.string.limits_today_format, usedText) + " · " + rule
            } else {
                rule
            }
            row.appBlockSwitch.isChecked = blocked
            row.appBlockSwitch.setOnClickListener {
                setAppLimit(pkg, label, if (row.appBlockSwitch.isChecked) 0 else null)
            }
            row.appRow.setOnClickListener { pickPolicy(pkg, label, basic) }
            if (locked) {
                row.appBlockSwitch.visibility = View.INVISIBLE
                row.appRow.isClickable = false
            }
            binding.appList.addView(row.root)
        }
    }

    /** 설정 앱은 "잠가도 쓰기"가 없다 — 열려 있으면 아이가 이 기능을 끈다. */
    private fun isExempt(pkg: String, basic: Boolean): Boolean =
        pkg != SETTINGS_PACKAGE && (pkg in draft.alwaysOn || (basic && pkg !in draft.lockable))

    /** 앱 하나를 어떻게 할지: 보통 / 잠가도 쓰기 / 막기 / 하루 시간. */
    private fun pickPolicy(pkg: String, label: String, basic: Boolean) {
        val limit = draft.apps.firstOrNull { it.packageName == pkg }?.minutes
        val choices = if (pkg == SETTINGS_PACKAGE) APP_CHOICES.filter { it != ALWAYS }.toIntArray()
        else APP_CHOICES
        val current = limit ?: if (isExempt(pkg, basic)) ALWAYS else NO_LIMIT
        pickMinutes(label, choices, current) { chosen ->
            val rest = draft.apps.filterNot { it.packageName == pkg }
            when (chosen) {
                NO_LIMIT -> {
                    draft = draft.copy(
                        apps = rest,
                        alwaysOn = draft.alwaysOn - pkg,
                        lockable = if (basic) (draft.lockable - pkg) + pkg else draft.lockable,
                    )
                }
                ALWAYS -> {
                    draft = draft.copy(
                        apps = rest,
                        alwaysOn = if (basic) draft.alwaysOn else (draft.alwaysOn - pkg) + pkg,
                        lockable = draft.lockable - pkg,
                    )
                }
                else -> draft = draft.copy(apps = rest + AppLimitDoc(pkg, label, chosen))
            }
            render()
        }
    }

    /** [minutes] null = 제한 없음, 0 = 못 쓰게 막기. */
    private fun setAppLimit(pkg: String, label: String, minutes: Int?) {
        val rest = draft.apps.filterNot { it.packageName == pkg }
        draft = draft.copy(
            apps = if (minutes == null) rest else rest + AppLimitDoc(pkg, label, minutes),
        )
        render()
    }

    // ------------------------------------------------------------------ 한 번에 막기·즐겨찾기

    /** 바꾸고 바로 저장해 아이 폰에 건다. 저장 중이면 아무것도 바꾸지 않는다. */
    private fun changeAndSave(changed: LimitsDoc) {
        if (saved == null || saveJob?.isActive == true) return
        draft = changed
        render()
        save()
    }

    private fun appLabel(pkg: String): String =
        usage?.apps?.firstOrNull { it.packageName == pkg }?.label
            ?: draft.apps.firstOrNull { it.packageName == pkg }?.label ?: pkg

    /** "잠가도 쓰기"를 뺀 모든 앱을 막는다. */
    private fun blockAll() {
        val targets = usage?.apps.orEmpty()
            .filter { !isExempt(it.packageName, it.basic) }
        val names = targets.mapTo(HashSet()) { it.packageName }
        changeAndSave(
            draft.copy(
                apps = draft.apps.filterNot { it.packageName in names } +
                    targets.map { AppLimitDoc(it.packageName, it.label, 0) },
            ),
        )
    }

    private fun blockedPackages(): List<String> =
        draft.apps.filter { it.minutes == 0 }.map { it.packageName }

    private fun renderFavorites(loaded: Boolean) {
        binding.favoriteChips.removeAllViews()
        if (!loaded) return
        val blockedNow = blockedPackages().toSet()
        fun chip(favorite: FavoriteDoc, text: String): Chip {
            val active = favorite.packages.toSet() == blockedNow
            val chip = Chip(this)
            chip.text = text
            chip.chipBackgroundColor = ColorStateList.valueOf(
                color(if (active) R.color.berry_soft else R.color.paper_card),
            )
            chip.setOnClickListener { applyFavorite(favorite) }
            binding.favoriteChips.addView(chip)
            return chip
        }
        basicsOnly()?.let { chip(it, it.name) }
        for (favorite in draft.favorites) {
            chip(favorite, "${favorite.name} (${favorite.packages.size})").setOnLongClickListener {
                manageFavorite(favorite)
                true
            }
        }
        val add = Chip(this)
        add.text = getString(R.string.limits_favorite_save)
        add.chipBackgroundColor = ColorStateList.valueOf(color(R.color.sky_soft))
        add.setOnClickListener { nameNewFavorite() }
        binding.favoriteChips.addView(add)
    }

    /**
     * 늘 있는 목록 "기본만 허용": 기본 앱([BASICS_ONLY_ALSO] 와 아이 폰이 기본이라 한 문자·카메라·
     * 시계·연락처·메모)만 남기고 모두 막는다. 전화는 애초에 막을 수 없어 목록에 없다.
     * 저장해 두지 않고 지금의 앱 목록에서 만든다 — 새로 깔린 앱도 다시 누르면 막힌다.
     */
    private fun basicsOnly(): FavoriteDoc? {
        val blocked = usage?.apps.orEmpty()
            .filterNot { it.basic || it.packageName in BASICS_ONLY_ALSO }
            .map { it.packageName }
        return if (blocked.isEmpty()) null
        else FavoriteDoc(getString(R.string.limits_favorite_default), blocked)
    }

    /** 막은 앱을 이 묶음과 똑같게 만든다. 앱별 하루 시간은 묶음에 든 앱만 바뀐다. */
    private fun applyFavorite(favorite: FavoriteDoc) {
        val rest = draft.apps.filterNot { it.minutes == 0 || it.packageName in favorite.packages }
        changeAndSave(
            draft.copy(
                apps = rest + favorite.packages.map { AppLimitDoc(it, appLabel(it), 0) },
            ),
        )
    }

    private fun nameNewFavorite() {
        val blocked = blockedPackages()
        if (blocked.isEmpty()) {
            showStatus(getString(R.string.limits_favorite_need_blocked))
            return
        }
        val input = EditText(this)
        input.hint = getString(R.string.limits_favorite_name)
        input.isSingleLine = true
        input.filters = arrayOf(InputFilter.LengthFilter(FAVORITE_NAME_LENGTH))
        val frame = FrameLayout(this)
        val side = (24 * resources.displayMetrics.density).toInt()
        frame.setPadding(side, 0, side, 0)
        frame.addView(input)
        MaterialAlertDialogBuilder(this)
            .setTitle(getString(R.string.limits_favorite_save).removePrefix("+ "))
            .setView(frame)
            .setPositiveButton(R.string.limits_save) { _, _ ->
                val name = input.text.toString().trim()
                if (name.isNotEmpty()) storeFavorite(FavoriteDoc(name, blocked))
            }
            .setNegativeButton(R.string.dialog_cancel, null)
            .show()
    }

    /** 같은 이름이 있으면 그 자리를 바꾼다. */
    private fun storeFavorite(favorite: FavoriteDoc) {
        val index = draft.favorites.indexOfFirst { it.name == favorite.name }
        val list = draft.favorites.toMutableList()
        if (index >= 0) list[index] = favorite else list.add(favorite)
        changeAndSave(draft.copy(favorites = list))
    }

    private fun manageFavorite(favorite: FavoriteDoc) {
        val actions = arrayOf(
            getString(R.string.limits_favorite_update),
            getString(R.string.limits_favorite_delete),
        )
        MaterialAlertDialogBuilder(this)
            .setTitle(favorite.name)
            .setItems(actions) { _, which ->
                if (which == 1) {
                    changeAndSave(draft.copy(favorites = draft.favorites - favorite))
                } else if (blockedPackages().isEmpty()) {
                    showStatus(getString(R.string.limits_favorite_need_blocked))
                } else {
                    storeFavorite(favorite.copy(packages = blockedPackages()))
                }
            }
            .setNegativeButton(R.string.dialog_cancel, null)
            .show()
    }

    private fun color(id: Int) = ContextCompat.getColor(this, id)

    private fun pickMinutes(title: String, choices: IntArray, current: Int, onPicked: (Int) -> Unit) {
        val names = choices.map {
            when (it) {
                NO_LIMIT -> getString(R.string.limits_normal_choice)
                ALWAYS -> getString(R.string.limits_always_choice)
                0 -> getString(R.string.limits_block_choice)
                else -> duration(it)
            }
        }
        MaterialAlertDialogBuilder(this)
            .setTitle(title)
            .setSingleChoiceItems(names.toTypedArray(), choices.indexOf(current)) { dialog, which ->
                dialog.dismiss()
                onPicked(choices[which])
            }
            .setNegativeButton(R.string.dialog_cancel, null)
            .show()
    }

    private fun pickTime(minute: Int, onPicked: (Int) -> Unit) {
        val picker = MaterialTimePicker.Builder()
            .setTimeFormat(TimeFormat.CLOCK_24H)
            .setHour(minute / 60)
            .setMinute(minute % 60)
            .build()
        picker.addOnPositiveButtonClickListener { onPicked(picker.hour * 60 + picker.minute) }
        picker.show(supportFragmentManager, "night_time")
    }

    private fun confirmDiscard() {
        MaterialAlertDialogBuilder(this)
            .setTitle(R.string.limits_discard_title)
            .setPositiveButton(R.string.limits_discard_confirm) { _, _ -> finish() }
            .setNegativeButton(R.string.dialog_cancel, null)
            .show()
    }

    private fun showStatus(message: String) {
        binding.saveStatus.text = message
        binding.saveStatus.visibility = View.VISIBLE
    }

    private fun duration(minutes: Int) = TimelineText.duration(this, minutes * 60_000L)

    private fun timeText(minute: Int) = getString(R.string.schedule_time_format, minute / 60, minute % 60)

    private fun clock(millis: Long) = DateFormat.getTimeInstance(DateFormat.SHORT).format(Date(millis))

    private companion object {
        const val TAG = "LimitsActivity"
        const val UNLOCK_MILLIS = 30 * 60_000L
        const val DEFAULT_TOTAL_MINUTES = 180
        val TOTAL_CHOICES = intArrayOf(30, 60, 90, 120, 150, 180, 240, 300, 360, 480)
        const val NO_LIMIT = -1
        const val ALWAYS = -2
        const val SETTINGS_PACKAGE = "com.android.settings"
        const val FAVORITE_NAME_LENGTH = 20

        /** "기본만 허용"에서 기본 앱 말고도 남기는 것: 카카오톡, 플레이 스토어, 앨범, 달력, 계산기. */
        val BASICS_ONLY_ALSO = setOf(
            "com.kakao.talk",
            "com.android.vending",
            "com.sec.android.gallery3d", "com.google.android.apps.photos", "com.android.gallery3d",
            "com.samsung.android.calendar", "com.google.android.calendar", "com.android.calendar",
            "com.sec.android.app.popupcalculator", "com.google.android.calculator",
            "com.android.calculator2",
        )
        val APP_CHOICES = intArrayOf(NO_LIMIT, ALWAYS, 0, 15, 30, 45, 60, 90, 120, 180, 240)
        const val RIBBON_APPS = 4
        const val LEGEND_APPS = 3
        val APP_COLORS = intArrayOf(
            R.color.app_violet, R.color.app_rose, R.color.app_mint, R.color.app_orange, R.color.app_blue,
        )
    }
}
