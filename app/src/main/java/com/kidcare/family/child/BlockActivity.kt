package com.kidcare.family.child

import android.content.Intent
import android.os.Bundle
import androidx.activity.OnBackPressedCallback
import androidx.appcompat.app.AppCompatActivity
import com.kidcare.family.R
import com.kidcare.family.databinding.ActivityBlockBinding
import com.kidcare.family.logic.BlockReason

/**
 * "지금은 쓸 수 없어요" 화면. 막힌 앱 위에 뜨고, 뒤로 가기와 버튼 모두 **홈 화면**으로
 * 보낸다 — 뒤로 가기가 막힌 앱으로 돌아가면 곧바로 다시 뜨는 것을 반복하게 된다.
 */
class BlockActivity : AppCompatActivity() {

    private lateinit var binding: ActivityBlockBinding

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

    private fun render(intent: Intent) {
        val reason = intent.getStringExtra(EXTRA_REASON)
            ?.let { name -> BlockReason.entries.firstOrNull { it.name == name } }
        binding.blockReason.setText(
            when (reason) {
                BlockReason.NIGHT -> R.string.block_night
                BlockReason.TOTAL -> R.string.block_total
                BlockReason.APP, null -> R.string.block_app
            },
        )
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
    }
}
