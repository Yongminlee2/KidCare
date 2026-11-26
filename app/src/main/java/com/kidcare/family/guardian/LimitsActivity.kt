package com.kidcare.family.guardian

import android.os.Bundle
import android.util.Log
import android.view.View
import androidx.activity.OnBackPressedCallback
import androidx.appcompat.app.AppCompatActivity
import androidx.lifecycle.lifecycleScope
import com.google.android.material.dialog.MaterialAlertDialogBuilder
import com.google.android.material.timepicker.MaterialTimePicker
import com.google.android.material.timepicker.TimeFormat
import com.google.firebase.firestore.FirebaseFirestore
import com.google.firebase.firestore.ListenerRegistration
import com.kidcare.family.R
import com.kidcare.family.core.AuthGateway
import com.kidcare.family.core.CommandRepository
import com.kidcare.family.core.FamilyRepository
import com.kidcare.family.core.LimitRepository
import com.kidcare.family.core.RoleStore
import com.kidcare.family.core.errorMessage
import com.kidcare.family.core.model.AppLimitDoc
import com.kidcare.family.core.model.CommandState
import com.kidcare.family.core.model.CommandType
import com.kidcare.family.core.model.LimitsDoc
import com.kidcare.family.core.model.UsageDoc
import com.kidcare.family.databinding.ActivityLimitsBinding
import com.kidcare.family.databinding.ItemAppLimitBinding
import com.kidcare.family.logic.DayPicker
import java.text.DateFormat
import java.time.ZoneId
import java.util.Date
import kotlin.coroutines.resume
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.tasks.await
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
    private var isIosChild = false
    private var childOutdated = false
    private var usageJob: Job? = null
    private var saveJob: Job? = null

    private val dirty: Boolean
        get() = saved?.let { it.copy(unlockUntil = 0L) != draft.copy(unlockUntil = 0L) } == true

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        binding = ActivityLimitsBinding.inflate(layoutInflater)
        setContentView(binding.root)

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
        binding.unlockButton.setOnClickListener { toggleUnlock() }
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

    private fun load() {
        lifecycleScope.launch {
            try {
                isIosChild = FirebaseFirestore.getInstance()
                    .collection("families").document(familyId)
                    .collection("members").document(childUid)
                    .get().await().getString("platform") == "ios"
                if (!isIosChild) {
                    val doc = LimitRepository.fetchLimits(familyId, childUid)
                    saved = doc
                    draft = doc
                    usage = LimitRepository.fetchUsage(familyId, childUid)
                }
                render()
                if (!isIosChild) askUsage()
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                showStatus(errorMessage(this@LimitsActivity, e))
            }
        }
    }

    /** 아이 폰에 오늘 사용 시간을 올려 달라고 하고, 대답이 오면 다시 읽는다. */
    private fun askUsage() {
        if (isIosChild || usageJob?.isActive == true) return
        usageJob = lifecycleScope.launch {
            binding.usageNote.setText(R.string.limits_asking)
            val answer = refreshUsage()
            render()
            if (answer == Answer.NONE) binding.usageNote.setText(R.string.limits_no_answer)
        }
    }

    private suspend fun refreshUsage(): Answer {
        val answer = sendAndWait(CommandType.QUERY_USAGE)
        childOutdated = answer == Answer.OUTDATED
        if (answer != Answer.DONE) return answer
        return try {
            usage = LimitRepository.fetchUsage(familyId, childUid)
            Answer.DONE
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            Log.w(TAG, "사용 기록 읽기 실패", e)
            Answer.NONE
        }
    }

    /** 설정을 아이 폰에 보내고, 실제로 걸렸는지 확인해 그 결과를 말한다. */
    private suspend fun applyToChild(written: Boolean) {
        var answer = if (written) sendAndWait(CommandType.SYNC_RULES) else Answer.NONE
        if (answer == Answer.DONE) answer = refreshUsage()
        render()
        val ready = usage?.let { it.usageAccess && it.blocker } == true
        showStatus(
            getString(
                when {
                    answer == Answer.OUTDATED -> R.string.limits_child_outdated
                    answer != Answer.DONE -> R.string.limits_saved_waiting
                    !ready && draft.toLimitsConfigured() -> R.string.limits_permission_missing
                    else -> R.string.limits_saved_applied
                },
            ),
        )
    }

    private fun LimitsDoc.toLimitsConfigured() = totalMinutes > 0 || apps.isNotEmpty() || nightEnabled

    private fun save() {
        if (saveJob?.isActive == true) return
        val doc = draft
        saveJob = lifecycleScope.launch {
            showStatus(getString(R.string.limits_saving))
            try {
                // 오프라인이면 쓰기는 대기열에 남아 나중에 나간다(KidCareApp 주석).
                val written = withTimeoutOrNull(SEND_TIMEOUT_MILLIS) {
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
                val written = withTimeoutOrNull(SEND_TIMEOUT_MILLIS) {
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

    /** 아이 폰의 대답. NONE 은 못 보냈거나, 대답이 없거나, 실패한 것. */
    private enum class Answer { DONE, OUTDATED, NONE }

    /** 명령을 보내고 아이 폰의 대답을 기다린다. */
    private suspend fun sendAndWait(type: String): Answer = try {
        val id = withTimeoutOrNull(SEND_TIMEOUT_MILLIS) { CommandRepository.send(familyId, childUid, type) }
        if (id == null) Answer.NONE else withTimeoutOrNull(ANSWER_TIMEOUT_MILLIS) {
            suspendCancellableCoroutine { continuation ->
                var registration: ListenerRegistration? = null
                fun finish(result: Answer) {
                    registration?.remove()
                    if (continuation.isActive) continuation.resume(result)
                }
                registration = CommandRepository.observeOne(
                    familyId, childUid, id,
                    onChange = { command ->
                        if (command.state == CommandState.DONE) {
                            finish(Answer.DONE)
                        } else if (command.state == CommandState.FAILED) {
                            finish(
                                if (command.error == CommandType.ERROR_UNKNOWN_TYPE) Answer.OUTDATED
                                else Answer.NONE,
                            )
                        }
                    },
                    onError = { finish(Answer.NONE) },
                )
                continuation.invokeOnCancellation { registration?.remove() }
            }
        } ?: Answer.NONE
    } catch (e: CancellationException) {
        throw e
    } catch (e: Exception) {
        Log.w(TAG, "명령 실패: $type", e)
        Answer.NONE
    }

    // ------------------------------------------------------------------ 그리기

    private fun render() {
        val loaded = saved != null && !isIosChild
        val report = usage?.takeIf { it.dayKey == DayPicker.todayKey(ZoneId.systemDefault(), System.currentTimeMillis()) }

        binding.todayText.text = if (report == null) {
            getString(R.string.limits_today_unknown)
        } else {
            getString(R.string.limits_today_format, duration(report.totalMinutes))
        }
        binding.usageNote.text = report?.let {
            getString(R.string.limits_checked_format, clock(it.updatedAt))
        }.orEmpty()

        val warning = when {
            isIosChild -> R.string.limits_ios
            childOutdated -> R.string.limits_child_outdated
            usage?.let { !it.usageAccess || !it.blocker } == true -> R.string.limits_permission_missing
            else -> null
        }
        binding.warningText.visibility = if (warning == null) View.GONE else View.VISIBLE
        warning?.let { binding.warningText.setText(it) }

        binding.refreshButton.isEnabled = !isIosChild
        binding.unlockButton.isEnabled = loaded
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

        renderApps(loaded)
        binding.saveButton.isEnabled = loaded && dirty
    }

    private fun renderApps(loaded: Boolean) {
        binding.appList.removeAllViews()
        if (!loaded) return
        val limits = draft.apps.associateBy { it.packageName }
        val used = usage?.apps.orEmpty().associateBy { it.packageName }
        val today = usage?.dayKey == DayPicker.todayKey(ZoneId.systemDefault(), System.currentTimeMillis())
        // 시간을 정한 앱은 아이 폰 목록에서 사라져도(삭제) 보여야 지울 수 있다.
        val rows = (used.keys + limits.keys).map { pkg ->
            val label = used[pkg]?.label ?: limits[pkg]?.label ?: pkg
            Triple(pkg, label, if (today) used[pkg]?.minutes ?: 0 else 0)
        }.sortedWith(
            compareByDescending<Triple<String, String, Int>> { it.first in limits }
                .thenByDescending { it.third }
                .thenBy { it.second },
        )
        for ((pkg, label, minutes) in rows) {
            val row = ItemAppLimitBinding.inflate(layoutInflater, binding.appList, false)
            val limit = limits[pkg]?.minutes ?: 0
            row.appName.text = label
            row.appDetail.text = getString(
                R.string.limits_app_row_format,
                duration(minutes),
                if (limit > 0) duration(limit) else getString(R.string.limits_none),
            )
            row.appRow.setOnClickListener {
                pickMinutes(label, APP_CHOICES, limit) { chosen ->
                    val rest = draft.apps.filterNot { it.packageName == pkg }
                    draft = draft.copy(
                        apps = if (chosen > 0) rest + AppLimitDoc(pkg, label, chosen) else rest,
                    )
                    render()
                }
            }
            binding.appList.addView(row.root)
        }
    }

    private fun pickMinutes(title: String, choices: IntArray, current: Int, onPicked: (Int) -> Unit) {
        val names = choices.map { if (it == 0) getString(R.string.limits_none) else duration(it) }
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
        const val SEND_TIMEOUT_MILLIS = 15_000L
        const val ANSWER_TIMEOUT_MILLIS = 60_000L
        const val UNLOCK_MILLIS = 30 * 60_000L
        const val DEFAULT_TOTAL_MINUTES = 180
        val TOTAL_CHOICES = intArrayOf(30, 60, 90, 120, 150, 180, 240, 300, 360, 480)
        val APP_CHOICES = intArrayOf(0, 15, 30, 45, 60, 90, 120, 180, 240)
    }
}
