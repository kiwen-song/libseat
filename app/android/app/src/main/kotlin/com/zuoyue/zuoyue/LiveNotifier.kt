package com.zuoyue.zuoyue

import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Bundle
import org.json.JSONObject

/**
 * 预约实况通知。
 *
 * Flutter 侧把今天的预约展开成若干阶段（待开始 → 待签到 → 自习中 / 暂离），
 * 这里保存时间线、显示当前阶段，并用闹钟在阶段结束时切换下一阶段。倒计时由系统
 * Chronometer 绘制，App 不在前台时剩余时间也准确。
 *
 * 显示位置：
 * - 所有版本：通知栏和锁屏（VISIBILITY_PUBLIC，锁屏不含敏感信息）。
 * - Android 16+：请求 Live Updates（状态栏胶囊 + 锁屏/AOD 置顶），
 *   ColorOS 流体云、HyperOS 超级岛、MagicOS 胶囊在新系统上读取同一标准。
 * - 厂商差异见 [OemLive]。
 * 用户在通知栏划掉后，同一阶段不再重新显示，进入下一阶段（如签到后变为自习中）再显示。
 */
object LiveNotifier {
    const val CHANNEL = "reservation_live"
    const val NOTIFICATION_ID = 4201
    private const val PREFS = "zuoyue_live"
    private const val KEY_PAYLOAD = "payload"
    private const val KEY_DISMISSED = "dismissed"
    const val ACTION_TICK = "com.zuoyue.app.LIVE_TICK"
    const val ACTION_DISMISSED = "com.zuoyue.app.LIVE_DISMISSED"
    private const val MINUTE_MS = 60 * 1000L

    /** 带进度的阶段每隔这么久刷新一次进度条。 */
    private const val PROGRESS_REFRESH_MS = 5 * 60 * 1000L

    /** Android 16 Live Updates 请求字段（NotificationCompat.setRequestPromotedOngoing 写入同一键）。 */
    private const val EXTRA_REQUEST_PROMOTED_ONGOING = "android.requestPromotedOngoing"

    data class Phase(
        val stage: String,
        val from: Long,
        val until: Long,
        val title: String,
        val text: String,
        val short: String,
        val countdownTo: Long?,
        val progressFrom: Long?,
        val progressTo: Long?,
        val urgent: Boolean,
    )

    fun update(context: Context, payload: String) {
        JSONObject(payload) // 先校验，坏数据不覆盖旧时间线。
        prefs(context).edit().putString(KEY_PAYLOAD, payload).apply()
        refresh(context)
    }

    fun clear(context: Context) {
        prefs(context).edit().remove(KEY_PAYLOAD).remove(KEY_DISMISSED).apply()
        cancelAlarm(context)
        manager(context).cancel(NOTIFICATION_ID)
    }

    /** 根据当前时间显示对应阶段；闹钟、开机和 App 启动都会调用。 */
    fun refresh(context: Context) {
        val raw = prefs(context).getString(KEY_PAYLOAD, null)
        if (raw == null) {
            manager(context).cancel(NOTIFICATION_ID)
            return
        }
        val now = System.currentTimeMillis()
        val (id, phases) = try {
            parse(raw)
        } catch (_: Exception) {
            clear(context)
            return
        }
        val phase = phases.firstOrNull { it.until > now }
        if (phase == null) {
            clear(context)
            return
        }
        val key = phaseKey(id, phase)
        if (!notificationsAllowed(context) || prefs(context).getString(KEY_DISMISSED, null) == key) {
            // 通知被关闭或本阶段已被划掉：保留时间线，到下一阶段再判断。
            scheduleAlarm(context, phase.until)
            return
        }
        ensureChannel(context)
        manager(context).notify(NOTIFICATION_ID, build(context, id, phase, now))
        var next = phase.until
        if (phase.progressFrom != null && phase.progressTo != null) {
            next = minOf(next, now + PROGRESS_REFRESH_MS)
        }
        if (phase.countdownTo != null && OemLive.needsMinuteText()) {
            // 对齐到剩余时间的下一个整分钟边界，短文本和学校截止时间保持一致。
            val left = phase.countdownTo - now
            val step = if (left > 0) ((left - 1) % MINUTE_MS) + 1 else MINUTE_MS
            next = minOf(next, now + step)
        }
        scheduleAlarm(context, next)
    }

    /** 用户划掉通知：同一预约的同一阶段不再显示。 */
    fun dismissed(context: Context, key: String?) {
        if (key.isNullOrEmpty()) return
        prefs(context).edit().putString(KEY_DISMISSED, key).apply()
    }

    private fun phaseKey(id: String, p: Phase) = "$id|${p.stage}|${p.until}"

    fun notificationsAllowed(context: Context): Boolean =
        manager(context).areNotificationsEnabled()

    fun promotedAllowed(context: Context): Boolean =
        Build.VERSION.SDK_INT >= 36 && manager(context).canPostPromotedNotifications()

