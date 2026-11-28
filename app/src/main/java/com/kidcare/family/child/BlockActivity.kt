package com.kidcare.family.child

import android.content.Intent
import android.os.Bundle
import android.view.View
import androidx.activity.OnBackPressedCallback
import androidx.appcompat.app.AppCompatActivity
import com.kidcare.family.R
import com.kidcare.family.core.RoleStore
import com.kidcare.family.databinding.ActivityBlockBinding
import com.kidcare.family.logic.BlockReason

/**
 * "지금은 쓸 수 없어요" 화면. 막힌 앱 위에 뜨고, 뒤로 가기와 버튼 모두 **홈 화면**으로
 * 보낸다 — 뒤로 가기가 막힌 앱으로 돌아가면 곧바로 다시 뜨는 것을 반복하게 된다.
 */
class BlockActivity : AppCompatActivity() {

    private lateinit var binding: ActivityBlockBinding
    private var reason: BlockReason? = null
    private var blockedPackage: String? = null
    private var stopWatching: (() -> Unit)? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        binding = ActivityBlockBinding.inflate(layoutInflater)
        setContentView(binding.root)
        binding.homeButton.setOnClickListener { goHome() }
        onBackPressedDispatcher.addCallback(this, object : OnBackPressedCallback(true) {
            override fun handleOnBackPressed() = goHome()
        })
        render(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        render(intent)
    }

    /** 부모가 잠금을 풀거나 풀어주면 이 화면은 저절로 닫힌다. */
    override fun onStart() {
        super.onStart()
        val familyId = RoleStore(this).familyId ?: return
        val store = LimitStore(this)
        fun closeIfReleased() {
            val limits = store.load(familyId)
            // The parent either opened a 30-minute window or removed the limit that put us here.
            val exempt = blockedPackage?.let { UsageReader(this).isExempt(it, limits) } == true
            val lifted = when (reason) {
                BlockReason.LOCKED -> !limits.locked || exempt
                BlockReason.BLOCKED -> limits.appMinutes[blockedPackage] != 0
                BlockReason.NIGHT -> !limits.nightEnabled || exempt
                BlockReason.TOTAL -> limits.totalMinutes == 0 || exempt
                BlockReason.APP -> blockedPackage !in limits.appMinutes
                null -> false
            }
            if (lifted || System.currentTimeMillis() < limits.unlockUntil) finish()
        }
        stopWatching = store.watch { closeIfReleased() }
        closeIfReleased()
    }

    override fun onStop() {
        stopWatching?.invoke()
        stopWatching = null
        super.onStop()
    }

    private fun render(intent: Intent) {
        blockedPackage = intent.getStringExtra(EXTRA_PACKAGE)
        reason = intent.getStringExtra(EXTRA_REASON)
            ?.let { name -> BlockReason.entries.firstOrNull { it.name == name } }
        binding.blockReason.setText(
            when (reason) {
                BlockReason.LOCKED -> R.string.block_locked
                BlockReason.BLOCKED -> R.string.block_blocked
                BlockReason.NIGHT -> R.string.block_night
                BlockReason.TOTAL -> R.string.block_total
                BlockReason.APP, null -> R.string.block_app
            },
        )
        // "These still work" only makes sense when the whole phone is covered, not a single app.
        val wholePhone = reason == BlockReason.LOCKED || reason == BlockReason.NIGHT ||
            reason == BlockReason.TOTAL
        binding.blockHint.visibility = if (wholePhone) View.VISIBLE else View.GONE
    }

    private fun goHome() {
        startActivity(
            Intent(Intent.ACTION_MAIN)
                .addCategory(Intent.CATEGORY_HOME)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
        )
        finish()
    }

    companion object {
        const val EXTRA_REASON = "reason"
        const val EXTRA_PACKAGE = "package"
    }
}
