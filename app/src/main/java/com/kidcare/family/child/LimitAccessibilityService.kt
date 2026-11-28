package com.kidcare.family.child

import android.accessibilityservice.AccessibilityService
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.os.PowerManager
import android.os.SystemClock
import android.util.Log
import android.view.accessibility.AccessibilityEvent
import androidx.core.content.ContextCompat
import com.kidcare.family.core.Role
import com.kidcare.family.core.RoleStore
import com.kidcare.family.logic.LimitRule
import java.time.LocalTime
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.MainScope
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/**
 * 시간이 다 된 앱을 가린다.
 *
 * ## 왜 접근성인가
 *
 * 안드로이드에는 "다른 앱을 막는" 정식 통로가 없다(기기 관리자 방식은 폰 초기화가 필요해
 * 쓰지 않기로 했다). 접근성 서비스는 지금 어떤 앱의 화면이 앞에 왔는지 곧바로 알려 주고,
 * 시스템이 붙들고 있어 잘 죽지 않으며, 그 앱 위에 이 앱 화면을 띄울 수 있다. **화면 내용은
 * 읽지 않는다**(res/xml/limit_accessibility.xml 의 canRetrieveWindowContent=false).
 *
 * 사람이 설정에서 직접 켜야 하고, 아이가 끌 수도 있다. 끄면 [ConditionWatcher] 가 부모에게
 * 알린다.
 *
 * ## 언제 판단하나
 *
 * 앱 화면이 바뀔 때(접근성 신호 + [POLL_MILLIS] 마다 사용 기록 확인), 그리고 쓰는 도중에 시간이
 * 다 될 수 있으므로 가끔 다시.
 * 키보드·알림창·대화상자 같은 창은 액티비티가 아니므로 "지금 쓰는 앱"을 바꾸지 않는다.
 */
class LimitAccessibilityService : AccessibilityService() {

    private val scope = MainScope()
    private var evaluation: Job? = null
    private var foreground: String? = null
    private var lastBlockAt = 0L
    private var stopWatchingLimits: (() -> Unit)? = null