    private fun build(context: Context, id: String, p: Phase, now: Long): Notification {
        val b = if (Build.VERSION.SDK_INT >= 26) {
            Notification.Builder(context, CHANNEL)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(context).setPriority(Notification.PRIORITY_DEFAULT)
        }
        val open = PendingIntent.getActivity(
            context,
            0,
            Intent(context, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val dismiss = PendingIntent.getBroadcast(
            context,
            2,
            Intent(context, LiveAlarmReceiver::class.java)
                .setAction(ACTION_DISMISSED)
                .putExtra("key", phaseKey(id, p)),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        b.setSmallIcon(R.drawable.ic_stat_seat)
            .setContentTitle(p.title)
            .setContentText(p.text)
            .setContentIntent(open)
            .setDeleteIntent(dismiss)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setAutoCancel(false)
            .setLocalOnly(true)
            .setColor(0xFF0071E3.toInt())
            .setCategory(
                when {
                    p.urgent -> Notification.CATEGORY_REMINDER
                    p.progressFrom != null -> Notification.CATEGORY_PROGRESS
                    else -> Notification.CATEGORY_STATUS
                },
            )
            // 预约座位不属于敏感内容，锁屏直接显示完整信息。
            .setVisibility(Notification.VISIBILITY_PUBLIC)
        if (Build.VERSION.SDK_INT >= 26) b.setTimeoutAfter(maxOf(1L, p.until - now))
        p.countdownTo?.let { at ->
            b.setWhen(at).setShowWhen(true).setUsesChronometer(true)
            if (Build.VERSION.SDK_INT >= 24) b.setChronometerCountDown(true)
        }
        val progress = progressOf(p, now)
        if (Build.VERSION.SDK_INT >= 36) {
            OemLive.shortText(p, now).takeIf { it.isNotEmpty() }?.let(b::setShortCriticalText)
            if (progress != null) {
                b.setStyle(
                    Notification.ProgressStyle()
                        .setStyledByProgress(true)
                        .setProgress(progress)
                        .addProgressSegment(
                            Notification.ProgressStyle.Segment(1000).setColor(0xFF0071E3.toInt()),
                        ),
                )
            } else {
                b.setStyle(Notification.BigTextStyle().bigText(p.text))
            }
        } else {
            if (progress != null) b.setProgress(1000, progress, false)
            b.setStyle(Notification.BigTextStyle().bigText(p.text))
        }
        // setRequestPromotedOngoing 在 API 36.1 才进入框架；直接写同名 extra，36.0 设备也能识别。
        // 不以 canPostPromotedNotifications() 决定是否发布：即使未获准置顶，也会退化为普通持续通知。
        b.addExtras(Bundle().apply { putBoolean(EXTRA_REQUEST_PROMOTED_ONGOING, true) })
        return b.build()
    }

    private fun progressOf(p: Phase, now: Long): Int? {
        val from = p.progressFrom ?: return null
        val to = p.progressTo ?: return null
        if (to <= from) return null
        return (((now - from).toDouble() / (to - from)) * 1000).toInt().coerceIn(0, 1000)
    }

    private fun parse(raw: String): Pair<String, List<Phase>> {
        val j = JSONObject(raw)
        val arr = j.getJSONArray("phases")
        fun JSONObject.optTime(key: String): Long? =
            if (isNull(key) || !has(key)) null else getLong(key)
        val out = (0 until arr.length()).map { i ->
            val o = arr.getJSONObject(i)
            Phase(
                stage = o.optString("stage"),
                from = o.getLong("from"),
                until = o.getLong("until"),
                title = o.optString("title"),
                text = o.optString("text"),
                short = o.optString("short"),
                countdownTo = o.optTime("countdown_to"),
                progressFrom = o.optTime("progress_from"),
                progressTo = o.optTime("progress_to"),
                urgent = o.optBoolean("urgent"),
            )
        }.sortedBy { it.until }
        return j.optString("id") to out
    }

    private fun ensureChannel(context: Context) {
        if (Build.VERSION.SDK_INT < 26) return
        val m = manager(context)
        if (m.getNotificationChannel(CHANNEL) != null) return
        // 默认重要性才能进入 Live Updates / 锁屏；不响铃不振动，阶段切换只静默更新。
        val c = NotificationChannel(CHANNEL, "预约实况", NotificationManager.IMPORTANCE_DEFAULT).apply {
            description = "在锁屏、状态栏胶囊和超级岛 / 流体云显示签到、自习和暂离倒计时"
            setSound(null, null)
            enableVibration(false)
            setShowBadge(false)
            lockscreenVisibility = Notification.VISIBILITY_PUBLIC
        }
        m.createNotificationChannel(c)
    }

    private fun scheduleAlarm(context: Context, at: Long) {
        val am = context.getSystemService(AlarmManager::class.java) ?: return
        val pi = alarmIntent(context)
        val exact = Build.VERSION.SDK_INT < 31 || am.canScheduleExactAlarms()
        try {
            if (exact) {
                am.setExactAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, at, pi)
            } else {
                // 没有精确闹钟授权时系统可能延后几分钟；通知自身的 timeoutAfter 仍准时移除旧阶段。
                am.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, at, pi)
            }
        } catch (_: SecurityException) {
            am.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, at, pi)
        }
    }

    private fun cancelAlarm(context: Context) {
        context.getSystemService(AlarmManager::class.java)?.cancel(alarmIntent(context))
    }

    private fun alarmIntent(context: Context): PendingIntent = PendingIntent.getBroadcast(
        context,
        1,
        Intent(context, LiveAlarmReceiver::class.java).setAction(ACTION_TICK),
        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
    )

    private fun prefs(context: Context) =
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    private fun manager(context: Context) =
        context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
}

/** 阶段切换闹钟和开机恢复。 */
class LiveAlarmReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        when (intent.action) {
            LiveNotifier.ACTION_TICK,
            Intent.ACTION_BOOT_COMPLETED,
            Intent.ACTION_MY_PACKAGE_REPLACED,
            AlarmManager.ACTION_SCHEDULE_EXACT_ALARM_PERMISSION_STATE_CHANGED,
            -> LiveNotifier.refresh(context)
            LiveNotifier.ACTION_DISMISSED -> LiveNotifier.dismissed(context, intent.getStringExtra("key"))
        }
    }
}
