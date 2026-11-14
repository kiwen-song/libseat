package service

import (
	"libseat/backend/internal/domain"
	"time"
)

type Empty struct{}
type ChallengeCreate struct {
	ProviderID     string `json:"provider_id" doc:"目前仅 lnu"`
	SchoolUsername string `json:"school_username" doc:"学校账号，1–128 字符"`
}
type LoginInput struct {
	ProviderID         string              `json:"provider_id" doc:"目前仅 lnu"`
	SchoolUsername     string              `json:"school_username" doc:"学校账号"`
	Password           string              `json:"password" doc:"学校密码，只作验证输入，不进入日志或公开资源"`
	RememberCredential bool                `json:"remember_credential" doc:"明确授权加密保存密码；false 不删除此前授权保存的密码"`
	Device             domain.DeviceInfo   `json:"device" doc:"本次登录的安装标识和平台"`
	Verification       domain.Verification `json:"verification" doc:"auto 或带完整挑战证明的 manual"`
}
type BindInput struct {
	ProviderID         string              `json:"provider_id" doc:"目前仅 lnu"`
	SchoolUsername     string              `json:"school_username" doc:"待绑定的学校账号"`
	Password           string              `json:"password" doc:"先向学校验证，绝不明文落库"`
	RememberCredential bool                `json:"remember_credential" doc:"是否授权加密保存密码"`
	Verification       domain.Verification `json:"verification" doc:"登录验证方式"`
}
type RefreshInput struct {
	RefreshToken string `json:"refresh_token" doc:"一次性刷新凭证，成功或重复消费后不可复用"`
}
type MePatch struct {
	DisplayName *string `json:"display_name,omitempty" doc:"显示名称，1–80 字符"`
	Timezone    *string `json:"timezone,omitempty" doc:"IANA 时区"`
}
type PreferencesInput struct {
	Providers map[string]domain.ArrangementTemplate `json:"providers" doc:"按 provider_id 保存的完整偏好模板"`
}
type CredentialsInput struct {
	Password           string              `json:"password,omitempty" doc:"新学校密码；此接口不会修改学校密码"`
	RememberCredential *bool               `json:"remember_credential,omitempty" doc:"false 显式删除保存的密码；不提供则保留已有授权"`
	Verification       domain.Verification `json:"verification,omitempty" doc:"有 password 时须先真实验证"`
}
type SessionRefreshInput struct {
	Password     string              `json:"password,omitempty" doc:"未保存密码时可提供，仅用于本次登录"`
	Verification domain.Verification `json:"verification,omitempty" doc:"默认为 auto；manual 须提交当前登录挑战证明"`
}
type AttemptCreate struct {
	PlanID           string `json:"plan_id" doc:"已查询出的计划 ID"`
	PlanRevision     int64  `json:"plan_revision" doc:"当前计划版本"`
	VerificationMode string `json:"verification_mode" doc:"auto / manual / none"`
	ClientReference  string `json:"client_reference,omitempty" doc:"App 关联标识，最多 128 字符"`
}
type ChallengeRefreshInput struct {
	ChallengeVersion int64 `json:"challenge_version" doc:"当前验证码版本"`
}
type ChallengeAnswerInput struct {
	ChallengeID      string         `json:"challenge_id" doc:"当前尝试的验证码 ID"`
	ChallengeVersion int64          `json:"challenge_version" doc:"当前验证码版本"`
	Clicks           []domain.Click `json:"clicks" doc:"原图整数坐标，严格按提示顺序，1–3 项"`
}
type TaskArrangement struct {
	BookingDate     string          `json:"booking_date" doc:"冻结的具体日期 YYYY-MM-DD"`
	StartMode       string          `json:"start_mode" doc:"任务必须 fixed"`
	StartTime       string          `json:"start_time" doc:"HH:MM"`
	DurationMinutes int             `json:"duration_minutes" doc:"60–360，遵循学校更严格规则"`
	Targets         []domain.Target `json:"targets" doc:"有序的楼馆、房间及座位清单"`
	Fallback        domain.Fallback `json:"fallback" doc:"明确的缩短和顺延授权"`
}

func (a TaskArrangement) For(account, timezone string) domain.Arrangement {
	return domain.Arrangement{ProviderAccountID: account, BookingDate: a.BookingDate, Timezone: timezone, StartMode: a.StartMode, StartTime: a.StartTime, DurationMinutes: a.DurationMinutes, Targets: a.Targets, Fallback: a.Fallback}
}

