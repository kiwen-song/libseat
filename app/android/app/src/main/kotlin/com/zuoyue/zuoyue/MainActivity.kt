package com.zuoyue.zuoyue

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var pendingPermission: MethodChannel.Result? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "zuoyue/live")
            .setMethodCallHandler { call, result ->
                try {
                    when (call.method) {
                        "support" -> result.success(support())
                        "update" -> {
                            LiveNotifier.update(applicationContext, call.arguments as String)
                            result.success(null)
                        }
                        "clear" -> {
                            LiveNotifier.clear(applicationContext)
                            result.success(null)
                        }
                        "requestPermission" -> requestPermission(result)
                        "openSettings" -> {
                            openSettings()
                            result.success(null)
                        }
                        else -> result.notImplemented()
                    }
                } catch (e: Exception) {
                    result.error("LIVE_FAILED", e.message, null)
                }
            }
    }

    private fun support(): Map<String, Any> = mapOf(
        "available" to true,
        "notifications_allowed" to LiveNotifier.notificationsAllowed(this),
        "promoted_allowed" to LiveNotifier.promotedAllowed(this),
        "sdk" to Build.VERSION.SDK_INT,
        "vendor" to OemLive.vendor(),
        "surface" to OemLive.surface(),
        "promotion_hint" to OemLive.promotionHint(),
    )

    private fun requestPermission(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < 33 ||
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED
        ) {
            result.success(LiveNotifier.notificationsAllowed(this))
            return
        }
        pendingPermission?.success(false)
        pendingPermission = result
        requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), REQUEST_NOTIFICATIONS)
    }

    @Deprecated("Activity result API is not needed for one permission")
    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode != REQUEST_NOTIFICATIONS) return
        val granted = grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED
        pendingPermission?.success(granted)
        pendingPermission = null
        if (granted) LiveNotifier.refresh(applicationContext)
    }

    private fun openSettings() {
        val action = when {
            Build.VERSION.SDK_INT >= 36 && LiveNotifier.notificationsAllowed(this) ->
                Settings.ACTION_APP_NOTIFICATION_PROMOTION_SETTINGS
            Build.VERSION.SDK_INT >= 26 -> Settings.ACTION_APP_NOTIFICATION_SETTINGS
            else -> Settings.ACTION_APPLICATION_DETAILS_SETTINGS
        }
        // MagicOS 10 没有置顶通知设置页，依次退回通知设置和应用详情。
        val candidates = listOf(action, Settings.ACTION_APP_NOTIFICATION_SETTINGS)
            .distinct()
            .filter { it != Settings.ACTION_APP_NOTIFICATION_SETTINGS || Build.VERSION.SDK_INT >= 26 }
            .map {
                Intent(it)
                    .putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            } + Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS)
            .setData(android.net.Uri.fromParts("package", packageName, null))
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        for (intent in candidates) {
            try {
                startActivity(intent)
                return
            } catch (_: Exception) {
            }
        }
    }

    private companion object {
        const val REQUEST_NOTIFICATIONS = 4202
    }
}
