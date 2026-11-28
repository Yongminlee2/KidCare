package com.kidcare.family.guardian

import android.content.res.ColorStateList
import android.util.Log
import android.view.View
import androidx.core.content.ContextCompat
import com.google.firebase.firestore.FirebaseFirestore
import com.google.firebase.firestore.ListenerRegistration
import com.kidcare.family.R
import com.kidcare.family.core.LimitRepository
import com.kidcare.family.core.errorMessage
import com.kidcare.family.core.model.LimitsDoc
import com.kidcare.family.databinding.ViewLockCardBinding
import java.text.DateFormat
import java.util.Date
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.tasks.await
import kotlinx.coroutines.withTimeoutOrNull

/**
 * 관리 탭 맨 위의 "전체 잠금" 카드. 누르면 곧바로 나간다.
 *
 * 카드의 모양은 **서버에 저장된 값**을 따라간다(문서를 지켜본다). 아이 폰에 실제로 걸렸는지는
 * 아래 상태 줄이 따로 말한다([ChildApply]).
 */
class LockCard(
    private val binding: ViewLockCardBinding,
    private val scope: CoroutineScope,
) {
    private val context get() = binding.root.context

    private var familyId: String? = null
    private var childUid: String? = null
    private var limits: LimitsDoc? = null
    private var isIosChild = false
    private var listener: ListenerRegistration? = null
    private var platformJob: Job? = null
    private var toggleJob: Job? = null
    private var expiryJob: Job? = null
    private var busy = false

    /** 지금 잠겨 있는가. "30분 풀어주기" 중에는 아니다. */
    private val lockedNow: Boolean
        get() = limits?.let { it.locked && it.unlockUntil <= System.currentTimeMillis() } == true

    init {
        binding.lockButton.setOnClickListener { toggle() }
        render()
    }

    fun bind(familyId: String, childUid: String) {
        if (this.familyId == familyId && this.childUid == childUid) return
        release()
        this.familyId = familyId
        this.childUid = childUid
        binding.lockStatus.visibility = View.GONE
        render()
        listener = LimitRepository.observeLimits(
            familyId, childUid,
            onChange = {
                limits = it
                render()
                renderAgainWhenUnlockEnds(it.unlockUntil)
            },
            onError = { showStatus(errorMessage(context, it)) },
        )
        platformJob = scope.launch {
            try {
                isIosChild = FirebaseFirestore.getInstance()
                    .collection("families").document(familyId)
                    .collection("members").document(childUid)
                    .get().await().getString("platform") == "ios"
                render()
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                Log.w(TAG, "아이 폰 종류를 못 읽었다", e)
            }
        }
    }

    fun release() {
        listener?.remove()
        listener = null
        platformJob?.cancel()
        toggleJob?.cancel()
        busy = false
        expiryJob?.cancel()
        familyId = null
        childUid = null
        limits = null
        isIosChild = false
    }

    private fun renderAgainWhenUnlockEnds(until: Long) {
        expiryJob?.cancel()
        val wait = until - System.currentTimeMillis()
        if (wait <= 0L) return
        expiryJob = scope.launch {
            delay(wait + 500L)
            render()
        }
    }

    private fun toggle() {
        val family = familyId ?: return
        val child = childUid ?: return
        if (busy) return
        busy = true
        val lock = !lockedNow
        toggleJob = scope.launch {
            showStatus(context.getString(R.string.limits_saving))
            try {
                val written = withTimeoutOrNull(ChildApply.SEND_TIMEOUT_MILLIS) {
                    LimitRepository.setLocked(family, child, lock)
                    true
                } ?: false
                render()
                val result = if (written) ChildApply.refreshUsage(family, child)
                else ChildApply.Result(ChildApply.Answer.NONE)
                showStatus(message(lock, result))
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                showStatus(errorMessage(context, e))
            } finally {
                busy = false
                render()
            }
        }
        render()
    }

    private fun message(lock: Boolean, result: ChildApply.Result): String {
        val usage = result.usage
        return when {
            result.answer == ChildApply.Answer.OUTDATED ->
                context.getString(R.string.limits_child_outdated)
            result.answer != ChildApply.Answer.DONE ->
                context.getString(R.string.limits_saved_waiting)
            !lock -> context.getString(R.string.lock_released)
            usage?.blocker != true -> context.getString(R.string.lock_needs_blocker)
            !usage.uninstallGuard ->
                context.getString(R.string.lock_done) + "\n" +
                    context.getString(R.string.limits_guard_missing)
            else -> context.getString(R.string.lock_done)
        }
    }

    private fun showStatus(message: String) {
        binding.lockStatus.text = message
        binding.lockStatus.visibility = View.VISIBLE
    }

    private fun render() {
        val locked = lockedNow
        val doc = limits
        val unlockedForNow = doc != null && doc.locked && !locked
        fun color(id: Int) = ContextCompat.getColor(context, id)

        binding.lockCard.setCardBackgroundColor(color(if (locked) R.color.berry_soft else R.color.sky_soft))
        binding.lockIcon.setImageResource(if (locked) R.drawable.ic_lock else R.drawable.ic_lock_open)
        binding.lockIcon.imageTintList =
            ColorStateList.valueOf(color(if (locked) R.color.berry_ink else R.color.sky))
        binding.lockTitle.setText(if (locked) R.string.lock_title_on else R.string.lock_title_off)
        binding.lockDesc.text = when {
            isIosChild -> context.getString(R.string.limits_ios)
            locked -> context.getString(R.string.lock_on_desc)
            unlockedForNow -> context.getString(
                R.string.limits_unlocked_until,
                DateFormat.getTimeInstance(DateFormat.SHORT).format(Date(doc!!.unlockUntil)),
            )
            else -> context.getString(R.string.lock_off_desc)
        }
        binding.lockButton.setText(if (locked) R.string.lock_release_button else R.string.lock_button)
        binding.lockButton.backgroundTintList =
            ColorStateList.valueOf(color(if (locked) R.color.sky else R.color.berry_ink))
        val enabled = doc != null && !isIosChild && !busy
        binding.lockButton.isEnabled = enabled
        binding.lockButton.alpha = if (enabled) 1f else 0.5f
    }

    private companion object {
        const val TAG = "LockCard"
    }
}
