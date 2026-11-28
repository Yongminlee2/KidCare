package com.kidcare.family.child

import android.app.admin.DeviceAdminReceiver
import android.app.admin.DevicePolicyManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import com.kidcare.family.R

/**
 * 아이가 이 앱을 지우지 못하게 한다.
 *
 * 켜 두면 안드로이드가 앱 삭제와 강제 종료를 막고, 끄려면 설정에 들어가야 한다(잠겨 있는
 * 동안에는 설정도 가려진다). **기기 관리자 권한만 켜고 정책은 하나도 쓰지 않는다**
 * (res/xml/device_admin.xml) — 폰 초기화가 필요한 "기기 소유자"와는 다른 것이다.
 */
class UninstallGuardReceiver : DeviceAdminReceiver()

object UninstallGuard {

    private fun component(context: Context) =
        ComponentName(context, UninstallGuardReceiver::class.java)

    private fun manager(context: Context) =
        context.getSystemService(DevicePolicyManager::class.java)

    fun isActive(context: Context): Boolean =
        manager(context)?.isAdminActive(component(context)) == true

    /** 사람이 "활성화"를 눌러야 하는 시스템 화면. */
    fun requestIntent(context: Context): Intent =
        Intent(DevicePolicyManager.ACTION_ADD_DEVICE_ADMIN)
            .putExtra(DevicePolicyManager.EXTRA_DEVICE_ADMIN, component(context))
            .putExtra(
                DevicePolicyManager.EXTRA_ADD_EXPLANATION,
                context.getString(R.string.device_admin_description),
            )

    /** 가족에서 빠진 폰은 앱을 지울 수 있어야 한다. */
    fun release(context: Context) {
        if (isActive(context)) manager(context)?.removeActiveAdmin(component(context))
    }
}
