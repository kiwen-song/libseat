package com.zuoyue.zuoyue

import android.content.Context
import android.os.Build

/**
 * 厂商实况界面适配。
 *
 * HyperOS 3（超级岛）、ColorOS 16（流体云）、MagicOS 10（灵动胶囊）都会把标准的
 * Android 16 Live Updates（请求置顶的持续通知）显示在各自的岛 / 胶囊里，不需要白名单。
 * 各家私有协议（小米 miui.focus.param、OPPO 泛在卡片、荣耀 YOYO 全局触达）都要求
 * 企业开发者入驻和场景审核；HyperOS 3 对已置顶的通知还会忽略小米私有字段，因此这里
 * 只走标准路径，再按厂商差异调整短文本和刷新频率。
 *
 * 旧系统（HyperOS 2、ColorOS 15、MagicOS 9 及以下）显示为普通持续通知 + 锁屏卡片。
 */
object OemLive {
    fun vendor(): String {
        val m = "${Build.MANUFACTURER} ${Build.BRAND}".lowercase()
        return when {
            listOf("xiaomi", "redmi", "poco").any { it in m } -> "xiaomi"
            listOf("oppo", "oneplus", "realme").any { it in m } -> "oppo"
            "honor" in m -> "honor"
            else -> "other"
        }
    }

    fun surface(): String {
        if (Build.VERSION.SDK_INT < 36) return ""
        return when (vendor()) {
            "xiaomi" -> "超级岛"
            "oppo" -> "流体云"
            "honor" -> "灵动胶囊"
            else -> "状态栏胶囊"
        }
    }

    /**
     * 超级岛和流体云不绘制 Chronometer，只显示短文本或标题；需要每分钟用短文本更新剩余时间。
     * 原生 Android 和 MagicOS 会实时绘制倒计时，此时不设短文本，让系统显示秒级倒计时。
     */
    fun needsMinuteText(): Boolean =
        Build.VERSION.SDK_INT >= 36 && vendor() in setOf("xiaomi", "oppo")

    /** ColorOS 16 默认关闭“在流体云显示实时活动”，需要用户在设置里打开。 */
    fun promotionHint(): String = when (vendor()) {
        "oppo" -> "在系统设置中打开“在流体云显示”"
        "xiaomi" -> "在系统设置中允许“超级岛”显示"
        else -> "在系统设置中允许实况通知"
    }

    /** 胶囊短文本（不超过 7 个字），例如“签到12分”“余1时20分”。 */
    fun shortText(phase: LiveNotifier.Phase, now: Long): String {
        val at = phase.countdownTo ?: return phase.short
        // 短文本优先级高于倒计时；能实时绘制倒计时的系统不设短文本。
        if (!needsMinuteText()) return ""
        val left = remaining(at - now)
        return when (phase.stage) {
            "check_in" -> "签到$left"
            "away" -> "返座$left"
            "in_use" -> "余$left"
            else -> phase.short
        }.take(7)
    }

    /** 向上取整到分钟：剩 30 秒显示“1分”，避免提前显示 0。 */
    fun remaining(ms: Long): String {
        val min = ((ms.coerceAtLeast(0) + 59_999) / 60_000).toInt()
        return when {
            min < 60 -> "${min}分"
            min % 60 == 0 -> "${min / 60}小时"
            else -> "${min / 60}时${min % 60}分"
        }
    }
}
