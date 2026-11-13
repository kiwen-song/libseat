package domain

import (
	"fmt"
	"regexp"
	"strconv"
	"strings"
	"time"
)

var identifier = regexp.MustCompile(`^[A-Za-z0-9_-]{1,128}$`)
var hmPattern = regexp.MustCompile(`^([01][0-9]|2[0-3]):[0-5][0-9]$`)

func ValidID(s string) bool { return identifier.MatchString(s) }

func ParseHM(s string, allow24 bool) (int, error) {
	if allow24 && s == "24:00" {
		return 1440, nil
	}
	if !hmPattern.MatchString(s) {
		return 0, Invalid("时间须为 HH:MM")
	}
	h, _ := strconv.Atoi(s[:2])
	m, _ := strconv.Atoi(s[3:])
	return h*60 + m, nil
}

func HM(m int) string { return fmt.Sprintf("%02d:%02d", m/60, m%60) }

func ValidateTemplate(t ArrangementTemplate, unattended bool) error {
	if t.StartMode != "fixed" && t.StartMode != "now" {
		return Invalid("start_mode 须为 fixed 或 now")
	}
	if unattended && t.StartMode != "fixed" {
		return Invalid("自动任务必须使用 fixed 开始时间")
	}
	if t.StartMode == "fixed" {
		if _, err := ParseHM(t.StartTime, false); err != nil {
			return err
		}
	}
	if t.DurationMinutes < 60 || t.DurationMinutes > 360 {
		return Invalid("预约时长须在 60–360 分钟之间")
	}
	if len(t.Targets) == 0 || len(t.Targets) > 20 {
		return Invalid("targets 须有 1–20 个房间")
	}
	for _, target := range t.Targets {
		if !ValidID(target.BuildingID) || !ValidID(target.RoomID) {
			return Invalid("楼馆和房间 ID 无效")
		}
		if target.SeatNames == nil || len(target.SeatNames) > 100 {
			return Invalid("seat_names 须为数组，最多 100 项")
		}
		for _, s := range target.SeatNames {
			if strings.TrimSpace(s) == "" || len(s) > 32 {
				return Invalid("座位号无效")
			}
		}
	}
	if t.Fallback.MinDurationMinutes != 0 && (t.Fallback.MinDurationMinutes < 60 || t.Fallback.MinDurationMinutes > t.DurationMinutes) {
		return Invalid("缩短下限不能小于 60 或超过需求时长")
	}
	return nil
}

func ValidateArrangement(a *Arrangement, now time.Time, unattended bool) error {
	if a.Timezone == "" {
		a.Timezone = "Asia/Shanghai"
	}
	loc, err := time.LoadLocation(a.Timezone)
	if err != nil {
		return Invalid("timezone 须为有效 IANA 时区")
	}
	d, err := time.ParseInLocation("2006-01-02", a.BookingDate, loc)
	if err != nil || d.Format("2006-01-02") != a.BookingDate {
		return Invalid("booking_date 须为 YYYY-MM-DD")
	}
	if a.BookingDate < now.In(loc).Format("2006-01-02") {
		return Invalid("预约日期已过去")
	}
	if !ValidID(a.ProviderAccountID) {
		return Invalid("学校账号 ID 无效")
	}
	t := ArrangementTemplate{a.StartMode, a.StartTime, a.DurationMinutes, a.Targets, a.Fallback}
	if err := ValidateTemplate(t, unattended); err != nil {
		return err
	}
	if a.StartMode == "now" && a.BookingDate != now.In(loc).Format("2006-01-02") {
		return Invalid("now 只允许明确预约当天")
	}
	if a.Fallback.MinDurationMinutes == 0 {
		a.Fallback.MinDurationMinutes = 60
	}
	return nil
}

func NormalizeRetry(p *RetryPolicy) error {
	if p.MaxBookingAttempts < 1 || p.MaxBookingAttempts > 5 || p.MaxCaptchaRefreshesPerAttempt < 1 || p.MaxCaptchaRefreshesPerAttempt > 5 || p.MaxLoginAttempts < 0 || p.MaxLoginAttempts > 2 || p.MinIntervalMS < 1000 || p.MinIntervalMS > 60000 {
		return Invalid("重试策略超出服务器预算")
	}
	return nil
}

var terminal = map[string]bool{"succeeded": true, "failed": true, "cancelled": true, "expired": true}

func Terminal(s string) bool { return terminal[s] }

var taskTransitions = map[string][]string{
	"scheduled":      {"waiting_open", "paused", "cancelled", "expired", "failed"},
	"paused":         {"scheduled", "cancelled", "expired"},
	"waiting_open":   {"authenticating", "planning", "retry_wait", "paused", "cancelled", "expired", "failed"},
	"authenticating": {"planning", "retry_wait", "paused", "cancelled", "expired", "failed"},
	"planning":       {"verifying", "retry_wait", "paused", "cancelled", "expired", "failed", "reconciling"},
	"verifying":      {"submitting", "retry_wait", "paused", "cancelled", "expired", "failed"},
	"submitting":     {"reconciling", "retry_wait", "failed", "cancelled", "paused", "expired"},
	"reconciling":    {"succeeded", "failed"},
	"retry_wait":     {"waiting_open", "paused", "cancelled", "expired", "failed"},
}
var attemptTransitions = map[string][]string{
	"queued":             {"planning", "verifying", "cancelled", "expired", "failed"},
	"planning":           {"verifying", "cancelled", "expired", "failed"},
	"verifying":          {"awaiting_challenge", "submitting", "cancelled", "expired", "failed"},
	"awaiting_challenge": {"verifying", "cancelled", "expired", "failed"},
	"submitting":         {"reconciling", "failed"},
	"reconciling":        {"succeeded", "failed"},
}
var operationTransitions = map[string][]string{
	"queued": {"running", "failed"}, "running": {"reconciling", "failed"}, "reconciling": {"succeeded", "failed"},
}

func Transition(kind, from, to string) error {
	if from == to {
		return nil
	}
	rules := taskTransitions
	if kind == "booking_attempts" {
		rules = attemptTransitions
	}
	if kind == "reservation_operations" {
		rules = operationTransitions
	}
	for _, s := range rules[from] {
		if s == to {
			return nil
		}
	}
	return Conflict("当前状态不允许此转换")
}

func ReservationStatus(s string) (string, []string) {
	switch strings.ToUpper(s) {
	case "RESERVE", "RESERVED":
		return "reserved", []string{"check-in", "cancel"}
	case "IN_USE", "CHECK_IN", "CHECKIN", "INUSE":
		return "in_use", []string{"leave", "stop"}
	case "AWAY":
		return "away", []string{"return", "stop"}
	case "END", "STOP", "COMPLETE", "COMPLETED", "DONE":
		return "completed", []string{}
	case "CANCEL", "CANCELLED", "CANCELED", "已取消", "取消":
		return "cancelled", []string{}
	case "MISS", "MISSED":
		return "missed", []string{}
	default:
		return "unknown", []string{}
	}
}