type TaskCreate struct {
	Kind              string           `json:"kind" doc:"目前仅 reservation"`
	ProviderAccountID string           `json:"provider_account_id" doc:"属于当前用户的学校账号"`
	RunAt             time.Time        `json:"run_at" doc:"带时区 RFC3339，等待学校开放的起点"`
	DeadlineAt        time.Time        `json:"deadline_at" doc:"带时区 RFC3339；必须晚于 run_at，窗口默认最多 10 分钟"`
	Timezone          string           `json:"timezone" doc:"IANA 时区，默认 Asia/Shanghai"`
	Arrangement       TaskArrangement  `json:"arrangement" doc:"具体日期和冻结需求，不接受 account_id 或 timezone"`
	RetryPolicy       RetryPolicyInput `json:"retry_policy" doc:"有界重试预算；缺省值 3 / 3 / 1 / 1000"`
	ClientReference   string           `json:"client_reference,omitempty" doc:"App 关联标识，最多 128 字符"`
}
type TaskPatch struct {
	RunAt       *time.Time        `json:"run_at,omitempty" doc:"新运行起点；仅 scheduled/paused 可改"`
	DeadlineAt  *time.Time        `json:"deadline_at,omitempty" doc:"新截止时间"`
	Timezone    *string           `json:"timezone,omitempty" doc:"新的 IANA 时区"`
	Arrangement *TaskArrangement  `json:"arrangement,omitempty" doc:"完整替换未执行的安排"`
	RetryPolicy *RetryPolicyInput `json:"retry_policy,omitempty" doc:"完整替换预算，省略字段恢复默认值"`
}
type TaskRetryInput struct {
	RunAt      time.Time `json:"run_at" doc:"新任务的运行起点"`
	DeadlineAt time.Time `json:"deadline_at" doc:"新任务的截止时间；原安排日期仍保持不变"`
}
type ScheduleCreate struct {
	ProviderAccountID     string                     `json:"provider_account_id" doc:"学校账号"`
	Timezone              string                     `json:"timezone" doc:"IANA 时区"`
	Weekdays              []int                      `json:"weekdays" doc:"1=周一，7=周日；有序去重"`
	TimingMode            string                     `json:"timing_mode,omitempty" doc:"clock（默认）或 school_opening；后者由服务器在上海时间 06:30–07:00 分散执行，所选星期预约当日座位"`
	Times                 []string                   `json:"times,omitempty" doc:"clock 模式的本地运行时刻 HH:MM，1–8 项；school_opening 不使用"`
	BookingDateOffsetDays int                        `json:"booking_date_offset_days,omitempty" doc:"clock 模式相对执行日 0 或 1 天；school_opening 固定 0"`
	Arrangement           domain.ArrangementTemplate `json:"arrangement" doc:"fixed 时间模板"`
	WindowSeconds         int                        `json:"window_seconds" doc:"执行窗口，1–TASK_MAX_WINDOW 秒，默认 300"`
	RetryPolicy           RetryPolicyInput           `json:"retry_policy" doc:"每个生成任务的预算"`
	Enabled               *bool                      `json:"enabled,omitempty" doc:"默认 true"`
}
type SchedulePatch struct {
	Timezone              *string                     `json:"timezone,omitempty" doc:"IANA 时区"`
	Weekdays              []int                       `json:"weekdays,omitempty" doc:"完整替换每周日期"`
	TimingMode            *string                     `json:"timing_mode,omitempty" doc:"clock / school_opening；后者由服务器决定执行时间且只预约当日"`
	Times                 []string                    `json:"times,omitempty" doc:"完整替换运行时刻"`
	BookingDateOffsetDays *int                        `json:"booking_date_offset_days,omitempty" doc:"0 或 1"`
	Arrangement           *domain.ArrangementTemplate `json:"arrangement,omitempty" doc:"完整替换模板"`
	WindowSeconds         *int                        `json:"window_seconds,omitempty" doc:"窗口秒数"`
	RetryPolicy           *RetryPolicyInput           `json:"retry_policy,omitempty" doc:"生成任务的预算"`
	Enabled               *bool                       `json:"enabled,omitempty" doc:"启停未来 occurrence，不改变已生成任务"`
}
type DeviceCreate struct {
	InstallationID string `json:"installation_id" doc:"当前安装标识，1–128 字符"`
	Platform       string `json:"platform" doc:"ios / android / web / other"`
	PushProvider   string `json:"push_provider" doc:"none / apns / fcm；推送未配置时只保存设备信息"`
	PushToken      string `json:"push_token,omitempty" doc:"推送凭证，仅加密内部保存"`
	Enabled        *bool  `json:"enabled,omitempty" doc:"默认 true"`
}
type DevicePatch struct {
	PushProvider *string `json:"push_provider,omitempty" doc:"none / apns / fcm"`
	PushToken    *string `json:"push_token,omitempty" doc:"新的推送凭证；空字符串清除"`
	Enabled      *bool   `json:"enabled,omitempty" doc:"是否启用通知设备"`
}
type NotificationPreferencesInput struct {
	EventTypes []string `json:"event_types" doc:"订阅的事件类型；空数组表示全部，最多 50 项"`
	QuietStart *string  `json:"quiet_start" doc:"安静时间起点 HH:MM，或 null；不影响站内记录"`
	QuietEnd   *string  `json:"quiet_end" doc:"安静时间终点 HH:MM，或 null"`
	Timezone   string   `json:"timezone" doc:"安静时间的 IANA 时区"`
}
type ReadAllInput struct {
	ThroughEventID string `json:"through_event_id" doc:"只标记此事件及之前的当前用户通知"`
}

type RetryPolicyInput struct {
	MaxBookingAttempts            *int `json:"max_booking_attempts,omitempty" doc:"1–5，默认 3"`
	MaxCaptchaRefreshesPerAttempt *int `json:"max_captcha_refreshes_per_attempt,omitempty" doc:"1–5，默认 3"`
	MaxLoginAttempts              *int `json:"max_login_attempts,omitempty" doc:"0–2，默认 1；0 禁止自动重登"`
	MinIntervalMS                 *int `json:"min_interval_ms,omitempty" doc:"1000–60000，默认 1000"`
}

func (r RetryPolicyInput) Policy() domain.RetryPolicy {
	p := domain.RetryPolicy{MaxBookingAttempts: 3, MaxCaptchaRefreshesPerAttempt: 3, MaxLoginAttempts: 1, MinIntervalMS: 1000}
	if r.MaxBookingAttempts != nil {
		p.MaxBookingAttempts = *r.MaxBookingAttempts
	}
	if r.MaxCaptchaRefreshesPerAttempt != nil {
		p.MaxCaptchaRefreshesPerAttempt = *r.MaxCaptchaRefreshesPerAttempt
	}
	if r.MaxLoginAttempts != nil {
		p.MaxLoginAttempts = *r.MaxLoginAttempts
	}
	if r.MinIntervalMS != nil {
		p.MinIntervalMS = *r.MinIntervalMS
	}
	return p
}