    /** 화면을 켰을 때 앞에 있던 앱이 그대로 보인다 — 다음 확인까지 기다리지 않는다. */
    private val screenReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) = evaluate()
    }

    override fun onServiceConnected() {
        super.onServiceConnected()
        // 부모가 잠그는 순간 쓰고 있던 앱이 바로 가려지게 설정이 바뀌면 곧장 다시 판단한다.
        stopWatchingLimits = LimitStore(this).watch { evaluate() }
        ContextCompat.registerReceiver(
            this,
            screenReceiver,
            IntentFilter(Intent.ACTION_SCREEN_ON).apply { addAction(Intent.ACTION_USER_PRESENT) },
            ContextCompat.RECEIVER_NOT_EXPORTED,
        )
        scope.launch {
            var since = System.currentTimeMillis() - FIRST_LOOK_MILLIS
            var polls = 0
            while (true) {
                val now = System.currentTimeMillis()
                var changed = false
                if (watching()) {
                    val front = withContext(Dispatchers.Default) {
                        UsageReader(this@LimitAccessibilityService).resumedSince(since, now)
                    }
                    // 기록은 조금 늦게 쌓일 수 있어 다음에는 겹쳐 읽는다.
                    since = now - OVERLAP_MILLIS
                    if (front != null && front != foreground) {
                        foreground = front
                        changed = true
                    }
                }
                // 앱이 바뀌면 바로, 아니면 쓰는 도중에 시간이 다 되는 것을 보려고 가끔.
                if (changed || ++polls >= POLLS_PER_CHECK) {
                    polls = 0
                    evaluate()
                }
                delay(POLL_MILLIS)
            }
        }
    }

    /** 지켜볼 제한이 걸려 있고 화면이 켜져 있는가. 아니면 사용 기록을 읽지 않는다. */
    private fun watching(): Boolean {
        val store = RoleStore(this)
        val familyId = store.familyId ?: return false
        return store.role == Role.CHILD && LimitStore(this).load(familyId).configured &&
            getSystemService(PowerManager::class.java).isInteractive
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent) {
        if (event.eventType != AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED) return
        val pkg = event.packageName?.toString() ?: return
        val cls = event.className?.toString() ?: return
        if (!isActivity(pkg, cls)) return
        // '앱 삭제 막기'를 켜는 시스템 화면은 잠겨 있어도 가리지 않는다. 켠 뒤에는 같은 화면이
        // 끄는 화면이 되므로 그때는 설정의 일부로 본다.
        if (cls.endsWith("DeviceAdminAdd") && !UninstallGuard.isActive(this)) {
            foreground = null
            return
        }
        foreground = pkg
        evaluate()
    }

    private fun isActivity(pkg: String, cls: String): Boolean = try {
        packageManager.getActivityInfo(ComponentName(pkg, cls), 0)
        true
    } catch (e: PackageManager.NameNotFoundException) {
        false
    }

    private fun evaluate() {
        val pkg = foreground ?: return
        val store = RoleStore(this)
        if (store.role != Role.CHILD) return
        val familyId = store.familyId ?: return
        val limits = LimitStore(this).load(familyId)
        if (!limits.configured) return
        if (!getSystemService(PowerManager::class.java).isInteractive) return

        evaluation?.cancel()
        evaluation = scope.launch {
            try {
                val reason = withContext(Dispatchers.Default) {
                    val reader = UsageReader(this@LimitAccessibilityService)
                    val allowed = !reader.isBlockable(pkg, limits.locked)
                    val exempt = reader.isExempt(pkg, limits)
                    // 시간 제한이 걸린 경우에만 사용 기록을 읽는다.
                    val needsUsage = !allowed && limits.needsUsage(pkg, exempt)
                    val usage = if (needsUsage) reader.todayMillis(System.currentTimeMillis()) else emptyMap()
                    val now = LocalTime.now()
                    LimitRule.decide(
                        limits = limits,
                        packageName = pkg,
                        alwaysAllowed = allowed,
                        nowMillis = System.currentTimeMillis(),
                        minuteOfDay = now.hour * 60 + now.minute,
                        appUsedMillis = usage[pkg] ?: 0L,
                        totalUsedMillis = if (needsUsage) reader.totalMillis(usage, limits) else 0L,
                        exempt = exempt,
                    )
                }
                // 계산하는 사이 다른 앱으로 넘어갔으면 그 앱 차례의 판단에 맡긴다.
                if (reason != null && foreground == pkg) block(reason.name, pkg)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                Log.w(TAG, "사용 시간 판정 실패", e)
            }
        }
    }

    private fun block(reason: String, packageName: String) {
        val now = SystemClock.elapsedRealtime()
        if (now - lastBlockAt < BLOCK_DEBOUNCE_MILLIS) return
        lastBlockAt = now
        startActivity(
            Intent(this, BlockActivity::class.java)
                .putExtra(BlockActivity.EXTRA_REASON, reason)
                .putExtra(BlockActivity.EXTRA_PACKAGE, packageName)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP),
        )
    }

    override fun onInterrupt() = Unit

    override fun onDestroy() {
        // 연결된 적이 없으면 등록한 것도 없다.
        stopWatchingLimits?.let {
            it()
            unregisterReceiver(screenReceiver)
        }
        stopWatchingLimits = null
        scope.cancel()
        super.onDestroy()
    }

    private companion object {
        const val TAG = "LimitBlocker"
        /** 앞에 있는 앱을 확인하는 간격과, 바뀐 것이 없을 때 다시 판단하는 간격(2초 x 7). */
        const val POLL_MILLIS = 2_000L
        const val POLLS_PER_CHECK = 7
        const val OVERLAP_MILLIS = 3_000L
        /** 서비스가 새로 켜졌을 때 이미 앞에 있던 앱을 찾으려고 돌아보는 길이. */
        const val FIRST_LOOK_MILLIS = 60 * 60 * 1000L
        const val BLOCK_DEBOUNCE_MILLIS = 1_000L
    }
}
